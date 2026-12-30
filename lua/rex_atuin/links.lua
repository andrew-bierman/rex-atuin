-- Durable links between Rex panes (blocks) and agent chats (harness session IDs).
--
-- Rex already knows which chat a pane runs while it runs: agents report a resume
-- record (OSC 7577) and Rex keeps it in com.superlogical.terminal.program_resume_records.
-- The record is gone once the pane closes, so a sweep copies it, with the pane's
-- Rex names, into a JSON Lines file that outlives the pane:
--
--   ${XDG_STATE_HOME:-~/.local/state}/rex-atuin/links.jsonl
--
-- One object per line, newest last:
--   { block_id, rex_session_id, window_id, harness, chat_id, start_cwd,
--     names = { "<session label>", "<window label>", ... }, host,
--     source = "resume_record" | "env:<VAR>", first_seen, last_seen, open, closed_at? }
--
-- Other tools (the dotfiles `chat` helper) read the same file. Names are search
-- text only: the link itself is block_id <-> chat_id.
local M = {}

local TERMINAL = "com.superlogical.terminal"
local MAX_RECORDS = 2000

-- Program (basename of argv[0]) -> Atuin harness name.
M.PROGRAM_HARNESS = {
  claude = "claude-code",
  codex = "codex",
  grok = "grok",
  opencode = "opencode",
  agy = "antigravity",
  antigravity = "antigravity",
  pi = "pi",
}

-- Variables an agent exports to the commands it runs (checked in real sessions:
-- Claude Code sets CLAUDE_CODE_SESSION_ID, Codex CODEX_THREAD_ID in the commands it
-- runs, Grok GROK_SESSION_ID in its child processes; OPENCODE_SESSION_ID is read if present).
-- Ordered: an agent started inside a Claude Code pane inherits the outer
-- CLAUDE_CODE_SESSION_ID, so the inner agent's own variable is checked first.
M.SESSION_ENV = {
  { var = "CODEX_THREAD_ID", harness = "codex" },
  { var = "GROK_SESSION_ID", harness = "grok" },
  { var = "OPENCODE_SESSION_ID", harness = "opencode" },
  { var = "CLAUDE_CODE_SESSION_ID", harness = "claude-code" },
}

local ID_FLAGS = {
  ["--resume"] = true,
  ["-r"] = true,
  ["--session"] = true,
  ["--conversation"] = true,
  ["--thread"] = true,
  ["resume"] = true,
}

local function basename(p)
  return (tostring(p or ""):match("([^/]+)$") or ""):gsub("%.jsonl$", "")
end

function M.path()
  local state = os.getenv("XDG_STATE_HOME")
  if not state or state == "" then
    state = (os.getenv("HOME") or "") .. "/.local/state"
  end
  return state .. "/rex-atuin/links.jsonl"
end

-- harness, chat_id from a resume command such as {"claude","--resume","<id>",...}.
function M.chat_from_command(cmd)
  if type(cmd) ~= "table" or not cmd[1] then return nil, nil end
  local harness = M.PROGRAM_HARNESS[basename(cmd[1])]
  if not harness then return nil, nil end
  for i = 2, #cmd - 1 do
    local flag = cmd[i]
    if ID_FLAGS[flag] then
      local id = cmd[i + 1]
      if type(id) == "string" and id ~= "" and id:sub(1, 1) ~= "-" then
        -- pi can name a session file; its ID is the file name.
        if id:find("/", 1, true) then id = basename(id) end
        return harness, id
      end
    end
  end
  return harness, nil
end

-- A label nobody chose: empty, the default shell label, a program name, or "Window 1a2b3c4d".
function M.generic_label(label)
  if type(label) ~= "string" then return true end
  local l = label:gsub("^%s+", ""):gsub("%s+$", "")
  if l == "" or l:match("^Window %x+$") then return true end
  local lower = l:lower()
  return lower == "shell" or lower == "bash" or lower == "zsh" or lower == "fish" or lower == "sh"
    or M.PROGRAM_HARNESS[lower] ~= nil
end

local function json()
  return type(rex) == "table" and type(rex.json) == "table" and rex.json or nil
end

