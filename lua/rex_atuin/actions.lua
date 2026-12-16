local atuin = require("rex_atuin.atuin")
local config = require("rex_atuin.config")

local M = {}

local TERMINAL = "com.superlogical.terminal"
local SHELL = "com.superlogical.terminal.shell"

local function sync_settings(cfg)
  local overrides = atuin.settings_load(cfg)
  if overrides then
    config.apply_overrides(cfg, overrides)
  end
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
    return cwd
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

local function format_same_pane_cmd(argv, env_map)
  local parts = {}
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
  return table.concat(parts, "; ")
end

local function build_block_options(argv, cwd, opts)
  local block_opts = { cwd = cwd }
  if argv and #argv > 0 then
    if not (opts and opts.raw_argv == true) and argv[2] ~= "-lc" then
      local shell = os.getenv("SHELL")
      if not shell or shell == "" then
        shell = "/bin/zsh"
      end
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

local function split_or_open(cfg, ctx, target, argv, cwd, opts)
  local mode = target or cfg.target or "split"
  if mode ~= "split" and mode ~= "same_pane" and mode ~= "new_window" then
    error("invalid target: " .. tostring(mode) .. " (expected split, same_pane, or new_window)", 0)
  end
  if mode == "same_pane" then
    if not ctx or not ctx.session_id or not ctx.block_id then
      error("same_pane requires an active session and block", 0)
    end
    local cmdline = format_same_pane_cmd(argv, opts and opts.env)
    if cmdline ~= "" then
      local _, err = rex.call(TERMINAL .. ".write", {
        session_id = ctx.session_id,
        block_id = ctx.block_id,
        args = { data = cmdline .. "\r" },
      })
      if err then error(err, 0) end
    end
    return { mode = "same_pane", block_id = ctx.block_id }
  end

  local block_opts = build_block_options(argv, cwd, opts)
  if mode == "new_window" then
    if not ctx or not ctx.session_id then
      error("new_window requires an active session", 0)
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
    error("split requires an active session and block (pass target=new_window if outside a pane)", 0)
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
  if explicit and cfg.harnesses[explicit] then
    return explicit, cfg.harnesses[explicit]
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
    error("pick harness failed: " .. tostring(why), 0)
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

local function save_handoff(cfg, ctx, cwd, key, harness, note)
  local hkey = (key and key ~= "" and key) or default_handoff_key(cwd)
  local git = atuin.git_context(cwd)
  local hist = atuin.recent_history(cfg, cwd, { limit = cfg.history_limit })
  local payload = atuin.build_handoff_payload(cfg, {
    harness = harness,
    cwd = cwd,
    branch = git.branch,
    session_id = ctx and ctx.session_id or nil,
    block_id = ctx and ctx.block_id or nil,
    note = note,
    history = hist,
  })
  local _, err = atuin.kv_set(cfg, hkey, payload)
  return hkey, err
end

local THREAD_HARNESS_CHOICES = {
  { id = "antigravity", title = "Antigravity (agy)", subtitle = "Continue in Antigravity CLI" },
  { id = "claude-code", title = "Claude Code", subtitle = "Continue in Claude Code" },
  { id = "codex", title = "Codex CLI", subtitle = "Continue in OpenAI Codex CLI" },
  { id = "opencode", title = "OpenCode", subtitle = "Continue in OpenCode" },
  { id = "pi", title = "Pi", subtitle = "Continue in Pi" },
  { id = "copilot", title = "Copilot", subtitle = "Continue in GitHub Copilot CLI" },
  { id = "hermes", title = "Hermes", subtitle = "Continue in Hermes" },
}

