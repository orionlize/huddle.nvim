---What happens when writing fails, files are damaged, a CLI hangs, or an answer is missing; and starting a chat again.
local t = require("helpers")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group

local bc = require("huddle")
local config = require("huddle.config")
local store = require("huddle.task_store")

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish = {}, {}
  h.open()
end

local function texts(g)
  return table.concat(vim.tbl_map(function(msg) return msg.text end, g.messages), "|")
end

run_test("recovery: messages that could not be saved are saved with the next one", function()
  with_group(function(h)
    h.say("one")
    local real = vim.fn.writefile
    vim.fn.writefile = function(lines, path, flags)
      if path:match("%.jsonl$") then
        -- Half of it gets on the disk.
        local f = assert(io.open(path, "a"))
        f:write(lines[1]:sub(1, 10))
        f:close()
        return -1
      end
      return real(lines, path, flags)
    end
    local ok, err = pcall(function()
      h.say("two")
      h.say("three")
    end)
    vim.fn.writefile = real
    assert_true(ok, tostring(err))
    h.has("Messages are not being saved")
    h.say("four")
    h.has("All messages are saved again")
    reopen(h)
    assert_true(texts(h.g) == "one|two|three|four", texts(h.g))
  end)
end)

run_test("recovery: a message that was cut off does not take the next one with it", function()
  with_group(function(h)
    h.say("one")
    local f = assert(io.open(h.g:path(), "a"))
    f:write('{"from":"user","te')
    f:close()
    reopen(h)
    h.say("two")
    reopen(h)
    assert_true(texts(h.g) == "one|two", texts(h.g))
  end)
end)

run_test("recovery: a damaged task file is kept, and the user is told", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    local path = store.path(h.g:path())
    vim.fn.writefile({ '{"version":1,"tas' }, path)
    h.open()
    h.has("The unfinished tasks could not be read")
    assert_true(vim.fn.readfile(path .. ".broken")[1] == '{"version":1,"tas', "kept")
  end)
end)

run_test("recovery: a failed answer that was saved just before the end can be retried", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.say("/add mock_codex:b after:a two")
    h.wait_prompt("a", 1)
    local path = store.path(h.g:path())
    local before = vim.fn.readfile(path)
    h.g.members.a:_on_event({ type = "assistant_delta", text = "HALF" })
    h.finish.a({ message = "boom" }, nil)
    vim.wait(50)
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    -- The tasks were last saved before the answer.
    vim.fn.writefile(before, path)
    h.prompts, h.finish = {}, {}
    h.open()
    h.has("HALF")
    h.say("/retry")
    has(h.wait_prompt("a", 1), "one")
    h.done("a", "WHOLE")
    has(h.wait_prompt("b", 1), "WHOLE")
    h.g:cancel()
    vim.wait(50)
  end)
end)

run_test("recovery: a silent CLI is reported once, and not while it waits for the user", function()
  local saved = config.options.silence_notice_ms
  config.options.silence_notice_ms = 150
  local select = vim.ui.select
  vim.ui.select = function() end -- the user does not answer yet
  local ok, err = pcall(with_group, function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.noted("a has sent nothing for")
    vim.wait(300)
    local _, count = h.text():gsub("a has sent nothing for", "")
    assert_true(count == 1, "told " .. count .. " times")
    h.g.members.a:_on_event({ type = "permission", tool_call = { title = "x" }, options = { { optionId = "y", name = "Yes", kind = "allow_once" } }, respond = function() end })
    vim.wait(300)
    _, count = h.text():gsub("a has sent nothing for", "")
    assert_true(count == 1, "waits for the user")
    h.done("a", "A")
    wait_for(function() return h.g._silence_timer == nil end, 1000, "the timer to stop")
  end)
  config.options.silence_notice_ms, vim.ui.select = saved, select
  assert_true(ok, tostring(err))
end)

