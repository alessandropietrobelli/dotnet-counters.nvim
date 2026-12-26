-- Failures that used to go unnoticed (#9), with the real panel and the real windows.

-- A script standing for dotnet-counters
local function script(body)
  local path = vim.fn.tempname()
  vim.fn.writefile(vim.split("#!/bin/sh\n" .. body, "\n"), path)
  vim.fn.setfperm(path, "rwx------")
  return path
end

local modules = { "dap", "dotnet-counters", "dotnet-counters.panel", "dotnet-counters.health" }

local function unload()
  for _, name in ipairs(modules) do
    package.loaded[name] = nil
    package.preload[name] = nil
  end
end

local function fake_dap()
  local dap = { listeners = { before = {}, after = {} } }
  for _, phase in pairs(dap.listeners) do
    for _, event in ipairs({
      "event_process",
      "event_stopped",
      "event_continued",
      "event_terminated",
      "event_exited",
      "disconnect",
    }) do
      phase[event] = {}
    end
  end
  return dap
end

local function wait_gone(pid)
  return vim.wait(2000, function()
    return select(3, vim.uv.kill(pid, 0)) == "ESRCH"
  end)
end

describe("failures", function()
  local dc, notified, searchers
  local real = {}

  before_each(function()
    real = { notify = vim.notify, system = vim.system, select = vim.ui.select, health = vim.health }
    notified = {}
    vim.notify = function(msg)
      table.insert(notified, msg)
    end
    searchers = vim.list_slice(package.loaders)
    unload()
    dc = require("dotnet-counters")
  end)

  after_each(function()
    vim.notify, vim.system, vim.ui.select, vim.health = real.notify, real.system, real.select, real.health
    for i = #package.loaders, 1, -1 do
      if not vim.tbl_contains(searchers, package.loaders[i]) then
        table.remove(package.loaders, i)
      end
    end
    vim.cmd("silent! %bwipeout!")
    vim.cmd("silent! only")
    unload()
  end)

  local function wait_for_message()
    assert.is_true(vim.wait(3000, function()
      return #notified > 0
    end))
    return notified[1]
  end

  describe("attach without a pid", function()
    local function pick(body)
      dc.config.cmd = script(body)
      dc.pick()
      return wait_for_message()
    end

    it("reports why dotnet-counters ps failed", function()
      local msg = pick("echo 'Error: boom' >&2; exit 1")
      assert.are.equal("Could not list the .NET processes: boom", msg)
    end)

    it("reports an error printed with exit code 0", function()
      assert.are.equal("Could not list the .NET processes: boom", pick("echo '[ERROR] boom'"))
    end)

    it("reports a dotnet-counters that cannot be spawned", function()
      vim.system = function()
        error("EACCES: permission denied", 0)
      end
      assert.is_truthy(pick("exit 0"):find("EACCES", 1, true))
    end)

    it("gives up on one that does not answer, and kills it", function()
      local pidfile = vim.fn.tempname()
      dc.ps_timeout = 500
      local msg = pick(("echo $$ > '%s'; exec sleep 5"):format(pidfile))
      assert.is_truthy(msg:find("did not answer in 0.5 s", 1, true))
      assert.is_true(wait_gone(tonumber(vim.fn.readfile(pidfile)[1])))
      vim.wait(100)
      assert.are.equal(1, #notified)
    end)

    it("still lists the processes", function()
      local items
      vim.ui.select = function(list)
        items = list
      end
      dc.config.cmd = script("echo ' 123  App  /bin/App'")
      dc.pick()
      assert.is_true(vim.wait(3000, function()
        return items ~= nil
      end))
      assert.are.same({ { pid = 123, name = "App", path = "/bin/App" } }, items)
    end)
  end)

  describe("the panel", function()
    local function panel_windows()
      return vim.tbl_filter(function(w)
        return vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "dotnet-counters"
      end, vim.api.nvim_list_wins())
    end

    local function only_the_panel()
      vim.api.nvim_set_current_win(panel_windows()[1])
      vim.cmd("only")
    end

    local function assert_gone()
      assert.are.same({}, panel_windows())
      assert.are.equal(1, #vim.api.nvim_list_wins())
      assert.are.equal("", vim.api.nvim_buf_get_name(0))
      assert.is_true(vim.wo.number)
      assert.are.equal("yes", vim.wo.signcolumn)
      assert.is_false(vim.wo.winfixwidth)
      assert.is_false(vim.wo.winfixbuf)
    end

    before_each(function()
      vim.wo.number = true
      vim.wo.signcolumn = "yes"
    end)

    it("is really closed when it is the last window", function()
      dc.open()
      only_the_panel()
      dc.toggle()
      assert_gone()
      dc.toggle()
      assert.are.equal(1, #panel_windows())
    end)

    it("is really closed when the last session ends and it is the last window", function()
      local dap = fake_dap()
      package.loaded["dap"] = dap
      package.loaded["dotnet-counters.collector"] = {
        find_cmd = function()
          return "dotnet-counters"
        end,
        start = function()
          return { stop = function() end }
        end,
        leave = function() end,
      }
      package.loaded["dotnet-counters"] = nil
      dc = require("dotnet-counters")
      dc.setup({})
      local session = { id = 1, config = { type = "coreclr" } }
      dap.listeners.after.event_process["dotnet-counters"](session, { systemProcessId = 100 })
      only_the_panel()
      dap.listeners.before.event_terminated["dotnet-counters"](session)
      package.loaded["dotnet-counters.collector"] = nil
      assert_gone()
    end)

    it("cannot be replaced by :edit", function()
      dc.open()
      vim.api.nvim_set_current_win(panel_windows()[1])
      assert.is_false((pcall(vim.cmd.edit, script("exit 0"))))
      assert.are.equal(1, #panel_windows())
    end)

    it("is not open once :edit! replaced it, and toggling keeps the file", function()
      dc.open()
      local win = panel_windows()[1]
      vim.api.nvim_set_current_win(win)
      vim.cmd("edit! " .. script("exit 0"))
      local file = vim.api.nvim_get_current_buf()
      assert.is_true(vim.wo.number)
      assert.is_false(vim.wo.winfixbuf)
      assert.is_false(vim.wo.winfixwidth)
      dc.toggle()
      assert.are.equal(1, #panel_windows())
      assert.are.equal(file, vim.api.nvim_win_get_buf(win))
      -- The new panel is held in turn, and the file's window left alone
      assert.is_true(vim.wo[panel_windows()[1]].winfixbuf)
      vim.cmd.edit(script("exit 0"))
      assert.are.equal(win, vim.api.nvim_get_current_win())
    end)

    it("leaves its window also to a buffer that another one shows", function()
      local shown = vim.api.nvim_get_current_buf()
      dc.open()
      vim.api.nvim_set_current_win(panel_windows()[1])
      vim.cmd("buffer! " .. shown)
      assert.is_false(vim.wo.winfixbuf)
      assert.is_false(vim.wo.winfixwidth)
    end)

    it("stays held while other windows change buffer", function()
      dc.open()
      vim.cmd.edit(script("exit 0"))
      assert.is_true(vim.wo[panel_windows()[1]].winfixbuf)
      dc.toggle()
      assert.are.same({}, panel_windows())
    end)

    it("closes despite an error in another plugin's WinClosed autocommand", function()
      dc.open()
      local id = vim.api.nvim_create_autocmd("WinClosed", {
        callback = function()
          error("not ours")
        end,
      })
      local ok, err = pcall(dc.close)
      vim.api.nvim_del_autocmd(id)
      assert.is_true(ok, err)
      assert.are.same({}, panel_windows())
      dc.toggle()
      assert.are.equal(1, #panel_windows())
    end)

    it("opens from a 'winfixbuf' window", function()
      vim.wo.winfixbuf = true
      dc.open()
      assert.are.equal(1, #panel_windows())
      vim.wo.winfixbuf = false
    end)
  end)

  describe("loading nvim-dap", function()
    it("is reported once when it fails", function()
      package.preload["dap"] = function()
        error("kaboom")
      end
      dc.hook_dap()
      dc.hook_dap()
      assert.are.equal(1, #notified)
      assert.is_truthy(notified[1]:find("kaboom", 1, true))
      -- The first error is kept: a second require only says there was one
      local _, err = dc.load_dap()
      assert.is_truthy(err:find("kaboom", 1, true))
    end)

    it("does not pass off the second error as the reason", function()
      package.preload["dap"] = function()
        error("kaboom")
      end
      dc.setup({})
      assert.is_false((pcall(require, "dap")))
      assert.are.equal(
        "nvim-dap failed to load, so the panel will not open with debug sessions: "
          .. "it failed when it was first loaded, see `:messages`",
        wait_for_message()
      )
      vim.wait(50)
      assert.are.equal(1, #notified)
    end)

    it("is watched for once, however many times setup() runs", function()
      dc.setup({})
      local count = #package.loaders
      dc.setup({})
      assert.are.equal(count, #package.loaders)
    end)

    it("says nothing when it is not installed", function()
      dc.hook_dap()
      assert.are.same({}, notified)
      assert.is_nil(select(2, dc.load_dap()))
    end)

    it("hooks in when it is first required, without loading it before", function()
      local dap = fake_dap()
      local loads = 0
      package.preload["dap"] = function()
        loads = loads + 1
        return dap
      end
      dc.setup({})
      vim.wait(50)
      assert.are.equal(0, loads)
      require("dap")
      assert.is_true(vim.wait(1000, function()
        return dap.listeners.after.event_process["dotnet-counters"] ~= nil
      end))
    end)

    it("does not keep looking for one that is not installed", function()
      local hooks = 0
      dc.setup({})
      dc.hook_dap = function()
        hooks = hooks + 1
      end
      pcall(require, "dap")
      vim.wait(100)
      assert.are.equal(0, hooks)
    end)
  end)

  it("stops the collectors when Neovim exits, also without setup()", function()
    local calls = {}
    package.loaded["dotnet-counters.collector"] = {
      find_cmd = function()
        return "dotnet-counters"
      end,
      start = function()
        return {
          stop = function()
            table.insert(calls, "stop")
          end,
        }
      end,
      leave = function()
        table.insert(calls, "leave")
      end,
    }
    package.loaded["dotnet-counters"] = nil
    dc = require("dotnet-counters")
    dc.attach(100)
    vim.api.nvim_exec_autocmds("VimLeavePre", {})
    package.loaded["dotnet-counters.collector"] = nil
    assert.are.same({ "stop", "leave" }, calls)
    dc.setup({})
    dc.setup({})
    assert.are.equal(1, #vim.api.nvim_get_autocmds({ group = "dotnet-counters", event = "VimLeavePre" }))
  end)

  it("kills a collector stopped right before Neovim exits", function()
    package.loaded["dotnet-counters.collector"] = nil
    package.loaded["dotnet-counters"] = nil
    dc = require("dotnet-counters")
    require("dotnet-counters.collector").leave_timeout = 200
    local pidfile = vim.fn.tempname()
    -- Ignores SIGINT, also once it is sleep
    dc.config.cmd = script(("trap '' INT\necho $$ > '%s'\nexec sleep 30"):format(pidfile))
    dc.attach(vim.fn.getpid())
    assert.is_true(vim.wait(3000, function()
      return vim.fn.getfsize(pidfile) > 0
    end))
    local pid = tonumber(vim.fn.readfile(pidfile)[1])
    dc.detach()
    vim.wait(100)
    assert.are.equal(0, vim.uv.kill(pid, 0))
    vim.api.nvim_exec_autocmds("VimLeavePre", {})
    assert.is_true(wait_gone(pid))
  end)

  describe("checkhealth", function()
    local function check(body)
      local reports = {}
      vim.health = setmetatable({}, {
        __index = function(_, level)
          return function(msg)
            table.insert(reports, level .. ": " .. msg)
          end
        end,
      })
      dc.config.cmd = script(body)
      require("dotnet-counters.health").check()
      return table.concat(reports, "\n")
    end

    it("reports a failing dotnet-counters --version", function()
      local report = check("echo 'Error: boom' >&2; exit 1")
      assert.is_truthy(report:find("--version` failed: boom", 1, true))
    end)

    it("reports one that does not answer", function()
      vim.system = function()
        return {
          wait = function()
            return { code = 124, signal = 9 }
          end,
        }
      end
      assert.is_truthy(check("exit 0"):find("--version` failed: no answer in 5 s", 1, true))
    end)

    it("reports one that cannot be spawned", function()
      vim.system = function()
        error("EACCES: permission denied", 0)
      end
      assert.is_truthy(check("exit 0"):find("--version` failed: EACCES: permission denied", 1, true))
    end)

    it("reports one that prints nothing", function()
      assert.is_truthy(check("exit 0"):find("--version` failed: it printed nothing", 1, true))
    end)

    it("shows the version of one that works", function()
      assert.is_truthy(check("echo 10.0.1+abc"):find("ok: dotnet-counters 10.0.1 (", 1, true))
    end)

    it("reports an nvim-dap that fails to load", function()
      package.preload["dap"] = function()
        error("kaboom")
      end
      assert.is_truthy(check("echo 1.0"):find("error: nvim-dap failed to load: ", 1, true))
    end)
  end)
end)
