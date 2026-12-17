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

local function save_handoff(cfg, ctx, cwd, key, harness, note)
  local hkey = (key and key ~= "" and key) or default_handoff_key(cwd)
  local git = atuin.git_context(cwd)
  local hist = atuin.recent_history(cfg, cwd, { limit = cfg.history_limit })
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

local function collect_rex_windows()
  if type(rex) ~= "table" or rex.call == nil or type(rex.session) ~= "table" or rex.session.view == nil then
    return {}
  end
  local ok_ls, ls = pcall(rex.call, "session.list", {})
  if not ok_ls or type(ls) ~= "table" then
    return {}
  end
  local sessions = ls.sessions or ls
  if type(sessions) ~= "table" then return {} end
  local out = {}
  for _, s in ipairs(sessions) do
    local sid = s.session_id or s.id
    if sid and sid ~= "" then
      local ok_v, view = pcall(rex.session.view, { session_id = sid })
      if ok_v and type(view) == "table" and type(view.windows) == "table" then
        local slabel = view.label or s.label or ""
        for _, w in ipairs(view.windows) do
          local block_id = w.focused_block_id
          if not block_id and type(w.layers) == "table" then
            for _, layer in ipairs(w.layers) do
              if type(layer.blocks) == "table" and layer.blocks[1] then
                block_id = layer.blocks[1].block_id
                break
              end
            end
          end
          out[#out + 1] = {
            session_id = sid,
            session_label = slabel,
            window_id = w.window_id or w.id,
            window_label = w.label or "",
            block_id = block_id,
          }
        end
      end
    end
  end
  return out
end

local function annotate_threads_with_rex(cfg, threads)
  if not cfg.search_rex_titles or #threads == 0 then
    return threads
  end
  local home = os.getenv("HOME") or ""
  local windows = collect_rex_windows()
  if #windows == 0 then return threads end
  local by_cwd = {}
  for _, w in ipairs(windows) do
    if w.window_label ~= "" and not w.window_label:match("^Window [0-9a-f]+$") then
      local w_cwd = pane_cwd({ session_id = w.session_id, block_id = w.block_id })
      if w_cwd ~= "" and w_cwd ~= home and not by_cwd[w_cwd] then
        by_cwd[w_cwd] = w.window_label
      end
    end
  end
  for _, t in ipairs(threads) do
    local label = t.cwd and by_cwd[t.cwd] or nil
    if label and not (t.subtitle or ""):find("Rex: ", 1, true) then
      t.subtitle = (t.subtitle and t.subtitle ~= "" and (t.subtitle .. " · ") or "") .. "Rex: " .. label
    end
  end
  return threads
end

