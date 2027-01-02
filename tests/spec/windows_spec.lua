---What opens from the sidebar and from the split of a thread, which keep what they show.
local t = require("helpers")
local bc = require("huddle")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local config = require("huddle.config")
local view_mod = require("huddle.view")
local windows = require("huddle.windows")

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function current()
  return vim.api.nvim_get_current_win()
end

---@param pane huddle.Pane
---@param buf integer
---@param cwd string
local function add_pane(pane, buf, cwd)
  local win = vim.api.nvim_open_win(buf, false, { split = pane == "sidebar" and "left" or "right", win = pane == "sidebar" and -1 or 0 })
  windows.mark(win, pane)
  if pane == "sidebar" then
    vim.w[win].huddle_cwd = cwd
    windows.set_option(win, "winfixbuf", true)
    windows.set_option(win, "number", true)
  end
  return win
end

---Run fn with a channel in one window, an agent's log in the split of a thread, and a sidebar.
local function with_panes(fn)
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    h.done("a", "ANSWER")
    h.main = current()
    local side_buf = vim.api.nvim_create_buf(false, true)
    h.log = h.v._logs[h.member("a")]
    h.panes = {
      sidebar = add_pane("sidebar", side_buf, h.cwd),
      thread = add_pane("thread", h.log.buf, h.cwd),
    }
    h.shown = { sidebar = side_buf, thread = h.log.buf }
    function h.check(what)
      for pane, win in pairs(h.panes) do
        assert_true(vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == h.shown[pane], what .. " changed the " .. pane)
      end
      assert_true(not windows.pane(), what .. " left the cursor in a pane")
    end
    local chats = vim.api.nvim_list_bufs()
    local ok, err = pcall(fn, h)
    vim.api.nvim_set_current_win(vim.api.nvim_win_is_valid(h.main) and h.main or current())
    if not windows.pane() then
      vim.cmd("silent! only")
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if not vim.tbl_contains(chats, buf) and view_mod.get(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    pcall(vim.api.nvim_buf_delete, side_buf, { force = true })
    assert_true(ok, tostring(err))
  end)
end

run_test("windows: commands leave the sidebar and the thread as they are", function()
  with_panes(function(h)
    local count = #vim.api.nvim_tabpage_list_wins(0)
    local log_file = config.options.log_file
    vim.fn.writefile({ "trace" }, log_file, "a")
    for pane, win in pairs(h.panes) do
      for _, command in ipairs({ "channel other", "chat mock_codex", "resume mock_codex codex-saved-1", "log" }) do
        vim.api.nvim_win_set_buf(h.main, h.v.buf)
        vim.api.nvim_set_current_win(win)
        local what = pane .. ": " .. command
        vim.cmd("Huddle " .. command)
        h.check(what)
        eq(current(), h.main, what)
        assert_true(vim.api.nvim_get_current_buf() ~= h.v.buf, what .. " shows something")
        if command == "channel other" then
          eq(view_mod.get(vim.api.nvim_get_current_buf())._cwd, h.cwd, what)
        end
      end

      -- A channel that waits, open or not.
      vim.api.nvim_win_set_buf(h.main, vim.api.nvim_create_buf(false, true))
      h.v._unseen = true
      vim.api.nvim_set_current_win(win)
      vim.cmd("Huddle next")
      h.check(pane .. ": next")
      eq(vim.api.nvim_get_current_buf(), h.v.buf, "next")

      -- A channel that is in sight is not shown twice.
      vim.api.nvim_set_current_win(win)
      vim.cmd("Huddle channel main")
      eq(current(), h.main, "channel main")
      vim.api.nvim_set_current_win(win)
      h.v:mention("a")
      eq(current(), h.main, "mention")
      h.v:clear_prompt()
      h.check(pane .. ": mention")
      eq(#vim.api.nvim_tabpage_list_wins(0), count, "windows")
    end
  end)
end)

run_test("windows: /handoff, gf, and /clear in the split of a thread", function()
  with_panes(function(h)
    vim.api.nvim_set_current_win(h.panes.thread)
    h.log:append_prompt_text("see #r1")
    vim.fn.search("#r1", "bw")
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(0), 5 })
    vim.api.nvim_feedkeys("gf", "xt", false)
    h.check("gf")
    eq(current(), h.main, "gf")
    assert_true(vim.api.nvim_get_current_line():find("^## a · #r1") ~= nil, vim.api.nvim_get_current_line())

    vim.api.nvim_set_current_win(h.panes.thread)
    h.log:clear_prompt()
    h.log:append_prompt_text("/handoff mock_codex go on")
    h.log:submit()
    wait_for(function() return current() == h.main end, 1000, "the new chat")
    h.check("/handoff")
    assert_true(view_mod.get(vim.api.nvim_get_current_buf()) ~= h.v, "a new chat")
    h.wait_prompt("a", 2)
    h.done("a", "draft")

    -- The fresh session of the agent takes the place of the old one.
    vim.api.nvim_set_current_win(h.panes.thread)
    h.log:clear_prompt()
    h.log:append_prompt_text("/clear")
    h.log:submit()
    vim.wait(50)
    eq(current(), h.panes.thread, "/clear")
    assert_true(view_mod.get(vim.api.nvim_get_current_buf())._log_of == h.v, "still a log")
  end)
