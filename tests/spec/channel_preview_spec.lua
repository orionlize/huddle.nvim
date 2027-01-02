local t = require("helpers")
local channels = require("huddle.channels")
local group = require("huddle.group")

local encode = vim.json.encode
local long_text = string.rep("x", 64 * 1024 + 1)
local earlier = encode({ from = "user", text = "earlier", time = 1 })

local function preview(lines)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/dev.jsonl"
  local ok, msg = pcall(function()
    assert(vim.fn.writefile(lines, path) == 0)
    return channels.last_message(path)
  end)
  vim.fn.delete(dir, "rf")
  if not ok then error(msg, 0) end
  return assert(msg, "missing channel preview")
end

t.run_test("channel preview: a final answer larger than 64 KiB is returned in full", function()
  local msg = preview({
    earlier,
    encode({ from = "dev", id = 1, text = long_text, time = 2 }),
  })
  t.assert_true(msg.id == 1 and msg.text == long_text, "expected the entire final answer")
end)

t.run_test("channel preview: a tail of internal, recalled and broken lines falls back to the last public message", function()
  local msg = preview({
    earlier,
    encode({ from = "user", text = "latest public", time = 2 }),
    encode({ from = "dev", step_id = "run/1", text = long_text, time = 3 }),
    encode({ from = "reviewer", step_id = "run/2", text = "internal", time = 4 }),
    encode({ from = "user", recalled = true, text = "", time = 5 }),
    '{"from":"user","text":',
  })
  t.assert_true(msg.text == "latest public", "expected the last public message before the tail")
end)

t.run_test("channel preview: a complete answer in the tail avoids loading the full log", function()
  t.with_stubs(group, {
    load_messages = function() error("unexpected full log read") end,
  }, function()
    local msg = preview({
      encode({ from = "user", text = long_text, time = 1 }),
      encode({ from = "dev", id = 1, text = "answer", time = 2 }),
      encode({ from = "user", recalled = true, text = "", time = 3 }),
    })
    t.assert_true(msg.id == 1 and msg.text == "answer", "expected the complete answer in the tail")
  end)
end)
