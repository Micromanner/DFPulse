--@enable = true
--@module = true

local socket = require("plugins.luasocket")
local repeatUtil = require("repeat-util")

local GLOBAL_KEY = 'streamPaths'
local modId = "streamPaths"
local client = nil
local last_connect_attempt = 0
local CONNECT_INTERVAL = 5 -- seconds

enabled = enabled or false

function isEnabled()
    return enabled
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

    -- Attempt connection directly
    local conn, err = socket.tcp:connect("127.0.0.1", 5005)
    if not conn then
        return false
    end

    conn:setTimeout(0, 100) -- 100ms timeout for safety
    client = conn
    dfhack.println("streamPaths: Connected to DFPulse visualizer!")
    return true
end

local function stream_paths()
    if not ensure_connected() then
        return
    end

    -- Get citizens
    local citizens = dfhack.units.getCitizens(true, true)
    local data_units = {}

    for _, v in ipairs(citizens) do
        -- Check race (572 is Dwarf in standard DF)
        if v.race == 572 and v.pos then
            table.insert(data_units, {
                id = v.id,
                x = v.pos.x,
                y = v.pos.y,
                z = v.pos.z,
                goal = v.path.goal or 0
            })
        end
    end

    local unit_count = #data_units
    if unit_count == 0 then
        return
    end

    -- Pack header: "DFPV" (4 bytes), unit_count (u16), reserved (u16)
    local success, header = pcall(string.pack, "<c4I2I2", "DFPV", unit_count, 0)
    if not success then
        dfhack.printerr("streamPaths: failed to pack header: " .. tostring(header))
        return
    end

    -- Pack all units
    local body_parts = {}
    for i = 1, unit_count do
        local u = data_units[i]
        local ok, packed = pcall(string.pack, "<I4I2I2I2I2", u.id, u.x, u.y, u.z, u.goal)
        if ok then
            table.insert(body_parts, packed)
        end
    end

    local payload = header .. table.concat(body_parts)

    -- Send over socket
    local sent, err = client:send(payload)
    if not sent then
        dfhack.printerr("streamPaths: failed to send payload: " .. tostring(err))
        client:close()
        client = nil
    end
end

dfhack.onStateChange[GLOBAL_KEY] = function(sc)
    if sc == SC_MAP_UNLOADED then
        dfhack.run_command('disable', 'streamPaths')
        if client then
            client:close()
            client = nil
        end
    end
end

if dfhack_flags.module then
    return
end

if not dfhack_flags.enable then
    print(dfhack.script_help())
    print()
    local flag = enabled and 'enabled' or 'disabled'
    print('streamPaths is currently ' .. flag)
    return
end

if dfhack_flags.enable_state then
    -- Stream positions every 10 ticks (~100ms)
    repeatUtil.scheduleEvery(modId .. '_stream', 10, 'ticks', stream_paths)
    enabled = true
    dfhack.println("streamPaths started. Streaming to 127.0.0.1:5005 every 10 ticks...")
else
    repeatUtil.cancel(modId .. '_stream')
    if client then
        client:close()
        client = nil
    end
    enabled = false
    dfhack.println("streamPaths stopped.")
end