local function search_threads_with_rex(cfg, query, limit)
  local hits, err = atuin.threads_search(cfg, query, { limit = limit })
  if not cfg.search_rex_titles then
    return hits, err
  end
  local terms = {}
  for w in tostring(query or ""):gmatch("%S+") do
    terms[#terms + 1] = w:lower()
  end
  if #terms == 0 then
    return hits, err
  end

  local home = os.getenv("HOME") or ""
  local windows = collect_rex_windows()
  if #windows == 0 then
    return hits, err
  end

  local seen = {}
  for _, t in ipairs(hits) do
    seen[t.id] = t
    if t.session_id and t.session_id ~= "" then seen[t.session_id] = t end
  end

  local rex_hits = {}
  for _, w in ipairs(windows) do
    local hay = ((w.session_label or "") .. " " .. (w.window_label or "")):lower()
    local matched = hay ~= " "
    for _, term in ipairs(terms) do
      if not hay:find(term, 1, true) then
        matched = false
        break
      end
    end
    if matched then
      local tag = w.window_label ~= "" and w.window_label or w.session_label
      local candidates = {}
      local w_cwd = pane_cwd({ session_id = w.session_id, block_id = w.block_id })
      if w_cwd ~= "" and w_cwd ~= home then
        for _, t in ipairs(atuin.threads_list(cfg, { workspace = w_cwd, limit = 10 })) do
          candidates[#candidates + 1] = t
        end
      end
      local label_words = {}
      for word in (w.window_label or ""):gmatch("[A-Za-z0-9]+") do
        if #word >= 3 then
          label_words[#label_words + 1] = word
        end
      end
      if #label_words > 0 then
        for _, t in ipairs(atuin.threads_search(cfg, table.concat(label_words, " "), { limit = 5 })) do
          candidates[#candidates + 1] = t
        end
      end
      for _, t in ipairs(candidates) do
        local existing = seen[t.id] or (t.session_id and seen[t.session_id])
        if existing then
          if tag ~= "" and not (existing.subtitle or ""):find("Rex: ", 1, true) then
            existing.subtitle = (existing.subtitle and existing.subtitle ~= "" and (existing.subtitle .. " · ") or "") .. "Rex: " .. tag
          end
        else
          if tag ~= "" then
            t.subtitle = (t.subtitle and t.subtitle ~= "" and (t.subtitle .. " · ") or "") .. "Rex: " .. tag
          end
          seen[t.id] = t
          if t.session_id and t.session_id ~= "" then seen[t.session_id] = t end
          rex_hits[#rex_hits + 1] = t
        end
      end
    end
  end

  if #rex_hits == 0 then
    return hits, err
  end
  local merged = {}
  for _, t in ipairs(rex_hits) do
    merged[#merged + 1] = t
    if #merged >= limit then return merged, nil end
  end
  for _, t in ipairs(hits) do
    merged[#merged + 1] = t
    if #merged >= limit then return merged, nil end
  end
  return merged, nil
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
    title = "Atuin: KV Handoff",
    category = "Atuin",
    description = "Save or open a synced pane context via atuin kv (for thread continuation, use Atuin: Resume Thread).",
    keywords = "atuin kv handoff sync resume cross machine",
    args = { key = "string?", save = "boolean?", target = "string?", note = "string?", delete = "boolean?" },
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
        local items = {}
        if not args.delete then
          items[#items + 1] = { id = "__save_now__", title = "Save current pane handoff now", subtitle = cwd, icon = "plus" }
        end
        for _, k in ipairs(keys) do
          if k ~= atuin.SETTINGS_KEY then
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
          error("pick handoff failed: " .. tostring(why), 0)
        end
        if picked == "__save_now__" then
          local hkey, err = save_handoff(cfg, ctx, cwd, nil, nil, args.note)
          if err then error(err, 0) end
          return { saved = hkey, cwd = cwd }
        end
        chosen = picked
      end

      if args.delete then
        local _, derr = atuin.kv_delete(cfg, chosen)
        if derr then error(derr, 0) end
        return { deleted = chosen }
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
      local cwd = pane_cwd(ctx)
      local limit = args.limit or 30
      local rows = atuin.recent_history(cfg, cwd, {
        failed_only = args.failed,
        limit = limit,
        query = args.query,
        global = args.global,
      })
      if #rows == 0 then
        return {
          message = (args.query or args.global)
            and "no matching Atuin history"
            or ("no matching Atuin history in " .. cwd .. " (pass global=true or query=... to search all history)"),
        }
      end
      local items = {}
      if not args.query and not args.global then
        items[#items + 1] = {
          id = "__search__",
          title = "Search all Atuin history...",
          subtitle = "atuin search across all directories and machines",
          icon = "magnifyingglass",
        }
      end
      for i, r in ipairs(rows) do
        items[#items + 1] = {
          id = tostring(i),
          title = r.command,
          subtitle = "exit " .. tostring(r.exit) .. "  ·  " .. tostring(r.duration),
          detail = tostring(r.time),
          icon = r.exit == 0 and "terminal" or "exclamationmark.triangle",
        }
      end
      local idx, why = rex.ui.pick{
        title = (args.global or args.query) and "Atuin History (all)" or ("Atuin History (" .. cwd .. ")"),
        placeholder = "Filter commands or search all",
        items = items,
      }
      if not idx then
        if why == "cancelled" then return end
        error(why, 0)
      end
      if idx == "__search__" then
        local q, qwhy = rex.ui.input{
          title = "Search Atuin History",
          placeholder = "Keywords (e.g. git rebase, docker)",
          confirm = "Search",
        }
        if not q or q:gsub("^%s+", ""):gsub("%s+$", "") == "" then
          if qwhy == "cancelled" or not qwhy then return end
          error(qwhy, 0)
        end
        rows = atuin.recent_history(cfg, cwd, {
          failed_only = args.failed,
          limit = limit,
          query = q,
          global = true,
        })
        if #rows == 0 then return { message = "no matching Atuin history for: " .. q } end
        local search_items = {}
        for i, r in ipairs(rows) do
          search_items[#search_items + 1] = {
            id = tostring(i),
            title = r.command,
            subtitle = "exit " .. tostring(r.exit) .. "  ·  " .. tostring(r.duration),
            detail = tostring(r.time),
            icon = r.exit == 0 and "terminal" or "exclamationmark.triangle",
          }
        end
        local swhy
        idx, swhy = rex.ui.pick{
          title = "Atuin History: " .. q,
          placeholder = "Pick a command to run or paste",
          items = search_items,
        }
        if not idx then
          if swhy == "cancelled" then return end
          error(swhy, 0)
        end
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
      return split_or_open(cfg, ctx, args.target or "split", { resolve_shell(), "-lc", rec.command }, cwd, { keep_open = true })
    end,
  }

  rex.action{
    name = "atuin_runbooks",
    title = "Atuin: Scripts",
    category = "Atuin",
    description = "Pick and run a synced Atuin script (atuin scripts run) in a new split pane.",
    keywords = "atuin scripts runbooks run fleet",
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

local function scan_resume_record(val, depth)
  if (depth or 0) > 4 or type(val) ~= "table" then
    return nil, nil
  end
  local uuid = nil
  local prog = type(val.program) == "string" and val.program or nil
  for _, k in ipairs({ "uuid", "session_id", "id", "thread_id" }) do
    if type(val[k]) == "string" and #val[k] == 36
      and val[k]:match("^[0-9a-fA-F]+%-[0-9a-fA-F]+%-[0-9a-fA-F]+%-[0-9a-fA-F]+%-[0-9a-fA-F]+$") then
      uuid = val[k]
      break
    end
  end
  if uuid then return uuid, prog end
  for _, v in pairs(val) do
    if type(v) == "table" then
      local u, p = scan_resume_record(v, (depth or 0) + 1)
      if u then return u, p or prog end
    end
  end
  return nil, nil
end

local function detect_current_pane_thread(plugin_cfg, ctx, cwd, recent_threads)
  -- Tier 1: Rex terminal.program_resume_records (running AI agent UUID in this pane)
  if ctx and ctx.session_id and ctx.block_id and type(rex) == "table" and rex.call ~= nil then
    local ok, res = pcall(rex.call, TERMINAL .. ".program_resume_records", {
      session_id = ctx.session_id,
      block_id = ctx.block_id,
    })
    if ok and type(res) == "table" and type(res.records) == "table" then
      local uuid, prog = scan_resume_record(res.records)
      if uuid then
        local norm_prog = prog and atuin.normalize_thread_harness(prog) or nil
        for _, t in ipairs(recent_threads or {}) do
          if t.id == uuid or t.session_id == uuid then
            return {
              id = t.id,
              session_id = t.session_id,
              summary = t.summary,
              subtitle = t.subtitle,
              harness = t.harness or norm_prog,
              cwd = t.cwd,
            }
          end
        end
        local codex_titles = atuin.codex_thread_titles()
        local title = (codex_titles and codex_titles[uuid]) or nil
        local meta = {}
        if norm_prog then meta[#meta + 1] = norm_prog end
        if cwd and cwd ~= "" then meta[#meta + 1] = cwd end
        meta[#meta + 1] = uuid:sub(1, 8)
        return {
          id = uuid,
          session_id = uuid,
          summary = title or uuid,
          subtitle = table.concat(meta, " · "),
          harness = norm_prog,
          cwd = cwd,
        }
      end
    end
  end

  -- Tier 2: Non-HOME cwd match against recent threads or workspace query
  local home = os.getenv("HOME") or ""
  if cwd and cwd ~= "" and cwd ~= home then
    for _, t in ipairs(recent_threads or {}) do
      if t.cwd == cwd then
        return t
      end
    end
    local scoped = atuin.threads_list(plugin_cfg, { workspace = cwd, limit = 1 })
    if scoped and scoped[1] then
      return scoped[1]
    end
  end

  -- Tier 3: Focused Rex window label
  if plugin_cfg.search_rex_titles then
    local _, win_label = current_rex_labels(ctx)
    if win_label and win_label ~= "" and not win_label:match("^Window [0-9a-f]+$") then
      local words = {}
      for w in win_label:gmatch("[A-Za-z0-9]+") do
        if #w >= 3 then words[#words + 1] = w end
      end
      if #words > 0 then
        local hits = atuin.threads_search(plugin_cfg, table.concat(words, " "), { limit = 1 })
        if hits and hits[1] then
          return hits[1]
        end
      end
    end
  end

  return nil
end

  rex.action{
    name = "atuin_threads",
    title = "Atuin: Resume",
    category = "Atuin",
    description = "Search or pick a thread (Atuin, Codex, and Rex titles) in Rex UI and resume, fork, or continue it in another agent.",
    keywords = "atuin resume threads continue fork search ai agent agy codex claude",
    args = { id = "string?", target = "string?", limit = "integer?", workspace = "string?", harness = "string?", query = "string?", fork = "boolean?" },
    run = function(ctx, args)
      sync_settings(cfg)
      local cwd = pane_cwd(ctx)
      local limit = args.limit or 50
      local chosen = args.id
      local dest_harness = args.harness
      local do_fork = args.fork == true
      if not chosen then
        local threads
        if args.query and args.query ~= "" then
          threads = search_threads_with_rex(cfg, args.query, limit)
          if #threads == 0 then return { message = "no matching Atuin threads for: " .. args.query } end
        else
          threads = annotate_threads_with_rex(cfg, atuin.threads_list(cfg, { limit = limit, workspace = args.workspace }))
          if #threads == 0 then return { message = "no captured Atuin threads found" } end
        end
        local by_id = {}
        local items = {}
        local current_thread = nil
        if not (args.query and args.query ~= "") then
          current_thread = detect_current_pane_thread(cfg, ctx, cwd, threads)
          if current_thread then
            by_id[current_thread.id] = current_thread
            items[#items + 1] = {
              id = current_thread.id,
              title = current_thread.summary,
              subtitle = "Current pane · " .. (current_thread.subtitle or current_thread.id),
              icon = "sparkles",
            }
          end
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
          if not current_thread or item.id ~= current_thread.id then
            items[#items + 1] = item
          end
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
          local found = search_threads_with_rex(cfg, q, limit)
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
        if not dest_harness and not do_fork then
          local orig_harness = by_id[chosen] and by_id[chosen].harness or nil
          local picked_harness, hwhy = pick_thread_harness(orig_harness, chosen)
          if not picked_harness then
            if hwhy == "cancelled" then return end
            error(hwhy, 0)
          end
          if picked_harness == "__fork__" then
            do_fork = true
          elseif picked_harness ~= "__same__" then
            dest_harness = picked_harness
          end
        end
      end
      if chosen:sub(1, 1) == "-" then error("invalid thread id", 0) end
      if do_fork and dest_harness then
        error("cannot combine fork with harness (--in)", 0)
      end
      local argv
      if dest_harness then
        local norm_harness, herr = atuin.normalize_thread_harness(dest_harness)
        if not norm_harness then error(herr, 0) end
        dest_harness = norm_harness
        argv = sync_resume_argv(cfg.atuin_bin, dest_harness, chosen)
      elseif do_fork then
        argv = { cfg.atuin_bin, "threads", "resume", "--fork", chosen }
      else
        argv = { cfg.atuin_bin, "threads", "resume", chosen }
      end
      local out = split_or_open(cfg, ctx, args.target, argv, cwd)
      out.thread_id = chosen
      if dest_harness then
        out.harness = dest_harness
      end
      if do_fork then
        out.fork = true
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
