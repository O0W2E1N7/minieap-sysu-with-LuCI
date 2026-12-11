local base = assert(arg[1])
package.path = base .. "/root/usr/lib/lua/?.lua;" .. package.path
local files, saved, forwarded = {}, {}, {}
local clock, carrier, step = 10, true, 0
local chunks = {"[2026/7/2 12:00:00][I] 认证成", "功\n", "[2026/7/2 12:00:10][I] 认证成功\n",
    false, "[2026/7/2 12:00:30][I] 正在回应用户名请求\n", "[2026/7/2 12:00:31][I] 认证成功\n", ""}
package.loaded['nixio'] = {
    stdin = {setblocking = function(_, value) assert(value == false); return true end,
        read = function() return chunks[step] end},
    poll_flags = function() return 1 end,
    poll = function(_, timeout)
        assert(timeout == 1000); step = step + 1; clock = clock + 1
        carrier = step ~= 4
        return chunks[step] == false and 0 or 1
    end
}
package.loaded['nixio.fs'] = {
    readfile = function(path)
        if path == '/proc/uptime' then return tostring(clock) .. ' 0' end
        if path == '/sys/class/net/eth0/carrier' then return carrier and '1' or '0' end
    end,
    rename = function(a, b) files[b] = files[a]; return true end
}
package.loaded['luci.jsonc'] = {stringify = function(state)
    saved[#saved + 1] = {phase = state.phase, since = state.since}
    return state.phase
end}
local oldopen, oldstdout = io.open, io.stdout
io.open = function(path) return {write = function(_, data) files[path] = data; return true end, close = function() return true end} end
io.stdout = {write = function(_, chunk) forwarded[#forwarded + 1] = chunk end, flush = function() end}
arg[1] = '/tmp/minieap-sysu-live-123'
dofile(base .. '/root/usr/libexec/minieap-sysu-monitor.lua')
io.open, io.stdout = oldopen, oldstdout
assert(saved[1].phase == 'authenticating')
assert(saved[2].phase == 'connected' and saved[2].since == 12)
assert(saved[3].phase == 'disconnected') -- repeated success did not reset since
assert(saved[4].phase == 'authenticating')
assert(saved[5].phase == 'connected' and saved[5].since == 16)
assert(saved[6].phase == 'stopped' and #saved == 6)
assert(table.concat(forwarded):find('认证成功', 1, true))

-- Test post-auth DHCP renew behavior with mocked luci.util.ubus.
local function run_dhcp_case(opts)
    local ubus_calls, out_buf = {}, {}
    local t, idx = 100, 0
    local script_chunks = opts.chunks
    local step_dt = opts.dt or 1
    package.loaded['nixio'] = {
        stdin = {setblocking = function() return true end, read = function() return script_chunks[idx] end},
        poll_flags = function() return 1 end,
        poll = function() idx = idx + 1; t = t + step_dt; return script_chunks[idx] == false and 0 or 1 end
    }
    package.loaded['nixio.fs'] = {
        readfile = function(path)
            if path == '/proc/uptime' then return tostring(t) .. ' 0' end
            if path:match('^/sys/class/net/.+/carrier$') then return '1' end
        end,
        rename = function() return true end
    }
    package.loaded['luci.jsonc'] = {stringify = function(st) return st.phase end}
    package.loaded['luci.util'] = {ubus = function(obj, method)
        ubus_calls[#ubus_calls + 1] = obj .. ':' .. method
        if obj == 'network.interface' and method == 'dump' then return opts.dump end
        if obj == 'network.interface.wan' and method == 'status' then return opts.wan end
        return {}
    end}
    local prev_open, prev_stdout = io.open, io.stdout
    io.open = function() return {write = function() return true end, close = function() return true end} end
    io.stdout = {write = function(_, s) out_buf[#out_buf + 1] = s end, flush = function() end}
    arg[1], arg[2] = '/tmp/minieap-sysu-live-456', opts.nic or 'eth0'
    dofile(base .. '/root/usr/libexec/minieap-sysu-monitor.lua')
    io.open, io.stdout = prev_open, prev_stdout
    package.loaded['luci.util'] = nil
    return ubus_calls, table.concat(out_buf)
end

-- 1. Already has IPv4 -> must not trigger renew/up.
local c1 = run_dhcp_case({
    chunks = {"[2026/7/2 12:00:00][I] 认证成功\n", false, ""},
    dump = {interface = {{interface = "wan", proto = "dhcp", device = "eth0", up = true, ["ipv4-address"] = {{address = "172.18.1.2"}}}}}
})
for _, call in ipairs(c1) do assert(not call:find(":renew") and not call:find(":up"), "must skip when IPv4 present") end

-- 2. Pending without IPv4 -> triggers renew immediately and at most one retry after 5s.
local c2, log2 = run_dhcp_case({
    dt = 5,
    chunks = {"[2026/7/2 12:00:00][I] 认证成功\n", false, false, false, ""},
    dump = {interface = {{interface = "wan", proto = "dhcp", device = "eth0", up = false, pending = true, ["ipv4-address"] = {}}}}
})
local renew_count = 0
for _, call in ipairs(c2) do if call == "network.interface.wan:renew" then renew_count = renew_count + 1 end end
assert(renew_count == 2, "expected 2 renew attempts, got " .. renew_count)
assert(log2:find("已触发 DHCP renew", 1, true))

-- 3. Interface down and not pending on custom nic -> triggers up on matched interface.
local c3 = run_dhcp_case({
    chunks = {"[2026/7/2 12:00:00][I] 认证成功\n", ""},
    nic = "eth2",
    dump = {interface = {{interface = "wan2", proto = "dhcp", l3_device = "eth2", up = false, pending = false}}}
})
local up_hit = false
for _, call in ipairs(c3) do if call == "network.interface.wan2:up" then up_hit = true end end
assert(up_hit, "expected up on matched wan2 interface")

-- 4. Static interface -> must not trigger DHCP.
local c4 = run_dhcp_case({
    chunks = {"[2026/7/2 12:00:00][I] 认证成功\n", ""},
    dump = {interface = {{interface = "wan", proto = "static", device = "eth0", up = false}}}
})
for _, call in ipairs(c4) do assert(not call:find(":renew") and not call:find(":up"), "must skip static proto") end

print('PASS: monitor partial lines, repeated success, carrier loss, reconnection, EOF, unchanged log forwarding, and post-auth DHCP renew.')
