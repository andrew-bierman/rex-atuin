-- Keep the pane <-> chat links current while panes change, so a chat keeps its
-- Rex names even when Atuin: Resume never ran while its pane was open.
-- Optional: Atuin: Resume also records links each time it opens.
-- Run:  rex do "${XDG_DATA_HOME:-$HOME/.local/share}/rex/plugins/andrew-bierman/rex-atuin/recorder.lua" --all
local here = (debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/[^/]*$")
here = here or os.getenv("REX_ATUIN_HOME")
if not here then
  error("rex-atuin: cannot find its own directory; set REX_ATUIN_HOME to the plugin folder")
end
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path
local links = require("rex_atuin.links")

local pending = false
local function sweep_soon()
  if pending then return end
  pending = true
  -- Collect bursts of events (a renamed window, a closing pane) into one sweep.
  rex.after(2, function()
    pending = false
    local ok, err = pcall(links.sweep, {})
    if not ok then rex.log("rex-atuin recorder: " .. tostring(err)) end
  end)
end

-- docs: automate/lua-events (rex.on), reference/events
rex.on("terminal.program_resume_changed", sweep_soon)
rex.on("terminal.title_changed", sweep_soon)
rex.on("block_closed", sweep_soon)
rex.on("session_view_changed", sweep_soon)
sweep_soon()
