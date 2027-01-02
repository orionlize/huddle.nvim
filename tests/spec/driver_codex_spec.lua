---Protocol, fork, filtering, steer/cancel race, and item tests for huddle.drivers.codex.
local t = require("helpers")
local codex = require("huddle.drivers.codex")
local jsonrpc = require("huddle.jsonrpc")

local root = t.root
local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

local function make_rpc_stub(responder)
  local calls, notifies, stopped = {}, {}, 0
  local running = true
  local rpc = {
    start = function() return true end,
    is_running = function() return running end,
    request = function(_, method, params, cb)
      calls[#calls + 1] = { method = method, params = params, cb = cb }
      if responder then
        responder(method, params, cb)
      end
    end,
    notify = function(_, method, params)
      notifies[#notifies + 1] = { method = method, params = params }
    end,
    stop = function()
      running = false
      stopped = stopped + 1
    end,
  }
  return rpc, calls, notifies, function() return stopped end
end

run_test("codex: thread/fork fails cleanly on thread/read error or when no turn precedes fork_at", function()
  for _, case in ipairs({
    { read_err = { message = "read failed" }, read_res = nil, want = "read failed" },
    { read_err = nil, read_res = { thread = { turns = { { id = "t1", startedAt = 200 } } } }, want = "had no turn yet" },
    { read_err = nil, read_res = { thread = { turns = {} } }, want = "had no turn yet" },
  }) do
    local rpc, calls = make_rpc_stub(function(method, _, cb)
      if method == "initialize" then
        cb(nil, {})
      elseif method == "model/list" then
        cb(nil, { data = {} })
      elseif method == "thread/read" then
        cb(case.read_err, case.read_res)
      else
        error("unexpected method: " .. method)
      end
    end)
    with_stubs(jsonrpc, { new = function() return rpc end }, function()
      local drv = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
      local got_err, got_info
      drv:start("th-1", function(e, i) got_err, got_info = e, i end, 200.9)
      assert_true(got_info == nil and got_err and got_err.message:find(case.want, 1, true) ~= nil, vim.inspect({ got_err, calls }))
      local methods = vim.tbl_map(function(c) return c.method end, calls)
      assert_true(not vim.tbl_contains(methods, "thread/fork"), "must not call thread/fork: " .. vim.inspect(methods))
    end)
  end
end)

run_test("codex: filters cross-thread notifications and stale turn/completed events", function()
  local events = {}
  local rpc = make_rpc_stub()
  local drv = codex.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  drv._rpc = rpc
  drv._thread_id = "th-main"
  drv._active_turn_id = "turn-2"
  local done_calls = 0
  drv._active_turn_cb = function() done_calls = done_calls + 1 end

  -- Notification for another thread must be ignored
  drv:_on_notification("item/agentMessage/delta", { threadId = "th-other", itemId = "m1", delta = "WRONG" })
  drv:_on_notification("turn/completed", { threadId = "th-other", turn = { id = "turn-2", status = "completed" } })
  -- Stale turn/completed for current thread must also be ignored
  drv:_on_notification("turn/completed", { threadId = "th-main", turn = { id = "turn-1", status = "completed" } })
  assert_true(#events == 0 and done_calls == 0 and drv._active_turn_cb ~= nil, vim.inspect({ events, done_calls }))

  -- Matching thread and turn completes normally
  drv:_on_notification("item/agentMessage/delta", { threadId = "th-main", itemId = "m2", delta = "RIGHT" })
  drv:_on_notification("turn/completed", { threadId = "th-main", turn = { id = "turn-2", status = "completed" } })
  assert_true(#events == 1 and events[1].text == "RIGHT" and done_calls == 1, vim.inspect({ events, done_calls }))
end)

run_test("codex: holds steer before turn/start confirms, cancels on confirm, and cancels cleanly during _between_turns", function()
  -- 1. Steer held before turn/start confirms -> sent as soon as turn.id arrives
  local rpc, calls = make_rpc_stub()
  local drv = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
  drv._rpc, drv._thread_id = rpc, "th-1"
  local results = {}
  drv:send_prompt("hello", function(e, r) results[#results + 1] = { err = e, res = r } end)
  assert_true(#calls == 1 and calls[1].method == "turn/start", vim.inspect(calls))
  assert_true(drv:steer("extra", "blk_1"))
  assert_true(#calls == 1, "turn/steer must wait for turn.id")
  -- Confirm turn/start
  calls[1].cb(nil, { turn = { id = "t-10" } })
  assert_true(#calls == 2 and calls[2].method == "turn/steer" and calls[2].params.expectedTurnId == "t-10" and calls[2].params.clientUserMessageId == "blk_1", vim.inspect(calls[2]))

  -- 2. turn/completed arrives while turn/steer is still in flight -> _between_turns = true; cancel() resolves immediately
  drv:_on_notification("turn/completed", { threadId = "th-1", turn = { id = "t-10", status = "completed" } })
  assert_true(drv._between_turns == true and #results == 0, "waiting on in-flight steer")
  drv:cancel()
  assert_true(#results == 1 and results[1].err == nil and results[1].res.stop_reason == "cancelled", vim.inspect(results))
  assert_true(drv._between_turns == false, "_between_turns cleared")
  -- Late turn/steer response must be ignored
  calls[2].cb({ message = "too late" }, nil)
  assert_true(#results == 1, "late steer reply must not double-invoke callback")

  -- 3. cancel() called BEFORE turn/start confirms -> dispatches turn/interrupt immediately on confirm and skips held steers
  local rpc2, calls2 = make_rpc_stub()
  local drv2 = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
  drv2._rpc, drv2._thread_id = rpc2, "th-2"
  drv2:send_prompt("hello", function() end)
  assert_true(drv2:steer("held-steer", "blk_2"))
  drv2:cancel()
  assert_true(#calls2 == 1, "interrupt must wait until turn.id is known")
  calls2[1].cb(nil, { turn = { id = "t-20" } })
  assert_true(#calls2 == 2 and calls2[2].method == "turn/interrupt" and calls2[2].params.turnId == "t-20", vim.inspect(calls2))
end)

run_test("codex: error willRetry, turn/start error, item types, unsupported request, requestUserInput, config errors, and effort precedence", function()
  local events = {}
  local rpc, calls = make_rpc_stub()
  local drv = codex.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  drv._rpc, drv._thread_id = rpc, "th-1"

  -- 1. error notification with willRetry=true vs false + turn/completed failed
  drv:_on_notification("error", { error = { message = "rate limit" }, willRetry = true })
  assert_true(events[#events].type == "notice" and events[#events].level == "warn" and events[#events].text:find("Retrying: rate limit", 1, true) ~= nil, vim.inspect(events[#events]))
  local failed_err
  drv._active_turn_cb = function(e) failed_err = e end
  drv:_on_notification("error", { error = { message = "fatal server error" }, willRetry = false })
  drv:_on_notification("turn/completed", { turn = { status = "failed" } })
  assert_true(failed_err and failed_err.message == "fatal server error", vim.inspect(failed_err))

  -- turn.error.message overrides cached _last_error_msg
  failed_err = nil
  drv._active_turn_cb = function(e) failed_err = e end
  drv:_on_notification("error", { error = { message = "older" }, willRetry = false })
  drv:_on_notification("turn/completed", { turn = { status = "failed", error = { message = "explicit turn error" } } })
  assert_true(failed_err and failed_err.message == "explicit turn error", vim.inspect(failed_err))

  -- turn/start RPC error clears state and reports once
  local start_err
  drv:send_prompt("hi", function(e) start_err = e end)
  calls[#calls].cb({ message = "start rejected" }, nil)
  assert_true(start_err and start_err.message == "start rejected" and drv._active_turn_cb == nil, vim.inspect(start_err))

  -- 2. Uncovered _handle_item types and streaming dedup
  events = {}
  drv._opts.on_event = function(ev) events[#events + 1] = ev end
  drv._streamed_items["streamed-1"] = true
  drv:_handle_item({ id = "streamed-1", type = "agentMessage", text = "DUP" }, true, false)
  drv:_handle_item({ id = "unstreamed-1", type = "agentMessage", text = "FALLBACK" }, true, false)
  drv:_handle_item({ id = "r-1", type = "reasoning", content = { { text = "DEEP THOUGHT" } } }, true, false)
  drv:_handle_item({
    id = "fc-del",
    type = "fileChange",
    status = "completed",
    changes = {
      { path = root .. "/gone.lua", kind = { type = "delete" }, diff = "old body\n" },
      { path = root .. "/new.lua", kind = "add", diff = "new body\n" },
    },
  }, true, false)
  drv:_handle_item({ id = "ws-1", type = "webSearch", query = "lua 5.1", action = { q = "lua" } }, false, false)
  drv:_handle_item({ id = "iv-1", type = "imageView", path = root .. "/img.png", status = "completed" }, true, false)
  drv:_handle_item({ id = "ig-1", type = "imageGeneration", prompt = "a cat", status = "completed", result = "ok" }, true, false)
  drv:_handle_item({ id = "cc-1", type = "contextCompaction" }, true, false)
  drv:_handle_item({ id = "pl-1", type = "plan", text = "Plan text" }, true, false)
  drv:_handle_item({ id = "mcp-err", type = "mcpToolCall", server = "gh", tool = "pr", status = "failed", error = { msg = "403" } }, true, false)

  assert_true(not vim.iter(events):any(function(ev) return ev.text == "DUP" end), "streamed agentMessage must not duplicate")
  assert_true(vim.iter(events):any(function(ev) return ev.type == "assistant_delta" and ev.text == "FALLBACK" end), "unstreamed agentMessage")
  assert_true(vim.iter(events):any(function(ev) return ev.type == "thought_delta" and ev.text == "DEEP THOUGHT" end), "unstreamed reasoning")
  local fc = vim.iter(events):find(function(ev) return ev.id == "fc-del" end)
  assert_true(fc and fc.content[1].whole and fc.content[1].deleted and fc.content[1].oldText == "old body\n", vim.inspect(fc))
  assert_true(fc.content[2].whole and not fc.content[2].deleted and fc.content[2].newText == "new body\n", vim.inspect(fc))
  assert_true(vim.iter(events):any(function(ev) return ev.id == "ws-1" and ev.status == "in_progress" and ev.tool_kind == "read" end), "webSearch")
  assert_true(vim.iter(events):any(function(ev) return ev.id == "iv-1" and ev.title == "image_view img.png" end), "imageView")
  assert_true(vim.iter(events):any(function(ev) return ev.id == "ig-1" and ev.title == "image_generation: a cat" end), "imageGeneration")
  assert_true(vim.iter(events):any(function(ev) return ev.type == "notice" and ev.tag == "compaction" end), "contextCompaction")
  assert_true(vim.iter(events):any(function(ev) return ev.type == "assistant_delta" and ev.text == "Plan text" end), "plan item")
  assert_true(vim.iter(events):any(function(ev) return ev.id == "mcp-err" and ev.status == "failed" and ev.raw_output.msg == "403" end), "mcpToolCall error")

  -- 3. Unsupported server request returns -32601; requestUserInput handles array answers, string options, and cancel
  local req_res, req_err
  drv:_on_server_request("unknown/method", {}, function(r, e) req_res, req_err = r, e end)
  assert_true(req_res == nil and req_err and req_err.code == -32601, vim.inspect({ req_res, req_err }))

  local q_ev, q_reply
  drv._opts.on_event = function(ev) q_ev = ev end
  drv:_on_server_request("item/tool/requestUserInput", {
    questions = { { id = "q1", question = "Pick", options = { "A", "B" } } },
  }, function(r) q_reply = r end)
  assert_true(q_ev.type == "question" and q_ev.questions[1].options[1].label == "A", vim.inspect(q_ev))
  q_ev.respond({ answers = { q1 = { "A", "B" } } })
  assert_true(vim.deep_equal(q_reply, { answers = { q1 = { answers = { "A", "B" } } } }), vim.inspect(q_reply))
  q_reply = nil
  q_ev.respond(nil)
  assert_true(vim.json.encode(q_reply) == '{"answers":{}}', vim.inspect(q_reply))

  -- 4. set_mode / set_config_option validation
  local m_err, c_err, e_err
  drv:set_mode("bogus", function(e) m_err = e end)
  drv:set_config_option("bogus", "x", function(e) c_err = e end)
  drv:set_config_option("effort", "xhigh", function(e) e_err = e or false end)
  assert_true(m_err and m_err.message:find("unknown codex mode", 1, true) ~= nil, vim.inspect(m_err))
  assert_true(c_err and c_err.message:find("unsupported config option", 1, true) ~= nil, vim.inspect(c_err))
  assert_true(e_err == false and drv._effort == "xhigh", vim.inspect(drv._effort))

  -- 5. list_model_choices cleans up rpc on start/initialize/model_list errors
  for _, fail_at in ipairs({ "start", "initialize", "model/list" }) do
    local rpc_m, _, _, stop_count = make_rpc_stub(function(method, _, cb)
      if method == fail_at then
        cb({ message = fail_at .. " boom" })
      elseif method == "initialize" then
        cb(nil, {})
      end
    end)
    if fail_at == "start" then
      rpc_m.start = function() return false, "spawn failed" end
    end
    local cb_count, got_e = 0, nil
    with_stubs(jsonrpc, { new = function() return rpc_m end }, function()
      codex.list_model_choices({ cmd = { "codex" } }, root, function(e) cb_count, got_e = cb_count + 1, e end)
    end)
    assert_true(cb_count == 1 and stop_count() == 1 and got_e and got_e.message:find(fail_at == "start" and "spawn failed" or (fail_at .. " boom"), 1, true) ~= nil, fail_at .. ": " .. vim.inspect(got_e))
  end

  -- 6. Effort precedence: thread/start keeps pcfg.effort; thread/resume uses server reasoningEffort unless chosen_options.effort is set
  local function start_effort(pcfg, resume_id)
    local rpc_e = make_rpc_stub(function(method, _, cb)
      if method == "initialize" then cb(nil, {})
      elseif method == "model/list" then cb(nil, { data = {} })
      elseif method == "thread/start" or method == "thread/resume" then
        cb(nil, { thread = { id = "t1" }, model = "gpt-5", reasoningEffort = "low" })
      end
    end)
    local d
    with_stubs(jsonrpc, { new = function() return rpc_e end }, function()
      d = codex.new({ cwd = root, provider_cfg = pcfg, on_event = function() end })
      d:start(resume_id, function() end)
    end)
    return d._effort
  end
  assert_true(start_effort({ effort = "high" }, nil) == "high", "thread/start must keep configured effort")
  assert_true(start_effort({ effort = "high" }, "t1") == "low", "thread/resume keeps server reasoningEffort when chosen_options.effort is unset")
  assert_true(start_effort({ effort = "high", chosen_options = { effort = "xhigh" } }, "t1") == "high", "thread/resume respects chosen_options.effort presence")
end)

run_test("codex: stop cancels active turn once and unexpected exit fails active turn and fires on_exit", function()
  -- 1. stop() during active turn resolves callback once with cancelled and stops rpc
  local rpc, _, _, stop_count = make_rpc_stub()
  local drv = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
  drv._rpc, drv._thread_id = rpc, "th-stop"
  local results = {}
  drv:send_prompt("work", function(e, r) results[#results + 1] = { err = e, res = r } end)
  drv:stop()
  drv:stop()
  assert_true(stop_count() == 1 and #results == 1 and results[1].err == nil and results[1].res.stop_reason == "cancelled", vim.inspect(results))

  -- 2. Unexpected process exit during active turn fails turn with code/signal and calls on_exit once
  local captured_opts
  local exits, turn_results = {}, {}
  local rpc2 = make_rpc_stub(function(method, _, cb)
    if method == "initialize" then cb(nil, {})
    elseif method == "model/list" then cb(nil, { data = {} })
    elseif method == "thread/start" then cb(nil, { thread = { id = "th-crash" } })
    end
  end)
  with_stubs(jsonrpc, {
    new = function(opts)
      captured_opts = opts
      return rpc2
    end,
  }, function()
    local d = codex.new({
      cwd = root,
      provider_cfg = {},
      on_event = function() end,
      on_exit = function(code, signal, expected)
        exits[#exits + 1] = { code = code, signal = signal, expected = expected }
      end,
    })
    d:start(nil, function() end)
    d:send_prompt("boom", function(e, r) turn_results[#turn_results + 1] = { err = e, res = r } end)
    captured_opts.on_exit(137, 9)
  end)
  assert_true(#turn_results == 1 and turn_results[1].err and turn_results[1].err.message:find("code=137, signal=9", 1, true) ~= nil, vim.inspect(turn_results))
  assert_true(#exits == 1 and vim.deep_equal(exits[1], { code = 137, signal = 9, expected = false }), vim.inspect(exits))
end)

run_test("codex: thread/started, thread/name/updated, skill punctuation trim, model_choices, and config delegation", function()
  local events = {}
  local drv = codex.new({ cwd = root, provider_cfg = { args = { "--verbose" } }, on_event = function(ev) events[#events + 1] = ev end })
  assert_true(drv:supports_resume() and drv:supports_list_sessions(), "capability flags")

  -- thread/started and thread/name/updated notifications
  drv:_on_notification("thread/started", { thread = { id = "th-99", name = "Initial Title" } })
  drv:_on_notification("thread/name/updated", { threadId = "th-99", threadName = "Renamed Title" })
  assert_true(drv._thread_id == "th-99", tostring(drv._thread_id))
  assert_true(events[1].type == "session" and events[1].session_id == "th-99" and events[1].title == "Initial Title", vim.inspect(events[1]))
  assert_true(events[2].type == "session" and events[2].title == "Renamed Title", vim.inspect(events[2]))

  -- extract_skill_inputs trims trailing punctuation (., :)
  drv._skills = { { name = "huddle-role", path = "/tmp/huddle-role/SKILL.md", enabled = true } }
  local inp = drv:_build_input("Check $huddle-role. Please")
  assert_true(#inp == 2 and inp[2].type == "skill" and inp[2].name == "huddle-role", vim.inspect(inp))

  -- model_choices & default model selection when _model is nil + set_config_option mode/model delegation
  drv._raw_models = { { id = "m1", displayName = "Model 1", isDefault = true }, { id = "m2", displayName = "Model 2" } }
  assert_true(#drv:model_choices() == 2 and drv:model_choices()[1].is_default, vim.inspect(drv:model_choices()))
  local payload = drv:_build_config_payload()
  assert_true(payload.models.currentModelId == "m1", vim.inspect(payload.models))

  local m_err, mod_err
  drv:set_config_option("mode", "read-only", function(e) m_err = e or false end)
  drv:set_config_option("model", "m2", function(e) mod_err = e or false end)
  assert_true(m_err == false and drv._mode == "read-only" and mod_err == false and drv._model == "m2", vim.inspect({ m_err, drv._mode, mod_err, drv._model }))

  -- normalize_status fallback & join_text_parts string/string-array via replay
  events = {}
  drv._opts.on_event = function(ev) events[#events + 1] = ev end
  drv:_handle_item({ id = "u1", type = "userMessage", content = "raw string user" }, true, true)
  drv:_handle_item({ id = "u2", type = "userMessage", content = { "line1", "line2" } }, true, true)
  drv:_handle_item({ id = "c1", type = "commandExecution", command = "ls", status = "unknownStatus" }, false, false)
  assert_true(events[1].text == "raw string user" and events[2].text == "line1\nline2" and events[3].status == "pending", vim.inspect(events))
end)

run_test("codex: start, send_prompt, and live/cold list_sessions error paths and args passthrough", function()
  -- 1. Not-running guards for send_prompt and live list_sessions
  local drv = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
  local sp_err, ls_err
  drv:send_prompt("hi", function(e) sp_err = e end)
  drv:list_sessions(root, function(e) ls_err = e end)
  assert_true(sp_err and sp_err.message:find("not ready", 1, true) ~= nil, vim.inspect(sp_err))
  assert_true(ls_err and ls_err.message:find("not running", 1, true) ~= nil, vim.inspect(ls_err))

  -- Live list_sessions RPC error
  drv._rpc = make_rpc_stub(function(method, _, cb)
    if method == "thread/list" then cb({ message = "list err" }) end
  end)
  drv:list_sessions(root, function(e) ls_err = e end)
  assert_true(ls_err and ls_err.message == "list err", vim.inspect(ls_err))

  -- 2. start() passes cfg.args, handles rpc:start fail, thread/start error, and thread/resume id fallback
  local captured_cmd
  local rpc_fail_start = make_rpc_stub()
  rpc_fail_start.start = function() return false, "no codex bin" end
  with_stubs(jsonrpc, {
    new = function(opts)
      captured_cmd = opts.cmd
      return rpc_fail_start
    end,
  }, function()
    local d = codex.new({ cwd = root, provider_cfg = { args = { "--flag", 7 } }, on_event = function() end })
    local err
    d:start(nil, function(e) err = e end)
    assert_true(err and err.message:find("no codex bin", 1, true) ~= nil, vim.inspect(err))
    assert_true(vim.tbl_contains(captured_cmd, "--flag") and vim.tbl_contains(captured_cmd, "7"), vim.inspect(captured_cmd))
  end)

  local rpc_thread_err = make_rpc_stub(function(method, _, cb)
    if method == "initialize" then cb(nil, {})
    elseif method == "model/list" then cb(nil, { data = {} })
    elseif method == "thread/start" then cb({ message = "thread failed" })
    end
  end)
  with_stubs(jsonrpc, { new = function() return rpc_thread_err end }, function()
    local d = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
    local err
    d:start(nil, function(e) err = e end)
    assert_true(err and err.message == "thread failed", vim.inspect(err))
  end)

  local rpc_resume_fallback = make_rpc_stub(function(method, _, cb)
    if method == "initialize" then cb(nil, {})
    elseif method == "model/list" then cb(nil, { data = {} })
    elseif method == "thread/resume" then cb(nil, { thread = {} })
    end
  end)
  with_stubs(jsonrpc, { new = function() return rpc_resume_fallback end }, function()
    local d = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
    local info
    d:start("resumed-id-fallback", function(_, i) info = i end)
    assert_true(info and info.session_id == "resumed-id-fallback", vim.inspect(info))
  end)

  -- 3. Cold M.list_sessions error paths: start, initialize, thread/list
  for _, fail_at in ipairs({ "start", "initialize", "thread/list" }) do
    local rpc_c, _, _, stop_count = make_rpc_stub(function(method, _, cb)
      if method == fail_at then cb({ message = fail_at .. " boom" })
      elseif method == "initialize" then cb(nil, {})
      end
    end)
    if fail_at == "start" then rpc_c.start = function() return false, "spawn err" end end
    local got_e
    with_stubs(jsonrpc, { new = function() return rpc_c end }, function()
      codex.list_sessions({ cmd = { "codex" } }, root, function(e) got_e = e end)
    end)
    assert_true(got_e ~= nil and (fail_at == "start" or stop_count() == 1), fail_at .. ": " .. vim.inspect(got_e))
  end
end)

local function make_pending_rpc_stub(fail_on_stop)
  local calls, notifies, pending = {}, {}, {}
  local running, stopped = true, 0
  local rpc = {
    start = function() return true end,
    is_running = function() return running end,
    request = function(_, method, params, cb)
      local entry = { method = method, params = params, cb = cb }
      calls[#calls + 1] = entry
      pending[#pending + 1] = entry
    end,
    notify = function(_, method, params)
      notifies[#notifies + 1] = { method = method, params = params }
    end,
    stop = function()
      running = false
      stopped = stopped + 1
      if fail_on_stop then
        local batch = pending
        pending = {}
        local failure
        for _, entry in ipairs(batch) do
          local ok, err = pcall(entry.cb, { message = "CLI client stopped" }, nil)
          if not ok and not failure then
            failure = err
          end
        end
        if failure then
          error(failure, 0)
        end
      end
    end,
  }
  local function pop_pending(method)
    for i, entry in ipairs(pending) do
      if entry.method == method then
        table.remove(pending, i)
        return entry.cb
      end
    end
    return nil
  end
  local function method_names()
    local out = {}
    for _, c in ipairs(calls) do
      out[#out + 1] = c.method
    end
    return out
  end
  return rpc, pop_pending, method_names, notifies, function() return stopped end
end

run_test("codex: an old RPC exit cannot end a restarted session's new turn", function()
  local old, pending = make_pending_rpc_stub(true)
  local current, reply = make_pending_rpc_stub(true)
  local exits, results = {}, {}
  with_stubs(jsonrpc, { new = function(opts)
    exits[#exits + 1] = opts.on_exit
    return #exits == 1 and old or current
  end }, function()
    local s = require("huddle.session").new("codex", {})
    s:start()
    pending("initialize")(nil, {})
    s:stop() -- model/list is pending, and the process exits later.
    s:start()
    reply("initialize")(nil, {})
    reply("model/list")({ message = "unavailable" })
    reply("thread/start")(nil, { thread = { id = "new" } })
    reply("skills/list")(nil, { data = {} })
    assert_true(s:send_prompt("work", function(err) results[#results + 1] = err or "ok" end))
    reply("turn/start")(nil, { turn = { id = "active" } })
    exits[1](0, 15)
    assert_true(#results == 0 and s.state == "thinking" and s:is_started(), vim.inspect(results))
    assert_true(s.session_id == "new" and s.driver._active_turn_id == "active")
    exits[2](137, 9)
    assert_true(#results == 1 and results[1].message:find("code=137, signal=9", 1, true), vim.inspect(results))
    assert_true(s.state == "stopped" and not s:is_started() and s.last_outcome == "failed")
  end)
end)

run_test("codex: stop during startup phases fails start callback once without further RPCs and ignores late callbacks", function()
  local function run_stop_at_phase(opts)
    local rpc, pop_pending, methods, notifies, stop_count = make_pending_rpc_stub(opts.fail_on_stop)
    local cb_calls = {}
    local events = {}
    local drv = codex.new({
      cwd = root,
      provider_cfg = {},
      on_event = function(ev) events[#events + 1] = ev end,
    })
    with_stubs(jsonrpc, { new = function() return rpc end }, function()
      drv:start(opts.resume_id, function(err, info)
        cb_calls[#cb_calls + 1] = { err = err, info = info }
      end, opts.fork_at)

      local saved_cb
      for _, step in ipairs(opts.advance) do
        local step_cb = pop_pending(step.method)
        assert_true(step_cb ~= nil, opts.label .. ": missing pending " .. step.method)
        step_cb(step.err, step.res)
      end

      -- Capture pending callback without removing it when fail_on_stop=true so stop() fails it
      local target_cb
      if opts.fail_on_stop then
        -- Peek via popping & re-requesting isn't needed; grab from last call directly
        -- Pop to verify it exists, then trigger stop with a wrapper that fails it like JsonRpcClient:stop()
        target_cb = pop_pending(opts.stop_at)
        assert_true(target_cb ~= nil, opts.label .. ": missing target " .. opts.stop_at)
        local orig_stop = rpc.stop
        rpc.stop = function(self_rpc)
          orig_stop(self_rpc)
          local ok, err = pcall(target_cb, { message = "CLI client stopped" }, nil)
          if not ok then
            error(err, 0)
          end
        end
      else
        target_cb = pop_pending(opts.stop_at)
        assert_true(target_cb ~= nil, opts.label .. ": missing target " .. opts.stop_at)
      end

      local ok_stop, stop_err = pcall(function()
        drv:stop()
      end)
      assert_true(ok_stop, opts.label .. ": stop() threw: " .. tostring(stop_err))
      assert_true(stop_count() == 1, opts.label .. ": rpc:stop should run once")
      saved_cb = target_cb

      if opts.fail_on_stop then
        assert_true(#cb_calls == 1 and cb_calls[1].err ~= nil and cb_calls[1].info == nil,
          opts.label .. ": expected 1 error callback on stop, got " .. vim.inspect(cb_calls))
      end

      -- Late callback (e.g. delayed success response) must not crash, must not send new RPCs, and cb must fire once total
      local ok_late, late_err = pcall(saved_cb, opts.late_err, opts.late_res)
      assert_true(ok_late, opts.label .. ": late callback threw: " .. tostring(late_err))
      assert_true(#cb_calls == 1 and cb_calls[1].err ~= nil and cb_calls[1].info == nil,
        opts.label .. ": expected exactly 1 error callback after late reply, got " .. vim.inspect(cb_calls))
      assert_true(vim.deep_equal(methods(), opts.want_methods),
        opts.label .. ": unexpected RPC methods: " .. vim.inspect(methods()))
      if opts.want_notifies ~= nil then
        assert_true(#notifies == opts.want_notifies,
          opts.label .. ": unexpected notifies: " .. vim.inspect(notifies))
      end
      if opts.after then
        opts.after(drv, events)
      end
    end)
  end

  -- 1a. Stop during model/list (normal start, fail_on_stop=true) + late success
  run_stop_at_phase({
    label = "stop_at_model_list_normal",
    fail_on_stop = true,
    advance = { { method = "initialize", res = {} } },
    stop_at = "model/list",
    late_res = { data = { { id = "late-model", model = "late-model" } } },
    want_methods = { "initialize", "model/list" },
    want_notifies = 1,
    after = function(drv)
      assert_true(#(drv._raw_models or {}) == 0, "late model/list must not populate _raw_models")
    end,
  })

  -- 1b. Stop during model/list (fork_at set, fail_on_stop=true) + late success
  run_stop_at_phase({
    label = "stop_at_model_list_fork",
    resume_id = "th-1",
    fork_at = 200,
    fail_on_stop = true,
    advance = { { method = "initialize", res = {} } },
    stop_at = "model/list",
    late_res = { data = {} },
    want_methods = { "initialize", "model/list" },
    want_notifies = 1,
  })

  -- 1c. Stop during thread/read (fail_on_stop=true) + late success with valid turn
  run_stop_at_phase({
    label = "stop_at_thread_read_fail_on_stop",
    resume_id = "th-1",
    fork_at = 200,
    fail_on_stop = true,
    advance = {
      { method = "initialize", res = {} },
      { method = "model/list", res = { data = {} } },
    },
    stop_at = "thread/read",
    late_res = { thread = { turns = { { id = "turn-1", startedAt = 100 } } } },
    want_methods = { "initialize", "model/list", "thread/read" },
  })

  -- 1d. Stop during thread/read (no immediate pending fail) + late success with valid turn must not call thread/fork
  run_stop_at_phase({
    label = "stop_at_thread_read_late_success",
    resume_id = "th-1",
    fork_at = 200,
    fail_on_stop = false,
    advance = {
      { method = "initialize", res = {} },
      { method = "model/list", res = { data = {} } },
    },
    stop_at = "thread/read",
    late_res = { thread = { turns = { { id = "turn-1", startedAt = 100 } } } },
    want_methods = { "initialize", "model/list", "thread/read" },
  })

  -- 1e. Stop during initialize (both fail_on_stop and late success) must not notify initialized or call model/list
  run_stop_at_phase({
    label = "stop_at_initialize_fail_on_stop",
    fail_on_stop = true,
    advance = {},
    stop_at = "initialize",
    late_res = {},
    want_methods = { "initialize" },
    want_notifies = 0,
  })
  run_stop_at_phase({
    label = "stop_at_initialize_late_success",
    fail_on_stop = false,
    advance = {},
    stop_at = "initialize",
    late_res = {},
    want_methods = { "initialize" },
    want_notifies = 0,
  })

  -- 1f. Stop during thread/start (both fail_on_stop and late success) must not set _thread_id, replay, or call skills/list
  run_stop_at_phase({
    label = "stop_at_thread_start_fail_on_stop",
    fail_on_stop = true,
    advance = {
      { method = "initialize", res = {} },
      { method = "model/list", res = { data = {} } },
    },
    stop_at = "thread/start",
    late_res = { thread = { id = "late-th", name = "Late" } },
    want_methods = { "initialize", "model/list", "thread/start" },
    after = function(drv)
      assert_true(drv._thread_id == nil, "late thread/start must not set _thread_id")
    end,
  })
  run_stop_at_phase({
    label = "stop_at_thread_start_late_success",
    fail_on_stop = false,
    advance = {
      { method = "initialize", res = {} },
      { method = "model/list", res = { data = {} } },
    },
    stop_at = "thread/start",
    late_res = { thread = { id = "late-th", name = "Late" } },
    want_methods = { "initialize", "model/list", "thread/start" },
    after = function(drv)
      assert_true(drv._thread_id == nil, "late thread/start must not set _thread_id")
    end,
  })
end)

run_test("codex: normal start and model/list RPC failure fallback still succeed while running", function()
  -- 1. Normal start succeeds with models and triggers skills/list
  local calls1 = {}
  local rpc1 = make_rpc_stub(function(method, _, cb)
    calls1[#calls1 + 1] = method
    if method == "initialize" then cb(nil, {})
    elseif method == "model/list" then
      cb(nil, { data = { { id = "gpt-5", model = "gpt-5", displayName = "GPT-5" } } })
    elseif method == "thread/start" then
      cb(nil, { thread = { id = "th-ok", name = "Fresh" }, model = "gpt-5" })
    elseif method == "skills/list" then
      cb(nil, { data = {} })
    end
  end)
  with_stubs(jsonrpc, { new = function() return rpc1 end }, function()
    local d = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
    local cb_count, got_err, got_info = 0, nil, nil
    d:start(nil, function(e, info)
      cb_count = cb_count + 1
      got_err, got_info = e, info
    end)
    assert_true(cb_count == 1 and got_err == nil and got_info and got_info.session_id == "th-ok", vim.inspect({ cb_count, got_err, got_info }))
    assert_true(got_info.models and #got_info.models.availableModels == 1, vim.inspect(got_info.models))
    assert_true(vim.deep_equal(calls1, { "initialize", "model/list", "thread/start", "skills/list" }), vim.inspect(calls1))
  end)

  -- 2. model/list RPC error while still running degrades gracefully for both thread/start and thread/fork
  local calls2 = {}
  local rpc2 = make_rpc_stub(function(method, _, cb)
    calls2[#calls2 + 1] = method
    if method == "initialize" then cb(nil, {})
    elseif method == "model/list" then cb({ message = "method not found" }, nil)
    elseif method == "thread/start" then cb(nil, { thread = { id = "th-fallback" } })
    elseif method == "skills/list" then cb(nil, { data = {} })
    end
  end)
  with_stubs(jsonrpc, { new = function() return rpc2 end }, function()
    local d = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
    local cb_count, got_err, got_info = 0, nil, nil
    d:start(nil, function(e, info)
      cb_count = cb_count + 1
      got_err, got_info = e, info
    end)
    assert_true(cb_count == 1 and got_err == nil and got_info and got_info.session_id == "th-fallback", vim.inspect({ cb_count, got_err, got_info }))
    assert_true(vim.deep_equal(calls2, { "initialize", "model/list", "thread/start", "skills/list" }), vim.inspect(calls2))
  end)

  local calls3 = {}
  local rpc3 = make_rpc_stub(function(method, _, cb)
    calls3[#calls3 + 1] = method
    if method == "initialize" then cb(nil, {})
    elseif method == "model/list" then cb({ message = "method not found" }, nil)
    elseif method == "thread/read" then cb(nil, { thread = { turns = { { id = "t-1", startedAt = 100 } } } })
    elseif method == "thread/fork" then cb(nil, { thread = { id = "th-forked" } })
    elseif method == "skills/list" then cb(nil, { data = {} })
    end
  end)
  with_stubs(jsonrpc, { new = function() return rpc3 end }, function()
    local d = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
    local cb_count, got_err, got_info = 0, nil, nil
    d:start("th-orig", function(e, info)
      cb_count = cb_count + 1
      got_err, got_info = e, info
    end, 200)
    assert_true(cb_count == 1 and got_err == nil and got_info and got_info.session_id == "th-forked", vim.inspect({ cb_count, got_err, got_info }))
    assert_true(vim.deep_equal(calls3, { "initialize", "model/list", "thread/read", "thread/fork", "skills/list" }), vim.inspect(calls3))
  end)
end)

run_test("codex: empty fileChange item, stopped _refresh_skills, idle turn/completed, and stale turn/start callback", function()
  local events = {}
  local drv = codex.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })

  -- 1. fileChange item with nil changes returns empty content and nil locations
  drv:_handle_item({ type = "fileChange", id = "fc-nil", status = "inProgress" }, false, false)
  local tc = events[#events]
  assert_true(tc and tc.type == "tool_call" and tc.id == "fc-nil" and #tc.content == 0 and tc.locations == nil, vim.inspect(tc))

  -- 2. _refresh_skills is a no-op when start callback stops the driver synchronously
  local calls = {}
  local rpc = make_rpc_stub(function(method, _, cb)
    calls[#calls + 1] = method
    if method == "initialize" then cb(nil, {})
    elseif method == "model/list" then cb(nil, { data = {} })
    elseif method == "thread/start" then cb(nil, { thread = { id = "th-stop" } })
    end
  end)
  with_stubs(jsonrpc, { new = function() return rpc end }, function()
    local d = codex.new({ cwd = root, provider_cfg = {}, on_event = function() end })
    d:start(nil, function(err)
      assert_true(err == nil, tostring(err))
      d:stop()
    end)
  end)
  assert_true(vim.deep_equal(calls, { "initialize", "model/list", "thread/start" }), vim.inspect(calls))

  -- 3. turn/completed with no active turn is ignored; stale turn/start callback after stop is ignored
  drv:_on_notification("turn/completed", { turn = { id = "t-idle", status = "completed" } })
  local turn_start_cb
  drv._thread_id = "th-1"
  drv._rpc = {
    is_running = function() return true end,
    request = function(_, method, _, cb)
      if method == "turn/start" then turn_start_cb = cb end
    end,
    stop = function() end,
  }
  local turn_res = {}
  drv:send_prompt("go", function(e, r) turn_res[#turn_res + 1] = { e = e, r = r } end)
  drv:stop()
  assert_true(#turn_res == 1 and turn_res[1].r and turn_res[1].r.stop_reason == "cancelled", vim.inspect(turn_res))
  turn_start_cb(nil, { turn = { id = "t-stale" } })
  assert_true(#turn_res == 1 and drv._active_turn_id == nil, vim.inspect({ turn_res, drv._active_turn_id }))
end)
