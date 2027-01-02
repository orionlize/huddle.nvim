---What chats, channels, their windows, and their drawing do in less common situations.
local t = require("helpers")
local bc = require("huddle")
local bot_commands = require("huddle.bot_commands")
local commands = require("huddle.commands")
local completion = require("huddle.completion")
local config = require("huddle.config")
local permission = require("huddle.permission")
local render = require("huddle.render")
local util = require("huddle.util")
local view_mod = require("huddle.view")
local windows = require("huddle.windows")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_stubs = t.with_stubs
local with_group = t.with_group
local buf_text = t.buf_text

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

local function drain()
  local done = false
  vim.schedule(function() done = true end)
  wait_for(function() return done end, 1000, "scheduled callbacks")
end

---Run fn(v, notes) with a chat that is ready, and what is told.
local function with_chat(provider, fn)
  vim.cmd("silent! only")
  local v = bc.open({ provider = provider, cwd = t.root })
  wait_for(function() return v.session.state == "idle" end, 5000, "ready")
  local notes = {}
  local ok, err = pcall(with_stubs, util, { notify = function(m) notes[#notes + 1] = m end }, function() fn(v, notes) end)
  pcall(vim.api.nvim_buf_delete, v.buf, { force = true })
  assert_true(ok, tostring(err))
end

local function labels(run)
  local out
  with_stubs(vim.ui, { select = function(items, opts, cb)
    out = vim.tbl_map(opts.format_item or tostring, items)
    cb(nil)
  end }, function()
    run()
    drain()
  end)
  return assert(out, "a menu opens")
end

run_test("open: a provider that cannot start leaves the chat as it is, and ends the client that was kept for it", function()
  with_chat("mock_codex", function(v, notes)
    local session, name = v.session, vim.api.nvim_buf_get_name(v.buf)
    local discarded = 0
    local function warm() return { discard = function() discarded = discarded + 1 end } end
    with_stubs(config.options.providers, { broken = { adapter = "codex", cmd = { "huddle-no-such-cli" } } }, function()
      for _, buf in ipairs({ v.buf, false }) do
        for provider, why in pairs({ nobody = "unknown provider: nobody", broken = "huddle-no-such-cli" }) do
          eq(bc.open({ provider = provider, buf = buf or nil, warm_client = warm() }), nil, provider)
          has(notes[#notes], why)
        end
      end
    end)
    eq(discarded, 4, "clients")
    assert_true(v.session == session and session:is_started() and vim.api.nvim_buf_get_name(v.buf) == name, "the chat goes on")

    -- Another provider takes over the buffer, under a name of its own.
    eq(bc.open({ provider = "mock_claude", buf = v.buf, cwd = t.root }), v)
    assert_true(v.session ~= session and v.session.provider_name == "mock_claude", "a new session")
    has(vim.api.nvim_buf_get_name(v.buf), "huddle://mock_claude/")
    wait_for(function() return v.session.state == "idle" end, 5000, "claude is ready")
  end)
end)

run_test("chat: what cannot be sent again or changed now is refused, and the prompt is kept", function()
  with_chat("mock_codex", function(v, notes)
    local finish
    v.session.driver.send_prompt = function(_, _, cb) finish = cb end
    local function refused(text, why)
      v:_set_prompt(text)
      v:submit()
      has(notes[#notes], why)
      eq(v:get_prompt_text(), text, "prompt")
    end
    refused("/retry now", "/retry takes no arguments")
    v:_set_prompt("")
    v.session:send_prompt("go")
    refused("/retry", "the turn is still running")
    finish({ message = "boom" }, nil)

    -- The CLI is gone, and its provider is not configured any more.
    v.session:stop()
    local session, cfg = v.session, config.options.providers.mock_codex
    config.options.providers.mock_codex = nil
    local ok, err = pcall(refused, "keep me", "could not start mock_codex")
    config.options.providers.mock_codex = cfg
    assert_true(ok, tostring(err))
    eq(v.session, session, "session")
  end)
end)

run_test("chat: a broken separator or a deleted prompt line comes back with the draft", function()
  with_chat("mock_codex", function(v)
    v.session.blocks = { { id = "a", kind = "assistant", text = "an answer" } }
    v:_set_prompt("my draft\nsecond line")
    v:render_now()
    local function intact(what)
      wait_for(function() return not v._restore_pending end, 1000, what)
      local lines, sep = vim.api.nvim_buf_get_lines(v.buf, 0, -1, false), v:_get_sep_row()
      eq({ lines[sep + 1], lines[sep + 2] }, { render.SEPARATOR, render.PROMPT_HEADER }, what)
      eq(#vim.tbl_filter(function(l) return l == render.SEPARATOR end, lines), 1, what .. ": separators")
      eq(v:get_prompt_text(), "my draft\nsecond line", what)
      has(buf_text(v.buf), "an answer")
    end
    for _, offset in ipairs({ 0, 1 }) do
      vim.bo[v.buf].modifiable = true
      local row = v:_get_sep_row() + offset
      vim.api.nvim_buf_set_lines(v.buf, row, row + 1, false, { "typed over" })
      intact("line " .. offset)
      vim.bo[v.buf].modifiable = true
      row = v:_get_sep_row() + offset
      vim.api.nvim_buf_set_lines(v.buf, row, row + 1, false, {})
      intact("deleted line " .. offset)
    end
    -- Drawn before the guard has run.
    for _, offset in ipairs({ 0, 1 }) do
      v:_with_modifiable(function()
        local row = v:_get_sep_row() + offset
        vim.api.nvim_buf_set_lines(v.buf, row, row + 1, false, { "typed over" })
      end)
      v:render_now()
      local lines = vim.api.nvim_buf_get_lines(v.buf, 0, -1, false)
      assert_true(vim.tbl_contains(lines, render.SEPARATOR) and vim.tbl_contains(lines, render.PROMPT_HEADER), buf_text(v.buf))
      has(v:get_prompt_text(), "my draft\nsecond line")
      v:_set_prompt("my draft\nsecond line")
    end
  end)
end)

run_test("quote: lines of a permission request say what it is for", function()
  with_chat("mock_codex", function(v)
    with_stubs(config.options, { auto_prompt_permissions = false }, function()
      v.session:_on_event({ type = "permission", tool_call = { title = "Bash: make all", rawInput = { command = "make all" } }, options = {}, respond = function() end })
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search('"command"', "cW") > 0, buf_text(v.buf))
      with_stubs(vim.ui, { input = function(_, cb) cb("is this safe?") end }, function() press("V<localleader>q") end)
      eq(v:get_prompt_text(), 'About Bash: make all:\n>   "command": "make all"\n\nis this safe?')
      v.session:resolve_permission(v.session.pending_permissions[1], nil)
    end)
  end)
end)

run_test("config options: those that the CLI lists are set by their id, and a model without modes comes first", function()
  with_chat("mock_codex", function(v)
    local sent = {}
    v.session.driver.set_config_option = function(_, id, value, cb) table.insert(sent, { id, value }) cb() end
    v.session.modes = nil
    v.session.models = { currentModelId = "m", availableModels = { { modelId = "m" } } }
    v.session.config_options = { { id = "style", name = "Style", type = "select", currentValue = "short", options = { { value = "short", name = "Short" }, { value = "long", name = "Long" } } } }
    eq(labels(function() v:select_config() end), { "Model = m", "Style = short" })
    with_stubs(vim.ui, { select = function(items, _, cb) cb(items[#items]) end }, function() v:select_config() end)
    eq(sent, { { "style", "long" } })
  end)
end)

run_test("config options: provider categories take precedence over legacy lists and accept values or labels", function()
  with_chat("mock_codex", function(v)
    local function option(id, category, value, name)
      return { id = id, category = category, type = "select", options = { { value = value, name = name } } }
    end
    local mode = option("approval", "mode", "safe", "Read Only")
    local model = option("engine", "model", "m-high", "High")
    v.session.config_options = { mode, model }
    v.session.modes = { availableModes = { { id = "legacy" } } }
    v.session.models = { availableModels = { { modelId = "legacy" } } }
    eq(v:_build_config_options(), { mode, model }, "no duplicates")
    local sent = {}
    v.select_config = function() error("a valid choice should not open a picker") end
    v.session.apply_config_option = function(_, id, value) sent[#sent + 1] = { id, value } end
    for _, cmd in ipairs({ "/mode SAFE", "/permissions Read Only", "/models M-high", "/effort high" }) do
      assert_true(v:_handle_slash_command(cmd), cmd)
    end
    eq(sent, { { "approval", "safe" }, { "approval", "safe" }, { "engine", "m-high" }, { "engine", "m-high" } })
  end)
end)

run_test("current chat: auto prompts run once and ignore requests resolved before the callback", function()
  with_chat("mock_codex", function(v)
    local count = 0
    with_stubs(config.options, { auto_prompt_permissions = true }, function()
      with_stubs(permission, { respond = function() count = count + 1 end }, function()
        local request = { perm_state = "pending" }
        v.session.pending_permissions = { request }
        v:_maybe_auto_prompt()
        v:_maybe_auto_prompt()
        drain()
        eq(count, 1, "one picker")
        local next_request = { perm_state = "pending" }
        v.session.pending_permissions = { next_request }
        v:_maybe_auto_prompt()
        next_request.perm_state = "cancelled"
        drain()
        v.session.pending_permissions = {}
        eq(count, 1, "already answered")
      end)
    end)
  end)
end)

run_test("current chat: turn notifications skip visible and cancelled turns", function()
  with_chat("mock_codex", function(v, notes)
    with_stubs(config.options, { notify_turn_end = true }, function()
      v.session.last_outcome = "done"
      v:_notify_turn_end()
      eq(#notes, 0, "visible")
      vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))
      v.session.last_outcome = "cancelled"
      v:_notify_turn_end()
      eq(#notes, 0, "cancelled")
      assert_true(not v._unseen, "not marked unseen")
      v.session.last_outcome = "failed"
      v:_notify_turn_end()
      eq(#notes, 1)
      has(notes[1], "failed, :Huddle next")
      assert_true(v._unseen)
      vim.api.nvim_set_current_buf(v.buf)
    end)
  end)
end)

run_test("current chat: selecting an explicit provider gives no warning about the default", function()
  local notes, view = {}, nil
  with_stubs(util, { notify = function(msg) notes[#notes + 1] = msg end }, function()
    with_stubs(config, { selected_providers = function() return { "mock_codex", "mock_claude" } end }, function()
      view = bc.open({ provider = "mock_claude", cwd = t.root })
    end)
  end)
  vim.api.nvim_buf_delete(view.buf, { force = true })
  eq(notes, {})
end)

run_test("current chat: without a last one, any chat but a log counts", function()
  with_chat("mock_codex", function(v)
    local other = bc.open({ provider = "mock_claude", cwd = t.root })
    vim.api.nvim_buf_delete(other.buf, { force = true })
    vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))
    local found = view_mod.current_or_last()
    assert_true(found and not found._log_of and vim.api.nvim_buf_is_valid(found.buf), "a chat")
    assert_true(view_mod.find_running("mock_codex") ~= nil and view_mod.find_running("nobody") == nil, "by provider")
    assert_true(view_mod.find_running("mock_claude", v.buf) ~= v, "a preferred buffer with a different provider")
    assert_true(view_mod.find_running("mock_codex", v.buf) == v, "the preferred one")
  end)
end)

run_test("channels: another tab page or a focus that hides an answer is where next goes", function()
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b two")
    h.wait_prompt("b", 1)
    h.v:set_focus("a")
    local win = vim.api.nvim_get_current_win()
    vim.cmd("vsplit | enew")
    local side = vim.api.nvim_get_current_win()
    h.done("b", "HIDDEN ANSWER")
    eq(h.v:unread_count(), 1, "new")
    vim.cmd("Huddle next")
    eq(vim.api.nvim_get_current_win(), win, "the window of the channel")
    has(buf_text(h.v.buf), "HIDDEN ANSWER")
    eq({ h.v._focus == nil, h.v:unread_count() }, { true, 0 }, "seen")

    -- It can also be told from the state of the channel that an agent waits for the user.
    with_stubs(config.options, { auto_prompt_permissions = false }, function()
      h.member("a"):_on_event({ type = "permission", tool_call = { title = "x" }, options = {}, respond = function() end })
      eq(h.v:channel_state().status, "needs your answer, 1 running")
      assert_true(h.v:channel_state().asks, "asks")
      h.g:resolve_permission(h.g.pending_permissions[1], nil)
    end)
    eq(h.v:channel_state().status, "1 running")
    vim.api.nvim_win_close(side, true)
    h.done("a", "ONE")
  end)
end)

run_test("permission requests in the log of an agent are shown there", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    local log = h.v._logs[h.member("a")]
    vim.api.nvim_win_set_buf(0, log.buf)
    local shown, answer = 0, nil
    h.notes = {}
    with_stubs(vim.ui, { select = function(items, _, cb) shown = shown + 1 cb(items[1]) end }, function()
      h.member("a"):_on_event({ type = "permission", tool_call = { title = "Bash: make" }, options = { { optionId = "y", name = "Yes", kind = "allow_once" } }, respond = function(o) answer = o.optionId end })
      drain()
    end)
    eq({ shown, answer, h.notes }, { 1, "y", {} }, "asked once, and no hint to go elsewhere")
    h.done("a", "ONE")
  end)
end)

run_test("archive: every window of the channel shows the main one, and the cursor stays in its window", function()
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    local v = bc.open_channel({ cwd = h.cwd, channel = "old" })
    v:append_prompt_text("just a note")
    v:submit()
    vim.cmd("vsplit")
    vim.cmd("split")
    local wins, cur = vim.fn.win_findbuf(v.buf), vim.api.nvim_get_current_win()
    eq(#wins, 3)
    v:append_prompt_text("/archive")
    v:submit()
    wait_for(function() return not vim.api.nvim_buf_is_valid(v.buf) end, 1000, "archived")
    for _, win in ipairs(wins) do
      assert_true(vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == h.v.buf, "main is shown")
    end
    eq(vim.api.nvim_get_current_win(), cur, "window")
    vim.cmd("silent! only")
  end)
end)

run_test("menus of /recall, /pin, and /unpin name the messages, and a dismissed one changes nothing", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("first note")
    h.say("second note")
    local function pinned() return #h.g:pinnable(true) end
    for command, count in pairs({ ["/recall"] = 2, ["/pin"] = 2 }) do
      local shown = labels(function() h.say(command) end)
      eq(#shown, count, command)
      has(table.concat(shown, "\n"), "first note")
      eq({ #h.g:recallable(), pinned() }, { 2, 0 }, command)
    end
    with_stubs(vim.ui, { select = function(items, opts, cb)
      cb(vim.iter(items):find(function(i) return opts.format_item(i):find("second note", 1, true) end))
    end }, function()
      h.say("/pin")
      drain()
      eq(pinned(), 1, "pinned")
      h.say("/recall")
      drain()
    end)
    h.lacks("second note")
    h.has("first note")
    eq(pinned(), 0, "a recalled message is not pinned")
  end)
end)

run_test("search: a result in a workflow or one that is gone", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    with_stubs(config.options, { default_provider = "mock_claude", commands = {}, workflows = { one = { steps = { { agent = "solo", prompt = "{goal}" } } } } }, function()
      h.say("/one find the needle")
      h.wait_prompt("solo", 1)
      h.done("solo", "FOUND")
      h.say("later note")
      h.v:focus_prompt(false)
      h.v:goto_message(h.g.messages[1])
      local row = vim.api.nvim_win_get_cursor(0)[1]
      has(table.concat(vim.api.nvim_buf_get_lines(0, row - 1, row + 2, false), "\n"), "find the needle")
      h.notes = {}
      h.v:goto_message({ text = "never said", time = 1 })
      h.noted("this message is not in the channel any more")
      eq(vim.api.nvim_win_get_cursor(0)[1], row, "the cursor stays")
    end)
  end)
end)

run_test("task panel: refresh keeps the cursor on the same task and detail line", function()
  with_group(function(h)
    h.say("/add mock_claude:a first")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b second")
    h.wait_prompt("b", 1)
    h.say("/tasks")
    wait_for(function() return h.v._tasks_panel end, 1000, "task panel")
    local panel = h.v._tasks_panel
    vim.api.nvim_win_set_cursor(panel.win, { 2, 0 })
    panel.refresh()
    eq(vim.api.nvim_win_get_cursor(panel.win)[1], 2)
    vim.api.nvim_win_set_cursor(panel.win, { 4, 0 })
    h.done("a", "done")
    panel.refresh()
    eq(vim.api.nvim_win_get_cursor(panel.win)[1], 2)
    eq(panel.list[1].name, "b")
    press("q")
  end)
end)

run_test("task panel: closes with its channel, opens logs, and tells how a worker is started", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    local function open()
      h.say("/tasks")
      wait_for(function() return h.v._tasks_panel end, 1000, "panel")
    end
    open()
    press("l")
    eq(h.v._tasks_panel, nil, "closed")
    eq(vim.api.nvim_get_current_buf(), h.v._logs[h.member("a")].buf, "the log")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.done("a", "ONE")

    h.say("/add mock_codex:idle")
    for kind, hint in pairs({ is_lead = "give it a goal with /delegate @mock_codex", is_worker = "start a new goal with /delegate" }) do
      with_stubs(h.g, { [kind] = function(_, name) return name == "idle" end }, function()
        open()
        vim.fn.search("mock_codex", "cw")
        h.notes = {}
        press("<CR>")
        h.noted("idle has no answer yet; " .. hint)
        press("q")
      end)
    end
    open()
    local win = h.v._tasks_panel.win
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    assert_true(not vim.api.nvim_win_is_valid(win), "no panel without its channel")
  end)
end)

run_test("channel panel and sidebar: cancelling or entering whitespace never opens a channel", function()
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    local sidebar = require("huddle.channel_sidebar")
    local panel = require("huddle.channel_panel")
    local opened = 0
    with_stubs(view_mod, { open_channel = function() opened = opened + 1 end }, function()
      for _, input in ipairs({ false, "  " }) do
        with_stubs(vim.ui, { input = function(_, cb) cb(input or nil) end }, function()
          panel.open(h.cwd)
          press("n")
          eq(panel.current, nil)
          sidebar.open(h.cwd)
          press("n")
          eq(vim.api.nvim_get_current_win(), sidebar.current.win)
          sidebar.current.close()
        end)
      end
    end)
    eq(opened, 0, "no new channel")
    eq(vim.api.nvim_get_current_buf(), h.v.buf, "original channel")
  end)
end)

run_test("channel panel: of another directory replaces the one that is open; new and m in the sidebar and A", function()
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    local panel = require("huddle.channel_panel")
    panel.open(h.cwd)
    local first = panel.current.win
    panel.open(h.cwd)
    eq(panel.current.win, first, "the same one")
    local other = vim.fn.tempname()
    vim.fn.mkdir(other, "p")
    local channels = view_mod.channels(other)
    eq(#channels, 1)
    eq(channels[1].open, false, "main of a different directory")
    panel.open(other)
    assert_true(panel.current.win ~= first and not vim.api.nvim_win_is_valid(first) and panel.current.cwd == other, "one panel")
    press("q")
    vim.fn.delete(other, "rf")

    -- Channels in the archive can be opened from the sidebar.
    local v = bc.open_channel({ cwd = h.cwd, channel = "old" })
    v:append_prompt_text("just a note")
    v:submit()
    v:archive()
    local sidebar = require("huddle.channel_sidebar")
    sidebar.open(h.cwd)
    with_stubs(vim.ui, { select = function(items, opts, cb)
      has(opts.format_item(items[1]), "#old")
      cb(items[1])
    end }, function() press("A") end)
    wait_for(function() return view_mod.find_channel(h.cwd, "old") end, 1000, "restored")
    eq(vim.api.nvim_get_current_buf(), view_mod.find_channel(h.cwd, "old").buf, "shown")
    sidebar.current.refresh()
    eq(vim.api.nvim_win_get_cursor(sidebar.current.win)[1], 1, "still on main after old reappears")
    vim.api.nvim_buf_delete(view_mod.find_channel(h.cwd, "old").buf, { force = true })
    sidebar.current.close()
  end)
end)

run_test("channel panel: says if a closed channel could not be marked as read", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    vim.cmd("enew")
    h.done("a", "ONE")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    view_mod.select_channel(h.cwd)
    h.notes = {}
    with_stubs(require("huddle.channel_meta"), { update = function() return false end }, function() press("m") end)
    h.noted("could not mark #main as read")
    eq(require("huddle.channel_panel").current.list[1].unread, 1, "still new")
    press("q")
  end)
end)

run_test("windows: from a floating window next to windows that keep their buffer, a new one is made", function()
  vim.cmd("silent! only")
  local base = vim.api.nvim_get_current_win()
  vim.wo[base].winfixbuf = true
  local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, { relative = "editor", row = 1, col = 1, width = 10, height = 2 })
  local ok, err = pcall(function()
    local win = windows.main_win()
    assert_true(win ~= base and win ~= float and vim.api.nvim_win_get_config(win).relative == "", "a window of its own")
    assert_true(not vim.wo[win].winfixbuf, "that can show something else")
    eq(vim.api.nvim_get_current_win(), float, "the cursor stays")
    vim.api.nvim_win_close(win, true)
  end)
  vim.api.nvim_win_close(float, true)
  vim.wo[base].winfixbuf = false
  assert_true(ok, tostring(err))
end)

run_test("bot commands: what an agent or a prompt does not allow is refused before anything is sent", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    with_stubs(config.options, { default_provider = "mock_claude", workflows = {}, commands = {
      go = { agent = "dev", provider = "mock_codex", prompt = "{input}" },
      free = { agent = "dev", prompt = "{input}" },
      empty = { agent = "dev", options = { { name = "a" } }, prompt = "{a}" },
      set = { agent = "tuned", provider = "mock_claude", role = "developer", model = "opus", effort = "HIGH", prompt = "DO {input}" },
    } }, function()
      local function refused(text, why)
        h.notes = {}
        h.say(text)
        h.noted(why)
        eq(h.v:get_prompt_text(), text, "prompt")
        eq({ #h.g.messages, vim.tbl_count(h.prompts) }, { 0, 0 }, text)
      end
      refused("/empty", "/empty produced an empty prompt")
      refused("/free @dev:new start over", ":new is no longer supported")
      refused("/free look\n/add mock_codex:x y", "/free targets only dev")
      with_stubs(config.options.providers, { mock_codex = { adapter = "codex", cmd = { "huddle-no-such-cli" } } }, function()
        refused("/go now", "huddle-no-such-cli")
      end)

      h.say("/set it up")
      has(h.wait_prompt("tuned", 1), "DO it up")
      local options = h.g.topics.tuned.options
      eq({ options.role, options.model, options.effort }, { "developer", "opus", "high" }, "options of the new agent")
      h.done("tuned", "OK")

      h.say("/add mock_codex:dev")
      local codex = config.options.providers.mock_codex
      config.options.providers.mock_codex = nil
      local ok, err = bot_commands.invoke(h.v, "free", "now", vim.schedule)
      config.options.providers.mock_codex = codex
      eq({ ok, err }, { false, "cannot call dev: its provider mock_codex is not configured" })
    end)
  end)
end)

run_test(":Huddle skill takes a scope, force, and providers, and refuses others", function()
  local skills, calls, notes = require("huddle.skills"), {}, {}
  local function record(name) return function(opts) table.insert(calls, { name, opts.scope, opts.force, opts.adapters }) return {} end end
  with_stubs(util, { notify = function(m) notes[#notes + 1] = m end }, function()
    with_stubs(skills, { install = record("install"), uninstall = record("uninstall"), status = record("status") }, function()
      vim.cmd("Huddle skill install project user force claude")
      vim.cmd("Huddle skill uninstall --project --user agy codex")
      vim.cmd("Huddle skill status --project")
      eq(calls, { { "install", "user", true, { "claude" } }, { "uninstall", "user", nil, { "agy", "codex" } }, { "status", "project" } })
      vim.cmd("Huddle skill uninstall force")
      vim.cmd("Huddle skill install nobody")
      eq(#calls, 3, "nothing is done")
      assert_true(notes[#notes]:find("nobody", 1, true) and notes[#notes - 1]:find("force", 1, true), vim.inspect(notes))
      with_stubs(skills, { install = function() return nil, "no bundled skills found" end }, function() vim.cmd("Huddle skill install") end)
      eq(notes[#notes], "no bundled skills found")
      local shown = labels(function() vim.cmd("Huddle skill") end)
      eq(#shown, 5, "menu")
      has(shown[2], "current project")
      eq(#calls, 3, "dismissed")
    end)
  end)
  eq(vim.fn.getcompletion("Huddle skill bogus ", "cmdline"), {}, "completion after an unknown action")
end)

run_test("resume: a slow list shows for how long it is loading", function()
  local now, text, tick = 0, nil, nil
  local hrtime, new_timer = vim.uv.hrtime(), vim.uv.new_timer
  with_stubs(view_mod, { find_running = function() end }, function()
    with_stubs(require("huddle.drivers"), { get = function() return { list_sessions = function() end } end }, function()
      with_stubs(vim.api, { nvim_list_uis = function() return { {} } end }, function()
        with_stubs(vim.uv, {
          hrtime = function() return hrtime + now end,
          new_timer = function()
            -- Only the first one is that of the indicator.
            if tick then return new_timer() end
            return { start = function(_, _, _, fn) tick = fn end, stop = function() end, close = function() end }
          end,
        }, function()
          local function frame()
            tick()
            drain()
            for _, win in ipairs(vim.api.nvim_list_wins()) do
              if vim.api.nvim_win_get_config(win).relative == "editor" then text = buf_text(vim.api.nvim_win_get_buf(win)) end
            end
          end
          bc.resume("mock_agy")
          frame()
          assert_true(text:find("Loading mock_agy sessions... ", 1, true) and not text:find("s)", 1, true), text)
          now = 2.5e9
          frame()
          has(text, "Loading mock_agy sessions... (2.5s)")
          with_stubs(view_mod, { open = function() end }, function() commands.resume("mock_agy", "some-id") end)
        end)
      end)
    end)
  end)
end)

run_test("completion: options of a bot command that are given are not offered again, nor anything after the input starts", function()
  with_group(function(h)
    with_stubs(config.options, { workflows = {}, commands = { go = { agent = "dev", options = { { name = "mode", choices = { "fast", { "deep", "Takes long" } } }, { name = "tag", description = "A label" } }, prompt = "x" } } }, function()
      local function offered(line)
        local out
        completion.get_completions(h.g, line, 0, #line, function(r) out = r.items end)
        return vim.tbl_map(function(i) return i.textEdit and i.textEdit.newText or i.label end, out or {})
      end
      eq(offered("/go "), { "mode:", "tag:" })
      eq(offered("/go mode:fast "), { "tag:" })
      eq(offered("/go mode：fast t"), { "tag:" })
      eq(offered("/go mode:"), { "fast ", "deep " })
      eq(offered("/go mode:fast mode:"), {}, "given already")
      eq(offered("/go tag:"), {}, "no choices")
      eq(offered("/go look mode"), {}, "in the input")
      eq(offered("/go mode:fast tag:x "), {}, "all are given")
    end)
  end)
end)

run_test("completion: models and efforts come from a session that runs, and failed lists are asked for again", function()
  -- Model choices are cached by provider across channels. Keep this fake list private.
  local completion = dofile(t.root .. "/lua/huddle/completion/init.lua")
  with_group(function(h)
    local function offered(line)
      local out
      completion.get_completions(h.g, line, 0, #line, function(r) out = r.items end)
      return out and vim.tbl_map(function(i) return i.label end, out)
    end
    local drivers = require("huddle.drivers")
    local asked, answer = 0, nil
    with_stubs(drivers, { get = function() return { list_model_choices = function(_, _, cb) asked, answer = asked + 1, cb end } end }, function()
      local one, two
      completion.get_completions(h.g, "/add mock_codex:x model:", 0, 24, function(r) one = r.items end)
      completion.get_completions(h.g, "/add mock_codex:x model:", 0, 24, function(r) two = r.items end)
      eq(asked, 1, "asked once for both")
      answer({ message = "offline" }, nil)
      eq({ one, two }, { {}, {} }, "nothing to offer")
      eq(offered("/add mock_codex:x model:"), nil, "asked again")
      eq(asked, 2, "asked")
      answer(nil, { { value = "m1", name = "One", efforts = { "low" } } })
      eq(offered("/add mock_codex:x model:"), { "m1" }, "kept now")
      eq(asked, 2, "asked")
    end)
    eq(offered("/add mock_codex:x model:a model:"), {}, "given already")
    eq(offered("/add mock_codex:x,mock_claude:y model:"), {}, "not one provider")

    h.say("/add mock_codex:x go")
    h.wait_prompt("x", 1)
    h.member("x").driver.model_choices = function() return { { value = "live", name = "Live" } } end
    eq(offered("/add mock_codex:y model:"), { "live" })
    h.done("x", "OK")

    assert_true(vim.tbl_contains(offered("/add mock_claude:c effort:"), "high"), "known efforts")
    h.say("/add mock_claude:c go")
    h.wait_prompt("c", 1)
    h.member("c").config_options = { { id = "effort", category = "thought_level", options = { { value = "tiny" }, { value = "huge" } } } }
    eq(offered("/add mock_claude:d effort:"), { "tiny", "huge" })
    h.done("c", "OK")
  end)
end)

run_test("completion: $skills of codex come from files until the CLI has listed them", function()
  local cwd = vim.fn.tempname()
  vim.fn.mkdir(cwd .. "/.agents/skills/huddle-local", "p")
  vim.fn.writefile({ "---", "name: huddle-local", "description: Local one", "---" }, cwd .. "/.agents/skills/huddle-local/SKILL.md")
  local function offered(session)
    local out, more
    completion.get_completions(vim.tbl_extend("force", { adapter = "codex", cwd = cwd }, session), "use $huddle-", 0, 12, function(r)
      out, more = vim.tbl_map(function(i) return i.label end, r.items), r.is_incomplete_forward
    end)
    return vim.tbl_contains(out, "$huddle-local"), vim.tbl_contains(out, "$huddle-rpc"), more
  end
  eq({ offered({ state = "starting" }) }, { true, false, true })
  eq({ offered({ state = "idle", skills_loaded = true, skills = { { name = "huddle-rpc" }, { name = "huddle-off", enabled = false } } }) }, { false, true, false })
  completion.invalidate_cache(cwd)
  vim.fn.delete(cwd, "rf")
end)

run_test("questions: menus show descriptions and what is selected, and an empty question is cancelled", function()
  local menus, picks, result, calls = {}, nil, nil, 0
  local function ask(blk, with)
    menus, picks, result = {}, with, nil
    blk.is_question = true
    permission.respond({ pending_permissions = { blk }, resolve_permission = function(_, _, o) calls, result = calls + 1, o end }, "select")
  end
  with_stubs(vim.ui, { select = function(items, opts, cb)
    table.insert(menus, { opts.prompt, vim.tbl_map(opts.format_item, items) })
    cb(items[table.remove(picks, 1)])
  end, input = function(_, cb) cb("mine") end }, function()
    local options = { { label = "A", description = "First" }, { name = "B" }, { label = "No", value = false } }
    ask({ questions = { { id = "q", question = "Which?", options = options } } }, { 2 })
    eq(menus, { { "Which?", { "A — First", "B", "No" } } })
    eq(result.answers, { q = "B" }, "the name is the value")
    ask({ questions = { { id = "q", question = "Which?", options = options } } }, { 3 })
    eq(result.answers, { q = false }, "a value that is false")

    ask({ questions = { { id = "q", question = "Some?", is_multi_select = true, is_other = true, options = { options[1], options[2] } } } }, { 1, 3, 4 })
    eq(menus, {
      { "Some? (selected: 0)", { "[ ] A — First", "[ ] B", "+ Other (custom input)", "✓ Done (0 selected)" } },
      { "Some? (selected: 1)", { "[x] A — First", "[ ] B", "+ Other (custom input)", "✓ Done (1 selected)" } },
      { "Some? (selected: 2)", { "[x] A — First", "[ ] B", "+ Other (custom input)", "✓ Done (2 selected)" } },
    })
    eq(result.answers, { q = { "A", "mine" } })
    local before = calls
    ask({ questions = {} }, {})
    eq({ calls, result, #menus }, { before + 1, nil, 0 }, "cancelled")
  end)
  local prompt
  with_stubs(vim.ui, { select = function(_, opts) prompt = opts.prompt end }, function()
    permission.respond({ pending_permissions = { { options = { { optionId = "y" } }, tool_call = { title = ("字"):rep(200) } } } }, "select")
  end)
  eq(prompt, "Permission: " .. ("字"):rep(120) .. "...", "a long title")
end)

---What is drawn for blocks: the text, the highlighted parts as "group:text", and the rest.
local function draw(blocks, session, opts)
  session = vim.tbl_extend("force", { provider_name = "mock_claude", state = "idle", blocks = blocks }, session or {})
  local lines, hls, _, targets = render.build_transcript(session, opts)
  local marked = {}
  for _, hl in ipairs(hls) do
    marked[#marked + 1] = hl.hl_group .. ":" .. (lines[hl.row + 1] or ""):sub(hl.col_start + 1, hl.col_end)
  end
  return table.concat(lines, "\n"), marked, targets, lines
end

run_test("render: collapsed tools count only actual output and use old and new text for an empty diff", function()
  local tool = { id = "t", kind = "tool_call", title = "Patch", status = "completed" }
  local function header()
    return draw({ tool }):match("▸ [^\n]+")
  end
  eq(header(), "▸ [completed] Patch")
  tool.raw_output = ""
  eq(header(), "▸ [completed] Patch")
  tool.content = { { type = "diff", diff = "", oldText = "old", newText = "new\nextra" } }
  eq(header(), "▸ [completed] Patch (3 lines)")
  tool.raw_output = "one\ntwo"
  eq(header(), "▸ [completed] Patch (5 lines)")
  tool.exit_code = 0
  eq(header(), "▸ [completed] Patch (5 lines)")
  tool.exit_code = 1
  eq(header(), "▸ [completed] Patch (exit 1, 5 lines)")
end)

run_test("render: tool input is a fallback, and absent fields add no output sections", function()
  local tool = { id = "t", kind = "tool_call", title = "Patch", expanded = true }
  local function output()
    return draw({ tool }), table.concat(render.build_tool_full_output(tool), "\n")
  end
  local text, full = output()
  assert_true(not text:find("input:") and not text:find("output:") and not full:find("## Output"), text .. full)
  tool.raw_input = "INPUT"
  has(output(), "INPUT")
  tool.content = { { type = "diff", diff = "", oldText = "old", newText = "new" } }
  text, full = output()
  has(text, "-old\n+new")
  assert_true(not text:find("INPUT"), text)
  has(full, "INPUT")
  has(full, "-old\n+new")
end)

run_test("render: user bubble margins follow edits and window resizing", function()
  local block = { id = "u", kind = "user", text = "short" }
  local function margin(width)
    local _, _, ranges, _, _, layout = render.build_transcript({ provider_name = "mock_codex", state = "idle", blocks = { block } }, { width = width })
    return layout.margins[ranges[1].end_row]
  end
  with_stubs(config.options, { user_align = "right" }, function()
    local first = margin(100)
    block.text = "ten letters"
    eq(margin(100), first - 6)
    eq(margin(120), first + 14)
  end)
end)

run_test("render: permission steps wait without a spinner, running steps animate", function()
  local step = { id = "step_a", kind = "step", active = true, status = "permission", agent = "a", text = "waiting" }
  local _, _, targets = draw({ step }, { turn_of = {} })
  eq(targets, {})
  step.status = "running"
  _, _, targets = draw({ step }, { turn_of = {} })
  eq(#targets, 1)
end)

run_test("render: recalled messages hide their recipients, pins and text", function()
  local block = { id = "u", kind = "user", text = "private", to = { "reader" }, pinned = true }
  local function show()
    local lines, _, _, _, decor, layout = render.build_transcript({ provider_name = "mock_codex", state = "idle", blocks = { block } })
    return table.concat(lines, "\n") .. vim.inspect({ decor, layout.titles })
  end
  local before = show()
  for _, word in ipairs({ "private", "reader", "pinned" }) do has(before, word) end
  block.recalled = true
  local after = show()
  for _, word in ipairs({ "private", "reader", "pinned" }) do assert_true(not after:find(word, 1, true), after) end
  has(after, "recalled")
end)

run_test("goal cards: distinguish a blocked or unconfirmed answer from a successful one", function()
  local cards = require("huddle.goal_cards")
  local root = { msg = { uid = "root", delegation = { id = "g", lead = "lead", kind = "root", round = 0 } }, block = { id = "u" } }
  for answer, suffix in pairs({
    ["Finished"] = " ✓",
    ["Blocked: missing files"] = " · Blocked",
    ["Plan\n\nBlocked: missing files"] = " · Blocked",
    ["Plan\n\nNot handed out: no worker."] = " · Not confirmed",
    ["The goal is not confirmed: no verdict."] = " · Not confirmed",
  }) do
    local task = { msg = root.msg, output = answer, state = "over", outcome = "done" }
    local goal = cards.build({ root }, { root.block, { id = "a" } }, { a = task }, {}, {}).u.goal
    assert_true(vim.endswith(goal.title.text, suffix), goal.title.text)
    eq(goal.title.level, suffix ~= " ✓" and "error" or nil)
  end
end)

run_test("goal cards: failed, paused and cancelled assignments explain the problem without counting as completed", function()
  local function item(id, kind, round)
    local mark = { id = "g", lead = "lead", kind = kind, round = round }
    return { msg = { uid = id, delegation = mark, to = { id }, text = "work" }, block = { id = id } }
  end
  local root, worker, other = item("root", "root", 0), item("worker", "assign", 1), item("other", "assign", 1)
  local current = { msg = other.msg, state = "running" }
  local blocks = { root.block, worker.block, { id = "a" }, other.block, { id = "b" } }
  for _, status in ipairs({ "failed", "paused", "cancelled", "done" }) do
    local task = { msg = worker.msg, state = status == "paused" and "queued" or "over", outcome = status ~= "paused" and status or nil }
    local row = { status = status, text = "reason", level = status == "failed" and "error" or nil }
    local index = require("huddle.goal_cards").build({ root, worker, other }, blocks, { a = task, b = current }, {}, { [task] = row })
    local title = index.root.goal.title
    if status == "done" then
      has(title.text, "1/2 completed")
      eq(title.level, nil)
      eq(index.worker.row.text, "work")
    else
      has(title.text, "0/2 completed")
      has(title.text, "worker · reason")
      eq(title.level, "error")
      eq(index.worker.row.text, "reason")
    end
  end
end)

run_test("goal cards: an open goal shows each positive round once and omits the visible answer", function()
  local goal = { key = "goal", title = { id = "heading" }, entries = {} }
  for i, round in ipairs({ 0, 1, 1, 2, 2 }) do
    goal.entries[i] = { goal = goal, round = round, key = "entry" .. i, visible = i == 5, row = { id = "row" .. i } }
  end
  local out = {}
  require("huddle.goal_cards").append(out, goal, { goal = true }, function() error("assignment folded") end)
  eq(vim.tbl_map(function(row) return row.id end, out), { "heading", "row1", "goal_1", "row2", "row3", "goal_2", "row4" })
end)

run_test("render: text and resources of a tool, cut by characters, and its number of lines", function()
  local function tool(content, expanded)
    return { { id = "t", kind = "tool_call", tool_call_id = "t", title = "Look", status = "completed", expanded = expanded, content = content } }
  end
  local content = {
    { type = "content", content = { type = "text", text = "one\ntwo\n```" } },
    { type = "content", content = { type = "resource_link", name = "notes" } },
    { type = "content", content = { type = "resource", resource = { uri = "file:///a" } } },
    { type = "content", content = { type = "resource" } },
  }
  local text = draw(tool(content, true))
  for _, want in ipairs({ "````text\none\ntwo\n```\n````", "[resource: notes]", "[resource: file:///a]", "[resource: resource]" }) do has(text, want) end
  has(draw(tool(content, false)), "3 lines")
  with_stubs(config.options, { max_tool_output_chars = 5 }, function()
    text = draw(tool({ { type = "content", content = { type = "text", text = "abcdefghi" } } }, true))
    has(text, "abcde\n... (truncated)")
    assert_true(not text:find("abcdef", 1, true), text)
  end)
end)

run_test("render: a request names the file or command, and an open thought that goes on is animated", function()
  local function request(title)
    local _, marked = draw({ { id = "p", kind = "permission", perm_state = "pending", tool_call = { title = title }, options = {} } })
    return marked
  end
  assert_true(vim.tbl_contains(request("Read lua/a b.lua"), "HuddlePath:lua/a b.lua"), vim.inspect(request("Read lua/a b.lua")))
  assert_true(vim.tbl_contains(request("Bash: make all"), "HuddleShell:make all"), vim.inspect(request("Bash: make all")))

  local thought = { { id = "t", kind = "thought", text = "deep\nthought", expanded = true } }
  local _, _, targets, lines = draw(thought, { state = "thinking", _thinking_started_ns = 7 })
  local target = vim.iter(targets):find(function(a) return a.kind == "thought" end)
  assert_true(target and target.started_ns == 7, vim.inspect(targets))
  eq(lines[target.row + 1]:sub(target.col_start + 1, target.col_end), "Thought (2 lines)")
  eq(select(3, draw(thought)), {}, "not when it is over")
end)

run_test("render: the animation marks whole characters", function()
  local line = "é字🎉x"
  local spans = {}
  for _, mark in ipairs(render.build_animation_extmarks({ row = 0, kind = "thinking", col_start = 0, col_end = #line }, line, 3, 0)) do
    if mark.opts.end_col then spans[#spans + 1] = line:sub(mark.col + 1, mark.opts.end_col) end
  end
  eq(spans, { "é", "字", "🎉", "x" })
  eq(render.build_animation_extmarks({ row = 0, col_start = 0, col_end = 4 }, "", 1, 0), {}, "an empty line")
end)

run_test("render: messages of other days and years have a date, and a focus without messages says so", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    -- Noon of a day in the middle of the year, so that other days are in the same year.
    local noon = os.time({ year = 2026, month = 6, day = 15, hour = 12 })
    local date = os.date
    h.say("when was this")
    local function shown(time)
      h.g.messages[1].time = time
      h.g:_emit("prompt")
      h.v:render_now()
      local out = {}
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(h.v.buf, -1, 0, -1, { details = true })) do
        for _, chunk in ipairs(mark[4].virt_text or {}) do out[#out + 1] = chunk[1] end
      end
      return table.concat(out, "|")
    end
    with_stubs(os, { date = function(format, time) return date(format, time or noon) end }, function()
      local today, earlier, last_year = shown(noon - 3600), shown(noon - 3 * 86400), shown(noon - 365 * 86400)
      has(today, "11:00")
      assert_true(not today:find("06-15", 1, true), today)
      has(earlier, "06-12 12:00")
      assert_true(not earlier:find("2026", 1, true), earlier)
      has(last_year, "2025-06-15 12:00")
    end)

  end)
  -- Notes of the user are for everyone, so this channel has none.
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_codex:busy a task")
    h.wait_prompt("busy", 1)
    h.done("busy", "AN ANSWER")
    h.say("/add mock_claude:quiet")
    h.v:set_focus("quiet")
    h.lacks("AN ANSWER")
    h.has("Nothing here for quiet")
    h.v:set_focus(nil)
    h.has("AN ANSWER")
  end)
end)

run_test("render: a long step is cut to the window, also with wide characters", function()
  for _, char in ipairs({ "x", "字" }) do
    local _, _, _, lines = draw({ { id = "step_1", kind = "step", agent = "dev", status = "running", text = char:rep(300) } }, { is_group = true, turn_of = {}, question_of = {}, topics = {} }, { width = 60 })
    local line = assert(vim.iter(lines):find(function(l) return l:find("^dev") end), table.concat(lines, "\n"))
    assert_true(vim.endswith(line, char .. "…") and vim.fn.strdisplaywidth(line) <= 60 and vim.fn.strdisplaywidth(line) > 50, line)
  end
end)

run_test("colors: follow the color scheme, with a ramp between its colors for the animation", function()
  local gui, scheme = vim.o.termguicolors, vim.g.colors_name
  local function fg(name) return vim.api.nvim_get_hl(0, { name = name, link = false }).fg end
  local ok, err = pcall(function()
    vim.o.termguicolors = true
    render.setup_highlights() -- Register ColorScheme even when no chat has been opened.
    local ramps = {}
    for _, name in ipairs({ "habamax", "default" }) do
      vim.cmd.colorscheme(name)
      local ramp = {}
      for i = 1, 5 do ramp[i] = assert(fg("HuddleThinkingShimmer" .. i), name .. " " .. i) end
      assert_true(ramp[1] ~= ramp[3] and ramp[2] ~= ramp[1] and ramp[2] ~= ramp[3], vim.inspect(ramp))
      ramps[#ramps + 1] = ramp
    end
    assert_true(not vim.deep_equal(ramps[1], ramps[2]), "another scheme has other colors")
    -- Without RGB colors, the groups of the scheme are used.
    vim.o.termguicolors = false
    render.setup_highlights()
    eq(vim.api.nvim_get_hl(0, { name = "HuddleToolShimmer4" }).link, "Function")
  end)
  vim.o.termguicolors = gui
  vim.cmd.colorscheme(scheme or "default")
  vim.g.colors_name = scheme
  render.setup_highlights()
  assert_true(ok, tostring(err))
end)

run_test("channel: a title whose task has not started has no log, and an internal step no reply", function()
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a one\n/add mock_codex:b after:a two")
    h.wait_prompt("a", 1)
    h.v:goto_task(h.g._tasks[2])
    h.notes = {}
    press("<CR>")
    h.noted("no log: this task has not started")
    eq(vim.api.nvim_get_current_buf(), h.v.buf, "the channel stays")
    h.done("a", "ONE")
    h.wait_prompt("b", 1)
    h.done("b", "TWO")

    with_stubs(config.options, { default_provider = "mock_claude", commands = {}, workflows = { one = { steps = { { agent = "solo", prompt = "{goal}" } } } } }, function()
      h.say("/one goal")
      h.wait_prompt("solo", 1)
      h.v:goto_task(h.running("solo"))
      h.notes = {}
      press("<localleader>a")
      h.noted("solo is an internal workflow agent")
      eq(vim.api.nvim_win_get_config(0).relative, "", "no window")
      h.done("solo", "DONE")
    end)
  end)
end)

run_test("channel: leaving the focus opens the first answer that it has hidden in a card", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a alone")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b,mock_agy:c @b @c both of you")
    h.wait_prompt("b", 1)
    h.wait_prompt("c", 1)
    h.v:set_focus("a")
    h.done("b", "ANSWER OF B")
    h.done("c", "ANSWER OF C")
    h.lacks("ANSWER OF B")
    eq(h.v:unread_count(), 2, "new")
    h.v:set_focus(nil)
    h.has("ANSWER OF B")
    h.lacks("ANSWER OF C")
    h.done("a", "ALONE")
  end)
end)

run_test("action menu: a command that needs more than the answer asks for it", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    with_stubs(config.options, { workflows = {}, commands = { port = { agent = "porter", provider = "mock_codex", answer = true, options = { { name = "to", required = true } }, prompt = "PORT TO {to}: {input}" } } }, function()
      h.say("/add mock_claude:a one")
      h.wait_prompt("a", 1)
      h.done("a", "ONE")
      vim.fn.cursor(1, 1)
      vim.fn.search("^## a · #r1", "cW")
      with_stubs(vim.ui, {
        select = function(items, _, cb) cb(assert(vim.iter(items):find(function(i) return i.id == "cmd:port" end), "no command")) end,
        input = function(_, cb) cb("lua") end,
      }, function()
        press("<localleader>m")
        has(h.wait_prompt("porter", 1), "PORT TO lua: #r1")
      end)
      h.done("porter", "OK")
      h.has("/port to:lua #r1")
    end)
  end)
end)

run_test("chat: a saved log that is opened again while it loads goes to the task chosen last", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.g.members.a:_on_event({ type = "session", session_id = "saved-1" })
    h.done("a", "First answer.")
    h.go_on("@a two")
    h.wait_prompt("a", 2)
    h.done("a", "Second answer.")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    vim.api.nvim_set_current_buf(h.v.buf)
    local session_mod = require("huddle.session")
    local new, starts, ready, opened = session_mod.new, 0, nil, nil
    with_stubs(session_mod, { new = function(...)
      opened = new(...)
      opened.driver.start = function(_, _, cb) starts, ready = starts + 1, cb end
      return opened
    end }, function()
      local function open(id)
        for _, task in pairs(h.g.turn_of) do
          if task.reply_id == id then h.v:open_log(task) return end
        end
        error("no answer " .. id)
      end
      open(2)
      table.insert(h.views, view_mod.get(vim.api.nvim_get_current_buf()))
      vim.api.nvim_set_current_buf(h.v.buf)
      open(1)
      eq(starts, 1, "resumed once")
      for _, n in ipairs({ "First", "Second" }) do
        opened:_on_event({ type = "user", text = "do " .. n })
        opened:_on_event({ type = "assistant_delta", text = n .. " answer." })
      end
      ready(nil, { session_id = "saved-1" })
      drain()
      local below = table.concat(vim.api.nvim_buf_get_lines(0, vim.api.nvim_win_get_cursor(0)[1] - 1, -1, false), "\n")
      has(below, "First answer.")
      assert_true(not vim.api.nvim_buf_get_lines(0, 0, vim.api.nvim_win_get_cursor(0)[1] - 1, false)[1]:find("First answer", 1, true), below)
      has(below, "do Second")
    end)
  end)
end)

run_test("completion: $ after a bracket, files below /, and a provider that lists no models", function()
  local trigger = completion.parse_trigger("use ($rep", 9, "codex")
  eq({ trigger.kind, trigger.query, trigger.start_col0 }, { "skill", "rep", 5 })
  eq(completion.parse_trigger("cost$rep", 8, "codex"), nil, "inside a word")
  eq(completion.parse_trigger("a$b,$rep", 8, "codex").query, "rep", "the next one")
  eq(completion.parse_trigger("use $rep", 8, "claude"), nil, "only codex has it")

  local bufs = {}
  for i, name in ipairs({ "/zz/b.lua", "/zz/a.lua" }) do
    bufs[i] = vim.fn.bufadd(name)
    vim.fn.bufload(bufs[i])
    vim.bo[bufs[i]].buflisted = true
  end
  local items
  with_stubs(completion, { list_files_async = function(_, _, cb) cb({ { path = "zz/a.lua" }, { path = "etc/" , is_dir = true } }, false, false) end }, function()
    completion.get_completions({ cwd = "/", provider_name = "mock_claude" }, "@zz", 0, 3, function(r) items = r.items end)
  end)
  local found = vim.tbl_map(function(i) return i.label .. " " .. i.detail end, items)
  found = vim.tbl_filter(function(l) return l:find("zz/", 1, true) or l:find("etc", 1, true) end, found)
  eq(found, { "@zz/a.lua buffer", "@zz/b.lua buffer", "@etc/ dir" })
  for _, buf in ipairs(bufs) do vim.api.nvim_buf_delete(buf, { force = true }) end

  with_group(function(h)
    with_stubs(require("huddle.drivers"), { get = function() return {} end }, function()
      local out
      completion.get_completions(h.g, "/add mock_agy:x model:", 0, 22, function(r) out = r.items end)
      eq(out, {}, "models")
    end)
  end)
end)

run_test("insert mode: a command is run and leaves the prompt empty and ready", function()
  with_chat("mock_codex", function(v)
    v:focus_prompt(false)
    local shown
    with_stubs(vim.ui, { select = function(_, opts) shown = opts.prompt end }, function() press("i/model<C-s>") end)
    has(assert(shown, "a menu"), "Model")
    eq({ v:get_prompt_text(), vim.api.nvim_get_mode().mode, v:is_cursor_in_prompt() }, { "", "n", true })
  end)
end)

run_test("goals: p on the last answer of a lead opens the rounds, at the message that it answers", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    for _, agent in ipairs({ "mock_codex:lead", "mock_claude:dev" }) do h.say("/add " .. agent) end
    h.say("/delegate @lead BUILD IT")
    h.wait_prompt("lead", 1)
    h.done("lead", "```huddle-delegate\n" .. vim.json.encode({ tasks = { { agent = "dev", task = "write the parser" } } }) .. "\n```")
    h.wait_prompt("dev", 1)
    h.done("dev", "PARSER WRITTEN")
    h.wait_prompt("lead", 2)
    h.done("lead", "ALL BUILT")
    h.has("ALL BUILT")
    h.lacks("write the parser")
    vim.fn.cursor(vim.fn.line("$"), 1)
    assert_true(vim.fn.search("^## lead", "bW") > 0, h.text())
    local question = h.g.question_of[h.v.session.turn_of[h.v:_title_at_cursor().block_id].id].block.id
    press("p")
    eq(h.v:_title_at_cursor().block_id, question, "the cursor is on the message")
    h.has("Round 1")
  end)
end)
