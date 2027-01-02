local t = require("helpers")
local bc = require("huddle")

local mock_cli = t.mock_cli
local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test

local function submit(view, text)
  view:clear_prompt()
  view:append_prompt_text(text)
  view:submit()
end

local function pending_draft(target, origin)
  local message = "Handoff draft is being written " .. origin
  target:render_now()
  assert_true(target:get_prompt_text() == "", "the draft is still pending")
  assert_true(buf_text(target.buf):find(message, 1, true), buf_text(target.buf))
  assert_true(vim.iter(target.session.blocks):any(function(block)
    return block.kind == "notice" and block.level == "info" and block.text == message
  end), message)
end

run_test("handoff from a channel or its log identifies the writer before the draft arrives", function()
  t.with_group(function(h)
    h.say("/add mock_claude:writer")
    h.say("@writer start")
    h.wait_prompt("writer", 1)
    local task = h.running("writer")
    h.done("writer", "ready")
    local origin = "by writer in #" .. h.g.channel
    local function destination(source)
      wait_for(function() return vim.api.nvim_get_current_buf() ~= source.buf end, 1000, "handoff target")
      local dst = require("huddle.view").get(vim.api.nvim_get_current_buf())
      table.insert(h.views, dst)
      pending_draft(dst, origin)
      return dst
    end

    h.say("/handoff next @writer prepare @mock_codex")
    h.wait_prompt("writer", 2)
    local channel = destination(h.v)
    assert_true(channel.session.channel == "next")
    h.done("writer", "<handoff>channel draft</handoff>")
    wait_for(function() return channel:get_prompt_text() == "/add mock_codex\nchannel draft" end, 1000, "channel draft")
    assert_true(#channel.session.messages == 0)

    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:open_log(task)
    local log = require("huddle.view").get(vim.api.nvim_get_current_buf())
    submit(log, "/handoff mock_codex continue")
    h.wait_prompt("writer", 3)
    local chat = destination(log)
    assert_true(not chat._group and chat.session.provider_name == "mock_codex")
    h.done("writer", "<handoff>log draft</handoff>")
    wait_for(function() return chat:get_prompt_text() == "log draft" end, 1000, "log draft")
    for _, block in ipairs(chat.session.blocks) do
      assert_true(block.kind ~= "user", "the log draft stays unsent")
    end
  end)
end)

---Send a `/handoff` and wait for the new chat.
local function handoff(src, args)
  submit(src, "/handoff " .. args)
  assert_true(src:get_prompt_text() == "", "the command leaves the prompt")
  wait_for(function() return vim.api.nvim_get_current_buf() ~= src.buf end, 5000, "new chat")
  return require("huddle.view").get(vim.api.nvim_get_current_buf())
end

run_test("handoff drafts in the source chat and fills the new chat without sending", function()
  local relay = require("huddle.relay")
  local p, rest = relay._parse_args("mock_codex run phase 100%")
  assert_true(p == "mock_codex" and rest == "run phase 100%", "provider should be split from goal")
  p, rest = relay._parse_args("run phase one")
  assert_true(p == nil and rest == "run phase one", "goal without provider should stay whole")
  assert_true(relay._extract_draft("Sure:\n<handoff>\nDo X\n</handoff>\nok") == "Do X", "draft tags should be stripped")
  assert_true(relay._extract_draft("Do X") == "Do X", "untagged draft should be kept")

  local src = bc.open({ provider = "mock_claude" })
  wait_for(function() return src.session.state == "idle" end, 5000, "source ready")
  submit(src, "/handoff mock_codex too early")
  vim.wait(50)
  assert_true(vim.api.nvim_get_current_buf() == src.buf, "handoff needs an answer first")
  assert_true(src:get_prompt_text() == "/handoff mock_codex too early", "a refused command stays in the prompt")
  src:clear_prompt()
  src.session:send_prompt("hello")
  wait_for(function() return not src.session:is_busy() end, 5000, "source answered")

  local dst = handoff(src, "mock_codex run phase 100%")
  assert_true(dst and dst ~= src and dst.session.provider_name == "mock_codex", "new chat should open")
  assert_true(dst.session.cwd == src.session.cwd, "handoff should keep cwd")
  wait_for(function() return dst:get_prompt_text() == "Claude reply done!" end, 5000, "draft in prompt")
  wait_for(function() return dst.session.state == "idle" end, 5000, "target ready")
  assert_true(buf_text(src.buf):find("run phase 100%", 1, true) ~= nil, "goal should be in the source request")
  for _, blk in ipairs(dst.session.blocks) do
    assert_true(blk.kind ~= "user", "draft must not be sent automatically")
  end
  vim.api.nvim_buf_delete(dst.buf, { force = true })

  -- Without a provider, the source chat's provider is used, not default_provider.
  vim.api.nvim_set_current_buf(src.buf)
  local same = handoff(src, "keep going")
  assert_true(same ~= src and same.session.provider_name == "mock_claude", "handoff should default to the source provider")
  wait_for(function() return same:get_prompt_text() == "Claude reply done!" end, 5000, "same-provider draft")
  vim.api.nvim_buf_delete(same.buf, { force = true })

  -- Failed turn: nothing is inserted.
  vim.api.nvim_set_current_buf(src.buf)
  local orig = src.session.driver.send_prompt
  src.session.driver.send_prompt = function(_, _, cb) cb({ message = "boom" }, nil) end
  local failed_dst = handoff(src, "mock_codex go")
  src.session.driver.send_prompt = orig
  assert_true(failed_dst:get_prompt_text() == "", "failed handoff must not insert text")
  vim.api.nvim_buf_delete(failed_dst.buf, { force = true })

  -- The key asks for the goal.
  vim.api.nvim_set_current_buf(src.buf)
  local orig_input = vim.ui.input
  vim.ui.input = function(_, cb) cb("by key") end
  vim.api.nvim_feedkeys(vim.keycode("<localleader>h"), "xt", false)
  wait_for(function() return vim.api.nvim_get_current_buf() ~= src.buf end, 5000, "chat from the key")
  vim.ui.input = orig_input
  vim.api.nvim_buf_delete(0, { force = true })
  vim.api.nvim_buf_delete(src.buf, { force = true })
end)

run_test("review sends the last exchange to a restricted reviewer", function()
  local config = require("huddle.config")
  local views = require("huddle.view")
  assert_true(config.defaults.review_provider == "claude", "claude should review by default")
  local default_reviewer = config.options.review_provider
  local modes = { mock_codex = "read-only", mock_claude = "manual", mock_agy = "default" }
  for provider, mode in pairs(modes) do
    -- Looser user settings must not win over the review mode.
    config.options.providers.mock_codex.sandbox = "danger-full-access"
    config.options.providers.mock_codex.approval_policy = "never"
    local src = bc.open({ provider = "mock_claude" })
    wait_for(function() return src.session.state == "idle" end, 5000, "source ready")
    src.session:send_prompt("original request")
    wait_for(function() return not src.session:is_busy() end, 5000, "source answered")
    config.options.review_provider = provider
    vim.api.nvim_feedkeys(vim.keycode("<localleader>v"), "xt", false)
    config.options.review_provider = default_reviewer
    local dst = views.get(vim.api.nvim_get_current_buf())
    assert_true(dst ~= src and dst.session.provider_name == provider, "reviewer should open: " .. provider)
    local cfg = dst._resolved.provider_cfg
    assert_true((cfg.initial_mode or cfg.permission_mode or cfg.mode) == mode, "review mode for " .. provider)
    if provider == "mock_claude" then
      -- Its command is a custom one, which gets no other flags.
      local cmd = table.concat(dst.session.driver._transport._opts.cmd, " ")
      assert_true(cmd:find("--permission-mode manual", 1, true) ~= nil, "claude review must be started in manual mode: " .. cmd)
    end
    if provider == "mock_codex" then
      local d = dst.session.driver
      assert_true(d._sandbox == "read-only" and d._approval_policy == "on-request", "codex review must stay read-only")
    end
    config.options.providers.mock_codex.sandbox = nil
    config.options.providers.mock_codex.approval_policy = nil
    wait_for(function()
      return #dst.session.input_history == 1 and not dst.session:is_busy()
    end, 5000, "review sent by " .. provider)
    local sent = dst.session.input_history[1]
    for _, want in ipairs({ "> original request", "> Claude reply done!" }) do
      assert_true(sent:find(want, 1, true) ~= nil, "review prompt should contain " .. want)
    end
    assert_true(dst:get_prompt_text() == "", "prompt should be cleared after sending")
    assert_true(config.options.providers[provider].initial_mode == nil, "user config must not change")
    vim.api.nvim_buf_delete(dst.buf, { force = true })

    -- false asks.
    vim.api.nvim_set_current_buf(src.buf)
    local orig_select, asked = vim.ui.select, nil
    vim.ui.select = function(items) asked = items end
    config.options.review_provider = false
    vim.api.nvim_feedkeys(vim.keycode("<localleader>v"), "xt", false)
    vim.ui.select = orig_select
    config.options.review_provider = default_reviewer
    assert_true(asked and not vim.tbl_contains(asked, "mock_claude"), "false should ask among other providers")
    vim.api.nvim_buf_delete(src.buf, { force = true })
  end
end)

local function check_steering()
  local function hold(provider, trigger)
    local v = bc.open({ provider = provider })
    wait_for(function() return v.session.state == "idle" end, 5000, provider .. " ready")
    local ends = {}
    assert_true(v.session:send_prompt(trigger, function(err, res) ends[#ends + 1] = { err = err, res = res } end), "hold sent")
    wait_for(function() return buf_text(v.buf):find("Wor", 1, true) ~= nil end, 5000, "partial text")
    return v, ends
  end
  local function type_and_send(v, text)
    v:append_prompt_text(text)
    v:submit()
  end
  local function kinds(v)
    return vim.tbl_map(function(b) return b.kind .. ":" .. (b.text or "") end, v.session.blocks)
  end

  for _, case in ipairs({
    { "mock_claude_steer", "HOLD_MERGE" },
    { "mock_claude_steer", "HOLD_SEPARATE" },
    { "mock_codex", "HOLD_MERGE" },
    { "mock_codex", "HOLD_SEPARATE" },
    { "mock_agy", "TRIGGER_HOLD" },
  }) do
    local v, ends = hold(case[1], case[2])
    type_and_send(v, "/compact")
    assert_true(v:get_prompt_text() == "/compact", "slash command must stay in the prompt")
    v:clear_prompt()
    type_and_send(v, "extra")
    assert_true(v:get_prompt_text() == "", "sent message should leave the prompt")
    assert_true(v.session.blocks[#v.session.blocks].steer == "waiting", "message should wait first")
    assert_true(buf_text(v.buf):find("## You (mid-turn, waiting)", 1, true) ~= nil, "waiting label")
    wait_for(function() return not v.session:is_busy() end, 5000, case[2] .. " finished")
    vim.wait(150)
    local want = { "user:" .. case[2], "assistant:Working.", "user:extra", "assistant:Got extra" }
    assert_true(vim.deep_equal(kinds(v), want), case[2] .. " order: " .. vim.inspect(kinds(v)))
    assert_true(#ends == 1 and not ends[1].err, "turn must end exactly once")
    assert_true(v.session.blocks[3].steer == "applied" and v.session.state == "idle", "message should be applied")
    vim.api.nvim_buf_delete(v.buf, { force = true })
  end

  for _, case in ipairs({
    { "mock_claude_steer", "HOLD_QUEUE", "extra" },
    { "mock_claude_steer", "HOLD_BETWEEN", "extra" },
    { "mock_codex", "HOLD_QUEUE", "extra" },
    { "mock_agy", "TRIGGER_HOLD", "STEER_CANCEL" },
  }) do
    local v, ends = hold(case[1], case[2])
    type_and_send(v, case[3])
    vim.wait(150)
    assert_true(v.session:is_busy(), case[2] .. " should still be running")
    v.session:cancel()
    assert_true(not v.session:steer("late"), "no message while cancelling")
    wait_for(function() return not v.session:is_busy() end, 5000, case[2] .. " cancelled")
    assert_true(#ends == 1 and ends[1].res.stop_reason == "cancelled", "cancel must end the turn once")
    assert_true(buf_text(v.buf):find("## You (mid-turn, not applied)", 1, true) ~= nil, "dropped label")
    vim.api.nvim_buf_delete(v.buf, { force = true })
  end

  -- agy refuses messages for a moment after an answer; they are sent again, even past the end of the turn.
  local rv, rends = hold("mock_agy", "TRIGGER_HOLD")
  type_and_send(rv, "REFUSE_TWICE")
  wait_for(function() return not rv.session:is_busy() end, 5000, "refused message delivered")
  assert_true(
    vim.deep_equal(kinds(rv), { "user:TRIGGER_HOLD", "assistant:Wor", "user:REFUSE_TWICE", "assistant:Got REFUSE_TWICE" }),
    vim.inspect(kinds(rv))
  )
  assert_true(#rends == 1 and not rends[1].err and rv.session.blocks[3].steer == "applied", vim.inspect(rends))
  vim.api.nvim_buf_delete(rv.buf, { force = true })

  rv, rends = hold("mock_agy", "TRIGGER_HOLD")
  type_and_send(rv, "REFUSE_ALWAYS")
  vim.wait(250)
  assert_true(rv.session:is_busy() and rv.session.blocks[3].steer == "waiting", "refused message should keep waiting")
  rv.session:cancel()
  wait_for(function() return not rv.session:is_busy() end, 2000, "cancel while refused")
  vim.wait(250)
  assert_true(#rends == 1 and rends[1].res.stop_reason == "cancelled", vim.inspect(rends))
  assert_true(rv.session.blocks[3].steer == "dropped", "refused message should be marked as not applied")
  vim.api.nvim_buf_delete(rv.buf, { force = true })

  -- Without the echo flag, the message is refused and kept in the prompt.
  local v = hold("mock_claude", "HOLD_MERGE")
  type_and_send(v, "extra")
  assert_true(v:get_prompt_text() == "extra", "refused message should stay in the prompt")
  vim.api.nvim_buf_delete(v.buf, { force = true })
end

run_test("messages sent mid-turn reach the agent and the turn ends once", function()
  local config = require("huddle.config")
  local provider = {
    adapter = "claude",
    cmd = { "python3", "-u", mock_cli, "claude", "--replay-user-messages" },
  }
  t.with_stubs(config.options.providers, { mock_claude_steer = provider }, check_steering)
end)

---All quickfix lists, and which one is shown.
local function quickfix_lists()
  local lists = { nr = vim.fn.getqflist({ nr = 0 }).nr }
  for nr = 1, vim.fn.getqflist({ nr = "$" }).nr do
    local list = vim.fn.getqflist({ nr = nr, title = 1, items = 1, idx = 0, context = 1 })
    lists[nr] = { title = list.title, items = list.items, idx = list.idx, context = list.context }
  end
  return lists
end

local function set_quickfix_lists(lists)
  vim.fn.setqflist({}, "f")
  for _, list in ipairs(lists) do
    vim.fn.setqflist({}, " ", list)
  end
  if lists.nr > 0 then
    vim.cmd("silent " .. lists.nr .. "chistory")
  end
end

---Run fn without quickfix lists, and bring back those that were there, which other tests share.
local function with_quickfix(fn)
  local lists = quickfix_lists()
  vim.fn.setqflist({}, "f")
  local ok, err = pcall(fn)
  vim.cmd("cclose")
  set_quickfix_lists(lists)
  assert_true(ok, tostring(err))
end

run_test("turns end with the edited files, which open in quickfix", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  dir = vim.uv.fs_realpath(dir)
  local function write(name, text)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(text)
    f:close()
  end
  write("clean.txt", "1\n2\n3\n4\n5\n")
  write("dirty.txt", "1\n2\n3\n")
  local autoread = vim.o.autoread
  vim.o.autoread = true
  vim.cmd("edit " .. dir .. "/clean.txt")
  local clean = vim.api.nvim_get_current_buf()
  vim.cmd("edit " .. dir .. "/dirty.txt")
  local dirty = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(dirty, 0, 1, false, { "mine" })

  local v = bc.open({ provider = "mock_codex", cwd = dir })
  wait_for(function() return v.session:is_started() end, 5000, "ready")
  local s, finish = v.session, nil
  local real = s.driver.send_prompt
  s.driver.send_prompt = function(_, _, cb) finish = cb end
  assert_true(s:send_prompt("edit things"))
  local function edit(id, status, name, extra)
    s:_on_event({ type = "tool_call", id = id, title = "Edit " .. name, tool_kind = "edit", status = status, content = {
      vim.tbl_extend("force", { type = "diff", path = name, file = dir .. "/" .. name }, extra),
    } })
  end
  write("clean.txt", "1\n2\n3\nFOUR\nfive\nsix\n")
  write("dirty.txt", "1\n3\n")
  edit("e1", "completed", "clean.txt", { oldText = "4\n5", newText = "FOUR\nfive\nsix" })
  edit("e2", "completed", "dirty.txt", { diff = "@@ -1,3 +1,2 @@\n 1\n-2\n 3\n" })
  edit("e3", "failed", "rejected.txt", { oldText = "a", newText = "b" })
  edit("e4", "completed", "new.txt", { whole = true, oldText = "", newText = "x\n" })
  s:_on_event({ type = "tool_call", id = "td", title = "Turn diff", tool_kind = "edit", status = "completed",
    content = { { type = "diff", path = "turn diff", diff = "@@ -1 +1 @@\n-a\n+b\n" } } })
  finish(nil, { stop_reason = "end_turn" })

  local ok, err = pcall(with_quickfix, function()
    local text = buf_text(v.buf)
    for _, want in ipairs({ "Edited 3 files", "clean.txt  +3 -2", "dirty.txt  +0 -1  (this file has unsaved", "new.txt  written" }) do
      assert_true(text:find(want, 1, true) ~= nil, "missing " .. want .. "\n" .. text)
    end
    assert_true(vim.api.nvim_buf_get_lines(clean, 3, 4, false)[1] == "FOUR", "clean buffer should be reloaded")
    assert_true(vim.api.nvim_buf_get_lines(dirty, 0, 1, false)[1] == "mine", "unsaved changes must survive")

    local chat_win = vim.api.nvim_get_current_win()
    assert_true(v:open_changed_files(), "quickfix")
    local qf = vim.fn.getqflist()
    local got = vim.tbl_map(function(i) return vim.fs.basename(vim.api.nvim_buf_get_name(i.bufnr)) .. ":" .. i.lnum .. ":" .. i.text end, qf)
    assert_true(vim.deep_equal(got, { "clean.txt:4:+ FOUR", "dirty.txt:2:- 2", "new.txt:1:written" }), vim.inspect(got))
    vim.cmd("cc 1")
    assert_true(vim.api.nvim_win_get_buf(chat_win) == v.buf, "opening an entry must not replace the chat")
    assert_true(vim.api.nvim_get_current_buf() == clean, "entry should open the file")
    vim.cmd("cclose")
    if vim.api.nvim_get_current_win() ~= chat_win then vim.cmd("close") end
    vim.api.nvim_set_current_win(chat_win)

    -- Jumps, with the edit rows rather than the role header above them.
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local function line() return vim.api.nvim_get_current_line() end
    v:jump("prompt", 1)
    assert_true(line() == "## You", line())
    v:jump("change", 1)
    assert_true(line():find("Edit clean.txt", 1, true) ~= nil, line())
    v:jump("error", 1)
    assert_true(line():find("Edit rejected.txt", 1, true) ~= nil, line())
    v:jump("prompt", 1)
    assert_true(v:is_cursor_in_prompt(), "after the last message comes the input area")
    v:jump("prompt", -1)
    assert_true(line() == "## You", line())
  end)
  s.driver.send_prompt = real
  s:stop()
  vim.o.autoread = autoread
  vim.api.nvim_buf_delete(v.buf, { force = true })
  vim.api.nvim_buf_delete(clean, { force = true })
  vim.api.nvim_buf_delete(dirty, { force = true })
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end)

run_test("the list of edited files is that of the turn at the cursor, or else of the last one", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  dir = vim.uv.fs_realpath(dir)
  local v = bc.open({ provider = "mock_codex", cwd = dir })
  wait_for(function() return v.session:is_started() end, 5000, "ready")
  local s, finish = v.session, nil
  s.driver.send_prompt = function(_, _, cb) finish = cb end
  local function turn(name)
    assert_true(s:send_prompt("turn " .. name))
    s:_on_event({ type = "assistant_delta", text = "answer " .. name })
    if name ~= "none" then
      vim.fn.writefile({ "x" }, dir .. "/" .. name)
      s:_on_event({ type = "tool_call", id = name, title = "Edit " .. name, tool_kind = "edit", status = "completed",
        content = { { type = "diff", path = name, file = dir .. "/" .. name, whole = true, oldText = "", newText = "x\n" } } })
    end
    finish(nil, { stop_reason = "end_turn" })
  end
  local win = vim.api.nvim_get_current_win()
  local ok, err = pcall(with_quickfix, function()
    for _, name in ipairs({ "one", "none", "two" }) do turn(name) end
    v:render_now()
    local function listed(pattern)
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search(pattern, "cW") > 0, pattern .. "\n" .. buf_text(v.buf))
      vim.api.nvim_feedkeys(vim.keycode("<localleader>f"), "xt", false)
      local names = vim.tbl_map(function(i) return vim.fs.basename(vim.api.nvim_buf_get_name(i.bufnr)) end, vim.fn.getqflist())
      assert_true(vim.fn.getqflist({ nr = "$" }).nr == 1, "each key press makes one list")
      vim.fn.setqflist({}, "f")
      vim.cmd("cclose")
      vim.api.nvim_set_current_win(win)
      return table.concat(names, " ")
    end
    for pattern, want in pairs({
      ["^  one  written"] = "one", ["^turn one"] = "one", ["^answer one"] = "one", ["Edit one"] = "one",
      ["^  two  written"] = "two", ["^answer two"] = "two",
      -- This one has no files.
      ["^answer none"] = "two",
    }) do
      local got = listed(pattern)
      assert_true(got == want, pattern .. " lists " .. got)
    end
  end)
  vim.api.nvim_buf_delete(v.buf, { force = true })
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end)

run_test("quickfix lists that were there before a test are there after it", function()
  with_quickfix(function()
    for i = 1, 3 do
      vim.fn.setqflist({}, " ", { title = "mine " .. i, items = { { text = "a" .. i }, { text = "b" .. i } }, idx = 2 })
    end
    vim.cmd("silent colder")
    local before = quickfix_lists()
    assert_true(#before == 3 and before.nr == 2 and before[1].title == "mine 1", vim.inspect(before))
    local ok, err = pcall(with_quickfix, function()
      assert_true(#quickfix_lists() == 0, "starts without lists")
      for _ = 1, 12 do vim.fn.setqflist({ { text = "other" } }, " ") end
      error("failed", 0)
    end)
    assert_true(not ok and tostring(err):find("failed", 1, true), "errors are passed on")
    assert_true(vim.deep_equal(quickfix_lists(), before), vim.inspect(quickfix_lists()))
  end)
end)

run_test("relay: closed target buffer warns safely; channel_handoff and chat_handoff guard invalid targets", function()
  local relay = require("huddle.relay")
  local util = require("huddle.util")
  local config = require("huddle.config")
  local providers = require("huddle.providers")

  -- 1. start_handoff when target chat is closed before draft finishes notifies WARN without error
  local src = bc.open({ provider = "mock_claude" })
  wait_for(function() return src.session.state == "idle" end, 5000, "source ready")
  src.session:send_prompt("hello")
  wait_for(function() return not src.session:is_busy() end, 5000, "source answered")

  local finish_draft
  local orig_send = src.session.driver.send_prompt
  src.session.driver.send_prompt = function(_, _, cb) finish_draft = cb end
  local notes = {}
  t.with_stubs(util, { notify = function(msg, lvl) notes[#notes + 1] = { msg = msg, lvl = lvl } end }, function()
    local ok, err = relay.chat_handoff(src, "mock_codex ship it")
    assert_true(ok and err == nil, tostring(err))
    wait_for(function() return vim.api.nvim_get_current_buf() ~= src.buf and finish_draft ~= nil end, 3000, "target opened")
    pending_draft(require("huddle.view").get(vim.api.nvim_get_current_buf()), "in " .. vim.api.nvim_buf_get_name(src.buf))
    vim.api.nvim_buf_delete(vim.api.nvim_get_current_buf(), { force = true })
    src.session:_on_event({ type = "assistant_delta", text = "<handoff>DRAFT</handoff>" })
    finish_draft(nil, { stop_reason = "end_turn" })
  end)
  src.session.driver.send_prompt = orig_send
  assert_true(vim.iter(notes):any(function(n) return n.msg:find("handoff chat was closed", 1, true) ~= nil and n.lvl == vim.log.levels.WARN end), vim.inspect(notes))

  -- 2. chat_handoff guards removed/workflow_bot log and unresolvable provider
  local ok1, err1 = relay.chat_handoff({ _log_of = true, session = { removed = true, group_name = "dev" } }, "go")
  assert_true(not ok1 and err1:find("was removed", 1, true) ~= nil, tostring(err1))
  local ok2, err2 = relay.chat_handoff({ _log_of = true, session = { workflow_bot = true, group_name = "reviewer" } }, "go")
  assert_true(not ok2 and err2:find("internal workflow agent", 1, true) ~= nil, tostring(err2))
  t.with_stubs(providers, { resolve = function() return nil, "binary missing" end }, function()
    local ok3, err3 = relay.chat_handoff(src, "mock_codex go")
    assert_true(not ok3 and err3 == "binary missing", tostring(err3))
  end)
  vim.api.nvim_buf_delete(src.buf, { force = true })

  -- 3. channel_handoff guards removed writer, unconfigured provider, and takes_only_replies mention
  t.with_group(function(h)
    h.say("/add mock_claude:dev one")
    h.wait_prompt("dev", 1)
    h.done("dev", "ANS")

    -- Writer whose provider is no longer configured
    local orig_prov = config.options.providers.mock_claude
    config.options.providers.mock_claude = nil
    local ok_p, err_p = relay.channel_handoff(h.v, "next check it")
    config.options.providers.mock_claude = orig_prov
    assert_true(not ok_p and err_p:find("provider is not configured", 1, true) ~= nil, tostring(err_p))

    -- Mentioning an agent that takes only replies
    h.g.topics.dev.options = { worker = true }
    local ok_w, err_w = relay.channel_handoff(h.v, "next @dev check it")
    h.g.topics.dev.options = nil
    assert_true(not ok_w and err_w and err_w:find("reply", 1, true) ~= nil, tostring(err_w))

    -- Removed writer returned by topic_at_cursor
    h.say("/remove dev")
    t.with_stubs(h.v, { topic_at_cursor = function() return "dev" end }, function()
      local ok_r, err_r = relay.channel_handoff(h.v, "next check it")
      assert_true(not ok_r and err_r:find("was removed", 1, true) ~= nil, tostring(err_r))
    end)
  end)
end)

run_test("relay.review: handles unknown provider, 0/1 fallback providers, and includes only applied steers", function()
  local relay = require("huddle.relay")
  local util = require("huddle.util")
  local config = require("huddle.config")
  local providers = require("huddle.providers")
  local views = require("huddle.view")

  local src = bc.open({ provider = "mock_claude" })
  wait_for(function() return src.session.state == "idle" end, 5000, "source ready")
  src.session:send_prompt("initial ask")
  wait_for(function() return not src.session:is_busy() end, 5000, "source answered")

  -- Inject applied, waiting, and dropped steer blocks after the user message
  table.insert(src.session.blocks, 2, { id = "s1", kind = "user", text = "APPLIED_STEER", steer = "applied" })
  table.insert(src.session.blocks, 3, { id = "s2", kind = "user", text = "DROPPED_STEER", steer = "dropped" })
  table.insert(src.session.blocks, 4, { id = "s3", kind = "user", text = "WAITING_STEER", steer = "waiting" })

  local notes = {}
  local saved_rp = config.options.review_provider
  local ok, err = pcall(function()
    t.with_stubs(util, { notify = function(msg, lvl) notes[#notes + 1] = { msg = msg, lvl = lvl } end }, function()
      -- 1. Unknown review_provider -> ERROR notice
      config.options.review_provider = "nonexistent_provider"
      relay.review()
      assert_true(notes[#notes].lvl == vim.log.levels.ERROR and notes[#notes].msg:find("unknown provider", 1, true) ~= nil, vim.inspect(notes[#notes]))

      -- 2. review_provider = false with 0 other available providers -> WARN notice
      config.options.review_provider = false
      t.with_stubs(providers, { resolve = function() return nil, "missing" end }, function()
        relay.review()
      end)
      assert_true(notes[#notes].lvl == vim.log.levels.WARN and notes[#notes].msg:find("no other provider", 1, true) ~= nil, vim.inspect(notes[#notes]))

      -- 3. review_provider = false with exactly 1 other available provider -> auto-opens without vim.ui.select
      local select_called, opened_opts = false, nil
      t.with_stubs(vim.ui, { select = function() select_called = true end }, function()
        t.with_stubs(providers, {
          resolve = function(name)
            return name == "mock_codex" and { cmd = { "true" } } or nil
          end,
        }, function()
          t.with_stubs(views, {
            open = function(opts) opened_opts = opts end,
          }, function()
            relay.review()
          end)
        end)
      end)
      assert_true(not select_called and opened_opts and opened_opts.provider == "mock_codex", vim.inspect({ select_called, opened_opts }))
      assert_true(opened_opts.initial_prompt:find("APPLIED_STEER", 1, true) ~= nil, "applied steer must be included")
      assert_true(opened_opts.initial_prompt:find("DROPPED_STEER", 1, true) == nil, "dropped steer must be excluded")
      assert_true(opened_opts.initial_prompt:find("WAITING_STEER", 1, true) == nil, "waiting steer must be excluded")
    end)
  end)
  config.options.review_provider = saved_rp
  vim.api.nvim_buf_delete(src.buf, { force = true })
  assert_true(ok, tostring(err))
end)

local function with_relay(fn)
  local relay = require("huddle.relay")
  local session = {
    provider_name = "mock_claude", cwd = t.root, is_busy = function() return false end,
    blocks = { { kind = "user", text = "ask" }, { kind = "assistant", text = "reply" } },
  }
  local src, opened, notes = { session = session }, {}, {}
  t.with_stubs(require("huddle.view"), {
    get = function() return src end,
    open = function(opts)
      opened[#opened + 1] = opts
      return nil
    end,
  }, function()
    t.with_stubs(require("huddle.util"), {
      notify = function(msg, level) notes[#notes + 1] = { msg, level } end,
    }, function() fn(relay, src, opened, notes) end)
  end)
end

run_test("relay: reviewer picker excludes the source and ignores cancellation, lost context and closed chats", function()
  with_relay(function(relay, src, opened)
    local cfg = require("huddle.config").options
    local providers = { mock_claude = cfg.providers.mock_claude, mock_codex = cfg.providers.mock_codex, mock_agy = cfg.providers.mock_agy }
    t.with_stubs(cfg, { review_provider = false, providers = providers }, function()
      local choose
      t.with_stubs(vim.ui, { select = function(names, _, cb)
        assert(vim.deep_equal(names, { "mock_agy", "mock_codex" }), vim.inspect(names))
        choose = cb
      end }, function()
        relay.review()
        choose(nil)
        relay.review()
        src._closed = true
        choose("mock_agy")
        src._closed = false
        relay.review()
        local saved = src.session.blocks
        src.session.blocks = {}
        choose("mock_codex")
        src.session.blocks = saved
        assert(#opened == 0)
        relay.review()
        choose("mock_codex")
        assert(#opened == 1 and opened[1].provider == "mock_codex" and opened[1].cwd == t.root)
        assert(opened[1].overrides.sandbox == "read-only" and opened[1].initial_prompt:find("> reply", 1, true))
      end)
    end)
  end)
end)

local function drain_relay()
  local done = false
  vim.schedule(function() done = true end)
  wait_for(function() return done end, 1000, "relay dispatch")
end

run_test("relay: busy chats and failed dispatches never open a target, closing cancels scheduled handoff", function()
  with_relay(function(relay, src, opened, notes)
    src.session.is_busy = function() return true end
    relay.review()
    relay.handoff()
    assert(#notes == 2)
    for _, note in ipairs(notes) do assert(note[1]:find("wait for the current turn", 1, true) and note[2] == vim.log.levels.WARN) end
    src.session.is_busy = function() return false end
    src.session.send_prompt = function() return false, "offline" end
    assert(relay.chat_handoff(src, "goal"))
    src._closed = true
    drain_relay()
    assert(#notes == 2)
    src._closed = false
    assert(relay.chat_handoff(src, "goal"))
    drain_relay()
    assert(#notes == 3 and notes[3][1] == "offline" and #opened == 0)
    src._log_of = { session = { ask = function() return nil, "queue full" end } }
    src.session.group_name = "dev"
    relay.review()
    assert(relay.chat_handoff(src, "goal"))
    drain_relay()
    assert(#notes == 4 and notes[4][1] == "queue full" and #opened == 0)
  end)
end)

run_test("relay: channel handoff ignores cancelled prompts and reports invalid names or goals", function()
  with_relay(function(relay, src, opened, notes)
    src._group = true
    local function input(values)
      local i = 0
      t.with_stubs(vim.ui, { input = function(_, cb)
        i = i + 1
        assert(i <= #values)
        cb(values[i] or nil)
      end }, relay.handoff)
      assert(i == #values)
    end
    input({ false })
    input({ "next", " " })
    assert(#notes == 0)
    input({ "two names" })
    input({ "next", "@dev" })
    assert(#opened == 0 and #notes == 2)
    assert(notes[1][1]:find("no spaces", 1, true) and notes[2][1]:find("say what to do", 1, true))
  end)
end)

run_test("relay: failed log drafts and late handoffs never write to a closed target", function()
  with_relay(function(relay, src, _, notes)
    local finish, requests = nil, 0
    local group = {
      channel = "main", topics = { dev = { provider = "mock_claude" } },
      topic_names = function() return { "dev" } end, takes_only_replies = function() return false end,
      path = function() return "history" end, last_thread = function() return "thread" end,
      ask = function(_, text, done, key)
        assert(key == "thread" and text:find("@dev ", 1, true) == 1)
        requests, finish = requests + 1, done
        return {}
      end,
    }
    local home = { session = group, _channel = "main" }
    src._log_of = home
    src.session.group_name, src.session.group_key = "dev", "thread"
    local target = { session = { add_notice = function() end } }
    local function open() return target end
    t.with_stubs(require("huddle.view"), { open = open, open_channel = open }, function()
      assert(relay.chat_handoff(src, "goal"))
      drain_relay()
      finish({ outcome = "failed", output = "partial" })
      assert(relay.chat_handoff(src, "goal"))
      drain_relay()
      target._closed = true
      finish({ outcome = "done", output = "draft" })
      target._closed = false
      assert(relay.channel_handoff(home, "next @dev goal"))
      drain_relay()
      target._closed = true
      finish({ outcome = "done", output = "draft" })
      assert(requests == 3 and #notes == 3)
      assert(notes[1][1]:find("dev wrote no draft", 1, true) and notes[1][2] == vim.log.levels.ERROR)
      assert(notes[2][1]:find("chat was closed", 1, true) and notes[2][2] == vim.log.levels.WARN)
      assert(notes[3][1] == "#next was closed; the draft is in #main" and notes[3][2] == vim.log.levels.WARN)
    end)
  end)
end)

run_test("relay: invoking handoff or review outside a chat leaves the current buffer alone", function()
  local relay = require("huddle.relay")
  local buf = vim.api.nvim_get_current_buf()
  t.with_stubs(require("huddle.view"), { get = function() return nil end }, function()
    relay.handoff()
    relay.review()
  end)
  assert(vim.api.nvim_get_current_buf() == buf)
end)
