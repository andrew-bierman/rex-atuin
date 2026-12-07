-- Entrypoint for rex-atuin. From ~/.config/rex/init.lua:
--
--   dofile(os.getenv("HOME") .. "/Code/rex-atuin/init.lua").setup{}
--
-- Finds its own directory, adds lua/ to package.path, and returns the module.
local here = (debug and debug.getinfo(1, "S").source or ""):match("^@?(.*)/[^/]*$")
here = here or os.getenv("REX_ATUIN_HOME")
if not here then
  error("rex-atuin: cannot find its own directory; set REX_ATUIN_HOME to the clone path")
end
package.path = here .. "/lua/?.lua;" .. here .. "/lua/?/init.lua;" .. package.path
return require("rex_atuin")
