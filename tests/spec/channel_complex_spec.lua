---Channel workflows across providers, independent branches and restarts.
local t = require("helpers")
local config = require("huddle.config")
local check = t.assert_true

local function contains(prompt, part)
  check(prompt:find(part, 1, true) ~= nil, "missing " .. part .. " in " .. prompt)
end

-- Every step runs, and two of them at the same time.
local checked = { steps = {
  { agent = "dev", role = "developer", prompt = "{goal}" },
  { agent = "reviewer", role = "reviewer", after = "dev", prompt = "Review this: {goal}" },
  { agent = "tester", role = "developer", after = "dev", prompt = "Test this: {goal}" },
  { agent = "dev", after = { "reviewer", "tester" }, prompt = "Fix what was found" },
} }
local feature = "/workflow checked mock_claude:dev mock_codex:reviewer mock_agy:tester "

local function with_checked(fn)
  t.with_stubs(config.options, { workflows = { checked = checked } }, function()
    t.with_group(fn)
  end)
end

t.run_test("channel: a workflow goes through all three mock CLI protocols and back to dev", function()
  with_checked(function(h)
    -- Keep the real send_prompt on each driver, recording what reaches the CLI.
    local prompts = {}
    h.g._new_member = function(self, key, provider)
      local member, err = h.group._Group._new_member(self, key, provider)
      if member then
        local name = member.group_name
        local send = member.driver.send_prompt
        member.driver.send_prompt = function(driver, prompt, ...)
          prompts[name] = prompts[name] or {}
          table.insert(prompts[name], prompt)
          return send(driver, prompt, ...)
        end
      end
      return member, err
    end
    h.say("/pin 保留旧版接口")
    local goal = "支持批量导入 100% 的订单\n重复提交不扣库存，失败时回滚"
    h.say(feature .. goal)
    t.wait_for(function() return not h.g:is_busy() end, 10000, "feature workflow")
    check(vim.tbl_isempty(h.g.topics), "workflow creates no channel bots")
    check(#h.g._tasks == 0 and #h.g:retryable() == 0, h.text())
    check(#(prompts.dev or {}) == 2, h.text())
    contains(prompts.dev[1], goal)
    for _, name in ipairs({ "reviewer", "tester" }) do
      check(#(prompts[name] or {}) == 1, name)
      contains(prompts[name][1], goal)
      contains(prompts[name][1], "保留旧版接口")
      contains(prompts[name][1], "Claude reply done!")
    end
    contains(prompts.dev[2], "Codex reply!")
    contains(prompts.dev[2], "Here is code:")
    local last = h.g.messages[#h.g.messages]
    check(last.from == "checked" and last.id == 1, h.text())
    contains(last.text, "Claude reply done!")
    h.lacks("Should not duplicate")
  end)
end)

t.run_test("channel: independent checks start as their own inputs arrive, then join once", function()
  local workflows = { checkout = { steps = {
    { agent = "api", provider = "mock_claude", prompt = "Implement API: {goal}" },
    { agent = "ui", provider = "mock_codex", prompt = "Implement UI: {goal}" },
    { agent = "browser", provider = "mock_agy", role = "developer", after = "ui", prompt = "Test checkout" },
    { agent = "audit", provider = "mock_codex", role = "reviewer", after = "api", prompt = "Review payment" },
    { agent = "api", after = { "browser", "audit" }, prompt = "Resolve findings" },
  } } }
  t.with_stubs(config.options, { workflows = workflows }, function()
    t.with_group(function(h)
      h.say("/workflow checkout prevent double charges")
      h.wait_prompt("api", 1)
      h.wait_prompt("ui", 1)
      check(not h.prompts.browser and not h.prompts.audit, "checks started early")
      h.done("ui", "UI_READY")
      contains(h.wait_prompt("browser", 1), "UI_READY")
      h.done("browser", "DOUBLE_CLICK")
      check(not h.prompts.audit, "audit must wait for api")
      h.done("api", "API_READY")
      contains(h.wait_prompt("audit", 1), "API_READY")
      check(#h.prompts.api == 1, "fix must wait for audit")
      h.done("audit", "MISSING_IDEMPOTENCY_KEY")
      local fix = h.wait_prompt("api", 2)
      contains(fix, "DOUBLE_CLICK")
      contains(fix, "MISSING_IDEMPOTENCY_KEY")
      h.done("api", "RESOLVED")
      check(#h.g._tasks == 0 and #h.prompts.api == 2, h.text())
    end)
  end)
end)

local function retry_review(reopen)
  with_checked(function(h)
    h.say(feature .. "resume interrupted uploads")
    h.wait_prompt("dev", 1)
    h.done("dev", "UPLOAD_PATCH")
    h.wait_prompt("reviewer", 1)
    h.wait_prompt("tester", 1)
    h.done("tester", "OFFSET_MISMATCH")
    h.finish.reviewer({ message = "mock disconnect" }, nil)
    t.wait_for(function() return #h.g:retryable() == 2 end, 3000, "review and dropped fix")
    check(#h.prompts.dev == 1, "fix ran after failure")

    if reopen then
      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      vim.wait(30)
      h.prompts, h.finish = {}, {}
      h.open()
      check(not h.g:is_busy() and #h.g:retryable() > 0, h.text())
    end
    h.say("/retry @reviewer")
    contains(h.wait_prompt("reviewer", reopen and 1 or 2), "UPLOAD_PATCH")
    local prior = reopen and 0 or 1
    check(#(h.prompts.dev or {}) == prior and #(h.prompts.tester or {}) == prior, "only review should restart")
    h.done("reviewer", "STALE_TOKEN")
    check(h.g:is_busy(), "review succeeded but the fix was not scheduled\n" .. h.text())
    local fix = h.wait_prompt("dev", prior + 1)
    contains(fix, "OFFSET_MISMATCH")
    contains(fix, "STALE_TOKEN")
    h.done("dev", "UPLOAD_FIXED")
    check(#(h.prompts.tester or {}) == prior and #h.g._tasks == 0 and #h.g:retryable() == 0, h.text())
  end)
end

t.run_test("channel: retrying review keeps the successful test result for the fix", function()
  retry_review(false)
end)

t.run_test("channel: retrying review after reopening keeps the successful test result for the fix", function()
  retry_review(true)
end)

t.run_test("channel: after reopening, only failures without later work of their agent can be retried", function()
  with_checked(function(h)
    local function reopen()
      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      vim.wait(30)
      h.prompts, h.finish = {}, {}
      h.open()
    end
    local function retryable()
      return table.concat(vim.tbl_map(function(task) return task.name end, h.g:retryable()), ",")
    end
    h.say("/add mock_claude:dev role:developer resume interrupted uploads")
    h.say("/add mock_codex:reviewer role:reviewer after:dev review")
    h.say("/add mock_agy:tester role:developer after:dev test")
    h.say("@dev after:reviewer,tester fix")
    h.wait_prompt("dev", 1)
    h.done("dev", "UPLOAD_PATCH")
    h.wait_prompt("reviewer", 1)
    h.wait_prompt("tester", 1)
    h.done("tester", "OFFSET_MISMATCH")
    -- The review fails again and again, each time in another run of Neovim.
    for _ = 1, 3 do
      h.finish.reviewer({ message = "mock disconnect" }, nil)
      t.wait_for(function() return #h.g:retryable() == 2 end, 3000, "review and dropped fix")
      reopen()
      check(retryable() == "reviewer,dev", retryable() .. "\n" .. h.text())
      h.say("/retry @reviewer")
      h.wait_prompt("reviewer", 1)
    end
    h.finish.reviewer({ message = "mock disconnect" }, nil)
    t.wait_for(function() return #h.g:retryable() == 2 end, 3000, "review and dropped fix")
    h.say("@dev go on without the review")
    h.wait_prompt("dev", 1)
    h.done("dev", "WENT_ON")
    check(retryable() == "reviewer", retryable())
    reopen()
    check(retryable() == "reviewer", retryable() .. "\n" .. h.text())
  end)
end)
