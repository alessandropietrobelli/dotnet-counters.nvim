-- Captures a process to a file with one of Microsoft's optional diagnostics tools, `dotnet-gcdump`
-- or `dotnet-trace`, while it goes on being collected (or not: captures know nothing about that).
--
-- The tool ends by itself after the time it is given, except when the process is suspended: then
-- it waits forever, so it is stopped from here a while later.
local collector = require("dotnet-counters.collector")

local M = {}

local uv = vim.uv or vim.loop

-- Seconds it then has to exit after SIGINT, before SIGKILL
M.kill_after = 5
-- Seconds all of them have to exit after SIGINT when Neovim exits
M.leave_timeout = 10
-- Seconds `dotnet-trace report` has to read a trace whose process has ended
M.check_timeout = 60

---@class DotnetCountersTool
---@field label string what it captures
---@field noun string the same, inside a sentence
---@field cmd string executable, also the name of its NuGet package
---@field ext string extension of the file
---@field grace integer seconds it has past its time before it is stopped
---@field args fun(pid: integer, file: string, opts: DotnetCountersCaptureOpts): string[]
---@field finishing string[]? what it prints once it is ending by itself, which can take long: from
---  then on it is neither interrupted nor killed
---@field written string? what it prints once the file is complete, though it may go on to convert it
---@field broken string? what it prints when it could not read all of the file
---@field check (fun(file: string): string[])? arguments that fail on a file that cannot be read
---@field keeps boolean? stopping it early leaves a good file
---@field converted table<string, string>? extension of the second file each format adds
---@field partial table<string, string>? what it prints when it left something out though it succeeds,
---  and how to say it

---@type table<string, DotnetCountersTool>
M.tools = {
  gcdump = {
    label = "GC dump",
    noun = "GC dump",
    cmd = "dotnet-gcdump",
    ext = "gcdump",
    grace = 15,
    args = function(pid, file, opts)
      -- Without -v it does not say why it failed
      return { "collect", "-v", "-p", tostring(pid), "-o", file, "-t", tostring(opts.timeout) }
    end,
    partial = {
      ["Exceeded max node count"] = "incomplete: the heap has more objects than the tool can hold",
    },
  },
  trace = {
    label = "Trace",
    noun = "trace",
    cmd = "dotnet-trace",
    ext = "nettrace",
    grace = 30,
    args = function(pid, file, opts)
      local s = opts.timeout
      local duration = ("%02d:%02d:%02d:%02d"):format(
        math.floor(s / 86400),
        math.floor(s / 3600) % 24,
        math.floor(s / 60) % 60,
        s % 60
      )
      local args = { "collect", "-p", tostring(pid), "--duration", duration, "-o", file }
      return opts.format and vim.list_extend(args, { "--format", opts.format }) or args
    end,
    -- It says "Stopping" only once the runtime has answered: never while the process is suspended
    finishing = { "Stopping the trace", "Trace completed", "Processing trace data" },
    written = "Trace completed",
    broken = "potentially broken trace",
    check = function(file)
      return { "report", file, "topN" }
    end,
    keeps = true,
    converted = { Speedscope = "speedscope.json" },
  },
}

---@class DotnetCountersCaptureOpts
---@field cmd string executable of the tool
---@field pid integer
---@field name string?
---@field dir string created if missing
---@field timeout integer seconds before the tool gives up or, for a trace, that it lasts
---@field format string? of the trace: "NetTrace" or "Speedscope"
---@field on_change fun(c: DotnetCountersCapture) the time elapsed, or the status, changed
---@field on_exit fun(c: DotnetCountersCapture) it ended; its result is in `status`

---@class DotnetCountersCapture
---@field label string
---@field noun string
---@field pid integer
---@field name string?
---@field file string the converted one, once there is one
---@field status "running"|"stopping"|"done"|"cancelled"|"failed"
---@field message string? why it failed or was cancelled; when done, what else there is to say
---@field incomplete boolean? done, but the file lacks something
---@field total integer? seconds a trace lasts
---@field size integer? bytes, once done
---@field timed_out integer? seconds it had been running when it was stopped for taking too long
---@field private opts DotnetCountersCaptureOpts
---@field private started integer uv.now()
---@field private interrupted integer? uv.now() when it was sent SIGINT
---@field private proc vim.SystemObj
---@field private exited vim.SystemCompleted?
---@field private timer uv.uv_timer_t?
---@field private tool DotnetCountersTool
---@field private raw string the file the tool was given
---@field private second string? the file it converts that one to
---@field private out string what it printed so far, for a tool with `finishing`
---@field private finishing boolean? it is ending by itself
---@field private ended integer? uv.now() when the tool exited
---@field private checker vim.SystemObj? reads the file of a process that ended

