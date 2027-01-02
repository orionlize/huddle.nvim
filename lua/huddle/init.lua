local commands = require("huddle.commands")
local completion_blink = require("huddle.completion.blink")
local config = require("huddle.config")
local permission = require("huddle.permission")
local skills = require("huddle.skills")
local util = require("huddle.util")
local view = require("huddle.view")

local M = {}

---@param opts? table
---@return huddle.Config
function M.setup(opts)
  local cfg = config.setup(opts)
  commands.register()
  completion_blink.register()
  local group = vim.api.nvim_create_augroup("HuddleCompletion", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LazyLoad",
    callback = function(ev)
      if ev.data == "blink.cmp" then
        completion_blink.register()
      end
    end,
  })
  if cfg.skills and cfg.skills.auto_install == true then
    local results, err = skills.install()
    if not results then
      util.notify("bundled skills auto_install failed: " .. tostring(err), vim.log.levels.WARN)
    else
      local errors = vim.tbl_filter(function(item)
        return item.status == "error"
      end, results)
      if #errors > 0 then
        local text = skills.format_results(errors)
        util.notify("bundled skills auto_install:\n" .. text, vim.log.levels.WARN)
      end
    end
  end
  return cfg
end

---@param opts? { provider?: string, cwd?: string, load_session_id?: string, buf?: integer }
---@return huddle.View?
function M.open(opts)
  return view.open(opts)
end

---@param opts? { cwd?: string, channel?: string }
---@return huddle.View?
function M.open_channel(opts)
  return view.open_channel(opts)
end

---@param provider_name? string
---@param session_id? string
function M.resume(provider_name, session_id)
  commands.resume(provider_name, session_id)
end

function M.cancel()
  local v = view.current_or_last()
  if v then
    v.session:cancel()
  end
end

function M.stop()
  local v = view.current_or_last()
  if v then
    v.session:stop()
  end
end

---@param action "allow_once"|"allow_always"|"reject"|"reject_reason"|"select"
function M.approve(action)
  local v = view.current_or_last()
  if v then
    permission.respond(v.session, action or "select")
  end
end

return M