run_test("context: the next agent knows the edited files, and that an answer is missing or withdrawn", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b one")
    h.say("/add mock_agy:c after:a,b two")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    local function edit(name, file)
      h.g.members[name]:_on_event({ type = "tool_call", id = "e", status = "completed", tool_kind = "edit", content = { { type = "diff", path = file, file = h.cwd .. "/" .. file, oldText = "a", newText = "b" } } })
    end
    edit("a", "x.lua")
    h.done("a", "A")
    edit("b", "y.lua")
    h.done("b")
    local p = h.wait_prompt("c", 1)
    has(p, 'edited_files="x.lua"')
    has(p, "b ended without a final answer and has edited these files: y.lua.")
    h.done("c", "C")

    h.say("@a three")
    h.say("@b four")
    h.say("@c after:a,b five")
    h.wait_prompt("a", 2)
    h.wait_prompt("b", 2)
    h.done("a", "WRONG")
    h.say("/recall #r" .. h.g._last_id)
    h.done("b", "B")
    p = h.wait_prompt("c", 2)
    has(p, "The user has withdrawn the answer of a, so do without it.")
    assert_true(not p:find("WRONG", 1, true), "withdrawn")
    h.done("c", "C")
  end)
end)

---@param fn fun(v: huddle.View, say: fun(text: string), notes: string[])
local function with_chat(provider, fn)
  local v = bc.open({ provider = provider })
  local notes, orig = {}, vim.notify
  vim.notify = function(m) notes[#notes + 1] = m end
  local ok, err = pcall(function()
    wait_for(function() return v.session.state == "idle" end, 5000, "idle")
    fn(v, function(text)
      v:clear_prompt()
      v:append_prompt_text(text)
      v:submit()
    end, notes)
  end)
  vim.notify = orig
  pcall(vim.api.nvim_buf_delete, v.buf, { force = true })
  assert_true(ok, tostring(err))
end

local function idle(v)
  wait_for(function() return v.session.state == "idle" and v.session.last_outcome end, 5000, "turn end")
end

run_test("chat: a message starts a stopped CLI again, with the settings of the chat", function()
  with_chat("mock_codex", function(v, say)
    say("hello")
    idle(v)
    local first, id, resolved = v.session, v.session.session_id, v._resolved
    first:stop()
    say("more")
    assert_true(v.session ~= first and v:get_prompt_text() == "more", "kept until it is sent")
    idle(v)
    assert_true(v.session.session_id == id and v._resolved == resolved, "the same session and settings")
    assert_true(v:get_prompt_text() == "", "sent")
    has(t.buf_text(v.buf), "more")

    -- A mode chosen in the chat is lost, so the user decides.
    v.session.options_changed = true
    v.session:stop()
    say("careful")
    wait_for(function() return v.session.state == "idle" end, 5000, "ready")
    vim.wait(50)
    assert_true(not v.session:is_busy() and v:get_prompt_text() == "careful", "not sent by itself")
    has(t.buf_text(v.buf), "Check them, then send your message")
  end)
end)

run_test("chat: /retry sends the last prompt again if its turn did not finish", function()
  with_chat("mock_claude", function(v, say, notes)
    say("/retry")
    assert_true(vim.wait(500, function() return table.concat(notes):find("no prompt to retry", 1, true) ~= nil end), vim.inspect(notes))
    say("TRIGGER_CANCEL")
    v.session:cancel()
    idle(v)
    assert_true(v.session.last_outcome == "cancelled", tostring(v.session.last_outcome))
    say("/retry")
    assert_true(v.session:is_busy(), "runs again")
    v.session:stop()
    say("/retry")
    wait_for(function() return v.session:is_busy() end, 5000, "runs again after a stop")
    v.session:cancel()
    idle(v)
    say("hello")
    idle(v)
    wait_for(function() return v.session.last_outcome == "done" end, 5000, "done")
    say("/retry")
    assert_true(vim.wait(500, function() return table.concat(notes):find("the last turn is done", 1, true) ~= nil end), vim.inspect(notes))
  end)
end)

run_test("chat: earlier messages come back in the prompt, and titles have time, tokens, and cost", function()
  with_chat("mock_claude", function(v, say)
    say("first")
    idle(v)
    v:render_now()
    local meta = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, v._titles[1].meta))
    has(meta, "0s")
    has(meta, "↑1.0k ↓200 · $0.01")
    v.session.last_outcome = nil
    say("second\nline")
    idle(v)
    v:append_prompt_text("draft")
    v:focus_prompt(false)
    local function press(key, want)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "x", false)
      assert_true(v:get_prompt_text() == want, key .. ": " .. v:get_prompt_text())
    end
    press("<C-p>", "second\nline")
    press("<C-p>", "first")
    press("<C-p>", "first")
    press("<C-n>", "second\nline")
    press("<C-n>", "draft")
    press("<C-n>", "draft")
    -- A changed message is a new draft.
    press("<C-p>", "second\nline")
    v:append_prompt_text("!")
    press("<C-p>", "second\nline")
    press("<C-n>", "second\nline\n!")
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<C-p>", "second\nline\n!")
    assert_true(vim.api.nvim_win_get_cursor(0)[1] == 2, "above the prompt, the key moves the cursor")
  end)
