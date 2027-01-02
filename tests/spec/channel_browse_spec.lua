---/focus, /reply, unread answers, /context, /search, /reset, file conflicts, and /rename, /archive, /restore.
local t = require("helpers")
local bc = require("huddle")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local search = require("huddle.search")
local view_mod = require("huddle.view")

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

local function lacks(text, part)
  assert_true(text:find(part, 1, true) == nil, "unexpected: " .. part .. "\nin:\n" .. text)
end

local function refused(h, text, why)
  h.notes = {}
  h.say(text)
  local ok = vim.wait(1000, function() return table.concat(h.notes, "\n"):find(why, 1, true) ~= nil end, 10)
  assert_true(ok, text .. ": " .. vim.inspect(h.notes))
end

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish = {}, {}
  h.open()
end

local function ask(h, text, name, answer)
  local n = #(h.prompts[name] or {})
  h.say(text)
  local p = h.wait_prompt(name, n + 1)
  h.done(name, answer)
  return p
end

---Virtual text of the view's buffer.
local function virt_text(v)
  local out = {}
  for _, ns in pairs(vim.api.nvim_get_namespaces()) do
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(v.buf, ns, 0, -1, { details = true })) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        out[#out + 1] = chunk[1]
      end
    end
  end
  return table.concat(out, "\n")
end

local function press(key)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "xt", false)
end

local function edit_event(id, file, status)
  return { type = "tool_call", id = id, title = "Edit", tool_kind = "edit", status = status or "completed", content = { { type = "diff", path = file, file = file, oldText = "a", newText = "b" } } }
end

run_test("focus: only one agent is shown, and nothing that needs the user is hidden", function()
  with_group(function(h)
    h.say("for everybody")
    ask(h, "/add mock_claude:a one", "a", "AAA")
    ask(h, "/add mock_codex:b two", "b", "BBB")
    h.say("/focus b")
    wait_for(function() return h.v._focus == "b" end, 1000, "focus")
    h.has("BBB")
    h.has("for everybody")
    h.lacks("AAA")
    h.has("Only b, your notes, and warnings")
    -- Work goes on, and a question of the other agent is shown.
    h.go_on("@a more")
    h.wait_prompt("a", 2)
    h.lacks("@a more")
    h.g.members.a:_on_event({ type = "permission", tool_call = { title = "rm x" }, options = {}, respond = function() end })
    h.has("rm x")
    h.g.members.a:_resolve_all_permissions_cancelled()
    h.done("a", "A2")
    h.lacks("A2")
    -- Going to a hidden answer leaves the focus.
    h.v:goto_message(h.g:_answer(1))
    assert_true(h.v._focus == nil and h.v:topic_at_cursor() == "a", "revealed")
    press("<localleader>z")
    assert_true(h.v._focus == "a" and h.v:topic_at_cursor() == "a", "key")
    h.say("/remove a")
    assert_true(h.v._focus == nil, "nobody left to show")
    h.say("/add mock_agy:c")
    h.say("/focus c")
    wait_for(function() return h.v._focus == "c" end, 1000, "focus c")
    h.lacks("BBB")
    h.say("/focus")
    wait_for(function() return h.v._focus == nil end, 1000, "off")
    refused(h, "/focus", "name the agent")
    refused(h, "/focus nobody", "takes only names")
  end)
end)

run_test("focus: the window starts at the top", function()
  with_group(function(h)
    local long = ("line\n\n"):rep(vim.o.lines)
    ask(h, "/add mock_claude:a one", "a", "AAA")
    ask(h, "/add mock_codex:b two", "b", "B1 " .. long)
    ask(h, "@b three", "b", "B2 " .. long)
    local function at_top(what)
      vim.cmd("redraw")
      assert_true(vim.fn.line("w0") == 1, what .. ": starts at line " .. vim.fn.line("w0"))
    end
    h.say("/focus b")
    wait_for(function() return h.v._focus == "b" end, 1000, "focus b")
    at_top("command")
    assert_true(h.v:topic_at_cursor() == "b", "on the first title")
    h.v:render_now()
    at_top("rendered again")
    press("<localleader>z")
    assert_true(h.v._focus == nil and h.v:topic_at_cursor() == "b", "all again, at the same answer")
    h.v:goto_message(h.g:_answer(3))
    press("<localleader>z")
    assert_true(h.v._focus == "b", "key")
    at_top("key")
    -- All of it fits, so the cursor can stay in the prompt.
    h.say("/focus a")
    wait_for(function() return h.v._focus == "a" end, 1000, "focus a")
    at_top("short")
    assert_true(h.v:is_cursor_in_prompt(), "in the prompt")
  end)
end)

