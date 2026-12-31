---The window of /channel and :Huddle.
local t = require("helpers")
local bc = require("huddle")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs
local in_panel = t.in_panel

local meta_mod = require("huddle.channel_meta")
local panel_mod = require("huddle.channel_panel")
local view_mod = require("huddle.view")

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function line_of(name)
  for i, entry in ipairs(panel_mod.current.list) do
    if entry.name == name then
      return vim.fn.getbufline(panel_mod.current.buf, 2 * i - 1)[1], vim.fn.getbufline(panel_mod.current.buf, 2 * i)[1]
    end
  end
end

local function name_at_cursor()
  local panel = panel_mod.current
  return panel.list[math.ceil(vim.api.nvim_win_get_cursor(panel.win)[1] / 2)].name
end

local function add_channel(h, name)
  local v = bc.open_channel({ cwd = h.cwd, channel = name })
  table.insert(h.views, v)
  return v
end

---An input that opens a window, as those of plugins do, and answers later.
local function with_input(answer, fn)
  local asked
  with_stubs(vim.ui, { input = function(opts, cb)
    asked = opts
    local buf = vim.api.nvim_create_buf(false, true)
    local win = vim.api.nvim_open_win(buf, true, { relative = "editor", row = 1, col = 1, width = 20, height = 1 })
    vim.defer_fn(function()
      vim.api.nvim_win_close(win, true)
      cb(answer)
    end, 30)
  end }, function()
    fn()
    wait_for(function() return asked end, 1000, "input")
    vim.wait(80)
  end)
  return asked
end

