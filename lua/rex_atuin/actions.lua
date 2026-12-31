local atuin = require("rex_atuin.atuin")
local config = require("rex_atuin.config")
local chats = require("rex_atuin.chats")
local links = require("rex_atuin.links")

local M = {}

local TERMINAL = "com.superlogical.terminal"
local SHELL = "com.superlogical.terminal.shell"

-- Returns an error when the synced settings could not be read; cfg is then unchanged.
local function sync_settings(cfg)
  local overrides, err = atuin.settings_load(cfg)
  if not overrides then return err or "unreadable" end
  config.apply_overrides(cfg, overrides)
  return nil
end

-- Linux reports a removed folder as "<path> (deleted)". The suffix is not part of the
-- path: left in, it ends up in history searches, handoff keys and new panes' folders.
local function without_deleted_mark(cwd)
  local gone = cwd:match("^(.*) %(deleted%)$")
  if gone and gone ~= "" and not chats.dir_exists(cwd) then return gone end
  return cwd
end

-- One settings change at a time: two saves of the same KV value would each write
-- what they read, losing the other's key. Rex runs actions side by side, and a
-- `rex do file.lua` or a second Rex server is another Lua state, so the lock is a
-- folder beside the links file, not a variable. A holder Rex cut off at its
-- deadline never unlocks: a lock older than LOCK_STALE seconds is taken over.
local LOCK_STALE = 40
local LOCK_SCRIPT = [=[
lock=$1 stale=$2
mkdir -p "${lock%/*}" 2>/dev/null
[ -d "${lock%/*}" ] && [ -w "${lock%/*}" ] || exit 4
tries=0 blank=0
while ! mkdir "$lock" 2>/dev/null; do
  seen=$(cat "$lock/at" 2>/dev/null)
  at=$seen
  now=$(date +%s)
  # No time yet: its holder is about to write one, unless it stays that way for 2 seconds.
  case "$at" in
    ''|*[!0-9]*)
      blank=$(( blank + 1 )) at=$now
      [ "$blank" -lt 20 ] || at=$(( now - stale )) ;;
    *) blank=0 ;;
  esac
  if [ $(( now - at )) -ge "$stale" ] && [ "$tries" -ge 3 ]; then
    # Several waiters can find it stale at once. Removing the folder would let each
    # remove the lock the one before just took, so it stays: one waiter at a time
    # checks that the time is still the stale one, and writes its own.
    if mkdir "$lock/takeover" 2>/dev/null; then
      got=1
      [ "$(cat "$lock/at" 2>/dev/null)" = "$seen" ] && date +%s > "$lock/at" && got=0
      rmdir "$lock/takeover" 2>/dev/null
      [ "$got" = 0 ] && exit 0
      blank=0
    else
      # Left by a waiter that was cut off right here.
      find "$lock/takeover" -prune -mmin +1 -exec rmdir {} \; 2>/dev/null
    fi
  fi
  tries=$(( tries + 1 ))
  [ "$tries" -ge 100 ] && exit 3
  sleep 0.1
done
date +%s > "$lock/at"
]=]

local function settings_lock_dir()
  return (links.path():gsub("/[^/]*$", "")) .. "/settings.lock"
end

-- Runs fn holding the lock and returns its result. When the lock can't be had (a
-- change still running, or a state folder that can't be written), returns that as
-- the reason the change was not saved, without running fn.
local function settings_locked(fn)
  if not (type(rex) == "table" and rex.exec ~= nil) then return fn() end
  local dir = settings_lock_dir()
  local got = rex.exec({ "/bin/sh", "-c", LOCK_SCRIPT, "rex-atuin", dir, tostring(LOCK_STALE) }, { timeout = 14 })
  -- Exit 4: the state folder can't be written, so there is nowhere to lock. The
  -- change still goes ahead, as it did before there was a lock.
  if got and got.code == 4 then return fn() end
  if not (got and got.ok) then
    return "another settings change is still running; try again"
  end
  local ok, res = pcall(fn)
  rex.exec({ "/bin/rm", "-rf", dir }, { timeout = 5 })
  if not ok then error(res, 0) end
  return res
end

local function pane_cwd(ctx)
  if not ctx or not ctx.session_id or not ctx.block_id then
    return os.getenv("PWD") or ""
  end
  local res = rex.call(TERMINAL .. ".process", {
    session_id = ctx.session_id,
    block_id = ctx.block_id,
  })
  local cwd = res and (
    res.cwd
    or (res.foreground and res.foreground.cwd)
    or (res.child and res.child.cwd)
  )
  if cwd and cwd ~= "" then
    return without_deleted_mark(cwd)
  end
  local pwd_res = rex.call(TERMINAL .. ".pwd", {
    session_id = ctx.session_id,
    block_id = ctx.block_id,
  })
  if pwd_res and pwd_res.path and pwd_res.path ~= "" then
    return pwd_res.path
  end
  return (res and res.home) or os.getenv("PWD") or ""
end

local function normalize_split(cfg)
  local dir = cfg.split_direction or "horizontal"
  local side = cfg.split_side or "after"
  if dir == "right" then
    dir, side = "horizontal", "after"
  elseif dir == "left" then
    dir, side = "horizontal", "before"
  elseif dir == "down" or dir == "below" then
    dir, side = "vertical", "after"
  elseif dir == "up" or dir == "above" then
    dir, side = "vertical", "before"
  end
  local ratio = tonumber(cfg.split_ratio) or 0.5
  if ratio > 1 then ratio = ratio / 100 end
  if ratio <= 0 or ratio >= 1 then ratio = 0.5 end
  return dir, side, ratio
end

local function compact_env(env_map)
  if type(env_map) ~= "table" then return nil end
  local clean, has_any = {}, false
  for k, v in pairs(env_map) do
    if v and v ~= "" then
      clean[k] = tostring(v)
      has_any = true
    end
  end
  return has_any and clean or nil
end

-- Rex lists at most 2000 items in one prompt; leave room for the menu rows.
-- Atuin reads a negative limit as no limit at all.
local MAX_ROWS = 1900
local function row_limit(n, default)
  n = tonumber(n)
  if not n or n ~= n then n = default end
  return math.floor(math.max(1, math.min(MAX_ROWS, n)))
end

-- A folder as typed (~, relative, trailing slash) in the form Atuin records.
local function clean_dir(path, cwd)
  if path == "~" or path:sub(1, 2) == "~/" then
    path = (os.getenv("HOME") or "") .. path:sub(2)
  elseif path:sub(1, 1) ~= "/" then
    path = (cwd or "") .. "/" .. path
  end
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return "/" .. table.concat(parts, "/")
end

-- What may be typed into: shells, and what sits between a pane and its shell
-- (`rex do` typed at the prompt, `atuin pty-proxy`).
local TYPE_INTO = {}
for name in ("sh bash zsh fish dash ash ksh mksh csh tcsh nu elvish xonsh pwsh rex atuin"):gmatch("%S+") do
  TYPE_INTO[name] = true
end

-- The program that would receive a typed command instead of a shell, or nil.
-- Nil too when Rex can't say what is running.
local function busy_with(ctx)
  local ok, p = pcall(rex.call, TERMINAL .. ".process", { session_id = ctx.session_id, block_id = ctx.block_id })
  local name = ok and type(p) == "table" and links.program_name(p.foreground) or nil
  return name and not TYPE_INTO[name] and name or nil
end

