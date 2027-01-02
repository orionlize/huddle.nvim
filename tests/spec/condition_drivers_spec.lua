---Each part of the compound conditions in the drivers (agy, claude, codex) and the providers: what a CLI may send, leave
---out, or send with another type, and what the user gets to see of it.
local t = require("helpers")
local agy = require("huddle.drivers.agy")
local claude = require("huddle.drivers.claude")
local codex = require("huddle.drivers.codex")
local jsonrpc = require("huddle.jsonrpc")
local providers = require("huddle.providers")
local transport = require("huddle.transport")

local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

local CWD = "/work/project"

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function has(text, part)
  assert_true(type(text) == "string" and text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin: " .. tostring(text))
end

---The values of one field, without holes: an item without the field gives `false`.
local function pluck(list, key)
  return vim.tbl_map(function(item)
    if item[key] == nil then return false end
    return item[key]
  end, list)
end

---Run fn(dir) with an empty directory, which is also the home.
local function with_dir(fn)
  local dir, home = vim.fn.tempname(), vim.env.HOME
  vim.fn.mkdir(dir, "p")
  dir = vim.uv.fs_realpath(dir)
  vim.env.HOME = dir
  local ok, err = pcall(fn, dir)
  vim.env.HOME = home
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(type(lines) == "table" and lines or { lines }, path)
end

---A JSON-RPC client without a process. `replies[method](params, cb)` answers; other requests stay open in `client.open`.
local function fake_client(replies)
  local client = { requests = {}, notes = {}, open = {}, stops = 0, running = true, starts = 0 }
  function client:start()
    self.starts = self.starts + 1
    return true
  end
  function client:is_running() return self.running end
  function client:request(method, params, cb, timeout)
    table.insert(self.requests, { method = method, params = params, timeout = timeout })
    if replies and replies[method] then
      replies[method](params, cb)
    else
      self.open[method] = cb
    end
  end
  function client:notify(method, params) table.insert(self.notes, { method = method, params = params }) end
  function client:set_handlers(handlers) self.handlers = vim.tbl_extend("force", self.handlers or {}, handlers) end
  function client:stop()
    self.stops = self.stops + 1
    self.running = false
  end
  function client:methods() return pluck(self.requests, "method") end
  return client
end

---A driver of agy or codex in an open session.
local function rpc_driver(mod, cfg, replies, opts)
  local events = {}
  local drv = mod.new(vim.tbl_extend("force", {
    cwd = CWD, provider_cfg = cfg or {}, on_event = function(event) events[#events + 1] = event end,
  }, opts or {}))
  local client = fake_client(replies)
  drv._client, drv._rpc = client, client
  drv._session_id, drv._thread_id = "s1", "s1"
  return drv, events, client
end

---The events that a list of notifications leads to.
local function take(events)
  local out = vim.list_slice(events)
  for i = #events, 1, -1 do events[i] = nil end
  return out
end

-- agy: notifications ---------------------------------------------------------------------------------------------------

local function agy_updates()
  local drv, events, client = rpc_driver(agy)
  return function(update)
    drv:_on_notification("session/update", { update = update })
    return take(events)
  end, drv, client, events
end

run_test("agy conditions: every name of a status is known, and anything else is pending", function()
  local send = agy_updates()
  for status, want in pairs({
    completed = "completed", done = "completed", DONE = "completed",
    failed = "failed", error = "failed", cancelled = "failed", canceled = "failed", declined = "failed",
    in_progress = "in_progress", inProgress = "in_progress", running = "in_progress", active = "in_progress",
    queued = "pending",
  }) do
    eq(send({ sessionUpdate = "tool_call", toolCallId = "t", status = status })[1].status, want, status)
  end
  eq(send({ sessionUpdate = "tool_call", toolCallId = "t", status = 7 })[1].status, "pending")
  eq(send({ sessionUpdate = "tool_call_update", toolCallId = "t" })[1].status, nil, "no status is no change")
end)

run_test("agy conditions: text comes from all parts that have some", function()
  local send = agy_updates()
  for _, case in ipairs({
    { "plain", "plain" }, { { text = "one" }, "one" }, { { { text = "a" }, "b", 7, { text = 5 }, { text = "c" } }, "abc" },
  }) do
    eq(send({ sessionUpdate = "agent_message_chunk", content = case[1] }), { { type = "assistant_delta", text = case[2] } })
  end
  eq(send({ sessionUpdate = "agent_message_chunk", content = { 7, { text = 5 } } }), {})
  eq(send({ sessionUpdate = "agent_thought_chunk", content = { text = "" } }), {})
  eq(send({ sessionUpdate = "user_message_chunk", content = 7 }), {})
end)

run_test("agy conditions: a tool call keeps its valid fields and leaves out the others", function()
  local send = agy_updates()
  local call = send({
    type = "tool_call", id = 12, title = 5, kind = "edit", parentId = "p1", rawInput = { a = 1 },
    locations = { 7, { path = 5 }, { path = "" }, { path = CWD .. "/a.lua", line = "3" }, { path = "/other/b" } },
  })[1]
  eq({ call.id, call.title, call.tool_kind, call.parent_id, call.raw_input }, { "12", "5", "edit", "p1", { a = 1 } })
  eq(call.locations, { { path = "a.lua", line = 3 }, { path = "/other/b" } })

  call = send({ sessionUpdate = "tool_call", toolCallId = "t", id = "other", kind = 5, parentToolCallId = "p", parentId = "q", _meta = 5 })[1]
  eq({ call.id, call.title, call.tool_kind, call.parent_id }, { "t", nil, nil, "p" })
  for _, parent in ipairs({ "", 5 }) do
    eq(send({ sessionUpdate = "tool_call", toolCallId = "t", parentId = parent })[1].parent_id, nil)
  end
  eq(send({ sessionUpdate = "tool_call", toolCallId = "t", _meta = { parentToolCallId = "m" } })[1].parent_id, "m")
  eq(send({ sessionUpdate = "tool_call", toolCallId = "t", _meta = 5 })[1].parent_id, nil)
  for _, locations in ipairs({ {}, { 7, { path = "" } }, "a" }) do
    eq(send({ sessionUpdate = "tool_call", toolCallId = "t", locations = locations })[1].locations, nil)
  end
  eq(send({ sessionUpdate = "tool_call", title = "no id" }), {})
end)

run_test("agy conditions: the content of a tool call is a diff, a text, or what came", function()
  local send = agy_updates()
  local function content(items) return send({ sessionUpdate = "tool_call", toolCallId = "t", content = items })[1].content end
  eq(content({ { type = "diff", path = CWD .. "/a", oldText = "x", newText = "y" } }),
    { { type = "diff", path = "a", file = CWD .. "/a", whole = false, oldText = "x", newText = "y" } })
  eq(content({ { type = "diff", newText = "y" } }), { { type = "diff", path = "file", whole = true, oldText = "", newText = "y" } })
  eq(content({ { type = "diff", path = 5, oldText = "x" } }), { { type = "diff", path = "5", whole = false, oldText = "x", newText = "" } })
  eq(content({ { type = "content", content = { type = "text", text = "hi", extra = 1 } } }), { { type = "content", content = { type = "text", text = "hi" } } })
  -- What is not a text is kept as it is.
  for _, item in ipairs({
    { type = "content", content = { text = 5 } }, { type = "content", content = 5 }, { type = "other", content = { text = "a", b = 1 } },
  }) do
    eq(content({ item }), { item })
  end
  for _, items in ipairs({ {}, { 7 }, "text" }) do
    eq(content(items), nil)
  end
end)

run_test("agy conditions: commands need a name, and take the first hint that says something", function()
  local send = agy_updates()
  local event = send({ sessionUpdate = "available_commands_update", commands = {
    "plain", "", 7, { name = "" }, { name = 5 },
    { name = "a", description = "", input = { hint = "" }, argument_hint = "h2" },
    { name = "b", description = 5, input = { hint = 5 }, argument_hint = "", argumentHint = "h3" },
    { name = "c", description = "C", input = { hint = "h1" }, argument_hint = "h2", is_skill = true },
    { name = "d", input = "x", argument_hint = 5, argumentHint = "" },
    { name = "e", argumentHint = 5 },
  } })[1]
  eq(event.type, "commands")
  eq(pluck(event.commands, "name"), { "plain", "a", "b", "c", "d", "e" })
  eq(pluck(event.commands, "argument_hint"), { false, "h2", "h3", "h1", false, false })
  eq(pluck(event.commands, "description"), { false, false, false, "C", false, false })
  eq(pluck(event.commands, "is_skill"), { false, false, false, true, false, false })
end)

run_test("agy conditions: the modes of a session come from its list, or else from the option for them", function()
  local function modes(update, before)
    local send, drv = agy_updates()
    drv._modes = before
    return send(vim.tbl_extend("force", { sessionUpdate = "config_option_update" }, update))[1].modes
  end
  local listed = { currentModeId = "x", availableModes = { { id = "x" } } }
  local option = { id = "other", category = "mode", currentValue = "two", options = {
    7, {}, { id = "one", label = "One" }, { value = "two", id = "no", name = "Two", label = "no" }, { value = "three" }, { id = "four" },
  } }
  eq(modes({ configOptions = { option } }, listed), listed, "a list has priority")
  for _, before in ipairs({ { availableModes = {} }, { availableModes = 5 }, {} }) do
    local got = modes({ configOptions = { 7, { id = "model", options = { { value = "m" } } }, { id = "mode" }, option } }, before)
    eq(got.currentModeId, "two")
    eq(pluck(got.availableModes, "id"), { "one", "two", "three", "four" })
    eq(pluck(got.availableModes, "name"), { "One", "Two", "three", "four" })
  end
  local by_id = modes({ configOptions = { { id = "mode", options = { { value = "first" } } } } })
  eq(by_id, { currentModeId = "first", availableModes = { { id = "first", name = "first" } } })
  eq(modes({ configOptions = { { id = "mode", options = { 7 } } } }).currentModeId, "auto", "without any, the default modes")
  eq(modes({ configOptions = {} }, { currentModeId = "x", availableModes = {} }).currentModeId, "auto")
end)

run_test("agy conditions: a changed mode is taken by either name, and an empty one is ignored", function()
  local send, drv = agy_updates()
  drv._config_options = { 7, { id = "x", category = "mode", currentValue = "auto" } }
  eq(send({ sessionUpdate = "current_mode_update", currentModeId = "plan", modeId = "no" })[1].modes.currentModeId, "plan")
  eq(drv._config_options[2].currentValue, "plan")
  eq(send({ sessionUpdate = "current_mode_update", modeId = "default" })[1].modes.currentModeId, "default")
  eq(send({ sessionUpdate = "current_mode_update", currentModeId = "" }), {})
  eq(send({ sessionUpdate = "current_mode_update", currentModeId = 5 }), {})
  eq(drv._state.mode, "default")
end)

run_test("agy conditions: the current model follows the options, with the effort if the list has it", function()
  local send, drv = agy_updates()
  local function current(options, models)
    drv._models = models
    local got = send({ sessionUpdate = "config_option_update", configOptions = options })[1].models
    return type(got) == "table" and got.currentModelId or got
  end
  local function models(...)
    return { currentModelId = "old", availableModels = vim.tbl_map(function(id) return { modelId = id } end, { ... }) }
  end
  local model, effort = { id = "model", currentValue = "g" }, { category = "thought_level", currentValue = "low" }
  eq(current({ model, effort }, models("g", "g-low")), "g-low")
  eq(current({ model, effort }, models("g", "g-high")), "g")
  eq(current({ model }, models("g")), "g", "without an effort")
  eq(current({ model }, models("h")), "old")
  eq(current({ model }, { currentModelId = "old" }), "old", "without a list")
  eq(current({ effort }, models("g")), "old", "without a model")
  eq(current({ model }, nil), nil)
  eq(current({ model }, "models"), "models")
end)

run_test("agy conditions: usage is read by each of its names, and a missing part is zero", function()
  local send, drv = agy_updates()
  local function usage(fields, direct)
    return send(direct and vim.tbl_extend("force", { sessionUpdate = "usage_update" }, fields) or { sessionUpdate = "usage_update", usage = fields })[1]
  end
  for _, key in ipairs({ "inputTokens", "input_tokens", "promptTokens", "prompt_tokens" }) do
    eq(usage({ [key] = 3 }).used, 3, key)
  end
  for _, key in ipairs({ "outputTokens", "output_tokens", "completionTokens", "completion_tokens" }) do
    eq(usage({ [key] = 4, inputTokens = 1 }).used, 5, key)
    eq(usage({ [key] = 4 }).used, 4, key)
  end
  for _, key in ipairs({ "used", "totalTokens", "total_tokens" }) do
    eq(usage({ [key] = 9, inputTokens = 1 }).used, 9, key)
  end
  for _, key in ipairs({ "size", "contextWindow", "context_window", "modelContextWindow", "model_context_window" }) do
    eq(usage({ [key] = 100 }).size, 100, key)
  end
  eq(usage({ size = 10 }).used, nil)
  eq(usage({ size = 10 }, true).size, 10, "the update itself can have the numbers")
  eq({ usage({ cost = 2 }).cost, usage({ cost = { amount = 3 } }).cost, usage({ cost = { amount = "3" } }).cost, usage({ total_cost_usd = 4 }).cost }, { 2, 3, nil, 4 })
  eq(usage({ inputTokens = 1, outputTokens = 2 }).turn, nil, "it is the state of the session, and not of a turn")
  usage({ size = 10 })
  eq(drv._knows_context, true, "a report without the context does not change that")
end)

run_test("agy conditions: the usage of a turn has the tokens of the cache in its input", function()
  local function turn(usage, knows)
    local drv, events = rpc_driver(agy, {}, { ["session/prompt"] = function(_, cb) cb(nil, { usage = usage }) end })
    drv._knows_context = knows
    drv:send_prompt("hi", function() end)
    return events[1]
  end
  for _, key in ipairs({ "cachedReadTokens", "cache_read_tokens", "cacheReadInputTokens" }) do
    eq(turn({ inputTokens = 1, outputTokens = 2, [key] = 10 }).turn, { input = 11, cached = 10, output = 2 }, key)
  end
  for _, key in ipairs({ "cachedWriteTokens", "cache_creation_tokens", "cacheCreationInputTokens" }) do
    eq(turn({ inputTokens = 1, [key] = 5 }).turn, { input = 6, cached = 0, output = 0 }, key)
  end
  eq(turn({ outputTokens = 2 }).turn, { input = 0, cached = 0, output = 2 })
  eq(turn({ used = 7 }).turn, nil)
  eq({ turn({ used = 7 }).used, turn({ used = 7 }, true).used }, { 7, nil }, "the total of a turn is not the context")
  eq(turn("none"), nil)
end)

run_test("agy conditions: a plan keeps the entries with a text, and only a list makes one", function()
  local send = agy_updates()
  eq(send({ sessionUpdate = "plan", entries = { 7, {}, { title = "t", status = "done" }, { content = "c", title = "no" } } }),
    { { type = "plan", entries = { { content = "t", status = "completed" }, { content = "c", status = "pending" } } } })
  eq(send({ sessionUpdate = "plan", entries = "x" }), {})
  eq(send({ sessionUpdate = "other", entries = {} }), {})
end)

run_test("agy conditions: a notification without an update object is the update", function()
  local drv, events = rpc_driver(agy)
  drv:_on_notification("session/update", { sessionUpdate = "agent_message_chunk", content = "x" })
  drv:_on_notification("session/update", { update = 5, sessionUpdate = "agent_message_chunk", content = "y" })
  eq(pluck(events, "text"), { "x", "y" })
end)

run_test("agy conditions: a waiting message counts as read at the next step, and not within one", function()
  local drv, events = rpc_driver(agy)
  local function step(update) drv:_on_notification("session/update", { update = update }) end
  local function applied()
    return vim.tbl_filter(function(event) return event.type == "steer_applied" end, take(events))
  end
  drv:send_prompt("hi", function() end)
  step({ sessionUpdate = "tool_call", id = "one" })
  drv:steer("more", "m1")
  step({ sessionUpdate = "tool_call", id = "one" })
  eq(applied(), {}, "the same step goes on")
  step({ sessionUpdate = "tool_call", toolCallId = "two", id = "one" })
  eq(applied(), { { type = "steer_applied", id = "m1" } })
  step({ sessionUpdate = "tool_call", id = "three" })
  eq(applied(), {}, "only once")
  drv:steer("more", "m2")
  step({ sessionUpdate = "tool_call", id = "four" })
  eq(applied(), { { type = "steer_applied", id = "m2" } })
end)

-- agy: questions -------------------------------------------------------------------------------------------------------

local function agy_ask(method, params, cfg)
  local drv, events = rpc_driver(agy, cfg)
  local replies = {}
  drv:_on_request(method, params, function(result, err) replies[#replies + 1] = { result = result, err = err } end)
  return events[1], replies, drv, events
end

local function agy_form(schema, params)
  return agy_ask("elicitation/create", vim.tbl_extend("force", { requestedSchema = schema }, params or {})).questions
end

run_test("agy conditions: the fields of a form are in the order of the schema, its required ones, then their numbers", function()
  local function ids(schema) return pluck(agy_form(schema), "id") end
  local s = { type = "string" }
  eq(ids({ properties = { q10 = s, q2 = s, qa = s, q = s, q02 = s, q2b = s } }), { "q", "q2", "q2b", "q02", "q10", "qa" })
  eq(ids({ properties = { a = { order = 3 }, b = { propertyOrder = 1, order = 9 }, c = { order = 2 }, d = s } }), { "b", "c", "a", "d" })
  eq(ids({ required = { "z", 5, "", "y" }, properties = { a = s, y = s, z = s, ["z-note"] = s, y_note = s } }), { "z", "z-note", "y", "y_note", "a" })
  eq(ids({ properties = { a = s, b = 5, [1] = s } }), { "a" }, "a field is an object with a name")
  eq(ids({ properties = 5 }), {})
  eq(pluck(agy_form({ required = { "a", "" }, properties = { a = s, b = s } }), "required"), { true, false })
end)

run_test("agy conditions: the text, the heading and the description of a field", function()
  local function field(prop, params, more)
    return agy_form({ properties = vim.tbl_extend("force", { key = prop }, more or {}) }, params)[1]
  end
  local function parts(...)
    local f = field(...)
    return { f.question, f.header or false, f.description or false }
  end
  eq(parts({ title = "T", description = "D" }), { "T", "T", "D" })
  eq(parts({ title = "T", description = "T" }), { "T", "T", false }, "not the same text twice")
  eq(parts({ title = "", description = "D" }), { "D", false, false })
  eq(parts({ title = 5, description = "" }, { message = "M" }), { "M", false, false })
  eq(parts({ title = "T", description = 5 }), { "T", "T", false })
  eq(parts({ title = "T", description = "" }), { "T", "T", false })
  eq(parts({}, { message = "M" }, { other = {} }), { "key", false, false }, "the message is not about one of several")
  eq(parts({}, { message = "" }), { "key", false, false })
  eq(parts({}, { message = 5 }), { "key", false, false })
  eq(field({ type = 5 }).value_type, nil)
end)

run_test("agy conditions: the choices of a field come from every form of a list", function()
  local function field(prop) return agy_form({ properties = { key = prop } })[1] end
  local branches = {
    7, { const = 1, title = "One", label = "no", description = "d1" }, { const = 2, label = "Two", description = "" }, { const = 3, description = 5 },
    { enum = { "x" }, title = "X", label = "no", description = "dx" }, { enum = { "y" }, label = "Y", description = "" }, { enum = { "z" }, description = 5 },
    { enum = { "u", "v" } }, { type = "string" },
  }
  for _, prop in ipairs({
    { oneOf = branches }, { anyOf = branches }, { type = "array", items = { oneOf = branches } }, { type = "array", items = { anyOf = branches } },
  }) do
    local got = field(prop)
    eq(pluck(got.options, "label"), { "One", "Two", "3", "X", "Y", "z" })
    eq(pluck(got.options, "value"), { 1, 2, 3, "x", "y", "z" })
    eq(pluck(got.options, "description"), { "d1", false, false, "dx", false, false })
    eq({ got.is_other, got.is_multi_select }, { true, prop.type == "array" })
  end
  eq(field({ oneOf = { { const = 1 } } }).is_other, false)
  eq(pluck(field({ enum = { "a", "b" }, enumNames = { "A" } }).options, "label"), { "A", "b" })
  eq(pluck(field({ enum = { "a" }, enumNames = "names" }).options, "label"), { "a" })
  eq(field({ type = "array", items = 5 }).options, {})
  eq(field({ type = "array" }).options, {})
end)

run_test("agy conditions: questions and their options take each name that is used for a field", function()
  local event, replies = agy_ask("ask_question", { title = "Title", questions = {
    7,
    { id = "i", question = "Q", header = "H", isOther = true, isMultiSelect = true, options = {
      7, "plain", { label = "L", name = "N", value = 1, description = "D" }, { name = "N", value = "v", description = "" }, { value = "V", description = 5 }, {},
    } },
    { question = "Only", header = "", is_other = true, is_multi_select = true },
    { header = "Head", multiSelect = true },
    { header = 5 },
    {},
  } })
  eq({ event.type, event.title }, { "question", "Title" })
  local q = event.questions
  eq(pluck(q, "id"), { "i", "Only", "q4", "q5", "q6" })
  eq(pluck(q, "question"), { "Q", "Only", "Head", "5", "Question 6" })
  eq(pluck(q, "header"), { "H", false, "Head", false, false })
  eq(pluck(q, "is_other"), { true, true, false, false, false })
  eq(pluck(q, "is_multi_select"), { true, true, true, false, false })
  eq(pluck(q[1].options, "label"), { "plain", "L", "N", "V", "" })
  eq(pluck(q[1].options, "value"), { "plain", "1", "v", "V", false })
  eq(pluck(q[1].options, "description"), { false, "D", false, false, false })
  event.respond({ answers = { i = "x" } })
  event.respond({})
  event.respond(nil)
  eq(pluck(replies, "result"), { { answers = { i = "x" } }, { answers = vim.empty_dict() }, { cancelled = true, answers = vim.empty_dict() } })

  for _, method in ipairs({ "session/request_user_input", "user/ask_question" }) do
    event = agy_ask(method, {})
    eq({ event.type, event.title, event.questions }, { "question", "User input requested", {} })
  end
end)

run_test("agy conditions: a permission request with questions is a question, by any of its signs", function()
  local questions = { { question = "Q" } }
  for what, params in pairs({
    ["kind"] = { toolCall = { kind = "question", title = "T", rawInput = { questions = questions } } },
    ["name"] = { toolCall = { name = "ask_question", title = "T", rawInput = { questions = questions } } },
    ["title"] = { toolCall = { title = "ask_question", rawInput = { questions = questions } } },
    ["own list"] = { toolCall = { title = "T", rawInput = { questions = { { question = "no" } } } }, questions = questions },
  }) do
    local event = agy_ask("session/request_permission", params)
    eq({ event.type, event.title, event.questions[1].question }, { "question", params.toolCall.title, "Q" }, what)
  end
  eq(agy_ask("session/request_permission", { questions = questions, options = 5 }).title, "User input requested")
  for _, params in ipairs({
    { toolCall = { title = "T", rawInput = { questions = questions } } },
    { toolCall = { kind = "question", rawInput = { questions = {} } } },
    { toolCall = { kind = "question", rawInput = 5 } },
    { toolCall = { kind = "question" }, questions = {} },
  }) do
    eq(agy_ask("session/request_permission", params).type, "permission")
  end
end)

run_test("agy conditions: an answer names the first option of the request, and another choice its own", function()
  local function answer(options, choice)
    local event, replies = agy_ask("session/request_permission", { questions = { { question = "Q" } }, options = options })
    event.respond(choice)
    return replies[1].result.outcome
  end
  eq(answer({ { optionId = "first" } }, { optionId = "answer", answers = { Q = "a" } }), { outcome = "selected", optionId = "first", answers = { Q = "a" } })
  eq(answer({ {} }, { answers = { Q = "a" } }).optionId, "answer")
  eq(answer({}, { optionId = 5, answers = { Q = "a" } }), { outcome = "selected", optionId = "answer", answers = { Q = "a" } })
  eq(answer({ { optionId = "first" } }, { optionId = "skip" }), { outcome = "selected", optionId = "skip" })
  eq(answer({}, nil), { outcome = "cancelled" })
end)

run_test("agy conditions: the schema and the title of a form, and what each answer to it means", function()
  local schema = { properties = { key = {} } }
  for _, case in ipairs({
    { { requested_schema = schema }, "key" }, { { requestedSchema = 5, requested_schema = schema }, "key" },
    { { requestedSchema = schema, requested_schema = { properties = { no = {} } } }, "key" },
    { { requested_schema = 5, questions = { { id = "q" } } }, "q" }, { { questions = { { id = "q" } } }, "q" },
  }) do
    eq(pluck(agy_ask("session/elicitation", case[1]).questions, "id"), { case[2] })
  end
  eq(agy_ask("session/elicitation", {}).questions, {})
  for _, case in ipairs({
    { { message = "M", title = "T" }, "M" }, { { message = "", title = "T" }, "T" }, { { message = 5, title = "T" }, "T" },
    { { title = "" }, "User input requested" }, { { title = 5 }, "User input requested" },
  }) do
    eq(agy_ask("elicitation/create", case[1]).title, case[2])
  end
  local event, replies = agy_ask("elicitation/create", { mode = 5 })
  for _, choice in ipairs({ { action = "decline" }, { optionId = "decline" }, { optionId = "reject" }, { answers = { a = 1 } }, { answers = {} }, { answers = 5 } }) do
    event.respond(choice)
  end
  event.respond(nil)
  eq(pluck(replies, "result"), {
    { action = "decline" }, { action = "decline" }, { action = "decline" }, { action = "accept", content = { a = 1 } },
    { action = "accept", content = vim.empty_dict() }, { action = "accept", content = vim.empty_dict() }, { action = "cancel" },
  })
  local _, refused = agy_ask("elicitation/create", { mode = "url" })
  eq(refused[1].err.code, -32602)
end)

-- agy: permissions -----------------------------------------------------------------------------------------------------

local ONCE = { kind = "allow_once", optionId = "once" }

---The rule that "Always allow" would add.
local function agy_rule(tc)
  local event = agy_ask("session/request_permission", { toolCall = tc, options = { ONCE } })
  return event.options[2] and event.options[2]._agy_rule
end

run_test("agy conditions: the rule for an MCP tool has the server and the tool, or there is none", function()
  for _, case in ipairs({
    { { rawInput = { ServerName = "s", ToolName = "t" } }, "mcp(s/t)" },
    { { args = { ServerName = "s", ToolName = "t" } }, "mcp(s/t)" },
    { { rawInput = {}, args = { ServerName = "s", ToolName = "t" } }, nil },
    { { kind = "mcp", name = "mcp__srv__do_it", rawInput = { ServerName = "s" } }, "mcp(srv/do_it)" },
    { { name = "mcp__srv__do_it" }, "mcp(srv/do_it)" },
    { { name = "mcp_srv_do_it", rawInput = { ServerName = "", ToolName = "t" } }, "mcp(srv/do_it)" },
    { { name = "mcp_srv_do_it", rawInput = { ServerName = "s", ToolName = "" } }, "mcp(srv/do_it)" },
    { { name = "mcp_srv_do_it", rawInput = { ServerName = "s", ToolName = 5 } }, "mcp(srv/do_it)" },
    { { name = "mcp_srv_do_it", rawInput = { ServerName = 5, ToolName = "t" } }, "mcp(srv/do_it)" },
    { { name = "mcp_srv_do_it" }, "mcp(srv/do_it)" },
    { { kind = "mcp", name = "srv/tool.x" }, "mcp(srv/tool.x)" },
    { { kind = "mcp", name = "srv.tool.x" }, "mcp(srv/tool.x)" },
    { { kind = "mcp", name = "" }, nil },
    { { kind = "mcp", name = 5 }, nil },
    { { name = "mcp_odd" }, nil },
    { { rawInput = { ServerName = "s p", ToolName = "t" } }, nil },
    { { rawInput = { ServerName = "s)", ToolName = "t" } }, nil },
    { { name = "srv/tool" }, nil },
    { { kind = 5, name = "srv/tool" }, nil },
  }) do
    eq(agy_rule(case[1]), case[2], vim.inspect(case[1]))
  end
end)

run_test("agy conditions: the rule for a command, by each sign of one", function()
  for _, case in ipairs({
    { { kind = "execute", rawInput = { CommandLine = "git status -s" } }, "command(git status)" },
    { { name = "run_command", title = "run_command: git log" }, "command(git log)" },
    { { kind = "execute", title = "Command: git log" }, "command(git log)" },
    { { rawInput = { CommandLine = "git diff", command = "git log" } }, "command(git diff)" },
    { { rawInput = { command = "git log" } }, "command(git log)" },
    { { kind = "execute", title = "git log", rawInput = { command = "git diff" } }, "command(git diff)" },
    { { kind = "execute" }, nil },
    { { title = "git log" }, nil },
    -- It has the server and the tool already.
    { { rawInput = { ServerName = "s", ToolName = "t", command = "git log" } }, "mcp(s/t)" },
  }) do
    eq(agy_rule(case[1]), case[2], vim.inspect(case[1]))
  end
end)

run_test("agy conditions: the rule for a page has only its host, and the port only for a local one that is opened", function()
  for _, name in ipairs({ "read_url_content", "read_url", "fetch_url" }) do
    eq(agy_rule({ name = name, rawInput = { Url = "https://a.org/x?y" } }), "read_url(a.org)", name)
  end
  for _, name in ipairs({ "open_browser_url", "execute_url" }) do
    eq(agy_rule({ name = name, rawInput = { url = "http://localhost:3000/x" } }), "execute_url(localhost:3000)", name)
    eq(agy_rule({ name = name, rawInput = { url = "http://127.0.0.1:3000" } }), "execute_url(127.0.0.1:3000)", name)
    eq(agy_rule({ name = name, rawInput = { url = "http://a.org:3000" } }), "execute_url(a.org)", name)
    eq(agy_rule({ name = name }), nil, name)
  end
  for _, case in ipairs({
    { { rawInput = { Url = "http://localhost:3000" } }, "read_url(localhost)" },
    { { rawInput = { url = "a.org/x" } }, "read_url(a.org)" },
    { { rawInput = { Url = "https://u:p@a.org", url = "https://b.org" } }, "read_url(a.org)" },
    { { rawInput = { Url = "" } }, nil }, { { rawInput = { Url = "/x" } }, nil },
    { { rawInput = { Url = "https://a.org/a b" } }, nil }, { { rawInput = { Url = "https://u@:80" } }, nil },
    { { rawInput = { Url = "https://a.org", command = "git log" } }, "command(git log)" },
    { { name = "other" }, nil },
  }) do
    eq(agy_rule(case[1]), case[2], vim.inspect(case[1]))
  end
end)

run_test("agy conditions: the rule for a file has its full path, by each name of the tool and of the path", function()
  for _, name in ipairs({ "write_file", "edit_file", "write_to_file", "replace_file_content", "multi_replace_file_content" }) do
    eq(agy_rule({ name = name, rawInput = { Path = "a" } }), "write_file(" .. CWD .. "/a)", name)
  end
  for _, name in ipairs({
    "read_file", "view_file", "view_file_outline", "view_code_item", "list_dir", "find_by_name", "grep_search",
  }) do
    eq(agy_rule({ name = name, rawInput = { Path = "a" } }), "read_file(" .. CWD .. "/a)", name)
  end
  for _, key in ipairs({ "Path", "path", "file_path", "TargetFile" }) do
    eq(agy_rule({ kind = "edit", rawInput = { [key] = "/x/y/" } }), "write_file(/x/y)", key)
  end
  for _, key in ipairs({ "Path", "path", "file_path", "AbsolutePath", "DirectoryPath", "SearchPath" }) do
    eq(agy_rule({ kind = "read", rawInput = { [key] = "./y" } }), "read_file(" .. CWD .. "/y)", key)
  end
  for _, kind in ipairs({ "edit", "read" }) do
    local tool = kind == "edit" and "write_file" or "read_file"
    eq(agy_rule({ kind = kind, locations = { { path = "/l" } } }), tool .. "(/l)")
    eq(agy_rule({ kind = kind, rawInput = { Path = "/p" }, locations = { { path = "/l" } } }), tool .. "(/p)")
    for _, tc in ipairs({ { locations = 5 }, { locations = { 5 } }, { rawInput = { Path = "" } }, { rawInput = { Path = "a(b" } }, { rawInput = { Path = 5 } } }) do
      eq(agy_rule(vim.tbl_extend("force", { kind = kind }, tc)), nil)
    end
  end
  eq(agy_rule({ kind = "read", rawInput = { Path = "/a", Url = "https://a.org" } }), "read_url(a.org)")
  eq(agy_rule({ kind = "edit", rawInput = { Path = "/a", Url = "https://a.org" } }), "read_url(a.org)")
  eq(agy_rule({ name = "read_file", kind = "edit", rawInput = { Path = "/a" } }), "write_file(/a)")
  eq(agy_rule({ kind = "other", rawInput = { Path = "/a" } }), nil)
  with_dir(function(home)
    eq(agy_rule({ kind = "read", rawInput = { Path = "~" } }), "read_file(" .. home .. ")")
    eq(agy_rule({ kind = "read", rawInput = { Path = "~/a" } }), "read_file(" .. home .. "/a)")
  end)
  for _, cwd in ipairs({ "", 5 }) do
    local drv, events = rpc_driver(agy, {}, nil, { cwd = cwd })
    drv:_on_request("session/request_permission", { toolCall = { kind = "read", rawInput = { Path = "a" } }, options = { ONCE } }, function() end)
    eq(events[1].options[2]._agy_rule, "read_file(a)", "without a directory the path stays")
  end
end)

run_test("agy conditions: 'always allow' stands behind 'allow once', and is not added to one of the CLI", function()
  local tc = { kind = "read", rawInput = { Path = "/a" } }
  local function ids(options, call)
    return pluck(agy_ask("session/request_permission", { toolCall = call or tc, options = options }).options, "optionId")
  end
  local deny = { kind = "reject_once", optionId = "deny" }
  eq(ids({ deny, { optionId = "allow" }, { optionId = "last", kind = "reject_always" } }), { "deny", "allow", "allow_always", "last" })
  eq(ids({ deny, { optionId = "allow_once" } }), { "deny", "allow_once", "allow_always" })
  eq(ids({ { optionId = "one", kind = "allow_once" }, { optionId = "two", kind = "allow_once" } }), { "one", "allow_always", "two" })
  eq(ids({ { optionId = "always", kind = "allow_always" }, ONCE }), { "always", "once" })
  eq(ids({ deny }), { "deny" })
  eq(ids({ ONCE, deny }, { title = "unknown" }), { "once", "deny" }, "no rule is narrow enough")
  eq(ids(5), {})
end)

run_test("agy conditions: a request shows its diff from the content, or else from the input of the tool", function()
  local function content(tc) return agy_ask("session/request_permission", { toolCall = tc }).tool_call.content end
  local given = { { type = "diff", path = "/a", oldText = "o", newText = "n" } }
  eq(content({ content = given, rawInput = { Path = "/b", Content = "x" } })[1].file, "/a")
  eq(content({ rawInput = { Path = CWD .. "/b", Target = "o", Replacement = "n" } }), { { type = "diff", path = "b", file = CWD .. "/b", oldText = "o", newText = "n" } })
  eq(content({ rawInput = { Path = "/b", Target = "o", Content = "all" } }), { { type = "diff", path = "/b", file = "/b", whole = true, oldText = "", newText = "all" } })
  eq(content({ rawInput = { Path = "/b", Replacement = "n" } }), nil)
  eq(content({ rawInput = { Target = "o", Replacement = "n" } }), nil)
  eq(content({ rawInput = "x" }), nil)
end)

run_test("agy conditions: reads are answered at once only if this is on, harmless, and can be allowed once", function()
  local read = { name = "search_web", rawInput = { query = "x" } }
  local function asked(cfg, tc, options)
    local event, replies = agy_ask("session/request_permission", { toolCall = tc, options = options or { ONCE } }, cfg)
    return event ~= nil, replies[1] and replies[1].result.outcome.optionId
  end
  local on = { auto_allow_reads = true }
  eq({ asked(on, read) }, { false, "once" })
  eq({ asked({}, read) }, { true })
  eq({ asked(on, read, { { kind = "reject_once", optionId = "deny" } }) }, { true })
  eq({ asked(on, { name = "fetch_url", args = { url = "https://example.org" } }) }, { false, "once" })
  eq({ asked(on, { name = "fetch_url", args = { url = "http://localhost" } }) }, { true })
end)

run_test("agy conditions: an allowed rule goes to the settings file that the CLI uses", function()
  with_dir(function(home)
    local function saved(cfg, cmd)
      vim.fn.delete(home .. "/s", "rf")
      vim.fn.delete(home .. "/.gemini", "rf")
      local drv, events = rpc_driver(agy, cfg, nil, { cmd = cmd })
      local reply
      drv:_on_request("session/request_permission", { toolCall = { kind = "read", rawInput = { Path = "/a" } }, options = { ONCE } }, function(result) reply = result end)
      events[1].respond(events[1].options[2])
      eq(reply.outcome.optionId, "once")
      eq(events[2], nil, "no warning")
      local found = vim.fs.find("settings.json", { path = home, limit = 5 })
      eq(#found, 1)
      eq(vim.json.decode(table.concat(vim.fn.readfile(found[1]))).permissions.allow, { "read_file(/a)" })
      -- The same rule does not ask again.
      local again
      drv:_on_request("session/request_permission", { toolCall = { kind = "read", rawInput = { Path = "/a" } }, options = { ONCE } }, function(result) again = result end)
      eq({ again and again.outcome.optionId, #events }, { "once", 1 })
      drv:_on_request("session/request_permission", { toolCall = { kind = "read", rawInput = { Path = "/b" } }, options = { ONCE } }, function() end)
      eq(#events, 2, "another file does")
      return found[1]:sub(#home + 2)
    end
    with_stubs(vim.uv, { os_homedir = function() return home end }, function()
      local default = ".gemini/antigravity-cli/settings.json"
      eq(saved({}), default)
      eq(saved({ settings_path = "" }), default)
      eq(saved({ settings_path = 5 }), default)
      eq(saved({ settings_path = "~/s/my/settings.json" }), "s/my/settings.json")
      for _, flag in ipairs({ "--gemini-dir", "--gemini_dir" }) do
        eq(saved({ args = { flag, home .. "/s" } }), "s/antigravity-cli/settings.json")
        eq(saved({ args = { flag .. "=s/" } }), "s/antigravity-cli/settings.json")
        eq(saved({ args = { flag, "" } }), default)
        eq(saved({ args = { flag } }), default)
      end
      for _, flag in ipairs({ "--app-data-dir", "--app_data_dir" }) do
        eq(saved({}, { "agy", flag, home .. "/s/app" }), "s/app/settings.json")
        eq(saved({}, { "agy", flag .. "=app" }), ".gemini/app/settings.json")
        eq(saved({}, { "agy", flag, "" }), default)
        eq(saved({}, { "agy", flag }), default)
      end
      for _, flag in ipairs({ "--cli_dir_name", "--cli-dir-name" }) do
        eq(saved({}, { "agy", flag, "sub" }), ".gemini/antigravity-cli/sub/settings.json")
        eq(saved({}, { "agy", flag, "" }), default)
        eq(saved({}, { "agy", flag }), default)
      end
    end)
  end)
end)

run_test("agy conditions: without a home there is no settings file to write, and the user is told", function()
  with_dir(function(home)
    local function answer(homedir)
      local drv, events = rpc_driver(agy, {})
      with_stubs(vim.uv, { os_homedir = function() return homedir end }, function()
        drv:_on_request("session/request_permission", { toolCall = { kind = "read", rawInput = { Path = "/a" } }, options = { ONCE } }, function() end)
        events[1].respond(events[1].options[2])
      end)
      return events[2] and events[2].text
    end
    has(answer(""), "could not resolve agy settings.json path")
    eq(answer(nil), nil)
    eq(vim.fn.filereadable(home .. "/.gemini/antigravity-cli/settings.json"), 1)
  end)
end)

run_test("agy conditions: settings that are not as expected are not replaced, and the user is told", function()
  with_dir(function(home)
    local path = home .. "/settings.json"
    local function warning(text)
      write(path, text)
      local drv, events = rpc_driver(agy, { settings_path = path })
      drv:_on_request("session/request_permission", { toolCall = { kind = "read", rawInput = { Path = "/a" } }, options = { ONCE } }, function() end)
      events[1].respond(events[1].options[2])
      return events[2] and events[2].text
    end
    for text, want in pairs({
      ["{broken"] = "invalid JSON object", ["5"] = "invalid JSON object", ["[1]"] = "invalid JSON object",
      ['{"permissions":5}'] = "is not an object", ['{"permissions":[1]}'] = "is not an object", ['{"permissions":{"allow":{"a":1}}}'] = "is not an array",
    }) do
      has(warning(text), want)
      eq(vim.fn.readfile(path), { text })
    end
    eq(warning('{"theme":"x","permissions":{"deny":["y"]}}'), nil)
    eq(vim.json.decode(table.concat(vim.fn.readfile(path))), { theme = "x", permissions = { deny = { "y" }, allow = { "read_file(/a)" } } })
    vim.fn.delete(path)
    vim.fn.mkdir(path)
    local drv, events = rpc_driver(agy, { settings_path = path })
    drv:_on_request("session/request_permission", { toolCall = { kind = "read", rawInput = { Path = "/a" } }, options = { ONCE } }, function() end)
    events[1].respond(events[1].options[2])
    has(events[2].text, "failed to read")
  end)
end)

-- agy: sessions --------------------------------------------------------------------------------------------------------

---Start a driver with a fake client. Returns what the start gave, the driver, its events, the client, and its options.
local function start_rpc(mod, cfg, replies, resume, fork_at, opts)
  local client, made = fake_client(replies), nil
  local events, got = {}, nil
  local drv
  with_stubs(jsonrpc, { new = function(o)
    made = o
    return client
  end }, function()
    drv = mod.new(vim.tbl_extend("force", {
      cwd = CWD, provider_cfg = cfg or {}, on_event = function(event) events[#events + 1] = event end,
    }, opts or {}))
    drv:start(resume, function(err, info)
      assert_true(got == nil, "the start is reported once")
      got = { err = err and err.message, info = info }
    end, fork_at)
  end)
  return got, drv, events, client, made
end

local function agy_replies(more)
  return vim.tbl_extend("force", {
    initialize = function(_, cb) cb(nil, { agentCapabilities = { loadSession = true } }) end,
    ["session/new"] = function(_, cb) cb(nil, { sessionId = "new" }) end,
    ["session/load"] = function(_, cb) cb(nil, {}) end,
    ["session/resume"] = function(_, cb) cb(nil, {}) end,
    ["session/set_mode"] = function(_, cb) cb(nil, {}) end,
    ["session/set_model"] = function(_, cb) cb(nil, {}) end,
    ["session/set_config_option"] = function(_, cb) cb(nil, {}) end,
  }, more or {})
end

run_test("agy conditions: the command has the flags of the settings, unless the user has a command", function()
  local function cmd(cfg, own)
    return select(5, start_rpc(agy, cfg, agy_replies(), nil, nil, { cmd = own })).cmd
  end
  local base = { "agy", "acp", "--stdio" }
  eq(cmd({}), base)
  eq(cmd({ sandbox = true }), { "agy", "acp", "--stdio", "--sandbox" })
  eq(cmd({ dangerously_skip_permissions = true }), { "agy", "acp", "--stdio", "--dangerously-skip-permissions" })
  eq(cmd({ dangerously_skip_permissions = "false" }), base)
  eq(cmd({ cmd = { "mine" }, dangerously_skip_permissions = true }), { "mine" })
  eq(cmd({ cmd = {}, agent = "" }), base)
  eq(cmd({ cmd = "agy", agent = 5, add_dirs = 5 }, {}), base)
  eq(cmd({ agent = "dev", add_dirs = { "", 5, "/d" } }), vim.list_extend(vim.list_slice(base), { "--agent", "dev", "--add-dir", "/d" }))
  eq(cmd({ cmd = { "mine" }, agent = "dev", args = { 5 } }), { "mine", "5" })
  eq(cmd({ cmd = { "mine" } }, { "given" }), { "given" })
end)

run_test("agy conditions: a new session asks for the auto mode, and goes on if only the default is refused", function()
  local refuse = function(_, cb) cb({ message = "no such mode" }) end
  local function start(cfg, more, resume)
    local got, _, _, client = start_rpc(agy, cfg, agy_replies(more), resume)
    local asked = {}
    for _, request in ipairs(client.requests) do
      if request.method == "session/set_mode" then asked[#asked + 1] = request.params.modeId end
    end
    return got, asked
  end
  local refused = { ["session/set_mode"] = refuse, ["session/set_config_option"] = refuse }
  for _, cfg in ipairs({ {}, { mode = "" }, { mode = 5 } }) do
    local got, asked = start(cfg, refused)
    eq({ got.err, got.info.session_id, asked }, { nil, "new", { "auto" } })
  end
  for _, cfg in ipairs({ { mode = "plan", initial_mode = "no" }, { initial_mode = "plan" } }) do
    local got, asked = start(cfg, refused)
    eq({ got.err, got.info, asked }, { "could not set mode plan: no such mode", nil, { "plan" } })
  end
  local function with_mode(mode)
    return { ["session/new"] = function(_, cb) cb(nil, { sessionId = "new", modes = { currentModeId = mode, availableModes = { { id = mode } } } }) end }
  end
  eq({ select(2, start({}, with_mode("auto"))) }, { {} }, "it has the mode already")
  eq({ select(2, start({ mode = "plan" }, with_mode("auto"))) }, { { "plan" } })
  eq({ select(2, start({ mode = "" }, nil, "old")) }, { {} }, "a resumed session keeps its mode")
  eq({ select(2, start({}, nil, "")) }, { { "auto" } }, "an empty id is a new session")
end)

run_test("agy conditions: the model and the effort are set only if they are others", function()
  local function calls(cfg, state)
    local _, _, _, client = start_rpc(agy, cfg, agy_replies({
      ["session/new"] = function(_, cb) cb(nil, vim.tbl_extend("force", { sessionId = "new", modes = { currentModeId = "auto", availableModes = { { id = "auto" } } } }, state or {})) end,
    }))
    local out = {}
    for _, request in ipairs(client.requests) do
      if request.method == "session/set_config_option" then out[#out + 1] = request.params.configId .. "=" .. request.params.value end
    end
    return out
  end
  local models = { models = { currentModelId = "m1", availableModels = {} } }
  eq(calls({ model = "m1" }, models), {})
  eq(calls({ model = "m2" }, models), { "model=m2" })
  eq(calls({ model = "m2" }), { "model=m2" }, "the session has no models")
  eq(calls({ model = "" }, models), {})
  local effort = { configOptions = { { id = "thought_level", currentValue = "low" } } }
  eq(calls({ effort = "high" }, effort), { "thought_level=high" })
  eq(calls({ effort = "low" }, effort), {})
  eq(calls({ effort = "" }, effort), {})
  eq(calls({ effort = "high" }), {}, "the model has no efforts")
end)

run_test("agy conditions: a session is loaded or resumed, by each name of the capability", function()
  local function method(caps, resume)
    local _, drv, _, client = start_rpc(agy, {}, agy_replies({ initialize = function(_, cb) cb(nil, caps) end }), resume or "old")
    return client.requests[2].method, drv._session_id
  end
  for _, caps in ipairs({ { loadSession = true }, { load_session = true }, { sessionCapabilities = { load = true } }, { session_capabilities = { load = true } } }) do
    eq({ method({ agentCapabilities = caps }) }, { "session/load", "old" })
  end
  for _, answer in ipairs({ { agentCapabilities = {} }, { agentCapabilities = 5 }, {}, "ok" }) do
    eq({ method(answer) }, { "session/resume", "old" })
  end
  eq({ method({ agentCapabilities = { loadSession = true } }, "") }, { "session/new", "new" })
end)

run_test("agy conditions: a start fails without an id, and an empty id of a resumed session does not replace its own", function()
  for _, answer in ipairs({ {}, { sessionId = "" }, { sessionId = 5 }, "text" }) do
    local got = start_rpc(agy, {}, agy_replies({ ["session/new"] = function(_, cb) cb(nil, answer) end }))
    eq({ got.err, got.info }, { "agy did not return a session id" })
    got = start_rpc(agy, {}, agy_replies({ ["session/load"] = function(_, cb) cb(nil, answer) end }), "old")
    eq({ got.err, got.info.session_id }, { nil, "old" })
  end
  local got = start_rpc(agy, {}, agy_replies({ ["session/load"] = function(_, cb) cb(nil, nil) end }), "old")
  eq(got.info.session_id, "old")
  -- The CLI is gone before the session could be opened.
  local client
  got, _, _, client = start_rpc(agy, {}, agy_replies({ initialize = function(_, cb) cb(nil, {}) end }), nil, nil, {})
  eq(got.err, nil)
  local drv = agy.new({ cwd = CWD, provider_cfg = {} })
  local errs = {}
  drv:_open_session(nil, function(err) errs[#errs + 1] = err.message end)
  client.running = false
  drv._client = client
  drv:_open_session(nil, function(err) errs[#errs + 1] = err.message end)
  eq(errs, { "agy ACP session is not running", "agy ACP session is not running" })
end)

run_test("agy conditions: a copy needs the capability, the same state of the session, and a new id", function()
  local function fork(list, copy, caps, fork_at)
    local copied
    local got, _, _, client = start_rpc(agy, {}, agy_replies({
      initialize = function(_, cb) cb(nil, { agentCapabilities = caps or { loadSession = true, sessionCapabilities = { fork = true } } }) end,
      ["session/list"] = function(_, cb) cb(list.err, list.res) end,
      ["session/fork"] = function(params, cb)
        copied = params.sessionId
        cb(copy and copy.err, copy and copy.res)
      end,
    }), "old", fork_at or 1000000000) -- 2001-09-09T01:46:40Z
    return got.err or got.info.session_id, copied, client
  end
  local ok = { res = { sessions = { { sessionId = "old", updatedAt = "2001-09-09T01:46:41Z" }, { sessionId = "other", updatedAt = "2020-01-01T00:00:00Z" } } } }
  eq((fork(ok, { res = { sessionId = "copy" } })), "copy")
  eq((fork(ok, { res = { sessionId = "copy" } }, { session_capabilities = { fork = true } })), "copy")
  eq((fork(ok, nil, {})), "this version of agy cannot copy a session")
  for _, list in ipairs({ { err = { message = "x" }, res = ok.res }, { res = 5 }, { res = {} }, { res = { sessions = 5 } }, {} }) do
    eq((fork(list)), "cannot copy the session: it was not found")
  end
  eq((fork({ res = { sessions = { { sessionId = "old", updatedAt = "2001-09-09T01:46:43Z" } } } })), "cannot copy the session: it has gone on since")
  for _, copy in ipairs({ {}, { res = 5 }, { res = {} }, { res = { sessionId = "" } }, { res = { sessionId = 5 } } }) do
    eq((fork(ok, copy)), "agy did not copy the session")
  end
  eq((fork(ok, { err = { message = "busy" } })), "busy")
  local got, _, _, client = start_rpc(agy, {}, agy_replies(), nil, 1000000000)
  eq({ got.info.session_id, vim.tbl_contains(client:methods(), "session/list") }, { "new", false }, "without a session there is nothing to copy")
end)

run_test("agy conditions: a kept client is used if it still runs, and otherwise a new one is started", function()
  local function start(adopted, resume, fork_at)
    local got, _, _, fresh = start_rpc(agy, {}, agy_replies(), resume, fork_at, { warm_client = { adopt = function() return adopted end } })
    return got, fresh.starts
  end
  local warm = fake_client(agy_replies())
  eq(select(2, start({ client = warm, capabilities = { loadSession = true } }, "old")), 0)
  eq(warm.requests[1].method, "session/load")
  warm = fake_client(agy_replies())
  eq(select(2, start({ client = warm, capabilities = 5 }, "old")), 0)
  eq(warm.requests[1].method, "session/resume")
  warm = fake_client(agy_replies())
  eq(start({ client = warm }, nil, 1000000000).info.session_id, "new")
  eq(warm.requests[1].method, "session/new")
  local dead = fake_client()
  dead.running = false
  for _, adopted in ipairs({ { client = dead }, {}, false }) do
    eq(select(2, start(adopted or nil)), 1)
  end
end)

run_test("agy conditions: an exit is reported unless the driver was stopped, also without a listener", function()
  local exits = {}
  local _, drv, _, _, made = start_rpc(agy, {}, agy_replies(), nil, nil, { on_exit = function(...) exits[#exits + 1] = { ... } end })
  made.on_exit(3, 0)
  eq(exits, { { 3, 0, false } })
  eq(drv:is_running(), false)
  _, drv, _, _, made = start_rpc(agy, {}, agy_replies(), nil, nil, { on_exit = function(...) exits[#exits + 1] = { ... } end })
  drv:stop()
  made.on_exit(0, 15)
  eq(#exits, 1)
  _, drv, _, _, made = start_rpc(agy, {}, agy_replies())
  made.on_exit(3, 0)
  eq(drv:is_running(), false)
  made.on_stderr("no listener")
end)

run_test("agy conditions: the state that a session reports replaces the former one only if it says something", function()
  local drv, _, client = rpc_driver(agy, { model = "m0", mode = "plan" }, agy_replies())
  local answer
  client.request = function(_, _, _, cb) cb(nil, answer) end
  local function set(result)
    answer = result
    drv:set_config_option("other", "x")
    return { drv._session_id, drv._state.model, drv._state.mode }
  end
  eq(set(nil), { "s1", "m0", "plan" })
  eq(set({ sessionId = "", models = { currentModelId = "" }, modes = { currentModeId = "", availableModes = { { id = "x" } } } }), { "s1", "m0", "plan" })
  eq(set({ sessionId = 5, models = { currentModelId = 5 }, modes = { currentModeId = 5, availableModes = { { id = "x" } } } }), { "s1", "m0", "plan" })
  eq(set({ sessionId = "s2", models = { currentModelId = "m2" }, modes = { currentModeId = "x", availableModes = { { id = "x" } } } }), { "s2", "m2", "x" })
  eq(set({ models = 5, modes = 5, configOptions = 5 }), { "s2", "m2", "x" })
end)

run_test("agy conditions: the models to choose from are those of the session, or the listed ones with the configured one", function()
  local function models(drv)
    local out
    drv._opts.on_event = function(event) out = event.models end
    drv:set_config_option("other", "x")
    return out
  end
  local function driver(cfg, state, listed)
    local drv = rpc_driver(agy, cfg, agy_replies())
    drv._models, drv._available_models = state, listed
    return drv
  end
  local own = { currentModelId = "a", availableModels = { { modelId = "a" } } }
  eq(models(driver({ model = "z" }, own)), own)
  local listed = { 7, {}, { modelId = "b", name = "B" } }
  for _, state in ipairs({ { availableModels = {} }, { availableModels = 5 }, 5 }) do
    eq(models(driver({}, state, listed)), { currentModelId = "b", availableModels = { { modelId = "b", name = "B" } } })
  end
  eq(models(driver({ model = "b" }, nil, listed)), { currentModelId = "b", availableModels = { { modelId = "b", name = "B" } } })
  eq(models(driver({ model = "z" }, nil, listed)), { currentModelId = "z", availableModels = { { modelId = "z", name = "z" }, { modelId = "b", name = "B" } } })
  eq(models(driver({ model = "c" }, nil, { { modelId = "b" }, { modelId = "c" } })).currentModelId, "c")
  eq(models(driver({ model = "" }, nil, listed)), { currentModelId = "b", availableModels = { { modelId = "b", name = "B" } } })
  eq(models(driver({ model = "z" }, nil, {})).currentModelId, "z")
  eq(models(driver({}, nil, nil)), nil)
  eq(driver({}, nil, nil):model_choices(), {})
end)

run_test("agy conditions: settings need a session that runs, and take its answer", function()
  for _, name in ipairs({ "set_mode", "set_model", "set_config_option" }) do
    local function call(drv, cb)
      if name == "set_config_option" then drv:set_config_option("mode", "v", cb) else drv[name](drv, "v", cb) end
    end
    for _, what in ipairs({ "stopped", "no session" }) do
      local drv, events, client = rpc_driver(agy, {}, agy_replies())
      if what == "stopped" then client.running = false else drv._session_id = nil end
      local err
      call(drv, function(e) err = e end)
      call(drv) -- without a callback
      eq({ err.message, #client.requests, #events }, { "agy ACP session is not running", 0, 0 }, name .. what)
    end
    for _, refused in ipairs({ false, name ~= "set_config_option" }) do
      local answer = { configOptions = { { id = "fresh" } } }
      local replies = {}
      replies["session/" .. name] = function(_, cb) cb(refused and { message = "no" } or nil, answer) end
      replies["session/set_config_option"] = function(_, cb) cb(nil, answer) end
      local drv, events = rpc_driver(agy, {}, replies)
      local calls = {}
      call(drv, function(e) calls[#calls + 1] = e or "ok" end)
      call(drv)
      eq(calls, { "ok" })
      eq(events[1].config_options, { { id = "fresh" } }, name)
    end
  end
  local drv, _, client = rpc_driver(agy, {}, agy_replies())
  drv:set_config_option("effort", "low")
  eq({ client.requests[1].params.configId, drv._state.effort }, { "thought_level", "low" })
end)

run_test("agy conditions: a prompt needs a session that runs", function()
  for _, what in ipairs({ "stopped", "no session" }) do
    local drv, _, client = rpc_driver(agy)
    if what == "stopped" then client.running = false else drv._session_id = nil end
    local err
    drv:send_prompt("hi", function(e) err = e end)
    eq({ err.message, #client.requests, drv:can_steer() }, { "agy ACP session is not running", 0, false })
    drv:cancel()
    eq(#client.notes, what == "stopped" and 1 or 0)
  end
  local drv, _, client = rpc_driver(agy)
  eq(drv:can_steer(), false)
  drv:send_prompt("hi", function() end)
  eq(drv:can_steer(), true)
  client.running = false
  eq(drv:can_steer(), false)
  drv._client = nil
  drv:cancel()
  eq(#client.notes, 0)
end)

local WAITING = { message = "agent is waiting for a permission or question answer" }

---A turn whose requests the test answers: `answer(n, err, res)` is for the nth one, in the order they were sent.
local function agy_turn()
  local cbs, timers, ends = {}, {}, {}
  local drv, events, client = rpc_driver(agy, {}, { ["session/prompt"] = function(_, cb) cbs[#cbs + 1] = cb end })
  drv:send_prompt("hi", function(err, res) ends[#ends + 1] = err and err.message or res.stop_reason end)
  local turn = { drv = drv, events = events, client = client, ends = ends, sent = cbs }
  function turn.answer(n, err, res) cbs[n](err, res) end
  -- Runs fn, with the timers held for `tick`.
  function turn.held(fn)
    with_stubs(vim, { defer_fn = function(cb) timers[#timers + 1] = cb end }, fn)
  end
  function turn.tick()
    local due = timers
    timers = {}
    turn.held(function() for _, cb in ipairs(due) do cb() end end)
    return #due
  end
  return turn
end

run_test("agy conditions: how a turn ends, by what the CLI answers", function()
  for _, case in ipairs({
    { nil, { stopReason = "max_tokens", stop_reason = "no" }, "max_tokens" }, { nil, { stop_reason = "refusal" }, "refusal" },
    { nil, {}, "end_turn" }, { nil, nil, "end_turn" }, { nil, "done", "end_turn" }, { { message = "boom" }, nil, "boom" }, { WAITING, nil, WAITING.message },
  }) do
    local turn = agy_turn()
    turn.answer(1, case[1], case[2])
    eq(turn.ends, { case[3] })
  end
  for err, want in pairs({ [WAITING] = "cancelled", [{ message = "boom" }] = "boom", [{ message = 5 }] = 5 }) do
    local turn = agy_turn()
    turn.drv:cancel()
    turn.answer(1, err)
    eq(turn.ends, { want })
  end
end)

run_test("agy conditions: a message that was taken is not dropped, and a failed earlier request is told", function()
  local turn = agy_turn()
  turn.drv:steer("more", "m1")
  turn.answer(2, nil, {})
  eq({ turn.events, turn.ends }, { {}, {} })
  turn.answer(1, nil, {})
  eq(turn.ends, { "end_turn" })

  local function failed(prepare)
    local other = agy_turn()
    other.drv:steer("more", "m1")
    if prepare then prepare(other.drv) end
    other.answer(1, { message = "boom" })
    eq(other.ends, {})
    return pluck(other.events, "text")
  end
  eq(failed(), { "Prompt failed: boom" })
  eq(failed(function(drv) drv:cancel() end), {})
  eq(failed(function(drv) drv:stop() end), {})
end)

run_test("agy conditions: a refused message is sent again only while its turn runs and waits for no answer", function()
  local function refused()
    local turn = agy_turn()
    turn.drv:steer("more", "m1")
    turn.held(function() turn.answer(2, WAITING) end)
    eq({ #turn.sent, turn.events }, { 2, {} })
    return turn
  end
  local turn = refused()
  turn.drv._open_requests = 1
  eq({ turn.tick(), #turn.sent }, { 1, 2 }, "the question is still open")
  turn.drv._open_requests = 0
  eq({ turn.tick(), #turn.sent }, { 1, 3 })

  turn = refused()
  turn.client.running = false
  eq({ turn.tick(), #turn.sent, turn.tick() }, { 1, 2, 0 }, "the CLI is gone")

  turn = refused()
  turn.drv:send_prompt("next", function() end)
  eq({ turn.tick(), #turn.sent, turn.tick() }, { 1, 3, 0 }, "another turn runs")

  turn = refused()
  turn.drv:cancel()
  eq(turn.events, { { type = "steer_dropped", id = "m1" } })
  eq({ turn.ends, #turn.client.notes }, { {}, 1 }, "the first request is still open")
  eq({ turn.tick(), #turn.sent, turn.tick() }, { 1, 2, 0 })

  -- Only the refused message was left, so the turn ends at once.
  turn = refused()
  turn.answer(1, nil, {})
  eq(turn.ends, {})
  turn.drv:cancel()
  eq({ turn.ends, #turn.client.notes }, { { "cancelled" }, 0 })

  -- Refused after the cancel: not tried again.
  turn = agy_turn()
  turn.drv:steer("more", "m1")
  turn.drv:cancel()
  turn.held(function() turn.answer(2, WAITING) end)
  eq({ turn.events, turn.tick() }, { { { type = "steer_dropped", id = "m1" } }, 0 })

  -- Without a refused message, a cancel waits for the CLI.
  turn = agy_turn()
  turn.drv:cancel()
  eq({ turn.ends, #turn.client.notes }, { {}, 1 })
end)

-- agy: lists -----------------------------------------------------------------------------------------------------------

---Run a listing of models with a stub for the process.
local function agy_models(res, resolved, fn)
  local got, asked
  with_stubs(vim, { system = function(cmd, opts, cb)
    asked = { cmd = cmd, env = opts.env }
    cb(res)
  end }, function()
    (fn or agy.list_models)(resolved, CWD, function(err, models) got = { err = err and err.message, models = models } end)
    t.wait_for(function() return got end, 1000, "the models")
  end)
  return got, asked
end

run_test("agy conditions: the list of models has each model once, by all forms of a line", function()
  local resolved = { cmd = { "my-agy" }, env = { A = "1" } }
  local got, asked = agy_models({ code = 0, stdout = "Fetching available models...\n\n  \n\27[1ma-low\tA (Low)\27[0m\nb  B two\nc\na-low\tagain\nnot a model\n" }, resolved)
  eq(asked, { cmd = { "my-agy", "models" }, env = { A = "1" } })
  eq(got.models, { { modelId = "a-low", name = "A (Low)" }, { modelId = "b", name = "B two" }, { modelId = "c", name = "c" } })
  for _, other in ipairs({ {}, { cmd = 5 }, 5 }) do
    eq(select(2, agy_models({ code = 0, stdout = "" }, other)).cmd, { "agy", "models" })
  end
  eq(agy_models({ code = 0 }, resolved).models, {})
  for _, case in ipairs({
    { { code = 2, stderr = "bad\n", stdout = "no" }, ": bad" }, { { code = 2, stderr = "", stdout = "out" }, ": out" }, { { code = 2, stdout = "out" }, ": out" }, { { code = 2 }, "" },
  }) do
    eq(agy_models(case[1], resolved).err, "agy models failed (code=2)" .. case[2])
  end
end)

run_test("agy conditions: a model with several efforts is one choice, and only its own suffix leaves the name", function()
  local got = agy_models({ code = 0, stdout = "x-high\tX (High)\nx-low\tX (Low)\ny-mini\tY (Mini)\nz\tZ (beta)\n" }, { cmd = { "other-agy" } }, agy.list_model_choices)
  eq(got.models, {
    { value = "x", name = "X", efforts = { "low", "high" } }, { value = "y-mini", name = "Y (Mini)", efforts = {} }, { value = "z", name = "Z (beta)", efforts = {} },
  })
  got = agy_models({ code = 1 }, { cmd = { "other-agy" } }, agy.list_model_choices)
  eq(got, { err = "agy models failed (code=1)" })
  local drv = rpc_driver(agy)
  drv._models = { availableModels = { { modelId = "q-max" } } }
  eq(drv:model_choices(), { { value = "q", name = "q", efforts = { "max" } } })
end)

run_test("agy conditions: the list of sessions has those with an id, the latest first", function()
  local function list(res)
    local drv = rpc_driver(agy, {}, { ["session/list"] = function(_, cb) cb(nil, res) end })
    local got
    drv:list_sessions(CWD, function(_, sessions) got = sessions end)
    return got
  end
  eq(list({ sessions = {
    7, {}, { sessionId = "" }, { sessionId = 5 }, { sessionId = "b", title = "" }, { sessionId = "a", title = 5, updatedAt = 5 },
    { sessionId = "c", title = "C", cwd = "/c", updated_at = "2026-01-02T03:04:05Z" }, { sessionId = "d", updatedAt = "2026-01-03T03:04:05Z" },
  } }), {
    { session_id = "d", title = "d", cwd = CWD, updated_at = "2026-01-03 03:04" }, { session_id = "c", title = "C", cwd = "/c", updated_at = "2026-01-02 03:04" },
    { session_id = "a", title = "a", cwd = CWD, updated_at = "" }, { session_id = "b", title = "b", cwd = CWD, updated_at = "" },
  })
  for _, res in ipairs({ { sessions = 5 }, {}, "x" }) do
    eq(list(res), {})
  end
end)

run_test("agy conditions: a client that listed sessions is kept only if it was asked for and runs", function()
  local function list(opts, prepare, resolved, replies)
    local client, made = fake_client(vim.tbl_extend("force", agy_replies({ ["session/list"] = function(_, cb) cb(nil, {}) end }), replies or {})), nil
    if prepare then prepare(client) end
    local got = {}
    with_stubs(jsonrpc, { new = function(o)
      made = o
      return client
    end }, function()
      got.cancel = agy.list_sessions(resolved == nil and {} or resolved, CWD, function(err, sessions, meta)
        assert_true(not got.done, "the answer comes once")
        got.done, got.err, got.sessions, got.warm = true, err and err.message, sessions, meta and meta.warm_client
      end, opts)
    end)
    return got, client, made
  end
  local got, client, made = list(nil)
  eq({ got.sessions, got.warm, client.stops, made.request_timeout_ms, made.cmd }, { {}, nil, 1, 30000, { "agy", "acp", "--stdio" } })
  got, client, made = list({ keep_client = true, timeout_ms = 50, warm_ttl_ms = 0 }, nil, { cmd = { "mine" }, env = { A = "1" } })
  eq({ got.warm ~= nil, client.stops, made.request_timeout_ms, made.cmd, made.env }, { true, 0, 50, { "mine" }, { A = "1" } })
  vim.wait(20)
  eq(got.warm.is_running(), true, "it has no time limit")
  client.running = false
  eq(got.warm.is_running(), false, "the CLI has ended")
  client.running = true
  client.handlers.on_exit()
  eq({ got.warm.is_running(), got.warm.adopt() }, { false })
  got.warm.discard()
  eq(client.stops, 0, "it is gone already")

  got = list(nil, nil, { provider_cfg = { agent = "dev" } })
  eq(got.sessions, {})
  _, _, made = list("x", nil, { provider_cfg = { agent = "dev" } })
  eq(made.cmd, { "agy", "acp", "--stdio", "--agent", "dev" })
  _, _, made = list(nil, nil, 5)
  eq({ made.cmd, made.env }, { { "agy", "acp", "--stdio" } })

  got, client = list({ keep_client = true }, function(c) c.is_running = function() return false end end)
  eq({ got.sessions, got.warm, client.stops }, { {}, nil, 1 })

  for answer, want in pairs({ [{ agentCapabilities = { loadSession = true } }] = { loadSession = true }, [{ agentCapabilities = 5 }] = {}, [{}] = {} }) do
    got = list({ keep_client = true, warm_ttl_ms = 0 }, nil, nil, { initialize = function(_, cb) cb(nil, answer) end })
    eq(got.warm.adopt().capabilities, want)
  end
  got = list({ keep_client = true, warm_ttl_ms = 0 }, nil, nil, { initialize = function(_, cb) cb(nil, "ok") end })
  eq(got.warm.adopt().capabilities, {})
  eq({ got.warm.adopt(), got.warm.is_running() }, { nil, false }, "only one can have it")

  -- Cancelled before the list came: nothing is reported, and no client is kept.
  local hold
  got, client = list({ keep_client = true }, function(c) c.stop = function(self) self.stops = self.stops + 1 end end, nil, { ["session/list"] = function(_, cb) hold = cb end })
  got.cancel()
  hold(nil, {})
  eq({ got.done, client.stops }, { nil, 1 })
end)

-- claude: the command and sessions -------------------------------------------------------------------------------------

---Start a claude driver without a process. `transport.opts` are the handlers that the driver gave it.
local function start_claude(cfg, resume, fork_at, opts)
  local events, sent, got = {}, {}, nil
  local pipe = { running = true, stops = 0 }
  function pipe:start() return true end
  function pipe:is_running() return self.running end
  function pipe:send(line)
    sent[#sent + 1] = vim.json.decode(line)
    return true
  end
  function pipe:stop() self.stops = self.stops + 1 end
  local drv
  with_stubs(transport, { new = function(o)
    pipe.opts = o
    return pipe
  end }, function()
    drv = claude.new(vim.tbl_extend("force", {
      cwd = CWD, provider_cfg = cfg or {}, on_event = function(event) events[#events + 1] = event end,
    }, opts or {}))
    drv:start(resume, function(err, info) got = { err = err and err.message, info = info } end, fork_at)
  end)
  local function feed(msg) drv:_on_line(type(msg) == "string" and msg or vim.json.encode(msg)) return take(events) end
  return { drv = drv, events = events, sent = sent, pipe = pipe, got = got, feed = feed, cmd = pipe.opts and pipe.opts.cmd }
end

---The value after a flag, or false.
local function flag(cmd, name)
  for i, arg in ipairs(cmd) do
    if arg == name then return cmd[i + 1] or true end
  end
  return false
end

run_test("claude conditions: a flag is given for each setting that has a value", function()
  local function flags(cfg, resume)
    local cmd = start_claude(cfg, resume).cmd
    return { flag(cmd, "--model"), flag(cmd, "--permission-mode"), flag(cmd, "--effort"), flag(cmd, "--agent"), flag(cmd, "--add-dir"), flag(cmd, "--resume") }
  end
  eq(flags({}), { false, "auto", false, false, false, false })
  eq(flags({ model = "", effort = "", agent = "", add_dirs = { "", 5 }, permission_mode = "", initial_mode = "" }, ""), { false, "auto", false, false, false, false })
  eq(flags({ model = 5, effort = 5, agent = 5, add_dirs = 5, permission_mode = 5, initial_mode = "plan" }), { false, "plan", false, false, false, false })
  eq(flags({ model = "m", effort = "low", agent = "a", add_dirs = { "/d" }, permission_mode = "plan", initial_mode = "no" }, "old"), { "m", "plan", "low", "a", "/d", "old" })
  eq(flags({ cmd = {}, model = "m" }), { "m", "auto", false, false, false, false }, "an empty command is none")
  eq(start_claude({ cmd = {} }).cmd[1], "claude")
  eq(start_claude({}, "").got.info.session_id, nil, "an empty id is a new session")
  eq(start_claude({ cmd = { "mine" }, model = "m" }).cmd, { "mine" })
  eq(start_claude({ cmd = { "mine" }, model = "m", chosen_options = { model = "c" } }).cmd, { "mine", "--model", "c" })
  local cmd = start_claude({ model = "c", chosen_options = { model = "c" } }).cmd
  eq(#vim.tbl_filter(function(arg) return arg == "--model" end, cmd), 1, "not twice")
  eq({ claude.can_fork({ cmd = {} }), claude.can_fork({ cmd = 5 }), claude.can_fork({ cmd = { "mine" } }) }, { true, true, false })
end)

run_test("claude conditions: the options of a session before the CLI has told its own", function()
  local function options(cfg)
    local info = start_claude(cfg).got.info
    return { info.models.currentModelId, info.config_options[1].currentValue, info.config_options[2].currentValue }
  end
  eq(options({}), { "default", "auto", "high" })
  eq(options({ cmd = { "mine" } }), { "default", "manual", "high" })
  eq(options({ model = "opus", initial_mode = "plan", effort = "low" }), { "opus", "plan", "low" })
end)

---Write a transcript for the session into the directory of the project. The home must be a temporary one.
local function transcript(home, id, entries, dir)
  local lines = vim.tbl_map(function(entry) return type(entry) == "string" and entry or vim.json.encode(entry) end, entries)
  local path = home .. "/.claude/projects/" .. (dir or "-work-project") .. "/" .. id .. ".jsonl"
  write(path, lines)
  return path
end

run_test("claude conditions: a copy ends at the last answer before its time, and only if the session went on", function()
  with_dir(function(home)
    local function at(sec) return string.format("2001-09-09T01:46:%02d.000Z", sec) end
    local function fork(entries)
      transcript(home, "old", entries)
      local run = start_claude({}, "old", 1000000000) -- 01:46:40
      return run.got.err or vim.list_slice(run.cmd, #run.cmd - (flag(run.cmd, "--resume-session-at") and 2 or 0))
    end
    local function entry(type, sec, uuid, more) return vim.tbl_extend("force", { type = type, timestamp = at(sec), uuid = uuid }, more or {}) end
    eq(fork({ "{broken", "7", entry("user", 1, "u"), entry("assistant", 2, "a") }), { "--fork-session" })
    eq(fork({
      entry("assistant", 2, "a"), entry("assistant", 3, 5), entry("user", 4, "u"), entry("system", 5, "s"), entry("assistant", 6, "side", { isSidechain = true }),
      entry("assistant", 7, "untimed", { timestamp = 5 }), entry("user", 50, "late"),
    }), { "--fork-session", "--resume-session-at", "a" })
    eq(fork({ entry("assistant", 2, "a"), entry("assistant", 50, "late") }), { "--fork-session", "--resume-session-at", "a" })
    -- These do not mean that the session went on.
    for _, more in ipairs({ entry("system", 50, "s"), entry("user", 50, "u", { isSidechain = true }) }) do
      eq(fork({ entry("assistant", 2, "a"), more }), { "--fork-session" })
    end
    eq(fork({ entry("user", 2, "u"), entry("user", 50, "late") }), "cannot copy the session: it had no answer yet")
    local run = start_claude({}, nil, 1000000000)
    eq({ run.got.err, flag(run.cmd, "--fork-session") }, { nil, false }, "without a session there is nothing to copy")
  end)
end)

run_test("claude conditions: what a resumed session shows of its transcript", function()
  with_dir(function(home)
    local function replay(entries, fork_at)
      transcript(home, "old", entries)
      return start_claude({}, "old", fork_at).events
    end
    local function user(content, more) return vim.tbl_extend("force", { type = "user", message = { content = content } }, more or {}) end
    local function bot(...) return { type = "assistant", message = { content = { ... } } } end
    eq(replay({ "{broken", "7", { type = "user" }, { type = "user", message = 5 }, { type = "assistant", message = { content = "text" } }, { type = "system", message = { content = { { type = "text", text = "s" } } } } }), {})
    eq(replay({ user("hello"), user("meta", { isMeta = true }) }), { { type = "user", text = "hello", replayed = true } })
    eq(replay({ user({ 7, { type = "text", text = "a" }, { type = "text", text = 5 }, { type = "other", text = "no" }, { type = "text", text = "b" } }) }), { { type = "user", text = "a\nb", replayed = true } })
    eq(replay({ user({ { type = "text", text = "meta" } }, { isMeta = true }) }), {})
    eq(replay({ user({
      { type = "tool_result", tool_use_id = "t1", content = "ok" }, { type = "tool_result", tool_use_id = "t2", is_error = true, content = "bad" },
      { type = "tool_result", content = "no id" }, { type = "other", tool_use_id = "t3" },
    }) }), {
      { type = "tool_call", id = "t1", status = "completed", raw_output = "ok" }, { type = "tool_call", id = "t2", status = "failed", raw_output = "bad" },
    })
    local events = replay({ bot(7, { type = "thinking", thinking = "" }, { type = "thinking", thinking = 5 }, { type = "other", thinking = "no" }, { type = "thinking", thinking = "think" },
      { type = "text", text = "" }, { type = "text", text = 5 }, { type = "other", text = "no" }, { type = "text", text = "say" },
      { type = "tool_use", name = "Read" }, { type = "other", id = "x" }, { type = "tool_use", id = "t", name = "Read", input = { path = "/a" } }) })
    eq(pluck(events, "type"), { "thought_delta", "assistant_delta", "tool_call" })
    eq({ events[1].text, events[2].text, events[3].title }, { "think", "say", "Read /a" })
    -- A copy shows only what is older.
    local answer = vim.tbl_extend("force", bot({ type = "text", text = "answer" }), { uuid = "a", timestamp = "2001-09-09T01:46:39.500Z" })
    eq(pluck(replay({
      user("old", { timestamp = "2001-09-09T01:46:39.000Z" }), answer, user("untimed", { timestamp = 5 }), user("late", { timestamp = "2001-09-09T01:46:41.000Z" }), "7", "{broken",
    }, 1000000000), "text"), { "old", "answer", "untimed" })
  end)
end)

run_test("claude conditions: the entries of the CLI in a user message are shown as what they are", function()
  with_dir(function(home)
    local function replay(text)
      transcript(home, "old", { { type = "user", message = { content = text } } })
      return vim.tbl_map(function(event) return { event.type, event.text, event.level } end, start_claude({}, "old").events)
    end
    local function task(inner) return replay("<task-notification>" .. inner .. "</task-notification>") end
    eq(task("<status>failed</status><summary>a &lt;b&gt;</summary>"), { { "notice", "Task update: a <b>", "error" } })
    eq(task("<status>stopped</status>"), { { "notice", "Task update: stopped", "info" } })
    eq(task(""), { { "notice", "Task update: done", "info" } })
    eq(replay("<command-name>/x</command-name><command-args>a b</command-args>"), { { "user", "/x a b" } })
    eq(replay("<command-name>/x</command-name><command-args></command-args>"), { { "user", "/x" } })
    eq(replay("<command-name>/x</command-name>"), { { "user", "/x" } })
    eq(replay("<command-name></command-name>"), {})
    eq(replay("<bash-input>ls</bash-input>"), { { "user", "! ls" } })
    eq(replay("<bash-input></bash-input><bash-stdout></bash-stdout>"), {})
    eq(replay("<bash-stdout>out</bash-stdout><bash-stderr>err</bash-stderr>"), { { "notice", "out", "info" }, { "notice", "err", "info" } })
    eq(replay("<system-reminder>x</system-reminder> <b>mine</b>"), { { "user", "<b>mine</b>" } })
    eq(replay("<system-reminder>not closed"), { { "user", "<system-reminder>not closed" } })
  end)
end)

run_test("claude conditions: the title of a listed session is its summary, its name, or the first thing the user said", function()
  with_dir(function(home)
    local function title(...)
      transcript(home, "sid", { ... })
      local got
      claude.list_sessions({}, CWD, function(_, sessions) got = sessions end)
      return got[1].title
    end
    local function user(content, more) return vim.tbl_extend("force", { type = "user", message = { content = content } }, more or {}) end
    eq(title("{broken", "7", user("first"), user("second")), "first")
    eq(title(user("first"), { type = "summary", summary = "S" }), "S")
    eq(title(user("first"), { type = "summary", summary = "" }, { type = "summary", summary = 5 }, { type = "other", summary = "no" }), "first")
    eq(title(user("first"), { type = "custom-title", customTitle = "C" }), "C")
    eq(title(user("first"), { type = "custom-title", customTitle = "" }, { type = "custom-title", customTitle = 5 }, { type = "other", customTitle = "no" }), "first")
    eq(title(user("meta", { isMeta = true }), { type = "assistant", message = { content = "bot" } }, { type = "user", message = 5 }, user(""), user("mine")), "mine")
    eq(title(user({ 7, { type = "other", text = "no" }, { type = "text", text = 5 }, { type = "text", text = "" }, { type = "text", text = "part" }, { type = "text", text = "later" } })), "part")
    eq(title("{}"), "sid", "nothing was said")
  end)
end)

run_test("claude conditions: a session that is in both forms of the directory is listed once, with its time if it has one", function()
  with_dir(function(home)
    vim.uv.fs_utime(transcript(home, "one", { "{}" }, "-work-pro-ject"), 1000000000, 1000000000)
    transcript(home, "one", { "{}" }, "-work-pro.ject")
    vim.uv.fs_utime(transcript(home, "two", { "{}" }, "-work-pro.ject"), 0, 0)
    local got
    claude.list_sessions({}, "/work/pro.ject/", function(_, sessions) got = sessions end)
    eq(pluck(got, "session_id"), { "one", "two" })
    eq(pluck(got, "updated_at"), { os.date("%Y-%m-%d %H:%M", 1000000000), false })
    vim.env.HOME = nil
    claude.list_sessions({}, CWD, function(_, sessions) got = sessions end)
    eq(got, {})
  end)
end)

-- claude: what the CLI reports -----------------------------------------------------------------------------------------

local function claude_tool(name, input, run)
  return (run or start_claude()).feed({ type = "assistant", message = { content = { { type = "tool_use", id = "t", name = name, input = input } } } })[1]
end

run_test("claude conditions: the title of a tool call has what it is about, cut to a line", function()
  local long = string.rep("x", 60)
  local function title(...) return claude_tool(...).title end
  eq(title(nil, {}), "tool")
  eq({ title("mcp__srv__do_it", {}), title("mcp__srv", {}) }, { "srv.do_it", "mcp__srv" })
  eq(title("Read", { file_path = CWD .. "/a", path = "/no" }), "Read a")
  eq(title("LS", { path = "/b", command = "no" }), "LS /b")
  for key, sep in pairs({ command = ": ", pattern = " ", query = " ", url = " " }) do
    eq(title("T", { [key] = "one\ntwo" }), "T" .. sep .. "one two", key)
    eq(title("T", { [key] = long }), "T" .. sep .. long:sub(1, 57) .. "...", key)
  end
  eq(title("Task", { description = "look", subagent_type = "explorer" }), "Task (explorer): look")
  eq(title("Task", { description = long, subagent_type = "" }), "Task: " .. long:sub(1, 50) .. "...")
  eq(title("Task", { description = "look", subagent_type = 5 }), "Task: look")
  eq(title("Task", "text"), "Task")
end)

run_test("claude conditions: the kind, the place and the diff of a tool call", function()
  for name, kind in pairs({
    Bash = "execute", PowerShell = "execute", Read = "read", Glob = "read", Grep = "read", WebSearch = "read", WebFetch = "read",
    Edit = "edit", Write = "edit", MultiEdit = "edit", Other = "other",
  }) do
    eq(claude_tool(name, {}).tool_kind, kind, name)
  end
  eq(claude_tool("Read", { file_path = "/a", path = "/no", offset = 3, start_line = 4 }).locations, { { path = "/a", line = 3 } })
  eq(claude_tool("Read", { path = "/b", start_line = 4 }).locations, { { path = "/b", line = 4 } })
  for _, input in ipairs({ { path = "" }, { path = 5 }, {}, "text" }) do
    eq(claude_tool("Read", input).locations, nil)
  end
  local function content(...) return claude_tool(...).content end
  eq(content("Write", { file_path = CWD .. "/a", path = "/no", content = "x" }), { { type = "diff", path = "a", file = CWD .. "/a", whole = true, oldText = "", newText = "x" } })
  eq(content("Write", { path = "/b", content = "x" })[1].file, "/b")
  eq(content("Write", { content = "x" })[1].file, "file")
  eq(content("Edit", { path = "/a", old_string = "o" }), { { type = "diff", path = "/a", file = "/a", replace_all = false, oldText = "o", newText = "" } })
  eq(content("Edit", { path = "/a", new_string = "n", replace_all = true }), { { type = "diff", path = "/a", file = "/a", replace_all = true, oldText = "", newText = "n" } })
  eq(content("MultiEdit", { path = "/a", edits = { 7, { old_string = "o" }, { new_string = "n" } } }), {
    { type = "diff", path = "/a", file = "/a", replace_all = false, oldText = "o", newText = "" }, { type = "diff", path = "/a", file = "/a", replace_all = false, oldText = "", newText = "n" },
  })
  for _, case in ipairs({
    { "Write", { path = "/a", content = 5 } }, { "Read", { path = "/a", content = "x" } }, { "Edit", { path = "/a" } }, { "Read", { path = "/a", old_string = "o" } },
    { "MultiEdit", { path = "/a", edits = {} } }, { "MultiEdit", { path = "/a", edits = "x" } }, { "MultiEdit", { path = "/a", edits = { 7 } } }, { "Read", { path = "/a", edits = { {} } } },
  }) do
    eq(content(case[1], case[2]), nil, case[1])
  end
end)

run_test("claude conditions: the result of a tool is its text, with images named by their type", function()
  local run = start_claude()
  local function result(blk, parent)
    return run.feed({ type = "user", parent_tool_use_id = parent, message = { content = { 7, { type = "other", tool_use_id = "x" }, { type = "tool_result", content = "no id" }, vim.tbl_extend("force", { type = "tool_result", tool_use_id = "t" }, blk) } } })
  end
  eq(result({ content = "out" }), { { type = "tool_call", id = "t", status = "completed", raw_output = "out" } })
  eq(result({ content = "bad", is_error = true }, "p"), { { type = "tool_call", id = "t", status = "failed", raw_output = "bad", parent_id = "p" } })
  eq(result({ content = {
    { text = "a" }, { type = "image", source = { media_type = "image/png" }, media_type = "no" }, { type = "image", source = 5, media_type = "image/gif" }, { type = "image" }, "b", 7, { type = "other" },
  } })[1].raw_output, "a\n[image: image/png]\n[image: image/gif]\n[image: image]\nb")
  eq(result({ content = 5 })[1].raw_output, "5")
  eq(result({})[1].raw_output, "")
  has(result({ content = { { type = "other", value = "v" } } })[1].raw_output, '"v"')
  eq(run.feed({ type = "user", message = "text" }), {})
  eq(run.feed({ type = "other", message = { content = { { type = "tool_result", tool_use_id = "t" } } } }), {})
end)

run_test("claude conditions: a list of todos is a plan if it has any, both streamed and at once", function()
  local run = start_claude()
  local function plan(input, name)
    local function of(events) return vim.tbl_filter(function(event) return event.type == "plan" end, events)[1] end
    local once = of(run.feed({ type = "assistant", message = { content = { { type = "tool_use", id = "t", name = name or "TodoWrite", input = input } } } }))
    run.feed({ type = "stream_event", event = { type = "content_block_start", content_block = { type = "tool_use", id = "t", name = name or "TodoWrite" } } })
    run.feed({ type = "stream_event", event = { type = "content_block_delta", delta = { type = "input_json_delta", partial_json = vim.json.encode(input) } } })
    eq(of(run.feed({ type = "stream_event", event = { type = "content_block_stop" } })), once)
    return once and once.entries
  end
  eq(plan({ todos = { 7, {}, { content = "a" }, { content = "b", status = "completed" } } }), { { content = "a", status = "pending" }, { content = "b", status = "completed" } })
  eq(plan({ todos = {} }), nil)
  eq(plan({ todos = "x" }), nil)
  eq(plan({ todos = { {} } }), nil)
  eq(plan("text"), nil)
  eq(plan({ todos = { { content = "a" } } }, "Other"), nil)
end)

run_test("claude conditions: what is streamed is not shown again with the whole message", function()
  local run = start_claude()
  local function ev(event, parent) return run.feed({ type = "stream_event", event = event, parent_tool_use_id = parent }) end
  local whole = { type = "assistant", message = { content = { 7, { type = "text", text = "say" }, { type = "thinking", thinking = "think" }, { type = "redacted_thinking" }, { type = "text", text = "" }, { type = "text", text = 5 },
    { type = "other", text = "no" }, { type = "thinking", thinking = "" }, { type = "thinking", thinking = 5 }, { type = "other", thinking = "no" }, { type = "tool_use", name = "no id" }, { type = "other", id = "x" } } } }
  eq(pluck(run.feed(whole), "text"), { "say", "think", "[redacted thinking]" })
  for _, delta in ipairs({ { type = "text_delta", text = "" }, { type = "text_delta", text = 5 }, { type = "other", text = "x" }, { type = "thinking_delta", thinking = "" }, { type = "thinking_delta", thinking = 5 }, { type = "other", thinking = "x" }, 5 }) do
    eq(ev({ type = "content_block_delta", delta = delta }), {})
  end
  eq(pluck(run.feed(whole), "text"), { "say", "think", "[redacted thinking]" }, "nothing was streamed")
  eq(ev({ type = "content_block_delta", delta = { type = "text_delta", text = "say" } }, "p"), { { type = "assistant_delta", text = "say", parent_id = "p" } })
  eq(pluck(run.feed(whole), "text"), { "think", "[redacted thinking]" })
  eq(ev({ type = "content_block_delta", delta = { type = "thinking_delta", thinking = "think" } }, "")[1], { type = "thought_delta", text = "think" })
  eq(pluck(run.feed(whole), "text"), { "say" })
  for _, event in ipairs({ { type = "content_block_start", content_block = 5 }, { type = "other", content_block = { type = "tool_use", id = "x" } }, { type = "content_block_start", content_block = { type = "tool_use" } },
    { type = "content_block_start", content_block = { type = "text", id = "x" } }, { type = "other", delta = { type = "text_delta", text = "x" } } }) do
    eq(ev(event), {})
  end
  eq(run.feed({ type = "stream_event", event = 5 }), {})
  eq(run.feed({ type = "other", event = { type = "content_block_delta", delta = { type = "text_delta", text = "x" } } }), {})
  eq(run.feed({ type = "assistant", message = 5 }), {})
  eq({ run.feed("{broken"), run.feed("7") }, { {}, {} })
end)

run_test("claude conditions: the input of a streamed tool belongs to the block with its index", function()
  local run = start_claude()
  local function ev(event) return run.feed({ type = "stream_event", event = event }) end
  local function start(index, blk) return ev({ type = "content_block_start", index = index, content_block = blk }) end
  local function json(index, text) return ev({ type = "content_block_delta", index = index, delta = { type = "input_json_delta", partial_json = text } }) end
  local function stop(index) return pluck(ev({ type = "content_block_stop", index = index }), "title") end
  start(1, { type = "tool_use", id = "a", name = "Read" })
  start(2, { type = "tool_use", id = "b", name = "Write" })
  json(1, '{"path":')
  json(2, '{"path":"/two"}')
  json(1, '"/one"}')
  eq(ev({ type = "content_block_delta", index = 1, delta = { type = "input_json_delta", partial_json = 5 } }), {})
  eq(ev({ type = "content_block_delta", index = 1, delta = { type = "other", partial_json = "x" } }), {})
  eq({ stop(1), stop(2), stop(3) }, { { "Read /one" }, { "Write /two" }, {} })
  start(nil, { type = "tool_use", id = "c", name = "Read" })
  json(0, '{"path":"/zero"}')
  eq(stop(nil), { "Read /zero" })
  for _, case in ipairs({ { { type = "text", id = "d" }, "{}" }, { { type = "tool_use" }, "{}" }, { { type = "tool_use", id = "d" }, "" }, { { type = "tool_use", id = "d" }, "5" }, { { type = "tool_use", id = "d" }, "{" } }) do
    start(4, case[1])
    json(4, case[2])
    eq(stop(4), {})
  end
end)

run_test("claude conditions: the first message names the session, its model, its mode, and its commands", function()
  local run = start_claude({ model = "m0", permission_mode = "plan" })
  local function init(fields) return run.feed(vim.tbl_extend("force", { type = "system", subtype = "init" }, fields)) end
  for _, empty in ipairs({ "", 5 }) do
    local events = init({ session_id = empty, model = empty, permissionMode = empty, slash_commands = 5, skills = {} })
    eq(pluck(events, "type"), { "config" })
    eq({ events[1].models.currentModelId, events[1].config_options[1].currentValue }, { "m0", "plan" })
  end
  local events = init({ session_id = "s", model = "m1", permissionMode = "auto", slash_commands = { "a", "", 7, { name = "" }, { name = 5 }, { name = "b", is_skill = true } }, skills = { "sk", { name = "sk2" } } })
  eq(pluck(events, "type"), { "session", "config", "commands", "skills" })
  eq({ events[1].session_id, events[2].models.currentModelId, events[2].config_options[1].currentValue }, { "s", "m1", "auto" })
  eq(pluck(events[3].commands, "name"), { "a", "b" })
  eq(pluck(events[3].commands, "source"), { "cli", "cli" })
  eq(pluck(events[3].commands, "is_skill"), { false, true })
  eq(pluck(events[4].skills, "source"), { "skill", "skill" })
  eq(pluck(events[4].skills, "is_skill"), { true, true })
end)

run_test("claude conditions: commands that are listed twice keep what was known, and gain what was missing", function()
  local run = start_claude()
  local function skills(...) return run.feed({ type = "system", subtype = "init", skills = { ... } })[2].skills end
  local full = { name = "a", description = "D", argumentHint = "H", argument_hint = "no", path = "/p", scope = "user" }
  local known = { name = "a", description = "D", argument_hint = "H", path = "/p", scope = "user", source = "skill", is_skill = true }
  eq(skills({ name = "a", description = "", argumentHint = "", argument_hint = "", path = "", scope = "" }), { { name = "a", source = "skill", is_skill = true } })
  eq(skills({ name = "a", description = 5, argumentHint = 5, argument_hint = 5, path = 5, scope = 5 }), { { name = "a", source = "skill", is_skill = true } })
  eq(skills(full), { known })
  eq(skills({ name = "a", description = "new", argument_hint = "new", path = "new", scope = "new" }), { known })
  eq(skills("a", { name = "b", argumentHint = "", argument_hint = "H2" })[2].argument_hint, "H2")
  eq(run.drv._skills[1], known)
end)

run_test("claude conditions: the models and commands that the CLI lists at the start", function()
  local function start(response, error)
    local run = start_claude({ model = "m" })
    eq(run.sent[1].request.subtype, "initialize")
    return run.feed({ type = "control_response", response = { request_id = run.sent[1].request_id, subtype = error and "error" or "success", error = error, response = response } })
  end
  local events = start({ commands = { { name = "c" } }, models = { 7, {}, { value = "v", id = "no", displayName = "V", name = "no" }, { id = "i", modelId = "no", name = "I" }, { modelId = "x" }, { value = "y" }, { id = "z" } } })
  eq(events[1].models, { currentModelId = "m", availableModels = { { modelId = "v", name = "V" }, { modelId = "i", name = "I" }, { modelId = "x", name = "x" }, { modelId = "y", name = "y" }, { modelId = "z", name = "z" } } })
  eq(pluck(events[2].commands, "name"), { "c" })
  for _, response in ipairs({ { models = {} }, { models = 5 }, { models = { {} } }, {}, "text" }) do
    eq(start(response), {})
  end
  eq(start({ models = { { id = "a" } } }, "old CLI"), {})
  local run = start_claude()
  eq(run.feed({ type = "control_response", response = 5 }), {})
  eq(run.feed({ type = "control_response", response = { response = { models = { { id = "a" } } } } }), {}, "an answer to nothing")
end)

run_test("claude conditions: a refused setting has the reason, or says that it failed", function()
  local run = start_claude()
  local function set(error)
    local got
    run.drv:set_config_option("thought_level", "low", function(err) got = err and err.message end)
    run.feed({ type = "control_response", response = { request_id = run.sent[#run.sent].request_id, subtype = "error", error = error } })
    return got
  end
  eq({ set("no"), set(nil) }, { "no", "control request failed" })
  run.pipe.send = function() return false end
  local got
  run.drv:set_mode("plan", function(err) got = err.message end)
  eq(got, "send failed")
  run.drv._active_turn_cb = function() end
  run.drv:cancel() -- nobody waits for the answer to it
  run.drv:send_prompt("hi", function(err) got = err.message end)
  eq(got, "Failed to send prompt to claude")
end)

run_test("claude conditions: the notices of the system say what happened, or at least that it did", function()
  local run = start_claude()
  local function notice(fields)
    local event = run.feed(vim.tbl_extend("force", { type = "system" }, fields))[1]
    return event and { event.text, event.level }
  end
  eq(notice({ subtype = "compact_boundary", compact_metadata = { pre_tokens = 1000 } })[1]:match("^Context compacted %(from .+ tokens%)$") ~= nil, true)
  eq(notice({ subtype = "compact_boundary", compact_metadata = 5 }), { "Context compacted", "info" })
  eq(notice({ subtype = "compact_boundary" }), { "Context compacted", "info" })
  eq(notice({ subtype = "status", status = "compacting" }), { "Status: compacting", "info" })
  eq({ notice({ subtype = "status", status = "" }), notice({ subtype = "status", status = 5 }), notice({ subtype = "other", status = "x" }) }, {})
  eq(notice({ subtype = "task_started", description = "look", task_id = "1" })[1], "Task started: look")
  eq(notice({ subtype = "task_started", description = "", task_id = "1" })[1], "Task started: 1")
  eq(notice({ subtype = "task_started", description = 5 })[1], "Task started: task")
  eq(notice({ subtype = "task_notification", summary = "found", status = "completed" }), { "Task update: found", "info" })
  eq(notice({ subtype = "task_notification", summary = "", status = "failed" }), { "Task update: failed", "error" })
  eq(notice({ subtype = "task_notification", summary = 5 }), { "Task update: done", "info" })
  eq(notice({ subtype = "hook_response", outcome = "error", stderr = "bad", hook_name = "h" }), { "Hook error: bad", "warn" })
  eq(notice({ subtype = "hook_response", exit_code = 2, hook_name = "h" }), { "Hook error: h", "warn" })
  eq(notice({ subtype = "hook_response", exit_code = 2 }), { "Hook error: hook failed", "warn" })
  eq({ notice({ subtype = "hook_response", exit_code = 0 }), notice({ subtype = "hook_response" }), notice({ subtype = "hook_response", exit_code = "2" }), notice({ subtype = "other", outcome = "error" }) }, {})
end)

-- claude: turns --------------------------------------------------------------------------------------------------------

---A claude driver with a turn that runs.
local function claude_turn(cfg, opts)
  local run = start_claude(cfg, nil, nil, opts)
  run.ends = {}
  function run.prompt()
    run.drv:send_prompt("hi", function(err, res) run.ends[#run.ends + 1] = err and { err.message } or res.stop_reason end)
  end
  run.prompt()
  return run
end

run_test("claude conditions: how a turn ends, by the result", function()
  local function result(msg, prepare)
    local run = claude_turn()
    if prepare then prepare(run) end
    local events = run.feed(vim.tbl_extend("force", { type = "result" }, msg))
    return { run.ends[1], events[1] and events[1].text }
  end
  eq(result({ subtype = "success", result = "text", stop_reason = "max_tokens" }), { "max_tokens", "text" })
  eq(result({ result = "" }), { "end_turn" })
  eq(result({ result = 5 }), { "end_turn" })
  eq(result({ result = "text" }, function(run) run.feed({ type = "stream_event", event = { type = "content_block_delta", delta = { type = "text_delta", text = "text" } } }) end), { "end_turn" })
  eq(result({ subtype = "success", is_error = true, result = "bad" }), { { "bad" } })
  eq(result({ subtype = "error_max_turns", result = "", errors = { "a", "b" } }), { { "a; b" } })
  eq(result({ subtype = "error_max_turns", errors = {} }), { { "Turn failed: error_max_turns" } })
  eq(result({ is_error = true }), { { "Turn failed: error" } })
  local function cancel(run) run.drv:cancel() end
  eq(result({ subtype = "error_during_execution" }, cancel), { "cancelled" })
  eq(result({ subtype = "success" }, cancel), { "end_turn" }, "it was done before the cancel")
  -- After the turn, an error is a notice, also when that turn was cancelled.
  eq(result({ subtype = "error", result = "late" }, function(run)
    run.drv:cancel()
    run.feed({ type = "result", subtype = "error" })
    eq(run.ends, { "cancelled" })
    run.ends = {}
  end), { nil, "late" })
end)

run_test("claude conditions: the id of a session is told again only if it has changed", function()
  local run = claude_turn()
  local function ids(id)
    local events = vim.tbl_filter(function(event) return event.type == "session" end, run.feed({ type = "result", session_id = id }))
    return pluck(events, "session_id")
  end
  eq({ ids("s"), ids("s"), ids(""), ids(5), ids("t") }, { { "s" }, {}, {}, {}, { "t" } })
end)

run_test("claude conditions: a turn goes on after a result while a message waits, but not after a cancel", function()
  local run = claude_turn()
  eq(run.drv:can_steer(), true)
  run.drv:steer("more", "m1")
  run.feed({ type = "result" })
  eq({ run.ends, run.drv:can_steer() }, { {}, true })
  run.feed({ type = "user", isReplay = true, uuid = run.sent[#run.sent].uuid, message = { content = "more" } })
  run.feed({ type = "result" })
  eq({ run.ends, run.drv:can_steer() }, { { "end_turn" }, false })

  run = claude_turn()
  run.drv:steer("more", "m1")
  run.drv:cancel()
  run.feed({ type = "result" })
  eq(run.ends, { "end_turn" })

  run = claude_turn()
  run.pipe.running = false
  eq(run.drv:can_steer(), false)
  local sent = #run.sent
  run.drv:cancel()
  eq(#run.sent, sent, "there is nothing to cancel")

  run = start_claude()
  sent = #run.sent
  run.drv:cancel()
  eq(#run.sent, sent)
end)

run_test("claude conditions: a cancel between two turns ends at once when all messages were taken back", function()
  local function waiting()
    local run = claude_turn()
    run.drv:steer("one", "m1")
    run.drv:steer("two", "m2")
    return run
  end
  local function withdraw(run, n, response, subtype)
    local asked = vim.tbl_filter(function(msg) return msg.request and msg.request.subtype == "cancel_async_message" end, run.sent)
    run.feed({ type = "control_response", response = { request_id = asked[n].request_id, subtype = subtype or "success", error = "no", response = response } })
  end
  local run = waiting()
  run.feed({ type = "result" })
  run.drv:cancel()
  withdraw(run, 1, { cancelled = true })
  eq(run.ends, {}, "one is still there")
  withdraw(run, 2, { cancelled = true })
  eq(run.ends, { "cancelled" })

  run = waiting()
  run.drv:cancel()
  withdraw(run, 1, { cancelled = true })
  withdraw(run, 2, { cancelled = true })
  eq(run.ends, {}, "the turn itself still runs")

  run = waiting()
  run.feed({ type = "result" })
  run.drv:cancel()
  withdraw(run, 1, { cancelled = true })
  for _, answer in ipairs({ { { cancelled = false } }, { "text" }, { {}, "error" } }) do
    local other = waiting()
    other.feed({ type = "result" })
    other.drv:cancel()
    withdraw(other, 1, { cancelled = true })
    withdraw(other, 2, answer[1], answer[2])
    eq(other.ends, {}, "it was not taken back")
  end
  -- The user goes on before the answer: it must not end the new turn.
  run.prompt()
  run.drv._between_turns = true
  withdraw(run, 2, { cancelled = true })
  eq(run.ends, {})
end)

run_test("claude conditions: a message that comes back is stopped only if it was withdrawn and nothing else runs", function()
  local function interrupts(run)
    return #vim.tbl_filter(function(msg) return msg.request and msg.request.subtype == "interrupt" end, run.sent)
  end
  local run = claude_turn()
  run.drv:steer("one", "m1")
  local uuid = run.sent[#run.sent].uuid
  run.drv:cancel()
  run.feed({ type = "result" })
  eq(interrupts(run), 1)
  run.feed({ type = "user", isReplay = true, uuid = "unknown", message = {} })
  eq(interrupts(run), 1)
  run.feed({ type = "user", isReplay = true, message = {} })
  run.prompt()
  run.feed({ type = "user", isReplay = true, uuid = uuid, message = {} })
  eq(interrupts(run), 1, "another turn runs")
end)

run_test("claude conditions: the usage of a turn, and its cost by what the session had cost before", function()
  local function usage(run, msg)
    return vim.tbl_filter(function(event) return event.type == "usage" end, run.feed(vim.tbl_extend("force", { type = "result" }, msg)))[1]
  end
  local run = claude_turn()
  eq(usage(run, {}), nil)
  local first = usage(run, { usage = { input_tokens = 1, cache_read_input_tokens = 2, cache_creation_input_tokens = 3, output_tokens = 4 }, total_cost_usd = 2 })
  eq(first, { type = "usage", used = 10, cost = 2, turn = { input = 6, cached = 2, output = 4, cost = 2 } })
  eq(usage(run, { usage = {} }), { type = "usage", used = 0, turn = { input = 0, cached = 0, output = 0 } })
  eq(usage(run, { usage = {}, total_cost_usd = 5 }).turn.cost, 3, "a result without a cost does not lose the former one")
  eq(usage(run, { usage = { input_tokens = 1 }, model_usage_since_last_result = {} }).turn.input, 1)
  eq(usage(run, { usage = { input_tokens = 1 }, model_usage_since_last_result = { a = { inputTokens = 5, cacheReadInputTokens = 2, cacheCreationInputTokens = 1, outputTokens = 3, costUSD = 0.5 } } }).turn, { input = 8, cached = 2, output = 3, cost = 0.5 })
  eq(usage(run, { usage = {}, model_usage_since_last_result = { a = { costUSD = 1 }, b = { costUSD = 2 } } }).turn, { input = 0, cached = 0, output = 0, cost = 3 })
  local since = { paid = { costUSD = 1 } }
  for i = 1, 20 do since["free" .. i] = {} end
  eq(usage(run, { usage = {}, model_usage_since_last_result = since }).turn.cost, 1, "models without a cost do not hide it")
  with_dir(function(home)
    transcript(home, "old", { { type = "assistant", uuid = "a", timestamp = "2001-09-09T01:46:39.000Z" } })
    local copy = start_claude({}, "old", 1000000000)
    eq(usage(copy, { usage = {}, total_cost_usd = 9 }).turn.cost, nil, "a copy has the cost of the original")
    local resumed = start_claude({}, "old")
    eq(usage(resumed, { usage = {}, total_cost_usd = 9 }).turn.cost, nil, "it has the cost of earlier runs")
    eq(usage(resumed, { usage = {}, total_cost_usd = 10 }).turn.cost, 1)
  end)
end)

run_test("claude conditions: the size of the context is that of the model that answers, or else the largest", function()
  local function size(model_usage, answer, parent)
    local run = claude_turn()
    run.feed({ type = "stream_event", parent_tool_use_id = parent, event = { type = "message_start", message = answer } })
    return vim.tbl_filter(function(event) return event.type == "usage" end, run.feed({ type = "result", usage = {}, modelUsage = model_usage }))[1].size
  end
  local usage = { big = { contextWindow = 1000, canonicalModel = "b" }, small = { contextWindow = 200, canonicalModel = "s" }, alias = { contextWindow = 300, canonicalModel = "real" }, odd = 5, none = {} }
  eq({ size(usage, { model = "small" }), size(usage, { model = "real" }), size(usage, { model = "other" }), size(usage, 5) }, { 200, 300, 1000, 1000 })
  eq(size(usage, { model = "small" }, "sub"), 1000, "an agent below it is not the one that answers")
  eq(size(5, { model = "small" }), nil)
  eq(size(nil, { model = "small" }), nil)
end)

run_test("claude conditions: the context is what the last request had, and not that of an agent below", function()
  local run = claude_turn()
  local function delta(usage, parent, type) return run.feed({ type = "stream_event", parent_tool_use_id = parent, event = { type = type or "message_delta", usage = usage } }) end
  eq(delta({ input_tokens = 3, cache_read_input_tokens = 4, output_tokens = 5 }), { { type = "usage", used = 12 } })
  eq(delta({ input_tokens = 3 }, "sub"), {})
  eq(delta({ input_tokens = 0 }), {})
  eq(delta({ output_tokens = 3, cache_read_input_tokens = 4 }), {})
  eq(delta("none"), {})
  eq(delta({ input_tokens = 3 }, nil, "other"), {})
end)

-- claude: requests -----------------------------------------------------------------------------------------------------

---Ask for a tool. Returns the event, and a function that answers it and gives what is sent to the CLI.
local function claude_ask(request, cfg)
  local run = start_claude(cfg)
  local event = run.feed({ type = "control_request", request_id = "r", request = type(request) == "table" and vim.tbl_extend("force", { subtype = "can_use_tool" }, request) or request })[1]
  return event, function(option)
    event.respond(option)
    return run.sent[#run.sent].response.response
  end, run
end

run_test("claude conditions: the questions of a tool take what each field has", function()
  local event, answer = claude_ask({ tool_name = "AskUserQuestion", input = { questions = {
    7, { question = "Q", header = "H", multiSelect = true, options = { 7, "plain", { label = "L", value = "no", description = "D" }, { value = "V", description = 5 }, {} } },
    { header = "Head", is_multi_select = true }, { header = 5, options = "x" }, {},
  } } })
  eq({ event.type, event.title }, { "question", "Q" })
  local q = event.questions
  eq(pluck(q, "id"), { "Q", "Head", "5", "q5" })
  eq(pluck(q, "question"), { "Q", "Head", "5", "Question" })
  eq(pluck(q, "header"), { "H", "Head", false, false })
  eq(pluck(q, "is_multi_select"), { true, true, false, false })
  for _, key in ipairs({ "label", "value" }) do
    eq(pluck(q[1].options, key), { "plain", "L", "V", "" })
  end
  eq(pluck(q[1].options, "description"), { false, "D", false, false })
  eq(answer({ answers = { Q = { "a", 1 }, Head = true } }).updatedInput.answers, { Q = "a, 1", Head = "true" })
  eq(answer({ answers = 5 }), { behavior = "deny", message = "User cancelled question." })
  eq(answer(nil).behavior, "deny")
  eq(claude_ask({ tool_name = "AskUserQuestion", input = { questions = {} } }).title, "Question")
  for _, request in ipairs({ { tool_name = "AskUserQuestion", input = { questions = "x" } }, { tool_name = "AskUserQuestion", input = "x" }, { tool_name = "Other", input = { questions = { {} } } } }) do
    eq(claude_ask(request).type, "permission")
  end
end)

run_test("claude conditions: an answer to a permission has the input, the rules, and the reason", function()
  local event, answer = claude_ask({ tool_name = "Read", tool_use_id = "t", input = { path = "/a" } })
  eq({ event.tool_call.toolCallId, event.tool_call.title, event.tool_call.name }, { "t", "Read /a", "Read" })
  eq(answer(event.options[1]), { behavior = "allow", updatedInput = { path = "/a" } })
  eq(answer(event.options[2]).updatedPermissions, { { type = "addRules", behavior = "allow", destination = "localSettings", rules = { { toolName = "Read" } } } })
  eq(answer(event.options[3]), { behavior = "deny", message = "User rejected tool execution." })
  eq(answer({ kind = "reject_once", reason = "why" }).message, "User rejected tool execution. The user said: why")
  eq(answer(nil), { behavior = "deny", message = "User rejected tool execution." })
  event, answer = claude_ask({ display_name = "Shown" })
  eq({ event.tool_call.name, answer(event.options[1]) }, { "Shown", { behavior = "allow", updatedInput = vim.empty_dict() } })
  eq(claude_ask({}).tool_call.name, "Tool")
  local _, _, run = claude_ask(5)
  has(run.sent[#run.sent].response.error, "Unsupported control request")
end)

run_test("claude conditions: what 'always allow' says for each update that the CLI proposes", function()
  local function label(...)
    return claude_ask({ tool_name = "Read", input = {}, permission_suggestions = { ... } }).options[2].name
  end
  local function rules(type, behavior, list, destination) return { type = type, behavior = behavior, rules = list, destination = destination } end
  eq(label({ type = "setMode", mode = "plan", destination = "session" }), "Always allow in this session: mode plan")
  has(label({ type = "setMode", mode = 5 }), '"mode":5')
  has(label({ type = "other", mode = "plan" }), '"other"')
  eq(label(rules("addRules", "allow", { { toolName = "Read", ruleContent = "/a" }, { toolName = "Bash" }, { toolName = "X", ruleContent = 5 }, "plain" }, "userSettings")),
    "Always allow in all projects: Read(/a), Bash, every command, X, plain")
  eq(label(rules("addRules", "deny", { { toolName = "X" } }, "elsewhere")), "Always allow in elsewhere: deny X")
  eq(label(rules("addRules", 5, { { toolName = "X" } }, 5)), "Always allow: X")
  eq(label(rules("replaceRules", "allow", { { toolName = "X" } })), "Always allow: replace rules with X")
  eq(label(rules("removeRules", "allow", { { toolName = "X" } })), "Always allow: remove rule allow X")
  has(label(rules("addRules", "allow", "x")), '"addRules"')
  eq(label({ type = "addDirectories", directories = { "/a", "/b" } }), "Always allow: directory /a, directory /b")
  eq(label({ type = "removeDirectories", directories = { "/a" } }), "Always allow: remove directory /a")
  has(label({ type = "addDirectories", directories = "x" }), '"addDirectories"')
  has(label("odd"), '"odd"')
  eq(#claude_ask({ tool_name = "Bash", input = { command = "a; (b)" }, permission_suggestions = {} }).options, 2, "no rule is narrow enough")
  eq(claude_ask({ tool_name = "Read", input = {}, permission_suggestions = {} }).options[2].name, "Always allow in this project: Read", "the CLI proposes nothing")
  eq(#claude_ask({ tool_name = "Bash", input = "x" }).options, 2)
  eq(claude_ask({ tool_name = "Bash", input = { command = "git log -3" }, permission_suggestions = 5 }).options[2]._suggestions[1].rules, { { toolName = "Bash", ruleContent = "git log:*" } })
  eq(claude_ask({ tool_name = "PowerShell", input = { command = "a | b" } }).options[2]._suggestions[1].rules, { { toolName = "PowerShell", ruleContent = "a | b" } })
end)

run_test("claude conditions: only a plain rule for the web answers the waiting requests too", function()
  local function option(tool, suggestions)
    local options = claude_ask({ tool_name = tool, input = {}, permission_suggestions = suggestions }).options
    return { options[2]._rule or false, options[2]._shared, options[3]._rule or false }
  end
  local function update(tool, content, more)
    return vim.tbl_extend("force", { type = "addRules", behavior = "allow", destination = "localSettings", rules = { { toolName = tool, ruleContent = content } } }, more or {})
  end
  eq(option("WebFetch", { update("WebFetch", "domain:a.org") }), { "WebFetch(domain:a.org)", true, "WebFetch" })
  eq(option("WebFetch", { update("WebFetch") }), { "WebFetch", true, false }, "every site is allowed already")
  eq(option("WebSearch", { update("WebSearch", 5) }), { "WebSearch", true, false })
  for destination, shared in pairs({ projectSettings = true, userSettings = true, session = false }) do
    eq(option("WebSearch", { update("WebSearch", nil, { destination = destination }) })[2], shared, destination)
  end
  for what, suggestions in pairs({
    two = { update("WebSearch"), update("WebSearch") }, text = { "x" }, type = { update("WebSearch", nil, { type = "replaceRules" }) }, behavior = { update("WebSearch", nil, { behavior = "deny" }) },
    rules = { update("WebSearch", nil, { rules = "x" }) }, ["two rules"] = { update("WebSearch", nil, { rules = { { toolName = "WebSearch" }, { toolName = "WebSearch" } } }) },
    rule = { update("WebSearch", nil, { rules = { "WebSearch" } }) }, tool = { update("WebFetch") },
  }) do
    eq(option("WebSearch", suggestions), { false, false, false }, what)
  end
  eq(option("Read", { update("Read") }), { false, false, false }, "the CLI decides what it covers")
end)

-- codex: start ---------------------------------------------------------------------------------------------------------

local function codex_replies(more)
  return vim.tbl_extend("force", {
    initialize = function(_, cb) cb(nil, {}) end,
    ["model/list"] = function(_, cb) cb(nil, { data = {} }) end,
    ["thread/start"] = function(_, cb) cb(nil, { thread = { id = "new" } }) end,
    ["thread/resume"] = function(_, cb) cb(nil, {}) end,
    ["thread/fork"] = function(_, cb) cb(nil, { thread = { id = "copy" } }) end,
    ["skills/list"] = function(_, cb) cb(nil, { data = {} }) end,
  }, more or {})
end

local function codex_params(client, method)
  for _, request in ipairs(client.requests) do
    if request.method == method then return request.params end
  end
end

run_test("codex conditions: the command and the mode of a session, by its settings", function()
  local function start(cfg)
    local _, _, _, client, made = start_rpc(codex, cfg, codex_replies())
    local params = codex_params(client, "thread/start")
    return made.cmd, { params.sandbox, params.approvalPolicy }
  end
  local base = { "codex", "app-server", "--stdio" }
  eq({ start({}) }, { base, { "workspace-write", "on-request" } })
  eq({ start({ cmd = {}, args = 5 }) }, { base, { "workspace-write", "on-request" } })
  eq({ start({ cmd = "codex", initial_mode = "unknown" }) }, { base, { "workspace-write", "on-request" } })
  eq({ start({ cmd = { "mine" }, args = { 5 }, sandbox = "read-only" }) }, { { "mine", "5" }, { "read-only", "on-request" } })
  eq(select(2, start({ initial_mode = "full-auto", sandbox = "read-only", approval_policy = "untrusted" })), { "read-only", "untrusted" })
  eq(select(2, start({ initial_mode = "full-auto" })), { "workspace-write", "never" })
  local got = start_rpc(codex, { initial_mode = "unknown" }, codex_replies())
  eq({ got.info.config_options[1].currentValue, got.info.config_options[2].currentValue }, { "workspace-write", "medium" })
  got = start_rpc(codex, { sandbox = "read-only", effort = "low" }, codex_replies())
  eq({ got.info.config_options[1].currentValue, got.info.config_options[2].currentValue }, { "read-only", "low" })
end)

run_test("codex conditions: a thread is started, resumed or copied, and what its answer changes", function()
  local function start(answer, resume, cfg, fork_at)
    local got, drv, events, client = start_rpc(codex, cfg, codex_replies({
      ["thread/start"] = function(_, cb) cb(nil, answer) end, ["thread/resume"] = function(_, cb) cb(nil, answer) end, ["thread/fork"] = function(_, cb) cb(nil, answer) end,
      ["thread/read"] = function(_, cb) cb(nil, { thread = { turns = { { id = "t1", startedAt = 5 }, { id = "t2", startedAt = "6" }, { id = "t3", startedAt = 10 } } } }) end,
    }), resume, fork_at)
    return got.info or got.err, drv, events, client
  end
  local info, drv = start({ thread = { id = "x", name = "N" }, model = "m", reasoningEffort = "high" })
  eq({ info.session_id, info.title, drv._model, drv._effort }, { "x", "N", "m", "high" })
  eq(select(2, start({ reasoningEffort = "high" }, nil, { effort = "low" }))._effort, "low")
  eq(select(2, start({ reasoningEffort = "high" }, nil, { effort = "" }))._effort, "high")
  eq(select(2, start({}, nil, { effort = "" }))._effort, "")
  eq(select(2, start({ reasoningEffort = "high" }, "old", { effort = "low" }))._effort, "high", "a resumed thread keeps its own")
  eq(select(2, start({ reasoningEffort = "high" }, "old", { effort = "low", chosen_options = { effort = "low" } }))._effort, "low")
  for _, answer in ipairs({ {}, { thread = 5 }, { thread = {} }, "text" }) do
    info = start(answer, "old")
    eq({ info.session_id, info.title }, { "old", nil })
  end
  local items = { { items = { { type = "userMessage", content = "hi" } } }, { items = 5 }, 7 }
  eq(pluck(select(3, start({ thread = { id = "x", turns = items } }, "old")), "text"), { "hi", false })
  eq(pluck(select(3, start({ thread = { id = "x", turns = items } })), "type"), { "skills" }, "a new thread has nothing to replay")
  eq(pluck(select(3, start({ thread = { id = "x", turns = 5 } }, "old")), "type"), { "skills" })
  eq(select(4, start({}, "")).requests[3].method, "thread/start")
  local client = select(4, start({ thread = { id = "copy" } }, "old", nil, 10.9))
  eq(client.requests[4], { method = "thread/fork", params = { cwd = CWD, sandbox = "workspace-write", approvalPolicy = "on-request", threadId = "old", lastTurnId = "t1" } })
end)

run_test("codex conditions: a start that fails says why, at each step", function()
  local function start(more, fork_at, prepare)
    local got = start_rpc(codex, {}, codex_replies(more), fork_at and "old" or nil, fork_at, prepare)
    return got.err or "ok"
  end
  local function fail(_, cb) cb({ message = "no" }) end
  eq(start({ initialize = fail }), "no")
  eq(start({ ["thread/start"] = fail }), "no")
  eq(start({ ["model/list"] = fail }), "ok", "the list of models is not needed")
  for _, answer in ipairs({ "text", { data = 5 }, {} }) do
    eq(start({ ["model/list"] = function(_, cb) cb(nil, answer) end }), "ok")
  end
  eq(start({ ["thread/read"] = fail }, 10), "no")
  for _, answer in ipairs({ "text", {}, { thread = 5 }, { thread = { turns = 5 } } }) do
    eq(start({ ["thread/read"] = function(_, cb) cb(nil, answer) end }, 10), "cannot copy the session: it had no turn yet")
  end
  -- The process ends while a request is open.
  for _, method in ipairs({ "initialize", "model/list", "thread/read", "thread/start" }) do
    for _, err in ipairs({ false, { message = "broken pipe" } }) do
      local fork_at = method == "thread/read" and 10 or nil
      local client, drv
      local got
      local replies = codex_replies()
      replies[method] = nil
      client = fake_client(replies)
      with_stubs(jsonrpc, { new = function() return client end }, function()
        drv = codex.new({ cwd = CWD, provider_cfg = {} })
        drv:start(fork_at and "old", function(e) got = e and e.message or "ok" end, fork_at)
        client.running = false
        client.open[method](err or nil, nil)
      end)
      eq(got, err and "broken pipe" or "codex stopped", method)
    end
  end
end)

run_test("codex conditions: the models to choose from, the default one, and their efforts", function()
  local function info(cfg, models)
    return start_rpc(codex, cfg, codex_replies({ ["model/list"] = function(_, cb) cb(nil, { data = models }) end })).info
  end
  local models = {
    7, {}, { id = "hidden", hidden = true, isDefault = true }, { model = "a", id = "no", displayName = "A" }, { id = "b", isDefault = true, supportedReasoningEfforts = { "low", { reasoningEffort = "high", description = "H" } } },
    { model = "c", isDefault = true, supportedReasoningEfforts = {} }, { model = "d", supportedReasoningEfforts = 5 }, { model = "e", id = "e2" },
  }
  local got = info({}, models)
  eq(got.models, { currentModelId = "b", availableModels = { { modelId = "a", name = "A" }, { modelId = "b", name = "b" }, { modelId = "c", name = "c" }, { modelId = "d", name = "d" }, { modelId = "e", name = "e" } } })
  eq(info({ model = "" }, models).models.currentModelId, "b")
  eq(info({ model = "c" }, models).models.currentModelId, "c")
  eq(info({}, { { model = "a" }, { model = "b" } }).models.currentModelId, "a")
  eq(info({ model = "x" }, {}).models, { currentModelId = "x", availableModels = {} })
  eq(info({}, {}).models, nil)
  eq(info({ model = "" }, {}).models, { currentModelId = "", availableModels = {} })
  eq(info({ model = "b" }, models).config_options[2].options, { { value = "low", name = "low" }, { value = "high", name = "high", description = "H" } })
  eq(info({ model = "x" }, { { model = "x", id = "y", supportedReasoningEfforts = { "max" } } }).config_options[2].options, { { value = "max", name = "max" } })
  for _, model in ipairs({ "a", "c", "d", "e", "x" }) do
    eq(#info({ model = model }, models).config_options[2].options, 4, "the default efforts for " .. model)
  end

  local drv = rpc_driver(codex)
  drv._raw_models = models
  local choices = drv:model_choices()
  eq(pluck(choices, "value"), { "a", "b", "c", "d", "e" })
  eq(pluck(choices, "name"), { "A", "b", "c", "d", "e" })
  eq(choices[2].efforts, { "low", "high" })
  eq({ choices[2].is_default, choices[1].is_default, choices[4].efforts }, { true, false, {} })
end)

run_test("codex conditions: a CLI that only lists the models is asked in the directory of the provider", function()
  local function list(more, resolved)
    local client, made, got = fake_client(codex_replies(more)), nil, nil
    with_stubs(jsonrpc, { new = function(o)
      made = o
      return client
    end }, function()
      codex.list_model_choices(resolved or { cmd = { "codex" } }, CWD, function(err, choices) got = { err and err.message, choices } end)
    end)
    eq(client.stops, 1)
    return got, made
  end
  local got, made = list({ ["model/list"] = function(_, cb) cb(nil, { data = { { model = "a" } } }) end })
  eq({ pluck(got[2], "value"), made.cwd }, { { "a" }, CWD })
  eq(select(2, list(nil, { cmd = { "codex" }, cwd = "/own" })).cwd, "/own")
  eq(list({ ["model/list"] = function(_, cb) cb(nil, "text") end }), { nil, {} })
  eq(list({ ["model/list"] = function(_, cb) cb({ message = "no" }, { data = {} }) end }), { "no" })
end)

run_test("codex conditions: the skills of a session need a name, and are listed once", function()
  local function skills(res, err, cwd)
    local drv, events, client = rpc_driver(codex, {}, { ["skills/list"] = function(_, cb) cb(err, res) end }, { cwd = cwd })
    drv:_on_notification("skills/changed", {})
    return events[1] and events[1].skills, client.requests[1].params
  end
  local got, params = skills({ data = { 7, { skills = 5 }, { skills = {
    7, { name = "" }, { name = 5 }, { name = "off", enabled = false },
    { name = "a", interface = { displayName = "A", shortDescription = "S" }, shortDescription = "no", description = "no", path = "/a", scope = "user" }, { name = "a", description = "again" },
    { name = "b", interface = 5, shortDescription = "S2", description = "no", path = "", scope = "" }, { name = "c", interface = { displayName = "" }, description = "D", path = 5, scope = 5 },
    { name = "d", interface = { displayName = 5 }, description = "" }, { name = "e", description = 5 },
  } } } }, nil, CWD)
  eq(got, {
    { name = "a", display_name = "A", description = "S", path = "/a", scope = "user", enabled = true }, { name = "b", description = "S2", enabled = true }, { name = "c", description = "D", enabled = true },
    { name = "d", enabled = true }, { name = "e", enabled = true },
  })
  eq(params, { cwds = { CWD }, forceReload = true })
  eq(select(2, skills({ data = {} }, nil, "")).cwds, nil)
  for _, res in ipairs({ "text", {}, { data = 5 } }) do
    eq((skills(res, nil, CWD)), nil)
  end
  eq((skills({ data = {} }, { message = "no" }, CWD)), nil)
  local drv, _, client = rpc_driver(codex)
  client.running = false
  drv:_on_notification("skills/changed", {})
  eq(#client.requests, 0)
end)

run_test("codex conditions: a prompt names the skills that it mentions, each one once", function()
  local drv, _, client = rpc_driver(codex)
  drv._skills = { 7, { name = "a", path = "/a" }, { name = "b.c", path = "/bc" }, { name = "off", path = "/off", enabled = false }, { name = "", path = "/none" }, { name = 5, path = "/n" }, { name = "nopath" }, { name = "empty", path = "" }, { name = "odd", path = 5 } }
  local function names(text)
    drv:send_prompt(text, function() end)
    return pluck(vim.list_slice(client.requests[#client.requests].params.input, 2), "name")
  end
  eq(names("$a and $b.c, then $a."), { "a", "b.c" })
  eq(names("($a) x$b.c \"$b.c\""), { "a", "b.c" })
  eq(names("用$a"), { "a" })
  eq(names("x$a US$b.c $ $off $nopath $empty $odd $unknown"), {})
  eq(names("a"), {})
  for _, none in ipairs({ {}, 5 }) do
    drv._skills = none
    eq(names("$a"), {})
  end
end)

run_test("codex conditions: the list of threads has the name, the first words, or the id, and the latest time", function()
  local function list(res)
    local drv = rpc_driver(codex, {}, { ["thread/list"] = function(_, cb) cb(nil, res) end })
    local got
    drv:list_sessions(CWD, function(_, sessions) got = sessions end)
    return got
  end
  local got = list({ data = {
    7, {}, { id = "a", name = "N", preview = "no", cwd = "/c", recencyAt = 1000000000, updatedAt = 1, createdAt = 1 }, { id = "b", name = "", preview = "one\ntwo", updatedAt = 1000000000, createdAt = 1 },
    { id = "c", preview = "", createdAt = 1000000000 }, { id = "d", updatedAt = "now" },
  } })
  eq(pluck(got, "session_id"), { "a", "b", "c", "d" })
  eq(pluck(got, "title"), { "N", "one two", "c", "d" })
  eq(pluck(got, "cwd"), { "/c", CWD, CWD, CWD })
  local time = os.date("%Y-%m-%d %H:%M", 1000000000)
  eq(pluck(got, "updated_at"), { time, time, time, false })
  eq({ list("text"), list({}) }, { {}, {} })

  local function cold(resolved)
    local made
    with_stubs(jsonrpc, { new = function(o)
      made = o
      return fake_client(codex_replies({ ["thread/list"] = function(_, cb) cb(nil, {}) end }))
    end }, function() codex.list_sessions(resolved, CWD, function() end) end)
    return made.cmd
  end
  eq(cold({ cmd = { "given" }, provider_cfg = { cmd = { "no" } } }), { "given" })
  eq(cold({ cmd = {}, provider_cfg = { cmd = { "mine" } } }), { "mine" })
  eq(cold({ args = { "x" } }), { "codex", "app-server", "--stdio", "x" })
end)

-- codex: what the CLI reports ------------------------------------------------------------------------------------------

run_test("codex conditions: a notification counts only with its parts, and for this thread", function()
  local drv, events = rpc_driver(codex)
  local function send(method, params)
    drv:_on_notification(method, params)
    return take(events)
  end
  eq(pluck(send("item/agentMessage/delta", { delta = "a", itemId = "i", threadId = "s1" }), "text"), { "a" })
  eq(pluck(send("item/agentMessage/delta", { delta = "a" }), "text"), { "a" })
  for _, method in ipairs({ "item/reasoning/summaryTextDelta", "item/reasoning/textDelta" }) do
    eq(send(method, { delta = "a" }), { { type = "thought_delta", text = "a" } })
  end
  for _, method in ipairs({ "item/commandExecution/outputDelta", "item/fileChange/outputDelta" }) do
    eq(send(method, { delta = "a", itemId = "i" }), { { type = "tool_call", id = "i", append_output = "a" } })
  end
  eq(send("item/mcpToolCall/progress", { itemId = "i", message = 5 }), { { type = "tool_call", id = "i", append_output = "5\n" } })
  eq(send("turn/diff/updated", { diff = "d", turnId = "t" })[1].id, "turn_diff_t")
  eq(send("turn/diff/updated", { diff = "d" })[1].id, "turn_diff_current")
  eq(send("thread/name/updated", { threadName = "N" }), { { type = "session", title = "N" } })
  eq(send("thread/started", { thread = { name = "N" } }), { { type = "session", session_id = "s1", title = "N" } })
  eq(send("turn/plan/updated", { plan = { 7, {}, { step = "a", status = "inProgress" }, { step = "b" }, { step = "c", status = "completed" } } }),
    { { type = "plan", entries = { { content = "a", status = "in_progress" }, { content = "b", status = "pending" }, { content = "c", status = "completed" } } } })
  for _, case in ipairs({
    { "item/agentMessage/delta", { delta = "" } }, { "item/agentMessage/delta", { delta = 5 } }, { "item/reasoning/textDelta", { delta = "" } }, { "item/reasoning/textDelta", { delta = 5 } },
    { "item/commandExecution/outputDelta", { delta = "a" } }, { "item/commandExecution/outputDelta", { itemId = "i", delta = 5 } }, { "item/mcpToolCall/progress", { itemId = "i" } }, { "item/mcpToolCall/progress", { message = "m" } },
    { "turn/diff/updated", { diff = "" } }, { "turn/diff/updated", { diff = 5 } }, { "thread/name/updated", {} }, { "thread/started", { thread = 5 } }, { "item/started", { item = 5 } }, { "item/completed", {} },
    { "turn/plan/updated", { plan = 5 } }, { "thread/tokenUsage/updated", { tokenUsage = 5 } }, { "error", { error = "x" } }, { "turn/completed", { turn = 5 } }, { "item/agentMessage/delta", { delta = "a", threadId = "other" } },
    { "other", { threadName = "N", delta = "a", itemId = "i", message = "m", diff = "d", thread = {}, item = { type = "commandExecution", id = "i" }, plan = {}, tokenUsage = {}, error = {}, turn = {} } },
  }) do
    eq(send(case[1], case[2]), {}, case[1])
  end
  drv._thread_id = nil
  eq(#send("item/agentMessage/delta", { delta = "a", threadId = "any" }), 1, "the thread is not known yet")
end)

run_test("codex conditions: each kind of item is a tool call with what it has", function()
  local drv, events = rpc_driver(codex)
  local function item(fields, event)
    drv:_on_notification("item/" .. (event or "completed"), { item = vim.tbl_extend("force", { id = "i" }, fields) })
    return take(events)[1]
  end
  for status, want in pairs({ completed = "completed", failed = "failed", declined = "failed", inProgress = "in_progress", in_progress = "in_progress", running = "in_progress", other = "pending" }) do
    eq(item({ type = "commandExecution", status = status }).status, want, status)
  end
  local call = item({ type = "commandExecution", command = "ls", cwd = "/c", exitCode = 2, aggregatedOutput = "out" })
  eq({ call.title, call.raw_input, call.raw_output, call.exit_code }, { "ls", { command = "ls", cwd = "/c" }, "out", 2 })
  call = item({ type = "commandExecution", exitCode = "2" })
  eq({ call.title, call.exit_code }, { "command" })
  for _, kind in ipairs({ "commandExecution", "fileChange", "mcpToolCall", "webSearch", "collabAgentToolCall", "subAgent", "imageGeneration", "imageView" }) do
    eq({ item({ type = kind, parentItemId = "p", parent_id = "q" }).parent_id, item({ type = kind, parent_id = "q" }).parent_id }, { "p", "q" }, kind)
  end
  eq({ item({ type = "mcpToolCall", server = "s", tool = "t", result = "r", error = "e" }).title, item({ type = "mcpToolCall" }).title }, { "s.t", "mcp.tool" })
  eq({ item({ type = "mcpToolCall", result = "r", error = "e" }).raw_output, item({ type = "mcpToolCall", error = "e" }).raw_output }, { "r", "e" })
  eq({ item({ type = "webSearch", query = "q" }).title, item({ type = "webSearch" }).title }, { "web_search: q", "web_search: " })
  eq({ item({ type = "webSearch" }).status, item({ type = "webSearch" }, "started").status }, { "completed", "in_progress" })
  local long = string.rep("x", 55)
  eq(item({ type = "subAgent", tool = "spawn", name = "no", prompt = "one\ntwo" }).title, "agent spawn: one two")
  eq(item({ type = "subAgent", name = "helper", prompt = long }).title, "agent helper: " .. long:sub(1, 50) .. "...")
  eq({ item({ type = "subAgent", prompt = "" }).title, item({ type = "subAgent", prompt = 5 }).title }, { "agent collab", "agent collab" })
  eq({ item({ type = "subAgent", agentsStates = "s", result = "r" }).raw_output, item({ type = "subAgent", result = "r" }).raw_output }, { "s", "r" })
  eq({ item({ type = "imageView", path = CWD .. "/a.png" }).title, item({ type = "imageView" }).title }, { "image_view a.png", "image_view " })
  eq({ item({ type = "imageGeneration", prompt = "cat", path = "/p" }).title, item({ type = "imageGeneration" }).title }, { "image_generation: cat", "image_generation: " })
  eq({ item({ type = "imageGeneration", prompt = "cat", path = "/p" }).raw_input, item({ type = "imageView", path = "/p" }).raw_input }, { "cat", "/p" })
end)

run_test("codex conditions: changed files are a diff, or the whole content of a new or deleted one", function()
  local drv, events = rpc_driver(codex)
  local function change(...)
    drv:_on_notification("item/completed", { item = { type = "fileChange", id = "i", changes = { ... } } })
    local event = take(events)[1]
    return event.content, event.locations
  end
  local content, locations = change(7, { path = CWD .. "/a", kind = { type = "add" }, diff = "new" }, { path = "/b", kind = "delete", diff = "old" }, { path = "/c", kind = "update", diff = "@@ x" })
  eq(content, {
    { type = "diff", path = "a", file = CWD .. "/a", whole = true, deleted = false, oldText = "", newText = "new" },
    { type = "diff", path = "/b", file = "/b", whole = true, deleted = true, oldText = "old", newText = "" }, { type = "diff", path = "/c", file = "/c", diff = "@@ x" },
  })
  eq(locations, { { path = "a" }, { path = "/b" }, { path = "/c" } })
  for _, diff in ipairs({ "@@ -1 +1 @@", "--- a", "diff --git" }) do
    eq(change({ path = "/a", kind = "add", diff = diff })[1].diff, diff)
  end
  eq(change({ path = "/a", kind = "update", diff = "text" })[1], { type = "diff", path = "/a", file = "/a", diff = "text" })
  eq({ change({ kind = "add" }) }, { { { type = "diff", path = "file", whole = true, deleted = false, oldText = "", newText = "" } } })
  eq({ select(2, change({ path = "", diff = "x" })), select(2, change({ path = 5, diff = "x" })) }, {})
end)

run_test("codex conditions: a text is shown once, when it is streamed or when it is complete", function()
  local drv, events = rpc_driver(codex)
  local function item(event, fields)
    drv:_on_notification("item/" .. event, { item = fields })
    return pluck(take(events), "text")
  end
  eq(item("started", { type = "agentMessage", id = "a", text = "x" }), {})
  eq(item("completed", { type = "agentMessage", id = "a", text = "x" }), { "x" })
  eq({ item("completed", { type = "agentMessage", id = "a", text = "" }), item("completed", { type = "agentMessage", id = "a", text = 5 }) }, { {}, {} })
  eq(item("started", { type = "reasoning", id = "r", summary = "x" }), {})
  eq(item("completed", { type = "reasoning", id = "r", summary = { 7, "a", { text = 5 }, { text = "b" } }, content = "no" }), { "a\nb" })
  eq(item("completed", { type = "reasoning", id = "r", content = "c" }), { "c" })
  drv:_on_notification("item/reasoning/textDelta", { itemId = "r", delta = "c" })
  take(events)
  eq(item("completed", { type = "reasoning", id = "r", content = "c" }), {})
  eq(item("started", { type = "plan", text = "p" }), {})
  eq(item("completed", { type = "plan", text = "p" }), { "p" })
  eq({ item("completed", { type = "plan", text = "" }), item("completed", { type = "plan", text = 5 }), item("completed", { type = "other", text = "p" }) }, { {}, {}, {} })
  eq({ item("started", { type = "contextCompaction" }), item("completed", { type = "contextCompaction" }) }, { {}, { "Context compacted" } })
end)

run_test("codex conditions: the usage of a turn is what the thread has used since the last one", function()
  local drv, events = rpc_driver(codex)
  local function usage(last, total, size)
    drv:_on_notification("thread/tokenUsage/updated", { tokenUsage = { last = last, total = total, modelContextWindow = size } })
    return take(events)[1]
  end
  local function tokens(input, cached, output, all) return { inputTokens = input, cachedInputTokens = cached, outputTokens = output, totalTokens = all } end
  eq(usage(tokens(1, 1, 1, 3), tokens(10, 5, 2, 12), 100), { type = "usage", used = 3, size = 100 }, "no turn runs")
  drv:send_prompt("hi", function() end)
  eq(usage(tokens(4, 1, 1, 5), tokens(14, 6, 3, 17)).turn, { input = 4, cached = 1, output = 1 })
  eq(usage(5, tokens(15, 6, 3, 18)), { type = "usage", used = 18, turn = { input = 1, cached = 0, output = 0 } })
  eq(usage(tokens(1, 1, 1, 3), 5), { type = "usage", used = 3 })
  eq(usage(5, 5), { type = "usage" })
  eq(usage(tokens(1, 0, 0, 1), tokens(18, 6, 3, 21)).turn, { input = 3, cached = 0, output = 0 }, "the former total is kept")
  drv._usage_total = nil
  eq(usage(tokens(4, 1, 1, 5), tokens(14, 6, 3, 17)).turn, { input = 4, cached = 1, output = 1 }, "the first report has a request of the turn in it")
  drv._usage_total = nil
  eq(usage({}, {}).turn, { input = 0, cached = 0, output = 0 })
end)

-- codex: turns ---------------------------------------------------------------------------------------------------------

local function codex_turn(start)
  local ends = {}
  local drv, events, client = rpc_driver(codex, {}, { ["turn/start"] = function(_, cb) if start then start(cb) else cb(nil, { turn = { id = "t1" } }) end end })
  drv:send_prompt("hi", function(err, res) ends[#ends + 1] = err and { err.message } or res.stop_reason end)
  return drv, ends, client, events
end

run_test("codex conditions: how a turn ends, and why it failed", function()
  local function finish(turn, before)
    local drv, ends = codex_turn()
    for _, params in ipairs(before or {}) do drv:_on_notification("error", params) end
    drv:_on_notification("turn/completed", { turn = turn })
    return ends[1]
  end
  eq(finish({ id = "t1", status = "completed" }), "end_turn")
  eq(finish({ status = "completed" }), "end_turn", "without an id it is the one that runs")
  eq(finish({ id = "other", status = "completed" }), nil)
  eq(finish({ status = "interrupted" }), "cancelled")
  eq(finish({ status = "failed", error = { message = "why" } }, { { error = { message = "before" } } }), { "why" })
  eq(finish({ status = "failed", error = {} }, { { error = { message = "before" } } }), { "before" })
  eq(finish({ status = "failed", error = "x" }, { { error = {} } }), { "codex error" })
  eq(finish({ status = "failed" }), { "Turn failed" })
  eq(finish({ status = "failed" }, { { willRetry = true, error = { message = "again" } } }), { "Turn failed" })
  local running, still = codex_turn()
  running:_on_notification("turn/started", { turn = { id = "t1", status = "inProgress" } })
  running:_on_notification("other", { error = { message = "elsewhere" } })
  eq(still, {})
  running:_on_notification("turn/completed", { turn = { status = "failed" } })
  eq(still, { { "Turn failed" } })
  for _, answer in ipairs({ {}, { turn = 5 }, { turn = {} }, "text" }) do
    local drv, ends = codex_turn(function(cb) cb(nil, answer) end)
    drv:_on_notification("turn/completed", { turn = { id = "any", status = "completed" } })
    eq(ends, { "end_turn" }, "the id of the turn is not known")
  end
end)

run_test("codex conditions: a prompt, a message and a cancel need a thread and a CLI", function()
  for _, what in ipairs({ "_rpc", "_thread_id" }) do
    local drv = rpc_driver(codex)
    drv[what] = nil
    local got
    drv:send_prompt("hi", function(err) got = err.message end)
    eq(got, "codex thread is not ready")
    drv._active_turn_cb = function() error("must not end") end
    eq(drv:can_steer(), false)
    drv:cancel()
    eq(drv._cancelling, false)
  end
  local drv, _, client = codex_turn()
  eq(drv:can_steer(), true)
  client.running = false
  eq(drv:can_steer(), false)
  drv, _, client = rpc_driver(codex)
  eq(drv:can_steer(), false)
  drv:cancel()
  eq(#client.requests, 0)
end)

run_test("codex conditions: the effort is set by either of its names", function()
  local drv, events = rpc_driver(codex)
  for id, effort in pairs({ thought_level = "low", effort = "high" }) do
    drv:set_config_option(id, effort)
    eq({ drv._effort, take(events)[1].config_options[2].currentValue }, { effort, effort })
  end
end)

run_test("codex conditions: refused messages get a turn of their own, but not after a cancel", function()
  local function turn(err, prepare)
    local drv, ends, client, events = codex_turn()
    drv:steer("more", "m1")
    if prepare then prepare(drv) end
    client.open["turn/steer"](err)
    drv:_on_notification("turn/completed", { turn = { id = "t1", status = "completed" } })
    return ends, #vim.tbl_filter(function(method) return method == "turn/start" end, client:methods()), pluck(events, "type")
  end
  eq({ turn({ message = "no" }) }, { {}, 2, { "steer_applied" } })
  eq({ turn(nil) }, { { "end_turn" }, 1, {} })
  eq({ turn({ message = "no" }, function(drv) drv:cancel() end) }, { { "cancelled" }, 1, {} })
end)

-- codex: requests ------------------------------------------------------------------------------------------------------

local function codex_ask(method, params, cfg)
  local drv, events = rpc_driver(codex, cfg)
  local replies = {}
  drv:_on_server_request(method, params, function(result) replies[#replies + 1] = result end)
  return events[1], function(option)
    events[1].respond(option)
    return replies[#replies]
  end, replies
end

run_test("codex conditions: a request for a command or a change says what it is about, and offers its rules", function()
  local COMMAND, CHANGE = "item/commandExecution/requestApproval", "item/fileChange/requestApproval"
  local event, answer = codex_ask(COMMAND, {
    itemId = "i", command = "rm a", cwd = "/c", reason = "R", proposedExecpolicyAmendment = { "rm", 5 },
    proposedNetworkPolicyAmendments = { 7, { action = "deny", host = "no" }, { action = "allow", host = "" }, { action = "allow", host = 5 }, { action = "allow", host = "a.org" } },
  })
  eq(event.tool_call, { toolCallId = "i", title = "Command: rm a", rawInput = { command = "rm a", cwd = "/c", reason = "R" } })
  eq(pluck(event.options, "name"), { "Allow once", "Always allow: rm 5", "Always allow host: a.org", "Allow for session", "Decline", "Cancel turn" })
  eq(answer(event.options[2]), { decision = { acceptWithExecpolicyAmendment = { execpolicy_amendment = { "rm", 5 } } } })
  eq(answer(event.options[3]), { decision = { applyNetworkPolicyAmendment = { network_policy_amendment = { action = "allow", host = "a.org" } } } })
  eq({ answer(event.options[1]), answer({}), answer(nil) }, { { decision = "accept" }, { decision = "decline" }, { decision = "decline" } })
  eq(codex_ask(COMMAND, { itemId = "i", proposedExecpolicyAmendment = {} }).tool_call.title, "Command: i")
  for _, none in ipairs({ {}, 5 }) do
    eq(#codex_ask(COMMAND, { itemId = "i", proposedExecpolicyAmendment = none, proposedNetworkPolicyAmendments = none }).options, 4)
  end
  local change = { itemId = "i", reason = "R", proposedExecpolicyAmendment = { "rm" }, proposedNetworkPolicyAmendments = { { action = "allow", host = "a.org" } } }
  event = codex_ask(CHANGE, change)
  eq({ event.tool_call.title, event.tool_call.rawInput, #event.options }, { "File change: R", change, 4 })
  eq(codex_ask(CHANGE, { itemId = "i" }).tool_call.title, "File change: i")
end)

run_test("codex conditions: other requests name their reason, and a missing answer declines", function()
  local function title(...) return codex_ask(...).tool_call.title end
  local PERMISSIONS, ELICIT = "item/permissions/requestApproval", "mcpServer/elicitation/request"
  eq({ title(PERMISSIONS, { reason = "R", cwd = "/c" }), title(PERMISSIONS, { cwd = "/c" }), title(PERMISSIONS, {}) }, { "Additional permissions: R", "Additional permissions: /c", "Additional permissions: " })
  local event, answer = codex_ask(PERMISSIONS, {})
  eq(answer(event.options[1]), { permissions = vim.empty_dict(), scope = "turn" })
  eq({ title(ELICIT, { serverName = "s", message = "M" }), title(ELICIT, {}) }, { "MCP elicitation (s): M", "MCP elicitation (mcp): " })
  eq({ codex_ask(ELICIT, { requestId = "r", serverName = "s" }).tool_call.toolCallId, codex_ask(ELICIT, { serverName = "s" }).tool_call.toolCallId }, { "r", "s" })
end)

run_test("codex conditions: the questions of a request take what each field has", function()
  local event, answer = codex_ask("item/tool/requestUserInput", { questions = {
    7, { id = "i", question = "Q", header = "H", isOther = true, options = { 7, "plain", { label = "L", value = "no", description = "D" }, { value = "V", description = 5 }, {} } }, { header = "Head" }, { header = 5, options = "x" }, {},
  } })
  local q = event.questions
  eq({ event.title, pluck(q, "id") }, { "Q", { "i", "q3", "q4", "q5" } })
  eq(pluck(q, "question"), { "Q", "Head", "5", "Input requested" })
  eq(pluck(q, "header"), { "H", "Head", false, false })
  for _, key in ipairs({ "label", "value" }) do
    eq(pluck(q[1].options, key), { "plain", "L", "V", "" })
  end
  eq(pluck(q[1].options, "description"), { false, "D", false, false })
  eq(answer({ answers = { i = { "a", 1 }, q3 = true } }), { answers = { i = { answers = { "a", "1" } }, q3 = { answers = { "true" } } } })
  eq({ answer({ answers = 5 }), answer(nil) }, { { answers = vim.empty_dict() }, { answers = vim.empty_dict() } })
  eq(codex_ask("item/tool/requestUserInput", { questions = {} }).title, "User input requested")
  for _, case in ipairs({ { "item/tool/requestUserInput", { questions = "x" } }, { "other", { questions = {} } } }) do
    eq(codex_ask(case[1], case[2]), nil)
  end
end)

-- Providers ------------------------------------------------------------------------------------------------------------

run_test("provider conditions: an empty command is none, and only agy takes its own flags", function()
  with_stubs(vim.fn, { executable = function(bin) return bin == "gone" and 0 or 1 end }, function()
    eq(providers.resolve("agy", { cmd = {}, agent = "dev", args = { 5 } }).cmd, { "agy", "acp", "--stdio", "5", "--agent", "dev" })
    eq(providers.resolve("agy", { agent = 5, add_dirs = { "", 5, "/d" } }).cmd, { "agy", "acp", "--stdio", "--add-dir", "/d" })
    eq(providers.resolve("agy", { cmd = { "mine" }, agent = "dev" }).cmd, { "mine" })
    for name, hint in pairs({ agy = "agy login", claude = "ANTHROPIC_API_KEY", codex = "codex login" }) do
      has(providers.resolve(name, {}).auth_hint, hint)
      eq(providers.resolve(name, { auth_hint = "own" }).auth_hint, "own")
    end
    eq(providers.resolve("mine", { adapter = "codex" }).adapter, "codex")
    has(select(2, providers.resolve("mine", {})), "unknown CLI adapter nil")
    has(select(2, providers.resolve("agy", { adapter = "other" })), 'unknown CLI adapter "other"')
    has(select(2, providers.resolve("agy", { cmd = { "gone" } })), "'gone' not found")
  end)
end)

run_test("provider conditions: the health of a provider is that of its command", function()
  local said = {}
  with_stubs(vim.health, { ok = function(text) said[#said + 1] = "ok " .. text end, warn = function(text) said[#said + 1] = "warn " .. text end }, function()
    with_stubs(vim.fn, { executable = function(bin) return bin == "gone" and 0 or 1 end, exepath = function(bin) return "/bin/" .. bin end }, function()
      providers.check_health("agy", {})
      providers.check_health("mine", { adapter = "codex", cmd = { "own" } })
      providers.check_health("claude", { cmd = { "gone" } })
      providers.check_health("claude", { cmd = {} })
      providers.check_health("mine", {})
      providers.check_health("agy", nil)
    end)
  end)
  eq(said, {
    "ok provider 'agy': 'agy' found (/bin/agy)", "ok provider 'mine': 'own' found (/bin/own)", "warn provider 'claude': 'gone' not found in PATH", "ok provider 'claude': 'claude' found (/bin/claude)",
    "warn provider 'mine': unknown CLI adapter nil", "warn provider 'agy': unknown CLI adapter nil",
  })
end)
