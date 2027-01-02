---Workflows (`/feature goal`): several agents get their messages at once.
local t = require("helpers")

local assert_true = t.assert_true
local run_test = t.run_test

local config = require("huddle.config")
local workflows = require("huddle.workflows")

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

-- Every step runs.
local full = {
  feature = { steps = {
    { agent = "dev", role = "developer", prompt = "{goal}" },
    { agent = "reviewer", role = "reviewer", after = "dev", prompt = "Review: {goal}" },
    { agent = "tester", role = "developer", after = "dev", prompt = "Test: {goal}" },
    { agent = "dev", after = { "reviewer", "tester" }, prompt = "Fix the findings" },
  } },
  bugfix = { steps = {
    { agent = "investigator", prompt = "Investigate: {goal}" },
    { agent = "dev", role = "developer", after = "investigator", prompt = "Fix: {goal}" },
    { agent = "reviewer", role = "reviewer", after = { "investigator", "dev" }, prompt = "Review: {goal}" },
    { agent = "tester", role = "developer", after = { "investigator", "dev" }, prompt = "Test: {goal}" },
    { agent = "dev", after = { "reviewer", "tester" }, prompt = "Fix the findings" },
  } },
}

---@param list table<string, table|false>
---@param fn fun(h: table)
local function with_workflows(list, fn)
  local saved = { config.options.workflows, config.options.review_provider, config.options.default_provider }
  config.options.workflows = vim.deepcopy(config.defaults.workflows)
  config.options.workflows.deepresearch.provider = "mock_agy" -- never the real one
  config.options.workflows = vim.tbl_extend("force", config.options.workflows, list)
  config.options.review_provider, config.options.default_provider = "mock_codex", "mock_claude"
  local ok, err = pcall(t.with_group, fn)
  config.options.workflows, config.options.review_provider, config.options.default_provider = saved[1], saved[2], saved[3]
  assert_true(ok, tostring(err))
end

