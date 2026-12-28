---Bundled agent skills (`skills/huddle-workflow`, `skills/huddle-role`) and `:Huddle skill` injection.
local t = require("helpers")
local bc = require("huddle")
local completion = require("huddle.completion")
local config = require("huddle.config")
local skills = require("huddle.skills")

local assert_true = t.assert_true
local run_test = t.run_test
local with_stubs = t.with_stubs

---@param fn fun(home: string, proj: string)
local function with_temp_dirs(fn)
  local tmp = vim.fn.tempname()
  local home = tmp .. "/home"
  local proj = tmp .. "/proj"
  vim.fn.mkdir(home, "p")
  vim.fn.mkdir(proj, "p")
  local orig_home = vim.env.HOME
  vim.env.HOME = home
  completion.invalidate_cache()

  local ok, err = pcall(fn, home, proj)

  vim.env.HOME = orig_home
  completion.invalidate_cache()
  vim.fn.delete(tmp, "rf")
  if not ok then
    error(err, 0)
  end
end

run_test("skills: bundled huddle-workflow skill exists with valid frontmatter and workflow guidance", function()
  local dir = skills.bundled_dir()
  assert_true(dir ~= "" and vim.fn.isdirectory(dir) == 1, "bundled skills dir should exist: " .. tostring(dir))

  local list = skills.list()
  local found = nil
  for _, item in ipairs(list) do
    if item.name == "huddle-workflow" then
      found = item
    end
  end
  assert_true(found ~= nil, "huddle-workflow skill must be discovered")
  assert_true(vim.fn.filereadable(found.path) == 1, "SKILL.md must be readable")
  assert_true(type(found.description) == "string" and found.description ~= "", "description frontmatter missing")
  assert_true(type(found.argument_hint) == "string" and found.argument_hint ~= "", "argument-hint frontmatter missing")

  local body = table.concat(vim.fn.readfile(found.path), "\n")
  for _, token in ipairs({ "workflows", "verdicts", "when", "after", "result", "fresh", "fork", "tolerant", "summary", "huddle.checks", "opts = function(_, opts)", "restart Neovim", ":checkhealth huddle", 'fork = "reader"', 'after = { "reader", "api", "perf" }' }) do
    assert_true(body:find(token, 1, true) ~= nil, "SKILL.md missing workflow detail: " .. token)
  end
end)

run_test("skills: bundled huddle-role skill exists with valid frontmatter and role guidance", function()
  local list = skills.list()
  local found = nil
  for _, item in ipairs(list) do
    if item.name == "huddle-role" then
      found = item
    end
  end
  assert_true(found ~= nil, "huddle-role skill must be discovered")
  assert_true(vim.fn.filereadable(found.path) == 1, "SKILL.md must be readable")
  assert_true(type(found.description) == "string" and found.description ~= "", "description frontmatter missing")
  assert_true(type(found.argument_hint) == "string" and found.argument_hint ~= "", "argument-hint frontmatter missing")

  local body = table.concat(vim.fn.readfile(found.path), "\n")
  for _, token in ipairs({ "roles", "permission", "read-only", "edit", "instructions", "provider", "providers", "auto_allow_reads", "roles.get", "roles.apply", 'require("huddle.config").options.providers', 'permission_mode = "manual"', "workspace-write", "opts = function(_, opts)", "restart Neovim", ":checkhealth huddle", "/add" }) do
    assert_true(body:find(token, 1, true) ~= nil, "SKILL.md missing role detail: " .. token)
  end
end)

