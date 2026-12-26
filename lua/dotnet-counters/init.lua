local capture = require("dotnet-counters.capture")
local collector = require("dotnet-counters.collector")
local metrics = require("dotnet-counters.metrics")
local panel = require("dotnet-counters.panel")
local render = require("dotnet-counters.render")

local M = {}

---@class DotnetCountersConfig
M.default_config = {
  -- dotnet-counters executable; nil looks in PATH and then ~/.dotnet/tools
  cmd = nil,
  -- Providers passed to `dotnet-counters collect --counters`
  counters = "System.Runtime,Microsoft.AspNetCore.Hosting",
  -- Seconds between samples
  refresh_interval = 1,
  -- Restart the collector when its output file grows past this many bytes
  max_file_size = 32 * 1024 * 1024,
  -- Samples kept for the graphs
  history = 200,
  -- Counters of providers other than System.Runtime and Microsoft.AspNetCore.Hosting (your own
  -- meters, added to `counters`) go to the Custom section, one line per tag set with a sparkline
  custom = {
    -- Tag sets shown per instrument, the first ones seen; the others are counted in a
    -- "+N more" line
    max_tag_sets = 5,
    -- Instruments that get a full graph instead of a line, e.g. { "orders.processed" }
    graphs = {},
  },
  -- Files captured from the process shown: GC dumps with `D` in the panel or :DotnetCounters
  -- gcdump, traces with `T` or :DotnetCounters trace
  capture = {
    -- Where they go, created if missing; nil is the working directory at that moment
    output_dir = nil,
    gcdump = {
      -- dotnet-gcdump executable; nil looks in PATH and then ~/.dotnet/tools
      cmd = nil,
      -- Seconds before giving up; a large heap can need more
      timeout = 30,
    },
    trace = {
      -- dotnet-trace executable; nil looks in PATH and then ~/.dotnet/tools
      cmd = nil,
      -- Seconds it lasts, unless :DotnetCounters trace is given others
      duration = 30,
      -- "NetTrace", or "Speedscope" to also convert it for https://www.speedscope.app
      format = "NetTrace",
    },
  },
  dap = {
    -- Attach and open the panel when a debug session of one of these adapters starts a process
    enabled = true,
    adapters = { "coreclr", "netcoredbg" },
    -- When a debug session ends, take its process off the panel, and close the panel once none
    -- is still collected (those stopped go too); false keeps it there, stopped, with its last data
    close_on_exit = true,
    -- Show the process that stops at a breakpoint, with several debugged at once
    follow = true,
  },
  window = {
    position = "right",
    width = 46,
    graph_height = 2,
  },
  -- Graph colours: {warn, critical} in each metric's unit. Below warn is green, then yellow, then
  -- red. Graph heights stay relative to the visible maximum; only the colour uses these.
  thresholds = {
    cpu = { 25, 60 }, -- % of the whole machine
    memory = { 0.10, 0.25 }, -- fraction of the machine's RAM (working set and GC heap)
    alloc_rate = { 256 * 1024 * 1024, 1024 * 1024 * 1024 }, -- bytes/s
    gc_time = { 5, 10 }, -- % of time paused by the GC
    http_active = nil, -- requests in flight: no threshold, always green
    http_p95 = { 0.2, 1 }, -- seconds
  },
}

---@type DotnetCountersConfig
M.config = vim.deepcopy(M.default_config)

local function new_state()
  return metrics.new(M.config.history, { max_tag_sets = M.config.custom.max_tag_sets })
end

---@class DotnetCountersProcess
---@field pid integer
---@field name string?
---@field state DotnetCountersState
---@field view DotnetCountersView
---@field collector DotnetCountersCollector? nil once collection stopped
---@field owner integer? the nvim-dap session debugging it
---@field by_hand boolean? attached by hand before a session debugged it: kept when that ends
---@field ended boolean? its collector ended because the process did: one with this pid now is another
---@field last_event integer uv.now() of the last event, or since when the next one is waited for
---@field longest_wait integer the longest time between two events so far, in ms

