--[[--
Request handling: who may connect, what each request does, and the pairing
approval. Independent of the UI and the network so it can be tested.

Requests (one JSON object per line):
  {"op":"pair","token":<b64url>,"nonce":<b64url 16 bytes>,"name":<phone name>}
      only while pairing; held until Allow/Deny. After Allow the reply carries
      the per-pair secret and the same connection must answer
  {"op":"confirm"}                   before the phone is stored (two-phase).
  {"op":"hello"}                     -> {ok, name, field}
  {"op":"text","text":<s>[,"session":<id>]} -> {ok, session} or {ok=false,error}
  {"op":"unpair"}                    -> {ok}
Every op but pair and confirm requires a paired certificate. Text is only
inserted, never treated as a key press.
]]
local Receiver = {}
Receiver.__index = Receiver

Receiver.MAX_TEXT = 4096
Receiver.MAX_NAME = 40

--- opts: store, fields, identity, reader_fp (lowercase hex), reader_name, now(),
---   ui = { pending(p), paired(name), cancelled(), failed(), changed() }
function Receiver.new(opts)
    local self = setmetatable({}, Receiver)
    for k, v in pairs(opts) do self[k] = v end
    return self
end

function Receiver:set_server(server)
    self.server = server
end

function Receiver:start_pairing(Pairing)
    self:cancel_pairing()
    local id = self.identity
    self.pairing = Pairing.new{
        random = id.random,
        now = self.now,
        equal = id.equal,
        code = id.pairing_code,
    }
    return self.pairing
end

--- True while a pairing session needs the receiver.
function Receiver:pairing_active()
    return (self.pairing ~= nil and self.pairing.state ~= "done") or self.confirming ~= nil
end

--- The page closed: nothing can pair after this, and a pending phone is denied.
function Receiver:cancel_pairing()
    local p = self.pairing and self.pairing:cancel()
    self.pairing = nil
    if p and self.server then
        self.server:reply(p.conn, { ok = false, error = "denied" })
    end
    local c = self.confirming
    self.confirming = nil
    if c and self.server then
        self.server:close(c.conn)
    end
end

function Receiver:authorize(fp)
    if self.store:get(fp) then return true end
    return self.pairing ~= nil and self.pairing:accepting()
end

local function clean_name(name)
    if type(name) ~= "string" then return "Phone" end
    name = name:gsub("[%c]", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" then return "Phone" end
    if #name > Receiver.MAX_NAME then
        -- Cut on a UTF-8 character boundary.
        local cut = Receiver.MAX_NAME
        while cut > 0 do
            local b = name:byte(cut + 1)
            if not b or b < 0x80 or b >= 0xC0 then break end
            cut = cut - 1
        end
        name = name:sub(1, cut)
    end
    return name
end
Receiver.clean_name = clean_name

function Receiver:handle(conn, fp, req)
    local id = self.identity
    if req.op == "pair" then
        if not self.pairing then
            return { ok = false, error = "not_pairing" }
        end
        local token = id.b64url_decode(req.token)
        local nonce = id.b64url_decode(req.nonce)
        if not token or not nonce or #nonce ~= 16 then
            return { ok = false, error = "invalid" }
        end
        local pending, reason = self.pairing:offer(token, nonce, id.hex_to_bin(fp), clean_name(req.name),
            id.hex_to_bin(self.reader_fp), conn)
        if not pending then
            return { ok = false, error = reason }
        end
        pending.fp = fp
        self.ui.pending(pending)
        return "hold"
    elseif req.op == "confirm" then
        local c = self.confirming
        if not c or c.conn ~= conn or c.fp ~= fp then
            return { ok = false, error = "bad_request" }
        end
        self.confirming = nil
        self.store:add(c.fp, c.name, c.secret, os.time())
        self.ui.paired(c.name)
        return { ok = true }
    end

    if not self.store:get(fp) then
        return { ok = false, error = "not_paired" }
    end
    if req.op == "hello" then
        return { ok = true, name = self.reader_name, field = self.fields.any_open() }
    elseif req.op == "text" then
        if type(req.text) ~= "string" or req.text == "" then
            return { ok = false, error = "bad_request" }
        end
        if #req.text > Receiver.MAX_TEXT then
            return { ok = false, error = "too_long" }
        end
        if req.session ~= nil and type(req.session) ~= "string" then
            return { ok = false, error = "bad_request" }
        end
        -- Focus and session are checked now, at insertion; nothing is queued.
        local session, err = self.fields.insert(req.text, req.session)
        if not session then
            return { ok = false, error = err }
        end
        self.store:touch(fp, self.now())
        return { ok = true, session = session }
    elseif req.op == "unpair" then
        self.store:remove(fp)
        self.ui.changed()
        return { ok = true }
    end
    return { ok = false, error = "bad_request" }
end

--- Allow on the reader. Sends the secret and waits for the phone's confirm.
--- Returns false if the phone already went away.
function Receiver:approve()
    local p = self.pairing and self.pairing:resolve()
    if not p or not self.server:alive(p.conn) then
        return false
    end
    local secret = self.identity.b64url_encode(self.identity.random(32))
    self.confirming = { conn = p.conn, fp = p.fp, name = p.name, secret = secret }
    self.server:reply(p.conn, { ok = true, name = self.reader_name, secret = secret }, true)
    return true
end

function Receiver:deny()
    local p = self.pairing and self.pairing:resolve()
    if p then
        self.server:reply(p.conn, { ok = false, error = "denied" })
    end
end

--- A connection closed before its exchange finished.
function Receiver:closed(conn)
    local p = self.pairing and self.pairing.pending
    if p and p.conn == conn then
        self.pairing:resolve()
        self.ui.cancelled()
    end
    local c = self.confirming
    if c and c.conn == conn then
        self.confirming = nil
        self.ui.failed()
    end
end

--- Called on every tick.
function Receiver:tick()
    if self.pairing and self.pairing:approval_expired() then
        self:deny()
        self.ui.cancelled()
    end
end

--- Revokes a phone on the reader: forget it and close its connections.
function Receiver:revoke(fp)
    self.store:remove(fp)
    if self.server then self.server:drop_peer(fp) end
    self.ui.changed()
end

--- Secrets of every paired phone, for discovery.
function Receiver:secrets()
    local list = {}
    for _, p in pairs(self.store:phones()) do
        local s = p.secret and self.identity.b64url_decode(p.secret)
        if s then table.insert(list, s) end
    end
    return list
end

return Receiver