local function pick_thread_harness(orig_harness, thread_id)
  local items = {
    {
      id = "__same__",
      title = "Original harness" .. (orig_harness and (" (" .. orig_harness .. ")") or ""),
      subtitle = "atuin threads resume " .. thread_id,
      icon = "play.fill",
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
    title = "Resume Thread In Harness",
    placeholder = "Keep original or convert with --in",
    items = items,
  }
  if not chosen then
    return nil, why
  end
  return chosen, nil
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

local function thread_picker_items(threads, by_id)
  local items = {}
  for _, t in ipairs(threads) do
    if by_id then by_id[t.id] = t end
    items[#items + 1] = {
      id = t.id,
      title = t.summary,
      subtitle = t.subtitle or t.id,
      icon = "bubble.left.and.bubble.right",
    }
  end
  return items
end

function M.define(cfg)
  rex.action{
    name = "atuin_switch_harness",
    title = "Atuin: Switch Coding Harness",
    category = "Atuin",
    description = "Save recent Atuin history + git context into synced KV and launch another harness in a new pane.",
    keywords = "atuin harness claude codex opencode gemini agy handoff switch",
    args = { harness = "string?", target = "string?", note = "string?", pick = "boolean?", auto = "boolean?", thread = "string?" },
    run = function(ctx, args)
      sync_settings(cfg)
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
      local cwd = pane_cwd(ctx)
      local handoff_key, kv_err = save_handoff(cfg, ctx, cwd, nil, key, args.note)
      if kv_err and type(rex) == "table" and rex.log ~= nil then
        rex.log("warn", "rex-atuin: kv_set skipped (" .. tostring(kv_err) .. ")")
      end
      local launch_argv
      if args.thread and args.thread ~= "" then
        if args.thread:sub(1, 1) == "-" then error("invalid thread id", 0) end
        local norm_harness, herr = atuin.normalize_thread_harness(key)
        if not norm_harness then error(herr, 0) end
        launch_argv = sync_resume_argv(cfg.atuin_bin, norm_harness, args.thread)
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
          error("pick profile failed: " .. tostring(why), 0)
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
    title = "Atuin: Save or Resume Cross-Machine Handoff",
    category = "Atuin",
    description = "Pick a synced Atuin KV handoff to resume here, or save the current pane state.",
    keywords = "atuin handoff sync kv resume cross machine",
    args = { key = "string?", save = "boolean?", target = "string?", note = "string?" },
    run = function(ctx, args)
      sync_settings(cfg)
      local cwd = pane_cwd(ctx)
      if args.save then
        local hkey, err = save_handoff(cfg, ctx, cwd, args.key, nil, args.note)
        if err then error(err, 0) end
        return { saved = hkey, cwd = cwd }
      end

      local chosen = args.key
      if not chosen then
        local keys = atuin.kv_list(cfg)
        local items = {
          { id = "__save_now__", title = "Save current pane handoff now", subtitle = cwd, icon = "plus" },
        }
        for _, k in ipairs(keys) do
          if k ~= atuin.SETTINGS_KEY then
            items[#items + 1] = { id = k, title = k, subtitle = "Resume synced Atuin handoff", icon = "arrow.right.circle" }
          end
        end
        local picked, why = rex.ui.pick{ title = "Atuin Handoffs", placeholder = "Pick handoff or save current", items = items }
        if not picked then
          if why == "cancelled" then return end
          error("pick handoff failed: " .. tostring(why), 0)
        end
        if picked == "__save_now__" then
          local hkey, err = save_handoff(cfg, ctx, cwd, nil, nil, args.note)
          if err then error(err, 0) end
          return { saved = hkey, cwd = cwd }
        end
        chosen = picked
      end

      local payload, gerr = atuin.kv_get(cfg, chosen)
      if not payload then error(gerr or ("handoff not found: " .. chosen), 0) end
      -- Only parse the header. Notes and history can contain field names.
      local header = payload:match("^(.-)\nnote=") or payload
      header = header:match("^(.-)\n## ") or header
      local target_cwd = header:match("\ncwd=([^\n]+)") or cwd
      local relative = header:match("\nhome_relative=1\nrelative_cwd=([^\n]*)")
      local home = os.getenv("HOME")
      if relative and home and home ~= "" then
        local local_dir = relative == "" and home or home .. "/" .. relative
        if local_dir ~= target_cwd then
          local exists = rex.exec({ "/bin/test", "-d", local_dir }, { timeout = 2 })
          if not exists or not exists.ok then
            error("handoff directory unavailable on this machine: " .. local_dir, 0)
          end
          target_cwd = local_dir
        end
      end
      local harness = header:match("^harness=([^\n]+)") or header:match("\nharness=([^\n]+)")
      local spec = harness and cfg.harnesses[harness] or nil
      local argv = spec and spec.cmd or nil
      local out = split_or_open(cfg, ctx, args.target, argv, target_cwd ~= "" and target_cwd or cwd, {
        env = { REX_ATUIN_HANDOFF_KEY = chosen },
      })
      out.resumed = chosen
      return out
    end,
  }

  rex.action{
    name = "atuin_replay",
    title = "Atuin: Replay Command from Repo History",
    category = "Atuin",
    description = "Search Atuin history scoped to this pane's directory (all or failed only) and replay it.",
    keywords = "atuin history failed replay command cwd",
    args = { failed = "boolean?", target = "string?", limit = "integer?" },
    run = function(ctx, args)
      sync_settings(cfg)
      local cwd = pane_cwd(ctx)
      local rows = atuin.recent_history(cfg, cwd, { failed_only = args.failed, limit = args.limit or 30 })
      if #rows == 0 then return { message = "no matching Atuin history in " .. cwd } end
      local items = {}
      for i, r in ipairs(rows) do
        items[#items + 1] = {
          id = tostring(i),
          title = r.command,
          subtitle = "exit " .. tostring(r.exit) .. "  ·  " .. tostring(r.duration),
          detail = tostring(r.time),
          icon = r.exit == 0 and "terminal" or "exclamationmark.triangle",
        }
      end
      local idx, why = rex.ui.pick{ title = "Atuin History (" .. cwd .. ")", placeholder = "Filter commands", items = items }
      if not idx then
        if why == "cancelled" then return end
        error(why, 0)
      end
      local rec = rows[tonumber(idx)]
      local action, awhy = rex.ui.pick{
        title = rec.command,
        items = {
          { id = "split", title = "Run in a new split pane", icon = "rectangle.split.2x1" },
          { id = "paste", title = "Paste to current prompt (no Enter)", icon = "terminal" },
        },
      }
      if not action then
        if awhy == "cancelled" then return end
        error(awhy, 0)
      end
      if action == "paste" then
        local _, err = rex.call(TERMINAL .. ".write", {
          session_id = ctx.session_id,
          block_id = ctx.block_id,
          args = { data = rec.command },
        })
        if err then error(err, 0) end
        return { pasted = rec.command }
      end
      return split_or_open(cfg, ctx, args.target or "split", { os.getenv("SHELL") or "/bin/zsh", "-lc", rec.command }, cwd, { keep_open = true })
    end,
  }

  rex.action{
    name = "atuin_runbooks",
    title = "Atuin: Run Synced Script / Runbook",
    category = "Atuin",
    description = "Pick a synced Atuin script/runbook and run it in a new split pane.",
    keywords = "atuin scripts runbooks fleet",
    args = { name = "string?", target = "string?" },
    run = function(ctx, args)
      sync_settings(cfg)
      local cwd = pane_cwd(ctx)
      local chosen = args.name
      if not chosen then
        local scripts = atuin.scripts_list(cfg)
        if #scripts == 0 then return { message = "no Atuin scripts found (create one with `atuin scripts new`)" } end
        local items = {}
        for _, s in ipairs(scripts) do
          items[#items + 1] = { id = s.name, title = s.name, subtitle = s.description, icon = "play.rectangle" }
        end
        local why
        chosen, why = rex.ui.pick{ title = "Atuin Scripts / Runbooks", placeholder = "Pick a synced runbook", items = items }
        if not chosen then
          if why == "cancelled" then return end
          error(why, 0)
        end
      end
      local argv = { cfg.atuin_bin, "scripts", "run", chosen }
      local out = split_or_open(cfg, ctx, args.target, argv, cwd, { keep_open = true })
      out.script = chosen
      return out
    end,
  }

  rex.action{
    name = "atuin_threads",
    title = "Atuin: Resume Captured Agent Thread",
    category = "Atuin",
    description = "Search or pick a captured coding-agent thread from `atuin threads` and resume it (optionally in another harness).",
    keywords = "atuin threads resume search ai harness agy codex claude",
    args = { id = "string?", target = "string?", limit = "integer?", workspace = "string?", harness = "string?", query = "string?" },
    run = function(ctx, args)
      sync_settings(cfg)
      local cwd = pane_cwd(ctx)
      local limit = args.limit or 50
      local chosen = args.id
      local dest_harness = args.harness
      if not chosen then
        local threads
        if args.query and args.query ~= "" then
          threads = atuin.threads_search(cfg, args.query, { limit = limit })
          if #threads == 0 then return { message = "no matching Atuin threads for: " .. args.query } end
        else
          threads = atuin.threads_list(cfg, { limit = limit, workspace = args.workspace })
        end
        local by_id = {}
        local items = {}
        if not (args.query and args.query ~= "") then
          items[#items + 1] = {
            id = "__search__",
            title = "Search all Atuin threads...",
            subtitle = "Full-text search across every captured thread (titles, messages, tools)",
            icon = "magnifyingglass",
          }
          if cwd ~= "" and not args.workspace then
            items[#items + 1] = {
              id = "__cwd__",
              title = "Filter to current directory (" .. cwd .. ")",
              subtitle = "List threads whose cwd is at or under this pane's directory",
              icon = "folder",
            }
          end
        end
        for _, item in ipairs(thread_picker_items(threads, by_id)) do
          items[#items + 1] = item
        end
        local why
        chosen, why = rex.ui.pick{ title = "Atuin Agent Threads", placeholder = "Pick a thread or search all", items = items }
        if not chosen then
          if why == "cancelled" then return end
          error(why, 0)
        end
        if chosen == "__search__" then
          local q, qwhy = rex.ui.input{
            title = "Search Atuin Threads",
            placeholder = "Keywords (e.g. macos tiling, runtime.lua)",
            confirm = "Search",
          }
          if not q or q:gsub("^%s+", ""):gsub("%s+$", "") == "" then
            if qwhy == "cancelled" or not qwhy then return end
            error(qwhy, 0)
          end
          local found = atuin.threads_search(cfg, q, { limit = limit })
          if #found == 0 then return { message = "no matching Atuin threads for: " .. q } end
          by_id = {}
          local swhy
          chosen, swhy = rex.ui.pick{
            title = "Atuin Thread Search: " .. q,
            placeholder = "Pick a matching thread to resume",
            items = thread_picker_items(found, by_id),
          }
          if not chosen then
            if swhy == "cancelled" then return end
            error(swhy, 0)
          end
        elseif chosen == "__cwd__" then
          local scoped = atuin.threads_list(cfg, { limit = limit, workspace = cwd })
          if #scoped == 0 then return { message = "no captured Atuin threads in " .. cwd } end
          by_id = {}
          local cwhy
          chosen, cwhy = rex.ui.pick{
            title = "Atuin Threads (" .. cwd .. ")",
            placeholder = "Pick a thread to resume",
            items = thread_picker_items(scoped, by_id),
          }
          if not chosen then
            if cwhy == "cancelled" then return end
            error(cwhy, 0)
          end
        end
        if not dest_harness then
          local orig_harness = by_id[chosen] and by_id[chosen].harness or nil
          local picked_harness, hwhy = pick_thread_harness(orig_harness, chosen)
          if not picked_harness then
            if hwhy == "cancelled" then return end
            error(hwhy, 0)
          end
          if picked_harness ~= "__same__" then
            dest_harness = picked_harness
          end
        end
      end
      if chosen:sub(1, 1) == "-" then error("invalid thread id", 0) end
      local argv
      if dest_harness then
        local norm_harness, herr = atuin.normalize_thread_harness(dest_harness)
        if not norm_harness then error(herr, 0) end
        dest_harness = norm_harness
        argv = sync_resume_argv(cfg.atuin_bin, dest_harness, chosen)
      else
        argv = { cfg.atuin_bin, "threads", "resume", chosen }
      end
      local out = split_or_open(cfg, ctx, args.target, argv, cwd)
      out.thread_id = chosen
      if dest_harness then
        out.harness = dest_harness
      end
      return out
    end,
  }

  rex.action{
    name = "atuin_settings",
    title = "Atuin: Settings",
    category = "Atuin",
    description = "View and update rex-atuin settings (persisted in synced Atuin KV; takes effect immediately without reload).",
    keywords = "atuin settings config preferences split target ratio history subagents reset",
    args = { key = "string?", value = "string?", reset = "boolean?" },
    run = function(_, args)
      sync_settings(cfg)

      local function do_reset()
        config.apply_overrides(cfg, {})
        local _, rerr = atuin.settings_reset(cfg)
        if rerr and type(rex) == "table" and rex.log ~= nil then
          rex.log("warn", "rex-atuin: settings reset kv_delete warning (" .. tostring(rerr) .. ")")
        end
        return {
          reset = true,
          settings = config.current_settings(cfg),
          kv_error = rerr,
          message = "rex-atuin settings reset to defaults",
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
          error("pick setting failed: " .. tostring(why), 0)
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
            default = tostring(cfg[chosen_key]),
            confirm = "Save",
          }
          if raw_value == nil then
            if why == "cancelled" then return end
            error("input " .. chosen_key .. " failed: " .. tostring(why), 0)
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
            error("pick " .. chosen_key .. " failed: " .. tostring(why), 0)
          end
        end
      end

      local val, verr = config.validate_setting(chosen_key, raw_value)
      if verr then
        error(verr, 0)
      end

      local next_overrides = {}
      for k, v in pairs(cfg._overrides or {}) do
        next_overrides[k] = v
      end
      next_overrides[chosen_key] = val
      config.apply_overrides(cfg, next_overrides)

      local _, serr = atuin.settings_save(cfg, cfg._overrides)
      if serr and type(rex) == "table" and rex.log ~= nil then
        rex.log("warn", "rex-atuin: settings save skipped (" .. tostring(serr) .. ")")
      end

      return {
        key = chosen_key,
        value = val,
        overrides = cfg._overrides,
        settings = config.current_settings(cfg),
        kv_error = serr,
        message = chosen_key .. " = " .. tostring(val),
      }
    end,
  }
end

return M
