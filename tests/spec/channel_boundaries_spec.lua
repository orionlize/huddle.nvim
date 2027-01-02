---Channel operations where the state of another message, session or channel matters.
local t = require("helpers")
local config = require("huddle.config")
local commands = require("huddle.channel_commands")
local workflows = require("huddle.workflows")
local check = t.assert_true

local function test(name, fn)
  t.run_test("channel: " .. name, function() t.with_group(fn) end)
end

local function has(text, part)
  check(text and text:find(part, 1, true), "missing " .. part .. " in " .. tostring(text))
end

local function refused(why, ok, err)
  check(not ok, "expected refusal: " .. why)
  has(err, why)
end

local function reject(h, text, why)
  local count = #h.g.messages
  h.notes = {}
  h.say(text)
  h.noted(why)
  check(h.v:get_prompt_text() == text and #h.g.messages == count, "no side effects: " .. text)
end

local function allow_steer(h, name)
  local driver, prompts = h.member(name).driver, {}
  driver.can_steer = function() return true end
  driver.joins_channel_turn = driver.can_steer
  driver.steer = function(_, prompt, id)
    prompts[#prompts + 1] = prompt
    vim.schedule(function() h.member(name):_on_event({ type = "steer_applied", id = id }) end)
    return true
  end
  return prompts
end

test("new pins reach a running turn once and unpin by id survives reload", function(h)
  h.say("/add mock_claude:a source")
  h.wait_prompt("a", 1)
  h.done("a", "PIN_SOURCE")
  h.say("/add mock_codex:b busy")
  h.wait_prompt("b", 1)
  local sent = allow_steer(h, "b")
  reject(h, "/unpin #r1", "nothing is pinned")
  h.say("/pin #r1")
  h.say("/reply @b first")
  has(sent[1], "The user has pinned these messages")
  has(sent[1], "PIN_SOURCE")
  h.say("/reply @b second")
  check(#sent == 2 and not sent[2]:find("PIN_SOURCE", 1, true))
  h.done("b", "done")
  h.say("/pin keep this")
  h.say("/unpin #r1")
  check(#h.g:pins() == 1 and h.g:pins()[1].text == "keep this")
  local saved = h.group.load_messages(h.g:path())
  local pins = vim.tbl_filter(function(m) return m.pinned end, saved)
  check(#pins == 1 and pins[1].text == "keep this")
end)

test("recalling a joined message withdraws the shared answer and leaves the first request intact", function(h)
  h.say("/add mock_codex:a first")
  h.wait_prompt("a", 1)
  local first = h.running("a").msg
  local sent = allow_steer(h, "a")
  h.say("/reply @a follow up")
  local joined = h.last_user()
  h.say("/reply @a final change")
  local task = h.running("a")
  check(#sent == 2 and joined ~= task.msg)
  h.done("a", "shared answer")
  check(vim.deep_equal(task.result.also_reply_to, { first.uid, joined.uid }))
  check(h.g:recallable_at(task.id .. "_output") == task.result)
  check(h.g:recall({ joined }))
  check(not first.recalled and not task.msg.recalled and task.result.recalled and task.output == nil)
  check(not h.g:recallable_at(task.id .. "_output") and #h.g:answers(10) == 0)
  h.lacks("shared answer")
end)

test("pin size, failed writes and retained answer labels protect the pin budget", function(h)
  h.say("/add mock_claude:a source")
  h.wait_prompt("a", 1)
  h.done("a", "ANSWER")
  local g = h.g
  t.with_stubs(h.group, { MAX_PIN_BYTES = 5 }, function()
    reject(h, "/pin #r1", "this would be 6")
  end)
  local rename = vim.fn.rename
  t.with_stubs(vim.fn, { rename = function(src, dst)
    if dst == g:path() then return 1 end
    return rename(src, dst)
  end }, function()
    refused("could not save", g:pin_named("#r1"))
  end)
  check(#g:pins() == 0 and not g:_answer(1).pinned)
  check(g:pin_named("#r1"))
  t.with_stubs(h.group, { MAX_PIN_BYTES = 6 }, function()
    h.v:clear()
    h.noted("not pinned any more")
    check(#h.v.session:pins() == 0)
  end)
end)

test("raw commands keep references, cannot join, and leave notes unread", function(h)
  local g = h.g
  h.say("/add mock_claude:a source")
  h.wait_prompt("a", 1)
  h.done("a", "RAW_REF")
  h.say("/add mock_codex:b start")
  h.wait_prompt("b", 1)
  local sent = allow_steer(h, "b")
  h.say("LATER_NOTE")
  check(g:send_command("b", "/custom #r1"))
  refused("a command for b needs a turn", g:send_now(g._tasks[2]))
  h.done("b", "started")
  local raw = h.wait_prompt("b", 2)
  check(vim.startswith(raw, "/custom #r1") and not raw:find("LATER_NOTE", 1, true))
  has(raw, 'referenced="true"')
  has(raw, "RAW_REF")
  h.go_on("@b next")
  refused("a command for b needs a turn", g:send_now(g._tasks[2]))
  h.done("b", "response")
  has(h.wait_prompt("b", 3), "LATER_NOTE")
  check(#sent == 0)
  h.done("b", "done")
end)

test("context previews a busy session without joining its handoff", function(h)
  local g = h.g
  h.say("/add mock_codex:a")
  local result
  check(g:ask("@a prepare", function(task) result = task.output end))
  h.wait_prompt("a", 1)
  local sent = allow_steer(h, "a")
  h.member("a").usage = { used = 75, size = 900 }
  h.go_on("@a later")
  local facts = table.concat(g:preview_context("a").facts, "\n")
  has(facts, "It is working now")
  has(facts, "Context of the session so far: 75 of 900 tokens")
  refused("writing a handoff", g:send_now(g._tasks[2]))
  h.done("a", "HANDOFF")
  has(h.wait_prompt("a", 2), "later")
  h.done("a", "other")
  check(result == "HANDOFF" and #sent == 0)
end)

test("retry after reopening restores references but drops recalled ones", function(h)
  h.say("/add mock_claude:a one")
  h.wait_prompt("a", 1)
  h.done("a", "KEEP_REF")
  h.say("@a two")
  h.wait_prompt("a", 2)
  h.done("a", "REMOVE_REF")
  h.say("/add mock_codex:b check #r1 #r2")
  h.wait_prompt("b", 1)
  h.finish.b({ message = "failed" })
  t.wait_for(function() return #h.g._tasks == 0 end, 1000, "failure")
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  h.open()
  local failed = h.g:retryable()[1]
  check(#failed.refs == 2)
  h.say("/recall #r2")
  h.say("/retry b")
  local p = h.wait_prompt("b", 2)
  has(p, "KEEP_REF")
  check(not p:find("REMOVE_REF", 1, true) and #h.running("b").refs == 1)
  h.done("b", "ok")
end)

test("invalid management commands and stale replies leave the channel alone", function(h)
  local g = h.g
  check(g:is_started() and not g:cancel_latest())
  reject(h, "/reset all", "no agent")
  reject(h, "/archive now", "takes no arguments")
  reject(h, "/restore old", "takes no arguments")
  reject(h, "/search since:bad", "is no time")
  reject(h, "/add mock_codex:" .. ("x"):rep(61), "too long")
  h.say("/add mock_codex:a first")
  h.wait_prompt("a", 1)
  local msg = h.last_user()
  reject(h, "/reset unknown", "takes only names")
  refused("empty", g:reply_running("@a", " "))
  h.done("a", "ANSWER")
  refused("empty", g:reply(1, " "))
  refused("no agent is waiting", g:edit_message(msg, "@a changed"))
  h.say("/recall #r1")
  reject(h, "/reply #r1 again", "was recalled")
  refused("nothing to recall", g:recall({ g:_answer(1) }))
  refused("no task to retry", g:retry({}))
  refused("no paused task", g:resume({}))
  check(#g._tasks == 0 and #h.prompts.a == 1)
end)

test("search filters channels before sorting by time and cancelling keeps the channel open", function(h)
  local path = h.group.log_path(h.cwd, "other")
  h.say("needle main")
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local function entry(time)
    return vim.json.encode({ from = "user", text = "needle " .. time, time = time })
  end
  vim.fn.writefile({ entry(300), entry(100), entry(200) }, path)
  local selected
  t.with_stubs(vim.ui, { select = function(items, opts, cb)
    selected = vim.tbl_map(opts.format_item, items)
    cb(nil)
  end }, function()
    h.say("/search needle in:other")
    t.wait_for(function() return selected end, 1000, "search picker")
  end)
  check(#selected == 3 and vim.api.nvim_get_current_buf() == h.v.buf)
  for i, time in ipairs({ 300, 200, 100 }) do
    has(selected[i], "#other")
    has(selected[i], "needle " .. time)
  end
end)

test("closed channel descriptions and archive selection reject invalid or missing data", function(h)
  local function unexpected() error("must not open another channel") end
  commands.select_archived(h.cwd, unexpected)
  h.noted("there is no archived channel")
  local meta = require("huddle.channel_meta")
  local other = h.group.new({ cwd = h.cwd, channel = "old" })
  check(other:send_prompt("saved note"))
  check(other:set_about("keep this"))
  other:close()
  local done = 0
  t.with_stubs(vim.ui, { input = function(_, cb) cb(("x"):rep(meta.MAX_ABOUT + 1)) end }, function()
    commands.ask_about(h.cwd, "old", "keep this", function() done = done + 1 end)
  end)
  h.noted("too long")
  check(done == 1 and meta.load(meta.path(other:path())).about == "keep this")
  check(other:archive())
  t.with_stubs(vim.ui, { input = function(_, cb) cb("restored") end, select = function(items, opts, cb)
    check(#items == 1 and items[1].name == "old")
    has(opts.format_item(items[1]), " — You: saved note")
    t.with_stubs(require("huddle.channels"), { restore = function() return false, "restore refused" end }, function()
      cb(items[1])
    end)
  end }, function() commands.select_archived(h.cwd, unexpected) end)
  h.noted("restore refused")
  check(#require("huddle.channels").archives(h.cwd) == 1)
end)

test("rename and fork never replace another log or move foreign work", function(h)
  local g = h.group.new({ cwd = h.cwd, channel = "source" })
  check(g:send_prompt("one"))
  check(g:fork("other"))
  local path, other = g:path(), h.group.log_path(h.cwd, "other")
  local before = vim.fn.readfile(other)
  check(g:send_prompt("two"))
  refused("say the new name", g:rename(""))
  refused("called source already", g:rename("source"))
  refused("channel other already", g:rename("other"))
  refused("channel other already", g:fork("other"))
  t.with_stubs(g, { _foreign_tasks = true }, function()
    refused("another Neovim", g:rename("new"))
    refused("another Neovim", g:fork("new"))
  end)
  t.with_stubs(vim.uv, { fs_rename = function() return nil, "denied" end }, function()
    refused("could not rename: denied", g:rename("new"))
  end)
  check(g:path() == path and #h.group.load_messages(path) == 2)
  check(vim.deep_equal(vim.fn.readfile(other), before) and not vim.uv.fs_stat(h.group.log_path(h.cwd, "new")))
  g:close()
  check(not g:is_started())
end)

test("an incomplete first append is removed and the next write saves the pending message once", function(h)
  local path, write = h.g:path(), vim.fn.writefile
  t.with_stubs(vim.fn, { writefile = function(lines, dest, ...)
    if dest == path then
      write({ "partial" }, dest)
      return 1
    end
    return write(lines, dest, ...)
  end }, function()
    h.say("unsaved")
    check(not vim.uv.fs_stat(path))
    refused("could not save", h.g:set_pinned({ h.last_user() }, true))
  end)
  h.say("next")
  local saved = h.group.load_messages(path)
  check(#saved == 2 and saved[1].text == "unsaved" and not saved[1].pinned and saved[2].text == "next")
end)

test("workflow validation rejects bad field types and invalid late references before launch", function(h)
  for field, reason in pairs({ after = "after that is not a list", when = "when that is not a table", verdicts = "verdicts that are not a table" }) do
    local step = { agent = "worker", prompt = "{goal}", [field] = 42 }
    t.with_stubs(config.options.workflows, { invalid = { steps = { step } } }, function()
      refused(reason, workflows.start(h.g, "invalid", "go"))
      has(workflows.summary("invalid"), reason)
    end)
  end
  refused("no steps", h.g:run_workflow({}))
  refused("no answer #r99", h.g:run_workflow({ { text = "start" }, { text = "#r99" } }))
  check(#h.g.messages == 0 and #h.g._tasks == 0 and not next(h.g._workflow_bots))
  t.with_stubs(config.options.roles, { custom = { providers = { z = 3, a = 2 } } }, function()
    refused("invalid provider settings for a", require("huddle.roles").get("custom"))
  end)
end)

test("a workflow merges file counts, reports elapsed time and starts fresh statistics in a fork", function(h)
  local flow = { provider = "mock_claude", steps = {
    { agent = "writer", prompt = "{goal}" },
    { agent = "editor", prompt = "edit", after = "writer" },
  } }
  t.with_stubs(config.options.workflows, { mergefiles = flow }, function()
    h.say("/mergefiles report")
    for i, name in ipairs({ "writer", "editor" }) do
      h.wait_prompt(name, 1)
      local member = h.member(name)
      local files = { { path = "shared", file = h.cwd .. "/shared", added = i, removed = 2 * i, note = name } }
      if i == 2 then files[2] = { path = "extra", file = h.cwd .. "/extra", added = 1, removed = 0 } end
      member.blocks[#member.blocks + 1] = { id = "changes_" .. name, kind = "changes", files = files }
      h.done(name, name .. " done")
    end
    local run = h.g:workflow_runs()[1]
    local summary = h.g:_answer(run.result)
    local shared = summary.files[1]
    check(#summary.files == 2 and shared.path == "shared" and shared.added == 3 and shared.removed == 6 and shared.note == "editor")
    local stats = table.concat(workflows.stats(h.g), "\n")
    check(vim.startswith(stats, "# Average of a run"), stats)
    has(stats, "- mergefiles: 1 run · 2.0 steps")
    has(stats, "## mergefiles · #r" .. run.result)
    has(stats, "writer: " .. run.steps[1].took .. " · 1 file edited")
    has(stats, "editor: " .. run.steps[2].took .. " · 2 files edited")
    refused("nothing to retry", h.g:retry_or_resume_run(run.id))
    check(h.g:fork("branch"))
    local branch = h.group.new({ cwd = h.cwd, channel = "branch" })
    check(branch:_answer(run.result).text == summary.text and #branch:workflow_runs() == 0)
    refused("no answer", workflows.stats(branch))
    branch:close()
  end)
end)

test("workflow hook errors are reported and leave a usable default prompt and answer", function(h)
  local function broken() error("hook exception") end
  local flow = { provider = "mock_claude", steps = {
    { agent = "writer", prompt = "write {goal}", input = broken, output = broken },
  } }
  t.with_stubs(config.options.workflows, { hooks = flow }, function()
    h.say("/hooks product")
    has(h.wait_prompt("writer", 1), "write product")
    h.noted("input of step 1 of the workflow hooks failed")
    h.done("writer", "RAW_OUTPUT")
    h.noted("output of step 1 of the workflow hooks failed")
    has(h.g:_answer(1).text, "RAW_OUTPUT")
    check(#h.g._tasks == 0)
  end)
end)

test("a reply joined to a lead counts once in stats and never in its fork", function(h)
  h.say("/add mock_codex:lead,mock_claude:dev")
  h.say("/delegate @lead objective")
  h.wait_prompt("lead", 1)
  local sent = allow_steer(h, "lead")
  h.say("/reply @lead include tests")
  check(#sent == 1)
  h.done("lead", '```huddle-delegate\n{"tasks":[{"agent":"dev","task":"test"}]}\n```')
  h.wait_prompt("dev", 1)
  h.done("dev", "checked")
  h.wait_prompt("lead", 2)
  h.done("lead", "result")
  local run = h.g:delegations()[1]
  check(run.turns == 3 and run.parts[1].answer == 1 and run.parts[1].turns == 1)
  check(h.g:fork("branch"))
  local copy = h.group.new({ cwd = h.cwd, channel = "branch" })
  check(#copy:delegations() == 0 and copy:_answer(3).text == "result")
  copy:close()
end)

test("delegation rejects a revoked provider and a withdrawn resume answer", function(h)
  h.say("/add mock_codex:lead,mock_claude:dev")
  h.say("/delegate @lead objective")
  h.wait_prompt("lead", 1)
  local g = h.g
  local mark = h.running("lead").msg.delegation
  local function plan(task)
    return g:_read_plan(mark, "```huddle-delegate\n" .. vim.json.encode({ tasks = { task } }) .. "\n```")
  end
  t.with_stubs(config.options.delegate, { providers = { "mock_claude" } }, function()
    local rejected = plan({ new = true, task = "extra" })
    has(rejected.err, "lead provider is no longer available")
    check(not rejected.tasks and #g:_worker_providers("lead") == 0)
  end)
  h.done("lead", '```huddle-delegate\n{"tasks":[{"agent":"dev","task":"test"}]}\n```')
  h.wait_prompt("dev", 1)
  h.done("dev", "withdrawn")
  h.wait_prompt("lead", 2)
  mark = h.running("lead").msg.delegation
  h.say("/recall #r2")
  local rejected = plan({ agent = "dev", resume = "#r2", task = "continue" })
  has(rejected.err, "answer #r2 was recalled")
  check(not rejected.tasks and #h.prompts.dev == 1)
  h.done("lead", "done")
end)

test("a running workflow and an ordinary agent with the same name cannot be cancelled ambiguously", function(h)
  local flow = { provider = "mock_claude", steps = { { agent = "dev", prompt = "{goal}" } } }
  t.with_stubs(config.options.workflows, { parallel = flow }, function()
    h.say("/add mock_codex:dev first")
    h.wait_prompt("dev", 1)
    h.say("/parallel second")
    h.wait_prompt("dev", 2)
    local a, b = unpack(h.g._tasks)
    reject(h, "/cancel dev", "several tasks of dev")
    check(a.state == "running" and b.state == "running" and a.member ~= b.member)
    h.done("dev", "internal")
    h.finish_by_key.dev(nil, { stop_reason = "end_turn" })
    t.wait_for(function() return #h.g._tasks == 0 end, 1000, "both finished")
  end)
end)

test("workflow output fallback completes the step when its provider cannot start", function(h)
  local flow = { provider = "mock_claude", steps = {
    { agent = "writer", prompt = "{goal}", output = function(text, run)
      if text == nil then return "fallback for " .. run.goal end
    end },
  } }
  t.with_stubs(config.options.workflows, { fallback = flow }, function()
    t.with_stubs(h.g, { _new_member = function() return nil, "unavailable" end }, function()
      h.say("/fallback demonstration")
    end)
    check(not h.prompts.writer and #h.g._tasks == 0)
    local answer = h.g:_answer(1)
    check(answer.text == "fallback for demonstration" and answer.steps[1].status == "done" and not answer.outcome)
  end)
end)

test("removing a mention preserves an older declaration and follows the joined dependency", function(h)
  local g = h.g
  h.say("/add mock_codex:a,mock_claude:b,mock_agy:c")
  h.say("@a first\n@c after:a inspect\n@b after:c review")
  h.wait_prompt("a", 1)
  check(#g:waitable_agents("") == 0)
  allow_steer(h, "a")
  local msg = h.last_user()
  local b = g._tasks[3]
  check(g:begin_edit(msg))
  h.say("/reply @a extra")
  local joined = h.running("a")
  check(joined.joined and #joined.joined == 1)
  check(g:edit_message(msg, "@a first\n@b after:a updated"))
  check(g.topics.c and b.deps[1] == joined and #g._tasks == 2)
  h.done("a", "COMBINED")
  has(h.wait_prompt("b", 1), "COMBINED")
  h.done("b", "done")
  check(not h.prompts.c)
end)

test("failed agent creation is atomic and handoff reports immediate startup failures", function(h)
  local g = h.g
  local providers = require("huddle.providers")
  local resolve = providers.resolve
  t.with_stubs(providers, { resolve = function(name, ...)
    if name == "mock_agy" then return nil, "cannot launch" end
    return resolve(name, ...)
  end }, function()
    reject(h, "/add mock_codex:a,mock_agy:b", "cannot launch")
  end)
  check(not next(g.topics))
  h.say("/add mock_codex:a")
  t.with_stubs(g, { _new_member = function() return nil, "cannot launch" end }, function()
    refused("cannot launch", g:ask("@a prepare", function() error("never started") end))
  end)
  check(#g._tasks == 0 and not h.prompts.a)
end)

test("a busy turn using withdrawn context refuses steering, then starts fresh", function(h)
  local g = h.g
  h.say("PRIVATE_NOTE")
  local note = h.last_user()
  h.say("/add mock_codex:a first")
  has(h.wait_prompt("a", 1), "PRIVATE_NOTE")
  local sent = allow_steer(h, "a")
  check(g:recall({ note }))
  h.go_on("@a next")
  refused("recalled message", g:send_now(g._tasks[2]))
  check(#sent == 0)
  h.done("a", "STALE_RESPONSE")
  local p = h.wait_prompt("a", 2)
  check(not p:find("PRIVATE_NOTE", 1, true))
  h.done("a", "done")
end)

test("subagent messages stay out of the channel answer", function(h)
  h.say("/add mock_codex:a investigate")
  h.wait_prompt("a", 1)
  local member = h.member("a")
  member:_on_event({ type = "assistant_delta", text = "INTERNAL", parent_id = "child_task" })
  h.done("a", "PUBLIC")
  check(h.g:_answer(1).text == "PUBLIC")
end)

t.run_test("deepresearch: malformed verification and an empty report body cannot pass", function()
  local d = require("huddle.deepresearch")
  check(d.verdicts("not JSON") == nil and d.verdicts('{"verdicts":42}') == nil)
  local answers = {
    planner = { data = { questions = { "question" } } },
    research1 = { data = { claims = { { claim = "verified fact", source_title = "book", source_locator = "page" } } } },
    verifier1 = { data = { verdicts = { { claim_id = "claim-1", supported = true, evidence = "quote", source_title = "book", source_locator = "page" } } } },
  }
  local report = d.report("<report-body>  </report-body>", { goal = "research", answers = answers })
  has(report, "verified fact [S1]")
  has(report, "The written report was missing")
end)

local function reopen_workflow_retry(h, stale_summary)
  local flow = { provider = "mock_claude", steps = {
    { agent = "gate", prompt = "{goal}", verdicts = { yes = "go", no = "skip" } },
    { agent = "optional", after = "gate", when = { gate = "yes" }, prompt = "optional" },
    { agent = "writer", after = "gate", prompt = "write" },
  } }
  t.with_stubs(config.options.workflows, { gated = flow }, function()
    h.say("/gated demo")
    h.wait_prompt("gate", 1)
    local waiting = h.g._tasks[3].msg
    refused("message is empty", h.g:edit_message(waiting, " "))
    h.done("gate", "Verdict: no")
    h.wait_prompt("writer", 1)
    h.finish.writer({ message = "try again" })
    t.wait_for(function() return h.g:_answer(1) end, 1000, "failed summary")
    check(h.g:_answer(1).steps[2].status == "skipped")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    local run = h.g:workflow_runs()[1]
    check(h.g:retry_or_resume_run(run.id))
    h.wait_prompt("writer", 2)
    local store = require("huddle.task_store")
    local path = store.path(h.g:path())
    local before = vim.fn.readfile(path)
    local log = h.g:path()
    local failed = vim.fn.readfile(log)
    check(h.g:_answer(1).outcome == "failed")
    h.done("writer", "RECOVERED")
    local result_step = h.g:_answer(1).result_step
    check(h.g:_answer(1).steps[2].status == "skipped" and not h.prompts.optional)
    -- The step answer reached disk before the task snapshot and possibly before the summary edit.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.fn.writefile(before, path)
    local lines = vim.fn.readfile(log)
    for i, line in ipairs(lines) do
      local msg = vim.json.decode(line)
      if msg.summary_of == run.id then
        msg.time = 12345 -- Detect an unnecessary rewrite even within the same second.
        lines[i] = stale_summary and failed[i] or vim.json.encode(msg)
      end
    end
    vim.fn.writefile(lines, log)
    local function reopen()
      h.open()
      local answer = h.g:_answer(1)
      check(answer.text == "RECOVERED", answer.text)
      check(not answer.outcome and answer.summary_of == run.id and answer.result_step == result_step)
      check(stale_summary or answer.time == 12345, "an up-to-date summary was rewritten")
      check(h.g.cards[run.id].answer.outcome == "done" and not h.g:_answer(2))
      check(answer.steps[1].status == "no" and answer.steps[2].status == "skipped" and answer.steps[3].status == "done")
      check(#h.g._tasks == 0 and #h.g:retryable() == 0)
      check(#h.prompts.gate == 1 and not h.prompts.optional and #h.prompts.writer == 2)
      refused("no step", h.g:retry_or_resume(h.g.cards[run.id].answer))
    end
    reopen()
    local saved = vim.fn.readfile(log)
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    reopen()
    check(vim.deep_equal(saved, vim.fn.readfile(log)), "a completed workflow should keep its summary")
  end)
end

test("a workflow step queued after a skipped one can be retried without losing that status", function(h)
  reopen_workflow_retry(h, false)
end)

test("a saved retry answer repairs a stale workflow failure summary on reopen", function(h)
  reopen_workflow_retry(h, true)
end)

test("an effort control with no advertised choices does not reject the requested effort", function(h)
  local create = h.g._new_member
  h.g._new_member = function(...)
    local member = create(...)
    member.find_config_option = function(_, key)
      if key == "thought_level" then return { options = {} } end
    end
    return member
  end
  h.say("/add mock_codex:dev effort:high task")
  h.wait_prompt("dev", 1)
  check(h.g.topics.dev.options_checked and h.member("dev").driver._effort == "high")
  h.lacks("dev does not list the effort")
  h.lacks("dev has no effort setting")
  h.done("dev", "answer")
end)

test("missing effort controls warn and repeated readiness never sends the same task twice", function(h)
  local create = h.g._new_member
  h.g._new_member = function(...)
    local m = create(...)
    m.find_config_option = function() return nil end
    return m
  end
  h.say("/add mock_codex:dev effort:high task")
  h.wait_prompt("dev", 1)
  h.has("dev has no effort setting, so effort:high does nothing")
  h.member("dev"):_emit("ready")
  h.done("dev", "answer")
  check(#h.prompts.dev == 1 and h.g:_answer(1).text == "answer")
  t.with_stubs(config.options, { providers = {} }, function()
    refused("not configured", h.g:delegate("dev", "continue"))
  end)
end)

test("a queued declaration cannot be edited to have no task", function(h)
  h.say("/add mock_claude:a busy")
  h.wait_prompt("a", 1)
  h.say("/add mock_codex:b after:a original")
  local msg = h.last_user()
  local parsed = h.group.parse_after_list("a, ", { "a" })
  check(#parsed.names == 1 and parsed.names[1] == "a" and #parsed.invalid == 0)
  check(h.g:begin_edit(msg))
  refused("no task in it", h.g:edit_message(msg, "/add mock_codex:b"))
  check(msg.editing and h.g.topics.b and #h.g._tasks == 2)
  h.g:end_edit(msg)
  h.done("a", "done")
  has(h.wait_prompt("b", 1), "original")
  h.done("b", "review")
end)

test("a missing original line stops pinning and a failed roster clear keeps the saved agents", function(h)
  local g = h.g
  h.say("/add mock_claude:a")
  local path = g:path()
  local unlink = vim.uv.fs_unlink
  t.with_stubs(vim.uv, { fs_unlink = function(file)
    if file == path then return nil, "read only" end
    return unlink(file)
  end }, function()
    check(not g:archive())
  end)
  h.noted("could not clear")
  check(h.group.load_messages(path)[1].added[1] == "a")
  h.say("my note")
  local note = h.last_user()
  vim.fn.writefile({ vim.fn.readfile(path)[1] }, path)
  refused("could not save", g:set_pinned({ note }, true))
  check(not note.pinned and #vim.fn.readfile(path) == 1)
end)

test("old workflow answers with only an additional reply id stay internal", function(h)
  local g = h.g
  local path = g:path()
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local request = { from = "user", uid = "step", text = "write", to = { "writer" },
    workflow = { id = "legacy", name = "old", step = 1 }, names = { writer = "mock_claude" } }
  local answer = { from = "writer", text = "response", id = 1, also_reply_to = { "step" } }
  vim.fn.writefile({ vim.json.encode(request), vim.json.encode(answer) }, path)
  local restored = h.group.new({ cwd = h.cwd })
  local run = restored:workflow_runs()[1]
  check(run.ran == 1 and run.steps[1].answer == 1 and restored:answers(1)[1].internal)
  refused("internal workflow agent", restored:reply(1, "continue"))
  restored:close()
end)

test("a lead waiting for a workflow sees one outstanding result and collects it exactly once", function(h)
  local flow = { provider = "mock_claude", steps = {
    { agent = "writer", prompt = "{goal}" }, { agent = "reviewer", after = "writer", prompt = "check" },
  } }
  t.with_stubs(config.options.workflows, { pair = flow }, function()
    h.say("/add mock_codex:lead,mock_claude:dev")
    h.say("/delegate @lead objective")
    h.wait_prompt("lead", 1)
    h.done("lead", '```huddle-delegate\n{"tasks":[{"workflow":"pair","task":"review"}]}\n```')
    h.wait_prompt("writer", 1)
    local collect = h.g._tasks[#h.g._tasks]
    check(collect.name == "lead" and #collect.deps == 2)
    h.done("writer", "INTERNAL_DRAFT")
    h.wait_prompt("reviewer", 1)
    local awaited = h.g:_awaited(collect)
    check(#awaited == 1 and awaited[1].state == "running" and not awaited[1].result)
    h.done("reviewer", "FINAL_REVIEW")
    local prompt = h.wait_prompt("lead", 2)
    check(not prompt:find("INTERNAL_DRAFT", 1, true) and select(2, prompt:gsub("FINAL_REVIEW", "")) == 1)
    h.done("lead", "done")
  end)
end)

test("an idle session cannot accept a steer past a message held for editing", function(h)
  h.say("/add mock_codex:a first")
  h.wait_prompt("a", 1)
  h.go_on("@a held")
  local held = h.last_user()
  check(h.g:begin_edit(held))
  h.go_on("@a later")
  local later = h.g._tasks[3]
  h.done("a", "done")
  check(not h.running("a"))
  refused("no running turn", h.g:send_now(later))
  check(#h.prompts.a == 1 and later.state == "queued")
  h.g:end_edit(held)
  has(h.wait_prompt("a", 2), "held")
  h.done("a", "ready")
  has(h.wait_prompt("a", 3), "later")
  h.done("a", "done")
end)

test("a refused correction ends the lead turn and dispatches nothing", function(h)
  h.say("/add mock_codex:lead,mock_claude:dev")
  h.say("/delegate @lead goal")
  h.wait_prompt("lead", 1)
  local attempts = 0
  t.with_stubs(h.member("lead"), { send_prompt = function()
    attempts = attempts + 1
    return false, "unavailable"
  end }, function()
    h.done("lead", "missing first plan")
    t.wait_for(function() return #h.g._tasks == 0 end, 1000, "failed correction settled")
  end)
  check(attempts == 1 and not h.running("lead") and not h.prompts.dev)
  has(h.g:_answer(1).text, "first round needs at least one task")
end)

test("a refused workflow correction does not strand the following step", function(h)
  local flow = { provider = "mock_claude", steps = {
    { agent = "writer", prompt = "{goal}", output = function() return nil end },
    { agent = "reviewer", after = "writer", prompt = "review" },
  } }
  t.with_stubs(config.options.workflows, { correct = flow }, function()
    h.say("/correct text")
    h.wait_prompt("writer", 1)
    local writer, attempts = h.running("writer"), 0
    t.with_stubs(h.member("writer"), { send_prompt = function()
      attempts = attempts + 1
      return false, "unavailable"
    end }, function() h.done("writer", "DRAFT") end)
    h.wait_prompt("reviewer", 1)
    check(attempts == 1 and writer.state == "over" and not h.running("writer"))
    h.done("reviewer", "done")
    check(#h.g._tasks == 0)
  end)
end)

test("a session which refuses a prompt records a failed task, never a successful answer", function(h)
  local create = h.g._new_member
  h.g._new_member = function(...)
    local member = create(...)
    member.send_prompt = function() return false, "unavailable" end
    return member
  end
  h.say("/add mock_codex:a hello")
  t.wait_for(function() return #h.g._tasks == 0 end, 1500, "refused prompt settled")
  local failed = h.g:retryable()[1]
  check(not h.prompts.a and failed and failed.outcome == "failed")
  has(failed.detail, "Message not sent: unavailable")
end)

test("a recall during resume restarts the unsent task without the old session", function(h)
  h.say("FORGOTTEN_NOTE")
  local note = h.last_user()
  h.say("/add mock_codex:a first")
  has(h.wait_prompt("a", 1), "FORGOTTEN_NOTE")
  h.done("a", "first result")
  h.member("a"):stop()
  local create, held = h.g._new_member
  h.g._new_member = function(...)
    local member = create(...)
    if not held then
      held = member
      member.driver.start = function() end
    end
    return member
  end
  h.say("/reply #r1 continue")
  local unsent = h.running("a")
  check(unsent.member == held and not unsent.sent)
  check(h.g:recall({ note }))
  local prompt = h.wait_prompt("a", 2)
  check(h.running("a") == unsent and unsent.member ~= held and not unsent.member.resume_id)
  check(not prompt:find("FORGOTTEN_NOTE", 1, true))
  has(prompt, "continue")
  h.done("a", "done")
  check(#h.prompts.a == 2)
end)

test("a saved session for an agent no longer present is ignored", function(h)
  local path = h.g:path()
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local session = { name = "former", id = "obsolete", read = 1 }
  vim.fn.writefile({ vim.json.encode({ from = "user", text = "", session = session }) }, path)
  local restored = h.group.new({ cwd = h.cwd })
  check(not restored._session_ids.former and not restored._read.former and not restored.topics.former)
  restored:close()
end)

test("a legacy dropped status answer records why retry is impossible after removal", function(h)
  h.say("/add mock_codex:a,mock_claude:b @a prepare @b after:a read")
  h.wait_prompt("a", 1)
  local consumer = h.g._tasks[2]
  h.finish.a({ message = "failed" })
  t.wait_for(function() return consumer.outcome == "dropped" end, 1000, "consumer dropped")
  -- Earlier releases persisted an answer even for a task that never ran.
  consumer.result = { id = 1, from = "b", text = consumer.detail, reply_to = consumer.msg.uid, status_reply = true, outcome = "dropped" }
  h.g:_record(consumer.result)
  h.say("/remove a")
  has(consumer.output, "a, which was removed")
  check(consumer.output == consumer.result.text and not h.prompts.b)
  local saved = h.group.load_messages(h.g:path())
  local answer = vim.iter(saved):find(function(m) return m.status_reply end)
  check(answer.text == consumer.output)
end)

test("context rejects all even when only one agent exists", function(h)
  h.say("/add mock_claude:a")
  reject(h, "/context all", "/context takes one agent")
  check(vim.api.nvim_get_current_buf() == h.v.buf)
end)

test("a repeated readiness event does not repeat an effort warning", function(h)
  h.say("/add mock_claude:a effort:hgih test")
  h.wait_prompt("a", 1)
  h.member("a"):_emit("ready")
  local _, warnings = h.text():gsub("does not list the effort", "")
  check(warnings == 1 and #h.prompts.a == 1)
end)

test("a dependency with a final answer gets no withdrawal or missing answer warning", function(h)
  h.say("/add mock_claude:a first")
  h.wait_prompt("a", 1)
  h.say("/add mock_codex:b after:a second")
  h.done("a", "FIRST_RESULT")
  local prompt = h.wait_prompt("b", 1)
  has(prompt, "FIRST_RESULT")
  check(not prompt:find("withdrawn the answer", 1, true) and not prompt:find("ended without a final answer", 1, true), prompt)
  h.done("b", "SECOND_RESULT")
  h.lacks("no output")
end)

test("restoring a session keeps its own messages and only the references it saw", function(h)
  local g = h.g
  for _, name in ipairs({ "a", "b" }) do
    h.say("/add mock_claude:" .. name .. " task")
    h.wait_prompt(name, 1)
    h.done(name, "answer " .. name)
  end
  h.say("/add mock_codex:c see #r1")
  h.wait_prompt("c", 1)
  h.done("c", "answer c")
  local answer = g:_answer(3)
  check(vim.deep_equal(answer.refs, { 1 }) and not answer.read_msgs, vim.inspect(answer))
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  h.open()
  g = h.g
  local got = g._got[g:last_thread("c")]
  check(got[g:_answer(1)] and not got[g:_answer(2)] and got[g:_answer(3)])
  for _, msg in ipairs(g.messages) do
    if msg.uid and #(msg.to or {}) > 0 then
      check((not not got[msg]) == (msg.to[1] == "c"), msg.text)
    end
  end
end)

test("recalling a completed answer preserves the other agent's task and last answer", function(h)
  h.say("/add mock_claude:a first")
  h.wait_prompt("a", 1)
  h.done("a", "KEEP")
  h.say("/add mock_codex:b second")
  h.wait_prompt("b", 1)
  h.done("b", "REMOVE")
  check(h.g:recall({ h.g:_answer(2) }))
  h.has("KEEP")
  h.has("/add mock_claude:a first")
  h.lacks("REMOVE")
  h.lacks("Recalled messages are still in")
  for _, agent in ipairs(h.g:agent_list()) do
    check(agent.last_id == (agent.name == "a" and 1 or nil), agent.name)
  end
end)

test("a blank line leaves a repeated mention open, while code or quoted text supplies a task", function(h)
  for _, body in ipairs({ "", "`code`", "> quoted" }) do
    local _, _, _, _, _, _, _, steps = h.group.parse_mentions("@a\n" .. body .. "\n@a next", { "a" })
    check(#steps == (body == "" and 1 or 2), vim.inspect(steps))
  end
end)

test("streaming updates redraw without rewriting task or read state", function(h)
  local saved, read, changed = 0, 0, {}
  local g = h.g
  t.with_stubs(g, {
    _save_tasks = function() saved = saved + 1 end,
    _save_read = function() read = read + 1 end,
    _on_change = function(reason) table.insert(changed, reason) end,
  }, function()
    for _, reason in ipairs({ "stream", "tool_stream", "usage" }) do g:_emit(reason) end
    check(saved == 0 and read == 0)
    g:_emit("state")
    check(saved == 1 and read == 1)
    check(vim.deep_equal(changed, { "stream", "tool_stream", "usage", "state" }))
    g:close()
    g:_emit("stream")
    check(#changed == 4, "a closed channel no longer redraws")
  end)
end)

test("blank restore names cancel a conflict without a warning or a write", function(h)
  local channels = require("huddle.channels")
  local function unexpected() error("restore should have been cancelled") end
  t.with_stubs(channels, {
    archives = function() return { { name = h.group.MAIN, time = "2026-01-02" } } end,
    restore = unexpected,
  }, function()
    t.with_stubs(vim.ui, {
      select = function(items, _, cb) cb(items[1]) end,
      input = function(_, cb) cb("  ") end,
    }, function() commands.select_archived(h.cwd, unexpected) end)
  end)
  vim.wait(20)
  check(#h.notes == 0, vim.inspect(h.notes))
end)

test("a recalled note stays out of new prompts and restored read state", function(h)
  h.say("FORGOTTEN_NOTE")
  check(h.g:recall({ h.last_user() }))
  h.say("/add mock_codex:a check")
  local prompt = h.wait_prompt("a", 1)
  check(not prompt:find("FORGOTTEN_NOTE", 1, true) and not prompt:find('recalled="true"', 1, true), prompt)
  check(not h.g._got[h.g:last_thread("a")][h.g.messages[1]])
  h.done("a", "done")
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  h.open()
  local first = h.g.messages[1]
  check(first.recalled and not h.g._got[h.g:last_thread("a")][first])
end)

test("the final answer keeps both text blocks around a notice", function(h)
  h.say("/add mock_claude:a test")
  h.wait_prompt("a", 1)
  local task = h.running("a")
  h.member("a"):_on_event({ type = "assistant_delta", text = "first" })
  h.member("a"):add_notice("warn", "temporary warning")
  h.done("a", "second")
  check(task.outcome == "done" and task.output == "first\n\nsecond", vim.inspect(task.output))
  check(not task.detail:find("no output", 1, true), task.detail)
end)

test("a running task takes priority over an older blocked one when cancelling by name", function(h)
  h.say("/add mock_claude:a first")
  h.wait_prompt("a", 1)
  h.say("/add mock_codex:b after:a waiting")
  h.say("@b independent")
  local prompt = h.wait_prompt("b", 1)
  has(prompt, "@b independent")
  local choices = h.g:cancellable()
  local b = vim.iter(choices):find(function(item) return item.name == "b" end)
  check(#b.tasks == 1 and b.tasks[1] == h.running("b"), b.text)
end)

test("a clean retry does not report skipped agents or duplicate the answer", function(h)
  h.say("/add mock_codex:a first")
  h.wait_prompt("a", 1)
  h.finish.a("temporary failure")
  t.wait_for(function() return #h.g:retryable() == 1 end, 1000, "retry available")
  h.notes = {}
  h.say("/retry")
  h.wait_prompt("a", 2)
  h.done("a", "recovered")
  check(not table.concat(h.notes, "\n"):find("not retried:", 1, true), vim.inspect(h.notes))
  check(#h.g:retryable() == 0 and #h.g:answers(10) == 1)
end)

test("changing the options of an idle session keeps it out of eviction", function(h)
  h.say("/add mock_codex:a first")
  h.wait_prompt("a", 1)
  local member = h.member("a")
  member.options_changed = true
  t.with_stubs(h.group, { MAX_IDLE = 0 }, function()
    h.done("a", "done")
    check(member.state == "idle" and member.session_id, member.state)
    member.options_changed = nil
    h.g:_stop_idle()
    check(member.state ~= "idle", member.state)
  end)
end)

test("a model with the selected base and an effort suffix needs no warning", function(h)
  h.say("/add mock_agy:a model:gemini-4-neon effort:high first")
  h.wait_prompt("a", 1)
  h.lacks("runs on the model")
  h.lacks("does not list the effort")
end)

test("an explicit reference to a pinned answer keeps its reference marker without a second copy", function(h)
  h.say("/add mock_claude:a first")
  h.wait_prompt("a", 1)
  h.done("a", "PINNED_ANSWER")
  h.say("/pin #r1")
  h.say("/add mock_codex:b check #r1")
  local prompt = h.wait_prompt("b", 1)
  has(prompt, 'referenced="true">\nPINNED_ANSWER')
  check(select(2, prompt:gsub("PINNED_ANSWER", "")) == 1, prompt)
end)
