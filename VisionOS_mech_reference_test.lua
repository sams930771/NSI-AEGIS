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
            if not kind:find("smart_glass",1,true) and not seenModules[kind] then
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
        if id and not kind:find("smart_glass",1,true) and not seenModules[kind] then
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

local function positionFrame(id, x, y, width, height)
    local frame = mechFrames[id]
    if not frame then return end
    local o = frame.object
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
    map = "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",
    compass = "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",
    vitals = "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",
    devices = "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",
    gauges = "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",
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

local ivory, amber, cyan = 0xeee5d2, 0xffbd29, 0x36d9ec
for _, id in ipairs({"map", "compass", "vitals", "devices", "gauges"}) do
    if not makeArmor(id) and id ~= "map" then
        mechRect(id, 0x252526, 0.94)
    end
end
for _, id in ipairs({"hp", "air"}) do
    for i=1,8 do
        mechRect(id .. "Rail" .. i, 0x424b4b, 1)
        mechRect(id .. "Fill" .. i, cyan, 1)
    end
end
local function meter(id, x, y, fraction, scale)
    for i=1,8 do
        local offset = x+(i-1)*21*scale
        positionFrame(id .. "Rail" .. i, offset, y, 19*scale, 15*scale)
        local fill = id .. "Fill" .. i
        local width = math.max(0, math.min(1, fraction*8-i+1))*19*scale
        if width > 0 then
            positionFrame(fill, offset, y, width, 15*scale)
        elseif mechFrames[fill] and mechFrames[fill].visible then
            mechFrames[fill].object.setEnabled(false)
            mechFrames[fill].visible = false
        end
    end
end

local labels = {"CompassL", "CompassC", "CompassR", "Bearing", "HP", "Oxygen", "NV", "Uptime",
    "AltValue", "VelValue", "AltNeedle", "VelNeedle", "Pitch", "XYZ", "Warning", "Notice"}
for _, name in ipairs(labels) do create("mech" .. name, 0, 0, "", C.white) end
for i=1,7 do
    create("mechAltTick" .. i, 0, 0, "", C.gray)
    create("mechVelTick" .. i, 0, 0, "", C.gray)
end
for i=1,5 do
    create("mechDevice" .. i, 0, 0, "", C.gray)
    create("mechDeviceState" .. i, 0, 0, "", C.gray)
end

