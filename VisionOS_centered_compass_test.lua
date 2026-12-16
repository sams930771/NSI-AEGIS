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
    supplyFrame = "iVBORw0KGgoAAAANSUhEUgAABOYAAAO2CAYAAABM1ZhTAAABd2lDQ1BJQ0MgUHJvZmlsZQAAeJx1kT1Lw1AUhp+2iqL1A3QQcehQxUFBFESctA5dipRawapLE5tWSGtIUqS4Ci4OBQfRxa/Bf6Cr4KogCIog4uzo1yISz7VCi+gNN+fhvfc9nLwBf8zU807dBOQLrp2IRkJzqflQwxNB2gkwTmtad6zJeDzGv+v9Bp+q14Oq1//3/lzNSxlHB1+j8Khu2a6wTENs1bUUbwp36rn0kvC+8IAtAwpfKF2r8KPibIVfFdvJxBT4Vc9Qtoa1GtZzdl64XzicN4v6zzzqS4KZwuyM1G7ZPTgkiBIhhEaRZUxcBqUWJLO/fUPfvmlWxKPL26KELY4sOfEOiFqUrhmphugZeUxKKvffeTrGyHClezAC9Q+e99ILDVvwWfa8jwPP+zyEwD2cFar+Fclp7E30clUL70HbOpycVzVtG043oOvOStvpbykg228Y8HwMLSnouIKmhUpWP+cc3UJyTX7RJezsQp/cb1v8AhmZaBV1tu7aAACNJ0lEQVR42uzdd5xcZb0/8O/szvZNJYQklPQEkN5BRb2oiGDBrteK13It9/4s12vv9erVa1fsDUFEUQRBpVuRXtMI6QlJIGWzu9l6fn8kLNmdPrvZ2WTeb1/zMnNmzpkzzzznhOeTp6SSJIlK+sxXv3pgqq/2C0lEUwAAAADAXpaK6Exq+979vre/fVNFz6OSwdxnvvrVA6Ov9tqIOFqVAAAAAGDUpGJRujue9l//9ZYNFTuFSgVze4ZykyZOiAkTJkSSJAOP2OPPux6x6/9j6PbB78nYL3IcJ8sjBt4feV6PjOe16dqor29QoQEAAAD2JRUO5yoSzBUK5cZsMBeR8byluTkOP2Jh1KRSKjMAwH5k+/a2+OettykIANjPjBs/Ppqbm/fcdE/U9p1ViWGtox7MDQrlJkyICRPHZw3CSg/mIvt+UVwol61HXKFQrra2NubOmR11dWm1GgBgP7Nx48b49a8vVxAAsJ+pr6+PE04+Jca1tj6+sUI950Y1mCscykVETU2kdvc+S/r7oq+nN/r7+4vqLZcRzJXQW25XOWR/T0RkvK+/rz/uueee2L59mxoNAAAAsA+pr6+PE085Jca1jnt8YwXCuZrR+qCMUG7C+MFhVyoi0rVRU1sbjzyyOR7ZvDlq0nVR29gQqZravIHano/+It9X7COyPo9Y9uCDQjkAAACAfVB3d3fcdsst0baj7fGNSRzeWx/Xf/7z35g2WucxKj3mcoZyEY/3lEvXxvYt2+LCb30tli9bFhERTzjm2Hjlq18bEyZOiK72juhP+vP2lssI00oYxpqtZ9zQbY8NdV2/fn08uGypWgwAAACwD6t0z7m9Hszl7SkXu4ef1uzqKfc/n/7EQCi34PAnxImnnhH33X17vOXt/xE9XV3RtbNzVIO5bM83btwQV1/9++jv61N7AQAAAPYhNTW1cdihMyO9x3oBlQzn9uqqBYWGrz4WzNXUpGLzpo0DodzcBYfHCaecHrfd8tdY8sB9sXnTppg0aVLB+eWGE8xFRMF55Xa0t8flv/5V7NixQ00GAAAA2Aft2LEjjjjiyKirq4uIx4e1DgrnHh/WulfDub02x1zBUG5omBa7FnyYu+DwOPm0J8Xt//xbLHngvoiIxxeDKCKUK+c9UcTzvt6+uPKK3wrlAAAAAPZhO3d2xgMP3B89PT0D2yo159xeGcpaOJTbHZbt7tFWk05Hbbouvvp/X4xjjj8lbvvHX2PJol2h3LwFC+Ld7/1AdO/cGZ0d7UWFbpk95srvLffYvHLXXX9d3Hf/fWovAAAAwD6ov68n+nsfn5qsqbkpjlh4ZJZhraeO2rDWEQ/m9gzlJk6YEBOzhnKDg7lIRaQbGmPblq3x85/9NO6+47aIiJg3f0Fc8KY3R319Q3z2S/8XO9rb1SIAAAAASpb090fX1s3R39s7sK2xsSkOP/yIgWGtEbvCuZNOOTXGjdv74dyIBnNDQ7nHespFrl5ue8wBl6qpjbqG+qipqY3NmzZFpCKmTDkwduzYET/6+cWx9MEH1SAAAAAAyjbWwrkRC+ZyhXLFBnOPnUddfUNs27Ejtm7bHitWrYobbr5ZTzkAAAAARsRYCudGJJjLF8rlDOYi+3xv197857j+z39RSwAAAADYK8ZKODfsYK5QKLdnMLdqzdro6e2L2B3MRcSgxRaWrVgRy1esVDsAAAAA2KuSpD96Ozsi6e8f2JaKJFqbmiI9SuHcsIK5waHc+JgwYUL2hR76++P+Jcti9dp1fnUAAAAAxqx1a1ZF386OLOHcaSMezpUdzGWGcuMfnztuj0d/f388IJQDAAAAYB8xEM6lh4Rzp45sOFdWMJcRyo0fH0lE1t5y9z6wONauf/zcdnZ2RG93t18YAAAAgDEjXV8fjU3NA8/Xrl4ZfV2dGeHcySMYzpUczGUN5ZIkI5jr3z18dc0ePeU62rbHlk0PR+K3BgAAAGCMmThlarSOnzDwfN2aVdGbpefcSIVzJQVzOUO5IcFctlCuvW17PPrweqEcAAAAAGPW5KnTRi2cKzqYyxvK7V5lNWcot31bPPLwukikcgAAAACMcZMPmh7jJkwceL63wrmigrn8odzjwVy2UG7Htq2xecNaoRwAAAAA+4wDps2I8RMnDTzfG+FcwWCucCi3K5jrTzJDubatW2LT+jVCOQAAAAD2OQdOPzjGT5o88HzdmlXR29meGc6ddnpZ4VzeYG44odz2rVti49rVkUjlAAAAANhHTZ1xSEyYfMDA83VrVkVPlnDulDLCuZzB3NBQbvz48REZoVwS/f1J3L90SCi35dHYsHaVUA4AAACAfd5BBx8aEydPGXg+UuFc1mAuWyiXJElGMLdrTrkHY826x0O5bVseifWrVwrlAAAAANhvTDtkZkw6YGTDuYxgLlco99gj8oRyWx/dHOtWrRDKAQAAALDfmX7orJg85cCB58MN5wYFc4VCuT2DuZVr1saipQ8O7Ltl86ZYt+ohoRwAAAAA+6VUKhUzDpsdk/YI5xbdd3c01tdFXRnh3EAwV0wot2cwt2zFyli+YlVERGzb8misenCJUA4AAACA/VoqlYrD5i6ICbtXa118/72xcvnSWLBwYZZw7oy84VztRz/60cGh3PjxMX5C9lBuz2Buy9ZtsWXbtojYNYR1x/ZtfhkAAAAA9mtJkkRDU1O0jp8QERGPbNoYD69fF9u2bYtJkyZFbU1tRET09fXFhvXr4sCpB0VDQ8Nju0/pT8d5f7/5n5c98Ykn76htOOCAwaHc+HGR7P6QfMHco9u2x9bdwdyOtu2COQAAAACqQuv4CYOCuUc2bYze3t7Yum1bTJw0KWqKDOfS0Vf71dgzlEuSIoK5iNhj2OrAawAAAACwn9szB0vV1Az8uWvnzliyZHEsWPD4sNbu7u74x9/+Gqeevsew1iQO762L/0unIpqTiMdDuSQiiaRgMJdknpFfBQAAAICqUtvYFDXpdPT39kZE/nDujCc9OZqbmyMiIhXRnH7sIAPhW+TuLZerx1xElqCO/VpNTU3MmTUzjj36yDh4xvQYP641Ghvro21HR2zdti0eWrEqlj34UDy0cnVRvSlra2ujubkp62vt7R3R39+fd//Gxsaoq0tnbO/t7YvOzs7M99fXR11DfcHzKuaz80mlUtHa2lLwfT3dPbGzq2v4N4OammhuaR7x71JXl47Gxsasr3V3dUVXd8+IlElfX390dHSMal3OVXdGQlvbjoxtDfV1Uf949+Vh6+nqjp3d3Rnbm5qaIp2uLbh/V1dXdJfw+xV73UZE7Ny5M3p6esu6NnJ9r3GtrRGpkSm7jvaO6MtyTTQ2NERdfV3WfTo7d0Zvb2/e47a0NEfNHv9iVk7dTqfT0dTUWHL5DOe4O3a06/0OAABltv0bJhwQXdseGRTOrVm9OmbPnvN4+7m7O3a0tQ0EcxERQ4K5/L3lkt1d5R4L8Abv6z/mR8tJp50RERG3/v2vo/7Z9fV18cLnnRcve9Fz45CDZxR8/+ZHH42//+P2+P0fr4tbbr0jZzB01JGHx/e+8b9ZXzvn+f8aGzdvzvs5H3rv/4uzz3pqxvbrbvxz/NcHPpGx/Q0XvCpe868vLuo7d3V1x5Zt2+Khh1bGg8tXxF9vuS1uve3OrA36jAZ+Y2Ncf9Uviy7f7dvbYt36h+PBFSvivgeWxHU3/Dk2bX6k6P3nz58TP/3u17K+9tyXvDbWrltf1u8+acKE+PXFP4iGLGHmP/55R7zlHe8t+ljP+Jcz4zMfe3/W17727R/ED35y8ajW6fe9661x7rOeMeLH7evvj1POPCdj+8tffH687c0XjNjnfOeHP4tvfffHGdu/8KkPxaknn1D0uW7ZsjWWP7QyHnxoRdz813/ErbfdVbCOH3f0kfHtr34+5+tf+9b34wc/vSTnNf/Db/9fzn1/8vNL4/++/t2M7Zdd9N2YPGniiJTdK173lli89MGM7W9542vjFS85v+Tv9JgLv/r5WDh/7qBtd917f1zw5ncUfW7nn3d2/Pe73p7z9Wv+dH28/6OfLfk7n3HqSfHFz34062tP/JfnlBX2AQBANRqag6VqanaFc1s3R39fX0RE9Pf3RWZXtsHPyw7mHlq5anCPAMFcJWrBqH7czJmHxGc+9oGMBmc+UyZPjvPOeXqcd87TY+269fGif/237L1z8n6XpPB3TUospxLKrqGhPqZNPTCmTT0wTj/1pHjly18Uj27ZGj/62S/i57/4dfTtvuBG4jcaP35cjB8/Lg5fOC/OPfvp8e7/eHP8/Z+3xRe//O14aOWqIupEgXIos848vHFTXH7F7+OlL3pexmunnnx8HHXkwrj3vkUFj5NKpeL1r3551te2bNkWF196+ejfS5K9eNxh1r1h3QtK+JzampqYcsDkmHLA5DjlpOPj5S8+PzY/8mh89Zvfiyuv/lPuf3gp8BmnnnxCzqD1tJOOL6/8RrrcSiy75z77mfHDn15Sxj9GlXb9nXJS/lD1lBNPiJpUqvResMO91wIAALnbvDU1kaqti9gzJyjwn9hlBXPX3fznWLl2bcyZOWvgUxKDWUfdaJb5wTOmx4Vf+0JMmTx5WMdI1dTkOO8k7/cs9F0L7T3SJk+aGO942xvjWU9/Wrzlne+Nbdu275XfqKamJs449eQ4+UfHx6e/8OX4ze+uLtz4H0Y55vO9H/88nvecc6IxS6+517/mFfH/3vOhgsd46pPPiHlzZ2d97UcX/SI6OjsqcB2N7jWa7JVPGfmjTjlgcnzsg/8Vp51yQnzoE/+TNQAq9KnHHv2EaGiozzpM+5QCvfmSUfh7JSnjGj3ssEPi2GOOjDvuurfkWlXsZ9XW1sbJJx6X9z2TJk2IefNmx+Ily0bs743E3+UAADDqrcmBLm9Jkn9uuceCu2tv/nNc95e/DP74xGNUH6Nc7jWpmvjCpz88rFCuqHMuZ59y9x0hRxw+P772hU9HXTq9Vz+rri4dH3zPO+KpTzqjvHIYgTqzefMj8ctf/TbrYZ98xqmxcN68gsd4/atfkXX/zY8+Gr/45W8qez3tveRn737eXv5e5zzzrHjTBa8q6zPq6+vixOOOydivuak5jjnqiMqXX5ll9/xzzym9TpVQJ59w+MKi5qY87eQTRrbO+/vVw8PDw8PDw8PDo6z/ts73n9uF/nM8y+IP+YO56//yl+wfYvjL6Gezo1Tm5zzzrFg4f17O1x/euDmWL38oNm5+NBoa6uLAKVPi8AVzo6WlJes5ZzvvpMD3LPxdk9ztzKyfN3Jl94QjF8YLnnfurmGYe/E3qq2tife8863x17//M7pyzAOV7/NGYi7IH/z04njR+edlLASRSqXigle/PN7zwY/n3PeM006JI49YkPW1H/74kujcuXOf/leOon+PEb5uc9fxkfOqV7wkLv3V72LTkLkei6lPp51yQvz5b7cM2nbicUdHOp0u+MWyl9/I/j7l3B+ecdaZ8dkvfq3khUqKvf5OK3JuwFNPPjF++JNLRqy2my8WAABGvyVZcjCX47/m/cd8JSrBKJX5eec8Pev2zs7O+OinPh9/uPamjHOpra2No59wRDzn2c+Ic8955uPDH3M1hIcbKCUlllOO969ctTo+84WvDjyvr6uLGdMPihOOPzaeduYTc67e+bpXvywuvvTyjM/Kd95f++b34t4HFg88nzRxYsybNyue8bQz47BDD8m6z7SDpsY5Z/9L/Pq3vy+5ToxEo/uRR7bEz39xebzu1S/LeO2spz0pZs88NJavyD4X3htel7233MZNm+PSX/22YveQa/50Qzz40Mrc4cdJJ8Rpp5yYsX3Llm3x45//ouTyzvUt29p2xC9//buSz/+OO+8pqez+8rdb4ic//+WgenfQQVPiKU86PY4/9uis+zQ21Mc5z3xa/Ohnvyj5HnTqKSdmvC9beWYrp2zH//mlv47mpsyVYE888Zg45glHZtbZR7fEb393TdbPePTRLWWFf42NjfHMs87Mcx0O75596imZwVxfX1/U1g5eZff4Y46Khvq62NlVwoINe/keAQAAVRTKjMhhSgjmCjUq/Md8BWrBXv+ExoaGOOG4Y7K+9rkvfi2u+dMNWV/r6+uNO+++J+68+5746re+F2/+t9fEi89/TuTv3Dmc71pq3cz+/vb2zvj7LbdmbL/4l5fHgnlz4sKv/W9MnDgh4/WpU6bE/LmzYsmy5UWf16KlyzI/6w8R3/j2D+K97357vPj852bd74zTTolf//aqMsth+HXmRxddEi990XMHLe8csWs+vAte8/L44McyV4o86YRj47hjjsp6vO//6GfR1d1Vsavo5r/8PW7+y99zvl5fV5c1SNq6fXv84Mc/H7Hrdvv2tvjyNy7c6/eHhzduylrHf/iTi+PN//aaePO/vSbrfqecdHz86GeXFPUZO3bsiNbW1oiImDt7VkydcsCglZVP3aM8+/r6orunJ5qG9MLMVV+/84OfZP3M/3jLG7IGc5s2bS6jXAtfJ89/zjl5rsPyj9vc3BxHPyFzmO8frr0hznnmWYO2NTTUx3HHHp3199w791IAAGCk2mYDbemBtxWcXy73v6Q/tniex+g8Hv/N9v5j8uTJOXuJ7eopV/gYW7Zsi898/ivxyte/NXp6ewt+r2wVrODnlLpvvo/Lsc/ipcvjm9/5Yc79jjvm6JK+V67P6e3ti//54tdj0yOPZN3v+OOOKqp+lFWORf6eP7vkV1k/4pxnnhUHz5iesc8bXveqrO/fsGFjXPabq8b29VbGb1jsNbw376PlnPeF3/9pbHh4U9Z9Zs08tOjP2HNhhFQqFaeecsLAPlMPnBJzZh028PriJQ9GZ8fOYdfXEf2Nivir9dijnxCzDjt0xM/lpBOOzTrM9+e/uDzrIhqnnXziiNS/8Pe4h4eHh4eHh4eHx4i3G4oxMj3mDH+pTOY6CmU+fvy4nJ/d19dX0jncd//isr7LcIZXPVafiw+s83/W9Tf/Nd73X/+Z9bUpUyaXNJQ133XT1dUdf//HrfGcZ5+d8drkiROjpqYm+vZcfnmPhnX+RvfI1Jkf/eySePmLnz/QK+oxtbW1ccGrXx4f+/T/DgowTs0xZ9aFP/hpdJUyDG9M/dvGSN/3Ru8+mutzent747Y77opzn5U5fH3ihPGZ9TvH8W+946548hNPezw8OuWk+M3u4aRDex/u+rxnDPseV+geMhI/em9v76DQ7HnnnRNf+tq3iz6/Ys7j9FNOyti2c2dX3Hv/orjv/sVx4vGDezCfduqJkXw1KemeuDfutQAAUHWK/W/nAm8b3GOuQChXeCirx/62LGt3jiGGqVQqzjj1xL3wncqtW6XuX97nbdq0Ofr7+7PuNXHi+BI/K/93Wr/h4ewXbU1NjBvXUkZZjFy92L69bdA8ZXt67rnPioOmThl47xsueGXW961dtz4uv+KqfeyaG6kyHY37aHl1fNu2bVn3aGhoKPpz7r7nvuju7nk8PDr5xEildn3u6aeelBHMFbd20d6+hxQ+1k1Dhjw/59xnRm1tzYj+vqedmjls+p77Hoje3p644+57Ml5bOH9uTJ48sULl5OHh4eHh4eHh4SGbGa70SARzSfhX9sqEs3u/zDdu3BRJkkRqV6t6kPe95z9j0+ZH4q577huJb5P3exZe/KG03jK5eo0U7FWWoywiIvr7s5xnvvMq8BumUjU5X+vP2Vtx9HrD/PiiS+MVL31hTBjSq7KuLh2vfdXL4rNf+EocvnBBPPmMU7Pu/+3v/Th6enr2gQttZK/BJBmdazopsx5kW005YtcceMX2CN3Z1RX33v/AwPyUBxwwKRbMmxuLly6LU086YdD+t995d3nXYol1fyRK79e/uTL+5SlPGng+5YDJ8eQzTo3rb/pLUfsXOo9pB02N2TMPy9h+5933RpIkceed90S8JvMfSU496YS46po/DbsC6jEHAACltBqSIt+X34gEc1Fobiv2TiUYhTLfuq0tVq5aE7NmHprx2tQpU+LH3/1aXHHVH+OnF18aDyxaule+S1JE/So0x1wpV0a+z5o2bVrOYG7Llq1RQi5X8HsdPH1a1u19fX2xva09677DLcdStLXtiB/95OL4j7e+IeO1Fz7/vLjw+z+JN77ulVnLa9XqtfHb312zT9w3Sq5bY+WaLrOOH3nEwqzbH3xoZdH1O0kibr3j7kELx5x26om7562cNOiYj27ZNiLlkSQjV6653v/Xv98aGzZsjGnTpg5se/5znx3X3fiXEfl9Tzv1pKzb77jr3kiSiDt2B3RDr6nTTz05rrz6TyNSTv4uBwCA4be5SlFEMBcFF38Y+RZlcV59Zm184sV1Je/345v64kOX9uxzx6tUmV9x5R/i7W95fdbXampq4nnnnR3PO+/suOOue+JXl18Z1/zphujo6Bi5RGJYrcVk5FrlEfH0pz0552sbN26OkUrmmpoa4/TTTs762qZHHo3+LPPLVaLV/dOLL4tX/etLYtKQlWobGxriw+97VzztzCdm3e+b3/lh9Pb27iM32xG+7+XYZ9LECfGR97+rpEN974cXxZq160r7WyLJfQ5nPfXJMX/u7Kyv/eWv/4hSkrlbb7sz3vi6x4cxn3HKSRmndOvtd+ZP90akvo5cve/v74tfX3FV/PsbXjuw7cwnnhYHTJ4UjzzyaOG/oAucx+lZgrkkSeKuu++JSJLYtnV7PLRiVcyZPXPQe0479cQSvqNkDgAARrlRmffVEQnmdu85ql/rSQtr4iMvLD30+vPi/vjoZd0ZZzvWj5er3EfDTy/5ZbzoBefF9GkH5X3f8cceHccfe3S8/z3/L37/h2vjol/8Kh5YtKTIapp3iv2yv2uS49iFPi+bU048Pv79ja/Nud8/b78jY9+kwHxT2V5vamqMT37kfRlh12Nuu/3O3ENx91I55tLe0R7f/9HP4l3/+ZaM1856avYQ86EVq+LKq/846veMvXN7Tcqqk9m0tLTEi1/w3JKOdflvfx+r164t+5qora2NKZMnx4wZ0+JpZz4xXvWKl2TdZ8eOHXHZb68soat2EnfceXf09vVFurY2IiJOOP7YaGhsGFKX78pZK5OSyzcZwd8p9/X16yuuije9/tVRU7NrqHk6nY7nnPvM+MGPf17E3rnPo6amJk47+cSs18vWbdsHnt9+5z0Zwdy0qQfG7NmHxfKHVg7rPwkq8Xc5AABUU3swm5HpMZfEqM5LM2dqTXzzgvpI15S23/KN/fHm73VFT1+yTx0vZyUYpTJva2uLt73zffGdr38xJk+aWPD9TU2N8YLnnRsveN658ee//j0+98WvxYPLVxT4LgUaiyM8x1yu62f8+NY4++lP3eP5+Jg+bWqcePxxceLxx+QcxrpmzbqsjeJ853388cdEU1NjRETU1zfExInjY8G8ufHUM5+Yt5xvvPlvuUPy4ZZjGS76xa/ita98WRxwwOSi3v/1b39/3+ktl+dmm5R7DY7oPHKl/6YvOv+8eNH555Vwukl84rNfGtwjrFDZJBHtHR1x//2L45ijj4yIiIaG+kFDWyN29ZjLff6lfbd8ndRKLaPcnfiSWLNmXfzj1tsHrZ56/nPPje//6KKC55fvPBbMn5v1ur/jrnsG7XfHXXdn/f1OP/WkgvfZQvckc8wBAEBJDbLi3pPk369AMBcZQd2wTmgETGhOxQ/eXB8TmlMl7betI4nXfbM7trUn+9Txhl0JRsgDDyyJl77qDfHpj30gTj7xuKL3e9IZp8WpJ58Un/vfr8RFl/yqvO8ynAVPStz30EMOji9+7hMlf8w3vvOD3AtL5vDG172q5M95aMXquPqaa/OkEHupHPPo7NgZ3/3hz+K/3/X2gu9d+uDyuPoP18U+1SknGRvX4Gj+pgP3pW1t8YnP/G/uhQWS/Od16+13DQRzQ61evTYefnjTyN3jRuN32v29fnX5lYOCubmzZ8ZxRx8Vd959b9m/1Rk555e7Z9B+d9yZ/TPOOO2U+OlFvxx+OcnlAABgVI1IMDdaw1/SNRHf/LeGmDO1tK5ovX0Rb/5uVzy4sW+fOl7h9tXotqDWrF0Xr33j2+Ocs58eb3/zBTHzsEOL2q+uLh0ffO87Y+KECfH1C79fcmuxmPpVaO+9WXZ/+dst8dsrr9nrn9Pd3RMf/dTnoqevt6w6sTev04sv/XW87tUvj6kHTsn7vq996/vR198X+4dkRIeyln8GyYjeH3p7e+Pmv/4j/vK3W+KKq66J7dvbSq5vj53XLbfdHhe85uVZ33PrHXcVqK9jcyhrEkn88dobYvv2d8b4PVYkPv95z4477r6n7Ht2rjkl77jznkH7rVi1Kh7dsjWjd93JJx4XtenaInqjVuYeAQAA+5ti/tu5iA5zI9RjLs9k4iPpYy9uiCcvrC15v49c2hU3L+rd545X+Bce/QZUf19fXHnVNXH1NX+Kpz3lSfGKl74wTjvlxJxDPPf0tn9/fdz3wKK44aa/lBZXDHdC8hKGspbqr3+7Jd7+zvdFX87G8Mh80I729njfBz8Rt/zz9rIb3XtzYvedO3fGhd/7cXzwve/M+Z4HFi+JP/7p+n1wcvnRWfyh7Lqd775chnQ6HTMPOyS+9JVvxvY95jYr7bvsOq/bbr8r+vr6orY287546213jN5iJSN5nCSJrq6uuOL3f4h/fekLB1465+yz4jOf/3J0dnbmLvwc59HY0BAnHndsxvatW7fHQytWDtovSZK486574l+GzOHY0twcxx39hF0LauyN+gQAAOyVXCFPMBdZ5psbmbmAyvHap9TFa84sfTGFH97YEz+8sXufO15xbajKNaB6e3vjj9feEH+89oY47LBD4vznPjue/5xzY/q0qXn3+8B/vyNu+vPfom/IqqL55z2KsueYyz2v0/DKbtnyh+LC7/44rrjqmoJzNg3Hzp074/fXXBtf+uq3Y+OmTcMLIPbyXJC/uOzyeP1rX5mzDnztm9+L/v7+fe9em4z0NZh9n9Vr1sYzzn3RmPjOc2bNjG999Qtx/ktfE9vyhHNJnondkiSJtra2WLxkWRx5xMKMt9xy2x0Fy6+kOeaSGLG/n3LP4fj4sS779RWDgrnWlpZ45tOfGpf/9qqSj3vCCcdGQ0N9xvYlyx6Mg2dMz9i+ctXqrMc5/bST4p+33VF2mZpjDgAAht+2K1V6j6ZLwd5ySb7wYy9+1ScfXhsfe3FjyfvdvKgvPnzpzoxzG+vHG90qMHwrV62J//vahfGVb3w3nnnWU+I/3/ammDNrZtb3HnLwjHjSGafGDTf/tejvMtz6Ve6+Pb290dnRGdu2b49t29pi6YPLY9mDy+Pmv/4jFi9ZNqKfvaO9PTo6O6NjR0esWrs2lixdHvfd/0Bcf9Nfd/fAGf533dvXaVd3T1z2myvibW96fcZrGzdtimtvuHm/GySXjPA+o1E+f7vltrjk0l9FTU1tzJ83J1758hfFuNbWjPfNmD4t3vbm18cnP/elsr7jY9/ln7fdkRHMbdy0KVatXlv0McbGX5eDz+m+BxbH/YsWx5GHP/7dXvj858Sv8wVzObafkWMY6yknHR9/vPKXRZ/fGaefEl/++nfG7D0CAACqsz2Y/52De8wVCOUqMZR1zkE1ceEbmiJd4gjR5Q/3xxsv7Ije3mSfOl5ptWBsNaH6+/ri6j9cFzf/5e/xza98IU49+YSs73vi6adkDGft7e3J/z2TcufL6itpKOu99y2KF778tSN4peY+7ze+9Z1x45CAcm9+3mgMU+vemb33Z1dXdyT7YG+5gjfRsoayVvaaXrN6bfz+mmsHnv/il5fHxT+5MA6amtnT8WUveUH8+Ge/iFWr15T2Zfaoaz+56NK44867B738yKNbBn/XZCT+Xkn2frkOuYZ++esr4sPvezyYO+mEY+OwQw/OcSq5r78zTj15RE7v6COPiHGtrdHW1jZm7xEAALDf2CtDWcsN5vbSUNYJzan48Vuay1rh9FVfb4+t7f371PFKbyOOzQbUjh3t8e73fiT+eOWl0diY2ZNw/ry5Gee+o6097/cs/F1TOc5lR9Z9kxidulxoGORI/4aj/Xml3Jn21SFy+adRS8ZsGeVdmGGPz1m7bn287R3vjUt+8t2oqRm8cE1dOh3//sbXxXs/+PGSznfP4eerVq/JE+wV+AYjMZS1nN8pKe4auuLKa+K/3/kfA8NQU6lUvOB55xUskz1NOWByHL5w/oj85rW1tXHaKSfGH/50fVn/8WAoKwAAjEzbrpS3jUgwl+yFuavStam48I3NMeegUlc4TeIN326PBzf07VPHKy8wGLsNqA0PPxy33HpHnPmk0zNemzhxQmYw1547mGtubiz4XVtbmrNuzxXMRTI65Tra8zlVev6oJNk362u5d9FyvtOolVEJn3PnXffGb674fZz/vHMz3vvcc8+Ob3z7+1nnNStmLrbh1KVkhHrMlTzHXBT3vbZu3RZ/vO6GOO+cZw5sO/95z845L1+28zjtlJOKWjynWGecfnJc88frSv5uo3WPAACoRi2/vkoh7EXt5z+7Mi3FEfpP55qh/0GeL5Qbzf9g/+RLG+PMI9Il7/fBS3bGTQ/07nPHG6vS6XTWFRWLseHhjdkrb19mT8FHH90SvTlWNp0/d07Bz5o3Z3bW7Zs2P+IuBUX4yje/k/UaTKfT8dY3X6CAcvjlr3476Pm0qVNz3o+yedIZp47o+Tzp9FP9KAAAMIYkQx4Zba6BNxYdzGU5TCoiRvBf/CMi3vvznfHen+8sb+cs5zLWj1fR4+RxwOTJ8a2vfj4+8LHPxP0PLC5p38MOPSTr9ke3bs04966ennho5aqsIdxzzntWXHPtDTk/56Tjj4uDD56e9bUHFi/LXk6pUSrXfMdKpUb+Nxztz6tUuY6q1Mh+p1Gre6V9zpq16+PKq/8YzzvvnMxr8Nlnxzcu/EGsWLm6uPMdibpW8t8rI/k7Ff+9/nbLbbF23fpBq6fm/MeMLOdxxumnZH3rv73lHXHHXffkPMOWlua4/ve/zvisww49JA455OBYs3ZdeeW0z16nAABUrUr9N2zGxyZD/r84WXrMld5bLuUxqo/RLvejnnBEXHbR9+Mj7393zJh+UFH7HHnEwjj5xOOy1pdVa9Zk3eeBHMHf2U9/Wjz32Wdn3WfSxAnx8Y/8d9b9kiSJRYsX5y3D0ajPo33dVPo63d/uE3ujroxGGZVz3hd+98fRn2WRjnQ6HW970wVFf85InGulf6dij5P098evLr+y+Kxxj8f8ObNj2kGZi250d/fEP/5xa7Rtb8v52LD+4Vi8OPvq0E8649SqukY9PDw8PDw8PPblNgUjk4+N3d82yfHYo701OJjLP7dc7nBOdRsj8exe+4x0Oh2vfPmL46UvPj9+f/Wf4vfXXBt/u+XW6OjoHBJUp+LMJ50en/r4+3P2Gvnr327Neu5/uPameG6W3joREZ//zEfj9NNOjit//8dYs3ZdNDc3x4nHHxNvuODVMX3a1Kz73H7n3fHoo9tylFNqDNTl0b1u3vGf/x7teRbZyOaBRUvjol9cNkJ1MuUazLPPpEkT4xMffl/JR7vhpr/EtTfcPCJ1fOmDD8W1198UzzjrqRmvnffss+PrF/4wVqxYNUq/d/bzfO+73x4tzS0Z2485+sisR5k+fVrOcv3Ghd+P9Rs2DvucLvvN7+Ktb74gY/GMQmWSq7fc3ffeF13dPQXL8B+33hZHHrkwY/sTTzs1Lrn08pJL/MMf+K/o6y1t/tNbbrszrrjyan8dAwDk0fGC8xTCPp+N7L3PLSqYi2TXdNF555iTy+2fdW/IZ9Sl0/Hc854Vzz3vWdHT0xvLHlweGzdtju1tbXHglCkxe9ahcdDUqTkP9+ijW+PPf/t71nO//qabY8uWbTFp0oSM12pqauJF5z8nXnT+c4o+9csu/91I5iYj/xvtjVwuz/HOe9YzSj7cn667MS669LJ9p76O5nU2wr9fa0tLvPTFzy95v82PPhrX3njziP0W3/rej7IGc7W1tfG2N10Q737/R0evbLIc43nnPTsOOGBS0YeYNGlCznK96NJfxfpsc2GW+L3Wrd8Qf/v7P+OJ+eaLy7Jvrvf/87Y7iiq/W269I1736ldkbD/91BOjNl0bfX19Jf32pdxfH9Mf/XHFVYI5AADIqbRVWSNvb7n8w1klc6OfF1QgmdtDXV06jjh8QRxx+IKij/a1b38vOjt2Zj333p6++PLXLoyPfui/hn3Wi5c+GL/93dU5yyg1SuWa71ipvfAb7o06MVLH3FfvEfl/w9SYPcdUmfXu3nsXxV//dkvW3lznnvOM+MZ3fhAPPbQq7/dP7f7fWK8zpZ5nvvf/8vLf5Q3mhu5bV5eOU086Iet7/3nbXUWd16233xX9/f0ZPfUmTBgfRx15eNx9z/0l3v2q69oGAICxYI855gqHcjmDOYPG9+9J5kbIFVddEz//xa/yftbFl/06brj5r8P6nM7Oznjfhz8RPb29Y2MytBjFz9ob7WOTzI38dxqN32cY5/yt7/4o6661tbXxtje/fu/81qUcY2+XXxnf60/X3xhbt24r+rOOO/aoaG5uynhLb29f3HHX3UWV2fa2tli0ZGnWj3ri6aeM3XuEh4eHh4eHh4eHhwkEswVzxYRySVBdtre1xa9+c2V0dXWXfYze3r747g9/Fu/70CezTiy/pyRJ4m3v+O+4/IqryvqsjZs3xytf/5a47/7Ffjwo0z9uvT3niqDnPPOsmDt7lkIaoru7J6646pqi359rfrn7H1icMXdnPrf8847sxz/tFD8KAACMAbmXfdhlyFDWwSHcnr3oHnueTSpSkUoZyjLaRqPMu7q64v0f+VR84f++Huc9+5nxtDOfFCefeFyk0+mC++7YsSOuvPrauOiSy2Lx0mVFn3Nvb1+890OfjN/87up487+9Nk4+8biCk6pvfuTR+OnPfxk//fmlsaO9vYjPSY1KueY9Vmrkr5sRrxMlnmMqzwDKffYekRrZ8t4bw5dLPY9i3v/t7/04vvWVz2dsr62tjbe++YJ413s/krNsUiNQt1OjcI/LeZ45PrfQ97rs8ivjVa94SVHl/qQcwdmtt99R0vf+5213xGtf9bKM7ccfe3Q0NzdHZ2fnXr1HpFL+/gcAoDoV37bL38kt9Zkvff23ScRzent6cs8rlyTR29cXN9x4QyxZvTYiIubMmh1zZ82KiIiVDy6NlQ8u8auMkqc8/eyIiLjxT9dU5PObmppiwby5cfjCuTHtoINi/LjWSKfrYufOzmjb0R7rNzwcDyxeEkuXLY+ent5hf9748ePixOOPjXlzZ8XE8ROjtbUluru7Y9v27bFp8yNx+x13xbLlK/IvTgIAAAAwQmbOXRAz586PiIgHV6yI5SseioiI7u1boq+7KyIixo8fHzNnzhq032mnnxEHTZseERGpiCuy9pgb+nxH+4644je/iY2PbI768blWw/Mv5qOvMmXe2bkz7rrnvrjrnvtG5Ry3b98R19/4l7j+xr+MyfIAAAAAyJBt/OqQ5xnB3J5/TpIkHn54Q1z+68uivb09ausbsn9QKufIH/YiZQ4AAABQASOUyQwK5obOK7dm9ar4wzVXR3t7exFnIyXaZ2sBAAAAACUYmUzm8Rn8k2RXD7skib6+/lj0wP2xZs3q6CuwiuYInw+jXwcAAAAAGGFFjGTdo8dc7Arldu7cGXfdcXts3ba16A/a1V9OSjTalDkAAADA6Cs+kcm/UOWgoay9vb3x97/9Jbq6uko/GxnRWK4FAAAAAIyUkZ5jrrY2Hdu2bSs9lBs4GynRPlsLAAAAACjBCM8xV99Qv+sPSSVPB2UOAAAAsJ8okLOlR+yDUmKiUafMAQAAAPZZaUWw7/nzDdcpBAAAAIB93JBgLomk4EKumVIpnbcAAAAAqA7F5WCFc7YR6jFn8QcAAAAAqsUIL/4wHM2t4yJVk4okSfwuAAAAAOy3UqlUNLeOG5FjZQZzRWZrvb09A38+YMqBMXfBkbF8yQPCOQAAAAD2S6lUKuYsOCIOmHLgwLY9M7IMBWKymnJPZNWaNbFm3bqB51Onz4i5C4+MlMnmAAAAANgPzZ5/eEydPmPg+boNG2L12rVlH29YQ1kfWLI4IiIOmbHrhA6cNj0iIh7Ucw4AAACA/cic+YfHQTMOHni+bsOGuH/xomFlYFmCudIOJpwDAAAAYH9WfiiX//V0aW/PLms4l4pYvmSRcA4AAACAfdbs+YfHQUOGrxbbU67QO9IjdZIZ4dxB0yOVSsWKZUuEcwAAAADsc2bOXRBTd48OjRiZ4at7So/kyQ4N56ZMnRbpdF2sXbVCOAcAAADAPmPGoTNj8h6rr450KBeRLZgb5rGHhnMTJx8Q6XRtbNqwLmRzAAAAAIx1Uw6aHuMnThp4XnYoV+Dt6b1x8kPDudbxE6O2ti62Pbo5ZHMAAAAAjFUTJh0Qza2tA8/3Rk+5x6T31pcYGs41tbREbbo2Ona0+YUBAAAAGHOaWsZFQ2PjwPO9GcpFDAnmkohIhvRpG87HLlq6JFKpVBw8fdckefUNjVGbroukv88vDQAAAMCYkaqpjdra2oHna9evjweWLC47lCsmZ0uXd9gi35kk8cCSRRERA+FcbW1txB5fEgAAAADGkl2h3KK9vphpzd7+IkmSxP2LH4g169b5VQEAAAAY09ZtGJ1QLmJoj7kkMjvEjdA5LFq6ODo6O6K+rs4vDAAAAMCY093TE6vWrB6ZUK6InC09Wl8sSZJYuXqVXxgAAAAAosRgLlvQBwAAAACUnpulM3ffS2NZAQAAAKBqFM7Z0pH3ZQAAAACgHIVythpFBAAAAACjTzAHAAAAABWQufiDsawAAAAAMHwFcjY95gAAAACgAjJ7zOkyBwAAAAAjIH/OpsccAAAAAFRARo85/eUAAAAAYPgK5WzpET8iAAAAAFCQVVkBAAAAYG+wKisAAAAAjD1WZQUAAACAvcKqrAAAAAAw5gjmAAAAAKACBg1lTSKzg52BrQAAAABQmmJyNj3mAAAAAKACBi/+oMscAAAAAAxfETmbHnMAAAAAUAHpzE26yAEAAADA8OXP2dIKaGTUn/mUaH7fByJVU6swAAAAgP1TX390/O/nouvaPymLEZARzOkvVzqhHAAAAFAVamui+V3/HREhnCtCoZzNHHPDJJQDAAAAqsrucK7hrKcri2HKDOaSIQ9yqn/KU4VyAAAAQPWprYmmd78n6p/yVGWRT4GczRxzZao/8ynR/N73Dw7l+vqj43//J3quv1YBAQAAAPuVuic9OZr26KCUqqmNlv/+QKTSacNayzQkmMsW3+k2N1TW4at9/dEulAMAAAD2U91/vjniM58aFM6Zcy6fwjmbOeZKJJQDAAAAqlX3n2+Ozs98KpL+vsc3mnOubIayliB3KPc5oRwAAABQFbr/fFPEZ0LPuRGQEcwVHrhanUNb84Zy1wnlAAAAgOrRffNNEZEtnHtPRER0XftHhRSFUzRDWYuwK5T7oFAOAAAAYLfum2/KMqy1Nprf9Z5oOOsZCqgImUNZrfUwiFAOAAAAILvsPedq9Zx7TIGcLV3yHlUkXyjXfZ3x0gAAAABdN98YSSSDMxTh3G75czaLP+SQM5T7glAOAAAAYE/dN90UkXwymt8vnCuFOeayEMoBAAAAlKb75pui49OfNOdcCfSYGyJ7KNcnlAMAAAAooPvmGyM+nUTz+z+k51wRMnrMJUMe1WZoKJf090X75z4tlAMAAAAoQvfNN0XHZz+d0XOu6d3vqbqyKJSzpbO+e+i2KjKop1xEdHzm09F94/WuKgAAAIAidd9wfUQS0fKBDw1sG5q57PeKyNmsylpAl1AOAAAAoGRdN14/KJirTlZl3asFCAAAAADlsCorAAAAAFSAHnOF6DAHAAAAwF4wKJiz9kM2SgAAAACA0hSTs6Wz7gUAAAAADE+BnC2d+W595nx7AAAAAIancM5mjrliyhAAAAAARphgriDJHAAAAAAjr0YRAAAAAMDoE8wBAAAAQAVkDGUtOHCz6kZ2GsoKAAAAMCISX3dPmXPMJYKoaq4wAAAAAIyQAjmbxR8KlZ8iAAAAAGAvMMccAAAAAFSAHnMF6TMHAAAAwMgTzBUilwMAAABgLzCUFQAAAAAqYHCPuSTLYhFV32Ns7BZAqqU1aiZOjFRLSyQ7dkT/9u2R7GhTq8eoxmecHU2vff3gjX29seXVr1A4AAAAsL8pImdLZ92LMVsa6ZmzovH5L4z6E0+K2kMOzXi9f9Om6FnyQHTfckv0/O3P0bd5sx9xrGhpidrpMwbXr75eVxwAAADst/K3+tMje7iqK79Rk0qno/kNb4rmF78sIpXK+b6aAw+MhgMPjIYnnhnJf7wjuv/+12j7yIci6et1LYzVuiSZAwAAoMqbxtXK4g/7gtraGP+hj0b9mU8tabdUbW00PPHJsb0uHSGYAwAAABhTBHMFVT7LbX7RS0oO5TK/g0x67NYlvw0AAABUI8HcWNfYGM3/+uqsL/UuWRxdN98Q/Rs3RtTURM2BB0bdUcdE3dHHRaqpUdkBAAAAjGGDgrls/aqSKPSO/VyFv279sSdEaty4jO3t3/p6dFx8UdZ9Us3N0XjOedH8kpdFzUEH6TCnjgEAAIBG8Ch/v8I5W0aPuSLWca266lLZ759euDDznNraov2Si3L+NklHe3Rcdkl0XPmbaH3NBRFJf8nfo/bAAyM1aXLUjBsf/TvaInn0kejbtGl4XyaVitopUwaOGxG7jt3WFn0b1kf09++VMkzVpqNm6tSonTo1ko6O6F2/PpIdbWUdq2bS5KidPj1S48dH9CfR37Y9+lY8FEln54jUsVRTU9ROnxE1EyZE/5Yt0btq5V4rFwAAAGBvKpyzGco6xtVMmJixrW/D+iw/bBY7d8aOb3+j6M+qPfDAaH75K6P+9CdG7fQZmZ+7cWN0//0v0XHxRdG3bm1Rx0zPmh0NT/2XqDv+xKhfeHhEY/YhtklHR/Tef290XvW76Lrx+kj6+oo6/qSvXxipurpB2zp+dWnsvPqqqJk4MZpf+q/R+OzzombChEHv6V30QHT+/sro/M2vivgNJkTTi18WDU9+SqRnzsp8Q39/9D64LLpuvD46f/eb6N+6tYzfeUK0vP6N0fiscyNVX//4oR99JNp/+qPo/PVlxf3mAAAAwD5DMDfWJZm9pWoPOTRS48dHsn37iH1M80tfES0XvCFSDQ0531M7dWo0Pff8aDz3OdHxkx9F+4++nzcsanrO82Pcu95T1Oenmpuj7qRTou6kU6Ln3rtj20c+GP2PbC5cgecvGBRkRUTUTD4g0vPmx8RPfS5qDpqWfb/Dj4hxCxYWDOaazn1OtL71PyPV3Jz7TTU1kZ6/INLzF0Tzq14bj77hNdG3alXRZV8zcVJM/L+vRXrW7MzXJh8Q4/7jnZGecXC0fe3LJf2m9aedEc0vfmnG9r6VK6LtK19ybQEAAECFCeYKqXAnpb6NGzO2pZqaYsJHPhltn/5E9G3eNOzPaH3r26P5JS8v+v2p2nS0vPb1UTv1oNj+uU/nfl9jeQtQ1B11TEz46Cdj63++teiec0PLZ+Inc4dyxf6+La97fbS89vWlfXZDQ6QamrIfN8dntVzwhqyh3J6aXviS6Lrpxui+686iz6X2wKlRf+LJGdt7GpvMawcAAABjgGCuoMomGD333JV1e/2JJ8Xkn/w8dv7+d9Hxq19G35rVZR2/8exz8oZySVtbpFpbI1KpzH2ffV70LHogT6+zzLJL+nqjf9266G9ri+jvj5ppB0XtlKkZ76s7+piof+rTouvaP5b8nZrPf2GkWscN6/dtfNq/lBzKDT5mcclcKlUTjc8+r/AhU6loPP9F0X3XHSNUpyVzAAAAUGmCuTGu5757o3fJ4kgvyFwEItXcHE0vfEk0veDF0X3n7bHz91fFzhuvi9i5s6hjp8aPj3H/790Z2/u3b4sdX/tKdN10fSSdnZFqaIj6k06N1rf/Z8bcc61v+vfY+cdrIuloz/k5/Rs2xM7r/xRdf74pepcsjqS7e9DrdUcfE+M//ImonTo4oGs659yygrk9Q7m+Nauj6883Rd/qVZF0tEdq4qSoO/yIaHjyUyLV2JR9/+bmGPeu92Z9Ldm+PTou/2X03PrP6Hv00agZNy5qD5sVDU96UjSc8eSI2trSTramJlI1NdF96z+j/ec/jVRvb9Sfclo0v+KVGWFow6mn7tpmrjkAAADYLwjmChgLEci2z30qJn/1m5Fqbsn+hlQq6o8/MeqPPzHGvf3/ReeVv432n/0k+rdvy3vcpvOelzF3WtLTE1vf+R/Rs3TJ49u6umLnX26KnmWL44Af/DRSLa2Pf3RLazQ++7zo+OUlGcfvXbsutn3iI7Hz+msj8gxJ7b7n7tj+pf+JSZ/5wqDtdUcdE0lNTVmrkiZ9fbHjK1+Mjt9ennX/VPMXo/WN/571920+77mRGpfZ4653+YOx5V3/Gf2PPjL4hfvvi86rr4zaQw6N8e/675z1Jldd6l3xUGz973dG0tsbERFdd94eNdOnReO/PGPIObdE6qBp0b9h/bDrrmgPAAAAKk8wV8gY6J3Uu3RJbPmPt8SEj34yag85NO97U+PGRfPL/jWazn1ubP/fz8bO667N+d6ms8/J2Nb1h6ujZ8nirO/v27AhOq++Kppf+JJB2xtOOyM6Lr0481h/vrHo79i3OPMzU01NUTttevStXVNyme342pej49eX5f5Z23dE25c+n/W1hqefnfn+7u7Y+qH35V2Qom/1qtjyzrfvWiW2hHrT8ctfRNLTM2jbzuuuywjmIiJqJ0yI/vXrhl939boDAACAihPM7SN6liyORy54VTS/7F+j5aWviFRLS973p8aNiwkf/VTUTp0W7Rf/LPP18eMjPXNWxvau22/Lfx733RsxJJire8JREQV6ttVMnx71Rx4V6dlzombSpEg1NUfUPl79UnV12febNLnkYK7v4Yej4/LLyirnVHNzpOfNyyyXG6+LvtVFrLTa3x9JV1dJn9l96z8zD7NxQ/bza2p2MQAAAMB+QjC3D0l27oz2H34vOn75i2h+9nnR9PwXFOxB1/rvb4ve5cui65Z/DNpeN29B1gUdms45NxqedOauJ6lU1LS2Dno9NWFCxj6p5uaoGTcu+rdlDp2tP+OJ0fraf4u6w48o6zvXNJceRPXcc2feobN5L4jZcyJVm3lZdA8pv5HU/2hmL7z+trYcBVJT9HF3/v53sfP6P2W+UGbZAAAAACNLMLcPSna0Rfsvfh7tl14cdcccE83nPCcannZWpJqyLGaQSkXr2/4zul79ikGbayaMz3rs+pNOLuucUuMnROwZzNXUxPj/965oev4Lh/dlGxpK3qV/W1vZH5caPyHr9t6VK/bOb9nXG0m2xTpGYKRp0tMTMWSILAAAADB2ZOl+kwx5MGYlSfTcdVds++wnY/PLXhCd11yV9W3pWXMifcSRg7btuXLpiFSkIaFgy0tePvxQrtxiaS8/mKtpac26vb+zQ30DAAAASpQ/Z0tnfT/7XHn0P7oltn/qE5FK1UTjM5+V8Xr9E46O3vvvf3xDifOgFV3PIiJVXx8tr3ld9rd1dMTOa/8UPUsWR7Jty8CQzZpx42LCxz+d97hFn8rOnWX/bll7r0VETV1j9CV7qS4lJb7XNQoAAAD7hgJt+HSJ71eCY/pUk9jx/e9mDeZqDjxw0HfJNh9cRMSO73wr+rduLfmj+x7eMHD8+uOPj1SWnmd9mzfGlje9Pvo2bsx4rXbGIXnKPymxGPrL/t2StuzfvWbaQRFLF+2luiSZAwAAgP1RoRa8OebGulQqIik+iOlbtyaSvt6MBQxS6cHP+zasz7p/9+23Rc+9dw/rlGsPzh6ydfzikqyhXERE7bRpY6K4+9aszbq97rjjo+vmG9VHAAAAYMQI5sa4lpe+IpL+vui47NKiVtOsmTw566qi/du2D3reu3JF9G/fFjVDFjtoOP30YQdzqdbs87T1rVmdc5+6Y44bE+Xdt3lT9K1bk9GDr+nsc6L9B9+LZEfbPlN3Gp7ytGh51Wszv+PyB2Pbpz/u4gIAAIAKq1EEY1xTc4x7+zti8oU/iIanPC2iJv9P1vKKV2fd3rd65eANSRLdf/9bxvuaX/iSqJ05s6hTq51yYIx753ui4YlPHnzoHTuyv//AA7NuT9XXR/OzzxszRb7zzzdnXigTJsaE934ga+g58D1q0zHuTW+NuvkLx8bFPWFi1C08PONRe9hhrisAAAAYC213RbBvqFuwMCZ+8rMx5WeXxLh/f1vUn3RK1B44NVLp9K4A5qhjYvwHPhLNL3lZ5s59fdF9260ZmzsuuShjW6qlNSZ/4zvRfP4Ls84TVzNxYjSc+dSY+InPxAG/+HU0n//CiLq6Qe/pXb4863doet75GUNqo6Ymxv3HO6Nm+vQxU9adl14cSV9vxvaGpzwtJn3jwmg47YxI1dcPbK89+NBofuGL44CLLo3mV746oialwgIAAAAFGcq6j6k95LBofsWrovkVryp6n84/XhP927ZmbO9Zsjg6r7kyms4+d9D2mvETYtw73xPj/t+7o2/92uhv2xGpdDpSEyZE7YFTC35ez333RP/WrVEzceLgyjZnXky68PvR+YuLo2/jxqidMSOazn1O1B11zJgq474NG6LjZz+Jlldnrixbd+QTYuLnvxQREUlbW0RzU95edAAAAAC5SBQK2ccXwOzbtDHav/WNnN+j7fP/E+k587IPv6ypidqDD43aYspoj+Mn3T3R/uMfxLj/eEfGW+vmL4y6D3wk8xCdHZFqai547KJ/s2H+bu3f+27UHXFk1J98as73pMaNG/7nl3quI7Uoq4VdAQAAoOIMZR3j+lauiKSzo6x9e1esiK3veHv0bd6U8z3Jzp2x5a1vjq4brhvR8+649JLovPqqot6btLfHtg9/YEyVe9LXG1vf867o/P1VZews9QIAAAAK02OugKTCXYs6r/1D7PzH36Lp7HOi8cynRt2xx2XO0zZE74qHovN3v42Oy34RSU9P4e/Y0R5bPvjeqD/51Gj911dF3fEnFBye2bdpY3T/8x+x809/jK7b/hkZXbCSJLZ96mPRfd+90fqa10btlCxDYPv7o+tvf43t//f5SHbuHNHfYCR+t6SnO7Z96qPRefXvovW1/xb1xx6Xc/GNpLc3um/7Z3T84pLoXrKopHPKtj3fe4f73ZIxUK8BAACAiNRnvvT13yYRz4mIWLN6VVz3pz8OesOmzZuis7MzIiJq6uujrnXCfl0gk/9w/aDnG550ytj6wZqao27unKidOTtqJk6KmvHjI+nsjP729uhfvz56li2Ovg0bhv0Z9UcfEzUHHxK148dHqrk5kh07or+jI/rWro6+VSujd9264o+XTkf68COjbuHhu+ad6+uLvg0bovu2f0bfpo37TN2oGT8h6o87PmqmHrTre/T3R/+OHdG7/MHoWfRAJDva3FEAAABgD9P+fMug548+82n79fft2bEt+ru7IyKiqakpDpxy4KDX/+Xpz4hDDj0sIiJSEVfoMbePSTo7ovveeyPuvXevfkbXLX8fueP19kbPvXdHz71379Nl3799W+y86QaVEAAAABgR5pgDAAAAgAoorcfcSK0ICQAAAED1SXy/PRnKWu0VBgAAAICKMJQVAAAAACogS485XcQAAAAAYPjy52zpEt+vAAEAAACgGAViJUNZAQAAAKACBHMAAAAAUAEZQ1kLD9w0tBMAAACAciS+7R70mAMAAACACkgrggJ0EAQAAABgL9BjDgAAAAAqQDAHAAAAABUgmAMAAACACjDHXEEmmQMAAABg5OkxBwAAAAAVIJgDAAAAgAowlLUQI1kBAAAA2Av0mAMAAACAChDMFdB41jMUAgAAAECJZCqFDQnmkhyP6pH09w16PuFjn1CRAAAAAErQeNYzYsLHPjFo29DMZf9XOGfTY26I9k99fFBFSdWmY+LHPhlNz3q2wgEAAAAooPGsp8eEj30iUrV7LG3Q1xft//NZhTOExR+G6L7pxoj4eLR84MORqqndtbG2NiZ88CORRBKdV1+lkAAAAACyaDrr6THhY5/MCOV2fP6z0X3tHxXQEIODuWwjV6twVdJc4dzED340IgnhHAAAAMAQu0K5TwnlHlNEzmYoaw7dN92YMaw1amtj4oc+algrAAAAwB6aznp6TPi4UK5Ugrk8hHMAAAAA+QnlyieYK0A4BwAAAJCdUG54BgVzhRdxrU7COQAAAIDBhHL5FZOz6TFXJOEcAAAAwC5CuZFRcjCXVPGjSzgHAAAAVLlcoVzb5z8bXdf+saqzo1KlVafSdN10Y0R8PFo+8OFI1dTu2rg7nIuI6Pz9lQoJAAAA2C/lC+X0lCudoaxlyNtz7pxzFRAAAACw32k66+kx4ROfFsqNID3mytR1040RqU9Gy/s/OLjn3Ec/ERM/+gkFBAAAAOzXkv6+aP/MJ6P7xusVRpn0mBuGrhuvj/ZPf3JwzzkAAACA/VzS3xftn/5kdAnlhkUwN0xdN16fOawVAAAAYH/V1xc7/uezQrkRIJgbAVnnnAMAAADY35hTbkSZY26EdN10Y3TddJaCAAAAAKAoWYK5RKkAAAAAwLDlz9kMZQUAAACACih9KKsOdQAAAAAwbJnBnOANAAAAAIavQM5mKCsAAAAAVEAZq7LqUgcAAAAAw6XHHAAAAABUgGAOAAAAACpAMAcAAAAAFSCYAwAAAIAKyFj8wdIOAAAAADB8hXI2PeYAAAAAoAIEcwAAAABQAYI5AAAAAKgAwRwAAAAAVIBgDgAAAAAqQDAHAAAAABWQztyUKBUAAAAAGLb8OZsecwAAAABQAYI5AAAAAKgAwRwAAAAAVEDmHHOmmAMAAACA4SuQs+kxBwAAAAAVIJgDAAAAgAoQzAEAAABABQjmAAAAAKAC0opg7Kk77oSImvIy0/5HH4m+FQ8N/pHnz4/UuAnDPq9kR1v0Llk8+Njz5kdqfPnHHnq+NdOmRe2MQzI/u2179C5dkrE9VZuO9LHHZT127/33RbKzU4UCAAAgQ82UA6P+KU+N9CGHROqAAyM6O6Jv65bovfvu6Lnl75H09OTdP71gYaRaxw2/rd22LXqXLs3ZHu69566C5xIRkV54eKRaWgdv7OyIngfu92OPYYK5MWjcZz8fqXR5P033dX+Ktk9/YtC25je9ZVfYN0y9994d2/7f2wdta3rNBVF/+hllH3Po+dY/9axo+bc3Zryvf/u22PKi50f09w/aXnvkkTH+f/4367G3vun10ffgMhUKAACAAanx46L1rf8Z9U87K3unmBe+JJK2HdHxnW/Gzqt+l/M4LW95W6SPOmbY59Nz5+2x/d3viFRDY4z/zP9E1NYOen3Hl78UXVdcnvcYNQdOjfFf/npGltDxg+8K5sY4Q1nZNyrq+AmRnjMvY3v9iScpHAAAAIprWx50UEy88AdRf9Yz8o5US41rjZZ3/le0/tf7IlKpUTm3vpUrovuG6zK2N7/sFZGqzd95p+mlr8gI5fq3b4udv7rMjz7W6+TQDcmQB4wVdSeemLEtfeLJCgYAAICCUo1NMf7T/xM1Uw4sep+Gs58VTa941aidY8dPfhRJf9+gbTUHHRT1T39G7u81eXI0nvPsjO07L/l5JJ0dfvgKK5Sz6THHPqNuSO+4VOu4qFuwUMEAAABQUONLXha1M2dlfS3fHG5Nr3pN1E6fPirn2LdmdXT/8Y+Z5/CKV2YMcR147UUvjWhoGLStf8uW2PnbX/vR9wHmmBuDdnzq45GqGdxVtunVF0TtzJmDtnVd8/voueXvgy++jRszjtfx7W9kXfwh1dIS4z7y8czP/+THon/79swb1Y62os6/+/pro/vPNxX13mznm7OyHnVMRGNDxM6uiIioO+74nDcmAAAAGGj/jmuNphe9OLOd+8gj0fbZT0XPXXdEqqExml7y0mh65WsGDV9NpdPR9MrXxI7Pf3bQvu3f+FrWxR9qxo+P1g9+JGN728c+HEl7e+Y5tG0b9Lzzpz+K+qc/fdDw1dqDD4n6M58a3ddfm/FZjc99XsYxd158USSdO/3w+wDB3BjUffONGdsanveCqI3BwVzvsqXRdeMNBY/Xu3Rp1u01EyZm3d5z793Rv3lz2effu2JFUedVrP4NG6Jm2rRI1ddH/dHHRvc/b4mIwfPL9a1fP2r/ggEAAMC+pf60J0WquWXwxiSJ7R/7cPTef++up50d0fGjH0Rq0uRoPO+5g/c/8ykRX/5iRHf3423fJYuzt7WnTMneVr77rujftrXgufatXxdd11wdjc8+b9D25n991a456JLHB0Q2vvDFkWpsGtyG3rw5On/3Gz/6PsJQVsa8nrvvGvhz+oTHw7j0SY//ufeeuxUUAAAAWdWfcUbGtt577x4I5fa085KfZ2xLNTVH3fEnjtr5dv7sx5H09g7aVjtrdtQ/8cmPn1NLazQ+/wWZ+178s4iuLj/6PiJLMGf5B8aWnrvvfPxmetKuxR5qpk2L2ukHP35Dve8eBQUAAEBW6aOOydjW/Y+/Z31v3/p10bdyZcb2+qOPHrXz7X/44ej+/e8ytje94pUDf258/vmRamkdvN+mjdF15RV+8DElf86mxxxjXu9dj/eYq501O1IHHBD1J52yx01zbfSVMFcdAAAA1SM1flzUTJqUsb3vwWU59+lbnvlazWEzR/W8O37200j2GDobEZFesDDqTj41Uo1N0fjCzDnzOi76ad6FLBh7BHOMeX3r10b/pt3BWyoV9SecPGiF1t67DWMFAAAgu9pDDsve1nzkkdzt0Ecy511P5zjO3tK/eVPW3m/Nr3xVND73eVEzfvAij/0bNkT376/0g+9jLP7AiGt+3euj+XWvL/i+rit+Ezu+/MWijtl7z91R/y9Pj4iI+lNOibpjTxh4bc856AAAAGBPqfHjs25POtpz7pN0dGZunDhh1M+94+Kf7VoEoqFhYFv6CUdH7Zz5Ge/NNi8dY9/gYC7bcNek0BuorGQv7FvK7zzcz0+KOF4SPXfdORDM1Z35lEHLRvfec3fUHHzwML8HAAAA+6NUU1P2Fml7W+42Y/uOzOM0NhXZxhyJtvbuPR7ZHJ1XXB5NL3rpkO/UOOh53/q10fWHq7WBx4Qk/08+5LmhrOwTuu+58/Eb0B6hXPLII9G3bo0CAgAAIKuaxsbsL7R35tynP1swV18fqZraUT//nRdfFEnnzrzv6fzxjyLp01tun6yfioB9Qf/q1dG/5dGM7T1336FwAAAAyCnpz9GLrCaVc59Ube2YOf/+rVti529+lfP1vrVrovvaP/qh91GlzzGnV+QYurtE5UeyZtF7z13Rc999hd/3wP3F9wJOkui5++5oeMpTB73Uc8/duc/XSFYAAAB2Zu8Zl2pqiWT7tuyvNbdkNjH7+iLp66tIW3vnJRdF43Ofl/W8On74/eLOizHJ4g+MuO5/3hqdP/vRiB+39+47M4O5uyz8AAAAQG79nTmCudbWiJzBXHPGtqS9vXLfYfv22Pm730bTS14+aHvfurXRfcN1fuR9mGCOfUb3X/4cqT3nBuhPom/lCgUDAABATsmjj2bdnq33Wb7Xkkc2V/R79G/clLlt8+aI/n4/8j5MMMc+o3/Txui8+CIFAQAAQNH61qzaFV7VDJ5mv2batIhlS7LuUzN9euZx1q1VmIw4iz8AAAAA+62kc2f0b9yYsT29YH7OfdLzF2Rs63twmcJkxAnmAAAAgP1a9+23ZWyrf+KZEanMlVnTCxZGzYFTM7b33HO3gmTECeYAAACA/VrPX/+csa121uxoOOsZgzfW1ETTBW/IeG/SviN677b4ICPPHHNjUMt/vDMiPTgzTR98SMb7Gp72L1E7e9agbX2LHoidV11Z0fOvf+ITo+agA4t671g4XwAAAPZvPbfeEv0bH46aqQcNbn+/+7+jZurU6Ln1lki1joumF74k6k4+JWP/rmuujqS3V0Ey4jKCuUSZVFzDuedFKl04M00/4ahIP+GoQdu6G5sqHnSlFx4e6YWHF/XesXC+AAAA7N+Snp7o+PEPovXd7x20PVVXF82vf2PE69+Ye9+dndF5yc8VIuXVvQKvpzPfnuQ9hOBu7P/gyTArRzKKv3Mxn5WMQlkAAACwf9v5h2ui/ownR/0ZTyxpv/ZvfC36Nm8qqS06mm1U7d6xrHDOZo45AAAAYP/X1xdtn/5Y9Nxxe9Hvb7/wm7HzyiuUHXuNYA4AAACoCknnztj2nnfGjq9/Jfo3bcz/3o7O6LntNoXGXpX6zJe+/tsk4jkREatXrog/XPP7QW/YsmVL7OzqioiImrq6qG0ep9QAAACAfVtNTdQdfmTUHHJI1E6ZEjWTJkfjC1406C1J247Y9p53RO+SxcqLovR1tEV/T09ERDQ2NMSkSZMGvf7Ms8+JQ2fOioiIVMQVVmUFAAAAqk9/f/Tcf2/E/fcObEp6e6LpJS8feJ4a1xoTvvCl2P7e9+x6L4wwQ1kBAAAAIqL9O9+O7ptuGLQt1dIaDec8W+GwV2T2mLOcBwAAAFCN+vtj+2c/FRMOmBJ1Tzgqku7uaP/Ot2Lnr36pbChPgZxNjzkAAACAx3R1RduH3h/d//h7bH3LG4Vy7FXmmAMAAADYQ/+2rbH9/e9REOx1eswBAAAAQAUI5gAAAACgAgRzAAAAAFABgjkAAAAAqADBHAAAAABUgGAOAAAAACpAMAcAAAAAFSCYAwAAAIAKSGduSpQKAAAAAAxb/pwtPfStSUm7AwAAAABDFZOzGcoKAAAAABUgmAMAAACACkiXvovBrQAAAAAwXHrMAQAAAEAFZPaY0yEuIiIOPmymQgAAAAAYAWtXrazOL14gZ0urGtkdfvQxCgEAAABgBFRtMFeAoawAAAAAUAF6zOWw6J67FQIAAAAAe41gLgddLAEAAADYmwxlBQAAAIAKEMwBAAAAQAWUNpQ1iYLLvAIAAABAVSoxN9NjDgAAAAAqQDAHAAAAABUgmAMAAACACsgyx5xJ5AAAAABg+PLnbHrMAQAAAEAFCOYAAAAAoAIEcwAAAFCiI496Qhx51BMUBDAsGXPMmWEOAAAAAIavUM6WVkTlmz5tRtQ31CsIAACAKjN+/PiIiJg5c5bCoKp1d3XH+g3rFESZBHNlmjtnXsxyAwYAAKhKdY11ERHR0tCiMKh641pbYsmypQqiDIODuSQy+9gZ25pBKAcAAACwy6GHzoyIEM4NVUTOpsdciebPnR+HHTZz4PnmzZujs7NDwQAAAFSRA6dNjYiITRs2KgyqVlNTc0yZMiUidoVzSRKx9EHhXCkEcyWYO2feoFBuw4b1sWrVSgUDAABQZZrHNUdExPr15taiunV3d8WMGQdHRMRhh82MVErPuVII5oo0dPjqhvXrhHIAAADV6rHhaIn5n6hua1aviogYCOcMay2NYK4IQ0O59UI5AACAqpYM+X+oZquFc2UTzBVQbig3Z84shQfAPqFte1ts2vyIggAAoGzCufLUKILc9JQDAAAAKM7q1ati3bq1A88PPXRmLJg3X8HkocdcDsMN5ZYvX6EQAQAAgKqi51xp9JjLQk85AAAAgPLoOVe8IT3mksicurK6prKcNm364FBu3VqhHAAAANnbylZlhaxWr1oZqYiYvkfPue07dsSGDeur7D6RP2fTY26I+rq6gT9v2rRJKAcAAABQhlWrVsamTZsGnu+ZubCLYC6Pzo52hQAAAABQJtlKfoI5AAAAAKiAMlZlrZ7x80lU2wx7AAAAaCHD3rxGXDV7SiuCQtVHhQEAACBfuxFwjZRHMFeo7qg/AAAA5Gs3Aq6RMqWVFwAAAACMvEI5W7rkPQAAAACAwgrkbOlSjyW3AwAAAKAcie83SI0qAQAAAACjz+IPBekjCAAAQK62ojYjUD7BXKFbrXssAAAAOdqK2ozAcBjKCgAAAAAVIJgDAAAAgAoQzAEAAABABQjmAAAAAKACsiz+YObKwWWhPAAAAMjXbgRcI+V9/7TyVF8AAAAA9jr9nzKkFYEKAwAAwDDajYBrpEyCuQJ1R/0BAAAgX7sRcI2Uy+IPAAAAAFABgjkAAAAAqABDWQvS6RIAAIBcbUVtRqB8eswBAAAAQAXoMVeIf/wAAAAgV1tRmxEYhnTOmwsAAAAAUL4COVt66HuT0vYHAAAAAIYoJmczlLXkIgQAAIBczWzANVI8wZzqAwAAQJltRW1GYDisygoAAAAAFaDHXD5GsgIAAFCo3Qi4RsqkxxwAAAAAVECWHnOiTAAAAAAYvvw5m6GswyxAAAAAqrmtqM0IlM9QVgAAAACoAMEcAAAAAFSAoax5JBGR6JUMAABAtgajNiMUe6mQQ1qRqjIAAAAAe18ScpfBDGUFAAAAgAowlDUvSS4AAACF2o2Aa6Q8eswBAAAAQAUI5gAAAACgAjKHsuphOLgslAcAAAD52o2Aa6TM76/HHAAAAABUgMUfCvCPHwAAAORqK2ozAsORznVz4bHSUCIAAADkazcCrpHyvr2hrAAAAABQAYI5AAAAAKgAc8wVolcyAAAAudqK2ozAMKQz7yxJjrsNAAAAAFCcwjmbHnNFFSIAAABkaytqMwLlM8ccAAAAAFSAYA4AAAAAKsBQ1jyyjQQGAACAPduNgGukXIK5QrVHDQIAACBfuxFwjZTJUFYAAAAAqIDSe8xVVdKpyxwAAAAayTBi14hLZhA95gAAAACgAgRzAAAAAFABgjkAAAAAqIDBc8xlm1LN2F8AAAAAKE0ROVtaKeUpv2TXAwAAAHK1GwHXSLkEc4WrkCIAAAAgR1tRmxEonznmAAAAAKACMnrMyfoBAAAAYPgK5Wx6zAEAAABABWSZYy5/lre/96jTYxAAAABg5GVbpLQ6vnVuFn8YXvkBAABQzW1FbUZgGARzBe+07rIAAADkazcCrpHyCOZUHwAAAMpsK2ozAsNRYjCnBxkAAAAA5bJ6wZ6syppHS+s4hQAAAABQJtlKfoK5Ibq7uwf+PG36jJg7b4FCAQAAACjR3HkLYtr0GQPP98xc2MUcc0Os37AuWlpaYvasORERcejMWZGKiGVLFyscAAAAdts9XC0x3RNkM2fu/Dh05qyB5ytXrYj1G9YpmCH0mMti2YNL46EVyweeHzJzVsybv1DBAAAAABQwZ+78OGz2nIHnK1etiCU6PGUlmMtBOAcAAABQGqFcaQRzeQjnAAAAAIojlCtd5hxzhscPsuzBpRERA3POHbJ7fLQ55wAAAAB2EcrlUCBns/hDEXKFc0tVMAAAAG1uqHJCufIJ5oqUM5xbskjhAAAAVJvHEjmrslLl5sxbEDOFcmUTzJVg2YNLoyaVipkzZ0fErnAuXV8f7Tt2KBwAAIAqMm7ChIiIOGzWHIVB1WppbY1p02cMPF+58qFYsmyJgimBYK5Ej1Wwx8K5PSsgAAAA1aGusS4iIloaWxUGhFCuXFmCOd1wC1mybEn0J8nAsFYAAACAarVy1QqhXE75czY95sq07MGl0dHREfX19QoDAACgykw/ZNfoqfVr1ikMqlp3d3esW79WQZRpUDCXRGaOp/9cbioeAABAdWoZ3xIREStWPqQwgKyKydlqFBMAAAAAjD7BHAAAAABUgGAOAAAAACrA4g/DMGP6wRZ/AAAAqELjx0+IiIhZM2crDKqaxR+GRzBXpnlz58fsWXMUBAAAQBWqa6yLiIjWxlaFQdUb19oai5cuVhBlMJS1DEI5AAAAgF0OO2xWLJy/UEGUQY+5Ei2YtyBm7tFVefPmzdHZ2aFgAAAAqsiB06ZGRMSmDRsVBlWrqak5pkyZEhG7wrkkSWLJsiUKpgSCuRLMmzt/UCi3YcP6WLVqpYIBAACoMs3jmiMiYv36dQqDqtbd3RUzZhwcEREzZ86OVCplWGsJBHNFGjp8dcP6dUI5AACAapU89v+JsqCqrVm9KiJiIJw77LBZERHCuSIJ5oowNJRbL5QDAACoasmQ/4dqtlo4V7Z0zrtLrjtPld11yg3l5syZpXYBsE9o294WmzY/oiAAAChb1nAuqcJwLinwfAirsuYxb+78mD1bTzkAAACAQlavXhXr1q0deH7YTKu1FmIoaw7DDeWWL1+hEAEAAICqktFzbuasiDCsNRc95rLQUw4AAACgPHrOFS9Lj7nqnrpy+vQZg0O5dWuFcgAAAGRvO1uVFbJavWplpCJi+h4957bvaIv169dV570iBz3mhqivqx/486ZNm4RyAAAAAGVYtWplbNq0aeD5npkLuwjm8ujsaFcIAAAAAGWSreQnmAMAAACACsiYY67w6Pj9ffx8MuhPZgsAAACgWlvIMLLXSPUlLYW+bVoVKVR8brMAAACU2+wG1wi5CeYK1R31BwAAgHztRsA1UiZzzAEAAABABQjmAAAAAKACBHMAAAAAUAGCOQAAAACoAIs/FGSWQgAAAHK1FbUZgfIJ5grdat1jAQAAyNFW1GYEhmNwMJdEZtjvJgMAAAAApSkiZzPHHAAAAABUgGAOAAAAACpAMAcAAAAAFTBk8QeTzBUuDwAAANBmBtdIMd89f86mxxwAAAAAVEBaEeShwxwAAACF2o2Aa6RMgrkCdUf9AQAAIF+7EXCNlMtQVgAAAACoAMEcAAAAAFSAoawF6XQJAABArraiNiNQvnSuWwsAAAAAUL5COVt6pA9YdSUIAABA9ba2tRmhrEuHXcwxBwAAAAAVIJgDAAAAgAqw+ENeSehkCQAAQP52I+AaKY9gTvUBAACgzLaiNiMwHOmcdxcAAAAAoHwFcjY95goVnqASAACAMhvd4BpRBPlY/AEAAAAAKiBLjzlRJgAAAAAMX/6cLT3Cx6u6AgQAAKCaG9vajFDWpUNEGMoKAAAAABUhmAMAAACACihjVdbq6XOYRESiiyUAAAA5msbajFDUpZJ3SzXTYw4AAAAAKkAwBwAAAAAVkFYE+SShiyUAAAD5242Aa6Q8eswBAAAAQAUI5gAAAACgAjKGsupgOKQwFAgAAAD52o2Aa6TMr6/HHAAAAABUgMUfCvCPHwAAAORqK2ozAsMhmCt4q3WbBQAAIF+7EXCNlMdQVgAAAACogMwec4JMAAAAABi+AjmboazDLEAAAACquK2ozQgMQzr33QUAAAAAKF/+nE2PuWEWIAAAANXcVtRmBMpn8QcAAAAAqADBHAAAAABUgKGseSShUzIAAAD5242Aa6RcgrlCtUcNAgAAIF+7EXCNlMlQVgAAAACoAD3m8tJlDgAAgELtRsA1Uh495gAAAACgAgRzAAAAAFABgjkAAAAAqADBHAAAAABUgMUf8kiSXQ8AAADI1W4EXCPlGhTMZVuDVPkpAQAAAHK1FbUZgdx3iUI5m6GsAAAAAFABgjkAAAAAqIDBc8wZywoAAAAAw1dEzpYueQ8AAAAAoIDCOZtVWYspQwAAAMjWVtRmBIZBMFfwTusuCwAAQL52I+AaKY9gTvUBAACgzLaiNiMwHFZlBQAAAIAKEMzl0dI6TiEAAAAAlEm2kp9gboju7u6BP0+bPiPmzlugUAAAAABKNHfegpg2fcbA8z0zF3Yxx9wQ69avjZaWlpg9e25ERBw6c1akImLZ0sUKBwAAgN12zy6XmGUOspkzd34cOnPWwPMVKx+KdevXKpgh9JjLYumyJfHQQw8OPD9k5qyYN3+hggEAAAAoYM7c+XHY7DkDz1esfCiWLFmkYLIQzOUgnAMAAAAojVCuNIK5PIRzAAAAAMURypVOMFeAcA4AAAAgP6FceSz+UISly5ZERAwsCHHI7skLl1oQAgAAoKpZ+gGEcsMhmCtSznBORQMAAKg+jyVyVmWlys2ZtyBmCuXKJpgrwdJlSyKVqolZs2ZHxK5wLl1fH+07digcAACAKjJuwoSIiDhs1hyFQdVqaW2NadNnDDxfseKhWLJUKFeKjGBO1p/fYxXssXBuzwoIAABAdahrrIuIiJbGVoUBIZTLpVDOli55D2LJ0kWRJP0Dw1oBAAAAqtWKlUK5nArkbOmS9yAidg1rbe/oiPr6eoUBAABQZWYcenBERKxbvVZhUNW6u7tj3bo1CiKn/DmbOeaGQcUDAACoTi3jWyIiYsWK5QoDKFuNIgAAAACA0Vd6jzkjXQEAAEAbGRg2PeYAAAAAoALMMTcMM2YcEvUNFn8AAACoNhMmTIyIiFmz5ygMqlp3l8UfhkMwV6b58xbE7DlzFQQAAEAVqmusi4iI1sZWhUHVGzeuNRYvXqQgymAoaxmEcgAAAAC7zJw5OxYuPFxBlEGPuRItWHB4zJo1e+D55s2bo7OzQ8EAAABUkQOnTY2IiE0bNioMqlZTU3NMmTIlInaFc0kSsWSJnnOlKDGYS6Kal5yZP2/hoFBuw4b1sWrVSrUIAACgyjSPa46IiPXr1ykMqlp3d1fMmHFwRETMmjU7UqmIxYsfqOISKS0302OuSPPnLRw0fHXD+nVCOQAAgGpveyeJsqCqrVm9KiJiIJybOXNXh6bqDueKJ5grwtBQbr1QDgAAoKolQ/4fqtlq4VzZBHMFlBvKzZkzS+EBsE9o294WmzY/oiAAACibcK48VmXNQ085AAAAgOKsXr0q1q1bO/B812qtRyiYPPSYy2G4odzy5SsUIgAAAFBV9JwrjR5zWegpBwAAAFAePeeKp8fcEDOmHzI4lFu3VigHAADAELuXfbAqK2S1etXKSEXE9D16zrVtb4t169conD3oMTdEfX3dwJ83bdoklAMAAAAow6pVK2PTpk0Dz/fMXNhFMJdHZ0e7QgAAAAAok2wlP8EcAAAAAFSAOebySGJg1gAAAADI2m4EXCPlyhLMpZTKoOqjCgEAAJCv3Qi4RnLJn7OlS3x/9dUd91gAAADytRsB10guBXI2c8wBAAAAQAUI5gAAAACgAgRzAAAAAFABgjkAAAAAqICMxR+s/TCUmTwBAADI1VbUZgRyK5SzpRVRgVuteywAAAA52orajMBwGMoKAAAAABUgmAMAAACAChDMAQAAAEAFCOYAAAAAoAIs/pBXElbYAQAAIH+7EXCNlEePOQAAAACoAD3m8tFhDgAAgELtRsA1UibBXIG6o/4AAACQr90IuEbKZSgrAAAAAFSAYA4AAAAAKsBQ1oJ0ugQAACBXW1GbESifHnMAAAAAUAF6zBXiHz8AAADI1VbUZgSGQY85AAAAAKgAwRwAAAAAVIChrHkloV8yAAAA+duNgGukPII51QcAAIAy24rajMBwGMoKAAAAABWgx1w+RrICAABQqN0IuEbKNCSYS+1+DN0GAAAAABSvcM5mKCsAAAAAVIChrAXpcwkAAECutqI2I1A+PeYAAAAAoAIG95gzxRwAAAAADF8ROZuhrHkkEZHolQwAAEC2BqM2IxR7qZCDoawAAAAAUAGCOQAAAACoAENZ80pCp0sAAADytxsB10h59JgDAAAAgAoQzAEAAABABRjKmo+RrAAAABRqNwKukTLpMQcAAAAAFaDHXAGCXQAAAHK1FbUZgeEQzBW81brNAgAAkK/dCLhGymMoKwAAAABUgGAOAAAAACrAUNZC9LgEAAAgV1tRmxEYhkHBXGr3Y+g2AAAAAKB4xeRseswV5J8/AAAAyNVW1GYEymeOOQAAAACoAMEcAAAAAFRA6UNZq6iXbhI6JQMAAKCJDCN2jbhoBjHHXKHao8IAAACQr90IuEbKZCgrAAAAAFSAHnN56TIHAABAoXYj4Bopjx5zAAAAAFABWXrMpZQKAAAAAAxb/pxNjzkAAAAAqADBHAAAAABUgMUf8kiSXQ8AAADI1W4EXCPlEswVrkKKAAAAgBxtRW1GoHyGsgIAAABABWT2mLMoKwAAAAAMX4GcTY85AAAAAKgAwRwAAAAAVIDFHwoxjycAAAC52orajMAwCOYK3mndZQEAAMjXbgRcI+VJl16UyX5eXRLVBwAAgCLax9qMUNp1k2TkLvvrvaFY5pgDAAAAgAoQzOXR0jpOIQAAAACUSbaSn2BuiO7unoE/T5s+I+bOW6BQAAAAAEo0d96CmDZ9xsDzPTMXdrH4wxDr1q2JlpaWmDNnXkREHDpzVqQiYtnSxQoHAACA3XbPJJWYZQ6ymTN3fhw6c9bA8xUrlse6dWsUzBB6zGWxdOniWL582cDzQ2bOinnzFyoYAAAAgALmzJ0fh82eM/B8xYrlsXjxAwomC8FcDsI5AAAAgNII5UojmMtDOAcAAABQHKFc6QRzBQjnAAAAAPITypXH4g9FWLp74YfHFoQ4ZPfkhUstCAEAAFDVLP0AQrnhEMwVKWc4t2SRwgEAAKg2jyVyVmWlys2ZtyBmCuXKJpgrwdKli6MmVROzdle4Q2bOinR9fbTv2KFwAAAAqsi4CRMiIuKwWXMUBlWrpbU1pk2fMfB8xUPLY/ESoVwpBHMleqyCPRbO7VkBAQAAqA51jXUREdHS2KowIIRy5bL4QxkWL3lg0IIQAAAAANVqxQqhXLn0mCvT0qWLo6OjI+rr6xUGAABAlZlx6MEREbFu9VqFQVXr7u6OtWtXK4gyCeaGQcUDAACoTi3jdw1hfeihBxUGULYswVxKqQAAAADAsOXP2cwxBwAAAAAVIJgDAAAAgArIGMpqIGvxDj74UIs/AAAAVKEJEyZERMTs2XMVBlXN4g/5FcrZLP5QpvnzF8acOfMUBAAAQBWqa6yLiIjWpnEKg6o3rrU1Fi1+QEGUwVDWMgjlAAAAAHaZOWtOHL7wCAVRBj3mSrRwwRExa/acgeebN2+Ozs4OBQMAAFBFDpw2NSIiNm3YqDCoWk1NzTFlypSI2BXOJUnE4iV6zpVCMFeC+fMXDgrlNmxYH6tWrVQwAAAAVaZ5XHNERKxfv05hUNW6u7tixoyDIyJi1uw5kUqFYa0lyAzmrP6Q1dDhqxvWrxPKAQAAVKvksf9PlAVVbc3qVRERA+HczFm7OjQJ53YrkLPpMVeEoaHceqEcAABAVUuG/D9Us9XCubIJ5gooN5SbM2eWwgNgn9C2vS02bX5EQQAAUDbhXHmsypqHnnIAAAAAxVm9elWsW7d24LnVWgvTYy6H4YZyy5evUIgAAABAVdFzrjR6zGWhpxwAAABAefScK54ec0PMmHHI4FBu3VqhHAAAAEPsXvbBqqyQ1epVKyMVEdP36Dm3va0t1q1bo3D2oMfcEPX1dQN/3rRpk1AOAAAAoAyrVq2MTZs2DTzfM3NhF8FcHp0d7QoBAAAAoEyylfwEcwAAAABQAeaYyyOJgVkDAAAAIGu7EXCNlEswV7D6qEIAAADkazcCrpHyCOYK1R31BwAAgHztRsA1UiZzzAEAAABABQjmAAAAAKACBHMAAAAAUAGCOQAAAACoAIs/FGSWQgAAAHK1FbUZgfIJ5grdat1jAQAAyNFW1GYEhmNIMJfa/Ri6DQAAAAAoXuGczRxzAAAAAFABgjkAAAAAqADBHAAAAABUgMUf8krCCjsAAADkbzcCrpHy6DEHAAAAABWgx1w+OswBAABQqN0IuEbKlC65MJPqqTByOQAAAIpsQgKFrpEqy5WKYSgrAAAAAFSAYA4AAAAAKmDwUNbU7sfQbVVNx2QAAABytRW1GYEcisjZ9JgDAAAAgAqwKmsh/vEDAACAXG1FbUZgGPSYAwAAAIAKEMwBAAAAQAVkDGVNKZM9JKFfMgAAAPnbjYBrJLtCOZs55lQfAAAAymwrajMCw2EoKwAAAABUgB5z+RjJCgAAQKF2I+AaKZMecwAAAABQAYI5AAAAAKgAQ1kL0ucSAACAXG1FbUagfHrMAQAAAEAFCOYAAAAAoAIMZc0jiYhEr2QAAACyNRi1GaHYS4Uc9JgDAAAAgAoQzAEAAABABWQZyppSKgOS0OkSAACA/O1GwDWSS/6cTY85AAAAAKgAwRwAAAAAVIBVWfMxkhUAAIBC7UbANVImPeYAAAAAoAL0mCtAsAsAAECutqI2IzAcgrmCt1q3WQAAAPK1GwHXSHkMZQUAAACACiijx5ykEwAAAIByyJX2ZCir+gIAAEC5bUVtRmAYDGUFAAAAgArQY64g//wBAABArraiNiNQvsxgLqVQAAAAAGDYCuRshrICAAAAQAUYyppHEjolAwAAkL/dCLhGyiWYK1R71CAAAADytRsB10iZDGUFAAAAgArQYy4vXeYAAAAo1G4EXCPl0WMOAAAAACpAMAcAAAAAFSCYAwAAAIAKEMwBAAAAQAVY/CGPJNn1AAAAgFztRsA1Ui7BXOEqpAgAAADI0VbUZgTKZygrAAAAAFSAYA4AAAAAKkAwBwAAAAAVkDHHXCpSSgUAAAAAhqlQzmbxh0LM4wkAAECutqI2IzAMgrmCd1p3WQAAAPK1GwHXSHkEc6oPAAAAZbYVtRmB4bD4AwAAAABUgGAuj5bWcQoBAAAAoEyylfwEc0N0d3cP/Hna9Bkxd94ChQIAAABQornzFsS06TMGnu+ZubCLOeaGWLduTbS0tMacufMiIuLQmbMiFRHLli5WOAAAAOy2e3a5xCxzkM2cufPj0JmzBp6vWLE81q1bo2CG0GMui6VLF8XyB5cNPD9k5qyYN3+hggEAAAAoYM7c+XHY7DkDz1esWB6LF92vYLIQzOUgnAMAAAAojVCuNIK5PIRzAAAAAMURypVOMFeAcA4AAAAgP6FceSz+UISlSxftrmS7FoQ4ZPfkhUstCAEAAFDVLP0AQrnhEMwVKWc4t2SRwgEAAKg2jyVyVmWlys2ZtyBmCuXKJpgrwdKli6KmJhWzZs+NiF3hXLq+Ptp37FA4AAAAVWTchAkREXHYrDkKg6rV0toa06bPGHi+4qEHY/HiBxRMCTKDuZRCyeexCvZYOLdnBQQAAKA61DXWRURES2OrwoAQyuVUIGez+EMZFi9+YNCCEAAAAADVasWK5UK5MhnKWqalSxdFR0d71DfUKwwAAIAqM+PQQyIiYt3qNQqDqtbd1R1r165WEGUSzA2DigcAAFCdWsbvGsL60PIHFQZQttKDOQvOAAAAUO0SbWRg+MwxBwAAAAAVIJgDAAAAgAowx9wwHHzwoRZ/AAAAqEITJk6MiIjZc+YqDKqaxR+GRzBXpvkLDo85c+cpCAAAgCpU11gXERGtTeMUBlVv3LhxsWjR/QqiDIaylkEoBwAAALDLzNlz4vDDj1QQZdBjrkQLFx4Rs/boqrx58+bo7OxQMAAAAFXkwGlTIyJi04aNCoOq1dTUHFOmTImIXeFckiSxePEDCqYEgrkSzF9w+KBQbsOG9bFq1UoFAwAAUGWaxzVHRMT69esUBlWtu7srZsw4OCIiZs2ZG6lUyrDWEmQJ5lJKJYuhw1c3rF8nlAMAAKhWyWP/nygLqtqa1asiIgbCuZmz50RECOcG5M/Z9JgrwtBQbr1QDgAAoKolQ/4fqtlq4VzZBHMFlBvKzZkzS+EBsE9o294WmzY/oiAAACibcK48VmXNQ085AAAAgOKsXr0q1q1bO/Dcaq2F6TGXw3BDueXLVyhEAAAAoKroOVcaPeay0FMOAAAAoDx6zhVPj7khZhx8yOBQbt1aoRwAAABD7F72waqskNXqVSsjFRHT9+g5t71te6xbu0bh7EGPuSHq6+sH/rxp0yahHAAAAEAZVq1aGZs2bRp4vmfmwi6CuTw6O9oVAgAAAECZZCv5CeYAAAAAoALMMZdHEgOzBgAAAEDWdiPgGimXYK5g9VGFAAAAyNduBFwj5RkUzKV2P4Zuq+q6o/4AAACQr90IuEayKCZnM8ccAAAAAFSAYA4AAAAAKkAwBwAAAAAVIJgDAAAAgAoYvCqr1R+yMJMnAAAAudqK2oxADkXkbGmlVOBW6x4LAABAjraiNiMwHIayAgAAAEAFCOYAAAAAoAIEcwAAAABQAYI5AAAAAKgAiz/klYQVdgAAAMjfbgRcI+XRYw4AAAAAKkCPuXx0mAMAAKBQuxFwjZRJMFeg7qg/AAAA5Gs3Aq6Rcg0J5lK7H0O3AQAAAADFK5yzmWMOAAAAACrAUNaCdLoEAAAgV1tRmxEonx5zAAAAAFABJfaYq4blEJK8TwEAAECHOSj3wqmyXKkAPeYAAAAAoAIEcwAAAABQARZ/yKsaulgCAAAwvHYj4Bopj2BO9QEAAKDMtqI2IzAchrICAAAAQAXoMZePkawAAAAUajcCrpEy6TEHAAAAABUgmAMAAACACjCUtSB9LgEAAMjVVtRmBMqnxxwAAAAAVIBgDgAAAAAqwFDWPJKISPRKBgAAIFuDUZsRir1UyEGPOQAAAACoAMEcAAAAAFRA5lDWlEJ5XBI6XQIAAJC/3Qi4RnIokLPpMQcAAAAAFSCYAwAAAIAKsCprPkayAgAAUKjdCLhGyqTHHAAAAABUQEaPOWs/DCbYBQAAIFdbUZsRyKdQzmYoa8FbrdssAAAA+dqNgGukPFmCOX3mAAAAAGD48uds5pgDAAAAgAowlLUQPS4BAADI1VbUZgSGQY85AAAAAKgAPeYK8s8fAAAA5GorajMC5dNjDgAAAAAqoPQec/v7Pwb4xw4AAACAkZeE3GUIQ1nVFwAAAIbRbgRcI+USzBWqPWoQAAAA+dqNgGukTOaYAwAAAIAK0GMuL13mAAAAKNRuBFwj5dFjDgAAAAAqQDAHAAAAABUgmAMAAACAChDMAQAAAEAFWPwhjyTZ9QAAAIBc7UbANVIuwVzhKqQIAAAAyNFW1GYEymcoKwAAAABUgGAOAAAAACpAMAcAAAAAFSCYAwAAAIAKsPhDIebxBAAAIFdbUZsRGIbMYC6lUAbfad1lAQAAyNduBFwjORTI2fSYU30AAAAos62ozQgMhznmAAAAAKACBHN5tLSOUwgAAAAAZZKt5CeYG6K7u2fgz9Omz4i58xYoFAAAAIASzZ23IKZNnzHwfM/MhV3MMTfEurWro6W1JebMnR8REYfOnBWpiFi2dLHCAQAAYLfds8slZpmDbObMnR+Hzpw18HzFQ8tj3drVCmaILMGcZVmXLl40UIkiIg7ZXZGEcwAAAAD5zZk7Pw6bPWfg+YqHlsfiB+6r0tLIn7MZyprD0sWLYvmDSweeHzJzVsybv1DBAAAAAOQglCuNYC4P4RwAAABAcYRypRPMFSCcAwAAAMhPKFceiz8UIdecc0vNOQcAAFDVLP0AQrnhEMwVKWc4t2SRwgEAAKg2jyVyVmWlys2ZtyBmCuXKJpgrwdLFi6ImVROz5syNiF3hXLq+Ptp37FA4AADA/2/v3mLkPO/7jv/enT2Qu1yS5mlFSqJISqKlSKRct7WdJrUrKQl64xgFiuQiyKFo7bYu1ABFc2EURtMajYGiQIEYCWC3QIoWAZK0Vy2QqxaJJVu2LMsyqAMPEilKpEhTJCVxyT0f3l7sgbs7exouuTPv7udjEPC72pmdeWeuvnie/8MmMtA/kCQ5eOiIm8Gm1bNtW+7bf2D2+vy5szl96k03pgHCXINmvmAzcW7uFxAAAABgMxLl7ozDH+7A6VNvzjsQAgAAAGCzOv/OOVHuDtWtmCvck1V56/SpDA4MpLOry80AAAAANqXRkZG8f/GCG7GElTqbraxr4IsHAAAAwJ2ylRUAAAAAmkCYAwAAAIAmEOYAAAAAoAmEOQAAAABoAmEOAAAAAJpAmAMAAACAJhDmAAAAAKAJhDkAAAAAaAJhDgAAAACaQJgDAAAAgCYQ5gAAAACgCYQ5AAAAAGiC9rqfFG4KAAAAAKzZCp3NijkAAAAAaAJhDgAAAACaQJgDAAAAgCZYMGOuSP3mV0PnAAAAAKAxK3e29kafskzpvgIAAADAGtnKCgAAAABN0L7R32BRFLlv/4HU2ms+bQAAAIAKmBifyM8uX0pZbuydmxs+zB159NHsP3C/bzQAAABAhWzr7c3bZ05v6Di3obeyPnz0qCgHAAAAUEF9+/fnkaOfTFFs3INJN+SKuaIo8sjRT6Zv//7Zn02OjWVycsK3GgAAAKCFtbXV0tbRkSSzbWejrpzbkGHuyKOPzoty4yMjGR+45TxZAAAAgAro6OlJe9eWJBs7zm24MLdw++r48HDGbt0U5QAAAAAqYvTmzZRlmY4tW5Ns3Di3ocLcwig3NjyU0Zv9ohwAAABAxYzc7E9SpmNLd5KNGec2TJhbGOVGh4YycvNGSlUOAAAAoJKGbvSnLJPOrRszzm2IMFcX5QYHM9z/sSgHAAAAUHFDH3+csizT1d2TZGPFucqHuYVRbmRwIEM3PhLlAAAAADaIwY8/SsoyXT3bkmycOFfpMFcX5QYGMvjxRxvy+FwAAACAzWzgo49SJtmygeJcZcPcwig3fOtWBj76UJQDAAAA2KBuXb+esiyzdVtvkurHuUqGufoodzO3PrwuygEAAABscLeuX0vKMlt7tyepdpyrXJhbGOWGbt7MzetXRTkAAACATaL/2tWUKdPduyNJdeNcY2GunP7XJA9/cn6UG7zZP/VBiHIAAAAAm8qNq1dTlknP9gVx7nQT41yDf7YyK+YOPPDA/CjX358bV6+IcgAAAACbVP/VD1KkSPf229taB27dyqWLFyvx+isT5trbb7/UoVs389GVy6IcAAAAwCb30ZXLKdqK2QMh5jakVjfvlRbT/xb+rNWMDg9ncnLSNw8AAABgkyvLMqPDw7NhrlWsprO1V/mmAwAAAEBVtbkFAAAAALD+KrlirixLK+YAAAAASFLdnZXtFb7jvnUAAAAAVNb8MFeV0x+SyHIAAAAAtKxVdLb2xR/V4srSijkAAAAAprRsJ1q+s1VzxlyS0po5AAAAAFLdnZXt7jgAAAAArL9qhjmnsgIAAAAww6ms63ivY8EcAAAAAFNsZV33Oy7NAQAAAFBdFQ1zpcMfAAAAAJhmK+v63mtdDgAAAICksp2oujPmbGUFAAAAIGbMNeF2C3MAAAAAJLayrvO9tmAOAAAAgCS2srrjAAAAALB6FZ4x58MDAAAAwIy5db7b9rICAAAAMK3cKDPmiqIa99tWVgAAAABa2QqdrS7MFVV5Y7ocAAAAAC1spc7WvvDXi7qS13qprpz+HwAAAAC0ZidaubPNC3NFkboHtOTO1jIpzZgDAAAAIGnJnZWr6WyVnTFnwRwAAAAALa3xGXOtH+ZsZQUAAABgRqt2opU6WyVnzKVMZY/BBQAAAOAua8lM1OCMuRSLrLAr3O+l/M4XOvIffr2r4cf9t++O5d/8+Ujlng8AAABYOz1hk1hFZ6vojLmy6Svm/u5jtfy7f9j4l/SFUxP5t/9zuK4stvrzAQAAAGunJ9wrLRoyGpkxV2SR0yJa8D2VTe5yR/ra8u0vb017rbHHnbsyma98Zyhj49V6PgAAAGDt9IR7pxUnnq2ms9XPmEtF9rI2qYTu6C7y37+6NTu6G7svNwbL/NYfD+bG4GSlng8AAABYOz1hM1q5s9WfylqRraxlE1Joe63It7+8NUf62hp63PhEma98ZzBnfzZRqecDAAAA1k5PWA8teirrIivmRkdG09nVmSRpq/uvi/0jSfKNX9+Szz/e3vDjvv7nw3n+5Hjlng8AAABYOz1hk1rQ17Z2b03v9u0ZGxud/ZUKz5hb3xL6j57uzO98obPhx/3JX43mT/56pHLPBwAAAKydnrA+Wn3G3K7de/K5z342tVptXtOqnzFXVGXG3Pr5/OPt+cavbW34cc+fHM/X/2Kocs8HAAAArJ2esNlNdbbDhw/n+PFPpSiK6Si3ZJjLIkPpWvBtFes3C+9IX1v+yz/tSXutsb83dSLJYCYm57/WVn8+AAAAQE+oWk9oxbRRa2vLpz/16Tx0+HDKcvq8hLKcNw1vfpgrFnknm7jZ7Ogu8j/+Rc8dnUjym380kBuDZaWeDwAAAFg7PYFt27bli1/6B7nvvvvqotySW1mLRbaytuYKunt/KkV7LfnOV3ru+ESSc1fKea+x1Z8PAAAA0BOq2xNa5zUdOHB/vvirX0pPz7bZKDezhXXhuQn1W1mr0mru8eucOpGk1vDjvv4XI3n+1ETd62v15wMAAADWTk/Y3I4ffypPP/1MarW2JaPc3DBXfPM//9H/LpMvJsmlS+/n+ee/O+8JL196PwO3bk3/dltS62jKGzt46FAOHj6cJLly4b18cPE9nzYAAAAA2ffAwfQ9eDBJ8t477+S98+eb8jr+1e/+7rwtqwu3sM5c79y1K0Xyfyp5+MPMKwUAAACAlrGKKFcueyprFfay3vsRcwAAAABURYt0onLuHLnpCLfY9YyKHv4AAAAAAK1l/hy5csnrGfNXzBWpP/2hBbvcYgERAAAAgM2pVRaWLb+Ftf7wh+qeygoAAAAALWS5uXJzt7TOcPgDAAAAANwNy8yVW/Hwh8rMmHP4AwAAAAAzNsLhD1NvpHC/AQAAAKBB8w57WGZL64y6wx+KChz+YMkcAAAAALe14uEPy6yem9a+8E3Un3ZauN8AAAAAsIJVRblyyRlz9b2rFfvX1OtU5gAAAABooX61lsMfpt6J4AUAAAAAjSrnzJXL9LbW2blyc65nVHPGnBFzAAAAAMxo8VNZ6yLdtLoVc0UlVswpcwAAAADMaJXDH1aeM7fMjLn6wx9adZabHbcAAAAAtJLlo9wKYW5qIVoFtrK29gsDAAAAYDNaJMItdj2jfiur4AUAAAAADSuXmyu34uEPqcgWUSPmAAAAAJhRqcMflgxzxSKHPxR1f6L597qwsg8AAACAJIvtAG1Ov1purtxslFvuVFanKgAAAABA41aKcsufylqk/lTWFux0Xd3dKdra5i39AwAAAGDzKYoiXd3drfFilpkrN/d6Rv1W1qy0lbU5xsfHZ/9/746due/Bh3LlwrviHAAAAMAmVRRF+h58KL07ds7+bG5DWm/lcnPlytQd/tC22Bua+69VXLp4IZcvvT97vWP37vQ9+FBLvUYAAAAA1s++Bx7Mjt27Z6+vXL6cy+9fbNrrub1ldekot8yKubT0aadnT59Okuw/cH+SzN74Kxffs3IOAAAAYBPpe+DB7Nyzd/b6yuXLefv0qaY2ouXmyq14+MOqZsw1uX+dPXU6KZP994tzAAAAAJvRolHu1Kmmt6Hl5sqt6lTWKmwNnV05tyDOfSDOAQAAAGxo+1o0yiVZdq7c3OsZlTn8YaFF41yRfHDxgjgHAAAAsAHte+DB7Ny9Z/a6paJcsqooN/fwh0VmzFXnMIW6OLdrd9ra2nL98iVxDgAAAGAD2b3/QLZ/YtfsdatFuaeOHVt2rtyKhz+sasZci1kY53p3fiK1WntuXLsqzgEAAABsADv27EnP9h2z160Y5Y49+eT8KLfUarnlTmWt0IK5WQvjXHdvb2q1Wgb7P442BwAAAFBd3Tt2ZEt3z+x1y0a5VWxhXeHwh5VmzE1OPbgF493CONfV3Z1arT1jgwPR5gAAAACqp6O7Ox1dXbPXGyHKlWUDM+ZqbW23L8okGUvSUYk4197VmVp7LeXYqG8yAAAAQIUUHR0parfTVatFueMNR7mpba5LHv7Q3dOTzs7OjI2Nzf7s4Ucfy+DgQAYGBqZ+UJZJOZbUOlryQ1sY54paLbXa1kUKJAAAAACtaDzJ5JzrVoxyx2dmymV1c+XKxU5lLZPBmYutW7bkqeNP5cRrJ2bjXGdXZ45/6m/lxE9fycDArenfLJOJ1o1z586cSVtbW/r270+mP8jJWi21os03GwAAAKCFTZSTmZyYmL1u/Si3+i2sZcrs3bcvSVImg8Uf/OEf7s1E7f8lOTbzBwaHhnLixGsZnbMFdGx0LCd++uMM3Lo156UULRvniqLII489NhvnAAAAAKiWjRjl9u3rS5mc7BjLM7X/+5d/Ofi9l3/4v1K2/f0kfUnS0dGRXbt35fq165mcnEiRpFarZe/e+/Lhh9cyNjpnZls5mbTVWvLD+/DatXR0dqZ3+3bfZAAAAIAKadWZcmkoyt2eK7cwyv3e7331Z8XMm/vmt75Vt3JuaGgor732et3KuZ+++nKlVs4dePCBdHR0+kYDAAAAVMDY2GguXbjYmlFuiblydXPk5lzv7auPcklSzH2DS8W5119/PaNzDoQYGx3Lqz/5UWXiHAAAAADciako90RDW1ZXE+WSBWEuWSbOvfHGgjg3mldfEecAAAAA2JjuJMrNvV4uyiWLhLlkiTg3PJw3FolzP/nxS+IcAAAAABvKnUe5qdVyK0W5ZIkwlywd5958481F49ytWzfnPq04BwAAAEAlzUS5hXPkltuyOvd677592de3fJRLlglzydJx7uSb9XHulR+/lFs3xTkAAAAAqut2lCvvaK7caqNcskKYS5aJcydP1se5l38ozgEAAABQSXca5WauG4lyySrCXLJ0nDt16tS8ODc6OppXfvQDcQ4AAACASmksyk1vYZ1zvXdfX0NRLlllmEsWj3PDw8M5eep0xsbnx7kfv/SiOAcAAABAJRw/dizHnnhiOrRl3ly5pebIzb2+kyiXNBDmkqXj3KlTZ+ri3MsvfV+cAwAAAKClzY9yjc+Vu9MolzQY5pKl4txITp1eEOdGRvPyS98T5wAAAABoSWuJcmVZZt8aolxyB2EuWSLOjYzk9CJx7kc/FOcAAAAAaC2NR7n5c+XWGuWSOwxzydJx7syZtxaNczf7++f+WXEOAAAAgKaYjXKz4S2rmyt3F6NcsoYwlywd5956662MjY/P/t7oyGhe+sEL4hwAAAAATXX82JM59sSTDc2Rmxvp7laUS9YY5pLl4tzbi8S558U5AAAAAJqi0Si38PpuRrnkLoS5ZOk49/bbZ+vi3A9f/K44BwAAAMC6urMod3sL6959fem7i1EuuUthLlk6zp09e25BnBvJD74vzgEAAABw7/T2bs+v/Mov5/CRI9nW05Px8fFcunAhQ8NDqzrc4V5HueQuhrlkmTh3bpE49z1xDgAAAIC77/Gfezz/5MtfTu+23lz94EqSInv37cv4+HheP3Ei169dXfVcub199ybKJXc5zCWLx7mR0ZGcPfdOXZx78YXv5mb/jbkvR5wDAAAA4I719m7P7//738/YyGj+67f/OOfefjtJ8sTxp/Ibv/Xb2dazLS99/8WMjI6suKX1Xka55B6EuWSpODeac4vGub9O/9w4VxRJCt8iAAAAgAp66qlP5Zd+6ZeTzDnNtCyXvc5sFFvpeupny10fOvJwHjx4MP/xD74xG+WOPvZE/uZn/07eOPGTfPW5f5nz587lrTOnl93Seq+jXJK034sP4GvPPXf1m9/61rNz41xXZ2eOHDmcd945PxvnurZsyS98/ul8/4W/Sv+N6Tg3/cEAAAAAUC0HDtyfp//eM2kkyi0d6VaOcItd927vzdUPPpiNcg8ffSyf/szP55UfvZgzJ9/I1asfZPuOncvOlVuPKJckbffqg/jac89dTW3i2SSvzfysq7Mzhw8fSkd7x9TKuKJI55Yt+YXPP5PtO3b49gIAAABUVE9PT774q19KrdY2P7qV5SquF/uXuuus4jrJ7GbMh48+lr/9uV/MT17+Qc6cfGPqPxXF1IbNJV7XekW55B6tmJux1Mq5w4cfyvnz72Vs4vbKuV/8wrN57cSrmZyz1RUAAACA1le0teWZp59NT8+2TPWxssEtqo1fz0a5BXPh+m/cyMGHDuWJ40/l+N/4TF556cWcOTUV5R45ejR79uzNO+fO3o5ycx6/nlEuuUcz5hZaaubc+Xffy/iEEAcAAABQZXt27UpvT0+aNVdu7py4zq6ufOZzP5/+/hv5sz/905x49ZUkySOPHs0//mf/PN3d3Xnx+RcyMjIybwvr3r771jXKJesU5pKl49y7714Q5wAAAAAqqnfbtuz+xM40c67cwutdu3bn5558Ip1dXbl69YMURZE9e/ZmZGQ4J179aa5fu9b0KJesY5hLlolz710U5wAAAAAqpqurM/v37EmSRbaw3tmW1vlbVBu9vr16rqOjIwcPHcr2nTtTlMnHNz7K+bNnMzIyOvv7zYxyyTqHuWTxODc6OpZ3L1zI+MSEbzQAANxFtVotTz7xuBsBwF1XlpO5+XF/JqZ7zr2YK7dUdLsb182OckkTwlyyRJwbG8vw8IhvNQAA3EW1trYcOnTQjQDgriqTXLn8swwPD+fuzJFb21y51V1P/53p6319fenruy9JXktt4tmvPffc1fW+j00Jc8nicQ4AAACA1jc6MpqxsdHcncMe1j5XbqUI14pRLmlimEvEOQAAAACao1nbV+dqaphLpuJcMVH7T2Wy1VcCAAAAgHutSIbK2sS/btZKuRn/H0tAAB2clV/IAAAAAElFTkSuQmCC",
    supplySelection = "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",
    terminal = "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W28VkeUz0ponHus25Vk3dUrTcskSNImISGVpGaVuymQXZWfl84gWPQ/a2uoASklJKpYuXRLVNbXtciyd+TT/8OPlsc+o9ulnpr4h4qy/rIzX52fsRwv3g+z16Mabb4tvff3LjaYdd8wR8d+1Aiit/bVoph33u6Wmv/xK/OemW+PkdVp8aXJN1TfERb/8Xau20btX7i9V3lu0uM3Lo2czX16vqK4uaJtVK1bmnd6jR88W7XsqlYozPtu4FY6+lX1j2LDNY89xu6/6QjyHOXPeimuvv7HTtULQVZxxetPWTx594qmY8crMLnMMrW0BZbNNN4lTTjouPn3KyXmXf+KpZ1t8rrffblSja7o0VRoDB/SP7UaPjF122iESidyte13xt3/Egvfey1GH84fIVqxcWdC+rli5Is99omenawEls56unV69c9973lu8qFPeA9qzBZT19Tq8kGWXLl2WM6jQq1evDeoXB5kuds3lmzZ06OaN7pUlyVT07983Rm67Tew+ZpdI5emH89Y77o6p019u1f4+/VzTFsy+cMZpjf6d/qCllLZukSbTTvWluXPw5DPPx1tvvxObb7amK8YB/fvF/vvuHffc/2DB68mnvKwsdsvRotgLLzYuy+cmTcm5nvHjd49X2yyA4hdHAADQkVLDhzcdmU5HumpZ1vnLdt2lSQChbvr0Vf+dNjUqPrYmSJ8oK4vU9jtG3fPPFbw/1RPvj95nnBWJsrKIiOhx8CECKEVIlKSibOedG5+vGdMjMpmoe/mlyKQbIpFc816+bMyYqM4bQNk26/VS99JL3aZM62e+Epma2kiUl60eVzpi21XdVjWkG81bOmKdAEpDelX50yn5PKJ9y6W59awOoJStrlyZdtizzvvLp9P2K43P7Fvabuv/zr+q4/GX6+1HC/ej+9b85n+lesvtd8bXzj83SkvXdOWy2647x7Chm8cbb7zZ/Ho6vD62fnu/v/TPcfjBB0ZlZe5fwV9/w00x89XXWrX+fF9urly5ss3LqUdF/gBKXU1dQdusa6ZPwZ49K7KsJ/d6U6lUfPVL57T4eBYtej/O++q3onrlys5XX7qArYYPi48esG+T8X+58pou1lpA/n394fe+HlVVa66Riory2GLzTWPwoEHNrnrZsmXx4MOP5viFfe7t7rLTDrHLTju0+FAeePCR+OOfr8zTIlBFM3WzsDpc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",
    control = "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9q/7HlRLq7mX8srLLlRycpLlz73ysgtMoViSHn7iaW3evNny+WlpKXr0/jt11OGH+AzFwbaHESOG6cF7/+EzFPc0fPgw3XvnX7XD9Cl9sg9jYmJ08AH76rknH9CE8ePCflwicbvsonP0xxuu8RuKg93Gm2642mco9tyP5/76l7r84nND2n9df6Ewetlm+qovpffrzM3O0sP3/1OHH3qAz/cRGxuju26/xWco7ikuzqnfXXO5Tjr+6JA/f/h9w40bt77//dXHwdjfFNLc+v4W6jHri5/lGQ5OOOYoH8P6ef/+8lqnsZ2/3nusa21llZ567iWvXuGLzjvT6+dOm5qr448xh5/SsjV64eU3fL7/2/5yk3acMT3knnyr2x+uu1ITxmcEvZ6kxETd8df/U2xMTOD9HKTRI0fqphuuDvFLb/Df1iPVBo487GBddtG523XudN8O3H8fnXzCMSGt6+Lzf60dZ0y3OLet9+O0KbmaNjU3qP3eF8c50LHpjdjYWP3pxus1JC3V8n388uTjte9es0Na5x9/d43S08f4/vwJtH+4cePGrcewwr3uv+n5FzbfHzYKoZSCGuOo/qtBGNZ//DFH6qHHnw54oViw9eevv/WutmypC/i8ktJSr/U9/uTzOv6Yo0y1zWedfqpefeNdVaztqil1OBz6w/VXmeodJemOu//j82KgIw49UAfsu5fX8paWVr306pv6ev73qq2r08gRI7T/PnN0wnFHKTkpyfI9T5s6RUccdpDXur6cN1/PvPCKWlpaddThB+vM00829UxnZk7UccccpdffejfgX4Leef8jzf2qa5rwEcOGaeKk8Tr26CM0fNhQ0/P22Wu2Jk2coLLyioDHe9GSpfpp0dKgzhdXW1tEPgeGDk3TH66/0vKxr76er/+9+6EqKquUEJ+gnXacrlNPOFZZWRMtP6diYmJ01eUXea2nqmq97n3wMa0uLdP0qVN09eUXasSI4e7HHQ6Hrr78Il1w2bVBt5kTj/uFVqy8N+Af9HqeP/kFxbrnP49497g64/SbS883Ldu8pdbrS2LPx7rXafUzi1at1sOPPdX1hSwpURnj0nXowQdoSm626XlpaWk65ugj9NyLr5mWJycl6eLzf+213sLiEj3wyJNav2GDdtl5J111+YVKSkx0Px4fH6fLLjxPN//1HyH9wZPfNwCC/sAIUd8E4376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y6Wb/nK73nzpKVOYOfP0k/XE08+rZuOmII93BM6zEFhNDrHTjOkaMXK4Nm3aEtK6Og1DJavLtINHsM7LzdHGTQu9j8sU7zGUV5WUmvePrzaz1Seff6na2joN3RoOTznxuN61BcvHQ2hrAZbf88DDOuLwgzRxwvht7z83R0cecYje//BT08uqN21SXV29aUzoxMRETZgw3nLmvKD2o43OSQARziZ+fgUGI/hRKXo5laj7c4pbxG6R3O+BjvVrb27rAZs0cYLpF6mCXGdfvJd4p1M33XCtOfh0durvd96tF19+XcUlq02PHXPU4dpt1kyf67Oq/dx7zh6akpMdcFvinE7T/fI1FV5DVI0eOVJTc3Ms38eeu+3i9bOXLVsZcB967seVKwv0occFkUlJSbrovLN6fbz7+1a8arVXqI+NjdXZvzot5OPikCzLRPaes6fl6/fec3ev5/68bHlI+9Dlcumd97eNmNJdVtGbfb49xyrQudPmatMDDz/h9ZzfXHqBYmNivNa3dPkKr+fus5f1ftxn9h5ez126fKVtz0lu9v0divDl0+g+tv7HsvDZYxx0b7FpNyAqvx716frNx3r+dz+qsnKdMjLSu75pxcT0cju37xz61emnKCc7y7Ts9bfe1YoVXT2Mf7/jXj35yL97fKF16KbfX6dTz7zAcsa27xYs1PoNGzR2zJht3yJjYnTnbX/SGedcannxXkxMjC467yytXVuldz/cNpxde3uH5s77VscefYTp+b/+1Wm6+a//MC079hdHunsTu5WVV6ho1WqLr0WBj9kjTzyjo444xPRn7V/98mQ98eQLqg4wi2A0tu329g69896HOu/sX5mWX3jur/XVvO+0aMlSy9fNmrmjTj7hGK/9/dkXX+m0k483LTv5xGP0yONPq6lp20VlI0d2TXjh6dPPvwpi/5gff/WNd9yTpvhuL44wfiYEd+68897Huuryi91tW5LycrJ11OGH6D2PXuPPPp+nffaabW6TvzxZr73xjumiutzsyZoze3evL7BffPF1CO+Z3zfYPk0nHcNOsHU2Ce/PtQzGXaNMWC9zh2sjSvYD517k199jeafRqdf/t20YqqB+h1msd79999LUKTkBN2n9ho36afES07Lhw4d6/fyGxkbdc//D7p/1zfwF+vzLr3Vwj1KLnXacruOPPVJvvu19IUZHZ4eef/F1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",
    controlSelected = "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",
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

