---Roles of channel agents (`/add codex role:reviewer`): instructions, a model and effort, and what the agent may do.
local config = require("huddle.config")

local M = {}

---Provider settings for each `permission` of a role, by CLI. The others are left as the user has configured them.
---@type table<string, table<string, table>>
M.PERMISSIONS = {
  -- No file is edited without the user's approval. What only reads is not asked for (see readonly.lua).
  ["read-only"] = {
    agy = { mode = "default", dangerously_skip_permissions = false, auto_allow_reads = true },
    claude = { permission_mode = "manual", auto_allow_reads = true },
    codex = { initial_mode = "read-only", sandbox = "read-only", approval_policy = "on-request", auto_allow_reads = true },
  },
  -- Files in the workspace are edited without asking, and commands are still asked for.
  edit = {
    agy = { mode = "accept-edits", dangerously_skip_permissions = false },
    claude = { permission_mode = "acceptEdits" },
    codex = { initial_mode = "workspace-write", sandbox = "workspace-write", approval_policy = "on-request" },
  },
}

---@return string[]
function M.names()
  local out = {}
  for name, role in pairs(config.options.roles or {}) do
    if type(role) == "table" then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

---@param name string
---@return huddle.RoleConfig? role, string? err
function M.get(name)
  local role = (config.options.roles or {})[name]
  if type(role) ~= "table" then
    local names = M.names()
    return nil, string.format("there is no role %s; %s", name, #names > 0 and "choose from " .. table.concat(names, ", ") or "define it under roles in setup()")
  elseif role.permission ~= nil and role.permission ~= false and not M.PERMISSIONS[role.permission] then
    local known = vim.tbl_keys(M.PERMISSIONS)
    table.sort(known)
    return nil, string.format('the role %s has the unknown permission "%s"; use %s', name, tostring(role.permission), table.concat(known, " or "))
  elseif role.provider ~= nil and role.provider ~= false and type((config.options.providers or {})[role.provider]) ~= "table" then
    return nil, string.format("the role %s has the unknown provider %s", name, tostring(role.provider))
  elseif role.instructions ~= nil and role.instructions ~= false and type(role.instructions) ~= "string" then
    return nil, string.format("the role %s has instructions that are not a string", name)
  elseif role.model ~= nil and role.model ~= false and (type(role.model) ~= "string" or role.model == "") then
    return nil, string.format("the role %s has a model that is not a string", name)
  elseif role.effort ~= nil and role.effort ~= false and (type(role.effort) ~= "string" or role.effort == "") then
    return nil, string.format("the role %s has an effort that is not a string", name)
  elseif role.providers ~= nil and type(role.providers) ~= "table" then
    return nil, string.format("the role %s has providers that are not a table", name)
  end
  if type(role.providers) == "table" then
    local pnames = vim.tbl_keys(role.providers)
    table.sort(pnames, function(a, b)
      return tostring(a) < tostring(b)
    end)
    for _, pname in ipairs(pnames) do
      local pcfg = role.providers[pname]
      if pcfg ~= false and type(pcfg) ~= "table" then
        return nil, string.format("the role %s has invalid provider settings for %s", name, tostring(pname))
      end
    end
  end
  return role
end

---The settings of a provider for an agent with these options. What the user wrote in the `/add` comes before the role,
---and the role before the provider's own settings.
---@param provider string
---@param cfg huddle.ProviderConfig
---@param options huddle.AgentOptions
---@return huddle.ProviderConfig? cfg nil if the role cannot be used: without it the agent might do more than it should
---@return string? err
function M.apply(provider, cfg, options)
  local settings = {}
  if options.role then
    local role, err = M.get(options.role)
    if not role then
      return nil, err
    end
    local adapter = cfg.adapter or provider
    local own = type(role.providers) == "table" and role.providers or {}
    local role_model = type(role.model) == "string" and role.model or nil
    if type(role.provider) == "string" and role.provider ~= provider then
      role_model = nil
    end
    settings = vim.tbl_extend(
      "force",
      { model = role_model, effort = role.effort or nil },
      (M.PERMISSIONS[role.permission] or {})[adapter] or {},
      type(own[adapter]) == "table" and own[adapter] or {},
      type(own[provider]) == "table" and own[provider] or {}
    )
  end
  settings.model = options.model or settings.model
  settings.effort = options.effort or settings.effort
  settings.chosen_options = { model = settings.model, effort = settings.effort, permission_mode = settings.permission_mode }
  return vim.tbl_extend("force", cfg, settings)
end

---What the prompts of an agent say about its role.
---@param name? string
---@return string?
function M.prompt(name)
  local role = name and M.get(name)
  if not role then
    return nil
  end
  local parts = { string.format('Your role in this channel is "%s".', name) }
  if role.permission == "read-only" then
    parts[#parts + 1] = "You have read-only access: do not create, change, or delete files, also not with shell commands."
  end
  if type(role.instructions) == "string" and vim.trim(role.instructions) ~= "" then
    parts[#parts + 1] = vim.trim(role.instructions)
  end
  return table.concat(parts, "\n")
end

return M
