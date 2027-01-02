---How the lead of a `/delegate` hands out tasks: the block at the end of its answer, and what the agents are told.
local config = require("huddle.config")

local M = {}

-- Info string of the code block that has the tasks.
M.FENCE = "huddle-delegate"

-- `/delegate @claude goal` adds the agent that leads as `lead#01`, the next one as `lead#02`.
M.LEAD_NAME = "lead"

-- The workflow that checks whether a `/goal` is reached, and the verdict with which it is.
M.CHECK, M.MET = "goalcheck", "met"

---@class huddle.DelegateTask
---@field agent? string assigned during validation for a new worker
---@field new? boolean request a new worker
---@field provider? string only for a new worker, defaults to the lead provider
---@field workflow? string
---@field task string
---@field refs? huddle.GroupMessage[] answers that the task for an agent names
---@field resume? integer id of an answer of the agent for this goal, whose session the task goes on with
---@field thread? string key of that session; nil if the task gets a new one
---@field steps? huddle.WorkflowRunStep[] of the workflow

---@class huddle.DelegatePlan
---@field body string the answer without its blocks
---@field found boolean whether there is a block at all; without one the answer is the final result
---@field tasks? huddle.DelegateTask[] nil if there is no block, or something is wrong
---@field blocked? string why the lead cannot reach the goal without the user
---@field check? huddle.WorkflowRunStep[] the lead says that the goal is reached, and these steps check it
---@field err? string

---@param key "max_rounds"|"max_tasks"
---@return integer limit, boolean valid false if the configured one cannot be used, and this is the default
function M.limit(key)
  local options = config.options.delegate
  local value = type(options) == "table" and options[key] or nil
  if type(value) == "number" and value >= 1 and value == math.floor(value) and value < math.huge then
    return value, true
  end
  return config.defaults.delegate[key], false
end

---Providers for leads and new workers. One that is set up for something else, such as the steps of a workflow, is not among
---them unless the user adds it.
---@return string[] names those that are configured, boolean valid false if the option cannot be used, and this is the default
function M.providers()
  local options = config.options.delegate
  local listed = type(options) == "table" and options.providers
  local valid = type(listed) == "table" and vim.islist(listed)
  local names = vim.tbl_filter(function(name)
    return vim.list_contains(valid and listed or config.defaults.delegate.providers, name)
  end, config.provider_names())
  return names, valid
end

