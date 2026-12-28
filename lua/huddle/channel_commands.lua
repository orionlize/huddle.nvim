---Slash commands about how a channel is shown, found, and kept.
local channels = require("huddle.channels")
local group_mod = require("huddle.group")
local search = require("huddle.search")
local util = require("huddle.util")
local workflows = require("huddle.workflows")

local M = {}

---@param title string
---@param lines string[]
local function show_scratch(title, lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  vim.cmd("botright split")
  vim.api.nvim_win_set_buf(0, buf)
  vim.wo[0][0].winbar = " " .. util.escape_statusline(title)
  vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = buf, silent = true, desc = "huddle: close" })
end

---Choose an archived channel to restore.
---@param cwd string
---@param open fun(name: string)
function M.select_archived(cwd, open)
  local list = channels.archives(cwd)
  if #list == 0 then
    util.notify("there is no archived channel", vim.log.levels.INFO)
    return
  end
  vim.ui.select(list, {
    prompt = "Restore",
    format_item = function(item)
      local last = channels.last_message(item.path)
      return string.format("#%s · archived %s%s", item.name, item.time, last and " — " .. M.one_line(last) or "")
    end,
  }, function(item)
    if not item then
      return
    end
    local function restore(name)
      local ok, err = channels.restore(cwd, item, name)
      if not ok then
        util.notify(err or "could not restore", vim.log.levels.WARN)
        return
      end
      open(name)
    end
    if item.name ~= group_mod.MAIN and not M.is_taken(cwd, item.name) then
      restore(item.name)
      return
    end
    -- Another channel has the name by now.
    vim.ui.input({ prompt = string.format("#%s exists. Restore as: ", item.name), default = item.name .. "-" .. item.time:sub(1, 10) }, function(text)
      if not text or vim.trim(text) == "" then
        return
      end
      local name, err = group_mod.channel_name(text)
      if not name or name == group_mod.MAIN or M.is_taken(cwd, name) then
        util.notify(err or ("there is a channel " .. tostring(name) .. " already"), vim.log.levels.WARN)
        return
      end
      restore(name)
    end)
  end)
end

---@param cwd string
---@param name string
---@return boolean whether there is such a channel, saved or only open
function M.is_taken(cwd, name)
  return vim.iter(require("huddle.view").channels(cwd)):any(function(channel)
    return channel.name == name
  end)
end

---@param msg huddle.GroupMessage
---@return string
function M.one_line(msg)
  local text, cut = util.truncate_chars(vim.trim((group_mod.public_text(msg):gsub("%s+", " "))), 60)
  return (msg.from == "user" and "You" or msg.from) .. ": " .. text .. (cut and "..." or "")
end

---Commands by name. `home` is the view of the channel, `rest` what follows the command. `later` runs a function when the
---prompt has been cleared.
---@type table<string, fun(home: huddle.View, rest: string, later: fun(fn: fun())): boolean, string?>
M.commands = {}

---Commands that are gone, and what to use instead. Without this they would be sent as messages.
---@type table<string, string>
M.REPLACED = {
  bots = "/tasks lists the agents too",
  resume = "/retry also continues paused tasks",
  star = "channels are listed by when they were last used",
}

function M.commands.focus(home, rest, later)
  local name, err
  if vim.trim(rest) == "" and home._focus then
    name = "all"
  else
    name, err = home.session:one_named("focus", rest)
  end
  if not name then
    return false, err
  end
  later(function()
    home:show()
    home:set_focus(name ~= "all" and name or nil)
  end)
  return true
end

