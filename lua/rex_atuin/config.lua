local M = {}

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
    exclude_subagents = true,
    keys = {}, -- e.g. { atuin_switch_harness = "ctrl+alt+a" }
    harness_order = { "claude", "codex", "opencode", "gemini", "agy" },
    harnesses = copy_table(DEFAULT_HARNESSES),
  }
end

function M.merge(opts)
  local cfg = M.defaults()
  if type(opts) ~= "table" then
    return cfg
  end
  for k, v in pairs(opts) do
    if k == "harnesses" and type(v) == "table" then
      for hk, hv in pairs(v) do
        cfg.harnesses[hk] = copy_table(hv)
      end
    elseif k == "keys" and type(v) == "table" then
      for ak, binding in pairs(v) do
        cfg.keys[ak] = binding
      end
    elseif v ~= nil then
      cfg[k] = v
    end
  end
  return cfg
end

return M
