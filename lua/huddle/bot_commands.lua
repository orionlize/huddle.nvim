---Declarative slash commands for channels: those of `commands` (`/review`, `/fix`, ...), and one for each other workflow
---(`/feature`, `/bugfix`, ...).
local config = require("huddle.config")
local group_mod = require("huddle.group")
local providers = require("huddle.providers")
local util = require("huddle.util")
local workflows = require("huddle.workflows")

local M = {}

local RESERVED_EXTRA = {
  model = true,
  models = true,
  effort = true,
  mode = true,
  permissions = true,
}

---@param name any
---@return boolean
function M.is_command_name(name)
  return type(name) == "string" and name:match("^%l[%l%d_-]*$") ~= nil
end

---@param name string
---@return boolean
function M.is_reserved(name)
  name = name:lower()
  if group_mod.is_command(name) or RESERVED_EXTRA[name] then
    return true
  end
  return require("huddle.channel_commands").REPLACED[name] ~= nil
end

---@return string[]
function M.names()
  return config.command_names()
end

---@param value any
---@return any nil if value == false
local function field(value)
  return value ~= false and value or nil
end

---@class huddle.NormalizedChoice
---@field name string
---@field text string

---@class huddle.NormalizedCommandOption
---@field name string
---@field description? string
---@field choices? huddle.NormalizedChoice[]
---@field choice_map? table<string, string>
---@field default? string
---@field required boolean

---@class huddle.NormalizedCommand
---@field name string
---@field description? string
---@field workflow? string
---@field agent? string
---@field provider? string
---@field role? string
---@field model? string
---@field effort? string
---@field answer boolean
---@field options huddle.NormalizedCommandOption[]
---@field option_by_name table<string, huddle.NormalizedCommandOption>
---@field input? { description?: string, default?: string, required: boolean }
---@field prompt string

