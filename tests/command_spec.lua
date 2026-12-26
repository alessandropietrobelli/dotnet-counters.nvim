-- :DotnetCounters subcommands and their completion, against a fake module.

describe(":DotnetCounters", function()
  local calls, notified
  local real_notify = vim.notify

  before_each(function()
    calls, notified = {}, {}
    local function record(name)
      return function(...)
        table.insert(calls, { name, ... })
      end
    end
    package.loaded["dotnet-counters"] = {
      toggle = record("toggle"),
      attach = record("attach"),
      pick = record("pick"),
      detach = record("detach"),
      detach_all = record("detach_all"),
      next = record("next"),
      reset = record("reset"),
      gcdump = record("gcdump"),
      cancel = record("cancel"),
      trace = record("trace"),
    }
    vim.notify = function(msg)
      table.insert(notified, msg)
    end
    vim.g.loaded_dotnet_counters = nil
    vim.cmd.runtime("plugin/dotnet-counters.lua")
  end)

  after_each(function()
    vim.notify = real_notify
    package.loaded["dotnet-counters"] = nil
  end)

  it("runs the subcommands", function()
    vim.cmd("DotnetCounters detach all")
    vim.cmd("DotnetCounters detach")
    vim.cmd("DotnetCounters next")
    vim.cmd("DotnetCounters prev")
    vim.cmd("DotnetCounters attach 123")
    vim.cmd("DotnetCounters attach")
    vim.cmd("DotnetCounters gcdump")
    vim.cmd("DotnetCounters cancel")
    vim.cmd("DotnetCounters trace")
    vim.cmd("DotnetCounters trace 5")
    vim.cmd("DotnetCounters")
    assert.same({
      { "detach_all" },
      { "detach" },
      { "next", 1 },
      { "next", -1 },
      { "attach", 123 },
      { "pick" },
      { "gcdump" },
      { "cancel" },
      { "trace" },
      { "trace", 5 },
      { "toggle" },
    }, calls)
  end)

  it("rejects arguments it does not know instead of guessing", function()
    vim.cmd("DotnetCounters detach 123")
    vim.cmd("DotnetCounters attach 12a4")
    assert.same({}, calls)
    assert.same({ "Usage: :DotnetCounters detach [all]", "Not a pid: 12a4" }, notified)
  end)

  it("takes nothing but whole seconds for a trace", function()
    for _, args in ipairs({ "x", "1.5", "-1", "0x10", "1e3", "5 6" }) do
      notified = {}
      vim.cmd("DotnetCounters trace " .. args)
      assert.same({ "Usage: :DotnetCounters trace [seconds]" }, notified)
    end
    assert.same({}, calls)
  end)

  it("completes the subcommands, and all after detach", function()
    local subs = vim.fn.getcompletion("DotnetCounters ", "cmdline")
    assert.is_true(vim.tbl_contains(subs, "next") and vim.tbl_contains(subs, "prev"))
    assert.same({ "gcdump" }, vim.fn.getcompletion("DotnetCounters g", "cmdline"))
    assert.same({ "cancel", "close" }, vim.fn.getcompletion("DotnetCounters c", "cmdline"))
    assert.same({ "all" }, vim.fn.getcompletion("DotnetCounters detach ", "cmdline"))
    assert.same({}, vim.fn.getcompletion("DotnetCounters detach all ", "cmdline"))
    assert.same({}, vim.fn.getcompletion("DotnetCounters next ", "cmdline"))
  end)
end)