local function format_same_pane_cmd(argv, env_map, cd)
  local parts = {}
  if cd then parts[1] = "cd -- " .. atuin.shell_quote(cd) end
  local clean_env = compact_env(env_map)
  if clean_env then
    local keys = {}
    for k in pairs(clean_env) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
      parts[#parts + 1] = "export " .. k .. "=" .. atuin.shell_quote(clean_env[k])
    end
  end
  if argv and #argv > 0 then
    parts[#parts + 1] = atuin.join_argv(argv)
  end
  -- && so a failed cd never runs the command in the wrong folder.
  return table.concat(parts, " && ")
end

local function file_exists(path)
  if type(path) ~= "string" or path == "" then return false end
  local f = io.open(path, "r")
  if f then
    f:close()
    return true
  end
  return false
end

local function resolve_shell()
  local env_shell = os.getenv("SHELL")
  if file_exists(env_shell) then
    return env_shell
  end
  for _, candidate in ipairs({ "/bin/bash", "/usr/bin/bash", "/bin/zsh", "/usr/bin/zsh", "/bin/sh" }) do
    if file_exists(candidate) then
      return candidate
    end
  end
  return "/bin/sh"
end

local function build_block_options(argv, cwd, opts)
  local block_opts = { cwd = cwd }
  if argv and #argv > 0 then
    if not (opts and opts.raw_argv == true) and argv[2] ~= "-lc" then
      local shell = resolve_shell()
      block_opts.command = { shell, "-lc", "exec " .. atuin.join_argv(argv) }
    else
      block_opts.command = argv
    end
    block_opts.interactive = true
  end
  local clean_env = compact_env(opts and opts.env)
  if clean_env then
    block_opts.env = clean_env
  end
  if opts and opts.keep_open then
    block_opts.exit = { on_completion = false }
  end
  return block_opts
end

-- A typed newline runs the line, a typed tab asks the shell to complete a word (so
-- it never reaches the command), and other control bytes are editing keys: ^O runs
-- the line, ^C discards it. Bracketed paste makes the shell take text as it is. An
-- ESC inside could end the paste early, so every control byte but tab and newline
-- is dropped.
local function bracketed(text)
  return "\27[200~" .. text:gsub("[\1-\8\11-\31\127]", "") .. "\27[201~"
end

local function paste_data(command)
  if not command:find("%c") then return command end
  return bracketed(command)
end

-- A command line typed into a pane, ending in Enter. Newlines inside quotes are
-- fine typed; any other control character (a carriage return is Enter) needs the
-- paste form.
local function typed_line(cmdline)
  if cmdline:find("[\1-\9\11-\31\127]") then return bracketed(cmdline) .. "\r" end
  return cmdline .. "\r"
end

-- The target as it will be used, or an error. Called before an action saves or asks
-- anything, so a mistyped target or a missing pane costs nothing.
-- name_only: for an action that may end without opening anything (a message, a
-- paste, a pane focused elsewhere), so only the word itself is checked up front.
local function check_target(cfg, ctx, target, name_only)
  local mode = target or cfg.target or "split"
  if mode ~= "split" and mode ~= "same_pane" and mode ~= "new_window" then
    error("invalid target: " .. tostring(mode) .. " (expected split, same_pane, or new_window)", 0)
  end
  if name_only then return mode end
  if mode == "new_window" then
    if not ctx or not ctx.session_id or ctx.session_id == "" then
      error("new_window requires an active session (pass -s <session> or set REX_SESSION)", 0)
    end
  elseif not ctx or not ctx.session_id or not ctx.block_id then
    if mode == "same_pane" then error("same_pane requires an active session and block", 0) end
    error("split requires an active session and block (pass -s <session> target=new_window if outside a pane)", 0)
  end
  return mode
end

-- A picker or input that did not answer and was not cancelled: say which one, since
-- Rex's own reason is one word ("unsupported" with no app attached).
local function ui_failed(what, why)
  error(what .. " failed: " .. tostring(why or "no answer") .. " (this needs the Rex app; pass the choice as an argument to run without it)", 0)
end

local function split_or_open(cfg, ctx, target, argv, cwd, opts)
  local mode = check_target(cfg, ctx, target)
  if mode == "same_pane" then
    if not ctx or not ctx.session_id or not ctx.block_id then
      error("same_pane requires an active session and block", 0)
    end
    local busy = busy_with(ctx)
    if busy then
      error("this pane is running " .. busy .. ", not a shell; use target=split or new_window", 0)
    end
    local cd = cwd and cwd ~= "" and cwd ~= pane_cwd(ctx) and cwd or nil
    local cmdline = format_same_pane_cmd(argv, opts and opts.env, cd)
    if cmdline ~= "" then
      local _, err = rex.call(TERMINAL .. ".write", {
        session_id = ctx.session_id,
        block_id = ctx.block_id,
        args = { data = typed_line(cmdline) },
      })
      if err then error(err, 0) end
    end
    return { mode = "same_pane", block_id = ctx.block_id }
  end

  local block_opts = build_block_options(argv, cwd, opts)
  if mode == "new_window" then
    if not ctx or not ctx.session_id or ctx.session_id == "" then
      error("new_window requires an active session (pass -s <session> or set REX_SESSION)", 0)
    end
    local win, err = rex.session.new_window{
      session_id = ctx.session_id,
      layout = rex.layout.block{
        flavor = SHELL,
        options = block_opts,
      },
    }
    if err then error(err, 0) end
    return { mode = "new_window", block_id = win.block_ids and win.block_ids[1] or nil }
  end

  -- Default: same window, new split pane beside the active pane.
  if not ctx or not ctx.session_id or not ctx.block_id then
    error("split requires an active session and block (pass -s <session> target=new_window if outside a pane)", 0)
  end
  local dir, side, ratio = normalize_split(cfg)
  local split, err = rex.session.new_split{
    anchor_id = ctx.block_id,
    direction = dir,
    side = side,
    ratio = ratio,
    focus = true,
    layout = rex.layout.block{
      flavor = SHELL,
      options = block_opts,
    },
  }
  if err then error(err, 0) end
  return { mode = "split", block_id = split.block_ids and split.block_ids[1] or nil }
end

local function pick_harness(cfg, explicit, profile_opt)
  if explicit then
    if cfg.harnesses[explicit] then return explicit, cfg.harnesses[explicit] end
    local known = {}
    for name in pairs(cfg.harnesses) do known[#known + 1] = name end
    table.sort(known)
    error("unknown harness: " .. tostring(explicit) .. " (known: " .. table.concat(known, ", ") .. ")", 0)
  end
  local items = {}
  if profile_opt and profile_opt.entry and cfg.harnesses[profile_opt.entry.harness] then
    items[#items + 1] = {
      id = "__profile__",
      title = "* Active profile (" .. profile_opt.active .. "): " .. atuin.entry_id(profile_opt.entry),
      subtitle = "Launch top healthy entry from synced agent-run profile",
      icon = "bolt.fill",
    }
  end
  for _, key in ipairs(cfg.harness_order or {}) do
    local spec = cfg.harnesses[key]
    if spec then
      items[#items + 1] = {
        id = key,
        title = spec.label or key,
        subtitle = spec.subtitle or atuin.join_argv(spec.cmd or { key }),
        icon = "sparkles",
      }
    end
  end
  local chosen, why = rex.ui.pick{
    title = "Switch Coding Harness (Atuin Handoff)",
    placeholder = "Choose harness to open in a new pane",
    items = items,
  }
  if not chosen then
    if why == "cancelled" then return nil end
    ui_failed("pick harness", why)
  end
  if chosen == "__profile__" and profile_opt and profile_opt.entry then
    local e = profile_opt.entry
    return e.harness, cfg.harnesses[e.harness], e.model, profile_opt.active
  end
  return chosen, cfg.harnesses[chosen]
end

local function harness_argv(spec, key, model)
  local argv = {}
  for _, a in ipairs(spec.cmd or { key }) do argv[#argv + 1] = a end
  if model and model ~= "" and model ~= "default" then
    if key == "codex" then
      argv[#argv + 1] = "-m"
    else -- agy, opencode, gemini, claude all take --model
      argv[#argv + 1] = "--model"
    end
    argv[#argv + 1] = model
  end
  return argv
end

local function default_handoff_key(cwd)
  local slug = (cwd or ""):gsub("/+$", ""):match("([^/]+)$")
  return "handoff/" .. (slug and slug ~= "" and slug or "default")
end

local function current_rex_labels(ctx)
  if not ctx or not ctx.session_id or type(rex) ~= "table" or type(rex.session) ~= "table" or rex.session.view == nil then
    return nil, nil
  end
  local ok, view = pcall(rex.session.view, { session_id = ctx.session_id })
  if not ok or type(view) ~= "table" then
    return nil, nil
  end
  local session_label = view.label
  local window_label = nil
  if ctx.block_id and type(view.windows) == "table" then
    for _, w in ipairs(view.windows) do
      if w.focused_block_id == ctx.block_id then
        window_label = w.label
        break
      end
      if type(w.layers) == "table" then
        for _, layer in ipairs(w.layers) do
          if type(layer.blocks) == "table" then
            for _, b in ipairs(layer.blocks) do
              if b.block_id == ctx.block_id then
                window_label = w.label
                break
              end
            end
          end
          if window_label then break end
        end
      end
      if window_label then break end
    end
  end
  return session_label, window_label
end

-- settings_err: the synced settings could not be read, so a history_limit of 0 set
-- on another machine may be missing. History then stays out of synced KV.
local function save_handoff(cfg, ctx, cwd, key, harness, note, settings_err)
  local hkey = (key and key ~= "" and key) or default_handoff_key(cwd)
  local git = atuin.git_context(cwd)
  local hist = {}
  if settings_err then
    if rex.log ~= nil then
      rex.log("warn", "rex-atuin: handoff saved without recent commands, synced settings could not be read: " .. tostring(settings_err))
    end
  elseif cfg.history_limit ~= 0 then
    local herr
    hist, herr = atuin.recent_history(cfg, cwd, { limit = cfg.history_limit })
    if herr and rex.log ~= nil then
      rex.log("warn", "rex-atuin: handoff saved without recent commands, history search failed: " .. tostring(herr))
    end
  end
  local session_label, window_label = current_rex_labels(ctx)
  local payload = atuin.build_handoff_payload(cfg, {
    harness = harness,
    cwd = cwd,
    branch = git.branch,
    session_id = ctx and ctx.session_id or nil,
    block_id = ctx and ctx.block_id or nil,
    session_label = session_label,
    window_label = window_label,
    note = note,
    history = hist,
  })
  local _, err = atuin.kv_set(cfg, hkey, payload)
  return hkey, err
end

local THREAD_HARNESS_CHOICES = {
  { id = "antigravity", title = "Continue in Antigravity (agy)", subtitle = "atuin resume --in antigravity" },
  { id = "claude-code", title = "Continue in Claude Code", subtitle = "atuin resume --in claude-code" },
  { id = "codex", title = "Continue in Codex CLI", subtitle = "atuin resume --in codex" },
  { id = "grok", title = "Continue in Grok", subtitle = "atuin resume --in grok" },
  { id = "opencode", title = "Continue in OpenCode", subtitle = "atuin resume --in opencode" },
  { id = "pi", title = "Continue in Pi", subtitle = "atuin resume --in pi" },
  { id = "copilot", title = "Continue in Copilot", subtitle = "atuin resume --in copilot" },
  { id = "hermes", title = "Continue in Hermes", subtitle = "atuin resume --in hermes" },
}

local function pick_thread_harness(orig_harness, thread_id)
  local items = {
    {
      id = "__same__",
      title = "Resume in original agent" .. (orig_harness and (" (" .. orig_harness .. ")") or ""),
      subtitle = "atuin resume " .. thread_id,
      icon = "play.fill",
    },
    {
      id = "__fork__",
      title = "Fork in original agent" .. (orig_harness and (" (" .. orig_harness .. ")") or ""),
      subtitle = "atuin resume --fork " .. thread_id .. " (keeps original untouched)",
      icon = "arrow.branch",
    },
  }
  for _, h in ipairs(THREAD_HARNESS_CHOICES) do
    if h.id ~= orig_harness then
      items[#items + 1] = {
        id = h.id,
        title = h.title,
        subtitle = h.subtitle,
        icon = "arrow.triangle.branch",
      }
    end
  end
  local chosen, why = rex.ui.pick{
    title = "Resume, Fork, or Continue In...",
    placeholder = "Resume, fork, or continue with --in",
    items = items,
  }
  if not chosen then
    return nil, why
  end
  return chosen, nil
end

local RUN_TITLES = {
  split = "Run in a new split pane",
  new_window = "Run in a new window",
  same_pane = "Run in this pane",
}

local function one_line(command)
  return (tostring(command):gsub("%s*\n%s*", " ⏎ "))
end

local function sync_resume_argv(atuin_bin, dest_harness, thread_id)
  -- A handoff key can arrive before the thread. Check in the new pane,
  -- never on the Rex event loop. Only the read may trigger a sync.
  return { "/bin/sh", "-c", [=[
if ! "$1" threads show "$3" --style json >/dev/null 2>&1; then
  "$1" sync >/dev/null || exit $?
fi
exec "$1" threads resume --in "$2" "$3"
]=], "rex-atuin", atuin_bin, dest_harness, thread_id }
end

function M.define(cfg)
  if cfg.kv_handoff then
    rex.action{
      name = "atuin_switch_harness",
      title = "Atuin: New Agent Pane (KV Handoff)",
      category = "Atuin",
      description = "Save pane context to atuin kv and launch a new agent pane (or continue a thread with thread=<id>).",
    keywords = "atuin harness agent claude codex opencode gemini agy handoff switch launch",
    args = { harness = "string?", target = "string?", note = "string?", pick = "boolean?", auto = "boolean?", thread = "string?" },
    run = function(ctx, args)
      local settings_err = sync_settings(cfg)
      check_target(cfg, ctx, args.target)
      if args.thread and args.thread:sub(1, 1) == "-" then error("invalid thread id", 0) end
      local key, spec, model, via_profile
      local profile_opt
      if not args.harness then
        local profiles, active = atuin.agent_run_profiles(cfg)
        local entry = profiles and atuin.agent_run_first_entry(profiles[active])
        if entry and cfg.harnesses[entry.harness] then
          profile_opt = { active = active, entry = entry }
        end
      end
      if args.auto == true and not args.harness and not args.pick and profile_opt then
        local e = profile_opt.entry
        key, spec, model, via_profile = e.harness, cfg.harnesses[e.harness], e.model, profile_opt.active
      else
        key, spec, model, via_profile = pick_harness(cfg, args.harness, profile_opt)
      end
      if not key then return end
      local thread_harness
      if args.thread and args.thread ~= "" then
        local herr
        thread_harness, herr = atuin.normalize_thread_harness(key)
        if not thread_harness then error(herr, 0) end
      end
      local cwd = pane_cwd(ctx)
      local handoff_key, kv_err = save_handoff(cfg, ctx, cwd, nil, key, args.note, settings_err)
      if kv_err then
        if type(rex) == "table" and rex.log ~= nil then
          rex.log("warn", "rex-atuin: kv_set skipped (" .. tostring(kv_err) .. ")")
        end
        -- Nothing was saved under this key now: the new agent must not be pointed at
        -- whatever an earlier handoff left there.
        handoff_key = nil
      end
      local launch_argv
      if args.thread and args.thread ~= "" then
        launch_argv = sync_resume_argv(cfg.atuin_bin, thread_harness, args.thread)
      else
        launch_argv = harness_argv(spec, key, model)
      end
      local out = split_or_open(cfg, ctx, args.target, launch_argv, cwd, {
        env = {
          REX_ATUIN_HANDOFF_KEY = handoff_key,
          REX_ATUIN_FROM_BLOCK = ctx and ctx.block_id or "",
        },
      })
      out.harness = key
      out.model = model
      out.profile = via_profile
      out.handoff_key = handoff_key
      if kv_err then
        out.handoff_error = "handoff not saved: " .. tostring(kv_err):match("^[^\n]*")
      end
      if args.thread and args.thread ~= "" then
        out.thread_id = args.thread
      end
      return out
    end,
  }

  rex.action{
    name = "atuin_switch_profile",
    title = "Atuin: Switch Agent-Run Profile",
    category = "Atuin",
    description = "Pick the active agent-run model/harness fallback profile (synced via atuin kv namespace agent-run) and show its chain.",
    keywords = "atuin agent-run profile model harness quota fallback chain switch",
    args = { profile = "string?" },
    run = function(_, args)
      local profiles, active, err = atuin.agent_run_profiles(cfg)
      if not profiles then return { message = tostring(err) } end
      local chosen = args.profile
      if not chosen then
        local names = {}
        for name in pairs(profiles) do names[#names + 1] = name end
        table.sort(names)
        local items = {}
        for _, name in ipairs(names) do
          local ids = {}
          for _, e in ipairs(profiles[name].chain or {}) do ids[#ids + 1] = atuin.entry_id(e) end
          items[#items + 1] = {
            id = name,
            title = (name == active and "* " or "") .. name,
            subtitle = table.concat(ids, " > "),
            icon = "arrow.triangle.swap",
          }
        end
        local why
        chosen, why = rex.ui.pick{ title = "Agent-Run Profile (active: " .. active .. ")", placeholder = "Pick the active profile", items = items }
        if not chosen then
          if why == "cancelled" then return end
          ui_failed("pick profile", why)
        end
      end
      if not profiles[chosen] then
        return { message = "unknown agent-run profile: " .. tostring(chosen) }
      end
      local _, set_err = atuin.agent_run_set_active(cfg, chosen)
      if set_err then error("could not write active profile: " .. tostring(set_err), 0) end
      local ids = {}
      for _, e in ipairs(profiles[chosen].chain or {}) do ids[#ids + 1] = atuin.entry_id(e) end
      local first = atuin.agent_run_first_entry(profiles[chosen])
      return {
        profile = chosen,
        chain = ids,
        first = first and atuin.entry_id(first) or nil,
        message = "agent-run profile: " .. chosen .. " -> " .. table.concat(ids, " > "),
      }
    end,
  }

  rex.action{
    name = "atuin_handoff",
    title = "Atuin: KV Handoff",
    category = "Atuin",
    description = "Save or open a synced pane context via atuin kv (for thread continuation, use Atuin: Resume Thread).",
    keywords = "atuin kv handoff sync resume cross machine",
    args = { key = "string?", save = "boolean?", target = "string?", note = "string?", delete = "boolean?" },
    run = function(ctx, args)
      -- Atuin would read such a key as one of its own options.
      if args.key and args.key:sub(1, 1) == "-" then
        error("invalid handoff key: " .. args.key .. " (a key cannot start with -)", 0)
      end
      -- The synced settings live in the same namespace: a handoff saved or deleted
      -- under their keys would break them on every machine.
      if args.key and args.key:sub(1, #atuin.SETTINGS_PREFIX) == atuin.SETTINGS_PREFIX then
        error("invalid handoff key: " .. args.key .. " (that key holds the synced settings; use Atuin: Settings)", 0)
      end
      local settings_err = sync_settings(cfg)
      if not args.save and not args.delete then check_target(cfg, ctx, args.target) end
      local cwd = pane_cwd(ctx)
      if args.save then
        local hkey, err = save_handoff(cfg, ctx, cwd, args.key, nil, args.note, settings_err)
        if err then error(err, 0) end
        return { saved = hkey, cwd = cwd }
      end

      local chosen = args.key
      if not chosen then
        local keys, kerr = atuin.kv_list(cfg)
        if kerr then error("could not list Atuin KV handoffs: " .. tostring(kerr), 0) end
        local items = {}
        if not args.delete then
          items[#items + 1] = { id = "__save_now__", title = "Save current pane handoff now", subtitle = cwd, icon = "plus" }
        end
        for _, k in ipairs(keys) do
          if k:sub(1, #atuin.SETTINGS_PREFIX) ~= atuin.SETTINGS_PREFIX then
            items[#items + 1] = {
              id = k,
              title = k,
              subtitle = args.delete and "Delete synced atuin kv key" or "Open synced Atuin KV handoff",
              icon = args.delete and "trash" or "arrow.right.circle",
            }
          end
        end
        if args.delete and #items == 0 then
          return { message = "no Atuin KV handoffs to delete" }
        end
        local picked, why = rex.ui.pick{
          title = args.delete and "Delete Atuin KV Handoff" or "Atuin KV Handoffs",
          placeholder = args.delete and "Pick handoff key to delete" or "Pick handoff or save current",
          items = items,
        }
        if not picked then
          if why == "cancelled" then return end
          ui_failed("pick handoff", why)
        end
        if picked == "__save_now__" then
          local hkey, err = save_handoff(cfg, ctx, cwd, nil, nil, args.note, settings_err)
          if err then error(err, 0) end
          return { saved = hkey, cwd = cwd }
        end
        chosen = picked
      end

      if args.delete then
        local _, derr = atuin.kv_delete(cfg, chosen)
        if derr then error(derr, 0) end
        return {
          deleted = chosen,
          message = "deleted " .. chosen .. "; Atuin's synced record log still holds the old value, so replace any secret it contained",
        }
      end

      local payload, gerr = atuin.kv_get(cfg, chosen)
      -- `atuin kv get` prints nothing and exits 0 for a missing key.
      if not payload or payload == "" then error(gerr or ("handoff not found: " .. chosen), 0) end
      -- Only parse the header. Notes and history can contain field names.
      local header = payload:match("^(.-)\nnote=") or payload
      header = header:match("^(.-)\n## ") or header
      local saved_cwd = header:match("\ncwd=([^\n]+)")
      local target_cwd = saved_cwd or cwd
      local relative = header:match("\nhome_relative=1\nrelative_cwd=([^\n]*)")
      local home = os.getenv("HOME")
      if relative and home and home ~= "" then
        target_cwd = relative == "" and home or home .. "/" .. relative
      end
      -- Rex opens a pane with a missing folder in $HOME, and says nothing.
      if (saved_cwd or relative) and not chats.dir_exists(target_cwd) then
        error("handoff directory unavailable on this machine: " .. target_cwd, 0)
      end
      local harness = header:match("^harness=([^\n]+)") or header:match("\nharness=([^\n]+)")
      local spec = harness and cfg.harnesses[harness] or nil
      local argv = spec and harness_argv(spec, harness) or nil
      local out = split_or_open(cfg, ctx, args.target, argv, target_cwd, {
        env = { REX_ATUIN_HANDOFF_KEY = chosen },
      })
      out.resumed = chosen
      if harness and not spec then
        out.note = "the handoff names the agent " .. harness .. ", which this machine's config does not define; opened a shell in its folder"
      end
      return out
    end,
  }
  end

  rex.action{
    name = "atuin_replay",
    title = "Atuin: Search History",
    category = "Atuin",
    description = "Search Atuin shell history (atuin search) in this directory or globally, then run or paste.",
    keywords = "atuin search history failed replay command cwd global",
    args = { failed = "boolean?", target = "string?", limit = "integer?", query = "string?", global = "boolean?" },
    run = function(ctx, args)
      sync_settings(cfg)
      check_target(cfg, ctx, args.target, true)
      local cwd = pane_cwd(ctx)
      local limit = row_limit(args.limit, 30)
      local function search(query, global)
        local rows, err = atuin.recent_history(cfg, cwd, {
          failed_only = args.failed,
          limit = limit,
          query = query,
          global = global,
        })
        if err then error("atuin search failed: " .. tostring(err), 0) end
        return rows
      end
      -- Atuin prints its newest matches oldest first; the picker shows the newest on top.
      local function history_items(rows, items)
        for i = #rows, 1, -1 do
          local r = rows[i]
          items[#items + 1] = {
            id = tostring(i),
            title = one_line(r.command),
            subtitle = "exit " .. tostring(r.exit) .. "  ·  " .. tostring(r.duration),
            detail = tostring(r.time),
            icon = r.exit == 0 and "terminal" or "exclamationmark.triangle",
          }
        end
        return items
      end

      local rows = search(args.query, args.global)
      if #rows == 0 and (args.global or args.query) then
        return {
          message = args.global and "no matching Atuin history"
            or ("no matching Atuin history in " .. cwd .. " (pass global=true to search all history)"),
        }
      end
      local items = {}
      if not args.query and not args.global then
        items[1] = {
          id = "__search__",
          title = "Search all Atuin history...",
          subtitle = (#rows == 0 and "Nothing recorded in this folder; " or "") .. "atuin search across all directories and machines",
          icon = "magnifyingglass",
        }
      end
      local idx, why = rex.ui.pick{
        title = args.global and "Atuin History (all)" or ("Atuin History (" .. cwd .. ")"),
        placeholder = "Filter commands or search all",
        items = history_items(rows, items),
      }
      if not idx then
        if why == "cancelled" then return end
        ui_failed("pick history", why)
      end
      if idx == "__search__" then
        local q, qwhy = rex.ui.input{
          title = "Search Atuin History",
          placeholder = "Keywords (e.g. git rebase, docker)",
          confirm = "Search",
        }
        if not q or q:gsub("^%s+", ""):gsub("%s+$", "") == "" then
          if qwhy == "cancelled" or not qwhy then return end
          ui_failed("search input", qwhy)
        end
        rows = search(q, true)
        if #rows == 0 then return { message = "no matching Atuin history for: " .. q } end
        local swhy
        idx, swhy = rex.ui.pick{
          title = "Atuin History: " .. q,
          placeholder = "Pick a command to run or paste",
          items = history_items(rows, {}),
        }
        if not idx then
          if swhy == "cancelled" then return end
          ui_failed("pick history", swhy)
        end
      end
      local rec = rows[tonumber(idx)]
      if not rec then error("unknown history row: " .. tostring(idx), 0) end
      local target = args.target or cfg.target
      local action, awhy = rex.ui.pick{
        title = one_line(rec.command),
        items = {
          { id = "split", title = RUN_TITLES[target] or RUN_TITLES.split, icon = "rectangle.split.2x1" },
          { id = "paste", title = "Paste to current prompt (no Enter)", icon = "terminal" },
        },
      }
      if not action then
        if awhy == "cancelled" then return end
        ui_failed("pick run or paste", awhy)
      end
      if action == "paste" then
        if not ctx or not ctx.session_id or not ctx.block_id then
          error("paste requires an active session and block", 0)
        end
        local _, err = rex.call(TERMINAL .. ".write", {
          session_id = ctx.session_id,
          block_id = ctx.block_id,
          args = { data = paste_data(rec.command) },
        })
        if err then error(err, 0) end
        return { pasted = rec.command }
      end
      return split_or_open(cfg, ctx, target, { resolve_shell(), "-lc", rec.command }, cwd, { keep_open = true })
    end,
  }

  rex.action{
    name = "atuin_runbooks",
    title = "Atuin: Scripts",
    category = "Atuin",
    description = "Pick and run a synced Atuin script (atuin scripts run) in a new split pane.",
    keywords = "atuin scripts runbooks run fleet",
    args = { name = "string?", target = "string?", tag = "string?", vars = "string?", preview = "boolean?" },
    run = function(ctx, args)
      sync_settings(cfg)
      check_target(cfg, ctx, args.target)
      local cwd = pane_cwd(ctx)
      local supplied, verr = atuin.parse_vars_arg(args.vars)
      if not supplied then error(verr, 0) end
      local function has_tag(script, tag)
        for _, t in ipairs(script.tag_list or {}) do
          if t:lower() == tag:lower() then return true end
        end
        return false
      end
      local chosen = args.name
      if not chosen then
        local scripts, serr = atuin.scripts_list(cfg)
        if serr then error("could not list Atuin scripts: " .. tostring(serr), 0) end
        if args.tag then
          local filtered = {}
          for _, s in ipairs(scripts) do if has_tag(s, args.tag) then filtered[#filtered + 1] = s end end
          scripts = filtered
        end
        if #scripts == 0 then
          if args.tag then return { message = "no Atuin scripts found with tag: " .. args.tag } end
          return { message = "no Atuin scripts found (create one with `atuin scripts new`)" }
        end
        local items = {}
        for _, s in ipairs(scripts) do
          items[#items + 1] = { id = s.name, title = s.name, subtitle = s.description, icon = "play.rectangle" }
        end
        local why
        chosen, why = rex.ui.pick{ title = "Atuin Scripts / Runbooks", placeholder = "Pick a synced runbook", items = items }
        if not chosen then
          if why == "cancelled" then return end
          ui_failed("pick script", why)
        end
      end
      if chosen == "" then error("invalid script name: a name cannot be empty", 0) end
      if args.tag then
        -- Best effort: a name given directly is still checked when the list
        -- can be read; an unreadable list must not block running it. A
        -- readable list with no such script cannot confirm the tag either.
        local scripts, serr = atuin.scripts_list(cfg)
        if not serr then
          local found = false
          for _, s in ipairs(scripts) do
            if s.name == chosen then
              found = true
              if not has_tag(s, args.tag) then
                error("script " .. chosen .. " does not have tag: " .. args.tag, 0)
              end
            end
          end
          if not found then
            error("script " .. chosen .. " not found in Atuin scripts list (cannot check tag: " .. args.tag .. ")", 0)
          end
        end
      end
      local function build_argv(pairs)
        local argv = { cfg.atuin_bin, "scripts", "run" }
        for _, pair in ipairs(pairs) do
          argv[#argv + 1] = "-v"
          argv[#argv + 1] = pair.key .. "=" .. pair.value
        end
        -- "--": a script may be named like an option.
        argv[#argv + 1] = "--"
        argv[#argv + 1] = chosen
        return argv
      end
      if args.preview then
        local body, gerr = atuin.scripts_get(cfg, chosen)
        local detected = body and atuin.script_template_vars(body) or {}
        return { preview = true, script = chosen, body = body, vars = detected, command = build_argv(supplied), get_error = body and nil or gerr }
      end
      -- Prompt for template variables `scripts get` reveals, pre-filled with
      -- their `| default(...)` value. No body (older Atuin, or `scripts get`
      -- unavailable) means no prompting: run as before.
      if type(rex.ui) == "table" and rex.ui.input ~= nil then
        local body = atuin.scripts_get(cfg, chosen)
        if body then
          local supplied_keys = {}
          for _, pair in ipairs(supplied) do supplied_keys[pair.key] = true end
          for _, var in ipairs(atuin.script_template_vars(body)) do
            if not supplied_keys[var.name] then
              local value, why = rex.ui.input{
                title = "Atuin script variable: " .. var.name,
                placeholder = "Value for " .. var.name,
                value = var.default or "",
                confirm = "Use",
              }
              if value == nil then
                if why == "cancelled" then return end
                ui_failed("input " .. var.name, why)
              end
              -- An empty submission is an explicit empty value, not a request
              -- for the default: the prompt was already pre-filled with it.
              supplied[#supplied + 1] = { key = var.name, value = value }
            end
          end
        end
      end
      local out = split_or_open(cfg, ctx, args.target, build_argv(supplied), cwd, { keep_open = true })
      out.script = chosen
      return out
    end,
  }

-- The chat this pane runs (exact, from its link), or else the few likely chats:
-- same pane before, same folder and same agent, newest first. Never picks one silently.
local function current_chat(plugin_cfg, ctx, cwd, recs, rows)
  if not ctx or not ctx.block_id then return nil, {} end
  local mine = links.for_block(recs, ctx.block_id)
  -- A reused pane has several links; the open one is what it runs now, wherever
  -- it sits in the file (a chat the pane returns to keeps its old record).
  local exact
  for _, rec in ipairs(mine) do
    if rec.open then exact = rec; break end
  end
  if exact then
    local row = nil
    for _, r in ipairs(rows) do
      if r.session_id == exact.chat_id then row = r; break end
    end
    row = row or chats.lookup(plugin_cfg, exact.chat_id, exact.harness)
    if row then
      row.link, row.open = exact, true
      return row, {}
    end
  end
  local agent
  if ctx.session_id and rex.call ~= nil then
    local ok, p = pcall(rex.call, TERMINAL .. ".process", { session_id = ctx.session_id, block_id = ctx.block_id })
    agent = ok and type(p) == "table" and links.PROGRAM_HARNESS[links.program_name(p.foreground) or ""] or nil
  end
  local picked, seen = {}, {}
  local function add(r)
    if r and not seen[r.session_id] and #picked < 5 then
      seen[r.session_id] = true
      r.match = "guess"
      r.guess_from = r.guess_from or "this pane"
      picked[#picked + 1] = r
    end
  end
  for _, rec in ipairs(mine) do
    for _, r in ipairs(rows) do
      if r.session_id == rec.chat_id then add(r) end
    end
  end
  local home = os.getenv("HOME") or ""
  if cwd and cwd ~= "" and cwd ~= home then
    for _, r in ipairs(rows) do
      local dir = (r.link and r.link.start_cwd) or r.cwd
      if dir == cwd and (not agent or r.harness == agent) then add(r) end
    end
  end
  return nil, picked
end

-- Opt-in (title_as_rex_label): use the chat title as the window label, but only
-- for a label nobody chose (shell, "Window 1a2b3c4d") and a window with one open chat.
local function label_generic_windows(plugin_cfg, blocks, recs, rows)
  if not plugin_cfg.title_as_rex_label then return end
  local titles = {}
  for _, r in ipairs(rows) do
    if r.title and r.title ~= "" then titles[r.session_id] = r.title end
  end
  local open_by_block = {}
  for _, rec in ipairs(recs) do
    if rec.open then open_by_block[rec.block_id] = rec end
  end
  local per_window = {}
  for _, b in ipairs(blocks) do
    local rec = open_by_block[b.block_id]
    if rec then
      local w = per_window[b.window_id] or { blk = b, chats = {} }
      w.chats[rec.chat_id] = true
      per_window[b.window_id] = w
    end
  end
  for window_id, w in pairs(per_window) do
    local only, n = nil, 0
    for id in pairs(w.chats) do only, n = id, n + 1 end
    local title = n == 1 and titles[only] or nil
    if title and links.generic_label(w.blk.window_label) then
      pcall(rex.call, "session.set_window_label", {
        session_id = w.blk.session_id,
        window_id = window_id,
        label = atuin.clip(title:gsub("%s+", " "), 128),
      })
    end
  end
end

local function live_windows(blocks)
  local out, seen = {}, {}
  for _, b in ipairs(blocks) do
    if not seen[b.window_id] then
      seen[b.window_id] = true
      out[#out + 1] = {
        session_label = b.session_label or "",
        window_label = b.window_label or "",
        cwd = b.cwd or "",
      }
    end
  end
  return out
end

local function copy(t)
  local out = {}
  for k, v in pairs(t or {}) do out[k] = v end
  return out
end

  local resume_action
  resume_action = {
    name = "atuin_threads",
    title = "Atuin: Resume",
    category = "Atuin",
    description = "Find a chat by title, Rex name, ID, folder, agent, machine or conversation words, then go to its open pane or resume it in its start folder.",
    keywords = "atuin resume threads chats continue fork search ai agent agy codex claude grok opencode pi",
    args = {
      id = "string?", target = "string?", harness = "string?", query = "string?", fork = "boolean?", as_is = "boolean?",
      agent = "string?", host = "string?", here = "boolean?", open = "boolean?", closed = "boolean?",
      current = "boolean?", workspace = "string?", limit = "integer?",
    },
    run = function(ctx, args)
      sync_settings(cfg)
      -- Empty, as an unset shell variable leaves them, is the same as not given.
      for _, k in ipairs({ "harness", "agent", "host" }) do
        if args[k] == "" then args[k] = nil end
      end
      -- Refused before anything is listed or asked.
      if args.fork == true and args.harness and args.harness ~= "" then
        error("cannot combine fork with harness (--in)", 0)
      end
      if args.harness and args.harness ~= "" then
        local _, herr = atuin.normalize_thread_harness(args.harness)
        if herr then error(herr .. ": " .. args.harness, 0) end
      end
      -- Trimmed first: an id with a space before a dash would slip past the "-" check below
      -- and reach Atuin as an option once its lookup trims it.
      if type(args.id) == "string" then args.id = (args.id:gsub("^%s+", ""):gsub("%s+$", "")) end
      if args.id == "" then error("invalid thread id: an id cannot be empty", 0) end
      check_target(cfg, ctx, args.target, true)
      local cwd = pane_cwd(ctx)
      local blocks, complete = links.blocks()
      local ok_sweep, recs = false, nil
      -- ctx.server: the panes are another Rex server's, but the links file and ps are
      -- this machine's. A sweep would mark every local link closed.
      if not (ctx and ctx.server) then
        ok_sweep, recs = pcall(links.sweep, { blocks = blocks, complete = complete })
      end
      if not ok_sweep or type(recs) ~= "table" then recs = links.load() end
      local by_chat = links.by_chat(recs)

      local filters = { agent = args.agent, host = args.host, here = args.here, open = args.open, closed = args.closed }
      if args.workspace and args.workspace ~= "" then
        filters.here, cwd = true, clean_dir(args.workspace, cwd)
      end

      local function attach(row)
        row.link = row.link or by_chat[row.session_id]
        if row.link or row.open == nil then row.open = chats.maybe_open(row.link, row.updated_at) end
        return row
      end

      -- What this pane runs: exact from its link, else likely chats. Printed, never picked.
      if args.current then
        local rows = chats.find(cfg, "", { cwd = cwd, links = recs, filters = { here = true } })
        local cur, likely = current_chat(cfg, ctx, cwd, recs, rows)
        if cur then
          return { thread_id = cur.session_id, harness = cur.harness, title = cur.title, block_id = cur.link and cur.link.block_id }
        end
        local list = {}
        for _, r in ipairs(likely) do
          list[#list + 1] = { thread_id = r.session_id, harness = r.harness, title = r.title, updated_at = r.updated_at }
        end
        return {
          message = #list > 0 and "this pane's chat ID isn't known; likely chats, newest first (not picked)" or "this pane's chat ID isn't known and no likely chats were found",
          candidates = list,
        }
      end

      local chosen_row
      local picked = false -- chosen in the picker, so a follow-up question can be asked
      local query = args.query and args.query:gsub("^%s+", ""):gsub("%s+$", "") or ""
      local direct = args.id
      if not direct and query ~= "" and not query:find("%s") and query:sub(1, 1) ~= "-" and chats.looks_like_id(query) then
        local r = chats.lookup(cfg, query)
        if r then chosen_row = attach(r) end
      end
      if direct then
        if direct:sub(1, 1) == "-" then error("invalid thread id", 0) end
        local link = by_chat[direct]
        local r, matches, lerr = chats.lookup(cfg, direct, link and link.harness)
        if not r then
          r = link and { session_id = link.chat_id, atuin_id = link.chat_id, harness = link.harness } or nil
        end
        if not r and (args.harness or args.fork) and (matches or 0) < 2 then
          -- A handoff can arrive before the chat syncs here; --in syncs first in the new pane.
          r = { session_id = direct, atuin_id = direct }
        end
        if not r then
          if matches and matches > 1 then
            return { message = matches .. " chats have an ID starting with " .. direct .. "; use more of the ID" }
          end
          if lerr then
            return { message = "could not look up chat " .. direct .. " (atuin: " .. tostring(lerr):match("^[^\n]*") .. ")" }
          end
          return { message = "no chat with ID " .. direct }
        end
        chosen_row = attach(r)
      end

      local dest_harness = args.harness
      local do_fork = args.fork == true
      if not chosen_row then
        local max_rows = row_limit(args.limit or cfg.picker_rows, 400)
        local rows, _, ferr, capped = chats.find(cfg, query, {
          cwd = cwd,
          limit = max_rows,
          links = recs,
          filters = filters,
          windows = (query ~= "" and cfg.search_rex_titles) and live_windows(blocks) or nil,
        })
        label_generic_windows(cfg, blocks, recs, rows)
        local by_id, items = {}, {}
        local cur, likely = nil, {}
        if query == "" and not filters.here and not filters.open and not filters.closed and not filters.agent and not filters.host then
          cur, likely = current_chat(cfg, ctx, cwd, recs, rows)
          if cur then
            by_id[cur.session_id] = cur
            local it = chats.item(cfg, cur)
            it.subtitle = "This pane · " .. it.subtitle
            it.icon = "sparkles"
            items[#items + 1] = it
          end
          for _, r in ipairs(likely) do
            by_id[r.session_id] = r
            local it = chats.item(cfg, r)
            it.title = "Likely this pane? " .. it.title
            items[#items + 1] = it
          end
          items[#items + 1] = { id = "__search__", title = "Search...", subtitle = "Words combine: title, Rex name, ID, folder, agent, machine, conversation (e.g. miradita codex). Filters: agent: host: is:here is:open is:closed", icon = "magnifyingglass" }
          if cwd ~= "" then
            items[#items + 1] = { id = "__here__", title = "This folder", subtitle = cwd, icon = "folder" }
          end
          items[#items + 1] = { id = "__open__", title = "Open now", subtitle = "Chats running in a Rex pane", icon = "play.circle" }
          items[#items + 1] = { id = "__closed__", title = "Closed", subtitle = "Chats with no open pane", icon = "stop.circle" }
          items[#items + 1] = { id = "__agent__", title = "Agent...", subtitle = "Only one agent's chats", icon = "person.crop.circle" }
          items[#items + 1] = { id = "__host__", title = "Machine...", subtitle = "Only one machine's chats", icon = "desktopcomputer" }
        end
        local unfiltered = query == "" and not filters.here and not filters.open and not filters.closed and not filters.agent and not filters.host
        if #rows == 0 and unfiltered and not cur and #likely == 0 then
          local msg = "no captured Atuin threads found"
          if ferr then msg = msg .. " (atuin: " .. tostring(ferr):match("^[^\n]*") .. ")" end
          return { message = msg }
        end
        if #rows == 0 and #items == 0 then
          local msg = query ~= "" and ("no matching chats for: " .. query) or "no chats found"
          if ferr then msg = msg .. " (atuin: " .. tostring(ferr):match("^[^\n]*") .. ")" end
          return { message = msg }
        end
        for i, r in ipairs(rows) do
          if i > max_rows then break end
          if not by_id[r.session_id] then
            by_id[r.session_id] = r
            items[#items + 1] = chats.item(cfg, r)
          end
        end
        local title = "Atuin: Resume" .. (query ~= "" and (" · " .. query) or "")
        local chosen, why = rex.ui.pick{
          title = title,
          placeholder = unfiltered and "Type to narrow, or pick Search... to search everything" or "Type to narrow",
          items = items,
        }
        if not chosen then
          if why == "cancelled" then return end
          ui_failed("pick chat", why)
        end
        local again = copy(args)
        if chosen == "__search__" then
          local q, qwhy = rex.ui.input{ title = "Search chats", placeholder = "e.g. miradita codex, nucbox talus, 0cdb9339, is:open", confirm = "Search" }
          if not q or q:gsub("%s", "") == "" then
            if qwhy == "cancelled" or not qwhy then return end
            ui_failed("search input", qwhy)
          end
          again.query = q
          return resume_action.run(ctx, again)
        elseif chosen == "__here__" then
          again.here = true
          return resume_action.run(ctx, again)
        elseif chosen == "__open__" then
          again.open = true
          return resume_action.run(ctx, again)
        elseif chosen == "__closed__" then
          again.closed = true
          return resume_action.run(ctx, again)
        elseif chosen == "__agent__" or chosen == "__host__" then
          local values, seen = {}, {}
          -- An agent or machine may only be in chats older than the list above.
          local all = capped and chats.find(cfg, "", { cwd = cwd, links = recs }) or rows
          for _, r in ipairs(all) do
            local v
            if chosen == "__agent__" then v = r.harness else v = chats.host_label(cfg, r) end
            if v and not seen[v] then
              seen[v] = true
              values[#values + 1] = { id = v, title = v, subtitle = chosen == "__agent__" and "agent" or "machine" }
            end
          end
          local v, vwhy = rex.ui.pick{ title = chosen == "__agent__" and "Agent" or "Machine", items = values }
          if not v then
            if vwhy == "cancelled" then return end
            ui_failed(chosen == "__agent__" and "pick agent" or "pick machine", vwhy)
          end
          if chosen == "__agent__" then again.agent = v else again.host = v end
          return resume_action.run(ctx, again)
        end
        chosen_row, picked = by_id[chosen], true
        if not chosen_row then error("unknown chat: " .. tostring(chosen), 0) end
        if not dest_harness and not do_fork then
          local picked_harness, hwhy = pick_thread_harness(chosen_row.harness, chosen_row.session_id)
          if not picked_harness then
            if hwhy == "cancelled" then return end
            ui_failed("pick resume or fork", hwhy)
          end
          if picked_harness == "__fork__" then
            do_fork = true
          elseif picked_harness ~= "__same__" then
            dest_harness = picked_harness
          end
        end
      end

      if do_fork and dest_harness then
        error("cannot combine fork with harness (--in)", 0)
      end
      local thread_id = chosen_row.atuin_id or chosen_row.session_id
      if tostring(thread_id):sub(1, 1) == "-" then error("invalid thread id", 0) end

      -- Still open in a Rex pane: go there instead of starting a second copy.
      local link = chosen_row.link
      local plain = not do_fork and not dest_harness and not args.as_is
      local doubt -- why resuming here might start a second copy
      if plain and link and link.open and link.rex_session_id then
        local where
        for _, b in ipairs(blocks) do
          if b.block_id == link.block_id then where = b; break end
        end
        local other = ctx and ctx.session_id and link.rex_session_id ~= ctx.session_id
        -- Another session's blocks need this connection attached to it for the call.
        if other then pcall(rex.call, "session.attach", { session_id = link.rex_session_id }) end
        local fok, _, ferr = pcall(rex.call, "session.focus_block", { session_id = link.rex_session_id, block_id = link.block_id })
        if other then pcall(rex.call, "session.detach", { session_id = link.rex_session_id }) end
        if not fok then ferr = _ end
        if not ferr then
          local msg = "chat is open; focused its pane"
          if where then
            msg = string.format("chat is open in Rex session %s, window %s; focused its pane there", tostring(where.session_label), tostring(where.window_label))
          end
          return { thread_id = chosen_row.session_id, focused_block = link.block_id, session_id = link.rex_session_id, message = msg }
        end
        doubt = "this chat was last open in Rex pane " .. tostring(link.block_id) .. ", which could not be focused (" .. tostring(ferr) .. ")"
      elseif plain and chosen_row.open then
        -- Changed in the last few minutes and no open Rex pane is linked to it: it may still
        -- be running somewhere Rex can't see.
        local age = chats.age(chosen_row.updated_at)
        doubt = "this chat changed " .. (age == "now" and "just now" or (age .. " ago")) .. " and no open Rex pane is linked to it"
      end

      -- It ran on another machine: resume it there.
      if not dest_harness and not do_fork and chats.ran_elsewhere(cfg, chosen_row) then
        local label = chats.host_label(cfg, chosen_row)
        local out = { thread_id = chosen_row.session_id, host = label }
        local sid = tostring(chosen_row.session_id or "")
        if chosen_row.host_label and label:match("^[%w][%w%-_.]*$") and sid:match("^[%w][%w%-_:.]*$") then
          out.message = "this chat ran on " .. label .. "; resume it there"
          -- Both words were checked against plain-ID characters above, so the line is safe to paste.
          out.command = "rex -S " .. label .. " run -- atuin resume " .. sid
        else
          -- Without the `chat` helper only Atuin's host ID is known, not a Rex server name.
          out.message = "this chat ran on another machine (Atuin host " .. tostring(chosen_row.host)
            .. "); run `atuin resume " .. tostring(chosen_row.session_id) .. "` there"
        end
        return out
      end

      if doubt then
        if not picked then
          return {
            thread_id = chosen_row.session_id,
            message = doubt .. ", so it may still be running; run Resume again with as_is=true to resume it anyway",
          }
        end
        local answer, dwhy = rex.ui.pick{
          title = "This chat may still be running",
          placeholder = doubt,
          items = {
            { id = "fork", title = "Fork it", subtitle = "Start a copy; the original is untouched", icon = "arrow.branch" },
            { id = "resume", title = "Resume it anyway", subtitle = "Only if it isn't running somewhere else", icon = "play.fill" },
          },
        }
        if not answer then
          if dwhy == "cancelled" then return end
          ui_failed("pick fork or resume", dwhy)
        end
        do_fork = answer == "fork"
      end

      local dir = chats.start_dir(cfg, chosen_row)
      local note
      if not chats.dir_exists(dir) then
        if type(dir) == "string" and dir ~= "" then
          note = "start folder " .. dir .. " no longer exists; resumed in " .. tostring(cwd)
        end
        dir = cwd
      end
      local argv
      if dest_harness then
        local norm_harness, herr = atuin.normalize_thread_harness(dest_harness)
        if not norm_harness then error(herr, 0) end
        dest_harness = norm_harness
        argv = sync_resume_argv(cfg.atuin_bin, dest_harness, thread_id)
      elseif do_fork then
        argv = { cfg.atuin_bin, "threads", "resume", "--fork", thread_id }
      else
        argv = chats.resume_argv(cfg, chosen_row)
      end
      local out = split_or_open(cfg, ctx, args.target, argv, dir)
      out.thread_id = chosen_row.session_id
      out.cwd = dir
      out.note = note
      if dest_harness then out.harness = dest_harness end
      if do_fork then out.fork = true end
      return out
    end,
  }
  rex.action(resume_action)

  rex.action{
    name = "atuin_settings",
    title = "Atuin: Settings",
    category = "Atuin",
    description = "View and update rex-atuin settings (persisted in synced Atuin KV; takes effect immediately without reload).",
    keywords = "atuin settings config preferences split target ratio history subagents reset",
    args = { key = "string?", value = "string?", reset = "boolean?" },
    run = function(_, args)
      if not (args.reset or args.key == "reset" or (args.key and args.value ~= nil)) then
        sync_settings(cfg)
      end

      local function do_reset()
        local rerr = settings_locked(function()
          config.apply_overrides(cfg, {})
          local _, e = atuin.settings_reset(cfg)
          return e
        end)
        if rerr and type(rex) == "table" and rex.log ~= nil then
          rex.log("warn", "rex-atuin: settings reset kv_delete warning (" .. tostring(rerr) .. ")")
        end
        return {
          reset = true,
          settings = config.current_settings(cfg),
          kv_error = rerr,
          message = "rex-atuin settings reset to defaults" .. (rerr and " for now only; not saved: " .. tostring(rerr) or ""),
        }
      end

      if args.reset or args.key == "reset" then
        return do_reset()
      end

      local chosen_key = args.key
      if not chosen_key then
        local items = {}
        local overrides = cfg._overrides or {}
        for _, k in ipairs(config.SETTING_KEYS) do
          local spec = config.SETTING_SPECS[k]
          local tag = overrides[k] ~= nil and "[override] " or "[default] "
          items[#items + 1] = {
            id = k,
            title = spec.label .. ": " .. tostring(cfg[k]),
            subtitle = tag .. spec.description,
            icon = spec.icon,
          }
        end
        items[#items + 1] = {
          id = "reset",
          title = "Reset to defaults",
          subtitle = "Clear synced overrides in Atuin KV and restore init.lua defaults",
          icon = "arrow.counterclockwise",
        }
        local why
        chosen_key, why = rex.ui.pick{
          title = "Atuin Settings",
          placeholder = "Pick a setting to change",
          items = items,
        }
        if not chosen_key then
          if why == "cancelled" then return end
          ui_failed("pick setting", why)
        end
        if chosen_key == "reset" then
          return do_reset()
        end
      end

      local spec = config.SETTING_SPECS[chosen_key]
      if not spec then
        error("unknown setting: " .. tostring(chosen_key), 0)
      end

      local raw_value = args.value
      if raw_value == nil then
        if spec.kind == "integer" then
          local why
          raw_value, why = rex.ui.input{
            title = spec.label .. " (current: " .. tostring(cfg[chosen_key]) .. ")",
            placeholder = spec.description,
            value = tostring(cfg[chosen_key]),
            confirm = "Save",
          }
          if raw_value == nil then
            if why == "cancelled" then return end
            ui_failed("input " .. chosen_key, why)
          end
        else
          local items = {}
          local cur_str = tostring(cfg[chosen_key])
          for _, c in ipairs(spec.choices) do
            local active = (c.id == cur_str)
            items[#items + 1] = {
              id = c.id,
              title = (active and "* " or "") .. c.title,
              subtitle = c.subtitle,
              icon = spec.icon,
            }
          end
          local why
          raw_value, why = rex.ui.pick{
            title = spec.label .. " (current: " .. cur_str .. ")",
            placeholder = "Choose " .. chosen_key,
            items = items,
          }
          if raw_value == nil then
            if why == "cancelled" then return end
            ui_failed("pick " .. chosen_key, why)
          end
        end
      end

      local val, verr = config.validate_setting(chosen_key, raw_value)
      if verr then
        error(verr, 0)
      end

      -- Only this setting's own entry and the older all-in-one value are written.
      -- Read again first: the latter must keep the keys saved since the pickers
      -- opened, and those a newer version of the plugin wrote.
      local serr = settings_locked(function()
        local saved, load_err = atuin.settings_load(cfg)
        if saved then
          saved[chosen_key] = val
          config.apply_overrides(cfg, saved)
          local _, save_err = atuin.settings_save(cfg, saved, chosen_key)
          return save_err
        else
          -- Saving now would replace synced settings this machine never read.
          local overrides = copy(cfg._overrides)
          overrides[chosen_key] = val
          config.apply_overrides(cfg, overrides)
          return "synced settings could not be read: " .. tostring(load_err)
        end
      end)
      local message = chosen_key .. " = " .. tostring(val)
      if cfg[chosen_key] ~= val then
        message = message .. " on other machines; init.lua keeps " .. tostring(cfg[chosen_key]) .. " here"
      end
      if serr then message = message .. " for now only; not saved: " .. tostring(serr) end
      if serr and type(rex) == "table" and rex.log ~= nil then
        rex.log("warn", "rex-atuin: settings save skipped (" .. tostring(serr) .. ")")
      end

      return {
        key = chosen_key,
        value = val,
        overrides = cfg._overrides,
        settings = config.current_settings(cfg),
        kv_error = serr,
        message = message,
      }
    end,
  }
end

return M
