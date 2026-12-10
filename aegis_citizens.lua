-- Nocturnal Systems Inc.
-- AEGIS Citizen Registration
-- Version 1.7.0

local M = {}
local page
local applicants
local selected
local firstName
local lastName
local classification
local field
local message
local reservation
local offset

local function center(y,s,color)
    local w,h = term.getSize()

    if y < 1 or y > h then return end

    s = tostring(s):sub(1,w)

    term.setCursorPos(1,y)
    term.setBackgroundColor(colors.black)
    term.clearLine()
    term.setTextColor(color or colors.white)
    term.setCursorPos(
        math.max(1,math.floor((w-#s)/2)+1),y
    )
    term.write(s)
end

local function present()
    if not selected then return false end

    local ok,result = pcall(
        peripheral.call,
        "right","isPlayerInRange",3,selected
    )

    return ok and result == true
end

local function refresh()
    local ok,result = pcall(
        peripheral.call,
        "right","getPlayersInRange",3
    )

    applicants = {}

    if ok and type(result) == "table" then
        for _,name in pairs(result) do
            if type(name) == "string" then
                applicants[#applicants+1] = name
            end
        end
    end

    table.sort(applicants)
    offset = 0
end

function M.reset()
    page = "select"
    applicants = {}
    selected = nil
    firstName = ""
    lastName = ""
    classification = "CIVILIAN"
    field = 1
    message = ""
    reservation = nil
    offset = 0
end

function M.open()
    M.reset()
    refresh()
end

function M.cancel(send)
    pcall(peripheral.call,"left","cancelWrite")
    pcall(peripheral.call,"left","cancelSign")

    if reservation then
        send("CANCEL",{
            credential = reservation.credential
        })
    end

    M.reset()
end

function M.draw()
    local w,h = term.getSize()
    term.setBackgroundColor(colors.black)
    term.clear()
    term.setCursorBlink(false)

    center(1,"NOCTURNAL SYSTEMS INC.",colors.magenta)
    center(2,"AEGIS | CITIZEN REGISTRATION")

    if page == "select" then
        center(4,"SELECT APPLICANT",colors.cyan)

        for i=1,6 do
            local name = applicants[offset+i]

            if name then
                center(5+i,i..". "..name)
            end
        end

        center(12,"< Previous       Next >")
        center(13,"[ Refresh nearby players ]")

    elseif page == "details" then
        center(4,selected,colors.cyan)
        center(6,"FIRST NAME")
        center(7,firstName..(field==1 and "_" or ""))
        center(9,"LAST NAME")
        center(10,lastName..(field==2 and "_" or ""))
        center(12,"CLASSIFICATION")
        center(13,"[ "..classification.." ]")
        center(15,"[ REVIEW REGISTRATION ]",colors.lime)

    elseif page == "review" then
        center(4,"REVIEW APPLICATION",colors.cyan)
        center(6,selected)
        center(7,firstName.." "..lastName)
        center(9,classification)
        center(11,"Confirm applicant consent")
        center(14,"[ REGISTER AND ISSUE ]",colors.lime)
        center(15,"[ EDIT DETAILS ]")

    elseif page == "waiting" then
        center(5,"CONTACTING CENTRAL SERVER")
        center(8,"Please wait...",colors.yellow)

    elseif page == "write" then
        center(4,"CREDENTIAL ISSUANCE",colors.cyan)
        center(6,reservation.citizenId)
        center(8,"RIGHT CLICK THE NFC READER")
        center(9,"WITH THE BLANK CREDENTIAL")
        center(11,"Keep written badge nearby")
        center(13,"[ VERIFY AND ACTIVATE ]",colors.lime)

    elseif page == "complete" then
        center(5,"REGISTRATION COMPLETE",colors.lime)
        center(7,selected)
        center(8,reservation.citizenId)
        center(10,"CREDENTIAL ACTIVE")
        center(14,"[ NEW REGISTRATION ]")

    elseif page == "error" then
        center(5,"REGISTRATION INTERRUPTED",colors.red)
        center(10,"[ RETURN TO APPLICANTS ]")
    end

    center(h-3,message,colors.yellow)
    center(h-2,"[ RETURN TO MAIN MENU ]")
    center(h,"AEGIS REGISTRATION v1.7.0",colors.gray)
end

local function choose(i)
    local name = applicants[offset+i]

    if name then
        selected = name
        firstName = ""
        lastName = ""
        field = 1
        page = "details"
        message = ""
    end
end

local function review()
    if not firstName:match("%a")
    or not lastName:match("%a") then
        message = "Enter both names"
        return
    end

    if not present() then
        message = "Applicant is no longer nearby"
        return
    end

    page = "review"
    message = ""
end

local function begin(send)
    if not present() then
        message = "Applicant is no longer nearby"
        return
    end

    page = "waiting"

    send("BEGIN",{
        username = selected,
        firstName = firstName,
        lastName = lastName,
        classification = classification
    })
end

local function verify(send)
    if not present() then
        message = "Applicant is no longer nearby"
        return
    end

    local ok,tags = pcall(
        peripheral.call,"top","scan"
    )

    if ok and type(tags) == "table" then
        for _,tag in pairs(tags) do
            if tag.data == reservation.credential
            and tag.distance
            and tag.distance <= 2 then
                page = "waiting"

                send("FINISH",{
                    credential = reservation.credential
                })

                return
            end
        end
    end

    message = "Written credential not detected"
end

function M.reply(r,send)
    if r.action == "BEGIN_RESULT" then
        if not r.ok then
            page = "error"
            message = r.message or "Registration refused"
            return
        end

        reservation = {
            citizenId = r.citizenId,
            credential = r.credential
        }

        local ok,result = pcall(
            peripheral.call,
            "left","write",
            r.credential,"Citizen ID",true
        )

        if not ok or result == false then
            send("CANCEL",{
                credential = r.credential
            })

            reservation = nil
            page = "error"
            message = "NFC write failed"
            return
        end

        page = "write"
        message = "Waiting for physical credential"

    elseif r.action == "FINISH_RESULT" then
        if r.ok then
            page = "complete"
            message = "Saved to central database"
        else
            page = "error"
            message = r.message or "Activation failed"
        end
    end
end

function M.handle(event,a,b,c,send)
    local w,h = term.getSize()

    if event == "mouse_click" then
        local y = c

        if y == h-2 then
            M.cancel(send)
            return "back"
        end

        if page == "select" then
            if y >= 6 and y <= 11 then
                choose(y-5)
            elseif y == 12 then
                if b < w/2 then
                    offset = math.max(0,offset-6)
                elseif offset+6 < #applicants then
                    offset = offset+6
                end
            elseif y == 13 then
                refresh()
            end

        elseif page == "details" then
            if y == 7 then
                field = 1
            elseif y == 10 then
                field = 2
            elseif y == 13 then
                classification =
                    classification == "CIVILIAN"
                    and "VISITOR" or "CIVILIAN"
            elseif y == 15 then
                review()
            end

        elseif page == "review" then
            if y == 14 then begin(send) end
            if y == 15 then page = "details" end

        elseif page == "write" and y == 13 then
            verify(send)

        elseif page == "complete" and y == 14 then
            M.open()

        elseif page == "error" and y == 10 then
            M.cancel(send)
            M.open()
        end

    elseif event == "char" or event == "paste" then
        if page == "select" then
            local n = tonumber(a)
            if n and n >= 1 and n <= 6 then
                choose(n)
            end

        elseif page == "details" then
            local s = a:gsub("[^%a %-']","")

            if field == 1 then
                firstName = (firstName..s):sub(1,20)
            else
                lastName = (lastName..s):sub(1,20)
            end
        end

    elseif event == "key" then
        if page == "details" then
            if a == keys.backspace then
                if field == 1 then
                    firstName = firstName:sub(1,-2)
                else
                    lastName = lastName:sub(1,-2)
                end
            elseif a == keys.tab then
                field = 3-field
            elseif a == keys.enter then
                if field == 1 then
                    field = 2
                else
                    review()
                end
            end

        elseif page == "review" and a == keys.enter then
            begin(send)

        elseif page == "write" and a == keys.enter then
            verify(send)
        end
    end
end

M.reset()
return M