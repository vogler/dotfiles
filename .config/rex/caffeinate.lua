-- Rex Caffeinate Watcher
-- Keeps macOS awake (`caffeinate -i`) while any Rex terminal block reports
-- active work via OSC 7501 (program_status) or OSC 9;4 (progress_report),
-- with an idle grace period before releasing the sleep assertion.
--
-- Usage:
--   rex do --autostart=false --all ~/.config/rex/caffeinate.lua
-- Optional args (KEY=VALUE):
--   idle_grace=30      Seconds to hold caffeinate after all work stops
--   reconcile=30       Seconds between periodic fail-safe reconciliations
--   status_file=PATH   Path to atomic JSON status file
--   verbose=false      Enable verbose logging

local HOME = os.getenv("HOME") or ""
local DEFAULT_STATUS_FILE = HOME .. "/Library/Caches/rex-caffeinate/status.json"

local IDLE_GRACE_SECONDS = tonumber(rex.args.idle_grace) or 30
local RECONCILE_SECONDS = tonumber(rex.args.reconcile) or 30
local STATUS_FILE = rex.args.status_file or DEFAULT_STATUS_FILE
local SESSION_FILTER = rex.args.session
local VERBOSE = rex.args.verbose == true or rex.args.verbose == "true"

-- Runtime state
local session_labels = {}   -- session_id -> label
local working_blocks = {}   -- block_id -> { session_id, app, reason, since }
local progress_blocks = {}  -- block_id -> true (OSC 9;4 busy fallback)
local caffeinate_handle = nil
local grace_timer = nil
local grace_until = nil
local last_status_json = nil

-- Forward declarations
local reconcile_all
local sync_assertion
local write_status

-- Logging helpers

local function log(level, msg)
  rex.log(level, os.date("%Y-%m-%d %H:%M:%S") .. " " .. msg)
end

local function log_info(msg) log("info", msg) end
local function log_warn(msg) log("warn", msg) end
local function log_debug(msg) if VERBOSE then log("info", msg) end end

-- Pure helpers

local function iso_now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function dirname(path)
  return path:match("^(.*)/[^/]+$")
end

local function count_keys(tbl)
  local n = 0
  for _ in pairs(tbl) do
    n = n + 1
  end
  return n
end

local function find_working_record(records)
  if type(records) ~= "table" then
    return nil
  end
  for _, rec in ipairs(records) do
    if type(rec) == "table" and rec.state == "working" then
      return rec
    end
  end
  return nil
end

local function is_progress_working(state)
  -- OSC 9;4: 1 = normal progress, 3 = indeterminate/busy
  return state == 1 or state == 3 or state == "normal" or state == "indeterminate" or state == "working"
end

local function is_progress_cleared(state)
  -- OSC 9;4: 0 = remove, 2 = error, 4 = paused
  return state == 0 or state == 2 or state == 4 or state == "remove" or state == "none" or state == "error" or state == "paused"
end

local function matches_session(session_id, label)
  if not SESSION_FILTER or SESSION_FILTER == "" then
    return true
  end
  return session_id == SESSION_FILTER or label == SESSION_FILTER or session_labels[session_id] == SESSION_FILTER
end

local function ensure_parent_dir(path)
  local dir = dirname(path)
  if dir and dir ~= "" then
    rex.exec({ "/bin/mkdir", "-p", dir }, { stdout = false, stderr = false })
  end
end

-- Caffeinate process management

local function caffeinate_is_running()
  if not caffeinate_handle then
    return false
  end
  local ok, running = pcall(function()
    return caffeinate_handle:running()
  end)
  if ok and running then
    return true
  end
  caffeinate_handle = nil
  return false
end

local function format_working_summary()
  local parts = {}
  for _, info in pairs(working_blocks) do
    local sess = session_labels[info.session_id] or info.session_id
    table.insert(parts, tostring(sess) .. "/" .. tostring(info.app or "unknown"))
  end
  table.sort(parts)
  return table.concat(parts, ", ")
