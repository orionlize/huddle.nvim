---Setup and helpers shared by the specs.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

-- The tests must not read or change what the user has saved, such as the last model of a provider.
vim.env.XDG_STATE_HOME = vim.fn.tempname()

local bc = require("huddle")
local state = require("huddle.state")

local mock_cli = root .. "/tests/mock_cli_servers.py"
local log_file = vim.fn.tempname() .. ".log"

local passed = 0
local failed = 0
local skipped = 0
local SKIP = {}

-- Use "return t.skip(reason)" only for an explicit prerequisite.
local function skip(reason)
  assert(type(reason) == "string" and reason:match("%S"), "missing skip reason")
  return SKIP, reason
end

local function assert_true(cond, msg)
  if not cond then
    error("ASSERTION FAILED: " .. tostring(msg or "expected a truthy value"), 2)
  end
end

local function wait_for(pred, timeout_ms, desc)
  local ok = vim.wait(timeout_ms or 5000, pred, 20)
  if not ok then
    error("TIMEOUT waiting for: " .. (desc or "condition"), 2)
  end
end

local function buf_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

-- `TEST_SHARD=2/4` runs every fourth test, starting with the second, to run parts at the same time.
local shard, shards = (vim.env.TEST_SHARD or "1/1"):match("^(%d+)/(%d+)$")
shard, shards = tonumber(shard), tonumber(shards)
assert(shard and shards and shard >= 1 and shard <= shards, "Invalid TEST_SHARD: expected 1 <= index <= count")
local test_count = 0

