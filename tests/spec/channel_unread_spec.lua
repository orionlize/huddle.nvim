---What is saved next to the log of a channel: how far the user has read, and what the channel is about.
local t = require("helpers")
local bc = require("huddle")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local channels = require("huddle.channels")
local meta_mod = require("huddle.channel_meta")
local view_mod = require("huddle.view")

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function virt_text(v)
  local out = {}
  for _, ns in pairs(vim.api.nvim_get_namespaces()) do
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(v.buf, ns, 0, -1, { details = true })) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do out[#out + 1] = chunk[1] end
      for _, line in ipairs(mark[4].virt_lines or {}) do
        for _, chunk in ipairs(line) do out[#out + 1] = chunk[1] end
      end
    end
  end
  return table.concat(out, "\n")
end

local function has_line(v, count)
  return virt_text(v):find(string.format("── %d new ", count), 1, true) ~= nil
end

local function close(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
end

local function reopen(h)
  close(h)
  h.prompts, h.finish = {}, {}
  h.open()
end

local function ask(h, text, name, answer)
  local n = #(h.prompts[name] or {})
  h.say(text)
  h.wait_prompt(name, n + 1)
  h.done(name, answer)
end

local function log(h, name) return h.group.log_path(h.cwd, name) end
local function meta(h, name) return meta_mod.load(meta_mod.path(log(h, name))) end

local function state(h, name)
  return vim.iter(view_mod.channels(h.cwd)):find(function(c) return c.name == (name or "main") end)
end

---Open another channel as h.v.
local function open_other(h, name)
  local orig = bc.open_channel
  with_stubs(bc, { open_channel = function() return orig({ cwd = h.cwd, channel = name }) end }, h.open)
end

local function answer_at_cursor(h)
  local r = h.v:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
  return r and h.g.turn_of[r.block_id].output
end

run_test("unread: new answers are still new after a restart, until they are seen", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a one", "a", "SEEN")
    h.say("@a two")
    h.wait_prompt("a", 2)
    h.say("/add mock_codex:b three")
    h.wait_prompt("b", 1)
    vim.cmd("enew")
    h.done("a", "NEW1")
    h.done("b", "NEW2")
    eq(state(h).status, "2 new", "open")
    close(h)
    eq(state(h).status, "2 new", "closed")
    eq(meta(h), { read = 1, unread = 2 })
    local before = vim.uv.fs_stat(log(h)).mtime
    h.open()
    assert_true(has_line(h.v, 2), virt_text(h.v))
    eq(answer_at_cursor(h), "NEW1", "cursor")
    -- Nothing else has to happen for this to be saved.
    eq(meta(h), { read = 3 })
    eq(vim.uv.fs_stat(log(h)).mtime, before, "reading does not change the order of channels")
    reopen(h)
    assert_true(not virt_text(h.v):find(" new ", 1, true), "seen")
    assert_true(h.v:is_cursor_in_prompt(), "the cursor is in the prompt as usual")
  end)
end)

run_test("unread: old channels and broken files have nothing new", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a one", "a", "ONE")
    close(h)
    local path = meta_mod.path(log(h))
    vim.fn.delete(path)
    h.open()
    eq(h.v:unread_count(), 0, "without a file")
    assert_true(not vim.uv.fs_stat(path), "nothing to save yet")
    close(h)
    for _, text in ipairs({ "{", "[]", '"x"', '{"read":"x","about":3,"unread":-1}' }) do
      vim.fn.writefile({ text }, path)
      eq(meta_mod.load(path), {}, text)
    end
    h.open()
    eq(h.v:unread_count(), 0, "broken file")
    close(h)
    -- An id that the log does not have would hide the next answers.
    vim.fn.writefile({ '{"read":50}' }, path)
    h.open()
    eq(meta(h).read, 1, "id")
    h.prompts = {}
    h.say("@a two")
    h.wait_prompt("a", 1)
    vim.cmd("enew")
    h.done("a", "TWO")
    eq(state(h).unread, 1)
    eq(meta(h), { read = 1, unread = 1 })
  end)
end)

run_test("unread: what was recalled, cancelled, or has no text does not count after a restart", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b two")
    h.wait_prompt("b", 1)
    vim.cmd("enew")
    h.done("a", "ONE")
    h.done("b", "TWO")
    eq(meta(h).unread, 2)
    assert_true(h.g:recall_named("#r1"))
    eq(state(h).unread, 1, "open")
    eq(meta(h).unread, 1, "saved")
    vim.api.nvim_set_current_buf(h.v.buf)
    eq(meta(h).unread, nil, "seen")

    h.go_on("@b three")
    h.wait_prompt("b", 2)
    h.member("b"):_on_event({ type = "assistant_delta", text = "Working on three." })
    vim.cmd("enew")
    h.finish.b({ message = "nope" }, nil)
    vim.wait(30)
    -- What the agent had written is saved as an answer.
    eq(state(h).unread, 1, "a failure is new in this run")
    eq(meta(h).unread, 1, "persisted failure reply stays unread after restart")
    close(h)
    eq(state(h).status, "1 new", "closed")
    h.open()
    eq(meta(h).unread, nil, "seen after reopening")

    -- Cancelled tasks never count as unread, open or after a restart.
    h.go_on("@b four")
    h.wait_prompt("b", 3)
    vim.cmd("enew")
    h.finish.b(nil, { stop_reason = "cancelled" })
    vim.wait(30)
    eq(state(h).unread, 0, "cancelled is not unread")
    eq(meta(h).unread, nil, "cancelled is not saved as unread")
    close(h)
    eq(state(h).status, "", "closed")
  end)
end)