-- Returns the records. A file that exists but can't be read gives {} plus an error,
-- so a caller never mistakes it for an empty store and saves over it.
function M.load(path)
  local fh, oerr, errno = io.open(path or M.path(), "r")
  if not fh then
    -- Lua says "No such file or directory"; Rex's io says "no such file or directory".
    if errno == 2 or tostring(oerr):lower():find("no such file", 1, true) then return {} end
    return {}, tostring(oerr or "unreadable")
  end
  local raw = fh:read("*a") or ""
  fh:close()
  local j = json()
  local out = {}
  -- Read the whole file: Rex's fh:lines() splits lines longer than 4096 bytes.
  for line in raw:gmatch("[^\n]+") do
    local content = line:gsub("\r$", "")
    if content ~= "" and j then
      local ok, rec = pcall(j.decode, content)
      -- Other tools write this file too: keep only lines of the expected shape and names that are text.
      if ok and type(rec) == "table" and type(rec.block_id) == "string" and type(rec.chat_id) == "string" then
        local names = {}
        for _, n in ipairs(type(rec.names) == "table" and rec.names or {}) do
          if type(n) == "string" then names[#names + 1] = n end
        end
        rec.names = names
        out[#out + 1] = rec
      end
    end
  end
  return out
end

function M.save(records, path)
  local j = json()
  if not j or j.encode == nil then return nil, "rex.json unavailable" end
  path = path or M.path()
  local dir = path:match("^(.*)/[^/]+$")
  if dir and dir ~= "" and type(rex) == "table" and rex.exec ~= nil then
    rex.exec({ "/bin/mkdir", "-p", dir }, { timeout = 5 })
    rex.exec({ "/bin/chmod", "700", dir }, { timeout = 5 })
  end
  -- Over the limit, the oldest closed links go first. A link still open can be the oldest
  -- in the file, and for an idle Codex pane nothing else says which chat it runs.
  local keep, extra = {}, #records - MAX_RECORDS
  for _, rec in ipairs(records) do
    if extra > 0 and not rec.open then extra = extra - 1 else keep[#keep + 1] = rec end
  end
  -- A temp name per writer: the recorder and Atuin: Resume can save at the same time.
  local tmp = string.format("%s.%d.%s.tmp", path, os.time(), (tostring({}):match("0x(%x+)") or tostring(math.random(1, 1e9))))
  local fh, err = io.open(tmp, "w")
  if not fh then return nil, err end
  if type(rex) == "table" and rex.exec ~= nil then
    rex.exec({ "/bin/chmod", "600", tmp }, { timeout = 5 })
  end
  local wok, werr = true, nil
  for i = math.max(1, #keep - MAX_RECORDS + 1), #keep do
    -- An empty Lua table encodes as {}, and readers expect a list of names or none.
    -- Copy instead of changing the caller's record.
    local rec = keep[i]
    local write_rec = rec
    if type(rec.names) == "table" and #rec.names == 0 then
      write_rec = {}
      for k, v in pairs(rec) do write_rec[k] = v end
      write_rec.names = nil
    end
    local eok, encoded = pcall(function() return j.encode(write_rec) end)
    if not eok then
      fh:close()
      os.remove(tmp)
      return nil, tostring(encoded)
    end
    wok, werr = fh:write(encoded, "\n")
    if not wok then break end
  end
  local cok, cerr = fh:close()
  if not wok or not cok then
    os.remove(tmp)
    return nil, werr or cerr or "write failed"
  end
  local ok, rerr = os.rename(tmp, path)
  if not ok then
    os.remove(tmp)
    return nil, rerr
  end
  return true
end

local function now_iso()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function add_name(names, name)
  if type(name) ~= "string" or M.generic_label(name) then return end
  for _, n in ipairs(names) do
    if n == name then return end
  end
  names[#names + 1] = name
end

local function records_for(session_id, block_id)
  local ok, res = pcall(rex.call, TERMINAL .. ".program_resume_records", { session_id = session_id, block_id = block_id })
  if ok and type(res) == "table" and type(res.records) == "table" then return res.records end
  return nil
end

-- The program a Rex process entry runs ("codex", "bash", ...), or nil. Rex says to use
-- the first of script, argv0 and name; an executable's own name can be a version
-- ("antigravity.179.old") or an interpreter ("node"), so prefer whichever names an agent.
function M.program_name(proc)
  if type(proc) ~= "table" then return nil end
  local first
  for _, field in ipairs({ "script", "argv0", "name" }) do
    local v = proc[field]
    local base = type(v) == "string" and v:match("([^/]+)$") or nil
    if base then
      base = base:gsub("^%-", ""):gsub("%.[cm]?js$", "")
      if M.PROGRAM_HARNESS[base] then return base end
      first = first or base
    end
  end
  return first
end

-- A login shell waiting at its prompt: argv0 is "-zsh" and it is the process the
-- terminal started. Anything less certain (sh -c running an agent) is not reported.
local function at_prompt(p)
  local fg, child = p.foreground, p.child
  return type(fg) == "table" and type(child) == "table" and fg.pid ~= nil and fg.pid == child.pid
    and type(fg.argv0) == "string" and fg.argv0:sub(1, 1) == "-" and fg.script == nil
end

-- What runs in a block's foreground: program, folder, and whether it is a shell at its prompt.
local function foreground(session_id, block_id)
  local ok, p = pcall(rex.call, TERMINAL .. ".process", { session_id = session_id, block_id = block_id })
  if not ok or type(p) ~= "table" then return nil, nil, false end
  local fg = type(p.foreground) == "table" and p.foreground or {}
  local cwd = p.cwd or fg.cwd or (type(p.child) == "table" and p.child.cwd) or nil
  return M.program_name(fg), cwd, at_prompt(p)
end

-- Every block Rex shows, with the resume records each one holds:
-- { session_id, session_label, window_id, window_label, block_id, block_label, records, program, cwd, at_prompt }.
-- A plugin action or `rex do` script can only read sessions its connection is
-- attached to, so other sessions are attached for the read and detached after.
-- The second result is false when a session could not be read, so the list is partial.
function M.blocks()
  local out = {}
  if type(rex) ~= "table" or rex.call == nil then return out, false end
  local ok_ls, ls = pcall(rex.call, "session.list", {})
  if not ok_ls or type(ls) ~= "table" then return out, false end
  local complete = true
  for _, s in ipairs(ls.sessions or ls) do
    local sid = s.session_id or s.id
    if sid then
      local attached = false
      local ok_v, view = pcall(rex.call, "session.view", { session_id = sid })
      if not (ok_v and type(view) == "table") then
        local ok_a, a = pcall(rex.call, "session.attach", { session_id = sid })
        if ok_a and type(a) == "table" then
          attached = true
          view = a.view or a
        end
      end
      if type(view) == "table" and type(view.windows) == "table" then
        for _, w in ipairs(view.windows) do
          for _, layer in ipairs(w.layers or {}) do
            for _, b in ipairs(layer.blocks or {}) do
              local program, cwd, prompt = foreground(sid, b.block_id)
              out[#out + 1] = {
                session_id = sid,
                session_label = view.label or s.label,
                window_id = w.window_id or w.id,
                window_label = w.label,
                block_id = b.block_id,
                block_label = b.label,
                records = records_for(sid, b.block_id),
                program = program,
                cwd = cwd,
                at_prompt = prompt,
              }
            end
          end
        end
      else
        complete = false
      end
      if attached then pcall(rex.call, "session.detach", { session_id = sid }) end
    end
  end
  return out, complete
end

-- The chat a block runs, from Rex's resume records: harness, id, start cwd, source.
-- The second result is true when Rex could not be read, which is not "no chat".
function M.chat_in_block(blk)
  local recs = blk.records or records_for(blk.session_id, blk.block_id)
  if type(recs) ~= "table" then return nil, true end
  local best
  for _, rec in ipairs(recs) do
    local harness, id = M.chat_from_command(rec.command)
    if id and (not best or rec.chosen) then
      best = { harness = harness, chat_id = id, start_cwd = rec.cwd, source = "resume_record" }
    end
  end
  return best
end

-- Agents that report no resume record (Codex, Grok, OpenCode today): the session
-- variable an agent passed to its child processes, read with one ps call.
-- Returns block_id -> { harness, chat_id, source }, and false as a second
-- result when ps could not be read.
function M.chats_from_env(blocks)
  local out = {}
  if #blocks == 0 then return out, true end
  if type(rex) ~= "table" or rex.exec == nil then return out, false end
  local want = {}
  for _, b in ipairs(blocks) do want[b.block_id] = true end
  -- BSD-style "e" adds each process's environment after its command (Linux procps and macOS).
  local r = rex.exec({ "/bin/ps", "-A", "-ww", "-o", "pid=,ppid=,args=", "e" }, { timeout = 5 })
  if not r or not r.ok then return out, false end
  local procs, by_pid = {}, {}
  for line in (r.stdout or ""):gmatch("[^\n]+") do
    local pid, ppid, text = line:match("^%s*(%d+)%s+(%d+)%s+(.*)$")
    local p = { pid = pid, ppid = ppid, text = text or line }
    p.block = p.text:match("%f[%w_]REX_BLOCK=(%S+)")
    procs[#procs + 1] = p
    if pid then by_pid[pid] = p end
  end
  -- A Rex server started from inside an agent hands that agent's variable to every
  -- pane; it says nothing about what a pane runs. What the server carries is read
  -- from the process that started a pane's first program. (os.getenv is not enough:
  -- in `rex do file.lua`, as the recorder runs, it is the typing shell's. Typed in an
  -- agent's pane, those variables name that pane's own chat, so they rule out nothing.)
  local in_pane = (os.getenv("REX_BLOCK") or "") ~= ""
  local inherited = {}
  for _, p in ipairs(procs) do
    local parent = p.block and p.ppid and by_pid[p.ppid]
    if parent and parent.block ~= p.block then
      for _, e in ipairs(M.SESSION_ENV) do
        local id = parent.text:match("%f[%w_]" .. e.var .. "=([%w%-_:%.]+)")
        if id then inherited[e.var .. "=" .. id] = true end
      end
    end
  end
  for _, p in ipairs(procs) do
    local blk = p.block
    if blk and want[blk] and not out[blk] then
      for _, e in ipairs(M.SESSION_ENV) do
        local id = p.text:match("%f[%w_]" .. e.var .. "=([%w%-_:%.]+)")
        if id and id ~= "" and (in_pane or id ~= os.getenv(e.var)) and not inherited[e.var .. "=" .. id] then
          out[blk] = { harness = e.harness, chat_id = id, source = "env:" .. e.var }
          break
        end
      end
    end
  end
  return out, true
end

-- This machine's short name. Rex has no io.popen, so ask uname through rex.exec.
local cached_hostname
function M.hostname()
  if cached_hostname then return cached_hostname end
  local h = os.getenv("HOSTNAME")
  if (not h or h == "") and type(rex) == "table" and rex.exec ~= nil then
    local r = rex.exec({ "/usr/bin/uname", "-n" }, { timeout = 2 })
    h = r and r.ok and r.stdout or nil
  end
  h = tostring(h or ""):gsub("%s+$", ""):gsub("%..*$", "")
  cached_hostname = h ~= "" and h or nil
  return cached_hostname
end
local hostname = M.hostname

-- Record what every open pane runs now. Links whose pane is gone, or now runs a
-- different chat, are kept and marked closed. Returns the records, newest last.
function M.sweep(opts)
  opts = opts or {}
  local path = opts.path or M.path()
  local records, load_err = opts.records, nil
  if not records then records, load_err = M.load(path) end
  local blocks, complete = opts.blocks, opts.complete
  if not blocks then blocks, complete = M.blocks() end
  if complete == nil then complete = true end
  local env_chats = opts.env_chats
  local now = opts.now or now_iso()
  local host = opts.host or hostname()

  local open_now = {} -- "block|chat" -> true
  local by_key = {}
  for _, rec in ipairs(records) do
    by_key[rec.block_id .. "|" .. rec.chat_id] = rec
  end

  local missing = {}
  local unread = {} -- block_id -> true: its resume records could not be read
  local found = {}
  for _, blk in ipairs(blocks) do
    local chat, failed = M.chat_in_block(blk)
    if chat then
      found[#found + 1] = { blk = blk, chat = chat }
    else
      missing[#missing + 1] = blk
      if failed then unread[blk.block_id] = true end
    end
  end
  local env_ok = true
  if env_chats == nil then env_chats, env_ok = M.chats_from_env(missing) end
  -- Blocks whose chat could not be checked this round keep their links as they were.
  local unchecked = {}
  if not env_ok then
    for _, blk in ipairs(missing) do unchecked[blk.block_id] = true end
  end
  for _, blk in ipairs(missing) do
    local chat = env_chats[blk.block_id]
    -- A server the agent left running still carries its variable after the agent exits.
    if chat and not blk.at_prompt then found[#found + 1] = { blk = blk, chat = chat } end
  end
  -- Codex, Grok and OpenCode pass their session variable only to the commands they
  -- run, so an idle agent shows none. Keep its link open while the same agent is
  -- still the pane's foreground program.
  local env_found = {}
  for _, f in ipairs(found) do env_found[f.blk.block_id] = true end
  for _, blk in ipairs(missing) do
    if unread[blk.block_id] and not env_found[blk.block_id] and not blk.at_prompt then
      unchecked[blk.block_id] = true
    end
  end
  for _, blk in ipairs(missing) do
    local harness = blk.program and M.PROGRAM_HARNESS[blk.program]
    if not env_found[blk.block_id] and harness then
      for i = #records, 1, -1 do
        local rec = records[i]
        if rec.block_id == blk.block_id and rec.open and rec.harness == harness
          and type(rec.source) == "string" and rec.source:match("^env:") then
          unchecked[blk.block_id] = true
          rec.last_seen = now
          break
        end
      end
    end
  end

  for _, f in ipairs(found) do
    local blk, chat = f.blk, f.chat
    local key = blk.block_id .. "|" .. chat.chat_id
    local rec = by_key[key]
    if not rec then
      rec = {
        block_id = blk.block_id,
        chat_id = chat.chat_id,
        harness = chat.harness,
        first_seen = now,
        names = {},
        host = host,
      }
      records[#records + 1] = rec
      by_key[key] = rec
    end
    rec.rex_session_id = blk.session_id
    rec.window_id = blk.window_id
    rec.harness = rec.harness or chat.harness
    rec.start_cwd = rec.start_cwd or chat.start_cwd
    rec.source = chat.source
    rec.last_seen = now
    rec.open = true
    rec.closed_at = nil
    rec.names = rec.names or {}
    add_name(rec.names, blk.window_label)
    add_name(rec.names, blk.session_label)
    add_name(rec.names, blk.block_label)
    open_now[key] = true
  end

  -- A partial scan (a session or ps that could not be read) is no proof a pane closed.
  if complete then
    for _, rec in ipairs(records) do
      if rec.open and not open_now[rec.block_id .. "|" .. rec.chat_id] and not unchecked[rec.block_id] then
        rec.open = false
        rec.closed_at = now
      end
    end
  end

  if load_err then
    -- Saving what little is known now would replace every link in the unreadable file.
    if type(rex) == "table" and rex.log ~= nil then
      rex.log("rex-atuin: links not saved, could not read " .. tostring(path) .. ": " .. load_err)
    end
  elseif opts.save ~= false then
    -- Another writer (the recorder or a second Resume) may have saved since we loaded:
    -- keep the links it added.
    if not opts.records then
      for _, rec in ipairs(M.load(path)) do
        local key = rec.block_id .. "|" .. rec.chat_id
        local mine = by_key[key]
        if not mine then
          records[#records + 1] = rec
          by_key[key] = rec
        else
          -- A name it recorded for a pane that has since closed can't be read again.
          local have = {}
          mine.names = mine.names or {}
          for _, n in ipairs(mine.names) do have[n] = true end
          for _, n in ipairs(rec.names or {}) do
            if not have[n] then
              have[n] = true
              mine.names[#mine.names + 1] = n
            end
          end
        end
      end
    end
    local ok, err = M.save(records, path)
    if not ok and type(rex) == "table" and rex.log ~= nil then
      rex.log("rex-atuin: could not save links: " .. tostring(err))
    end
  end
  return records
end

-- Lookup helpers ------------------------------------------------------------

-- chat_id -> newest link for that chat (an open one wins).
function M.by_chat(records)
  local out = {}
  for _, rec in ipairs(records) do
    local cur = out[rec.chat_id]
    if not cur or rec.open or not cur.open then
      out[rec.chat_id] = rec
    end
  end
  return out
end

-- Links for a block, newest first (a reused pane has several).
function M.for_block(records, block_id)
  local out = {}
  for i = #records, 1, -1 do
    if records[i].block_id == block_id then out[#out + 1] = records[i] end
  end
  return out
end

-- Links whose Rex names or block ID hold every word (case-insensitive).
function M.match(records, words)
  local out = {}
  if #words == 0 then return out end
  for i = #records, 1, -1 do
    local rec = records[i]
    local hay = (table.concat(rec.names or {}, " ") .. " " .. tostring(rec.block_id)):lower()
    local ok = true
    for _, w in ipairs(words) do
      if not hay:find(w:lower(), 1, true) then
        ok = false
        break
      end
    end
    if ok then out[#out + 1] = rec end
  end
  return out
end

return M
