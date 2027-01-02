---Each part of the compound conditions in the modules without a window: skills, changes, search, channels, roles, config,
---health, util, deepresearch, and readonly.
local t = require("helpers")
local changes = require("huddle.changes")
local channel_meta = require("huddle.channel_meta")
local channels = require("huddle.channels")
local config = require("huddle.config")
local group_mod = require("huddle.group")
local readonly = require("huddle.readonly")
local roles = require("huddle.roles")
local search = require("huddle.search")
local skills = require("huddle.skills")
local util = require("huddle.util")

local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function has(text, part)
  assert_true(type(text) == "string" and text:find(part, 1, true) ~= nil, "missing: " .. part .. "\nin: " .. tostring(text))
end

---Run fn(dir, write) with an empty directory. The saved state is in it too, and so is the home.
local function with_dir(fn)
  local dir, home, stdpath = vim.fn.tempname(), vim.env.HOME, vim.fn.stdpath
  vim.fn.mkdir(dir .. "/home", "p")
  dir = vim.uv.fs_realpath(dir)
  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. path), "p")
    local f = assert(io.open(dir .. "/" .. path, "wb"))
    f:write(text or "")
    f:close()
    return dir .. "/" .. path
  end
  vim.env.HOME = dir .. "/home"
  local ok, err = pcall(with_stubs, vim.fn, {
    stdpath = function(what) return what == "state" and dir .. "/state" or stdpath(what) end,
  }, function() fn(dir, write) end)
  vim.env.HOME = home
  require("huddle.completion").invalidate_cache()
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

-- Skills ---------------------------------------------------------------------------------------------------------------

run_test("skills: only directories with a SKILL.md and a safe name are listed, and a bad name in it is not used", function()
  with_dir(function(dir, write)
    write("b/good/SKILL.md", "---\nname: other\n---\n")
    write("b/escape/SKILL.md", "---\nname: ../../evil\n---\n")
    write("b/dots/SKILL.md", "---\nname: a..b\n---\n")
    write("b/plain/SKILL.md", "no frontmatter\n")
    write("b/x..y/SKILL.md")
    write("b/-dash/SKILL.md")
    write("b/empty/README.md")
    write("b/file", "text")
    eq(vim.tbl_map(function(s) return s.name end, skills.list(dir .. "/b")), { "dots", "escape", "other", "plain" })
    eq(skills.list(dir .. "/b/file"), {}, "a file")
    eq(skills.list(""), {}, "no directory")
  end)
end)

