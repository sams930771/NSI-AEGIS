-- Nocturnal Systems Inc.
-- AEGIS Secure Transport
-- Version 1.6.3

local M = {}

local VERSION = "1.6.3"
local SERVER_ID = settings.get("nsi.aegis.server_id", 4)
local REGISTRY_ID = settings.get("nsi.aegis.registry_id", 5)
local function validID(id)
    return type(id) == "number" and id >= 0 and id <= 2147483647 and id % 1 == 0
end

assert(validID(SERVER_ID) and validID(REGISTRY_ID) and SERVER_ID ~= REGISTRY_ID,
    "Set distinct non-negative AEGIS computer IDs")

local ID = os.getComputerID()
local PEER

if ID == SERVER_ID then
    PEER = REGISTRY_ID
elseif ID == REGISTRY_ID then
    PEER = SERVER_ID
else
    error("Unauthorized computer configuration")
end

local PROTOCOL = "nsi_aegis_secure"

local KEY_FILE = "/aegis_key.dev"
local STATE_FILE = "/aegis_transport.db"
local TEMP_FILE = STATE_FILE..".tmp"
local BACKUP_FILE = STATE_FILE..".bak"

-- Load cryptographic library

local env = setmetatable({}, {
    __index = _G
})

local loader = dofile(
    "/rom/modules/main/cc/require.lua"
)

env.require,env.package = loader.make(env,"/")

local aead = env.require("ccryptolib.aead")

-- Load private key

local f = assert(
    fs.open(KEY_FILE,"r"),
    "AEGIS key missing"
)

local hex = (f.readAll() or ""):match("^%s*(.-)%s*$")
f.close()

assert(
    #hex == 64 and hex:match("^%x+$"),
    "Invalid encryption key"
)

local key = hex:gsub("%x%x",function(x)
    return string.char(tonumber(x,16))
end)

-- Persistent transport state

local MAX_COUNTER = 4294967295
local state
local failed = false

local function validCounter(n)
    return type(n) == "number"
        and n >= 0
        and n <= MAX_COUNTER
        and n == math.floor(n)
end

local function saveState()

    assert(not failed,"Transport disabled")

    local ok,err = pcall(function()

        local file = assert(
            fs.open(TEMP_FILE,"w")
        )

        file.write(textutils.serialize(state))
        file.close()

        if fs.exists(BACKUP_FILE) then
            fs.delete(BACKUP_FILE)
        end

        if fs.exists(STATE_FILE) then
            fs.move(STATE_FILE,BACKUP_FILE)
        end

        fs.move(TEMP_FILE,STATE_FILE)

        if fs.exists(BACKUP_FILE) then
            fs.delete(BACKUP_FILE)
        end

    end)

    if not ok then
        failed = true
        error("Transport storage failure: "..tostring(err))
    end

end

local function loadState()

    assert(
        not fs.exists(TEMP_FILE)
        and not fs.exists(BACKUP_FILE),
        "Interrupted transport save"
    )

    local file = assert(
        fs.open(STATE_FILE,"r"),
        "Transport not initialized"
    )

    local data = textutils.unserialize(
        file.readAll()
    )

    file.close()

    assert(
        type(data) == "table"
        and data.id == ID
        and data.peer == PEER
        and validCounter(data.sent)
        and validCounter(data.received),
        "Invalid transport state or ID pair. Existing counters preserved"
    )

    state = data

end

function M.initialize()

    assert(
        not fs.exists(STATE_FILE)
        and not fs.exists(TEMP_FILE)
        and not fs.exists(BACKUP_FILE),
        "Transport state already exists"
    )

    state = {
        id = ID,
        peer = PEER,
        sent = 0,
        received = 0
    }

    saveState()

    return true

end

function M.prepare()
    if not fs.exists(STATE_FILE) and not fs.exists(TEMP_FILE) and not fs.exists(BACKUP_FILE) then
        print("No transport state exists for this computer.")
        write("Initialize with a fresh shared key? Type fresh to confirm: ")
        assert(read() == "fresh", "Transport initialization cancelled")
        M.initialize()
    end
    return M.getStatus()
end

local function ensureState()

    assert(not failed,"Transport disabled")

    if not state then
        loadState()
    end

end

-- Convert integer to four bytes

local function bytes32(n)

    return string.char(
        math.floor(n/16777216)%256,
        math.floor(n/65536)%256,
        math.floor(n/256)%256,
        n%256
    )

end

-- Unique directional nonce

local function makeNonce(sender,recipient,counter)

    return bytes32(sender)
        ..bytes32(recipient)
        ..bytes32(counter)

end

local function context(sender,recipient)

    return "NSI-AEGIS-"..VERSION
        .."|"..sender
        .."|"..recipient

end

-- Encrypt outgoing message

function M.encrypt(data)

    ensureState()

    assert(
        type(data) == "table",
        "Invalid payload"
    )

    assert(
        state.sent < MAX_COUNTER,
        "Counter exhausted"
    )

    state.sent = state.sent+1

    -- Persist before encryption
    saveState()

    local counter = state.sent

    local nonce = makeNonce(
        ID,PEER,counter
    )

    local ciphertext,tag = aead.encrypt(
        key,
        nonce,
        textutils.serialize(data),
        context(ID,PEER)
    )

    return {
        version = VERSION,
        sender = ID,
        recipient = PEER,
        counter = counter,
        ciphertext = ciphertext,
        tag = tag
    }

end

-- Authenticate incoming message

function M.decrypt(sender,packet)

    ensureState()

    if sender ~= PEER
    or type(packet) ~= "table"
    or packet.version ~= VERSION
    or packet.sender ~= PEER
    or packet.recipient ~= ID
    or not validCounter(packet.counter)
    or packet.counter == 0
    or type(packet.ciphertext) ~= "string"
    or #packet.ciphertext > 16384
    or type(packet.tag) ~= "string"
    or #packet.tag ~= 16 then

        return nil,"Invalid packet"

    end

    if packet.counter <= state.received then
        return nil,"Replay rejected"
    end

    local nonce = makeNonce(
        PEER,ID,packet.counter
    )

    local ok,plaintext = pcall(
        aead.decrypt,
        key,
        nonce,
        packet.tag,
        packet.ciphertext,
        context(PEER,ID)
    )

    if not ok or not plaintext then
        return nil,"Authentication failed"
    end

    local data = textutils.unserialize(
        plaintext
    )

    if type(data) ~= "table" then
        return nil,"Invalid payload"
    end

    -- Persist before delivering payload

    state.received = packet.counter
    saveState()

    return data

end

-- Wireless communication

function M.send(data)

    local packet = M.encrypt(data)

    return rednet.send(
        PEER,
        packet,
        PROTOCOL
    )

end

function M.receive(timeout)

    local deadline

    if timeout then
        deadline = os.clock()+timeout
    end

    while true do

        local remaining

        if deadline then

            remaining = deadline-os.clock()

            if remaining <= 0 then
                return nil,"Timeout"
            end

        end

        local sender,packet = rednet.receive(
            PROTOCOL,
            remaining
        )

        if not sender then
            return nil,"Timeout"
        end

        local data = M.decrypt(sender,packet)

        if data then
            return data
        end

    end

end

function M.getStatus()

    ensureState()

    return {
        version = VERSION,
        computer = ID,
        peer = PEER,
        sent = state.sent,
        received = state.received
    }

end

function M.getVersion()
    return VERSION
end

return M