end

local function start_caffeinate()
  if caffeinate_is_running() then
    return true
  end

  -- `detach = true` keeps caffeinate alive after the event handler returns.
  -- `exec ... -w "$PPID"` replaces /bin/sh directly with caffeinate (so handle.pid
  -- is caffeinate's PID) AND binds the assertion lifetime to this `rex do` process
  -- so crashes, SIGKILL, or server disconnects can never leak a power assertion.
  -- Note: /usr/bin/caffeinate hardcodes the pmset assertion name "caffeinate
  -- command-line tool" (and Activity Monitor name "caffeinate"). If a custom
  -- name is ever wanted, replace this command with a small IOKit helper calling
  -- IOPMAssertionCreateWithName("PreventUserIdleSystemSleep", ...) + kqueue on PPID.
  local handle, err = rex.exec.start(
    { "/bin/sh", "-c", 'exec /usr/bin/caffeinate -i -w "$PPID"' },
    { detach = true, stdout = false, stderr = false }
  )
  if not handle then
    log_warn("failed to start caffeinate: " .. tostring(err))
    return false
  end

  caffeinate_handle = handle
  local summary = format_working_summary()
  local detail = summary ~= "" and (", " .. summary) or ""
  log_info("started caffeinate -i (pid=" .. tostring(handle.pid) .. detail .. ")")
  return true
end

local function stop_caffeinate()
  if not caffeinate_handle then
    return
  end
  local pid = caffeinate_handle.pid
  pcall(function()
    caffeinate_handle:kill("TERM")
  end)
  pcall(function()
    caffeinate_handle:wait(2)
  end)
  caffeinate_handle = nil
  log_info("stopped caffeinate (pid=" .. tostring(pid) .. ")")
end

local function cancel_grace_timer()
  if grace_timer then
    pcall(function()
      grace_timer:cancel()
    end)
    grace_timer = nil
  end
  grace_until = nil
end

-- Status file persistence

local function build_working_list()
  local list = {}
  for block_id, info in pairs(working_blocks) do
    table.insert(list, {
      session_id = info.session_id,
      session = session_labels[info.session_id] or info.session_id,
      block_id = block_id,
      app = info.app or "unknown",
      reason = info.reason or "program_status",
      since = info.since,
    })
  end
  table.sort(list, function(a, b)
    if a.session ~= b.session then
      return a.session < b.session
    end
    return a.block_id < b.block_id
  end)
  return list
end

write_status = function(force)
  if not STATUS_FILE or STATUS_FILE == "" then
    return
  end

  local active = caffeinate_is_running()
  local working_list = build_working_list()
  local state = "idle"
  if #working_list > 0 then
    state = "working"
  elseif grace_timer ~= nil then
    state = "grace"
  elseif active then
    state = "working"
  end

  local payload = {
    state = state,
    caffeinate_active = active,
    caffeinate_pid = active and caffeinate_handle.pid or nil,
    idle_grace_seconds = IDLE_GRACE_SECONDS,
    grace_until = grace_until,
    working_count = #working_list,
    working_blocks = working_list,
  }

  -- Compare without updated_at so idle reconciles don't rewrite disk needlessly
  local fingerprint = rex.json.encode(payload)
  if not force and fingerprint == last_status_json then
    return
  end
  last_status_json = fingerprint

  payload.updated_at = iso_now()
  local encoded, err = rex.json.encode(payload, { indent = true })
  if not encoded then
    log_warn("failed to encode status JSON: " .. tostring(err))
    return
  end

  local tmp_path = STATUS_FILE .. ".tmp"
  local f, ferr = io.open(tmp_path, "w")
  if not f then
    log_warn("failed to open status temp file: " .. tostring(ferr))
    return
  end
  f:write(encoded .. "\n")
  f:close()
  os.rename(tmp_path, STATUS_FILE)
end

-- State transitions

local function set_block_working(session_id, block_id, app, reason)
  local existing = working_blocks[block_id]
  working_blocks[block_id] = {
    session_id = session_id,
    app = app or (existing and existing.app) or "unknown",
    reason = reason or "program_status",
    since = (existing and existing.since) or iso_now(),
  }
end

local function clear_block(block_id)
  working_blocks[block_id] = nil
  progress_blocks[block_id] = nil
end

sync_assertion = function()
  local n = count_keys(working_blocks)
  if n > 0 then
    cancel_grace_timer()
    start_caffeinate()
    write_status(false)
    return
  end

  if not caffeinate_is_running() then
    cancel_grace_timer()
    write_status(false)
    return
  end

  -- No working blocks remain, but caffeinate is running: honor idle grace period
  if IDLE_GRACE_SECONDS <= 0 then
    cancel_grace_timer()
    stop_caffeinate()
    write_status(false)
    return
  end

  if not grace_timer then
    grace_until = os.time() + IDLE_GRACE_SECONDS
    log_debug("all blocks idle; releasing caffeinate in " .. tostring(IDLE_GRACE_SECONDS) .. "s")
    grace_timer = rex.after(IDLE_GRACE_SECONDS, function()
      grace_timer = nil
      grace_until = nil
      -- Final authoritative scan before releasing the assertion
      reconcile_all(true)
    end)
    write_status(false)
  end
end

-- Rex API inspection

local function refresh_block_status(session_id, block_id)
  local ps, err = rex.call("com.superlogical.terminal.program_status", {
    session_id = session_id,
    block_id = block_id,
    args = {},
  })
  if err then
    log_debug("program_status query failed for " .. tostring(block_id) .. ": " .. tostring(err))
    clear_block(block_id)
    return
  end

  local rec = find_working_record(ps and ps.records)
  if rec then
    set_block_working(session_id, block_id, rec.effective_app or rec.app, "program_status")
  elseif progress_blocks[block_id] then
    set_block_working(session_id, block_id, "progress", "progress_report")
  else
    working_blocks[block_id] = nil
  end
end

reconcile_all = function(release_if_idle)
  local list_res, list_err = rex.call("session.list")
  if list_err or not list_res then
    log_warn("session.list failed: " .. tostring(list_err))
    return
  end

  local fresh_labels = {}
  local fresh_working = {}
  local live_blocks = {}

  for _, s in ipairs(list_res.sessions or {}) do
    fresh_labels[s.session_id] = s.label or s.session_id
    if matches_session(s.session_id, s.label) then
      local blocks_res, blocks_err = rex.call("session.list_blocks", { session_id = s.session_id })
      if not blocks_err and blocks_res then
        for _, b in ipairs(blocks_res.blocks or {}) do
          if b.creator_name == "com.superlogical.terminal" then
            live_blocks[b.block_id] = true
            local ps, ps_err = rex.call("com.superlogical.terminal.program_status", {
              session_id = s.session_id,
              block_id = b.block_id,
              args = {},
            })
            local rec = (not ps_err) and find_working_record(ps and ps.records) or nil
            if rec then
              local prev = working_blocks[b.block_id]
              fresh_working[b.block_id] = {
                session_id = s.session_id,
                app = rec.effective_app or rec.app or "unknown",
                reason = "program_status",
                since = (prev and prev.since) or iso_now(),
              }
            elseif progress_blocks[b.block_id] then
              local prev = working_blocks[b.block_id]
              fresh_working[b.block_id] = {
                session_id = s.session_id,
                app = (prev and prev.app) or "progress",
                reason = "progress_report",
                since = (prev and prev.since) or iso_now(),
              }
            end
          end
        end
      end
    end
  end

  -- Drop progress flags for blocks that no longer exist
  for block_id in pairs(progress_blocks) do
    if not live_blocks[block_id] then
      progress_blocks[block_id] = nil
    end
  end

  session_labels = fresh_labels
  working_blocks = fresh_working

  local n = count_keys(working_blocks)
  log_debug("reconcile complete: working_blocks=" .. tostring(n))

  if n > 0 then
    cancel_grace_timer()
    start_caffeinate()
    write_status(false)
  elseif release_if_idle then
    cancel_grace_timer()
    stop_caffeinate()
    write_status(false)
  else
    sync_assertion()
  end
end

-- Event registrations

rex.on("terminal.program_status_changed", function(ctx, ev)
  if not matches_session(ctx.session_id) then return end
  local rec = ev.record
  if type(rec) == "table" and rec.state == "working" then
    log_debug("program_status working in " .. tostring(ctx.block_id) .. " app=" .. tostring(rec.effective_app or rec.app))
    set_block_working(ctx.session_id, ctx.block_id, rec.effective_app or rec.app, "program_status")
    sync_assertion()
    return
  end

  -- Explicit non-working program_status supersedes any OSC 9;4 progress fallback
  progress_blocks[ctx.block_id] = nil
  refresh_block_status(ctx.session_id, ctx.block_id)
  sync_assertion()
end)

rex.on("terminal.program_status_removed", function(ctx, ev)
  if not matches_session(ctx.session_id) then return end
  log_debug("program_status removed in " .. tostring(ctx.block_id))
  refresh_block_status(ctx.session_id, ctx.block_id)
  sync_assertion()
end)

rex.on("terminal.progress_report", function(ctx, ev)
  if not matches_session(ctx.session_id) then return end
  if is_progress_working(ev.state) then
    log_debug("progress_report busy in " .. tostring(ctx.block_id) .. " state=" .. tostring(ev.state))
    progress_blocks[ctx.block_id] = true
    if not working_blocks[ctx.block_id] then
      set_block_working(ctx.session_id, ctx.block_id, "progress", "progress_report")
    end
    sync_assertion()
  elseif is_progress_cleared(ev.state) then
    progress_blocks[ctx.block_id] = nil
    refresh_block_status(ctx.session_id, ctx.block_id)
    sync_assertion()
  end
end)

rex.on("terminal.child_exited", function(ctx, ev)
  log_debug("child_exited in " .. tostring(ctx.block_id))
  clear_block(ctx.block_id)
  sync_assertion()
end)

rex.on("block_closed", function(ctx, ev)
  local block_id = ev.block_id or ctx.block_id
  if block_id then
    log_debug("block_closed " .. tostring(block_id))
    clear_block(block_id)
    sync_assertion()
  end
end)

rex.on("session_created", function(ctx, ev)
  if type(ev.session) == "table" and ev.session.session_id then
    session_labels[ev.session.session_id] = ev.session.label or ev.session.session_id
  end
end)

rex.on("session_label_changed", function(ctx, ev)
  if ctx.session_id and ev.label then
    session_labels[ctx.session_id] = ev.label
    if count_keys(working_blocks) > 0 then
      write_status(false)
    end
  end
end)

rex.on("session_destroyed", function(ctx, ev)
  local sid = ev.session_id or ctx.session_id
  if sid then
    log_debug("session_destroyed " .. tostring(sid))
    session_labels[sid] = nil
    for block_id, info in pairs(working_blocks) do
      if info.session_id == sid then
        working_blocks[block_id] = nil
        progress_blocks[block_id] = nil
      end
    end
    sync_assertion()
  end
end)

-- Startup

ensure_parent_dir(STATUS_FILE)
write_status(true)

-- Initial full scan runs once `rex do --all` finishes attaching to every session
rex.after(0, function()
  log_info("attached to Rex server (idle_grace=" .. tostring(IDLE_GRACE_SECONDS) .. "s, reconcile=" .. tostring(RECONCILE_SECONDS) .. "s)")
  reconcile_all(false)
end)

if RECONCILE_SECONDS > 0 then
  rex.every(RECONCILE_SECONDS, function()
    reconcile_all(false)
  end)
end
