-- NSI AEGIS and NEXCORE Vision OS development installer
-- Usage: install <commit SHA> <server|registry|vision|crypto>
local revision, profile, extra = ...
local profiles = {
    server = {"aegis_server.lua", "aegis_admin.lua", "aegis_crypto.lua"},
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
assert(not fs.exists(target), "Staged package already exists: " .. target)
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
