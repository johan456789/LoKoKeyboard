--[[--
Answers phone-initiated discovery probes.

A phone that cannot reach its saved address broadcasts
  {"lokokb":1,"c":<16 random bytes>,"p":HMAC(s,"lokokb-probe-v1"..c)[1..16]}
where s is the per-pair secret given to that phone over mutual TLS at pairing.
The reader answers by unicast with
  {"lokokb":1,"r":HMAC(s,"lokokb-answer-v1"..c)[1..16]}
only when p matches a paired phone's secret. Anyone else gets no answer.

An answer is only a hint about where the reader is. The phone still has to
complete a pinned mutual-TLS connection before it trusts or saves the address.

Challenges seen in the last SEEN_TTL seconds are not answered again. This only
suppresses duplicates while entries are kept; it is not replay protection.
]]
local Discovery = {}
Discovery.__index = Discovery

Discovery.SEEN_TTL = 600
Discovery.MAX_SEEN = 256

--- opts: now(), hmac(key, data), equal(a, b), b64url_encode, b64url_decode, json {encode, decode}
function Discovery.new(opts)
    local self = setmetatable({}, Discovery)
    for k, v in pairs(opts) do self[k] = v end
    self.seen = {}
    self.seen_count = 0
    return self
end

function Discovery:prune()
    local now = self.now()
    for c, t in pairs(self.seen) do
        if now - t > Discovery.SEEN_TTL then
            self.seen[c] = nil
            self.seen_count = self.seen_count - 1
        end
    end
end

--- data: the datagram. secrets: list of per-pair secrets (raw bytes).
--- Returns the answer datagram or nil.
function Discovery:answer(data, secrets)
    if type(data) ~= "string" or #data > 256 then return nil end
    local ok, msg = pcall(self.json.decode, data)
    if not ok or type(msg) ~= "table" or msg.lokokb ~= 1 then return nil end
    local c = self.b64url_decode(msg.c)
    local p = self.b64url_decode(msg.p)
    if not c or #c ~= 16 or not p or #p ~= 16 then return nil end
    self:prune()
    if self.seen[c] then return nil end
    for _, s in ipairs(secrets) do
        if self.equal(self.hmac(s, "lokokb-probe-v1" .. c):sub(1, 16), p) then
            if self.seen_count < Discovery.MAX_SEEN then
                self.seen[c] = self.now()
                self.seen_count = self.seen_count + 1
            end
            local r = self.hmac(s, "lokokb-answer-v1" .. c):sub(1, 16)
            return self.json.encode({ lokokb = 1, r = self.b64url_encode(r) })
        end
    end
    return nil
end

return Discovery
