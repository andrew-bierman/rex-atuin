-- Regressions found by the query/handoff/JSON audit.
-- Run: lua tests/audit_unit.lua <repo root> <scratch dir>
local ROOT, SCRATCH = arg[1], arg[2]
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path
os.execute("mkdir -p '" .. SCRATCH .. "'")

local passed = 0
local function check(name, cond, detail)
  if not cond then error("FAIL " .. name .. (detail ~= nil and (": " .. tostring(detail)) or ""), 0) end
  passed = passed + 1
  print("ok   " .. name)
end

local atuin = require("rex_atuin.atuin")

-- Codex appends a line each time a chat is renamed: the last line is the newest. --------
local codex_home = SCRATCH .. "/codex"
os.execute("mkdir -p '" .. codex_home .. "'")
local fh = assert(io.open(codex_home .. "/session_index.jsonl", "w"))
fh:write('{"id":"A","thread_name":"old a","updated_at":"2026-01-01T00:00:00Z"}\n')
fh:write('{"id":"B","thread_name":"b","updated_at":"2026-02-01T00:00:00Z"}\n')
fh:write('{"id":"A","thread_name":"renamed a","updated_at":"2026-03-01T00:00:00Z"}\n')
fh:close()
local real_getenv = os.getenv
os.getenv = function(name) if name == "CODEX_HOME" then return codex_home end return real_getenv(name) end -- luacheck: ignore 122
local titles, ordered = atuin.codex_thread_titles()
os.getenv = real_getenv -- luacheck: ignore 122
check("a renamed codex chat keeps its newest title", titles.A == "renamed a", titles.A)
check("a renamed codex chat moves to the newest end of the list", ordered[1] and ordered[1].id == "A" and ordered[2].id == "B",
  ordered[1] and ordered[1].id)

-- Without rex.json the flat JSON helpers must still write valid JSON. -------------------
_G.rex = nil
local sent
local real_set, real_get = atuin.kv_set, atuin.kv_get
atuin.kv_set = function(_, _, value) sent = value; return "", nil end
atuin.settings_save({}, { note = "a\1b\8c\12d\127 é \"q\" \\ \n\t" })
atuin.kv_set = real_set
check("encoded JSON holds no raw control character", sent and not sent:find("[\1-\31]"), sent)
atuin.kv_get = function() return sent, nil end
local back = atuin.settings_load({})
atuin.kv_get = real_get
check("control characters survive an encode/decode round trip", back and back.note == "a\1b\8c\12d\127 é \"q\" \\ \n\t", back and back.note)

local escaped = "{\"k\":\"caf\\u00e9 \\ud83d\\ude00 \\b\\f\"}"
atuin.kv_get = function() return escaped, nil end
back = atuin.settings_load({})
atuin.kv_get = real_get
check("\\u escapes decode to UTF-8", back and back.k == "café 😀 \8\12", back and back.k)

-- A handoff is one argv entry of `atuin kv set`: a huge note must not push it past the limit. ---
local payload = atuin.build_handoff_payload({ history_limit = 8 }, {
  cwd = "/w", note = string.rep("n", 300000),
  history = { { exit = 0, command = "echo hi" } },
})
check("a huge note keeps the handoff under HANDOFF_BYTES", #payload <= atuin.HANDOFF_BYTES, #payload)
check("a clipped note still keeps recent commands", payload:find("[0] echo hi", 1, true) ~= nil)
local small = atuin.build_handoff_payload({ history_limit = 8 }, { cwd = "/w", note = "short\nnote" })
check("a short note is kept whole", small:find("note=short\nnote", 1, true) ~= nil)

-- A thread search that finds nothing exits 1 and prints nothing: that is no match, not a failure. ---
_G.rex = {
  exec = function() return { ok = false, code = 1, stdout = "", stderr = "" } end,
  log = function() end,
}
local hits, err = atuin.threads_search({ atuin_bin = "/bin/atuin" }, "zzz-no-such-thread", {})
check("no thread match is not an error", #hits == 0 and err == nil, err)

-- The throwaway ATUIN_SESSION is always 32 hex digits (Lua 5.1 prints negative %08x as 16). ---
local seen_session_argv
_G.rex = {
  exec = function(argv)
    if argv[1] == "/bin/sh" then return { ok = true, code = 0, stdout = "", stderr = "" } end
    if argv[1] == "/bin/test" then return { ok = false, code = 1, stdout = "", stderr = "" } end
    seen_session_argv = argv
    return { ok = true, code = 0, stdout = "", stderr = "" }
  end,
  log = function() end,
}
local real_getenv2 = os.getenv
os.getenv = function(name) if name == "ATUIN_SESSION" then return nil end return real_getenv2(name) end -- luacheck: ignore 122
local cfg = { atuin_bin = "atuin", history_limit = 8 }
atuin.recent_history(cfg, "/w", { limit = 1 })
local first_session = seen_session_argv[2]
atuin.recent_history(cfg, "/w", { limit = 1 })
local second_session = seen_session_argv[2]
os.getenv = real_getenv2 -- luacheck: ignore 122
check("ATUIN_SESSION is 32 hex digits", first_session ~= nil and first_session:match("^ATUIN_SESSION=%x+$") ~= nil and #first_session == 46, first_session)
check("each search gets a fresh ATUIN_SESSION", first_session ~= second_session, second_session)

print(string.format("AUDIT_UNIT_OK (%d checks)", passed))
