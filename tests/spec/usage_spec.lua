---Tokens, time, and cost: what the drivers make of the numbers of each CLI, and where they are shown.
local t = require("helpers")

local assert_true = t.assert_true
local run_test = t.run_test
local with_group = t.with_group

local util = require("huddle.util")

---@return table driver, table[] events
local function driver(name)
  local events = {}
  local d = require("huddle.drivers." .. name).new({ cwd = "/tmp", provider_cfg = {}, on_event = function(e)
    if e.type == "usage" then
      events[#events + 1] = e
    end
  end })
  return d, events
end

local function same(got, want, what)
  assert_true(vim.deep_equal(got, want), what .. ": " .. vim.inspect(got))
end

run_test("usage: codex counts a turn from the totals of the thread, and the context from the last request", function()
  local d, events = driver("codex")
  local function update(total, last)
    local function counts(list)
      return { inputTokens = list[1], cachedInputTokens = list[2], outputTokens = list[3], totalTokens = list[1] + list[3] }
    end
    d:_on_notification("thread/tokenUsage/updated", { tokenUsage = { total = counts(total), last = counts(last), modelContextWindow = 1000 } })
    return events[#events]
  end
  -- After a resume, the CLI repeats the numbers of the last turn.
  same(update({ 500, 100, 50 }, { 90, 80, 5 }).turn, nil, "no turn")
  d._active_turn_cb = function() end
  local e = update({ 600, 180, 60 }, { 100, 80, 10 })
  same(e.turn, { input = 100, cached = 80, output = 10 }, "first request")
  assert_true(e.used == 110 and e.size == 1000, "context")
  same(update({ 720, 280, 75 }, { 120, 100, 15 }).turn, { input = 120, cached = 100, output = 15 }, "second request")
  same(update({ 720, 280, 75 }, { 120, 100, 15 }).turn, { input = 0, cached = 0, output = 0 }, "repeated")

  -- Without numbers from before, those of the first request tell where the turn began.
  d, events = driver("codex")
  d._active_turn_cb = function() end
  same(update({ 600, 180, 60 }, { 100, 80, 10 }).turn, { input = 100, cached = 80, output = 10 }, "nothing before")
end)

run_test("usage: claude has the cost of each turn, also after a resume and a cancel", function()
  local d, events = driver("claude")
  local function line(msg)
    d:_on_line(vim.json.encode(msg))
    return events[#events]
  end
  local function request(input, output, parent)
    return line({ type = "stream_event", parent_tool_use_id = parent, event = { type = "message_delta", usage = { input_tokens = 2, cache_read_input_tokens = input - 2, cache_creation_input_tokens = 0, output_tokens = output } } })
  end
  line({ type = "stream_event", event = { type = "message_start", message = { model = "big" } } })
  assert_true(request(100, 10).used == 110, "context")
  request(5000, 10, "subagent")
  assert_true(events[#events].used == 110, "not that of a subagent")
  request(130, 20)
  local function model(cost, input, cached, output, window)
    return { costUSD = cost, inputTokens = input, cacheReadInputTokens = cached, cacheCreationInputTokens = 0, outputTokens = output, contextWindow = window }
  end
  local e = line({
    type = "result",
    subtype = "error_during_execution",
    usage = { input_tokens = 0, output_tokens = 0 }, -- as after a cancel
    total_cost_usd = 9,
    modelUsage = { small = model(1, 1, 1, 1, 200), big = model(8, 1, 1, 1, 1000) },
    model_usage_since_last_result = { small = model(0.25, 5, 0, 5), big = model(0.5, 4, 226, 30) },
  })
  same(e.turn, { input = 235, cached = 226, output = 35, cost = 0.75 }, "turn")
  assert_true(e.used == nil and e.size == 1000 and e.cost == 9, vim.inspect(e))

  -- An older CLI tells only the total, which has the cost of earlier runs of the session.
  d, events = driver("claude")
  local old = { type = "result", subtype = "success", usage = { input_tokens = 10, output_tokens = 5 }, total_cost_usd = 3 }
  assert_true(line(old).turn.cost == nil, "not known after a resume")
  old.total_cost_usd = 3.5
  assert_true(line(old).turn.cost == 0.5 and events[#events].used == 15, "known from then on")
end)

run_test("usage: sums say when a part has no cost", function()
  local a, b = { input = 1000, cached = 900, output = 10, cost = 0.5, secs = 50 }, { input = 500, cached = 0, output = 10, secs = 20 }
  assert_true(util.usage_label(a) == "↑100 ⟳900 ↓10 · $0.50", util.usage_label(a))
  local sum = util.add_usage(a, b)
  assert_true(util.usage_label(sum, true) == "1m 10s · ↑600 (+900 cached) ↓20 · $0.50+", util.usage_label(sum, true))
  assert_true(util.usage_label(util.add_usage(sum, a)) == "↑700 ⟳1.8k ↓30 · $1.00+", "stays partial")
  assert_true(util.usage_label(nil) == "" and util.usage_label(b) == "↑500 ↓10", "without a cost")
  assert_true(util.to_usage("x") == nil and util.to_usage({ input = "a" }).input == 0, "from a file")
end)

run_test("usage: a channel shows it for answers and agents, and keeps it", function()
  with_group(function(h)
    h.show_answers()
    local function spend(name, usage)
      h.g.members[name]:_on_event({ type = "usage", used = 1, turn = usage })
    end
    h.say("/add mock_claude:a,mock_codex:b hi")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    spend("a", { input = 1000, cached = 0, output = 100, cost = 0.25 })
    spend("a", { input = 1000, cached = 1000, output = 100, cost = 0.25 })
    h.done("a", "A")
    spend("b", { input = 3000, cached = 0, output = 1 })
    h.done("b", "B")
    -- A turn without an answer counts too.
    h.go_on("@a again")
    h.wait_prompt("a", 2)
    spend("a", { input = 500, cached = 0, output = 0, cost = 0.5 })
    h.g.members.a.session_id = "s" -- a CLI has one by then
    h.finish.a({ message = "boom" }, nil)
    vim.wait(50)

    local function check(when)
      assert_true(util.usage_label(h.g:spent("a")) == "↑1.5k ⟳1.0k ↓200 · $1.00", when .. vim.inspect(h.g:spent("a")))
      assert_true(util.usage_label(h.g:spent()) == "↑4.5k ⟳1.0k ↓201 · $1.00+", when .. vim.inspect(h.g:spent()))
      h.text()
      local meta = {}
      -- Below the text of the answer.
      for _, d in ipairs(select(5, require("huddle.render").build_transcript(h.g))) do
        for _, line in ipairs(d.virt_lines or {}) do
          for _, chunk in ipairs(line) do
            meta[#meta + 1] = chunk[1]
          end
        end
      end
      assert_true(table.concat(meta):find("↑1.0k ⟳1.0k ↓200 · $0.50", 1, true) ~= nil, when .. table.concat(meta))
      local lines = require("huddle.tasks").build(h.g:task_list())
      local text = table.concat(lines, "\n")
      assert_true(text:find("↑1.5k (+1.0k cached) ↓200 · $1.00", 1, true) ~= nil, when .. text)
    end
    check("live ")
    require("huddle.tasks").open(h.v)
    local title = vim.api.nvim_win_get_config(h.v._tasks_panel.win).title
    assert_true(vim.inspect(title):find("$1.00+", 1, true) ~= nil, vim.inspect(title))
    h.v._tasks_panel.close()
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.open()
    check("after a restart ")

    assert_true(h.g:fork("copy"), "fork")
    local copy = require("huddle").open_channel({ cwd = h.cwd, channel = "copy" })
    table.insert(h.views, copy)
    assert_true(copy.session:spent() == nil, "a fork starts at zero")
    h.g:remove_named("a")
    assert_true(h.g:spent("a") == nil and h.g:spent().cost == 1, "what a removed agent has used stays in the total")
  end)
end)

run_test("usage: an agent has the sum of all its sessions, also after a restart", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    for i = 1, 2 do
      if i == 2 then
        h.say("@a two")
      end
      h.wait_prompt("a", i)
      h.member("a"):_on_event({ type = "usage", used = 1, turn = { input = 1000, cached = 0, output = 100, cost = 0.25 } })
      h.done("a", "A" .. i)
    end
    assert_true(vim.tbl_count(h.g.members) == 2, "two sessions")
    for _, when in ipairs({ "live ", "after a restart " }) do
      assert_true(util.usage_label(h.g:spent("a")) == "↑2.0k ↓200 · $0.50", when .. vim.inspect(h.g:spent("a")))
      if when == "live " then
        vim.api.nvim_buf_delete(h.v.buf, { force = true })
        vim.wait(30)
        h.open()
      end
    end
  end)
end)
