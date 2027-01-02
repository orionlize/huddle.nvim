local config = require("huddle.config")
local roles = require("huddle.roles")
local util = require("huddle.util")

local M = {}

local DEFAULT_IGNORE_DIRS = {
  [".git"] = true,
  node_modules = true,
  [".venv"] = true,
  __pycache__ = true,
  target = true,
  dist = true,
  build = true,
}

---@type table<string, huddle.CompletionEntry[]>
local BUILTIN_COMMANDS = {
  agy = {
    { name = "model", description = "Switch model", scope = "builtin", source = "builtin" },
    { name = "effort", description = "Switch reasoning effort", scope = "builtin", source = "builtin" },
    { name = "mode", description = "Switch execution mode", scope = "builtin", source = "builtin" },
    { name = "help", description = "Show available commands and help", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Clear conversation context", scope = "builtin", source = "builtin" },
    { name = "retry", description = "Send the last prompt again, if its turn did not finish", scope = "builtin", source = "builtin", chat_only = true },
    { name = "handoff", description = "Continue in a new chat, with a prompt drafted here", argument_hint = "[provider] goal", scope = "builtin", source = "builtin" },
    { name = "compact", description = "Compact conversation history", scope = "builtin", source = "builtin" },
    { name = "plan", description = "Switch to or create a plan", scope = "builtin", source = "builtin" },
    { name = "usage", description = "Show usage statistics", scope = "builtin", source = "builtin" },
    { name = "status", description = "Show session status", scope = "builtin", source = "builtin" },
    { name = "mcp", description = "Manage MCP servers", scope = "builtin", source = "builtin" },
    { name = "agents", description = "List or switch agents", scope = "builtin", source = "builtin" },
  },
  claude = {
    { name = "model", description = "Switch model", scope = "builtin", source = "builtin" },
    { name = "effort", description = "Switch reasoning effort", scope = "builtin", source = "builtin" },
    { name = "mode", description = "Switch permission mode", scope = "builtin", source = "builtin" },
    { name = "help", description = "Show help and available commands", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Clear conversation history", scope = "builtin", source = "builtin" },
    { name = "retry", description = "Send the last prompt again, if its turn did not finish", scope = "builtin", source = "builtin", chat_only = true },
    { name = "handoff", description = "Continue in a new chat, with a prompt drafted here", argument_hint = "[provider] goal", scope = "builtin", source = "builtin" },
    { name = "compact", description = "Compact conversation to save context", scope = "builtin", source = "builtin" },
    { name = "context", description = "Visualize current context usage", scope = "builtin", source = "builtin" },
    { name = "cost", description = "Show total cost and duration", scope = "builtin", source = "builtin" },
    { name = "doctor", description = "Check installation health", scope = "builtin", source = "builtin" },
    { name = "init", description = "Initialize CLAUDE.md guide", scope = "builtin", source = "builtin" },
    { name = "memory", description = "Edit memory files", scope = "builtin", source = "builtin" },
    { name = "permissions", description = "View or update permissions", scope = "builtin", source = "builtin" },
    { name = "plan", description = "Enter plan mode", scope = "builtin", source = "builtin" },
    { name = "review", description = "Review pull request or changes", scope = "builtin", source = "builtin" },
    { name = "status", description = "Show session status", scope = "builtin", source = "builtin" },
    { name = "todos", description = "List current todo items", scope = "builtin", source = "builtin" },
  },
  group = {
    { name = "about", description = "Say what this channel is about; agents do not get it", argument_hint = "[text]", scope = "builtin", source = "builtin" },
    { name = "add", description = "Add an agent in a new topic, with or without a task", argument_hint = "provider[:name] [task]", scope = "builtin", source = "builtin" },
    { name = "cancel", description = "Cancel the task of a topic, or all tasks", argument_hint = "@topic", scope = "builtin", source = "builtin" },
    { name = "delegate", description = "Let an agent reach a goal by giving tasks to the other agents", argument_hint = "@provider goal", scope = "builtin", source = "builtin" },
    { name = "goal", description = "Like /delegate, without a limit of rounds: go on until a check confirms that the goal is reached", argument_hint = "@provider goal [until: condition]", scope = "builtin", source = "builtin" },
    { name = "channel", description = "Open or create a channel, or list them", argument_hint = "[name]", scope = "builtin", source = "builtin" },
    { name = "fork", description = "Copy this channel, with its agents and what they know, to a new one", argument_hint = "[name]", scope = "builtin", source = "builtin" },
    { name = "handoff", description = "Have an agent draft the first message of a new channel", argument_hint = "name goal", scope = "builtin", source = "builtin" },
    { name = "help", description = "Show what each channel command does", scope = "builtin", source = "builtin" },
    { name = "archive", description = "Move this channel to the archive", scope = "builtin", source = "builtin" },
    { name = "context", description = "Show what the next prompt of an agent will have", argument_hint = "@topic", scope = "builtin", source = "builtin" },
    { name = "focus", description = "Show only one agent, or all again", argument_hint = "[@topic]", scope = "builtin", source = "builtin" },
    { name = "rename", description = "Give this channel another name", argument_hint = "name", scope = "builtin", source = "builtin" },
    { name = "reply", description = "Continue an answer or add instructions to a running task", argument_hint = "#r1|@name|#t5 text", scope = "builtin", source = "builtin" },
    { name = "reset", description = "Give an agent a new session without its earlier messages", argument_hint = "@topic", scope = "builtin", source = "builtin" },
    { name = "restore", description = "Bring back an archived channel", scope = "builtin", source = "builtin" },
    { name = "search", description = "Search all channels, also archived ones", argument_hint = "words from:agent in:channel since:3d until:2026-12-25", scope = "builtin", source = "builtin" },
    { name = "pin", description = "Put a text, an answer, or one of your messages in every prompt", argument_hint = "[#r1 | text]", scope = "builtin", source = "builtin" },
    { name = "unpin", description = "Take a pinned message out of the prompts", argument_hint = "[#r1 | all]", scope = "builtin", source = "builtin" },
    { name = "retry", description = "Continue paused tasks, and try failed ones again", argument_hint = "[@topic]", scope = "builtin", source = "builtin" },
    { name = "tasks", description = "Show the agents, and running, waiting, and failed tasks", scope = "builtin", source = "builtin" },
    { name = "recall", description = "Withdraw an answer or one of your messages, also from the agents' context", argument_hint = "[#r1]", scope = "builtin", source = "builtin" },
    { name = "remove", description = "End the session of an agent and take it out of the channel", argument_hint = "@topic", scope = "builtin", source = "builtin" },
    { name = "stats", description = "Compare time, tokens and verdicts of the workflow runs in this channel", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Archive the messages of this channel and give its agents new sessions", scope = "builtin", source = "builtin" },
  },
  codex = {
    { name = "model", description = "Switch model", scope = "builtin", source = "builtin" },
    { name = "effort", description = "Switch reasoning effort", scope = "builtin", source = "builtin" },
    { name = "mode", description = "Switch sandbox/approval mode", scope = "builtin", source = "builtin" },
    { name = "help", description = "Show available commands and help", scope = "builtin", source = "builtin" },
    { name = "clear", description = "Clear conversation context", scope = "builtin", source = "builtin" },
    { name = "retry", description = "Send the last prompt again, if its turn did not finish", scope = "builtin", source = "builtin", chat_only = true },
    { name = "handoff", description = "Continue in a new chat, with a prompt drafted here", argument_hint = "[provider] goal", scope = "builtin", source = "builtin" },
    { name = "compact", description = "Summarize conversation to save context", scope = "builtin", source = "builtin" },
    { name = "diff", description = "Show git diff", scope = "builtin", source = "builtin" },
    { name = "init", description = "Create AGENTS.md file", scope = "builtin", source = "builtin" },
    { name = "mcp", description = "List configured MCP tools", scope = "builtin", source = "builtin" },
    { name = "permissions", description = "Switch sandbox/approval mode", scope = "builtin", source = "builtin" },
    { name = "plan", description = "Switch to plan mode", scope = "builtin", source = "builtin" },
    { name = "review", description = "Review current changes", scope = "builtin", source = "builtin" },
    { name = "status", description = "Show session status and usage", scope = "builtin", source = "builtin" },
  },
}

---@param adapter? string
---@return huddle.CompletionEntry[]
function M.get_builtin_commands(adapter)
  local list = adapter and BUILTIN_COMMANDS[adapter] or nil
  if not list then
    return {}
  end
  local out = {}
  for _, entry in ipairs(list) do
    out[#out + 1] = vim.deepcopy(entry)
  end
  return out
end

-- LSP CompletionItemKind fallbacks (overridden from blink.cmp.types when loaded).
local function get_kinds()
  local ok, types = pcall(function()
    return package.loaded["blink.cmp.types"]
  end)
  local cik = ok and types and types.CompletionItemKind or nil
  return {
    -- No Function or Method: blink.cmp would add brackets after the name.
    Keyword = (cik and cik.Keyword) or 14,
    Snippet = (cik and cik.Snippet) or 15,
    File = (cik and cik.File) or 17,
    Folder = (cik and cik.Folder) or 19,
    Reference = (cik and cik.Reference) or 18,
  }
end

---@class huddle.CompletionTrigger
---@field kind "command"|"skill"|"file"
---@field trigger "/"|"$"|"@"
---@field query string
---@field start_col0 integer

---@class huddle.CompletionEntry
---@field name string
---@field display_name? string
---@field description? string
---@field argument_hint? string
---@field steps? string who does what in a workflow
---@field path? string
---@field scope? string
---@field source? string
---@field is_skill? boolean

---@class huddle.FileEntry
---@field path string
---@field is_dir boolean
---@field open_buf? boolean

---@type table<string, { files: huddle.FileEntry[], truncated: boolean, fetched_at_ms: number }>
local file_cache = {}
-- Only the newest base listing can populate a directory's cache.
local pending_files = {}
---@type table<string, { entries: huddle.CompletionEntry[], fetched_at_ms: number }>
local local_skill_cache = {}
---@type table<string, { entries: huddle.CompletionEntry[], fetched_at_ms: number }>
local local_cmd_cache = {}

---@return number
local function now_ms()
  return vim.uv.hrtime() / 1e6
end

---@param path string
---@return string
local function normalize_path(path)
  local p = (path or ""):gsub("\\", "/")
  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

---@param ch string
---@return boolean
local function is_valid_at_prev(ch)
  if ch == "" or ch:byte(1) >= 0x80 then
    return true
  end
  return ch:match("^[%s%(%[{`\"',;=:]$") ~= nil
end

---@param ch string
---@return boolean
local function is_valid_dollar_prev(ch)
  if ch == "" or ch:byte(1) >= 0x80 then
    return true
  end
  return ch:match("^[%s%(%[{`\"',;]$") ~= nil
end

---@param line string
---@param col0 integer
---@param adapter? string
---@return huddle.CompletionTrigger?
function M.parse_trigger(line, col0, adapter)
  if type(line) ~= "string" or type(col0) ~= "number" or col0 <= 0 then
    return nil
  end
  local before = line:sub(1, col0)

  -- Slash commands/skills: only at line start (optional leading whitespace), no nested '/'
  local cmd_prefix, cmd_query = before:match("^(%s*)/([^%s/]*)$")
  if cmd_prefix then
    return {
      kind = "command",
      trigger = "/",
      query = cmd_query,
      start_col0 = #cmd_prefix,
    }
  end

  -- Isolate the current non-whitespace segment ending at the cursor.
  local seg_start = before:match(".*%s()") or 1
  local seg = before:sub(seg_start)
  if seg == "" then
    return nil
  end

  -- Find the earliest valid '@' in this segment so '@lua/' stays in file mode instead of '/'.
  local pos = 1
  while true do
    local at = seg:find("@", pos, true)
    if not at then
      break
    end
    local prev = at == 1 and "" or seg:sub(at - 1, at - 1)
    if is_valid_at_prev(prev) then
      local query = seg:sub(at + 1)
      if not query:find("^@") then
        return {
          kind = "file",
          trigger = "@",
          query = query,
          start_col0 = seg_start + at - 2,
        }
      end
    end
    pos = at + 1
  end

  -- Codex native '$skill' trigger.
  if adapter == "codex" then
    local dpos = 1
    while true do
      local ds = seg:find("%$", dpos)
      if not ds then
        break
      end
      local prev = ds == 1 and "" or seg:sub(ds - 1, ds - 1)
      if is_valid_dollar_prev(prev) then
        local query = seg:sub(ds + 1)
        if query:match("^[%w_%-.:]*$") then
          return {
            kind = "skill",
            trigger = "$",
            query = query,
            start_col0 = seg_start + ds - 2,
          }
        end
      end
      dpos = ds + 1
    end
  end

  return nil
end

---@param value string
---@return string
local function unquote_yaml(value)
  local v = vim.trim(value or "")
  if (#v >= 2 and v:sub(1, 1) == '"' and v:sub(-1) == '"')
    or (#v >= 2 and v:sub(1, 1) == "'" and v:sub(-1) == "'")
  then
    return v:sub(2, -2)
  end
  return v
end

---@param path string
---@return { name?: string, description?: string, argument_hint?: string }
function M.parse_frontmatter(path)
  local f = io.open(path, "r")
  if not f then
    return {}
  end
  local first = f:read("*l")
  if not first or first:gsub("\r$", "") ~= "---" then
    f:close()
    return {}
  end

  local meta = {}
  local block_key = nil
  local block_lines = nil
  local count = 0

  local function flush_block()
    if block_key and block_lines and #block_lines > 0 then
      local joined = vim.trim(table.concat(block_lines, " "))
      if joined ~= "" then
        meta[block_key] = joined
      end
    end
    block_key = nil
    block_lines = nil
  end

  for raw in f:lines() do
    count = count + 1
    if count > 80 then
      break
    end
    local line = raw:gsub("\r$", "")
    if line == "---" then
      break
    end
    if block_key then
      if line:match("^%s+") then
        local t = vim.trim(line)
        if t ~= "" then
          block_lines[#block_lines + 1] = t
        end
      elseif vim.trim(line) == "" then
        -- keep block open across blank line
      else
        flush_block()
      end
    end
    if not block_key then
      local key, rest = line:match("^([%w_%-]+)%s*:%s*(.*)$")
      if key then
        local norm_key = nil
        if key == "name" then
          norm_key = "name"
        elseif key == "description" then
          norm_key = "description"
        elseif key == "argument-hint" or key == "argumentHint" then
          norm_key = "argument_hint"
        end
        if norm_key then
          local trimmed = vim.trim(rest)
          if trimmed == ">" or trimmed == ">-" or trimmed == "|" or trimmed == "|-" then
            block_key = norm_key
            block_lines = {}
          elseif trimmed ~= "" then
            meta[norm_key] = unquote_yaml(trimmed)
          end
        end
      end
    end
  end
  flush_block()
  f:close()
  return meta
end

---@param cwd string
---@return string[]
local function ancestor_dirs_to_repo_root(cwd)
  local dirs = {}
  local cur = normalize_path(vim.fn.fnamemodify(cwd or vim.fn.getcwd(), ":p"))
  if cur == "" then
    return dirs
  end
  for _ = 1, 20 do
    dirs[#dirs + 1] = cur
    local git_dir = cur .. "/.git"
    if vim.fn.isdirectory(git_dir) == 1 or vim.fn.filereadable(git_dir) == 1 then
      break
    end
    local parent = normalize_path(vim.fn.fnamemodify(cur, ":h"))
    if parent == cur or parent == "" then
      break
    end
    cur = parent
  end
  return dirs
end

---@param base_dir string
---@param scope string
---@param out huddle.CompletionEntry[]
---@param seen table<string, boolean>
local function scan_skills_dir(base_dir, scope, out, seen)
  if vim.fn.isdirectory(base_dir) ~= 1 then
    return
  end
  local handle = vim.uv.fs_scandir(base_dir)
  if not handle then
    return
  end
  local subdirs = {}
  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(1, 1) ~= "." then
      local full = base_dir .. "/" .. name
      local is_dir = (ftype == "directory")
      if not ftype or ftype == "link" then
        is_dir = (vim.fn.isdirectory(full) == 1)
      end
      if is_dir then
        subdirs[#subdirs + 1] = { name = name, dir = full }
      end
    end
  end
  table.sort(subdirs, function(a, b)
    return a.name < b.name
  end)

  for _, item in ipairs(subdirs) do
    local skill_file = item.dir .. "/SKILL.md"
    if vim.fn.filereadable(skill_file) == 1 then
      local fm = M.parse_frontmatter(skill_file)
      local sname = (fm.name and fm.name ~= "") and fm.name or item.name
      if not seen[sname] then
        seen[sname] = true
        out[#out + 1] = {
          name = sname,
          description = fm.description,
          argument_hint = fm.argument_hint,
          path = skill_file,
          scope = scope,
          source = "skill",
          is_skill = true,
        }
      end
    end
  end
end

---@param base_dir string
---@param scope string
---@param prefix string
---@param use_colon_ns boolean
---@param out huddle.CompletionEntry[]
---@param seen table<string, boolean>
---@param depth integer
local function scan_commands_dir(base_dir, scope, prefix, use_colon_ns, out, seen, depth)
  if depth > 4 or vim.fn.isdirectory(base_dir) ~= 1 then
    return
  end
  local handle = vim.uv.fs_scandir(base_dir)
  if not handle then
    return
  end
  local names = {}
  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(1, 1) ~= "." then
      names[#names + 1] = { name = name, ftype = ftype }
    end
  end
  table.sort(names, function(a, b)
    return a.name < b.name
  end)

  for _, entry in ipairs(names) do
    local full = base_dir .. "/" .. entry.name
    local ftype = entry.ftype
    if not ftype or ftype == "link" then
      if vim.fn.isdirectory(full) == 1 then
        ftype = "directory"
      elseif vim.fn.filereadable(full) == 1 then
        ftype = "file"
      end
    end
    if ftype == "directory" then
      local sub_prefix = prefix ~= "" and (prefix .. ":" .. entry.name) or entry.name
      if use_colon_ns then
        scan_commands_dir(full, scope, sub_prefix, true, out, seen, depth + 1)
      end
    elseif ftype == "file" and entry.name:sub(-3) == ".md" then
      local stem = entry.name:sub(1, -4)
      local cname = prefix ~= "" and (prefix .. ":" .. stem) or stem
      local fm = M.parse_frontmatter(full)
      if not seen[cname] then
        seen[cname] = true
        out[#out + 1] = {
          name = cname,
          description = fm.description,
          argument_hint = fm.argument_hint,
          path = full,
          scope = scope,
          source = "command",
          is_skill = false,
        }
      end
    end
  end
end

---@return integer
local function cache_ttl_ms()
  local c = config.options.completion
  return (c and c.file_cache_ttl_ms) or 10000
end

---@param adapter string
---@param cwd string
---@return huddle.CompletionEntry[]
function M.discover_local_skills(adapter, cwd)
  local norm_cwd = normalize_path(cwd or vim.fn.getcwd())
  local home = vim.env.HOME or ""
  local key = adapter .. "\0" .. norm_cwd .. "\0" .. home
  local cached = local_skill_cache[key]
  if cached and (now_ms() - cached.fetched_at_ms) < cache_ttl_ms() then
    return cached.entries
  end

  local out = {}
  local seen = {}
  local ancestors = ancestor_dirs_to_repo_root(norm_cwd)

  if adapter == "agy" then
    local project_roots = { ".agents", ".agent", "_agents", "_agent" }
    for _, dir in ipairs(ancestors) do
      for _, root_name in ipairs(project_roots) do
        scan_skills_dir(dir .. "/" .. root_name .. "/skills", "workspace", out, seen)
      end
    end
    if home ~= "" then
      scan_skills_dir(home .. "/.gemini/config/skills", "user", out, seen)
      scan_skills_dir(home .. "/.agents/skills", "user", out, seen)
      scan_skills_dir(home .. "/.gemini/antigravity-cli/builtin/skills", "builtin", out, seen)
    end
  elseif adapter == "claude" then
    for _, dir in ipairs(ancestors) do
      scan_skills_dir(dir .. "/.claude/skills", "workspace", out, seen)
    end
    if home ~= "" then
      scan_skills_dir(home .. "/.claude/skills", "user", out, seen)
    end
  elseif adapter == "codex" then
    for _, dir in ipairs(ancestors) do
      scan_skills_dir(dir .. "/.agents/skills", "repo", out, seen)
    end
    if home ~= "" then
      scan_skills_dir(home .. "/.codex/skills", "user", out, seen)
      scan_skills_dir(home .. "/.agents/skills", "user", out, seen)
    end
  end

  local_skill_cache[key] = { entries = out, fetched_at_ms = now_ms() }
  return out
end

---@param adapter string
---@param cwd string
---@return huddle.CompletionEntry[]
function M.discover_local_commands(adapter, cwd)
  local norm_cwd = normalize_path(cwd or vim.fn.getcwd())
  local home = vim.env.HOME or ""
  local key = adapter .. "\0" .. norm_cwd .. "\0" .. home
  local cached = local_cmd_cache[key]
  if cached and (now_ms() - cached.fetched_at_ms) < cache_ttl_ms() then
    return cached.entries
  end

  local out = {}
  local seen = {}
  if adapter == "claude" then
    local ancestors = ancestor_dirs_to_repo_root(norm_cwd)
    for _, dir in ipairs(ancestors) do
      scan_commands_dir(dir .. "/.claude/commands", "workspace", "", true, out, seen, 1)
    end
    if home ~= "" then
      scan_commands_dir(home .. "/.claude/commands", "user", "", true, out, seen, 1)
    end
  elseif adapter == "codex" then
    if home ~= "" then
      scan_commands_dir(home .. "/.codex/prompts", "user", "prompts", false, out, seen, 1)
    end
  end

  local_cmd_cache[key] = { entries = out, fetched_at_ms = now_ms() }
  return out
end

---@param cwd? string
function M.invalidate_cache(cwd)
  if not cwd then
    file_cache = {}
    pending_files = {}
    local_skill_cache = {}
    local_cmd_cache = {}
    return
  end
  local norm_cwd = normalize_path(cwd)
  file_cache[norm_cwd] = nil
  pending_files[norm_cwd] = nil
  for k in pairs(local_skill_cache) do
    if k:find("\0" .. norm_cwd .. "\0", 1, true) then
      local_skill_cache[k] = nil
    end
  end
  for k in pairs(local_cmd_cache) do
    if k:find("\0" .. norm_cwd .. "\0", 1, true) then
      local_cmd_cache[k] = nil
    end
  end
end

---@param session huddle.Session
---@return huddle.CompletionEntry[]
function M.get_command_entries(session)
  local adapter = session.adapter or session.provider_name
  local out = {}
  local seen = {}

  local function add(entry)
    if type(entry) ~= "table" or type(entry.name) ~= "string" or entry.name == "" then
      return
    end
    if seen[entry.name] then
      return
    end
    seen[entry.name] = true
    out[#out + 1] = entry
  end

  for _, c in ipairs(session.commands or {}) do
    add({
      name = c.name,
      display_name = c.display_name,
      description = c.description,
      argument_hint = c.argument_hint,
      path = c.path,
      scope = c.scope,
      source = c.source or "cli",
      is_skill = c.is_skill == true,
    })
  end

  if adapter == "claude" or adapter == "agy" then
    for _, s in ipairs(session.skills or {}) do
      add({
        name = s.name,
        display_name = s.display_name,
        description = s.description,
        path = s.path,
        scope = s.scope,
        source = "skill",
        is_skill = true,
      })
    end
  end

  for _, c in ipairs(M.discover_local_commands(adapter, session.cwd)) do
    add(c)
  end

  for _, c in ipairs(M.get_builtin_commands(adapter)) do
    if not (c.chat_only and session.group) then
      add(c)
    end
  end

  if adapter == "group" then
    local bot_commands = require("huddle.bot_commands")
    for _, cmd in ipairs(bot_commands.list_valid()) do
      add({
        name = cmd.name,
        description = cmd.description,
        steps = cmd.workflow and require("huddle.workflows").summary(cmd.workflow) or nil,
        argument_hint = bot_commands.argument_hint(cmd),
        scope = "bot",
        source = "bot",
        is_skill = false,
      })
    end
  end

  if adapter == "agy" or adapter == "claude" then
    for _, s in ipairs(M.discover_local_skills(adapter, session.cwd)) do
      add(s)
    end
  end

  return out
end

---@param session huddle.Session
---@return huddle.CompletionEntry[]
function M.get_skill_entries(session)
  local adapter = session.adapter or session.provider_name
  local out = {}
  local seen = {}

  local function add(s)
    if type(s) ~= "table" or s.enabled == false or type(s.name) ~= "string" or s.name == "" then
      return
    end
    if seen[s.name] then
      return
    end
    seen[s.name] = true
    out[#out + 1] = {
      name = s.name,
      display_name = s.display_name,
      description = s.description,
      path = s.path,
      scope = s.scope,
      source = "skill",
      is_skill = true,
    }
  end

  for _, s in ipairs(session.skills or {}) do
    add(s)
  end

  -- Only fall back to disk scan when RPC skills/list hasn't populated for Codex.
  if adapter ~= "codex" or not session.skills_loaded then
    for _, s in ipairs(M.discover_local_skills(adapter, session.cwd)) do
      add(s)
    end
  end

  return out
end

---@return string
function M.file_finder_name()
  if vim.fn.executable("fd") == 1 then
    return "fd"
  elseif vim.fn.executable("fdfind") == 1 then
    return "fdfind"
  elseif vim.fn.executable("rg") == 1 then
    return "rg"
  elseif vim.fn.executable("git") == 1 then
    return "git"
  end
  return "lua"
end

---@return table<string, boolean>
local function ignore_dir_set()
  local list = config.options.completion and config.options.completion.ignore_dirs
  if type(list) ~= "table" then
    return DEFAULT_IGNORE_DIRS
  end
  local set = {}
  for _, name in ipairs(list) do
    set[name] = true
  end
  return set
end

---Whether a path has the text of a query. As in fd, the case only counts if the query has an upper case letter.
---@param query string
---@return fun(path: string): boolean
local function path_matcher(query)
  if query == "" then
    return function() return true end
  end
  local fold = vim.fn.tolower(query) == query
  return function(path)
    if fold then
      path = vim.fn.tolower(path)
    end
    return path:find(query, 1, true) ~= nil
  end
end

-- A query can match nothing in a large tree, and the walk blocks the editor, so it ends after this many times `max_files`.
local MAX_WALK_FACTOR = 20

---@param cwd string
---@param max_files integer
---@param include_hidden boolean
---@param query string only paths with this text
---@return huddle.FileEntry[], boolean
local function scan_files_lua(cwd, max_files, include_hidden, query)
  local ignore = ignore_dir_set()
  local matches = path_matcher(query)
  local walked = 0
  local out = {}
  local truncated = false
  local queue = { "" }
  local qidx = 1

  while qidx <= #queue and not truncated do
    local rel_dir = queue[qidx]
    qidx = qidx + 1
    local abs_dir = rel_dir == "" and cwd or (cwd .. "/" .. rel_dir)
    local handle = vim.uv.fs_scandir(abs_dir)
    if handle then
      while true do
        local name, ftype = vim.uv.fs_scandir_next(handle)
        if not name then
          break
        end
        walked = walked + 1
        if walked > max_files * MAX_WALK_FACTOR then
          truncated = true
          break
        end
        if name ~= ".git" and (include_hidden or name:sub(1, 1) ~= ".") then
          local rel = rel_dir == "" and name or (rel_dir .. "/" .. name)
          local is_dir = (ftype == "directory")
          if not ftype then
            is_dir = (vim.fn.isdirectory(cwd .. "/" .. rel) == 1)
          end
          if is_dir then
            if not ignore[name] then
              if matches(rel .. "/") then
                if #out >= max_files then
                  truncated = true
                  break
                end
                out[#out + 1] = { path = rel .. "/", is_dir = true }
              end
              queue[#queue + 1] = rel
            end
          elseif matches(rel) then
            if #out >= max_files then
              truncated = true
              break
            end
            out[#out + 1] = { path = rel, is_dir = false }
          end
        end
      end
    end
  end

  return out, truncated
end

---@param raw_lines string[]
---@param max_files integer
---@param include_dirs boolean
---@param query string only paths with this text
---@param hide_dotfiles boolean
---@return huddle.FileEntry[], boolean
local function parse_file_lines(raw_lines, max_files, include_dirs, query, hide_dotfiles)
  local matches = path_matcher(query)
  local out = {}
  local seen_dirs = {}
  local truncated = false

  for _, raw in ipairs(raw_lines) do
    local line = raw:gsub("\r$", ""):gsub("^%./", "")
    if line ~= "" and not (hide_dotfiles and (line:sub(1, 1) == "." or line:find("/.", 1, true))) then
      local is_dir = line:sub(-1) == "/"
      if include_dirs and not is_dir then
        local dir = line:match("^(.*)/[^/]+$")
        while dir and dir ~= "" and not seen_dirs[dir] do
          seen_dirs[dir] = true
          if matches(dir .. "/") then
            if #out >= max_files then
              truncated = true
              break
            end
            out[#out + 1] = { path = dir .. "/", is_dir = true }
          end
          dir = dir:match("^(.*)/[^/]+$")
        end
        if truncated then
          break
        end
      end
      if matches(line) then
        if #out >= max_files then
          truncated = true
          break
        end
        out[#out + 1] = { path = line, is_dir = is_dir }
      end
    end
  end

  return out, truncated
end

---@param path string
---@param cwd string
---@return string?
local function relative_to(path, cwd)
  local p = normalize_path(path)
  local base = normalize_path(cwd)
  if p == "" or base == "" then
    return nil
  end
  if base == "/" then
    return p:sub(1, 1) == "/" and p:sub(2) or nil
  end
  local prefix = base .. "/"
  if p:sub(1, #prefix) == prefix then
    return p:sub(#prefix + 1)
  end
  return nil
end

---@param cwd string
---@return huddle.FileEntry[]
local function open_buffer_entries(cwd)
  local entries = {}
  local seen = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buflisted and vim.bo[buf].buftype == "" then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" then
        local rel = relative_to(name, cwd)
        if rel and rel ~= "" and not seen[rel] then
          seen[rel] = true
          entries[#entries + 1] = { path = rel, is_dir = false, open_buf = true }
        end
      end
    end
  end
  table.sort(entries, function(a, b)
    return a.path < b.path
  end)
  return entries
end

---@param cwd string
---@param query string
---@param candidate_limit integer
---@param include_hidden boolean
---@return string[]?, boolean
local function build_file_cmd(cwd, query, candidate_limit, include_hidden)
  local finder = M.file_finder_name()
  local is_git = (vim.fn.isdirectory(cwd .. "/.git") == 1 or vim.fn.filereadable(cwd .. "/.git") == 1)

  if finder == "fd" or finder == "fdfind" then
    local cmd = {
      finder,
      "--color",
      "never",
      "--type",
      "f",
      "--type",
      "d",
      "--max-results",
      tostring(candidate_limit),
    }
    if include_hidden then
      cmd[#cmd + 1] = "--hidden"
      cmd[#cmd + 1] = "--exclude"
      cmd[#cmd + 1] = ".git"
    end
    if query and query ~= "" then
      -- fd applies --max-results to absolute paths. Match only after the real cwd,
      -- even when the query itself occurs in a parent directory.
      local root = normalize_path(vim.uv.fs_realpath(cwd) or cwd):gsub("/$", "")
      local function literal(text)
        return vim.fn.escape(text, "\\.^$|?*+()[]{}")
      end
      cmd[#cmd + 1] = "--full-path"
      cmd[#cmd + 1] = vim.fn.tolower(query) == query and "--ignore-case" or "--case-sensitive"
      cmd[#cmd + 1] = "--"
      -- fd appends the directory slash only when printing. Recheck these
      -- candidates below to exclude regular files whose names end the same way.
      local pattern = literal(query):gsub("/$", "(?:/|$)")
      cmd[#cmd + 1] = "^" .. literal(root) .. "/.*" .. pattern
    end
    return cmd, false
  elseif finder == "rg" then
    local cmd = { "rg", "--files", "--color", "never" }
    if include_hidden then
      cmd[#cmd + 1] = "--hidden"
      cmd[#cmd + 1] = "--glob"
      cmd[#cmd + 1] = "!.git"
    end
    return cmd, true
  elseif finder == "git" and is_git then
    return { "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard" }, true
  end

  return nil, false
end

---@param entry huddle.CompletionEntry
---@return string?
local function format_entry_doc(entry)
  local parts = {}
  if entry.display_name and entry.display_name ~= "" and entry.display_name ~= entry.name then
    parts[#parts + 1] = "**" .. entry.display_name .. "**"
  end
  if entry.description and entry.description ~= "" then
    parts[#parts + 1] = entry.description
  end
  if entry.steps then
    parts[#parts + 1] = entry.steps
  end
  local meta = {}
  if entry.argument_hint and entry.argument_hint ~= "" then
    meta[#meta + 1] = "Args: `" .. entry.argument_hint .. "`"
  end
  if entry.scope and entry.scope ~= "" then
    meta[#meta + 1] = "Scope: `" .. entry.scope .. "`"
  end
  if entry.path and entry.path ~= "" then
    meta[#meta + 1] = "Path: `" .. entry.path .. "`"
  end
  if #meta > 0 then
    parts[#parts + 1] = table.concat(meta, "\n")
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, "\n\n")
end

---@param entries huddle.CompletionEntry[]
---@param trigger huddle.CompletionTrigger
---@param row0 integer
---@param col0 integer
---@return table[]
local function build_command_or_skill_items(entries, trigger, row0, col0)
  local kinds = get_kinds()
  local items = {}
  local prefix = trigger.trigger
  local is_dollar = (trigger.kind == "skill")

  for _, entry in ipairs(entries) do
    local label = prefix .. entry.name
    local needs_space = is_dollar or entry.is_skill or (entry.argument_hint ~= nil and entry.argument_hint ~= "")
    local new_text = label .. (needs_space and " " or "")
    local detail = entry.is_skill and "skill" or "command"
    if entry.scope and entry.scope ~= "" then
      detail = detail .. " · " .. entry.scope
    end
    local doc = format_entry_doc(entry)
    local item = {
      label = label,
      filterText = label,
      kind = entry.is_skill and kinds.Snippet or kinds.Keyword,
      detail = detail,
      sortText = ((not is_dollar and entry.is_skill) and "1_" or "0_") .. entry.name,
      textEdit = {
        newText = new_text,
        range = {
          start = { line = row0, character = trigger.start_col0 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
    if entry.argument_hint and entry.argument_hint ~= "" then
      item.labelDetails = { detail = " " .. entry.argument_hint }
    end
    if doc then
      item.documentation = { kind = "markdown", value = doc }
    end
    items[#items + 1] = item
  end

  return items
end

---@param entries huddle.FileEntry[]
---@param cwd string
---@param trigger huddle.CompletionTrigger
---@param row0 integer
---@param col0 integer
---@return table[]
local function build_file_items(entries, cwd, trigger, row0, col0)
  local kinds = get_kinds()
  local items = {}
  local seen = {}

  local function push(e)
    if seen[e.path] then
      return
    end
    seen[e.path] = true
    local label = "@" .. e.path
    local rank = e.open_buf and "0_" or (e.is_dir and "2_" or "1_")
    items[#items + 1] = {
      label = label,
      filterText = label,
      kind = e.is_dir and kinds.Folder or kinds.File,
      detail = e.open_buf and "buffer" or (e.is_dir and "dir" or "file"),
      sortText = rank .. e.path,
      textEdit = {
        newText = label,
        range = {
          start = { line = row0, character = trigger.start_col0 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end

  for _, e in ipairs(open_buffer_entries(cwd)) do
    push(e)
  end
  for _, e in ipairs(entries) do
    push(e)
  end

  return items
end

---@param group huddle.Group
---@param trigger huddle.CompletionTrigger
---@param row0 integer
---@param col0 integer
---@return table[]
local function build_mention_items(group, trigger, row0, col0)
  local items = {}
  local function add(name, detail, description)
    local label = "@" .. name
    items[#items + 1] = {
      label = label,
      filterText = label,
      kind = get_kinds().Reference,
      detail = detail,
      labelDetails = { description = description },
      sortText = string.format("!%04d", #items),
      score_offset = 100,
      textEdit = {
        newText = label .. " ",
        range = {
          start = { line = row0, character = trigger.start_col0 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  for _, topic in ipairs(group:topic_list()) do
    if not group:takes_only_replies(topic.name) then
      add(topic.name, topic.provider .. ", " .. topic.state, topic.title)
    end
  end
  return items
end

---Answers of a channel for the `#r1` that the cursor is in.
---@param group huddle.Group
---@param line string
---@param row0 integer
---@param col0 integer
---@return table[]? nil if there is no `#` at the cursor
local function build_ref_items(group, line, row0, col0, home)
  local before = line:sub(1, col0)
  local target = home and before:match("^%s*/reply%s+()[#@]%S*$")
  local start = target or before:match("()#r?%d*$")
  if not start or before:match("^%s*>") or before:sub(start - 1, start - 1):match("[%w._%-@/#]") then
    return nil
  end
  local items = {}
  local function add(label, description, text)
    local i = #items + 1
    items[i] = {
      label = label,
      filterText = label,
      kind = get_kinds().Reference,
      labelDetails = { description = description },
      documentation = { kind = "markdown", value = text },
      sortText = string.format("!%04d", i),
      textEdit = {
        newText = label .. " ",
        range = {
          start = { line = row0, character = start - 1 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  if target and not before:sub(start):match("^#r") then
    local seen = {}
    for _, task in ipairs(group._tasks) do
      if task.live_id then
        local lead = group:is_lead(task.name)
        local label = "@" .. task.name
        if before:sub(start, start) == "#" then
          add(task.live_id, (lead and "Running goal" or label) .. " · " .. task.msg.text:match("^[^\n]*"), task.msg.text)
        elseif not lead and not seen[label] then
          add(label, "running", task.msg.text)
          seen[label] = true
        end
      end
    end
    if before:sub(start) ~= "#" then
      return items
    end
  end
  for _, answer in ipairs(group:answers(200)) do
    local author = group:is_lead(answer.from) and "Goal" or answer.from
    add("#r" .. answer.id, author .. ": " .. answer.title, answer.text)
  end
  return items
end

---Providers for the `/add a,b` that the cursor is in.
---@param line string
---@param row0 integer
---@param col0 integer
---@return table[]? nil if the cursor is not in one
local function build_add_items(line, row0, col0)
  local list = line:sub(1, col0):match("^%s*/[aA][dD][dD]%s+(.*)$")
  -- Only separators before the current word shrink, so its byte length still gives the edit range.
  list = list and list:gsub("，", ",")
  local word = list and list:match("[^%s,]*$")
  local done = list and vim.trim(list:sub(1, #list - #word))
  if not list or (done ~= "" and done:sub(-1) ~= ",") then
    return nil
  end
  if word:find(":", 1, true) or word:find("：", 1, true) then
    -- A name that the user makes up.
    return {}
  end
  local at = vim.startswith(word, "@") and "@" or ""
  local listed = vim.split(done:gsub("@", ""), "[%s,]+", { trimempty = true })
  local names = config.provider_names()
  for _, name in ipairs(listed) do
    if not vim.tbl_contains(names, (name:gsub("：", ":"):gsub(":.*$", ""))) then
      -- In the task, such as in an `after:` list.
      return nil
    end
  end
  local items = {}
  for i, name in ipairs(config.selected_providers()) do
    if not vim.tbl_contains(listed, name) then
      items[#items + 1] = {
        label = name,
        filterText = at .. name,
        kind = get_kinds().Reference,
        labelDetails = { description = "new topic" },
        sortText = string.format("!%03d", i),
        textEdit = {
          newText = name,
          range = {
            start = { line = row0, character = col0 - #word },
            ["end"] = { line = row0, character = col0 },
          },
        },
      }
    end
  end
  return items
end

---@class huddle.ModelChoice
---@field value string what `model:` is set to
---@field name? string
---@field efforts? string[] empty if the model has no effort setting
---@field is_default? boolean

local CLAUDE_EFFORTS = { "low", "medium", "high", "xhigh", "max" }
-- For a CLI that could not be asked.
local COMMON_EFFORTS = { "low", "medium", "high" }
local MODELS_TTL_MS = 10 * 60 * 1000

---Models by provider. Asking a CLI takes seconds, so it is done once, also for requests that come in the meantime.
---@type table<string, { at: integer, choices?: huddle.ModelChoice[], waiting?: function[] }>
local model_cache = {}

---@param group huddle.Group
---@param provider string
---@param cb fun(choices: huddle.ModelChoice[]) empty if they are not known
local function model_choices(group, provider, cb)
  local cfg = config.options.providers[provider] or {}
  local driver = require("huddle.drivers").get(cfg.adapter or provider) or {}
  if driver.known_models then
    return cb(vim.tbl_map(function(model)
      return { value = model.modelId, name = model.name, efforts = CLAUDE_EFFORTS }
    end, driver.known_models()))
  end
  -- A session has already asked.
  for _, member in pairs(group.members) do
    if member.provider_name == provider and member.driver and member.driver.model_choices then
      local found = member.driver:model_choices()
      if #found > 0 then
        return cb(found)
      end
    end
  end
  local entry = model_cache[provider]
  if entry and entry.waiting then
    entry.waiting[#entry.waiting + 1] = cb
    return
  elseif entry and now_ms() - entry.at < MODELS_TTL_MS then
    return cb(entry.choices)
  end
  local resolved = driver.list_model_choices and require("huddle.providers").resolve(provider, cfg)
  if not resolved then
    return cb({})
  end
  entry = { at = now_ms(), waiting = { cb } }
  model_cache[provider] = entry
  driver.list_model_choices(resolved, group.cwd, function(err, choices)
    choices = choices or {}
    if err then
      util.log("completion", "cannot list the models of " .. provider .. ": " .. tostring(err.message))
    end
    local waiting = entry.waiting
    entry.waiting, entry.at, entry.choices = nil, now_ms(), choices
    if #choices == 0 then
      model_cache[provider] = nil
    end
    for _, fn in ipairs(waiting) do
      fn(choices)
    end
  end)
end

---The efforts of the model that a new agent of the provider will use.
---@param group huddle.Group
---@param provider string
---@param options huddle.AgentOptions that are already on the line
---@param cb fun(efforts: string[])
local function effort_choices(group, provider, options, cb)
  local cfg = config.options.providers[provider] or {}
  local adapter = cfg.adapter or provider
  if adapter == "claude" then
    for _, member in pairs(group.members) do
      local opt = member.provider_name == provider and member:find_config_option("thought_level")
      local found = opt and util.flatten_select_options(opt.options) or {}
      if #found > 0 then
        return cb(vim.tbl_map(function(choice)
          return tostring(choice.value)
        end, found))
      end
    end
    return cb(CLAUDE_EFFORTS)
  end
  local model = (roles.apply(provider, cfg, options) or cfg).model
  if type(model) ~= "string" or model == "" then
    model = require("huddle.state").get_last_model(provider)
  end
  model_choices(group, provider, function(choices)
    local all = {}
    for _, choice in ipairs(choices) do
      for _, effort in ipairs(choice.efforts or {}) do
        if not vim.list_contains(all, effort) then
          all[#all + 1] = effort
        end
        -- The model may be given with its effort, as agy lists it.
        if model == choice.value .. "-" .. effort then
          return cb(choice.efforts)
        end
      end
      if choice.value == model or (not model and choice.is_default) then
        return cb(choice.efforts or {})
      end
    end
    cb(#choices > 0 and all or COMMON_EFFORTS)
  end)
end

---What can follow `model:` or `effort:` for agents of these providers.
---@param group huddle.Group
---@param key "model"|"effort"
---@param providers string[]
---@param options huddle.AgentOptions that are already on the line
---@param cb fun(choices: { value: string, name?: string }[])
local function option_choices(group, key, providers, options, cb)
  if key == "model" then
    return model_choices(group, providers[1], cb)
  end
  -- Only the efforts that all of them have.
  local common
  local function step(i)
    if i > #providers then
      return cb(vim.tbl_map(function(value)
        return { value = value }
      end, common or {}))
    end
    effort_choices(group, providers[i], options, function(efforts)
      common = vim.tbl_filter(function(value)
        return vim.list_contains(efforts, value)
      end, common or efforts)
      step(i + 1)
    end)
  end
  step(1)
end

---`model:`, `effort:`, and `role:` after the names of an `/add`, and their values.
---@param group huddle.Group
---@param line string
---@param row0 integer
---@param col0 integer
---@param cb fun(items: table[])
---@return boolean handled false if the cursor is somewhere else
local function complete_add_options(group, line, row0, col0, cb)
  local group_mod = require("huddle.group")
  local before = line:sub(1, col0)
  local word = before:match("%S*$")
  local done = before:sub(1, #before - #word)
  local parsed = group_mod.parse_add_line(done, group_mod.names_by_length())
  if not parsed or #parsed.names == 0 or #parsed.invalid > 0 or vim.trim(done:sub(parsed.head + 1)) ~= "" then
    return false
  end
  local providers = vim.tbl_values(parsed.providers)
  local adapter = group_mod.one_adapter(providers)
  local given = parsed.options or {}
  local function item(text, start, description, index)
    return {
      label = text,
      filterText = text,
      kind = get_kinds().Reference,
      labelDetails = description and { description = description } or nil,
      sortText = string.format("!%03d", index),
      textEdit = {
        newText = text,
        range = {
          start = { line = row0, character = start },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  local key, value = word:match("^(%a+):(.*)$")
  if key == "role" then
    local items = {}
    for i, name in ipairs(given.role and {} or roles.names()) do
      local role = roles.get(name)
      local desc = role and type(role.permission) == "string" and role.permission or nil
      items[i] = item(name, col0 - #value, desc, i)
    end
    cb(items)
    return true
  elseif key == "model" or key == "effort" then
    if given[key] or (key == "model" and not adapter) then
      cb({})
      return true
    end
    option_choices(group, key, providers, given, function(choices)
      local items = {}
      for i, choice in ipairs(choices) do
        local name = choice.name ~= choice.value and choice.name or nil
        items[i] = item(tostring(choice.value), col0 - #value, name, i)
      end
      cb(items)
    end)
    return true
  end
  if adapter and not given.model then
    -- `model:` is likely next, and should not have to wait for the CLI.
    model_choices(group, providers[1], function() end)
  end
  local items = {}
  for i, name in ipairs({ "model", "effort", "role" }) do
    if vim.startswith(name, word) and not given[name] and (name ~= "model" or adapter) then
      items[#items + 1] = item(name .. ":", col0 - #word, "of the new agent", i)
    end
  end
  if #items == 0 then
    return false
  end
  cb(items)
  return true
end

local NAMED_COMMANDS = { cancel = "every task", remove = "every agent", retry = "every paused or failed task", reset = "every agent", focus = "every agent", context = false, delegate = false, goal = false }

---Topics to choose from, if the cursor is in the names after `/cancel`, `/remove`, or `/retry`. For `/delegate` and `/goal`, these
---are the providers, and the agents without a role.
---@param group huddle.Group
---@param line string
---@param row0 integer
---@param col0 integer
---@param around? { above: string[], below: string[] }
---@return table[]? nil if the prompt is not one of these commands
local function build_cancel_items(group, line, row0, col0, around)
  local before = line:sub(1, col0)
  local cmd, names = before:match("^%s*/(%a+)%s(.*)$")
  cmd = cmd and cmd:lower()
  if NAMED_COMMANDS[cmd] == nil or vim.trim(table.concat(around and around.above or {})) ~= "" then
    return nil
  end
  if (cmd == "delegate" or cmd == "goal") and names:find("%S%s") then
    -- In the goal, which can mention anything.
    return nil
  end
  local word = names:match("[^%s,]*$")
  local at = (word == "" or vim.startswith(word, "@")) and "@" or ""
  local items = {}
  local function add(name, status, text, label)
    label = label or at .. name
    items[#items + 1] = {
      label = label,
      filterText = at .. name,
      kind = get_kinds().Reference,
      labelDetails = { description = status },
      documentation = text and { kind = "plaintext", value = text } or nil,
      sortText = string.format("!%03d", #items),
      textEdit = {
        newText = label,
        range = {
          start = { line = row0, character = col0 - #word },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  local open = cmd == "cancel" and group:cancellable() or cmd == "retry" and group:retry_choices() or group:agent_list()
  if cmd == "delegate" or cmd == "goal" then
    local leads
    leads, open = group:delegate_choices(open)
    for _, provider in ipairs(leads) do
      add(provider, "provider")
    end
  else
    open = vim.tbl_filter(function(entry) return not group:is_lead(entry.name) end, open)
  end
  for _, entry in ipairs(open) do
    add(entry.name, entry.status, entry.text or entry.title)
  end
  if #open > 0 and NAMED_COMMANDS[cmd] and not vim.tbl_contains(config.provider_names(), "all") then
    add("all", NAMED_COMMANDS[cmd], nil, "all")
  end
  return items
end

---Find the `after:a,b` that the cursor is in, by the rules that apply when the prompt is sent.
---@param line string
---@param col0 integer
---@param names? string[] of providers and topics, longest first
---@return { start_col0: integer, name_col0: integer, end_col0: integer, listed: string[], invalid: string[] }?
function M.parse_after(line, col0, names)
  local before = line:sub(1, col0)
  if before:match("^%s*>") then
    return nil
  end
  local start, list = before:match("^.*()after:([^%s:]*)$")
  if not start then
    start, list = before:match("^.*()after：([^%s:]*)$")
  end
  if not start or before:sub(start - 1, start - 1):match("[%w._%-@/]") then
    return nil
  end
  local group = require("huddle.group")
  local done, token = list:match("^(.*，)(.*)$")
  local prefix, at, current = (token or list):match("^(.-)(@?)([%w._%-#\128-\255]*)$")
  done = (done or "") .. prefix
  local parsed = group.parse_after_list(done, names)
  if (done ~= "" and done:sub(-1) ~= "," and not vim.endswith(done, "，")) or parsed.len ~= #done then
    return nil
  end
  -- Replace the whole name that the cursor is in, but not a word that only happens to follow.
  local rest = line:sub(col0 + 1)
  local tail = rest:match(at == "" and current == "" and "^@?[%w._%-#]*" or "^[%w._%-#]*"):gsub("%.+$", "")
  -- Consume non-ASCII text only when it is part of a known name.
  for _, name in ipairs(names or group.names_by_length()) do
    if vim.startswith(name, current) and vim.startswith(rest, name:sub(#current + 1)) and #name > #current + #tail then
      tail = name:sub(#current + 1)
      break
    end
  end
  if current == "" and #group.parse_after_list(tail, names).names == 0 then
    tail = ""
  end
  return {
    start_col0 = start - 1,
    name_col0 = col0 - #current,
    end_col0 = col0 + #tail,
    listed = parsed.names,
    invalid = parsed.invalid,
  }
end

---@param group huddle.Group
---@param own? string session that the prompt goes to
---@param after { start_col0: integer, name_col0: integer, end_col0: integer, listed: string[], invalid: string[] }
---@param line string
---@param row0 integer
---@param col0 integer
---@param around? { above: string[], below: string[] } the other lines of the prompt
---@return table[]
local function build_after_items(group, own, after, line, row0, col0, around)
  if #after.invalid > 0 then
    -- The prompt would be refused.
    return {}
  end
  around = around or { above = {}, below = {} }
  local lines = vim.list_extend(vim.list_extend(vim.list_slice(around.above), { line }), around.below)
  local masked = require("huddle.group").mask_code(lines)[#around.above + 1]
  if masked:sub(after.start_col0 + 1, after.start_col0 + 1) == "`" then
    -- In code, where `after:` has no meaning.
    return {}
  end
  local before = vim.list_extend(vim.list_slice(around.above), { line:sub(1, after.start_col0) })
  local items = {}
  for i, agent in ipairs(group:waitable_agents(table.concat(before, "\n"), own)) do
    if not group:is_lead(agent.name) and not vim.tbl_contains(after.listed, agent.name) then
      items[#items + 1] = {
        label = agent.name,
        filterText = agent.name,
        kind = get_kinds().Reference,
        labelDetails = { description = agent.status },
        documentation = #agent.tasks > 0 and { kind = "plaintext", value = table.concat(agent.tasks, "\n") } or nil,
        sortText = string.format("!%03d", i),
        textEdit = {
          newText = agent.name,
          range = {
            start = { line = row0, character = after.name_col0 },
            ["end"] = { line = row0, character = after.end_col0 },
          },
        },
      }
    end
  end
  return items
end

---The channels for a `/channel name` that the cursor is in.
---@param group huddle.Group
---@param line string
---@param row0 integer
---@param col0 integer
---@param around? { above: string[], below: string[] }
---@return table[]? nil if the cursor is not in one
local function build_channel_items(group, line, row0, col0, around)
  local start = line:sub(1, col0):match("^%s*/channel%s+()%S*$")
  if not start or vim.trim(table.concat(around and around.above or {})) ~= "" then
    return nil
  end
  local items = {}
  for i, channel in ipairs(require("huddle.view").channels(group.cwd)) do
    items[i] = {
      label = channel.name,
      filterText = line:sub(start, start) == "#" and ("#" .. channel.name) or channel.name,
      kind = get_kinds().Reference,
      labelDetails = { description = channel.name == group.channel and "this channel" or channel.status },
      sortText = string.format("!%04d", i),
      textEdit = {
        newText = channel.name,
        range = {
          start = { line = row0, character = start - 1 },
          ["end"] = { line = row0, character = col0 },
        },
      },
    }
  end
  return items
end

---Option names and choices for a Bot command (`/review scope:branch`).
---@param line string
---@param row0 integer
---@param col0 integer
---@param around? { above: string[], below: string[] }
---@return table[]? nil if the cursor is not in a Bot command's option area
local function build_bot_command_items(line, row0, col0, around)
  if vim.trim(table.concat(around and around.above or {})) ~= "" then
    return nil
  end
  local before = line:sub(1, col0)
  local cmd_name, rest = before:match("^%s*/([%l][%l%d_-]*)%s+(.*)$")
  if not cmd_name then
    return nil
  end
  local bot_commands = require("huddle.bot_commands")
  local cmd = bot_commands.get(cmd_name)
  if not cmd or #cmd.options == 0 then
    return nil
  end
  local word = rest:match("%S*$") or ""
  local done = rest:sub(1, #rest - #word)
  local given = {}
  for token in done:gmatch("%S+") do
    local key = token:match("^([%l][%l%d_-]*):") or token:match("^([%l][%l%d_-]*)：")
    if not key or not cmd.option_by_name[key] then
      -- Already inside free text input.
      return nil
    end
    given[key] = true
  end

  local opt_key, opt_val = word:match("^([%l][%l%d_-]*):(.*)$")
  if not opt_key then
    opt_key, opt_val = word:match("^([%l][%l%d_-]*)：(.*)$")
  end
  if opt_key then
    local opt = cmd.option_by_name[opt_key]
    if not opt or given[opt_key] or not opt.choices then
      return {}
    end
    local items = {}
    for i, choice in ipairs(opt.choices) do
      items[i] = {
        label = choice.name,
        filterText = choice.name,
        kind = get_kinds().Reference,
        labelDetails = choice.text ~= choice.name and { description = choice.text } or nil,
        sortText = string.format("!%03d", i),
        textEdit = {
          newText = choice.name .. " ",
          range = {
            start = { line = row0, character = col0 - #opt_val },
            ["end"] = { line = row0, character = col0 },
          },
        },
      }
    end
    return items
  end

  local items = {}
  for i, opt in ipairs(cmd.options) do
    if not given[opt.name] and vim.startswith(opt.name, word) then
      items[#items + 1] = {
        label = opt.name .. ":",
        filterText = opt.name .. ":",
        kind = get_kinds().Reference,
        labelDetails = opt.description and { description = opt.description } or nil,
        sortText = string.format("!%03d", i),
        textEdit = {
          newText = opt.name .. ":",
          range = {
            start = { line = row0, character = col0 - #word },
            ["end"] = { line = row0, character = col0 },
          },
        },
      }
    end
  end
  return #items > 0 and items or nil
end

---@param cwd string
---@param query string
---@param cb fun(entries: huddle.FileEntry[], truncated: boolean, filtered: boolean)
---@return fun()?
function M.list_files_async(cwd, query, cb)
  local norm_cwd = normalize_path(cwd or vim.fn.getcwd())
  local ccfg = config.options.completion or {}
  local max_files = ccfg.max_files or 5000
  local include_hidden = ccfg.include_hidden == true
  local cached = file_cache[norm_cwd]

  if cached and (now_ms() - cached.fetched_at_ms) < cache_ttl_ms() then
    if not cached.truncated or query == "" then
      cb(cached.files, cached.truncated, false)
      return nil
    end
  end

  local cancelled, proc = false, nil
  local request = {}
  local function search(use_query, limit)
    limit = limit or max_files + 1
    local cmd, include_dirs = build_file_cmd(norm_cwd, use_query, limit, include_hidden)
    local git = cmd and cmd[1] == "git"
    local hide_dotfiles = git and not include_hidden
    if use_query == "" then
      pending_files[norm_cwd] = request
    end

    local function deliver(entries, truncated, lines)
      local filtered = use_query ~= ""
      if not filtered then
        if pending_files[norm_cwd] == request then
          pending_files[norm_cwd] = nil
          file_cache[norm_cwd] = { files = entries, truncated = truncated, fetched_at_ms = now_ms() }
        end
        if truncated and query ~= "" then
          -- A pasted query may be the first request. Reuse the full rg/git output.
          if lines and include_dirs then
            entries, truncated = parse_file_lines(lines, max_files, true, query, hide_dotfiles)
          elseif lines then
            return search(query)
          else
            entries, truncated = scan_files_lua(norm_cwd, max_files, include_hidden, query)
          end
          filtered = true
        end
      end
      cb(entries, truncated, filtered)
    end

    local function fallback()
      deliver(scan_files_lua(norm_cwd, max_files, include_hidden, use_query))
    end
    if not cmd then
      return fallback()
    end

    local ok, obj = pcall(vim.system, cmd, { cwd = norm_cwd, text = not git }, function(res)
      if cancelled then return end
      vim.schedule(function()
        if cancelled then return end
        if res.code ~= 0 or type(res.stdout) ~= "string" then
          return fallback()
        end
        local lines = vim.split(res.stdout, git and "\0" or "\n", { plain = true, trimempty = true })
        local filter = (include_dirs or use_query:sub(-1) == "/") and use_query or ""
        local entries, truncated = parse_file_lines(lines, max_files, include_dirs, filter, hide_dotfiles)
        -- fd matches names before appending "/" to directories. Regular files
        -- ending like the requested directory can exhaust its candidate limit.
        if not include_dirs and filter ~= "" and not truncated and #lines >= limit then
          return search(use_query, limit * 2)
        end
        deliver(entries, truncated, lines)
      end)
    end)
    if not ok then
      return fallback()
    end
    proc = obj
  end

  search(cached and cached.truncated and query or "")
  if not proc then return end
  return function()
    if cancelled then return end
    cancelled = true
    if pending_files[norm_cwd] == request then
      pending_files[norm_cwd] = nil
    end
    pcall(function() proc:kill(15) end)
  end
end

---@param session huddle.Session
---@param line string
---@param row0 integer
---@param col0 integer
---@param callback fun(response: { is_incomplete_forward: boolean, is_incomplete_backward: boolean, items: table[] })
---@param around? { above: string[], below: string[] } the other lines of the prompt
---@return fun()?
function M.get_completions(session, line, row0, col0, callback, around)
  local group = session and (session.is_group and session or session.group)
  -- The log of an agent has the commands of that agent, not those of the channel.
  local home = group == session and group or nil
  local channels = home and build_channel_items(group, line, row0, col0, around)
  if channels then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = channels })
    return nil
  end
  local bot_cmd = home and build_bot_command_items(line, row0, col0, around)
  if bot_cmd then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = bot_cmd })
    return nil
  end
  local add = home and build_add_items(line, row0, col0)
  if add then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = add })
    return nil
  end
  if home and complete_add_options(group, line, row0, col0, function(items)
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = items })
  end) then
    return nil
  end
  local cancel = home and build_cancel_items(group, line, row0, col0, around)
  if cancel then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = cancel })
    return nil
  end
  local after = group and M.parse_after(line, col0, require("huddle.group").names_by_length(group:topic_names()))
  if after then
    callback({
      is_incomplete_forward = false,
      is_incomplete_backward = false,
      items = build_after_items(group, session.group_name, after, line, row0, col0, around),
    })
    return nil
  end
  local refs = group and build_ref_items(group, line, row0, col0, home)
  if refs then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = refs })
    return nil
  end
  local adapter = session and (session.adapter or session.provider_name) or nil
  local trigger = M.parse_trigger(line, col0, adapter)
  if not trigger then
    callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
    return nil
  end

  if trigger.kind == "command" then
    local entries = M.get_command_entries(session)
    local items = build_command_or_skill_items(entries, trigger, row0, col0)
    local incomplete = (session.state == "starting")
    callback({
      is_incomplete_forward = incomplete,
      is_incomplete_backward = false,
      items = items,
    })
    return nil
  elseif trigger.kind == "skill" then
    local entries = M.get_skill_entries(session)
    local items = build_command_or_skill_items(entries, trigger, row0, col0)
    local incomplete = (adapter == "codex" and not session.skills_loaded and session.state == "starting")
    callback({
      is_incomplete_forward = incomplete,
      is_incomplete_backward = false,
      items = items,
    })
    return nil
  elseif trigger.kind == "file" then
    local cwd = session.cwd or vim.fn.getcwd()
    local done = false
    return M.list_files_async(cwd, trigger.query, function(entries, truncated, filtered)
      if done then
        return
      end
      done = true
      local items = build_file_items(entries, cwd, trigger, row0, col0)
      if session.is_group then
        vim.list_extend(items, build_mention_items(session, trigger, row0, col0))
      end
      callback({
        is_incomplete_forward = truncated,
        is_incomplete_backward = truncated or filtered,
        items = items,
      })
    end)
  end

  callback({ is_incomplete_forward = false, is_incomplete_backward = false, items = {} })
  return nil
end

return M
