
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
    "Clear projection"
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

local function clear()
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
        eligible[name:lower()] = true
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
        return
    end
    local detector = peripheral.find("player_detector") or peripheral.find("playerDetector")
    if not detector or not detector.getPlayersInRange then
        clearMarkers()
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
        return
    end

    local ownerName = type(owner.name) == "string" and owner.name:lower()
    local visible = {}
    for _, name in ipairs(nearby) do
        local id = type(name) == "string" and name:lower()
        if id and id ~= ownerName and roster[id] then
            local found, pos = pcall(getPlayer, name)
            if found and type(pos) == "table" and type(pos.x) == "number"
                and type(pos.y) == "number" and type(pos.z) == "number"
                and (not owner.uuid or pos.uuid ~= owner.uuid)
                and (not owner.dimension or not pos.dimension or owner.dimension == pos.dimension) then
                local distance = (pos.x-owner.x)^2 + (pos.y-owner.y)^2 + (pos.z-owner.z)^2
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
    set("status", "WELCOME, " .. sg.getOwner().name)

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

local function standard(p, speed)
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

local function diagnostics(p)
    set("line1", "SYSTEM DIAGNOSTICS")
    set("line2", "OVERLAY: ONLINE")
    set("line3", "TELEMETRY: ONLINE")
    set("line4", "HOTKEY: ONLINE")

    set("line5",
        "NIGHT VISION: " ..
        (nightVision() and "ON" or "OFF")
    )

    local modem = peripheral.find("modem")

    set("line6",
        "MODEM: " .. (modem and "READY" or "NONE")
    )

    set("line7", "OWNER: " .. p.name)
    set("line8", "UPTIME: " .. uptime())

    set("line9",
        "UNDERWATER: " ..
        (p.isUnderWater and "YES" or "NO")
    )

    set("line10",
        "IN LAVA: " ..
        (p.isInLava and "YES" or "NO")
    )

    set("line11", "VERSION: 1.0")
    set("line12", "NUM - : CHANGE PAGE")
end

--========================================
-- INTERACTIVE MENU
--========================================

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
    set("subtitle", "TOOLS / PROJECTION")

    for i = 1, 12 do
        set("line" .. i, "")
    end

    for i, option in ipairs(menu) do
        local prefix =
            i == state.selected and "> " or "  "

        set("line" .. i, prefix .. option)
    end

    if inputOpen then
        set("line10", "SCROLL OR ARROWS: MOVE")
        set("line11", "CLICK OR ENTER: SELECT")
    else
        set("line10", "TAP: NEXT  |  HOLD: OPEN")
        set("line11", "LONG HOLD: BACK")
    end
    set("status", "MENU ACTIVE")
    set("warning", "")
end

local function cyclePage()
    state.page = state.page % #pages + 1
    notify("MODE: " .. pages[state.page])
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
    end
end

local function interfaceInput()
    while true do
        local event, value = os.pullEvent()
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
            closeInput()
        elseif inputOpen and state.menu then
            if event == "player_mouse_scroll" and type(value) == "number" and value ~= 0 then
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

local cinematic = {}
local viewportW, viewportH
local cinematicActive = false
local function stageSize()
    if overlay.getGuiSize then
        local ok, w, h = pcall(overlay.getGuiSize)
        if ok and type(w) == "number" and type(h) == "number" and w > 0 and h > 0 then
            return w, h
        end
    end
    return 480, 270
end

local function removeCinematic()
    for _, object in pairs(cinematic) do
        if object.getId and overlay.removeObject then
            overlay.removeObject(object.getId())
        else
            object.setEnabled(false)
        end
    end
    cinematic = {}
end

local function cinematicVisible(visible)
    for _, object in pairs(cinematic) do object.setEnabled(visible) end
end

