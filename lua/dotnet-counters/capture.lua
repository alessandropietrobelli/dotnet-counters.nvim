-- Captures a process to a file with one of Microsoft's optional diagnostics tools, `dotnet-gcdump`
-- or `dotnet-trace`, while it goes on being collected (or not: captures know nothing about that).
--
-- The tool ends by itself after the time it is given, except when the process is suspended: then
-- it waits forever, so it is stopped from here a while later.
local collector = require("dotnet-counters.collector")

local M = {}

local uv = vim.uv or vim.loop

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
---@field kill_after integer seconds it then has to exit after SIGINT, before SIGKILL
---@field args fun(pid: integer, file: string, opts: DotnetCountersCaptureOpts): string[]
---@field stopping string? what it prints when it is the one to end the capture, not the process
---@field finishing string[]? what it prints once it is ending by itself, which can take long: from
---  then on it is killed only if a second cancel() asks for it
---@field written string? what it prints once the file is complete, though it may go on to convert it
---@field broken string? what it prints when it could not read all of the file
---@field check (fun(file: string): string[])? arguments that read the whole file
---@field truncated string? what that prints when the end of the file is missing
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
    kill_after = 5,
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
    -- The runtime first sends what it knows of every method, longer the larger the app is, and the
    -- tool prints nothing meanwhile
    grace = 60,
    kill_after = 60,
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
    -- It says so only once the runtime has answered: never while the process is suspended
    stopping = "Stopping the trace",
    finishing = { "Stopping the trace", "Trace completed", "Processing trace data" },
    written = "Trace completed",
    broken = "potentially broken trace",
    check = function(file)
      return { "report", file, "topN" }
    end,
    truncated = "Read past end of stream",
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
---@field private asked boolean? cancel() was called: again, it forces
---@field private forced boolean?
---@field private killed boolean? it was sent SIGKILL
---@field private removed boolean? its file had something in it, but was not worth keeping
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

-- The type of an exception, as .NET prints it before its message
local EXCEPTION = "^[%w_%.`]*Exception:%s*"

--- Why a tool failed, from what it printed: that it timed out or got no data, the "[Error] …" line,
--- without the exception's type, or else the first one on stderr that is not a warning, nor about a
--- runtime that lacks something the tool then does without.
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
    return (msg:gsub(EXCEPTION, ""))
  end
  for line in stderr:gmatch("[^\r\n]*%S") do
    if not line:match("^%s*[Ww]arning:") and not line:find("retrying with", 1, true) then
      return (vim.trim(line):gsub(EXCEPTION, ""))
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
    c.killed = c.killed or signal == "sigkill"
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
    if now - c.interrupted >= c.tool.kill_after * 1000 then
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

--- Delete the index of a trace, larger than it, that a conversion or a check leaves when it fails or
--- is killed. It is written to the second name first.
---@param c DotnetCountersCapture
local function remove_index(c)
  if c.tool.check then
    os.remove(c.raw .. ".etlx")
    os.remove(c.raw .. ".etlx.new")
  end
end

--- Whether the tool succeeded.
---@param c DotnetCountersCapture
---@return boolean
local function clean(c)
  return c.exited ~= nil and c.exited.code == 0 and (c.exited.signal or 0) == 0
end

--- Whether the tool converted the file. It exits with 0 also when it could not, after printing the
--- exception, and can leave half a file.
---@param c DotnetCountersCapture
---@return boolean
local function converted(c)
  for line in (c.exited.stderr or ""):gmatch("[^\r\n]+") do
    if line:match(EXCEPTION) then
      return false
    end
  end
  return clean(c)
end

--- Whether the tool wrote the file. If it did not, delete what there is of it, except for a trace
--- whose process ended: the tool fails if that happens while it stops, but the file may be read. A
--- trace that could not be converted is still a trace.
---@param c DotnetCountersCapture
---@return boolean
local function complete(c)
  local written = clean(c) or (c.tool.written ~= nil and c.out:find(c.tool.written, 1, true) ~= nil)
  local size = size_of(c.raw)
  if written or (c.tool.keeps and not c.forced and collector.gone(c.pid)) then
    c.size = size
  end
  remove_index(c)
  if not c.size then
    c.removed = size ~= nil
    os.remove(c.raw)
  end
  if c.second then
    local second_size = c.exited and converted(c) and c.size and size_of(c.second)
    if second_size then
      c.file, c.size = c.second, second_size
    else
      os.remove(c.second)
    end
  end
  return c.size ~= nil
end

