---Each part of the compound conditions between a driver and the chat: session, transport, jsonrpc, state, and task_store.
local t = require("helpers")
local jsonrpc = require("huddle.jsonrpc")
local session = require("huddle.session")
local state = require("huddle.state")
local task_store = require("huddle.task_store")
local transport = require("huddle.transport")

local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function has(text, part)
  assert_true(type(text) == "string" and text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin: " .. tostring(text))
end

local function pluck(list, key)
  return vim.tbl_map(function(item)
    if item[key] == nil then return false end
    return item[key]
  end, list)
end

---Run fn(dir) with a state directory of its own.
local function with_state(fn)
  local dir, stdpath = vim.fn.tempname(), vim.fn.stdpath
  vim.fn.mkdir(dir, "p")
  state._reset_cache()
  local ok, err = pcall(with_stubs, vim.fn, {
    stdpath = function(what) return what == "state" and dir or stdpath(what) end,
  }, function() fn(dir) end)
  state._reset_cache()
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

---A session whose driver is played by the test. `s.driver` records the calls, `h` has the handlers that the session gave it.
local function new_session(opts, cfg)
  local s, h
  local driver = { running = true, steers = {}, prompts = {}, stops = 0, set = {} }
  function driver:start(_, done) done(nil, self.info or {}) end
  function driver:is_running() return self.running end
  function driver:send_prompt(text, done)
    table.insert(self.prompts, text)
    self.done = done
  end
  function driver:can_steer() return true end
  function driver:steer(text, id)
    table.insert(self.steers, text)
    self.steer_id = id
    return true
  end
  function driver:cancel() self.cancelled = true end
  function driver:stop() self.stops = self.stops + 1 end
  for _, name in ipairs({ "set_mode", "set_model" }) do
    driver[name] = function(self, value, cb)
      table.insert(self.set, value)
      cb(self.refuse)
    end
  end
  function driver:set_config_option(id, value, cb)
    table.insert(self.set, { id, value })
    cb(self.refuse)
  end
  with_stubs(require("huddle.drivers"), { get = function()
    return { new = function(config)
      h = config
      return driver
    end }
  end }, function()
    s = session.new("conditions", vim.tbl_extend("force", { adapter = "fake", cmd = {} }, cfg or {}), opts)
  end)
  return s, h, driver
end

---A session with a turn that runs.
local function busy_session(opts)
  local s, h, driver = new_session(opts)
  s:start()
  assert_true(s:send_prompt("work"))
  return s, h.on_event, driver, h
end

local function last(s) return s.blocks[#s.blocks] end

-- Session: start and end -----------------------------------------------------------------------------------------------

run_test("session conditions: the directory, the hint and the model of a session, by who sets them", function()
  with_state(function()
    local function config(opts, cfg) return select(2, new_session(opts, cfg)) end
    eq({ config({ cwd = "/o" }, { cwd = "/p" }).cwd, config(nil, { cwd = "/p" }).cwd, config().cwd }, { "/o", "/p", vim.fn.getcwd() })
    local function hint(opts, cfg)
      local s, _, driver = new_session(opts, cfg)
      driver.start = function(_, _, done) done({ message = "Unauthorized" }) end
      s:start()
      return s.blocks[1].text:match("Hint: (.*)$")
    end
    eq({ hint({ auth_hint = "o" }, { auth_hint = "p" }), hint(nil, { auth_hint = "p" }), hint() }, { "o", "p", "sign in to this provider first." })
    local s = new_session({ block_prefix = "x_" })
    s:add_notice("info", "a")
    eq(s.blocks[1].id, "x_blk_1")

    eq(config().provider_cfg.model, nil)
    state.set_last_model("conditions", "last")
    eq(config().provider_cfg.model, "last")
    eq(config(nil, { provider_cfg = { model = "" } }).provider_cfg.model, "last")
    eq(config(nil, { provider_cfg = { model = "own" } }).provider_cfg.model, "own")
  end)
  -- A client that cannot be discarded is no reason to fail.
  eq(new_session({ warm_client = { adapter = "other" } }).state, "starting")
  eq({ session.new("missing", {}, { warm_client = {} }).state, session.new("missing", {}).state }, { "error", "error" })
end)

run_test("session conditions: what an error says", function()
  local function start_error(err)
    local s, _, driver = new_session()
    driver.start = function(_, _, done) done(err) end
    s:start()
    return s.blocks[1].text
  end
  eq(start_error({ message = "no", code = 5 }), "Failed to start session: no (code=5)")
  eq(start_error({ message = "no (5)", code = 5 }), "Failed to start session: no (5)", "the code is in it already")
  eq(start_error({ message = "no" }), "Failed to start session: no")
  eq(start_error("text"), "Failed to start session: text")
  has(start_error({ message = "AUTH missing" }), "\nHint: ")
  has(start_error({ message = "please login" }), "\nHint: ")
end)

run_test("session conditions: a failed start has the output of a CLI that has ended", function()
  local function text(running, lines)
    local s, h, driver = new_session()
    driver.start = function(_, _, done)
      for _, line in ipairs(lines) do h.on_stderr(line) end
      driver.running = running
      done({ message = "no" })
    end
    s:start()
    return s.blocks[1].text
  end
  eq({ text(false, { "a", "b" }), text(true, { "a" }), text(false, {}) }, { "Failed to start session: no\na\nb", "Failed to start session: no", "Failed to start session: no" })
end)

run_test("session conditions: an exit is an error if the CLI failed or was killed", function()
  local function exit(code, signal)
    local s, h = new_session()
    s:start()
    h.on_exit(code, signal, false)
    return s.blocks[1] and s.blocks[1].text or false
  end
  eq({ exit(0, 0), exit(1, 0), exit(0, 9) }, { false, "CLI process exited (code=1, signal=0)", "CLI process exited (code=0, signal=9)" })
end)

run_test("session conditions: without a driver, every request is refused", function()
  local s = session.new("missing", {})
  s._started = true
  eq({ s:send_prompt("hi") }, { false, "session is not ready" })
  for _, name in ipairs({ "apply_mode", "apply_model" }) do
    local err
    s[name](s, "x", function(e) err = e.message end)
    s[name](s, "x")
    eq(err, "session not ready")
  end
  local err
  s:apply_config_option("mode", "x", function(e) err = e.message end)
  s:apply_config_option("mode", "x")
  eq(err, "session not ready")
  s._turn_active = true
  eq({ s:steer("hi") }, { false, "turn already in progress (press cancel first)" })
  s:cancel()
  eq(s.state, "error")
  s:stop()
  eq(s.state, "stopped")
  s = new_session()
  s:cancel()
  eq({ s.state, s:send_prompt("hi") }, { "starting", false, "session is not ready" })
end)

-- Session: turns -------------------------------------------------------------------------------------------------------

run_test("session conditions: a prompt needs a text, and shows another one if it is given", function()
  local s, _, driver = new_session()
  s:start()
  eq({ s:send_prompt(nil) }, { false, "prompt is empty" })
  eq({ s:send_prompt(" \n") }, { false, "prompt is empty" })
  s:send_prompt(" real ", nil, { shown = "short" })
  eq({ driver.prompts, last(s).text, s.input_history }, { { "real" }, "short", { "real" } })
  eq({ s:steer(nil) }, { false, "prompt is empty" })
  s:steer(" more ", { shown = "m" })
  eq({ driver.steers, last(s).text }, { { "more" }, "m" })
  s:steer("plain", {})
  eq(last(s).text, "plain")
  driver.done(nil, {})
  s:send_prompt("next", nil, {})
  eq(last(s).text, "next")
end)

run_test("session conditions: the end of a turn says how it went, for the turn and for what waited", function()
  local function finish(err, res, prepare)
    local s, on_event, driver = busy_session()
    on_event({ type = "tool_call", id = "t", status = "running" })
    s:steer("more")
    local steer = last(s)
    if prepare then prepare(s, on_event) end
    driver.done(err, res)
    return { s.last_outcome, s.blocks[2].status, steer.steer, last(s).kind == "notice" and last(s).text or false }, s
  end
  eq((finish(nil, { stop_reason = "end_turn" })), { "done", "running", "applied", false })
  eq((finish(nil, {})), { "done", "running", "applied", false })
  eq((finish(nil, nil)), { "done", "running", "applied", false })
  eq((finish(nil, { stop_reason = "max_tokens" })), { "done", "running", "applied", "Turn stopped: max_tokens" })
  eq((finish(nil, { stop_reason = "cancelled" })), { "cancelled", "cancelled", "dropped", "Turn stopped: cancelled" })
  eq((finish(nil, { stop_reason = "interrupted" })), { "cancelled", "cancelled", "dropped", "Turn stopped: interrupted" })
  eq((finish({ message = "no" }, nil)), { "failed", "failed", "dropped", "Prompt failed: no" })
  eq((finish("no", "text")), { "failed", "failed", "dropped", "Prompt failed: no" })
  for name, want in pairs({ idle = "idle", stopped = "stopped", error = "error" }) do
    local _, s = finish(nil, {}, function(one) one.state = name end)
    eq(s.state, want)
  end
end)

run_test("session conditions: an error that the agent has said already is not repeated", function()
  local function finish(err, ...)
    local s, on_event, driver = busy_session()
    for _, event in ipairs({ ... }) do on_event(event) end
    driver.done(err)
    return last(s).text
  end
  local said = { type = "assistant_delta", text = "no credit\n" }
  eq(finish({ message = "no credit" }, said), "Prompt failed")
  eq(finish({ message = "no credit", code = 5 }, said), "Prompt failed (code=5)")
  eq(finish("no credit", said), "Prompt failed")
  eq(finish({ message = "other" }, said), "Prompt failed: other")
  eq(finish({ message = "no credit" }, { type = "thought_delta", text = "no credit" }), "Prompt failed: no credit")
  eq(finish({ message = "no credit" }), "Prompt failed: no credit")
  eq(finish({ message = "no credit" }, { type = "tool_call", id = "t" }), "Prompt failed: no credit")
  -- The prompt itself is not an answer, and neither is the one of an earlier turn.
  local s, _, driver = new_session()
  s:start()
  s:_on_event({ type = "assistant_delta", text = "work" })
  s:send_prompt("work")
  driver.done({ message = "work" })
  eq(last(s).text, "Prompt failed: work")
end)

run_test("session conditions: a message to a running turn needs an agent that takes it", function()
  local s, _, driver = busy_session()
  for _, text in ipairs({ "/compact", "/a:b-c now", "/x\nmore" }) do
    eq({ s:steer(text) }, { false, "slash commands cannot be sent while a turn is running" })
  end
  eq({ (s:steer("/tmp/file is odd")), (s:steer("see /compact")) }, { true, true })
  driver.steer = function() return false end
  eq({ s:steer("x") }, { false, "failed to send message" })
  driver.steer = function() return false, "gone" end
  eq({ s:steer("x") }, { false, "gone" })
  driver.can_steer = function() return false end
  eq({ s:steer("x") }, { false, "turn already in progress (press cancel first)" })
  driver.can_steer = nil
  eq({ s:steer("x") }, { false, "turn already in progress (press cancel first)" })
  eq(#s.blocks, 3, "what was refused is not shown")
end)

run_test("session conditions: messages are held while a request is open, if the agent wants that", function()
  local function steer(needs_answers, ask)
    local s, on_event, driver = busy_session()
    driver.steer_needs_answers = needs_answers
    if ask then on_event({ type = "permission" }) end
    eq((s:steer("more")), true)
    return s, driver
  end
  local yes, no = function() return true end, function() return false end
  eq({ #select(2, steer(yes, false)).steers, #select(2, steer(no, true)).steers, #select(2, steer(nil, true)).steers }, { 1, 1, 1 })
  local s, driver = steer(yes, true)
  eq(driver.steers, {})
  s:resolve_permission(s.pending_permissions[1], { optionId = "a" })
  eq(driver.steers, { "more" })
  s, driver = steer(yes, true)
  s:cancel()
  s.state = "cancelling"
  driver.steers = {}
  s._pre_perm_state = nil
  driver.done(nil, { stop_reason = "cancelled" })
  eq({ driver.steers, s.state }, { {}, "idle" }, "after a cancel it is not sent")
end)

run_test("session conditions: after a cancel, an answer neither resumes the turn nor sends what was held", function()
  local yes = function() return true end
  local once, allow = { kind = "reject_once", optionId = "no" }, { kind = "allow_once", optionId = "yes" }
  local function ask(on_event, answers)
    on_event({ type = "permission", options = { allow, once }, respond = function(choice) table.insert(answers, choice and choice.optionId or "none") end })
  end
  ---A turn with open requests and a held message; `cancel` tells whether the user cancels it.
  local function held(requests, cancel, writing)
    local s, on_event, driver = busy_session()
    driver.steer_needs_answers = yes
    if writing then on_event({ type = "assistant_delta", text = "a" }) end
    local answers = {}
    for _ = 1, requests do ask(on_event, answers) end
    local open = vim.list_slice(s.pending_permissions)
    local ok, _, blk = s:steer("more")
    eq({ ok, blk.steer, driver.steers }, { true, "waiting", {} })
    if cancel then
      s:cancel()
      eq({ s.state, driver.cancelled }, { "cancelling", true })
    end
    return s, driver, open, blk, answers, on_event
  end
  ---The turn ends, and the next one has nothing left of it.
  local function finish(s, driver, blk, on_event, res)
    driver.done(nil, res or { stop_reason = "cancelled" })
    eq({ s.state, blk.steer, #s.pending_permissions, driver.steers, driver.prompts }, { "idle", "dropped", 0, {}, { "work" } })
    eq({ s._held_steers, s._reject_reasons }, { {}, {} })
    assert_true(s:send_prompt("next"))
    ask(on_event, {})
    eq(s.state, "permission")
    s:resolve_permission(s.pending_permissions[1], allow)
    eq({ s.state, driver.steers, driver.prompts }, { "thinking", {}, { "work", "next" } })
  end

  for _, writing in ipairs({ false, true }) do
    for _, res in ipairs({ { stop_reason = "cancelled" }, { stop_reason = "end_turn" } }) do
      local s, driver, open, blk, answers, on_event = held(1, true, writing)
      s:resolve_permission(open[1], allow)
      eq({ s.state, driver.steers, answers }, { "cancelling", {}, { "yes" } })
      on_event({ type = "assistant_delta", text = "b" })
      eq(s.state, "cancelling", "late text")
      eq({ s:steer("late") }, { false, "turn is being cancelled" })
      finish(s, driver, blk, on_event, res)
    end
  end

  -- A rejection, with a reason that the agent takes with the answer, or that would be a message.
  for i, inline in ipairs({ true, false, false }) do
    local s, driver, open, blk, answers, on_event = held(1, true)
    driver.takes_reject_reason = function() return inline end
    s:reject_permission(open[1], "why")
    eq({ s.state, driver.steers, answers }, { "cancelling", {}, { "no" } })
    finish(s, driver, blk, on_event, i == 3 and { stop_reason = "end_turn" } or nil)
    local notices = vim.tbl_filter(function(b) return b.text == "The rejection reason was not sent to the agent" end, s.blocks)
    eq(#notices, inline and 0 or 1)
  end

  -- More than one request, also one that comes after the cancel.
  local s, driver, open, blk, answers, on_event = held(2, true)
  s:resolve_permission(open[2], allow)
  eq({ s.state, driver.steers, #s.pending_permissions }, { "cancelling", {}, 1 })
  ask(on_event, answers)
  eq(s.state, "cancelling", "a late request")
  s:resolve_permission(open[1], nil)
  s:resolve_permission(s.pending_permissions[1], allow)
  eq({ s.state, driver.steers, answers }, { "cancelling", {}, { "yes", "none", "yes" } })
  on_event({ type = "question", questions = { { question = "Which?" } } })
  eq(s.state, "cancelling", "a late question")
  s:resolve_permission(s.pending_permissions[1], allow)
  eq({ s.state, driver.steers }, { "cancelling", {} })
  finish(s, driver, blk, on_event)

  -- Without a cancel, the message goes out once, after the last answer, and the reason after it.
  for _, writing in ipairs({ false, true }) do
    s, driver, open, blk = held(2, false, writing)
    s:resolve_permission(open[1], allow)
    eq({ s.state, driver.steers }, { "permission", {} })
    s:resolve_permission(open[2], allow)
    eq({ s.state, driver.steers, driver.steer_id, s._held_steers }, { writing and "streaming" or "thinking", { "more" }, blk.id, {} })
    driver.done(nil, { stop_reason = "end_turn" })
    eq({ s.state, blk.steer, driver.steers }, { "idle", "applied", { "more" } })
  end
  s, driver, open = held(1, false)
  s:reject_permission(open[1], "why")
  eq({ s.state, driver.steers }, { "thinking", { "more", 'I rejected "tool action". Reason: why' } })
end)

run_test("session conditions: only the message that waits is marked, and the agent thinks again if it was writing", function()
  local function apply(event, prepare)
    local s, on_event = busy_session()
    on_event({ type = "assistant_delta", text = "a" })
    s:steer("one")
    local one = last(s)
    s:steer("two")
    if prepare then prepare(s, on_event) end
    on_event({ type = event, id = one.id })
    return s, one
  end
  local s, one = apply("steer_applied")
  eq({ s.state, one.steer, last(s).steer, pluck(s.blocks, "text") }, { "thinking", "applied", "waiting", { "work", "a", "one", "two" } })
  s, one = apply("steer_dropped")
  eq({ s.state, one.steer }, { "streaming", "dropped" })
  s = apply("steer_applied", function(_, on_event) on_event({ type = "permission" }) end)
  eq(s.state, "permission")
  for _, name in ipairs({ "cancelling", "thinking" }) do
    s = apply("steer_applied", function(other) other.state = name end)
    eq(s.state, name)
  end
  s = apply("steer_applied", function(other) other._turn_active = false end)
  eq(s.state, "streaming", "no turn runs")
  -- The agent can take them in another order.
  s = apply("none")
  s:_on_event({ type = "steer_applied", id = last(s).id })
  eq({ pluck(s.blocks, "text"), pluck(s.blocks, "steer") }, { { "work", "a", "two", "one" }, { false, false, "applied", "waiting" } })
  -- The same message a second time changes nothing.
  s, one = apply("steer_applied")
  s:_on_event({ type = "steer_dropped", id = one.id })
  eq(one.steer, "applied")
end)

-- Session: events ------------------------------------------------------------------------------------------------------

run_test("session conditions: text goes on in the last block of its kind and its parent", function()
  local s, on_event = busy_session()
  for _, kind in ipairs({ "assistant", "thought" }) do
    local event = kind .. "_delta"
    for _, part in ipairs({ { nil, "a" }, { nil, "b" }, { "p", "c" }, { "p", "d" }, { nil, "e" } }) do
      on_event({ type = event, parent_id = part[1], text = part[2] })
    end
    on_event({ type = event })
    on_event({ type = event, text = "" })
  end
  on_event({ type = "user" })
  on_event({ type = "user", text = "" })
  eq(vim.tbl_map(function(blk) return { blk.kind, blk.text } end, vim.list_slice(s.blocks, 2)), {
    { "assistant", "ab" }, { "assistant", "cd" }, { "assistant", "e" }, { "thought", "ab" }, { "thought", "cd" }, { "thought", "e" },
  })
  local empty, _, _ = new_session()
  empty:_on_event({ type = "thought_delta", text = "x" })
  eq(#empty.blocks, 1)
  empty = new_session()
  empty:_on_event({ type = "assistant_delta", text = "x" })
  eq(#empty.blocks, 1)
end)

run_test("session conditions: what comes in changes the state only during a turn, and not over a request", function()
  local function after(event, from, prepare)
    local s, on_event = busy_session()
    if prepare then prepare(s, on_event) end
    if from then s.state = from end
    on_event(event)
    return s.state
  end
  local function ask(_, on_event) on_event({ type = "permission" }) end
  local function over(s) s._turn_active = false end
  local say, think = { type = "assistant_delta", text = "a" }, { type = "thought_delta", text = "a" }
  eq({ after(say), after(say, nil, ask), after(say, "idle", over) }, { "streaming", "permission", "idle" })
  eq({ after(think, "streaming"), after(think, "idle"), after(think, "cancelling") }, { "thinking", "thinking", "cancelling" })
  eq({ after(think, nil, ask), after(think, "idle", over) }, { "permission", "idle" })
  eq(after(think, "streaming", function(s) s.pending_permissions = { {} } end), "streaming")

  local done = { type = "tool_call", id = "t", status = "completed" }
  for _, status in ipairs({ "completed", "failed", "cancelled" }) do
    eq(after({ type = "tool_call", id = "t", status = status }, "streaming"), "thinking")
  end
  eq({ after(done, "idle"), after(done, "cancelling"), after(done, "streaming", over) }, { "thinking", "cancelling", "streaming" })
  eq({ after({ type = "tool_call", id = "t", status = "running" }, "streaming"), after(done, "streaming", function(s) s.pending_permissions = { {} } end) }, { "streaming", "streaming" })
  for _, status in ipairs({ "pending", "running", "in_progress" }) do
    eq(after(done, "streaming", function(_, on_event) on_event({ type = "tool_call", id = "other", status = status }) end), "streaming", status)
  end
  -- A tool of an earlier turn does not count, also if a message was sent meanwhile. Only a tool can run.
  eq(after(done, "streaming", function(s)
    table.insert(s.blocks, 1, { kind = "tool_call", status = "running" })
    table.insert(s.blocks, { kind = "plan", status = "running" })
  end), "thinking")
  eq(after(done, "streaming", function(s, on_event)
    on_event({ type = "tool_call", id = "other", status = "running" })
    table.insert(s.blocks, { kind = "user", steer = "applied" })
  end), "streaming", "a message to this turn does not begin another")
end)

run_test("session conditions: the time of thinking goes on while it thinks", function()
  local s = busy_session()
  local now = 100
  with_stubs(vim.uv, { hrtime = function() return now end }, function()
    s.state = "streaming"
    s:_set_state("thinking")
    now = 200
    s:_set_state("thinking")
    eq(s._thinking_started_ns, 100)
    s:_set_state("streaming")
    eq(s._thinking_started_ns, nil)
    s:_set_state("thinking")
    eq(s._thinking_started_ns, 200)
    s._thinking_started_ns = nil
    s:_set_state("thinking")
    eq(s._thinking_started_ns, 200)
  end)
end)

run_test("session conditions: a tool call keeps its times, its output and its defaults", function()
  local now = 100
  with_stubs(vim.uv, { hrtime = function() return now end }, function()
    local reasons = {}
    local s, on_event = busy_session({ on_change = function(reason) reasons[#reasons + 1] = reason end })
    on_event({ type = "tool_call" })
    local blk = last(s)
    eq({ blk.tool_call_id, blk.title, blk.status, blk.started_ns }, { "tool_2", "tool_2", "pending", 100 })
    now = 200
    on_event({ type = "tool_call", id = blk.tool_call_id, status = "running" })
    eq({ blk.started_ns, blk.ended_ns }, { 100 })
    on_event({ type = "tool_call", id = blk.tool_call_id, status = "completed" })
    now = 300
    on_event({ type = "tool_call", id = blk.tool_call_id, status = "failed" })
    eq({ blk.started_ns, blk.ended_ns }, { 100, 200 }, "the first end counts")

    on_event({ type = "tool_call", id = "late", status = "completed", title = "T" })
    blk = last(s)
    eq({ blk.title, blk.started_ns, blk.ended_ns }, { "T" })
    on_event({ type = "tool_call", id = "late", status = "failed" })
    eq({ blk.started_ns, blk.ended_ns }, {}, "it was never seen to run")
    on_event({ type = "tool_call", id = "late", status = "running" })
    eq(blk.started_ns, 300)

    on_event({ type = "tool_call", id = "out", status = "running", raw_output = { 1 }, append_output = "a" })
    blk = last(s)
    eq(blk.raw_output, "a")
    reasons = {}
    on_event({ type = "tool_call", id = "out", append_output = "b" })
    on_event({ type = "tool_call", id = "out", append_output = "" })
    on_event({ type = "tool_call", id = "out", append_output = 5 })
    on_event({ type = "tool_call", id = "out", status = "running", append_output = "c" })
    on_event({ type = "tool_call", id = "out", status = "completed", append_output = "d" })
    eq({ blk.raw_output, reasons }, { "abcd", { "tool_stream", "tool", "tool", "tool_stream", "tool" } })
  end)
end)

run_test("session conditions: a failed turn ends its own open tools, and only those", function()
  local s, on_event, driver = busy_session()
  on_event({ type = "tool_call", id = "old", status = "running" })
  driver.done(nil, {})
  s:send_prompt("again")
  on_event({ type = "plan" })
  last(s).status = "running"
  on_event({ type = "tool_call", id = "done", status = "completed" })
  on_event({ type = "tool_call", id = "open", status = "running" })
  s._tool_blocks.open.started_ns = nil
  driver.done({ message = "no" })
  local function status(id) return s._tool_blocks[id].status end
  eq({ status("old"), status("done"), status("open"), s._turn_plan_block }, { "running", "completed", "failed" })
  eq({ s.blocks[4].status, s._tool_blocks.open.ended_ns }, { "running" })
  s._tool_blocks.old.ended_ns = 7
  s:stop()
  eq({ status("old"), status("open"), s._tool_blocks.old.ended_ns }, { "cancelled", "failed", 7 })
end)

run_test("session conditions: the id and the title of a session change only to a new value", function()
  local reasons = {}
  local s = new_session({ on_change = function(reason) reasons[#reasons + 1] = reason end })
  local function send(fields)
    reasons = {}
    s:_on_event(vim.tbl_extend("force", { type = "session" }, fields))
    return { s.session_id, s.title, #reasons }
  end
  eq(send({ session_id = "a", title = "T" }), { "a", "T", 1 })
  eq(send({ session_id = "a", title = "T" }), { "a", "T", 0 })
  eq(send({}), { "a", "T", 0 })
  eq(send({ session_id = "b" }), { "b", "T", 1 })
end)

run_test("session conditions: a plan, a notice and the usage without some of their parts", function()
  local s, on_event = busy_session()
  on_event({ type = "plan", entries = "x" })
  eq(last(s).entries, {})
  on_event({ type = "notice" })
  eq({ last(s).level, last(s).text }, { "info", "" })
  on_event({ type = "usage", used = 1, size = 2, cost = 3 })
  on_event({ type = "usage" })
  eq(s.usage, { used = 1, size = 2, cost = 3 })
  on_event({ type = "usage", used = 4, size = 5, cost = 6 })
  eq(s.usage, { used = 4, size = 5, cost = 6 })
end)

run_test("session conditions: a question has a title, from itself or from its first question", function()
  local s, on_event = busy_session()
  local function ask(event)
    on_event(vim.tbl_extend("force", { type = "question" }, event))
    local blk = last(s)
    return blk.tool_call.title, blk.questions, blk.options
  end
  eq({ ask({ title = "T", questions = { { question = "Q" } }, options = { { optionId = "a" } } }) }, { "T", { { question = "Q" } }, { { optionId = "a" } } })
  eq((ask({ title = "", questions = { { question = "Q", header = "H" } } })), "Q")
  eq((ask({ questions = { { header = "H" } } })), "H")
  eq((ask({ questions = { {} } })), "User input requested")
  eq({ ask({ questions = "x", options = "x" }) }, { "User input requested", {}, {} })
end)

run_test("session conditions: a request shows the changes of its own content, or those of its tool", function()
  local s, on_event = busy_session()
  local function files(tool_call)
    on_event({ type = "permission", tool_call = tool_call, options = "x" })
    eq(last(s).options, {})
    return pluck(last(s).changes or {}, "path")
  end
  local function diff(path) return { { type = "diff", path = path, file = path, oldText = "a", newText = "b" } } end
  on_event({ type = "tool_call", id = "t", content = diff("/of-tool") })
  local own = files({ toolCallId = "t", content = diff("/own") })
  local of_tool = files({ toolCallId = "t" })
  eq({ #own, #of_tool, #files({ toolCallId = "other" }), #files({}), #files(nil) }, { 1, 1, 0, 0, 0 })
  has(own[1], "own")
  has(of_tool[1], "of-tool")
end)

-- Session: answers -----------------------------------------------------------------------------------------------------

run_test("session conditions: an answer has a name, and the turn goes on as it was", function()
  local function answer(option, from, prepare)
    local s, on_event = busy_session()
    if from then s.state = from end
    local got = "none"
    on_event({ type = "permission", respond = function(choice) got = choice end })
    local blk = last(s)
    if prepare then prepare(s) end
    s:resolve_permission(blk, option)
    return { blk.perm_state, blk.chosen_label, s.state }, got
  end
  eq({ answer({ optionId = "a", name = "A", reason = "one\ntwo" }, "streaming") }, { { "resolved", "A: one two", "streaming" }, { optionId = "a", name = "A", reason = "one\ntwo" } })
  eq((answer({ optionId = "a" }, "thinking")), { "resolved", "a", "thinking" })
  eq({ answer({ name = "A" }, "idle") }, { { "cancelled", "Cancelled", "thinking" }, nil })
  eq((answer(nil, "streaming", function(s) s._turn_active = false end)), { "cancelled", "Cancelled", "idle" })
  eq((answer(nil, "streaming", function(s) s._turn_active, s.state = false, "stopped" end)), { "cancelled", "Cancelled", "stopped" })
  local s = new_session()
  s:resolve_permission(nil)
  s:reject_permission(nil, "x")
  eq(#s.blocks, 0)
end)

run_test("session conditions: a rejection takes the option for once, and the reason goes where the agent can read it", function()
  local function reject(options, takes, tool_call)
    local s, on_event, driver = busy_session()
    driver.takes_reject_reason = takes
    local got
    on_event({ type = "permission", options = options, tool_call = tool_call, respond = function(choice) got = choice end })
    s:reject_permission(last(s), "why")
    return got and got.optionId, got and got.reason, driver.steers[1]
  end
  local yes, no = function() return true end, function() return false end
  local once, always, always2 = { kind = "reject_once", optionId = "once" }, { kind = "reject_always", optionId = "always" }, { kind = "reject_always", optionId = "always2" }
  eq({ reject({ { kind = "allow_once", optionId = "yes" }, always, once }, yes) }, { "once", "why" })
  eq({ reject({ once, always }, yes) }, { "once", "why" })
  eq({ reject({ always, always2 }, yes) }, { "always", "why" })
  local function told(name) return string.format('I rejected "%s". Reason: why', name) end
  eq({ reject({ once }, no, { title = "a\nb", name = "no" }) }, { "once", "why", told("a b") })
  eq({ reject({ once }, nil, { name = "N" }) }, { "once", "why", told("N") })
  eq({ reject({ { kind = "allow_once", optionId = "yes" } }, yes) }, { nil, nil, told("tool action") }, "it has no option to reject")
end)

run_test("session conditions: a reason that was not sent in the turn goes out after it, unless the turn failed", function()
  local function finish(err, res)
    local s, on_event, driver = busy_session()
    driver.can_steer = nil
    on_event({ type = "permission" })
    s:reject_permission(last(s), "why")
    eq(#driver.prompts, 1)
    driver.done(err, res)
    return #driver.prompts, last(s).text
  end
  eq(finish(nil, { stop_reason = "end_turn" }), 2)
  for _, case in ipairs({ { { message = "no" } }, { nil, { stop_reason = "cancelled" } }, { nil, { stop_reason = "interrupted" } } }) do
    eq({ finish(case[1], case[2]) }, { 1, "The rejection reason was not sent to the agent" })
  end
end)

-- Session: settings ----------------------------------------------------------------------------------------------------

run_test("session conditions: the mode and the model are named by their option, or else by the session", function()
  local function labels(fields)
    local s = new_session()
    for key, value in pairs(fields) do s[key] = value end
    return { s:mode_label(), s:model_label() }
  end
  eq(labels({}), { "", "" })
  eq(labels({ modes = {}, models = {} }), { "", "" })
  eq(labels({ modes = { currentModeId = "m" }, models = { currentModelId = "x" } }), { "m", "x" })
  eq(labels({ config_options = { { id = "mode" }, { id = "model" } }, modes = { currentModeId = "m" }, models = { currentModelId = "x", availableModels = { { modelId = "y", name = "Y" }, { modelId = "x", name = "X" } } } }), { "m", "X" })
  eq(labels({ models = { currentModelId = "x", availableModels = { { modelId = "x" } } } })[2], "x")
  eq(labels({ config_options = { { id = "a", category = "mode", currentValue = "plan" }, { id = "b", category = "model", currentValue = "x", options = { { value = "y", name = "Y" }, { value = "x", name = "X" } } } }, modes = { currentModeId = "no" } }), { "plan", "X" })
  eq(labels({ config_options = { { id = "model", currentValue = "x", options = { { value = "x" } } } } })[2], "x")
end)

run_test("session conditions: a mode in the options is the mode of the session", function()
  local function modes(options, before)
    local s = new_session()
    s.modes = before
    s:_on_event({ type = "config", config_options = options })
    return s.modes
  end
  eq(modes({ { id = "mode", currentValue = "a" } }), { currentModeId = "a" })
  eq(modes({ { id = "x", category = "mode", currentValue = "a" } }, { currentModeId = "b", availableModes = {} }), { currentModeId = "a", availableModes = {} })
  eq(modes({ { id = "mode" }, { id = "model", currentValue = "x" } }, { currentModeId = "b" }), { currentModeId = "b" })
  eq(modes({ { id = "model", currentValue = "x" } }), nil)
end)

run_test("session conditions: only a model that was accepted is the last one", function()
  with_state(function()
    local s, _, driver = new_session()
    s:start()
    local function after(...)
      s:apply_config_option(...)
      return state.get_last_model("conditions") or false
    end
    eq({ after("mode", "plan"), after("model", nil), after("model", "") }, { false, false, false })
    eq({ after("model", 5), after("mode", "plan") }, { "5", "5" })
    driver.refuse = { message = "no" }
    eq({ after("model", "other"), last(s).text }, { "5", "Failed to set model: no" })
  end)
end)

-- Transport ------------------------------------------------------------------------------------------------------------

---Run fn(pipe, handlers, got) with a process that the test plays.
local function with_process(opts, fn)
  local got = { lines = {}, errors = {}, exits = {}, writes = {}, kills = {} }
  local handlers = {}
  local proc = {
    write = function(_, data) got.writes[#got.writes + 1] = data == nil and "closed" or data end,
    kill = function(_, signal) got.kills[#got.kills + 1] = signal end,
  }
  with_stubs(vim, { system = function(_, sys, on_exit)
    handlers.out, handlers.err, handlers.exit = sys.stdout, sys.stderr, on_exit
    return proc
  end }, function()
    local pipe = transport.new(vim.tbl_extend("force", {
      cmd = { "x" }, on_line = function(line) table.insert(got.lines, line) end, on_stderr = function(line) table.insert(got.errors, line) end,
      on_exit = function(...) table.insert(got.exits, { ... }) end,
    }, opts or {}))
    fn(pipe, handlers, got)
  end)
end

local function settle()
  local done = false
  vim.schedule(function() done = true end)
  t.wait_for(function() return done end, 1000, "the scheduled calls")
end

run_test("transport conditions: a process needs a command, and nothing is sent without one that runs", function()
  for _, cmd in ipairs({ false, {} }) do
    eq({ transport.new({ cmd = cmd or nil, on_line = function() end }):start() }, { false, "provider command is empty" })
  end
  with_process(nil, function(pipe, handlers, got)
    eq({ pipe:is_running(), pipe:signal(2), pipe:send("a") }, { false, false, false, "transport is not running" })
    pipe:kill_now()
    pipe:stop()
    eq(got.kills, {})
  end)
  with_process(nil, function(pipe, handlers, got)
    pipe:start()
    eq({ pipe:is_running(), pipe:signal(2), pipe:send("a") }, { true, true, true })
    eq({ got.kills, got.writes }, { { 2 }, { "a\n" } })
    handlers.exit({ code = 0, signal = 0 })
    eq({ pipe:is_running(), pipe:signal(2), (pipe:send("a")) }, { false, false, false })
    pipe:stop()
    eq({ got.kills, got.writes }, { { 2 }, { "a\n" } }, "it has ended")
    settle()
  end)
  with_process(nil, function(pipe, handlers, got)
    pipe:start()
    handlers.exit({ code = 0, signal = 0 })
    pipe:kill_now()
    eq(got.kills, {})
    settle()
  end)
  with_process(nil, function(pipe, _, got)
    pipe:start()
    pipe:kill_now()
    eq({ got.kills, pipe:is_running(), pipe:signal(2), (pipe:send("a")) }, { { 15 }, false, false, false })
  end)
  with_process(nil, function(pipe, handlers)
    pipe:stop()
    pipe:start()
    eq({ pipe:is_running(), pipe:signal(2), (pipe:send("a")) }, { false, false, false }, "stopped before it was started")
    handlers.exit({})
  end)
end)

run_test("transport conditions: lines come whole, and the rest at the end, also without all listeners", function()
  with_process(nil, function(pipe, handlers, got)
    pipe:start()
    handlers.out(nil, "a\r\n\nb")
    handlers.out(nil, "")
    handlers.out(nil, nil)
    handlers.err(nil, "e1\ne2")
    settle()
    eq({ got.lines, got.errors }, { { "a" }, { "e1" } })
    handlers.exit({})
    settle()
    eq({ got.lines, got.errors, got.exits }, { { "a", "b" }, { "e1", "e2" }, { { 0, 0 } } })
  end)
  with_process(nil, function(pipe, handlers, got)
    pipe:start()
    handlers.exit({ code = 3, signal = 9 })
    settle()
    eq({ got.lines, got.errors, got.exits }, { {}, {}, { { 3, 9 } } })
  end)
  with_process(nil, function(pipe, handlers, got)
    pipe:start()
    handlers.out(nil, "late")
    handlers.err(nil, "late")
    pipe:kill_now()
    handlers.exit({ code = 0, signal = 15 })
    settle()
    eq({ got.lines, got.errors, got.exits }, { {}, {}, { { 0, 15 } } }, "nothing is read after a stop")
  end)
  with_process({ on_stderr = false, on_exit = false }, function(pipe, handlers, got)
    pipe:start()
    handlers.err(nil, "one\ntwo")
    settle()
    handlers.exit({ code = 0, signal = 0 })
    settle()
    eq(got.errors, {})
  end)
end)

-- JSON-RPC -------------------------------------------------------------------------------------------------------------

---Run fn(client, sent, receive) with a client whose transport is played by the test.
local function with_client(opts, fn)
  local sent, handlers = {}, nil
  local pipe = { start = function() return true end, is_running = function() return true end, stop = function() end }
  function pipe:send(line)
    if self.refuse then return false, self.why end
    sent[#sent + 1] = line
    return true
  end
  with_stubs(transport, { new = function(o)
    handlers = o
    return pipe
  end }, function()
    local client = jsonrpc.new(vim.tbl_extend("force", { cmd = { "x" } }, opts or {}))
    fn(client, sent, function(msg) handlers.on_line(type(msg) == "string" and msg or vim.json.encode(msg)) end, pipe, handlers)
  end)
end

run_test("jsonrpc conditions: a message has the version if one is set, and its params are an object", function()
  with_client({ jsonrpc_version = "2.0" }, function(client, sent)
    client:notify("a")
    client:notify("b", { x = 1 })
    client:request("c", nil, function() end)
    client:request("d", { x = 1 }, function() end)
    eq(vim.json.decode(sent[1]).jsonrpc, "2.0")
    has(sent[1], '"params":{}')
    has(sent[2], '"params":{"x":1}')
    has(sent[3], '"params":{}')
    has(sent[4], '"params":{"x":1}')
    client:_send_json({ jsonrpc = "1.0" })
    eq(vim.json.decode(sent[5]).jsonrpc, "1.0")
  end)
  with_client(nil, function(client, sent)
    client:notify("a")
    eq(vim.json.decode(sent[1]).jsonrpc, nil)
  end)
end)

run_test("jsonrpc conditions: what is not a message is ignored, and missing params are empty", function()
  local seen = {}
  with_client({ on_notification = function(...) seen[#seen + 1] = { ... } end, on_request = function(method, params, respond)
    seen[#seen + 1] = { method, params }
    respond()
  end }, function(client, sent, receive)
    for _, line in ipairs({ "{broken", "7", '"text"', "{}" }) do receive(line) end
    eq(seen, {})
    receive({ method = "n" })
    receive({ method = "r", id = 1 })
    eq(seen, { { "n", {} }, { "r", {} } })
    has(sent[1], '"result":{}')
    receive({ id = 99, result = {} })
    client:set_handlers({ on_notification = false, on_request = false, on_stderr = false, on_exit = false })
    receive({ method = "n" })
    receive({ method = "r", id = 2 })
    eq({ #seen, vim.json.decode(sent[2]).error.code }, { 2, -32601 })
  end)
end)

run_test("jsonrpc conditions: a request that cannot be sent fails with the reason, or says so", function()
  for _, case in ipairs({ { "gone", "gone" }, { nil, "send failed" } }) do
    with_client({ request_timeout_ms = 50 }, function(client, _, _, pipe)
      pipe.refuse, pipe.why = true, case[1]
      local errs = {}
      client:request("a", {}, function(err) errs[#errs + 1] = err.message end)
      client:stop()
      eq(errs, { case[2] })
    end)
  end
end)

run_test("jsonrpc conditions: a listener that was removed is not called at the exit", function()
  local seen = {}
  with_client({ on_exit = function() seen[#seen + 1] = "old" end, on_stderr = function() seen[#seen + 1] = "err" end }, function(client, _, _, _, handlers)
    client:set_handlers({ on_exit = false, on_stderr = false })
    handlers.on_stderr("x")
    handlers.on_exit(0, 0)
    eq(seen, {})
    client:set_handlers({ on_exit = function() seen[#seen + 1] = "new" end })
    handlers.on_exit(0, 0)
    eq(seen, { "new" })
  end)
end)

-- State ----------------------------------------------------------------------------------------------------------------

run_test("state conditions: a file with other contents gives no model and no provider, and is repaired by a save", function()
  with_state(function()
    local path = require("huddle.util").state_dir() .. "/state.json"
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local function with(text)
      vim.fn.writefile(text == "" and {} or { text }, path)
      state._reset_cache()
      return { state.get_last_model("p") or false, state.get_disabled_providers() }
    end
    for _, text in ipairs({ "", "{broken", "5", '{"last_models":5}', '{"last_models":{"p":""}}', '{"last_models":{"p":5},"disabled_providers":{"a":1}}', '{"disabled_providers":"x"}' }) do
      eq(with(text), { false, {} }, text)
      state.set_last_model("p", "m")
      state._reset_cache()
      eq(state.get_last_model("p"), "m")
    end
    eq(with('{"last_models":{"p":"m"},"disabled_providers":["a"]}'), { "m", { "a" } })
    state.set_disabled_providers({})
    eq(vim.json.decode(table.concat(vim.fn.readfile(path))), { last_models = { p = "m" } })
    eq({ state.get_last_model(""), state.get_last_model(nil), state.get_last_model(5) }, {})
    vim.fn.delete(path)
    state._reset_cache()
    eq(state.get_last_model("p"), nil)
  end)
end)

run_test("state conditions: without a state directory the choice lasts until the editor is closed", function()
  state._reset_cache()
  with_stubs(require("huddle.util"), { state_dir = function() error("no directory") end }, function()
    state.set_last_model("p", "m")
    eq(state.get_last_model("p"), "m")
  end)
  state._reset_cache()
end)

-- Saved tasks ----------------------------------------------------------------------------------------------------------

---Save a snapshot as another program could have left it, and load it.
local function load_tasks(tasks, more)
  local path = vim.fn.tempname() .. ".tasks.json"
  vim.fn.writefile({ vim.json.encode(vim.tbl_extend("force", { version = 1, pid = vim.fn.getpid(), server = "", last_id = 1, tasks = tasks }, more or {})) }, path)
  local data, foreign, kept = task_store.load(path)
  vim.fn.delete(path)
  vim.fn.delete(path .. ".broken")
  return data ~= nil, foreign, kept and vim.fs.basename(kept):match("%.broken$") ~= nil
end

local function task(fields) return vim.tbl_extend("force", { name = "a#1", provider = "a", state = "queued" }, fields or {}) end

run_test("task store conditions: a snapshot is used only if all its tasks are whole", function()
  local session_of = { name = "a", id = "s" }
  for what, tasks in pairs({
    plain = { task() }, running = { task({ state = "running" }) }, over = { task({ state = "over" }) },
    lists = { task({ refs = {}, after = {}, joined = {}, session = vim.tbl_extend("force", session_of, { refs = { 1 }, read_msgs = { 1 } }) }), task({ session = session_of }) },
    ["shared dependency"] = { task(), task({ deps = { 1 } }), task({ deps = { 1, 2 } }) },
    ["both ways dropped"] = { task({ dropped_for = { 2 } }), task({ dropped_for = { 1 } }) },
  }) do
    eq({ load_tasks(tasks) }, { true, false }, what)
  end
  local old = { name = "a#1", state = "over", outcome = "done" }
  eq((load_tasks({ old })), true, "an old answer has no provider")
  eq((load_tasks({ task() }, { last_id = vim.NIL })), true, "an old snapshot has no last id")
  eq((load_tasks({ task({ deps = { 2 } }), task({ deps = { 1 } }), task({ deps = { 1 } }) })), false, "a circle that another task waits for")
  for what, broken in pairs({
    ["not a task"] = 5, ["no name"] = { provider = "a", state = "queued" }, name = task({ name = 5 }), state = task({ state = "other" }), ["no state"] = { name = "a", provider = "a" },
    provider = task({ provider = 5, state = "over", outcome = "done" }), ["no provider, queued"] = { name = "a", state = "queued", outcome = "done" }, ["no provider, failed"] = { name = "a", state = "over", outcome = "failed" },
    session = task({ session = 5 }), ["session name"] = task({ session = { id = "s" } }), ["session id"] = task({ session = { name = "a", id = 5 } }),
    ["session refs"] = task({ session = { name = "a", id = "s", refs = { x = 1 } } }), ["session messages"] = task({ session = { name = "a", id = "s", read_msgs = "x" } }),
    thread = task({ thread = 5 }), refs = task({ refs = "x" }),
    ["dependency 0"] = task({ deps = { 0 } }), ["dependency 9"] = task({ deps = { 9 } }), ["dependency on itself"] = task({ deps = { 1 } }), ["half a dependency"] = task({ deps = { 1.5 } }), ["named dependency"] = task({ deps = { "2" } }),
    ["dropped for itself"] = task({ dropped_for = { 1 } }), circle = task({ deps = { 2 } }),
  }) do
    eq({ load_tasks({ broken, task({ deps = what == "circle" and { 1 } or nil }) }) }, { false, false, true }, what)
  end
  for what, more in pairs({ version = { version = 2 }, tasks = { tasks = 5 }, last_id = { last_id = "1" }, negative = { last_id = -1 }, half = { last_id = 1.5 } }) do
    eq((load_tasks({ task() }, more)), false, what)
  end
  local path = vim.fn.tempname()
  for _, text in ipairs({ "{broken", "5" }) do
    vim.fn.writefile({ text }, path)
    eq({ task_store.load(path) }, { nil, false, path .. ".broken" })
  end
  vim.fn.delete(path .. ".broken")
end)

run_test("task store conditions: the tasks belong to another editor only while that one answers", function()
  local server = vim.fn.serverstart(vim.fn.tempname())
  local kill_asked = {}
  with_stubs(vim.uv, { kill = function(pid, signal)
    if type(pid) ~= "number" then error("not a process id") end
    kill_asked[#kill_asked + 1] = { pid, signal }
    return pid == 1111 and 0 or nil
  end }, function()
    local function foreign(pid, address) return select(2, load_tasks({ task() }, { pid = pid, server = address })) end
    eq({ foreign(1111, server), foreign(1111, server .. ".gone") }, { true, false })
    eq({ foreign(1111, ""), foreign(1111, 5) }, { true, true }, "it cannot be asked, so it may have them")
    eq({ foreign(2222, server), foreign(vim.fn.getpid(), server), foreign("1111", server) }, { false, false, false })
  end)
  vim.fn.serverstop(server)
  for _, asked in ipairs(kill_asked) do eq(asked[2], 0) end
end)

run_test("task store conditions: a save says whether the file is as it should be", function()
  local path = vim.fn.tempname() .. ".tasks.json"
  eq({ task_store.save(path, {}, 1) }, { true }, "there is nothing to remove")
  eq({ task_store.save(path, { task() }, 1), vim.fn.filereadable(path) }, { true, 1 })
  with_stubs(vim.uv, { fs_unlink = function() return nil, "no" end }, function() eq(task_store.save(path, {}, 1), false) end)
  eq({ task_store.save(path, {}, 1), vim.fn.filereadable(path) }, { true, 0 })
  for what, stub in pairs({ rename = function() return -1 end, writefile = function() error("disk full") end }) do
    with_stubs(vim.fn, { [what] = stub }, function() eq({ task_store.save(path, { task() }, 1) }, { false }, what) end)
    eq(vim.fn.glob(path .. "*"), "", "no file is left")
  end
end)