run_test("unread: a workflow counts once, and not again for a summary that a retry has changed", function()
  with_group(function(h)
    local config = require("huddle.config")
    with_stubs(config.options, { default_provider = "mock_claude", workflows = { two = { steps = {
      { agent = "x", prompt = "{goal}" },
      { agent = "y", after = "x", prompt = "Check: {goal}" },
    } } } }, function()
      h.say("/two GOAL")
      h.wait_prompt("x", 1)
      vim.cmd("enew")
      h.done("x", "STEP")
      eq(state(h).unread, 0, "a step")
      h.wait_prompt("y", 1)
      h.finish.y({ message = "nope" }, nil)
      vim.wait(50)
      eq(state(h).unread, 1, "the summary")
      eq(meta(h).unread, 1, "saved")
      vim.api.nvim_set_current_buf(h.v.buf)
      eq(meta(h).unread, nil, "seen")
      local id = h.g._last_id
      local ok, err = h.g:retry_named("")
      assert_true(ok, tostring(err))
      h.wait_prompt("y", 2)
      vim.cmd("enew")
      h.done("y", "FIXED")
      vim.wait(50)
      eq(h.g._last_id, id, "same summary")
      eq(state(h).unread, 1, "new in this run")
      eq(meta(h).unread, nil, "seen before the retry")
    end)
  end)
end)

run_test("unread: a channel in another tab page is not seen", function()
  with_group(function(h)
    local tab = vim.api.nvim_get_current_tabpage()
    ask(h, "/add mock_claude:a zero", "a", "ZERO")
    for i, focused in ipairs({ true, false }) do
      vim.api.nvim_set_current_tabpage(tab)
      h.go_on("@a task" .. i)
      h.wait_prompt("a", i + 1)
      if not focused then
        vim.cmd("new")
      end
      local win = vim.api.nvim_get_current_win()
      vim.cmd("tabnew")
      h.done("a", "ANSWER" .. i)
      eq(state(h).unread, 1, "hidden")
      eq(meta(h).unread, 1, "saved")
      vim.api.nvim_set_current_tabpage(tab)
      eq(vim.api.nvim_get_current_win(), win, "the window stays")
      assert_true(has_line(h.v, 1), "line, focused " .. tostring(focused) .. "\n" .. virt_text(h.v))
      eq(vim.api.nvim_win_call(vim.fn.bufwinid(h.v.buf), function() return answer_at_cursor(h) end), "ANSWER" .. i, "cursor")
      eq(meta(h).unread, nil, "seen")
    end
    vim.cmd("only | tabonly")

    -- Its tab page is closed from another one.
    vim.api.nvim_set_current_buf(h.v.buf)
    h.go_on("@a last")
    h.wait_prompt("a", 4)
    vim.cmd("tabnew")
    h.done("a", "LAST")
    vim.cmd("1tabclose")
    eq(vim.fn.bufwinid(h.v.buf), -1, "gone")
    eq(meta(h).unread, 1, "still not seen")
    eq(state(h).unread, 1, "still not seen")
  end)
end)