--- Read the file of a process that ended while it was captured: if it was killed, the end of the
--- file is missing though the tool succeeded.
---@param c DotnetCountersCapture
---@param on_done fun(readable: boolean?, reason: string?) nil when it could not be told, and why
local function check(c, on_done)
  local cmd = vim.list_extend({ c.opts.cmd }, c.tool.check(c.raw))
  local ok, proc = pcall(vim.system, cmd, { text = true, timeout = M.check_timeout * 1000 }, function(result)
    c.checker = nil
    remove_index(c)
    vim.schedule(function()
      if not active(c) then
        return
      end
      local output = (result.stdout or "") .. "\n" .. (result.stderr or "")
      if result.code == 0 and (result.signal or 0) == 0 then
        on_done(true)
      elseif output:find(c.tool.truncated, 1, true) then
        on_done(false)
      elseif result.code == 124 then
        on_done(nil, ("not read after %d s"):format(M.check_timeout))
      else
        on_done(nil, not c.forced and M.failure(result) or nil)
      end
    end)
  end)
  if ok then
    c.checker = proc
  else
    on_done(nil, tostring(proc))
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
---@param ended string? that the process ended, if it did
---@param readable boolean?
---@param reason string? why that could not be told
local function done(c, ended, readable, reason)
  -- The tool failed before it had it all: that it can be read does not make it whole
  if readable and not clean(c) and not c.out:find(c.tool.written or "", 1, true) then
    readable = nil
  end
  if readable == false or (c.tool.broken and c.out:find(c.tool.broken, 1, true)) then
    c.incomplete = true
    settle(c, "done", "incomplete, not every tool can open it" .. (ended and (" (%s)"):format(ended) or ""))
  elseif readable == nil then
    c.incomplete = true
    local why = table.concat({ ended, reason and "it could not be checked: " .. reason }, "; ")
    settle(c, "done", ("it may be incomplete (%s)"):format(why))
  elseif c.second and c.file ~= c.second then
    c.incomplete = true
    local why
    if c.forced then
      why = "it was forced to stop"
    else
      why = clean(c) and converted(c) and "the tool wrote no such file" or M.failure(c.exited)
    end
    settle(c, "done", ("not converted to %s: %s"):format(c.opts.format, why))
  elseif ended and not c.out:find(c.tool.stopping, 1, true) then
    settle(c, "done", ended)
  elseif c.tool.keeps and c.interrupted and not c.timed_out then
    -- Not counting what the tool took to stop
    settle(c, "done", ("stopped early, after %d s"):format(math.floor((c.interrupted - c.started) / 1000)))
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
  -- It may have finished just before it was stopped: that file is good
  if complete(c) then
    -- Without a word on stopping, it was the process that ended. That tells before gone(), which
    -- takes a zombie for a process
    local ended
    if c.tool.stopping and not c.out:find(c.tool.stopping, 1, true) then
      ended = ("the process ended after %d s"):format(M.elapsed(c))
    elseif c.tool.check and collector.gone(c.pid) then
      ended = "the process ended"
    end
    if ended then
      c.status = "stopping"
      c.opts.on_change(c)
      check(c, function(readable, reason)
        done(c, ended, readable, reason)
      end)
    else
      done(c, nil, true)
    end
  elseif c.forced then
    settle(c, "cancelled", "forced to stop, so there is no file")
  elseif c.timed_out then
    local message = "no result after %d s, stopped%s. The process may be paused or suspended"
    settle(c, "failed", message:format(c.timed_out, c.tool.keeps and c.removed and " and its file removed" or ""))
  elseif c.interrupted then
    -- Whoever stops a trace early expects a file
    local message
    if c.tool.keeps and c.killed then
      message = "it had to be killed, so there is no file. Is the process suspended?"
    elseif c.tool.keeps and c.removed then
      message = M.failure(c.exited) .. "; its file, incomplete, was removed"
    end
    settle(c, "cancelled", message)
  elseif collector.gone(c.pid) then
    settle(c, "failed", "the process ended before it was complete")
  elseif clean(c) then
    settle(c, "failed", "the tool wrote no file")
  else
    local removed = c.tool.keeps and c.removed and "; its file, incomplete, was removed" or ""
    settle(c, "failed", M.failure(c.exited) .. removed)
  end
end

--- What cancel() would do to a trace that is stopping: kill what is left of it.
---@param c DotnetCountersCapture
---@return string
local function next_cancel(c)
  local kept = c.exited or c.out:find(c.tool.written, 1, true)
  return "another `:DotnetCounters cancel` forces it, "
    .. (kept and "and keeps the trace as it is" or "and loses the file")
end

--- Start a capture; one at a time for each process.
---@param tool DotnetCountersTool
---@param opts DotnetCountersCaptureOpts
---@return DotnetCountersCapture? capture nil when it could not start
---@return string? err
function M.start(tool, opts)
  local going_on = M.running(opts.pid)
  if going_on then
    local how = "`:DotnetCounters cancel` stops that"
    if going_on.tool.keeps then
      how = going_on.asked and "it is stopping; " .. next_cancel(going_on)
        or "`:DotnetCounters cancel` ends that trace now, and keeps its file"
    end
    return nil, "it is already being captured; " .. how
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

--- Stop the capture of a process; a trace keeps its file. It ends once the tool has exited: that of
--- a trace can take long, so a second call kills it.
---@param pid integer
---@return boolean cancelled false when there is none
---@return string? warning what a second call does
function M.cancel(pid)
  local c = M.running(pid)
  if not c then
    return false
  end
  if not c.tool.keeps then
    if not c.interrupted then
      interrupt(c)
    end
    return true
  end
  if c.asked then
    c.forced = true
    kill(c, "sigkill")
    if c.checker then
      c.checker:kill("sigkill")
    end
    return true
  end
  c.asked = true
  if not c.interrupted then
    interrupt(c)
  end
  return true, "stopping, which can take minutes; " .. next_cancel(c)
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
