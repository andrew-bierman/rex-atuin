-- Atuin 18.x CLI bridge (history search, synced KV handoffs, scripts/runbooks, AI threads).
local M = {}

-- fish reads \\ and \' inside single quotes as escapes, POSIX shells don't. Outside
-- quotes all of them read \\ as one backslash, so a backslash goes there, like a quote.
function M.shell_quote(s)
  return "'" .. tostring(s):gsub("[\\']", "'\\%0'") .. "'"
end

function M.join_argv(argv)
  local parts = {}
  for _, arg in ipairs(argv) do
    parts[#parts + 1] = M.shell_quote(arg)
  end
  return table.concat(parts, " ")
end

local resolved_bins = {}

local function resolve_bin(bin)
  if type(bin) ~= "string" or bin == "" or bin:find("/", 1, true) then
    return bin
  end
  if resolved_bins[bin] then
    return resolved_bins[bin]
  end
  local home = os.getenv("HOME") or ""
  -- Honor the service PATH first. A failed direct exec can leave a Rex
  -- configuration diagnostic even when the fallback succeeds.
  local probe = rex.exec({ "/bin/sh", "-c", 'command -v "$1"', "sh", bin }, { timeout = 2 })
  local path = probe and probe.ok and (probe.stdout or ""):match("^(/[^\n]+)\n?$")
  if path then
    resolved_bins[bin] = path
    return path
  end
  local candidates = {
    home ~= "" and (home .. "/.atuin/bin/" .. bin) or nil,
    "/opt/homebrew/bin/" .. bin,
    "/usr/local/bin/" .. bin,
    home ~= "" and (home .. "/.local/bin/" .. bin) or nil,
    home ~= "" and (home .. "/.cargo/bin/" .. bin) or nil,
  }
  for _, cand in ipairs(candidates) do
    if cand then
      local r = rex.exec({ "/bin/test", "-x", cand }, { timeout = 2 })
      if r and r.ok then
        resolved_bins[bin] = cand
        return cand
      end
    end
  end
  return bin
end

-- A binary that is gone: not on PATH, or a remembered path that was since moved or removed.
local function missing_binary(xerr)
  local msg = tostring(xerr or "")
  return msg:find("executable file not found", 1, true) ~= nil
    or msg:find("no such file or directory", 1, true) ~= nil
end

-- Where the program to run sits in argv: argv[1], or after the assignments of
-- an /usr/bin/env wrapper (recent_history supplies ATUIN_SESSION that way).
local function command_index(argv)
  if argv[1] ~= "/usr/bin/env" then return 1 end
  for i = 2, #argv do
    local a = argv[i]
    if a == "--" then return i + 1 end
    if a:sub(1, 1) ~= "-" and not a:find("=", 1, true) then return i end
  end
  return 1
end

local function resolve_argv(argv)
  local idx = command_index(argv)
  local name = argv[idx]
  if type(name) ~= "string" or name == "" or name:find("/", 1, true) then return argv, idx, name end
  local resolved = resolve_bin(name)
  if resolved == name then return argv, idx, name end
  local out = {}
  for i = 1, #argv do out[i] = argv[i] end
  out[idx] = resolved
  return out, idx, name
end

-- opts.timeout: seconds before rex.exec gives up (default 15).
local function exec_capture(argv, opts)
  -- Inside Rex, prefer rex.exec (no shell, structured stdout/stderr/code, bounded timeout).
  -- Note: rex.exec is a callable table in Rex, so check ~= nil rather than type == "function".
  if type(rex) == "table" and rex.exec ~= nil then
    local timeout = opts and opts.timeout or 15
    local run_argv, bin_idx, bin_name = resolve_argv(argv)
    local r, xerr = rex.exec(run_argv, { timeout = timeout })
    local stale = (not r and missing_binary(xerr)) or (r and not r.ok and r.code == 127)
    if stale and type(bin_name) == "string" then
      -- The remembered path may be stale (atuin reinstalled somewhere else): look again.
      resolved_bins[bin_name] = nil
      local alt = resolve_bin(bin_name)
      if alt ~= run_argv[bin_idx] then
        local retry = {}
        for i = 1, #run_argv do retry[i] = run_argv[i] end
        retry[bin_idx] = alt
        run_argv = retry
        r, xerr = rex.exec(run_argv, { timeout = timeout })
      end
    end
    if not r then
      return nil, tostring(xerr or "rex.exec failed")
    end
    if not r.ok then
      -- A command cut short leaves part of its output behind; that is not the reason.
      local why
      if r.timed_out then
        why = "timed out after " .. tostring(timeout) .. "s"
      elseif r.stderr and r.stderr ~= "" then
        why = M.clip(r.stderr, 2000)
      elseif r.signal and r.signal ~= "" then
        why = "killed by signal " .. tostring(r.signal)
      elseif r.stdout and r.stdout ~= "" then
        why = M.clip(r.stdout, 2000)
      else
        why = "exit " .. tostring(r.code)
      end
      return nil, (tostring(why):gsub("%s+$", ""))
    end
    return r.stdout or "", nil
  end

  -- Lua 5.1 and LuaJIT don't report a command's exit status from close(), so print it.
  local cmd = M.join_argv(argv) .. " 2>/dev/null"
  local fh, err = io.popen(cmd .. "; printf '\\n__RC__:%d' $?", "r")
  if not fh then
    return nil, tostring(err)
  end
  local raw = fh:read("*a") or ""
  fh:close()
  local out, code = raw:match("^(.*)\n__RC__:(%d+)$")
  if not out then
    return nil, "command failed: " .. cmd
  end
  if tonumber(code) ~= 0 then
    -- Same words as the rex.exec path, so callers can tell a quiet exit 1 apart.
    if out == "" then return nil, "exit " .. code end
    return nil, (out:gsub("%s+$", ""))
  end
  return out, nil
end

M.exec = exec_capture
M.resolve_bin = function(bin)
  if type(rex) == "table" and rex.exec ~= nil then return resolve_bin(bin) end
  return bin
end

-- Cut to at most n bytes without splitting a UTF-8 character.
function M.clip(s, n)
  if #s <= n then return s end
  while n > 0 do
    local after = s:byte(n + 1)
    if after < 0x80 or after >= 0xC0 then break end
    n = n - 1
  end
  return s:sub(1, n)
end

-- NUL-terminated records. Plain find: Lua 5.1 patterns can't hold a NUL.
local function split_nul(s)
  local out, pos = {}, 1
  while pos <= #s do
    local stop = s:find("\0", pos, true) or #s + 1
    out[#out + 1] = s:sub(pos, stop - 1)
    pos = stop + 1
  end
  return out
end

local function split_lines(s)
  local out = {}
  for line in tostring(s):gmatch("[^\r\n]+") do
    if line ~= "" then
      out[#out + 1] = line
    end
  end
  return out
end

function M.git_context(cwd)
  if not cwd or cwd == "" then
    return {}
  end
  local branch = exec_capture({ "git", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD" })
  local status = exec_capture({ "git", "-C", cwd, "status", "-sb" })
  return {
    branch = branch and branch:gsub("%s+$", "") or nil,
    status = status and status:gsub("%s+$", "") or nil,
  }
end

-- A throwaway 32-hex-digit session ID. Good across Lua 5.1, LuaJIT and 5.4: a
-- 4-digit group never overflows math.random's signed 32-bit range, and %04x
-- prints exactly 4 characters (Lua 5.1 prints a negative %08x as 16).
local session_seeded = false
local function random_session_id()
  if not session_seeded then
    math.randomseed(os.time())
    session_seeded = true
  end
  local groups = {}
  for i = 1, 8 do
    groups[i] = string.format("%04x", math.random(0, 0xffff))
  end
  return table.concat(groups)
end

-- recent_history queries `atuin search` scoped to cwd (and optional non-zero exits).
function M.recent_history(cfg, cwd, opts)
  opts = opts or {}
  local argv = { cfg.atuin_bin, "search" }
  -- `atuin search` aborts without $ATUIN_SESSION (normally exported by the shell hook). rex.exec
  -- and popen don't inherit a pane shell's, so supply a throwaway one via env(1).
  local session = os.getenv("ATUIN_SESSION")
  if not session or session == "" then
    -- exec_capture resolves the wrapped program too, and can retry it if stale.
    argv = { "/usr/bin/env", "ATUIN_SESSION=" .. random_session_id(), cfg.atuin_bin, "search" }
  end
  if not opts.global and cwd and cwd ~= "" then
    argv[#argv + 1] = "--cwd"
    argv[#argv + 1] = cwd
  end
  if opts.failed_only then
    argv[#argv + 1] = "--exclude-exit"
    argv[#argv + 1] = "0"
    -- A command still running (or whose shell died before it ended) has exit -1; it did not fail.
    argv[#argv + 1] = "--exclude-exit=-1"
  end
  -- The user's own filter_mode and search_mode are for their interactive search. Here
  -- they would apply to the throwaway session and to Rex's own folder: "session"
  -- or "directory" finds nothing, and "prefix" stops matching words inside a command.
  argv[#argv + 1] = "--filter-mode"
  argv[#argv + 1] = "global"
  argv[#argv + 1] = "--search-mode"
  argv[#argv + 1] = "fuzzy"
  argv[#argv + 1] = "--limit"
  argv[#argv + 1] = string.format("%d", math.floor(tonumber(opts.limit or cfg.history_limit) or 8))
  -- A command can span lines, so a newline can't end a record.
  argv[#argv + 1] = "--print0"
  argv[#argv + 1] = "--format"
  argv[#argv + 1] = "{exit}\t{time}\t{duration}\t{command}"
  if opts.query and opts.query ~= "" then
    local terms = {}
    for w in tostring(opts.query):gmatch("%S+") do
      terms[#terms + 1] = w
    end
    if #terms > 0 then
      argv[#argv + 1] = "--"
      for _, w in ipairs(terms) do
        argv[#argv + 1] = w
      end
    end
  end

  local out, err = exec_capture(argv)
  if not out then
    -- `atuin search` exits 1 and prints nothing when no command matches.
    if err == "exit 1" then err = nil end
    return {}, err
  end
  local entries = {}
  for _, line in ipairs(split_nul(out)) do
    local exit_code, ts, dur, cmd = line:match("^([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
    if cmd then
      entries[#entries + 1] = {
        exit = tonumber(exit_code) or 0,
        time = ts,
        duration = dur,
        command = cmd,
      }
    end
  end
  return entries, nil
end

function M.kv_set(cfg, key, value, namespace)
  return exec_capture({
    cfg.atuin_bin, "kv", "set", "--namespace", namespace or cfg.kv_namespace, "--key", key, value,
  })
end

function M.kv_get(cfg, key, namespace, opts)
  local out, err = exec_capture({
    cfg.atuin_bin, "kv", "get", "--namespace", namespace or cfg.kv_namespace, key,
  }, opts)
  if not out then
    return nil, err
  end
  return out:gsub("%s+$", ""), nil
end

function M.kv_delete(cfg, key, namespace)
  return exec_capture({
    cfg.atuin_bin, "kv", "delete", "--namespace", namespace or cfg.kv_namespace, key,
  })
end

function M.kv_list(cfg)
  local out, err = exec_capture({
    cfg.atuin_bin, "kv", "list", "--namespace", cfg.kv_namespace,
  })
  if not out then
    return {}, err
  end
  -- One key a line, as it is: a key trimmed here would not be found again by get or
  -- delete. (An empty namespace prints nothing.)
  local keys = {}
  for line in out:gmatch("[^\n]+") do
    if line:find("%S") then keys[#keys + 1] = line end
  end
  return keys, nil
end

-- "tags: a, b" (or "tags: a,b") -> { "a", "b" }; no tags -> {}.
local function parse_tag_list(tags)
  local out = {}
  if not tags then return out end
  local inner = tags:match("^tags:%s*(.*)$") or tags
  for part in inner:gmatch("[^,;]+") do
    local tag = part:gsub("^%s+", ""):gsub("%s+$", "")
    if tag ~= "" then out[#out + 1] = tag end
  end
  return out
end

function M.scripts_list(cfg)
  local out, err = exec_capture({ cfg.atuin_bin, "scripts", "list" })
  if not out then
    return {}, err
  end
  local scripts = {}
  local bullets = false
  for _, line in ipairs(split_lines(out)) do
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= ""
      and not trimmed:match("^No scripts found")
      and not trimmed:match("^Available scripts:")
      and not trimmed:match("^NAME[%s]")
      and not trimmed:match("^%-+$")
    then
      -- "- NAME [tags: a, b]"; a name can hold spaces.
      local bullet = line:match("^%-%s+(.-)%s*$")
      local tags = bullet and bullet:match("%s%[(tags:%s*[^%]]+)%]$")
      local bullet_name = bullet and (tags and bullet:gsub("%s+%[tags:%s*[^%]]+%]$", "") or bullet)
      local desc_line = trimmed:match("^Description:%s*(.+)$")
      if bullet_name then
        bullets = true
        scripts[#scripts + 1] = {
          name = bullet_name,
          description = tags or "Atuin synced script",
          tags = tags,
          tag_list = parse_tag_list(tags),
        }
      elseif desc_line and #scripts > 0 then
        local prev = scripts[#scripts]
        prev.description = prev.tags and (desc_line .. " (" .. prev.tags .. ")") or desc_line
      elseif bullets then
        -- The next line of a description that spans lines, not another script.
        local prev = scripts[#scripts]
        local suffix = prev.tags and (" (" .. prev.tags .. ")") or nil
        if suffix and prev.description:sub(-#suffix) == suffix then
          local base = prev.description:sub(1, -#suffix - 1)
          prev.description = (base ~= "" and (base .. " " .. trimmed) or trimmed) .. suffix
        elseif suffix and prev.description == prev.tags then
          prev.description = trimmed .. suffix
        else
          prev.description = prev.description .. " " .. trimmed
        end
      else
        local name, desc = trimmed:match("^([^%s]+)%s+(.+)$")
        scripts[#scripts + 1] = {
          name = name or trimmed,
          description = desc or "Atuin synced script",
          tag_list = {},
        }
      end
    end
  end
  return scripts, nil
end


-- `atuin scripts get -- <name>` prints YAML-ish metadata with the body under
-- `script: |` (indented). Older / plain output that is itself the body (a
-- shebang line) is returned whole. Returns the body string, or nil + error.
function M.scripts_get(cfg, name)
  if not name or name == "" then return nil, "invalid script name: a name cannot be empty" end
  local out, err = exec_capture({ cfg.atuin_bin, "scripts", "get", "--", name })
  if not out then return nil, err end
  local lines = {}
  for line in (out .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  local body = {}
  local in_script = false
  local min_indent = nil
  for _, line in ipairs(lines) do
    if not in_script then
      if line:match("^script:%s*|[-+]?%s*$") then in_script = true end
    elseif line:match("^%s*$") then
      body[#body + 1] = ""
    elseif line:match("^%s") then
      local indent = #line - #line:gsub("^%s+", "")
      min_indent = not min_indent and indent or math.min(min_indent, indent)
      body[#body + 1] = line
    else
      break
    end
  end
  if in_script and #body > 0 then
    local dedented = {}
    for _, line in ipairs(body) do
      if line == "" then dedented[#dedented + 1] = "" else dedented[#dedented + 1] = line:sub(min_indent + 1) end
    end
    while #dedented > 0 and dedented[#dedented] == "" do dedented[#dedented] = nil end
    if #dedented > 0 then return table.concat(dedented, "\n"), nil end
  end
  -- No `script: |` block: a shebang body, or a plain body, is the output itself.
  local trimmed = out:gsub("^%s+", ""):gsub("%s+$", "")
  if trimmed ~= "" and not trimmed:match("^name:%s") then return trimmed, nil end
  return nil, "could not read script body for " .. tostring(name)
end

-- MiniJinja variables in a script body: `{{ name }}`, `{{ name | default("x") }}`,
-- `{{ name.attr }}`. Returns { { name = ..., default = ...|nil }, ... } in
-- first-use order, de-duplicated by name (first default wins).
function M.script_template_vars(body)
  local out, by_name = {}, {}
  if type(body) ~= "string" then return out end
  local pos = 1
  while true do
    local s, e = body:find("{{", pos, true)
    if not s then break end
    local close = body:find("}}", e, true)
    if not close then break end
    local expr = body:sub(e + 1, close - 1)
    pos = close + 2
    local name = expr:match("^%s*([%a_][%w_]*)")
    if name then
      local default = expr:match('|%s*default%s*%(%s*["\']([^"\']*)["\']')
        or expr:match('|%s*default%s*%(%s*([%w_%.%-]+)')
      local entry = by_name[name]
      if entry then
        -- A later occurrence may carry the default the first one lacked.
        if entry.default == nil and default ~= nil then entry.default = default end
      else
        entry = { name = name, default = default }
        by_name[name] = entry
        out[#out + 1] = entry
      end
    end
  end
  return out
end

-- `vars=` argument: `k=v,k2=v2`, `k=v k2=v2`, or `k=v;k2=v2`. Values may be
-- single/double-quoted (quotes stripped, separators inside them kept).
-- Returns an array of { key = ..., value = ... } in first-use order, or nil + error.
function M.parse_vars_arg(raw)
  local out, seen = {}, {}
  if raw == nil or raw == "" then return out end
  if type(raw) ~= "string" then return nil, "invalid vars: expected text like env=prod,region=eu" end
  local i, n = 1, #raw
  while i <= n do
    while i <= n and raw:sub(i, i):match("[%s,;]") do i = i + 1 end
    if i > n then break end
    local key = raw:match("^([%w_%.%-]+)", i)
    if not key then return nil, "invalid vars entry: " .. raw:sub(i) .. " (expected key=value)" end
    i = i + #key
    if raw:sub(i, i) ~= "=" then return nil, "invalid vars entry: " .. key .. " (expected key=value)" end
    i = i + 1
    local value
    local q = raw:sub(i, i)
    if q == '"' or q == "'" then
      local j = i + 1
      while j <= n and raw:sub(j, j) ~= q do j = j + 1 end
      if j > n then return nil, "unterminated quote in vars value for " .. key end
      value = raw:sub(i + 1, j - 1)
      i = j + 1
    else
      local j = i
      while j <= n and not raw:sub(j, j):match("[%s,;]") do j = j + 1 end
      value = raw:sub(i, j - 1)
      i = j
    end
    if seen[key] then
      for _, pair in ipairs(out) do if pair.key == key then pair.value = value end end
    else
      seen[key] = true
      out[#out + 1] = { key = key, value = value }
    end
  end
  return out
end

local function parse_threads_plain(out)
  local threads = {}
  for _, line in ipairs(split_lines(out)) do
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= ""
      and not trimmed:match("^No threads found")
      and not trimmed:match("^ID[%s]")
      and not trimmed:match("^%-+$")
    then
      local id, rest = trimmed:match("^([^%s]+)%s*(.*)$")
      if id then
        threads[#threads + 1] = {
          id = id,
          summary = rest ~= "" and rest or id,
          subtitle = id,
        }
      end
    end
  end
  return threads
end

M.THREAD_HARNESS_ALIASES = {
  agy = "antigravity",
  claude = "claude-code",
}

function M.normalize_thread_harness(name)
  if type(name) ~= "string" then
    return nil, "invalid destination harness"
  end
  local clean = name:gsub("^%s+", ""):gsub("%s+$", ""):lower()
  if clean == "" then
    return nil, "invalid destination harness"
  end
  local mapped = M.THREAD_HARNESS_ALIASES[clean] or clean
  if not mapped:match("^[a-z][a-z0-9-]*$") then
    return nil, "invalid destination harness"
  end
  return mapped, nil
end

local function parse_codex_index_line(line)
  if type(rex) == "table" and type(rex.json) == "table" and rex.json.decode ~= nil then
    local ok, obj = pcall(rex.json.decode, line)
    if ok and type(obj) == "table" and type(obj.id) == "string" and type(obj.thread_name) == "string" then
      return obj.id, obj.thread_name, obj.updated_at
    end
  end
  local id = line:match('"id"%s*:%s*"([^"]+)"')
  local name = line:match('"thread_name"%s*:%s*"((?:[^"\\]|\\.)*)"')
  if not name then
    -- Lua patterns lack (?:...), so unescape-aware scan:
    local pos = line:find('"thread_name"%s*:%s*"')
    if pos then
      local q = line:find('"', pos + 13)
      if q then
        local out, i = {}, q + 1
        while i <= #line do
          local c = line:sub(i, i)
          if c == '"' then
            name = table.concat(out)
            break
          elseif c == "\\" and i < #line then
            local nxt = line:sub(i + 1, i + 1)
            out[#out + 1] = nxt
            i = i + 2
          else
            out[#out + 1] = c
            i = i + 1
          end
        end
      end
    end
  end
  local updated_at = line:match('"updated_at"%s*:%s*"([^"]+)"')
  return id, name, updated_at
end

function M.codex_thread_titles()
  local codex_home = os.getenv("CODEX_HOME")
  if not codex_home or codex_home == "" then
    local home = os.getenv("HOME") or ""
    if home == "" then return {}, {} end
    codex_home = home .. "/.codex"
  end
  local fh = io.open(codex_home .. "/session_index.jsonl", "r")
  if not fh then
    return {}, {}
  end
  -- Read the whole file: Rex's fh:lines() splits lines longer than 4096 bytes.
  local raw = fh:read("*a") or ""
  fh:close()
  -- Codex appends a line each time a chat is renamed: its last line is its newest, in
  -- both title and place.
  local by_id = {}
  local order = {}
  for _, line in ipairs(split_lines(raw)) do
    if line ~= "" then
      local id, name, updated_at = parse_codex_index_line(line)
      if id and id ~= "" and name and name ~= "" then
        order[#order + 1] = id
        by_id[id] = { id = id, title = name, updated_at = updated_at }
      end
    end
  end
  local titles = {}
  local ordered = {}
  for i = #order, 1, -1 do
    local entry = by_id[order[i]]
    if not titles[entry.id] then
      titles[entry.id] = entry.title
      ordered[#ordered + 1] = entry
    end
  end
  return titles, ordered
end

local function format_thread_entry(item, codex_titles)
  if type(item) ~= "table" then return nil end
  local t = type(item.session) == "table" and item.session or item
  local id = t.atuin_id or t.id or t.session_id
  if not id or id == "" then return nil end
  local codex_title = (t.harness == "codex" and codex_titles and t.session_id and codex_titles[t.session_id]) or nil
  local raw_title = (type(t.title) == "string" and t.title ~= "" and t.title)
    or codex_title
    or (type(t.preview) == "string" and t.preview ~= "" and t.preview)
    or id
  local title = raw_title:gsub("[%s]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  title = M.clip(title, 80)
  if title == "" then
    title = id
  end
  local meta = {}
  if t.harness and t.harness ~= "" then meta[#meta + 1] = t.harness end
  if t.message_count then meta[#meta + 1] = tostring(t.message_count) .. " msgs" end
  if t.cwd and t.cwd ~= "" then meta[#meta + 1] = t.cwd end
  return {
    id = id,
    session_id = t.session_id,
    summary = title,
    subtitle = #meta > 0 and table.concat(meta, " · ") or id,
    harness = t.harness,
    cwd = t.cwd,
    host = t.host,
    updated_at = t.updated_at or t.started_at,
  }
end

local function decode_threads_json(out, codex_titles)
  if not (type(rex) == "table" and type(rex.json) == "table" and rex.json.decode ~= nil) then
    return nil
  end
  -- Atuin can print a warning ahead of the JSON, and a decoder may raise on it.
  local ok, decoded = pcall(rex.json.decode, out)
  if not ok or type(decoded) ~= "table" then
    return nil, "could not read atuin's thread list (unexpected output)"
  end
  local threads = {}
  for _, item in ipairs(decoded) do
    local entry = format_thread_entry(item, codex_titles)
    if entry then
      threads[#threads + 1] = entry
    end
  end
  return threads
end

function M.threads_list(cfg, opts)
  if type(opts) == "number" then
    opts = { limit = opts }
  else
    opts = opts or {}
  end

  local use_json = type(rex) == "table" and type(rex.json) == "table" and rex.json.decode ~= nil
  local argv = { cfg.atuin_bin, "threads", "list" }
  if opts.workspace and opts.workspace ~= "" then
    argv[#argv + 1] = "--workspace"
    argv[#argv + 1] = opts.workspace
  end
  if opts.exclude_subagents ~= nil and opts.exclude_subagents or (opts.exclude_subagents == nil and cfg.exclude_subagents) then
    argv[#argv + 1] = "--exclude-subagents"
  end
  if opts.limit then
    argv[#argv + 1] = "--limit"
    argv[#argv + 1] = tostring(opts.limit)
  end
  if use_json then
    argv[#argv + 1] = "--style"
    argv[#argv + 1] = "json"
  end

  local out, err = exec_capture(argv)
  if not out then
    return {}, err
  end

  local codex_titles = M.codex_thread_titles()
  local decoded, derr = decode_threads_json(out, codex_titles)
  if decoded then
    return decoded, nil
  end
  -- Asked for JSON and got something else: plain-text parsing would invent threads from it.
  if use_json then return {}, derr end

  return parse_threads_plain(out), nil
end

function M.threads_search(cfg, query, opts)
  opts = opts or {}
  local terms = {}
  for w in tostring(query or ""):gmatch("%S+") do
    terms[#terms + 1] = w
  end
  if #terms == 0 then
    return {}, "empty search query"
  end

  local norm_harness = nil
  if opts.harness and opts.harness ~= "" then
    local herr
    norm_harness, herr = M.normalize_thread_harness(opts.harness)
    if not norm_harness then
      return {}, herr
    end
  end

  local limit = opts.limit or 25
  local use_json = type(rex) == "table" and type(rex.json) == "table" and rex.json.decode ~= nil
  local argv = { cfg.atuin_bin, "threads", "search" }
  if norm_harness then
    argv[#argv + 1] = "--harness"
    argv[#argv + 1] = norm_harness
  end
  argv[#argv + 1] = "--limit"
  argv[#argv + 1] = tostring(limit)
  if use_json then
    argv[#argv + 1] = "--style"
    argv[#argv + 1] = "json"
  end
  argv[#argv + 1] = "--"
  for _, w in ipairs(terms) do
    argv[#argv + 1] = w
  end

  local out, err = exec_capture(argv)
  local codex_titles, codex_ordered = M.codex_thread_titles()

  local atuin_hits = {}
  if out then
    local decoded, derr = decode_threads_json(out, codex_titles)
    if decoded then
      atuin_hits = decoded
    elseif use_json then
      out, err = nil, derr
    else
      atuin_hits = parse_threads_plain(out)
    end
  end

  local seen_ids = {}
  for _, entry in ipairs(atuin_hits) do
    seen_ids[entry.id] = true
    if entry.session_id and entry.session_id ~= "" then
      seen_ids[entry.session_id] = true
    end
  end

  local title_hits = {}
  if not norm_harness or norm_harness == "codex" then
    local lower_terms = {}
    for i, w in ipairs(terms) do
      lower_terms[i] = w:lower()
    end
    for _, item in ipairs(codex_ordered) do
      if not seen_ids[item.id] then
        local hay = item.title:lower()
        local matched = true
        for _, term in ipairs(lower_terms) do
          if not hay:find(term, 1, true) then
            matched = false
            break
          end
        end
        if matched then
          seen_ids[item.id] = true
          title_hits[#title_hits + 1] = {
            id = item.id,
            session_id = item.id,
            summary = item.title,
            subtitle = "codex · Codex title (" .. item.id:sub(1, 8) .. ")",
            harness = "codex",
          }
        end
      end
    end
  end

  if not out and #title_hits == 0 then
    -- A search that finds nothing can exit 1 and print nothing.
    if err == "exit 1" then err = nil end
    return {}, err
  end

  local merged = {}
  for _, entry in ipairs(title_hits) do
    merged[#merged + 1] = entry
    if #merged >= limit then return merged, nil end
  end
  for _, entry in ipairs(atuin_hits) do
    merged[#merged + 1] = entry
    if #merged >= limit then return merged, nil end
  end
  return merged, nil
end

-- Most bytes of one history command kept in a handoff.
M.HANDOFF_COMMAND_BYTES = 2000
-- Most bytes of the note in a handoff.
M.HANDOFF_NOTE_BYTES = 8000
-- Most bytes of a whole handoff. Linux takes at most 128 KiB in one argument.
M.HANDOFF_BYTES = 120000

function M.build_handoff_payload(cfg, meta)
  local lines = {
    "# Rex + Atuin Harness Handoff",
    "harness=" .. tostring(meta.harness or ""),
    "cwd=" .. tostring(meta.cwd or ""),
    "branch=" .. tostring(meta.branch or ""),
    "session=" .. tostring(meta.session_id or ""),
    "block=" .. tostring(meta.block_id or ""),
    "saved_at=" .. os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
  local home = os.getenv("HOME")
  if home and home ~= "" and meta.cwd and
      (meta.cwd == home or meta.cwd:sub(1, #home + 1) == home .. "/") then
    lines[#lines + 1] = "home_relative=1"
    lines[#lines + 1] = "relative_cwd=" .. meta.cwd:sub(#home + 2)
  end
  if meta.session_label and meta.session_label ~= "" then
    lines[#lines + 1] = "session_label=" .. tostring(meta.session_label)
  end
  if meta.window_label and meta.window_label ~= "" then
    lines[#lines + 1] = "window_label=" .. tostring(meta.window_label)
  end
  if meta.note and meta.note ~= "" then
    local note = tostring(meta.note)
    -- Like a command, a pasted note must not push the one argument past the OS limit.
    if #note > M.HANDOFF_NOTE_BYTES then
      note = M.clip(note, M.HANDOFF_NOTE_BYTES) .. " ...(clipped)"
    end
    lines[#lines + 1] = "note=" .. note
  end
  if meta.history and #meta.history > 0 then
    lines[#lines + 1] = "## Recent Commands"
    -- The payload is one argv entry of `atuin kv set`: neither a huge pasted command nor
    -- a long list may push it past the OS argument limit. The list is oldest first, so
    -- fill the room left from its end.
    local room = M.HANDOFF_BYTES - #table.concat(lines, "\n")
    local newest_first = {}
    for i = math.min(#meta.history, cfg.history_limit or 8), 1, -1 do
      local item = meta.history[i]
      local command = tostring(item.command)
      if #command > M.HANDOFF_COMMAND_BYTES then
        command = M.clip(command, M.HANDOFF_COMMAND_BYTES) .. " ...(clipped)"
      end
      local line = string.format("[%s] %s", tostring(item.exit), command)
      room = room - #line - 1
      if room < 0 then break end
      newest_first[#newest_first + 1] = line
    end
    for i = #newest_first, 1, -1 do lines[#lines + 1] = newest_first[i] end
  end
  return table.concat(lines, "\n")
end

-- ---------------------------------------------------------------------------
-- JSON helpers (prefer rex.json; flat-object fallback for standalone Lua / e2e)
-- ---------------------------------------------------------------------------
-- A code point as UTF-8.
local function utf8_char(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40) end
  if cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  end
  return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
    0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

-- The \uXXXX escape whose digits start at pos, joining a surrogate pair. Returns the
-- UTF-8 text and where the escape ends, or nil when it is not a valid escape.
local function parse_json_unicode(s, pos)
  local hex = s:match("^%x%x%x%x", pos)
  if not hex then return nil end
  local cp, after = tonumber(hex, 16), pos + 4
  if cp >= 0xD800 and cp <= 0xDBFF then
    local low = s:match("^\\u(%x%x%x%x)", after)
    low = low and tonumber(low, 16)
    if not (low and low >= 0xDC00 and low <= 0xDFFF) then return nil end
    cp, after = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00), after + 6
  elseif cp >= 0xDC00 and cp <= 0xDFFF then
    return nil
  end
  return utf8_char(cp), after
end

local function parse_json_string(s, pos)
  if s:sub(pos, pos) ~= '"' then return nil end
  local i, out = pos + 1, {}
  while i <= #s do
    local ch = s:sub(i, i)
    if ch == '"' then
      return table.concat(out), i + 1
    elseif ch == "\\" then
      i = i + 1
      local esc = s:sub(i, i)
      if esc == "n" then out[#out + 1] = "\n"
      elseif esc == "r" then out[#out + 1] = "\r"
      elseif esc == "t" then out[#out + 1] = "\t"
      elseif esc == "b" then out[#out + 1] = "\8"
      elseif esc == "f" then out[#out + 1] = "\12"
      elseif esc == "u" then
        local text, after = parse_json_unicode(s, i + 1)
        if not text then return nil end
        out[#out + 1] = text
        i = after - 1
      elseif esc == '"' or esc == "\\" or esc == "/" then out[#out + 1] = esc
      else return nil end
    else
      out[#out + 1] = ch
    end
    i = i + 1
  end
  return nil
end

local function decode_flat_json(text)
  if type(text) ~= "string" then return nil end
  local body = text:match("^%s*{(.*)}%s*$")
  if not body then return nil end
  local out = {}
  local i, len = 1, #body
  while i <= len do
    local s = body:find("%S", i)
    if not s then break end
    local k, after_k = parse_json_string(body, s)
    if not k then return nil end
    local colon = body:match("^%s*:%s*()", after_k)
    if not colon then return nil end
    local ch = body:sub(colon, colon)
    local val, after_v
    if ch == '"' then
      val, after_v = parse_json_string(body, colon)
      if val == nil then return nil end
    elseif body:sub(colon, colon + 3) == "true" then
      val, after_v = true, colon + 4
    elseif body:sub(colon, colon + 4) == "false" then
      val, after_v = false, colon + 5
    else
      local num_str, pos = body:match("^(-?%d+%.?%d*)()", colon)
      if not num_str then return nil end
      val, after_v = tonumber(num_str), pos
    end
    out[k] = val
    local next_tok = body:find("%S", after_v)
    if not next_tok then break end
    if body:sub(next_tok, next_tok) ~= "," then return nil end
    i = next_tok + 1
  end
  return out
end

local JSON_CONTROL = { ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t", ["\8"] = "\\b", ["\12"] = "\\f" }

-- JSON allows no raw control character inside a string.
local function json_escape(s)
  local escaped = tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"')
  escaped = escaped:gsub("%c", function(c)
    if c == "\127" then return nil end
    return JSON_CONTROL[c] or string.format("\\u%04x", c:byte())
  end)
  return escaped
end

local function json_encode_flat(tbl)
  if type(rex) == "table" and type(rex.json) == "table" and rex.json.encode ~= nil then
    local ok, encoded = pcall(rex.json.encode, tbl)
    if ok and type(encoded) == "string" then return encoded end
  end
  local keys = {}
  for k in pairs(tbl) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    local v = tbl[k]
    local enc
    if type(v) == "string" then
      enc = '"' .. json_escape(v) .. '"'
    elseif type(v) == "boolean" then
      enc = v and "true" or "false"
    elseif type(v) == "number" then
      enc = tostring(v)
    end
    if enc then
      parts[#parts + 1] = '"' .. json_escape(k) .. '":' .. enc
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function json_decode(text)
  if type(rex) == "table" and type(rex.json) == "table" and rex.json.decode ~= nil then
    local ok, v = pcall(rex.json.decode, text)
    if ok and type(v) == "table" then return v end
  end
  return decode_flat_json(text)
end

-- ---------------------------------------------------------------------------
-- Synced settings overrides (`atuin kv`, namespace = cfg.kv_namespace). Each
-- setting has its own entry, "settings/<name>", so saving one never rewrites
-- another. "settings/overrides" (all of them as JSON) is the older format, still
-- written for machines on an older version; a per-setting entry wins over it.
-- ---------------------------------------------------------------------------
M.SETTINGS_PREFIX = "settings/"
M.SETTINGS_KEY = "settings/overrides"

local function setting_keys(cfg)
  local keys, err = M.kv_list(cfg)
  if err then return nil, err end
  local out = {}
  for _, k in ipairs(keys) do
    if k:sub(1, #M.SETTINGS_PREFIX) == M.SETTINGS_PREFIX and k ~= M.SETTINGS_KEY then out[#out + 1] = k end
  end
  return out, nil
end

-- Returns the saved overrides, {} when none are saved (`atuin kv get` prints
-- nothing and exits 0 for a missing key), or nil and an error when unreadable.
function M.settings_load(cfg, opts)
  local raw, err = M.kv_get(cfg, M.SETTINGS_KEY, nil, opts)
  if not raw then return nil, err end
  local out = {}
  if raw ~= "" then
    out = json_decode(raw)
    if type(out) ~= "table" then
      return nil, "invalid JSON in " .. M.SETTINGS_KEY
    end
  end
  local keys, list_err = setting_keys(cfg)
  if not keys then return nil, list_err end
  for _, k in ipairs(keys) do
    local v, get_err = M.kv_get(cfg, k, nil, opts)
    if not v then return nil, get_err end
    if v ~= "" then
      if v == "true" or v == "false" then
        v = v == "true"
      else
        v = tonumber(v) or v
      end
      out[k:sub(#M.SETTINGS_PREFIX + 1)] = v
    end
  end
  return out, nil
end

-- Saves overrides[key], then everything saved in the older format. Without a key,
-- only the older format is written.
function M.settings_save(cfg, overrides, key)
  overrides = overrides or {}
  if key then
    local ok, err = M.kv_set(cfg, M.SETTINGS_PREFIX .. key, tostring(overrides[key]))
    if not ok then return nil, err end
  end
  return M.kv_set(cfg, M.SETTINGS_KEY, json_encode_flat(overrides))
end

function M.settings_reset(cfg)
  local keys, err = setting_keys(cfg)
  if not keys then return nil, err end
  for _, k in ipairs(keys) do
    local ok, del_err = M.kv_delete(cfg, k)
    if not ok then return nil, del_err end
  end
  return M.kv_delete(cfg, M.SETTINGS_KEY)
end

-- ---------------------------------------------------------------------------
-- agent-run profiles (dotfiles bin/agent-run): chains of {harness, model}
-- entries synced in `atuin kv` namespace "agent-run" (keys: profiles, active).
-- ---------------------------------------------------------------------------

function M.entry_id(entry)
  local model = entry.model
  if not model or model == "" then model = "default" end
  return tostring(entry.harness) .. "/" .. model
end

local function home_path(rel)
  return (os.getenv("HOME") or "") .. "/" .. rel
end

--- Returns profiles (name -> { chain = { {harness, model}, ... } }), active name, err.
function M.agent_run_profiles(cfg)
  local ns = cfg.agent_run_namespace or "agent-run"
  local profiles
  local raw = M.kv_get(cfg, "profiles", ns)
  if raw and raw ~= "" then profiles = json_decode(raw) end
  if not profiles then -- atuin unreachable: fall back to agent-run's local cache
    local cached = exec_capture({ "/bin/cat", home_path(".config/agent-run/profiles.json") })
    local doc = cached and json_decode(cached)
    profiles = doc and doc.profiles
    if not profiles then return nil, nil, "no agent-run profiles (run `agent-run init`)" end
  end
  local active = M.kv_get(cfg, "active", ns)
  if not active or active == "" or not profiles[active] then active = "default" end
  return profiles, active, nil
end

function M.agent_run_set_active(cfg, name)
  return M.kv_set(cfg, "active", name, cfg.agent_run_namespace or "agent-run")
end

local function exhausted_map()
  local out = exec_capture({ "/bin/cat", home_path(".cache/agent-run/exhausted.json") })
  local doc = out and json_decode(out) or {}
  local now_ms = os.time() * 1000
  local live = {}
  for k, v in pairs(doc) do
    if type(v) == "table" and (tonumber(v["until"]) or 0) > now_ms then live[k] = true end
  end
  return live
end

--- First chain entry that is not exhausted and not github-copilot/*; nil when none.
function M.agent_run_first_entry(profile)
  local ex = exhausted_map()
  for _, e in ipairs(profile and profile.chain or {}) do
    local copilot = tostring(e.model or ""):lower():find("^github%-copilot/") ~= nil
    if not copilot and not ex[M.entry_id(e)] and not ex[tostring(e.harness) .. "/*"] then
      return e
    end
  end
  return nil
end

return M