local function loadArmorTexture(id, x, y, width, height, enabled)
    if not overlay.createTexture then return nil end
    local ok, o = pcall(overlay.createTexture, {
        gui=true, x=x, y=y, sizeX=width, sizeY=height, color=0xffffff, opacity=1, enabled=enabled
    })
    if not ok or not o then return nil end
    local loaded, result = pcall(function()
        assert(o.setSizeX and o.setSizeY and o.setEnabled and o.setX and o.setY)
        return o.load(decodeArmor(armorSkins[id]))
    end)
    if loaded and result ~= false then return o end
    pcall(function() overlay.removeObject(o.getId()) end)
end

local function makeArmor(id)
    local o = loadArmorTexture(id, 0, 0, 1, 1, false)
    if not o then return false end
    mechFrames[id] = {object=o, texture=true}
    return true
end

local ivory, amber, cyan = 0xeee5d2, 0xffbd29, 0x36d9ec
for _, id in ipairs({"map", "compass", "vitals", "devices", "gauges", "control", "controlSelected"}) do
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

local function overlayGuiSize(defaultW, defaultH)
    if overlay.getGuiSize then
        local ok, w, h, scale = pcall(overlay.getGuiSize)
        if ok and type(w) == "number" and type(h) == "number" and w > 30 and h > 45 then
            if w >= 960 and type(scale) == "number" and scale > 1 then
                w, h = w / scale, h / scale
            end
            return w, h
        end
    end
    return defaultW, defaultH