end)

run_test("windows: the log of an earlier run opens in the split, and resume there opens a chat outside", function()
  with_panes(function(h)
    h.g.members.a:_on_event({ type = "session", session_id = "claude-saved-1" })
    h.go_on("@a two")
    h.wait_prompt("a", 2)
    h.done("a", "SECOND")
    vim.api.nvim_set_current_win(h.main)
    vim.cmd("enew")
    vim.api.nvim_buf_delete(h.v.buf, { force = true })
    h.open()
    local task = vim.iter(pairs(h.g.turn_of)):map(function(_, found) return found.log_url and found end):next()
    assert_true(task ~= nil, "a task with a saved session")

    -- The split went away with the buffer of the log.
    h.panes.thread = add_pane("thread", vim.api.nvim_create_buf(false, true), h.cwd)
    vim.api.nvim_set_current_win(h.panes.thread)
    h.v:open_log(task)
    eq(current(), h.panes.thread, "the log stays in the split")
    local saved = view_mod.get(vim.api.nvim_get_current_buf())
    assert_true(saved and not saved._log_of, "a chat of its own")
    h.shown.thread = saved.buf
    local session = saved.session

    vim.cmd("Huddle resume mock_claude claude-saved-2")
    h.check("resume")
    eq(current(), h.main, "resume")
    assert_true(saved.session == session, "the log keeps its session")
  end)
end)

run_test("windows: with only panes left, a window is made for what opens", function()
  with_panes(function(h)
    vim.w[h.panes.sidebar].huddle_width = 20
    for _, panes in ipairs({ { "thread" }, { "sidebar" } }) do
      local win = h.panes[panes[1]]
      vim.api.nvim_set_current_win(win)
      vim.cmd("only")
      bc.open_channel({ cwd = h.cwd })
      assert_true(current() ~= win and not windows.pane(), "a new window")
      eq(vim.api.nvim_get_current_buf(), h.v.buf)
      eq(vim.api.nvim_win_get_buf(win), h.shown[panes[1]], "the pane")
      assert_true(not vim.wo.winfixbuf and vim.wo.number == vim.go.number, "options of its own")
      if panes[1] == "sidebar" then
        eq(vim.api.nvim_win_get_width(win), 20, "width of the sidebar")
      else
        h.panes.sidebar = add_pane("sidebar", h.shown.sidebar, h.cwd)
        vim.w[h.panes.sidebar].huddle_width = 20
      end
    end
    h.main = current()
  end)
end)

run_test("windows: a file tree or a floating window is not a place for a chat", function()
  with_panes(function(h)
    vim.api.nvim_set_current_win(h.main)
    vim.cmd("leftabove vsplit")
    local tree = current()
    vim.api.nvim_win_set_buf(tree, vim.api.nvim_create_buf(false, true))
    windows.set_option(tree, "winfixbuf", true)
    vim.api.nvim_set_current_win(h.panes.sidebar)
    eq(windows.main_win(), h.main)
    vim.api.nvim_set_current_win(h.main)
    local float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, { relative = "editor", row = 1, col = 1, width = 9, height = 1 })
    eq(windows.main_win(), h.main)
    vim.api.nvim_win_close(float, true)
    vim.api.nvim_win_close(tree, true)
  end)
end)

run_test("windows: gf on a file in the split of a thread opens it outside", function()
  with_panes(function(h)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local plain = vim.uv.fs_realpath(dir) .. "/plain.lua"
    vim.fn.writefile({ "return 2" }, plain)

    local function gf(text)
      vim.api.nvim_set_current_win(h.panes.thread)
      h.log:clear_prompt()
      h.log:append_prompt_text(text)
      vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(0), #text - 2 })
      vim.api.nvim_feedkeys("gf", "xt", false)
    end
    gf("see " .. plain)
    h.check("gf")
    eq(current(), h.main, "gf")
    eq(vim.api.nvim_buf_get_name(0), plain)
    vim.api.nvim_feedkeys(vim.keycode("<C-o>"), "xt", false)
    eq(vim.api.nvim_get_current_buf(), h.v.buf, "<C-o> goes back to the channel")

    -- A name is relative to the directory of the thread, not to that of the other window.
    vim.cmd("lcd /")
    vim.api.nvim_set_current_win(h.panes.thread)
    vim.cmd("lcd " .. vim.fn.fnameescape(dir))
    gf("see plain.lua")
    h.check("gf on a relative name")
    eq(vim.api.nvim_buf_get_name(0), plain)

    -- Without such a file, nothing moves.
    pcall(gf, "see /no/such/file.lua")
    eq(current(), h.panes.thread, "no file")
    eq(vim.api.nvim_win_get_buf(h.panes.thread), h.log.buf, "no file")
    h.log:clear_prompt()
    vim.api.nvim_win_set_buf(h.main, h.v.buf)
    vim.api.nvim_buf_delete(vim.fn.bufnr(plain), { force = true })
    vim.fn.delete(dir, "rf")
  end)
end)

