-- Atuin: Doctor. Says why Resume, Scripts, Replay or Settings is not working.
--
-- The plugin leans on things outside itself: an Atuin the Rex server can find, its
-- subcommands, its stores, captured threads and a writable links file. Each check makes
-- the same read-only call an action makes and says what it found, with the fix.
-- Nothing is changed, and no command, chat or saved KV value is ever printed.
local atuin = require("rex_atuin.atuin")
local chats = require("rex_atuin.chats")
local config = require("rex_atuin.config")
local links = require("rex_atuin.links")

local M = {}

-- The actions the plugin defines, for spotting a key bound to a name it does not.
M.ACTIONS = {
  atuin_threads = true,
  atuin_replay = true,
  atuin_runbooks = true,
  atuin_settings = true,
  atuin_doctor = true,
}
-- Only defined with kv_handoff = true.
M.KV_ACTIONS = { atuin_switch_harness = true, atuin_switch_profile = true, atuin_handoff = true }

-- Seconds for one Atuin call. All of them together must fit in the time Rex gives an action.
local TIMEOUT = 4
local SETTINGS_TIMEOUT = 5
-- The first Atuin with `threads resume --in`, which harness= needs.
local FULL_MINOR = 26

local SUBCOMMANDS = {
  { name = "kv", breaks = "Atuin: Settings" },
  { name = "scripts", breaks = "Atuin: Scripts" },
  { name = "threads", breaks = "Atuin: Resume" },
}

local UPGRADE = "update Atuin (`atuin update`, or the package manager that installed it)"
local FIND_BINARY = "set atuin_bin in setup(), or REX_ATUIN_BIN where the Rex server starts, to the full path that"
  .. " `command -v atuin` prints in your shell; the Rex server's PATH can differ from your shell's"
local HUNG = "run `atuin status` in a shell; if it hangs too, another Atuin process may be holding the store"

local function ok(title, detail) return { status = "ok", title = title, detail = detail } end
local function info(title, detail) return { status = "info", title = title, detail = detail } end
local function warn(title, detail, fix) return { status = "warn", title = title, detail = detail, fix = fix } end
local function fail(title, detail, fix) return { status = "fail", title = title, detail = detail, fix = fix } end

-- The first line that says something: some errors open with a bare "Error:".
local function first_line(text)
  for line in tostring(text or ""):gsub("\27%[[%d;]*m", ""):gmatch("[^\r\n]+") do
    local clean = line:gsub("^%s+", ""):gsub("%s+$", "")
    if clean ~= "" and clean ~= "Error:" then return atuin.clip(clean, 200) end
  end
  return "no output"
end

local function timed_out(err)
  return tostring(err):find("^timed out") ~= nil
end

-- Why a history or chat call failed, in Atuin's words. A call that fails with nothing on
-- stderr leaves what it printed as the reason: a history record (tab-separated) or a
-- JSON document. Those are the user's commands and chats, so they are not repeated.
local function reason(err)
  local text = tostring(err or "")
  if text:find("\t", 1, true) or text:find("^%s*[%[{]") then return "it failed without saying why" end
  return first_line(text)
end

local function run_atuin(st, ...)
  return atuin.exec({ st.cfg.atuin_bin, ... }, { timeout = TIMEOUT })
end

local function not_checked(title, why)
  return info(title, "not checked: " .. why)
end

-- Checks ---------------------------------------------------------------------
-- Each takes the state of this run and returns a result. st.stalled is set when Atuin
-- let a call time out: the plugin calls that take no timeout of their own are then
-- left out, or one hung store would use up the action's whole time.