run_test("unread: answers that the focus hides stay new", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    ask(h, "/add mock_codex:b two", "b", "TWO")
    h.v:set_focus("b")
    eq(meta(h).unread, nil)
    h.done("a", "HIDDEN")
    h.lacks("HIDDEN")
    eq(h.v:unread_count(), 1, "hidden by the focus")
    eq(meta(h).unread, 1, "saved")
    -- Another tab page and back: nothing came meanwhile.
    vim.cmd("tabnew")
    vim.cmd("tabclose")
    eq(h.v._focus, "b", "the focus stays")
    h.v:set_focus(nil)
    assert_true(has_line(h.v, 1), virt_text(h.v))
    assert_true(h.v:is_cursor_in_prompt(), "the cursor does not jump")
    eq(meta(h).unread, nil, "seen")
  end)
end)

run_test("unread: Huddle next opens a closed channel with new answers", function()
  with_group(function(h)
    local main = h.v
    open_other(h, "work")
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    vim.api.nvim_set_current_buf(main.buf)
    h.done("a", "ONE")
    close(h)
    vim.api.nvim_set_current_buf(main.buf)
    vim.cmd("Huddle next")
    local v = view_mod.get(vim.api.nvim_get_current_buf())
    table.insert(h.views, v)
    eq(v._channel, "work")
    assert_true(has_line(v, 1), virt_text(v))
    h.notes = {}
    vim.cmd("Huddle next")
    h.noted("no other chat")
  end)
end)

run_test("about: set, change, cancel, and clear", function()
  with_group(function(h)
    h.say("/about  重写  解析器\n第二行 ")
    eq(h.g.about, "重写 解析器 第二行")
    eq(vim.api.nvim_buf_get_lines(h.v.buf, 1, 2, false)[1], "重写 解析器 第二行", "below the title")
    h.say("/about " .. ("长"):rep(201))
    h.noted("201 characters")
    eq(h.g.about, "重写 解析器 第二行", "refused")
    h.v:clear_prompt()
    reopen(h)
    h.has("重写 解析器 第二行")

    local function input(answer)
      local default
      with_stubs(vim.ui, { input = function(opts, cb)
        default = opts.default
        cb(answer)
      end }, function()
        h.say("/about")
        wait_for(function() return default end, 1000, "input")
      end)
      return default
    end
    eq(input(nil), "重写 解析器 第二行", "filled in")
    eq(meta(h).about, "重写 解析器 第二行", "cancelled")
    input("parser")
    eq(meta(h).about, "parser")
    ask(h, "/add mock_claude:a one", "a", "ONE")
    assert_true(not h.prompts.a[1]:find("parser", 1, true), "agents do not get it")
    h.v:set_focus("a")
    h.lacks("parser")
    h.v:set_focus(nil)
    input("")
    eq(meta(h).about, nil)
    h.lacks("parser")
  end)
end)

run_test("about: a channel without messages is kept while it has one", function()
  with_group(function(h)
    local function names()
      return vim.tbl_map(function(c) return c.name end, view_mod.channels(h.cwd))
    end
    for _, name in ipairs({ "empty", "used" }) do
      open_other(h, name)
      h.say(name == "empty" and "/about soon" or "a note")
      close(h)
    end
    vim.uv.fs_utime(meta_mod.path(log(h, "empty")), 1000, 1000)
    eq(names(), { "main", "used", "empty" }, "ordered by time")
    vim.uv.fs_utime(meta_mod.path(log(h, "empty")), 4e9, 4e9)
    eq(names(), { "main", "empty", "used" })
    eq(state(h, "empty").about, "soon")
    open_other(h, "empty")
    h.has("soon")
    vim.uv.fs_utime(meta_mod.path(log(h, "empty")), 1000, 1000)
    eq(names(), { "main", "used", "empty" }, "also when it is open")
    assert_true(h.g:set_about(""))
    close(h)
    eq(names(), { "main", "used" }, "gone")
  end)
end)

