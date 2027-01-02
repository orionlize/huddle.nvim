---Commands, skills, and files that are links, cannot be read, or are not as expected; and commands that cannot run.
local t = require("helpers")
local bot_commands = require("huddle.bot_commands")
local commands = require("huddle.commands")
local completion = require("huddle.completion")
local config = require("huddle.config")

local assert_true = t.assert_true
local wait_for = t.wait_for
local run_test = t.run_test
local with_stubs = t.with_stubs

local function eq(got, want, what)
  assert_true(vim.deep_equal(got, want), (what or "") .. " got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
end

local function drain()
  local done = false
  vim.schedule(function() done = true end)
  wait_for(function() return done end, 1000, "scheduled callbacks")
end

---Run fn(dir, write) with an empty directory that has a home of its own.
local function with_dir(fn)
  local dir, home = vim.fn.tempname(), vim.env.HOME
  vim.fn.mkdir(dir .. "/home", "p")
  dir = vim.uv.fs_realpath(dir)
  local function write(path, lines)
    vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. path), "p")
    vim.fn.writefile(lines or {}, dir .. "/" .. path)
  end
  vim.env.HOME = dir .. "/home"
  completion.invalidate_cache()
  local ok, err = pcall(fn, dir, write)
  vim.env.HOME = home
  completion.invalidate_cache()
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

---The commands or skills by name, without the built-in ones.
local function found(list)
  local out = {}
  for _, entry in ipairs(list) do out[entry.name] = entry.description or "" end
  return out
end

