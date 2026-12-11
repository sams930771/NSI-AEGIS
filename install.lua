-- NSI AEGIS and NEXCORE Vision OS development installer
-- Usage: install <commit SHA> <server|registry|vision|crypto>
local revision, profile, extra = ...
local profiles = {
    server = {"aegis_server.lua", "aegis_admin.lua", "aegis_crypto.lua", "aegis_setup_test.lua"},
    registry = {"aegis_registry.lua", "aegis_citizens.lua", "aegis_crypto.lua"},
    vision = {"vision"},
    crypto = {}
}
if not revision or #revision ~= 40 or not revision:match("^%x+$")
    or not profiles[profile] or extra then
    error("Usage: install <40-character commit SHA> <server|registry|vision|crypto>", 0)
end
assert(http and http.get, "Enable the CC:Tweaked HTTP API to download packages")
revision = revision:lower()

local library = {
    "aead.lua", "blake3.lua", "chacha20.lua", "config.lua", "ed25519.lua",
    "poly1305.lua", "random.lua", "sha256.lua", "util.lua", "x25519.lua", "x25519c.lua",
    "internal/curve25519.lua", "internal/edwards25519.lua", "internal/fp.lua",
    "internal/fq.lua", "internal/hw.lua", "internal/mp.lua", "internal/packing.lua",
    "internal/sha512.lua", "internal/util.lua", "LICENSE"
}
local base = "https://raw.githubusercontent.com/sams930771/NSI-AEGIS/" .. revision .. "/"
local parent = "/nsi-aegis-stage/" .. revision
local target = fs.combine(parent, profile)
local stage = target .. ".partial"
local function configureIDs()
    local serverKey, registryKey = "nsi.aegis.server_id", "nsi.aegis.registry_id"
    local oldServer, oldRegistry = settings.get(serverKey), settings.get(registryKey)
    local localID = os.getComputerID()
    local peer = oldServer
    if profile == "server" then peer = oldRegistry end
    local peerRole = profile == "server" and "registration terminal" or "server"
    print("Detected " .. profile .. " computer ID: " .. localID)
    if oldServer ~= nil or oldRegistry ~= nil then
        print("Saved IDs: server " .. tostring(oldServer) .. ", registry " .. tostring(oldRegistry))
    end
    while true do
        write("Enter the " .. peerRole .. " ID" .. (peer ~= nil and " [" .. tostring(peer) .. "]" or "") .. " (q to skip): ")
        local input = read()
        if input:lower() == "q" then return end
        local id = input == "" and peer or (input:match("^%d+$") and tonumber(input))
        if type(id) == "number" and id >= 0 and id <= 2147483647 and id % 1 == 0 and id ~= localID then
            peer = id
            break
        end
        print("Enter a non-negative whole computer ID different from " .. localID .. ".")
    end

    local serverID = profile == "server" and localID or peer
    local registryID = profile == "registry" and localID or peer
    if oldServer == serverID and oldRegistry == registryID then return end

    local transport = "/aegis_transport.db"
    if fs.exists(transport) or fs.exists(transport .. ".tmp") or fs.exists(transport .. ".bak") then
        print("Existing transport state is preserved. Confirm the saved ID pair matches that state before starting AEGIS.")
    end
    print("Use server " .. serverID .. " and registry " .. registryID .. " on both computers.")
    write("Save these IDs? [y/N] ")
    if read():lower() ~= "y" then return end

    settings.set(serverKey, serverID)
    settings.set(registryKey, registryID)
    if not settings.save() then
        if oldServer == nil then settings.unset(serverKey) else settings.set(serverKey, oldServer) end
        if oldRegistry == nil then settings.unset(registryKey) else settings.set(registryKey, oldRegistry) end
        error("Could not save the computer IDs.", 0)
    end
    print("Computer IDs saved.")
end


local function configureProfile()
    if profile == "server" or profile == "registry" then configureIDs() end
end
if fs.exists(target) then
    print("Package already staged at " .. target)
    configureProfile()
    return
end
assert(not fs.exists(stage), "An install is in progress or was interrupted: " .. stage)

local function download(name)
    local response, reason, failure = http.get(base .. name, nil, true)
    if not response then
        if failure then failure.close() end
        error("Download failed for " .. name .. ": " .. tostring(reason), 0)
    end
    local ok, body = pcall(response.readAll)
    response.close()
    assert(ok and type(body) == "string" and #body > 0, "Empty or unreadable file: " .. name)
    if name ~= "ccryptolib/LICENSE" then
        local chunk, syntaxError = load(body, "@" .. name, "t")
        assert(chunk, syntaxError)
    end
    local path = fs.combine(stage, name)
    fs.makeDir(fs.getDir(path))
    local file = assert(fs.open(path, "wb"))
    local wrote, writeError = pcall(file.write, body)
    file.close()
    assert(wrote, writeError)
end

fs.makeDir(stage)
local ok, failure = pcall(function()
    for _, name in ipairs(profiles[profile]) do download(name) end
    if profile ~= "vision" then
        for _, name in ipairs(library) do download("ccryptolib/" .. name) end
    end
    fs.move(stage, target)
end)
if not ok then
    local cleaned = pcall(fs.delete, stage)
    if not cleaned then printError("Partial files remain at " .. stage) end
    error(tostring(failure), 0)
end
print("Package staged at " .. target)
print("AEGIS programs need a test computer with the package files at its root.")
configureProfile()
