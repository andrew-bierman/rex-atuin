-- Find agent chats for Atuin: Resume.
--
-- One search box. Words combine (every word must match) across the Atuin title,
-- Rex session/window/pane names, session or thread IDs (or a prefix), Rex block
-- IDs, folder or repo, agent, machine and conversation text.
-- Quick filters: agent:NAME  host:NAME (or machine:NAME)  is:here  is:open  is:closed.
--
-- The Atuin side is the dotfiles `chat` helper (`chat list`, ndjson) when it is
-- installed, so the plugin and `chat` share one search. Without it the plugin
-- uses Atuin's own full-text search (`atuin threads search`), which already
-- matches titles, IDs, ID prefixes and conversation text. The Rex side (names,
-- open panes, block IDs) comes from the link store in links.lua, which `chat`
-- reads too.
local atuin = require("rex_atuin.atuin")
local links = require("rex_atuin.links")

local M = {}

local OPEN_MINUTES = 10
-- Most chats looked up one by one (each costs an atuin run or two) in a search.
local MAX_LOOKUPS = 20
-- Newest chats read at once to resolve IDs found by Rex name or Codex title.
local RECENT_ROWS = 2000

-- Atuin's harness names. A filter that is one of these must match exactly: "pi" is
-- also inside "copilot".
local HARNESSES = {}
for name in ("claude-code codex copilot grok hermes kiro opencode pi omp amp vibe antigravity"):gmatch("%S+") do
  HARNESSES[name] = true
end

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function decode(s)
  if not (type(rex) == "table" and type(rex.json) == "table" and rex.json.decode ~= nil) then return nil end
  local ok, v = pcall(rex.json.decode, s)
  if ok then return v end
  return nil
end

