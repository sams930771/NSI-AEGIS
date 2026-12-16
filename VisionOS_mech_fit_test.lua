--========================================
-- NEXCORE VISION OS
-- Version 1.0
-- Advanced Peripherals Smart Glasses
--========================================

local sg = smartglasses
if not sg or not sg.modules then
    printError("Run this program on the Smart Glasses terminal.")
    return
end
local overlay = sg.modules["advancedperipherals:overlay"] or sg.modules.overlay
if not overlay or not overlay.createText or not overlay.createCircle then
    printError("Install the Overlay Module in the glasses' Modules slots, then try again.")
    return
end
local nv = sg.modules["advancedperipherals:night_vision"] or sg.modules.nightVision

local keyboard = sg.modules["advancedperipherals:keyboard"] or sg.modules.keyboard

local C = {
    cyan   = 0x39E5EC,
    green  = 0x55FF99,
    red    = 0xFF4444,
    yellow = 0xFFCC44,
    white  = 0xFFFFFF,
    gray   = 0xA6B6C7,
    amber  = 0xFFC477,
    violet = 0xC0A2FF,
    panel  = 0x091520
}

local state = {
    page = 1,
    visible = true,
    standby = false,
    menu = false,
    selected = 1,
    notice = "",
    noticeUntil = 0
}

local pages = {
    "STANDARD",
    "NAVIGATION",
    "DIAGNOSTICS"
}

local menu = {
    "Resume HUD",
    "Night Vision",
    "Change HUD Page",
    "Hide HUD",
    "Standby",
    "Project status",
    "Project landmark",
    "Clear projection",
    "Supply Terminal"
}

local start = os.clock()
local elements = {}

-- HUD positioning
-- Adjust these to fit your screen.

local X = 10
local Y = 75
local LINE = 9

--========================================
-- OVERLAY ENGINE
--========================================

local function create(id, x, y, content, color)
    elements[id] = overlay.createText({
        gui = true,
        x = x,
        y = y,
        content = content,
        color = color or C.cyan,
        shadow = true
    })
end

local function set(id, content)
    if elements[id] then
        elements[id].setContent(tostring(content))
    end
end

local chrome = {}
local pageAccent = {C.cyan, C.amber, C.violet}
local chromeVisible, chromeAccent
local function showChrome(visible, accent)
    if chromeVisible ~= visible then
        for _, object in ipairs(chrome) do object.setEnabled(visible) end
        chromeVisible = visible
    end
    if accent and accent ~= chromeAccent then
        if chrome[3] then chrome[3].setColor(accent) end
        if elements.title.setColor then elements.title.setColor(accent) end
        chromeAccent = accent
    end
end

local mechActive = false
local hideMechFrames
local function clear()
    if hideMechFrames then hideMechFrames() end
    mechActive = false
    showChrome(false)
    for _, element in pairs(elements) do
        element.setContent("")
    end
end

-- Identification roster. A wireless provider can supply the same snapshot.
local ROSTER_PATH = "/vision-roster.db"
local MARKER_RANGE = settings.get("nexcore.vision.marker_range", 48)
if type(MARKER_RANGE) ~= "number" or not (MARKER_RANGE >= 1 and MARKER_RANGE < math.huge) then
    MARKER_RANGE = 48
end
local ROSTER_LIMIT = 256 * 1024
local ROSTER_LIFETIME = 4 * 60 * 60 * 1000
local markers = {}
local roster = {}
local expiresAt = 0
local nextRosterRead = 0
local nextMarkerUpdate = 0

local function readOfflineSnapshot()
    if not fs.exists(ROSTER_PATH) or fs.getSize(ROSTER_PATH) > ROSTER_LIMIT then return end
    local file = fs.open(ROSTER_PATH, "r")
    if not file then return end
    local ok, contents = pcall(file.readAll)
    file.close()
    if ok and contents then return textutils.unserialize(contents) end
end

local function loadRoster(provider, now)
    local ok, snapshot = pcall(provider)
    if not ok or type(snapshot) ~= "table" or snapshot.version ~= 1
        or type(snapshot.expiresAt) ~= "number" or not (snapshot.expiresAt > now)
        or snapshot.expiresAt > now + ROSTER_LIFETIME
        or type(snapshot.players) ~= "table" then
        return {}, 0
    end
    local eligible = {}
    for _, name in ipairs(snapshot.players) do
        if type(name) ~= "string" or #name < 3 or #name > 16
            or not name:match("^[%w_]+$") then return {}, 0 end
        local id = name:lower()
        local profile = type(snapshot.profiles) == "table" and snapshot.profiles[id]
        local function safeLabel(value, limit)
            if type(value) == "string" and #value > 0 and #value <= limit
                and value:match("^[%w _'%-]+$") then return value end
        end
        eligible[id] = {
            name = type(profile) == "table" and safeLabel(profile.name, 26) or name,
            role = type(profile) == "table" and safeLabel(profile.role, 20) or "UNAVAILABLE"
        }
    end
    return eligible, snapshot.expiresAt
end

local function removeMarker(name, marker)
    if marker.getId and overlay.removeObject then
        overlay.removeObject(marker.getId())
    else
        marker.setEnabled(false)
    end
    markers[name] = nil
end

local function clearMarkers()
    for name, marker in pairs(markers) do removeMarker(name, marker) end
end

-- The circle is in the XY plane. The renderer applies Y then X rotation.
local atan2 = math.atan2 or math.atan
local function faceViewer(owner, x, y, z)
    local dx = owner.x - x
    local dy = owner.y + (tonumber(owner.eyeHeight) or 1.62) - y
    local dz = owner.z - z
    local horizontal = math.sqrt(dx * dx + dz * dz)
    return math.deg(atan2(-dy, horizontal)) % 360, math.deg(atan2(dx, dz)) % 360
end

local scanTarget, scanStarted, scanResult, scanUntil
local scannedNearby = {}
local scanUI = {}

local function clearScanUI()
    for _, object in pairs(scanUI) do object.setEnabled(false) end
end

local function scanObject(id, spec, rectangle)
    local object = scanUI[id]
    if not object then
        object = (rectangle and overlay.createRectangle or overlay.createText)(spec)
        scanUI[id] = object
    else
        object.setX(spec.x)
        object.setY(spec.y)
        if rectangle then
            if object.setSizeX then object.setSizeX(spec.sizeX) end
            if object.setSizeY then object.setSizeY(spec.sizeY) end
        else
            object.setContent(spec.content)
        end
        object.setEnabled(true)
    end
end