run_test("skills: targets use the current directory and HOME, and providers named like their CLI need no adapter", function()
  with_dir(function(dir)
    local cwd = vim.fn.getcwd()
    eq(assert(skills.targets({ scope = "project", adapters = { "claude", "claude" } })), { { dir = cwd .. "/.claude/skills", adapters = { "claude" } } })
    with_stubs(config.options, { providers = { codex = {}, off = false } }, function()
      eq(assert(skills.targets()), { { dir = dir .. "/home/.agents/skills", adapters = { "agy", "codex" } } })
      eq(#assert(skills.targets({ adapters = {} })), 1, "an empty list is as none")
      eq({ skills.resolve_adapter("codex") }, { "codex" })
    end)
    with_stubs(config.options, { providers = { mine = { adapter = "claude" } } }, function()
      eq(assert(skills.targets())[1].dir, dir .. "/home/.claude/skills", "the adapter counts, not the name")
    end)
    eq({ skills.resolve_adapter(nil) }, { nil, "target name cannot be empty" })
    assert_true(skills.targets({ home = "/", adapters = { "claude" } }) ~= nil, "the root is a directory too")
    vim.env.HOME = nil
    eq({ skills.targets() }, { nil, "HOME is not set" })
  end)
end)

run_test("skills: an empty name is every skill", function()
  with_dir(function(dir)
    eq(#assert(skills.status({ home = dir, adapters = { "claude" }, skill = "" })), #skills.list())
  end)
end)

run_test("skills: a relative link to the bundled skill counts as installed, one that huddle made elsewhere does not", function()
  with_dir(function(dir, write)
    write("old/demo/SKILL.md")
    write("new/demo/SKILL.md")
    local function opts(from) return { home = dir .. "/home", adapters = { "claude" }, skill_dir = dir .. "/" .. from } end
    local function one(action, from) return assert(skills[action](opts(from)))[1].status end
    local dst = dir .. "/home/.claude/skills/demo"
    eq({ one("install", "old"), one("status", "old") }, { "installed", "installed" })
    -- The other copy of the plugin is still there, so its link may be wanted.
    eq({ one("status", "new"), one("install", "new"), one("uninstall", "new") }, { "conflict", "conflict", "skipped" })
    eq(vim.uv.fs_readlink(dst), dir .. "/old/demo")
    -- Once it is gone, the link can be removed.
    vim.fn.delete(dir .. "/old", "rf")
    eq({ one("status", "new"), one("uninstall", "new"), one("status", "new") }, { "broken", "removed", "missing" })
    assert_true(vim.uv.fs_symlink("../../../new/demo", dst, { dir = true }))
    eq({ one("status", "new"), one("install", "new"), one("uninstall", "new") }, { "installed", "already_installed", "removed" })
  end)
end)

run_test("skills: links in the way to the bundled skills, and file systems without types, make no difference", function()
  with_dir(function(dir, write)
    write("real/demo/SKILL.md")
    assert_true(vim.uv.fs_symlink(dir .. "/real", dir .. "/linked", { dir = true }))
    vim.fn.mkdir(dir .. "/home/.claude/skills", "p")
    local dst = dir .. "/home/.claude/skills/demo"
    for _, case in ipairs({ { "real", "linked" }, { "linked", "real" } }) do
      assert_true(vim.uv.fs_symlink(dir .. "/" .. case[1] .. "/demo", dst, { dir = true }))
      eq(assert(skills.status({ home = dir .. "/home", adapters = { "claude" }, skill_dir = dir .. "/" .. case[2] }))[1].status, "installed", case[1])
      vim.uv.fs_unlink(dst)
    end
    local next_entry = vim.uv.fs_scandir_next
    with_stubs(vim.uv, { fs_scandir_next = function(handle) return (next_entry(handle)) end }, function() eq(#skills.list(dir .. "/real"), 1) end)
  end)
end)

run_test("skills: a marker that cannot be read gives no ownership", function()
  with_dir(function(dir, write)
    write("new/demo/SKILL.md")
    local marker = write("home/.claude/skills/demo/.huddle-managed", "/src\nSKILL.md\n")
    local opts = { home = dir .. "/home", adapters = { "claude" }, skill_dir = dir .. "/new" }
    eq(assert(skills.status(opts))[1].status, "installed")
    local readfile = vim.fn.readfile
    with_stubs(vim.fn, { readfile = function(path, ...)
      if path == marker then error("E484: Can't open file " .. path) end
      return readfile(path, ...)
    end }, function() eq(assert(skills.uninstall(opts))[1].status, "skipped") end)
  end)
end)

run_test("skills: a damaged record of links never makes a foreign link ours, and is replaced", function()
  with_dir(function(dir, write)
    write("new/demo/SKILL.md")
    local opts = { home = dir .. "/home", adapters = { "claude" }, skill_dir = dir .. "/new" }
    local dst = dir .. "/home/.claude/skills/demo"
    vim.fn.mkdir(vim.fs.dirname(dst), "p")
    for _, text in ipairs({ "{", "7", '"text"', "null" }) do
      write("state/huddle/skill_links.json", text)
      assert_true(vim.uv.fs_symlink(dir .. "/gone", dst, { dir = true }))
      eq(assert(skills.status(opts))[1].status, "conflict", text)
      vim.uv.fs_unlink(dst)
      eq(assert(skills.install(opts))[1].status, "installed", text)
      eq(vim.json.decode(vim.fn.readfile(dir .. "/state/huddle/skill_links.json")[1]), { [dst] = dir .. "/new/demo" }, text)
      vim.uv.fs_unlink(dst)
    end
  end)
end)

run_test("skills: a marker only gives ownership of files that are directly in its directory", function()
  with_dir(function(dir, write)
    write("new/demo/SKILL.md")
    write("home/.claude/skills/outside.txt", "mine")
    local opts = { home = dir .. "/home", adapters = { "claude" }, skill_dir = dir .. "/new" }
    local base = "home/.claude/skills/demo/"
    for _, name in ipairs({ "", ".", "..", "../outside.txt", "sub\\x" }) do
      write(base .. ".huddle-managed", "/src\n" .. name .. "\n")
      eq(assert(skills.status(opts))[1].status, "conflict", name)
      eq(assert(skills.uninstall(opts))[1].status, "skipped", name)
    end
    -- With a right name besides, only that one is removed.
    write(base .. ".huddle-managed", "/src\n../outside.txt\nSKILL.md\ngone.md\nnow-a-dir\n")
    write(base .. "SKILL.md")
    write(base .. "now-a-dir/x", "mine")
    local entry = assert(skills.uninstall(opts))[1]
    eq({ entry.status, entry.err }, { "removed", "kept the files in it that huddle did not install" })
    assert_true(vim.uv.fs_stat(dir .. "/home/.claude/skills/outside.txt") and vim.uv.fs_stat(dir .. "/" .. base .. "now-a-dir/x"), "kept")
    assert_true(not vim.uv.fs_lstat(dir .. "/" .. base .. "SKILL.md"), "removed")
    -- A marker that is a link, or a directory, is none.
    write("marker", "/src\nSKILL.md\n")
    assert_true(vim.uv.fs_symlink(dir .. "/marker", dir .. "/" .. base .. ".huddle-managed"))
    eq(assert(skills.uninstall(opts))[1].status, "skipped", "linked marker")
  end)
end)

run_test("skills: uninstall does not go through a link of the user to a managed copy", function()
  with_dir(function(dir, write)
    write("new/demo/SKILL.md")
    write("elsewhere/.huddle-managed", "/src\nSKILL.md\n")
    write("elsewhere/SKILL.md", "copy")
    vim.fn.mkdir(dir .. "/home/.claude/skills", "p")
    assert_true(vim.uv.fs_symlink(dir .. "/elsewhere", dir .. "/home/.claude/skills/demo", { dir = true }))
    local opts = { home = dir .. "/home", adapters = { "claude" }, skill_dir = dir .. "/new" }
    eq(assert(skills.uninstall(opts))[1].status, "skipped")
    eq(vim.fn.readfile(dir .. "/elsewhere/SKILL.md"), { "copy" })
  end)
end)

run_test("skills: a copy has the files of the skill, but no hidden files and no directories", function()
  with_dir(function(dir, write)
    write("new/demo/SKILL.md", "v1")
    write("new/demo/.secret", "x")
    write("new/demo/sub/y.md", "y")
    local has_fn = vim.fn.has
    with_stubs(vim.fn, { has = function(k) return k == "win32" and 1 or has_fn(k) end }, function()
      with_stubs(vim.uv, { fs_symlink = function() return nil, "EPERM" end }, function()
        local entry = assert(skills.install({ home = dir .. "/home", adapters = { "claude" }, skill_dir = dir .. "/new" }))[1]
        eq({ entry.status, entry.err }, { "installed" })
      end)
    end)
    local dst = dir .. "/home/.claude/skills/demo"
    local names = {}
    for name in vim.fs.dir(dst) do names[name] = true end
    eq(names, { ["SKILL.md"] = true, [".huddle-managed"] = true })
    eq(vim.fn.readfile(dst .. "/.huddle-managed"), { dir .. "/new/demo", "SKILL.md" })
  end)
end)

run_test("skills: every result that needs attention is a warning, and an error before it stays one", function()
  local function result(status, err) return { skill = "s", status = status, path = "/p", adapters = { "agy", "codex" }, err = err } end
  for status, level in pairs({ broken = "WARN", skipped = "WARN", conflict = "WARN", missing = "INFO", removed = "INFO", error = "ERROR" }) do
    eq({ skills.format_results({ result(status) }) }, { "s [" .. status .. "] /p (agy, codex)", vim.log.levels[level] }, status)
  end
  eq(select(2, skills.format_results({ result("error"), result("skipped") })), vim.log.levels.ERROR)
  eq((skills.format_results({ result("removed", "kept") })), "s [removed] /p (agy, codex) — kept")
end)

-- Changes --------------------------------------------------------------------------------------------------------------

run_test("changes: hunks are applied only as a whole and in order", function()
  with_dir(function(dir, write)
    write("a.txt", "one\n\ntwo\nthree\n")
    local function after(diff, name)
      return assert(changes.build({ { type = "diff", path = name or "a.txt", diff = diff } }, dir))[1].after
    end
    eq(after("@@ -3 +3 @@\n-two\n+TWO"), "one\n\nTWO\nthree\n", "a count that is left out is one")
    eq(after("@@ -1,2 +1,1 @@\n+ONE\n-one\n-"), "ONE\ntwo\nthree\n", "removed lines after the added ones")
    eq(after("@@ -1,3 +1,3 @@\n one\n\n-two\n+TWO"), "one\n\nTWO\nthree\n", "an empty context line without its space")
    eq(after("@@ -1,0 +2,1 @@\n+new\n@@ -3,0 +5,1 @@\n+newer"), "one\nnew\n\ntwo\nnewer\nthree\n", "insertions")
    for what, diff in pairs({
      ["out of order"] = "@@ -3,0 +4,1 @@\n+X\n@@ -1,0 +2,1 @@\n+Y",
      ["behind the end"] = "@@ -99,0 +100,1 @@\n+X",
      ["old lines are missing"] = "@@ -1,2 +1,1 @@\n-one\n+ONE",
      ["new lines are missing"] = "@@ -1,1 +1,2 @@\n-one\n+ONE",
    }) do
      eq(after(diff), nil, what)
    end
    eq(after("@@ -1 +1 @@\n-x\n+y", "missing.txt"), nil, "a file that is not there")
  end)
end)

run_test("changes: text edits of new, empty, and unchanged files", function()
  with_dir(function(dir, write)
    write("empty.txt", "")
    write("same.txt", "x\n")
    write("nul.txt", "x")
    local function build(item) return assert(changes.build({ "no table", vim.tbl_extend("force", { type = "diff" }, item) }, dir))[1] end
    local created = build({ path = "new.txt", newText = "a\n" })
    eq(created.after, "a\n")
    has(created.items[1].diff, "--- /dev/null\n+++ new.txt\n@@")
    eq(build({ path = "new.txt", oldText = "gone", newText = "a" }).after, nil, "old text of a file that is not there")
    eq(build({ path = "empty.txt", newText = "a\n" }).after, "a\n", "an empty file")
    eq(build({ path = "same.txt", oldText = "x\n" }).after, "", "without new text, it is removed")
    eq(build({ path = "same.txt", whole = true, newText = "x\n" }).items[1].diff, "--- same.txt\n+++ same.txt\n(no text changes)")
    eq(build({ file = dir .. "/same.txt", path = "shown.txt", oldText = "x", newText = "y" }).after, "y\n", "`file` comes before `path`")
    eq(build({ file = dir .. "/same.txt", whole = true, newText = "y" }).path, "file", "without a path to show")
    eq(build({ newText = "y" }).after, nil, "an edit that does not say of which file")
    eq(build({ path = "same.txt", newText = "y", replace_all = true }).after, nil, "no place for the new text")
    eq(changes.build("text", dir), nil)
    eq(changes.build({ 7 }, dir), nil)
    eq(changes.absolute_path({ path = "a/../b" }), "b", "without a directory")
    eq(changes.absolute_path({ path = "b" }, ""), "b", "with an empty one")
    eq(changes.absolute_path({ path = "/x/b" }, "/y"), "/x/b")
  end)
end)

run_test("changes: counts and places of edits, of completed tools only", function()
  with_dir(function(dir, write)
    write("f.txt", "zero\na\nb\nlast")
    local function tool(status, ...) return { kind = "tool_call", status = status, content = { ... } } end
    local function diff(item) return vim.tbl_extend("force", { type = "diff", path = "f.txt", file = dir .. "/f.txt" }, item) end
    local function edits(...)
      local files = changes.edited_files({ tool("completed", ...) }, 1, dir)
      local qf = vim.tbl_map(function(i) return { i.lnum, i.text } end, changes.quickfix_items(files))
      return files[1] and { files[1].added, files[1].removed }, qf
    end
    local function check(item, counts, places, what)
      local got, qf = edits(diff(item))
      eq(got, counts, what)
      eq(qf, places, what)
    end
    check({ oldText = "a", newText = "a\nb" }, { 1, 0 }, { { 3, "+ b" } }, "a final line break is not a change")
    check({ oldText = "a\n", newText = "a\nb" }, { 1, 0 }, { { 3, "+ b" } }, "nor is one that is missing")
    check({ newText = "zero\n" }, { 1, 0 }, { { 1, "+ zero" } }, "no old text")
    check({ oldText = "was here" }, { 0, 1 }, { { 1, "- was here" } }, "no new text")
    check({ oldText = "x", newText = "not in the file" }, { 1, 1 }, { { 1, "+ not in the file" } }, "changed since")
    check({ diff = "@@ -2 +2 @@\n-x\n+a\n@@ -9,1 +3,0 @@\n-gone\n\\ No newline at end of file" }, { 1, 2 }, { { 2, "- x" }, { 4, "- gone" } }, "hunks without counts")
    check({ oldText = "a\nold\nb", newText = "a\nb" }, { 0, 1 }, { { 2, "- old" } }, "a line in the middle")
    check({ diff = "@@ -1,2 +0,0 @@\n-x\n-y" }, { 0, 2 }, { { 1, "- x" } }, "several lines, and nothing new")
    check({ diff = "@@ -1,3 +1,3 @@\n+new\n zero\n-x\n-y\n+a" }, { 2, 2 }, { { 1, "+ new" }, { 3, "- x" } }, "one place for each run of changes")
    check({ diff = "@@ -1,1 +1,2 @@\n-x\n+y\n+z\n-not a part of it" }, { 2, 1 }, { { 1, "- x" } }, "text after the hunk")

    eq(changes.edited_files({
      tool("failed", diff({ newText = "x" })),
      { kind = "assistant", status = "completed", content = { diff({ newText = "x" }) } },
      tool("completed", "text", 7, { type = "content" }, { type = "other", file = dir .. "/f.txt" }, { type = "diff", path = "f.txt" }),
    }, 1, dir), {}, "no edits of files")
    -- The file is gone.
    os.remove(dir .. "/f.txt")
    local _, qf = edits(diff({ oldText = "a", newText = "b" }))
    eq(qf, { { 1, "+ b" } })
  end)
end)

run_test("changes: only loaded buffers of the edited file itself are reloaded or marked as unsaved", function()
  with_dir(function(dir, write)
    local file, other = write("a.txt", "v1\n"), write("b.txt", "v1\n")
    local bufs = { vim.fn.bufadd(file), vim.fn.bufadd(other) }
    local entry = { path = "a.txt", file = file, items = {} }
    local checked, cmd = {}, vim.cmd
    local ok, err = pcall(with_stubs, vim, { cmd = function(c) checked[#checked + 1] = c end }, function()
      changes.sync_buffers({ entry })
      eq(checked, {}, "not loaded")
      for _, buf in ipairs(bufs) do vim.fn.bufload(buf) end
      vim.bo[bufs[2]].modified = true
      changes.sync_buffers({ entry })
      eq({ checked, entry.unsaved }, { { "silent! checktime " .. bufs[1] } }, "the other file does not matter")
      vim.bo[bufs[1]].modified = true
      vim.bo[bufs[1]].buftype = "nofile"
      changes.sync_buffers({ entry })
      eq(entry.unsaved, nil, "a buffer that is no file")
      vim.bo[bufs[1]].buftype = ""
      vim.bo[bufs[1]].modified = true
      changes.sync_buffers({ entry })
      eq({ #checked, entry.unsaved }, { 1, true })
      vim.bo[bufs[1]].modified = false
      os.remove(file)
      changes.sync_buffers({ entry })
      eq(#checked, 1, "a file that is gone is not read")
    end)
    vim.cmd = cmd
    for _, buf in ipairs(bufs) do vim.api.nvim_buf_delete(buf, { force = true }) end
    assert_true(ok, tostring(err))
  end)
end)

-- Search and channel files ---------------------------------------------------------------------------------------------

---Save messages of a channel, or of an archived one.
local function save(cwd, name, messages)
  local path = group_mod.log_path(cwd, name)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(vim.tbl_map(function(m) return type(m) == "string" and m or vim.json.encode(m) end, messages), path)
  return path
end

run_test("search: a day counts from its start to its end, and dates that do not exist are refused", function()
  local function day(d, h) return os.time({ year = 2026, month = 12, day = d, hour = h or 0 }) end
  eq(assert(search.parse("since:2026-12-25")).since, day(25))
  eq(assert(search.parse("until:2026-12-25")).until_, day(26) - 1)
  for _, text in ipairs({ "2026-02-30", "2026-13-01", "2026-12-32", "2026-00-10", "3x", "soon" }) do
    for _, key in ipairs({ "since", "until" }) do
      local query, err = search.parse(key .. ":" .. text)
      assert_true(query == nil, text)
      has(err, '"' .. text .. '" is no time')
    end
  end
  for unit, secs in pairs({ h = 3600, d = 86400, w = 604800 }) do
    local since = assert(search.parse("since:2" .. unit)).since
    assert_true(math.abs(os.time() - 2 * secs - since) <= 1, unit)
  end
  for _, text in ipairs({ "from:dev", "in:review", "since:1d", "until:1d", "word" }) do
    assert_true(search.parse(text) ~= nil, text .. " alone is enough")
  end
  has(select(2, search.parse("  ")), "say what to search")
end)

run_test("search: each filter alone, the line that is shown, and messages without a time", function()
  with_dir(function(dir)
    save(dir, "main", {
      { from = "user", text = "\n\nFirst line\nthe Parser breaks\nparser again", time = 1000 },
      { from = "dev", id = 1, provider = "claude", text = "parser fixed", time = 2000 },
      { from = "claude#02", id = 2, provider = "claude", text = "old parser" },
      { from = "user", by = "lead#01", text = "parser task", time = 2000 },
      { from = "user", text = "recalled parser", recalled = true, time = 5000 },
    })
    save(dir, "blank", { { from = "user", by = "nobody", text = "" } })
    save(dir, "review", { { from = "dev", id = 1, provider = "codex", text = ("x"):rep(50) .. " parser " .. ("y"):rep(200), time = 3000 } })
    local archive = group_mod.log_path(dir):gsub("%.jsonl$", "") .. "/archive"
    vim.fn.mkdir(archive .. "/dir-20261225-231405.jsonl", "p")
    vim.fn.writefile({ vim.json.encode({ from = "user", text = "archived parser", time = 4000 }) }, archive .. "/old%20one-20261225-231405.jsonl")
    vim.fn.writefile({}, archive .. "/notes.txt")
    local archives = channels.archives(dir)
    eq({ #archives, archives[1].name, archives[1].time }, { 1, "old one", "2026-12-25 23:14" }, "a directory is no archived channel")
    local function found(text)
      return vim.tbl_map(function(r) return r.label end, (search.run(dir, assert(search.parse(text)))))
    end
    local function at(time) return os.date("%Y-%m-%d %H:%M", time) end
    local first = "#main · " .. at(1000) .. " · You · "
    local fixed = "#main · " .. at(2000) .. " · dev #r1 · parser fixed"
    local task = "#main · " .. at(2000) .. " · lead#01 · parser task"
    local old = "#main · no time · claude#02 #r2 · old parser"
    local review = "#review · " .. at(3000) .. " · dev #r1 · ..." .. ("x"):rep(39) .. " parser " .. ("y"):rep(73) .. "..."
    local archived = "#old one (archived) · " .. at(4000) .. " · You · archived parser"
    eq(found("PARSER"), { archived, review, task, fixed, first .. "the Parser breaks", old }, "newest first, and the later one of two at the same time")
    eq(found("parser breaks"), { first .. "the Parser breaks" }, "all words")
    eq(found("in:main from:me"), { first .. "First line" }, "without a word, the first line that is not empty")
    eq(found("from:Claude"), { fixed, old }, "provider")
    eq(found("from:claude#02"), { old }, "one agent")
    eq(found("from:nobody"), { "#blank · no time · nobody · " }, "a message without a text")
    eq(found("from:lead"), { task }, "without the number")
    eq(found("from:DEV in:main"), { fixed }, "agent")
    local function between(since, until_)
      local out = {}
      for _, r in ipairs((search.run(dir, { words = {}, since = since, until_ = until_ }))) do out[#out + 1] = r.msg.time or "none" end
      return out
    end
    eq(between(2000), { 4000, 3000, 2000, 2000 }, "since")
    eq(between(nil, 2000), { 2000, 2000, 1000 }, "until")
    eq(between(1001, 3000), { 3000, 2000, 2000 }, "both")
  end)
end)

run_test("search: an archived channel is shown at the message, with who wrote it and when", function()
  with_dir(function(dir)
    local archive = group_mod.log_path(dir):gsub("%.jsonl$", "") .. "/archive"
    vim.fn.mkdir(archive, "p")
    vim.fn.writefile(vim.tbl_map(vim.json.encode, {
      { from = "user", text = "ask", time = 1000 },
      { from = "user", by = "lead#01", text = "task" },
      { from = "dev", id = 3, provider = "claude", text = "needle\nmore", time = 2000 },
    }), archive .. "/old-20261225-231405.jsonl")
    local result = search.run(dir, assert(search.parse("needle")))[1]
    local win = vim.api.nvim_get_current_win()
    search.show_archived(result)
    local lines, row = vim.api.nvim_buf_get_lines(0, 0, -1, false), vim.api.nvim_win_get_cursor(0)[1]
    vim.cmd.close()
    vim.api.nvim_set_current_win(win)
    eq(lines, {
      "# Huddle · #old · archived 2026-12-25 23:14", "", "/restore makes it a channel again", "",
      "## You" .. os.date(" · %Y-%m-%d %H:%M", 1000), "ask", "",
      "## lead#01", "task", "",
      "## dev · #r3" .. os.date(" · %Y-%m-%d %H:%M", 2000), "needle", "more", "",
    })
    eq(row, 11)
  end)
end)

run_test("channels: the last message is found behind damaged lines and in front of much that is not shown", function()
  with_dir(function(dir)
    local function last(messages)
      local msg = channels.last_message(save(dir, "a", messages))
      return msg and msg.text
    end
    eq(last({ { from = "user", text = "only" } }), "only", "also in the first line")
    eq(last({ { from = "user", text = "said" }, "{ broken", "7", '{"from":"user"}', '{"from":"user","text":7}' }), "said")
    eq(last({ "{ broken" }), nil)
    local hidden = { from = "user", text = ("h"):rep(1000), recalled = true }
    local many = { { from = "user", text = "early" } }
    for _ = 1, 80 do many[#many + 1] = hidden end
    eq(last(many), "early", "the whole file is read if its end has none")
    table.remove(many, 1)
    eq(last(many), nil)
  end)
end)

run_test("channels: only files with a description count as described", function()
  with_dir(function(dir)
    local base = (group_mod.log_path(dir):gsub("%.jsonl$", ""))
    vim.fn.mkdir(base .. "/dir.meta.json", "p")
    local function meta(name, text) vim.fn.writefile({ text }, base .. "/" .. name .. ".meta.json") end
    meta("good%20one", '{"about":"parser","read":3,"unread":1}')
    meta("empty", '{"about":""}')
    meta("number", '{"about":7,"read":-1,"unread":1.5}')
    meta("text", '"about"')
    meta("count", "7")
    meta("broken", "{")
    vim.fn.writefile({ '{"about":"x"}' }, base .. "/plain.json")
    eq(channels.described(dir), { "good one" })
    eq(channel_meta.load(base .. "/good%20one.meta.json"), { about = "parser", read = 3, unread = 1 })
    for _, name in ipairs({ "empty", "number", "text", "count", "broken", "missing" }) do
      eq(channel_meta.load(base .. "/" .. name .. ".meta.json"), {}, name)
    end
    meta("zero", '{"read":0,"unread":"1"}')
    eq(channel_meta.load(base .. "/zero.meta.json"), { read = 0 })
    eq(channel_meta.replace(base .. "/missing.meta.json", {}), true, "nothing to remove")
    eq(channel_meta.replace(base .. "/zero.meta.json", {}), true)
    assert_true(not vim.uv.fs_stat(base .. "/zero.meta.json"), "removed")
  end)
end)

-- Roles, config, health ------------------------------------------------------------------------------------------------

run_test("roles: what is wrong with a role is told, and false clears a field", function()
  local function get(role)
    local out
    with_stubs(config.options, { roles = { r = role } }, function() out = { roles.get("r") } end)
    return out[1] ~= nil, out[2]
  end
  for field, text in pairs({ model = "a model", effort = "an effort" }) do
    for _, bad in ipairs({ "", 7, true }) do
      eq({ get({ [field] = bad }) }, { false, "the role r has " .. text .. " that is not a string" }, field)
    end
    eq({ get({ [field] = "x" }) }, { true })
  end
  eq({ get({ model = false, effort = false, provider = false, permission = false, instructions = false }) }, { true })
  eq({ get({ provider = "nope" }) }, { false, "the role r has the unknown provider nope" })
  eq({ get(false) }, { false, "there is no role r; define it under roles in setup()" })
  with_stubs(config.options, { roles = { a = {}, b = {} } }, function()
    eq(select(2, roles.get("r")), "there is no role r; choose from a, b")
  end)
end)

run_test("roles: the user comes before the provider's part of a role, that before the CLI's part, and the role before the config", function()
  local function apply(role, options, cfg, provider)
    local out
    with_stubs(config.options, { roles = { r = role }, providers = { mine = { adapter = "codex" }, codex = {} } }, function()
      out = assert(roles.apply(provider or "mine", cfg or { adapter = "codex", model = "config", effort = "config" }, vim.tbl_extend("force", { role = "r" }, options or {})))
    end)
    return { out.model, out.effort, out.sandbox }
  end
  eq(apply({}), { "config", "config" }, "a role that sets nothing")
  eq(apply({ model = "role", effort = "role", permission = "read-only" }), { "role", "role", "read-only" })
  eq(apply({ model = false, effort = false, permission = false }), { "config", "config" }, "cleared")
  local both = { model = "role", effort = "role", permission = "read-only", providers = { codex = { model = "cli", effort = "cli" }, mine = { model = "own", sandbox = "own" }, other = { model = "other" } } }
  eq(apply(both), { "own", "cli", "own" })
  eq(apply(both, { model = "user", effort = "user" }), { "user", "user", "own" })
  eq(apply({ model = "role", providers = { codex = false, mine = false } }), { "role", "config" }, "parts that are switched off")
  -- A model belongs to the provider of the role.
  eq(apply({ model = "role", effort = "role", provider = "codex" }), { "config", "role" }, "on another provider")
  eq(apply({ model = "role", provider = "mine" }), { "role", "config" }, "on its own")
  eq(apply({ permission = "read-only", providers = { codex = { model = "cli" } } }, nil, {}, "codex"), { "cli", nil, "read-only" }, "a provider named like its CLI")
end)

run_test("roles: the prompt has the instructions only if there are any", function()
  with_stubs(config.options, { roles = { blank = { instructions = " \n" }, off = { instructions = false }, full = { instructions = " Do it. ", permission = "read-only" }, bad = { model = 7 } } }, function()
    eq(roles.prompt("blank"), 'Your role in this channel is "blank".')
    eq(roles.prompt("off"), 'Your role in this channel is "off".')
    eq(vim.split(roles.prompt("full"), "\n")[3], "Do it.")
    eq({ roles.prompt(nil), roles.prompt("bad"), roles.prompt("none") }, {})
  end)
end)

run_test("config: everything of a kind can be switched off with false", function()
  with_stubs(config.options, { commands = false, workflows = false, roles = false }, function()
    eq({ config.command_names(), roles.names(), config.command_source("review") }, { {}, {} })
    eq(select(2, roles.get("r")), "there is no role r; define it under roles in setup()")
  end)
  local saved, installed = config.options, 0
  local ok, err = pcall(with_stubs, skills, { install = function() installed = installed + 1 return {} end }, function()
    for _, value in ipairs({ false, { auto_install = false }, { auto_install = "yes" } }) do
      require("huddle").setup({ providers = saved.providers, log_file = saved.log_file, skills = value })
    end
  end)
  config.options = saved
  assert_true(ok, tostring(err))
  eq(installed, 0)
end)

run_test("config: an unknown default provider is not replaced by another one without a word", function()
  with_stubs(config.options, { default_provider = "typo" }, function() eq({ config.get_provider() }, { "typo" }) end)
end)

run_test("health: only what is set is reported, and a good setup has no warning of its workflows", function()
  local function check(options)
    local out = { info = {}, warn = {} }
    with_stubs(config.options, options, function()
      with_stubs(skills, { status = function() return nil, "no HOME" end }, function()
        with_stubs(vim.health, {
          start = function() end, ok = function() end, error = function() end,
          info = function(m) table.insert(out.info, m) end, warn = function(m) table.insert(out.warn, assert(m)) end,
        }, require("huddle.health").check)
      end)
    end)
    return table.concat(out.info, "\n"), table.concat(out.warn, "\n")
  end
  local step = { steps = { { agent = "a", prompt = "{goal}" } } }
  local info, warn = check({ log_file = "/tmp/x.log", completion = { enabled = true }, workflows = { mine = step }, commands = {} })
  has(info, "debug log file: /tmp/x.log")
  has(info, "completion file finder: ")
  assert_true(not warn:find("mine", 1, true), warn)
  for _, options in ipairs({ { log_file = "", completion = { enabled = false } }, { log_file = false, completion = false } }) do
    info = check(options)
    assert_true(not info:find("debug log", 1, true) and not info:find("file finder", 1, true), info)
  end
  -- The workflow runs under another name, or its command is the one that is wrong.
  _, warn = check({ workflows = { mine = step }, commands = { mine = { agent = "dev", prompt = "x" }, run = { workflow = "mine", prompt = "{input}" } } })
  assert_true(not warn:find("cannot be run", 1, true), warn)
  _, warn = check({ workflows = { mine = step }, commands = { mine = { prompt = "x" } } })
  has(warn, "the command /mine must set either workflow or agent")
  assert_true(not warn:find("does something else", 1, true), warn)
  _, warn = check({ workflows = { Bad = step, broken = {} }, commands = {} })
  has(warn, "the workflow Bad cannot be run as /Bad: a command has lowercase letters, digits, - and _")
  local _, count = warn:gsub("broken", "")
  assert_true(count <= 1, "what is wrong with a workflow is told once: " .. warn)
end)

-- Util -----------------------------------------------------------------------------------------------------------------

run_test("util: usage of turns adds up, also if a part is not known", function()
  local function usage(extra) return vim.tbl_extend("force", { input = 10, cached = 4, output = 1 }, extra or {}) end
  local sum = util.add_usage(usage({ cost = 1, secs = 5 }), usage({ cost = 2, secs = 6 }))
  eq(sum, { input = 20, cached = 8, output = 2, cost = 3, secs = 11 })
  eq(util.add_usage(usage(), usage()), { input = 20, cached = 8, output = 2 }, "no cost at all is not partial")
  for _, pair in ipairs({ { usage({ cost = 1, secs = 5 }), usage() }, { usage(), usage({ cost = 1, secs = 5 }) } }) do
    eq(util.add_usage(pair[1], pair[2]), { input = 20, cached = 8, output = 2, cost = 1, secs = 5, partial = true })
  end
  for _, pair in ipairs({ { usage({ cost = 1, partial = true }), usage({ cost = 1 }) }, { usage({ cost = 1 }), usage({ cost = 1, partial = true }) } }) do
    eq(util.add_usage(pair[1], pair[2]).partial, true)
  end
  local one = usage()
  assert_true(util.add_usage(one, nil) == one and util.add_usage(nil, one) == one and util.add_usage(nil, nil) == nil, "one of them")

  eq(util.to_usage({ input = "5", cached = -1, output = {}, cost = "x", partial = "yes" }), { input = 5, cached = 0, output = 0 })
  eq(util.to_usage({ partial = true, cost = 1 }).partial, true)
  eq(util.usage_label(nil), "")
  eq(util.usage_label(usage({ cost = 0 })), "↑6 ⟳4 ↓1", "no cost")
  eq(util.usage_label({ input = 0, cached = 0, output = 0, cost = 0.5, secs = 5, partial = true }, true), "5s · $0.50+", "no tokens")
  eq(util.usage_label(usage({ secs = 5 })), "↑6 ⟳4 ↓1", "the time only in the long one")
  eq({ util.format_tokens(-1), util.format_tokens("7"), util.format_tokens(0), util.format_tokens(1500) }, { "", "", "0", "1.5k" })
end)

run_test("util: limits that are not set do not cut, and empty values are no errors", function()
  eq({ util.truncate_chars("abc", nil) }, { "abc", false })
  eq({ util.truncate_chars("abc", -1) }, { "abc", false })
  eq({ util.truncate_chars(nil, 2) }, { "", false })
  for _, limit in ipairs({ 0, -1 }) do
    eq({ util.truncate_text("a\nb", limit, limit) }, { { "a", "b" }, false, 0 })
  end
  eq({ util.truncate_text("a\nb", nil, nil) }, { { "a", "b" }, false, 0 })
  eq({ util.truncate_text(nil, 1, 1) }, { {}, false, 0 })
  eq({ util.split_lines(nil), util.split_lines("") }, { {}, {} })
  eq({ util.shorten_path("/a/b", nil), util.shorten_path("/a/b", ""), util.shorten_path("/a/b", "/a"), util.shorten_path(7, "/a") }, { "/a/b", "/a/b", "b", "7" })
  eq({ util.has_cap(nil), util.has_cap(false), util.has_cap(vim.NIL), util.has_cap(0), util.has_cap({}) }, { false, false, false, true, true })
  eq((util.escape_statusline(nil)), "")
  eq({ util.definition_names(nil) }, { {}, {} })
end)

run_test("util: readable JSON keeps numbers, truth values, and keys that are no list", function()
  eq(util.pretty_json({ b = true, n = 1.5, s = 'q"\n' }), '{\n  "b": true,\n  "n": 1.5,\n  "s": "q\\"\\n"\n}')
  eq(util.pretty_json({ [0] = "a" }), '{\n  "0": "a"\n}', "an index that is no place")
  eq(util.pretty_json({ [1.5] = "a" }), '{\n  "1.5": "a"\n}')
  eq(util.pretty_json({ "a", [3] = "c" }), '{\n  "1": "a",\n  "3": "c"\n}', "a gap")
  eq(util.pretty_json({ [0] = "a", [2] = "b" }), '{\n  "0": "a",\n  "2": "b"\n}', "as many as the highest index")
  eq(util.pretty_json({ [1.5] = "a", [2] = "b" }), '{\n  "1.5": "a",\n  "2": "b"\n}')
  eq(util.pretty_json({ ["k\n"] = 1 }), '{\n  "k\\n": 1\n}', "a key with a line break")
  eq(util.pretty_json({ "a", "b" }), '[\n  "a",\n  "b"\n]')
end)

run_test("util: lists are logged as they are, nothing is logged without a path, and messages are information", function()
  with_dir(function(dir)
    local path = dir .. "/log"
    with_stubs(config.options, { log_file = path }, function() util.log("out", { "a", { token = "x" } }) end)
    eq(vim.fn.readfile(path)[1]:match("%[out%] (.*)$"), '["a",{"token":"[REDACTED]"}]')
    for _, off in ipairs({ false, "" }) do
      with_stubs(config.options, { log_file = off }, function() util.log("out", "x") end)
    end
    eq(#vim.fn.readfile(path), 1)
  end)
  local told = {}
  with_stubs(vim, { notify = function(...) told[#told + 1] = { ... } end }, function()
    util.notify("a")
    util.notify("b", vim.log.levels.ERROR)
    t.wait_for(function() return #told == 2 end, 1000, "messages")
  end)
  eq(told, { { "huddle: a", vim.log.levels.INFO }, { "huddle: b", vim.log.levels.ERROR } })
end)

run_test("util: the group of an option is its name, unless the option has one of its own", function()
  local flat = util.flatten_select_options({
    { name = "N", group = "g", options = { { value = 1 }, { value = 2, _group = "own" }, "text" } },
    { group = "g", options = { { value = 3 } } },
    { options = { { value = 4 } } },
    { value = 5 }, "text",
  })
  eq(vim.tbl_map(function(o) return { o.value, o._group } end, flat), { { 1, "N" }, { 2, "own" }, { 3, "g" }, { 4 }, { 5 } })
end)

run_test("util: the prefix of a command that is always allowed never has less than its subcommand", function()
  for cmd, want in pairs({
    ["npm run build --x"] = { "npm run build", true },
    ["npm run"] = { nil, false },
    ["npm run --silent"] = { nil, false },
    ["npm test a"] = { "npm test", true },
    ["cargo run x"] = { "cargo run", true },
    ["git --version"] = { nil, false },
    ["git"] = { nil, false },
    ["git a/b"] = { nil, false },
    ["/usr/bin/git status x"] = { "/usr/bin/git status", true },
    ["/bin/rm x"] = { "/bin/rm x", false },
    ["/usr/bin/sudo /bin/rm x"] = { "/usr/bin/sudo /bin/rm x", false },
    ["sudo /usr/bin/git status x"] = { "sudo /usr/bin/git status", true },
    ["sudo"] = { "sudo", false },
    ["-x y"] = { "-x y", false },
    ["dir/ x"] = { "dir/", true },
    ["sudo dir/ x"] = { "sudo dir/", true },
    ["make all"] = { "make", true },
  }) do
    local prefix, is_prefix = util.extract_command_prefix(cmd)
    assert_true(prefix == want[1] and is_prefix == want[2], cmd .. ": " .. vim.inspect({ prefix, is_prefix }))
  end
end)

-- Deep research --------------------------------------------------------------------------------------------------------

run_test("deepresearch: only complete data of an agent counts, and what is missing is told", function()
  local d = require("huddle.deepresearch")
  eq({ d.plan("7 {}"), d.plan('{"questions": "text"}'), d.plan('{"other": 1}'), d.plan("{ broken }") }, {})
  eq(d.plan('Text {"questions": ["a", " ", 7, "b\\nc"]} and }'), "1. a\n2. b c", "the first object, if the longest part is none")
  eq({ d.claims('{"uncertainties": []}'), d.claims('{"claims": []}'), d.claims(nil) }, {})
  local claim = { claim = "c", evidence = "e", source_title = "T", source_locator = "u" }
  local shown, data = d.claims(vim.json.encode({ claims = { "text", 7, claim }, uncertainties = { " ", "u1", "u2" } }))
  eq(shown, "1. c\n   - Evidence: e\n   - Source: T — u (, confidence )\n\nUncertain:\n- u1\n- u2")
  eq({ data.dropped, data.uncertainties }, { 2, { "u1", "u2" } })
  eq({ d.verdicts("{}"), d.verdicts(nil) }, {})
  eq((d.verdicts('{"verdicts": [7, {"claim_id": "claim-1", "supported": true, "reason": "r"}, {"claim_id": "claim-2", "supported": "yes", "reason": "s"}]}')),
    "- : not supported. \n- claim-1: supported. r\n- claim-2: not supported. s")
end)

run_test("deepresearch: a claim is left out without a whole verdict, and the reason is in the report", function()
  local d = require("huddle.deepresearch")
  local function run(verdicts, claims)
    return { goal = "g", answers = {
      planner = { data = { questions = { "q" } } },
      research1 = { data = { claims = claims or { { claim = "c", evidence = "e", source_title = "T", source_locator = "u" } } } },
      verifier1 = verdicts and { data = { verdicts = verdicts } },
    } }
  end
  local function verdict(extra) return vim.tbl_extend("force", { claim_id = "claim-1", supported = true, reason = "", evidence = "e", source_title = "V", source_locator = "u" }, extra or {}) end
  eq(#d.verified(run({ verdict() })), 1)
  for _, key in ipairs({ "evidence", "source_title", "source_locator" }) do
    local out, notes = d.verified(run({ verdict({ [key] = "" }) }))
    eq({ out, notes }, { {}, { "Left out after the check: c (no evidence given)" } }, key)
  end
  eq(select(2, d.verified(run({ verdict({ supported = false, reason = "wrong" }) }))), { "Left out after the check: c (wrong)" })
  for what, verdicts in pairs({ none = false, empty = {}, unknown = { verdict(), verdict({ claim_id = "claim-9" }) } }) do
    eq({ d.verified(run(verdicts)) }, { {}, { "verifier1 gave no usable verdicts, so its 1 claims are left out." } }, what)
  end
  -- The first verifier has the first and the third claim.
  local three = {}
  for i = 1, 3 do three[i] = { claim = "c" .. i, evidence = "e", source_title = "T", source_locator = "u" } end
  eq(d.verified(run({ verdict(), verdict(), verdict({ claim_id = "claim-3" }) }, three)), {}, "one of them twice")
  eq(#d.verified(run({ verdict(), verdict({ claim_id = "claim-3" }) }, three)), 2)
  eq({ d.verified(run(nil, {})) }, { {}, { "No claim had both evidence and a precise source." } })

  local clean = run({ verdict() })
  for what, body in pairs({ zero = "Yes [S1] [S0].", ["only zero"] = "Yes [S0].", ["too high"] = "Yes [S1] [S2].", references = "Yes [S1].\n### References\n- T", sources = "## Sources\n[S1]" }) do
    has(d.report("<report-body>" .. body .. "</report-body>", clean), "- c [S1]")
    assert_true(not d.report("<report-body>" .. body .. "</report-body>", clean):find("Yes", 1, true), what)
  end
  has(d.report(nil, clean), "The written report was missing")
  has(d.report("<report-body>Yes [S1].</report-body>", clean), "- All questions have usable research, and every claim passed the check.")
  has(d.report("<report-body>Yes.</report-body>", run(nil, {})), "**Status: Partial**\n\nNo claim passed the check")
end)

-- Read-only ------------------------------------------------------------------------------------------------------------

run_test("read-only: commands with separators, quotes, and options that hide what they do", function()
  with_dir(function(dir, write)
    write("in/a b.txt")
    write("in/sub/c.txt")
    write("out.txt")
    local root = dir .. "/in"
    for cmd, want in pairs({
      ["cat\tsub/c.txt"] = true,
      ["cat a\\ b.txt"] = true,
      ["cat a\\b.txt"] = false,
      ["cat 'a b.txt' || pwd"] = true,
      ["cat sub/c.txt && pwd"] = true,
      ["cat sub/c.txt 2>/dev/null"] = true,
      ["cat sub/c.txt2>/dev/null"] = false,
      ["rg 'a\nb'"] = false,
      ['rg "a\nb"'] = false,
      ['rg "a\\"b"'] = true,
      ['rg "a\\$b"'] = true,
      ['rg "a\\nb"'] = false,
      ["rg 'a\\nb$'"] = true,
      ["cat ''"] = true,
      ["cat s?b"] = false,
      ["cat ?"] = false,
      ["curl https://a.org/x?y=1"] = true,
      ["cat -n../../out.txt"] = false,
      ["rg --file=../out.txt x"] = false,
      ["rg --file=sub/c.txt x"] = true,
      ["rg --glob=sub/../../out.txt"] = false,
      ["head -n5 sub/c.txt"] = true,
      ["rg -f" .. dir .. "/out.txt x"] = false,
      ["rg --file=" .. dir .. "/out.txt x"] = false,
      ["sed -n 1,5p sub/c.txt"] = true,
      ["sed 's/a/b/gI;1p' sub/c.txt"] = true,
      ["sed 's/a/[b/' sub/c.txt"] = true,
      ["sed 's/[/]/b/' sub/c.txt"] = false,
      ["sed 's/[ab]/c/' sub/c.txt"] = true,
      ["sed 's/a/b' sub/c.txt"] = false,
      ["sed 's/a' sub/c.txt"] = false,
      ["sed y/a/b/ sub/c.txt"] = false,
      [""] = false,
    }) do
      eq(readonly.command(cmd, root), want, cmd)
    end
    assert_true(vim.uv.fs_symlink(dir .. "/out.txt", root .. "/link"))
    for cmd, want in pairs({
      ["cat \\ x"] = true,
      ["cat ../\\ x"] = false,
      ["cat link"] = false,
      ["cat -nlink"] = false,
      ["cat -n=link"] = true,
      ["cat --x=link"] = false,
      ["cat -ab" .. dir .. "/out.txt"] = false,
      ["cat -nx../../out.txt"] = false,
    }) do
      eq(readonly.command(cmd, root), want, cmd)
    end
    for _, cwd in ipairs({ vim.NIL, "", "sub", root .. "/sub" }) do
      eq(readonly.command("cat " .. (cwd == "sub" and "c.txt" or root .. "/sub/c.txt"), root, cwd), true, vim.inspect(cwd))
    end
    for _, cwd in ipairs({ "gone", "..", 7, false }) do
      eq(readonly.command("pwd", root, cwd), false, vim.inspect(cwd))
    end
    eq({ readonly.command("pwd", dir .. "/gone", root), readonly.command(nil, root), readonly.command({}, root) }, { false, false, false })
    eq({ readonly.shell_command(nil, root), readonly.shell_command("", root), readonly.shell_command("bash -c pwd", root), readonly.shell_command("bash -x pwd", root) }, { false, false, true, false })
    eq({ readonly.request("Bash", nil, root), readonly.request("Bash", 7, root), readonly.request("WebFetch", "x", root) }, { false, false, false })
  end)
end)
