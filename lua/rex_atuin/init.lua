local config = require("rex_atuin.config")
local actions = require("rex_atuin.actions")

local M = {}

M.version = "0.3.3"

-- Only defined with kv_handoff = true.
local KV_ACTIONS = { atuin_switch_harness = true, atuin_switch_profile = true, atuin_handoff = true }

function M.setup(opts, _ctx)
  local cfg = config.merge(opts)
  -- Never run atuin here: Rex gives up on init.lua after a few seconds, so a slow
  -- store would drop these actions and everything after them. Each action reads
  -- the synced settings when it runs.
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
