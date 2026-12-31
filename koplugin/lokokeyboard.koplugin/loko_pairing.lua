--[[--
One pairing session: a single-use token shown as a QR code, then at most one
pending approval bound to the connection that spent the token.

The token and the approval have separate lifetimes. The token expires after
TOKEN_TTL or on its first use, whatever the outcome. The approval lives until
the user decides, the connection closes, APPROVAL_TTL passes or the page closes.
]]
local Pairing = {}
Pairing.__index = Pairing

Pairing.TOKEN_TTL = 120
Pairing.APPROVAL_TTL = 120
Pairing.MAX_FAILURES = 5

--- opts: random(n), now(), code(token, reader_fp, phone_fp), equal(a, b)
function Pairing.new(opts)
    local self = setmetatable({}, Pairing)
    self.random = opts.random
    self.now = opts.now
    self.code_fn = opts.code
    self.equal = opts.equal
    self.token = self.random(16)
    self.expires_at = self.now() + Pairing.TOKEN_TTL
    self.failures = 0
    self.state = "waiting" -- waiting | pending | done
    return self
end

--- Seconds left on the token, 0 once it can no longer be used.
function Pairing:remaining()
    if self.state ~= "waiting" then return 0 end
    return math.max(0, math.floor(self.expires_at - self.now() + 0.5))
end

function Pairing:accepting()
    return self.state == "waiting" and self.now() < self.expires_at
end

--- A phone presented `token` and its fresh `nonce`. Returns the pending
--- approval or nil, reason. reader_fp and phone_fp are raw 32-byte digests;
--- conn is the live connection the approval is bound to.
function Pairing:offer(token, nonce, phone_fp, phone_name, reader_fp, conn)
    if self.state ~= "waiting" then
        return nil, "used"
    end
    if self.now() >= self.expires_at then
        self.state = "done"
        return nil, "expired"
    end
    if not self.equal(token, self.token) then
        self.failures = self.failures + 1
        if self.failures >= Pairing.MAX_FAILURES then
            self.state = "done"
        end
        return nil, "invalid"
    end
    -- The token is spent now, whatever the user decides.
    self.state = "pending"
    self.token = nil
    self.pending = {
        phone_fp = phone_fp,
        name = phone_name,
        code = self.code_fn(token, nonce, reader_fp, phone_fp),
        conn = conn,
        deadline = self.now() + Pairing.APPROVAL_TTL,
    }
    return self.pending
end

--- Ends the pending approval. Returns it, or nil if none (or it timed out).
function Pairing:resolve()
    local p = self.pending
    self.pending = nil
    self.state = "done"
    return p
end

function Pairing:approval_expired()
    return self.pending ~= nil and self.now() >= self.pending.deadline
end

--- Called when the page closes: nothing can pair after this.
function Pairing:cancel()
    local p = self.pending
    self.pending = nil
    self.token = nil
    self.state = "done"
    return p
end

return Pairing
