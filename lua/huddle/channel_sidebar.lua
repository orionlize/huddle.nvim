---The sidebar of `:Huddle sidebar`: the channels of a directory and what goes on in them, as a tree in a split at the
---left, which stays open.
local channel_commands = require("huddle.channel_commands")
local channel_panel = require("huddle.channel_panel")
local channel_tree = require("huddle.channel_tree")
local channels = require("huddle.channels")
local config = require("huddle.config")
local group_mod = require("huddle.group")
local render = require("huddle.render")
local task_store = require("huddle.task_store")
local util = require("huddle.util")
local windows = require("huddle.windows")

local M = {}

local ns = vim.api.nvim_create_namespace("huddle_sidebar")
local REFRESH_MS = 1000
local OPEN_FIRST = "this channel is not open; <CR> opens it at the task"

---The sidebar that is open. There is only one, which moves to the tab page where it is opened again.
---@type { win: integer, buf: integer, cwd: string, list: huddle.ChannelState[], rows: huddle.SidebarRow[], channel?: string, close: fun(), refresh: fun() }?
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

---@class huddle.SidebarRow
---@field key string identifies it in the sidebar: the channel, and the id of the node in it
---@field parent? string key of the row that it is in
---@field channel huddle.ChannelState
---@field node? huddle.TreeNode nil for the channel itself
---@field depth integer
---@field expanded? boolean nil if there is nothing in it

---What the user has opened and folded, by directory and key of the row. It stays when the sidebar is closed.
---@type table<string, table<string, boolean>>
local folds = {}

---@param cwd string
---@param name string
---@return huddle.ChannelTree for a channel that is not open, only with its saved tasks
local function tree_of(cwd, name)
  local view = require("huddle.view").find_channel(cwd, name)
  if view then
    return channel_tree.get(view.session)
  end
  return channel_tree.get_saved(task_store.path(group_mod.log_path(cwd, name)))
end

---@param channel string
---@param id? string
---@return string
local function key_of(channel, id)
  return channel .. "\n" .. (id or "")
end

