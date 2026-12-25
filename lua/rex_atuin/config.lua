local M = {}

M.SETTING_KEYS = {
  "target",
  "split_direction",
  "split_side",
  "split_ratio",
  "history_limit",
  "exclude_subagents",
  "search_rex_titles",
  "title_as_rex_label",
}

M.SETTING_SPECS = {
  target = {
    label = "Target",
    description = "Where to open launched commands",
    kind = "enum",
    icon = "rectangle.split.2x1",
    choices = {
      { id = "split", title = "split", subtitle = "Open in a new split pane in the current window" },
      { id = "same_pane", title = "same_pane", subtitle = "Run in the current pane" },
      { id = "new_window", title = "new_window", subtitle = "Open in a new Rex window" },
    },
  },
  split_direction = {
    label = "Split Direction",
    description = "Direction for new split panes",
    kind = "enum",
    icon = "arrow.left.and.right",
    choices = {
      { id = "horizontal", title = "horizontal", subtitle = "Split side-by-side" },
      { id = "vertical", title = "vertical", subtitle = "Split top-and-bottom" },
    },
  },
  split_side = {
    label = "Split Side",
    description = "Which side of the active pane to place new splits",
    kind = "enum",
    icon = "rectangle.righthalf.inset.filled",
    choices = {
      { id = "after", title = "after", subtitle = "Open to the right / below" },
      { id = "before", title = "before", subtitle = "Open to the left / above" },
    },
  },
  split_ratio = {
    label = "Split Ratio",
    description = "Size ratio of the new split pane",
    kind = "enum",
    icon = "slider.horizontal.3",
    choices = {
      { id = "0.35", title = "0.35", subtitle = "35% width / height" },
      { id = "0.5", title = "0.5", subtitle = "50% (even split)" },
      { id = "0.65", title = "0.65", subtitle = "65% width / height" },
    },
  },
  history_limit = {
    label = "History Limit",
    description = "Number of recent directory commands included in handoffs",
    kind = "integer",
    icon = "clock.arrow.circlepath",
  },
  exclude_subagents = {
    label = "Exclude Subagents",
    description = "Exclude subagent entries when listing Atuin threads",
    kind = "enum",
    icon = "line.3.horizontal.decrease.circle",
    choices = {
      { id = "true", title = "true", subtitle = "Hide subagent threads" },
      { id = "false", title = "false", subtitle = "Include subagent threads" },
    },
  },
  search_rex_titles = {
    label = "Search Rex Titles",
    description = "Also offer, labelled as a guess, chats in the folder of a live Rex window whose name matches but whose pane reports no chat",
    kind = "enum",
    icon = "macwindow",
    choices = {
      { id = "true", title = "true", subtitle = "Offer guesses from matching live Rex windows" },
      { id = "false", title = "false", subtitle = "No guesses; linked Rex names still match" },
    },
  },
  title_as_rex_label = {
    label = "Chat Title as Rex Label",
    description = "Name a window after its chat, only where the Rex label is generic (shell, Window 1a2b3c4d)",
    kind = "enum",
    icon = "character.cursor.ibeam",
    choices = {
      { id = "false", title = "false", subtitle = "Leave Rex labels alone" },
      { id = "true", title = "true", subtitle = "Replace generic labels with the chat title; never a name a person chose" },
    },
  },
}

local VALID_TARGETS = { split = true, same_pane = true, new_window = true }
local VALID_DIRECTIONS = {
  horizontal = true,
  vertical = true,
  right = true,
  left = true,
  down = true,
  up = true,
  below = true,
  above = true,
}
local VALID_SIDES = { after = true, before = true }

function M.validate_setting(key, raw)
  if not M.SETTING_SPECS[key] then
    return nil, "unknown setting: " .. tostring(key)
  end
  if key == "target" then
    local v = tostring(raw)
    if not VALID_TARGETS[v] then
      return nil, "invalid target: " .. v .. " (expected split, same_pane, or new_window)"
    end
    return v, nil
  elseif key == "split_direction" then
    local v = tostring(raw)
    if not VALID_DIRECTIONS[v] then
      return nil, "invalid split_direction: " .. v .. " (expected horizontal or vertical)"
    end
    return v, nil
  elseif key == "split_side" then
    local v = tostring(raw)
    if not VALID_SIDES[v] then
      return nil, "invalid split_side: " .. v .. " (expected after or before)"
    end
    return v, nil
  elseif key == "split_ratio" then
    local n = tonumber(raw)
    if not n then
      return nil, "invalid split_ratio: " .. tostring(raw) .. " (expected number between 0 and 1)"
    end
    if n > 1 and n < 100 then
      n = n / 100
    end
    if n <= 0 or n >= 1 then
      return nil, "invalid split_ratio: " .. tostring(raw) .. " (expected number between 0 and 1)"
    end
    return n, nil
  elseif key == "history_limit" then
    local n = tonumber(raw)
    if not n or n < 0 or math.floor(n) ~= n then
      return nil, "invalid history_limit: " .. tostring(raw) .. " (expected non-negative integer)"
    end
    return math.floor(n), nil
  elseif key == "exclude_subagents" or key == "search_rex_titles" or key == "title_as_rex_label" then
    if type(raw) == "boolean" then
      return raw, nil
    end
    local v = tostring(raw):lower()
    if v == "true" then return true, nil end
    if v == "false" then return false, nil end
    return nil, "invalid " .. key .. ": " .. tostring(raw) .. " (expected true or false)"
  end
  return nil, "unknown setting: " .. tostring(key)
