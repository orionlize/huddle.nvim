---Which window something opens in. The sidebar with the channels and the split with a thread are panes: windows that
---keep what they show, while everything else opens next to them.
local M = {}

---@alias huddle.Pane "sidebar"|"thread"

---Columns that a window needs to have a thread at its side, and the part of them that the thread gets.
local MIN_SPLIT_WIDTH = 100
local THREAD_SHARE = 0.45

---Options that a pane has of its own. A split copies them, so a window that is made from a pane sets them back.
local PANE_OPTIONS = {
  "number", "relativenumber", "signcolumn", "foldcolumn", "statuscolumn", "wrap", "cursorline", "cursorcolumn",
  "colorcolumn", "list", "spell", "winhighlight", "winbar",
}

---@param win integer
---@param name string
---@param value any
function M.set_option(win, name, value)
  vim.api.nvim_set_option_value(name, value, { scope = "local", win = win })
end

---@param win integer
---@param pane huddle.Pane
function M.mark(win, pane)
  vim.w[win].huddle_pane = pane
end

---@param win? integer the current one without it
---@return huddle.Pane?
function M.pane(win)
  return vim.w[win or 0].huddle_pane
end

---@param pane huddle.Pane
---@return integer? win in the current tab page
function M.find(pane)
  return vim.iter(vim.api.nvim_tabpage_list_wins(0)):find(function(win)
    return M.pane(win) == pane
  end)
end

---@param win integer
---@return boolean
local function is_float(win)
  return vim.api.nvim_win_get_config(win).relative ~= ""
end

---Whether something can be opened in a window that is not the current one.
---@param win integer
---@return boolean
local function is_free(win)
  return win ~= 0
    and vim.api.nvim_win_is_valid(win)
    and not is_float(win)
    and not M.pane(win)
    and not vim.wo[win].winfixbuf
    and vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= "quickfix"
end

---A window for a chat, a channel, or a file: the current one, the previous one, or another one in the tab page. If there
---are only panes, a new one next to them, which shows the buffer of the pane until something is opened in it.
---@return integer win
function M.main_win()
  local current = vim.api.nvim_get_current_win()
  if not is_float(current) and not M.pane(current) then
    return current
  end
  local previous = vim.fn.win_getid(vim.fn.winnr("#"))
  if is_free(previous) then
    return previous
  end
  local other = vim.iter(vim.api.nvim_tabpage_list_wins(0)):find(is_free)
  if other then
    return other
  end
  local sidebar = M.find("sidebar")
  local beside = sidebar or M.find("thread")
  if not beside then
    return current
  end
  local width = vim.api.nvim_win_get_width(beside)
  local win = vim.api.nvim_open_win(vim.api.nvim_win_get_buf(beside), false, { split = sidebar and "right" or "left", win = beside })
  for _, name in ipairs(PANE_OPTIONS) do
    M.set_option(win, name, vim.api.nvim_get_option_value(name, { scope = "global" }))
  end
  M.set_option(win, "winfixwidth", false)
  M.set_option(win, "winfixbuf", false)
  if sidebar then
    -- Without another window, it had the whole width.
    vim.api.nvim_win_set_width(sidebar, math.min(width, vim.w[sidebar].huddle_width or width))
  end
  return win
end

---Run a function that shows a chat in the current window, in the split of a thread. The tab page has one such split, at
---the right of the current window. If that is too narrow to be split, the function runs in the window itself.
---@param show fun()
function M.in_thread(show)
  local thread = M.find("thread")
  if thread then
    vim.api.nvim_set_current_win(thread)
    show()
    return
  end
  local origin = vim.api.nvim_get_current_win()
  local width = vim.api.nvim_win_get_width(origin)
  if width < MIN_SPLIT_WIDTH or is_float(origin) or M.pane(origin) then
    show()
    return
  end
  local placeholder = vim.api.nvim_create_buf(false, true)
  vim.bo[placeholder].bufhidden = "wipe"
  local win = vim.api.nvim_open_win(placeholder, true, { split = "right", win = origin })
  M.mark(win, "thread")
  -- 'equalalways' can have changed it.
  vim.api.nvim_win_set_width(win, math.floor(width * THREAD_SHARE))
  local ok, err = pcall(show)
  if vim.api.nvim_win_is_valid(win) then
    if vim.api.nvim_win_get_buf(win) == placeholder then
      vim.api.nvim_win_close(win, true)
      vim.api.nvim_set_current_win(origin)
    else
      -- It has the jumps of the channel, and `<C-o>` would show that here.
      vim.api.nvim_win_call(win, function()
        vim.cmd("clearjumps")
      end)
    end
  end
  if not ok then
    error(err, 0)
  end
end

---Leave a pane, or a floating window, before something is opened.
function M.enter_main()
  local win = M.main_win()
  if win ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_set_current_win(win)
  end
end

return M
