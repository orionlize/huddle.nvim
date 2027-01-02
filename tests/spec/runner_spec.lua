local t = require("helpers")

-- Give the real runner a private spec directory. Neither a deliberate failure
-- nor the parent process's shard selection should affect another test.
local function run_fixture(lines, shard, names)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/spec", "p")
  vim.fn.writefile(vim.fn.readfile(t.root .. "/tests/run_tests.lua"), dir .. "/run_tests.lua")
  vim.fn.writefile({
    ("vim.opt.rtp:prepend(%q)"):format(t.root),
    ("return dofile(%q)"):format(t.root .. "/tests/helpers.lua"),
  }, dir .. "/helpers.lua")
  if lines then
    local setup = { 'local t = require("helpers")', 'local test = t.run_test' }
    vim.fn.writefile(vim.list_extend(setup, lines), dir .. "/spec/fixture_spec.lua")
  end
  local cmd = vim.list_extend({ vim.v.progpath, "-l", dir .. "/run_tests.lua" }, names or {})
  local result = vim.system(cmd, {
    env = { TEST_SHARD = shard or "1/1" },
  }):wait(10000)
  vim.fn.delete(dir, "rf")
  return result.code, result.stdout .. result.stderr
end

t.run_test("runner: scheduled and deferred errors fail their own tests", function()
  local code, output = run_fixture({
    'test("queued", function() vim.schedule(function() error("queued failure") end) end)',
    'test("timer", function()',
    '  local fired = false',
    '  vim.defer_fn(function() fired = true error("timer failure") end, 1)',
    '  t.wait_for(function() return fired end, 1000, "timer")',
    'end)',
    'test("next", function() end)',
  })
  assert(code == 1 and output:find("Summary: 1 passed, 2 failed", 1, true), output)
  for _, part in ipairs({ "FAIL: queued", "queued failure", "FAIL: timer", "timer failure", "PASS: next" }) do
    assert(output:find(part, 1, true), output)
  end
end)

t.run_test("runner: handled errors and expected error notifications stay visible and pass", function()
  local code, output = run_fixture({
    'test("expected", function()',
    '  assert(not pcall(error, "handled"))',
    '  vim.schedule(function() vim.notify("expected refusal", vim.log.levels.ERROR) end)',
    'end)',
  })
  assert(code == 0 and output:find("expected refusal", 1, true) and output:find("Summary: 1 passed, 0 failed", 1, true), output)
end)

t.run_test("runner: invalid shard selections fail before running a test", function()
  for _, shard in ipairs({ "0/1", "1/0", "3/2", "bad" }) do
    local code, output = run_fixture({ 'test("unused", function() end)' }, shard)
    assert(code ~= 0 and output:find("Invalid TEST_SHARD", 1, true), output)
  end
end)

t.run_test("runner: unknown spec aborts before earlier valid specs run", function()
  local code, output = run_fixture({ 'test("unused", function() end)' }, nil, { "fixture", "missing" })
  assert(code == 1 and output:find("no such spec: missing", 1, true), output)
  assert(not output:find("PASS: unused", 1, true), output)
end)

t.run_test("runner: an empty directory and a spec without tests fail", function()
  for _, lines in ipairs({ false, {} }) do
    local code, output = run_fixture(lines)
    assert(code == 1 and output:find("Summary: 0 passed, 0 failed, 0 skipped", 1, true), output)
  end
end)

t.run_test("runner: a valid shard with no selected test fails", function()
  local code, output = run_fixture({ 'test("unused", function() end)' }, "2/2")
  assert(code == 1 and output:find("Summary: 0 passed, 0 failed, 0 skipped", 1, true), output)
  assert(not output:find("unused", 1, true), output)
end)

t.run_test("runner: shards partition registrations once in round-robin order", function()
  local seen = {}
  for shard = 1, 3 do
    local code, output = run_fixture({ 'for i = 1, 8 do test("case" .. i, function() end) end' }, shard .. "/3")
    assert(code == 0 and output:find("0 failed, 0 skipped", 1, true), output)
    for name in output:gmatch("PASS: case(%d+)") do
      local id = tonumber(name)
      assert(not seen[id] and (id - 1) % 3 + 1 == shard, output)
      seen[id] = true
    end
  end
  assert(vim.tbl_count(seen) == 8)
  for i = 1, 8 do assert(seen[i], "missing case " .. i) end
end)

t.run_test("runner: a skipped test is selected and reports its reason without a pass", function()
  local code, output = run_fixture({ 'test("optional", function() return t.skip("wrong version") end)' })
  assert(code == 0 and output:find("SKIP: optional (wrong version)", 1, true), output)
  assert(output:find("Summary: 0 passed, 0 failed, 1 skipped", 1, true), output)
end)

t.run_test("runner: explicit false fails with or without a reason, nil still passes", function()
  local code, output = run_fixture({
    'test("plain", function() return false end)',
    'test("detail", function() return false, "bad state" end)',
    'test("nil", function() return nil end)',
  })
  assert(code == 1 and output:find("Summary: 1 passed, 2 failed, 0 skipped", 1, true), output)
  assert(output:find("test returned false", 1, true) and output:find("bad state", 1, true), output)
  assert(output:find("PASS: nil", 1, true), output)
end)

t.run_test("runner: an async failure overrides a skip and preserves a synchronous failure", function()
  local code, output = run_fixture({
    'test("both", function()',
    '  vim.schedule(function() error("queued error") end)',
    '  error("direct error")',
    'end)',
    'test("last", function()',
    '  vim.schedule(function() error("final error") end)',
    '  return t.skip("unavailable")',
    'end)',
  })
  assert(code == 1 and output:find("Summary: 0 passed, 2 failed, 0 skipped", 1, true), output)
  for _, part in ipairs({ "direct error", "queued error", "final error", "FAIL: last" }) do
    assert(output:find(part, 1, true), output)
  end
end)

t.run_test("runner: queued errors after the last test fail the suite", function()
  local code, output = run_fixture({
    'test("done", function() end)',
    'vim.schedule(function() error("outside test") end)',
  })
  assert(code == 1 and output:find("Summary: 1 passed, 1 failed, 0 skipped", 1, true), output)
  assert(output:find("FAIL: unclaimed callback error", 1, true) and output:find("outside test", 1, true), output)
end)