-- The last capture of each process, running or ended
---@type table<integer, DotnetCountersCapture>
local captures = {}

---@param c DotnetCountersCapture?
---@return boolean
local function active(c)
  return c ~= nil and (c.status == "running" or c.status == "stopping")
end

--- A path that does not exist yet: `<name>_<pid>_<timestamp>.<ext>`, numbered if it is taken,
--- since the tools overwrite an existing file without a word.
---@param dir string
---@param name string?
---@param pid integer
---@param ext string
---@param second string? extension of the file the tool adds to it, which must not exist either
---@return string file
---@return string? second
function M.path(dir, name, pid, ext, second)
  local safe = (name or ""):gsub('[%c%s/\\:*?"<>|]', "_"):gsub("^%.+", "")
  local base = ("%s_%d_%s"):format(safe ~= "" and safe or "process", pid, vim.fn.strftime("%Y%m%d_%H%M%S"))
  local stem, n = vim.fs.joinpath(dir, base), 1
  local path = stem
  while uv.fs_lstat(path .. "." .. ext) or (second and uv.fs_lstat(path .. "." .. second)) do
    n = n + 1
    path = ("%s_%d"):format(stem, n)
  end
  return path .. "." .. ext, second and (path .. "." .. second)
end

--- Why a tool failed, from what it printed: that it timed out or got no data, the "[Error] …" line,
--- without the exception's type, or else the first one on stderr that is not a warning.
---@param result vim.SystemCompleted
---@return string
function M.failure(result)
  local stdout, stderr = result.stdout or "", result.stderr or ""
  local timeout = stdout:match("Timed out after (%d+) seconds")
  if timeout then
    return ("timed out after %s s; a large heap can need a longer timeout"):format(timeout)
  end
  local msg = (stdout .. "\n" .. stderr):match("%[[Ee][Rr][Rr][Oo][Rr]%]%s*([^\r\n]*%S)")
  -- It gives the process 5 seconds to start sending, whatever its timeout
  if not msg and stdout:find("Assume no .NET Heap", 1, true) then
    return "the process sent no heap data in 5 s. It may be busy: try again"
  end
  if msg then
    msg = msg:gsub("^Exception during gcdump:%s*", "")
    return (msg:gsub("^[%w_%.`]+Exception:%s*", ""))
  end
  for line in stderr:gmatch("[^\r\n]*%S") do
    if not line:match("^%s*[Ww]arning:") then
      return vim.trim(line)
    end
  end
  if (result.signal or 0) ~= 0 then
    return ("killed by signal %d"):format(result.signal)
  end
  return ("exited with code %d"):format(result.code)
end

--- Signal the tool, unless it has exited.
---@param c DotnetCountersCapture
---@param signal string
local function kill(c, signal)
  if not c.exited and not c.proc:is_closing() then
    c.proc:kill(signal)
  end
end

--- Ask the tool to stop, as Ctrl-C would, unless it is already ending. The timer kills it if it
--- does not.
---@param c DotnetCountersCapture
local function interrupt(c)
  c.status = "stopping"
  if not c.finishing then
    c.interrupted = uv.now()
    kill(c, "sigint")
  end
  c.opts.on_change(c)
end

---@param c DotnetCountersCapture
local function tick(c)
  if not active(c) then
    return
  end
  local now = uv.now()
  if c.finishing then
    c.status = "stopping"
  elseif c.interrupted then
    if now - c.interrupted >= M.kill_after * 1000 then
      kill(c, "sigkill")
    end
  elseif now - c.started >= (c.opts.timeout + c.tool.grace) * 1000 then
    c.timed_out = M.elapsed(c)
    interrupt(c)
    return
  end
  c.opts.on_change(c)
end

---@param file string
---@return integer? bytes nil when there is none, or it is empty
local function size_of(file)
  local stat = uv.fs_stat(file)
  return stat and stat.size > 0 and stat.size or nil
end

