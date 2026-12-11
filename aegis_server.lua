-- Nocturnal Systems Inc.
-- AEGIS Central Server
-- Application version 1.7.0

local VERSION = "1.7.0"
local ROOT = "/aegis"
local REGISTRY_ID = settings.get("nsi.aegis.registry_id", 5)
local VISITOR_TIME = 86400000
local crypto = dofile("/aegis_crypto.lua")

assert(os.getComputerID() == settings.get("nsi.aegis.server_id", 4), "This is not the configured AEGIS server")
crypto.prepare()
rednet.open("left")
fs.makeDir(ROOT)

local function save(name,data)
    local f = assert(fs.open(ROOT.."/"..name,"w"))
    f.write(textutils.serialize(data))
    f.close()
end

local function load(name,default)
    local path = ROOT.."/"..name
    if not fs.exists(path) then
        save(name,default)
    end
    local f = assert(fs.open(path,"r"))
    local data = textutils.unserialize(f.readAll())
    f.close()
    assert(type(data) == "table","Invalid "..name)
    return data
end

local citizens = load("citizens.db",{})
local credentials = load("credentials.db",{})
local roles = load("roles.db",{})
local facilities = load("facilities.db",{})
local metadata = load("metadata.db",{})
local pending = load("pending.db",{})

local function now()
    return os.epoch("utc")
end

local function audit(action,detail)
    local f = assert(fs.open(ROOT.."/audit.log","a"))
    f.writeLine(now().." | "..action.." | "..detail)
    f.close()
end

local function findCitizen(username)
    for id,r in pairs(citizens) do
        if r.username:lower() == username:lower() then
            return id,r
        end
    end
end

local function validUsername(s)
    return type(s) == "string"
        and #s >= 3 and #s <= 16
        and s:match("^[%w_]+$") ~= nil
end

local function validName(s)
    return type(s) == "string"
        and #s <= 20
        and s:match("%a") ~= nil
        and s:match("^[%a %-']+$") ~= nil
end

local function expire()
    local changed = false
    local badgeChanged = false
    local pendingChanged = false

    for id,r in pairs(citizens) do
        if r.classification == "VISITOR"
        and r.status == "ACTIVE"
        and r.expiresAt
        and now() >= r.expiresAt then
            r.status = "EXPIRED"
            r.badgeStatus = "EXPIRED"
            changed = true

            for _,b in pairs(credentials) do
                if b.citizenId == id
                and b.status == "ACTIVE" then
                    b.status = "EXPIRED"
                    badgeChanged = true
                end
            end

            audit("EXPIRED",id)
        end
    end

    for id,r in pairs(pending) do
        if now() >= r.deadline then
            pending[id] = nil
            pendingChanged = true
        end
    end

    if changed then
        save("citizens.db",citizens)
    end

    if badgeChanged then
        save("credentials.db",credentials)
    end

    if pendingChanged then
        save("pending.db",pending)
    end
end

local function permissions(badge)
    local r = credentials[badge]
    local facility = facilities[REGISTRY_ID]
    local result = {}

    if not r or not facility
    or r.status ~= "ACTIVE" then
        return result
    end

    local role = roles[r.role] or {}
    local allowed = facility.allowedPermissions or {}

    for k,v in pairs(role) do
        if v == true and allowed[k] == true then
            result[k] = true
        end
    end

    return result
end

local function allocate(field,prefix,width,records)
    local id
    metadata[field] = metadata[field] or 1

    repeat
        id = prefix..string.format(
            "%0"..width.."d",metadata[field]
        )
        metadata[field] = metadata[field]+1
    until not records[id] and not pending[id]

    save("metadata.db",metadata)
    return id
end