function M.commands.context(home, rest, later)
  local name, err = home.session:one_named("context", rest)
  if not name or name == "all" then
    return false, err or "/context takes one agent"
  end
  later(function()
    local preview = home.session:preview_context(name)
    local lines = { "# Context of " .. name, "" }
    for _, fact in ipairs(preview.facts) do
      lines[#lines + 1] = fact:match("^%s") and fact or "- " .. fact
    end
    vim.list_extend(lines, { "", "# Prompt", "" })
    vim.list_extend(lines, vim.split(preview.prompt, "\n", { plain = true }))
    show_scratch("Context of " .. name .. " in #" .. home._channel .. " · q closes", lines)
  end)
  return true
end

---Commands in the order of /help. What they do is in the list for completion.
local HELP_SECTIONS = {
  { "Agents", { "add", "focus", "context", "reset", "remove" } },
  { "Tasks", { "workflow", "tasks", "cancel", "retry" } },
  { "Messages", { "reply", "search", "pin", "unpin", "recall" } },
  { "Channels", { "channel", "fork", "handoff", "rename", "clear", "archive", "restore" } },
  { "Help", { "help" } },
}

local HELP_SYNTAX = {
  { "@name task", "Start a task in a fresh session. Use /reply #r12 to continue a session" },
  { "after:name", "Wait for earlier tasks of the named agent and receive their answers" },
  { "#r1", "Refer to an answer, so that the agent gets it" },
  { "role: model: effort:", "Settings of a new agent, after its name in /add" },
  { "text without @name", "A note that the agents see with their next task" },
}

---@return string[]
function M.help_lines()
  local entries = {}
  for _, entry in ipairs(require("huddle.completion").get_builtin_commands("group")) do
    entries[entry.name] = entry
  end
  local width = 34
  local lines = { "# Channel commands", "", "[ ] is optional, | means one or the other, @topic is the name of an agent." }
  local function section(title, items)
    vim.list_extend(lines, { "", "## " .. title, "" })
    for _, item in ipairs(items) do
      -- Indented as code, so that Markdown does not hide or change anything.
      if #item[1] > width then
        lines[#lines + 1] = "    " .. item[1]
        lines[#lines + 1] = "    " .. (" "):rep(width + 2) .. item[2]
      else
        lines[#lines + 1] = "    " .. item[1] .. (" "):rep(width + 2 - #item[1]) .. item[2]
      end
    end
  end
  for _, part in ipairs(HELP_SECTIONS) do
    section(part[1], vim.tbl_map(function(name)
      local entry = entries[name]
      return { "/" .. name .. (entry.argument_hint and " " .. entry.argument_hint or ""), entry.description }
    end, part[2]))
  end
  section("In a message", HELP_SYNTAX)
  return lines
end

function M.commands.help(_, rest, later)
  if rest ~= "" then
    return false, "/help takes no arguments; it explains all commands"
  end
  later(function()
    show_scratch("Channel commands · q closes", M.help_lines())
  end)
  return true
end

function M.commands.reset(home, rest)
  return home.session:reset_named(rest)
end

function M.commands.reply(home, rest)
  local target, body = rest:match("^(%S+)%s+(.+)$")
  if target and (target:match("^@.+$") or target:match("^#t%d+$")) then
    return home.session:reply_running(target, body)
  end
  local id, text = rest:match("^#?r(%d+)%s+(.+)$")
  if not id then
    return false, "name the answer or running task: /reply #r3|@name|#t5 text"
  end
  return home.session:reply(tonumber(id), text)
end

function M.commands.search(home, rest, later)
  local query, err = search.parse(rest)
  if not query then
    return false, err
  end
  local results, more = search.run(home._cwd, query)
  if #results == 0 then
    return false, "nothing found"
  end
  later(function()
    vim.ui.select(results, {
      prompt = more and string.format("The last %d messages found", #results) or string.format("%d found", #results),
      format_item = function(result)
        return result.label
      end,
    }, function(result)
      if not result then
        return
      elseif result.archived then
        search.show_archived(result)
        return
      end
      local view = require("huddle.view").open_channel({ cwd = home._cwd, channel = result.channel })
      if view then
        view:goto_message(result.msg)
      end
    end)
  end)
  return true
end

function M.commands.workflow(home, rest, later)
  local only = (rest .. " "):match("^stats%s+(%S*)%s*$")
  if only and not vim.tbl_contains(workflows.names(), "stats") then
    local lines, err = workflows.stats(home.session, only ~= "" and only or nil)
    if not lines then
      return false, err
    end
    later(function()
      show_scratch("Workflows in #" .. home._channel .. " · q closes", lines)
    end)
    return true
  end
  if rest ~= "" then
    return workflows.run(home.session, rest)
  elseif #workflows.names() == 0 then
    return false, "there is no workflow; define one under workflows in setup()"
  end
  later(function()
    vim.ui.select(workflows.names(), {
      prompt = "Workflow",
      format_item = function(name)
        local description = (workflows.get(name) or {}).description
        return string.format("%s — %s%s", name, description and description .. " · " or "", workflows.summary(name))
      end,
    }, function(name)
      if name and not home._closed then
        home:show()
        home:append_prompt_text("/workflow " .. name .. " ")
        home:focus_prompt(true)
      end
    end)
  end)
  return true
end

function M.commands.rename(home, rest)
  local name = group_mod.channel_name(rest)
  if name and name ~= home._channel and M.is_taken(home._cwd, name) then
    return false, "there is a channel " .. name .. " already"
  end
  local ok, err = home.session:rename(rest)
  if not ok then
    return false, err
  end
  home:set_channel_name(home.session.channel)
  return true
end

function M.commands.fork(home, rest, later)
  local name, err
  if rest == "" then
    local n = 1
    repeat
      name = home._channel .. "-fork" .. (n > 1 and "-" .. n or "")
      n = n + 1
    until not M.is_taken(home._cwd, name)
    name, err = group_mod.channel_name(name)
  else
    name, err = group_mod.channel_name(rest)
  end
  if not name then
    return false, err
  elseif M.is_taken(home._cwd, name) then
    return false, "there is a channel " .. name .. " already"
  end
  local group = home.session
  local running, waiting = group:task_counts()
  local ok
  ok, err = group:fork(name)
  if not ok then
    return false, err
  end
  later(function()
    require("huddle.view").open_channel({ cwd = home._cwd, channel = name })
    if running + waiting > 0 then
      util.notify(string.format("unfinished tasks stay in #%s; #%s has only their messages", home._channel, name), vim.log.levels.INFO)
    end
  end)
  return true
end

function M.commands.archive(home, rest, later)
  local group = home.session
  if rest ~= "" then
    return false, "/archive takes no arguments; it archives this channel"
  elseif home._channel == group_mod.MAIN then
    return false, "main cannot be archived; /clear archives its messages"
  elseif #group._tasks > 0 then
    return false, "there are unfinished tasks; wait, or give them up with /cancel all"
  elseif not vim.iter(group.messages):any(channels.is_said) then
    return false, "there is nothing in this channel to archive"
  end
  later(function()
    home:archive()
  end)
  return true
end

function M.commands.restore(home, rest, later)
  if rest ~= "" then
    return false, "/restore takes no arguments; it lists the archived channels"
  elseif #channels.archives(home._cwd) == 0 then
    return false, "there is no archived channel"
  end
  later(function()
    M.select_archived(home._cwd, function(name)
      require("huddle.view").open_channel({ cwd = home._cwd, channel = name })
    end)
  end)
  return true
end

return M
