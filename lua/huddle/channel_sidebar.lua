---The sidebar of `:Huddle sidebar`: the channels of a directory in a split at the left, which stays open.
local channel_commands = require("huddle.channel_commands")
local channel_panel = require("huddle.channel_panel")
local channels = require("huddle.channels")
local config = require("huddle.config")
local group_mod = require("huddle.group")
local render = require("huddle.render")
local util = require("huddle.util")
local windows = require("huddle.windows")

local M = {}

local ns = vim.api.nvim_create_namespace("huddle_sidebar")
local REFRESH_MS = 1000

---The sidebar that is open. There is only one, which moves to the tab page where it is opened again.
---@type { win: integer, buf: integer, cwd: string, list: huddle.ChannelState[], channel?: string, close: fun(), refresh: fun() }?
M.current = nil

---The channels in an order that new messages do not change: the main one, then by name.
---@param cwd string
---@return huddle.ChannelState[]
function M.channels(cwd)
  local list = require("huddle.view").channels(cwd)
  table.sort(list, function(a, b)
    if (a.name == group_mod.MAIN) ~= (b.name == group_mod.MAIN) then
      return a.name == group_mod.MAIN
    end
    return a.name < b.name
  end)
  return list
end

---@param text string
---@param width integer
---@return string
local function shorten(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local chars = vim.fn.strchars(text)
  repeat
    chars = chars - 1
    text = vim.fn.strcharpart(text, 0, chars)
  until chars <= 0 or vim.fn.strdisplaywidth(text) < width
  return text .. "…"
end

---@param list huddle.ChannelState[]
---@param width integer
---@param current? string channel that is highlighted
---@return string[] lines one for each channel, { row: integer, from: integer, to: integer, group: string, line?: string }[] marks
function M.build(list, width, current)
  local lines, marks = {}, {}
  for row, entry in ipairs(list) do
    local icon, group = channel_panel.icon_of(entry)
    local count = entry.unread > 0 and tostring(entry.unread) or ""
    -- A space before the count, and one behind it.
    local room = width - vim.fn.strdisplaywidth(icon) - (count ~= "" and #count + 2 or 0)
    local head = icon .. shorten("#" .. entry.name, math.max(2, room))
    marks[#marks + 1] = { row = row - 1, from = 0, to = #icon, group = group }
    marks[#marks + 1] = {
      row = row - 1,
      from = #icon,
      to = #head,
      group = (entry.name == current or entry.unread > 0) and "HuddleTitle" or "Normal",
      line = entry.name == current and "Visual" or nil,
    }
    if count ~= "" then
      local gap = math.max(1, width - vim.fn.strdisplaywidth(head) - #count - 1)
      marks[#marks + 1] = { row = row - 1, from = #head + gap, to = #head + gap + #count, group = "HuddleUnread" }
      head = head .. (" "):rep(gap) .. count
    end
    lines[row] = head
  end
  return lines, marks
end

---The channel that the user is in: that of the current window, or else the last one if it is still visible.
---@param cwd string
---@param last? string
---@return string?
local function channel_in_use(cwd, last)
  local view_mod = require("huddle.view")
  local function channel_of(win)
    local view = view_mod.get(vim.api.nvim_win_get_buf(win))
    local home = view and (view._log_of or view)
    return home and home._group and home._cwd == cwd and home._channel or nil
  end
  local found = channel_of(0)
  if found then
    return found
  end
  local visible = vim.iter(vim.api.nvim_tabpage_list_wins(0)):map(channel_of):totable()
  return vim.tbl_contains(visible, last) and last or visible[1]
end

---@param cwd string normalized
function M.open(cwd)
  if M.current then
    M.current.close()
  end
  render.setup_highlights()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "huddle-sidebar"
  vim.bo[buf].modifiable = false
  local width = math.max(10, config.options.sidebar_width)
  local win = vim.api.nvim_open_win(buf, true, { split = "left", win = -1, width = width, style = "minimal" })
  windows.mark(win, "sidebar")
  vim.w[win].huddle_cwd = cwd
  vim.w[win].huddle_width = width
  for name, value in pairs({ wrap = false, cursorline = true, winbar = "", winfixwidth = true, winfixbuf = true }) do
    windows.set_option(win, name, value)
  end
  -- 'equalalways' can have changed it.
  vim.api.nvim_win_set_width(win, width)

  local panel = { win = win, buf = buf, cwd = cwd, list = {} }
  M.current = panel
  local timer = assert(vim.uv.new_timer())
  local group = vim.api.nvim_create_augroup("HuddleSidebar", { clear = true })

  ---@return huddle.ChannelState?
  local function at_cursor()
    return panel.list[vim.api.nvim_win_get_cursor(win)[1]]
  end

  local function forget()
    if M.current ~= panel then
      return
    end
    M.current = nil
    timer:stop()
    timer:close()
    pcall(vim.api.nvim_del_augroup_by_id, group)
  end

  function panel.close()
    forget()
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local tab = vim.api.nvim_win_get_tabpage(win)
    local others = vim.iter(vim.api.nvim_tabpage_list_wins(tab)):any(function(other)
      return other ~= win and vim.api.nvim_win_get_config(other).relative == ""
    end)
    if not others and tab == vim.api.nvim_get_current_tabpage() then
      -- The last window cannot be closed.
      local main = windows.main_win()
      vim.api.nvim_win_set_buf(main, vim.api.nvim_create_buf(true, false))
      vim.api.nvim_set_current_win(main)
    end
    vim.api.nvim_win_close(win, true)
  end

  local drawn
  ---Read the states of the channels, and draw them if they are not the same.
  function panel.refresh()
    if M.current ~= panel or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local entry = at_cursor()
    panel.list = M.channels(cwd)
    panel.channel = channel_in_use(cwd, panel.channel)
    local lines, marks = M.build(panel.list, vim.api.nvim_win_get_width(win), panel.channel)
    if vim.deep_equal(drawn, { lines, marks }) then
      return
    end
    drawn = { lines, marks }
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, mark in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(buf, ns, mark.row, mark.from, { end_col = mark.to, hl_group = mark.group, line_hl_group = mark.line })
    end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    for i, other in ipairs(panel.list) do
      if entry and other.name == entry.name then
        row = i
      end
    end
    vim.api.nvim_win_set_cursor(win, { math.min(row, #lines), 0 })
  end

  ---@param lhs string
  ---@param action fun()
  local function map(lhs, action)
    vim.keymap.set("n", lhs, action, { buffer = buf, silent = true, nowait = true })
  end
  local function open_channel(channel)
    require("huddle.view").open_channel({ cwd = cwd, channel = channel })
  end
  local function open_at_cursor()
    local entry = at_cursor()
    if entry then
      open_channel(entry.name)
    end
  end
  map("<CR>", open_at_cursor)
  map("<2-LeftMouse>", open_at_cursor)
  map("n", function()
    vim.ui.input({ prompt = "Name of the new channel: " }, function(text)
      if text and vim.trim(text) ~= "" then
        open_channel(text)
      end
    end)
  end)
  map("t", function()
    local entry = at_cursor()
    if entry then
      channel_commands.ask_about(cwd, entry.name, entry.about, panel.refresh)
    end
  end)
  map("m", function()
    local entry = at_cursor()
    if entry then
      channel_panel.mark_read(cwd, entry)
      panel.refresh()
    end
  end)
  map("A", function()
    if #channels.archives(cwd) == 0 then
      util.notify("there is no archived channel", vim.log.levels.INFO)
      return
    end
    channel_commands.select_archived(cwd, open_channel)
  end)
  map("q", panel.close)

  vim.api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = forget })
  vim.api.nvim_create_autocmd({ "WinEnter", "WinLeave" }, {
    group = group,
    buffer = buf,
    callback = function(ev)
      -- Elsewhere, only the channel in use is highlighted.
      if vim.api.nvim_get_current_win() == win then
        windows.set_option(win, "cursorline", ev.event == "WinEnter")
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufEnter", "WinResized" }, { group = group, callback = vim.schedule_wrap(panel.refresh) })
  panel.refresh()
  for i, entry in ipairs(panel.list) do
    if entry.name == panel.channel then
      vim.api.nvim_win_set_cursor(win, { i, 0 })
    end
  end
  timer:start(REFRESH_MS, REFRESH_MS, vim.schedule_wrap(panel.refresh))
end

---Close the sidebar if it is in this tab page, or else open it here.
---@param cwd? string
function M.toggle(cwd)
  local panel = M.current
  if panel and vim.api.nvim_win_get_tabpage(panel.win) == vim.api.nvim_get_current_tabpage() then
    panel.close()
    return
  end
  M.open(vim.fs.normalize(cwd or vim.fn.getcwd()))
end

---Open the channel after or before one, in the order of the sidebar.
---@param cwd string
---@param channel string
---@param dir 1|-1
function M.step(cwd, channel, dir)
  local list = M.channels(cwd)
  for i, entry in ipairs(list) do
    if entry.name == channel then
      local target = list[(i - 1 + dir) % #list + 1]
      if target.name == channel then
        util.notify("there is no other channel", vim.log.levels.INFO)
      else
        require("huddle.view").open_channel({ cwd = cwd, channel = target.name })
      end
      return
    end
  end
end

return M
