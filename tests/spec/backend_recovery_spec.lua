local t = require("helpers")
local session = require("huddle.session")
local state = require("huddle.state")
local store = require("huddle.task_store")

local function rpc_client()
  local sent = {}
  local rpc = require("huddle.jsonrpc").new({ cmd = {}, jsonrpc_version = "2.0" })
  rpc._transport.send = function(_, line)
    sent[#sent + 1] = vim.json.decode(line)
    return true
  end
  return rpc, sent
end

t.run_test("jsonrpc: handler changes preserve omitted callbacks and disable explicit false", function()
  local rpc, sent = rpc_client()
  local calls = {}
  rpc:set_handlers({
    on_notification = function(method) calls[#calls + 1] = method end,
    on_stderr = function(line) calls[#calls + 1] = line end,
  })
  rpc:set_handlers({
    on_request = function(method, params, respond)
      calls[#calls + 1] = method
      respond(nil, { code = -32602, message = params.reason })
      respond("too late")
    end,
  })
  rpc:set_handlers(nil)
  rpc:_on_line('{"method":"before"}')
  rpc:_on_line('{"method":"validate","id":"a","params":{"reason":"bad"}}')
  rpc:set_handlers({ on_notification = false, on_request = false })
  rpc:_on_line('{"method":"after"}')
  rpc:_on_line('{"method":"validate","id":"b"}')
  rpc._transport._opts.on_stderr("still handled")
  assert(vim.deep_equal(calls, { "before", "validate", "still handled" }), vim.inspect(calls))
  assert(#sent == 2 and sent[2].id == "b" and sent[2].error.code == -32601)
  assert(vim.deep_equal(sent[1], { id = "a", jsonrpc = "2.0", error = { code = -32602, message = "bad" } }))
end)

t.run_test("jsonrpc: error response releases its timer once and a new timeout only affects later requests", function()
  local rpc, sent = rpc_client()
  local calls = {}
  local function record(err, result)
    calls[#calls + 1] = { err = err, result = result }
  end
  rpc:set_handlers({ request_timeout_ms = 10000 })
  rpc:request("first", {}, record)
  local first = sent[1].id
  local timer = assert(rpc._pending[first].timer)
  rpc:set_handlers({ request_timeout_ms = 1 })
  rpc:request("second", {}, record)
  local second = sent[2].id
  local short = assert(rpc._pending[second].timer)
  t.wait_for(function() return #calls > 0 end, 1000, "second request timeout")
  assert(short:is_closing() and not timer:is_closing() and not rpc._pending[second])
  assert(calls[1].err.code == -32001 and calls[1].err.message:find("second", 1, true))
  rpc:_on_line(vim.json.encode({ id = second, result = "late" }))
  local err = { code = 17, message = "failed", data = { reason = "bad input" } }
  local frame = vim.json.encode({ id = first, error = err })
  rpc:_on_line(frame)
  rpc:_on_line(frame)
  assert(timer:is_closing() and not next(rpc._pending))
  assert(#calls == 2 and vim.deep_equal(calls[2], { err = err }), vim.inspect(calls))
end)

t.run_test("transport: repeated start, write error and immediate shutdown with queued output", function()
  local pipe, exit, starts, closed, signal
  local received = {}
  local function record(line) received[#received + 1] = line end
  local transport = require("huddle.transport").new({
    cmd = { "stub" }, on_line = record, on_stderr = record, on_exit = function() record("exit") end,
  })
  starts = 0
  t.with_stubs(vim, { system = function(_, opts, on_exit)
    starts, pipe, exit = starts + 1, opts, on_exit
    return {
      write = function(_, data)
        if data ~= nil then error("broken pipe") end
        closed = true
      end,
      kill = function(_, sig) signal = sig end,
    }
  end }, function()
    assert(transport:start())
    assert(transport:start())
  end)
  assert(starts == 1 and transport:is_running())
  local ok, err = transport:send("payload")
  assert(not ok and err:find("broken pipe", 1, true))
  pipe.stdout(nil, "queued\ntail")
  pipe.stderr(nil, "warning\ntail")
  transport:kill_now()
  exit({ signal = 15 })
  t.wait_for(function() return received[#received] == "exit" end, 1000, "transport exit")
  assert(closed and signal == 15 and not transport:is_running())
  assert(not transport:send("late") and not transport:signal(9))
  assert(vim.deep_equal(received, { "exit" }), vim.inspect(received))
end)

-- Capture only this driver's callbacks, restoring the registry before starting it.
local function new_session(opts)
  local driver = {
    start = function(_, _, done) done(nil, {}) end,
    is_running = function() return true end,
    send_prompt = function() end,
    can_steer = function() return true end,
    steer = function() return true end,
  }
  local s, events
  t.with_stubs(require("huddle.drivers"), { get = function()
    return { new = function(config)
      events = config
      return driver
    end }
  end }, function()
    s = session.new("test_backend", { adapter = "fake", cmd = {} }, opts)
  end)
  return s, events
end

t.run_test("session: unknown and mismatched adapters discard warm clients exactly once", function()
  local count = 0
  local function warm()
    return { adapter = "other", discard = function() count = count + 1 end }
  end
  local unknown = session.new("missing", {}, { warm_client = warm() })
  unknown:start()
  assert(count == 1 and unknown.state == "error" and not unknown.driver)
  assert(unknown.blocks[1].text:find("Unknown CLI driver adapter: missing", 1, true))
  local _, events = new_session({ warm_client = warm() })
  assert(count == 2 and events.warm_client == nil)
  local matching = warm()
  matching.adapter = "fake"
  _, events = new_session({ warm_client = matching })
  assert(count == 2 and events.warm_client == matching)
end)

t.run_test("session: stopping during startup ignores cancellation and late replies after restart", function()
  local s, events = new_session()
  local starts, stops = {}, 0
  s.driver.start = function(_, _, done) starts[#starts + 1] = done end
  s.driver.stop = function()
    stops = stops + 1
    -- JSON-RPC fails pending requests synchronously during stop.
    if stops == 1 then starts[1]({ message = "CLI client stopped" }) end
  end
  s:start()
  s:stop()
  events.on_exit(0, 15, false)
  assert(s.state == "stopped" and stops == 1 and #s.blocks == 0, vim.inspect(s.blocks))
  s:start()
  s:stop()
  s:start()
  starts[2]({ message = "late cancellation" })
  assert(s.state == "starting" and stops == 2 and #s.blocks == 0)
  starts[3](nil, { session_id = "new" })
  assert(s.state == "idle" and s:is_started() and s.session_id == "new")
  s:stop()
end)

t.run_test("session: login failure includes the hint and shutdown preserves the startup error", function()
  local s, events = new_session({ auth_hint = "run test login" })
  local stops = 0
  s.driver.start = function(_, _, done) done({ message = "Login required" }) end
  s.driver.stop = function()
    stops = stops + 1
    events.on_exit(1, 0, false)
  end
  s:start()
  assert(stops == 1 and s.state == "error" and #s.blocks == 1)
  assert(s.blocks[1].level == "error" and s.blocks[1].text:find("Login required\nHint: run test login", 1, true))
end)

t.run_test("session: a crash cancels permissions and tools and drops waiting messages once", function()
  local s, events = new_session()
  s:start()
  assert(s:send_prompt("work"))
  events.on_event({ type = "tool_call", id = "read", status = "running" })
  local tool = s.blocks[#s.blocks]
  local replies = 0
  for i = 1, 2 do
    events.on_event({ type = "permission", respond = function(choice)
      assert(choice == nil)
      replies = replies + 1
    end })
  end
  local first, second = unpack(s.pending_permissions)
  local ok, _, msg = s:steer("follow up")
  assert(ok and msg.steer == "waiting")
  for i = 1, 12 do events.on_stderr("line " .. i) end
  events.on_exit(7, 0, false)
  local count = #s.blocks
  events.on_exit(7, 0, false)
  assert(#s.blocks == count and s.state == "stopped" and not s._turn_active and not s._started)
  assert(#s.pending_permissions == 0 and replies == 2 and first.perm_state == "cancelled" and second.perm_state == "cancelled")
  assert(tool.status == "cancelled" and tool.ended_ns >= tool.started_ns and msg.steer == "dropped")
  assert(#s.stderr_tail == 10 and s.stderr_tail[1] == "line 3" and s.stderr_tail[10] == "line 12")
  local notice = s.blocks[count]
  assert(notice.level == "error" and notice.text == "CLI process exited (code=7, signal=0)\n" .. table.concat(s.stderr_tail, "\n"))
end)

t.run_test("session: expected cancellation reports an informational exit even with a signal", function()
  local s, events = new_session()
  s:start()
  assert(s:send_prompt("work"))
  events.on_exit(0, 15, true)
  local notice = s.blocks[#s.blocks]
  assert(s.state == "stopped" and notice.level == "info" and notice.text:find("after cancel", 1, true))
end)

t.run_test("session: only the last running tool returns the session to thinking", function()
  local reason
  local s, events = new_session({ on_change = function(r) reason = r end })
  s:start()
  assert(s:send_prompt("work"))
  events.on_event({ type = "assistant_delta", text = "working" })
  for _, id in ipairs({ "a", "b" }) do
    events.on_event({ type = "tool_call", id = id, status = "running" })
  end
  local tool = s.blocks[#s.blocks]
  events.on_event({ type = "tool_call", id = "b", append_output = "part" })
  assert(reason == "tool_stream" and tool.raw_output == "part" and not tool.ended_ns)
  events.on_event({ type = "tool_call", id = "a", status = "completed" })
  assert(reason == "tool" and s.state == "streaming")
  events.on_event({ type = "tool_call", id = "b", status = "failed", append_output = " end" })
  assert(reason == "tool" and s.state == "thinking" and tool.ended_ns >= tool.started_ns and tool.raw_output == "part end")
end)

local function with_state(fn)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  state._reset_cache()
  local ok, err = pcall(t.with_stubs, require("huddle.util"), { state_dir = function() return dir end }, function()
    fn(dir .. "/state.json")
  end)
  state._reset_cache()
  vim.fn.delete(dir, "rf")
  if not ok then error(err, 0) end
end

t.run_test("session: before startup prompts and settings fail without touching the driver", function()
  local s = new_session()
  local ok, msg = s:send_prompt("work")
  assert(not ok and msg == "session is not ready" and #s.blocks == 0)
  local calls = 0
  local function check(err)
    calls = calls + 1
    assert(err.message == "session not ready")
  end
  s:apply_model("new", check)
  s:apply_mode("manual", check)
  s:apply_config_option("model", "new", check)
  assert(calls == 3 and not s.options_changed)
end)

t.run_test("session: only an accepted model change survives a restart", function()
  with_state(function()
    local s = new_session()
    s:start()
    local calls = 0
    s.driver.set_config_option = function(_, id, value, cb)
      assert(id == "model")
      if value == "good" then cb() else cb({ message = "unavailable" }) end
    end
    for _, value in ipairs({ "good", "bad" }) do
      s:apply_config_option("model", value, function(err)
        calls = calls + 1
        assert((err == nil) == (value == "good"))
      end)
      state._reset_cache()
      assert(state.get_last_model(s.provider_name) == "good")
    end
    local notice = s.blocks[#s.blocks]
    assert(calls == 2 and notice.level == "error" and notice.text:find("unavailable", 1, true))
    local _, events = new_session()
    assert(events.provider_cfg.model == "good")
  end)
end)

t.run_test("state: invalid model keys and values never write a file", function()
  with_state(function(path)
    for _, invalid in ipairs({ "", 0, false, {} }) do
      state.set_last_model(invalid, "model")
      state.set_last_model("test", invalid)
      assert(state.get_last_model(invalid) == nil)
    end
    assert(not vim.uv.fs_stat(path) and state.get_last_model("test") == nil)
  end)
end)

t.run_test("state: bad JSON and invalid model maps recover on the next valid write", function()
  with_state(function(path)
    for _, line in ipairs({ "{broken", "null", "[]", '{"last_models":1}', '{"last_models":{"test":false}}' }) do
      vim.fn.writefile({ line }, path)
      state._reset_cache()
      assert(state.get_last_model("test") == nil, line)
      state.set_last_model("test", "restored")
      state._reset_cache()
      assert(state.get_last_model("test") == "restored", line)
    end
  end)
end)

local function snapshot()
  return { version = 1, last_id = 0, tasks = {
    { name = "a", state = "running", provider = "mock_codex" },
    { name = "b", state = "queued", provider = "mock_codex", deps = { 1 } },
    { name = "c", state = "queued", provider = "mock_codex", deps = { 2 } },
  } }
end

t.run_test("task store: invalid snapshot versions, dependencies and metadata are preserved for recovery", function()
  local data = snapshot()
  local path = vim.fn.tempname()
  assert(store.save(path, {}, 0) and not vim.uv.fs_stat(path))
  assert(store.save(path, data.tasks, 0))
  assert(vim.deep_equal(assert(store.load(path)).tasks, data.tasks))
  for _, damage in ipairs({
    function(d) d.version = 2 end,
    function(d) d.last_id = -1 end,
    function(d) d.last_id = 1.5 end,
    function(d) d.tasks[1].deps = { 1 } end,
    function(d) d.tasks[1].deps = { 3 } end,
    function(d) d.tasks[1].dropped_for = { 4 } end,
    function(d) d.tasks[1].session = { name = "a", id = "id", read_msgs = { key = true } } end,
    function(d) d.tasks[1] = { name = "a", state = "over", outcome = "failed" } end,
  }) do
    local broken = vim.deepcopy(data)
    damage(broken)
    local line = vim.json.encode(broken)
    vim.fn.writefile({ line }, path)
    local loaded, foreign, kept = store.load(path)
    assert(not loaded and not foreign and kept == path .. ".broken", line)
    assert(not vim.uv.fs_stat(path) and vim.fn.readfile(kept)[1] == line)
    vim.fn.delete(kept)
  end
end)

t.run_test("task store: a live foreign socket protects the snapshot from deletion and replacement", function()
  local path, data = vim.fn.tempname(), snapshot()
  data.pid = vim.fn.getpid() + 1
  for _, endpoint in ipairs({ { "pipe", "/tmp/test.sock" }, { "tcp", "127.0.0.1:1234" } }) do
    data.server = endpoint[2]
    local line = vim.json.encode(data)
    vim.fn.writefile({ line }, path)
    local opened, closed = 0, 0
    t.with_stubs(vim.uv, { kill = function(pid, sig)
      assert(pid == data.pid and sig == 0)
      return 0
    end }, function()
      t.with_stubs(vim.fn, {
        sockconnect = function(kind, server)
          assert(kind == endpoint[1] and server == data.server)
          opened = opened + 1
          return 90 + opened
        end,
        chanclose = function(channel)
          closed = closed + 1
          assert(channel == 90 + closed)
        end,
      }, function()
        local loaded, foreign = store.load(path)
        assert(foreign and vim.deep_equal(loaded, data))
        for _, tasks in ipairs({ {}, data.tasks }) do
          local ok, blocked = store.save(path, tasks, 1)
          assert(not ok and blocked and vim.fn.readfile(path)[1] == line)
        end
      end)
    end)
    assert(opened == 3 and closed == 3)
  end
  vim.fn.delete(path)
end)

t.run_test("transport: read errors discard bad data, signals reach the process and CR tails precede exit", function()
  local pipe, exit, signal
  local events = {}
  local function record(kind, data) events[#events + 1] = { kind, data } end
  local tr = require("huddle.transport").new({
    cmd = { "stub" },
    on_line = function(line) record("out", line) end,
    on_stderr = function(line) record("err", line) end,
    on_exit = function(code, sig) record(code, sig) end,
  })
  t.with_stubs(vim, { system = function(_, opts, done)
    pipe, exit = opts, done
    return { kill = function(_, sig)
      if sig == 9 then error("gone") end
      signal = sig
    end }
  end }, function() assert(tr:start()) end)
  assert(tr:signal(2) and signal == 2 and not tr:signal(9))
  t.with_stubs(require("huddle.util"), { log = record }, function()
    pipe.stdout("EIO", "bad")
    pipe.stderr("EPIPE", "bad")
  end)
  pipe.stdout(nil, "result\r")
  pipe.stderr(nil, "warning\r")
  exit({ code = 3, signal = 2 })
  t.wait_for(function() return #events >= 5 end, 1000, "process tails")
  assert(vim.deep_equal(events, {
    { "stdout_err", "EIO" }, { "stderr_err", "EPIPE" }, { "out", "result" }, { "err", "warning" }, { 3, 2 },
  }), vim.inspect(events))
end)

t.run_test("transport: VimLeavePre closes each live process once and skips exited clients", function()
  -- Isolate the live set and never fire unrelated editor cleanup callbacks.
  local module = dofile(t.root .. "/lua/huddle/transport.lua")
  local cleanup, exits, killed, closed = nil, {}, {}, {}
  t.with_stubs(vim.api, {
    nvim_create_augroup = function() return 1 end,
    nvim_create_autocmd = function(event, opts)
      assert(event == "VimLeavePre" and not cleanup)
      cleanup = opts.callback
    end,
  }, function()
    t.with_stubs(vim, { system = function(cmd, _, exit)
      local name = cmd[1]
      exits[name] = exit
      return {
        kill = function(_, sig) killed[name] = (killed[name] or 0) + sig end,
        write = function(_, data) if data == nil then closed[name] = (closed[name] or 0) + 1 end end,
      }
    end }, function()
      for _, name in ipairs({ "one", "two", "done" }) do
        assert(module.new({ cmd = { name } }):start())
      end
    end)
  end)
  exits.done({})
  cleanup()
  cleanup()
  assert(vim.deep_equal(killed, { one = 15, two = 15 }) and vim.deep_equal(closed, { one = 1, two = 1 }))
end)

t.run_test("session: resume publishes discovery data, title changes and tagged notices", function()
  local infos = 0
  local s, e = new_session({ on_change = function(reason) if reason == "info" then infos = infos + 1 end end })
  s.driver.start = function(_, id, done, fork_at)
    assert(id == "original" and fork_at == 42)
    done(nil, { session_id = "copy", title = "old", modes = { currentModeId = "ask" },
      commands = { { name = "compact" } }, skills = { { name = "demo" } }, skills_loaded = true })
  end
  s:start("original", 42)
  assert(s.session_id == "copy" and s.title == "old" and s:mode_label() == "ask")
  assert(s.commands[1].name == "compact" and s.skills[1].name == "demo" and s.skills_loaded)
  e.on_event(false)
  for _ = 1, 2 do e.on_event({ type = "session", title = "renamed" }) end
  assert(s.title == "renamed" and infos == 1)
  e.on_event({ type = "notice", text = "quota", tag = "limit", level = "warn" })
  local n = s.blocks[#s.blocks]
  assert(n.kind == "notice" and n.tag == "limit" and n.level == "warn" and n.text == "quota")
  assert(not s:toggle_block(n.id))
end)

t.run_test("session: thought chunks stay with their parent, plan revisions stay in their turn", function()
  local s, e = new_session()
  local finish
  s.driver.send_prompt = function(_, _, done) finish = done end
  s:start()
  assert(s:send_prompt("first"))
  for _, parent in ipairs({ "a", "a", "b" }) do
    e.on_event({ type = "thought_delta", parent_id = parent, text = parent })
  end
  assert(#s.blocks == 3 and s.blocks[2].text == "aa" and s.blocks[3].text == "b" and s.blocks[3].parent_id == "b")
  local function plan(text) e.on_event({ type = "plan", entries = { { text = text } } }) end
  plan("v1")
  local first = s.blocks[4]
  e.on_event({ type = "assistant_delta", text = "reply" })
  plan("v2")
  assert(#s.blocks == 5 and s.blocks[4] == first and first.entries[1].text == "v2")
  finish()
  assert(s:send_prompt("second"))
  plan("new")
  assert(#s.blocks == 7 and s.blocks[7].entries[1].text == "new" and first.entries[1].text == "v2")
end)

t.run_test("session: late tool metadata and completion update a single tool and permission replies are final", function()
  local s, e = new_session()
  s:start()
  assert(s:send_prompt("test"))
  e.on_event({ type = "tool_call", id = "t", status = "queued" })
  local tool = s.blocks[2]
  assert(not tool.started_ns)
  e.on_event({ type = "tool_call", id = "t", status = "running", parent_id = "worker", content = { "result" } })
  assert(tool.started_ns and not tool.ended_ns and tool.parent_id == "worker" and tool.content[1] == "result")
  e.on_event({ type = "tool_call", id = "t", status = "failed", exit_code = 17 })
  assert(#s.blocks == 2 and tool.exit_code == 17 and tool.ended_ns >= tool.started_ns)
  local answers = {}
  e.on_event({ type = "permission", respond = function(opt) answers[#answers + 1] = opt and opt.optionId or false end })
  local block = s.pending_permissions[1]
  s:resolve_permission(block, { optionId = "allow" })
  s:reject_permission(block, "late")
  s:resolve_permission(block)
  assert(vim.deep_equal(answers, { "allow" }) and block.chosen_label == "allow" and #s._reject_reasons == 0)
end)

t.run_test("session: rejected prompts leave history alone and streamed failures keep their error code", function()
  local s, e = new_session()
  local finish
  s.driver.send_prompt = function(_, _, done) assert(not finish) finish = done end
  s:start()
  s:cancel()
  local function rejected(method, input, expected)
    local ok, err = method(s, input)
    assert(not ok and err == expected, tostring(err))
  end
  rejected(s.send_prompt, "  ", "prompt is empty")
  s.driver.is_running = function() return false end
  rejected(s.send_prompt, "offline", "CLI process is not running")
  s.driver.is_running = function() return true end
  assert(s:send_prompt("accepted"))
  rejected(s.send_prompt, "again", "turn already in progress (press cancel first)")
  rejected(s.steer, "\n", "prompt is empty")
  assert(vim.deep_equal(s.input_history, { "accepted" }) and #s.blocks == 1)
  e.on_event({ type = "assistant_delta", text = "out of quota" })
  finish({ message = "out of quota", code = 429 })
  assert(#s.blocks == 3 and s.blocks[3].text == "Prompt failed (code=429)" and s.last_outcome == "failed")
end)

t.run_test("session: direct mode and model callbacks report failures without persisting rejected choices", function()
  with_state(function()
    local s = new_session()
    s:start()
    local failure = { message = "denied" }
    for _, key in ipairs({ "mode", "model" }) do
      local requests, replies = {}, {}
      s.driver["set_" .. key] = function(_, value, cb)
        requests[#requests + 1] = value
        if value == "bad" then cb(failure) else cb() end
      end
      for _, value in ipairs({ "ok", "bad" }) do
        s["apply_" .. key](s, value, function(err) replies[#replies + 1] = err or true end)
      end
      assert(vim.deep_equal(requests, { "ok", "bad" }) and #replies == 2 and replies[1] == true and replies[2] == failure)
      local notice = s.blocks[#s.blocks]
      assert(notice.level == "error" and notice.text:find("Failed to set " .. key .. ": denied", 1, true))
      state._reset_cache()
      local saved = state.get_last_model(s.provider_name)
      assert((key == "mode" and saved == nil) or (key == "model" and saved == "ok"))
    end
  end)
end)

t.run_test("state: persistence failures keep in-memory choices and preserve the last readable file", function()
  with_state(function(path)
    t.with_stubs(require("huddle.util"), { state_dir = function() error("no state directory") end }, function()
      assert(not state.get_last_model("a"))
      state.set_last_model("a", "cached")
      assert(state.get_last_model("a") == "cached")
    end)
    assert(not vim.uv.fs_stat(path))
    state.set_last_model("b", "saved")
    t.with_stubs(vim.json, { encode = function() error("encode failed") end }, function()
      state.set_last_model("b", "unsaved")
    end)
    assert(state.get_last_model("b") == "unsaved")
    state._reset_cache()
    assert(state.get_last_model("b") == "saved" and state.get_last_model("a") == "cached")
  end)
end)

t.run_test("usage: partial updates retain context, sum requests and reset turn totals at the next prompt", function()
  local s, e = new_session()
  local finish
  s.driver.send_prompt = function(_, _, done) finish = done end
  s:start()
  assert(s:send_prompt("first"))
  e.on_event({ type = "usage", used = 50, size = 100, turn = { input = 40, cached = 10, output = 10, cost = 1 } })
  e.on_event({ type = "usage", cost = 3, turn = { input = 30, cached = 20, output = 5 } })
  finish()
  assert(vim.deep_equal(s.usage, { used = 50, size = 100, cost = 3 }))
  local total = { input = 70, cached = 30, output = 15, cost = 1, partial = true }
  assert(vim.deep_equal(s.blocks[1].usage, total))
  assert(s:send_prompt("second"))
  assert(s.turn_usage == nil)
  e.on_event({ type = "usage", used = 0 })
  finish()
  assert(vim.deep_equal(s.usage, { used = 0, size = 100, cost = 3 }))
  assert(not s.blocks[2].usage and vim.deep_equal(s.blocks[1].usage, total))
end)

t.run_test("state: saving provider selection creates missing directories and keeps another editor's model", function()
  with_state(function(path)
    local dir = vim.fn.fnamemodify(path, ":h") .. "/new"
    t.with_stubs(require("huddle.util"), { state_dir = function() return dir end }, function()
      state.set_disabled_providers({ "mock_agy" })
      local file = dir .. "/state.json"
      local data = vim.json.decode(vim.fn.readfile(file)[1])
      assert(vim.deep_equal(data.disabled_providers, { "mock_agy" }))
      data.last_models = { other = "external" }
      vim.fn.writefile({ vim.json.encode(data) }, file)
      state.set_disabled_providers({})
      state._reset_cache()
      assert(state.get_last_model("other") == "external" and #state.get_disabled_providers() == 0)
      assert(vim.json.decode(vim.fn.readfile(file)[1]).disabled_providers == nil)
    end)
  end)
end)
