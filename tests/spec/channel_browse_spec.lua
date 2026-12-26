---/focus, threads, unread answers, /context, /search, /reset, file conflicts, and /rename, /archive, /restore, /star.
local t = require("helpers")
local bc = require("huddle")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local channels = require("huddle.channels")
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
    h.say("@a more")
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

run_test("threads: replies stand below their answer, fold, and give newcomers the discussion", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a one", "a", "ROOT")
    ask(h, "/add mock_codex:b two", "b", "LATER")
    local p = ask(h, "/reply #r1 why?", "a", "BECAUSE")
    has(p, "@a #r1 why?")
    local text = h.text()
    assert_true(text:find("BECAUSE", 1, true) < text:find("LATER", 1, true), "below the root: " .. text)
    wait_for(function() return not h.v:is_cursor_in_prompt() end, 1000, "went to the thread")

    -- A reply to a reply is in the same thread; b has not seen it so far.
    p = ask(h, "/reply #r3 @b do you agree?", "b", "AGREED")
    has(p, "BECAUSE")
    has(p, "@a #r1 why?")
    assert_true(h.g.messages[#h.g.messages].thread == 1, vim.inspect(h.g.messages[#h.g.messages]))
    p = ask(h, "/reply #r1 /add mock_agy:c sum up", "c", "SUM")
    has(p, "ROOT")
    has(p, "AGREED")
    has(virt_text(h.v), "▾ 6 in thread")

    h.v:goto_message(h.g:_answer(3))
    press("za")
    h.lacks("BECAUSE")
    h.has("LATER")
    assert_true(h.v:topic_at_cursor() == "a" and h.v._folds[1], "on the root")
    h.v:focus_prompt(false)
    h.v:_update_hint()
    has(virt_text(h.v), "▸ 6 in thread")
    h.v:goto_message(h.g:_answer(4))
    h.has("AGREED")

    -- With the key, in a window.
    h.v:goto_message(h.g:_answer(5))
    press("<localleader>a")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "thanks" })
    press("<CR>")
    has(h.wait_prompt("c", 2), "@c #r5 thanks")
    h.done("c", "WELCOME")
    assert_true(h.g:_answer(6).thread == 1, "same thread")

    reopen(h)
    text = h.text()
    assert_true(text:find("WELCOME", 1, true) < text:find("LATER", 1, true), "after a restart: " .. text)
    refused(h, "/reply #r9 x", "there is no answer #r9")
    refused(h, "/reply x", "name the answer")
    h.say("/remove a")
    refused(h, "/reply #r1 still there?", "a is not in this channel any more")
  end)
end)

