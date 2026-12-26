local M = {}

--- Report the version of a tool, or why it did not give one.
---@param name string
---@param cmd string
---@param good fun(msg: string)
---@param bad fun(msg: string)
local function report(name, cmd, good, bad)
  local ran, result = pcall(function()
    return vim.system({ cmd, "--version" }, { text = true }):wait(5000)
  end)
  local reason, version
  if not ran then
    reason = tostring(result)
  elseif result.code == 124 then
    reason = "no answer in 5 s"
  else
    local output = (result.stdout or "") .. "\n" .. (result.stderr or "")
    reason = require("dotnet-counters.collector").failure(result.code, result.signal or 0, output)
    -- "10.0.750501+ad724c4b…": the build hash is noise
    version = (result.stdout or ""):match("^%s*([^+%s]+)")
  end
  if version and not reason then
    good(("%s %s (%s)"):format(name, version, cmd))
  else
    bad(("`%s --version` failed: %s"):format(cmd, reason or "it printed nothing"))
  end
end

function M.check()
  local health = vim.health
  local config = require("dotnet-counters").config

  health.start("dotnet-counters.nvim")

  if vim.fn.has("nvim-0.10") == 1 then
    health.ok("Neovim " .. tostring(vim.version()))
  else
    health.error("Neovim 0.10+ is required (vim.system)")
  end

  local collector = require("dotnet-counters.collector")
  local cmd = collector.find_cmd(config.cmd)
  if cmd then
    report("dotnet-counters", cmd, health.ok, health.error)
  else
    health.error("dotnet-counters not found", { "Install it with `dotnet tool install -g dotnet-counters`" })
  end

  -- Optional: only needed to capture the process
  for _, kind in ipairs({ "gcdump", "trace" }) do
    local tool = require("dotnet-counters.capture").tools[kind]
    local found = collector.find_cmd(config.capture[kind].cmd, tool.cmd)
    if found then
      report(tool.cmd, found, health.info, health.warn)
    elseif config.capture[kind].cmd then
      health.warn(("capture.%s.cmd is not an executable: %s"):format(kind, config.capture[kind].cmd))
    else
      health.info(
        ("%s not found (optional, for %ss): install it with `dotnet tool install -g %s`"):format(
          tool.cmd,
          tool.noun,
          tool.cmd
        )
      )
    end
  end

  local dap, dap_error = require("dotnet-counters").load_dap()
  if dap then
    health.ok(
      "nvim-dap found: the panel opens with .NET debug sessions (" .. table.concat(config.dap.adapters, ", ") .. ")"
    )
  elseif dap_error then
    health.error("nvim-dap failed to load: " .. dap_error)
  else
    health.info("nvim-dap not found: use `:DotnetCounters attach` to attach to a running process")
  end
end

return M
