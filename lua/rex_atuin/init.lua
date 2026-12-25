local config = require("rex_atuin.config")
local atuin = require("rex_atuin.atuin")
local actions = require("rex_atuin.actions")

local M = {}

-- Only defined with kv_handoff = true.
local KV_ACTIONS = { atuin_switch_harness = true, atuin_switch_profile = true, atuin_handoff = true }

function M.setup(opts, _ctx)
  local cfg = config.merge(opts)
  pcall(function()
    local overrides = atuin.settings_load(cfg)
    if overrides then
      config.apply_overrides(cfg, overrides)
    end
  end)
  actions.define(cfg)
  if type(rex) == "table" and type(rex.bind) == "function" then
    for action_name, binding in pairs(cfg.keys or {}) do
      if type(binding) == "string" and binding ~= "" then
        if KV_ACTIONS[action_name] and not cfg.kv_handoff and rex.log ~= nil then
          rex.log("warn", "rex-atuin: key for " .. action_name .. " does nothing without kv_handoff = true")
        end
        rex.bind(binding, action_name)
      end
    end
  end
  return cfg
end

return M
