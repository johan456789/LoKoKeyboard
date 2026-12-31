--[[--
LoKoKeyboard: type into KOReader's text fields from a paired phone.

Tools › LoKoKeyboard opens one page listing paired phones, with Pair a phone.
Nothing runs while no phone is paired, unless that page is pairing. With a
paired phone, a receiver runs only while an editable text field is open.
]]
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputText = require("ui/widget/inputtext")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local LuaSettings = require("luasettings")
local Notification = require("ui/widget/notification")
local OverlapGroup = require("ui/widget/overlapgroup")
local QRWidget = require("ui/widget/qrwidget")
local RightContainer = require("ui/widget/container/rightcontainer")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local rapidjson = require("rapidjson")
local socket = require("socket")
local _ = require("gettext")
local T = require("ffi/util").template
local Screen = Device.screen

local Discovery = require("loko_discovery")
local Fields = require("loko_fields")
local Pairing = require("loko_pairing")
local Receiver = require("loko_receiver")
local Server = require("loko_server")
local Store = require("loko_store")
local identity = require("loko_identity")

local PORT = 53319
local TICK = 0.15

local function reader_name()
    -- "KindlePaperWhite5" -> "Kindle Paperwhite 5". Other devices keep KOReader's name.
    local model = Device.model
    if not Device:isKindle() or not model then return "KOReader" end
    model = model:gsub("PaperWhite", "Paperwhite"):gsub("ColorSoft", "Colorsoft")
    return (model:gsub("(%l)(%u)", "%1 %2"):gsub("(%a)(%d)", "%1 %2"))
end

--- The address phones on the Wi-Fi network can reach. Sends no packet.
local function local_ip()
    local udp = socket.udp()
    if not udp then return nil end
    local ok = udp:setpeername("192.0.2.1", 9)
    local ip = ok and udp:getsockname()
    udp:close()
    if not ip or ip == "0.0.0.0" or ip:match("^127%.") then return nil end
    return ip
end

