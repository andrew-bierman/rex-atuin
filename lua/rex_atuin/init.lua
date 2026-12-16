local config = require("rex_atuin.config")
local atuin = require("rex_atuin.atuin")
local actions = require("rex_atuin.actions")

local M = {}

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
        rex.bind(binding, action_name)
      end
    end
  end
  return cfg
end

return M
