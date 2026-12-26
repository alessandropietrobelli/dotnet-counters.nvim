-- How a collector is rotated, stopped and ended (#9), with fake processes and timers: each test
-- decides when a process exits, and fires the timers by hand.
local collector = require("dotnet-counters.collector")

local PID = 4242
local TAKEN = "Error: Another metrics collection session is already in progress for the target process.\n"

local function event(value)
  return ('{ "timestamp": "2026-12-26T10:00:00", "provider": "System.Runtime", "name": "x", "value": %d },'):format(
    value
  )
end

describe("collector", function()
  local real = {}
  -- Processes spawned, timers pending, values and exits passed on, in order
  local procs, timers, values, finals, exits
  local target_gone, kill_error, spawn_error, c

  local function append(proc, text)
    local fd = assert(io.open(proc.file, "a"))
    fd:write(text)
    fd:close()
  end

  local function exists(proc)
    return vim.uv.fs_stat(proc.file) ~= nil
  end

  -- Fire the timers pending now, not those they start
  local function fire()
    local due = timers
    timers = {}
    for _, timer in ipairs(due) do
      timer.fn()
    end
    return vim.tbl_map(function(timer)
      return timer.ms
    end, due)
  end

  before_each(function()
    procs, timers, values, finals, exits = {}, {}, {}, {}, {}
    target_gone, kill_error, spawn_error = false, nil, nil
    real = {
      system = vim.system,
      defer_fn = vim.defer_fn,
      schedule = vim.schedule,
      new_timer = vim.uv.new_timer,
      kill = vim.uv.kill,
    }
    vim.schedule = function(fn)
      fn()
    end
    vim.defer_fn = function(fn, ms)
      table.insert(timers, { fn = fn, ms = ms })
    end
    vim.uv.new_timer = function()
      return { start = function() end, stop = function() end, close = function() end }
    end
    vim.uv.kill = function(pid, signal)
      assert.are.same({ PID, 0 }, { pid, signal })
      if target_gone then
        return nil, "ESRCH: no such process", "ESRCH"
      elseif kill_error then
        return nil, kill_error, kill_error
      end
      return 0
    end
    vim.system = function(cmd, opts, on_exit)
      if spawn_error then
        error(spawn_error, 0)
      end
      local proc = { signals = {}, closed = false, file = cmd[vim.fn.index(cmd, "--output") + 2] }
      function proc:kill(signal)
        assert.is_false(self.closed, "signalled after it exited")
        table.insert(self.signals, signal)
      end
      function proc:is_closing()
        return self.closed
      end
      -- What the test calls to make it exit
      function proc:exit(code, signal, output)
        self.closed = true
        if output then
          opts.stdout(nil, output)
        end
        on_exit({ code = code, signal = signal })
      end
      table.insert(procs, proc)
      return proc
    end
    c = collector.start({
      cmd = "dotnet-counters",
      pid = PID,
      counters = "System.Runtime",
      refresh_interval = 1,
      max_file_size = 150,
      on_events = function(events, final)
        for _, e in ipairs(events) do
          table.insert(values, e.value)
          table.insert(finals, final)
        end
      end,
      on_exit = function(err)
        table.insert(exits, err or "ended")
      end,
    })
  end)

  after_each(function()
    vim.system, vim.defer_fn, vim.schedule = real.system, real.defer_fn, real.schedule
    vim.uv.new_timer, vim.uv.kill = real.new_timer, real.kill
    for _, proc in ipairs(procs) do
      proc.closed = true
    end
    collector.leave()
  end)

  -- Two events are more than max_file_size
  local function rotate()
    append(procs[#procs], event(1) .. event(2))
    c:poll()
    assert.are.same({ "sigint" }, procs[#procs].signals)
  end

  it("starts over on a new file past max_file_size", function()
    rotate()
    assert.are.equal(1, #procs, "not before the old one has exited")
    procs[1]:exit(0, 2)
    assert.are.equal(2, #procs)
    assert.is_false(exists(procs[1]))
    append(procs[2], event(3))
    c:poll()
    assert.are.same({ 1, 2, 3 }, values)
    assert.are.same({}, exits)
  end)

  it("kills a process that does not exit when it is rotated, and starts another", function()
    rotate()
    assert.are.same({ 5000 }, fire())
    assert.are.same({ "sigint", "sigkill" }, procs[1].signals)
    procs[1]:exit(0, 9)
    assert.are.equal(2, #procs)
    -- The timer of the second step is still pending: it is about the old process
    fire()
    assert.are.same({}, procs[2].signals)
    assert.are.same({}, exits)
    append(procs[2], event(3))
    c:poll()
    assert.are.same({ 1, 2, 3 }, values)
  end)

  it("leaves the new process alone when the timer of a rotation that worked fires", function()
    rotate()
    procs[1]:exit(0, 2)
    rotate()
    -- Two pending: the first rotation's, and that of the one still going on
    table.remove(timers, 2)
    fire()
    assert.are.same({ "sigint" }, procs[2].signals)
    assert.are.same({}, timers)
  end)

  it("reports a process that is still there after it was killed", function()
    rotate()
    fire()
    append(procs[1], event(3))
    assert.are.same({ 5000 }, fire())
    assert.are.same({ "dotnet-counters did not exit when it was restarted" }, exits)
    assert.are.same({ 1, 2, 3 }, values)
    assert.is_false(exists(procs[1]))
    -- It exits after all: nothing starts again, and what it wrote is not left behind
    append(procs[1], event(4))
    procs[1]:exit(0, 9)
    assert.are.equal(1, #procs)
    assert.are.equal(1, #exits)
    assert.are.same({ 1, 2, 3 }, values)
    assert.is_false(exists(procs[1]))
  end)

  it("reports that it could not be started again", function()
    rotate()
    spawn_error = "ENOENT: no such file or directory"
    procs[1]:exit(0, 2)
    assert.are.same({ "could not restart dotnet-counters: ENOENT: no such file or directory" }, exits)
    c:poll()
    c:stop()
    assert.are.equal(1, #exits)
  end)

  it("just ends when the target process is gone at a rotation", function()
    rotate()
    target_gone = true
    procs[1]:exit(1, 0, "Error: something about a closed pipe\n")
    assert.are.equal(1, #procs)
    assert.are.same({ "ended" }, exits)
  end)

  it("just ends when the target process goes while the new one starts", function()
    rotate()
    procs[1]:exit(0, 2)
    target_gone = true
    procs[2]:exit(1, 0, "Error: Process 4242 is not running.\n")
    assert.are.same({ "ended" }, exits)
  end)

  it("still reports a first process that fails because the target is not there", function()
    target_gone = true
    procs[1]:exit(1, 0, "Error: Process 4242 is not running.\n")
    assert.are.same({ "Process 4242 is not running." }, exits)
  end)

  it("tries again while the runtime still holds the session of the old process", function()
    rotate()
    procs[1]:exit(0, 2)
    procs[2]:exit(0, 0, TAKEN)
    assert.are.same({}, exits)
    -- The rotation's timer, and the delay before the next attempt
    assert.are.same({ 5000, 500 }, fire())
    assert.are.equal(3, #procs)
    append(procs[3], event(3))
    c:poll()
    assert.are.same({ 1, 2, 3 }, values)
    assert.are.same({}, exits)
  end)

  it("knows the older words for a session that is taken", function()
    rotate()
    procs[1]:exit(0, 2)
    procs[2]:exit(1, 0, "Error: Concurrent sessions are not supported.\n")
    fire()
    assert.are.equal(3, #procs)
    assert.are.same({}, exits)
  end)

  it("reports the failure of a new process that had sent data", function()
    rotate()
    procs[1]:exit(0, 2)
    append(procs[2], event(3))
    procs[2]:exit(0, 0, TAKEN)
    assert.are.same({ "Another metrics collection session is already in progress for the target process." }, exits)
    assert.are.equal(2, #procs)
  end)

  it("reports that failure also when the target process is gone", function()
    rotate()
    procs[1]:exit(0, 2)
    append(procs[2], event(3))
    target_gone = true
    procs[2]:exit(1, 0, "Error: boom\n")
    assert.are.same({ "boom" }, exits)
  end)

  it("starts again for a process it may not signal", function()
    rotate()
    kill_error = "EPERM"
    procs[1]:exit(0, 2)
    assert.are.equal(2, #procs)
    assert.are.same({}, exits)
  end)

  it("does not signal a process that has exited but was not heard of yet", function()
    append(procs[1], event(1) .. event(2))
    procs[1].closed = true
    c:poll()
    fire()
    assert.are.same({}, procs[1].signals)
    procs[1]:exit(0, 0)
    assert.are.equal(2, #procs)
  end)

  it("gives up when the session stays taken", function()
    rotate()
    procs[1]:exit(0, 2)
    for _ = 1, collector.max_retries do
      procs[#procs]:exit(0, 0, TAKEN)
      fire()
    end
    assert.are.equal(2 + collector.max_retries, #procs)
    assert.are.same({}, exits)
    procs[#procs]:exit(0, 0, TAKEN)
    assert.are.same({ "Another metrics collection session is already in progress for the target process." }, exits)
  end)

  it("does not try again once stopped", function()
    rotate()
    procs[1]:exit(0, 2)
    procs[2]:exit(0, 0, TAKEN)
    c:stop()
    fire()
    assert.are.equal(2, #procs)
    assert.are.same({}, exits)
  end)

  it("does not start again when stopped during a rotation", function()
    rotate()
    c:stop()
    assert.are.same({ "sigint" }, procs[1].signals, "it already got it")
    -- The rotation's timer does nothing; stop's own kills it
    assert.are.same({ 5000, 3000 }, fire())
    assert.are.same({ "sigint", "sigkill" }, procs[1].signals)
    assert.are.same({}, timers)
    procs[1]:exit(0, 9)
    assert.are.equal(1, #procs)
    assert.are.same({}, exits)
    assert.is_false(exists(procs[1]))
  end)

  it("stops after the first kill of a rotation without reporting a failure", function()
    rotate()
    fire()
    c:stop()
    fire()
    assert.are.same({}, exits)
  end)

  describe("when Neovim exits", function()
    local real_wait, waits

    before_each(function()
      real_wait, waits = vim.wait, {}
    end)

    after_each(function()
      vim.wait = real_wait
    end)

    -- Leave while `during` happens
    local function leave(during)
      vim.wait = function(ms, done, _, fast_only)
        assert.is_true(fast_only, "no scheduled function may start another one")
        table.insert(waits, ms)
        during()
        return done()
      end
      collector.leave()
    end

    it("waits for a process being rotated", function()
      rotate()
      c:stop()
      leave(function()
        procs[1].closed = true
      end)
      assert.are.same({ 2000 }, waits)
      assert.are.same({ "sigint" }, procs[1].signals)
      assert.is_false(exists(procs[1]))
      procs[1]:exit(0, 2)
      assert.are.equal(1, #procs)
      assert.are.same({}, exits)
    end)

    it("kills those still there after one wait for all", function()
      local other = collector.start({
        cmd = "dotnet-counters",
        pid = PID,
        counters = "System.Runtime",
        refresh_interval = 1,
        max_file_size = 150,
        on_events = function() end,
        on_exit = function() end,
      })
      append(procs[1], event(1))
      append(procs[2], event(2))
      c:stop()
      other:stop()
      leave(function()
        procs[2].closed = true
      end)
      assert.are.same({ 2000 }, waits)
      assert.are.same({ "sigint", "sigkill" }, procs[1].signals)
      assert.are.same({ "sigint" }, procs[2].signals)
      assert.is_false(exists(procs[1]))
      assert.is_false(exists(procs[2]))
    end)

    it("does not wait for one that has exited", function()
      c:stop()
      procs[1]:exit(0, 0)
      procs[1].closed = false
      leave(function() end)
      assert.are.same({ "sigint" }, procs[1].signals)
    end)
  end)

  it("reads the last samples when the process ends, without rotating", function()
    append(procs[1], event(1) .. event(2) .. event(3))
    procs[1]:exit(0, 0)
    assert.are.same({ 1, 2, 3 }, values)
    assert.are.same({ true, true, true }, finals)
    assert.are.same({}, procs[1].signals)
    assert.are.equal(1, #procs)
    assert.are.same({ "ended" }, exits)
    assert.is_false(exists(procs[1]))
  end)

  it("reads the last samples of the process being rotated", function()
    rotate()
    append(procs[1], event(3))
    c:poll()
    assert.are.same({ 1, 2 }, values, "left for when it exits")
    procs[1]:exit(0, 2)
    assert.are.same({ 1, 2, 3 }, values)
    assert.are.same({ false, false, true }, finals)
  end)

  it("passes on the last samples after stop, once the process exits", function()
    append(procs[1], event(1))
    c:stop()
    assert.are.same({ "sigint" }, procs[1].signals)
    append(procs[1], event(2))
    procs[1]:exit(0, 0)
    assert.are.same({ 1, 2 }, values)
    assert.are.same({ true, true }, finals)
    assert.are.same({}, exits)
    assert.is_false(exists(procs[1]))
  end)
end)
