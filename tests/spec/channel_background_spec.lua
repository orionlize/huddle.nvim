---Background Bot interaction (agent-decided background vs direct card execution):
---complex tasks emit <ack>...</ack> to enter background mode (persistent ack, hidden live progress &
---workflow cards, concurrent ack-linked replies, jump-to-ack, single workflow notification, unread
---reminders, restart persistence, and non-silent failure / cancel / no-output / permission handling),
---while simple tasks omit <ack> and run directly in card/live mode.
local t = require("helpers")
local config = require("huddle.config")
local permission = require("huddle.permission")
local view_mod = require("huddle.view")

local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish, h.members, h.prompts_by_key, h.finish_by_key = {}, {}, {}, {}, {}
  h.open()
end

local function ack_bg(h, name, text)
  h.member(name):_on_event({ type = "assistant_delta", text = "<ack>" .. text .. "</ack>" })
end

run_test("background: simple tasks run directly in card mode without ack; complex tasks switch on <ack>", function()
  with_group(function(h)
    -- 1. Simple single-agent task: no <ack> -> live status in place, no #a1 ack, no reply quote.
    h.say("/add mock_claude:dev 1+1等于几")
    local prompt = h.wait_prompt("dev", 1)
    assert_true(prompt:find("simple or complex", 1, true) ~= nil, prompt)
    assert_true(prompt:find("between <ack> and </ack>", 1, true) ~= nil, prompt)
    h.has("## dev · [log]")
    h.has("Thinking...")
    h.lacks("#a1")

    local dev = h.member("dev")
    dev:_on_event({ type = "tool_call", id = "t1", title = "Read calc.lua", status = "in_progress" })
    h.has("Read calc.lua · 1 tool call")
    dev:_on_event({ type = "tool_call", id = "t1", status = "completed", raw_output = "ok" })
    -- Mentioning <ack> in the final answer after a tool call must NOT trigger background mode or strip text.
    h.done("dev", "<ack>example</ack> 1+1=2")
    h.has("## dev · #r1")
    h.has("<ack>example</ack> 1+1=2")
    h.lacks("#a1")
    h.lacks("┌ 回复")
    h.lacks("┌ Reply to")
    assert_true(h.g:_answer(1).reply_to_ack == nil and h.g:ack_by_id(1) == nil, vim.inspect(h.g.messages))

    -- 2. Empty <ack></ack> does not switch to background mode either.
    h.say("@dev empty tag check")
    h.wait_prompt("dev", 2)
    h.done("dev", "<ack></ack>PLAIN")
    assert_true(h.g:ack_by_id(1) == nil and h.g:_answer(2).reply_to_ack == nil, vim.inspect(h.g.messages))

    -- 3. Complex task: thought block before <ack> still transitions cleanly to background mode.
    h.say("@dev 帮我实现一个预言功能")
    h.wait_prompt("dev", 3)
    dev = h.member("dev")
    dev:_on_event({ type = "thought_delta", text = "this needs several file edits" })
    h.lacks("#a1")
    ack_bg(h, "dev", "收到，我先看预言的需求，做完告诉你。")
    h.has("## dev · #a1")
    h.has("收到，我先看预言的需求，做完告诉你。")
    h.lacks("Thinking...")

    -- Once in background mode, streaming tokens, tool calls, and plans cause zero transcript redraws.
    vim.wait(40)
    local renders, orig_render = 0, h.v.render_now
    h.v.render_now = function(...)
      renders = renders + 1
      return orig_render(...)
    end
    dev:_on_event({ type = "assistant_delta", text = "investigating..." })
    dev:_on_event({ type = "tool_call", id = "t2", title = "Read foo.lua", status = "in_progress" })
    dev:_on_event({ type = "plan", entries = { { content = "step 1", status = "in_progress" } } })
    dev:_on_event({ type = "tool_call", id = "t2", status = "completed", raw_output = "ok" })
    vim.wait(40)
    h.v.render_now = orig_render
    assert_true(renders == 0, "no transcript redraws during background progress: " .. renders)
    h.lacks("investigating")
    h.lacks("Read foo.lua")
    h.lacks("step 1")

    -- Ack message persisted to log with kind="ack", ack_id=1, generated=true.
    local req = h.last_user()
    local ack = h.g:ack_by_id(1)
    assert_true(ack.kind == "ack" and ack.ack_id == 1 and ack.request_uid == req.uid and ack.generated and ack.id == nil, vim.inspect(ack))
    assert_true(not h.group.is_public(ack) and h.group.is_ack(ack), "ack is distinct from answers")

    -- User can keep chatting while dev works in the background.
    h.say("/add mock_codex:reviewer role:reviewer 看看现在的 UI 有什么问题")
    h.wait_prompt("reviewer", 1)
    ack_bg(h, "reviewer", "收到，我先看 UI，检查完通知你。")
    h.has("## reviewer · #a2")

    -- When dev finishes, its reply is appended AFTER reviewer's ack and quotes the request.
    h.done("dev", "预言功能已实现。")
    local text = h.text()
    local pos_ack1 = text:find("## dev · #a1", 1, true)
    local pos_ack2 = text:find("## reviewer · #a2", 1, true)
    local pos_ans3 = text:find("## dev · #r3", 1, true)
    assert_true(pos_ack1 and pos_ack2 and pos_ans3 and pos_ack1 < pos_ack2 and pos_ack2 < pos_ans3, text)
    h.has("┌ 回复你\n│ @dev 帮我实现一个预言功能\n└\n\n预言功能已实现。")

    -- When reviewer finishes, its reply quotes its own request.
    h.done("reviewer", "UI 看起来不错。")
    h.has("## reviewer · #r4")
    h.has("┌ 回复你\n│ /add mock_codex:reviewer role:reviewer 看看现在的 UI 有什么问题\n└\n\nUI 看起来不错。")

    local ans3 = h.g:_answer(3)
    local ans4 = h.g:_answer(4)
    assert_true(ans3.kind == "answer" and ans3.reply_to == req.uid and ans3.reply_to_ack == 1, vim.inspect(ans3))
    assert_true(ans4.kind == "answer" and ans4.reply_to_ack == 2, vim.inspect(ans4))
  end)
end)

