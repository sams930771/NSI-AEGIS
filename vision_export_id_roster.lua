-- Export a read-only snapshot of AEGIS usernames for the Smart Glasses HUD.
local destination, extra = ...
destination = destination or "/vision-roster.db"
assert(not extra and fs.getName(destination) == "vision-roster.db",
    "Usage: vision_export_roster [path/to/vision-roster.db]")
destination = shell.resolve(destination)
assert(fs.isDir(fs.getDir(destination)), "Destination folder is unavailable")

local input = assert(fs.open("/aegis/citizens.db", "r"), "Run this on the central AEGIS computer")
local contents = input.readAll()
input.close()
local citizens = textutils.unserialize(contents or "")
assert(type(citizens) == "table", "Could not read the AEGIS citizen database")

local credentials = {}
if fs.exists("/aegis/credentials.db") then
    local file = assert(fs.open("/aegis/credentials.db", "r"))
    credentials = textutils.unserialize(file.readAll() or "")
    file.close()
    assert(type(credentials) == "table", "Could not read the AEGIS credential database")
end

local function clean(value, limit)
    if type(value) ~= "string" or not value:match("^[%w _'%-]+$") then return end
    return value:sub(1, limit)
end

local players, seen, profiles = {}, {}, {}
for _, record in pairs(citizens) do
    local name = type(record) == "table" and record.username
    assert(type(name) == "string" and #name >= 3 and #name <= 16 and name:match("^[%w_]+$"),
        "A citizen record is missing a valid Minecraft username")
    local normalized = name:lower()
    if not seen[normalized] then
        seen[normalized] = true
        players[#players + 1] = name
        local first, last = clean(record.firstName, 26), clean(record.lastName, 26)
        local display = ((first or "") .. " " .. (last or "")):match("^%s*(.-)%s*$")
        local credential = record.badge and credentials[record.badge]
        local role = type(credential) == "table" and record.citizenId ~= nil
            and credential.citizenId == record.citizenId and clean(credential.role, 20)
            or clean(record.classification, 20)
        profiles[normalized] = {
            name = display ~= "" and display:sub(1, 26) or name,
            role = role or "UNAVAILABLE"
        }
    end
end
table.sort(players)
local now = os.epoch("utc")
local snapshot = textutils.serialize({
    version = 1, expiresAt = now + 4 * 60 * 60 * 1000, players = players, profiles = profiles
}, {compact = true})
assert(#snapshot <= 256 * 1024, "Roster is too large for this HUD build")
assert(not fs.isDir(destination), "Roster destination is a directory")
local temporary = destination .. ".pending"
local backup = destination .. ".previous-" .. now
assert(not fs.exists(temporary), "An earlier export was interrupted. Inspect " .. temporary)
local output = assert(fs.open(temporary, "w"))
local written, failure = pcall(output.write, snapshot)
output.close()
if not written then fs.delete(temporary); error(failure, 0) end

local hadRoster = fs.exists(destination)
if hadRoster then fs.move(destination, backup) end
local ok, err = pcall(fs.move, temporary, destination)
if not ok then
    if hadRoster and not fs.exists(destination) then fs.move(backup, destination) end
    error(err, 0)
end
print("Exported " .. #players .. " registered usernames. Expires in 4 hours.")

