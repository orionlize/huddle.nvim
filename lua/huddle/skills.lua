---Bundled agent skills shipped with huddle.nvim and helpers to inject them into agent CLIs.
local completion = require("huddle.completion")
local config = require("huddle.config")
local util = require("huddle.util")

local M = {}

local MANAGED_MARKER = ".huddle-managed"
local VALID_ADAPTERS = { agy = true, claude = true, codex = true }

---Relative skill directory under $HOME (user scope) or cwd (project scope) by CLI adapter.
---@type table<string, string>
local ADAPTER_REL_DIR = {
  agy = ".agents/skills",
  codex = ".agents/skills",
  claude = ".claude/skills",
}

---@class huddle.BundledSkill
---@field name string
---@field dir string absolute path to the skill directory
---@field path string absolute path to SKILL.md
---@field description? string
---@field argument_hint? string

---@class huddle.SkillTarget
---@field dir string target skills parent directory
---@field adapters string[] sorted list of adapters using this directory

---@class huddle.SkillActionResult
---@field skill string
---@field path string
---@field adapters string[]
---@field status "installed"|"updated"|"already_installed"|"removed"|"missing"|"broken"|"conflict"|"skipped"|"error"
---@field err? string

---@param path string
---@return string
local function normalize_path(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local norm = path:gsub("\\", "/"):gsub("/+$", "")
  return norm == "" and "/" or norm
end

---@param path string
---@return string
local function resolve_real(path)
  local real = vim.uv.fs_realpath(path)
  return normalize_path(real or path)
end

---@param name string
---@return boolean
local function is_valid_skill_name(name)
  return type(name) == "string"
    and name ~= ""
    and not name:find("..", 1, true)
    and name:match("^[%w][%w%._%-]*$") ~= nil
end

---Directory containing skills bundled with huddle.nvim.
---@return string
function M.bundled_dir()
  local src = debug.getinfo(1, "S").source
  if type(src) == "string" and src:sub(1, 1) == "@" then
    local file = vim.fn.fnamemodify(src:sub(2), ":p")
    local root = vim.fn.fnamemodify(file, ":h:h:h")
    local dir = normalize_path(root .. "/skills")
    if vim.fn.isdirectory(dir) == 1 then
      return dir
    end
  end
  local found = vim.api.nvim_get_runtime_file("skills/*/SKILL.md", true)
  if #found > 0 then
    return normalize_path(vim.fn.fnamemodify(found[1], ":p:h:h"))
  end
  return ""
end

---List bundled skills shipped with huddle.nvim.
---@param skill_dir? string override bundled skills directory (for testing)
---@return huddle.BundledSkill[]
function M.list(skill_dir)
  local base = normalize_path(skill_dir or M.bundled_dir())
  if base == "" or vim.fn.isdirectory(base) ~= 1 then
    return {}
  end
  local handle = vim.uv.fs_scandir(base)
  if not handle then
    return {}
  end
  local names = {}
  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if is_valid_skill_name(name) then
      local full = base .. "/" .. name
      local is_dir = (ftype == "directory")
      if not ftype or ftype == "link" then
        is_dir = (vim.fn.isdirectory(full) == 1)
      end
      if is_dir and vim.fn.filereadable(full .. "/SKILL.md") == 1 then
        names[#names + 1] = name
      end
    end
  end
  table.sort(names)

  local out = {}
  for _, name in ipairs(names) do
    local dir = base .. "/" .. name
    local skill_file = dir .. "/SKILL.md"
    local fm = completion.parse_frontmatter(skill_file)
    local sname = (fm.name and is_valid_skill_name(fm.name)) and fm.name or name
    out[#out + 1] = {
      name = sname,
      dir = dir,
      path = skill_file,
      description = fm.description,
      argument_hint = fm.argument_hint,
    }
  end
  return out
end

---Resolve a provider or adapter name to a supported CLI adapter.
---@param name string
---@return string? adapter, string? err
function M.resolve_adapter(name)
  if type(name) ~= "string" or name == "" then
    return nil, "target name cannot be empty"
  end
  local pcfg = (config.options.providers or {})[name]
  if type(pcfg) == "table" then
    local adapter = pcfg.adapter or name
    if VALID_ADAPTERS[adapter] then
      return adapter, nil
    end
    return nil, string.format("provider '%s' uses unknown adapter '%s'", name, tostring(adapter))
  end
  if VALID_ADAPTERS[name] then
    return name, nil
  end
  return nil, string.format("unknown agent target '%s'; choose from agy, claude, codex, or a configured provider", name)
end

---Resolve deduplicated skill parent directories for the requested scope and targets.
---@param opts? { adapters?: string[], scope?: "user"|"project", home?: string, cwd?: string }
---@return huddle.SkillTarget[]? targets, string? err
function M.targets(opts)
  opts = opts or {}
  local scope = opts.scope or "user"
  if scope ~= "user" and scope ~= "project" then
    return nil, string.format("unknown skill scope '%s'; use user or project", tostring(scope))
  end

  local base
  if scope == "project" then
    base = normalize_path(opts.cwd or vim.fn.getcwd())
    if base == "" then
      return nil, "working directory is not set"
    end
  else
    base = normalize_path(opts.home ~= nil and opts.home or (vim.env.HOME or ""))
    if base == "" then
      return nil, "HOME is not set"
    end
  end

  local adapters = {}
  local seen_adapter = {}
  local function add_adapter(adapter)
    if VALID_ADAPTERS[adapter] and not seen_adapter[adapter] then
      seen_adapter[adapter] = true
      adapters[#adapters + 1] = adapter
    end
  end

  if type(opts.adapters) == "table" and #opts.adapters > 0 then
    for _, raw in ipairs(opts.adapters) do
      local adapter, err = M.resolve_adapter(raw)
      if not adapter then
        return nil, err
      end
      add_adapter(adapter)
    end
  else
    for _, pname in ipairs(config.provider_names()) do
      local pcfg = config.options.providers[pname]
      if type(pcfg) == "table" then
        add_adapter(pcfg.adapter or pname)
      end
    end
    if #adapters == 0 then
      add_adapter("agy")
      add_adapter("claude")
      add_adapter("codex")
    end
  end
  table.sort(adapters)

  local function adapters_for_rel(rel)
    local list = {}
    for name, dir in pairs(ADAPTER_REL_DIR) do
      if dir == rel then
        list[#list + 1] = name
      end
    end
    table.sort(list)
    return list
  end

  local by_dir = {}
  local order = {}
  for _, adapter in ipairs(adapters) do
    local rel = ADAPTER_REL_DIR[adapter]
    local dir = normalize_path(base .. "/" .. rel)
    if not by_dir[dir] then
      by_dir[dir] = { dir = dir, adapters = adapters_for_rel(rel) }
      order[#order + 1] = dir
    end
  end

  local out = {}
  for _, dir in ipairs(order) do
    out[#out + 1] = by_dir[dir]
  end
  return out, nil
end

---@param dst string
---@param src string
---@return boolean
local function is_same_link(dst, src)
  local link = vim.uv.fs_readlink(dst)
  if not link then
    return false
  end
  local src_norm = normalize_path(src)
  local src_real = resolve_real(src)
  local link_norm = normalize_path(link)
  if link_norm == src_norm or link_norm == src_real then
    return true
  end
  local dst_real = vim.uv.fs_realpath(dst)
  return dst_real ~= nil and normalize_path(dst_real) == src_real
end

---@return string? path of the file with the links that huddle created
local function links_path()
  local ok, dir = pcall(util.state_dir)
  return ok and dir .. "/skill_links.json" or nil
end

---Links that huddle created, by path, with what they point to. Read each time, as other Neovim instances change it too.
---@return table<string, string>
local function load_links()
  local path = links_path()
  local ok_read, lines = pcall(vim.fn.readfile, path)
  if not path or not ok_read then
    return {}
  end
  local ok, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  return ok and type(data) == "table" and data or {}
end

---Without the record, a link that breaks later is reported as a conflict, so a failure to save is not an error.
---@param dst string
---@param src? string nil if the link was removed
local function record_link(dst, src)
  local path, links = links_path(), load_links()
  if not path or links[dst] == src then
    return
  end
  links[dst] = src
  pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":h"), "p")
  pcall(vim.fn.writefile, { vim.json.encode(links) }, path)
end

---Whether a link is broken and still the one that huddle created, such as after the plugin was moved.
---@param dst string
---@return boolean
local function is_stale_skill_link(dst)
  local link = vim.uv.fs_readlink(dst)
  return link ~= nil and vim.uv.fs_stat(dst) == nil and load_links()[dst] == normalize_path(link)
end

---Names of the files that huddle copied into a directory, from its marker: the source, then one name per line.
---@param dst string
---@return string[]? files nil if it is not a managed copy
local function managed_files(dst)
  local marker = dst .. "/" .. MANAGED_MARKER
  local lst = vim.uv.fs_lstat(marker)
  if not lst or lst.type ~= "file" then
    return nil
  end
  local ok, lines = pcall(vim.fn.readfile, marker)
  local files = vim.tbl_filter(function(name)
    return name ~= "" and name ~= "." and name ~= ".." and not name:find("[/\\]")
  end, ok and vim.list_slice(lines, 2) or {})
  return #files > 0 and files or nil
end

---@param src string
---@param dst string
---@return boolean, string?
local function copy_skill_dir(src, dst)
  local handle = vim.uv.fs_scandir(src)
  if not handle then
    return false, "could not read skill directory " .. src
  end
  local managed = managed_files(dst) or {}
  local names = {}
  while true do
    local name, ftype = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if name:sub(1, 1) ~= "." and ftype == "file" then
      names[#names + 1] = name
      if not vim.list_contains(managed, name) then
        if vim.uv.fs_lstat(dst .. "/" .. name) then
          return false, string.format("%s/%s exists and is not managed by huddle", dst, name)
        end
        managed[#managed + 1] = name
      end
    end
  end
  local ok_dir = vim.fn.mkdir(dst, "p")
  if ok_dir == 0 and vim.fn.isdirectory(dst) ~= 1 then
    return false, "could not create directory " .. dst
  end
  -- Before the files, so that a copy that fails halfway can still be updated or removed.
  local ok_w, rc = pcall(vim.fn.writefile, vim.list_extend({ normalize_path(src) }, managed), dst .. "/" .. MANAGED_MARKER)
  if not ok_w or rc ~= 0 then
    return false, "could not write marker in " .. dst
  end
  for _, name in ipairs(names) do
    local ok_cp, cp_err = vim.uv.fs_copyfile(src .. "/" .. name, dst .. "/" .. name)
    if not ok_cp then
      return false, tostring(cp_err or ("could not copy " .. src .. "/" .. name))
    end
  end
  return true, nil
end

---Remove the files that huddle copied, and the directory if nothing else is in it.
---@param dst string
---@param files string[]
---@return boolean, string? note why it failed, or that files of the user were kept
local function remove_managed_copy(dst, files)
  for _, name in ipairs(vim.list_extend(vim.list_slice(files), { MANAGED_MARKER })) do
    local path = dst .. "/" .. name
    local lst = vim.uv.fs_lstat(path)
    if lst and lst.type ~= "directory" then
      local ok_rm, rm_err = vim.uv.fs_unlink(path)
      if not ok_rm then
        return false, tostring(rm_err or ("could not remove " .. path))
      end
    end
  end
  if vim.fs.dir(dst)() then
    return true, "kept the files in it that huddle did not install"
  end
  local ok_rm, rm_err = vim.uv.fs_rmdir(dst)
  if not ok_rm then
    return false, tostring(rm_err or ("could not remove directory " .. dst))
  end
  return true, nil
end

---@param src string
---@param dst string
---@return boolean, string?
local function link_or_copy(src, dst)
  local ok_ln, ln_err = vim.uv.fs_symlink(src, dst, { dir = true })
  if ok_ln then
    record_link(dst, src)
    return true, nil
  end
  if vim.fn.has("win32") == 1 then
    return copy_skill_dir(src, dst)
  end
  return false, tostring(ln_err or ("could not create symlink " .. dst))
end

---@param opts? { skill?: string, skill_dir?: string, adapters?: string[], scope?: "user"|"project", home?: string, cwd?: string }
---@return huddle.BundledSkill[]? skills, huddle.SkillTarget[]? targets, string? err
local function resolve_skills_and_targets(opts)
  opts = opts or {}
  local all = M.list(opts.skill_dir)
  if #all == 0 then
    return nil, nil, "no bundled skills found"
  end
  local selected = all
  if type(opts.skill) == "string" and opts.skill ~= "" then
    selected = vim.tbl_filter(function(item)
      return item.name == opts.skill
    end, all)
    if #selected == 0 then
      local names = vim.tbl_map(function(item)
        return item.name
      end, all)
      return nil, nil, string.format("unknown bundled skill '%s'; choose from %s", opts.skill, table.concat(names, ", "))
    end
  end
  local targets, err = M.targets(opts)
  if not targets then
    return nil, nil, err
  end
  return selected, targets, nil
end

---Inspect installation status of bundled skills across agent targets.
---@param opts? { skill?: string, skill_dir?: string, adapters?: string[], scope?: "user"|"project", home?: string, cwd?: string }
---@return huddle.SkillActionResult[]? results, string? err
function M.status(opts)
  local list, targets, err = resolve_skills_and_targets(opts)
  if not list or not targets then
    return nil, err
  end
  local results = {}
  for _, skill in ipairs(list) do
    for _, target in ipairs(targets) do
      local dst = normalize_path(target.dir .. "/" .. skill.name)
      local lst = vim.uv.fs_lstat(dst)
      local status
      if not lst then
        status = "missing"
      elseif lst.type == "link" then
        if is_same_link(dst, skill.dir) then
          status = "installed"
        elseif is_stale_skill_link(dst) then
          status = "broken"
        else
          status = "conflict"
        end
      elseif lst.type == "directory" and managed_files(dst) then
        status = "installed"
      else
        status = "conflict"
      end
      results[#results + 1] = {
        skill = skill.name,
        path = dst,
        adapters = target.adapters,
        status = status,
      }
    end
  end
  return results, nil
end

---Install (symlink, with managed copy fallback on Windows) bundled skills into agent skill directories.
---@param opts? { skill?: string, skill_dir?: string, adapters?: string[], scope?: "user"|"project", home?: string, cwd?: string, force?: boolean }
---@return huddle.SkillActionResult[]? results, string? err
function M.install(opts)
  opts = opts or {}
  local list, targets, err = resolve_skills_and_targets(opts)
  if not list or not targets then
    return nil, err
  end

  local results = {}
  local changed = false
  for _, skill in ipairs(list) do
    for _, target in ipairs(targets) do
      local dst = normalize_path(target.dir .. "/" .. skill.name)
      local lst = vim.uv.fs_lstat(dst)
      local entry = {
        skill = skill.name,
        path = dst,
        adapters = target.adapters,
        status = "error",
      }

      if lst then
        if lst.type == "link" then
          if is_same_link(dst, skill.dir) then
            entry.status = "already_installed"
            if normalize_path(vim.uv.fs_readlink(dst)) == skill.dir then
              record_link(dst, skill.dir)
            end
          elseif opts.force == true or is_stale_skill_link(dst) then
            local ok_rm, rm_err = vim.uv.fs_unlink(dst)
            if not ok_rm then
              entry.status = "error"
              entry.err = tostring(rm_err or ("could not replace link " .. dst))
            else
              local ok_ln, ln_err = link_or_copy(skill.dir, dst)
              if ok_ln then
                entry.status = "updated"
                changed = true
              else
                entry.status = "error"
                entry.err = ln_err
              end
            end
          else
            entry.status = "conflict"
            entry.err = "symlink points elsewhere (pass force to replace)"
          end
        elseif lst.type == "directory" and managed_files(dst) then
          local ok_cp, cp_err = copy_skill_dir(skill.dir, dst)
          if ok_cp then
            entry.status = "updated"
            changed = true
          else
            entry.status = "error"
            entry.err = cp_err
          end
        else
          entry.status = "conflict"
          entry.err = "path already exists and is not managed by huddle"
        end
      else
        local ok_mk, mk_err = pcall(vim.fn.mkdir, target.dir, "p")
        if not ok_mk or vim.fn.isdirectory(target.dir) ~= 1 then
          entry.status = "error"
          entry.err = tostring(mk_err or ("could not create directory " .. target.dir))
        else
          local ok_ln, ln_err = link_or_copy(skill.dir, dst)
          if ok_ln then
            entry.status = "installed"
            changed = true
          else
            entry.status = "error"
            entry.err = ln_err
          end
        end
      end

      results[#results + 1] = entry
    end
  end

  if changed then
    completion.invalidate_cache()
  end
  return results, nil
end

---Safely remove bundled skills installed by huddle.nvim. Never deletes unmanaged user files.
---@param opts? { skill?: string, skill_dir?: string, adapters?: string[], scope?: "user"|"project", home?: string, cwd?: string }
---@return huddle.SkillActionResult[]? results, string? err
function M.uninstall(opts)
  opts = opts or {}
  local list, targets, err = resolve_skills_and_targets(opts)
  if not list or not targets then
    return nil, err
  end

  local results = {}
  local changed = false
  for _, skill in ipairs(list) do
    for _, target in ipairs(targets) do
      local dst = normalize_path(target.dir .. "/" .. skill.name)
      local lst = vim.uv.fs_lstat(dst)
      local entry = {
        skill = skill.name,
        path = dst,
        adapters = target.adapters,
        status = "missing",
      }

      if not lst then
        entry.status = "missing"
      elseif lst.type == "link" and (is_same_link(dst, skill.dir) or is_stale_skill_link(dst)) then
        local ok_rm, rm_err = vim.uv.fs_unlink(dst)
        if ok_rm then
          entry.status = "removed"
          changed = true
          record_link(dst, nil)
        else
          entry.status = "error"
          entry.err = tostring(rm_err or ("could not remove symlink " .. dst))
        end
      elseif lst.type == "directory" and managed_files(dst) then
        local ok_rm, note = remove_managed_copy(dst, managed_files(dst) or {})
        entry.status, entry.err = ok_rm and "removed" or "error", note
        changed = true
      else
        entry.status = "skipped"
        entry.err = "path is not managed by huddle"
      end

      results[#results + 1] = entry
    end
  end

  if changed then
    completion.invalidate_cache()
  end
  return results, nil
end

---Format action results for notification output.
---@param results huddle.SkillActionResult[]
---@return string text, integer level
function M.format_results(results)
  local lines = {}
  local level = vim.log.levels.INFO
  for _, item in ipairs(results) do
    local agents = table.concat(item.adapters, ", ")
    local suffix = item.err and (" — " .. item.err) or ""
    lines[#lines + 1] = string.format("%s [%s] %s (%s)%s", item.skill, item.status, item.path, agents, suffix)
    if item.status == "error" then
      level = vim.log.levels.ERROR
    elseif (item.status == "conflict" or item.status == "broken" or item.status == "skipped") and level < vim.log.levels.WARN then
      level = vim.log.levels.WARN
    end
  end
  return table.concat(lines, "\n"), level
end

return M
