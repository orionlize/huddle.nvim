---The default keys of chats and channels, pressed as a user does, and what they change.
local t = require("helpers")
local bc = require("huddle")
local config = require("huddle.config")
local util = require("huddle.util")
local view_mod = require("huddle.view")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_stubs = t.with_stubs
local buf_text = t.buf_text

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

---Run fn with a channel in the only window.
local function with_channel(fn)
  t.with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    ---Put the cursor on the first line that matches.
    function h.on(pattern)
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search(pattern, "cW") > 0, "missing: " .. pattern .. "\nin:\n" .. h.text())
    end
    function h.fail(name)
      h.finish[name]({ message = "boom" }, nil)
      wait_for(function() return not h.running(name) end, 1000, name .. " failed")
    end
    function h.reopen()
      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      vim.wait(30)
      h.prompts, h.finish, h.members = {}, {}, {}
      h.open()
    end
    ---What is told after the keys are pressed, and that nothing is sent.
    function h.refuses(keys, why)
      local messages, tasks = #h.g.messages, #h.g._tasks
      h.notes = {}
      press(keys)
      h.noted(why)
      eq({ #h.g.messages, #h.g._tasks }, { messages, tasks }, keys)
    end
    fn(h)
  end)
end

local function with_chat(provider, fn)
  vim.cmd("silent! only")
  local v = bc.open({ provider = provider, cwd = t.root })
  wait_for(function() return v.session.state == "idle" end, 5000, "ready")
  local notes = {}
  local ok, err = pcall(with_stubs, util, { notify = function(m) notes[#notes + 1] = m end }, function() fn(v, notes) end)
  vim.api.nvim_buf_delete(v.buf, { force = true })
  assert_true(ok, tostring(err))
end

run_test("keys: <localleader>r gives a failed task to its agent again, once", function()
  with_channel(function(h)
    h.say("/add mock_claude:a build the thing")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:other something else")
    h.wait_prompt("other", 1)
    h.fail("a")
    h.on("^## a")
    local failed = h.g.turn_of[h.v:_task_range_at(vim.fn.line(".") - 1).block_id]
    press("<localleader>r")
    local prompt = h.wait_prompt("a", 2)
    has(prompt, "build the thing")
    has(prompt, "ended early")
    local again = h.running("a")
    assert_true(again ~= failed and failed.resumed_by == again and #h.g._tasks == 2, "a new task for the old one")
    eq(#h.prompts.other, 1, "the other agent")
    assert_true(h.running("other") ~= nil, "the other agent goes on")

    -- The old title has nothing to retry any more, and the new one not yet.
    h.on("^## a")
    h.refuses("<localleader>r", "has gone on")
    h.v:goto_task(again)
    h.refuses("<localleader>r", "is not over yet")
    h.done("a", "BUILT")
    h.on("^## a · #r1")
    h.refuses("<localleader>r", "is done; send a new message")
    eq(#h.prompts.a, 2, "prompts")
  end)
end)

run_test("keys: <localleader>r on a dropped task also runs what it waits for, and a cancelled one again", function()
  with_channel(function(h)
    h.say("/add mock_claude:a first part\n/add mock_codex:b after:a second part")
    h.wait_prompt("a", 1)
    h.fail("a")
    h.v._open[h.last_user().uid] = true
    h.show_answers()
    eq(#h.g._tasks, 0, "b is dropped")
    local dropped = vim.iter(h.g:retryable()):find(function(task) return task.name == "b" end)
    h.v:goto_task(dropped)
    press("<localleader>r")
    has(h.wait_prompt("a", 2), "first part")
    assert_true(not h.prompts.b, "b still waits")
    h.done("a", "PART ONE")
    has(h.wait_prompt("b", 1), "PART ONE")

    local task = h.running("b")
    h.g:cancel_task(task)
    h.finish.b(nil, { stop_reason = "cancelled" })
    wait_for(function() return not h.running("b") end, 1000, "cancelled")
    h.v:goto_task(task)
    press("<localleader>r")
    has(h.wait_prompt("b", 2), "second part")
    h.done("b", "PART TWO")
  end)
end)

run_test("keys: <localleader>r continues a paused task and those connected to it, and no other", function()
  with_channel(function(h)
    h.say("/add mock_claude:a alpha\n/add mock_codex:b after:a beta")
    h.wait_prompt("a", 1)
    h.say("/add mock_agy:c gamma")
    h.wait_prompt("c", 1)
    h.reopen()
    vim.api.nvim_set_current_buf(h.v.buf)
    eq(#h.g:paused_tasks(), 3, "paused")
    local a = vim.iter(h.g._tasks):find(function(task) return task.name == "a" end)
    h.v:goto_task(a)
    press("<localleader>r")
    has(h.wait_prompt("a", 1), "alpha")
    eq(vim.tbl_map(function(task) return task.name end, h.g:paused_tasks()), { "c" }, "still paused")
    h.done("a", "ALPHA")
    has(h.wait_prompt("b", 1), "ALPHA")
    h.done("b", "BETA")
    assert_true(not h.prompts.c, "the other one is not started")
  end)
end)

run_test("keys: <localleader>r on a failed workflow summary retries the step and updates the same answer", function()
  with_channel(function(h)
    local solo = { steps = { { agent = "writer", prompt = "{goal}" } } }
    with_stubs(config.options.workflows, { solo = solo }, function()
      h.say("/solo draft a note")
      h.wait_prompt("writer", 1)
      h.fail("writer")
      wait_for(function() return h.g:_answer(1) end, 1000, "failed summary")
      local failed = h.g:_answer(1)
      local id, run = failed.id, failed.summary_of
      assert_true(run and failed.outcome == "failed", "the workflow failed")
      h.on("^## Workflow Summary · #r1")
      press("<localleader>r")
      has(h.wait_prompt("writer", 2), "draft a note")
      h.done("writer", "Recovered")
      wait_for(function() return h.g:_answer(1).text == "Recovered" end, 1000, "updated summary")
      local answer = h.g:_answer(1)
      assert_true(answer.id == id and answer.summary_of == run and not answer.outcome, "same summary now successful")
      eq(answer.steps[1].status, "done", "retried step")
      eq(#h.prompts.writer, 2, "one retry")
      assert_true(not h.g:_answer(2) and #h.g:retryable() == 0, "no extra answer or retry")
    end)
  end)
end)

run_test("keys: <localleader>r away from a task says where to go, and does nothing", function()
  with_channel(function(h)
    local hint = "move the cursor to the title of a task that did not finish; /retry retries all of them"
    h.refuses("<localleader>r", hint)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.member("a"):_on_event({ type = "assistant_delta", text = "PARTIAL" })
    h.fail("a")
    h.v:focus_prompt(false)
    h.refuses("<localleader>r", hint)
    h.on("^## You")
    h.refuses("<localleader>r", hint)
    eq(#h.prompts.a, 1, "prompts")

    -- The agent was removed meanwhile.
    h.say("/remove a")
    h.on("^## a")
    h.refuses("<localleader>r", "a was removed from this channel")
  end)
end)

run_test("keys: <CR> and <C-s> send the prompt, and <CR> elsewhere opens, folds, or moves", function()
  with_chat("mock_codex", function(v)
    local sent, finish = {}, nil
    v.session.driver.send_prompt = function(_, text, cb) sent[#sent + 1], finish = text, cb end
    v:append_prompt_text("with enter")
    v:focus_prompt(false)
    press("<CR>")
    eq(sent, { "with enter" })
    eq(v:get_prompt_text(), "", "prompt")
    v.session:_on_event({ type = "tool_call", id = "t", title = "Bash: ls", tool_kind = "execute", status = "completed", raw_output = "OUTPUT" })
    finish(nil, { stop_reason = "end_turn" })
    press("i and insert<C-s>")
    eq(sent[2], "and insert")
    eq(vim.api.nvim_get_mode().mode, "n", "mode")
    finish(nil, { stop_reason = "end_turn" })

    v:render_now()
    vim.fn.cursor(1, 1)
    vim.fn.search("Bash: ls", "cW")
    assert_true(not buf_text(v.buf):find("OUTPUT", 1, true), "folded")
    press("<CR>")
    has(buf_text(v.buf), "OUTPUT")
    press("za")
    assert_true(not buf_text(v.buf):find("OUTPUT", 1, true), "folded again")
    vim.fn.cursor(1, 1)
    press("za")
    press("<CR>")
    eq(vim.fn.line("."), 2, "the usual <CR>")
    eq(#sent, 2, "nothing is sent")
  end)
  with_channel(function(h)
    h.v:append_prompt_text("/add mock_claude:a hello")
    h.v:focus_prompt(false)
    press("<CR>")
    has(h.wait_prompt("a", 1), "hello")
    h.on("^## a")
    press("<CR>")
    eq(vim.api.nvim_get_current_buf(), h.v._logs[h.member("a")].buf, "the log")
  end)
end)

run_test("keys: <localleader>c, <localleader>s, and <C-c> in a chat", function()
  with_chat("mock_codex", function(v, notes)
    local title
    with_stubs(vim.ui, { select = function(_, opts) title = opts.prompt end }, function() press("<localleader>c") end)
    eq(title, "Config option")
    local cancelled, finish = 0, nil
    v.session.driver.send_prompt = function(_, _, cb) finish = cb end
    v.session.driver.cancel = function() cancelled = cancelled + 1 end
    v.session:send_prompt("go")
    press("<C-c>")
    eq(cancelled, 1, "cancelled")
    finish(nil, { stop_reason = "cancelled" })

    v:append_prompt_text("a comment")
    press("<localleader>f")
    eq(notes[#notes], "no edited files in this chat yet")
    local driver = v.session.driver
    press("<localleader>s")
    wait_for(function() return not driver:is_running() end, 3000, "the CLI ends")
    eq(v.session.state, "stopped")
    eq(v:get_prompt_text(), "a comment", "the draft stays")
  end)
end)

run_test("keys: <C-c> in the log of an agent cancels its task in the channel, and nothing after the agent is removed", function()
  with_channel(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b two")
    h.wait_prompt("b", 1)
    local cancelled = {}
    for _, name in ipairs({ "a", "b" }) do
      h.member(name).driver.cancel = function() table.insert(cancelled, name) end
    end
    h.on("^## a")
    press("<CR>")
    local log = view_mod.get(vim.api.nvim_get_current_buf())
    press("<C-c>")
    eq(cancelled, { "a" })
    h.finish.a(nil, { stop_reason = "cancelled" })
    wait_for(function() return not h.running("a") end, 1000, "cancelled")
    h.g:remove_named("a")
    vim.api.nvim_set_current_buf(h.v.buf)
    -- Its log stays open, but there is nothing to cancel.
    assert_true(vim.api.nvim_buf_is_valid(log.buf) and log.session.removed, "the log of a removed agent")
    vim.api.nvim_set_current_buf(log.buf)
    press("<C-c>")
    eq(cancelled, { "a" }, "b goes on")
  end)
end)

run_test("keys: <localleader>i with an empty queue reports why and keeps the draft", function()
  with_channel(function(h)
    h.v:append_prompt_text("\nstill writing")
    h.v:append_prompt_text("next line")
    h.v:focus_prompt(false)
    h.refuses("<localleader>i", "no queued message can be added to a running turn")
    eq(h.v:get_prompt_text(), "\nstill writing\nnext line")
  end)
end)

run_test("keys: <localleader>i distinguishes queued message bodies and leaves the others waiting", function()
  with_channel(function(h)
    h.say("/add mock_claude:a first")
    h.wait_prompt("a", 1)
    local driver, sent = h.member("a").driver, {}
    driver.can_steer = function() return true end
    driver.joins_channel_turn = driver.can_steer
    driver.steer = function(_, text) sent[#sent + 1] = text return true end
    h.go_on("@a second")
    h.go_on("@a third")
    local ids = {}
    for _, item in ipairs(h.v:_title_actions({ block_id = h.g._tasks[2].id })) do
      ids[item.id] = true
    end
    assert_true(ids.edit and ids.send_now and ids.cancel and not ids.ref and not ids.reply, "queued task actions")
    h.v:focus_prompt(false)
    h.refuses("<localleader>i", "several messages are queued; move the cursor to one")
    eq(#sent, 0)
    h.on("^@a second")
    press("<localleader>e")
    eq(h.v:get_prompt_text(), "@a second")
    h.v:submit()
    h.on("^@a second")
    press("<localleader>i")
    eq(#sent, 1)
    has(sent[1], "@a second")
    eq(h.g:sendable_tasks()[1].msg.text, "@a third")
    h.v:focus_prompt(false)
    press("<localleader>i")
    eq(#sent, 2)
    has(sent[2], "@a third")
  end)
end)

run_test("keys: answer actions disappear after removal or recall", function()
  with_channel(function(h)
    h.say("/add mock_claude:a first")
    h.wait_prompt("a", 1)
    local task = h.running("a")
    local function actions()
      h.v:render_now()
      local ids = {}
      for _, item in ipairs(h.v:_title_actions({ block_id = task.id }, true)) do
        ids[item.id] = true
      end
      return ids
    end
    local live = actions()
    assert_true(not live.ref and live.reply and live.cancel)
    h.done("a", "answer")
    local finished = actions()
    assert_true(finished.ref and finished.reply and not finished.cancel)
    h.say("/remove a")
    local removed = actions()
    assert_true(removed.ref and not removed.reply)
    assert_true(h.g:recall({ task.result }))
    local recalled = actions()
    assert_true(not recalled.ref and not recalled.reply and not recalled.recall)
  end)
end)

run_test("keys: <localleader>i, u, and t act on the message at the cursor", function()
  with_channel(function(h)
    h.say("/add mock_agy:slow one")
    h.wait_prompt("slow", 1)
    h.go_on("@slow two")
    local queued = h.g._tasks[2]
    h.v:goto_task(queued)
    h.refuses("<localleader>i", "takes no messages while it is working")
    eq(queued.state, "queued")

    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.go_on("@a more for a")
    local driver, steered = h.member("a").driver, {}
    driver.can_steer = function() return true end
    driver.joins_channel_turn = driver.can_steer
    driver.steer = function(_, text) table.insert(steered, text) return true end
    h.v:goto_task(h.g._tasks[#h.g._tasks])
    press("<localleader>i")
    eq(#steered, 1, "added to the turn")
    has(steered[1], "more for a")
    driver.steer = function() return false, "the CLI is busy" end
    h.go_on("@a even more")
    h.v:goto_task(h.g._tasks[#h.g._tasks])
    h.refuses("<localleader>i", "the CLI is busy")

    h.v:focus_prompt(false)
    h.refuses("<localleader>u", "move the cursor to one of your messages or to an answer")
    h.say("a note to keep")
    h.say("a note that is wrong")
    h.on("^a note that is wrong")
    press("<localleader>u")
    h.lacks("a note that is wrong")
    h.has("a note to keep")
    assert_true(not vim.tbl_contains(h.v:_sent_texts(), "a note that is wrong"), "recalled text stays out of history")

    press("<localleader>t")
    eq(vim.bo.filetype, "huddle-tasks", "the panel")
    has(buf_text(0), "slow")
    press("q")
    eq(vim.api.nvim_get_current_buf(), h.v.buf, "closed")
  end)
end)

run_test("keys: <localleader>z, a, and p say what they need", function()
  with_channel(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.done("a", "ONE")
    h.v:focus_prompt(false)
    h.refuses("<localleader>z", "move the cursor to the title of an agent")
    assert_true(not h.v._focus, "no focus")
    h.refuses("<localleader>a", "move the cursor to a running task or answer title")
    h.on("^## You")
    h.refuses("p", "this is not an answer to a message")

    -- The provider of the agent is not configured any more.
    h.on("^## a · #r1")
    with_stubs(config.options.providers, { mock_claude = false }, function()
      config.options.providers.mock_claude = nil
      h.refuses("<localleader>a", "cannot continue a: its provider is not configured")
    end)
    eq(vim.api.nvim_win_get_config(0).relative, "", "no window")

    -- It is removed while the reply is written: the text is kept.
    press("<localleader>a")
    vim.cmd("stopinsert")
    eq(vim.bo.filetype, "huddle-reply")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "my reply" })
    h.g:remove_named("a")
    h.refuses("<CR>", "a was removed from this channel")
    eq(vim.api.nvim_get_current_line(), "my reply", "the text stays")
    press("q")
  end)
end)
