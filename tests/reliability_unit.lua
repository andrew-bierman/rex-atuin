-- Reliability regressions: ISO offsets, long JSONL lines, link permissions/mutation/
-- cleanup, env session IDs, custom atuin binary retry, script tags and reset locking.
-- Run: lua tests/reliability_unit.lua <repo root> <scratch dir>
local ROOT, SCRATCH = arg[1], arg[2]
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path

local function shq(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end
os.execute("rm -rf " .. shq(SCRATCH) .. " && mkdir -p " .. shq(SCRATCH))

local passed = 0
local function check(name, cond, detail)
  if not cond then error("FAIL " .. name .. (detail ~= nil and (": " .. tostring(detail)) or ""), 0) end
  passed = passed + 1
  print("ok   " .. name)
end

local function ok(out)
  return { ok = true, code = 0, stdout = out or "", stderr = "" }
end

local function fail(code, err)
  return { ok = false, code = code or 1, stdout = "", stderr = err or "" }
end

local function write_file(path, content)
  local fh = assert(io.open(path, "w"))
  fh:write(content)
  fh:close()
end

-- Run commands for real, so the permission checks test actual mkdir/chmod.
local function real_exec(argv)
  local parts = {}
  for i = 1, #argv do parts[#parts + 1] = shq(argv[i]) end
  local rc = os.execute(table.concat(parts, " ") .. " >/dev/null 2>&1")
  local good = rc == true or rc == 0
  return { ok = good, code = good and 0 or 1, stdout = "", stderr = "" }
end

local function file_mode(path)
  local cmd = "stat -c '%a' " .. shq(path) .. " 2>/dev/null || stat -f '%Lp' " .. shq(path)
  local p = assert(io.popen(cmd))
  local out = p:read("*l") or ""
  p:close()
  return tonumber(out)
end

local function list_dir(dir)
  local p = assert(io.popen("ls -a " .. shq(dir)))
  local names = {}
  for name in p:lines() do names[#names + 1] = name end
  p:close()
  return names
end

local function has_tmp(dir)
  for _, name in ipairs(list_dir(dir)) do
    if tostring(name):sub(-4) == ".tmp" then return name end
  end
  return nil
end

local chats = require("rex_atuin.chats")
local links = require("rex_atuin.links")
local atuin = require("rex_atuin.atuin")
local config = require("rex_atuin.config")

-- 1. ISO-8601 offsets and exact UTC civil-date math ----------------------------------------
local JAN1_2026 = 1767225600
local JAN1_2026_3H = 1767236400
check("a +HH:MM offset is subtracted from UTC",
  chats.age("2026-01-01T02:00:00+02:00", JAN1_2026_3H) == "3h",
  chats.age("2026-01-01T02:00:00+02:00", JAN1_2026_3H))
check("a -HH:MM offset is added to UTC",
  chats.age("2025-12-31T19:00:00-05:00", JAN1_2026_3H) == "3h",
  chats.age("2025-12-31T19:00:00-05:00", JAN1_2026_3H))
check("civil-date math handles leap day",
  chats.age("2000-02-29T00:00:00Z", 951868800) == "24h",
  chats.age("2000-02-29T00:00:00Z", 951868800))
check("Z timestamps remain UTC",
  chats.age("2026-01-01T00:00:00Z", JAN1_2026_3H) == "3h")

-- 2. Long JSONL lines in links.load and codex_thread_titles ---------------------------------
local function decode_rec(line)
  local rec = {}
  rec.block_id = line:match('"block_id"%s*:%s*"([^"]*)"')
  rec.chat_id = line:match('"chat_id"%s*:%s*"([^"]*)"')
  local body = line:match('"names"%s*:%s*(%[.-%])')
  rec.names = {}
  if body then
    for n in body:gmatch('"([^"]*)"') do rec.names[#rec.names + 1] = n end
  end
  return rec
end

local encode_fail_id
local function encode_rec(t)
  if encode_fail_id and t.block_id == encode_fail_id then error("encode boom") end
  local names = "null"
  if type(t.names) == "table" then
    local ns = {}
    for _, n in ipairs(t.names) do ns[#ns + 1] = '"' .. tostring(n) .. '"' end
    names = "[" .. table.concat(ns, ",") .. "]"
  end
  return '{"block_id":"' .. tostring(t.block_id) .. '","chat_id":"' .. tostring(t.chat_id) .. '","names":' .. names .. '}'
end

_G.rex = {
  exec = real_exec,
  log = function() end,
  json = { decode = decode_rec, encode = encode_rec },
}

local long_id = string.rep("a", 5000)
local long_file = SCRATCH .. "/long-links.jsonl"
write_file(long_file, '{"block_id":"' .. long_id .. '","chat_id":"chat-long","names":["ok"]}\n')
local loaded = links.load(long_file)
check("links.load reads a JSONL line longer than 4KB",
  #loaded == 1 and loaded[1].block_id == long_id and loaded[1].chat_id == "chat-long",
  loaded[1] and #loaded[1].block_id)

local codex_home = SCRATCH .. "/codex"
os.execute("mkdir -p " .. shq(codex_home))
local long_title = string.rep("t", 5000)
write_file(codex_home .. "/session_index.jsonl",
  '{"id":"big-1","thread_name":"' .. long_title .. '","updated_at":"2026-01-01T00:00:00Z"}\n')
local real_getenv = os.getenv
os.getenv = function(k) if k == "CODEX_HOME" then return codex_home end return real_getenv(k) end -- luacheck: ignore 122
_G.rex = {
  log = function() end,
  json = {
    decode = function(line)
      return {
        id = line:match('"id"%s*:%s*"([^"]*)"'),
        thread_name = line:match('"thread_name"%s*:%s*"([^"]*)"'),
        updated_at = line:match('"updated_at"%s*:%s*"([^"]*)"'),
      }
    end,
  },
}
local titles, ordered = atuin.codex_thread_titles()
os.getenv = real_getenv -- luacheck: ignore 122
check("codex_thread_titles reads a line longer than 4KB",
  titles["big-1"] == long_title and ordered[1] and ordered[1].id == "big-1",
  titles["big-1"] and #titles["big-1"])

-- 3. links.save permissions, caller names, encode failure cleanup ---------------------------
_G.rex = {
  exec = real_exec,
  log = function() end,
  json = { decode = decode_rec, encode = encode_rec },
}
local perm_dir = SCRATCH .. "/perm"
local perm_file = perm_dir .. "/links.jsonl"
local rec = { block_id = "b1", chat_id = "c1", names = {} }
local saved, save_err = links.save({ rec }, perm_file)
check("links.save succeeds", saved == true and save_err == nil, save_err)
check("links.save does not mutate the caller's empty names",
  type(rec.names) == "table" and #rec.names == 0, type(rec.names))
check("links.save keeps the state directory private", file_mode(perm_dir) == 700, file_mode(perm_dir))
check("links.save keeps the links file private", file_mode(perm_file) == 600, file_mode(perm_file))

local boom_dir = SCRATCH .. "/boom"
encode_fail_id = "boom"
local pok, bres, berr = pcall(links.save, { { block_id = "boom", chat_id = "c" } }, boom_dir .. "/links.jsonl")
encode_fail_id = nil
check("a JSON encode error is returned, not raised", pok and not bres and tostring(berr):find("encode boom", 1, true), berr)
check("a JSON encode error cleans up its temp file", pok and has_tmp(boom_dir) == nil, pok and has_tmp(boom_dir))

-- 4. Session IDs from the environment include : and . ---------------------------------------
local rg_env = os.getenv
os.getenv = function(k) -- luacheck: ignore 122
  if k == "CLAUDE_CODE_SESSION_ID" or k == "REX_BLOCK" then return nil end
  return rg_env(k)
end
_G.rex = {
  log = function() end,
  exec = function(argv)
    if argv[1] == "/bin/ps" then
      return ok(" 42 1 codex REX_BLOCK=blk-env CLAUDE_CODE_SESSION_ID=abc:def.123\n")
    end
    return ok("")
  end,
}
local env_chats = links.chats_from_env({ { block_id = "blk-env" } })
os.getenv = rg_env -- luacheck: ignore 122
check("chats_from_env keeps : and . in session IDs",
  env_chats["blk-env"] and env_chats["blk-env"].chat_id == "abc:def.123",
  env_chats["blk-env"] and env_chats["blk-env"].chat_id)

-- 5. exec_capture resolves a custom atuin binary; env wrapper retries stale paths on 127 -------
local seen_custom
_G.rex = {
  log = function() end,
  exec = function(argv)
    if argv[1] == "/bin/sh" and argv[2] == "-c" and argv[3] == 'command -v "$1"' then
      return ok(argv[5] == "my-atuin-custom" and "/opt/tools/my-atuin-custom\n" or "")
    end
    if argv[1] == "/bin/test" then return fail(1, "") end
    seen_custom = argv
    return ok("[]")
  end,
}
local custom_out, custom_err = atuin.exec({ "my-atuin-custom", "kv", "list" })
check("exec_capture resolves a custom bare atuin binary",
  custom_err == nil and custom_out == "[]" and seen_custom and seen_custom[1] == "/opt/tools/my-atuin-custom",
  seen_custom and seen_custom[1])

local probes, runs = 0, {}
_G.rex = {
  log = function() end,
  exec = function(argv)
    if argv[1] == "/bin/sh" and argv[2] == "-c" and argv[3] == 'command -v "$1"' then
      probes = probes + 1
      if argv[5] == "my-stale-atuin" then
        return ok((probes == 1 and "/old/my-stale-atuin" or "/new/my-stale-atuin") .. "\n")
      end
      return ""
    end
    if argv[1] == "/bin/test" then return fail(1, "") end
    runs[#runs + 1] = argv
    if argv[3] == "/old/my-stale-atuin" then
      return fail(127, "env: '/old/my-stale-atuin': No such file or directory")
    end
    return ok("")
  end,
}
local rg_session = os.getenv
os.getenv = function(k) -- luacheck: ignore 122
  if k == "ATUIN_SESSION" then return nil end
  return rg_session(k)
end
local hist, hist_err = atuin.recent_history({ atuin_bin = "my-stale-atuin", history_limit = 1 }, "/tmp", { limit = 1 })
os.getenv = rg_session -- luacheck: ignore 122
check("recent_history retries a stale cached binary after env exit 127",
  hist_err == nil and #hist == 0 and probes == 2 and #runs == 2
    and runs[1][3] == "/old/my-stale-atuin" and runs[2][3] == "/new/my-stale-atuin",
  tostring(hist_err) .. " probes=" .. tostring(probes) .. " runs=" .. tostring(#runs))

-- 6. scripts_list keeps (tags: ...) at the end of a multi-line description -------------------
_G.rex = {
  log = function() end,
  exec = function(argv)
    if argv[2] == "scripts" then
      return ok("Available scripts:\n- two words [tags: ops, prod]\n  Description: first line\nsecond line\n- plain\n")
    end
    return ok("")
  end,
}
local scripts = atuin.scripts_list({ atuin_bin = "/fake/atuin" })
check("scripts_list puts tags after the whole description",
  scripts[1] and scripts[1].description == "first line second line (tags: ops, prod)",
  scripts[1] and scripts[1].description)

-- 7. A settings reset that cannot take the lock keeps live overrides -------------------------
local defined = {}
local rg_state = os.getenv
os.getenv = function(k) -- luacheck: ignore 122
  if k == "HOME" then return SCRATCH .. "/home" end
  if k == "XDG_STATE_HOME" then return SCRATCH .. "/state" end
  return rg_state(k)
end
_G.rex = {
  log = function() end,
  bind = function() end,
  action = function(spec) defined[spec.name] = spec end,
  exec = function(argv)
    if argv[1] == "/bin/sh" and argv[2] == "-c" and argv[4] == "rex-atuin" then
      return fail(1, "lock timeout")
    end
    return ok("")
  end,
}
local plugin = require("rex_atuin")
local acfg = plugin.setup({})
config.apply_overrides(acfg, { target = "new_window" })
local reset_res = defined.atuin_settings.run({}, { reset = true })
os.getenv = rg_state -- luacheck: ignore 122
check("a reset blocked by the settings lock keeps live overrides",
  acfg.target == "new_window" and reset_res.reset == true and reset_res.kv_error ~= nil
    and tostring(reset_res.kv_error):find("another settings change", 1, true) ~= nil,
  tostring(reset_res.kv_error) .. " target=" .. tostring(acfg.target))

print("RELIABILITY_UNIT_OK " .. passed .. " checks")
