---The channels of a directory as files: the last message of each, the starred ones, and the archive.
local group_mod = require("huddle.group")

local M = {}

local TAIL_BYTES = 65536

---@param cwd string
---@return string
local function channel_dir(cwd)
  return (group_mod.log_path(cwd):gsub("%.jsonl$", ""))
end

---@param name string as in a file name
---@return string
local function decode(name)
  return (name:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

---@param cwd string
---@return table<string, boolean> by name
function M.starred(cwd)
  local ok, data = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(channel_dir(cwd) .. "/channels.json"), "\n"))
  end)
  local out = {}
  for _, name in ipairs(ok and type(data) == "table" and type(data.starred) == "table" and data.starred or {}) do
    out[name] = true
  end
  return out
end

---@param cwd string
---@param name string
---@param on boolean
---@return boolean ok
function M.set_starred(cwd, name, on)
  local all = M.starred(cwd)
  all[name] = on or nil
  local names = vim.tbl_keys(all)
  table.sort(names)
  local path = channel_dir(cwd) .. "/channels.json"
  local ok, res = pcall(function()
    vim.fn.mkdir(channel_dir(cwd), "p", tonumber("700", 8))
    return vim.fn.writefile({ vim.json.encode({ starred = names }) }, path .. ".tmp") == 0 and vim.fn.rename(path .. ".tmp", path) == 0
  end)
  return ok and res
end

---@param msg table
---@return boolean whether it is something that was said and is still there
function M.is_said(msg)
  return type(msg) == "table" and type(msg.text) == "string" and not msg.recalled and not group_mod.is_control(msg)
end

---The last message in a log. Only the end of the file is read, unless there is none in it.
---@param path string
---@return huddle.GroupMessage?
function M.last_message(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local size = file:seek("end")
  local from = math.max(0, size - TAIL_BYTES)
  file:seek("set", from)
  local lines = vim.split(file:read("*a") or "", "\n", { plain = true })
  file:close()
  for i = #lines, from > 0 and 2 or 1, -1 do
    local ok, msg = pcall(vim.json.decode, lines[i])
    if ok and M.is_said(msg) then
      return msg
    end
  end
  return from > 0 and vim.iter(group_mod.load_messages(path)):filter(M.is_said):last() or nil
end

---@class huddle.ArchivedChannel
---@field path string
---@field name string channel it was
---@field time string when it was archived, such as "2026-12-25 23:14"

---@param cwd string
---@return huddle.ArchivedChannel[] newest first
function M.archives(cwd)
  local out, dir = {}, channel_dir(cwd) .. "/archive"
  for file, kind in vim.fs.dir(dir) do
    local name, y, m, d, hour, min, sec = file:match("^(.+)%-(%d%d%d%d)(%d%d)(%d%d)%-(%d%d)(%d%d)(%d%d)%-?%d*%.jsonl$")
    if kind == "file" and name then
      out[#out + 1] = {
        path = dir .. "/" .. file,
        name = decode(name),
        time = string.format("%s-%s-%s %s:%s", y, m, d, hour, min),
        order = y .. m .. d .. hour .. min .. sec .. file,
      }
    end
  end
  table.sort(out, function(a, b)
    return a.order > b.order
  end)
  return out
end

---Make a channel of an archived one again.
---@param cwd string
---@param archived huddle.ArchivedChannel
---@param name string valid name of a channel
---@return boolean, string? err
function M.restore(cwd, archived, name)
  local path = group_mod.log_path(cwd, name)
  if vim.uv.fs_stat(path) then
    return false, "there is a channel " .. name .. " already"
  end
  local ok, err = vim.uv.fs_rename(archived.path, path)
  if not ok then
    return false, "could not restore: " .. tostring(err)
  end
  if name ~= archived.name then
    -- The sessions of its agents know the old name.
    local line = vim.json.encode({ from = "user", text = "/rename " .. name, renamed = archived.name, time = os.time() })
    pcall(vim.fn.writefile, { line }, path, "a")
  end
  return true
end

return M
