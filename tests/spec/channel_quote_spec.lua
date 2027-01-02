---The card with the message that an answer is for.
local t = require("helpers")
local render = require("huddle.render")
local run_test, assert_true, with_group = t.run_test, t.assert_true, t.with_group

---The cards by title line, and the lines below the texts, as text.
local function drawn(h, width)
  h.g:_rebuild()
  local lines, _, _, _, decor = render.build_transcript(h.g, { width = width or 100 })
  local cards, footers = {}, {}
  for _, d in ipairs(decor) do
    if d.virt_lines and not d.virt_lines_above then
      local rows = vim.tbl_map(function(line)
        return vim.iter(line):map(function(chunk) return chunk[1] end):join("")
      end, d.virt_lines)
      if rows[1]:find("↩", 1, true) then
        cards[lines[d.row + 1]:match("#r%d+") or lines[d.row + 1]] = rows
      elseif rows[1] == "▎" then
        footers[lines[d.row + 1]] = rows[2]
      end
    end
  end
  return cards, footers
end

local function check(card, want)
  assert_true(card ~= nil and table.concat(card, "\n"):find(want, 1, true) ~= nil, want .. " not in " .. vim.inspect(card))
end

run_test("quote: answers out of order show the message that they are for, also after a restart", function()
  with_group(function(h)
    h.say("/add mock_claude:a first question")
    h.wait_prompt("a", 1)
    h.say("/add mock_codex:b second question")
    h.wait_prompt("b", 1)
    assert_true(vim.tbl_count((drawn(h))) == 2, "also while the agents are working")
    h.done("b", "B")
    h.done("a", "A")
    for _ = 1, 2 do
      local cards, footers = drawn(h)
      check(cards["#r1"], "second question")
      check(cards["#r2"], "first question")
      check(cards["#r1"], "↩ You")
      assert_true(footers.A ~= nil and footers.A:find("%d+%.%ds") ~= nil, vim.inspect(footers))
      vim.api.nvim_buf_delete(h.v.buf, { force = true })
      vim.wait(30)
      h.open()
    end
    -- `p` goes to the message, but only on the title.
    vim.api.nvim_set_current_buf(h.v.buf)
    h.v:render_now()
    vim.fn.search("^## a · #r2", "w")
    vim.api.nvim_feedkeys("p", "xt", false)
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local at = vim.api.nvim_buf_get_lines(h.v.buf, row - 1, row + 1, false)
    assert_true(at[1]:find("^## You") and at[2]:find("first question", 1, true), vim.inspect(at))
  end)
end)

run_test("quote: long, wide, and recalled messages fit in the card", function()
  with_group(function(h)
    h.say("/add mock_claude:a hi")
    h.wait_prompt("a", 1)
    h.done("a", "A")
    h.say("@a " .. ("引用卡片 long\n"):rep(200))
    h.wait_prompt("a", 2)
    h.done("a", "B")
    for _, width in ipairs({ 200, 61, 30 }) do
      local card = drawn(h, width)["#r2"]
      assert_true(#card == 4, "head, two lines, and an empty one: " .. vim.inspect(card))
      assert_true(card[2]:find("引用卡片", 1, true) and not card[2]:find("@a", 1, true) and card[3]:find("…", 1, true), vim.inspect(card))
      for _, row in ipairs(card) do
        assert_true(vim.fn.strdisplaywidth(row) <= width, width .. ": " .. row)
      end
    end
    local asked = vim.iter(h.g.messages):filter(function(msg) return msg.from == "user" and msg.text:find("引用", 1, true) end):next()
    assert_true(h.g:recall({ asked }), "recall")
    local card = drawn(h)["#r2"]
    assert_true(not card or not table.concat(card):find("引用", 1, true), vim.inspect(card))
  end)
end)

run_test("quote: a delegated task names the lead, and a joined answer counts the earlier messages", function()
  with_group(function(h)
    local path = h.g:path()
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local now = os.time()
    vim.fn.writefile(vim.tbl_map(vim.json.encode, {
      { from = "user", added = { "dev" }, options = {}, to = {}, text = "", time = now, uid = "u0" },
      { from = "user", to = { "dev" }, text = "@dev one", time = now, uid = "u1" },
      { from = "user", to = { "dev" }, text = "@dev two", time = now, uid = "u2" },
      { from = "user", by = "lead#01", to = { "dev" }, text = "@dev handed out", time = now, uid = "u3" },
      { from = "dev", id = 1, provider = "mock_claude", text = "A", time = now, reply_to = "u2", also_reply_to = { "u1" } },
      { from = "dev", id = 2, provider = "mock_claude", text = "B", time = now, reply_to = "u3" },
      { from = "dev", id = 3, provider = "mock_claude", text = "C", time = now },
    }), path)
    h.open()
    local cards = drawn(h)
    check(cards["#r1"], "+1 earlier")
    check(cards["#r1"], "two")
    check(cards["#r2"], "↩ lead#01")
    check(cards["#r2"], "handed out")
    assert_true(cards["#r3"] == nil, "answers of old versions do not say what they are for")
  end)
end)

run_test("quote: blank lines and the prompt cannot be quoted or replace a draft", function()
  with_group(function(h)
    h.say("a message")
    h.v:render_now()
    h.v:_set_prompt("draft")
    t.with_stubs(vim.ui, { input = function() error("unexpected comment prompt") end }, function()
      h.v:quote({ "", "  ", "\t" }, 0)
      h.noted("nothing to quote")
      for _, offset in ipairs({ 0, 2 }) do
        h.notes = {}
        h.v:quote({ "draft" }, h.v:_get_sep_row() + offset)
        h.noted("select text in the transcript")
      end
    end)
    assert_true(h.v:get_prompt_text() == "draft" and #h.g.messages == 1, "draft and transcript unchanged")
  end)
end)

run_test("quote: preserve inner blank lines, trim the end and ignore cancelled or stale comments", function()
  with_group(function(h)
    h.say("first\n\nlast")
    h.v:render_now()
    h.v:_set_prompt("draft")
    local function comment()
      local answer
      t.with_stubs(vim.ui, { input = function(_, cb) answer = cb end }, function()
        h.v:quote({ "first", "", "last", "   ", "" }, 0)
      end)
      return assert(answer)
    end
    comment()(nil)
    assert_true(h.v:get_prompt_text() == "draft", "cancelled")
    comment()("  explain  ")
    assert_true(h.v:get_prompt_text() == "draft\n\n> first\n>\n> last\n\nexplain", h.v:get_prompt_text())
    local late = comment()
    h.v:clear()
    h.v:_set_prompt("new session")
    late("too late")
    assert_true(h.v.session ~= h.g and h.v:get_prompt_text() == "new session", "old selection cannot follow /clear")
  end)
end)