local labelPositions = {}
local function mechText(id, x, y, value, color, size)
    local name = "mech" .. id
    local object = elements[name]
    local last = labelPositions[id]
    if not last or x ~= last.x or y ~= last.y then object.setX(x); object.setY(y) end
    if not last or color ~= last.color then object.setColor(color) end
    if object.setFontSize and (not last or size ~= last.size) then object.setFontSize(size) end
    set(name, value)
    labelPositions[id] = {x=x, y=y, color=color, size=size}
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
    local scale = math.min(w/1672, h/941)
    local left, right = 30*scale, w-266*scale
    local top = h*253/941
    local headingLeft = w/2 - 502*scale
    local headingTop = 0
    local angle = math.floor(heading(p.yaw)+0.5)%360
    local function label(id, x, y, value, color, size)
        mechText(id,x,y,value,color,size*scale/0.25)
    end
    local function card(id,x,y,aw,ah)
        local o=mechFrames[id]
        if o then positionFrame(id,x,y,aw*scale,ah*scale) end
    end
    card("map",0,0,261,223)
    card("compass",headingLeft,headingTop,906,128)
    card("vitals",left,top,222,407)
    card("devices",left,top+396*scale,222,214)
    card("gauges",right,top+7*scale,230,426)

    local function center(id,x,y,value,color,size)
        label(id,x-#value*2.8*size*scale/0.25,y,value,color,size)
    end
    center("CompassL",headingLeft+243*scale,headingTop+55*scale,direction((angle-45)%360-180),ivory,.55)
    center("CompassC",headingLeft+485*scale,headingTop+55*scale,direction(p.yaw),ivory,.55)
    center("CompassR",headingLeft+719*scale,headingTop+55*scale,direction((angle+45)%360-180),ivory,.55)
    center("Bearing",headingLeft+486*scale,headingTop+93*scale,
        string.format("%s %03d\194\176",direction(p.yaw),angle),amber,.59)

    label("HP",left+81*scale,top+80*scale,string.format("%.0f/%.0f",p.health,p.maxHealth),ivory,.95)
    label("Oxygen",left+86*scale,top+179*scale,
        string.format("%.0f%%",p.airSupply/math.max(1,p.maxAirSupply)*100),ivory,.8)
    meter("hp",left+29*scale,top+127*scale,p.health/math.max(1,p.maxHealth),scale)
    meter("air",left+30*scale,top+219*scale,p.airSupply/math.max(1,p.maxAirSupply),scale)
    label("NV",left+103*scale,top+276*scale,nightVision() and "ON" or (nv and "READY" or "ABSENT"),amber,.63)
    label("Uptime",left+38*scale,top+354*scale,uptime(),ivory,.74)

    local names={DISPLAY="OVERLAY",["PLAYER SCANNER"]="PLAYER SCAN",["RFID SCANNER"]="RFID SCAN"}
    local count=0
    local rows={}
    for _, row in ipairs(deviceRows) do
        if not row.kind:find("smart_glass",1,true) then
            count=count+1
            rows[count]=row
        end
    end
    for i=1,5 do
        local row=rows[i]
        local y=top+(432+(i-1)*33)*scale
        local name=row and (names[row.label] or row.label):sub(1,12) or ""
        local status=row and row.state or ""
        if i==5 and count>5 then name,status="+"..(count-4),"DIAG" end
        label("Device"..i,left+62*scale,y,name,ivory,.46)
        label("DeviceState"..i,left+155*scale,y,status,status=="FOUND" and amber or cyan,.46)
    end

    center("AltValue",right+62*scale,top+58*scale,string.format("%.0f",p.y),ivory,.79)
    center("VelValue",right+174*scale,top+58*scale,string.format("%.1f b/s",speed),ivory,.68)
    local altTop=math.floor(p.y/20)*20+60
    local speedTop=math.max(5,math.ceil(speed/5)*5)
    for i=1,7 do
        local f=(i-1)/6
        local y=top+(107+209*f)*scale
        label("AltTick"..i,right+59*scale,y,string.format("%.0f",altTop-120*f),ivory,.46)
        local velY=top+(115+201*(i-1)/5)*scale
        label("VelTick"..i,right+173*scale,velY,i<=6 and string.format("%.1f",speedTop*(1-(i-1)/5)) or "",ivory,.46)
    end
    label("AltNeedle",right+39*scale,top+(107+209*(altTop-p.y)/120)*scale,"\226\151\128",amber,.53)
    label("VelNeedle",right+151*scale,top+(107+209*(1-speed/speedTop))*scale,"\226\151\128",amber,.53)
    label("Pitch",right+101*scale,top+356*scale,string.format("%+03.0f\194\176",p.pitch),amber,.58)
    center("XYZ",right+115*scale,top+400*scale,
        string.format("X %.0f  Y %.0f  Z %.0f",p.x,p.y,p.z),ivory,.43)
    label("Warning",left,top-28*scale,warning,C.red,.47)
    label("Notice",left,top-12*scale,os.clock()<state.noticeUntil and state.notice or "",amber,.47)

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
print("Mech HUD - Reference Artwork Test")
local ok, err = pcall(runVision)
clearHud()
if not ok and tostring(err) ~= "Terminated" then
    printError("Vision OS startup or control: " .. tostring(err))
    local shown = pcall(showRuntimeError, err)
    if shown then pcall(function() while true do os.pullEvent() end end) end
    pcall(clear)
end
print("NEXCORE OFFLINE")

