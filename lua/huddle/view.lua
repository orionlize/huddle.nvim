local changes = require("huddle.changes")
local channel_commands = require("huddle.channel_commands")
local channel_meta = require("huddle.channel_meta")
local channels_mod = require("huddle.channels")
local completion_blink = require("huddle.completion.blink")
local config = require("huddle.config")
local group_mod = require("huddle.group")
local permission = require("huddle.permission")
local providers = require("huddle.providers")
local render = require("huddle.render")
local session_mod = require("huddle.session")
local util = require("huddle.util")
local windows = require("huddle.windows")

local M = {}

local sep_ns = vim.api.nvim_create_namespace("huddle_boundary")
local hl_ns = vim.api.nvim_create_namespace("huddle_highlights")
local anim_ns = vim.api.nvim_create_namespace("huddle_anim")
local rail_ns = vim.api.nvim_create_namespace("huddle_rails")
local prompt_ns = vim.api.nvim_create_namespace("huddle_prompt")

---@type table<integer, huddle.View>
local views_by_buf = {}
---@type integer?
local last_buf = nil
local view_seq = 0

---@class huddle.View
---@field buf integer
---@field session huddle.Session|huddle.Group
---@field private _group? boolean
---@field private _channel? string name of the channel that this view shows
---@field private _edit? { msg: huddle.GroupMessage, draft: string } channel: the sent message that is in the prompt, and what was there before
---@field private _logs table<huddle.Session, huddle.View> channel: views of the agents' sessions
---@field private _saved_logs table<string, { url: string, view?: huddle.View, session?: huddle.Session }> channel: agents' sessions of earlier runs, by session id
---@field private _goto_output? string answer to show once the resumed session is loaded
---@field private _log_of? huddle.View the channel whose agent this view shows
---@field private _provider_name string
---@field private _resolved table
---@field private _cwd? string
---@field private _auth_hint? string
---@field private _sep_mark? integer
---@field private _protected_end_row integer
---@field private _last_prompt_lines string[]
---@field private _internal_edit integer
---@field private _restore_pending boolean
---@field private _restore_snap boolean
---@field private _ranges huddle.BlockRange[]
---@field private _anim_targets huddle.AnimTarget[]
---@field private _titles huddle.Title[]
---@field private _title_marks table<huddle.Title, integer>
---@field private _hinted? huddle.Title title that shows the keys for the message at the cursor
---@field private _rails table<integer, string>
---@field private _agent_groups table<string, string>
---@field private _width? integer the transcript was rendered for
---@field private _anim_frame integer
---@field private _anim_timer? uv.uv_timer_t
---@field private _anim_running boolean
---@field private _timer? uv.uv_timer_t
---@field private _dirty boolean
---@field private _closed boolean
---@field private _initial_prompt? string
---@field private _unloaded_prompt? string[] the unsent prompt, from when the buffer is unloaded until it is set up again
---@field private _relist? boolean the buffer was unloaded, and is listed again when it is shown
---@field private _tasks_panel? { win: integer, close: fun(), refresh: fun() } the window of `/tasks`
---@field private _open table<string, true> channel: runs of workflows, and their messages and tasks, that are not folded
---@field private _focus? string channel: the only agent that is shown
---@field private _read_seq integer channel: `seq` of the last task that the user has seen
---@field private _drawn_seq integer channel: `seq` of the last task that was over when the visible channel was drawn. Later than `_read_seq` if the focus hides answers
---@field private _unread? { id: string, count: integer } channel: where the unread answers start
---@field private _hinted_line? boolean whether the keys in the hinted title are those for its own line
---@field private _unseen? boolean a turn ended while the chat was not visible
local View = {}
View.__index = View

---@param buf integer
---@return huddle.View?
function M.get(buf)
  return views_by_buf[buf]
end

---@return huddle.View?
function M.current_or_last()
  local cur = vim.api.nvim_get_current_buf()
  if views_by_buf[cur] then
    return views_by_buf[cur]
  end
  if last_buf and views_by_buf[last_buf] and vim.api.nvim_buf_is_valid(last_buf) then
    return views_by_buf[last_buf]
  end
  for buf, view in pairs(views_by_buf) do
    if vim.api.nvim_buf_is_valid(buf) and not view._log_of then
      return view
    end
  end
  return nil
end

---Go to a chat that needs an answer, or else to one that finished while it was not visible. If there is none, open a
---channel with new answers.
---@param cwd? string directory of the channels that are not open
---@return boolean
function M.goto_waiting(cwd)
  local cur = vim.api.nvim_get_current_buf()
  local target, target_rank
  for buf, view in pairs(views_by_buf) do
    if buf ~= cur and not view._log_of and vim.api.nvim_buf_is_valid(buf) then
      local rank = #view.session.pending_permissions > 0 and 0 or ((view._unseen or view:unread_count() > 0) and 1 or nil)
      if rank and (not target or rank < target_rank or (rank == target_rank and buf < target)) then
        target, target_rank = buf, rank
      end
    end
  end
  if not target then
    local closed = vim.iter(M.channels(cwd)):find(function(channel)
      return not channel.open and channel.unread > 0
    end)
    if closed then
      return M.open_channel({ cwd = cwd, channel = closed.name }) ~= nil
    end
    util.notify("no other chat is waiting for you", vim.log.levels.INFO)
    return false
  end
  local win = vim.fn.win_findbuf(target)[1]
  if win then
    vim.api.nvim_set_current_win(win)
  else
    windows.enter_main()
    if not pcall(vim.api.nvim_set_current_buf, target) then
      vim.cmd("sbuffer " .. target)
    end
  end
  if views_by_buf[target]:unread_count() > 0 then
    -- It was visible already, but the focus hides them.
    views_by_buf[target]:_show_unread()
  end
  return true
end

---@param provider_name string
---@param preferred_buf? integer
---@return huddle.View?
function M.find_running(provider_name, preferred_buf)
  local function is_usable(view)
    return view
      and not view._closed
      and view.session
      and view.session.provider_name == provider_name
      and view.session:is_started()
      and view.session.driver
      and view.session.driver:is_running()
      and type(view.session.driver.list_sessions) == "function"
  end

  if preferred_buf and vim.api.nvim_buf_is_valid(preferred_buf) and is_usable(views_by_buf[preferred_buf]) then
    return views_by_buf[preferred_buf]
  end
  if last_buf and vim.api.nvim_buf_is_valid(last_buf) and is_usable(views_by_buf[last_buf]) then
    return views_by_buf[last_buf]
  end
  for buf, view in pairs(views_by_buf) do
    if vim.api.nvim_buf_is_valid(buf) and is_usable(view) then
      return view
    end
  end
  return nil
end

---@param buf integer
local function set_buf_options(buf)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = true
  vim.b[buf].huddle = true
end

---Set up a chat buffer without showing it.
---@param buf integer
---@param buf_name string
---@param fields table initial fields of the view
---@param warm_client? table
---@return huddle.View
local function attach_view(buf, buf_name, fields, warm_client)
  set_buf_options(buf)
  pcall(vim.api.nvim_buf_set_name, buf, buf_name)

  local self = setmetatable({
    buf = buf,
    session = nil,
    _sep_mark = nil,
    _protected_end_row = 4,
    _last_prompt_lines = { "" },
    _internal_edit = 0,
    _restore_pending = false,
    _restore_snap = false,
    _ranges = {},
    _open = {},
    _anim_targets = {},
    _titles = {},
    _title_marks = {},
    _rails = {},
    _agent_groups = {},
    _anim_frame = 0,
    _anim_timer = nil,
    _anim_running = false,
    _timer = nil,
    _dirty = false,
    _closed = false,
    _logs = {},
    _saved_logs = {},
    _read_seq = 0,
    _drawn_seq = 0,
  }, View)
  for key, value in pairs(fields) do
    self[key] = value
  end

  self.session = self:_create_session(warm_client)
  views_by_buf[buf] = self

  -- Initialize empty structure before switching window in
  self:_init_buffer()
  self:_setup_keymaps()
  self:_setup_autocmds()
  self:_setup_buf_guard()
  return self
end

---Show a chat in the current window. The log of a thread can stay in its split, but nothing replaces the sidebar.
---@param buf integer
local function show_buf(buf)
  if windows.pane() == "sidebar" then
    windows.enter_main()
  end
  if views_by_buf[buf] then
    views_by_buf[buf]:_restore_buffer()
  end
  vim.api.nvim_set_current_buf(buf)
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
end

---Leave room for the bar at the left in lines that wrap. Only for this buffer in the window.
local function indent_wrapped_lines()
  vim.wo[0][0].showbreak = "  "
end

---@param buf? integer buffer to use instead of a new one
---@param name string shown in the buffer name
---@param fields table initial fields of the view
---@param opts { load_session_id?: string, warm_client?: table, buf_name?: string }
---@return huddle.View
local function create_view(buf, name, fields, opts)
  view_seq = view_seq + 1
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(true, true)
  end
  local self = attach_view(buf, opts.buf_name or string.format("huddle://%s/%d", name, view_seq), fields, opts.warm_client)
  last_buf = buf
  show_buf(buf)

  if self._group and not self._unread then
    -- In an autocommand, the one for the window does not run.
    self:_show_unread()
  else
    self:render_now()
  end
  if self._initial_prompt then
    self:append_prompt_text(self._initial_prompt)
    self._initial_prompt = self:get_prompt_text()
  end
  if not self._unread then
    self:focus_prompt(false)
  end
  completion_blink.register()

  self.session:start(opts.load_session_id)
  return self
end

---@param opts? { provider?: string, cwd?: string, load_session_id?: string, buf?: integer, warm_client?: table, overrides?: table, initial_prompt?: string, buf_name?: string, goto_output?: string, stay?: boolean } `stay`: also in the split of a thread
---@return huddle.View?
function M.open(opts)
  opts = opts or {}
  render.setup_highlights()

  local function discard_warm()
    if opts.warm_client and type(opts.warm_client.discard) == "function" then
      opts.warm_client:discard()
      opts.warm_client = nil
    end
  end

  local buf = opts.buf
  if buf and views_by_buf[buf] and (views_by_buf[buf]._group or views_by_buf[buf]._log_of) then
    buf = nil
  end
  if buf and vim.api.nvim_buf_is_valid(buf) and views_by_buf[buf] then
    local existing = views_by_buf[buf]
    if existing:load_session(opts) then
      return existing
    end
    return nil
  end
  -- Never hijack special plugin/UI buffers (e.g. snacks_dashboard, help, terminal, quickfix).
  if buf and (not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "") then
    buf = nil
  end

  local provider_name, provider_cfg = config.get_provider(opts.provider)
  if not provider_cfg then
    discard_warm()
    util.notify("unknown provider: " .. tostring(provider_name), vim.log.levels.ERROR)
    return nil
  end
  if opts.overrides then
    provider_cfg = vim.tbl_extend("force", provider_cfg, opts.overrides)
  end

  local resolved, resolve_err = providers.resolve(provider_name, provider_cfg)
  if not resolved then
    discard_warm()
    util.notify(resolve_err or ("failed to resolve provider: " .. tostring(provider_name)), vim.log.levels.ERROR)
    return nil
  end

  if not opts.stay then
    windows.enter_main()
  end
  return create_view(buf, provider_name, {
    _provider_name = provider_name,
    _resolved = resolved,
    _cwd = opts.cwd or resolved.cwd,
    _auth_hint = resolved.auth_hint,
    _initial_prompt = opts.initial_prompt,
    _goto_output = opts.goto_output,
  }, opts)
end

---Open a channel of a directory, by default the main one. It keeps its messages across restarts.
---@param opts? { cwd?: string, channel?: string }
---@return huddle.View? nil if the name of the channel is not valid
function M.open_channel(opts)
  local channel, err = group_mod.channel_name(opts and opts.channel)
  if not channel then
    util.notify(err or "invalid channel name", vim.log.levels.WARN)
    return nil
  end
  render.setup_highlights()
  local cwd = vim.fs.normalize(opts and opts.cwd or vim.fn.getcwd())
  local view = M.find_channel(cwd, channel)
  if view then
    local win = vim.fn.bufwinid(view.buf)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
    else
      windows.enter_main()
      show_buf(view.buf)
    end
    return view
  end
  windows.enter_main()
  return create_view(nil, "channel-" .. channel, { _group = true, _provider_name = "group", _cwd = cwd, _channel = channel }, {})
end

---@param cwd string
---@param channel string
---@return huddle.View? nil if the channel is not open
function M.find_channel(cwd, channel)
  for buf, view in pairs(views_by_buf) do
    if view._group and view._cwd == cwd and view._channel == channel and vim.api.nvim_buf_is_valid(buf) then
      return view
    end
  end
  return nil
end

---@class huddle.ChannelState
---@field name string
---@field status string what goes on in it, such as "1 running, 3 new"
---@field open boolean
---@field asks boolean whether an agent needs an answer of the user
---@field running integer number of tasks
---@field unread integer number of new answers
---@field about? string
---@field used number when it was used last