run_test("reply: a message to the agent of an answer, with a reference to it", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a one", "a", "ROOT")
    ask(h, "/add mock_codex:b two", "b", "LATER")
    has(ask(h, "/reply #r1 why?", "a", "BECAUSE"), "@a #r1 why?")
    local text = h.text()
    assert_true(text:find("BECAUSE", 1, true) > text:find("LATER", 1, true), "in the order of time: " .. text)

    -- Others get only the answer that it is about.
    local p = ask(h, "/reply #r3 @b do you agree?", "b", "AGREED")
    has(p, "BECAUSE")
    lacks(p, "ROOT")
    p = ask(h, "/reply #r1 /add mock_agy:c sum up", "c", "SUM")
    has(p, "ROOT")
    lacks(p, "AGREED")

    -- With the key, in a window.
    h.v:goto_message(h.g:_answer(5))
    press("<localleader>a")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "thanks" })
    press("<CR>")
    has(h.wait_prompt("c", 2), "@c #r5 thanks")
    h.done("c", "WELCOME")

    refused(h, "/reply #r9 x", "there is no answer #r9")
    refused(h, "/reply x", "name the answer")
    h.say("/remove a")
    refused(h, "/reply #r1 still there?", "a is not in this channel any more")
  end)
end)

run_test("reply: channels saved with threads are shown in the order of time", function()
  with_group(function(h)
    local path = h.g:path()
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile(vim.tbl_map(vim.json.encode, {
      { from = "user", text = "/add mock_claude:a one", to = { "a" }, names = { a = "mock_claude" }, uid = "1" },
      { from = "a", id = 1, text = "ROOT", provider = "mock_claude", reply_to = "1" },
      { from = "user", text = "LATER", uid = "2" },
      { from = "user", text = "@a #r1 why?", to = { "a" }, names = { a = "mock_claude" }, uid = "3", thread = 1 },
      { from = "a", id = 2, text = "BECAUSE", provider = "mock_claude", reply_to = "3", thread = 1 },
    }), path)
    reopen(h)
    local text = h.text()
    local root, later, because = text:find("ROOT", 1, true), text:find("LATER", 1, true), text:find("BECAUSE", 1, true)
    assert_true(root and later and because and root < later and later < because, text)
  end)
end)