run_test("skills: targets deduplicate agy/codex, resolve provider aliases, and validate inputs", function()
  with_temp_dirs(function(home, proj)
    local saved_providers = config.options.providers
    config.options.providers = {
      agy = { adapter = "agy" },
      claude = { adapter = "claude" },
      codex_ro = { adapter = "codex", initial_mode = "read-only" },
    }
    local ok, err = pcall(function()
      local targets, terr = skills.targets({ scope = "user", home = home })
      assert_true(targets ~= nil and terr == nil, tostring(terr))
      assert_true(#targets == 2, "expected 2 deduplicated targets, got " .. vim.inspect(targets))
      assert_true(targets[1].dir == home .. "/.agents/skills" and vim.deep_equal(targets[1].adapters, { "agy", "codex" }), vim.inspect(targets[1]))
      assert_true(targets[2].dir == home .. "/.claude/skills" and vim.deep_equal(targets[2].adapters, { "claude" }), vim.inspect(targets[2]))

      local alias_targets, aerr = skills.targets({ scope = "project", cwd = proj, adapters = { "codex_ro" } })
      assert_true(alias_targets ~= nil and aerr == nil, tostring(aerr))
      assert_true(#alias_targets == 1 and alias_targets[1].dir == proj .. "/.agents/skills", vim.inspect(alias_targets))
      -- Shared directory reports all adapters affected by it.
      assert_true(vim.deep_equal(alias_targets[1].adapters, { "agy", "codex" }), vim.inspect(alias_targets[1]))

      local bad_target, bad_err = skills.targets({ adapters = { "nonexistent" }, home = home })
      assert_true(bad_target == nil and bad_err and bad_err:find("unknown agent target", 1, true) ~= nil, tostring(bad_err))

      local bad_scope, scope_err = skills.targets({ scope = "global", home = home })
      assert_true(bad_scope == nil and scope_err and scope_err:find("unknown skill scope", 1, true) ~= nil, tostring(scope_err))

      local no_home, home_err = skills.targets({ scope = "user", home = "" })
      assert_true(no_home == nil and home_err and home_err:find("HOME is not set", 1, true) ~= nil, tostring(home_err))
    end)
    config.options.providers = saved_providers
    assert_true(ok, tostring(err))
  end)
end)

run_test("skills: install, status, completion discovery, conflict protection, and uninstall", function()
  with_temp_dirs(function(home, proj)
    local opts = { scope = "user", home = home, adapters = { "agy", "claude", "codex" } }
    local bundled = vim.tbl_map(function(item) return item.name end, skills.list())
    assert_true(vim.deep_equal(bundled, { "huddle-role", "huddle-workflow" }), vim.inspect(bundled))
    local expected_count = #bundled * 2
    local function all_status(results, status)
      return vim.iter(results):all(function(item) return item.status == status end)
    end

    -- Initially missing
    local st0 = assert(skills.status(opts))
    assert_true(#st0 == expected_count and all_status(st0, "missing"), vim.inspect(st0))

    -- Install creates symlinks for both .agents/skills and .claude/skills for all bundled skills
    local res1, err1 = skills.install(opts)
    assert_true(res1 ~= nil and err1 == nil, tostring(err1))
    assert_true(#res1 == expected_count and all_status(res1, "installed"), vim.inspect(res1))
    for _, name in ipairs(bundled) do
      assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/" .. name).type == "link", "expected symlink in ~/.agents/skills/" .. name)
      assert_true(vim.uv.fs_lstat(home .. "/.claude/skills/" .. name).type == "link", "expected symlink in ~/.claude/skills/" .. name)
    end

    -- Immediately discoverable by completion for agy, claude, and codex
    for _, adapter in ipairs({ "agy", "claude", "codex" }) do
      local discovered = completion.discover_local_skills(adapter, proj)
      local names = vim.tbl_map(function(e) return e.name end, discovered)
      for _, name in ipairs(bundled) do
        assert_true(vim.tbl_contains(names, name), adapter .. " did not discover " .. name .. ": " .. vim.inspect(names))
      end
    end

    -- Re-installing is idempotent
    local res2 = assert(skills.install(opts))
    assert_true(#res2 == expected_count and all_status(res2, "already_installed"), vim.inspect(res2))

    -- Status reports installed
    local st1 = assert(skills.status(opts))
    assert_true(#st1 == expected_count and all_status(st1, "installed"), vim.inspect(st1))

    -- Filtering to a single bundled skill works
    local role_only = assert(skills.status({ scope = "user", home = home, adapters = { "claude" }, skill = "huddle-role" }))
    assert_true(#role_only == 1 and role_only[1].skill == "huddle-role" and role_only[1].status == "installed", vim.inspect(role_only))

    -- Broken link to a moved huddle skills dir is detected by status and auto-repaired on install
    local claude_dst = home .. "/.claude/skills/huddle-workflow"
    vim.uv.fs_unlink(claude_dst)
    local old_dir = home .. "/old-huddle/skills"
    vim.fn.mkdir(old_dir .. "/huddle-workflow", "p")
    vim.fn.writefile({ "old" }, old_dir .. "/huddle-workflow/SKILL.md")
    local res_old = assert(skills.install({ scope = "user", home = home, adapters = { "claude" }, skill_dir = old_dir }))
    assert_true(res_old[1].status == "installed", vim.inspect(res_old))
    vim.fn.delete(home .. "/old-huddle", "rf")
    local st_broken = assert(skills.status({ scope = "user", home = home, adapters = { "claude" }, skill = "huddle-workflow" }))
    assert_true(st_broken[1].status == "broken", vim.inspect(st_broken))
    local res_fix = assert(skills.install({ scope = "user", home = home, adapters = { "claude" }, skill = "huddle-workflow" }))
    assert_true(res_fix[1].status == "updated", vim.inspect(res_fix))

    -- Unrelated symlink is protected unless force = true
    local other_dir = home .. "/custom-skill"
    vim.fn.mkdir(other_dir, "p")
    vim.uv.fs_unlink(claude_dst)
    assert(vim.uv.fs_symlink(other_dir, claude_dst, { dir = true }))
    local res_conflict = assert(skills.install({ scope = "user", home = home, adapters = { "claude" }, skill = "huddle-workflow" }))
    assert_true(res_conflict[1].status == "conflict", vim.inspect(res_conflict))
    assert_true(vim.uv.fs_readlink(claude_dst) == other_dir, "conflict must not overwrite unrelated symlink")

    local res_force = assert(skills.install({ scope = "user", home = home, adapters = { "claude" }, skill = "huddle-workflow", force = true }))
    assert_true(res_force[1].status == "updated", vim.inspect(res_force))

    -- Uninstall for one adapter sharing ~/.agents/skills reports all affected adapters
    local res_codex_rm = assert(skills.uninstall({ scope = "user", home = home, adapters = { "codex" } }))
    assert_true(#res_codex_rm == #bundled and all_status(res_codex_rm, "removed"), vim.inspect(res_codex_rm))
    for _, item in ipairs(res_codex_rm) do
      assert_true(vim.deep_equal(item.adapters, { "agy", "codex" }), vim.inspect(item))
    end
    local rm_msg = skills.format_results(res_codex_rm)
    assert_true(rm_msg:find("(agy, codex)", 1, true) ~= nil, rm_msg)
    for _, name in ipairs(bundled) do
      assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/" .. name) == nil, "agents symlink should be removed: " .. name)
      assert_true(vim.uv.fs_lstat(home .. "/.claude/skills/" .. name) ~= nil, "claude symlink should remain: " .. name)
    end

    -- Uninstall remaining claude target and verify completion cache invalidation
    local res_rm = assert(skills.uninstall(opts))
    assert_true(#res_rm == expected_count, vim.inspect(res_rm))
    for i = 1, #res_rm, 2 do
      assert_true(res_rm[i].status == "missing" and res_rm[i + 1].status == "removed", vim.inspect(res_rm))
    end
    for _, name in ipairs(bundled) do
      assert_true(vim.uv.fs_lstat(home .. "/.claude/skills/" .. name) == nil, "claude symlink should be removed: " .. name)
    end
    local after_rm = completion.discover_local_skills("claude", proj)
    local after_rm_names = vim.tbl_map(function(e) return e.name end, after_rm)
    for _, name in ipairs(bundled) do
      assert_true(not vim.tbl_contains(after_rm_names, name), "cache should be invalidated after uninstall: " .. name)
    end

    -- Real user-owned directory is NEVER overwritten (even with force) and NEVER removed by uninstall
    vim.fn.mkdir(claude_dst, "p")
    vim.fn.writefile({ "custom user skill" }, claude_dst .. "/SKILL.md")
    local res_dir_conflict = assert(skills.install({ scope = "user", home = home, adapters = { "claude" }, skill = "huddle-workflow", force = true }))
    assert_true(res_dir_conflict[1].status == "conflict", vim.inspect(res_dir_conflict))
    local res_dir_skip = assert(skills.uninstall({ scope = "user", home = home, adapters = { "claude" }, skill = "huddle-workflow" }))
    assert_true(res_dir_skip[1].status == "skipped", vim.inspect(res_dir_skip))
    assert_true(vim.fn.readfile(claude_dst .. "/SKILL.md")[1] == "custom user skill", "user directory must remain intact")
  end)
end)

run_test("skills: a broken link that huddle did not create is a conflict, whatever its target is called", function()
  with_temp_dirs(function(home)
    local opts = { scope = "user", home = home, adapters = { "claude" }, skill = "huddle-workflow" }
    local dst = home .. "/.claude/skills/huddle-workflow"
    local foreign = home .. "/dotfiles/skills/huddle-workflow"
    local function relink()
      vim.uv.fs_unlink(dst)
      assert(vim.uv.fs_symlink(foreign, dst, { dir = true }))
    end
    local function untouched(how)
      assert_true(assert(skills.status(opts))[1].status == "conflict", how .. ": status")
      assert_true(assert(skills.install(opts))[1].status == "conflict", how .. ": install")
      assert_true(assert(skills.uninstall(opts))[1].status == "skipped", how .. ": uninstall")
      assert_true(vim.uv.fs_readlink(dst) == foreign, how .. ": link is kept")
    end
    vim.fn.mkdir(home .. "/.claude/skills", "p")
    relink()
    untouched("never installed")

    -- Also at a path where huddle had a link of its own.
    assert_true(assert(skills.install(vim.tbl_extend("force", opts, { force = true })))[1].status == "updated", "force replaces it")
    relink()
    untouched("replaced by the user")
  end)
end)

run_test("skills: a managed copy is updated and removed without touching files of the user", function()
  with_temp_dirs(function(home)
    local src = home .. "/bundled"
    vim.fn.mkdir(src .. "/demo", "p")
    vim.fn.writefile({ "v1" }, src .. "/demo/SKILL.md")
    local opts = { scope = "user", home = home, adapters = { "claude" }, skill_dir = src }
    local dst = home .. "/.claude/skills/demo"
    local orig_has = vim.fn.has
    local function run(action)
      local res
      with_stubs(vim.uv, { fs_symlink = function() return nil, "EPERM" end }, function()
        with_stubs(vim.fn, { has = function(what) return what == "win32" and 1 or orig_has(what) end }, function()
          res = assert(skills[action](opts))[1]
        end)
      end)
      return res
    end

    assert_true(run("install").status == "installed" and run("status").status == "installed", "copied")
    assert_true(run("uninstall").status == "removed" and vim.uv.fs_lstat(dst) == nil, "nothing is left of a plain copy")

    run("install")
    vim.fn.writefile({ "mine" }, dst .. "/notes.md")
    vim.fn.mkdir(dst .. "/sub", "p")
    vim.fn.writefile({ "mine" }, dst .. "/sub/x.md")
    vim.fn.writefile({ "v2" }, src .. "/demo/SKILL.md")
    assert_true(run("install").status == "updated" and vim.fn.readfile(dst .. "/SKILL.md")[1] == "v2", "updated")

    -- A new version has a file with the name of one that the user added.
    vim.fn.writefile({ "bundled" }, src .. "/demo/notes.md")
    local clash = run("install")
    assert_true(clash.status == "error" and clash.err:find("notes.md", 1, true) ~= nil, vim.inspect(clash))

    local removed = run("uninstall")
    assert_true(removed.status == "removed" and removed.err:find("kept", 1, true) ~= nil, vim.inspect(removed))
    assert_true(vim.uv.fs_lstat(dst .. "/SKILL.md") == nil and vim.uv.fs_lstat(dst .. "/.huddle-managed") == nil, "own files are gone")
    assert_true(vim.fn.readfile(dst .. "/notes.md")[1] == "mine" and vim.fn.readfile(dst .. "/sub/x.md")[1] == "mine", "files of the user are kept")
    assert_true(run("uninstall").status == "skipped", "no longer managed")

    -- A marker without a list of files does not say what may be deleted.
    vim.fn.writefile({ src .. "/demo" }, dst .. "/.huddle-managed")
    assert_true(run("uninstall").status == "skipped" and run("install").status == "conflict", "unknown files are kept")
  end)
end)

run_test("skills: :Huddle skill command, completion, setup auto_install, and health check", function()
  with_temp_dirs(function(home, proj)
    local util = require("huddle.util")
    local function complete(line)
      return vim.fn.getcompletion(line, "cmdline")
    end

    assert_true(vim.deep_equal(complete("Huddle sk"), { "skill" }), vim.inspect(complete("Huddle sk")))
    assert_true(vim.deep_equal(complete("Huddle skill "), { "install", "status", "uninstall" }), vim.inspect(complete("Huddle skill ")))
    local inst_comp = complete("Huddle skill install ")
    assert_true(vim.tbl_contains(inst_comp, "project") and vim.tbl_contains(inst_comp, "force") and vim.tbl_contains(inst_comp, "claude"), vim.inspect(inst_comp))
    local after_proj = complete("Huddle skill install project ")
    assert_true(not vim.tbl_contains(after_proj, "project") and vim.tbl_contains(after_proj, "claude"), vim.inspect(after_proj))

    -- Default setup() has auto_install = false and does not touch HOME
    local saved_opts = vim.deepcopy(config.options)
    local ok, err = pcall(function()
      bc.setup({ providers = saved_opts.providers, log_file = saved_opts.log_file })
      assert_true(config.options.skills.auto_install == false, "auto_install must default to false")
      assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/huddle-workflow") == nil, "setup must not write to HOME by default")
      assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/huddle-role") == nil, "setup must not write to HOME by default")

      -- Health reports info when missing
      local h_ok, h_info, h_warn = {}, {}, {}
      local function run_health()
        h_ok, h_info, h_warn = {}, {}, {}
        with_stubs(vim.health, {
          start = function() end,
          ok = function(m) h_ok[#h_ok + 1] = m end,
          info = function(m) h_info[#h_info + 1] = m end,
          warn = function(m) h_warn[#h_warn + 1] = m end,
          error = function() end,
        }, require("huddle.health").check)
      end
      run_health()
      local info_joined = table.concat(h_info, "\n")
      assert_true(info_joined:find("huddle-workflow", 1, true) ~= nil, vim.inspect(h_info))
      assert_true(info_joined:find("huddle-role", 1, true) ~= nil, vim.inspect(h_info))

      -- :Huddle skill install works via command
      local notices = {}
      with_stubs(util, {
        notify = function(msg) notices[#notices + 1] = msg end,
      }, function()
        vim.cmd("Huddle skill install claude")
        assert_true(vim.uv.fs_lstat(home .. "/.claude/skills/huddle-workflow").type == "link", "command should install claude workflow skill")
        assert_true(vim.uv.fs_lstat(home .. "/.claude/skills/huddle-role").type == "link", "command should install claude role skill")
        assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/huddle-workflow") == nil, "command should only install requested target")
        assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/huddle-role") == nil, "command should only install requested target")
        assert_true(table.concat(notices, "\n"):find("[installed]", 1, true) ~= nil, vim.inspect(notices))

        -- Status command reports installed + missing
        notices = {}
        vim.cmd("Huddle skill status")
        local status_text = table.concat(notices, "\n")
        assert_true(status_text:find("[installed]", 1, true) ~= nil and status_text:find("[missing]", 1, true) ~= nil, status_text)

        -- Project scope via command: the working directory outside a chat, and that of the chat in one.
        -- Other specs can leave a chat as the current buffer.
        vim.cmd("enew")
        local orig_cwd = vim.fn.getcwd()
        vim.cmd.cd(vim.fn.fnameescape(proj))
        local ok_proj, err_proj = pcall(function()
          vim.cmd("Huddle skill install project agy")
          assert_true(vim.uv.fs_lstat(proj .. "/.agents/skills/huddle-workflow").type == "link", "project workflow skill should be installed")
          assert_true(vim.uv.fs_lstat(proj .. "/.agents/skills/huddle-role").type == "link", "project role skill should be installed")
          vim.cmd("Huddle skill uninstall project agy")
          assert_true(vim.uv.fs_lstat(proj .. "/.agents/skills/huddle-workflow") == nil, "project workflow skill should be uninstalled")
          assert_true(vim.uv.fs_lstat(proj .. "/.agents/skills/huddle-role") == nil, "project role skill should be uninstalled")

          local chat_proj = home .. "/chat_proj"
          vim.fn.mkdir(chat_proj, "p")
          with_stubs(require("huddle.view"), {
            get = function() return { session = { cwd = chat_proj } } end,
          }, function()
            vim.cmd("Huddle skill install project agy")
          end)
          assert_true(vim.uv.fs_lstat(chat_proj .. "/.agents/skills/huddle-workflow") ~= nil, "a chat should install to its own project")
          assert_true(vim.uv.fs_lstat(proj .. "/.agents/skills/huddle-workflow") == nil, "a chat should not install to the working directory")
        end)
        vim.cmd.cd(vim.fn.fnameescape(orig_cwd))
        assert_true(ok_proj, tostring(err_proj))

        -- Bare :Huddle skill opens interactive picker
        local picked = false
        with_stubs(vim.ui, {
          select = function(items, _, on_choice)
            picked = #items >= 3
            on_choice(items[3]) -- Show bundled skills status
          end,
        }, function()
          notices = {}
          vim.cmd("Huddle skill")
          assert_true(picked and #notices > 0, "bare :Huddle skill should run selected action")
        end)

        -- Unknown action notifies warning before inspecting trailing args
        notices = {}
        vim.cmd("Huddle skill bogus trailing")
        assert_true(table.concat(notices, "\n"):find("unknown skill action", 1, true) ~= nil, vim.inspect(notices))
      end)

      -- Health reports ok for installed claude skills and warn for conflict
      vim.fn.mkdir(home .. "/.agents/skills/huddle-workflow", "p")
      run_health()
      local ok_joined = table.concat(h_ok, "\n")
      assert_true(ok_joined:find("bundled skill 'huddle-workflow' installed", 1, true) ~= nil, vim.inspect(h_ok))
      assert_true(ok_joined:find("bundled skill 'huddle-role' installed", 1, true) ~= nil, vim.inspect(h_ok))
      assert_true(table.concat(h_warn, "\n"):find("not managed by huddle", 1, true) ~= nil, vim.inspect(h_warn))
      vim.fn.delete(home .. "/.agents/skills/huddle-workflow", "rf")

      -- auto_install = true installs remaining targets on setup()
      bc.setup({ providers = saved_opts.providers, log_file = saved_opts.log_file, skills = { auto_install = true } })
      assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/huddle-workflow").type == "link", "auto_install should link ~/.agents/skills/huddle-workflow")
      assert_true(vim.uv.fs_lstat(home .. "/.agents/skills/huddle-role").type == "link", "auto_install should link ~/.agents/skills/huddle-role")
    end)
    config.options = saved_opts
    assert_true(ok, tostring(err))
  end)
end)
