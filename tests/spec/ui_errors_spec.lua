---Failure paths through the same keys, menus and buffers used by the UI.
local t = require("helpers")
local bc = require("huddle")
local views = require("huddle.view")
local config = require("huddle.config")
local util = require("huddle.util")
local stub = t.with_stubs
local wait = t.wait_for

local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function channel(name, fn)
  t.run_test("UI: " .. name, function()
    t.with_group(function(h)
      vim.api.nvim_set_current_buf(h.v.buf)
      fn(h)
    end)
  end)
end

local function on(h, pattern)
  h.v:render_now()
  vim.fn.cursor(1, 1)
  assert(vim.fn.search(pattern, "cW") > 0, h.text())
end

local function notice(level, part, fn)
  local notes = {}
  stub(util, { notify = function(msg, severity)
    notes[#notes + 1] = { msg, severity }
  end }, function()
    fn()
    wait(function() return #notes > 0 end, 1000, part)
  end)
  assert(#notes == 1 and notes[1][2] == level and notes[1][1]:find(part, 1, true), vim.inspect(notes))
end

local function choose(match, fn)
  local selected
  stub(vim.ui, { select = function(items, _, cb)
    assert(not selected, "unexpected second menu")
    selected = assert(vim.iter(items):find(match), "missing menu item")
    cb(selected)
  end }, function()
    fn()
    wait(function() return selected ~= nil end, 1000, "picker")
  end)
end

channel("the pin picker warns about an oversized message and leaves the log unchanged", function(h)
  local text = ("x"):rep(h.group.MAX_PIN_BYTES + 1)
  h.say(text)
  local msg, before = h.last_user(), vim.fn.readfile(h.g:path())
  notice(vim.log.levels.WARN, "this would be " .. #text, function()
    choose(function(item) return item.msg == msg end, function() h.say("/pin") end)
  end)
  assert(not msg.pinned and #h.g:pins() == 0 and msg.text == text)
  assert(vim.deep_equal(before, vim.fn.readfile(h.g:path())) and not h.g:is_busy())
end)

for _, entry in ipairs({ "key", "picker", "actions" }) do
  channel("failed recall via " .. entry .. " warns and keeps the message, log and running task", function(h)
    h.say("/add mock_claude:dev KEEP_WORK")
    h.wait_prompt("dev", 1)
    local g, msg, task = h.g, h.last_user(), h.running("dev")
    local before, write, attempts = vim.fn.readfile(g:path()), vim.fn.writefile, 0
    on(h, "^## You")
    stub(vim.fn, { writefile = function(lines, path, ...)
      if path:match("/archive/main%-recalled%.jsonl$") then
        attempts = attempts + 1
        return -1
      end
      return write(lines, path, ...)
    end }, function()
      notice(vim.log.levels.WARN, "not recalled, because the messages could not be kept", function()
        if entry == "key" then
          press("<localleader>u")
        elseif entry == "picker" then
          choose(function(item) return item.msg == msg end, function() h.say("/recall") end)
        else
          choose(function(item) return item.id == "recall" end, function() press("<localleader>m") end)
        end
      end)
    end)
    assert(attempts == 1 and not msg.recalled and msg == h.last_user())
    assert(vim.deep_equal(before, vim.fn.readfile(g:path())))
    assert(h.running("dev") == task and task.member:is_busy() and #h.prompts.dev == 1)
    h.has("KEEP_WORK")
    h.done("dev", "STILL_RUNNING")
    h.has("STILL_RUNNING")
  end)
end

local function action(id)
  choose(function(item) return item.id == id end, function() press("<localleader>m") end)
end

for _, mode in ipairs({ "retry", "resume" }) do
  channel("the action menu reports a refused " .. mode .. " without dispatching another task", function(h)
    h.say("/add mock_claude:dev work")
    h.wait_prompt("dev", 1)
    if mode == "resume" then
      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      h.open()
      assert(#h.g:paused_tasks() == 1)
    else
      h.finish.dev({ message = "offline" })
      wait(function() return not h.running("dev") end, 1000, "failure")
    end
    on(h, "^## dev")
    local count, requests = #h.g._tasks, 0
    stub(h.g, { retry_or_resume = function(_, task)
      assert(task.name == "dev" and (not not task.paused) == (mode == "resume"))
      requests = requests + 1
      return false, mode .. " refused"
    end }, function()
      notice(vim.log.levels.INFO, mode .. " refused", function() action("retry") end)
    end)
    assert(requests == 1 and #h.prompts.dev == 1 and #h.g._tasks == count)
  end)
end

channel("an expired action cannot recall a different message", function(h)
  h.say("keep this")
  on(h, "^## You")
  local function open()
    local item, choose_item
    stub(vim.ui, { select = function(items, _, cb)
      item = assert(vim.iter(items):find(function(i) return i.id == "recall" end))
      choose_item = cb
    end }, function() press("<localleader>m") end)
    return function() choose_item(item) end
  end
  local late = open()
  assert(h.g:recall({ h.last_user() }))
  h.v:render_now()
  notice(vim.log.levels.INFO, "action is no longer available", late)
  notice(vim.log.levels.INFO, "no actions available here", function()
    on(h, "^## You")
    press("<localleader>m")
  end)
  h.say("another")
  on(h, "^another")
  local stale = open()
  h.v:clear()
  h.g = h.v.session
  h.say("replacement")
  stale()
  h.has("replacement")
  assert(not h.last_user().recalled)
end)

channel("an answer command rejected by the bot command handler warns and keeps the draft", function(h)
  h.say("/add mock_claude:dev work")
  h.wait_prompt("dev", 1)
  h.done("dev", "result")
  h.v:append_prompt_text("draft")
  on(h, "^## dev · #r1")
  local commands = { check = { agent = "reviewer", provider = "mock_codex", answer = true, prompt = "check {input}" } }
  stub(config.options, { commands = commands }, function()
    stub(require("huddle.bot_commands"), { invoke = function(view, name, rest)
      assert(view == h.v and name == "check" and rest == "#r1")
      return false, "review unavailable"
    end }, function()
      notice(vim.log.levels.WARN, "review unavailable", function() action("cmd:check") end)
    end)
  end)
  assert(h.v:get_prompt_text() == "draft" and not h.g:is_busy() and not h.prompts.reviewer)
end)

channel("a waiting message being edited is not replaced by input history", function(h)
  h.say("/add mock_claude:dev first")
  h.wait_prompt("dev", 1)
  h.go_on("@dev second")
  local msg = h.last_user()
  h.v:edit_message(msg)
  vim.cmd("stopinsert")
  assert(h.v._edit and h.v:get_prompt_text() == msg.text)
  h.v:append_prompt_text(" revised")
  local draft = h.v:get_prompt_text()
  h.v:browse_input(-1)
  h.v:browse_input(1)
  assert(h.v:get_prompt_text() == draft and h.v._edit.msg == msg and #h.prompts.dev == 1)
end)

channel("plain notes and the prompt have no task to fold, reply to or reference", function(h)
  h.say("plain note")
  on(h, "^## You")
  assert(not h.v:_toggle_card_at_cursor())
  h.v:focus_prompt(false)
  local cursor = vim.api.nvim_win_get_cursor(0)
  assert(not h.v:_toggle_card_at_cursor())
  h.v:goto_task(nil)
  h.v:reply_at_cursor()
  h.v:refer_at_cursor()
  assert(vim.api.nvim_get_current_buf() == h.v.buf and vim.deep_equal(cursor, vim.api.nvim_win_get_cursor(0)))
  assert(h.v:get_prompt_text() == "" and #h.g.messages == 1)
end)

channel("archiving reopens a closed main channel in the same window", function(h)
  h.say("saved main note")
  local win = vim.api.nvim_get_current_win()
  local old = bc.open_channel({ cwd = h.cwd, channel = "old" })
  table.insert(h.views, old)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  assert(not views.find_channel(h.cwd, "main"))
  old:append_prompt_text("save this")
  old:submit()
  old:append_prompt_text("/archive")
  old:submit()
  wait(function() return not vim.api.nvim_buf_is_valid(old.buf) end, 1000, "archived")
  local main = assert(views.find_channel(h.cwd, "main"))
  table.insert(h.views, main)
  assert(vim.api.nvim_get_current_win() == win and vim.api.nvim_win_get_buf(win) == main.buf)
  assert(#main.session.messages == 1 and main.session.messages[1].text == "saved main note")
end)

channel("archiving with main visible preserves both windows, focus, messages and draft", function(h)
  h.say("main note")
  h.v:render_now()
  h.v:append_prompt_text("keep draft")
  local main = vim.api.nvim_get_current_win()
  vim.cmd("vsplit")
  local other = vim.api.nvim_get_current_win()
  local old = bc.open_channel({ cwd = h.cwd, channel = "old" })
  table.insert(h.views, old)
  old:append_prompt_text("save this")
  old:submit()
  assert(vim.api.nvim_win_get_buf(main) == h.v.buf)
  assert(vim.api.nvim_win_get_buf(other) == old.buf and vim.api.nvim_get_current_win() == other)
  old:append_prompt_text("/archive")
  old:submit()
  wait(function() return not vim.api.nvim_buf_is_valid(old.buf) end, 1000, "archived")
  assert(vim.api.nvim_win_is_valid(other), "archive closed the focused split")
  assert(vim.api.nvim_get_current_win() == other, "archive moved focus")
  for _, win in ipairs({ main, other }) do
    assert(vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == h.v.buf)
  end
  assert(h.v.session == h.g and #h.g.messages == 1 and h.g.messages[1].text == "main note")
  assert(h.text():find("main note", 1, true) and h.v:get_prompt_text() == "keep draft")
  vim.api.nvim_win_close(other, true)
end)

channel("recreating a lost boundary mark preserves a multiline draft", function(h)
  h.v:append_prompt_text("draft\nsecond")
  local sep = h.v:_get_sep_row()
  local ns = vim.api.nvim_get_namespaces().huddle_boundary
  vim.api.nvim_buf_clear_namespace(h.v.buf, ns, 0, -1)
  assert(h.v:_get_sep_row() == sep)
  local mark = vim.api.nvim_buf_get_extmark_by_id(h.v.buf, ns, h.v._sep_mark, { details = true })
  assert(mark[1] == sep and mark[3].right_gravity == false)
  assert(h.v:get_prompt_text() == "draft\nsecond")
end)

channel("repeated transcript edits queue one restore and preserve the prompt", function(h)
  h.say("original")
  local v = h.v
  v:append_prompt_text("draft")
  vim.bo[v.buf].modifiable = true
  vim.api.nvim_buf_set_lines(v.buf, 0, 1, false, { "bad" })
  vim.api.nvim_buf_set_lines(v.buf, 1, 2, false, { "worse" })
  assert(v._restore_pending)
  v:_schedule_restore(true)
  wait(function() return not v._restore_pending end, 1000, "restored")
  assert(v:get_prompt_text() == "draft" and v:is_cursor_in_prompt())
  h.has("original")
  h.lacks("worse")
end)

channel("focus and render restore missing prompt lines and release the edit guard on errors", function(h)
  local v = h.v
  vim.bo[v.buf].modifiable = false
  local ok, err = pcall(v._with_modifiable, v, function() error("update failed") end)
  assert(not ok and err:find("update failed", 1, true) and not vim.bo[v.buf].modifiable and v._internal_edit == 0)
  local sep = v:_get_sep_row()
  v:_with_modifiable(function() vim.api.nvim_buf_set_lines(v.buf, sep + 2, -1, false, {}) end)
  v:focus_prompt(false)
  assert(v:is_cursor_in_prompt() and vim.fn.line(".") == sep + 3 and v:get_prompt_text() == "")
  v:_with_modifiable(function() vim.api.nvim_buf_set_lines(v.buf, sep + 1, -1, false, {}) end)
  v:render_now()
  assert(vim.api.nvim_buf_line_count(v.buf) == v:_get_sep_row() + 3 and v:get_prompt_text() == "")
end)

channel("a queued render still runs if no timer is available and disabling the winbar preserves it", function(h)
  local v = h.v
  h.say("render me")
  v:render_now()
  local bar = vim.wo.winbar
  stub(config.options, { winbar = false }, function()
    vim.wo.winbar = "custom"
    stub(vim.uv, { new_timer = function() return nil end }, function()
      stub(v, { _timer = false }, function()
        v:schedule_render()
        assert(not v._dirty and t.buf_text(v.buf):find("render me", 1, true))
      end)
    end)
    assert(vim.wo.winbar == "custom")
  end)
  vim.wo.winbar = bar
end)

channel("a running channel stays usable if the animation timer cannot be allocated", function(h)
  h.say("/add mock_claude:dev active")
  h.wait_prompt("dev", 1)
  local attempts = 0
  stub(vim.api, { nvim_list_uis = function() return { {} } end }, function()
    stub(vim.uv, { new_timer = function() attempts = attempts + 1 end }, function()
      h.v:render_now()
    end)
  end)
  assert(attempts > 0 and not h.v._anim_running)
  h.done("dev", "finished")
  h.has("finished")
end)

channel("a queued timer callback after wipeout cannot redraw or reopen the channel", function(h)
  local v, tick, late = h.v
  v:render_now()
  local timer = { start = function(_, _, _, cb) tick = cb end, stop = function() end, close = function() end }
  stub(v, { _timer = timer }, function() v:schedule_render() end)
  stub(vim, { schedule = function(fn) late = fn end }, tick)
  vim.api.nvim_buf_delete(v.buf, { force = true })
  stub(v, { render_now = function() error("late render") end }, late)
  assert(v._closed and not views.get(v.buf))
end)

channel("opening a chat over a channel keeps the channel intact and ignores callbacks for the hidden view", function(h)
  local v = bc.open({ buf = h.v.buf, provider = "mock_codex", cwd = h.cwd })
  assert(v.buf ~= h.v.buf and views.get(h.v.buf) == h.v)
  table.insert(h.views, v)
  wait(function() return v.session:is_started() end, 5000, "chat started")
  v:append_prompt_text("keep")
  v:focus_prompt(false)
  local cursor = vim.api.nvim_win_get_cursor(0)
  assert(not v:goto_answer_at_cursor() and not v:_title_at_cursor())
  assert(h.v:topic_at_cursor() == nil)
  h.v:_show_output("keep")
  h.v:_scroll_to_top(false)
  assert(vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor) and v:get_prompt_text() == "keep")
end)

channel("late callbacks on a wiped view cannot edit its replacement or consume a warm client", function(h)
  local v = h.v
  vim.api.nvim_buf_delete(v.buf, { force = true })
  h.open()
  h.v:append_prompt_text("new draft")
  local discarded = 0
  assert(not v:load_session({ warm_client = { discard = function() discarded = discarded + 1 end } }))
  assert(discarded == 1)
  stub(util, { notify = function() error("stale permission notification") end }, function()
    v.session._on_permission({ tool_call = { title = "late" } })
    v:_maybe_auto_prompt()
  end)
  v:_with_modifiable(function() error("editing a wiped buffer") end)
  v:append_prompt_text("late")
  v:_snapshot_prompt()
  v:_schedule_restore(true)
  v:focus_prompt(true)
  v:_sync_modifiable()
  v:_decorate_prompt()
  v:_render_animation_frame()
  v:render_now()
  v:clear()
  v:destroy()
  assert(v:_get_sep_row() == 0 and not v._restore_pending and not views.get(v.buf))
  assert(vim.api.nvim_get_current_buf() == h.v.buf and h.v:get_prompt_text() == "new draft")
end)

channel("losing focus twice before the reply closes preserves the draft", function(h)
  h.say("/add mock_claude:dev work")
  h.wait_prompt("dev", 1)
  h.done("dev", "ready")
  on(h, "^## dev · #r1")
  local home = vim.api.nvim_get_current_win()
  press("<localleader>a")
  vim.cmd("stopinsert")
  local popup = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_line("draft")
  vim.api.nvim_set_current_win(home)
  vim.api.nvim_set_current_win(popup)
  vim.api.nvim_set_current_win(home)
  wait(function() return not vim.api.nvim_win_is_valid(popup) end, 1000, "reply closed")
  press("<localleader>a")
  vim.cmd("stopinsert")
  assert(vim.api.nvim_get_current_line() == "draft" and #h.prompts.dev == 1)
  press("q")
end)

local function chat(name, fn)
  t.run_test("UI: " .. name, function()
    local v = bc.open({ provider = "mock_codex", cwd = t.root })
    local ok, err = pcall(function()
      wait(function() return v.session:is_started() end, 5000, "chat ready")
      fn(v)
    end)
    if vim.api.nvim_buf_is_valid(v.buf) then vim.api.nvim_buf_delete(v.buf, { force = true }) end
    assert(ok, err)
  end)
end

chat("sending in insert mode reconnects a stopped CLI and leaves insert mode", function(v)
  local first = v.session
  first:stop()
  v:focus_prompt(false)
  local stop, cmd = 0, vim.cmd
  stub(vim, { cmd = setmetatable({}, { __index = cmd, __call = function(_, command)
    if command == "stopinsert" then stop = stop + 1 end
    return cmd(command)
  end }) }, function() press("irestart<C-s>") end)
  assert(stop > 0 and vim.api.nvim_get_mode().mode == "n" and v.session ~= first)
  wait(function() return v.session.state == "idle" and #v.session.input_history == 1 end, 5000, "reconnected")
  assert(v.session.input_history[1] == "restart" and v:get_prompt_text() == "")
end)

chat("unknown settings and effort without models fall back to the available config picker", function(v)
  local options = { { id = "flag", type = "boolean", currentValue = true } }
  local choices = 0
  stub(v.session, { config_options = options, modes = {}, models = {} }, function()
    stub(vim.ui, { select = function(items, opts, cb)
      assert(opts.prompt == "Config option" and #items == 1 and items[1].id == "flag")
      choices = choices + 1
      cb(nil)
    end }, function()
      v:select_config("effort")
      v:select_config("unknown")
    end)
  end)
  assert(choices == 2 and not v.session.options_changed)
end)

t.run_test("UI: a hidden running chat is found after the last chat is wiped and opens in a split on switch failure", function()
  -- Keep lookup independent of chats left open by other specs.
  local registry = dofile(t.root .. "/lua/huddle/view.lua")
  assert(not registry.current_or_last())
  local opened = {}
  local function open(provider)
    local v = registry.open({ provider = provider, cwd = t.root })
    opened[#opened + 1] = v
    wait(function() return v.session:is_started() end, 5000, "started " .. provider)
    return v
  end
  local initial = vim.api.nvim_get_current_win()
  local ok, err = pcall(function()
    local v = open("mock_codex")
    local last = open("mock_claude")
    vim.cmd("enew")
    vim.api.nvim_buf_delete(last.buf, { force = true })
    assert(registry.current_or_last() == v and registry.find_running("mock_codex") == v)
    v.session:_on_event({ type = "permission", tool_call = { title = "waiting" }, respond = function() end })
    local switch = vim.api.nvim_set_current_buf
    stub(config.options, { auto_prompt_permissions = false }, function()
      stub(vim.api, { nvim_set_current_buf = function(buf)
        if buf == v.buf then error("cannot replace current buffer") end
        return switch(buf)
      end }, function() assert(registry.goto_waiting()) end)
    end)
    assert(vim.api.nvim_get_current_buf() == v.buf and vim.api.nvim_get_current_win() ~= initial)
  end)
  for _, v in ipairs(opened) do
    if vim.api.nvim_buf_is_valid(v.buf) then vim.api.nvim_buf_delete(v.buf, { force = true }) end
  end
  assert(ok, err)
end)

channel("two unloads before the scheduled restore keep the original draft", function(h)
  local v = h.v
  v:append_prompt_text("unsent")
  vim.cmd("enew")
  vim.api.nvim_buf_delete(v.buf, { unload = true, force = true })
  -- Deliver a duplicate unload notification while the first restore is still pending.
  vim.api.nvim_exec_autocmds("BufUnload", { buffer = v.buf, group = "HuddleView_" .. v.buf })
  vim.fn.bufload(v.buf)
  vim.api.nvim_buf_delete(v.buf, { unload = true, force = true })
  wait(function() return not v._unloaded_prompt end, 1000, "buffer restored")
  assert(vim.api.nvim_buf_is_loaded(v.buf) and v:get_prompt_text() == "unsent")
end)

channel("destroying a view detaches its transcript guard on the next buffer edit", function(h)
  local v = h.v
  v:destroy()
  assert(not views.get(v.buf))
  vim.bo[v.buf].modifiable = true
  vim.api.nvim_buf_set_lines(v.buf, 0, -1, false, { "other content" })
  assert(not v._restore_pending and t.buf_text(v.buf) == "other content")
end)
