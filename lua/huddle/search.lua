---Searches the messages of all channels of a directory, also of the archived ones.
local channels = require("huddle.channels")
local group_mod = require("huddle.group")

local M = {}

M.MAX_RESULTS = 200

local UNITS = { h = 3600, d = 86400, w = 7 * 86400 }

---@param text string `2026-12-25`, or how long ago: `12h`, `3d`, `2w`
---@param is_end boolean the day counts to its end
---@return integer? time
local function parse_time(text, is_end)
  local y, m, d = text:match("^(%d%d%d%d)%-(%d%d?)%-(%d%d?)$")
  if y then
    local day = { year = tonumber(y), month = tonumber(m), day = tonumber(d) + (is_end and 1 or 0), hour = 0 }
    local date = os.date("*t", os.time({ year = day.year, month = day.month, day = tonumber(d), hour = 12 }))
    if date.month ~= day.month or date.day ~= tonumber(d) then
      return nil
    end
    return os.time(day) - (is_end and 1 or 0)
  end
  local count, unit = text:match("^(%d+)([hdw])$")
  return count and os.time() - tonumber(count) * UNITS[unit] or nil
end

---@class huddle.SearchQuery
---@field words string[] in lower case; a message has to have all of them
---@field from? string agent, or "user"
---@field channel? string
---@field since? integer
---@field until_? integer

---@param text string words, and `from:`, `in:`, `since:`, `until:`
---@return huddle.SearchQuery? query, string? err
function M.parse(text)
  local query = { words = {} }
  for word in text:gmatch("%S+") do
    local key, value = word:match("^(%a+):(.*)$")
    if key == "from" or key == "in" or key == "since" or key == "until" then
      if value == "" then
        return nil, key .. ": needs a value right after the colon"
      elseif key == "from" then
        value = value:gsub("^@", "")
        query.from = vim.fn.tolower((value == "me" or value == "you") and "user" or value)
      elseif key == "in" then
        local name, err = group_mod.channel_name(value)
        if not name then
          return nil, err
        end
        query.channel = name
      else
        local time = parse_time(value, key == "until")
        if not time then
          return nil, string.format('"%s" is no time; use 2026-12-25, or 12h, 3d, 2w for how long ago', value)
        end
        query[key == "until" and "until_" or key] = time
      end
    else
      query.words[#query.words + 1] = vim.fn.tolower(word)
    end
  end
  if #query.words == 0 and not (query.from or query.channel or query.since or query.until_) then
    return nil, "say what to search: /search parser from:dev since:3d"
  end
  return query
end

---@param msg huddle.GroupMessage
---@param query huddle.SearchQuery
---@return boolean
local function matches(msg, query)
  local from = msg.by or msg.from
  if query.from and vim.fn.tolower(from) ~= query.from and vim.fn.tolower((from:gsub("#%d+$", ""))) ~= query.from and vim.fn.tolower(msg.provider or "") ~= query.from then
    return false
  elseif (query.since or query.until_) and not msg.time then
    return false
  elseif (query.since and msg.time < query.since) or (query.until_ and msg.time > query.until_) then
    return false
  end
  local text = #query.words > 0 and vim.fn.tolower(group_mod.public_text(msg)) or ""
  return vim.iter(query.words):all(function(word)
    return text:find(word, 1, true) ~= nil
  end)
end

---The line of a message that has the first word.
---@param text string
---@param words string[]
---@return string
local function snippet(text, words)
  local found
  for line in vim.gsplit(text, "\n", { plain = true }) do
    line = vim.trim(line)
    if line ~= "" and (not found or (words[1] and vim.fn.tolower(line):find(words[1], 1, true))) then
      found = line
      if not words[1] or vim.fn.tolower(line):find(words[1], 1, true) then
        break
      end
    end
  end
  found = found or ""
  local at = words[1] and vim.fn.tolower(found):find(words[1], 1, true)
  local start = at and math.max(0, vim.fn.charidx(found, math.min(at, #found) - 1) - 40) or 0
  local cut = vim.fn.strcharpart(found, start, 120)
  return (start > 0 and "..." or "") .. cut .. (vim.fn.strchars(found) > start + 120 and "..." or "")
end

---@class huddle.SearchResult
---@field channel string
---@field archived? huddle.ArchivedChannel
---@field msg huddle.GroupMessage
---@field index integer number of the message in its channel
---@field label string

---@param cwd string
---@param query huddle.SearchQuery
---@return huddle.SearchResult[] newest first, boolean more whether there are more than MAX_RESULTS
function M.run(cwd, query)
  local out = {}
  local function look(path, name, archived)
    if query.channel and query.channel ~= name then
      return
    end
    for i, msg in ipairs(group_mod.load_messages(path)) do
      if channels.is_said(msg) and matches(msg, query) then
        local who = msg.id and string.format("%s #r%d", msg.from, msg.id) or msg.by or "You"
        local where = "#" .. name .. (archived and " (archived)" or "")
        local time = msg.time and os.date("%Y-%m-%d %H:%M", msg.time) or "no time"
        out[#out + 1] = {
          channel = name,
          archived = archived,
          msg = msg,
          index = i,
          label = table.concat({ where, time, who, snippet(group_mod.public_text(msg), query.words) }, " · "),
        }
      end
    end
  end
  for _, name in ipairs(vim.list_extend({ group_mod.MAIN }, group_mod.saved_channels(cwd))) do
    look(group_mod.log_path(cwd, name), name)
  end
  for _, archived in ipairs(channels.archives(cwd)) do
    look(archived.path, archived.name, archived)
  end
  for i, result in ipairs(out) do
    result.order = i
  end
  table.sort(out, function(a, b)
    local left, right = a.msg.time or 0, b.msg.time or 0
    if left ~= right then
      return left > right
    end
    return a.order > b.order
  end)
  local more = #out > M.MAX_RESULTS
  return vim.list_slice(out, 1, M.MAX_RESULTS), more
end

---Show an archived channel, without making it a channel again.
---@param result huddle.SearchResult
function M.show_archived(result)
  local lines, row = { "# Huddle · #" .. result.channel .. " · archived " .. result.archived.time, "", "/restore makes it a channel again", "" }, 1
  for i, msg in ipairs(group_mod.load_messages(result.archived.path)) do
    if channels.is_said(msg) then
      if i == result.index then
        row = #lines + 1
      end
      local who = msg.id and string.format("%s · #r%d", msg.from, msg.id) or msg.by or "You"
      lines[#lines + 1] = "## " .. who .. (msg.time and os.date(" · %Y-%m-%d %H:%M", msg.time) or "")
      vim.list_extend(lines, vim.split(group_mod.public_text(msg), "\n", { plain = true }))
      lines[#lines + 1] = ""
    end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  vim.cmd("botright split")
  vim.api.nvim_win_set_buf(0, buf)
  vim.api.nvim_win_set_cursor(0, { row, 0 })
  vim.cmd("normal! zt")
  vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = buf, silent = true, desc = "huddle: close" })
end

return M