--- Whether the tool wrote the whole file. If it did not, delete what there is of it. A trace that
--- could not be converted is still a trace.
---@param c DotnetCountersCapture
---@return boolean
local function complete(c)
  local ok = c.exited ~= nil and c.exited.code == 0 and (c.exited.signal or 0) == 0
  local written = ok or (c.tool.written ~= nil and c.out:find(c.tool.written, 1, true) ~= nil)
  c.size = written and size_of(c.raw) or nil
  if not c.size then
    os.remove(c.raw)
  end
  if c.second then
    local size = ok and c.size and size_of(c.second)
    if size then
      c.file, c.size = c.second, size
    else
      os.remove(c.second)
    end
  end
  return c.size ~= nil
end

--- Read the file of a process that ended while it was captured: if it was killed, the end of the
--- file is missing though the tool succeeded.
---@param c DotnetCountersCapture
---@param on_done fun(readable: boolean?) nil when it could not be told
local function check(c, on_done)
  local cmd = vim.list_extend({ c.opts.cmd }, c.tool.check(c.raw))
  local ok, proc = pcall(vim.system, cmd, { text = true, timeout = M.check_timeout * 1000 }, function(result)
    c.checker = nil
    -- Its index of the trace, larger than the trace
    os.remove(c.raw .. ".etlx")
    vim.schedule(function()
      if not active(c) then
        return
      end
      if result.code == 0 and (result.signal or 0) == 0 then
        on_done(true)
      elseif result.code == 124 or (result.signal or 0) ~= 0 then
        on_done(nil)
      else
        on_done(false)
      end
    end)
  end)
  if ok then
    c.checker = proc
  else
    on_done(nil)
  end
end

---@param c DotnetCountersCapture
---@param status "done"|"cancelled"|"failed"
---@param message string?
local function settle(c, status, message)
  c.status, c.message = status, message
  c.opts.on_change(c)
  c.opts.on_exit(c)
end

--- The file is there: say what it lacks, if anything.
---@param c DotnetCountersCapture
---@param short boolean the process ended before the tool's time
---@param readable boolean?
local function done(c, short, readable)
  local ended = short and ("the process ended after %d s"):format(M.elapsed(c)) or "the process ended"
  if readable == false or (c.tool.broken and c.out:find(c.tool.broken, 1, true)) then
    c.incomplete = true
    settle(c, "done", ("incomplete, not every tool can open it (%s)"):format(ended))
  elseif readable == nil then
    c.incomplete = true
    settle(c, "done", ("it may be incomplete (%s)"):format(ended))
  elseif c.second and c.file ~= c.second then
    c.incomplete = true
    local clean = c.exited.code == 0 and (c.exited.signal or 0) == 0
    local reason = clean and "the tool wrote no such file" or M.failure(c.exited)
    settle(c, "done", ("not converted to %s: %s"):format(c.opts.format, reason))
  elseif short then
    settle(c, "done", ended)
  elseif c.tool.keeps and c.interrupted and not c.timed_out then
    settle(c, "done", ("stopped early, after %d s"):format(M.elapsed(c)))
  else
    for text, message in pairs(c.tool.partial or {}) do
      if (c.exited.stdout or ""):find(text, 1, true) then
        c.incomplete = true
        settle(c, "done", message)
        return
      end
    end
    settle(c, "done")
  end
end

---@param c DotnetCountersCapture
local function finish(c)
  if not active(c) then
    return
  end
  c.timer:stop()
  c.timer:close()
  c.timer = nil
  local signal = c.exited.signal or 0
  -- It may have finished just before it was stopped: that file is good
  if complete(c) then
    -- It ends on its own before its time only when the process does. That tells before gone(),
    -- which takes a zombie for a process
    local short = c.tool.check ~= nil and not c.interrupted and c.ended - c.started < c.opts.timeout * 1000
    if c.tool.check and (short or collector.gone(c.pid)) then
      c.status = "stopping"
      c.opts.on_change(c)
      check(c, function(readable)
        done(c, short, readable)
      end)
    else
      done(c, false, true)
    end
  elseif c.timed_out then
    settle(c, "failed", ("no result after %d s, stopped. The process may be paused or suspended"):format(c.timed_out))
  elseif c.interrupted then
    -- Whoever stops a trace early expects a file
    local killed = c.tool.keeps and signal ~= 0
    settle(c, "cancelled", killed and "it had to be killed, so there is no file. Is the process suspended?" or nil)
  elseif collector.gone(c.pid) then
    settle(c, "failed", "the process ended before it was complete")
  elseif c.exited.code == 0 and signal == 0 then
    settle(c, "failed", "the tool wrote no file")
  else
    settle(c, "failed", M.failure(c.exited))
  end
end