-- Every process collected, or stopped but still on screen, in the order they were attached.
-- One `dotnet-counters collect` runs for each, as it takes a single process. The panel shows one of them, `shown`.
---@type DotnetCountersProcess[]
local processes = {}
---@type DotnetCountersProcess?
local shown
---@type uv.uv_timer_t?
local idle_timer

local uv = vim.uv or vim.loop

-- A collector left running keeps the process's EventPipe session, and the next attach to it
-- fails with "concurrent sessions". Registered here, not in setup(): the command works without it
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = vim.api.nvim_create_augroup("dotnet-counters", { clear = true }),
  callback = function()
    for _, p in ipairs(processes) do
      if p.collector then
        p.collector:stop()
        p.collector = nil
      end
    end
    -- Also those stopped just before: nvim-dap ends its sessions first when Neovim exits
    collector.leave()
    capture.leave()
  end,
})

---@param pid integer
---@return DotnetCountersProcess?, integer?
local function find(pid)
  for i, p in ipairs(processes) do
    if p.pid == pid then
      return p, i
    end
  end
end

local function redraw()
  local state, view
  if shown then
    state = shown.state
    -- The others, listed under the header
    local others = {}
    for _, p in ipairs(processes) do
      if p ~= shown then
        table.insert(others, { pid = p.pid, name = p.name, status = p.view.status })
      end
    end
    view = vim.tbl_extend("force", shown.view, { others = others, index = nil, count = #processes })
    local c = capture.last(shown.pid)
    view.capture = c
      and {
        label = c.label,
        status = c.status,
        elapsed = capture.elapsed(c),
        total = c.total,
        incomplete = c.incomplete,
        file = c.file,
        size = c.size,
        message = c.message,
      }
    for i, p in ipairs(processes) do
      if p == shown then
        view.index = i
      end
    end
  else
    state, view = new_state(), { status = "stopped" }
  end
  panel.draw(state, view, {
    graph_height = M.config.window.graph_height,
    thresholds = M.config.thresholds,
    custom_graphs = M.config.custom.graphs,
  })
end

---@param p DotnetCountersProcess
local function redraw_if_shown(p)
  if p == shown then
    redraw()
  end
end

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "dotnet-counters" })
end

local function reset()
  if shown then
    shown.state:reset()
  end
  redraw()
end

local function open_panel()
  panel.open(M.config.window, reset, M.next, M.gcdump, M.trace)
end

---@return string?
local function find_cmd()
  local cmd = collector.find_cmd(M.config.cmd)
  if not cmd then
    vim.notify(
      "dotnet-counters not found. Install it with `dotnet tool install -g dotnet-counters`.",
      vim.log.levels.ERROR,
      { title = "dotnet-counters" }
    )
  end
  return cmd
end

local function stop_idle_timer()
  if idle_timer then
    idle_timer:stop()
    idle_timer:close()
    idle_timer = nil
  end
end

-- Refresh intervals without any data after which the panel says so
local QUIET_INTERVALS = 10

--- Say, once, that a process sends nothing: none yet, or no more, as after a restart of
--- `dotnet-counters` that did not work or when its file is gone. Not a failure by itself: it writes
--- in blocks, and with few counters filling one takes longer.
---@param p DotnetCountersProcess
local function check_waiting(p)
  -- A process the debugger has paused sends nothing
  if p.view.waiting or p.view.status == "paused" then
    return
  end
  local limit = M.config.refresh_interval * QUIET_INTERVALS
  if p.view.received then
    -- Its blocks may always take that long
    limit = math.max(limit, math.ceil(2 * p.longest_wait / 1000))
  end
  if uv.now() - p.last_event < limit * 1000 then
    return
  end
  p.view.waiting = limit
  local msg = p.view.received and "no new data for %g s, still waiting."
    or "no data after %g s, still waiting. With few counters the first data can take longer."
  notify(("%s (pid %d): " .. msg):format(p.name or "process", p.pid, limit), vim.log.levels.WARN)
  redraw_if_shown(p)
end

--- The debugger lets a process run again.
---@param p DotnetCountersProcess
local function resumed(p)
  p.view.status = "running"
  p.last_event = uv.now()
end

