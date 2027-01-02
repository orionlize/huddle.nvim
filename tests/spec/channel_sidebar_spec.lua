---The sidebar of :Huddle sidebar, and the keys for the next and previous channel.
local t = require("helpers")
local bc = require("huddle")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local meta_mod = require("huddle.channel_meta")
local sidebar = require("huddle.channel_sidebar")
local view_mod = require("huddle.view")

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function add_channel(h, name)
  local v = bc.open_channel({ cwd = h.cwd, channel = name })
  table.insert(h.views, v)
  return v
end

local function lines()
  return vim.api.nvim_buf_get_lines(sidebar.current.buf, 0, -1, false)
end

---@return string[] names in the order of the lines
local function names()
  local out = {}
  for _, row in ipairs(sidebar.current.rows) do
    if not row.node then out[#out + 1] = row.channel.name end
  end
  return out
end

---@return string? name of the channel that is highlighted
local function highlighted()
  local ns = vim.api.nvim_get_namespaces().huddle_sidebar
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(sidebar.current.buf, ns, 0, -1, { details = true })) do
    if mark[4].line_hl_group then
      return sidebar.current.rows[mark[2] + 1].channel.name
    end
  end
end

local function press(key, name)
  vim.api.nvim_set_current_win(sidebar.current.win)
  for i, row in ipairs(sidebar.current.rows) do
    if not row.node and row.channel.name == name then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
    end
  end
  vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
end

local function with_sidebar(fn)
  with_group(function(h)
    vim.cmd("silent! only")
    vim.api.nvim_set_current_buf(h.v.buf)
    vim.cmd("Huddle sidebar")
    h.side = sidebar.current
    local ok, err = pcall(fn, h)
    if sidebar.current then
      sidebar.current.close()
    end
    vim.cmd("silent! tabonly | silent! only")
    assert_true(ok, tostring(err))
  end)
end