---@param cwd string
---@param list huddle.ChannelState[]
---@param current? string channel that is open if the user has not said otherwise
---@return huddle.SidebarRow[]
function M.rows(cwd, list, current)
  local rows, chosen = {}, folds[cwd] or {}
  for _, channel in ipairs(list) do
    local function add(node, parent, depth)
      local key = key_of(channel.name, node.id)
      local row = { key = key, parent = parent, channel = channel, node = node, depth = depth }
      rows[#rows + 1] = row
      if #node.children > 0 then
        row.expanded = chosen[key]
        if row.expanded == nil then
          row.expanded = node.open == true
        end
        for _, child in ipairs(row.expanded and node.children or {}) do
          add(child, key, depth + 1)
        end
      end
    end
    local key = key_of(channel.name)
    local row = { key = key, channel = channel, depth = 0 }
    rows[#rows + 1] = row
    local tree = tree_of(cwd, channel.name)
    if #tree.nodes > 0 then
      row.expanded = chosen[key]
      if row.expanded == nil then
        row.expanded = channel.name == current
      end
      for _, node in ipairs(row.expanded and tree.nodes or {}) do
        add(node, key, 1)
      end
    end
  end
  return rows
end

---@param rows huddle.SidebarRow[]
---@param width integer
---@param current? string channel that is highlighted
---@return string[] lines one for each row, { row: integer, from: integer, to: integer, group: string, line?: string }[] marks
function M.build(rows, width, current)
  local lines, marks = {}, {}
  for i, row in ipairs(rows) do
    local line = ("  "):rep(row.depth) .. (row.expanded == nil and "  " or row.expanded and "▾ " or "▸ ")
    local function mark(from, to, group, whole)
      if to > from then
        marks[#marks + 1] = { row = i - 1, from = from, to = to, group = group, line = whole }
      end
    end
    local function room()
      return math.max(2, width - vim.fn.strdisplaywidth(line))
    end
    mark(0, #line, "HuddleMuted")
    local node, entry = row.node, row.channel
    if node then
      local status = not row.expanded and node.folded_status or node.status
      if status then
        local icon = render.STATUS_ICONS[status] or { "● ", "HuddleThinking" }
        mark(#line, #line + #icon[1], icon[2])
        line = line .. icon[1]
      end
      local from = #line
      line = line .. shorten(node.label, room())
      mark(from, #line, (node.kind == "goal" or node.kind == "run") and "HuddleTitle" or (node.kind == "round" or node.kind == "more" or node.kind == "note") and "HuddleMuted" or "Normal")
      local text = node.text
      if node.secs and node.status == "running" then
        text = util.format_secs(node.secs()) .. (text ~= "" and " · " .. text or "")
        if node.kind == "goal" then
          text = node.text .. " · " .. util.format_secs(node.secs())
        end
      end
      if text ~= "" and room() > 4 then
        from = #line
        line = line .. shorten("  " .. text, room())
        mark(from, #line, "HuddleMuted")
      end
    else
      local icon, group = channel_panel.icon_of(entry)
      local count = entry.unread > 0 and tostring(entry.unread) or ""
      mark(#line, #line + #icon, group)
      line = line .. icon
      local from = #line
      -- A space before the count, and one behind it.
      line = line .. shorten("#" .. entry.name, math.max(2, room() - (count ~= "" and #count + 2 or 0)))
      local is_current = entry.name == current
      mark(from, #line, (is_current or entry.unread > 0) and "HuddleTitle" or "Normal", is_current and "Visual" or nil)
      if count ~= "" then
        line = line .. (" "):rep(math.max(1, width - vim.fn.strdisplaywidth(line) - #count - 1))
        mark(#line, #line + #count, "HuddleUnread")
        line = line .. count
      end
    end
    lines[i] = line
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

  local panel = { win = win, buf = buf, cwd = cwd, list = {}, rows = {} }
  folds[cwd] = folds[cwd] or {}
  M.current = panel
  local timer = assert(vim.uv.new_timer())
  local group = vim.api.nvim_create_augroup("HuddleSidebar", { clear = true })

  ---@return huddle.SidebarRow?
  local function at_cursor()
    return panel.rows[vim.api.nvim_win_get_cursor(win)[1]]
  end

  ---@param key? string
  ---@return integer?
  local function row_of(key)
    for i, row in ipairs(panel.rows) do
      if row.key == key then
        return i
      end
    end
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

  ---@param target integer window that shows the sidebar
  local function close_window(target)
    local tab = vim.api.nvim_win_get_tabpage(target)
    local others = vim.iter(vim.api.nvim_tabpage_list_wins(tab)):any(function(other)
      return other ~= target and vim.api.nvim_win_get_config(other).relative == ""
    end)
    if not others and tab == vim.api.nvim_get_current_tabpage() then
      -- The last window cannot be closed. One from `:split` has no mark yet.
      windows.mark(target, "sidebar")
      local main = windows.main_win()
      vim.api.nvim_win_set_buf(main, vim.api.nvim_create_buf(true, false))
      vim.api.nvim_set_current_win(main)
    end
    vim.api.nvim_win_close(target, true)
  end

  ---Close it, also in the windows that `:split` made of it: without its own window, nothing updates the list.
  function panel.close()
    forget()
    for _, target in ipairs(vim.fn.win_findbuf(buf)) do
      if vim.api.nvim_win_is_valid(target) then
        close_window(target)
      end
    end
  end

  local drawn
  ---Read the states of the channels, and draw them if they are not the same.
  function panel.refresh()
    if M.current ~= panel then
      return
    end
    if not vim.api.nvim_win_is_valid(win) then
      -- Closed without autocommands.
      panel.close()
      return
    end
    local at, parents = at_cursor(), {}
    for _, row in ipairs(panel.rows) do
      parents[row.key] = row.parent
    end
    panel.list = M.channels(cwd)
    panel.channel = channel_in_use(cwd, panel.channel)
    panel.rows = M.rows(cwd, panel.list, panel.channel)
    local lines, marks = M.build(panel.rows, vim.api.nvim_win_get_width(win), panel.channel)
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
    -- The cursor stays on its row, or goes to what that is in if it is not shown any more.
    local key = at and at.key
    while key and not row_of(key) do
      key = parents[key]
    end
    vim.api.nvim_win_set_cursor(win, { math.min(row_of(key) or vim.api.nvim_win_get_cursor(win)[1], #lines), 0 })
  end

  ---@param lhs string
  ---@param action fun()
  local function map(lhs, action)
    vim.keymap.set("n", lhs, action, { buffer = buf, silent = true, nowait = true })
  end
  local function open_channel(channel)
    return require("huddle.view").open_channel({ cwd = cwd, channel = channel })
  end
  ---@param row huddle.SidebarRow
  ---@param expanded boolean
  local function set_expanded(row, expanded)
    folds[cwd][row.key] = expanded
    panel.refresh()
  end
  ---The node as it is now: the row can be from before a retry.
  ---@param row huddle.SidebarRow
  ---@return huddle.TreeNode?
  local function node_of(row)
    local tree = tree_of(cwd, row.channel.name)
    local node = tree.by_id[row.node.id]
    if not node then
      util.notify("this is not in the channel any more", vim.log.levels.INFO)
      panel.refresh()
    end
    return node
  end
  local function open_at_cursor()
    local row = at_cursor()
    if not row then
      return
    elseif not row.node then
      open_channel(row.channel.name)
      return
    elseif row.node.kind == "round" or row.node.kind == "more" then
      set_expanded(row, not row.expanded)
      return
    end
    local node = node_of(row)
    local view = node and open_channel(row.channel.name)
    if view and node.saved then
      -- It was only known from the file before.
      for _, item in ipairs(view.session._items) do
        local task = item.task
        if task and task.msg and task.msg.uid == node.saved.uid and (task.bot or task.thread or task.name) == node.saved.key then
          view:goto_task(task)
          return
        end
      end
    elseif view and node.task then
      view:goto_task(node.task)
    elseif view and node.target then
      view:goto_block(node.target)
    end
  end
  ---@param action fun(session: huddle.Group, task: huddle.GroupTask): boolean?, string?
  local function on_task(action)
    return function()
      local row = at_cursor()
      if not row then
        return
      end
      if row.node and row.node.saved then
        util.notify(OPEN_FIRST, vim.log.levels.INFO)
        return
      end
      local node = row.node and row.node.kind == "task" and node_of(row)
      local view = require("huddle.view").find_channel(cwd, row.channel.name)
      if row.node and row.node.kind == "task" and not node then
        return
      elseif not node or not node.task or node.recalled or not view then
        util.notify(node and node.recalled and "this task was recalled" or node and "this step has not run" or "move the cursor to a task", vim.log.levels.INFO)
        return
      end
      local ok, err = action(view.session, node.task)
      if ok == false then
        util.notify(err or "this cannot be done", vim.log.levels.INFO)
      end
      panel.refresh()
    end
  end
  ---@param expanded boolean
  local function set_all(expanded)
    for _, channel in ipairs(panel.list) do
      local tree = tree_of(cwd, channel.name)
      folds[cwd][key_of(channel.name)] = expanded
      for id, node in pairs(tree.by_id) do
        if #node.children > 0 then
          folds[cwd][key_of(channel.name, id)] = expanded
        end
      end
    end
    panel.refresh()
  end
  map("<CR>", open_at_cursor)
  map("<2-LeftMouse>", open_at_cursor)
  map("l", function()
    local row = at_cursor()
    if row and row.expanded == false then
      set_expanded(row, true)
    end
  end)
  map("h", function()
    local row = at_cursor()
    if row and row.expanded then
      set_expanded(row, false)
    elseif row and row.parent then
      vim.api.nvim_win_set_cursor(win, { row_of(row.parent), 0 })
    end
  end)
  map("W", function()
    set_all(false)
  end)
  map("E", function()
    set_all(true)
  end)
  map("o", function()
    local row = at_cursor()
    if row and row.node and row.node.saved then
      util.notify(OPEN_FIRST, vim.log.levels.INFO)
      return
    end
    local node = row and row.node and node_of(row)
    local task = node and not node.recalled and (node.task or node.log)
    if not task then
      if not (row and row.node) or node then
        util.notify("no log here; move the cursor to a task", vim.log.levels.INFO)
      end
      return
    end
    -- The split is made beside the channel, not beside the sidebar.
    local view = open_channel(row.channel.name)
    if view then
      view:open_log(task, true)
    end
  end)
  map("r", on_task(function(session, task)
    return session:retry_or_resume(task)
  end))
  map("x", on_task(function(session, task)
    return session:cancel_task(task), "this task is already over"
  end))
  map("n", function()
    vim.ui.input({ prompt = "Name of the new channel: " }, function(text)
      if text and vim.trim(text) ~= "" then
        open_channel(text)
      end
    end)
  end)
  map("t", function()
    local entry = (at_cursor() or {}).channel
    if entry then
      channel_commands.ask_about(cwd, entry.name, entry.about, panel.refresh)
    end
  end)
  map("m", function()
    local entry = (at_cursor() or {}).channel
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
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = tostring(win),
    callback = function()
      forget()
      -- No other window can be closed during the event.
      vim.schedule(panel.close)
    end,
  })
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
  if panel.channel then
    vim.api.nvim_win_set_cursor(win, { row_of(key_of(panel.channel)) or 1, 0 })
  end
  timer:start(REFRESH_MS, REFRESH_MS, vim.schedule_wrap(panel.refresh))
end

---Close the sidebar if it is in this tab page, or else open it here.
---@param cwd? string
function M.toggle(cwd)
  local panel = M.current
  if panel and vim.api.nvim_win_is_valid(panel.win) and vim.api.nvim_win_get_tabpage(panel.win) == vim.api.nvim_get_current_tabpage() then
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
