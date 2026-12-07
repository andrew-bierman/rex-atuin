local atuin = require("rex_atuin.atuin")

local M = {}

local TERMINAL = "com.superlogical.terminal"
local SHELL = "com.superlogical.terminal.shell"

local function pane_cwd(ctx)
  if not ctx or not ctx.session_id or not ctx.block_id then
    return os.getenv("PWD") or ""
  end
  local res = rex.call(TERMINAL .. ".process", {
    session_id = ctx.session_id,
    block_id = ctx.block_id,
  })
  if res and res.cwd and res.cwd ~= "" then
    return res.cwd
  end
  return os.getenv("PWD") or ""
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

local function split_or_open(cfg, ctx, target, argv, cwd)
  local mode = target or cfg.target or "split"
  if mode == "same_pane" then
    if not ctx or not ctx.session_id or not ctx.block_id then
      error("same_pane requires an active session and block", 0)
    end
    local _, err = rex.call(TERMINAL .. ".write", {
      session_id = ctx.session_id,
      block_id = ctx.block_id,
      data = atuin.join_argv(argv) .. "\r",
    })
    if err then error(err, 0) end
    return { mode = "same_pane", block_id = ctx.block_id }
  end

  if mode == "new_window" then
    if not ctx or not ctx.session_id then
      error("new_window requires an active session", 0)
    end
    local win, err = rex.session.new_window{
      session_id = ctx.session_id,
      layout = rex.layout.block{
        flavor = SHELL,
        options = { command = argv, cwd = cwd, interactive = true },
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
      options = { command = argv, cwd = cwd, interactive = true },
    },
  }
  if err then error(err, 0) end
  return { mode = "split", block_id = split.block_ids and split.block_ids[1] or nil }
end

local function pick_harness(cfg, explicit)
  if explicit and cfg.harnesses[explicit] then
    return explicit, cfg.harnesses[explicit]
  end
  local items = {}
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
  return chosen, cfg.harnesses[chosen]
end

