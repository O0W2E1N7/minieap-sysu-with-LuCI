local nx, fs = require "nixio", require "nixio.fs"
local json = require "luci.jsonc"
local session = require "luci.model.minieap_session"
local util_ok, util = pcall(require, "luci.util")
local ubus = util_ok and type(util) == "table" and util.ubus or nil
local directory = assert(arg[1])
assert(directory:match("^/tmp/minieap%-sysu%-live%-%d+$"))
local state = {phase = "authenticating"}
local function uptime()
    return assert(tonumber((fs.readfile("/proc/uptime") or ""):match("^[%d.]+")))
end
local nic = arg[2]
if type(nic) ~= "string" or #nic > 15 or not nic:match("^[%w_.:%-]+$") then nic = "eth0" end
local function carrier() return (fs.readfile("/sys/class/net/" .. nic .. "/carrier") or ""):match("^1") ~= nil end
local function save()
    local path = directory .. "/state.json"
    local file = assert(io.open(path .. ".tmp", "w")) -- parent directory and umask are private
    assert(file:write(json.stringify(state))); assert(file:close())
    assert(fs.rename(path .. ".tmp", path))
end
local dhcp_pending, dhcp_attempts, dhcp_next_at = false, 0, 0
local function has_ipv4(info)
    if type(info) ~= "table" or info.up ~= true then return false end
    local addrs = info["ipv4-address"]
    return type(addrs) == "table" and type(addrs[1]) == "table"
        and type(addrs[1].address) == "string" and addrs[1].address ~= ""
end
local function find_dhcp_iface()
    if not ubus then return nil, nil end
    local ok, dump = pcall(ubus, "network.interface", "dump", {})
    if ok and type(dump) == "table" and type(dump.interface) == "table" then
        for _, item in ipairs(dump.interface) do
            if type(item) == "table" and item.proto == "dhcp"
               and (item.device == nic or item.l3_device == nic) then
                return item.interface, item
            end
        end
    end
    local wok, wan = pcall(ubus, "network.interface.wan", "status", {})
    if wok and type(wan) == "table" and wan.proto == "dhcp"
       and (wan.device == nic or wan.l3_device == nic or (not wan.device and not wan.l3_device)) then
        return "wan", wan
    end
    return nil, nil
end
local function maybe_renew_dhcp(now)
    if not dhcp_pending or not ubus or state.phase ~= "connected" or now < dhcp_next_at then return end
    local iface, info = find_dhcp_iface()
    if not iface or has_ipv4(info) then
        dhcp_pending = false
        return
    end
    local method = (info.up or info.pending) and "renew" or "up"
    pcall(ubus, "network.interface." .. iface, method, {})
    io.stdout:write("[minieap-monitor][I] 认证成功但 " .. iface .. " 尚未取得 IPv4，已触发 DHCP " .. method .. "\n")
    io.stdout:flush()
    dhcp_attempts = dhcp_attempts + 1
    if dhcp_attempts >= 2 then
        dhcp_pending = false
    else
        dhcp_next_at = now + 5
    end
end
local function step(line)
    local prev = state.phase
    local now = uptime()
    if session.update(state, line, carrier(), now) then save() end
    if state.phase == "connected" then
        if prev ~= "connected" then
            dhcp_pending, dhcp_attempts, dhcp_next_at = true, 0, now
        end
        maybe_renew_dhcp(now)
    else
        dhcp_pending, dhcp_attempts, dhcp_next_at = false, 0, 0
    end
end
save()
assert(nx.stdin:setblocking(false))
local fds = {{fd = nx.stdin, events = nx.poll_flags("in", "hup")}}
local buffer = ""
while true do
    step(nil)
    local ready = nx.poll(fds, 1000)
    if ready and ready > 0 then
        local chunk, code = nx.stdin:read(4096)
        if chunk == "" then break end
        if not chunk and code ~= 11 and code ~= 4 then error("MiniEAP stream read failed") end
        if chunk then
            io.stdout:write(chunk); io.stdout:flush() -- forward unchanged to procd syslog
            buffer = buffer .. chunk
            while true do
                local eol = buffer:find("\n", 1, true)
                if not eol then break end
                step(buffer:sub(1, eol - 1)); buffer = buffer:sub(eol + 1)
            end
            if #buffer > 16384 then buffer = "" end
        end
    end
end
if buffer ~= "" then step(buffer) end
state.phase, state.since = "stopped", nil
save()
