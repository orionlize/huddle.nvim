---Saves the unfinished tasks of a channel next to its messages, so that they can go on after a restart.
local util = require("huddle.util")

local M = {}

local VERSION = 1

---@class huddle.SavedTasks
---@field version integer
---@field pid integer Neovim that runs the tasks
---@field server string address of that Neovim; "" if it has none
---@field last_id integer id of the last answer when this was saved
---@field tasks table[]

---@param log string file of the channel's messages
---@return string
function M.path(log)
  return (log:gsub("%.jsonl$", "")) .. ".tasks.json"
end

---Whether another Neovim that still runs has written the file. A process id alone can belong to something else by now.
---@param data huddle.SavedTasks
---@return boolean
local function is_foreign(data)
  if type(data.pid) ~= "number" or data.pid == vim.fn.getpid() or vim.uv.kill(data.pid, 0) ~= 0 then
    return false
  elseif type(data.server) ~= "string" or data.server == "" then
    return true
  end
  local ok, chan = pcall(vim.fn.sockconnect, data.server:match(":%d+$") and "tcp" or "pipe", data.server)
  if ok and chan > 0 then
    vim.fn.chanclose(chan)
    return true
  end
  return false
end

---@param path string
---@return huddle.SavedTasks? data, boolean foreign another Neovim has the channel open and works on these tasks
---@return string? kept where the file is now, if it could not be read
function M.load(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil, false
  end
  local ok, data = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
  end)
  if not ok or type(data) ~= "table" or data.version ~= VERSION or type(data.tasks) ~= "table" then
    util.log("tasks_unreadable", { path = path })
    -- Out of the way of the next save.
    local kept = path .. ".broken"
    return nil, false, vim.uv.fs_rename(path, kept) and kept or path
  end
  return data, is_foreign(data)
end

---@param path string
---@param tasks table[] an empty list removes the file
---@param last_id integer
---@return boolean ok, boolean? foreign true if nothing was written because the file belongs to another Neovim
function M.save(path, tasks, last_id)
  local _, foreign = M.load(path)
  if foreign then
    return false, true
  end
  if #tasks == 0 then
    return not vim.uv.fs_stat(path) or vim.uv.fs_unlink(path) == true
  end
  local ok, res = pcall(function()
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p", tonumber("700", 8))
    -- Written to a new file first: a failure must not cost the tasks saved before.
    local tmp = path .. ".tmp"
    local line = vim.json.encode({ version = VERSION, pid = vim.fn.getpid(), server = vim.v.servername, last_id = last_id, tasks = tasks })
    return vim.fn.writefile({ line }, tmp) == 0 and vim.fn.rename(tmp, path) == 0
  end)
  return ok and res
end

return M
