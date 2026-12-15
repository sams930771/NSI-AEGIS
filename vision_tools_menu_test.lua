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