-- Scheduled callback errors escape pcall. Inspect Neovim's typed message history
-- only after the test so normal notifications and editor errors still reach stderr.
local ns = vim.api.nvim_create_namespace("huddle_test_errors")
local function callback_errors()
  -- A queue marker covers already scheduled work. Tests must still wait_for
  -- completion of their own timers, jobs and chained callbacks.
  local drained = false
  vim.schedule(function() drained = true end)
  wait_for(function() return drained end, 5000, "scheduled callbacks")
  local errors = {}
  vim.ui_attach(ns, { ext_messages = true, set_cmdheight = false }, function(event, entries)
    if event == "msg_history_show" then
      for _, entry in ipairs(entries) do
        if entry[1] == "lua_error" then
          for _, chunk in ipairs(entry[2]) do
            errors[#errors + 1] = chunk[2]
          end
        end
      end
    end
  end)
  vim.cmd("messages")
  vim.ui_detach(ns)
  if #errors > 0 then
    vim.cmd("messages clear")
    return table.concat(errors, "\n")
  end
end

local function run_test(name, fn)
  test_count = test_count + 1
  if (test_count - 1) % shards ~= shard - 1 then
    return
  end
  local ok, err, detail = pcall(fn)
  -- No return value means success. Preserve an explicit false, reason.
  if ok and err == false then
    ok, err = false, detail or "test returned false"
  end
  local async = callback_errors()
  if async then
    err = ok and async or tostring(err) .. "\n" .. async
    ok = false
  end
  if ok and err == SKIP then
    skipped = skipped + 1
    print("SKIP: " .. name .. " (" .. detail .. ")")
  elseif ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    print("FAIL: " .. name .. "\n  " .. tostring(err))
  end
end

---@return integer passed, integer failed, integer skipped
local function summary()
  return passed, failed, skipped
end

-- Work queued outside a test must still affect the runner's exit code.
local function finish()
  local err = callback_errors()
  if err then
    failed = failed + 1
    print("FAIL: unclaimed callback error\n  " .. err)
  end
  return summary()
end

bc.setup({
  default_provider = "mock_codex",
  log_file = log_file,
  render_throttle_ms = 10,
  delegate = { providers = { "mock_agy", "mock_claude", "mock_codex" } },
  providers = {
    mock_agy = {
      adapter = "agy",
      cmd = { "python3", "-u", mock_cli, "agy" },
    },
    mock_claude = {
      adapter = "claude",
      cmd = { "python3", "-u", mock_cli, "claude" },
    },
    mock_codex = {
      adapter = "codex",
      cmd = { "python3", "-u", mock_cli, "codex" },
    },
  },
})

---Run fn with a channel whose providers are driven by the test.
local function with_group(fn)
  local group = require("huddle.group")
  local tmp = vim.fn.tempname()
  local cwd = tmp .. "/project"
  vim.fn.mkdir(cwd, "p")
  local orig_stdpath, orig_notify = vim.fn.stdpath, vim.notify
  vim.fn.stdpath = function(what)
    return what == "state" and tmp .. "/state" or orig_stdpath(what)
  end
  state._reset_cache() -- it is of another state directory
  local h = { cwd = cwd, group = group, views = {}, prompts = {}, finish = {}, members = {}, prompts_by_key = {}, finish_by_key = {}, notes = {} }
  vim.notify = function(m) table.insert(h.notes, m) end
  function h.open()
    h.v = bc.open_channel({ cwd = cwd })
    h.g = h.v.session
    table.insert(h.views, h.v)
    -- Some CLIs are ready at once, so capture prompts from the moment a member exists.
    h.g._new_member = function(self, key, provider)
      local m, e = group._Group._new_member(self, key, provider)
      if not m then
        return nil, e
      end
      local label = m.group_name
      h.members[label] = m
      m.driver.send_prompt = function(_, p, cb)
        h.prompts[label] = h.prompts[label] or {}
        table.insert(h.prompts[label], p)
        h.finish[label], h.members[label] = cb, m
        h.prompts_by_key[key] = h.prompts_by_key[key] or {}
        table.insert(h.prompts_by_key[key], p)
        h.finish_by_key[key] = cb
      end
      return m, e
    end
  end
  function h.member(name)
    -- The one that got a prompt last: each task has a session of its own.
    return h.members[name] or h.g.members[name]
  end
  function h.running(name)
    if h.g._running[name] then
      return h.g._running[name]
    end
    for _, task in pairs(h.g._running) do
      if task.name == name then
        return task
      end
    end
  end
  function h.say(text)
    h.v:clear_prompt()
    h.v:append_prompt_text(text)
    h.v:submit()
  end
  -- As a reply does: the first agent goes on in the session of its last task, instead of a new one.
  function h.go_on(text)
    local name = h.group.parse_mentions(text, h.g:topic_names())[1]
    h.v:clear_prompt()
    local ok, err = h.g:send_prompt(text, h.g:last_thread(name))
    if not ok then vim.notify("huddle: " .. err) end
    return ok, err
  end
  function h.wait_prompt(name, n)
    wait_for(function() return h.prompts[name] and #h.prompts[name] == n end, 5000, name .. " prompt " .. n)
    return h.prompts[name][n]
  end
  -- The user is told something. Notifications come a moment later.
  function h.noted(why)
    local ok = vim.wait(1000, function() return table.concat(h.notes, "\n"):find(why, 1, true) ~= nil end, 10)
    assert_true(ok, "not told: " .. why .. "\n" .. vim.inspect(h.notes))
  end
  function h.done(name, text)
    if text then
      h.member(name):_on_event({ type = "assistant_delta", text = text })
    end
    h.finish[name](nil, { stop_reason = "end_turn" })
    vim.wait(30)
  end
  -- Open the cards of messages to several agents, as with `za`, also those that come later.
  function h.show_answers()
    h.answers_shown = true
    h.text()
  end
  function h.text()
    for id, card in pairs(h.answers_shown and h.g.cards or {}) do
      h.v._open[id] = card.is_message or h.v._open[id]
    end
    h.v:render_now()
    return buf_text(h.v.buf)
  end
  function h.has(part)
    local text = h.text()
    assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
  end
  function h.lacks(part)
    local text = h.text()
    assert_true(text:find(part, 1, true) == nil, "unexpected: " .. part .. "\nin:\n" .. text)
  end
  function h.last_user()
    for i = #h.g.messages, 1, -1 do
      if h.g.messages[i].from == "user" then
        return h.g.messages[i]
      end
    end
  end
  function h.non_acks(messages)
    return vim.tbl_filter(function(msg)
      return not h.group.is_ack(msg)
    end, messages or h.g.messages)
  end
  local ok, err = pcall(function()
    h.open()
    fn(h)
  end)
  for _, v in ipairs(h.views) do
    pcall(vim.api.nvim_buf_delete, v.buf, { force = true })
  end
  vim.wait(20)
  vim.fn.stdpath, vim.notify = orig_stdpath, orig_notify
  state._reset_cache()
  vim.fn.delete(tmp, "rf")
  assert_true(ok, tostring(err))
end

-- Restore even when a callback or assertion fails, so later tests still use the real API.
local function with_stubs(target, overrides, fn)
  local saved = {}
  for key, value in pairs(overrides) do
    saved[key] = target[key]
    target[key] = value
  end
  local ok, err = pcall(fn)
  for key in pairs(overrides) do
    target[key] = saved[key]
  end
  if not ok then error(err, 0) end
end

---Press keys in the open channel panel, on the line of a channel.
---@param key string
---@param name? string channel to go to first
local function in_panel(key, name)
  local panel = assert(require("huddle.channel_panel").current, "the channel panel is not open")
  assert_true(vim.api.nvim_get_current_win() == panel.win, "the cursor is in the panel")
  for i, entry in ipairs(panel.list) do
    if entry.name == name then
      vim.api.nvim_win_set_cursor(panel.win, { 2 * i - 1, 0 })
    end
  end
  vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
end

return {
  root = root,
  in_panel = in_panel,
  mock_cli = mock_cli,
  log_file = log_file,
  assert_true = assert_true,
  wait_for = wait_for,
  buf_text = buf_text,
  run_test = run_test,
  skip = skip,
  finish = finish,
  summary = summary,
  with_group = with_group,
  with_stubs = with_stubs,
}