local function drawScan(clock)
    clearScanUI()
    local w, h = 480, 270
    if overlay.getGuiSize then
        local ok, width, height = pcall(overlay.getGuiSize)
        if ok and type(width) == "number" and type(height) == "number" and width > 0 and height > 0 then
            w, h = width, height
        end
    end
    local function text(id, x, y, content, color, center)
        scanObject(id, {gui=true, x=x, y=y, content=content, color=color, center=center, shadow=true}, false)
    end
    local function rect(id, x, y, width, height, color, opacity)
        if overlay.createRectangle then
            scanObject(id, {gui=true, x=x, y=y, sizeX=width, sizeY=height, color=color, opacity=opacity}, true)
        end
    end
    if scanTarget then
        local progress = math.min(1, (clock - scanStarted) / 1.05)
        local y = h - 50
        rect("scanBackground", w / 2, y + 5, 116, 20, 0x091520, 0.82)
        text("scanLabel", w / 2, y, "CHECKING AEGIS ROSTER", C.white, true)
        rect("scanTrack", w / 2, y + 12, 98, 2, C.gray, 0.45)
        if progress > 0 then
            rect("scanFill", w / 2 - 49 + 49 * progress, y + 12, 98 * progress, 2, C.green, 1)
        end
        if not overlay.createRectangle then
            text("scanPercent", w / 2, y + 10, string.format("%d%%", math.floor(progress * 100)), C.green, true)
        end
    elseif scanResult and clock < scanUntil then
        local rows = {
            {text = "AEGIS ID", color = C.green}
        }
        local function addRows(value, color)
            while #value > 14 do
                local first = value:sub(1, 15):match("^(.*)%s+")
                if not first or #first == 0 then first = value:sub(1, 14) end
                rows[#rows + 1] = {text = first, color = color}
                value = value:sub(#first + 1):match("^%s*(.*)$")
            end
            if value ~= "" then rows[#rows + 1] = {text = value, color = color} end
        end
        addRows(scanResult.name, C.white)
        addRows(scanResult.role, C.gray)

        local longest = 0
        for _, row in ipairs(rows) do longest = math.max(longest, #row.text) end
        local width = longest * 6 + 12
        local height = #rows * 10 + 10
        local left = math.max(4, w - width - 8)
        local y = math.max(8, math.min(math.floor(h * 0.36), h - height - 8))
        rect("resultBackground", left + width / 2, y + height / 2, width, height, 0x091520, 0.85)
        rect("resultRule", left + width - 1, y + height / 2, 2, height, C.green, 1)
        for i, row in ipairs(rows) do
            text("resultRow" .. i, left + 6, y + 5 + (i - 1) * 10, row.text, row.color)
        end
    end
end

local function updateScan(candidate, nearby, clock)
    for name, seenAt in pairs(scannedNearby) do
        if candidate == name then
            scannedNearby[name] = clock
        elseif not nearby[name] or clock - seenAt >= 1 then
            scannedNearby[name] = nil
        end
    end
    if scanResult and clock >= scanUntil then scanResult = nil end
    if not candidate or scannedNearby[candidate] or scanResult then
        scanTarget = nil
    elseif scanTarget ~= candidate then
        scanTarget, scanStarted = candidate, clock
    elseif clock - scanStarted >= 1.05 then
        scanResult, scanUntil = roster[candidate], clock + 4
        scannedNearby[candidate] = clock
        scanTarget = nil
    end
    drawScan(clock)
end

local function clearScan()
    scanResult, scanTarget = nil, nil
    clearScanUI()
end



local function scanAlignment(dx, dz, targetY, eyeY, fx, fy, fz)
    local best = -1
    local horizontal2 = dx * dx + dz * dz
    local horizontalDot = dx * fx + dz * fz
    for _, height in ipairs({0.5, 1.1, 1.65}) do
        local dy = targetY + height - eyeY
        local distance = math.sqrt(horizontal2 + dy * dy)
        if distance > 0 then best = math.max(best, (horizontalDot + dy * fy) / distance) end
    end
    return best
end

local function updateMarkers(owner)
    local clock = os.clock()
    if clock < nextMarkerUpdate then return end
    nextMarkerUpdate = clock + 0.1
    local now = os.epoch("utc")
    if clock >= nextRosterRead then
        roster, expiresAt = loadRoster(readOfflineSnapshot, now)
        nextRosterRead = clock + 2
    end
    if now >= expiresAt or not owner or type(owner.x) ~= "number"
        or type(owner.y) ~= "number" or type(owner.z) ~= "number" then
        clearMarkers()
        clearScan()
        return
    end
    local detector = peripheral.find("player_detector") or peripheral.find("playerDetector")
    if not detector or not detector.getPlayersInRange then
        clearMarkers()
        clearScan()
        return
    end
    local getPlayer = detector.getPlayer or detector.getPlayerPos
    local ok, nearby = pcall(detector.getPlayersInRange, MARKER_RANGE)
    if not ok and MARKER_RANGE > 32 then
        ok, nearby = pcall(detector.getPlayersInRange, 32)
    end
    if not ok and MARKER_RANGE > 16 then
        ok, nearby = pcall(detector.getPlayersInRange, 16)
    end
    if not getPlayer or not ok or type(nearby) ~= "table" then
        clearMarkers()
        clearScan()
        return
    end

    local ownerName = type(owner.name) == "string" and owner.name:lower()
    local visible, inScanRange = {}, {}
    local candidate, bestAngle
    local yaw, pitch = math.rad(owner.yaw or 0), math.rad(owner.pitch or 0)
    local fx, fy, fz = -math.sin(yaw) * math.cos(pitch), -math.sin(pitch), math.cos(yaw) * math.cos(pitch)
    for _, name in ipairs(nearby) do
        local id = type(name) == "string" and name:lower()
        if id and id ~= ownerName and roster[id] then
            local found, pos = pcall(getPlayer, name)
            if found and type(pos) == "table" and type(pos.x) == "number"
                and type(pos.y) == "number" and type(pos.z) == "number"
                and (not owner.uuid or pos.uuid ~= owner.uuid)
                and (not owner.dimension or not pos.dimension or owner.dimension == pos.dimension) then
                local distance = (pos.x-owner.x)^2 + (pos.y-owner.y)^2 + (pos.z-owner.z)^2
                if distance > 0 and distance <= 16 then
                    inScanRange[id] = true
                    local dx, dz = pos.x - owner.x, pos.z - owner.z
                    local eyeY = owner.y + (tonumber(owner.eyeHeight) or 1.62)
                    local alignment = scanAlignment(dx, dz, pos.y, eyeY, fx, fy, fz)
                    if alignment >= 0.85 and (not bestAngle or alignment > bestAngle) then
                        candidate, bestAngle = id, alignment
                    end
                end
                if distance > 0 and distance <= MARKER_RANGE^2 then
                    local y = pos.y + 2.3
                    local rotX, rotY = faceViewer(owner, pos.x, y, pos.z)
                    local marker = markers[id]
                    if marker then
                        if marker.setPos then
                            marker.setPos(pos.x, y, pos.z)
                        else
                            marker.setX(pos.x)
                            marker.setY(y)
                            marker.setZ(pos.z)
                        end
                        marker.setRotX(rotX)
                        marker.setRotY(rotY)
                    else
                        local properties = {
                            gui = false, x = pos.x, y = y, z = pos.z,
                            radius = 0.12, color = C.green, rotX = rotX, rotY = rotY
                        }
                        markers[id] = overlay.createCircle(properties)
                    end
                    visible[id] = true
                end
            end
        end
    end
    updateScan(candidate, inScanRange, clock)
    for name, marker in pairs(markers) do
        if not visible[name] then removeMarker(name, marker) end
    end
end

local function notify(message)
    state.notice = message
    state.noticeUntil = os.clock() + 3
end

local function bar(value, maximum, size)
    maximum = math.max(maximum or 1, 1)

    local ratio = math.max(
        0, math.min(1, value / maximum)
    )

    local filled = math.floor(ratio * size + 0.5)

    return "[" ..
        string.rep("|", filled) ..
        string.rep(".", size - filled) ..
        "]"
end

local function heading(yaw)
    return (yaw + 180) % 360
end

local function direction(yaw)
    local dirs = {
        "N", "NE", "E", "SE",
        "S", "SW", "W", "NW"
    }

    local index =
        math.floor((heading(yaw) + 22.5) / 45) % 8

    return dirs[index + 1]
end

local function uptime()
    local t = math.floor(os.clock() - start)

    return string.format(
        "%02d:%02d:%02d",
        math.floor(t / 3600),
        math.floor(t / 60) % 60,
        t % 60
    )
end

local function nightVision()
    return nv and nv.isNightVisionEnabled() or false
end

local function toggleNightVision()
    if not nv then
        notify("NIGHT VISION MODULE MISSING")
        return
    end
    nv.enableNightVision(not nightVision())

    notify(
        nightVision()
        and "NIGHT VISION ENABLED"
        or "NIGHT VISION DISABLED"
    )
end

--========================================
-- CREATE HUD ELEMENTS
--========================================

if overlay.createRectangle then
    local function panel(x, y, width, height, color, opacity)
        local ok, object = pcall(overlay.createRectangle, {
            gui = true, x = x, y = y, sizeX = width, sizeY = height,
            color = color, opacity = opacity, enabled = false
        })
        if ok and object and object.setEnabled and object.setColor then
            chrome[#chrome + 1] = object
        end
    end
    panel(X - 4, Y - 4, 154, 2 * LINE + 5, C.panel, 0.62)
    panel(X - 4, Y + 2 * LINE + 5, 154, 12 * LINE + 4, C.panel, 0.43)
    panel(X - 4, Y + 2 * LINE + 1, 154, 1, C.cyan, 0.9)
end

create("title", X, Y, "", C.cyan)
create("subtitle", X, Y + LINE, "", C.gray)

for i = 1, 12 do
    create(
        "line" .. i,
        X,
        Y + (i + 2) * LINE,
        "",
        C.white
    )
end

create("status", X, Y + 15 * LINE, "", C.green)
create("warning", X, Y + 16 * LINE, "", C.red)
create("notice", X, Y + 17 * LINE, "", C.yellow)

--========================================
-- BOOT SEQUENCE
--========================================

local wearerCache = {}
local function validPlayerName(name)
    return type(name) == "string" and #name >= 3 and #name <= 16
        and name:match("^[%w_]+$") and name:lower() ~= "player"
end

local function wearerName(owner, candidates)
    if not owner then return end
    local uuid = type(owner.uuid) == "string" and owner.uuid:lower()
    if uuid and wearerCache.uuid == uuid and wearerCache.name then return wearerCache.name end
    if validPlayerName(owner.username) then return owner.username end
    if validPlayerName(owner.playerName) then return owner.playerName end
    if not uuid then return validPlayerName(owner.name) and owner.name or nil end

    local now = os.clock()
    if not candidates and wearerCache.uuid == uuid and now < (wearerCache.retry or 0) then return end
    local detector = peripheral.find("player_detector") or peripheral.find("playerDetector")
    local getPlayer = detector and (detector.getPlayer or detector.getPlayerPos)
    if getPlayer then
        local names = candidates
        if not names and detector.getPlayersInRange then
            local ok, nearby = pcall(detector.getPlayersInRange, 4)
            if ok and type(nearby) == "table" then names = nearby end
        end
        for _, name in ipairs(names or {}) do
            if validPlayerName(name) then
                local ok, player = pcall(getPlayer, name)
                if ok and type(player) == "table" and type(player.uuid) == "string"
                    and player.uuid:lower() == uuid then
                    wearerCache = {uuid = uuid, name = name}
                    return name
                end
            end
        end
    end
    if validPlayerName(owner.name) then return owner.name end
    wearerCache = {uuid = uuid, retry = now + 1}
end

local greetedWearer

local function readWearer()
    local ok, owner = pcall(sg.getOwner)
    if ok and type(owner) == "table" then return owner end
end

local function boot()
    clear()

    set("title", "N E X C O R E")
    set("subtitle", "VISION OS v1.0")

    local checks = {
        "Initializing overlay...",
        "Loading telemetry...",
        "Loading night vision...",
        "Initializing hotkeys...",
        "Checking modem...",
        "Starting interface..."
    }

    for i, message in ipairs(checks) do
        set("line" .. i, message)
        sleep(0.35)
        set("line" .. i, message .. " OK")
    end

    set("line8", "SYSTEM INITIALIZED")
    local owner = readWearer()
    local ok, name = pcall(wearerName, owner)
    if not ok then name = nil end
    if name then greetedWearer = owner.uuid or name end
    set("status", name and ("WELCOME, " .. name) or "VISION READY")

    sleep(1.5)
    clear()
end

--========================================
-- STANDARD HUD
--========================================

local lineColors = {}
local function tintLine(index, color)
    if lineColors[index] == color then return end
    local element = elements["line" .. index]
    if element and element.setColor then
        element.setColor(color)
        lineColors[index] = color
    end
end

local deviceRows = {}
local nextDevices = 0
local deviceLabels = {
    overlay = "DISPLAY", modem = "MODEM", keyboard = "KEYBOARD",
    night_vision = "NIGHT VISION", hotkey = "HOTKEY", player_detector = "PLAYER SCANNER",
    inventory_manager = "INVENTORY", rfid_scanner = "RFID SCANNER",
    distance_detector = "DISTANCE", environment_detector = "ENVIRONMENT"
}

local function deviceType(id)
    return tostring(id):gsub("^.*:", ""):gsub("(%l)(%u)", "%1_%2"):lower():gsub("_module$", "")
end

local function deviceLabel(kind)
    return deviceLabels[kind] or kind:gsub("_", " "):upper()
end

local function probe(device, method, expected)
    if not device or type(device[method]) ~= "function" then return false end
    local ok, result = pcall(device[method])
    return ok and type(result) == expected
end

local function refreshDevices(now)
    if now < nextDevices then return end
    nextDevices = now + 1
    local rows, seenModules = {}, {}
    local modules = sg.modules
    nv = modules["advancedperipherals:night_vision"] or modules.nightVision
    keyboard = modules["advancedperipherals:keyboard"] or modules.keyboard
    for key, module in pairs(modules) do
        if type(module) == "table" then
            local id = key
            if type(module.getId) == "function" then
                local ok, value = pcall(module.getId)
                if ok and type(value) == "string" then id = value end
            end
            local kind = deviceType(id)
            if not seenModules[kind] then
                seenModules[kind] = true
                local verified = (kind == "overlay" and probe(module, "getGuiSize", "number"))
                    or (kind == "night_vision" and probe(module, "isNightVisionEnabled", "boolean"))
                    or (kind == "keyboard" and probe(module, "isCapturingKeys", "boolean"))
                rows[#rows + 1] = {label = deviceLabel(kind), state = verified and "OK" or "FOUND", kind = kind}
            end
        end
    end
    local names = peripheral.getNames()
    table.sort(names)
    for _, slot in ipairs(names) do
        local id = peripheral.getType(slot)
        local kind = deviceType(id)
        if id and not seenModules[kind] then
            local wrapped = peripheral.wrap(slot)
            local status = kind == "modem" and probe(wrapped, "isWireless", "boolean") and "READY" or "FOUND"
            rows[#rows + 1] = {label = deviceLabel(kind), state = status, kind = kind, slot = slot}
        end
    end
    table.sort(rows, function(a, b)
        local function priority(entry)
            if entry.kind == "overlay" then return 1 end
            if entry.kind == "modem" then return 2 end
            return 3
        end
        if priority(a) ~= priority(b) then return priority(a) < priority(b) end
        if a.label ~= b.label then return a.label < b.label end
        return (a.slot or "") < (b.slot or "")
    end)
    deviceRows = rows
end

local mechWidth, mechHeight = 480, 270
local mechFrames = {}
local function mechRect(id, color, opacity)
    if not overlay.createRectangle then return end
    local ok, object = pcall(overlay.createRectangle, {
        gui = true, x = 0, y = 0, sizeX = 1, sizeY = 1,
        color = color, opacity = opacity, enabled = false
    })
    if ok and object and object.setEnabled then
        mechFrames[id] = {object = object}
    end
end

local mechScale, compassScale = 0.66, 0.86
local mechTop, mechSide = 0, 0

local function isCompass(id)
    id = id:lower()
    return id:match("^brand") or id:match("^compass") or id:match("^bearing")
end

local function scaleMech(id, x, y)
    local middle = mechWidth / 2
    if isCompass(id) then
        return middle + (x - middle) * compassScale, mechTop + (y - mechTop) * compassScale
    end
    local edge = x < middle and 12 or mechWidth - 15
    return edge + (x - edge) * mechScale, mechSide + (y - mechSide) * mechScale
end

local function positionFrame(id, x, y, width, height)
    local frame = mechFrames[id]
    if not frame then return end
    local o = frame.object
    x, y = scaleMech(id, x, y)
    local scale = isCompass(id) and compassScale or mechScale
    width, height = width * scale, height * scale
    if x ~= frame.x or y ~= frame.y or width ~= frame.width or height ~= frame.height then
        o.setX(frame.texture and x or x + width / 2)
        o.setY(frame.texture and y or y + height / 2)
        o.setSizeX(width)
        o.setSizeY(height)
        frame.x, frame.y, frame.width, frame.height = x, y, width, height
    end
    if not frame.visible then
        o.setEnabled(true)
        frame.visible = true
    end
end

hideMechFrames = function()
    for _, frame in pairs(mechFrames) do
        if frame.visible then
            frame.object.setEnabled(false)
            frame.visible = false
        end
    end
end

local armorSkins = {
    vitals = "iVBORw0KGgoAAAANSUhEUgAAALgAAACWCAYAAABtlUKBAAADsElEQVR42u3dv2sTcRjA4fdCWnAogS61Dop/hS3o2Ex20OIm6GYbFAoigpODi4ggCLXdqnST4NC6pKNC65/gIKLir6VQulUHp4S0ps3dmcZceZ4ppmdTjk9fLpfrfZPIYaQyuhvQZzvbW8NZ/09J3BRFnvaSvC9Qq80N2eX0y8LCs195JnlJ3BRBe3NZJnmSN+5GYz0iIu7eubVt93MUHj56Wmk+rlanck3y5F/ihn7KE3lJ3BRFs70shytJt7gf3L/b+mbLK/U920xOTtjrHLmNjc3ckzzpFvfjJ4ut52/Pz7YiFzdFiLyc51xje9xrq6s/7X6OysXp6bFmc+2RNxrrUa1ORa02N9SMfKQyurs/8lLWU4Hipp/aG9t/1JDmmDzp9oby+tWZ1sbvP3wVN/91kmc9XEnSni0xuSli5Im4Oc6Rl8TNcT4mLzlbwnGKPPJcbCVuBjnynl4PDkUicAQOAgeBg8BB4CBwBG4XIHAQOAgcBA69Uk674YXz58bsLgbFm7fvXE0IqSf42uuGvcXAqFQqjsGhnOE3xl/1EM6igMBB4CBwEDgCB4GDwEHgIHAQOAgcgYPAQeAgcBA4CBzi3/9krZPPnz6etAvphdNnzv4wwUHgIHAEDgIHgYPAQeAQ/fug56hOzoMJDlZ4IKzwACa4FR4IKzyAFR4gnEUBgYPAETgIHAQOAgeBg8BB4AgcBA4CB4GDwEHgEO4PTrg/ODhEAYGDwEHgIHAQOAIHgUO4AT6Y4CBwsMIDYYUHExwTPKzwQFjhAazwAOEsCggcBA4CR+AgcBA4CBwEDgIHgSNwEDgIHAQOAgeBg8AROIT7okC4Lwq4LwqE+6KA+6KACY7AQeAgcBA4CBwEDpkDvzg97ToUBkraJg8NfGNjU+QMdNztjR4a+MLCs18REdXqlMgpZNzNdpstR0SUdra3hkXOcYx7Z3trOGn+Y6Qyutt8XKvNDUVENBrre77J5ORE6/Ha6qprUzjQyxu/Ow7CK0vln73YZvPEzYiIWF6px+LM944/w7l7X5Kk/QmRU4S4ryyV21/rwLj/epPpcIWiTO40cUdEJJ02yDrJISLi2qlXHZ9//u1ST7aZrY/H9asz8fjJYqq4DzxNmHWSQ78sr9Tj9vxs6u2Tw76YZpJDRBz4Rm+2Pt7TbarVqbg88iLV9O76QU+aSQ6DGneqj+pFTlHj7nqI0u1wBfpp/4c40curCTtNchjkuDNN8E6THPotS9y5rgfP+gLwv+KOiPgD2LTYxC/X6FwAAAAASUVORK5CYII=",
    devices = "iVBORw0KGgoAAAANSUhEUgAAALgAAACECAYAAAAji+ERAAADKklEQVR42u3asUpbYRiA4e8EFToEwUXsjVQvwEw6tOIm1K0aWhCkCJ06dClFEApRN1vcSuigU7wAvYUOnUpbXARx0w6dEqJNzDmnMebI80wx/iby8/Lx5+QkkUN5fOIyYMAuzs/Gsv5NSdwURZ72krxvUK2ujtpyBqVW277KM8lL4qYI2pvLMsmTvHE3GkcREbHx+tW57ecuvP/wcbz5uFKZzTXJk/+JGwYpT+QlcVMUzfayHFeSXnG/e7vRerG9/fq1NTMz03adO3d8fJJ7kie94t7c2mk9v7620opc3BQh8pE81xrb4z48ODi1/dyVufn5yWZz7ZE3GkdRqcxGtbo62oy8PD5xeTPyUtZLgeJmkNobu3lqSHMmT3p9oFxeWmgt/vb9p7i510me9biSpL1aYnJTxMgTcfOQIy+Jm4d8Ji+5WsJDijzy3GwlboY58r7eDw5FInAEDgIHgYPAQeAgcARuCxA4CBwEDgIHgYPAETgIHAQOAgeBg8BB4AgcBA4CB4GDwEHgIHAEDgIHgYPAQeAgcBA4AgeBg8BB4CBwEDgIHIGDwEHgIHAQOAgcBI7AQeAgcBA4CBwEDgJH4CBwEDgIHAQOAgeBI3AQOAgcBA4CB4GDwBE4CBwEDgIHgYPAQeAIHAQOAgeBg8BB4CBwBA4CB4GDwEHgIHAQOAIHgYPAQeAgcBA4CByBdzE3Pz9pqxgmaZu8NfDj4xORM9Rxtzd6a+C12vZVRESlMityChl3s91myxERpYvzszGR8xDjvjg/G0uaP5THJy6bj6vV1dGIiEbj6NqLzMxMtx4fHhyc2nK6+fLiT8dBuLg7ctqPNSePXkZExN5+PXYWfnf8H568+ZEk7U+InCLEvbg70v5eXeP+50Om4wpFmdxp4o6ISDotyDrJISLi+eOvHZ//9OtpX9as1KdieWkhNrd2UsXd9TJh1kkOg7K3X4/1tZXU65PbfplmkkNEdP2gt1Kf6uuaSmU2npU/p5rePb/oSTPJYVjjTvVVvcgpatw9jyi9jiswSDe/xIl+3k3YaZLDMMedaYJ3muQwaFniznU/eNY3gPuKOyLiLzuwsFzIoLgPAAAAAElFTkSuQmCC",
    compass = "iVBORw0KGgoAAAANSUhEUgAAAcwAAAAkCAYAAAAEuwrdAAAC90lEQVR42u3dMWsaYRzH8d8dWihFhCySvoG+hDQvwJvi0Ei3QLPVSAqBUAKZOnRIKYJQMLppyFYkQzqZF6BvoUOn0pYsgdAt6dCldzmtendPD+uT+34m0UcP/gn8+D/PPc85MlAortwIAABL/by+epD0Oy5hCQDIGpMsc0wvUK/v5Ck5AMA2rdbxrUmn6RKWAIAsCWdYkk7TMQ3LweBCknTw+tU15QcALLN37z8U/deeVzbqNJ1/CUsAAGxkEpouYQkAyBo/y5JMzzpRYfn2zUHwY93T/tiY9fWnVB0AYI3hcGTcaTpRYdlotoP39/dqQWgSlgCALIVmzmRvSjgsP52fX1J+AMCy26hUSn6GhUNzMLiQ55VVr+/k/dAsFFduJkPTTbp1hLAEANgonFmTs6Rx1jSdqBt8treqweDPX74RlgCAe9FpSsmmZ524d8PSWQIAshyaDmEJACA0o0PTJSwBAGJNU1Frmi53wwIACM3o7ZJu0h/EnV7nqNTrHJWoBPWgHtSDethbj7gZ5/JnAgCAwAQAgMAEAGCpAjN86y0AALqn20uMAzO8L8U0NE0Xck2+t8hracEL2zbUkXr8v5pQD/v+r6jH8u/FnBmY/uZMf7NmmqEJAID1BxeET2MnNAEAhOX0o/Fy/gv/iLxW6/i2Xt/Je1557NSf4XAUbOrcqFRK7M0EACzCx5e/pjZqzzu5S/MxZ8GrJ1u7kqTuaV/t6g9JJ5KkzYNHwSk/a4dXd1OydJoAgGyE5dgYNZptNZrtP2H5t7XDr440cdMPoQkAyEpYjh7uhq81Nyyl0PMwFfEg6XmHsgMAkKYXj8+mvt/7/iyVMbX+qra3qmo027HCcua2kqSdJgAAtume9rW/V4s93pn3YZxOEwCANM1aS6z1V1Md43llbRZOYnWXkQcXxOk0AQC472EZ62g8QhMAkPWwlCKmZBUxPQsAgI0mDyVQmk8rmdZpAgCQhbBM1GFO6zQBALBVkrA0eh5m0gsAAGB7WErSbymdLs1Z+rI2AAAAAElFTkSuQmCC",
    brand = "iVBORw0KGgoAAAANSUhEUgAAAKQAAAAcCAYAAADvLBRZAAACKklEQVR42u2cQUsCQRiGv1ks6CBCKkv9keoHuKc8lHQL8pYuBYKE0KlDlwhBCMxuFt5COthp+wH6Fzp0ioolDaRbdegQI5PtujPTKhbvc5JlcmJ4eGfmG2cZaRCNzb8RAAG89l9mVf/GgIxgXOi4wnQ7sO38DIYc+FGtnr7rJKUBGcE4EB1RSUqmK6Pj3BARUWlvt4/hB0RER8cnMf7ZslJaScl+IyMAo9CR0oCMYFxwV1SmbxYk4+FBafBl9UbzW5uVlWWMOvhBu93RTkoWJGO5Uhs8LxZyAykhIxiHlBGd2pEo43Wr5WL4AWc1nTa5I6KUjnNDlpUi287PcCmjsfm3YSkN1dIOZASjEJ0YnkVl1pQsaAOT3cwMGt/ePUBGoJSUfPrudZ/deCJpBk3fbJSMPHZ73WdX7AQyAhUpuS/xRNLkTvlJybiMXmUdHrkQEIQpqLi2HBbTwDCBaQJTNpiuKVvmVIYvSLHD/r9cbn+YXs83ziJuGG06cztE9HW4Uss8ef4PS/v3jKkeFUJKyKjRRuzLV8Yfa0ixSMmjlEerVwVe3NoDyDgqGWVkDDw6lE1K8DfZWrzyfH7+uBZKm1xzgbKbGSpXalIy+u6yVZMSAD/qjSYVC7lwrjDg52f/F7+NRa65EGoby0rRevRCKh0D65AySQkgY1gyShXGISVknJSMSrcOcckL0ARuHho6l77FjgAI8xosI7woAND0vL3CmMTrMQBklOUTFEaaF+5L8ZEAAAAASUVORK5CYII=",
    alt = "iVBORw0KGgoAAAANSUhEUgAAAGAAAAC+CAYAAADKrApnAAADXElEQVR42u3bsUuUcRzH8e9zqNAgD7iI/SMq1OhNOZS4BbWlR4EgETQ1tEQEQWC6WbjF0aAt51ig/QkNTVHhIoibNTTddWfn3fM8Pmrq6z1d9uTF53W/u1MriQINpyMHoX/a39sdyvtnKsYvryLbJEXvoFabHzT535aWXv8qchIqxi+n9k3ynISk6PiNxmZERDx6+GDvso7+7PmrtHm7Wp0qdBKS44yvzoogVIxfXs1t8jwdJf3Gf/rkUeuTra7VO66ZnJywekRsbW0XPglJv/FfvFxufXxxYa6FYPxyEAaKvJdtH39jfX3nMg9/Y3p6tLlJO0KjsRnV6lTUavODTYThdOTgMEIl71tN43fWvsHhZ4UsrwlJvxfcu7dnWhd/+frd+H1OQt6noyTrux2P/JNBSIx/tggV45/ta0LFu53TRSj0zTjjHw+h1J8HqNwAAAAgAAAEAIAAABAAAAIAQAAACAAAAQAgAAAEAIAAABAAAAJwcRrIeuH1a+Oj5srex0+f/evoC3UCNj40rJWjNE29BlyoE5Cmqf8l410QAAEAIAAABACAAAAQAAACAEAAAAgAAAEAIAAABACAAAAQAAACAEAAAAgAAAEAIAAABACAAAAAYAIAAAQAgAAAEAAAAgBAAAAIAAABACAAAAQAgAAAEAAAAgBAAAAIAAABACAAAAQAgAAAEAAAAgBAAAAIAAABACAAAAQAgAAAEAAAAgBAAAAIAAABAABAAAAIAAABACAAAAQAgAAAEAAAAgAgIm5MT4+aKl9ZN+sJsLW1DeGY47dv2BNgaen1r4iIanUKwgmN39y2uXVERGV/b3cIwtmMv7+3O5Q0fzGcjhw0b9dq84MREY3GZscnmZycaN3eWF/fOc9jvbv3u+sDaXZlYKeMa7av3I+IiNW1eizP/Oz6dxh//C1J2j9wWRBOevzZlYH2+zpy/H9ehC/D09FpPfKzjB8RkXS7IO9JOC/dufq+68ff/LhZyjVz9bG4e3smXrxczjT+kW9D854E/W11rR6LC3OZr096/WaWk3BeOuqFcK4+Vuo11epU3Bp+m+nR3/cLsSwnwfjFx8/0rYjzjvA/j9/3Kajf05E6O/xFVqnfDe12EnS88XOdgG4nQb0fqCfy84C8d2D83v0BxX+4PPSt3kIAAAAASUVORK5CYII=",
    vel = "iVBORw0KGgoAAAANSUhEUgAAAGAAAAC+CAYAAADKrApnAAADXElEQVR42u3bsUuUcRzH8e9zqNAgD7iI/SMq1OhNOZS4BbWlR4EgETQ1tEQEQWC6WbjF0aAt51ig/QkNTVHhIoibNTTddWfn3fM8Pmrq6z1d9uTF53W/u1MriQINpyMHoX/a39sdyvtnKsYvryLbJEXvoFabHzT535aWXv8qchIqxi+n9k3ynISk6PiNxmZERDx6+GDvso7+7PmrtHm7Wp0qdBKS44yvzoogVIxfXs1t8jwdJf3Gf/rkUeuTra7VO66ZnJywekRsbW0XPglJv/FfvFxufXxxYa6FYPxyEAaKvJdtH39jfX3nMg9/Y3p6tLlJO0KjsRnV6lTUavODTYThdOTgMEIl71tN43fWvsHhZ4UsrwlJvxfcu7dnWhd/+frd+H1OQt6noyTrux2P/JNBSIx/tggV45/ta0LFu53TRSj0zTjjHw+h1J8HqNwAAAAgAAAEAIAAABAAAAIAQAAACAAAAQAgAAAEAIAAABAAAAJwcRrIeuH1a+Oj5srex0+f/evoC3UCNj40rJWjNE29BlyoE5Cmqf8l410QAAEAIAAABACAAAAQAAACAEAAAAgAAAEAIAAABACAAAAQAAACAEAAAAgAAAEAIAAABACAAAAAYAIAAAQAgAAAEAAAAgBAAAAIAAABACAAAAQAgAAAEAAAAgBAAAAIAAABACAAAAQAgAAAEAAAAgBAAAAIAAABACAAAAQAgAAAEAAAAgBAAAAIAAABAABAAAAIAAABACAAAAQAgAAAEAAAAgAgIm5MT4+aKl9ZN+sJsLW1DeGY47dv2BNgaen1r4iIanUKwgmN39y2uXVERGV/b3cIwtmMv7+3O5Q0fzGcjhw0b9dq84MREY3GZscnmZycaN3eWF/fOc9jvbv3u+sDaXZlYKeMa7av3I+IiNW1eizP/Oz6dxh//C1J2j9wWRBOevzZlYH2+zpy/H9ehC/D09FpPfKzjB8RkXS7IO9JOC/dufq+68ff/LhZyjVz9bG4e3smXrxczjT+kW9D854E/W11rR6LC3OZr096/WaWk3BeOuqFcK4+Vuo11epU3Bp+m+nR3/cLsSwnwfjFx8/0rYjzjvA/j9/3Kajf05E6O/xFVqnfDe12EnS88XOdgG4nQb0fqCfy84C8d2D83v0BxX+4PPSt3kIAAAAASUVORK5CYII=",
    coords = "iVBORw0KGgoAAAANSUhEUgAAAMoAAAA4CAYAAAC8P2e6AAACp0lEQVR42u3dv2vUYBjA8ecNV8HheKFLqf9ILbTjZbKDHt0KdvN6WCgUKTg5uIgUCkK9blW6yeHQuqRjhdY/wcFJtHQRilt1cJAcr2fi+8NwNHm/n0lq7JWQr0+Su75REqCtp68EqKnvl99u+P6bhEgQm5BjWIW+QL+/NsUuR93s7r78ETJZEiJBTMxj12eyqNBIsuxYRES2Hq1fsvtxnT17/kLnf07TTtBkUf8TCVBHIbEkRILY5Mewz2mYskXy9MnW6JvtHwz/2GZ+/jZ7HbVxenoWPFmULZLtncHo65sbvVEsRIKYYmmF3GM2Izk6PLxg9+O6u7O0NJMfu2YsWXYsadqRfn9tKo+lraevxmNJfG8BEwnqyDxWx8+GXK5ZlO3CfXWlO9r446cvRIJGTBbf0zDleneLSYKYY1FEAmKxx5IQCbhmsV+zJNzdArHY3+5IfL8h0NRYKv19FCBGhAIQCkAoAKEAhAIQCkAoAKEAIBQgWMt1w8WFuRl2F5rm5P0HPsICTHyiHL3L2FtoHK011yjAxCeK1pqP2kO46wWAUABCAQgFIBSAUABCAQgFgHco5vKTgDR0adXgUMw1WYkFMa0/XBpKviBxvkAxsYBFuo1Fus0nCxELiKTksQ/i8QRgFu3GpL158LPwP+blvdZFFduc3XwoIr8f5Dvonhf+DHOPPyvl+7hsYkFTIlnea5mvVRrJXxfznIYhtkniEomI5fHZrpMFqNL9W28Lv/7q691KtukNZ2V1pSvbOwOnSEpvD/tOFqBu9g+GsrnRc95e/esvXSYLUKWyC+recLbSbdK0I/far52mifUNR5fJAjQ9EqePsBALYo/EeuplOw0D6mj8zUSp8tPDRZMFiCESr4lSNFmAuvKJJOj3UXxfAKh7JCIivwCXzbcwmMKIPgAAAABJRU5ErkJggg==",
    bearing = "iVBORw0KGgoAAAANSUhEUgAAAFMAAAAbCAYAAAAAubMBAAABmklEQVR42u2asUoDQRCGZwdiSCEBSWm5YOFzmPdImYMrUoiChVgIikWKg1jmPeJzWAgpLYMQLI5oYzVhc97u7c6dFrM71d1xd8t8/Ds7O7MKGHY8PPkC4fa5/TgK/QYTyO78VNwBsmzakwpysXj+5igUE8jfZvoXolDFBblavQAAwNVlvpUA8PGpGNL1eHzBUqhqA1KycYBiAllv5GfIlFdtQM7yiTiI82LJVigmkOD0K0Shqi3Ih9ubUgrI67v7QRuFog/I3WZdSgdZ9cf0c7dZlz4KRRfI87PTgx9KBmkDagqJeNiAIj2gF7TWB1O7DqBUkC4/iQNxIU5ZNu0RUAxNf6SD9PHTNuXRDKIUXCnYNgVpyeby07YYqaaYOS+W+7hhDiBZoXV+9kd6MMsn8Pr2bl3VsW6ZpxfpQ/qZmS5IVWg1PeqP9P7eBTLlmR3nmSrtgLrbUmJTyd62KFUHTHvzhhJczFUjThkOfZtKPmlTqmeCf5cuFqB/VmmPsQfEbaohp49sDpRAMlu9MfXNOQcR8D9OOsRyouMHKKZmkCbFgj4AAAAASUVORK5CYII=",
}

local function decodeArmor(encoded)
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local values = {}
    for i = 1, #alphabet do values[alphabet:sub(i,i)] = i-1 end
    local bytes = {}
    for i = 1, #encoded, 4 do
        local a,b,c,d = encoded:sub(i,i),encoded:sub(i+1,i+1),encoded:sub(i+2,i+2),encoded:sub(i+3,i+3)
        local n = values[a]*262144 + values[b]*4096 + (values[c] or 0)*64 + (values[d] or 0)
        bytes[#bytes+1] = string.char(math.floor(n/65536))
        if c ~= "=" then bytes[#bytes+1] = string.char(math.floor(n/256)%256) end
        if d ~= "=" then bytes[#bytes+1] = string.char(n%256) end
    end
    return table.concat(bytes)
end

local function makeArmor(id)
    if not overlay.createTexture then return false end
    local ok, o = pcall(overlay.createTexture, {
        gui=true, x=0, y=0, sizeX=1, sizeY=1, color=0xffffff, opacity=1, enabled=false
    })
    if not ok or not o then return false end
    local loaded, result = pcall(function()
        assert(o.setSizeX and o.setSizeY and o.setEnabled and o.setX and o.setY)
        return o.load(decodeArmor(armorSkins[id]))
    end)
    if loaded and result ~= false then
        mechFrames[id] = {object=o, texture=true}
        return true
    end
    pcall(function() overlay.removeObject(o.getId()) end)
    return false
end

local ivory, amber, cyan = 0xeee5d2, 0xffb329, 0x36d9ec
for _, id in ipairs({"vitals", "devices", "compass", "brand", "alt", "vel", "coords", "bearing"}) do
    if not makeArmor(id) then
        mechRect(id .. "Body", 0x252526, 0.94)
        mechRect(id .. "Edge", 0x90908a, 1)
        mechRect(id .. "Accent", amber, 1)
    end
end
for _, id in ipairs({"altNeedle", "velNeedle"}) do mechRect(id, amber, 1) end
for _, id in ipairs({"hp", "air"}) do
    for i=1,8 do
        mechRect(id .. "Rail" .. i, 0x424b4b, 1)
        mechRect(id .. "Fill" .. i, cyan, 1)
    end
end
for i=1,6 do mechRect("deviceLight" .. i, 0xffffff, 1) end

local function frame(id, x, y, width, height)
    if mechFrames[id] then
        positionFrame(id, x, y, width, height)
    else
        positionFrame(id .. "Body", x, y, width, height)
        positionFrame(id .. "Edge", x, y, width, 1)
        positionFrame(id .. "Accent", x + width - 11, y + height - 3, 8, 1)
    end
end

local function meter(id, x, y, fraction)
    for i=1,8 do
        local offset = x+(i-1)*9
        positionFrame(id .. "Rail" .. i, offset, y, 8, 3)
        local fill = id .. "Fill" .. i
        local width = math.max(0, math.min(1, fraction*8-i+1))*8
        if width > 0 then
            positionFrame(fill, offset, y, width, 3)
        elseif mechFrames[fill] and mechFrames[fill].visible then
            mechFrames[fill].object.setEnabled(false)
            mechFrames[fill].visible = false
        end
    end
end

local labels = {"Brand", "Compass", "Bearing", "Vitals", "HP", "Oxygen", "NV", "Uptime",
    "System", "Alt", "Vel", "AltValue", "VelValue", "Pitch", "XYZ", "Warning", "Notice"}
for _, name in ipairs(labels) do create("mech" .. name, 0, 0, "", C.white) end
for i = 1, 6 do
    create("mechDevice" .. i, 0, 0, "", C.gray)
    create("mechDeviceState" .. i, 0, 0, "", C.gray)
    create("mechAltTick" .. i, 0, 0, "", C.gray)
    create("mechVelTick" .. i, 0, 0, "", C.gray)
end

local labelPositions = {}
local function mechText(id, x, y, value, color)
    x, y = scaleMech(id, x, y)
    local name = "mech" .. id
    local object = elements[name]
    local last = labelPositions[id]
    if not last or x ~= last.x or y ~= last.y then object.setX(x); object.setY(y) end
    if not last or color ~= last.color then object.setColor(color) end
    if not last and object.setFontSize then
        local size = 0.75
        if id == "System" or id:match("^Device") or id == "Pitch" or id == "XYZ" then
            size = 0.67
        end
        object.setFontSize(size * (isCompass(id) and compassScale or mechScale))
    end
    set(name, value)
    labelPositions[id] = {x=x, y=y, color=color}
end

local function mechView(p, speed, warning)
    if overlay.getGuiSize then
        local ok, w, h, scale = pcall(overlay.getGuiSize)
        if ok and type(w) == "number" and type(h) == "number" and w >= 240 and h >= 160 then
            if w >= 960 and type(scale) == "number" and scale > 1 then w, h = w/scale, h/scale end
            mechWidth, mechHeight = math.max(240, w), math.max(160, h)
        end
    end
    local w, h = mechWidth, mechHeight
    local left = 12
    local deviceStep = h >= 220 and 9 or 7
    local side = math.min(math.floor(h*0.28), math.floor(h*0.81)-82-5*deviceStep)
    local width, right, mid = 92, w-112, math.floor(w/2)
    local compassY = math.max(18, math.floor(h*0.12)-7)
    mechTop, mechSide = compassY, side
    local compassWidth = math.min(228, w-26)
    local angle = math.floor(heading(p.yaw) + 0.5) % 360
    local compassLeft = mid-compassWidth/2
    frame("brand", compassLeft-12, compassY-10, 103, 13)
    frame("compass", compassLeft, compassY, compassWidth, 17)
    frame("bearing", mid-18, compassY+16, 36, 13)
    mechText("Brand", compassLeft-6, compassY-7, "NEXCORE / VISION OS", ivory)
    local tape = {}
    for i = -1, 1 do tape[#tape+1] = direction((angle+i*45)%360-180) end
    mechText("Compass", mid-39, compassY+3, table.concat(tape, "       "), ivory)
    local bearing = string.format("%s %03d", direction(p.yaw), angle)
    mechText("Bearing", mid-#bearing*2.25, compassY+19, bearing, amber)

    frame("vitals", left, side, width, 69)
    mechText("Vitals", left+8, side+4, "VITALS", ivory)
    mechText("HP", left+8, side+16, string.format("HP   %.0f/%.0f", p.health,p.maxHealth), ivory)
    mechText("Oxygen", left+8, side+31, string.format("O2   %.0f%%", p.airSupply/math.max(1,p.maxAirSupply)*100), ivory)
    meter("hp",left+8,side+25,p.health/math.max(1,p.maxHealth))
    meter("air",left+8,side+40,p.airSupply/math.max(1,p.maxAirSupply))
    mechText("NV", left+8, side+47, "NV  "..(nightVision() and "ON" or (nv and "READY" or "ABSENT")), amber)
    mechText("Uptime", left+8, side+58, "UP  "..uptime(), ivory)

    local capacity = math.max(1, math.min(6, math.floor((h*0.9-side-85)/deviceStep)))
    local count = #deviceRows > capacity and capacity-1 or math.min(#deviceRows, capacity)
    frame("devices",left,side+72,width,13+math.min(#deviceRows,capacity)*deviceStep)
    mechText("System",left+9,side+76,"SYSTEM",ivory)
    local shortNames = {["PLAYER SCANNER"]="PLAYER SCAN", ["RFID SCANNER"]="RFID SCAN", ["SMART GLASSES"]="GLASSES"}
    for i=1,6 do
        local row = i<=count and deviceRows[i]
        local extra = i==capacity and #deviceRows>capacity
        local y = side+84+(i-1)*deviceStep
        local id = "deviceLight"..i
        local light = mechFrames[id]
        local color = row and (row.state == "FOUND" and amber or cyan) or ivory
        if light and row then
            if light.color ~= color then light.object.setColor(color); light.color = color end
            positionFrame(id,left+6,y+2,2,2)
        elseif light and light.visible then
            light.object.setEnabled(false)
            light.visible = false
        end
        mechText("Device"..i,left+12,y,
            row and (shortNames[row.label] or row.label):sub(1,12) or (extra and ("+"..(#deviceRows-count)) or ""),ivory)
        mechText("DeviceState"..i,left+64,y,row and row.state or "",color)
    end

    local gaugeH = math.min(96, math.floor(h*0.34))
    frame("alt",right,side,46,gaugeH)
    frame("vel",right+51,side,46,gaugeH)
    mechText("Alt",right+10,side+5,"ALT",ivory)
    mechText("Vel",right+61,side+5,"VEL",ivory)
    mechText("AltValue",right+9,side+13,string.format("%.0f",p.y),ivory)
    mechText("VelValue",right+60,side+13,string.format("%.1f",speed),ivory)
    local altTop = math.floor(p.y/20)*20+60
    local speedTop = math.max(5,math.ceil(speed/5)*5)
    local tickHeight = gaugeH-32
    for i=1,6 do
        local f=(i-1)/5
        local y=side+24+f*tickHeight
        mechText("AltTick"..i,right+11,y,string.format("| %3.0f",altTop-100*f),ivory)
        mechText("VelTick"..i,right+62,y,string.format("| %3.1f",speedTop*(1-f)),ivory)
    end
    positionFrame("altNeedle",right+5,side+27+(altTop-p.y)/100*tickHeight,5,2)
    positionFrame("velNeedle",right+56,side+27+(1-speed/speedTop)*tickHeight,5,2)
    frame("coords",right,side+gaugeH+3,97,24)
    mechText("Pitch",right+8,side+gaugeH+8,string.format("PITCH  %+.0f",p.pitch),amber)
    mechText("XYZ",right+8,side+gaugeH+16,string.format("X%.0f Y%.0f Z%.0f",p.x,p.y,p.z),ivory)
    mechText("Warning",left+5,side-21,warning,C.red)
    mechText("Notice",left+5,side-11,os.clock()<state.noticeUntil and state.notice or "",C.amber)
end


local function standardFallback(p, speed)
    tintLine(1, C.gray)
    tintLine(2, p.health <= p.maxHealth * 0.25 and C.red or C.green)
    tintLine(3, C.gray)
    tintLine(4, p.airSupply < p.maxAirSupply * 0.25 and C.amber or C.cyan)
    set("line1", "HEALTH")

    set("line2",
        bar(p.health, p.maxHealth, 16)
        .. string.format(" %.0f/%.0f",
            p.health, p.maxHealth)
    )

    local oxygen =
        p.airSupply / math.max(p.maxAirSupply, 1)

    set("line3", "OXYGEN")

    set("line4",
        bar(p.airSupply, p.maxAirSupply, 16)
        .. string.format(" %.0f%%", oxygen * 100)
    )

    set("line5", string.format(
        "HEADING: %s %.1f",
        direction(p.yaw), heading(p.yaw)
    ))

    set("line6", string.format(
        "SPEED: %.2f b/s", speed
    ))

    set("line7", string.format("X: %.2f", p.x))
    set("line8", string.format("Y: %.2f", p.y))
    set("line9", string.format("Z: %.2f", p.z))

    set("line10",
        "NV: " .. (nightVision() and "ON" or "OFF")
    )

    set("line11", "UPTIME: " .. uptime())
    set("line12", "NUM - : CHANGE PAGE")
end

--========================================
-- NAVIGATION HUD
--========================================

local function navigation(p, speed, verticalSpeed)
    set("line1", "NAVIGATION SYSTEM")

    set("line2", string.format(
        "HEADING: %s %.1f",
        direction(p.yaw), heading(p.yaw)
    ))

    set("line3", string.format(
        "PITCH: %.1f", p.pitch
    ))

    set("line4", string.format("X: %.3f", p.x))
    set("line5", string.format("Y: %.3f", p.y))
    set("line6", string.format("Z: %.3f", p.z))

    set("line7", string.format(
        "SPEED: %.2f b/s", speed
    ))

    set("line8", "DIMENSION:")
    set("line9", tostring(p.dimension))
    set("line10", "WAYPOINT: NOT SET")
    set("line11", string.format("VERTICAL: %+.2f b/s", verticalSpeed))
    set("line12", "NUM - : CHANGE PAGE")
end

--========================================
-- DIAGNOSTICS HUD
--========================================

local diagnosticsSince
local function diagnostics(p)
    diagnosticsSince = diagnosticsSince or os.clock()
    local pages = math.max(1, math.ceil(#deviceRows / 9))
    local page = math.floor((os.clock() - diagnosticsSince) / 4) % pages + 1
    set("line1", "DEVICES  " .. page .. "/" .. pages)
    for i = 1, 9 do
        local row = deviceRows[(page-1)*9+i]
        set("line"..(i+1), row and (row.label.." "..row.state..(row.slot and " / "..row.slot or "")) or "")
        tintLine(i+1, row and row.state ~= "FOUND" and C.green or C.white)
    end
    if #deviceRows == 0 then set("line2", "NO DEVICES DETECTED") end
    set("line11", "OK / READY: TESTED")
    set("line12", "FOUND: DETECTED")
end

local inputOpen, priorMouse = false, nil
local projection, projectionObject

local function closeInput()
    if priorMouse ~= nil then
        pcall(keyboard.setCaptureMouse, priorMouse)
        priorMouse = nil
    end
    if inputOpen then state.menu = false end
    inputOpen = false
end

local function hideProjection()
    if projectionObject then projectionObject.setEnabled(false) end
end

local function clearProjection()
    if projectionObject and projectionObject.getId and overlay.removeObject then
        overlay.removeObject(projectionObject.getId())
    else
        hideProjection()
    end
    projection, projectionObject = nil, nil
end

local function placeProjection(mode)
    local owner = sg.getOwner()
    if not owner then return end
    clearProjection()
    local yaw = math.rad(owner.yaw or 0)
    local distance = mode == "status" and 4 or 8
    projection = {
        mode = mode, dimension = owner.dimension,
        x = owner.x - math.sin(yaw) * distance,
        y = owner.y + 1.65,
        z = owner.z + math.cos(yaw) * distance
    }
    state.menu = false
    notify(mode == "status" and "STATUS PROJECTED" or "LANDMARK PROJECTED")
end

local function renderProjection(owner, speed)
    if not projection then return end
    local p = projection
    if p.dimension ~= owner.dimension then hideProjection(); return end
    local rx, ry = faceViewer(owner, p.x, p.y, p.z)
    if not projectionObject then
        projectionObject = overlay.createText({
            gui = false, x = p.x, y = p.y, z = p.z, rotX = rx, rotY = ry,
            center = true, fontSize = 0.035, shadow = true,
            color = p.mode == "status" and C.cyan or C.amber
        })
    end
    local distance = math.sqrt((owner.x-p.x)^2 + (owner.y-p.y)^2 + (owner.z-p.z)^2)
    local content = p.mode == "status"
        and string.format("NEXCORE STATUS  |  HP %.0f/%.0f  |  %.1f b/s", owner.health, owner.maxHealth, speed)
        or string.format("LANDMARK  |  %.1f blocks", distance)
    projectionObject.setRotX(rx)
    projectionObject.setRotY(ry)
    projectionObject.setContent(content)
    projectionObject.setEnabled(true)
end

local function drawMenu()
    set("title", "NEXCORE CONTROL")
    set("subtitle", "STATUS  /  NAV  /  [TOOLS]")

    for i = 1, 12 do
        set("line" .. i, "")
    end

    local first = math.max(1, state.selected - 9)
    for i = first, math.min(first + 9, #menu) do
        local prefix = i == state.selected and "> " or "  "
        set("line" .. (i - first + 1), prefix .. menu[i])
    end

    if inputOpen then
        set("line11", "SCROLL OR ARROWS: MOVE")
        set("line12", "LEFT: STATUS  RIGHT: NAV")
    else
        set("line11", "TAP: NEXT  |  HOLD: OPEN")
        set("line12", "LONG HOLD: BACK")
    end
    set("status", "MENU ACTIVE")
    set("warning", "")
end

local function cyclePage()
    state.page = state.page % #pages + 1
    notify("MODE: " .. pages[state.page])
end

local SUPPLY_BASE = "https://base.nocturnalsystems.us"
local supply, supplyObjects

local function supplyRequest(path, body)
    if not http then return nil, "HTTP unavailable" end
    local options = {url = SUPPLY_BASE .. path, redirect = false, timeout = 8}
    local ok, data, detail, failed
    if body then
        options.body = textutils.serializeJSON(body)
        options.headers = {["Content-Type"] = "application/json"}
        ok, data, detail, failed = pcall(http.post, options)
    else
        ok, data, detail, failed = pcall(http.get, options)
    end
    if not ok then return nil, "HTTP error: " .. tostring(data) end
    if not data then
        if failed then
            local status = failed.getResponseCode()
            local readOK, raw = pcall(failed.readAll)
            failed.close()
            if readOK and raw then
                local parsed, response = pcall(textutils.unserializeJSON, raw)
                if parsed and type(response) == "table" then
                    local message = response.error or response.message
                    if type(message) == "string" and message ~= "" then
                        return nil, "HTTP " .. tostring(status) .. ": " .. message
                    end
                end
            end
            return nil, "Base Control HTTP " .. tostring(status)
        end
        if body then return nil, "Delivery unconfirmed: " .. tostring(detail or "no reply") end
        return nil, tostring(detail or "Base Control unavailable")
    end
    local readOK, raw = pcall(data.readAll)
    data.close()
    if not readOK then return nil, "Could not read reply" end
    local parsedOK, result = pcall(textutils.unserializeJSON, raw)
    if not parsedOK or type(result) ~= "table" then return nil, "Invalid Base Control reply" end
    return result
end

local function closeSupply()
    supply = nil
    if supplyObjects then
        for _, object in pairs(supplyObjects) do
            if object.getId and overlay.removeObject then
                pcall(overlay.removeObject, object.getId())
            else
                pcall(object.setEnabled, false)
            end
        end
        supplyObjects = nil
    end
end

local function filterSupply()
    local query = supply.query:lower()
    supply.matches = {}
    for _, item in ipairs(supply.items) do
        if item.label:lower():find(query, 1, true) or item.id:lower():find(query, 1, true) then
            supply.matches[#supply.matches + 1] = item
        end
    end
    supply.selected = 1
end

local function resolveManager(pool, player)
    local manager
    if type(player) ~= "string" or player == "" then return end
    for _, entry in ipairs(pool.players or {}) do
        if type(entry.owner) == "string" and entry.owner:lower() == player:lower()
            and entry.online == true and type(entry.manager) == "string" and entry.manager ~= "" then
            if manager and manager ~= entry.manager then return end
            manager = entry.manager
        end
    end
    return manager
end

local function supplyPlayer(pool, owner)
    local candidates = {}
    for _, entry in ipairs(pool.players or {}) do
        if entry.online == true and validPlayerName(entry.owner) then
            candidates[#candidates + 1] = entry.owner
        end
    end
    return wearerName(owner, candidates)
end

local function openSupply()
    supply = {mode = "loading", query = "", items = {}, matches = {}, selected = 1}
    local session = supply
    local stateData, err = supplyRequest("/api/state")
    if supply ~= session then return end
    local pool = stateData and stateData.pool
    if type(pool) ~= "table" or type(pool.storage) ~= "table" then
        supply.mode, supply.result = "result", err or "Stock data unavailable"
        return
    end
    local owner = sg.getOwner()
    supply.owner = supplyPlayer(pool, owner)
    supply.wearer = owner and (owner.uuid or owner.username or owner.playerName or owner.name)
    supply.manager = resolveManager(pool, supply.owner)
    for _, item in ipairs(pool.storage) do
        if type(item.name) == "string" and type(item.count) == "number" and item.count >= 1 then
            local label = (item.name:match("^[^:]+:(.+)$") or item.name):gsub("_", " ")
            supply.items[#supply.items + 1] = {label = label, id = item.name, count = math.floor(item.count)}
        end
    end
    table.sort(supply.items, function(a,b) return a.label == b.label and a.id < b.id or a.label < b.label end)
    supply.mode = "browse"
    filterSupply()
end

local function drawSupply()
    local w, h = 480, 270
    if overlay.getGuiSize then
        local ok, width, height = pcall(overlay.getGuiSize)
        if ok and type(width) == "number" and type(height) == "number" and width > 0 and height > 0 then
            w, h = width, height
        end
    end
    local width = 156
    local x, y = math.max(4, w - width - 8), math.max(8, math.floor(h * 0.31))
    if not supplyObjects then
        supplyObjects = {}
        if overlay.createRectangle then
            supplyObjects.background = overlay.createRectangle({
                gui = true, x = x + width / 2, y = y + 47, sizeX = width, sizeY = 100,
                color = 0x091520, opacity = 0.88
            })
        end
        for i = 1, 10 do
            supplyObjects[i] = overlay.createText({
                gui = true, x = x + 6, y = y + (i - 1) * 9,
                color = i == 1 and C.cyan or C.white, content = "", shadow = true
            })
        end
    end
    local lines = {"SUPPLY TERMINAL"}
    if supply.mode == "loading" or supply.mode == "sending" then
        lines[3] = supply.mode == "loading" and "Loading stock..." or "Requesting delivery..."
    elseif supply.mode == "browse" or supply.mode == "search" then
        local searching = supply.mode == "search"
        lines[2] = "Search: " .. supply.query:sub(-15) .. (searching and "_" or "")
        local start = math.max(1, supply.selected - 4)
        for i = start, math.min(start + 4, #supply.matches) do
            local item = supply.matches[i]
            local count = tostring(item.count)
            lines[i - start + 3] = (i == supply.selected and "> " or "  ")
                .. item.label:sub(1, math.max(7, 21 - #count)) .. " " .. count
        end
        if #supply.matches == 0 then lines[3] = "No matching stock" end
        lines[8] = searching and "TYPE / ENTER: RESULTS" or "/ SEARCH / SCROLL"
        lines[9] = searching and "Esc: cancel search" or (supply.manager and "Click / Enter: select" or (supply.owner and "Manager offline or absent" or "Wearer not identified"))
    elseif supply.mode == "quantity" or supply.mode == "confirm" then
        lines[3] = supply.item.label:sub(1, 23)
        lines[4] = "Quantity: " .. supply.quantity
        lines[5] = "Send to " .. supply.owner:sub(1, 16)
        lines[7] = supply.mode == "quantity" and "Scroll to change amount" or "Confirm delivery?"
        lines[8] = supply.mode == "quantity" and "Click / Enter: review" or "Click / Enter: send"
        lines[9] = "Esc: back"
    else
        lines[2] = supply.resultHeading
        local message = supply.result or "No reply"
        for i = 1, 4 do
            lines[i + 2] = message:sub((i - 1) * 23 + 1, i * 23)
        end
        lines[8] = "Click / Enter: reload"
        lines[9] = "Esc: back"
    end
    for i = 1, 10 do supplyObjects[i].setContent(lines[i] or "") end
end

local function supplyInput(event, value)
    local select = (event == "key" and value == keys.enter)
        or (event == "player_mouse_click" and value == 0)
    local keyName = event == "key" and keys.getName and keys.getName(value)
    local edit
    if event == "char" or event == "paste" then
        if type(value) == "string" and value:match("^[%w _:%-]+$") then
            if event ~= "char" or supply.lastSearchKey ~= value:lower()
                or os.clock() - supply.lastSearchKeyTime > 0.15 then
                edit = value
            end
        end
        supply.lastSearchKey = nil
    elseif keyName == "space" or (keyName and keyName:match("^[%w]$")) then
        edit = keyName == "space" and " " or keyName
        supply.lastSearchKey, supply.lastSearchKeyTime = edit, os.clock()
    elseif event == "key_up" then
        supply.lastSearchKey = nil
    end
    local backspace = event == "key" and value == keys.backspace
    local delta = 0
    if event == "player_mouse_scroll" and type(value) == "number" and value ~= 0 then
        delta = value < 0 and 1 or -1
    elseif event == "key" and value == keys.down then delta = 1    elseif event == "key" and value == keys.up then delta = -1 end

    if event == "key" and value == keys.escape then
        if supply.mode == "search" then
            supply.query, supply.mode = supply.previousQuery or "", "browse"
            filterSupply()
        elseif supply.mode == "confirm" then supply.mode = "quantity"
        elseif supply.mode == "quantity" then supply.mode = "browse"
        else closeSupply() end
    elseif supply.mode == "search" then
        if edit or backspace then
            supply.query = edit and (supply.query .. edit):sub(1, 36) or supply.query:sub(1, -2)
            filterSupply()
        elseif select or delta ~= 0 then
            supply.mode = "browse"
        end
    elseif supply.mode == "browse" then
        if keyName == "slash" or (event == "char" and value == "/") then
            supply.previousQuery, supply.mode = supply.query, "search"
        elseif edit or backspace then
            supply.previousQuery, supply.mode = supply.query, "search"
            supply.query = edit and (supply.query .. edit):sub(1, 36) or supply.query:sub(1, -2)
            filterSupply()
        elseif delta ~= 0 then
            supply.selected = math.max(1, math.min(#supply.matches, supply.selected + delta))
        elseif select and supply.manager and supply.matches[supply.selected] then
            supply.item = supply.matches[supply.selected]
            supply.quantity, supply.mode = 1, "quantity"
        end
    elseif supply.mode == "quantity" then
        if delta ~= 0 then
            supply.quantity = math.max(1, math.min(supply.item.count, supply.quantity - delta))
        elseif select then supply.mode = "confirm" end
    elseif supply.mode == "confirm" and select then
        local session = supply
        local owner = sg.getOwner()
        local wearer = owner and (owner.uuid or owner.username or owner.playerName or owner.name)
        if not wearer or wearer ~= supply.wearer then
            supply.mode, supply.result = "result", "Glasses wearer changed. Reload Supply Terminal."
            return
        end
        supply.mode = "sending"
        local reply, err = supplyRequest("/api/pool/withdraw", {
            player = supply.manager, name = supply.item.id, count = supply.quantity
        })
        if supply ~= session then return end
        local message = reply and (reply.message or reply.error) or err
        supply.result = tostring(message or (reply and reply.ok and "Request accepted. Check inventory."
            or "Result unknown. Check inventory before trying again.")):gsub("[%c]", " "):sub(1, 92)
        supply.resultHeading = reply and reply.ok == true and "BASE CONTROL REPLY" or "DELIVERY NOT CONFIRMED"
        supply.mode = "result"
    elseif supply.mode == "result" and select then
        openSupply()
    end
end


local toolsDirectory = "/vision-tools/"
local toolEntries = {}
local toolToLaunch
local function loadToolEntries()
    local path = toolsDirectory .. "menu.txt"
    local file = fs.open(path, "r")
    local contents = "Clock=clock.lua"
    if file then
        contents = file.readAll() or ""
        file.close()
    end
    local used = {}
    for line in contents:gmatch("[^\r\n]+") do
        local label, name, mode = line:match("^%s*([^=]+)%s*=%s*([%w_%-]+%.lua)%s*|%s*(%a+)%s*$")
        if not label then
            label, name = line:match("^%s*([^=]+)%s*=%s*([%w_%-]+%.lua)%s*$")
            mode = "terminal"
        end
        if label and (mode == "terminal" or mode == "panel") then
            label = label:match("^%s*(.-)%s*$")
            if #label > 0 and #label <= 23 and not label:find("%c") and not used[label:lower()] then
                used[label:lower()] = true
                menu[#menu + 1] = label
                toolEntries[#menu] = {file = toolsDirectory .. name, label = label, mode = mode}
            end
        end
    end
end

loadToolEntries()

local function selectMenu()
    local option = state.selected

    if option == 1 then
        state.menu = false

    elseif option == 2 then
        toggleNightVision()

    elseif option == 3 then
        cyclePage()
        state.menu = false

    elseif option == 4 then
        state.menu = false
        state.visible = false

    elseif option == 5 then
        state.menu = false
        state.standby = true
    elseif option == 6 then
        placeProjection("status")
    elseif option == 7 then
        placeProjection("landmark")
    elseif option == 8 then
        clearProjection()
        state.menu = false
        notify("PROJECTION CLEARED")
    elseif option == 9 then
        if inputOpen then openSupply() else notify("OPEN THE GLASSES KEYBOARD FOR SUPPLY") end
    elseif toolEntries[option] then
        local tool = toolEntries[option]
        local path = tool.file
        if fs.exists(path) and not fs.isDir(path) then
            toolToLaunch = tool
            state.menu = false
        else
            notify("TOOL FILE MISSING: " .. path)
        end
    end
end

local function handleInterfaceEvent(event, value)
    if event == "keyboard_open" and keyboard then
        state.visible, state.standby, state.menu, state.selected = true, false, true, 1
        inputOpen = true
        if keyboard.isCapturingMouse and keyboard.setCaptureMouse and priorMouse == nil then
            local ok, previous = pcall(keyboard.isCapturingMouse)
            if ok and type(previous) == "boolean" then
                priorMouse = previous
                pcall(keyboard.setCaptureMouse, true)
            end
        end
    elseif event == "keyboard_close" then
        closeSupply()
        closeInput()
    elseif inputOpen and supply then
        supplyInput(event, value)
    elseif inputOpen and state.menu then
        if event == "key" and (value == keys.left or value == keys.right) then
            state.page = value == keys.left and 1 or 2
            closeInput()
        elseif event == "player_mouse_scroll" and type(value) == "number" and value ~= 0 then
            local step = value < 0 and 1 or -1
            state.selected = (state.selected - 1 + step) % #menu + 1
        elseif event == "key" and value == keys.down then
            state.selected = state.selected % #menu + 1
        elseif event == "key" and value == keys.up then
            state.selected = (state.selected - 2) % #menu + 1
        elseif (event == "player_mouse_click" and value == 0) or (event == "key" and value == keys.enter) then
            selectMenu()
            if not state.menu then closeInput() end
        end
    end
end

local function interfaceInput()
    while true do
        handleInterfaceEvent(os.pullEvent())
    end
end
--========================================
-- LIVE TELEMETRY
--========================================

local lastPosition
local function sampleMovement(p, now)
    local previous = lastPosition
    lastPosition = {x = p.x, y = p.y, z = p.z, dimension = p.dimension, time = now}
    if not previous or previous.dimension ~= p.dimension then return 0, 0 end
    local elapsed = now - previous.time
    if elapsed <= 0 or elapsed > 1 then return 0, 0 end
    local dx, dz = p.x - previous.x, p.z - previous.z
    return math.sqrt(dx * dx + dz * dz) / elapsed, (p.y - previous.y) / elapsed
end

local lastDeviceError
local function safeRefreshDevices()
    local ok, err = pcall(refreshDevices, os.clock())
    if not ok and err ~= lastDeviceError then
        lastDeviceError = err
        printError("Vision OS devices: " .. tostring(err))
    end
end

local mechFailed = false
local function showStandard(p, speed, warning)
    if not mechFailed then
        if not mechActive then
            clear()
            mechActive = true
        end
        local ok, err = pcall(mechView, p, speed, warning)
        if ok then return end
        printError("Vision OS mech HUD: " .. tostring(err))
        mechFailed = true
        clear()
    end
    showChrome(true, pageAccent[1])
    set("title", "NEXCORE / VISION OS")
    set("subtitle", "STANDARD / SAFE DISPLAY")
    standardFallback(p, speed)
    set("warning", warning)
    set("status", "MECH DISPLAY ERROR - SEE TERMINAL")
end

local function render()
    safeRefreshDevices()
    if state.page ~= 3 or state.menu or supply then diagnosticsSince = nil end
    if supply then
        clear()
        clearMarkers()
        clearScan()
        hideProjection()
        drawSupply()
        return
    end
    if state.standby or not state.visible then
        lastPosition = nil
        hideProjection()
        clear()
        clearMarkers()
        clearScan()
        return
    end

    if state.menu or state.page ~= 1 then
        if mechActive then clear() end
        showChrome(true, pageAccent[state.page])
        for i = 1, 4 do tintLine(i, C.white) end
    end

    if state.menu then
        clearMarkers()
        clearScan()
        hideProjection()
        drawMenu()

        if os.clock() < state.noticeUntil then
            set("notice", state.notice)
        else
            set("notice", "")
        end

        return
    end

    local p = readWearer()
    if not p then
        if mechActive then clear() end
        set("title", "NEXCORE / VISION OS")
        set("subtitle", "WAITING FOR WEARER")
        set("line1", "Equip the Smart Glasses")
        return
    end
    local ok, identified = pcall(wearerName, p)
    if not ok then identified = nil end
    if not mechActive and state.page == 1 then set("line1", "") end
    local identity = p.uuid or identified
    if identified and identity ~= greetedWearer then
        greetedWearer = identity
        notify("WELCOME, " .. identified)
    end
    local markerOK = pcall(updateMarkers, p)
    if not markerOK then pcall(clearMarkers); pcall(clearScan) end

    local speed, verticalSpeed = sampleMovement(p, os.clock())
    local projected = pcall(renderProjection, p, speed)
    if not projected then pcall(clearProjection); notify("PROJECTION UNAVAILABLE") end

    local warning = ""

    if p.health <= p.maxHealth * 0.25 then
        warning = "WARNING: CRITICAL HEALTH"

    elseif p.isInLava then
        warning = "WARNING: LAVA DETECTED"

    elseif p.airSupply < p.maxAirSupply * 0.25 then
        warning = "WARNING: LOW OXYGEN"
    end

    if state.page == 1 then
        showStandard(p, speed, warning)
        return
    end

    set("title", "N E X C O R E")
    set("subtitle", "VISION  /  " .. pages[state.page])
    if state.page == 2 then
        for i = 1, 12 do tintLine(i, C.white) end
        navigation(p, speed, verticalSpeed)
    else
        diagnostics(p)
    end
    set("warning", warning)

    set("status",
        warning == ""
        and "ALL SYSTEMS NOMINAL"
        or "ATTENTION REQUIRED"
    )

    if os.clock() < state.noticeUntil then
        set("notice", state.notice)
    else
        set("notice", "")
    end
end

local function showRuntimeError(err)
    pcall(clear)
    set("title", "NEXCORE / VISION OS")
    set("subtitle", "HUD ERROR")
    local message = tostring(err)
    for i = 1, math.min(6, math.ceil(#message / 25)) do
        set("line"..i, message:sub((i-1)*25+1, i*25))
    end
end

local function hudLoop()
    local previousError
    local nextSync = 0
    while not toolToLaunch do
        local ok, err = pcall(render)
        if not ok then
            if tostring(err) == "Terminated" then error(err, 0) end
            if err ~= previousError then
                printError("Vision OS update: " .. tostring(err))
                showRuntimeError(err)
                previousError = err
            end
            sleep(1)
        else
            if previousError then
                clear()
                previousError = nil
            end
            local now = os.clock()
            if overlay.update and now >= nextSync then
                pcall(overlay.update)
                nextSync = now + 1
            end
            sleep(0.1)
        end
    end
end

--========================================
-- HOTKEY CONTROLLER
--========================================

local function handleHotkey(key, ms)

    if key == "key.keyboard.keypad.subtract" and not inputOpen then

        if state.standby then
            state.standby = false
            state.visible = true
            notify("SYSTEM RESUMED")

        elseif not state.visible then
            state.visible = true
            notify("HUD ENABLED")

        elseif state.menu then

            if ms < 250 then
                state.selected =
                    state.selected % #menu + 1

            elseif ms < 1500 then
                selectMenu()

            else
                state.menu = false
            end

        elseif ms < 250 then
            cyclePage()

        elseif ms < 750 then
            toggleNightVision()

        elseif ms < 1500 then
            state.menu = true
            state.selected = 1

        elseif ms < 2500 then
            state.visible = false

        else
            state.standby = true
        end
    end
end

local function controls()
    while true do
        local _, key, ms = os.pullEvent("glasses_key_pressed")
        handleHotkey(key, ms)
    end
end
--========================================
-- TERMINAL TOOL PANEL
local function runToolPanel(tool)
    local native = term.current()
    local columns, rows = native.getSize()
    local screenW, screenH = 480, 270
    if overlay.getGuiSize then
        local ok, w, h = pcall(overlay.getGuiSize)
        if ok and type(w) == "number" and type(h) == "number" and w > 30 and h > 45 then
            screenW, screenH = w, h
        end
    end
    columns = math.max(1, math.min(columns, math.floor((screenW - 24) / 6)))
    rows = math.max(1, math.min(rows, math.floor((screenH - 44) / 9)))
    local buffer = window and window.create(native, 1, 1, columns, rows, false)
    if not buffer or not buffer.getLine then
        printError("This CraftOS version does not support terminal panels.")
        return
    end

    local cellW, cellH = 6, 9
    local width, height = columns * cellW, rows * cellH
    local x, y = math.floor((screenW - width) / 2), math.floor((screenH - height) / 2)
    local objects, cells, previous = {}, {}, {}
    local finished, panelVisible = false, true
    local programSucceeded = false
    local function remember(object)
        objects[#objects + 1] = object
        return object
    end
    local function label(px, py, text, color)
        return remember(overlay.createText({
            gui = true, x = px, y = py, content = text, color = color, shadow = false
        }))
    end
    local function renderPanel()
        if overlay.createRectangle then
            remember(overlay.createRectangle({
                gui = true, x = x + width / 2, y = y + height / 2,
                sizeX = width + 12, sizeY = height + 32, color = 0x081520, opacity = 0.94
            }))
        end
        label(x, y - 12, tool.label:sub(1, columns), C.cyan)
        local hint = label(x, y + height + 3, "Esc: hide panel", C.gray)
        local caret = label(x, y, "", C.white)
        while true do
            if panelVisible then
            for row = 1, rows do
                local chars, ink = buffer.getLine(row)
                local key = chars .. ink
                if previous[row] ~= key then
                    cells[row] = cells[row] or {}
                    local first, run = 1, 1
                    while first <= columns do
                        local code = ink:sub(first, first)
                        local last = first
                        while last < columns and ink:sub(last + 1, last + 1) == code do last = last + 1 end
                        local r, g, b = buffer.getPaletteColor(2 ^ (tonumber(code, 16) or 0))
                        local rgb = math.floor(r * 255 + 0.5) * 65536
                            + math.floor(g * 255 + 0.5) * 256 + math.floor(b * 255 + 0.5)
                        local text = chars:sub(first, last)
                        local px, py = x + (first - 1) * cellW, y + (row - 1) * cellH
                        local object = cells[row][run]
                        if object then
                            object.setX(px)
                            object.setColor(rgb)
                            object.setContent(text)
                        else
                            cells[row][run] = label(px, py, text, rgb)
                        end
                        first, run = last + 1, run + 1
                    end
                    for i = run, #cells[row] do cells[row][i].setContent("") end
                    previous[row] = key
                end
            end
            local cx, cy = buffer.getCursorPos()
            local blinking = not finished and buffer.getCursorBlink() and math.floor(os.clock() * 2) % 2 == 0
            local within = cx >= 1 and cx <= columns and cy >= 1 and cy <= rows
            if blinking and within then
                caret.setX(x + (cx - 1) * cellW)
                caret.setY(y + (cy - 1) * cellH)
            end
            caret.setContent(blinking and within and "_" or "")
            if finished then hint.setContent(programSucceeded and "Finished - Esc: return to HUD"
                or "Tool error - Esc: return to HUD") end
            else
                -- Keep updating the main overlay without leaving runToolPanel.
                render()
            end
            sleep(0.1)
        end
    end
    local runner = coroutine.create(function() return shell.run(tool.file) end)
    local toolTerminal, filter = buffer, nil
    local function resumeTool(...)
        term.redirect(toolTerminal)
        local ok, result = coroutine.resume(runner, ...)
        toolTerminal = term.current()
        term.redirect(native)
        if not ok or coroutine.status(runner) == "dead" then
            finished, programSucceeded = true, ok and result == true
            if not ok then buffer.write(tostring(result)) end
        else
            filter = result
        end
    end

    local function setPanelVisible(visible)
        if panelVisible == visible then return end
        panelVisible = visible
        if visible then
            closeSupply()
            closeInput()
            clear()
            pcall(clearMarkers)
            pcall(clearScan)
            pcall(hideProjection)
        else
            state.visible, state.standby, state.menu = true, false, false
            lastPosition = nil
            notify("SELECT THE SAME TOOL TO REOPEN PANEL")
        end
        for _, object in ipairs(objects) do object.setEnabled(visible) end
    end

    local function isInput(event)
        return event == "key" or event == "key_up" or event == "char" or event == "paste"
            or event == "keyboard_open" or event == "keyboard_close" or event == "glasses_key_pressed"
            or event == "player_interaction" or event:match("^mouse_") or event:match("^player_mouse_")
    end

    local function panelInput()
        resumeTool()
        while true do
            local args = table.pack(os.pullEventRaw())
            local event, key = args[1], args[2]
            local hide = event == "keyboard_close" or (event == "key" and key == keys.escape)
            local wasVisible = panelVisible

            if event == "terminate" then error("Terminated", 0) end
            if wasVisible then
                if hide then
                    if finished then return end
                    setPanelVisible(false)
                end
            else
                if event == "glasses_key_pressed" then
                    handleHotkey(key, args[3])
                else
                    handleInterfaceEvent(event, key)
                end
                if toolToLaunch then
                    local selected = toolToLaunch
                    toolToLaunch = nil
                    if selected.file == tool.file and selected.mode == tool.mode then
                        setPanelVisible(true)
                    else
                        notify("CLOSE THE ACTIVE PANEL TOOL FIRST")
                    end
                end
            end

            -- Keep timers and other background work running, but don't send
            -- the menu's controls (including the reopen key) into the tool.
            if not finished and not hide and (wasVisible or not isInput(event))
                and (not filter or filter == event) then
                resumeTool(table.unpack(args, 1, args.n))
            end
        end
    end
    local ok, err = pcall(parallel.waitForAny, renderPanel, panelInput)
    term.redirect(native)
    for _, object in ipairs(objects) do
        if object.getId and overlay.removeObject then
            pcall(overlay.removeObject, object.getId())
        else
            pcall(object.setEnabled, false)
        end
    end
    if not ok then error(err, 0) end
    return programSucceeded
end


local function clearHud()
    clear()
    pcall(clearMarkers)
    pcall(clearScan)
    pcall(clearProjection)
    closeSupply()
    closeInput()
end

local function runSelectedTool(tool)
    if not fs.exists(tool.file) or fs.isDir(tool.file) then
        error("Tool file missing: " .. tool.file, 0)
    elseif tool.mode == "panel" then
        return runToolPanel(tool)
    else
        return shell.run(tool.file)
    end
end

local function runVision()
    boot()
    while true do
        parallel.waitForAny(hudLoop, controls, interfaceInput)
        local tool = toolToLaunch
        toolToLaunch = nil
        clearHud()
        if not tool then return end

        local native = term.current()
        local ok, result = pcall(runSelectedTool, tool)
        term.redirect(native)
        if not ok and tostring(result) == "Terminated" then return end
        state.visible, state.standby, state.menu = true, false, false
        lastPosition = nil
        scannedNearby = {}
        nextRosterRead = 0
        nextMarkerUpdate = 0
        if ok and result then
            notify("TOOL CLOSED")
        else
            if not ok then printError(tostring(result)) end
            notify("TOOL ERROR - HUD RESUMED")
        end
    end
end

term.clear()
term.setCursorPos(1, 1)
print("NEXCORE VISION OS")
print("Mech HUD - Fit Test")
local ok, err = pcall(runVision)
clearHud()
if not ok and tostring(err) ~= "Terminated" then
    printError("Vision OS startup or control: " .. tostring(err))
    local shown = pcall(showRuntimeError, err)
    if shown then pcall(function() while true do os.pullEvent() end end) end
    pcall(clear)
end
print("NEXCORE OFFLINE")