run_test("background: mixed multi-agent message keeps simple agents in card and moves complex ones to background", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b,mock_agy:c @a quick1 @b complex @c quick2")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.wait_prompt("c", 1)
    -- Initially all three are in the fan-out card.
    h.has("▸ Agents · 0/3 completed")
    h.lacks("#a1")

    -- b judges its task complex and emits <ack>: b moves to background while a & c stay in a 2-agent card!
    ack_bg(h, "b", "Working on the complex part.")
    h.has("▸ Agents · 0/2 completed")
    h.has("## b · #a1\nWorking on the complex part.")

    -- Simple agents finish inside the card; complex agent finishes at the bottom quoting the request.
    h.done("a", "QUICK_A")
    h.done("c", "QUICK_C")
    h.has("▸ Agents · 2/2 completed")
    h.done("b", "COMPLEX_B")
    h.has("┌ Reply to you\n│ /add mock_claude:a,mock_codex:b,mock_agy:c @a quick1 @b complex @c quick...\n└\n\nCOMPLEX_B")

    -- Mixed layout survives restart cleanly.
    reopen(h)
    h.has("▸ Agents · 2/2 completed")
    h.has("## b · #a1\nWorking on the complex part.")
    h.has("┌ Reply to you")
    h.has("COMPLEX_B")
  end)
end)

