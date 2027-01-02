---The tree of :Huddle sidebar: goals, workflows and tasks below their channel.
local t = require("helpers")
local config = require("huddle.config")
local sidebar = require("huddle.channel_sidebar")
local tree = require("huddle.channel_tree")
local view_mod = require("huddle.view")

local assert_true, run_test, wait_for, with_group = t.assert_true, t.run_test, t.wait_for, t.with_group

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

---@return string[] the tree without running times, one line for each node
local function outline(session)
  local out = {}
  local function visit(nodes, indent)
    for _, node in ipairs(nodes) do
      out[#out + 1] = vim.trim(indent .. (node.status or "-") .. " " .. node.label .. " | " .. node.text)
      visit(node.children, indent .. "> ")
    end
  end
  visit(tree.build(session).nodes, "")
  return out
end

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish, h.members, h.prompts_by_key, h.finish_by_key = {}, {}, {}, {}, {}
  h.open()
end

local function fail(h, name)
  h.finish[name]({ message = "boom" }, nil)
  vim.wait(40)
end

local function block(...)
  return "```huddle-delegate\n" .. vim.json.encode({ tasks = { ... } }) .. "\n```"
end

---With a workflow of two steps, and one that checks a /goal.
local function with_flows(fn)
  with_group(function(h)
    local saved = config.options.workflows
    config.options.workflows = {
      pair = { steps = {
        { agent = "builder", provider = "mock_claude", prompt = "BUILD {goal}" },
        { agent = "looker", provider = "mock_claude", after = { "builder" }, prompt = "LOOK" },
      } },
      goalcheck = { steps = {
        { agent = "checker", provider = "mock_claude", prompt = "CHECK {goal}", verdicts = { met = "holds", unmet = "does not" } },
      } },
    }
    local ok, err = pcall(fn, h)
    config.options.workflows = saved
    assert_true(ok, tostring(err))
  end)
end

local function with_sidebar(h, fn)
  vim.cmd("silent! only")
  vim.api.nvim_set_current_buf(h.v.buf)
  vim.cmd("Huddle sidebar")
  local ok, err = pcall(fn, sidebar.current)
  if sidebar.current then sidebar.current.close() end
  vim.cmd("silent! tabonly | silent! only")
  assert_true(ok, tostring(err))
end

local function lines()
  sidebar.current.refresh()
  return vim.api.nvim_buf_get_lines(sidebar.current.buf, 0, -1, false)
end

---Press a key on the first row that has the text.
local function press(key, text)
  vim.api.nvim_set_current_win(sidebar.current.win)
  for i, line in ipairs(lines()) do
    if line:find(text, 1, true) then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
      vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
      return
    end
  end
  error("no row with " .. text .. " in\n" .. table.concat(lines(), "\n"))
end

local function at_cursor()
  return lines()[vim.api.nvim_win_get_cursor(sidebar.current.win)[1]]
end

run_test("tree: a goal goes through its phases, and a check that fails does not end it", function()
  with_flows(function(h)
    h.say("/add mock_codex:lead,mock_claude:dev")
    h.say("/goal @lead GOAL")
    h.wait_prompt("lead", 1)
    eq(outline(h.g), { "running /goal lead | planning", "> running lead | plans" })
    h.done("lead", block({ agent = "dev", task = "write it" }, { workflow = "pair", task = "PART" }))
    h.wait_prompt("dev", 1)
    h.wait_prompt("builder", 1)
    local got = outline(h.g)
    eq(got[1], "running /goal lead | R1 0/2")
    eq({ got[2], got[3], got[4], got[5] }, { "> done lead | plans", "> running Round 1 |", "> > running dev | write it", "> > running /pair | 0/2 · PART" })
    fail(h, "dev")
    h.done("builder", "BUILT")
    h.wait_prompt("looker", 1)
    local goal = tree.build(h.g).nodes[1]
    eq({ goal.status, goal.folded_status }, { "running", "failed" }, "folded")
    h.done("looker", "LOOKED")
    h.wait_prompt("lead", 2)
    eq(outline(h.g)[1], "running /goal lead | R1 1/2 · collecting")
    h.done("lead", "CLAIM")
    h.wait_prompt("checker", 1)
    assert_true(outline(h.g)[1]:find("· checking", 1, true) ~= nil, outline(h.g)[1])
    h.done("checker", "NO\nVerdict: unmet")
    h.wait_prompt("lead", 3)
    h.done("lead", "CLAIM AGAIN")
    h.wait_prompt("checker", 2)
    h.done("checker", "YES\nVerdict: met")
    vim.wait(50)
    got = outline(h.g)
    eq(got[1], "done /goal lead | confirmed", "an old failure does not count")
    local text = table.concat(got, "\n")
    eq(select(2, text:gsub("/pair", "")), 1, "listed once")
    reopen(h)
    eq(outline(h.g)[1], "done /goal lead | confirmed", "after a restart")
  end)
end)

run_test("tree: a goal that is cancelled, paused, blocked or recalled", function()
  with_group(function(h)
    h.say("/add mock_codex:lead,mock_claude:dev")
    h.say("/delegate @lead GOAL")
    h.wait_prompt("lead", 1)
    h.done("lead", block({ agent = "dev", task = "write it" }))
    h.wait_prompt("dev", 1)
    h.finish.dev(nil, { stop_reason = "cancelled" })
    vim.wait(40)
    eq(outline(h.g)[1], "blocked /delegate lead | R1 0/1 · blocked")
    h.say("/retry dev")
    h.wait_prompt("dev", 2)
    eq(outline(h.g)[1], "running /delegate lead | R1 0/1")
    eq(#vim.tbl_filter(function(line) return line:find(" dev |", 1, true) end, outline(h.g)), 1, "one attempt")
    reopen(h)
    eq(outline(h.g)[1], "paused /delegate lead | R1 0/1 · paused")
    h.say("/retry all")
    h.wait_prompt("dev", 1)
    h.done("dev", "DONE")
    h.wait_prompt("lead", 1)
    h.done("lead", "RESULT")
    eq(outline(h.g)[1], "done /delegate lead | done")
    for _, msg in ipairs(h.g.messages) do
      if msg.delegation and msg.delegation.kind == "root" then h.g:recall({ msg }) end
    end
    eq(outline(h.g)[1], "skipped /delegate lead | (recalled)")
    assert_true(not table.concat(outline(h.g), "\n"):find("write it", 1, true), "its text is gone")
  end)
end)

run_test("tree: tasks, messages to several agents and workflows are listed once, also after a retry and a restart", function()
  with_flows(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    local id = tree.get(h.g).nodes[1].id
    fail(h, "a")
    eq(outline(h.g), { "failed a | one" })
    h.say("/retry a")
    h.wait_prompt("a", 2)
    eq(outline(h.g), { "running a | one" })
    h.done("a", "ANSWER")
    eq(tree.get(h.g).nodes[1].id, id, "id")
    h.say("/add mock_codex:b")
    h.say("@a @b both")
    h.wait_prompt("a", 3)
    h.wait_prompt("b", 1)
    h.done("a", "A")
    local node = tree.get(h.g).nodes[1]
    eq({ node.kind, node.label, node.status, #node.children, node.text:sub(1, 3) }, { "message", "2 agents", "running", 2, "1/2" })
    h.done("b", "B")
    h.say("/pair THING")
    h.wait_prompt("builder", 1)
    eq(outline(h.g)[1], "running /pair | 0/2 · THING")
    h.done("builder", "BUILT")
    h.wait_prompt("looker", 1)
    h.done("looker", "LOOKED")
    vim.wait(50)
    local before = outline(h.g)
    eq(before[1], "done /pair | 2/2 · THING")
    eq(#before, 7, "no row for the summary")
    reopen(h)
    eq(#outline(h.g), 7, "after a restart")
    eq(tree.get(h.g).nodes[3].id, id, "id after a restart")
  end)
end)

run_test("tree: old entries are put together, and the tree is only built again if something has changed", function()
  with_group(function(h)
    h.say("/add mock_claude:a")
    for i = 1, 7 do
      h.say("@a job " .. i)
      h.wait_prompt("a", i)
      h.done("a", "OK")
    end
    local got = tree.get(h.g)
    eq(#got.nodes, 6)
    eq({ got.nodes[1].text, got.nodes[6].label, #got.nodes[6].children }, { "job 7", "… 2 more", 2 })
    assert_true(tree.get(h.g) == got, "the same one")
    h.say("@a job 8")
    assert_true(tree.get(h.g) ~= got, "a new one")
  end)
end)

run_test("tree: folding, and the cursor stays on its row", function()
  with_flows(function(h)
    h.say("/pair THING")
    h.wait_prompt("builder", 1)
    with_sidebar(h, function(side)
      eq(#lines(), 2)
      assert_true(lines()[2]:find("▸ ● /pair", 1, true) ~= nil, lines()[2])
      press("l", "/pair")
      eq(#lines(), 4, "unfolded")
      press("h", "looker")
      assert_true(at_cursor():find("▾ ● /pair", 1, true) ~= nil, "parent: " .. at_cursor())
      press("h", "/pair")
      eq(#lines(), 2, "folded")
      press("E", "/pair")
      eq(#lines(), 4, "all")
      -- A new entry goes above it.
      press("j", "builder")
      assert_true(at_cursor():find("looker", 1, true) ~= nil)
      h.say("/add mock_claude:a one")
      vim.api.nvim_set_current_win(side.win)
      h.wait_prompt("a", 1)
      assert_true(lines()[2]:find("a ", 1, true) ~= nil and at_cursor():find("looker", 1, true) ~= nil, at_cursor())
      press("W", "looker")
      eq(#lines(), 1, "none")
      assert_true(at_cursor():find("#main", 1, true) ~= nil, "goes to what is left")
      side.close()
      vim.cmd("Huddle sidebar")
      eq(#lines(), 1, "stays folded")
      for _, line in ipairs(lines()) do
        assert_true(vim.fn.strdisplaywidth(line) <= 30, line)
      end
    end)
  end)
end)

run_test("tree: permission requests and running times appear without new output", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    with_sidebar(h, function()
      local before = lines()[2]
      h.running("a").started_ns = h.running("a").started_ns - 65e9
      assert_true(lines()[2] ~= before, "time goes on: " .. before)
      h.member("a"):_on_event({ type = "permission", tool_call = { toolCallId = "p", title = "rm x" }, options = { { optionId = "a", name = "Allow", kind = "allow_once" } }, respond = function() end })
      assert_true(lines()[2]:find("▲ a  needs you", 1, true) ~= nil, lines()[2])
      h.g:resolve_permission(h.g.pending_permissions[1], { optionId = "a", name = "Allow", kind = "allow_once" })
      assert_true(lines()[2]:find("● a", 1, true) ~= nil, lines()[2])
    end)
  end)
end)

run_test("tree: keys go to a task, open its log, cancel and retry it, also in a hidden channel", function()
  with_flows(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.say("/pair THING")
    h.wait_prompt("builder", 1)
    local columns = vim.o.columns
    vim.o.columns = 200
    local ok, err = pcall(with_sidebar, h, function(side)
      press("E", "#main")
      table.insert(h.views, require("huddle").open_channel({ cwd = h.cwd, channel = "work" }))
      assert_true(vim.fn.bufwinid(h.v.buf) == -1, "hidden")
      press("x", "one")
      wait_for(function() lines() return h.running("a") == nil or h.g:is_busy() end, 1000, "cancelled")
      h.finish.a(nil, { stop_reason = "cancelled" })
      vim.wait(40)
      eq(vim.api.nvim_get_current_win(), side.win, "x stays")
      press("r", "one")
      h.wait_prompt("a", 2)
      h.notes = {}
      press("r", "/pair")
      h.noted("move the cursor to a task")

      press("<CR>", "one")
      eq(vim.api.nvim_get_current_buf(), h.v.buf, "<CR>")
      assert_true(vim.api.nvim_get_current_win() ~= side.win)
      press("<CR>", "looker")
      eq(vim.api.nvim_get_current_buf(), h.v.buf, "a step")
      press("<CR>", "/pair")
      eq(vim.api.nvim_get_current_buf(), h.v.buf, "a workflow")
      press("o", "builder")
      local log = view_mod.get(vim.api.nvim_get_current_buf())
      assert_true(log and log._log_of == h.v, "log")
      eq(require("huddle.windows").pane(), "thread")
      eq(vim.api.nvim_win_get_buf(side.win), side.buf, "the sidebar stays")
      assert_true(vim.fn.bufwinid(h.v.buf) ~= -1, "beside the channel")
    end)
    vim.o.columns = columns
    assert_true(ok, tostring(err))
  end)
end)

run_test("tree: a long channel is quick to draw", function()
  with_group(function(h)
    local path = h.g:path()
    local out = {}
    for i = 1, 3000 do
      out[#out + 1] = vim.json.encode({ uid = "u" .. i, from = "user", to = { "a" }, names = { a = "mock_claude" }, text = "@a job " .. i, time = i })
      out[#out + 1] = vim.json.encode({ id = i, from = "a", reply_to = "u" .. i, text = "ok", time = i, provider = "mock_claude" })
    end
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.fn.writefile(out, path)
    h.open()
    local start = vim.uv.hrtime()
    local got = tree.build(h.g)
    local built = (vim.uv.hrtime() - start) / 1e6
    eq(#got.nodes[6].children, 2995)
    print(string.format("  built 3000 tasks in %.1f ms", built))
    assert_true(built < 1000, "took " .. built .. " ms")
  end)
end)

run_test("tree: a channel that is not open has its unfinished tasks, which only opening it changes", function()
  with_flows(function(h)
    local store = require("huddle.task_store")
    local work = require("huddle").open_channel({ cwd = h.cwd, channel = "work" })
    work.session._new_member = h.g._new_member
    assert_true(work.session:send_prompt("/add mock_claude:a one\n/add mock_codex:b after:a two"))
    h.wait_prompt("a", 1)
    local path = store.path(work.session:path())
    vim.api.nvim_buf_delete(work.buf, { force = true })
    vim.wait(30)
    with_sidebar(h, function(side)
      assert_true(lines()[2]:find("▸ ○ #work", 1, true) ~= nil, lines()[2])
      press("l", "#work")
      eq({ lines()[3], lines()[4] }, { "    ‖ a  was running", "    ‖ b  not started" })
      for _, key in ipairs({ "r", "x", "o" }) do
        h.notes = {}
        press(key, "a  was")
        h.noted("this channel is not open")
      end
      assert_true(not view_mod.find_channel(h.cwd, "work"), "still not open")

      -- Another Neovim may be working on it, and then ends.
      local raw = vim.fn.readfile(path)
      local data = vim.json.decode(raw[1])
      local other = vim.system({ "sleep", "30" })
      data.pid = other.pid
      vim.fn.writefile({ vim.json.encode(data) }, path)
      local got = lines()
      other:kill("sigkill")
      other:wait()
      assert_true(got[3]:find("may be open in another", 1, true) ~= nil, got[3])
      eq({ got[4], got[5] }, { "    ● a", "    ◷ b" })
      press("<CR>", "#main")
      eq(lines()[3], "    ‖ a  was running", "it has ended")

      -- A damaged file is left alone.
      vim.fn.writefile({ "{broken" }, path)
      eq(#lines(), 2)
      eq(vim.fn.readfile(path), { "{broken" })
      assert_true(vim.fn.filereadable(path .. ".broken") == 0)

      vim.fn.writefile(raw, path)
      press("<CR>", "b  not")
      local view = view_mod.find_channel(h.cwd, "work")
      table.insert(h.views, view)
      eq(vim.api.nvim_get_current_buf(), view.buf, "<CR>")
      local range = view:_task_range_at(vim.api.nvim_win_get_cursor(0)[1] - 1)
      eq(range and view.session.turn_of[range.block_id].name, "b", "at the task")
      -- Both are of one message, which is known now.
      press("E", "2 agents")
      assert_true(table.concat(lines(), "\n"):find("‖ b", 1, true) ~= nil, table.concat(lines(), "\n"))
      eq(vim.api.nvim_win_get_buf(side.win), side.buf)
    end)
  end)
end)
