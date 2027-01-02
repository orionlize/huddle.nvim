---The channels of a directory as files: the last message of each, and the archive.
local channel_meta = require("huddle.channel_meta")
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

---@param msg table
---@return boolean whether it is something that was said and is still there; not for the internal steps of a workflow
function M.is_said(msg)
  return type(msg) == "table" and type(msg.text) == "string" and group_mod.is_public(msg)
end

---@param messages huddle.GroupMessage[]
---@return huddle.GroupMessage? the last thing that was said
function M.last_said(messages)
  for i = #messages, 1, -1 do
    if M.is_said(messages[i]) then
      return messages[i]
    end
  end
end

---Channels that the user has described. They are kept also without a message.
---@param cwd string
---@return string[] names, except the main one
function M.described(cwd)
  local out, dir = {}, channel_dir(cwd)
  for file, kind in vim.fs.dir(dir) do
    local name = kind == "file" and file:match("^(.*)%.meta%.json$")
    if name and channel_meta.load(dir .. "/" .. file).about then
      out[#out + 1] = decode(name)
    end
  end
  return out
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
  return from > 0 and M.last_said((group_mod.load_messages(path))) or nil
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
  -- Without an id, all its answers count as read.
  local meta = channel_meta.path(archived.path)
  if channel_meta.replace(channel_meta.path(path), { about = channel_meta.load(meta).about }) then
    vim.uv.fs_unlink(meta)
  end
  if name ~= archived.name then
    -- The sessions of its agents know the old name.
    local line = vim.json.encode({ from = "user", text = "/rename " .. name, renamed = archived.name, time = os.time() })
    pcall(vim.fn.writefile, { line }, path, "a")
  end
  return true
end

return M
