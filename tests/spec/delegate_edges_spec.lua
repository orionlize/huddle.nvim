local t = require("helpers")

local function assign(h, task, resume)
  local tasks = { { agent = "qa", task = task, resume = resume } }
  h.done("lead", "```huddle-delegate\n" .. vim.json.encode({ tasks = tasks }) .. "\n```")
end

t.run_test("delegate: a failed follow-up updates the session context even without an answer", function()
  t.with_group(function(h)
    h.say("/add mock_codex:lead")
    h.say("/add mock_claude:qa")
    h.say("/delegate @lead CHECK THE PATCH")
    local prompt = h.wait_prompt("lead", 1)
    assert(prompt:find("Do not leave out a check", 1, true))
    assert(prompt:find("small follow-up", 1, true))
    assert(prompt:find("Put small things that belong together into one task", 1, true))
    assign(h, "Inspect")
    h.wait_prompt("qa", 1)
    local member = h.member("qa")
    member.session_id = "inspection"
    member.usage = { used = 20, size = 100 }
    local first = h.running("qa")
    h.done("qa", "FIRST FINDING")
    h.wait_prompt("lead", 2)
    local key = first.thread or "qa"

    -- A restarted CLI can report a new count before reporting the window size.
    member.usage = { used = 31 }
    assert(h.g:_is_full(key), "use the current count with the saved window")
    member.usage = { used = 30, size = 100 }
    assign(h, "Verify", first.result.id)
    h.wait_prompt("qa", 2)
    assert(h.member("qa") == member, "30% still fits")
    member.usage = { used = 31, size = 100 }
    h.finish.qa({ message = "interrupted" }, nil)
    h.wait_prompt("lead", 3)
    member.usage = nil
    assert(h.g:_is_full(key), "the failed turn supersedes the first answer")
    assign(h, "Try again", first.result.id)
    local retry = h.wait_prompt("qa", 3)
    assert(h.member("qa") ~= member and retry:find("FIRST FINDING", 1, true))
    assert(retry:find("CHECK THE PATCH", 1, true) and not retry:find("follows your answer", 1, true))
    h.member("qa").session_id = "replacement"
    h.member("qa").usage = { used = 1, size = 100 }
    h.done("qa", "Verified")
    h.wait_prompt("lead", 4)
    h.done("lead", "Done")

    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.wait(30)
    h.open()
    assert(h.g._session_ids[key] == "inspection")
    assert(h.g:_is_full(key), "ignore the newer answer from the replacement session")
  end)
end)

t.run_test("delegate: a live window overrides the log and a zero window uses the token limit", function()
  local member = { session_id = "qa", usage = { used = 31, size = 200 } }
  local group = {
    members = { qa = member },
    messages = { { session_id = "qa", context = { used = 40, size = 100 } } },
  }
  local is_full = require("huddle.group")._Group._is_full
  assert(not is_full(group, "qa"), "the CLI now reports a larger window")
  member.usage = { used = 200000, size = 0 }
  assert(not is_full(group, "qa"), "zero is an unknown size")
  member.usage.used = 200001
  assert(is_full(group, "qa"), "over the fallback limit")
end)
