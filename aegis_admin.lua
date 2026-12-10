-- Nocturnal Systems Inc.
-- AEGIS Administrative Console
-- Version 1.8.0

local ROOT = "/aegis"
local VERSION = "1.8.0"

local function load(name)
    local f = assert(fs.open(ROOT.."/"..name,"r"))
    local data = textutils.unserialize(f.readAll())
    f.close()
    assert(type(data) == "table","Invalid database")
    return data
end

local function save(name,data)
    local path = ROOT.."/"..name
    local temp = path..".tmp"
    local backup = path..".bak"

    local f = assert(fs.open(temp,"w"))
    f.write(textutils.serialize(data))
    f.close()

    if fs.exists(backup) then
        fs.delete(backup)
    end

    if fs.exists(path) then
        fs.copy(path,backup)
        fs.delete(path)
    end

    fs.move(temp,path)
end

local citizens = load("citizens.db")
local credentials = load("credentials.db")

term.setPaletteColor(colors.purple,0x39265B)
term.setPaletteColor(colors.magenta,0xBBA5FF)

local function header(title)
    term.setBackgroundColor(colors.black)
    term.setTextColor(colors.white)
    term.clear()
    term.setCursorPos(1,1)

    term.setTextColor(colors.magenta)
    print("NOCTURNAL SYSTEMS INC.")
    print("AEGIS | "..title)

    term.setTextColor(colors.white)
    print("")
end

local function pause()
    print("")
    write("Press Enter to return")
    read()
end

local function audit(action,detail)
    local f = assert(fs.open(ROOT.."/audit.log","a"))
    f.writeLine(
        os.epoch("utc").." | "..action.." | "..detail
    )
    f.close()
end

local function status(value)
    if value == "ACTIVE" then
        term.setTextColor(colors.lime)
    elseif value == "REVOKED" then
        term.setTextColor(colors.red)
    elseif value == "EXPIRED" then
        term.setTextColor(colors.orange)
    else
        term.setTextColor(colors.yellow)
    end

    print(tostring(value))
    term.setTextColor(colors.white)
end

local function findCitizen(query)
    query = query:lower()

    for id,r in pairs(citizens) do
        if id:lower() == query
        or r.username:lower() == query then
            return id,r
        end
    end
end

local function remaining(expiresAt)
    if not expiresAt then
        return "Permanent"
    end

    local seconds = math.max(
        0,
        math.floor(
            (expiresAt-os.epoch("utc"))/1000
        )
    )

    if seconds == 0 then
        return "Expired"
    end

    local hours = math.floor(seconds/3600)
    local minutes = math.floor(seconds%3600/60)

    return hours.."h "..minutes.."m"
end

local function showCitizen(id,r)
    print("Citizen ID: "..id)
    print("Username: "..r.username)
    print("Name: "..tostring(r.firstName)
        .." "..tostring(r.lastName))
    print("Classification: "..r.classification)

    write("Citizen status: ")
    status(r.status)

    write("Badge status: ")
    status(r.badgeStatus)

    print("Credential: "..tostring(r.badge))
    print("Validity: "..remaining(r.expiresAt))
end

local function search()
    header("CITIZEN SEARCH")

    write("Username or citizen ID: ")
    local id,r = findCitizen(read())

    print("")

    if r then
        showCitizen(id,r)
    else
        print("Citizen not found")
    end

    pause()
end

local function directory()
    header("CITIZEN DIRECTORY")

    local ids = {}

    for id in pairs(citizens) do
        ids[#ids+1] = id
    end

    table.sort(ids)

    for _,id in ipairs(ids) do
        local r = citizens[id]

        print(id.." | "..r.username)
        write(r.classification.." | ")
        status(r.status)
        print("")
    end

    print("Total citizens: "..#ids)
    pause()
end

local function inspectCredential()
    header("CREDENTIAL DETAILS")

    write("Credential ID: ")
    local id = read():upper():match("^%s*(.-)%s*$")
    local r = credentials[id]

    print("")

    if not r then
        print("Unknown credential")
        pause()
        return
    end

    print("Credential: "..id)
    print("Citizen ID: "..tostring(r.citizenId))
    print("Username: "..tostring(r.username))
    print("Role: "..tostring(r.role))
    print("Type: "..tostring(r.type))

    write("Status: ")
    status(r.status)

    local citizen = citizens[r.citizenId]

    if citizen then
        print("Validity: "..remaining(citizen.expiresAt))
    end

    pause()
end

local function revoke()
    header("REVOKE CREDENTIAL")

    write("Credential ID: ")
    local id = read():upper():match("^%s*(.-)%s*$")
    local r = credentials[id]

    if not r then
        print("Unknown credential")
        pause()
        return
    end

    if r.type == "DEVELOPMENT" then
        print("Development credential protected")
        pause()
        return
    end

    if r.status == "REVOKED" then
        print("Credential already revoked")
        pause()
        return
    end

    print("Username: "..tostring(r.username))
    print("Credential: "..id)
    print("")
    write("Confirm revocation? Y/N: ")

    if read():upper() ~= "Y" then
        return
    end

    r.status = "REVOKED"
    r.revokedAt = os.epoch("utc")

    save("credentials.db",credentials)

    local citizen = citizens[r.citizenId]

    if citizen and citizen.badge == id then
        citizen.badgeStatus = "REVOKED"
        save("citizens.db",citizens)
    end

    audit("REVOKED",id)

    term.setTextColor(colors.lime)
    print("Credential revoked successfully")
    term.setTextColor(colors.white)

    pause()
end

local function visitors()
    header("VISITOR MANAGEMENT")

    local count = 0

    for id,r in pairs(citizens) do
        if r.classification == "VISITOR" then
            count = count+1

            print(id.." | "..r.username)
            write("Status: ")
            status(r.status)
            print("Remaining: "..remaining(r.expiresAt))
            print("")
        end
    end

    print("Total visitors: "..count)
    pause()
end

local function auditViewer()
    header("AUDIT HISTORY")

    local path = ROOT.."/audit.log"

    if not fs.exists(path) then
        print("No audit records")
        pause()
        return
    end

    local f = assert(fs.open(path,"r"))
    local lines = {}

    while true do
        local line = f.readLine()

        if not line then break end

        lines[#lines+1] = line
    end

    f.close()

    local first = math.max(1,#lines-9)

    for i=first,#lines do
        print(lines[i])
        print("")
    end

    print("Showing latest 10 records")
    print("Total records: "..#lines)

    pause()
end

while true do
    header("ADMINISTRATION v"..VERSION)

    print("1. Search citizen")
    print("2. Citizen directory")
    print("3. Credential details")
    print("4. Revoke credential")
    print("5. Visitor management")
    print("6. Audit history")
    print("7. Exit")
    print("")

    write("Selection: ")
    local choice = read()

    if choice == "1" then
        search()
    elseif choice == "2" then
        directory()
    elseif choice == "3" then
        inspectCredential()
    elseif choice == "4" then
        revoke()
    elseif choice == "5" then
        visitors()
    elseif choice == "6" then
        auditViewer()
    elseif choice == "7" then
        break
    end
end

term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1,1)

print("AEGIS administration closed")
