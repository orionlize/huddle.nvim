---Protocol, lifecycle, control, and security boundary tests for huddle.drivers.claude.
local t = require("helpers")
local claude = require("huddle.drivers.claude")
local transport = require("huddle.transport")

local root = t.root
local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

local function make_driver(opts)
  opts = opts or {}
  local events, sent = {}, {}
  local running = true
  local drv = claude.new({
    cwd = opts.cwd or root,
    provider_cfg = opts.provider_cfg or {},
    env = opts.env,
    on_event = function(ev)
      events[#events + 1] = ev
    end,
    on_exit = opts.on_exit,
  })
  drv._transport = {
    is_running = function() return running end,
    send = function(_, line)
      sent[#sent + 1] = vim.json.decode(line)
      return true
    end,
    stop = function() running = false end,
  }
  drv._can_steer = opts.can_steer ~= false
  return drv, events, sent, function(val) running = val end
end

run_test("claude: non-custom build_cmd attaches all flags and defaults permission mode to auto", function()
  local captured = {}
  local stub_transport = {
    new = function(opts)
      captured[#captured + 1] = opts
      return {
        start = function() return true end,
        is_running = function() return true end,
        send = function() return true end,
        stop = function() end,
      }
    end,
  }

  assert_true(claude.can_fork({}) == true, "default claude config can fork")
  assert_true(claude.can_fork({ cmd = { "custom-claude" } }) == false, "custom cmd cannot fork")

  with_stubs(transport, stub_transport, function()
    -- 1. Non-custom default command with full options + resume
    local drv = claude.new({
      cwd = root,
      provider_cfg = {
        model = "opus",
        effort = "xhigh",
        agent = "architect",
        add_dirs = { "/tmp/d1", "", "/tmp/d2" },
        args = { "--extra", 9 },
      },
      on_event = function() end,
    })
    local started
    drv:start("sess-42", function(err, info) started = { err = err, info = info } end)
    assert_true(started and started.err == nil and started.info.session_id == "sess-42", vim.inspect(started))
    local cmd = captured[1].cmd
    assert_true(cmd[1] == "claude" and vim.tbl_contains(cmd, "--permission-prompt-tool") and vim.tbl_contains(cmd, "stdio"), vim.inspect(cmd))
    local joined = table.concat(cmd, " ")
    for _, want in ipairs({
      "--model opus",
      "--permission-mode auto",
      "--effort xhigh",
      "--agent architect",
      "--add-dir /tmp/d1",
      "--add-dir /tmp/d2",
      "--resume sess-42",
      "--extra 9",
    }) do
      assert_true(joined:find(want, 1, true) ~= nil, "missing '" .. want .. "' in: " .. joined)
    end
    assert_true(drv._mode == "auto" and drv._can_steer == true, "non-custom defaults")

    -- 2. permission_mode takes precedence over initial_mode
    local drv2 = claude.new({
      cwd = root,
      provider_cfg = { permission_mode = "plan", initial_mode = "manual" },
      on_event = function() end,
    })
    drv2:start(nil, function() end)
    assert_true(table.concat(captured[2].cmd, " "):find("--permission-mode plan", 1, true) ~= nil, vim.inspect(captured[2].cmd))

    -- 3. Custom cmd defaults _mode to manual, suppresses built-in flags, and forwards only chosen_options + args
    local drv3 = claude.new({
      cwd = root,
      provider_cfg = {
        cmd = { "wrapper", "claude" },
        model = "ignored-default",
        effort = "low",
        agent = "ignored-agent",
        add_dirs = { "/tmp/ignored" },
        args = { "--from-args" },
        chosen_options = { model = "sonnet", effort = "high", permission_mode = "manual" },
      },
      on_event = function() end,
    })
    drv3:start("sess-ignored", function() end)
    assert_true(drv3._mode == "manual" and drv3._can_steer == false, "custom cmd without --replay-user-messages")
    assert_true(vim.deep_equal(captured[3].cmd, {
      "wrapper", "claude", "--from-args", "--model", "sonnet", "--effort", "high", "--permission-mode", "manual",
    }), vim.inspect(captured[3].cmd))
  end)
end)

run_test("claude: cancel withdraws queued steer between turns and interrupts late unwithdrawn replay", function()
  -- Case A: _between_turns = true and cancel_async_message succeeds -> turn ends cancelled once
  local drv, _, sent = make_driver()
  local results = {}
  drv:send_prompt("first", function(err, res) results[#results + 1] = { err = err, res = res } end)
  assert_true(drv:steer("follow up", "blk_2"))
  local steer_uuid = assert(sent[2].uuid)
  -- First result arrives while steer is still queued -> _between_turns becomes true
  drv:_on_line(vim.json.encode({ type = "result", subtype = "success", result = "part 1" }))
  assert_true(#results == 0 and drv._between_turns == true, "turn continues for queued steer")

  drv:cancel()
  local cancel_req_id, saw_interrupt
  for _, frame in ipairs(sent) do
    if frame.type == "control_request" and frame.request.subtype == "cancel_async_message" then
      assert_true(frame.request.message_uuid == steer_uuid, vim.inspect(frame))
      cancel_req_id = frame.request_id
    elseif frame.type == "control_request" and frame.request.subtype == "interrupt" then
      saw_interrupt = true
    end
  end
  assert_true(cancel_req_id ~= nil and saw_interrupt, "cancel must send cancel_async_message and interrupt")

  -- Confirm withdrawal succeeded -> finishes immediately as cancelled
  drv:_on_line(vim.json.encode({
    type = "control_response",
    response = { subtype = "success", request_id = cancel_req_id, response = { cancelled = true } },
  }))
  assert_true(#results == 1 and results[1].err == nil and results[1].res.stop_reason == "cancelled", vim.inspect(results))

  -- Case B: cancel_async_message returns cancelled = false, turn ends, then late replay arrives -> sends second interrupt
  local drv2, _, sent2 = make_driver()
  local results2 = {}
  drv2:send_prompt("first", function(err, res) results2[#results2 + 1] = { err = err, res = res } end)
  assert_true(drv2:steer("late steer", "blk_3"))
  local uuid2 = assert(sent2[2].uuid)
  drv2:cancel()
  local req_id2
  for _, frame in ipairs(sent2) do
    if frame.type == "control_request" and frame.request.subtype == "cancel_async_message" then
      req_id2 = frame.request_id
    end
  end
  drv2:_on_line(vim.json.encode({
    type = "control_response",
    response = { subtype = "success", request_id = req_id2, response = { cancelled = false } },
  }))
  drv2:_on_line(vim.json.encode({ type = "result", subtype = "error_during_execution", is_error = true }))
  assert_true(#results2 == 1 and results2[1].res.stop_reason == "cancelled", "cancelled turn ended once")
  assert_true(drv2._withdrawn[uuid2] == true, "unwithdrawn uuid stays tracked")

  local before_count = #sent2
  drv2:_on_line(vim.json.encode({ type = "user", isReplay = true, uuid = uuid2, message = { role = "user", content = {} } }))
  assert_true(#sent2 == before_count + 1 and sent2[#sent2].request.subtype == "interrupt", vim.inspect(sent2[#sent2]))
  assert_true(drv2._withdrawn[uuid2] == nil, "withdrawn uuid cleared after interrupt")
end)

run_test("claude: missing answer and canonical models use the largest context window", function()
  local drv, events = make_driver()
  local models = { a = { contextWindow = 500 }, b = { contextWindow = 1000 } }
  -- Swap only the values so either traversal order exposes a last-entry fallback.
  for _ = 1, 2 do
    drv:_emit_result_usage({ usage = {}, modelUsage = models })
    assert_true(events[#events].size == 1000, vim.inspect(events))
    models.a.contextWindow, models.b.contextWindow = models.b.contextWindow, models.a.contextWindow
  end
end)

run_test("claude: exact answer model name or canonical model takes priority over a larger window", function()
  local drv, events = make_driver()
  local models = {
    small = { contextWindow = 500 },
    alias = { contextWindow = 600, canonicalModel = "real" },
    large = { contextWindow = 1000 },
  }
  for model, expected in pairs({ small = 500, real = 600, unknown = 1000 }) do
    drv:_handle_stream_event({ type = "message_start", message = { model = model } })
    drv:_emit_result_usage({ usage = {}, modelUsage = models })
    assert_true(events[#events].size == expected, model .. ": " .. vim.inspect(events[#events]))
  end
end)

run_test("claude: result error variants, continues=true error notice, and non-streamed text fallback", function()
  -- 1. msg.errors array formatting
  local drv, events = make_driver()
  local got
  drv:send_prompt("go", function(err, res) got = { err = err, res = res } end)
  drv:_on_line(vim.json.encode({ type = "result", subtype = "error_during_execution", is_error = true, errors = { "e1", "e2" } }))
  assert_true(got and got.err and got.err.message == "e1; e2", vim.inspect(got))

  -- 2. Fallback error message from subtype
  got = nil
  drv:send_prompt("go2", function(err, res) got = { err = err, res = res } end)
  drv:_on_line(vim.json.encode({ type = "result", subtype = "error_max_turns" }))
  assert_true(got and got.err and got.err.message == "Turn failed: error_max_turns", vim.inspect(got))

  -- 3. Non-streamed text fallback when no text_delta arrived
  events = {}
  drv._opts.on_event = function(ev) events[#events + 1] = ev end
  got = nil
  drv:send_prompt("go3", function(err, res) got = { err = err, res = res } end)
  drv:_on_line(vim.json.encode({ type = "result", subtype = "success", result = "Non-streamed answer", stop_reason = "max_tokens" }))
  assert_true(got and got.err == nil and got.res.stop_reason == "max_tokens", vim.inspect(got))
  local saw_delta = vim.iter(events):any(function(ev) return ev.type == "assistant_delta" and ev.text == "Non-streamed answer" end)
  assert_true(saw_delta, vim.inspect(events))

  -- 4. Failed result while a steer is queued (continues = true) emits error notice and keeps turn alive
  local drv2, events2, sent2 = make_driver()
  local ends = {}
  drv2:send_prompt("base", function(err, res) ends[#ends + 1] = { err = err, res = res } end)
  assert_true(drv2:steer("retry with fix", "blk_s"))
  local steer_uuid = sent2[2].uuid
  drv2:_on_line(vim.json.encode({ type = "result", subtype = "error_during_execution", is_error = true, result = "tool broke" }))
  assert_true(#ends == 0, "turn must continue for queued steer")
  local saw_notice = vim.iter(events2):any(function(ev) return ev.type == "notice" and ev.level == "error" and ev.text == "tool broke" end)
  assert_true(saw_notice, vim.inspect(events2))
  drv2:_on_line(vim.json.encode({ type = "user", isReplay = true, uuid = steer_uuid, message = { role = "user", content = {} } }))
  drv2:_on_line(vim.json.encode({ type = "result", subtype = "success", result = "recovered" }))
  assert_true(#ends == 1 and ends[1].err == nil and ends[1].res.stop_reason == "end_turn", vim.inspect(ends))
  local saw_recovered = vim.iter(events2):any(function(ev) return ev.type == "assistant_delta" and ev.text == "recovered" end)
  assert_true(saw_recovered, "second segment non-streamed result should emit assistant_delta")
end)

run_test("claude: _transcript_path rejects path traversal and resolves valid project transcript", function()
  local home = vim.fn.tempname()
  local proj_dir = home .. "/.claude/projects/-tmp-myproj"
  vim.fn.mkdir(proj_dir .. "/a", "p")
  vim.fn.writefile({ "{}" }, proj_dir .. "/good-id.jsonl")
  vim.fn.writefile({ "{}" }, proj_dir .. "/good.id.jsonl")
  vim.fn.writefile({ "{}" }, proj_dir .. "/x..y.jsonl")
  vim.fn.writefile({ "{}" }, proj_dir .. "/a/b.jsonl")
  vim.fn.writefile({ "{}" }, home .. "/.claude/projects/escape.jsonl")

  local orig_home = vim.env.HOME
  local ok, err = pcall(function()
    vim.env.HOME = home
    local drv = claude.new({ cwd = "/tmp/myproj", provider_cfg = {}, on_event = function() end })
    assert_true(drv:_transcript_path("good-id") == proj_dir .. "/good-id.jsonl", "valid session id")
    assert_true(drv:_transcript_path("good.id") == proj_dir .. "/good.id.jsonl", "valid single-dot session id")
    for _, bad in ipairs({ "../escape", "a/b", "a\\b", "..", "x..y" }) do
      assert_true(drv:_transcript_path(bad) == nil, "must reject traversal id: " .. bad)
    end
  end)
  vim.env.HOME = orig_home
  vim.fn.delete(home, "rf")
  assert_true(ok, tostring(err))
end)

run_test("claude: AskUserQuestion multi-select/cancel, unsupported control_request, system events, and config errors", function()
  local drv, events, sent = make_driver()

  -- 1. AskUserQuestion multi-select joins arrays and nil cancels with deny
  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "q-multi",
    request = {
      subtype = "can_use_tool",
      tool_name = "AskUserQuestion",
      input = {
        questions = {
          { question = "Pick", multiSelect = true, options = { "A", "B" } },
        },
      },
    },
  }))
  assert_true(events[1].type == "question" and events[1].questions[1].is_multi_select == true, vim.inspect(events[1]))
  assert_true(events[1].questions[1].options[1].label == "A", "string options normalized")
  events[1].respond({ answers = { Pick = { "A", "B" } } })
  assert_true(sent[1].response.response.behavior == "allow" and sent[1].response.response.updatedInput.answers.Pick == "A, B", vim.inspect(sent[1]))

  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "q-cancel",
    request = {
      subtype = "can_use_tool",
      tool_name = "AskUserQuestion",
      input = { questions = { { question = "Sure?" } } },
    },
  }))
  events[2].respond(nil)
  assert_true(sent[2].response.response.behavior == "deny" and sent[2].response.response.message:find("cancelled", 1, true) ~= nil, vim.inspect(sent[2]))

  -- 2. Unsupported control_request subtype returns error control_response
  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "req-unknown",
    request = { subtype = "future_feature" },
  }))
  assert_true(sent[3].type == "control_response" and sent[3].response.subtype == "error" and sent[3].response.request_id == "req-unknown", vim.inspect(sent[3]))

  -- 3. System events: status, task_notification (info & error), hook_response (ok ignored, error/nonzero warned)
  events = {}
  drv._opts.on_event = function(ev) events[#events + 1] = ev end
  drv:_on_line(vim.json.encode({ type = "system", subtype = "status", status = "indexing" }))
  drv:_on_line(vim.json.encode({ type = "system", subtype = "task_notification", status = "completed", summary = "All green" }))
  drv:_on_line(vim.json.encode({ type = "system", subtype = "task_notification", status = "failed", summary = "Lint failed" }))
  drv:_on_line(vim.json.encode({ type = "system", subtype = "hook_response", outcome = "success", exit_code = 0, hook_name = "ok-hook" }))
  drv:_on_line(vim.json.encode({ type = "system", subtype = "hook_response", outcome = "error", stderr = "hook boom" }))
  drv:_on_line(vim.json.encode({ type = "system", subtype = "hook_response", exit_code = 1, hook_name = "pre-commit" }))
  assert_true(#events == 5, "ok hook_response should not emit notice: " .. vim.inspect(events))
  assert_true(events[1].text == "Status: indexing" and events[1].level == "info", vim.inspect(events[1]))
  assert_true(events[2].text == "Task update: All green" and events[2].level == "info", vim.inspect(events[2]))
  assert_true(events[3].text == "Task update: Lint failed" and events[3].level == "error", vim.inspect(events[3]))
  assert_true(events[4].text == "Hook error: hook boom" and events[4].level == "warn", vim.inspect(events[4]))
  assert_true(events[5].text == "Hook error: pre-commit" and events[5].level == "warn", vim.inspect(events[5]))

  -- 4. set_config_option effort/thought_level, error response preserves state, unknown key errors
  local errs = {}
  drv:set_config_option("effort", "max", function(e) errs[#errs + 1] = e or false end)
  local eff_req = sent[#sent]
  assert_true(eff_req.request.subtype == "apply_flag_settings" and eff_req.request.settings.effortLevel == "max", vim.inspect(eff_req))
  drv:_on_line(vim.json.encode({ type = "control_response", response = { subtype = "success", request_id = eff_req.request_id, response = {} } }))
  assert_true(errs[1] == false and drv._effort == "max", "effort updated on success")

  drv:set_mode("bypassPermissions", function(e) errs[#errs + 1] = e or false end)
  local mode_req = sent[#sent]
  drv:_on_line(vim.json.encode({ type = "control_response", response = { subtype = "error", request_id = mode_req.request_id, error = "denied" } }))
  assert_true(type(errs[2]) == "table" and errs[2].message == "denied" and drv._mode ~= "bypassPermissions", "failed set_mode preserves mode")

  local before_sent = #sent
  drv:set_config_option("bogus", "1", function(e) errs[#errs + 1] = e or false end)
  assert_true(#sent == before_sent and type(errs[3]) == "table" and errs[3].message:find("unsupported config option", 1, true) ~= nil, vim.inspect(errs[3]))
end)

run_test("claude: streamed input_json_delta updates TodoWrite plan, tolerates bad JSON, and stop fails pending controls", function()
  local drv, events = make_driver()
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "message_start", message = { model = "claude-test" } } }))
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "content_block_start", index = 0, content_block = { type = "tool_use", id = "tw-1", name = "TodoWrite" } } }))
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "content_block_delta", index = 0, delta = { type = "input_json_delta", partial_json = '{"todos":[{"content":"Ship",' } } }))
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "content_block_delta", index = 0, delta = { type = "input_json_delta", partial_json = '"status":"in_progress"}]}' } } }))
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "content_block_stop", index = 0 } }))

  -- Malformed partial JSON on another tool_use block must not crash
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "content_block_start", index = 1, content_block = { type = "tool_use", id = "bad-1", name = "Bash" } } }))
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "content_block_delta", index = 1, delta = { type = "input_json_delta", partial_json = "{broken" } } }))
  drv:_on_line(vim.json.encode({ type = "stream_event", event = { type = "content_block_stop", index = 1 } }))

  local saw_plan = vim.iter(events):any(function(ev)
    return ev.type == "plan" and ev.entries[1] and ev.entries[1].content == "Ship" and ev.entries[1].status == "in_progress"
  end)
  assert_true(saw_plan, "streamed TodoWrite should emit plan: " .. vim.inspect(events))

  -- stop() fails all pending controls and active turn once
  local ctrl_err, turn_err
  local turn_calls = 0
  drv:send_prompt("hi", function(e) turn_calls, turn_err = turn_calls + 1, e end)
  drv:set_model("opus", function(e) ctrl_err = e end)
  drv:stop()
  drv:stop()
  assert_true(turn_calls == 1 and turn_err and turn_err.message:find("stopped", 1, true) ~= nil, vim.inspect(turn_err))
  assert_true(ctrl_err and ctrl_err.message:find("stopped", 1, true) ~= nil, vim.inspect(ctrl_err))
  assert_true(not drv:is_running(), "driver stopped")
