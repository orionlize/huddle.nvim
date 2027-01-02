---Workflows of a channel (`/feature goal`): messages with their agents and `after:`, written once in the configuration.
local config = require("huddle.config")
local group_mod = require("huddle.group")
local providers = require("huddle.providers")
local roles = require("huddle.roles")
local util = require("huddle.util")

local M = {}

---@return string[]
function M.names()
  return (util.definition_names(config.options.workflows))
end

local SUMMARY_PROMPT = [[
Sum up for the user what this workflow has come to, for this goal:

{goal}

Use only the answers of the steps; do not do the work again, and change no files. Start with the result. Then say what was checked and how that ended, and what is still open. Leave out how the steps worked together.]]

---@param workflow huddle.WorkflowConfig
---@return huddle.WorkflowStep[] its steps, with the one that writes the summary
local function all_steps(workflow)
  local summary = workflow.summary
  if type(summary) ~= "table" then
    return workflow.steps
  end
  local step = vim.tbl_extend("force", { agent = "summary", prompt = SUMMARY_PROMPT }, summary)
  step.after = {}
  for _, other in ipairs(workflow.steps) do
    if other.agent ~= step.agent and not vim.tbl_contains(step.after, other.agent) then
      table.insert(step.after, other.agent)
    end
  end
  return vim.list_extend(vim.list_slice(workflow.steps), { step })
end

---@param step huddle.WorkflowStep
---@return string[]
local function after_list(step)
  return type(step.after) == "string" and { step.after } or step.after or {}
end

---The verdicts that a step waits for, by agent.
---@param step huddle.WorkflowStep
---@return table<string, string[]>
local function when_lists(step)
  return vim.tbl_map(function(wanted)
    return type(wanted) == "table" and wanted or { wanted }
  end, step.when or {})
end

---@param step huddle.WorkflowStep
---@return string[]
local function verdict_names(step)
  local names = vim.tbl_keys(step.verdicts or {})
  table.sort(names)
  return names
end

---@param step huddle.WorkflowStep
---@return string end of the prompt; "" if the step has no verdicts
local function verdict_prompt(step)
  local lines = vim.tbl_map(function(verdict)
    return string.format("Verdict: %s (%s)", verdict, step.verdicts[verdict])
  end, verdict_names(step))
  return #lines > 0 and "\n\nEnd your answer with exactly one of these lines, the one that applies, without the explanation in parentheses:\n" .. table.concat(lines, "\n") or ""
end

---Effective settings of an agent's first step, applying `workflow.agents[step.agent]` overrides.
---`false` clears an inherited field.
---@param workflow huddle.WorkflowConfig
---@param step huddle.WorkflowStep
---@return { provider?: any, role?: any, model?: any, effort?: any }
local function agent_settings(workflow, step)
  local cfg = type(workflow.agents) == "table" and workflow.agents[step.agent] or nil
  local function pick(key)
    if type(cfg) == "table" and cfg[key] ~= nil then
      return cfg[key] ~= false and cfg[key] or nil
    elseif step[key] ~= false then
      return step[key]
    end
  end
  return {
    provider = pick("provider"),
    role = pick("role"),
    model = pick("model"),
    effort = pick("effort"),
  }
end

