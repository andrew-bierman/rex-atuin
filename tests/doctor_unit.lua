-- Atuin: Doctor against a fake Rex and a fake Atuin: what each check says when the
-- thing it looks at works, is missing, hangs or is empty.
-- Run: lua tests/doctor_unit.lua <repo root> <scratch dir>
local ROOT, SCRATCH = arg[1], arg[2]
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path

local passed = 0
local function check(name, cond, detail)
  if not cond then error("FAIL " .. name .. (detail ~= nil and (": " .. tostring(detail)) or ""), 0) end
  passed = passed + 1
  print("ok   " .. name)
end

local STATE = SCRATCH .. "/state/rex-atuin"
os.execute("rm -rf '" .. SCRATCH .. "' && mkdir -p '" .. STATE .. "'")
local function write_file(path, text)
  local fh = assert(io.open(path, "w"))
  fh:write(text)
  fh:close()
end

-- A fake JSON decoder: the documents the fakes print, by their text.
local SETTINGS = '{"history_limit":733,"split_ratio":0.4177}'
local BAD_SETTINGS = '{"history_limit":733,"target":"SECRET-TARGET"}'
local CHATS = '[{"session_id":"chat-1","host":"host-1","title":"SECRET-TITLE"}]'
local OPEN_LINK = '{"block_id":"b1","chat_id":"chat-1","last_seen":"2026-12-20T10:00:00Z","open":true}'
local CLOSED_LINK = '{"block_id":"b2","chat_id":"chat-2","last_seen":"2026-12-21T10:00:00Z","open":false}'
local docs = {
  [SETTINGS] = function() return { history_limit = 733, split_ratio = 0.4177 } end,
  [BAD_SETTINGS] = function() return { history_limit = 733, target = "SECRET-TARGET" } end,
  [CHATS] = function() return { { session_id = "chat-1", host = "host-1", title = "SECRET-TITLE" } } end,
  ["[]"] = function() return {} end,
  [OPEN_LINK] = function() return { block_id = "b1", chat_id = "chat-1", last_seen = "2026-12-20T10:00:00Z", open = true } end,
  [CLOSED_LINK] = function() return { block_id = "b2", chat_id = "chat-2", last_seen = "2026-12-21T10:00:00Z", open = false } end,
}

local function result(out) return { ok = true, code = 0, stdout = out or "", stderr = "" } end
local function failure(err, out) return { ok = false, code = 1, stdout = out or "", stderr = err or "" } end
local function timeout(out) return { ok = false, timed_out = true, stdout = out or "", stderr = "" } end

local ATUIN = "/opt/fake/atuin"
local world, ran, defined, picked_spec, pick_answer

-- A machine where everything works. Each case then breaks one thing.
local function healthy()
  ran, picked_spec, pick_answer = {}, nil, { nil, "cancelled" }
  world = {
    programs = { atuin = ATUIN },
    paths = { ["/"] = true, [STATE] = true },
    read_only = {},
    version = result("atuin 18.28.0 (abc123)\n"),
    kv = result(SETTINGS .. "\n"),
    threads = result(CHATS),
    own_threads = result(CHATS),
    history = result("0\tt\t1s\tSECRET-COMMAND\0"),
    status = result("\nAtuin v18.28.0 - Build rev abc123\n[Local]\n"),
    help = {},
  }
end

