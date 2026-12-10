-- Nocturnal Systems Inc.
-- AEGIS Registration Terminal
-- Version 1.7.1

local VERSION = "1.7.1"
local BADGE = "NSI-DEV-001"
local USER = "Sammyzz21"
local PIN_FILE = "/aegis_pin.dev"

assert(os.getComputerID() == settings.get("nsi.aegis.registry_id", 5), "This is not the configured AEGIS registry")

local crypto = dofile("/aegis_crypto.lua")
local citizens = dofile("/aegis_citizens.lua")

crypto.getStatus()
rednet.open("back")

local pin

if not fs.exists(PIN_FILE) then
    repeat
        write("Create six-digit PIN: ")
        pin = read("*")
    until pin:match("^%d%d%d%d%d%d$")

    local f = assert(fs.open(PIN_FILE,"w"))
    f.write(pin)
    f.close()
else
    local f = assert(fs.open(PIN_FILE,"r"))
    pin = f.readAll()
    f.close()
end

assert(
    pin:match("^%d%d%d%d%d%d$"),
    "Invalid PIN"
)

local state = "locked"
local entered = ""
local message = ""
local attempts = 0
local lockoutUntil = 0
local manualLock = false

local badgePresent = false
local officialPresent = false
local presenceChecked = -100

local serverValid = false
local networkStatus = "CONNECTING"
local lastReply = -100
local permissions = {}

local sequence = 0
local generation = 0
local requests = {}
local outgoing = {}
local locking = false

local function redraw()
    os.queueEvent("aegis_redraw")
end