end)

run_test("claude: start with fork_at converts ms limit, passes fork flags, replays history up to limit, and fails without spawning on error", function()
  local home = vim.fn.tempname()
  local proj_dir = home .. "/.claude/projects/-tmp-forkproj"
  vim.fn.mkdir(proj_dir, "p")
  local function entry(kind, uuid, ts, text)
    return vim.json.encode({
      type = kind,
      uuid = uuid,
      timestamp = ts,
      message = { role = kind, content = { { type = "text", text = text } } },
    })
  end
  vim.fn.writefile({
    entry("user", "u1", "2026-12-19T19:59:00.100Z", "first q"),
    entry("assistant", "a1", "2026-12-19T19:59:01.200Z", "first a"),
    entry("user", "u2", "2026-12-19T19:59:02.300Z", "second q"),
    entry("assistant", "a2", "2026-12-19T19:59:02.350Z", "second a"),
  }, proj_dir .. "/orig.jsonl")

  -- 2026-12-19T19:59:00Z = 1797710340
  local base_sec = 1797710340
  local orig_home = vim.env.HOME
  local ok, err = pcall(function()
    vim.env.HOME = home
    local spawned = {}
    with_stubs(transport, {
      new = function(opts)
        spawned[#spawned + 1] = opts
        return {
          start = function() return true end,
          is_running = function() return true end,
          send = function() return true end,
          stop = function() end,
        }
      end,
    }, function()
      -- 1. Replay u2 at .300, but exclude a2 exactly at the .350 cutoff from both replay and resume.
      local events1 = {}
      local drv1 = claude.new({ cwd = "/tmp/forkproj", provider_cfg = {}, on_event = function(ev) events1[#events1 + 1] = ev end })
      local cb1_calls, cb1_err, cb1_info = 0, nil, nil
      drv1:start("orig", function(e, i)
        cb1_calls, cb1_err, cb1_info = cb1_calls + 1, e, i
      end, base_sec + 2.35)
      assert_true(cb1_calls == 1 and cb1_err == nil and #spawned == 1, vim.inspect({ cb1_calls, cb1_err, #spawned }))
      assert_true(cb1_info.session_id == nil, "fork start must not reuse original session_id")
      local cmd1 = table.concat(spawned[1].cmd, " ")
      assert_true(cmd1:find("--resume orig --fork-session --resume-session-at a1", 1, true) ~= nil, cmd1)
      local texts1 = vim.tbl_map(function(ev) return ev.text end, events1)
      assert_true(vim.deep_equal(texts1, { "first q", "first a", "second q" }), vim.inspect(texts1))

      -- 2. fork_at after last message (19:59:09.000Z): passes only --fork-session (no --resume-session-at)
      local drv2 = claude.new({ cwd = "/tmp/forkproj", provider_cfg = {}, on_event = function() end })
      local cb2_calls, cb2_err = 0, nil
      drv2:start("orig", function(e) cb2_calls, cb2_err = cb2_calls + 1, e end, base_sec + 9.0)
      assert_true(cb2_calls == 1 and cb2_err == nil and #spawned == 2, vim.inspect({ cb2_calls, cb2_err, #spawned }))
      local cmd2 = table.concat(spawned[2].cmd, " ")
      assert_true(cmd2:find("--resume orig --fork-session", 1, true) ~= nil and not cmd2:find("--resume-session-at", 1, true), cmd2)

      -- 3. Missing transcript: cb receives error once and transport is NOT spawned
      local drv3 = claude.new({ cwd = "/tmp/forkproj", provider_cfg = {}, on_event = function() end })
      local cb3_calls, cb3_err = 0, nil
      drv3:start("missing-sess", function(e) cb3_calls, cb3_err = cb3_calls + 1, e end, base_sec + 2.3)
      assert_true(cb3_calls == 1 and cb3_err and cb3_err.message:find("its transcript was not found", 1, true) ~= nil, vim.inspect({ cb3_calls, cb3_err }))
      assert_true(#spawned == 2, "must not spawn process when transcript is missing")

      -- 4. fork_at before first assistant message (19:59:01.000Z): fails without spawning
      local drv4 = claude.new({ cwd = "/tmp/forkproj", provider_cfg = {}, on_event = function() end })
      local cb4_calls, cb4_err = 0, nil
      drv4:start("orig", function(e) cb4_calls, cb4_err = cb4_calls + 1, e end, base_sec + 1.0)
      assert_true(cb4_calls == 1 and cb4_err and cb4_err.message:find("it had no answer yet", 1, true) ~= nil, vim.inspect({ cb4_calls, cb4_err }))
      assert_true(#spawned == 2, "must not spawn process when no answer precedes fork_at")
    end)
  end)
  vim.env.HOME = orig_home
  vim.fn.delete(home, "rf")
  assert_true(ok, tostring(err))
end)

run_test("claude: streaming content_block_start redacted_thinking emits thought_delta with parent_id and deduplicates", function()
  local drv, events = make_driver()
  drv:_on_line(vim.json.encode({
    type = "stream_event",
    parent_tool_use_id = "sub-task-7",
    event = { type = "message_start", message = { model = "claude-sonnet" } },
  }))
  drv:_on_line(vim.json.encode({
    type = "stream_event",
    parent_tool_use_id = "sub-task-7",
    event = { type = "content_block_start", index = 0, content_block = { type = "redacted_thinking" } },
  }))
  -- Subsequent assistant summary block must not emit a duplicate redacted_thinking thought_delta
  drv:_on_line(vim.json.encode({
    type = "assistant",
    parent_tool_use_id = "sub-task-7",
    message = { content = { { type = "redacted_thinking" } } },
  }))
  local thoughts = vim.tbl_filter(function(ev) return ev.type == "thought_delta" end, events)
  assert_true(#thoughts == 1, "expected exactly 1 redacted_thinking thought_delta, got " .. vim.inspect(thoughts))
  assert_true(thoughts[1].text == "[redacted thinking]" and thoughts[1].parent_id == "sub-task-7", vim.inspect(thoughts[1]))

  -- Non-streamed assistant thinking block emits thought_delta with parent_id
  drv:_on_line(vim.json.encode({
    type = "assistant",
    parent_tool_use_id = "sub-task-8",
    message = { content = { { type = "thinking", thinking = "non-streamed plan" } } },
  }))
  assert_true(events[#events].type == "thought_delta" and events[#events].text == "non-streamed plan" and events[#events].parent_id == "sub-task-8", vim.inspect(events[#events]))
end)

run_test("claude: tool formatting, Write content, transcript titles/tags, session update, and error/config guards", function()
  local drv, events, sent, set_running = make_driver()
  assert_true(drv:supports_resume() and drv:supports_list_sessions(), "capability flags")

  -- 1. Tool titles (path, long pattern, subagent description), Write diff content, structured tool_result, invalid JSON ignored
  drv:_on_line("not valid json")
  drv:_on_line(vim.json.encode({
    type = "assistant",
    message = {
      content = {
        { type = "tool_use", id = "t1", name = "Glob", input = { path = root .. "/lua" } },
        { type = "tool_use", id = "t2", name = "Grep", input = { pattern = ("a"):rep(70) } },
        { type = "tool_use", id = "t3", name = "Task", input = { description = ("d"):rep(60), subagent_type = "Explore" } },
        { type = "tool_use", id = "t4", name = "Write", input = { file_path = root .. "/new.lua", content = "return 1\n" } },
      },
    },
  }))
  drv:_on_line(vim.json.encode({
    type = "user",
    message = {
      content = {
        { type = "tool_result", tool_use_id = "t1", content = { ok = true } },
        { type = "tool_result", tool_use_id = "t2", content = 42 },
      },
    },
  }))
  local by_id = {}
  for _, ev in ipairs(events) do
    if ev.type == "tool_call" then by_id[ev.id] = ev end
  end
  assert_true(by_id.t1.raw_output:find('"ok": true', 1, true) ~= nil, vim.inspect(by_id.t1))
  assert_true(by_id.t2.raw_output == "42", vim.inspect(by_id.t2))
  assert_true(by_id.t3.title:find("Task (Explore): ", 1, true) == 1 and by_id.t3.title:sub(-3) == "...", vim.inspect(by_id.t3.title))
  assert_true(by_id.t4.content and by_id.t4.content[1].whole and by_id.t4.content[1].newText == "return 1\n", vim.inspect(by_id.t4))

  -- 2. Result updating session_id emits session event; removeRules/non-table permission suggestion formatting
  drv:_on_line(vim.json.encode({ type = "result", subtype = "success", session_id = "sess-new" }))
  assert_true(vim.iter(events):any(function(ev) return ev.type == "session" and ev.session_id == "sess-new" end), vim.inspect(events))

  drv:_on_line(vim.json.encode({
    type = "control_request",
    request_id = "req-rm",
    request = {
      subtype = "can_use_tool",
      tool_name = "Bash",
      input = { command = "ls" },
      permission_suggestions = {
        { type = "removeRules", behavior = "deny", destination = "session", rules = { { toolName = "Bash", ruleContent = "rm" } } },
        "raw-sugg",
      },
    },
  }))
  local perm = events[#events]
  assert_true(perm.options[2].name:find("remove rule deny Bash(rm)", 1, true) ~= nil and perm.options[2].name:find("raw-sugg", 1, true) ~= nil, perm.options[2].name)

  -- 3. set_config_option mode/model delegation, send_prompt/control errors when stopped or write fails
  drv:set_config_option("mode", "plan")
  drv:set_config_option("model", "haiku")
  assert_true(sent[#sent - 1].request.subtype == "set_permission_mode" and sent[#sent].request.subtype == "set_model", vim.inspect({ sent[#sent - 1], sent[#sent] }))

  local bad_enc_ok, bad_enc_err = drv:_send_json({ fn = function() end })
  assert_true(not bad_enc_ok and bad_enc_err:find("JSON encode failed", 1, true) ~= nil, tostring(bad_enc_err))

  drv._transport.send = function() return false, "broken pipe" end
  local sp_err, ctrl_err
  drv:send_prompt("hi", function(e) sp_err = e end)
  drv:_send_control({ subtype = "ping" }, function(e) ctrl_err = e end)
  assert_true(sp_err and sp_err.message == "broken pipe" and ctrl_err and ctrl_err.message == "broken pipe", vim.inspect({ sp_err, ctrl_err }))

  set_running(false)
  sp_err = nil
  drv:send_prompt("hi", function(e) sp_err = e end)
  assert_true(sp_err and sp_err.message:find("not running", 1, true) ~= nil, vim.inspect(sp_err))
  drv._transport = nil
  local nil_ok, nil_err = drv:_send_json({ a = 1 })
  assert_true(not nil_ok and nil_err:find("not running", 1, true) ~= nil, tostring(nil_err))

  -- 3b. start() forwards transport stderr to on_stderr
  local stderr_lines = {}
  local err_drv = claude.new({
    cwd = root,
    provider_cfg = {},
    on_event = function() end,
    on_stderr = function(line) stderr_lines[#stderr_lines + 1] = line end,
  })
  with_stubs(transport, {
    new = function(opts)
      return {
        start = function()
          opts.on_stderr("claude stderr warning")
          return true
        end,
        send = function() return true end,
        is_running = function() return true end,
        stop = function() end,
      }
    end,
  }, function()
    err_drv:start(nil, function() end)
  end)
  assert_true(stderr_lines[1] == "claude stderr warning", vim.inspect(stderr_lines))

  -- 4. Replay bash-input/empty-summary/unclosed tag + list_sessions summary/custom-title/mtime sort
  local home = vim.fn.tempname()
  local pdir = home .. "/.claude/projects/-tmp-listproj"
  vim.fn.mkdir(pdir, "p")
  vim.fn.writefile({
    vim.json.encode({ type = "summary", summary = "Summary Title" }),
    vim.json.encode({ type = "user", message = { role = "user", content = "<bash-input>ls -la</bash-input>" } }),
    vim.json.encode({ type = "user", message = { role = "user", content = "<task-notification><status>done</status></task-notification>" } }),
    vim.json.encode({ type = "user", message = { role = "user", content = "<command-name>unclosed" } }),
  }, pdir .. "/s1.jsonl")
  vim.fn.writefile({
    vim.json.encode({ type = "custom-title", customTitle = "Custom Title" }),
  }, pdir .. "/s2.jsonl")
  vim.uv.fs_utime(pdir .. "/s1.jsonl", 1000, 1000)
  vim.uv.fs_utime(pdir .. "/s2.jsonl", 2000, 2000)

  local orig_home = vim.env.HOME
  local ok_ls, err_ls = pcall(function()
    vim.env.HOME = home
    local revents = {}
    local rd = claude.new({ cwd = "/tmp/listproj", provider_cfg = {}, on_event = function(ev) revents[#revents + 1] = ev end })
    rd:_replay_transcript("s1")
    assert_true(revents[1].type == "user" and revents[1].text == "! ls -la", vim.inspect(revents[1]))
    assert_true(revents[2].type == "notice" and revents[2].text == "Task update: done", vim.inspect(revents[2]))
    assert_true(revents[3].type == "user" and revents[3].text == "<command-name>unclosed", vim.inspect(revents[3]))

    local listed
    claude.list_sessions({}, "/tmp/listproj", function(e, items)
      assert_true(e == nil, tostring(e))
      listed = items
    end)
    assert_true(#listed == 2 and listed[1].session_id == "s2" and listed[1].title == "Custom Title" and listed[2].title == "Summary Title", vim.inspect(listed))
  end)
  vim.env.HOME = orig_home
  vim.fn.delete(home, "rf")
  assert_true(ok_ls, tostring(err_ls))
end)

run_test("claude: transcript 60-line cap, unreadable file, array title break, merge path/scope, empty HOME, and stream guards", function()
  local home = vim.fn.tempname()
  local pdir = home .. "/.claude/projects/-tmp-capproj"
  vim.fn.mkdir(pdir, "p")

  -- 1. 60-line cap: title on line 63 must not be read; array content breaks on first text block; unreadable file falls back to id
  local capped_lines = {}
  for i = 1, 62 do
    capped_lines[i] = vim.json.encode({ type = "system", subtype = "noop", n = i })
  end
  capped_lines[63] = vim.json.encode({ type = "summary", summary = "Too Late Title" })
  vim.fn.writefile(capped_lines, pdir .. "/capped.jsonl")

  vim.fn.writefile({
    vim.json.encode({
      type = "user",
      message = {
        role = "user",
        content = {
          { type = "text", text = "First block title" },
          { type = "text", text = "Second block title" },
        },
      },
    }),
  }, pdir .. "/blocks.jsonl")

  local unreadable = pdir .. "/unreadable.jsonl"
  vim.fn.writefile({ vim.json.encode({ type = "summary", summary = "Hidden" }) }, unreadable)

  local orig_home = vim.env.HOME
  local ok_run, err_run = pcall(function()
    -- Empty HOME returns empty sessions list
    vim.env.HOME = ""
    local empty_list
    claude.list_sessions({}, "/tmp/capproj", function(e, items)
      assert_true(e == nil, tostring(e))
      empty_list = items
    end)
    assert_true(#empty_list == 0, vim.inspect(empty_list))

    vim.env.HOME = home
    local function list_by_id()
      local by_id
      claude.list_sessions({}, "/tmp/capproj", function(e, items)
        assert_true(e == nil, tostring(e))
        by_id = {}
        for _, item in ipairs(items) do by_id[item.session_id] = item end
      end)
      return by_id
    end
    -- Refused here and not with chmod, which does not stop root, and does nothing on some file systems.
    local io_open, refused, by_id = io.open, 0, nil
    with_stubs(io, { open = function(path, ...)
      if path ~= unreadable then return io_open(path, ...) end
      refused = refused + 1
      return nil, path .. ": Permission denied", 13
    end }, function() by_id = list_by_id() end)
    assert_true(refused > 0, "the unreadable file must be tried")
    assert_true(by_id.capped and by_id.capped.title == "capped", "line 63 title must be ignored: " .. vim.inspect(by_id.capped))
    assert_true(by_id.blocks and by_id.blocks.title == "First block title", vim.inspect(by_id.blocks))
    assert_true(by_id.unreadable and by_id.unreadable.title == "unreadable", vim.inspect(by_id.unreadable))
    local readable = list_by_id().unreadable
    assert_true(readable and readable.title == "Hidden", "the title once it can be read: " .. vim.inspect(readable))
  end)
  vim.env.HOME = orig_home
  vim.fn.delete(home, "rf")
  assert_true(ok_run, tostring(err_run))

  -- 2. merge_named_entries fills missing path/scope; TodoWrite empty todos; string user content + nil uuid
  local events = {}
  local drv = claude.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  drv:_on_line(vim.json.encode({
    type = "system",
    subtype = "init",
    session_id = "s-merge",
    slash_commands = { { name = "review" } },
    skills = { { name = "lint" } },
  }))
  drv:_on_line(vim.json.encode({
    type = "system",
    subtype = "init",
    session_id = "s-merge",
    slash_commands = { { name = "review", path = "/tmp/review.md", scope = "project" } },
    skills = { { name = "lint", path = "/tmp/lint.md", scope = "user" } },
  }))
  assert_true(drv._commands[1].path == "/tmp/review.md" and drv._commands[1].scope == "project", vim.inspect(drv._commands))
  assert_true(drv._skills[1].path == "/tmp/lint.md" and drv._skills[1].scope == "user", vim.inspect(drv._skills))

  local plan_before = 0
  for _, ev in ipairs(events) do if ev.type == "plan" then plan_before = plan_before + 1 end end
  drv:_on_line(vim.json.encode({
    type = "assistant",
    message = { content = { { type = "tool_use", id = "tw-empty", name = "TodoWrite", input = { todos = {} } } } },
  }))
  local plan_after = 0
  for _, ev in ipairs(events) do if ev.type == "plan" then plan_after = plan_after + 1 end end
  assert_true(plan_after == plan_before, "empty TodoWrite must not emit plan")

  drv:_on_line(vim.json.encode({
    type = "user",
    message = { role = "user", content = "plain string content without uuid" },
  }))
  drv:_on_line(vim.json.encode({
    type = "user",
    isReplay = true,
    message = { role = "user", content = "replayed without uuid" },
  }))
end)

run_test("claude: a transcript that cannot be opened after the check leaves out only the replay", function()
  local home = vim.fn.tempname()
  local path = home .. "/.claude/projects/-tmp-replayproj/orig.jsonl"
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local function entry(kind, uuid, ts, text)
    return vim.json.encode({ type = kind, uuid = uuid, timestamp = ts, message = { role = kind, content = { { type = "text", text = text } } } })
  end
  vim.fn.writefile({
    entry("user", "u1", "2026-12-19T19:59:00.100Z", "first q"),
    entry("assistant", "a1", "2026-12-19T19:59:01.200Z", "first a"),
    entry("user", "u2", "2026-12-19T19:59:02.300Z", "second q"),
  }, path)

  ---Start with the session; `refuse` is which attempt to open the transcript fails, if any.
  local function start(refuse, fork_at)
    local events, sent, calls, opened, spawned = {}, {}, {}, 0, nil
    local io_open = io.open
    local drv = claude.new({ cwd = "/tmp/replayproj", provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
    with_stubs(transport, { new = function(opts)
      spawned = table.concat(opts.cmd, " ")
      return {
        start = function() return true end,
        is_running = function() return true end,
        send = function(_, line) sent[#sent + 1] = line return true end,
        stop = function() end,
      }
    end }, function()
      with_stubs(io, { open = function(name, ...)
        if name ~= path then return io_open(name, ...) end
        opened = opened + 1
        if opened == refuse then return nil, name .. ": Permission denied", 13 end
        return io_open(name, ...)
      end }, function()
        drv:start("orig", function(err, info) calls[#calls + 1] = { err = err, info = info } end, fork_at)
      end)
    end)
    assert_true(#calls == 1 and calls[1].err == nil and calls[1].info, "started once, without an error: " .. vim.inspect(calls))
    assert_true(drv:is_running() and #sent == 1, "it goes on to initialize: " .. vim.inspect(sent))
    return { texts = vim.tbl_map(function(ev) return ev.text or ev.type end, events), opened = opened, cmd = spawned, session_id = calls[1].info.session_id, drv = drv, events = events }
  end

  local orig_home = vim.env.HOME
  local ok, err = pcall(function()
    vim.env.HOME = home
    local fork_at = 1797710340 + 2 -- 2026-12-19T19:59:02Z, before the second question
    for _, case in ipairs({
      { what = "resume", opens = 1, session_id = "orig", texts = { "first q", "first a", "second q" } },
      -- A copy reads the transcript for its flags first, and then for the replay.
      { what = "fork", opens = 2, fork_at = fork_at, texts = { "first q", "first a" } },
    }) do
      local good, bad = start(nil, case.fork_at), start(case.opens, case.fork_at)
      assert_true(vim.deep_equal(good.texts, case.texts), case.what .. ": " .. vim.inspect(good.texts))
      assert_true(#bad.texts == 0, case.what .. ": nothing is replayed: " .. vim.inspect(bad.texts))
      assert_true(good.opened == case.opens and bad.opened == case.opens, case.what .. ": opened " .. good.opened .. ", " .. bad.opened)
      assert_true(good.cmd == bad.cmd and bad.cmd:find("--resume orig", 1, true), case.what .. ": " .. bad.cmd)
      assert_true(good.session_id == case.session_id and bad.session_id == case.session_id, case.what .. ": " .. tostring(bad.session_id))
      -- What the CLI says from now on still arrives.
      bad.drv:_on_line(vim.json.encode({ type = "assistant", message = { content = { { type = "text", text = "live" } } } }))
      assert_true(vim.iter(bad.events):any(function(ev) return ev.text == "live" end), case.what .. ": " .. vim.inspect(bad.events))
    end
  end)
  vim.env.HOME = orig_home
  vim.fn.delete(home, "rf")
  assert_true(ok, tostring(err))
end)