local function wrap_shell_env(env_map, inner_argv)
  local exports = {}
  for k, v in pairs(env_map) do
    if v and v ~= "" then
      exports[#exports + 1] = "export " .. k .. "=" .. atuin.shell_quote(v)
    end
  end
  local cmdline = table.concat(exports, "; ")
  if cmdline ~= "" then cmdline = cmdline .. "; " end
  cmdline = cmdline .. "exec " .. atuin.join_argv(inner_argv)
  return { os.getenv("SHELL") or "/bin/zsh", "-lc", cmdline }
end

function M.define(cfg)
  rex.action{
    name = "atuin_switch_harness",
    title = "Atuin: Switch Coding Harness",
    category = "Atuin",
    description = "Save recent Atuin history + git context into synced KV and launch another harness in a new pane.",
    keywords = "atuin harness claude codex opencode gemini agy handoff switch",
    args = { harness = "string?", target = "string?", note = "string?" },
    run = function(ctx, args)
      local key, spec = pick_harness(cfg, args.harness)
      if not key then return end
      local cwd = pane_cwd(ctx)
      local git = atuin.git_context(cwd)
      local hist = atuin.recent_history(cfg, cwd, { limit = cfg.history_limit })
      local handoff_key = "handoff/" .. (cwd:match("([^/]+)$") or "default")
      local payload = atuin.build_handoff_payload(cfg, {
        harness = key,
        cwd = cwd,
        branch = git.branch,
        session_id = ctx.session_id,
        block_id = ctx.block_id,
        note = args.note,
        history = hist,
      })
      local _, kv_err = atuin.kv_set(cfg, handoff_key, payload)
      if kv_err and type(rex) == "table" and type(rex.log) == "function" then
        rex.log("warn", "rex-atuin: kv_set skipped (" .. tostring(kv_err) .. ")")
      end
      local argv = wrap_shell_env({
        REX_ATUIN_HANDOFF_KEY = handoff_key,
        REX_ATUIN_FROM_BLOCK = ctx.block_id or "",
      }, spec.cmd or { key })
      local out = split_or_open(cfg, ctx, args.target, argv, cwd)
      out.harness = key
      out.handoff_key = handoff_key
      return out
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
      local cwd = pane_cwd(ctx)
      if args.save then
        local hkey = args.key or ("handoff/" .. (cwd:match("([^/]+)$") or "default"))
        local git = atuin.git_context(cwd)
        local hist = atuin.recent_history(cfg, cwd, { limit = cfg.history_limit })
        local payload = atuin.build_handoff_payload(cfg, {
          cwd = cwd,
          branch = git.branch,
          session_id = ctx.session_id,
          block_id = ctx.block_id,
          note = args.note,
          history = hist,
        })
        local _, err = atuin.kv_set(cfg, hkey, payload)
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
          items[#items + 1] = { id = k, title = k, subtitle = "Resume synced Atuin handoff", icon = "arrow.right.circle" }
        end
        local picked, why = rex.ui.pick{ title = "Atuin Handoffs", placeholder = "Pick handoff or save current", items = items }
        if not picked then
          if why == "cancelled" then return end
          error("pick handoff failed: " .. tostring(why), 0)
        end
        if picked == "__save_now__" then
          local hkey = "handoff/" .. (cwd:match("([^/]+)$") or "default")
          local git = atuin.git_context(cwd)
          local hist = atuin.recent_history(cfg, cwd, { limit = cfg.history_limit })
          local _, err = atuin.kv_set(cfg, hkey, atuin.build_handoff_payload(cfg, {
            cwd = cwd, branch = git.branch, session_id = ctx.session_id, block_id = ctx.block_id, history = hist,
          }))
          if err then error(err, 0) end
          return { saved = hkey, cwd = cwd }
        end
        chosen = picked
      end

      local payload, gerr = atuin.kv_get(cfg, chosen)
      if not payload then error(gerr or ("handoff not found: " .. chosen), 0) end
      local target_cwd = payload:match("cwd=([^\n]+)") or cwd
      local harness = payload:match("harness=([^\n]+)")
      local spec = (harness and cfg.harnesses[harness]) or { cmd = { os.getenv("SHELL") or "/bin/zsh" } }
      local argv = wrap_shell_env({ REX_ATUIN_HANDOFF_KEY = chosen }, spec.cmd)
      local out = split_or_open(cfg, ctx, args.target, argv, target_cwd ~= "" and target_cwd or cwd)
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
        local _, err = rex.call(TERMINAL .. ".write", { session_id = ctx.session_id, block_id = ctx.block_id, data = rec.command })
        if err then error(err, 0) end
        return { pasted = rec.command }
      end
      return split_or_open(cfg, ctx, args.target or "split", { os.getenv("SHELL") or "/bin/zsh", "-lc", rec.command }, cwd)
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
      local out = split_or_open(cfg, ctx, args.target, argv, cwd)
      out.script = chosen
      return out
    end,
  }

  rex.action{
    name = "atuin_threads",
    title = "Atuin: Resume Captured Agent Thread",
    category = "Atuin",
    description = "Pick a captured coding-agent thread from `atuin threads` and resume it in a new split pane.",
    keywords = "atuin threads resume ai harness",
    args = { id = "string?", target = "string?", limit = "integer?", workspace = "string?" },
    run = function(ctx, args)
      local cwd = pane_cwd(ctx)
      local chosen = args.id
      if not chosen then
        local threads = atuin.threads_list(cfg, { limit = args.limit or 25, workspace = args.workspace })
        if #threads == 0 then return { message = "no captured Atuin threads found" } end
        local items = {}
        for _, t in ipairs(threads) do
          items[#items + 1] = { id = t.id, title = t.summary, subtitle = t.subtitle or t.id, icon = "bubble.left.and.bubble.right" }
        end
        local why
        chosen, why = rex.ui.pick{ title = "Atuin Agent Threads", placeholder = "Pick a thread to resume", items = items }
        if not chosen then
          if why == "cancelled" then return end
          error(why, 0)
        end
      end
      local out = split_or_open(cfg, ctx, args.target, { cfg.atuin_bin, "threads", "resume", chosen }, cwd)
      out.thread_id = chosen
      return out
    end,
  }
end

return M
