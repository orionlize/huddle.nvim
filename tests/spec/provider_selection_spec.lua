---Where providers that are deselected with `:Huddle provider`, or cannot be started, are left out, and where they can
---still be named. `commands_spec` has the picker itself and what stands in for the default.
local t = require("helpers")
local bc = require("huddle")
local commands = require("huddle.commands")
local completion = require("huddle.completion")
local config = require("huddle.config")
local relay = require("huddle.relay")
local state = require("huddle.state")
local util = require("huddle.util")
local view = require("huddle.view")

local assert_true = t.assert_true
local wait_for = t.wait_for
local with_stubs = t.with_stubs

local MISSING = { adapter = "codex", cmd = { "huddle-no-such-cli" } }

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function has(text, part)
  assert_true(type(text) == "string" and text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin:\n" .. tostring(text))
end

---Run fn(h) with the three mock providers only. `h.notes` has what is told, and `h.picks` the menus that were opened.
local function test(name, fn)
  t.run_test("provider selection: " .. name, function()
    local all = config.options.providers
    local h = { notes = {}, picks = {} }
    local ok, err = pcall(with_stubs, config.options, {
      providers = { mock_agy = all.mock_agy, mock_claude = all.mock_claude, mock_codex = all.mock_codex },
      default_provider = "mock_agy",
    }, function()
      with_stubs(util, { notify = function(m, level) table.insert(h.notes, { m, level }) end }, function()
        with_stubs(vim.ui, { select = function(items, opts, cb)
          table.insert(h.picks, { labels = vim.tbl_map(opts.format_item or tostring, items), choose = function(i) cb(items[i], i) end })
        end }, function() fn(h) end)
      end)
    end)
    state.set_disabled_providers({})
    assert_true(ok, tostring(err))
  end)
end

---The labels that are offered at the end of a line in a channel.
local function offered(group, line)
  local out
  completion.get_completions(group, line, 0, #line, function(r) out = r.items end)
  return vim.tbl_map(function(i) return i.label end, assert(out, "no answer for " .. line))
end

---The transcript, and the lines that are only drawn.
local function drawn(h)
  local out = { h.text() }
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(h.v.buf, -1, 0, -1, { details = true })) do
    for _, line in ipairs(mark[4].virt_lines or {}) do
      out[#out + 1] = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, line))
    end
  end
  return table.concat(out, "\n")
end

test("a channel recommends only the selected ones, and takes the others by name", function()
  t.with_group(function(h)
    has(drawn(h), "/add mock_agy add an agent · /add mock_agy:name")
    eq(offered(h.g, "/add mock_"), { "mock_agy", "mock_claude", "mock_codex" })

    state.set_disabled_providers({ "mock_agy" })
    h.v:render_now()
    local card = drawn(h)
    has(card, "/add mock_claude add an agent · /add mock_claude:name")
    assert_true(not card:find("mock_agy", 1, true), card)
    eq(offered(h.g, "/add mock_"), { "mock_claude", "mock_codex" })
    eq(offered(h.g, "/add mock_claude,"), { "mock_codex" }, "after the first one")
    local ok, err = h.g:send_prompt("/add nobody look")
    assert_true(not ok, "no such provider")
    has(err, "no such provider: nobody. Use /add mock_claude|mock_codex, with")

    h.say("/add mock_agy:named go on")
    has(h.wait_prompt("named", 1), "go on")
    eq(h.g.topics.named.provider, "mock_agy", "provider of the agent")
    h.done("named", "ONE")
    -- An agent that is there stays on its provider.
    h.say("@named and more")
    has(h.wait_prompt("named", 2), "and more")
    h.done("named", "TWO")
  end)
end)

test("a chat and a session of a deselected one open if it is named", function(h)
  state.set_disabled_providers({ "mock_claude" })
  vim.cmd("Huddle chat mock_claude")
  local v = assert(view.get(vim.api.nvim_get_current_buf()))
  eq(v.session.provider_name, "mock_claude")
  vim.api.nvim_buf_delete(v.buf, { force = true })
  local opened
  with_stubs(view, { get = function() end, open = function(opts) opened = opts end }, function() commands.resume("mock_claude", "some-id") end)
  eq({ opened.provider, opened.load_session_id }, { "mock_claude", "some-id" })
  eq(h.notes, {}, "nothing to tell")
end)

test("resume asks only about the selected ones", function(h)
  state.set_disabled_providers({ "mock_claude" })
  with_stubs(view, { get = function() end }, function()
    commands.resume()
    eq(h.picks[1].labels, { "mock_agy", "mock_codex" })
    h.picks[1].choose(nil)
  end)
  eq(vim.fn.getcompletion("Huddle resume mock_", "cmdline"), { "mock_agy", "mock_codex" })
  eq(vim.fn.getcompletion("Huddle provider mock_", "cmdline"), { "mock_agy", "mock_claude", "mock_codex" }, "to select it again")
end)

test("a new chat tells that the default cannot be started, but not that the user has deselected it", function(h)
  local function open()
    h.notes = {}
    local v = assert(bc.open({}))
    vim.api.nvim_buf_delete(v.buf, { force = true })
    return v._provider_name
  end
  eq({ open(), h.notes }, { "mock_agy", {} }, "the default")
  state.set_disabled_providers({ "mock_agy" })
  eq({ open(), h.notes }, { "mock_claude", {} }, "deselected")
  config.options.providers.mock_agy = MISSING
  eq({ open(), h.notes }, { "mock_claude", {} }, "deselected and not installed")
  state.set_disabled_providers({})
  eq(open(), "mock_claude", "not installed")
  eq(#h.notes, 1, "told")
  has(h.notes[1][1], "mock_agy cannot be started (see :checkhealth huddle); using mock_claude")
  eq(h.notes[1][2], vim.log.levels.WARN)
end)

test("a review goes to another one if that of the options is not installed", function(h)
  local v = bc.open({ provider = "mock_agy" })
  v.session.blocks = { { id = "u", kind = "user", text = "Q" }, { id = "a", kind = "assistant", text = "A" } }
  config.options.providers.third = vim.deepcopy(config.options.providers.mock_codex)
  local opened = {}
  with_stubs(config.options, { review_provider = "mock_claude" }, function()
    with_stubs(view, { open = function(opts) table.insert(opened, opts.provider) end }, function()
      relay.review()
      eq({ opened, #h.picks }, { { "mock_claude" }, 0 }, "installed")
      config.options.providers.mock_claude = MISSING
      relay.review()
      eq(#opened, 1, "not without asking, if there are several")
      eq(h.picks[1].labels, { "mock_codex", "third" })
      h.picks[1].choose(2)
      eq(opened[2], "third")

      state.set_disabled_providers({ "third" })
      relay.review()
      eq({ opened[3], #h.picks }, { "mock_codex", 1 }, "the only one")
      state.set_disabled_providers({ "third", "mock_codex" })
      h.notes = {}
      relay.review()
      eq({ #opened, #h.picks }, { 3, 1 }, "none is left")
      has(h.notes[1][1], "select one with :Huddle provider")
    end)
  end)
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

test("a lead cannot add a worker on a deselected one, and is told which there are", function()
  t.with_group(function(h)
    local function block(provider)
      return "```huddle-delegate\n" .. vim.json.encode({ tasks = { { new = true, provider = provider, task = "BUILD IT" } } }) .. "\n```"
    end
    h.say("/delegate @mock_codex GOAL")
    h.wait_prompt("lead#01", 1)
    -- The lead knows of it from its prompt, but the user has changed the selection since.
    state.set_disabled_providers({ "mock_claude" })
    h.done("lead#01", block("mock_claude"))
    local correction = h.wait_prompt("lead#01", 2)
    has(correction, 'the user has deselected "mock_claude"; choose from ')
    local choices = correction:match('has deselected "mock_claude"; choose from ([%w_, ]+)')
    local names = vim.split(choices, ", ", { plain = true })
    table.sort(names)
    eq(names, { "mock_agy", "mock_codex" })
    assert_true(not h.g.topics["mock_claude#01"] and #h.g:topic_names() == 1, "no worker is added")
    h.done("lead#01", block("mock_agy"))
    has(h.wait_prompt("mock_agy#01", 1), "BUILD IT")
    h.done("mock_agy#01", "BUILT")
    h.wait_prompt("lead#01", 3)
    h.done("lead#01", "ALL DONE")
  end)
end)

test("the picker marks those that cannot be started, and a selection without any other is a warning", function(h)
  config.options.providers.mock_agy = MISSING
  config.options.providers.mock_codex = MISSING
  vim.cmd("Huddle provider")
  eq(h.picks[1].labels, { "Save", "[x] mock_agy (cannot be started)", "[x] mock_claude", "[x] mock_codex (cannot be started)" })
  h.picks[1].choose(3)
  wait_for(function() return h.picks[2] end, 1000, "the picker again")
  eq(h.picks[2].labels[3], "[ ] mock_claude")
  h.picks[2].choose(1)
  eq(config.selected_providers(), { "mock_agy", "mock_codex" }, "it is saved all the same")
  eq(h.notes, { { "selected providers: mock_agy, mock_codex; none of them can be started (see :checkhealth huddle)", vim.log.levels.WARN } })

  vim.cmd("Huddle provider mock_claude mock_codex")
  eq(h.notes[2], { "selected providers: mock_claude, mock_codex; new chats use mock_claude", vim.log.levels.INFO })
end)

test("without any provider there is nothing to select", function(h)
  state.set_disabled_providers({ "mock_agy" })
  with_stubs(config.options, { providers = {} }, function()
    vim.cmd("Huddle provider")
    vim.cmd("Huddle provider mock_agy")
  end)
  eq(h.notes, { { "no providers configured", vim.log.levels.ERROR }, { "no providers configured", vim.log.levels.ERROR } })
  eq(#h.picks, 0, "menus")
  eq(state.get_disabled_providers(), { "mock_agy" }, "what was saved")
end)

test("a saved selection that is damaged counts as none, and the next one is saved", function()
  vim.fn.mkdir(util.state_dir(), "p")
  local path = util.state_dir() .. "/state.json"
  local everyone = { "mock_agy", "mock_claude", "mock_codex" }
  for _, damaged in ipairs({ "mock_agy", 7, true, { mock_agy = true }, { nested = { "mock_agy" } } }) do
    vim.fn.writefile({ vim.json.encode({ last_models = { mock_codex = "kept" }, disabled_providers = damaged }) }, path)
    state._reset_cache()
    eq(config.selected_providers(), everyone, vim.inspect(damaged))
    eq(config.get_provider(), "mock_agy", vim.inspect(damaged))
    vim.cmd("Huddle provider mock_codex")
    state._reset_cache()
    eq(config.selected_providers(), { "mock_codex" }, "saved after " .. vim.inspect(damaged))
    eq(state.get_last_model("mock_codex"), "kept", "the rest of the file")
  end
  -- A name that is no name does not hide the others.
  vim.fn.writefile({ vim.json.encode({ disabled_providers = { 1, "mock_agy", vim.NIL } }) }, path)
  state._reset_cache()
  eq(config.selected_providers(), { "mock_claude", "mock_codex" })
end)

test("checkhealth tells what is selected", function()
  local function infos()
    local out = {}
    local function ignore() end
    with_stubs(vim.health, { start = ignore, ok = ignore, warn = ignore, error = ignore, info = function(m) out[#out + 1] = m end }, require("huddle.health").check)
    return table.concat(out, "\n")
  end
  has(infos(), "selected providers: mock_agy, mock_claude, mock_codex (change with :Huddle provider)")
  state.set_disabled_providers({ "mock_claude" })
  has(infos(), "selected providers: mock_agy, mock_codex (change with :Huddle provider)")
end)

test("workflow steps keep a provider of their own, and env reaches the CLIs of that workflow only", function(told)
  config.options.providers.mock_codex = vim.tbl_extend("force", config.options.providers.mock_codex, { env = { KEPT = "1", MODE = "chat" } })
  with_stubs(config.options, { default_provider = "mock_codex", commands = {}, workflows = {
    flow = {
      provider = "mock_claude",
      env = { MODE = "flow", ADDED = "2" },
      steps = { { agent = "named", provider = "mock_codex", prompt = "ONE {goal}" }, { agent = "free", prompt = "TWO {goal}" } },
    },
    plain = { steps = { { agent = "other", provider = "mock_codex", prompt = "{goal}" } } },
    fixed = { provider = "mock_claude", steps = { { agent = "tuned", model = "opus", prompt = "{goal}" } } },
  } }, function()
    t.with_group(function(h)
      state.set_disabled_providers({ "mock_codex", "mock_claude" })
      local function env_of(name)
        return h.member(name).driver._opts.env
      end
      h.say("/flow it")
      has(h.wait_prompt("named", 1), "ONE it")
      eq({ h.member("named").provider_name, env_of("named") }, { "mock_codex", { KEPT = "1", MODE = "flow", ADDED = "2" } }, "named")
      h.done("named", "FIRST")
      has(h.wait_prompt("free", 1), "TWO it")
      eq({ h.member("free").provider_name, env_of("free") }, { "mock_agy", { MODE = "flow", ADDED = "2" } }, "the provider of the workflow is deselected")
      h.done("free", "SECOND")

      h.say("/plain it")
      h.wait_prompt("other", 1)
      eq(env_of("other"), { KEPT = "1", MODE = "chat" }, "another workflow")
      h.done("other", "THIRD")
      h.say("/add mock_codex:own it")
      h.wait_prompt("own", 1)
      eq(env_of("own"), { KEPT = "1", MODE = "chat" }, "an agent of the channel")
      h.done("own", "FOURTH")

      -- A model is only for its own provider.
      local messages = #h.g.messages
      told.notes = {}
      h.say("/fixed it")
      wait_for(function() return h.v:get_prompt_text() == "/fixed it" end, 1000, "refused")
      has(told.notes[1][1], "no provider can be started for tuned (see :checkhealth huddle and :Huddle provider)")
      assert_true(#h.g.messages == messages and not h.prompts.tuned, "nothing is sent")
    end)
  end)
end)
