---/fork, and the commands in the log of an agent.
local t = require("helpers")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group

local completion = require("huddle.completion")
local view_mod = require("huddle.view")

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

local function lacks(text, part)
  assert_true(text:find(part, 1, true) == nil, "unexpected: " .. part .. "\nin:\n" .. text)
end

---Capture the prompts of a channel that the test did not open with h.open().
local function capture(h, view)
  local c = { v = view, g = view.session, prompts = {}, finish = {}, starts = {}, members = {} }
  table.insert(h.views, view)
  c.g._new_member = function(self, key, provider)
    local m, e = h.group._Group._new_member(self, key, provider)
    local name = m.group_name
    c.members[name] = m
    c.starts[#c.starts + 1] = { name = name, resume = m.resume_id, fork_at = m.fork_at }
    m.driver.send_prompt = function(_, p, cb)
      c.prompts[name] = c.prompts[name] or {}
      table.insert(c.prompts[name], p)
      c.finish[name] = cb
    end
    return m, e
  end
  function c.say(text, n)
    local name = text:match("@(%S+)")
    -- As a reply to the last answer of the agent.
    assert_true(c.g:send_prompt(text, c.g:last_thread(name)))
    wait_for(function() return c.prompts[name] and #c.prompts[name] == n end, 5000, name .. " prompt " .. n)
    return c.prompts[name][n]
  end
  function c.done(name, text)
    c.members[name]:_on_event({ type = "assistant_delta", text = text })
    c.finish[name](nil, { stop_reason = "end_turn" })
    vim.wait(30)
  end
  return c
end

local function fork(h, text, name)
  h.say(text)
  wait_for(function()
    local v = view_mod.get(vim.api.nvim_get_current_buf())
    return v and v._channel == name
  end, 2000, "fork " .. name)
  return capture(h, view_mod.get(vim.api.nvim_get_current_buf()))
end

local function refused(h, view, text, why)
  h.notes = {}
  view:clear_prompt()
  view:append_prompt_text(text)
  view:submit()
  vim.wait(1000, function() return #h.notes > 0 end, 10)
  has(table.concat(h.notes, "\n"), why)
  assert_true(view:get_prompt_text() == text, "the prompt is kept")
  view:clear_prompt()
end

run_test("fork: agents go on in copies of their sessions, and the channels are separate", function()
  with_group(function(h)
    refused(h, h.v, "/fork x", "nothing in this channel to fork")
    h.say("/add mock_codex:cx,mock_agy:ag,mock_claude:cl FIRST")
    for _, name in ipairs({ "cx", "ag", "cl" }) do
      h.wait_prompt(name, 1)
    end
    -- The mock returns the same id for every new process. Give the source a distinct one.
    h.g.members.ag:_on_event({ type = "session", session_id = "agy-source" })
    h.g.members.cl:_on_event({ type = "session", session_id = "cl-1" })
    h.done("cx", "CX ONE")
    h.done("ag", "AG ONE")
    h.done("cl", "CL ONE")
    local ids = { cx = h.g.members.cx.session_id, ag = h.g.members.ag.session_id }
    h.go_on("@cx UNFINISHED")
    h.wait_prompt("cx", 2)

    refused(h, h.v, "/fork a b", "a channel name has only")
    refused(h, h.v, "/fork main", "there is a channel main already")
    -- Fork 3.25 seconds into cx's turn. Idle agents use the fork time itself.
    local c
    local turn_ns = h.running("cx").turn_ns
    t.with_stubs(vim.uv, {
      gettimeofday = function() return 1800000000, 750000 end,
      hrtime = function() return turn_ns + 3250000000 end,
    }, function()
      c = fork(h, "/fork try", "try")
    end)
    h.noted("unfinished tasks stay in #main; #try has only their messages")
    assert_true(#h.non_acks() == 5 and h.g._running.cx, "the source is not changed")
    assert_true(#c.g._tasks == 0 and #c.g:answers(10) == 3, "answers are copied, tasks are not")
    c.v:render_now()
    has(t.buf_text(c.v.buf), "Forked from #main")

    -- What happens in the source later is not in the fork.
    h.done("cx", "CX TWO")
    local p = c.say("@cx go on", 1)
    has(p, 'copy of the channel "main"')
    has(p, "UNFINISHED")
    lacks(p, "CX TWO")
    lacks(p, "FIRST")
    local start = c.starts[1]
    assert_true(start.resume == ids.cx and start.fork_at == 1799999997.5, vim.inspect(start))
    -- Its first turn there was before the fork, the second one was not.
    assert_true(c.g.members.cx.session_id == ids.cx .. "-copy-t0", c.g.members.cx.session_id)
    c.done("cx", "FORK ONE")
    lacks(c.say("@cx again", 2), "copy of the channel")
    c.done("cx", "FORK TWO")

    -- The mock does not list this session, so it cannot be copied. The agent gets the messages of its topic instead.
    p = c.say("@ag go on", 1)
    has(p, "You are \"ag\"")
    has(p, "AG ONE")
    local attempt, fallback = c.starts[2], c.starts[3]
    assert_true(attempt.name == "ag" and attempt.resume == "agy-source" and attempt.fork_at == 1800000000.75, vim.inspect(c.starts))
    assert_true(fallback.name == "ag" and not fallback.resume and not fallback.fork_at, vim.inspect(c.starts))
    assert_true(c.g.members.ag.session_id == "agy-conv-1" and not c.g.members.ag.resume_id, "fresh session")
    assert_true(vim.iter(c.g.members.ag.blocks):any(function(block)
      return block.kind == "notice" and block.level == "warn"
        and block.text == "The earlier session could not be copied. This is a new one, which gets the messages of the topic."
    end), "the fresh agent log explains why the session was not copied")
    c.done("ag", "AG FORK")
    assert_true(h.g.members.ag.session_id == ids.ag and ids.ag == "agy-source", "source session unchanged")
    lacks(table.concat(vim.fn.readfile(h.g:path()), "\n"), "AG FORK")

    -- A custom command cannot copy its session, so the agent gets the messages of its topic.
    p = c.say("@cl go on", 1)
    has(p, "FIRST")
    has(p, "CL ONE")
    assert_true(c.starts[#c.starts].resume == nil, "never the session of the source")

    -- After a restart, the fork has a session of its own.
    vim.api.nvim_buf_delete(c.v.buf, { force = true })
    vim.wait(30)
    c = capture(h, view_mod.open_channel({ cwd = h.cwd, channel = "try" }))
    lacks(c.say("@cx once more", 1), "copy of the channel")
    assert_true(c.starts[1].resume == ids.cx .. "-copy-t0" and not c.starts[1].fork_at, vim.inspect(c.starts[1]))
    assert_true(h.g.members.cx.session_id == ids.cx, "the source keeps its session")
  end)
end)

run_test("fork: of a fork, without a name, and of agents whose session must not go on", function()
  with_group(function(h)
    h.say("/add mock_codex:cx ONE")
    h.wait_prompt("cx", 1)
    h.done("cx", "A")
    local source = h.g.members.cx.session_id
    local first = fork(h, "/fork", "main-fork")
    local at = first.g._forks.cx.at
    vim.wait(20)
    h.v = first.v
    local second = fork(h, "/fork", "main-fork-fork")
    assert_true(second.g._forks.cx.id == source and second.g._forks.cx.at == at, vim.inspect(second.g._forks))

    second.g._stale.cx = true
    h.v = second.v
    local third = fork(h, "/fork clean", "clean")
    has(third.say("@cx hi", 1), "ONE")
    assert_true(third.starts[1].resume == nil, "a session that has read a recalled message is not copied")
  end)
end)

run_test("fork: each session of an agent is copied", function()
  with_group(function(h)
    h.say("/add mock_codex:cx ONE")
    h.wait_prompt("cx", 1)
    h.done("cx", "A")
    h.say("@cx TWO")
    h.wait_prompt("cx", 2)
    h.done("cx", "B")
    local ids = {}
    for key, member in pairs(h.g.members) do
      ids[key] = member.session_id
    end
    assert_true(vim.tbl_count(ids) == 2, vim.inspect(ids))
    local c = fork(h, "/fork both", "both")
    for key, id in pairs(ids) do
      assert_true((c.g._forks[key] or {}).id == id, key .. ": " .. vim.inspect(c.g._forks))
    end
  end)
end)

run_test("agy: a session is copied only if it has not gone on", function()
  local driver = require("huddle.drivers.agy").new
  local function start(id, at)
    local res
    local d = driver({
      cwd = "/tmp",
      provider_cfg = { cmd = { "python3", "-u", t.mock_cli, "agy" } },
    })
    d:start(id, function(err, info) res = { err = err, info = info } end, at)
    wait_for(function() return res end, 5000, "start")
    d:stop()
    return res
  end
  -- 2026-12-19T19:59:00Z in the mock
  local updated = 1797710340
  assert_true(start("agy-new", updated).info.session_id == "agy-new-copy", "copied")
  has(start("agy-new", updated - 60).err.message, "gone on since")
  has(start("agy-none", updated).err.message, "not found")
end)

run_test("claude: a session is copied as it was at the time of the fork", function()
  local claude = require("huddle.drivers.claude")
  local home = vim.fn.tempname()
  local dir = home .. "/.claude/projects/-w"
  vim.fn.mkdir(dir, "p")
  local function entry(kind, uuid, time)
    return vim.json.encode({ type = kind, uuid = uuid, timestamp = "2026-12-19T19:59:" .. time .. "Z", message = { role = kind, content = { { type = "text", text = uuid } } } })
  end
  vim.fn.writefile({ entry("user", "u1", "00.100"), entry("assistant", "a1", "01.200"), entry("user", "u2", "02.300"), entry("assistant", "a2", "03.400") }, dir .. "/s.jsonl")
  local old = vim.env.HOME
  vim.env.HOME = home
  local ok, err = pcall(function()
    local said = {}
    local d = claude.new({ cwd = "/w", provider_cfg = {}, on_event = function(ev) said[#said + 1] = ev.text end })
    local function args(time)
      return table.concat(d:_fork_args("s", "2026-12-19T19:59:" .. time .. "Z") or { "none" }, " ")
    end
    assert_true(args("09.000") == "--fork-session", args("09.000"))
    assert_true(args("02.300") == "--fork-session --resume-session-at a1", args("02.300"))
    assert_true(args("01.000") == "none", args("01.000"))
    d:_replay_transcript("s", "2026-12-19T19:59:02.300Z")
    assert_true(table.concat(said, " ") == "u1 a1", vim.inspect(said))
  end)
  vim.env.HOME = old
  vim.fn.delete(home, "rf")
  assert_true(ok, tostring(err))
end)

run_test("log: it has the commands of its agent, not those of the channel", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b hi")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    h.done("a", "ONE")
    h.done("b", "TWO")
    h.say("a note")
    local log = h.v._logs[h.g.members.a]
    local function labels(line)
      local res
      completion.get_completions(log.session, line, 0, #line, function(r) res = r end)
      wait_for(function() return res end, 5000, "completion")
      return vim.tbl_map(function(i) return i.label end, res.items)
    end
    local all = labels("/")
    for _, name in ipairs({ "/compact", "/model", "/review", "/clear" }) do
      assert_true(vim.tbl_contains(all, name), "missing " .. name)
    end
    for _, name in ipairs({ "/add", "/fork", "/channel", "/tasks", "/pin" }) do
      assert_true(not vim.tbl_contains(all, name), "unexpected " .. name)
    end
    assert_true(#labels("/channel m") == 0 and #labels("/cancel @") ~= 1 and #labels("/add mock_") == 0, "no arguments either")

    for _, text in ipairs({ "/add mock_codex", "/cancel", "/fork x", "/pin y" }) do
      refused(h, log, text, "is a command of the channel, not of mock_claude")
    end

    local function send(text, n)
      log:clear_prompt()
      log:append_prompt_text(text)
      log:submit()
      return h.wait_prompt("a", n)
    end
    -- The CLI gets the command alone, in the order of the messages; also one that has a name like that of the channel.
    assert_true(send("/compact keep the API", 2) == "/compact keep the API", h.prompts.a[2])
    send("later", 2)
    h.go_on("@a more")
    h.done("a", "COMPACTED")
    has(h.wait_prompt("a", 3), "a note")
    lacks(h.prompts.a[3], "/compact")
    h.done("a", "X")
    h.wait_prompt("a", 4)
    h.done("a", "Y")
    assert_true(send("/context", 5) == "/context", h.prompts.a[5])
    h.done("a", "CTX")
    has(h.text(), "COMPACTED")

    -- A path is not a command.
    has(send("/tmp/x is wrong", 6), "@a /tmp/x is wrong")
    h.done("a", "OK")

    -- What the agent has not read is not lost when the command was the last thing before a restart.
    h.say("another note")
    send("/compact", 7)
    h.done("a", "Z")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.prompts, h.finish = {}, {}
    h.open()
    h.go_on("@a go")
    has(h.wait_prompt("a", 1), "another note")
    h.done("a", "W")

    -- /clear is about this agent only.
    log = h.v._logs[h.g.members.a]
    log:append_prompt_text("/clear")
    log:submit()
    assert_true(vim.deep_equal(h.g.messages[#h.g.messages].fresh, { "a" }), "a starts again")
    has(h.text(), "COMPACTED")
  end)
end)

run_test("log: /clear clears the agent log view and keeps following its new session", function()
  with_group(function(h)
    h.say("/add mock_claude:a FIRST_Q")
    h.wait_prompt("a", 1)
    h.g.members.a:_on_event({ type = "usage", used = 123, size = 1000, cost = 0.01 })
    h.done("a", "FIRST_A")

    -- Open the agent's detail view and verify its history is rendered.
    local task1 = h.g.turn_of[h.g.blocks[#h.g.blocks].id]
    h.v:open_log(task1)
    local log = require("huddle.view").get(vim.api.nvim_get_current_buf())
    assert_true(log ~= nil and log.session == h.g.members.a, "opened live agent log")
    has(t.buf_text(log.buf), "FIRST_Q")
    has(t.buf_text(log.buf), "FIRST_A")

    -- /clear in the detail view clears the transcript immediately while keeping the channel's answer.
    log:append_prompt_text("/clear")
    log:submit()
    assert_true(vim.api.nvim_get_current_buf() == log.buf, "stay in log buffer")
    assert_true(#log.session.blocks == 0 and log.session.state == "stopped" and log.session.usage == nil, "fresh stopped session")
    lacks(t.buf_text(log.buf), "FIRST_Q")
    lacks(t.buf_text(log.buf), "FIRST_A")
    has(h.text(), "FIRST_A")

    -- Sending a new message in the cleared detail view runs in the same log buffer without old history.
    log:append_prompt_text("SECOND_Q")
    log:submit()
    local p2 = h.wait_prompt("a", 2)
    lacks(p2, "FIRST_Q")
    lacks(p2, "FIRST_A")
    h.done("a", "SECOND_A")
    assert_true(log.session == h.g.members.a, "log follows new session")
    has(t.buf_text(log.buf), "SECOND_Q")
    has(t.buf_text(log.buf), "SECOND_A")
    lacks(t.buf_text(log.buf), "FIRST_Q")
    lacks(t.buf_text(log.buf), "FIRST_A")

    -- Earlier pre-clear answer in the channel still opens its own old log, and /clear there switches to the cleared live log.
    h.v:show()
    h.v:open_log(task1)
    local old_log = require("huddle.view").get(vim.api.nvim_get_current_buf())
    assert_true(old_log ~= nil and old_log ~= log, "old answer opens its own log")
    has(t.buf_text(old_log.buf), "FIRST_A")
    lacks(t.buf_text(old_log.buf), "SECOND_A")

    old_log:append_prompt_text("/clear")
    old_log:submit()
    wait_for(function() return vim.api.nvim_get_current_buf() == log.buf end, 1000, "switches to cleared live log")
    assert_true(#log.session.blocks == 0, "live log cleared")
    lacks(t.buf_text(log.buf), "SECOND_A")
  end)
end)

run_test("fork: a failed copy leaves neither a partial channel nor a change to the source", function()
  with_group(function(h)
    h.say("source note")
    h.say("/about source description")
    local path = h.group.log_path(h.cwd, "copy")
    local before = vim.fn.readfile(h.g:path())
    local write, rename = vim.fn.writefile, vim.fn.rename
    for _, failure in ipairs({ "write", "rename" }) do
      local reached = false
      t.with_stubs(vim.fn, {
        writefile = function(lines, file, ...)
          if file == path .. ".tmp" and failure == "write" then
            reached = true
            write({ "partial" }, file)
            return -1
          end
          return write(lines, file, ...)
        end,
        rename = function(from, to)
          if to == path and failure == "rename" then
            reached = true
            return -1
          end
          return rename(from, to)
        end,
      }, function()
        local ok, err = h.g:fork("copy")
        assert_true(reached and not ok, failure)
        has(err, "could not write")
      end)
      assert_true(not vim.uv.fs_stat(path) and not vim.uv.fs_stat(path .. ".tmp"), "no partial copy")
      assert_true(not vim.uv.fs_stat(require("huddle.channel_meta").path(path)), "no metadata")
      assert_true(vim.deep_equal(vim.fn.readfile(h.g:path()), before), "source preserved")
    end
    assert_true(h.g:fork("copy"))
    has(table.concat(vim.fn.readfile(path), "\n"), "source note")
  end)
end)
