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

---Whether another process has the id of the Neovim that wrote the file. It can be something else by now.
---@param data huddle.SavedTasks
---@return boolean
function M.may_be_foreign(data)
  return type(data.pid) == "number" and data.pid ~= vim.fn.getpid() and vim.uv.kill(data.pid, 0) == 0
end

---Whether another Neovim that still runs has written the file.
---@param data huddle.SavedTasks
---@return boolean
local function is_foreign(data)
  if not M.may_be_foreign(data) then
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

-- Entries refer to one another by position. Skipping a damaged one could
-- release a dependent task or make it wait for a different agent.
local function valid_snapshot(data)
  if type(data) ~= "table" or data.version ~= VERSION or not vim.islist(data.tasks) then
    return false
  end
  local last = data.last_id
  if last ~= nil and (type(last) ~= "number" or last < 0 or last % 1 ~= 0) then
    return false
  end
  local users, ready = {}, {}
  for i, task in ipairs(data.tasks) do
    if type(task) ~= "table" or type(task.name) ~= "string"
      or (task.state ~= "queued" and task.state ~= "running" and task.state ~= "over") then
      return false
    end
    -- Completed answers in old channel logs may have no provider.
    if type(task.provider) ~= "string" and not (task.provider == nil and task.state == "over" and task.outcome == "done") then
      return false
    end
    for _, field in ipairs({ "thread", "part", "mention", "bot", "detail" }) do
      if task[field] ~= nil and type(task[field]) ~= "string" then
        return false
      end
    end
    for _, field in ipairs({ "deps", "dropped_for", "joined", "refs", "after" }) do
      if task[field] ~= nil and not vim.islist(task[field]) then
        return false
      end
    end
    for _, field in ipairs({ "deps", "dropped_for" }) do
      for _, id in ipairs(task[field] or {}) do
        if type(id) ~= "number" or id % 1 ~= 0 or id < 1 or id > #data.tasks or id == i then
          return false
        end
        if field == "deps" then
          users[id] = (users[id] or 0) + 1
        end
      end
    end
    local session = task.session
    if session ~= nil and (type(session) ~= "table" or type(session.name) ~= "string" or type(session.id) ~= "string"
      or (session.refs ~= nil and not vim.islist(session.refs))
      or (session.read_msgs ~= nil and not vim.islist(session.read_msgs))) then
      return false
    end
  end
  -- Peel off tasks that no other task waits for. A cycle would make
  -- recursive dependency checks overflow the stack on /retry.
  for i in ipairs(data.tasks) do
    if not users[i] then ready[#ready + 1] = i end
  end
  for _, i in ipairs(ready) do
    for _, id in ipairs(data.tasks[i].deps or {}) do
      users[id] = users[id] - 1
      if users[id] == 0 then ready[#ready + 1] = id end
    end
  end
  return #ready == #data.tasks
end

---@param path string
---@return boolean ok, huddle.SavedTasks|any data
local function read(path)
  local ok, data = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true } })
  end)
  return ok and valid_snapshot(data), data
end

---The saved tasks, only to show them: unlike load(), this leaves a damaged file where it is, and asks no other Neovim.
---@param path string
---@return huddle.SavedTasks?
function M.peek(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil
  end
  local ok, data = read(path)
  return ok and data or nil
end

---@param path string
---@return huddle.SavedTasks? data, boolean foreign another Neovim has the channel open and works on these tasks
---@return string? kept where the file is now, if it could not be read
function M.load(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil, false
  end
  local ok, data = read(path)
  if not ok then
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
  local _, foreign, kept = M.load(path)
  if foreign then
    return false, true
  elseif kept == path then
    return false -- The damaged file could not be moved out of the way.
  end
  if #tasks == 0 then
    return not vim.uv.fs_stat(path) or vim.uv.fs_unlink(path) == true
  end
  local tmp = string.format("%s.%d.tmp", path, vim.fn.getpid())
  local ok, res = pcall(function()
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p", tonumber("700", 8))
    -- Written to a new file first: a failure must not cost the tasks saved before.
    local line = vim.json.encode({ version = VERSION, pid = vim.fn.getpid(), server = vim.v.servername, last_id = last_id, tasks = tasks })
    return vim.fn.writefile({ line }, tmp) == 0 and vim.fn.rename(tmp, path) == 0
  end)
  if not (ok and res) then
    vim.uv.fs_unlink(tmp)
    return false
  end
  return true
end

return M
