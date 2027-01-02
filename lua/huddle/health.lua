local bot_commands = require("huddle.bot_commands")
local completion = require("huddle.completion")
local config = require("huddle.config")
local delegate = require("huddle.delegate")
local providers = require("huddle.providers")
local roles = require("huddle.roles")
local skills = require("huddle.skills")
local util = require("huddle.util")
local workflows = require("huddle.workflows")

local M = {}

function M.check()
  vim.health.start("huddle")

  if vim.fn.has("nvim-0.13") == 1 then
    vim.health.ok("Neovim " .. tostring(vim.version()))
  else
    vim.health.warn("Tested against Neovim 0.13+; current version is " .. tostring(vim.version()))
  end

  for _, name in ipairs(config.provider_names()) do
    local p = config.options.providers[name]
    providers.check_health(name, p)
  end
  vim.health.info("selected providers: " .. table.concat(config.selected_providers(), ", ") .. " (change with :Huddle provider)")

  for _, key in ipairs({ "roles", "workflows", "commands" }) do
    local _, invalid = util.definition_names(config.options[key])
    for _, problem in ipairs(invalid) do
      vim.health.warn(string.format("invalid entry in %s: %s", key, problem))
    end
  end

  for _, name in ipairs(roles.names()) do
    local _, err = roles.get(name)
    if err then
      vim.health.error(err)
    end
  end

  for _, name in ipairs(workflows.names()) do
    local _, err = workflows.get(name)
    if err then
      vim.health.error(err)
    end
  end

  for _, key in ipairs({ "max_rounds", "max_tasks" }) do
    local limit, valid = delegate.limit(key)
    if not valid then
      vim.health.error(string.format("delegate.%s has to be a positive integer; %d is used", key, limit))
    end
  end

  if not select(2, delegate.providers()) then
    vim.health.error("delegate.providers has to be a list of provider names; the default is used")
  end

  local runnable = {}
  for _, name in ipairs(bot_commands.names()) do
    local cmd, err = bot_commands.get(name)
    if cmd and cmd.workflow then
      runnable[cmd.workflow] = true
    end
    -- What is wrong with a workflow itself has been said above.
    if err and (config.command_source(name) == "command" or workflows.get(name)) then
      vim.health.warn(err)
    end
  end
  for _, name in ipairs(workflows.names()) do
    if not runnable[name] and config.command_source(name) == "command" and bot_commands.get(name) then
      vim.health.warn(string.format("the workflow %s cannot be run: the command /%s does something else; rename the workflow", name, name))
    end
  end

  local skill_status = skills.status()
  for _, item in ipairs(skill_status or {}) do
    local agents = table.concat(item.adapters, ", ")
    if item.status == "installed" then
      vim.health.ok(string.format("bundled skill '%s' installed at %s (%s)", item.skill, item.path, agents))
    elseif item.status == "missing" then
      vim.health.info(string.format("bundled skill '%s' not installed at %s (%s); run :Huddle skill install", item.skill, item.path, agents))
    elseif item.status == "broken" then
      vim.health.warn(string.format("bundled skill '%s' has a broken link at %s (%s); run :Huddle skill install", item.skill, item.path, agents))
    elseif item.status == "conflict" then
      vim.health.warn(string.format("bundled skill '%s' skipped: %s already exists and is not managed by huddle", item.skill, item.path))
    end
  end

  local ccfg = config.options.completion
  if ccfg and ccfg.enabled ~= false then
    vim.health.info("completion file finder: " .. completion.file_finder_name())
    if package.loaded["blink.cmp"] then
      vim.health.ok("blink.cmp loaded (source module: huddle.completion.blink)")
    else
      vim.health.info("blink.cmp not currently loaded (auto-registers on load or configure module `huddle.completion.blink`)")
    end
  end

  if config.options.log_file and config.options.log_file ~= "" then
    vim.health.info("debug log file: " .. config.options.log_file)
  end
end

return M
