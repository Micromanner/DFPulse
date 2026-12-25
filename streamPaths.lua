--@enable = true
--@module = true

local socket = require("plugins.luasocket")
local repeatUtil = require("repeat-util")

local GLOBAL_KEY = 'streamPaths'
local modId = "streamPaths"
local client = nil
local last_connect_attempt = 0
local CONNECT_INTERVAL = 5 -- seconds
-- 2 s send timeout. DFHack's socket:setTimeout() stores a timeval in
-- SO_SNDTIMEO, which Windows reads as a DWORD of *milliseconds* (tv_sec only),
-- so the seconds argument must be given in ms there.
local SEND_TIMEOUT_SEC = dfhack.getOSType() == 'windows' and 2000 or 2
local map_synced = false

enabled = enabled or false

function isEnabled()
    return enabled
end

local SHAPE = df.tiletype_shape
local OCC = df.tile_building_occ

local function shape_at(x, y, z)
    local tt = dfhack.maps.getTileType(x, y, z)
    return tt and df.tiletype.attrs[tt].shape
end

-- Whether a building (closed bridge, forbidden hatch, ...) seals the tile's
-- floor, so nothing can pass between it and the tile below.
local function is_floor_sealed(x, y, z)
    local block = dfhack.maps.getTileBlock(x, y, z)
    if not block then return true end
    local occ = block.occupancy[x % 16][y % 16].building
    return occ == OCC.Obstacle or occ == OCC.Floored or occ == OCC.Impassable
end

-- A ramp can only be climbed with an open ramp top and a wall next to it.
local function is_ramp_usable(x, y, z)
    if shape_at(x, y, z + 1) ~= SHAPE.RAMP_TOP or is_floor_sealed(x, y, z + 1) then
        return false
    end
    for dx = -1, 1 do
        for dy = -1, 1 do
            if shape_at(x + dx, y + dy, z) == SHAPE.WALL then return true end
        end
    end
    return false
end

-- Map a tile to DFPulse TileKind, following DFHack's Maps::canStepBetween:
-- 0: solid, 1: floor, 3: up_stair, 4: down_stair, 5: updown_stair, 6: usable ramp
-- block.walkable is DF's own pathfinding cache, so locked doors, walls and
-- other impassable buildings are already 0 there.
local function tile_kind(block, lx, ly)
    if block.walkable[lx][ly] == 0 or block.designation[lx][ly].flow_size >= 4 then
        return 0
    end
    local x, y, z = block.map_pos.x + lx, block.map_pos.y + ly, block.map_pos.z
    local shape = df.tiletype.attrs[block.tiletype[lx][ly]].shape
    if shape == SHAPE.EMPTY or shape == SHAPE.RAMP_TOP then
        -- Air is only standable on a bridge or hatch cover.
        local occ = block.occupancy[lx][ly].building
        return (occ == OCC.Floored or occ == OCC.Dynamic) and 1 or 0
    elseif shape == SHAPE.STAIR_UP then
        return 3
    elseif shape == SHAPE.STAIR_DOWN then
        return is_floor_sealed(x, y, z) and 1 or 4
    elseif shape == SHAPE.STAIR_UPDOWN then
        return is_floor_sealed(x, y, z) and 3 or 5
    elseif shape == SHAPE.RAMP then
        return is_ramp_usable(x, y, z) and 6 or 1
    end
    return 1
end

-- Sends a whole payload or drops the connection. DFHack's client:send()
-- reports neither partial writes nor success, so the socket is kept blocking
-- (bounded by a send timeout) and any exception ends the session cleanly.
local function send_or_disconnect(payload, what)
    if not client then return false end
    local send_ok, err = pcall(function()
        client:send(payload)
    end)
    if send_ok then return true end

    dfhack.printerr("streamPaths: failed to send " .. what .. ": " .. tostring(err))
    pcall(function() client:close() end)
    client = nil
    map_synced = false
    return false
end

