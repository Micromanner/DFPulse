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

    -- Attempt connection with pcall guard against C++ exceptions
    local ok, conn = pcall(function()
        return socket.tcp:connect("127.0.0.1", 5005)
    end)
    if not ok or not conn then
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
    -- Note: DFHack's plugins.luasocket client:send returns void (nil), not byte count!
    local send_ok, err = pcall(function()
        client:send(payload)
    end)
    if not send_ok then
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
    enabled = true
    dfhack.println("streamPaths started. Streaming to 127.0.0.1:5005 every 3 ticks...")
else
    repeatUtil.cancel(modId .. '_stream')
    if client then
        client:close()
        client = nil
    end
    enabled = false
    dfhack.println("streamPaths stopped.")
end
