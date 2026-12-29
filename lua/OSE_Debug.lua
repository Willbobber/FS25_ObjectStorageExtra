-- Object Storage Extra - debug output, behind ONE switch.
--
--   OSE_Debug.ENABLED = true / false      <- the switch (below)
--   console command  oseDebug             <- flips it while the game runs
--
-- Everything goes to log.txt with the tag [OSE]. Per-frame things are only written when they CHANGE
-- (OSE_Debug.change) so the log stays readable. With the switch off every call returns straight away.
OSE_Debug = {}

OSE_Debug.ENABLED = false          -- <<< DEBUG SWITCH

local lastValues = {}

function OSE_Debug.log(fmt, ...)
    if not OSE_Debug.ENABLED then return end
    local ok, text = pcall(string.format, fmt, ...)
    print("[OSE] " .. (ok and text or (tostring(fmt) .. " (format error: " .. tostring(text) .. ")")))
end

--- log only when the text for this key differs from the last time
function OSE_Debug.change(key, fmt, ...)
    if not OSE_Debug.ENABLED then return end
    local ok, text = pcall(string.format, fmt, ...)
    if not ok then text = tostring(fmt) .. " (format error)" end
    if lastValues[key] ~= text then
        lastValues[key] = text
        print("[OSE] " .. key .. ": " .. text)
    end
end

function OSE_Debug.reset(key)
    if key == nil then lastValues = {} else lastValues[key] = nil end
end

--- short text for a number (nil safe)
function OSE_Debug.n(value, decimals)
    if type(value) ~= "number" then return tostring(value) end
    return string.format("%." .. (decimals or 3) .. "f", value)
end

--- a line in the world, only with the switch on (call from an update)
function OSE_Debug.line(x1, y1, z1, x2, y2, z2, r, g, b)
    if not OSE_Debug.ENABLED or drawDebugLine == nil then return end
    drawDebugLine(x1, y1, z1, r, g, b, x2, y2, z2, r, g, b)
end

--- a small cross + the node's X axis (its "out" direction), only with the switch on
function OSE_Debug.node(node, r, g, b)
    if not OSE_Debug.ENABLED or node == nil or not entityExists(node) then return end
    local x, y, z = getWorldTranslation(node)
    local dx, _, dz = localDirectionToWorld(node, 1, 0, 0)
    OSE_Debug.line(x, y, z, x, y + 0.6, z, r, g, b)
    OSE_Debug.line(x, y + 0.3, z, x + dx * 0.3, y + 0.3, z + dz * 0.3, r, g, b)
end

function OSE_Debug.consoleToggle()
    OSE_Debug.ENABLED = not OSE_Debug.ENABLED
    lastValues = {}
    return "[OSE] debug " .. (OSE_Debug.ENABLED and "ON" or "OFF")
end

if addConsoleCommand ~= nil then
    addConsoleCommand("oseDebug", "Object Storage Extra: debug output on / off", "consoleToggle", OSE_Debug)
end

OSE_Debug.log("OSE_Debug loaded, debug is ON (mod dir %s)", tostring(g_currentModDirectory))
