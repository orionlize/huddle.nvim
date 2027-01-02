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

---Whether something can be opened in a window.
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
---are only panes and windows that keep their buffer, a new one next to them, which shows the same buffer as its
---neighbor until something is opened in it.
---@return integer win
function M.main_win()
  local current = vim.api.nvim_get_current_win()
  if is_free(current) then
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
  local thread = not sidebar and M.find("thread")
  local beside = sidebar or thread or current
  if is_float(beside) then
    beside = assert(vim.iter(vim.api.nvim_tabpage_list_wins(0)):find(function(win)
      return not is_float(win)
    end))
  end
  local width = vim.api.nvim_win_get_width(beside)
  local win = vim.api.nvim_open_win(vim.api.nvim_win_get_buf(beside), false, { split = thread and "left" or "right", win = beside })
  for _, name in ipairs(PANE_OPTIONS) do
    M.set_option(win, name, vim.api.nvim_get_option_value(name, { scope = "global" }))
  end
  M.set_option(win, "winfixwidth", false)
  M.set_option(win, "winfixheight", false)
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
    -- Tasks of one session are in the same buffer, where only this makes `<C-o>` go back to the one before.
    vim.cmd("normal! m'")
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
  M.set_option(win, "winfixbuf", false)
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

---Leave a pane, a floating window, or one that keeps its buffer, before something is opened.
function M.enter_main()
  local win = M.main_win()
  if win ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_set_current_win(win)
  end
end

---What `gf` does, for a pane: open the file or the URL at the cursor in the main window.
---@return boolean handled false if there is no such file
function M.goto_file()
  local ok, name = pcall(vim.fn.expand, "<cfile>")
  if not ok and not tostring(name):find("E446:", 1, true) then
    error(name, 0)
  end
  -- Without a name at the cursor, Neovim 0.13 raises E446, and older ones give an empty text.
  if not ok or name == "" then
    return false
  end
  if not name:match("^%a[%w+.-]*://") then
    local found = vim.fn.findfile(name, vim.bo.path, vim.v.count1)
    if found == "" then
      found = vim.fn.finddir(name, vim.bo.path, vim.v.count1)
    end
    if found == "" then
      return false
    end
    -- The other window can have a directory of its own.
    name = vim.fn.fnamemodify(found, ":p")
  end
  M.enter_main()
  vim.cmd.edit(vim.fn.fnameescape(name))
  return true
end

return M
