---Boundary tests for huddle.changes (binary/oversized files, deletions, unified diff errors, autoread).
local t = require("helpers")
local changes = require("huddle.changes")

local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

run_test("changes.build: skips binary, oversized, and directory targets; handles deleted files and non-diff inputs", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/subdir", "p")
  local function write_bytes(name, data)
    local f = assert(io.open(dir .. "/" .. name, "wb"))
    f:write(data)
    f:close()
  end
  write_bytes("bin.dat", "abc\0def\n")
  write_bytes("normal.txt", "hello\nworld\n")

  local ok, err = pcall(function()
    -- Non-diff / empty inputs return nil
    assert_true(changes.build(nil, dir) == nil, "nil input")
    assert_true(changes.build({ { type = "content", text = "hi" } }, dir) == nil, "no diff items")

    -- Binary file containing NUL falls back to raw item with after = nil
    local bin = changes.build({ { type = "diff", path = "bin.dat", file = dir .. "/bin.dat", oldText = "abc", newText = "xyz" } }, dir)
    assert_true(bin and #bin == 1 and bin[1].after == nil and bin[1].items[1].oldText == "abc", vim.inspect(bin))

    -- Directory path falls back with after = nil
    local sub = changes.build({ { type = "diff", path = "subdir", file = dir .. "/subdir", whole = true, newText = "x" } }, dir)
    assert_true(sub and #sub == 1 and sub[1].after == nil, vim.inspect(sub))

    -- Oversized file (> 2MB) falls back without reading
    local orig_stat = vim.uv.fs_stat
    with_stubs(vim.uv, {
      fs_stat = function(path)
        if path == dir .. "/normal.txt" then
          return { type = "file", size = 3 * 1024 * 1024 }
        end
        return orig_stat(path)
      end,
    }, function()
      local big = changes.build({ { type = "diff", path = "normal.txt", file = dir .. "/normal.txt", oldText = "hello", newText = "HELLO" } }, dir)
      assert_true(big and #big == 1 and big[1].after == nil, vim.inspect(big))
    end)

    -- Deleted file renders +++ /dev/null
    local del = changes.build({
      { type = "diff", path = "normal.txt", file = dir .. "/normal.txt", whole = true, deleted = true, oldText = "hello\nworld\n", newText = "" },
    }, dir)
    assert_true(del and #del == 1 and del[1].after == "", vim.inspect(del))
    assert_true(del[1].items[1].diff:find("--- normal.txt\n+++ /dev/null", 1, true) ~= nil, del[1].items[1].diff)
  end)

  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end)

run_test("changes.build: unified diff edge cases and empty oldText on existing file", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local f = assert(io.open(dir .. "/a.txt", "wb"))
  f:write("one\ntwo\nthree")
  f:close()

  local function build_one(extra)
    return changes.build({ vim.tbl_extend("force", { type = "diff", path = "a.txt", file = dir .. "/a.txt" }, extra) }, dir)[1]
  end

  local ok, err = pcall(function()
    -- Handles "\ No newline at end of file"
    local no_nl = build_one({ diff = "@@ -2,2 +2,2 @@\n two\n-three\n\\ No newline at end of file\n+THREE\n\\ No newline at end of file" })
    assert_true(no_nl.after == "one\ntwo\nTHREE", vim.inspect(no_nl.after))

    -- Rejects invalid unified diffs (zero hunks, out-of-order, out-of-bounds, truncated, bad prefix)
    for _, bad_diff in ipairs({
      "--- a.txt\n+++ a.txt\nno hunks here",
      "@@ -2,1 +2,1 @@\n-two\n+TWO\n@@ -1,1 +1,1 @@\n-one\n+ONE",
      "@@ -10,1 +10,1 @@\n-x\n+y",
      "@@ -1,2 +1,2 @@\n-one\n+ONE",
      "@@ -1,1 +1,1 @@\n?bogus",
    }) do
      assert_true(build_one({ diff = bad_diff }).after == nil, "must reject diff: " .. bad_diff)
    end

    -- Empty oldText without whole=true on an existing file cannot be placed safely
    assert_true(build_one({ oldText = "", newText = "insert" }).after == nil, "empty oldText on existing file")
  end)

  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end)

run_test("changes: edited_files/quickfix_items handle deleted files and sync_buffers respects autoread=false", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  dir = vim.uv.fs_realpath(dir)
  local file = dir .. "/keep.txt"
  vim.fn.writefile({ "v1" }, file)
  local gone = dir .. "/gone.txt"

  local orig_autoread = vim.o.autoread
  vim.cmd("edit " .. vim.fn.fnameescape(file))
  local buf = vim.api.nvim_get_current_buf()

  local ok, err = pcall(function()
    local blocks = {
      {
        kind = "tool_call",
        status = "completed",
        content = {
          { type = "diff", path = "gone.txt", file = gone, whole = true, deleted = true, oldText = "old\n", newText = "" },
          { type = "diff", path = "keep.txt", file = file, oldText = "v1", newText = "v2" },
        },
      },
    }
    local files = changes.edited_files(blocks, 1, dir)
    assert_true(#files == 2 and files[1].note == "deleted", vim.inspect(files))
    local qf = changes.quickfix_items({ files[1] })
    assert_true(#qf == 1 and qf[1].lnum == 1 and qf[1].text == "deleted", vim.inspect(qf))

    -- Disk changes while autoread = false must NOT invoke checktime or reload clean buffer;
    -- positive control: autoread = true invokes checktime once (and skips missing file gone.txt)
    local orig_cmd, checktimes = vim.cmd, {}
    with_stubs(vim, {
      cmd = function(arg)
        if type(arg) == "string" and arg:find("checktime", 1, true) then
          checktimes[#checktimes + 1] = arg
        end
        return orig_cmd(arg)
      end,
    }, function()
      vim.o.autoread = false
      vim.fn.writefile({ "v2" }, file)
      changes.sync_buffers(files)
      assert_true(#checktimes == 0, "autoread=false must not call checktime: " .. vim.inspect(checktimes))
      assert_true(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "v1", "autoread=false must not reload")
      assert_true(not files[2].unsaved, "clean buffer not marked unsaved")

      vim.o.autoread = true
      changes.sync_buffers(files)
      assert_true(#checktimes == 1 and checktimes[1] == ("silent! checktime " .. buf), vim.inspect(checktimes))
      assert_true(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "v2", "autoread=true should reload clean buffer")
    end)
  end)

  vim.o.autoread = orig_autoread
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end)

run_test("changes: an existing file that cannot be opened keeps the raw patch instead of a creation preview", function()
  local path = t.root .. "/README.md"
  local item = { type = "diff", path = "README.md", file = path, whole = true, newText = "replacement" }
  local open = io.open
  with_stubs(io, { open = function(file, mode)
    if file == path then return nil, "access denied" end
    return open(file, mode)
  end }, function()
    local result = assert(changes.build({ item }, t.root))
    assert(#result == 1 and result[1].after == nil and result[1].items[1] == item)
  end)
end)