-- words, filters from the search box text.
function M.parse_query(q)
  local words, f = {}, {}
  for tok in tostring(q or ""):gmatch("%S+") do
    local k, v = tok:match("^(%a+):(.+)$")
    k = k and k:lower()
    if k == "agent" then
      f.agent = atuin.THREAD_HARNESS_ALIASES[v:lower()] or v:lower()
    elseif k == "host" or k == "machine" then
      f.host = v:lower()
    elseif k == "is" and v:lower() == "open" then
      f.open = true
    elseif k == "is" and v:lower() == "closed" then
      f.closed = true
    elseif k == "is" and v:lower() == "here" then
      f.here = true
    else
      words[#words + 1] = tok
    end
  end
  return words, f
end

-- An ID or ID prefix: one token of ID characters with a digit, at least 6 long.
function M.looks_like_id(s)
  s = trim(s)
  return #s >= 6 and not s:find("%s") and s:match("^[%w%-_:%.]+$") ~= nil and s:find("%d") ~= nil
end

local function iso_epoch(iso)
  local s = tostring(iso or "")
  local y, mo, d, h, mi, sec, rest = s:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)(.*)$")
  if not y then return nil end
  -- Fractional seconds are not needed for age or open/closed checks.
  local frac = rest:match("^%.%d+")
  if frac then rest = rest:sub(#frac + 1) end
  local offset = 0
  if rest ~= "" and rest ~= "Z" and rest ~= "z" then
    local sign, oh, om = rest:match("^([+-])(%d%d):?(%d%d)$")
    if not sign then return nil end
    offset = (tonumber(oh) * 3600 + tonumber(om) * 60) * (sign == "-" and -1 or 1)
  end
  y, mo, d, h, mi, sec = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(sec)
  if not (y and mo and d and h and mi and sec) then return nil end
  -- Howard Hinnant's days_from_civil: exact UTC math, independent of the local time zone.
  local yy = mo <= 2 and y - 1 or y
  local era = math.floor(yy / 400)
  local yoe = yy - era * 400
  local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + h * 3600 + mi * 60 + sec - offset
end

function M.age(iso, now)
  local t = iso_epoch(iso)
  if not t then return "" end
  local s = math.max(0, (now or os.time()) - t)
  if s < 90 then return "now" end
  if s < 5400 then return string.format("%dm", math.floor(s / 60 + 0.5)) end
  if s < 129600 then return string.format("%dh", math.floor(s / 3600 + 0.5)) end
  return string.format("%dd", math.floor(s / 86400 + 0.5))
end

local function recently_updated(iso)
  local t = iso_epoch(iso)
  return t ~= nil and os.time() - t < OPEN_MINUTES * 60
end

-- Whether a chat may be running. A closed link only says its Rex pane is gone: a
-- chat that changed after that runs somewhere Rex can't see. The margin covers a
-- last message Atuin stamps just after the pane closed.
local CLOSE_MARGIN = 60
function M.maybe_open(link, updated_at)
  if link and link.open == true then return true end
  if not recently_updated(updated_at) then return false end
  local closed = link and iso_epoch(link.closed_at)
  return not closed or iso_epoch(updated_at) > closed + CLOSE_MARGIN
end

-- Normalize one thread object (atuin list/search JSON or a `chat list` row).
function M.row(t)
  if type(t) ~= "table" then return nil end
  if type(t.session) == "table" then t = t.session end
  if not t.session_id and not t.atuin_id then return nil end
  return {
    harness = t.harness,
    session_id = t.session_id or t.atuin_id,
    atuin_id = t.atuin_id or t.session_id,
    host = t.host,
    host_label = t.host_label,
    cwd = t.cwd,
    title = t.title,
    preview = t.preview,
    updated_at = t.updated_at or t.started_at,
    started_at = t.started_at,
    open = t.open,
    parent = t.parent,
  }
end

local function rows_from(out)
  local rows = {}
  local doc = decode(out)
  if type(doc) == "table" and (doc[1] ~= nil or next(doc) == nil) then
    for _, t in ipairs(doc) do
      local r = M.row(t)
      if r then rows[#rows + 1] = r end
    end
    return rows
  end
  for line in tostring(out):gmatch("[^\n]+") do
    local r = M.row(decode(line))
    if r then rows[#rows + 1] = r end
  end
  return rows
end

-- The `chat` helper, if installed (cfg.chat_bin = false turns it off).
function M.chat_bin(cfg)
  if cfg.chat_bin == false then return nil end
  local bin = atuin.resolve_bin(cfg.chat_bin or "chat")
  if type(bin) == "string" and bin:find("/", 1, true) then return bin end
  return nil
end

-- A count for a command line: whole, since a float prints as "7.0" and Atuin refuses that.
local function whole(n, at_least)
  return string.format("%d", math.max(at_least, math.floor(math.min(n, 1e9))))
end

local function since_arg(days)
  -- os.date refuses a fractional second count (chat_days = 0.3333).
  -- Not before 1970: Atuin refuses a negative year, and math.huge has no date at all.
  return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(math.max(0, os.time() - (days or 30) * 86400)))
end

local function from_chat(cfg, bin, words, f, cwd)
  -- `chat` reads --print, --host and the like as its own flags wherever they stand, and
  -- knows no "--" to end them. Atuin's search does.
  for _, w in ipairs(words) do
    if w:sub(1, 2) == "--" then return nil end
  end
  -- Days since 1970 at most, as in since_arg: `chat` turns them into a date too.
  local days = math.min(cfg.chat_days or 30, math.floor(os.time() / 86400))
  local argv = { bin, "list", "--days", whole(math.ceil(days), 1) }
  if f.agent then argv[#argv + 1] = "--agent"; argv[#argv + 1] = f.agent end
  if f.host then argv[#argv + 1] = "--host"; argv[#argv + 1] = f.host end
  if f.here then argv[#argv + 1] = "--here" end
  for _, w in ipairs(words) do argv[#argv + 1] = w end
  if f.here and cwd and cwd ~= "" then
    -- `chat --here` means the folder it runs in.
    local wrapped = { "/bin/sh", "-c", 'cd -- "$1" && shift && exec "$@"', "rex-atuin", cwd }
    for _, a in ipairs(argv) do wrapped[#wrapped + 1] = a end
    argv = wrapped
  end
  local out, err = atuin.exec(argv)
  if not out then return nil, err end
  local rows = rows_from(out)
  -- For a single word that is a chat's ID, `chat list` prints the command to resume it.
  if #rows == 0 and out:find("%S") then return nil, "its output was not a list of chats" end
  return rows, nil
end

local from_atuin
function from_atuin(cfg, words, limit, f)
  local argv
  if #words > 0 then
    f = f or {}
    -- Filters run on Atuin's best matches, so let Atuin apply the agent itself and
    -- read further for the ones it can't apply, or most matches are never seen.
    local narrow = f.host or f.here or f.open or f.closed
    argv = { cfg.atuin_bin, "threads", "search", "--limit", whole(cfg.search_limit or (narrow and 2000 or 200), 1), "--style", "json" }
    if f.agent and HARNESSES[f.agent] then
      argv[#argv + 1] = "--harness"
      argv[#argv + 1] = f.agent
    end
    argv[#argv + 1] = "--"
    for _, w in ipairs(words) do argv[#argv + 1] = w end
  else
    argv = { cfg.atuin_bin, "threads", "list", "--since", since_arg(cfg.chat_days), "--style", "json" }
    if cfg.exclude_subagents ~= false then argv[#argv + 1] = "--exclude-subagents" end
    if limit then
      argv[#argv + 1] = "--limit"
      argv[#argv + 1] = tostring(limit)
    end
  end
  local out, err = atuin.exec(argv)
  if not out then return nil, err end
  local rows, listed = {}, rows_from(out)
  local capped = limit ~= nil and #listed >= limit
  for _, r in ipairs(listed) do
    if not (cfg.exclude_subagents ~= false and r.parent) then rows[#rows + 1] = r end
  end
  -- A short ID prefix shared by several chats (time-ordered IDs often share their
  -- first 8 characters) isn't in any message text, so list the chats it starts.
  if #rows == 0 and #words == 1 and M.looks_like_id(words[1]) then
    local prefix = words[1]:lower()
    local all = from_atuin(cfg, {})
    for _, r in ipairs(all or {}) do
      if tostring(r.session_id):lower():sub(1, #prefix) == prefix or tostring(r.atuin_id):lower():sub(1, #prefix) == prefix then
        rows[#rows + 1] = r
      end
    end
  end
  return rows, nil, capped
end

-- A thread and the folder of its first message, without reading a whole conversation
-- (which can be over 100 MB) into Rex: ndjson prints the thread, then its messages.
-- The second result is what Atuin said instead of a thread.
local function show(cfg, id)
  local out = atuin.exec({
    "/bin/sh", "-c", '"$1" threads show "$2" --style ndjson 2>&1 | head -n 50', "rex-atuin", atuin.resolve_bin(cfg.atuin_bin), id,
  })
  local row, said
  for line in tostring(out or ""):gmatch("[^\n]+") do
    local doc = decode(line)
    if not row and type(doc) ~= "table" then
      said = (said and said .. "\n" or "") .. line
    elseif not row then
      row = M.row(doc)
      if not row then return nil, said end
    elseif type(doc) == "table" and type(doc.cwd) == "string" and doc.cwd ~= "" then
      row.start_cwd = doc.cwd
      break
    end
  end
  return row, said
end

-- One thread by exact ID or unique ID prefix (session/thread ID or Atuin ID).
-- `atuin threads show` resolves both kinds of ID; search also matches a session ID inside text.
-- Two agents can share a session ID: opts.harness (or a string opts) says which one is meant, else the newest wins.
-- opts.recent = false skips the read of recent chats (the caller already has them).
-- Without a match, returns nil, the number of chats sharing the prefix, and any Atuin error.
function M.lookup(cfg, id, opts)
  local harness = type(opts) == "string" and opts or (type(opts) == "table" and opts.harness or nil)
  local skip_recent = type(opts) == "table" and opts.recent == false
  local given = trim(id)
  id = given:lower()
  if id == "" then return nil end
  -- Atuin compares IDs exactly, so try the ID as typed before its lower-case form.
  local shown, said = show(cfg, given)
  if not shown and given ~= id then
    local lshown, lsaid = show(cfg, id)
    -- Keep "more than one agent": the lower-case form only adds "no thread with id".
    if not (said and said:find("more than one agent", 1, true)) then said = lsaid or said end
    shown = lshown
  end
  if shown then return shown end
  if said and said:find("more than one agent", 1, true) then
    local best
    for _, r in ipairs(from_atuin(cfg, {}, RECENT_ROWS) or {}) do
      if tostring(r.session_id):lower() == id then
        local better = not best
          or (r.harness == harness and best.harness ~= harness)
          or ((r.harness == harness) == (best.harness == harness) and tostring(r.updated_at or "") > tostring(best.updated_at or ""))
        if better then best = r end
      end
    end
    if best then return best end
  end
  local hits, seen = {}, {}
  local function scan(rows)
    for _, r in ipairs(rows or {}) do
      local sid, aid = tostring(r.session_id):lower(), tostring(r.atuin_id):lower()
      if sid == id or aid == id then return r end
      if (sid:sub(1, #id) == id or aid:sub(1, #id) == id) and not seen[sid] then
        seen[sid] = true
        hits[#hits + 1] = r
      end
    end
  end
  local out, err = atuin.exec({ cfg.atuin_bin, "threads", "search", "--limit", "20", "--style", "json", "--", given })
  local exact = scan(out and rows_from(out))
  if exact then return exact end
  -- A prefix several chats share is in no message text, so search finds none of them
  -- (and `threads show` refuses it): read the recent chats to tell "none" from "several".
  if #hits == 0 and M.looks_like_id(id) and not skip_recent then
    exact = scan(from_atuin(cfg, {}, RECENT_ROWS))
    if exact then return exact end
  end
  if #hits == 1 then return hits[1] end
  -- A search that finds nothing can exit 1 and print nothing.
  if err == "exit 1" then err = nil end
  return nil, #hits, err
end

-- This machine's Atuin host ID (threads carry the host they ran on).
-- A machine with no local threads has none to read; remember that for a few
-- minutes so the picker doesn't run atuin once per row.
-- A failed read is not "no threads": retry that sooner. `again` reads at once in both
-- cases, as this machine's first chat may be newer than the last read.
local LOCAL_HOST_RETRY, LOCAL_HOST_ERROR_RETRY = 300, 30
function M.local_host(cfg, again)
  if cfg._local_host then return cfg._local_host end
  local wait = cfg._local_host_failed and LOCAL_HOST_ERROR_RETRY or LOCAL_HOST_RETRY
  if not again and cfg._local_host_missing_at and os.time() - cfg._local_host_missing_at < wait then return nil end
  local out = atuin.exec({ cfg.atuin_bin, "threads", "list", "--this-host", "--limit", "1", "--style", "json" })
  local rows = out and rows_from(out) or {}
  cfg._local_host = rows[1] and rows[1].host or nil
  cfg._local_host_failed = out == nil
  cfg._no_local_threads = type(out and decode(out)) == "table" and #rows == 0
  cfg._local_host_missing_at = (not cfg._local_host) and os.time() or nil
  return cfg._local_host
end

-- Whether a chat ran on another machine. A machine with no chats of its own (a new one
-- that just synced) can't name its host ID, but then every chat with a host is another's.
function M.ran_elsewhere(cfg, row)
  if not row.host then return false end
  local here = M.local_host(cfg, true)
  if here then return row.host ~= here end
  return cfg._no_local_threads == true
end

local function short_host(id)
  local clean = tostring(id or ""):gsub("%-", "")
  return clean ~= "" and ("host-" .. clean:sub(-4)) or "?"
end

function M.host_label(cfg, row)
  if row.host_label and row.host_label ~= "" then return row.host_label end
  local here = M.local_host(cfg)
  if here and row.host == here then
    local h = links.hostname()
    if h then return h end
  end
  return short_host(row.host)
end

local function contains(hay, needle)
  return hay ~= nil and tostring(hay):lower():find(needle, 1, true) ~= nil
end

local function under(path, dir)
  if not path or not dir or dir == "" then return false end
  if dir == "/" then return path:sub(1, 1) == "/" end
  return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

local function agent_matches(harness, want)
  if HARNESSES[want] then return harness == want end
  return contains(harness, want)
end

-- Find chats. Returns rows (newest first) and the source used ("chat" or "atuin").
-- opts.limit caps an unfiltered list, so a busy machine's tens of thousands of chats
-- aren't read only to show the newest few hundred. The fourth result is true when
-- that cap was reached, so older chats exist.
-- Each row may carry: link (links.lua record), rex_names, open, match ("rex name" or "guess").
function M.find(cfg, query, opts)
  opts = opts or {}
  local words, f = M.parse_query(query)
  for k, v in pairs(opts.filters or {}) do f[k] = v end
  -- Rows are compared in lower case; action arguments and picked values may not be.
  if f.agent then
    f.agent = f.agent:lower()
    f.agent = atuin.THREAD_HARNESS_ALIASES[f.agent] or f.agent
  end
  if f.host then f.host = f.host:lower() end
  local cwd = opts.cwd

  local rows, source, err, capped
  local bin = M.chat_bin(cfg)
  if bin then
    rows, err = from_chat(cfg, bin, words, f, cwd)
    source = "chat"
  end
  if not rows then
    if err and type(rex) == "table" and rex.log then rex.log("rex-atuin: chat failed, using atuin: " .. tostring(err)) end
    local plain = #words == 0 and next(f) == nil
    rows, err, capped = from_atuin(cfg, words, plain and opts.limit or nil, f)
    source = "atuin"
  end
  if not rows then return {}, source, err end

  local recs = opts.links or links.load()
  local by_chat = links.by_chat(recs)
  local seen = {}
  for _, r in ipairs(rows) do seen[r.session_id] = true end

  -- A session name can match hundreds of old links. The recent chats come from one
  -- list, read when first needed; only the rest are looked up, up to MAX_LOOKUPS.
  local recent
  local lookups = 0
  local function chat_by_id(id, harness)
    if not recent then
      recent = {}
      for _, r in ipairs(from_atuin(cfg, {}, RECENT_ROWS) or {}) do recent[r.session_id] = r end
    end
    if recent[id] then return recent[id] end
    if lookups >= MAX_LOOKUPS then return nil end
    lookups = lookups + 1
    return (M.lookup(cfg, id, { harness = harness, recent = false }))
  end

  -- Rex names and block IDs: a closed pane's old name still finds its chat.
  for _, rec in ipairs(links.match(recs, words)) do
    if not seen[rec.chat_id] then
      seen[rec.chat_id] = true
      local r = chat_by_id(rec.chat_id, rec.harness)
      if r then
        r.match = "rex name"
        rows[#rows + 1] = r
      end
    end
  end

  -- Codex keeps its chat titles in session_index.jsonl, which Atuin doesn't search.
  local codex_titles, codex_ordered = atuin.codex_thread_titles()
  if #words > 0 then
    local added = 0
    for _, item in ipairs(codex_ordered) do
      if added >= 10 then break end
      if not seen[item.id] then
        local hay, all = item.title:lower(), true
        for _, w in ipairs(words) do
          if not hay:find(w:lower(), 1, true) then all = false; break end
        end
        if all then
          seen[item.id] = true
          local r = chat_by_id(item.id, "codex")
          if r then
            rows[#rows + 1] = r
            added = added + 1
          end
        end
      end
    end
  end
  for _, r in ipairs(rows) do
    if r.harness == "codex" and (not r.title or r.title == "") and codex_titles[r.session_id] then
      r.title = codex_titles[r.session_id]
    end
  end

  -- Guess: a live Rex window whose name matches but whose pane reports no chat.
  if #words > 0 and opts.windows then
    for _, w in ipairs(opts.windows) do
      local hay = ((w.session_label or "") .. " " .. (w.window_label or "")):lower()
      local all = true
      for _, word in ipairs(words) do
        if not hay:find(word:lower(), 1, true) then all = false; break end
      end
      if all and w.cwd and w.cwd ~= "" and w.cwd ~= (os.getenv("HOME") or "") then
        for _, t in ipairs(atuin.threads_list(cfg, { workspace = w.cwd, limit = 3 })) do
          local sid = t.session_id or t.id
          if sid and not seen[sid] then
            seen[sid] = true
            rows[#rows + 1] = {
              harness = t.harness, session_id = sid, atuin_id = t.id, cwd = t.cwd, title = t.summary,
              -- Without these it would look closed and local, and resume without a question.
              host = t.host, updated_at = t.updated_at,
              match = "guess", guess_from = w.window_label ~= "" and w.window_label or w.session_label,
            }
          end
        end
      end
    end
  end

  local out = {}
  for _, r in ipairs(rows) do
    local link = by_chat[r.session_id]
    r.link = link
    if link then
      r.open = M.maybe_open(link, r.updated_at)
      local names = {}
      for _, n in ipairs(link.names or {}) do
        if n ~= r.title then names[#names + 1] = n end
      end
      r.rex_names = names
    elseif r.open == nil then
      r.open = M.maybe_open(nil, r.updated_at)
    end
    local keep = true
    if f.agent and not agent_matches(r.harness, f.agent) then keep = false end
    if keep and f.host and not contains(M.host_label(cfg, r), f.host) and not contains(r.host, f.host) then keep = false end
    if keep and f.here and not (under(r.cwd, cwd) or under(link and link.start_cwd, cwd)) then keep = false end
    if keep and f.open and not r.open then keep = false end
    if keep and f.closed and r.open then keep = false end
    if keep then out[#out + 1] = r end
  end
  table.sort(out, function(a, b)
    if (a.match == "guess") ~= (b.match == "guess") then return b.match == "guess" end
    return tostring(a.updated_at or "") > tostring(b.updated_at or "")
  end)
  return out, source, nil, capped
end

-- Where a chat started: the link's record, else its first message's folder.
-- (Atuin's own cwd, and `atuin resume`, use the LAST folder the chat's shell used.)
function M.start_dir(cfg, row)
  if row.link and row.link.start_cwd and row.link.start_cwd ~= "" then return row.link.start_cwd end
  if row.start_cwd then return row.start_cwd end
  local shown = show(cfg, row.atuin_id or row.session_id)
  return shown and shown.start_cwd or row.cwd
end

-- Runs in the new pane, never on Rex's event loop: Atuin may restore the thread
-- from sync. A copy sync hasn't caught up with (a chat still running elsewhere)
-- refuses a plain resume with "this copy has messages sync hasn't got"; only that
-- refusal falls back to --as-is. Any other failure shows Atuin's error and keeps
-- the pane open until Enter, so the reason stays on screen. Atuin's command
-- starts with `cd -- <last folder> &&`; the pane already starts in the chat's
-- start folder, so only the agent command after the last " && " runs, and only
-- if it is plain or single-quoted words starting with a known agent.
M.RESUME_SCRIPT = [=[
fail() {
  echo "rex-atuin: $*" >&2
  if [ -t 0 ]; then printf 'Press Enter to close this pane. ' >&2; read -r _ || :; fi
  exit 1
}
# Atuin's error text is kept in a file to tell the sync refusal apart. A cache folder
# that can't be written must not stop the resume itself.
# The file is removed when the pane closes mid-resume too. mktemp: a name nobody
# could have put a link under beforehand.
errf=
trap '[ -n "$errf" ] && rm -f "$errf"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
for errdir in "${XDG_CACHE_HOME:-$HOME/.cache}/rex-atuin" "${TMPDIR:-/tmp}"; do
  mkdir -p "$errdir" 2>/dev/null
  if errf=$(mktemp "$errdir/resume.XXXXXXXX" 2>/dev/null) && [ -n "$errf" ]; then break; fi
  errf=
done
if [ -z "$errf" ]; then
  out=$("$1" resume --print "$2") || fail "atuin resume failed"
elif out=$("$1" resume --print "$2" 2>"$errf"); then
  rm -f "$errf"
elif grep -qF "messages sync hasn't got" "$errf" 2>/dev/null; then
  rm -f "$errf"
  out=$("$1" resume --print --as-is "$2") || fail "atuin resume --as-is failed"
else
  cat "$errf" >&2 2>/dev/null; rm -f "$errf"
  fail "atuin resume failed"
fi
cmd=$(printf '%s\n' "$out" | tail -n 1)
cmd=${cmd##*' && '}
# Atuin quotes a word that needs it (a session file under a folder with a space) in
# single quotes, a quote inside as '\''. A whole quoted word is safe as it is; what
# is left must be plain. (One pattern for the word, as the shell reads it: taking
# out every '\'' first would hide text the shell runs.)
plain=$(printf '%s\n' "$cmd" | sed -E "s/'([^']|'\\\\'')*'/Q/g")
case "$plain" in
  ''|*[!A-Za-z0-9_./:@%+=,\ -]*) fail "unexpected resume command from atuin: $cmd" ;;
esac
case "${cmd%% *}" in
  claude|codex|grok|opencode|agy|antigravity|pi|copilot|hermes|kiro|kiro-cli|omp|amp|vibe|gemini) ;;
  *) fail "unexpected resume command from atuin: $cmd" ;;
esac
eval "exec $cmd"
]=]

function M.resume_argv(cfg, row)
  return { "/bin/sh", "-c", M.RESUME_SCRIPT, "rex-atuin", cfg.atuin_bin, row.atuin_id or row.session_id }
end

function M.dir_exists(dir)
  if type(dir) ~= "string" or dir == "" then return false end
  if type(rex) == "table" and rex.exec ~= nil then
    local r = rex.exec({ "/bin/test", "-d", dir }, { timeout = 2 })
    return r ~= nil and r.ok == true
  end
  local ok = os.execute("test -d '" .. dir:gsub("'", "'\\''") .. "'")
  return ok == true or ok == 0
end

-- Picker text for a row: the Atuin title, plus the Rex names when they differ.
function M.item(cfg, r)
  local title = trim((r.title and r.title ~= "" and r.title) or r.preview or r.session_id):gsub("%s+", " ")
  title = atuin.clip(title, 80)
  local meta = {}
  if r.match == "guess" then
    meta[#meta + 1] = "guess: same folder as Rex window " .. tostring(r.guess_from or "")
  end
  if r.rex_names and #r.rex_names > 0 then
    meta[#meta + 1] = "Rex: " .. table.concat(r.rex_names, " / ")
  end
  meta[#meta + 1] = r.harness or "?"
  meta[#meta + 1] = M.host_label(cfg, r)
  local home = os.getenv("HOME") or ""
  local dir = (r.link and r.link.start_cwd) or r.cwd
  if dir and dir ~= "" then
    meta[#meta + 1] = (home ~= "" and under(dir, home)) and ("~" .. dir:sub(#home + 1)) or dir
  end
  local age = M.age(r.updated_at)
  if age ~= "" then meta[#meta + 1] = age end
  meta[#meta + 1] = r.open and "open" or "closed"
  meta[#meta + 1] = tostring(r.session_id):sub(1, 8)
  return {
    id = r.session_id,
    title = title,
    subtitle = table.concat(meta, " · "),
    icon = r.open and "bubble.left.and.bubble.right.fill" or "bubble.left.and.bubble.right",
  }
end

return M