end

local function mechView(p, speed, warning, menuOpen)
    local viewW, viewH = overlayGuiSize(mechWidth, mechHeight)
    if viewW >= 240 and viewH >= 160 then mechWidth, mechHeight = viewW, viewH end
    local w, h = mechWidth, mechHeight
    local scale = math.min(w/1672, h/941)
    local sideInset = 3
    local left, right = sideInset, w-sideInset-230*scale
    local top = h*253/941
    local headingLeft = w/2 - 453*scale
    local headingTop = 0
    local angle = p and math.floor(heading(p.yaw)+0.5)%360
    local function textWidth(value)
        local width = 0
        for i=1,#value do
            local byte=value:byte(i)
            if byte < 128 or byte >= 192 then width=width+6 end
        end
        return width
    end
    local function fitSize(value,size,room)
        return math.min(size,room/(4*math.max(1,textWidth(value))))
    end
    local function label(id, x, y, value, color, size, room)
        mechText(id,x,y,value,color,fitSize(value,size,room or 220)*scale/0.25)
    end
    local function card(id,x,y,aw,ah)
        local o=mechFrames[id]
        if o then positionFrame(id,x,y,aw*scale,ah*scale) end
    end
    local mapSize = math.max(16, tonumber((settings.get("nexcore.vision.map_size", 64))) or 64)
    local mapX = tonumber((settings.get("nexcore.vision.map_x", 3))) or 3
    local mapY = tonumber((settings.get("nexcore.vision.map_y", 3))) or 3
    positionFrame("map", mapX-7*mapSize/246, mapY-11*mapSize/200, 261*mapSize/246, 223*mapSize/200)
    card("compass",headingLeft,headingTop,906,128)
    card("gauges",right,top+7*scale,230,426)
    if not menuOpen then
        card("vitals",left,top,222,407)
        card("devices",left,top+396*scale,222,214)
    end
    if not p then return scale, left, top end

    local function center(id,x,y,value,color,size,room)
        local fitted=fitSize(value,size,room)
        local width=textWidth(value)*fitted*scale/0.25
        label(id,x-width/2,y,value,color,fitted,room)
    end
    center("CompassL",headingLeft+239*scale,headingTop+55*scale,direction((angle-45)%360-180),ivory,.52,65)
    center("CompassC",headingLeft+453*scale,headingTop+55*scale,direction(p.yaw),ivory,.52,65)
    center("CompassR",headingLeft+667*scale,headingTop+55*scale,direction((angle+45)%360-180),ivory,.52,65)
    center("Bearing",headingLeft+453*scale,headingTop+101*scale,
        string.format("%s %03d\194\176",direction(p.yaw),angle),amber,.54,83)

    if not menuOpen then
    label("HP",left+81*scale,top+81*scale,string.format("%.0f/%.0f",p.health,p.maxHealth),ivory,.82,107)
    label("Oxygen",left+55*scale,top+160*scale,
        string.format("%.0f%%",p.airSupply/math.max(1,p.maxAirSupply)*100),ivory,.72,106)
    meter("hp",left+28*scale,top+109*scale,p.health/math.max(1,p.maxHealth),scale)
    meter("air",left+28*scale,top+195*scale,p.airSupply/math.max(1,p.maxAirSupply),scale)
    label("NV",left+85*scale,top+259*scale,nightVision() and "ON" or (nv and "READY" or "ABSENT"),amber,.58,91)
    label("Uptime",left+30*scale,top+350*scale,uptime(),ivory,.66,153)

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
        local y=top+(451+(i-1)*31)*scale
        local name=row and (names[row.label] or row.label):sub(1,12) or ""
        local status=row and row.state or ""
        if i==5 and count>5 then name,status="+"..(count-4),"DIAG" end
        label("Device"..i,left+25*scale,y,name,ivory,.44,88)
        label("DeviceState"..i,left+155*scale,y,status,status=="FOUND" and amber or cyan,.43,60)
    end

    end

    center("AltValue",right+62*scale,top+58*scale,string.format("%.0f",p.y),ivory,.71,75)
    center("VelValue",right+174*scale,top+58*scale,string.format("%.1f b/s",speed),ivory,.62,78)
    local altTop=math.floor(p.y/20)*20+60
    local speedTop=math.max(5,math.ceil(speed/5)*5)
    local gaugeStart, gaugeTravel = 108, 200
    for i=1,7 do
        local f=(i-1)/5
        local y=top+(gaugeStart+gaugeTravel*f)*scale
        label("AltTick"..i,right+51*scale,y,i<=6 and string.format("%.0f",altTop-100*f) or "",ivory,.43,46)
        label("VelTick"..i,right+161*scale,y,i<=6 and string.format("%.1f",speedTop*(1-f)) or "",ivory,.43,49)
    end
    label("AltNeedle",right+14*scale,top+(gaugeStart+gaugeTravel*(altTop-p.y)/100)*scale,"\226\151\182",amber,.53)
    label("VelNeedle",right+124*scale,top+(gaugeStart+gaugeTravel*(1-speed/speedTop))*scale,"\226\151\182",amber,.53)
    label("Pitch",right+94*scale,top+354*scale,string.format("%+03.0f\194\176",p.pitch),amber,.51,65)
    center("XYZ",right+104*scale,top+396*scale,
        string.format("X %.0f  Y %.0f  Z %.0f",p.x,p.y,p.z),ivory,.42,174)
    label("Warning",left,top-28*scale,warning,C.red,.47)
    label("Notice",left,top-12*scale,os.clock()<state.noticeUntil and state.notice or "",amber,.47)
    return scale, left, top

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