local function process(m)
    expire()

    local r = {
        action = m.action.."_RESULT",
        requestId = m.requestId,
        ok = false
    }

    local function deny(message)
        r.message = message
        return r
    end

    if m.action == "LOOKUP" then
        local b = credentials[m.badge]
        r.found = b ~= nil
        r.permissions = permissions(m.badge)
        r.facilityType = facilities[REGISTRY_ID]
            and facilities[REGISTRY_ID].type

        if b then
            r.status = b.status
            r.username = b.username
            r.role = b.role
            r.credentialType = b.type
        end

        r.ok = true
        return r
    end

    local p = permissions(m.badge)

    if m.action == "BEGIN" then
        if not p.registerCitizen then
            return deny("Access denied")
        end

        if not validUsername(m.username)
        or not validName(m.firstName)
        or not validName(m.lastName) then
            return deny("Invalid applicant details")
        end

        if m.classification ~= "CIVILIAN"
        and m.classification ~= "VISITOR" then
            return deny("Invalid classification")
        end

        local required = m.classification == "VISITOR"
            and "issueVisitor" or "issueCivilian"

        if not p[required] then
            return deny("Issuance not permitted")
        end

        local id,existing = findCitizen(m.username)

        if existing then
            if existing.status ~= "EXPIRED"
            or existing.classification ~= "VISITOR"
            or m.classification ~= "VISITOR" then
                r.existing = true
                r.citizenId = id
                return deny("Existing citizen: "..id)
            end
        end

        for _,entry in pairs(pending) do
            if entry.username:lower()
                == m.username:lower() then
                return deny("Registration already pending")
            end
        end

        id = id or allocate(
            "nextCitizen","CIV-",6,citizens
        )

        local badge = allocate(
            "nextCredential","NSI-CRED-",8,credentials
        )

        pending[badge] = {
            citizenId = id,
            username = m.username,
            firstName = m.firstName,
            lastName = m.lastName,
            classification = m.classification,
            issuer = m.badge,
            deadline = now()+120000
        }

        save("pending.db",pending)

        r.ok = true
        r.citizenId = id
        r.credential = badge
        return r

    elseif m.action == "FINISH" then
        if not p.registerCitizen then
            return deny("Access denied")
        end

        local entry = pending[m.credential]

        if not entry or entry.issuer ~= m.badge then
            return deny("Reservation unavailable")
        end

        local required = entry.classification == "VISITOR"
            and "issueVisitor" or "issueCivilian"

        if not p[required] then
            return deny("Issuance not permitted")
        end

        local id = entry.citizenId
        local record = citizens[id] or {
            registeredAt = now()
        }

        record.citizenId = id
        record.username = entry.username
        record.firstName = entry.firstName
        record.lastName = entry.lastName
        record.classification = entry.classification
        record.status = "ACTIVE"
        record.badgeStatus = "ISSUED"
        record.badge = m.credential
        record.registeredBy = m.badge

        if entry.classification == "VISITOR" then
            record.expiresAt = now()+VISITOR_TIME
        else
            record.expiresAt = nil
        end

        citizens[id] = record

        credentials[m.credential] = {
            citizenId = id,
            username = entry.username,
            role = entry.classification,
            type = "CITIZEN",
            status = "ACTIVE",
            issuedAt = now()
        }

        save("citizens.db",citizens)
        save("credentials.db",credentials)

        pending[m.credential] = nil
        save("pending.db",pending)

        audit("ISSUED",id.." "..m.credential)

        r.ok = true
        r.citizenId = id
        return r

    elseif m.action == "CANCEL" then
        local entry = pending[m.credential]

        if entry and entry.issuer == m.badge then
            pending[m.credential] = nil
            save("pending.db",pending)
        end

        r.ok = true
        return r

    elseif m.action == "VERIFY" then
        if not p.verifyCredential then
            return deny("Access denied")
        end

        local b = credentials[m.credential]

        if not b then
            return deny("Unknown credential")
        end

        r.ok = true
        r.status = b.status
        r.citizenId = b.citizenId
        r.role = b.role
        return r
    end

    return deny("Unsupported request")
end

local function network()
    while true do
        local m = crypto.receive(1)

        if m and type(m.action) == "string" then
            crypto.send(process(m))
        end
    end
end

local function maintenance()
    while true do
        expire()
        sleep(5)
    end
end

local function header()
    term.setBackgroundColor(colors.black)
    term.setTextColor(colors.white)
    term.clear()
    term.setCursorPos(1,1)
    print("NOCTURNAL SYSTEMS INC.")
    print("AEGIS CENTRAL SERVER v"..VERSION)
    term.setTextColor(colors.lime)
    print("ENCRYPTED TRANSPORT ONLINE")
    term.setTextColor(colors.white)
    print("")
end

local function console()
    while true do
        header()
        print("1. Search citizen")
        print("2. List citizens")
        print("3. Revoke credential")
        print("4. Transport status")
        print("5. Stop server")
        print("")
        write("Selection: ")
        local choice = read()

        if choice == "1" then
            write("Username or citizen ID: ")
            local q = read()
            local r = citizens[q:upper()]

            if not r then
                local _,found = findCitizen(q)
                r = found
            end

            if r then
                print(textutils.serialize(r))
            else
                print("Not found")
            end

        elseif choice == "2" then
            for id,r in pairs(citizens) do
                print(id.." "..r.username.." "..r.status)
            end

        elseif choice == "3" then
            write("Credential ID: ")
            local id = read()
            local b = credentials[id]

            if b and b.type ~= "DEVELOPMENT" then
                b.status = "REVOKED"
                save("credentials.db",credentials)

                local r = citizens[b.citizenId]

                if r and r.badge == id then
                    r.badgeStatus = "REVOKED"
                    save("citizens.db",citizens)
                end

                audit("REVOKED",id)
                print("Credential revoked")
            else
                print("Credential unavailable")
            end

        elseif choice == "4" then
            print(textutils.serialize(crypto.getStatus()))

        elseif choice == "5" then
            return
        end

        print("")
        print("Press Enter")
        read()
    end
end

local ok,err = pcall(function()
    parallel.waitForAny(network,maintenance,console)
end)

rednet.close("left")

if not ok then
    printError(tostring(err))
end