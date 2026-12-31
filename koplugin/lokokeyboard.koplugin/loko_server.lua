--[[--
Non-blocking TLS listener for LoKoKeyboard, stepped from the UI loop.

Every connection must present a client certificate. The peer is identified by
the SHA-256 of its certificate's DER encoding and authorized before any request
byte is read. Each connection carries one JSON request line and one reply line.

The same port also receives discovery probes over UDP; they are answered only
when the handler recognizes them.
]]
local socket = require("socket")
local ssl = require("ssl")

local Server = {}
Server.__index = Server

Server.MAX_REQUEST = 64 * 1024
Server.MAX_CONNECTIONS = 3
Server.IO_TIMEOUT = 5
Server.HANDSHAKE_TIMEOUT = 3
Server.CHUNK = 4096

--- opts: port, firewall, key_path, cert_path, now(),
---   authorize(fp) -> bool: may this peer send a request at all?
---   handle(conn, fp, request) -> reply table, or "hold" to answer later with reply()
---   probe(data, ip, port) -> datagram string or nil
---   closed(conn): a connection went away before its exchange finished
function Server.new(opts)
    local self = setmetatable({}, Server)
    for k, v in pairs(opts) do self[k] = v end
    self.conns = {}
    return self
end

function Server:start()
    if self.tcp then return true end
    local ctx, err = ssl.newcontext{
        mode = "server",
        protocol = "any",
        key = self.key_path,
        certificate = self.cert_path,
        verify = { "peer", "fail_if_no_peer_cert" },
        -- Peers use self-signed certificates: skip chain validation and
        -- authorize by exact fingerprint instead.
        verifyext = { "lsec_continue" },
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
    }
    if not ctx then return nil, err end
    local tcp, terr = socket.bind("*", self.port)
    if not tcp then return nil, terr end
    tcp:settimeout(0)
    local udp = socket.udp()
    udp:settimeout(0)
    local ok, uerr = udp:setsockname("*", self.port)
    if not ok then
        tcp:close()
        return nil, uerr
    end
    self.ctx, self.tcp, self.udp = ctx, tcp, udp
    self.firewall:open()
    return true
end

function Server:running()
    return self.tcp ~= nil
end

--- True while some connection has not finished its exchange.
function Server:busy()
    return next(self.conns) ~= nil
end

function Server:stop()
    -- Handlers run inside step(); stopping then would pull sockets out from
    -- under it, so finish the step first.
    if self.in_step then
        self.stop_requested = true
        return
    end
    self.stop_requested = nil
    for conn in pairs(self.conns) do
        self:close(conn)
    end
    if self.tcp then self.tcp:close() end
    if self.udp then self.udp:close() end
    self.tcp, self.udp, self.ctx = nil, nil, nil
    self.firewall:close()
    self.draining = nil
end

function Server:close(conn)
    if not self.conns[conn] then return end
    self.conns[conn] = nil
    pcall(conn.sock.close, conn.sock)
    if conn.state ~= "closing" and self.closed then
        self.closed(conn)
    end
end

--- Closes every connection from this peer (used on revocation).
function Server:drop_peer(fp)
    for conn in pairs(self.conns) do
        if conn.fp == fp then
            conn.state = "closing"
            self:close(conn)
        end
    end
end

--- Answers a connection, held or not. With keep, the connection then waits
--- for one more request line instead of closing.
function Server:reply(conn, reply, keep)
    if not self.conns[conn] then return false end
    conn.keep = keep
    local rapidjson = require("rapidjson")
    conn.out = rapidjson.encode(reply) .. "\n"
    conn.sent = 0
    conn.state = "write"
    conn.deadline = self.now() + self.IO_TIMEOUT
    return true
end

