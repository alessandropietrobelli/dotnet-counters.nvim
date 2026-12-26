-- Runs `dotnet-counters collect` against a process and streams its events.
--
-- `monitor` only draws a console UI, so `collect --format json` is used instead. It can only
-- write to a file (a FIFO gets replaced by a regular file), which is polled and read from
-- the last offset. The file grows by ~10 KB/s, so it is restarted past `max_file_size`.
local parser = require("dotnet-counters.parser")

local M = {}

local uv = vim.uv or vim.loop

-- How long a collector being rotated has to exit after SIGINT, and then after SIGKILL, in ms
M.exit_timeout = 5000
-- A `dotnet-counters` ended by a signal can leave its session open in the process: the runtime
-- only drops it a moment later, and refuses another one until then. Delay in ms between the
-- attempts to start again after a rotation, and how many are made
M.retry_delay = 500
M.max_retries = 10
-- How long those stopped have to exit when Neovim does, all together, in ms
M.leave_timeout = 2000

-- Every run whose process has not been seen to exit, whether or not a collector still uses it
---@type table<DotnetCountersRun, true>
local live = {}

---@class DotnetCountersCollectorOpts
---@field cmd string dotnet-counters executable
---@field pid integer
---@field counters string
---@field refresh_interval integer seconds
---@field max_file_size integer bytes
---@field on_events fun(events: DotnetCountersEvent[], final: boolean) final: what was still in the
---file when a `dotnet-counters` ended. After stop() these can still come, once, when it exits
---@field on_exit fun(err: string?) err is why it failed, nil when the process just ended

--- One run of `dotnet-counters`: a rotation replaces it with another.
---@class DotnetCountersRun
---@field proc vim.SystemObj
---@field file string
---@field offset integer
---@field parser DotnetCountersParser
---@field received boolean whether any event came from it

---@class DotnetCountersCollector
---@field private opts DotnetCountersCollectorOpts
---@field private run DotnetCountersRun? nil once it ended, or was given up on
---@field private timer uv.uv_timer_t?
---@field private stopping boolean
---@field private rotating boolean
---@field private rotated boolean whether the current run replaced another
---@field private retries integer attempts left to start again after a rotation
local Collector = {}
Collector.__index = Collector

--- Why `dotnet-counters collect` failed, from its exit and what it printed; nil when it just
--- ended (the target process exited). It reports errors either as "Error: ..." or as an
--- unhandled .NET exception, whose innermost "---> Type: message" says what went wrong.
---@param code integer
---@param signal integer
---@param output string
---@return string?
function M.failure(code, signal, output)
  if code == 0 and signal == 0 then
    -- dotnet-counters exits with 0 also when the process already has a session
    local reported = ("\n" .. output):match("\n%[?[Ee][Rr][Rr][Oo][Rr][%]:]:?%s*([^\n]*%S)")
    return reported and vim.trim(reported)
  end
  -- The .NET host, when the runtime the tool needs is missing: its first line does not say which
  local framework, version = output:match("[Ff]ramework:? '([^'\n]+)', version '([^'\n]+)'")
  if framework then
    return ("Missing %s %s: dotnet-counters needs that .NET runtime"):format(framework, version)
  end
  -- "Error: ...", "[ERROR] ...": the word on its own, not inside a type name
  local msg = output:match("%f[%a][Ee][Rr][Rr][Oo][Rr]%f[%A]%]?:?%s*([^\n]*%S)")
  if not msg then
    for inner in output:gmatch("%-%-%->%s*[%w%.`]+:%s*([^\n]*%S)") do
      msg = inner
    end
  end
  msg = msg or output:match("Unhandled exception:%s*[%w%.`]+:%s*([^\n]*%S)") or output:match("([^\n]*%S)")
  if msg then
    return vim.trim(msg)
  end
  return signal ~= 0 and ("killed by signal %d"):format(signal) or ("exited with code %d"):format(code)
end

--- Resolve the executable of a .NET tool: explicit config, PATH, then the global tools dir.
---@param cmd string?
---@param tool string? dotnet-counters by default
---@return string?
function M.find_cmd(cmd, tool)
  tool = tool or "dotnet-counters"
  if cmd and cmd ~= "" then
    return vim.fn.executable(cmd) == 1 and cmd or nil
  end
  local path = vim.fn.exepath(tool)
  if path ~= "" then
    return path
  end
  local tools = vim.fn.expand("~/.dotnet/tools/" .. tool)
  if vim.fn.executable(tools) == 1 then
    return tools
  end
end

--- Whether the process no longer exists. One that cannot be signalled (EPERM) does.
---@param pid integer
---@return boolean
function M.gone(pid)
  local _, _, code = uv.kill(pid, 0)
  return code == "ESRCH"
end

--- Whether a `dotnet-counters` failed because the process already has a session.
---@param err string?
---@return boolean
local function session_taken(err)
  local msg = (err or ""):lower()
  return msg:find("session is already in progress", 1, true) ~= nil or msg:find("concurrent sessions", 1, true) ~= nil
end

--- Start collecting. Throws when the process cannot be spawned.
---@param opts DotnetCountersCollectorOpts
---@return DotnetCountersCollector
function M.start(opts)
  local self =
    setmetatable({ opts = opts, stopping = false, rotating = false, rotated = false, retries = 0 }, Collector)
  self:spawn()
  self.timer = uv.new_timer()
  self.timer:start(
    250,
    250,
    vim.schedule_wrap(function()
      self:poll()
    end)
  )
  return self
end