run_test("channel file: goes along with rename, fork, clear, archive, and restore", function()
  with_group(function(h)
    local main = h.v
    local function path(name) return meta_mod.path(log(h, name)) end
    open_other(h, "old")
    h.say("/about topic")
    ask(h, "/add mock_claude:a one", "a", "ONE")
    eq(meta(h, "old"), { about = "topic", read = 1 })
    h.go_on("@a two")
    h.wait_prompt("a", 2)
    vim.cmd("enew")
    h.done("a", "TWO")

    assert_true(h.g:fork("copy"))
    eq(meta(h, "copy"), { about = "topic" }, "all is read in a fork")

    assert_true(h.g:rename("new"))
    eq(meta(h, "new"), { about = "topic", read = 1, unread = 1 })
    assert_true(not vim.uv.fs_stat(path("old")), "moved")

    -- A file that was left behind belongs to another channel.
    vim.fn.delete(path("new"))
    vim.fn.writefile({ '{"about":"left behind","read":9}' }, path("third"))
    assert_true(h.g:rename("third"))
    eq(meta(h, "third").about, nil, "left behind")

    -- /clear starts the ids again, whatever is in the log.
    h.v:set_channel_name("third")
    vim.api.nvim_set_current_buf(h.v.buf)
    assert_true(h.g:set_about("topic"))
    eq(meta(h, "third"), { about = "topic", read = 2 })
    h.v:clear()
    h.g = h.v.session
    local archived = channels.archives(h.cwd)[1]
    eq(meta_mod.load(meta_mod.path(archived.path)), { about = "topic" }, "the archive has it too")
    eq(meta(h, "third"), { about = "topic", read = 0 })
    eq(h.g.about, "topic")
    for _, prepare in ipairs({
      function() end, -- only the agents are in the log
      function() vim.fn.delete(log(h, "third")) end,
    }) do
      meta_mod.update(path("third"), function(m) m.read = 7 end)
      prepare()
      h.g:close()
      assert_true(h.g:archive())
      eq(meta(h, "third"), { about = "topic", read = 0 })
    end
    h.v:clear()
    h.g = h.v.session

    -- /archive while it is visible.
    assert_true(h.g:send_prompt("a note"))
    vim.api.nvim_set_current_buf(h.v.buf)
    local v = h.v
    v:append_prompt_text("/archive")
    v:submit()
    wait_for(function() return v._closed end, 1000, "archived")
    vim.wait(30)
    eq(vim.api.nvim_get_current_buf(), main.buf, "main is shown")
    assert_true(not vim.uv.fs_stat(path("third")), "nothing is left")
    archived = channels.archives(h.cwd)[1]
    eq(meta_mod.load(meta_mod.path(archived.path)), { about = "topic" })
    assert_true(channels.restore(h.cwd, archived, "back"))
    eq(meta(h, "back"), { about = "topic" })
    assert_true(not vim.uv.fs_stat(meta_mod.path(archived.path)), "moved back")
  end)
end)

run_test("unread: a channel that could not be archived still counts new answers", function()
  with_group(function(h)
    open_other(h, "work")
    ask(h, "/add mock_claude:a one", "a", "ONE")
    with_stubs(vim.uv, { fs_rename = function() return nil, "no" end }, function() h.v:archive() end)
    eq(h.v:unread_count(), 0)
    eq(h.v._read_seq, 0, "counted from the start")
    eq(meta(h, "work").read, 1, "kept")
  end)
end)

run_test("channel file: two Neovims do not undo what the other has read or written", function()
  with_group(function(h)
    ask(h, "/add mock_claude:a one", "a", "ONE")
    h.go_on("@a two")
    h.wait_prompt("a", 2)
    vim.cmd("enew")
    h.done("a", "TWO")
    eq(meta(h), { read = 1, unread = 1 })
    meta_mod.update(meta_mod.path(log(h)), function(m) m.read, m.unread, m.about = 2, nil, "theirs" end)
    h.go_on("@a three")
    h.wait_prompt("a", 3)
    h.done("a", "THREE")
    eq(meta(h), { read = 2, unread = 1, about = "theirs" })
  end)
end)

run_test("about: failed writes and replacements preserve metadata and permit a retry", function()
  with_group(function(h)
    local path = meta_mod.path(log(h))
    local tmp = string.format("%s.%d.tmp", path, vim.fn.getpid())
    assert_true(h.g:set_about("old"))
    assert_true(meta_mod.update(path, function(m) m.read, m.unread = 3, 2 end))
    local before = vim.fn.readfile(path)
    local write, rename = vim.fn.writefile, vim.fn.rename
    for _, failure in ipairs({ "write", "rename" }) do
      local reached = false
      with_stubs(vim.fn, {
        writefile = function(lines, file, ...)
          if failure == "write" and file == tmp then
            reached = true
            write({ "partial" }, file)
            error("disk full")
          end
          return write(lines, file, ...)
        end,
        rename = function(from, to)
          if failure == "rename" and to == path then
            reached = true
            return -1
          end
          return rename(from, to)
        end,
      }, function()
        local ok, err = h.g:set_about("new")
        assert_true(reached and not ok and err == "could not write " .. path, failure)
      end)
      eq(h.g.about, "old")
      eq(vim.fn.readfile(path), before)
      assert_true(not vim.uv.fs_stat(tmp), "partial metadata removed")
    end
    assert_true(h.g:set_about("new"))
    eq(meta(h), { about = "new", read = 3, unread = 2 })
  end)
end)
