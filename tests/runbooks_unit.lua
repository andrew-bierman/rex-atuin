-- Runbooks: tag filtering, vars=, preview, template-var prompting.
-- Run: lua tests/runbooks_unit.lua <repo root> <scratch dir>
local ROOT, SCRATCH = arg[1], arg[2]
package.path = ROOT .. "/lua/?.lua;" .. ROOT .. "/lua/?/init.lua;" .. package.path
os.execute("mkdir -p '" .. SCRATCH .. "'")

local passed = 0
local function check(name, cond, detail)
  if not cond then error("FAIL " .. name .. (detail ~= nil and (": " .. tostring(detail)) or ""), 0) end
  passed = passed + 1
  print("ok   " .. name)
end

local LIST = table.concat({
  "Available scripts:",
  "- deploy [tags: ops, prod]",
  "  Description: Deploy the thing",
  "- plain-script",
  "  Description: No tags here",
  "- two words [tags: fleet,gasgrid]",
  "  Description: Has a space",
}, "\n") .. "\n"

local BODY = table.concat({
  "name: deploy",
  "description: |",
  "  Deploy {{ target | default(\"staging\") }} to {{ region }}",
  "script: |",
  "  #!/usr/bin/env bash",
  "  echo deploying {{ target | default(\"staging\") }} to {{ region }}",
  "  echo {{ target }} again, and {{ other.attr }}",
}, "\n") .. "\n"

local defined = {}
local split, last_input, last_pick
local inputs = {}
local pick_queue, input_queue = {}, {}
local get_output, get_fail = BODY, false
local function reset()
  split, last_input, last_pick = nil, nil, nil
  pick_queue, input_queue, inputs = {}, {}, {}
end
local function result(out) return { ok = true, code = 0, stdout = out or "", stderr = "" } end