local function send(action,data)
    sequence = sequence+1

    local id = tostring(os.epoch("utc"))
        ..":"..sequence

    data = data or {}
    data.action = action
    data.badge = BADGE
    data.requestId = id

    requests[id] = {
        action = action,
        generation = generation,
        sent = os.clock()
    }

    outgoing[#outgoing+1] = data

    os.queueEvent("aegis_send")

    return id
end

local function valid()
    return badgePresent
        and officialPresent
        and serverValid
        and os.clock()-lastReply <= 5
        and os.clock()-presenceChecked <= 2
        and not locking
end

local function lock()
    if locking then return end

    locking = true
    generation = generation+1

    state = "locked"
    entered = ""
    message = ""

    redraw()

    citizens.cancel(send)

    pcall(
        peripheral.call,
        "left","cancelWrite"
    )

    pcall(
        peripheral.call,
        "left","cancelSign"
    )

    locking = false
    redraw()
end

local function center(y,s,color)
    local w,h = term.getSize()

    if y < 1 or y > h then return end

    s = tostring(s):sub(1,w)

    term.setCursorPos(1,y)
    term.setBackgroundColor(colors.black)
    term.clearLine()
    term.setTextColor(color or colors.white)

    term.setCursorPos(
        math.max(
            1,
            math.floor((w-#s)/2)+1
        ),
        y
    )

    term.write(s)
end

local function draw()
    if state == "registration" then
        citizens.draw()
        return
    end

    local w,h = term.getSize()

    term.setBackgroundColor(colors.black)
    term.clear()
    term.setCursorBlink(false)

    center(
        1,
        "NOCTURNAL SYSTEMS INC.",
        colors.magenta
    )

    center(
        2,
        "AEGIS | PUBLIC REGISTRATION"
    )

    if state == "locked" then

        center(
            5,
            "[ TERMINAL LOCKED ]",
            colors.red
        )

        center(
            7,
            "HIGH COMMAND ACCESS ONLY"
        )

        if manualLock then
            center(
                9,
                "Remove and return badge"
            )

        elseif networkStatus == "REJECTED" then
            center(
                9,
                "Server rejected credential",
                colors.red
            )

        elseif not serverValid then
            center(
                9,
                "Awaiting central server"
            )

        else
            center(
                9,
                "Awaiting authorized operator"
            )
        end

    elseif state == "login" then

        center(
            4,
            "AUTHORIZED BADGE DETECTED",
            colors.lime
        )

        center(6,USER)
        center(9,"ENTER SECURITY PIN")

        center(
            11,
            string.rep("*",#entered)
        )

        center(
            13,
            "[ AUTHENTICATE ]",
            colors.cyan
        )

    elseif state == "menu" then

        center(
            4,
            "AUTHENTICATED",
            colors.lime
        )

        center(
            5,
            USER.." | HIGH COMMAND"
        )

        center(
            7,
            "1. Register New Citizen"
        )

        center(
            8,
            "2. Verify Credential"
        )

        center(
            9,
            "3. Lock Terminal"
        )

    elseif state == "verify" then

        center(
            4,
            "CREDENTIAL VERIFICATION"
        )

        center(7,"Enter credential ID")
        center(9,entered)
        center(12,"[ VERIFY ]",colors.cyan)
        center(14,"[ RETURN ]")

    elseif state == "lockout" then

        center(
            5,
            "SECURITY LOCKOUT",
            colors.red
        )

        center(
            9,
            math.max(
                0,
                math.ceil(
                    lockoutUntil-os.clock()
                )
            ).." seconds remaining"
        )

    end

    center(h-4,message,colors.yellow)

    center(
        h-3,
        "RFID: "..(
            badgePresent
            and "DETECTED"
            or "ABSENT"
        ),
        badgePresent
        and colors.lime
        or colors.red
    )

    center(
        h-2,
        "OPERATOR: "..(
            officialPresent
            and "PRESENT"
            or "ABSENT"
        ),
        officialPresent
        and colors.lime
        or colors.red
    )

    center(
        h-1,
        "SERVER: "..networkStatus,
        serverValid
        and colors.lime
        or colors.red
    )

    center(
        h,
        "AEGIS TERMINAL v"..VERSION,
        colors.lightGray
    )
end

-- Independent heartbeat routine

local function heartbeat()
    while true do

        send("LOOKUP",{})

        sleep(2)

    end
end

-- Single outgoing transport routine

local function transmitter()
    while true do

        while #outgoing > 0 do

            local data = table.remove(
                outgoing,1
            )

            local request =
                requests[data.requestId]

            if request then

                local allowed =
                    request.action == "LOOKUP"
                    or request.action == "CANCEL"
                    or (
                        request.generation
                            == generation
                        and valid()
                    )

                if allowed then

                    local result =
                        crypto.send(data)

                    if result == false then
                        networkStatus =
                            "SEND FAILED"

                        redraw()
                    end

                else
                    requests[data.requestId] = nil
                end

            end

        end

        os.pullEvent("aegis_send")

    end
end

-- Independent physical presence monitor

local function presenceMonitor()
    while true do

        local oldBadge = badgePresent
        local oldOfficial = officialPresent

        local detected = false

        local ok,tags = pcall(
            peripheral.call,
            "top","scan"
        )

        if ok and type(tags) == "table" then

            for _,tag in pairs(tags) do

                if tag.data == BADGE
                and tag.distance
                and tag.distance <= 2 then

                    detected = true
                    break

                end

            end

        end

        local success,result = pcall(
            peripheral.call,
            "right",
            "isPlayerInRange",
            3,
            USER
        )

        badgePresent = detected

        officialPresent =
            success and result == true

        presenceChecked = os.clock()

        if not badgePresent then
            manualLock = false
        end

        if oldBadge ~= badgePresent
        or oldOfficial ~= officialPresent then
            redraw()
        end

        sleep(0.5)

    end
end

-- Encrypted response processing

local function handleReply(r)

    local request = requests[r.requestId]

    if not request then return end

    requests[r.requestId] = nil

    if request.action == "LOOKUP"
    and r.action == "LOOKUP_RESULT" then

        lastReply = os.clock()

        serverValid =
            r.found == true
            and r.status == "ACTIVE"
            and r.username == USER
            and r.role == "HIGH COMMAND"
            and r.credentialType == "DEVELOPMENT"
            and r.facilityType == "PUBLIC"

        if serverValid then

            networkStatus = "SECURE"

            permissions =
                type(r.permissions) == "table"
                and r.permissions
                or {}

        else

            networkStatus = "REJECTED"
            permissions = {}

        end

        redraw()
        return

    end

    if request.generation ~= generation
    or not valid() then

        if r.action == "BEGIN_RESULT"
        and r.ok and r.credential then

            send("CANCEL",{
                credential = r.credential
            })

        end

        return

    end

    os.queueEvent(
        "aegis_response",
        r,
        request.generation
    )

end

-- Single incoming transport routine

local function receiver()
    while true do

        local response = crypto.receive(1)

        if response then
            handleReply(response)
        end

    end
end

-- Independent session watchdog

local function sessionMonitor()
    while true do

        if os.clock()-lastReply > 5 then

            if serverValid
            or networkStatus ~= "UNAVAILABLE" then

                serverValid = false
                permissions = {}
                networkStatus = "UNAVAILABLE"

                redraw()

            end

        end

        if state == "lockout" then

            if os.clock() >= lockoutUntil then

                attempts = 0
                state = "locked"
                redraw()

            end

        elseif not valid() then

            if state ~= "locked" then
                lock()
            end

        elseif state == "locked"
        and not manualLock then

            state = "login"
            redraw()

        elseif state == "registration"
        and not permissions.registerCitizen then

            lock()

        elseif state == "verify"
        and not permissions.verifyCredential then

            lock()

        end

        for id,r in pairs(requests) do

            if os.clock()-r.sent > 8 then

                requests[id] = nil

                if r.generation == generation
                and (
                    r.action == "BEGIN"
                    or r.action == "FINISH"
                ) then

                    lock()

                    message =
                        "Registration timed out"

                    redraw()

                end

            end

        end

        if state == "lockout" then
            redraw()
        end

        sleep(0.25)

    end
end

-- Authentication

local function authenticate()

    if not valid() then
        lock()
        return
    end

    if #entered ~= 6 then

        message = "Enter six-digit PIN"
        return

    end

    if entered == pin then

        state = "menu"
        attempts = 0
        entered = ""
        message = ""

    else

        attempts = attempts+1
        entered = ""

        message = "Incorrect PIN"

        if attempts >= 3 then

            state = "lockout"
            lockoutUntil = os.clock()+60

        end

    end

end

-- Main menu

local function menu(n)

    if not valid() then
        lock()
        return
    end

    if n == 1 then

        if permissions.registerCitizen then

            local current = generation

            citizens.open()

            if current == generation
            and valid()
            and state == "menu" then

                state = "registration"

            else

                citizens.reset()

            end

        else

            message = "Permission denied"

        end

    elseif n == 2 then

        if permissions.verifyCredential then

            state = "verify"
            entered = ""
            message = ""

        else

            message = "Permission denied"

        end

    elseif n == 3 then

        manualLock = true
        lock()

    end

end

local function verify()

    if not valid()
    or not permissions.verifyCredential then
        lock()
        return
    end

    if #entered > 0 then

        send("VERIFY",{
            credential = entered
        })

        message = "Checking credential..."

    end

end

-- Independent user interface

local function interface()

    draw()

    while true do

        local event,a,b,c = os.pullEvent()

        if event == "aegis_response" then

            local response = a
            local session = b

            if session == generation
            and valid() then

                if state == "registration" then

                    citizens.reply(
                        response,send
                    )

                    if session ~= generation
                    or not valid() then

                        citizens.cancel(send)

                    end

                elseif state == "verify"
                and response.action
                    == "VERIFY_RESULT" then

                    if response.ok then

                        message =
                            tostring(response.status)
                            .." | "..
                            tostring(response.role)

                    else

                        message =
                            response.message
                            or "Unknown credential"

                    end

                end

            elseif response.action == "BEGIN_RESULT"
            and response.ok
            and response.credential then

                send("CANCEL",{
                    credential = response.credential
                })

            end

            draw()

        elseif event == "aegis_redraw"
        or event == "term_resize" then

            draw()

        elseif event == "char"
        or event == "paste"
        or event == "key"
        or event == "mouse_click" then

            if state == "registration"
            and valid() then

                local session = generation

                local result = citizens.handle(
                    event,a,b,c,send
                )

                if session ~= generation
                or not valid() then

                    citizens.cancel(send)

                elseif result == "back" then

                    generation = generation+1
                    state = "menu"

                end

            elseif state == "login"
            and valid() then

                if event == "char"
                or event == "paste" then

                    entered = (
                        entered..a:gsub("%D","")
                    ):sub(1,6)

                elseif event == "key" then

                    if a == keys.backspace then

                        entered = entered:sub(1,-2)

                    elseif a == keys.enter then

                        authenticate()

                    end

                elseif event == "mouse_click"
                and c == 13 then

                    authenticate()

                end

            elseif state == "menu"
            and valid() then

                if event == "char" then

                    menu(tonumber(a))

                elseif event == "mouse_click" then

                    menu(c-6)

                end

            elseif state == "verify"
            and valid() then

                if event == "char"
                or event == "paste" then

                    entered =
                        (entered..a):sub(1,40)

                elseif event == "key" then

                    if a == keys.backspace then

                        entered =
                            entered:sub(1,-2)

                    elseif a == keys.enter then

                        verify()

                    end

                elseif event == "mouse_click" then

                    if c == 12 then

                        verify()

                    elseif c == 14 then

                        generation = generation+1
                        state = "menu"
                        message = ""

                    end

                end

            end

            draw()

        end

    end

end

-- Startup

term.setPaletteColor(
    colors.magenta,0xBBA5FF
)

term.setPaletteColor(
    colors.purple,0x39265B
)

pcall(
    peripheral.call,
    "left","cancelWrite"
)

pcall(
    peripheral.call,
    "left","cancelSign"
)

local ok,err = pcall(function()

    parallel.waitForAny(
        heartbeat,
        transmitter,
        receiver,
        presenceMonitor,
        sessionMonitor,
        interface
    )

end)

-- Shutdown cleanup

pcall(
    peripheral.call,
    "left","cancelWrite"
)

pcall(
    peripheral.call,
    "left","cancelSign"
)

rednet.close("back")

term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1,1)

if not ok then

    print("AEGIS TERMINAL STOPPED")
    printError(tostring(err))

else

    print("AEGIS terminal stopped.")

end