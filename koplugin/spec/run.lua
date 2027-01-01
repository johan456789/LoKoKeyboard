--[[
Unit tests for lokokeyboard.koplugin. Run with KOReader's LuaJIT, from the
KOReader directory, so LuaSec, rapidjson and libcrypto resolve:

  cd <koreader> && ./luajit <repo>/koplugin/spec/run.lua

The UI, the field tracking and the network are covered by the emulator walk
described in LOKO.md.
]]
local spec_dir = arg[0]:match("^(.*)/[^/]*$")
local plugin = spec_dir .. "/../lokokeyboard.koplugin/"
package.path = plugin .. "?.lua;common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;" .. package.cpath
require("ffi/loadlib")

local identity = require("loko_identity")
local Pairing = require("loko_pairing")
local Discovery = require("loko_discovery")
local Receiver = require("loko_receiver")
local rapidjson = require("rapidjson")

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL " .. name .. "\n  " .. tostring(err))
    end
end
local function eq(a, b, what)
    if a ~= b then error((what or "value") .. ": expected " .. tostring(b) .. ", got " .. tostring(a), 2) end
end

local clock = 1000
local function now() return clock end

---------------------------------------------------------------- identity

test("generated certificate fingerprint is the SHA-256 of its DER", function()
    local key, cert = identity.generate("LoKoKeyboard test")
    assert(key:find("PRIVATE KEY"), "key PEM")
    local x = require("ssl").loadcertificate(cert)
    local der = require("mime").unb64(cert:gsub("%-%-%-%-%-[^\n]*%-%-%-%-%-", ""):gsub("%s", ""))
    local hex = identity.sha256(der):gsub(".", function(c) return string.format("%02x", c:byte()) end)
    eq(x:digest("sha256"):lower(), hex, "fingerprint")
end)

-- DER of the secp384r1 OID in a SubjectPublicKeyInfo.
local OID_SECP384R1 = "\x06\x05\x2b\x81\x04\x00\x22"
local function pem_der(pem)
    return require("mime").unb64(pem:gsub("%-%-%-%-%-[^\n]*%-%-%-%-%-", ""):gsub("%s", ""))
end

test("new reader identities are ECDSA P-384 signed with SHA-384", function()
    local key, cert = identity.generate("LoKoKeyboard test")
    local x = require("ssl").loadcertificate(cert)
    local pub, kind, bits = x:pubkey()
    eq(kind, "EC", "key type")
    eq(bits, 384, "key size")
    local spki = pem_der(pub)
    assert(spki:find(OID_SECP384R1, 1, true), "public key names secp384r1")
    eq(x:getsignaturename(), "ecdsa-with-SHA384", "certificate signature")
    -- The key and certificate load together as a TLS server identity.
    local kf, cf = os.tmpname(), os.tmpname()
    local f = io.open(kf, "wb"); f:write(key); f:close()
    f = io.open(cf, "wb"); f:write(cert); f:close()
    local ctx, err = require("ssl").newcontext({ mode = "server", protocol = "any", key = kf, certificate = cf })
    os.remove(kf); os.remove(cf)
    assert(ctx, "server context: " .. tostring(err))
end)

test("the reader reuses its identity after restart", function()
    local Store = require("loko_store")
    local dir = os.tmpname()
    os.remove(dir)
    local settings = { open = function() return { readSetting = function(_, _, d) return d end } end }
    local store = Store.new(dir, settings)
    local first = store:ensure_identity(function() return identity.generate("test") end)
    local reopened = Store.new(dir, settings)
    eq(reopened:ensure_identity(function() error("unexpected regeneration") end), first, "saved certificate")
    os.remove(store:key_path()); os.remove(store:cert_path()); os.remove(dir)
end)

test("pairing code depends on every input", function()
    local t, n, k, p = ("t"):rep(16), ("n"):rep(16), ("k"):rep(32), ("p"):rep(32)
    local base = identity.pairing_code(t, n, k, p)
    assert(base:match("^%d%d%d%d%d%d$"), "six digits")
    -- Known answer, computed independently with Python's hmac module; the app
    -- must produce the same digits.
    eq(base, "770869", "known answer")
    local changed = 0
    for _, args in ipairs{ { ("T"):rep(16), n, k, p }, { t, ("N"):rep(16), k, p }, { t, n, ("K"):rep(32), p }, { t, n, k, ("P"):rep(32) } } do
        if identity.pairing_code(unpack(args)) ~= base then changed = changed + 1 end
    end
    eq(changed, 4, "inputs that change the code")
end)