-- A tick is only committed when the next one starts. When a process is paused the next one
-- never comes, so commit after a quiet period to show the last sample anyway.
local function start_idle_timer()
  if idle_timer then
    return
  end
  idle_timer = uv.new_timer()
  idle_timer:start(
    500,
    500,
    vim.schedule_wrap(function()
      local collecting = false
      for _, p in ipairs(processes) do
        if p.collector then
          collecting = true
          if uv.now() - p.last_event > (M.config.refresh_interval * 1000 * 1.5) then
            p.state:commit()
            redraw_if_shown(p)
          end
          check_waiting(p)
        end
      end
      if not collecting then
        stop_idle_timer()
      end
    end)
  )
end

--- Stop collecting from one process; it stays listed with its last data.
---@param p DotnetCountersProcess
local function stop(p)
  if p.collector then
    p.collector:stop()
    p.collector = nil
  end
  p.view.waiting = nil
  if p.view.status ~= "error" then
    p.view.status = "stopped"
  end
end

--- Take a process off the list, showing another one if it was shown: the first one still
--- collecting, else the last one attached.
---@param p DotnetCountersProcess
local function remove(p)
  stop(p)
  local _, i = find(p.pid)
  if i then
    table.remove(processes, i)
  end
  if shown == p then
    shown = nil
    for _, other in ipairs(processes) do
      if other.collector then
        shown = other
        break
      end
    end
    shown = shown or processes[#processes]
  end
end

---@return boolean
local function any_collecting()
  for _, p in ipairs(processes) do
    if p.collector then
      return true
    end
  end
  return false
end

--- Stop collecting from the process shown. The panel stays open with its last data unless
--- `close` is true.
---@param close boolean?
function M.detach(close)
  if not (shown and shown.collector) then
    notify(any_collecting() and "The process shown is not collected" or "No .NET process is collected")
  else
    stop(shown)
  end
  if close then
    panel.close()
  else
    redraw()
  end
end

--- Stop collecting from every process.
---@param close boolean?
function M.detach_all(close)
  for _, p in ipairs(processes) do
    stop(p)
  end
  stop_idle_timer()
  if close then
    panel.close()
  else
    redraw()
  end
end

--- Show the next (or, with a negative step, the previous) process in the panel.
---@param step integer?
function M.next(step)
  local _, i = find(shown and shown.pid or -1)
  if not i or #processes < 2 then
    notify(#processes == 0 and "No .NET process is collected" or "Only one .NET process is collected")
    return
  end
  shown = processes[((i - 1 + (step or 1)) % #processes) + 1]
  redraw()
end

--- Show the process `pid` in the panel, if it is listed.
---@param pid integer
---@return boolean shown false when `pid` is not listed
function M.show(pid)
  local p = find(pid)
  if not p then
    notify(("pid %d is not collected"):format(pid), vim.log.levels.WARN)
    return false
  end
  shown = p
  redraw()
  return true
end

--- The processes listed, in the order they were attached.
---@return {pid: integer, name: string?, status: string, shown: boolean}[]
function M.processes()
  return vim.tbl_map(function(p)
    return { pid = p.pid, name = p.name, status = p.view.status, shown = p == shown }
  end, processes)
end

---@param p DotnetCountersProcess
---@param err string
local function failed(p, err)
  p.view.status = "error"
  p.view.message = err
  notify(("%s (pid %d): %s"):format(p.name or "process", p.pid, err), vim.log.levels.WARN)
end

---@param pid integer
---@param name string?
---@param owner integer? the nvim-dap session debugging it
---@return DotnetCountersProcess?
local function attach(pid, name, owner)
  local existing = find(pid)
  if existing and existing.collector then
    if owner then
      existing.by_hand = existing.by_hand or existing.owner == nil
      existing.owner = owner
    end
    shown = existing
    open_panel()
    redraw()
    return existing
  end
  local cmd = find_cmd()
  if not cmd then
    return
  end
  name = name or (existing and existing.name)
  if not existing or existing.ended then
    -- An ended capture was of an earlier process with this pid
    capture.forget(pid)
  end
  ---@type DotnetCountersProcess
  local p = {
    pid = pid,
    name = name,
    state = new_state(),
    view = { status = "starting", pid = pid, name = name },
    -- Collected again after a detach: still the same session's process
    owner = owner or (existing and existing.owner),
    by_hand = existing and existing.by_hand,
    last_event = uv.now(),
    longest_wait = 0,
  }

  local this
  local ok, started = pcall(collector.start, {
    cmd = cmd,
    pid = pid,
    counters = M.config.counters,
    refresh_interval = M.config.refresh_interval,
    max_file_size = M.config.max_file_size,
    on_events = function(events, final)
      if p.collector ~= this then
        -- Stopped: its last samples still complete the graphs, unless it left the list
        if final and find(pid) == p then
          p.state:add(events)
          p.state:commit()
          redraw_if_shown(p)
        end
        return
      end
      -- A pause is not a wait
      if p.view.status ~= "paused" then
        p.longest_wait = math.max(p.longest_wait, uv.now() - p.last_event)
      end
      p.last_event = uv.now()
      -- The panel says so, whatever the status
      local was_waiting = not p.view.received or p.view.waiting ~= nil
      p.view.received = true
      p.view.waiting = nil
      -- The last samples of a collector being replaced were taken before a pause: still paused
      local changed = not final and (p.view.status == "starting" or p.view.status == "paused")
      if changed then
        p.view.status = "running"
      end
      -- Samples redraw only the process shown; a new status also shows in the others' header
      local committed = p.state:add(events)
      if changed or (p == shown and (committed or was_waiting)) then
        redraw()
      end
    end,
    on_exit = function(err)
      if p.collector ~= this then
        return
      end
      p.collector = nil
      p.view.waiting = nil
      p.state:commit()
      if err then
        failed(p, err)
      else
        p.view.status = "stopped"
        p.ended = true
      end
      redraw()
    end,
  })

  -- Those that stopped leave the list, once this one has started (and its own old entry anyway)
  for i = #processes, 1, -1 do
    if processes[i] == existing or (ok and not processes[i].collector) then
      table.remove(processes, i)
    end
  end
  table.insert(processes, p)
  shown = p
  if ok then
    this = started
    p.collector = this
    start_idle_timer()
  else
    failed(p, tostring(started))
  end
  open_panel()
  redraw()
  return p
end

--- Start collecting from a process, next to those already collected, and show it. A process
--- already collected is just shown; once it starts, processes that stopped leave the list.
---@param pid integer
---@param name string?
---@return DotnetCountersProcess?
function M.attach(pid, name)
  return attach(pid, name)
end

function M.open()
  open_panel()
  redraw()
end

function M.close()
  panel.close()
end

function M.toggle()
  if panel.is_open() then
    M.close()
  else
    M.open()
  end
end

function M.reset()
  reset()
end

-- How long `dotnet-counters ps` has to answer, in ms
M.ps_timeout = 15000

--- Pick a running .NET process (from `dotnet-counters ps`) and attach to it.
function M.pick()
  local cmd = find_cmd()
  if not cmd then
    return
  end
  local function fail(reason)
    notify("Could not list the .NET processes: " .. reason, vim.log.levels.ERROR)
  end
  local done = false
  local ok, proc = pcall(vim.system, { cmd, "ps" }, { text = true }, function(result)
    vim.schedule(function()
      if done then
        return
      end
      done = true
      local output = (result.stdout or "") .. "\n" .. (result.stderr or "")
      local err = collector.failure(result.code, result.signal or 0, output)
      if err then
        fail(err)
        return
      end
      local items = {}
      for line in (result.stdout or ""):gmatch("[^\n]+") do
        local pid, pname, path = line:match("^%s*(%d+)%s+(%S+)%s*(.*)$")
        if pid then
          table.insert(items, { pid = tonumber(pid), name = pname, path = vim.trim(path) })
        end
      end
      if #items == 0 then
        notify("No .NET processes found")
        return
      end
      vim.ui.select(items, {
        prompt = "Attach .NET counters to",
        format_item = function(item)
          local collected = find(item.pid)
          local mark = collected and collected.collector and "  (collected)" or ""
          return ("%d  %s  %s%s"):format(item.pid, item.name, item.path, mark)
        end,
      }, function(item)
        if item then
          M.attach(item.pid, item.name)
        end
      end)
    end)
  end)
  if not ok then
    fail(tostring(proc))
    return
  end
  vim.defer_fn(function()
    if done then
      return
    end
    done = true
    proc:kill("sigkill")
    fail(("`dotnet-counters ps` did not answer in %g s"):format(M.ps_timeout / 1000))
  end, M.ps_timeout)
end

--- Whether the debugger has the process paused. nvim-dap knows best: the status also misses a
--- process no longer collected, and stays "paused" after continuing until the next sample.
---@param p DotnetCountersProcess
---@return boolean
local function paused(p)
  local dap = package.loaded["dap"]
  local session = p.owner and dap and dap.sessions and dap.sessions()[p.owner]
  if session then
    return session.stopped_thread_id ~= nil
  end
  return p.view.status == "paused"
end

-- A day: the tools take more, but nobody wants to wait for the file
local MAX_SECONDS = 24 * 60 * 60
local SECONDS = ("a whole number of seconds from 1 to %d"):format(MAX_SECONDS)

---@param seconds any
---@return boolean
local function valid_seconds(seconds)
  return type(seconds) == "number" and seconds >= 1 and seconds <= MAX_SECONDS and seconds % 1 == 0
end

---@param c DotnetCountersCapture
local function captured(c)
  local result, level = c.message or c.status, vim.log.levels.INFO
  if c.status == "done" then
    result = ("%s (%s)%s"):format(c.file, render.bytes(c.size), c.message and ", " .. c.message or "")
    level = c.incomplete and vim.log.levels.WARN or level
  elseif c.status == "failed" then
    level = vim.log.levels.ERROR
  elseif c.message then
    result, level = "cancelled: " .. c.message, vim.log.levels.WARN
  end
  notify(("%s of %s (pid %d): %s"):format(c.label, c.name or "process", c.pid, result), level)
end

--- Capture the process shown, collected or not. It goes on if the process is detached or leaves
--- the list, and ends with a notification.
---@param kind "gcdump"|"trace"
---@param seconds integer
---@param format string?
local function take(kind, seconds, format)
  local tool, opts = capture.tools[kind], M.config.capture[kind]
  local p = shown
  if not p then
    notify("No .NET process is shown: attach to one first", vim.log.levels.WARN)
    return
  end
  local who = ("%s (pid %d)"):format(p.name or "process", p.pid)
  if paused(p) then
    notify(("%s is paused in the debugger: continue it, then take the %s"):format(who, tool.noun), vim.log.levels.WARN)
    return
  end
  local cmd = collector.find_cmd(opts.cmd, tool.cmd)
  if not cmd then
    notify(
      opts.cmd and ("capture.%s.cmd is not an executable: %s"):format(kind, opts.cmd)
        or ("%s not found. Install it with `dotnet tool install -g %s`."):format(tool.cmd, tool.cmd),
      vim.log.levels.ERROR
    )
    return
  end
  local c, err = capture.start(tool, {
    cmd = cmd,
    pid = p.pid,
    name = p.name,
    -- Absolute, with ~ expanded
    dir = vim.fn.fnamemodify(M.config.capture.output_dir or vim.fn.getcwd(), ":p"),
    timeout = seconds,
    format = format,
    on_change = function(c)
      if shown and shown.pid == c.pid then
        redraw()
      end
    end,
    on_exit = captured,
  })
  if not c then
    notify(("%s of %s: %s"):format(tool.label, who, err), vim.log.levels.ERROR)
  end
  redraw()
end

--- Take a GC dump of the process shown.
function M.gcdump()
  take("gcdump", M.config.capture.gcdump.timeout)
end

--- Trace the process shown.
---@param seconds integer? `capture.trace.duration` by default
function M.trace(seconds)
  local opts = M.config.capture.trace
  if seconds ~= nil and not valid_seconds(seconds) then
    notify(("The duration of a trace is %s, not %s"):format(SECONDS, vim.inspect(seconds)), vim.log.levels.ERROR)
    return
  end
  take("trace", seconds or opts.duration, opts.format)
end

---@param pid integer
---@return boolean cancelled false when there is no capture of it
local function cancel(pid)
  local cancelled, warning = capture.cancel(pid)
  if warning then
    local c = capture.last(pid)
    notify(("%s of %s (pid %d): %s"):format(c.label, c.name or "process", pid, warning))
  end
  return cancelled
end

--- Stop the capture of the process shown or, if it has none, those of processes that have left the
--- list, which can no longer be shown. A GC dump is cancelled; a trace keeps what it has so far,
--- unless a second call forces it.
function M.cancel()
  if shown and cancel(shown.pid) then
    return
  end
  local cancelled = false
  for _, pid in ipairs(capture.pids()) do
    if not find(pid) then
      cancelled = cancel(pid) or cancelled
    end
  end
  if not cancelled then
    notify("The process shown is not being captured")
  end
end

local dap_hooked = false
local dap_watched = false
local dap_reported = false
---@type string?
local dap_error

--- nvim-dap, loading it if needed. Without it, err says why loading failed, and is nil when it
--- is not installed.
---@return table? dap, string? err
function M.load_dap()
  local ok, dap = pcall(require, "dap")
  if ok then
    return dap
  end
  if tostring(dap):find("^module 'dap' not found") then
    return nil
  end
  if not dap_error then
    dap_error = tostring(dap)
    -- Lua gives the reason only to the first that required it
    if dap_error:find("previous error loading module", 1, true) then
      dap_error = "it failed when it was first loaded, see `:messages`"
    end
  end
  return nil, dap_error
end

--- Hook into nvim-dap when something first requires it. Its plugin/ files can have run already
--- without loading it, so no event tells.
local function watch_dap()
  if dap_watched then
    return
  end
  dap_watched = true
  -- A searcher that finds nothing: it only sees the name go by
  table.insert(package.loaders, 1, function(name)
    if name == "dap" then
      vim.schedule(function()
        -- Still nil when not installed; requiring it then would come back here, for ever
        if package.loaded["dap"] then
          M.hook_dap()
        end
      end)
    end
  end)
end

--- Hook into nvim-dap: each .NET debuggee is collected from when it starts, shows paused at a
--- breakpoint, and stops being collected when its session ends.
function M.hook_dap()
  if dap_hooked then
    return
  end
  local dap, load_err = M.load_dap()
  if not dap then
    if load_err and not dap_reported then
      dap_reported = true
      notify(
        "nvim-dap failed to load, so the panel will not open with debug sessions: " .. load_err,
        vim.log.levels.ERROR
      )
    end
    return
  end
  dap_hooked = true
  local key = "dotnet-counters"

  local function ours(session)
    return session and session.config and vim.tbl_contains(M.config.dap.adapters, session.config.type)
  end

  -- The process a session started, if it is still listed. Only that session's events act on it:
  -- with an API and a worker debugged together, one must not pause or stop the other.
  ---@return DotnetCountersProcess?
  local function owned_by(session)
    if not ours(session) then
      return nil
    end
    for _, p in ipairs(processes) do
      if p.owner ~= nil and p.owner == session.id then
        return p
      end
    end
  end

  -- nvim-dap calls listeners unprotected: an error here would skip its own handling of the
  -- event, and drop the listener if it returned true. Report it instead, and return nothing.
  local function listen(phase, event, fn)
    dap.listeners[phase][event][key] = function(session, body)
      local done, err = xpcall(fn, debug.traceback, session, body)
      if not done then
        notify(("nvim-dap %s: %s"):format(event, err), vim.log.levels.ERROR)
      end
    end
  end

  listen("after", "event_process", function(session, body)
    if M.config.dap.enabled and ours(session) and body and body.systemProcessId then
      local name = session.config.program and vim.fn.fnamemodify(session.config.program, ":t:r") or body.name
      attach(body.systemProcessId, name, session.id)
    end
  end)
  -- Captures already warned about
  local warned = setmetatable({}, { __mode = "k" })
  listen("after", "event_stopped", function(session)
    local p = owned_by(session)
    local c = p and capture.running(p.pid)
    -- Once per capture: stepping stops it again and again
    if c and not warned[c] then
      warned[c] = true
      notify(
        ("%s (pid %d) was paused during its %s, which waits until it continues"):format(
          c.name or "process",
          c.pid,
          c.noun
        ),
        vim.log.levels.WARN
      )
    end
    if p and p.collector then
      p.view.status = "paused"
      p.state:commit()
      -- The process you are stepping through is the one to look at
      if M.config.dap.follow then
        shown = p
      end
      -- Also when not shown: the header lists its status
      redraw()
    end
  end)
  listen("after", "event_continued", function(session)
    local p = owned_by(session)
    if p and p.collector and p.view.status == "paused" then
      resumed(p)
      redraw()
    end
  end)
  local function finished(session)
    local p = owned_by(session)
    if not p then
      return
    end
    p.owner = nil
    if p.by_hand then
      -- Attached by hand before the session: collected as before, now that nothing pauses it
      p.by_hand = nil
      if p.view.status == "paused" then
        resumed(p)
      end
    elseif M.config.dap.close_on_exit then
      remove(p)
      if not any_collecting() then
        processes, shown = {}, nil
        stop_idle_timer()
        panel.close()
        return
      end
    else
      stop(p)
    end
    redraw()
  end
  listen("before", "event_terminated", finished)
  listen("before", "event_exited", finished)
  listen("before", "disconnect", finished)
end

--- Replace the wrong values of `capture` with the defaults, saying so.
local function check_capture()
  local default = M.default_config.capture
  local function check(tbl, key, name, ok, expected, fallback)
    if not ok then
      notify(
        ("%s: expected %s, got %s; using the default"):format(name, expected, vim.inspect(tbl[key])),
        vim.log.levels.WARN
      )
      tbl[key] = vim.deepcopy(fallback)
    end
  end
  local function path(value)
    return value == nil or (type(value) == "string" and value ~= "")
  end
  check(M.config, "capture", "capture", type(M.config.capture) == "table", "a table", default)
  local c = M.config.capture
  check(c, "output_dir", "capture.output_dir", path(c.output_dir), "a path", nil)
  check(c, "gcdump", "capture.gcdump", type(c.gcdump) == "table", "a table", default.gcdump)
  local g = c.gcdump
  check(g, "cmd", "capture.gcdump.cmd", path(g.cmd), "a path", nil)
  check(g, "timeout", "capture.gcdump.timeout", valid_seconds(g.timeout), SECONDS, default.gcdump.timeout)
  check(c, "trace", "capture.trace", type(c.trace) == "table", "a table", default.trace)
  local t = c.trace
  check(t, "cmd", "capture.trace.cmd", path(t.cmd), "a path", nil)
  check(t, "duration", "capture.trace.duration", valid_seconds(t.duration), SECONDS, default.trace.duration)
  local known = t.format == "NetTrace" or t.format == "Speedscope"
  check(t, "format", "capture.trace.format", known, '"NetTrace" or "Speedscope"', default.trace.format)
end

---@param opts DotnetCountersConfig?
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.default_config), opts or {})
  local custom = M.config.custom
  local ok, err = pcall(vim.validate, {
    ["custom.max_tag_sets"] = {
      custom.max_tag_sets,
      function(n)
        return type(n) == "number" and n >= 1 and n == math.floor(n)
      end,
      "an integer of at least 1",
    },
    ["custom.graphs"] = { custom.graphs, "table" },
  })
  if not ok then
    vim.notify(
      ("dotnet-counters: %s; using the default"):format(err),
      vim.log.levels.WARN,
      { title = "dotnet-counters" }
    )
    if type(custom.graphs) ~= "table" then
      custom.graphs = {}
    end
    if not (type(custom.max_tag_sets) == "number" and custom.max_tag_sets >= 1) then
      custom.max_tag_sets = M.default_config.custom.max_tag_sets
    end
  end
  check_capture()
  if package.loaded["dap"] then
    M.hook_dap()
  else
    -- nvim-dap is usually lazy-loaded: hook in as soon as it is
    watch_dap()
  end
end

return M
