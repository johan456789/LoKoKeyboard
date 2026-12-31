--[[--
Tracks KOReader's editable text fields and inserts text into the focused one.

InputText is wrapped once per KOReader run, so the plugin needs no patch file
and changes no other plugin. A field counts only while its dialog is on the UI
stack. Only the topmost dialog with a field counts, and password fields never
count, even when a normal field sits underneath.

Each focus of a field starts a new focus session with its own id. A long text
is sent in chunks that all name the session they started in, so a chunk is
refused once the field, its focus or its dialog changed.
]]
local Fields = {
    live = setmetatable({}, { __mode = "k" }), -- field -> focus serial
    listeners = {},
    installed = false,
    serial = 0,
    prefix = nil,
}

local function editable(field)
    return field.readonly ~= true and not field.for_measurement_only
end

local function is_password(field)
    return field.text_type == "password" or field.is_password_type == true
end

function Fields.notify()
    for _, fn in ipairs(Fields.listeners) do fn() end
end

function Fields.on_change(fn)
    table.insert(Fields.listeners, fn)
end

local function bump(field)
    Fields.serial = Fields.serial + 1
    Fields.live[field] = Fields.serial
end

function Fields.install(InputText, UIManager, random_hex)
    if Fields.installed then return end
    Fields.installed = true
    Fields.UIManager = UIManager
    Fields.prefix = random_hex and random_hex() or tostring(os.time())

    local function wrap(name, after)
        local orig = InputText[name]
        if not orig then return end
        InputText[name] = function(self, ...)
            local r = orig(self, ...)
            after(self)
            return r
        end
    end

    wrap("init", function(self)
        if editable(self) then
            bump(self)
            -- The dialog is shown after init returns.
            UIManager:nextTick(Fields.notify)
        end
    end)
    -- focus() and a tap on the text box (which sets focused directly) both
    -- start a new focus session.
    wrap("focus", function(self)
        if Fields.live[self] then bump(self) end
    end)
    wrap("onTapTextBox", function(self)
        if Fields.live[self] and self.focused then bump(self) end
    end)
    wrap("unfocus", function(self)
        if Fields.live[self] then bump(self) end
    end)

    local function forget(self)
        if Fields.live[self] then
            Fields.live[self] = nil
            UIManager:nextTick(Fields.notify)
        end
    end
    local orig_close = InputText.onCloseWidget
    InputText.onCloseWidget = function(self, ...)
        forget(self)
        return orig_close(self, ...)
    end
    local orig_free = InputText.free
    if orig_free then
        InputText.free = function(self, ...)
            forget(self)
            return orig_free(self, ...)
        end
    end
end

--- Index of the window holding the widget on the UI stack, or nil.
local function window_index(field, stack)
    local w, depth = field, 0
    while w and depth < 8 do
        for i, entry in ipairs(stack) do
            if entry.widget == w then return i end
        end
        local next_w = w.show_parent
        if not next_w or next_w == w then next_w = w.parent end
        if next_w == w then break end
        w, depth = next_w, depth + 1
    end
    return nil
end

--- Live fields of the topmost window that has any: list, window index.
local function top_fields()
    local stack = Fields.UIManager and Fields.UIManager._window_stack or {}
    local best_index, list = nil, {}
    for field in pairs(Fields.live) do
        if editable(field) then
            local i = window_index(field, stack)
            if i then
                if not best_index or i > best_index then
                    best_index, list = i, { field }
                elseif i == best_index then
                    table.insert(list, field)
                end
            end
        end
    end
    return list
end

--- The field text should go to, and its focus session id. Only the topmost
--- dialog's focused field counts; a password field means none.
function Fields.target()
    local best, best_serial
    for _, field in ipairs(top_fields()) do
        local serial = Fields.live[field]
        if field.focused and (not best_serial or serial > best_serial) then
            best, best_serial = field, serial
        end
    end
    if not best or is_password(best) then
        return nil
    end
    return best, Fields.prefix .. ":" .. best_serial
end

--- Presence: is there a field text could go to right now?
function Fields.any_open()
    return Fields.target() ~= nil
end

--- Inserts text at the cursor of the focused field. With session, only into
--- that same focus session. Returns the session id, or nil and a reason.
function Fields.insert(text, session)
    local field, current = Fields.target()
    if not field then
        -- A continuation whose field lost focus or closed is a change too.
        return nil, session and "field_changed" or "no_field"
    end
    if session and session ~= current then
        return nil, "field_changed"
    end
    if not field:isTextEditable(false) then
        return nil, "no_field"
    end
    local before = #field.charlist
    -- KOReader v2026.03 only accepts strings. A lone newline means Enter
    -- when a callback is present, so mask it just for this insertion.
    if text == "\n" and field.enter_callback then
        local callback = rawget(field, "enter_callback")
        field.enter_callback = false
        local ok, err = pcall(field.addChars, field, text)
        field.enter_callback = callback
        if not ok then error(err, 0) end
    else
        field:addChars(text)
    end
    if #field.charlist == before then
        return nil, "no_field"
    end
    Fields.UIManager:setDirty(field.parent or field, "ui")
    return current
end

-- For tests.
Fields._is_password = is_password

return Fields