end)

run_test("recovery: invalid entries in a JSON snapshot leave the chat usable", function()
  with_group(function(h)
    h.say("kept note")
    local path = store.path(h.g:path())
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    local line = '{"version":1,"last_id":0,"tasks":[false]}'
    vim.fn.writefile({ line }, path)
    h.open()
    h.has("The unfinished tasks could not be read")
    assert_true(vim.fn.readfile(path .. ".broken")[1] == line, "original snapshot retained")
    assert_true(#h.g._tasks == 0 and texts(h.g) == "kept note", "only history recovered")
    h.say("/add mock_claude:a new work")
    h.wait_prompt("a", 1)
    h.done("a", "new answer")
    reopen(h)
    has(texts(h.g), "new answer")
  end)
end)

run_test("recovery: a completed dependency from an old log without a provider survives two restarts", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b @a work @b after:a review")
    h.wait_prompt("a", 1)
    h.done("a", "first result")
    h.wait_prompt("b", 1)
    local log = h.g:path()
    local lines = vim.fn.readfile(log)
    for i, line in ipairs(lines) do
      local msg = vim.json.decode(line)
      if msg.from == "a" then
        msg.provider = nil
        lines[i] = vim.json.encode(msg)
      end
    end
    vim.fn.writefile(lines, log)
    reopen(h)
    -- The first restart saves the completed dependency from the log again.
    local path = store.path(log)
    local tasks = vim.json.decode(vim.fn.readfile(path)[1]).tasks
    local dep = tasks[tasks[1].deps[1]]
    assert_true(dep.outcome == "done" and not dep.provider, vim.inspect(dep))
    reopen(h)
    assert_true(#h.g._tasks == 1 and not vim.uv.fs_stat(path .. ".broken"), "review remains paused")
    h.say("/retry")
    has(h.wait_prompt("b", 1), "first result")
    assert_true(not h.prompts.a, "completed dependency not repeated")
    h.done("b", "reviewed")
  end)
end)

run_test("recovery: malformed task fields and invalid dependency graphs invalidate the snapshot", function()
  with_group(function(h)
    local path = store.path(h.g:path())
    h.say("/add mock_claude:a work")
    h.wait_prompt("a", 1)
    local saved = assert(store.load(path))
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    for _, damage in ipairs({
      function(data) data.last_id = "zero" end,
      function(data) data.tasks = { a = data.tasks[1] } end,
      function(data) data.tasks[1].provider = nil end,
      function(data) data.tasks[1].part = {} end,
      function(data) data.tasks[1].thread = {} end,
      function(data) data.tasks[1].state = "bogus" end,
      function(data)
        data.tasks[1].deps = { 2 }
        data.tasks[2] = { name = "b", provider = "mock_codex", state = "queued", deps = { 1 } }
      end,
      function(data) data.tasks[1].deps = "bad" end,
      function(data) data.tasks[1].deps = { 2 } end,
      function(data) data.tasks[1].joined = true end,
      function(data) data.tasks[1].session = 123 end,
      function(data) data.tasks[1].session = { name = "a", id = "old", refs = true } end,
      function(data) data.tasks[1].deps = { vim.NIL } end,
    }) do
      local data = vim.deepcopy(saved)
      damage(data)
      local line = vim.json.encode(data)
      vim.fn.writefile({ line }, path)
      local result, foreign, kept = store.load(path)
      assert_true(not result and not foreign and kept == path .. ".broken", line)
      assert_true(vim.fn.readfile(kept)[1] == line, "invalid data preserved")
    end
  end)
end)

run_test("recovery: failed task writes and replacements preserve the previous snapshot until retry", function()
  with_group(function(h)
    h.say("/add mock_claude:a first")
    h.wait_prompt("a", 1)
    local path = store.path(h.g:path())
    local before = vim.fn.readfile(path)
    local tmp = string.format("%s.%d.tmp", path, vim.fn.getpid())
    local write, rename = vim.fn.writefile, vim.fn.rename
    local attempts = 0
    t.with_stubs(vim.fn, { writefile = function(lines, file, ...)
      if file == tmp then
        attempts = attempts + 1
        write({ "partial" }, file)
        return -1
      end
      return write(lines, file, ...)
    end }, function()
      h.say("/add mock_codex:b after:a next")
      h.g:_save_tasks()
    end)
    assert_true(attempts > 0 and vim.deep_equal(before, vim.fn.readfile(path)), "write failed safely")
    local replaced = false
    t.with_stubs(vim.fn, { rename = function(from, to)
      if to == path then
        replaced = true
        return -1
      end
      return rename(from, to)
    end }, function() h.g:_save_tasks() end)
    assert_true(replaced and vim.deep_equal(before, vim.fn.readfile(path)), "rename failed safely")
    assert_true(not vim.uv.fs_stat(tmp), "no temporary snapshot left")
    assert_true(select(2, h.text():gsub("Tasks are not being saved", "")) == 1, "warn once")
    h.g:_save_tasks()
    assert_true(#store.load(path).tasks == 2, "saved again")
    reopen(h)
    h.say("/retry")
    has(h.wait_prompt("a", 1), "first")
    assert_true(not h.prompts.b, "dependency still pending")
    h.done("a", "result")
    has(h.wait_prompt("b", 1), "result")
    h.done("b", "done")
    assert_true(not vim.uv.fs_stat(path), "finished snapshot removed")
  end)
end)

run_test("recovery: failed snapshot removal can be retried without repeating a completed task", function()
  with_group(function(h)
    h.say("/add mock_claude:a work")
    h.wait_prompt("a", 1)
    local path, unlink = store.path(h.g:path()), vim.uv.fs_unlink
    t.with_stubs(vim.uv, { fs_unlink = function(file, ...)
      if file == path then return nil, "busy" end
      return unlink(file, ...)
    end }, function()
      h.done("a", "finished once")
      h.has("Tasks are not being saved")
      assert_true(vim.uv.fs_stat(path), "stale snapshot remains")
    end)
    reopen(h)
    has(texts(h.g), "finished once")
    assert_true(#h.g._tasks == 0 and #h.g:retryable() == 0, "answer already recorded")
    assert_true(not vim.uv.fs_stat(path), "removal retried on open")
  end)
end)

run_test("recovery: a damaged snapshot that cannot be moved is not overwritten", function()
  with_group(function(h)
    local path = store.path(h.g:path())
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile({ "damaged" }, path)
    local rename = vim.uv.fs_rename
    t.with_stubs(vim.uv, { fs_rename = function(from, to)
      if from == path then return nil, "busy" end
      return rename(from, to)
    end }, function()
      assert_true(not store.save(path, {}, 0), "refuse to remove original")
      assert_true(vim.fn.readfile(path)[1] == "damaged", "original remains")
    end)
    assert_true(store.save(path, {}, 0), "retry after filesystem recovery")
    assert_true(vim.fn.readfile(path .. ".broken")[1] == "damaged", "original archived")
  end)
end)
