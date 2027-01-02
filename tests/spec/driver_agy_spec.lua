---Protocol, warm client, settings-path, steer, and schema tests for huddle.drivers.agy.
local t = require("helpers")
local agy = require("huddle.drivers.agy")
local jsonrpc = require("huddle.jsonrpc")

local root = t.root
local mock_cli = t.mock_cli
local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_stubs = t.with_stubs

run_test("agy: falls back to session/resume without loadSession and guards fork capability/failures", function()
  -- 1. Without loadSession / sessionCapabilities.load -> calls session/resume, _loading_session stays false
  local events, requests = {}, {}
  local drv = agy.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  drv._capabilities = {}
  drv._client = {
    is_running = function() return true end,
    request = function(_, method, params, cb)
      requests[#requests + 1] = { method = method, params = params }
      if method == "session/resume" then
        drv:_on_notification("session/update", {
          update = { sessionUpdate = "user_message_chunk", content = { type = "text", text = "live chunk" } },
        })
        cb(nil, { sessionId = params.sessionId })
      end
    end,
  }
  local open_err, open_info
  drv:_open_session("agy-res-1", function(e, i) open_err, open_info = e, i end)
  assert_true(open_err == nil and open_info and open_info.session_id == "agy-res-1", vim.inspect({ open_err, open_info }))
  assert_true(#requests == 1 and requests[1].method == "session/resume" and requests[1].params.sessionId == "agy-res-1", vim.inspect(requests))
  assert_true(#events == 1 and events[1].type == "user" and events[1].replayed == false, "session/resume must not set replayed=true")

  -- 2. _fork_session refuses when sessionCapabilities.fork is absent
  requests = {}
  local fork_err
  drv:_fork_session("agy-1", os.time(), function(e) fork_err = e end)
  assert_true(fork_err and fork_err.message:find("cannot copy a session", 1, true) ~= nil and #requests == 0, vim.inspect({ fork_err, requests }))

  -- 3. _fork_session propagates session/fork RPC error and missing sessionId without calling _open_session
  for _, case in ipairs({
    { err = { message = "fork boom" }, res = nil, want = "fork boom" },
    { err = nil, res = {}, want = "did not copy" },
    { res = { sessionId = "" }, want = "did not copy" },
  }) do
    local calls = {}
    local d2 = agy.new({ cwd = root, provider_cfg = {}, on_event = function() end })
    d2._capabilities = { sessionCapabilities = { fork = true } }
    d2._client = {
      is_running = function() return true end,
      request = function(_, method, _, cb)
        calls[#calls + 1] = method
        if method == "session/list" then
          cb(nil, { sessions = { { sessionId = "s1", updatedAt = "2026-12-19T19:59:00Z" } } })
        elseif method == "session/fork" then
          cb(case.err, case.res)
        end
      end,
    }
    local err
    d2:_fork_session("s1", 1797710340, function(e) err = e end)
    assert_true(vim.deep_equal(calls, { "session/list", "session/fork" }), vim.inspect(calls))
    assert_true(err and err.message:find(case.want, 1, true) ~= nil, vim.inspect(err))
  end
end)

run_test("agy: warm client expires on TTL, dead warm client falls back to fresh spawn, and list_sessions cancel suppresses late callback", function()
  local resolved = { cmd = { "agy", "acp", "--stdio" }, provider_cfg = {} }
  local clients = {}
  local timers = {}

  local function make_client(opts, mode)
    local c = {
      opts = opts,
      running = false,
      stop_calls = 0,
      handlers = {},
      pending = {},
    }
    function c:start()
      self.running = true
      return true
    end
    function c:is_running()
      return self.running
    end
    function c:set_handlers(h)
      self.handlers[#self.handlers + 1] = h
    end
    function c:stop()
      self.running = false
      self.stop_calls = self.stop_calls + 1
    end
    function c:request(method, _, cb)
      if method == "initialize" then
        cb(nil, { agentCapabilities = { loadSession = true } })
      elseif method == "session/list" then
        if mode == "hold_list" then
          self.pending.list = cb
        else
          cb(nil, {
            sessions = {
              { sessionId = "agy-old", title = "Old", updatedAt = "2026-12-18T10:00:00Z" },
              { sessionId = "agy-new", title = "New", updatedAt = "2026-12-19T19:59:00Z" },
            },
          })
        end
      elseif method == "session/new" then
        cb(nil, { sessionId = "agy-fresh", modes = { currentModeId = "auto", availableModes = { { id = "auto" } } } })
      end
    end
    return c
  end

  local modes = { "instant", "instant", "hold_list" }
  local next_mode = 0

  with_stubs(jsonrpc, {
    new = function(opts)
      next_mode = next_mode + 1
      local c = make_client(opts, modes[next_mode])
      clients[#clients + 1] = c
      return c
    end,
  }, function()
    -- 1. warm_ttl_ms auto-discards warm client and stops underlying client exactly once
    local warm, list_calls = nil, 0
    with_stubs(vim.uv, {
      new_timer = function()
        local tm = { stopped = 0, closed = 0 }
        function tm:start(ms, _, cb)
          self.delay_ms = ms
          self.tick = cb
        end
        function tm:stop()
          self.stopped = self.stopped + 1
        end
        function tm:close()
          self.closed = self.closed + 1
        end
        timers[#timers + 1] = tm
        return tm
      end,
    }, function()
      agy.list_sessions(resolved, root, function(err, items, meta)
        list_calls = list_calls + 1
        assert_true(err == nil and #items == 2 and items[1].session_id == "agy-new", tostring(err))
        warm = meta and meta.warm_client
      end, { keep_client = true, warm_ttl_ms = 60 })
    end)
    assert_true(list_calls == 1 and warm ~= nil and warm:is_running(), "warm client created and running")
    assert_true(#timers == 1 and timers[1].delay_ms == 60 and clients[1].stop_calls == 0, vim.inspect({ timers, clients[1].stop_calls }))

    local drained = false
    timers[1].tick()
    vim.schedule(function() drained = true end)
    wait_for(function() return drained end, 1000, "TTL discard scheduled callback")
    assert_true(not warm:is_running() and warm:adopt() == nil, "expired warm client must not be adoptable")
    assert_true(clients[1].stop_calls == 1 and timers[1].stopped == 1 and timers[1].closed == 1, vim.inspect({ clients[1].stop_calls, timers[1] }))
    warm:discard()
    assert_true(clients[1].stop_calls == 1, "second discard must be a no-op")

    -- 2. Passing an already-expired warm_client falls back to spawning a fresh client once
    local drv = agy.new({
      cmd = resolved.cmd,
      cwd = root,
      provider_cfg = {},
      warm_client = warm,
      on_event = function() end,
    })
    local start_calls, start_err, start_info = 0, nil, nil
    drv:start(nil, function(e, i)
      start_calls = start_calls + 1
      start_err, start_info = e, i
    end)
    assert_true(#clients == 2 and start_calls == 1 and start_err == nil and start_info.session_id == "agy-fresh", vim.inspect({ #clients, start_calls, start_err, start_info }))
    drv:stop()
    assert_true(clients[2].stop_calls == 1, "driver stop should stop fresh client once")

    -- 3. list_sessions cancel() stops client exactly once, is idempotent, and suppresses late callback
    local cb_calls = 0
    local cancel = agy.list_sessions(resolved, root, function()
      cb_calls = cb_calls + 1
    end)
    assert_true(#clients == 3 and clients[3].pending.list ~= nil and clients[3].stop_calls == 0, "listing in flight")
    cancel()
    assert_true(clients[3].stop_calls == 1 and not clients[3].running, "cancel must stop underlying client")
    cancel()
    assert_true(clients[3].stop_calls == 1, "repeated cancel must be idempotent without stopping again")
    -- Late response after cancel must not invoke user callback
    clients[3].pending.list(nil, { sessions = { { sessionId = "late" } } })
    assert_true(cb_calls == 0, "cancelled list_sessions must not invoke callback, got " .. tostring(cb_calls))
  end)
end)

run_test("agy: URL permissions require a host and preserve localhost ports only for execution", function()
  local event
  local drv = agy.new({ cwd = root, provider_cfg = {}, on_event = function(ev) event = ev end })
  local function check(name, url, expected)
    event = nil
    drv:_on_request("session/request_permission", {
      toolCall = { name = name, rawInput = { Url = url } },
      options = { { optionId = "allow", kind = "allow_once" } },
    }, function() error("unexpected auto-approval for " .. url) end)
    assert_true(event and event.type == "permission", url)
    local options = event.options
    if expected then
      assert_true(#options == 2 and options[2]._agy_rule == expected, url .. vim.inspect(options))
    else
      assert_true(#options == 1 and options[1].kind == "allow_once", url .. vim.inspect(options))
    end
  end

  check("read_url", "https:///x")
  check("read_url", "https://")
  check("read_url", "https://?q=x")
  check("execute_url", "http://#fragment")
  check("read_url", "https://example.org:8443/x", "read_url(example.org)")
  check("read_url", "example.org/x", "read_url(example.org)")
  check("read_url", "localhost:3000/x", "read_url(localhost)")
  check("execute_url", "localhost:3000/x", "execute_url(localhost:3000)")
  check("execute_url", "http://127.0.0.1:8080/", "execute_url(127.0.0.1:8080)")

  drv._always_allowed_rules["read_url(https:)"] = true
  check("read_url", "https:///x")
end)

run_test("agy: derives settings.json path from CLI flags/home, permission rules for URLs/reads/MCP, and edit_input_to_content", function()
  local tmp_home = vim.fn.tempname()
  vim.fn.mkdir(tmp_home, "p")

  local ok, err = pcall(function()
    with_stubs(vim.uv, { os_homedir = function() return tmp_home end }, function()
      -- 1. Default ~/.gemini/antigravity-cli/settings.json
      local default_path = tmp_home .. "/.gemini/antigravity-cli/settings.json"
      local events = {}
      local drv = agy.new({
        cmd = { "agy", "acp", "--stdio" },
        cwd = root,
        provider_cfg = {},
        on_event = function(ev) events[#events + 1] = ev end,
      })
      drv:_on_request("session/request_permission", {
        toolCall = {
          toolCallId = "t-browser",
          name = "open_browser_url",
          rawInput = { Url = "http://user:pass@localhost:3000/app" },
        },
        options = { { optionId = "allow", kind = "allow_once" }, { optionId = "deny", kind = "reject_once" } },
      }, function() end)
      assert_true(events[1].options[2].name == "Always allow: execute_url(localhost:3000)", vim.inspect(events[1].options))
      events[1].respond(events[1].options[2])
      local saved = vim.json.decode(table.concat(vim.fn.readfile(default_path), "\n"))
      assert_true(saved.permissions.allow[1] == "execute_url(localhost:3000)", vim.inspect(saved))

      -- 2. Custom --gemini-dir, --app-data-dir=..., --cli-dir-name flags in cmd & args
      local custom_path = tmp_home .. "/custom-gem/my-app/sub-cli/settings.json"
      local events2 = {}
      local drv2 = agy.new({
        cmd = { "agy", "--gemini-dir", "custom-gem", "--app-data-dir=my-app" },
        cwd = root,
        provider_cfg = { args = { "--cli-dir-name", "sub-cli" } },
        on_event = function(ev) events2[#events2 + 1] = ev end,
      })
      drv2:_on_request("session/request_permission", {
        toolCall = {
          toolCallId = "t-ext",
          name = "execute_url",
          rawInput = { url = "https://user:pw@Example.com:8443/path" },
        },
        options = { { optionId = "allow", kind = "allow_once" } },
      }, function() end)
      assert_true(events2[1].options[2].name == "Always allow: execute_url(Example.com)", vim.inspect(events2[1].options))
      events2[1].respond(events2[1].options[2])
      local saved2 = vim.json.decode(table.concat(vim.fn.readfile(custom_path), "\n"))
      assert_true(saved2.permissions.allow[1] == "execute_url(Example.com)", vim.inspect(saved2))

      -- 3. read_file/grep_search rule derivation, invalid path rejection, MCP ServerName/ToolName & mcp_a_b, edit_input_to_content
      local function ask(tc)
        local ev
        local d = agy.new({ cwd = root, provider_cfg = {}, on_event = function(e) ev = e end })
        d:_on_request("session/request_permission", {
          toolCall = tc,
          options = { { optionId = "allow", kind = "allow_once" }, { optionId = "deny", kind = "reject_once" } },
        }, function() end)
        return ev
      end

      local ev_read = ask({ name = "grep_search", rawInput = { SearchPath = "./lua/huddle" } })
      assert_true(ev_read.options[2].name == "Always allow: read_file(" .. root .. "/lua/huddle)", vim.inspect(ev_read.options))

      local ev_bad_path = ask({ name = "read_file", rawInput = { Path = "foo(bar).lua" } })
      assert_true(#ev_bad_path.options == 2, "path with parens must not synthesize allow_always: " .. vim.inspect(ev_bad_path.options))

      local ev_mcp1 = ask({ kind = "mcp", rawInput = { ServerName = "linear", ToolName = "create_issue" } })
      assert_true(ev_mcp1.options[2].name == "Always allow: mcp(linear/create_issue)", vim.inspect(ev_mcp1.options))

      local ev_mcp2 = ask({ name = "mcp_docs_search" })
      assert_true(ev_mcp2.options[2].name == "Always allow: mcp(docs/search)", vim.inspect(ev_mcp2.options))

      local ev_edit = ask({
        name = "edit_file",
        kind = "edit",
        rawInput = { Path = root .. "/a.lua", Target = "old", Replacement = "new" },
      })
      assert_true(ev_edit.tool_call.content and ev_edit.tool_call.content[1].oldText == "old" and ev_edit.tool_call.content[1].newText == "new", vim.inspect(ev_edit.tool_call.content))

      local ev_write = ask({
        name = "write_file",
        kind = "edit",
        rawInput = { Path = root .. "/b.lua", Content = "hello\n" },
      })
      assert_true(ev_write.tool_call.content and ev_write.tool_call.content[1].whole == true and ev_write.tool_call.content[1].newText == "hello\n", vim.inspect(ev_write.tool_call.content))
    end)
  end)

  vim.fn.delete(tmp_home, "rf")
  assert_true(ok, tostring(err))
end)

run_test("agy: mid-turn steer handles non-waiting error, _open_requests wait, STEER_MAX_TRIES, and _track_steers transitions", function()
  local events, pending = {}, {}
  local drv = agy.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  drv._session_id = "s-steer"
  drv._client = {
    is_running = function() return true end,
    request = function(_, method, params, cb)
      pending[#pending + 1] = { method = method, params = params, cb = cb }
    end,
    notify = function() end,
  }

  -- 1. Non-waiting error on steer immediately drops steer, emits error notice, and does not end active turn
  local turn_ends = {}
  drv:send_prompt("initial", function(e, r) turn_ends[#turn_ends + 1] = { err = e, res = r } end)
  assert_true(drv:steer("bad steer", "blk_bad"))
  assert_true(#pending == 2, "two prompt requests in flight")
  pending[2].cb({ message = "internal failure" }, nil)
  assert_true(#turn_ends == 0, "initial prompt still open")
  assert_true(vim.iter(events):any(function(ev) return ev.type == "steer_dropped" and ev.id == "blk_bad" end), vim.inspect(events))
  assert_true(vim.iter(events):any(function(ev) return ev.type == "notice" and ev.level == "error" and ev.text:find("internal failure", 1, true) ~= nil end), vim.inspect(events))

  -- _track_steers transitions: messageId -> thought -> tool_call emit steer_applied
  assert_true(drv:steer("good steer", "blk_good"))
  drv:_on_notification("session/update", { update = { sessionUpdate = "agent_message_chunk", messageId = "m1", content = { text = "hi" } } })
  assert_true(vim.iter(events):any(function(ev) return ev.type == "steer_applied" and ev.id == "blk_good" end), vim.inspect(events))

  pending[1].cb(nil, { stopReason = "end_turn" })
  pending[3].cb(nil, { stopReason = "end_turn" })
  assert_true(#turn_ends == 1 and turn_ends[1].err == nil and turn_ends[1].res.stop_reason == "end_turn", vim.inspect(turn_ends))

  -- 2. _open_requests > 0 defers retry until cleared, and STEER_MAX_TRIES stops retrying cleanly
  local deferred = {}
  with_stubs(vim, { defer_fn = function(fn) deferred[#deferred + 1] = fn end }, function()
    events, pending, turn_ends = {}, {}, {}
    drv._opts.on_event = function(ev) events[#events + 1] = ev end
    drv:send_prompt("base", function(e, r) turn_ends[#turn_ends + 1] = { err = e, res = r } end)
    assert_true(drv:steer("waiting steer", "blk_wait"))
    drv._open_requests = 1
    pending[2].cb({ message = "waiting for a permission or question answer" }, nil)
    assert_true(#deferred == 1 and #pending == 2, "retry scheduled")
    -- While _open_requests > 0, firing deferred reschedules without sending prompt
    table.remove(deferred, 1)()
    assert_true(#pending == 2 and #deferred == 1, "must wait while _open_requests > 0")

    -- Clear _open_requests and pump retries until STEER_MAX_TRIES (100) is reached
    drv._open_requests = 0
    local safety = 0
    while #deferred > 0 and safety < 120 do
      safety = safety + 1
      table.remove(deferred, 1)()
      local last_req = pending[#pending]
      last_req.cb({ message = "waiting for a permission or question answer" }, nil)
    end
    assert_true(safety == 99 and #deferred == 0, "should stop retrying at STEER_MAX_TRIES (1 + 99 = 100), got " .. tostring(safety))
    assert_true(vim.iter(events):any(function(ev) return ev.type == "steer_dropped" and ev.id == "blk_wait" end), "must emit steer_dropped after max tries")
    pending[1].cb(nil, { stopReason = "end_turn" })
    assert_true(#turn_ends == 1 and turn_ends[1].err == nil, vim.inspect(turn_ends))
  end)
end)

run_test("agy: set_mode fallback, effort mapping, elicitation schema ordering/types, and turn usage calculation", function()
  local events, requests = {}, {}
  local drv = agy.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  drv._session_id = "s-cfg"
  drv._client = {
    is_running = function() return true end,
    request = function(_, method, params, cb)
      requests[#requests + 1] = { method = method, params = params }
      if method == "session/set_mode" then
        cb({ message = "unsupported" })
      elseif method == "session/set_config_option" and params.value == "bad" then
        cb({ message = "invalid value" })
      elseif method == "session/set_config_option" then
        cb(nil, { configOptions = { { id = params.configId, currentValue = params.value } } })
      elseif method == "session/prompt" then
        cb(nil, {
          stopReason = "end_turn",
          usage = { inputTokens = 100, cachedReadTokens = 40, cachedWriteTokens = 10, outputTokens = 25, totalTokens = 175 },
        })
      end
    end,
  }

  -- set_mode falls back to session/set_config_option("mode", ...)
  local mode_err
  drv:set_mode("plan", function(e) mode_err = e or false end)
  assert_true(mode_err == false and drv._state.mode == "plan", vim.inspect({ mode_err, drv._state }))
  assert_true(requests[1].method == "session/set_mode" and requests[2].method == "session/set_config_option" and requests[2].params.configId == "mode", vim.inspect(requests))

  -- set_config_option("effort", "low") maps to thought_level, error does not mutate _state
  local eff_err, bad_err
  drv:set_config_option("effort", "low", function(e) eff_err = e or false end)
  assert_true(eff_err == false and requests[3].params.configId == "thought_level" and drv._state.effort == "low", vim.inspect(requests[3]))
  drv:set_config_option("effort", "bad", function(e) bad_err = e end)
  assert_true(bad_err and bad_err.message == "invalid value" and drv._state.effort == "low", "failed option must not mutate state")

  -- elicitation schema: propertyOrder, natural_less (q2 before q10), boolean default=false, enum+enumNames, array items.enum
  events = {}
  drv._opts.on_event = function(ev) events[#events + 1] = ev end
  drv:_on_request("elicitation/create", {
    mode = "form",
    message = "Survey",
    requestedSchema = {
      type = "object",
      properties = {
        q10 = { type = "string", enum = { "a", "b" }, enumNames = { "Alpha", "Beta" } },
        q2 = { type = "boolean", default = false },
        first = { type = "array", propertyOrder = 1, items = { enum = { "x", "y" } } },
      },
    },
  }, function() end)
  local qs = events[1].questions
  assert_true(#qs == 3 and qs[1].id == "first" and qs[2].id == "q2" and qs[3].id == "q10", vim.inspect(qs))
  assert_true(qs[1].is_multi_select == true and #qs[1].options == 2, vim.inspect(qs[1]))
  assert_true(qs[2].options[1].value == false and qs[2].options[1].label:find("default", 1, true) ~= nil, vim.inspect(qs[2].options))
  assert_true(qs[3].options[1].label == "Alpha" and qs[3].options[1].value == "a", vim.inspect(qs[3].options))

  -- normalize_usage on prompt result includes cached read+write tokens in turn.input, and suppresses used when _knows_context=true
  events = {}
  drv:_on_notification("session/update", { update = { sessionUpdate = "usage_update", used = 500, size = 10000 } })
  local turn_done = false
  drv:send_prompt("hi", function() turn_done = true end)
  assert_true(turn_done, "prompt finished")
  local last_usage = events[#events]
  assert_true(last_usage.type == "usage" and last_usage.used == nil, "should not overwrite context used once _knows_context=true: " .. vim.inspect(last_usage))
  assert_true(vim.deep_equal(last_usage.turn, { input = 150, cached = 40, output = 25 }), vim.inspect(last_usage.turn))
end)

run_test("agy: adopting a warm client with fork_at still forks instead of resuming in place", function()
  local requests = {}
  local fake_client = {
    is_running = function() return true end,
    set_handlers = function() end,
    request = function(_, method, params, cb)
      requests[#requests + 1] = { method = method, params = params }
      if method == "session/list" then
        cb(nil, { sessions = { { sessionId = "agy-orig", updatedAt = "2026-12-19T19:59:00Z" } } })
      elseif method == "session/fork" then
        cb(nil, { sessionId = "agy-orig-copy" })
      elseif method == "session/load" then
        cb(nil, { sessionId = params.sessionId })
      end
    end,
    stop = function() end,
  }
  local warm = {
    adapter = "agy",
    adopt = function()
      return {
        client = fake_client,
        capabilities = { loadSession = true, sessionCapabilities = { fork = true } },
      }
    end,
    discard = function() end,
  }
  local drv = agy.new({ cwd = root, provider_cfg = {}, warm_client = warm, on_event = function() end })
  local cb_calls, got_err, got_info = 0, nil, nil
  drv:start("agy-orig", function(e, i)
    cb_calls = cb_calls + 1
    got_err, got_info = e, i
  end, 1797710340)
  assert_true(cb_calls == 1 and got_err == nil and got_info and got_info.session_id == "agy-orig-copy", vim.inspect({ cb_calls, got_err, got_info, requests }))
  local methods = vim.tbl_map(function(r) return r.method end, requests)
  assert_true(vim.deep_equal(methods, { "session/list", "session/fork", "session/load" }), vim.inspect(methods))
  assert_true(requests[2].params.sessionId == "agy-orig", "session/fork must pass source sessionId: " .. vim.inspect(requests[2]))
  assert_true(requests[3].params.sessionId == "agy-orig-copy", "session/load must open forked copy: " .. vim.inspect(requests[3]))
end)

run_test("agy: stop discards unadopted warm client, suppresses on_exit, and unexpected exit notifies once", function()
  -- 1. stop() before start() discards warm_client
  local discarded = 0
  local d1 = agy.new({
    cwd = root,
    provider_cfg = {},
    warm_client = { discard = function() discarded = discarded + 1 end },
    on_event = function() end,
  })
  d1:stop()
  assert_true(discarded == 1, "unadopted warm_client must be discarded on stop")

  -- 2. Expected stop() suppresses on_exit; unexpected exit invokes on_exit(code, signal, false)
  local exits = {}
  local d2 = agy.new({
    cwd = root,
    provider_cfg = {},
    on_event = function() end,
    on_exit = function(code, signal, expected)
      exits[#exits + 1] = { code = code, signal = signal, expected = expected }
    end,
  })
  local handlers = d2:_client_handlers()
  d2._client = {
    stop = function()
      handlers.on_exit(0, 15)
    end,
  }
  d2:stop()
  assert_true(#exits == 0 and d2._client == nil, "stop() must suppress on_exit: " .. vim.inspect(exits))

  -- Unexpected exit when _stopping == false
  d2._client = { is_running = function() return false end }
  handlers.on_exit(2, 0)
  assert_true(#exits == 1 and vim.deep_equal(exits[1], { code = 2, signal = 0, expected = false }) and d2._client == nil, vim.inspect(exits))
end)

run_test("agy: adopted warm client cancels TTL timer, ignores late tick and discard, stays usable, and stops once", function()
  local resolved = { cmd = { "agy", "acp", "--stdio" }, provider_cfg = {} }
  local client, timer
  local client_count = 0

  local function make_client()
    client_count = client_count + 1
    local c = { running = false, stop_calls = 0, active_handlers = nil }
    function c:start()
      self.running = true
      return true
    end
    function c:is_running()
      return self.running
    end
    function c:set_handlers(h)
      self.active_handlers = h
    end
    function c:stop()
      self.running = false
      self.stop_calls = self.stop_calls + 1
    end
    function c:request(method, params, cb)
      if method == "initialize" then
        cb(nil, { agentCapabilities = { loadSession = true } })
      elseif method == "session/list" then
        cb(nil, { sessions = { { sessionId = "agy-keep", title = "Keep", updatedAt = "2026-12-19T19:59:00Z" } } })
      elseif method == "session/load" then
        cb(nil, { sessionId = params.sessionId, modes = { currentModeId = "auto", availableModes = { { id = "auto" } } } })
      elseif method == "session/prompt" then
        if self.active_handlers and self.active_handlers.on_notification then
          self.active_handlers.on_notification("session/update", {
            update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "still alive" } },
          })
        end
        cb(nil, { stopReason = "end_turn" })
      end
    end
    client = c
    return c
  end

  local warm
  with_stubs(jsonrpc, { new = function() return make_client() end }, function()
    with_stubs(vim.uv, {
      new_timer = function()
        local tm = { stopped = 0, closed = 0 }
        function tm:start(ms, _, cb)
          self.delay_ms = ms
          self.tick = cb
        end
        function tm:stop()
          self.stopped = self.stopped + 1
        end
        function tm:close()
          self.closed = self.closed + 1
        end
        timer = tm
        return tm
      end,
    }, function()
      agy.list_sessions(resolved, root, function(err, items, meta)
        assert_true(err == nil and #items == 1, tostring(err))
        warm = meta and meta.warm_client
      end, { keep_client = true, warm_ttl_ms = 60000 })
    end)

    assert_true(warm ~= nil and timer ~= nil and timer.stopped == 0 and timer.closed == 0, "warm client and timer active")

    -- Adopt warm client via AgyDriver:start()
    local events = {}
    local drv = agy.new({
      cmd = resolved.cmd,
      cwd = root,
      provider_cfg = {},
      warm_client = warm,
      on_event = function(ev) events[#events + 1] = ev end,
    })
    local start_err, start_info
    drv:start("agy-keep", function(e, i) start_err, start_info = e, i end)
    assert_true(client_count == 1 and start_err == nil and start_info.session_id == "agy-keep", vim.inspect({ client_count, start_err, start_info }))

    -- Adoption immediately cancels and closes the TTL timer, and cannot be adopted twice
    assert_true(timer.stopped == 1 and timer.closed == 1, "adopt must clear TTL timer: " .. vim.inspect(timer))
    assert_true(warm:adopt() == nil and not warm:is_running(), "adopted warm handle must not re-adopt")

    -- Late timer tick and explicit warm:discard() must not stop the adopted connection
    local drained = false
    timer.tick()
    vim.schedule(function() drained = true end)
    wait_for(function() return drained end, 1000, "late TTL callback drained")
    warm:discard()
    assert_true(client.stop_calls == 0 and client.running and drv:is_running(), "adopted client must stay running after late tick and discard: " .. vim.inspect(client))

    -- Adopted connection still handles prompts and notifications normally
    local prompt_calls, prompt_err, prompt_res = 0, nil, nil
    drv:send_prompt("ping", function(e, r)
      prompt_calls = prompt_calls + 1
      prompt_err, prompt_res = e, r
    end)
    assert_true(prompt_calls == 1 and prompt_err == nil and prompt_res.stop_reason == "end_turn", vim.inspect({ prompt_calls, prompt_err, prompt_res }))
    assert_true(vim.iter(events):any(function(ev) return ev.type == "assistant_delta" and ev.text == "still alive" end), vim.inspect(events))

    -- Explicit driver stop closes the underlying client exactly once
    drv:stop()
    drv:stop()
    assert_true(client.stop_calls == 1 and not client.running and not drv:is_running(), "final stop must stop client once: " .. vim.inspect(client))
  end)
end)

run_test("agy: session_info_update updates title and ignores empty or non-string titles", function()
  local events = {}
  local drv = agy.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  drv._session_id = "agy-title-1"

  -- Empty / missing / non-string titles produce no event
  for _, bad_title in ipairs({ "", 123, false }) do
    drv:_on_notification("session/update", { update = { sessionUpdate = "session_info_update", title = bad_title } })
  end
  drv:_on_notification("session/update", { update = { sessionUpdate = "session_info_update" } })
  assert_true(#events == 0, "empty/non-string titles must be ignored: " .. vim.inspect(events))

  -- Valid title emits session event with session_id and title
  drv:_on_notification("session/update", { update = { sessionUpdate = "session_info_update", title = "Refactor parser" } })
  assert_true(#events == 1 and events[1].type == "session" and events[1].session_id == "agy-title-1" and events[1].title == "Refactor parser", vim.inspect(events))
end)

run_test("agy: notification normalization, elicitation branches, rule edge cases, and unsupported methods", function()
  local events = {}
  local drv = agy.new({ cwd = root, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
  assert_true(drv:supports_resume() and drv:supports_list_sessions() and drv:steer_needs_answers(), "capability flags")

  -- Unknown notification ignored; string/array/non-table content; tool locations & non-diff content; command hints; usage cost variants
  drv:_on_notification("other/method", {})
  drv:_on_notification("session/update", { update = { sessionUpdate = "agent_message_chunk", content = "plain " } })
  drv:_on_notification("session/update", { update = { sessionUpdate = "agent_message_chunk", content = { "a", { text = "b" } } } })
  drv:_on_notification("session/update", { update = { sessionUpdate = "agent_message_chunk", content = 99 } })
  drv:_on_notification("session/update", {
    update = {
      sessionUpdate = "tool_call",
      toolCallId = "tc-loc",
      status = "weird",
      locations = { { path = root .. "/lua/a.lua", line = 12 } },
      content = {
        { type = "content", content = { text = "txt" } },
        { type = "terminal", output = "term" },
        { type = "custom", v = 1 },
      },
    },
  })
  drv:_on_notification("session/update", {
    update = {
      sessionUpdate = "available_commands_update",
      availableCommands = {
        { name = "c1", input = { hint = "h1" } },
        { name = "c2", argument_hint = "h2" },
        { name = "c3", argumentHint = "h3" },
        "c4",
      },
    },
  })
  drv:_on_notification("session/update", { update = { sessionUpdate = "usage_update", inputTokens = 10, outputTokens = 5, cost = 0.02 } })
  drv:_on_notification("session/update", { update = { sessionUpdate = "usage_update", total_cost_usd = 0.03 } })

  assert_true(events[1].text == "plain " and events[2].text == "ab", vim.inspect({ events[1], events[2] }))
  assert_true(events[3].status == "pending" and events[3].locations[1].path == "lua/a.lua" and events[3].locations[1].line == 12 and #events[3].content == 3, vim.inspect(events[3]))
  assert_true(events[4].commands[1].argument_hint == "h1" and events[4].commands[2].argument_hint == "h2" and events[4].commands[3].argument_hint == "h3" and events[4].commands[4].name == "c4", vim.inspect(events[4]))
  assert_true(events[5].used == 15 and events[5].cost == 0.02 and events[6].cost == 0.03, vim.inspect({ events[5], events[6] }))

  -- Elicitation: single-item enum branch, array items.oneOf, prop.anyOf, description/message fallback, natural_less leading zeros & prefix
  events = {}
  drv._opts.on_event = function(ev) events[#events + 1] = ev end
  drv:_on_request("elicitation/create", {
    mode = "form",
    message = "Top prompt",
    requestedSchema = {
      type = "object",
      properties = {
        q01 = { type = "string", anyOf = { { enum = { "v1" }, title = "V1", description = "d1" } }, description = "Desc Q01" },
        q1 = { type = "array", items = { oneOf = { { const = "a", title = "A" } } } },
        q = { type = "string" },
      },
    },
  }, function() end)
  local qs = events[1].questions
  assert_true(qs[1].id == "q" and qs[2].id == "q1" and qs[3].id == "q01", vim.inspect(qs))
  assert_true(qs[2].options[1].value == "a" and qs[3].question == "Desc Q01" and qs[3].options[1].value == "v1", vim.inspect(qs))

  -- Single property without title/description falls back to message
  events = {}
  drv:_on_request("elicitation/create", {
    mode = "form",
    message = "Only prompt",
    requestedSchema = { type = "object", properties = { sole = { type = "string" } } },
  }, function() end)
  assert_true(events[1].questions[1].question == "Only prompt", vim.inspect(events[1].questions[1]))

  -- Permission cancel, request_user_input string options & cancel, unsupported server method -32601, dot-MCP & tilde rule, idempotent settings persist
  local perm_reply, q_reply, unk_err
  events = {}
  drv:_on_request("session/request_permission", {
    toolCall = { toolCallId = "p1", name = "srv.tool", kind = "mcp" },
    options = { { optionId = "allow", kind = "allow_once" } },
  }, function(r) perm_reply = r end)
  assert_true(events[1].options[2].name == "Always allow: mcp(srv/tool)", vim.inspect(events[1].options))
  events[1].respond(nil)
  assert_true(perm_reply and perm_reply.outcome.outcome == "cancelled", vim.inspect(perm_reply))

  events = {}
  drv:_on_request("session/request_permission", {
    toolCall = { toolCallId = "p2", name = "read_file", rawInput = { Path = "~/demo.txt" } },
    options = { { optionId = "allow", kind = "allow_once" } },
  }, function() end)
  assert_true(events[1].options[2].name == "Always allow: read_file(" .. vim.fn.expand("~/demo.txt") .. ")", vim.inspect(events[1].options))

  events = {}
  drv:_on_request("session/request_user_input", {
    questions = { { id = "q1", question = "Pick", options = { "One", "Two" } } },
  }, function(r) q_reply = r end)
  assert_true(events[1].questions[1].options[1].label == "One", vim.inspect(events[1]))
  events[1].respond(nil)
  assert_true(q_reply and q_reply.cancelled == true, vim.inspect(q_reply))

  drv:_on_request("unknown/acp_method", {}, function(_, e) unk_err = e end)
  assert_true(unk_err and unk_err.code == -32601, vim.inspect(unk_err))
end)

run_test("agy: model_choices, _sync_current_model exact match, set_model fallback success, and not-running/RPC error paths", function()
  local drv = agy.new({ cwd = root, provider_cfg = {}, on_event = function() end })

  -- model_choices & _sync_current_model exact match without effort suffix
  drv._models = { availableModels = { { modelId = "plain-model", name = "Plain" }, { modelId = "m-low", name = "M (Low)" } } }
  assert_true(#drv:model_choices() == 2, vim.inspect(drv:model_choices()))
  drv._config_options = { { id = "model", currentValue = "plain-model" } }
  drv:_sync_current_model()
  assert_true(drv._models.currentModelId == "plain-model", tostring(drv._models.currentModelId))

  -- Not-running guards across all public methods
  local errs = {}
  local function rec(e) errs[#errs + 1] = e and e.message or false end
  drv:list_sessions(root, rec)
  drv:_open_session(nil, rec)
  drv:send_prompt("hi", rec)
  drv:set_mode("plan", rec)
  drv:set_model("m", rec)
  drv:set_config_option("mode", "plan", rec)
  assert_true(#errs == 6 and vim.iter(errs):all(function(m) return type(m) == "string" and m:find("not running", 1, true) ~= nil end), vim.inspect(errs))

  -- set_model succeeds via session/set_config_option fallback; set_config_option("mode") updates _state.mode; _apply_initial_overrides falls back to set_model
  local calls = {}
  drv._session_id = "s-1"
  drv._client = {
    is_running = function() return true end,
    request = function(_, method, params, cb)
      calls[#calls + 1] = { method = method, params = params }
      if method == "session/set_model" then
        cb({ message = "no set_model" })
      elseif method == "session/set_config_option" then
        cb(nil, { configOptions = { { id = params.configId, currentValue = params.value } } })
      elseif method == "session/list" then
        cb({ message = "list boom" })
      elseif method == "session/prompt" then
        cb({ message = "prompt failed hard" })
      end
    end,
  }
  local m_err, cfg_err, ls_err, p_err
  drv:set_model("gemini-x", function(e) m_err = e or false end)
  assert_true(m_err == false and drv._state.model == "gemini-x", vim.inspect({ m_err, drv._state }))
  drv:set_config_option("mode", "accept-edits", function(e) cfg_err = e or false end)
  assert_true(cfg_err == false and drv._state.mode == "accept-edits", vim.inspect({ cfg_err, drv._state }))
  drv:list_sessions(root, function(e) ls_err = e end)
  assert_true(ls_err and ls_err.message == "list boom", vim.inspect(ls_err))
  drv:send_prompt("go", function(e) p_err = e end)
  assert_true(p_err and p_err.message == "prompt failed hard", vim.inspect(p_err))

  -- Cold list_sessions error paths: start failure, initialize failure, session/list failure, and premature exit
  for _, fail_at in ipairs({ "start", "initialize", "session/list", "exit" }) do
    local got_e
    with_stubs(jsonrpc, {
      new = function(opts)
        return {
          start = function()
            if fail_at == "start" then return false, "enoent" end
            return true
          end,
          is_running = function() return true end,
          stop = function() end,
          set_handlers = function() end,
          request = function(_, method, _, cb)
            if fail_at == "exit" and method == "initialize" then
              opts.on_exit(1, 0)
            elseif method == fail_at then
              cb({ message = fail_at .. " err" })
            elseif method == "initialize" then
              cb(nil, {})
            end
          end,
        }
      end,
    }, function()
      agy.list_sessions({ cmd = { "agy" }, provider_cfg = {} }, root, function(e) got_e = e end)
    end)
    assert_true(got_e ~= nil, fail_at .. " must report error")
  end
end)

run_test("agy: start errors, initial model fallback, cancelled wait turn, set_mode init, session tie-break, and duplicate allow rule", function()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  local stderr_lines = {}

  -- 1. Cold start: client:start() failure clears _client and reports error; session/new RPC error reports error; on_stderr forwards
  with_stubs(jsonrpc, {
    new = function(opts)
      return {
        start = function() return false, "spawn failed" end,
        is_running = function() return false end,
        stop = function() end,
      }
    end,
  }, function()
    local drv = agy.new({ cwd = root, cmd = { "agy" }, provider_cfg = {}, on_event = function() end })
    local start_err
    drv:start(nil, function(e) start_err = e end)
    assert_true(start_err and start_err.message:find("spawn failed", 1, true) ~= nil, vim.inspect(start_err))
    assert_true(drv._client == nil, "failed start must clear _client")
  end)

  with_stubs(jsonrpc, {
    new = function(opts)
      return {
        start = function()
          opts.on_stderr("agy stderr line")
          return true
        end,
        is_running = function() return true end,
        stop = function() end,
        request = function(_, method, _, cb)
          if method == "initialize" then
            cb(nil, {})
          elseif method == "session/new" then
            cb({ message = "new session denied" })
          end
        end,
      }
    end,
  }, function()
    local drv = agy.new({
      cwd = root,
      cmd = { "agy" },
      provider_cfg = {},
      on_event = function() end,
      on_stderr = function(line) stderr_lines[#stderr_lines + 1] = line end,
    })
    local new_err
    drv:start(nil, function(e) new_err = e end)
    assert_true(new_err and new_err.message == "new session denied", vim.inspect(new_err))
    assert_true(stderr_lines[1] == "agy stderr line", vim.inspect(stderr_lines))
  end)

  -- 2. _apply_initial_overrides falls back to session/set_model when set_config_option("model") fails
  local model_calls = {}
  local ov_drv = agy.new({ cwd = root, cmd = { "agy" }, provider_cfg = { model = "gemini-fallback" }, on_event = function() end })
  ov_drv._session_id = "s-ov"
  ov_drv._models = { currentModelId = "gemini-old", availableModels = {} }
  ov_drv._client = {
    is_running = function() return true end,
    request = function(_, method, params, cb)
      model_calls[#model_calls + 1] = method
      if method == "session/set_config_option" then
        cb({ message = "unsupported config option" })
      elseif method == "session/set_model" then
        assert_true(params.modelId == "gemini-fallback", vim.inspect(params))
        cb(nil, {})
      end
    end,
  }
  local ov_done = false
  ov_drv:_apply_initial_overrides({ model = "gemini-fallback" }, false, function() ov_done = true end)
  assert_true(ov_done, "initial overrides must finish after set_model fallback")
  assert_true(model_calls[1] == "session/set_config_option" and model_calls[2] == "session/set_model", vim.inspect(model_calls))

  -- 3. Cancelling a prompt that fails with waiting-for-answer resolves turn_cb as cancelled
  local cancel_cb_res, cancel_cb_err
  local prompt_rpc_cb
  ov_drv._client = {
    is_running = function() return true end,
    request = function(_, method, _, cb)
      if method == "session/prompt" then prompt_rpc_cb = cb end
    end,
    notify = function() end,
  }
  ov_drv:send_prompt("hello", function(e, r)
    cancel_cb_err, cancel_cb_res = e, r
  end)
  ov_drv._cancelling = true
  prompt_rpc_cb({ message = "Session is waiting for a permission or question answer" })
  assert_true(cancel_cb_err == nil and cancel_cb_res and cancel_cb_res.stop_reason == "cancelled", vim.inspect({ cancel_cb_err, cancel_cb_res }))

  -- 4. set_mode initializes _modes from _config_options when _modes is nil
  ov_drv._modes = nil
  ov_drv._config_options = {
    { id = "mode", category = "mode", currentValue = "auto", options = { { value = "auto", name = "Auto" }, { value = "plan", name = "Plan" } } },
  }
  ov_drv._client = {
    is_running = function() return true end,
    request = function(_, method, _, cb)
      if method == "session/set_mode" then cb(nil, {}) end
    end,
  }
  local mode_err
  ov_drv:set_mode("plan", function(e) mode_err = e or false end)
  assert_true(mode_err == false and ov_drv._modes and ov_drv._modes.currentModeId == "plan", vim.inspect({ mode_err, ov_drv._modes }))

  -- 5. Session list tie-breaks equal timestamps by session_id and coerces non-string updatedAt
  local listed
  ov_drv._client = {
    is_running = function() return true end,
    request = function(_, method, _, cb)
      if method == "session/list" then
        cb(nil, {
          sessions = {
            { sessionId = "b-sess", updatedAt = "2026-01-01T10:00:00Z" },
            { sessionId = "a-sess", updatedAt = "2026-01-01T10:00:00Z" },
            { sessionId = "c-sess", updatedAt = 12345 },
          },
        })
      end
    end,
  }
  ov_drv:list_sessions(root, function(e, items)
    assert_true(e == nil, tostring(e))
    listed = items
  end)
  assert_true(#listed == 3 and listed[1].session_id == "a-sess" and listed[2].session_id == "b-sess" and listed[3].session_id == "c-sess" and listed[3].updated_at == "", vim.inspect(listed))

  -- 6. Persisting an already-saved allow rule via session/request_permission is idempotent
  local cfg_dir = root .. "/agy_home"
  local settings_path = cfg_dir .. "/app/cli/settings.json"
  local p_events = {}
  local p_drv = agy.new({
    cwd = root,
    cmd = { "agy", "--gemini-dir", cfg_dir, "--app-data-dir", "app", "--cli-dir-name", "cli" },
    provider_cfg = {},
    on_event = function(ev) p_events[#p_events + 1] = ev end,
  })
  local function allow_always_once(tc_id)
    local perm_resp
    p_drv:_on_request("session/request_permission", {
      toolCall = { toolCallId = tc_id, title = "Bash", kind = "execute", rawInput = { command = "git status" } },
      options = { { optionId = "once", kind = "allow_once", name = "Allow once" } },
    }, function(r) perm_resp = r end)
    local perm_ev = p_events[#p_events]
    assert_true(perm_ev and perm_ev.type == "permission", vim.inspect(perm_ev))
    local always_opt
    for _, opt in ipairs(perm_ev.options) do
      if opt.kind == "allow_always" then always_opt = opt end
    end
    assert_true(always_opt ~= nil, vim.inspect(perm_ev.options))
    perm_ev.respond(always_opt)
    assert_true(perm_resp and perm_resp.outcome and perm_resp.outcome.optionId == "once", vim.inspect(perm_resp))
  end
  allow_always_once("tc-save-1")
  p_drv._always_allowed_rules = {}
  allow_always_once("tc-save-2")
  for _, ev in ipairs(p_events) do
    assert_true(ev.type ~= "notice" or ev.level ~= "warn", "unexpected sync warning: " .. vim.inspect(ev))
  end
  local decoded = vim.json.decode(table.concat(vim.fn.readfile(settings_path), "\n"))
  assert_true(#decoded.permissions.allow == 1, vim.inspect(decoded))

  vim.fn.delete(root, "rf")
end)

run_test("agy: list_models parses bare ids alongside tab/space rows and handles spawn throw", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local script = dir .. "/fake-agy"
  vim.fn.writefile({
    "#!/bin/sh",
    "printf '\\033[2mFetching available models...\\033[0m\\n'",
    "printf 'bare-alpha\\n'",
    "printf 'tab-model\\tTab Friendly Name\\n'",
    "printf 'space-model  Space Friendly Name\\n'",
    "printf '  bare-beta  \\n'",
    "printf 'bare-alpha\\n'",
  }, script)
  vim.uv.fs_chmod(script, tonumber("755", 8))

  local ok_run, err_run = pcall(function()
    local done, got_err, got_models = false, nil, nil
    agy.list_models({ cmd = { script, "acp", "--stdio" } }, dir, function(e, models)
      got_err, got_models, done = e, models, true
    end)
    assert_true(vim.wait(5000, function() return done end, 10), "list_models timed out")
    assert_true(got_err == nil, tostring(got_err))
    assert_true(got_models and #got_models == 4, vim.inspect(got_models))
    assert_true(got_models[1].modelId == "bare-alpha" and got_models[1].name == "bare-alpha", vim.inspect(got_models[1]))
    assert_true(got_models[2].modelId == "tab-model" and got_models[2].name == "Tab Friendly Name", vim.inspect(got_models[2]))
    assert_true(got_models[3].modelId == "space-model" and got_models[3].name == "Space Friendly Name", vim.inspect(got_models[3]))
    assert_true(got_models[4].modelId == "bare-beta" and got_models[4].name == "bare-beta", vim.inspect(got_models[4]))

    -- Spawn throw reports error cleanly
    local throw_err
    with_stubs(vim, {
      system = function() error("spawn exploded") end,
    }, function()
      agy.list_models({ cmd = { script } }, dir, function(e) throw_err = e end)
    end)
    assert_true(throw_err and throw_err.message:find("Failed to run agy models", 1, true) ~= nil, vim.inspect(throw_err))
  end)
  vim.fn.delete(dir, "rf")
  assert_true(ok_run, tostring(err_run))
end)

run_test("agy: natural key ordering, warm client exit/dead adopt, settings IO failures, and protocol guards", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")

  local ok_run, err_run = pcall(function()
    -- 1. Natural sort with equal numeric prefix + trailing letters, plus non-table commands/schema/questions and default title
    local events = {}
    local drv = agy.new({ cwd = dir, cmd = { "agy" }, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
    drv:_on_notification("session/update", { update = { sessionUpdate = "available_commands_update", availableCommands = "bad" } })
    assert_true(events[#events].type == "commands" and #events[#events].commands == 0, vim.inspect(events[#events]))

    drv:_on_request("elicitation/create", {
      message = "Order test",
      requestedSchema = {
        type = "object",
        properties = {
          item2b = { type = "string", title = "Item 2B" },
          item2a = { type = "string", title = "Item 2A" },
          beta = { type = "string", title = "Beta" },
          alpha = { type = "string", title = "Alpha" },
        },
      },
    }, function() end)
    local q_ev = events[#events]
    assert_true(q_ev.type == "question" and #q_ev.questions == 4, vim.inspect(q_ev))
    local ids = vim.tbl_map(function(q) return q.id end, q_ev.questions)
    assert_true(vim.deep_equal(ids, { "alpha", "beta", "item2a", "item2b" }), vim.inspect(ids))

    drv:_on_request("elicitation/create", {
      requestedSchema = { type = "object" },
    }, function() end)
    assert_true(events[#events].type == "question" and events[#events].title == "User input requested" and #events[#events].questions == 0, vim.inspect(events[#events]))

    drv:_on_request("session/request_user_input", { questions = "not-a-table" }, function() end)
    assert_true(events[#events].type == "question" and events[#events].title == "User input requested" and #events[#events].questions == 0, vim.inspect(events[#events]))

    -- 2. Warm client unadopted on_exit closes timer & marks closed; dead client at adopt() returns nil
    local function test_warm_close(mode)
      local timers, handlers = {}, nil
      local running = true
      local warm
      with_stubs(vim.uv, {
        new_timer = function()
          local t_obj = { closed = false }
          function t_obj:start() end
          function t_obj:stop() end
          function t_obj:is_closing() return self.closed end
          function t_obj:close() self.closed = true end
          timers[#timers + 1] = t_obj
          return t_obj
        end,
      }, function()
        with_stubs(jsonrpc, {
          new = function()
            return {
              start = function() return true end,
              is_running = function() return running end,
              stop = function() running = false end,
              set_handlers = function(_, h) handlers = h end,
              request = function(_, method, _, cb)
                if method == "initialize" then cb(nil, { agentCapabilities = { loadSession = true } })
                elseif method == "session/list" then cb(nil, { sessions = {} })
                end
              end,
            }
          end,
        }, function()
          agy.list_sessions({ cmd = { "agy" }, provider_cfg = {} }, dir, function(e, _, meta)
            assert_true(e == nil, tostring(e))
            warm = meta and meta.warm_client
          end, { keep_client = true, warm_ttl_ms = 60000 })
        end)
      end)
      assert_true(warm ~= nil and #timers == 1, "expected warm client and timer")
      if mode == "on_exit" then
        handlers.on_exit(1, 0)
        assert_true(timers[1].closed, "on_exit must close TTL timer")
        assert_true(warm:adopt() == nil, "adopt after unadopted on_exit must return nil")
      else
        running = false
        assert_true(warm:adopt() == nil, "adopt on dead client must return nil")
        assert_true(timers[1].closed, "dead adopt must close TTL timer")
      end
    end
    test_warm_close("on_exit")
    test_warm_close("dead_adopt")

    -- 3. Permission rule invalid inputs (non-table toolCall, non-string path, invalid URLs) produce no allow_always
    local bad_tcs = {
      "not-a-table",
      { toolCallId = "r1", title = "read_file", kind = "read", rawInput = { file_path = 123 } },
      { toolCallId = "u1", title = "web_fetch", kind = "fetch", rawInput = { url = "https://example.com/a b" } },
      { toolCallId = "u2", title = "web_fetch", kind = "fetch", rawInput = { url = "/only-path" } },
      { toolCallId = "u3", title = "web_fetch", kind = "fetch", rawInput = { url = "https://user@:8080/path" } },
    }
    for _, tc in ipairs(bad_tcs) do
      drv:_on_request("session/request_permission", {
        toolCall = tc,
        options = { { optionId = "once", kind = "allow_once", name = "Allow once" } },
      }, function() end)
      local pev = events[#events]
      assert_true(pev.type == "permission" and #pev.options == 1, vim.inspect(pev))
    end

    -- 4. persist_agy_allow_rule failure paths: no HOME, ENOTDIR lstat, mkdir error, read-only dir open temp error
    local function try_allow_always(cmd_args)
      local pevs = {}
      local pd = agy.new({ cwd = dir, cmd = cmd_args, provider_cfg = {}, on_event = function(ev) pevs[#pevs + 1] = ev end })
      pd:_on_request("session/request_permission", {
        toolCall = { toolCallId = "tc-io", title = "Bash", kind = "execute", rawInput = { command = "git status" } },
        options = { { optionId = "once", kind = "allow_once", name = "Allow once" } },
      }, function() end)
      local pev = pevs[#pevs]
      local always_opt
      for _, opt in ipairs(pev.options) do
        if opt.kind == "allow_always" then always_opt = opt end
      end
      assert_true(always_opt ~= nil, "expected allow_always")
      pev.respond(always_opt)
      local warn
      for _, ev in ipairs(pevs) do
        if ev.type == "notice" and ev.level == "warn" then warn = ev.text end
      end
      return warn
    end

    -- 4a. Missing HOME / os_homedir -> could not resolve path
    local orig_home = vim.env.HOME
    local ok_h, err_h = pcall(function()
      vim.env.HOME = ""
      with_stubs(vim.uv, { os_homedir = function() return nil end }, function()
        local w = try_allow_always({ "agy" })
        assert_true(w and w:find("could not resolve agy settings.json path", 1, true) ~= nil, tostring(w))
      end)
    end)
    vim.env.HOME = orig_home
    assert_true(ok_h, tostring(err_h))

    -- 4b. Parent path is a regular file -> fs_lstat returns ENOTDIR -> failed to read
    local blocker = dir .. "/blocker_file"
    vim.fn.writefile({ "x" }, blocker)
    local w_enotdir = try_allow_always({ "agy", "--gemini-dir", blocker, "--app-data-dir", "app", "--cli-dir-name", "cli" })
    assert_true(w_enotdir and w_enotdir:find("failed to read", 1, true) ~= nil, tostring(w_enotdir))

    -- 4c. Read-only existing directory -> the temp file, or a directory in it, cannot be created.
    -- Refused here and not with chmod, which does not stop root, and does nothing on some file systems.
    local ro_dir = dir .. "/ro_cli"
    vim.fn.mkdir(ro_dir, "p")
    local in_ro_dir = { "agy", "--gemini-dir", ro_dir, "--app-data-dir", ".", "--cli-dir-name", "." }
    local below_ro_dir = { "agy", "--gemini-dir", ro_dir, "--app-data-dir", "sub", "--cli-dir-name", "cli" }
    local io_open, mkdir, refused = io.open, vim.fn.mkdir, {}
    local function is_ro(path) return vim.startswith(path, ro_dir .. "/") end
    with_stubs(io, { open = function(path, mode)
      if not (is_ro(path) and mode:find("w", 1, true)) then return io_open(path, mode) end
      refused[#refused + 1] = "open"
      return nil, path .. ": Permission denied", 13
    end }, function()
      with_stubs(vim.fn, { mkdir = function(path, ...)
        if not is_ro(path) then return mkdir(path, ...) end
        refused[#refused + 1] = "mkdir"
        error("Vim:E739: Cannot create directory " .. path .. ": permission denied", 0)
      end }, function()
        local w_open = try_allow_always(in_ro_dir)
        assert_true(w_open and w_open:find("failed to open temp file", 1, true) and w_open:find("Permission denied", 1, true), tostring(w_open))
        local w_mk = try_allow_always(below_ro_dir)
        assert_true(w_mk and w_mk:find("failed to create directory", 1, true) and w_mk:find("E739", 1, true), tostring(w_mk))
      end)
    end)
    assert_true(vim.deep_equal(refused, { "open", "mkdir" }), vim.inspect(refused))
    assert_true(#vim.fn.readdir(ro_dir) == 0, "nothing is left behind: " .. vim.inspect(vim.fn.readdir(ro_dir)))
    -- Both are saved once the directory can be written.
    for _, args in ipairs({ in_ro_dir, below_ro_dir }) do
      local w = try_allow_always(args)
      assert_true(w == nil, tostring(w))
    end
    for _, path in ipairs({ "/settings.json", "/sub/cli/settings.json" }) do
      assert_true(vim.fn.filereadable(ro_dir .. path) == 1, "saved: " .. path)
    end

    -- 5. cancel() before start, stale prompt callback after turn change, and set_mode when _modes==nil and _config_options=={}
    drv:cancel()
    local stale_cb
    drv._session_id = "s-guard"
    drv._client = {
      is_running = function() return true end,
      request = function(_, method, _, cb)
        if method == "session/prompt" then stale_cb = cb
        elseif method == "session/set_mode" then cb(nil, {})
        end
      end,
      notify = function() end,
    }
    local turn_calls = 0
    drv:send_prompt("hi", function() turn_calls = turn_calls + 1 end)
    drv._turn_cb = nil
    stale_cb(nil, { stopReason = "end_turn" })
    assert_true(turn_calls == 0, "stale prompt callback must be ignored")

    drv._modes = nil
    drv._config_options = {}
    local mode_err
    drv:set_mode("plan", function(e) mode_err = e or false end)
    assert_true(mode_err == false and drv._modes and drv._modes.currentModeId == "plan", vim.inspect({ mode_err, drv._modes }))
  end)

  vim.fn.delete(dir, "rf")
  assert_true(ok_run, tostring(err_run))
end)

---Run fn(dir, open, command) with a CLI of its own, a process that speaks JSON-RPC.
---open(replies, flags) gives a driver for it, with its events; command(replies, flags) only its command, and a function for
---the methods it was asked. `replies.capabilities` is what it can do. Otherwise, `replies` has for each method what it answers, in order:
---{ result = any } or { error = table }. A prompt asks for permission to run `git status`, and its text is the answer it got.
local function with_scripted_cli(fn)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local script = dir .. "/cli.lua"
  vim.fn.writefile(vim.split([[
local replies = vim.json.decode(table.concat(vim.fn.readfile(arg[1]), "\n"))
local function send(msg)
  msg.jsonrpc = "2.0"
  io.stdout:write(vim.json.encode(msg), "\n")
  io.stdout:flush()
end
for line in io.stdin:lines() do
  local msg = vim.json.decode(line)
  if msg.method then vim.fn.writefile({ msg.method }, arg[1] .. ".log", "a") end
  if msg.method == "initialize" then
    send({ id = msg.id, result = { protocolVersion = 1, agentCapabilities = replies.capabilities or { loadSession = true } } })
  elseif msg.method == "session/prompt" then
    send({ id = "ask", method = "session/request_permission", params = {
      toolCall = { toolCallId = "t1", title = "Bash", kind = "execute", rawInput = { command = "git status" } },
      options = { { optionId = "once", kind = "allow_once", name = "Allow once" } },
    } })
    local answer = vim.json.decode(io.stdin:read("*l"))
    send({ method = "session/update", params = { update = {
      sessionUpdate = "agent_message_chunk", content = { type = "text", text = vim.json.encode(answer.result) },
    } } })
    send({ id = msg.id, result = { stopReason = "end_turn" } })
  elseif msg.id then
    local reply = table.remove(replies[msg.method] or {}, 1) or { error = { code = -32601, message = "unexpected " .. msg.method } }
    send({ id = msg.id, result = reply.result, error = reply.error })
  end
end]], "\n"), script)
  local drivers, plans = {}, 0
  local function command(replies, flags)
    plans = plans + 1
    local plan = dir .. "/replies" .. plans .. ".json"
    vim.fn.writefile({ vim.json.encode(replies) }, plan)
    return vim.list_extend({ vim.v.progpath, "--clean", "-l", script, plan }, flags or {}), function()
      return vim.fn.readfile(plan .. ".log")
    end
  end
  local function open(replies, flags)
    local events = {}
    local cmd = command(replies, flags)
    local drv = agy.new({ cwd = dir, cmd = cmd, provider_cfg = {}, on_event = function(ev) events[#events + 1] = ev end })
    drivers[#drivers + 1] = drv
    return drv, events
  end
  local ok, err = pcall(fn, dir, open, command)
  for _, drv in ipairs(drivers) do drv:stop() end
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

---Call fn(cb), and return what cb gets. It has to be called once.
local function answer_of(what, fn)
  local calls = {}
  fn(function(err, res) calls[#calls + 1] = { err = err, res = res } end)
  wait_for(function() return #calls > 0 end, 5000, what)
  assert_true(#calls == 1, what .. ": " .. vim.inspect(calls))
  return calls[1].err, calls[1].res
end

local function session_state()
  return {
    configOptions = {
      { id = "mode", category = "mode", type = "select", currentValue = "default", options = { { value = "default", name = "Default" }, { value = "plan", name = "Plan" } } },
      { id = "thought_level", category = "thought_level", type = "select", currentValue = "low", options = { { value = "low", name = "Low" }, { value = "high", name = "High" } } },
    },
    models = { currentModelId = "m1", availableModels = { { modelId = "m1", name = "One" }, { modelId = "m2", name = "Two" } } },
  }
end

run_test("agy: settings that cannot be read after the check stay as they are, and the answer still counts", function()
  with_scripted_cli(function(dir, open)
    local flags = { "--gemini-dir", dir, "--app-data-dir", "app", "--cli-dir-name", "cli" }
    local settings = dir .. "/app/cli/settings.json"
    vim.fn.mkdir(vim.fs.dirname(settings), "p")
    local before = { '{"theme":"dark","permissions":{"allow":["command(ls)"]}}' }
    vim.fn.writefile(before, settings)

    ---Answer "always" to the question of a prompt, and return the warnings. Another prompt must not ask again.
    local function allow_always()
      local drv, events = open({ ["session/load"] = { { result = session_state() } } }, flags)
      assert_true(answer_of("start", function(cb) drv:start("s1", cb) end) == nil, "start")
      local function of_type(kind) return vim.tbl_filter(function(ev) return ev.type == kind end, events) end
      local err = answer_of("prompt", function(cb)
        drv:send_prompt("go", cb)
        wait_for(function() return #of_type("permission") == 1 end, 5000, "the question")
        local question = of_type("permission")[1]
        for _, opt in ipairs(question.options) do
          if opt.kind == "allow_always" then question.respond(opt) end
        end
      end)
      assert_true(err == nil, vim.inspect(err))
      assert_true(answer_of("second prompt", function(cb) drv:send_prompt("again", cb) end) == nil, "second prompt")
      assert_true(#of_type("permission") == 1, "allowed for the session, so it is not asked again")
      local answers = of_type("assistant_delta")
      assert_true(#answers == 2, vim.inspect(answers))
      for _, ev in ipairs(answers) do
        assert_true(vim.deep_equal(vim.json.decode(ev.text), { outcome = { outcome = "selected", optionId = "once" } }), ev.text)
      end
      return vim.tbl_map(function(ev) return ev.level .. ": " .. ev.text end, of_type("notice"))
    end

    local readfile, refused, notices = vim.fn.readfile, 0, nil
    with_stubs(vim.fn, { readfile = function(path, ...)
      if path ~= settings then return readfile(path, ...) end
      refused = refused + 1
      error("Vim:E484: Can't open file " .. path, 0)
    end }, function() notices = allow_always() end)
    assert_true(refused == 1, "refused " .. refused)
    assert_true(vim.deep_equal(notices, { "warn: Allowed for this session, but failed to sync rule to agy settings: failed to read " .. settings }), vim.inspect(notices))
    assert_true(vim.deep_equal(vim.fn.readfile(settings), before), "the settings are as before")
    assert_true(vim.deep_equal(vim.fn.readdir(vim.fs.dirname(settings)), { "settings.json" }), "no other file is left")

    -- The same when it can be read: the rule is added to what is there.
    notices = allow_always()
    assert_true(#notices == 0, vim.inspect(notices))
    local saved = vim.json.decode(table.concat(vim.fn.readfile(settings), "\n"))
    assert_true(saved.theme == "dark" and #saved.permissions.allow == 2 and saved.permissions.allow[1] == "command(ls)", vim.inspect(saved))
    assert_true(saved.permissions.allow[2]:find("git status", 1, true), vim.inspect(saved))
  end)
end)

run_test("agy: an answer that is not an object changes no session state, and the request still counts", function()
  with_scripted_cli(function(_, open)
    local refuse = { error = { code = -32601, message = "not supported" } }
    for _, scalar in ipairs({ 7, "done", true }) do
      local what = vim.inspect(scalar)
      local bad = { result = scalar }
      local changed = session_state()
      changed.sessionId = "s2"
      changed.configOptions[2].currentValue = "high"
      local drv, events = open({
        ["session/load"] = { { result = session_state() } },
        ["session/set_mode"] = { bad, refuse },
        ["session/set_model"] = { bad, refuse },
        -- For the effort, the mode and model that were refused above, and the effort again.
        ["session/set_config_option"] = { bad, bad, bad, { result = changed } },
      })
      local err, info = answer_of("start", function(cb) drv:start("s1", cb) end)
      assert_true(err == nil and info.session_id == "s1" and info.models.currentModelId == "m1", vim.inspect({ err, info }))

      ---One request, which has to succeed, tell about the configuration once, and keep the rest.
      local function request(name, key, value, fn)
        local count = #events
        local e = answer_of(name, fn)
        assert_true(e == nil, what .. ", " .. name .. ": " .. vim.inspect(e))
        assert_true(#events == count + 1 and events[#events].type == "config", what .. ", " .. name .. ": " .. vim.inspect(vim.list_slice(events, count + 1)))
        assert_true(drv._state[key] == value, what .. ", " .. name .. ": " .. vim.inspect(drv._state))
        return events[#events]
      end
      local function kept(name)
        assert_true(drv:is_running() and drv._session_id == "s1", what .. ", " .. name .. ": " .. tostring(drv._session_id))
        assert_true(#drv._config_options == 2 and drv._config_options[2].currentValue == "low", what .. ", " .. name .. ": " .. vim.inspect(drv._config_options))
        assert_true(#drv._models.availableModels == 2, what .. ", " .. name .. ": " .. vim.inspect(drv._models))
      end
      local ev = request("mode", "mode", "plan", function(cb) drv:set_mode("plan", cb) end)
      assert_true(ev.modes.currentModeId == "plan", vim.inspect(ev.modes))
      kept("mode")
      ev = request("model", "model", "m2", function(cb) drv:set_model("m2", cb) end)
      assert_true(ev.models.currentModelId == "m2", vim.inspect(ev.models))
      kept("model")
      request("effort", "effort", "high", function(cb) drv:set_config_option("effort", "high", cb) end)
      kept("effort")
      request("mode as an option", "mode", "default", function(cb) drv:set_mode("default", cb) end)
      kept("mode as an option")
      request("model as an option", "model", "m1", function(cb) drv:set_model("m1", cb) end)
      kept("model as an option")
      -- An object is taken over, also after all those.
      ev = request("effort with an object", "effort", "high", function(cb) drv:set_config_option("effort", "high", cb) end)
      assert_true(drv._session_id == "s2" and ev.config_options[2].currentValue == "high", vim.inspect({ drv._session_id, ev.config_options }))

      -- Resuming knows the id of the session without the answer.
      drv = open({ ["session/load"] = { bad }, ["session/set_mode"] = { { result = vim.empty_dict() } } })
      err, info = answer_of("start", function(cb) drv:start("s1", cb) end)
      assert_true(err == nil and info.session_id == "s1" and #info.config_options == 0, what .. ": " .. vim.inspect({ err, info }))
      assert_true(answer_of("mode", function(cb) drv:set_mode("plan", cb) end) == nil and drv._state.mode == "plan", what .. ": usable after it")
    end
  end)
end)

run_test("agy: a new session without a valid id fails to start, and is never ready", function()
  with_scripted_cli(function(dir, open, command)
    local session_mod = require("huddle.session")
    local message = "agy did not return a session id"

    ---Start a session as a chat does, and wait until that is over.
    local function start(replies, id, fork_at)
      local cmd, methods = command(replies)
      local ready = 0
      local session = session_mod.new("agy_ids", { name = "agy_ids", adapter = "agy", cmd = cmd }, { cwd = dir, on_change = function(kind)
        if kind == "ready" then ready = ready + 1 end
      end })
      local ok, err = pcall(function()
        session:start(id, fork_at)
        wait_for(function() return session.state ~= "starting" end, 5000, "the start")
      end)
      local result = {
        state = session.state, started = session._started, id = session.session_id, methods = methods(), ready = ready,
        errors = vim.tbl_map(function(b) return b.text end, vim.tbl_filter(function(b) return b.kind == "notice" and b.level == "error" end, session.blocks)),
      }
      session:stop()
      assert_true(ok, tostring(err))
      return result
    end

    -- With the state of a session, which must not make up for the missing id.
    local without_id = session_state()
    local cases = { { result = vim.empty_dict() }, { result = without_id }, { result = 7 }, { result = "s1" }, { result = true }, { result = false }, { result = vim.NIL } }
    for _, id in ipairs({ "", 42, true, { "s1" }, vim.NIL }) do
      cases[#cases + 1] = { result = vim.tbl_extend("force", session_state(), { sessionId = id }) }
    end
    for _, case in ipairs(cases) do
      local what = vim.inspect(case.result)
      local function replies()
        return { ["session/new"] = { case }, ["session/set_mode"] = { { result = vim.empty_dict() } } }
      end
      local drv, events = open(replies())
      local err, info = answer_of("start", function(cb) drv:start(nil, cb) end)
      assert_true(type(err) == "table" and err.message == message and info == nil, what .. ": " .. vim.inspect({ err, info }))
      assert_true(drv._session_id == nil and #events == 0, what .. ": " .. vim.inspect({ drv._session_id, events }))

      local got = start(replies())
      assert_true(got.state == "error" and not got.started and got.id == nil and got.ready == 0, what .. ": " .. vim.inspect(got))
      assert_true(vim.deep_equal(got.errors, { "Failed to start session: " .. message }), what .. ": " .. vim.inspect(got))
      -- It does not go on to set the mode.
      assert_true(vim.deep_equal(got.methods, { "initialize", "session/new" }), what .. ": " .. vim.inspect(got.methods))
    end

    local function starts(what, want_id, methods, got)
      assert_true(got.state == "idle" and got.started and got.ready == 1 and #got.errors == 0, what .. ": " .. vim.inspect(got))
      assert_true(got.id == want_id and vim.deep_equal(vim.list_slice(got.methods, 1, #methods), methods), what .. ": " .. vim.inspect(got))
    end
    local valid = { result = vim.tbl_extend("force", session_state(), { sessionId = "s-new" }) }
    starts("new", "s-new", { "initialize", "session/new" }, start({ ["session/new"] = { valid } }))
    -- Who resumes knows the id, so the answer does not have to repeat it.
    starts("load", "s1", { "initialize", "session/load" }, start({ ["session/load"] = { { result = vim.empty_dict() } } }, "s1"))
    starts("resume", "s1", { "initialize", "session/resume" }, start({ capabilities = vim.empty_dict(), ["session/resume"] = { { result = vim.empty_dict() } } }, "s1"))
    starts("fork", "s-copy", { "initialize", "session/list", "session/fork", "session/load" }, start({
      capabilities = { loadSession = true, sessionCapabilities = { fork = true } },
      ["session/list"] = { { result = { sessions = { { sessionId = "s1", updatedAt = "2026-12-19T19:59:00Z" } } } } },
      ["session/fork"] = { { result = { sessionId = "s-copy" } } },
      ["session/load"] = { { result = vim.empty_dict() } },
    }, "s1", 1797710340))
  end)
end)