run_test("windows: from a window with 'winfixbuf', a chat opens in another one", function()
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    local main = current()
    vim.cmd("leftabove vsplit")
    local tree, tree_buf = current(), vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(tree, tree_buf)
    windows.set_option(tree, "winfixbuf", true)
    local before = vim.api.nvim_list_bufs()

    for what, open in pairs({
      ["a new channel"] = function() bc.open_channel({ cwd = h.cwd, channel = "other" }) end,
      ["a chat"] = function() vim.cmd("Huddle chat mock_codex") end,
    }) do
      vim.api.nvim_set_current_win(tree)
      open()
      eq(current(), main, what)
      assert_true(view_mod.get(vim.api.nvim_get_current_buf()) ~= nil, what .. " is shown")
      eq(vim.api.nvim_win_get_buf(tree), tree_buf, what)
    end

    -- Alone, it gets a neighbor.
    vim.api.nvim_set_current_win(tree)
    vim.cmd("only")
    bc.open_channel({ cwd = h.cwd })
    eq(vim.api.nvim_get_current_buf(), h.v.buf, "beside the tree")
    assert_true(current() ~= tree and not vim.wo.winfixbuf, "a new window")
    eq(vim.api.nvim_win_get_buf(tree), tree_buf, "the tree")

    vim.cmd("only")
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if not vim.tbl_contains(before, buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    pcall(vim.api.nvim_buf_delete, tree_buf, { force = true })
  end)
end)

run_test("windows: from a pane, the window used last is taken, not the first one", function()
  with_panes(function(h)
    vim.cmd("split")
    local first, second = h.main, current()
    for _, used in ipairs({ first, second }) do
      for pane, win in pairs(h.panes) do
        vim.api.nvim_set_current_win(used)
        vim.api.nvim_set_current_win(win)
        eq(windows.main_win(), used, "from the " .. pane)
        windows.enter_main()
        eq(current(), used, "entered from the " .. pane)
      end
    end
    -- The one used last keeps its buffer, so another one has to do.
    vim.api.nvim_set_current_win(second)
    windows.set_option(second, "winfixbuf", true)
    vim.api.nvim_set_current_win(h.panes.sidebar)
    eq(windows.main_win(), first, "with winfixbuf")
    windows.set_option(second, "winfixbuf", false)
    vim.api.nvim_win_close(second, true)
  end)
end)

run_test("windows: a failing thread opener removes the unused split and propagates the error", function()
  local columns, origin = vim.o.columns, current()
  local thread, placeholder
  local ok, err = pcall(function()
    vim.o.columns = math.max(columns, 160)
    vim.cmd("tab split")
    local main = current()
    local shown, failure = pcall(windows.in_thread, function()
      thread, placeholder = current(), vim.api.nvim_get_current_buf()
      error("thread failed", 0)
    end)
    assert_true(thread and thread ~= main, "opened a new split")
    eq({ shown, failure }, { false, "thread failed" }, "propagated")
    eq(current(), main, "original window")
    eq(windows.find("thread"), nil, "no marked split")
    assert_true(not vim.api.nvim_win_is_valid(thread) and not vim.api.nvim_buf_is_valid(placeholder), "placeholder wiped")
  end)
  if vim.api.nvim_get_current_tabpage() ~= vim.api.nvim_win_get_tabpage(origin) then vim.cmd("tabclose!") end
  vim.o.columns = columns
  vim.api.nvim_set_current_win(origin)
  assert_true(ok, tostring(err))
end)

run_test("windows: an empty file name in a thread cannot move focus or replace a buffer", function()
  with_panes(function(h)
    vim.api.nvim_set_current_win(h.panes.thread)
    h.log:clear_prompt()
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(0), 0 })
    eq(vim.api.nvim_get_current_line(), "", "empty prompt")
    -- Neovim 0.13 raises E446 for expand("<cfile>") on a blank line, and older ones give an empty text.
    eq(windows.goto_file(), false, "leave gf to Neovim")
    -- Neither form of a missing name should start a path search.
    local searches = 0
    for _, expand in ipairs({ function() return "" end, function() error("Vim:E446: No file name under cursor") end }) do
      with_stubs(vim.fn, { expand = expand, findfile = function() searches = searches + 1 return "" end }, function()
        eq(windows.goto_file(), false, "no file")
      end)
    end
    eq(searches, 0, "no path lookup")
    -- Other errors are not hidden.
    with_stubs(vim.fn, { expand = function() error("Vim:E999: other") end }, function()
      local ok, err = pcall(windows.goto_file)
      assert_true(not ok and tostring(err):find("E999", 1, true), "told: " .. tostring(err))
    end)
    eq(current(), h.panes.thread, "focus")
    eq(vim.api.nvim_win_get_buf(h.main), h.v.buf, "channel")
    eq(vim.api.nvim_win_get_buf(h.panes.thread), h.log.buf, "thread")
  end)
end)
