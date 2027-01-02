---Boundary tests for huddle.config and huddle.health diagnostics.
local t = require("helpers")
local config = require("huddle.config")
local health = require("huddle.health")
local skills = require("huddle.skills")

local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

run_test("config: get_provider falls back to default_provider and command_source handles false overrides", function()
  local ref = config.options
  local orig_default = ref.default_provider
  local orig_commands = ref.commands
  local orig_workflows = ref.workflows

  with_stubs(config.options, {
    default_provider = "mock_claude",
    commands = { review = { description = "custom", workflow = "review", prompt = "{input}" }, feature = false },
    workflows = { review = config.defaults.workflows.review, feature = config.defaults.workflows.feature, plan = config.defaults.workflows.plan },
  }, function()
    local name1, cfg1 = config.get_provider(nil)
    local name2, cfg2 = config.get_provider("")
    local name3, cfg3 = config.get_provider("mock_codex")
    assert_true(name1 == "mock_claude" and cfg1 == config.options.providers.mock_claude, vim.inspect({ name1, cfg1 }))
    assert_true(name2 == "mock_claude" and cfg2 == config.options.providers.mock_claude, vim.inspect({ name2, cfg2 }))
    assert_true(name3 == "mock_codex" and cfg3 == config.options.providers.mock_codex, vim.inspect({ name3, cfg3 }))

    -- commands.<wf> = false hides workflow of the same name from command_source and command_names
    assert_true(config.command_source("review") == "command", "explicit command wins")
    assert_true(config.command_source("plan") == "workflow", "workflow is a command")
    assert_true(config.command_source("feature") == nil, "commands.feature = false hides workflow")
    assert_true(vim.deep_equal(config.command_names(), { "plan", "review" }), vim.inspect(config.command_names()))
  end)

  assert_true(rawequal(config.options, ref), "config.options table identity must be preserved")
  assert_true(ref.default_provider == orig_default and ref.commands == orig_commands and ref.workflows == orig_workflows, "config.options fields restored in place")
end)

run_test("health.check: reports invalid entries, delegate limits, shadowed workflows, and broken skill links", function()
  local ref = config.options
  local orig_roles, orig_workflows, orig_commands, orig_delegate = ref.roles, ref.workflows, ref.commands, ref.delegate
  local warns, errors = {}, {}

  with_stubs(config.options, {
    roles = vim.tbl_extend("force", vim.deepcopy(config.defaults.roles), { [1] = { instructions = "nameless" } }),
    workflows = vim.tbl_extend("force", vim.deepcopy(config.defaults.workflows), {
      bad_type = "oops",
      shadowed = { steps = { { agent = "a", prompt = "{goal}" } } },
    }),
    commands = vim.tbl_extend("force", vim.deepcopy(config.defaults.commands), {
      shadowed = { description = "does something else", agent = "dev", prompt = "{input}" },
    }),
    delegate = { providers = "not-a-list", max_rounds = 0, max_tasks = -2 },
  }, function()
    with_stubs(skills, {
      status = function()
        return { { skill = "huddle-role", status = "broken", path = "/tmp/broken", adapters = { "claude" } } }
      end,
    }, function()
      with_stubs(vim.health, {
        start = function() end,
        ok = function() end,
        info = function() end,
        warn = function(m) warns[#warns + 1] = m end,
        error = function(m) errors[#errors + 1] = m end,
      }, health.check)
    end)
  end)

  assert_true(rawequal(config.options, ref), "config.options table identity must be preserved")
  assert_true(ref.roles == orig_roles and ref.workflows == orig_workflows and ref.commands == orig_commands and ref.delegate == orig_delegate, "config.options fields restored in place")

  local w = table.concat(warns, "\n")
  local e = table.concat(errors, "\n")
  assert_true(w:find("invalid entry in roles: %[1%] has no name") ~= nil, w)
  assert_true(w:find("invalid entry in workflows: bad_type has to be a table or false", 1, true) ~= nil, w)
  assert_true(w:find("the workflow shadowed cannot be run", 1, true) ~= nil, w)
  assert_true(w:find("bundled skill 'huddle-role' has a broken link", 1, true) ~= nil, w)
  assert_true(e:find("delegate.max_rounds has to be a positive integer", 1, true) ~= nil, e)
  assert_true(e:find("delegate.max_tasks has to be a positive integer", 1, true) ~= nil, e)
  assert_true(e:find("delegate.providers has to be a list of provider names", 1, true) ~= nil, e)
end)

run_test("health: invalid role overrides report the first provider in name order and blink status is detected", function()
  local errors, oks, warns = {}, {}, {}
  local has = vim.fn.has
  with_stubs(config.options, {
    roles = { broken = { providers = { zebra = 1, alpha = "bad" } } },
    completion = { enabled = true },
  }, function()
    with_stubs(package.loaded, { ["blink.cmp"] = {} }, function()
      with_stubs(vim.fn, { has = function(name) return name == "nvim-0.13" and 0 or has(name) end }, function()
        with_stubs(vim.health, {
          start = function() end, info = function() end,
          ok = function(msg) oks[#oks + 1] = msg end,
          warn = function(msg) warns[#warns + 1] = msg end,
          error = function(msg) errors[#errors + 1] = msg end,
        }, health.check)
      end)
    end)
  end)
  assert(vim.tbl_contains(errors, "the role broken has invalid provider settings for alpha"), vim.inspect(errors))
  assert(table.concat(oks):find("blink.cmp loaded", 1, true))
  assert(table.concat(warns):find("Tested against Neovim 0.13+", 1, true))
end)