---@param name string
---@return huddle.WorkflowConfig? workflow, string? err
function M.get(name)
  local workflow = (config.options.workflows or {})[name]
  if type(workflow) ~= "table" then
    local names = M.names()
    return nil, string.format("there is no workflow %s; %s", name, #names > 0 and "choose from " .. table.concat(names, ", ") or "define it under workflows in setup()")
  end
  local function bad(i, ...)
    return nil, string.format("the workflow %s is not valid: step %d ", name, i) .. string.format(...)
  end
  if type(workflow.steps) ~= "table" or #workflow.steps == 0 then
    return nil, string.format("the workflow %s has no steps", name)
  end
  if workflow.summary ~= nil and type(workflow.summary) ~= "table" then
    return nil, string.format("the workflow %s has a summary that is not a table", name)
  end
  for key in pairs(workflow.summary or {}) do
    if not vim.tbl_contains({ "agent", "prompt", "provider", "role", "model", "effort" }, key) then
      return nil, string.format("the workflow %s has a summary with %s, which it cannot have", name, tostring(key))
    end
  end
  if workflow.provider ~= nil and workflow.provider ~= false and type((config.options.providers or {})[workflow.provider]) ~= "table" then
    return nil, string.format("the workflow %s has the unknown provider %s", name, tostring(workflow.provider))
  end
  if workflow.env ~= nil and type(workflow.env) ~= "table" then
    return nil, string.format("the workflow %s has an env that is not a table", name)
  end
  for key, value in pairs(workflow.env or {}) do
    if type(key) ~= "string" or type(value) ~= "string" then
      return nil, string.format("the workflow %s has an env with %s, which needs a name and a string", name, tostring(key))
    end
  end
  if workflow.agents ~= nil and type(workflow.agents) ~= "table" then
    return nil, string.format("the workflow %s has agents that are not a table", name)
  end
  local agents = {} -- by name: set of the verdicts it can come to
  for i, step in ipairs(workflow.steps) do
    if type(step) ~= "table" then
      return bad(i, "has no agent")
    end
  end
  for i, step in ipairs(all_steps(workflow)) do
    if type(step.agent) ~= "string" or step.agent == "" then
      return bad(i, "has no agent")
    elseif group_mod.check_bot_name(step.agent) then
      return bad(i, "%s", group_mod.check_bot_name(step.agent))
    elseif type(step.prompt) ~= "string" or vim.trim(step.prompt) == "" then
      return bad(i, "has no prompt")
    elseif type(after_list(step)) ~= "table" then
      return bad(i, "has an after that is not a list of agents")
    elseif step.result ~= nil and type(step.result) ~= "boolean" then
      return bad(i, "has a result that is not a boolean")
    elseif step.verdicts ~= nil and type(step.verdicts) ~= "table" then
      return bad(i, "has verdicts that are not a table")
    elseif step.when ~= nil and type(step.when) ~= "table" then
      return bad(i, "has a when that is not a table")
    elseif (step.input ~= nil and type(step.input) ~= "function") or (step.output ~= nil and type(step.output) ~= "function") then
      return bad(i, "has an input or output that is not a function")
    end
    for verdict, meaning in pairs(step.verdicts or {}) do
      if type(verdict) ~= "string" or not verdict:match("^%l[%l%d-]*$") or verdict:match("-$") or type(meaning) ~= "string" then
        return bad(i, "has the verdict %s, which needs a name in lower case and a meaning", tostring(verdict))
      end
    end
    for _, dep in ipairs(after_list(step)) do
      if dep == step.agent or not agents[dep] then
        return bad(i, "waits for %s, which is not another agent of an earlier step", tostring(dep))
      end
    end
    for agent, wanted in pairs(when_lists(step)) do
      if not vim.tbl_contains(after_list(step), agent) then
        return bad(i, "has a when for %s, which is not in its after", tostring(agent))
      elseif #wanted == 0 then
        return bad(i, "has a when for %s without a verdict", agent)
      end
      for _, verdict in ipairs(wanted) do
        if not agents[agent][verdict] then
          return bad(i, "waits for the verdict %s, which %s does not have", tostring(verdict), agent)
        end
      end
    end
    if agents[step.agent] then
      if step.provider ~= nil or step.role ~= nil or step.model ~= nil or step.effort ~= nil or step.fresh ~= nil or step.fork ~= nil then
        return bad(i, "has settings for %s, which only its first step can have", step.agent)
      end
    else
      local cfg = workflow.agents and workflow.agents[step.agent]
      if cfg ~= nil and type(cfg) ~= "table" then
        return nil, string.format("the workflow %s has invalid settings for agent %s", name, step.agent)
      elseif type(cfg) == "table" and cfg.fresh ~= nil then
        return nil, string.format("the workflow %s cannot set fresh for agent %s", name, step.agent)
      elseif type(cfg) == "table" and cfg.fork ~= nil then
        return nil, string.format("the workflow %s cannot set fork for agent %s", name, step.agent)
      end
      local settings = agent_settings(workflow, step)
      for _, option in ipairs({ "role", "model", "effort" }) do
        if settings[option] ~= nil then
          local err = group_mod.check_option(option, settings[option])
          if err then
            return bad(i, "cannot be used: %s", err)
          end
        end
      end
      if settings.provider ~= nil and type((config.options.providers or {})[settings.provider]) ~= "table" then
        return bad(i, "has the unknown provider %s", tostring(settings.provider))
      end
      if step.fresh ~= nil and type(step.fresh) ~= "boolean" then
        return bad(i, "has a fresh that is not a boolean")
      end
      if step.fork ~= nil and not vim.tbl_contains(after_list(step), step.fork) then
        return bad(i, "has a fork of %s, which is not in its after", tostring(step.fork))
      end
    end
    agents[step.agent] = vim.tbl_extend("force", agents[step.agent] or {}, step.verdicts or {})
  end
  if workflow.agents then
    local configured = vim.tbl_keys(workflow.agents)
    table.sort(configured, function(a, b)
      return tostring(a) < tostring(b)
    end)
    for _, agent in ipairs(configured) do
      if not agents[agent] then
        return nil, string.format("the workflow %s configures unknown agent %s", name, tostring(agent))
      end
    end
  end
  return workflow
end

---@param provider string
---@return boolean, string? err
local function can_start(provider)
  local resolved, err = providers.resolve(provider, config.options.providers[provider])
  return resolved ~= nil, err
end

---The provider of an agent for which nobody has chosen one.
---@param agent string
---@param settings { role?: string, model?: string, effort?: string }
---@param preferred? string that of the workflow
---@return string? provider, string? err
local function default_provider(agent, settings, preferred)
  local role = settings.role and roles.get(settings.role)
  local role_provider = role and type(role.provider) == "string" and role.provider or nil
  local role_model = role and type(role.model) == "string" and role.model or nil
  local fixed_model = settings.model or role_model
  local wanted = config.options.default_provider
  local names = config.selected_providers()
  if role and role.permission == "read-only" then
    -- Prefer a sandbox, then manual approval, when there is no usable review provider.
    local priority = { codex = 1, claude = 2 }
    local function rank(name)
      local cfg = config.options.providers[name]
      return priority[type(cfg) == "table" and cfg.adapter or name] or 3
    end
    table.sort(names, function(a, b)
      return rank(a) < rank(b) or (rank(a) == rank(b) and a < b)
    end)
    wanted = config.options.review_provider or (fixed_model and wanted)
  end
  if not settings.model and role_provider and role_model then
    wanted = role_provider
  else
    wanted = preferred or role_provider or wanted
  end
  if wanted then
    table.insert(names, 1, wanted)
  end
  for _, name in ipairs(names) do
    -- A model is only for its own provider, so there is no other choice with one.
    if config.is_usable(name) then
      return name
    elseif fixed_model then
      break
    end
  end
  return nil, string.format("no provider can be started for %s (see :checkhealth huddle and :Huddle provider)", agent)
end

M.default_provider = default_provider

---The steps of a workflow run, each with its resolved internal bot and prompt.
---@param group huddle.Group
---@param name string
---@param goal string
---@param chosen? table<string, string> provider by agent
---@return huddle.WorkflowRunStep[]? steps, string? err
function M.steps(group, name, goal, chosen)
  local workflow, err = M.get(name)
  if not workflow then
    return nil, err
  end
  chosen = chosen or {}
  local wf_provider = workflow.provider ~= false and workflow.provider or nil
  local out, agents, marks = {}, {}, {}
  local id = string.format("%x-%x", os.time(), vim.uv.hrtime())
  local needs_goal = vim.iter(workflow.steps):any(function(step)
    return step.input ~= nil or step.output ~= nil
  end)
  local has_result = vim.iter(workflow.steps):any(function(step)
    return step.result == true
  end)
  local known_verdicts = {} -- by agent: those of its steps so far
  for i, step in ipairs(all_steps(workflow)) do
    local agent = step.agent
    local info = agents[agent]
    if not info then
      local settings = agent_settings(workflow, step)
      local role = settings.role and roles.get(settings.role)
      local model_provider = settings.provider or (role and type(role.provider) == "string" and role.provider or nil) or wf_provider
      local provider = chosen[agent] or settings.provider
      if provider then
        local ok, start_err = can_start(provider)
        if not ok then
          return nil, start_err
        end
      else
        provider, err = default_provider(agent, settings, wf_provider)
        if not provider then
          return nil, err
        end
      end
      local options = {}
      for _, option in ipairs({ "role", "model", "effort" }) do
        local value = settings[option]
        if option == "model" and chosen[agent] and model_provider and chosen[agent] ~= model_provider then
          value = nil
        end
        if value then
          options[option] = option == "effort" and value:lower() or value
        end
      end
      info = { provider = provider, options = next(options) and options or nil }
      agents[agent] = info
    end
    local after = after_list(step)
    local text = step.prompt:gsub("{goal}", function()
      return goal
    end) .. verdict_prompt(step)

    local _, ref_err = group:resolve_refs(text)
    if ref_err then
      return nil, ref_err
    end

    -- Only another verdict that the agent was offered skips the step. Without a clear one it runs.
    local when, skip_if = when_lists(step), {}
    for name_of, wanted in pairs(when) do
      skip_if[name_of] = vim.tbl_filter(function(verdict)
        return not vim.tbl_contains(wanted, verdict)
      end, known_verdicts[name_of])
    end
    known_verdicts[agent] = vim.list_extend(known_verdicts[agent] or {}, verdict_names(step))
    for before = 1, step.tolerant and i - 1 or 0 do
      if vim.tbl_contains(after, workflow.steps[before].agent) then
        marks[before].tolerated_by = vim.list_extend(marks[before].tolerated_by or {}, { i })
      end
    end
    local mark = { id = id, name = name, step = i, when = next(when) and when or nil, skip_if = next(when) and skip_if or nil, tolerant = step.tolerant == true or nil, goal = (needs_goal or i == 1) and goal or nil, fork = step.fork }
    if i > #workflow.steps then
      mark.summary = true
    elseif has_result then
      mark.result = step.result
    else
      -- An answer with a verdict is mostly there to decide what runs next.
      mark.result = next(step.verdicts or {}) == nil or nil
    end
    marks[i] = mark
    out[i] = {
      agent = agent,
      provider = info.provider,
      options = info.options,
      after = after,
      text = text,
      mark = mark,
    }
  end
  return out
end

---The provider that `codex:reviewer` chooses for an agent of a workflow.
---@param name string
---@param token string
---@return string? provider, string? agent nil if it is something else, such as a part of the goal
function M.parse_provider(name, token)
  local provider, agent = token:match("^([^%s:]+):(%S+)$")
  if not provider or type((config.options.providers or {})[provider]) ~= "table" then
    return nil
  end
  for _, step in ipairs(all_steps(M.get(name) or { steps = {} })) do
    if step.agent == agent then
      return provider, agent
    end
  end
end

---@param group huddle.Group
---@param name string
---@param goal string
---@param chosen? table<string, string>
---@param command? string original user slash command
---@return boolean, string? err
function M.start(group, name, goal, chosen, command)
  local workflow, err = M.get(name)
  if not workflow then
    return false, err
  elseif vim.trim(goal or "") == "" then
    return false, string.format("say what to do: /%s add a --json flag", name)
  end
  local steps
  steps, err = M.steps(group, name, goal, chosen)
  if not steps then
    return false, err
  end
  return group:run_workflow(steps, command)
end

---@param usage? huddle.Usage
---@param secs? integer instead of the time in `usage`
---@return string[]
local function usage_parts(usage, secs)
  local parts = { secs and util.format_secs(secs) }
  local label = util.usage_label(usage and vim.tbl_extend("force", usage, secs and { secs = false } or {}), true)
  if label ~= "" then
    parts[#parts + 1] = label
  end
  return parts
end

---What the goals of `/delegate` in a channel took, as a whole and by part.
---@param group huddle.Group
---@return string[] lines
local function goal_stats(group)
  local lines = {}
  local goals = group:delegations()
  for i = #goals, 1, -1 do
    local goal = goals[i]
    if goal.turns > 0 then
      local usage = goal.usage
      local total = vim.list_extend({
        string.format("%d round%s", goal.rounds, goal.rounds == 1 and "" or "s"),
        string.format("%d turn%s", goal.turns, goal.turns == 1 and "" or "s"),
      }, usage_parts(usage, goal.secs))
      if usage and usage.input > 0 and usage.cached > 0 then
        total[#total + 1] = string.format("%.1f%% of the input from the cache", 100 * usage.cached / usage.input)
      end
      vim.list_extend(lines, { "", string.format("## %s · %s · %s", goal.lead, os.date("%Y-%m-%d %H:%M", goal.time), table.concat(total, " · ")), "", (vim.fn.strcharpart(goal.goal:gsub("%s+", " "), 0, 200)), "" })
      for _, part in ipairs(goal.parts) do
        local parts = usage_parts(part.usage)
        if part.turns > 1 then
          table.insert(parts, 1, part.turns .. " turns")
        end
        parts[#parts + 1] = part.resumes and "resumes #r" .. part.resumes
        parts[#parts + 1] = part.outcome or not part.answered and "no answer" or nil
        parts[#parts + 1] = part.answer and "#r" .. part.answer
        local when = part.kind == "root" and "start" or (part.kind == "collect" and "after round " or "round ") .. part.round
        lines[#lines + 1] = string.format("- %s, %s: %s", when, part.name, table.concat(parts, " · "))
      end
    end
  end
  return #lines > 0 and vim.list_extend({ "# Goals of /delegate and /goal, newest first" }, lines) or lines
end

---What the goals and the runs of the workflows in a channel took, for `/stats`.
---@param group huddle.Group
---@return string[]? lines, string? err
function M.stats(group)
  local runs = vim.tbl_filter(function(run)
    return run.ran > 0
  end, group:workflow_runs())
  local goals = goal_stats(group)
  if #runs == 0 then
    if #goals > 0 then
      return goals
    end
    return nil, "no answer of a workflow or /delegate in this channel yet"
  end
  local sums, names = {}, {}
  for _, run in ipairs(runs) do
    local sum = sums[run.name]
    if not sum then
      sum = { runs = 0, secs = 0, ran = 0 }
      sums[run.name], names[#names + 1] = sum, run.name
    end
    sum.runs, sum.secs, sum.ran = sum.runs + 1, sum.secs + run.secs, sum.ran + run.ran
    sum.usage = util.add_usage(sum.usage, run.usage)
  end
  table.sort(names)
  local lines = vim.list_extend(goals, #goals > 0 and { "" } or {})
  vim.list_extend(lines, { "# Average of a run", "" })
  for _, name in ipairs(names) do
    local sum = sums[name]
    local mean = sum.usage and vim.tbl_extend("force", sum.usage, {}) or nil
    for _, key in ipairs({ "input", "cached", "output", "cost" }) do
      if mean and mean[key] then
        mean[key] = mean[key] / sum.runs
      end
    end
    local parts = vim.list_extend({ string.format("%d run%s", sum.runs, sum.runs == 1 and "" or "s"), string.format("%.1f steps", sum.ran / sum.runs) }, usage_parts(mean, math.floor(sum.secs / sum.runs + 0.5)))
    lines[#lines + 1] = string.format("- %s: %s", name, table.concat(parts, " · "))
  end
  vim.list_extend(lines, { "", "# Runs, newest first" })
  for i = #runs, 1, -1 do
    local run = runs[i]
    vim.list_extend(lines, { "", string.format("## %s%s · %s · %s", run.name, run.result and " · #r" .. run.result or "", os.date("%Y-%m-%d %H:%M", run.time), table.concat(usage_parts(run.usage, run.secs), " · ")), "" })
    for _, step in ipairs(run.steps) do
      local parts = { "not run" }
      if step.answered then
        parts = usage_parts(step.usage)
        if #parts == 0 and step.took then
          parts[1] = step.took
        end
        if step.files > 0 then
          parts[#parts + 1] = string.format("%d file%s edited", step.files, step.files == 1 and "" or "s")
        end
        parts[#parts + 1] = step.outcome or step.verdict and "verdict " .. step.verdict
        parts[#parts + 1] = step.answer and "#r" .. step.answer
      end
      lines[#lines + 1] = string.format("- %s: %s", step.agent, table.concat(parts, " · "))
    end
  end
  return lines
end

---The agents of a workflow and who waits for whom, in one line.
---@param name string
---@return string
function M.summary(name)
  local workflow, err = M.get(name)
  if not workflow then
    return err or ""
  end
  return table.concat(vim.tbl_map(function(step)
    local after = after_list(step)
    local conditions = {}
    for agent, wanted in pairs(when_lists(step)) do
      conditions[#conditions + 1] = agent .. " says " .. table.concat(wanted, " or ")
    end
    table.sort(conditions)
    return step.agent .. (#after > 0 and " after " .. table.concat(after, ", ") or "") .. (#conditions > 0 and " if " .. table.concat(conditions, ", or ") or "")
  end, all_steps(workflow)), " → ")
end

return M
