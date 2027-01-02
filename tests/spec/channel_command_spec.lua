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
    assert_true(#bot_commands.list_valid() == 9, "the defaults still work: four commands and five other workflows")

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

run_test("bot commands: execution, display, /tasks, <C-p>, restart, edit, recall, and unknown commands", function()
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

      -- Workflow Bot command: /review scope:branch -> displays command, agent gets expanded prompt.
      h.say("/review scope:branch check concurrency")
      local rp = h.wait_prompt("reader", 1)
      assert_true(rp:find("All changes since the merge base with the main branch\ncheck concurrency", 1, true) ~= nil, rp)
      h.has("## You\n/review scope:branch check concurrency")
      h.done("reader", "Found a race condition.")
      h.has("## Workflow Summary · #r1")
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

      -- /fix #r1 creates new dev with role:developer.
      h.say("/fix #r1")
      local fp = h.wait_prompt("dev", 1)
      assert_true(fp:find("Check each finding in the referenced answer against the code", 1, true) ~= nil, fp)
      assert_true(fp:find("Found a race condition.", 1, true) ~= nil, fp)
      assert_true(h.g.topics.dev.options and h.g.topics.dev.options.role == "developer", vim.inspect(h.g.topics.dev))
      h.has("## You\n/fix #r1")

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

      -- The menu of a running task offers log, add instruction, cancel.
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search("^## dev", "cW") > 0, h.text())
      local running_ids
      with_stubs(vim.ui, {
        select = function(items, _, cb)
          running_ids = vim.tbl_map(function(i) return i.id end, items)
          cb(nil)
        end,
      }, function()
        h.v:open_actions()
      end)
      assert_true(vim.tbl_contains(running_ids, "log") and vim.tbl_contains(running_ids, "cancel"), vim.inspect(running_ids))

      h.done("dev", "Initial finding.")

      -- Answer menu offers log, ref, reply, recall, AND /fix #r1, /verify #r1!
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
          vim.tbl_contains(ans_ids, "recall")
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

run_test("channel: /compact is not a channel command (use /handoff instead), while log /compact stays CLI", function()
  with_group(function(h)
    assert_true(not group_mod.is_command("compact"), "compact is not a channel command")
    assert_true(not bot_commands.is_reserved("compact"), "compact is not reserved for bot commands")
    assert_true(channel_commands.commands.compact == nil, "no compact handler in channel_commands")
    assert_true(require("huddle.relay").channel_compact == nil, "no channel_compact in relay")
    assert_true(require("huddle.view").compact == nil, "no compact method on View")

    local group_names = vim.tbl_map(function(e) return e.name end, completion.get_builtin_commands("group"))
    assert_true(not vim.tbl_contains(group_names, "compact"), "compact not in group completion")
    local help = table.concat(channel_commands.help_lines(), "\n")
    assert_true(help:find("/compact", 1, true) == nil, "compact not in channel /help")

    h.say("/add mock_claude one")
    h.wait_prompt("mock_claude#01", 1)
    h.done("mock_claude#01", "ONE")

    -- /compact in the channel is refused as an unknown command and does not alter the channel.
    local before = #h.g.messages
    h.notes = {}
    h.say("/compact keep api")
    h.noted("unknown command /compact")
    assert_true(h.v:get_prompt_text() == "/compact keep api", "prompt kept on refused /compact")
    assert_true(#h.g.messages == before and h.v.session == h.g, "channel unchanged")

    -- /compact in an agent's log buffer still goes verbatim to the agent CLI.
    local log = h.v._logs[h.g.members["mock_claude#01"]]
    vim.api.nvim_set_current_buf(log.buf)
    log:append_prompt_text("/compact keep api")
    log:submit()
    assert_true(h.wait_prompt("mock_claude#01", 2) == "/compact keep api", "log /compact stays CLI command")
  end)
end)

run_test("bot commands: each invalid setting is named and keeps the command out of the list", function()
  local function opts(opt) return { agent = "dev", prompt = "x", options = { opt } } end
  local cases = {
    { { workflow = 1, prompt = "x" }, "an invalid workflow" },
    { { workflow = "", prompt = "x" }, "an invalid workflow" },
    { { workflow = "nowhere", prompt = "x" }, "cannot use workflow nowhere" },
    { { prompt = "x" }, "must set either workflow or agent" },
    { { workflow = false, agent = false, prompt = "x" }, "must set either workflow or agent" },
    { { agent = 1, prompt = "x" }, "an invalid agent" },
    { { agent = "two words", prompt = "x" }, "an invalid agent" },
    { { agent = "dev", provider = "nobody", prompt = "x" }, "the unknown provider nobody" },
    { { agent = "dev", provider = 1, prompt = "x" }, "the unknown provider 1" },
    { { agent = "dev", role = "nothing", prompt = "x" }, "an invalid role" },
    { { agent = "dev", model = "two words", prompt = "x" }, "an invalid model" },
    { { agent = "dev", effort = 3, prompt = "x" }, "an invalid effort" },
    { { agent = "dev" }, "has no prompt" },
    { { agent = "dev", prompt = " \n" }, "has no prompt" },
    { { agent = "dev", prompt = "x", description = 1 }, "a description that is not a string" },
    { { agent = "dev", prompt = "x", answer = "yes" }, "an answer that is not a boolean" },
    { { agent = "dev", prompt = "x", options = "mode" }, "options that are not a list" },
    { opts("mode"), "option 1 has an invalid name" },
    { opts({ name = "Mode" }), "option 1 has an invalid name" },
    { opts({ name = "after" }), "cannot name an option after" },
    { { agent = "dev", prompt = "x", options = { { name = "a" }, { name = "a" } } }, "defines option a more than once" },
    { opts({ name = "a", choices = {} }), "option a has invalid choices" },
    { opts({ name = "a", choices = "b" }), "option a has invalid choices" },
    { opts({ name = "a", choices = { "b", { "c" } } }), "choice 2 must be a string or { name, text }" },
    { opts({ name = "a", choices = { "b c" } }), "cannot be empty or contain whitespace" },
    { opts({ name = "a", choices = { "" } }), "cannot be empty or contain whitespace" },
    { opts({ name = "a", choices = { "b", { "b", "B" } } }), "lists choice b more than once" },
    { opts({ name = "a", default = "" }), "an invalid default" },
    { opts({ name = "a", default = "b c" }), "an invalid default" },
    { opts({ name = "a", default = 1 }), "an invalid default" },
    { opts({ name = "a", choices = { "b" }, default = "c" }), 'default "c" is not in choices' },
    { { agent = "dev", prompt = "x", input = "text" }, "an input that is not a table" },
    { { agent = "dev", prompt = "x", input = { default = 1 } }, "an input default that is not a string" },
  }
  local good = { agent = "dev", prompt = "x", description = false, provider = false, effort = "HIGH", options = { { name = "a", choices = { "b" }, default = "b", required = true } } }
  for _, case in ipairs(cases) do
    with_stubs(config.options, { workflows = {}, commands = { thing = case[1], good = good } }, function()
      local cmd, err = bot_commands.get("thing")
      assert_true(cmd == nil and err:find("/thing", 1, true) and err:find(case[2], 1, true), case[2] .. " in: " .. tostring(err))
      local valid = vim.tbl_map(function(c) return c.name end, bot_commands.list_valid())
      assert_true(vim.deep_equal(valid, { "good" }), vim.inspect(valid))
    end)
  end
  with_stubs(config.options, { workflows = {}, commands = { good = good, Bad = good } }, function()
    assert_true(select(2, bot_commands.get("Bad")):find("an invalid name", 1, true) ~= nil, "name")
    assert_true(select(2, bot_commands.get("none")) == "there is no command /none", "no such command")
    assert_true(bot_commands.get("good").effort == "high", "efforts are in lower case")
    assert_true(#bot_commands.parse("good", "").missing == 0, "a default is enough for a required option")
  end)
end)

run_test("bot commands: options are read up to the first other word, once each, with either colon", function()
  with_stubs(config.options, { workflows = {}, commands = {
    go = { agent = "dev", options = { { name = "mode", choices = { "fast", "deep" } }, { name = "tag" } }, prompt = "{mode} {tag} {input}" },
  } }, function()
    local function parse(text)
      local parsed, err = bot_commands.parse("go", text)
      return parsed and { parsed.explicit, parsed.input } or err
    end
    local function is(text, want)
      local got = parse(text)
      assert_true(vim.deep_equal(got, want), text .. ": " .. vim.inspect(got))
    end
    is("  tag:v1   mode:deep  do  it ", { { tag = "v1", mode = "deep" }, "do  it" })
    is("mode：fast 做", { { mode = "fast" }, "做" })
    is("look mode:fast", { {}, "look mode:fast" })
    is("other:x mode:fast", { {}, "other:x mode:fast" })
    is("tag:a:b", { { tag = "a:b" }, "" })
    is("mode:fast\nmode:deep", "/go option mode: is given more than once")
    is("tag: v1", "/go option tag: needs a value right after the colon")
    is("mode： fast", "/go option mode: needs a value right after the colon")
  end)
end)

run_test("bot commands: the dialog asks for what is missing in order, and gives the command back if it ends early", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    with_stubs(config.options, { default_provider = "mock_claude", workflows = {}, commands = {
      deploy = {
        agent = "ops",
        options = {
          { name = "env", description = "Where", required = true, choices = { { "prod", "Production" }, "test" } },
          { name = "tag", required = true },
        },
        input = { description = "Notes", required = true },
        prompt = "TO {env} AT {tag}: {input}",
      },
    } }, function()
      local asked, answers
      local function take() return table.remove(answers, 1) or nil end
      with_stubs(vim.ui, {
        select = function(items, opts, cb)
          table.insert(asked, opts.prompt .. "|" .. table.concat(vim.tbl_map(opts.format_item, items), "|"))
          local pick = take()
          cb(pick and items[pick])
        end,
        input = function(opts, cb)
          table.insert(asked, opts.prompt)
          cb(take())
        end,
      }, function()
        local function run(text, with)
          asked, answers = {}, with
          h.say(text)
          assert_true(#asked == 0, "the dialog opens after the prompt is done")
        end
        -- false dismisses the dialog.
        for _, with in ipairs({ { false }, { 1, false }, { 1, " " }, { 1, "v1", false }, { 1, "v1", "  " } }) do
          local count = #with
          run("/deploy", with)
          wait_for(function() return #asked == count and h.v:get_prompt_text() == "/deploy" end, 1000, "command " .. count .. " given back")
        end
        run("/deploy tag:v0", { false })
        wait_for(function() return h.v:get_prompt_text() == "/deploy tag:v0" end, 1000, "with its options")
        assert_true(#h.g.messages == 0 and not h.g:is_busy(), "nothing is sent")

        run("/deploy", { 1, " v1 ", " be careful " })
        local prompt = h.wait_prompt("ops", 1)
        assert_true(prompt:find("TO Production AT v1: be careful", 1, true) ~= nil, prompt)
        assert_true(vim.deep_equal(asked, { "/deploy env — Where|prod — Production|test", "/deploy tag: ", "/deploy — Notes: " }), vim.inspect(asked))
        h.has("## You\n/deploy env:prod tag:v1 be careful")
        assert_true(h.v:get_prompt_text() == "", "the prompt stays empty")
        h.done("ops", "OK")

        -- It can turn out at the end that the command cannot run.
        h.notes = {}
        run("/deploy env:test tag:v2", { "ask @nobody and /add mock_codex:x\n/add mock_codex:y z" })
        h.noted("/deploy targets only ops")
        wait_for(function() return h.v:get_prompt_text() == "/deploy env:test tag:v2" end, 1000, "given back after an error")
        assert_true(#h.prompts.ops == 1 and not h.g.topics.y, "nothing is sent")
      end)

      -- What the user has typed meanwhile is not replaced.
      local later
      with_stubs(vim.ui, { input = function(_, cb) later = cb end }, function()
        h.say("/deploy env:test tag:v3")
        wait_for(function() return later end, 1000, "dialog")
        h.v:_set_prompt("my draft")
        later(nil)
        assert_true(h.v:get_prompt_text() == "my draft", h.v:get_prompt_text())
      end)
    end)
  end)
end)

---Run fn with a channel, and `choose(pattern, id, before)`: take an action from the menu of a title, after `before`.
local function with_menu(fn)
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    local function on(pattern)
      vim.api.nvim_set_current_buf(h.v.buf)
      h.v:render_now()
      vim.fn.cursor(1, 1)
      assert_true(vim.fn.search(pattern, "cW") > 0, "missing: " .. pattern .. "\nin:\n" .. h.text())
    end
    local function choose(pattern, id, before)
      on(pattern)
      local label
      with_stubs(vim.ui, { select = function(items, opts, cb)
        local item = vim.iter(items):find(function(i) return i.id == id end)
        assert_true(item, "no " .. id .. " in " .. vim.inspect(vim.tbl_map(function(i) return i.id end, items)))
        label = opts.format_item(item)
        if before then before() end
        cb(item)
      end }, function() vim.api.nvim_feedkeys(vim.keycode("<localleader>m"), "xt", false) end)
      return assert(label, "the menu opens")
    end
    local columns = vim.o.columns
    vim.o.columns = 160
    local ok, err = pcall(fn, h, choose, on)
    vim.o.columns = columns
    if vim.api.nvim_win_get_config(0).relative ~= "" then vim.api.nvim_win_close(0, true) end
    vim.cmd("silent! only")
    assert_true(ok, tostring(err))
  end)
end

run_test("action menu: the actions of an answer do what their keys do", function()
  with_menu(function(h, choose)
    h.say("/add mock_claude:a first question")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b second question")
    h.wait_prompt("b", 1)
    h.done("b", "ANSWER B")
    h.done("a", "ANSWER A")

    local label = choose("^## b · #r1", "log")
    assert_true(vim.api.nvim_get_current_buf() == h.v._logs[h.member("b")].buf, "the log of b")
    assert_true(label == "↵  log", label)

    label = choose("^## a · #r2", "thread")
    assert_true(require("huddle.windows").pane() == "thread" and vim.api.nvim_get_current_buf() == h.v._logs[h.member("a")].buf, "the log of a in a split")
    assert_true(label == "o  thread", label)
    vim.cmd("close")

    choose("^## a · #r2", "question")
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local at = vim.api.nvim_buf_get_lines(0, row - 1, row + 1, false)
    assert_true(at[1]:find("^## You") and at[2]:find("first question", 1, true), vim.inspect(at))

    h.v:_set_prompt("see")
    choose("^## b · #r1", "ref")
    assert_true(h.v:get_prompt_text() == "see #r1 " and h.v:is_cursor_in_prompt(), h.v:get_prompt_text())
    vim.cmd("stopinsert")
    h.v:clear_prompt()

    choose("^## b · #r1", "reply")
    assert_true(vim.bo.filetype == "huddle-reply", "a window for the reply")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "go on" })
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
    vim.cmd("stopinsert")
    assert_true(h.wait_prompt("b", 2):find("go on", 1, true) ~= nil and vim.bo.filetype ~= "huddle-reply", "the reply is sent")
    h.done("b", "MORE")
  end)
end)

run_test("action menu: a running task can be added to or cancelled, and a failed one tried again", function()
  with_menu(function(h, choose)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    local label = choose("^## a", "reply")
    assert_true(label:find("add instruction", 1, true) and vim.bo.filetype == "huddle-reply", label)
    local title = vim.api.nvim_win_get_config(0).title[1][1]
    assert_true(title:find("add to", 1, true) ~= nil, title)
    vim.api.nvim_win_close(0, true)
    vim.cmd("stopinsert")
    vim.wait(20)

    local cancelled = 0
    h.member("a").driver.cancel = function() cancelled = cancelled + 1 end
    choose("^## a", "cancel")
    assert_true(cancelled == 1, "the CLI is told")
    h.finish.a(nil, { stop_reason = "cancelled" })
    wait_for(function() return not h.running("a") end, 1000, "cancelled")

    choose("^## a", "retry")
    assert_true(h.wait_prompt("a", 2):find("one", 1, true) ~= nil, "sent again")
    h.done("a", "DONE")
    h.has("DONE")
  end)
end)

run_test("action menu: a task of an earlier run of Neovim is resumed", function()
  with_menu(function(h, choose)
    h.say("/add mock_claude:a unfinished business")
    h.wait_prompt("a", 1)
    reopen(h)
    local label = choose("^## a", "retry")
    assert_true(label:find("resume", 1, true) ~= nil, label)
    assert_true(h.wait_prompt("a", 1):find("unfinished business", 1, true) ~= nil, "goes on")
    h.done("a", "DONE")
  end)
end)

run_test("action menu: a queued message can be edited, sent now, or recalled", function()
  with_menu(function(h, choose)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.v:_set_prompt("draft")
    h.go_on("@a queued words")
    local queued = h.last_user()
    local title = "^## You.*\\n@a queued words"
    choose(title, "edit")
    assert_true(h.v._edit and h.v._edit.msg == queued and h.v:get_prompt_text() == "@a queued words", h.v:get_prompt_text())
    h.v:_end_edit()

    local steered
    local driver = h.member("a").driver
    driver.can_steer = function() return true end
    driver.joins_channel_turn = driver.can_steer
    driver.steer = function(_, text) steered = text return true end
    choose(title, "send_now")
    assert_true(steered and steered:find("queued words", 1, true) ~= nil and #h.g._tasks == 1, "added to the turn: " .. tostring(steered))
    h.done("a", "BOTH")

    h.go_on("@a take this back")
    h.wait_prompt("a", 2)
    h.done("a", "UNWANTED")
    choose("^## a · #r2", "recall")
    h.lacks("UNWANTED")
    h.has("BOTH")
  end)
end)

run_test("action menu: the steps of a workflow open, and all of it can be cancelled", function()
  with_menu(function(h, choose, on)
    with_stubs(config.options, { default_provider = "mock_claude", commands = {}, workflows = {
      two = { steps = { { agent = "first", prompt = "1 {goal}" }, { agent = "second", prompt = "2 {goal}" } } },
    } }, function()
      h.say("/two things")
      h.wait_prompt("first", 1)
      h.done("first", "FIRST ANSWER")
      h.wait_prompt("second", 1)
      h.lacks("FIRST ANSWER")
      assert_true(choose("first.*Done", "toggle"):find("answer", 1, true) ~= nil, "label")
      h.has("FIRST ANSWER")
      assert_true(choose("first.*Done", "toggle"):find("fold", 1, true) ~= nil, "label")
      h.lacks("FIRST ANSWER")

      local cancelled = 0
      h.member("second").driver.cancel = function() cancelled = cancelled + 1 end
      choose("two · 1/2", "cancel_run")
      assert_true(cancelled == 1, "the running step is told")
      h.finish.second(nil, { stop_reason = "cancelled" })
      wait_for(function() return not h.g:is_busy() end, 1000, "the workflow is over")
      on("two · 2/2 · cancelled")
      local ids = vim.tbl_map(function(a) return a.id end, h.v:_title_actions(h.v:_title_at_cursor(), true))
      assert_true(not vim.tbl_contains(ids, "cancel_run"), vim.inspect(ids))
    end)
  end)
end)

run_test("action menu: a choice that does not fit any more does nothing but say so", function()
  with_menu(function(h, choose)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b two")
    h.wait_prompt("b", 1)
    local cancelled = 0
    for _, name in ipairs({ "a", "b" }) do
      h.member(name).driver.cancel = function() cancelled = cancelled + 1 end
    end
    h.notes = {}
    choose("^## a", "cancel", function() h.done("a", "QUICK") end)
    h.noted("action is no longer available: cancel")

    h.notes = {}
    choose("^## b", "cancel", function() h.v:set_focus("a") end)
    h.noted("that message is no longer available")
    h.v:set_focus(nil)

    h.notes = {}
    local session = h.g
    choose("^## a · #r1", "recall", function()
      h.v:clear()
      h.g = h.v.session
    end)
    vim.wait(20)
    assert_true(h.g ~= session and cancelled == 0 and not table.concat(h.notes, "\n"):find("no longer", 1, true), "nothing happens after /clear: " .. vim.inspect(h.notes))

    -- There is no title in the prompt.
    h.notes = {}
    h.v:focus_prompt(false)
    with_stubs(vim.ui, { select = function() error("no menu here") end }, function() h.v:open_actions() end)
    h.noted("move the cursor to a message or answer title")
  end)
end)