--- Start a capture; one at a time for each process.
---@param tool DotnetCountersTool
---@param opts DotnetCountersCaptureOpts
---@return DotnetCountersCapture? capture nil when it could not start
---@return string? err
function M.start(tool, opts)
  local going_on = M.running(opts.pid)
  if going_on then
    return nil,
      going_on.tool.keeps
          and "it is already being captured; `:DotnetCounters cancel` ends that trace now, and keeps its file"
        or "it is already being captured; `:DotnetCounters cancel` stops that"
  end
  -- Throws when it cannot be created
  local created, err = pcall(vim.fn.mkdir, opts.dir, "p")
  if vim.fn.isdirectory(opts.dir) == 0 then
    return nil, ("cannot create %s%s"):format(opts.dir, created and "" or (": " .. tostring(err)))
  end
  local file, second = M.path(opts.dir, opts.name, opts.pid, tool.ext, (tool.converted or {})[opts.format])
  ---@type DotnetCountersCapture
  local c = {
    label = tool.label,
    noun = tool.noun,
    pid = opts.pid,
    name = opts.name,
    file = file,
    status = "running",
    total = tool.keeps and opts.timeout or nil,
    tool = tool,
    raw = file,
    second = second,
    out = "",
    opts = opts,
    started = uv.now(),
  }
  local function on_stdout(_, data)
    if data then
      c.out = c.out .. data
      for _, text in ipairs(tool.finishing) do
        c.finishing = c.finishing or c.out:find(text, 1, true) ~= nil
      end
    end
  end
  local cmd = vim.list_extend({ opts.cmd }, tool.args(c.pid, c.file, opts))
  local ok, proc = pcall(vim.system, cmd, { text = true, stdout = tool.finishing and on_stdout }, function(result)
    c.exited, c.ended = result, uv.now()
    result.stdout = result.stdout or c.out
    vim.schedule(function()
      finish(c)
    end)
  end)
  if not ok then
    return nil, tostring(proc)
  end
  c.proc = proc
  c.timer = uv.new_timer()
  c.timer:start(
    1000,
    1000,
    vim.schedule_wrap(function()
      tick(c)
    end)
  )
  captures[c.pid] = c
  return c
end

--- The capture of a process going on now.
---@param pid integer
---@return DotnetCountersCapture?
function M.running(pid)
  local c = captures[pid]
  return active(c) and c or nil
end

--- The last capture of a process, running or ended.
---@param pid integer
---@return DotnetCountersCapture?
function M.last(pid)
  return captures[pid]
end

--- Every process being captured.
---@return integer[]
function M.pids()
  return vim.tbl_filter(M.running, vim.tbl_keys(captures))
end

--- Whole seconds since a capture started, or that it lasted.
---@param c DotnetCountersCapture
---@return integer
function M.elapsed(c)
  return math.floor(((c.ended or uv.now()) - c.started) / 1000)
end

--- Forget how the last capture of a process ended; one going on is left alone.
---@param pid integer
function M.forget(pid)
  if not M.running(pid) then
    captures[pid] = nil
  end
end

--- Stop the capture of a process; a trace keeps its file. It ends once the tool has exited.
---@param pid integer
---@return boolean cancelled false when there is none
function M.cancel(pid)
  local c = M.running(pid)
  if not c then
    return false
  end
  if not c.interrupted then
    interrupt(c)
  end
  return true
end

--- Neovim is exiting: stop every capture, block until they are gone, and leave no partial file. A
--- trace that ended in time is kept.
function M.leave()
  local left = vim.tbl_map(M.running, M.pids())
  if #left == 0 then
    return
  end
  for _, c in ipairs(left) do
    if c.timer then
      c.timer:stop()
    end
    -- One being stopped already got it, and one that is ending needs none
    if not c.interrupted and not c.finishing then
      kill(c, "sigint")
    end
    -- There is nobody left to tell
    if c.checker then
      c.checker:kill("sigkill")
    end
  end
  local function all_exited()
    for _, c in ipairs(left) do
      if not c.exited or c.checker then
        return false
      end
    end
    return true
  end
  if not vim.wait(M.leave_timeout * 1000, all_exited, 20, true) then
    for _, c in ipairs(left) do
      kill(c, "sigkill")
    end
    vim.wait(1000, all_exited, 20, true)
  end
  for _, c in ipairs(left) do
    -- No longer active: there is nobody to report to
    c.status = complete(c) and "done" or "cancelled"
  end
  captures = {}
end

return M
