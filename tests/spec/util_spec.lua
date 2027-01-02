---Boundary tests for huddle.util helpers.
local t = require("helpers")
local config = require("huddle.config")
local util = require("huddle.util")

local assert_true = t.assert_true
local run_test = t.run_test

run_test("util: get_field, strip_ansi OSC, shorten_path, and format_cost/secs", function()
  -- get_field preserves explicit false instead of falling through to snake_case
  assert_true(util.get_field({ camelKey = false, snake_key = true }, "camelKey", "snake_key") == false, "false camel must not fall through")
  assert_true(util.get_field({ snake_key = "v" }, "camelKey", "snake_key") == "v", "snake fallback")
  assert_true(util.get_field(nil, "a", "b") == nil, "nil table")

  -- strip_ansi strips both CSI and OSC sequences
  assert_true(util.strip_ansi("\27]0;Window Title\7\27[31mred\27[0m") == "red", "OSC + CSI")
  assert_true(util.strip_ansi("") == "" and util.strip_ansi(nil) == "", "empty/nil")

  -- shorten_path handles trailing slash and refuses partial directory prefix match
  assert_true(util.shorten_path("/tmp/proj/lua/a.lua", "/tmp/proj/") == "lua/a.lua", "inside cwd with trailing slash")
  assert_true(util.shorten_path("/tmp/proj2/a.lua", "/tmp/proj") == "/tmp/proj2/a.lua", "must not strip /tmp/proj from /tmp/proj2")

  -- format_cost & format_secs
  assert_true(util.format_cost(0.0045) == "$0.0045" and util.format_cost(0.01) == "$0.01" and util.format_cost(1.236) == "$1.24", "format_cost")
  assert_true(util.format_secs(5) == "5s" and util.format_secs(65) == "1m 05s" and util.format_secs(3665) == "1h 01m", "format_secs")
end)

