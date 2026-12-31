---The window of `/channel` and `:Huddle`: the channels of a directory, what they are about, and what is new in them.
local channel_commands = require("huddle.channel_commands")
local channel_meta = require("huddle.channel_meta")
local channels = require("huddle.channels")
local config = require("huddle.config")
local group_mod = require("huddle.group")
local render = require("huddle.render")
local util = require("huddle.util")

local M = {}

local ns = vim.api.nvim_create_namespace("huddle_channels")
local REFRESH_MS = 1000

---@class huddle.ChannelEntry: huddle.ChannelState
---@field last? huddle.GroupMessage the last thing that was said

---The panel that is open. There is only one, since it closes when it is left.
---@type { win: integer, buf: integer, cwd: string, list: huddle.ChannelEntry[], close: fun(), refresh: fun() }?
M.current = nil

---@param entry huddle.ChannelEntry
---@return string icon, string group
local function icon_of(entry)
  if entry.asks then
    return "▲ ", "HuddlePermission"
  elseif entry.unread > 0 then
    return "● ", "HuddleUnread"
  elseif entry.running > 0 then
    return "● ", "HuddleThinking"
  end
  return "○ ", "HuddleMuted"
end

---@param list huddle.ChannelEntry[]
---@return string[] lines two for each channel, { row: integer, from: integer, to: integer, group: string }[] marks
function M.build(list)
  local lines, marks = {}, {}
  local width = 0
  for _, entry in ipairs(list) do
    width = math.max(width, vim.fn.strdisplaywidth(entry.name))
  end
  for _, entry in ipairs(list) do
    local icon, group = icon_of(entry)
    local head = icon .. "#" .. entry.name
    marks[#marks + 1] = { row = #lines, from = 0, to = #icon, group = group }
    marks[#marks + 1] = { row = #lines, from = #icon, to = #head, group = "HuddleTitle" }
    if entry.status ~= "" then
      head = head .. (" "):rep(width - vim.fn.strdisplaywidth(entry.name)) .. "  " .. entry.status:gsub(", ", " · ")
    end
    lines[#lines + 1] = head
    local parts = { entry.about }
    if entry.last then
      parts[#parts + 1] = (entry.last.time and os.date("%m-%d %H:%M ", entry.last.time) or "") .. channel_commands.one_line(entry.last)
    end
    marks[#marks + 1] = { row = #lines, from = 0, to = -1, group = "HuddleMuted" }
    lines[#lines + 1] = "    " .. (#parts > 0 and table.concat(parts, " · ") or "no messages yet")
  end
  return lines, marks
end

---@param cwd string
---@return huddle.ChannelEntry[]
local function load(cwd)
  local view_mod = require("huddle.view")
  local list = view_mod.channels(cwd)
  for _, entry in ipairs(list) do
    local view = view_mod.find_channel(cwd, entry.name)
    if view then
      entry.last = channels.last_said(view.session.messages)
    else
      entry.last = channels.last_message(group_mod.log_path(cwd, entry.name))
    end
  end
  return list
end

---Bring the channels that are open up to date, without reading files.
---@param cwd string
---@param list huddle.ChannelEntry[]
---@return boolean ok false if a channel was opened or closed since the list was made
local function update(cwd, list)
  for i, entry in ipairs(list) do
    local view = require("huddle.view").find_channel(cwd, entry.name)
    if (view ~= nil) ~= entry.open then
      return false
    elseif view then
      list[i] = vim.tbl_extend("force", view:channel_state(), { name = entry.name, used = entry.used, last = channels.last_said(view.session.messages) })
    end
  end
  return true
end

---@param cwd string
---@param entry huddle.ChannelEntry
local function mark_read(cwd, entry)
  local view = require("huddle.view").find_channel(cwd, entry.name)
  if view then
    view:mark_read()
    view._unread = nil
    view:render_now()
    return
  elseif entry.unread == 0 then
    return
  end
  local log = group_mod.log_path(cwd, entry.name)
  local last_id = 0
  for _, msg in ipairs((group_mod.load_messages(log))) do
    last_id = msg.id or last_id
  end
  local ok = channel_meta.update(channel_meta.path(log), function(meta)
    meta.read, meta.unread = math.max(meta.read or 0, last_id), nil
  end)
  if not ok then
    util.notify("could not mark #" .. entry.name .. " as read", vim.log.levels.WARN)
  end
end

---@param cwd string normalized
---@param name? string channel to put the cursor on
function M.open(cwd, name)
  if M.current then
    if M.current.cwd == cwd and vim.api.nvim_win_is_valid(M.current.win) then
      vim.api.nvim_set_current_win(M.current.win)
      return
    end
    M.current.close()
  end
  render.setup_highlights()
  local origin = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "huddle-channels"
  local width = math.max(20, math.min(110, vim.o.columns - 4))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = 2,
    col = math.max(0, math.floor((vim.o.columns - width) / 2) - 1),
    width = width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = " Channels ",
    footer = " ↵ open · n new · t about · m mark read · A archived · q close ",
  })
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true

  local panel = { win = win, buf = buf, cwd = cwd, list = {} }
  M.current = panel
  local timer = assert(vim.uv.new_timer())

  function panel.close()
    if M.current ~= panel then
      return
    end
    M.current = nil
    timer:stop()
    timer:close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  ---Close the panel to do something in the window that it was opened from.
  local function leave()
    panel.close()
    if vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
  end

  ---@return huddle.ChannelEntry?
  local function at_cursor()
    return panel.list[math.ceil(vim.api.nvim_win_get_cursor(win)[1] / 2)]
  end

  ---@param keep? string channel that the cursor goes to, instead of the one it is on
  local function draw(keep)
    local row = vim.api.nvim_win_get_cursor(win)[1]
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
    local unread = 0
    for i, entry in ipairs(panel.list) do
      unread = unread + entry.unread
      if entry.name == keep then
        row = 2 * i - 1 + (row + 1) % 2
      end
    end
    vim.api.nvim_win_set_config(win, {
      title = string.format(" Channels in %s%s ", vim.fn.fnamemodify(cwd, ":t"), unread > 0 and " · " .. unread .. " new" or ""),
    })
    vim.api.nvim_win_set_height(win, math.max(1, math.min(#lines, vim.o.lines - 8)))
    vim.api.nvim_win_set_cursor(win, { math.min(row, #lines), 0 })
  end

  ---Read everything again.
  ---@param keep? string
  local function reload(keep)
    local entry = at_cursor()
    keep = keep or (entry and entry.name)
    panel.list = load(cwd)
    draw(keep)
  end

  function panel.refresh()
    if M.current ~= panel or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local entry = at_cursor()
    if update(cwd, panel.list) then
      draw(entry and entry.name)
    else
      reload()
    end
  end

  ---@param lhs string|false|nil
  ---@param action fun()
  local function map(lhs, action)
    if lhs then
      vim.keymap.set("n", lhs, action, { buffer = buf, silent = true, nowait = true })
    end
  end
  local function open_channel(channel)
    require("huddle.view").open_channel({ cwd = cwd, channel = channel })
  end
  map("<CR>", function()
    local entry = at_cursor()
    if entry then
      leave()
      open_channel(entry.name)
    end
  end)
  map("n", function()
    leave()
    vim.ui.input({ prompt = "Name of the new channel: " }, function(text)
      if text and vim.trim(text) ~= "" then
        open_channel(text)
      end
    end)
  end)
  map("t", function()
    local entry = at_cursor()
    if not entry then
      return
    end
    leave()
    channel_commands.ask_about(cwd, entry.name, entry.about, function()
      -- The window of the input may still be open.
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(origin) then
          vim.api.nvim_set_current_win(origin)
        end
        M.open(cwd, entry.name)
      end)
    end)
  end)
  map("m", function()
    local entry = at_cursor()
    if entry then
      mark_read(cwd, entry)
      reload()
    end
  end)
  map("A", function()
    if #channels.archives(cwd) == 0 then
      util.notify("there is no archived channel", vim.log.levels.INFO)
      return
    end
    leave()
    channel_commands.select_archived(cwd, open_channel)
  end)
  for _, lhs in ipairs({ "q", "<Esc>", config.options.keymaps.cancel or nil }) do
    map(lhs, leave)
  end
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      -- A window cannot be closed while it is being left.
      vim.schedule(panel.close)
    end,
  })
  reload(name)
  timer:start(REFRESH_MS, REFRESH_MS, vim.schedule_wrap(panel.refresh))
end

return M
