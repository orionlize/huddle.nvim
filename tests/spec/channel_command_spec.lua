---Declarative channel Bot commands, interactive parameter prompts, completion, /help, highlighting,
---and title action menu (Phase 3 of #r4 / #r3).
local t = require("helpers")
local bot_commands = require("huddle.bot_commands")
local channel_commands = require("huddle.channel_commands")
local completion = require("huddle.completion")
local config = require("huddle.config")
local group_mod = require("huddle.group")
local health = require("huddle.health")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local function reopen(h)
  vim.api.nvim_buf_delete(h.v.buf, { force = true })
  vim.wait(30)
  h.prompts, h.finish, h.members, h.prompts_by_key, h.finish_by_key = {}, {}, {}, {}, {}
  h.open()
end

run_test("bot commands: validation, parsing, rendering, reserved names, false overrides, and health check", function()
  with_stubs(config.options, {
    default_provider = "mock_claude",
    commands = vim.tbl_deep_extend("force", vim.deepcopy(config.defaults.commands), {
      verify = false,
      custom = {
        description = "Custom cmd",
        agent = "helper",
        role = "reviewer",
        options = {
          { name = "mode", choices = { { "fast", "Quick pass" }, "deep" } },
          { name = "tag" },
        },
        input = { description = "Extra", default = "default input" },
        prompt = "Mode: {mode}\nTag: {tag}\nUnknown: {nope}\nBody: {input}",
      },
      append_input = {
        agent = "helper",
        prompt = "Check this:",
      },
      -- Invalid definitions for validation & health check:
      help = { agent = "dev", prompt = "x" },
      bots = { agent = "dev", prompt = "x" },
      model = { agent = "dev", prompt = "x" },
      both = { workflow = "plan", agent = "dev", prompt = "x" },
      wf_with_role = { workflow = "plan", role = "reviewer", prompt = "x" },
      bad_opt = { agent = "dev", options = { { name = "input" } }, prompt = "x" },
      review_override_agent = vim.tbl_deep_extend("force", vim.deepcopy(config.defaults.commands.review), {
        workflow = false,
        agent = "rev",
      }),
    }),
  }, function()
    -- Disabled default command is gone.
    assert_true(not vim.tbl_contains(bot_commands.names(), "verify"), "verify disabled")
    assert_true(bot_commands.get("review") ~= nil and bot_commands.get("plan") ~= nil and bot_commands.get("fix") ~= nil)
    assert_true(bot_commands.get("review_override_agent") ~= nil, "workflow = false clears inherited workflow")

    -- Reserved names & invalid configs refused.
    local _, err
    _, err = bot_commands.get("help")
    assert_true(err and err:find("reserved", 1, true) ~= nil, tostring(err))
    _, err = bot_commands.get("bots")
    assert_true(err and err:find("reserved", 1, true) ~= nil, tostring(err))
    _, err = bot_commands.get("model")
    assert_true(err and err:find("reserved", 1, true) ~= nil, tostring(err))
    _, err = bot_commands.get("both")
    assert_true(err and err:find("workflow = false", 1, true) ~= nil, tostring(err))
    _, err = bot_commands.get("wf_with_role")
    assert_true(err and err:find("cannot set provider, role, model, or effort", 1, true) ~= nil, tostring(err))
    _, err = bot_commands.get("bad_opt")
    assert_true(err and err:find("cannot name an option input", 1, true) ~= nil, tostring(err))

    -- Parse & render rules:
    -- 1. Choice expansion, empty declared option -> "", unknown placeholder preserved, single-pass substitution.
    local p = assert(bot_commands.parse("custom", "mode:fast check {mode} https://example.com"))
    local rendered = bot_commands.render(p.cmd, p.values, p.explicit, p.input)
    assert_true(rendered == "Mode: Quick pass\nTag: \nUnknown: {nope}\nBody: check {mode} https://example.com", rendered)

    -- 2. input.default applies ONLY when neither explicit option nor free text was given.
    local p_bare = assert(bot_commands.parse("review", ""))
    assert_true(bot_commands.render(p_bare.cmd, p_bare.values, p_bare.explicit, p_bare.input) == "The uncommitted changes, with new files", "bare /review")

    local p_commit = assert(bot_commands.parse("review", "commit abc123"))
    assert_true(bot_commands.render(p_commit.cmd, p_commit.values, p_commit.explicit, p_commit.input) == "commit abc123", "/review commit abc123")

    local p_branch = assert(bot_commands.parse("review", "scope:branch"))
    assert_true(bot_commands.render(p_branch.cmd, p_branch.values, p_branch.explicit, p_branch.input) == "All changes since the merge base with the main branch", "/review scope:branch")

    -- 3. Unknown choice lists valid choices.
    local bad, bad_err = bot_commands.parse("review", "scope:foo")
    assert_true(bad == nil and bad_err:find("uncommitted, branch", 1, true) ~= nil, tostring(bad_err))

    -- 4. Template without {input} still appends user input.
    local p_app = assert(bot_commands.parse("append_input", "#r1 after:dev extra"))
    assert_true(bot_commands.render(p_app.cmd, p_app.values, p_app.explicit, p_app.input) == "Check this:\n#r1 after:dev extra", "appends input")

    -- 5. :checkhealth huddle warns on invalid commands.
    local warnings = {}
    with_stubs(vim.health, {
      start = function() end,
      ok = function() end,
      info = function() end,
      error = function() end,
      warn = function(msg) warnings[#warnings + 1] = msg end,
    }, function()
      health.check()
    end)
    local joined = table.concat(warnings, "\n")
    assert_true(joined:find("/both", 1, true) and joined:find("/help", 1, true), joined)
  end)
end)

run_test("bot commands: entries without a name or that are no table break nothing and are reported", function()
  local roles, workflows = require("huddle.roles"), require("huddle.workflows")
  local function broken(defaults)
    local defs = vim.deepcopy(defaults)
    defs[1], defs.bad, defs.off = { prompt = "x" }, "oops", false
    return defs
  end
  with_stubs(config.options, {
    default_provider = "mock_claude",
    commands = broken(config.defaults.commands),
    workflows = broken(config.defaults.workflows),
    roles = broken(config.defaults.roles),
  }, function()
    for _, mod in ipairs({ bot_commands, workflows, roles }) do
      local names = mod.names()
      assert_true(#names > 0 and not vim.tbl_contains(names, 1) and not vim.tbl_contains(names, "bad"), vim.inspect(names))
    end
    assert_true(#bot_commands.list_valid() == 8, "the defaults still work: four commands and four other workflows")

    local warnings = {}
    local function ignore() end
    with_stubs(vim.health, {
      start = ignore, ok = ignore, info = ignore, error = ignore,
      warn = function(msg) warnings[#warnings + 1] = msg end,
    }, health.check)
    local joined = table.concat(warnings, "\n")
    for _, key in ipairs({ "commands", "workflows", "roles" }) do
      assert_true(joined:find("invalid entry in " .. key .. ": [1] has no name", 1, true) ~= nil, joined)
      assert_true(joined:find("invalid entry in " .. key .. ": bad has to be a table", 1, true) ~= nil, joined)
    end
    assert_true(not joined:find("off", 1, true), joined)
  end)
end)

run_test("bot commands: a workflow is a command, unless its name is taken, reserved or not one", function()
  local one = { description = "One step", steps = { { agent = "a", prompt = "{goal}" } } }
  with_stubs(config.options, {
    default_provider = "mock_claude",
    commands = { taken = { agent = "dev", prompt = "x" }, off = false, own = { workflow = "own", prompt = "Mine: {input}" } },
    workflows = { mine = one, taken = one, off = one, own = one, stats = one, Upper = one, broken = { steps = {} } },
  }, function()
    local cmd = assert(bot_commands.get("mine"))
    assert_true(cmd.workflow == "mine" and cmd.description == "One step" and cmd.input.required, vim.inspect(cmd))
    assert_true(bot_commands.get("taken").agent == "dev" and bot_commands.get("own").prompt == "Mine: {input}", "commands come first")
    assert_true(bot_commands.get("off") == nil and not vim.tbl_contains(bot_commands.names(), "off"), "false takes it out")
    local valid = vim.tbl_map(function(c) return c.name end, bot_commands.list_valid())
    assert_true(vim.deep_equal(valid, { "mine", "own", "taken" }), vim.inspect(valid))
    local tokens = group_mod.tokens({ "/mine x" }, {})
    assert_true(tokens[1] and tokens[1].kind == "command", vim.inspect(tokens))

    local warnings, errors = {}, {}
    local function ignore() end
    with_stubs(vim.health, {
      start = ignore, ok = ignore, info = ignore,
      error = function(msg) errors[#errors + 1] = msg end,
      warn = function(msg) warnings[#warnings + 1] = msg end,
    }, health.check)
    local joined = table.concat(warnings, "\n")
    for _, want in ipairs({ "the workflow stats cannot be run as /stats", "the workflow Upper cannot be run as /Upper", "the workflow taken cannot be run" }) do
      assert_true(joined:find(want, 1, true) ~= nil, want .. " in:\n" .. joined)
    end
    assert_true(not joined:find("broken", 1, true) and table.concat(errors, "\n"):find("the workflow broken has no steps", 1, true) ~= nil, "said once")
    assert_true(not joined:find("workflow own", 1, true) and not joined:find("workflow off", 1, true), joined)
  end)
end)

run_test("bot commands: an agent on another provider is refused, another model or effort is only told", function()
  with_group(function(h)
    with_stubs(config.options, {
      commands = {
        ask = { agent = "dev", provider = "mock_codex", prompt = "ASK {input}" },
        deep = { agent = "dev", provider = "mock_claude", model = "opus", effort = "high", prompt = "DEEP {input}" },
      },
    }, function()
      h.say("/add mock_claude:dev model:sonnet")
      h.say("/ask one")
      h.noted("/ask requires dev to run on mock_codex, but dev in this channel runs on mock_claude")
      assert_true(h.v:get_prompt_text() == "/ask one" and not h.prompts.dev, "not sent")

      h.say("/deep two")
      assert_true(h.wait_prompt("dev", 1):find("DEEP two", 1, true) ~= nil, "sent")
      h.has("/deep uses dev as it is, without model:opus (it has sonnet) and effort:high (it has the default)")
      h.done("dev", "OK")
      assert_true(h.g.topics.dev.options.model == "sonnet", "keeps its model")
    end)
  end)
end)

run_test("bot commands: execution in background mode, display, /tasks, <C-p>, restart, edit, recall, and unknown commands", function()
  with_group(function(h)
    local wf = {
      review = {
        description = "Test review workflow",
        steps = {
          { agent = "reader", provider = "mock_claude", role = "reviewer", prompt = "Review goal:\n{goal}" },
        },
      },
    }
    with_stubs(config.options, { default_provider = "mock_claude", review_provider = "mock_codex", workflows = wf }, function()
      -- Unknown /reveiw is refused and kept in prompt; /home/user/file is unaffected (saved as a note).
      h.notes = {}
      h.say("/reveiw something")
      h.noted("unknown command /reveiw")
      assert_true(h.v:get_prompt_text() == "/reveiw something" and #h.g.messages == 0, "unknown command refused")
      h.say("/home/user/file.lua")
      assert_true(#h.g.messages == 1 and h.g.messages[1].text == "/home/user/file.lua", "path is not treated as command")

      -- Invalid option value is refused with choices and keeps prompt.
      h.notes = {}
      h.say("/review scope:foo")
      h.noted("uncommitted, branch")
      assert_true(h.v:get_prompt_text() == "/review scope:foo", "prompt kept on bad choice")

      -- Workflow Bot command: /review scope:branch -> agent emits <ack> for background mode + displays command, agent gets expanded prompt.
      h.say("/review scope:branch check concurrency")
      local rp = h.wait_prompt("reader", 1)
      assert_true(rp:find("All changes since the merge base with the main branch\ncheck concurrency", 1, true) ~= nil, rp)
      h.has("## You\n/review scope:branch check concurrency")
      h.member("reader"):_on_event({ type = "assistant_delta", text = "<ack>Reviewing branch concurrency.</ack>" })
      h.has("## review · #a1")
      h.done("reader", "Found a race condition.")
      h.has("## Workflow Summary · #r1")
      h.has("┌ Reply to you\n│ /review scope:branch check concurrency\n└")
      h.has("Found a race condition.")

      -- <C-p> returns the Bot command, NOT internal workflow step prompt!
      h.v:clear_prompt()
      h.v:browse_input(-1)
      assert_true(h.v:get_prompt_text() == "/review scope:branch check concurrency", "browse_input: " .. h.v:get_prompt_text())
      h.v:clear_prompt()

      -- /fix without #r is refused immediately without popup.
      h.notes = {}
      h.say("/fix no ref here")
      h.noted("/fix needs an answer reference")

      -- /fix #r1 creates new dev with role:developer and switches to background mode on <ack>.
      h.say("/fix #r1")
      local fp = h.wait_prompt("dev", 1)
      assert_true(fp:find("Check each finding in the referenced answer against the code", 1, true) ~= nil, fp)
      assert_true(fp:find("Found a race condition.", 1, true) ~= nil, fp)
      assert_true(h.g.topics.dev.options and h.g.topics.dev.options.role == "developer", vim.inspect(h.g.topics.dev))
      h.has("## You\n/fix #r1")
      h.member("dev"):_on_event({ type = "assistant_delta", text = "<ack>Checking findings and fixing.</ack>" })
      h.has("## dev · #a2")

      -- /tasks shows the command, not the expanded prompt!
      local task_entry = vim.iter(h.g:task_list()):find(function(e) return e.name == "dev" end)
      assert_true(task_entry and task_entry.title == "/fix #r1", vim.inspect(task_entry))

      -- Refuses extra @mentions in input so user text cannot hijack another agent.
      h.say("/add mock_codex:other")
      h.notes = {}
      h.say("/fix #r1 @other steal this")
      h.noted("/fix targets only dev")

      h.done("dev", "Race fixed.")
      h.has("## dev · #r2")
      h.has("┌ Reply to you\n│ /fix #r1\n└")

      -- Reuses existing dev when role matches; refuses when role conflicts.
      h.say("/fix #r1 again")
      h.wait_prompt("dev", 2)
      h.done("dev", "Fixed again.")

      h.say("/add mock_claude:reviewer role:developer")
      h.notes = {}
      h.say("/verify #r2")
      h.noted("requires reviewer to have role:reviewer")

      -- Display survives restart.
      reopen(h)
      h.has("## You\n/review scope:branch check concurrency")
      h.has("## You\n/fix #r1")

      -- Recalling a command message strips BOTH command and expanded prompt from channel log.
      local fix_msg = vim.iter(h.g.messages):find(function(m) return m.command == "/fix #r1" end)
      assert_true(fix_msg ~= nil, "found fix_msg")
      assert_true(h.g:recall({ fix_msg }), "recalled fix command")
      local log_text = table.concat(vim.fn.readfile(h.g:path()), "\n")
      assert_true(not log_text:find('"/fix #r1"', 1, true), "command cleared from log: " .. log_text)
      assert_true(not log_text:find("Race fixed.", 1, true), "answer cleared from log")
    end)
  end)
end)

run_test("bot commands: interactive dialog for missing required params/input, rebuilds command, cancel & /clear safe", function()
  with_group(function(h)
    local wf = {
      plan = {
        description = "Plan workflow",
        steps = {
          { agent = "planner", provider = "mock_claude", role = "planner", prompt = "Plan:\n{goal}" },
        },
      },
    }
    local custom_cmds = vim.tbl_deep_extend("force", vim.deepcopy(config.defaults.commands), {
      deploy = {
        description = "Deploy",
        agent = "ops",
        options = {
          { name = "env", required = true, choices = { "staging", "prod" } },
          { name = "tag", required = true },
        },
        input = { description = "Notes", required = true },
        prompt = "Deploy {env} {tag}: {input}",
      },
    })
    with_stubs(config.options, { default_provider = "mock_claude", workflows = wf, commands = custom_cmds }, function()
      -- 1. /plan without input prompts via vim.ui.input and rebuilds saved command `/plan add --json`.
      with_stubs(vim.ui, {
        input = function(_, cb) cb("add --json") end,
      }, function()
        h.say("/plan")
        local p = h.wait_prompt("planner", 1)
        assert_true(p:find("Plan:\nadd --json", 1, true) ~= nil, p)
        h.has("## You\n/plan add --json")
        h.has("▸ plan · 0/1")
        h.done("planner", "The plan.")
      end)

      -- 2. Cancel restores original command if prompt is empty, writes nothing.
      local before = #h.g.messages
      with_stubs(vim.ui, {
        input = function(_, cb) cb(nil) end,
      }, function()
        h.say("/plan")
        wait_for(function() return h.v:get_prompt_text() == "/plan" end, 1000, "prompt restored")
      end)
      assert_true(#h.g.messages == before, "nothing posted on cancel")

      -- 3. Whitespace in option answer is refused and restores prompt.
      h.notes = {}
      with_stubs(vim.ui, {
        select = function(items, _, cb) cb(items[1]) end,
        input = function(_, cb) cb("bad tag") end,
      }, function()
        h.say("/deploy")
        h.noted("cannot be empty or contain whitespace")
        wait_for(function() return h.v:get_prompt_text() == "/deploy" end, 1000, "restored on whitespace")
      end)
      assert_true(#h.g.messages == before, "nothing posted on bad option")

      -- 4. /clear during dialog aborts cleanly without sending.
      local pending_cb
      with_stubs(vim.ui, {
        input = function(_, cb) pending_cb = cb end,
      }, function()
        h.say("/plan")
        wait_for(function() return pending_cb ~= nil end, 1000, "dialog opened")
        h.v:clear()
        h.g = h.v.session
        pending_cb("stale input")
        vim.wait(40)
        assert_true(not h.g:is_busy(), "aborted after /clear")
      end)
    end)
  end)
end)

run_test("bot commands: completion, /help section, and token highlighting (including /about)", function()
  with_group(function(h)
    -- Completion includes valid Bot commands.
    local entries = completion.get_command_entries(h.g)
    local names = vim.tbl_map(function(e) return e.name end, entries)
    for _, name in ipairs({ "review", "plan", "fix", "verify" }) do
      assert_true(vim.tbl_contains(names, name), "missing command entry: " .. name)
    end

    -- Option name & choice completions for /review.
    local got
    completion.get_completions(h.g, "/review ", 0, 8, function(res) got = res.items end)
    assert_true(got and #got == 1 and got[1].label == "scope:", vim.inspect(got))
    completion.get_completions(h.g, "/review scope:", 0, 14, function(res) got = res.items end)
    local choice_labels = vim.tbl_map(function(i) return i.label end, got)
    assert_true(vim.deep_equal(choice_labels, { "uncommitted", "branch" }), vim.inspect(choice_labels))

    -- /help includes Bot commands section.
    local help = table.concat(channel_commands.help_lines(), "\n")
    assert_true(help:find("## Workflows and Bot commands", 1, true) ~= nil and help:find("/review", 1, true) ~= nil and help:find("/feature [provider:agent] input", 1, true) ~= nil and help:find("/fix", 1, true) ~= nil, help)

    -- Token highlighting recognizes built-in /about and custom commands (including - and digits),
    -- while group.is_command stays built-in only.
    with_stubs(config.options.commands, { ["my-cmd2"] = { agent = "dev", prompt = "x" } }, function()
      local toks = group_mod.tokens({ "/about hi", "/review scope:branch", "/my-cmd2 go" }, {})
      local cmds = vim.tbl_map(function(tok) return tok.kind .. ":" .. tok.line end, toks)
      assert_true(vim.deep_equal(cmds, { "command:1", "command:2", "command:3" }), vim.inspect(cmds))
      assert_true(group_mod.is_command("about") and not group_mod.is_command("review") and not group_mod.is_command("my-cmd2"), "is_command stays builtin only")
    end)
  end)
end)

run_test("action menu: lists context actions and answer commands, survives row shifts, and keeps actions when keymap is false", function()
  with_group(function(h)
    with_stubs(config.options, { default_provider = "mock_claude", review_provider = "mock_codex" }, function()
      vim.api.nvim_set_current_buf(h.v.buf)
      h.say("/add mock_claude:dev build it")
      h.wait_prompt("dev", 1)
      h.member("dev"):_on_event({ type = "assistant_delta", text = "<ack>Building it now.</ack>" })

      -- Running ack menu offers log, add instruction, cancel.
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## dev · #a1", "cW") > 0, h.text())
      local ack_ids
      with_stubs(vim.ui, {
        select = function(items, _, cb)
          ack_ids = vim.tbl_map(function(i) return i.id end, items)
          cb(nil)
        end,
      }, function()
        h.v:open_actions()
      end)
      assert_true(vim.tbl_contains(ack_ids, "log") and vim.tbl_contains(ack_ids, "cancel"), vim.inspect(ack_ids))

      h.done("dev", "Initial finding.")

      -- Answer menu offers log, goto_ack, ref, reply, recall, AND /fix #r1, /verify #r1!
      -- Also test that a disabled keymap (recall = false) hides hint but keeps action in menu,
      -- and that new messages arriving while the menu is open still act on the original block.
      with_stubs(config.options.keymaps, { recall = false }, function()
        h.v:render_now()
        vim.fn.cursor(1, 1)
        assert_true(vim.fn.search("^## dev · #r1", "cW") > 0, h.text())
        local title = h.v:_title_at_cursor()
        local hints = table.concat(h.v:_action_hints(title), " · ")
        assert_true(vim.startswith(hints, "\\m menu"), "menu hint comes first: " .. hints)
        assert_true(not hints:find("recall", 1, true), "disabled keymap hides hint: " .. hints)

        local ans_ids, deferred_cb, verify_item
        with_stubs(vim.ui, {
          select = function(items, _, cb)
            ans_ids = vim.tbl_map(function(i) return i.id end, items)
            verify_item = vim.iter(items):find(function(i) return i.id == "cmd:verify" end)
            deferred_cb = cb
          end,
        }, function()
          h.v:open_actions()
        end)
        assert_true(
          vim.tbl_contains(ans_ids, "goto_ack")
            and vim.tbl_contains(ans_ids, "recall")
            and vim.tbl_contains(ans_ids, "cmd:fix")
            and vim.tbl_contains(ans_ids, "cmd:verify"),
          vim.inspect(ans_ids)
        )

        -- Another message arrives while the menu is open (shifts buffer rows).
        h.say("intervening note")
        deferred_cb(verify_item)
        local vp = h.wait_prompt("reviewer", 1)
        assert_true(vp:find("Initial finding.", 1, true) ~= nil, "acted on original #r1: " .. vp)
        h.done("reviewer", "Verified.")
      end)
    end)
  end)
end)
