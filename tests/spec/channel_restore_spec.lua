---Restoring an archived channel when it cannot be done: nothing may be lost or left behind.
local t = require("helpers")

local assert_true = t.assert_true
local run_test = t.run_test
local with_group = t.with_group
local with_stubs = t.with_stubs

local channels = require("huddle.channels")
local meta_mod = require("huddle.channel_meta")

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), string.format("%s: got %s, want %s", what, vim.inspect(got), vim.inspect(want)))
end

local function write(path, text)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

---@return table<string, string> content of all files of the channels, by path
local function snapshot(h)
  local out, dir = {}, vim.fs.dirname(h.group.log_path(h.cwd))
  for name, kind in vim.fs.dir(dir, { depth = 10 }) do
    if kind == "file" then
      local file = assert(io.open(dir .. "/" .. name, "rb"))
      out[dir .. "/" .. name] = file:read("*a")
      file:close()
    end
  end
  return out
end

---Write a channel with a description.
local function add_channel(path, text, meta)
  write(path, vim.json.encode({ from = "user", text = text, time = 1000 }) .. "\n")
  write(meta_mod.path(path), vim.json.encode(meta) .. "\n")
end

---@return huddle.ArchivedChannel
local function add_archive(h)
  local dir = h.group.log_path(h.cwd):gsub("%.jsonl$", "") .. "/archive"
  add_channel(dir .. "/work-20260102-030405.jsonl", "from the archive", { version = 1, about = "archived topic" })
  local list = channels.archives(h.cwd)
  eq(#list, 1, "archives")
  eq(list[1].name, "work", "name of the archive")
  return list[1]
end

for _, name in ipairs({ "work", "other", "main" }) do
  run_test("restore: an existing channel is not overwritten: " .. name, function()
    with_group(function(h)
      local archived = add_archive(h)
      local target = h.group.log_path(h.cwd, name)
      add_channel(target, "already here", { version = 1, about = "current topic", read = 3, unread = 2 })
      local before = snapshot(h)
      for _, path in ipairs({ archived.path, meta_mod.path(archived.path), target, meta_mod.path(target) }) do
        assert_true(before[path] ~= nil, "not in the snapshot: " .. path)
      end

      local ok, err = channels.restore(h.cwd, archived, name)
      eq(ok, false, "result")
      eq(err, "there is a channel " .. name .. " already", "reason")
      eq(snapshot(h), before, "files")
    end)
  end)
end

for _, name in ipairs({ "work", "other" }) do
  run_test("restore: a failed move leaves the archive, which can be restored later: " .. name, function()
    with_group(function(h)
      local archived = add_archive(h)
      local target = h.group.log_path(h.cwd, name)
      local before = snapshot(h)

      local moves, ok, err = {}, nil, nil
      with_stubs(vim.uv, {
        fs_rename = function(from, to)
          moves[#moves + 1] = { from, to }
          return nil, "EIO: simulated", "EIO"
        end,
      }, function()
        ok, err = channels.restore(h.cwd, archived, name)
      end)
      eq(moves, { { archived.path, target } }, "moves")
      eq(ok, false, "result")
      eq(err, "could not restore: EIO: simulated", "reason")
      eq(snapshot(h), before, "files, without any of the target")
      eq(channels.archives(h.cwd), { archived }, "still listed")

      ok, err = channels.restore(h.cwd, archived, name)
      assert_true(ok, "second attempt: " .. tostring(err))
      local after = snapshot(h)
      local log = before[archived.path]
      eq(after[target]:sub(1, #log), log, "log")
      if name == archived.name then
        eq(#after[target], #log, "nothing is added under the same name")
      else
        local line = vim.json.decode(after[target]:sub(#log + 1))
        eq({ line.text, line.renamed }, { "/rename " .. name, "work" }, "the new name is noted once")
      end
      eq(meta_mod.load(meta_mod.path(target)), { about = "archived topic" }, "metadata")
      eq({ after[archived.path], after[meta_mod.path(archived.path)] }, {}, "files left in the archive")
      eq(channels.archives(h.cwd), {}, "archives")
    end)
  end)
end

run_test("restore: the user cannot take the name of a channel that only has a description", function()
  with_group(function(h)
    local archived = add_archive(h)
    for name, about in pairs({ work = "current topic", other = "another topic" }) do
      local log = h.group.log_path(h.cwd, name)
      write(meta_mod.path(log), vim.json.encode({ version = 1, about = about }) .. "\n")
      eq(vim.uv.fs_stat(log), nil, "log of " .. name)
    end
    local before = snapshot(h)

    local offered, asked, opened = nil, {}, {}
    with_stubs(vim.ui, {
      select = function(items, _, on_choice)
        offered = items
        on_choice(items[1])
      end,
      input = function(opts, on_confirm)
        asked[#asked + 1] = opts.prompt
        on_confirm("other")
      end,
    }, function()
      require("huddle.channel_commands").select_archived(h.cwd, function(name)
        opened[#opened + 1] = name
      end)
    end)
    eq(offered, { archived }, "offered")
    eq(asked, { "#work exists. Restore as: " }, "asked for another name")
    h.noted("there is a channel other already")
    eq(opened, {}, "opened")
    eq(snapshot(h), before, "files")
  end)
end)

run_test("restore: cancelling the picker or the replacement name leaves every file unchanged", function()
  with_group(function(h)
    local select_archived = require("huddle.channel_commands").select_archived
    local archived = add_archive(h)
    add_channel(h.group.log_path(h.cwd, "work"), "current", { version = 1, about = "current topic" })
    local before = snapshot(h)
    local function attempt(pick, answer)
      local offered, asked = 0, 0
      with_stubs(vim.ui, {
        select = function(items, opts, choose)
          offered = offered + 1
          eq(items, { archived }, "choices")
          local label = opts.format_item(items[1])
          assert_true(label:find("#work", 1, true) and label:find("from the archive", 1, true), label)
          choose(pick and items[1] or nil)
        end,
        input = function(opts, confirm)
          asked = asked + 1
          eq(opts.default, "work-2026-01-02", "suggested name")
          confirm(answer)
        end,
      }, function()
        select_archived(h.cwd, function() error("must not open a channel") end)
      end)
      eq({ offered, asked }, { 1, pick and 1 or 0 }, "dialogs")
      eq(snapshot(h), before, "archive and current channel")
    end
    attempt(false)
    attempt(true, nil)
    attempt(true, "   ")
    attempt(true, "bad/name")
    h.noted("a channel name has only")
    attempt(true, "main")
    h.noted("there is a channel main already")
  end)
end)

run_test("restore: a channel created while the name dialog is open cannot be overwritten", function()
  with_group(function(h)
    local archived = add_archive(h)
    add_channel(h.group.log_path(h.cwd, "work"), "current", { version = 1 })
    local confirm
    with_stubs(vim.ui, {
      select = function(items, _, choose) choose(items[1]) end,
      input = function(_, cb) confirm = cb end,
    }, function()
      require("huddle.channel_commands").select_archived(h.cwd, function() error("unexpected open") end)
    end)
    local target = h.group.log_path(h.cwd, "new")
    add_channel(target, "concurrent", { version = 1, about = "new topic" })
    local before = snapshot(h)
    assert(confirm)(" #NEW ")
    h.noted("there is a channel new already")
    eq(snapshot(h), before, "both channels and the archive")
    eq(channels.archives(h.cwd), { archived }, "still available")
  end)
end)