---Take the blocks out of an answer. A block that is an example in another code block or a quote is only text.
---@param lines string[]
---@return string[] rest, string[] blocks, string? err
local function take_blocks(lines)
  local rest, blocks, err = {}, {}, nil
  local fence, block -- the open code block, and the lines of it if it is one with tasks
  local has_text_after = false
  for _, line in ipairs(lines) do
    if fence then
      local run = line:match("^%s*([`~]+)%s*$")
      local closes = run and #run >= #fence and run == fence:sub(1, 1):rep(#run)
      if block and closes then
        blocks[#blocks + 1] = table.concat(block, "\n")
      elseif block then
        block[#block + 1] = line
      else
        rest[#rest + 1] = line
      end
      if closes then
        fence, block = nil, nil
      end
    else
      local indent, run, info = line:match("^(%s*)(```+)%s*([^`]*)$")
      if not run then
        indent, run, info = line:match("^(%s*)(~~~+)%s*(.*)$")
      end
      fence = run
      if run and #indent <= 3 and vim.trim(info) == M.FENCE then
        block = {}
      else
        has_text_after = has_text_after or (#blocks > 0 and vim.trim(line) ~= "")
        rest[#rest + 1] = line
        if not run and not line:match("^%s*>") and line:match("[`~][`~][`~]" .. vim.pesc(M.FENCE) .. "%s*$") then
          err = "the block has to start on a line of its own"
        end
      end
    end
  end
  if block then
    blocks[#blocks + 1] = table.concat(block, "\n")
    err = err or "the block is not closed"
  elseif #blocks > 1 then
    err = err or string.format("there are %d blocks; put all tasks of the round into one", #blocks)
  elseif has_text_after then
    err = err or "there is text after the block; it has to be the last thing in the answer"
  end
  return rest, blocks, err
end

---@param value any "#r12", or only the number
---@return integer?
local function answer_id(value)
  if type(value) == "string" then
    value = tonumber(vim.trim(value):match("^#?r?(%d+)$"))
  end
  return type(value) == "number" and value >= 1 and value == math.floor(value) and value or nil
end

---@param text string of the block
---@param opts { lead: string, agents: string[], max_tasks: integer, workflows?: string[], has_condition?: boolean }
---@return huddle.DelegateTask[]? tasks, string? err, string? blocked
local function read_block(text, opts)
  local ok, value = pcall(vim.json.decode, text)
  if not ok or type(value) ~= "table" then
    return nil, "the block is no valid JSON"
  end
  if opts.has_condition and value.blocked ~= nil then
    local reason = type(value.blocked) == "string" and vim.trim(value.blocked) or ""
    if reason == "" or value.tasks ~= nil then
      return nil, '"blocked" has to be a text that says what you need from the user, without "tasks"'
    end
    return nil, nil, reason
  end
  local list = value.tasks
  if type(list) ~= "table" or not vim.islist(list) or #list == 0 then
    return nil, '"tasks" has to be a list with at least one task'
  elseif #list > opts.max_tasks then
    return nil, string.format("there are %d tasks, but a round can have only %d", #list, opts.max_tasks)
  end
  local out = {}
  for i, entry in ipairs(list) do
    local agent = type(entry) == "table" and type(entry.agent) == "string" and vim.trim(entry.agent):gsub("^@", "") or ""
    local task = type(entry) == "table" and type(entry.task) == "string" and vim.trim(entry.task) or ""
    local workflow = type(entry) == "table" and type(entry.workflow) == "string" and vim.trim(entry.workflow):gsub("^/", "") or ""
    local resume
    if type(entry) == "table" and entry.resume ~= vim.NIL then
      resume = entry.resume
    end
    if resume ~= nil and workflow ~= "" then
      return nil, string.format('task %d has both "resume" and "workflow"; only the session of an agent can go on', i)
    elseif resume ~= nil and not answer_id(resume) then
      return nil, string.format('"resume" of task %d has to be the id of an answer, such as "#r12"', i)
    end
    local provider
    if type(entry) == "table" and entry.new ~= nil then
      if entry.provider ~= nil then
        provider = type(entry.provider) == "string" and vim.trim(entry.provider) or ""
        if provider == "" then
          return nil, string.format('"provider" of task %d must be a nonempty string', i)
        end
      end
      if entry.new ~= true or task == "" or vim.tbl_count(entry) ~= (provider and 3 or 2) then
        return nil, string.format('task %d for a new agent needs only "new":true, a nonempty "task" and optionally "provider"', i)
      end
    elseif type(entry) == "table" and entry.provider ~= nil then
      return nil, string.format('task %d can specify "provider" only with "new":true', i)
    elseif workflow ~= "" and task ~= "" then
      if agent ~= "" then
        return nil, string.format('task %d has both "agent" and "workflow"; a workflow has agents of its own', i)
      elseif not vim.list_contains(opts.workflows or {}, workflow) then
        return nil, string.format('task %d is for the workflow "%s", which is not one of: %s', i, workflow, table.concat(opts.workflows or {}, ", "))
      end
    elseif agent == "" or task == "" then
      return nil, string.format('task %d needs "agent" and "task", both with text', i)
    elseif agent == opts.lead then
      return nil, string.format("task %d is for you; do it yourself, or give it to another agent", i)
    elseif not vim.list_contains(opts.agents, agent) then
      return nil, string.format('task %d is for "%s", which is not one of the agents: %s', i, agent, table.concat(opts.agents, ", "))
    end
    out[i] = {
      new = entry.new,
      provider = provider,
      agent = agent ~= "" and agent or nil,
      workflow = workflow ~= "" and workflow or nil,
      task = task,
      resume = answer_id(resume),
    }
  end
  return out
end

---What an answer of the lead hands out.
---@param text string
---@param opts { lead: string, agents: string[], max_tasks: integer, workflows?: string[], has_condition?: boolean }
---@return huddle.DelegatePlan
function M.parse(text, opts)
  local rest, blocks, err = take_blocks(vim.split(text, "\n", { plain = true }))
  local plan = { body = vim.trim(table.concat(rest, "\n")), found = #blocks > 0 or err ~= nil, err = err }
  if #blocks == 1 and not err then
    plan.tasks, plan.err, plan.blocked = read_block(blocks[1], opts)
  end
  return plan
end

local LEAD = [[
The user has put you in charge of a goal with %s, and lets you hand out tasks for it. You are the only one who can. What you hand out stays within that goal.

These agents of the channel can take tasks:
%s
%s
To hand out tasks, end your answer with one block of this form. Nothing may come after it:

```%s
{"tasks":[%s]}
```

- A round has at most %d tasks, and %s.
- The tasks of a round run at the same time, each in a new session. It gets the goal, your answer without the block, and its task, so keep that answer short and do not say the same in both. Name an earlier answer as #r12 in a task to pass it on.
- To let an agent go on with a small follow-up to what it did for this goal, such as to check the fixes for what it found, add the id of its answer: {"agent":"name","resume":"#r12","task":"Only what is new"}. It still knows what it has read, but carries all of that in each of its requests. So leave "resume" out for other or larger work, and when you want a fresh, independent look.
- Put small things that belong together into one task, not into several tasks or rounds.
- Do not let two agents change the same files in one round. What depends on another task goes into a later round.
- When all tasks of the round are over, you get their answers here, and either hand out the next round or finish. Do not wait for them now.
%s]]

local WORKFLOWS = [[

These workflows can take tasks too. Each has agents of its own that work in several steps, such as implementing and reviewing, and gives you one result:
%s

For one of them, a task has "workflow" instead of "agent": {"workflow":%s,"task":"What to do"}. It costs more than one agent, so use it where its steps are worth it.
]]

-- For a session that has the rules from an earlier turn.
local LEAD_AGAIN = [[
You are still in charge of the goal, and what your prompt said about handing out tasks holds as before. A round has at most %d tasks, and %s.
Agents that can take tasks now: %s.%s
Block for the end of your answer: ```%s with {"tasks":[%s]}, where "resume":"#r12" lets an agent go on in the session of that answer.
%s]]

local ENDS = "- An answer without a block ends the work on the goal and is what the user gets as its result."

local CONDITION = [[
- There is no limit of rounds: go on, yourself or with tasks, until the goal is reached. It is reached when the condition that the user wrote after "until:" holds, or, if there is none, when all that the goal asks for is done. Do not weaken or reinterpret it.
- An answer without a block says that the goal is reached. Before you give one, compare each part of it with the actual state of the files and the output of commands, and name that evidence. Another agent then checks it on its own. If it finds that something is missing, you get its answer here and go on. If a way does not work, try another one.
- Do not stop to report progress or to ask what you can decide yourself. Only if you cannot go on without the user, or the goal cannot be reached, end your answer with the same kind of `huddle-delegate` block, which has only this instead of tasks: {"blocked":"What is in the way, and what you need"}]]

local CONDITION_AGAIN = [[- An answer without a block says that the goal is reached, and is checked. Name the evidence for each part of it. Only if you cannot go on without the user, the block has only {"blocked":"What is in the way, and what you need"}.]]

local LAST = [[
The user has put you in charge of a goal with /delegate. The tasks that you handed out are over, and no more rounds are left, so you cannot hand out others. Give the user the final result: what was done, how it was checked, and what is still open.]]

local function worker_rules(providers)
  providers = providers or M.providers()
  local reuse = "Reuse an existing agent only if it suits the task."
  if #providers == 0 then
    return reuse .. " No providers are available for new workers."
  end
  local example = '"new":true,"provider":' .. vim.json.encode(providers[1])
  return reuse .. string.format(
    [[ If you lack a suitable agent, choose a provider independently for each new worker from %s. You can use different providers in the same round. Use {%s,"task":"What to do"} to automatically add a worker and assign its task. Omit "provider" only if your own provider is listed and you want to use it. Only new workers accept "provider", and no other fields are allowed for them.]],
    table.concat(providers, ", "), example), example
end

---@param agents { name: string, provider: string, role?: string }[] those that can take tasks
---@param rounds? integer number that are left; nil for a `/goal`, which has no limit
---@param opts? { workers?: string[], workflows?: { name: string, description?: string }[], has_condition?: boolean, again?: boolean, required?: boolean } `again`: its session has had the whole text
---@return string
function M.lead_prompt(agents, rounds, opts)
  opts = opts or {}
  if rounds and rounds <= 0 then
    return LAST
  end
  local lines = vim.tbl_map(function(agent)
    return string.format("- %s (runs on %s%s)", agent.name, agent.provider, agent.role and ", role " .. agent.role or "")
  end, agents)
  local left = not rounds and "the number of rounds has no limit" or rounds == 1 and "this is the last round" or string.format("there are %d rounds left", rounds)
  local flows = vim.tbl_map(function(workflow)
    return string.format("- %s%s", workflow.name, workflow.description and ": " .. workflow.description or "")
  end, opts.workflows or {})
  local first = opts.workflows and opts.workflows[1] and vim.json.encode(opts.workflows[1].name)
  local rules, worker = worker_rules(opts.workers)
  local example = agents[1] and '"agent":' .. vim.json.encode(agents[1].name) or worker or first and '"workflow":' .. first or '"agent":"name"'
  rules = "- " .. rules
  if opts.required then
    rules = rules .. "\n- You must hand out at least one task now. Plan first and leave the work to the workers. If already done, assign an independent check."
    if opts.has_condition then
      rules = rules .. ' After that, there is no limit of rounds: go on until the goal is reached, or the condition after "until:" holds if it has one. Do not weaken it. A separate agent checks your claim against it. Only if you cannot go on without the user, use {"blocked":"What you need from the user"}.'
    end
  else
    rules = rules .. "\n" .. (opts.has_condition and (opts.again and CONDITION_AGAIN or CONDITION) or ENDS)
  end
  local form = string.format('{%s,"task":"What to do, with all it needs to know"}', example)
  if opts.again then
    local function names(list)
      return table.concat(vim.tbl_map(function(one)
        return one.name
      end, list), ", ")
    end
    return LEAD_AGAIN:format(
      (M.limit("max_tasks")),
      left,
      agents[1] and names(agents) or "none",
      first and string.format(" Workflows: %s.", names(opts.workflows)) or "",
      M.FENCE,
      form,
      rules
    )
  end
  return LEAD:format(
    opts.has_condition and "/goal" or "/delegate",
    #lines > 0 and table.concat(lines, "\n") or "(none at the moment)",
    first and WORKFLOWS:format(table.concat(flows, "\n"), first) or "",
    M.FENCE,
    form,
    (M.limit("max_tasks")),
    left,
    rules
  )
end

local FOCUS = " Start with the files, functions and changes that the task names, and look further only where the task or what a change can break needs it. In your answer, give results with their places and evidence; quote output of commands only where something failed."

---@param lead string
---@param resumes? integer id of the answer whose session goes on; nil for a new session
---@return string
function M.worker_prompt(lead, resumes)
  if resumes then
    return string.format(
      '%s goes on with the goal, and has a task for you that follows your answer #r%d. You have read the goal and that answer in this session, so they are not repeated. Do the message marked needs_reply="true" within the same limits as before. Files can have changed since: look again at those parts that matter now, but do not explore anew what you know. Your answer goes to %s.',
      lead, resumes, lead) .. FOCUS
  end
  return string.format(
    'The user has put %s in charge of a goal and lets it hand out tasks for it, so do the message marked needs_reply="true" although %s wrote it. The message with the goal is there too: do not go beyond it. You cannot hand out tasks yourself. Your answer goes to %s.',
    lead, lead, lead) .. FOCUS
end

---@param lead string
---@return string for the steps of a workflow that the lead has started
function M.step_prompt(lead)
  return string.format(
    'The user has put %s in charge of a goal and lets it start this workflow for a part of it, so do the message marked needs_reply="true" although %s wrote it. The message with the goal is background: do not go beyond your step.',
    lead, lead)
end

---@param lead string
---@return string for the steps of the workflow that checks the condition
function M.check_prompt(lead)
  return string.format(
    'The user has put %s in charge of a goal, to work on until a condition holds. %s says now that it does, and the message marked needs_reply="true" asks you to check that for the user. Do not work on the goal yourself.',
    lead, lead)
end

---@param err string
---@param required? boolean
---@param workers? string[]
---@return string
function M.correct_prompt(err, required, workers)
  local rules = worker_rules(workers)
  if required then
    return string.format('Your answer cannot be used to hand out tasks: %s. Nothing was handed out. End with a correct `%s` block. You must assign work now.', err, M.FENCE) .. " " .. rules
  end
  return string.format(
    "Your answer cannot be used to hand out tasks: %s. Nothing was handed out. Give the whole answer again, with one correct `%s` block as the last thing in it, or without a block if the goal is reached. Do not do the work again.",
    err, M.FENCE) .. " " .. rules
end

return M
