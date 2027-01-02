local t = require("helpers")
local bc = require("huddle")
local util = require("huddle.util")

local root = t.root
local log_file = t.log_file
local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_stubs = t.with_stubs

run_test("util helpers handle caps, redaction, and statusline escape", function()
  assert_true(util.has_cap({}) == true, "empty table cap should be truthy")
  assert_true(util.has_cap(true) == true, "true cap should be truthy")
  assert_true(util.has_cap(false) == false, "false cap should be falsy")
  assert_true(util.has_cap(vim.NIL) == false, "vim.NIL cap should be falsy")
  assert_true(util.escape_statusline("100% ok\nline2") == "100%% ok line2", "escape_statusline mismatch")
  assert_true(util.format_tokens(1500) == "1.5k", "format_tokens 1.5k")
  assert_true(util.format_tokens(1048576) == "1.0M", "format_tokens 1.0M")
  local grouped = util.flatten_select_options({
    { group = "fast", name = "Fast", options = { { value = "m1", name = "Model 1" } } },
    { value = "m2", name = "Model 2" },
  })
  assert_true(#grouped == 2, "flatten_select_options count mismatch")
  assert_true(grouped[1].value == "m1" and grouped[1]._group == "Fast", "grouped option metadata mismatch")
  assert_true(grouped[2].value == "m2" and grouped[2]._group == nil, "flat option mismatch")
end)

run_test("commands and plugin entrypoint load cleanly", function()
  dofile(root .. "/plugin/huddle.lua")
  local function plugin_commands(cmds)
    return vim.tbl_filter(function(name) return name:find("^Huddle") ~= nil end, vim.tbl_keys(cmds))
  end
  assert_true(vim.deep_equal(plugin_commands(vim.api.nvim_get_commands({})), { "Huddle" }), "one global command")

  local v = bc.open({ provider = "mock_codex", cwd = root })
  assert_true(#plugin_commands(vim.api.nvim_buf_get_commands(v.buf, {})) == 0, "no commands of its own in a chat")
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test(":Huddle runs subcommands and completes them", function()
  local function complete(line) return vim.fn.getcompletion(line, "cmdline") end
  assert_true(vim.deep_equal(complete("Huddle "), { "channel", "chat", "log", "next", "provider", "ref", "resume", "sidebar", "skill" }), vim.inspect(complete("Huddle ")))
  assert_true(vim.deep_equal(complete("Huddle ch"), { "channel", "chat" }), vim.inspect(complete("Huddle ch")))
  assert_true(vim.deep_equal(complete("Huddle re"), { "ref", "resume" }), vim.inspect(complete("Huddle re")))
  assert_true(vim.deep_equal(complete("Huddle chat mock_c"), { "mock_claude", "mock_codex" }), "providers")
  assert_true(vim.deep_equal(complete("1,2Huddle resume mock_a"), { "mock_agy" }), "providers after a range")
  assert_true(#complete("Huddle next ") == 0 and #complete("Huddle resume mock_agy ") == 0, "nothing to complete")

  vim.cmd("Huddle chat mock_claude")
  local v = require("huddle.view").get(vim.api.nvim_get_current_buf())
  assert_true(v and v.session.provider_name == "mock_claude", "chat opens with the provider")

  vim.cmd("Huddle ref")
  assert_true(v:get_prompt_text() == "", "a chat is not a file to refer to")
  local file = vim.fn.tempname() .. ".txt"
  vim.fn.writefile({ "a", "b", "c" }, file)
  vim.cmd.edit(file)
  local file_buf = vim.api.nvim_get_current_buf()
  vim.cmd("2,3Huddle ref")
  local ref = "@" .. vim.fn.fnamemodify(file, ":.")
  assert_true(v:get_prompt_text():find(ref .. ":L2-L3", 1, true) ~= nil, v:get_prompt_text())
  v:clear_prompt()
  vim.cmd("Huddle ref")
  assert_true(vim.trim(v:get_prompt_text()) == ref, v:get_prompt_text())

  vim.cmd("Huddle log")
  assert_true(vim.api.nvim_buf_get_name(0) == vim.uv.fs_realpath(log_file) or vim.api.nvim_buf_get_name(0) == log_file, "log opens")
  vim.api.nvim_buf_delete(0, { force = true })
  vim.api.nvim_buf_delete(file_buf, { force = true })
  vim.api.nvim_buf_delete(v.buf, { force = true })
  os.remove(file)
end)

run_test("chats saved as buffer-chat are used until there is a huddle directory", function()
  local state = vim.fn.tempname()
  with_stubs(vim.fn, { stdpath = function() return state end }, function()
    assert_true(util.state_dir() == state .. "/huddle", "new installation")
    vim.fn.mkdir(state .. "/buffer-chat", "p")
    assert_true(util.state_dir() == state .. "/buffer-chat", "old chats")
    vim.fn.mkdir(state .. "/huddle", "p")
    assert_true(util.state_dir() == state .. "/huddle", "moved")
  end)
  vim.fn.delete(state, "rf")
end)

run_test("debug log file records trace and redacts secrets", function()
  local path = vim.fn.tempname()
  with_stubs(require("huddle.config").options, { log_file = path }, function()
    local rpc = require("huddle.jsonrpc").new({ cmd = {} })
    with_stubs(rpc._transport, { send = function() return true end }, function()
      rpc:request("initialize", {
        empty_obj = vim.empty_dict(),
        empty_arr = {},
        api_key = "secret123",
      }, vim.empty_fn)
    end)
  end)
  assert_true(vim.fn.filereadable(path) == 1, "log file should exist")
  local content = table.concat(vim.fn.readfile(path), "\n")
  os.remove(path)
  assert_true(content:find('"method":"initialize"', 1, true) ~= nil, "log should record initialize frame")
  assert_true(content:find('"empty_obj":{}', 1, true) ~= nil, "log should preserve empty_obj as {}")
  assert_true(content:find('"empty_arr":[]', 1, true) ~= nil, "log should preserve empty_arr as []")
  assert_true(content:find('"api_key":"[REDACTED]"', 1, true) ~= nil, "log should redact api_key")
  assert_true(content:find("secret123", 1, true) == nil, "log must not contain raw secret")
end)

run_test("util.extract_command_prefix generalizes safe tools and keeps dangerous/complex commands exact", function()
  for _, cmd in ipairs({ "git -C . status", "git --no-pager diff", "kubectl -n prod get pods", "sudo git -C . status", "timeout 10 python3 -c x", "nice git status", "env timeout 10 sh" }) do
    assert_true(util.extract_command_prefix(cmd) == nil, cmd)
  end
  local p, is_p = util.extract_command_prefix("pytest -q tests/run_tests.lua")
  assert_true(p == "pytest" and is_p == true, "expected pytest prefix, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("git status -s")
  assert_true(p == "git status" and is_p == true, "expected git status prefix, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("npm run test -- --watch")
  assert_true(p == "npm run test" and is_p == true, "expected npm run test prefix, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("sudo npm run test -- --watch")
  assert_true(p == "sudo npm run test" and is_p, "include the wrapped script name")
  for _, cmd in ipairs({ "npm run", "npm run --silent test", "sudo npm run", "sudo npm run --silent test", "env pnpm run -s test" }) do
    p, is_p = util.extract_command_prefix(cmd)
    assert_true(p == nil and is_p == false, cmd)
  end

  p, is_p = util.extract_command_prefix("sudo pacman -Syu")
  assert_true(p == nil and not is_p, "do not approve all sudo pacman operations")

  p, is_p = util.extract_command_prefix("rm -rf /tmp/foo")
  assert_true(p == "rm -rf /tmp/foo" and is_p == false, "expected exact rm command, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("python3 script.py")
  assert_true(p == "python3 script.py" and is_p == false, "expected exact python3 command, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("git status && git diff")
  assert_true(p == "git status && git diff" and is_p == false, "expected exact chained command, got " .. tostring(p))

  p, is_p = util.extract_command_prefix("echo $(whoami)")
  assert_true(p == nil and is_p == false, "expected nil for command containing parentheses, got " .. tostring(p))
end)

run_test("jsonrpc: server requests preserve false, default empty results and reply once", function()
  local sent = {}
  local rpc = require("huddle.jsonrpc").new({
    cmd = {}, jsonrpc_version = "2.0",
    on_request = function(method, params, reply)
      assert_true(method == "confirm", method)
      reply(params.answer)
      reply(nil, { code = -1, message = "late" })
    end,
  })
  rpc._transport.send = function(_, line)
    sent[#sent + 1] = vim.json.decode(line)
    return true
  end
  rpc:_on_line('{"id":"x","method":"confirm","params":{"answer":false}}')
  rpc:_on_line('{"id":0,"method":"confirm"}')
  assert_true(#sent == 2, vim.inspect(sent))
  assert_true(vim.deep_equal(sent[1], { jsonrpc = "2.0", id = "x", result = false }), vim.inspect(sent))
  assert_true(sent[2].id == 0 and vim.json.encode(sent[2].result) == "{}", vim.inspect(sent))
end)

run_test("jsonrpc: unsupported requests return method not found and notifications get no reply", function()
  local sent, notices = {}, {}
  local rpc = require("huddle.jsonrpc").new({
    cmd = {},
    on_notification = function(method, params) notices[#notices + 1] = { method, params } end,
  })
  rpc._transport.send = function(_, line)
    sent[#sent + 1] = vim.json.decode(line)
    return true
  end
  rpc:_on_line('{"method":"unknown","id":12}')
  rpc:_on_line('{"method":"progress","params":{"done":false}}')
  assert_true(#sent == 1 and sent[1].id == 12 and sent[1].error.code == -32601 and not sent[1].result, vim.inspect(sent))
  assert_true(vim.deep_equal(notices, { { "progress", { done = false } } }), vim.inspect(notices))
end)

run_test("jsonrpc: encoding failure never writes and releases the pending request", function()
  local rpc = require("huddle.jsonrpc").new({ cmd = {}, request_timeout_ms = 1000 })
  local errors = {}
  rpc._transport.send = function() error("unexpected write") end
  rpc:request("invalid", { value = function() end }, function(err) errors[#errors + 1] = err end)
  assert_true(not next(rpc._pending), "no pending request")
  rpc:stop()
  assert_true(#errors == 1 and errors[1].code == -32000 and errors[1].message:find("JSON encode failed", 1, true), vim.inspect(errors))
end)

run_test("jsonrpc: exit delivers the last response before failing all remaining requests once", function()
  local results, timers, exit = {}, {}, nil
  local rpc = require("huddle.jsonrpc").new({
    cmd = { "python3", "-c", [[import json, sys
requests = [json.loads(sys.stdin.readline()) for _ in range(3)]
sys.stdout.write(json.dumps({"id": requests[1]["id"], "result": False}))
sys.exit(7)]] },
    request_timeout_ms = 5000,
    on_exit = function(code) exit = { code, vim.tbl_count(results) } end,
  })
  assert(rpc:start())
  for i = 1, 3 do
    rpc:request("query", { n = i }, function(err, result)
      assert_true(not results[i], "duplicate callback")
      results[i] = { err = err, result = result }
    end)
    timers[i] = rpc._pending[i].timer
  end
  wait_for(function() return exit end, 3000, "RPC process exit")
  assert_true(vim.deep_equal(exit, { 7, 3 }), vim.inspect(exit))
  assert_true(not next(rpc._pending), "all pending requests cleared")
  rpc:stop()
  for i, timer in ipairs(timers) do
    assert_true(timer:is_closing(), "timer released")
    rpc:_on_line(vim.json.encode({ id = i, result = "late" }))
    if i == 2 then
      assert_true(results[i].result == false and not results[i].err, vim.inspect(results))
    else
      local err = results[i].err
      assert_true(err and err.code == -32000 and err.message:find("code=7", 1, true), vim.inspect(results))
    end
  end
end)

run_test("jsonrpc: a throwing callback cannot interrupt stop or exit cleanup", function()
  for _, how in ipairs({ "stop", "exit" }) do
    local finished, calls, timers = false, {}, {}
    local rpc = require("huddle.jsonrpc").new({
      cmd = {}, request_timeout_ms = 5000,
      on_exit = function() finished = true end,
    })
    rpc._transport.send = function() return true end
    rpc._transport.stop = function() finished = true end
    for i = 1, 3 do
      rpc:request("pending", {}, function(err)
        local first = not next(calls)
        assert_true(err.code == -32000 and not calls[i], "one failure per request")
        calls[i] = true
        if first then error("callback failed") end
      end)
      timers[i] = assert(rpc._pending[i].timer)
    end
    local ok, err = pcall(function()
      if how == "stop" then rpc:stop() else rpc._transport._opts.on_exit(7, 0) end
    end)
    assert_true(not ok and tostring(err):find("callback failed", 1, true), "original error reported")
    assert_true(finished and vim.tbl_count(calls) == 3 and not next(rpc._pending), how .. " cleanup")
    for _, timer in ipairs(timers) do assert_true(timer:is_closing(), "timer released") end
  end
end)

run_test("jsonrpc: late, invalid and duplicate responses cannot complete another request", function()
  local rpc = require("huddle.jsonrpc").new({ cmd = {} })
  local sent, results = {}, {}
  rpc._transport.send = function(_, line)
    table.insert(sent, vim.json.decode(line))
    return true
  end
  local function reply(err, result)
    table.insert(results, err and err.code or result)
  end
  rpc:request("slow", {}, reply, 10)
  rpc:request("next", {}, reply)
  wait_for(function() return #results > 0 end, 1000, "request timeout")
  rpc:_on_line("not JSON")
  rpc:_on_line(vim.json.encode({ id = sent[1].id, result = "late" }))
  local line = vim.json.encode({ id = sent[2].id, result = "ok" })
  rpc:_on_line(line)
  rpc:_on_line(line)
  rpc:stop()
  assert_true(vim.deep_equal(results, { -32001, "ok" }), vim.inspect(results))
end)

run_test("jsonrpc: send failure releases its timer and reports the error only once", function()
  local rpc = require("huddle.jsonrpc").new({ cmd = {}, request_timeout_ms = 1000 })
  local timer, calls, failure = nil, 0, nil
  rpc._transport.send = function(_, line)
    timer = rpc._pending[vim.json.decode(line).id].timer
    return false, "pipe closed"
  end
  rpc:request("status", {}, function(err)
    calls, failure = calls + 1, err
  end)
  assert_true(timer:is_closing() and not next(rpc._pending), "timer and pending entry released")
  rpc:stop()
  assert_true(calls == 1 and failure.code == -32000 and failure.message == "pipe closed", vim.inspect(failure))
end)

run_test("transport: missing executable fails without leaving a writable process", function()
  local transport = require("huddle.transport")
  for _, cmd in ipairs({ {}, { vim.fn.tempname() } }) do
    local t = transport.new({ cmd = cmd, on_line = function() end })
    local ok, err = t:start()
    assert_true(not ok and type(err) == "string" and err ~= "", tostring(err))
    assert_true(not t:is_running() and not t:send("test") and not t:signal(15), "no process")
    t:stop()
  end
end)

run_test("transport: split UTF-8, CRLF and multiple frames survive arbitrary read boundaries", function()
  local received, pipe, exit = {}, nil, nil
  local transport = require("huddle.transport").new({
    cmd = { "stub" },
    on_line = function(line) received[#received + 1] = line end,
    on_exit = function() received[#received + 1] = "exit" end,
  })
  with_stubs(vim, { system = function(_, opts, on_exit)
    pipe, exit = opts, on_exit
    return {}
  end }, function()
    assert(transport:start())
  end)
  local first = '{"text":"中文"}'
  pipe.stdout(nil, first:sub(1, 10))
  pipe.stdout(nil, first:sub(11) .. "\r")
  pipe.stdout(nil, "\nsecond\n\r\nthird\nlast")
  pipe.stdout(nil, nil)
  exit({ code = 0 })
  wait_for(function() return received[#received] == "exit" end, 1000, "last frame")
  assert_true(vim.deep_equal(received, { first, "second", "third", "last", "exit" }), vim.inspect(received))
end)

run_test("transport: flushes stdout and stderr without final newlines before exit", function()
  local out, errors, exit = {}, {}, nil
  local t = require("huddle.transport").new({
    cmd = { "python3", "-c", [[import sys
sys.stdout.write("one\r\n\ntwo\r")
sys.stderr.write("warning\r\ndetail")
sys.exit(7)]] },
    on_line = function(line) table.insert(out, line) end,
    on_stderr = function(line) table.insert(errors, line) end,
    on_exit = function(code) exit = { code, #out, #errors } end,
  })
  local ok, err = t:start()
  assert_true(ok, tostring(err))
  wait_for(function() return exit ~= nil end, 3000, "python exit")
  assert_true(vim.deep_equal(exit, { 7, 2, 2 }), vim.inspect(exit))
  assert_true(vim.deep_equal(out, { "one", "two" }), vim.inspect(out))
  assert_true(vim.deep_equal(errors, { "warning", "detail" }), vim.inspect(errors))
  assert_true(not t:is_running() and not t:send("late"), "closed on exit")
end)

run_test("transport: stop escalates once when the process ignores SIGTERM", function()
  local signals, exited = {}, false
  local t = require("huddle.transport").new({
    cmd = { "stub" }, on_line = function() end, on_exit = function() exited = true end,
  })
  with_stubs(vim, { system = function(_, _, on_exit)
    return {
      write = function() end,
      kill = function(_, sig)
        table.insert(signals, sig)
        if sig == 9 then on_exit({ signal = sig }) end
      end,
    }
  end }, function()
    assert_true(t:start(), "stub started")
  end)
  t:stop()
  local timer = t._kill_timer
  t:stop()
  wait_for(function() return exited end, 3500, "forced exit")
  assert_true(vim.deep_equal(signals, { 15, 9 }), vim.inspect(signals))
  assert_true(timer:is_closing() and not t._kill_timer, "kill timer released")
end)

run_test("health: reports configured executables, missing CLIs and unknown adapters", function()
  local cfg = require("huddle.config").options
  local ok, warnings = {}, {}
  with_stubs(cfg, { providers = {
    found = { adapter = "codex", cmd = { "python3" } },
    missing = { adapter = "claude", cmd = { vim.fn.tempname() } },
    unknown = { adapter = "unknown" },
  } }, function()
    with_stubs(vim.health, {
      start = function() end, info = function() end,
      ok = function(msg) table.insert(ok, msg) end,
      warn = function(msg) table.insert(warnings, msg) end,
    }, require("huddle.health").check)
  end)
  assert_true(table.concat(ok):find("provider 'found': 'python3' found", 1, true), vim.inspect(ok))
  local text = table.concat(warnings, "\n")
  assert_true(text:find("provider 'missing': [^\n]+not found") and text:find("provider 'unknown': unknown CLI adapter"), text)
end)

run_test(":Huddle completes after command modifiers, a range, and another command", function()
  local function complete(line) return vim.fn.getcompletion(line, "cmdline") end
  for line, want in pairs({
    ["silent Huddle si"] = { "sidebar" },
    ["silent! vert Huddle ch"] = { "channel", "chat" },
    ["vert Huddle chat mock_c"] = { "mock_claude", "mock_codex" },
    ["keepjumps 1,2Huddle re"] = { "ref", "resume" },
    ["'<,'>Huddle re"] = { "ref", "resume" },
    ["only | Huddle resume mock_a"] = { "mock_agy" },
    ["silent Huddle next "] = {},
  }) do
    assert_true(vim.deep_equal(complete(line), want), line .. ": " .. vim.inspect(complete(line)))
  end
  -- Neovim does not ask plugins after the bar of commands with an expression, such as `:echo`.
  vim.api.nvim_create_user_command("TestBar", function() end, { nargs = "*", bar = true })
  for line, want in pairs({
    ["TestBar 'Huddle something' | Huddle si"] = { "sidebar" },
    ["TestBar Huddle chat x | silent Huddle resume mock_a"] = { "mock_agy" },
    ["TestBar Huddle chat | only | vert Huddle ch"] = { "channel", "chat" },
    ["edit Huddle\\ chat | Huddle si"] = { "sidebar" },
    -- These take the rest of the line.
    ["bufdo Huddle chat mock_c"] = { "mock_claude", "mock_codex" },
    ["g/Huddle x/Huddle si"] = { "sidebar" },
    ["bufdo silent Huddle si"] = { "sidebar" },
    ["bufdo Huddle re"] = { "ref", "resume" },
    -- After an unknown subcommand there is nothing to offer, as without them.
    ["bufdo Huddle nonsense si"] = {},
    ["bufdo Huddle nonsense "] = {},
    ["silent bufdo vert Huddle nonsense si"] = {},
    ["g/a/Huddle nonsense si"] = {},
    ["g/Huddle x/Huddle nonsense si"] = {},
    ["silent Huddle nonsense si"] = {},
    -- The name in a pattern before the command, and in an argument after it.
    ["filter /Huddle / Huddle si"] = { "sidebar" },
    ["/Huddle x/Huddle si"] = { "sidebar" },
    ["Huddle chat Huddle si"] = {},
    ["Huddle resume Huddle mock_a"] = {},
    ["'<,'>Huddle chat Huddle si"] = {},
    ["Huddle chat | Huddle si"] = {},
    ["Huddle nonsense si"] = {},
    -- Marks that are not set yet, and a short name.
    ["silent 'x,'yHuddle si"] = { "sidebar" },
    ["1,'yHuddle chat mock_a"] = { "mock_agy" },
    ["Hud si"] = { "sidebar" },
    ["  :Huddle si"] = { "sidebar" },
  }) do
    assert_true(vim.deep_equal(complete(line), want), line .. ": " .. vim.inspect(complete(line)))
  end
  vim.api.nvim_del_user_command("TestBar")
  assert_true(vim.deep_equal(complete("bufdo Huddle "), complete("Huddle ")) and #complete("Huddle ") > 0, "all subcommands")
  -- The names of channels depend on the directory, but not on the modifier.
  local channels = complete("Huddle channel ")
  assert_true(#channels > 0 and vim.deep_equal(complete("vert Huddle channel "), channels), vim.inspect(channels))
end)

run_test(":Huddle ref and log say why they do nothing, and so does an unknown subcommand", function()
  local view = require("huddle.view")
  local notes = {}
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  t.with_stubs(util, { notify = function(m) notes[#notes + 1] = m end }, function()
    t.with_stubs(view, { current_or_last = function() end }, function() vim.cmd("Huddle ref") end)
    t.with_stubs(require("huddle.config").options, { log_file = false }, function() vim.cmd("Huddle log") end)
    vim.cmd("Huddle nonsense")
  end)
  assert_true(#notes == 3 and notes[1] == "no active huddle buffer" and notes[2]:find("debug logging is disabled", 1, true), vim.inspect(notes))
  assert_true(notes[3]:find("unknown subcommand 'nonsense'; use channel, chat, log", 1, true) ~= nil, vim.inspect(notes))
  assert_true(vim.api.nvim_get_current_buf() == buf, "nothing opens")
  vim.api.nvim_buf_delete(buf, { force = true })
end)

run_test("the functions of the module act on the current chat, or else on the last one", function()
  local a = bc.open({ provider = "mock_claude" })
  local b = bc.open({ provider = "mock_codex" })
  local calls = {}
  for name, v in pairs({ a = a, b = b }) do
    v.session.cancel = function() table.insert(calls, name .. " cancel") end
    v.session.pending_permissions = { { perm_state = "pending", options = { { kind = "allow_once", optionId = name } } } }
    v.session.resolve_permission = function(_, _, option) table.insert(calls, name .. " " .. tostring(option and option.optionId)) end
  end
  a.session.stop = function() table.insert(calls, "a stop") end
  b.session.stop = function() table.insert(calls, "b stop") end
  local function all()
    calls = {}
    bc.cancel()
    bc.stop()
    bc.approve("allow_once")
    return table.concat(calls, ", ")
  end
  local other = vim.api.nvim_create_buf(false, true)
  local ok, err = pcall(function()
    vim.api.nvim_set_current_buf(a.buf)
    assert_true(all() == "a cancel, a stop, a a", vim.inspect(calls))
    vim.api.nvim_set_current_buf(b.buf)
    vim.api.nvim_set_current_buf(other)
    assert_true(all() == "b cancel, b stop, b b", vim.inspect(calls))
    t.with_stubs(require("huddle.view"), { current_or_last = function() end }, function()
      assert_true(all() == "", "no chat")
    end)
  end)
  for _, v in ipairs({ a, b }) do
    v.session.cancel, v.session.stop, v.session.resolve_permission, v.session.pending_permissions = nil, nil, nil, {}
  end
  for _, buf in ipairs({ a.buf, b.buf, other }) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  assert_true(ok, tostring(err))
end)

run_test("setup is silent about the bundled skills that it installed, and names only the others", function()
  local config, skills = require("huddle.config"), require("huddle.skills")
  local notes, results = {}, nil
  t.with_stubs(config, { setup = function() return { skills = { auto_install = true } } end }, function()
    t.with_stubs(skills, { install = function() return results end }, function()
      t.with_stubs(util, { notify = function(m) notes[#notes + 1] = m end }, function()
        results = { { status = "installed", adapters = { "claude" }, skill = "x", path = "/x" } }
        bc.setup()
        assert_true(#notes == 0, vim.inspect(notes))
        results[2] = { status = "error", err = "read-only disk", adapters = { "codex" }, skill = "y", path = "/y" }
        bc.setup()
        assert_true(#notes == 1 and notes[1]:find("read-only disk", 1, true) and not notes[1]:find("/x", 1, true), vim.inspect(notes))
      end)
    end)
  end)
end)
