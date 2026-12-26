-- setup(): defaults kept by a partial config, bad values replaced, options reaching the panel.
local dc = require("dotnet-counters")
local panel = require("dotnet-counters.panel")

describe("setup", function()
  local notify, draw, open, messages, drawn

  before_each(function()
    notify, draw, open = vim.notify, panel.draw, panel.open
    messages, drawn = {}, nil
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.notify = function(msg)
      table.insert(messages, msg)
    end
    panel.open = function() end
    panel.draw = function(state, _, opts)
      drawn = { state = state, opts = opts }
    end
  end)

  after_each(function()
    vim.notify, panel.draw, panel.open = notify, draw, open
    dc.setup({})
  end)

  it("keeps the defaults a partial config leaves out", function()
    dc.setup({ custom = { graphs = { "orders.processed" } } })
    assert.equals(5, dc.config.custom.max_tag_sets)
    assert.same({ "orders.processed" }, dc.config.custom.graphs)
  end)

  it("passes the custom options to the panel and the metrics", function()
    dc.setup({ custom = { max_tag_sets = 2, graphs = { "orders.processed" } } })
    dc.open()
    assert.same({ "orders.processed" }, drawn.opts.custom_graphs)
    assert.equals(2, drawn.state.max_tag_sets)
  end)

  it("says when a custom option is wrong, and uses the default", function()
    dc.setup({ custom = { max_tag_sets = 0, graphs = "orders.processed" } })
    assert.equals(5, dc.config.custom.max_tag_sets)
    assert.same({}, dc.config.custom.graphs)
    assert.equals(1, #messages)
    assert.matches("custom", messages[1])
  end)

  local trace = { duration = 30, format = "NetTrace" }

  it("keeps the defaults of a partial capture config", function()
    dc.setup({ capture = { output_dir = "~/dumps", gcdump = { timeout = 60 } } })
    assert.same({ output_dir = "~/dumps", gcdump = { timeout = 60 }, trace = trace }, dc.config.capture)
    dc.setup({ capture = { gcdump = { cmd = "/x/dotnet-gcdump" } } })
    assert.same({ gcdump = { cmd = "/x/dotnet-gcdump", timeout = 30 }, trace = trace }, dc.config.capture)
    assert.same({}, messages)
  end)

  it("says which capture options are wrong, and uses their defaults", function()
    dc.setup({ capture = { output_dir = 3, gcdump = { cmd = "", timeout = 1.5 } } })
    assert.same({ gcdump = { timeout = 30 }, trace = trace }, dc.config.capture)
    assert.equals(3, #messages)
    assert.matches("capture.output_dir", messages[1], 1, true)
    assert.matches("capture.gcdump.cmd", messages[2], 1, true)
    assert.matches("capture.gcdump.timeout", messages[3], 1, true)
    for _, timeout in ipairs({ 0, "30", 86401, math.huge }) do
      dc.setup({ capture = { gcdump = { timeout = timeout } } })
      assert.equals(30, dc.config.capture.gcdump.timeout)
    end
    dc.setup({ capture = { gcdump = false } })
    assert.same({ gcdump = { timeout = 30 }, trace = trace }, dc.config.capture)
    dc.setup({ capture = "here" })
    assert.same({ gcdump = { timeout = 30 }, trace = trace }, dc.config.capture)
    -- The defaults themselves are not shared with the config
    dc.config.capture.gcdump.timeout = 1
    assert.equals(30, dc.default_config.capture.gcdump.timeout)
  end)

  it("checks the options of traces", function()
    dc.setup({ capture = { trace = { cmd = "/x/dotnet-trace", duration = 5, format = "Speedscope" } } })
    assert.same({ cmd = "/x/dotnet-trace", duration = 5, format = "Speedscope" }, dc.config.capture.trace)
    assert.same({}, messages)
    dc.setup({ capture = { trace = { cmd = 1, duration = 0, format = "speedscope" } } })
    assert.same(trace, dc.config.capture.trace)
    assert.equals(3, #messages)
    assert.matches("capture.trace.cmd", messages[1], 1, true)
    assert.matches("capture.trace.duration", messages[2], 1, true)
    assert.matches('capture.trace.format: expected "NetTrace" or "Speedscope"', messages[3], 1, true)
    for _, duration in ipairs({ 1.5, "30", 86401 }) do
      dc.setup({ capture = { trace = { duration = duration } } })
      assert.equals(30, dc.config.capture.trace.duration)
    end
    dc.setup({ capture = { trace = true } })
    assert.same(trace, dc.config.capture.trace)
  end)
end)