local function url_escape(s)
    return (s:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function format_day(t)
    return t and os.date("%d %b", t):gsub("^0", "") or nil
end

-- One service per KOReader run, shared by the file manager and reader instances.
local Service = {}

function Service.init()
    if Service.store then return end
    Service.store = Store.new(DataStorage:getSettingsDir() .. "/lokokeyboard", LuaSettings)
    local cert_pem = Service.store:ensure_identity(function() return identity.generate("LoKoKeyboard") end)
    local cert = require("ssl").loadcertificate(cert_pem)
    Service.reader_fp = cert:digest("sha256"):lower()
    Service.receiver = Receiver.new{
        store = Service.store,
        fields = Fields,
        identity = identity,
        reader_fp = Service.reader_fp,
        reader_name = reader_name(),
        now = socket.gettime,
        ui = {
            pending = function(p) Service.ui("pending", p) end,
            paired = function(name) Service.ui("paired", name) end,
            cancelled = function() Service.ui("cancelled") end,
            failed = function() Service.ui("failed") end,
            changed = function() Service.ui("changed") end,
        },
    }
    Service.discovery = Discovery.new{
        now = socket.gettime,
        hmac = identity.hmac_sha256,
        equal = identity.equal,
        b64url_encode = identity.b64url_encode,
        b64url_decode = identity.b64url_decode,
        json = rapidjson,
    }
    Service.server = Server.new{
        port = PORT,
        firewall = require("loko_firewall").new(Device, PORT),
        key_path = Service.store:key_path(),
        cert_path = Service.store:cert_path(),
        now = socket.gettime,
        authorize = function(fp) return Service.receiver:authorize(fp) end,
        handle = function(conn, fp, req) return Service.receiver:handle(conn, fp, req) end,
        closed = function(conn) Service.receiver:closed(conn) end,
        probe = function(data) return Service.discovery:answer(data, Service.receiver:secrets()) end,
    }
    Service.receiver:set_server(Service.server)
    Service.tick = function()
        Service.server:step()
        Service.receiver:tick()
        Service.evaluate()
        if Service.server:running() then
            UIManager:scheduleIn(TICK, Service.tick)
        end
    end
    Fields.install(InputText, UIManager, function()
        return (identity.random(4):gsub(".", function(c) return string.format("%02x", c:byte()) end))
    end)
    Fields.on_change(Service.evaluate)
end

--- Set by the page while it is shown.
Service.page = nil

function Service.ui(event, arg)
    if Service.page then
        Service.page:onServiceEvent(event, arg)
    end
    Service.evaluate()
end

--- Starts or stops the receiver to match what is needed right now.
function Service.evaluate()
    if Service.exiting then return false end
    local want = Service.receiver:pairing_active()
        or (Service.store:has_phones() and Fields.any_open())
    local server = Service.server
    if want then
        server.draining = nil
        if not server:running() then
            local ok, err = server:start()
            if not ok then
                logger.warn("LoKoKeyboard: cannot listen on port", PORT, err)
                return false
            end
            UIManager:scheduleIn(TICK, Service.tick)
        end
    elseif server:running() then
        -- Replies still being written (denied, the pairing secret, the final
        -- acknowledgement) are delivered first; the tick re-evaluates. Nothing
        -- new is accepted meanwhile, and every connection has a deadline.
        server.draining = true
        if not server:busy() then
            UIManager:unschedule(Service.tick)
            server:stop()
        end
    end
    return true
end

---------------------------------------------------------------- the page

local W, H = Screen:getWidth(), Screen:getHeight()
local pad = Screen:scaleBySize(16)

local function vspan(h) return VerticalSpan:new{ width = Screen:scaleBySize(h) } end

local function indent(w)
    return HorizontalGroup:new{ HorizontalSpan:new{ width = pad }, w }
end

local function text(t, opts)
    opts = opts or {}
    return TextBoxWidget:new{
        text = t,
        face = opts.face or Font:getFace("cfont", 20),
        width = opts.width or (W - 2 * pad),
        bold = opts.bold,
        alignment = opts.align or "left",
    }
end

local function rule()
    return indent(LineWidget:new{ dimen = Geom:new{ w = W - 2 * pad, h = Size.line.thin }, background = Blitbuffer.COLOR_GRAY })
end

local function centered(widget, h)
    return CenterContainer:new{ dimen = Geom:new{ w = W, h = h or widget:getSize().h }, widget }
end

local Page = InputContainer:extend{ covers_fullscreen = true, state = "list" }

function Page:init()
    Service.page = self
    self:build()
end

function Page:build()
    local content = VerticalGroup:new{ align = "left" }
    table.insert(content, TitleBar:new{
        width = W,
        fullscreen = true,
        title = _("LoKoKeyboard"),
        subtitle = self.state ~= "list" and _("Pair a phone") or nil,
        with_bottom_line = true,
        close_callback = function() self:onClose() end,
        show_parent = self,
    })
    for _, w in ipairs(self["content_" .. self.state](self)) do
        table.insert(content, w)
    end
    self[1] = FrameContainer:new{
        width = W, height = H, padding = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        content,
    }
end

function Page:refresh()
    self:build()
    UIManager:setDirty(self, "ui")
end

function Page:set_state(state)
    self.state = state
    self:refresh()
end

function Page:button(label, width, callback, bold)
    return Button:new{
        text = label,
        width = width,
        text_font_bold = bold,
        radius = Size.radius.button,
        callback = callback,
        show_parent = self,
    }
end

function Page:phone_row(p)
    local btn = self:button(_("Remove"), Screen:scaleBySize(110), function() self:confirm_remove(p) end)
    local sub = T(_("Paired %1"), format_day(p.paired_at) or "")
    if p.last_used then
        sub = sub .. " · " .. T(_("used %1"), format_day(p.last_used))
    end
    local left = VerticalGroup:new{
        align = "left",
        TextWidget:new{ text = p.name, face = Font:getFace("cfont", 22), bold = true, max_width = W - 3 * pad - btn:getSize().w },
        vspan(2),
        TextWidget:new{ text = sub, face = Font:getFace("cfont", 16), fgcolor = Blitbuffer.COLOR_DARK_GRAY },
    }
    local h = math.max(left:getSize().h, btn:getSize().h) + Screen:scaleBySize(20)
    return VerticalGroup:new{
        align = "left",
        OverlapGroup:new{
            dimen = Geom:new{ w = W, h = h },
            LeftContainer:new{ dimen = Geom:new{ w = W, h = h }, indent(left) },
            RightContainer:new{ dimen = Geom:new{ w = W - pad, h = h }, btn },
        },
        rule(),
    }
end

function Page:content_list()
    local c = {
        vspan(14),
        indent(TextWidget:new{ text = _("PAIRED PHONES"), face = Font:getFace("cfont", 17), fgcolor = Blitbuffer.COLOR_DARK_GRAY }),
        vspan(6),
        rule(),
    }
    local phones = Service.store:phone_list()
    if #phones == 0 then
        table.insert(c, vspan(24))
        table.insert(c, indent(text(_("No phones paired"))))
        table.insert(c, vspan(24))
        table.insert(c, rule())
    end
    for _, p in ipairs(phones) do
        table.insert(c, self:phone_row(p))
    end
    table.insert(c, vspan(18))
    table.insert(c, centered(self:button(_("Pair a phone"), math.floor(W * 0.7), function() self:start_pairing() end, true), Screen:scaleBySize(70)))
    return c
end

function Page:content_qr()
    local size = math.floor(math.min(W * 0.64, H * 0.45))
    return {
        vspan(16),
        indent(text(_("Step 1 of 2 · Scan"), { face = Font:getFace("cfont", 22), bold = true })),
        vspan(6),
        indent(text(_("Open LoKoKeyboard on your phone, tap Pair a reader and scan this code."))),
        vspan(14),
        centered(QRWidget:new{ text = self.qr_text, width = size, height = size }, size + Screen:scaleBySize(4)),
        vspan(10),
        indent(text(_("Works once · expires in 2 minutes"), { face = Font:getFace("cfont", 17), align = "center" })),
        vspan(18),
        centered(self:button(_("Cancel"), math.floor(W * 0.5), function() self:stop_pairing() end), Screen:scaleBySize(70)),
    }
end

function Page:content_expired()
    return {
        vspan(40),
        indent(text(_("This code has expired."), { align = "center" })),
        vspan(24),
        centered(HorizontalGroup:new{
            self:button(_("Cancel"), math.floor(W * 0.36), function() self:stop_pairing() end),
            HorizontalSpan:new{ width = pad * 2 },
            self:button(_("New code"), math.floor(W * 0.36), function() self:start_pairing() end, true),
        }, Screen:scaleBySize(60)),
    }
end

function Page:content_confirm()
    local p = self.pending
    return {
        vspan(16),
        indent(text(_("Step 2 of 2 · Confirm"), { face = Font:getFace("cfont", 22), bold = true })),
        vspan(40),
        indent(text(T(_("Pair with %1?"), p.name), { face = Font:getFace("cfont", 24), bold = true, align = "center" })),
        vspan(24),
        indent(text(_("Check that the phone shows the same number:"), { align = "center" })),
        vspan(16),
        centered(TextWidget:new{ text = p.code:sub(1, 3) .. " " .. p.code:sub(4), face = Font:getFace("tfont", 44), bold = true }, Screen:scaleBySize(70)),
        vspan(40),
        centered(HorizontalGroup:new{
            self:button(_("Deny"), math.floor(W * 0.36), function() Service.receiver:deny(); self:back_to_list() end),
            HorizontalSpan:new{ width = pad * 2 },
            self:button(_("Allow"), math.floor(W * 0.36), function() self:allow() end, true),
        }, Screen:scaleBySize(60)),
    }
end

function Page:start_pairing()
    local ip = local_ip()
    if not ip then
        UIManager:show(Notification:new{ text = _("Connect to Wi-Fi to pair a phone.") })
        return
    end
    local pairing = Service.receiver:start_pairing(Pairing)
    if not Service.evaluate() or not Service.server:running() then
        Service.receiver:cancel_pairing()
        UIManager:show(Notification:new{ text = T(_("Cannot receive on port %1."), PORT) })
        return
    end
    self.qr_text = string.format("lokokb://pair?v=1&h=%s&p=%d&t=%s&f=%s&n=%s",
        ip, PORT,
        identity.b64url_encode(pairing.token),
        identity.b64url_encode(identity.hex_to_bin(Service.reader_fp)),
        url_escape(reader_name()))
    self:schedule_expiry(pairing)
    self:set_state("qr")
end

function Page:schedule_expiry(pairing)
    if self.expiry_task then UIManager:unschedule(self.expiry_task) end
    self.expiry_task = function()
        self.expiry_task = nil
        if Service.receiver.pairing == pairing and pairing.state == "waiting" and self.state == "qr" then
            Service.receiver:cancel_pairing()
            Service.evaluate()
            self:set_state("expired")
        end
    end
    UIManager:scheduleIn(Pairing.TOKEN_TTL, self.expiry_task)
end

function Page:stop_pairing()
    Service.receiver:cancel_pairing()
    Service.evaluate()
    self:back_to_list()
end

function Page:back_to_list()
    if self.expiry_task then
        UIManager:unschedule(self.expiry_task)
        self.expiry_task = nil
    end
    self.pending = nil
    self.qr_text = nil
    self:set_state("list")
end

function Page:allow()
    if not Service.receiver:approve() then
        UIManager:show(Notification:new{ text = _("Pairing cancelled: the phone disconnected.") })
    end
    -- The phone is listed once it confirms; the list refreshes then.
    self:back_to_list()
    Service.evaluate()
end

function Page:confirm_remove(p)
    UIManager:show(ConfirmBox:new{
        text = T(_("Remove %1?\n\nIt will no longer be able to type here. You can pair it again later."), p.name),
        ok_text = _("Remove"),
        ok_callback = function()
            Service.receiver:revoke(p.fp)
            Service.evaluate()
        end,
    })
end

function Page:onServiceEvent(event, arg)
    if event == "pending" then
        if self.expiry_task then
            UIManager:unschedule(self.expiry_task)
            self.expiry_task = nil
        end
        self.pending = arg
        self:set_state("confirm")
    elseif event == "paired" then
        UIManager:show(Notification:new{ text = T(_("%1 paired."), arg) })
        if self.state == "list" then self:refresh() end
    elseif event == "cancelled" then
        if self.state == "confirm" then
            UIManager:show(Notification:new{ text = _("Pairing cancelled.") })
            self:back_to_list()
        end
    elseif event == "failed" then
        UIManager:show(Notification:new{ text = _("Pairing didn't finish on the phone. Try again.") })
    elseif event == "changed" then
        if self.state == "list" then self:refresh() end
    end
end

function Page:onClose()
    UIManager:close(self)
    return true
end

function Page:onCloseWidget()
    if self.expiry_task then UIManager:unschedule(self.expiry_task) end
    if Service.page == self then Service.page = nil end
    Service.receiver:cancel_pairing()
    UIManager:nextTick(Service.evaluate)
    UIManager:setDirty(nil, "full")
end

function Page:onShow()
    UIManager:setDirty(self, "ui")
end

---------------------------------------------------------------- plugin

local LoKoKeyboard = WidgetContainer:extend{
    name = "lokokeyboard",
    is_doc_only = false,
}

function LoKoKeyboard:init()
    local ok, err = pcall(Service.init)
    if not ok then
        logger.err("LoKoKeyboard: init failed:", err)
        self.failed = true
    end
    self.ui.menu:registerToMainMenu(self)
end

function LoKoKeyboard:onExit()
    Service.exiting = true
    if Service.tick then UIManager:unschedule(Service.tick) end
    if Service.server then Service.server:stop() end
end

function LoKoKeyboard:addToMainMenu(menu_items)
    menu_items.lokokeyboard = {
        text = _("LoKoKeyboard"),
        sorting_hint = "tools",
        enabled_func = function() return not self.failed end,
        callback = function()
            UIManager:show(Page:new{})
        end,
    }
end

-- Test hooks (not used by KOReader).
LoKoKeyboard._Service = Service
LoKoKeyboard._Page = Page

return LoKoKeyboard