---What is offered at the end of a line: the texts that are inserted.
local function offered(session, line)
  local out
  completion.get_completions(session, line, 0, #line, function(r) out = r.items end)
  wait_for(function() return out end, 1000, "completion of " .. line)
  return vim.tbl_map(function(i) return i.textEdit.newText end, out)
end

run_test("commands: linked files and directories are offered under the name of the link, broken links are not", function()
  with_dir(function(dir, write)
    write("repo/.git/HEAD")
    write("repo/.claude/commands/plain.md", { "---", "description: Plain", "---" })
    write("shared/review-v2.md", { "---", "description: Shared review", "argument-hint: <file>", "---" })
    write("shared/team/deploy.md", { "---", "description: Team deploy", "---" })
    write("shared/team/notes.txt")
    local base = dir .. "/repo/.claude/commands/"
    local function link(target, name) assert_true(vim.uv.fs_symlink(target, base .. name), name) end
    link(dir .. "/shared/review-v2.md", "linked.md")
    link("../../../shared/team", "team")
    link(dir .. "/nowhere.md", "broken.md")
    link(dir .. "/nowhere", "gone")
    link(dir .. "/shared/team/notes.txt", "notes.txt")
    link("loop.md", "loop.md")
    -- A directory that leads back into itself ends somewhere.
    link(base, "self")

    local all = found(completion.discover_local_commands("claude", dir .. "/repo"))
    eq({ all.plain, all.linked, all["team:deploy"] }, { "Plain", "Shared review", "Team deploy" })
    for name in pairs(all) do
      assert_true(not name:find("broken", 1, true) and not name:find("gone", 1, true) and not name:find("loop", 1, true) and not name:find("notes", 1, true), name)
    end
    eq(all["self:linked"], "Shared review", "one level down")
    assert_true(vim.tbl_count(all) < 20, "the loop is cut: " .. vim.inspect(vim.tbl_keys(all)))

    local session = { adapter = "claude", cwd = dir .. "/repo", state = "idle" }
    local texts = offered(session, "/")
    for _, want in ipairs({ "/plain", "/linked ", "/team:deploy" }) do
      assert_true(vim.list_contains(texts, want), want .. " in " .. vim.inspect(texts))
    end
    assert_true(not vim.list_contains(texts, "/broken") and not vim.list_contains(texts, "/gone"), vim.inspect(texts))

    -- Prompts of codex have no namespaces, so only the file counts.
    vim.fn.mkdir(dir .. "/home/.codex/prompts", "p")
    assert_true(vim.uv.fs_symlink(dir .. "/shared/review-v2.md", dir .. "/home/.codex/prompts/check.md"))
    assert_true(vim.uv.fs_symlink(dir .. "/shared/team", dir .. "/home/.codex/prompts/team"))
    eq(found(completion.discover_local_commands("codex", dir .. "/repo")), { ["prompts:check"] = "Shared review" })
  end)
end)

run_test("commands and skills: those above the repository do not count, and the nearest one wins", function()
  with_dir(function(dir, write)
    local function both(path, name, text)
      write(path .. "/.claude/commands/" .. name .. ".md", { "---", "description: " .. text, "---" })
      write(path .. "/.claude/skills/" .. name .. "/SKILL.md", { "---", "name: " .. name, "description: " .. text, "---" })
    end
    both("", "outside", "above the repository")
    both("repo", "top", "of the repository")
    both("repo", "same", "far")
    both("repo/sub", "same", "near")
    for _, git in ipairs({ "directory", "file of a worktree" }) do
      if git == "directory" then
        write("repo/.git/HEAD")
      else
        vim.fn.delete(dir .. "/repo/.git", "rf")
        write("repo/.git", { "gitdir: elsewhere" })
      end
      completion.invalidate_cache()
      for what, list in pairs({
        commands = completion.discover_local_commands("claude", dir .. "/repo/sub"),
        skills = completion.discover_local_skills("claude", dir .. "/repo/sub"),
      }) do
        eq(found(list), { top = "of the repository", same = "near" }, what .. " with a " .. git)
      end
    end
    -- Without a repository, it goes up to the root.
    vim.fn.delete(dir .. "/repo/.git")
    completion.invalidate_cache()
    eq(found(completion.discover_local_commands("claude", dir .. "/repo/sub")).outside, "above the repository")
  end)
end)

run_test("commands and skills: a directory that cannot be read hides nothing else", function()
  with_dir(function(dir, write)
    write("repo/.git/HEAD")
    write("repo/.claude/commands/open/a.md")
    write("repo/.claude/commands/closed/b.md")
    write("repo/.claude/skills/one/SKILL.md", { "---", "name: one", "---" })
    write("home/.claude/skills/mine/SKILL.md", { "---", "name: mine", "---" })
    local closed = { dir .. "/repo/.claude/commands/closed", dir .. "/repo/.claude/skills" }
    local function commands_and_skills()
      completion.invalidate_cache()
      return found(completion.discover_local_commands("claude", dir .. "/repo")), found(completion.discover_local_skills("claude", dir .. "/repo"))
    end
    -- Refused here and not with chmod, which does not stop root, and does nothing on some file systems.
    local scandir, refused = vim.uv.fs_scandir, {}
    with_stubs(vim.uv, { fs_scandir = function(path, ...)
      if not vim.list_contains(closed, path) then return scandir(path, ...) end
      refused[path] = true
      return nil, "EACCES: permission denied: " .. path, "EACCES"
    end }, function()
      local cmds, skills = commands_and_skills()
      eq(cmds, { ["open:a"] = "" })
      eq(skills, { mine = "" })
    end)
    eq(refused, { [closed[1]] = true, [closed[2]] = true }, "refused")
    -- They are there once the directories can be read.
    local cmds, skills = commands_and_skills()
    eq(cmds, { ["open:a"] = "", ["closed:b"] = "" })
    eq(skills, { mine = "", one = "" })
  end)
end)

run_test("files, commands, and skills: a file system that does not tell the types gives the same", function()
  with_dir(function(dir, write)
    write("repo/.git/HEAD")
    write("repo/.claude/commands/ns/a.md")
    write("repo/.claude/commands/b.md")
    write("repo/.claude/skills/one/SKILL.md", { "---", "name: one", "---" })
    write("repo/src/deep/file.lua")
    local function all()
      completion.invalidate_cache()
      local files
      completion.list_files_async(dir .. "/repo", "", function(entries)
        files = vim.tbl_map(function(e) return { e.path, e.is_dir } end, entries)
      end)
      table.sort(files, function(a, b) return a[1] < b[1] end)
      return { files, found(completion.discover_local_commands("claude", dir .. "/repo")), found(completion.discover_local_skills("claude", dir .. "/repo")) }
    end
    with_stubs(completion, { file_finder_name = function() return "lua" end }, function()
      local want, next_entry = all(), vim.uv.fs_scandir_next
      eq(want, { { { "src/", true }, { "src/deep/", true }, { "src/deep/file.lua", false } }, { ["ns:a"] = "", b = "" }, { one = "" } })
      with_stubs(vim.uv, { fs_scandir_next = function(handle) return (next_entry(handle)) end }, function() eq(all(), want, "without types") end)
    end)
  end)
end)

run_test("files: directories alone can reach the limit of the walk without a finder", function()
  with_dir(function(dir)
    for _, name in ipairs({ "a", "b", "c" }) do vim.fn.mkdir(dir .. "/tree/" .. name, "p") end
    with_stubs(completion, { file_finder_name = function() return "lua" end }, function()
      for limit, want in pairs({ [2] = { 2, true }, [3] = { 3, false } }) do
        with_stubs(config.options, { completion = { max_files = limit } }, function()
          completion.invalidate_cache()
          local got
          completion.list_files_async(dir .. "/tree", "", function(entries, truncated)
            for _, entry in ipairs(entries) do assert_true(entry.is_dir and entry.path:match("^%a/$"), entry.path) end
            got = { #entries, truncated }
          end)
          eq(got, want, "limit " .. limit)
        end)
      end
    end)
  end)
end)

run_test("files: a buffer of another directory is not offered, also if its path starts the same", function()
  with_dir(function(dir, write)
    local bufs = {}
    for i, path in ipairs({ "app/in.lua", "app2/out.lua", "other/away.lua" }) do
      write(path)
      bufs[i] = vim.fn.bufadd(dir .. "/" .. path)
      vim.fn.bufload(bufs[i])
      vim.bo[bufs[i]].buflisted = true
    end
    local ok, err = pcall(with_stubs, completion, { file_finder_name = function() return "lua" end }, function()
      local texts = offered({ adapter = "claude", cwd = dir .. "/app", state = "idle" }, "see @")
      eq(texts, { "@in.lua" })
    end)
    for _, buf in ipairs(bufs) do vim.api.nvim_buf_delete(buf, { force = true }) end
    assert_true(ok, tostring(err))
  end)
end)

run_test("frontmatter: only its first 80 lines are read", function()
  with_dir(function(dir)
    local function parse(count)
      local lines = { "---" }
      for i = 1, count do lines[#lines + 1] = "x-" .. i .. ": y" end
      vim.list_extend(lines, { "description: late", "---" })
      vim.fn.writefile(lines, dir .. "/a.md")
      return completion.parse_frontmatter(dir .. "/a.md").description
    end
    eq({ parse(79), parse(80) }, { "late", nil })
  end)
end)

run_test("completion: entries of a CLI without a name are left out, and a name is offered once", function()
  with_dir(function(dir)
    local session = {
      adapter = "codex", cwd = dir, state = "idle", skills_loaded = true,
      commands = { "text", { name = "" }, { name = 7 }, { description = "no name" }, { name = "good", description = "first" }, { name = "good", description = "second" } },
      skills = { "text", { name = "" }, { name = "twice", description = "first" }, { name = "twice", description = "second" }, { name = "off", enabled = false } },
    }
    local all = found(completion.get_command_entries(session))
    eq({ all.good, all[""], all[7] }, { "first" })
    eq(offered(session, "$"), { "$twice " })
    eq(completion.get_skill_entries(session)[1].description, "first")
    eq(completion.get_builtin_commands("another"), {}, "an adapter without commands of its own")
    eq(completion.get_builtin_commands(nil), {}, "no adapter")
  end)
end)

run_test("completion: an empty line offers nothing, and after: only what follows known names", function()
  local session = { adapter = "claude", cwd = t.root, state = "idle" }
  eq(offered(session, ""), {}, "at the start of the line")
  t.with_group(function(h)
    h.say("/add mock_claude:dev one")
    h.wait_prompt("dev", 1)
    h.say("/add mock_codex:qa two")
    h.wait_prompt("qa", 1)
    eq(offered(h.g, "@qa after:"), { "dev", "qa" }, "names")
    eq(offered(h.g, "@qa after:dev,"), { "qa" }, "without the one that is given")
    eq(offered(h.g, "@qa after:dev,q"), { "qa" }, "the start of a name after it")
    for _, line in ipairs({ "@qa after:nobody,d", "@qa after:dev;d", "@qa after:x y,d" }) do
      eq(offered(h.g, line), {}, line)
    end
    h.done("dev", "ONE")
    h.done("qa", "TWO")
  end)
end)

run_test("resume: a loading indicator that cannot be shown leaves no buffer behind", function()
  local tick
  local drivers, view = require("huddle.drivers"), require("huddle.view")
  local new_timer = vim.uv.new_timer
  local finish
  with_stubs(drivers, { get = function() return { list_sessions = function(_, _, cb) finish = cb end } end }, function()
    with_stubs(view, { find_running = function() end, get = function() end }, function()
      with_stubs(vim.uv, { new_timer = function()
        if tick then return new_timer() end
        return { start = function(_, _, _, fn) tick = fn end, stop = function() end, close = function() end }
      end }, function()
        with_stubs(vim.api, { nvim_list_uis = function() return { {} } end }, function() commands.resume("mock_agy") end)
      end)
      local before = vim.api.nvim_list_bufs()
      with_stubs(vim.api, { nvim_open_win = function() error("E565: Not allowed to change text or change window") end }, function()
        tick()
        drain()
        tick()
        drain()
      end)
      eq(#vim.api.nvim_list_bufs(), #before + 1, "one buffer for both frames")
      finish(nil, {})
      eq(vim.api.nvim_list_bufs(), before, "buffers")
    end)
  end)
end)

---Run fn(h, refused) in a channel that has an agent `other` and these commands.
local function with_commands(defs, fn)
  t.with_group(function(h)
    vim.api.nvim_set_current_buf(h.v.buf)
    with_stubs(config.options, { default_provider = "mock_claude", workflows = {}, commands = defs }, function()
      h.say("/add mock_codex:other wait")
      h.wait_prompt("other", 1)
      fn(h, function(text, why)
        local messages = #h.g.messages
        h.notes = {}
        h.say(text)
        h.noted(why)
        eq(h.v:get_prompt_text(), text, "the prompt is kept")
        assert_true(#h.g.messages == messages and not h.g.topics.dev, "nothing is sent: " .. text)
      end)
      h.done("other", "DONE")
    end)
  end)
end

run_test("bot commands: after: and /add in the input cannot change who gets the message", function()
  with_commands({ go = { agent = "dev", prompt = "{input}" } }, function(h, refused)
    refused("/go after:other,nobody look", "unknown agent in after: nobody")
    refused("/go @all after:other look", "put after: behind the agent that has to wait")
    refused("/go look\n/add nobody:x y", "cannot add other agents inside /go")
    refused("/go look\n/add mock_codex:dev y", "cannot add other agents inside /go")
    refused("/go look\n/add mock_codex:all y", "all")
    refused("/go look\n/add mock_codex:x role:nothing y", "nothing")

    -- What is right is done: the agent waits for the other one.
    h.say("/go after:other look")
    wait_for(function() return h.g.topics.dev end, 1000, "the agent is added")
    assert_true(not h.prompts.dev, "waits")
    h.done("other", "FIRST")
    assert_true(h.wait_prompt("dev", 1):find("FIRST", 1, true) ~= nil, "gets the answer")
    h.done("dev", "OK")
    h.g:send_prompt("@other again")
    h.wait_prompt("other", 2)
  end)
end)

run_test("bot commands: no provider for a new agent is told, and the command works once there is one", function()
  with_commands({ go = { agent = "dev", prompt = "{input}" } }, function(h, refused)
    local all = config.options.providers
    with_stubs(config.options, { providers = { mock_codex = all.mock_codex, mock_claude = { adapter = "claude", cmd = { "huddle-no-such-cli" } } } }, function()
      with_stubs(config.options.providers, { mock_codex = { adapter = "codex", cmd = { "huddle-no-such-cli" } } }, function()
        refused("/go now", "no provider can be started for dev")
      end)
      h.say("/go now")
      h.wait_prompt("dev", 1)
      eq(h.g.topics.dev.provider, "mock_codex", "another one")
      h.done("dev", "OK")
    end)
  end)
end)

run_test("bot commands: a dialog that outlives /clear asks nothing more and sends nothing", function()
  local defs = { go = { agent = "dev", prompt = "{env} {tag}", options = { { name = "env", required = true, choices = { "a", "b" } }, { name = "tag", required = true } } } }
  for _, stage in ipairs({ "before", "choice", "text", "dismissed", "blank" }) do
    t.with_group(function(h)
      vim.api.nvim_set_current_buf(h.v.buf)
      with_stubs(config.options, { default_provider = "mock_claude", workflows = {}, commands = defs }, function()
        local selects, inputs = {}, {}
        with_stubs(vim.ui, {
          select = function(items, _, cb) selects[#selects + 1] = function(i) cb(items[i]) end end,
          input = function(_, cb) inputs[#inputs + 1] = cb end,
        }, function()
          h.say("/go")
          if stage ~= "before" then wait_for(function() return selects[1] end, 1000, "choices") end
          if stage ~= "before" and stage ~= "choice" then selects[1](1) end
          h.v:clear()
          h.g = h.v.session
          drain()
          if stage == "choice" then selects[1](1) end
          if stage == "text" then inputs[1]("v1") end
          if stage == "dismissed" then inputs[1](nil) end
          if stage == "blank" then
            h.notes = {}
            inputs[1](" ")
            drain()
            eq(h.notes, {}, "nobody has to correct it any more")
          end
          drain()
          eq({ #selects, #inputs }, ({ before = { 0, 0 }, choice = { 1, 0 }, text = { 1, 1 }, dismissed = { 1, 1 }, blank = { 1, 1 } })[stage], stage)
        end)
        eq({ h.v:get_prompt_text(), #h.g._tasks, h.prompts.dev }, { "", 0 }, stage)
        assert_true(not h.g.topics.dev and bot_commands.get("go"), stage)
      end)
    end)
  end
end)

run_test("files: a working directory that is gone offers nothing, without an error", function()
  local dir, before = vim.fn.tempname(), vim.fn.getcwd()
  vim.fn.mkdir(dir, "p")
  local buf = vim.fn.bufadd(t.root .. "/README.md")
  vim.fn.bufload(buf)
  vim.bo[buf].buflisted = true
  vim.cmd.cd(vim.fn.fnameescape(dir))
  vim.fn.delete(dir, "d")
  local ok, err = pcall(function()
    eq(vim.fn.getcwd(), "", "what Neovim says then")
    for _, finder in ipairs({ "lua", "rg" }) do
      with_stubs(completion, { file_finder_name = function() return finder end }, function()
        eq(offered({ adapter = "claude", state = "idle" }, "@"), {}, finder)
      end)
    end
  end)
  vim.cmd.cd(vim.fn.fnameescape(before))
  completion.invalidate_cache()
  vim.api.nvim_buf_delete(buf, { force = true })
  assert_true(ok, tostring(err))
end)
