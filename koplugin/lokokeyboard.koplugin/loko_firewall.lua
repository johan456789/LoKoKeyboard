-- Kindle filters incoming connections and the corresponding replies.
local Firewall = {}
Firewall.__index = Firewall

function Firewall.new(device, port, execute)
    local rules = {}
    if device:isKindle() then
        local p = string.format("%d", port)
        rules = {
            "INPUT -p tcp --dport " .. p .. " -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT",
            "OUTPUT -p tcp --sport " .. p .. " -m conntrack --ctstate ESTABLISHED -j ACCEPT",
            "INPUT -p udp --dport " .. p .. " -j ACCEPT",
            "OUTPUT -p udp --sport " .. p .. " -j ACCEPT",
        }
    end
    return setmetatable({ rules = rules, added = {}, execute = execute or os.execute }, Firewall)
end

function Firewall:open()
    for _, rule in ipairs(self.rules) do
        if self.execute("iptables -C " .. rule .. " 2>/dev/null") ~= 0
            and self.execute("iptables -A " .. rule .. " 2>/dev/null") == 0 then
            self.added[rule] = true
        end
    end
end

function Firewall:close()
    -- Never delete a rule that was present before we started listening.
    for rule in pairs(self.added) do
        if self.execute("iptables -D " .. rule .. " 2>/dev/null") == 0 then
            self.added[rule] = nil
        end
    end
end

return Firewall
