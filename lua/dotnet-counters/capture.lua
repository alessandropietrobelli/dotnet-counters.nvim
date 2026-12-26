-- Captures a process to a file with one of Microsoft's optional diagnostics tools, such as
-- `dotnet-gcdump`, while it goes on being collected (or not: captures know nothing about that).
--
-- The tool gives up by itself after the timeout it is given, except when the process is
-- suspended: then it waits forever, so it is stopped from here a while later.
local collector = require("dotnet-counters.collector")

local M = {}

local uv = vim.uv or vim.loop

-- Seconds a tool has past its own timeout before it is stopped
M.grace = 15
-- Seconds it then has to exit after SIGINT, before SIGKILL
M.kill_after = 5
-- Seconds all of them have to exit after SIGINT when Neovim exits
M.leave_timeout = 10

---@class DotnetCountersTool
---@field label string what it captures
---@field cmd string executable, also the name of its NuGet package
---@field ext string extension of the file
---@field args fun(pid: integer, file: string, timeout: integer): string[]
---@field partial table<string, string>? what it prints when it left something out though it succeeds,
---  and how to say it

---@type table<string, DotnetCountersTool>
M.tools = {
  gcdump = {
    label = "GC dump",
    cmd = "dotnet-gcdump",
    ext = "gcdump",
    args = function(pid, file, timeout)
      -- Without -v it does not say why it failed
      return { "collect", "-v", "-p", tostring(pid), "-o", file, "-t", tostring(timeout) }
    end,
    partial = {
      ["Exceeded max node count"] = "incomplete: the heap has more objects than the tool can hold",
    },
  },
}

---@class DotnetCountersCaptureOpts
---@field cmd string executable of the tool
---@field pid integer
---@field name string?
---@field dir string created if missing
---@field timeout integer seconds
---@field on_change fun(c: DotnetCountersCapture) the time elapsed, or the status, changed
---@field on_exit fun(c: DotnetCountersCapture) it ended; its result is in `status`

---@class DotnetCountersCapture
---@field label string
---@field pid integer
---@field name string?
---@field file string
---@field status "running"|"stopping"|"done"|"cancelled"|"failed"
---@field message string? why it failed; when done, what the file lacks
---@field incomplete boolean? done, but the file lacks something
---@field size integer? bytes, once done
---@field timed_out integer? seconds it had been running when it was stopped for taking too long
---@field private tool DotnetCountersTool
---@field private opts DotnetCountersCaptureOpts
---@field private started integer uv.now()
---@field private interrupted integer? uv.now() when it was sent SIGINT
---@field private proc vim.SystemObj
---@field private exited vim.SystemCompleted?
---@field private timer uv.uv_timer_t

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
---@return string
function M.path(dir, name, pid, ext)
  local safe = (name or ""):gsub('[%c%s/\\:*?"<>|]', "_"):gsub("^%.+", "")
  local base = ("%s_%d_%s"):format(safe ~= "" and safe or "process", pid, vim.fn.strftime("%Y%m%d_%H%M%S"))
  local path, n = vim.fs.joinpath(dir, base .. "." .. ext), 1
  while uv.fs_lstat(path) do
    n = n + 1
    path = vim.fs.joinpath(dir, ("%s_%d.%s"):format(base, n, ext))
  end
  return path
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

--- Ask the tool to stop, as Ctrl-C would. The timer kills it if it does not.
---@param c DotnetCountersCapture
local function interrupt(c)
  c.status = "stopping"
  c.interrupted = uv.now()
  kill(c, "sigint")
  c.opts.on_change(c)
end

---@param c DotnetCountersCapture
local function tick(c)
  if not active(c) then
    return
  end
  local now = uv.now()
  if c.interrupted then
    if now - c.interrupted >= M.kill_after * 1000 then
      kill(c, "sigkill")
    end
  elseif now - c.started >= (c.opts.timeout + M.grace) * 1000 then
    c.timed_out = M.elapsed(c)
    interrupt(c)
    return
  end
  c.opts.on_change(c)
end

--- Whether the tool wrote the whole file. If it did not, delete what there is of it.
---@param c DotnetCountersCapture
---@return boolean
local function complete(c)
  local stat = uv.fs_stat(c.file)
  if c.exited and c.exited.code == 0 and (c.exited.signal or 0) == 0 and stat and stat.size > 0 then
    c.size = stat.size
    return true
  end
  os.remove(c.file)
  return false
end

---@param c DotnetCountersCapture
local function finish(c)
  if not active(c) then
    return
  end
  c.timer:stop()
  c.timer:close()
  -- It may have finished just before it was stopped: that file is good
  if complete(c) then
    c.status = "done"
    for text, message in pairs(c.tool.partial or {}) do
      if (c.exited.stdout or ""):find(text, 1, true) then
        c.incomplete, c.message = true, message
      end
    end
  elseif c.timed_out then
    c.status = "failed"
    c.message = ("no result after %d s, stopped. The process may be paused or suspended"):format(c.timed_out)
  elseif c.interrupted then
    c.status = "cancelled"
  else
    c.status = "failed"
    if collector.gone(c.pid) then
      c.message = "the process ended before it was complete"
    elseif c.exited.code == 0 and (c.exited.signal or 0) == 0 then
      c.message = "the tool wrote no file"
    else
      c.message = M.failure(c.exited)
    end
  end
  c.opts.on_change(c)
  c.opts.on_exit(c)
end

--- Start a capture; one at a time for each process.
---@param tool DotnetCountersTool
---@param opts DotnetCountersCaptureOpts
---@return DotnetCountersCapture? capture nil when it could not start
---@return string? err
function M.start(tool, opts)
  if M.running(opts.pid) then
    return nil, "it is already being captured; `:DotnetCounters cancel` stops that"
  end
  -- Throws when it cannot be created
  local created, err = pcall(vim.fn.mkdir, opts.dir, "p")
  if vim.fn.isdirectory(opts.dir) == 0 then
    return nil, ("cannot create %s%s"):format(opts.dir, created and "" or (": " .. tostring(err)))
  end
  ---@type DotnetCountersCapture
  local c = {
    label = tool.label,
    pid = opts.pid,
    name = opts.name,
    file = M.path(opts.dir, opts.name, opts.pid, tool.ext),
    status = "running",
    tool = tool,
    opts = opts,
    started = uv.now(),
  }
  local cmd = vim.list_extend({ opts.cmd }, tool.args(c.pid, c.file, opts.timeout))
  local ok, proc = pcall(vim.system, cmd, { text = true }, function(result)
    c.exited = result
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

--- Whole seconds since a capture started.
---@param c DotnetCountersCapture
---@return integer
function M.elapsed(c)
  return math.floor((uv.now() - c.started) / 1000)
end

--- Forget how the last capture of a process ended; one going on is left alone.
---@param pid integer
function M.forget(pid)
  if not M.running(pid) then
    captures[pid] = nil
  end
end

--- Cancel the capture of a process. It ends once the tool has exited.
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

--- Neovim is exiting: stop every capture, block until they are gone, and leave no partial file.
function M.leave()
  local left = vim.tbl_map(M.running, M.pids())
  if #left == 0 then
    return
  end
  for _, c in ipairs(left) do
    c.timer:stop()
    -- One being stopped already got it
    if not c.interrupted then
      kill(c, "sigint")
    end
  end
  local function all_exited()
    for _, c in ipairs(left) do
      if not c.exited then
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
