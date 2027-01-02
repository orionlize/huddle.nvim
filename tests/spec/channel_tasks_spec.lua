local t = require("helpers")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group

-- Hold startup until more work has been queued, without relying on CLI timing.
local function hold_start(g)
  local new_member = g._new_member
  local ready
  g._new_member = function(...)
    local m, err = new_member(...)
    g._new_member = new_member
    m.driver.start = function(_, _, cb) ready = cb end
    return m, err
  end
  return function(err) ready(err) end
end

run_test("channel: tasks wait for other agents", function()
  with_group(function(h)
    h.show_answers()
    local g, parse = h.g, h.group.parse_mentions
    local _, after = parse("@mock_claude fix, @mock_codex after:mock_claude,@mock_agy review")
    assert_true(vim.deep_equal(after, { mock_claude = {}, mock_codex = { "mock_claude", "mock_agy" } }), vim.inspect(after))
    local names
    names, after = parse("after:mock_agy @mock_claude @mock_codex go hereafter:mock_claude")
    assert_true(#names == 2 and vim.deep_equal(after, { mock_claude = {}, mock_codex = {} }), vim.inspect(after))
    h.say("/add mock_agy")
    h.say("after:mock_agy#01 @mock_agy#01 go")
    h.noted("put after: behind the agent")
    assert_true(not g:is_busy(), "not sent")

    -- The user names the dependency.
    h.say("/add mock_claude,mock_codex @mock_claude fix, @mock_codex after:mock_claude review")
    h.wait_prompt("mock_claude#01", 1)
    h.has("## mock_codex#01\nWaiting for mock_claude#01\n")
    assert_true(h.prompts["mock_claude#01"][1]:find("- mock_codex#01 (waiting for you to finish)", 1, true) ~= nil, h.prompts["mock_claude#01"][1])
    -- Unrelated work does not have to wait, and leaves the waiting task alone.
    h.say("/add mock_codex what time is it?")
    local p = h.wait_prompt("mock_codex#02", 1)
    assert_true(not p:find("@mock_claude fix, @mock_codex", 1, true) or p:find("- mock_codex#01 (waiting for mock_claude#01)", 1, true) ~= nil, p)
    h.done("mock_codex#02", "noon")
    assert_true(not h.prompts["mock_codex#01"], "still waiting")
    h.done("mock_claude#01", "FIXED")
    p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find('needs_reply="true">\n/add mock_claude,mock_codex @mock_claude fix', 1, true) and p:find(">\nFIXED\n", 1, true), p)
    h.done("mock_codex#01", "looks good")

    -- An agent is told what others do, but only the user decides who waits.
    h.go_on("@mock_claude#01 refactor")
    h.wait_prompt("mock_claude#01", 2)
    h.go_on("@mock_codex#01 document the refactoring")
    p = h.wait_prompt("mock_codex#01", 2)
    assert_true(p:find("- mock_claude#01 (in progress): @mock_claude#01 refactor", 1, true) and not p:find("WAIT_FOR", 1, true), p)
    h.done("mock_codex#01", "WAIT_FOR: mock_claude#01")
    assert_true(not g._running["mock_codex#01"] and g.messages[#g.messages].text == "WAIT_FOR: mock_claude#01", "an answer like any other")
    h.done("mock_claude#01", "REFACTORED")

    -- Circles are refused, and work is not built on something that failed.
    h.v:clear_prompt()
    h.say("@mock_claude#01 after:mock_codex#01 a @mock_codex#01 after:mock_claude#01 b")
    assert_true(not g:is_busy() and h.v:get_prompt_text():find("after:", 1, true), "a circle should not be sent")
    h.go_on("@mock_claude#01 x @mock_codex#01 after:mock_claude#01 y")
    h.wait_prompt("mock_claude#01", 3)
    h.finish["mock_claude#01"]({ message = "boom" }, nil)
    vim.wait(30)
    h.has("Not run: mock_claude#01 did not finish.")
    assert_true(#h.prompts["mock_codex#01"] == 2 and not g:is_busy(), "dependent task should not run")
  end)
end)

run_test("channel: after: a topic waits for its tasks only, also of the same message", function()
  with_group(function(h)
    h.show_answers()
    local g = h.g
    -- The number of a topic that this message opens can be used in it.
    h.say("/add mock_codex,mock_claude @mock_codex review @mock_claude after:mock_codex#1 commit")
    h.wait_prompt("mock_codex#01", 1)
    h.has("## mock_claude#01\nWaiting for mock_codex#01\n")
    assert_true(not h.prompts["mock_claude#01"], "claude should wait")
    h.done("mock_codex#01", "REVIEWED")
    assert_true(h.wait_prompt("mock_claude#01", 1):find("REVIEWED", 1, true) ~= nil, "output of the dependency")
    h.done("mock_claude#01", "ok")

    -- Only what comes before it can be waited for.
    h.say("/add mock_codex @mock_claude#1 after:mock_codex#2 c @mock_codex b @mock_codex#1 a")
    h.noted("mock_claude#01 waits for mock_codex#02, whose task comes later in the message")
    assert_true(not g:is_busy() and not g.topics["mock_codex#02"], "not sent")
    h.say("/add mock_codex @mock_codex b @mock_codex#1 a @mock_claude#1 after:mock_codex#2 c")
    h.wait_prompt("mock_codex#01", 2)
    h.wait_prompt("mock_codex#02", 1)
    h.done("mock_codex#01", "A")
    assert_true(#h.prompts["mock_claude#01"] == 1, "claude waits for the second topic")
    h.done("mock_codex#02", "B")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "ok")

    -- A topic that waits itself can be waited for.
    h.say("/add mock_agy,mock_codex,mock_claude @mock_agy x @mock_codex after:mock_agy y @mock_claude after:mock_codex#3 z")
    h.wait_prompt("mock_agy#01", 1)
    assert_true(not h.prompts["mock_claude#02"] and not h.prompts["mock_codex#03"], "both should wait")
    h.done("mock_agy#01", "X")
    h.wait_prompt("mock_codex#03", 1)
    assert_true(not h.prompts["mock_claude#02"], "claude should still wait")
    h.done("mock_codex#03", "Y")
    h.wait_prompt("mock_claude#02", 1)
    h.done("mock_claude#02", "Z")

    -- A real circle is refused, and nothing is changed by the refusal.
    h.go_on("@mock_codex#1 c @mock_claude#1 after:mock_codex#1 b")
    h.wait_prompt("mock_codex#01", 3)
    h.done("mock_codex#01", "c")
    h.wait_prompt("mock_claude#01", 3)
    h.done("mock_claude#01", "b")
    h.say("/add mock_codex,mock_claude @mock_codex after:mock_claude review @mock_claude after:mock_codex#4 fix")
    assert_true(not g:is_busy() and h.v:get_prompt_text() ~= "", "a real circle should be refused")
    h.say("/add mock_codex next")
    h.wait_prompt("mock_codex#04", 1)
    h.done("mock_codex#04", "ok")
    assert_true(not g:is_busy(), "all done")
  end)
end)

run_test("channel: after: names in a list never start agents", function()
  with_group(function(h)
    local g = h.g
    local function parse(text)
      local names, after, _, _, invalid = h.group.parse_mentions(text)
      return { names, after.mock_codex, invalid }
    end
    local function expect(text, deps, invalid, names)
      local got = parse(text)
      assert_true(vim.deep_equal(got, { names or { "mock_codex" }, deps, invalid or {} }), text .. ": " .. vim.inspect(got))
    end
    expect("@mock_codex after:typo,@mock_claude x", { "mock_claude" }, { "typo" })
    expect("@mock_codex after:mock_claude,@typo,@mock_agy x", { "mock_claude", "mock_agy" }, { "typo" })
    expect("@mock_codex after:mock_claude,,@mock_agy, x", { "mock_claude", "mock_agy" })
    expect("@mock_codex after:,@mock_claude x", { "mock_claude" })
    expect("@mock_codex after:mock_claude#0,@mock_agy x", { "mock_agy" }, { "mock_claude#0" })
    expect("@mock_codex after:mock_claude#12345 x", {}, { "mock_claude#12345" })
    -- Text may follow the comma, and other uses of `after:` are left alone.
    expect("@mock_codex after:mock_claude,提交 @mock_agy", { "mock_claude" }, {}, { "mock_codex", "mock_agy" })
    expect("@mock_codex use after:content-none, after:2026-01-01", {})

    h.say("/add mock_codex after:typo,@mock_claude x")
    assert_true(not g:is_busy() and #g.messages == 0 and h.v:get_prompt_text():find("typo", 1, true), "should be refused and kept")
    wait_for(function() return #h.notes > 0 end, 1000, "a reason")
    assert_true(table.concat(h.notes, "\n"):find("unknown agent in after: typo", 1, true) ~= nil, vim.inspect(h.notes))
    h.say("note after:typo,mock_claude")
    assert_true(#g.messages == 1 and not g:is_busy(), "a note starts nobody, so it is fine")

    -- Accept a completion at `|`, then send the result.
    local function accept(text, label)
      local col0 = text:find("|", 1, true) - 1
      local line, res = text:gsub("|", "", 1), nil
      require("huddle.completion").get_completions(g, line, 0, col0, function(r) res = r end)
      wait_for(function() return res end, 5000, "completion")
      for _, item in ipairs(res.items) do
        if item.label == label then
          local range = item.textEdit.range
          return line:sub(1, range.start.character) .. item.textEdit.newText .. line:sub(range["end"].character + 1)
        end
      end
    end
    h.say("/add mock_claude work")
    h.wait_prompt("mock_claude#01", 1)
    for text, want in pairs({
      ["@mock_codex after:mock_c|laude go"] = "@mock_codex after:mock_claude#01 go",
      ["@mock_codex after:@mock_c|laude,mock_agy go"] = "@mock_codex after:@mock_claude#01,mock_agy go",
      ["@mock_codex after:mock_agy,,m|ock_claude#1. Go"] = "@mock_codex after:mock_agy,,mock_claude#01. Go",
      ["@mock_codex after:|@mock_agy go"] = "@mock_codex after:mock_claude#01 go",
      ["@mock_codex after:|review"] = "@mock_codex after:mock_claude#01review",
      ["@mock_codex after:mock_c|提交"] = "@mock_codex after:mock_claude#01提交",
    }) do
      local got = accept(text, "mock_claude#01")
      assert_true(got == want, text .. ": " .. tostring(got))
    end
    assert_true(accept("@mock_codex after:typo,@mock_c|", "mock_claude") == nil, "nothing to offer in a list that is refused")
    assert_true(accept("@mock_codex after:typo,@mock_c|", "@mock_claude") == nil, "and no mention")

    h.say(accept("/add mock_codex after:,@mock_c|laude go", "mock_claude#01"))
    assert_true(vim.deep_equal(h.last_user().to, { "mock_codex#01" }), "only codex gets a task")
    h.has("## mock_codex#01\nWaiting for mock_claude#01\n")
    assert_true(not g.members["mock_claude#02"] and not g.members["mock_codex#01"], "nobody should start")
    h.done("mock_claude#01", "WORKED")
    assert_true(h.wait_prompt("mock_codex#01", 1):find("WORKED", 1, true) ~= nil, "output of the dependency")
    h.done("mock_codex#01", "ok")
  end)
end)

run_test("channel: after: completes agents that can be waited for", function()
  with_group(function(h)
    local g = h.g
    local src = require("huddle.completion.blink").new()
    ---@return table<string, string> status by label, table[] items
    local function complete(v, text)
      v:clear_prompt()
      v:append_prompt_text((text:gsub("|", "", 1)))
      local lines = vim.split(text, "\n")
      local first = vim.api.nvim_buf_line_count(v.buf) - #lines
      for i, line in ipairs(lines) do
        local col = line:find("|", 1, true)
        if col then
          local res
          src:get_completions({ bufnr = v.buf, cursor = { first + i, col - 1 }, line = (line:gsub("|", "", 1)) }, function(r) res = r end)
          wait_for(function() return res end, 5000, "completion")
          v:clear_prompt()
          local out = {}
          for _, item in ipairs(res.items) do
            out[item.label] = item.labelDetails and item.labelDetails.description or ""
          end
          return out, res.items
        end
      end
    end
    local function expect(text, want, v)
      local got = complete(v or h.v, text)
      assert_true(vim.deep_equal(got, want), text .. ": " .. vim.inspect(got))
    end

    local _, mentions = complete(h.v, "/add mock_c|")
    local found = 0
    for _, item in ipairs(mentions) do
      found = found + (vim.startswith(item.label, "mock_c") and 1 or 0)
      assert_true(item.kind ~= 2 and item.kind ~= 3, "blink.cmp adds brackets after functions: " .. item.label)
    end
    assert_true(found >= 2, "providers should be offered")

    -- Nobody works: only agents that the message mentions before it, but not the one that waits.
    expect("@mock_claude after:|", {})
    expect("/add mock_claude:a, mock_codex:b\n@a x\n@b after:|", { a = "in this message" })
    expect("/add mock_claude:评审, mock_codex:b\n@评审 x\n@b after：评|", { ["评审"] = "in this message" })
    expect("@mock_claude fix\n@mock_codex after:| review\n@mock_agy x", { mock_claude = "in this message" })
    -- Unless it was mentioned before too, on the same line or above.
    expect("@mock_claude fix， @mock_claude after:|, commit", { mock_claude = "in this message" })
    expect("@mock_claude fix\n@mock_codex x\n@mock_claude after:|", { mock_claude = "in this message", mock_codex = "in this message" })
    expect("@mock_claude after:| x @mock_claude y", {})
    expect("> after:|", {})

    h.say("/add mock_claude first job")
    h.wait_prompt("mock_claude#01", 1)
    g.members["mock_claude#01"]:_on_event({ type = "tool_call", id = "t", title = "Read a.lua", status = "in_progress" })
    local _, items = complete(h.v, "@mock_codex after:@mock_c|")
    assert_true(#items == 1 and items[1].label == "mock_claude#01" and items[1].labelDetails.description == "Read a.lua · 1 tool call", vim.inspect(items))
    assert_true(items[1].documentation.value == "mock_claude#01: /add mock_claude first job", items[1].documentation.value)
    assert_true(items[1].kind == 18, "blink.cmp adds brackets after functions: " .. tostring(items[1].kind))
    local range = items[1].textEdit.range
    assert_true(range.start.character == #"@mock_codex after:@" and range["end"].character == #"@mock_codex after:@mock_c", vim.inspect(range))
    -- Its own earlier tasks can be waited for too.
    expect("请@mock_claude#01，after:|", { ["mock_claude#01"] = "Read a.lua · 1 tool call" })

    h.say("/add mock_claude second job")
    h.wait_prompt("mock_claude#02", 1)
    h.say("/add mock_codex after:mock_claude#02 check")
    expect("@mock_agy after:|", {
      ["mock_claude#01"] = "Read a.lua · 1 tool call",
      ["mock_claude#02"] = "Thinking...",
      ["mock_codex#01"] = "Waiting for mock_claude#02",
    })
    expect("@mock_agy after:mock_claude#01,mock_codex#01,|", {
      ["mock_claude#02"] = "Thinking...",
    })

    -- It works in a log, whose prompts go to the group; other text and other chats are left alone.
    local log = h.v._logs[g.members["mock_claude#02"]]
    assert_true(complete(log, "after:|")["mock_codex#01"] == "Waiting for mock_claude#02", "completion in a log")
    for _, text in ipairs({ "hereafter:|", "after: |", "after:mock_codex#01 now,|", "note:|" }) do
      expect(text, {})
    end
    vim.api.nvim_set_current_buf(h.v.buf)
    assert_true(vim.tbl_contains(src:get_trigger_characters(), ":"), "colon should open the menu in a group")
    vim.cmd("enew")
    assert_true(not vim.tbl_contains(src:get_trigger_characters(), ":"), "but not elsewhere")

    h.done("mock_claude#02", "ok")
    h.done("mock_claude#01", "ok")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "ok")
    expect("@mock_agy after:|", {})
  end)
end)

run_test("channel: agent replies mentioning others and duplicate mentions", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude check")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "Maybe ask /add mock_codex and @mock_agy after:mock_codex about this.")
    assert_true(not g:is_busy(), "agent reply must not queue new tasks")
    assert_true(not g.members["mock_codex#01"] and not g.members["mock_agy#01"], "agent reply must not start mentioned agents")

    -- Repeating the exact same mention creates one task.
    h.say("@mock_claude#01 @mock_claude#01 once")
    h.wait_prompt("mock_claude#01", 2)
    assert_true(not g.members["mock_claude#02"], "exact duplicate mention should not open a second session")
    h.done("mock_claude#01", "ONE")

    -- A plain mention and a numbered one are two tasks: one in a new topic, one in the old.
    h.say("/add mock_claude @mock_claude#01 both")
    local p1 = h.wait_prompt("mock_claude#01", 3)
    local p2 = h.wait_prompt("mock_claude#02", 1)
    assert_true(p1:find("both", 1, true) ~= nil and p2:find("both", 1, true) ~= nil, "both tasks should run")
    h.done("mock_claude#01", "FIRST")
    h.done("mock_claude#02", "SECOND")
    assert_true(not g:is_busy(), "all done")
  end)
end)

run_test("channel: concurrent permissions are resolved independently", function()
  with_group(function(h)
    local config = require("huddle.config")
    local orig_auto = config.options.auto_prompt_permissions
    config.options.auto_prompt_permissions = false
    local ok, err = pcall(function()
      local g = h.g
      h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex b")
      h.wait_prompt("mock_claude#01", 1)
      h.wait_prompt("mock_codex#01", 1)

      local claude_ans, codex_ans
      g.members["mock_claude#01"]:_on_event({
        type = "permission",
        tool_call = { title = "Claude action" },
        options = {
          { optionId = "c_yes", kind = "allow_once", name = "Yes" },
          { optionId = "c_no", kind = "reject_once", name = "No" },
        },
        respond = function(opt) claude_ans = opt end,
      })
      g.members["mock_codex#01"]:_on_event({
        type = "permission",
        tool_call = { title = "Codex action" },
        options = {
          { optionId = "x_yes", kind = "allow_once", name = "Yes" },
          { optionId = "x_no", kind = "reject_once", name = "No" },
        },
        respond = function(opt) codex_ans = opt end,
      })

      assert_true(#g.pending_permissions == 2, "expected 2 pending permissions, got " .. #g.pending_permissions)
      assert_true(g.state == "permission", g.state)
      h.has("Claude action")
      h.has("Codex action")

      -- Resolve the second permission first; the first must stay pending.
      local blk_claude, blk_codex = g.pending_permissions[1], g.pending_permissions[2]
      g:resolve_permission(blk_codex, { optionId = "x_yes", kind = "allow_once", name = "Yes" })
      assert_true(codex_ans and codex_ans.optionId == "x_yes", "codex permission should be allowed")
      assert_true(claude_ans == nil, "claude permission must not be touched")
      assert_true(#g.pending_permissions == 1 and g.pending_permissions[1] == blk_claude, "claude permission should remain")
      assert_true(g.state == "permission", g.state)
      h.lacks("Codex action")
      h.has("Claude action")

      -- Reject the remaining permission independently.
      g:reject_permission(blk_claude, "not needed")
      assert_true(claude_ans and claude_ans.optionId == "c_no", "claude permission should be rejected")
      assert_true(#g.pending_permissions == 0 and g.state == "busy", g.state)
      h.lacks("Claude action")

      h.done("mock_codex#01", "CODEX_OK")
      h.done("mock_claude#01", "CLAUDE_OK")
      assert_true(not g:is_busy(), "both agents should finish cleanly")
    end)
    config.options.auto_prompt_permissions = orig_auto
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel: cancelling one agent leaves others running and blocks only its dependents", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex b")
    h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    h.say("/add mock_agy after:mock_claude#01 c")
    h.go_on("@mock_codex#01 after:mock_codex#01 d")
    h.has("Waiting for mock_claude#01")
    h.has("Waiting for mock_codex#01")

    g.members["mock_claude#01"].driver.cancel = function()
      h.finish["mock_claude#01"](nil, { stop_reason = "cancelled" })
    end
    g.members["mock_claude#01"]:cancel()
    wait_for(function() return not g._running["mock_claude#01"] end, 5000, "claude cancelled")
    vim.wait(30)

    assert_true(not h.prompts["mock_agy#01"], "dependent of cancelled agent must not start")
    h.has("Cancelled after")
    assert_true(g.members["mock_codex#01"]:is_busy(), "unrelated agent should keep running")

    h.done("mock_codex#01", "B_DONE")
    local p = h.wait_prompt("mock_codex#01", 2)
    assert_true(p:find('needs_reply="true">\n@mock_codex#01 after:mock_codex#01 d', 1, true) ~= nil, p)
    assert_true(p:find("The work this task waited for is finished (mock_codex#01).", 1, true) ~= nil, p)
    assert_true(not p:find("B_DONE", 1, true), "same session should not re-read its own output: " .. p)
    h.done("mock_codex#01", "D_DONE")
    assert_true(not g:is_busy(), "remaining task and its dependent should finish")
  end)
end)

run_test("channel: only /retry of a cancelled task releases the tasks blocked by it", function()
  with_group(function(h)
    h.show_answers()
    local g = h.g
    -- Press <C-c> on the title of the last task of a topic.
    local function cancel_at(name, status)
      h.text()
      local row
      for i, line in ipairs(vim.api.nvim_buf_get_lines(h.v.buf, 0, -1, false)) do
        if vim.startswith(line, "## " .. name) then
          row = i
        end
      end
      vim.api.nvim_set_current_buf(h.v.buf)
      vim.api.nvim_win_set_cursor(0, { row, 0 })
      vim.fn.maparg("<C-c>", "n", false, true).callback()
      vim.wait(30)
      h.has(status)
    end
    local function on_cancel(name)
      h.member(name).driver.cancel = function() h.finish[name](nil, { stop_reason = "cancelled" }) end
    end

    h.say("/add mock_claude,mock_codex,mock_agy @mock_claude a @mock_codex after:mock_claude b @mock_agy after:mock_codex c")
    h.wait_prompt("mock_claude#01", 1)
    on_cancel("mock_claude#01")
    cancel_at("mock_claude#01", "Blocked: mock_claude#01 cancelled.")
    h.has("Waiting for mock_codex#01")
    assert_true(not g:is_busy(), "blocked tasks do not keep the group busy")
    cancel_at("mock_claude#01", "Blocked: mock_claude#01 cancelled.")
    assert_true(h.notes[#h.notes]:find("already over", 1, true) ~= nil, "a finished task's line must not cancel all")

    -- Other work releases nothing, neither in a new topic of the provider nor in the same one.
    h.say("/add mock_claude other")
    h.wait_prompt("mock_claude#02", 1)
    h.done("mock_claude#02", "OTHER")
    h.go_on("@mock_claude#01 fix the README")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "README_DONE")
    h.has("Blocked: mock_claude#01 cancelled.")
    assert_true(not h.prompts["mock_codex#01"], "still blocked")

    -- Retry, cancel again, retry again.
    h.say("/retry mock_claude#01")
    assert_true(h.wait_prompt("mock_claude#01", 3):find('needs_reply="true">\n/add mock_claude,mock_codex,mock_agy @mock_claude a', 1, true) ~= nil, "the cancelled task")
    h.has("Waiting for mock_claude#01")
    h.lacks("Blocked:")
    g:cancel_topic("mock_claude#01")
    wait_for(function() return not g._running["mock_claude#01"] end, 5000, "cancelled again")
    h.has("Blocked: mock_claude#01 cancelled.")
    h.say("/retry mock_claude#01")
    h.wait_prompt("mock_claude#01", 4)
    assert_true(not h.prompts["mock_codex#01"], "still waiting")
    h.done("mock_claude#01", "A_DONE")
    local p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find("A_DONE", 1, true) and not p:find("README_DONE", 1, true), "output of the new attempt: " .. p)
    h.done("mock_codex#01", "B_DONE")
    h.wait_prompt("mock_agy#01", 1)
    h.done("mock_agy#01", "C_DONE")
    assert_true(not g:is_busy() and #g._tasks == 0, "all done")

    -- A queued task can be cancelled alone. When it is retried, it still waits for what it waited for.
    h.say("/add mock_codex,mock_agy @mock_claude#01 d @mock_codex after:mock_claude#01 e @mock_agy after:mock_codex f")
    h.wait_prompt("mock_claude#01", 5)
    cancel_at("mock_codex#02", "Blocked: mock_codex#02 cancelled.")
    assert_true(h.member("mock_claude#01"):is_busy(), "the running task goes on")
    h.say("/retry mock_codex#02")
    assert_true(not h.prompts["mock_codex#02"], "waits again")
    h.done("mock_claude#01", "D_DONE")
    p = h.wait_prompt("mock_codex#02", 1)
    assert_true(p:find("D_DONE", 1, true) ~= nil, p)
    h.done("mock_codex#02", "E_DONE")
    h.wait_prompt("mock_agy#02", 1)

    -- A task that an edit took out of its message cannot be retried, so the blocked one says what else to do.
    h.go_on("@mock_agy#02 g")
    local msg = g.messages[#g.messages]
    h.go_on("@mock_codex#02 after:mock_agy#02 h")
    local blocked = g._tasks[#g._tasks]
    assert_true(g:begin_edit(msg) and g:edit_message(msg, "@mock_claude#01 g"), "edited")
    h.wait_prompt("mock_claude#01", 6)
    h.done("mock_claude#01", "G_DONE")
    assert_true(#blocked.deps == 2, "both tasks of agy")
    h.done("mock_agy#02", "F_DONE")
    h.has("Blocked: mock_agy#02 cancelled. Edit this message to go on without it")
    g:cancel_task(blocked)
    h.go_on("@mock_agy#02 more")
    h.wait_prompt("mock_agy#02", 2)

    -- Elsewhere, everything is cancelled, blocked tasks too.
    h.go_on("@mock_codex#02 after:mock_agy#02 g")
    on_cancel("mock_agy#02")
    cancel_at("mock_agy#02", "Blocked: mock_agy#02 cancelled.")
    h.v:focus_prompt(false)
    vim.fn.maparg("<C-c>", "n", false, true).callback()
    wait_for(function() return #g._tasks == 0 end, 5000, "all cancelled")
    h.lacks("Blocked:")
  end)
end)

run_test("channel: /cancel cancels the named tasks", function()
  with_group(function(h)
    local g = h.g
    local function refused(text, why)
      h.say(text)
      vim.wait(30)
      assert_true(h.notes[#h.notes] and h.notes[#h.notes]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
      assert_true(h.v:get_prompt_text() == text, "should stay in the prompt: " .. text)
    end
    local function on_cancel(name)
      h.member(name).driver.cancel = function() h.finish[name](nil, { stop_reason = "cancelled" }) end
    end
    local function labels(v, line)
      local res
      require("huddle.completion").get_completions(v.session, line, 0, #line, function(r) res = r end, { above = {}, below = {} })
      return vim.tbl_map(function(item) return item.label end, res.items), res.items
    end

    refused("/cancel @mock_claude#01", "no task to cancel")
    assert_true(#labels(h.v, "/cancel @") == 0, "nothing to offer")
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex b")
    h.say("/add mock_claude c")
    h.go_on("@mock_claude#01 d")
    h.say("/add mock_agy after:mock_claude#01 e")
    for _, name in ipairs({ "mock_claude#01", "mock_claude#02", "mock_codex#01" }) do
      h.wait_prompt(name, 1)
      on_cancel(name)
    end
    local count = #g.messages
    local got, items = labels(h.v, "/cancel @mock_codex#01 @mock_c")
    assert_true(vim.deep_equal(got, { "@mock_claude#01", "@mock_codex#01", "@mock_claude#02", "@mock_agy#01", "all" }), vim.inspect(got))
    assert_true(items[1].textEdit.range.start.character == #"/cancel @mock_codex#01 ", vim.inspect(items[1]))
    assert_true(labels(h.v, "/cancel mock")[1] == "mock_claude#01", "without @")

    refused("/cancel", "@mock_claude#01, @mock_codex#01, @mock_claude#02, @mock_agy#01, or all")
    refused("/cancel @mock_claude", "several topics; choose from @mock_claude#01, @mock_claude#02")
    refused("/cancel @mock_codex#01 @mock_agy#07", "mock_agy#07 has no task")
    refused("/cancel @mock_codex#01 please", "takes only names")
    assert_true(g.members["mock_codex#01"]:is_busy(), "nothing is cancelled if a name is wrong")

    -- One topic: its next task starts, the others go on.
    h.say("/cancel mock_claude#1")
    h.wait_prompt("mock_claude#01", 2)
    assert_true(h.v:get_prompt_text() == "" and not vim.iter(g.messages):any(function(m) return m.from == "user" and m.text:find("^/cancel") end), "a command is not a message")
    assert_true(g.members["mock_codex#01"]:is_busy() and g.members["mock_claude#02"]:is_busy(), "others go on")

    -- Several, one by its provider's name only.
    h.say("/cancel @mock_codex, @mock_claude#02")
    wait_for(function() return not g._running["mock_codex#01"] and not g._running["mock_claude#02"] end, 5000, "both cancelled")
    assert_true(g._running["mock_claude#01"] ~= nil, "not named")

    h.say("/cancel @mock_claude#01")
    wait_for(function() return not g._running["mock_claude#01"] end, 5000, "cancelled from the log")

    h.say("/add mock_codex @mock_claude#01 f @mock_codex after:mock_claude#01 g")
    h.wait_prompt("mock_claude#01", 3)
    on_cancel("mock_claude#01")
    h.say("/cancel all")
    wait_for(function() return #g._tasks == 0 end, 5000, "all cancelled")
  end)
end)

run_test("channel: cancelling a task whose CLI is still starting", function()
  with_group(function(h)
    local g = h.g
    local new_member = g._new_member
    g._new_member = function(...)
      local m, e = new_member(...)
      m.start = function() end
      return m, e
    end
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex after:mock_claude b")
    h.go_on("@mock_claude#01 c")
    g._new_member = new_member
    g:cancel_topic("mock_claude#01")
    -- The topic goes on with its next task; what waited for the cancelled one is blocked.
    h.wait_prompt("mock_claude#01", 1)
    h.has("Cancelled after")
    h.done("mock_claude#01", "C_DONE")
    assert_true(not h.prompts["mock_codex#01"], "only a retry releases it")
    h.say("/retry mock_claude#01")
    h.wait_prompt("mock_claude#01", 2)
    h.done("mock_claude#01", "A_DONE")
    assert_true(h.wait_prompt("mock_codex#01", 1):find("A_DONE", 1, true) ~= nil, "released")
  end)
end)

run_test("channel: /clear while busy cancels work and ignores late callbacks", function()
  with_group(function(h)
    local old_group = h.g
    local log_path = h.group.log_path(h.cwd)
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex b")
    h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    h.go_on("@mock_claude#01 queued_job")
    local old_claude = old_group.members["mock_claude#01"]
    local old_codex = old_group.members["mock_codex#01"]
    local old_finish_claude = h.finish["mock_claude#01"]
    local old_finish_codex = h.finish["mock_codex#01"]
    old_claude:_on_event({
      type = "permission",
      tool_call = { title = "Old permission" },
      options = { { optionId = "y", kind = "allow_once", name = "Yes" } },
      respond = function() end,
    })

    h.say("/clear")
    local new_group = h.v.session
    assert_true(new_group ~= old_group, "/clear should create a new group")
    assert_true(#new_group.messages == 1 and not new_group:is_busy() and #new_group.pending_permissions == 0, "new group should have only the agents")
    assert_true(#vim.fn.readfile(log_path) == 1, "log should be moved on /clear")

    -- Late events and callbacks from old members must not leak into the new group.
    old_claude:_on_event({ type = "assistant_delta", text = "LATE_CLAUDE" })
    old_claude:_on_event({
      type = "permission",
      tool_call = { title = "LATE_PERM" },
      options = { { optionId = "y", kind = "allow_once", name = "Yes" } },
      respond = function() end,
    })
    old_codex:_on_event({ type = "assistant_delta", text = "LATE_CODEX" })
    pcall(old_finish_claude, nil, { stop_reason = "end_turn" })
    pcall(old_finish_codex, { message = "LATE_ERROR" }, nil)
    vim.wait(50)

    assert_true(#new_group.messages == 1 and #new_group.pending_permissions == 0 and not new_group:is_busy(), "late callbacks polluted new group")
    assert_true(#vim.fn.readfile(log_path) == 1, "late callbacks wrote to the log file")
    h.lacks("LATE_CLAUDE")
    h.lacks("LATE_CODEX")
    h.lacks("LATE_PERM")
    h.lacks("LATE_ERROR")

    -- The cleared group remains usable for fresh tasks.
    h.g = new_group
    h.g._new_member = function(self, name, provider)
      local m, e = h.group._Group._new_member(self, name, provider)
      m.driver.send_prompt = function(_, p, cb)
        h.prompts[name] = h.prompts[name] or {}
        table.insert(h.prompts[name], p)
        h.finish[name] = cb
      end
      return m, e
    end
    h.go_on("@mock_claude#01 fresh")
    local p = h.wait_prompt("mock_claude#01", 2)
    assert_true(p:find("fresh", 1, true) ~= nil and not p:find("LATE_", 1, true), p)
    h.done("mock_claude#01", "FRESH_OK")
    assert_true(not new_group:is_busy(), "fresh task should finish")
  end)
end)

run_test("channel: abnormal agent exit fails only that task and allows recovery", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude,mock_codex @mock_claude crash @mock_codex survive")
    h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    local old_claude = g.members["mock_claude#01"]

    local transport = old_claude.driver._transport
    old_claude.driver._opts.on_exit(1, 0, false)
    old_claude.driver:stop()
    wait_for(function()
      return transport._exited and old_claude.state == "stopped" and not g._running["mock_claude#01"]
    end, 5000, "crash settled and mock process exited")

    h.has("Failed: CLI process exited (code=1, signal=0)")
    assert_true(g.members["mock_codex#01"]:is_busy(), "other agent should keep running")
    h.done("mock_codex#01", "SURVIVED")

    -- Calling the crashed provider again starts a fresh session.
    h.go_on("@mock_claude#01 recover")
    local p = h.wait_prompt("mock_claude#01", 2)
    assert_true(g.members["mock_claude#01"] ~= old_claude and p:find("recover", 1, true) ~= nil, "should start a new session")
    h.done("mock_claude#01", "RECOVERED")
    assert_true(not g:is_busy(), "recovered task should finish")
  end)
end)

run_test("channel: out-of-order completion and FIFO queueing on a busy session", function()
  with_group(function(h)
    h.show_answers()
    local g = h.g
    h.say("/add mock_claude,mock_codex @mock_claude task_a @mock_codex task_b")
    h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)

    -- Finish in reverse order.
    h.done("mock_codex#01", "RESP_B")
    h.done("mock_claude#01", "RESP_A")
    local non_acks = h.non_acks()
    assert_true(non_acks[2].from == "mock_codex#01" and non_acks[2].text == "RESP_B", vim.inspect(g.messages))
    assert_true(non_acks[3].from == "mock_claude#01" and non_acks[3].text == "RESP_A", vim.inspect(g.messages))
    h.has("## mock_claude#01 · #r2 · [log](")
    h.has("RESP_A")
    h.has("RESP_B")

    -- Send 10 sequential messages to a specific busy session: strictly FIFO, no loss or duplication.
    h.go_on("@mock_claude#01 job_0")
    h.wait_prompt("mock_claude#01", 2)
    for i = 1, 10 do
      h.go_on("@mock_claude#01 job_" .. i)
    end
    assert_true(#h.prompts["mock_claude#01"] == 2, "only one prompt should be in flight on #1")
    for i = 1, 10 do
      h.done("mock_claude#01", "DONE_" .. (i - 1))
      local p = h.wait_prompt("mock_claude#01", i + 2)
      assert_true(p:find('needs_reply="true">\n@mock_claude#01 job_' .. i .. "\n", 1, true) ~= nil, "FIFO mismatch at " .. i .. ": " .. p)
    end
    h.done("mock_claude#01", "DONE_10")
    assert_true(#h.prompts["mock_claude#01"] == 12 and not g:is_busy(), "expected exactly 10 queued jobs run in order")
  end)
end)

run_test("channel: multi-level and fan-in dependency failure propagation", function()
  with_group(function(h)
    local g = h.g
    -- Chain A -> B -> C where A fails.
    h.say("/add mock_claude,mock_codex,mock_agy @mock_claude a @mock_codex after:mock_claude b @mock_agy after:mock_codex c")
    h.wait_prompt("mock_claude#01", 1)
    h.finish["mock_claude#01"]({ message = "root boom" }, nil)
    wait_for(function() return not g:is_busy() end, 5000, "chain failure settled")
    vim.wait(30)
    assert_true(not h.prompts["mock_codex#01"] and not h.prompts["mock_agy#01"], "B and C must not run when A fails")
    h.has("Not run: mock_claude#01 did not finish.")
    h.has("Not run: mock_codex#01 did not finish.")

    -- Fan-in: A and B parallel, C waits for both; A fails, B continues.
    h.go_on("@mock_claude#01 a2 @mock_codex#01 b2 @mock_agy#01 after:mock_claude#01,mock_codex#01 c2")
    h.wait_prompt("mock_claude#01", 2)
    h.wait_prompt("mock_codex#01", 1)
    h.finish["mock_claude#01"]({ message = "a2 boom" }, nil)
    vim.wait(30)
    assert_true(not h.prompts["mock_agy#01"], "C must not run when A fails")
    assert_true(h.member("mock_codex#01"):is_busy(), "parallel task B must keep running")
    h.done("mock_codex#01", "B2_OK")
    assert_true(not h.prompts["mock_agy#01"] and not g:is_busy(), "C must remain dropped after B finishes")
  end)
end)

run_test("channel: unread messages while busy and truncation preserves task and dependencies", function()
  with_group(function(h)
    local g, group = h.g, h.group
    h.say("/add mock_claude first")
    h.wait_prompt("mock_claude#01", 1)
    h.say("note: while busy")
    h.say("/add mock_codex side question")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "CODEX_ANS")
    h.done("mock_claude#01", "CLAUDE_ANS")

    h.go_on("@mock_claude#01 second")
    local p = h.wait_prompt("mock_claude#01", 2)
    assert_true(p:find("note: while busy", 1, true) ~= nil, p)
    assert_true(not p:find("CODEX_ANS", 1, true), "answers of other topics are not included: " .. p)
    assert_true(p:find("second", 1, true) ~= nil, p)
    assert_true(not p:find("CLAUDE_ANS", 1, true), "agent should not re-read its own output: " .. p)
    assert_true(not p:find("/add mock_claude first", 1, true), "agent should not re-read already-read task: " .. p)
    h.done("mock_claude#01", "OK")

    -- Truncation must keep both the current task and required dependency output.
    local orig_max = group.MAX_UNREAD_BYTES
    group.MAX_UNREAD_BYTES = 120
    local ok, err = pcall(function()
      for i = 1, 5 do
        h.say("filler note " .. i .. ": " .. string.rep("x", 80))
      end
      h.go_on("@mock_codex#01 produce dep")
      h.wait_prompt("mock_codex#01", 2)
      h.go_on("@mock_claude#01 after:mock_codex#01 CURRENT_MUST_KEEP " .. string.rep("c", 150))
      h.has("Waiting for mock_codex#01")
      h.done("mock_codex#01", "DEP_MUST_KEEP " .. string.rep("d", 150))
      local tp = h.wait_prompt("mock_claude#01", 3)
      assert_true(tp:find("older messages are left out", 1, true) ~= nil, tp)
      assert_true(tp:find(group.log_path(h.cwd), 1, true) ~= nil, tp)
      assert_true(tp:find("CURRENT_MUST_KEEP", 1, true) ~= nil, "current task truncated: " .. tp)
      assert_true(tp:find("DEP_MUST_KEEP", 1, true) ~= nil, "dependency output truncated: " .. tp)
      h.done("mock_claude#01", "DONE")
    end)
    group.MAX_UNREAD_BYTES = orig_max
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel: recalling during startup stops the CLI and preserves the next task", function()
  with_group(function(h)
    hold_start(h.g)
    h.say("/add mock_claude:dev DROP_START")
    local first = h.g.members.dev
    h.go_on("@dev KEEP_NEXT")
    assert_true(h.g:recall({ h.g.messages[1] }), "recalled before sending")
    local p = h.wait_prompt("dev", 1)
    assert_true(first.state == "stopped" and first ~= h.g.members.dev, "replaced the starting CLI")
    assert_true(p:find("KEEP_NEXT", 1, true) and not p:find("DROP_START", 1, true), p)
    h.done("dev", "DONE")
  end)
end)

run_test("channel: failed startup drops queued work and dependents, then allows retry", function()
  with_group(function(h)
    local finish_start = hold_start(h.g)
    h.say("/add mock_claude:dev start")
    h.go_on("@dev second")
    h.go_on("@dev third")
    h.say("/add mock_agy:reader after:dev review")
    finish_start({ message = "startup failed" })
    wait_for(function() return not h.g:is_busy() end, 1000, "failed startup settled")
    h.has("Not run: dev did not start")
    h.has("Not run: dev did not finish")
    assert_true(not h.prompts.dev and not h.prompts.reader, "no queued work sent")
    h.go_on("@dev retry")
    local p = h.wait_prompt("dev", 1)
    assert_true(p:find("retry", 1, true), p)
    h.done("dev", "RECOVERED")
    assert_true(not h.g:is_busy() and not h.prompts.reader, "old dependencies stay dropped")
  end)
end)

run_test("channel: messages to a busy topic are queued, and send_now adds them to its turn", function()
  with_group(function(h)
    local steered = {}
    -- What the stubbed CLIs of claude and codex do in a real turn.
    local function takes_messages(name)
      local d = h.g.members[name].driver
      d.can_steer = function() return true end
      d.joins_channel_turn = d.can_steer
      d.steer = function(_, text, id)
        steered[#steered + 1] = { text = text, id = id }
        return true
      end
    end
    local function event(name, ev) h.g.members[name]:_on_event(ev) end

    h.say("/add mock_claude:dev FIRST")
    h.wait_prompt("dev", 1)
    takes_messages("dev")
    h.say("/add mock_codex:reader after:dev review")
    event("dev", { type = "assistant_delta", text = "ANSWER_ONE" })
    h.go_on("@dev SECOND")
    h.has("Queued")
    assert_true(#steered == 0 and #h.prompts.dev == 1, "queued by default")
    h.v:send_now()
    assert_true(#steered == 1 and #h.prompts.dev == 1, "added to the turn")
    assert_true(steered[1].text:find('needs_reply="true">\n@dev SECOND', 1, true) and not steered[1].text:find("FIRST", 1, true), steered[1].text)
    h.has("Continues below, with your next message")
    h.has("has not read your message yet")
    h.has("Waiting for dev")
    event("dev", { type = "steer_applied", id = steered[1].id })
    h.lacks("has not read your message yet")
    event("dev", { type = "tool_call", id = "t1", title = "ls", status = "completed" })
    h.done("dev", "ANSWER_TWO")
    local answer = h.g.messages[#h.g.messages]
    assert_true(answer.text == "ANSWER_ONE\n\nANSWER_TWO", answer.text)
    local text = h.text()
    assert_true(text:find("@dev SECOND", 1, true) < text:find("ANSWER_ONE", 1, true), "answer is below the message")
    -- What waited for the first task gets the answer of the whole turn.
    local p = h.wait_prompt("reader", 1)
    assert_true(p:find("ANSWER_TWO", 1, true), p)
    h.done("reader", "ok")

    -- A message the agent did not get before the turn was cancelled comes with the next one.
    h.go_on("@dev THIRD")
    h.wait_prompt("dev", 2)
    h.go_on("@dev after:dev LATER")
    h.v:send_now()
    assert_true(#steered == 1, "after: waits")
    h.go_on("@dev FOURTH")
    h.v:send_now()
    assert_true(#steered == 2 and not steered[2].text:find("LATER", 1, true), "added past a task that waits")
    h.g:cancel_topic("dev")
    h.has("Cancelling...")
    h.lacks("has not read your message yet")
    h.finish.dev(nil, { stop_reason = "cancelled" })
    wait_for(function() return not h.g._running.dev end, 1000, "cancelled")
    h.go_on("@dev FIFTH")
    p = h.wait_prompt("dev", 3)
    assert_true(p:find("FOURTH", 1, true) and p:find("FIFTH", 1, true) and not p:find("THIRD", 1, true), p)
    h.done("dev", "ANSWER_FIVE")
    assert_true(#h.prompts.dev == 3, "LATER is blocked by the cancelled turn")
    h.say("/retry dev")
    p = h.wait_prompt("dev", 4)
    assert_true(p:find("THIRD", 1, true) and p:find("FOURTH", 1, true), p)
    h.done("dev", "ANSWER_FOUR")
    h.wait_prompt("dev", 5)

    -- Recalling the first message of a turn also withdraws the shared answer.
    h.go_on("@dev SIXTH")
    h.go_on("@dev SEVENTH")
    h.v:send_now()
    assert_true(#steered == 2, "asks which one")
    -- The user picks the later one; the other stays queued.
    for _, title in ipairs(h.v._titles) do
      local msg = h.g:message_of(title.block_id)
      if msg and msg.text == "@dev SEVENTH" then
        vim.api.nvim_win_set_cursor(0, { title.row + 1, 0 })
        assert_true(table.concat(h.v:_action_hints(title), " "):find("send now", 1, true), "hint on the title")
        break
      end
    end
    h.v:send_now()
    assert_true(#steered == 3 and steered[3].text:find("SEVENTH", 1, true) and not steered[3].text:find("SIXTH", 1, true), vim.inspect(steered))
    event("dev", { type = "steer_applied", id = steered[#steered].id })
    h.done("dev", "SHARED")
    local first
    for _, msg in ipairs(h.g.messages) do
      first = msg.text == "@dev after:dev LATER" and msg or first
    end
    assert_true(h.wait_prompt("dev", 6):find("SIXTH", 1, true), "the other one runs next")
    h.done("dev", "ANSWER_SIX")
    assert_true(h.g:recall({ first }), "recalled")
    h.lacks("SHARED")
    h.has("ANSWER_SIX")

    -- agy takes no messages in a channel, so they are queued.
    h.say("/add mock_agy:other ONE")
    h.wait_prompt("other", 1)
    h.g.members.other.driver.can_steer = function() return true end
    h.g.members.other.driver.steer = function() error("agy got a message") end
    h.go_on("@other TWO")
    h.v:send_now()
    h.has("Queued")
    h.done("other", "one")
    h.wait_prompt("other", 2)
    h.done("other", "two")
  end)
end)

run_test("channel: send_now works while the CLI starts, but not during a handoff", function()
  with_group(function(h)
    local finish_start = hold_start(h.g)
    local steered = {}
    h.say("/add mock_codex:dev FIRST")
    local d = h.g.members.dev.driver
    d.joins_channel_turn = function() return true end
    d.can_steer = d.joins_channel_turn
    d.is_running = d.joins_channel_turn
    d.steer = function(_, text) steered[#steered + 1] = text return true end
    h.go_on("@dev SECOND")
    h.v:send_now()
    h.has("Sent as soon as the agent has started")
    assert_true(#steered == 0, "not before the start")
    finish_start(nil)
    h.wait_prompt("dev", 1)
    assert_true(#steered == 1 and steered[1]:find("SECOND", 1, true), vim.inspect(steered))
    assert_true(not h.prompts.dev[1]:find("SECOND", 1, true), h.prompts.dev[1])
    h.done("dev", "BOTH")

    local got
    assert_true(h.g:ask("@dev HANDOFF", function(task) got = task.output end), "asked")
    h.wait_prompt("dev", 2)
    h.go_on("@dev UNRELATED")
    h.v:send_now()
    assert_true(#steered == 1, "queued behind the handoff")
    h.done("dev", "SUMMARY")
    h.wait_prompt("dev", 3)
    assert_true(got == "SUMMARY", tostring(got))
    h.done("dev", "ok")
  end)
end)

run_test("channel: <C-c> from the prompt cancels only the latest task, and repeats skip cancelling turns", function()
  with_group(function(h)
    local g = h.g
    local function press_cancel()
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:focus_prompt(false)
      vim.fn.maparg("<C-c>", "n", false, true).callback()
      vim.wait(30)
    end

    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b two")
    h.wait_prompt("b", 1)
    h.say("/add mock_agy:c three")
    h.wait_prompt("c", 1)

    -- Leave c's cancel pending asynchronously, finish b synchronously.
    local cancel_calls = {}
    for _, name in ipairs({ "a", "b", "c" }) do
      g.members[name].driver.cancel = function()
        cancel_calls[#cancel_calls + 1] = name
        if name == "b" then
          h.finish[name](nil, { stop_reason = "cancelled" })
        end
      end
    end

    -- First <C-c> cancels only the latest task (c); a and b keep running.
    press_cancel()
    assert_true(vim.deep_equal(cancel_calls, { "c" }), vim.inspect(cancel_calls))
    assert_true(g.members.c.state == "cancelling", "c is cancelling")
    assert_true(g.members.a:is_busy() and g.members.a.state ~= "cancelling", "a still running")
    assert_true(g.members.b:is_busy() and g.members.b.state ~= "cancelling", "b still running")

    -- A second <C-c> while c is still cancelling skips c and cancels b, leaving a running.
    press_cancel()
    assert_true(vim.deep_equal(cancel_calls, { "c", "b" }), vim.inspect(cancel_calls))
    assert_true(not g._running.b, "b cancelled")
    assert_true(g.members.a:is_busy() and g.members.a.state ~= "cancelling", "a still running")

    -- Finish c's async cancel, then a third <C-c> cancels a.
    h.finish.c(nil, { stop_reason = "cancelled" })
    wait_for(function() return not g._running.c end, 5000, "c finished cancelling")
    press_cancel()
    assert_true(vim.deep_equal(cancel_calls, { "c", "b", "a" }), vim.inspect(cancel_calls))
    assert_true(g.members.a.state == "cancelling", "a cancelling")
    h.finish.a(nil, { stop_reason = "cancelled" })
    wait_for(function() return #g._tasks == 0 end, 5000, "all tasks over")
  end)
end)

run_test("channel: a failure that drops a waiting task notifies once, about the task that failed", function()
  with_group(function(h)
    t.with_stubs(require("huddle.config").options, { notify_turn_end = true }, function()
      h.say("/add mock_claude:dev step one\n/add mock_codex:rev after:dev step two")
      h.wait_prompt("dev", 1)
      vim.cmd("enew")
      local notified = {}
      t.with_stubs(vim, { notify = function(msg, level) notified[#notified + 1] = { msg = msg, level = level } end }, function()
        h.finish.dev({ message = "boom" }, nil)
        wait_for(function() return #notified > 0 end, 1000, "notification")
        vim.wait(40)
      end)
      assert_true(#notified == 1 and notified[1].msg:find("dev .*failed") ~= nil and notified[1].level == vim.log.levels.ERROR, vim.inspect(notified))
    end)
  end)
end)

run_test("channel: only the dropped part of two steers is replayed on the next turn", function()
  with_group(function(h)
    local g, ids = h.g, {}
    h.say("/add mock_codex:dev INITIAL")
    h.wait_prompt("dev", 1)
    local first = h.running("dev")
    local live, member = first.live_id, first.member
    local driver = member.driver
    driver.can_steer = function() return true end
    driver.joins_channel_turn = driver.can_steer
    driver.steer = function(_, _, id)
      ids[#ids + 1] = id
      return true
    end
    h.say("/add mock_claude:reader after:dev review")
    local reader = g._tasks[2]
    for i, text in ipairs({ "APPLIED_PART", "DROPPED_PART" }) do
      assert_true(g:reply_running(live, text))
      local current = h.running("dev")
      assert_true(current.live_id == live and #ids == i and current.msg.text == "@dev " .. text)
      assert_true(#reader.deps == 1 and reader.deps[1] == current and not h.prompts.reader)
      member:_on_event({ type = i == 1 and "steer_applied" or "steer_dropped", id = ids[i] })
    end
    local turn = h.running("dev")
    h.done("dev", "SHARED_RESULT")
    local p = h.wait_prompt("reader", 1)
    assert_true(p:find("SHARED_RESULT", 1, true) and turn.result.reply_to == turn.msg.uid)
    assert_true(vim.deep_equal(turn.result.also_reply_to, { first.msg.uid, first.resumed_by.msg.uid }))
    h.done("reader", "reviewed")
    h.go_on("@dev NEXT")
    p = h.wait_prompt("dev", 2)
    assert_true(select(2, p:gsub("DROPPED_PART", "")) == 1 and not p:find("APPLIED_PART", 1, true), p)
    h.done("dev", "done")
    assert_true(#h.prompts.reader == 1 and #g._tasks == 0)
  end)
end)

for _, starting in ipairs({ false, true }) do
  run_test("channel: rejected steer stays queued " .. (starting and "during startup" or "during a turn"), function()
    with_group(function(h)
      local g = h.g
      local ready = starting and hold_start(g)
      h.say("/add mock_codex:dev ORIGINAL")
      if not starting then h.wait_prompt("dev", 1) end
      local old, attempts = h.running("dev"), 0
      local live, driver = old.live_id, old.member.driver
      driver.can_steer = function() return true end
      driver.is_running = driver.can_steer
      driver.joins_channel_turn = driver.can_steer
      driver.steer = function()
        attempts = attempts + 1
        return false, "rejected by mock"
      end
      h.say("/add mock_claude:reader after:dev review")
      local reader = g._tasks[2]
      h.go_on("@dev FOLLOW_UP")
      local queued = g._tasks[3]
      local ok, err = g:send_now(queued)
      if starting then
        assert_true(ok and queued.can_join and attempts == 0)
        h.say("a note before startup finishes")
        assert_true(queued.can_join and attempts == 0)
        h.has("Sent as soon as the agent has started")
        ready(nil)
        h.wait_prompt("dev", 1)
        h.lacks("Sent as soon as the agent has started")
        h.has("## dev\nQueued")
        h.noted("rejected by mock")
        assert_true(not queued.can_join)
      else
        assert_true(not ok and err:find("rejected by mock", 1, true), tostring(err))
      end
      assert_true(attempts == 1 and queued.state == "queued" and not queued.sent)
      assert_true(h.running("dev") == old and old.live_id == live and not old.resumed_by)
      assert_true(reader.deps[1] == old and not g._got.dev[queued.msg])
      assert_true(not h.prompts.dev[1]:find("FOLLOW_UP", 1, true))
      h.say("a note while waiting")
      assert_true(attempts == 1, "another message retried a rejected steer")
      h.done("dev", "ORIGINAL_RESULT")
      assert_true(h.wait_prompt("reader", 1):find("ORIGINAL_RESULT", 1, true))
      local p = h.wait_prompt("dev", 2)
      assert_true(h.running("dev") == queued and queued.live_id ~= live)
      assert_true(select(2, p:gsub("FOLLOW_UP", "")) == 1, p)
      h.done("dev", "followed up")
      h.done("reader", "reviewed")
      assert_true(#g._tasks == 0 and #h.prompts.dev == 2 and attempts == 1)
      if starting then
        local _, count = table.concat(h.notes, "\n"):gsub("rejected by mock", "")
        assert_true(count == 1, "the deferred steer rejection is reported once")
      end
    end)
  end)
end

run_test("tasks: reuse the panel and keep it open when a queued task has no log", function()
  with_group(function(h)
    h.say("/add mock_claude:a first")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b after:a second")
    h.v:_set_prompt("draft")
    local tasks = require("huddle.tasks")
    local count = #vim.api.nvim_list_wins()
    tasks.open(h.v)
    local panel = h.v._tasks_panel
    assert_true(panel.list[2].name == "b" and panel.list[2].task.state == "queued", "queued task")
    vim.api.nvim_win_set_cursor(panel.win, { 4, 0 })
    -- Keep the panel alive without scheduling its WinLeave cleanup.
    vim.cmd("noautocmd wincmd p")
    assert_true(vim.api.nvim_get_current_win() ~= panel.win, "focus left the panel")
    tasks.open(h.v)
    assert_true(h.v._tasks_panel == panel and #vim.api.nvim_list_wins() == count + 1, "one panel")
    assert_true(vim.api.nvim_get_current_win() == panel.win and vim.fn.line(".") == 4, "kept the selected task")
    vim.api.nvim_feedkeys("l", "xt", false)
    h.noted("no log: this task has not started")
    assert_true(h.v._tasks_panel == panel and vim.api.nvim_get_current_win() == panel.win and vim.fn.line(".") == 4, "still on b")
    assert_true(not h.prompts.b and h.v:get_prompt_text() == "draft", "not released")
    vim.api.nvim_feedkeys("q", "xt", false)
    assert_true(not h.v._tasks_panel and not vim.api.nvim_buf_is_valid(panel.buf), "panel wiped")
  end)
end)

run_test("tasks: @ on an internal workflow agent leaves the prompt and panel intact", function()
  local workflows = { tiny = { steps = { { agent = "dev", prompt = "{goal}" } } } }
  t.with_stubs(require("huddle.config").options, { workflows = workflows }, function()
    with_group(function(h)
      h.say("/tiny check")
      h.wait_prompt("dev", 1)
      h.v:_set_prompt("draft")
      require("huddle.tasks").open(h.v)
      local panel = h.v._tasks_panel
      assert_true(panel.list[1].internal and panel.list[1].name == "dev", "workflow agent")
      vim.api.nvim_feedkeys("@", "xt", false)
      h.noted("dev is an internal workflow agent")
      assert_true(vim.api.nvim_get_current_win() == panel.win and h.v._tasks_panel == panel, "panel stays open")
      assert_true(h.v:get_prompt_text() == "draft" and not h.g.topics.dev, "no mention")
      panel.close()
    end)
  end)
end)

run_test("tasks: silence starts at one minute since the last update and excludes permission waits", function()
  local tasks = require("huddle.tasks")
  local now = 200 * 1e9
  local function line(status, seconds)
    local entry = {
      name = "dev", status = status, text = "work", agent = "", spent = "", deps = "", title = "",
      task = { state = "running", started_ns = now - 120 * 1e9, heard_ns = now - seconds * 1e9 },
    }
    return tasks.build({ entry })[1]
  end
  t.with_stubs(vim.uv, { hrtime = function() return now end }, function()
    assert_true(not line("running", 59):find("silent for", 1, true), "recent update")
    local silent = line("running", 60)
    assert_true(silent:find("2m 00s · silent for 1m 00s", 1, true), silent)
    local waiting = line("permission", 90)
    assert_true(waiting:find("needs you", 1, true) and not waiting:find("silent for", 1, true), waiting)
  end)
end)
