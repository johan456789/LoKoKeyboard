--[[--
Persistent state: the reader's identity files and the paired phones.

Everything lives in <settings>/lokokeyboard/. File modes are restricted where
the file system supports it; on a Kindle the settings live on the user-visible
FAT partition, where they are not, so anyone with the device or its USB
storage can read them. Phones are keyed by the lowercase hex SHA-256 of their
certificate's DER encoding.
]]
local Store = {}
Store.__index = Store

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function write_private(path, data)
    -- Create the file with no permissions for others before writing the key.
    local old = io.open(path, "rb")
    if old then old:close() end
    os.execute(string.format("umask 077 && : > '%s'", path:gsub("'", "'\\''")))
    local f = assert(io.open(path, "wb"))
    f:write(data)
    f:close()
end

--- dir: directory for the files. settings: a LuaSettings-like object (open(path)).
function Store.new(dir, LuaSettings)
    local self = setmetatable({ dir = dir }, Store)
    os.execute(string.format("mkdir -p '%s' && chmod 700 '%s'", dir:gsub("'", "'\\''"), dir:gsub("'", "'\\''")))
    self.settings = LuaSettings:open(dir .. "/lokokeyboard.lua")
    return self
end

function Store:key_path() return self.dir .. "/reader_key.pem" end
function Store:cert_path() return self.dir .. "/reader_cert.pem" end

--- Returns the certificate PEM, generating the identity on first use.
function Store:ensure_identity(generate)
    local cert = read_file(self:cert_path())
    if cert and read_file(self:key_path()) then
        return cert
    end
    local key_pem, cert_pem = generate()
    write_private(self:key_path(), key_pem)
    local f = assert(io.open(self:cert_path(), "wb"))
    f:write(cert_pem)
    f:close()
    return cert_pem
end

function Store:phones()
    return self.settings:readSetting("phones", {})
end

--- Phones sorted by pairing time, newest first: { {fp=, name=, paired_at=, last_used=}, ... }
function Store:phone_list()
    local list = {}
    for fp, p in pairs(self:phones()) do
        table.insert(list, { fp = fp, name = p.name, paired_at = p.paired_at, last_used = p.last_used })
    end
    table.sort(list, function(a, b) return (a.paired_at or 0) > (b.paired_at or 0) end)
    return list
end

function Store:has_phones()
    return next(self:phones()) ~= nil
end

function Store:get(fp)
    return fp and self:phones()[fp] or nil
end

function Store:add(fp, name, secret, now)
    local phones = self:phones()
    phones[fp] = { name = name, secret = secret, paired_at = now, last_used = nil }
    self.settings:saveSetting("phones", phones)
    self.settings:flush()
end

function Store:remove(fp)
    local phones = self:phones()
    if not phones[fp] then return false end
    phones[fp] = nil
    self.settings:saveSetting("phones", phones)
    self.settings:flush()
    return true
end

function Store:touch(fp, now)
    local p = self:phones()[fp]
    if not p then return end
    -- Day resolution is all the list shows; avoid rewriting the file on every send.
    if not p.last_used or now - p.last_used > 3600 then
        p.last_used = now
        self.settings:saveSetting("phones", self:phones())
        self.settings:flush()
    end
end

return Store