local drawSupply
local function openSupply()
    supply = {mode = "loading", query = "", items = {}, matches = {}, selected = 1}
    local session = supply
    if drawSupply then
        clear()
        drawSupply()
        if overlay.update then pcall(overlay.update) end
    end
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

local function drawSupplyFallback()
    local w, h = overlayGuiSize(480, 270)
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
    if not inputOpen then lines[10] = "OPEN KEYBOARD TO USE" end
    for i = 1, 10 do supplyObjects[i].setContent(lines[i] or "") end
end

drawSupply = function()
    local w, h = overlayGuiSize(480, 270)
    local scale = math.min(0.29, w*0.44/627, h*0.62/475)
    local x, y = w-8-627*scale, (h-475*scale)*0.5
    if not supplyObjects then
        local frame = loadArmorTexture("supplyFrame",x,y,627*scale,475*scale,true)
        if not frame then
            drawSupplyFallback()
            return
        end
        supplyObjects = {art=frame}
        supplyObjects.selection = loadArmorTexture("supplySelection",x,y,557*scale,46*scale,false)
        local function createSupplyText(id)
            supplyObjects[id] = overlay.createText({
                gui=true, x=x, y=y, content="", color=ivory, shadow=true
            })
        end
        for _, id in ipairs({"query","footer","message"}) do createSupplyText(id) end
        for i=1,5 do
            createSupplyText("item"..i)
            createSupplyText("qty"..i)
        end
    end
    if not supplyObjects.art then drawSupplyFallback(); return end

    local function place(object, px, py)
        object.setX(x+px*scale)
        object.setY(y+py*scale)
    end
    local function label(id,px,py,value,color,size,room,rightAligned)
        local object=supplyObjects[id]
        local font=math.min(size*scale/0.25,room*scale/math.max(6,#value*6))
        local offset=rightAligned and #value*6*font or 0
        place(object,px-offset/scale,py)
        if object.setFontSize then object.setFontSize(font) end
        object.setColor(color)
        object.setContent(value)
    end
    local browsing=supply.mode=="browse" or supply.mode=="search"
    local searching=supply.mode=="search"
    local start=math.max(1,supply.selected-4)
    local selection=supplyObjects.selection
    if selection then
        local visible=browsing and supply.matches[supply.selected]~=nil
        if visible then place(selection,35,156+(supply.selected-start)*50) end
        selection.setEnabled(visible)
    end

    local query, message = "", ""
    local rows, footer = {}, ""
    if browsing then
        query=supply.query..(searching and "_" or "")
        for i=start,math.min(start+4,#supply.matches) do
            local item=supply.matches[i]
            rows[i-start+1]={text=item.label, qty=tostring(item.count), selected=i==supply.selected}
        end
        if #supply.matches==0 then message="No matching stock" end
        if not supply.owner then message="Wearer not identified"
        elseif not supply.manager then message="Inventory Manager offline or absent" end
        footer=searching and "TYPE TO SEARCH  |  ENTER: RESULTS" or "/ SEARCH   SCROLL   ENTER: SELECT"
    elseif supply.mode=="loading" or supply.mode=="sending" then
        message=supply.mode=="loading" and "Loading stock..." or "Requesting delivery..."
        footer="ESC: CLOSE"
    elseif supply.mode=="quantity" or supply.mode=="confirm" then
        rows[1]={text=supply.item.label,qty=tostring(supply.quantity)}
        rows[2]={text="Send to "..supply.owner}
        rows[3]={text=supply.mode=="quantity" and "Scroll to change quantity" or "Confirm delivery?"}
        footer=supply.mode=="quantity" and "ESC: BACK   ENTER: REVIEW" or "ESC: BACK   ENTER: SEND"
    else
        message=supply.resultHeading or "Supply Terminal"
        local result=supply.result or "No reply"
        for i=1,4 do rows[i]={text=result:sub((i-1)*34+1,i*34)} end
        footer="ESC: CLOSE   ENTER: RELOAD"
    end
    if not inputOpen then footer="OPEN KEYBOARD TO USE" end
    label("query",147,80,query,cyan,.72,374)
    label("message",277,125,message,amber,.46,252)
    for i=1,5 do
        local row=rows[i]
        local color=row and row.selected and not selection and amber or ivory
        label("item"..i,50,172+(i-1)*50,row and row.text or "",color,.75,446)
        label("qty"..i,575,172+(i-1)*50,row and row.qty or "",color,.75,101,true)
    end
    label("footer",98,432,footer,ivory,.53,428)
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

local menuTabs = {{"STATUS", {1,2,4,5}}, {"NAV", {3,6,7,8}}, {"TOOLS", {9}}}
local menuTab = 3
for i=10,#menu do menuTabs[3][2][#menuTabs[3][2]+1] = i end
for _, name in ipairs({"Tab1","Tab2","Tab3","MenuFooter","MenuIndex","MenuMode"}) do
    create("mech"..name,0,0,"",C.white)
end
for i=1,5 do create("mechMenuRow"..i,0,0,"",C.white) end

local function currentMenuItems()
    local entries = menuTabs[menuTab][2]
    local items = {}
    for i, id in ipairs(entries) do items[i] = id end
    if menuTab == 3 then
        for id=6,8 do items[#items+1] = id end
    end
    return items
end

local function moveMenu(step, wrapTabs)
    local items = currentMenuItems()
    local i = 1
    for j, id in ipairs(items) do if id == state.selected then i = j; break end end
    if wrapTabs and i==#items and step==1 then
        menuTab = menuTab%#menuTabs+1
        state.selected = currentMenuItems()[1]
    else
        state.selected = items[(i+step-1)%#items+1]
    end
end

local function openControlMenu()
    state.visible, state.standby, state.menu = true, false, true
    menuTab, state.selected = 3, 9
end

local function drawMenu(p, speed)
    local scale,x,y = mechView(p,speed,"",true)
    positionFrame("control",x,y,355*scale,433*scale)
    local function label(id,px,py,value,color,size,room)
        local font = math.min(size*scale/0.25,room*scale/math.max(6,#value*6))
        mechText(id,x+px*scale,y+py*scale,value,color,font)
    end
    local tabCenters = {69.5,177.5,285.5}
    local tabFont = 0.63
    local tabGlyphAdvance = 5.2
    for i, tab in ipairs(menuTabs) do
        local width = #tab[1]*tabGlyphAdvance*tabFont/0.25
        label("Tab"..i,tabCenters[i]-width/2,70,tab[1],i==menuTab and cyan or ivory,tabFont,96)
    end
    local items = currentMenuItems()
    local selected = 1
    for i,id in ipairs(items) do if id==state.selected then selected=i; break end end
    local rows = {}
    if menuTab==3 then
        local programs = #items-3
        local first = math.max(1,math.min(math.max(1,programs-1),selected-1))
        rows[1]=items[first]
        if first+1<=programs then rows[2]=items[first+1] end
        for i=1,3 do rows[i+2]=items[programs+i] end
    else
        local positions = {1,2,3,4,5}
        for i, id in ipairs(items) do rows[positions[i]] = id end
    end
    local yRows = {149,194,270,315,360}
    local selectionTop = {137,182,258,303,348}
    for i=1,5 do
        if rows[i]==state.selected then
            positionFrame("controlSelected",x+21*scale,y+selectionTop[i]*scale,313*scale,40*scale)
            break
        end
    end
    for i=1,5 do
        local id=rows[i]
        local active=id==state.selected
        local text=id and ((active and "> " or "  ")..menu[id]) or ""
        label("MenuRow"..i,33,yRows[i],text,active and amber or ivory,.64,active and 224 or 285)
    end
    local selection=toolEntries[state.selected]
    local mode=state.selected==9 and "PANEL" or selection and selection.mode:upper() or ""
    local modeRow
    for i=1,5 do if rows[i]==state.selected then modeRow=i; break end end
    label("MenuMode",274,yRows[modeRow or 1]+1,mode,amber,.45,52)
    label("MenuFooter",65,406,inputOpen and "SCROLL / ARROWS" or "TAP / HOLD",ivory,.46,167)
    label("MenuIndex",252,406,string.format("%02d / %02d",selected,#items),ivory,.46,79)
end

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
        openSupply()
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
        if not supply then openControlMenu() end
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
            menuTab = (menuTab-1+(value==keys.left and -1 or 1))%#menuTabs+1
            state.selected = currentMenuItems()[1]
        elseif event == "player_mouse_scroll" and type(value) == "number" and value ~= 0 then
            local step = value < 0 and 1 or -1
            moveMenu(step)
        elseif event == "key" and value == keys.down then
            moveMenu(1)
        elseif event == "key" and value == keys.up then
            moveMenu(-1)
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

local menuWasOpen = false
local function render()
    safeRefreshDevices()
    if menuWasOpen ~= state.menu then
        clear()
        menuWasOpen = state.menu
    end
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

    if state.menu then
        clearMarkers()
        clearScan()
        hideProjection()
        local wearer = readWearer()
        local speed = wearer and sampleMovement(wearer,os.clock()) or 0
        drawMenu(wearer,speed)

        if os.clock() < state.noticeUntil then
            set("notice", state.notice)
        else
            set("notice", "")
        end

        return
    end

    if state.page ~= 1 then
        if mechActive then clear() end
        showChrome(true, pageAccent[state.page])
        for i = 1, 4 do tintLine(i, C.white) end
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
                moveMenu(1,true)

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
            openControlMenu()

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
    local screenW, screenH = overlayGuiSize(480, 270)
    local cellW, cellH = 6, 9
    local sidePad, terminalTop, terminalBottom = 11, 31, 33
    columns = math.max(1, math.min(columns, math.floor((screenW - 2*sidePad - 8) / cellW)))
    rows = math.max(1, math.min(rows, math.floor((screenH - terminalTop - terminalBottom - 8) / cellH)))
    local buffer = window and window.create(native, 1, 1, columns, rows, false)
    if not buffer or not buffer.getLine then
        printError("This CraftOS version does not support terminal panels.")
        return
    end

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
        local frame = loadArmorTexture("terminal", x-sidePad, y-terminalTop,
            width+2*sidePad, height+terminalTop+terminalBottom, true)
        if frame then
            remember(frame)
        else
            if overlay.createRectangle then
                remember(overlay.createRectangle({
                    gui = true, x = x + width / 2, y = y + height / 2,
                    sizeX = width + 12, sizeY = height + 32, color = 0x081520, opacity = 0.94
                }))
            end
            label(x, y - 12, tool.label:sub(1, columns), C.cyan)
        end
        local hint = label(x, y + height + (frame and 1 or 3), frame and "" or "Esc: hide panel", C.gray)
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
            if overlay.update then pcall(overlay.update) end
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
print("Vision OS - Centered Compass Test")
local ok, err = pcall(runVision)
clearHud()
if not ok and tostring(err) ~= "Terminated" then
    printError("Vision OS startup or control: " .. tostring(err))
    local shown = pcall(showRuntimeError, err)
    if shown then pcall(function() while true do os.pullEvent() end end) end
    pcall(clear)
end
print("NEXCORE OFFLINE")