---@return { status: string, open: boolean, asks: boolean, running: integer, unread: integer, about?: string } state of a channel, from memory
function View:channel_state()
  local running, waiting = self.session:task_counts()
  local asks, unread, status = #self.session.pending_permissions > 0, self:unread_count(), {}
  if asks then
    status[#status + 1] = "needs your answer"
  end
  if running > 0 then
    status[#status + 1] = running .. " running"
  end
  if waiting > 0 then
    status[#status + 1] = waiting .. " waiting"
  end
  if unread > 0 then
    status[#status + 1] = unread .. " new"
  end
  return { status = table.concat(status, ", "), open = true, asks = asks, running = running, unread = unread, about = self.session.about }
end

---The channels of a directory: the main one, those with messages or a description, and those that are open.
---@param cwd? string
---@return huddle.ChannelState[] main one first, then the last used
function M.channels(cwd)
  cwd = vim.fs.normalize(cwd or vim.fn.getcwd())
  local views, names = {}, { group_mod.MAIN }
  local function add(name)
    if not vim.tbl_contains(names, name) then
      names[#names + 1] = name
    end
  end
  for buf, view in pairs(views_by_buf) do
    if view._group and view._cwd == cwd and vim.api.nvim_buf_is_valid(buf) then
      views[view._channel] = view
      add(view._channel)
    end
  end
  vim.iter(group_mod.saved_channels(cwd)):each(add)
  vim.iter(channels_mod.described(cwd)):each(add)
  local used, metas = {}, {}
  for _, name in ipairs(names) do
    local log = group_mod.log_path(cwd, name)
    local path = channel_meta.path(log)
    metas[name] = channel_meta.load(path)
    -- The log is written with each message. A channel without one was only described, or opened in this Neovim.
    local stat = vim.uv.fs_stat(log) or (metas[name].about and vim.uv.fs_stat(path))
    used[name] = stat and stat.mtime.sec + stat.mtime.nsec / 1e9 or math.huge
  end
  table.sort(names, function(a, b)
    if (a == group_mod.MAIN) ~= (b == group_mod.MAIN) then
      return a == group_mod.MAIN
    elseif used[a] ~= used[b] then
      return used[a] > used[b]
    end
    return a < b
  end)
  return vim.tbl_map(function(name)
    local state, meta = views[name] and views[name]:channel_state(), metas[name]
    if not state then
      local unread = meta.unread or 0
      state = { status = unread > 0 and unread .. " new" or "", open = false, asks = false, running = 0, unread = unread, about = meta.about }
    end
    return vim.tbl_extend("force", state, { name = name, used = used[name] })
  end, names)
end

---Let the user choose a channel, or name a new one.
---@param cwd? string
function M.select_channel(cwd)
  require("huddle.channel_panel").open(vim.fs.normalize(cwd or vim.fn.getcwd()))
end

---Send the prompt given to open() once the CLI is ready, unless the user edited it meanwhile.
---If the CLI never gets ready, the text stays in the prompt area.
function View:_send_initial_prompt()
  local text = self._initial_prompt
  self._initial_prompt = nil
  if not text or self:get_prompt_text() ~= text then
    return
  end
  if self.session:send_prompt(text) then
    self:clear_prompt()
    self:render_now()
    self:focus_prompt(false)
  end
end

---@param blk? huddle.Block
---@return boolean
function View:_should_auto_prompt(blk)
  if not blk or blk.perm_state ~= "pending" or blk._prompting or blk._auto_prompted then
    return false
  end
  if blk.is_question then
    return config.options.auto_prompt_questions ~= false
  end
  return config.options.auto_prompt_permissions ~= false
end

function View:_maybe_auto_prompt()
  if self._closed or not self.session then
    return
  end
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return
  end
  local blk = self.session.pending_permissions[1]
  if not self:_should_auto_prompt(blk) then
    return
  end
  local session = self.session
  blk._auto_prompted = true
  vim.schedule(function()
    if self._closed or self.session ~= session or blk.perm_state ~= "pending" or blk._prompting then
      return
    end
    if session.pending_permissions[1] ~= blk then
      -- In a channel, another request can come before it. It is shown once that one is answered.
      blk._auto_prompted = false
      return
    end
    if vim.api.nvim_get_current_buf() ~= self.buf then
      blk._auto_prompted = false
      return
    end
    if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
      vim.cmd("stopinsert")
    end
    permission.respond(session, "select")
  end)
end

function View:_notify_turn_end()
  local outcome = self.session.last_outcome
  if outcome == "cancelled" or vim.fn.bufwinid(self.buf) ~= -1 then
    return
  end
  self._unseen = true
  if config.options.notify_turn_end == false then
    return
  end
  local title = self.session.title and (" (" .. self.session.title .. ")") or ""
  local is_err = outcome == "failed" or outcome == "dropped"
  local what = is_err and " failed" or " finished"
  util.notify(
    (self.session.last_speaker or self.session.provider_name) .. title .. what .. ", :Huddle next to open it",
    is_err and vim.log.levels.ERROR or vim.log.levels.INFO
  )
end

-- Changes that come often and need no answer from the user, so several of them are drawn at once.
local DRAWN_LATER = { stream = true, tool_stream = true, tool = true, plan = true }

---@param reason string
function View:_on_session_change(reason)
  if reason == "commands" or reason == "skills" then
    return
  end
  if self._edit and not self.session:is_editable(self._edit.msg) then
    -- Its tasks were cancelled. Do not lose what the user has typed.
    local changed = vim.trim(self:get_prompt_text()) ~= self._edit.msg.text
    self:_end_edit(changed and self._edit.draft == "")
  end
  if self._tasks_panel then
    self._tasks_panel.refresh()
  end
  if DRAWN_LATER[reason] then
    self:schedule_render()
  elseif reason == "usage" then
    -- Only the winbar shows it.
    self:_update_winbar(self._anim_frame)
  elseif reason == "toggle" then
    self:render_now(nil, false, true)
  else
    self:render_now()
    if reason == "permission" then
      self:_maybe_auto_prompt()
    elseif reason == "turn_end" and not self._log_of then
      self:_notify_turn_end()
    elseif reason == "ready" then
      self:_send_initial_prompt()
      if self._goto_output then
        self:_show_output(self._goto_output)
        self._goto_output = nil
      end
    end
  end
end

---Create the buffer that shows the session of a group member.
---@param member huddle.Session
---@return huddle.View
function View:_create_log(member)
  if not member.log_url then
    view_seq = view_seq + 1
    member.log_url = string.format("huddle://%s/%d", (member.group_name:gsub("[^%w_.\128-\255-]", "-")), view_seq)
  end
  local log = attach_view(vim.api.nvim_create_buf(false, true), member.log_url, {
    session = member,
    _provider_name = member.provider_name,
    _cwd = member.cwd,
    _log_of = self,
  })
  self._logs[member] = log
  return log
end

---Delete the buffers of all member sessions.
function View:_delete_logs()
  local logs = self._logs
  self._logs = {}
  -- Deferred: buffers cannot always be deleted while another one is being wiped out.
  vim.schedule(function()
    for _, log in pairs(logs) do
      if vim.api.nvim_buf_is_valid(log.buf) then
        pcall(vim.api.nvim_buf_delete, log.buf, { force = true })
      end
    end
  end)
end

---In a channel, the range of the task whose title or status line is at a row.
---@param row0 integer
---@return huddle.BlockRange?
function View:_task_range_at(row0)
  if not self._group then
    return nil
  end
  for _, r in ipairs(self._ranges) do
    local owner = self.session.turn_of[r.block_id]
    if owner and (r.step or owner.id == r.block_id) and (row0 == r.anchor_row or row0 == r.title_row) then
      return r
    end
  end
  return nil
end

---In a channel, the topic of the title, status line, or Bot ack at the cursor.
---@return string?
function View:topic_at_cursor()
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return nil
  end
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  local task = range and self.session.turn_of[range.block_id]
  if task then
    return not task.bot and task.name or nil
  end
  local ack = self:_ack_at(row0)
  return ack and not ack.ack_of_run and ack.from or nil
end

---Put the cursor where the agent started to work on an answer.
---@param output string
function View:_show_output(output)
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return
  end
  local start, found = nil, nil
  for _, blk in ipairs(self.session.blocks) do
    if blk.kind == "user" then
      start = nil
    else
      start = start or blk.id
      local text = blk.kind == "assistant" and not blk.parent_id and vim.trim(blk.text or "") or ""
      if text ~= "" and vim.startswith(output, text) then
        found = start
      end
    end
  end
  for _, r in ipairs(self._ranges) do
    if found and r.block_id == found then
      vim.api.nvim_win_set_cursor(0, { r.anchor_row + 1, 0 })
      vim.cmd("normal! zt")
      self:_sync_modifiable()
      return
    end
  end
end

---Go to a Bot ack message (`#a12`) in the channel.
---@param ack_id integer
---@return boolean
function View:goto_ack(ack_id)
  self:show()
  self:render_now()
  for _, r in ipairs(self._ranges) do
    if r.ack_id == ack_id then
      vim.cmd("normal! m'")
      vim.api.nvim_win_set_cursor(0, { (r.title_row or r.anchor_row) + 1, 0 })
      vim.cmd("normal! zt")
      self:_sync_modifiable()
      return true
    end
  end
  util.notify(string.format("there is no ack #a%d", ack_id), vim.log.levels.INFO)
  return false
end

---Go to the answer (`#r12`) or Bot ack (`#a12`) at the cursor, or to the message that a quote is of. From a log, this
---opens the channel.
---@return boolean handled false if there is none of these at the cursor
function View:goto_answer_at_cursor()
  local home = self._log_of or self
  if not home._group or home._closed then
    return false
  end
  local line, col = vim.api.nvim_get_current_line(), vim.api.nvim_win_get_cursor(0)[2] + 1
  local kind, id
  for start, prefix, digits, stop in line:gmatch("()#([ra])(%d+)()") do
    if col >= start and col < stop and not line:sub(start - 1, start - 1):match("[%w_/#]") and not line:match("^[%w_]", stop) then
      kind, id = prefix, tonumber(digits)
    end
  end
  if not id and self._group then
    -- The quote above an answer goes to the message of the user that it is for.
    local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
    for _, r in ipairs(self._ranges) do
      if r.quote_row and row0 >= r.quote_row and row0 <= r.quote_end then
        local task = self.session.turn_of[r.block_id]
        local request = task and task.result and self.session:message_by_uid(task.result.reply_to)
        if request then
          self:goto_message(request)
          return true
        end
      end
    end
  end
  if not id then
    return false
  end
  if kind == "a" then
    home:goto_ack(id)
    return true
  end
  for _, task in pairs(home.session.turn_of) do
    if task.reply_id == id then
      home:_reveal(task.id)
      break
    end
  end
  -- The rows have to be those of the current text.
  home:render_now()
  for _, r in ipairs(home._ranges) do
    local task = home.session.turn_of[r.block_id]
    if task and task.id == r.block_id and task.reply_id == id then
      vim.cmd("normal! m'")
      home:show()
      -- The title, where the keys for the answer work.
      vim.api.nvim_win_set_cursor(0, { (r.title_row or r.anchor_row) + 1, 0 })
      vim.cmd("normal! zt")
      home:_sync_modifiable()
      return true
    end
  end
  util.notify(string.format("there is no answer #r%d", id), vim.log.levels.INFO)
  return true
end

---Open the session of a task that ran before the channel was opened. It is resumed as a chat of its own:
---the agent's session in the group is a new one.
---@param task huddle.GroupTask
function View:_open_saved_log(task)
  local saved = self._saved_logs[task.session_id]
  local view = saved.view
  -- The user may have started another session in that buffer.
  if view and not view._closed and view.session == saved.session and vim.api.nvim_buf_is_valid(view.buf) then
    show_buf(view.buf)
    if view.session:is_started() then
      view:_show_output(task.output)
    else
      view._goto_output = task.output
    end
    return
  end
  view = M.open({
    provider = task.provider,
    cwd = self._cwd,
    load_session_id = task.session_id,
    buf_name = vim.fn.bufexists(saved.url) == 0 and saved.url or nil,
    goto_output = task.output,
    stay = true,
  })
  saved.view, saved.session = view, view and view.session
end

---In a channel, put a message that an agent has not started on back in the prompt: the one at the cursor, or
---the only one there is. Its waiting tasks are on hold until it is sent or the edit is left.
---@param msg? huddle.GroupMessage instead of the one at the cursor
function View:edit_message(msg)
  if self._edit then
    util.notify("already editing a message; send it first, or leave it with " .. self:_leave_edit_hint(), vim.log.levels.INFO)
    return
  end
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  for _, r in ipairs(range and {} or self._ranges) do
    if row0 >= r.start_row and row0 <= r.end_row then
      range = r
    end
  end
  msg = msg or (range and not self:is_row_in_prompt(row0) and self.session:message_of(range.block_id)) or nil
  if not msg then
    local list = self.session:editable_messages()
    if #list ~= 1 then
      util.notify(#list == 0 and "no message is waiting" or "several messages are waiting; move the cursor to one", vim.log.levels.INFO)
      return
    end
    msg = list[1]
  end
  if not self.session:begin_edit(msg) then
    util.notify("no agent is waiting to start on this message; send a new one", vim.log.levels.INFO)
    return
  end
  self._edit = { msg = msg, draft = self:get_prompt_text() }
  self:_set_prompt(msg.text)
  self:render_now()
  self:focus_prompt(false)
end

---The queued tasks of a block that can go into a running turn: the one it belongs to, or all of a message.
---@param block_id string
---@return huddle.GroupTask[]
function View:_sendable(block_id)
  local task, msg = self.session.turn_of[block_id], self.session:message_of(block_id)
  return vim.tbl_filter(function(other)
    return other == task or (not task and other.msg == msg)
  end, self.session:sendable_tasks())
end

---In a channel, add a queued message to the running turn of its agent: the one at the cursor, or the only one there is.
function View:send_now()
  local session = self.session
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  for _, r in ipairs((range or self:is_row_in_prompt(row0)) and {} or self._ranges) do
    if row0 >= r.start_row and row0 <= r.end_row then
      range = r
    end
  end
  local tasks = range and self:_sendable(range.block_id) or {}
  local at_cursor = range and session.turn_of[range.block_id]
  if #tasks == 0 and at_cursor and at_cursor.state == "queued" then
    util.notify(select(2, session:can_send_now(at_cursor)), vim.log.levels.INFO)
    return
  elseif #tasks == 0 then
    tasks = session:sendable_tasks()
    for _, task in ipairs(tasks) do
      if task.msg ~= tasks[1].msg then
        util.notify("several messages are queued; move the cursor to one", vim.log.levels.INFO)
        return
      end
    end
  end
  if #tasks == 0 then
    util.notify("no queued message can be added to a running turn", vim.log.levels.INFO)
    return
  end
  for _, task in ipairs(tasks) do
    local ok, err = session:send_now(task)
    if not ok then
      util.notify(err or "failed to send", vim.log.levels.WARN)
    end
  end
end

---In a channel, withdraw the message or answer at the cursor.
function View:recall_at_cursor()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  for _, r in ipairs((range or self:is_row_in_prompt(row0)) and {} or self._ranges) do
    if row0 >= r.start_row and row0 <= r.end_row then
      range = r
    end
  end
  local msg = range and self.session:recallable_at(range.block_id)
  if not msg then
    util.notify("move the cursor to one of your messages or to an answer to recall it", vim.log.levels.INFO)
    return
  end
  local ok, err = self.session:recall({ msg })
  if not ok then
    util.notify(err or "failed to recall", vim.log.levels.WARN)
  end
end

---Choose a message or answer to withdraw.
function View:select_recall()
  local session = self.session
  vim.ui.select(session:recallable(), {
    prompt = "Recall from #" .. self._channel,
    format_item = function(item)
      return item.label
    end,
  }, function(item)
    if not item or self._closed or self.session ~= session then
      return
    end
    local ok, err = session:recall({ item.msg })
    if not ok then
      util.notify(err or "failed to recall", vim.log.levels.WARN)
    end
  end)
end

---@return string
function View:_leave_edit_hint()
  local key = config.options.keymaps.cancel
  return key and (key .. " in the prompt") or "sending it unchanged"
end

---Leave the message as it was, and put back what was in the prompt before.
---@param keep_text? boolean leave the prompt as it is
function View:_end_edit(keep_text)
  local edit = self._edit
  self._edit = nil
  if not keep_text then
    self:_set_prompt(edit.draft)
  end
  self.session:end_edit(edit.msg)
end

---@param text string
function View:_set_prompt(text)
  self:clear_prompt()
  self:append_prompt_text(text)
end

---In a channel, the id of the workflow run whose card title is at a row.
---@param row0 integer
---@return string?
function View:_workflow_run_at(row0)
  if not self._group then
    return nil
  end
  for _, r in ipairs(self._ranges) do
    local run_id = r.block_id:match("^fold_(.*)")
    local card = run_id and self.session.cards[run_id]
    if card and not card.is_message and row0 >= r.start_row and row0 <= r.end_row then
      return run_id
    end
  end
  return nil
end

---In a channel, the Bot ack message whose block covers a row.
---@param row0 integer
---@return huddle.GroupMessage?
function View:_ack_at(row0)
  if not self._group then
    return nil
  end
  for _, r in ipairs(self._ranges) do
    if r.ack_id and row0 >= (r.title_row or r.start_row) and row0 <= r.end_row then
      return self.session:ack_by_id(r.ack_id)
    end
  end
  return nil
end

---Cancel the turn. In a channel, cancel the task or workflow at the cursor, or else the latest unfinished task or workflow.
---In the prompt, while a sent message is edited, leave the edit instead.
function View:cancel_at_cursor()
  if self._log_of then
    if not self.session.removed then
      self._log_of.session:cancel_topic(self.session.group_key or self.session.group_name)
    end
    return
  end
  if self._edit and self:is_cursor_in_prompt() then
    self:_end_edit()
    self:focus_prompt(false)
    return
  end
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  if range then
    if not self.session:cancel_task(self.session.turn_of[range.block_id]) then
      util.notify("this task is already over; move the cursor off its title to cancel the latest task or workflow", vim.log.levels.INFO)
    end
    return
  end
  local ack = self:_ack_at(row0)
  if ack then
    if ack.ack_of_run then
      if not self.session:cancel_run(ack.ack_of_run) then
        util.notify("this workflow is already over; move the cursor off its title to cancel the latest task or workflow", vim.log.levels.INFO)
      end
      return
    end
    local task = self.session:task_of_ack(ack.ack_id)
    if not task or not self.session:cancel_task(task) then
      util.notify("this task is already over; move the cursor off its title to cancel the latest task or workflow", vim.log.levels.INFO)
    end
    return
  end
  local run_id = self:_workflow_run_at(row0)
  if run_id then
    if not self.session:cancel_run(run_id) then
      util.notify("this workflow is already over; move the cursor off its title to cancel the latest task or workflow", vim.log.levels.INFO)
    end
    return
  end
  if self._group then
    self.session:cancel_latest()
  else
    self.session:cancel()
  end
end

---In a channel, open the log of the agent whose name or status line is at the cursor.
---@param beside? boolean in the split of a thread, instead of this window
---@return boolean
function View:open_log_at_cursor(beside)
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  if range then
    self:open_log(self.session.turn_of[range.block_id], beside)
    return true
  end
  local ack = self:_ack_at(row0)
  if ack and ack.ack_of_run then
    self:open_run_log(ack.ack_of_run, beside)
    return true
  elseif ack then
    local task = self.session:task_of_ack(ack.ack_id)
    if task then
      self:open_log(task, beside)
      return true
    end
  end
  return false
end

---The steps of a workflow run that have a log.
---@param run_id string
---@return huddle.RunStep[]
function View:_steps_with_log(run_id)
  local card = self.session.cards[run_id]
  return vim.tbl_filter(function(step)
    return step.task ~= nil and (step.task.member ~= nil or step.task.log_url ~= nil)
  end, card and card.steps or {})
end

---Open the log of a step of a workflow run. The user selects the step if several have one.
---@param run_id string
---@param beside? boolean in the split of a thread
function View:open_run_log(run_id, beside)
  local steps = self:_steps_with_log(run_id)
  if #steps == 0 then
    util.notify("no log: no step of this workflow has a session", vim.log.levels.INFO)
  elseif #steps == 1 then
    self:open_log(steps[1].task, beside)
  else
    vim.ui.select(steps, {
      prompt = "Open log of",
      format_item = function(step)
        local task = step.task
        return string.format("%s · %s", step.agent, task.state == "over" and (task.outcome or "done") or task.state)
      end,
    }, function(step)
      if step and not self._closed then
        self:open_log(step.task, beside)
      end
    end)
  end
end

---Open the log of the agent of a task, where it started to work on it.
---@param task huddle.GroupTask
---@param beside? boolean in the split of a thread, instead of this window
function View:open_log(task, beside)
  -- The summary of a workflow has the log of the step that wrote it.
  task = task.source or task
  if not task.member then
    if task.log_url then
      if beside then
        windows.in_thread(function()
          self:_open_saved_log(task)
        end)
      else
        self:_open_saved_log(task)
      end
    elseif task.state == "over" and task.output then
      util.notify("no log: this answer was saved without its session", vim.log.levels.INFO)
    else
      util.notify("no log: this task has not started", vim.log.levels.INFO)
    end
    return
  end
  if beside then
    windows.in_thread(function()
      self:open_log(task)
    end)
    return
  end
  local log = self._logs[task.member]
  if not log or log._closed or not vim.api.nvim_buf_is_valid(log.buf) then
    log = self:_create_log(task.member)
  end
  show_buf(log.buf)
  log:render_now()
  log:focus_prompt(false)
  if task.state == "over" and not task.first_id and task.output then
    -- The session was resumed since, so its blocks are new ones.
    log:_show_output(task.output)
  elseif task.state ~= "running" then
    for _, r in ipairs(log._ranges) do
      if r.block_id == task.first_id then
        vim.api.nvim_win_set_cursor(0, { r.anchor_row + 1, 0 })
        vim.cmd("normal! zt")
        log:_sync_modifiable()
        break
      end
    end
  end
end

---Go to the window in the tab page that shows the chat, or show it in this one, but not in a pane.
function View:show()
  if vim.api.nvim_get_current_buf() == self.buf then
    return
  end
  local win = vim.fn.bufwinid(self.buf)
  if win ~= -1 then
    vim.api.nvim_set_current_win(win)
    vim.cmd("normal! m'")
  else
    windows.enter_main()
    show_buf(self.buf)
  end
end

---What a block of a run is opened by: the message, or the task with all its blocks.
---@param block_id string
---@return string
function View:_open_key(block_id)
  local task = self.session.turn_of[block_id]
  return task and task.id or block_id
end

---Whether a step has more to show than its line.
---@param task? huddle.GroupTask
---@return boolean
local function can_open(task)
  -- The line has only the start of a long error.
  return task ~= nil and (task.output ~= nil or task.outcome == "failed")
end

---Whether only the line of its step stands for a block of a run, or of a message to several agents.
---@param block_id string
---@return boolean
function View:_is_folded(block_id)
  local card, task = self.session.card_of[block_id], self.session.turn_of[block_id]
  if not card or self._open[card.id] or self._open[self:_open_key(block_id)] then
    return false
  end
  if not task then
    return not card.is_message
  end
  -- The user has to see what waits for an answer.
  return not (task == card.answer or (task.state == "running" and task.member.pending_permissions[1]))
end

---The blocks of a channel, with a card for each run of a workflow instead of the messages and answers of its steps.
---Below a message to several agents, a card has their answers.
---@return huddle.Block[]? nil for all
function View:_blocks_with_cards()
  if next(self.session.card_of) == nil then
    return nil
  end
  local out, shown = {}, {}
  for _, blk in ipairs(self.session.blocks) do
    local card = self.session.card_of[blk.id]
    local is_new = card and not shown[card]
    if is_new and card.is_message then
      out[#out + 1] = blk
    end
    if is_new then
      shown[card] = true
      card.title.expanded = self._open[card.id]
      vim.list_extend(out, card.is_message and { card.title } or { card.goal, card.title })
      for _, step in ipairs(self._open[card.id] and {} or card.steps) do
        out[#out + 1] = step.block
      end
    end
    if not (is_new and card.is_message) and not self:_is_folded(blk.id) then
      out[#out + 1] = blk
    end
  end
  return out
end

---In a channel, the blocks that are shown: with a focus only what is about that agent.
---@return huddle.Block[]? nil for all
function View:_visible_blocks()
  local focus = self._focus
  if not self._group then
    return nil
  elseif not focus then
    return self:_blocks_with_cards()
  end
  return vim.tbl_filter(function(blk)
    local task = self.session.turn_of[blk.id]
    if task and task.state == "running" and task.member.pending_permissions[1] then
      -- The user has to see what waits for an answer.
      return true
    elseif task then
      return not task.bot and task.name == focus
    elseif blk.kind == "ack" then
      return not blk.ack_of_run and blk.from == focus
    elseif blk.kind == "user" then
      local card = self.session.card_of[blk.id]
      return (not card or card.is_message) and (#(blk.to or {}) == 0 or vim.list_contains(blk.to, focus))
    end
    return blk.level ~= "info"
  end, self.session.blocks)
end

---Make sure that a block is shown: leave the focus if it hides the block, and open it if it is folded.
---@param block_id string
---@return string block_id the line of its step if there is nothing more to see yet
function View:_reveal(block_id)
  local function is_visible()
    return vim.iter(self:_visible_blocks() or self.session.blocks):any(function(blk)
      return blk.id == block_id
    end)
  end
  if self._focus and not is_visible() then
    self:_leave_focus()
  end
  if not self._focus and self:_is_folded(block_id) then
    local task = self.session.turn_of[block_id]
    if task and not can_open(task) then
      return "step_" .. task.id
    end
    self._open[self:_open_key(block_id)] = true
  end
  return block_id
end

---In a channel, open or close the card at the cursor, or the answer of one of its lines.
---@return boolean
function View:_toggle_card_at_cursor()
  if not self._group or self._focus then
    return false
  end
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range
  for _, r in ipairs(self._ranges) do
    if row0 >= (r.title_row or r.start_row) and row0 <= r.end_row then
      range = r
    end
  end
  if not range then
    return false
  end
  local id, key = range.block_id, nil
  if range.step then
    local task = self.session.turn_of[id]
    if not can_open(task) then
      util.notify("this step has no answer", vim.log.levels.INFO)
      return true
    elseif not self.session.card_of[task.id] then
      -- It also answers a later message to this agent alone, and is shown there.
      self:goto_block(task.id)
      return true
    end
    key = task.id
  else
    local run = id:match("^run_(.*)") or id:match("^fold_(.*)")
    key = run or self:_open_key(id)
    if not run and not self._open[key] then
      return false
    end
  end
  self._open[key] = not self._open[key] or nil
  self:render_now()
  return true
end

---In a channel, show only one agent from the top, or all.
---@param name? string
function View:set_focus(name)
  local in_prompt = self:is_cursor_in_prompt()
  if name then
    self._focus = name
  else
    self:_leave_focus()
  end
  self:render_now()
  if name then
    self:_scroll_to_top(in_prompt)
  elseif not self:is_cursor_in_prompt() then
    self:focus_prompt(false)
  end
end

---Show the start of the transcript, with the cursor on the first title. A cursor in the prompt would scroll the window
---down again, so it can only be there if everything fits.
---@param prefer_prompt boolean put the cursor in the prompt if that is possible
function View:_scroll_to_top(prefer_prompt)
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return
  end
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.fn.winrestview({ topline = 1, topfill = 0, leftcol = 0, skipcol = 0 })
  local last = vim.fn.line("w$")
  if prefer_prompt and last >= vim.api.nvim_buf_line_count(self.buf) then
    self:focus_prompt(false)
    return
  end
  for _, r in ipairs(self._ranges) do
    local row = r.title_row or r.anchor_row
    if self:_task_range_at(row) == r then
      if row + 1 <= last - vim.wo.scrolloff then
        vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
      end
      break
    end
  end
  self:_sync_modifiable()
end

---In a channel, show only the agent of the title at the cursor, or all again.
function View:toggle_focus_at_cursor()
  local name = self:topic_at_cursor()
  if self._focus then
    name = nil
  elseif not name then
    util.notify("move the cursor to the title of an agent to show only that one", vim.log.levels.INFO)
    return
  end
  local range = self:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
  self:set_focus(name)
  if range and not name then
    self:goto_block(range.block_id)
  end
end

---@return huddle.GroupTask[] tasks of a channel that were over since the user has seen it, in the order of the transcript
function View:_unread_tasks()
  local tasks = {}
  if not self._group or self.session._over_seq <= self._read_seq then
    return tasks
  end
  for _, blk in ipairs(self.session.blocks) do
    local task = self.session.turn_of[blk.id]
    local recalled = task and (task.result and task.result.recalled or task.msg and task.msg.recalled)
    if task and task.id == blk.id and (task.seq or 0) > self._read_seq and not recalled and not task.resumed_by and task.outcome ~= "cancelled" and task.outcome ~= "skipped" and (not self:_is_folded(blk.id) or self.session.card_of[blk.id].is_message) then
      tasks[#tasks + 1] = task
    end
  end
  return tasks
end

---@return integer number of new answers in a channel
function View:unread_count()
  return #self:_unread_tasks()
end

---Whether the focus hides an answer that the user has not seen.
---@return boolean
function View:_hides_unread()
  local tasks = self._focus and self:_unread_tasks() or {}
  if #tasks == 0 then
    return false
  end
  local shown = {}
  for _, blk in ipairs(self:_visible_blocks() or {}) do
    shown[blk.id] = true
  end
  return vim.iter(tasks):any(function(task)
    return not shown[task.id]
  end)
end

---The user has seen all answers of the channel.
function View:mark_read()
  self._read_seq = self.session._over_seq
  self._unseen = false
  self.session:mark_read()
end

---Show all agents again. What the focus has hidden from the user is marked as new; the cursor stays.
function View:_leave_focus()
  self._focus = nil
  local first = self:_unread_tasks()
  if first[1] then
    self._unread = { id = first[1].id, count = #first }
    if self:_is_folded(first[1].id) and can_open(first[1]) then
      self._open[self:_open_key(first[1].id)] = true
    end
  end
end

---When the channel is shown again: put the cursor on the first answer that came meanwhile.
function View:_show_unread()
  local tasks = self:_unread_tasks()
  if #tasks == 0 then
    -- The line from the last time goes away.
    self:render_now()
    return
  end
  self:_reveal(tasks[1].id)
  self._unread = { id = tasks[1].id, count = #tasks }
  self:goto_block(tasks[1].id)
  -- The line above the title says how many there are.
  local row = vim.api.nvim_win_get_cursor(0)[1]
  vim.fn.winrestview({ topline = math.max(1, row - 1) })
end

---@param channel string new name of the channel
function View:set_channel_name(channel)
  self._channel = channel
  local old = vim.api.nvim_buf_get_name(self.buf)
  view_seq = view_seq + 1
  vim.api.nvim_buf_set_name(self.buf, string.format("huddle://channel-%s/%d", channel, view_seq))
  -- Neovim keeps the old name as another buffer.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if buf ~= self.buf and vim.api.nvim_buf_get_name(buf) == old then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  self:render_now()
end

---Move the channel to the archive, and show the main one instead.
function View:archive()
  self.session:close()
  local ok, path = self.session:archive()
  if not ok then
    -- The messages are still there. The new session counts its tasks from the start.
    self._read_seq, self._drawn_seq, self._unread = 0, 0, nil
    self.session = self:_create_session()
    self:render_now()
    return
  end
  local wins, cur = vim.fn.win_findbuf(self.buf), vim.api.nvim_get_current_win()
  local main
  for _, win in ipairs(wins) do
    vim.api.nvim_win_call(win, function()
      if main then
        show_buf(main.buf)
      else
        main = M.open_channel({ cwd = self._cwd })
        if main and vim.api.nvim_win_get_buf(win) == self.buf then
          -- It was open in another window already.
          show_buf(main.buf)
        end
      end
    end)
  end
  if vim.api.nvim_win_is_valid(cur) then
    vim.api.nvim_set_current_win(cur)
  end
  util.notify(string.format("#%s is archived in %s. /restore brings it back", self._channel, vim.fn.fnamemodify(path or "", ":~")))
  vim.api.nvim_buf_delete(self.buf, { force = true })
  -- The archive has a copy.
  channel_meta.replace(channel_meta.path(self.session:path()), {})
end

---In a channel, go to the title of a task (or its Bot ack message if running in background mode).
---@param task huddle.GroupTask?
function View:goto_task(task)
  if not task then
    return
  end
  if task.state ~= "over" and task.ack_id then
    local found = vim.iter(self._ranges):any(function(r)
      return r.block_id == task.id
    end)
    if not found then
      self:goto_ack(task.ack_id)
      return
    end
  end
  self:goto_block(task.id)
end

---In a channel, go to a message of the user or an answer.
---@param msg huddle.GroupMessage may be from another reading of the log
function View:goto_message(msg)
  if msg.kind == "ack" and msg.ack_id then
    self:goto_ack(msg.ack_id)
    return
  end
  for _, item in ipairs(self.session._items) do
    local known = item.msg
    if known and not msg.id and (known == msg or (known.uid == msg.uid and known.time == msg.time and known.text == msg.text)) then
      return self:goto_block(known.workflow and ("run_" .. known.workflow.id) or item.block.id)
    elseif item.task and msg.id and item.task.reply_id == msg.id then
      return self:goto_block(item.task.id)
    end
  end
  util.notify("this message is not in the channel any more", vim.log.levels.INFO)
end

---In a channel, go to the title of a block.
---@param block_id string
function View:goto_block(block_id)
  self:show()
  block_id = self:_reveal(block_id)
  -- The rows have to be those of the current text.
  self:render_now()
  for _, r in ipairs(self._ranges) do
    if r.block_id == block_id then
      vim.cmd("normal! m'")
      vim.api.nvim_win_set_cursor(0, { (r.title_row or r.anchor_row) + 1, 0 })
      vim.cmd("normal! zt")
      self:_sync_modifiable()
      return
    end
  end
end

---In a channel, give the task at the cursor to its agent again, or go on with it if it is paused.
function View:retry_at_cursor()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  local task = range and self.session.turn_of[range.block_id] or nil
  if not task then
    local ack = self:_ack_at(row0)
    if ack then
      if ack.ack_of_run then
        local ok, err = self.session:retry_or_resume_run(ack.ack_of_run)
        if not ok then
          util.notify(err or "failed to retry", vim.log.levels.INFO)
        end
        return
      end
      task = self.session:task_of_ack(ack.ack_id)
    end
  end
  if not task then
    util.notify("move the cursor to the title of a task that did not finish; /retry retries all of them", vim.log.levels.INFO)
    return
  end
  local ok, err = self.session:retry_or_resume(task)
  if not ok then
    util.notify(err or "failed to retry", vim.log.levels.INFO)
  end
end

---Choose a message to pin, or a pinned one to unpin.
---@param pin boolean
function View:select_pin(pin)
  local session = self.session
  vim.ui.select(session:pinnable(not pin), {
    prompt = (pin and "Pin for all agents of #" or "Unpin in #") .. self._channel,
    format_item = function(item)
      return item.label
    end,
  }, function(item)
    if not item or self._closed or self.session ~= session then
      return
    end
    local ok, err = session:set_pinned({ item.msg }, pin)
    if not ok then
      util.notify(err or "failed to change the pin", vim.log.levels.WARN)
    end
  end)
end

---Put a mention before a message. A quote or code block has to stay at the start of its line, or the mentions
---in it would count.
---@param mention string
---@param text string
---@return string
local function with_mention(mention, text)
  local sep = (text:match("^>") or text:match("^```") or text:match("^~~~")) and "\n" or " "
  return mention .. sep .. text
end

---In a channel, reply to the answer of the title at the cursor in a small window. The prompt is not used.
---Text that is not sent is there again the next time.
function View:reply_at_cursor()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  local task
  if range then
    task = self.session.turn_of[range.block_id]
  else
    local ack = self:_ack_at(row0)
    task = ack and not ack.ack_of_run and (self.session:task_of_ack(ack.ack_id) or self.session:answer_of_ack(ack.ack_id)) or nil
  end
  if not task then
    return
  end
  local session = self.session
  local name, answer = task.name, task.reply_id
  if task.summary_of then
    util.notify(string.format("#r%d is the result of the workflow %s; refer to it in a message to an agent of this channel", answer, name), vim.log.levels.INFO)
    return
  elseif task.bot then
    util.notify(name .. " is an internal workflow agent; mention an agent of this channel", vim.log.levels.INFO)
    return
  end
  local live = task.live_id
  if task.state == "queued" then
    util.notify("this task is queued and has not started yet", vim.log.levels.INFO)
    return
  elseif not answer and not live then
    util.notify("this task has no answer to reply to yet", vim.log.levels.INFO)
    return
  end
  if vim.startswith(task.detail or "", "Recalled") then
    util.notify(string.format("the answer #r%d was recalled", answer), vim.log.levels.INFO)
    return
  end
  if not session.topics[name] then
    util.notify(name .. " was removed from this channel", vim.log.levels.INFO)
    return
  end
  if group_mod.parse_mentions("@" .. name, session:topic_names())[1] ~= name then
    util.notify("cannot continue " .. name .. ": its provider is not configured", vim.log.levels.INFO)
    return
  end
  local draft_key = live or "#r" .. answer
  self._reply_drafts = self._reply_drafts or setmetatable({}, { __mode = "k" })
  local drafts = self._reply_drafts[session] or {}
  self._reply_drafts[session] = drafts

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "huddle-reply"
  vim.b[buf].completion = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(drafts[draft_key] or "", "\n", { plain = true }))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = vim.api.nvim_get_current_win(),
    bufpos = { row0, 0 },
    row = 1,
    col = 0,
    width = math.max(20, math.min(80, vim.o.columns - 4)),
    height = 1,
    style = "minimal",
    border = "rounded",
    title = string.format(" %s · %s %s ", name, live and "add to" or "reply to", draft_key),
    footer = " ↵ send · <C-j> new line · <Esc><Esc> keep ",
  })
  local color = self._agent_groups[name]
  if color then
    vim.wo[win].winhighlight = string.format("FloatBorder:%s,FloatTitle:%s,FloatFooter:HuddleMeta", color, color)
  end
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  local function get_text()
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  end
  local done = false
  local function close(draft)
    if done then
      return
    end
    done = true
    drafts[draft_key] = draft and vim.trim(draft) ~= "" and draft or nil
    if vim.api.nvim_get_current_win() == win then
      vim.cmd("stopinsert")
    end
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  local function cancel()
    close(get_text())
  end
  local function send()
    local text = vim.trim(get_text())
    local ok, err = text ~= "", "message is empty"
    if ok and (self._closed or self.session ~= session) then
      ok, err = false, "this chat was cleared or closed"
    elseif ok and not session.topics[name] then
      -- The text would be a note.
      ok, err = false, name .. " was removed from this channel"
    end
    if ok and live then
      ok, err = session:reply_running(live, text)
    elseif ok then
      ok, err = session:reply(answer, text)
    end
    if not ok then
      util.notify(err or "failed to send reply", vim.log.levels.WARN)
      return
    end
    close()
    if not live then
      util.notify("sent to " .. name, vim.log.levels.INFO)
    end
  end
  local function fit()
    if vim.api.nvim_win_is_valid(win) then
      local height = vim.api.nvim_win_text_height(win, {}).all
      vim.api.nvim_win_set_height(win, math.max(1, math.min(height, 10, vim.o.lines - 6)))
    end
  end

  local km = config.options.keymaps
  local function map(mode, lhs, rhs)
    if lhs then
      vim.keymap.set(mode, lhs, rhs, { buffer = buf, silent = true, nowait = true })
    end
  end
  map({ "n", "i" }, "<CR>", send)
  map("i", km.send_insert, send)
  map("i", "<C-j>", "<CR>")
  map("i", "<S-CR>", "<CR>")
  map("n", "<Esc>", cancel)
  map("n", "q", cancel)
  map({ "n", "i" }, km.cancel, cancel)
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, { buffer = buf, callback = fit })
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      if not done then
        local text = get_text()
        -- A window cannot be closed while it is being left.
        vim.schedule(function()
          close(text)
        end)
      end
    end,
  })
  fit()
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
  vim.cmd("startinsert!")
end

---In a channel, reply to the title at the cursor, or tell that there is none.
function View:reply_or_explain()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local ack = self:_ack_at(row0)
  local has_ack_task = ack and not ack.ack_of_run and (self.session:task_of_ack(ack.ack_id) or self.session:answer_of_ack(ack.ack_id)) ~= nil
  if not self:_task_range_at(row0) and not has_ack_task then
    util.notify("move the cursor to a running task or answer title", vim.log.levels.INFO)
    return
  end
  self:reply_at_cursor()
end

---In a channel, add the answer (`#r12`) of the title at the cursor to the prompt, and go on typing there.
---`<C-o>` in Normal mode goes back to the title.
function View:refer_at_cursor()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local range = self:_task_range_at(row0)
  local task = range and self.session.turn_of[range.block_id] or nil
  if not task then
    local ack = self:_ack_at(row0)
    task = ack and not ack.ack_of_run and self.session:task_of_ack(ack.ack_id) or nil
  end
  if not task then
    return
  end
  if not task.reply_id then
    util.notify("this task has no answer to refer to", vim.log.levels.INFO)
    return
  end
  local word = "#r" .. task.reply_id
  local first = self:_get_sep_row() + 2
  local lines = vim.api.nvim_buf_get_lines(self.buf, first, -1, false)
  local last = lines[#lines] or ""
  if last:match("^%s*>") then
    -- Ids in quoted lines do not count.
    vim.list_extend(lines, { "", word .. " " })
  else
    lines[math.max(#lines, 1)] = last .. ((last == "" or last:match("%s$")) and "" or " ") .. word .. " "
  end
  vim.cmd("normal! m'")
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, first, -1, false, lines)
  end)
  self:_snapshot_prompt()
  self:focus_prompt(true)
end

---@param warm_client? table
---@return huddle.Session
function View:_create_session(warm_client)
  if self._log_of then
    return self.session
  end
  local session
  local callbacks = {
    cwd = self._cwd,
    channel = self._channel,
    other_channels = function()
      local out = {}
      for _, view in pairs(views_by_buf) do
        if view ~= self and view._group and view._cwd == self._cwd and not view._closed then
          out[#out + 1] = view.session
        end
      end
      return out
    end,
    auth_hint = self._auth_hint,
    warm_client = warm_client,
    on_member = function(member, old, continued)
      local log = old and self._logs[old]
      if log and not log._closed and vim.api.nvim_buf_is_valid(log.buf) then
        self._logs[old], self._logs[member] = nil, log
        if not continued then
          member.log_url = old.log_url
          if old.log_url and #old.blocks > 0 then
            view_seq = view_seq + 1
            old.log_url = string.format("huddle://%s/%d", (old.group_name:gsub("[^%w_.\128-\255-]", "-")), view_seq)
          end
        end
        log.session = member
        log:render_now()
        if not continued and #member.blocks == 0 then
          for _, win in ipairs(vim.fn.win_findbuf(log.buf)) do
            if vim.api.nvim_win_is_valid(win) then
              pcall(vim.api.nvim_win_call, win, function()
                vim.fn.winrestview({ topline = 1, topfill = 0, leftcol = 0, skipcol = 0 })
              end)
            end
          end
        end
      else
        self:_create_log(member)
      end
    end,
    on_member_change = function(member, reason)
      local log = self._logs[member]
      if log and not log._closed then
        log:_on_session_change(reason)
      end
    end,
    saved_log_url = function(name, session_id)
      if not self._saved_logs[session_id] then
        view_seq = view_seq + 1
        self._saved_logs[session_id] = { url = string.format("huddle://%s/%d", (name:gsub("[^%w_.\128-\255-]", "-")), view_seq) }
      end
      return self._saved_logs[session_id].url
    end,
    on_change = function(reason)
      if not self._closed and self.session == session then
        self:_on_session_change(reason)
      end
    end,
    on_permission = function(blk)
      if self._closed or self.session ~= session then
        return
      end
      local cur_buf = vim.api.nvim_get_current_buf()
      local cur_view = views_by_buf[cur_buf]
      if cur_view and cur_view._log_of == self and vim.tbl_contains(cur_view.session.pending_permissions, blk) then
        cur_view:_maybe_auto_prompt()
      elseif cur_buf ~= self.buf then
        local tc = blk.tool_call or {}
        local title = tostring(tc.title or tc.name or "tool action")
        local kind_label = blk.is_question and "question" or "permission"
        util.notify(kind_label .. " requested (" .. title .. ") — open chat buffer to respond", vim.log.levels.WARN)
      else
        self:_maybe_auto_prompt()
      end
    end,
  }
  session = self._group and group_mod.new(callbacks) or session_mod.new(self._provider_name, self._resolved, callbacks)
  return session
end

---Replace the active CLI session in this buffer (optionally switching provider or resuming a session).
---@param opts? { provider?: string, cwd?: string, load_session_id?: string, warm_client?: table }
---@return boolean
function View:load_session(opts)
  opts = opts or {}
  local function discard_warm()
    if opts.warm_client and type(opts.warm_client.discard) == "function" then
      opts.warm_client:discard()
      opts.warm_client = nil
    end
  end
  if self._closed or self._log_of then
    discard_warm()
    return false
  end
  self._initial_prompt = nil
  local prev_provider = self._provider_name
  local provider_name, provider_cfg = config.get_provider(opts.provider or self._provider_name)
  if not provider_cfg then
    discard_warm()
    util.notify("unknown provider: " .. tostring(provider_name), vim.log.levels.ERROR)
    return false
  end
  local resolved, resolve_err = opts.resolved, nil
  if not resolved then
    resolved, resolve_err = providers.resolve(provider_name, provider_cfg)
  end
  if not resolved then
    discard_warm()
    util.notify(resolve_err or ("failed to resolve provider: " .. tostring(provider_name)), vim.log.levels.ERROR)
    return false
  end

  if self._timer then
    pcall(function()
      self._timer:stop()
    end)
  end
  self:_stop_anim_timer(false)
  self._anim_targets = {}
  self._dirty = false
  self._restore_pending = false
  self._restore_snap = false

  self._provider_name = provider_name
  self._resolved = resolved
  self._cwd = opts.cwd or resolved.cwd
  self._auth_hint = resolved.auth_hint

  if provider_name ~= prev_provider and vim.api.nvim_buf_is_valid(self.buf) then
    view_seq = view_seq + 1
    local buf_name = string.format("huddle://%s/%d", provider_name, view_seq)
    pcall(vim.api.nvim_buf_set_name, self.buf, buf_name)
  end

  local old_session = self.session
  self.session = self:_create_session(opts.warm_client)
  if old_session then
    old_session:stop()
  end

  self:render_now({ "" }, true)
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_call, win, function()
        vim.fn.winrestview({ topline = 1, topfill = 0, leftcol = 0, skipcol = 0 })
      end)
    end
  end
  self.session:start(opts.load_session_id)
  return true
end

---@return boolean whether this is a single chat whose CLI is gone, because it crashed, did not start, or was stopped
function View:_is_disconnected()
  return not self._group and not self._log_of and (self.session.state == "stopped" or self.session.state == "error")
end

---Start the CLI of a single chat again, in the same session if it has one.
---@param text string prompt to send then; it stays in the prompt area if the CLI does not start
---@return boolean, string? err
function View:_reconnect(text)
  local old = self.session
  local has_turns = vim.iter(old.blocks):any(function(blk)
    return blk.kind == "user"
  end)
  -- With the settings it was opened with: a review must not get more rights.
  local ok = self:load_session({ provider = self._provider_name, resolved = self._resolved, cwd = self._cwd, load_session_id = has_turns and old.session_id or nil })
  if not ok then
    return false, "could not start " .. self._provider_name
  end
  self:_set_prompt(text)
  if old.options_changed then
    -- The mode may have been a stricter one.
    self.session:add_notice("warn", "The CLI was started again, with the model, effort, and mode that the chat was opened with. Check them, then send your message")
  else
    self._initial_prompt = text
    if self.session:is_started() then
      self:_send_initial_prompt()
    end
  end
  return true
end

---Send the last prompt of a single chat again, if its turn did not finish.
---@return boolean, string? err
function View:_retry_last()
  local session = self.session
  local text
  for i = #session.blocks, 1, -1 do
    if session.blocks[i].kind == "user" and not session.blocks[i].steer then
      text = session.blocks[i].text
      break
    end
  end
  if session:is_busy() then
    return false, "the turn is still running"
  elseif not text then
    return false, "there is no prompt to retry"
  elseif session.last_outcome ~= "failed" and session.last_outcome ~= "cancelled" then
    return false, "the last turn is done; send a new message to go on"
  end
  if self:_is_disconnected() then
    -- After submit() is done with this buffer.
    vim.schedule(function()
      if not self._closed and self.session == session then
        self:_reconnect(text)
      end
    end)
    return true
  end
  return session:send_prompt(text)
end

---What the user has sent here, oldest first.
---@return string[]
function View:_sent_texts()
  local out = {}
  local function add(text)
    if text and vim.trim(text) ~= "" and text ~= out[#out] then
      out[#out + 1] = text
    end
  end
  if self._group then
    for _, msg in ipairs(self.session.messages) do
      if msg.from == "user" and group_mod.is_public(msg) then
        add(group_mod.public_text(msg))
      end
    end
  else
    for _, blk in ipairs(self.session.blocks) do
      add(blk.kind == "user" and blk.text or nil)
    end
  end
  return out
end

---Put an older or newer message of the user in the prompt. What was typed there comes back after the newest.
---@param dir -1|1
function View:browse_input(dir)
  if self._edit then
    return
  end
  local text, state = self:get_prompt_text(), self._browsing
  if not state or state.shown ~= text then
    local texts = self:_sent_texts()
    state = { texts = texts, at = #texts + 1, draft = text }
  end
  local at = state.at + dir
  if at < 1 or at > #state.texts + 1 then
    return
  end
  state.at = at
  self:_set_prompt(state.texts[at] or state.draft)
  state.shown = self:get_prompt_text()
  self._browsing = state
  self:focus_prompt(false)
end

---Start a fresh CLI session and clear the chat transcript in the Neovim buffer.
---In a channel this also archives the saved messages and ends all agent sessions. The agents stay, with new sessions.
function View:clear()
  if self._closed then
    return
  end
  if self._log_of then
    util.notify("use /clear in the channel; it ends all agents' sessions", vim.log.levels.WARN)
    return
  end
  local roster, pins = {}, {}
  if self._group then
    self.session:close()
    local ok, archived = self.session:archive()
    -- If the messages are still there, the agents are too.
    roster = ok and self.session:roster() or {}
    pins = ok and self.session:pins() or {}
    if archived then
      util.notify("earlier messages are kept in " .. vim.fn.fnamemodify(archived, ":~"))
    end
    self:_delete_logs()
  end
  self._initial_prompt = nil
  self._edit = nil
  self._read_seq, self._drawn_seq, self._unread, self._open = 0, 0, nil, {}
  if self._timer then
    pcall(function()
      self._timer:stop()
    end)
  end
  self:_stop_anim_timer(false)
  self._anim_targets = {}
  self._dirty = false
  self._restore_pending = false
  self._restore_snap = false

  local old_session = self.session
  self.session = self:_create_session()
  if old_session then
    old_session:stop()
  end
  if self._group then
    self.session:keep_topics(roster)
    self.session:keep_pins(pins)
  end

  self:render_now({ "" }, true)
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_call, win, function()
        vim.fn.winrestview({ topline = 1, topfill = 0, leftcol = 0, skipcol = 0 })
      end)
    end
  end
  self.session:start(nil)
end

function View:_with_modifiable(fn)
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local prev = vim.bo[self.buf].modifiable
  if not prev then
    vim.bo[self.buf].modifiable = true
  end
  self._internal_edit = self._internal_edit + 1
  local ok, err = pcall(fn)
  self._internal_edit = math.max(0, self._internal_edit - 1)
  if vim.api.nvim_buf_is_valid(self.buf) and vim.bo[self.buf].modifiable ~= prev then
    vim.bo[self.buf].modifiable = prev
  end
  if not ok then
    error(err, 0)
  end
end

function View:_snapshot_prompt()
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(self.buf, self._protected_end_row, -1, false)
  self._last_prompt_lines = (#lines > 0) and lines or { "" }
end

---@param snap_to_prompt? boolean
function View:_schedule_restore(snap_to_prompt)
  if self._closed then
    return
  end
  if snap_to_prompt then
    self._restore_snap = true
  end
  if self._restore_pending then
    return
  end
  self._restore_pending = true
  vim.schedule(function()
    if self._closed or not self._restore_pending or not vim.api.nvim_buf_is_valid(self.buf) then
      return
    end
    local snap = self._restore_snap == true
    self._restore_snap = false
    self:render_now(self._last_prompt_lines, snap)
  end)
end

function View:_setup_buf_guard()
  vim.api.nvim_buf_attach(self.buf, false, {
    on_bytes = function(_, _, _, sr, _, _, oer)
      if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
        return true
      end
      if self._internal_edit > 0 then
        return false
      end
      if self._restore_pending then
        return false
      end
      if sr < self._protected_end_row then
        local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
        local line_count = vim.api.nvim_buf_line_count(self.buf)
        local crossed_boundary = (sr + oer) >= self._protected_end_row
        local snap = crossed_boundary or (line_count <= 1) or (mode == "i")
        self:_schedule_restore(snap)
        return false
      end
      local line_count = vim.api.nvim_buf_line_count(self.buf)
      if line_count <= self._protected_end_row then
        self._last_prompt_lines = { "" }
        self:_schedule_restore(true)
        return false
      end
      self:_snapshot_prompt()
      return false
    end,
  })
end

function View:_sync_modifiable()
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return
  end
  local want = self:is_cursor_in_prompt()
  if vim.bo[self.buf].modifiable ~= want then
    vim.bo[self.buf].modifiable = want
  end
end

function View:_init_buffer()
  local lines = {
    "# Huddle · " .. self.session.provider_name,
    "",
    render.SEPARATOR,
    render.PROMPT_HEADER,
    "",
  }
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, lines)
  end)
  self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, 2, 0, {
    right_gravity = false,
  })
  self._protected_end_row = 4
  self._last_prompt_lines = { "" }
end

---Set up the buffer again after `:bdelete`, which keeps the buffer and its autocommands, but not its text, options,
---keymaps, and commands. The session goes on meanwhile, and the unsent prompt is kept.
function View:_restore_buffer()
  local prompt = self._unloaded_prompt
  if not prompt or self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  self._unloaded_prompt = nil
  -- First, so that loading does not look for a file of that name.
  vim.bo[self.buf].buftype = "nofile"
  vim.fn.bufload(self.buf)
  set_buf_options(self.buf)
  self._ranges, self._titles, self._title_marks, self._rails, self._hinted = {}, {}, {}, {}, nil
  self._restore_pending, self._restore_snap = false, false
  self:_with_modifiable(function()
    self:_init_buffer()
  end)
  self:_set_prompt(table.concat(prompt, "\n"))
  self:_setup_keymaps()
  self:_setup_buf_guard()
  self:render_now()
end

---@return integer
function View:_get_sep_row()
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return 0
  end
  if self._sep_mark then
    local pos = vim.api.nvim_buf_get_extmark_by_id(self.buf, sep_ns, self._sep_mark, {})
    if pos and pos[1] ~= nil then
      local line = vim.api.nvim_buf_get_lines(self.buf, pos[1], pos[1] + 1, false)[1]
      if line == render.SEPARATOR then
        return pos[1]
      end
    end
  end

  -- Recover boundary if user accidentally edited/deleted the separator line
  local all = vim.api.nvim_buf_get_lines(self.buf, 0, -1, false)
  for i = #all, 1, -1 do
    if all[i] == render.SEPARATOR then
      local row = i - 1
      self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, row, 0, {
        id = self._sep_mark,
        right_gravity = false,
      })
      return row
    end
  end
  for i = #all, 1, -1 do
    if all[i] == render.PROMPT_HEADER then
      return i - 1
    end
  end

  local row = #all
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, row, row, false, {
      render.SEPARATOR,
      render.PROMPT_HEADER,
      "",
    })
  end)
  self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, row, 0, {
    id = self._sep_mark,
    right_gravity = false,
  })
  return row
end

---@param close? boolean
function View:_stop_anim_timer(close)
  self._anim_running = false
  if self._anim_timer then
    local t = self._anim_timer
    pcall(function()
      t:stop()
      if close then
        t:close()
      end
    end)
    if close then
      self._anim_timer = nil
    end
  end
end

---@return integer? cells for text in the narrowest window
function View:_text_width()
  local width
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    local info = vim.fn.getwininfo(win)[1]
    if info then
      width = math.min(width or math.huge, info.width - info.textoff)
    end
  end
  return width
end

---The channel that this view shows, or that the agent of this log belongs to.
---@return huddle.Group?
function View:_channel_session()
  local home = self._log_of or self
  return home._group and home.session or nil
end

---@class huddle.TitleAction
---@field id string
---@field key? string|false
---@field label string
---@field detail? string
---@field run fun()

---The title covering the cursor row, if any.
---@return huddle.Title?
function View:_title_at_cursor()
  if self._closed or not self._group or not vim.api.nvim_buf_is_valid(self.buf) then
    return nil
  end
  if vim.api.nvim_get_current_buf() ~= self.buf then
    return nil
  end
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  local found
  for _, title in ipairs(self._titles) do
    if row0 >= title.row and row0 <= title.last_row then
      found = title
    end
  end
  return found
end

---Whether the cursor is on the line of the title itself, where the keys without `<localleader>` work.
---@param title? huddle.Title
---@return boolean
function View:_on_title_line(title)
  return title ~= nil and vim.api.nvim_get_current_buf() == self.buf and vim.api.nvim_win_get_cursor(0)[1] - 1 == title.row
end

---In a channel, open the log of the title at the cursor in the split at the right, or tell that there is none.
function View:open_thread_at_cursor()
  if not self:open_log_at_cursor(true) then
    util.notify("this message has no log", vim.log.levels.INFO)
  end
end

---In a channel, edit the message of the title at the cursor, and not another one that is waiting, as `edit_message` can.
function View:edit_title_at_cursor()
  local title = self:_title_at_cursor()
  local edit = title and vim.iter(self:_title_actions(title)):find(function(item)
    return item.id == "edit"
  end)
  if edit then
    edit.run()
  else
    util.notify("only a message of yours that is waiting can be edited", vim.log.levels.INFO)
  end
end

---Actions available for a message/answer/ack/workflow title, shared by inline hints and the action menu.
---@param title huddle.Title
---@param include_commands? boolean include answer-targeted Bot commands (for the menu)
---@return huddle.TitleAction[]
function View:_title_actions(title, include_commands)
  local km, session = config.options.keymaps, self.session
  local short = self:_on_title_line(title) and { reply = km.title_reply, edit = km.title_edit } or {}
  local out = {}
  local function add(id, key, label, run, detail)
    key = short[id] or key
    out[#out + 1] = { id = id, key = key, label = label, run = run, detail = detail }
  end
  local task = session.turn_of[title.block_id]
  if task then
    local writer = task.source or task
    if writer.member or writer.log_url then
      add("log", km.send, "log", function()
        self:open_log(task)
      end)
      add("thread", km.title_thread, "thread", function()
        self:open_log(task, true)
      end)
    end
    if vim.startswith(title.block_id, "step_") and can_open(task) then
      add("toggle", km.toggle_block, self._open[task.id] and "fold" or "answer", function()
        self:goto_block(title.block_id)
        self:_toggle_card_at_cursor()
      end)
    end
    if task.result and task.result.reply_to_ack then
      local ack_id = task.result.reply_to_ack
      add("goto_ack", nil, "go to ack (#a" .. ack_id .. ")", function()
        self:goto_ack(ack_id)
      end)
    end
    if task.live_id then
      add("reply", km.reply_answer, "add instruction", function()
        self:goto_block(title.block_id)
        self:reply_at_cursor()
      end)
    elseif task.reply_id and not vim.startswith(task.detail or "", "Recalled") then
      add("ref", km.refer_answer, "ref", function()
        self:goto_block(title.block_id)
        self:refer_at_cursor()
      end)
      if not task.bot and session.topics[task.name] then
        add("reply", km.reply_answer, "reply", function()
          self:goto_block(title.block_id)
          self:reply_at_cursor()
        end)
      end
    end
    if task.paused then
      add("retry", km.retry, "resume", function()
        local ok, err = session:retry_or_resume(task)
        if not ok then
          util.notify(err or "failed to resume", vim.log.levels.INFO)
        end
      end)
    elseif session:can_retry(task) then
      add("retry", km.retry, "retry", function()
        local ok, err = session:retry_or_resume(task)
        if not ok then
          util.notify(err or "failed to retry", vim.log.levels.INFO)
        end
      end)
    end
    if task.state ~= "over" then
      add("cancel", km.cancel, "cancel", function()
        session:cancel_task(task)
      end)
    end
  end

  local ack = not task and session:ack_of_block(title.block_id) or nil
  if ack then
    if ack.ack_of_run then
      local run_id = ack.ack_of_run
      if #self:_steps_with_log(run_id) > 0 then
        add("log", km.send, "log", function()
          self:open_run_log(run_id)
        end)
        add("thread", km.title_thread, "thread", function()
          self:open_run_log(run_id, true)
        end)
      end
      local run_retryable = session:_retryable_of_run(run_id)
      if #run_retryable > 0 then
        local has_paused = vim.iter(run_retryable):any(function(t) return t.paused ~= nil end)
        local has_failed = vim.iter(run_retryable):any(function(t) return t.paused == nil end)
        add("retry", km.retry, has_paused and not has_failed and "resume" or "retry", function()
          local ok, err = session:retry_or_resume_run(run_id)
          if not ok then
            util.notify(err or "failed to retry", vim.log.levels.INFO)
          end
        end)
      end
      if session._runs[run_id] then
        add("cancel_run", km.cancel, "cancel", function()
          session:cancel_run(run_id)
        end)
      end
    else
      local ack_task = session:task_of_ack(ack.ack_id)
      local writer = ack_task and (ack_task.source or ack_task)
      if writer and (writer.member or writer.log_url) then
        add("log", km.send, "log", function()
          self:open_log(ack_task)
        end)
        add("thread", km.title_thread, "thread", function()
          self:open_log(ack_task, true)
        end)
      end
      if ack_task and ack_task.state ~= "over" then
        if ack_task.live_id then
          add("reply", km.reply_answer, "add instruction", function()
            self:goto_block(title.block_id)
            self:reply_at_cursor()
          end)
        end
        if ack_task.paused then
          add("retry", km.retry, "resume", function()
            local ok, err = session:retry_or_resume(ack_task)
            if not ok then
              util.notify(err or "failed to resume", vim.log.levels.INFO)
            end
          end)
        end
        add("cancel", km.cancel, "cancel", function()
          session:cancel_task(ack_task)
        end)
      end
    end
    local ans = session:answer_of_ack(ack.ack_id)
    if ans then
      add("goto_answer", nil, "go to answer (#r" .. ans.reply_id .. ")", function()
        self:goto_block(ans.id)
      end)
    end
  end

  local fold_run_id = not task and not ack and title.block_id:match("^fold_(.*)") or nil
  if fold_run_id then
    local card = session.cards[fold_run_id]
    if card and not card.is_message then
      local has_open = vim.iter(session._tasks):any(function(t)
        local mark = t.msg and t.msg.workflow
        return mark and mark.id == fold_run_id and t.state ~= "over"
      end)
      if has_open then
        add("cancel_run", km.cancel, "cancel", function()
          session:cancel_run(fold_run_id)
        end)
      end
    end
  end

  local msg = session:message_of(title.block_id)
  if msg and session:is_editable(msg) and (not task or task.state == "queued") then
    add("edit", km.edit_message, "edit", function()
      self:edit_message(msg)
    end)
  end
  if #self:_sendable(title.block_id) > 0 then
    add("send_now", km.send_now, "send now", function()
      self:goto_block(title.block_id)
      self:send_now()
    end)
  end
  if session:recallable_at(title.block_id) then
    add("recall", km.recall, "recall", function()
      local recall_msg = session:recallable_at(title.block_id)
      if recall_msg then
        local ok, err = session:recall({ recall_msg })
        if not ok then
          util.notify(err or "failed to recall", vim.log.levels.WARN)
        end
      end
    end)
  end

  if include_commands and task and task.reply_id and not vim.startswith(task.detail or "", "Recalled") then
    local bot_commands = require("huddle.bot_commands")
    local reply_id = task.reply_id
    for _, cmd in ipairs(bot_commands.list_valid()) do
      if cmd.answer then
        local cmd_name = cmd.name
        add("cmd:" .. cmd_name, nil, "/" .. cmd_name .. " #r" .. reply_id, function()
          local ok, err = bot_commands.invoke(self, cmd_name, "#r" .. reply_id, function(fn)
            vim.schedule(function()
              if not self._closed then
                fn()
              end
            end)
          end)
          if not ok then
            util.notify(err or ("failed to run /" .. cmd_name), vim.log.levels.WARN)
          end
        end, cmd.description)
      end
    end
  end

  return out
end

---The keys that work on a message.
---@param title huddle.Title
---@return string[]
function View:_action_hints(title)
  local km = config.options.keymaps
  local actions = self:_title_actions(title, false)
  local out = {}
  if #actions > 0 and km.actions then
    out[#out + 1] = render.key_label(km.actions) .. " menu"
  end
  for _, action in ipairs(actions) do
    -- The thread has no other key, for the lines below the title.
    if action.key and (action.id ~= "thread" or self:_on_title_line(title)) then
      out[#out + 1] = render.key_label(action.key) .. " " .. action.label
    end
  end
  return out
end

---Open the action menu for the message/answer/ack/workflow title at the cursor.
function View:open_actions()
  local title = self:_title_at_cursor()
  if not title then
    util.notify("move the cursor to a message or answer title", vim.log.levels.INFO)
    return
  end
  local block_id = title.block_id
  local session = self.session
  local actions = self:_title_actions(title, true)
  if #actions == 0 then
    util.notify("no actions available here", vim.log.levels.INFO)
    return
  end
  vim.ui.select(actions, {
    prompt = "Actions",
    format_item = function(item)
      local key = item.key and (render.key_label(item.key) .. "  ") or ""
      local desc = item.detail and (" — " .. item.detail) or ""
      return key .. item.label .. desc
    end,
  }, function(chosen)
    if not chosen or self._closed or self.session ~= session then
      return
    end
    local current
    for _, t in ipairs(self._titles) do
      if t.block_id == block_id then
        current = t
        break
      end
    end
    if not current then
      util.notify("that message is no longer available", vim.log.levels.INFO)
      return
    end
    local latest_actions = self:_title_actions(current, true)
    local matched
    for _, item in ipairs(latest_actions) do
      if item.id == chosen.id then
        matched = item
        break
      end
    end
    if not matched then
      util.notify("action is no longer available: " .. chosen.label, vim.log.levels.INFO)
      return
    end
    matched.run()
  end)
end

---Draw the right side of a title: when and how it went, and the keys if the cursor is on the message.
---@param title huddle.Title
---@param hints? string[]
function View:_draw_title(title, hints)
  local chunks = title.meta
  if hints and #hints > 0 then
    local room = title.room - 1
    while #hints > 1 and vim.fn.strdisplaywidth(table.concat(hints, " · ")) > room do
      hints[#hints] = nil
    end
    local text = table.concat(hints, " · ")
    if vim.fn.strdisplaywidth(text) <= room then
      local both = vim.fn.strdisplaywidth(text) + 3 + render.chunks_width(chunks) <= room
      chunks = vim.list_extend({ { text, "HuddleActionHint" } }, both and vim.list_extend({ { "   " } }, chunks) or { { " " } })
    end
  end
  if #chunks == 0 and not self._title_marks[title] then
    return
  end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, title.row, 0, {
    id = self._title_marks[title],
    virt_text = #chunks > 0 and chunks or { { "" } },
    virt_text_pos = "right_align",
    hl_mode = "combine",
    priority = 230,
  })
  if ok then
    self._title_marks[title] = id
  end
end

---Show the keys for the message at the cursor in its title, and nowhere else.
function View:_update_hint()
  if self._closed or not self._group or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local found = self:_title_at_cursor()
  local on_line = self:_on_title_line(found)
  if found ~= self._hinted or on_line ~= self._hinted_line then
    self._hinted_line = on_line
    if self._hinted then
      self:_draw_title(self._hinted)
    end
    self._hinted = found
    if found then
      self:_draw_title(found, self:_action_hints(found))
    end
  end
end

---Draw the bars at the left of the messages.
---@param rails table<integer, string>
---@param from integer rows before this one still have the text they had
---@param rows integer
function View:_draw_rails(rails, from, rows)
  -- A long transcript has a bar on each line, and while an agent writes, only the last lines change.
  for row = 0, from - 1 do
    if rails[row] ~= self._rails[row] then
      from = row
      break
    end
  end
  self._rails = rails
  vim.api.nvim_buf_clear_namespace(self.buf, rail_ns, from, -1)
  for row = from, rows - 1 do
    if rails[row] then
      vim.api.nvim_buf_set_extmark(self.buf, rail_ns, row, 0, {
        virt_text = { { "  ", rails[row] == "HuddleUser" and "HuddleUserLine" or nil } },
        virt_text_pos = "inline",
        hl_mode = "combine",
        priority = 100,
      })
      vim.api.nvim_buf_set_extmark(self.buf, rail_ns, row, 0, {
        virt_text = { { "▎", rails[row] } },
        virt_text_win_col = 0,
        virt_text_repeat_linebreak = true,
        hl_mode = "combine",
        priority = 100,
      })
    end
  end
end

---@return table[] left, table[] right virtual text of the line above the prompt
function View:_composer_header()
  local km = config.options.keymaps
  local send, stop = render.key_label(km.send_insert), render.key_label(km.cancel)
  local meta = "HuddleMeta"
  if self._edit then
    return { { "✎ Editing a sent message", "HuddleComposerEdit" }, { " · its tasks are on hold", meta } },
      { { (send and send .. " send · " or "") .. "unchanged: " .. self:_leave_edit_hint() .. " ", meta } }
  end
  local right = { { stop and self.session:is_busy() and (stop .. " stop ") or "", meta } }
  local send_hint = send and (" · " .. send .. " send") or ""
  if self._group then
    return { { "#" .. self._channel, "HuddlePromptHeader" }, { " · @ mention · # ref · /add bot" .. send_hint, meta } }, right
  elseif self._log_of and self.session.workflow_bot then
    return { { "Log of " .. (self.session.group_name or self.session.provider_name), "HuddlePromptHeader" }, { " · internal workflow agent", meta } }, right
  end
  return { { "Message " .. (self.session.group_name or self.session.provider_name), "HuddlePromptHeader" }, { send_hint, meta } }, right
end

---Mark the first line of the prompt, and highlight mentions and the like while they are typed.
function View:_decorate_prompt()
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(self.buf, prompt_ns, 0, -1)
  local first = self._protected_end_row
  local lines = vim.api.nvim_buf_get_lines(self.buf, first, -1, false)
  for i = 1, #lines do
    vim.api.nvim_buf_set_extmark(self.buf, prompt_ns, first + i - 1, 0, {
      virt_text = { { i == 1 and "› " or "  ", self._edit and "HuddleComposerEdit" or "HuddlePromptHeader" } },
      virt_text_pos = "inline",
      -- Typed text goes after it.
      right_gravity = false,
    })
  end
  local channel = self:_channel_session()
  if channel then
    local hls = {}
    render.add_token_hls(hls, lines, first, channel, (self._log_of or self)._agent_groups, self._log_of ~= nil)
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_set_extmark, self.buf, prompt_ns, h.row, h.col_start, {
        end_row = h.row,
        end_col = h.col_end,
        hl_group = h.hl_group,
        priority = h.priority,
      })
    end
  end
end

---@param frame? integer
function View:_update_winbar(frame)
  if not config.options.winbar then
    return
  end
  local text = render.build_winbar(self.session, frame, self._agent_groups, self._focus)
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.wo[win].winbar ~= text then
      vim.wo[win].winbar = text
    end
  end
end

function View:_render_animation_frame()
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(self.buf, anim_ns, 0, -1)
  if #self._anim_targets == 0 then
    return
  end
  self:_update_winbar(self._anim_frame)
  local line_count = vim.api.nvim_buf_line_count(self.buf)
  local now_ns = vim.uv.hrtime()
  local frame = self._anim_frame
  for _, t in ipairs(self._anim_targets) do
    if t.row >= 0 and t.row < line_count then
      local line = vim.api.nvim_buf_get_lines(self.buf, t.row, t.row + 1, false)[1] or ""
      local marks = render.build_animation_extmarks(t, line, frame, now_ns)
      for _, m in ipairs(marks) do
        pcall(vim.api.nvim_buf_set_extmark, self.buf, anim_ns, m.row, m.col, m.opts)
      end
    end
  end
end

function View:_sync_anim_timer()
  if self._closed or #self._anim_targets == 0 or #vim.api.nvim_list_uis() == 0 then
    self:_stop_anim_timer(false)
    return
  end
  if self._anim_running then
    return
  end
  if not self._anim_timer then
    self._anim_timer = vim.uv.new_timer()
  end
  if not self._anim_timer then
    return
  end
  self._anim_running = true
  self._anim_timer:start(render.ANIM_INTERVAL_MS, render.ANIM_INTERVAL_MS, function()
    vim.schedule(function()
      if self._closed or #self._anim_targets == 0 then
        self:_stop_anim_timer(false)
        return
      end
      self._anim_frame = self._anim_frame + 1
      self:_render_animation_frame()
    end)
  end)
end

function View:schedule_render()
  if self._closed or self._dirty then
    return
  end
  self._dirty = true
  local delay = config.options.render_throttle_ms or 32
  if not self._timer then
    self._timer = vim.uv.new_timer()
  end
  if not self._timer then
    self._dirty = false
    self:render_now()
    return
  end
  self._timer:start(delay, 0, function()
    vim.schedule(function()
      if self._closed then
        return
      end
      self._dirty = false
      self:render_now()
    end)
  end)
end

---Scroll back if the text got shorter and leaves empty rows below it, for example when a long permission request is
---answered. Neovim keeps the first row of the window, so the transcript would be out of sight.
---@param win integer
local function fill_window(win)
  vim.api.nvim_win_call(win, function()
    local view = vim.fn.winsaveview()
    if view.topline == 1 or vim.api.nvim_win_text_height(win, { start_row = view.topline - 1 }).all >= vim.api.nvim_win_get_height(win) then
      return
    end
    local cursor = vim.api.nvim_win_get_cursor(win)
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(0), 0 })
    vim.cmd("normal! zb")
    vim.api.nvim_win_set_cursor(win, cursor)
  end)
end

---@param override_prompt_lines? string[]
---@param snap_to_prompt? boolean
---@param preserve_cursor? boolean
function View:render_now(override_prompt_lines, snap_to_prompt, preserve_cursor)
  if self._closed or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  self:_restore_buffer()
  if self._timer then
    pcall(function()
      self._timer:stop()
    end)
  end
  if self._log_of and #vim.fn.win_findbuf(self.buf) == 0 then
    -- Rendered when it is shown.
    self:_stop_anim_timer(false)
    self._dirty = false
    return
  end
  self:_stop_anim_timer(false)
  self._anim_targets = {}
  self._dirty = false

  local use_prompt = override_prompt_lines or (self._restore_pending and self._last_prompt_lines)
  local sep_row
  local need_restore_header
  if use_prompt then
    sep_row = math.max(0, self._protected_end_row - 2)
    need_restore_header = true
  else
    sep_row = self:_get_sep_row()
    -- Ensure separator + prompt header remain intact
    local tail = vim.api.nvim_buf_get_lines(self.buf, sep_row, sep_row + 2, false)
    need_restore_header = (tail[1] ~= render.SEPARATOR or tail[2] ~= render.PROMPT_HEADER)
  end

  -- Before rendering: rows of tasks that a cursor is on.
  local task_rows = {}
  for _, win in ipairs(self._group and vim.fn.win_findbuf(self.buf) or {}) do
    local row0 = vim.api.nvim_win_get_cursor(win)[1] - 1
    local r = row0 < sep_row and self:_task_range_at(row0)
    if r then
      task_rows[win] = { id = r.block_id, on_title = row0 == r.title_row }
    end
  end

  if self._focus and not self.session.topics[self._focus] then
    -- It was removed.
    self:_leave_focus()
  end
  if self._group and vim.fn.bufwinid(self.buf) ~= -1 then
    self._drawn_seq = self.session._over_seq
    if not self:_hides_unread() then
      self:mark_read()
    end
  end
  self._width = self:_text_width()
  local new_lines, hls, ranges, anim_targets, decor, extra =
    render.build_transcript(self.session, {
      width = self._width,
      channel = self:_channel_session(),
      blocks = self:_visible_blocks(),
      focus = self._focus,
      unread = self._unread,
    })
  local same_rows = 0 -- lines at the start that are not replaced
  local new_sep_row = #new_lines
  local delta = new_sep_row - sep_row

  -- Snapshot window cursors & follow state
  local win_states = {}
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      local cur = vim.api.nvim_win_get_cursor(win)
      local row0 = cur[1] - 1
      local last_vis = vim.fn.line("w$", win) - 1
      local in_prompt = row0 > sep_row
      local at_bottom = last_vis >= math.max(0, sep_row - 2)
      if row0 < sep_row - 1 then
        -- The user is reading there. Output comes all the time, and the cursor could never get anywhere if it had to
        -- follow it.
        at_bottom = false
      end
      win_states[#win_states + 1] = {
        win = win,
        row0 = row0,
        col = cur[2],
        in_prompt = in_prompt,
        at_bottom = at_bottom,
      }
    end
  end

  self:_with_modifiable(function()
    if use_prompt then
      local prompt_lines = (#use_prompt > 0) and use_prompt or { "" }
      local combined = vim.list_extend(vim.deepcopy(new_lines), { render.SEPARATOR, render.PROMPT_HEADER })
      vim.list_extend(combined, prompt_lines)
      vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, combined)
    elseif need_restore_header then
      local existing_prompt = vim.api.nvim_buf_get_lines(self.buf, sep_row, -1, false)
      local start_idx = 1
      if existing_prompt[1] == render.SEPARATOR then
        start_idx = 2
      end
      if existing_prompt[start_idx] == render.PROMPT_HEADER then
        start_idx = start_idx + 1
      end
      local combined = vim.list_extend(vim.deepcopy(new_lines), { render.SEPARATOR, render.PROMPT_HEADER })
      if start_idx <= #existing_prompt then
        for i = start_idx, #existing_prompt do
          combined[#combined + 1] = existing_prompt[i]
        end
      else
        combined[#combined + 1] = ""
      end
      vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, combined)
    else
      local old_lines = vim.api.nvim_buf_get_lines(self.buf, 0, sep_row, false)
      local old_len = #old_lines
      local new_len = #new_lines
      local min_len = math.min(old_len, new_len)
      local prefix = 0
      while prefix < min_len and old_lines[prefix + 1] == new_lines[prefix + 1] do
        prefix = prefix + 1
      end
      local suffix = 0
      while suffix < (min_len - prefix) and old_lines[old_len - suffix] == new_lines[new_len - suffix] do
        suffix = suffix + 1
      end
      same_rows = prefix
      local old_end = old_len - suffix
      local new_end = new_len - suffix
      if prefix < old_end or prefix < new_end then
        local slice = {}
        for i = prefix + 1, new_end do
          slice[#slice + 1] = new_lines[i]
        end
        vim.api.nvim_buf_set_lines(self.buf, prefix, old_end, false, slice)
      end
    end
  end)

  self._sep_mark = vim.api.nvim_buf_set_extmark(self.buf, sep_ns, new_sep_row, 0, {
    id = self._sep_mark,
    right_gravity = false,
  })
  self._protected_end_row = new_sep_row + 2
  self._restore_pending = false
  self._restore_snap = false
  self:_snapshot_prompt()
  self._ranges = ranges
  self._anim_targets = anim_targets or {}
  if #self._anim_targets == 0 then
    self._anim_frame = 0
  end

  self._agent_groups = extra.agent_groups
  self:_draw_rails(extra.rails, same_rows, new_sep_row)
  vim.api.nvim_buf_clear_namespace(self.buf, hl_ns, 0, -1)
  self._titles, self._title_marks, self._hinted = extra.titles, {}, nil
  for _, title in ipairs(self._titles) do
    self:_draw_title(title)
  end
  local line_count = vim.api.nvim_buf_line_count(self.buf)
  for _, h in ipairs(hls) do
    if h.row >= 0 and h.row < line_count then
      if h.behind then
        -- The background of a line_hl_group would hide the others.
        pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, h.row, 0, {
          end_row = h.row + 1,
          end_col = 0,
          hl_group = h.hl_group,
          hl_eol = true,
          priority = 90,
        })
      elseif h.col_start == 0 and h.col_end == -1 then
        pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, h.row, 0, {
          line_hl_group = h.hl_group,
        })
      else
        pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, h.row, h.col_start, {
          end_row = h.row,
          end_col = h.col_end,
          hl_group = h.hl_group,
          priority = h.priority or 200,
        })
      end
    end
  end
  for _, d in ipairs(decor or {}) do
    if d.row >= 0 and d.row < line_count then
      pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, d.row, d.col or 0, {
        virt_text = d.virt_text,
        virt_text_pos = d.virt_text_pos,
        virt_lines = d.virt_lines,
        virt_lines_above = d.virt_lines_above,
        end_col = d.end_col,
        conceal = d.conceal,
        hl_mode = d.hl_mode,
        priority = d.priority or 200,
      })
    end
  end
  if new_sep_row < line_count then
    -- As wide as any window.
    pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, new_sep_row, 0, {
      virt_text = { { ("─"):rep(math.max(vim.o.columns, 48)), self._edit and "HuddleComposerEdit" or "HuddleSeparator" } },
      virt_text_pos = "overlay",
      line_hl_group = "HuddleSeparator",
    })
  end
  if new_sep_row + 1 < line_count then
    local left, right = self:_composer_header()
    local covered = vim.fn.strdisplaywidth(render.PROMPT_HEADER)
    left[#left + 1] = { (" "):rep(math.max(0, covered - render.chunks_width(left))) }
    pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, new_sep_row + 1, 0, {
      virt_text = left,
      virt_text_pos = "overlay",
      line_hl_group = "HuddlePromptHeader",
    })
    if render.chunks_width(left) + render.chunks_width(right) < (self._width or 80) then
      pcall(vim.api.nvim_buf_set_extmark, self.buf, hl_ns, new_sep_row + 1, 0, { virt_text = right, virt_text_pos = "right_align" })
    end
  end
  self:_decorate_prompt()
  self:_update_winbar(self._anim_frame)
  self:_render_animation_frame()
  self:_sync_anim_timer()

  local total_lines = vim.api.nvim_buf_line_count(self.buf)
  local cur_win = vim.api.nvim_get_current_win()
  for _, st in ipairs(win_states) do
    if vim.api.nvim_win_is_valid(st.win) then
      if snap_to_prompt and st.win == cur_win then
        local target_row = math.min(total_lines, new_sep_row + 3)
        pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, 0 })
      elseif st.in_prompt then
        local target_row = math.min(total_lines, math.max(new_sep_row + 3, st.row0 + delta + 1))
        local line_len = #(vim.api.nvim_buf_get_lines(self.buf, target_row - 1, target_row, false)[1] or "")
        pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, math.min(st.col, line_len) })
        if delta < 0 then
          fill_window(st.win)
        end
      elseif task_rows[st.win] then
        for _, r in ipairs(ranges) do
          if r.block_id == task_rows[st.win].id then
            -- The status line goes away when the task is done.
            local row = (task_rows[st.win].on_title and r.title_row or r.anchor_row) + 1
            if vim.api.nvim_win_get_cursor(st.win)[1] ~= row then
              pcall(vim.api.nvim_win_set_cursor, st.win, { row, st.col })
            end
            break
          end
        end
      elseif preserve_cursor then
        local max_row = math.max(1, math.min(total_lines, new_sep_row))
        local target_row = math.min(max_row, math.max(1, st.row0 + 1))
        local line_len = #(vim.api.nvim_buf_get_lines(self.buf, target_row - 1, target_row, false)[1] or "")
        pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, math.min(st.col, line_len) })
      elseif st.at_bottom and new_sep_row > 0 then
        local target_row = math.min(total_lines, math.max(1, new_sep_row))
        if st.win ~= cur_win or vim.api.nvim_get_mode().mode:sub(1, 1) ~= "v" then
          pcall(vim.api.nvim_win_set_cursor, st.win, { target_row, 0 })
        end
      end
    end
  end

  self:_sync_modifiable()
  self:_update_hint()