local function refused(h, text, why)
  h.notes = {}
  local before = #h.g.messages
  h.say(text)
  h.noted(why)
  assert_true(#h.g.messages == before and #h.g._tasks == 0, "nothing is sent")
  h.v:clear_prompt()
end

local function bot_of(h, name)
  for _, bot in pairs(h.g._workflow_bots) do
    if bot.name == name then
      return bot
    end
  end
end

---@return huddle.GroupMessage[] the results of the runs, the only messages of them with an id
local function summaries(h)
  local ids = {}
  for _, msg in ipairs(h.g.messages) do
    assert_true(not (msg.id and msg.step_id), "a step has no id of the channel")
    if msg.summary_of then
      assert_true(msg.id ~= nil and not ids[msg.summary_of], "one result for each run")
      ids[msg.summary_of] = true
    end
  end
  return vim.tbl_filter(function(msg) return msg.summary_of ~= nil end, h.g.messages)
end

-- The last run is over.
local function finished(h, name, ran, count)
  local runs, list = h.g:workflow_runs(), summaries(h)
  local run, last = runs[#runs], list[#list]
  assert_true(run.name == name and run.ran == ran and #run.steps == count, vim.inspect(run))
  assert_true(last ~= nil and last.summary_of == run.id and last.from == name and last.outcome == nil and run.result == last.id, vim.inspect(last))
  h.has(string.format("▸ %s · %d/%d · ", name, count, count))
  h.has("## Workflow Summary · #r" .. last.id)
end

run_test("workflow: feature reviews a change, goes back to dev only for findings, and runs again with fresh internal bots", function()
  with_workflows({}, function(h)
    h.say("/feature add --json\nmodel:x is not an option, see `@dev`")
    has(h.wait_prompt("dev", 1), "add --json\nmodel:x is not an option")
    has(h.prompts.dev[1], "Verdict: changed (you changed files)\nVerdict: unchanged (")
    assert_true(vim.tbl_isempty(h.g.topics), "workflow creates no channel bots")
    assert_true(bot_of(h, "dev").provider == "mock_claude" and bot_of(h, "reviewer").provider == "mock_codex", "providers")
    assert_true(bot_of(h, "reviewer").options.role == "reviewer" and not bot_of(h, "tester"), "agents")
    h.has("▸ feature · 0/3")
    h.done("dev", "DID IT\n\nVerdict: changed")
    local review = h.wait_prompt("reviewer", 1)
    has(review, "DID IT")
    has(review, "only what dev has changed for this goal:\n\nadd --json")
    h.done("reviewer", "BUG 1\n\n**Verdict: changes**")
    has(h.wait_prompt("dev", 2), "BUG 1")
    assert_true(#summaries(h) == 0, "no result yet")
    h.done("dev", "FIXED")
    finished(h, "feature", 3, 3)
    assert_true(vim.tbl_isempty(h.g.topics), "still no channel bots")

    h.say("/feature now --yaml")
    h.wait_prompt("dev", 3)
    h.done("dev", "YAML\nVerdict: changed")
    local again = h.wait_prompt("reviewer", 2)
    has(again, "now --yaml")
    has(again, 'You are "reviewer" in the channel')
    assert_true(not again:find("BUG 1", 1, true) and not again:find("add --json", 1, true), "no earlier run:\n" .. again)
    h.done("reviewer", "No problem\nVerdict: ok")
    finished(h, "feature", 2, 3)
    assert_true(#h.prompts.dev == 3 and #h.g._tasks == 0 and #h.g:retryable() == 0, "no fix needed")
    assert_true(vim.tbl_isempty(h.g.topics), "no channel bots after re-run")

    h.say("/feature nothing to do")
    h.wait_prompt("dev", 4)
    h.done("dev", "It is there already\nVerdict: unchanged")
    finished(h, "feature", 1, 3)
    assert_true(#h.prompts.reviewer == 2 and not h.g:is_busy(), "nothing to review")
  end)
end)

run_test("workflow: a step runs if the verdict is missing, unknown or contradictory", function()
  for _, answer in ipairs({ "DID IT", "Verdict: perhaps", "Verdict: changed\nVerdict: unchanged", "Verdict: unchanged\n1\n2\n3\n4\n5" }) do
    with_workflows({}, function(h)
      h.say("/feature x")
      h.wait_prompt("dev", 1)
      h.done("dev", answer)
      h.wait_prompt("reviewer", 1)
      h.g:cancel()
      vim.wait(30)
    end)
  end
  local parse = require("huddle.group").parse_verdict
  for text, verdict in pairs({ ["Verdict: ok"] = "ok", ["- `VERDICT: no-change`."] = "no-change", ["**Verdict:** Ok\n\n"] = "ok", ["Verdict: ok (fine)"] = "ok", ["_Verdict: ok_"] = "ok" }) do
    assert_true(parse(text) == verdict, text .. " → " .. tostring(parse(text)))
  end
  assert_true(parse("the verdict: ok") == nil and parse("") == nil and parse(nil) == nil, "no verdict")
end)

run_test("workflow: bugfix ends after a safe fix, asks for a review of a risky one, and investigates only if dev is stuck", function()
  with_workflows({}, function(h)
    h.say("/bugfix crash on empty input")
    has(h.wait_prompt("dev", 1), "Fix this bug:\n\ncrash on empty input")
    assert_true(vim.tbl_isempty(h.g.topics), "no channel bots")
    assert_true(bot_of(h, "investigator").options.role == "investigator" and bot_of(h, "investigator").provider == "mock_codex" and bot_of(h, "dev").options.role == "developer", "roles")
    h.done("dev", "GUARD ADDED\nVerdict: fixed")
    finished(h, "bugfix", 1, 5)
    assert_true(not h.g:is_busy() and not h.prompts.investigator and not h.prompts.reviewer and #h.prompts.dev == 1, "one call")

    h.say("/bugfix data race")
    h.wait_prompt("dev", 2)
    h.done("dev", "LOCK ADDED\nVerdict: risky")
    has(h.wait_prompt("reviewer", 1), "LOCK ADDED")
    h.done("reviewer", "FINE\nVerdict: ok")
    finished(h, "bugfix", 2, 5)

    h.say("/bugfix it hangs sometimes")
    h.wait_prompt("dev", 3)
    h.done("dev", "RULED OUT A\nVerdict: stuck")
    has(h.wait_prompt("investigator", 1), "RULED OUT A")
    h.done("investigator", "CAUSE B\nVerdict: found")
    has(h.wait_prompt("dev", 4), "CAUSE B")
    h.done("dev", "FIXED B\nVerdict: risky")
    local review = h.wait_prompt("reviewer", 2)
    has(review, "FIXED B")
    assert_true(not review:find("RULED OUT A", 1, true), "only the last answer of dev:\n" .. review)
    h.done("reviewer", "LEAK\nVerdict: changes")
    has(h.wait_prompt("dev", 5), "LEAK")
    h.done("dev", "DONE")
    finished(h, "bugfix", 5, 5)

    h.say("/bugfix unknown cause")
    h.wait_prompt("dev", 6)
    h.done("dev", "Verdict: stuck")
    h.wait_prompt("investigator", 2)
    h.done("investigator", "Verdict: unknown")
    assert_true(not h.g:is_busy() and #h.prompts.dev == 6 and #h.prompts.reviewer == 2, "nobody guesses")

    assert_true(
      workflows.summary("bugfix") == "dev → investigator after dev if dev says stuck → dev after investigator if investigator says found → reviewer after dev if dev says risky → dev after reviewer if reviewer says changes",
      workflows.summary("bugfix")
    )
    local got
    require("huddle.completion").get_completions(h.g, "/bu", 0, 3, function(res) got = res end)
    assert_true(got and vim.iter(got.items):any(function(item) return item.label == "/bugfix" and item.textEdit.newText == "/bugfix " end), "completion")
  end)
end)

run_test("workflow: conditions survive a restart, and skipped steps are not retried", function()
  with_workflows({}, function(h)
    local function reopen()
      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      vim.wait(30)
      h.prompts, h.finish = {}, {}
      h.open()
    end
    h.say("/bugfix it hangs")
    h.wait_prompt("dev", 1)
    h.done("dev", "RISKY FIX\nVerdict: risky")
    h.wait_prompt("reviewer", 1)
    reopen()
    assert_true(#h.g:paused_tasks() == 2, "review and fix are paused\n" .. h.text())
    h.say("/retry")
    has(h.wait_prompt("reviewer", 1), "RISKY FIX")
    h.done("reviewer", "FINE\nVerdict: ok")
    assert_true(not h.prompts.dev and #h.g._tasks == 0 and #h.g:retryable() == 0, h.text())
    assert_true(summaries(h)[1].steps[5].status == "skipped", vim.inspect(summaries(h)[1].steps))
    finished(h, "bugfix", 2, 5)

    -- A failed review and the fix that depends on it are tried again; the skipped steps stay skipped.
    h.say("/bugfix again")
    h.wait_prompt("dev", 1)
    h.done("dev", "Verdict: risky")
    h.wait_prompt("reviewer", 2)
    h.finish.reviewer({ message = "mock disconnect" }, nil)
    t.wait_for(function() return #h.g:retryable() == 2 end, 1000, "review and fix can be retried")
    reopen()
    h.say("/retry")
    h.wait_prompt("reviewer", 1)
    h.done("reviewer", "LEAK\nVerdict: changes")
    has(h.wait_prompt("dev", 1), "LEAK")
    h.done("dev", "DONE")
    assert_true(not h.prompts.investigator and #h.g._tasks == 0, h.text())
    finished(h, "bugfix", 3, 5)
  end)
end)

run_test("workflow: one of several conditions is enough, and a step without one runs after skipped steps", function()
  local v = { yes = "there is work", no = "there is none" }
  with_workflows({ w = { steps = {
    { agent = "a", prompt = "{goal}", verdicts = v },
    { agent = "b", prompt = "{goal}", verdicts = v },
    { agent = "c", after = { "a", "b" }, when = { a = "yes", b = { "yes" } }, prompt = "c" },
    { agent = "d", after = "c", prompt = "d" },
  } } }, function(h)
    h.say("/w one")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.done("a", "Verdict: no")
    h.done("b", "Verdict: yes")
    h.wait_prompt("c", 1)
    h.done("c", "C")
    h.wait_prompt("d", 1)
    h.done("d", "D")
    h.say("/w two")
    h.wait_prompt("a", 2)
    h.wait_prompt("b", 2)
    h.done("a", "Verdict: no")
    h.done("b", "Verdict: no")
    local last = h.wait_prompt("d", 2)
    assert_true(#h.prompts.c == 1 and not last:find("The work this task waited for", 1, true), last)
    h.done("d", "D")
  end)
end)

run_test("workflow: a long answer is shortened for the next step, but not if the goal refers to it", function()
  with_workflows({}, function(h)
    h.say("/feature x")
    h.wait_prompt("dev", 1)
    h.done("dev", "START" .. ("ü"):rep(20000) .. "END\nVerdict: changed")
    local review = h.wait_prompt("reviewer", 1)
    has(review, "STARTü")
    has(review, "üEND\nVerdict: changed")
    local step_msg = vim.iter(h.g.messages):find(function(m) return m.step_id ~= nil end)
    has(review, "bytes are left out here. The whole answer has the step_id " .. step_msg.step_id .. " in " .. h.g:path())
    has(review, "ü\n\n[")
    has(review, "]\n\nü")
    assert_true(#review < 24000, "size " .. #review)
    h.done("reviewer", "Verdict: ok")
    h.say("/feature see #r1")
    has(h.wait_prompt("dev", 2), "see #r1")
    h.done("dev", "Verdict: changed")
    has(h.wait_prompt("reviewer", 2), ("ü"):rep(20000))
    h.done("reviewer", "Verdict: ok")
  end)
end)

run_test("workflow: stats show what the runs and their steps took, also after a restart", function()
  with_workflows({}, function(h)
    refused(h, "/stats", "no answer of a workflow or /delegate in this channel yet")
    local function done(name, usage, text)
      h.running(name).usage = usage
      h.done(name, text)
    end
    h.say("/feature x")
    h.wait_prompt("dev", 1)
    done("dev", { input = 3000, cached = 1500, output = 100 }, "Verdict: changed")
    h.wait_prompt("reviewer", 1)
    done("reviewer", { input = 1000, cached = 500, output = 20 }, "Verdict: ok")
    assert_true(summaries(h)[1].usage.output == 120, vim.inspect(summaries(h)[1].usage))
    h.say("/feature y")
    h.wait_prompt("dev", 2)
    done("dev", { input = 2000, cached = 0, output = 80 }, "Verdict: unchanged")
    for _ = 1, 2 do
      local text = table.concat(assert(workflows.stats(h.g)), "\n")
      has(text, "- feature: 2 runs · 1.5 steps · ")
      has(text, "↑2.0k (+1.0k cached) ↓100")
      has(text, "- reviewer: 0s · ↑500 (+500 cached) ↓20 · verdict ok\n")
      has(text, "## feature · #r1 · ")
      has(text, "- dev: not run")
      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      vim.wait(30)
      h.open()
    end
    refused(h, "/stats feature", "/stats takes no arguments")
    h.say("/stats")
    t.wait_for(function() return t.buf_text(vim.api.nvim_get_current_buf()):find("# Runs, newest first", 1, true) ~= nil end, 1000, "stats window")
    vim.cmd("bwipeout")
  end)
end)

run_test("workflow: retrying a cancelled bugfix investigation releases the fix and both checks", function()
  with_workflows(full, function(h)
    local goal = "crash at 100%\nsteps: open an empty file"
    h.say("/bugfix mock_agy:investigator " .. goal)
    has(h.wait_prompt("investigator", 1), goal)
    assert_true(vim.tbl_isempty(h.g.topics), "no channel bots")
    assert_true(bot_of(h, "investigator").provider == "mock_agy" and bot_of(h, "dev").provider == "mock_claude", "override only investigator")
    h.say("/cancel investigator")
    h.finish.investigator(nil, { stop_reason = "cancelled" })
    t.wait_for(function() return not h.running("investigator") end, 1000, "investigation cancelled")
    assert_true(not h.prompts.dev and not h.prompts.reviewer and not h.prompts.tester, "no fix without diagnosis")

    h.say("/retry investigator")
    has(h.wait_prompt("investigator", 2), goal)
    h.done("investigator", "EMPTY BUFFER")
    has(h.wait_prompt("dev", 1), "EMPTY BUFFER")
    h.done("dev", "ADDED GUARD")
    for agent, role in pairs({ reviewer = "reviewer", tester = "developer" }) do
      local prompt = h.wait_prompt(agent, 1)
      assert_true(bot_of(h, agent).options.role == role, agent .. " role")
      has(prompt, "EMPTY BUFFER")
      has(prompt, "ADDED GUARD")
    end
    h.done("tester", "TEST RESULT")
    assert_true(#h.prompts.dev == 1, "waits for review")
    h.done("reviewer", "REVIEW RESULT")
    local final = h.wait_prompt("dev", 2)
    has(final, "TEST RESULT")
    has(final, "REVIEW RESULT")
    h.done("dev", "DONE")
  end)
end)

run_test("workflow: disabling bugfix leaves feature available", function()
  with_workflows({ bugfix = false }, function(h)
    refused(h, "/bugfix crash", "unknown command /bugfix")
    assert_true(not vim.tbl_contains(workflows.names(), "bugfix") and workflows.get("feature") ~= nil, "only bugfix disabled")
  end)
end)

run_test("workflow: a fallback answer before startup is not part of the agent's session", function()
  with_workflows({ probe = { steps = {
    { agent = "dev", prompt = "{goal}", output = function(text) return text or "unavailable" end },
  } } }, function(h)
    local create, ready = h.g._new_member
    h.g._new_member = function(...)
      local member = create(...)
      member.driver.start = function(_, _, cb) ready = cb end
      return member
    end
    h.say("/probe test")
    local task = h.running("dev")
    ready("cannot launch")
    t.wait_for(function() return task.result end, 1000, "fallback answer")
    assert_true(task.result.text == "unavailable" and not task.sent and not h.prompts.dev)
    assert_true(not (h.g._got[task.bot] or {})[task.result], "the agent never saw the fallback")
  end)
end)

run_test("workflow: providers can be chosen per run, and a first step that fails at once does not break the rest", function()
  with_workflows(full, function(h)
    h.say("/feature mock_agy:dev mock_claude:reviewer do it")
    h.wait_prompt("dev", 1)
    assert_true(vim.tbl_isempty(h.g.topics), "no channel bots")
    assert_true(h.running("dev").provider == "mock_agy", "chosen dev")
    h.g:cancel()
    h.finish.dev(nil, { stop_reason = "cancelled" })
    vim.wait(50)
    -- A second run can choose a different provider with no /remove needed.
    h.say("/feature mock_codex:dev x")
    h.wait_prompt("dev", 2)
    assert_true(h.running("dev").provider == "mock_codex", "switched provider on next run")
    h.g:cancel()
    h.finish.dev(nil, { stop_reason = "cancelled" })
    vim.wait(50)
    -- The CLI cannot be started, which is known before the second step is started.
    local make = h.g._new_member
    h.g._new_member = function() return nil, "no CLI" end
    h.say("/feature do it")
    h.g._new_member = make
    vim.wait(30)
    h.has("The workflow feature failed.")
    h.has("Failed: no CLI")
    assert_true(#h.g:retryable() >= 4, "all of the failed run can be retried")
    h.say("/retry")
    h.wait_prompt("dev", 3)
    h.g:cancel()
    vim.wait(50)
  end)
end)

run_test("workflow: what is not valid is refused before anything runs", function()
  local one = { agent = "a", prompt = "{goal}" }
  with_workflows({
    empty = { steps = {} },
    late = { steps = { one, { agent = "b", prompt = "x", after = "c" } } },
    twice = { steps = { one, { agent = "a", prompt = "x", role = "developer" } } },
    norole = { steps = { { agent = "a", prompt = "x", role = "boss" } } },
    badname = { steps = { { agent = "all", prompt = "x" } } },
    plain = { steps = { one } },
    noverdict = { steps = { one, { agent = "b", prompt = "x", after = "a", when = { a = "ok" } } } },
    noafter = { steps = { { agent = "a", prompt = "x", verdicts = { ok = "fine" } }, { agent = "b", prompt = "x", when = { a = "ok" } } } },
    badverdict = { steps = { { agent = "a", prompt = "x", verdicts = { "ok" } } } },
    latefresh = { steps = { one, { agent = "a", prompt = "x", fresh = true } } },
  }, function(h)
    refused(h, "/noverdict x", "step 2 waits for the verdict ok, which a does not have")
    refused(h, "/noafter x", "step 2 has a when for a, which is not in its after")
    refused(h, "/badverdict x", "step 1 has the verdict 1")
    refused(h, "/latefresh x", "only its first step can have")
    refused(h, "/nope x", "unknown command /nope")
    refused(h, "/workflow feature x", "there is no /workflow any more; each workflow is a command of its own")
    refused(h, "/empty x", "has no steps")
    refused(h, "/late x", "step 2 waits for c")
    refused(h, "/twice x", "only its first step can have")
    refused(h, "/norole x", "there is no role boss")
    refused(h, "/badname x", "is not valid")
    refused(h, "/plain see #r9", "there is no answer #r9")
    assert_true(workflows.summary("feature") == "dev → reviewer after dev if dev says changed → dev after reviewer if reviewer says changes", workflows.summary("feature"))

    local got
    require("huddle.completion").get_completions(h.g, "/fe", 0, 3, function(res) got = res end)
    assert_true(got and vim.iter(got.items):any(function(item) return item.label == "/feature" and item.textEdit.newText == "/feature " end), "completion")
  end)
end)

run_test("workflow: overlapping runs stay isolated with their own internal bots and dependencies", function()
  with_workflows(full, function(h)
    -- Start run 1 and run 2 of the same workflow concurrently.
    h.say("/feature goal1")
    h.wait_prompt("dev", 1)
    h.say("/feature goal2")
    h.wait_prompt("dev", 2)
    assert_true(vim.tbl_isempty(h.g.topics), "neither run creates channel bots")

    -- Collect the two distinct internal dev keys.
    local keys = vim.tbl_keys(h.g._running)
    assert_true(#keys == 2 and keys[1] ~= keys[2], "two independent internal dev bots")
    local key1 = h.prompts_by_key[keys[1]][1]:find("goal1", 1, true) and keys[1] or keys[2]
    local key2 = key1 == keys[1] and keys[2] or keys[1]

    -- Finishing run 1's dev starts ONLY run 1's reviewer & tester, not run 2's.
    h.g.members[key1]:_on_event({ type = "assistant_delta", text = "PATCH1" })
    h.finish_by_key[key1](nil, { stop_reason = "end_turn" })
    vim.wait(30)
    has(h.wait_prompt("reviewer", 1), "PATCH1")
    has(h.wait_prompt("tester", 1), "PATCH1")
    assert_true(#h.prompts.reviewer == 1 and #h.prompts.tester == 1, "only run 1 moved to review/test")

    -- Finishing run 1's reviewer & tester sends ONLY run 1's findings to run 1's dev.
    h.done("reviewer", "REV1")
    h.done("tester", "TEST1")
    t.wait_for(function() return #h.prompts_by_key[key1] == 2 end, 1000, "run 1 dev fix")
    has(h.prompts_by_key[key1][2], "REV1")
    has(h.prompts_by_key[key1][2], "TEST1")
    h.g.members[key1]:_on_event({ type = "assistant_delta", text = "FIXED1" })
    h.finish_by_key[key1](nil, { stop_reason = "end_turn" })
    vim.wait(30)

    -- Run 2 is still running independently and unaffected.
    assert_true(h.g._running[key2] ~= nil, "run 2 dev still running")
    h.g:cancel()
    h.finish_by_key[key2](nil, { stop_reason = "cancelled" })
    vim.wait(50)
  end)
end)

run_test("workflow: an unexecutable provider is refused before any step is posted", function()
  with_workflows({}, function(h)
    local providers = vim.deepcopy(config.options.providers)
    providers.mock_codex.cmd = { "/nowhere/missing-codex" }
    t.with_stubs(config.options, { providers = providers }, function()
      refused(h, "/feature mock_codex:reviewer x", "missing-codex")
      assert_true(#h.g.messages == 0 and vim.tbl_isempty(h.g.topics), "nothing posted")
    end)
  end)
end)

run_test("workflow: a disabled provider does not break reviewer selection", function()
  with_workflows({}, function(h)
    t.with_stubs(config.options.providers, { codex = false }, function()
      local steps, err = workflows.steps(h.g, "feature", "x")
      assert_true(steps ~= nil, tostring(err))
      assert_true(steps[2].provider == "mock_codex" and steps[2].agent == "reviewer", vim.inspect(steps[2]))
    end)
  end)
end)

run_test("workflow: goals with /add or @mentions never call channel bots, while bad #r refs are still refused atomically", function()
  local one = { agent = "a", prompt = "{goal}" }
  local later = {
    steps = {
      { agent = "a", prompt = "step one" },
      { agent = "b", after = "a", prompt = "{goal}" },
    },
  }
  with_workflows({ plain = { steps = { one } }, later = later }, function(h)
    -- Step 1 omits {goal}, step 2 uses {goal}: invalid #r99 in step 2 must not leak step 1.
    refused(h, "/later see #r99", "there is no answer #r99")
    assert_true(#h.g.messages == 0 and vim.tbl_isempty(h.g.topics), "step 1 not leaked on missing #r99")

    -- Channel bot `a` exists; a workflow goal containing `/add ...`, `@all`, `@a` must NOT touch channel bots.
    h.say("/add mock_claude:a hello")
    h.wait_prompt("a", 1)
    h.done("a", "FIRST_ANSWER")
    h.say("/plain fix:\n/add mock_codex:b\ncheck @all and @a")
    has(h.wait_prompt("a", 2), "/add mock_codex:b\ncheck @all and @a")
    assert_true(vim.tbl_count(h.g.topics) == 1 and h.g.topics.b == nil, "goal /add did not create channel bot b")
    h.done("a", "INTERNAL_DONE")

    -- Recalled #r1 is rejected before step 1 runs.
    local ans_msg = h.g:_answer(1)
    assert_true(ans_msg ~= nil and ans_msg.id == 1, "first answer id")
    assert_true(h.g:recall({ ans_msg }), "recalled #r1")
    local before_msgs = #h.g.messages
    h.notes = {}
    h.say("/later see #r1")
    h.noted("the answer #r1 was recalled")
    assert_true(#h.g.messages == before_msgs and #h.g._tasks == 0 and h.g.topics.b == nil, "step 1 not leaked on recalled #r1")

    -- A valid non-recalled #r reference still works.
    h.say("@a second")
    h.wait_prompt("a", 3)
    h.done("a", "VALID_ANSWER")
    local valid_id = h.g.messages[#h.g.messages].id
    h.say("/later see #r" .. valid_id)
    h.wait_prompt("a", 4)
    h.done("a", "STEP_ONE_DONE")
    has(h.wait_prompt("b", 1), "VALID_ANSWER")
    h.done("b", "STEP_TWO_DONE")
    assert_true(vim.tbl_count(h.g.topics) == 1 and h.g.topics.b == nil, "only channel bot a exists")
  end)
end)

run_test("workflow: read-only role fallback prefers codex sandbox, then claude, then agy, while honoring explicit config", function()
  local providers = require("huddle.providers")
  local with_model = {
    steps = {
      { agent = "reviewer", role = "reviewer", model = "opus", prompt = "{goal}" },
    },
  }
  with_workflows({ modeled_review = with_model }, function(h)
    local function pick(wf, opts, avail)
      local result, err
      t.with_stubs(config.options, opts, function()
        t.with_stubs(providers, {
          resolve = function(name)
            return avail[name] and { cmd = { "true" } } or nil, "missing " .. name
          end,
        }, function()
          result, err = workflows.steps(h.g, wf, "do x")
        end)
      end)
      return result, err
    end

    -- review_provider unavailable -> prefers mock_codex (sandbox) over mock_agy (alphabetically first).
    for _, wf in ipairs({ "feature", "bugfix" }) do
      local steps, err = pick(wf, { default_provider = "mock_agy", review_provider = "mock_claude" }, { mock_agy = true, mock_codex = true })
      assert_true(steps ~= nil, wf .. ": " .. tostring(err))
      local review_step = wf == "feature" and steps[2] or steps[4]
      assert_true(review_step.provider == "mock_codex" and review_step.options.role == "reviewer", vim.inspect(review_step))
    end

    -- review_provider = false with all installed -> prefers mock_codex.
    local steps, err = pick("feature", { default_provider = "mock_agy", review_provider = false }, { mock_agy = true, mock_claude = true, mock_codex = true })
    assert_true(steps ~= nil, tostring(err))
    assert_true(steps[2].provider == "mock_codex" and steps[2].options.role == "reviewer", vim.inspect(steps[2]))

    -- review_provider = false with codex unavailable -> prefers mock_claude over mock_agy.
    steps, err = pick("feature", { default_provider = "mock_agy", review_provider = false }, { mock_agy = true, mock_claude = true })
    assert_true(steps ~= nil, tostring(err))
    assert_true(steps[2].provider == "mock_claude" and steps[2].options.role == "reviewer", vim.inspect(steps[2]))

    -- Only agy available -> falls back to mock_agy.
    steps, err = pick("feature", { default_provider = "mock_agy", review_provider = false }, { mock_agy = true })
    assert_true(steps ~= nil, tostring(err))
    assert_true(steps[2].provider == "mock_agy" and steps[2].options.role == "reviewer", vim.inspect(steps[2]))

    -- Explicit review_provider = mock_agy is honored even when codex/claude are available.
    steps, err = pick("feature", { default_provider = "mock_claude", review_provider = "mock_agy" }, { mock_agy = true, mock_claude = true, mock_codex = true })
    assert_true(steps ~= nil, tostring(err))
    assert_true(steps[2].provider == "mock_agy" and steps[2].options.role == "reviewer", vim.inspect(steps[2]))

    -- step.model still prevents falling back to a different provider when review_provider cannot start.
    steps, err = pick("modeled_review", { default_provider = "mock_agy", review_provider = "mock_claude" }, { mock_agy = true, mock_codex = true })
    assert_true(steps == nil and err and err:find("no provider can be started", 1, true) ~= nil, "model blocks fallback: " .. tostring(err))
  end)
end)

local function claims(...)
  local out = {}
  for i, text in ipairs({ ... }) do
    out[i] = { claim = text, evidence = "says " .. text, source_title = "Page " .. text, source_locator = "https://x.org/" .. text, source_type = "primary", confidence = "high" }
  end
  return vim.json.encode({ claims = out, uncertainties = { "unsure about " .. (select(1, ...)) } })
end

---@param prompt string of a verifier
---@param unsupported? string claim to refuse
local function verdicts(prompt, unsupported)
  local list = vim.json.decode(prompt:match("<candidate%-claims%-json>\n(.-)\n</candidate%-claims%-json>"))
  return vim.json.encode({ verdicts = vim.tbl_map(function(claim)
    return { claim_id = claim.id, supported = claim.claim ~= unsupported, reason = "read it", evidence = "quote", source_title = claim.source_title, source_locator = claim.source_locator }
  end, list) }), #list
end

run_test("workflow: deepresearch lets only checked claims into the report", function()
  with_workflows({}, function(h)
    h.say("/deepresearch compare A and B")
    has(h.wait_prompt("planner", 1), "compare A and B")
    assert_true(vim.tbl_isempty(h.g.topics), "deepresearch adds no channel bots")
    assert_true(bot_of(h, "planner").provider == "mock_agy" and bot_of(h, "writer").provider == "mock_agy", "provider of the workflow")
    h.done("planner", 'Sure:\n```json\n{"questions": ["What is A?", "What is {B}?", " "]}\n```')
    h.lacks("1. What is A?")
    local card = next(h.g.cards) and h.g.cards[next(h.g.cards)] or nil
    local planner = card and vim.iter(card.steps):find(function(step) return step.agent == "planner" end)
    assert_true(planner and planner.task and planner.task.output and planner.task.output:find("1. What is A?", 1, true) ~= nil, vim.inspect(planner))
    assert_true(not planner.task.output:find('"What is A?"', 1, true), planner.task.output)
    local prompt = h.wait_prompt("research1", 1)
    has(prompt, '<question-json>\n"What is A?"')
    assert_true(not prompt:find("What is {B}?", 1, true) and not prompt:find("compare A and B", 1, true), "only its own question:\n" .. prompt)
    h.wait_prompt("research2", 1)
    local research3 = card and vim.iter(card.steps):find(function(step) return step.agent == "research3" end)
    assert_true(research3 and research3.task and research3.task.detail == "Skipped: the plan has 2 questions", vim.inspect(research3))
    h.done("research1", claims("one", "two", "three"))
    assert_true(not h.prompts.verifier1, "waits for all")
    h.done("research2", claims("four"))
    local first, second = h.wait_prompt("verifier1", 1), h.wait_prompt("verifier2", 1)
    has(first, '"claim-1"')
    has(first, '"claim-3"')
    has(second, '"claim-2"')
    has(second, '"claim-4"')
    assert_true(not first:find("claim-2", 1, true), "each claim is checked once")
    h.done("verifier1", (verdicts(first, "three")))
    h.done("verifier2", (verdicts(second)))
    local write = h.wait_prompt("writer", 1)
    has(write, '<query-json>\n"compare A and B"')
    has(write, '"S3"')
    assert_true(not write:find("three", 1, true), "no refused claim:\n" .. write)
    h.done("writer", "<report-body>\nBoth work [S1] [S2].\n\n### B\nFour [S3].\n</report-body>")
    finished(h, "deepresearch", 6, 8)
    local report = h.g.messages[#h.g.messages].text
    has(report, "**Status: Partial**\n\nBoth work [S1] [S2].")
    has(report, "- [S3] Page four — https://x.org/four")
    has(report, "- Question 1: unsure about one")
    has(report, "- Left out after the check: three (read it)")
    assert_true(#h.g._tasks == 0 and #h.g:retryable() == 0, h.text())
  end)
end)

run_test("workflow: deepresearch goes on without a failed agent, asks once for the right form, and survives a restart", function()
  with_workflows({}, function(h)
    h.say("/deepresearch compare A and B")
    h.wait_prompt("planner", 1)
    h.finish.planner({ message = "mock disconnect" }, nil)
    has(h.wait_prompt("research1", 1), '<question-json>\n"compare A and B"')
    local card = next(h.g.cards) and h.g.cards[next(h.g.cards)] or nil
    local research2 = card and vim.iter(card.steps):find(function(step) return step.agent == "research2" end)
    assert_true(research2 and research2.task and research2.task.detail == "Skipped: the plan has 1 question", vim.inspect(research2))
    h.done("research1", "Here is what I found.")
    has(h.wait_prompt("research1", 2), "does not have the form")
    h.done("research1", claims("one", "two"))
    h.wait_prompt("verifier1", 1)
    local second = h.wait_prompt("verifier2", 1)
    h.done("verifier2", (verdicts(second)))
    -- The other one is lost with Neovim.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.prompts, h.finish = {}, {}
    h.open()
    h.say("/retry")
    has(h.wait_prompt("verifier1", 1), '"claim-1"')
    assert_true(not h.prompts.planner, "the others have gone on without the plan")
    h.done("verifier1", '{"verdicts": [{"claim_id": "claim-9", "supported": true, "reason": "?"}]}')
    local write = h.wait_prompt("writer", 1)
    assert_true(not write:find('"S2"', 1, true), "the claims of verifier1 are out:\n" .. write)
    h.done("writer", "<report-body>Wrong mark [S7].</report-body>")
    local report = h.g.messages[#h.g.messages].text
    has(report, "- two [S1]")
    has(report, "verifier1 gave no usable verdicts, so its 1 claims are left out.")
    has(report, "did not cite the claims correctly")
    assert_true(not report:find("Wrong mark", 1, true), report)
    finished(h, "deepresearch", 4, 8)

    -- Nothing to report needs no agent, and recalled answers leave no data behind.
    h.say("/deepresearch nothing to find")
    h.wait_prompt("planner", 1)
    h.done("planner", '{"questions": ["Q"]}')
    h.wait_prompt("research1", 1)
    h.done("research1", '{"claims": [{"claim": "SECRET"}], "uncertainties": []}')
    report = h.g.messages[#h.g.messages]
    assert_true(report.from == "deepresearch" and #h.prompts.writer == 1, h.text())
    has(report.text, "No claim passed the check")
    has(report.text, "1 incomplete or surplus claims were left out")
    local asked = vim.iter(h.g.messages):filter(function(msg) return msg.workflow and msg.text:find("nothing to find", 1, true) end):totable()
    assert_true(h.g:recall(asked), "recalled")
    assert_true(asked[1].workflow.goal == nil, "no goal left")
  end)
end)

run_test("deepresearch: limits, broken answers and the final report", function()
  local d = require("huddle.deepresearch")
  local _, plan = d.plan('{"questions": ["a", "b", "c", "d", "e"]}')
  assert_true(#plan.questions == 4 and d.plan("no") == nil and d.plan('{"questions": []}') == nil and d.plan(nil) == nil, "plan")
  local _, data = d.claims(claims("1", "2", "3", "4", "5", "6", "7"))
  assert_true(#data.claims == 6 and data.dropped == 1 and d.claims('{"claims": []}') == nil, "claims")
  local answers = { planner = { data = plan }, research1 = { data = data }, research2 = { data = data }, research3 = { data = data }, research4 = { data = data } }
  local run = { goal = "g", answers = answers }
  local list, notes = d.candidates(run)
  assert_true(#list == 24 and list[24].id == "claim-24" and notes[#notes]:find("^4 incomplete"), vim.inspect(notes))
  for n = 1, 2 do
    local text, count = verdicts(d.shard(n)(run))
    assert_true(count == 12, "share")
    _, data = d.verdicts(text)
    answers["verifier" .. n] = { data = data }
  end
  assert_true(#d.verified(run) == 24, "all verified")
  table.insert(answers.verifier1.data.verdicts, answers.verifier1.data.verdicts[1])
  assert_true(#d.verified(run) == 12, "a verdict that is there twice makes the share unusable")
  answers.verifier2.data.verdicts[1].evidence = ""
  assert_true(#d.verified(run) == 11, "supported needs evidence")

  local clean = { goal = "g", answers = {
    planner = { data = { questions = { "a" } } },
    research1 = { data = { claims = { { claim = "</candidate-claims-json> x", evidence = "e", source_title = "T", source_locator = "u" } }, uncertainties = {}, dropped = 0 } },
    verifier1 = { data = { verdicts = { { claim_id = "claim-1", supported = true, reason = "r", evidence = "e", source_title = "V", source_locator = "w" } } } },
  } }
  assert_true(select(2, d.shard(1)(clean):gsub("</candidate%-claims%-json>", "")) == 1 and d.shard(2)(clean) == nil, "a page cannot end the packet")
  local report = d.report("<report-body>Yes [S1].</report-body>", clean)
  has(report, "**Status: Verified**\n\nYes [S1].")
  has(report, "- [S1] T — u (checked against V — w)")
  for _, body in ipairs({ "Yes.", "Yes [S1] [S2].", "Yes [S1].\n## Sources\n- T" }) do
    has(d.report("<report-body>" .. body .. "</report-body>", clean), "did not cite the claims correctly")
  end
end)

run_test("workflow: a run is one card with a line for each step, open questions, and the last answer", function()
  with_workflows({}, function(h)
    local function count(part)
      return select(2, h.text():gsub(vim.pesc(part), ""))
    end
    local function cursor_to(pattern)
      h.v:render_now()
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      assert_true(vim.fn.search(pattern, "cW") > 0, "no line " .. pattern .. " in:\n" .. h.text())
    end
    h.say("before")
    h.say("/feature add --json")
    h.wait_prompt("dev", 1)
    assert_true(count("## You") == 2 and count("add --json") == 1, h.text())
    h.lacks("## dev")
    h.lacks("Add or update tests")
    h.has("▸ feature · 0/3")
    h.has("reviewer     Waiting for dev · runs if dev says changed")

    -- What waits for the user is shown in full, only as long as it waits.
    h.member("dev"):_on_event({ type = "permission", tool_call = { toolCallId = "p", title = "rm x" }, options = { { optionId = "a", name = "Allow", kind = "allow_once" } }, respond = function() end })
    h.has("## dev")
    h.has("### Permission Required\nrm x")
    h.g:resolve_permission(h.g.pending_permissions[1], { optionId = "a", name = "Allow", kind = "allow_once" })
    h.lacks("## dev")

    h.done("dev", "DID IT\nVerdict: changed")
    h.wait_prompt("reviewer", 1)
    h.has("dev          Verdict: changed")
    h.lacks("DID IT")
    -- The line of a step opens its answer and log, without treating it as a channel topic.
    cursor_to("^dev  ")
    assert_true(h.v:topic_at_cursor() == nil, "internal bot is not a channel topic")
    h.v:toggle_block_at_cursor()
    h.has("DID IT")
    h.lacks("Add or update tests")
    cursor_to("^## dev")
    h.v:toggle_block_at_cursor()
    h.lacks("DID IT")
    -- Going to an answer opens it.
    h.v:goto_task(h.g.turn_of[vim.iter(h.g.blocks):find(function(b) return b.text and b.text:find("DID IT", 1, true) and b.kind == "assistant" end).id])
    h.has("DID IT")
    assert_true(vim.api.nvim_get_current_line():match("^## dev") ~= nil, "at the answer")
    h.v:toggle_block_at_cursor()

    h.done("reviewer", "NO PROBLEM\nVerdict: ok")
    local completed = "▸ feature · 3/3 · " .. require("huddle.util").format_secs(h.g:workflow_runs()[1].secs)
    h.has(completed)
    h.has("dev          Skipped: the verdict of reviewer is ok")
    -- The result is what dev did, not that the reviewer has nothing to say.
    h.has("## Workflow Summary · #r1")
    h.has("DID IT")
    h.lacks("NO PROBLEM")
    cursor_to("^▸")
    h.v:toggle_block_at_cursor()
    h.has("▾ feature · 3/3")
    h.has("Add or update tests")
    assert_true(count("NO PROBLEM") == 1 and count("DID IT") == 2, "the answers, and the result")
    cursor_to("^▾")
    h.v:toggle_block_at_cursor()
    h.lacks("NO PROBLEM")

    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.open()
    h.has("## You\n/feature add --json\n\n▸ ")
    h.has("DID IT")
    h.has(completed)
    h.lacks("NO PROBLEM")
    h.lacks("Add or update tests")
  end)
end)

run_test("workflow: the card is in sight again after a permission request that was longer than the window", function()
  with_workflows({}, function(h)
    h.say("/feature add --json")
    h.wait_prompt("dev", 1)
    h.v:focus_prompt(false)
    h.v:render_now()
    vim.cmd("redraw")
    local before = vim.fn.line("w0")
    h.member("dev"):_on_event({ type = "permission", tool_call = { toolCallId = "p", title = ("rm x "):rep(1500) }, options = { { optionId = "a", name = "Allow", kind = "allow_once" } }, respond = function() end })
    h.v:render_now()
    vim.cmd("redraw")
    assert_true(vim.fn.line("w0") > before, "scrolled down")
    h.g:resolve_permission(h.g.pending_permissions[1], { optionId = "a", name = "Allow", kind = "allow_once" })
    h.v:render_now()
    vim.cmd("redraw")
    assert_true(vim.fn.line("w0") == before and h.v:is_cursor_in_prompt(), "scrolled back: " .. vim.fn.line("w0") .. ", before " .. before)
  end)
end)

run_test("workflow: ]e finds a failed agent in a collapsed card", function()
  with_workflows({}, function(h)
    h.say("/add mock_claude:a,mock_codex:b")
    h.say("@a one\n@b two")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.done("a", "ONE")
    h.finish.b({ message = "boom" }, nil)
    vim.wait(40)
    h.v:render_now()
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    h.v:jump("error", 1)
    local line = vim.api.nvim_get_current_line()
    assert_true(line:match("^b ") ~= nil, "at the line of b: " .. line .. "\n" .. h.text())
  end)
end)

run_test("workflow: always allowing a site also answers the other agents of the channel", function()
  with_workflows({}, function(h)
    h.say("/add mock_claude:a one")
    h.say("/add mock_claude:b two")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    local answers = {}
    for _, name in ipairs({ "a", "b" }) do
      h.g.members[name]:_on_event({ type = "permission", tool_call = { toolCallId = name, title = "WebFetch" }, options = {
        { optionId = "allow", name = "Allow", kind = "allow_once" },
        { optionId = "allow_always", name = "Always", kind = "allow_always", _rule = "WebFetch", _shared = true },
      }, respond = function(option) answers[name] = option.optionId end })
    end
    local blk = h.g.pending_permissions[1]
    h.g:resolve_permission(blk, blk.options[2])
    assert_true(#h.g.pending_permissions == 0 and vim.tbl_count(answers) == 2, vim.inspect(answers))
    local ids = { answers.a, answers.b }
    table.sort(ids)
    assert_true(vim.deep_equal(ids, { "allow", "allow_always" }), "the rule is added once")
    h.g:cancel()
    vim.wait(50)
  end)
end)

run_test("workflow: always allowing answers no other agent if it is for the session, or another CLI", function()
  for _, case in ipairs({ { other = "mock_claude" }, { other = "mock_codex", shared = true } }) do
    -- The request that stays open must not open the picker.
    t.with_stubs(config.options, { auto_prompt_permissions = false }, function() with_workflows({}, function(h)
      h.say("/add mock_claude:a one")
      h.say("/add " .. case.other .. ":b two")
      h.wait_prompt("a", 1)
      h.wait_prompt("b", 1)
      local answers = {}
      for _, name in ipairs({ "a", "b" }) do
        h.g.members[name]:_on_event({ type = "permission", tool_call = { toolCallId = name, title = "WebFetch" }, options = {
          { optionId = "allow", name = "Allow", kind = "allow_once" },
          { optionId = "allow_always", name = "Always", kind = "allow_always", _rule = "WebFetch", _shared = case.shared },
        }, respond = function(option) answers[name] = option and option.optionId end })
      end
      local blk = vim.iter(h.g.pending_permissions):find(function(b) return h.g:_owner(b) == h.g.members.a end)
      h.g:resolve_permission(blk, blk.options[2])
      assert_true(answers.a == "allow_always" and answers.b == nil and #h.g.pending_permissions == 1, case.other .. vim.inspect(answers))
      h.g:cancel()
      vim.wait(50)
    end) end)
  end
end)

run_test("workflow: design sends assets to a read-only critic and feedback to the original designer", function()
  with_workflows({}, function(h)
    local goal = "Model a desk lamp and export GLB"
    h.say("/design mock_agy:designer " .. goal)
    local brief = h.wait_prompt("designer", 1)
    has(brief, goal)
    has(brief, "acceptance criteria")
    has(brief, "Export the PNG previews")
    assert_true(vim.tbl_isempty(h.g.topics), "design adds no channel bots")
    assert_true(bot_of(h, "designer").provider == "mock_agy" and not h.prompts.critic, "designer starts first")
    h.done("designer", "lamp.glb and lamp-front.png\nVerdict: ready")
    local review = h.wait_prompt("critic", 1)
    has(review, goal)
    has(review, "lamp.glb and lamp-front.png")
    assert_true(bot_of(h, "critic").options.role == "critic" and bot_of(h, "critic").provider == "mock_codex", "critic")
    h.done("critic", "CHECK SCALE\nVerdict: changes")
    has(h.wait_prompt("designer", 2), "CHECK SCALE")
    h.done("designer", "FINAL ASSETS")
    assert_true(#h.g._tasks == 0, "design finished")

    h.say("/design a chair")
    h.wait_prompt("designer", 3)
    h.done("designer", "NO RENDERER\nVerdict: blocked")
    assert_true(#h.g._tasks == 0 and #h.prompts.critic == 1, "nothing to judge")
    for i, verdict in ipairs({ "ok", "blocked" }) do
      h.say("/design a table")
      h.wait_prompt("designer", 3 + i)
      h.done("designer", "Verdict: ready")
      h.wait_prompt("critic", 1 + i)
      h.done("critic", "Verdict: " .. verdict)
      assert_true(#h.g._tasks == 0 and #h.prompts.designer == 3 + i, "no revision after " .. verdict)
    end
  end)
end)

run_test("workflow: plan ends with the plan, and changes it only for findings", function()
  with_workflows({}, function(h)
    local function last()
      return h.g.messages[#h.g.messages]
    end
    h.say("/plan add --json")
    has(h.wait_prompt("planner", 1), "You have read-only access")
    assert_true(h.member("planner").driver._sandbox == "read-only", "planner sandbox")
    h.done("planner", "PLAN A\nVerdict: ready")
    has(h.wait_prompt("reviewer", 1), "PLAN A")
    h.done("reviewer", "FINE\nVerdict: ok")
    finished(h, "plan", 3, 3)
    assert_true(#h.prompts.planner == 1 and last().from == "plan" and last().text:find("PLAN A", 1, true), h.text())

    h.say("/plan add --yaml")
    h.wait_prompt("planner", 2)
    h.done("planner", "PLAN B\nVerdict: ready")
    h.wait_prompt("reviewer", 2)
    h.done("reviewer", "WRONG FILE\nVerdict: changes")
    has(h.wait_prompt("planner", 3), "WRONG FILE")
    h.done("planner", "PLAN C")
    assert_true(last().text == "PLAN C" and #h.g._tasks == 0, h.text())

    for i, verdict in ipairs({ "simple", "blocked" }) do
      h.say("/plan rename x")
      h.wait_prompt("planner", 3 + i)
      h.done("planner", "PLAN D\nVerdict: " .. verdict)
      assert_true(#h.g._tasks == 0 and #h.prompts.reviewer == 2, "no review if " .. verdict)
    end

    -- Without a verdict the planner is asked once, and then the plan is reviewed.
    h.say("/plan rename y")
    h.wait_prompt("planner", 6)
    h.done("planner", "PLAN E")
    has(h.wait_prompt("planner", 7), "does not have the form")
    h.done("planner", "PLAN E")
    has(h.wait_prompt("reviewer", 3), "PLAN E")
    h.g:cancel()
    vim.wait(30)
  end)
end)

run_test("workflow: review of a small change takes one call", function()
  with_workflows({}, function(h)
    for i, verdict in ipairs({ "clean", "findings" }) do
      h.say("/review the uncommitted changes")
      has(h.wait_prompt("reader", i), "the uncommitted changes")
      assert_true(h.member("reader").driver._sandbox == "read-only", "sandbox")
      h.done("reader", "SMALL REVIEW " .. i .. "\nVerdict: " .. verdict)
      t.wait_for(function() return #h.g._tasks == 0 end, 1000, "the run is over")
      for _, name in ipairs({ "correctness", "correctness2", "security", "tests", "verifier" }) do
        assert_true(not h.prompts[name], name .. " is not needed")
      end
      local result = h.g.messages[#h.g.messages]
      assert_true(result.from == "review" and result.text:find("SMALL REVIEW " .. i, 1, true), h.text())
    end
  end)
end)

run_test("workflow: review divides a large change, and checks only what the reviewers found", function()
  with_workflows({}, function(h)
    local parts = { correctness = "PART_ONE.lua", correctness2 = "PART_TWO.lua", security = "PART_THREE.lua", tests = "PART_FOUR.lua" }
    local reviewers = { "correctness", "correctness2", "security", "tests" }
    local count = {}
    ---@param n integer
    ---@param given table<string, string>
    local function start(n, given)
      h.say("/review the uncommitted changes")
      h.wait_prompt("reader", n)
      local lines = { "git diff HEAD" }
      for _, name in ipairs(reviewers) do
        lines[#lines + 1] = string.format("Part %s: %s", name, given[name] or "none")
      end
      h.done("reader", table.concat(lines, "\n") .. "\nVerdict: large")
      for _, name in ipairs(reviewers) do
        if given[name] then
          count[name] = (count[name] or 0) + 1
          local prompt = h.wait_prompt(name, count[name])
          has(prompt, "Your part of the change is: " .. given[name] .. "\n")
          has(prompt, "You are a copy of reader")
          assert_true(h.member(name).driver._sandbox == "read-only", name .. " sandbox")
        end
      end
      for _, name in ipairs(reviewers) do
        assert_true(#(h.prompts[name] or {}) == (count[name] or 0), name .. " runs only with a part")
      end
    end
    start(1, parts)
    h.done("correctness", "OFF BY ONE\nVerdict: findings")
    h.done("correctness2", "NOTHING\nVerdict: clean")
    h.done("security", "NOTHING\nVerdict: clean")
    assert_true(not h.prompts.verifier, "waits for all")
    h.finish.tests({ message = "mock disconnect" }, nil)
    local check = h.wait_prompt("verifier", 1)
    has(check, "You are a copy of reader")
    has(check, "OFF BY ONE")
    has(check, "No findings: correctness2, security.")
    has(check, "Not reviewed, since there is no answer: tests.")
    h.done("verifier", "CONFIRMED")
    assert_true(#h.g._tasks == 0, h.text())

    start(2, { correctness = "a.lua", tests = "a_spec.lua" })
    h.done("correctness", "NOTHING\nVerdict: clean")
    h.done("tests", "NOTHING\nVerdict: clean")
    h.has("No findings: correctness, tests.")
    h.has("Not reviewed, since reader found nothing for it in the change: security.")
    assert_true(#h.prompts.verifier == 1 and #h.g._tasks == 0, "nothing to check")

    -- Only tests have changed.
    start(3, { tests = "a_spec.lua" })
    h.done("tests", "NOTHING\nVerdict: clean")
    h.has("Not reviewed, since reader found nothing for it in the change: correctness, security.")
    assert_true(#h.prompts.reader == 3 and #h.prompts.verifier == 1 and #h.g._tasks == 0, "nothing to check")

    start(4, parts)
    for _, name in ipairs(reviewers) do
      h.finish[name]({ message = "mock disconnect" }, nil)
    end
    t.wait_for(function() return #h.g._tasks == 0 end, 1000, "all reviewers failed")
    local last_run = h.g:workflow_runs()[#h.g:workflow_runs()]
    local last_card = h.g.cards[last_run.id]
    local verifier = last_card and vim.iter(last_card.steps):find(function(step) return step.agent == "verifier" end)
    assert_true(verifier and verifier.task and verifier.task.detail == "Skipped: no reviewer gave an answer", vim.inspect(verifier))
    assert_true(#h.prompts.verifier == 1, "nobody to check")
  end)
end)

run_test("workflow: review goes on without parts if the reader fails or does not name them", function()
  with_workflows({}, function(h)
    for i = 1, 2 do
      h.say("/review the uncommitted changes")
      h.wait_prompt("reader", i)
      if i == 1 then
        h.finish.reader({ message = "mock disconnect" }, nil)
      else
        h.done("reader", "Verdict: large")
        has(h.wait_prompt("reader", 3), "does not have the form")
        h.done("reader", "Verdict: large")
      end
      for _, name in ipairs({ "correctness", "security", "tests" }) do
        has(h.wait_prompt(name, i), "The change was not divided.")
        h.done(name, "NOTHING\nVerdict: clean")
      end
      t.wait_for(function() return #h.g._tasks == 0 end, 1000, "the run is over")
      assert_true(not h.prompts.correctness2 and not h.prompts.verifier, "nobody else is needed")
      h.has("No findings: correctness, security, tests.")
    end
  end)
end)

run_test("workflow: env is for the agents of the workflow only, on top of that of their provider", function()
  local cfg = config.options.providers.mock_claude
  local saved = cfg.env
  cfg.env = { KEPT = "1", FORCE_PROMPT_CACHING_5M = "0" }
  local review = vim.tbl_extend("force", config.defaults.workflows.review, { env = { FORCE_PROMPT_CACHING_5M = "1" } })
  local ok, err = pcall(with_workflows, { review = review }, function(h)
    local function env_of(workflow)
      local key = h.g:_add_workflow_bot("run-" .. workflow, "reader", "mock_claude", nil, workflow)
      return assert(h.g:_resolve_member(key, "mock_claude")).env
    end
    local env = env_of("review")
    assert_true(env.KEPT == "1" and env.FORCE_PROMPT_CACHING_5M == "1", vim.inspect(env))
    assert_true(env_of("plan").FORCE_PROMPT_CACHING_5M == "0", "not for another workflow")
    assert_true(cfg.env.FORCE_PROMPT_CACHING_5M == "0", "the provider is unchanged")
    for _, bad in ipairs({ "x", { A = 1 }, { "x" } }) do
      config.options.workflows.review = vim.tbl_extend("force", review, { env = bad })
      local workflow, why = require("huddle.workflows").get("review")
      assert_true(not workflow and why:find("env", 1, true) ~= nil, tostring(why))
    end
  end)
  cfg.env = saved
  assert_true(ok, tostring(err))
end)

run_test("workflow: only the reviewer of the tests is told not to read the whole diff of its part", function()
  local review = require("huddle.checks").REVIEW
  local whole, names = "Read the diff of your part only", "First list only names"
  for _, name in ipairs({ "correctness", "security" }) do
    has(review[name], whole)
    assert_true(not review[name]:find(names, 1, true), name)
  end
  has(review.tests, names)
  assert_true(not review.tests:find(whole, 1, true), "contradicts the names")
end)

run_test("workflow: review reads the parts of a change also with markup around them", function()
  local survey = require("huddle.checks").survey
  local _, data = survey("- **Part correctness:** `a.lua`, b.lua (f, g)\n* Part correctness2: `none`\nPart security: None.\nPart tests: nonempty_spec.lua\n\nVerdict: large")
  assert_true(vim.deep_equal(data.parts, { correctness = "`a.lua`, b.lua (f, g)", tests = "nonempty_spec.lua" }), vim.inspect(data))
  assert_true(survey("Part correctness: none\nPart tests: a_spec.lua\nVerdict: large") == nil, "code without a reviewer")
  _, data = survey("Part correctness: none\nPart correctness2: none\nPart security: none\nPart tests: a_spec.lua\nVerdict: large")
  assert_true(data and vim.deep_equal(data.parts, { tests = "a_spec.lua" }), "only tests: " .. vim.inspect(data))
  assert_true(survey("Part correctness: none\nPart correctness2: none\nPart security: none\nPart tests: none\nVerdict: large") == nil, "nobody would review it")
  assert_true(survey("Part correctness:   \nPart tests: a_spec.lua\nVerdict: large") == nil, "blank assignment")
  assert_true(survey("no verdict") == nil and survey("fine\nVerdict: clean") ~= nil, "small changes")
end)

run_test("workflow: a security-only review still requires an explicit split of both code parts", function()
  local survey = require("huddle.checks").survey
  local security = "Part security: policy.txt\nVerdict: large"
  local none = "Part correctness: none\nPart correctness2: none\n"
  local _, data = survey(none .. security)
  assert_true(data and vim.deep_equal(data.parts, { security = "policy.txt" }))
  assert_true(survey("Part correctness2: none\n" .. security) == nil)
  assert_true(survey(none .. "Part correctness2: src.lua\n" .. security) == nil)
end)

run_test("workflow: findings omit empty notes and keep reviewers that answered without a split", function()
  local findings = require("huddle.checks").findings({ "correctness", "security" })
  local answers = { correctness = { text = "wrong result" }, security = { text = "unsafe" } }
  local report = findings({ answers = answers })
  assert_true(report == "Answer of correctness:\n\nwrong result\n\nAnswer of security:\n\nunsafe", report)
end)

local copying = {
  copies = {
    steps = {
      { agent = "reader", role = "reviewer", prompt = "READ {goal}" },
      { agent = "a", role = "reviewer", fork = "reader", after = "reader", tolerant = true, prompt = "A {goal}" },
      { agent = "b", role = "reviewer", fork = "reader", after = "reader", tolerant = true, prompt = "B {goal}" },
      { agent = "last", role = "reviewer", fork = "reader", after = { "reader", "a", "b" }, tolerant = true, prompt = "LAST {goal}" },
    },
  },
}

run_test("workflow: agents with fork start with copies of a session, and do not get again what is in it", function()
  with_workflows(copying, function(h)
    h.say("/copies x")
    has(h.wait_prompt("reader", 1), 'You are "reader" in the channel')
    h.done("reader", "READER ANSWER")
    local id = h.member("reader").session_id
    for _, name in ipairs({ "a", "b", "last" }) do
      local prompt = h.wait_prompt(name, 1)
      has(prompt, string.format('You are now "%s", with a task of your own. You are a copy of reader', name))
      has(prompt, name:upper() .. " x")
      for _, part in ipairs({ "READER ANSWER", "READ x", "in the channel \"" }) do
        assert_true(not prompt:find(part, 1, true), name .. " has it already: " .. part .. "\n" .. prompt)
      end
      local member = h.member(name)
      assert_true(member.resume_id == id and member.fork_at and member.session_id == id .. "-copy-t0", vim.inspect({ member.resume_id, member.session_id }))
      if name ~= "a" then
        h.done(name, name:upper() .. " DONE")
      end
      if name == "b" then
        h.done("a", "A DONE")
      end
    end
    has(h.prompts.last[1], "A DONE")
    has(h.prompts.last[1], "B DONE")
    assert_true(h.member("reader").session_id == id, "the source keeps its session")
    finished(h, "copies", 4, 4)
  end)
end)

run_test("workflow: a fork without a session that fits starts with a new one, which gets the answer", function()
  local function is_new(h, name, answer)
    local prompt = h.wait_prompt(name, 1)
    has(prompt, string.format('You are "%s" in the channel', name))
    assert_true(not prompt:find("You are a copy of", 1, true), prompt)
    assert_true((prompt:find("READER ANSWER", 1, true) ~= nil) == answer, prompt)
  end
  local other = vim.deepcopy(copying)
  other.copies.agents = { a = { model = "small" } }
  with_workflows(other, function(h)
    h.say("/copies mock_claude:b x")
    h.wait_prompt("reader", 1)
    h.done("reader", "READER ANSWER")
    is_new(h, "a", true) -- another model
    is_new(h, "b", true) -- another provider
    assert_true(not h.member("a").resume_id and not h.member("b").resume_id, "new sessions")
    h.g:cancel()
    vim.wait(30)
  end)
  other.copies.agents = { a = { provider = "mock_codex", role = "developer" }, b = { effort = "low" } }
  with_workflows(other, function(h)
    h.say("/copies x")
    h.wait_prompt("reader", 1)
    h.done("reader", "READER ANSWER")
    is_new(h, "a", true) -- another role
    is_new(h, "b", true) -- another effort
    assert_true(h.member("a").provider_name == h.member("reader").provider_name, "the same provider")
    assert_true(not h.member("a").resume_id and not h.member("b").resume_id, "new sessions")
    h.g:cancel()
    vim.wait(30)
  end)
  with_workflows(copying, function(h)
    h.say("/copies x")
    h.wait_prompt("reader", 1)
    h.finish.reader({ message = "mock disconnect" }, nil)
    is_new(h, "a", false)
    is_new(h, "b", false)
    h.g:cancel()
    vim.wait(30)
  end)
  -- A custom command of claude cannot copy its session.
  with_workflows(copying, function(h)
    h.say("/copies mock_claude:reader mock_claude:a x")
    h.wait_prompt("reader", 1)
    h.member("reader"):_on_event({ type = "session", session_id = "cl-1" })
    h.done("reader", "READER ANSWER")
    is_new(h, "a", true)
    h.g:cancel()
    vim.wait(30)
  end)
  -- The CLI refuses. The mock of agy does not list the session.
  with_workflows(copying, function(h)
    h.say("/copies mock_agy:reader mock_agy:a x")
    h.wait_prompt("reader", 1)
    h.done("reader", "READER ANSWER")
    is_new(h, "a", true)
    h.g:cancel()
    vim.wait(30)
  end)
end)

run_test("workflow: fork reuses the session when explicit model or effort matches inherited defaults", function()
  local same_cfg = vim.deepcopy(copying)
  same_cfg.copies.agents = {
    a = { model = "gpt-5" },
    b = { effort = "high" },
  }
  with_workflows(same_cfg, function(h)
    local saved_model = config.options.providers.mock_codex.model
    local saved_effort = config.options.roles.reviewer.effort
    config.options.providers.mock_codex.model = "gpt-5"
    config.options.roles.reviewer.effort = "high"
    local ok, err = pcall(function()
      h.say("/copies x")
      h.wait_prompt("reader", 1)
      h.done("reader", "READER ANSWER")
      local id = h.member("reader").session_id
      for _, name in ipairs({ "a", "b" }) do
        local prompt = h.wait_prompt(name, 1)
        has(prompt, string.format('You are now "%s", with a task of your own. You are a copy of reader', name))
        local member = h.member(name)
        assert_true(member.resume_id == id and member.fork_at and member.session_id == id .. "-copy-t0", name .. ": " .. vim.inspect({ member.resume_id, member.session_id }))
      end
      h.g:cancel()
      vim.wait(30)
    end)
    config.options.providers.mock_codex.model = saved_model
    config.options.roles.reviewer.effort = saved_effort
    assert_true(ok, tostring(err))
  end)
end)

run_test("workflow: recalling what the source of a fork has read ends the copies too", function()
  with_workflows(copying, function(h)
    h.say("SECRET note")
    h.say("/copies x")
    has(h.wait_prompt("reader", 1), "SECRET note")
    h.done("reader", "READER ANSWER")
    assert_true(not h.wait_prompt("a", 1):find("SECRET", 1, true), "it is in the copy already")
    h.wait_prompt("b", 1)
    h.done("a", "A DONE")
    local key = h.member("a").group_key
    assert_true(h.g._session_ids[key] or h.member("a").session_id, "has a session")
    assert_true(h.g:recall({ h.g.messages[1] }))
    assert_true(h.g._read[key] == 0 and not h.g._session_ids[key], "the copy is not used again")
    h.done("b", "B DONE")
    -- Its source is reset too, so there is nothing left to copy.
    local prompt = h.wait_prompt("last", 1)
    has(prompt, 'You are "last" in the channel')
    assert_true(not prompt:find("SECRET", 1, true), prompt)
    h.done("last", "OK")
  end)
end)

run_test("workflow: a fork that has not started yet copies the session also after a restart", function()
  with_workflows(copying, function(h)
    h.say("/copies x")
    h.wait_prompt("reader", 1)
    h.done("reader", "READER ANSWER")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.done("a", "A DONE")
    local id = h.member("reader").session_id
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(50)
    h.prompts = {}
    h.open()
    h.say("/retry")
    has(h.wait_prompt("b", 1), "B x")
    h.done("b", "B DONE")
    has(h.wait_prompt("last", 1), "You are a copy of reader")
    assert_true(h.member("last").resume_id == id and h.member("last").session_id == id .. "-copy-t0", "a copy of the same session")
    h.done("last", "OK")
  end)
end)

run_test("workflow: a fork is refused where it cannot work", function()
  with_workflows({
    order = { steps = { { agent = "a", prompt = "x" }, { agent = "b", fork = "a", prompt = "x" } } },
    twice = { steps = { { agent = "a", prompt = "x" }, { agent = "b", prompt = "x" }, { agent = "a", fork = "b", after = "b", prompt = "x" } } },
    agents = { agents = { a = { fork = "b" } }, steps = { { agent = "a", prompt = "x" } } },
  }, function(h)
    refused(h, "/order x", "has a fork of a, which is not in its after")
    refused(h, "/twice x", "which only its first step can have")
    refused(h, "/agents x", "cannot set fork for agent a")
  end)
end)

run_test("workflow: summaries, completion, goal dialog, and health check", function()
  with_workflows({}, function(h)
    assert_true(vim.deep_equal(workflows.names(), { "bugfix", "deepresearch", "design", "feature", "goalcheck", "plan", "review" }), vim.inspect(workflows.names()))
    assert_true(
      workflows.summary("design") == "designer → critic after designer if designer says ready → designer after critic if critic says changes",
      workflows.summary("design")
    )

    local got
    require("huddle.completion").get_completions(h.g, "/de", 0, 3, function(res) got = res end)
    assert_true(got ~= nil, "completion response")
    local items = {}
    for _, item in ipairs(got.items) do
      items[item.label] = item
    end
    for _, name in ipairs({ "deepresearch", "design" }) do
      local item = items["/" .. name]
      assert_true(item ~= nil, "missing completion item: " .. name)
      assert_true(item.textEdit.newText == "/" .. name .. " ", name .. " newText")
      has(item.documentation.value, workflows.get(name).description)
      has(item.documentation.value, workflows.summary(name))
    end

    require("huddle.completion").get_completions(h.g, "/st", 0, 3, function(res) got = res end)
    local stats_item = vim.iter(got.items):find(function(item) return item.label == "/stats" end)
    assert_true(stats_item ~= nil and stats_item.textEdit.newText == "/stats" and stats_item.labelDetails == nil, "stats takes no argument")
    require("huddle.completion").get_completions(h.g, "/stats de", 0, 9, function(res) got = res end)
    assert_true(#got.items == 0, "no workflow argument completion for /stats")
    local help = table.concat(require("huddle.channel_commands").help_lines(), "\n")
    assert_true(help:find("/stats ", 1, true) ~= nil and not help:find("/stats [workflow]", 1, true), "help lists /stats without workflow argument")

    -- Without a goal, the command asks for it, and keeps the providers that were chosen.
    t.with_stubs(vim.ui, {
      input = function(_, cb) cb("a chair") end,
    }, function()
      h.say("/design mock_agy:designer")
      has(h.wait_prompt("designer", 1), "a chair")
    end)
    assert_true(h.running("designer").provider == "mock_agy", "chosen provider")
    h.has("## You\n/design mock_agy:designer a chair")
    h.g:cancel()
    h.finish.designer(nil, { stop_reason = "cancelled" })

    -- A command takes providers too, before or after its options.
    h.say("/review mock_agy:reader scope:branch races")
    has(h.wait_prompt("reader", 1), "All changes since the merge base with the main branch\nraces")
    assert_true(h.running("reader").provider == "mock_agy", "chosen provider of a command")
    h.has("## You\n/review mock_agy:reader scope:branch races")
    h.g:cancel()
    h.finish.reader(nil, { stop_reason = "cancelled" })

    local health_errors = {}
    t.with_stubs(vim.health, {
      start = function() end,
      ok = function() end,
      info = function() end,
      warn = function() end,
      error = function(msg) table.insert(health_errors, msg) end,
    }, require("huddle.health").check)
    assert_true(#health_errors == 0, "default roles/workflows health errors: " .. vim.inspect(health_errors))
  end)
end)

run_test("workflow: keeps URL goals, enforces read-only roles, retries, re-runs, and overrides providers", function()
  local checked = {
    steps = {
      { agent = "researcher", role = "researcher", prompt = "Research: {goal}" },
      { agent = "factchecker", role = "researcher", fresh = true, after = "researcher", prompt = "Check: {goal}" },
      { agent = "researcher", after = "factchecker", prompt = "Write the report" },
    },
  }
  with_workflows({ checked = checked }, function(h)
    local goal = "https://example.com/study verify the 50% claim"
    h.say("/checked " .. goal)
    local p1 = h.wait_prompt("researcher", 1)
    has(p1, goal)
    has(p1, 'Your role in this channel is "researcher".\nYou have read-only access')
    assert_true(h.member("researcher").driver._sandbox == "read-only", "researcher codex sandbox")

    h.done("researcher", "CLAIM FROM STUDY")
    local fc1 = h.wait_prompt("factchecker", 1)
    has(fc1, goal)
    has(fc1, "CLAIM FROM STUDY")
    has(fc1, 'Your role in this channel is "researcher".\nYou have read-only access')
    assert_true(h.member("factchecker").driver._sandbox == "read-only", "factchecker codex sandbox")

    -- Cancelling factchecker blocks the final report until factchecker is retried.
    h.say("/cancel factchecker")
    h.finish.factchecker(nil, { stop_reason = "cancelled" })
    t.wait_for(function() return not h.running("factchecker") end, 1000, "factchecker cancelled")
    assert_true(#h.prompts.researcher == 1, "final report waits for factchecker")

    h.say("/retry factchecker")
    local fc2 = h.wait_prompt("factchecker", 2)
    has(fc2, "CLAIM FROM STUDY")
    h.done("factchecker", "ACTUALLY 42% PER APPENDIX")

    local p2 = h.wait_prompt("researcher", 2)
    has(p2, "ACTUALLY 42% PER APPENDIX")
    has(p2, 'Your role in this channel is "researcher".\nYou have read-only access')
    h.done("researcher", "FINAL CITED REPORT")
    assert_true(#h.g._tasks == 0 and vim.tbl_isempty(h.g.topics), "finished with no channel bots")

    -- Re-running creates no channel bots and allows overriding providers directly.
    h.say("/checked mock_agy:researcher mock_claude:factchecker compare APIs")
    has(h.wait_prompt("researcher", 3), "compare APIs")
    assert_true(h.running("researcher").provider == "mock_agy", "overridden researcher provider")
    h.done("researcher", "API NOTES")
    h.wait_prompt("factchecker", 3)
    assert_true(h.running("factchecker").provider == "mock_claude", "overridden factchecker provider")
    has(table.concat(h.member("factchecker").driver._transport._opts.cmd, " "), "--permission-mode manual")
    assert_true(vim.tbl_isempty(h.g.topics), "still no channel bots")
    h.g:cancel()
    vim.wait(50)
  end)
end)

run_test("workflow: design uses default designer and read-only critic, passes edited files, retries failures, and re-runs", function()
  with_workflows({}, function(h)
    local goal = "设计一个 SaaS 产品的登录页面，100% 响应式"
    h.say("/design " .. goal)
    local d1 = h.wait_prompt("designer", 1)
    has(d1, goal)
    assert_true(d1:find("Your role in this channel", 1, true) == nil, "designer has no role header")
    assert_true(d1:find("read-only access", 1, true) == nil, "designer is not read-only")
    assert_true(vim.tbl_isempty(h.g.topics), "no channel bots")
    assert_true(bot_of(h, "designer").provider == "mock_claude", "designer uses default_provider")
    assert_true(not (bot_of(h, "designer").options or {}).role, "designer has no role")

    h.member("designer"):_append_block({
      id = "ch_ui",
      kind = "changes",
      files = { { path = "design/login.html", file = h.cwd .. "/design/login.html", items = {}, added = 40, removed = 0, note = "written" } },
    })
    h.done("designer", "CREATED LOGIN PAGE")

    local c1 = h.wait_prompt("critic", 1)
    has(c1, goal)
    has(c1, "CREATED LOGIN PAGE")
    has(c1, "design/login.html")
    has(c1, 'Your role in this channel is "critic".\nYou have read-only access')
    has(c1, "Inspect the design files or previews without changing them.")
    assert_true(bot_of(h, "critic").provider == "mock_codex" and bot_of(h, "critic").options.role == "critic", "critic uses review_provider and critic role")
    assert_true(h.member("critic").driver._sandbox == "read-only", "critic codex sandbox")

    -- Failing critic drops the revision step; /retry reruns critic then delivers feedback to designer.
    h.finish.critic({ message = "preview crash" }, nil)
    t.wait_for(function() return #h.g:retryable() == 2 end, 1000, "critic and revision retryable")
    assert_true(#h.prompts.designer == 1, "revision did not run after critic failure")

    h.say("/retry")
    has(h.wait_prompt("critic", 2), "CREATED LOGIN PAGE")
    h.done("critic", "INCREASE BUTTON CONTRAST")

    local d2 = h.wait_prompt("designer", 2)
    has(d2, "INCREASE BUTTON CONTRAST")
    h.done("designer", "UPDATED LOGIN PAGE")
    assert_true(#h.g._tasks == 0, "design finished")

    -- Re-running creates no channel bots.
    h.say("/design 制作一张产品宣传海报")
    has(h.wait_prompt("designer", 3), "制作一张产品宣传海报")
    assert_true(vim.tbl_isempty(h.g.topics), "no channel bots on design re-run")
    h.g:cancel()
    vim.wait(50)
  end)
end)

run_test("workflow: design read-only fallback, the provider of a workflow, disabling, and isolation from channel bots", function()
  local providers = require("huddle.providers")
  with_workflows({}, function(h)
    local function pick(wf, opts, avail)
      local result, err
      t.with_stubs(config.options, opts, function()
        t.with_stubs(providers, {
          resolve = function(name)
            return avail[name] and { cmd = { "true" } } or nil, "missing " .. name
          end,
        }, function()
          result, err = workflows.steps(h.g, wf, "do x")
        end)
      end)
      return result, err
    end

    -- Fallback prefers codex sandbox over agy for read-only roles, while designer keeps default_provider.
    local dg, err = pick("design", { default_provider = "mock_agy", review_provider = "mock_claude" }, { mock_agy = true, mock_codex = true })
    assert_true(dg ~= nil, tostring(err))
    assert_true(dg[1].provider == "mock_agy" and dg[1].agent == "designer", vim.inspect(dg[1]))
    assert_true(dg[2].provider == "mock_codex" and dg[2].options.role == "critic", vim.inspect(dg[2]))

    -- Without codex, read-only roles prefer claude over agy.
    dg, err = pick("design", { default_provider = "mock_agy", review_provider = false }, { mock_agy = true, mock_claude = true })
    assert_true(dg ~= nil, tostring(err))
    assert_true(dg[1].provider == "mock_agy" and dg[2].provider == "mock_claude" and dg[2].options.role == "critic", vim.inspect(dg))

    -- The provider of a workflow is for all its steps and comes before review_provider, but another one can stand in for it.
    assert_true(config.defaults.workflows.deepresearch.provider == "agy", "deepresearch runs on agy")
    local all = { mock_agy = true, mock_claude = true, mock_codex = true }
    for wanted, avail in pairs({ mock_agy = all, mock_codex = { mock_claude = true, mock_codex = true } }) do
      local dr
      dr, err = pick("deepresearch", { default_provider = "mock_claude", review_provider = "mock_codex" }, avail)
      assert_true(dr ~= nil and #dr == 8, tostring(err))
      for _, step in ipairs(dr) do
        assert_true(step.provider == wanted, vim.inspect(step))
      end
    end
    t.with_stubs(config.options.workflows.deepresearch, { provider = "nope" }, function()
      refused(h, "/deepresearch q", "has the unknown provider nope")
    end)

    -- Disabling a role refuses only the workflow that depends on it.
    t.with_stubs(config.options.roles, { researcher = false }, function()
      refused(h, "/deepresearch q", "there is no role researcher")
      assert_true(workflows.get("design") ~= nil, "design unaffected by disabled researcher role")
    end)
    t.with_stubs(config.options.roles, { critic = false }, function()
      refused(h, "/design b", "there is no role critic")
      assert_true(workflows.get("deepresearch") ~= nil, "deepresearch unaffected by disabled critic role")
    end)

    -- Existing channel bots with the same names and different roles/providers never block workflows.
    h.say("/add mock_codex:planner")
    h.say("/add mock_claude:designer role:critic")
    h.say("/add mock_codex:critic")
    h.say("/deepresearch q1")
    h.wait_prompt("planner", 1)
    h.say("/design d1")
    h.wait_prompt("designer", 1)
    assert_true(vim.tbl_count(h.g.topics) == 3, "only the 3 channel bots exist in topics")

    h.g:cancel()
    vim.wait(50)
  end)

  with_workflows({ deepresearch = false }, function(h)
    refused(h, "/deepresearch q", "unknown command /deepresearch")
    assert_true(not vim.tbl_contains(workflows.names(), "deepresearch") and workflows.get("design") ~= nil, "only deepresearch disabled")
  end)

  with_workflows({ design = false }, function(h)
    refused(h, "/design b", "unknown command /design")
    assert_true(not vim.tbl_contains(workflows.names(), "design") and workflows.get("deepresearch") ~= nil, "only design disabled")
  end)
end)

run_test("workflow: internal bots stay out of channel roster, winbar, after:, /remove, /clear, and same-named channel bots", function()
  with_workflows({}, function(h)
    -- Add a real channel bot named `dev` (on mock_codex, no role) and `helper`.
    h.say("/add mock_codex:dev,mock_agy:helper")
    assert_true(vim.tbl_count(h.g.topics) == 2, "2 channel bots")

    -- Start feature workflow (internal `dev` on mock_claude with role developer, internal `reviewer` on mock_codex with role reviewer).
    h.say("/feature build parser")
    h.wait_prompt("dev", 1)
    local wf_dev_key = next(h.g._running)
    assert_true(wf_dev_key ~= "dev" and wf_dev_key:find(":dev$", 1, false) ~= nil, "internal key: " .. tostring(wf_dev_key))
    assert_true(h.g._running[wf_dev_key].provider == "mock_claude", "internal dev uses workflow provider")

    -- Channel roster, winbar agents, agent_list, and @ completion show ONLY channel bots.
    assert_true(vim.tbl_count(h.g.topics) == 2 and h.g.topics.reviewer == nil, "no reviewer in channel topics")
    local info = h.g:channel_info()
    assert_true(#info.agents == 2, "winbar shows only the 2 channel bots")
    assert_true(info.agents[1].name == "dev" and info.agents[1].status == "stopped", "winbar dev status must not reflect queued workflow dev: " .. vim.inspect(info.agents))
    assert_true(info.running == 1, "winbar running count includes workflow task")
    assert_true(h.g:agent_list()[1].status == "idle, no answer yet", "channel bot dev stays idle while internal dev runs")

    -- `after:` does not wait for the internal bot of that name either.
    local messages, tasks = #h.g.messages, #h.g._tasks
    h.notes = {}
    h.say("@helper after:dev sum up")
    h.noted("dev has no unfinished task")
    assert_true(#h.g.messages == messages and #h.g._tasks == tasks, "nothing is sent")
    h.v:clear_prompt()

    -- A mention calls the channel bot, not the internal one of the same name.
    h.say("@dev @helper say hi")
    t.wait_for(function() return #(h.prompts_by_key.dev or {}) == 1 and #(h.prompts_by_key.helper or {}) == 1 end, 1000, "only channel bots")
    assert_true(not h.prompts.reviewer, "the workflow reviewer is not called")
    local own_msgs = h.prompts_by_key.dev[1]:match("Your task, and the messages that belong to it:(.-)Other tasks right now") or h.prompts_by_key.dev[1]
    assert_true(not own_msgs:find("build parser", 1, true), "channel dev does not receive workflow prompt as its own:\n" .. own_msgs)

    -- `/remove dev` removes ONLY the channel bot `dev`, leaving the running workflow internal `dev` alive!
    h.say("/remove dev")
    assert_true(h.g.topics.dev == nil and h.g._running[wf_dev_key] ~= nil, "channel dev removed, workflow dev untouched")

    -- Finish helper and workflow.
    h.g.members.helper:_on_event({ type = "assistant_delta", text = "HI" })
    h.finish_by_key.helper(nil, { stop_reason = "end_turn" })
    vim.wait(30)
    h.g.members[wf_dev_key]:_on_event({ type = "assistant_delta", text = "DONE\nVerdict: changed" })
    h.finish_by_key[wf_dev_key](nil, { stop_reason = "end_turn" })
    vim.wait(30)
    has(h.wait_prompt("reviewer", 1), "DONE")
    h.done("reviewer", "LGTM\nVerdict: ok")
    finished(h, "feature", 2, 3)

    -- Idle workflow CLI processes are stopped once the run finishes; /tasks only lists remaining channel bot `helper`.
    assert_true(h.g.members[wf_dev_key].state == "stopped", "workflow dev CLI stopped after run")
    local tasks = h.g:task_list()
    assert_true(#tasks == 1 and tasks[1].name == "helper" and tasks[1].status == "idle", vim.inspect(tasks))

    -- `/reply #rN` on a workflow answer refuses without mentioning a channel bot, and works when mentioning `@helper`.
    local wf_answer = h.g.messages[#h.g.messages]
    assert_true(wf_answer.from == "feature" and wf_answer.id ~= nil, "workflow answer")
    refused(h, "/reply #r" .. wf_answer.id .. " explain", "is the result of the workflow feature")
    h.say("/reply #r" .. wf_answer.id .. " @helper summarize this")
    t.wait_for(function() return #(h.prompts.helper or {}) == 2 end, 1000, "reply routed to channel bot")
    has(h.prompts.helper[2], "DONE\nVerdict: changed")
    has(h.prompts.helper[2], 'workflow_steps="dev: changed, reviewer: ok, dev: skipped"')
    h.done("helper", "SUM")

    -- Reopening after restart STILL does not add workflow bots to channel topics.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.prompts, h.finish, h.prompts_by_key, h.finish_by_key = {}, {}, {}, {}
    h.open()
    assert_true(vim.tbl_count(h.g.topics) == 1 and h.g.topics.helper ~= nil, "only helper in topics after restart")
    assert_true(h.g.topics.dev == nil and h.g.topics.reviewer == nil, "no workflow bots leaked after restart")
    refused(h, "/reply #r" .. wf_answer.id .. " again", "is the result of the workflow feature")

    -- Adding a channel bot with the same name after a workflow does not inherit workflow messages or answers.
    h.say("/add mock_codex:dev check status")
    t.wait_for(function() return #(h.prompts_by_key.dev or {}) == 1 end, 1000, "fresh channel dev")
    assert_true(not h.prompts_by_key.dev[1]:find("build parser", 1, true) and not h.prompts_by_key.dev[1]:find("DONE", 1, true), "channel dev does not inherit workflow history")
    h.g.members.dev:_on_event({ type = "assistant_delta", text = "STATUS OK" })
    h.finish_by_key.dev(nil, { stop_reason = "end_turn" })
    vim.wait(30)
    h.say("/remove dev")

    -- `/clear` keeps only channel bot `helper`, never workflow bots.
    h.v:clear()
    h.g = h.v.session
    assert_true(vim.tbl_count(h.g.topics) == 1 and h.g.topics.helper ~= nil, "only helper kept after /clear")
  end)
end)

run_test("workflow: waiting step can be edited and workflow bot log refuses direct prompts", function()
  with_workflows({}, function(h)
    h.say("/feature add flag")
    h.wait_prompt("dev", 1)
    -- Step 2 (reviewer) is queued and editable without needing /add or @mentions.
    local review_msg = h.g.messages[2]
    assert_true(h.g:begin_edit(review_msg), "queued workflow step is editable")
    local ok, err = h.g:edit_message(review_msg, "Custom review instructions for add flag")
    assert_true(ok, tostring(err))
    assert_true(h.g.topics.reviewer == nil, "editing workflow step creates no channel bot")

    -- Opening the log of an internal workflow bot works, but refuses direct prompts and /clear.
    local dev_task = h.running("dev")
    h.v:open_log(dev_task)
    local log_view = require("huddle.view").get(vim.api.nvim_get_current_buf())
    assert_true(log_view ~= nil and log_view.session.workflow_bot == true, "opened internal bot log")
    h.notes = {}
    log_view:append_prompt_text("hello")
    log_view:submit()
    h.noted("internal workflow agent")
    log_view:clear_prompt()
    h.notes = {}
    log_view:append_prompt_text("/clear")
    log_view:submit()
    h.noted("internal workflow agent")
    h.v:show()

    h.done("dev", "PATCH\nVerdict: changed")
    has(h.wait_prompt("reviewer", 1), "Custom review instructions for add flag")
    h.done("reviewer", "OK\nVerdict: ok")
    assert_true(#h.g._tasks == 0 and vim.tbl_isempty(h.g.topics), "finished cleanly")
  end)
end)

run_test("workflow: recalling a note resets internal workflow sessions across a restart without leaking internal keys", function()
  with_workflows({}, function(h)
    h.say("SECRET_NOTE")
    local note = h.g.messages[1]
    h.say("/feature build parser")
    has(h.wait_prompt("dev", 1), "SECRET_NOTE")
    h.member("dev"):_on_event({ type = "session", session_id = "s-wf-dev" })
    h.done("dev", "PATCH\nVerdict: changed")
    h.wait_prompt("reviewer", 1)

    -- Recall the note while reviewer is running, before dev step 3 runs.
    assert_true(h.g:recall({ note }), "recalled note")
    h.lacks("New sessions without the recalled messages")

    -- Reopen after restart and resume with /retry.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.prompts, h.finish, h.members, h.prompts_by_key, h.finish_by_key = {}, {}, {}, {}, {}
    h.open()
    h.lacks("New sessions without the recalled messages")
    h.say("/retry")
    local rev_prompt = h.wait_prompt("reviewer", 1)
    assert_true(not rev_prompt:find("SECRET_NOTE", 1, true), "recalled note gone from reviewer:\n" .. rev_prompt)
    h.done("reviewer", "FIX BUG\nVerdict: changes")
    local dev_fix = h.wait_prompt("dev", 1)
    assert_true(h.member("dev").resume_id == nil, "step 3 dev must not resume session that read recalled note")
    assert_true(not dev_fix:find("SECRET_NOTE", 1, true), "recalled note gone from step 3 dev:\n" .. dev_fix)
    has(dev_fix, "FIX BUG")
    h.done("dev", "FIXED")
    assert_true(#h.g._tasks == 0 and vim.tbl_isempty(h.g.topics), "finished with no channel bots")
  end)
end)

run_test("workflow: setup() customizes built-in workflows via agents, custom workflows, and role provider", function()
  local saved_opts = config.options
  local providers_cfg = vim.deepcopy(saved_opts.providers)
  config.setup({
    default_provider = "mock_claude",
    review_provider = "mock_codex",
    providers = providers_cfg,
    roles = {
      architect = {
        provider = "mock_agy",
        permission = "read-only",
        effort = "high",
        instructions = "Design first and list trade-offs.",
      },
      strict_reviewer = {
        provider = "mock_claude",
        permission = "read-only",
        instructions = "Check edge cases.",
      },
      developer = {
        provider = "mock_codex",
        effort = "medium",
      },
    },
    workflows = {
      -- Customize built-in feature agents without copying steps.
      feature = {
        agents = {
          dev = { model = "gpt-5", effort = "high" },
          reviewer = { role = "strict_reviewer", model = "opus" },
        },
      },
      -- Clear deepresearch default provider and override one agent.
      deepresearch = {
        provider = false,
        agents = {
          planner = { provider = "mock_claude", model = "sonnet" },
        },
      },
      -- Custom workflow using agents table and custom role with role.provider.
      rfc = {
        description = "Architect then implement",
        agents = {
          arch = { role = "architect" },
          dev = { role = "developer" },
        },
        steps = {
          { agent = "arch", prompt = "Design: {goal}" },
          { agent = "dev", after = "arch", prompt = "Build: {goal}" },
        },
      },
    },
  })
  local ok, err = pcall(t.with_group, function(h)
    -- 1. Built-in feature keeps its steps while applying agents overrides + role.provider.
    h.say("/feature add config")
    local dev_p = h.wait_prompt("dev", 1)
    has(dev_p, "add config")
    has(dev_p, 'Your role in this channel is "developer".')
    assert_true(bot_of(h, "dev").provider == "mock_codex", "developer role.provider used")
    assert_true(bot_of(h, "dev").options.model == "gpt-5" and bot_of(h, "dev").options.effort == "high", vim.inspect(bot_of(h, "dev").options))
    h.done("dev", "IMPLEMENTED\nVerdict: changed")

    local rev_p = h.wait_prompt("reviewer", 1)
    has(rev_p, 'Your role in this channel is "strict_reviewer".\nYou have read-only access')
    has(rev_p, "Check edge cases.")
    assert_true(bot_of(h, "reviewer").provider == "mock_claude", "strict_reviewer role.provider used")
    assert_true(bot_of(h, "reviewer").options.model == "opus", vim.inspect(bot_of(h, "reviewer").options))
    has(table.concat(h.member("reviewer").driver._transport._opts.cmd, " "), "--model opus")
    h.done("reviewer", "LGTM\nVerdict: ok")
    assert_true(#h.g._tasks == 0, "feature done")

    -- 2. Custom workflow rfc resolves providers from role.provider and lets per-run override win.
    h.say("/rfc caching layer")
    local arch_p = h.wait_prompt("arch", 1)
    has(arch_p, "Design: caching layer")
    has(arch_p, 'Your role in this channel is "architect".\nYou have read-only access')
    has(arch_p, "Design first and list trade-offs.")
    assert_true(bot_of(h, "arch").provider == "mock_agy", "architect role.provider")
    h.done("arch", "RFC PLAN")
    local build_p = h.wait_prompt("dev", 2)
    has(build_p, "RFC PLAN")
    assert_true(bot_of(h, "dev").provider == "mock_codex", "dev role.provider")
    h.done("dev", "BUILT")

    -- Per-run override beats workflow.agents and role.provider.
    h.say("/rfc mock_claude:arch mock_agy:dev rate limiter")
    h.wait_prompt("arch", 2)
    assert_true(h.running("arch").provider == "mock_claude", "per-run override arch")
    h.done("arch", "PLAN 2")
    h.wait_prompt("dev", 3)
    assert_true(h.running("dev").provider == "mock_agy", "per-run override dev")
    h.done("dev", "BUILT 2")

    -- 3. deepresearch with provider = false uses agents.planner override and review_provider for others.
    local dr_steps, dr_err = workflows.steps(h.g, "deepresearch", "compare X and Y")
    assert_true(dr_steps ~= nil, tostring(dr_err))
    assert_true(dr_steps[1].agent == "planner" and dr_steps[1].provider == "mock_claude" and dr_steps[1].options.model == "sonnet", vim.inspect(dr_steps[1]))
    assert_true(dr_steps[2].agent == "research1" and dr_steps[2].provider == "mock_codex", vim.inspect(dr_steps[2]))

    -- 4. Clearing a built-in step role with agents.<agent>.role = false works even if that role is disabled.
    t.with_stubs(config.options.roles, { developer = false }, function()
      t.with_stubs(config.options.workflows.feature, { agents = { dev = { role = false }, reviewer = { role = "strict_reviewer" } } }, function()
        local steps, s_err = workflows.steps(h.g, "feature", "no role")
        assert_true(steps ~= nil, tostring(s_err))
        assert_true(steps[1].options == nil and steps[1].provider == "mock_claude", vim.inspect(steps[1]))
      end)
    end)

    -- 5. Replacing steps of a built-in workflow in setup() does not inherit stale agents.
    local replaced = config.setup({
      default_provider = "mock_claude",
      review_provider = "mock_codex",
      providers = providers_cfg,
      workflows = {
        feature = {
          steps = { { agent = "solo", prompt = "Just do: {goal}" } },
        },
      },
    })
    assert_true(replaced.workflows.feature.agents == nil and #replaced.workflows.feature.steps == 1, "clean steps replacement")
    local solo_steps, solo_err = workflows.steps(h.g, "feature", "quick")
    assert_true(solo_steps ~= nil and #solo_steps == 1 and solo_steps[1].agent == "solo", tostring(solo_err))
  end)
  config.options = saved_opts
  assert_true(ok, tostring(err))
end)

run_test("workflow: validates agents table, role.model fallback, and reports config errors in health check", function()
  local providers = require("huddle.providers")
  local one = { agent = "a", prompt = "{goal}" }
  with_workflows({
    bad_agents_type = { agents = "nope", steps = { one } },
    unknown_agent = { agents = { ghost = { provider = "mock_claude" } }, steps = { one } },
    bad_agent_entry = { agents = { a = "mock_claude" }, steps = { one } },
    bad_agent_provider = { agents = { a = { provider = "nope" } }, steps = { one } },
    bad_agent_role = { agents = { a = { role = "ghost" } }, steps = { one } },
    bad_agent_fresh = { agents = { a = { fresh = false } }, steps = { one } },
    role_model_wf = { steps = { { agent = "a", role = "pinned", prompt = "{goal}" } } },
    agent_model_wf = {
      agents = {
        dev = { provider = "mock_claude", role = "developer", model = "opus", effort = "high" },
        arch = { role = "pinned" },
      },
      steps = {
        { agent = "dev", prompt = "Dev: {goal}" },
        { agent = "arch", after = "dev", prompt = "Arch: {goal}" },
      },
    },
  }, function(h)
    refused(h, "/bad_agents_type x", "has agents that are not a table")
    refused(h, "/unknown_agent x", "configures unknown agent ghost")
    refused(h, "/bad_agent_entry x", "has invalid settings for agent a")
    refused(h, "/bad_agent_provider x", "has the unknown provider nope")
    refused(h, "/bad_agent_role x", "there is no role ghost")
    refused(h, "/bad_agent_fresh x", "cannot set fresh for agent a")

    -- role.provider + role.model takes precedence over workflow.provider (e.g. deepresearch's default provider).
    t.with_stubs(config.options.roles, {
      researcher = vim.tbl_extend("force", vim.deepcopy(config.options.roles.researcher), {
        provider = "mock_claude",
        model = "opus",
      }),
    }, function()
      local steps, err = workflows.steps(h.g, "deepresearch", "compare A and B")
      assert_true(steps ~= nil and #steps == 8, tostring(err))
      for _, step in ipairs(steps) do
        assert_true(step.provider == "mock_claude", vim.inspect(step))
      end
    end)

    -- Per-run provider override drops a model paired with another provider (both agent model and role model).
    t.with_stubs(config.options.roles, { pinned = { provider = "mock_claude", model = "opus", effort = "high" } }, function()
      local same_steps, same_err = workflows.steps(h.g, "agent_model_wf", "x", { dev = "mock_claude", arch = "mock_claude" })
      assert_true(same_steps ~= nil, tostring(same_err))
      assert_true(same_steps[1].provider == "mock_claude" and same_steps[1].options.model == "opus", vim.inspect(same_steps[1]))
      assert_true(same_steps[2].provider == "mock_claude" and same_steps[2].options.role == "pinned", vim.inspect(same_steps[2]))

      h.say("/agent_model_wf mock_codex:dev mock_codex:arch build it")
      h.wait_prompt("dev", 1)
      assert_true(bot_of(h, "dev").provider == "mock_codex", "dev overridden to mock_codex")
      assert_true(bot_of(h, "dev").options.model == nil and bot_of(h, "dev").options.effort == "high", vim.inspect(bot_of(h, "dev").options))
      assert_true(h.member("dev").driver._pcfg.model == nil, "agent model dropped on overridden provider")
      h.done("dev", "DEV_DONE")

      h.wait_prompt("arch", 1)
      assert_true(bot_of(h, "arch").provider == "mock_codex", "arch overridden to mock_codex")
      assert_true(h.member("arch").driver._pcfg.model == nil, "role.model dropped on overridden provider: " .. tostring(h.member("arch").driver._pcfg.model))
      assert_true(h.member("arch").driver._pcfg.effort == "high", "role.effort kept on overridden provider")
      h.done("arch", "ARCH_DONE")
    end)

    -- role.provider with role.model does not fall back to another provider if unavailable.
    t.with_stubs(config.options.roles, { pinned = { provider = "mock_claude", model = "opus" } }, function()
      t.with_stubs(providers, {
        resolve = function(name)
          return name == "mock_codex" and { cmd = { "true" } } or nil, "missing " .. name
        end,
      }, function()
        local steps, err = workflows.steps(h.g, "role_model_wf", "x")
        assert_true(steps == nil and err and err:find("no provider can be started", 1, true) ~= nil, tostring(err))
      end)
    end)

    -- role.provider without fixed model falls back to an available provider.
    t.with_stubs(config.options.roles, { pinned = { provider = "mock_claude", permission = "read-only" } }, function()
      t.with_stubs(providers, {
        resolve = function(name)
          return name == "mock_codex" and { cmd = { "true" } } or nil, "missing " .. name
        end,
      }, function()
        local steps, err = workflows.steps(h.g, "role_model_wf", "x")
        assert_true(steps ~= nil and steps[1].provider == "mock_codex", tostring(err))
      end)
    end)

    -- :checkhealth huddle reports invalid workflow.agents errors.
    local health_errors = {}
    t.with_stubs(vim.health, {
      start = function() end,
      ok = function() end,
      info = function() end,
      warn = function() end,
      error = function(msg) table.insert(health_errors, msg) end,
    }, require("huddle.health").check)
    local joined = table.concat(health_errors, "\n")
    has(joined, "configures unknown agent ghost")
    has(joined, "has invalid settings for agent a")
  end)
end)

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish, h.members, h.prompts_by_key, h.finish_by_key = {}, {}, {}, {}, {}
  h.open()
end

run_test("workflow: a failed run has one result, which a retry changes, also after a restart", function()
  with_workflows({}, function(h)
    h.say("/feature add --json")
    h.wait_prompt("dev", 1)
    h.done("dev", "DID IT\nVerdict: changed")
    h.wait_prompt("reviewer", 1)
    h.finish.reviewer({ message = "mock disconnect" }, nil)
    t.wait_for(function() return #summaries(h) == 1 end, 1000, "result of the failed run")
    local msg = summaries(h)[1]
    assert_true(msg.id == 1 and msg.outcome == "failed", vim.inspect(msg))
    has(msg.text, "The workflow feature failed.\n\n- reviewer: Failed: ")
    has(msg.text, "The last answer, from dev:\n\nDID IT")
    h.has("## Workflow Summary · #r1")
    assert_true(h.g:set_pinned({ msg }, true), "pinned")

    reopen(h)
    local text, steps = msg.text, msg.steps
    h.say("a note changes nothing")
    msg = summaries(h)[1]
    assert_true(msg.text == text and vim.deep_equal(msg.steps, steps), vim.inspect(msg))
    local task = vim.iter(vim.tbl_values(h.g.turn_of)):find(function(one) return one.summary_of ~= nil end)
    assert_true(h.g:can_retry(task), "the result can be retried")
    assert_true(h.g:retry_or_resume(task))
    h.wait_prompt("reviewer", 1)
    h.has("Goes on. This is the result from before")
    h.done("reviewer", "BUG\nVerdict: changes")
    h.wait_prompt("dev", 1)
    h.done("dev", "FIXED")
    finished(h, "feature", 3, 3)
    assert_true(msg.id == 1 and msg.text == "FIXED" and msg.outcome == nil and msg.pinned, vim.inspect(msg))
    h.lacks("Goes on.")
    assert_true(not h.g:can_retry(task), "nothing to retry")

    reopen(h)
    finished(h, "feature", 3, 3)
    assert_true(summaries(h)[1].text == "FIXED" and #h.g:pins() == 1, "the log has the new text")
    -- The next answer has the next id.
    h.say("/add mock_claude:a hello")
    h.wait_prompt("a", 1)
    h.done("a", "HI")
    assert_true(h.g.messages[#h.g.messages].id == 2, "#r2")
  end)
end)

run_test("workflow: a cancelled run has one result, and goes on with the same id", function()
  with_workflows({}, function(h)
    h.say("/feature x")
    h.wait_prompt("dev", 1)
    h.say("/cancel dev")
    h.finish.dev(nil, { stop_reason = "cancelled" })
    t.wait_for(function() return #summaries(h) == 1 end, 1000, "result of the cancelled run")
    local msg = summaries(h)[1]
    assert_true(msg.outcome == "cancelled" and vim.startswith(msg.text, "The workflow feature was cancelled."), msg.text)
    h.has("The workflow feature was cancelled.")
    h.say("/retry dev")
    h.wait_prompt("dev", 2)
    h.done("dev", "DONE\nVerdict: unchanged")
    finished(h, "feature", 1, 3)
    assert_true(summaries(h)[1] == msg and msg.id == 1 and msg.text == "DONE\nVerdict: unchanged", msg.text)

    -- Closing Neovim is no end of a run.
    h.say("/feature y")
    h.wait_prompt("dev", 3)
    reopen(h)
    assert_true(#summaries(h) == 1 and #h.g:paused_tasks() == 3, "paused")
    h.say("/cancel all")
    assert_true(#summaries(h) == 2 and summaries(h)[2].outcome == "cancelled", "given up")
  end)
end)

run_test("workflow: only the request and the result are found, offered and recalled", function()
  local search = require("huddle.search")
  with_workflows({}, function(h)
    local function find(text)
      return (search.run(h.cwd, assert(search.parse(text))))
    end
    h.say("/feature add PARSER")
    h.wait_prompt("dev", 1)
    h.done("dev", "PATCHED\nVerdict: changed")
    h.wait_prompt("reviewer", 1)
    h.done("reviewer", "NITPICK\nVerdict: ok")
    assert_true(#find("NITPICK") == 0 and #find("from:dev") == 0 and #find("Add or update tests") == 0, "steps are internal")
    local results = find("PATCHED")
    assert_true(#results == 1 and results[1].msg.id == 1 and #find("from:feature") == 1, vim.inspect(results))
    results = find("PARSER")
    assert_true(#results == 1, vim.inspect(results))
    has(results[1].label, "You · /feature add PARSER")
    local answers = h.g:answers(10)
    assert_true(#answers == 1 and answers[1].id == 1, vim.inspect(answers))
    assert_true(#h.g:recallable() == 2 and #h.g:pinnable(false) == 1, vim.inspect(h.g:recallable()))
    local last = require("huddle.channels").last_message(h.g:path())
    assert_true(last.id == 1, vim.inspect(last))

    -- The result stands for all answers, which would still have its text.
    h.say("/recall #r1")
    local function log()
      return table.concat(vim.fn.readfile(h.g:path()), "\n")
    end
    assert_true(not log():find("PATCHED", 1, true) and not log():find("NITPICK", 1, true) and log():find("PARSER", 1, true), log())
    assert_true(#h.g:answers(10) == 0, "no result")
    -- And the request for all messages.
    assert_true(h.g:recall({ h.g:recallable()[1].msg }))
    assert_true(not log():find("PARSER", 1, true), log())
    reopen(h)
    assert_true(#find("PARSER") == 0 and #h.g:recallable() == 0, h.text())
  end)
end)

run_test("workflow: recalling the request of a running workflow stops it without a result", function()
  with_workflows({}, function(h)
    h.say("/feature x")
    h.wait_prompt("dev", 1)
    assert_true(h.g:recall({ h.g.messages[1] }))
    h.finish.dev(nil, { stop_reason = "cancelled" })
    vim.wait(30)
    assert_true(#h.g._tasks == 0 and #summaries(h) == 0, h.text())
  end)
end)

run_test("workflow: the result comes from a marked step, one without verdicts, or an agent that sums up", function()
  local v = { ok = "fine", bad = "not fine" }
  with_workflows({
    marked = { steps = { { agent = "a", prompt = "{goal}", result = true }, { agent = "b", after = "a", prompt = "b" } } },
    gate = { steps = { { agent = "a", prompt = "{goal}" }, { agent = "b", after = "a", prompt = "b", verdicts = v } } },
    summed = {
      steps = {
        { agent = "a", prompt = "{goal}" },
        { agent = "b", prompt = "b" },
        { agent = "c", after = { "a", "b" }, tolerant = true, prompt = "c" },
      },
      summary = { role = "reviewer" },
    },
    own = { steps = { { agent = "a", prompt = "{goal}" }, { agent = "b", after = "a", prompt = "b" } }, summary = { agent = "a", prompt = "SUM UP {goal}" } },
    odd = { steps = { { agent = "a", prompt = "x" } }, summary = "a" },
    extra = { steps = { { agent = "a", prompt = "x" } }, summary = { after = "a" } },
    settings = { steps = { { agent = "a", prompt = "x" } }, summary = { agent = "a", role = "reviewer" } },
    noflag = { steps = { { agent = "a", prompt = "x", result = "yes" } } },
  }, function(h)
    refused(h, "/odd x", "has a summary that is not a table")
    refused(h, "/extra x", "has a summary with after")
    refused(h, "/settings x", "only its first step can have")
    refused(h, "/noflag x", "has a result that is not a boolean")
    local function last()
      return summaries(h)[#summaries(h)]
    end
    for i, name in ipairs({ "marked", "gate" }) do
      h.say("/" .. name .. " x")
      h.wait_prompt("a", i)
      h.done("a", "WORK " .. i)
      h.wait_prompt("b", i)
      h.done("b", "Verdict: ok")
      finished(h, name, 2, 2)
      assert_true(last().text == "WORK " .. i, last().text)
    end

    -- It gets all answers, and goes on without a step that the others did not need.
    h.say("/summed mock_agy:summary THE GOAL")
    h.wait_prompt("a", 3)
    h.wait_prompt("b", 3)
    h.done("a", "PART A")
    h.finish.b({ message = "mock disconnect" }, nil)
    h.wait_prompt("c", 1)
    h.done("c", "PART C")
    local prompt = h.wait_prompt("summary", 1)
    has(prompt, "THE GOAL")
    has(prompt, "PART A")
    has(prompt, "PART C")
    assert_true(h.running("summary").provider == "mock_agy" and #summaries(h) == 2, "no result before the summary")
    h.done("summary", "ALL IN ALL")
    finished(h, "summed", 3, 4)
    assert_true(last().text == "ALL IN ALL" and #summaries(h) == 3, last().text)

    h.say("/own y")
    h.wait_prompt("a", 4)
    h.done("a", "FIRST")
    h.wait_prompt("b", 4)
    h.done("b", "SECOND")
    has(h.wait_prompt("a", 5), "SUM UP y")
    h.done("a", "BOTH")
    finished(h, "own", 3, 3)
    assert_true(last().text == "BOTH", last().text)
    assert_true(workflows.summary("own") == "a → b after a → a after b", workflows.summary("own"))
  end)
end)

run_test("workflow: a skipped status at the end of a log without a summary leaves the last answer visible", function()
  with_workflows({}, function(h)
    local function step(i, name)
      return vim.json.encode({ from = "user", to = { name }, names = { [name] = "mock_claude" },
        text = "STEP " .. i, uid = "u" .. i, workflow = { id = "old", name = "feature", step = i } })
    end
    vim.fn.mkdir(vim.fn.fnamemodify(h.g:path(), ":h"), "p")
    vim.fn.writefile({
      step(1, "dev"),
      vim.json.encode({ from = "dev", id = 1, text = "NO CHANGES", reply_to = "u1", provider = "mock_claude" }),
      step(2, "reviewer"),
      vim.json.encode({ from = "reviewer", id = 2, text = "Skipped", reply_to = "u2", provider = "mock_claude",
        status_reply = true, outcome = "skipped" }),
    }, h.g:path())
    reopen(h)
    h.has("## dev · #r1")
    h.has("NO CHANGES")
    h.lacks("## reviewer · #r2")
  end)
end)

run_test("workflow: runs of earlier versions keep the ids of their answers", function()
  with_workflows({}, function(h)
    local mark = { id = "old", name = "feature" }
    local lines = {}
    for i, name in ipairs({ "dev", "reviewer" }) do
      lines[#lines + 1] = vim.json.encode({ from = "user", to = { name }, names = { [name] = "mock_claude" }, text = "STEP " .. i, uid = "u" .. i, workflow = vim.tbl_extend("force", mark, { step = i, goal = i == 1 and "old goal" or nil }) })
      lines[#lines + 1] = vim.json.encode({ from = name, id = i, text = "OLD " .. i, reply_to = "u" .. i, provider = "mock_claude" })
    end
    vim.fn.mkdir(vim.fn.fnamemodify(h.g:path(), ":h"), "p")
    vim.fn.writefile(lines, h.g:path())
    reopen(h)
    h.has("## reviewer · #r2")
    h.has("OLD 2")
    h.lacks("Workflow Summary")
    assert_true(#h.g:resolve_refs("see #r1") == 1 and #h.g:answers(10) == 2, "both can be referred to")
    h.say("/feature see #r1")
    has(h.wait_prompt("dev", 1), "OLD 1")
    h.done("dev", "NEW\nVerdict: unchanged")
    assert_true(summaries(h)[1].id == 3, "goes on counting")
  end)
end)

run_test("workflow: <C-c> in a channel cancels only the latest task or workflow, and card title cancels that workflow", function()
  local parallel_wf = {
    parallel = {
      steps = {
        { agent = "a", provider = "mock_claude", prompt = "A: {goal}" },
        { agent = "b", provider = "mock_codex", prompt = "B: {goal}" },
        { agent = "c", provider = "mock_agy", after = { "a", "b" }, prompt = "C: {goal}" },
      },
    },
  }
  with_workflows(parallel_wf, function(h)
    local g = h.g
    local function press_cancel_in_prompt()
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:focus_prompt(false)
      vim.fn.maparg("<C-c>", "n", false, true).callback()
      vim.wait(30)
    end
    local function sync_cancel(key)
      g.members[key].driver.cancel = function()
        h.finish_by_key[key](nil, { stop_reason = "cancelled" })
      end
    end

    -- Case 1: task -> workflow -> task. Each <C-c> cancels only the latest item.
    h.say("/add mock_claude:solo keep working")
    h.wait_prompt("solo", 1)
    sync_cancel("solo")

    h.say("/parallel wf1")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    local wf1_keys = {}
    for key, task in pairs(g._running) do
      if task.bot then
        wf1_keys[#wf1_keys + 1] = key
        sync_cancel(key)
      end
    end
    assert_true(#wf1_keys == 2, "wf1 has two parallel running steps")

    h.say("/add mock_codex:late latest task")
    h.wait_prompt("late", 1)
    sync_cancel("late")

    -- First <C-c> cancels only the latest task (late); wf1 and solo stay running.
    press_cancel_in_prompt()
    assert_true(not g._running.late, "latest task cancelled")
    assert_true(g._running.solo ~= nil, "earlier solo task kept running")
    for _, key in ipairs(wf1_keys) do
      assert_true(g._running[key] ~= nil, "earlier workflow step kept running: " .. key)
    end

    -- Second <C-c> cancels wf1 as a whole (both running steps and its queued step c); solo stays running.
    press_cancel_in_prompt()
    for _, key in ipairs(wf1_keys) do
      assert_true(not g._running[key], "wf1 running step cancelled: " .. key)
    end
    assert_true(#g._tasks == 1 and g._running.solo ~= nil, "only solo remains: " .. #g._tasks)
    h.has("The workflow parallel was cancelled.")

    -- Case 2: two concurrent workflows on top of solo -> <C-c> on the earlier workflow card cancels only that workflow.
    h.say("/parallel wf2")
    h.wait_prompt("a", 2)
    h.wait_prompt("b", 2)
    local wf2_id, wf2_keys = nil, {}
    for key, task in pairs(g._running) do
      if task.bot then
        wf2_id = task.msg.workflow.id
        wf2_keys[#wf2_keys + 1] = key
        sync_cancel(key)
      end
    end
    h.say("/parallel wf3")
    h.wait_prompt("a", 3)
    h.wait_prompt("b", 3)
    local wf3_keys = {}
    for key, task in pairs(g._running) do
      if task.bot and task.msg.workflow.id ~= wf2_id then
        wf3_keys[#wf3_keys + 1] = key
        sync_cancel(key)
      end
    end
    assert_true(#wf2_keys == 2 and #wf3_keys == 2, "both workflows running")

    -- Put cursor on wf2's card title (second parallel card) and press <C-c>.
    h.text()
    local card_rows = {}
    for i, line in ipairs(vim.api.nvim_buf_get_lines(h.v.buf, 0, -1, false)) do
      if vim.startswith(line, "▸ parallel · ") then
        card_rows[#card_rows + 1] = i
      end
    end
    assert_true(#card_rows == 3, "three workflow cards: " .. #card_rows)
    vim.api.nvim_set_current_buf(h.v.buf)
    vim.api.nvim_win_set_cursor(0, { card_rows[2], 0 })
    vim.fn.maparg("<C-c>", "n", false, true).callback()
    vim.wait(30)
    for _, key in ipairs(wf2_keys) do
      assert_true(not g._running[key], "wf2 cancelled at card title: " .. key)
    end
    for _, key in ipairs(wf3_keys) do
      assert_true(g._running[key] ~= nil, "wf3 unaffected by cancelling wf2: " .. key)
    end
    assert_true(g._running.solo ~= nil, "solo unaffected")

    -- Pressing <C-c> on a finished workflow card title notifies instead of cancelling wf3.
    h.notes = {}
    h.text()
    vim.api.nvim_win_set_cursor(0, { card_rows[1], 0 })
    vim.fn.maparg("<C-c>", "n", false, true).callback()
    vim.wait(30)
    assert_true(h.notes[#h.notes] and h.notes[#h.notes]:find("already over", 1, true) ~= nil, vim.inspect(h.notes))
    for _, key in ipairs(wf3_keys) do
      assert_true(g._running[key] ~= nil, "wf3 still running")
    end

    -- /cancel all still cancels everything (wf3 and solo).
    h.say("/cancel all")
    t.wait_for(function() return #g._tasks == 0 end, 5000, "/cancel all cancels everything")
  end)
end)

run_test("workflow: a reused agent needs its previous turn even for the summary", function()
  with_workflows({ own = { steps = { { agent = "a", prompt = "{goal}" } }, summary = { agent = "a", prompt = "sum up" } } }, function(h)
    h.say("/own test")
    h.wait_prompt("a", 1)
    local first, summary = h.g._tasks[1], h.g._tasks[2]
    assert_true(summary.deps[1] == first)
    assert_true(not h.g:can_send_now(summary))
    h.finish.a({ message = "mock disconnect" }, nil)
    t.wait_for(function() return summary.outcome == "dropped" end, 1000, "summary dropped")
    assert_true(#h.prompts.a == 1)
  end)
end)

run_test("workflow: retry from the result resumes independent paused branches too", function()
  with_workflows({ parallel = { steps = { { agent = "a", prompt = "{goal}" }, { agent = "b", prompt = "check" } } } }, function(h)
    h.say("/parallel test")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    local id = h.g._tasks[1].msg.workflow.id
    h.finish.a({ message = "mock disconnect" }, nil)
    t.wait_for(function() return #h.g:retryable() == 1 end, 1000, "first branch failed")
    reopen(h)
    assert_true(#h.g:paused_tasks() == 1)
    assert_true(h.g:retry_or_resume({ summary_of = id }))
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.done("a", "done")
    h.done("b", "checked")
  end)
end)

run_test("checks: condition accepts only met/unmet and plan handles missing reviewer", function()
  local checks = require("huddle.checks")
  local shown, data = checks.condition("All good\nVerdict: met")
  assert_true(shown ~= nil and data and data.verdict == "met", vim.inspect({ shown, data }))
  shown, data = checks.condition("Missing test\nVerdict: unmet")
  assert_true(shown ~= nil and data and data.verdict == "unmet", vim.inspect({ shown, data }))
  for _, bad in ipairs({ "Fine\nVerdict: ok", "Clean\nVerdict: clean", "No verdict here" }) do
    assert_true(checks.condition(bad) == nil, "condition must reject: " .. tostring(bad))
  end
  assert_true(checks.condition(nil) == nil, "condition must reject nil")

  local inp, reason, ans = checks.plan({ goal = "g", answers = { planner = { text = "PLAN" } } })
  assert_true(inp == nil and reason == "the plan was not reviewed" and ans == nil, vim.inspect({ inp, reason, ans }))
  inp, reason, ans = checks.plan({ goal = "g", answers = { planner = { text = "PLAN" }, reviewer = { text = "LGTM\nVerdict: ok" } } })
  assert_true(inp == nil and reason == nil and ans == "PLAN", vim.inspect({ inp, reason, ans }))
  inp, reason, ans = checks.plan({ goal = "g", answers = { planner = { text = "PLAN" }, reviewer = { text = "FIX X\nVerdict: changes" } } })
  assert_true(inp == "Answer of reviewer:\n\nFIX X\nVerdict: changes" and reason == nil and ans == nil, vim.inspect({ inp, reason, ans }))
end)

run_test("workflows: validation edge cases, parse_provider, empty start goal, and delegation stats", function()
  local saved_wfs = config.options.workflows
  config.options.workflows = vim.tbl_extend("force", vim.deepcopy(config.defaults.workflows), {
    bad_step = { steps = { "not a table" } },
    no_agent = { steps = { { agent = "", prompt = "x" } } },
    no_prompt = { steps = { { agent = "a", prompt = "   " } } },
    self_dep = { steps = { { agent = "a", prompt = "x", after = "a" } } },
    empty_when = { steps = { { agent = "a", prompt = "x", verdicts = { ok = "fine" } }, { agent = "b", prompt = "y", after = "a", when = { a = {} } } } },
    hyphen_verdict = { steps = { { agent = "a", prompt = "x", verdicts = { ["bad-"] = "nope" } } } },
    bad_meaning = { steps = { { agent = "a", prompt = "x", verdicts = { ok = 123 } } } },
    bad_output = { steps = { { agent = "a", prompt = "x", output = false } } },
    bad_io = { steps = { { agent = "a", prompt = "x", input = "fn" } } },
    bad_fresh = { steps = { { agent = "a", prompt = "x", fresh = "yes" } } },
    with_sum = { steps = { { agent = "a", prompt = "{goal}" } }, summary = { prompt = "sum" } },
  })
  local ok, err = pcall(function()
    for name, want in pairs({
      bad_step = "has no agent",
      no_agent = "has no agent",
      no_prompt = "has no prompt",
      self_dep = "waits for a",
      empty_when = "without a verdict",
      hyphen_verdict = "verdict bad-",
      bad_meaning = "verdict ok",
      bad_output = "input or output that is not a function",
      bad_io = "input or output that is not a function",
      bad_fresh = "fresh that is not a boolean",
    }) do
      local wf, werr = workflows.get(name)
      assert_true(wf == nil and werr and werr:find(want, 1, true) ~= nil, name .. ": " .. tostring(werr))
    end

    -- parse_provider: valid agent, summary agent, unknown provider/agent, URL token
    local p, a = workflows.parse_provider("with_sum", "mock_claude:summary")
    assert_true(p == "mock_claude" and a == "summary", vim.inspect({ p, a }))
    assert_true(workflows.parse_provider("with_sum", "nope:a") == nil, "unknown provider")
    assert_true(workflows.parse_provider("with_sum", "mock_claude:ghost") == nil, "unknown agent")
    assert_true(workflows.parse_provider("with_sum", "https://example.com") == nil, "URL is not provider:agent")

    -- start rejects empty goal
    local sok, serr = workflows.start({}, "with_sum", "   ")
    assert_true(not sok and serr and serr:find("say what to do", 1, true) ~= nil, tostring(serr))

    -- stats renders delegation-only and combined goal_stats with cache % and resumes
    local fake_group = {
      workflow_runs = function() return {} end,
      delegations = function()
        return {
          {
            lead = "lead#01",
            time = 1700000000,
            goal = "Ship feature",
            rounds = 2,
            turns = 3,
            secs = 75,
            usage = { input = 1000, cached = 500, output = 200, cost = 0.12 },
            parts = {
              { kind = "root", round = 0, name = "lead#01", turns = 1, answer = 1, usage = { input = 200, cached = 0, output = 50 } },
              { kind = "work", round = 1, name = "dev", turns = 2, resumes = 1, answered = true, answer = 2, usage = { input = 500, cached = 400, output = 100 } },
              { kind = "collect", round = 1, name = "lead#01", turns = 1, answered = false, usage = { input = 300, cached = 100, output = 50 } },
            },
          },
        }
      end,
    }
    local lines, st_err = workflows.stats(fake_group)
    assert_true(lines ~= nil and st_err == nil, tostring(st_err))
    local out = table.concat(lines, "\n")
    has(out, "# Goals of /delegate and /goal, newest first")
    has(out, "2 rounds · 3 turns · 1m 15s")
    has(out, "50.0% of the input from the cache")
    has(out, "round 1, dev: 2 turns")
    has(out, "resumes #r1")
    has(out, "after round 1, lead#01:")
    has(out, "no answer")
    local goal = fake_group:delegations()[1]
    fake_group.delegations = function() return { goal } end
    for _, input in ipairs({ 0, 1000 }) do
      goal.usage.input, goal.usage.cached = input, 0
      local stats = table.concat(assert(workflows.stats(fake_group)), "\n")
      assert_true(not stats:find("of the input from the cache", 1, true), stats)
    end
  end)
  config.options.workflows = saved_wfs
  assert_true(ok, tostring(err))
end)

run_test("deepresearch: unbalanced braces in JSON strings, all-incomplete claims, source dedup, and missing researcher cap", function()
  local d = require("huddle.deepresearch")
  -- Longest {...} fallback rescues JSON with unbalanced braces inside string values
  local _, plan = d.plan('Here:\n{"questions": ["Compare }A{ and {B}"]}\nDone.')
  assert_true(plan and plan.questions[1] == "Compare }A{ and {B}", vim.inspect(plan))

  -- All incomplete claims -> placeholder line + uncertainties capped at MAX_CLAIMS (6)
  local shown, cdata = d.claims(vim.json.encode({
    claims = { { claim = "only claim" }, { claim = "no url", evidence = "e", source_title = "T" } },
    uncertainties = { "u1", "u2", "u3", "u4", "u5", "u6", "u7" },
  }))
  assert_true(shown and shown:find("No claim with evidence and a source.", 1, true) ~= nil, tostring(shown))
  assert_true(#cdata.claims == 0 and cdata.dropped == 2 and #cdata.uncertainties == 6, vim.inspect(cdata))

  -- Missing researcher note + duplicate source collapse in report
  local run = {
    goal = "Compare",
    answers = {
      planner = { data = { questions = { "Q1", "Q2" } } },
      research1 = {
        data = {
          claims = {
            { claim = "Fact 1", evidence = "e1", source_title = "Doc", source_locator = "https://a.org/doc" },
            { claim = "Fact 2", evidence = "e2", source_title = "Doc", source_locator = "https://a.org/doc" },
          },
          uncertainties = {},
          dropped = 0,
        },
      },
      -- research2 intentionally missing
      verifier1 = { data = { verdicts = { { claim_id = "claim-1", supported = true, reason = "ok", evidence = "e1", source_title = "Doc", source_locator = "https://a.org/doc" } } } },
      verifier2 = { data = { verdicts = { { claim_id = "claim-2", supported = true, reason = "ok", evidence = "e2", source_title = "Doc", source_locator = "https://a.org/doc" } } } },
    },
  }
  local cands, cnotes = d.candidates(run)
  assert_true(#cands == 2 and cnotes[1]:find("Question 2 failed or has no usable research: Q2", 1, true) ~= nil, vim.inspect(cnotes))
  local report = d.report("<report-body>Both [S1] and [S2].</report-body>", run)
  has(report, "- [S1] [S2] Doc — https://a.org/doc")
  has(report, "Question 2 failed or has no usable research: Q2")

  -- Total candidate claims across researchers are capped at MAX_CANDIDATES (24) and surplus is counted in dropped
  local function seven_claims(prefix)
    local out = {}
    for i = 1, 7 do
      out[i] = { claim = prefix .. i, evidence = "e", source_title = "T", source_locator = "https://x.org/" .. prefix .. i }
    end
    return { data = { claims = out, uncertainties = {}, dropped = 0 } }
  end
  local full_run = {
    goal = "Cap test",
    answers = {
      planner = { data = { questions = { "Q1", "Q2", "Q3", "Q4" } } },
      research1 = seven_claims("r1_"),
      research2 = seven_claims("r2_"),
      research3 = seven_claims("r3_"),
      research4 = seven_claims("r4_"),
    },
  }
  local capped, cap_notes = d.candidates(full_run)
  assert_true(#capped == d.MAX_CANDIDATES and capped[24].id == "claim-24", vim.inspect({ #capped, capped[24] }))
  assert_true(#cap_notes == 1 and cap_notes[1] == "4 incomplete or surplus claims were left out before the check.", vim.inspect(cap_notes))
end)

run_test("workflow: a summary waits once per agent and a provider override only drops an incompatible model", function()
  local probe = {
    env = { MODE = "local" },
    steps = {
      { agent = "a", provider = "mock_claude", model = "opus", prompt = "{goal}" },
      { agent = "b", after = "a", prompt = "review" },
      { agent = "a", after = "b", prompt = "fix" },
    },
    summary = {},
  }
  with_workflows({ probe = probe }, function(h)
    assert_true(workflows.default_provider("a", { role = "developer" }) == "mock_claude")
    has(workflows.summary("probe"), "a after b → summary after a, b")
    for _, provider in ipairs({ "mock_claude", "mock_codex" }) do
      local steps = assert(workflows.steps(h.g, "probe", "work", { a = provider }))
      assert_true(vim.deep_equal(steps[4].after, { "a", "b" }), vim.inspect(steps[4].after))
      local model = (steps[1].options or {}).model
      assert_true(model == (provider == "mock_claude" and "opus" or nil), provider)
    end
  end)
end)

run_test("workflow: a step with computed input reads only data from its own run", function()
  local probe = { steps = {
    { agent = "writer", prompt = "{goal}", output = function(text) return text, { draft = text } end },
    { agent = "reader", after = "writer", prompt = "check", input = function(run) return run.answers.writer.data.draft end },
  } }
  with_workflows({ probe = probe }, function(h)
    local previous
    for i = 1, 2 do
      h.say("/probe task " .. i)
      h.wait_prompt("writer", i)
      local writer = h.running("writer")
      h.done("writer", "DRAFT_" .. i)
      local prompt = h.wait_prompt("reader", i)
      has(prompt, "DRAFT_" .. i)
      local got = h.g._got[h.g:thread_of(h.running("reader"))]
      assert_true(got[writer.result] and not got[previous], "read only this run")
      previous = writer.result
      h.done("reader", "ok")
    end
  end)
end)