test("b64url round trip and rejection of other alphabets", function()
    local s = identity.random(32)
    eq(identity.b64url_decode(identity.b64url_encode(s)), s)
    eq(identity.b64url_decode("ab+/"), nil)
    eq(identity.b64url_decode(nil), nil)
end)

test("constant-time equal", function()
    assert(identity.equal("", ""))
    assert(not identity.equal("a\0b", "a\0c"))
    assert(identity.equal("abc", "abc"))
    assert(not identity.equal("abc", "abd"))
    assert(not identity.equal("abc", "ab"))
    assert(not identity.equal(nil, "ab"))
end)

---------------------------------------------------------------- pairing

local function new_pairing()
    return Pairing.new{ random = identity.random, now = now, equal = identity.equal, code = identity.pairing_code }
end

test("token is single use, even after a deny", function()
    local p = new_pairing()
    local token = p.token
    local pending = p:offer(token, ("n"):rep(16), ("p"):rep(32), "Pixel 8", ("k"):rep(32), {})
    assert(pending, "first use")
    p:resolve()
    local again, reason = p:offer(token, ("n"):rep(16), ("p"):rep(32), "Pixel 8", ("k"):rep(32), {})
    eq(again, nil); eq(reason, "used")
end)

test("token expires", function()
    local p = new_pairing()
    clock = clock + Pairing.TOKEN_TTL
    local r, reason = p:offer(p.token, ("n"):rep(16), ("p"):rep(32), "x", ("k"):rep(32), {})
    eq(r, nil); eq(reason, "expired")
    assert(not p:accepting())
end)

test("wrong tokens end the session after the limit", function()
    local p = new_pairing()
    for _ = 1, Pairing.MAX_FAILURES do
        eq(select(2, p:offer(("x"):rep(16), ("n"):rep(16), ("p"):rep(32), "x", ("k"):rep(32), {})), "invalid")
    end
    eq(select(2, p:offer(p.token, ("n"):rep(16), ("p"):rep(32), "x", ("k"):rep(32), {})), "used")
end)

test("approval outlives the token and has its own deadline", function()
    local p = new_pairing()
    assert(p:offer(p.token, ("n"):rep(16), ("p"):rep(32), "x", ("k"):rep(32), {}))
    clock = clock + Pairing.TOKEN_TTL - 1
    assert(not p:approval_expired(), "still pending after the token's lifetime started counting")
    clock = clock + Pairing.APPROVAL_TTL
    assert(p:approval_expired())
end)

---------------------------------------------------------------- discovery

local function new_discovery()
    return Discovery.new{ now = now, hmac = identity.hmac_sha256, equal = identity.equal,
        b64url_encode = identity.b64url_encode, b64url_decode = identity.b64url_decode, json = rapidjson }
end
local function probe(secret, c)
    c = c or identity.random(16)
    local p = identity.hmac_sha256(secret, "lokokb-probe-v1" .. c):sub(1, 16)
    return rapidjson.encode({ lokokb = 1, c = identity.b64url_encode(c), p = identity.b64url_encode(p) }), c
end

test("probe from a paired phone gets the matching answer", function()
    local d, s = new_discovery(), identity.random(32)
    local msg, c = probe(s)
    local a = rapidjson.decode(d:answer(msg, { identity.random(32), s }))
    eq(a.r, identity.b64url_encode(identity.hmac_sha256(s, "lokokb-answer-v1" .. c):sub(1, 16)))
end)

test("unknown or revoked secret gets no answer", function()
    local d = new_discovery()
    eq(d:answer(probe(identity.random(32)), { identity.random(32) }), nil)
    local s = identity.random(32)
    local msg = probe(s)
    eq(d:answer(msg, {}), nil, "after revocation")
end)

test("a repeated challenge is suppressed while remembered", function()
    local d, s = new_discovery(), identity.random(32)
    local msg = probe(s)
    assert(d:answer(msg, { s }))
    eq(d:answer(msg, { s }), nil)
    clock = clock + Discovery.SEEN_TTL + 1
    assert(d:answer(msg, { s }), "forgotten after SEEN_TTL: suppression, not replay protection")
end)

test("malformed probes are ignored", function()
    local d = new_discovery()
    for _, m in ipairs{ "", "{", "[]", '{"lokokb":2}', '{"lokokb":1,"c":"x","p":"y"}', ("a"):rep(300) } do
        eq(d:answer(m, { identity.random(32) }), nil, m)
    end
end)

---------------------------------------------------------------- receiver

