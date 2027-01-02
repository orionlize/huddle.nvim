local readonly = require("huddle.readonly")
local transport_mod = require("huddle.transport")
local util = require("huddle.util")

local M = {}

local DEFAULT_MODES = {
  { value = "manual", name = "Manual", description = "Ask before executing tools." },
  { value = "acceptEdits", name = "Accept Edits", description = "Auto-accept file edits." },
  { value = "auto", name = "Auto", description = "Automatic permission review." },
  { value = "plan", name = "Plan", description = "Plan mode without edits." },
  { value = "dontAsk", name = "Don't Ask", description = "Deny tools that would prompt." },
  { value = "bypassPermissions", name = "Bypass Permissions", description = "Skip permission prompts." },
}

local DEFAULT_MODELS = {
  { modelId = "default", name = "Default" },
  { modelId = "sonnet", name = "Sonnet" },
  { modelId = "opus", name = "Opus" },
  { modelId = "haiku", name = "Haiku" },
}

local DEFAULT_EFFORTS = {
  { value = "low", name = "Low" },
  { value = "medium", name = "Medium" },
  { value = "high", name = "High" },
  { value = "xhigh", name = "Extra High" },
  { value = "max", name = "Max" },
}

local DEFAULT_PERMISSION_MODE = "auto"

---Custom commands do not receive our flags, so only a configured mode or the CLI default applies there.
---@param cfg table
---@return string
local function initial_permission_mode(cfg)
  for _, mode in ipairs({ cfg.permission_mode or false, cfg.initial_mode or false }) do
    if type(mode) == "string" and mode ~= "" then
      return mode
    end
  end
  local is_custom = type(cfg.cmd) == "table" and #cfg.cmd > 0
  return is_custom and "manual" or DEFAULT_PERMISSION_MODE
end

