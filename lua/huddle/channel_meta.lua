---What a channel has besides its messages: what it is about, and how far the user has read. It is in a file next to the
---log, because the log is what channels are ordered by, and what agents read.
local util = require("huddle.util")

local M = {}

local VERSION = 1

M.MAX_ABOUT = 200

---@class huddle.ChannelMeta
---@field about? string
---@field read? integer id of the last answer that the user has seen; nil if this is not known
---@field unread? integer number of answers after that, for a channel that is not open

---@param log string file of the channel's messages
---@return string
function M.path(log)
  return (log:gsub("%.jsonl$", "")) .. ".meta.json"
end

---@param value any
---@return integer?
local function to_count(value)
  return type(value) == "number" and value >= 0 and math.floor(value) == value and value or nil
end

---@param path string
---@return huddle.ChannelMeta empty if there is no file, or it cannot be read
function M.load(path)
  if vim.fn.filereadable(path) ~= 1 then
    return {}
  end
  local ok, data = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
  end)
  if not ok or type(data) ~= "table" then
    util.log("channel_meta_unreadable", { path = path })
    return {}
  end
  return {
    about = type(data.about) == "string" and data.about ~= "" and data.about or nil,
    read = to_count(data.read),
    unread = to_count(data.unread),
  }
end

---@param path string
---@param meta huddle.ChannelMeta without anything in it, the file is removed
---@return boolean ok
function M.replace(path, meta)
  if next(meta) == nil then
    return not vim.uv.fs_stat(path) or vim.uv.fs_unlink(path) == true
  end
  -- Another Neovim can write at the same time.
  local tmp = string.format("%s.%d.tmp", path, vim.fn.getpid())
  local ok, res = pcall(function()
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p", tonumber("700", 8))
    local line = vim.json.encode({ version = VERSION, about = meta.about, read = meta.read, unread = meta.unread })
    return vim.fn.writefile({ line }, tmp) == 0 and vim.fn.rename(tmp, path) == 0
  end)
  if not (ok and res) then
    pcall(vim.fn.delete, tmp)
    util.log("channel_meta_unsaved", { path = path })
    return false
  end
  return true
end

---Change some fields. The others stay as they are in the file, where another Neovim may have changed them.
---@param path string
---@param change fun(meta: huddle.ChannelMeta)
---@return boolean ok, huddle.ChannelMeta meta
function M.update(path, change)
  local meta = M.load(path)
  local before = vim.deepcopy(meta)
  change(meta)
  if vim.deep_equal(before, meta) then
    return true, meta
  end
  return M.replace(path, meta), meta
end

---@param text string as written by the user
---@return string? about in one line; "" for none, string? err
function M.clean_about(text)
  text = vim.trim((text:gsub("[%s%c]+", " ")))
  local length = vim.fn.strchars(text)
  if length > M.MAX_ABOUT then
    return nil, string.format("this is too long: %d characters, and at most %d are possible", length, M.MAX_ABOUT)
  end
  return text
end

return M
