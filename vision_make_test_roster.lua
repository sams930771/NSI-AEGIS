-- Create a temporary test roster on the computer that docks the glasses.
local players = {...}
assert(#players > 0 and #players <= 128, "Usage: vision_make_test_roster <tester_username> [tester_username ...]")
local unique = {}
for _, name in ipairs(players) do
    assert(#name >= 3 and #name <= 16 and name:match("^[%w_]+$"), "Invalid Minecraft username")
    assert(not unique[name:lower()], "Duplicate username")
    unique[name:lower()] = true
end

local path = "/vision-roster.db"
assert(not fs.exists(path), "A roster already exists at " .. path .. ". Move it aside before creating another.")
local file = assert(fs.open(path, "w"))
file.write(textutils.serialize({
    version = 1,
    expiresAt = os.epoch("utc") + 4 * 60 * 60 * 1000,
    players = players
}))
file.close()
print("Created " .. path .. " for " .. #players .. " tester(s). Expires in 4 hours.")