_G.rex = {
  exec = function(argv)
    if argv[2] == "scripts" and argv[3] == "list" then return result(LIST) end
    if argv[2] == "scripts" and argv[3] == "get" then
      if get_fail then return { ok = false, code = 1, stdout = "", stderr = "unknown subcommand get" } end
      return result(get_output)
    end
    if argv[1] == "/bin/test" then return { ok = false, code = 1, stdout = "", stderr = "" } end
    if argv[1] == "/bin/cat" then return result("") end
    return result("")
  end,
  log = function() end,
  bind = function() end,
  action = function(spec) defined[spec.name] = spec end,
  call = function(method)
    if method == "com.superlogical.terminal.process" then return { foreground = { cwd = "/w/pane" } } end
    return {}
  end,
  layout = { block = function(spec) return spec end },
  session = {
    new_split = function(spec) split = spec.layout.options; return { block_ids = { "b" } } end,
    new_window = function(spec) split = spec.layout.options; return { block_ids = { "b" } } end,
  },
  ui = {
    pick = function(spec)
      last_pick = spec
      local v = table.remove(pick_queue, 1)
      if type(v) == "table" then return v[1], v[2] end
      return v
    end,
    input = function(spec)
      last_input = spec
      inputs[#inputs + 1] = spec
      local v = table.remove(input_queue, 1)
      if type(v) == "table" then return v[1], v[2] end
      return v
    end,
  },
}

local plugin = require("rex_atuin")
local atuin = require("rex_atuin.atuin")
local cfg = plugin.setup({})
local ctx = { session_id = "s", block_id = "b1" }
local run = defined.atuin_runbooks.run

-- scripts_list: structured tag_list -----------------------------------------
local scripts = atuin.scripts_list(cfg)
check("tag_list splits comma+space tags", #scripts[1].tag_list == 2 and scripts[1].tag_list[1] == "ops" and scripts[1].tag_list[2] == "prod", scripts[1] and scripts[1].tag_list[2])
check("tag_list splits comma-only tags", #scripts[3].tag_list == 2 and scripts[3].tag_list[1] == "fleet" and scripts[3].tag_list[2] == "gasgrid")
check("tag_list is empty without tags", #scripts[2].tag_list == 0)
check("legacy tags string is kept", scripts[1].tags == "tags: ops, prod")

-- script_template_vars -------------------------------------------------------
local vars = atuin.script_template_vars(BODY)
check("template vars in first-use order, de-duplicated", #vars == 3 and vars[1].name == "target" and vars[2].name == "region" and vars[3].name == "other", #vars)
check("default from | default(\"...\") is captured", vars[1].default == "staging", vars[1].default)
check("var without default has no default", vars[2].default == nil)
local single = atuin.script_template_vars("{{ x | default('y') }} {{ z | default(42) }}")
check("single-quoted and bare defaults", single[1].default == "y" and single[2].default == "42", single[1] and single[1].default)
local later = atuin.script_template_vars('{{ target }} {{ target | default("staging") }}')
check("default on a later occurrence fills the first", #later == 1 and later[1].default == "staging", later[1] and later[1].default)
local first_default = atuin.script_template_vars('{{ x | default("a") }} {{ x | default("b") }}')
check("first default wins", #first_default == 1 and first_default[1].default == "a", first_default[1] and first_default[1].default)
check("no template vars in plain text", #atuin.script_template_vars("echo hi") == 0)

-- parse_vars_arg ---------------------------------------------------------------
local pairs = atuin.parse_vars_arg("env=prod,region=eu-west")
check("comma-separated vars", #pairs == 2 and pairs[1].key == "env" and pairs[1].value == "prod" and pairs[2].key == "region" and pairs[2].value == "eu-west")
pairs = atuin.parse_vars_arg("env=prod region=eu;note='a, b'")
check("space/semicolon separators and quoted commas", #pairs == 3 and pairs[3].key == "note" and pairs[3].value == "a, b", pairs[3] and pairs[3].value)
pairs = atuin.parse_vars_arg("k=first,k=last")
check("duplicate key keeps last value, one entry", #pairs == 1 and pairs[1].value == "last")
check("empty vars is no pairs", #atuin.parse_vars_arg("") == 0 and #atuin.parse_vars_arg(nil) == 0)
local _, verr = atuin.parse_vars_arg("noequals")
check("vars entry without = is an error", verr ~= nil and tostring(verr):find("noequals", 1, true), verr)
local _, qerr = atuin.parse_vars_arg('k="unterminated')
check("unterminated quote is an error", qerr ~= nil, qerr)

-- scripts_get -------------------------------------------------------------------
local body = atuin.scripts_get(cfg, "deploy")
check("scripts_get dedents the script: | block", body == "#!/usr/bin/env bash\necho deploying {{ target | default(\"staging\") }} to {{ region }}\necho {{ target }} again, and {{ other.attr }}", body)
get_output = "#!/bin/sh\necho hi\n"
check("scripts_get returns a shebang body whole", atuin.scripts_get(cfg, "x") == "#!/bin/sh\necho hi")
get_output = "name: x\n"
local _, gerr = atuin.scripts_get(cfg, "x")
check("scripts_get without a body is an error", gerr ~= nil, gerr)
get_output = "name: blanky\nscript: |\n  echo first\n\n  echo second\n"
check("scripts_get keeps a blank line inside the block", atuin.scripts_get(cfg, "blanky") == "echo first\n\necho second", atuin.scripts_get(cfg, "blanky"))
local _, nerr = atuin.scripts_get(cfg, "")
check("scripts_get rejects an empty name", nerr ~= nil, nerr)
get_output = BODY
check("scripts_get rejects an empty name", nerr ~= nil, nerr)

-- tag= filtering in the picker --------------------------------------------------
reset()
pick_queue = { "deploy" }
input_queue = { "staging", "eu", "x" }
run(ctx, { tag = "ops" })
check("tag=ops offers only deploy", #last_pick.items == 1 and last_pick.items[1].id == "deploy", last_pick and #last_pick.items)
check("picked script is in the launched command", split ~= nil and split.command[3]:find("'scripts' 'run'", 1, true) ~= nil and split.command[3]:find(" '--' 'deploy'", 1, true) ~= nil, split and split.command[3])

reset()
local none = run(ctx, { tag = "no-such-tag" })
check("tag with no matches says so and runs nothing", none.message:find("no Atuin scripts found with tag: no-such-tag", 1, true) and split == nil, none.message)

reset()
local ok, err = pcall(run, ctx, { name = "plain-script", tag = "ops" })
check("name with a wrong tag is an error", not ok and tostring(err):find("does not have tag: ops", 1, true), err)
reset()
input_queue = { "staging", "eu", "x" }
run(ctx, { name = "deploy", tag = "prod" })
check("name with a matching tag runs", split ~= nil)
reset()
local ok_missing, err_missing = pcall(run, ctx, { name = "ghost", tag = "ops" })
check("name missing from the list is an error with tag=", not ok_missing and tostring(err_missing):find("not found", 1, true) and split == nil, err_missing)

-- preview=true ------------------------------------------------------------------
reset()
local prev = run(ctx, { name = "deploy", preview = true })
check("preview returns body, vars and command without running", prev.preview == true and prev.script == "deploy" and prev.body ~= nil and #prev.vars == 3 and prev.vars[1].default == "staging" and split == nil, prev.body)
check("preview command is the run argv", #prev.command == 5 and prev.command[2] == "scripts" and prev.command[3] == "run" and prev.command[4] == "--" and prev.command[5] == "deploy", table.concat(prev.command, " "))
reset()
local prev_vars = run(ctx, { name = "deploy", preview = true, vars = "env=prod" })
check("preview command carries vars= as -v pairs", prev_vars.command[4] == "-v" and prev_vars.command[5] == "env=prod" and prev_vars.command[6] == "--", table.concat(prev_vars.command, " "))

get_fail = true
reset()
local prev_fallback = run(ctx, { name = "deploy", preview = true })
check("preview without scripts get still returns command, no vars", prev_fallback.body == nil and #prev_fallback.vars == 0 and prev_fallback.get_error ~= nil and split == nil, prev_fallback.get_error)
get_fail = false

-- vars= non-interactive ---------------------------------------------------------
reset()
input_queue = { "staging", "x" }
run(ctx, { name = "deploy", vars = "env=prod,region=eu" })
check("vars= passes -v pairs", split ~= nil and split.command[3]:find("'-v' 'env=prod' '-v' 'region=eu'", 1, true) ~= nil, split and split.command[3])
check("only the var not in vars= is prompted", last_input ~= nil and last_input.title:find("other", 1, true) ~= nil, last_input and last_input.title)

-- interactive prompting -----------------------------------------------------------
reset()
input_queue = { "prod", "eu-west", "other-val" }
run(ctx, { name = "deploy" })
check("prompted values become -v pairs", split ~= nil and split.command[3]:find("'-v' 'target=prod' '-v' 'region=eu-west' '-v' 'other=other-val'", 1, true) ~= nil, split and split.command[3])
check("first prompt is pre-filled with the default", inputs[1] ~= nil and inputs[1].value == "staging" and inputs[1].title:find("target", 1, true) ~= nil, inputs[1] and inputs[1].value)
-- A supplied var is not prompted again; only the missing one is.
reset()
input_queue = { "eu-west", "other-val" }
run(ctx, { name = "deploy", vars = "target=prod" })
check("supplied var is not re-prompted", split ~= nil and split.command[3]:find("'-v' 'target=prod' '-v' 'region=eu-west' '-v' 'other=other-val'", 1, true) ~= nil, split and split.command[3])
check("last prompt was for the last missing var", last_input ~= nil and last_input.title:find("other", 1, true) ~= nil, last_input and last_input.title)

reset()
input_queue = { "", "eu-west", "other-val" }
run(ctx, { name = "deploy" })
check("an explicitly cleared prompt passes an empty value, not the default", split ~= nil and split.command[3]:find("'-v' 'target='", 1, true) ~= nil, split and split.command[3])

reset()
input_queue = { { nil, "cancelled" } }
local cancelled = run(ctx, { name = "deploy" })
check("cancelling a var prompt runs nothing", cancelled == nil and split == nil)

-- invalid vars= is refused before anything runs ----------------------------------
reset()
local ok2, err2 = pcall(run, ctx, { name = "deploy", vars = "bogus" })
check("invalid vars= is an error, not a run", not ok2 and tostring(err2):find("bogus", 1, true) and split == nil, err2)

print(string.format("RUNBOOKS_UNIT_OK (%d checks)", passed))