local function exec(argv, opts)
  local line = table.concat(argv, " ")
  ran[#ran + 1] = { line = line, timeout = opts and opts.timeout }
  if argv[1] == "/bin/sh" then
    local path = world.programs[argv[5]]
    return path and result(path .. "\n") or failure("")
  end
  if argv[1] == "/bin/test" then
    if world.no_test then return nil, "fork/exec /bin/test: no such file or directory" end
    local there = world.paths[argv[3]] and argv[2] ~= "-x"
    if argv[2] == "-w" and world.read_only[argv[3]] then there = false end
    return there and result("") or failure("")
  end
  if not world.programs.atuin then
    return nil, 'exec: "atuin": executable file not found in $PATH'
  end
  -- History runs through env(1) when no pane shell gave it an ATUIN_SESSION.
  if line:find(" search ", 1, true) then return world.history end
  if argv[2] == "--version" then return world.version end
  if argv[3] == "--help" then return world.help[argv[2]] or result("Usage: atuin " .. argv[2] .. "\n") end
  if argv[2] == "kv" then return world.kv end
  if argv[2] == "threads" then
    return line:find("--this-host", 1, true) and world.own_threads or world.threads
  end
  if argv[2] == "status" then return world.status end
  error("unexpected command: " .. line)
end

local ui = {
  pick = function(spec)
    picked_spec = spec
    return pick_answer[1], pick_answer[2]
  end,
}
defined = {}
_G.rex = {
  -- A callable table, as in Rex.
  exec = setmetatable({}, { __call = function(_, argv, opts) return exec(argv, opts) end }),
  json = {
    decode = function(text)
      if not docs[text] then error("invalid JSON") end
      return docs[text]()
    end,
  },
  log = function() end,
  action = function(spec) defined[spec.name] = spec end,
  bind = function() end,
  call = function() return {} end,
  ui = ui,
}

local config = require("rex_atuin.config")
local doctor = require("rex_atuin.doctor")
local links = require("rex_atuin.links")
local plugin = require("rex_atuin")

local links_file = STATE .. "/links.jsonl"
links.path = function() return links_file end
write_file(links_file, OPEN_LINK .. "\n" .. CLOSED_LINK .. "\n")

local function configure(opts)
  opts = opts or {}
  -- Named here: the developer's own REX_ATUIN_BIN must not answer for the fake.
  opts.atuin_bin = opts.atuin_bin or "atuin"
  return config.merge(opts)
end

local function diagnose(opts, args)
  args = args or {}
  args.print = true
  return doctor.run(configure(opts), { session_id = "s", block_id = "b1" }, args)
end

local function find(report, id)
  for _, c in ipairs(report.checks) do
    if c.id == id then return c end
  end
  return { status = "absent", title = "", detail = "", fix = "" }
end

local function status(report, id) return find(report, id).status end

local function has(text, part) return tostring(text):find(part, 1, true) ~= nil end

-- Everything in a table as text, to look for what must not be in it.
local function dump(value)
  if type(value) ~= "table" then return tostring(value) end
  local parts = {}
  for k, v in pairs(value) do parts[#parts + 1] = tostring(k) .. "=" .. dump(v) end
  return table.concat(parts, "\n")
end

local function ran_line(part)
  for _, r in ipairs(ran) do
    if has(r.line, part) then return r end
  end
end

-- Definition ------------------------------------------------------------------
healthy()
plugin.setup({ atuin_bin = "atuin" })
check("setup defines the action", defined.atuin_doctor ~= nil)
check("setup runs no command", #ran == 0, #ran)
check("the action has a title and a description", defined.atuin_doctor.title == "Atuin: Doctor" and defined.atuin_doctor.description ~= nil)
check("its arguments are typed", defined.atuin_doctor.args.print == "boolean?" and defined.atuin_doctor.args.check == "string?")
local via_action = defined.atuin_doctor.run({}, { print = true })
check("the action returns the report", via_action.ok == true and #via_action.checks == 10, dump(via_action))

-- Healthy ---------------------------------------------------------------------
healthy()
local good = diagnose()
check("a healthy setup has no problem", good.ok == true, dump(good))
check("the message counts the results", good.message == "8 ok, 0 warnings, 0 problems", good.message)
for _, id in ipairs({ "binary", "subcommands", "settings", "threads", "history", "sync", "links", "config" }) do
  check(id .. " is ok", status(good, id) == "ok", dump(find(good, id)))
end
check("the binary check names the path and version", has(find(good, "binary").detail, ATUIN) and has(find(good, "binary").detail, "18.28.0"))
check("settings names the overridden keys", has(find(good, "settings").detail, "split_ratio, history_limit"), find(good, "settings").detail)
check("sync quotes Atuin's first line", find(good, "sync").detail == "Atuin v18.28.0 - Build rev abc123", find(good, "sync").detail)
check("links counts the records and the open ones", has(find(good, "links").detail, "2 recorded, 1 open, last seen 2026-12-21T10:00:00Z"), find(good, "links").detail)
check("a missing chat helper is not a warning", status(good, "chat") == "info" and has(find(good, "chat").title, "not installed"))
check("the plugin check names the Lua version", status(good, "plugin") == "info" and has(find(good, "plugin").detail, _VERSION))
check("print=true opens no picker", picked_spec == nil)
for _, call in ipairs({ "--version", "kv --help", "scripts --help", "threads --help", "kv get", "threads list --limit 1", "atuin status" }) do
  local r = ran_line(call)
  check("`" .. call .. "` runs with a short timeout", r and r.timeout and r.timeout <= 5, r and r.timeout)
end
for _, word in ipairs({ " set ", " delete ", " sync", " run ", "/bin/mkdir", "/bin/rm" }) do
  check("nothing runs `" .. word .. "`", ran_line(word) == nil)
end

healthy()
world.programs.chat = "/opt/fake/chat"
check("an installed chat helper is found", has(find(diagnose(), "chat").detail, "/opt/fake/chat"))
check("chat_bin = false reads as off", has(find(diagnose({ chat_bin = false }), "chat").title, "off"))

-- Binary ----------------------------------------------------------------------
healthy()
world.programs.atuin = nil
local gone = diagnose()
check("a missing binary is a problem", gone.ok == false and status(gone, "binary") == "fail")
check("the fix names atuin_bin, REX_ATUIN_BIN and the server's PATH",
  has(find(gone, "binary").fix, "atuin_bin") and has(find(gone, "binary").fix, "REX_ATUIN_BIN") and has(find(gone, "binary").fix, "PATH"))
check("problems come first", gone.checks[1].id == "binary", gone.checks[1].id)
check("a missing binary is one problem, not six", has(gone.message, "1 problem") and not has(gone.message, "1 problems"), gone.message)
check("checks that need Atuin say they did not run", status(gone, "threads") == "info" and has(find(gone, "threads").detail, "not checked"))
check("the links file is still checked", status(gone, "links") == "ok")

healthy()
world.version = timeout()
local hung = diagnose()
check("a binary that hangs is a problem", status(hung, "binary") == "fail" and has(find(hung, "binary").detail, "timed out after 4s"), find(hung, "binary").detail)
check("nothing more is asked of a binary that hangs", ran_line("status") == nil and ran_line(" search ") == nil)

for _, c in ipairs({
  { "atuin 17.2.1\n", "fail" }, { "atuin 18.0.0\n", "warn" }, { "atuin 18.25.9\n", "warn" },
  { "atuin 18.26.0\n", "ok" }, { "atuin 19.0.0\n", "ok" }, { "hello\n", "warn" },
}) do
  healthy()
  world.version = result(c[1])
  local r = diagnose()
  check("version `" .. c[1]:gsub("%s+$", "") .. "` is " .. c[2], status(r, "binary") == c[2], dump(find(r, "binary")))
end

-- Subcommands -----------------------------------------------------------------
healthy()
world.help.threads = failure("error: unrecognized subcommand 'threads'")
local lacking = diagnose()
check("a missing subcommand is a problem", status(lacking, "subcommands") == "fail")
check("it names the subcommand and the action it breaks",
  has(find(lacking, "subcommands").detail, "atuin threads") and has(find(lacking, "subcommands").detail, "Atuin: Resume"))
check("it leaves out the ones that work", not has(find(lacking, "subcommands").detail, "atuin kv"))
check("chats are not reported as a second problem", status(lacking, "threads") == "info" and has(lacking.message, "1 problem"), lacking.message)

-- Settings --------------------------------------------------------------------
healthy()
world.kv = timeout(SETTINGS)
local slow = diagnose()
check("a KV read that times out is a problem", status(slow, "settings") == "fail" and has(find(slow, "settings").detail, "timed out after 5s"), find(slow, "settings").detail)
check("history, which has no short timeout, is then left out", status(slow, "history") == "info" and ran_line(" search ") == nil)
check("chats are still checked", status(slow, "threads") == "ok" and ran_line("--this-host") == nil)

healthy()
world.kv = result("")
check("no saved settings is ok", status(diagnose(), "settings") == "ok")

healthy()
world.kv = result("not json")
check("damaged settings are a problem", status(diagnose(), "settings") == "fail" and has(find(diagnose(), "settings").fix, "reset=true"))

healthy()
world.kv = result(BAD_SETTINGS)
local invalid = diagnose()
check("an invalid saved value is a warning that names the key", status(invalid, "settings") == "warn" and has(find(invalid, "settings").detail, "target"))

-- config.apply_overrides never lets a saved history_limit replace init.lua's 0.
healthy()
local kept = find(diagnose({ history_limit = 0 }), "settings")
check("a saved history_limit is not listed as set over init.lua's 0",
  kept.status == "ok" and has(kept.detail, "set over init.lua: split_ratio;") and has(kept.detail, "history_limit = 0"), kept.detail)

-- Chats -----------------------------------------------------------------------
healthy()
world.threads, world.own_threads = result("[]"), result("[]")
local none = diagnose()
check("no captured chats is a warning", none.ok == true and status(none, "threads") == "warn", dump(find(none, "threads")))
check("the fix says how to capture them", has(find(none, "threads").fix, "[threads]") and has(find(none, "threads").fix, "atuin sync"))

healthy()
world.own_threads = result("[]")
check("a machine with no chats of its own is said", has(find(diagnose(), "threads").detail, "no chats of its own yet"))

healthy()
world.threads = failure("Error:\n  failed to connect to the daemon\n")
local down = diagnose()
check("a daemon that is down is a problem", status(down, "threads") == "fail" and has(find(down, "threads").detail, "failed to connect"), find(down, "threads").detail)
check("the fix names the daemon", has(find(down, "threads").fix, "atuin daemon"))

healthy()
world.threads = result("a warning, not a list")
check("a list that can't be read is a problem", status(diagnose(), "threads") == "fail")

healthy()
world.threads = result("\n")
local blank = find(diagnose(), "threads")
check("a list that prints nothing is no chats, not an Atuin to update", blank.status == "warn" and has(blank.title, "No captured chats"), dump(blank))

-- History and sync --------------------------------------------------------------
healthy()
world.history = failure("")
check("empty history is a warning", status(diagnose(), "history") == "warn")
healthy()
world.history = failure("database is locked")
check("unreadable history is a problem", status(diagnose(), "history") == "fail" and has(find(diagnose(), "history").detail, "database is locked"))

healthy()
world.status = failure("Error: You are not logged in to a sync server - cannot show sync status")
local out = diagnose()
check("a logged-out Atuin is a warning in its own words", out.ok == true and status(out, "sync") == "warn" and has(find(out, "sync").detail, "not logged in"))

-- Links file ------------------------------------------------------------------
healthy()
write_file(SCRATCH .. "/plain", "a file, not a folder\n")
links_file = SCRATCH .. "/plain/links.jsonl"
local unreadable = diagnose()
check("a links file that can't be read is a problem", status(unreadable, "links") == "fail" and unreadable.ok == false, dump(find(unreadable, "links")))

healthy()
links_file = SCRATCH .. "/state/new/deeper/links.jsonl"
world.paths[SCRATCH .. "/state"] = true
check("a folder that is not there yet is ok when it can be made", status(diagnose(), "links") == "ok", dump(find(diagnose(), "links")))
world.read_only[SCRATCH .. "/state"] = true
local locked = diagnose()
check("a folder that can't be made is a problem", status(locked, "links") == "fail" and has(find(locked, "links").detail, SCRATCH .. "/state"))
links_file = STATE .. "/links.jsonl"

healthy()
world.no_test = true
local untested = diagnose()
check("where /bin/test does not run, the folder is not called unwritable",
  untested.ok == true and status(untested, "links") == "info" and has(find(untested, "links").detail, "/bin/test"), dump(find(untested, "links")))

healthy()
local real_load = links.load
links.load = function() error("boom", 0) end
local broken = diagnose()
links.load = real_load
check("a check that raises is a problem and the rest still answer", status(broken, "links") == "fail" and has(find(broken, "links").detail, "boom") and status(broken, "config") == "ok")

-- Options ---------------------------------------------------------------------
healthy()
local bound = diagnose({ keys = { atuin_thread = "ctrl+a", atuin_doctor = "ctrl+d", atuin_handoff = "ctrl+h" }, harness_order = { "claude", "nope" } })
local options = find(bound, "config")
check("setup() options that name nothing are a warning", options.status == "warn")
check("an unknown action name is listed", has(options.detail, "does not have: atuin_thread;"), options.detail)
check("the doctor's own name is known", not has(options.detail, "atuin_doctor"), options.detail)
check("a legacy action without kv_handoff is listed", has(options.detail, "off: atuin_handoff"), options.detail)
check("a harness that is not defined is listed", has(options.detail, "no harness for: nope"), options.detail)
check("with kv_handoff the legacy action is fine", status(diagnose({ kv_handoff = true, keys = { atuin_handoff = "ctrl+h" } }), "config") == "ok")

-- One check -------------------------------------------------------------------
healthy()
local one = doctor.run(configure(), {}, { check = "links" })
check("check= runs only that check", #one.checks == 1 and one.checks[1].id == "links" and ran_line("--version") == nil)
check("check= opens no picker", picked_spec == nil)
healthy()
world.programs.atuin = nil
one = doctor.run(configure(), {}, { check = "threads" })
check("a check that needs Atuin reports that it does not run", one.ok == false and status(one, "binary") == "fail" and #one.checks == 2)
local known, kerr = pcall(doctor.run, configure(), {}, { check = "nope" })
check("an unknown check is refused with the names", not known and has(kerr, "unknown check: nope") and has(kerr, "threads"), kerr)

-- Picker ----------------------------------------------------------------------
healthy()
world.status = failure("offline")
world.help.scripts = failure("no such subcommand")
check("a cancelled picker returns nothing", doctor.run(configure(), {}, {}) == nil)
check("the picker lists problems, then warnings", picked_spec.items[1].id == "subcommands" and picked_spec.items[2].id == "sync")
check("its title counts the results", has(picked_spec.title, "1 warning, 1 problem"), picked_spec.title)
check("a problem shows its fix", has(picked_spec.items[1].title, "Problem: ") and has(picked_spec.items[1].subtitle, "Fix: "))
pick_answer = { "sync" }
local chosen = doctor.run(configure(), {}, {})
check("a picked check is the message", has(chosen.message, "offline") and has(chosen.message, "Fix: "), chosen.message)
pick_answer = { nil, "unsupported" }
local shown, report = pcall(doctor.run, configure(), {}, {})
check("with no app attached the report is returned", shown and type(report) == "table" and #report.checks == 10, report)
rex.ui = nil
shown, report = pcall(doctor.run, configure(), {})
check("with no UI at all the report is returned", shown and type(report) == "table" and #report.checks == 10, report)
rex.ui = ui

local remote = doctor.run(configure(), { server = "elsewhere" }, { check = "plugin" })
check("from another server's pane it says whose machine it checks", has(remote.checks[1].detail, "another Rex server"))

-- Privacy ---------------------------------------------------------------------
-- What the user saved, ran or said stays out of the report, also when Atuin fails.
local cases = {
  { "healthy", result(SETTINGS) }, { "invalid", result(BAD_SETTINGS) }, { "timed out", timeout(SETTINGS) },
  { "failed", failure("", BAD_SETTINGS) }, { "damaged", result(BAD_SETTINGS .. "x") },
}
for _, c in ipairs(cases) do
  healthy()
  world.kv = c[2]
  pick_answer = { nil, "unsupported" }
  local text = dump(doctor.run(configure(), {}, {})) .. dump(picked_spec)
  for _, secret in ipairs({ "0.4177", "SECRET" }) do
    check("no " .. secret .. " in the output when settings are " .. c[1], not has(text, secret), text)
  end
end

-- A call that fails with nothing on stderr leaves what it printed as its reason.
healthy()
world.history = failure("", "0\tt\t1s\tSECRET-COMMAND\0")
world.threads = failure("", CHATS)
local leaky = diagnose()
check("history and chats that fail that way are still problems", status(leaky, "history") == "fail" and status(leaky, "threads") == "fail", dump(leaky))
check("what they printed is not given as the reason", not has(dump(leaky), "SECRET"), dump(leaky))

print(string.format("DOCTOR_UNIT_OK (%d checks)", passed))