---@param name string
---@return huddle.NormalizedCommand? cmd, string? err
function M.get(name)
  local source = config.command_source(name)
  if not source then
    return nil, string.format("there is no command /%s", tostring(name))
  end
  local raw
  if source == "command" then
    raw = config.options.commands[name]
  else
    if not M.is_command_name(name) or M.is_reserved(name) then
      return nil, string.format(
        "the workflow %s cannot be run as /%s: %s; rename it, or add a command for it under commands",
        name,
        name,
        M.is_command_name(name) and "that is a reserved built-in command name" or "a command has lowercase letters, digits, - and _"
      )
    end
    local workflow, wf_err = workflows.get(name)
    if not workflow then
      return nil, wf_err
    end
    raw = {
      description = type(workflow.description) == "string" and workflow.description or nil,
      workflow = name,
      input = { description = "What to do", required = true },
      prompt = "{input}",
    }
  end
  if not M.is_command_name(name) then
    return nil, string.format("the command /%s has an invalid name; use lowercase letters, digits, - and _", tostring(name))
  end
  if M.is_reserved(name) then
    return nil, string.format("the command /%s uses a reserved built-in command name", name)
  end

  local workflow = field(raw.workflow)
  local agent = field(raw.agent)
  if workflow ~= nil and agent ~= nil then
    return nil, string.format("the command /%s cannot set both workflow and agent (set workflow = false or agent = false to clear an inherited one)", name)
  elseif workflow == nil and agent == nil then
    return nil, string.format("the command /%s must set either workflow or agent", name)
  end

  local provider = field(raw.provider)
  local role = field(raw.role)
  local model = field(raw.model)
  local effort = field(raw.effort)

  if workflow ~= nil then
    if type(workflow) ~= "string" or workflow == "" then
      return nil, string.format("the command /%s has an invalid workflow", name)
    end
    local _, wf_err = workflows.get(workflow)
    if wf_err then
      return nil, string.format("the command /%s cannot use workflow %s: %s", name, workflow, wf_err)
    end
    if provider ~= nil or role ~= nil or model ~= nil or effort ~= nil then
      return nil, string.format("the command /%s uses a workflow, so it cannot set provider, role, model, or effort", name)
    end
  else
    if type(agent) ~= "string" or agent == "" then
      return nil, string.format("the command /%s has an invalid agent", name)
    end
    local bot_err = group_mod.check_bot_name(agent)
    if bot_err then
      return nil, string.format("the command /%s has an invalid agent: %s", name, bot_err)
    end
    if provider ~= nil then
      if type(provider) ~= "string" or type((config.options.providers or {})[provider]) ~= "table" then
        return nil, string.format("the command /%s has the unknown provider %s", name, tostring(provider))
      end
    end
    for _, key in ipairs({ "role", "model", "effort" }) do
      local value = field(raw[key])
      if value ~= nil then
        local opt_err = group_mod.check_option(key, value)
        if opt_err then
          return nil, string.format("the command /%s has an invalid %s: %s", name, key, opt_err)
        end
      end
    end
    if effort ~= nil then
      effort = effort:lower()
    end
  end

  if type(raw.prompt) ~= "string" or vim.trim(raw.prompt) == "" then
    return nil, string.format("the command /%s has no prompt", name)
  end
  if raw.description ~= nil and raw.description ~= false and type(raw.description) ~= "string" then
    return nil, string.format("the command /%s has a description that is not a string", name)
  end
  if raw.answer ~= nil and type(raw.answer) ~= "boolean" then
    return nil, string.format("the command /%s has an answer that is not a boolean", name)
  end

  local options, option_by_name = {}, {}
  local raw_options = field(raw.options)
  if raw_options ~= nil then
    if type(raw_options) ~= "table" then
      return nil, string.format("the command /%s has options that are not a list", name)
    end
    for i, opt in ipairs(raw_options) do
      if type(opt) ~= "table" or not M.is_command_name(opt.name) then
        return nil, string.format("the command /%s option %d has an invalid name", name, i)
      elseif opt.name == "input" or opt.name == "after" then
        return nil, string.format("the command /%s cannot name an option %s", name, opt.name)
      elseif option_by_name[opt.name] then
        return nil, string.format("the command /%s defines option %s more than once", name, opt.name)
      end
      local norm_choices, choice_map = nil, nil
      if opt.choices ~= nil and opt.choices ~= false then
        if type(opt.choices) ~= "table" or #opt.choices == 0 then
          return nil, string.format("the command /%s option %s has invalid choices", name, opt.name)
        end
        norm_choices, choice_map = {}, {}
        for ci, item in ipairs(opt.choices) do
          local cname, ctext
          if type(item) == "string" then
            cname, ctext = item, item
          elseif type(item) == "table" and type(item[1]) == "string" and type(item[2]) == "string" then
            cname, ctext = item[1], item[2]
          else
            return nil, string.format("the command /%s option %s choice %d must be a string or { name, text }", name, opt.name, ci)
          end
          if cname == "" or cname:match("%s") then
            return nil, string.format("the command /%s option %s choice %q cannot be empty or contain whitespace", name, opt.name, cname)
          elseif choice_map[cname] then
            return nil, string.format("the command /%s option %s lists choice %s more than once", name, opt.name, cname)
          end
          choice_map[cname] = ctext
          norm_choices[#norm_choices + 1] = { name = cname, text = ctext }
        end
      end
      local default = field(opt.default)
      if default ~= nil then
        if type(default) ~= "string" or default == "" or default:match("%s") then
          return nil, string.format("the command /%s option %s has an invalid default", name, opt.name)
        elseif choice_map and not choice_map[default] then
          return nil, string.format("the command /%s option %s default %q is not in choices", name, opt.name, default)
        end
      end
      local norm = {
        name = opt.name,
        description = type(opt.description) == "string" and opt.description or nil,
        choices = norm_choices,
        choice_map = choice_map,
        default = default,
        required = opt.required == true,
      }
      options[#options + 1] = norm
      option_by_name[opt.name] = norm
    end
  end

  local norm_input = nil
  local raw_input = field(raw.input)
  if raw_input ~= nil then
    if type(raw_input) ~= "table" then
      return nil, string.format("the command /%s has an input that is not a table", name)
    end
    local def = field(raw_input.default)
    if def ~= nil and type(def) ~= "string" then
      return nil, string.format("the command /%s has an input default that is not a string", name)
    end
    norm_input = {
      description = type(raw_input.description) == "string" and raw_input.description or nil,
      default = def,
      required = raw_input.required == true,
    }
  end

  return {
    name = name,
    description = type(raw.description) == "string" and raw.description or nil,
    workflow = workflow,
    agent = agent,
    provider = provider,
    role = role,
    model = model,
    effort = effort,
    answer = raw.answer == true,
    options = options,
    option_by_name = option_by_name,
    input = norm_input,
    prompt = raw.prompt,
  }
end

---@return huddle.NormalizedCommand[]
function M.list_valid()
  local out = {}
  for _, name in ipairs(M.names()) do
    local cmd = M.get(name)
    if cmd then
      out[#out + 1] = cmd
    end
  end
  return out
end

---@param cmd huddle.NormalizedCommand
---@return string?
function M.argument_hint(cmd)
  local parts = {}
  if cmd.workflow then
    parts[1] = "[provider:agent]"
  end
  for _, opt in ipairs(cmd.options) do
    local val = opt.choices and table.concat(vim.tbl_map(function(c)
      return c.name
    end, opt.choices), "|") or "value"
    local token = opt.name .. ":" .. val
    parts[#parts + 1] = opt.required and token or ("[" .. token .. "]")
  end
  if cmd.answer then
    parts[#parts + 1] = "#r1"
    parts[#parts + 1] = "[note]"
  elseif cmd.input then
    local label = "input"
    parts[#parts + 1] = cmd.input.required and label or ("[" .. label .. "]")
  end
  return #parts > 0 and table.concat(parts, " ") or nil
end

---@class huddle.ParsedBotCommand
---@field cmd huddle.NormalizedCommand
---@field values table<string, string>
---@field explicit table<string, string>
---@field chosen string[] such as `codex:reviewer`, the providers of agents of the workflow for this run
---@field input string
---@field missing ({ kind: "option", option: huddle.NormalizedCommandOption }|{ kind: "input", input: { description?: string, default?: string, required: boolean } })[]

---@param name string
---@param rest string
---@return huddle.ParsedBotCommand? parsed, string? err
function M.parse(name, rest)
  local cmd, err = M.get(name)
  if not cmd then
    return nil, err
  end
  rest = vim.trim(rest or "")
  local explicit, chosen = {}, {}
  local pos = 1
  while pos <= #rest do
    local ws_end = rest:match("^%s*()", pos)
    pos = ws_end
    if pos > #rest then
      break
    end
    local token, next_pos = rest:match("^(%S+)()", pos)
    if not token then
      break
    end
    local key, val = token:match("^([%l][%l%d_-]*):(.*)$")
    if not key then
      key, val = token:match("^([%l][%l%d_-]*)：(.*)$")
    end
    local opt = key and cmd.option_by_name[key] or nil
    if not opt then
      if not cmd.workflow or not workflows.parse_provider(cmd.workflow, token) then
        break
      end
      chosen[#chosen + 1] = token
    elseif explicit[key] ~= nil then
      return nil, string.format("/%s option %s: is given more than once", name, key)
    elseif val == "" then
      return nil, string.format("/%s option %s: needs a value right after the colon", name, key)
    elseif opt.choice_map and not opt.choice_map[val] then
      local valid = vim.tbl_map(function(c)
        return c.name
      end, opt.choices)
      return nil, string.format("/%s option %s: unknown value %q; choose from %s", name, key, val, table.concat(valid, ", "))
    end
    if opt then
      explicit[key] = val
    end
    pos = next_pos
  end

  local input = vim.trim(rest:sub(pos))
  local values = {}
  local missing = {}
  for _, opt in ipairs(cmd.options) do
    local val = explicit[opt.name] or opt.default
    if val ~= nil then
      values[opt.name] = val
    elseif opt.required then
      missing[#missing + 1] = { kind = "option", option = opt }
    end
  end
  if cmd.input and cmd.input.required and input == "" then
    missing[#missing + 1] = { kind = "input", input = cmd.input }
  end

  return {
    cmd = cmd,
    values = values,
    explicit = explicit,
    chosen = chosen,
    input = input,
    missing = missing,
  }
end

---@param cmd huddle.NormalizedCommand
---@param values table<string, string>
---@param explicit table<string, string>
---@param input string
---@return string
function M.render(cmd, values, explicit, input)
  local effective_input = input
  if effective_input == "" and next(explicit) == nil and cmd.input and cmd.input.default then
    effective_input = cmd.input.default
  end
  local has_input_placeholder = false
  local rendered = cmd.prompt:gsub("{(%l[%l%d_-]*)}", function(key)
    if key == "input" then
      has_input_placeholder = true
      return effective_input
    end
    local opt = cmd.option_by_name[key]
    if not opt then
      return "{" .. key .. "}"
    end
    local val = values[key]
    if not val then
      return ""
    end
    return (opt.choice_map and opt.choice_map[val]) or val
  end)
  if not has_input_placeholder and effective_input ~= "" then
    rendered = rendered .. "\n" .. effective_input
  end
  return vim.trim(rendered)
end

---@param cmd huddle.NormalizedCommand
---@param explicit table<string, string>
---@param input string
---@param chosen? string[]
---@return string
function M.format_command(cmd, explicit, input, chosen)
  local parts = { "/" .. cmd.name }
  vim.list_extend(parts, chosen or {})
  for _, opt in ipairs(cmd.options) do
    if explicit[opt.name] ~= nil then
      parts[#parts + 1] = opt.name .. ":" .. explicit[opt.name]
    end
  end
  if vim.trim(input or "") ~= "" then
    parts[#parts + 1] = vim.trim(input)
  end
  return table.concat(parts, " ")
end

---@param home huddle.View
---@param cmd huddle.NormalizedCommand
---@param values table<string, string>
---@param explicit table<string, string>
---@param input string
---@param chosen string[]
---@return boolean, string? err
local function execute(home, cmd, values, explicit, input, chosen)
  local group = home.session
  if cmd.answer and #group_mod.parse_refs(input) == 0 then
    return false, string.format("/%s needs an answer reference, such as /%s #r1", cmd.name, cmd.name)
  end
  local prompt = M.render(cmd, values, explicit, input)
  if prompt == "" then
    return false, string.format("/%s produced an empty prompt", cmd.name)
  end
  for _, name in ipairs((group_mod.parse_mentions(prompt, group:topic_names()))) do
    if group:takes_only_replies(name) then
      return false, group:only_replies(name)
    end
  end
  local command_str = M.format_command(cmd, explicit, input, chosen)

  if cmd.workflow then
    local by_agent = {}
    for _, token in ipairs(chosen) do
      local provider, agent = workflows.parse_provider(cmd.workflow, token)
      if provider then
        by_agent[agent] = provider
      end
    end
    return workflows.start(group, cmd.workflow, prompt, by_agent, command_str)
  end

  local agent = cmd.agent
  local existing = group.topics[agent]
  local full_text, notice
  if existing then
    if type((config.options.providers or {})[existing.provider]) ~= "table" then
      return false, string.format("cannot call %s: its provider %s is not configured", agent, tostring(existing.provider))
    end
    local existing_role = existing.options and existing.options.role or nil
    if cmd.role and existing_role ~= cmd.role then
      return false, string.format(
        "/%s requires %s to have role:%s, but %s in this channel has %s",
        cmd.name,
        agent,
        cmd.role,
        agent,
        existing_role and ("role:" .. existing_role) or "no role"
      )
    end
    if cmd.provider and existing.provider ~= cmd.provider then
      return false, string.format("/%s requires %s to run on %s, but %s in this channel runs on %s", cmd.name, agent, cmd.provider, agent, existing.provider)
    end
    -- The user may have chosen another model for the agent on purpose, so this does not stop the command.
    local ignored = {}
    for _, key in ipairs({ "model", "effort" }) do
      local current = existing.options and existing.options[key] or nil
      if cmd[key] and current ~= cmd[key] then
        ignored[#ignored + 1] = string.format("%s:%s (it has %s)", key, cmd[key], current or "the default")
      end
    end
    if #ignored > 0 then
      notice = string.format("/%s uses %s as it is, without %s; these are only set when the command adds the agent", cmd.name, agent, table.concat(ignored, " and "))
    end
    full_text = "@" .. agent .. "\n" .. prompt
  else
    local provider, perr = cmd.provider, nil
    if provider then
      local resolved
      resolved, perr = providers.resolve(provider, config.options.providers[provider])
      if not resolved then
        return false, perr or ("cannot start provider: " .. provider)
      end
    else
      provider, perr = workflows.default_provider(agent, { role = cmd.role, model = cmd.model, effort = cmd.effort })
      if not provider then
        return false, perr
      end
    end
    local head = { "/add", provider .. ":" .. agent }
    if cmd.role then
      head[#head + 1] = "role:" .. cmd.role
    end
    if cmd.model then
      head[#head + 1] = "model:" .. cmd.model
    end
    if cmd.effort then
      head[#head + 1] = "effort:" .. cmd.effort
    end
    full_text = table.concat(head, " ") .. "\n" .. prompt
  end

  local names, _, _, _, invalid, add, unbound, steps, obsolete_new = group_mod.parse_mentions(full_text, group:topic_names())
  if obsolete_new then
    return false, ":new is no longer supported"
  elseif #invalid > 0 then
    return false, "unknown agent in after: " .. table.concat(invalid, ", ")
  elseif unbound then
    return false, "put after: behind the agent that has to wait"
  elseif add and (#add.invalid > 0 or add.bad_name or add.bad_option or add.twice) then
    return false, add.bad_name or add.bad_option or "cannot add other agents inside /" .. cmd.name
  elseif #names ~= 1 or names[1] ~= agent or #steps ~= 1 or steps[1].name ~= agent then
    return false, string.format("/%s targets only %s; remove other @mentions or /add lines", cmd.name, agent)
  end

  local ok, err = group:send_command_prompt(full_text, command_str)
  if ok and notice then
    group:add_notice("info", notice)
  end
  return ok, err
end

---@param home huddle.View
---@param name string
---@param rest string
---@param later fun(fn: fun())
---@return boolean ok, string? err
function M.invoke(home, name, rest, later)
  local parsed, err = M.parse(name, rest)
  if not parsed then
    return false, err
  end
  local cmd = parsed.cmd
  if cmd.answer and #group_mod.parse_refs(parsed.input) == 0 then
    return false, string.format("/%s needs an answer reference, such as /%s #r1", cmd.name, cmd.name)
  end
  if #parsed.missing == 0 then
    return execute(home, cmd, parsed.values, parsed.explicit, parsed.input, parsed.chosen)
  end

  local session = home.session
  local original = "/" .. name .. (vim.trim(rest or "") ~= "" and (" " .. vim.trim(rest)) or "")
  local values = vim.deepcopy(parsed.values)
  local explicit = vim.deepcopy(parsed.explicit)
  local input = parsed.input

  local function restore_prompt()
    if not home._closed and home.session == session and vim.trim(home:get_prompt_text()) == "" then
      home:_set_prompt(original)
      home:focus_prompt(false)
    end
  end

  local function ask(index)
    if home._closed or home.session ~= session then
      return
    end
    local item = parsed.missing[index]
    if not item then
      local ok, exec_err = execute(home, cmd, values, explicit, input, parsed.chosen)
      if not ok then
        util.notify(exec_err or ("failed to run /" .. cmd.name), vim.log.levels.WARN)
        restore_prompt()
      end
      return
    end
    if item.kind == "option" then
      local opt = item.option
      local title = string.format("/%s %s%s", cmd.name, opt.name, opt.description and (" — " .. opt.description) or "")
      if opt.choices then
        vim.ui.select(opt.choices, {
          prompt = title,
          format_item = function(choice)
            return choice.text ~= choice.name and (choice.name .. " — " .. choice.text) or choice.name
          end,
        }, function(choice)
          if home._closed or home.session ~= session then
            return
          end
          if not choice then
            restore_prompt()
            return
          end
          values[opt.name] = choice.name
          explicit[opt.name] = choice.name
          ask(index + 1)
        end)
      else
        vim.ui.input({ prompt = title .. ": " }, function(text)
          if home._closed or home.session ~= session then
            return
          end
          if text == nil then
            restore_prompt()
            return
          end
          text = vim.trim(text)
          if text == "" or text:match("%s") then
            util.notify(string.format("/%s option %s cannot be empty or contain whitespace", cmd.name, opt.name), vim.log.levels.WARN)
            restore_prompt()
            return
          end
          values[opt.name] = text
          explicit[opt.name] = text
          ask(index + 1)
        end)
      end
    else
      local desc = item.input.description or "input"
      vim.ui.input({ prompt = string.format("/%s — %s: ", cmd.name, desc) }, function(text)
        if home._closed or home.session ~= session then
          return
        end
        if text == nil or vim.trim(text) == "" then
          restore_prompt()
          return
        end
        input = vim.trim(text)
        ask(index + 1)
      end)
    end
  end

  later(function()
    ask(1)
  end)
  return true
end

return M
