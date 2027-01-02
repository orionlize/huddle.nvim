---Roles, /retry, also after a restart, /tasks, and /pin.
local t = require("helpers")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group

local config = require("huddle.config")
local store = require("huddle.task_store")

local function has(text, part)
  assert_true(text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. text)
end

local function lacks(text, part)
  assert_true(text:find(part, 1, true) == nil, "unexpected: " .. part .. "\nin:\n" .. text)
end

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish = {}, {}
  h.open()
end

local function fail(h, name, message)
  h.finish[name]({ message = message or "boom" }, nil)
  vim.wait(40)
end

local function refused(h, text, why)
  h.notes = {}
  h.say(text)
  local ok = vim.wait(1000, function() return table.concat(h.notes, "\n"):find(why, 1, true) ~= nil end, 10)
  assert_true(ok, text .. ": " .. vim.inspect(h.notes))
end

local function labels(g, line)
  local res
  require("huddle.completion").get_completions(g, line, 0, #line, function(got) res = got end)
  wait_for(function() return res end, 5000, "completion")
  return vim.tbl_map(function(i) return i.label end, res.items)
end

run_test("roles: permissions, model, and instructions reach the CLI and the prompt", function()
  with_group(function(h)
    local saved = config.options.roles
    config.options.roles = vim.tbl_extend("force", vim.deepcopy(saved), {
      fast = { effort = "low", instructions = "Be quick.", providers = { claude = { model = "haiku" } } },
      broken = { permission = "root" },
      off = false,
    })
    local ok, err = pcall(function()
      refused(h, "/add mock_claude role:nobody x", "there is no role nobody; choose from broken, critic, developer, fast, investigator, planner, researcher, reviewer")
      refused(h, "/add mock_claude role:off x", "there is no role off")
      refused(h, "/add mock_claude role:broken x", 'unknown permission "root"')
      refused(h, "/add mock_claude role: x", "role: needs a value")

      h.say("/add mock_codex:cr,mock_claude:cl,mock_agy:ag role:reviewer look at role:x")
      assert_true(h.g.topics.cr.options.role == "reviewer", vim.inspect(h.g.topics.cr))
      local p = h.wait_prompt("cr", 1)
      has(p, 'Your role in this channel is "reviewer".\nYou have read-only access')
      h.wait_prompt("cl", 1)
      h.wait_prompt("ag", 1)
      local codex = h.g.members.cr.driver
      assert_true(codex._sandbox == "read-only" and codex._sandbox_policy.type == "readOnly" and codex._approval_policy == "on-request", "codex sandbox")
      has(table.concat(h.g.members.cl.driver._transport._opts.cmd, " "), "--permission-mode manual")
      assert_true(h.g.members.ag.driver._pcfg.mode == "default", "agy mode")
      h.done("cr", "R")
      -- It is said again in later turns, since a long session may have lost it.
      h.say("@cr again")
      has(h.wait_prompt("cr", 2), 'Your role in this channel is "reviewer"')

      -- What is written in the /add comes before the role.
      h.say("/add mock_claude:f1 role:fast x")
      h.say("/add mock_claude:f2 role:fast effort:high model:opus x")
      has(h.wait_prompt("f1", 1), "Be quick.")
      h.wait_prompt("f2", 1)
      has(table.concat(h.g.members.f1.driver._transport._opts.cmd, " "), "--model haiku --effort low")
      has(table.concat(h.g.members.f2.driver._transport._opts.cmd, " "), "--model opus --effort high")
      lacks(h.prompts.f1[1], "read-only access")

      -- A named agent without a role is as before.
      h.say("/add mock_codex:reviewer x")
      lacks(h.wait_prompt("reviewer", 1), "Your role")
      assert_true(h.g.members.reviewer.driver._sandbox == "workspace-write", "no role")

      h.g:cancel()
      vim.wait(50)
      reopen(h)
      assert_true(h.g.topics.cr.options.role == "reviewer", "after a restart")
      -- A role that is gone must not turn a reviewer into an agent that can write.
      config.options.roles.reviewer = false
      h.say("@cr more")
      vim.wait(50)
      h.has("Failed: there is no role reviewer")
      assert_true(not h.prompts.cr, "not started")
      assert_true(vim.deep_equal(labels(h.g, "/add mock_claude role:f"), { "broken", "critic", "developer", "fast", "investigator", "planner", "researcher" }), "completion")
    end)
    config.options.roles = saved
    assert_true(ok, tostring(err))
  end)
end)

run_test("roles: researcher and critic enforce read-only settings and instructions on all CLIs", function()
  with_group(function(h)
    local res
    require("huddle.completion").get_completions(h.g, "/add mock_claude role:", 0, 22, function(got) res = got end)
    wait_for(function() return res end, 5000, "role completion")
    local desc = {}
    for _, item in ipairs(res.items) do
      desc[item.label] = item.labelDetails and item.labelDetails.description
    end
    assert_true(desc.researcher == "read-only" and desc.critic == "read-only", vim.inspect(desc))

    h.say("/add mock_codex:r_cx,mock_claude:r_cl,mock_agy:r_ag role:researcher investigate")
    h.say("/add mock_codex:c_cx,mock_claude:c_cl,mock_agy:c_ag role:critic inspect")

    local rp = h.wait_prompt("r_cx", 1)
    has(rp, 'Your role in this channel is "researcher".\nYou have read-only access')
    has(rp, "Prefer primary sources and cite the links or file locations you actually checked.")
    h.wait_prompt("r_cl", 1)
    h.wait_prompt("r_ag", 1)

    local cp = h.wait_prompt("c_cx", 1)
    has(cp, 'Your role in this channel is "critic".\nYou have read-only access')
    has(cp, "Inspect the design files or previews without changing them.")
    h.wait_prompt("c_cl", 1)
    h.wait_prompt("c_ag", 1)

    for _, prefix in ipairs({ "r", "c" }) do
      local codex = h.g.members[prefix .. "_cx"].driver
      assert_true(
        codex._sandbox == "read-only" and codex._sandbox_policy.type == "readOnly" and codex._approval_policy == "on-request",
        prefix .. " codex sandbox"
      )
      has(table.concat(h.g.members[prefix .. "_cl"].driver._transport._opts.cmd, " "), "--permission-mode manual")
      local agy = h.g.members[prefix .. "_ag"].driver._pcfg
      assert_true(agy.mode == "default" and agy.dangerously_skip_permissions == false, prefix .. " agy mode")
    end

    h.g:cancel()
    vim.wait(50)
  end)
end)

run_test("roles: the default ones are those of the default workflows, and none picks a provider", function()
  local used = {}
  for _, workflow in pairs(config.defaults.workflows) do
    for _, step in ipairs(workflow.steps) do
      if step.role then
        used[step.role] = true
      end
    end
  end
  local names = vim.tbl_keys(config.defaults.roles)
  table.sort(names)
  assert_true(vim.deep_equal(names, { "critic", "developer", "investigator", "planner", "researcher", "reviewer" }), vim.inspect(names))
  for _, name in ipairs(names) do
    assert_true(used[name], name .. " is used by no workflow")
    assert_true(config.defaults.roles[name].provider == nil, name .. " has a provider")
  end
end)

run_test("roles: the provider of a role is that of its workflow steps", function()
  with_group(function(h)
    local workflows = require("huddle.workflows")
    t.with_stubs(config.options.roles, { committer = { provider = "agy", instructions = "Commit." }, summary = { model = "opus" } }, function()
      t.with_stubs(config.options.workflows, {
        own = { steps = { { agent = "git", role = "committer", prompt = "{goal}" }, { agent = "sum", role = "summary", prompt = "x" } } },
      }, function()
        t.with_stubs(config.options, { default_provider = "claude" }, function()
          t.with_stubs(require("huddle.providers"), {
            resolve = function(name)
              return (name == "agy" or name == "claude") and { cmd = { "true" } } or nil, "missing " .. name
            end,
          }, function()
            local steps, err = workflows.steps(h.g, "own", "x")
            assert_true(steps ~= nil and #steps == 2, tostring(err))
            assert_true(steps[1].provider == "agy" and steps[1].options.role == "committer", vim.inspect(steps[1]))
            -- A user's own role with the name of an earlier default inherits nothing.
            assert_true(steps[2].provider == "claude", vim.inspect(steps[2]))
          end)
        end)
      end)
    end)
  end)
end)

run_test("roles: clearing inherited fields with false and validating custom role config", function()
  with_group(function(h)
    local roles = require("huddle.roles")
    local saved = config.options.roles
    config.options.roles = vim.tbl_deep_extend("force", vim.deepcopy(saved), {
      reviewer = { permission = false, instructions = false },
      cleared = { model = false, effort = false, providers = { claude = false } },
      bad_provider = { provider = "nope" },
      bad_instructions = { instructions = 123 },
      bad_model = { model = "" },
      bad_effort = { effort = 42 },
      bad_providers = { providers = "claude" },
      bad_provider_entry = { providers = { claude = "opus" } },
    })
    local ok, err = pcall(function()
      -- Clearing permission/instructions on a built-in role leaves provider defaults and omits read-only prompt.
      assert_true(roles.get("reviewer") ~= nil, "permission = false is valid")
      h.say("/add mock_codex:rev role:reviewer check")
      local p = h.wait_prompt("rev", 1)
      has(p, 'Your role in this channel is "reviewer".')
      lacks(p, "read-only access")
      lacks(p, "Review the work of the others")
      assert_true(h.g.members.rev.driver._sandbox == "workspace-write", "default codex sandbox kept")

      -- model = false / effort = false / providers.claude = false do not clobber provider config.
      local applied, aerr = roles.apply("mock_claude", { adapter = "claude", model = "sonnet", effort = "high" }, { role = "cleared" })
      assert_true(applied ~= nil, tostring(aerr))
      assert_true(applied.model == "sonnet" and applied.effort == "high", vim.inspect(applied))

      -- role.model paired with role.provider is only applied to that provider.
      config.options.roles.claude_only = { provider = "mock_claude", model = "opus", effort = "high" }
      local on_claude = roles.apply("mock_claude", { adapter = "claude" }, { role = "claude_only" })
      local on_codex = roles.apply("mock_codex", { adapter = "codex", model = "gpt-5" }, { role = "claude_only" })
      assert_true(on_claude and on_claude.model == "opus" and on_claude.effort == "high", vim.inspect(on_claude))
      assert_true(on_codex and on_codex.model == "gpt-5" and on_codex.effort == "high", vim.inspect(on_codex))

      -- Completion does not error or emit false descriptions when permission = false.
      local res
      require("huddle.completion").get_completions(h.g, "/add mock_claude role:", 0, 22, function(got) res = got end)
      wait_for(function() return res end, 5000, "role completion")
      local rev_item = vim.iter(res.items):find(function(item) return item.label == "reviewer" end)
      assert_true(rev_item ~= nil and rev_item.labelDetails == nil, vim.inspect(rev_item))

      -- Validation errors for malformed custom role configs.
      local function bad_role(name, part)
        local r, rerr = roles.get(name)
        assert_true(r == nil and rerr and rerr:find(part, 1, true) ~= nil, name .. ": " .. tostring(rerr))
      end
      bad_role("bad_provider", "unknown provider nope")
      bad_role("bad_instructions", "instructions that are not a string")
      bad_role("bad_model", "model that is not a string")
      bad_role("bad_effort", "effort that is not a string")
      bad_role("bad_providers", "providers that are not a table")
      bad_role("bad_provider_entry", "invalid provider settings for claude")

      h.g:cancel()
      vim.wait(50)
    end)
    config.options.roles = saved
    assert_true(ok, tostring(err))
  end)
end)

run_test("retry: a failed task runs again, and so does what was dropped because of it", function()
  with_group(function(h)
    h.show_answers()
    local g = h.g
    h.say("/add mock_claude:a,mock_codex:b,mock_agy:c @a one @b after:a two @c after:b three")
    h.wait_prompt("a", 1)
    g.members.a:_on_event({ type = "assistant_delta", text = "HALF" })
    fail(h, "a")
    h.has("Not run: a did not finish")
    refused(h, "/retry @nobody", "takes only names")
    h.say("/retry a")
    local p = h.wait_prompt("a", 2)
    has(p, "that attempt ended early (failed)")
    has(p, 'needs_reply="true"')
    h.has("HALF")
    h.done("a", "FIXED")
    has(h.wait_prompt("b", 1), ">\nFIXED\n")
    lacks(h.prompts.b[1], "ended early")
    h.done("b", "B")
    h.wait_prompt("c", 1)
    h.done("c", "C")
    assert_true(not g:is_busy() and #g:retryable() == 0, "all done")
    refused(h, "/retry", "there is no task to retry")

    -- Retrying a dropped one starts with what failed. With two failures, both have to be retried.
    h.say("@a x1 @b x2 @c after:a,b x3")
    h.wait_prompt("a", 3)
    h.wait_prompt("b", 2)
    fail(h, "a")
    fail(h, "b")
    h.say("/retry a")
    h.wait_prompt("a", 4)
    h.done("a", "A4")
    assert_true(#h.prompts.c == 1 and #g:retryable() == 2, "c needs b too")
    h.say("/retry c")
    h.wait_prompt("b", 3)
    h.done("b", "B3")
    p = h.wait_prompt("c", 2)
    has(p, "A4")
    has(p, "B3")
    h.done("c", "C2")

    -- A task whose agent went on since is not retried with the others.
    h.say("@a old")
    h.wait_prompt("a", 5)
    fail(h, "a")
    local old = g:retryable()[1]
    h.say("@a new")
    h.wait_prompt("a", 6)
    h.done("a", "NEW")
    assert_true(#g:retryable() == 0 and g:can_retry(old), "only at the cursor")
  end)
end)

run_test("retry: cancelled, recalled, and removed agents, and an edit after a retry", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude:a,mock_codex:b @a one @b after:a two")
    h.wait_prompt("a", 1)
    g:cancel_task(g._running.a)
    h.finish.a(nil, { stop_reason = "cancelled" })
    vim.wait(40)
    h.has("Cancelled after")
    refused(h, "/retry", "except what you cancelled")
    h.say("/retry a")
    h.wait_prompt("a", 2)
    -- The message is still editable for b, and the edit sees the new task of a.
    local msg = g.messages[1]
    assert_true(g:begin_edit(msg), "editable")
    local ok, err = g:edit_message(msg, "/add mock_claude:a,mock_codex:b @a one @b after:a TWO")
    assert_true(ok, tostring(err))
    assert_true(#g._tasks == 2, "no task is added or lost")
    fail(h, "a")
    assert_true(#g:retryable() == 2, "both")
    h.say("/remove a")
    refused(h, "/retry b", "a was removed from this channel")
    h.say("/add mock_agy:f other")
    h.wait_prompt("f", 1)
    fail(h, "f")
    h.say("/retry")
    h.wait_prompt("f", 2)
    h.done("f", "OK")
    assert_true(not h.prompts.b, "b still waits for an agent that is gone")
    g:recall({ msg })
    assert_true(#g:retryable() == 0, "recalled")
  end)
end)

run_test("retry: a CLI that does not start, with its queue", function()
  with_group(function(h)
    local g, new_member, ready = h.g, h.g._new_member, nil
    g._new_member = function(...)
      local m, err = new_member(...)
      g._new_member = new_member
      m.driver.start = function(_, _, cb) ready = cb end
      return m, err
    end
    h.say("/add mock_claude:dev first")
    h.go_on("@dev second")
    ready({ message = "no luck" })
    wait_for(function() return not g:is_busy() end, 1000, "settled")
    h.say("/retry")
    local p = h.wait_prompt("dev", 1)
    has(p, "first")
    lacks(p, "ended early")
    h.done("dev", "ONE")
    has(h.wait_prompt("dev", 2), "second")
    h.done("dev", "TWO")
    assert_true(#g:retryable() == 0, "all retried")
  end)
end)

run_test("resume: unfinished tasks come back paused after a restart, with what they wait for", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.g.members.a:_on_event({ type = "session", session_id = "s-a" })
    h.done("a", "FIRST")
    h.go_on("@a two\n/add mock_codex:b after:a three\n/add mock_agy:c after:b four")
    h.wait_prompt("a", 2)
    h.say("/add mock_codex:z zzz")
    h.wait_prompt("z", 1)
    fail(h, "z")
    local path = store.path(h.g:path())
    local raw = table.concat(vim.fn.readfile(path), "\n")
    lacks(raw, "two")

    reopen(h)
    assert_true(#h.g._tasks == 3 and not h.g:is_busy() and vim.tbl_isempty(h.prompts), "nothing runs by itself")
    h.has("Not finished when Neovim was closed: a, b, c.")
    h.has("Failed: Prompt failed: boom")
    assert_true(#h.g:retryable() == 1, "the failed one can be retried")
    assert_true(h.g:channel_info().agents[1].status == "paused", "winbar")
    -- Still there if it is closed without a decision.
    reopen(h)
    h.has("Not finished when Neovim was closed: a, b, c.")

    -- Other work of a paused agent is not held up.
    h.go_on("@a aside")
    local p = h.wait_prompt("a", 1)
    lacks(p, "ended early")
    assert_true(h.g.members.a.resume_id == "s-a", "session")
    h.done("a", "ASIDE")

    h.say("/retry b")
    p = h.wait_prompt("a", 2)
    has(p, "ended early (interrupted)")
    has(p, "two")
    h.done("a", "SECOND")
    has(h.wait_prompt("b", 1), "SECOND")
    h.done("b", "THIRD")
    h.wait_prompt("c", 1)
    h.done("c", "FOURTH")
    h.lacks("Not finished when Neovim was closed")
    h.say("/retry z")
    has(h.wait_prompt("z", 1), "zzz")
    h.done("z", "ZED")
    assert_true(vim.fn.filereadable(path) == 0, "nothing is left to save")
    reopen(h)
    h.lacks("Not finished when")
  end)
end)

run_test("resume: blocked and failed tasks, answers saved at the last moment, edits, and cancelling", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b @a one @b after:a two")
    h.wait_prompt("a", 1)
    h.g:cancel_task(h.g._running.a)
    h.finish.a(nil, { stop_reason = "cancelled" })
    vim.wait(40)
    h.say("/add mock_codex:x,mock_agy:y @x three @y after:x four")
    h.wait_prompt("x", 1)
    h.g.members.x:_on_event({ type = "assistant_delta", text = "PART" })
    fail(h, "x")
    reopen(h)
    assert_true(#h.g._tasks == 1 and #h.g:retryable() == 3, vim.inspect(vim.tbl_map(function(task) return task.name end, h.g:retryable())))
    -- Other work of the cancelled agent does not release what waits for it.
    h.say("@a aside")
    h.wait_prompt("a", 1)
    h.done("a", "ASIDE")
    h.say("/retry b")
    vim.wait(40)
    assert_true(not h.prompts.b, "still blocked")
    h.say("/retry a")
    h.wait_prompt("a", 2)
    h.done("a", "ONE")
    has(h.wait_prompt("b", 1), "ONE")
    h.done("b", "TWO")
    h.say("/retry y")
    h.wait_prompt("x", 1)
    h.done("x", "THREE")
    has(h.wait_prompt("y", 1), "THREE")

    -- The answer is in the log, but the task file is older.
    local path = store.path(h.g:path())
    local before = vim.fn.readfile(path)
    h.done("y", "FOUR")
    vim.fn.writefile(before, path)
    reopen(h)
    assert_true(#h.g._tasks == 0, "y has answered")

    -- /retry alone continues what is paused and tries again what failed.
    h.say("@a both")
    h.wait_prompt("a", 1)
    h.say("@x fails")
    h.wait_prompt("x", 1)
    fail(h, "x")
    h.say("@y after:a then")
    reopen(h)
    h.say("/retry")
    has(h.wait_prompt("x", 1), "fails")
    has(h.wait_prompt("a", 1), "both")
    h.done("x", "X")
    h.done("a", "A")
    has(h.wait_prompt("y", 1), "then")
    h.done("y", "Y")

    h.say("@a five")
    h.wait_prompt("a", 2)
    h.say("@b after:a six")
    reopen(h)
    local msg = h.last_user()
    assert_true(h.g:begin_edit(msg) and h.g:edit_message(msg, "@b SIX"), "an edit resumes it")
    has(h.wait_prompt("b", 1), "SIX")
    h.done("b", "B6")
    h.say("/cancel all")
    assert_true(#h.g._tasks == 0, "given up")
    reopen(h)
    assert_true(#h.g._tasks == 0, "for good")
    h.say("@a seven")
    h.wait_prompt("a", 1)
    h.v:clear()
    h.g = h.v.session
    reopen(h)
    assert_true(#h.g._tasks == 0, "/clear cancels them")
  end)
end)

run_test("retry: without names, a cancelled task stays cancelled also if others wait for it", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude:a,mock_codex:b,mock_agy:c @a one @b two @c after:a,b three")
    h.wait_prompt("a", 1)
    h.wait_prompt("b", 1)
    g:cancel_task(g._running.a)
    h.finish.a(nil, { stop_reason = "cancelled" })
    vim.wait(40)
    fail(h, "b")
    for _, command in ipairs({ "/retry", "/retry all" }) do
      h.notes = {}
      h.say(command)
      h.wait_prompt("b", command == "/retry" and 2 or 3)
      vim.wait(40)
      assert_true(#h.prompts.a == 1 and not h.prompts.c, "a was cancelled by the user")
      has(table.concat(h.notes, "\n"), "not retried: c, waiting for a, which you cancelled")
      if command == "/retry" then fail(h, "b") end
    end
    h.done("b", "B")
    assert_true(#h.prompts.a == 1 and not h.prompts.c, "still cancelled")
    h.say("/retry a")
    h.wait_prompt("a", 2)
    h.done("a", "A")
    has(h.wait_prompt("c", 1), "A")
  end)
end)

run_test("resume: a task does not run without a dependency that cannot be restored", function()
  with_group(function(h)
    h.say("/add mock_claude:a,mock_codex:b @a build @b after:a publish")
    h.wait_prompt("a", 1)
    fail(h, "a")
    h.say("/remove a")
    h.has("Not run: it waits for a, which was removed")
    refused(h, "/retry b", "a was removed from this channel")
    for _ = 1, 2 do
      reopen(h)
      h.has("Not run: it waits for a, which was removed")
      refused(h, "/retry", "nothing can be retried")
      refused(h, "/retry b", "the task of a is gone")
      vim.wait(30)
      assert_true(not h.prompts.b, "b must not run")
    end
    h.say("@b publish anyway")
    h.wait_prompt("b", 1)
    h.done("b", "OUT")

    -- A handoff is not restored, so what waits for it does not run either.
    h.say("/add mock_claude:w")
    h.g:ask("@w draft", function() end)
    h.wait_prompt("w", 1)
    h.say("@b after:w next")
    reopen(h)
    h.say("/retry")
    vim.wait(40)
    assert_true(not h.prompts.b and not h.prompts.w, "not without the draft")
    h.has("Not run: it waits for w")
  end)
end)

run_test("resume: a damaged file, and tasks of another running Neovim", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    local path = store.path(h.g:path())
    local data = vim.json.decode(vim.fn.readfile(path)[1])
    vim.fn.writefile({ "{ not json" }, path)
    reopen(h)
    assert_true(#h.g._tasks == 0, "ignored")

    local other = vim.fn.jobstart({ vim.v.progpath, "--headless", "--clean", "--listen", vim.fn.tempname() }, { rpc = false })
    local pid = vim.fn.jobpid(other)
    -- The process is there, but it is not the Neovim that saved the tasks.
    data.pid, data.server = pid, "/nowhere/nvim.1.0"
    vim.fn.writefile({ vim.json.encode(data) }, path)
    reopen(h)
    assert_true(#h.g._tasks == 1, "a reused process id does not count")

    data.server = ""
    vim.fn.writefile({ vim.json.encode(data) }, path)
    reopen(h)
    assert_true(#h.g._tasks == 0, "they are running elsewhere")
    h.has("This channel is also open in another Neovim")
    h.say("@a mine")
    h.wait_prompt("a", 1)
    assert_true(vim.json.decode(vim.fn.readfile(path)[1]).pid == pid, "the file is left alone")
    vim.fn.jobstop(other)
  end)
end)

run_test("answers keep their duration and files after a restart", function()
  with_group(function(h)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    local m = h.g.members.a
    m:_append_block({ id = "ch1", kind = "changes", files = { { path = "x.lua", file = h.cwd .. "/x.lua", items = {}, added = 1, removed = 0, note = "written" } } })
    h.done("a", "DONE")
    local took = h.g.messages[#h.g.messages].took
    assert_true(type(took) == "string", vim.inspect(h.g.messages[#h.g.messages]))
    reopen(h)
    local task = h.g._items[#h.g._items].task
    assert_true(task.took == took and task.files[1].path == "x.lua", vim.inspect(task))
    assert_true(#require("huddle.changes").quickfix_items(task.files) == 1, "quickfix")
  end)
end)

run_test("tasks: the panel lists tasks, and its keys work on them", function()
  with_group(function(h)
    local g, v = h.g, h.v
    h.say("/add mock_claude:a,mock_codex:b @a one @b after:a two")
    h.wait_prompt("a", 1)
    h.say("/add mock_agy:f broken")
    h.wait_prompt("f", 1)
    fail(h, "f")
    h.say("/tasks")
    wait_for(function() return v._tasks_panel ~= nil end, 1000, "panel")
    local panel = v._tasks_panel
    local text = t.buf_text(panel.buf)
    has(text, "a  running")
    has(text, "after a · ")
    has(text, "f  failed · Failed: Prompt failed: boom")
    assert_true(#panel.list == 3 and panel.list[1].task.name == "a" and panel.list[3].task.name == "f", vim.inspect(text))

    local function press(row, key)
      vim.api.nvim_win_set_cursor(panel.win, { row, 0 })
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "xt", false)
    end
    press(5, "r")
    h.wait_prompt("f", 2)
    assert_true(#panel.list == 3, "the new attempt takes its place")
    h.done("f", "OK")
    assert_true(#panel.list == 3 and panel.list[3].status == "idle", "follows changes")
    press(1, "e")
    assert_true(v._tasks_panel ~= nil and not v._edit, "a running task cannot be edited")
    press(3, "e")
    assert_true(v._tasks_panel == nil and v._edit ~= nil and vim.api.nvim_get_current_buf() == v.buf, "edit")
    v:_end_edit()

    require("huddle.tasks").open(v)
    panel = v._tasks_panel
    press(4, "x")
    assert_true(#g._tasks == 1, "cancelled b")
    press(1, "<CR>")
    assert_true(v._tasks_panel == nil and v:topic_at_cursor() == "a", "went to a")
    require("huddle.tasks").open(v)
    vim.cmd("wincmd p")
    wait_for(function() return v._tasks_panel == nil end, 1000, "closed when left")
    h.done("a", "A")
    require("huddle.tasks").open(v)
    assert_true(v._tasks_panel.list[1].task.name == "b" and v._tasks_panel.list[1].retryable and v._tasks_panel.list[2].status == "idle", "the cancelled one can be retried")
    v._tasks_panel.close()

    local keys = vim.tbl_map(function(m) return m.desc end, vim.api.nvim_buf_get_keymap(v.buf, "n"))
    assert_true(vim.tbl_contains(keys, "huddle: retry or resume the task at the cursor"), "keymap")
    assert_true(vim.deep_equal(labels(g, "/retry "), { "@b", "all" }), vim.inspect(labels(g, "/retry ")))
  end)
end)

run_test("pin: pinned messages are in every prompt, and stay after /clear and a restart", function()
  with_group(function(h)
    local g = h.g
    h.say("/pin Only @mock_claude style, Lua 5.1")
    assert_true(#g:pins() == 1 and vim.tbl_isempty(g.topics), "a pinned note calls nobody")
    h.say("/add mock_claude:a one")
    local p = h.wait_prompt("a", 1)
    has(p, "The user has pinned these messages")
    has(p, "Lua 5.1")
    assert_true(select(2, p:gsub("Lua 5%.1", "")) == 1, "only once")
    h.done("a", "DESIGN")
    h.say("/pin #r1")
    h.say("/add mock_codex:b two")
    has(h.wait_prompt("b", 1), "DESIGN")
    h.done("b", "B")
    h.go_on("@a three")
    has(h.wait_prompt("a", 2), "Lua 5.1")
    h.done("a", "THREE")

    -- Trimming leaves out old notes, but not these.
    local max = h.group.MAX_UNREAD_BYTES
    h.group.MAX_UNREAD_BYTES = 10
    h.say("some note")
    h.go_on("@a four")
    p = h.wait_prompt("a", 3)
    h.group.MAX_UNREAD_BYTES = max
    has(p, "Lua 5.1")
    has(p, "left out for length")
    h.done("a", "FOUR")
    refused(h, "/pin #r99", "there is no answer #r99")
    refused(h, "/pin #r1", "pinned already")
    refused(h, "/pin " .. ("x"):rep(h.group.MAX_PIN_BYTES), "together they can have only")

    reopen(h)
    g = h.g
    assert_true(#g:pins() == 2, "after a restart")
    -- Everyone has read a pinned answer, so all sessions start over if it is recalled.
    h.say("/recall #r1")
    assert_true(#g:pins() == 1 and vim.tbl_contains(g.messages[#g.messages].reset, "b"), vim.inspect(g.messages[#g.messages]))

    h.say("/pin #r2")
    h.v:clear()
    h.g = h.v.session
    g = h.g
    assert_true(#g:pins() == 2 and g:pins()[2].text == "b wrote before the chat was cleared:\n\nB", vim.inspect(g:pins()))
    reopen(h)
    g = h.g
    assert_true(#g:pins() == 2, "saved")
    refused(h, "/unpin something", "/unpin takes ids")
    h.go_on("@a five")
    has(h.wait_prompt("a", 1), "Lua 5.1")
    h.done("a", "FIVE")
    h.say("/unpin all")
    assert_true(#g:pins() == 0, "unpinned")
    h.go_on("@a six")
    p = h.wait_prompt("a", 2)
    lacks(p, "The user has pinned")
    has(p, "are no standing requirements now")
    refused(h, "/unpin", "nothing is pinned")
    local select_ = vim.ui.select
    vim.ui.select = function(items, _, cb) cb(items[#items]) end
    h.say("/pin")
    wait_for(function() return #g:pins() == 1 end, 1000, "chosen")
    vim.ui.select = select_
    assert_true(#labels(g, "/unp") >= 1, "command")
  end)
end)

run_test("retry: replacing a cancelled dependency never releases its old consumer", function()
  with_group(function(h)
    local g = h.g
    h.say("/add mock_claude:a,mock_codex:b,mock_agy:c")
    h.say("@a original")
    h.wait_prompt("a", 1)
    h.say("@b after:a dependent")
    local old, consumer = unpack(g._tasks)
    g:cancel_task(old)
    h.finish.a(nil, { stop_reason = "cancelled" })
    wait_for(function() return old.outcome == "cancelled" end, 1000, "cancelled")
    assert_true(consumer.state == "queued" and consumer.deps[1] == old)
    h.say("/remove a")
    assert_true(consumer.outcome == "dropped" and consumer.dropped_for[1] == old and #g._tasks == 0)
    has(consumer.detail, "which was removed")
    h.say("/add mock_claude:a replacement")
    h.wait_prompt("a", 2)
    h.done("a", "REPLACEMENT")
    refused(h, "/retry b", "was removed from this channel")
    h.say("@c independent")
    h.wait_prompt("c", 1)
    fail(h, "c")
    h.say("/retry")
    h.wait_prompt("c", 2)
    h.done("c", "recovered")
    assert_true(not h.prompts.b and #h.prompts.a == 2 and #g._tasks == 0)
    assert_true(not consumer.resumed_by and not old.resumed_by)
  end)
end)
