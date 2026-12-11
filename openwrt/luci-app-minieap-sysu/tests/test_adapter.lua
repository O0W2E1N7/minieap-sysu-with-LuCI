local base = assert(arg[1])
package.path = base .. "/root/usr/lib/lua/?.lua;" .. package.path
local conf = "/etc/minieap-sysu.conf"
local initial = "# existing settings\nusername=old-user\npassword=old$!#='\\pass\nnic=eth0\nif-impl=sockraw\ndaemonize=0\npid-file=/var/run/minieap-sysu.pid\n"
local files, modes, calls, enabled, running = {}, {}, {}, false, false
local ifaces, ip_output = {}, {}
local failwrite, failrename, failrestart, lockbusy = false, false, false, false
local uptime, unique = 100, 0
local directories = {}
local fs = {}
fs.stat = function(path)
    local name, attr = path:match("^/sys/class/net/([^/]+)/([^/]+)$")
    if name and attr then
        if ifaces[name] == nil then return nil end
        return ifaces[name][attr] and {type = "dir"} or nil
    end
    local only = path:match("^/sys/class/net/([^/]+)$")
    if only then return ifaces[only] and {type = "dir"} or nil end
    return directories[path] and {type = "dir"} or nil
end
fs.mkdir = function(path, mode) assert(mode == "rwx------"); directories[path] = true; return true end
fs.chmod = function(path, mode) assert(mode == "rwx------"); return directories[path] end
fs.access = function() return true end
fs.dir = function(path)
    if path == "/sys/class/net" then
        local list = {}
        for name in pairs(ifaces) do list[#list + 1] = name end
        local j = 0
        return function() j = j + 1; return list[j] end
    end
    local names = {}
    for name in pairs(files) do
        if name:sub(1, #path + 1) == path .. "/" then names[#names + 1] = name:sub(#path + 2) end
    end
    local i = 0
    return function() i = i + 1; return names[i] end
end
fs.readfile = function(path)
    if files[path] ~= nil then return files[path] end
    local name, attr = path:match("^/sys/class/net/([^/]+)/([^/]+)$")
    if name and attr and ifaces[name] and ifaces[name]["file_" .. attr] ~= nil then
        return ifaces[name]["file_" .. attr]
    end
    return files[path]
end
fs.remove = function(path) files[path] = nil; return true end
fs.rename = function(a, b)
    if failrename and b == conf then return nil end
    files[b], modes[b] = files[a], modes[a]; files[a] = nil; return true
end
local nx = {
    getpid = function() return 12345 end,
    open_flags = function(...) return table.concat({...}, ",") end,
    open = function(path, flags, mode)
        assert(flags == "wronly,creat,excl" or flags == "wronly,creat")
        -- Match nixio's octal-string parsing: numeric 384 becomes "384"
        -- and is rejected because 8 is not an octal digit.
        local mode_string = tostring(mode)
        if mode_string == "rw-------" then
            mode = 384
        else
            assert(mode_string:match("^[0-7][0-7][0-7]$") or mode_string:match("^[0-7][0-7][0-7][0-7]$"), "invalid nixio permission string")
            mode = assert(tonumber(mode_string, 8))
        end
        if files[path] and flags:find("excl") then return nil end
        files[path], modes[path] = "", mode
        return {
            write = function(self, s)
                if failwrite then return nil end
                -- Exercise partial-write handling.
                local n = math.min(#s, 11)
                files[path] = files[path] .. s:sub(1, n); return n
            end,
            close = function() return true end,
            lock = function(self, mode) assert(mode == "tlock"); return not lockbusy end,
            sync = function() return true end
        }
    end
}
local init = {enabled = function() return enabled end}
for _, action in ipairs({"enable", "disable", "start", "stop", "restart"}) do
    init[action] = function(name)
        assert(name == "minieap-sysu"); calls[#calls + 1] = action
        if action == "enable" then enabled = true end
        if action == "disable" then enabled = false end
        if action == "restart" and failrestart then return false end
        return true
    end
end
local util = {}
util.ubus = function(object)
    if object == "service" then return {["minieap-sysu"] = {instances = {instance1 = {running = running, pid = 777}}}} end
    return {up = true, ["ipv4-address"] = {{address = "192.0.2.10"}}}
end
util.pcdata = function(s)
    return tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&#39;")
end
package.loaded["nixio.fs"], package.loaded["nixio"] = fs, nx
package.loaded["luci.sys"], package.loaded["luci.util"] = {
    init = init, uptime = function() return uptime end,
    exec = function(command) return ip_output[command] or "" end,
    uniqueid = function(n) assert(n == 16); unique = unique + 1; return string.format("%032x", unique) end
}, util
-- In-memory JSON stand-in: preserve value-copy behavior without a native dependency.
local function serialize(t)
    local parts = {}
    for k, v in pairs(t) do
        parts[#parts + 1] = "[" .. string.format("%q", k) .. "]=" ..
            (type(v) == "string" and string.format("%q", v) or tostring(v))
    end
    return "{" .. table.concat(parts, ",") .. "}"
end
package.loaded["luci.jsonc"] = {stringify = serialize, parse = function(s)
    local fn = loadstring("return " .. s); return fn and fn() or nil
end}
package.loaded["luci.xml"] = {pcdata = util.pcdata}
util.pcdata = function() error("Deprecated escape function used") end
local model = require "luci.model.minieap_sysu"
local function reset()
    files = {[conf] = initial}
    ifaces = {eth0 = {carrier = true, device = true, file_carrier = "1\n"}}
    ip_output = {}
    modes, calls, enabled, failwrite, failrename = {}, {}, false, false, false
    failrestart, lockbusy, uptime = false, false, 100
end
assert(not pcall(nx.open, "/invalid-mode", "wronly,creat,excl", 384))
reset()
local status = model.status()
assert(status.username == "old-user" and status.password == nil)
assert(not status.running and status.carrier and status.wan_up)
assert(status.ipv6.global == "尚未取得全局地址" and status.ipv6.gateway == "未检测到默认路由")
running = true; assert(model.status().running); running = false
assert(model.save("old-user", "", true))
assert(files[conf]:find("password=old$!#='\\pass", 1, true))
assert(files[conf]:find("pid-file=/var/run/minieap-sysu.pid", 1, true))
assert(files[conf .. ".web-backup"] == initial)
assert(modes[conf] == 384 and modes[conf .. ".web-backup"] == 384)
assert(#calls == 1 and calls[1] == "enable")
reset(); assert(not model.save("new-user", "", true)); assert(files[conf] == initial and #calls == 0)
reset()
local special = "new$!#='\\<>&\"password"
assert(model.save("new-user", special, false))
assert(files[conf]:find("password=" .. special .. "\n", 1, true))
for _, pair in ipairs({{"user\nmodule=evil", "pass"}, {"user", "pass\nmodule=evil"}, {"user", "pass "}, {"user", string.rep("x", 65)}, {"", "pass"}}) do
    reset(); assert(not model.save(pair[1], pair[2], true)); assert(files[conf] == initial and #calls == 0)
end
reset(); failwrite = true
assert(not model.save("new-user", "new-password", true)); assert(files[conf] == initial)
reset(); failrename = true
assert(not model.save("new-user", "new-password", true)); assert(files[conf] == initial)
reset(); files[conf] = initial:gsub("nic=eth0", "nic=br-lan")
assert(model.save("new-user", "new-password", true)); assert(#calls == 1)
assert(files[conf]:find("nic=br-lan", 1, true))
reset(); assert(not model.action("stop; echo bad")); assert(#calls == 0)
assert(model.action("restart")); assert(calls[1] == "restart")

reset(); assert(model.save_restart("new-user", "new-password", true))
assert(calls[1] == "enable" and calls[2] == "restart" and #calls == 2)
reset(); failwrite = true; assert(not model.save_restart("new-user", "new-password", true)); assert(#calls == 0)
reset(); failrestart = true
local ok, msg = model.save_restart("new-user", "new-password", true)
assert(not ok and msg:find("设置已保存", 1, true) and files[conf]:find("username=new-user", 1, true))

reset()
local id = assert(model.ticket("session-a"))
assert(not model.submit(id, "session-b", "restart")); assert(#calls == 0)
assert(model.submit(id, "session-a", "restart")); assert(#calls == 1)
assert(model.submit(id, "session-a", "restart")); assert(#calls == 1)
assert(model.result(id, "session-a").ok and not model.result(id, "session-b"))
assert(not model.submit("../../bad", "session-a", "restart")); assert(#calls == 1)
local second = assert(model.ticket("session-a")); lockbusy = true
assert(not model.submit(second, "session-a", "restart")); assert(#calls == 1)
lockbusy = false; uptime = 2000
assert(not model.submit(second, "session-a", "restart")); assert(#calls == 1)

local loglines = {}
local original_popen = io.popen
local pipe_closed = false
io.popen = function(command)
    local prefix = "/sbin/logread -e '[Mm]ini[Ee][Aa][Pp]' 2>/dev/null"
    assert(command == prefix or command == prefix .. " | tail -n 200")
    local selected = {}
    for _, line in ipairs(loglines) do
        if line:find("[Mm]ini[Ee][Aa][Pp]") then selected[#selected + 1] = line end
    end
    if command ~= prefix then while #selected > 200 do table.remove(selected, 1) end end
    local i, offset = 0, 1
    local raw = table.concat(selected, "\n") .. (#selected > 0 and "\n" or "")
    pipe_closed = false
    return {
        lines = function() return function() i = i + 1; return selected[i] end end,
        read = function(_, n) if offset > #raw then return nil end; local chunk = raw:sub(offset, offset + n - 1); offset = offset + #chunk; return chunk end,
        close = function() pipe_closed = true; return true end
    }
end
reset()
loglines = {"minieap-sysu: old-user previous-secret DIAG hex=abcdef <script>bad()</script>", "other-service: unrelated"}
local logs = model.logs()
assert(logs == loglines[1] and pipe_closed)
loglines = {}; local empty, notice = model.logs(); assert(empty == "" and notice)
for i = 1, 250 do loglines[i] = "minieap-sysu: line " .. i end
logs = model.logs(); assert(logs:match("^minieap%-sysu: line 51\n") and logs:find("line 250", 1, true))
loglines = {"minieap-sysu:" .. string.rep("中文", 2000)}
assert(model.logs() == loglines[1], "Long lines must remain complete")

-- Test the live session state machine independently of wall-clock/syslog history.
local session = require "luci.model.minieap_session"
local live = {phase = "authenticating"}
local function event(message, now, carrier)
    return session.update(live, message and ("[2026/7/2 12:00:00][I] " .. message), carrier ~= false, now)
end
assert(event("认证成功", 20) and live.since == 20)
assert(not event("认证成功", 30) and live.since == 20)
assert(not event("正在回应用户名请求", 40) and live.since == 20)
assert(event(nil, 50, false) and live.since == nil)
assert(event(nil, 60) and live.phase == "authenticating")
assert(event("认证成功", 70) and live.since == 70)
assert(event("认证失败 1 次", 80) and live.phase == "failed" and live.since == nil)
assert(event("正在查找认证服务器", 90) and live.phase == "authenticating")
assert(event("认证成功", 95))
reset(); running = true
files["/tmp/minieap-sysu-live-777/state.json"] = serialize(live)
assert(model.status().connected_seconds == 5)
uptime = 105; assert(model.status().connected_seconds == 10)
files["/sys/class/net/eth0/carrier"] = "0\n"
assert(model.status().connected_seconds == nil)
reset(); running = false; assert(model.status().connected_seconds == nil)
local method, posted, renders, headers, response_code, response_json = "GET", {}, {}, {}
local download = {}
local dispatcher = {
    context = {authtoken = "test-csrf-token"},
    test_post_security = function() return method == "POST" and posted.token == "test-csrf-token" end,
    build_url = function(...) return "/cgi-bin/luci/" .. table.concat({...}, "/") end
}
package.loaded["luci.dispatcher"] = dispatcher
package.loaded["luci.http"] = {
    formvalue = function(k) return posted[k] end,
    header = function(k, v) headers[k] = v end,
    status = function(code) response_code = code end,
    prepare_content = function() end,
    write = function(chunk) download[#download + 1] = chunk end,
    write_json = function(data) response_json = data end
}
package.loaded["luci.template"] = {render = function(name, context) renders[#renders + 1] = context end}
local ctrl = require "luci.controller.minieap_sysu"
reset(); posted = {action = "stop", token = "test-csrf-token"}
ctrl.action_update(); assert(#calls == 0 and #renders == 0)
method = "POST"; posted.token = "wrong"
ctrl.action_update(); assert(#calls == 0 and #renders == 0)
posted.token = "test-csrf-token"
posted.request_id = assert(model.ticket(posted.token))
ctrl.action_update(); assert(calls[1] == "stop")
assert(response_code == 303 and headers.Location:find("?result=", 1, true))
ctrl.action_update(); assert(#calls == 1)
reset(); posted = {token = "test-csrf-token", action = "save", username = "old-user", password = "", enabled = "1"}
posted.request_id = assert(model.ticket(posted.token))
ctrl.action_update(); assert(calls[1] == "enable" and #calls == 1)
posted = {result = posted.request_id}; ctrl.action_index()
assert(renders[#renders].message)
local viewstate = renders[#renders].state
ctrl.action_index(); assert(renders[#renders].message == nil and renders[#renders].error_message == nil)
assert(model.submit(posted.result, "test-csrf-token", "save", "old-user", "", true))
assert(#calls == 1, "Consuming a notice must not allow action replay")
assert(viewstate.username == "old-user" and viewstate.password == nil)
ip_output["ip -6 addr show dev eth0 2>/dev/null"] = "  inet6 2001:db8::1/64 scope global dynamic\n" ..
    "  inet6 2001:db8::2/64 scope global temporary\n  inet6 2001:db8::3/64 scope global tentative\n" ..
    "  inet6 2001:db8::4/64 scope global dadfailed\n  inet6 fe80::2/64 scope link\n"
ip_output["ip -6 route show default dev eth0 2>/dev/null"] =
    "default from 2001:db8::/64 via fe80::1 dev eth0 proto static\ndefault via fe80::1 dev eth0 proto ra\n"
ctrl.action_status(); assert(response_json.state.password == nil and response_json.state.username == nil)
assert(response_json.state.ipv6.global == "2001:db8::1/64\n2001:db8::2/64")
assert(response_json.state.ipv6.link == "fe80::2/64" and response_json.state.ipv6.gateway == "fe80::1")
assert(headers["Cache-Control"] == "no-store" and #calls == 1)

loglines = {}
for i = 1, 250 do loglines[i] = "minieap-sysu: " .. i .. string.rep("x", 1100) end
ctrl.action_logs()
assert(table.concat(download) == table.concat(loglines, "\n") .. "\n")
assert(headers["Content-Disposition"]:find("attachment", 1, true) and pipe_closed)
assert(headers["Cache-Control"] == "no-store")

-- Redacted log download masks configured credentials (including pattern metacharacters),
-- generic key/flag secrets and DIAG payload lines, while keeping regular messages intact.
reset()
loglines = {
    "minieap-sysu: user=old-user pass=old$!#='\\pass ok",
    "minieap-sysu: password=other-pass username=other-user -p flagpass --password=eqpass",
    "minieap-sysu: DIAG hex=deadbeef010203",
    "minieap-sysu: [2026/12/11 11:00:00][I] 认证成功"
}
download = {}
posted = {redact = "1"}
ctrl.action_logs()
local redacted = table.concat(download)
assert(headers["Content-Disposition"]:find("minieap-authentication-redacted.log", 1, true) and pipe_closed)
assert(not redacted:find("old$!#='\\pass", 1, true), "configured password must be redacted")
assert(not redacted:find("old-user", 1, true), "configured username must be redacted")
assert(not redacted:find("other-pass", 1, true) and not redacted:find("flagpass", 1, true) and not redacted:find("eqpass", 1, true))
assert(not redacted:find("other-user", 1, true))
assert(not redacted:find("deadbeef010203", 1, true), "DIAG hex payload must be redacted")
assert(redacted:find("[已隐藏密码]", 1, true) and redacted:find("[已隐藏账号]", 1, true))
assert(redacted:find("DIAG [已隐藏诊断负载]", 1, true))
assert(redacted:find("认证成功", 1, true), "normal authentication log preserved")
-- Overlap case: password containing username must mask as password, not partial username.
local overlap = model.redact_line("auth myuser123 and myuser", {username = "myuser", password = "myuser123"})
assert(overlap == "auth [已隐藏密码] and [已隐藏账号]", "longer secret masked first")

-- Regression test for Lua 5.1 LuCI: http.write() yields from a coroutine and must not be wrapped in pcall.
local orig_write = package.loaded["luci.http"].write
package.loaded["luci.http"].write = function(chunk) coroutine.yield(chunk) end
for _, query in ipairs({{}, {redact = "1"}}) do
    posted = query
    local streamed = {}
    local co = coroutine.create(function() ctrl.action_logs() end)
    while coroutine.status(co) ~= "dead" do
        local ok_co, chunk = coroutine.resume(co)
        assert(ok_co, "action_logs must yield cleanly in Lua 5.1: " .. tostring(chunk))
        if chunk then streamed[#streamed + 1] = chunk end
    end
    assert(#table.concat(streamed) > 0 and pipe_closed, "yielding log download produced empty output")
end
package.loaded["luci.http"].write = orig_write
posted = {}

-- Execute the Lua template fragments and check escaping and password omission.
local f = assert(io.open(base .. "/root/usr/lib/lua/luci/view/minieap_sysu/index.htm"))
local template = f:read("*a"); f:close()
local fragments, pos = {}, 1
while true do
    local a, b, body = template:find("<%%(.-)%%>", pos)
    if not a then fragments[#fragments + 1] = "out(" .. string.format("%q", template:sub(pos)) .. ")"; break end
    fragments[#fragments + 1] = "out(" .. string.format("%q", template:sub(pos, a - 1)) .. ")"
    if body:sub(1, 1) == "=" then fragments[#fragments + 1] = "out(" .. body:sub(2) .. ")"
    elseif body:sub(1, 1) ~= "+" then fragments[#fragments + 1] = body end
    pos = b + 1
end
local output = {}
local fn = assert(loadstring(table.concat(fragments, "\n")))
viewstate.username = '\"><script>alert(1)</script>'
viewstate.nic = "eth0"
viewstate.nic_pending = true
viewstate.nic_in_use = "eth1"
viewstate.ipv6 = response_json.state.ipv6
setfenv(fn, setmetatable({
    state = viewstate, token = "test-csrf-token", request_id = id, message = "Saved", error_message = nil,
    logs = '<img src=x onerror="alert(1)">',
    interfaces = {
        {name = "eth0", kind = "物理", usable = true, carrier = true, ipv4 = "192.0.2.10/24", mac = "aa:bb:cc:dd:ee:ff"},
        {name = "eth1", kind = "桥成员", usable = false, carrier = true, mac = "aa:bb:cc:dd:ee:00"}
    },
    out = function(s) output[#output + 1] = tostring(s or "") end
}, {__index = _G}))
fn()
local html = table.concat(output)
assert(not html:find("<script>alert(1)</script>", 1, true))
assert(html:find("&lt;script&gt;", 1, true))
assert(html:find("&lt;img", 1, true) and not html:find('<img src=x', 1, true))
assert(not html:find("old$!", 1, true))
assert(html:find('name="password"', 1, true) and html:find('value="" placeholder=', 1, true))
assert(html:find("可用物理口", 1, true) and html:find("其他接口（可能不通）", 1, true))
assert(html:find('data-optional="1"', 1, true))
assert(html:find(">eth0 · 物理 · 192.0.2.10/24<", 1, true), "compact interface label")
assert(html:find('data-detail="eth0 · 物理 · 已连接 · 192.0.2.10/24 · aa:bb:cc:dd:ee:ff"', 1, true))
assert(html:find("需重新认证后生效", 1, true) and html:find("eth1", 1, true))
assert(html:find("2001:db8::1/64\n2001:db8::2/64", 1, true) and html:find("fe80::1", 1, true))
assert(html:find("/logs?redact=1", 1, true) and html:find("下载脱敏日志", 1, true))
-- A saved interface change stays flagged until the running instance restarts.
reset(); running = true
ifaces.eth1 = {device = true}
ip_output["ip -6 addr show dev eth1 2>/dev/null"] = "  inet6 fe80::3/64 scope link\n"
files["/tmp/minieap-sysu-live-777/nic"] = "eth1\n"
local switched = model.status()
assert(switched.nic == "eth0" and switched.nic_in_use == "eth1" and switched.nic_pending)
assert(switched.ipv6.device == "eth1" and switched.ipv6.link == "fe80::3/64")
assert(switched.ipv6.global == "尚未取得全局地址")
files["/tmp/minieap-sysu-live-777/nic"] = "eth0\n"
local applied = model.status()
assert(applied.nic_in_use == "eth0" and not applied.nic_pending)
assert(applied.ipv6.device == "eth0" and applied.ipv6.link == "尚未取得链路本地地址")
running = false

-- Interface discovery: only standalone physical ports are usable candidates.
reset()
ifaces = {
    eth0 = {carrier = true, device = true, file_carrier = "1\n"},
    eth1 = {carrier = true, device = true, master = true, file_carrier = "1\n"},
    ["br-lan"] = {carrier = true, bridge = true, file_carrier = "1\n"},
    ra0 = {carrier = true, device = true, phy80211 = true, file_carrier = "1\n"}
}
local iflist = model.interfaces()
assert(#iflist == 4 and iflist[1].name == "eth0" and iflist[1].usable)
local kinds, usable = {}, {}
for _, item in ipairs(iflist) do kinds[item.name] = item.kind; usable[item.name] = item.usable end
assert(kinds.eth1 == "桥成员" and not usable.eth1)
assert(kinds["br-lan"] == "网桥" and not usable["br-lan"])
assert(kinds.ra0 == "无线" and not usable.ra0)

-- Saving a new interface rewrites nic=, and rejects unknown or illegal names.
reset(); ifaces.eth1 = {carrier = true, device = true, master = true, file_carrier = "1\n"}
local saved_ok, saved_msg = model.save("old-user", "", false, "eth1")
assert(saved_ok and saved_msg:find("认证网卡", 1, true))
assert(files[conf]:find("nic=eth1", 1, true))
assert(not model.save("old-user", "", false, "ghost"))
assert(not model.save("old-user", "", false, "bad/name"))
assert(not model.save("old-user", "", false, "lo"))

-- A stored interface that vanished from /sys still loads, but is flagged.
reset(); files[conf] = initial:gsub("nic=eth0", "nic=ppp0")
local missing = model.status()
assert(missing.nic == "ppp0" and missing.nic_missing)

io.popen = original_popen
print("PASS: Lua 5.1 model/controller/template; same-account secret retention; changed-account validation; atomic writes; save/restart failures; ticket replay, expiry and session binding; lock contention; POST+CSRF+303 redirect; 200-line display, full raw download, one-time notices; HTML escaping; polling excludes credentials; interface discovery and nic switching.")

