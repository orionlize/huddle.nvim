local config = require("huddle.config")
local drivers = require("huddle.drivers")
local providers = require("huddle.providers")
local skills = require("huddle.skills")
local state = require("huddle.state")
local util = require("huddle.util")
local view_mod = require("huddle.view")
local windows = require("huddle.windows")

local M = {}

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---@type { token: integer, provider: string, started_ns: integer, stop_indicator: fun(), cancel?: fun() }?
local active_resume = nil
local resume_seq = 0
---@type (fun(choice?: any))?
local pending_choice = nil

-- A picker can outlive its listing request. Settle it once, including when
-- another resume command supersedes it before the UI returns a choice.
local function pick_resume(items, opts, on_choice)
  local function choose(choice)
    if pending_choice == choose then
      pending_choice = nil
      on_choice(choice)
    end
  end
  pending_choice = choose
  local ok, err = pcall(vim.ui.select, items, opts, choose)
  if not ok then
    choose(nil)
    util.notify("failed to open session picker: " .. tostring(err), vim.log.levels.ERROR)
  end
end

---@param warm_client? table
local function discard_warm_client(warm_client)
  if warm_client and type(warm_client.discard) == "function" then
    pcall(function()
      warm_client:discard()
    end)
  end
end

local function cancel_active_resume()
  local cur = active_resume
  if not cur then
    return
  end
  active_resume = nil
  if cur.stop_indicator then
    pcall(cur.stop_indicator)
  end
  if type(cur.cancel) == "function" then
    pcall(cur.cancel)
  end
end

---@param provider_name string
---@return fun() stop
local function start_loading_indicator(provider_name)
  util.notify("loading sessions from " .. provider_name .. "...", vim.log.levels.INFO)

  local closed = false
  local timer = nil
  local win = nil
  local buf = nil
  local frame_idx = 0
  local start_ns = vim.uv.hrtime()

  local function stop()
    if closed then
      return
    end
    closed = true
    if timer then
      local t = timer
      timer = nil
      pcall(function()
        t:stop()
        t:close()
      end)
    end
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    win = nil
    if buf and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    buf = nil
  end

  if #vim.api.nvim_list_uis() > 0 then
    timer = vim.uv.new_timer()
    if timer then
      timer:start(120, 120, function()
        vim.schedule(function()
          if closed then
            return
          end
          frame_idx = (frame_idx % #SPINNER_FRAMES) + 1
          local elapsed = (vim.uv.hrtime() - start_ns) / 1e9
          local text
          if elapsed >= 0.4 then
            text = string.format(" %s Loading %s sessions... (%.1fs) ", SPINNER_FRAMES[frame_idx], provider_name, elapsed)
          else
            text = string.format(" %s Loading %s sessions... ", SPINNER_FRAMES[frame_idx], provider_name)
          end
          local width = math.min(math.max(vim.fn.strdisplaywidth(text), 12), math.max(12, vim.o.columns - 4))
          local col = math.max(0, vim.o.columns - width - 2)

          if not buf or not vim.api.nvim_buf_is_valid(buf) then
            buf = vim.api.nvim_create_buf(false, true)
            vim.bo[buf].bufhidden = "wipe"
            vim.bo[buf].swapfile = false
          end
          pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, { text })

          local win_cfg = {
            relative = "editor",
            row = 1,
            col = col,
            width = width,
            height = 1,
            style = "minimal",
            border = "rounded",
            focusable = false,
            noautocmd = true,
            zindex = 200,
          }
          if win and vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_set_config, win, win_cfg)
          else
            local ok, opened = pcall(vim.api.nvim_open_win, buf, false, win_cfg)
            if ok and opened then
              win = opened
            end
          end
        end)
      end)
    end
  end

  return stop
end