run_test("threads: a newcomer gets the root, and recalling after a restart reaches all readers", function()
  with_group(function(h)
    local function reset_by_recall(text)
      local msg = vim.iter(h.g.messages):find(function(m) return m.text:find(text, 1, true) end)
      assert_true(msg and h.g:recall({ msg }), "recalled: " .. text)
      local last = h.g.messages[#h.g.messages]
      return last.reset or {}
    end
    local function session(name)
      h.g.members[name]:_on_event({ type = "session", session_id = "s-" .. name })
    end
    ask(h, "/add mock_claude:a one", "a", "ROOT")
    ask(h, "/reply #r1 why?", "a", "SUB")
    h.say("/add mock_agy:other")
    h.say("/reply #r2 @b what do you think?")
    h.v:clear_prompt()
    h.say("/add mock_codex:b")
    h.say("/reply #r2 @b what do you think?")
    local p = h.wait_prompt("b", 1)
    local root, asked, sub = p:find("ROOT", 1, true), p:find("why?", 1, true), p:find("SUB", 1, true)
    assert_true(root and asked and sub and root < asked and asked < sub, p)
    assert_true(select(2, p:gsub("SUB", "")) == 1, "only once: " .. p)
    session("b")
    h.done("b", "OPINION")

    -- a gets a message but gives no answer; b reads it in the thread.
    h.say("/reply #r1 @a WRONG")
    h.wait_prompt("a", 3)
    session("a")
    h.g:cancel_task(h.g._running.a)
    h.finish.a(nil, { stop_reason = "cancelled" })
    vim.wait(40)
    ask(h, "/reply #r1 @b go on", "b", "READ IT")
    reopen(h)
    assert_true(h.g._session_ids.a == "s-a" and h.g._session_ids.b == "s-b", vim.inspect(h.g._session_ids))
    local names = reset_by_recall("WRONG")
    assert_true(vim.deep_equal(names, { "a", "b" }), vim.inspect(names))
    assert_true(not h.g._session_ids.a and not h.g._session_ids.b, "not resumed")

    -- b has read this one in a turn that gave no answer, or that Neovim interrupted.
    for i, how in ipairs({ "cancelled", "interrupted" }) do
      ask(h, "@b fresh" .. i, "b", "OK" .. i)
      session("b")
      h.say("/reply #r1 @other SECRET" .. i)
      h.wait_prompt("other", 1)
      h.done("other", "x")
      h.say("/reply #r1 @b and now" .. i)
      h.wait_prompt("b", 2)
      if how == "cancelled" then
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
    ask(h, "/add mock_claude:a role:tester SECRET", "a", "FIRST")
    h.g.members.a:_on_event({ type = "session", session_id = "s-1" })
    h.say("@a two")
    h.wait_prompt("a", 2)
    refused(h, "/reset a", "a is working")
    h.done("a", "SECOND")
    h.say("/reset a")
    h.has("New sessions without the earlier messages: a")
    h.has("SECOND")
    for round = 1, 2 do
      h.say("@a three")
      local p = h.wait_prompt("a", round == 1 and 3 or 1)
      lacks(p, "SECRET")
      lacks(p, "SECOND")
      has(p, 'Your role in this channel is "tester"')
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
    h.say("@c three")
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

run_test("channels: rename, star, archive, and restore", function()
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
    h.say("@a two")
    h.wait_prompt("a", 2)
    refused(h, "/rename new", "agents are working")
    refused(h, "/archive", "unfinished tasks")
    h.done("a", "TWO")
    h.say("/star")
    refused(h, "/rename main", "already")
    h.say("/rename 新的")
    assert_true(h.g.channel == "新的" and h.v._channel == "新的", h.g.channel)
    has(vim.api.nvim_buf_get_name(h.v.buf), "huddle://channel-新的/")
    assert_true(vim.deep_equal(vim.tbl_map(function(c) return c.name end, view_mod.channels(h.cwd)), { "main", "新的" }), vim.inspect(view_mod.channels(h.cwd)))
    assert_true(channels.starred(h.cwd)["新的"] and not channels.starred(h.cwd).old, "the star moves too")
    local p = ask(h, "@a three", "a", "THREE")
    has(p, "This channel is called 新的 now")
    lacks(ask(h, "@a four", "a", "FOUR"), "is called")

    bc.open_channel({ cwd = h.cwd, channel = "aaa" })
    table.insert(h.views, view_mod.get(vim.api.nvim_get_current_buf()))
    vim.api.nvim_set_current_buf(h.v.buf)
    assert_true(view_mod.channels(h.cwd)[2].name == "新的", "starred first")
    local labels
    with_stubs(vim.ui, { select = function(items, opts) labels = vim.tbl_map(opts.format_item, items) end }, function() view_mod.select_channel(h.cwd) end)
    has(labels[2], "★ #新的 — ")
    has(labels[2], "a: FOUR")

    h.say("/archive")
    wait_for(function() return h.v._closed end, 1000, "archived")
    assert_true(vim.api.nvim_get_current_buf() == main.buf, "main is shown")
    assert_true(not vim.tbl_contains(vim.tbl_map(function(c) return c.name end, view_mod.channels(h.cwd)), "新的"), "gone")
    with_stubs(vim.ui, { select = function(items, opts, cb)
      labels = vim.tbl_map(opts.format_item, items)
      cb(items[#items])
    end }, function() view_mod.select_channel(h.cwd) end)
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

run_test("threads: a new session with an old name gets the root that the name wrote", function()
  for _, how in ipairs({ "reset", "remove", "reset while queued" }) do
    with_group(function(h)
      local function count(text, part)
        return select(2, text:gsub(part, ""))
      end
      ask(h, "/add mock_claude:a one", "a", "ROOT")
      ask(h, "/reply #r1 /add mock_codex:b explain", "b", "SUB")
      if how == "reset while queued" then
        h.say("@b work")
        h.wait_prompt("b", 2)
        h.say("/reply #r2 @a after:b go on")
        h.say("/reset a")
        h.done("b", "WORKED")
      else
        if how == "reset" then
          h.say("/reset a")
        else
          h.say("/remove a")
          h.say("/add mock_agy:a")
        end
        h.say("/reply #r2 @a go on")
      end
      local p = h.wait_prompt("a", 2)
      assert_true(count(p, "ROOT") == 1 and count(p, "SUB") == 1, how .. ": " .. p)
      assert_true(p:find("ROOT", 1, true) < p:find("SUB", 1, true), how .. ": " .. p)
      h.g.members.a:_on_event({ type = "session", session_id = "s-a" })
      h.done("a", "MORE")

      -- The session knows it now, also after a restart, so it is not sent again but a recall reaches it.
      p = ask(h, "/reply #r2 @a and then?", "a", "THEN")
      lacks(p, "ROOT")
      reopen(h)
      assert_true(h.g._session_ids.a == "s-a", how)
      p = ask(h, "/reply #r2 @a at last?", "a", "LAST")
      lacks(p, "ROOT")
      assert_true(h.g:recall({ h.g:_answer(1) }), how)
      assert_true(vim.tbl_contains(h.g.messages[#h.g.messages].reset or {}, "a"), how .. ": recall reaches a")
    end)
  end
end)
