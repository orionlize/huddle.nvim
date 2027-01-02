---Each part of the compound conditions in what the user types and answers: permission, bot commands, :Huddle, completion,
---and handoffs.
local t = require("helpers")
local bot_commands = require("huddle.bot_commands")
local commands = require("huddle.commands")
local completion = require("huddle.completion")
local config = require("huddle.config")
local drivers = require("huddle.drivers")
local permission = require("huddle.permission")
local relay = require("huddle.relay")
local util = require("huddle.util")
local view_mod = require("huddle.view")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_stubs = t.with_stubs

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function has(text, part)
  assert_true(type(text) == "string" and text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin: " .. tostring(text))
end

local function drain()
  local done = false
  vim.schedule(function() done = true end)
  wait_for(function() return done end, 1000, "scheduled callbacks")
end

---Run fn with vim.ui and util.notify recorded.
local function with_ui(fn)
  local ui = { selects = {}, inputs = {}, notes = {} }
  with_stubs(vim.ui, {
    select = function(items, opts, cb)
      table.insert(ui.selects, { items = items, labels = vim.tbl_map(opts.format_item or tostring, items), prompt = opts.prompt, choose = function(i) cb(items[i], i) end })
    end,
    input = function(opts, cb) table.insert(ui.inputs, { prompt = opts.prompt, default = opts.default, answer = cb }) end,
  }, function()
    with_stubs(util, { notify = function(m) table.insert(ui.notes, m) end }, function() fn(ui) end)
  end)
end

-- Permission -----------------------------------------------------------------------------------------------------------

---Ask these questions, and return what the session is answered with.
local function ask(ui, questions)
  local out = {}
  permission.respond({
    pending_permissions = { { is_question = true, questions = questions } },
    resolve_permission = function(_, _, option) table.insert(out, option or false) end,
  }, "select")
  return out, ui
end

run_test("questions: labels, numbers, and answers use the best name that there is", function()
  with_ui(function(ui)
    local out = ask(ui, {
      { question = "Which?", header = "H", options = { { label = "L", name = "N", value = "v1", description = "why" }, { name = "N2", value = "v2", description = "" }, { value = 3 }, { description = 7 } } },
      { header = "Only header", options = { { label = "L", value = "v" } } },
      { options = { { name = "N", value = "v" } } },
      { id = "raw", options = { { value = false } } },
      { id = "none", options = { { label = "no value" } } },
    })
    eq(ui.selects[1].labels, { "L — why", "N2", "3", "" })
    eq(ui.selects[1].prompt, "[1/5] Which?")
    for i = 1, 5 do ui.selects[i].choose(1) end
    eq({ ui.selects[2].prompt, ui.selects[3].prompt }, { "[2/5] Only header", "[3/5] Question 3" })
    eq(out, { { optionId = "answer", name = "L; L; N; false; no value", answers = { ["Which?"] = "v1", q2 = "v", q3 = "v", raw = false, none = "no value" } } })
  end)
end)

run_test("questions: several choices need as many as the question says", function()
  with_ui(function(ui)
    local options = { { label = "A", name = "x", value = 1 }, { name = "B", value = 2 }, { value = 3 }, { label = "D" } }
    local out = ask(ui, { { id = "m", question = "Pick", is_multi_select = true, required = true, options = options } })
    eq({ ui.selects[1].prompt, ui.selects[1].labels }, { "Pick (selected: 0)", { "[ ] A", "[ ] B", "[ ] 3", "[ ] D", "✓ Done (0 selected)" } })
    ui.selects[1].choose(5)
    eq(ui.notes, { "please select at least 1 option(s)" })
    for i = 1, 4 do ui.selects[i + 1].choose(i) end
    eq({ ui.selects[6].prompt, ui.selects[6].labels[1], ui.selects[6].labels[5] }, { "Pick (selected: 4)", "[x] A", "✓ Done (4 selected)" })
    ui.selects[6].choose(5)
    eq(out, { { optionId = "answer", name = "A, B, 3, D", answers = { m = { 1, 2, 3, "D" } } } })

    out = ask(ui, { { id = "m", is_multi_select = true, options = options } })
    ui.selects[7].choose(5)
    eq(out, { { optionId = "answer", name = "(none)", answers = { m = {} } } }, "none is enough if it is not required")
    for _, none in ipairs({ {}, "no list" }) do
      out = ask(ui, { { id = "m", is_multi_select = true, options = none } })
      ui.inputs[#ui.inputs].answer("free")
      eq(out[1].answers, { m = "free" }, "without choices, it is a text")
    end
    ui.inputs = {}
    out = ask(ui, { { id = "m", is_multi_select = true, options = {} } })
    ui.inputs[1].answer("free")
    eq(out[1].answers, { m = "free" }, "without choices, it is a text")
    out = ask(ui, { { id = "m", is_multi_select = true, is_other = true, options = options } })
    ui.selects[8].choose(5)
    ui.inputs[2].answer(nil)
    ui.selects[9].choose(5)
    ui.inputs[3].answer(" own ")
    eq(ui.selects[10].labels[6], "✓ Done (1 selected)", "a dismissed text does not count")
    ui.selects[10].choose(6)
    eq(out[1].answers, { m = { " own " } })
  end)
end)

run_test("questions: a choice without a value is answered with its label or name, or else an empty text", function()
  with_ui(function(ui)
    local options = { { label = "L", name = "N" }, { name = "N" }, { description = "only this" } }
    for i, want in ipairs({ "L", "N", "" }) do
      local out = ask(ui, { { id = "one", options = options } })
      ui.selects[#ui.selects].choose(i)
      eq(out[1].answers, { one = want })
      out = ask(ui, { { id = "many", is_multi_select = true, options = options } })
      ui.selects[#ui.selects].choose(i)
      ui.selects[#ui.selects].choose(4)
      eq(out[1].answers, { many = { want } })
    end
  end)
end)

run_test("permission: a choice in the picker is the answer, and only the last one asks for a reason", function()
  with_ui(function(ui)
    local options = { { optionId = "a", kind = "allow_once" }, { optionId = "r", kind = "reject_once" } }
    local out = {}
    local function respond(opts)
      permission.respond({ pending_permissions = { { options = opts, perm_state = "pending", tool_call = {} } }, resolve_permission = function(_, _, o) out[#out + 1] = o or false end }, "select")
    end
    for i = 1, 4 do
      respond(options)
      ui.selects[i].choose(i)
      eq({ #out, #ui.inputs }, { math.min(i, 2), i >= 3 and 1 or 0 }, "choice " .. i)
    end
    eq(out, options)
    respond(nil)
    eq({ out[3], #ui.selects }, { false, 4 }, "a request without options is cancelled")
  end)
end)

run_test("questions: typed values keep their limits, and only optional ones can be empty", function()
  with_ui(function(ui)
    local function typed(question, text)
      local first = #ui.inputs + 1
      local out = ask(ui, { vim.tbl_extend("force", { id = "x" }, question) })
      local default = ui.inputs[first].default
      ui.inputs[first].answer(text)
      return out[1] and { out[1].answers.x, out[1].name } or "again", default
    end
    eq({ typed({ default = 5 }, "a") }, { { "a", "a" }, "5" })
    eq({ typed({ default = false }, "a") }, { { "a", "a" }, "false" })
    eq({ typed({ question = "Q" }, "") }, { { "", "" } }, "an empty text is an answer")
    eq(typed({ required = false }, ""), { nil, "Answered" })
    eq(typed({ required = false }, "a"), { "a", "a" })
    for _, kind in ipairs({ "integer", "number" }) do
      eq(typed({ value_type = kind, required = false }, " "), { nil, "Answered" }, kind)
      eq(typed({ value_type = kind, required = false }, "7"), { 7, "7" }, kind)
      eq(typed({ value_type = kind }, ""), "again", kind)
      eq(typed({ value_type = kind, minimum = 1, maximum = 3 }, "1"), { 1, "1" }, kind)
      eq(typed({ value_type = kind, minimum = 1, maximum = 3 }, "3"), { 3, "3" }, kind)
      eq(typed({ value_type = kind, minimum = 1 }, "0"), "again", kind)
      eq(typed({ value_type = kind, maximum = 3 }, "4"), "again", kind)
    end
    eq(typed({ value_type = "number" }, "1.5"), { 1.5, "1.5" })
    eq(typed({ value_type = "integer" }, "1.5"), "again")
    eq(typed({ value_type = "array" }, ","), { {}, "" }, "a required list can be empty")
    eq(typed({ value_type = "array", required = false }, ","), { nil, "Answered" })
    eq(typed({ value_type = "array", required = false }, "a"), { { "a" }, "a" })
  end)
end)

run_test("questions: a confirmation without a title, and a request without questions", function()
  with_ui(function(ui)
    local out = {}
    local function respond(blk)
      permission.respond({ pending_permissions = { blk }, resolve_permission = function(_, _, o) table.insert(out, o or false) end }, "select")
    end
    respond({ is_question = true, is_elicitation = true })
    eq(ui.selects[1].prompt, "Confirm request?")
    respond({ is_question = true })
    eq(out, { false })
  end)
end)

run_test("permission: the picker says what the tool would do, if its title does not", function()
  with_ui(function(ui)
    local function prompt(tool_call, options)
      permission.respond({ pending_permissions = { { tool_call = tool_call, options = options or { { optionId = "x", kind = "allow_once" } } } } }, "select")
      return ui.selects[#ui.selects].prompt
    end
    local keys = { "CommandLine", "command", "Path", "path", "file_path", "TargetFile", "Url", "url" }
    for i, key in ipairs(keys) do
      local raw = { [key] = "a  \n b" }
      for j = i + 1, #keys do raw[keys[j]] = "later" end
      eq(prompt({ title = "Tool", rawInput = raw }), "Permission: Tool: a b", key)
    end
    eq(prompt({ name = "Named" }), "Permission: Named")
    eq(prompt({ title = "Title", name = "Named" }), "Permission: Title")
    eq(prompt(nil), "Permission: Tool action")
    for _, detail in ipairs({ "", " \n ", 7, "ool" }) do
      eq(prompt({ title = "Tool", rawInput = { command = detail } }), "Permission: Tool", vim.inspect(detail))
    end
    eq(prompt({ title = "Run make", rawInput = { command = "make all" } }), "Permission: Run make", "a title of several words")
    eq(prompt({ title = "Bash:make", rawInput = { command = "make all" } }), "Permission: Bash:make", "one with a part of it")
    prompt({ title = "Tool" }, { { optionId = "id", name = "Name", kind = "allow_once" }, { optionId = "id" } })
    eq(ui.selects[#ui.selects].labels, { "Name (allow_once)", "id", "Reject with reason..." })
  end)
end)

run_test("permission: a rejection without a reason uses the option for once, or else the one for always", function()
  local once, always = { optionId = "once", kind = "reject_once" }, { optionId = "always", kind = "reject_always" }
  for what, case in pairs({ both = { { always, once }, once }, always = { { always }, always }, neither = { {}, false }, missing = { nil, false } }) do
    for _, action in ipairs({ "reject", "reject_reason" }) do
      with_ui(function(ui)
        local out = {}
        permission.respond({
          pending_permissions = { { options = case[1], perm_state = "pending" } },
          resolve_permission = function(_, _, o) table.insert(out, o or false) end,
        }, action)
        if action == "reject_reason" then ui.inputs[1].answer(" ") end
        eq(out, { case[2] }, what .. " " .. action)
      end)
    end
  end
end)

-- Bot commands ---------------------------------------------------------------------------------------------------------

---@return table? cmd, string? err
local function get(def, name, workflows)
  local out
  with_stubs(config.options, { commands = { [name or "go"] = def }, workflows = workflows or {} }, function() out = { bot_commands.get(name or "go") } end)
  return out[1], out[2]
end

run_test("bot commands: each setting that is not right is told", function()
  local function bad(extra, why)
    local cmd, err = get(vim.tbl_extend("force", { agent = "dev", prompt = "x" }, extra))
    assert_true(cmd == nil, vim.inspect(extra))
    has(err, why)
  end
  bad({ agent = "" }, "has an invalid agent")
  bad({ agent = 7 }, "has an invalid agent")
  for _, provider in ipairs({ "nope", 7, {} }) do bad({ provider = provider }, "has the unknown provider") end
  for _, opt in ipairs({ "text", {}, { name = "Up" }, { name = 7 } }) do bad({ options = { opt } }, "option 1 has an invalid name") end
  for _, name in ipairs({ "input", "after" }) do bad({ options = { { name = name } } }, "cannot name an option " .. name) end
  for _, choices in ipairs({ "a", {}, 7 }) do bad({ options = { { name = "o", choices = choices } } }, "has invalid choices") end
  for _, choice in ipairs({ 7, {}, { "a" }, { 7, "b" }, { "a", 7 } }) do bad({ options = { { name = "o", choices = { choice } } } }, "choice 1 must be a string or { name, text }") end
  for _, choice in ipairs({ "", "a b" }) do bad({ options = { { name = "o", choices = { choice } } } }, "cannot be empty or contain whitespace") end
  for _, default in ipairs({ "", "a b", 7 }) do bad({ options = { { name = "o", default = default } } }, "has an invalid default") end
  bad({ options = { { name = "o", default = "c", choices = { "a", "b" } } } }, "is not in choices")
  for _, prompt in ipairs({ " ", 7 }) do bad({ prompt = prompt }, "has no prompt") end
  bad({ description = 7 }, "has a description that is not a string")
  for _, key in ipairs({ "provider", "role", "model", "effort" }) do
    local _, err = get({ workflow = "w", prompt = "x", [key] = "mock_codex" }, "go", { w = { steps = { { agent = "a", prompt = "{goal}" } } } })
    has(err, "uses a workflow, so it cannot set provider, role, model, or effort")
  end
  for _, workflow in ipairs({ "", 7 }) do
    local _, err = get({ workflow = workflow, prompt = "x" })
    has(err, "has an invalid workflow")
  end
end)

run_test("bot commands: what is switched off or not text is left out, and the hint shows the rest", function()
  local cmd = assert(get({
    agent = "dev", prompt = "x", workflow = false, provider = false, role = false, model = false, effort = false, description = false,
    input = { description = 7, default = false }, options = { { name = "a", choices = false, default = false, description = 7 } },
  }))
  eq({ cmd.provider, cmd.role, cmd.model, cmd.effort, cmd.description, cmd.workflow, cmd.answer }, { [7] = false })
  eq({ cmd.input, cmd.options }, { { required = false }, { { name = "a", required = false } } })
  eq(bot_commands.argument_hint(cmd), "[a:value] [input]")
  cmd = assert(get({ agent = "dev", prompt = "x", description = "D", input = { description = "I", required = true },
    options = { { name = "a", required = true, choices = { "x", { "y", "Y" } }, default = "y", description = "O" } } }))
  eq({ cmd.description, cmd.input.description, cmd.options[1].description, cmd.options[1].default }, { "D", "I", "O", "y" })
  eq(bot_commands.argument_hint(cmd), "a:x|y input")
  eq(bot_commands.argument_hint(assert(get({ agent = "dev", prompt = "x" }))), nil)
  eq(bot_commands.argument_hint(assert(get({ agent = "dev", prompt = "x", answer = true }))), "#r1 [note]")
  local flow = { steps = { { agent = "a", prompt = "{goal}" } } }
  eq(bot_commands.argument_hint(assert(get(nil, "flow", { flow = flow }))), "[provider:agent] input")
  eq(get(nil, "flow", { flow = vim.tbl_extend("force", flow, { description = "F" }) }).description, "F")
  eq(assert(get(nil, "flow", { flow = vim.tbl_extend("force", flow, { description = false }) })).description, nil)
  eq(assert(get(nil, "flow", { flow = vim.tbl_extend("force", flow, { description = 7 }) })).description, nil)
  has(select(2, get(nil, "help", { help = flow })), "that is a reserved built-in command name")
  has(select(2, get(nil, "Up", { Up = flow })), "a command has lowercase letters, digits, - and _")
  eq({ bot_commands.is_command_name(7), bot_commands.is_command_name("a-1_") }, { false, true })
end)

run_test("bot commands: the input and its default, missing parts, and words that only look like options", function()
  with_stubs(config.options, { workflows = {}, commands = {
    go = { agent = "dev", prompt = "Do it", input = { default = "all", required = true }, options = { { name = "env" } } },
    free = { agent = "dev", prompt = "Look", input = {}, options = { { name = "tag", default = "any" } } },
    opt = { agent = "dev", prompt = "{env}{other}{input}", options = { { name = "env", choices = { { "a", "AA" }, "b" } } } },
  } }, function()
    local function rendered(name, rest)
      local p = assert(bot_commands.parse(name, rest))
      return bot_commands.render(p.cmd, p.values, p.explicit, p.input), vim.tbl_map(function(m) return m.kind end, p.missing)
    end
    eq({ rendered("go", "this") }, { "Do it\nthis", {} }, "input without a place for it")
    eq({ rendered("go", nil) }, { "Do it\nall", { "input" } }, "default")
    eq({ rendered("go", "env:x") }, { "Do it", { "input" } }, "an option is given, so the default is not meant")
    eq({ rendered("opt", "env:a") }, { "AA{other}", {} })
    eq({ rendered("opt", "env：b https://x.org") }, { "b{other}https://x.org", {} })
    eq({ rendered("opt", "") }, { "{other}", {} })
    eq({ rendered("opt", "x env:a") }, { "{other}x env:a", {} }, "text has begun")
    eq({ rendered("free", "") }, { "Look", {} }, "an input that is not required, without a default")
    eq({ rendered("free", "tag:x") }, { "Look", {} })
    has(select(2, bot_commands.parse("opt", "env:")), "needs a value right after the colon")
    has(select(2, bot_commands.parse("opt", "env:a env:b")), "is given more than once")
    has(select(2, bot_commands.parse("opt", "env:c")), "choose from a, b")
    local cmd = bot_commands.get("opt")
    eq(bot_commands.format_command(cmd, { env = "a" }, " x ", { "codex:dev" }), "/opt codex:dev env:a x")
    eq(bot_commands.format_command(cmd, {}, nil), "/opt")
  end)
end)

---Run fn(h, refused) in a channel with these commands.
local function with_commands(defs, fn)
  t.with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    with_stubs(config.options, { default_provider = "mock_claude", workflows = {}, commands = defs }, function()
      fn(h, function(text, why)
        h.notes = {}
        h.say(text)
        h.noted(why)
        eq(h.v:get_prompt_text(), text, "the prompt is kept")
      end)
    end)
  end)
end

run_test("bot commands: an agent that is there has to have the role, and keeps its model", function()
  with_commands({
    plain = { agent = "dev", prompt = "x" },
    review = { agent = "dev", role = "reviewer", prompt = "x" },
    tuned = { agent = "dev", model = "m2", effort = "high", prompt = "tuned" },
    same = { agent = "dev", model = "m1", prompt = "same" },
  }, function(h, refused)
    h.say("/add mock_codex:dev model:m1 one")
    h.wait_prompt("dev", 1)
    h.done("dev", "ONE")
    refused("/review", "/review requires dev to have role:reviewer, but dev in this channel has no role")
    h.g.topics.dev.options.role = "developer"
    refused("/review", "but dev in this channel has role:developer")
    h.say("/plain")
    h.wait_prompt("dev", 2)
    h.done("dev", "A command without a role takes the agent with any")
    h.g.topics.dev.options.role = nil
    local told = 0
    local add_notice = h.g.add_notice
    h.g.add_notice = function(...) told = told + 1 return add_notice(...) end
    local function notices()
      local out = {}
      for _, blk in ipairs(h.g.blocks or {}) do
        if type(blk.text) == "string" and blk.text:find("uses dev as it is", 1, true) then out[#out + 1] = blk.text end
      end
      return out
    end
    for i, name in ipairs({ "plain", "same", "tuned" }) do
      h.say("/" .. name)
      h.wait_prompt("dev", i + 2)
      h.done("dev", "OK")
      eq(told, name == "tuned" and 1 or 0, name)
      eq(notices(), name == "tuned" and { "/tuned uses dev as it is, without model:m2 (it has m1) and effort:high (it has the default); these are only set when the command adds the agent" } or {}, name)
    end
    with_stubs(h.g, { send_command_prompt = function() return false, "not now" end }, function() refused("/tuned", "not now") end)
    eq(told, 1, "nothing was sent, so nothing is told about it")
    refused("/plain\n/add mock_codex:other y", "/plain targets only dev; remove other @mentions or /add lines")
  end)
end)

run_test("bot commands: other agents and a second task in the input are refused", function()
  with_commands({ go = { agent = "dev", prompt = "{input}" } }, function(h, refused)
    h.say("/add mock_codex:dev,mock_codex:qa hi")
    h.wait_prompt("qa", 1)
    h.wait_prompt("dev", 1)
    h.done("qa", "A")
    h.done("dev", "B")
    for _, text in ipairs({ "/go @qa look", "/go one\n@dev two", "/go one\n@qa two" }) do
      refused(text, "/go targets only dev; remove other @mentions or /add lines")
    end
  end)
end)

run_test("bot commands: a dismissed dialog gives the command back, unless the prompt has other text by then", function()
  local defs = {
    opt = { agent = "dev", prompt = "{env}{tag}", options = { { name = "env", required = true, description = "Where", choices = { "a", { "b", "Bee" } } }, { name = "tag", required = true } } },
    txt = { agent = "dev", prompt = "{input}", input = { required = true } },
    named = { agent = "dev", prompt = "{input}", input = { required = true, description = "What" } },
  }
  with_commands(defs, function(h)
    with_ui(function(ui)
      local function start(text)
        h.say(text)
        drain()
      end
      start("/opt")
      eq({ ui.selects[1].prompt, ui.selects[1].labels }, { "/opt env — Where", { "a", "b — Bee" } })
      ui.selects[1].choose(3)
      eq(h.v:get_prompt_text(), "/opt")
      start("/opt tail")
      h.v:append_prompt_text("something else")
      ui.selects[2].choose(3)
      eq(h.v:get_prompt_text(), "something else")
      start("/opt tail")
      ui.selects[3].choose(1)
      eq(ui.inputs[1].prompt, "/opt tag: ")
      ui.inputs[1].answer("a b")
      eq({ ui.notes[#ui.notes], h.v:get_prompt_text() }, { "/opt option tag cannot be empty or contain whitespace", "/opt tail" })
      start("/txt")
      start("/named")
      eq({ ui.inputs[2].prompt, ui.inputs[3].prompt }, { "/txt — input: ", "/named — What: " })
      h.v:clear_prompt()
      ui.inputs[3].answer(" ")
      eq(h.v:get_prompt_text(), "/named")
      h.v:clear_prompt()
      ui.inputs[2].answer(nil)
      eq(h.v:get_prompt_text(), "/txt")
      eq(h.g.topics, {}, "nothing was sent")
    end)
  end)
end)

run_test("bot commands: a dialog that outlives its channel does nothing", function()
  with_commands({ txt = { agent = "dev", prompt = "{input}", input = { required = true } }, opt = { agent = "dev", prompt = "{a}", options = { { name = "a", required = true, choices = { "x" } } } } }, function(h)
    with_ui(function(ui)
      h.say("/txt")
      drain()
      h.say("/opt")
      drain()
      local set = 0
      with_stubs(h.v, { _closed = true, _set_prompt = function() set = set + 1 end }, function()
        ui.inputs[1].answer("late")
        ui.inputs[1].answer(nil)
        ui.selects[1].choose(1)
        ui.selects[1].choose(2)
      end)
      local start
      assert(bot_commands.invoke(h.v, "txt", "", function(fn_) start = fn_ end))
      with_stubs(h.v, { _closed = true }, function() start() end)
      eq(#ui.inputs, 1, "closed before the first question")
      eq({ set, ui.notes, h.g.topics }, { 0, {}, {} })
    end)
  end)
end)

-- :Huddle --------------------------------------------------------------------------------------------------------------

run_test(":Huddle completes only the argument that the cursor is in", function()
  local function complete(line) return vim.fn.getcompletion(line, "cmdline") end
  eq(complete("Huddle chat mock_co"), { "mock_codex" })
  eq(complete("Huddle resume mock_co"), { "mock_codex" })
  eq(complete("Huddle chat mock_codex "), {})
  eq(complete("Huddle resume mock_codex "), {})
  eq(complete("Huddle provider mock_codex mock_co"), {})
  eq(complete("Huddle next "), {})
  eq(complete("Huddle skill bogus "), {})
  for _, action in ipairs({ "status", "uninstall" }) do
    local all = complete("Huddle skill " .. action .. " ")
    assert_true(vim.list_contains(all, "project") and not vim.list_contains(all, "force"), action)
  end
  eq(complete("Huddle skill install proj"), { "project" })
  eq(complete("Huddle skill install project proj"), {})
  t.with_group(function(h)
    h.say("/add mock_codex:dev hi")
    h.wait_prompt("dev", 1)
    vim.api.nvim_set_current_buf(h.v.buf)
    eq(complete("Huddle channel ma"), { "main" })
    eq(complete("Huddle channel main "), {})
    h.done("dev", "OK")
  end)
end)

run_test(":Huddle ref adds the lines only for a range, and needs a buffer with a file", function()
  local ref
  local buf = vim.fn.bufadd(t.root .. "/README.md")
  vim.fn.bufload(buf)
  with_ui(function(ui)
    with_stubs(view_mod, { current_or_last = function() return { append_prompt_text = function(_, text) ref = text end } end }, function()
      local before = vim.api.nvim_get_current_buf()
      vim.api.nvim_set_current_buf(buf)
      local rel = vim.fn.fnamemodify(t.root .. "/README.md", ":.")
      vim.cmd("Huddle ref")
      eq(ref, "@" .. rel)
      vim.cmd("2,4Huddle ref")
      eq(ref, "@" .. rel .. ":L2-L4")
      ref, ui.notes = nil, {}
      vim.bo[buf].buftype = "nofile"
      vim.cmd("Huddle ref")
      vim.bo[buf].buftype = ""
      vim.cmd("enew")
      vim.cmd("Huddle ref")
      eq({ ref, ui.notes }, { nil, { "current buffer has no file path", "current buffer has no file path" } })
      vim.api.nvim_set_current_buf(before)
    end)
  end)
  vim.api.nvim_buf_delete(buf, { force = true })
end)

run_test(":Huddle log is off with an empty path, and skill errors are told", function()
  with_ui(function(ui)
    for _, path in ipairs({ "", false }) do
      with_stubs(config.options, { log_file = path }, function() vim.cmd("Huddle log") end)
    end
    eq(#ui.notes, 2)
    has(ui.notes[2], "debug logging is disabled")
    local given
    with_stubs(require("huddle.skills"), { install = function(opts) given = opts return nil, "no luck" end, status = function(opts) given = opts return nil, "no" end }, function()
      vim.cmd("Huddle skill install --project --force claude --user")
      eq({ given.scope, given.force, given.adapters, ui.notes[3] }, { "user", true, { "claude" }, "no luck" })
      vim.cmd("Huddle skill status force")
      has(ui.notes[4], "unknown agent target 'force'")
    end)
  end)
end)

---Run fn(list, opened, ui): `list[n]` is the n-th listing, as { provider, answer, cancelled }; `opened` has the options of the chats.
local function with_resume(view, fn)
  local list, opened = {}, {}
  with_ui(function(ui)
    with_stubs(drivers, { get = function()
      return { list_sessions = function(_, cwd, cb)
        local entry = { cwd = cwd, answer = cb, cancelled = 0 }
        list[#list + 1] = entry
        return function() entry.cancelled = entry.cancelled + 1 end
      end }
    end }, function()
      with_stubs(view_mod, { find_running = function() end, get = function() return view end, open = function(o) opened[#opened + 1] = o end }, function()
        fn(list, opened, ui)
      end)
    end)
  end)
end

run_test("resume: empty arguments are as none, and the provider of the chat is used", function()
  local chat = { session = { provider_name = "mock_agy" } }
  with_resume(chat, function(_, opened)
    commands.resume("", "s1")
    commands.resume(nil, "s2")
    commands.resume("mock_claude", "s3")
    eq(vim.tbl_map(function(o) return { o.provider, o.load_session_id, o.cwd } end, opened), { { "mock_agy", "s1", vim.fn.getcwd() }, { "mock_agy", "s2", vim.fn.getcwd() }, { "mock_claude", "s3", vim.fn.getcwd() } })
  end)
  with_resume({ session = { provider_name = "mock_codex", group = {} } }, function(_, opened)
    with_stubs(config.options.providers.mock_claude, { cwd = "/elsewhere" }, function() commands.resume("mock_claude", "s") end)
    eq({ opened[1].buf, opened[1].cwd }, { nil, "/elsewhere" }, "the log of an agent is not replaced")
  end)
end)

run_test("resume: a second request goes on with the first only for the same provider", function()
  local chat = { session = { provider_name = "mock_agy" } }
  with_resume(chat, function(list, opened, ui)
    commands.resume("", "")
    has(ui.notes[1], "mock_agy")
    eq(#list, 1)
    for _, provider in ipairs({ "mock_agy", "" }) do commands.resume(provider) end
    commands.resume(nil)
    eq({ #list, list[1].cancelled }, { 1, 0 }, "still loading")
    has(ui.notes[#ui.notes], "still loading sessions from mock_agy")
    commands.resume("mock_codex")
    eq({ #list, list[1].cancelled }, { 2, 1 }, "another one")
    commands.resume()
    eq({ #list, list[2].cancelled }, { 3, 1 }, "without a name, the provider of the chat is another one too")
    commands.resume("mock_codex")
    eq({ #list, list[3].cancelled }, { 4, 1 })
    table.remove(list, 2)
    table.remove(list, 2)
    -- What comes late from the first is not shown, and its client ends.
    local discarded = 0
    local client = { discard = function() discarded = discarded + 1 end }
    list[1].answer(nil, { { session_id = "old" } }, { warm_client = client })
    eq({ #ui.selects, discarded }, { 0, 1 })
    list[2].answer(nil, { { title = "T", session_id = "s", updated_at = "today" }, { session_id = "s2", cwd = "/other" }, {} }, { warm_client = client })
    eq(ui.selects[1].labels, { "T (today)", "s2", "session" })
    ui.selects[1].choose(3)
    eq({ #opened, discarded }, { 0, 2 }, "an entry without an id")

    commands.resume("mock_codex")
    list[3].answer(nil, { { session_id = "s2", cwd = "/other" } }, { warm_client = { cwd = "/other" } })
    ui.selects[2].choose(1)
    eq({ opened[1].cwd, opened[1].warm_client }, { "/other", { cwd = "/other" } })
    for _, answer in ipairs({ { { message = "broken" } }, { "plain" }, { nil, nil }, { nil, {} } }) do
      commands.resume("mock_codex")
      list[#list].answer(answer[1], answer[2], "no table")
    end
    local notes = vim.tbl_filter(function(n) return not n:find("loading sessions", 1, true) end, ui.notes)
    eq(vim.list_slice(notes, #notes - 3), { "broken", "plain", "no saved sessions found for " .. vim.fn.getcwd(), "no saved sessions found for " .. vim.fn.getcwd() })
  end)
end)

run_test("resume: a running chat lists the sessions, and the CLI is only started if that one has ended", function()
  for _, running in ipairs({ true, false }) do
    with_resume(nil, function(list, _, ui)
      local answer
      local driver = { list_sessions = function(_, _, cb) answer = cb end, is_running = function() return running end }
      with_stubs(view_mod, { find_running = function() return { session = { driver = driver } } end }, function()
        commands.resume("mock_agy")
        answer({ message = "failed" })
        eq(#list, running and 0 or 1, "cold listing")
        if running then
          eq(ui.notes[#ui.notes], "failed")
          commands.resume("mock_agy")
          answer(nil, { { session_id = "s" } })
          eq({ #list, #ui.selects }, { 0, 1 })
          ui.selects[1].choose(2)
        else
          answer({ message = "twice" })
          eq(#list, 1, "once")
          list[1].answer(nil, {})
        end
      end)
    end)
  end
  -- Another request replaces it before it answers.
  with_resume(nil, function(list, _, ui)
    local answers = {}
    local driver = { list_sessions = function(_, _, cb) answers[#answers + 1] = cb end, is_running = function() return false end }
    with_stubs(view_mod, { find_running = function() return { session = { driver = driver } } end }, function()
      commands.resume("mock_agy")
      commands.resume("mock_codex")
      answers[1]({ message = "late" })
      eq(#list, 0)
      answers[2](nil, { { session_id = "s" } })
      ui.selects[1].choose(2)
      answers[1](nil, { { session_id = "s" } })
      eq(#ui.selects, 1)
    end)
  end)
end)

-- Completion -----------------------------------------------------------------------------------------------------------

---The items at the end of a line, or at `col`.
local function items(session, line, around, col)
  local out
  completion.get_completions(session, line, 0, col or #line, function(r) out = r end, around)
  wait_for(function() return out end, 2000, "completion of " .. line)
  return out.items, out
end

---Label, description, and the text that is inserted.
local function short(list)
  return vim.tbl_map(function(i) return { i.label, i.labelDetails and i.labelDetails.description or "", i.textEdit.newText } end, list)
end

local function with_dir(fn)
  local dir, home = vim.fn.tempname(), vim.env.HOME
  vim.fn.mkdir(dir .. "/home", "p")
  dir = vim.uv.fs_realpath(dir)
  vim.env.HOME = dir .. "/home"
  completion.invalidate_cache()
  local ok, err = pcall(fn, dir, function(path, lines)
    vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. path), "p")
    vim.fn.writefile(lines or {}, dir .. "/" .. path)
  end)
  vim.env.HOME = home
  completion.invalidate_cache()
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

run_test("frontmatter: quotes only go in pairs, and blocks and both names of the argument hint count", function()
  with_dir(function(dir)
    local function parse(...)
      vim.fn.writefile({ "---", ... }, dir .. "/a.md")
      return completion.parse_frontmatter(dir .. "/a.md")
    end
    for text, want in pairs({ ['"a"'] = "a", ["'a'"] = "a", ['"a'] = '"a', ['a"'] = 'a"', ["'a"] = "'a", ["a'"] = "a'", ['"'] = '"', ["'"] = "'", ["'a\""] = "'a\"" }) do
      eq(parse("name: " .. text).name, want, text)
    end
    for _, mark in ipairs({ ">", ">-", "|", "|-" }) do
      eq(parse("description: " .. mark, "  one", "", "  two", "name: n"), { description = "one two", name = "n" }, mark)
      eq(parse("description: " .. mark, "name: n"), { name = "n" }, mark .. " without a text")
    end
    eq(parse("argumentHint: <a>", "other: x", "description:").argument_hint, "<a>")
    eq(parse("argument-hint: <b>"), { argument_hint = "<b>" })
    vim.fn.writefile({}, dir .. "/a.md")
    eq(completion.parse_frontmatter(dir .. "/a.md"), {}, "an empty file")
  end)
end)

run_test("completion: triggers need text before the cursor", function()
  eq({ completion.parse_trigger(nil, 1), completion.parse_trigger("/a", nil), completion.parse_trigger("/a", 0), completion.parse_trigger("/a", -1) }, {})
  eq(completion.parse_trigger("@a", 2), { kind = "file", trigger = "@", query = "a", start_col0 = 0 })
  eq(completion.parse_trigger("$a", 2, "codex"), { kind = "skill", trigger = "$", query = "a", start_col0 = 0 })
end)

run_test("completion: a command or skill shows its details, and skills come after commands", function()
  with_dir(function(dir)
    local session = { provider_name = "claude", cwd = dir, state = "idle",
      commands = {
        { name = "plain", display_name = "", description = "", argument_hint = "", scope = "", path = "" },
        { name = "full", display_name = "Full one", description = "Does it", argument_hint = "<x>", scope = "user", path = "/p.md", source = "mine" },
        { name = "same", display_name = "same" },
      },
      skills = { { name = "sk", description = "Skill" } },
    }
    local function by_name(list)
      local out = {}
      for _, i in ipairs(list) do
        out[i.label] = { i.kind, i.detail, i.sortText, i.textEdit.newText, i.labelDetails and i.labelDetails.detail or "", i.documentation and i.documentation.value or "none" }
      end
      return out
    end
    local got = by_name((items(session, "/")))
    eq(got["/plain"], { 14, "command", "0_plain", "/plain", "", "none" })
    eq(got["/same"], { 14, "command", "0_same", "/same", "", "none" })
    eq(got["/full"], { 14, "command · user", "0_full", "/full ", " <x>", "**Full one**\n\nDoes it\n\nArgs: `<x>`\nScope: `user`\nPath: `/p.md`" })
    eq(got["/sk"], { 15, "skill", "1_sk", "/sk ", "", "Skill" })
    local sources = {}
    for _, entry in ipairs(completion.get_command_entries(session)) do sources[entry.name] = entry.source end
    eq({ sources.plain, sources.full, sources.sk }, { "cli", "mine", "skill" })
    local codex = { provider_name = "codex", cwd = dir, state = "starting", skills = session.skills }
    local list, response = items(codex, "$")
    eq({ by_name(list)["$sk"], response.is_incomplete_forward }, { { 15, "skill", "0_sk", "$sk ", "", "Skill" }, true })
    for _, change in ipairs({ { skills_loaded = true }, { state = "idle" } }) do
      eq(select(2, items(vim.tbl_extend("force", codex, change), "$")).is_incomplete_forward, false)
    end
    -- blink.cmp has its own numbers.
    with_stubs(package.loaded, { ["blink.cmp.types"] = { CompletionItemKind = { Keyword = 101, Snippet = 102, File = 103, Folder = 104 } } }, function()
      vim.fn.mkdir(dir .. "/sub", "p")
      vim.fn.writefile({}, dir .. "/file")
      local kinds = {}
      for _, i in ipairs((items(session, "@"))) do kinds[i.label] = i.kind end
      eq({ kinds["@file"], kinds["@sub/"] }, { 103, 104 })
      got = by_name((items(session, "/")))
      eq({ got["/full"][1], got["/sk"][1] }, { 101, 102 })
    end)
    for _, types in ipairs({ {}, { CompletionItemKind = {} } }) do
      with_stubs(package.loaded, { ["blink.cmp.types"] = types }, function()
        got = by_name((items(session, "/")))
        eq({ got["/full"][1], got["/sk"][1] }, { 14, 15 })
      end)
    end
  end)
end)

run_test("completion: what is on the disk is read again once the time is over", function()
  with_dir(function(dir, write)
    write("repo/.git/HEAD")
    local repo = dir .. "/repo"
    local function counts()
      local files
      completion.list_files_async(repo, "", function(entries) files = #entries end)
      return { #completion.discover_local_commands("claude", repo), #completion.discover_local_skills("claude", repo), files }
    end
    with_stubs(completion, { file_finder_name = function() return "lua" end }, function()
      for _, opts in ipairs({ { file_cache_ttl_ms = 100000 }, {}, { file_cache_ttl_ms = -1 } }) do
        vim.fn.delete(repo, "rf")
        write("repo/.git/HEAD")
        completion.invalidate_cache()
        with_stubs(config.options, { completion = opts }, function()
          eq(counts(), { 0, 0, 0 })
          write("repo/.claude/commands/a.md")
          write("repo/.claude/skills/b/SKILL.md", { "---", "name:", "---" })
          write("repo/c.txt")
          eq(counts(), opts.file_cache_ttl_ms == -1 and { 1, 1, 1 } or { 0, 0, 0 }, vim.inspect(opts))
        end)
      end
      eq(completion.discover_local_skills("claude", repo)[1].name, "b", "a skill without a name has that of its directory")
    end)
    -- Without a directory, the current one counts.
    local before = vim.fn.getcwd()
    vim.cmd.cd(vim.fn.fnameescape(repo))
    completion.invalidate_cache()
    local ok, err = pcall(function()
      eq({ #completion.discover_local_commands("claude"), #completion.discover_local_skills("claude") }, { 1, 1 })
    end)
    vim.cmd.cd(vim.fn.fnameescape(before))
    assert_true(ok, tostring(err))
  end)
end)

run_test("files: only listed buffers of files come first, then files, then directories", function()
  with_dir(function(dir, write)
    local bufs = {}
    for i, name in ipairs({ "listed", "unlisted", "special", "unloaded" }) do
      write("app/" .. name)
      bufs[i] = vim.fn.bufadd(dir .. "/app/" .. name)
      if name ~= "unloaded" then vim.fn.bufload(bufs[i]) end
      vim.bo[bufs[i]].buflisted = name ~= "unlisted"
    end
    vim.bo[bufs[3]].buftype = "acwrite"
    write("app/sub/x")
    local ok, err = pcall(with_stubs, completion, { file_finder_name = function() return "lua" end }, function()
      local out = {}
      for _, i in ipairs((items({ adapter = "claude", cwd = dir .. "/app", state = "idle" }, "@"))) do out[#out + 1] = { i.label, i.kind, i.detail, i.sortText } end
      table.sort(out, function(a, b) return a[4] < b[4] end)
      eq(out, {
        { "@listed", 17, "buffer", "0_listed" }, { "@special", 17, "file", "1_special" }, { "@sub/x", 17, "file", "1_sub/x" },
        { "@unlisted", 17, "file", "1_unlisted" }, { "@unloaded", 17, "file", "1_unloaded" }, { "@sub/", 19, "dir", "2_sub/" },
      })
    end)
    for _, buf in ipairs(bufs) do vim.api.nvim_buf_delete(buf, { force = true }) end
    assert_true(ok, tostring(err))
  end)
end)

run_test("files: git is only used in a repository or worktree, leaves out hidden files, and its failure is no end", function()
  with_dir(function(dir, write)
    write("repo/real.lua")
    local repo, calls = dir .. "/repo", 0
    local result = { code = 0, stdout = ".hidden\0a/.b/c\0a/d.lua\0" }
    with_stubs(vim, { system = function(cmd, _, cb)
      calls = calls + 1
      eq(cmd[1], "git")
      cb(result)
      return { kill = function() end }
    end }, function()
      with_stubs(completion, { file_finder_name = function() return "git" end }, function()
        local function files()
          completion.invalidate_cache()
          local out
          completion.list_files_async(repo, "", function(entries) out = vim.tbl_map(function(e) return e.path end, entries) end)
          wait_for(function() return out end, 1000, "files")
          table.sort(out)
          return out
        end
        eq({ files(), calls }, { { "real.lua" }, 0 }, "no repository")
        write("repo/.git", { "gitdir: elsewhere" })
        eq(files(), { "a/", "a/d.lua" }, "worktree")
        with_stubs(config.options, { completion = { include_hidden = true } }, function()
          eq(files(), { ".hidden", "a/", "a/.b/", "a/.b/c", "a/d.lua" })
        end)
        vim.fn.delete(repo .. "/.git")
        write("repo/.git/HEAD")
        eq(files(), { "a/", "a/d.lua" }, "repository")
        for _, bad in ipairs({ { code = 1, stdout = "x\0" }, { code = 0 } }) do
          result = bad
          eq(files(), { "real.lua" }, vim.inspect(bad))
        end
      end)
    end)
  end)
end)

run_test("channel completion: providers, options, and roles for /add", function()
  t.with_group(function(h)
    local codex = drivers.get("codex")
    local asked = 0
    with_stubs(codex, { list_model_choices = function(_, _, cb)
      asked = asked + 1
      cb(nil, { { value = "m1", name = "One", efforts = { "low", "high" }, is_default = true }, { value = "m2", name = "m2" }, { value = "m3", efforts = { "high", "max" } } })
    end }, function()
      with_stubs(config.options, {
        providers = { cond_x = { adapter = "codex", cmd = { "python3" } }, codex = { cmd = { "python3" } }, mock_claude = config.options.providers.mock_claude },
        roles = { ro = { permission = "read-only" }, free = { permission = false }, odd = { permission = "nope" } },
      }, function()
        eq(short((items(h.g, "/add @co"))), { { "codex", "new topic", "codex" }, { "cond_x", "new topic", "cond_x" }, { "mock_claude", "new topic", "mock_claude" } })
        eq(items(h.g, "/add @co")[1].filterText, "@codex")
        eq(items(h.g, "/add co")[1].filterText, "codex")
        for _, line in ipairs({ "/add codex:", "/add codex：d" }) do eq(items(h.g, line), {}, line) end
        eq(short((items(h.g, "/add codex "))), { { "model:", "of the new agent", "model:" }, { "effort:", "of the new agent", "effort:" }, { "role:", "of the new agent", "role:" } })
        eq(short((items(h.g, "/add codex model:m1 role:ro e"))), { { "effort:", "of the new agent", "effort:" } })
        eq(vim.tbl_map(function(i) return i[1] end, short((items(h.g, "/add codex,mock_claude ")))), { "effort:", "role:" }, "no common model")
        eq(short((items(h.g, "/add codex role:"))), { { "free", "", "free" }, { "odd", "", "odd" }, { "ro", "read-only", "ro" } })
        eq(items(h.g, "/add codex role:ro role:"), {}, "only one role")
        eq(short((items(h.g, "/add codex model:"))), { { "m1", "One", "m1" }, { "m2", "", "m2" }, { "m3", "", "m3" } })
        eq(items(h.g, "/add codex model:m1 model:"), {})
        eq(items(h.g, "/add codex,mock_claude model:"), {})
        local function efforts(line) return vim.tbl_map(function(i) return i.label end, (items(h.g, line))) end
        eq(efforts("/add codex effort:"), { "low", "high" }, "of the default model")
        eq(efforts("/add codex model:m2 effort:"), {}, "a model without any")
        eq(efforts("/add codex model:m3-max effort:"), { "high", "max" }, "a model with its effort")
        eq(efforts("/add codex model:other effort:"), { "low", "high", "max" }, "an unknown model")
        eq(efforts("/add codex,mock_claude model:m3 effort:"), { "high", "max" }, "what both have")
        eq(asked, 1, "the CLI is asked once")
        asked = 0
        eq(efforts("/add cond_x effort:"), { "low", "high" }, "a provider with another name than its CLI")
        eq(asked, 1)
      end)
      with_stubs(codex, { list_model_choices = function(_, _, cb) cb({ message = "no" }) end }, function()
        with_stubs(config.options, { providers = { cond_y = { adapter = "codex", cmd = { "python3" } } } }, function()
          eq(vim.tbl_map(function(i) return i.label end, (items(h.g, "/add cond_y effort:"))), { "low", "medium", "high" }, "the CLI cannot be asked")
        end)
      end)
    end)
  end)
end)

run_test("channel completion: names for commands, answers, and after:, only where they have a meaning", function()
  t.with_group(function(h)
    h.say("/add mock_claude:dev fix it")
    h.wait_prompt("dev", 1)
    h.say("/add mock_codex:qa test it")
    h.wait_prompt("qa", 1)
    h.done("qa", "Answer one\nmore")
    local above, blank = { above = { "text" }, below = {} }, { above = { " " }, below = {} }
    local function labels(line, around) return vim.tbl_map(function(i) return i.label end, (items(h.g, line, around))) end
    eq(labels("/remove "), { "@dev", "@qa", "all" })
    eq(labels("/REMOVE d"), { "dev", "qa", "all" }, "the client filters")
    eq(labels("/remove @", blank), { "@dev", "@qa", "all" })
    eq(labels("/remove ", above), {}, "in a text")
    eq(labels("/cancel "), { "@dev", "all" })
    local cancel = items(h.g, "/cancel ")[1]
    eq(cancel.documentation.kind, "plaintext")
    has(cancel.documentation.value, "fix it")
    eq(items(h.g, "/cancel ")[2].documentation, nil)
    eq(labels("/nothing "), {})
    eq(labels("/context "), { "@dev", "@qa" }, "one agent, so not all")
    with_stubs(config.options.providers, { all = { adapter = "claude" } }, function() eq(labels("/remove "), { "@dev", "@qa" }, "`all` is a provider") end)

    -- Answers.
    local id = h.g:answers(1)[1].id
    eq(short((items(h.g, "see #"))), { { "#r" .. id, "qa: Answer one more", "#r" .. id .. " " } })
    for _, line in ipairs({ "> #", "a#", "#", "dev@#" }) do
      eq(#items(h.g, line), line == "#" and 1 or 0, line)
    end
    eq(labels("/reply #"), { h.g._tasks[1] and h.g._tasks[1].live_id or "#r1", "#r" .. id })
    eq(labels("/reply @"), { "@dev" })
    eq(labels("/reply #r"), { "#r" .. id })

    -- after:
    local function after(line, around, col) return short((items(h.g, line, around, col))) end
    eq(#after("@qa after:"), 1)
    eq(after("@qa after:")[1][1], "dev")
    has(items(h.g, "@qa after:")[1].documentation.value, "fix it")
    eq(after("> @qa after:"), {})
    eq(after("x.after:"), {})
    eq(after("`@qa after:"  .. "`", nil, 11), {}, "in code")
    eq(after("@qa after:", { above = { "```" }, below = { "```" } }), {}, "in a block of code")
    local edit = items(h.g, "@qa after:dev now", nil, 11)[1].textEdit.range
    eq({ edit.start.character, edit["end"].character }, { 10, 13 }, "the whole name is replaced")
    edit = items(h.g, "@qa after: now", nil, 10)[1].textEdit.range
    eq({ edit.start.character, edit["end"].character }, { 10, 10 }, "not the word behind it")

    -- Channels.
    eq(short((items(h.g, "/channel #"))), { { "main", "this channel", "main" } })
    eq(items(h.g, "/channel #")[1].filterText, "#main")
    eq(items(h.g, "/channel m")[1].filterText, "main")
    eq(labels("/channel m", above), {})
    eq(labels("/channel m", blank), { "main" })
    h.done("dev", "OK")
  end)
end)

run_test("channel completion: options and choices of a command, until its text begins", function()
  with_commands({
    go = { agent = "dev", prompt = "{env}", description = "Go!", options = { { name = "env", description = "Where", choices = { "a", { "b", "Bee" } } }, { name = "tag" } } },
    bare = { agent = "dev", prompt = "x" },
  }, function(h)
    eq(short((items(h.g, "/go "))), { { "env:", "Where", "env:" }, { "tag:", "", "tag:" } })
    eq(short((items(h.g, "/go t"))), { { "tag:", "", "tag:" } })
    eq(short((items(h.g, "/go env:a "))), { { "tag:", "", "tag:" } })
    eq(short((items(h.g, "/go env:"))), { { "a", "", "a " }, { "b", "Bee", "b " } })
    eq(short((items(h.g, "/go env："))), { { "a", "", "a " }, { "b", "Bee", "b " } })
    for _, line in ipairs({ "/go tag:", "/go env:a env:", "/go other:", "/go text e", "/go x:y e", "/go zzz", "/bare ", "/none e" }) do eq(items(h.g, line), {}, line) end
    eq(items(h.g, "/go ", { above = { "text" }, below = {} }), {})
    local entry = vim.iter(completion.get_command_entries(h.g)):find(function(e) return e.name == "go" end)
    eq({ entry.description, entry.argument_hint, entry.source, entry.steps }, { "Go!", "[env:a|b] [tag:value]", "bot" })
  end)
end)

run_test("blink source: without a context it uses the cursor, and channels have more trigger characters", function()
  local Source = require("huddle.completion.blink")
  local source = Source.new()
  eq(source.opts, {})
  eq(Source.new({ a = 1 }).opts, { a = 1 })
  local base, more = { "/", "@", "$" }, { "/", "@", "$", ":", ",", "#" }
  for _, case in ipairs({ { nil, base }, { { session = {} }, base }, { { session = { is_group = true } }, more }, { { session = { group = {} } }, more } }) do
    with_stubs(view_mod, { get = function() return case[1] end }, function() eq(source:get_trigger_characters(), case[2]) end)
  end
  local buf, before = vim.api.nvim_create_buf(false, true), vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two" })
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_win_set_cursor(0, { 2, 1 })
  local calls = {}
  local view = { session = {}, is_row_in_prompt = function() return true end, get_prompt_lines = function() end }
  with_stubs(view_mod, { get = function(b) calls[#calls + 1] = b return view end }, function()
    with_stubs(completion, { get_completions = function(_, line, row, col) calls[#calls + 1] = { line, row, col } end }, function()
      source:get_completions(nil, function() end)
      source:get_completions({}, function() end)
      source:get_completions({ bufnr = before, cursor = { 1, 2 }, line = "given" }, function() end)
      source:get_completions({ cursor = { 9, 0 } }, function() end)
    end)
  end)
  vim.api.nvim_set_current_buf(before)
  vim.api.nvim_buf_delete(buf, { force = true })
  eq(calls, { buf, { "two", 1, 1 }, buf, { "two", 1, 1 }, before, { "given", 0, 2 }, buf, { "", 8, 0 } })
  for _, blink in ipairs({ false, {}, { add_source_provider = true } }) do
    with_stubs(package.loaded, { ["blink.cmp"] = blink }, function()
      with_stubs(config.options, { completion = {} }, function() eq(Source.register(), false) end)
    end)
  end
  with_stubs(config.options, { completion = false }, function() eq({ Source.register(), source:enabled() }, { false, false }) end)
end)

-- Handoff --------------------------------------------------------------------------------------------------------------

run_test("handoff: a turn that was stopped, failed, or only had text of a subagent gives no draft", function()
  local target = { buf = -1, session = { add_notice = function() end }, append_prompt_text = function(s, text) s.draft = text end, focus_prompt = function(s) s.focused = true end }
  for what, case in pairs({
    done = { nil, { stop_reason = "end_turn" }, "draft" },
    ["no result"] = { nil, nil, "draft" },
    cancelled = { nil, { stop_reason = "cancelled" } },
    interrupted = { nil, { stop_reason = "interrupted" } },
    failed = { { message = "x" }, { stop_reason = "end_turn" } },
    empty = { nil, { stop_reason = "end_turn" }, nil, " " },
    subagent = { nil, { stop_reason = "end_turn" }, nil, "draft", "parent" },
    both = { nil, { stop_reason = "end_turn" }, "draft", "draft", nil, true },
  }) do
    with_ui(function(ui)
      local finish
      local source = { buf = vim.api.nvim_get_current_buf(), render_now = function() end, session = {
        provider_name = "mock_claude", cwd = t.root, is_busy = function() return false end,
        blocks = { { kind = "user", text = "ask" }, { kind = "user", text = "steer", steer = "applied" }, { kind = "assistant", text = "answer" } },
        send_prompt = function(_, _, cb) finish = cb return true end,
      } }
      target.draft = nil
      with_stubs(view_mod, { open = function() return target end }, function()
        assert(relay.chat_handoff(source, "goal"))
        drain()
        table.insert(source.session.blocks, { kind = "assistant", text = case[4] or "draft", parent_id = case[5] })
        if case[6] then table.insert(source.session.blocks, { kind = "assistant", text = "sub", parent_id = "p" }) end
        table.insert(source.session.blocks, { kind = "tool_call" })
        table.insert(source.session.blocks, { kind = "assistant" })
        finish(case[1], case[2])
      end)
      eq({ target.draft, target.focused }, { case[3] }, what)
      has(ui.notes[1], case[3] and "handoff draft ready" or "handoff failed")
    end)
  end
end)

run_test("handoff: the prompt is only focused if the user is there in Normal mode", function()
  local buf = vim.api.nvim_get_current_buf()
  for _, case in ipairs({ { buf, "n", 1 }, { buf, "i", 0 }, { -1, "n", 0 } }) do
    for _, kind in ipairs({ "chat", "log", "channel" }) do
      with_ui(function()
        local focused, finish = 0, nil
        local target = { buf = case[1], session = { add_notice = function() end }, append_prompt_text = function() end, add_draft = function() end, focus_prompt = function() focused = focused + 1 end }
        local group = {
          channel = "main", topics = { dev = { provider = "mock_claude" } }, topic_names = function() return { "dev" } end,
          takes_only_replies = function() return false end, path = function() return "p" end, last_thread = function() end,
          ask = function(_, _, cb) finish = cb return {} end,
        }
        local session = { provider_name = "mock_claude", group_name = "dev", cwd = t.root, is_busy = function() return false end,
          blocks = { { kind = "user", text = "ask" }, { kind = "assistant", text = "answer" } },
          send_prompt = function(_, _, cb) finish = cb return true end }
        local source = { buf = buf, session = session, render_now = function() end, _log_of = kind == "log" and { session = group, _channel = "main" } or nil }
        with_stubs(view_mod, { open = function() return target end, open_channel = function() return target end }, function()
          if kind == "channel" then
            assert(relay.channel_handoff({ session = group }, "next @dev go"))
          else
            assert(relay.chat_handoff(source, "goal"))
          end
          drain()
          table.insert(session.blocks, { kind = "assistant", text = "draft" })
          with_stubs(vim.api, { nvim_get_mode = function() return { mode = case[2] } end }, function()
            if kind == "chat" then finish(nil, {}) else finish({ outcome = "done", output = "draft" }) end
          end)
        end)
        eq(focused, case[3], kind .. " " .. vim.inspect(case))
      end)
    end
  end
end)

run_test("handoff: a task without an answer fails, and the goal is not asked in a closed chat", function()
  with_ui(function(ui)
    local finish
    local target = { buf = -1, session = { add_notice = function() end }, append_prompt_text = function() error("no draft") end, add_draft = function() error("no draft") end }
    local group = {
      channel = "main", topics = { dev = { provider = "mock_claude" }, wf = { provider = "mock_claude" } }, topic_names = function() return { "dev" } end,
      takes_only_replies = function() return false end, path = function() return "p" end, last_thread = function() end,
      -- The last answers are of an internal agent and of one that was removed.
      answers = function() return { { from = "wf", internal = true }, { from = "gone" }, { from = "dev" } } end,
      ask = function(_, text, cb) finish = cb; has(text, "@dev ") return {} end,
    }
    local home = { session = group, _channel = "main", topic_at_cursor = function() end }
    local log = { _log_of = home, session = { group_name = "dev", provider_name = "mock_claude", cwd = t.root } }
    with_stubs(view_mod, { open = function() return target end, open_channel = function() return target end }, function()
      for _, task in ipairs({ { outcome = "done" }, { outcome = "done", output = " " }, { outcome = "failed", output = "x" } }) do
        assert(relay.chat_handoff(log, "goal"))
        drain()
        finish(task)
        eq(ui.notes[#ui.notes], "handoff failed: dev wrote no draft")
        assert(relay.channel_handoff(home, "next go"))
        drain()
        finish(task)
        eq(ui.notes[#ui.notes], "handoff to #next failed: dev wrote no draft")
      end
      finish = nil
      for i, text in ipairs({ "", "  ", "goal" }) do
        assert(relay.chat_handoff(log, nil))
        drain()
        log._closed = i == 3
        ui.inputs[#ui.inputs].answer(text)
        eq(finish, nil, text)
      end
      log._closed = nil
      assert(relay.chat_handoff(log, nil))
      drain()
      ui.inputs[#ui.inputs].answer(nil)
      eq({ finish, #ui.inputs }, { nil, 4 })
      -- And for a channel.
      log._log_of, log._group = nil, true
      log.session = group
      with_stubs(view_mod, { get = function() return log end }, function()
        for _, case in ipairs({ { nil }, { "" }, { "next", nil }, { "next", " " }, { "next", "go", true } }) do
          log._closed = nil
          relay.handoff()
          local count = #ui.inputs
          ui.inputs[count].answer(case[1])
          if case[1] == "next" then
            log._closed = case[3]
            ui.inputs[count + 1].answer(case[2])
          end
          eq({ finish, #ui.inputs - count }, { nil, case[1] == "next" and 1 or 0 })
        end
        log._closed = nil
        relay.handoff()
        log._closed = true
        local count = #ui.inputs
        ui.inputs[count].answer("next")
        eq(#ui.inputs, count, "closed before the name")
      end)
    end)
  end)
end)

run_test("handoff: the first agent that is mentioned writes, and one that answers at once is no error", function()
  with_ui(function(ui)
    local sync, asked
    local group = {
      channel = "main", topics = { a = { provider = "mock_claude" }, b = { provider = "mock_codex" } }, topic_names = function() return { "a", "b" } end,
      takes_only_replies = function() return false end, path = function() return "p" end, last_thread = function() end,
      ask = function(_, text, cb)
        asked = text
        if sync then cb({ outcome = "done", output = "draft" }) end
        return {}
      end,
    }
    local home = { session = group, _channel = "main" }
    with_stubs(view_mod, { open = function() end, open_channel = function() end }, function()
      assert(relay.channel_handoff(home, "next @b with @a"))
      has(asked, "@b We are handing work off")
      sync = true
      assert(relay.channel_handoff(home, "next @a go"))
      eq(ui.notes, { "#next was closed; the draft is in #main" })
      assert(relay.chat_handoff({ _log_of = home, session = { group_name = "a", provider_name = "mock_claude" } }, "go"))
      drain()
      eq(ui.notes[2], "handoff chat was closed; the draft is in #main")
      local session = { provider_name = "mock_claude", is_busy = function() return false end, blocks = { { kind = "user", text = "ask" }, { kind = "assistant", text = "answer" } } }
      function session:send_prompt(_, cb)
        table.insert(self.blocks, { kind = "assistant", text = "draft" })
        cb(nil, {})
        return true
      end
      assert(relay.chat_handoff({ buf = 0, session = session, render_now = function() end }, "go"))
      drain()
      eq(ui.notes[3], "handoff chat was closed; the draft is in the source chat")
    end)
  end)
end)

run_test("review: nothing for channels and logs, and only providers that can be started", function()
  with_ui(function(ui)
    local opened = {}
    local source = { session = { provider_name = "mine", is_busy = function() return false end, blocks = { { kind = "user", text = "ask" }, { kind = "assistant", text = "answer" } } } }
    with_stubs(view_mod, { get = function() return source end, open = function(o) opened[#opened + 1] = o end }, function()
      for _, key in ipairs({ "_group", "_log_of" }) do
        with_stubs(source, { [key] = true }, relay.review)
      end
      eq({ opened, ui.notes }, { {}, {} })
      with_stubs(config.options, { review_provider = false, providers = { mine = { adapter = "claude", cmd = { "python3" } }, codex = { cmd = { "python3" } }, gone = { adapter = "agy", cmd = { "huddle-no-such-cli" } } } }, relay.review)
      eq({ #opened, opened[1].provider, opened[1].overrides.sandbox }, { 1, "codex", "read-only" }, "a provider named like its CLI")
    end)
  end)
end)

run_test("resume: a listing that answers at once or twice, and a chat that is closed before the choice", function()
  local buf = vim.api.nvim_create_buf(false, true)
  local before = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(buf)
  with_resume({ session = { provider_name = "mock_codex" } }, function(list, opened, ui)
    commands.resume("mock_codex")
    local sessions = { { session_id = "s" } }
    list[1].answer(nil, sessions)
    list[1].answer(nil, sessions)
    eq(#ui.selects, 1, "once")
    vim.api.nvim_set_current_buf(before)
    vim.api.nvim_buf_delete(buf, { force = true })
    ui.selects[1].choose(1)
    eq({ #opened, opened[1].buf }, { 1 }, "the buffer is gone")
    with_stubs(drivers, { get = function()
      return { list_sessions = function(_, _, cb)
        cb(nil, sessions)
        return function() error("it is over") end
      end }
    end }, function() commands.resume("mock_codex") end)
    ui.selects[2].choose(1)
    eq({ #opened, opened[2].buf }, { 2, before })
  end)
end)

run_test("resume: a loading indicator that was closed is shown again", function()
  local tick, opened, open_win = nil, {}, vim.api.nvim_open_win
  with_resume(nil, function(list)
    with_stubs(vim.uv, { new_timer = function() return { start = function(_, _, _, fn) tick = fn end, stop = function() end, close = function() end } end }, function()
      with_stubs(vim.api, { nvim_list_uis = function() return { {} } end }, function() commands.resume("mock_agy") end)
    end)
    with_stubs(vim.api, { nvim_open_win = function(...)
      local win = open_win(...)
      opened[#opened + 1] = win
      return win
    end }, function()
      for _ = 1, 2 do
        tick()
        drain()
      end
      eq(#opened, 1, "one window for all frames")
      vim.api.nvim_win_close(opened[1], true)
      tick()
      drain()
      eq({ #opened, vim.api.nvim_win_is_valid(opened[2]) }, { 2, true })
    end)
    list[1].answer(nil, {})
    eq(vim.api.nvim_win_is_valid(opened[2]), false)
  end)
end)

run_test("frontmatter: a file that does not begin with it has none", function()
  with_dir(function(dir)
    vim.fn.writefile({ "# Title", "description: text", "---" }, dir .. "/a.md")
    eq(completion.parse_frontmatter(dir .. "/a.md"), {})
  end)
end)

run_test("completion: names of nested commands and of skills, also without HOME", function()
  with_dir(function(dir, write)
    write("repo/.git/HEAD")
    write("repo/.claude/commands/a/b/c.md")
    write("repo/.claude/skills/one/SKILL.md", { "---", "name: other", "---" })
    write("repo/.claude/skills/two/SKILL.md", { "---", 'name: ""', "---" })
    local function names(list) return vim.tbl_map(function(e) return e.name end, list) end
    vim.env.HOME = nil
    eq(names(completion.discover_local_commands("claude", dir .. "/repo")), { "a:b:c" })
    eq(names(completion.discover_local_skills("claude", dir .. "/repo")), { "other", "two" })
    vim.env.HOME = dir .. "/home"
    local agy = completion.get_command_entries({ adapter = "agy", cwd = dir, skills = { { name = "told" } } })
    assert_true(vim.list_contains(names(agy), "told"), "skills of agy are commands")
    eq(names(completion.get_skill_entries({ adapter = "codex", cwd = dir, skills_loaded = true, skills = { 7, { name = 7 }, { name = "x" } } })), { "x" })
  end)
end)

run_test("completion: settings that are switched off have their defaults", function()
  with_dir(function(dir, write)
    write("app/node_modules/x")
    write("app/a")
    with_stubs(completion, { file_finder_name = function() return "lua" end }, function()
      with_stubs(config.options, { completion = false }, function()
        local got
        for _ = 1, 2 do completion.list_files_async(dir .. "/app", "", function(entries) got = entries end) end
        eq(got, { { path = "a", is_dir = false } })
      end)
    end)
  end)
end)

run_test("files: the command of fd, and lists that are cut or too old", function()
  with_dir(function(dir, write)
    write("real/a1")
    write("real/a2")
    assert_true(vim.uv.fs_symlink(dir .. "/real", dir .. "/linked", { dir = true }))
    local cmds, finder, result = {}, "fdfind", { code = 0, stdout = "a1\n" }
    with_stubs(vim, { system = function(cmd, _, cb)
      cmds[#cmds + 1] = cmd
      cb(result)
      return { kill = function() end }
    end }, function()
      with_stubs(completion, { file_finder_name = function() return finder end }, function()
        local function list(query)
          local out
          completion.list_files_async(dir .. "/linked", query, function(entries, truncated, filtered)
            out = { vim.tbl_map(function(e) return e.path end, entries), truncated, filtered }
          end)
          wait_for(function() return out end, 1000, "files")
          table.sort(out[1])
          return out
        end
        with_stubs(config.options, { completion = { file_cache_ttl_ms = -1 } }, function()
          eq(list(""), { { "a1" }, false, false })
          eq(cmds[1][1], "fdfind")
          assert_true(not vim.list_contains(cmds[1], "--full-path"), "everything: " .. table.concat(cmds[1], " "))
          eq(list("a1")[3], false, "an old list that was whole is made again as a whole")
          assert_true(not vim.list_contains(cmds[2], "--full-path"))
        end)
        with_stubs(config.options, { completion = { max_files = 1 } }, function()
          completion.invalidate_cache()
          result.stdout = "a1\na2\n"
          eq(list(""), { { "a1" }, true, false })
          result.stdout = "a2\n"
          eq(list("a2"), { { "a2" }, false, true })
          has(cmds[#cmds][#cmds[#cmds]], "/real/")
          -- The first search of git fails, and the walk finds more than fits.
          write("real/.git/HEAD")
          finder, result = "git", { code = 1 }
          completion.invalidate_cache()
          eq(list("a2"), { { "a2" }, false, true })
          finder = "lua"
          completion.invalidate_cache()
          local _, response = items({ adapter = "claude", cwd = dir .. "/linked", state = "idle" }, "@")
          eq({ response.is_incomplete_forward, response.is_incomplete_backward }, { true, true }, "cut")
        end)
      end)
    end)
  end)
end)

run_test("files: buffers are offered in the root directory too", function()
  with_dir(function(dir, write)
    write("x.lua")
    local buf = vim.fn.bufadd(dir .. "/x.lua")
    vim.fn.bufload(buf)
    vim.bo[buf].buflisted = true
    local ok, err = pcall(with_stubs, completion, { list_files_async = function(_, _, cb) cb({}, false, false) end }, function()
      eq(vim.tbl_map(function(i) return i.label end, (items({ adapter = "claude", cwd = "/", state = "idle" }, "@"))), { "@" .. dir:sub(2) .. "/x.lua" })
    end)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert_true(ok, tostring(err))
  end)
end)

run_test("channel completion: the log of an agent and a chat have none of what belongs to the channel", function()
  with_commands({ go = { agent = "dev", prompt = "{env}", options = { { name = "env" } } } }, function(h)
    h.say("/add mock_codex:dev hi")
    h.wait_prompt("dev", 1)
    local log = { adapter = "claude", group = h.g, group_name = "dev", cwd = t.root, state = "idle" }
    local chat = { adapter = "claude", cwd = t.root, state = "idle" }
    for _, line in ipairs({ "/go ", "/remove ", "/cancel ", "/add mock_codex ", "/channel ", "/reply @x" }) do
      assert_true(#items(h.g, line) > 0 or line == "/reply @x", "in the channel: " .. line)
      for what, session in pairs({ log = log, chat = chat }) do
        for _, item in ipairs((items(session, line))) do
          assert_true(item.kind ~= 18, what .. " " .. line .. " offers " .. item.label)
        end
      end
    end
    eq(items(chat, "see #"), {})
    local function offers(session, label) return vim.iter((items(session, "/"))):any(function(i) return i.label == label end) end
    eq({ offers(chat, "/retry"), offers(log, "/retry") }, { true, false }, "a log cannot send its prompt again")
    -- After the options, the text of a command has files and agents.
    local labels = vim.tbl_map(function(i) return i.label end, (items(h.g, "/go @d")))
    assert_true(vim.list_contains(labels, "@dev"), vim.inspect(labels))
    h.done("dev", "OK")
  end)
end)

run_test("channel completion: models and efforts come from a running agent of the provider, and are not asked for without need", function()
  t.with_group(function(h)
    local asked = {}
    local choices = { { value = "a", efforts = { "low" } }, { value = "b", efforts = { "high" }, is_default = true }, { value = "c", efforts = { "max" } } }
    local codex = { adapter = "codex", cmd = { "python3" } }
    local function efforts(line) return vim.tbl_map(function(i) return i.label end, (items(h.g, line))) end
    local uv_hrtime, later = vim.uv.hrtime, 0
    with_stubs(drivers.get("codex"), { list_model_choices = function(resolved, _, cb)
      asked[#asked + 1] = resolved.provider_cfg and true or true
      cb(nil, choices)
    end }, function()
      with_stubs(config.options, {
        providers = { q1 = codex, q2 = codex, q3 = vim.tbl_extend("force", codex, { model = "" }), claude = { cmd = { "python3" } } },
        roles = { odd = { permission = "nope" } },
      }, function()
        -- `model:` is prepared only if it can still follow.
        items(h.g, "/add q1 model:a e")
        items(h.g, "/add q1,claude e")
        eq(#asked, 0)
        items(h.g, "/add q1 ")
        eq(#asked, 1)
        eq(efforts("/add q1 effort:"), { "high" }, "the default model is not the first")
        eq(efforts("/add q1 role:odd effort:"), { "high" }, "a role that cannot be used")
        eq(#asked, 1)
        with_stubs(vim.uv, { hrtime = function() return uv_hrtime() + later end }, function()
          later = 9 * 60 * 1e9
          efforts("/add q1 effort:")
          eq(#asked, 1, "kept for a while")
          later = 11 * 60 * 1e9
          efforts("/add q1 effort:")
          eq(#asked, 2, "asked again")
        end)
        with_stubs(require("huddle.state"), { get_last_model = function() return "c" end }, function()
          eq(efforts("/add q3 effort:"), { "max" }, "an empty model is as none, so the last one counts")
          eq(efforts("/add q1 effort:"), { "max" }, "no model at all")
        end)
        eq(efforts("/add claude effort:"), { "low", "medium", "high", "xhigh", "max" }, "a provider named like its CLI")

        local count = #asked
        local function member(provider, models, levels)
          return {
            provider_name = provider, driver = models and { model_choices = function() return models end } or nil,
            find_config_option = function() return levels and { options = levels } end,
          }
        end
        local members = h.g.members
        h.g.members = { member("q1", { { value = "other" } }, { { value = "wrong" } }), member("q2", {}), member("q2"), { provider_name = "q2", driver = {} }, member("q2", { { value = "live" } }), member("claude", nil, { { value = "deep" } }) }
        local ok, err = pcall(function()
          eq(efforts("/add q2 model:"), { "live" })
          eq(#asked, count, "a running agent knows them")
          eq(efforts("/add claude effort:"), { "deep" })
          table.remove(h.g.members)
          eq(#efforts("/add claude effort:"), 5, "those of another provider do not count")
        end)
        h.g.members = members
        assert_true(ok, tostring(err))
        for _, line in ipairs({ "/add nope e", "/add q1,nope e", "/add e" }) do
          for _, label in ipairs(efforts(line)) do assert_true(label ~= "effort:", line) end
        end
      end)
    end)
  end)
end)

run_test("channel completion: the edges of after: and of the names in it", function()
  local function range(line, col, names)
    local r = completion.parse_after(line, col, names)
    return r and { r.start_col0, r.name_col0, r.end_col0, r.listed }
  end
  local names = { "dev", "qa" }
  eq(range("@qa after:", 10, names), { 4, 10, 10, {} })
  eq(range("@qa after:dev,q now", 15, names), { 4, 14, 15, { "dev" } })
  eq(range("@qa after:d@qa", 11, names), { 4, 10, 11, {} }, "another name right behind it is kept")
  eq(range("@qa after:@dev", 10, names), { 4, 10, 14, {} })
  eq(range("@qa after:@@dev", 11, names), { 4, 11, 11, {} })
  eq(range("after:abc试", 9, { "测试" }), { 0, 6, 9, {} }, "the end of a name with another start")
  eq(range("after:测试", 9, { "测试" }), { 0, 6, 12, {} })
  for _, line in ipairs({ "@qa after:dev@", "@qa after:dev;,q", "@qa x.after:", "@qa /after:", "> after:" }) do eq(range(line, #line, names), nil, line) end
  eq(range("after:mock_cod", 14), { 0, 6, 14, {} }, "the providers, if no names are given")
  eq(range("after:mock_codex,", 17), { 0, 17, 17, { "mock_codex" } })
end)

run_test("channel completion: leads are shown by their goal, other channels by their state, and agents by their task", function()
  t.with_group(function(h)
    h.say("/add mock_codex:dev first\nsecond")
    h.wait_prompt("dev", 1)
    h.done("dev", "OK")
    has(vim.inspect(items(h.g, "/remove ")[1].documentation), "first")
    local path = h.group.log_path(h.cwd, "other")
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile({ vim.json.encode({ from = "user", text = "x", time = 1 }) }, path)
    local channels = short((items(h.g, "/channel ")))
    eq({ channels[1][1], channels[2][1] }, { "main", "other" })
    eq(channels[1][2], "this channel")
    eq(items(h.g, "/channel ")[2].labelDetails.description, "", "nothing new in the other one")
    for types, kind in pairs({ [{ CompletionItemKind = { Reference = 105 } }] = 105, [{ CompletionItemKind = {} }] = 18 }) do
      with_stubs(package.loaded, { ["blink.cmp.types"] = types }, function() eq(items(h.g, "/channel ")[1].kind, kind) end)
    end

    h.say("/delegate @mock_claude Ship it\nsoon")
    h.wait_prompt("lead#01", 1)
    h.say("@dev more")
    h.wait_prompt("dev", 2)
    local running = {}
    for _, item in ipairs((items(h.g, "/reply #"))) do running[#running + 1] = item.labelDetails.description end
    eq(vim.list_slice(running, 1, 2), { "Running goal · @lead#01 Ship it", "@dev · @dev more" })
    h.done("dev", "OK")
    h.done("lead#01", '```huddle-delegate\n{"tasks":[{"agent":"dev","task":"PART"}]}\n```')
    h.wait_prompt("dev", 3)
    h.done("dev", "OK")
    h.wait_prompt("lead#01", 2)
    h.done("lead#01", "Shipped")
    local authors = vim.tbl_map(function(i) return i.labelDetails.description end, (items(h.g, "see #")))
    assert_true(vim.list_contains(authors, "Goal: Shipped") and vim.list_contains(authors, "dev: OK"), vim.inspect(authors))
  end)
end)
