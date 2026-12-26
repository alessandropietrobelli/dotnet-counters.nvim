-- GC dumps and traces from the panel (#4), with fake processes, timers and clock: each test decides when the
-- tool exits, and moves the time by hand. The panel is the real one.
local capture = require("dotnet-counters.capture")
local collector = require("dotnet-counters.collector")
local dc = require("dotnet-counters")
local panel = require("dotnet-counters.panel")

local WARNING =
  "Warning: the target runtime does not support non-lossy (Block) buffering, the gcdump may be incomplete.\n"
local LEVELS = vim.log.levels

describe("a capture", function()
  local real, dir, now, procs, timers, notified, gone, spawn_error, waits, sessions
  -- The hooks go in once, at the first setup()
  local listeners = { before = {}, after = {} }
  for _, phase in pairs(listeners) do
    setmetatable(phase, {
      __index = function(t, k)
        t[k] = {}
        return t[k]
      end,
    })
  end

  before_each(function()
    now, procs, timers, notified, waits = 0, {}, {}, {}, {}
    gone, spawn_error, sessions = {}, nil, {}
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir)
    real = {
      system = vim.system,
      schedule = vim.schedule,
      schedule_wrap = vim.schedule_wrap,
      wait = vim.wait,
      notify = vim.notify,
      new_timer = vim.uv.new_timer,
      now = vim.uv.now,
      kill = vim.uv.kill,
      start = collector.start,
      leave = collector.leave,
      executable = vim.fn.executable,
      exepath = vim.fn.exepath,
    }
    vim.schedule = function(fn)
      fn()
    end
    vim.schedule_wrap = function(fn)
      return fn
    end
    vim.notify = function(msg, level)
      table.insert(notified, { msg = msg, level = level })
    end
    vim.uv.now = function()
      return now
    end
    vim.uv.new_timer = function()
      local timer = {}
      function timer.start(_, _, _, fn)
        timer.fn = fn
      end
      function timer.stop()
        timer.fn = nil
      end
      function timer.close() end
      table.insert(timers, timer)
      return timer
    end
    vim.uv.kill = function(pid)
      if gone[pid] then
        return nil, "ESRCH: no such process", "ESRCH"
      end
      return 0
    end
    vim.system = function(cmd, opts, on_exit)
      if spawn_error then
        error(spawn_error, 0)
      end
      local proc = { cmd = cmd, opts = opts, signals = {}, closed = false, file = cmd[vim.fn.index(cmd, "-o") + 2] }
      function proc.print(text)
        opts.stdout(nil, text)
      end
      function proc:kill(signal)
        assert.is_false(self.closed, "signalled after it exited")
        table.insert(self.signals, signal)
      end
      function proc:is_closing()
        return self.closed
      end
      function proc:write(size)
        local fd = assert(io.open(self.file, "w"))
        fd:write(("x"):rep(size))
        fd:close()
      end
      function proc:exit(code, stdout, signal, stderr)
        self.closed = true
        -- With a handler for it, the result has no stdout
        if opts.stdout then
          stdout = nil
        end
        on_exit({ code = code, signal = signal or 0, stdout = stdout, stderr = stderr or WARNING })
      end
      table.insert(procs, proc)
      return proc
    end
    collector.start = function()
      return { stop = function() end }
    end
    -- It waits too, for its own processes
    collector.leave = function() end
    package.loaded["dap"] = {
      listeners = listeners,
      sessions = function()
        return sessions
      end,
    }
    dc.setup({
      cmd = vim.v.progpath,
      capture = { output_dir = dir, gcdump = { cmd = vim.v.progpath }, trace = { cmd = vim.v.progpath } },
    })
    dc.attach(100, "My App")
  end)

  after_each(function()
    for _, proc in ipairs(procs) do
      if not proc.closed then
        proc:exit(255)
      end
    end
    vim.system, vim.schedule, vim.schedule_wrap = real.system, real.schedule, real.schedule_wrap
    vim.wait, vim.notify = real.wait, real.notify
    vim.uv.new_timer, vim.uv.now, vim.uv.kill = real.new_timer, real.now, real.kill
    collector.start, vim.fn.executable, vim.fn.exepath = real.start, real.executable, real.exepath
    collector.leave = real.leave
    dc.detach_all()
    panel.close()
    capture.forget(100)
    capture.forget(200)
    vim.fn.delete(dir, "rf")
  end)

  local function advance(seconds)
    for _ = 1, seconds do
      now = now + 1000
      for _, timer in ipairs(timers) do
        if timer.fn then
          timer.fn()
        end
      end
    end
  end

  local function panel_text()
    return table.concat(vim.api.nvim_buf_get_lines(vim.fn.bufnr("dotnet-counters://panel"), 0, -1, false), "\n")
  end

  local function shows(text)
    assert.is_truthy(panel_text():find(text, 1, true), ("%q not in:\n%s"):format(text, panel_text()))
  end

  local function files()
    return vim.fn.readdir(dir)
  end

  local function last()
    return notified[#notified] or {}
  end

  local function fire(event, session, body)
    for _, phase in ipairs({ "before", "after" }) do
      for _, listener in pairs(listeners[phase][event]) do
        listener(session, body)
      end
    end
  end

  -- A debug session of the process 200, collected and shown
  local function debugged()
    local session = { id = 7, config = { type = "coreclr", program = "/src/Api.dll" } }
    sessions[7] = session
    fire("event_process", session, { systemProcessId = 200 })
    shows("Api · pid 200")
    return session
  end

  it("runs dotnet-gcdump on the process shown and gives the full path", function()
    dc.gcdump()
    local proc = procs[1]
    assert.same({ vim.v.progpath, "collect", "-v", "-p", "100", "-o", proc.file, "-t", "30" }, proc.cmd)
    assert.matches("/My_App_100_%d%d%d%d%d%d%d%d_%d%d%d%d%d%d%.gcdump$", proc.file)
    assert.equals(dir, vim.fs.dirname(proc.file))
    assert.same({}, notified)
    proc:write(2048)
    proc:exit(0, "\tFinished writing 2048 bytes.\n")
    assert.equals(1, #notified)
    assert.equals(("GC dump of My App (pid 100): %s (2.0 KB)"):format(proc.file), last().msg)
    assert.equals(LEVELS.INFO, last().level)
    shows("✓ GC dump 2.0 KB: My_App_100_")
    assert.same({ vim.fs.basename(proc.file) }, files())
  end)

  it("says when the tool left objects out, though it succeeded", function()
    dc.gcdump()
    procs[1]:write(10)
    procs[1]:exit(0, "[WARNING]: Exceeded max node count 10000000. Processed 1/2 nodes\n\tFinished writing 10 bytes.\n")
    assert.matches("%(10 B%), incomplete: the heap has more objects than the tool can hold$", last().msg)
    assert.equals(LEVELS.WARN, last().level)
    shows("▲ GC dump 10 B, incomplete")
    assert.equals(1, #files())
  end)

  it("redraws the panel only for the process shown", function()
    dc.gcdump()
    local timer = timers[#timers]
    dc.attach(200, "Worker")
    local redraws, draw = 0, panel.draw
    panel.draw = function(...)
      redraws = redraws + 1
      return draw(...)
    end
    timer.fn()
    assert.equals(0, redraws)
    dc.show(100)
    redraws = 0
    timer.fn()
    panel.draw = draw
    assert.equals(1, redraws)
  end)

  it("shows the time elapsed, though nothing is collected", function()
    dc.detach()
    dc.gcdump()
    shows("◌ GC dump… 0 s")
    advance(3)
    shows("◌ GC dump… 3 s")
  end)

  it("is taken with D in the panel", function()
    vim.api.nvim_win_call(vim.fn.bufwinid("dotnet-counters://panel"), function()
      vim.cmd("normal D")
    end)
    assert.equals(1, #procs)
  end)

  it("goes to the working directory of the moment by default", function()
    dc.setup({ cmd = vim.v.progpath, capture = { gcdump = { cmd = vim.v.progpath, timeout = 90 } } })
    local cwd = vim.fn.getcwd()
    vim.cmd.cd(dir)
    local expected = vim.fn.getcwd()
    dc.gcdump()
    vim.cmd.cd(cwd)
    assert.equals(expected, vim.fs.dirname(procs[1].file))
    assert.equals("90", procs[1].cmd[#procs[1].cmd])
  end)

  it("expands ~ in the directory", function()
    local home = vim.env.HOME
    vim.env.HOME = dir
    dc.config.capture.output_dir = "~/dumps"
    dc.gcdump()
    vim.env.HOME = home
    assert.equals(vim.uv.fs_realpath(dir) .. "/dumps", vim.uv.fs_realpath(vim.fs.dirname(procs[1].file)))
  end)

  it("creates the directory, or says that it cannot", function()
    dc.config.capture.output_dir = dir .. "/a/b"
    dc.gcdump()
    assert.equals(1, vim.fn.isdirectory(dir .. "/a/b"))
    procs[1]:exit(255)
    vim.fn.writefile({}, dir .. "/file")
    dc.config.capture.output_dir = dir .. "/file/c"
    dc.gcdump()
    assert.equals(1, #procs)
    assert.matches("cannot create .*/file/c", last().msg)
    assert.equals(LEVELS.ERROR, last().level)
  end)

  it("never overwrites a file, and makes the name safe", function()
    local strftime = vim.fn.strftime
    vim.fn.strftime = function()
      return "20261226_120000"
    end
    local paths = {}
    for _, name in ipairs({ "App", "App", "App", "../a/b:c d", "", "..." }) do
      local path = capture.path(dir, name, 1, "gcdump")
      vim.fn.writefile({}, path)
      table.insert(paths, vim.fs.basename(path))
    end
    vim.fn.strftime = strftime
    assert.same({
      "App_1_20261226_120000.gcdump",
      "App_1_20261226_120000_2.gcdump",
      "App_1_20261226_120000_3.gcdump",
      "_a_b_c_d_1_20261226_120000.gcdump",
      "process_1_20261226_120000.gcdump",
      "process_1_20261226_120000_2.gcdump",
    }, paths)
  end)

  describe("that fails", function()
    local function fails(expected, code, stdout, signal)
      dc.gcdump()
      procs[#procs]:write(10)
      procs[#procs]:exit(code, stdout, signal)
      assert.equals("GC dump of My App (pid 100): " .. expected, last().msg)
      assert.equals(LEVELS.ERROR, last().level)
      shows("✗ GC dump failed: " .. expected:sub(1, 15))
      assert.same({}, files())
    end

    it("gives the error of the tool, not its warning", function()
      fails(
        "Process 100 is odd.",
        255,
        "  0.0s: [Error] Exception during gcdump: Microsoft.Diagnostics.NETCore.Client.ServerNotAvailableException: "
          .. "Process 100 is odd.\n   at Microsoft.Foo()\n"
      )
    end)

    it("says that the tool timed out", function()
      fails(
        "timed out after 30 s; a large heap can need a longer timeout",
        255,
        " 30.0s: Timed out after 30 seconds\n[Error] Exception during gcdump: X.YException: no end\n"
      )
    end)

    it("says that no heap data came, whatever the timeout", function()
      fails(
        "the process sent no heap data in 5 s. It may be busy: try again",
        255,
        "  5.1s: Assume no .NET Heap\n\tFailed to collect gcdump. Try running with '-v' for more information.\n"
      )
    end)

    it("gives the exit code or the signal when nothing was printed", function()
      fails("exited with code 3", 3)
      fails("killed by signal 9", 0, "", 9)
    end)

    it("says that the process ended", function()
      gone[100] = true
      fails("the process ended before it was complete", 255, "[Error] Exception during gcdump: X: broken pipe\n")
    end)

    it("does not trust an exit code of 0 without a file", function()
      dc.gcdump()
      procs[1]:exit(0)
      assert.matches("the tool wrote no file", last().msg)
    end)

    it("because it cannot be started leaves nothing going on", function()
      spawn_error = "EACCES: permission denied"
      dc.gcdump()
      assert.matches("EACCES", last().msg)
      spawn_error = nil
      dc.gcdump()
      assert.equals(1, #procs)
    end)
  end)

  it("reads an error on stderr", function()
    assert.equals(
      "You must install .NET to run this application.",
      capture.failure({
        code = 131,
        signal = 0,
        stdout = "",
        stderr = WARNING .. "You must install .NET to run this application.\n",
      })
    )
    assert.equals(
      "no directory",
      capture.failure({ code = 255, signal = 0, stderr = WARNING .. "[ERROR] no directory\n" })
    )
  end)

  it("is cancelled", function()
    dc.gcdump()
    dc.cancel()
    dc.cancel()
    assert.same({ "sigint" }, procs[1].signals)
    shows("◌ GC dump: stopping…")
    procs[1]:write(10)
    procs[1]:exit(255, "Cancelled.\n")
    assert.equals("GC dump of My App (pid 100): cancelled", last().msg)
    assert.equals(LEVELS.INFO, last().level)
    shows("■ GC dump cancelled")
    assert.same({}, files())
    dc.cancel()
    assert.equals("The process shown is not being captured", last().msg)
  end)

  it("is kept if it was complete when it was cancelled", function()
    dc.gcdump()
    dc.cancel()
    procs[1]:write(10)
    procs[1]:exit(0)
    assert.equals(1, #files())
    shows("✓ GC dump 10 B")
  end)

  it("is killed 5 s after it was cancelled, not before", function()
    dc.gcdump()
    dc.cancel()
    advance(4)
    assert.same({ "sigint" }, procs[1].signals)
    advance(1)
    assert.same({ "sigint", "sigkill" }, procs[1].signals)
    procs[1]:exit(0, "", 9)
    shows("■ GC dump cancelled")
  end)

  it("is stopped 15 s after its timeout, then killed", function()
    -- Nothing collected: it would also say that no data has come
    dc.detach()
    dc.gcdump()
    advance(44)
    assert.same({}, procs[1].signals)
    advance(1)
    assert.same({ "sigint" }, procs[1].signals)
    advance(4)
    assert.same({ "sigint" }, procs[1].signals)
    advance(1)
    assert.same({ "sigint", "sigkill" }, procs[1].signals)
    procs[1]:write(10)
    procs[1]:exit(0, "", 9)
    assert.matches("no result after 45 s, stopped%. The process may be paused or suspended$", last().msg)
    assert.equals(LEVELS.ERROR, last().level)
    assert.same({}, files())
    -- Its timer is over
    advance(60)
    assert.equals(1, #notified)
  end)

  it("is one at a time for a process, with several processes at once", function()
    dc.gcdump()
    dc.gcdump()
    assert.equals(1, #procs)
    assert.matches("already being captured", last().msg)
    dc.attach(200, "Worker")
    assert.is_nil(panel_text():find("GC dump", 1, true), "the other process's")
    dc.gcdump()
    assert.equals(2, #procs)
    dc.cancel()
    assert.same({}, procs[1].signals)
    assert.same({ "sigint" }, procs[2].signals)
    procs[2]:exit(255)
    dc.cancel()
    assert.same({}, procs[1].signals, "not the one shown")
    procs[1]:write(10)
    procs[1]:exit(0)
    shows("■ GC dump cancelled")
    dc.show(100)
    shows("✓ GC dump 10 B")
    -- And another one of the same process
    dc.gcdump()
    assert.equals(3, #procs)
  end)

  it("goes on when the process is detached", function()
    dc.gcdump()
    dc.detach_all(true)
    assert.same({}, procs[1].signals)
    procs[1]:write(10)
    procs[1]:exit(0)
    assert.matches("^GC dump of My App %(pid 100%): /", last().msg)
  end)

  it("does not show the result of an earlier process with the same pid", function()
    dc.gcdump()
    procs[1]:exit(255)
    dc.detach()
    dc.attach(200, "Worker")
    dc.attach(100, "Other")
    assert.is_nil(panel_text():find("GC dump", 1, true))
  end)

  it("does not show it either when that process ended and is still listed", function()
    local collected
    collector.start = function(opts)
      collected = opts
      return { stop = function() end }
    end
    dc.attach(200, "Worker")
    dc.gcdump()
    procs[1]:exit(255)
    -- Detached and collected again: the same process
    dc.detach()
    dc.attach(200)
    shows("✗ GC dump failed")
    collected.on_exit()
    shows("✗ GC dump failed")
    dc.attach(200)
    assert.is_nil(panel_text():find("GC dump", 1, true))
  end)

  it("needs a process", function()
    package.loaded["dotnet-counters"] = nil
    local fresh = require("dotnet-counters")
    package.loaded["dotnet-counters"] = dc
    fresh.gcdump()
    fresh.cancel()
    assert.matches("No .NET process is shown", notified[1].msg)
    assert.equals("The process shown is not being captured", notified[2].msg)
    assert.equals(0, #procs)
  end)

  describe("without the tool", function()
    it("says how to install it", function()
      dc.config.capture.gcdump.cmd = nil
      vim.fn.exepath = function()
        return ""
      end
      vim.fn.executable = function()
        return 0
      end
      dc.gcdump()
      assert.equals(0, #procs)
      assert.equals("dotnet-gcdump not found. Install it with `dotnet tool install -g dotnet-gcdump`.", last().msg)
      assert.equals(LEVELS.ERROR, last().level)
    end)

    it("blames the configured path when there is one", function()
      dc.config.capture.gcdump.cmd = "/no/such/gcdump"
      dc.gcdump()
      assert.equals(0, #procs)
      assert.matches("capture.gcdump.cmd is not an executable: /no/such/gcdump", last().msg, 1, true)
    end)

    it("looks for it in PATH, then in ~/.dotnet/tools", function()
      dc.config.capture.gcdump.cmd = nil
      vim.fn.exepath = function(name)
        return name == "dotnet-gcdump" and "/bin/dotnet-gcdump" or ""
      end
      dc.gcdump()
      assert.equals("/bin/dotnet-gcdump", procs[1].cmd[1])
      procs[1]:exit(255)
      local tools = vim.fn.expand("~/.dotnet/tools/dotnet-gcdump")
      vim.fn.exepath = function()
        return ""
      end
      vim.fn.executable = function(path)
        return path == tools and 1 or 0
      end
      dc.gcdump()
      assert.equals(tools, procs[2].cmd[1])
    end)

    -- What :checkhealth says of one of the tools
    local function check(cmd, kind)
      kind = kind or "gcdump"
      local health, reports = vim.health, {}
      vim.health = setmetatable({}, {
        __index = function(_, level)
          return function(msg)
            table.insert(reports, level .. ": " .. msg)
          end
        end,
      })
      dc.config.capture[kind].cmd = cmd
      dc.config.cmd = "/no/such/counters"
      vim.system, vim.schedule, vim.uv.new_timer = real.system, real.schedule, real.new_timer
      local ok, err = pcall(require("dotnet-counters.health").check)
      vim.health = health
      assert.is_true(ok, err)
      local found = vim.tbl_filter(function(r)
        return r:find("dotnet-" .. kind, 1, true) ~= nil or r:find("capture." .. kind, 1, true) ~= nil
      end, reports)
      assert.equals(1, #found)
      return found[1]
    end

    local function tool(name, body)
      local path = dir .. "/" .. name
      vim.fn.writefile({ "#!/bin/sh", body }, path)
      vim.fn.setfperm(path, "rwx------")
      return path
    end

    it("is only information in :checkhealth", function()
      vim.fn.exepath = function()
        return ""
      end
      vim.fn.executable = function()
        return 0
      end
      assert.matches("^info: .*dotnet tool install %-g dotnet%-gcdump", check())
      assert.matches("^info: .*for traces.*install %-g dotnet%-trace", check(nil, "trace"))
    end)

    it("which is not where the config says is a warning in :checkhealth", function()
      assert.equals("warn: capture.gcdump.cmd is not an executable: /no/such/gcdump", check("/no/such/gcdump"))
      assert.equals("warn: capture.trace.cmd is not an executable: /no/such/trace", check("/no/such/trace", "trace"))
    end)

    it("which is there gives its version, or why it cannot, in :checkhealth", function()
      assert.matches("^info: dotnet%-gcdump 10%.0%.1 %(", check(tool("dotnet-gcdump", "echo 10.0.1+abc")))
      assert.matches("^info: dotnet%-trace 11%.0 %(", check(tool("dotnet-trace", "echo 11.0"), "trace"))
      assert.matches(
        "^warn: .*%-%-version` failed: boom$",
        check(tool("dotnet-gcdump", "echo 'Error: boom' >&2; exit 1"))
      )
    end)
  end)

  describe("of a process being debugged", function()
    it("is refused while it is paused", function()
      local session = debugged()
      session.stopped_thread_id = 1
      fire("event_stopped", session)
      dc.gcdump()
      assert.equals(0, #procs)
      assert.matches("Api %(pid 200%) is paused in the debugger", last().msg)
      assert.equals(LEVELS.WARN, last().level)
      -- Also when it is no longer collected
      dc.detach()
      dc.gcdump()
      assert.equals(0, #procs)
      -- Continued: no event nor sample has come yet
      session.stopped_thread_id = nil
      dc.gcdump()
      assert.equals(1, #procs)
    end)

    it("is refused by the status alone when nvim-dap does not know the session", function()
      local session = debugged()
      fire("event_stopped", session)
      sessions[7] = nil
      dc.gcdump()
      assert.equals(0, #procs)
    end)

    it("warns once if it is paused meanwhile, even if not collected", function()
      local session = debugged()
      dc.gcdump()
      dc.detach()
      fire("event_stopped", session)
      fire("event_stopped", session)
      assert.equals(1, #notified)
      assert.matches("Api %(pid 200%) was paused during its GC dump", last().msg)
      assert.equals(LEVELS.WARN, last().level)
      assert.same({}, procs[1].signals)
    end)

    it("goes on after the session, and can still be cancelled", function()
      local session = debugged()
      dc.gcdump()
      fire("event_terminated", session)
      assert.same({}, procs[1].signals)
      assert.is_nil(vim.iter(dc.processes()):find(function(p)
        return p.pid == 200
      end))
      dc.cancel()
      assert.same({ "sigint" }, procs[1].signals)
    end)
  end)

  describe("and the panel", function()
    local function panel_win()
      return vim.fn.bufwinid("dotnet-counters://panel")
    end

    it("closed as the last window go on apart", function()
      vim.api.nvim_set_current_win(panel_win())
      vim.cmd("only")
      dc.gcdump()
      dc.toggle()
      assert.equals(-1, panel_win())
      local buf = vim.api.nvim_get_current_buf()
      advance(3)
      procs[1]:write(10)
      procs[1]:exit(0)
      assert.equals(1, #notified)
      assert.same({ "" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      dc.toggle()
      shows("✓ GC dump 10 B")
    end)

    it("replaced by :edit! leave the file alone", function()
      vim.api.nvim_set_current_win(panel_win())
      local file = dir .. "/file.txt"
      vim.fn.writefile({ "mine" }, file)
      dc.gcdump()
      vim.cmd("edit! " .. file)
      advance(2)
      procs[1]:write(10)
      procs[1]:exit(0)
      assert.same({ "mine" }, vim.api.nvim_buf_get_lines(0, 0, -1, false))
      vim.cmd("bwipeout!")
    end)
  end)

  describe("when Neovim exits", function()
    -- What vim.wait() does while it blocks: the clock moves on and nothing else runs
    local function blocking(during)
      vim.schedule = function() end
      vim.wait = function(ms, cond)
        table.insert(waits, ms)
        if during then
          during(#waits)
        end
        return cond()
      end
    end

    it("is interrupted and waited for, and leaves no file", function()
      dc.gcdump()
      dc.attach(200, "Worker")
      dc.gcdump()
      procs[1]:write(10)
      blocking(function()
        assert.same({ "sigint" }, procs[1].signals)
        assert.same({ "sigint" }, procs[2].signals)
        procs[1]:exit(255)
        procs[2]:exit(255)
      end)
      vim.api.nvim_exec_autocmds("VimLeavePre", { group = "dotnet-counters" })
      assert.same({ 10000 }, waits, "in total, not each")
      assert.same({}, files())
    end)

    it("is killed after 10 s", function()
      dc.gcdump()
      procs[1]:write(10)
      blocking(function(n)
        if n == 2 then
          assert.same({ "sigint", "sigkill" }, procs[1].signals)
          procs[1]:exit(0, "", 9)
        end
      end)
      capture.leave()
      assert.same({ 10000, 1000 }, waits)
      assert.same({}, files())
    end)

    it("does not get a second SIGINT if it was being cancelled", function()
      dc.gcdump()
      dc.cancel()
      blocking(function()
        procs[1]:exit(255)
      end)
      capture.leave()
      assert.same({ "sigint" }, procs[1].signals)
    end)

    it("is interrupted also without setup()", function()
      package.loaded["dotnet-counters"] = nil
      local fresh = require("dotnet-counters")
      package.loaded["dotnet-counters"] = dc
      fresh.config.cmd = vim.v.progpath
      fresh.config.capture.output_dir = dir
      fresh.config.capture.gcdump.cmd = vim.v.progpath
      fresh.attach(200, "Worker")
      fresh.gcdump()
      blocking(function()
        procs[1]:exit(255)
      end)
      vim.api.nvim_exec_autocmds("VimLeavePre", { group = "dotnet-counters" })
      assert.same({ "sigint" }, procs[1].signals)
      assert.same({ 10000 }, waits)
      fresh.detach_all()
    end)

    it("does not wait when there is none", function()
      dc.gcdump()
      procs[1]:exit(255)
      blocking()
      capture.leave()
      assert.same({}, waits)
    end)
  end)

  describe("that is a trace", function()
    -- What dotnet-trace prints, as it comes
    local STARTED = "Trace Duration : 00:00:00:30\n\n"
    local STOPPING = "Stopping the trace. This may take several minutes depending on the application being traced.\n"
    local COMPLETED = "\nTrace completed.\n"
    local CONVERTING = "Processing trace data file 'a' to create a new Speedscope file 'b'.\n"
    local RETRYING = "The runtime version being traced doesn't support the custom rundown feature used by this "
      .. "tracing configuration, retrying with the standard rundown keyword\n"
    local BROKEN = "Detected a potentially broken trace. Continuing with best-efforts to convert the trace\n"

    local function start(seconds)
      -- No data is expected of the process: only what the trace says counts
      dc.detach()
      dc.trace(seconds)
      local proc = procs[#procs]
      if proc then
        proc.print(STARTED)
      end
      return proc
    end

    local function ends(proc, code, signal)
      proc:exit(code or 0, "", signal)
    end

    local function converted(proc)
      return (proc.file:gsub("nettrace$", "speedscope.json"))
    end

    local function convert(proc, size)
      vim.fn.writefile({ ("x"):rep(size - 1) }, converted(proc))
    end

    it("lasts 30 s, shows how far it is, and gives the full path", function()
      local proc = start()
      assert.same({
        vim.v.progpath,
        "collect",
        "-p",
        "100",
        "--duration",
        "00:00:00:30",
        "-o",
        proc.file,
        "--format",
        "NetTrace",
      }, proc.cmd)
      assert.matches("/My_App_100_%d+_%d+%.nettrace$", proc.file)
      shows("◌ Trace… 0 / 30 s")
      advance(12)
      shows("◌ Trace… 12 / 30 s")
      advance(18)
      proc:write(2048)
      proc.print(STOPPING .. COMPLETED)
      ends(proc)
      assert.equals(1, #procs, "a process still there needs no check")
      assert.equals(1, #notified)
      assert.equals(("Trace of My App (pid 100): %s (2.0 KB)"):format(proc.file), last().msg)
      assert.equals(LEVELS.INFO, last().level)
      shows("✓ Trace 2.0 KB: My_App_100_")
    end)

    it("is started with T in the panel, for the time configured", function()
      dc.config.capture.trace.duration = 90061
      vim.api.nvim_win_call(vim.fn.bufwinid("dotnet-counters://panel"), function()
        vim.cmd("normal T")
      end)
      assert.equals("01:01:01:01", procs[1].cmd[6])
    end)

    it("lasts the seconds it is given", function()
      assert.equals("00:00:02:05", start(125).cmd[6])
      shows("0 / 125 s")
    end)

    it("refuses other durations", function()
      for _, seconds in ipairs({ 0, -1, 1.5, 86401, math.huge, 0 / 0, "5" }) do
        notified = {}
        dc.trace(seconds)
        assert.equals(0, #procs)
        assert.equals(1, #notified)
        assert.matches("whole number of seconds from 1 to 86400", last().msg)
        assert.equals(LEVELS.ERROR, last().level)
      end
    end)

    it("keeps its file when it is stopped early, and says so", function()
      local proc = start()
      advance(4)
      dc.cancel()
      assert.same({ "sigint" }, proc.signals)
      shows("◌ Trace: stopping…")
      advance(8)
      proc:write(10)
      proc.print(STOPPING .. COMPLETED)
      ends(proc)
      assert.equals(("Trace of My App (pid 100): %s (10 B), stopped early, after 4 s"):format(proc.file), last().msg)
      assert.equals(LEVELS.INFO, last().level)
      shows("✓ Trace 10 B: ")
      assert.same({ vim.fs.basename(proc.file) }, files())
    end)

    it("is not killed while it is ending, however long that takes", function()
      local proc = start()
      dc.cancel()
      advance(3)
      -- In two pieces, as a pipe may cut it
      proc.print("Stopping ")
      proc.print("the trace. This may take")
      advance(300)
      assert.same({ "sigint" }, proc.signals)
      proc:write(10)
      ends(proc)
      assert.equals(1, #files())
    end)

    it("is neither stopped nor interrupted while it is converted after its time", function()
      dc.config.capture.trace.format = "Speedscope"
      local proc = start(5)
      advance(5)
      proc.print(STOPPING .. COMPLETED .. CONVERTING)
      advance(100)
      shows("◌ Trace: stopping…")
      dc.cancel()
      advance(10)
      assert.same({}, proc.signals)
      proc:write(10)
      convert(proc, 20)
      ends(proc)
      assert.equals(("Trace of My App (pid 100): %s (20 B)"):format(converted(proc)), last().msg)
    end)

    it("is killed 60 s after it was cancelled if it does not react, leaving no file", function()
      local proc = start()
      advance(2)
      dc.cancel()
      -- It prints nothing while the runtime sends the names of the methods
      advance(59)
      assert.same({ "sigint" }, proc.signals)
      advance(1)
      assert.same({ "sigint", "sigkill" }, proc.signals)
      proc:write(10)
      ends(proc, 0, 9)
      assert.matches("cancelled: it had to be killed, so there is no file", last().msg)
      assert.equals(LEVELS.WARN, last().level)
      shows("■ Trace cancelled")
      assert.same({}, files())
    end)

    it("is cancelled if it had not begun", function()
      local proc = start()
      dc.cancel()
      ends(proc, 2)
      assert.equals("Trace of My App (pid 100): cancelled", last().msg)
      assert.equals(LEVELS.INFO, last().level)
      -- So early that SIGINT itself ends the tool: nobody killed it
      proc = start()
      dc.cancel()
      ends(proc, 0, 2)
      assert.equals("Trace of My App (pid 100): cancelled", last().msg)
    end)

    it("says that a second cancel forces it, which loses the file", function()
      local proc = start()
      dc.cancel()
      assert.matches("another `:DotnetCounters cancel` forces it, and loses the file$", last().msg)
      assert.equals(LEVELS.INFO, last().level)
      dc.trace()
      assert.matches("being captured; it is stopping; another `:DotnetCounters cancel` forces it", last().msg, 1, true)
      assert.equals(1, #procs)
      dc.cancel()
      assert.same({ "sigint", "sigkill" }, proc.signals)
      proc:write(10)
      ends(proc, 0, 9)
      assert.equals("Trace of My App (pid 100): cancelled: forced to stop, so there is no file", last().msg)
      assert.equals(LEVELS.WARN, last().level)
      assert.same({}, files())
    end)

    it("can be forced also when it hangs while it is ending by itself", function()
      local proc = start(5)
      advance(5)
      proc.print(STOPPING)
      advance(300)
      assert.same({}, proc.signals)
      dc.cancel()
      assert.same({}, proc.signals)
      dc.cancel()
      assert.same({ "sigkill" }, proc.signals)
      ends(proc, 0, 9)
      shows("■ Trace cancelled")
    end)

    it("says that it removed the file of a tool that failed", function()
      local proc = start()
      proc:write(10)
      proc:exit(2, "", 0, "[ERROR] System.IO.IOException: No space left on device\n")
      assert.matches("No space left on device; its file, incomplete, was removed$", last().msg)
      assert.equals(LEVELS.ERROR, last().level)
      proc = start()
      dc.cancel()
      proc:write(10)
      proc:exit(2, "", 0, "[ERROR] System.IO.IOException: No space left on device\n")
      assert.matches("cancelled: No space left on device; its file, incomplete, was removed$", last().msg)
      assert.equals(LEVELS.WARN, last().level)
      assert.same({}, files())
    end)

    it("does not take a retry for the reason it failed", function()
      local proc = start()
      proc:exit(0, "", 9, RETRYING)
      assert.matches("%(pid 100%): killed by signal 9$", last().msg)
    end)

    it("is stopped 60 s after its time, then killed", function()
      local proc = start(10)
      advance(69)
      assert.same({}, proc.signals)
      advance(1)
      assert.same({ "sigint" }, proc.signals)
      advance(59)
      assert.same({ "sigint" }, proc.signals)
      advance(1)
      assert.same({ "sigint", "sigkill" }, proc.signals)
      proc:write(10)
      ends(proc, 0, 9)
      assert.matches(
        "no result after 70 s, stopped and its file removed%. The process may be paused or suspended$",
        last().msg
      )
      assert.equals(LEVELS.ERROR, last().level)
      assert.same({}, files())
    end)

    it("is good, and not called stopped early, if it completes once stopped after its time", function()
      local proc = start(10)
      advance(70)
      proc:write(10)
      proc.print(STOPPING .. COMPLETED)
      ends(proc)
      assert.matches("%(10 B%)$", last().msg)
    end)

    it("gives only the first line of an error, without its type", function()
      local proc = start()
      proc:exit(
        2,
        "",
        0,
        "[ERROR] System.ArgumentException: Process with an Id of 100 is not running.\n   at System.Foo()\n   at X()\n"
      )
      assert.equals("Trace of My App (pid 100): Process with an Id of 100 is not running.", last().msg)
      shows("✗ Trace failed: Process with")
    end)

    describe("of a process that ends", function()
      local function check_of(proc)
        local check = procs[#procs]
        assert.same({ vim.v.progpath, "report", proc.file, "topN" }, check.cmd)
        vim.fn.writefile({ "index" }, proc.file .. ".etlx")
        shows("◌ Trace: stopping…")
        return check
      end

      local function ended(after)
        local proc = start()
        advance(after)
        gone[100] = true
        proc:write(10)
        proc.print(COMPLETED)
        ends(proc)
        return proc, check_of(proc)
      end

      it("is good if it can be read", function()
        local proc, check = ended(4)
        -- The time it took to check does not count
        now = now + 9000
        check:exit(0)
        assert.equals(
          ("Trace of My App (pid 100): %s (10 B), the process ended after 4 s"):format(proc.file),
          last().msg
        )
        assert.equals(LEVELS.INFO, last().level)
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)

      it("is incomplete if it cannot", function()
        local proc, check = ended(4)
        check:exit(1, "", 0, "[ERROR] System.FormatException: Read past end of stream.\n   at X()\n")
        assert.matches(
          "(10 B), incomplete, not every tool can open it (the process ended after 4 s)",
          last().msg,
          1,
          true
        )
        assert.equals(LEVELS.WARN, last().level)
        shows("▲ Trace 10 B, incomplete")
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)

      it("may be incomplete if that cannot be told", function()
        local _, check = ended(4)
        assert.equals(60000, check.opts.timeout)
        check:exit(124, "", 15)
        assert.matches(
          "it may be incomplete (the process ended after 4 s; it could not be checked: not read after 60 s)",
          last().msg,
          1,
          true
        )
        assert.equals(LEVELS.WARN, last().level)
        _, check = ended(4)
        check:exit(1, "", 0, "[ERROR] System.IO.IOException: No space left on device\n   at X()\n")
        assert.matches("it could not be checked: No space left on device)", last().msg, 1, true)
        _, check = ended(4)
        check:exit(0, "", 9)
        assert.matches("it could not be checked: killed by signal 9)", last().msg, 1, true)
        dc.trace()
        procs[#procs]:write(10)
        spawn_error = "EMFILE"
        ends(procs[#procs])
        assert.matches("it could not be checked: EMFILE)", last().msg, 1, true)
      end)

      it("is kept, though the tool fails, if it ends while the trace is stopping", function()
        local proc = start()
        advance(4)
        dc.cancel()
        advance(2)
        gone[100] = true
        proc:write(10)
        proc:exit(1, "", 0, "[ERROR] Could not send Stop command. The target process may have exited.\n")
        local check = check_of(proc)
        check:exit(1, "", 0, "[ERROR] System.FormatException: Read past end of stream.\n")
        assert.matches("(10 B), incomplete, not every tool can open it", last().msg, 1, true)
        assert.same({ vim.fs.basename(proc.file) }, files())
        -- That it can be read does not tell that it is whole
        proc = start()
        proc:write(10)
        proc:exit(1, "", 0, "[ERROR] X\n")
        check_of(proc):exit(0)
        assert.matches("(10 B), it may be incomplete (the process ended after 0 s)", last().msg, 1, true)
      end)

      it("fails if there is nothing in the file", function()
        local proc = start()
        gone[100] = true
        proc:exit(1, "", 0, "[ERROR] X\n")
        assert.matches("the process ended before it was complete$", last().msg)
        assert.equals(1, #procs)
      end)

      it("after its time, unseen by the tool, is checked though it is a zombie", function()
        local proc = start(5)
        advance(6)
        proc:write(10)
        proc.print(COMPLETED)
        ends(proc)
        check_of(proc):exit(0)
        assert.matches("the process ended after 6 s", last().msg)
      end)

      it("is checked also if the process is a zombie, or ended at the very end", function()
        local proc = start()
        advance(4)
        proc:write(10)
        proc.print(COMPLETED)
        ends(proc)
        check_of(proc):exit(0)
        assert.matches("the process ended after 4 s", last().msg)
        proc = start()
        advance(30)
        gone[100] = true
        proc:write(10)
        proc.print(STOPPING .. COMPLETED)
        ends(proc)
        check_of(proc):exit(0)
        assert.matches("%(10 B%)$", last().msg)
      end)

      it("is incomplete when its conversion says so", function()
        dc.config.capture.trace.format = "Speedscope"
        local proc = start()
        advance(4)
        gone[100] = true
        proc:write(10)
        convert(proc, 20)
        proc.print(COMPLETED .. CONVERTING .. BROKEN .. "Conversion complete\n")
        ends(proc)
        check_of(proc):exit(0)
        assert.matches("speedscope.json (20 B), incomplete", last().msg, 1, true)
        assert.equals(2, #files())
      end)

      it("still counts as going on while it is checked", function()
        local proc, check = ended(30)
        dc.trace()
        assert.matches("already being captured", last().msg)
        dc.cancel()
        assert.matches("another `:DotnetCounters cancel` forces it, and keeps the trace as it is", last().msg, 1, true)
        assert.same({}, proc.signals)
        assert.same({}, check.signals)
        check:exit(0)
        assert.matches("the process ended after 30 s$", last().msg)
      end)

      it("is kept, unchecked, when a second cancel forces it", function()
        local proc, check = ended(4)
        dc.cancel()
        dc.cancel()
        assert.same({ "sigkill" }, check.signals)
        vim.fn.writefile({ "half" }, proc.file .. ".etlx.new")
        check:exit(0, "", 9)
        assert.matches("it may be incomplete (the process ended after 4 s)", last().msg, 1, true)
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)
    end)

    describe("in the Speedscope format", function()
      before_each(function()
        dc.config.capture.trace.format = "Speedscope"
      end)

      it("gives the converted file, and keeps the other", function()
        local proc = start()
        assert.equals("Speedscope", proc.cmd[#proc.cmd])
        advance(30)
        proc:write(10)
        convert(proc, 20)
        proc.print(STOPPING .. COMPLETED .. CONVERTING .. "Conversion complete\n")
        ends(proc)
        assert.equals(("Trace of My App (pid 100): %s (20 B)"):format(converted(proc)), last().msg)
        assert.equals(2, #files())
      end)

      it("keeps the trace when the conversion fails", function()
        local proc = start()
        advance(30)
        proc:write(10)
        convert(proc, 20)
        proc.print(STOPPING .. COMPLETED .. CONVERTING)
        proc:exit(1, "", 0, "[ERROR] System.IO.IOException: disk full\n   at X()\n")
        assert.equals(
          ("Trace of My App (pid 100): %s (10 B), not converted to Speedscope: disk full"):format(proc.file),
          last().msg
        )
        assert.equals(LEVELS.WARN, last().level)
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)

      it("does not take half a conversion for a good one, though the tool exits with 0", function()
        local proc = start()
        advance(30)
        proc:write(10)
        convert(proc, 5)
        vim.fn.writefile({ "index" }, proc.file .. ".etlx")
        vim.fn.writefile({ "index" }, proc.file .. ".etlx.new")
        proc.print(STOPPING .. COMPLETED .. CONVERTING .. "Conversion complete\n")
        proc:exit(0, "", 0, RETRYING .. "System.IO.IOException: No space left on device : '/x'\n   at X()\n")
        assert.equals(
          ("Trace of My App (pid 100): %s (10 B), not converted to Speedscope: No space left on device : '/x'"):format(
            proc.file
          ),
          last().msg
        )
        assert.equals(LEVELS.WARN, last().level)
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)

      it("says when there is no converted file, and no reason either", function()
        local proc = start()
        proc:write(10)
        proc.print(STOPPING .. COMPLETED .. CONVERTING)
        proc:exit(0, "", 0, RETRYING)
        assert.matches("not converted to Speedscope: the tool wrote no such file$", last().msg)
      end)

      it("keeps the trace when a second cancel forces the conversion", function()
        local proc = start()
        advance(30)
        proc:write(10)
        proc.print(STOPPING .. COMPLETED .. CONVERTING)
        dc.cancel()
        assert.same({}, proc.signals)
        assert.matches("another `:DotnetCounters cancel` forces it, and keeps the trace", last().msg, 1, true)
        dc.cancel()
        assert.same({ "sigkill" }, proc.signals)
        convert(proc, 5)
        ends(proc, 0, 9)
        assert.matches("(10 B), not converted to Speedscope: it was forced to stop", last().msg, 1, true)
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)

      it("does not blame the process, still there, for a broken trace", function()
        local proc = start()
        advance(30)
        proc:write(10)
        convert(proc, 20)
        proc.print(STOPPING .. COMPLETED .. CONVERTING .. BROKEN)
        ends(proc)
        assert.matches("%(20 B%), incomplete, not every tool can open it$", last().msg)
      end)

      it("does not overwrite a converted file whose trace was deleted", function()
        local strftime = vim.fn.strftime
        vim.fn.strftime = function()
          return "20261226_120000"
        end
        vim.fn.writefile({}, dir .. "/App_1_20261226_120000.speedscope.json")
        local file, second = capture.path(dir, "App", 1, "nettrace", "speedscope.json")
        vim.fn.strftime = strftime
        assert.equals(dir .. "/App_1_20261226_120000_2.nettrace", file)
        assert.equals(dir .. "/App_1_20261226_120000_2.speedscope.json", second)
      end)
    end)

    it("is one capture at a time with GC dumps, and says that stopping keeps it", function()
      start()
      dc.gcdump()
      assert.equals(1, #procs)
      assert.matches("`:DotnetCounters cancel` ends that trace now, and keeps its file", last().msg, 1, true)
    end)

    it("is refused while the process is paused, and warns when it pauses", function()
      local session = debugged()
      dc.trace()
      assert.equals(1, #procs)
      session.stopped_thread_id = 1
      fire("event_stopped", session)
      assert.matches("was paused during its trace, which", last().msg)
      ends(procs[1], 2)
      dc.trace()
      assert.equals(1, #procs)
      assert.matches("continue it, then take the trace", last().msg)
    end)

    it("needs dotnet-trace", function()
      dc.config.capture.trace.cmd = "/no/such/trace"
      dc.trace()
      assert.matches("capture.trace.cmd is not an executable: /no/such/trace", last().msg, 1, true)
      dc.config.capture.trace.cmd = nil
      vim.fn.exepath = function()
        return ""
      end
      vim.fn.executable = function()
        return 0
      end
      dc.trace()
      assert.equals("dotnet-trace not found. Install it with `dotnet tool install -g dotnet-trace`.", last().msg)
      assert.equals(0, #procs)
    end)

    describe("when Neovim exits", function()
      local function leave(during)
        vim.schedule = function() end
        vim.wait = function(ms, cond)
          table.insert(waits, ms)
          during(#waits)
          return cond()
        end
        vim.api.nvim_exec_autocmds("VimLeavePre", { group = "dotnet-counters" })
      end

      it("is stopped and kept if it completes in time, sharing the 10 s with the others", function()
        dc.trace()
        dc.attach(200, "Worker")
        dc.gcdump()
        leave(function()
          assert.same({ "sigint" }, procs[1].signals)
          assert.same({ "sigint" }, procs[2].signals)
          procs[1]:write(10)
          procs[1].print(STOPPING .. COMPLETED)
          procs[1]:exit(0)
          procs[2]:write(10)
          procs[2]:exit(255)
        end)
        assert.same({ 10000 }, waits)
        assert.same({ vim.fs.basename(procs[1].file) }, files())
      end)

      it("is killed and removed if it does not", function()
        local proc = start()
        leave(function(n)
          if n == 2 then
            assert.same({ "sigint", "sigkill" }, proc.signals)
            proc:write(10)
            ends(proc, 0, 9)
          end
        end)
        assert.same({ 10000, 1000 }, waits)
        assert.same({}, files())
      end)

      it("is kept without the half of its conversion", function()
        dc.config.capture.trace.format = "Speedscope"
        local proc = start()
        proc:write(10)
        proc.print(STOPPING .. COMPLETED .. CONVERTING)
        leave(function(n)
          if n == 2 then
            -- Ending already: it needed no SIGINT
            assert.same({ "sigkill" }, proc.signals)
            convert(proc, 20)
            vim.fn.writefile({ "index" }, proc.file .. ".etlx")
            ends(proc, 0, 9)
          end
        end)
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)

      it("does not wait for its check, and leaves no index", function()
        local proc = start()
        advance(4)
        proc:write(10)
        ends(proc)
        vim.fn.writefile({ "index" }, proc.file .. ".etlx")
        leave(function(n)
          assert.equals("sigkill", procs[2].signals[1])
          -- Slow to die: waited for, or it would write the index after this
          if n == 2 then
            vim.fn.writefile({ "half" }, proc.file .. ".etlx.new")
            procs[2]:exit(0, "", 9)
          end
        end)
        assert.same({ 10000, 1000 }, waits)
        assert.same({ vim.fs.basename(proc.file) }, files())
      end)
    end)
  end)
end)
