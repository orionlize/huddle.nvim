local t = require("helpers")
local bc = require("huddle")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group

run_test("channel: a message can be edited while an agent has not started on it", function()
  with_group(function(h)
    local g = h.g
    local function press(key, find)
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      if find then
        local row
        for i, line in ipairs(vim.api.nvim_buf_get_lines(h.v.buf, 0, -1, false)) do
          row = line:find(find, 1, true) and i or row
        end
        assert_true(row ~= nil, "no line with " .. find)
        vim.api.nvim_win_set_cursor(0, { row, 0 })
      end
      local map = vim.fn.maparg(key, "n", false, true)
      map.callback()
      vim.wait(30)
    end
    local edit = "\\e"
    local function refused(text, why)
      local u = h.last_user()
      local before = vim.deepcopy({ u.text, u.to, #g._tasks })
      h.say(text)
      vim.wait(30)
      assert_true(h.notes[#h.notes]:find(why, 1, true) ~= nil, text .. ": " .. vim.inspect(h.notes))
      assert_true(h.v:get_prompt_text() == text and h.v._edit ~= nil, "still editing: " .. text)
      assert_true(vim.deep_equal(before, { u.text, u.to, #g._tasks }), "nothing changed: " .. text)
    end

    -- One agent works, the other waits. The waiting one is on hold during the edit, and the draft comes back.
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex after:mock_claude b")
    h.wait_prompt("mock_claude#01", 1)
    h.v:append_prompt_text("my draft")
    press(edit, "mock_codex#01")
    assert_true(h.v:get_prompt_text() == "/add mock_claude,mock_codex @mock_claude a @mock_codex after:mock_claude b", h.v:get_prompt_text())
    h.done("mock_claude#01", "A_DONE")
    assert_true(not h.prompts["mock_codex#01"] and not g:is_busy(), "on hold")
    refused("no mention", "has to mention an agent")
    refused("/add mock_codex b2", "has to stay in it")
    refused("/add mock_claude a, @mock_codex#07 b2", "there is no topic")
    refused("/add mock_claude,mock_codex a #r9 b2", "no answer #r9")
    refused("/add mock_claude a\n/add mock_codex after:mock_agy b\n/add mock_agy after:mock_codex c", "whose task comes later in the message")
    h.say("/add mock_claude,mock_codex @mock_claude a @mock_codex after:mock_claude b2")
    local p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find('edited="true" needs_reply="true">\n/add mock_claude,mock_codex @mock_claude a @mock_codex after:mock_claude b2', 1, true) and p:find("A_DONE", 1, true), p)
    vim.wait(30)
    assert_true(h.notes[#h.notes]:find("does not reach: mock_claude#01", 1, true) ~= nil, vim.inspect(h.notes))
    assert_true(h.v:get_prompt_text() == "my draft" and #h.non_acks() == 2, "draft is back; no new message")
    h.has("## You (edited)\n/add mock_claude,mock_codex @mock_claude a @mock_codex after:mock_claude b2")

    -- It has started, so there is nothing to edit.
    press(edit, "b2")
    assert_true(not h.v._edit and h.notes[#h.notes]:find("no agent is waiting", 1, true) ~= nil, vim.inspect(h.notes))
    h.v:focus_prompt(false)
    press(edit)
    assert_true(not h.v._edit and h.notes[#h.notes]:find("no message is waiting", 1, true) ~= nil, vim.inspect(h.notes))

    -- <C-c> in the prompt leaves the message as it was; the later task of the topic does not overtake it.
    h.go_on("@mock_codex#01 c")
    h.go_on("@mock_codex#01 d")
    press(edit, "@mock_codex#01 c")
    h.v:append_prompt_text("typed")
    h.done("mock_codex#01", "B_DONE")
    assert_true(#h.prompts["mock_codex#01"] == 1, "neither starts")
    h.v:focus_prompt(false)
    press("<C-c>")
    p = h.wait_prompt("mock_codex#01", 2)
    assert_true(p:find('needs_reply="true">\n@mock_codex#01 c\n', 1, true) and not p:find("edited", 1, true), p)
    assert_true(h.v:get_prompt_text() == "", "the draft was empty")

    -- The only waiting message is found from the prompt. Agents can be exchanged.
    h.v:focus_prompt(false)
    press(edit)
    h.say("/add mock_agy after:mock_codex#01 d2 #r1")
    h.has("Cancelled: no longer mentioned in the message")
    h.has("## mock_agy#01\nWaiting for mock_codex#01")
    h.done("mock_codex#01", "C_DONE")
    p = h.wait_prompt("mock_agy#01", 1)
    assert_true(p:find("C_DONE", 1, true) and p:find("A_DONE", 1, true) and #h.prompts["mock_codex#01"] == 2, p)
    h.done("mock_agy#01", "D_DONE")
    assert_true(#g._tasks == 0, "all done")

    -- The log has the new text once, at its place.
    local lines = vim.fn.readfile(h.group.log_path(h.cwd))
    assert_true(#lines == #g.messages, vim.inspect(lines))
    for i, line in ipairs(lines) do
      assert_true(vim.json.decode(line).text == g.messages[i].text, line)
    end
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    h.has("## You (edited)\n/add mock_agy after:mock_codex#01 d2 #r1")
    h.lacks("@mock_codex#01 d\n")
  end)
end)

run_test("channel: editing a blocked message, and cancelling during an edit", function()
  with_group(function(h)
    local g = h.g
    local function edit(msg)
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:focus_prompt(false)
      h.v:edit_message()
      assert_true(h.v._edit and h.v._edit.msg.text == msg, "editing " .. msg .. vim.inspect(h.notes))
    end
    h.say("/add mock_claude a")
    h.wait_prompt("mock_claude#01", 1)
    g.members["mock_claude#01"].driver.cancel = function() h.finish["mock_claude#01"](nil, { stop_reason = "cancelled" }) end
    h.say("/add mock_codex after:mock_claude#01 b")
    g:cancel_topic("mock_claude#01")
    wait_for(function() return not g._running["mock_claude#01"] end, 5000, "cancelled")
    vim.wait(30)

    -- With the same after: it stays blocked; without it, it runs.
    edit("/add mock_codex after:mock_claude#01 b")
    h.say("/add mock_codex after:mock_claude#01 b2")
    assert_true(not h.prompts["mock_codex#01"] and not g:is_busy(), "stays blocked")
    edit("/add mock_codex after:mock_claude#01 b2")
    h.say("/add mock_codex b3")
    local p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find("/add mock_codex b3", 1, true) ~= nil, p)

    -- Cancelling the task ends the edit, but what was typed stays.
    h.go_on("@mock_codex#01 c")
    edit("@mock_codex#01 c")
    h.v:append_prompt_text("more")
    g:cancel_named("@mock_codex#01")
    vim.wait(30)
    assert_true(h.v._edit ~= nil, "only the running task was cancelled")
    for _, task in ipairs(vim.list_slice(g._tasks)) do
      g:cancel_task(task)
    end
    vim.wait(30)
    assert_true(not h.v._edit and h.v:get_prompt_text() == "@mock_codex#01 c\nmore", h.v:get_prompt_text())
    h.v:clear_prompt()
  end)
end)

run_test("channel: an edit keeps the tasks that its after: meant", function()
  with_group(function(h)
    local g = h.g
    local function edit(msg, text)
      assert_true(g:begin_edit(msg), "editable: " .. msg.text)
      return g:edit_message(msg, text)
    end
    h.say("/add mock_claude busy")
    h.wait_prompt("mock_claude#01", 1)
    h.say("/add mock_codex a")
    h.wait_prompt("mock_codex#01", 1)
    h.go_on("@mock_claude#01 after:mock_codex#01 b")
    local kept = h.last_user()
    h.go_on("@mock_claude#01 c")
    local added = h.last_user()
    h.done("mock_codex#01", "FIRST_ANSWER")
    h.go_on("@mock_codex#01 again")
    h.wait_prompt("mock_codex#01", 2)

    -- A refused edit in between changes nothing. The first task is over, and it is still the one that is meant.
    assert_true(not edit(kept, "@mock_claude#01 after:mock_codex#01 b #r99"), "refused")
    assert_true(edit(kept, "@mock_claude#01 after:mock_codex#01 b2"), "edited")
    -- An `after:` that an edit adds is about what is unfinished then.
    assert_true(edit(added, "@mock_claude#01 after:mock_codex#01 c2"), "after: added")
    h.done("mock_codex#01", "SECOND_ANSWER")
    assert_true(edit(added, "@mock_claude#01 c3"), "after: removed")
    local ok, err = edit(added, "@mock_claude#01 after:mock_codex#01 c4")
    assert_true(not ok and err:find("use #r2 instead of after:", 1, true) ~= nil and added.text == "@mock_claude#01 c3", tostring(err))
    g:end_edit(added)
    assert_true(edit(added, "@mock_claude#01 c4 #r2"), "with the id")

    for i, answer in ipairs({ "FIRST_ANSWER", "SECOND_ANSWER" }) do
      h.done("mock_claude#01", "DONE")
      local p = h.wait_prompt("mock_claude#01", i + 1)
      for _, other in ipairs({ "FIRST_ANSWER", "SECOND_ANSWER" }) do
        assert_true((p:find(other, 1, true) ~= nil) == (other == answer), "expected only " .. answer .. ": " .. p)
      end
    end
  end)
end)

run_test("channel: edits of equal messages, and edits after a failed write, are saved", function()
  with_group(function(h)
    local g = h.g
    local path = h.group.log_path(h.cwd)
    local function check()
      local lines = vim.fn.readfile(path)
      assert_true(#lines == #g.messages, vim.inspect(lines))
      for i, line in ipairs(lines) do
        assert_true(vim.json.decode(line).text == g.messages[i].text, i .. ": " .. vim.inspect(lines))
      end
    end
    local function edit(msg, text)
      assert_true(g:begin_edit(msg) and g:edit_message(msg, text), "edited: " .. text)
    end
    h.say("/add mock_claude busy")
    h.wait_prompt("mock_claude#01", 1)
    -- Logs of older versions have no uid, so their lines can be equal.
    local time, hrtime = os.time, vim.uv.hrtime
    local now, now_ns = time(), hrtime()
    os.time = function(...) return select("#", ...) > 0 and time(...) or now end
    vim.uv.hrtime = function() return now_ns end
    local ok, err = pcall(function()
      for _ = 1, 3 do
        h.go_on("@mock_claude#01 same")
      end
    end)
    os.time, vim.uv.hrtime = time, hrtime
    assert_true(ok, tostring(err))
    local users = vim.tbl_filter(function(m) return m.from == "user" end, g.messages)
    local user_lines = {}
    for _, line in ipairs(vim.fn.readfile(path)) do
      if vim.json.decode(line).from == "user" then user_lines[#user_lines + 1] = line end
    end
    assert_true(user_lines[2] == user_lines[3] and user_lines[3] == user_lines[4], "equal lines")
    edit(users[2], "@mock_claude#01 first")
    check()
    edit(users[4], "@mock_claude#01 third")
    check()
    edit(users[3], "@mock_claude#01 second")
    check()

    -- The write fails once: the old log stays, and the next edit is saved.
    local function failing(name, text)
      local orig = vim.fn[name]
      vim.fn[name] = function() return -1 end
      local done, why = pcall(edit, users[2], text)
      vim.fn[name] = orig
      assert_true(done, tostring(why))
      local saved_users = vim.tbl_filter(function(l) return vim.json.decode(l).from == "user" end, vim.fn.readfile(path))
      assert_true(vim.json.decode(saved_users[2]).text ~= text, "not saved")
    end
    failing("writefile", "@mock_claude#01 lost")
    edit(users[2], "@mock_claude#01 saved")
    check()
    failing("rename", "@mock_claude#01 lost again")
    -- Saving the same text once more is enough.
    edit(users[2], "@mock_claude#01 lost again")
    check()
  end)
end)

run_test("channel: an edit from the prompt does not guess between several waiting messages", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude a")
    h.wait_prompt("mock_claude#01", 1)
    h.say("/add mock_codex after:mock_claude#01 b")
    h.say("/add mock_agy after:mock_claude#01 c")
    h.v:append_prompt_text("my draft")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:focus_prompt(false)
    h.v:edit_message()
    vim.wait(30)
    assert_true(h.notes[#h.notes] and h.notes[#h.notes]:find("several messages are waiting", 1, true) ~= nil, vim.inspect(h.notes))
    assert_true(not h.v._edit and h.v:get_prompt_text() == "my draft", "the draft stays")
    assert_true(not g.messages[2].editing and not g.messages[3].editing, "none is on hold")
  end)
end)

run_test("channel: what a message waits for can end or go on during an edit", function()
  -- Each case starts with an edit of a message that waits for a running task.
  local function case(fn)
    with_group(function(h)
      h.say("/add mock_claude a")
      h.wait_prompt("mock_claude#01", 1)
      h.g.members["mock_claude#01"].driver.cancel = function() h.finish["mock_claude#01"](nil, { stop_reason = "cancelled" }) end
      h.say("/add mock_codex after:mock_claude#01 b")
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:focus_prompt(false)
      h.v:edit_message()
      assert_true(h.v._edit ~= nil, "editing")
      function h.still_editing()
        vim.wait(30)
        assert_true(h.v._edit ~= nil and h.v:get_prompt_text() == "/add mock_codex after:mock_claude#01 b", "still editing")
        assert_true(not h.prompts["mock_codex#01"], "on hold")
      end
      fn(h)
    end)
  end

  -- It failed: with the same after: the message is not run; without it, it is.
  case(function(h)
    h.finish["mock_claude#01"]("boom")
    h.still_editing()
    h.say("/add mock_codex after:mock_claude#01 b2")
    h.has("Not run: mock_claude#01 did not finish")
    assert_true(not h.prompts["mock_codex#01"] and #h.g._tasks == 0, "dropped")
  end)
  case(function(h)
    h.finish["mock_claude#01"]("boom")
    h.still_editing()
    h.say("/add mock_codex b2")
    assert_true(h.wait_prompt("mock_codex#01", 1):find("/add mock_codex b2", 1, true) ~= nil, "runs")
  end)
  -- It was cancelled: the message is blocked when the edit is left.
  case(function(h)
    h.g:cancel_topic("mock_claude#01")
    h.still_editing()
    h.v:focus_prompt(false)
    h.v:cancel_at_cursor()
    assert_true(not h.v._edit, "left")
    assert_true(not h.prompts["mock_codex#01"] and not h.g:is_busy(), "blocked")
  end)
  -- It was cancelled and retried: the message waits for the new attempt.
  case(function(h)
    h.g:cancel_topic("mock_claude#01")
    h.still_editing()
    assert_true(h.g:retry_named("mock_claude#01"), "retried")
    h.wait_prompt("mock_claude#01", 2)
    h.still_editing()
    h.say("/add mock_codex after:mock_claude#01 b2")
    h.done("mock_claude#01", "SECOND_TRY")
    assert_true(h.wait_prompt("mock_codex#01", 1):find("SECOND_TRY", 1, true) ~= nil, "gets the new answer")
  end)
end)

run_test("channel: an edit survives /clear in the prompt, another channel, and a closed window", function()
  with_group(function(h)
    local g, v = h.g, h.v
    h.say("/add mock_claude a")
    h.wait_prompt("mock_claude#01", 1)
    h.say("/add mock_codex after:mock_claude#01 b")
    vim.api.nvim_set_current_buf(v.buf)
    v:focus_prompt(false)
    v:edit_message()

    -- The prompt is the text of the message, not a command.
    h.say("/clear")
    vim.wait(30)
    assert_true(v.session == g and #h.non_acks() == 2, "not cleared")
    assert_true(v._edit ~= nil and v:get_prompt_text() == "/clear", "still editing")
    assert_true(h.last_user().text == "/add mock_codex after:mock_claude#01 b", "not changed")

    v:_set_prompt("/add mock_codex after:mock_claude#01 b2")
    local other = bc.open_channel({ cwd = h.cwd, channel = "other" })
    table.insert(h.views, other)
    assert_true(other ~= v and not other._edit, "only in its own channel")
    vim.cmd("new")
    for _, win in ipairs(vim.fn.win_findbuf(v.buf)) do
      vim.api.nvim_win_close(win, true)
    end
    assert_true(#vim.fn.win_findbuf(v.buf) == 0, "hidden")
    h.done("mock_claude#01", "A_DONE")
    assert_true(not h.prompts["mock_codex#01"], "on hold while hidden")

    assert_true(bc.open_channel({ cwd = h.cwd }) == v, "the same chat")
    assert_true(v._edit ~= nil and v:get_prompt_text() == "/add mock_codex after:mock_claude#01 b2", v:get_prompt_text())
    v:submit()
    local p = h.wait_prompt("mock_codex#01", 1)
    assert_true(p:find("/add mock_codex after:mock_claude#01 b2", 1, true) and p:find("A_DONE", 1, true), p)
  end)
end)

do
  local function names(list)
    local out = vim.tbl_map(function(item) return type(item) == "table" and item.name or item end, list)
    table.sort(out)
    return table.concat(out, " ")
  end
  -- Only the mocks, so that the real CLIs are not started.
  local function with_mocks(fn)
    local options = require("huddle.config").options
    local all_providers = options.providers
    options.providers = {}
    for _, name in ipairs({ "mock_agy", "mock_claude", "mock_codex" }) do
      options.providers[name] = all_providers[name]
    end
    local ok, err = pcall(with_group, function(h)
      function h.edit(msg, text)
        assert_true(h.g:begin_edit(msg), "editable: " .. msg.text)
        return h.g:edit_message(msg, text)
      end
      function h.task(msg, name)
        return vim.iter(h.g:_tasks_of(msg)):find(function(task) return task.name == name end)
      end
      fn(h)
    end)
    options.providers = all_providers
    assert_true(ok, tostring(err))
  end

  run_test("channel: an edit can add and take out mentions", function()
    with_mocks(function(h)
      local g = h.g
      h.say("/add mock_codex")
      h.say("/add mock_agy busy")
      h.wait_prompt("mock_agy#01", 1)
      h.say("/add mock_claude after:mock_agy#01 x")
      local msg = h.last_user()
      local claude = h.task(msg, "mock_claude#01")
      assert_true(h.edit(msg, "@mock_claude#01 after:mock_agy#01 @mock_codex#01 after:mock_agy#01 x2"))
      assert_true(names(msg.to) == "mock_claude#01 mock_codex#01", names(msg.to))
      assert_true(h.task(msg, "mock_claude#01") == claude, "keeps its task")
      for _, name in ipairs(msg.to) do
        local task = h.task(msg, name)
        assert_true(names(task.deps) == "mock_agy#01", name .. ": " .. names(task.deps))
      end

      assert_true(h.edit(msg, "@mock_claude#01 after:mock_agy#01 x3"))
      assert_true(names(msg.to) == "mock_claude#01" and #g._tasks == 2, names(msg.to))
      assert_true(names(claude.deps) == "mock_agy#01", "asked alone again")
    end)
    -- `after:` can wait for an agent that has started on the same message.
    with_mocks(function(h)
      h.say("/add mock_agy")
      h.say("/add mock_claude,mock_codex @mock_claude x @mock_codex after:mock_claude y")
      h.wait_prompt("mock_claude#01", 1)
      local msg = h.last_user()
      assert_true(h.edit(msg, "@mock_claude#01 x @mock_codex#01 after:mock_claude#01 z"))
      local deps = names(h.task(msg, "mock_codex#01").deps)
      assert_true(deps == "mock_claude#01", deps)
    end)
  end)

  run_test("channel: a refused edit changes nothing", function()
    with_mocks(function(h)
      local g = h.g
      h.say("/add mock_codex a")
      h.wait_prompt("mock_codex#01", 1)
      h.done("mock_codex#01", "A_DONE")
      h.say("/add mock_agy busy")
      h.wait_prompt("mock_agy#01", 1)
      h.say("/add mock_claude")
      h.go_on("@mock_claude#01 after:mock_agy#01 @mock_codex#01 after:mock_agy#01 x #r1")
      local msg = h.last_user()
      local path = h.group.log_path(h.cwd)
      local function snapshot()
        local tasks = vim.tbl_map(function(task)
          return {
            name = task.name,
            state = task.state,
            mention = task.mention,
            deps = names(task.deps),
            refs = vim.tbl_map(function(ref) return ref.text end, task.refs),
            after = vim.deepcopy(task.after),
            after_at = vim.deepcopy(task.after_at),
          }
        end, g:_tasks_of(msg))
        return {
          text = msg.text, to = vim.deepcopy(msg.to), edited = msg.edited, tasks = tasks,
          count = { #g._tasks, #g._items, #g.messages }, log = vim.fn.readfile(path),
        }
      end
      local before = snapshot()
      assert_true(#before.tasks == 2 and before.tasks[1].refs[1] == "A_DONE", vim.inspect(before))
      for text, why in pairs({
        [""] = "message is empty",
        ["nobody"] = "has to mention an agent",
        ["/add mock_claude y #r99"] = "no answer #r99",
        ["@mock_claude#01 y #r1 #r99"] = "no answer #r99",
        ["/add mock_claude after:mock_agy#77 y"] = "no topic mock_agy#77",
        ["/add mock_claude after:mock_codex y\n/add mock_codex after:mock_claude z"] = "whose task comes later in the message",
      }) do
        local ok, err = h.edit(msg, text)
        assert_true(not ok and err:find(why, 1, true) ~= nil, text .. ": " .. tostring(err))
        assert_true(msg.editing == true, "still on hold: " .. text)
        local now = snapshot()
        assert_true(vim.deep_equal(before, now), text .. ": " .. vim.inspect({ before, now }))
      end
    end)
  end)
end

run_test("channel: an edit cannot introduce a cycle across messages", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude:a,mock_codex:b,mock_agy:c")
    h.say("@a source")
    h.wait_prompt("a", 1)
    h.done("a", "REFERENCE")
    h.say("@a busy")
    h.wait_prompt("a", 2)
    h.say("@b after:a middle #r1")
    local msg = h.last_user()
    h.say("@c after:b last")
    local a, b, c = unpack(g._tasks)
    local log, thread = vim.fn.readfile(g:path()), g:thread_of(b)
    assert_true(g:begin_edit(msg))
    local ok, err = g:edit_message(msg, "@b after:c cycle")
    assert_true(not ok and err:find("would wait for a task that waits for it", 1, true), tostring(err))
    assert_true(msg.editing and msg.text == "@b after:a middle #r1" and g:thread_of(b) == thread)
    assert_true(#b.deps == 1 and b.deps[1] == a and c.deps[1] == b and b.refs[1].id == 1)
    assert_true(vim.deep_equal(log, vim.fn.readfile(g:path())))
    h.done("a", "READY")
    assert_true(not h.prompts.b and not h.prompts.c)
    g:end_edit(msg)
    local p = h.wait_prompt("b", 1)
    assert_true(p:find("REFERENCE", 1, true) and p:find("READY", 1, true) and not h.prompts.c)
    h.done("b", "MIDDLE_RESULT")
    assert_true(h.wait_prompt("c", 1):find("MIDDLE_RESULT", 1, true))
    h.done("c", "done")
    assert_true(#g._tasks == 0)
  end)
end)
