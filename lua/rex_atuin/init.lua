local config = require("rex_atuin.config")

local M = {}

function M.setup(opts)
  local cfg = config.merge(opts)
  require("rex_atuin.actions").define(cfg)
  return cfg
end

return M