run_test("sidebar: lines for each state", function()
  local function entry(name, fields)
    return { depth = 0, channel = vim.tbl_extend("force", { name = name, status = "", open = true, asks = false, running = 0, unread = 0, used = 0 }, fields or {}) }
  end
  local got, marks = sidebar.build({
    entry("main", { asks = true, unread = 2 }),
    entry("a-very-long-name-of-a-channel", { unread = 12 }),
    entry("需求需求需求需求需求", { running = 1 }),
    entry("x"),
  }, 22, "x")
  eq(got, {
    "  ▲ #main           2",
    "  ● #a-very-long-… 12",
    "  ● #需求需求需求需求…",
    "  ○ #x",
  })
  local icons, current = {}, nil
  for _, mark in ipairs(marks) do
    if mark.from == 2 then icons[#icons + 1] = mark.group end
    if mark.line then current = mark.row end
  end
  eq(icons, { "HuddlePermission", "HuddleUnread", "HuddleThinking", "HuddleMuted" })
  eq(current, 3, "highlighted row")
end)

run_test("sidebar: follows the channels while the cursor is elsewhere, and keeps its order and width", function()
  with_sidebar(function(h)
    eq(names(), { "main" })
    eq(highlighted(), "main")
    eq(vim.api.nvim_win_get_width(h.side.win), 30)
    vim.cmd("wincmd l")
    local function shows(want, what)
      wait_for(function() return vim.deep_equal(names(), want) end, 1600, what .. ": " .. vim.inspect(names()))
    end
    add_channel(h, "zeta")
    local work = add_channel(h, "beta")
    shows({ "main", "beta", "zeta" }, "opened")
    wait_for(function() return highlighted() == "beta" end, 1600, "channel in use")
    work:append_prompt_text("/rename alpha")
    work:submit()
    shows({ "main", "alpha", "zeta" }, "renamed")

    -- An answer in a channel that is not visible.
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    wait_for(function() return lines()[1]:match("^▸ ● #main$") end, 1600, "running")
    h.done("a", "ANSWER")
    wait_for(function() return lines()[1]:match("^▸ ● #main +1$") end, 1600, "new answer")
    eq(names(), { "main", "alpha", "zeta" }, "order")
    bc.open_channel({ cwd = h.cwd })
    wait_for(function() return lines()[1]:match("^▾ ○ #main$") end, 1600, "read")

    work.session:send_prompt("a note")
    bc.open_channel({ cwd = h.cwd, channel = "alpha" })
    work:clear_prompt()
    work:append_prompt_text("/archive")
    work:submit()
    shows({ "main", "zeta" }, "archived")
    with_stubs(vim.ui, { select = function(items, _, cb) cb(items[1]) end }, function()
      h.say("/restore")
      shows({ "main", "alpha", "zeta" }, "restored")
    end)
    table.insert(h.views, view_mod.find_channel(h.cwd, "alpha"))

    vim.cmd("vsplit")
    vim.cmd("wincmd =")
    eq(vim.api.nvim_win_get_width(h.side.win), 30, "width")
    assert_true(sidebar.current == h.side and vim.api.nvim_win_is_valid(h.side.win), "stays open")

    -- Nothing is written if nothing has changed.
    h.side.refresh()
    local tick = vim.api.nvim_buf_get_changedtick(h.side.buf)
    h.side.refresh()
    eq(vim.api.nvim_buf_get_changedtick(h.side.buf), tick, "changedtick")
  end)
end)

run_test("sidebar: its keys", function()
  with_sidebar(function(h)
    add_channel(h, "work")
    local main = vim.api.nvim_get_current_win()
    assert_true(main ~= h.side.win, "opens beside the sidebar")
    h.side.refresh()
    press("<CR>", "main")
    eq({ vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf() }, { main, h.v.buf }, "<CR>")
    press("<2-LeftMouse>", "work")
    eq(vim.api.nvim_get_current_buf(), view_mod.find_channel(h.cwd, "work").buf, "double click")
    with_stubs(vim.ui, { input = function(_, cb) cb("fresh") end }, function()
      press("n")
      eq(vim.api.nvim_get_current_win(), main, "n")
      local fresh = view_mod.find_channel(h.cwd, "fresh")
      table.insert(h.views, fresh)
      eq(vim.api.nvim_get_current_buf(), fresh.buf, "n")
      press("t", "work")
      eq(view_mod.find_channel(h.cwd, "work").session.about, "fresh", "t")
    end)
    h.notes = {}
    press("A")
    h.noted("no archived channel")
    local path = h.group.log_path(h.cwd, "closed")
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile({ '{"id":1,"from":"dev","text":"hello"}' }, path)
    meta_mod.replace(meta_mod.path(path), { read = 0, unread = 1 })
    h.side.refresh()
    assert_true(lines()[2]:match("^  ● #closed +1$") ~= nil, lines()[2])
    press("m", "closed")
    eq(lines()[2], "  ○ #closed", "m")
    eq(vim.api.nvim_get_current_win(), h.side.win, "m stays")

    -- The floating panel is as before.
    vim.cmd("Huddle")
    t.in_panel("<CR>", "main")
    eq({ vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf() }, { main, h.v.buf }, "panel")

    press("q")
    assert_true(not sidebar.current and not vim.api.nvim_win_is_valid(h.side.win), "q")
  end)
end)

run_test("sidebar: there is one, which can be closed in every way", function()
  with_sidebar(function(h)
    vim.cmd("wincmd l")
    vim.cmd("Huddle sidebar")
    assert_true(not sidebar.current and #vim.api.nvim_tabpage_list_wins(0) == 1, "closed from another window")

    vim.cmd("Huddle sidebar")
    local first = sidebar.current
    vim.cmd("tabnew")
    view_mod.open_channel({ cwd = h.cwd, channel = "main" })
    vim.cmd("Huddle sidebar")
    assert_true(sidebar.current ~= first and not vim.api.nvim_win_is_valid(first.win), "moved")
    eq(vim.api.nvim_win_get_tabpage(sidebar.current.win), vim.api.nvim_get_current_tabpage(), "here")

    -- The timer ends with the window.
    vim.cmd("close")
    assert_true(not sidebar.current, ":close")
    first.refresh()
    vim.cmd("tabonly")

    vim.cmd("Huddle sidebar")
    vim.cmd("only")
    press("q")
    assert_true(not sidebar.current and #vim.api.nvim_tabpage_list_wins(0) == 1, "q in the last window")
    assert_true(vim.bo.buftype == "" and not vim.wo.winfixbuf and vim.wo.number == vim.go.number, "an ordinary window")
  end)
end)

run_test("sidebar: closing its window also closes those that :split made of it", function()
  with_sidebar(function(h)
    local function split_and_close(close)
      local old = sidebar.current
      vim.api.nvim_set_current_win(old.win)
      vim.cmd("split")
      vim.api.nvim_set_current_win(old.win)
      vim.cmd(close)
      return old
    end
    local old = split_and_close("close")
    assert_true(not sidebar.current, "forgotten at once")
    wait_for(function() return not vim.api.nvim_buf_is_valid(old.buf) end, 1000, "the other window to close")
    eq(#vim.api.nvim_tabpage_list_wins(0), 1, "windows")

    -- Also if no autocommand tells it.
    vim.cmd("Huddle sidebar")
    old = split_and_close("noautocmd close")
    vim.cmd("Huddle sidebar")
    assert_true(sidebar.current and sidebar.current ~= old and vim.api.nvim_win_is_valid(sidebar.current.win), "opens again")
    assert_true(not vim.api.nvim_buf_is_valid(old.buf), "the old one is gone")
    eq(#vim.api.nvim_tabpage_list_wins(0), 2, "windows")

    -- With nothing else in the tab page, a window for files is left.
    vim.api.nvim_set_current_win(sidebar.current.win)
    vim.cmd("only")
    old = split_and_close("close")
    wait_for(function() return not vim.api.nvim_buf_is_valid(old.buf) end, 1000, "the last one to close")
    eq(#vim.api.nvim_tabpage_list_wins(0), 1, "windows")
    assert_true(not vim.wo.winfixbuf and not require("huddle.windows").pane(), "an ordinary window")
  end)
end)

run_test("sidebar: <M-Down> and <M-Up> go through the channels in its order", function()
  with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    h.notes = {}
    vim.api.nvim_feedkeys(vim.keycode("<M-Down>"), "xt", false)
    h.noted("no other channel")
    add_channel(h, "b")
    add_channel(h, "a")
    vim.api.nvim_set_current_buf(h.v.buf)
    local seen = {}
    for _, key in ipairs({ "<M-Down>", "<M-Down>", "<M-Down>", "<M-Up>", "<M-Up>" }) do
      vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
      seen[#seen + 1] = view_mod.get(vim.api.nvim_get_current_buf())._channel
    end
    eq(seen, { "a", "b", "main", "b", "a" })
  end)
end)