-- Sends a chunk of up to 4,000 tiles over DFPM protocol. A sync runs from a
-- RESET chunk (flag 1) to a FINAL chunk (flag 2); the visualizer swaps the new
-- map in only on FINAL, so it never shows or paths on a half-synced map.
local function send_map_chunk(tiles, is_reset, is_final)
    local flags = (is_reset and 1 or 0) | (is_final and 2 or 0)
    local header = string.pack("<c4I2I2", "DFPM", #tiles, flags)
    return send_or_disconnect(header .. table.concat(tiles), "map chunk")
end

-- Scans revealed fortress map blocks and streams them to the visualizer
local function scan_and_stream_map()
    if not client then return nil end

    local map = df.global.world.map
    if not map or not map.map_blocks then return 0 end

    local tile_batch = {}
    local total_tiles = 0
    local is_first_chunk = true -- first chunk resets the visualizer's graph

    local scan_ok, scan_err = pcall(function()
        for i = 0, #map.map_blocks - 1 do
            local block = map.map_blocks[i]
            if block then -- revealed-ness is checked per tile (des.hidden) below
                local bx = block.map_pos.x
                local by = block.map_pos.y
                local bz = block.map_pos.z

                for lx = 0, 15 do
                    for ly = 0, 15 do
                        local des = block.designation[lx][ly]
                        if not des.hidden then
                            local kind = tile_kind(block, lx, ly)
                            if kind ~= 0 then
                                local tx = bx + lx
                                local ty = by + ly
                                local tz = bz
                                -- Format: <I2 (u16 x), I2 (u16 y), i2 (i16 z), B (u8 kind), B (u8 reserved)
                                local ok, packed = pcall(string.pack, "<I2I2i2BB", tx, ty, tz, kind, 0)
                                if ok then
                                    table.insert(tile_batch, packed)
                                    total_tiles = total_tiles + 1
                                    if #tile_batch >= 4000 then
                                        if not send_map_chunk(tile_batch, is_first_chunk, false) then
                                            error("connection lost", 0)
                                        end
                                        tile_batch = {}
                                        is_first_chunk = false
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end)

    if not scan_ok then
        dfhack.printerr("streamPaths: map sync aborted: " .. tostring(scan_err))
        return nil
    end

    -- Always close the sync with a FINAL chunk (possibly empty).
    if not send_map_chunk(tile_batch, is_first_chunk, true) then
        return nil
    end

    map_synced = true
    return total_tiles
end

-- Connects or reconnects to the Zig visualizer app
local function ensure_connected()
    if client then
        return true
    end

    local now = os.time()
    if now - last_connect_attempt < CONNECT_INTERVAL then
        return false
    end
    last_connect_attempt = now

    -- Attempt connection with pcall guard against C++ exceptions
    local ok, conn = pcall(function()
        return socket.tcp:connect("127.0.0.1", 5005)
    end)
    if not ok or not conn then
        return false
    end

    -- Blocking sends so large map chunks are written in full; the timeout
    -- bounds how long DF can stall if the visualizer stops reading.
    conn:setBlocking()
    conn:setTimeout(SEND_TIMEOUT_SEC, 0)
    client = conn
    map_synced = false
    dfhack.println("streamPaths: Connected to DFPulse visualizer!")

    -- Perform initial map tile synchronization (Phase 5)
    local synced_count = scan_and_stream_map()
    if synced_count then
        dfhack.println("streamPaths: Synced " .. tostring(synced_count) .. " fortress map tiles to DFPulse.")
    end
    return client ~= nil
end

local function stream_paths()
    if not ensure_connected() then
        return
    end

    -- Get citizens
    local citizens = dfhack.units.getCitizens(true, true)
    local body_parts = {}

    for _, v in ipairs(citizens) do
        if v.pos then
            local goal = (v.path and v.path.goal) or 0
            if goal < 0 then
                goal = 0
            end

            -- Real path destination (unit.path.dest; x = -30000 when unset) and
            -- whether DF holds a computed step list toward it.
            local dx, dy, dz, flags = 0, 0, 0, 0
            local dest = v.path and v.path.dest
            if dest and dest.x >= 0 then
                dx, dy, dz = dest.x, dest.y, dest.z
                flags = flags | 1 -- has_dest
                if #v.path.path.x > 0 then
                    flags = flags | 2 -- path_resolved
                end
            end

            -- Format: <I4 id, I2 x, I2 y, i2 z, I2 goal_type, I2 dest_x, I2 dest_y, i2 dest_z, B flags, B reserved> (20 bytes)
            local ok, packed = pcall(string.pack, "<I4I2I2i2I2I2I2i2BB",
                v.id, v.pos.x, v.pos.y, v.pos.z, goal, dx, dy, dz, flags, 0)
            if ok then
                table.insert(body_parts, packed)
            end
        end
    end

    local unit_count = #body_parts
    if unit_count == 0 then
        return
    end

    -- Pack header: "DFPV" (4 bytes), unit_count (u16), reserved (u16),
    -- then the absolute DF game tick (u32) that drives density decay.
    local game_tick = df.global.cur_year * 403200 + df.global.cur_year_tick
    local success, header = pcall(string.pack, "<c4I2I2I4", "DFPV", unit_count, 0, game_tick)
    if not success then
        dfhack.printerr("streamPaths: failed to pack header: " .. tostring(header))
        return
    end

    local payload = header .. table.concat(body_parts)

    send_or_disconnect(payload, "unit payload")
end

dfhack.onStateChange[GLOBAL_KEY] = function(sc)
    if sc == SC_MAP_UNLOADED then
        dfhack.run_command('disable', 'streamPaths')
        if client then
            client:close()
            client = nil
        end
        map_synced = false
    end
end

local args = {...}

if dfhack_flags.module then
    return
end

if not dfhack_flags.enable then
    if #args > 0 then
        local cmd = string.lower(args[1])
        if cmd == "enable" or cmd == "start" or cmd == "1" then
            dfhack_flags.enable = true
            dfhack_flags.enable_state = true
        elseif cmd == "disable" or cmd == "stop" or cmd == "0" then
            dfhack_flags.enable = true
            dfhack_flags.enable_state = false
        elseif cmd == "map" or cmd == "sync" then
            if not ensure_connected() then
                dfhack.printerr("streamPaths: cannot sync map; DFPulse visualizer is not connected.")
                return
            end
            local count = scan_and_stream_map()
            if count then
                dfhack.println("streamPaths: Resynced " .. tostring(count) .. " fortress map tiles.")
            end
            return
        end
    else
        -- If run as plain `streamPaths` in DFHack console, toggle current state
        dfhack_flags.enable = true
        dfhack_flags.enable_state = not enabled
    end
end

if not dfhack_flags.enable then
    print(dfhack.script_help())
    print()
    local flag = enabled and 'enabled' or 'disabled'
    print('streamPaths is currently ' .. flag)
    return
end

if dfhack_flags.enable_state then
    -- Stream positions every 3 ticks (~30ms for 30-33Hz tracking)
    repeatUtil.scheduleEvery(modId .. '_stream', 3, 'ticks', stream_paths)
    -- Periodic full map resync every 300 ticks; a reset is required because
    -- tiles that turned solid or open (channels, cave-ins) are never sent.
    repeatUtil.scheduleEvery(modId .. '_map', 300, 'ticks', function()
        if client then scan_and_stream_map() end
    end)
    enabled = true
    dfhack.println("streamPaths started. Streaming paths (3 ticks) and map sync (300 ticks) to 127.0.0.1:5005...")
else
    repeatUtil.cancel(modId .. '_stream')
    repeatUtil.cancel(modId .. '_map')
    if client then
        client:close()
        client = nil
    end
    enabled = false
    map_synced = false
    dfhack.println("streamPaths stopped.")
end
