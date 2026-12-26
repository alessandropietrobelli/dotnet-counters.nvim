local M = {}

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
      reason = collector.failure(result.code, result.signal or 0, output)
      -- "10.0.750501+ad724c4b…": the build hash is noise
      version = (result.stdout or ""):match("^%s*([^+%s]+)")
    end
    if version and not reason then
      health.ok(("dotnet-counters %s (%s)"):format(version, cmd))
    else
      health.error(("`%s --version` failed: %s"):format(cmd, reason or "it printed nothing"))
    end
  else
    health.error("dotnet-counters not found", { "Install it with `dotnet tool install -g dotnet-counters`" })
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
