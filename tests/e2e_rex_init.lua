-- Disposable Rex config for tests/e2e_rex.sh.
local plugin_root = assert(os.getenv("REX_ATUIN_PLUGIN_ROOT"))
local fixture = assert(os.getenv("REX_ATUIN_FIXTURE"))
local atuin_bin = assert(os.getenv("REX_ATUIN_BIN"))

local function split_csv(raw)
  local out = {}
  if not raw or raw == "" then return out end
  for part in raw:gmatch("[^,]+") do
    out[#out + 1] = part
  end
  return out
end

local pick_queue = split_csv(os.getenv("REX_ATUIN_E2E_PICKS"))
local input_queue = split_csv(os.getenv("REX_ATUIN_E2E_INPUTS"))

rex.ui.pick = function(spec)
  local next_val = table.remove(pick_queue, 1)
  local fh = assert(io.open(fixture .. "/ui.log", "a"))
  local ids = {}
  for i, it in ipairs(spec.items or {}) do
    if i <= 12 then ids[#ids + 1] = tostring(it.id) end
  end
  assert(fh:write("PICK:" .. tostring(spec.title) .. " [" .. table.concat(ids, ",") .. "]=>" .. tostring(next_val) .. "\n"))
  assert(fh:close())
  if not next_val or next_val == "__CANCEL__" then
    return nil, "cancelled"
  end
  return next_val
end

rex.ui.input = function(spec)
  local next_val = table.remove(input_queue, 1)
  local fh = assert(io.open(fixture .. "/ui.log", "a"))
  assert(fh:write("INPUT:" .. tostring(spec.title) .. "=>" .. tostring(next_val) .. "\n"))
  assert(fh:close())
  if not next_val or next_val == "__CANCEL__" then
    return nil, "cancelled"
  end
  return next_val
end

dofile(plugin_root .. "/init.lua").setup({
  atuin_bin = atuin_bin,
  kv_handoff = true,
  target = "split",
  split_direction = "horizontal",
  split_side = "after",
  split_ratio = 0.5,
  history_limit = 8,
  exclude_subagents = true,
  -- Atuin only: a `chat` helper on the developer's PATH must not answer for it.
  chat_bin = false,
})
