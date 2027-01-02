---Channel /delegate: a lead hands out tasks to the other agents, gets their answers, and goes on.
local t = require("helpers")
local config = require("huddle.config")
local delegate = require("huddle.delegate")
local group_mod = require("huddle.group")
local search = require("huddle.search")

local assert_true = t.assert_true
local run_test = t.run_test
local wait_for = t.wait_for
local with_group = t.with_group
local with_stubs = t.with_stubs

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

local function lacks(text, part)
  assert_true(text:find(part, 1, true) == nil, "unexpected: " .. part .. "\nin:\n" .. text)
end

local function refused(h, text, why)
  h.notes = {}
  h.say(text)
  assert_true(h.v:get_prompt_text() == text, "should be kept: " .. text)
  h.noted(why)
end

---@param ... string agent, task, agent, task, ...
local function block(...)
  local args, tasks = { ... }, {}
  for i = 1, #args, 2 do
    tasks[#tasks + 1] = { agent = args[i], task = args[i + 1] }
  end
  return "```huddle-delegate\n" .. vim.json.encode({ tasks = tasks }) .. "\n```"
end

local function add_agents(h, ...)
  for _, name in ipairs({ ... }) do
    h.say("/add " .. name)
  end
end

---A channel with a lead and two agents, where the lead has got the goal.
local function start(h, goal, command)
  local new_member = h.g._new_member
  h.g._new_member = function(self, key, provider)
    local member, err = new_member(self, key, provider)
    if member then
      member.driver.cancel = function()
        h.finish_by_key[key](nil, { stop_reason = "cancelled" })
      end
    end
    return member, err
  end
  add_agents(h, "mock_codex:lead", "mock_claude:dev", "mock_claude:qa")
  h.say((command or "/delegate") .. " @lead " .. (goal or "GOAL"))
  return h.wait_prompt("lead", 1)
end

local function messages(h, kind)
  return vim.tbl_filter(function(msg)
    return msg.delegation ~= nil and (not kind or msg.delegation.kind == kind)
  end, h.g.messages)
end

local function prompts(h, name)
  return #(h.prompts[name] or {})
end

---@return huddle.GroupTask? the last task of a message of this kind
local function task_of(h, kind, name)
  local found
  for _, item in ipairs(h.g._items) do
    local mark = item.task and item.task.msg and item.task.msg.delegation
    if mark and mark.kind == kind and (not name or item.task.name == name) then
      found = item.task
    end
  end
  return found
end

local function last_answer(h, name)
  for i = #h.g.messages, 1, -1 do
    if h.g.messages[i].from == name then
      return h.g.messages[i]
    end
  end
end

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish, h.members, h.prompts_by_key, h.finish_by_key = {}, {}, {}, {}, {}
  h.open()
end

-- A simulated exit stops the session but leaves its real mock subprocess alive.
-- Keep the original driver: the channel can replace the member during recovery.
local function exit_mock(member)
  local driver = member.driver
  local transport = driver._transport or driver._rpc._transport
  driver._opts.on_exit(1, 0, false)
  driver:stop()
  wait_for(function() return transport._exited end, 5000, "crashed mock process exited")
end

---@param text? string what the agent has written before; without it, a session that was resumed is only started again
local function crash(h, name, text)
  if text then
    h.member(name):_on_event({ type = "assistant_delta", text = text })
  end
  exit_mock(h.member(name))
  wait_for(function() return h.running(name) == nil end, 5000, name .. " is over")
end

---Let the running turn of an agent take messages.
local function let_join(h, name)
  local driver, sent = h.member(name).driver, {}
  driver.can_steer = function() return true end
  driver.joins_channel_turn = driver.can_steer
  driver.steer = function(_, text)
    sent[#sent + 1] = text
    return true
  end
  return sent
end

run_test("delegate: the block in an answer, and what is wrong with it", function()
  local opts = { lead = "lead", agents = { "dev", "评审" }, max_tasks = 2 }
  local function parse(text)
    return delegate.parse(text, opts)
  end
  local plan = parse("Plan\n\n" .. block("@dev", "a\n```lua\nx\n```\n@qa /add y", "评审", "b") .. "\n  \n")
  assert_true(plan.body == "Plan" and plan.err == nil and #plan.tasks == 2, vim.inspect(plan))
  assert_true(plan.tasks[1].agent == "dev" and plan.tasks[1].task == "a\n```lua\nx\n```\n@qa /add y", vim.inspect(plan))
  plan = parse("~~~huddle-delegate\n{\n \"tasks\": [\n{\"agent\":\"dev\",\"task\":\"a\"}]}\n~~~")
  assert_true(plan.body == "" and #plan.tasks == 1, vim.inspect(plan))

  for _, text in ipairs({
    "Just text about huddle-delegate",
    "````\n" .. block("dev", "a") .. "\n````",
    "~~~md\n" .. block("dev", "a") .. "\n~~~\nmore",
    "> ```huddle-delegate\n> {}\n> ```",
    "Use `huddle-delegate`",
  }) do
    plan = parse(text)
    assert_true(not plan.found and not plan.tasks and not plan.err and plan.body == text, vim.inspect(plan))
  end

  for _, case in ipairs({
    { "```huddle-delegate\n{\n```", "no valid JSON" },
    { "```huddle-delegate\n```", "no valid JSON" },
    { "```huddle-delegate\n3\n```", "no valid JSON" },
    { '```huddle-delegate\n{"tasks":[]}\n```', "at least one task" },
    { '```huddle-delegate\n{"tasks":null}\n```', "at least one task" },
    { '```huddle-delegate\n{"tasks":{"agent":"dev"}}\n```', "at least one task" },
    { '```huddle-delegate\n{"tasks":["dev"]}\n```', "task 1 needs" },
    { block("dev", " "), "task 1 needs" },
    { block("dev", "a", "nobody", "b"), 'task 2 is for "nobody"' },
    { block("lead", "a"), "is for you" },
    { '```huddle-delegate\n{"tasks":[{"agent":"dev","provider":"mock_codex","task":"a"}]}\n```', "provider" },
    { block("dev", "a", "dev", "b", "dev", "c"), "only 2" },
    { block("dev", "a") .. "\n\n" .. block("dev", "b"), "2 blocks" },
    { block("dev", "a") .. "\nDone.", "text after the block" },
    { block("dev", "a") .. "\n```lua\nx\n```", "text after the block" },
    { '```huddle-delegate\n{"tasks":[{"agent":"dev","task":"a"}]}', "not closed" },
    { 'So: ```huddle-delegate\n{"tasks":[]}\n```', "line of its own" },
  }) do
    plan = parse(case[1])
    assert_true(plan.found and not plan.tasks, vim.inspect(plan))
    has(plan.err or "", case[2])
  end
end)

run_test("delegate: limits that cannot be used are reported", function()
  local function report()
    local errors = {}
    with_stubs(vim.health, { error = function(text) errors[#errors + 1] = text end, start = function() end, ok = function() end, warn = function() end, info = function() end }, function()
      require("huddle.health").check()
    end)
    return table.concat(errors, "\n")
  end
  lacks(report(), "delegate.")
  with_stubs(config.options, { delegate = { max_rounds = 0, max_tasks = 2.5 } }, function()
    has(report(), "delegate.max_rounds has to be a positive integer; 3 is used")
    has(report(), "delegate.max_tasks has to be a positive integer; 4 is used")
  end)
  with_stubs(config.options, { delegate = { max_rounds = 5, max_tasks = 1 } }, function()
    assert_true(delegate.limit("max_rounds") == 5 and delegate.limit("max_tasks") == 1)
  end)
end)

run_test("delegate: two rounds run by themselves, and the lead goes on in its session", function()
  with_group(function(h)
    local prompt = start(h, "Fix the parser")
    has(prompt, "- dev (runs on mock_claude)")
    has(prompt, "- qa (runs on mock_claude)")
    lacks(prompt, "- lead (runs on")
    has(prompt, "3 rounds left")
    has(prompt, "@lead Fix the parser")
    h.done("lead", "ANALYSIS\n\n" .. block("dev", "TASK ONE", "qa", "TASK TWO"))
    has(last_answer(h, "lead").text, "ANALYSIS")
    lacks(last_answer(h, "lead").text, "huddle-delegate")

    local dev, qa = h.wait_prompt("dev", 1), h.wait_prompt("qa", 1)
    for _, text in ipairs({ dev, qa }) do
      has(text, "Fix the parser")
      has(text, "ANALYSIS")
      has(text, "The user has put lead in charge")
      has(text, 'from="lead" on_behalf_of="user"')
      lacks(text, "To hand out tasks, end your answer")
    end
    assert_true(dev:find('on_behalf_of="user" to="dev"[^\n]*needs_reply="true">\nTASK ONE') ~= nil, dev)
    h.done("dev", "DEV DONE " .. block("qa", "NOT RUN"))
    assert_true(prompts(h, "lead") == 1 and prompts(h, "qa") == 1, "only one is over, and it cannot hand out")
    h.done("qa", "QA DONE\n" .. block("dev", "NOT RUN"))
    prompt = h.wait_prompt("lead", 2)
    has(prompt, "DEV DONE")
    has(prompt, "QA DONE")
    has(prompt, "there are 2 rounds left")
    lacks(prompt, "Fix the parser") -- the session knows it
    assert_true(prompts(h, "dev") == 1 and #messages(h, "work") == 2 and #messages(h, "collect") == 1)
    assert_true(task_of(h, "root").thread == task_of(h, "collect").thread, "same thread")

    h.done("lead", block("dev", "TASK THREE"))
    assert_true(last_answer(h, "lead").text == "Handed out 1 task.", last_answer(h, "lead").text)
    has(h.wait_prompt("dev", 2), "TASK THREE")
    assert_true(task_of(h, "work").thread ~= nil, "a second task has a session of its own")
    h.done("dev", "FIXED")
    has(h.wait_prompt("lead", 3), "this is the last round")
    h.done("lead", "RESULT")
    vim.wait(50)
    assert_true(#h.g._tasks == 0 and #messages(h) == 6 and last_answer(h, "lead").text == "RESULT", "over")
  end)
end)

run_test("delegate: refused without a goal, other agents, or right references, and names in the goal are text", function()
  with_group(function(h)
    refused(h, "/delegate @lead go", "there is no agent")
    add_agents(h, "mock_codex:lead")
    with_stubs(config.options, { workflows = {} }, function()
      refused(h, "/goal @lead go", "the condition could not be checked")
    end)
    refused(h, "/goal @lead go until: ", "say when the goal is reached")
    add_agents(h, "mock_claude:other")
    refused(h, "/delegate", "name the agent")
    refused(h, "/delegate @lead", "say what the goal is")
    refused(h, "/goal", "name the agent: /goal")
    refused(h, "/goal @lead", "say what the goal is: /goal @lead goal")
    refused(h, "/goal all go", "/goal takes one agent")
    refused(h, "/delegate all go", "takes one agent")
    refused(h, "/delegate @lead,@other go", "takes one agent")
    refused(h, "/delegate @nobody go", "takes only names")
    refused(h, "/delegate @lead see #r9", "no answer #r9")
    h.g._foreign_tasks = true
    refused(h, "/delegate @lead go", "another Neovim")
    h.g._foreign_tasks = nil
    assert_true(#messages(h) == 0 and #h.g._tasks == 0, "nothing was sent")
    h.say("/delegate @lead ask @other\n/add mock_claude after:other")
    h.wait_prompt("lead", 1)
    assert_true(#h.g._tasks == 1 and prompts(h, "other") == 0 and #h.g:topic_names() == 2, "one task")
  end)
end)

local function new_block(...)
  local tasks = vim.tbl_map(function(task)
    return type(task) == "string" and { new = true, task = task } or task
  end, { ... })
  return "```huddle-delegate\n" .. vim.json.encode({ tasks = tasks }) .. "\n```"
end

---The lead gives the agent a task, gets its answer, and ends the goal.
local function hand_out(h, lead, name)
  local led, worked = prompts(h, lead), prompts(h, name)
  h.done(lead, h.g.topics[name] and block(name, "PART FOR IT") or new_block("PART FOR IT"))
  has(h.wait_prompt(name, worked + 1), "PART FOR IT")
  h.done(name, "PART DONE")
  has(h.wait_prompt(lead, led + 1), "PART DONE")
  h.done(lead, "RESULT")
  assert_true(#h.g._tasks == 0 and last_answer(h, lead).text == "RESULT", "over")
end

run_test("delegate: a provider is enough for the lead, which has no role", function()
  with_group(function(h)
    h.say("/add mock_claude:dev role:developer")
    h.say("/add mock_claude role:reviewer")
    refused(h, "/delegate @dev go", "dev has the role developer")
    refused(h, "/delegate @mock_claude#1 go", "has the role reviewer")
    refused(h, "/delegate @mock_claude", "say what the goal is: /delegate @mock_claude goal")
    refused(h, "/delegate @mock_claude see #r9", "no answer #r9")
    assert_true(#h.g:topic_names() == 2, "nothing is added for a goal that is refused")

    h.say("/delegate @mock_claude GOAL")
    local prompt = h.wait_prompt("lead#01", 1)
    has(prompt, "- dev (runs on mock_claude, role developer)")
    lacks(prompt, "Your role in this channel")
    has(prompt, "- mock_claude#01 (runs on mock_claude, role reviewer)")
    lacks(prompt, "- lead#01 (runs on")
    has(h.text(), "/delegate @mock_claude GOAL")
    h.done("lead#01", block("dev", "PART"))
    h.wait_prompt("dev", 1)
    h.done("dev", "DONE")
    h.wait_prompt("lead#01", 2)
    h.done("lead#01", "RESULT")

    h.say("/delegate mock_claude AGAIN")
    has(h.wait_prompt("lead#01", 3), "AGAIN")
    assert_true(#h.g:topic_names() == 3, "the same agent leads again")
    hand_out(h, "lead#01", "dev")
    h.say("/delegate @mock_codex OTHER")
    has(h.wait_prompt("lead#02", 1), "OTHER")
    hand_out(h, "lead#02", "dev")
    reopen(h)
    assert_true(#h.g:topic_names() == 4 and h.g.topics["lead#02"].provider == "mock_codex", "saved")
    assert_true(h.g.topics["lead#01"].provider == "mock_claude", "saved")
    for text, name in pairs({ ["@lead#1 hi"] = "lead#01", ["@lead#02, hi"] = "lead#02" }) do
      assert_true(vim.deep_equal(group_mod.parse_mentions(text, h.g:topic_names()), { name }), text)
    end
    for _, text in ipairs({ "@lead hi", "@lead#3 hi", "@lead#010 hi" }) do
      assert_true(#group_mod.parse_mentions(text, h.g:topic_names()) == 0, text)
    end
    h.say("/reply #r" .. last_answer(h, "lead#01").id .. " MORE")
    has(h.wait_prompt("lead#01", 1), "MORE")
    h.done("lead#01", "RESULT 4")
    h.say("/remove @lead#1")
    h.say("/delegate @mock_claude NEXT")
    has(h.wait_prompt("lead#03", 1), "NEXT")
  end)
end)

---The agents of the channel are these, in any order.
local function has_agents(h, ...)
  local names, expected = h.g:topic_names(), { ... }
  table.sort(names)
  table.sort(expected)
  assert_true(vim.deep_equal(names, expected), "agents: " .. vim.inspect(names))
end

run_test("delegate: an empty channel gets a lead and one agent that takes tasks, with and without workflows", function()
  for _, flows in ipairs({ {}, { pair = { steps = { { agent = "builder", prompt = "BUILD {goal}" } } } } }) do
    with_stubs(config.options, { workflows = flows }, function()
      with_group(function(h)
        h.say("/delegate @mock_claude GOAL")
        local prompt = h.wait_prompt("lead#01", 1)
        has_agents(h, "lead#01")
        has(prompt, '"new":true')
        has(prompt, "must hand out at least one task")
        h.done("lead#01", "TOO EARLY")
        has(h.wait_prompt("lead#01", 2), "must assign work")
        has_agents(h, "lead#01")
        assert_true((prompt:find("- pair", 1, true) ~= nil) == (flows.pair ~= nil), prompt)
        assert_true(#h.g._tasks == 1 and prompts(h, "mock_claude#01") == 0, "it waits for the lead")
        hand_out(h, "lead#01", "mock_claude#01")
        assert_true(h.g:is_lead("lead#01") and not h.g:is_lead("mock_claude#01"), vim.inspect(h.g.topics))
        assert_true((h.g.topics["mock_claude#01"].options or {}).role == nil, "no role")
      end)
    end)
  end
end)

run_test("delegate: an empty channel offers the allowed worker providers and dispatches across providers", function()
  local options = { delegate = { providers = { "mock_agy", "mock_claude", "unconfigured" } }, workflows = {} }
  with_stubs(config.options, options, function()
    with_group(function(h)
      h.say("/delegate @mock_agy GOAL")
      local lead = "lead#01"
      local prompt = h.wait_prompt(lead, 1)
      -- The channel introduction names every configured provider, even those barred from delegation.
      local rules = prompt:match("The user has put you in charge.*") or ""
      has(rules, "mock_claude, mock_agy")
      lacks(rules, "mock_codex")
      lacks(rules, "unconfigured")
      local example = vim.json.decode(rules:match('{"tasks":%[.-%]}') or "{}")
      local task = example.tasks and example.tasks[1]
      assert_true(task and task.new and task.provider == "mock_claude", "show a cross-provider worker in the example")
      h.done(lead, new_block({ new = true, provider = "mock_codex", task = "DENIED" }))
      local correction = h.wait_prompt(lead, 2)
      has(correction, "mock_claude, mock_agy")
      has_agents(h, lead)
      task.task = "BUILD"
      h.done(lead, new_block(task))
      local worker = "mock_claude#01"
      has(h.wait_prompt(worker, 1), "BUILD")
      has_agents(h, lead, worker)
      assert_true(h.g.topics[lead].provider == "mock_agy" and h.running(worker).provider == "mock_claude")
      h.done(worker, "BUILT")
      has(h.wait_prompt(lead, 3), "BUILT")
      h.done(lead, "RESULT")
    end)
  end)
end)

run_test("delegate: new workers run distinct tasks and report back beside an existing agent", function()
  with_group(function(h)
    add_agents(h, "mock_codex:dev")
    h.say("/delegate @mock_claude GOAL")
    h.wait_prompt("lead#01", 1)
    h.done("lead#01", new_block("FIRST", { agent = "dev", task = "SECOND" }, "THIRD"))
    has(h.wait_prompt("mock_claude#01", 1), "FIRST")
    has(h.wait_prompt("dev", 1), "SECOND")
    has(h.wait_prompt("mock_claude#02", 1), "THIRD")
    h.done("mock_claude#02", "THIRD DONE")
    h.done("dev", "SECOND DONE")
    assert_true(prompts(h, "lead#01") == 1, "still waiting")
    h.done("mock_claude#01", "FIRST DONE")
    local collect = h.wait_prompt("lead#01", 2)
    for _, part in ipairs({ "FIRST DONE", "SECOND DONE", "THIRD DONE", '"new":true' }) do
      has(collect, part)
    end
    hand_out(h, "lead#01", "mock_claude#03")
    reopen(h)
    has_agents(h, "lead#01", "dev", "mock_claude#01", "mock_claude#02", "mock_claude#03")
  end)
end)

run_test("delegate: with only a reviewer, the lead must assign work and can add workers on another provider", function()
  with_group(function(h)
    add_agents(h, "mock_claude:critic role:reviewer")
    h.say("/delegate @mock_claude GOAL")
    local prompt = h.wait_prompt("lead#01", 1)
    has(prompt, "must hand out at least one task")
    has(prompt, "mock_codex")
    h.done("lead#01", "TOO EARLY")
    local correction = h.wait_prompt("lead#01", 2)
    has(correction, "must assign work")
    has(correction, "mock_codex")
    has_agents(h, "lead#01", "critic")
    h.done("lead#01", new_block(
      { new = true, provider = "mock_codex", task = "BUILD" },
      "DOCUMENT",
      { new = true, provider = "mock_codex", task = "TEST" }
    ))
    for name, task in pairs({ ["mock_codex#01"] = "BUILD", ["mock_claude#01"] = "DOCUMENT", ["mock_codex#02"] = "TEST" }) do
      has(h.wait_prompt(name, 1), task)
      assert_true(h.running(name).provider == name:match("^([^#]+)"), name)
      h.done(name, task .. " DONE")
    end
    assert_true(prompts(h, "critic") == 0)
    local collect = h.wait_prompt("lead#01", 3)
    for _, part in ipairs({ "BUILD DONE", "DOCUMENT DONE", "TEST DONE", "mock_agy" }) do
      has(collect, part)
    end
    h.done("lead#01", "RESULT")
    reopen(h)
    has_agents(h, "lead#01", "critic", "mock_claude#01", "mock_codex#01", "mock_codex#02")
    assert_true(h.g.topics["mock_codex#01"].provider == "mock_codex")
    h.say("/delegate @mock_claude AGAIN")
    h.wait_prompt("lead#01", 1)
    hand_out(h, "lead#01", "mock_codex#01")
  end)
end)

run_test("delegate: an existing agent can work even when its provider cannot be added by the lead", function()
  with_stubs(config.options, { delegate = { providers = { "mock_claude" } } }, function()
    with_group(function(h)
      add_agents(h, "mock_codex:dev")
      h.say("/delegate @mock_claude GOAL")
      h.wait_prompt("lead#01", 1)
      h.done("lead#01", new_block("FIRST", { new = true, provider = "mock_codex", task = "SECOND" }))
      h.wait_prompt("lead#01", 2)
      has_agents(h, "lead#01", "dev")
      assert_true(#messages(h, "work") == 0 and not h.g._numbers.mock_claude and not h.g._numbers.mock_codex)
      hand_out(h, "lead#01", "dev")
    end)
  end)
end)

run_test("delegate: rejected rounds never create workers or consume their numbers", function()
  with_group(function(h)
    h.say("/delegate @mock_claude GOAL")
    h.wait_prompt("lead#01", 1)
    local mark = messages(h, "root")[1].delegation
    for _, bad in ipairs({
      new_block("ok", { new = true, task = "x", provider = "unknown" }),
      new_block("ok", { new = true, task = "x", provider = " " }),
      new_block("ok", { new = true, task = "x", provider = false }),
      new_block("ok", { new = true, task = "x", provider = "mock_codex", role = "reviewer" }),
      new_block("ok", { new = true, task = "x", agent = "dev" }),
      new_block("ok", { new = true, task = "x", resume = "#r1" }),
      new_block("ok", { new = true, task = "x", workflow = "pair" }),
      new_block("ok", " "), new_block("1", "2", "3", "4", "5"),
    }) do
      local plan = h.g:_read_plan(mark, bad)
      assert_true(plan.err and not plan.tasks, bad)
    end
    h.done("lead#01", new_block("ok", "missing #r999"))
    has(h.wait_prompt("lead#01", 2), "no answer #r999")
    has_agents(h, "lead#01")
    h.done("lead#01", "NO PLAN")
    has(last_answer(h, "lead#01").text, "first round needs")
    assert_true(#h.g._tasks == 0 and not h.g._numbers.mock_claude, "nothing allocated")
    reopen(h)
    has_agents(h, "lead#01")
    assert_true(messages(h, "root")[1].delegation.required, "required after restart")
  end)
end)

local function labels(h, line)
  local out
  require("huddle.completion").get_completions(h.g, line, 0, #line, function(res)
    out = table.concat(vim.tbl_map(function(item) return item.label end, res.items), ",")
  end)
  wait_for(function() return out end, 3000, "completion of " .. line)
  return out
end

run_test("delegate: workers accept replies and management commands but no new channel tasks", function()
  with_group(function(h)
    local worker = "mock_claude#01"
    h.say("/delegate @mock_claude ONE")
    h.wait_prompt("lead#01", 1)
    h.done("lead#01", new_block("FIRST"))
    h.wait_prompt(worker, 1)
    assert_true(h.g:is_worker(worker) and not h.g:is_lead(worker))
    assert_true(not group_mod.options_label(h.g.topics[worker].options) and not h.member(worker).chosen_options)
    for _, line in ipairs({ "@", "/delegate @", "/handoff other @" }) do
      lacks(labels(h, line), worker)
    end
    for _, cmd in ipairs({ "reply", "cancel", "remove", "reset", "focus", "context" }) do
      has(labels(h, "/" .. cmd .. " @"), "@" .. worker)
    end
    for _, line in ipairs({ "@mock_claude#1 go", "/delegate @mock_claude#01 go", "/handoff other @mock_claude#01 go", "/review @mock_claude#01 go" }) do
      refused(h, line, "worker added by /delegate")
      h.noted("/reply")
    end
    refused(h, "@mock_claude go", "every mock_claude in this channel only takes replies; /add mock_claude")
    lacks(table.concat(h.notes), worker)
    h.notes = {}
    h.v:mention(worker)
    h.noted("worker added by /delegate")
    h.say("/reply @" .. worker .. " @" .. worker .. " MORE")
    local waiting = assert(h.g:editable_messages()[1])
    assert_true(h.g:edit_message(waiting, "@" .. worker .. " CHANGED"))
    h.done(worker, "DONE")
    has(h.wait_prompt(worker, 2), "CHANGED")
    h.done(worker, "DONE AGAIN")
    h.wait_prompt("lead#01", 2)
    h.done("lead#01", "RESULT")
  end)
end)

run_test("delegate: clear keeps worker provenance and leaves user-added agents available", function()
  with_group(function(h)
    local worker, own = "mock_claude#02", "mock_claude#01"
    add_agents(h, "mock_claude")
    h.say("/delegate @mock_claude ONE")
    h.wait_prompt("lead#01", 1)
    h.done("lead#01", new_block({ agent = own, task = "FIRST" }, "SECOND"))
    for _, name in ipairs({ own, worker }) do
      h.wait_prompt(name, 1)
      h.done(name, "DONE")
    end
    h.wait_prompt("lead#01", 2)
    h.done("lead#01", "RESULT")
    reopen(h)
    assert_true(h.g:is_worker(worker) and not h.g:is_worker(own))
    h.say("/clear")
    reopen(h)
    refused(h, "@" .. worker .. " DIRECT", "worker added by /delegate")
    h.say("@" .. own .. " DIRECT")
    has(h.wait_prompt(own, 1), "DIRECT")
    h.done(own, "OK")
    h.say("/delegate @mock_claude TWO")
    h.wait_prompt("lead#01", 1)
    h.done("lead#01", block(worker, "PART"))
    h.wait_prompt(worker, 1)
    h.done(worker, "PART DONE")
    h.wait_prompt("lead#01", 2)
    local answer = last_answer(h, worker)
    h.done("lead#01", new_block({ agent = worker, resume = answer.id, task = "AGAIN" }))
    has(h.wait_prompt(worker, 2), "AGAIN")
    assert_true(h.g:thread_of(h.running(worker)) == (answer.thread or worker))
    h.done(worker, "DONE AGAIN")
    h.wait_prompt("lead#01", 3)
    h.done("lead#01", "RESULT")
    assert_true(h.g:fork("copy"))
    local copy = group_mod.new({ cwd = h.cwd, channel = "copy" })
    assert_true(copy:is_worker(worker) and not copy:is_worker(own))
    h.say("/remove @" .. worker)
    h.say("/add mock_claude DIRECT")
    has(h.wait_prompt("mock_claude#03", 1), "DIRECT")
    h.done("mock_claude#03", "OK")
  end)
end)

run_test("delegate: an agent that the user added in another Neovim under the number of a worker stays available", function()
  with_group(function(h)
    local name = "mock_claude#01"
    local other = group_mod.new({ cwd = h.cwd, channel = h.g.channel })
    h.say("/delegate @mock_claude ONE")
    h.wait_prompt("lead#01", 1)
    h.done("lead#01", new_block("FIRST"))
    h.wait_prompt(name, 1)
    assert_true(other:send_prompt("/add mock_claude"))
    assert_true(other.topics[name] and not other:is_worker(name))
    other:close()
    reopen(h)
    assert_true(h.g.topics[name] and not h.g:is_worker(name))
    h.say("@" .. name .. " DIRECT")
    has(h.wait_prompt(name, 1), "DIRECT")
  end)
end)

run_test("delegate: a worker accepts a reply, is used again, and survives a restart", function()
  with_group(function(h)
    h.say("/delegate @mock_claude ONE")
    h.wait_prompt("lead#01", 1)
    hand_out(h, "lead#01", "mock_claude#01")
    local reply = "/reply #r" .. last_answer(h, "mock_claude#01").id .. " @mock_claude#01 DIRECT"
    refused(h, reply .. "\n@mock_claude#1 extra", "only one task")
    h.say(reply)
    has(h.wait_prompt("mock_claude#01", 2), "DIRECT")
    h.done("mock_claude#01", "OK")
    h.say("/delegate @mock_claude TWO")
    h.wait_prompt("lead#01", 3)
    hand_out(h, "lead#01", "mock_claude#01")
    has_agents(h, "lead#01", "mock_claude#01")

    reopen(h)
    has_agents(h, "lead#01", "mock_claude#01")
    assert_true(h.g:is_lead("lead#01") and not h.g:is_lead("mock_claude#01"), vim.inspect(h.g.topics))
    assert_true(h.g.topics["mock_claude#01"].provider == "mock_claude", "saved")
    h.say("/delegate @mock_claude THREE")
    h.wait_prompt("lead#01", 1)
    has_agents(h, "lead#01", "mock_claude#01")
    hand_out(h, "lead#01", "mock_claude#01")
    -- Another provider leads: the agent that is there is enough.
    h.say("/delegate @mock_codex FOUR")
    has(h.wait_prompt("lead#02", 1), "- mock_claude#01 (runs on mock_claude)")
    has_agents(h, "lead#01", "lead#02", "mock_claude#01")
  end)
end)

run_test("delegate: no agent is added beside one of the user, also of another provider or with a role", function()
  for _, added in ipairs({ "mock_codex:dev", "mock_codex:dev role:reviewer", "mock_claude:dev" }) do
    with_group(function(h)
      h.say("/add " .. added)
      h.say("/delegate @mock_claude GOAL")
      has(h.wait_prompt("lead#01", 1), "- dev (runs on")
      has_agents(h, "dev", "lead#01")
      hand_out(h, "lead#01", "dev")
    end)
  end
end)

run_test("delegate: other leads take no tasks, so an agent is added beside them, with the next number", function()
  with_group(function(h)
    h.say("/delegate @mock_claude ONE")
    h.wait_prompt("lead#01", 1)
    hand_out(h, "lead#01", "mock_claude#01")
    h.say("/remove @mock_claude#01")
    has_agents(h, "lead#01")

    h.say("/delegate @mock_codex TWO")
    local prompt = h.wait_prompt("lead#02", 1)
    has_agents(h, "lead#01", "lead#02")
    has(prompt, '"new":true')
    lacks(prompt, "- lead#01 (runs on")
    hand_out(h, "lead#02", "mock_codex#01")

    -- The number of a removed agent is not given again, also after a restart.
    h.say("/remove @mock_codex#01")
    reopen(h)
    has_agents(h, "lead#01", "lead#02")
    h.say("/delegate @mock_claude THREE")
    has(h.wait_prompt("lead#01", 1), '"new":true')
    has_agents(h, "lead#01", "lead#02")
    hand_out(h, "lead#01", "mock_claude#02")
    h.say("/add mock_claude")
    has_agents(h, "lead#01", "lead#02", "mock_claude#02", "mock_claude#03")
  end)
end)

run_test("delegate: an agent of the user that leads alone gets another one of its provider", function()
  for _, case in ipairs({
    { add = "mock_codex:lead", lead = "lead", new = "mock_codex#01" },
    { add = "mock_codex:boss", lead = "boss", new = "mock_codex#01" },
    { add = "mock_codex", lead = "mock_codex#01", new = "mock_codex#02" },
  }) do
    with_group(function(h)
      add_agents(h, case.add)
      h.say("/delegate @" .. case.lead .. " GOAL")
      local prompt = h.wait_prompt(case.lead, 1)
      has_agents(h, case.lead)
      has(prompt, '"new":true')
      lacks(prompt, "- " .. case.lead .. " (runs on")
      hand_out(h, case.lead, case.new)
      h.say("/delegate @" .. case.lead .. " AGAIN")
      h.wait_prompt(case.lead, 3)
      has_agents(h, case.lead, case.new)
    end)
  end
end)

run_test("delegate: a provider that is called lead gets a lead and an agent with different names", function()
  local all = vim.tbl_extend("force", config.options.providers, { lead = config.options.providers.mock_claude })
  with_stubs(config.options, { providers = all, delegate = { providers = { "lead" } } }, function()
    with_group(function(h)
      h.say("/delegate @lead GOAL")
      wait_for(function() return next(h.prompts) ~= nil end, 5000, "prompt of the lead")
      local lead = next(h.prompts)
      local function other()
        local names = h.g:topic_names()
        assert_true(#names == 2 and vim.list_contains(names, lead), vim.inspect(names))
        local name = names[1] == lead and names[2] or names[1]
        assert_true(h.g:is_lead(lead) and not h.g:is_lead(name), vim.inspect(h.g.topics))
        assert_true(h.g.topics[lead].provider == "lead" and h.g.topics[name].provider == "lead", vim.inspect(h.g.topics))
        return name
      end
      local name = "lead#02"
      hand_out(h, lead, name)
      assert_true(other() == name, "ordinary worker")
      reopen(h)
      assert_true(other() == name, "after a restart")
      h.say("/delegate @lead AGAIN")
      h.wait_prompt(lead, 1)
      assert_true(other() == name, "used again")
    end)
  end)
end)

run_test("delegate: a goal that is refused adds neither a lead nor an agent", function()
  with_group(function(h)
    local function check(text, why)
      local names, said = h.g:topic_names(), #h.g.messages
      refused(h, text, why)
      has_agents(h, unpack(names))
      assert_true(#h.g.messages == said and #h.g._tasks == 0, "nothing was sent: " .. text)
    end
    local function check_all(target)
      check("/delegate @" .. target, "say what the goal is")
      check("/delegate @" .. target .. " see #r9", "no answer #r9")
      check("/goal @" .. target .. " go until: ", "say when the goal is reached")
      with_stubs(config.options, { workflows = {} }, function()
        check("/goal @" .. target .. " go", "the condition could not be checked")
      end)
      with_stubs(config.options, { delegate = { providers = { "mock_agy" } } }, function()
        check("/delegate @" .. target .. " go", "cannot lead")
      end)
      with_stubs(require("huddle.providers"), { resolve = function() return nil, "CANNOT START" end }, function()
        check("/delegate @" .. target .. " go", "CANNOT START")
      end)
      h.g._foreign_tasks = true
      check("/delegate @" .. target .. " go", "another Neovim")
      h.g._foreign_tasks = nil
    end
    check_all("mock_claude")
    has_agents(h)
    h.say("/add mock_claude:boss")
    check_all("boss")
    h.say("/remove @boss")
    h.say("/add mock_claude:critic role:reviewer")
    check("/delegate @critic go", "critic has the role reviewer")
    h.say("/remove @critic")

    -- What was refused has used up no number.
    h.say("/delegate @mock_claude GOAL")
    h.wait_prompt("lead#01", 1)
    has_agents(h, "lead#01")
  end)
end)

---Run fn while the CLI of this provider cannot be found.
local function without_cli(name, fn)
  local broken = vim.tbl_extend("force", config.options.providers[name], { cmd = { "/no/such/cli" } })
  with_stubs(config.options, { providers = vim.tbl_extend("force", config.options.providers, { [name] = broken }) }, fn)
end

run_test("delegate: an agent whose CLI cannot start takes no tasks, so another one is added", function()
  with_group(function(h)
    add_agents(h, "mock_codex:dev")
    without_cli("mock_codex", function()
      h.say("/delegate @mock_claude ONE")
      local prompt = h.wait_prompt("lead#01", 1)
      has_agents(h, "dev", "lead#01")
      has(prompt, '"new":true')
      lacks(prompt, "- dev (runs on")
      local rules = prompt:match("The user has put you in charge.*") or ""
      has(rules, "mock_agy")
      lacks(rules, "mock_codex")
      local plan = h.g:_read_plan(messages(h, "root")[1].delegation, new_block({ new = true, provider = "mock_codex", task = "x" }))
      assert_true(plan.err and not plan.tasks, "the requested provider has no CLI")
      h.done("lead#01", block("dev", "x"))
      has(h.wait_prompt("lead#01", 2), 'is for "dev", which is not one of the agents:')
      hand_out(h, "lead#01", "mock_claude#01")
      h.say("/delegate @mock_claude TWO")
      h.wait_prompt("lead#01", 4)
      hand_out(h, "lead#01", "mock_claude#01")
      has_agents(h, "dev", "lead#01", "mock_claude#01")
    end)
    -- It was not taken out, and takes tasks when its CLI is there again.
    h.say("/delegate @mock_claude THREE")
    h.wait_prompt("lead#01", 6)
    has_agents(h, "dev", "lead#01", "mock_claude#01")
    hand_out(h, "lead#01", "dev")
  end)
end)

run_test("delegate: an agent whose CLI cannot start is left out beside one that can, and none is added", function()
  with_group(function(h)
    add_agents(h, "mock_codex:broken", "mock_agy:dev")
    without_cli("mock_codex", function()
      h.say("/delegate @mock_claude GOAL")
      local prompt = h.wait_prompt("lead#01", 1)
      has_agents(h, "broken", "dev", "lead#01")
      has(prompt, "- dev (runs on mock_agy)")
      lacks(prompt, "- broken (runs on")
      -- One that works on something else can start another session.
      h.say("@dev BUSY")
      h.wait_prompt("dev", 1)
      h.say("/delegate @mock_claude NEXT")
      has_agents(h, "broken", "dev", "lead#01")
    end)
  end)
end)

run_test("delegate: an agent whose role is not configured any more takes no tasks, and not without its limits", function()
  local roles = vim.tbl_extend("force", config.options.roles or {}, { mine = { prompt = "MINE" } })
  with_group(function(h)
    with_stubs(config.options, { roles = roles }, function()
      h.say("/add mock_claude:dev role:mine")
      has_agents(h, "dev")
    end)
    h.say("/delegate @mock_claude GOAL")
    local prompt = h.wait_prompt("lead#01", 1)
    has_agents(h, "dev", "lead#01")
    lacks(prompt, "- dev (runs on")
    assert_true(h.g.topics.dev.options.role == "mine", "it keeps its role")
    hand_out(h, "lead#01", "mock_claude#01")
  end)
end)

run_test("delegate: an agent whose provider was removed takes no tasks, and is back with its provider", function()
  with_group(function(h)
    add_agents(h, "mock_codex:dev")
    local left = { mock_agy = config.options.providers.mock_agy, mock_claude = config.options.providers.mock_claude }
    with_stubs(config.options, { providers = left, default_provider = "mock_claude" }, function()
      h.say("/delegate @mock_claude GOAL")
      local prompt = h.wait_prompt("lead#01", 1)
      has_agents(h, "lead#01")
      lacks(prompt, "- dev (runs on")
      hand_out(h, "lead#01", "mock_claude#01")
      reopen(h)
      h.say("/delegate @mock_claude AGAIN")
      h.wait_prompt("lead#01", 1)
      has_agents(h, "lead#01", "mock_claude#01")
      hand_out(h, "lead#01", "mock_claude#01")
    end)
    reopen(h)
    has_agents(h, "dev", "lead#01", "mock_claude#01")
    h.say("/delegate @mock_claude LAST")
    has(h.wait_prompt("lead#01", 1), "- dev (runs on mock_codex)")
    has_agents(h, "dev", "lead#01", "mock_claude#01")
  end)
end)

run_test("delegate: lead#01 that the user added leads, and stays an ordinary agent of the provider lead", function()
  local all = vim.tbl_extend("force", config.options.providers, { lead = config.options.providers.mock_claude })
  with_stubs(config.options, { providers = all, delegate = { providers = { "lead" } } }, function()
    with_group(function(h)
      add_agents(h, "lead")
      h.say("/delegate @lead#01 GOAL")
      local prompt = h.wait_prompt("lead#01", 1)
      has_agents(h, "lead#01")
      has(prompt, '"new":true')
      hand_out(h, "lead#01", "lead#02")
      for _ = 1, 2 do
        assert_true(not h.g:is_lead("lead#01") and not h.g:is_lead("lead#02"), vim.inspect(h.g.topics))
        reopen(h)
      end
      h.say("/delegate @lead#01 AGAIN")
      h.wait_prompt("lead#01", 1)
      has_agents(h, "lead#01", "lead#02")
      hand_out(h, "lead#01", "lead#02")
      h.say("/delegate @lead OTHER")
      has(h.wait_prompt("lead#03", 1), "- lead#01 (runs on lead)")
      has_agents(h, "lead#01", "lead#02", "lead#03")
      assert_true(h.g:is_lead("lead#03") and not h.g:is_lead("lead#01"), vim.inspect(h.g.topics))
    end)
  end)
end)

run_test("delegate: an empty channel can use the last worker number on another allowed provider", function()
  local options = { delegate = { providers = { "mock_claude", "mock_codex" } } }
  with_stubs(config.options, options, function()
    with_group(function(h)
      h.g._numbers.mock_claude, h.g._numbers.mock_codex = 9999, 9998
      local ok, err = h.g:delegate("mock_claude", "GOAL")
      assert_true(ok, err)
      local prompt = h.wait_prompt("lead#01", 1)
      local rules = prompt:match("The user has put you in charge.*") or ""
      has(rules, '"provider":"mock_codex"')
      lacks(rules, "mock_claude")
      h.done("lead#01", new_block({ new = true, provider = "mock_codex", task = "BUILD" }))
      has(h.wait_prompt("mock_codex#9999", 1), "BUILD")
      has_agents(h, "lead#01", "mock_codex#9999")
      assert_true(h.g._numbers.mock_claude == 9999 and h.g._numbers.mock_codex == 9999)
      h.done("mock_codex#9999", "BUILT")
      has(h.wait_prompt("lead#01", 2), "BUILT")
      h.done("lead#01", "RESULT")
    end)
    with_group(function(h)
      h.g._numbers.mock_claude, h.g._numbers.mock_codex = 9999, 9999
      refused(h, "/delegate @mock_claude GOAL", "9999")
      has_agents(h)
      assert_true(#h.g.messages == 0 and #h.g._tasks == 0 and not h.g._numbers.lead)
    end)
  end)
end)

run_test("delegate: no agent gets a number that cannot be mentioned, and then none of them is added", function()
  local all = vim.tbl_extend("force", config.options.providers, { lead = config.options.providers.mock_claude })
  with_stubs(config.options, { providers = all, delegate = { providers = { "lead", "mock_claude" } } }, function()
    for _, case in ipairs({
      { "/delegate @mock_claude GOAL", { lead = 9999 } },
      -- A new lead takes the last lead# number whichever provider it runs on.
      { "/delegate @lead GOAL", { lead = 9998, mock_claude = 9999 } },
      { "/delegate @mock_claude GOAL", { lead = 9998, mock_claude = 9999 } },
      { "/add mock_claude", { mock_claude = 9999 } },
      { "/add mock_codex,mock_claude", { mock_claude = 9999 } },
      { "/add mock_claude do it", { mock_claude = 9999 } },
      { "/add mock_codex,mock_claude do it", { mock_claude = 9999 } },
    }) do
      with_group(function(h)
        for name, number in pairs(case[2]) do
          h.g._numbers[name] = number
        end
        local before = vim.deepcopy(h.g._numbers)
        refused(h, case[1], "9999")
        has_agents(h)
        assert_true(#h.g.messages == 0 and #h.g._tasks == 0, "nothing was sent: " .. case[1])
        assert_true(vim.deep_equal(h.g._numbers, before), "no number is used up: " .. vim.inspect(h.g._numbers))
        reopen(h)
        has_agents(h)
      end)
    end
    with_group(function(h)
      h.g._numbers.mock_claude = 9998
      h.say("/delegate @mock_claude GOAL")
      h.wait_prompt("lead#01", 1)
      has_agents(h, "lead#01")
      h.done("lead#01", new_block("one", "two"))
      has(h.wait_prompt("lead#01", 2), "9999")
      has_agents(h, "lead#01")
      hand_out(h, "lead#01", "mock_claude#9999")
      refused(h, "@mock_claude#9999 DIRECT", "worker added by /delegate")
      h.say("/reply #r" .. last_answer(h, "mock_claude#9999").id .. " DIRECT")
      has(h.wait_prompt("mock_claude#9999", 2), "DIRECT")
      h.done("mock_claude#9999", "OK")
      h.say("/delegate @mock_claude AGAIN") -- needs no new one
      h.wait_prompt("lead#01", 4)
    end)
  end)
end)

run_test("delegate: the notice about new agents names one that takes work, never the lead", function()
  with_group(function(h)
    h.say("/delegate @mock_claude GOAL")
    h.wait_prompt("lead#01", 1)
    hand_out(h, "lead#01", "mock_claude#01")
    for _ = 1, 2 do
      h.has("Added lead#01")
      h.lacks("Give it work with @lead#01")
      reopen(h)
    end
  end)
  with_group(function(h)
    add_agents(h, "mock_codex:lead") -- the name that the user chose is an ordinary one
    h.has("Added lead. Give it work with @lead")
    h.say("/delegate @mock_claude GOAL")
    h.wait_prompt("lead#01", 1)
    hand_out(h, "lead#01", "lead")
    for _ = 1, 2 do
      h.has("Added lead#01")
      h.lacks("Give it work with @lead#01")
      reopen(h)
    end
  end)
  local all = vim.tbl_extend("force", config.options.providers, { lead = config.options.providers.mock_claude })
  with_stubs(config.options, { providers = all, delegate = { providers = { "lead" } } }, function()
    with_group(function(h)
      h.say("/delegate @lead GOAL")
      h.wait_prompt("lead#01", 1)
      hand_out(h, "lead#01", "lead#02")
      h.lacks("Give it work with @lead#01")
    end)
    with_group(function(h)
      add_agents(h, "lead")
      h.has("Added lead#01. Give it work with @lead#01")
    end)
  end)
end)

run_test("delegate: an added lead takes only replies, and is offered nowhere else", function()
  with_group(function(h)
    add_agents(h, "mock_claude:dev", "mock_codex:boss")
    h.say("/delegate @mock_claude ONE")
    h.wait_prompt("lead#01", 1)
    for _, line in ipairs({ "/delegate ", "/delegate @lead", "/reply @", "/cancel @", "@dev after:" }) do
      lacks(labels(h, line), "lead#01")
    end
    has(labels(h, "/reply #"), h.running("lead#01").live_id)
    refused(h, "@lead#01 go", "lead#01 only leads a /delegate")
    refused(h, "/delegate @lead#1 go", "lead#01 only leads a /delegate")
    h.say("/reply @lead#01 WHILE")
    h.done("lead#01", block("dev", "CHECK"))
    h.wait_prompt("dev", 1)
    has(h.wait_prompt("lead#01", 2), "WHILE")
    h.done("lead#01", "RESULT 2")
    h.done("dev", "CHECKED")
    has(h.wait_prompt("lead#01", 3), "CHECKED")
    h.done("lead#01", "RESULT")
    local id = last_answer(h, "lead#01").id

    local tasks, said = #h.g._tasks, #h.g.messages
    refused(h, "/delegate", "name the agent")
    h.noted("@dev")
    h.noted("@mock_claude")
    lacks(table.concat(h.notes, "\n"), "@lead#01")
    for _, text in ipairs({ "@lead#01 go", "@lead#1 go", "@dev and @lead#01 go", "@lead#01 #r" .. id .. " go", "/delegate @lead#01 go" }) do
      refused(h, text, "lead#01 only leads a /delegate")
    end
    refused(h, "@mock_claude go", "/add mock_claude opens a new one")
    lacks(table.concat(h.notes, "\n"), "@lead#01")
    assert_true(#h.g._tasks == tasks and #h.g.messages == said, "nothing was sent")

    for _, line in ipairs({ "/delegate @", "@", "@lead", "@dev go\t@" }) do
      lacks(labels(h, line), "lead#01")
    end
    has(labels(h, "@"), "@dev")
    for _, cmd in ipairs({ "remove", "reset", "focus", "context", "retry" }) do
      lacks(labels(h, "/" .. cmd .. " @"), "lead#01")
    end
    has(labels(h, "/remove @"), "@dev")
    has(labels(h, "/reply #r"), "#r" .. id)
    h.notes = {}
    h.v:mention("lead#01")
    h.noted("lead#01 only leads a /delegate")
    lacks(h.v:get_prompt_text(), "lead#01")

    h.say("/delegate @mock_codex TWO")
    local prompt = h.wait_prompt("lead#02", 1)
    has(prompt, "- dev (runs on")
    lacks(prompt, "- lead#01 (runs on")
    h.done("lead#02", block("lead#01", "x"))
    has(h.wait_prompt("lead#02", 2), 'is for "lead#01", which is not one of the agents')
    hand_out(h, "lead#02", "dev")

    -- Also when its session is gone, and in an edit of a reply that waits.
    h.say("/reset @lead#01")
    h.say("/reply #r" .. id .. " AFTER RESET")
    has(h.wait_prompt("lead#01", 4), "AFTER RESET")
    h.say("/reply @lead#01 LATER")
    local waiting = assert(h.g:editable_messages()[1], "the reply waits")
    local before = #h.g._tasks
    local ok, err = h.g:edit_message(waiting, "@lead#01 CHANGED\n@lead#01 extra")
    assert_true(not ok and err:find("only one task", 1, true) ~= nil and #h.g._tasks == before, tostring(err))
    assert_true(h.g:edit_message(waiting, "@lead#01 CHANGED"))
    h.done("lead#01", "RESULT 4")
    has(h.wait_prompt("lead#01", 5), "CHANGED")
    h.done("lead#01", "RESULT 5")

    -- The agent whose answer is the last can write the draft of a handoff.
    h.say("/handoff other check it")
    has(h.wait_prompt("lead#01", 6), "check it")
  end)
end)

run_test("delegate: a reply gives a lead only one task, and /handoff does not take its name", function()
  with_group(function(h)
    add_agents(h, "mock_claude:dev", "mock_claude:qa")
    h.say("/delegate @mock_claude GOAL")
    h.wait_prompt("lead#01", 1)
    hand_out(h, "lead#01", "qa")
    local id = last_answer(h, "lead#01").id
    local said = #h.g.messages
    for _, text in ipairs({ "@lead#01 one\n@lead#1 two", "@lead#01 one\n@dev x\n@lead#01 two" }) do
      refused(h, "/reply #r" .. id .. " " .. text, "only one task")
    end
    local ok, err = h.g:send_prompt("@lead#01 one\n@lead#01 two", "lead#01")
    assert_true(not ok and err:find("only one task", 1, true) ~= nil, "from its log: " .. tostring(err))
    refused(h, "/handoff other @lead#01 check", "lead#01 only leads a /delegate")
    assert_true(#h.g._tasks == 0 and #h.g.messages == said, "nothing was sent")

    h.say("@dev hi")
    h.wait_prompt("dev", 1)
    h.done("dev", "HI")
    refused(h, "/reply #r" .. last_answer(h, "dev").id .. " @lead#01 go", "lead#01 only leads a /delegate")
    h.say("/reply #r" .. id .. " @lead#01 one, as lead#01 said\n@dev two")
    has(h.wait_prompt("lead#01", 3), "one, as")
    h.wait_prompt("dev", 2)
    assert_true(#h.g._tasks == 2, "one task each")
  end)
end)

run_test("delegate: the keys of /tasks say what an added lead takes, also after /clear", function()
  with_group(function(h)
    add_agents(h, "mock_claude:dev")
    h.say("/delegate @mock_claude GOAL")
    h.wait_prompt("lead#01", 1)
    hand_out(h, "lead#01", "dev")
    local function press_on_lead(key, hint)
      h.notes = {}
      h.say("/tasks")
      local panel
      wait_for(function()
        panel = h.v._tasks_panel
        return panel ~= nil
      end, 3000, "panel")
      for i, entry in ipairs(panel.list) do
        if entry.name == "lead#01" then
          vim.api.nvim_win_set_cursor(panel.win, { 2 * i - 1, 0 })
        end
      end
      vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
      h.noted(hint)
      lacks(h.v:get_prompt_text(), "lead#01")
      if h.v._tasks_panel then
        h.v._tasks_panel.close()
      end
    end
    press_on_lead("@", "lead#01 only leads a /delegate")
    h.say("/clear")
    for _, key in ipairs({ "<CR>", "l", "r", "x", "e" }) do
      press_on_lead(key, "lead#01 has no answer yet; give it a goal with /delegate @mock_claude")
    end
    press_on_lead("@", "lead#01 only leads a /delegate")
  end)
end)

run_test("delegate: the added lead of a provider that is called lead takes only replies too", function()
  local providers = vim.tbl_extend("force", config.options.providers, { lead = config.options.providers.mock_claude })
  with_stubs(config.options, { providers = providers, delegate = { providers = { "lead" } } }, function()
    with_group(function(h)
      add_agents(h, "lead")
      h.say("/delegate @lead GOAL")
      has(h.wait_prompt("lead#02", 1), "- lead#01 (runs on lead)")
      hand_out(h, "lead#02", "lead#01")
      for _ = 1, 2 do
        assert_true(h.g:is_lead("lead#02") and not h.g:is_lead("lead#01"), vim.inspect(h.g.topics))
        refused(h, "@lead#02 go", "lead#02 only leads a /delegate")
        reopen(h)
      end
      h.say("/delegate @lead AGAIN")
      has(h.wait_prompt("lead#02", 1), "AGAIN")
      hand_out(h, "lead#02", "lead#01")
      h.say("@lead#01 go")
      h.wait_prompt("lead#01", 2)
      h.done("lead#01", "OK")
      h.say("/clear")
      reopen(h)
      assert_true(h.g:is_lead("lead#02") and not h.g:is_lead("lead#01"), "after /clear")
    end)
  end)
end)

run_test("delegate: a lead keeps its name and provider beside an agent that is called lead, and after /clear", function()
  with_group(function(h)
    add_agents(h, "mock_codex:lead", "mock_claude")
    h.say("/delegate @mock_claude GOAL")
    has(h.wait_prompt("lead#01", 1), "- mock_claude#01 (runs on mock_claude)")
    hand_out(h, "lead#01", "mock_claude#01")
    h.say("@lead ONE")
    has(h.wait_prompt("lead", 1), "ONE")
    h.done("lead", "OK")
    h.say("/clear")
    reopen(h)
    assert_true(h.g.topics["lead#01"].provider == "mock_claude", vim.inspect(h.g.topics))
    assert_true(h.g.topics["lead"].provider == "mock_codex", vim.inspect(h.g.topics))
  end)
end)

run_test("delegate: what looks like a mention or a command in a task is text", function()
  with_group(function(h)
    start(h)
    h.done("lead", block("dev", "/add mock_claude x\n@qa after:lead do it\n```\ncode\n```"))
    has(h.wait_prompt("dev", 1), "/add mock_claude x\n@qa after:lead do it")
    assert_true(prompts(h, "qa") == 0 and #h.g:topic_names() == 3 and #h.g._tasks == 2)
  end)
end)

run_test("delegate: an agent that nobody put in charge starts no others", function()
  with_group(function(h)
    add_agents(h, "mock_codex:lead", "mock_claude:dev")
    h.say("@lead do it")
    h.wait_prompt("lead", 1)
    h.done("lead", "OK\n" .. block("dev", "x"))
    vim.wait(50)
    assert_true(prompts(h, "dev") == 0 and #h.g._tasks == 0 and prompts(h, "lead") == 1)
    has(last_answer(h, "lead").text, "huddle-delegate")
  end)
end)

run_test("delegate: the lead gets the other answers if a CLI ends or an agent is removed", function()
  with_group(function(h)
    add_agents(h, "mock_claude:third")
    start(h)
    h.done("lead", block("dev", "a", "qa", "b", "third", "c"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    h.wait_prompt("third", 1)
    crash(h, "dev")
    h.say("/remove qa")
    assert_true(prompts(h, "lead") == 1, "one is still working")
    h.done("third", "THIRD ANSWER")
    local prompt = h.wait_prompt("lead", 2)
    has(prompt, "THIRD ANSWER")
    has(prompt, "dev ended without a final answer (Failed: CLI process exited")
    has(prompt, "qa ended without a final answer (Cancelled: qa was removed)")
    lacks(prompt, "- qa (runs on")
  end)
end)

run_test("delegate: a wrong block is corrected once, and no task is given out before", function()
  with_group(function(h)
    start(h)
    h.done("lead", "PLAN\n" .. block("dev", "a", "qa", "see #r999"))
    local prompt = h.wait_prompt("lead", 2)
    has(prompt, "in task 2, there is no answer #r999")
    assert_true(#messages(h, "work") == 0 and prompts(h, "dev") == 0 and not last_answer(h, "lead"), "nothing yet")
    h.done("lead", "PLAN AGAIN\n" .. block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    assert_true(last_answer(h, "lead").text == "PLAN AGAIN", last_answer(h, "lead").text)
    -- The next turn can be corrected too, but one that stays wrong ends it.
    h.done("dev", "A")
    h.done("qa", "B")
    h.wait_prompt("lead", 3)
    h.done("lead", block("nobody", "x"))
    has(h.wait_prompt("lead", 4), 'is for "nobody"')
    h.done("lead", "BAD\n" .. block("nobody", "x"))
    vim.wait(50)
    assert_true(#h.g._tasks == 0 and #messages(h, "work") == 2 and prompts(h, "lead") == 4)
    has(last_answer(h, "lead").text, "nobody")
    h.has('lead has handed out no more tasks: task 1 is for "nobody"')
  end)
end)

run_test("delegate: nothing is handed out after the last round, and the answer says so", function()
  with_group(function(h)
    with_stubs(config.options, { delegate = { providers = config.options.delegate.providers, max_rounds = 1, max_tasks = 1 } }, function()
      has(start(h), "this is the last round")
      h.done("lead", block("dev", "a"))
      h.wait_prompt("dev", 1)
      h.done("dev", "A")
      local prompt = h.wait_prompt("lead", 2)
      has(prompt, "no more rounds are left")
      h.done("lead", "END\n" .. block("dev", "a", "qa", "b"))
      vim.wait(50)
      assert_true(prompts(h, "lead") == 2 and prompts(h, "dev") == 1 and #h.g._tasks == 0)
      local text = last_answer(h, "lead").text
      has(text, "END\n\nNot handed out: the limit of 1 round is reached.")
      lacks(text, "Handed out")
      lacks(text, "huddle-delegate")
    end)
  end)
end)

run_test("delegate: a reply to the working lead does not end it, and mixed answers are corrected", function()
  with_group(function(h)
    start(h)
    local sent = let_join(h, "lead")
    local member = h.member("lead")
    member:_on_event({ type = "assistant_delta", text = "FIRST\n" .. block("dev", "a") })
    h.say("/reply @lead also the docs")
    assert_true(#sent == 1, "joined")
    member.blocks[#member.blocks].steer = "applied"
    h.done("lead", "SECOND\n" .. block("dev", "b"))
    has(h.wait_prompt("lead", 2), "there are 2 blocks")
    h.done("lead", "BOTH\n" .. block("dev", "ab"))
    has(h.wait_prompt("dev", 1), "ab")
    h.done("dev", "A")
    h.wait_prompt("lead", 3)
    assert_true(#messages(h, "collect") == 1)
  end)
end)

run_test("delegate: the turn that collects is not added to another turn of the lead", function()
  with_group(function(h)
    start(h)
    h.done("lead", "PLAN\n" .. block("dev", "a"))
    h.wait_prompt("dev", 1)
    h.say("/reply #r1 a question")
    h.wait_prompt("lead", 2)
    let_join(h, "lead")
    h.done("dev", "A")
    local collect = task_of(h, "collect")
    assert_true(collect.state == "queued", "waits for the thread")
    local ok, why = h.g:can_send_now(collect)
    assert_true(not ok and why:find("turn of its own", 1, true) ~= nil, tostring(why))
    h.done("lead", "ANSWER\n" .. block("dev", "not for this"))
    has(h.wait_prompt("lead", 3), "round 1 are over")
    assert_true(#messages(h, "work") == 1)
  end)
end)

run_test("delegate: /cancel @lead stops the tasks also if the lead does something else, and /retry goes on", function()
  with_group(function(h)
    start(h)
    h.done("lead", block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    h.done("qa", "B")
    h.say("@lead something else")
    h.wait_prompt("lead", 2)
    h.say("/cancel @lead")
    wait_for(function() return #h.g._tasks == 0 end, 3000, "all is over")
    assert_true(task_of(h, "work", "dev").outcome == "cancelled" and task_of(h, "collect").outcome == "cancelled")
    assert_true(prompts(h, "lead") == 2, "no new round")
    h.prompts = {}
    h.say("/retry @lead")
    has(h.wait_prompt("dev", 1), "GOAL")
    assert_true(prompts(h, "qa") == 0, "that one is done")
    h.done("dev", "A AGAIN")
    wait_for(function() return task_of(h, "collect").state == "running" end, 3000, "collects")
    wait_for(function() return table.concat(h.prompts.lead or {}):find("A AGAIN", 1, true) ~= nil end, 3000, "gets the answers")
  end)
end)

run_test("delegate: one cancelled task blocks the lead until it is retried", function()
  with_group(function(h)
    start(h)
    h.done("lead", block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    h.say("/cancel @dev")
    wait_for(function() return task_of(h, "work", "dev").outcome == "cancelled" end, 3000, "cancelled")
    h.done("qa", "B")
    assert_true(prompts(h, "lead") == 1 and task_of(h, "collect").state == "queued", "blocked")
    h.has("Blocked:")
    h.say("/retry @dev")
    h.wait_prompt("dev", 2)
    h.done("dev", "A")
    h.wait_prompt("lead", 2)
  end)
end)

run_test("delegate: cancelling the lead before it answers hands out nothing", function()
  with_group(function(h)
    start(h)
    h.member("lead"):_on_event({ type = "assistant_delta", text = block("dev", "a") })
    h.say("/cancel @lead")
    wait_for(function() return h.running("lead") == nil end, 3000, "cancelled")
    vim.wait(50)
    assert_true(#messages(h, "work") == 0 and #h.g._tasks == 0)
  end)
end)

run_test("delegate: /remove @lead stops its tasks, and they are not offered again", function()
  with_group(function(h)
    start(h)
    h.done("lead", block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    h.say("/remove lead")
    wait_for(function() return #h.g._tasks == 0 end, 3000, "all is over")
    assert_true(task_of(h, "work", "dev").outcome == "cancelled" and task_of(h, "collect").outcome == "dropped")
    assert_true(#h.g:retry_choices() == 0, vim.inspect(vim.tbl_map(function(c) return c.name end, h.g:retry_choices())))
  end)
end)

run_test("delegate: a lead with a new session gets the goal and what it has handed out", function()
  with_group(function(h)
    start(h, "THE GOAL")
    h.done("lead", "ANALYSIS\n" .. block("dev", "TASK ONE"))
    h.wait_prompt("dev", 1)
    h.done("dev", "ONE DONE")
    h.wait_prompt("lead", 2)
    h.done("lead", "SECOND PLAN\n" .. block("qa", "TASK TWO"))
    h.wait_prompt("qa", 1)
    h.say("/reset lead")
    h.done("qa", "TWO DONE")
    local prompt = h.wait_prompt("lead", 3)
    for _, part in ipairs({ "THE GOAL", "SECOND PLAN", "TASK ONE", "TASK TWO", "TWO DONE" }) do
      has(prompt, part)
    end
    lacks(prompt, "ONE DONE")
  end)
end)

run_test("delegate: retrying the lead does not run a failed task again, also if its agent is gone", function()
  with_group(function(h)
    start(h)
    h.done("lead", block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    crash(h, "dev")
    h.done("qa", "B")
    h.wait_prompt("lead", 2)
    crash(h, "lead")
    assert_true(task_of(h, "collect").outcome == "failed")
    local offered = vim.tbl_map(function(choice) return choice.name end, h.g:retry_choices())
    assert_true(vim.deep_equal(offered, { "lead" }), vim.inspect(offered))
    h.say("/retry")
    h.wait_prompt("lead", 3)
    assert_true(prompts(h, "dev") == 1, "not again")
    crash(h, "lead", "PARTIAL")
    h.say("/remove dev")
    h.say("/retry @lead")
    has(h.wait_prompt("lead", 4), "rounds left")
    h.done("lead", "RESULT")
    assert_true(last_answer(h, "lead").text == "RESULT")
  end)
end)

run_test("delegate: recalling the goal takes everything with it", function()
  with_group(function(h)
    start(h, "SECRET goal")
    h.done("lead", "SECRET plan\n" .. block("dev", "SECRET a", "qa", "SECRET b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    h.done("dev", "SECRET answer")
    assert_true(h.g:recall({ messages(h, "root")[1] }))
    wait_for(function() return #h.g._tasks == 0 end, 3000, "all is over")
    vim.wait(50)
    assert_true(prompts(h, "lead") == 1, "no more rounds")
    lacks(table.concat(vim.fn.readfile(h.g:path()), "\n"), "SECRET")
    h.lacks("SECRET")
  end)
end)

run_test("delegate: recalling a task before the lead has read it changes nothing else, after that it ends", function()
  with_group(function(h)
    start(h)
    h.done("lead", block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    h.done("dev", "WITHDRAWN")
    assert_true(h.g:recall({ messages(h, "work")[1] }))
    h.done("qa", "B")
    local prompt = h.wait_prompt("lead", 2)
    lacks(prompt, "WITHDRAWN")
    has(prompt, "The user has withdrawn the answer of dev")
    assert_true(h.g:recall({ messages(h, "work")[2] }))
    h.done("lead", "NEXT\n" .. block("dev", "c"))
    vim.wait(50)
    assert_true(#messages(h, "work") == 2 and #h.g._tasks == 0, "stopped")
    has(last_answer(h, "lead").text, "NEXT\n\nNot handed out: a message that lead has read was recalled.")
    h.has("lead has handed out no more tasks")
  end)
end)

run_test("delegate: editing a waiting task changes only its text", function()
  with_group(function(h)
    add_agents(h, "mock_agy:slow")
    start(h)
    h.done("lead", block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    local collect = messages(h, "collect")[1]
    assert_true(h.g:edit_message(collect, "Go on, but ask @qa and /add nothing"))
    assert_true(#h.g._tasks == 3 and collect.to[1] == "lead" and #collect.to == 1 and collect.edited)
    local ok, err = h.g:edit_message(collect, "see #r77")
    assert_true(not ok and err:find("no answer #r77", 1, true) ~= nil)
    h.done("dev", "A")
    h.wait_prompt("qa", 1)
    h.done("qa", "B")
    has(h.wait_prompt("lead", 2), "Go on, but ask @qa and /add nothing")
  end)
end)

run_test("delegate: goes on after a restart without handing out anything twice", function()
  with_group(function(h)
    start(h)
    h.done("lead", "PLAN\n" .. block("dev", "a", "qa", "b"))
    h.wait_prompt("dev", 1)
    h.wait_prompt("qa", 1)
    h.done("dev", "A")
    reopen(h)
    local work = messages(h, "work")
    assert_true(#work == 2 and work[1].by == "lead" and work[1].delegation.round == 1 and work[1].delegation.answer == 1, vim.inspect(work))
    assert_true(#h.g:paused_tasks() == 2, "paused")
    h.has("▸ lead · Round 1 · 1/2")
    h.lacks("PLAN")
    h.say("/retry")
    has(h.wait_prompt("qa", 1), "PLAN")
    assert_true(prompts(h, "dev") == 0)
    h.done("qa", "B")
    local prompt = h.wait_prompt("lead", 1)
    has(prompt, "2 rounds left")
    h.done("lead", "PLAN TWO\n" .. block("dev", "c"))
    h.wait_prompt("dev", 1)
    assert_true(#messages(h, "work") == 3 and #messages(h, "collect") == 2)
  end)
end)

local function toggle_line(h, prefix)
  for i, line in ipairs(vim.split(h.text(), "\n")) do
    if vim.startswith(line, prefix) then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
      h.v:toggle_block_at_cursor()
      return
    end
  end
  error("missing line " .. prefix .. " in " .. h.text())
end

run_test("delegate: one card keeps the final answer visible and reveals assignments after restart", function()
  with_group(function(h)
    start(h)
    h.done("lead", "PLAN ONE\n" .. block("dev", "FIRST TASK"))
    h.wait_prompt("dev", 1)
    h.has("FIRST TASK")
    h.lacks("PLAN ONE")
    h.member("dev"):_on_event({ type = "permission", tool_call = { toolCallId = "p", title = "read file" },
      options = { { optionId = "a", name = "Allow", kind = "allow_once" } }, respond = function() end })
    h.has("### Permission Required\nread file")
    h.g:resolve_permission(h.g.pending_permissions[1], { optionId = "a", name = "Allow", kind = "allow_once" })
    h.done("dev", "FIRST RESULT")
    h.wait_prompt("lead", 2)
    local result = last_answer(h, "dev")
    h.done("lead", "PLAN TWO\n" .. block("qa", "SECOND TASK"))
    h.wait_prompt("qa", 1)
    h.lacks("FIRST TASK")
    h.has("SECOND TASK")
    toggle_line(h, "▸ lead")
    h.has("FIRST TASK")
    h.done("qa", "SECOND RESULT")
    h.wait_prompt("lead", 3)
    h.has("FIRST TASK")
    toggle_line(h, "▾ lead")
    h.done("lead", "FINAL ANSWER")
    for i = 1, 2 do
      if i == 2 then reopen(h) end
      h.has("▸ lead · 2 rounds · 2 tasks")
      h.has("FINAL ANSWER")
      h.lacks("## huddle")
      h.lacks("FIRST TASK")
      h.lacks("SECOND RESULT")
      toggle_line(h, "▸ lead")
      h.has("Round 1")
      h.has("Round 2")
      h.lacks("FIRST RESULT")
      toggle_line(h, "dev ")
      h.has("FIRST RESULT")
      toggle_line(h, "▾ lead")
      h.lacks("FIRST RESULT")
      h.v:goto_message(result)
      h.has("FIRST RESULT")
      assert_true(vim.startswith(vim.api.nvim_get_current_line(), "## dev"))
    end
  end)
end)

run_test("delegate: ten rounds of four tasks leave one summary and the final answer", function()
  with_group(function(h)
    local opts = vim.tbl_extend("force", config.options.delegate, { max_rounds = 10 })
    with_stubs(config.options, { delegate = opts }, function()
      add_agents(h, "mock_claude:one", "mock_claude:two")
      start(h)
      for round = 1, 10 do
        h.done("lead", block("dev", "job A", "qa", "job B", "one", "job C", "two", "job D"))
        for _, agent in ipairs({ "dev", "qa", "one", "two" }) do
          h.wait_prompt(agent, round)
          h.done(agent, "internal result " .. round)
        end
        h.wait_prompt("lead", round + 1)
      end
      h.done("lead", "ALL FINISHED")
      local text = h.text()
      has(text, "▸ lead · 10 rounds · 40 tasks")
      has(text, "ALL FINISHED")
      lacks(text, "job ")
      lacks(text, "internal result")
      lacks(text, "Handed out")
      lacks(text, "## huddle")
      assert_true(select(2, text:gsub("## lead", "")) == 1, text)
    end)
  end)
end)

run_test("delegate: titles, search, input history, lists, completion and help say who wrote a message", function()
  with_group(function(h)
    start(h, "GOAL")
    h.done("lead", "PLAN\n" .. block("dev", "SPECIALWORK"))
    h.wait_prompt("dev", 1)
    has(h.text(), "/delegate @lead GOAL")
    toggle_line(h, "dev ")
    local row = vim.fn.index(vim.split(h.text(), "\n"), "SPECIALWORK")
    assert_true(row > 0 and vim.split(h.text(), "\n")[row] == "## lead", h.text())
    h.has("## You")
    local routes = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(h.v.buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        routes[#routes + 1] = chunk[1]
      end
      if (mark[4].virt_text or {})[1] and mark[4].virt_text[1][1] == "  → " then
        assert_true(mark[3] == #"## lead", "behind the name: " .. mark[3])
      end
    end
    has(table.concat(routes), "  → dev")

    local function run(text)
      return search.run(h.cwd, assert(search.parse(text)))
    end
    assert_true(#run("SPECIALWORK from:me") == 0 and #run("SPECIALWORK from:lead") == 1 and #run("GOAL from:me") == 1, "from")
    has(run("SPECIALWORK")[1].label, " · lead · SPECIALWORK")
    assert_true(vim.deep_equal(vim.list_slice(h.v:_sent_texts(), #h.v:_sent_texts()), { "/delegate @lead GOAL" }), vim.inspect(h.v:_sent_texts()))
    has(h.g:recallable()[2].label, "lead — SPECIALWORK")
    has(require("huddle.channel_commands").one_line(messages(h, "work")[1]), "lead: SPECIALWORK")

    for _, name in ipairs({ "lead", "dev", "qa" }) do
      has(labels(h, "/delegate @"), "@" .. name)
    end
    lacks(labels(h, "/delegate @"), "all")
    assert_true(labels(h, "/goal @") == labels(h, "/delegate @"), "the same leads")
    lacks(labels(h, "/goal @lead fix "), "@dev")
    lacks(labels(h, "/delegate @lead fix "), "@dev")
    h.say("/add mock_claude:judge role:reviewer")
    has(labels(h, "/delegate @"), "@mock_claude,@mock_codex")
    lacks(labels(h, "/delegate @"), "@judge")
    has(table.concat(require("huddle.channel_commands").help_lines(), "\n"), "/delegate @provider goal")
    has(table.concat(require("huddle.channel_commands").help_lines(), "\n"), "/goal @provider goal [until: condition]")
    assert_true(group_mod.is_command("delegate"))
  end)
end)

run_test("delegate: only agents of the listed providers lead", function()
  assert_true(vim.deep_equal(config.defaults.delegate.providers, { "agy", "claude", "codex" }), "defaults")
  local providers = vim.tbl_extend("force", config.options.providers, { mock_review = config.options.providers.mock_claude })
  with_stubs(config.options, { providers = providers }, function()
    with_group(function(h)
      add_agents(h, "mock_review:other", "mock_review", "mock_claude:dev")
      local line, labels = "/delegate @", {}
      require("huddle.completion").get_completions(h.g, line, 0, #line, function(res)
        for _, item in ipairs(res.items) do
          labels[#labels + 1] = item.label
        end
      end)
      assert_true(vim.deep_equal(labels, { "@mock_agy", "@mock_claude", "@mock_codex", "@dev" }), vim.inspect(labels))
      for _, name in ipairs({ "mock_review", "mock_review#1", "other" }) do
        refused(h, "/delegate @" .. name .. " GOAL", "agents of mock_review cannot lead")
      end
      h.say("/delegate @dev GOAL")
      has(h.wait_prompt("dev", 1), "- other (runs on mock_review)")
    end)
  end)
  with_stubs(config.options, { delegate = { providers = "claude" } }, function()
    local names, valid = delegate.providers()
    assert_true(not valid and vim.deep_equal(names, { "agy", "claude", "codex" }), vim.inspect(names))
  end)
end)

---Workflows with mock providers: `pair` has a step that is skipped or not, and `goalcheck` is the default one.
local function with_flows(fn)
  with_stubs(config.options, {
    review_provider = "mock_codex",
    default_provider = "mock_claude",
    workflows = {
      goalcheck = config.defaults.workflows.goalcheck,
      pair = { description = "Build and look", steps = {
        { agent = "builder", prompt = "BUILD {goal}", verdicts = { changed = "x", unchanged = "y" } },
        { agent = "looker", after = "builder", when = { builder = "changed" }, prompt = "LOOK {goal}", result = true },
      } },
    },
  }, function()
    with_group(fn)
  end)
end

local function flow_block(name, task)
  return "```huddle-delegate\n" .. vim.json.encode({ tasks = { { workflow = name, task = task } } }) .. "\n```"
end

local function result_of(h, name)
  local found
  for _, msg in ipairs(h.g.messages) do
    found = msg.summary_of and msg.from == name and msg or found
  end
  return found
end

run_test("delegate: tasks for workflows and a blocked goal in the block", function()
  local opts = { lead = "lead", agents = { "dev" }, max_tasks = 2, workflows = { "pair" }, has_condition = true }
  local plan = delegate.parse(flow_block("/pair", "a"), opts)
  assert_true(plan.tasks and plan.tasks[1].workflow == "pair" and plan.tasks[1].agent == nil, vim.inspect(plan))
  plan = delegate.parse('Why\n```huddle-delegate\n{"blocked":"no key"}\n```', opts)
  assert_true(plan.blocked == "no key" and not plan.tasks and not plan.err and plan.body == "Why", vim.inspect(plan))
  for text, why in pairs({
    [flow_block("other", "a")] = 'the workflow "other"',
    [flow_block("pair", "")] = "task 1 needs",
    [new_block({ workflow = "pair", provider = "mock_codex", task = "a" })] = "provider",
    ['```huddle-delegate\n{"tasks":[{"agent":"dev","workflow":"pair","task":"a"}]}\n```'] = 'both "agent" and "workflow"',
    ['```huddle-delegate\n{"blocked":""}\n```'] = '"blocked" has to be',
    ['```huddle-delegate\n{"blocked":true}\n```'] = '"blocked" has to be',
    ['```huddle-delegate\n{"blocked":"x","tasks":[]}\n```'] = '"blocked" has to be',
  }) do
    has(delegate.parse(text, opts).err or "", why)
  end
  opts.has_condition = nil
  has(delegate.parse('```huddle-delegate\n{"blocked":"x"}\n```', opts).err or "", "at least one task")
end)

run_test("delegate: a first workflow counts as work and until waits for its result", function()
  with_flows(function(h)
    h.say("/goal @mock_claude GOAL until: tests pass")
    h.wait_prompt("lead#01", 1)
    h.done("lead#01", "CLAIM")
    has(h.wait_prompt("lead#01", 2), "must assign work")
    assert_true(#messages(h, "check") == 0, "no premature check")
    h.done("lead#01", flow_block("pair", "PART"))
    has(h.wait_prompt("builder", 1), "BUILD PART")
    h.done("builder", "BUILT\nVerdict: unchanged")
    h.wait_prompt("lead#01", 3)
    h.done("lead#01", "CLAIM TWO")
    has(h.wait_prompt("checker", 1), "CLAIM TWO")
    h.done("checker", "OK\nVerdict: met")
    has_agents(h, "lead#01")
    assert_true(#h.g._tasks == 0, "goal checked")
  end)
end)

run_test("delegate: a workflow runs beside an agent, and the lead gets only its result", function()
  with_flows(function(h)
    local prompt = start(h, "GOAL")
    has(prompt, "- pair: Build and look")
    lacks(prompt, "goalcheck")
    lacks(prompt, '"blocked"')
    h.done("lead", 'PLAN\n```huddle-delegate\n{"tasks":[{"workflow":"pair","task":"PART"},{"agent":"dev","task":"OTHER"}]}\n```')
    prompt = h.wait_prompt("builder", 1)
    for _, part in ipairs({ "BUILD PART", "GOAL", "PLAN", "lets it start this workflow", 'from="lead" on_behalf_of="user"' }) do
      has(prompt, part)
    end
    h.wait_prompt("dev", 1)
    h.has("0/2 completed")
    toggle_line(h, "/pair ")
    assert_true(vim.iter(vim.api.nvim_buf_get_extmarks(h.v.buf, -1, 0, -1, { details = true })):any(function(mark)
      return vim.iter(mark[4].virt_text or {}):any(function(chunk) return chunk[1] == "/pair" end)
    end), "the title names the workflow")
    h.done("builder", "BUILT\nVerdict: changed")
    h.wait_prompt("looker", 1)
    h.done("dev", "DEV DONE")
    assert_true(prompts(h, "lead") == 1, "the workflow is not over")
    h.done("looker", "LOOKED")
    prompt = h.wait_prompt("lead", 2)
    has(prompt, "LOOKED")
    has(prompt, "DEV DONE")
    has(prompt, "the workflow pair, dev")
    lacks(prompt, "BUILT")
    assert_true(result_of(h, "pair").text == "LOOKED")
    h.done("lead", "RESULT")
    assert_true(#h.g._tasks == 0 and #messages(h, "check") == 0, "no check without a condition")
  end)
end)

run_test("delegate: a lead with a new session gets what it asked of a workflow, not the prompt of its first step", function()
  with_flows(function(h)
    start(h)
    h.done("lead", flow_block("pair", "PART"))
    h.wait_prompt("builder", 1)
    h.say("/reset lead")
    h.done("builder", "BUILT\nVerdict: changed")
    h.wait_prompt("looker", 1)
    h.done("looker", "LOOKED")
    local prompt = h.wait_prompt("lead", 2)
    for _, part in ipairs({ "GOAL", "/pair PART", "LOOKED" }) do
      has(prompt, part)
    end
    for _, part in ipairs({ "BUILD PART", "LOOK PART", "BUILT" }) do
      lacks(prompt, part)
    end
  end)
end)

run_test("delegate: a failed step of a workflow is told to the lead, and a cancelled one blocks it", function()
  with_flows(function(h)
    start(h)
    h.done("lead", flow_block("pair", "PART"))
    h.wait_prompt("builder", 1)
    crash(h, "builder")
    has(h.wait_prompt("lead", 2), "The workflow pair failed.")
    h.done("lead", flow_block("pair", "AGAIN"))
    h.wait_prompt("builder", 2)
    local run = messages(h, "work")[#messages(h, "work")].workflow.id
    assert_true(h.g:cancel_run(run))
    wait_for(function() return h.running("builder") == nil end, 3000, "cancelled")
    assert_true(prompts(h, "lead") == 2 and task_of(h, "collect").state == "queued", "blocked")
    assert_true(h.g:retry_or_resume_run(run))
    h.wait_prompt("builder", 3)
    h.done("builder", "NOTHING\nVerdict: unchanged")
    has(h.wait_prompt("lead", 3), "NOTHING")
  end)
end)

run_test("delegate: until: goes on until the check confirms the condition", function()
  with_flows(function(h)
    local prompt = start(h, "GOAL until: tests pass\nand docs exist", "/goal")
    has(prompt, "in charge of a goal with /goal")
    has(prompt, "the number of rounds has no limit")
    has(prompt, '{"blocked":')
    h.done("lead", block("qa", "check the goal"))
    h.wait_prompt("qa", 1)
    h.done("qa", "CHECKED")
    h.wait_prompt("lead", 2)
    h.done("lead", "CLAIM ONE")
    prompt = h.wait_prompt("checker", 1)
    for _, part in ipairs({ "tests pass\nand docs exist", "CLAIM ONE", "GOAL", "check that for the user", "Verdict: met" }) do
      has(prompt, part)
    end
    lacks(prompt, "lets it start this workflow")
    h.done("checker", "NO DOCS\nVerdict: unknown")
    assert_true(prompts(h, "lead") == 2, "asked for the verdict first")
    has(h.wait_prompt("checker", 2), "does not have the form")
    h.done("checker", "NO DOCS\nVerdict: unmet")
    prompt = h.wait_prompt("lead", 3)
    has(prompt, "NO DOCS")
    has(prompt, "no limit")
    lacks(prompt, "rounds left")
    h.done("lead", block("dev", "write docs"))
    h.wait_prompt("dev", 1)
    h.done("dev", "WROTE")
    h.wait_prompt("lead", 4)
    h.done("lead", "CLAIM TWO")
    prompt = h.wait_prompt("checker", 3)
    has(prompt, "CLAIM TWO")
    lacks(prompt, "CLAIM ONE")
    h.done("checker", "ALL THERE\nVerdict: met")
    vim.wait(50)
    assert_true(#h.g._tasks == 0 and prompts(h, "lead") == 4, "over")
    assert_true(task_of(h, "collect").outcome == "skipped")
    local confirmed = "The goal is reached: #r" .. result_of(h, "goalcheck").id
    h.has(confirmed)
    reopen(h)
    h.has(confirmed)
    h.has("CLAIM TWO")
    h.lacks("CLAIM ONE")
    assert_true(#h.g:retry_choices() == 0)
  end)
end)

run_test("goal: a quoted until: does not set the condition", function()
  with_flows(function(h)
    start(h, "fix this\n> old until: quoted words\nuntil: tests pass", "/goal")
    assert_true(messages(h, "root")[1].delegation.condition == "tests pass")
  end)
end)

run_test("goal: without until: the goal is the condition, and an edit changes it", function()
  with_flows(function(h)
    start(h, "explain `x until: y`", "/goal")
    assert_true(messages(h, "root")[1].delegation.condition == "explain `x until: y`")
    assert_true(messages(h, "root")[1].command == "/goal @lead explain `x until: y`")
    -- Nothing starts meanwhile, so the message can be edited.
    h.g._posting = true
    h.say("/goal @lead c until: old")
    local root = messages(h, "root")[2]
    assert_true(root.delegation.condition == "old")
    assert_true(h.g:edit_message(root, "@lead c until: new"))
    assert_true(root.delegation.condition == "new")
    local ok, err = h.g:edit_message(root, "@lead c until:")
    assert_true(not ok and err:find("say when the goal is reached", 1, true) ~= nil, tostring(err))
    ok, err = h.g:edit_message(root, "@lead")
    assert_true(not ok and err:find("say what the goal is", 1, true) ~= nil, tostring(err))
    assert_true(root.delegation.condition == "new" and root.text == "@lead c until: new", "unchanged")
    assert_true(h.g:edit_message(root, "@lead d"))
    assert_true(root.delegation.condition == "d")
    h.g._posting = nil
  end)
end)

run_test("delegate: until: is only text, also after an edit", function()
  with_flows(function(h)
    has(start(h, "GOAL until: X"), "3 rounds left")
    assert_true(messages(h, "root")[1].delegation.condition == nil)
    h.done("lead", block("dev", "a"))
    h.wait_prompt("dev", 1)
    h.done("dev", "A")
    h.wait_prompt("lead", 2)
    h.done("lead", "RESULT")
    vim.wait(50)
    assert_true(#messages(h, "check") == 0, "nothing is checked")
    h.g._posting = true
    h.say("/delegate @lead b")
    local root = messages(h, "root")[2]
    assert_true(h.g:edit_message(root, "@lead c until:") and root.delegation.condition == nil)
    h.g._posting = nil
  end)
end)

run_test("goal: ends if the lead is blocked", function()
  with_flows(function(h)
    start(h, "GOAL until: X", "/goal")
    h.done("lead", 'TRIED\n```huddle-delegate\n{"blocked":"I need a key."}\n```')
    assert_true(#h.g._tasks == 0 and last_answer(h, "lead").text == "TRIED\n\nBlocked: I need a key.", last_answer(h, "lead").text)
    h.has(" · Blocked")
    h.has("lead cannot reach the goal without you: I need a key. Start again with /goal")
  end)
end)

run_test("goal: no limit of rounds ends it, also after a restart; only a check that confirms it does", function()
  with_flows(function(h)
    with_stubs(config.options, { delegate = { providers = config.options.delegate.providers, max_rounds = 1 } }, function()
      local prompt = start(h, "GOAL", "/goal")
      has(prompt, "A separate agent checks your claim against it")
      local leads, devs, checks = 1, 0, 0
      for i = 1, 14 do
        for _, part in ipairs({ "rounds left", "last round", "no more rounds" }) do
          lacks(prompt, part)
        end
        has(prompt, "no limit")
        if i == 2 then
          has(prompt, "Name the evidence for each part")
          lacks(prompt, "Another agent then checks it on its own")
        end
        if i % 3 == 0 then
          h.done("lead", "CLAIM " .. i)
          checks = checks + 1
          has(h.wait_prompt("checker", checks), "GOAL")
          h.done("checker", "NO " .. i .. "\nVerdict: unmet")
        else
          h.done("lead", block("dev", "part " .. i))
          devs = devs + 1
          h.wait_prompt("dev", devs)
          if i == 8 then
            reopen(h)
            h.say("/retry")
            leads, devs, checks = 0, 1, 0
            h.wait_prompt("dev", 1)
          end
          h.done("dev", "DID " .. i)
        end
        leads = leads + 1
        prompt = h.wait_prompt("lead", leads)
      end
      h.say("/cancel @lead")
      if h.running("lead") then
        h.finish.lead(nil, { stop_reason = "cancelled" })
      end
      wait_for(function() return #h.g._tasks == 0 end, 3000, "cancelled")
      h.say("/retry @lead")
      has(h.wait_prompt("lead", leads + 1), "no limit")
      h.done("lead", "DONE")
      h.wait_prompt("checker", checks + 1)
      h.done("checker", "YES\nVerdict: met")
      vim.wait(50)
      assert_true(#h.g._tasks == 0 and prompts(h, "lead") == leads + 1, "over")
      assert_true(task_of(h, "collect").msg.delegation.round == 15)
      h.has("The goal is reached: #r" .. result_of(h, "goalcheck").id)
    end)
  end)
end)

run_test("delegate: a check that fails stops the goal until it is retried, also after a restart", function()
  with_flows(function(h)
    start(h, "GOAL until: X", "/goal")
    h.done("lead", block("qa", "check the goal"))
    h.wait_prompt("qa", 1)
    h.done("qa", "CHECKED")
    h.wait_prompt("lead", 2)
    h.done("lead", "CLAIM")
    h.wait_prompt("checker", 1)
    crash(h, "checker")
    assert_true(prompts(h, "lead") == 2 and task_of(h, "collect").outcome == "dropped", "the lead is not asked again")
    h.say("/retry")
    h.wait_prompt("checker", 2)
    reopen(h)
    assert_true(messages(h, "root")[1].delegation.condition == "X" and messages(h, "collect")[2].delegation.checked == true)
    h.say("/retry")
    h.wait_prompt("checker", 1)
    h.done("checker", "NO\nVerdict: unmet")
    has(h.wait_prompt("lead", 1), "NO")
    h.done("lead", "CLAIM TWO")
    h.wait_prompt("checker", 2)
    h.done("checker", "YES\nVerdict: met")
    vim.wait(50)
    assert_true(#h.g._tasks == 0 and prompts(h, "lead") == 1, "over")
  end)
end)

run_test("delegate: workflows and their results survive a restart, and recalling the goal takes all of it", function()
  with_flows(function(h)
    start(h, "SECRET goal until: SECRET condition", "/goal")
    h.done("lead", 'SECRET plan\n```huddle-delegate\n{"tasks":[{"workflow":"pair","task":"SECRET part"},{"agent":"dev","task":"SECRET other"}]}\n```')
    h.wait_prompt("builder", 1)
    h.wait_prompt("dev", 1)
    h.done("builder", "SECRET build\nVerdict: unchanged")
    reopen(h)
    h.say("/retry")
    h.wait_prompt("dev", 1)
    h.done("dev", "SECRET dev")
    has(h.wait_prompt("lead", 1), "SECRET build")
    h.done("lead", "SECRET claim")
    h.wait_prompt("checker", 1)
    h.member("checker").driver.cancel = function() h.finish.checker(nil, { stop_reason = "cancelled" }) end
    assert_true(h.g:recall({ messages(h, "root")[1] }))
    wait_for(function() return #h.g._tasks == 0 end, 3000, "all is over")
    vim.wait(50)
    lacks(table.concat(vim.fn.readfile(h.g:path()), "\n"), "SECRET")
    h.lacks("SECRET")
  end)
end)

run_test("delegate: /cancel @lead stops a check and a workflow", function()
  with_flows(function(h)
    start(h, "GOAL until: X", "/goal")
    h.done("lead", flow_block("pair", "PART"))
    h.wait_prompt("builder", 1)
    h.g.members[h.running("builder").bot].driver.cancel = function() h.finish.builder(nil, { stop_reason = "cancelled" }) end
    h.say("/cancel @lead")
    wait_for(function() return #h.g._tasks == 0 end, 3000, "all is over")
    assert_true(prompts(h, "lead") == 1 and prompts(h, "looker") == 0)
  end)
end)

local function resume_block(...)
  local tasks = {}
  for _, one in ipairs({ ... }) do
    tasks[#tasks + 1] = { agent = one[1], resume = one[2], task = one[3] }
  end
  return "```huddle-delegate\n" .. vim.json.encode({ tasks = tasks }) .. "\n```"
end

---Run a round in which qa and dev have answered.
---@return integer dev, integer qa ids of the answers
local function first_round(h)
  h.done("lead", "PLAN ONE\n" .. block("dev", "BUILD", "qa", "INSPECT"))
  for _, name in ipairs({ "dev", "qa" }) do
    h.wait_prompt(name, 1)
    -- A CLI has a session by then.
    h.member(name).session_id = "session-" .. name
    h.done(name, name:upper() .. " FOUND")
  end
  h.wait_prompt("lead", 2)
  return last_answer(h, "dev").id, last_answer(h, "qa").id
end

run_test("delegate: resume in the block, and what is wrong with it", function()
  local opts = { lead = "lead", agents = { "dev" }, max_tasks = 2, workflows = { "pair" } }
  for _, id in ipairs({ "#r12", "r12", "12", " #r12 ", 12 }) do
    local plan = delegate.parse(resume_block({ "dev", id, "a" }), opts)
    assert_true(plan.tasks and plan.tasks[1].resume == 12, vim.inspect(plan))
  end
  local plan = delegate.parse('```huddle-delegate\n{"tasks":[{"agent":"dev","resume":null,"task":"a"}]}\n```', opts)
  assert_true(plan.tasks and plan.tasks[1].resume == nil, vim.inspect(plan))
  for _, id in ipairs({ "", "dev", "#t3", 0, 1.5, false, { 1 } }) do
    has(delegate.parse(resume_block({ "dev", id, "a" }), opts).err or "", "has to be the id of an answer")
  end
  has(delegate.parse('```huddle-delegate\n{"tasks":[{"workflow":"pair","resume":"#r1","task":"a"}]}\n```', opts).err or "", 'both "resume" and "workflow"')
end)

run_test("delegate: a resumed task goes on in its session with only what is new", function()
  with_group(function(h)
    local full = start(h, "THE GOAL")
    has(full, '"resume":"#r12"')
    local _, qa = first_round(h)
    local again = h.prompts.lead[2]
    has(again, "2 rounds left")
    has(again, "Agents that can take tasks now:")
    has(again, "huddle-delegate")
    lacks(again, "Do not let two agents change the same files")

    local key = last_answer(h, "qa").thread or "qa"
    h.done("lead", "PLAN TWO\n" .. resume_block({ "qa", "#r" .. qa, "CHECK #r" .. qa .. " AGAIN" }, { "dev", nil, "OTHER" }))
    local prompt = h.wait_prompt("qa", 2)
    assert_true(#h.prompts_by_key[key] == 2, "same session")
    for _, part in ipairs({ "PLAN TWO", "AGAIN", "follows your answer #r" .. qa, "Files can have changed" }) do
      has(prompt, part)
    end
    for _, part in ipairs({ "THE GOAL", "QA FOUND", "PLAN ONE", "Mentioning another agent does not call it" }) do
      lacks(prompt, part)
    end
    has(h.wait_prompt("dev", 2), "THE GOAL") -- a new session
    assert_true(#h.prompts_by_key[last_answer(h, "dev").thread or "dev"] == 1, "another session")
    h.done("qa", "QA OK")
    h.done("dev", "DEV OK")
    has(h.wait_prompt("lead", 3), "QA OK")
    -- The later answer is of the same session, so it can go on too.
    h.done("lead", resume_block({ "qa", last_answer(h, "qa").id, "ONCE MORE" }))
    h.wait_prompt("qa", 3)
    assert_true(#h.prompts_by_key[key] == 3, "same session again")
  end)
end)

run_test("delegate: only a session of the same goal and agent is resumed, and only once in a round", function()
  with_group(function(h)
    add_agents(h, "mock_claude:other")
    h.say("@other hi")
    h.wait_prompt("other", 1)
    h.done("other", "HELLO")
    local foreign = last_answer(h, "other").id
    start(h)
    local dev, qa = first_round(h)
    for _, case in ipairs({
      { resume_block({ "dev", 99, "a" }), "there is no answer #r99" },
      { resume_block({ "dev", qa, "a" }), "is not an answer of dev" },
      { resume_block({ "other", foreign, "a" }), "is not from a task of this goal" },
      { resume_block({ "qa", qa, "a" }, { "qa", qa, "b" }), "of the same session" },
    }) do
      local plan = h.g:_read_plan(h.running("lead").msg.delegation, case[1])
      assert_true(plan.tasks == nil, vim.inspect(plan))
      has(plan.err or "", case[2])
    end
    h.done("lead", resume_block({ "dev", qa, "WRONG" }))
    has(h.wait_prompt("lead", 3), "is not an answer of dev")
    h.done("lead", resume_block({ "dev", dev, "RIGHT" }))
    has(h.wait_prompt("dev", 2), "RIGHT")
  end)
end)

run_test("delegate: a full, reset or lost session is replaced by a new one that gets the answer", function()
  for _, how in ipairs({ "full", "reset", "lost" }) do
    with_group(function(h)
      start(h, "THE GOAL")
      local _, qa = first_round(h)
      if how == "full" then
        h.member("qa").usage = { used = 31, size = 100 }
      elseif how == "reset" then
        h.say("/reset qa")
      end
      if how == "lost" then
        h.member("qa"):stop()
      end
      h.done("lead", "PLAN TWO\n" .. resume_block({ "qa", qa, "CHECK" }))
      if how == "lost" then
        wait_for(function() return h.running("qa") ~= nil end, 3000, "started")
        local member = h.running("qa").member
        assert_true(member.resume_id == "session-qa", "tries to resume")
        exit_mock(member)
        wait_for(function() return h.running("qa") and h.running("qa").sent and not h.running("qa").member.resume_id end, 5000, "a new session")
        assert_true(vim.iter(h.running("qa").member.blocks):any(function(block)
          return block.kind == "notice" and block.level == "warn"
            and block.text == "The earlier session could not be resumed. This is a new one, which gets the messages of the topic."
        end), "the fresh agent log explains why the earlier session was not resumed")
      end
      wait_for(function() return prompts(h, "qa") >= 2 end, 5000, how)
      local prompt = h.prompts.qa[#h.prompts.qa]
      for _, part in ipairs({ "THE GOAL", "QA FOUND", "PLAN TWO", "CHECK", "The user has put lead in charge" }) do
        has(prompt, part)
      end
      lacks(prompt, "follows your answer")
      h.done("qa", "CHECKED")
      lacks(table.concat(assert(require("huddle.workflows").stats(h.g)), "\n"), "resumes #r")
      local mark = messages(h, "work")[3].delegation
      assert_true(mark.resumes == qa and mark.fresh == (how == "full" or nil), vim.inspect(mark))
    end)
  end
end)

run_test("delegate: how full a session is decides whether it is resumed, also without its CLI and after a restart", function()
  for _, case in ipairs({
    { used = 30, size = 100, full = false },
    { used = 31, size = 100, full = true },
    { used = 200000, full = false },
    { used = 200001, full = true },
    { used = 250000, size = 1000000, full = false },
    { full = false },
  }) do
    with_group(function(h)
      start(h)
      h.wait_prompt("lead", 1)
      h.done("lead", block("qa", "LOOK"))
      h.wait_prompt("qa", 1)
      h.member("qa").session_id = "session-qa"
      if case.used then
        h.member("qa"):_on_event({ type = "usage", used = case.used, size = case.size })
      end
      h.done("qa", "FOUND")
      h.wait_prompt("lead", 2)
      local answer = last_answer(h, "qa")
      local key = answer.thread or "qa"
      local function check(when)
        assert_true(h.g:_is_full(key) == case.full, when .. ": " .. vim.inspect(case))
      end
      check("running")
      assert_true(vim.deep_equal(answer.context, case.used and { used = case.used, size = case.size } or nil), vim.inspect(answer.context))
      -- The CLI was started again, and has told only a part.
      h.g.members[key].usage = case.used and { used = case.used } or nil
      check("size from the log")
      h.g.members[key].usage = nil
      check("started again")
      reopen(h)
      assert_true(h.g.members[key] == nil, "not started")
      check("after a restart")
      h.g:_forget_session(key)
      assert_true(not h.g:_is_full(key), "a new session has nothing of the old one")
    end)
  end
end)

run_test("delegate: an answer of a removed agent is not resumed by its successor", function()
  with_group(function(h)
    start(h)
    local _, qa = first_round(h)
    h.done("lead", block("dev", "WAIT"))
    h.wait_prompt("dev", 2)
    h.say("/remove qa")
    add_agents(h, "mock_claude:qa")
    h.done("dev", "OK")
    h.wait_prompt("lead", 3)
    h.done("lead", block("qa", "NEW WORK"))
    h.wait_prompt("qa", 2)
    assert_true((messages(h, "work")[4].threads or { { key = "qa" } })[1].key == (h.g:_answer(qa).thread or "qa"), "the same key")
    local _, err = h.g:_resumed_thread(messages(h, "work")[4].delegation, { agent = "qa", resume = qa })
    has(err or "", "is not from a task of this goal")
  end)
end)

run_test("delegate: a session that was reset and used since gets the goal and rules again", function()
  with_group(function(h)
    start(h, "THE GOAL")
    local _, qa = first_round(h)
    local answer = last_answer(h, "lead").id
    h.done("lead", "PLAN TWO\n" .. block("dev", "TASK TWO"))
    h.wait_prompt("dev", 2)
    h.say("/reset lead")
    h.say("/reply #r" .. answer .. " WHY")
    h.wait_prompt("lead", 3)
    h.done("lead", "BECAUSE")
    h.say("/reset qa")
    h.say("/reply #r" .. qa .. " HM")
    h.wait_prompt("qa", 2)
    h.done("qa", "HM TOO")
    h.done("dev", "TWO DONE")
    local prompt = h.wait_prompt("lead", 4)
    for _, part in ipairs({ "THE GOAL", "TASK TWO", "TWO DONE", "Do not let two agents change the same files" }) do
      has(prompt, part)
    end
    h.done("lead", "PLAN THREE\n" .. resume_block({ "qa", qa, "CHECK" }))
    prompt = h.wait_prompt("qa", 3)
    for _, part in ipairs({ "THE GOAL", "QA FOUND", "PLAN THREE", "The user has put lead in charge" }) do
      has(prompt, part)
    end
    lacks(prompt, "follows your answer")
    h.done("qa", "CHECKED")
    lacks(table.concat(assert(require("huddle.workflows").stats(h.g)), "\n"), "resumes #r")
  end)
end)

run_test("delegate: /stats counts an attempt without an answer", function()
  with_group(function(h)
    start(h)
    h.done("lead", block("dev", "a"))
    h.wait_prompt("dev", 1)
    h.member("dev").session_id = "s"
    h.running("dev").usage = { input = 500, cached = 0, output = 0 }
    h.finish.dev({ message = "boom" }, nil)
    h.wait_prompt("lead", 2)
    for _ = 1, 2 do
      local goal = h.g:delegations()[1]
      assert_true(goal.usage.input == 500 and goal.turns == 2, vim.inspect(goal))
      has(table.concat(assert(require("huddle.workflows").stats(h.g)), "\n"), "↑500 ↓0 · no answer")
      reopen(h)
    end
  end)
end)

run_test("delegate: a resumed task goes on after a restart", function()
  with_group(function(h)
    start(h, "THE GOAL")
    local _, qa = first_round(h)
    local key = last_answer(h, "qa").thread or "qa"
    h.done("lead", "PLAN TWO\n" .. resume_block({ "qa", qa, "CHECK" }))
    h.wait_prompt("qa", 2)
    reopen(h)
    local mark = messages(h, "work")[3].delegation
    assert_true(mark.resumes == qa and task_of(h, "work").thread == (key ~= "qa" and key or nil), vim.inspect(mark))
    assert_true(h.g._session_ids[key] == "session-qa", "the same session")
    h.say("/retry")
    wait_for(function() return h.running("qa") ~= nil end, 3000, "started")
    assert_true(h.running("qa").member.resume_id == "session-qa", "resumed")
  end)
end)

run_test("delegate: /stats shows what a goal took, by round, also after a restart", function()
  with_flows(function(h)
    local function done(name, usage, text)
      h.running(name).usage = usage
      h.done(name, text)
    end
    start(h, "THE GOAL")
    done("lead", { input = 1000, cached = 0, output = 100, cost = 1 }, block("dev", "a"))
    h.wait_prompt("dev", 1)
    done("dev", { input = 2000, cached = 1000, output = 10 }, "A")
    h.wait_prompt("lead", 2)
    h.member("dev").session_id = "s"
    local flow = flow_block("pair", "PART")
    done("lead", { input = 1000, cached = 1000, output = 100, cost = 1 }, flow)
    h.wait_prompt("builder", 1)
    done("builder", { input = 500, cached = 0, output = 5, cost = 1 }, "BUILT\nVerdict: changed")
    h.wait_prompt("looker", 1)
    done("looker", { input = 500, cached = 0, output = 5, cost = 1 }, "LOOKED")
    h.wait_prompt("lead", 3)
    done("lead", { input = 0, cached = 0, output = 1, cost = 1 }, resume_block({ "dev", last_answer(h, "dev").id, "b" }))
    h.wait_prompt("dev", 2)
    done("dev", { input = 0, cached = 0, output = 1 }, "B")
    h.wait_prompt("lead", 4)
    done("lead", { input = 0, cached = 0, output = 1, cost = 1 }, "RESULT")
    vim.wait(50)
    for _ = 1, 2 do
      local text = table.concat(assert(require("huddle.workflows").stats(h.g)), "\n")
      for _, part in ipairs({ "3 rounds · 8 turns", "↑3.0k (+2.0k cached) ↓223 · $6.00+ · 40.0% of the input from the cache", "/delegate @lead THE GOAL", "- start, lead: ", "- round 1, dev: ", "- after round 1, lead: ", "- round 2, /pair: 2 turns", "resumes #r2", "- pair: 1 run" }) do
        has(text, part)
      end
      reopen(h)
    end
  end)
end)

run_test("goal: parallel goals of one lead collect the same worker's results independently", function()
  with_flows(function(h)
    local g = h.g
    local function finish(task, text)
      local key = g:thread_of(task)
      task.member:_on_event({ type = "assistant_delta", text = text })
      h.finish_by_key[key](nil, { stop_reason = "end_turn" })
      wait_for(function() return task.state == "over" end, 1000, text)
    end
    start(h, "first until: ALPHA_OK", "/goal")
    local a = task_of(h, "root")
    h.say("/goal @lead second until: BETA_OK")
    h.wait_prompt("lead", 2)
    local b = task_of(h, "root")
    assert_true(a.msg.delegation.id ~= b.msg.delegation.id and g:thread_of(a) ~= g:thread_of(b))
    finish(a, block("dev", "alpha work"))
    h.wait_prompt("dev", 1)
    local wa, ca = task_of(h, "work"), task_of(h, "collect")
    finish(b, block("dev", "beta work"))
    h.wait_prompt("dev", 2)
    local wb, cb = task_of(h, "work"), task_of(h, "collect")
    assert_true(g:thread_of(wa) ~= g:thread_of(wb))
    for _, triple in ipairs({ { a, wa, ca }, { b, wb, cb } }) do
      local root, work, collect = unpack(triple)
      assert_true(work.msg.delegation.id == root.msg.delegation.id and collect.msg.delegation.id == root.msg.delegation.id)
      assert_true(g:thread_of(collect) == g:thread_of(root) and #collect.deps == 1 and collect.deps[1] == work)
    end
    finish(wb, "BETA_RESULT")
    has(h.wait_prompt("lead", 3), "BETA_RESULT")
    assert_true(cb.state == "running" and ca.state == "queued")
    finish(wa, "ALPHA_RESULT")
    local p = h.wait_prompt("lead", 4)
    has(p, "ALPHA_RESULT")
    lacks(p, "BETA_RESULT")
    finish(cb, "BETA_CLAIM")
    p = h.wait_prompt("checker", 1)
    has(p, "BETA_OK")
    has(p, "BETA_CLAIM")
    lacks(p, "ALPHA_OK")
    local checked = task_of(h, "collect")
    h.done("checker", "verified\nVerdict: met")
    assert_true(checked.outcome == "skipped" and checked.msg.delegation.id == b.msg.delegation.id)
    assert_true(ca.state == "running" and prompts(h, "lead") == 4)
    finish(ca, "ALPHA_CLAIM")
    p = h.wait_prompt("checker", 2)
    has(p, "ALPHA_OK")
    lacks(p, "BETA_CLAIM")
    h.done("checker", "missing\nVerdict: unmet")
    has(h.wait_prompt("lead", 5), "missing")
    local next_turn = task_of(h, "collect")
    assert_true(g:thread_of(next_turn) == g:thread_of(a) and next_turn.msg.delegation.id == a.msg.delegation.id)
    assert_true(g:recall({ a.msg }))
    wait_for(function() return #g._tasks == 0 end, 1000, "recalled the remaining goal")
    assert_true(not b.msg.recalled and not wb.result.recalled and not checked.msg.recalled)
  end)
end)

run_test("goal: a claim based on a recalled result starts no check", function()
  with_flows(function(h)
    start(h, "deliver until: tests pass", "/goal")
    h.done("lead", block("dev", "test"))
    h.wait_prompt("dev", 1)
    h.done("dev", "TEST_RESULT")
    has(h.wait_prompt("lead", 2), "TEST_RESULT")
    local collect = task_of(h, "collect")
    assert_true(h.g:recall({ messages(h, "work")[1] }))
    assert_true(h.g._stale[h.g:thread_of(collect)])
    h.done("lead", "CLAIM")
    assert_true(collect.result.stale and collect.outcome == "done")
    has(collect.result.text, "The goal is not confirmed: a message that lead has read was recalled")
    assert_true(#messages(h, "check") == 0 and not result_of(h, "goalcheck"))
    assert_true(prompts(h, "checker") == 0 and #h.g._tasks == 0)
    h.lacks("The goal is reached")
  end)
end)

run_test("goal: recalling a second goal leaves the first lead turn running", function()
  with_flows(function(h)
    start(h, "first until: FIRST_OK", "/goal")
    local first = task_of(h, "root")
    h.say("/goal @lead second until: SECOND_OK")
    h.wait_prompt("lead", 2)
    local second = task_of(h, "root")
    assert_true(h.g:recall({ second.msg }))
    wait_for(function() return second.state == "over" end, 1000, "second goal cancelled")
    assert_true(second.outcome == "dropped" and second.msg.recalled and not first.msg.recalled)
    assert_true(#h.g._tasks == 1 and h.running("lead") == first)
    first.member:_on_event({ type = "assistant_delta", text = block("dev", "finish first") })
    h.finish_by_key[h.g:thread_of(first)](nil, { stop_reason = "end_turn" })
    local p = h.wait_prompt("dev", 1)
    has(p, "FIRST_OK")
    lacks(p, "SECOND_OK")
    h.done("dev", "done")
    h.wait_prompt("lead", 3)
    h.done("lead", "claim")
    has(h.wait_prompt("checker", 1), "FIRST_OK")
    h.done("checker", "verified\nVerdict: met")
    assert_true(task_of(h, "collect").outcome == "skipped" and #h.g._tasks == 0)
  end)
end)
