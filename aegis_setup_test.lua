-- Run explicitly on the test server with aegis_server stopped.
local function addRecord(name, key, value)
    local path = "/aegis/" .. name .. ".db"
    local records = {}
    if fs.exists(path) then
        local file = assert(fs.open(path, "r"))
        records = textutils.unserialize(file.readAll())
        file.close()
        assert(type(records) == "table", "Invalid database: " .. path)
    end
    if records[key] ~= nil then
        print("Kept existing record in " .. name)
        return
    end
    records[key] = value
    local pending = path .. ".setup-pending"
    local backup = path .. ".before-setup"
    assert(not fs.exists(pending), "Inspect existing pending file: " .. pending)
    assert(not fs.exists(path) or not fs.exists(backup), "Inspect existing backup: " .. backup)
    local file = assert(fs.open(pending, "w"))
    file.write(textutils.serialize(records))
    file.close()
    if fs.exists(path) then fs.move(path, backup) end
    local ok, err = pcall(fs.move, pending, path)
    if not ok then
        if fs.exists(backup) and not fs.exists(path) then fs.move(backup, path) end
        error(err, 0)
    end
    print("Added record in " .. name)
end

local serverID = settings.get("nsi.aegis.server_id")
local registryID = settings.get("nsi.aegis.registry_id")
assert(serverID == os.getComputerID() and type(registryID) == "number" and registryID ~= serverID,
    "Configure the server and registry IDs before setting up test records")
print("Run only on the test server while AEGIS is stopped.")
print("This adds the development credential and a PUBLIC facility for registry " .. registryID .. ".")
write("Add missing test records? [y/N] ")
if read():lower() ~= "y" then return end
fs.makeDir("/aegis")
local permissions = {
    registerCitizen = true, issueCivilian = true, issueVisitor = true,
    verifyCredential = true, replaceBadge = true, searchCitizens = true
}
addRecord("credentials", "NSI-DEV-001", {
    username = "Sammyzz21", role = "HIGH COMMAND", status = "ACTIVE", type = "DEVELOPMENT"
})
addRecord("roles", "HIGH COMMAND", permissions)
addRecord("facilities", registryID, {
    name = "Public Registration Facility", type = "PUBLIC",
    allowedRoles = {CIVILIAN = true, VISITOR = true}, allowedPermissions = permissions
})
print("Start aegis_server to load the records.")