end

local function snapshot_base(cfg)
  local base = {}
  for _, k in ipairs(M.SETTING_KEYS) do
    base[k] = cfg[k]
  end
  return base
end

function M.apply_overrides(cfg, overrides)
  if type(cfg._base) ~= "table" then
    cfg._base = snapshot_base(cfg)
  end
  for _, k in ipairs(M.SETTING_KEYS) do
    cfg[k] = cfg._base[k]
  end
  local applied = {}
  if type(overrides) == "table" then
    for _, k in ipairs(M.SETTING_KEYS) do
      if overrides[k] ~= nil then
        local val = M.validate_setting(k, overrides[k])
        -- init.lua's history_limit = 0 keeps commands out of synced handoffs;
        -- a value synced from another machine must not turn that back on.
        if k == "history_limit" and cfg._base[k] == 0 then val = nil end
        if val ~= nil then
          cfg[k] = val
          applied[k] = val
        end
      end
    end
  end
  cfg._overrides = applied
  return cfg
end

function M.current_settings(cfg)
  local out = {}
  for _, k in ipairs(M.SETTING_KEYS) do
    out[k] = cfg[k]
  end
  return out
end

local DEFAULT_HARNESSES = {
  claude = { label = "Claude Code", cmd = { "claude" }, subtitle = "Anthropic Claude Code CLI" },
  codex = { label = "Codex CLI", cmd = { "codex" }, subtitle = "OpenAI Codex CLI" },
  opencode = { label = "OpenCode", cmd = { "opencode" }, subtitle = "OpenCode coding agent" },
  gemini = { label = "Gemini CLI", cmd = { "gemini" }, subtitle = "Google Gemini CLI" },
  agy = { label = "Antigravity CLI", cmd = { "agy" }, subtitle = "Antigravity agent CLI" },
}

local function copy_table(t)
  local out = {}
  for k, v in pairs(t) do
    if type(v) == "table" then
      out[k] = copy_table(v)
    else
      out[k] = v
    end
  end
  return out
end

function M.defaults()
  return {
    atuin_bin = os.getenv("REX_ATUIN_BIN") or "atuin",
    target = "split", -- "split" (same window, new pane) | "same_pane" | "new_window"
    split_direction = "horizontal", -- "horizontal" | "vertical" (also accepts "right"|"left"|"down"|"up")
    split_side = "after", -- "after" | "before"
    split_ratio = 0.5, -- 0.0..1.0 (values > 1 like 50 are normalized to 0.5)
    history_limit = 8,
    kv_namespace = "rex-atuin",
    kv_handoff = false,
    exclude_subagents = true,
    search_rex_titles = true,
    title_as_rex_label = false, -- name generic Rex windows after their chat
    chat_bin = "chat", -- dotfiles `chat` helper for chat search when installed; false to use Atuin only
    chat_days = 30, -- how far back the chat list goes (search reaches further)
    picker_rows = 400,
    keys = {}, -- e.g. { atuin_switch_harness = "ctrl+alt+a" }
    harness_order = { "claude", "codex", "opencode", "gemini", "agy" },
    harnesses = copy_table(DEFAULT_HARNESSES),
  }
end

-- Read by the plugin but without a default above.
local EXTRA_KEYS = { search_limit = true, agent_run_namespace = true }

local function warn(msg)
  if type(rex) == "table" and rex.log ~= nil then rex.log("warn", "rex-atuin: " .. msg) end
end

function M.merge(opts)
  local cfg = M.defaults()
  if type(opts) == "table" then
    for k, v in pairs(opts) do
      if k == "harnesses" and type(v) == "table" then
        for hk, hv in pairs(v) do
          cfg.harnesses[hk] = copy_table(hv)
        end
      elseif k == "keys" and type(v) == "table" then
        for ak, binding in pairs(v) do
          cfg.keys[ak] = binding
        end
      elseif M.SETTING_SPECS[k] then
        local val, err = M.validate_setting(k, v)
        if err then warn(err .. "; using " .. tostring(cfg[k])) else cfg[k] = val end
      else
        if cfg[k] == nil and not EXTRA_KEYS[k] then warn("unknown option: " .. tostring(k)) end
        cfg[k] = v
      end
    end
  end
  cfg._base = snapshot_base(cfg)
  cfg._overrides = {}
  return cfg
end

return M
