-- Numeric options reach Atuin and `chat` as whole numbers, whatever number form was configured.
-- Run: lua tests/options_unit.lua <repo root>
local ROOT = arg[1]
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path

local passed = 0
local function check(name, cond, detail)
  if not cond then error("FAIL " .. name .. (detail ~= nil and (": " .. tostring(detail)) or ""), 0) end
  passed = passed + 1
  print("ok   " .. name)
end

local runs, logs = {}, {}
_G.rex = {
  exec = function(argv)
    runs[#runs + 1] = argv
    return { ok = true, code = 0, stdout = "", stderr = "" }
  end,
  log = function(_, msg) logs[#logs + 1] = msg end,
}

local config = require("rex_atuin.config")
local chats = require("rex_atuin.chats")

-- The argument after `flag` in the last command that ran.
local function arg_after(flag)
  local argv = runs[#runs]
  for i, a in ipairs(argv) do
    if a == flag then return argv[i + 1] end
  end
end

local function find(opts, query)
  runs = {}
  opts.chat_bin = opts.chat_bin or false
  local cfg = config.merge(opts)
  local ok, err = pcall(chats.find, cfg, query or "", { links = {} })
  return ok, err
end

local ok, err = find({ chat_days = 0.3333 })
check("a fraction of a day lists chats instead of raising", ok, err)
check("the list is bounded by a whole second", (arg_after("--since") or ""):match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$"), arg_after("--since"))

ok, err = find({ search_limit = 1e3 }, "needle")
check("a float search_limit searches", ok, err)
check("search_limit reaches Atuin as a whole number", arg_after("--limit") == "1000", arg_after("--limit"))

ok, err = find({ chat_bin = "/opt/chat", chat_days = 7.0 })
check("a float chat_days searches", ok, err)
check("chat_days reaches chat as a whole number", arg_after("--days") == "7", arg_after("--days"))

find({ chat_bin = "/opt/chat", chat_days = 0.5 })
check("a fraction of a day reaches chat as at least a day", arg_after("--days") == "1", arg_after("--days"))

-- "Everything": Atuin takes no date past year 9999 or before year 0.
for _, days in ipairs({ math.huge, 1e6 }) do
  ok, err = find({ chat_days = days })
  check("chat_days = " .. days .. " lists chats from 1970 on", ok and arg_after("--since") == "1970-01-01T00:00:00Z", ok and arg_after("--since") or err)
end

find({ chat_bin = "/opt/chat", chat_days = math.huge })
check("chat_days = inf reaches chat as the days since 1970", tonumber(arg_after("--days")) == math.floor(os.time() / 86400), arg_after("--days"))

-- Merge `opts` and return the config with what was logged.
local function merged(opts)
  logs = {}
  return config.merge(opts), logs
end

local function count(list, text)
  local n = 0
  for _, line in ipairs(list) do
    if line:find(text, 1, true) then n = n + 1 end
  end
  return n
end

-- A number JSON cannot hold must never reach the synced settings value. NaN is built as 0/0:
-- tonumber("nan") is NaN on Lua 5.1 and LuaJIT but nil on 5.4.
local nan = 0 / 0
for _, case in ipairs({ { "NaN", nan }, { "inf", math.huge }, { "-inf", -math.huge } }) do
  local name, bad = case[1], case[2]
  local val, verr = config.validate_setting("split_ratio", bad)
  check("split_ratio rejects " .. name, val == nil and (verr or ""):find("expected number between 0 and 1", 1, true), verr)
  val, verr = config.validate_setting("history_limit", bad)
  check("history_limit rejects " .. name, val == nil and (verr or ""):find("expected an integer from 0 to", 1, true), verr)
end
check("a split_ratio fraction is kept", config.validate_setting("split_ratio", 0.35) == 0.35)
check("a split_ratio percentage is normalized", config.validate_setting("split_ratio", 50) == 0.5)
check("a history_limit is kept", config.validate_setting("history_limit", 12) == 12)

local cfg, logged = merged({ split_ratio = nan })
check("a NaN split_ratio in init.lua keeps the default", cfg.split_ratio == 0.5 and cfg._base.split_ratio == 0.5, cfg.split_ratio)
check("a NaN split_ratio in init.lua is logged", count(logged, "invalid split_ratio") == 1, table.concat(logged, "\n"))

cfg = merged({ split_ratio = 0.65 })
config.apply_overrides(cfg, { split_ratio = nan, target = "new_window" })
check("a NaN override leaves the init.lua value", cfg.split_ratio == 0.65, cfg.split_ratio)
check("a NaN override is not recorded, and the others apply",
  cfg._overrides.split_ratio == nil and cfg._overrides.target == "new_window" and cfg.target == "new_window")

-- A harness_order entry without a harness is skipped by the picker, so setup() says so.
cfg, logged = merged({ harness_order = { "codx", "claude", "codx" } })
check("a harness_order name without a harness is logged once",
  count(logged, "harness_order names codx, which has no harness") == 1 and #logged == 1, table.concat(logged, "\n"))
check("harness_order itself is unchanged", table.concat(cfg.harness_order, " ") == "codx claude codx", table.concat(cfg.harness_order, " "))
cfg, logged = merged({ harness_order = { "mine", "claude" }, harnesses = { mine = { cmd = { "mine" } } } })
check("a harness_order name with a custom harness is not logged", cfg.harnesses.mine ~= nil and #logged == 0, table.concat(logged, "\n"))
cfg, logged = merged({})
check("the default harness_order is not logged", #cfg.harness_order == 5 and #logged == 0, table.concat(logged, "\n"))

-- A mistyped option names the option it is close to, and only that one.
local function unknown(key)
  local _, lines = merged({ [key] = "x" })
  return #lines == 1 and lines[1] or table.concat(lines, "\n")
end
for typo, want in pairs({ targt = "target", tagret = "target", split_ration = "split_ratio", serach_limit = "search_limit" }) do
  local line = unknown(typo)
  check("unknown option " .. typo .. " suggests " .. want, line == "rex-atuin: unknown option: " .. typo .. " (did you mean " .. want .. "?)", line)
end
-- Nothing is suggested when no option is near, or when two are: chat_dan is two edits from
-- both chat_bin and chat_days, and naming either would be a guess.
for _, far in ipairs({ "completely_unrelated", "tar", "chat_dan", 7 }) do
  local line = unknown(far)
  check("unknown option " .. far .. " suggests nothing", line == "rex-atuin: unknown option: " .. far, line)
end

print(string.format("OPTIONS_UNIT_OK (%d checks)", passed))
