---Channel behavior at boundaries between commands, task state and the agent log.
local t = require("helpers")
local config = require("huddle.config")
local check = t.assert_true

local function test(name, fn)
  t.run_test("channel: " .. name, function() t.with_group(fn) end)
end

local function names(entries)
  return table.concat(vim.tbl_map(function(entry) return entry.name end, entries), ",")
end

test("the agent list sorts chosen names before numbered topics and shows only the options supplied", function(h)
  h.say("/add mock_codex:z effort:high")
  h.say("/add mock_codex")
  h.say("/add mock_codex:a model:mine")
  h.say("/add mock_codex")
  local list = h.g:agent_list()
  check(names(list) == "a,z,mock_codex#02,mock_codex#01", names(list))
  check(list[1].options == "mine" and list[2].options == "high effort" and list[3].options == nil)
  check(list[1].status == "idle, no answer yet", list[1].status)
end)

test("completion for after: in a log excludes its owner until another agent is addressed", function(h)
  h.say("/add mock_codex:a first")
  h.wait_prompt("a", 1)
  h.say("/add mock_claude:b second")
  h.wait_prompt("b", 1)
  check(names(h.g:waitable_agents("", "a")) == "b")
  check(names(h.g:waitable_agents("@b ", "a")) == "a,b")
  check(#h.g:waitable_agents("") == 0)
end)

test("progress before a permission request is never posted as the answer", function(h)
  t.with_stubs(config.options, { auto_prompt_permissions = false }, function()
    h.say("/add mock_claude:a inspect")
    h.wait_prompt("a", 1)
    local task, member = h.running("a"), h.member("a")
    member:_on_event({ type = "assistant_delta", text = "checking" })
    local allow = { optionId = "yes", kind = "allow_once", name = "Yes" }
    member:_on_event({
      type = "permission",
      tool_call = { title = "Inspect" },
      options = { allow },
      respond = function() end,
    })
    check(h.g:channel_info().agents[1].status == "permission")
    h.g:resolve_permission(h.g.pending_permissions[1], allow)
    check(h.g:channel_info().agents[1].status == "running")
    h.done("a")
    check(not task.output and not task.result and #h.g:answers(10) == 0, task.output)
  end)
end)

test("a warning without an answer does not turn a successful turn into a failure", function(h)
  h.say("/add mock_codex:a inspect")
  h.wait_prompt("a", 1)
  local task = h.running("a")
  h.member("a"):add_notice("warn", "temporary warning")
  h.done("a")
  check(task.outcome == "done" and task.detail:find("no output", 1, true), task.detail)
  check(#h.g:retryable() == 0)
end)

test("a later warning cannot replace the CLI failure in the retry details", function(h)
  h.say("/add mock_codex:a inspect")
  h.wait_prompt("a", 1)
  local task = h.running("a")
  h.finish.a("connection lost")
  h.member("a"):add_notice("warn", "temporary warning")
  t.wait_for(function() return task.state == "over" end, 1000, "failed turn")
  check(task.outcome == "failed" and task.detail:find("connection lost", 1, true), task.detail)
  check(#h.g:retryable() == 1)
end)

test("reply references require both word boundaries and are included once", function(h)
  local refs = h.group.parse_refs("#r7 ##r1 /#r2 x#r3 #r4suffix #r5.lua (#r6) #r7")
  check(vim.deep_equal(refs, { 7, 6 }), vim.inspect(refs))
end)

test("a damaged log keeps only valid names and complete thread mappings", function(h)
  local path = h.cwd .. "/damaged.jsonl"
  local thread = { name = "a", key = "a" }
  vim.fn.writefile({ vim.json.encode({
    from = "user", text = "note", added = { "a", false }, removed = { 3, "b" }, reset = { {}, "c" },
    threads = { thread, "bad", { key = "b" }, { name = "c" } },
  }) }, path)
  local msg = h.group.load_messages(path)[1]
  check(vim.deep_equal(msg.added, { "a" }) and vim.deep_equal(msg.removed, { "b" }))
  check(vim.deep_equal(msg.reset, { "c" }) and vim.deep_equal(msg.threads, { thread }))
end)

test("a task save failure warns once and gives the path", function(h)
  local store = require("huddle.task_store")
  local path = store.path(h.g:path())
  t.with_stubs(store, { save = function() return false end }, function()
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.go_on("@a two")
    h.has("Tasks are not being saved to " .. path)
    check(select(2, h.text():gsub("Tasks are not being saved", "")) == 1)
    h.lacks("also open in another Neovim")
  end)
end)

test("a competing writer prevents task saving and identifies the owner", function(h)
  t.with_stubs(require("huddle.task_store"), { save = function() return false, true end }, function()
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.has("This channel is also open in another Neovim, which saves its tasks")
    h.lacks("Tasks are not being saved to")
  end)
end)

test("search announces truncation only when more results exist", function(h)
  h.say("word one")
  h.say("word two")
  for limit, expected in ipairs({ "The last 1 messages found", "2 found" }) do
    local prompt
    t.with_stubs(require("huddle.search"), { MAX_RESULTS = limit }, function()
      t.with_stubs(vim.ui, { select = function(_, opts, cb)
        prompt = opts.prompt
        cb(nil)
      end }, function()
        h.say("/search word")
        t.wait_for(function() return prompt end, 1000, "search picker")
      end)
    end)
    check(prompt == expected, prompt)
  end
end)

test("context indents omitted messages under the size limit and keeps them out of the prompt", function(h)
  h.say("/add mock_claude:a")
  h.say("omitted note")
  t.with_stubs(h.group, { MAX_UNREAD_BYTES = 1 }, function()
    h.say("/context a")
    t.wait_for(function() return vim.api.nvim_get_current_buf() ~= h.v.buf end, 1000, "context")
    local text = t.buf_text(0)
    vim.cmd("close")
    check(text:find("\n- Left out,", 1, true) and text:find("\n  - you: omitted note", 1, true), text)
    local prompt = text:match("# Prompt\n(.*)")
    check(prompt:find("older messages are left out", 1, true) and not prompt:find("omitted note", 1, true), prompt)
  end)
end)

test("a second running task is counted in the agent list until it ends", function(h)
  h.say("/add mock_codex:a one")
  h.wait_prompt("a", 1)
  h.say("@a two")
  h.wait_prompt("a", 2)
  local status = h.g:agent_list()[1].status
  check(status:find("(and 1 more)", 1, true), status)
  h.done("a", "second")
  check(not h.g:agent_list()[1].status:find("more", 1, true))
end)

test("silence warns once per quiet period, excludes permission waits and never cancels the agent", function(h)
  t.with_stubs(config.options, { silence_notice_ms = 0, auto_prompt_permissions = false }, function()
    h.say("/add mock_claude:a inspect")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b review")
    h.wait_prompt("b", 1)
    check(not h.g._silence_timer, "zero disables silence checks")
    local allow = { optionId = "yes", kind = "allow_once", name = "Yes" }
    h.member("b"):_on_event({
      type = "permission",
      tool_call = { title = "Read" },
      options = { allow },
      respond = function() end,
    })
    config.options.silence_notice_ms = 40
    h.g:_watch_silence()
    local function count(name)
      return select(2, table.concat(h.notes, "\n"):gsub(name .. " has sent nothing", ""))
    end
    h.noted("/cancel @a and then /retry @a")
    h.member("a"):_on_event({ type = "assistant_delta", text = "progress" })
    t.wait_for(function() return count("a") == 2 end, 1000, "silence after new output")
    check(count("b") == 0, "waiting for permission is not silence")
    h.g:resolve_permission(h.g.pending_permissions[1], allow)
    h.noted("/cancel @b and then /retry @b")
    check(count("a") == 2, "the same silence was reported twice")
    check(count("b") == 1 and h.running("a") and h.running("b"))
    h.done("a", "done")
    h.done("b", "done")
    t.wait_for(function() return not h.g._silence_timer end, 1000, "stop watching idle agents")
  end)
end)

test("a cancelled dependency still blocks send now and takes priority over a later wait", function(h)
  h.say("/add mock_claude:a first")
  h.wait_prompt("a", 1)
  h.say("/add mock_codex:b after:a second")
  local blocked = h.g._tasks[2]
  local ok, why = h.g:send_now(blocked)
  check(not ok and why:find("b waits for a", 1, true), why)
  h.member("a").driver.cancel = function() h.finish.a(nil, { stop_reason = "cancelled" }) end
  h.say("/cancel a")
  t.wait_for(function() return not h.running("a") end, 1000, "cancel a")
  h.say("/add mock_claude:c third")
  h.wait_prompt("c", 1)
  h.say("@b after:c fourth")
  ok, why = h.g:send_now(blocked)
  check(not ok and why:find("b waits for a", 1, true), why)
  local agents = h.g:channel_info().agents
  check(agents[2].name == "b" and agents[2].status == "blocked", vim.inspect(agents))
end)

test("a goal error suggests eligible providers and agents without a role", function(h)
  h.say("/add mock_claude:reviewer role:reviewer")
  h.say("/add mock_codex:dev")
  local name, why = h.g:one_named("goal", "")
  check(not name and why:find("@mock_codex", 1, true) and why:find("@dev", 1, true), why)
  check(not why:find("@reviewer", 1, true) and not why:find("or all", 1, true), why)
end)

test("full-width punctuation separates providers, clauses and repeated after steps", function(h)
  local mentioned, _, _, _, _, add, _, steps = h.group.parse_mentions(
    "/add mock_claude：dev，mock_codex：qa\n@dev first。@dev second @qa third @dev after：qa last"
  )
  check(vim.deep_equal(mentioned, { "dev", "qa" }), vim.inspect(mentioned))
  check(add.names.dev == "mock_claude" and add.names.qa == "mock_codex")
  check(#steps == 4 and steps[4].name == "dev" and steps[4].after[1] == "qa", vim.inspect(steps))
end)

test("command and reference highlighting respects boundaries and ignores invalid topic numbers", function(h)
  local tokens = h.group.tokens({
    "/tasks", "/tasks/file", "##r1 #r2", "@all @mock_codex#0 @mock_codex#12345 @mock_codex#2",
  }, {})
  check(#tokens == 3 and tokens[1].kind == "command" and tokens[1].line == 1, vim.inspect(tokens))
  check(tokens[2].kind == "ref" and tokens[2].col_start == 5)
  check(tokens[3].kind == "mention" and tokens[3].name == "mock_codex#02")
end)

test("a closed channel reports the metadata path when its description cannot be saved", function(h)
  local meta = require("huddle.channel_meta")
  local path = meta.path(h.group.log_path(h.cwd, "other"))
  t.with_stubs(meta, { update = function() return false end }, function()
    t.with_stubs(vim.ui, { input = function(_, cb) cb("new description") end }, function()
      require("huddle.channel_commands").ask_about(h.cwd, "other")
    end)
  end)
  h.noted("could not write " .. path)
end)

test("a group of providers accepts shared effort but rejects a shared model", function(h)
  local providers = "/add mock_claude:a mock_codex:b "
  h.say(providers .. "model:mine")
  h.noted("a model belongs to one provider")
  check(#h.g:agent_list() == 0)
  h.say(providers .. "effort:high")
  local agents = h.g:agent_list()
  check(#agents == 2 and agents[1].options == "high effort" and agents[2].options == "high effort")
end)