local function fake_store()
    local phones = {}
    return {
        phones = function() return phones end,
        get = function(_, fp) return fp and phones[fp] end,
        add = function(_, fp, name, secret) phones[fp] = { name = name, secret = secret } end,
        remove = function(_, fp) phones[fp] = nil end,
        touch = function() end,
        has_phones = function() return next(phones) ~= nil end,
    }
end
local function fake_server()
    local s = { replies = {}, alive_set = {}, closed = {} }
    function s:reply(conn, r, keep) table.insert(self.replies, { conn = conn, r = r, keep = keep }) end
    function s:alive(conn) return self.alive_set[conn] end
    function s:close(conn) self.closed[conn] = true end
    function s:drop_peer(fp) self.dropped = fp end
    return s
end
local PFP = ("ab"):rep(32)
local KFP = ("cd"):rep(32)
local function new_receiver(field_result)
    local events = {}
    local fields = {
        any_open = function() return field_result ~= nil end,
        insert = function(_text, session)
            if not field_result then return nil, "no_field" end
            if session and session ~= field_result then return nil, "field_changed" end
            return field_result
        end,
    }
    local r = Receiver.new{
        store = fake_store(), fields = fields, identity = identity, reader_fp = KFP,
        reader_name = "Kindle", now = now,
        ui = setmetatable({}, { __index = function(_, k) return function() table.insert(events, k) end end }),
    }
    r:set_server(fake_server())
    return r, events
end
local function pair_req(r, nonce)
    return { op = "pair", token = identity.b64url_encode(r.pairing.token), nonce = identity.b64url_encode(nonce or identity.random(16)), name = "Pixel 8" }
end

test("only paired phones, or any phone while pairing accepts, may connect", function()
    local r = new_receiver()
    assert(not r:authorize(PFP))
    r:start_pairing(Pairing)
    assert(r:authorize(PFP))
    r:cancel_pairing()
    assert(not r:authorize(PFP))
end)

