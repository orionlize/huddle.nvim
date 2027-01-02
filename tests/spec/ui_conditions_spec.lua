local t = require("helpers")
local bc = require("huddle")
local config = require("huddle.config")
local render = require("huddle.render")
local util = require("huddle.util")
local view_mod = require("huddle.view")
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

local function draw(blocks, session, opts)
  session = vim.tbl_extend("force", { provider_name = "mock_claude", state = "idle", blocks = blocks }, session or {})
  local lines, hls = render.build_transcript(session, opts)
  local marked = {}
  for _, hl in ipairs(hls) do
    marked[#marked + 1] = hl.hl_group .. ":" .. (lines[hl.row + 1] or ""):sub(hl.col_start + 1, hl.col_end)
  end
  return table.concat(lines, "\n"), marked
end

run_test("config picker: grouped choices, descriptions, current values and a cancelled choice", function()
  with_chat("mock_codex", function(v, notes)
    local s = v.session
    s.models, s.modes = nil, nil
    s.config_options = {
      { id = "thought_level", name = "Reasoning", currentValue = "", options = {
        { name = "Standard", options = { { value = "low", name = "Fast", description = "less time" } } },
        { value = "high" },
      } },
      { id = "style", currentValue = "short", options = {} },
      { id = "mode" },
    }
    local sent, prompts, menus = {}, {}, {}
    s.apply_config_option = function(_, id, value) sent[#sent + 1] = { id, value } end
    with_stubs(vim.ui, { select = function(items, opts, cb)
      menus[#menus + 1] = vim.tbl_map(opts.format_item, items)
      prompts[#prompts + 1] = opts.prompt
      cb(#menus == 3 and items[1] or nil)
    end }, function()
      press("<localleader>c")
      v:select_config("effort")
      eq(sent, {})
      s.config_options[1].currentValue = "high"
      v:select_config("thought_level")
      v:select_config("style")
    end)
    eq(menus[1], { "Reasoning = default", "style = short", "mode = default" })
    eq(menus[2], { "[Standard] Fast — less time", "high" })
    eq(prompts, { "Config option", "Reasoning (current: default)", "Reasoning (current: high)" })
    eq(sent, { { "thought_level", "low" } })
    eq(notes[#notes], "no choices available for style")
    s.config_options = {}
    press("<localleader>c")
    eq(notes[#notes], "no config options exposed by provider")
  end)
end)

run_test("config picker: named legacy modes and models retain their ids and descriptions", function()
  with_chat("mock_codex", function(v)
    local s, picked = v.session, {}
    s.config_options = {}
    s.modes = { availableModes = { { id = "safe", name = "Read only", description = "no edits" }, { id = "ask" } } }
    s.models = { availableModels = { { modelId = "a", name = "Alpha" }, { modelId = "b" } } }
    s.apply_mode = function(_, id) picked.mode = id end
    s.apply_model = function(_, id) picked.model = id end
    local menus = {}
    with_stubs(vim.ui, { select = function(items, opts, cb)
      menus[#menus + 1] = vim.tbl_map(opts.format_item, items)
      cb(items[1])
    end }, function()
      v:select_config("mode")
      v:select_config("effort")
    end)
    eq(menus, { { "Read only — no edits", "ask" }, { "Alpha", "b" } })
    eq(picked, { mode = "safe", model = "a" })
  end)
end)

run_test("tool title highlights: paths, locations and commands only color their arguments", function()
  local function marked(kind, title, locations)
    local _, hls = draw({ { id = "t", kind = "tool_call", title = title, tool_kind = kind, locations = locations } })
    return vim.tbl_filter(function(hl) return hl:match("^HuddlePath:") or hl:match("^HuddleShell:") end, hls)
  end
  eq(marked("read", "Inspect src/file"), { "HuddlePath:src/file" })
  eq(marked("edit", "Patch Makefile:L5"), { "HuddlePath:Makefile:L5" })
  eq(marked("edit", "Patch file.lua"), { "HuddlePath:file.lua" })
  eq(marked("read", "Inspect overview", {}), {})
  eq(marked("search", "Search src/file"), {})
  eq(marked("search", "Search Makefile", { { path = "Makefile" } }), { "HuddlePath:Makefile" })
  eq(marked("execute", "Bash: git status"), { "HuddleShell:git status" })
  eq(marked("execute", "pwd"), { "HuddleShell:pwd" })
end)

run_test("expanded tools: links prefer a URI over a name and media show their MIME type", function()
  local content = {}
  for _, c in ipairs({
    { type = "resource_link", uri = "file:///src", name = "source" },
    { type = "resource", resource = { uri = "file:///nested" } },
    { type = "image", mimeType = "image/png" },
    { type = "audio", mime_type = "audio/wav" },
    { type = "image", media_type = "image/webp" },
    { type = "audio" },
  }) do
    content[#content + 1] = { type = "content", content = c }
  end
  local text = draw({ { id = "t", kind = "tool_call", expanded = true, content = content } })
  has(text, "[resource: file:///src]\n[resource: file:///nested]\n[image: image/png]\n[audio: audio/wav]\n[image: image/webp]\n[audio: audio]")
end)

run_test("resume: prefer the requested chat, then the last one that can list sessions", function()
  with_chat("mock_codex", function(first)
    with_chat("mock_codex", function(last)
      local function find(buf) return view_mod.find_running("mock_codex", buf) end
      eq(find(first.buf).buf, first.buf)
      eq(find().buf, last.buf)
      with_stubs(first.session.driver, { list_sessions = false }, function()
        eq(find(first.buf).buf, last.buf)
      end)
      with_stubs(last.session.driver, { is_running = function() return false end }, function()
        eq(find(last.buf).buf, first.buf)
      end)
    end)
  end)
end)

run_test("task titles: menu keys and hints distinguish the header from its status line", function()
  with_group(function(h)
    h.say("/add mock_claude:a hello")
    h.wait_prompt("a", 1)
    h.v:render_now()
    vim.api.nvim_set_current_buf(h.v.buf)
    local function menu(status)
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## a", "cW") > 0, buf_text(h.v.buf))
      if status then press("j") end
      local labels = {}
      with_stubs(vim.ui, { select = function(items, opts, cb)
        for _, item in ipairs(items) do labels[item.id] = opts.format_item(item) end
        cb(nil)
      end }, function() press("<localleader>m") end)
      local hints = h.v:_action_hints(assert(h.v:_title_at_cursor(), buf_text(h.v.buf)))
      return labels, table.concat(hints, " | ")
    end
    local header, hints = menu()
    eq(header.reply, "r  add instruction")
    eq(header.thread, "o  thread")
    eq(header.question, "p  question")
    has(hints, "o thread")
    has(hints, "p question")
    local body, below = menu(true)
    eq(body.reply, render.key_label(config.options.keymaps.reply_answer) .. "  add instruction")
    eq(body.question, "question")
    assert_true(not below:find("thread") and not below:find("question"), below)
    h.v:focus_prompt(false)
    press("<localleader>m")
    h.noted("move the cursor to a message or answer title")
  end)
end)

run_test("goals: a saved verdict confirms only a check from the latest round", function()
  local function title(kind, verdict, later)
    local function item(id, role, round)
      local mark = { id = "g", kind = role, lead = "lead", round = round }
      return { msg = { uid = id, delegation = mark, text = id }, block = { id = id } }
    end
    local root, check = item("root", "root", 0), item("check", kind, 1)
    local items, blocks = { root, check }, { root.block, check.block, { id = "a" } }
    local task = { result = { reply_to = "check" }, state = "over", outcome = "done", output = verdict, reply_id = 3 }
    local turns = { a = task }
    if later then
      items[3] = item("next", "assign", 2)
      blocks[4], blocks[5] = items[3].block, { id = "b" }
      turns.b = { result = { reply_to = "next" }, state = "over", outcome = "done", reply_id = 4 }
    end
    return require("huddle.goal_cards").build(items, blocks, turns, {}, {}).root.goal.title.text
  end
  local confirmed = title("check", "Verdict: met")
  has(confirmed, "1 round · 1 task")
  has(confirmed, "The goal is reached: #r3")
  for _, other in ipairs({ title("assign", "Verdict: met"), title("check", "Verdict: unmet"), title("check", "Verdict: met", true) }) do
    assert_true(not other:find("The goal is reached"), other)
  end
end)

run_test("keys: change and error jumps distinguish edits, failed tools and status errors", function()
  with_chat("mock_codex", function(v, notes)
    v.session.blocks = {
      { id = "p", kind = "user", text = "start" },
      { id = "read", kind = "tool_call", title = "Read", tool_kind = "read", status = "completed" },
      { id = "edit", kind = "tool_call", title = "Edit", tool_kind = "edit", status = "completed" },
      { id = "fail", kind = "tool_call", title = "Run", tool_kind = "execute", status = "failed" },
      { id = "status", kind = "status", text = "not available", level = "error" },
      { id = "summary", kind = "changes", files = { { path = "a", added = 1, removed = 0 } } },
    }
    v:render_now()
    vim.fn.cursor(1, 1)
    for _, pair in ipairs({ { "]c", "edit" }, { "]c", "summary" }, { "[c", "edit" }, { "]e", "fail" },
      { "]e", "status" }, { "[e", "fail" } }) do
      press(pair[1])
      local range = vim.iter(v._ranges):find(function(r) return r.block_id == pair[2] end)
      eq(vim.fn.line("."), range.anchor_row + 1, pair[1] .. " to " .. pair[2])
    end
    eq(notes, {})
  end)
end)

run_test("keys: edited files belong to the turn at the cursor even across a steering message", function()
  with_chat("mock_codex", function(v)
    local function files(name)
      return { id = name, kind = "changes", files = {
        { file = t.root .. "/" .. name, path = name, added = 1, removed = 0, items = { { whole = true } } },
      } }
    end
    v.session.blocks = {
      { id = "first", kind = "user", text = "first" },
      { id = "more", kind = "user", text = "also", steer = "sent" },
      files("README.md"),
      { id = "next", kind = "user", text = "next" },
      files("tests/helpers.lua"),
    }
    v:render_now()
    local function quickfix()
      press("<localleader>f")
      local list = vim.fn.getqflist()
      vim.cmd("cclose")
      eq(#list, 1)
      return vim.api.nvim_buf_get_name(list[1].bufnr)
    end
    vim.fn.cursor(1, 1)
    assert_true(vim.fn.search("^first", "cW") > 0)
    eq(quickfix(), t.root .. "/README.md")
    v:focus_prompt(false)
    eq(quickfix(), t.root .. "/tests/helpers.lua")
  end)
end)

run_test("editing a queued message keeps incoming handoffs in the draft restored by cancel", function()
  with_group(function(h)
    h.say("/add mock_claude:a hello")
    h.wait_prompt("a", 1)
    h.go_on("@a waiting")
    h.v:clear_prompt()
    h.v:edit_message(h.last_user())
    h.v:add_draft("first handoff")
    h.v:add_draft("second handoff")
    eq(h.v:get_prompt_text(), "@a waiting")
    press("<C-c>")
    eq(h.v:get_prompt_text(), "first handoff\n\nsecond handoff")
    eq(h.last_user().text, "@a waiting")
  end)
end)

run_test("sidebar: only the current channel is selected, and unread names stand out", function()
  local lines, marks = require("huddle.channel_sidebar").build({
    { depth = 0, channel = { name = "here", unread = 0, running = 0 } },
    { depth = 0, channel = { name = "unread", unread = 12, running = 0 } },
    { depth = 0, channel = { name = "other", unread = 0, running = 1 } },
  }, 20, "here")
  local found = {}
  for _, mark in ipairs(marks) do
    local label = lines[mark.row + 1]:sub(mark.from + 1, mark.to)
    found[label] = { mark.group, mark.line }
  end
  eq(found["#here"], { "HuddleTitle", "Visual" })
  eq(found["#unread"], { "HuddleTitle" })
  eq(found["12"], { "HuddleUnread" })
  eq(found["#other"], { "Normal" })
end)

run_test("tasks: dependencies and elapsed time only appear when applicable", function()
  local lines = require("huddle.tasks").build({
    { name = "a", agent = "claude", status = "idle", text = "ready", spent = "", deps = "", title = "notes" },
    { name = "b", agent = "codex", status = "queued", text = "wait", spent = "", deps = "a", title = "", task = { state = "queued" } },
  })
  has(lines[1], "idle · ready")
  eq(lines[2], "    claude · notes")
  has(lines[3], "queued · wait")
  eq(lines[4], "    codex · after a")
end)

run_test("changes: unsaved warnings, notes and the optional quickfix hint", function()
  local files = { { path = "config.lua", added = 2, removed = 1, unsaved = true } }
  local block = { id = "changes", kind = "changes", files = files }
  local text, marked = draw({ block })
  has(text, "Edited 1 file · " .. config.options.keymaps.changed_files .. " list")
  has(text, "config.lua  +2 -1  (this file has unsaved changes in Neovim)")
  assert_true(vim.tbl_contains(marked, "HuddleError:  (this file has unsaved changes in Neovim)"))
  files[2] = { path = "new", note = "created" }
  with_stubs(config.options.keymaps, { changed_files = false }, function()
    local both = draw({ block })
    has(both, "Edited 2 files\n")
    has(both, "\n  new  created")
    assert_true(not both:find("new  created  ", 1, true))
  end)
end)

run_test("full output: tool ids, default status, ANSI removal and JSON fences", function()
  local tool = { tool_call_id = "call", raw_input = "\27[31minput\27[0m", raw_output = { ok = true } }
  local text = table.concat(render.build_tool_full_output(tool), "\n")
  has(text, "# [pending] call\n")
  has(text, "## Input\n```text\ninput\n```")
  has(text, "## Output\n```json\n")
  has(text, "true")
  tool.title, tool.status, tool.exit_code = "Shell", "failed", 3
  tool.raw_input, tool.raw_output = { command = "test" }, "\27[31mfailed\27[0m"
  text = table.concat(render.build_tool_full_output(tool), "\n")
  has(text, "# [failed] Shell (exit 3)")
  has(text, "## Input\n```json\n")
  has(text, "## Output\n```text\nfailed\n```")
end)

run_test("prompt history: skip answers and adjacent duplicates and restore the edited draft", function()
  with_chat("mock_codex", function(v)
    v.session.blocks = {
      { kind = "user", id = "u1", text = "first" },
      { kind = "assistant", id = "a1", text = "output" },
      { kind = "user", id = "u2", text = "again" },
      { kind = "assistant", id = "a2", text = "answer" },
      { kind = "user", id = "u3", text = "again" },
    }
    v:render_now()
    v:_set_prompt("draft")
    v:focus_prompt(false)
    local function browse(key, expected)
      press(key)
      eq(v:get_prompt_text(), expected)
    end
    browse("<C-p>", "again")
    browse("<C-p>", "first")
    browse("<C-p>", "first")
    browse("<C-n>", "again")
    browse("<C-n>", "draft")
    browse("<C-n>", "draft")
    browse("<C-p>", "again")
    v:_set_prompt("new draft")
    browse("<C-p>", "again")
    browse("<C-n>", "new draft")
  end)
end)

run_test("action menu: only open workflows allow cancellation, even with another run in progress", function()
  with_group(function(h)
    local solo = { steps = { { agent = "writer", prompt = "{goal}" } } }
    with_stubs(config.options.workflows, { solo = solo }, function()
      h.say("/add mock_codex:a unrelated")
      h.wait_prompt("a", 1)
      h.say("/solo first")
      h.wait_prompt("writer", 1)
      local function cancel_action(id)
        h.v:render_now()
        local actions = h.v:_title_actions({ block_id = "fold_" .. id }, true)
        return vim.iter(actions):find(function(item) return item.id == "cancel_run" end)
      end
      local first = h.running("writer").msg.workflow.id
      assert_true(cancel_action(first))
      h.done("writer", "done")
      h.say("/solo second")
      h.wait_prompt("writer", 2)
      local second = h.running("writer").msg.workflow.id
      assert_true(first ~= second)
      eq(cancel_action(first), nil)
      assert_true(cancel_action(second))
    end)
  end)
end)

run_test("action menu: descriptions belong to answer commands and recalled answers lose them", function()
  with_group(function(h)
    local cmd = { agent = "tester", provider = "mock_codex", answer = true, description = "Check it", prompt = "{input}" }
    with_stubs(config.options, { commands = { checkit = cmd } }, function()
      h.say("/add mock_claude:a first")
      h.wait_prompt("a", 1)
      local task = h.running("a")
      h.done("a", "result")
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## a", "cW") > 0)
      local label
      with_stubs(vim.ui, { select = function(items, opts, cb)
        for _, item in ipairs(items) do
          if item.id == "cmd:checkit" then label = opts.format_item(item) end
        end
        cb(nil)
      end }, function() press("<localleader>m") end)
      eq(label, "/checkit #r1 — Check it")
      assert_true(h.g:recall({ task.result }))
      h.v:render_now()
      for _, item in ipairs(h.v:_title_actions({ block_id = task.id }, true)) do
        assert_true(item.id ~= "cmd:checkit")
      end
    end)
  end)
end)

run_test("windows: a lone thread gets a main window to its left and quickfix keeps its buffer", function()
  local windows = require("huddle.windows")
  vim.cmd("tabnew")
  local ok, err = pcall(function()
    local thread = vim.api.nvim_get_current_win()
    windows.mark(thread, "thread")
    local main = windows.main_win()
    eq(vim.fn.winlayout(), { "row", { { "leaf", main }, { "leaf", thread } } })
    vim.api.nvim_set_current_win(main)
    vim.cmd("botright copen")
    local quickfix = vim.api.nvim_get_current_buf()
    eq(windows.main_win(), main)
    eq(vim.api.nvim_get_current_buf(), quickfix)
  end)
  vim.cmd("tabclose!")
  assert_true(ok, tostring(err))
end)

run_test("retry: send the last original prompt after failure or cancellation, never after success", function()
  with_chat("mock_codex", function(v, notes)
    local session, sent = v.session, {}
    session.blocks = {
      { kind = "user", id = "initial", text = "do this" },
      { kind = "user", id = "steer", text = "later", steer = "sent" },
    }
    session.send_prompt = function(_, text)
      sent[#sent + 1] = text
      return true
    end
    for _, outcome in ipairs({ "failed", "cancelled", "done" }) do
      session.last_outcome = outcome
      v:_set_prompt("/retry")
      v:submit()
    end
    eq(sent, { "do this", "do this" })
    has(notes[#notes], "the last turn is done")
    eq(v:get_prompt_text(), "/retry")
  end)
end)

run_test("opening an invalid channel reports the specific error and keeps the current window", function()
  local before, notes = vim.api.nvim_get_current_buf(), {}
  with_stubs(util, { notify = function(note) notes[#notes + 1] = note end }, function()
    eq(view_mod.open_channel({ channel = "a/b" }), nil)
    eq(view_mod.open_channel({ channel = ("a"):rep(61) }), nil)
  end)
  eq(notes, { "a channel name has only letters, digits, and - _ . in it", "the channel name is too long" })
  eq(vim.api.nvim_get_current_buf(), before)
end)

run_test("pending question options match the picker for boolean, numeric and missing values", function()
  local question = {
    id = "question", kind = "permission", is_question = true, perm_state = "pending",
    questions = { { question = "Which?", options = {
      { value = false }, { value = true }, { value = 0 },
      { label = "Off", name = "Disabled", value = false, description = "Default" },
      { name = "On", value = true, description = "" }, {}, { value = "", description = 1 },
      { value = false, description = "Disabled" },
    } } },
  }
  local text = draw({ question })
  has(text, table.concat({
    "Which?", "  [1] false", "  [2] true", "  [3] 0", "  [4] Off — Default",
    "  [5] On", "  [6] ", "  [7] ", "  [8] false — Disabled", "",
  }, "\n"))
end)

run_test("rendered questions: pending choices, selected answer and cancellation", function()
  local question = {
    id = "question", kind = "permission", is_question = true, perm_state = "pending", tool_call = { name = "Pick" },
    questions = {
      { question = "Which?", is_multi_select = true, options = {
        { label = "One", description = "first" }, { name = "Two", description = "" }, { value = 3 },
      } },
      { header = "Why?" },
    },
  }
  local text = draw({ question })
  has(text, "1. Which? (multi-select)\n  [1] One — first\n  [2] Two\n  [3] 3\n2. Why?\n")
  question.perm_state, question.chosen_label = "resolved", "One"
  local _, resolved = draw({ question })
  assert_true(vim.tbl_contains(resolved, "HuddleToolOk:✓ Question: Pick — One"))
  question.perm_state, question.chosen_label = "cancelled", nil
  local _, cancelled = draw({ question })
  assert_true(vim.tbl_contains(cancelled, "HuddleMuted:✗ Question: Pick — cancelled"))
end)

run_test("panel titles: hide empty counts and show the total unread and token usage on refresh", function()
  local function title(win)
    local chunks = vim.api.nvim_win_get_config(win).title
    return table.concat(vim.tbl_map(function(part) return part[1] end, chunks))
  end
  with_group(function(h)
    local channels = require("huddle.channel_panel")
    channels.open(h.cwd)
    local panel = channels.current
    eq(title(panel.win), " Channels in project ")
    with_stubs(h.v, { unread_count = function() return 3 end }, function()
      panel.refresh()
      eq(title(panel.win), " Channels in project · 3 new ")
    end)
    panel.refresh()
    eq(title(panel.win), " Channels in project ")
    press("q")
    require("huddle.tasks").open(h.v)
    panel = h.v._tasks_panel
    eq(title(panel.win), " Agents and tasks in #main ")
    with_stubs(h.g, { spent = function() return { input = 7, cached = 2, output = 3 } end }, function()
      panel.refresh()
      eq(title(panel.win), " Agents and tasks in #main · ↑5 (+2 cached) ↓3 ")
    end)
    press("q")
  end)
end)

run_test("retry: a scheduled reconnect cannot resend a prompt after clear or close", function()
  for _, action in ipairs({ "clear", "close", "keep" }) do
    with_chat("mock_codex", function(v)
      local s, sent = v.session, {}
      s.driver.send_prompt = function(_, _, cb) cb({ message = "offline" }, nil) end
      s:send_prompt("try again")
      wait_for(function() return s.last_outcome == "failed" end, 1000, "failed prompt")
      s:stop()
      v._reconnect = function(_, text) sent[#sent + 1] = text end
      v:_set_prompt("/retry")
      v:submit()
      eq(sent, {})
      if action == "clear" then
        v:clear()
      elseif action == "close" then
        vim.api.nvim_buf_delete(v.buf, { force = true })
      end
      local drained = false
      vim.schedule(function() drained = true end)
      wait_for(function() return drained end, 1000, "retry callback")
      eq(sent, action == "keep" and { "try again" } or {}, action)
    end)
  end
end)

run_test("goal cards: planning changes to a round count once work starts", function()
  local cards = require("huddle.goal_cards")
  local function item(id, kind, round)
    return {
      msg = { uid = id, text = id, delegation = { id = "g", kind = kind, lead = "lead", round = round } },
      block = { id = id },
    }
  end
  local root, worker = item("root", "root", 0), item("worker", "assign", 1)
  local lead = { msg = root.msg, state = "running" }
  local blocks = { root.block, { id = "lead" } }
  local first = cards.build({ root }, blocks, { lead = lead }, {}, {}).root.goal
  has(first.title.text, "lead · Planning · ")
  assert_true(first.active and first.entries[1].visible)
  lead.state, lead.output = "over", "assigned"
  blocks[3], blocks[4] = worker.block, { id = "work" }
  local turns = { lead = lead, work = { msg = worker.msg, state = "running" } }
  local next_round = cards.build({ root, worker }, blocks, turns, {}, {}).root.goal
  has(next_round.title.text, "lead · Round 1 · 0/1 completed")
  assert_true(not next_round.entries[1].visible)
  assert_true(cards.expanded(next_round.entries[2], {}))
end)

run_test("channel configuration commands explain where the settings come from without sending", function()
  with_group(function(h)
    for _, cmd in ipairs({ "/mode", "/model", "/effort high" }) do
      h.notes = {}
      h.say(cmd)
      h.noted("a channel has no options; providers use their configuration and last model")
    end
    eq(#h.g.messages, 0)
    eq(#h.g._tasks, 0)
  end)
end)

run_test("goal cards: a delegated workflow keeps the prompt and title with the same assignment", function()
  local root = { block = { id = "root" }, msg = { uid = "root", delegation = { id = "g", kind = "root", round = 0, lead = "lead" } } }
  local prompt = { id = "prompt", text = "report" }
  local heading = { id = "fold_run" }
  local task = { state = "running" }
  local flow = { goal = prompt, title = heading, open = true, steps = { { task = task } } }
  local msg = { uid = "work", workflow = { name = "report" }, delegation = { id = "g", kind = "assign", round = 1 } }
  local step = { id = "step", kind = "status" }
  task.msg = msg
  local index = require("huddle.goal_cards").build(
    { root, { msg = msg, block = prompt } }, { root.block, prompt, step }, { step = task },
    { prompt = flow, step = flow }, {}
  )
  local entry = index.prompt
  assert_true(index.fold_run == entry and index.step == entry)
  eq(entry.name, "/report")
  eq(entry.label, "report")
  eq(entry.blocks, { prompt, step })
  has(entry.goal.title.text, "Round 1 · 0/1 completed")
end)
