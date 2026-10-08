--@enable = true
--@module = true

local socket = require("plugins.luasocket")
local repeatUtil = require("repeat-util")

local GLOBAL_KEY = 'streamPaths'
local modId = "streamPaths"
local client = nil
local last_connect_attempt = 0
local CONNECT_INTERVAL = 5 -- seconds
local map_synced = false

enabled = enabled or false

function isEnabled()
    return enabled
end

-- Map DFHack tiletype to DFPulse TileKind:
-- 0: solid, 1: floor, 2: open, 3: up_stair, 4: down_stair, 5: updown_stair, 6: ramp
local function tiletype_to_kind(tt)
    if not tt then return 0 end
    local shape = df.tiletype.attrs[tt].shape
    if shape == df.tiletype_shape.FLOOR or
       shape == df.tiletype_shape.BOULDER or
       shape == df.tiletype_shape.PEBBLES or
       shape == df.tiletype_shape.BROOK_TOP or
       shape == df.tiletype_shape.SAPLING or
       shape == df.tiletype_shape.SHRUB or
       shape == df.tiletype_shape.BRANCH or
       shape == df.tiletype_shape.TRUNK_BRANCH then
        return 1 -- floor
    elseif shape == df.tiletype_shape.EMPTY then
        return 2 -- open
    elseif shape == df.tiletype_shape.STAIR_UP then
        return 3 -- up_stair
    elseif shape == df.tiletype_shape.STAIR_DOWN then
        return 4 -- down_stair
    elseif shape == df.tiletype_shape.STAIR_UPDOWN then
        return 5 -- updown_stair
    elseif shape == df.tiletype_shape.RAMP then
        return 6 -- ramp
    else
        return 0 -- solid
    end
end

-- Sends a chunk of up to 4,000 tiles over DFPM protocol
local function send_map_chunk(tiles, is_reset)
    if not client or #tiles == 0 then return end
    local flags = is_reset and 1 or 0
    local success, header = pcall(string.pack, "<c4I2I2", "DFPM", #tiles, flags)
    if not success then return end

    local payload = header .. table.concat(tiles)
    local send_ok, err = pcall(function()
        client:send(payload)
    end)
    if not send_ok then
        dfhack.printerr("streamPaths: failed to send map chunk: " .. tostring(err))
        client:close()
        client = nil
        map_synced = false
    end
end

-- Scans revealed fortress map blocks and streams them to the visualizer
local function scan_and_stream_map(full_reset)
    if not client then return 0 end

    local map = df.global.world.map
    if not map or not map.map_blocks then return 0 end

    local tile_batch = {}
    local total_tiles = 0
    local is_first_chunk = full_reset

    local scan_ok, scan_err = pcall(function()
        for i = 0, #map.map_blocks - 1 do
            local block = map.map_blocks[i]
            if block and (block.flags.designated or not block.flags.hidden) then
                local bx = block.map_pos.x
                local by = block.map_pos.y
                local bz = block.map_pos.z

                for lx = 0, 15 do
                    for ly = 0, 15 do
                        local des = block.designation[lx][ly]
                        if not des.hidden then
                            local tt = block.tiletype[lx][ly]
                            local kind = tiletype_to_kind(tt)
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
                                        send_map_chunk(tile_batch, is_first_chunk)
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
        dfhack.printerr("streamPaths: error during map scan: " .. tostring(scan_err))
        return total_tiles
    end

    if #tile_batch > 0 then
        send_map_chunk(tile_batch, is_first_chunk)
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

    conn:setTimeout(0, 100) -- 100ms timeout for safety
    client = conn
    map_synced = false
    dfhack.println("streamPaths: Connected to DFPulse visualizer!")

    -- Perform initial map tile synchronization (Phase 5)
    local synced_count = scan_and_stream_map(true)
    dfhack.println("streamPaths: Synced " .. tostring(synced_count) .. " fortress map tiles to DFPulse.")
    return true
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

            -- Format: <I4 (u32 id), I2 (u16 x), I2 (u16 y), i2 (i16 z), I2 (u16 goal)
            local ok, packed = pcall(string.pack, "<I4I2I2i2I2", v.id, v.pos.x, v.pos.y, v.pos.z, goal)
            if ok then
                table.insert(body_parts, packed)
            end
        end
    end

    local unit_count = #body_parts
    if unit_count == 0 then
        return
    end

    -- Pack header: "DFPV" (4 bytes), unit_count (u16), reserved (u16)
    local success, header = pcall(string.pack, "<c4I2I2", "DFPV", unit_count, 0)
    if not success then
        dfhack.printerr("streamPaths: failed to pack header: " .. tostring(header))
        return
    end

    local payload = header .. table.concat(body_parts)

    -- Send over socket
    local send_ok, err = pcall(function()
        client:send(payload)
    end)
    if not send_ok then
        dfhack.printerr("streamPaths: failed to send payload: " .. tostring(err))
        client:close()
        client = nil
        map_synced = false
    end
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
            local count = scan_and_stream_map(true)
            dfhack.println("streamPaths: Resynced " .. tostring(count) .. " fortress map tiles.")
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
    -- Periodic incremental map resync every 300 ticks (~30 seconds)
    repeatUtil.scheduleEvery(modId .. '_map', 300, 'ticks', function()
        if client then scan_and_stream_map(false) end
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