test("Allow sends the secret but stores the phone only on confirm", function()
    local r, events = new_receiver()
    r:start_pairing(Pairing)
    local conn = {}
    r.server.alive_set[conn] = true
    eq(r:handle(conn, PFP, pair_req(r)), "hold")
    assert(r:approve())
    local sent = r.server.replies[1]
    eq(sent.r.ok, true); eq(sent.keep, true)
    assert(sent.r.secret, "secret sent")
    eq(r.store:get(PFP), nil, "not stored before confirm")
    assert(r:pairing_active(), "receiver stays up until the confirm")
    eq(r:handle(conn, PFP, { op = "confirm" }).ok, true)
    eq(r.store:get(PFP).secret, sent.r.secret)
    assert(not r:pairing_active())
    eq(events[#events], "paired")
end)

test("confirm from another connection or phone is refused", function()
    local r = new_receiver()
    r:start_pairing(Pairing)
    local conn = {}
    r.server.alive_set[conn] = true
    r:handle(conn, PFP, pair_req(r))
    r:approve()
    eq(r:handle({}, PFP, { op = "confirm" }).ok, false)
    eq(r:handle(conn, ("ee"):rep(32), { op = "confirm" }).ok, false)
    eq(r.store:get(PFP), nil)
end)

test("phone gone before confirm stores nothing", function()
    local r, events = new_receiver()
    r:start_pairing(Pairing)
    local conn = {}
    r.server.alive_set[conn] = true
    r:handle(conn, PFP, pair_req(r))
    r:approve()
    r:closed(conn)
    eq(r.store:get(PFP), nil)
    eq(events[#events], "failed")
end)

test("Allow after the phone disconnected stores nothing", function()
    local r = new_receiver()
    r:start_pairing(Pairing)
    local conn = {}
    r:handle(conn, PFP, pair_req(r))
    assert(not r:approve())
    eq(r.store:get(PFP), nil)
end)

test("Deny, page close and approval timeout answer denied", function()
    for _, how in ipairs{ "deny", "close", "timeout" } do
        local r = new_receiver()
        r:start_pairing(Pairing)
        local conn = {}
        r.server.alive_set[conn] = true
        r:handle(conn, PFP, pair_req(r))
        if how == "deny" then r:deny()
        elseif how == "close" then r:cancel_pairing()
        else clock = clock + Pairing.APPROVAL_TTL + 1; r:tick() end
        eq(r.server.replies[1].r.error, "denied", how)
        eq(r.store:get(PFP), nil, how)
        assert(not r:pairing_active(), how)
    end
end)

test("pair without a valid nonce is refused and does not spend the token", function()
    local r = new_receiver()
    r:start_pairing(Pairing)
    local req = pair_req(r)
    req.nonce = identity.b64url_encode(identity.random(8))
    eq(r:handle({}, PFP, req).error, "invalid")
    eq(r.pairing.state, "waiting")
end)

test("the code the reader shows matches the phone's computation", function()
    local r = new_receiver()
    r:start_pairing(Pairing)
    local token, nonce = r.pairing.token, identity.random(16)
    local pending
    r.ui.pending = function(p) pending = p end
    r:handle({}, PFP, pair_req(r, nonce))
    eq(pending.code, identity.pairing_code(token, nonce, identity.hex_to_bin(KFP), identity.hex_to_bin(PFP)))
end)

test("unpaired phones get not_paired for every op", function()
    local r = new_receiver("s1")
    for _, op in ipairs{ "hello", "text", "unpair" } do
        eq(r:handle({}, PFP, { op = op, text = "x" }).error, "not_paired", op)
    end
end)

test("text rules: size, empty, focus and session", function()
    local r = new_receiver("s1")
    r.store:add(PFP, "Pixel 8", "x")
    eq(r:handle({}, PFP, { op = "text", text = ("a"):rep(4097) }).error, "too_long")
    eq(r:handle({}, PFP, { op = "text", text = ("a"):rep(4096) }).ok, true)
    eq(r:handle({}, PFP, { op = "text", text = "" }).error, "bad_request")
    eq(r:handle({}, PFP, { op = "text", text = "a", session = 5 }).error, "bad_request")
    eq(r:handle({}, PFP, { op = "text", text = "a", session = "old" }).error, "field_changed")
    local r2 = new_receiver(nil)
    r2.store:add(PFP, "Pixel 8", "x")
    eq(r2:handle({}, PFP, { op = "text", text = "a" }).error, "no_field")
end)

test("unpair from the phone and revoke on the reader forget it", function()
    local r = new_receiver("s1")
    r.store:add(PFP, "Pixel 8", "x")
    eq(r:handle({}, PFP, { op = "unpair" }).ok, true)
    eq(r.store:get(PFP), nil)
    r.store:add(PFP, "Pixel 8", "x")
    r:revoke(PFP)
    eq(r.store:get(PFP), nil)
    eq(r.server.dropped, PFP)
    eq(#r:secrets(), 0)
end)

test("phone names are cleaned and cut on a character boundary", function()
    eq(Receiver.clean_name(nil), "Phone")
    eq(Receiver.clean_name("  \n "), "Phone")
    eq(Receiver.clean_name("Pixel\t8"), "Pixel 8")
    local long = ("é"):rep(30)
    local cut = Receiver.clean_name(long)
    assert(#cut <= Receiver.MAX_NAME and #cut % 2 == 0, "whole characters")
end)

-- MultiInputDialog sets focused during init, then calls unfocus/focus on switches.
local function multi_dialog(initial)
    local fields = dofile(plugin .. "loko_fields.lua")
    local stack = {}
    local input = {
        init = function(self) self.charlist = {} end,
        isTextEditable = function() return true end,
        addChars = function(self, text) table.insert(self.charlist, text) end,
        focus = function(self) self.focused = true end,
        unfocus = function(self) self.focused = false end,
    }
    fields.install(input, { _window_stack = stack, nextTick = function() end, setDirty = function() end })
    local function show(index)
        local dialog = {}
        for i = 1, 3 do
            dialog[i] = setmetatable({ parent = dialog, focused = i == index }, { __index = input })
            input.init(dialog[i])
        end
        table.insert(stack, { widget = dialog })
        return dialog
    end
    return fields, show(initial), input, show, stack
end

test("multi-field sends follow 1 -> 2 -> 3 -> 1 instead of sticking to the last field", function()
    local fields, dialog, input = multi_dialog(1)
    local current = 1
    eq(fields.target(), dialog[1])
    local session = assert(fields.insert("1"))
    for _, index in ipairs({ 2, 3, 1 }) do
        input.unfocus(dialog[current])
        input.focus(dialog[index])
        eq(fields.target(), dialog[index], "field " .. index)
        assert(fields.insert(tostring(index)))
        current = index
    end
    eq(table.concat(dialog[1].charlist), "11")
    eq(table.concat(dialog[2].charlist), "2")
    eq(table.concat(dialog[3].charlist), "3")
    local _, returned = fields.target()
    assert(returned ~= session, "returning to field 1 must invalidate its old session")
    input.focus(dialog[1])
    local _, refocused = fields.target()
    assert(refocused ~= returned, "focus without unfocus must start a new session")
    local result, reason = fields.insert("x", returned)
    eq(result, nil)
    eq(reason, "field_changed")
    eq(table.concat(dialog[1].charlist), "11")
end)

test("initial focus on field 2 is honored before the first switch", function()
    local fields, dialog = multi_dialog(2)
    eq(fields.target(), dialog[2])
end)

test("a covered dialog cannot steal focus even with a newer focus event", function()
    local fields, lower, input, show, stack = multi_dialog(1)
    local upper = show(2)
    input.focus(lower[1])
    eq(fields.target(), upper[2])
    table.remove(stack)
    eq(fields.target(), lower[1])
end)

test("v2026.03 string-only addChars inserts a lone newline without submitting", function()
    local fields = dofile(plugin .. "loko_fields.lua")
    local function submit() error("unexpected Enter") end
    local field = { charlist = {}, enter_callback = submit }
    function field:isTextEditable() return true end
    function field:addChars(chars)
        assert(type(chars) == "string", "Wrong chars value type (expected string)!")
        if self.enter_callback and chars == "\n" then return self.enter_callback() end
        for _, char in ipairs(require("util").splitToChars(chars)) do
            table.insert(self.charlist, char)
        end
    end
    fields.target = function() return field, "focused" end
    fields.UIManager = { setDirty = function() end }
    eq(fields.insert("你好\nworld"), "focused")
    eq(fields.insert("\n", "focused"), "focused")
    eq(table.concat(field.charlist), "你好\nworld\n")
    eq(field.enter_callback, submit)
    field.addChars = function() error("insertion failed") end
    assert(not pcall(fields.insert, "\n"))
    eq(field.enter_callback, submit)
end)

test("Exit cancels polling and closes the listener even while pairing", function()
    -- Load the plugin without starting KOReader's display or input drivers.
    local widget = { extend = function(_, t) return t end }
    local screen = { getWidth = function() return 600 end, getHeight = function() return 800 end,
        scaleBySize = function(_, n) return n end }
    local tick = function() end
    local canceled, stopped = false, false
    local ui = { unschedule = function(_, fn) canceled = fn == tick end }
    local function stub(name)
        if name == "ui/uimanager" then return ui end
        if name == "device" then return { screen = screen } end
        if name:match("^loko_") then return require(name) end
        return widget
    end
    local main = assert(loadfile(plugin .. "main.lua"))
    setfenv(main, setmetatable({ require = stub }, { __index = _G }))
    local keyboard = main()
    local service = keyboard._Service
    service.tick = tick
    service.receiver = { pairing_active = function() return true end }
    service.server = { stop = function() stopped = true end }
    keyboard:onExit()
    assert(canceled and stopped)
    -- A queued field change must not start the listener again.
    assert(not service.evaluate())
end)


local Firewall = require("loko_firewall")

test("non-Kindle receivers never invoke iptables", function()
    local fw = Firewall.new({ isKindle = function() return false end }, 53319, error)
    fw:open()
    fw:close()
end)

test("Kindle opens each rule once and removes only successful additions", function()
    local existing = "INPUT -p udp --dport 53319 -j ACCEPT"
    local failed_rule = "OUTPUT -p udp --sport 53319 -j ACCEPT"
    local active = { [existing] = true }
    local adds, deletes = 0, 0
    local function execute(cmd)
        assert(cmd:match(" 2>/dev/null$"))
        local op, rule = cmd:gsub(" 2>/dev/null$", ""):match("^iptables %-(%u) (.+)$")
        if op == "C" then return active[rule] and 0 or 1 end
        if op == "A" then
            assert(not active[rule])
            if rule == failed_rule then return 1 end
            active[rule] = true
            adds = adds + 1
        else
            assert(op == "D" and active[rule] and rule ~= existing)
            active[rule] = nil
            deletes = deletes + 1
        end
        return 0
    end
    local fw = Firewall.new({ isKindle = function() return true end }, 53319, execute)
    fw:open()
    fw:open()
    eq(adds, 2)
    assert(active["INPUT -p tcp --dport 53319 -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT"])
    assert(active["OUTPUT -p tcp --sport 53319 -m conntrack --ctstate ESTABLISHED -j ACCEPT"])
    fw:close()
    fw:close()
    eq(deletes, 2)
    assert(active[existing])
    active[existing] = nil
    existing, failed_rule = nil, nil
    fw:open()
    eq(adds, 6)
    fw:close()
    eq(deletes, 6)
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
