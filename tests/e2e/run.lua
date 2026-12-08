-- E2E: real atuin binary, no rex global (exercises the io.popen path). Demo data only.
package.path = "/repo/lua/?.lua;" .. package.path
local cfg = require("rex_atuin.config").merge({})
local a = require("rex_atuin.atuin")

-- LuaJIT's os.execute returns the exit code (0 is truthy in Lua), Lua 5.2+ returns true.
local function sh(cmd)
  local ok = os.execute(cmd .. " >/dev/null 2>&1")
  assert(ok == true or ok == 0, "setup failed: " .. cmd)
end
local function check(name, cond, detail)
  if not cond then error("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""), 0) end
  print("ok   " .. name)
end

-- Seed demo history through atuin's own recorder.
sh("mkdir -p /home/tester/demo-app && cd /home/tester/demo-app && git init -q")
for _, c in ipairs({ { "go test ./...", 1 }, { "git status -sb", 0 } }) do
  local p = io.popen("cd /home/tester/demo-app && atuin history start -- '" .. c[1] .. "'")
  local id = p:read("*l"); p:close()
  sh(string.format("cd /home/tester/demo-app && atuin history end --exit %d %s", c[2], id))
end

local hist, err = a.recent_history(cfg, "/home/tester/demo-app", {})
check("recent_history parses real atuin search", hist and #hist >= 2, err)
local failed = false
for _, h in ipairs(hist or {}) do if h.exit == 1 and h.command == "go test ./..." then failed = true end end
check("history keeps exit codes", failed)

local payload = a.build_handoff_payload(cfg, { harness = "codex", cwd = "/home/tester/demo-app", history = hist })
local _, serr = a.kv_set(cfg, "handoff/demo-app", payload)
check("kv_set round-trips through real atuin", serr == nil, serr)
local keys = a.kv_list(cfg)
check("kv_list sees the key", #keys >= 1 and keys[1]:find("handoff/demo-app", 1, true), keys and keys[1])
local got = a.kv_get(cfg, "handoff/demo-app")
check("kv_get returns saved payload", got and got:find("harness=codex", 1, true))

local scripts, serr2 = a.scripts_list(cfg)
check("scripts_list runs on empty store", scripts ~= nil and #scripts == 0, serr2)
print("E2E_OK")
