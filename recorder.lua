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

-- Seconds. Every sweep runs ps and rewrites the links file, and a spinner in a
-- title changes it many times a second, so titles alone sweep at most this often.
local BURST, TITLE_GAP = 2, 30

local due -- when the next sweep runs, nil when none is planned
local last = -math.huge
local function sweep_in(delay)
  local at = os.time() + delay
  if due and due <= at then return end
  due = at
  rex.after(delay, function()
    -- Another timer already swept, or an earlier one was planned after this.
    if due ~= at then return end
    due, last = nil, os.time()
    local ok, err = pcall(links.sweep, {})
    if not ok then rex.log("rex-atuin recorder: " .. tostring(err)) end
  end)
end

-- Collect bursts of events (a renamed window, a closing pane) into one sweep.
local function sweep_soon() sweep_in(BURST) end
local function title_changed() sweep_in(math.max(BURST, last + TITLE_GAP - os.time())) end

-- docs: automate/lua-events (rex.on), reference/events
rex.on("terminal.program_resume_changed", sweep_soon)
rex.on("terminal.title_changed", title_changed)
rex.on("block_closed", sweep_soon)
rex.on("session_view_changed", sweep_soon)
sweep_soon()