local function cinematicMode(p, speed, warning)
    local w, h = stageSize()
    if w ~= viewportW or h ~= viewportH then
        removeCinematic()
        viewportW, viewportH = w, h
    end
    local mid = math.floor(w / 2)
    local right = w - 102
    local y = math.floor(h * 0.48)
    local function label(id, x, row, value, color, center)
        if not cinematic[id] then
            cinematic[id] = overlay.createText({
                gui = true, x = x, y = row, center = center or false,
                color = color, content = value, shadow = true
            })
        end
        cinematic[id].setContent(value)
        cinematic[id].setColor(color)
    end
    local function rect(id, x, row, width, height, color, opacity)
        if not overlay.createRectangle then return end
        if not cinematic[id] then
            cinematic[id] = overlay.createRectangle({
                gui = true, x = x, y = row, sizeX = width, sizeY = height,
                color = color, opacity = opacity
            })
        else
            cinematic[id].setColor(color)
            if cinematic[id].setSizeX then cinematic[id].setSizeX(width) end
        end
    end

    local hdg = heading(p.yaw)
    local step = math.floor(hdg / 15 + 0.5) * 15
    local compass = {}
    for i = -2, 2 do
        local angle = (step + i * 15) % 360
        compass[#compass + 1] = angle % 90 == 0 and direction(angle - 180) or string.format("%03d", angle)
    end
    label("compass", mid, 12, table.concat(compass, "   "), C.gray, true)
    rect("compassRule", mid - 63, 23, 126, 1, C.cyan, 0.6)
    rect("compassNeedle", mid, 21, 1, 6, C.cyan, 1)
    label("heading", mid, 29, string.format("%03d  %s", math.floor(hdg + 0.5) % 360, direction(p.yaw)), C.cyan, true)

    local health = math.max(0, math.min(1, p.health / math.max(1, p.maxHealth)))
    local oxygen = math.max(0, math.min(1, p.airSupply / math.max(1, p.maxAirSupply)))
    label("health", 15, y, string.format("HP   %.0f / %.0f", p.health, p.maxHealth), C.white)
    rect("healthTrack", 15, y + 11, 70, 2, C.gray, 0.35)
    rect("healthFill", 15, y + 11, math.max(0.01, health * 70), 2, health <= 0.25 and C.red or C.green, 0.95)
    label("oxygen", 15, y + 21, string.format("O2   %.0f%%", oxygen * 100), C.white)
    rect("oxygenTrack", 15, y + 32, 70, 2, C.gray, 0.35)
    rect("oxygenFill", 15, y + 32, math.max(0.01, oxygen * 70), 2, oxygen < 0.25 and C.amber or C.cyan, 0.95)

    rect("navRail", right - 5, y - 2, 1, 45, C.amber, 0.75)
    label("speed", right, y, string.format("%.1f b/s", speed), C.amber)
    label("alt", right, y + 12, string.format("Y   %.2f", p.y), C.white)
    label("coords", right, y + 24, string.format("X   %.0f", p.x), C.gray)
    label("depth", right, y + 35, string.format("Z   %.0f", p.z), C.gray)

    local centerY = math.floor(h / 2)
    rect("frameLeft", mid - 24, centerY - 12, 1, 8, C.cyan, 0.65)
    rect("frameRight", mid + 24, centerY - 12, 1, 8, C.cyan, 0.65)
    rect("frameLeftTop", mid - 24, centerY - 12, 7, 1, C.cyan, 0.65)
    rect("frameRightTop", mid + 18, centerY - 12, 7, 1, C.cyan, 0.65)

    label("warning", mid, centerY - 34, warning, C.red, true)
    local message = os.clock() < state.noticeUntil and state.notice or ""
    label("notice", mid, centerY + 27, message, C.amber, true)
    cinematicVisible(true)
end

local function render()
    if state.standby or not state.visible then
        lastPosition = nil
        cinematicVisible(false)
        cinematicActive = false
        hideProjection()
        clear()
        clearMarkers()
        return
    end

    if state.menu or state.page ~= 1 then
        showChrome(true, pageAccent[state.page])
        for i = 1, 4 do tintLine(i, C.white) end
    end

    if state.menu then
        clearMarkers()
        cinematicVisible(false)
        cinematicActive = false
        hideProjection()
        drawMenu()

        if os.clock() < state.noticeUntil then
            set("notice", state.notice)
        else
            set("notice", "")
        end

        return
    end

    local p = sg.getOwner()
    local markerOK = pcall(updateMarkers, p)
    if not markerOK then pcall(clearMarkers) end

    local speed, verticalSpeed = sampleMovement(p, os.clock())
    local projected = pcall(renderProjection, p, speed)
    if not projected then pcall(clearProjection); notify("PROJECTION UNAVAILABLE") end

    if state.page == 1 then
        if not cinematicActive then clear() end
        cinematicActive = true
    else
        cinematicVisible(false)
        cinematicActive = false
        set("title", "N E X C O R E")
        set("subtitle", "VISION  /  " .. pages[state.page])
    end

    if state.page == 2 then
        navigation(p, speed, verticalSpeed)

    elseif state.page == 3 then
        diagnostics(p)
    end

    local warning = ""

    if p.health <= p.maxHealth * 0.25 then
        warning = "WARNING: CRITICAL HEALTH"

    elseif p.isInLava then
        warning = "WARNING: LAVA DETECTED"

    elseif p.airSupply < p.maxAirSupply * 0.25 then
        warning = "WARNING: LOW OXYGEN"
    end

    if state.page == 1 then
        cinematicMode(p, speed, warning)
        return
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

local function hudLoop()
    while true do
        render()
        sleep(0.1)
    end
end

--========================================
-- HOTKEY CONTROLLER
--========================================

local function controls()
    while true do
        local _, key, ms =
            os.pullEvent("glasses_key_pressed")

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
end

--========================================
-- SYSTEM START
--========================================

term.clear()
term.setCursorPos(1, 1)

print("NEXCORE VISION OS")
print("Cinematic Interface - Test Build")
print("Initializing...")

local ok, err = pcall(function()
    boot()
    parallel.waitForAny(hudLoop, controls, interfaceInput)
end)

clear()
pcall(clearMarkers)
pcall(clearProjection)
pcall(removeCinematic)
closeInput()

if not ok then
    print(tostring(err))
end

print("NEXCORE OFFLINE")

