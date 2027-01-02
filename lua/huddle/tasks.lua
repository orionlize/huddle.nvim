---The window of `/tasks`: the agents of a channel, what they are doing, what waits, and what did not finish.
local config = require("huddle.config")
local render = require("huddle.render")
local util = require("huddle.util")

local M = {}

local ns = vim.api.nvim_create_namespace("huddle_tasks")
local REFRESH_MS = 1000

local STATUS_LABELS = { permission = "needs you", dropped = "not run" }

-- Shorter breaks are normal.
local SILENT_SECS = 60

---@param since_ns? integer
---@return integer
local function secs_since(since_ns)
  return since_ns and math.floor((vim.uv.hrtime() - since_ns) / 1e9) or 0
end

---@param list table[] as returned by Group:task_list()
---@return string[] lines two for each task, { row: integer, from: integer, to: integer, group: string }[] marks
function M.build(list)
  local lines, marks = {}, {}
  if #list == 0 then
    return { "There is no agent in this channel yet; /add opens one" }, { { row = 0, from = 0, to = -1, group = "HuddleMuted" } }
  end
  local width = 0
  for _, entry in ipairs(list) do
    width = math.max(width, vim.fn.strdisplaywidth(entry.name))
  end
  for _, entry in ipairs(list) do
    local icon = render.STATUS_ICONS[entry.status] or { "● ", "HuddleThinking" }
    local name = entry.name .. (" "):rep(width - vim.fn.strdisplaywidth(entry.name))
    local parts = { STATUS_LABELS[entry.status] or entry.status }
    if entry.status ~= "idle" and entry.task.state == "running" then
      parts[#parts + 1] = util.format_secs(secs_since(entry.task.started_ns))
      local silent = entry.status == "running" and secs_since(entry.task.heard_ns) or 0
      if silent >= SILENT_SECS then
        parts[#parts + 1] = "silent for " .. util.format_secs(silent)
      end
    end
    parts[#parts + 1] = entry.text
    local head = icon[1] .. name
    marks[#marks + 1] = { row = #lines, from = 0, to = #icon[1], group = icon[2] }
    marks[#marks + 1] = { row = #lines, from = #icon[1], to = #head, group = "HuddleTitle" }
    lines[#lines + 1] = head .. "  " .. table.concat(parts, " · ")
    marks[#marks + 1] = { row = #lines, from = 0, to = -1, group = "HuddleMuted" }
    local about = vim.tbl_filter(function(part)
      return part ~= ""
    end, { entry.agent, entry.spent, entry.deps ~= "" and "after " .. entry.deps or "", entry.title })
    lines[#lines + 1] = "    " .. table.concat(about, " · ")
  end
  return lines, marks
end

---@param view huddle.View of a channel
function M.open(view)
  if view._tasks_panel then
    vim.api.nvim_set_current_win(view._tasks_panel.win)
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "huddle-tasks"
  local width = math.max(40, math.min(110, vim.o.columns - 6))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = 2,
    col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1),
    width = width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = " Agents and tasks ",
    footer = " ↵ go to · l log · @ mention · r retry · e edit · x cancel · q close ",
  })
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true

  local panel = { win = win, buf = buf, list = {} }
  view._tasks_panel = panel
  local timer = assert(vim.uv.new_timer())

  local function close()
    if view._tasks_panel ~= panel then
      return
    end
    view._tasks_panel = nil
    timer:stop()
    timer:close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  panel.close = close

  ---@return table? entry
  local function at_cursor()
    return panel.list[math.ceil(vim.api.nvim_win_get_cursor(win)[1] / 2)]
  end

  function panel.refresh()
    if view._tasks_panel ~= panel or not vim.api.nvim_win_is_valid(win) then
      return
    end
    -- The cursor stays on its task when others come and go.
    local current, row = at_cursor(), vim.api.nvim_win_get_cursor(win)[1]
    panel.list = view.session:task_list()
    local lines, marks = M.build(panel.list)
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, mark in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(buf, ns, mark.row, mark.from, {
        end_col = mark.to == -1 and #lines[mark.row + 1] or mark.to,
        hl_group = mark.group,
      })
    end
    for i, entry in ipairs(panel.list) do
      local task = current and current.task
      if current and (task and (entry.task == task or entry.task == task.resumed_by) or not task and entry.name == current.name) then
        row = 2 * i - 1 + (row + 1) % 2
      end
    end
    local spent = util.usage_label(view.session:spent(), true)
    vim.api.nvim_win_set_config(win, { title = " Agents and tasks in #" .. view._channel .. (spent ~= "" and " · " .. spent or "") .. " " })
    vim.api.nvim_win_set_height(win, math.max(1, math.min(#lines, vim.o.lines - 8)))
    vim.api.nvim_win_set_cursor(win, { math.min(row, #lines), 0 })
  end

  ---@param lhs string
  ---@param action fun(task: huddle.GroupTask): boolean?, string?
  local function map(lhs, action)
    vim.keymap.set("n", lhs, function()
      local entry = at_cursor()
      if not entry then
        return
      end
      if not entry.task then
        local hint = "@ mentions it in the prompt"
        if view.session:is_lead(entry.name) then
          hint = "give it a goal with /delegate @" .. view.session.topics[entry.name].provider
        elseif view.session:is_worker(entry.name) then
          hint = "start a new goal with /delegate"
        end
        util.notify(entry.name .. " has no answer yet; " .. hint, vim.log.levels.INFO)
        return
      end
      local ok, err = action(entry.task)
      if ok == false then
        util.notify(err or "this cannot be done", vim.log.levels.INFO)
      end
      panel.refresh()
    end, { buffer = buf, silent = true, nowait = true })
  end
  map("<CR>", function(task)
    close()
    view:goto_task(task)
  end)
  vim.keymap.set("n", "@", function()
    local entry = at_cursor()
    if not entry then
      return
    elseif entry.internal then
      util.notify(entry.name .. " is an internal workflow agent", vim.log.levels.INFO)
      return
    end
    close()
    view:mention(entry.name)
  end, { buffer = buf, silent = true, nowait = true })
  map("l", function(task)
    if not task.member and not task.log_url then
      return false, "no log: this task has not started"
    end
    close()
    view:open_log(task)
  end)
  map("r", function(task)
    return view.session:retry_or_resume(task)
  end)
  map("x", function(task)
    return view.session:cancel_task(task), "this task is already over"
  end)
  map("e", function(task)
    if task.state ~= "queued" then
      return false, "only a message that an agent has not started on can be edited"
    end
    close()
    view:goto_task(task)
    view:edit_message(task.msg)
  end)
  for _, lhs in ipairs({ "q", "<Esc>", config.options.keymaps.cancel or nil }) do
    vim.keymap.set("n", lhs, close, { buffer = buf, silent = true, nowait = true })
  end
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      -- A window cannot be closed while it is being left.
      vim.schedule(close)
    end,
  })
  panel.refresh()
  timer:start(REFRESH_MS, REFRESH_MS, vim.schedule_wrap(panel.refresh))
end

return M
