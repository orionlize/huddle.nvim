local t = require("helpers")
local bc = require("huddle")

local root = t.root
local assert_true = t.assert_true
local wait_for = t.wait_for
local buf_text = t.buf_text
local run_test = t.run_test

run_test("completion trigger parsing handles /, @, $, CJK offsets, and negatives", function()
  local completion = require("huddle.completion")

  local t1 = completion.parse_trigger("/", 1, "claude")
  assert_true(t1 and t1.kind == "command" and t1.trigger == "/" and t1.query == "" and t1.start_col0 == 0, "bare slash trigger")

  local t2 = completion.parse_trigger("  /rev", 6, "agy")
  assert_true(t2 and t2.kind == "command" and t2.query == "rev" and t2.start_col0 == 2, "indented slash trigger")

  assert_true(completion.parse_trigger("/usr/bin", 8, "claude") == nil, "nested slash path should not trigger command")
  assert_true(completion.parse_trigger("see /etc", 8, "claude") == nil, "mid-line slash should not trigger command")
  assert_true(completion.parse_trigger("https://foo", 11, "claude") == nil, "URL should not trigger command")

  local t3 = completion.parse_trigger("check @lua/buf", 14, "agy")
  assert_true(t3 and t3.kind == "file" and t3.trigger == "@" and t3.query == "lua/buf" and t3.start_col0 == 6, "file trigger")

  local t4 = completion.parse_trigger("@lua/", 5, "claude")
  assert_true(t4 and t4.kind == "file" and t4.query == "lua/" and t4.start_col0 == 0, "@lua/ must stay in file mode")

  local cjk = "请看 @lua/view"
  local t5 = completion.parse_trigger(cjk, #cjk, "codex")
  assert_true(t5 and t5.kind == "file" and t5.query == "lua/view" and t5.start_col0 == #"请看 ", "CJK space @ offset mismatch")

  local cjk_tight = "看下@README"
  local t6 = completion.parse_trigger(cjk_tight, #cjk_tight, "agy")
  assert_true(t6 and t6.kind == "file" and t6.query == "README" and t6.start_col0 == #"看下", "CJK tight @ offset mismatch")

  assert_true(completion.parse_trigger("user@example.com", 16, "agy") == nil, "email should not trigger file completion")
  assert_true(completion.parse_trigger("@@foo", 5, "agy") == nil, "double @ should not trigger")

  local t7 = completion.parse_trigger("use $repo-ch", 12, "codex")
  assert_true(t7 and t7.kind == "skill" and t7.trigger == "$" and t7.query == "repo-ch" and t7.start_col0 == 4, "codex $ trigger")

  local cjk_dollar = "使用$pdf"
  local t8 = completion.parse_trigger(cjk_dollar, #cjk_dollar, "codex")
  assert_true(t8 and t8.kind == "skill" and t8.query == "pdf" and t8.start_col0 == #"使用", "CJK tight $ offset mismatch")

  assert_true(completion.parse_trigger("echo $HOME", 10, "claude") == nil, "$ must not trigger skill in claude")
  assert_true(completion.parse_trigger("echo $HOME", 10, "agy") == nil, "$ must not trigger skill in agy")
end)

run_test("completion discovers frontmatter, skills, commands, and respects precedence", function()
  local completion = require("huddle.completion")
  local tmp = vim.fn.tempname()
  local orig_home = vim.env.HOME
  local fake_home = tmp .. "/home"
  local repo = tmp .. "/repo"
  local sub = repo .. "/sub"

  local function write_file(path, text)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
  end

  write_file(repo .. "/.git/HEAD", "ref: refs/heads/main")
  write_file(sub .. "/.agents/skills/deploy/SKILL.md", table.concat({
    "---",
    "name: deploy",
    "description: >-",
    "  Workspace deploy",
    "  procedure.",
    "argument-hint: <env>",
    "---",
    "# Deploy",
  }, "\n"))
  write_file(fake_home .. "/.gemini/config/skills/deploy/SKILL.md", "---\nname: deploy\ndescription: Global shadowed\n---\n")
  write_file(fake_home .. "/.gemini/config/skills/helper/SKILL.md", '---\nname: helper\ndescription: "Global helper"\n---\n')
  write_file(repo .. "/.claude/commands/git/commit.md", "---\ndescription: Commit staged changes\nargument-hint: [msg]\n---\n")
  write_file(repo .. "/.claude/skills/lint/SKILL.md", "---\nname: lint\ndescription: Run linter\n---\n")
  write_file(fake_home .. "/.codex/prompts/explain.md", "---\ndescription: Explain code\n---\n")

  vim.env.HOME = fake_home
  completion.invalidate_cache()

  local ok, err = pcall(function()
    local agy_cmds = completion.get_command_entries({ adapter = "agy", cwd = sub, commands = {}, skills = {} })
    local by_name = {}
    for _, e in ipairs(agy_cmds) do
      by_name[e.name] = e
    end
    assert_true(by_name.deploy and by_name.deploy.description == "Workspace deploy procedure.", "agy workspace skill should override global")
    assert_true(by_name.deploy.argument_hint == "<env>", "frontmatter argument-hint parsed")
    assert_true(by_name.helper and by_name.helper.description == "Global helper", "agy global quoted skill parsed")

    local claude_cmds = completion.get_command_entries({
      adapter = "claude",
      cwd = repo,
      commands = {
        { name = "git:commit", description = "Dynamic CLI desc", source = "cli" },
      },
      skills = {},
    })
    local c_map = {}
    for _, e in ipairs(claude_cmds) do
      c_map[e.name] = e
    end
    assert_true(c_map["git:commit"] and c_map["git:commit"].description == "Dynamic CLI desc", "dynamic claude command must take precedence")
    assert_true(c_map.lint and c_map.lint.is_skill == true, "claude local skill discovered")

    local codex_cmds = completion.get_command_entries({ adapter = "codex", cwd = repo, commands = {}, skills = {} })
    local x_map = {}
    for _, e in ipairs(codex_cmds) do
      x_map[e.name] = e
    end
    assert_true(x_map["prompts:explain"] and x_map["prompts:explain"].description == "Explain code", "codex prompt discovered")
  end)

  vim.env.HOME = orig_home
  completion.invalidate_cache()
  vim.fn.delete(tmp, "rf")
  if not ok then
    error(err, 0)
  end
end)

run_test("codex skills/list, skills/changed, structured $skill turn/start, and blink source", function()
  local blink_src = require("huddle.completion.blink")
  local completion = require("huddle.completion")

  -- Mock blink.cmp registration
  local registered = { provider = nil, ft = nil }
  local orig_blink = package.loaded["blink.cmp"]
  package.loaded["blink.cmp"] = {
    add_source_provider = function(id, cfg)
      registered.provider = { id = id, cfg = cfg }
    end,
    add_filetype_source = function(ft, id)
      registered.ft = { ft = ft, id = id }
    end,
  }
  local reg_ok = blink_src.register()
  package.loaded["blink.cmp"] = orig_blink
  assert_true(reg_ok, "blink source registration should succeed when blink.cmp is loaded")
  assert_true(registered.provider and registered.provider.id == "huddle" and registered.provider.cfg.min_keyword_length == 0, "provider config mismatch")
  assert_true(registered.ft and registered.ft.ft == "markdown" and registered.ft.id == "huddle", "filetype registration mismatch")

  -- Regular markdown buffer must stay disabled
  local md_buf = vim.api.nvim_create_buf(true, true)
  vim.bo[md_buf].filetype = "markdown"
  vim.api.nvim_set_current_buf(md_buf)
  local src = blink_src.new()
  assert_true(src:enabled() == false, "blink source must be disabled outside huddle")
  assert_true(vim.deep_equal(src:get_trigger_characters(), { "/", "@", "$" }), "unexpected trigger characters")

  -- Open codex session
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function()
    return v.session.state == "idle" and v.session.skills_loaded == true
  end, 5000, "codex skills/list loaded")

  -- Transcript area must keep source disabled
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  assert_true(src:enabled() == false, "blink source must be disabled in transcript area")

  -- Prompt area enables source and completes $skills
  v:focus_prompt(false)
  assert_true(src:enabled() == true, "blink source must be enabled in prompt area")
  local prompt_row = vim.api.nvim_win_get_cursor(0)[1]
  local skill_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { prompt_row, 8 },
    line = "run $rep",
  }, function(r)
    skill_resp = r
  end)
  assert_true(skill_resp ~= nil, "skill completion should invoke callback synchronously")
  local labels = vim.tbl_map(function(i)
    return i.label
  end, skill_resp.items)
  assert_true(vim.tbl_contains(labels, "$repo-check"), "missing $repo-check completion")
  assert_true(not vim.tbl_contains(labels, "$disabled-skill"), "disabled skill must be filtered out")
  local rc_item = nil
  for _, i in ipairs(skill_resp.items) do
    if i.label == "$repo-check" then
      rc_item = i
    end
  end
  assert_true(rc_item.textEdit.newText == "$repo-check ", "skill insert text should include trailing space")
  assert_true(rc_item.textEdit.range.start.character == 4 and rc_item.textEdit.range["end"].character == 8, "skill textEdit range mismatch")
  assert_true(rc_item.documentation and rc_item.documentation.value:find("Verify repository tests", 1, true) ~= nil, "skill doc should use interface.shortDescription")

  -- Trigger skills/changed notification and confirm refresh
  v:clear_prompt()
  v:append_prompt_text("TRIGGER_SKILLS_CHANGED")
  v:submit()
  wait_for(function()
    for _, s in ipairs(v.session.skills) do
      if s.name == "reloaded-skill" then
        return true
      end
    end
    return false
  end, 5000, "codex skills/changed reload")

  -- Submit prompt with $repo-check and verify structured UserInput { type = "skill" } is sent
  v:clear_prompt()
  v:append_prompt_text("please use $repo-check now")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and buf_text(v.buf):find("Skills=repo-check:/tmp/skills/repo-check/SKILL.md", 1, true) ~= nil
  end, 5000, "codex structured skill input sent")

  -- Stale row inside transcript area must return empty completions
  local stale_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { 1, 5 },
    line = "@READ",
  }, function(r)
    stale_resp = r
  end)
  assert_true(stale_resp ~= nil and #stale_resp.items == 0, "transcript row must return no completions")

  -- File @ completion with CJK prefix and open buffer boost
  local open_file = root .. "/README.md"
  local readme_buf = vim.fn.bufadd(open_file)
  vim.fn.bufload(readme_buf)
  vim.bo[readme_buf].buflisted = true
  completion.invalidate_cache(root)

  v:focus_prompt(false)
  prompt_row = vim.api.nvim_win_get_cursor(0)[1]
  local file_line = "请看 @READ"
  local file_resp = nil
  src:get_completions({
    bufnr = v.buf,
    cursor = { prompt_row, #file_line },
    line = file_line,
  }, function(r)
    file_resp = r
  end)
  wait_for(function()
    return file_resp ~= nil
  end, 5000, "async file completion")

  local readme_item = nil
  local lua_dir_item = nil
  for _, i in ipairs(file_resp.items) do
    if i.label == "@README.md" then
      readme_item = i
    elseif i.label == "@lua/" then
      lua_dir_item = i
    end
  end
  assert_true(readme_item ~= nil, "expected @README.md in file completions")
  assert_true(readme_item.detail == "buffer", "open buffer should be marked as buffer")
  assert_true(readme_item.sortText:sub(1, 2) == "0_", "open buffer should sort first")
  assert_true(readme_item.textEdit.range.start.character == #"请看 ", "file textEdit CJK start mismatch")
  assert_true(readme_item.textEdit.range["end"].character == #file_line, "file textEdit CJK end mismatch")
  assert_true(lua_dir_item ~= nil and lua_dir_item.detail == "dir", "expected @lua/ directory entry")

  vim.api.nvim_buf_delete(readme_buf, { force = true })
  vim.api.nvim_buf_delete(md_buf, { force = true })
  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("claude dynamic commands and skills merge without losing metadata", function()
  local completion = require("huddle.completion")
  local v = bc.open({ provider = "mock_claude", cwd = root })
  wait_for(function()
    return v.session.state == "idle" and #v.session.commands >= 2
  end, 5000, "claude initialize commands loaded")

  -- Trigger system.init containing slash_commands & skills
  v:append_prompt_text("Hello claude")
  v:submit()
  wait_for(function()
    return v.session.state == "idle" and #v.session.skills >= 1
  end, 5000, "claude system.init commands and skills loaded")

  local entries = completion.get_command_entries(v.session)
  local map = {}
  for _, e in ipairs(entries) do
    map[e.name] = e
  end
  assert_true(map.compact and map.compact.description == "Compact conversation history", "initialize description must be preserved")
  assert_true(map.compact.argument_hint == "[instructions]", "initialize argument_hint must be preserved")
  assert_true(map.review ~= nil, "missing review command")
  assert_true(map["extra-cmd"] ~= nil, "missing system.init slash command")
  assert_true(map["my-skill"] and map["my-skill"].is_skill == true, "missing system.init skill")

  local blink_src = require("huddle.completion.blink")
  local src = blink_src.new()
  v:focus_prompt(false)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local resp = nil
  src:get_completions({ bufnr = v.buf, cursor = { row, 3 }, line = "/co" }, function(r)
    resp = r
  end)
  assert_true(resp ~= nil, "claude slash completion returned nil")
  local compact_item = nil
  for _, i in ipairs(resp.items) do
    if i.label == "/compact" then
      compact_item = i
    end
  end
  assert_true(compact_item ~= nil and compact_item.textEdit.newText == "/compact ", "compact item with arg hint should append space")
  assert_true(compact_item.labelDetails and compact_item.labelDetails.detail == " [instructions]", "labelDetails should include argument hint")
  for _, i in ipairs(resp.items) do
    assert_true(i.kind ~= 2 and i.kind ~= 3, "blink.cmp adds brackets after functions: " .. i.label)
  end

  vim.api.nvim_buf_delete(v.buf, { force = true })
end)

run_test("builtin CLI commands are completed and /model /effort open the option picker", function()
  local completion = require("huddle.completion")

  -- Completion includes built-in commands for agy, claude, codex without overriding dynamic ones
  for _, adapter in ipairs({ "agy", "claude", "codex" }) do
    local entries = completion.get_command_entries({
      adapter = adapter,
      cwd = root,
      commands = { { name = "model", description = "Dynamic model cmd", source = "cli" } },
      skills = {},
    })
    local by_name = {}
    for _, e in ipairs(entries) do
      assert_true(by_name[e.name] == nil, adapter .. " duplicate command entry: " .. tostring(e.name))
      by_name[e.name] = e
    end
    assert_true(by_name.model and by_name.model.description == "Dynamic model cmd", adapter .. " dynamic /model should override builtin")
    assert_true(by_name.effort ~= nil and by_name.effort.scope == "builtin", adapter .. " should include builtin /effort")
    assert_true(by_name.mode ~= nil and by_name.mode.scope == "builtin", adapter .. " should include builtin /mode")
    assert_true(by_name.help ~= nil and by_name.help.scope == "builtin", adapter .. " should include builtin /help")
  end

  local orig_select = vim.ui.select
  local orig_stdpath = vim.fn.stdpath
  local state_mod = require("huddle.state")
  local tmp_state = vim.fn.tempname()
  vim.fn.mkdir(tmp_state, "p")
  vim.fn.stdpath = function(what)
    if what == "state" then
      return tmp_state
    end
    return orig_stdpath(what)
  end
  state_mod._reset_cache()

  local views = {}
  local ok_run, err_run = pcall(function()
    -- On agy (no separate effort option), both /model and /effort open the Model list directly
    local v_agy = bc.open({ provider = "mock_agy", cwd = root })
    views[#views + 1] = v_agy
    wait_for(function()
      return v_agy.session.state == "idle"
    end, 5000, "mock_agy ready for slash commands")
    v_agy.session.models = {
      currentModelId = "gemini-4-neon-high",
      availableModels = {
        { modelId = "gemini-4-neon-high", name = "Gemini Neon (High)" },
        { modelId = "gemini-helium-medium", name = "Gemini Helium (Medium)" },
      },
    }

    local calls = {}
    vim.ui.select = function(items, opts, on_choice)
      calls[#calls + 1] = { prompt = opts.prompt, items = items }
      on_choice(nil)
    end

    local block_count_before = #v_agy.session.blocks
    v_agy:clear_prompt()
    v_agy:append_prompt_text("/model")
    v_agy:submit()
    assert_true(#calls == 1, "expected /model to open vim.ui.select once, got " .. tostring(#calls))
    assert_true(calls[1].prompt:find("^Model ") ~= nil, "expected Model picker, got: " .. tostring(calls[1].prompt))
    assert_true(#calls[1].items == 2, "expected 2 model choices")
    assert_true(v_agy:get_prompt_text() == "", "/model should clear prompt")
    assert_true(#v_agy.session.blocks == block_count_before, "/model must not send a prompt block")

    v_agy:append_prompt_text("/effort")
    v_agy:submit()
    assert_true(#calls == 2, "expected /effort on agy to open vim.ui.select")
    assert_true(calls[2].prompt:find("^Thinking Level ") ~= nil or calls[2].prompt:find("^Effort ") ~= nil, "expected Thinking Level / Effort picker on agy ACP, got: " .. tostring(calls[2].prompt))
    assert_true(#v_agy.session.blocks == block_count_before, "/effort must not send a prompt block")

    -- On agy, /model <exact-value> applies directly without opening picker
    local applied_model = nil
    local orig_apply_model = v_agy.session.apply_model
    local orig_apply_opt = v_agy.session.apply_config_option
    v_agy.session.apply_model = function(_, model_id)
      applied_model = model_id
    end
    v_agy.session.apply_config_option = function(_, cid, val)
      if cid == "model" then
        applied_model = val
      end
    end
    v_agy:append_prompt_text("/model gemini-helium-medium")
    v_agy:submit()
    v_agy.session.apply_model = orig_apply_model
    v_agy.session.apply_config_option = orig_apply_opt
    assert_true(#calls == 2, "/model <exact-value> should apply directly without picker")
    assert_true(applied_model == "gemini-helium-medium", "expected direct apply of gemini-helium-medium, got " .. tostring(applied_model))

    -- On claude (has separate thought_level option), /effort opens Effort list directly
    local v_claude = bc.open({ provider = "mock_claude", cwd = root })
    views[#views + 1] = v_claude
    wait_for(function()
      return v_claude.session.state == "idle"
    end, 5000, "mock_claude ready for slash commands")
    v_claude:append_prompt_text("/effort")
    v_claude:submit()
    assert_true(#calls == 3, "expected /effort on claude to open vim.ui.select")
    assert_true(calls[3].prompt:find("^Effort ") ~= nil, "expected Effort picker on claude, got: " .. tostring(calls[3].prompt))
  end)

  vim.ui.select = orig_select
  vim.fn.stdpath = orig_stdpath
  state_mod._reset_cache()
  for _, v in ipairs(views) do
    if v and vim.api.nvim_buf_is_valid(v.buf) then
      vim.api.nvim_buf_delete(v.buf, { force = true })
    end
  end
  vim.fn.delete(tmp_state, "rf")
  if not ok_run then
    error(err_run, 0)
  end
end)

local function finder_test(name, test)
  run_test("file completion " .. name, function()
    local completion = require("huddle.completion")
    local config = require("huddle.config").options
    local finder, system, options = completion.file_finder_name, vim.system, config.completion
    local cwd = vim.fn.tempname()
    vim.fn.mkdir(cwd, "p")
    local jobs = {}
    config.completion = { max_files = 2, include_hidden = false }
    completion.file_finder_name = function() return "fd" end
    vim.system = function(cmd, opts, finish)
      local job = { cmd = cmd, cwd = opts.cwd, finish = finish }
      function job:kill(signal) self.signal = signal end
      table.insert(jobs, job)
      return job
    end
    local ok, err = xpcall(function() test(completion, cwd, jobs) end, debug.traceback)
    completion.file_finder_name, vim.system, config.completion = finder, system, options
    vim.fn.delete(cwd, "rf")
    if not ok then error(err, 0) end
  end)
end

for _, mode in ipairs({ "missing", "spawn error", "nonzero exit" }) do
  finder_test("scans locally and caches results on " .. mode, function(completion, cwd, jobs)
    vim.fn.writefile({}, cwd .. "/visible.lua")
    vim.fn.writefile({}, cwd .. "/.hidden")
    if mode == "missing" then
      completion.file_finder_name = function() return "lua" end
    elseif mode == "spawn error" then
      vim.system = function() error("spawn failed") end
    end
    local results = {}
    local function collect(entries, truncated)
      table.insert(results, { entries = entries, truncated = truncated })
    end
    completion.list_files_async(cwd, "", collect)
    if mode == "nonzero exit" then
      jobs[1].finish({ code = 2, stdout = "partial.lua\n" })
      wait_for(function() return #results == 1 end, 1000, "fallback after exit")
    end
    assert(#results == 1 and not results[1].truncated)
    assert(#results[1].entries == 1 and results[1].entries[1].path == "visible.lua")
    vim.fn.writefile({}, cwd .. "/later.lua")
    completion.list_files_async(cwd, "vis", collect)
    assert(#results == 2 and #results[2].entries == 1 and results[2].entries[1].path == "visible.lua")
  end)
end

finder_test("keeps truncated listings separate from filtered results and other directories", function(completion, cwd, jobs)
  local results = {}
  local function collect(entries, truncated)
    table.insert(results, { entries = entries, truncated = truncated })
  end
  local function finish(i, output)
    jobs[i].finish({ code = 0, stdout = output })
    wait_for(function() return #results == i end, 1000, "finder result " .. i)
  end
  completion.list_files_async(cwd, "", collect)
  finish(1, "a\nb\nc\n")
  assert(results[1].truncated and #results[1].entries == 2)
  completion.list_files_async(cwd, "c", collect)
  assert(vim.tbl_contains(jobs[2].cmd, "--full-path") and jobs[2].cmd[#jobs[2].cmd]:sub(-1) == "c")
  finish(2, "c\n")
  assert(not results[2].truncated and results[2].entries[1].path == "c")
  local other = cwd .. "/other"
  vim.fn.mkdir(other)
  completion.list_files_async(other, "", collect)
  assert(jobs[3].cwd == other)
  finish(3, "d\n")
  completion.list_files_async(cwd, "", collect)
  completion.list_files_async(other, "", collect)
  assert(#jobs == 3 and #results == 5)
  assert(results[4].truncated and results[4].entries[1].path == "a")
  assert(not results[5].truncated and results[5].entries[1].path == "d")
end)

finder_test("ignores cancellation before exit and after scheduling without caching stale files", function(completion, cwd, jobs)
  local paths = {}
  local function list()
    return completion.list_files_async(cwd, "", function(entries)
      table.insert(paths, entries[1].path)
    end)
  end
  local cancel_first = list()
  cancel_first()
  local cancel_second = list()
  jobs[2].finish({ code = 0, stdout = "queued\n" })
  cancel_second()
  assert(jobs[1].signal == 15 and jobs[2].signal == 15)
  list()
  jobs[3].finish({ code = 0, stdout = "fresh\n" })
  jobs[1].finish({ code = 0, stdout = "late\n" })
  local drained = false
  vim.schedule(function() drained = true end)
  wait_for(function() return drained end, 1000, "queued completion callbacks")
  list()
  assert(#jobs == 3 and vim.deep_equal(paths, { "fresh", "fresh" }))
end)

---The paths that a finder lists, when it prints `output` if it is a process.
local function paths_of(completion, cwd, query, jobs, output)
  local result
  local count = #jobs
  completion.list_files_async(cwd, query, function(entries, truncated)
    result = { paths = vim.tbl_map(function(e) return e.path end, entries), truncated = truncated }
  end)
  if #jobs > count then
    jobs[#jobs].finish({ code = 0, stdout = output })
  end
  wait_for(function() return result end, 5000, "file list")
  return result.paths, result.truncated
end

for _, finder in ipairs({ "rg", "git", "lua" }) do
  finder_test("finds files beyond the limit with " .. finder, function(completion, cwd, jobs)
    completion.file_finder_name = function() return finder end
    vim.fn.mkdir(cwd .. "/.git")
    vim.fn.mkdir(cwd .. "/sub")
    local names = { "a1", "a2", "a3", "sub/Target[1].lua", "sub/other" }
    for _, name in ipairs(names) do vim.fn.writefile({}, cwd .. "/" .. name) end
    local delimiter = finder == "git" and "\0" or "\n"
    local output = table.concat(names, delimiter) .. delimiter

    local all, truncated = paths_of(completion, cwd, "", jobs, output)
    assert(#all == 2 and truncated, vim.inspect(all))
    -- As fd does: the text is no pattern, and only an upper case letter makes the case count.
    for query, want in pairs({
      ["target["] = { "sub/Target[1].lua" },
      ["Target"] = { "sub/Target[1].lua" },
      ["TARGET"] = {},
      ["sub/o"] = { "sub/other" },
      ["nothing"] = {},
    }) do
      local found, more = paths_of(completion, cwd, query, jobs, output)
      assert(vim.deep_equal(found, want) and not more, finder .. " " .. query .. ": " .. vim.inspect(found))
    end
    local many, more = paths_of(completion, cwd, "a", jobs, output)
    assert(#many == 2 and more, "more matches than the limit")
    local count = #jobs
    all, truncated = paths_of(completion, cwd, "", jobs, output)
    assert(#all == 2 and truncated and #jobs == count, "the whole list stays cached")
  end)
end

finder_test("adds the directories of files from rg once, and counts them", function(completion, cwd, jobs)
  completion.file_finder_name = function() return "rg" end
  local config = require("huddle.config").options
  config.completion = { max_files = 4, include_hidden = true }
  local output = "./a/b/one.lua\r\na/b/two.lua\n"
  local paths, truncated = paths_of(completion, cwd, "", jobs, output)
  assert(vim.deep_equal(paths, { "a/b/", "a/", "a/b/one.lua", "a/b/two.lua" }) and not truncated, vim.inspect(paths))
  assert(vim.deep_equal(jobs[1].cmd, { "rg", "--files", "--color", "never", "--hidden", "--glob", "!.git" }), vim.inspect(jobs[1].cmd))
  completion.invalidate_cache(cwd)
  config.completion.max_files = 3
  paths, truncated = paths_of(completion, cwd, "", jobs, output)
  assert(#paths == 3 and truncated, vim.inspect(paths))
  completion.invalidate_cache(cwd)
  config.completion.max_files = 1
  paths, truncated = paths_of(completion, cwd, "", jobs, output)
  assert(vim.deep_equal(paths, { "a/b/" }) and truncated, vim.inspect(paths))
  completion.file_finder_name = function() return "fd" end
  completion.invalidate_cache(cwd)
  paths_of(completion, cwd, "", jobs, "a\n")
  local cmd = table.concat(jobs[#jobs].cmd, " ")
  assert(cmd:find("--hidden --exclude .git", 1, true), cmd)
end)

finder_test("walks directories without the ignored ones, and counts directories", function(completion, cwd)
  completion.file_finder_name = function() return "lua" end
  local config = require("huddle.config").options
  for _, dir in ipairs({ ".git", ".hidden", "node_modules", "skipped", "src" }) do
    vim.fn.mkdir(cwd .. "/" .. dir)
    vim.fn.writefile({}, cwd .. "/" .. dir .. "/f")
  end
  local function list(opts)
    config.completion = opts
    completion.invalidate_cache(cwd)
    local paths, truncated = paths_of(completion, cwd, "", {})
    table.sort(paths)
    return paths, truncated
  end
  local paths = list({ max_files = 50 })
  assert(vim.deep_equal(paths, { "skipped/", "skipped/f", "src/", "src/f" }), vim.inspect(paths))
  paths = list({ max_files = 50, include_hidden = true, ignore_dirs = { "skipped" } })
  assert(vim.deep_equal(paths, { ".hidden/", ".hidden/f", "node_modules/", "node_modules/f", "src/", "src/f" }), vim.inspect(paths))
  local truncated
  paths, truncated = list({ max_files = 1, ignore_dirs = { "skipped", "node_modules" } })
  assert(vim.deep_equal(paths, { "src/" }) and truncated, vim.inspect(paths))
end)

run_test("file completion prefers fd, then rg, then git", function()
  local completion = require("huddle.completion")
  local found = {}
  t.with_stubs(vim.fn, { executable = function(name) return found[name] and 1 or 0 end }, function()
    for _, name in ipairs({ "lua", "git", "rg", "fdfind", "fd" }) do
      found[name] = true
      assert_true(completion.file_finder_name() == name, name .. " is better than the ones before")
    end
  end)
end)

finder_test("forgets only the directory that is given", function(completion, cwd, jobs)
  local other = vim.fn.tempname()
  local function add(dir, name)
    vim.fn.mkdir(dir .. "/.claude/skills/" .. name, "p")
    vim.fn.writefile({ "---", "name: " .. name, "---" }, dir .. "/.claude/skills/" .. name .. "/SKILL.md")
    vim.fn.mkdir(dir .. "/.claude/commands", "p")
    vim.fn.writefile({ "x" }, dir .. "/.claude/commands/" .. name .. ".md")
  end
  local function has(dir, name)
    local function named(list) return vim.iter(list):any(function(e) return e.name == name end) end
    local skill, command = named(completion.discover_local_skills("claude", dir)), named(completion.discover_local_commands("claude", dir))
    assert(skill == command, name .. ": skills and commands differ")
    return skill
  end
  for _, dir in ipairs({ cwd, other }) do
    add(dir, "huddle-test-first")
    assert(has(dir, "huddle-test-first"))
    paths_of(completion, dir, "", jobs, "a\n")
    add(dir, "huddle-test-second")
    assert(not has(dir, "huddle-test-second"), "cached")
  end
  completion.invalidate_cache(cwd .. "/")
  assert(has(cwd, "huddle-test-second") and not has(other, "huddle-test-second"))
  paths_of(completion, other, "", jobs, "b\n")
  assert(#jobs == 2, "the files of the other directory stay cached")
  paths_of(completion, cwd, "", jobs, "b\n")
  assert(#jobs == 3, "the files of this one are listed again")
  vim.fn.delete(other, "rf")
end)

run_test("frontmatter with CRLF ends at its second line of dashes", function()
  local path = vim.fn.tempname()
  local function parse(text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
    return require("huddle.completion").parse_frontmatter(path)
  end
  local meta = parse("---\r\nname: a\r\ndescription: >\r\n  one\r\n  two\r\n---\r\nname: body\r\nargument-hint: body\r\n")
  assert_true(vim.deep_equal(meta, { name = "a", description = "one two" }), vim.inspect(meta))
  assert_true(vim.deep_equal(parse("name: no dashes\n"), {}) and vim.deep_equal(parse(""), {}), "no frontmatter")
  os.remove(path)
  assert_true(vim.deep_equal(require("huddle.completion").parse_frontmatter(path), {}), "no file")
end)

run_test("blink source answers once with nothing when it is disabled or outside a chat", function()
  local blink = require("huddle.completion.blink")
  local options = require("huddle.config").options
  local source = blink.new()
  local v = bc.open({ provider = "mock_codex", cwd = root })
  wait_for(function() return v.session:is_started() end, 5000, "ready")
  v:focus_prompt(false)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local function items(ctx)
    local calls, count = 0, nil
    source:get_completions(ctx, function(r)
      calls, count = calls + 1, #r.items
      assert_true(not r.is_incomplete_forward and not r.is_incomplete_backward, "complete")
    end)
    assert_true(calls == 1, "called " .. calls .. " times")
    return count
  end
  local prompt = { bufnr = v.buf, cursor = { row, 1 }, line = "/" }
  local ok, err = pcall(function()
    assert_true(items(prompt) > 0 and source:enabled(), "in the prompt")
    for _, off in ipairs({ { completion = { enabled = false } }, { completion = false } }) do
      t.with_stubs(options, off, function()
        assert_true(not source:enabled() and items(prompt) == 0, "disabled")
      end)
    end
    assert_true(items({ bufnr = v.buf, cursor = { 1, 1 }, line = "/" }) == 0, "in the transcript")
    local other = vim.api.nvim_create_buf(false, true)
    assert_true(items({ bufnr = other, cursor = { 1, 1 }, line = "/" }) == 0, "in another buffer")
    vim.api.nvim_buf_delete(other, { force = true })
  end)
  vim.api.nvim_buf_delete(v.buf, { force = true })
  assert_true(ok, tostring(err))
end)

run_test("blink source is registered when blink.cmp is loaded later, and not if it refuses", function()
  local blink = require("huddle.completion.blink")
  local options = require("huddle.config").options
  local calls = 0
  local plugin = { add_source_provider = function() calls = calls + 1 end }
  t.with_stubs(package.loaded, { ["blink.cmp"] = false }, function()
    assert_true(not blink.register(), "not loaded")
    package.loaded["blink.cmp"] = plugin
    vim.api.nvim_exec_autocmds("User", { pattern = "LazyLoad", data = "another.nvim" })
    assert_true(calls == 0, "another plugin")
    vim.api.nvim_exec_autocmds("User", { pattern = "LazyLoad", data = "blink.cmp" })
    assert_true(calls == 1, "registered on load")
    for _, off in ipairs({ { enabled = false }, { blink = false } }) do
      t.with_stubs(options, { completion = off }, function()
        assert_true(not blink.register() and calls == 1, "disabled")
      end)
    end
    plugin.add_source_provider = function() error("refused") end
    assert_true(blink.register() == false, "refused")
  end)
end)

finder_test("ends the walk of a large directory that has no match", function(completion, cwd)
  completion.file_finder_name = function() return "lua" end
  for i = 1, 45 do vim.fn.writefile({}, cwd .. "/f" .. i) end
  paths_of(completion, cwd, "", {})
  local paths, truncated = paths_of(completion, cwd, "nothing", {})
  assert(#paths == 0 and truncated, "the list is incomplete")
end)

-- Use real finders here: a stub cannot tell whether the query also matches the absolute cwd.
for _, finder in ipairs({ "fd", "rg", "git", "lua" }) do
  run_test("file completion searches relative paths after truncation with " .. finder, function()
    local bin = finder == "fd" and vim.fn.executable("fd") == 0 and "fdfind" or finder
    if bin ~= "lua" and vim.fn.executable(bin) == 0 then return t.skip(bin .. " unavailable") end
    if finder == "fd" then
      local help = vim.system({ bin, "--help" }):wait()
      assert(help.code == 0, help.stderr)
      if not help.stdout:find("--max-results", 1, true) then return t.skip(bin .. " lacks --max-results") end
    end
    local completion = require("huddle.completion")
    local parent = vim.fn.tempname()
    local cwd = parent .. "/Needle[1].Repo+($)"
    vim.fn.mkdir(cwd .. "/sub", "p")
    -- Ignore personal finder settings and do not inherit a caller's GIT_DIR.
    local system = vim.system
    local function isolated(cmd, opts, cb)
      if cmd[1] == bin then
        opts = vim.tbl_extend("force", opts, {
          clear_env = true,
          env = {
            PATH = vim.env.PATH, HOME = parent, XDG_CONFIG_HOME = parent,
            GIT_CONFIG_NOSYSTEM = "1", SystemRoot = vim.env.SystemRoot,
          },
        })
      end
      return system(cmd, opts, cb)
    end
    local ok, err = pcall(t.with_stubs, vim, { system = isolated }, function()
      if finder == "git" then
        local init = vim.system({ "git", "init", "-q" }, { cwd = cwd }):wait()
        assert(init.code == 0, init.stderr)
      end
      for _, name in ipairs({ "a", "b", "c", "d", "sub/Needle[1].lua", "sub/中文.txt", ".secret" }) do
        vim.fn.writefile({}, cwd .. "/" .. name)
      end
      local quoted = finder == "git" and vim.fn.has("win32") == 0
      if quoted then vim.fn.writefile({}, cwd .. '/say"hello.txt') end
      -- A failed external command must not pass these assertions via the Lua fallback.
      local options = { max_files = 2, ignore_dirs = finder ~= "lua" and { "sub" } or nil }
      t.with_stubs(require("huddle.config").options, { completion = options }, function()
        t.with_stubs(completion, { file_finder_name = function() return bin end }, function()
          local function expect(query, want)
            local paths, more = paths_of(completion, cwd, query, {})
            assert(not more and vim.deep_equal(paths, want), query .. ": " .. vim.inspect(paths))
          end
          local all, truncated = paths_of(completion, cwd, "", {})
          assert(#all == 2 and truncated)
          expect("needle[1]", { "sub/Needle[1].lua" })
          expect("NEEDLE", {})
          expect("sub/Needle[", { "sub/Needle[1].lua" })
          local sub, more = paths_of(completion, cwd, "sub/", {})
          assert(#sub == 2 and more, "sub/ itself counts alongside its two files")
          expect("中文", { "sub/中文.txt" })
          expect("secret", {})
          if quoted then expect('say"hello', { 'say"hello.txt' }) end
          completion.invalidate_cache(cwd)
          expect("needle[1]", { "sub/Needle[1].lua" })
          options.include_hidden = true
          completion.invalidate_cache(cwd)
          expect("secret", { ".secret" })
        end)
      end)
    end)
    completion.invalidate_cache(cwd)
    vim.fn.delete(parent, "rf")
    assert_true(ok, tostring(err))
  end)
end

finder_test("cancels the second fd process of a pasted query and keeps the base cache", function(completion, cwd, jobs)
  local calls = 0
  local cancel = completion.list_files_async(cwd, "target", function() calls = calls + 1 end)
  jobs[1].finish({ code = 0, stdout = "a\nb\nc\n" })
  wait_for(function() return #jobs == 2 end, 1000, "filtered fd search")
  jobs[2].finish({ code = 0, stdout = "target\n" })
  cancel()
  assert(jobs[2].signal == 15)
  local drained
  vim.schedule(function() drained = true end)
  wait_for(function() return drained end, 1000, "cancelled callback")
  local paths, more = paths_of(completion, cwd, "", jobs)
  assert(#jobs == 2 and calls == 0 and more and vim.deep_equal(paths, { "a", "b" }))
end)

finder_test("asks blink to refresh when backspacing a narrowed query", function(completion, cwd, jobs)
  completion.file_finder_name = function() return "rg" end
  local result
  completion.get_completions({ cwd = cwd }, "@target", 0, 7, function(response) result = response end)
  jobs[1].finish({ code = 0, stdout = "a\nb\nc\ntarget.lua\n" })
  wait_for(function() return result end, 1000, "filtered completion")
  assert(#jobs == 1 and #result.items == 1 and result.items[1].label == "@target.lua")
  assert(not result.is_incomplete_forward and result.is_incomplete_backward)
end)

finder_test("falls back locally when a filtered finder fails", function(completion, cwd, jobs)
  vim.fn.writefile({}, cwd .. "/Target.lua")
  paths_of(completion, cwd, "", jobs, "a\nb\nc\n")
  local found
  completion.list_files_async(cwd, "target", function(entries) found = entries end)
  jobs[2].finish({ code = 2, stdout = "partial.lua\n" })
  wait_for(function() return found end, 1000, "filtered fallback")
  assert(#found == 1 and found[1].path == "Target.lua")
  local paths, more = paths_of(completion, cwd, "", jobs)
  assert(more and vim.deep_equal(paths, { "a", "b" }))
end)

finder_test("a late base listing cannot replace a newer cache entry or undo invalidation", function(completion, cwd, jobs)
  local received = {}
  local function list()
    completion.list_files_async(cwd, "", function(entries) received[#received + 1] = entries[1].path end)
  end
  local function finish(i, value)
    jobs[i].finish({ code = 0, stdout = value .. "\n" })
    local done = false
    vim.schedule(function() done = true end)
    wait_for(function() return done end, 1000, "file listing")
  end
  list()
  list()
  finish(2, "new")
  finish(1, "old")
  list()
  assert(#jobs == 2 and vim.deep_equal(received, { "new", "old", "new" }), vim.inspect(received))
  for _, scope in ipairs({ cwd, false }) do
    completion.invalidate_cache(cwd)
    list()
    local n = #jobs
    completion.invalidate_cache(scope or nil)
    finish(n, "obsolete")
    list()
    assert(#jobs == n + 1, "an invalidated request repopulated the cache")
    finish(n + 1, "fresh")
  end
end)

finder_test("fd ignores regular files ending like a directory before applying the result limit", function(completion, cwd, jobs)
  local calls, result, more = 0
  completion.list_files_async(cwd, "foo/", function(entries, truncated)
    calls, result, more = calls + 1, entries, truncated
  end)
  jobs[1].finish({ code = 0, stdout = "a\nb\nc\n" })
  wait_for(function() return #jobs == 2 end, 1000, "fd directory query")
  jobs[2].finish({ code = 0, stdout = "afoo\nbfoo\ncfoo\n" })
  wait_for(function() return #jobs == 3 or result end, 1000, "directory candidates")
  assert(#jobs == 3 and not result, "the first three matches are all files")
  local function limit(cmd)
    local index = vim.fn.index(cmd, "--max-results")
    assert(index >= 0)
    return tonumber(cmd[index + 2])
  end
  assert(limit(jobs[3].cmd) > limit(jobs[2].cmd), "retry must see more candidates")
  jobs[3].finish({ code = 0, stdout = "afoo\nbfoo\ncfoo\nsub/foo/\nsub/foo/bar\n" })
  wait_for(function() return result end, 1000, "directory results")
  assert(calls == 1 and not more and #result == 2 and result[1].path == "sub/foo/" and result[2].path == "sub/foo/bar")
end)

finder_test("cancellation also stops a widened fd search and suppresses its late result", function(completion, cwd, jobs)
  paths_of(completion, cwd, "", jobs, "a\nb\nc\n")
  local calls = 0
  local cancel = completion.list_files_async(cwd, "foo/", function() calls = calls + 1 end)
  jobs[2].finish({ code = 0, stdout = "afoo\nbfoo\ncfoo\n" })
  wait_for(function() return #jobs == 3 end, 1000, "wider fd search")
  cancel()
  assert(jobs[3].signal == 15 and not jobs[2].signal)
  jobs[3].finish({ code = 0, stdout = "foo/\n" })
  local done = false
  vim.schedule(function() done = true end)
  wait_for(function() return done end, 1000, "late callback")
  assert(calls == 0 and #jobs == 3)
end)