local function count(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

function Server:accept()
    while true do
        local c = self.tcp:accept()
        if not c then return end
        if count(self.conns) >= self.MAX_CONNECTIONS then
            c:close()
        else
            c:settimeout(0)
            local s = ssl.wrap(c, self.ctx)
            if s then
                s:settimeout(0)
                self.conns[{ sock = s, state = "handshake", buf = "", deadline = self.now() + self.HANDSHAKE_TIMEOUT }] = true
            else
                c:close()
            end
        end
    end
end

function Server:step_conn(conn)
    local s = conn.sock
    if conn.state == "handshake" then
        local ok, err = s:dohandshake()
        if ok then
            local cert = s:getpeercertificate()
            local fp = cert and cert:digest("sha256")
            fp = fp and fp:lower()
            -- Authorize before reading anything from the peer.
            if not fp or not self.authorize(fp) then
                return self:close(conn)
            end
            conn.fp = fp
            conn.state = "read"
            conn.deadline = self.now() + self.IO_TIMEOUT
        elseif err ~= "wantread" and err ~= "wantwrite" then
            return self:close(conn)
        end
    end
    if conn.state == "read" then
        -- Bounded reads: never more than CHUNK bytes per call, and the buffer
        -- never grows past MAX_REQUEST before a newline appears.
        local want = math.min(self.CHUNK, self.MAX_REQUEST + 1 - #conn.buf)
        local data, err, partial = s:receive(want)
        data = data or partial
        if data and #data > 0 then
            conn.buf = conn.buf .. data
        elseif err ~= "wantread" and err ~= "timeout" and err ~= "wantwrite" then
            return self:close(conn)
        end
        local nl = conn.buf:find("\n", 1, true)
        if not nl then
            if #conn.buf > self.MAX_REQUEST then
                return self:close(conn)
            end
        else
            if nl > self.MAX_REQUEST + 1 then
                return self:close(conn)
            end
            local line = conn.buf:sub(1, nl - 1)
            -- One request per exchange: anything after the newline is dropped.
            conn.buf = ""
            local rapidjson = require("rapidjson")
            local ok, req = pcall(rapidjson.decode, line)
            if not ok or type(req) ~= "table" then
                return self:reply(conn, { ok = false, error = "bad_request" })
            end
            local hok, reply = pcall(self.handle, conn, conn.fp, req)
            if not hok then
                require("logger").warn("LoKoKeyboard: request failed:", reply)
                reply = { ok = false, error = "internal" }
            end
            if reply == "hold" then
                conn.state = "held"
                conn.deadline = nil
            elseif reply then
                self:reply(conn, reply)
            else
                self:close(conn)
            end
        end
    elseif conn.state == "held" then
        -- The phone sends nothing more; any readable event means it went away.
        local data, err = s:receive(1)
        if data or (err ~= "wantread" and err ~= "timeout" and err ~= "wantwrite") then
            return self:close(conn)
        end
    end
    if conn.state == "write" then
        local last, err, partial_last = s:send(conn.out, conn.sent + 1)
        conn.sent = last or partial_last or conn.sent
        if conn.sent >= #conn.out then
            if conn.keep then
                conn.keep = nil
                conn.state = "read"
                conn.buf = ""
                conn.deadline = self.now() + self.IO_TIMEOUT
                if self.awaiting then self.awaiting(conn) end
                return
            end
            conn.state = "closing"
            return self:close(conn)
        elseif err and err ~= "wantwrite" and err ~= "wantread" and err ~= "timeout" then
            return self:close(conn)
        end
    end
    if conn.deadline and self.now() > conn.deadline and self.conns[conn] then
        conn.state = "closing"
        self:close(conn)
    end
end

function Server:step()
    if not self.tcp then return end
    self.in_step = true
    local ok, err = pcall(self.step_all, self)
    self.in_step = false
    if not ok then
        require("logger").warn("LoKoKeyboard: step failed:", err)
    end
    if self.stop_requested then
        self:stop()
    end
end

function Server:step_all()
    -- While draining, finish open exchanges but take no new connections or probes.
    if not self.draining then
        self:accept()
    end
    for conn in pairs(self.conns) do
        self:step_conn(conn)
    end
    if self.draining then return end
    for _ = 1, 8 do
        local data, ip, port = self.udp:receivefrom(512)
        if not data then break end
        local answer = self.probe and self.probe(data, ip, port)
        if answer then
            self.udp:sendto(answer, ip, port)
        end
    end
end

--- True while a held connection is still open.
function Server:alive(conn)
    return self.conns[conn] ~= nil
end

return Server