run_test("recall: after a restart it reaches the agents that have read the message", function()
  with_group(function(h)
    local function reset_by_recall(text)
      local msg = vim.iter(h.g.messages):find(function(m) return m.text:find(text, 1, true) end)
      assert_true(msg and h.g:recall({ msg }), "recalled: " .. text)
      return h.g.messages[#h.g.messages].reset or {}
    end
    ask(h, "/add mock_claude:other,mock_codex:b @b one", "b", "ROOT")
    for i, how in ipairs({ "answered", "cancelled", "interrupted" }) do
      local count = #(h.prompts.b or {})
      h.go_on("@b fresh" .. i)
      h.wait_prompt("b", count + 1)
      h.done("b", "OK" .. i)
      h.g.members.b:_on_event({ type = "session", session_id = "s-b" })
      -- b is told what the other one is doing while it works.
      h.go_on("@other SECRET" .. i)
      h.wait_prompt("other", 1)
      h.go_on("@b and now" .. i)
      local p = h.prompts.b[#h.prompts.b]
      wait_for(function() p = h.prompts.b[#h.prompts.b] return p:find("and now" .. i, 1, true) end, 1000, "prompt")
      has(p, "SECRET" .. i)
      h.done("other", "x")
      if how == "answered" then
        h.done("b", "READ IT")
      elseif how == "cancelled" then
        h.g:cancel_task(h.g._running.b)
        h.finish.b(nil, { stop_reason = "cancelled" })
        vim.wait(40)
      else
        reopen(h)
        h.say("/cancel all")
      end
      reopen(h)
      assert_true(h.g._session_ids.b == "s-b", how)
      assert_true(vim.tbl_contains(reset_by_recall("SECRET" .. i), "b"), how)
      assert_true(not h.g._session_ids.b, "not resumed")
    end
  end)
end)

run_test("unread: a channel that is shown again starts at the first new answer", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a one", "a", "SEEN")
    h.say("@a two")
    h.wait_prompt("a", 2)
    h.say("/add mock_codex:b three")
    h.wait_prompt("b", 1)
    vim.cmd("enew")
    h.done("a", "NEW1")
    h.done("b", "NEW2")
    vim.api.nvim_set_current_buf(h.v.buf)
    has(virt_text(h.v), "── 2 new ")
    local r = h.v:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
    assert_true(r and h.g.turn_of[r.block_id].output == "NEW1", "cursor on the first new one")
    -- It stays while the user reads, and is gone the next time.
    h.v:render_now()
    has(virt_text(h.v), "── 2 new ")
    vim.cmd("enew")
    vim.api.nvim_set_current_buf(h.v.buf)
    lacks(virt_text(h.v), " new ")
    ask(h, "@a four", "a", "VISIBLE")
    lacks(virt_text(h.v), " new ")
  end)
end)

run_test("context: shows the next prompt without changing it", function()
  with_group(function(h)
    h.say("/pin KEEP THIS")
    h.say("/add mock_claude:a role:reviewer")
    h.say("a note")
    local preview = h.g:preview_context("a")
    has(preview.prompt, "KEEP THIS")
    has(preview.prompt, "a note")
    has(preview.prompt, 'Your role in this channel is "reviewer"')
    has(preview.prompt, "(your next message)")
    has(table.concat(preview.facts, "\n"), "1 pinned")
    h.say("@a one")
    has(h.wait_prompt("a", 1), "a note")
    h.say("/add mock_codex:b after:a #r1 two")
    vim.wait(20)
    h.done("a", "ONE")
    h.say("@a go")
    h.wait_prompt("a", 2)
    h.say("/add mock_codex:b after:a check #r1")
    local before = vim.deepcopy(h.g._read)
    preview = h.g:preview_context("b")
    local facts = table.concat(preview.facts, "\n")
    has(facts, "its next waiting task")
    has(facts, "Waits for: a, not finished")
    has(facts, "Refers to: #r1")
    before.b = 0
    assert_true(vim.deep_equal(before, h.g._read), "nothing counts as read")
    local max = h.group.MAX_UNREAD_BYTES
    h.group.MAX_UNREAD_BYTES = 10
    has(table.concat(h.g:preview_context("b").facts, "\n"), "Left out, because there is room for 10 bytes")
    h.group.MAX_UNREAD_BYTES = max
    h.done("a", "TWO")
    has(h.wait_prompt("b", 1), "a note")

    h.say("/context a")
    wait_for(function() return vim.api.nvim_get_current_buf() ~= h.v.buf end, 1000, "window")
    has(t.buf_text(0), "# Context of a")
    -- The next task has a session of its own, also after earlier answers.
    has(t.buf_text(0), "Session: new")
    has(t.buf_text(0), 'You are "a"')
    assert_true(not t.buf_text(0):find("TWO", 1, true), "not what earlier tasks have")
    press("q")
    assert_true(vim.api.nvim_get_current_buf() == h.v.buf, "closed")
    refused(h, "/context", "name the agent")
  end)
end)

run_test("help: explains every channel command", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a one", "a", "ONE")
    local function check()
      wait_for(function() return vim.bo.filetype == "markdown" and t.buf_text(0):find("# Channel commands", 1, true) ~= nil end, 1000, "window")
      local text = t.buf_text(0)
      for _, entry in ipairs(require("huddle.completion").get_builtin_commands("group")) do
        has(text, "    /" .. entry.name)
        has(text, entry.description)
      end
      press("q")
    end
    h.say("/help")
    check()
    assert_true(vim.api.nvim_get_current_buf() == h.v.buf, "closed")
    refused(h, "/help add", "takes no arguments")
  end)
end)

run_test("reset: an agent starts again without its messages, but keeps its role and answers", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a role:developer SECRET", "a", "FIRST")
    h.g.members.a:_on_event({ type = "session", session_id = "s-1" })
    h.go_on("@a two")
    h.wait_prompt("a", 2)
    refused(h, "/reset a", "a is working")
    h.done("a", "SECOND")
    h.say("/reset a")
    h.has("New sessions without the earlier messages: a")
    h.has("SECOND")
    for round = 1, 2 do
      h.go_on("@a three")
      local p = h.wait_prompt("a", round == 1 and 3 or 1)
      lacks(p, "SECRET")
      lacks(p, "SECOND")
      has(p, 'Your role in this channel is "developer"')
      has(p, "You are \"a\" in the channel")
      assert_true(h.g.members.a.resume_id == nil, "new session")
      if round == 1 then
        reopen(h)
        h.say("/cancel all")
      end
    end
    h.done("a", "THREE")
    has(ask(h, "@a four #r1", "a", "FOUR"), "FIRST")
  end)
end)

run_test("reset: nothing is reset if one of the agents cannot start a new session", function()
  local providers = require("huddle.config").options.providers
  for _, broken in ipairs({ { adapter = "codex", cmd = { "/no/such/cli" } }, false }) do
    with_group(function(h)
      ask(h, "/add mock_claude:a one", "a", "FIRST")
      ask(h, "/add mock_codex:b two", "b", "SECOND")
      local a, b, count = h.g.members.a, h.g.members.b, #h.g.messages
      local states = { a.state, b.state }
      local saved = providers.mock_codex
      providers.mock_codex = broken or nil
      local ok, err = pcall(function()
        refused(h, "/reset all", "b cannot start a new session, so nothing was reset")
        assert_true(h.g.members.a == a and h.g.members.b == b, "the sessions are kept")
        assert_true(a.state == states[1] and b.state == states[2], "and not stopped")
        assert_true(#h.g.messages == count, "no /reset in the channel")
        assert_true(h.g:has_context("a") and h.g:has_context("b"), "the context is kept")
        h.say("/reset a")
        assert_true(h.g.members.a ~= a and not h.g:has_context("a"), "the other one can be reset")
      end)
      providers.mock_codex = saved
      assert_true(ok, tostring(err))
      h.say("/reset b")
      assert_true(h.g.members.b ~= b and #h.g.members.b.blocks == 0, "works again with the CLI")
    end)
  end
end)

run_test("conflicts: two agents that edit one file at the same time", function()
  with_group(function(h)
    local file = h.cwd .. "/x.lua"
    h.say("/add mock_claude:a,mock_codex:b @a one @b two")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.g.members.a:_on_event(edit_event("t1", file))
    h.g.members.a:_on_event(edit_event("t2", file))
    h.lacks("at the same time")
    h.say("/add mock_agy:c look")
    has(h.wait_prompt("c", 1), "- a (in progress): /add mock_claude:a,mock_codex:b @a one @b two [has edited: x.lua]")
    h.g.members.b:_on_event(edit_event("t3", h.cwd .. "/y.lua"))
    h.g.members.b:_on_event(edit_event("t4", file, "failed"))
    h.lacks("at the same time")
    h.g.members.b:_on_event({ type = "permission", tool_call = edit_event("t5", file), options = {}, respond = function() end })
    h.has("x.lua is changed by a and b at the same time")
    h.g.members.b:_resolve_all_permissions_cancelled()
    h.done("a", "A")
    h.done("b", "B")
    h.done("c", "C")

    -- One after the other is fine.
    h.go_on("@c three")
    h.wait_prompt("c", 2)
    local _, before = h.text():gsub("at the same time", "")
    h.g.members.c:_on_event(edit_event("t6", file))
    assert_true(select(2, h.text():gsub("at the same time", "")) == before, "no conflict")

    -- Another channel of the directory.
    local first = h.v
    h.v = bc.open_channel({ cwd = h.cwd, channel = "other" })
    table.insert(h.views, h.v)
    h.v.session:send_prompt("/add mock_claude:z four")
    wait_for(function() return h.v.session._running.z and h.v.session._running.z.sent end, 5000, "z")
    h.v.session.members.z:_on_event(edit_event("t7", file))
    h.has("x.lua is changed by c (#main) and z at the same time")
    has(t.buf_text(first.buf), "x.lua is changed by c and z (#other) at the same time")
  end)
end)

run_test("search: words, agents, times, and channels, also in the archive", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a Fix the PARSER bug", "a", "The first line\nThe parser 解析器 is fixed")
    ask(h, "/add mock_codex:b parser docs", "b", "Written")
    ask(h, "@a withdrawn parser", "a", "x")
    h.say("/recall #r3")
    local function run(text)
      return search.run(h.cwd, assert(search.parse(text)))
    end
    assert_true(#run("parser") == 4, vim.inspect(run("parser")))
    local found = run("parser fixed from:a")
    assert_true(#found == 1 and found[1].msg.id == 1, vim.inspect(found))
    has(found[1].label, "a #r1 · The parser 解析器 is fixed")
    assert_true(#run("from:me parser") == 3 and #run("解析器") == 1 and #run("from:mock_codex") == 1, "from")
    assert_true(#run("parser since:1d") == 4 and #run("parser until:2020-01-01") == 0 and #run("parser until:" .. os.date("%Y-%m-%d")) == 4, "time")
    for text, why in pairs({ [""] = "say what to search", ["since:x"] = "is no time", ["since:2026-02-31"] = "is no time", ["from:"] = "needs a value" }) do
      local _, err = search.parse(text)
      has(tostring(err), why)
    end
    with_stubs(vim.ui, { select = function(items, _, cb) cb(items[#items]) end }, function()
      h.say("/search parser from:a")
      wait_for(function() return h.v:topic_at_cursor() == "a" end, 1000, "jump")
    end)
    refused(h, "/search nothinglikethis", "nothing found")

    h.v:clear()
    h.g = h.v.session
    found = run("fixed in:main")
    assert_true(#found == 1 and found[1].archived, vim.inspect(found))
    with_stubs(vim.ui, { select = function(items, _, cb) cb(items[1]) end }, function()
      h.say("/search fixed")
      wait_for(function() return vim.api.nvim_get_current_buf() ~= h.v.buf end, 1000, "archived")
    end)
    has(vim.api.nvim_get_current_line(), "## a · #r1")
    press("q")
  end)
end)

run_test("channels: rename, order, archive, and restore", function()
  with_group(function(h)
    refused(h, "/rename x", "main keeps its name")
    refused(h, "/archive", "main cannot be archived")
    refused(h, "/restore", "there is no archived channel")
    local main, open = h.v, h.open
    h.open = function()
      local orig = bc.open_channel
      with_stubs(bc, { open_channel = function() return orig({ cwd = h.cwd, channel = "old" }) end }, open)
    end
    h.open()
    refused(h, "/archive", "nothing in this channel")
    ask(h, "/add mock_claude:a one", "a", "ONE")
    h.g.members.a:_on_event({ type = "session", session_id = "s-1" })
    h.go_on("@a two")
    h.wait_prompt("a", 2)
    refused(h, "/rename new", "agents are working")
    refused(h, "/archive", "unfinished tasks")
    h.done("a", "TWO")
    refused(h, "/rename main", "already")
    h.say("/rename 新的")
    assert_true(h.g.channel == "新的" and h.v._channel == "新的", h.g.channel)
    has(vim.api.nvim_buf_get_name(h.v.buf), "huddle://channel-新的/")
    assert_true(vim.deep_equal(vim.tbl_map(function(c) return c.name end, view_mod.channels(h.cwd)), { "main", "新的" }), vim.inspect(view_mod.channels(h.cwd)))
    h.go_on("@a three")
    local p = h.wait_prompt("a", 3)
    h.done("a", "THREE")
    has(p, "This channel is called 新的 now")
    lacks(ask(h, "@a four", "a", "FOUR"), "is called")

    bc.open_channel({ cwd = h.cwd, channel = "aaa" })
    table.insert(h.views, view_mod.get(vim.api.nvim_get_current_buf()))
    vim.api.nvim_set_current_buf(h.v.buf)
    -- After main, the one that was used last comes first.
    local function names()
      return vim.tbl_map(function(c) return c.name end, view_mod.channels(h.cwd))
    end
    view_mod.get(h.views[#h.views].buf).session:send_prompt("a note")
    vim.uv.fs_utime(h.group.log_path(h.cwd, "aaa"), 1000, 1000)
    assert_true(vim.deep_equal(names(), { "main", "新的", "aaa" }), vim.inspect(names()))
    vim.uv.fs_utime(h.group.log_path(h.cwd, "aaa"), 4e9, 4e9)
    assert_true(vim.deep_equal(names(), { "main", "aaa", "新的" }), vim.inspect(names()))
    vim.uv.fs_utime(h.group.log_path(h.cwd, "aaa"), 1000, 1000)
    local labels
    view_mod.select_channel(h.cwd)
    has(vim.fn.getline(3), "#新的")
    has(vim.fn.getline(4), "a: FOUR")
    t.in_panel("q")

    h.say("/archive")
    wait_for(function() return h.v._closed end, 1000, "archived")
    assert_true(vim.api.nvim_get_current_buf() == main.buf, "main is shown")
    assert_true(not vim.tbl_contains(vim.tbl_map(function(c) return c.name end, view_mod.channels(h.cwd)), "新的"), "gone")
    with_stubs(vim.ui, { select = function(items, opts, cb)
      labels = vim.tbl_map(opts.format_item, items)
      cb(items[#items])
    end }, function()
      view_mod.select_channel(h.cwd)
      t.in_panel("A")
    end)
    has(labels[1], "#新的 · archived ")
    local restored = view_mod.get(vim.api.nvim_get_current_buf())
    table.insert(h.views, restored)
    assert_true(restored._channel == "新的" and #restored.session:answers(9) == 4, "restored")
    assert_true(restored.session._session_ids.a == "s-1", "with its sessions")

    -- The messages of a /clear come back under another name.
    main.session:send_prompt("a note in main")
    main:clear()
    vim.api.nvim_set_current_buf(main.buf)
    with_stubs(vim.ui, {
      select = function(items, _, cb) cb(items[1]) end,
      input = function(opts, cb)
        has(opts.default, "main-20")
        cb("before")
      end,
    }, function()
      main:append_prompt_text("/restore")
      main:submit()
      wait_for(function() return view_mod.get(vim.api.nvim_get_current_buf())._channel == "before" end, 1000, "restored as another")
    end)
    local v = view_mod.get(vim.api.nvim_get_current_buf())
    table.insert(h.views, v)
    has(t.buf_text(v.buf), "a note in main")
    has(t.buf_text(v.buf), "This channel was called main before")
  end)
end)

run_test("reply: a new session with an old name gets the answer that the name wrote", function()
  for _, how in ipairs({ "reset", "remove", "reset while queued" }) do
    with_group(function(h)
      local function count(text, part)
        return select(2, text:gsub(part, ""))
      end
      ask(h, "/add mock_claude:a one", "a", "ROOT")
      h.say("/add mock_codex:b")
      if how == "reset while queued" then
        h.say("@b work")
        h.wait_prompt("b", 1)
        h.say("/reply #r1 @a after:b go on")
        h.say("/reset a")
        h.done("b", "WORKED")
      else
        if how == "reset" then
          h.say("/reset a")
        else
          h.say("/remove a")
          h.say("/add mock_agy:a")
        end
        h.say("/reply #r1 @a go on")
      end
      local p = h.wait_prompt("a", 2)
      assert_true(count(p, "ROOT") == 1, how .. ": " .. p)
      h.g.members.a:_on_event({ type = "session", session_id = "s-a" })
      h.done("a", "MORE")

      -- The session knows it now, also after a restart, so it is not sent again but a recall reaches it.
      p = ask(h, "@a and then?", "a", "THEN")
      lacks(p, "ROOT")
      reopen(h)
      assert_true(h.g._session_ids.a == "s-a", how)
      p = ask(h, "@a at last?", "a", "LAST")
      lacks(p, "ROOT")
      assert_true(h.g:recall({ h.g:_answer(1) }), how)
      assert_true(vim.tbl_contains(h.g.messages[#h.g.messages].reset or {}, "a"), how .. ": recall reaches a")
    end)
  end
end)

---@param h table
---@param pattern string
local function cursor_to(h, pattern)
  h.v:render_now()
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  assert_true(vim.fn.search(pattern, "cW") > 0, "no line " .. pattern .. " in:\n" .. h.text())
end

run_test("card: a message to several agents has a line for each, and za opens one answer or all", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b,mock_agy:c @a one @b two @c after:a three")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.has("▸ Agents · 0/3 completed\na            ")
    h.has("c            Waiting for a")
    h.lacks("## a")

    h.done("a", "ANSWER_A")
    h.wait_prompt("c", 1)
    h.has("▸ Agents · 1/3 completed\na            Done")
    h.lacks("ANSWER_A")

    -- One answer.
    cursor_to(h, "^a  ")
    assert_true(h.v:topic_at_cursor() == "a", "the keys for a title work on the line")
    h.v:toggle_block_at_cursor()
    h.has("## a · #r1")
    h.has("ANSWER_A")
    cursor_to(h, "^## a")
    h.v:toggle_block_at_cursor()
    h.lacks("ANSWER_A")
    -- There is nothing to open yet.
    cursor_to(h, "^b  ")
    h.v:toggle_block_at_cursor()
    h.noted("this step has no answer")

    -- What waits for the user is shown in full.
    h.member("b"):_on_event({ type = "permission", tool_call = { toolCallId = "p", title = "rm x" }, options = { { optionId = "a", name = "Allow", kind = "allow_once" } }, respond = function() end })
    h.has("### Permission Required\nrm x")
    h.g:resolve_permission(h.g.pending_permissions[1], { optionId = "a", name = "Allow", kind = "allow_once" })
    h.lacks("## b")

    -- A failure is not completed, and its error can be read.
    h.finish["b"]("BROKEN " .. ("x"):rep(150), nil)
    vim.wait(30)
    h.done("c", "ANSWER_C")
    h.has("▸ Agents · 2/3 completed")
    cursor_to(h, "^b  ")
    h.v:toggle_block_at_cursor()
    h.has(("x"):rep(150))
    h.v:toggle_block_at_cursor()

    -- All answers.
    cursor_to(h, "^▸ Agents")
    h.v:toggle_block_at_cursor()
    h.has("▾ Agents · 2/3 completed")
    h.has("ANSWER_A")
    h.has("ANSWER_C")
    cursor_to(h, "^▾ Agents")
    h.v:toggle_block_at_cursor()
    h.lacks("ANSWER_A")

    -- Going to an answer opens it.
    h.v:goto_task(h.g.turn_of[vim.iter(h.g.blocks):find(function(b) return b.text == "ANSWER_C" end).id])
    assert_true(vim.api.nvim_get_current_line():match("^## c") ~= nil, "at the answer")
    h.lacks("ANSWER_A")

    -- Another reading of the log links the answers to the message again.
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.open()
    h.has("▸ Agents · 2/3 completed\na            Done")
    h.lacks("ANSWER_A")
  end)
end)

run_test("card: a message to one agent has none, and a focus shows the message and the answer of its agent", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b BOTH")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.done("a", "ANSWER_A")
    h.done("b", "ANSWER_B")
    h.say("@a ALONE")
    h.wait_prompt("a", 2)
    h.done("a", "ANSWER_ALONE")
    h.has("ANSWER_ALONE")
    assert_true(select(2, h.text():gsub("Agents ·", "")) == 1, h.text())

    h.v:set_focus("b")
    h.has("BOTH")
    h.has("ANSWER_B")
    h.lacks("ANSWER_A")
    h.lacks("Agents ·")
    h.lacks("ALONE")
    h.v:set_focus(nil)
    h.has("▸ Agents · 2/2 completed")
    h.lacks("ANSWER_B")
  end)
end)

run_test("card: a later message in the same turn takes over the line of its agent only", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b BOTH")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    local driver = h.member("a").driver
    driver.can_steer = function() return true end
    driver.joins_channel_turn = driver.can_steer
    driver.steer = function(_, _, id)
      vim.schedule(function() h.member("a"):_on_event({ type = "steer_applied", id = id }) end)
      return true
    end
    h.go_on("@a MORE")
    local queued = vim.iter(h.g._items):map(function(item) return item.task end):find(function(task) return task.state == "queued" end)
    assert_true(queued ~= nil, "queued")
    assert_true(h.g:send_now(queued))
    vim.wait(30)
    h.done("a", "ANSWER_A")
    h.done("b", "ANSWER_B")
    -- It is the answer to the second message, which has no card.
    h.has("ANSWER_A")
    h.lacks("ANSWER_B")
    h.has("▸ Agents · 2/2 completed\na            Done")
    cursor_to(h, "^a  ")
    h.v:render_now()
    assert_true(vim.api.nvim_get_current_line():match("^a  ") ~= nil, "the cursor stays")
    h.v:toggle_block_at_cursor()
    assert_true(vim.api.nvim_get_current_line():match("^## a") ~= nil, "at the answer")
  end)
end)

run_test("card: a channel that is shown again opens the first new answer", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b BOTH")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.v:render_now()
    vim.cmd("enew")
    h.done("a", "ANSWER_A")
    h.done("b", "ANSWER_B")
    vim.api.nvim_set_current_buf(h.v.buf)
    vim.wait(50)
    assert_true(vim.api.nvim_get_current_line():match("^## a") ~= nil, "at " .. vim.api.nvim_get_current_line())
    h.has("ANSWER_A")
    h.lacks("ANSWER_B")
  end)
end)

run_test("search: enforces MAX_RESULTS cap, h/w time units, @/instance from-matching, missing time, and UTF-8 snippet truncation", function()
  with_group(function(h)
    local path = h.group.log_path(h.cwd)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local now = os.time()
    local lines = {}
    -- 205 timestamped messages sharing the same time + 1 timeless message + 1 long UTF-8 message
    for i = 1, 205 do
      lines[#lines + 1] = vim.json.encode({ from = "user", text = "bulk_hit_" .. i, time = now - 60 })
    end
    lines[#lines + 1] = vim.json.encode({ from = "user", text = "timeless_hit" })
    lines[#lines + 1] = vim.json.encode({
      from = "dev#02",
      id = 1,
      provider = "mock_codex",
      text = ("前缀"):rep(35) .. "目标关键字" .. ("后缀"):rep(40),
      time = now - 30,
    })
    vim.fn.writefile(lines, path)

    -- MAX_RESULTS = 200 cap with more = true and reverse tie-breaking for equal timestamps
    local res, more = search.run(h.cwd, assert(search.parse("bulk_hit")))
    assert_true(#res == search.MAX_RESULTS and more == true, vim.inspect({ #res, more }))
    assert_true(res[1].msg.text == "bulk_hit_205" and res[200].msg.text == "bulk_hit_6", vim.inspect({ res[1].msg.text, res[200].msg.text }))

    -- Relative h/d/w units with fixed clock, from:@dev#01 stripping @ and matching base name dev#02, from:you -> user, invalid in:
    local fixed_now, orig_time = 1700000000, os.time
    with_stubs(os, {
      time = function(tbl)
        return tbl == nil and fixed_now or orig_time(tbl)
      end,
    }, function()
      local q_hw = assert(search.parse("bulk_hit since:2h until:0h"))
      assert_true(q_hw.since == fixed_now - 2 * 3600 and q_hw.until_ == fixed_now, vim.inspect(q_hw))
      local q_d = assert(search.parse("since:3d"))
      assert_true(q_d.since == fixed_now - 3 * 86400, vim.inspect(q_d))
      local q_w = assert(search.parse("since:2w"))
      assert_true(q_w.since == fixed_now - 2 * 7 * 86400, vim.inspect(q_w))
    end)
    assert_true(assert(search.parse("from:you")).from == "user", "you -> user")
    local _, bad_in = search.parse("in:bad/name")
    assert_true(bad_in ~= nil, "invalid channel name in in:")

    -- Timeless message excluded when since/until is present, included otherwise
    assert_true(#search.run(h.cwd, assert(search.parse("timeless_hit"))) == 1, "timeless found without time filter")
    assert_true(#search.run(h.cwd, assert(search.parse("timeless_hit since:1d"))) == 0, "timeless excluded with since:")

    -- from:@dev matches dev#02 and long multibyte snippet matches exact UTF-8 character slice with ellipsis
    local utf8_res = search.run(h.cwd, assert(search.parse("目标关键字 from:@dev")))
    assert_true(#utf8_res == 1, vim.inspect(utf8_res))
    local parts = vim.split(utf8_res[1].label, " · ", { plain = true })
    local snip = parts[#parts]
    local want_snip = "..." .. ("前缀"):rep(20) .. "目标关键字" .. ("后缀"):rep(37) .. "后..."
    assert_true(snip == want_snip, "snippet mismatch: " .. vim.inspect({ got = snip, want = want_snip }))
    local utf8_ok, positions = pcall(vim.str_utf_pos, snip)
    assert_true(utf8_ok and #positions == 126, vim.inspect({ utf8_ok, positions and #positions }))
  end)
end)