run_test("background: the agent writes its ack in chunks, which is saved and is no part of the answer", function()
  with_group(function(h)
    h.say("/add mock_claude:dev fix the login")
    local prompt = h.wait_prompt("dev", 1)
    assert_true(prompt:find("between <ack> and </ack>", 1, true) ~= nil, prompt)
    assert_true(h.g:ack_by_id(1) == nil, "no ack before agent decides")

    -- Nothing of the ack is posted before </ack> completes.
    local dev = h.member("dev")
    dev:_on_event({ type = "assistant_delta", text = "<a" })
    dev:_on_event({ type = "assistant_delta", text = "ck>I'll check\nthe login" })
    h.lacks("#a1")
    h.lacks("I'll check")
    dev:_on_event({ type = "assistant_delta", text = " code first.</ack>\n\nLOGIN_FIXED" })
    h.has("## dev · #a1\nI'll check the login code first.")
    h.lacks("LOGIN_FIXED")

    -- An answer in the same text does not repeat the ack.
    h.done("dev")
    assert_true(h.g:_answer(1).text == "LOGIN_FIXED", vim.inspect(h.g:_answer(1)))
    reopen(h)
    h.has("## dev · #a1\nI'll check the login code first.")
    assert_true(h.g:ack_by_id(1).generated, "saved")

    -- With only an ack, there is no output (status reply posted referencing #a2).
    h.say("@dev again")
    h.wait_prompt("dev", 1)
    h.done("dev", "<ack>Looking again.</ack>")
    h.has("Looking again.")
    assert_true(h.g:_answer(2).status_reply and not h.g:_answer(2).text:find("ack", 1, true), vim.inspect(h.g:_answer(2)))
  end)
end)

run_test("background: <ack> is only cut from an answer if the agent can have been asked for it", function()
  with_group(function(h)
    with_stubs(config.options, { background_bots = false }, function()
      h.say("/add mock_claude:dev show the tag")
      local p = h.wait_prompt("dev", 1)
      assert_true(not p:find("<ack>", 1, true), "no ack hint when background_bots = false")
      h.done("dev", "<ack>sample</ack> is the tag")
      assert_true(h.g:_answer(1).text == "<ack>sample</ack> is the tag", vim.inspect(h.g:_answer(1)))
    end)
    -- What a command of the CLI writes is left alone too.
    assert_true(h.g:send_command("dev", "/context"))
    h.wait_prompt("dev", 2)
    h.done("dev", "<ack>raw</ack> output")
    assert_true(h.g:_answer(2).text == "<ack>raw</ack> output", vim.inspect(h.g:_answer(2)))
  end)
end)

run_test("background: workflow stays in card mode if simple, or switches to background on first step <ack>", function()
  with_group(function(h)
    local wf = {
      two_step = {
        description = "Two step workflow",
        steps = {
          { agent = "first", provider = "mock_claude", prompt = "Step 1: {goal}" },
          { agent = "second", provider = "mock_codex", after = "first", result = true, prompt = "Step 2: {goal}" },
        },
      },
    }
    with_stubs(config.options, { workflows = wf, notify_turn_end = true }, function()
      -- 1. Simple workflow: step 1 omits <ack> -> runs directly in workflow card mode.
      h.say("/two_step quick check")
      local prompt = h.wait_prompt("first", 1)
      assert_true(prompt:find('first agent of the workflow "two_step"', 1, true) ~= nil, prompt)
      h.has("▸ two_step · 0/2")
      h.lacks("#a1")
      h.done("first", "QUICK_ONE")
      prompt = h.wait_prompt("second", 1)
      assert_true(not prompt:find("<ack>", 1, true) and prompt:find("QUICK_ONE", 1, true) ~= nil, prompt)
      h.has("▸ two_step · 1/2")
      h.done("second", "QUICK_FINAL")
      h.has("▸ two_step · 2/2 · ")
      h.has("## Workflow Summary · #r1")
      h.has("QUICK_FINAL")
      h.lacks("#a1")
      h.lacks("┌ Reply to")

      -- 2. Complex workflow: step 1 emits <ack> -> hides card, notifies once at end, marks unread, quotes the command.
      h.say("/two_step build oracle")
      h.wait_prompt("first", 2)
      h.has("▸ two_step · 0/2")
      ack_bg(h, "first", "I'll plan the oracle first.")

      -- One ack, workflow card and step progress hidden for this run.
      h.has("## two_step · #a1\nI'll plan the oracle first.")
      h.lacks("Waiting for first")

      -- Switch away so completion notifications and unread count are tested.
      vim.cmd("enew")
      h.notes = {}
      h.done("first", "STEP_ONE_OUTPUT")
      h.wait_prompt("second", 2)
      vim.wait(40)

      -- Intermediate step must NOT notify or increment unread!
      local notifications = table.concat(h.notes, "\n")
      assert_true(not notifications:find("finished", 1, true), "intermediate step must not notify: " .. notifications)
      assert_true(h.v:unread_count() == 0, "intermediate step must not be unread")

      -- Final step finishes -> single summary replying to #a1, single notification, 1 unread!
      h.done("second", "FINAL_WORKFLOW_RESULT")
      wait_for(function()
        return table.concat(h.notes, "\n"):find("finished", 1, true) ~= nil
      end, 1000, "workflow completion notification")
      local finished_notes = vim.tbl_filter(function(n) return n:find("finished", 1, true) ~= nil end, h.notes)
      assert_true(#finished_notes == 1, "exactly one workflow notification: " .. vim.inspect(finished_notes))
      assert_true(h.v:unread_count() == 1, "one unread workflow result")

      local ch_state = vim.iter(view_mod.channels(h.cwd)):find(function(c) return c.name == "main" end)
      assert_true(ch_state and ch_state.unread == 1, vim.inspect(ch_state))

      -- Switch back to channel: jumps to summary, marks read, and quotes the command.
      vim.api.nvim_set_current_buf(h.v.buf)
      h.has("## Workflow Summary · #r2")
      h.has("┌ Reply to you\n│ /two_step build oracle\n└")
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^┌ Reply to you", "cW") > 0, "workflow quote")
      vim.api.nvim_feedkeys("gf", "xt", false)
      local row = vim.api.nvim_win_get_cursor(0)[1]
      assert_true(vim.api.nvim_buf_get_lines(0, row, row + 1, false)[1] == "/two_step build oracle", "gf goes to the command: " .. h.text())
      h.has("FINAL_WORKFLOW_RESULT")
      assert_true(h.v:unread_count() == 0, "marked read on return")

      -- Only one ack for the backgrounded workflow.
      local acks = vim.tbl_filter(function(m) return h.group.is_ack(m) end, h.g.messages)
      assert_true(#acks == 1 and acks[1].ack_of_run ~= nil, vim.inspect(acks))
    end)
  end)
end)

run_test("background: a message that joins a running task can emit its own ack or promote card to background", function()
  with_group(function(h)
    local function enable_steer(name)
      local d = h.member(name).driver
      d.can_steer = function() return true end
      d.steer = function(_, text)
        d._steered = text
        return true
      end
    end

    -- 1. Joining an already-backgrounded task keeps background mode and accepts a second ack.
    h.say("/add mock_claude:dev one")
    h.wait_prompt("dev", 1)
    enable_steer("dev")
    ack_bg(h, "dev", "First ack.")
    h.say("/reply @dev also two")
    local dev = h.member("dev")
    assert_true(dev.driver._steered and dev.driver._steered:find("between <ack> and </ack>", 1, true) ~= nil, tostring(dev.driver._steered))
    assert_true(h.g:ack_by_id(1).text == "First ack." and h.g:ack_by_id(2) == nil, "no second ack until agent writes it")
    dev:_on_event({ type = "steer_applied", id = h.running("dev").first_id })
    ack_bg(h, "dev", "Second ack.")
    assert_true(h.g:ack_by_id(2).text == "Second ack." and h.g:ack_by_id(1).text == "First ack.", vim.inspect(h.g.messages))
    h.done("dev", "BOTH")
    assert_true(h.g:_answer(1).text == "BOTH", "no ack in the answer: " .. vim.inspect(h.g:_answer(1)))

    -- 2. Joining a card-mode task lets the agent promote it to background mode on <ack>.
    h.say("@dev start simple")
    h.wait_prompt("dev", 2)
    enable_steer("dev")
    h.lacks("#a3")
    h.say("/reply @dev actually refactor the whole module")
    dev = h.member("dev")
    dev:_on_event({ type = "steer_applied", id = h.running("dev").first_id })
    ack_bg(h, "dev", "Got it, moving this refactor to the background.")
    h.has("## dev · #a3\nGot it, moving this refactor to the background.")
    h.done("dev", "REFACTORED")
    h.has("┌ Reply to you\n│ @dev actually refactor the whole module\n└")
  end)
end)

run_test("background: jump from completion reply to the request via gf and to the ack via action menu, surviving restart", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:dev implement feature")
    h.wait_prompt("dev", 1)
    ack_bg(h, "dev", "Got it, implementing the feature.")
    h.say("user note in between")
    h.done("dev", "Feature implemented.")

    local function check_jumps(label)
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      -- gf on any line of the quote jumps to the message of the user, not to the ack.
      for _, pattern in ipairs({ "^┌ Reply to you", "^│ .*implement feature", "^└" }) do
        vim.fn.cursor(1, 1)
        assert_true(vim.fn.search(pattern, "cW") > 0, label .. " quote missing:\n" .. h.text())
        local quote_line = vim.api.nvim_get_current_line()
        vim.api.nvim_feedkeys("gf", "xt", false)
        local row = vim.api.nvim_win_get_cursor(0)[1]
        local at = table.concat(vim.api.nvim_buf_get_lines(0, row - 1, row + 1, false), "\n")
        assert_true(at:find("^## You") ~= nil and at:find("implement feature", 1, true) ~= nil, label .. " gf on quote: " .. at)
        vim.api.nvim_feedkeys(vim.keycode("<C-o>"), "xt", false)
        assert_true(vim.api.nvim_get_current_line() == quote_line, label .. " <C-o> back")
      end

      -- Action menu on the answer title includes "go to ack (#a1)" and jumps to #a1.
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## dev · #r1", "cW") > 0, label .. " answer title")
      with_stubs(vim.ui, {
        select = function(items, _, on_choice)
          local target = vim.iter(items):find(function(item) return item.id == "goto_ack" end)
          assert_true(target ~= nil, label .. " goto_ack missing: " .. vim.inspect(items))
          on_choice(target)
        end,
      }, function()
        h.v:open_actions()
      end)
      assert_true(vim.api.nvim_get_current_line():find("^## dev · #a1") ~= nil, label .. " menu goto_ack")

      -- Action menu on the ack title includes "go to answer (#r1)" and jumps back to #r1.
      with_stubs(vim.ui, {
        select = function(items, _, on_choice)
          local target = vim.iter(items):find(function(item) return item.id == "goto_answer" end)
          assert_true(target ~= nil, label .. " goto_answer missing: " .. vim.inspect(items))
          on_choice(target)
        end,
      }, function()
        h.v:open_actions()
      end)
      assert_true(vim.api.nvim_get_current_line():find("^## dev · #r1") ~= nil, label .. " menu goto_answer")
    end

    check_jumps("live")
    reopen(h)
    check_jumps("after restart")
  end)
end)

run_test("background: failure, cancellation, no-output, and permissions never wait silently", function()
  with_group(function(h)
    -- 1. Permission actively interrupts and disappears after resolution.
    h.say("/add mock_claude:dev do risky thing")
    h.wait_prompt("dev", 1)
    ack_bg(h, "dev", "Starting risky task.")
    h.lacks("Permission Required")
    local answered
    h.g.members.dev:_on_event({
      type = "permission",
      tool_call = { title = "Run deploy.sh" },
      options = { { optionId = "allow", kind = "allow_once", name = "Allow" } },
      respond = function(opt) answered = opt end,
    })
    h.has("### Permission Required\nRun deploy.sh")
    permission.respond(h.g, "allow_once")
    assert_true(answered and answered.optionId == "allow" and #h.g.pending_permissions == 0, "permission resolved")
    h.lacks("Run deploy.sh")

    -- 2. Failure replies to #a1 with reason.
    h.finish.dev({ message = "network timeout" }, nil)
    vim.wait(40)
    h.has("## dev · #r1")
    h.has("┌ Reply to you\n│ /add mock_claude:dev do risky thing\n└")
    h.has("Failed: Prompt failed: network timeout")

    -- 3. No-output completion replies to #a2.
    h.say("@dev silent task")
    h.wait_prompt("dev", 2)
    ack_bg(h, "dev", "Working on silent task.")
    h.done("dev")
    h.has("## dev · #r2")
    h.has("┌ Reply to you\n│ @dev silent task\n└")
    h.has("no output")

    -- 4. Cancellation of a backgrounded task replies to #a3.
    h.say("@dev cancel me")
    h.wait_prompt("dev", 3)
    ack_bg(h, "dev", "Starting cancellable work.")
    h.member("dev").driver.cancel = function() h.finish.dev(nil, { stop_reason = "cancelled" }) end
    h.g:cancel_task(h.running("dev"))
    wait_for(function() return not h.g:is_busy() end, 1000, "cancelled")
    vim.wait(30)
    h.has("┌ Reply to you\n│ @dev cancel me\n└")
    h.has("Cancelled after")

    -- 5. Recalling a user request removes its ack and answer from the channel log too.
    local req = h.g.messages[1]
    assert_true(h.g:recall({ req }), "recalled request")
    local log_text = table.concat(vim.fn.readfile(h.g:path()), "\n")
    assert_true(not log_text:find("do risky thing", 1, true), "request stripped")
    assert_true(not log_text:find("network timeout", 1, true), "failure reply stripped")
    assert_true(h.g:ack_by_id(1).recalled == true, "ack recalled with request")
    h.lacks("## dev · #a1")
  end)
end)

run_test("background: paused task keeps its original ack across restart and replies to it on resume", function()
  with_group(function(h)
    h.say("/add mock_claude:dev long job")
    h.wait_prompt("dev", 1)
    ack_bg(h, "dev", "Running long job.")
    assert_true(h.g._running.dev.ack_id == 1, "linked to #a1")

    reopen(h)
    assert_true(#h.g._tasks == 1 and h.g._tasks[1].ack_id == 1, "ack_id restored across restart")
    h.has("Not finished when Neovim was closed: dev.")

    h.say("/retry dev")
    local p = h.wait_prompt("dev", 1)
    assert_true(not p:find("between <ack> and </ack>", 1, true), "already acked before pause")
    h.done("dev", "RESUMED_OK")
    h.has("┌ Reply to you\n│ /add mock_claude:dev long job\n└")
    h.has("RESUMED_OK")
    assert_true(h.g:_answer(1).reply_to_ack == 1, vim.inspect(h.g:_answer(1)))
  end)
end)

run_test("background: after restart, finished ack does not cancel another running task and keeps ref/log", function()
  with_group(function(h)
    h.say("/add mock_claude:dev finish me")
    h.wait_prompt("dev", 1)
    ack_bg(h, "dev", "Finishing dev task.")
    h.done("dev", "DONE_DEV")

    reopen(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_codex:other keep running")
    h.wait_prompt("other", 1)

    -- Cursor on finished #a1 after restart: cancel must NOT cancel `other`.
    h.v:render_now()
    vim.fn.cursor(1, 1)
    assert_true(vim.fn.search("^## dev · #a1", "cW") > 0, "missing #a1:\n" .. h.text())
    h.notes = {}
    h.v:cancel_at_cursor()
    h.noted("this task is already over")
    assert_true(h.running("other") ~= nil, "other task must still be running")

    -- Refer (`#`) on finished #a1 after restart inserts #r1 into prompt.
    h.v:clear_prompt()
    vim.fn.cursor(1, 1)
    assert_true(vim.fn.search("^## dev · #a1", "cW") > 0, "missing #a1")
    h.v:refer_at_cursor()
    assert_true(h.v:get_prompt_text():find("#r1", 1, true) ~= nil, "prompt has #r1: " .. h.v:get_prompt_text())

    -- Log (`<CR>`) on finished #a1 after restart resolves the task (not a silent no-op).
    vim.fn.cursor(1, 1)
    assert_true(vim.fn.search("^## dev · #a1", "cW") > 0, "missing #a1")
    assert_true(h.v:open_log_at_cursor() == true, "open_log_at_cursor handled finished #a1 after restart")

    h.done("other", "OTHER_DONE")
  end)
end)

run_test("background: failed task with dependent task notifies failure of primary agent at ERROR level", function()
  with_group(function(h)
    local notified = {}
    local orig_notify = vim.notify
    vim.notify = function(msg, level)
      notified[#notified + 1] = { msg = msg, level = level }
      orig_notify(msg, level)
    end
    local ok, err = pcall(function()
      with_stubs(config.options, { notify_turn_end = true }, function()
        h.say("/add mock_claude:dev step one\n/add mock_codex:rev after:dev step two")
        h.wait_prompt("dev", 1)
        ack_bg(h, "dev", "Starting step one.")
        -- Hide the channel so turn_end notifications fire.
        vim.cmd("enew")
        notified = {}
        h.finish.dev({ message = "boom" }, nil)
        wait_for(function()
          return vim.iter(notified):any(function(n) return n.msg:find("failed", 1, true) ~= nil end)
        end, 1000, "dev failed notification")
        local turn_notes = vim.tbl_filter(function(n) return n.msg:find(":Huddle next", 1, true) ~= nil end, notified)
        assert_true(#turn_notes == 1, "single turn_end notification: " .. vim.inspect(turn_notes))
        assert_true(turn_notes[1].msg:find("dev", 1, true) ~= nil and turn_notes[1].msg:find("failed", 1, true) ~= nil, vim.inspect(turn_notes[1]))
        assert_true(turn_notes[1].level == vim.log.levels.ERROR, "ERROR level: " .. vim.inspect(turn_notes[1]))
      end)
    end)
    vim.notify = orig_notify
    assert_true(ok, tostring(err))
  end)
end)

run_test("background: joining a running task links first ack for cancel, answer lookup, and restart", function()
  with_group(function(h)
    local function enable_steer(name)
      local d = h.member(name).driver
      d.can_steer = function() return true end
      d.steer = function() return true end
    end

    -- 1. Cancelling from #a1 while joined #a2 is running cancels the live work.
    h.say("/add mock_claude:dev first job")
    h.wait_prompt("dev", 1)
    ack_bg(h, "dev", "Starting first job.")
    enable_steer("dev")
    h.member("dev").driver.cancel = function() h.finish.dev(nil, { stop_reason = "cancelled" }) end
    h.say("/reply @dev also do two")
    h.member("dev"):_on_event({ type = "steer_applied", id = h.running("dev").first_id })
    ack_bg(h, "dev", "Adding job two.")
    assert_true(h.g._last_ack_id == 2, "join posted #a2")
    assert_true(h.g:task_of_ack(1) == h.running("dev"), "task_of_ack(1) follows resumed_by")

    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.cursor(1, 1)
    assert_true(vim.fn.search("^## dev · #a1", "cW") > 0, "missing #a1")
    h.v:cancel_at_cursor()
    wait_for(function() return not h.g:is_busy() end, 1000, "joined task cancelled via #a1")

    -- 2. When a joined task finishes, both its original ack and join ack resolve to the final answer, surviving restart.
    h.say("@dev start second")
    h.wait_prompt("dev", 2)
    ack_bg(h, "dev", "Starting second.")
    enable_steer("dev")
    local first_ack = h.g._last_ack_id
    h.say("/reply @dev extra detail")
    h.member("dev"):_on_event({ type = "steer_applied", id = h.running("dev").first_id })
    ack_bg(h, "dev", "Including extra detail.")
    local join_ack = h.g._last_ack_id
    assert_true(join_ack == first_ack + 1, "joined ack created")
    h.done("dev", "JOINED_ANSWER")

    local function check_joined(label)
      local ans1 = h.g:answer_of_ack(first_ack)
      local ans2 = h.g:answer_of_ack(join_ack)
      assert_true(ans1 ~= nil and ans1 == ans2 and ans1.result.text == "JOINED_ANSWER", label .. " answer_of_ack: " .. vim.inspect({ ans1, ans2 }))

      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## dev · #a" .. first_ack, "cW") > 0, label .. " missing first ack")
      with_stubs(vim.ui, {
        select = function(items, _, on_choice)
          local target = vim.iter(items):find(function(item) return item.id == "goto_answer" end)
          assert_true(target ~= nil, label .. " goto_answer missing on first ack: " .. vim.inspect(items))
          on_choice(target)
        end,
      }, function()
        h.v:open_actions()
      end)
      assert_true(vim.api.nvim_get_current_line():find("^## dev · #r" .. ans1.reply_id) ~= nil, label .. " jumped to answer")
    end

    check_joined("live")
    reopen(h)
    check_joined("after restart")
  end)
end)

run_test("background: paused task and paused workflow can be resumed from their ack via retry key and action menu", function()
  with_group(function(h)
    -- 1. Single agent paused task resumed from #a1 via retry_at_cursor() and action menu.
    h.say("/add mock_claude:dev long task")
    h.wait_prompt("dev", 1)
    ack_bg(h, "dev", "Working on long task.")
    reopen(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.cursor(1, 1)
    assert_true(vim.fn.search("^## dev · #a1", "cW") > 0, "missing #a1")

    -- Action menu on paused ack offers "resume" and resumes the task.
    with_stubs(vim.ui, {
      select = function(items, _, on_choice)
        local target = vim.iter(items):find(function(item) return item.id == "retry" and item.label == "resume" end)
        assert_true(target ~= nil, "resume missing on paused ack: " .. vim.inspect(items))
        on_choice(target)
      end,
    }, function()
      h.v:open_actions()
    end)
    h.wait_prompt("dev", 1)
    h.done("dev", "RESUMED_FROM_MENU")
    h.has("RESUMED_FROM_MENU")

    -- 2. Pause again and resume directly via retry_at_cursor() on #a2.
    h.say("@dev second long task")
    h.wait_prompt("dev", 2)
    ack_bg(h, "dev", "Working on second long task.")
    reopen(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.cursor(1, 1)
    assert_true(vim.fn.search("^## dev · #a2", "cW") > 0, "missing #a2")
    h.v:retry_at_cursor()
    h.wait_prompt("dev", 1)
    h.done("dev", "RESUMED_FROM_KEY")
    h.has("RESUMED_FROM_KEY")

    -- 3. Paused workflow resumed from its workflow ack via retry_at_cursor().
    local wf = {
      mini = {
        description = "Mini workflow",
        steps = { { agent = "worker", provider = "mock_codex", prompt = "{goal}" } },
      },
    }
    with_stubs(config.options, { workflows = wf }, function()
      h.say("/mini build it")
      h.wait_prompt("worker", 1)
      ack_bg(h, "worker", "Running mini workflow.")
      reopen(h)
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## mini · #a3", "cW") > 0, "missing workflow ack #a3")
      h.v:retry_at_cursor()
      h.wait_prompt("worker", 1)
      h.done("worker", "WORKFLOW_RESUMED")
      h.has("WORKFLOW_RESUMED")
    end)
  end)
end)

run_test("background: <CR> on the ack of a workflow opens the log of a step", function()
  with_group(function(h)
    local wf = {
      two_step = {
        description = "Two step workflow",
        steps = {
          { agent = "first", provider = "mock_claude", prompt = "Step 1: {goal}" },
          { agent = "second", provider = "mock_codex", after = "first", result = true, prompt = "Step 2: {goal}" },
        },
      },
    }
    local offered, pick
    local function press()
      offered = nil
      h.v:show()
      h.v:render_now()
      assert_true(h.v:goto_ack(1), "ack is shown")
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
      return vim.api.nvim_get_current_buf()
    end
    with_stubs(config.options, { workflows = wf }, function()
      with_stubs(vim.ui, {
        select = function(items, opts, cb)
          offered = vim.tbl_map(opts.format_item, items)
          cb(items[pick])
        end,
      }, function()
        h.say("/two_step build oracle")
        h.wait_prompt("first", 1)
        ack_bg(h, "first", "Building the oracle.")
        local first = h.member("first")
        local buf = press()
        assert_true(offered == nil and buf == h.v._logs[first].buf, "the only started step opens directly")

        first:_on_event({ type = "session", session_id = "s-first" })
        h.done("first", "STEP_ONE_OUTPUT")
        h.wait_prompt("second", 1)
        pick = 2
        buf = press()
        assert_true(vim.deep_equal(offered, { "first · done", "second · running" }), vim.inspect(offered))
        assert_true(buf == h.v._logs[h.member("second")].buf, "log of the running step")
        pick = 1
        assert_true(press() == h.v._logs[first].buf, "log of the finished step")
        pick = nil
        assert_true(press() == h.v.buf, "stays in the channel if nothing is selected")

        h.done("second", "FINAL_WORKFLOW_RESULT")
        h.has("## Workflow Summary · #r1")
        pick = 1
        assert_true(press() == h.v._logs[first].buf, "also when the workflow is over")

        h.v:show()
        reopen(h)
        pick = 2
        press()
        assert_true(offered and #offered == 2, "also after a restart: " .. vim.inspect(offered) .. vim.inspect(h.notes))
        assert_true(vim.api.nvim_get_current_buf() ~= h.v.buf, "saved log opens after a restart")
      end)
    end)
  end)
end)

run_test("background: ack written before a joined message is applied is kept and stripped, with or without a tool call", function()
  with_group(function(h)
    local function enable_steer(name)
      local d = h.member(name).driver
      d.can_steer = function() return true end
      d.steer = function() return true end
    end

    -- 1. join -> ack -> steer_applied (no tool call in between): ack is posted for the first request and stripped from the answer.
    h.say("/add mock_claude:dev refactor the parser")
    h.wait_prompt("dev", 1)
    local first_uid = h.last_user().uid
    enable_steer("dev")
    h.say("/reply @dev also add tests")
    local dev = h.member("dev")
    ack_bg(h, "dev", "Will refactor, then report.")
    h.has("## dev · #a1\nWill refactor, then report.")
    assert_true(h.g:ack_by_id(1).request_uid == first_uid, vim.inspect(h.g:ack_by_id(1)))
    dev:_on_event({ type = "steer_applied", id = h.running("dev").first_id })
    h.done("dev", "FINAL")
    local ans1 = h.g:_answer(1)
    assert_true(ans1.reply_to_ack == 1 and ans1.text == "FINAL", vim.inspect(ans1))
    h.has("┌ Reply to you\n│ @dev also add tests\n└\n\nFINAL")

    -- 2. join -> ack -> tool_call -> steer_applied -> optional second ack for the joined message.
    h.say("@dev migrate storage")
    h.wait_prompt("dev", 2)
    local second_uid = h.last_user().uid
    enable_steer("dev")
    h.say("/reply @dev update docs too")
    local join_uid = h.last_user().uid
    dev = h.member("dev")
    ack_bg(h, "dev", "Starting storage migration.")
    assert_true(h.g:ack_by_id(2).request_uid == second_uid, vim.inspect(h.g:ack_by_id(2)))
    dev:_on_event({ type = "tool_call", id = "t1", title = "Read store.lua", status = "completed" })
    dev:_on_event({ type = "steer_applied", id = h.running("dev").first_id })
    ack_bg(h, "dev", "Will update docs as well.")
    assert_true(h.g:ack_by_id(3).request_uid == join_uid, vim.inspect(h.g:ack_by_id(3)))
    h.done("dev", "MIGRATED_AND_DOCUMENTED")
    local ans2 = h.g:_answer(2)
    assert_true(ans2.reply_to_ack == 3 and ans2.text == "MIGRATED_AND_DOCUMENTED", vim.inspect(ans2))
    assert_true(h.g:answer_of_ack(2) == h.g:answer_of_ack(3), "both acks link to final answer")

    -- 3. join -> tool_call in older part (no ack) -> steer_applied -> joined message can still emit ack.
    h.say("@dev quick check")
    h.wait_prompt("dev", 3)
    enable_steer("dev")
    h.say("/reply @dev actually rewrite it completely")
    local third_join_uid = h.last_user().uid
    dev = h.member("dev")
    dev:_on_event({ type = "tool_call", id = "t2", title = "Read a.lua", status = "completed" })
    assert_true(h.g:ack_by_id(4) == nil, "no ack from older part")
    dev:_on_event({ type = "steer_applied", id = h.running("dev").first_id })
    ack_bg(h, "dev", "Moving the full rewrite to background.")
    assert_true(h.g:ack_by_id(4).request_uid == third_join_uid, vim.inspect(h.g:ack_by_id(4)))
    h.done("dev", "REWRITTEN")
    assert_true(h.g:_answer(3).reply_to_ack == 4 and h.g:_answer(3).text == "REWRITTEN", vim.inspect(h.g:_answer(3)))
  end)
end)

run_test("background: workflow whose first step runs without an agent lets the first real agent decide", function()
  with_group(function(h)
    local wf = {
      skip_first = {
        description = "First step answered without an agent",
        steps = {
          {
            agent = "prep",
            provider = "mock_claude",
            prompt = "{goal}",
            input = function()
              return nil, nil, "PRECOMPUTED"
            end,
          },
          { agent = "worker", provider = "mock_codex", after = "prep", result = true, prompt = "Work on: {goal}" },
        },
      },
    }
    with_stubs(config.options, { workflows = wf }, function()
      h.say("/skip_first complex job")
      local first_uid = h.g.messages[1].uid
      local p = h.wait_prompt("worker", 1)
      assert_true(p:find('first agent of the workflow "skip_first"', 1, true) ~= nil, p)
      ack_bg(h, "worker", "Running the complex job in background.")
      h.has("## skip_first · #a1\nRunning the complex job in background.")
      assert_true(h.g:ack_by_id(1).request_uid == first_uid, vim.inspect(h.g:ack_by_id(1)))
      h.done("worker", "JOB_DONE")
      h.has("## Workflow Summary · #r1")
      h.has("┌ Reply to you\n│ /skip_first complex job\n└")
      h.has("JOB_DONE")
    end)
  end)
end)
