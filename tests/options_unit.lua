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

local runs = {}
_G.rex = {
  exec = function(argv)
    runs[#runs + 1] = argv
    return { ok = true, code = 0, stdout = "", stderr = "" }
  end,
  log = function() end,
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

print(string.format("OPTIONS_UNIT_OK (%d checks)", passed))