run_test("channel panel: lines for each state", function()
  local function entry(name, fields)
    return vim.tbl_extend("force", { name = name, status = "", open = true, asks = false, running = 0, unread = 0, used = 0 }, fields or {})
  end
  local time = os.time({ year = 2026, month = 12, day = 28, hour = 23, min = 41 })
  local lines, marks = panel_mod.build({
    entry("main", { status = "needs your answer, 1 running, 2 new", asks = true, running = 1, unread = 2, about = "发布", last = { from = "dev", text = "a\nb", time = time } }),
    entry("解析器", { status = "1 running, 3 new", running = 1, unread = 3 }),
    entry("x", { status = "1 running", running = 1, last = { from = "user", text = "hi" } }),
    entry("y", { about = "only this" }),
  })
  eq(lines, {
    "▲ #main    needs your answer · 1 running · 2 new",
    "    发布 · 12-28 23:41 dev: a b",
    "● #解析器  1 running · 3 new",
    "    no messages yet",
    "● #x       1 running",
    "    You: hi",
    "○ #y",
    "    only this",
  })
  local icons = {}
  for _, mark in ipairs(marks) do
    if mark.from == 0 and mark.to > 0 then icons[#icons + 1] = mark.group end
  end
  eq(icons, { "HuddlePermission", "HuddleUnread", "HuddleThinking", "HuddleMuted" })
end)

run_test("channel panel: opens channels, and follows what happens in them", function()
  with_group(function(h)
    local work = add_channel(h, "work")
    vim.api.nvim_set_current_buf(h.v.buf)
    h.say("/add mock_claude:a one")
    h.wait_prompt("a", 1)
    vim.cmd("enew")
    view_mod.select_channel(h.cwd)
    local win = panel_mod.current.win
    assert_true((line_of("main")):find("1 running", 1, true) ~= nil, line_of("main"))
    vim.api.nvim_win_set_cursor(win, { 4, 0 })
    h.done("a", "ANSWER")
    panel_mod.current.refresh()
    assert_true((line_of("main")):match("^● #main  1 new$") ~= nil, line_of("main"))
    assert_true(select(2, line_of("main")):find("a: ANSWER", 1, true) ~= nil, "last message")
    eq(vim.api.nvim_win_get_cursor(win)[1], 4, "same line")
    local title = vim.api.nvim_win_get_config(win).title
    assert_true(vim.inspect(title):find("Channels in project · 1 new", 1, true) ~= nil, vim.inspect(title))

    -- The cursor goes with its channel when another one comes before it.
    vim.api.nvim_buf_delete(work.buf, { force = true })
    local path = h.group.log_path(h.cwd, "zz")
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile({ '{"from":"user","text":"hello"}' }, path)
    meta_mod.replace(meta_mod.path(h.group.log_path(h.cwd, "work")), { about = "w" })
    vim.uv.fs_utime(meta_mod.path(h.group.log_path(h.cwd, "work")), 1000, 1000)
    panel_mod.current.refresh()
    eq(#panel_mod.current.list, 3)
    eq(name_at_cursor(), "work")

    view_mod.select_channel(h.cwd)
    eq(panel_mod.current.win, win, "only one panel")
    in_panel("<CR>", "main")
    assert_true(not panel_mod.current and vim.api.nvim_get_current_buf() == h.v.buf, "opened")
    assert_true(not vim.api.nvim_win_is_valid(win), "closed")

    view_mod.select_channel(h.cwd)
    in_panel("q")
    assert_true(not panel_mod.current and vim.api.nvim_get_current_buf() == h.v.buf, "q")
    view_mod.select_channel(h.cwd)
    vim.cmd("wincmd p")
    wait_for(function() return not panel_mod.current end, 1000, "closed when it is left")
  end)
end)

run_test("channel panel: descriptions and new channels, with an input that has a window", function()
  with_group(function(h)
    add_channel(h, "work")
    vim.api.nvim_set_current_buf(h.v.buf)
    local win = vim.api.nvim_get_current_win()
    view_mod.select_channel(h.cwd)
    for _, case in ipairs({ { "parser", "parser" }, { nil, "parser" }, { ("x"):rep(201), "parser" }, { "", nil } }) do
      local asked = with_input(case[1], function() in_panel("t", "work") end)
      assert_true(asked.prompt:find("#work", 1, true) ~= nil, asked.prompt)
      assert_true(panel_mod.current ~= nil, "the panel is open again")
      eq(name_at_cursor(), "work")
      eq(view_mod.find_channel(h.cwd, "work").session.about, case[2])
    end
    -- Also for a channel that is not open.
    with_input("later", function() in_panel("t", "work") end)
    vim.api.nvim_buf_delete(view_mod.find_channel(h.cwd, "work").buf, { force = true })
    panel_mod.current.refresh()
    with_input("closed", function() in_panel("t", "work") end)
    assert_true(select(2, line_of("work")):find("closed", 1, true) ~= nil, "shown")
    eq(meta_mod.load(meta_mod.path(h.group.log_path(h.cwd, "work"))).about, "closed")

    with_input(nil, function() in_panel("n") end)
    assert_true(not panel_mod.current and vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == h.v.buf, "cancelled")
    view_mod.select_channel(h.cwd)
    with_input("Fresh", function() in_panel("n") end)
    local v = view_mod.get(vim.api.nvim_get_current_buf())
    table.insert(h.views, v)
    assert_true(v._channel == "fresh" and vim.api.nvim_get_current_win() == win, "opened in the window")

    view_mod.select_channel(h.cwd)
    h.notes = {}
    in_panel("A")
    h.noted("no archived channel")
    assert_true(panel_mod.current ~= nil, "still open")
    in_panel("q")
  end)
end)

run_test("channel panel: marks open and closed channels as read", function()
  with_group(function(h)
    for i, is_open in ipairs({ true, false }) do
      vim.api.nvim_set_current_buf(h.v.buf)
      h.say(i == 1 and "/add mock_claude:a one" or "@a two")
      h.wait_prompt("a", 1)
      vim.cmd("enew")
      h.done("a", "ANSWER")
      if not is_open then
        vim.api.nvim_buf_delete(h.v.buf, { force = true })
      end
      view_mod.select_channel(h.cwd)
      eq(panel_mod.current.list[1].unread, 1, "new")
      in_panel("m", "main")
      eq(panel_mod.current.list[1].unread, 0, "read")
      eq(meta_mod.load(meta_mod.path(h.group.log_path(h.cwd))), { read = i }, "saved")
      in_panel("q")
      local buf = vim.api.nvim_get_current_buf()
      h.notes = {}
      view_mod.goto_waiting(h.cwd)
      h.noted("no other chat")
      eq(vim.api.nvim_get_current_buf(), buf, "nothing to go to")
      if is_open then
        vim.api.nvim_buf_delete(h.v.buf, { force = true })
        h.prompts, h.finish = {}, {}
        h.open()
      end
    end
  end)
end)

run_test("channel panel: fits in a narrow window", function()
  with_group(function(h)
    local columns = vim.o.columns
    vim.o.columns = 40
    local ok, err = pcall(function()
      h.say("/about " .. ("long "):rep(30))
      view_mod.select_channel(h.cwd)
      assert_true(vim.api.nvim_win_get_width(0) + 2 <= 40, "width")
      vim.cmd("redraw")
      in_panel("q")
    end)
    vim.o.columns = columns
    assert_true(ok, tostring(err))
  end)
end)