function Collector:spawn()
  local o = self.opts
  local output = {}
  ---@type DotnetCountersRun
  local run = { file = vim.fn.tempname() .. ".json", offset = 0, parser = parser.new(), received = false }
  -- dotnet-counters prints its errors (e.g. "Concurrent sessions are not supported") on stdout
  local function collect_output(_, data)
    table.insert(output, data)
  end
  run.proc = vim.system({
    o.cmd,
    "collect",
    "--process-id",
    tostring(o.pid),
    "--format",
    "json",
    "--output",
    run.file,
    "--refresh-interval",
    tostring(o.refresh_interval),
    "--counters",
    o.counters,
  }, { stdout = collect_output, stderr = collect_output }, function(result)
    vim.schedule(function()
      self:exited(run, M.failure(result.code, result.signal or 0, table.concat(output)))
    end)
  end)
  self.run = run
  live[run] = true
end

--- A `dotnet-counters` exited: the one being stopped, the one being rotated, or one that ended
--- by itself.
---@param run DotnetCountersRun
---@param err string?
function Collector:exited(run, err)
  live[run] = nil
  if self.run ~= run then
    -- Given up on earlier. It may have written the file again on its way out
    os.remove(run.file)
    return
  end
  self:close_run()
  if self.stopping then
    return
  end
  if self.rotating then
    self.rotating = false
    self:respawn()
  elseif self.rotated and not run.received and M.gone(self.opts.pid) then
    -- The process ended just as its collector was being replaced: nothing failed
    self:finish()
  elseif self.rotated and not run.received and self.retries > 0 and session_taken(err) then
    self.retries = self.retries - 1
    vim.defer_fn(function()
      if not self.stopping then
        self:respawn()
      end
    end, M.retry_delay)
  else
    self:finish(err)
  end
end

--- Start again after a rotation, now that the old `dotnet-counters` has exited.
function Collector:respawn()
  if M.gone(self.opts.pid) then
    self:finish()
    return
  end
  self.rotated = true
  local ok, err = pcall(self.spawn, self)
  if not ok then
    self:finish(("could not restart dotnet-counters: %s"):format(err))
  end
end

--- Pass on the events written since the last read.
---@param final boolean
function Collector:read(final)
  local run = self.run
  local stat = run and uv.fs_stat(run.file)
  if not run or not stat or stat.size <= run.offset then
    return
  end
  local fd = uv.fs_open(run.file, "r", 438)
  if not fd then
    return
  end
  local data = uv.fs_read(fd, stat.size - run.offset, run.offset)
  uv.fs_close(fd)
  if not data or #data == 0 then
    return
  end
  run.offset = run.offset + #data
  local events = run.parser:feed(data)
  if #events > 0 then
    run.received = true
    self.opts.on_events(events, final)
  end
end

function Collector:poll()
  -- While it is rotated or stopped, the rest is read when it exits
  if self.rotating or self.stopping or not self.run then
    return
  end
  self:read(false)
  if self.run and self.run.offset > self.opts.max_file_size then
    self:rotate()
  end
end

--- Start over on a new file. The runtime only allows one session per process, so the new
--- collector is spawned once the old one has exited; one that does not is killed.
function Collector:rotate()
  local run = self.run
  if self.rotating or self.stopping or not run then
    return
  end
  self.rotating = true
  self.retries = M.max_retries
  -- By the time a timer fires this run may have exited, and another one be collecting
  local function still_there()
    return self.run == run and not self.stopping
  end
  if not run.proc:is_closing() then
    run.proc:kill("sigint")
  end
  vim.defer_fn(function()
    if not still_there() then
      return
    end
    if not run.proc:is_closing() then
      run.proc:kill("sigkill")
    end
    vim.defer_fn(function()
      if still_there() then
        self:close_run()
        self.rotating = false
        self:finish("dotnet-counters did not exit when it was restarted")
      end
    end, M.exit_timeout)
  end, M.exit_timeout)
end

--- Done with the current run: read what it wrote since the last poll, which includes the samples
--- `dotnet-counters` still held if it ended by itself, and delete its file.
function Collector:close_run()
  local run = self.run
  if run then
    self:read(true)
    os.remove(run.file)
    self.run = nil
  end
end

function Collector:stop_timer()
  if self.timer then
    self.timer:stop()
    self.timer:close()
    self.timer = nil
  end
end

--- Collection ended without being asked to.
---@param err string?
function Collector:finish(err)
  self:stop_timer()
  self.opts.on_exit(err)
end

--- Stop collecting. SIGINT, as Ctrl-C would, so that a dotnet-counters that handles it can close
--- its session. What it wrote last is passed on when it exits, and its file is deleted only then,
--- since it could write it again.
function Collector:stop()
  if self.stopping then
    return
  end
  self.stopping = true
  self:stop_timer()
  local run = self.run
  if not run then
    return
  end
  local proc = run.proc
  if not proc:is_closing() then
    -- One being rotated already got it
    if not self.rotating then
      proc:kill("sigint")
    end
    vim.defer_fn(function()
      if not proc:is_closing() then
        proc:kill("sigkill")
      end
    end, 3000)
  end
end

--- Neovim is exiting, so the kill stop() defers would never run: block until every process stopped,
--- now or earlier, is gone, kill those that are not in time, and delete the files. Call it once all
--- collectors are stopped.
function M.leave()
  local function all_exited()
    for run in pairs(live) do
      if not run.proc:is_closing() then
        return false
      end
    end
    return true
  end
  if not vim.wait(M.leave_timeout, all_exited, 20, true) then
    for run in pairs(live) do
      if not run.proc:is_closing() then
        run.proc:kill("sigkill")
      end
    end
  end
  for run in pairs(live) do
    os.remove(run.file)
  end
  live = {}
end

return M