local function check_binary(st)
  local out, err = run_atuin(st, "--version")
  if not out then
    local bin = tostring(st.cfg.atuin_bin)
    if timed_out(err) then
      return fail("Atuin does not answer", "`" .. bin .. " --version` " .. first_line(err), HUNG)
    end
    return fail("Atuin does not run", bin .. ": " .. first_line(err), FIND_BINARY)
  end
  st.atuin_ok = true
  local where = tostring(atuin.resolve_bin(st.cfg.atuin_bin))
  local major, minor = out:match("(%d+)%.(%d+)")
  if not major then
    return warn("Atuin version unknown", where .. " --version printed: " .. first_line(out),
      "check that atuin_bin names the Atuin CLI, version 18 or later")
  end
  major, minor = tonumber(major), tonumber(minor)
  local detail = first_line(out) .. " at " .. where
  if major < 18 then
    return fail("Atuin is too old", detail .. "; the plugin needs 18.x", UPGRADE)
  end
  if major == 18 and minor < FULL_MINOR then
    return warn("Atuin is older than 18." .. FULL_MINOR,
      detail .. "; continuing a chat in another agent (harness=) needs 18." .. FULL_MINOR, UPGRADE)
  end
  return ok("Atuin runs", detail)
end

local function check_subcommands(st)
  local lacking = {}
  for _, sub in ipairs(SUBCOMMANDS) do
    local out, err = run_atuin(st, sub.name, "--help")
    if not out then
      if timed_out(err) then
        st.stalled = true
        return fail("Atuin does not answer", "`atuin " .. sub.name .. " --help` " .. first_line(err), HUNG)
      end
      st.missing[sub.name] = true
      lacking[#lacking + 1] = "`atuin " .. sub.name .. "` (" .. sub.breaks .. " needs it)"
    end
  end
  if #lacking > 0 then
    return fail("Atuin lacks subcommands", "missing: " .. table.concat(lacking, ", "), UPGRADE)
  end
  return ok("Atuin has the subcommands", "kv, scripts and threads")
end

local function check_settings(st)
  if st.missing.kv then return not_checked("Synced settings", "this Atuin has no `atuin kv`") end
  local saved, err = atuin.settings_load(st.cfg, { timeout = SETTINGS_TIMEOUT })
  if not saved then
    local show = "atuin kv get --namespace " .. atuin.shell_quote(st.cfg.kv_namespace) .. " " .. atuin.SETTINGS_KEY
    if timed_out(err) then
      st.stalled = true
      return fail("Synced settings can't be read", "Atuin's KV store " .. first_line(err)
        .. "; actions use the init.lua values and changes are not saved", HUNG)
    end
    if tostring(err):find("^invalid JSON") then
      return fail("Synced settings are damaged", first_line(err) .. "; actions use the init.lua values",
        "run `rex do atuin_settings reset=true` to clear them")
    end
    -- What Atuin said is left out: when it fails, that can hold part of the value.
    return fail("Synced settings can't be read", "`atuin kv get` failed; actions use the init.lua values and changes are not saved",
      "run `" .. show .. "` in a shell to see why")
  end
  -- Names only. The values are the user's, and validate_setting's message repeats them.
  local set, bad = {}, {}
  local pinned = false
  for _, key in ipairs(config.SETTING_KEYS) do
    if saved[key] ~= nil then
      local val = config.validate_setting(key, saved[key])
      if val == nil then
        bad[#bad + 1] = key
      elseif key == "history_limit" and type(st.cfg._base) == "table" and st.cfg._base.history_limit == 0 then
        -- As config.apply_overrides has it: init.lua's history_limit = 0 is never overridden.
        pinned = true
      else
        set[#set + 1] = key
      end
    end
  end
  if #bad > 0 then
    return warn("Some synced settings are ignored", "invalid value saved for: " .. table.concat(bad, ", "),
      "set them again in Atuin: Settings")
  end
  local detail = #set > 0 and ("set over init.lua: " .. table.concat(set, ", ")) or "none set; the init.lua values apply"
  if pinned then
    detail = detail .. "; a saved history_limit is not used, because init.lua sets history_limit = 0"
  end
  return ok("Synced settings can be read", detail)
end

local function decode_list(out)
  -- Nothing printed is no chats, as chats.lua reads it: not an Atuin that needs updating.
  if not out:find("%S") then return {} end
  if type(rex) == "table" and type(rex.json) == "table" and rex.json.decode ~= nil then
    local decoded, doc = pcall(rex.json.decode, out)
    if decoded and type(doc) == "table" then return doc end
  end
  return out:find("^%s*%[%s*%]%s*$") and {} or nil
end

local function check_threads(st)
  if st.missing.threads then return not_checked("Captured chats", "this Atuin has no `atuin threads`") end
  local out, err = run_atuin(st, "threads", "list", "--limit", "1", "--style", "json")
  if not out then
    if timed_out(err) then st.stalled = true end
    return fail("Chats can't be listed", "atuin threads: " .. reason(err),
      "Atuin's threads need its daemon: start it with `atuin daemon start` and check `atuin daemon status`")
  end
  local list = decode_list(out)
  if not list then
    return fail("Chats can't be listed", "`atuin threads list --style json` did not print a list", UPGRADE)
  end
  if #list == 0 then
    return warn("No captured chats", "Atuin: Resume has nothing to show yet",
      "set `enabled = true` under [threads] and [daemon] in Atuin's config.toml and restart the daemon;"
        .. " for chats from another machine, run `atuin sync` there and then here")
  end
  if st.stalled then return ok("Captured chats found", "whether any ran on this machine was not checked") end
  local started = os.time()
  local here = chats.local_host(st.cfg, true)
  if os.time() - started >= TIMEOUT then st.stalled = true end
  if here then return ok("Captured chats found", "some ran on this machine") end
  if st.cfg._no_local_threads then
    return ok("Captured chats found", "all from other machines; this machine has no chats of its own yet")
  end
  return ok("Captured chats found", "could not tell whether any ran on this machine")
end

local function check_history(st)
  if st.stalled then return not_checked("Shell history", "Atuin let another call time out") end
  local entries, err = atuin.recent_history(st.cfg, nil, { limit = 1, global = true })
  if err then
    return fail("Shell history can't be read", "atuin search: " .. reason(err),
      "run `atuin search --limit 1` in a shell to see why; Atuin: Replay needs it")
  end
  if #entries == 0 then
    return warn("Shell history is empty", "Atuin: Replay has nothing to show yet",
      "add Atuin's shell hook (`atuin init`) and open a new shell, or run `atuin import auto`")
  end
  return ok("Shell history can be read", "Atuin: Replay has commands to show")
end

local function check_sync(st)
  local out, err = run_atuin(st, "status")
  if out then return ok("Atuin sync is set up", first_line(out)) end
  if timed_out(err) then
    return warn("Atuin sync does not answer", "`atuin status` " .. first_line(err), "check this machine's connection to the sync server")
  end
  return warn("Atuin sync is not working", first_line(err),
    "run `atuin login` (or `atuin register`), then `atuin sync`; needed only to share chats, scripts and settings between machines")
end

local function check_chat_helper(st)
  if st.cfg.chat_bin == false then
    return info("chat helper is off", "chat_bin = false; Atuin: Resume searches with Atuin")
  end
  local bin = chats.chat_bin(st.cfg)
  if bin then return info("chat helper found", bin .. "; Atuin: Resume searches with it") end
  return info("chat helper not installed", "optional; Atuin: Resume searches with Atuin")
end

local function test_path(flag, path)
  return atuin.exec({ "/bin/test", flag, path }, { timeout = TIMEOUT }) ~= nil
end

local function check_links()
  local path = links.path()
  local records, err = links.load(path)
  if err then
    return fail("Links file can't be read", first_line(err),
      "fix the permissions of " .. path .. "; until then Resume can't match closed panes to chats")
  end
  -- /bin/test is not everywhere (NixOS, Alpine, a Debian without merged /usr). Where it
  -- does not run, every answer below would read as "not there" and "not writable".
  if not test_path("-d", "/") then
    return info("Links folder not checked", path .. "; /bin/test did not run here, so whether the folder can be written is not known")
  end
  -- The folder may not exist yet: then what counts is the nearest one that does.
  local dir = path:match("^(.+)/[^/]*$") or "/"
  local at = dir
  while at ~= "/" and not test_path("-e", at) do
    at = at:match("^(.+)/[^/]+$") or "/"
  end
  if not (test_path("-d", at) and test_path("-w", at)) then
    return fail("Links can't be saved", at .. " is not a folder this user can write to",
      "make it writable, or set XDG_STATE_HOME where the Rex server starts")
  end
  if #records == 0 then
    return ok("Links can be saved", path .. "; none yet, Atuin: Resume records them when it opens")
  end
  local open, newest = 0, ""
  for _, rec in ipairs(records) do
    if rec.open then open = open + 1 end
    if type(rec.last_seen) == "string" and rec.last_seen > newest then newest = rec.last_seen end
  end
  return ok("Links can be saved", string.format("%s; %d recorded, %d open, last seen %s",
    path, #records, open, newest ~= "" and newest or "unknown"))
end

local function check_config(st)
  local cfg = st.cfg
  local unknown, legacy, bare = {}, {}, {}
  for name in pairs(cfg.keys or {}) do
    if M.KV_ACTIONS[name] then
      if not cfg.kv_handoff then legacy[#legacy + 1] = tostring(name) end
    elseif not M.ACTIONS[name] then
      unknown[#unknown + 1] = tostring(name)
    end
  end
  for _, name in ipairs(cfg.harness_order or {}) do
    if not (cfg.harnesses or {})[name] then bare[#bare + 1] = tostring(name) end
  end
  table.sort(unknown)
  table.sort(legacy)
  local said, fixes = {}, {}
  if #unknown > 0 then
    said[#said + 1] = "keys names actions this plugin does not have: " .. table.concat(unknown, ", ")
    fixes[#fixes + 1] = "check their spelling against `rex actions`"
  end
  if #legacy > 0 then
    said[#said + 1] = "keys names actions that are off: " .. table.concat(legacy, ", ")
    fixes[#fixes + 1] = "set kv_handoff = true or remove their keys"
  end
  if #bare > 0 then
    said[#said + 1] = "harness_order names no harness for: " .. table.concat(bare, ", ")
    fixes[#fixes + 1] = "add them to harnesses or take them out"
  end
  if #said > 0 then
    return warn("setup() options need a look", table.concat(said, "; "), table.concat(fixes, "; "))
  end
  return ok("setup() options are consistent", "keys and harness_order name things that exist")
end

local function check_plugin(st)
  -- Read when the action runs: rex_atuin loads this module, so it can't be required above.
  local version = tostring(require("rex_atuin").version)
  if version == "0.0.0" then version = "0.0.0 (installed from a branch, not a release)" end
  local detail = version .. ", " .. tostring(_VERSION)
  if st.ctx.server then
    detail = detail .. "; this pane is on another Rex server, but these checks are about this machine"
  end
  return info("rex-atuin", detail)
end

-- In the order they run: Atuin's own calls first, each telling the next what to skip.
-- atuin = true: the check needs an Atuin that runs.
local CHECKS = {
  { id = "binary", name = "Atuin", run = check_binary },
  { id = "subcommands", name = "Atuin subcommands", run = check_subcommands, atuin = true },
  { id = "settings", name = "Synced settings", run = check_settings, atuin = true },
  { id = "threads", name = "Captured chats", run = check_threads, atuin = true },
  { id = "history", name = "Shell history", run = check_history, atuin = true },
  { id = "sync", name = "Atuin sync", run = check_sync, atuin = true },
  { id = "chat", name = "chat helper", run = check_chat_helper },
  { id = "links", name = "Links file", run = check_links },
  { id = "config", name = "setup() options", run = check_config },
  { id = "plugin", name = "rex-atuin", run = check_plugin },
}

local ORDER = { "fail", "warn", "ok", "info" }
local MARKS = {
  fail = { label = "Problem: ", icon = "xmark.octagon" },
  warn = { label = "Warning: ", icon = "exclamationmark.triangle" },
  ok = { label = "OK: ", icon = "checkmark.circle" },
  info = { label = "", icon = "info.circle" },
}

local function run_check(st, spec)
  if spec.atuin and not st.atuin_ok then return not_checked(spec.name, "Atuin does not run") end
  -- One check that breaks must not take the others' answers with it.
  local ran, res = pcall(spec.run, st)
  if not ran then return fail(spec.name .. " could not be checked", first_line(res)) end
  return res
end

local function count(n, one, many)
  return n .. " " .. (n == 1 and one or many)
end

local function describe(c)
  return c.detail .. (c.fix and (". Fix: " .. c.fix) or "")
end

-- Runs every check, or only args.check. Returns { ok, checks, message }, problems first.
function M.report(cfg, ctx, only)
  local wanted
  if only then
    local ids = {}
    for _, spec in ipairs(CHECKS) do
      ids[#ids + 1] = spec.id
      if spec.id == only then wanted = spec end
    end
    if not wanted then
      error("unknown check: " .. tostring(only) .. " (expected " .. table.concat(ids, ", ") .. ")", 0)
    end
  end

  local st = { cfg = cfg, ctx = ctx or {}, missing = {}, atuin_ok = false, stalled = false }
  local found = { fail = {}, warn = {}, ok = {}, info = {} }
  for _, spec in ipairs(CHECKS) do
    local asked = not wanted or spec == wanted
    -- A check that needs Atuin can't answer without the first one.
    if asked or (wanted.atuin and spec.id == "binary") then
      local c = run_check(st, spec)
      c.id = spec.id
      if asked or c.status == "fail" then
        local group = found[c.status]
        group[#group + 1] = c
      end
    end
  end

  local checks = {}
  for _, status in ipairs(ORDER) do
    for _, c in ipairs(found[status]) do checks[#checks + 1] = c end
  end
  return {
    ok = #found.fail == 0,
    checks = checks,
    message = #found.ok .. " ok, " .. count(#found.warn, "warning", "warnings") .. ", " .. count(#found.fail, "problem", "problems"),
  }
end

function M.run(cfg, ctx, args)
  args = args or {}
  -- Empty, as an unset shell variable leaves it, is the same as not given.
  local only = args.check ~= "" and args.check or nil
  local report = M.report(cfg, ctx, only)
  if args.print or only or type(rex) ~= "table" or rex.ui == nil or rex.ui.pick == nil then
    return report
  end

  local items = {}
  for _, c in ipairs(report.checks) do
    local mark = MARKS[c.status]
    items[#items + 1] = { id = c.id, title = mark.label .. c.title, subtitle = describe(c), icon = mark.icon }
  end
  local chosen, why = rex.ui.pick{
    title = "Atuin: Doctor · " .. report.message,
    placeholder = "Pick a check to print it in full",
    items = items,
  }
  if not chosen then
    if why == "cancelled" then return nil end
    -- No app attached to ask in. The answer is the report either way.
    return report
  end
  for _, c in ipairs(report.checks) do
    if c.id == chosen then report.message = MARKS[c.status].label .. c.title .. ": " .. describe(c) end
  end
  return report
end

function M.define(cfg)
  rex.action{
    name = "atuin_doctor",
    title = "Atuin: Doctor",
    category = "Atuin",
    description = "Check why Atuin: Resume, Scripts, Replay or Settings is not working, and how to fix it. Changes nothing.",
    keywords = "atuin doctor health check diagnose troubleshoot setup broken fix",
    args = { print = "boolean?", check = "string?" },
    run = function(ctx, args) return M.run(cfg, ctx, args) end,
  }
end

return M
