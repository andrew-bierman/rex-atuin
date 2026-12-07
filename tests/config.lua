-- Minimal Rex config loading rex-atuin for `rex config check` and smoke tests.
local here = debug.getinfo(1, "S").source:match("^@?(.*)/[^/]*$")
dofile(here .. "/../init.lua").setup({
  target = "split",
  split_direction = "right",
  split_ratio = 50,
})