local function logged(payload)
  local path = vim.fn.tempname()
  local ok, lines = pcall(function()
    t.with_stubs(config.options, { log_file = path }, function()
      util.log("test", payload)
    end)
    return vim.fn.readfile(path)
  end)
  os.remove(path)
  assert_true(ok and #lines == 1, "expected one log entry")
  assert_true(not lines[1]:find("SYNTHETIC_", 1, true), "sensitive placeholder leaked into the log")
  local json = lines[1]:match("^%S+ %[test%] (.+)$")
  return vim.json.decode(json)
end

run_test("util.log: redact sensitive strings and truncate uninspected tables", function()
  local payload = {
    Authorization = "SYNTHETIC_AUTH",
    x_api_key = "SYNTHETIC_KEY",
    csrfToken = "SYNTHETIC_CSRF",
    token = 42,
    method = "initialize",
  }
  local boundary = payload
  for _ = 1, 6 do
    boundary.child = {}
    boundary = boundary.child
  end
  boundary.status = "ready"
  boundary.password = "SYNTHETIC_BOUNDARY"
  boundary.child = { password = "SYNTHETIC_DEEP", nested = { apiKey = "SYNTHETIC_DEEPER" } }
  local entry = logged(payload)
  assert_true(entry.method == "initialize" and entry.token == 42)
  for _, key in ipairs({ "Authorization", "x_api_key", "csrfToken" }) do
    assert_true(entry[key] == "[REDACTED]", key)
  end
  for _ = 1, 6 do entry = entry.child end
  assert_true(entry.status == "ready" and entry.password == "[REDACTED]")
  assert_true(entry.child == "[TRUNCATED]", "stop before exposing the uninspected subtree")
  assert_true(payload.Authorization == "SYNTHETIC_AUTH", "logging modified Authorization")
  assert_true(payload.x_api_key == "SYNTHETIC_KEY", "logging modified x_api_key")
  assert_true(payload.csrfToken == "SYNTHETIC_CSRF", "logging modified csrfToken")
  assert_true(boundary.password == "SYNTHETIC_BOUNDARY", "logging modified boundary.password")
  assert_true(boundary.child.password == "SYNTHETIC_DEEP", "logging must not modify the payload")
end)

run_test("util.log: cycles produce bounded JSON with usable shallow fields", function()
  local payload = { status = "pending", accessToken = "SYNTHETIC_CYCLE" }
  payload.child = payload
  local entry = logged(payload)
  assert_true(entry.status == "pending" and entry.accessToken == "[REDACTED]")
  for _ = 1, 7 do
    if type(entry) ~= "table" then break end
    entry = entry.child
  end
  assert_true(entry == "[TRUNCATED]" and payload.child == payload)
  assert_true(payload.accessToken == "SYNTHETIC_CYCLE", "logging modified accessToken")
end)

run_test("util: extract_command_prefix and definition_names boundary cases", function()
  -- Non-string / empty / newline / >120 chars exact command
  assert_true(util.extract_command_prefix(nil) == nil, "nil")
  assert_true(util.extract_command_prefix("   ") == nil, "blank")
  assert_true(util.extract_command_prefix("echo a\necho b") == nil, "newline")
  local long_cmd = "rm -rf /tmp/" .. ("a"):rep(120)
  assert_true(util.extract_command_prefix(long_cmd) == nil, ">120 chars exact command")
  local long_chain = "echo a && " .. ("b"):rep(120)
  assert_true(util.extract_command_prefix(long_chain) == nil, ">120 chars chained command")

  -- Wrapper + exact vs wrapper + wrapper vs wrapper + plain executable
  local p, is_p = util.extract_command_prefix("sudo rm -rf /tmp/x")
  assert_true(p == "sudo rm -rf /tmp/x" and is_p == false, vim.inspect({ p, is_p }))
  p, is_p = util.extract_command_prefix("sudo env git status")
  assert_true(p == nil and is_p == false, vim.inspect({ p, is_p }))
  p, is_p = util.extract_command_prefix("sudo pytest -q")
  assert_true(p == "sudo pytest" and is_p == true, vim.inspect({ p, is_p }))

  -- definition_names
  local names, invalid = util.definition_names({
    zeta = { a = 1 },
    alpha = { b = 2 },
    disabled = false,
    bad_str = "nope",
    [1] = { c = 3 },
  })
  assert_true(vim.deep_equal(names, { "alpha", "zeta" }), vim.inspect(names))
  assert_true(#invalid == 2 and invalid[1]:find("%[1%] has no name") ~= nil and invalid[2]:find("bad_str has to be a table or false", 1, true) ~= nil, vim.inspect(invalid))
end)

run_test("util: character and line limits count visible Unicode text and omitted lines separately", function()
  local text = "\27[31m甲乙\27[0m\n🙂x\nlast"
  local lines, cut, omitted = util.truncate_text(text, 0, 4)
  assert(cut and omitted == 1 and vim.deep_equal(lines, { "甲乙", "🙂" }))
  lines, cut, omitted = util.truncate_text(text, 1, 4)
  assert(cut and omitted == 2 and vim.deep_equal(lines, { "甲乙" }))
  local full, shortened = util.truncate_chars("甲乙", 0)
  assert(full == "甲乙" and not shortened)
  assert(util.shorten_path(nil) == "" and #util.flatten_select_options(nil) == 0)
end)

run_test("util: pretty JSON preserves null, empty containers and deep nested values", function()
  local obj = { absent = vim.NIL, list = {}, dict = vim.empty_dict() }
  for _ = 1, 13 do obj = { child = obj } end
  local json = util.pretty_json({ nested = obj, empty = {}, absent = vim.NIL, dict = vim.empty_dict() })
  local decoded = vim.json.decode(json)
  assert(decoded.absent == vim.NIL and vim.islist(decoded.empty) and not vim.islist(decoded.dict))
  assert(vim.deep_equal(decoded.nested, obj))
end)

run_test("util: non-plain executables and wrapper options never broaden approval beyond 120 bytes", function()
  for _, head in ipairs({ "sudo -u user ", "sudo rm ", '"./my program" ' }) do
    local exact = head .. ("a"):rep(120 - #head)
    local cmd, prefix = util.extract_command_prefix(exact)
    assert(cmd == exact and prefix == false, exact)
    cmd, prefix = util.extract_command_prefix(exact .. "x")
    assert(cmd == nil and prefix == false, exact)
  end
end)

run_test("util.log: create missing parent directories and tolerate an unwritable destination", function()
  local dir = vim.fn.tempname()
  local path = dir .. "/nested/log"
  local ok, err = pcall(function()
    t.with_stubs(config.options, { log_file = path }, function() util.log("out", "hello") end)
    t.with_stubs(config.options, { log_file = path .. "/child" }, function() util.log("out", "lost") end)
    local lines = vim.fn.readfile(path)
    assert(#lines == 1 and lines[1]:find("[out] hello", 1, true))
  end)
  vim.fn.delete(dir, "rf")
  assert(ok, err)
end)

run_test("util: ASCII previews still obey limits when the editor cannot count characters", function()
  t.with_stubs(vim.fn, { strchars = function() error("unavailable") end }, function()
    local text, cut = util.truncate_chars("abcd", 3)
    assert(text == "abc" and cut)
    text, cut = util.truncate_chars("abc", 3)
    assert(text == "abc" and not cut)
  end)
end)

run_test("util: pretty_json falls back to compact JSON and then a printable value", function()
  local callback = function() end
  assert_true(util.pretty_json(callback) == tostring(callback))
  local plain = { a = 1, b = 2 }
  local unsupported = { a = callback, b = 2 }
  t.with_stubs(table, { sort = function() error("cannot order keys") end }, function()
    assert_true(util.pretty_json(plain) == vim.json.encode(plain))
    assert_true(util.pretty_json(unsupported) == tostring(unsupported))
  end)
end)