local function complete_providers(lead)
  local matches = {}
  for _, name in ipairs(config.selected_providers()) do
    if name:sub(1, #lead) == lead then
      matches[#matches + 1] = name
    end
  end
  return matches
end

---@param provider_name string
---@param cwd string
---@param session_id string
---@param target_buf? integer
---@param warm_client? table
local function open_resumed(provider_name, cwd, session_id, target_buf, warm_client)
  local opts = {
    provider = provider_name,
    cwd = cwd,
    load_session_id = session_id,
    warm_client = warm_client,
  }
  if target_buf and vim.api.nvim_buf_is_valid(target_buf) then
    opts.buf = target_buf
  end
  view_mod.open(opts)
end

---@param provider_name? string
---@param session_id? string
---@param target_buf? integer
local function resume_with_provider(provider_name, session_id, target_buf)
  local name, provider_cfg = config.get_provider(provider_name)
  if not provider_cfg then
    util.notify("unknown provider: " .. tostring(name), vim.log.levels.ERROR)
    return
  end

  local resolved, resolve_err = providers.resolve(name, provider_cfg)
  if not resolved then
    util.notify(resolve_err or ("failed to resolve provider: " .. tostring(name)), vim.log.levels.ERROR)
    return
  end

  local cwd = resolved.cwd or vim.fn.getcwd()
  if session_id and session_id ~= "" then
    cancel_active_resume()
    open_resumed(name, cwd, session_id, target_buf)
    return
  end

  if active_resume then
    if active_resume.provider == name then
      local elapsed = (vim.uv.hrtime() - active_resume.started_ns) / 1e9
      util.notify(string.format("still loading sessions from %s (%.1fs)...", name, elapsed), vim.log.levels.INFO)
      return
    end
    cancel_active_resume()
  end

  local driver_mod = drivers.get(resolved.adapter)
  local live_view = view_mod.find_running(name, target_buf)
  if not live_view and (not driver_mod or type(driver_mod.list_sessions) ~= "function") then
    util.notify("provider '" .. name .. "' does not support session listing", vim.log.levels.WARN)
    return
  end

  resume_seq = resume_seq + 1
  local token = resume_seq
  local stop_indicator = start_loading_indicator(name)
  active_resume = {
    token = token,
    provider = name,
    started_ns = vim.uv.hrtime(),
    stop_indicator = stop_indicator,
    cancel = nil,
  }

  local function on_sessions(list_err, sessions, meta)
    local warm_client = type(meta) == "table" and meta.warm_client or nil
    if not active_resume or active_resume.token ~= token then
      discard_warm_client(warm_client)
      return
    end
    active_resume = nil
    stop_indicator()

    if list_err then
      discard_warm_client(warm_client)
      util.notify(tostring(list_err.message or list_err), vim.log.levels.WARN)
      return
    end
    if type(sessions) ~= "table" or #sessions == 0 then
      discard_warm_client(warm_client)
      util.notify("no saved sessions found for " .. cwd, vim.log.levels.INFO)
      return
    end

    pick_resume(sessions, {
      prompt = "Resume " .. name .. " session",
      format_item = function(item)
        local title = item.title or item.session_id or "session"
        local updated = item.updated_at and (" (" .. tostring(item.updated_at) .. ")") or ""
        return tostring(title) .. updated
      end,
    }, function(choice)
      if choice and choice.session_id then
        local target_cwd = choice.cwd or cwd
        local pass_warm = nil
        if warm_client then
          if warm_client.cwd == target_cwd then
            pass_warm = warm_client
          else
            discard_warm_client(warm_client)
          end
          warm_client = nil
        end
        open_resumed(name, target_cwd, choice.session_id, target_buf, pass_warm)
      elseif warm_client then
        discard_warm_client(warm_client)
        warm_client = nil
      end
    end)
  end

  local function start_cold_list()
    if not driver_mod or type(driver_mod.list_sessions) ~= "function" then
      on_sessions({ message = "provider '" .. name .. "' does not support session listing" }, nil)
      return
    end
    local cancel_fn = driver_mod.list_sessions(resolved, cwd, on_sessions, { keep_client = true })
    if active_resume and active_resume.token == token and type(cancel_fn) == "function" then
      active_resume.cancel = cancel_fn
    end
  end

  if live_view then
    local driver = live_view.session.driver
    local settled = false
    driver:list_sessions(cwd, function(live_err, sessions)
      if settled or not active_resume or active_resume.token ~= token then
        return
      end
      settled = true
      if live_err and not driver:is_running() then
        start_cold_list()
        return
      end
      on_sessions(live_err, sessions)
    end)
  else
    start_cold_list()
  end
end

---@param provider_name? string
---@param session_id? string
local function resume_session(provider_name, session_id)
  if pending_choice then
    pending_choice(nil)
  end
  local target_buf = vim.api.nvim_get_current_buf()
  local cur_view = view_mod.get(target_buf)
  if cur_view and (cur_view.session.is_group or cur_view.session.group) then
    -- Never replace a channel, or the log of one of its agents, with a resumed session.
    cur_view, target_buf = nil, nil
  elseif windows.pane() then
    -- The log of an earlier run is a chat of its own, and stays in its split too.
    cur_view, target_buf = nil, nil
  end

  if session_id and session_id ~= "" then
    if provider_name and provider_name ~= "" then
      resume_with_provider(provider_name, session_id, target_buf)
    elseif cur_view then
      resume_with_provider(cur_view.session.provider_name, session_id, target_buf)
    else
      resume_with_provider(nil, session_id, target_buf)
    end
    return
  end

  if active_resume then
    local requested = (provider_name and provider_name ~= "") and provider_name or (cur_view and cur_view.session.provider_name or nil)
    if not requested or requested == active_resume.provider then
      local elapsed = (vim.uv.hrtime() - active_resume.started_ns) / 1e9
      util.notify(string.format("still loading sessions from %s (%.1fs)...", active_resume.provider, elapsed), vim.log.levels.INFO)
      return
    end
    cancel_active_resume()
  end

  if provider_name and provider_name ~= "" then
    resume_with_provider(provider_name, session_id, target_buf)
    return
  end

  if cur_view then
    resume_with_provider(cur_view.session.provider_name, session_id, target_buf)
    return
  end

  local names = config.selected_providers()
  if #names == 0 then
    util.notify("no providers configured", vim.log.levels.ERROR)
    return
  end

  pick_resume(names, {
    prompt = "Select provider to resume",
  }, function(choice)
    if choice and choice ~= "" then
      resume_with_provider(choice, session_id, target_buf)
    end
  end)
end

---@param opts table
local function insert_ref(opts)
  local view = view_mod.current_or_last()
  if not view then
    util.notify("no active huddle buffer", vim.log.levels.WARN)
    return
  end
  local path = vim.api.nvim_buf_get_name(0)
  if path == "" or vim.bo.buftype ~= "" then
    util.notify("current buffer has no file path", vim.log.levels.WARN)
    return
  end
  local rel = vim.fn.fnamemodify(path, ":.")
  local ref = "@" .. rel
  if opts.range and opts.range > 0 then
    ref = string.format("@%s:L%d-L%d", rel, opts.line1, opts.line2)
  end
  view:append_prompt_text(ref)
  util.notify("inserted reference " .. ref, vim.log.levels.INFO)
end

---@return string? working directory of the current chat or the sidebar, if the cursor is in one
local function chat_cwd()
  if windows.pane() == "sidebar" then
    return vim.w.huddle_cwd
  end
  local view = view_mod.get(vim.api.nvim_get_current_buf())
  return view and view.session.cwd or nil
end

---@param action string
---@param raw_args string[]
local function run_skill_action(action, raw_args)
  local fn = action == "install" and skills.install
    or action == "uninstall" and skills.uninstall
    or action == "status" and skills.status
  if not fn then
    util.notify("unknown skill action '" .. tostring(action) .. "'; use install, uninstall, or status", vim.log.levels.WARN)
    return
  end

  local opts = { scope = "user", cwd = chat_cwd() or vim.fn.getcwd(), adapters = {} }
  for _, arg in ipairs(raw_args) do
    if arg == "project" or arg == "--project" then
      opts.scope = "project"
    elseif arg == "user" or arg == "--user" then
      opts.scope = "user"
    elseif (arg == "force" or arg == "--force") and action == "install" then
      opts.force = true
    else
      local _, err = skills.resolve_adapter(arg)
      if err then
        util.notify(err, vim.log.levels.WARN)
        return
      end
      opts.adapters[#opts.adapters + 1] = arg
    end
  end
  if #opts.adapters == 0 then
    opts.adapters = nil
  end

  local results, err = fn(opts)
  if not results then
    util.notify(err or "skill action failed", vim.log.levels.ERROR)
    return
  end
  local text, level = skills.format_results(results)
  util.notify(text, level)
end

---@param args string[]
local function handle_skill(args)
  if #args == 0 then
    local choices = {
      { label = "Install bundled skills for agents (user)", action = "install", args = {} },
      { label = "Install bundled skills for current project", action = "install", args = { "project" } },
      { label = "Show bundled skills status", action = "status", args = {} },
      { label = "Uninstall bundled skills (user)", action = "uninstall", args = {} },
      { label = "Uninstall bundled skills (project)", action = "uninstall", args = { "project" } },
    }
    vim.ui.select(choices, {
      prompt = "Huddle bundled skills",
      format_item = function(item)
        return item.label
      end,
    }, function(choice)
      if choice then
        run_skill_action(choice.action, choice.args)
      end
    end)
    return
  end
  run_skill_action(args[1], vim.list_slice(args, 2))
end

---@param lead string
---@param args string[]
---@return string[]
local function complete_skill(lead, args)
  if #args == 1 then
    return vim.tbl_filter(function(name)
      return vim.startswith(name, lead)
    end, { "install", "status", "uninstall" })
  end
  local action = args[2]
  if action ~= "install" and action ~= "uninstall" and action ~= "status" then
    return {}
  end
  local used = {}
  for i = 3, #args do
    used[args[i]] = true
  end
  local candidates = { "project" }
  if action == "install" then
    candidates[#candidates + 1] = "force"
  end
  local seen = { project = true, force = true }
  for _, name in ipairs(vim.list_extend(vim.list_slice(config.provider_names()), { "agy", "claude", "codex" })) do
    if not seen[name] then
      seen[name] = true
      candidates[#candidates + 1] = name
    end
  end
  return vim.tbl_filter(function(name)
    return not used[name] and vim.startswith(name, lead)
  end, candidates)
end

---@param selected string[] at least one
local function save_providers(selected)
  state.set_disabled_providers(vim.tbl_filter(function(name)
    return not vim.list_contains(selected, name)
  end, config.provider_names()))
  local text = "selected providers: " .. table.concat(config.selected_providers(), ", ")
  local default = config.get_provider()
  if config.is_usable(default) then
    util.notify(text .. "; new chats use " .. default, vim.log.levels.INFO)
  else
    util.notify(text .. "; none of them can be started (see :checkhealth huddle)", vim.log.levels.WARN)
  end
end

---`vim.ui.select` takes one choice, so it is opened again after each until the user saves. Closing it changes nothing.
---@param selected table<string, boolean>
local function pick_providers(selected)
  local names = config.provider_names()
  local items = vim.list_extend({ false }, names) -- false: save
  vim.ui.select(items, {
    prompt = "Huddle providers (choose one to switch it on or off)",
    format_item = function(name)
      if not name then
        return "Save"
      end
      local installed = providers.resolve(name, config.options.providers[name]) ~= nil
      return string.format("[%s] %s%s", selected[name] and "x" or " ", name, installed and "" or " (cannot be started)")
    end,
  }, function(name, index)
    if name then
      selected[name] = not selected[name]
    elseif not index then
      return
    else
      local chosen = vim.tbl_filter(function(n)
        return selected[n]
      end, names)
      if #chosen > 0 then
        save_providers(chosen)
        return
      end
      util.notify("select at least one provider", vim.log.levels.WARN)
    end
    -- After the picker has closed.
    vim.schedule(function()
      pick_providers(selected)
    end)
  end)
end

---@param args string[] the providers to select; none to choose them in a picker
local function select_providers(args)
  local names = config.provider_names()
  if #names == 0 then
    util.notify("no providers configured", vim.log.levels.ERROR)
    return
  end
  for _, name in ipairs(args) do
    if not vim.list_contains(names, name) then
      util.notify(string.format("unknown provider: %s; choose from %s", name, table.concat(names, ", ")), vim.log.levels.ERROR)
      return
    end
  end
  if #args > 0 then
    save_providers(args)
    return
  end
  local selected = {}
  for _, name in ipairs(config.selected_providers()) do
    selected[name] = true
  end
  pick_providers(selected)
end

---@param lead string
---@return string[]
local function complete_channels(lead)
  local matches = {}
  for _, channel in ipairs(view_mod.channels(chat_cwd())) do
    if vim.startswith(channel.name, lead) then
      matches[#matches + 1] = channel.name
    end
  end
  return matches
end

---@type table<string, { run: fun(args: string[], opts: table), complete?: fun(lead: string, args: string[]): string[] }>
local SUBCOMMANDS = {
  channel = {
    run = function(args)
      if #args == 0 then
        view_mod.select_channel(chat_cwd())
      else
        view_mod.open_channel({ cwd = chat_cwd(), channel = table.concat(args, " ") })
      end
    end,
    complete = function(lead, args)
      return #args == 1 and complete_channels(lead) or {}
    end,
  },
  sidebar = {
    run = function()
      require("huddle.channel_sidebar").toggle(chat_cwd())
    end,
  },
  chat = {
    run = function(args)
      view_mod.open({ provider = args[1] })
    end,
    complete = function(lead, args)
      return #args == 1 and complete_providers(lead) or {}
    end,
  },
  resume = {
    run = function(args)
      resume_session(args[1], args[2])
    end,
    complete = function(lead, args)
      return #args == 1 and complete_providers(lead) or {}
    end,
  },
  provider = {
    run = select_providers,
    complete = function(lead, args)
      return vim.tbl_filter(function(name)
        return vim.startswith(name, lead) and not vim.list_contains(vim.list_slice(args, 2), name)
      end, config.provider_names())
    end,
  },
  next = {
    run = function()
      view_mod.goto_waiting(chat_cwd())
    end,
  },
  ref = {
    run = function(_, opts)
      insert_ref(opts)
    end,
  },
  log = {
    run = function()
      local path = config.options.log_file
      if not path or path == "" then
        util.notify("debug logging is disabled (set config.log_file in setup())", vim.log.levels.INFO)
        return
      end
      windows.enter_main()
      vim.cmd.edit(vim.fn.fnameescape(path))
    end,
  },
  skill = {
    run = function(args)
      handle_skill(args)
    end,
    complete = complete_skill,
  },
}

---The arguments of the `:Huddle` that a command line ends with. Modifiers, a range, or other commands can come before it,
---and the name can also be in those: `:edit Huddle | vert Huddle`, `:filter /Huddle / Huddle`.
---@param text string
---@return string[]
local function args_of(text)
  local ok, parsed = pcall(vim.api.nvim_parse_cmd, text, {})
  while not ok do
    -- A mark that is not set is an error. Any other line does as well here.
    local line, count = text:gsub("^([^'|/?]*)'.", "%1.", 1)
    if count == 0 then
      break
    end
    text = line
    ok, parsed = pcall(vim.api.nvim_parse_cmd, text, {})
  end
  if ok and parsed.cmd == "Huddle" then
    return parsed.args
  elseif ok and parsed.nextcmd ~= "" then
    return args_of(parsed.nextcmd)
  end
  -- Some commands take the rest of the line, such as `:bufdo` and `:global`. A name without a subcommand after it is
  -- something else, such as a part of a pattern.
  for at in text:gmatch("%f[%a]Hu?d?d?l?e?%s+()") do
    local args = vim.split(text:sub(at), "%s+", { trimempty = true })
    if #args == 0 or SUBCOMMANDS[args[1]] then
      return args
    end
  end
  -- An unknown subcommand: without any, all would be offered.
  return { "" }
end

---@param lead string
---@param cmdline string
---@param pos integer
---@return string[]
local function complete(lead, cmdline, pos)
  local args = args_of(cmdline:sub(1, pos - #lead))
  if #args >= 1 then
    local sub = SUBCOMMANDS[args[1]]
    return sub and sub.complete and sub.complete(lead, args) or {}
  end
  local names = vim.tbl_keys(SUBCOMMANDS)
  table.sort(names)
  return vim.tbl_filter(function(name)
    return vim.startswith(name, lead)
  end, names)
end

function M.register()
  vim.api.nvim_create_user_command("Huddle", function(opts)
    if #opts.fargs == 0 then
      view_mod.select_channel(chat_cwd())
      return
    end
    local sub = SUBCOMMANDS[opts.fargs[1]]
    if sub then
      sub.run(vim.list_slice(opts.fargs, 2), opts)
    else
      local names = vim.tbl_keys(SUBCOMMANDS)
      table.sort(names)
      util.notify(
        "unknown subcommand '" .. tostring(opts.fargs[1]) .. "'; use " .. table.concat(names, ", "),
        vim.log.levels.WARN
      )
    end
  end, {
    nargs = "*",
    range = true,
    complete = complete,
    desc = "Choose a channel (:Huddle), or run channel, sidebar, chat, resume, provider, next, ref, log, or skill",
  })
end

M.resume = resume_session

return M