---@param cfg table
---@param resume_session_id? string
---@param fork_args? string[] flags that make it a copy of that session
---@return string[]
local function build_cmd(cfg, resume_session_id, fork_args)
  local is_custom = type(cfg.cmd) == "table" and #cfg.cmd > 0
  local cmd = is_custom and vim.deepcopy(cfg.cmd)
    or {
      "claude",
      "-p",
      "--input-format",
      "stream-json",
      "--output-format",
      "stream-json",
      "--verbose",
      "--include-partial-messages",
      "--replay-user-messages",
      "--permission-prompt-tool",
      "stdio",
    }

  if not is_custom then
    if type(cfg.model) == "string" and cfg.model ~= "" then
      cmd[#cmd + 1] = "--model"
      cmd[#cmd + 1] = cfg.model
    end
    cmd[#cmd + 1] = "--permission-mode"
    cmd[#cmd + 1] = initial_permission_mode(cfg)
    if type(cfg.effort) == "string" and cfg.effort ~= "" then
      cmd[#cmd + 1] = "--effort"
      cmd[#cmd + 1] = cfg.effort
    end
    if type(cfg.agent) == "string" and cfg.agent ~= "" then
      cmd[#cmd + 1] = "--agent"
      cmd[#cmd + 1] = cfg.agent
    end
    if type(cfg.add_dirs) == "table" then
      for _, dir in ipairs(cfg.add_dirs) do
        if type(dir) == "string" and dir ~= "" then
          cmd[#cmd + 1] = "--add-dir"
          cmd[#cmd + 1] = dir
        end
      end
    end
    if type(resume_session_id) == "string" and resume_session_id ~= "" then
      cmd[#cmd + 1] = "--resume"
      cmd[#cmd + 1] = resume_session_id
      vim.list_extend(cmd, fork_args or {})
    end
  end

  if type(cfg.args) == "table" then
    for _, arg in ipairs(cfg.args) do
      cmd[#cmd + 1] = tostring(arg)
    end
  end
  -- A custom command has no flags of ours, except for what the user asked of this one agent.
  for _, key in ipairs(is_custom and { "model", "effort", "permission_mode" } or {}) do
    local value = (cfg.chosen_options or {})[key]
    if value then
      vim.list_extend(cmd, { "--" .. key:gsub("_", "-"), value })
    end
  end
  return cmd
end

---@param name? string
---@param input? any
---@param cwd? string
---@return string
local function format_tool_title(name, input, cwd)
  local tool = tostring(name or "tool")
  local mcp_server, mcp_tool = tool:match("^mcp__([^_]+)__(.+)$")
  if mcp_server and mcp_tool then
    tool = mcp_server .. "." .. mcp_tool
  end
  if type(input) == "table" then
    if input.file_path then
      return tool .. " " .. util.shorten_path(tostring(input.file_path), cwd)
    elseif input.path then
      return tool .. " " .. util.shorten_path(tostring(input.path), cwd)
    elseif input.command then
      local c = tostring(input.command):gsub("[\r\n]+", " ")
      local cut, was_cut = util.truncate_chars(c, 57)
      return tool .. ": " .. (was_cut and (cut .. "...") or cut)
    elseif input.pattern then
      local p = tostring(input.pattern):gsub("[\r\n]+", " ")
      local cut, was_cut = util.truncate_chars(p, 57)
      return tool .. " " .. (was_cut and (cut .. "...") or cut)
    elseif input.query then
      local q = tostring(input.query):gsub("[\r\n]+", " ")
      local cut, was_cut = util.truncate_chars(q, 57)
      return tool .. " " .. (was_cut and (cut .. "...") or cut)
    elseif input.url then
      local u = tostring(input.url):gsub("[\r\n]+", " ")
      local cut, was_cut = util.truncate_chars(u, 57)
      return tool .. " " .. (was_cut and (cut .. "...") or cut)
    elseif input.description then
      local d = tostring(input.description):gsub("[\r\n]+", " ")
      local cut, was_cut = util.truncate_chars(d, 50)
      local st = type(input.subagent_type) == "string" and input.subagent_type ~= "" and (" (" .. input.subagent_type .. ")") or ""
      return tool .. st .. ": " .. (was_cut and (cut .. "...") or cut)
    end
  end
  return tool
end

---@param input? any
---@param cwd? string
---@return table[]?
local function extract_tool_locations(input, cwd)
  if type(input) ~= "table" then
    return nil
  end
  local path = input.file_path or input.path
  if type(path) ~= "string" or path == "" then
    return nil
  end
  return {
    {
      path = util.shorten_path(path, cwd),
      line = tonumber(input.offset or input.start_line),
    },
  }
end

---@param name? string
---@return string
local function infer_tool_kind(name)
  if name == "Bash" or name == "PowerShell" then
    return "execute"
  elseif name == "Read" or name == "Glob" or name == "Grep" or name == "WebSearch" or name == "WebFetch" then
    return "read"
  elseif name == "Edit" or name == "Write" or name == "MultiEdit" then
    return "edit"
  end
  return "other"
end

---@param name? string
---@param input? any
---@param cwd? string
---@return table[]?
local function extract_tool_content(name, input, cwd)
  if type(input) ~= "table" then
    return nil
  end
  local file = tostring(input.file_path or input.path or "file")
  local path = util.shorten_path(file, cwd)
  if name == "Write" and type(input.content) == "string" then
    return {
      {
        type = "diff",
        path = path,
        file = file,
        whole = true,
        oldText = "",
        newText = input.content,
      },
    }
  elseif name == "Edit" and (input.old_string ~= nil or input.new_string ~= nil) then
    return {
      {
        type = "diff",
        path = path,
        file = file,
        replace_all = input.replace_all == true,
        oldText = tostring(input.old_string or ""),
        newText = tostring(input.new_string or ""),
      },
    }
  elseif name == "MultiEdit" and type(input.edits) == "table" and #input.edits > 0 then
    local items = {}
    for _, e in ipairs(input.edits) do
      if type(e) == "table" then
        items[#items + 1] = {
          type = "diff",
          path = path,
          file = file,
          replace_all = e.replace_all == true,
          oldText = tostring(e.old_string or ""),
          newText = tostring(e.new_string or ""),
        }
      end
    end
    return #items > 0 and items or nil
  end
  return nil
end

---@param content any
---@return string
local function extract_tool_result(content)
  if type(content) == "string" then
    return content
  end
  if type(content) == "table" then
    local parts = {}
    for _, item in ipairs(content) do
      if type(item) == "table" and type(item.text) == "string" then
        parts[#parts + 1] = item.text
      elseif type(item) == "table" and item.type == "image" then
        local mime = (type(item.source) == "table" and item.source.media_type) or item.media_type or "image"
        parts[#parts + 1] = string.format("[image: %s]", tostring(mime))
      elseif type(item) == "string" then
        parts[#parts + 1] = item
      end
    end
    if #parts > 0 then
      return table.concat(parts, "\n")
    end
    return util.pretty_json(content)
  end
  return content ~= nil and tostring(content) or ""
end

---@param todos? table[]
---@return table[]?
local function todos_to_plan(todos)
  if type(todos) ~= "table" or #todos == 0 then
    return nil
  end
  local entries = {}
  for _, item in ipairs(todos) do
    if type(item) == "table" and item.content then
      entries[#entries + 1] = {
        content = tostring(item.content),
        status = item.status or "pending",
      }
    end
  end
  return #entries > 0 and entries or nil
end

---@param mode? string
---@param effort? string
---@return table[]
local function build_config_options(mode, effort)
  return {
    {
      id = "mode",
      name = "Permission Mode",
      category = "mode",
      type = "select",
      currentValue = mode or "manual",
      options = DEFAULT_MODES,
    },
    {
      id = "thought_level",
      name = "Effort",
      category = "thought_level",
      type = "select",
      currentValue = effort or "high",
      options = DEFAULT_EFFORTS,
    },
  }
end

---@param cwd string
---@return string[]
local function candidate_project_dirs(cwd)
  local home = vim.env.HOME or ""
  if home == "" then
    return {}
  end
  local base = home .. "/.claude/projects/"
  local norm = cwd:gsub("/+$", "")
  local a = norm:gsub("/", "-")
  local b = norm:gsub("[^%w%-]", "-")
  if a == b then
    return { base .. a }
  end
  return { base .. b, base .. a }
end

---Tags the CLI wraps around its own entries in the transcript.
local CLI_TAGS = {
  ["task-notification"] = true,
  ["command-name"] = true,
  ["command-message"] = true,
  ["command-args"] = true,
  ["local-command-caveat"] = true,
  ["local-command-stdout"] = true,
  ["local-command-stderr"] = true,
  ["bash-input"] = true,
  ["bash-stdout"] = true,
  ["bash-stderr"] = true,
  ["system-reminder"] = true,
}

---Turn a stored user text into readable events. Only leading CLI tags are
---interpreted, so markup the user typed is kept as is.
---@param text string
---@return table[]
local function user_text_events(text)
  local events = {}
  local command, args = nil, nil
  local rest = text
  while true do
    local tag, body_start = rest:match("^%s*<([%l%-]+)>()")
    if not tag or not CLI_TAGS[tag] then
      break
    end
    local close_start, close_end = rest:find("</" .. tag .. ">", body_start, true)
    if not close_start then
      break
    end
    local body = vim.trim(rest:sub(body_start, close_start - 1))
    rest = rest:sub(close_end + 1)
    if tag == "task-notification" then
      local status = vim.trim(body:match("<status>(.-)</status>") or "")
      local summary = vim.trim(body:match("<summary>(.-)</summary>") or "")
      summary = summary:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&")
      if summary == "" then
        summary = status ~= "" and status or "done"
      end
      events[#events + 1] = {
        type = "notice",
        level = status == "failed" and "error" or "info",
        text = "Task update: " .. summary,
      }
    elseif tag == "command-name" then
      command = body
    elseif tag == "command-args" then
      args = body
    elseif tag == "bash-input" and body ~= "" then
      events[#events + 1] = { type = "user", text = "! " .. body, replayed = true }
    elseif (tag:find("stdout", 1, true) or tag:find("stderr", 1, true)) and body ~= "" then
      events[#events + 1] = { type = "notice", level = "info", text = body }
    end
  end
  if command and command ~= "" then
    local line = (args and args ~= "") and (command .. " " .. args) or command
    table.insert(events, 1, { type = "user", text = line, replayed = true })
  end
  if rest:find("%S") then
    if rest ~= text then
      rest = vim.trim(rest)
    end
    events[#events + 1] = { type = "user", text = rest, replayed = true }
  end
  return events
end

---@param text string
---@return string?
local function title_from_user_text(text)
  for _, ev in ipairs(user_text_events(text)) do
    if ev.type == "user" then
      return (ev.text:gsub("[\r\n]+", " "):sub(1, 80))
    end
  end
  return nil
end

---@param path string
---@return string?
local function extract_session_title(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local title = nil
  local lines_read = 0
  for line in f:lines() do
    lines_read = lines_read + 1
    if lines_read > 60 then
      break
    end
    local ok, obj = pcall(vim.json.decode, line)
    if ok and type(obj) == "table" then
      if obj.type == "summary" and type(obj.summary) == "string" and obj.summary ~= "" then
        title = obj.summary
        break
      elseif obj.type == "custom-title" and type(obj.customTitle) == "string" and obj.customTitle ~= "" then
        title = obj.customTitle
        break
      elseif not title and obj.type == "user" and obj.isMeta ~= true and type(obj.message) == "table" then
        local c = obj.message.content
        if type(c) == "string" and c ~= "" then
          title = title_from_user_text(c)
        elseif type(c) == "table" then
          for _, blk in ipairs(c) do
            if type(blk) == "table" and blk.type == "text" and type(blk.text) == "string" and blk.text ~= "" then
              title = title_from_user_text(blk.text)
              if title then
                break
              end
            end
          end
        end
      end
    end
  end
  f:close()
  return title
end

---@param items any
---@param default_skill boolean
---@return table[]
local function normalize_command_list(items, default_skill)
  local out = {}
  if type(items) ~= "table" then
    return out
  end
  for _, item in ipairs(items) do
    if type(item) == "string" and item ~= "" then
      out[#out + 1] = {
        name = item,
        source = default_skill and "skill" or "cli",
        is_skill = default_skill,
      }
    elseif type(item) == "table" and type(item.name) == "string" and item.name ~= "" then
      local hint = item.argumentHint
      if type(hint) ~= "string" or hint == "" then
        hint = item.argument_hint
      end
      out[#out + 1] = {
        name = item.name,
        description = (type(item.description) == "string" and item.description ~= "") and item.description or nil,
        argument_hint = (type(hint) == "string" and hint ~= "") and hint or nil,
        path = (type(item.path) == "string" and item.path ~= "") and item.path or nil,
        scope = (type(item.scope) == "string" and item.scope ~= "") and item.scope or nil,
        source = default_skill and "skill" or "cli",
        is_skill = default_skill or item.is_skill == true,
      }
    end
  end
  return out
end

---@param existing table[]
---@param incoming table[]
---@return table[]
local function merge_named_entries(existing, incoming)
  local out = {}
  local index = {}
  for _, e in ipairs(existing or {}) do
    local copy = vim.deepcopy(e)
    out[#out + 1] = copy
    index[copy.name] = copy
  end
  for _, e in ipairs(incoming or {}) do
    local cur = index[e.name]
    if cur then
      if (not cur.description or cur.description == "") and e.description then
        cur.description = e.description
      end
      if (not cur.argument_hint or cur.argument_hint == "") and e.argument_hint then
        cur.argument_hint = e.argument_hint
      end
      if (not cur.path or cur.path == "") and e.path then
        cur.path = e.path
      end
      if (not cur.scope or cur.scope == "") and e.scope then
        cur.scope = e.scope
      end
    else
      local copy = vim.deepcopy(e)
      out[#out + 1] = copy
      index[copy.name] = copy
    end
  end
  return out
end

---@class huddle.ClaudeDriver
local ClaudeDriver = {}
ClaudeDriver.__index = ClaudeDriver

---@return { modelId: string, name: string }[] models to offer before a session has listed its own
function M.known_models()
  return DEFAULT_MODELS
end

---@param opts table
---@return huddle.ClaudeDriver
function M.new(opts)
  local pcfg = opts.provider_cfg or {}
  return setmetatable({
    _opts = opts,
    _pcfg = pcfg,
    _transport = nil,
    _session_id = nil,
    _mode = initial_permission_mode(pcfg),
    _model = pcfg.model or "default",
    _effort = pcfg.effort or "high",
    _models = DEFAULT_MODELS,
    _commands = {},
    _skills = {},
    _ctrl_seq = 0,
    _pending_controls = {},
    _active_turn_cb = nil,
    _can_steer = false,
    _steers = {},
    _withdrawn = {},
    _cancelling = false,
    _between_turns = false,
    _stream_blocks = {},
    _msg_streamed_text = false,
    _msg_streamed_thought = false,
    _turn_streamed_text = false,
  }, ClaudeDriver)
end

---@param event table
function ClaudeDriver:_emit(event)
  if self._opts.on_event then
    self._opts.on_event(event)
  end
end

---@param payload table
---@return boolean, string?
function ClaudeDriver:_send_json(payload)
  if not self._transport then
    return false, "claude process is not running"
  end
  util.log(">>>", payload)
  local ok, encoded = pcall(vim.json.encode, payload)
  if not ok then
    return false, "JSON encode failed: " .. tostring(encoded)
  end
  return self._transport:send(encoded)
end

---@param request table
---@param cb? fun(err?: table, response?: table)
function ClaudeDriver:_send_control(request, cb)
  self._ctrl_seq = self._ctrl_seq + 1
  local req_id = "ctrl_" .. tostring(self._ctrl_seq)
  if cb then
    self._pending_controls[req_id] = cb
  end
  local ok, err = self:_send_json({
    type = "control_request",
    request_id = req_id,
    request = request,
  })
  if not ok and cb then
    self._pending_controls[req_id] = nil
    cb({ message = err or "send failed" }, nil)
  end
end

---@param cfg table
---@return boolean whether sessions can be copied; a custom command does not get our flags
function M.can_fork(cfg)
  return not (type(cfg.cmd) == "table" and #cfg.cmd > 0)
end

---The flags for a copy of a session as it was at a time.
---@param session_id string
---@param limit string time as in the transcript
---@return string[]? args, string? err
function ClaudeDriver:_fork_args(session_id, limit)
  local path = self:_transcript_path(session_id)
  local file = path and io.open(path, "r")
  if not file then
    return nil, "its transcript was not found"
  end
  local last, went_on = nil, false
  for line in file:lines() do
    local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    if ok and type(obj) == "table" and (obj.type == "user" or obj.type == "assistant") and not obj.isSidechain and type(obj.timestamp) == "string" then
      if obj.timestamp >= limit then
        went_on = true
      elseif obj.type == "assistant" and type(obj.uuid) == "string" then
        last = obj.uuid
      end
    end
  end
  file:close()
  if not went_on then
    return { "--fork-session" }
  elseif not last then
    return nil, "it had no answer yet"
  end
  return { "--fork-session", "--resume-session-at", last }
end

---@param resume_session_id? string
---@param cb fun(err?: table, info?: table)
---@param fork_at? number go on in a copy of the session as it was at this time, in seconds
function ClaudeDriver:start(resume_session_id, cb, fork_at)
  local fork_args, limit
  if resume_session_id and fork_at then
    local ms = math.floor(fork_at * 1000)
    limit = os.date("!%Y-%m-%dT%H:%M:%S", math.floor(ms / 1000)) .. string.format(".%03dZ", ms % 1000)
    local fork_err
    fork_args, fork_err = self:_fork_args(resume_session_id, limit)
    if not fork_args then
      cb({ message = "cannot copy the session: " .. fork_err }, nil)
      return
    end
  elseif resume_session_id and resume_session_id ~= "" then
    self._session_id = resume_session_id
  end
  self._cost_before = not self._session_id and not resume_session_id and 0 or nil
  local cmd = build_cmd(self._pcfg, resume_session_id, fork_args)
  util.log("spawn", cmd)
  -- Without the echo we could not tell which result ends the turn.
  self._can_steer = vim.tbl_contains(cmd, "--replay-user-messages")

  local env = self._opts.env
  if self._pcfg.auto_allow_reads then
    -- Requests do not say where the shell is. With this, a `cd` does not last until the next command.
    env = vim.tbl_extend("force", env or {}, { CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = "1" })
  end
  self._transport = transport_mod.new({
    cmd = cmd,
    cwd = self._opts.cwd,
    env = env,
    on_line = function(line)
      self:_on_line(line)
    end,
    on_stderr = function(line)
      util.log("stderr", line)
      if self._opts.on_stderr then
        self._opts.on_stderr(line)
      end
    end,
    on_exit = function(code, signal)
      self:_fail_pending(string.format("claude exited (code=%d, signal=%d)", code, signal))
      if self._opts.on_exit then
        self._opts.on_exit(code, signal, false)
      end
    end,
  })

  local ok, err = self._transport:start()
  if not ok then
    self._transport = nil
    cb({ message = "Failed to start claude CLI: " .. tostring(err) }, nil)
    return
  end

  if resume_session_id and resume_session_id ~= "" then
    self:_replay_transcript(resume_session_id, limit)
  end

  cb(nil, {
    session_id = self._session_id,
    models = {
      currentModelId = self._model,
      availableModels = self._models,
    },
    config_options = build_config_options(self._mode, self._effort),
  })

  -- Best-effort initialize control request to discover available models/commands.
  self:_send_control({ subtype = "initialize" }, function(init_err, resp)
    if init_err or type(resp) ~= "table" then
      return
    end
    if type(resp.models) == "table" and #resp.models > 0 then
      local models = {}
      for _, m in ipairs(resp.models) do
        if type(m) == "table" and (m.value or m.id or m.modelId) then
          local id = tostring(m.value or m.id or m.modelId)
          models[#models + 1] = {
            modelId = id,
            name = tostring(m.displayName or m.name or id),
          }
        end
      end
      if #models > 0 then
        self._models = models
        self:_emit({
          type = "config",
          models = {
            currentModelId = self._model,
            availableModels = models,
          },
        })
      end
    end
    local cmds = normalize_command_list(resp.commands, false)
    if #cmds > 0 then
      self._commands = merge_named_entries(self._commands, cmds)
      self:_emit({ type = "commands", commands = self._commands })
    end
  end)
end

---@param session_id string
---@return string?
function ClaudeDriver:_transcript_path(session_id)
  if session_id:find("[/\\]") or session_id:find("..", 1, true) then
    return nil
  end
  for _, dir in ipairs(candidate_project_dirs(self._opts.cwd or "")) do
    local candidate = dir .. "/" .. session_id .. ".jsonl"
    if vim.fn.filereadable(candidate) == 1 then
      return candidate
    end
  end
  return nil
end

---@param session_id string
---@param limit? string leave out what is not older than this time
function ClaudeDriver:_replay_transcript(session_id, limit)
  local path = self:_transcript_path(session_id)
  if not path then
    return
  end
  local f = io.open(path, "r")
  if not f then
    return
  end
  for line in f:lines() do
    if line ~= "" then
      local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      local is_late = ok and limit and type(obj) == "table" and type(obj.timestamp) == "string" and obj.timestamp >= limit
      if ok and not is_late and type(obj) == "table" and type(obj.message) == "table" then
        if obj.type == "user" then
          local c = obj.message.content
          -- Meta entries are context for the model, not something the user said.
          local show_text = obj.isMeta ~= true
          if type(c) == "string" then
            for _, ev in ipairs(show_text and user_text_events(c) or {}) do
              self:_emit(ev)
            end
          elseif type(c) == "table" then
            local text_parts = {}
            for _, blk in ipairs(c) do
              if type(blk) == "table" then
                if blk.type == "text" and type(blk.text) == "string" and show_text then
                  for _, ev in ipairs(user_text_events(blk.text)) do
                    if ev.type == "user" then
                      text_parts[#text_parts + 1] = ev.text
                    else
                      self:_emit(ev)
                    end
                  end
                elseif blk.type == "tool_result" and blk.tool_use_id then
                  self:_emit({
                    type = "tool_call",
                    id = blk.tool_use_id,
                    status = blk.is_error and "failed" or "completed",
                    raw_output = extract_tool_result(blk.content),
                  })
                end
              end
            end
            if #text_parts > 0 then
              self:_emit({ type = "user", text = table.concat(text_parts, "\n"), replayed = true })
            end
          end
        elseif obj.type == "assistant" and type(obj.message.content) == "table" then
          for _, blk in ipairs(obj.message.content) do
            if type(blk) == "table" then
              if blk.type == "thinking" and type(blk.thinking) == "string" and blk.thinking ~= "" then
                self:_emit({ type = "thought_delta", text = blk.thinking })
              elseif blk.type == "tool_use" and blk.id then
                self:_emit({
                  type = "tool_call",
                  id = blk.id,
                  title = format_tool_title(blk.name, blk.input, self._opts.cwd),
                  tool_kind = infer_tool_kind(blk.name),
                  status = "completed",
                  raw_input = blk.input,
                  content = extract_tool_content(blk.name, blk.input, self._opts.cwd),
                  locations = extract_tool_locations(blk.input, self._opts.cwd),
                })
              elseif blk.type == "text" and type(blk.text) == "string" and blk.text ~= "" then
                self:_emit({ type = "assistant_delta", text = blk.text })
              end
            end
          end
        end
      end
    end
  end
  f:close()
end

---@param msg string
function ClaudeDriver:_fail_pending(msg)
  local ctrls = self._pending_controls
  self._pending_controls = {}
  for _, cb in pairs(ctrls) do
    cb({ message = msg }, nil)
  end
  self._steers = {}
  local turn_cb = self._active_turn_cb
  self._active_turn_cb = nil
  if turn_cb then
    turn_cb({ message = msg }, nil)
  end
end

---@return boolean
function ClaudeDriver:is_running()
  return self._transport ~= nil and self._transport:is_running()
end

---@return boolean
function ClaudeDriver:supports_resume()
  return true
end

---@return boolean
function ClaudeDriver:supports_list_sessions()
  return true
end

---@param line string
function ClaudeDriver:_on_line(line)
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok or type(msg) ~= "table" then
    util.log("parse_err", line)
    return
  end
  util.log("<<<", msg)

  local mtype = msg.type
  local parent_id = (type(msg.parent_tool_use_id) == "string" and msg.parent_tool_use_id ~= "") and msg.parent_tool_use_id or nil
  if mtype == "system" then
    if msg.subtype == "init" then
      self._shell_cwd = msg.cwd
      if type(msg.session_id) == "string" and msg.session_id ~= "" then
        self._session_id = msg.session_id
        self:_emit({ type = "session", session_id = msg.session_id })
      end
      if type(msg.model) == "string" and msg.model ~= "" then
        self._model = msg.model
      end
      if type(msg.permissionMode) == "string" and msg.permissionMode ~= "" then
        self._mode = msg.permissionMode
      end
      self:_emit({
        type = "config",
        models = {
          currentModelId = self._model,
          availableModels = self._models,
        },
        config_options = build_config_options(self._mode, self._effort),
      })
      local slash_cmds = normalize_command_list(msg.slash_commands, false)
      if #slash_cmds > 0 then
        self._commands = merge_named_entries(self._commands, slash_cmds)
        self:_emit({ type = "commands", commands = self._commands })
      end
      local skills = normalize_command_list(msg.skills, true)
      if #skills > 0 then
        self._skills = merge_named_entries(self._skills, skills)
        self:_emit({ type = "skills", skills = self._skills })
      end
    elseif msg.subtype == "compact_boundary" then
      local meta = type(msg.compact_metadata) == "table" and msg.compact_metadata or {}
      local text = "Context compacted"
      if type(meta.pre_tokens) == "number" then
        text = text .. string.format(" (from %s tokens)", util.format_tokens(meta.pre_tokens))
      end
      self:_emit({ type = "notice", level = "info", tag = "compaction", text = text })
    elseif msg.subtype == "status" and type(msg.status) == "string" and msg.status ~= "" then
      self:_emit({ type = "notice", level = "info", text = "Status: " .. msg.status })
    elseif msg.subtype == "task_started" then
      local desc = type(msg.description) == "string" and msg.description ~= "" and msg.description or tostring(msg.task_id or "task")
      self:_emit({ type = "notice", level = "info", text = "Task started: " .. desc })
    elseif msg.subtype == "task_notification" then
      local summary = type(msg.summary) == "string" and msg.summary ~= "" and msg.summary or tostring(msg.status or "done")
      local level = msg.status == "failed" and "error" or "info"
      self:_emit({ type = "notice", level = level, text = "Task update: " .. summary })
    elseif msg.subtype == "hook_response" and (msg.outcome == "error" or (type(msg.exit_code) == "number" and msg.exit_code ~= 0)) then
      local detail = tostring(msg.stderr or msg.hook_name or "hook failed")
      self:_emit({ type = "notice", level = "warn", text = "Hook error: " .. detail })
    end
    return
  end

  if mtype == "stream_event" and type(msg.event) == "table" then
    self:_handle_stream_event(msg.event, parent_id)
    return
  end

  if mtype == "assistant" and type(msg.message) == "table" then
    self:_handle_assistant_message(msg.message, parent_id)
    return
  end

  if mtype == "user" and type(msg.message) == "table" then
    if msg.isReplay then
      self:_on_replayed_message(msg.uuid)
      return
    end
    self:_handle_user_message(msg.message, parent_id)
    return
  end

  if mtype == "result" then
    if type(msg.session_id) == "string" and msg.session_id ~= "" and msg.session_id ~= self._session_id then
      self._session_id = msg.session_id
      self:_emit({ type = "session", session_id = msg.session_id })
    end
    self:_emit_result_usage(msg)

    -- A queued message the CLI has not picked up yet runs right after this result.
    local continues = self._active_turn_cb ~= nil and not self._cancelling and next(self._steers) ~= nil
    local cb = nil
    if continues then
      self._between_turns = true
    else
      cb = self._active_turn_cb
      self._active_turn_cb = nil
      self._steers = {}
    end
    self._stream_blocks = {}

    local failed = msg.is_error or (msg.subtype and msg.subtype ~= "success")
    if failed and cb and self._cancelling then
      -- The CLI reports an interrupted tool as an execution error.
      cb(nil, { stop_reason = "cancelled" })
    elseif failed then
      local err_msg = nil
      if type(msg.result) == "string" and msg.result ~= "" then
        err_msg = msg.result
      elseif type(msg.errors) == "table" and #msg.errors > 0 then
        err_msg = table.concat(msg.errors, "; ")
      else
        err_msg = "Turn failed: " .. tostring(msg.subtype or "error")
      end
      if cb then
        cb({ message = err_msg }, nil)
      else
        self:_emit({ type = "notice", level = "error", text = err_msg })
      end
    else
      if not self._turn_streamed_text and type(msg.result) == "string" and msg.result ~= "" then
        self:_emit({ type = "assistant_delta", text = msg.result })
      end
      if cb then
        local reason = msg.stop_reason or "end_turn"
        cb(nil, { stop_reason = reason })
      end
    end
    if continues then
      self._turn_streamed_text = false
    end
    return
  end

  if mtype == "control_request" then
    self:_handle_control_request(msg)
    return
  end

  if mtype == "control_response" then
    local resp = msg.response
    if type(resp) == "table" then
      local req_id = resp.request_id
      local cb = req_id and self._pending_controls[req_id]
      if cb then
        self._pending_controls[req_id] = nil
        if resp.subtype == "error" then
          cb({ message = tostring(resp.error or "control request failed") }, nil)
        else
          cb(nil, resp.response or {})
        end
      end
    end
  end
end

---@param u table usage as the API gives it
---@return huddle.Usage
local function api_usage(u)
  local cached = tonumber(u.cache_read_input_tokens) or 0
  return {
    input = (tonumber(u.input_tokens) or 0) + cached + (tonumber(u.cache_creation_input_tokens) or 0),
    cached = cached,
    output = tonumber(u.output_tokens) or 0,
  }
end

---@param msg table the `result` of a turn
function ClaudeDriver:_emit_result_usage(msg)
  if type(msg.usage) ~= "table" then
    return
  end
  local turn, total = api_usage(msg.usage), tonumber(msg.total_cost_usd)
  local since = msg.model_usage_since_last_result
  if type(since) == "table" and next(since) then
    -- Unlike `usage`, this has subagents and what a cancelled turn has used.
    turn = { input = 0, cached = 0, output = 0 }
    for _, mu in pairs(since) do
      local cached = tonumber(mu.cacheReadInputTokens) or 0
      turn.input = turn.input + (tonumber(mu.inputTokens) or 0) + cached + (tonumber(mu.cacheCreationInputTokens) or 0)
      turn.cached = turn.cached + cached
      turn.output = turn.output + (tonumber(mu.outputTokens) or 0)
      turn.cost = tonumber(mu.costUSD) and (turn.cost or 0) + mu.costUSD or turn.cost
    end
  elseif total and self._cost_before then
    turn.cost = math.max(0, total - self._cost_before)
  end
  -- The total of a resumed session goes on from earlier runs, so the first one does not say what the turn has cost.
  self._cost_before = total or self._cost_before

  local size, largest = nil, nil
  for name, mu in pairs(type(msg.modelUsage) == "table" and msg.modelUsage or {}) do
    if type(mu) == "table" and type(mu.contextWindow) == "number" then
      largest = math.max(largest or 0, mu.contextWindow)
      if self._answer_model and (name == self._answer_model or mu.canonicalModel == self._answer_model) then
        size = mu.contextWindow
      end
    end
  end
  local used = nil
  if not self._knows_context then
    -- Close to it if the turn had only one request.
    used = turn.input + turn.output
  end
  self:_emit({ type = "usage", used = used, size = size or largest, cost = total, turn = turn })
end

---@param ev table
---@param parent_id? string
function ClaudeDriver:_handle_stream_event(ev, parent_id)
  local etype = ev.type
  if etype == "message_start" and not parent_id and type(ev.message) == "table" then
    self._answer_model = ev.message.model
  elseif etype == "message_delta" and not parent_id and type(ev.usage) == "table" and tonumber(ev.usage.input_tokens) then
    -- What this one request has read and written is what is in the context now.
    local usage = api_usage(ev.usage)
    if usage.input > 0 then
      self._knows_context = true
      self:_emit({ type = "usage", used = usage.input + usage.output })
    end
  end
  if etype == "message_start" then
    self._stream_blocks = {}
    self._msg_streamed_text = false
    self._msg_streamed_thought = false
  elseif etype == "content_block_start" and type(ev.content_block) == "table" then
    local idx = ev.index or 0
    local blk = ev.content_block
    self._stream_blocks[idx] = {
      type = blk.type,
      id = blk.id,
      name = blk.name,
      input_json = "",
    }
    if blk.type == "tool_use" and blk.id then
      self:_emit({
        type = "tool_call",
        id = blk.id,
        title = format_tool_title(blk.name, blk.input, self._opts.cwd),
        tool_kind = infer_tool_kind(blk.name),
        status = "in_progress",
        raw_input = blk.input,
        content = extract_tool_content(blk.name, blk.input, self._opts.cwd),
        locations = extract_tool_locations(blk.input, self._opts.cwd),
        parent_id = parent_id,
      })
    elseif blk.type == "redacted_thinking" then
      self._msg_streamed_thought = true
      self:_emit({ type = "thought_delta", text = "[redacted thinking]", parent_id = parent_id })
    end
  elseif etype == "content_block_delta" and type(ev.delta) == "table" then
    local delta = ev.delta
    if delta.type == "text_delta" and type(delta.text) == "string" and delta.text ~= "" then
      self._msg_streamed_text = true
      self._turn_streamed_text = true
      self:_emit({ type = "assistant_delta", text = delta.text, parent_id = parent_id })
    elseif delta.type == "thinking_delta" and type(delta.thinking) == "string" and delta.thinking ~= "" then
      self._msg_streamed_thought = true
      self:_emit({ type = "thought_delta", text = delta.thinking, parent_id = parent_id })
    elseif delta.type == "input_json_delta" and type(delta.partial_json) == "string" then
      local idx = ev.index or 0
      local blk = self._stream_blocks[idx]
      if blk then
        blk.input_json = blk.input_json .. delta.partial_json
      end
    end
  elseif etype == "content_block_stop" then
    local idx = ev.index or 0
    local blk = self._stream_blocks[idx]
    if blk and blk.type == "tool_use" and blk.id and blk.input_json ~= "" then
      local ok, decoded = pcall(vim.json.decode, blk.input_json)
      if ok and type(decoded) == "table" then
        self:_emit({
          type = "tool_call",
          id = blk.id,
          title = format_tool_title(blk.name, decoded, self._opts.cwd),
          tool_kind = infer_tool_kind(blk.name),
          status = "in_progress",
          raw_input = decoded,
          content = extract_tool_content(blk.name, decoded, self._opts.cwd),
          locations = extract_tool_locations(decoded, self._opts.cwd),
          parent_id = parent_id,
        })
        if blk.name == "TodoWrite" then
          local entries = todos_to_plan(decoded.todos)
          if entries then
            self:_emit({ type = "plan", entries = entries })
          end
        end
      end
    end
  end
end

---@param message table
---@param parent_id? string
function ClaudeDriver:_handle_assistant_message(message, parent_id)
  local content = message.content
  if type(content) == "table" then
    for _, blk in ipairs(content) do
      if type(blk) == "table" then
        if blk.type == "text" and type(blk.text) == "string" and blk.text ~= "" and not self._msg_streamed_text then
          self._turn_streamed_text = true
          self:_emit({ type = "assistant_delta", text = blk.text, parent_id = parent_id })
        elseif blk.type == "thinking" and type(blk.thinking) == "string" and blk.thinking ~= "" and not self._msg_streamed_thought then
          self:_emit({ type = "thought_delta", text = blk.thinking, parent_id = parent_id })
        elseif blk.type == "redacted_thinking" and not self._msg_streamed_thought then
          self:_emit({ type = "thought_delta", text = "[redacted thinking]", parent_id = parent_id })
        elseif blk.type == "tool_use" and blk.id then
          if blk.name == "EnterWorktree" or blk.name == "ExitWorktree" then
            -- The shell moves too; the next turn says where it is.
            self._shell_cwd = false
          end
          self:_emit({
            type = "tool_call",
            id = blk.id,
            title = format_tool_title(blk.name, blk.input, self._opts.cwd),
            tool_kind = infer_tool_kind(blk.name),
            status = "in_progress",
            raw_input = blk.input,
            content = extract_tool_content(blk.name, blk.input, self._opts.cwd),
            locations = extract_tool_locations(blk.input, self._opts.cwd),
            parent_id = parent_id,
          })
          if blk.name == "TodoWrite" and type(blk.input) == "table" then
            local entries = todos_to_plan(blk.input.todos)
            if entries then
              self:_emit({ type = "plan", entries = entries })
            end
          end
        end
      end
    end
  end
  self._msg_streamed_text = false
  self._msg_streamed_thought = false
end

---@param message table
---@param parent_id? string
function ClaudeDriver:_handle_user_message(message, parent_id)
  local content = message.content
  if type(content) ~= "table" then
    return
  end
  for _, blk in ipairs(content) do
    if type(blk) == "table" and blk.type == "tool_result" and blk.tool_use_id then
      self:_emit({
        type = "tool_call",
        id = blk.tool_use_id,
        status = blk.is_error and "failed" or "completed",
        raw_output = extract_tool_result(blk.content),
        parent_id = parent_id,
      })
    end
  end
end

---@param tool_name string
---@param input any
---@return table? update nil for a command without a rule of its own: the rule would allow every command
local function build_fallback_permission_update(tool_name, input)
  local rule = { toolName = tool_name }
  if tool_name == "Bash" or tool_name == "PowerShell" then
    local prefix, is_prefix = util.extract_command_prefix(type(input) == "table" and input.command or nil)
    if not prefix or prefix == "" then
      return nil
    end
    rule.ruleContent = is_prefix and (prefix .. ":*") or prefix
  end
  return {
    type = "addRules",
    behavior = "allow",
    destination = "localSettings",
    rules = { rule },
  }
end

-- What a rule without content covers.
local EVERY_USE = { Bash = ", every command", PowerShell = ", every command", WebFetch = ", every site" }

local DESTINATIONS = {
  userSettings = "in all projects",
  projectSettings = "in this project (shared settings)",
  localSettings = "in this project",
  session = "in this session",
}

---@param update table
---@return string[] what it changes
local function describe_permission_update(update)
  local out = {}
  if update.type == "setMode" and type(update.mode) == "string" then
    out[1] = "mode " .. update.mode
  elseif update.type == "addRules" or update.type == "replaceRules" or update.type == "removeRules" then
    local verb = update.type == "replaceRules" and "replace rules with " or update.type == "removeRules" and "remove rule " or ""
    if type(update.behavior) == "string" and (update.behavior ~= "allow" or update.type == "removeRules") then
      verb = verb .. update.behavior .. " "
    end
    for _, rule in ipairs(type(update.rules) == "table" and update.rules or {}) do
      local tool = type(rule) == "table" and tostring(rule.toolName) or tostring(rule)
      local content = type(rule) == "table" and type(rule.ruleContent) == "string" and rule.ruleContent or ""
      out[#out + 1] = verb .. tool .. (content ~= "" and "(" .. content .. ")" or EVERY_USE[tool] or "")
    end
  elseif update.type == "addDirectories" or update.type == "removeDirectories" then
    for _, dir in ipairs(type(update.directories) == "table" and update.directories or {}) do
      out[#out + 1] = (update.type == "removeDirectories" and "remove directory " or "directory ") .. tostring(dir)
    end
  end
  -- Never leave out what is sent.
  return #out > 0 and out or { vim.json.encode(update) }
end

---All that is sent if the option is chosen, by where it is kept.
---@param suggestions table[]
---@return string
local function format_permission_suggestions_label(suggestions)
  local places, changes = {}, {}
  for _, update in ipairs(suggestions) do
    if type(update) ~= "table" then
      update = { type = tostring(update) }
    end
    local dest = type(update.destination) == "string" and update.destination or nil
    local place = dest and " " .. (DESTINATIONS[dest] or "in " .. dest) or ""
    if not changes[place] then
      places[#places + 1] = place
      changes[place] = {}
    end
    vim.list_extend(changes[place], describe_permission_update(update))
  end
  local parts = vim.tbl_map(function(place)
    return "always allow" .. place .. ": " .. table.concat(changes[place], ", ")
  end, places)
  return (table.concat(parts, "; "):gsub("^a", "A"):gsub("%s*[\r\n]+%s*", " "))
end

-- The CLI allows a page only by its site, so research would ask again for each new one.
local ALL_SITES = {
  optionId = "allow_all_sites",
  name = "Always allow in this project: WebFetch, every site",
  kind = "allow_always",
  _rule = "WebFetch",
  _shared = true,
  _suggestions = { { type = "addRules", behavior = "allow", destination = "localSettings", rules = { { toolName = "WebFetch" } } } },
}

---The rule that "Always allow" adds for a web request, to answer the waiting ones that it covers too.
---@param tool_name string
---@param suggestions table[]
---@return string? rule nil for other tools: whether a rule covers a command is up to the CLI
local function web_rule(tool_name, suggestions)
  local first = suggestions[1]
  local rule = #suggestions == 1 and type(first) == "table" and first.type == "addRules" and first.behavior == "allow" and type(first.rules) == "table" and #first.rules == 1 and first.rules[1]
  if (tool_name ~= "WebFetch" and tool_name ~= "WebSearch") or type(rule) ~= "table" or rule.toolName ~= tool_name then
    return nil
  end
  local content = type(rule.ruleContent) == "string" and rule.ruleContent or ""
  return content ~= "" and string.format("%s(%s)", tool_name, content) or tool_name
end

---@param msg table
function ClaudeDriver:_handle_control_request(msg)
  local req_id = msg.request_id
  local req = type(msg.request) == "table" and msg.request or {}

  if req.subtype == "can_use_tool" then
    local tool_name = req.tool_name or req.display_name or "Tool"
    if tool_name == "AskUserQuestion" and type(req.input) == "table" and type(req.input.questions) == "table" then
      local questions = {}
      for i, q in ipairs(req.input.questions) do
        if type(q) == "table" then
          local opts = {}
          if type(q.options) == "table" then
            for _, o in ipairs(q.options) do
              if type(o) == "table" then
                opts[#opts + 1] = {
                  label = tostring(o.label or o.value or ""),
                  description = type(o.description) == "string" and o.description or nil,
                  value = tostring(o.label or o.value or ""),
                }
              elseif type(o) == "string" then
                opts[#opts + 1] = { label = o, value = o }
              end
            end
          end
          questions[#questions + 1] = {
            id = tostring(q.question or q.header or ("q" .. tostring(i))),
            header = type(q.header) == "string" and q.header or nil,
            question = tostring(q.question or q.header or "Question"),
            options = opts,
            is_other = true,
            is_multi_select = q.multiSelect == true or q.is_multi_select == true,
          }
        end
      end
      self:_emit({
        type = "question",
        title = questions[1] and questions[1].question or "Question",
        questions = questions,
        respond = function(option)
          local decision
          if option and type(option.answers) == "table" then
            local normalized_answers = {}
            for k, v in pairs(option.answers) do
              if type(v) == "table" then
                local parts = {}
                for _, item in ipairs(v) do
                  parts[#parts + 1] = tostring(item)
                end
                normalized_answers[k] = table.concat(parts, ", ")
              else
                normalized_answers[k] = tostring(v)
              end
            end
            decision = {
              behavior = "allow",
              updatedInput = vim.tbl_extend("force", {}, req.input, { answers = normalized_answers }),
            }
          else
            decision = {
              behavior = "deny",
              message = "User cancelled question.",
            }
          end
          self:_send_json({
            type = "control_response",
            response = {
              subtype = "success",
              request_id = req_id,
              response = decision,
            },
          })
        end,
      })
      return
    end
    if self._pcfg.auto_allow_reads and readonly.request(tool_name, req.input, self._opts.cwd, self._shell_cwd) then
      self:_send_json({
        type = "control_response",
        response = {
          subtype = "success",
          request_id = req_id,
          response = { behavior = "allow", updatedInput = req.input },
        },
      })
      return
    end
    local title = format_tool_title(tool_name, req.input, self._opts.cwd)
    local suggestions = (type(req.permission_suggestions) == "table" and #req.permission_suggestions > 0)
        and req.permission_suggestions
      or { build_fallback_permission_update(tool_name, req.input) }
    local options = { { optionId = "allow", name = "Allow", kind = "allow_once" } }
    if #suggestions > 0 then
      local rule = web_rule(tool_name, suggestions)
      local dest = rule and suggestions[1].destination
      options[2] = {
        optionId = "allow_always",
        name = format_permission_suggestions_label(suggestions),
        kind = "allow_always",
        _suggestions = suggestions,
        _rule = rule,
        _shared = dest == "localSettings" or dest == "projectSettings" or dest == "userSettings",
      }
      if tool_name == "WebFetch" and rule ~= "WebFetch" then
        options[3] = vim.deepcopy(ALL_SITES)
      end
    end
    options[#options + 1] = { optionId = "deny", name = "Deny", kind = "reject_once" }

    self:_emit({
      type = "permission",
      tool_call = {
        toolCallId = req.tool_use_id,
        title = title,
        name = tool_name,
        rawInput = req.input,
        content = extract_tool_content(tool_name, req.input, self._opts.cwd),
      },
      options = options,
      respond = function(option)
        local decision
        if option and (option.kind == "allow_once" or option.kind == "allow_always") then
          decision = {
            behavior = "allow",
            updatedInput = req.input ~= nil and req.input or vim.empty_dict(),
          }
          if option._suggestions then
            decision.updatedPermissions = option._suggestions
          end
        else
          local reason = option and option.reason
          decision = {
            behavior = "deny",
            message = reason and ("User rejected tool execution. The user said: " .. reason)
              or "User rejected tool execution.",
          }
        end
        self:_send_json({
          type = "control_response",
          response = {
            subtype = "success",
            request_id = req_id,
            response = decision,
          },
        })
      end,
    })
    return
  end

  self:_send_json({
    type = "control_response",
    response = {
      subtype = "error",
      request_id = req_id,
      error = "Unsupported control request: " .. tostring(req.subtype),
    },
  })
end

---@param text string
---@param cb fun(err?: table, res?: table)
function ClaudeDriver:send_prompt(text, cb)
  if not self:is_running() then
    cb({ message = "claude CLI is not running" }, nil)
    return
  end
  self._active_turn_cb = cb
  self._steers = {}
  self._cancelling = false
  self._between_turns = false
  self._stream_blocks = {}
  self._msg_streamed_text = false
  self._msg_streamed_thought = false
  self._turn_streamed_text = false

  local payload = {
    type = "user",
    message = {
      role = "user",
      content = {
        { type = "text", text = text },
      },
    },
  }
  if self._session_id then
    payload.session_id = self._session_id
  end
  local ok, err = self:_send_json(payload)
  if not ok then
    self._active_turn_cb = nil
    cb({ message = err or "Failed to send prompt to claude" }, nil)
  end
end

function ClaudeDriver:cancel()
  if not self._active_turn_cb or not self:is_running() then
    return
  end
  self._cancelling = true
  -- An interrupt alone leaves queued messages in place, and the CLI would go on to run them.
  local turn_cb = self._active_turn_cb
  for uuid in pairs(self._steers) do
    self._withdrawn[uuid] = true
    self:_send_control({ subtype = "cancel_async_message", message_uuid = uuid }, function(err, resp)
      if err or type(resp) ~= "table" or resp.cancelled ~= true then
        return
      end
      self._withdrawn[uuid] = nil
      self._steers[uuid] = nil
      -- Nothing was running, so no further result will arrive to end the turn.
      if self._between_turns and next(self._steers) == nil and turn_cb and self._active_turn_cb == turn_cb then
        self._active_turn_cb = nil
        turn_cb(nil, { stop_reason = "cancelled" })
      end
    end)
  end
  self:_send_control({ subtype = "interrupt" })
end

---@return boolean
function ClaudeDriver:takes_reject_reason()
  return true
end

---@return boolean
function ClaudeDriver:can_steer()
  return self._can_steer and self._active_turn_cb ~= nil and self:is_running()
end

---Whether a message of a channel can go into the running turn. Otherwise it waits for a turn of its own.
---@return boolean
function ClaudeDriver:joins_channel_turn()
  return self:can_steer()
end

---@param text string
---@param id string
---@return boolean, string?
function ClaudeDriver:steer(text, id)
  local hex = assert(vim.uv.random(16)):gsub(".", function(c)
    return string.format("%02x", c:byte())
  end)
  local uuid = string.format("%s-%s-4%s-a%s-%s", hex:sub(1, 8), hex:sub(9, 12), hex:sub(14, 16), hex:sub(18, 20), hex:sub(21, 32))
  local ok, err = self:_send_json({
    type = "user",
    uuid = uuid,
    session_id = self._session_id,
    message = { role = "user", content = { { type = "text", text = text } } },
  })
  if ok then
    self._steers[uuid] = id
  end
  return ok, err
end

---The CLI echoes a message when it hands it to the model.
---@param uuid? string
function ClaudeDriver:_on_replayed_message(uuid)
  if not uuid then
    return
  end
  local id = self._steers[uuid]
  if id then
    self._steers[uuid] = nil
    self._between_turns = false
    self:_emit({ type = "steer_applied", id = id })
  elseif self._withdrawn[uuid] and not self._active_turn_cb then
    -- The withdrawal did not work, but the user has already cancelled this.
    self:_send_control({ subtype = "interrupt" })
  end
  self._withdrawn[uuid] = nil
end

function ClaudeDriver:stop()
  self:_fail_pending("claude session stopped")
  if self._transport then
    local t = self._transport
    self._transport = nil
    t:stop()
  end
end

---@param mode_id string
---@param cb? fun(err?: table)
function ClaudeDriver:set_mode(mode_id, cb)
  self:_send_control({ subtype = "set_permission_mode", mode = mode_id }, function(err)
    if not err then
      self._mode = mode_id
      self:_emit({ type = "config", config_options = build_config_options(self._mode, self._effort) })
    end
    if cb then
      cb(err)
    end
  end)
end

---@param model_id string
---@param cb? fun(err?: table)
function ClaudeDriver:set_model(model_id, cb)
  self:_send_control({ subtype = "set_model", model = model_id }, function(err)
    if not err then
      self._model = model_id
      self:_emit({
        type = "config",
        models = {
          currentModelId = self._model,
          availableModels = self._models,
        },
      })
    end
    if cb then
      cb(err)
    end
  end)
end

---@param config_id string
---@param value any
---@param cb? fun(err?: table)
function ClaudeDriver:set_config_option(config_id, value, cb)
  if config_id == "mode" then
    self:set_mode(tostring(value), cb)
  elseif config_id == "model" then
    self:set_model(tostring(value), cb)
  elseif config_id == "thought_level" or config_id == "effort" then
    local effort = tostring(value)
    self:_send_control({ subtype = "apply_flag_settings", settings = { effortLevel = effort } }, function(err)
      if not err then
        self._effort = effort
        self:_emit({ type = "config", config_options = build_config_options(self._mode, self._effort) })
      end
      if cb then
        cb(err)
      end
    end)
  else
    if cb then
      cb({ message = "unsupported config option for claude: " .. tostring(config_id) })
    end
  end
end

---@param _resolved table
---@param cwd string
---@param cb fun(err?: table, sessions?: table[])
function M.list_sessions(_resolved, cwd, cb)
  local sessions = {}
  local seen = {}
  for _, dir in ipairs(candidate_project_dirs(cwd)) do
    if vim.fn.isdirectory(dir) == 1 then
      local files = vim.fn.globpath(dir, "*.jsonl", false, true)
      for _, path in ipairs(files) do
        local sid = vim.fn.fnamemodify(path, ":t:r")
        if sid ~= "" and not seen[sid] then
          seen[sid] = true
          local mtime = vim.fn.getftime(path)
          sessions[#sessions + 1] = {
            session_id = sid,
            title = extract_session_title(path) or sid,
            cwd = cwd,
            updated_at = mtime > 0 and os.date("%Y-%m-%d %H:%M", mtime) or nil,
            _mtime = mtime,
          }
        end
      end
    end
  end
  table.sort(sessions, function(a, b)
    return (a._mtime or 0) > (b._mtime or 0)
  end)
  cb(nil, sessions)
end

return M