end

---@return string
function View:get_prompt_text()
  local sep_row = self:_get_sep_row()
  local lines = vim.api.nvim_buf_get_lines(self.buf, sep_row + 2, -1, false)
  return table.concat(lines, "\n")
end

---The prompt lines above and below a buffer row.
---@param row0 integer
---@return { above: string[], below: string[] }
function View:get_prompt_lines(row0)
  return {
    above = vim.api.nvim_buf_get_lines(self.buf, self:_get_sep_row() + 2, row0, false),
    below = vim.api.nvim_buf_get_lines(self.buf, row0 + 1, -1, false),
  }
end

function View:clear_prompt()
  local sep_row = self:_get_sep_row()
  self:_with_modifiable(function()
    vim.api.nvim_buf_set_lines(self.buf, sep_row + 2, -1, false, { "" })
  end)
  self:_snapshot_prompt()
end

---@param text string
function View:append_prompt_text(text)
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local sep_row = self:_get_sep_row()
  local existing = vim.api.nvim_buf_get_lines(self.buf, sep_row + 2, -1, false)
  local insert_lines = util.split_lines(text)
  if #insert_lines == 0 then
    return
  end
  self:_with_modifiable(function()
    if #existing == 1 and existing[1] == "" then
      vim.api.nvim_buf_set_lines(self.buf, sep_row + 2, -1, false, insert_lines)
    else
      vim.api.nvim_buf_set_lines(self.buf, #existing + sep_row + 2, -1, false, insert_lines)
    end
  end)
  self:_snapshot_prompt()
end

---Add text that the user has not written to the prompt. If a sent message is being edited there, it is added to the
---draft that comes back afterwards.
---@param text string
function View:add_draft(text)
  local edit = self._edit
  local before = edit and edit.draft or self:get_prompt_text()
  if vim.trim(before) ~= "" then
    text = "\n" .. text
  end
  if edit then
    edit.draft = before == "" and text or (before .. "\n" .. text)
  else
    self:append_prompt_text(text)
  end
end

---@param enter_insert? boolean
function View:focus_prompt(enter_insert)
  if not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  local sep_row = self:_get_sep_row()
  local last_row = vim.api.nvim_buf_line_count(self.buf)
  local target_row = math.max(sep_row + 3, last_row)
  if target_row > last_row then
    self:_with_modifiable(function()
      vim.api.nvim_buf_set_lines(self.buf, last_row, last_row, false, { "" })
    end)
    self:_snapshot_prompt()
    target_row = last_row + 1
  end
  local line = vim.api.nvim_buf_get_lines(self.buf, target_row - 1, target_row, false)[1] or ""
  local win = vim.fn.bufwinid(self.buf)
  if win ~= -1 and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_set_cursor, win, { target_row, #line })
  end
  self:_sync_modifiable()
  if enter_insert then
    vim.cmd("startinsert!")
  end
end

---@param row0? integer
---@return huddle.BlockRange?
function View:_collapsible_at(row0)
  if row0 == nil then
    row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  end
  for _, r in ipairs(self._ranges) do
    if r.collapsible and row0 >= r.start_row and row0 <= r.end_row then
      return r
    end
  end
  return nil
end

---@param target "prompt"|"change"|"error"
---@param blk huddle.Block
---@return boolean
local function is_jump_target(target, blk)
  if target == "prompt" then
    return blk.kind == "user"
  elseif target == "change" then
    return blk.files ~= nil or blk.changes ~= nil or (blk.kind == "tool_call" and blk.tool_kind == "edit")
  end
  return (blk.kind == "tool_call" and blk.status == "failed") or ((blk.kind == "notice" or blk.kind == "status" or blk.kind == "step") and blk.level == "error")
end

---@param target "prompt"|"change"|"error"
---@param dir 1|-1
function View:jump(target, dir)
  local blocks = {}
  for _, blk in ipairs(self:_visible_blocks() or self.session.blocks) do
    blocks[blk.id] = blk
  end
  local rows = {}
  for _, r in ipairs(self._ranges) do
    if blocks[r.block_id] and is_jump_target(target, blocks[r.block_id]) then
      rows[#rows + 1] = r.anchor_row
    end
  end
  if target == "prompt" then
    rows[#rows + 1] = self:_get_sep_row() + 2
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local left, dest = vim.v.count1, nil
  for i = dir == 1 and 1 or #rows, dir == 1 and #rows or 1, dir do
    if (rows[i] - row) * dir > 0 then
      dest = rows[i]
      left = left - 1
      if left == 0 then
        break
      end
    end
  end
  if not dest then
    util.notify(string.format("no %s %s", dir == 1 and "next" or "previous", target), vim.log.levels.INFO)
    return
  end
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { math.min(dest + 1, vim.api.nvim_buf_line_count(self.buf)), 0 })
end

---Put the files of a turn in the quickfix list: the turn at the cursor, or else the last one.
---@return boolean
function View:open_changed_files()
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local at_cursor = nil
  for _, r in ipairs(self._ranges) do
    if row >= r.start_row and row <= r.end_row then
      at_cursor = r.block_id
    end
  end
  local target = nil
  for _, blk in ipairs(self.session.blocks) do
    if blk.files then
      target = blk
      if blk.id == at_cursor then
        break
      end
    end
  end
  if not target then
    util.notify("no edited files in this chat yet", vim.log.levels.INFO)
    return false
  end
  vim.fn.setqflist({}, " ", { title = "huddle: edited files", items = changes.quickfix_items(target.files) })
  vim.cmd("botright copen")
  return true
end

---Quote transcript lines in the prompt together with a comment.
---@param quoted string[]
---@param row0 integer first quoted row
function View:quote(quoted, row0)
  if row0 >= self:_get_sep_row() then
    util.notify("select text in the transcript to quote it", vim.log.levels.INFO)
    return
  end
  while #quoted > 0 and vim.trim(quoted[#quoted]) == "" do
    quoted[#quoted] = nil
  end
  if #quoted == 0 then
    util.notify("nothing to quote", vim.log.levels.INFO)
    return
  end
  -- Diff and output lines do not say where they come from.
  local source = nil
  for _, r in ipairs(self._ranges) do
    if row0 >= r.start_row and row0 <= r.end_row then
      for _, blk in ipairs(self.session.blocks) do
        if blk.id == r.block_id and row0 > r.anchor_row then
          if blk.kind == "tool_call" then
            source = blk.title
          elseif blk.kind == "permission" and not blk.is_question then
            source = blk.tool_call.title or blk.tool_call.name
          end
        end
      end
    end
  end
  local out = {}
  if source then
    out[1] = "About " .. tostring(source):gsub("%s+", " ") .. ":"
  end
  for _, line in ipairs(quoted) do
    out[#out + 1] = line == "" and ">" or ("> " .. line)
  end
  local session = self.session
  vim.ui.input({ prompt = "Comment (empty: quote only): " }, function(text)
    if text == nil or self._closed or self.session ~= session then
      return
    end
    local comment = vim.trim(text)
    if comment ~= "" then
      vim.list_extend(out, { "", comment })
    end
    if vim.trim(self:get_prompt_text()) ~= "" then
      table.insert(out, 1, "")
    end
    self:append_prompt_text(table.concat(out, "\n"))
    util.notify("added to your prompt", vim.log.levels.INFO)
  end)
end

---@return boolean
function View:toggle_block_at_cursor()
  if self:_toggle_card_at_cursor() then
    return true
  end
  local r = self:_collapsible_at()
  if not r then
    return false
  end
  return self.session:toggle_block(r.block_id)
end

---@return boolean
function View:open_tool_output_at_cursor()
  local r = self:_collapsible_at()
  if not r then
    util.notify("cursor is not on a tool block", vim.log.levels.INFO)
    return false
  end
  local target = nil
  for _, blk in ipairs(self.session.blocks) do
    if blk.id == r.block_id and blk.kind == "tool_call" then
      target = blk
      break
    end
  end
  if not target then
    util.notify("cursor is not on a tool block", vim.log.levels.INFO)
    return false
  end
  local lines = render.build_tool_full_output(target)
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.bo[scratch].buftype = "nofile"
  vim.bo[scratch].bufhidden = "wipe"
  vim.bo[scratch].swapfile = false
  vim.bo[scratch].filetype = "markdown"
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, lines)
  vim.bo[scratch].modifiable = false
  vim.cmd("botright split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, scratch)
  vim.wo[win].wrap = false
  vim.keymap.set("n", "q", function()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end, { buffer = scratch, silent = true, desc = "Close tool output preview" })
  return true
end

---@param row0 integer
---@return boolean
function View:is_row_in_prompt(row0)
  local sep_row = self:_get_sep_row()
  return row0 >= sep_row + 2
end

---@return boolean
function View:is_cursor_in_prompt()
  local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
  return self:is_row_in_prompt(row0)
end

---Mention an agent in the prompt of the channel.
---@param name string
function View:mention(name)
  self:show()
  self:append_prompt_text("@" .. name .. " ")
  self:focus_prompt(false)
end

---In the log of an agent, give the agent a command of its CLI.
---@param cmd string
---@param text string the whole prompt
---@return boolean handled, string? err
function View:_send_agent_command(cmd, text)
  if not cmd:match("^[%w_:.%-]+$") then
    -- Such as a path.
    return false
  end
  if group_mod.is_command(cmd) then
    local is_known = vim.iter(require("huddle.completion").get_command_entries(self.session)):any(function(entry)
      return entry.name:lower() == cmd
    end)
    if not is_known then
      return true, string.format("/%s is a command of the channel, not of %s. Use it in #%s", cmd, self.session.provider_name, self._log_of._channel)
    end
  end
  local ok, err = self._log_of.session:send_command(self.session.group_key, text)
  return true, not ok and err or nil
end

---@param trimmed string
---@return boolean handled, string? err why the command was refused
function View:_handle_slash_command(trimmed)
  local cmd, rest = trimmed:match("^/(%S+)%s*(.*)$")
  if not cmd then
    return false
  end
  cmd = cmd:lower()
  if self._log_of and self.session.removed then
    return true, self.session.group_name .. " was removed from the channel"
  elseif self._log_of and self.session.workflow_bot then
    return true, self.session.group_name .. " is an internal workflow agent"
  end
  if cmd == "clear" and rest == "" then
    if self._log_of then
      -- To the agent it is the same, and the channel keeps its messages.
      local ok, err = self._log_of.session:reset_thread(self.session.group_key)
      if ok then
        local fresh = self._log_of.session.members[self.session.group_key]
        local log = fresh and self._log_of._logs[fresh]
        if log and log ~= self then
          -- After submit() is done with this buffer.
          vim.schedule(function()
            if not log._closed and vim.api.nvim_buf_is_valid(log.buf) then
              show_buf(log.buf)
              log:render_now()
              log:focus_prompt(false)
            end
          end)
        end
      end
      return true, not ok and err or nil
    end
    self:clear()
    return true
  end
  if cmd == "retry" and not self._group and not self._log_of then
    local is_own = vim.iter(self.session.commands or {}):any(function(entry)
      return entry.name == "retry"
    end)
    if not is_own then
      if rest ~= "" then
        return true, "/retry takes no arguments; it sends the last prompt again"
      end
      local ok, err = self:_retry_last()
      return true, not ok and err or nil
    end
  end
  if cmd == "channel" and self._group then
    local channel, err = group_mod.channel_name(rest)
    if not channel then
      return true, err
    end
    -- After submit() is done with this buffer.
    vim.schedule(function()
      if rest == "" then
        M.select_channel(self._cwd)
      else
        M.open_channel({ cwd = self._cwd, channel = channel })
      end
    end)
    return true
  end
  if cmd == "handoff" then
    local relay = require("huddle.relay")
    local ok, err
    if self._group then
      ok, err = relay.channel_handoff(self, rest)
    else
      ok, err = relay.chat_handoff(self, rest)
    end
    return true, not ok and err or nil
  end
  if cmd == "add" and self._group then
    local ok, err = self.session:send_prompt(trimmed)
    return true, not ok and err or nil
  end
  if channel_commands.REPLACED[cmd] and self._group then
    return true, string.format("there is no /%s any more; %s", cmd, channel_commands.REPLACED[cmd])
  end
  if cmd == "recall" and self._group then
    if rest ~= "" then
      local ok, err = self.session:recall_named(rest)
      return true, not ok and err or nil
    elseif #self.session:recallable() == 0 then
      return true, "there is no message to recall"
    end
    -- After submit() is done with this buffer.
    vim.schedule(function()
      if not self._closed then
        self:select_recall()
      end
    end)
    return true
  end
  if channel_commands.commands[cmd] and self._group then
    local ok, err = channel_commands.commands[cmd](self, rest, function(fn)
      -- After submit() is done with this buffer.
      vim.schedule(function()
        if not self._closed then
          fn()
        end
      end)
    end)
    return true, not ok and err or nil
  end
  if cmd == "tasks" and self._group then
    if rest ~= "" then
      return true, "/tasks takes no arguments"
    end
    -- After submit() is done with this buffer.
    vim.schedule(function()
      if not self._closed then
        require("huddle.tasks").open(self)
      end
    end)
    return true
  end
  if (cmd == "pin" or cmd == "unpin") and self._group then
    if rest ~= "" then
      local ok, err = self.session[cmd .. "_named"](self.session, rest)
      return true, not ok and err or nil
    elseif #self.session:pinnable(cmd == "unpin") == 0 then
      return true, cmd == "pin" and "there is no message to pin; /pin text adds one" or "nothing is pinned"
    end
    vim.schedule(function()
      if not self._closed then
        self:select_pin(cmd == "pin")
      end
    end)
    return true
  end
  if (cmd == "cancel" or cmd == "remove" or cmd == "retry") and self._group then
    local ok, err = self.session[cmd .. "_named"](self.session, rest)
    return true, not ok and err or nil
  end
  local target = nil
  if cmd == "model" or cmd == "models" then
    target = "model"
  elseif cmd == "effort" then
    target = "effort"
  elseif cmd == "mode" or cmd == "permissions" then
    target = "mode"
  elseif self._log_of then
    return self:_send_agent_command(cmd, trimmed)
  elseif self._group then
    local bot_commands = require("huddle.bot_commands")
    if config.command_source(cmd) then
      local ok, err = bot_commands.invoke(self, cmd, rest, function(fn)
        vim.schedule(function()
          if not self._closed then
            fn()
          end
        end)
      end)
      return true, not ok and err or nil
    elseif bot_commands.is_command_name(cmd) then
      return true, string.format("unknown command /%s; use /help to see available commands", cmd)
    end
    return false
  else
    return false
  end

  if rest ~= "" then
    local opt = self:_find_target_config_option(self:_build_config_options(), target)
    if opt then
      local needle = rest:lower()
      for _, choice in ipairs(util.flatten_select_options(opt.options)) do
        local val_l = tostring(choice.value or ""):lower()
        local name_l = tostring(choice.name or ""):lower()
        if val_l == needle or name_l == needle then
          if opt._apply then
            opt._apply(choice.value)
          else
            self.session:apply_config_option(opt.id, choice.value)
          end
          return true
        end
      end
    end
  end

  self:select_config(target)
  return true
end

function View:submit()
  local text = self:get_prompt_text()
  local trimmed = vim.trim(text)
  local edit = self._edit
  local handled, refused = false, nil
  if not edit then
    handled, refused = self:_handle_slash_command(trimmed)
  end
  if refused then
    util.notify(refused, vim.log.levels.WARN)
    return
  end
  if handled then
    if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
      vim.cmd("stopinsert")
    end
    self:clear_prompt()
    self:focus_prompt(false)
    return
  end
  local ok, err
  if edit then
    self._edit = nil
    ok, err = self.session:edit_message(edit.msg, text)
    self._edit = not ok and edit or nil
  elseif self._log_of then
    -- Everything an agent is asked goes through the group, so that the others can see it.
    ok, err = trimmed ~= "", "message is empty"
    if self.session.removed then
      ok, err = false, self.session.group_name .. " was removed from the channel"
    elseif self.session.workflow_bot then
      ok, err = false, self.session.group_name .. " is an internal workflow agent"
    end
    if ok then
      ok, err = self._log_of.session:send_prompt(with_mention("@" .. self.session.group_name, trimmed), self.session.group_key)
    end
  elseif self:_is_disconnected() and trimmed ~= "" then
    ok, err = self:_reconnect(text)
    if ok then
      if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
        vim.cmd("stopinsert")
      end
      return
    end
  elseif self.session:is_busy() then
    ok, err = self.session:steer(text)
  else
    ok, err = self.session:send_prompt(text)
  end
  if not ok then
    util.notify(err or "failed to send prompt", vim.log.levels.WARN)
    return
  end
  if vim.api.nvim_get_mode().mode:sub(1, 1) == "i" then
    vim.cmd("stopinsert")
  end
  self:_set_prompt(edit and edit.draft or "")
  self._unread = nil
  self:render_now()
  self:focus_prompt(false)
end

local function format_select_item(item)
  local prefix = item._group and ("[" .. item._group .. "] ") or ""
  local desc = item.description and (" — " .. item.description) or ""
  return prefix .. tostring(item.name or item.value) .. desc
end

---@return table[]
function View:_build_config_options()
  local opts = {}
  local has_mode = false
  local has_model = false
  local mode_idx = nil

  for _, opt in ipairs(self.session.config_options or {}) do
    opts[#opts + 1] = opt
    if opt.category == "mode" or opt.id == "mode" then
      has_mode = true
      mode_idx = #opts
    elseif opt.category == "model" or opt.id == "model" then
      has_model = true
    end
  end

  if not has_mode and self.session.modes and type(self.session.modes.availableModes) == "table" and #self.session.modes.availableModes > 0 then
    local mode_choices = {}
    for _, m in ipairs(self.session.modes.availableModes) do
      mode_choices[#mode_choices + 1] = {
        value = m.id,
        name = m.name or m.id,
        description = m.description,
      }
    end
    table.insert(opts, 1, {
      id = "mode",
      name = "Mode",
      category = "mode",
      type = "select",
      currentValue = self.session.modes.currentModeId,
      options = mode_choices,
      _apply = function(value)
        self.session:apply_mode(value)
      end,
    })
    mode_idx = 1
  end

  if not has_model and self.session.models and type(self.session.models.availableModels) == "table" and #self.session.models.availableModels > 0 then
    local model_choices = {}
    for _, m in ipairs(self.session.models.availableModels) do
      model_choices[#model_choices + 1] = {
        value = m.modelId,
        name = m.name or m.modelId,
      }
    end
    local model_opt = {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      currentValue = self.session.models.currentModelId,
      options = model_choices,
      _apply = function(value)
        self.session:apply_model(value)
      end,
    }
    if mode_idx then
      table.insert(opts, mode_idx + 1, model_opt)
    else
      table.insert(opts, 1, model_opt)
    end
  end

  return opts
end

---@param opts table[]
---@param target string
---@return table?
function View:_find_target_config_option(opts, target)
  local t = target:lower()
  if t == "effort" or t == "thought_level" then
    for _, opt in ipairs(opts) do
      if opt.category == "thought_level" or opt.id == "thought_level" or opt.id == "effort" then
        return opt
      end
    end
    -- Providers like agy encode effort variants in the model list.
    for _, opt in ipairs(opts) do
      if opt.category == "model" or opt.id == "model" then
        return opt
      end
    end
    return nil
  end
  for _, opt in ipairs(opts) do
    if opt.category == t or opt.id == t then
      return opt
    end
  end
  return nil
end

---@param opt table
function View:_pick_config_option_value(opt)
  if opt.type == "boolean" then
    if opt._apply then
      opt._apply(not opt.currentValue)
    else
      self.session:apply_config_option(opt.id, not opt.currentValue)
    end
    return
  end
  local choices = util.flatten_select_options(opt.options)
  if #choices == 0 then
    util.notify("no choices available for " .. tostring(opt.name or opt.id), vim.log.levels.INFO)
    return
  end
  vim.ui.select(choices, {
    prompt = tostring(opt.name or opt.id) .. " (current: " .. tostring((opt.currentValue ~= nil and opt.currentValue ~= "") and opt.currentValue or "default") .. ")",
    format_item = format_select_item,
  }, function(choice)
    if choice then
      if opt._apply then
        opt._apply(choice.value)
      else
        self.session:apply_config_option(opt.id, choice.value)
      end
    end
  end)
end

---@param target? string
function View:select_config(target)
  local opts = self:_build_config_options()
  if #opts == 0 then
    util.notify(
      self._group and "a channel has no options; providers use their configuration and last model"
        or "no config options exposed by provider",
      vim.log.levels.INFO
    )
    return
  end
  if target and target ~= "" then
    local matched = self:_find_target_config_option(opts, target)
    if matched then
      self:_pick_config_option_value(matched)
      return
    end
  end
  vim.ui.select(opts, {
    prompt = "Config option",
    format_item = function(item)
      local val = item.currentValue
      if val == nil or val == "" then
        val = "default"
      end
      return string.format("%s = %s", tostring(item.name or item.id), tostring(val))
    end,
  }, function(opt)
    if opt then
      self:_pick_config_option_value(opt)
    end
  end)
end

function View:_setup_keymaps()
  local km = config.options.keymaps
  local buf = self.buf
  local function map(mode, lhs, rhs, desc)
    if lhs and lhs ~= false then
      vim.keymap.set(mode, lhs, rhs, { buffer = buf, silent = true, desc = "huddle: " .. desc })
    end
  end

  map("n", km.send, function()
    if self:is_cursor_in_prompt() then
      self:submit()
    elseif not self:open_log_at_cursor() and not self:toggle_block_at_cursor() then
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "n", false)
    end
  end, "send prompt or toggle block")

  if self._group or self._log_of then
    map("n", "gf", function()
      if not (self._group and self:open_log_at_cursor()) and not self:goto_answer_at_cursor() then
        vim.api.nvim_feedkeys("gf", "n", false)
      end
    end, "open the agent's log, or go to the answer of a #r12")
  end
  if self._group then
    map("n", km.edit_message, function()
      self:edit_message()
    end, "edit a message that is waiting")
    map("n", km.send_now, function()
      self:send_now()
    end, "add a queued message to the running turn")
    map("n", km.recall, function()
      self:recall_at_cursor()
    end, "recall the message or answer at the cursor")
    map("n", km.retry, function()
      self:retry_at_cursor()
    end, "retry or resume the task at the cursor")
    map("n", km.tasks, function()
      require("huddle.tasks").open(self)
    end, "list the tasks of the channel")
    map("n", km.reply_answer, function()
      self:reply_or_explain()
    end, "add instructions or reply to the answer at the cursor")
    map("n", km.focus_topic, function()
      self:toggle_focus_at_cursor()
    end, "show only the agent at the cursor, or all")
    map("n", km.actions, function()
      self:open_actions()
    end, "open actions menu for the message at the cursor")
    -- Off the titles, these keys keep their meaning, with the count (`2#`) and the register.
    ---@param is_title fun(): boolean
    ---@param call string method of the view, with its arguments
    local function map_title(lhs, is_title, call, desc)
      if lhs then
        vim.keymap.set("n", lhs, function()
          if not is_title() then
            return lhs:lower():find("leader>", 1, true) and "" or lhs
          end
          return string.format("<Cmd>lua require('huddle.view').get(%d):%s<CR>", buf, call)
        end, { buffer = buf, silent = true, expr = true, desc = "huddle: " .. desc })
      end
    end
    for dir, lhs in pairs({ [1] = km.next_channel, [-1] = km.prev_channel }) do
      map("n", lhs, function()
        require("huddle.channel_sidebar").step(self._cwd, self._channel, dir)
      end, (dir > 0 and "next" or "previous") .. " channel")
    end
    map_title(km.refer_answer, function()
      local row0 = vim.api.nvim_win_get_cursor(0)[1] - 1
      return (self:_task_range_at(row0) or self:_ack_at(row0)) ~= nil
    end, "refer_at_cursor()", "refer to the answer of the title")
    local function on_title_line()
      return self:_on_title_line(self:_title_at_cursor())
    end
    map_title(km.title_thread, on_title_line, "open_thread_at_cursor()", "open the thread of the title at the right")
    map_title(km.title_reply, on_title_line, "reply_or_explain()", "reply to the answer of the title")
    map_title(km.title_edit, on_title_line, "edit_title_at_cursor()", "edit the message of the title")
  end

  map("i", km.send_insert, function()
    self:submit()
  end, "send prompt")

  map("n", km.focus_prompt, function()
    if self:is_cursor_in_prompt() then
      self:_sync_modifiable()
      vim.cmd("startinsert")
    else
      -- `<C-o>` goes back to where the user was reading.
      vim.cmd("normal! m'")
      self:focus_prompt(true)
    end
  end, "focus prompt")

  if not self._log_of then
    for lhs, dir in pairs({ [km.older_input or ""] = -1, [km.newer_input or ""] = 1 }) do
      map("n", lhs ~= "" and lhs, function()
        if self:is_cursor_in_prompt() then
          self:browse_input(dir)
        else
          vim.cmd("normal! " .. vim.v.count1 .. vim.api.nvim_replace_termcodes(lhs, true, false, true))
        end
      end, (dir < 0 and "older" or "newer") .. " message of yours")
    end
  end

  map("n", km.toggle_block, function()
    if not self:toggle_block_at_cursor() then
      pcall(vim.cmd, "normal! za")
    end
  end, "toggle thought/tool block")

  map("n", km.cancel, function()
    self:cancel_at_cursor()
  end, "cancel turn")

  map("n", km.allow_once, function()
    permission.respond(self.session, "allow_once")
  end, "allow permission once")

  map("n", km.allow_always, function()
    permission.respond(self.session, "allow_always")
  end, "allow permission always")

  map("n", km.reject, function()
    permission.respond(self.session, "reject")
  end, "reject permission")

  map("n", km.reject_reason, function()
    permission.respond(self.session, "reject_reason")
  end, "reject permission with a reason")

  map("n", km.approve_select, function()
    permission.respond(self.session, "select")
  end, "select permission response")

  if not self._group then
    map("n", km.select_config, function()
      self:select_config()
    end, "select config option")
  end

  map("n", km.stop, function()
    self.session:stop()
  end, "stop session")

  map("n", km.handoff, function()
    require("huddle.relay").handoff()
  end, "hand off to a new chat or channel")

  if not self._group and not self._log_of then
    map("n", km.review, function()
      require("huddle.relay").review()
    end, "review last answer with another provider")
  end

  map("x", km.quote, function()
    local from, to, mode = vim.fn.getpos("v"), vim.fn.getpos("."), vim.api.nvim_get_mode().mode
    local quoted = vim.fn.getregion(from, to, { type = mode })
    vim.cmd("normal! \27")
    self:quote(quoted, math.min(from[2], to[2]) - 1)
  end, "quote selection with a comment")

  map("n", km.changed_files, function()
    self:open_changed_files()
  end, "list files edited in a turn")

  map("n", km.tool_output, function()
    self:open_tool_output_at_cursor()
  end, "show the full output of the tool block")

  for _, target in ipairs({ "prompt", "change", "error" }) do
    map("n", km["next_" .. target], function()
      self:jump(target, 1)
    end, "next " .. target)
    map("n", km["prev_" .. target], function()
      self:jump(target, -1)
    end, "previous " .. target)
  end
end

function View:_setup_autocmds()
  local group = vim.api.nvim_create_augroup("HuddleView_" .. tostring(self.buf), { clear = true })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter", "BufEnter", "WinEnter" }, {
    group = group,
    buffer = self.buf,
    callback = function(ev)
      if ev.event == "BufEnter" then
        last_buf = self.buf
        self._unseen = false
      end
      self:_sync_modifiable()
      self:_update_hint()
      if ev.event == "BufEnter" or ev.event == "WinEnter" then
        self:_maybe_auto_prompt()
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = self.buf,
    callback = function()
      if self._relist then
        self._relist = nil
        vim.bo[self.buf].buflisted = true
      end
      indent_wrapped_lines()
      if self._log_of then
        self:render_now()
      elseif self._group then
        self:_show_unread()
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinLeave", {
    group = group,
    buffer = self.buf,
    callback = function()
      -- What was visible is marked as read already. This also comes when the tab page of the channel is closed from
      -- another one, and then the user may not have seen the last answers.
      self._unread = nil
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      local win = self._group and not self._closed and vim.fn.bufwinid(self.buf) or -1
      if win == -1 or self.session._over_seq <= self._drawn_seq then
        return
      end
      -- It was in a tab page that was not shown. BufEnter does not come if another window there is the current one.
      vim.api.nvim_win_call(win, function()
        self:_show_unread()
      end)
    end,
  })
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
    group = group,
    buffer = self.buf,
    callback = function()
      vim.schedule(function()
        self:_update_hint()
      end)
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
    group = group,
    buffer = self.buf,
    callback = function()
      -- After a change above the prompt, everything is drawn again anyway.
      if not self._restore_pending then
        self:_decorate_prompt()
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      local width = self:_text_width()
      if width and width ~= self._width then
        self:schedule_render()
      end
    end,
  })
  vim.api.nvim_create_autocmd("InsertEnter", {
    group = group,
    buffer = self.buf,
    callback = function()
      completion_blink.register()
    end,
  })
  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    buffer = self.buf,
    callback = function()
      if self._closed or self._unloaded_prompt then
        return
      end
      self._unloaded_prompt = vim.api.nvim_buf_get_lines(self.buf, self._protected_end_row, -1, false)
      self._relist = not self._log_of
      self:_stop_anim_timer(false)
      self._anim_targets = {}
      -- Deferred: the buffer cannot be loaded here, and if it is wiped out, the view is closed by then.
      vim.schedule(function()
        self:_restore_buffer()
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = self.buf,
    callback = function()
      self:destroy()
    end,
  })
end

function View:destroy()
  if self._closed then
    return
  end
  self._closed = true
  views_by_buf[self.buf] = nil
  pcall(vim.api.nvim_del_augroup_by_name, "HuddleView_" .. tostring(self.buf))
  if last_buf == self.buf then
    last_buf = nil
  end
  self:_stop_anim_timer(true)
  self._anim_targets = {}
  if self._timer then
    pcall(function()
      self._timer:stop()
      self._timer:close()
    end)
    self._timer = nil
  end
  if self._group then
    if self._tasks_panel then
      self._tasks_panel.close()
    end
    self.session:close()
    self:_delete_logs()
  elseif not self._log_of then
    self.session:stop()
  end
end

return M
