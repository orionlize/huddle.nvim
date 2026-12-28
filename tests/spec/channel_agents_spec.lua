local t = require("helpers")

local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test
local with_group = t.with_group

run_test("channel: each mention opens a topic, and its number continues it", function()
  with_group(function(h)
    local g = h.g
    local names, after = h.group.parse_mentions("@mock_claude#2 a @mock_claude#12345 b @mock_claude#2x c after:mock_claude#1")
    assert_true(vim.deep_equal(names, { "mock_claude#02" }), vim.inspect(names))
    assert_true(vim.deep_equal(after["mock_claude#02"], { "mock_claude#01" }), vim.inspect(after))

    h.say("use tabs")
    h.say("/add mock_claude first")
    h.wait_prompt("mock_claude#01", 1)
    h.say("/add mock_claude second")
    local p = h.wait_prompt("mock_claude#02", 1)
    assert_true(p:find('You are "mock_claude#02"', 1, true) and p:find("- mock_claude#01 (in progress): /add mock_claude first", 1, true), p)
    assert_true(p:find('needs_reply="true">\n/add mock_claude second', 1, true) and p:find(">\nuse tabs\n", 1, true), p)
    assert_true(not p:find(">\n/add mock_claude first", 1, true), "messages of other topics are not included: " .. p)
    h.has("## mock_claude#02 · [log](huddle://mock_claude-02/")

    -- after: takes one agent at a time.
    h.go_on("@mock_claude#1 after:mock_claude#1 third")
    h.say("/add mock_codex after:mock_claude#01,mock_claude#02 check")
    h.has("Waiting for mock_claude#01, mock_claude#02")
    assert_true(not g.members["mock_claude#03"], "a numbered mention opens nothing")

    -- A prompt in the log of a topic continues it.
    local log = h.v._logs[g.members["mock_claude#02"]]
    log:append_prompt_text("more")
    log:submit()
    assert_true(g.messages[#g.messages].text == "@mock_claude#02 more", g.messages[#g.messages].text)
    h.has("## mock_claude#02\nQueued")

    h.done("mock_claude#02", "SECOND")
    p = h.wait_prompt("mock_claude#02", 2)
    assert_true(p:find("@mock_claude#02 more", 1, true) and not p:find("SECOND", 1, true) and not p:find("use tabs", 1, true), p)
    h.done("mock_claude#01", "FIRST")
    p = h.wait_prompt("mock_claude#01", 2)
    assert_true(p:find("after:mock_claude#1 third", 1, true) and not p:find("SECOND", 1, true) and not p:find("FIRST", 1, true), p)
    assert_true(not h.prompts["mock_codex#01"], "check waits for every topic")
    h.done("mock_claude#02", "MORE")
    h.done("mock_claude#01", "THIRD")
    p = h.wait_prompt("mock_codex#01", 1)
    -- The third task has read the answer of the first one, which it waited for.
    assert_true(p:find("SECOND", 1, true) and p:find("THIRD", 1, true), p)
    assert_true(not p:find("MORE", 1, true), "only the tasks there were at the time: " .. p)
    h.done("mock_codex#01", "ok")

    -- Idle topics are not reused without their number, and unknown ones are refused.
    h.say("/add mock_claude other")
    p = h.wait_prompt("mock_claude#03", 1)
    assert_true(not p:find("FIRST", 1, true) and not p:find("MORE", 1, true), p)
    h.done("mock_claude#03", "ok")
    for text, why in pairs({
      ["@mock_claude#7 x"] = "there is no topic mock_claude#07",
      ["/add mock_agy after:mock_codex#9 x"] = "there is no topic mock_codex#09",
      ["/add mock_agy see #r99"] = "there is no answer #r99",
    }) do
      local count = #g.messages
      h.notes = {}
      h.say(text)
      wait_for(function() return #h.notes > 0 end, 1000, "a reason")
      assert_true(h.notes[1]:find(why, 1, true) ~= nil, vim.inspect(h.notes))
      assert_true(#g.messages == count and not g:is_busy() and h.v:get_prompt_text() == text, "nothing should be sent: " .. text)
    end
    h.say("/add mock_agy x")
    h.wait_prompt("mock_agy#01", 1)
    h.done("mock_agy#01", "ok")

    local items
    require("huddle.completion").get_completions(g, "@mock_c", 0, 7, function(res) items = res.items end)
    wait_for(function() return items end, 5000, "completion")
    local topic = vim.iter(items):find(function(i) return i.label == "@mock_claude#02" end)
    assert_true(topic and topic.labelDetails.description == "second", vim.inspect(topic))
  end)
end)

run_test("channel: /add opens agents, and @ only calls those that are there", function()
  with_group(function(h)
    h.show_answers()
    local g, parse = h.g, h.group.parse_mentions
    local function refused(text, why)
      local count = #g.messages
      h.notes = {}
      h.say(text)
      wait_for(function() return #h.notes > 0 end, 1000, "a reason: " .. text)
      assert_true(h.notes[1]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
      assert_true(#g.messages == count and h.v:get_prompt_text() == text, "nothing should be sent: " .. text)
    end
    refused("@mock_claude x", "there is no mock_claude in this channel yet; /add mock_claude")
    refused("/add", "say which provider")
    refused("/add typo x", "no such provider: typo")
    refused("/add all x", "no such provider: all")
    refused("/add all", "no such provider: all")
    refused("/add mock_claude, please fix", "no such provider: please")
    refused("/add mock_claude#02 x", "no such provider")
    refused("/add mock_claude,mock_claude x", "twice")

    -- Without a task, no CLI is started, and the topic is still there after a restart.
    h.say("/add mock_claude @mock_codex")
    assert_true(g.topics["mock_claude#01"] and g.topics["mock_codex#01"] and not g:is_busy() and next(g.members) == nil, "idle")
    h.has("Added mock_claude#01, mock_codex#01")
    assert_true(h.v:get_prompt_text() == "", "sent")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    g = h.g
    h.has("Added mock_claude#01, mock_codex#01")

    refused("@mock_claude x", "@mock_claude does not say which one: @mock_claude#01; /add mock_claude")
    local function labels(line)
      local res
      require("huddle.completion").get_completions(g, line, 0, #line, function(got) res = got end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    for _, prefix in ipairs({ "/add mock_claude， ", "/add mock_claude，", "/add mock_claude:a，" }) do
      local line = prefix .. (vim.endswith(prefix, " ") and "" or "mock_co")
      local res
      require("huddle.completion").get_completions(g, line, 0, #line, function(got) res = got end)
      wait_for(function() return res end, 5000, "provider completion")
      local item = vim.iter(res.items):find(function(i) return i.label == "mock_codex" end)
      assert_true(item and item.textEdit.range.start.character == #prefix, line)
    end
    local at = labels("@mock_c")
    assert_true(vim.tbl_contains(at, "@mock_claude#01") and not vim.tbl_contains(at, "@all") and not vim.tbl_contains(at, "@mock_claude"), vim.inspect(at))
    assert_true(vim.tbl_contains(labels("/add "), "mock_claude") and not vim.tbl_contains(labels("/add "), "all"), "providers")
    assert_true(not vim.tbl_contains(labels("/add mock_claude,"), "mock_claude"), "not twice")

    h.say("@mock_claude#01 @mock_codex#01 hi")
    assert_true(vim.deep_equal(g.messages[#g.messages].to, { "mock_claude#01", "mock_codex#01" }), vim.inspect(g.messages))
    local p = h.wait_prompt("mock_claude#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find('You are "mock_claude#01"', 1, true) and not p:find("/add", 1, true), p)
    assert_true(g.topics["mock_claude#01"].title == "@mock_claude#01 @mock_codex#01 hi", g.topics["mock_claude#01"].title)

    -- With a task, next to an agent that is there. Several lines each have their own after:.
    h.say("/add mock_agy look at it, @mock_claude#01 too\n/add mock_claude after:mock_agy sum up")
    assert_true(vim.deep_equal(g.messages[#g.messages].to, { "mock_agy#01", "mock_claude#01", "mock_claude#02" }), vim.inspect(g.messages[#g.messages].to))
    h.has("## mock_claude#02\nWaiting for mock_agy#01\n")

    -- A log has no commands of the channel.
    local log = h.v._logs[g.members["mock_codex#01"]]
    log:append_prompt_text("/add mock_codex")
    log:submit()
    assert_true(not g.topics["mock_codex#02"] and log:get_prompt_text() == "/add mock_codex", "not added from a log")

    -- Not in code or quotes, nor in the middle of a line.
    assert_true(#parse("> /add mock_claude\n```\n/add mock_claude\n```\nuse /add mock_claude") == 0, "no command")
  end)
end)

run_test("channel: /add gives an agent a name of its own", function()
  with_group(function(h)
    h.show_answers()
    local function refused(text, why)
      local count = #h.g.messages
      h.notes = {}
      h.say(text)
      wait_for(function() return #h.notes > 0 end, 1000, "a reason: " .. text)
      assert_true(h.notes[1]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
      assert_true(#h.g.messages == count and h.v:get_prompt_text() == text, "nothing should be sent: " .. text)
    end
    for name, why in pairs({ mock_codex = "choose another", all = "choose another", user = "choose another", ["a/b"] = "cannot be a name", ["a#1"] = "cannot be a name", ["评审。"] = "cannot be a name" }) do
      refused("/add mock_claude:" .. name .. " x", why)
    end
    refused("/add all:x y", "no such provider: all")
    refused("/add mock_claude:a,mock_codex:a x", "twice")

    -- With a task; the name can be used in the same message.
    h.say("/add mock_claude:reviewer look\n/add mock_codex：评审 after:reviewer check it")
    assert_true(vim.deep_equal(h.g.messages[1].to, { "reviewer", "评审" }), vim.inspect(h.g.messages[1]))
    local p = h.wait_prompt("reviewer", 1)
    assert_true(p:find('You are "reviewer"', 1, true) and p:find('You run on "mock_claude"', 1, true), p)
    h.has("## 评审\nWaiting for reviewer\n")
    h.g.members["reviewer"]:_on_event({ type = "session", session_id = "s-1" })
    h.done("reviewer", "LOOKED")
    assert_true(h.wait_prompt("评审", 1):find("LOOKED", 1, true) ~= nil, "output of the dependency")
    h.has("## 评审 · [log](huddle://评审/")

    -- Numbers are not used up, names are.
    h.say("/add mock_claude plain")
    h.wait_prompt("mock_claude#01", 1)
    refused("/add mock_codex:reviewer x", "there is a reviewer in this channel already")
    refused("/add mock_codex:reviewer", "there is a reviewer in this channel already")

    -- /cancel, after: with the name, and a mention right before other text.
    h.go_on("@reviewer again")
    h.wait_prompt("reviewer", 2)
    h.go_on("@reviewer once more")
    h.say("/cancel @reviewer")
    h.finish.reviewer(nil, { stop_reason = "cancelled" })
    h.wait_prompt("reviewer", 3)
    h.done("reviewer", "ok")
    h.say("请@评审看看")
    assert_true(vim.deep_equal(h.g.messages[#h.g.messages].to, { "评审" }), vim.inspect(h.g.messages[#h.g.messages]))
    h.wait_prompt("评审", 2)
    -- It has two tasks now, and after: waits for both.
    h.say("/add mock_agy after:评审 sum up")
    h.has("## mock_agy#01\nWaiting for 评审")
    h.done("评审", "C2")
    assert_true(not h.prompts["mock_agy#01"], "the first task is not done")
    h.g.members["评审"]:_on_event({ type = "assistant_delta", text = "C1" })
    h.finish_by_key["评审"](nil, { stop_reason = "end_turn" })
    p = h.wait_prompt("mock_agy#01", 1)
    assert_true(p:find("C1", 1, true) and p:find("C2", 1, true), p)
    h.done("mock_agy#01", "ok")
    h.done("mock_claude#01", "ok")

    -- An edit keeps the task of the name, but cannot give the name to another provider.
    h.say("/add mock_claude busy")
    h.wait_prompt("mock_claude#02", 1)
    h.say("/add mock_codex:later after:mock_claude#02 a")
    local msg = h.g.messages[#h.g.messages]
    assert_true(h.g:begin_edit(msg), "editable")
    local ok, err = h.g:edit_message(msg, "/add mock_agy:later after:mock_claude#02 a")
    assert_true(not ok and err:find("there is a later", 1, true) ~= nil, tostring(err))
    assert_true(h.g:edit_message(msg, "/add mock_codex:later after:mock_claude#02 b"), "edited")
    assert_true(vim.deep_equal(msg.to, { "later" }) and #h.g:_tasks_of(msg) == 1, vim.inspect(msg.to))
    h.done("mock_claude#02", "ok")
    h.wait_prompt("later", 1)
    h.done("later", "ok")

    -- All of it is still there after a restart, also a name that has no answer yet.
    h.say("/add mock_agy:idle mock_codex:idle2")
    h.has("Added idle, idle2")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    local topics = h.g.topics
    assert_true(topics.reviewer.provider == "mock_claude" and topics["评审"].provider == "mock_codex", vim.inspect(topics))
    assert_true(topics.idle.provider == "mock_agy" and topics.idle2.provider == "mock_codex", vim.inspect(topics))
    h.go_on("@idle @reviewer hello")
    h.wait_prompt("idle", 1)
    h.wait_prompt("reviewer", 4)

    local function labels(line)
      local res
      require("huddle.completion").get_completions(h.g, line, 0, #line, function(got) res = got end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    assert_true(vim.tbl_contains(labels("@rev"), "@reviewer") and vim.tbl_contains(labels("@"), "@评审"), "names are completed")
    assert_true(vim.tbl_contains(labels("/add mock_claude:a,"), "mock_codex"), "more after a name")
    assert_true(#labels("/add mock_claude:a") == 0, "nothing to complete in a new name")
    assert_true(vim.tbl_contains(labels("@idle2 one @idle2 after:"), "idle2"), "two steps without a comma")
    assert_true(vim.tbl_contains(labels("@idle2 one @评审 two @idle2 after:"), "idle2"), "another agent in between")
    local after = labels("@idle2 after:reviewer,")
    assert_true(vim.deep_equal(after, { "idle" }), vim.inspect(after))
    assert_true(vim.deep_equal(labels("@later after:"), { "idle", "reviewer" }), "own names, not providers")
    assert_true(vim.deep_equal(labels("@idle after:"), { "idle", "reviewer" }), "also its own earlier task")
    h.say("/add mock_claude extra")
    h.wait_prompt("mock_claude#03", 1)
    assert_true(
      vim.deep_equal(labels("@later after:"), { "idle", "reviewer", "mock_claude#03" }),
      vim.inspect(labels("@later after:"))
    )
    h.done("mock_claude#03", "ok")

    -- The quick reply knows the name.
    h.done("reviewer", "HELLO")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.search("^## reviewer", "w")
    h.v:reply_at_cursor()
    assert_true(vim.api.nvim_win_get_config(0).relative ~= "", "reply window")
    vim.api.nvim_win_close(0, true)
  end)
end)

run_test("channel: /add sets the model and effort of an agent", function()
  with_group(function(h)
    h.show_answers()
    local function refused(text, why)
      local count = #h.g.messages
      h.notes = {}
      h.say(text)
      wait_for(function() return #h.notes > 0 end, 1000, "a reason: " .. text)
      assert_true(h.notes[1]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
      assert_true(#h.g.messages == count and h.v:get_prompt_text() == text, "nothing should be sent: " .. text)
    end
    local function options(name)
      return h.g.topics[name].options
    end
    local function cfg(name)
      return h.g.members[name].driver._opts.provider_cfg
    end
    refused("/add mock_claude model: opus", "model: needs a value")
    refused("/add mock_claude model:a model:b x", "is there twice")
    refused("/add mock_claude model:opus,mock_codex x", "an /add line each")
    refused("/add mock_claude model:--evil x", "cannot be the model")
    refused("/add mock_claude,mock_codex model:opus x", "a model belongs to one provider")

    -- Next to an `after:`, for each line on its own. In the task itself it is only text.
    h.say("/add mock_claude:dev effort:LOW model:opus[1m] look at model:x\n/add mock_codex after:dev effort:high check it")
    local msg = h.g.messages[#h.g.messages]
    assert_true(vim.deep_equal(msg.to, { "dev", "mock_codex#01" }), vim.inspect(msg))
    assert_true(vim.deep_equal(options("dev"), { model = "opus[1m]", effort = "low" }), vim.inspect(options("dev")))
    assert_true(vim.deep_equal(options("mock_codex#01"), { effort = "high" }), vim.inspect(options("mock_codex#01")))
    assert_true(h.g.topics.dev.title:find("look at model:x", 1, true) == 1, h.g.topics.dev.title)
    h.has("## mock_codex#01\nWaiting for dev\n")
    h.wait_prompt("dev", 1)
    assert_true(cfg("dev").model == "opus[1m]" and cfg("dev").effort == "low", vim.inspect(cfg("dev")))
    local cmd = table.concat(h.g.members.dev.driver._transport._opts.cmd, " ")
    assert_true(cmd:find("--model opus[1m] --effort low", 1, true) ~= nil, "flags: " .. cmd)
    h.g.members.dev:_on_event({ type = "session", session_id = "s-1" })
    h.done("dev", "ok")
    h.wait_prompt("mock_codex#01", 1)
    assert_true(h.g.members["mock_codex#01"].driver._effort == "high", "the default of the CLI does not replace it")

    -- Others of the provider are not affected.
    h.say("/add mock_claude plain")
    h.wait_prompt("mock_claude#01", 1)
    assert_true(options("mock_claude#01") == nil and cfg("mock_claude#01").effort == nil, "only for the new agent")

    -- An edit changes them as long as the agent has not started.
    h.say("/add mock_codex:later after:mock_claude#01 effort:low a")
    msg = h.g.messages[#h.g.messages]
    assert_true(h.g:begin_edit(msg) and h.g:edit_message(msg, "/add mock_codex:later after:mock_claude#01 effort:medium a"), "edited")
    assert_true(options("later").effort == "medium" and msg.options.later.effort == "medium", vim.inspect(msg))
    h.say("/add mock_claude:x,mock_agy after:mock_claude#01 y")
    msg = h.g.messages[#h.g.messages]
    assert_true(h.g:begin_edit(msg), "editable")
    local ok, err = h.g:edit_message(msg, "/add mock_claude:x,mock_agy model:opus after:mock_claude#01 y")
    assert_true(not ok and err:find("one provider", 1, true) ~= nil and options("x") == nil, tostring(err))
    h.g:end_edit(msg)

    -- Without a task, for several providers, and names that are separated by spaces.
    h.say("/add mock_agy,mock_claude effort:high")
    assert_true(options("mock_agy#02").effort == "high" and options("mock_claude#02").effort == "high", vim.inspect(h.g.topics))
    h.say("/add mock_claude:s1 mock_claude:s2 model:haiku")
    assert_true(options("s1").model == "haiku" and options("s2").model == "haiku", vim.inspect(h.g.topics))
    h.has("Added s1 (haiku), s2 (haiku)")

    -- They are kept by a restart and by /clear.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    h.has("Added s1 (haiku), s2 (haiku)")
    assert_true(vim.deep_equal(options("dev"), { model = "opus[1m]", effort = "low" }) and options("later").effort == "medium", vim.inspect(h.g.topics))
    h.go_on("@dev more")
    h.wait_prompt("dev", 2)
    assert_true(cfg("dev").model == "opus[1m]", "after a restart")
    h.v:clear()
    h.g = h.v.session
    assert_true(options("s1").model == "haiku" and options("dev").effort == "low", vim.inspect(h.g.topics))
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    assert_true(options("s1").model == "haiku", "after /clear and a restart")

    -- An effort that the CLI does not have is not ignored silently.
    h.say("/add mock_claude:odd effort:hgih x")
    h.wait_prompt("odd", 1)
    h.has("odd does not list the effort hgih, only low, medium, high")

    local function labels(line)
      local res
      require("huddle.completion").get_completions(h.g, line, 0, #line, function(got) res = got end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    assert_true(vim.deep_equal(labels("/add mock_claude:a mo"), { "model:" }), "option")
    assert_true(vim.deep_equal(labels("/add mock_claude after:odd model:opus "), { "effort:", "role:" }), "the other option")
    assert_true(vim.deep_equal(labels("/add mock_claude,mock_codex "), { "effort:", "role:" }), "no model for two providers")
    assert_true(vim.tbl_contains(labels("/add mock_claude model:"), "opus"), vim.inspect(labels("/add mock_claude model:")))
    assert_true(vim.tbl_contains(labels("/add mock_codex effort:h"), "high"), "efforts")
    assert_true(#labels("/add mock_claude fix the mo") == 0, "not in the task")

    local kinds = vim.tbl_map(function(token) return token.kind end, h.group.tokens({ "/add mock_claude model:opus after:odd effort:low x" }, { "odd" }))
    table.sort(kinds)
    assert_true(vim.deep_equal(kinds, { "command", "dep", "mention", "option", "option" }), vim.inspect(kinds))
  end)
end)

run_test("channel: /add completes the models and efforts of codex and agy before one of them runs", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local fake, count = dir .. "/agy", dir .. "/count"
  vim.fn.writefile({
    "#!/bin/sh",
    "echo x >> " .. count,
    "sleep 0.2",
    "printf 'gemini-x-high\\tGemini X (High)\\ngemini-x-xhigh\\tGemini X (XHigh)\\ngemini-x-low\\tGemini X (Low)\\n'",
    "printf 'orchestrator-x\\tOrchestrator (X)\\nopus-low\\tOpus (Low)\\nopus-high\\tOpus (High)\\n'",
  }, fake)
  vim.fn.setfperm(fake, "rwxr-xr-x")
  local providers = require("huddle.config").options.providers
  providers.fake_agy = { adapter = "agy", cmd = { fake, "acp" } }
  local ok, err = pcall(with_group, function(h)
    local function ask(line, cb)
      require("huddle.completion").get_completions(h.g, line, 0, #line, cb)
    end
    local function check(line, expected)
      local res
      ask(line, function(got) res = got end)
      wait_for(function() return res end, 5000, "completion of " .. line)
      local got = vim.tbl_map(function(i) return i.label end, res.items)
      assert_true(vim.deep_equal(got, expected), line .. " -> " .. vim.inspect(got))
    end
    check("/add mock_codex model:", { "gpt-5-codex" })
    check("/add mock_codex effort:", { "low", "medium", "high" })

    ask("/add fake_agy ", function() end)
    ask("/add fake_agy model:", function() end)
    check("/add fake_agy model:", { "gemini-x", "orchestrator-x", "opus" })
    check("/add fake_agy model:gemini-x effort:", { "low", "high", "xhigh" })
    check("/add fake_agy model:opus effort:", { "low", "high" })
    check("/add fake_agy model:opus-high effort:", { "low", "high" })
    check("/add fake_agy model:orchestrator-x effort:", {})
    check("/add fake_agy,mock_codex effort:", { "low", "high" })
    assert_true(#vim.fn.readfile(count) == 1, "the CLI is asked once")
  end)
  providers.fake_agy = nil
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end)

run_test("channel: /tasks also lists idle agents, and @ mentions one", function()
  with_group(function(h)
    local function panel_text()
      vim.api.nvim_set_current_buf(h.v.buf)
      h.say("/tasks")
      wait_for(function() return h.v._tasks_panel end, 1000, "panel")
      return buf_text(h.v._tasks_panel.buf)
    end
    local function press(row, key)
      vim.api.nvim_win_set_cursor(h.v._tasks_panel.win, { row, 0 })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "xt", false)
    end
    assert_true(panel_text():find("no agent in this channel yet", 1, true) ~= nil, "empty")
    press(1, "@")
    h.v._tasks_panel.close()
    h.say("/add mock_agy:helper effort:high")
    h.say("/add mock_codex one")
    h.wait_prompt("mock_codex#01", 1)
    h.done("mock_codex#01", "ONE")
    h.say("/add mock_claude work")
    h.wait_prompt("mock_claude#01", 1)
    local count = #h.g.messages
    local text = panel_text()
    assert_true(#h.v._tasks_panel.list == 3 and h.v._tasks_panel.list[1].name == "mock_claude#01", text)
    assert_true(text:find("helper%s+idle · no answer yet\n    mock_agy · [^\n]*high") ~= nil, text)
    assert_true(text:find("mock_codex#01%s+idle · last answer #r1\n    one") ~= nil, text)
    -- An agent without an answer has no place to go to; the other one has.
    press(3, "<CR>")
    h.noted("helper has no answer yet")
    assert_true(h.v._tasks_panel ~= nil, "stays open")
    press(5, "<CR>")
    assert_true(h.v._tasks_panel == nil and h.v:topic_at_cursor() == "mock_codex#01", "went to the last answer")
    panel_text()
    press(3, "@")
    assert_true(h.v._tasks_panel == nil and h.v:get_prompt_text() == "@helper ", h.v:get_prompt_text())
    assert_true(#h.g.messages == count, "not posted")

    -- Commands that are gone are not sent as messages.
    for text_, why in pairs({ ["/bots"] = "/tasks", ["/resume @helper"] = "/retry", ["/star"] = "last used" }) do
      h.say(text_)
      h.noted(why)
      assert_true(#h.g.messages == count, "not posted: " .. text_)
    end
  end)
end)

run_test("channel: @all is only text, and after: takes only agents", function()
  with_group(function(h)
    h.show_answers()
    local g, parse = h.g, h.group.parse_mentions
    h.say("/add mock_agy,mock_claude,mock_codex")
    assert_true(#parse("请@all看看 @all", g:topic_names()) == 0, "no mention")
    local names, after, last = parse("@mock_claude#01 fix, @all look", g:topic_names())
    assert_true(vim.deep_equal(names, { "mock_claude#01" }) and last == "mock_claude#01" and after.all == nil, vim.inspect({ names, after, last }))
    -- An `after:` behind it belongs to nobody.
    local text = "@mock_claude#01 fix, @all after:mock_codex#01 look"
    after = select(2, parse(text, g:topic_names()))
    assert_true(vim.deep_equal(after["mock_claude#01"], {}) and select(7, parse(text, g:topic_names())), vim.inspect(after))
    h.say(text)
    h.noted("put after: behind the agent that has to wait")
    assert_true(#g.messages == 1 and not g:is_busy(), "not sent")
    h.v:clear_prompt()

    -- A note, as any other message that mentions nobody.
    h.go_on("@all first")
    assert_true(#g.messages == 2 and not g:is_busy() and next(g.members) == nil, "nobody is called")

    -- Neither everyone nor a provider is one agent.
    local count = #g.messages
    for text, why in pairs({
      ["@mock_agy#01 @mock_codex#01 review\n/add mock_claude:sum after:all sum up"] = "after:all does not say which agent",
      ["@mock_agy#01 review @mock_claude#01 after:all sum up @mock_codex#01 after:mock_claude#01 check"] = "after:all does not say which agent",
      ["@mock_agy#01 review\n/add mock_claude:sum after:mock_agy sum up"] = "after:mock_agy does not say which agent",
    }) do
      h.notes = {}
      h.say(text)
      h.noted(why)
      assert_true(#g.messages == count and not g:is_busy() and not g.topics.sum and h.v:get_prompt_text() == text, "not sent")
    end
    h.v:clear_prompt()

    h.go_on("@mock_agy#01 @mock_codex#01 review\n/add mock_claude:sum after:mock_agy#01,mock_codex#01 sum up")
    h.wait_prompt("mock_agy#01", 1)
    h.wait_prompt("mock_codex#01", 1)
    h.has("## sum\nWaiting for mock_agy#01, mock_codex#01\n")
    h.done("mock_agy#01", "AGY1")
    assert_true(#(h.prompts.sum or {}) == 0, "waits for both")
    h.done("mock_codex#01", "CODEX1")
    local p = h.wait_prompt("sum", 1)
    assert_true(p:find("AGY1", 1, true) and p:find("CODEX1", 1, true), p)
    h.done("sum", "ok")

    local function labels(line)
      local res
      require("huddle.completion").get_completions(g, line, 0, #line, function(r) res = r end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    assert_true(not vim.tbl_contains(labels("@al"), "@all"), "@all is not offered")
    assert_true(vim.deep_equal(labels("@mock_agy#01 x, @mock_claude#01 after:"), { "mock_agy#01" }), vim.inspect(labels("@mock_agy#01 x, @mock_claude#01 after:")))
  end)
end)

run_test("channel: /remove takes agents out", function()
  with_group(function(h)
    h.show_answers()
    local g = h.g
    local function refused(text, why)
      h.notes = {}
      h.say(text)
      vim.wait(200, function() return #h.notes > 0 end, 5)
      assert_true(h.v:get_prompt_text() == text and (h.notes[1] or ""):find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
    end
    refused("/remove all", "no agent in this channel")
    h.say("note")
    h.say("/add mock_claude:dev,mock_codex OLD_TASK")
    h.wait_prompt("dev", 1)
    h.wait_prompt("mock_codex#01", 1)
    h.done("dev", "OLD_ANSWER")
    refused("/remove", "/remove @dev, @mock_codex#01, or all")
    refused("/remove @mock_codex#07", "mock_codex#07 is not in this channel")
    refused("/remove @dev please", "takes only names")
    local items
    require("huddle.completion").get_completions(g, "/remove @", 0, 9, function(res) items = res.items end)
    wait_for(function() return items end, 5000, "completion")
    assert_true(#items == 3 and items[1].label == "@dev", vim.inspect(items))

    -- Its running and waiting tasks end, and what waits for them does not hang.
    h.go_on("@dev again")
    h.wait_prompt("dev", 2)
    h.go_on("@dev later")
    h.go_on("@mock_codex#01 after:dev then")
    local dev = g.members["dev"]
    local log = h.v._logs[dev]
    h.say("/remove @dev")
    vim.wait(50)
    assert_true(dev.state == "stopped" and not g.topics["dev"] and not g.members["dev"], "gone")
    h.has("Cancelled: dev was removed")
    h.has("Not run: it waits for dev, which was removed")
    h.has("Removed dev.")
    h.has("OLD_ANSWER")
    assert_true(g._running["mock_codex#01"] ~= nil and #g._tasks == 1, "others go on")

    -- Nothing turns into a note by mistake.
    local count = #g.messages
    h.notes = {}
    log:append_prompt_text("hello")
    log:submit()
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.search("^## dev", "w")
    h.v:reply_at_cursor()
    vim.wait(200, function() return #h.notes == 2 end, 5)
    assert_true(#g.messages == count and #h.notes == 2 and h.notes[2]:find("dev was removed", 1, true) ~= nil, vim.inspect(h.notes))

    -- The answer can still be referred to. The name can be used again, for an agent that knows nothing of the old one.
    local function add_again(n)
      h.say("/add mock_agy:dev NEW_TASK")
      local p = h.wait_prompt("dev", n)
      assert_true(p:find("NEW_TASK", 1, true) and p:find("\nnote\n", 1, true) and not p:find("OLD_ANSWER", 1, true) and not p:find("@dev again", 1, true) and not p:find("/remove", 1, true), p)
      h.done("dev", "NEW_ANSWER")
    end
    add_again(3)
    h.go_on("@dev see #r1")
    assert_true(h.wait_prompt("dev", 4):find("OLD_ANSWER", 1, true) ~= nil, "referred to")
    h.done("dev", "ok")
    h.done("mock_codex#01", "CODEX")
    h.say("/remove @dev, mock_codex")
    assert_true(next(g.topics) == nil, vim.inspect(g.topics))

    -- The same after a restart; numbers are not used again.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    g = h.g
    assert_true(next(g.topics) == nil and next(g._session_ids) == nil, vim.inspect(g.topics))
    add_again(5)
    h.say("/add mock_codex x")
    h.wait_prompt("mock_codex#02", 1)
    h.say("/remove all")
    h.say("/clear")
    assert_true(#h.v.session.messages == 0 and vim.fn.filereadable(h.group.log_path(h.cwd)) == 0, "nothing is left")
  end)
end)

run_test("channel: a topic resumes its session after a restart or when its process was stopped", function()
  with_group(function(h)
    local session_mod = require("huddle.session")
    local orig_new, started, fail = session_mod.new, {}, false
    session_mod.new = function(...)
      local s = orig_new(...)
      s.driver.is_running = function() return true end
      s.driver.start = function(_, id, cb)
        started[#started + 1] = id or "new"
        local seq = #started
        vim.schedule(function()
          if id and fail then
            cb({ message = "no such session" })
            return
          elseif id then
            s:_on_event({ type = "user", text = "replayed question", replayed = true })
            s:_on_event({ type = "assistant_delta", text = "REPLAYED" })
          end
          cb(nil, { session_id = id or ("s" .. seq) })
        end)
      end
      return s
    end
    local orig_idle = h.group.MAX_IDLE
    local ok, err = pcall(function()
      h.say("/add mock_claude one")
      h.wait_prompt("mock_claude#01", 1)
      h.done("mock_claude#01", "ONE")
      h.say("note")

      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      h.open()
      h.go_on("@mock_claude#01 two")
      local p = h.wait_prompt("mock_claude#01", 2)
      assert_true(vim.deep_equal(started, { "new", "s1" }), vim.inspect(started))
      assert_true(p:find(">\nnote\n", 1, true) and not p:find("ONE", 1, true) and not p:find("You are", 1, true), "only what is new: " .. p)
      h.done("mock_claude#01", "TWO")
      assert_true(h.g.messages[#h.g.messages].text == "TWO", "replayed text is not the answer: " .. h.g.messages[#h.g.messages].text)

      -- Too many idle processes: the oldest is stopped, and its log goes on in the same buffer.
      h.group.MAX_IDLE = 1
      local old = h.g.members["mock_claude#01"]
      local log = h.v._logs[old]
      h.say("/add mock_codex x")
      h.wait_prompt("mock_codex#01", 1)
      h.done("mock_codex#01", "X")
      assert_true(old.state == "stopped" and h.g.members["mock_codex#01"].state == "idle", old.state)
      log:append_prompt_text("three")
      log:submit()
      h.wait_prompt("mock_claude#01", 3)
      assert_true(started[#started] == "s1", vim.inspect(started))
      assert_true(log.session == h.g.members["mock_claude#01"] and log.session ~= old, "same log, new process")
      -- The title of an earlier task opens it too.
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      vim.fn.search("^## mock_claude#01 · #r2", "w")
      assert_true(h.v:open_log_at_cursor() and vim.api.nvim_get_current_buf() == log.buf, "should open the same log")
      assert_true(buf_text(log.buf):find("REPLAYED", 1, true) and buf_text(log.buf):find("three", 1, true), buf_text(log.buf))
      h.done("mock_claude#01", "THREE")

      -- The session is gone: a new one gets the messages of the topic.
      h.g:stop()
      fail = true
      h.go_on("@mock_claude#01 four")
      p = h.wait_prompt("mock_claude#01", 4)
      assert_true(started[#started] == "new", vim.inspect(started))
      for _, part in ipairs({ "You are", "ONE", "TWO", "THREE", "@mock_claude#01 two", "note" }) do
        assert_true(p:find(part, 1, true) ~= nil, "missing " .. part .. ": " .. p)
      end
      assert_true(not p:find(">\nX\n", 1, true), "not of other topics: " .. p)
      h.done("mock_claude#01", "FOUR")
      assert_true(not h.g:is_busy() and h.g.messages[#h.g.messages].text == "FOUR", "done")

      -- The same if the CLI finds out only when it has the prompt, but not if the user stops it.
      fail = false
      h.g:stop()
      h.go_on("@mock_claude#01 five")
      h.wait_prompt("mock_claude#01", 5)
      local count = #started
      h.g.members["mock_claude#01"].driver._opts.on_exit(1, 0, false)
      p = h.wait_prompt("mock_claude#01", 6)
      assert_true(#started == count + 1 and started[#started] == "new" and p:find("FOUR", 1, true) ~= nil, p)
      h.done("mock_claude#01", "FIVE")
      h.g:stop()
      h.go_on("@mock_claude#01 six")
      h.wait_prompt("mock_claude#01", 7)
      count = #started
      h.g:stop()
      vim.wait(50)
      assert_true(not h.g:is_busy() and #started == count, "a stopped task is not started again")
    end)
    session_mod.new, h.group.MAX_IDLE = orig_new, orig_idle
    assert_true(ok, tostring(err))
  end)
end)
