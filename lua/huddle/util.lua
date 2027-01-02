local config = require("huddle.config")

local M = {}

local SENSITIVE_KEYS = {
  authorization = true,
  token = true,
  apikey = true,
  api_key = true,
  secret = true,
  password = true,
  csrf = true,
}

local EMPTY_DICT_MT = getmetatable(vim.empty_dict())

---@param val any
---@return boolean
function M.has_cap(val)
  return val ~= nil and val ~= false and val ~= vim.NIL
end

---@param tbl table?
---@param camel string
---@param snake string
---@return any
function M.get_field(tbl, camel, snake)
  if type(tbl) ~= "table" then
    return nil
  end
  if tbl[camel] ~= nil then
    return tbl[camel]
  end
  return tbl[snake]
end

---@param text string
---@return string
function M.strip_ansi(text)
  if type(text) ~= "string" or text == "" then
    return ""
  end
  if not text:find("\27", 1, true) then
    return text
  end
  return (text:gsub("\27%[[%d;?]*[ -/]*[@-~]", ""):gsub("\27%][^\7]*\7", ""))
end

---@param text string
---@param max_chars integer
---@return string, boolean
function M.truncate_chars(text, max_chars)
  local body = text or ""
  if not max_chars or max_chars <= 0 then
    return body, false
  end
  local ok, char_len = pcall(vim.fn.strchars, body)
  if not ok or type(char_len) ~= "number" then
    if #body > max_chars then
      return body:sub(1, max_chars), true
    end
    return body, false
  end
  if char_len <= max_chars then
    return body, false
  end
  local cut = vim.fn.strcharpart(body, 0, max_chars)
  return cut, true
end

---@param path string
---@param cwd? string
---@return string
function M.shorten_path(path, cwd)
  if type(path) ~= "string" then
    return tostring(path or "")
  end
  if type(cwd) == "string" and cwd ~= "" then
    local norm_cwd = cwd:gsub("/+$", "")
    local prefix = norm_cwd .. "/"
    if path:sub(1, #prefix) == prefix then
      return path:sub(#prefix + 1)
    end
  end
  return path
end

---@param text string
---@return string[]
function M.split_lines(text)
  if not text or text == "" then
    return {}
  end
  local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  local lines = vim.split(normalized, "\n", { plain = true })
  return lines
end

---@param text string
---@param max_lines integer
---@param max_chars integer
---@return string[], boolean, integer
function M.truncate_text(text, max_lines, max_chars)
  local truncated = false
  local body = M.strip_ansi(text or "")
  local total_lines = #M.split_lines(body)
  if max_chars and max_chars > 0 then
    local cut, was_cut = M.truncate_chars(body, max_chars)
    if was_cut then
      body = cut
      truncated = true
    end
  end
  local lines = M.split_lines(body)
  if max_lines and max_lines > 0 and #lines > max_lines then
    local kept = {}
    for i = 1, max_lines do
      kept[i] = lines[i]
    end
    lines = kept
    truncated = true
  end
  local omitted = math.max(0, total_lines - #lines)
  return lines, truncated, omitted
end

---@param val any
---@param depth? integer
---@return any
local function redact(val, depth)
  depth = depth or 0
  if type(val) ~= "table" then
    return val
  end
  if depth > 6 then
    -- An uninspected table may still contain secrets or a cycle.
    return "[TRUNCATED]"
  end
  if next(val) == nil then
    if getmetatable(val) == EMPTY_DICT_MT then
      return vim.empty_dict()
    end
    return {}
  end
  local out = {}
  for k, v in pairs(val) do
    local lk = type(k) == "string" and k:lower() or ""
    local is_secret = false
    for sk in pairs(SENSITIVE_KEYS) do
      if lk:find(sk, 1, true) then
        is_secret = true
        break
      end
    end
    if is_secret and type(v) == "string" then
      out[k] = "[REDACTED]"
    else
      out[k] = redact(v, depth + 1)
    end
  end
  return out
end

---@param direction string
---@param payload any
function M.log(direction, payload)
  local path = config.options.log_file
  if not path or path == "" then
    return
  end
  local ok, encoded = pcall(function()
    if type(payload) == "string" then
      return payload
    end
    return vim.json.encode(redact(payload))
  end)
  if not ok then
    encoded = tostring(payload)
  end
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir and dir ~= "" and vim.fn.isdirectory(dir) == 0 then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local f = io.open(path, "a")
  if not f then
    return
  end
  f:write(string.format("%s [%s] %s\n", os.date("!%Y-%m-%dT%H:%M:%SZ"), direction, encoded))
  f:close()
end

---@param s string
---@return string
function M.escape_statusline(s)
  return (s or ""):gsub("%%", "%%%%"):gsub("[\r\n]+", " ")
end

---@param n? integer
---@return string
function M.format_tokens(n)
  if type(n) ~= "number" or n < 0 then
    return ""
  end
  if n >= 1000000 then
    return string.format("%.1fM", n / 1000000)
  end
  if n >= 1000 then
    return string.format("%.1fk", n / 1000)
  end
  return tostring(math.floor(n))
end

---What agents have used for one or more turns.
---@class huddle.Usage
---@field input integer tokens read, with those from the cache
---@field cached integer the part of `input` that came from the cache
---@field output integer
---@field cost? number in USD, as the CLI estimates it; nil if it does not tell
---@field partial? boolean `cost` is not for all of it
---@field secs? integer how long it took

local USAGE_COUNTS = { "input", "cached", "output" }

---@param value any such as from a file
---@return huddle.Usage?
function M.to_usage(value)
  if type(value) ~= "table" then
    return nil
  end
  local out = { cost = tonumber(value.cost), partial = value.partial == true or nil, secs = tonumber(value.secs) }
  for _, key in ipairs(USAGE_COUNTS) do
    out[key] = math.max(0, tonumber(value[key]) or 0)
  end
  return out
end

---@param a? huddle.Usage
---@param b? huddle.Usage
---@return huddle.Usage? sum a new table, or one of the two if the other is nil
function M.add_usage(a, b)
  if not a or not b then
    return a or b
  end
  local out = { partial = (a.partial or b.partial or (a.cost == nil) ~= (b.cost == nil)) or nil }
  for _, key in ipairs(USAGE_COUNTS) do
    out[key] = a[key] + b[key]
  end
  out.cost = (a.cost or b.cost) and (a.cost or 0) + (b.cost or 0) or nil
  out.secs = (a.secs or b.secs) and (a.secs or 0) + (b.secs or 0) or nil
  return out
end

---@param usd number
---@return string
function M.format_cost(usd)
  return string.format(usd >= 0.01 and "$%.2f" or "$%.4f", usd)
end

---@param secs integer
---@return string
function M.format_secs(secs)
  if secs < 60 then
    return secs .. "s"
  elseif secs < 3600 then
    return string.format("%dm %02ds", math.floor(secs / 60), secs % 60)
  end
  return string.format("%dh %02dm", math.floor(secs / 3600), math.floor(secs / 60) % 60)
end

---Tokens and cost in short, such as "↑5.2k ⟳40.0k ↓1.2k · $0.12". `↑` leaves out what came from the cache (`⟳`), which
---costs much less. A "+" after the cost says that a part of it has no known cost.
---@param usage? huddle.Usage
---@param long? boolean with the time, and "(+40.0k cached)" instead of "⟳40.0k", for places with more room than a title
---@return string "" if nothing is known
function M.usage_label(usage, long)
  local parts = {}
  if usage and long and usage.secs then
    parts[#parts + 1] = M.format_secs(usage.secs)
  end
  if usage and usage.input + usage.output > 0 then
    local cached = usage.cached > 0 and string.format(long and " (+%s cached)" or " ⟳%s", M.format_tokens(usage.cached)) or ""
    parts[#parts + 1] = string.format("↑%s%s ↓%s", M.format_tokens(math.max(0, usage.input - usage.cached)), cached, M.format_tokens(usage.output))
  end
  if usage and usage.cost and usage.cost > 0 then
    parts[#parts + 1] = M.format_cost(usage.cost) .. (usage.partial and "+" or "")
  end
  return table.concat(parts, " · ")
end

---@param msg string
---@param level? integer
function M.notify(msg, level)
  vim.schedule(function()
    vim.notify("huddle: " .. msg, level or vim.log.levels.INFO)
  end)
end

---Directory of the saved chats and settings. Chats saved when the plugin was called buffer-chat stay where they are.
---@return string
function M.state_dir()
  local state = vim.fn.stdpath("state")
  local dir, old = state .. "/huddle", state .. "/buffer-chat"
  if not vim.uv.fs_stat(dir) and vim.uv.fs_stat(old) then
    return old
  end
  return dir
end

---@param val table
---@return boolean
local function is_array(val)
  if getmetatable(val) == EMPTY_DICT_MT then
    return false
  end
  local count = 0
  local max_idx = 0
  for k in pairs(val) do
    if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
      return false
    end
    count = count + 1
    if k > max_idx then
      max_idx = k
    end
  end
  return count == max_idx and count > 0
end

---@param obj any
---@param indent integer
---@param depth integer
---@return string
local function encode_pretty(obj, indent, depth)
  local t = type(obj)
  if obj == nil or obj == vim.NIL then
    return "null"
  elseif t == "boolean" or t == "number" then
    return tostring(obj)
  elseif t == "string" then
    local ok, encoded = pcall(vim.json.encode, obj)
    return ok and encoded or string.format("%q", obj)
  elseif t == "table" then
    if depth >= 12 then
      local ok, encoded = pcall(vim.json.encode, obj)
      return ok and encoded or "{}"
    end
    if next(obj) == nil then
      if getmetatable(obj) == EMPTY_DICT_MT then
        return "{}"
      end
      return "[]"
    end
    local pad = string.rep(" ", (depth + 1) * indent)
    local close_pad = string.rep(" ", depth * indent)
    if is_array(obj) then
      local parts = {}
      for i = 1, #obj do
        parts[#parts + 1] = pad .. encode_pretty(obj[i], indent, depth + 1)
      end
      return "[\n" .. table.concat(parts, ",\n") .. "\n" .. close_pad .. "]"
    else
      local keys = {}
      for k in pairs(obj) do
        keys[#keys + 1] = k
      end
      table.sort(keys, function(a, b)
        return tostring(a) < tostring(b)
      end)
      local parts = {}
      for _, k in ipairs(keys) do
        local ks = tostring(k)
        local ok, ek = pcall(vim.json.encode, ks)
        parts[#parts + 1] = pad .. (ok and ek or string.format("%q", ks)) .. ": " .. encode_pretty(obj[k], indent, depth + 1)
      end
      return "{\n" .. table.concat(parts, ",\n") .. "\n" .. close_pad .. "}"
    end
  end
  return tostring(obj)
end

---@param obj any
---@return string
function M.pretty_json(obj)
  local ok, encoded = pcall(encode_pretty, obj, 2, 0)
  if not ok then
    local ok2, fallback = pcall(vim.json.encode, obj)
    if not ok2 then
      return tostring(obj)
    end
    return fallback
  end
  return encoded
end

---@param options? table[]
---@return table[]
function M.flatten_select_options(options)
  local flat = {}
  if type(options) ~= "table" then
    return flat
  end
  for _, item in ipairs(options) do
    if type(item) == "table" then
      if type(item.options) == "table" then
        local group_label = item.name or item.group
        for _, child in ipairs(item.options) do
          if type(child) == "table" then
            local copy = vim.deepcopy(child)
            if group_label and not copy._group then
              copy._group = tostring(group_label)
            end
            flat[#flat + 1] = copy
          end
        end
      else
        flat[#flat + 1] = item
      end
    end
  end
  return flat
end

local SUBCOMMAND_TOOLS = {
  git = true,
  npm = true,
  pnpm = true,
  yarn = true,
  bun = true,
  cargo = true,
  docker = true,
  podman = true,
  kubectl = true,
  helm = true,
  go = true,
  gh = true,
  agy = true,
  omarchy = true,
  systemctl = true,
  brew = true,
  uv = true,
  pip = true,
  pip3 = true,
  poetry = true,
  mise = true,
  nix = true,
  jj = true,
  hg = true,
  tmux = true,
  apt = true,
  ["apt-get"] = true,
  pacman = true,
  dnf = true,
  yum = true,
  apk = true,
  composer = true,
  dotnet = true,
  aws = true,
  gcloud = true,
  az = true,
  terraform = true,
  fly = true,
  supabase = true,
  claude = true,
  codex = true,
}

local EXACT_COMMANDS = {
  rm = true,
  rmdir = true,
  mv = true,
  cp = true,
  chmod = true,
  chown = true,
  dd = true,
  kill = true,
  pkill = true,
  killall = true,
  sh = true,
  bash = true,
  zsh = true,
  fish = true,
  dash = true,
  python = true,
  python3 = true,
  node = true,
  deno = true,
  ruby = true,
  perl = true,
  php = true,
  lua = true,
  curl = true,
  wget = true,
  ssh = true,
  scp = true,
  rsync = true,
  eval = true,
  exec = true,
  xargs = true,
}

local WRAPPER_COMMANDS = {
  sudo = true,
  env = true,
  timeout = true,
  nohup = true,
  nice = true,
}

local RUN_SUBCOMMAND_TOOLS = {
  npm = true,
  pnpm = true,
  yarn = true,
  bun = true,
}

---@param tok? string
---@return boolean
local function is_plain_subcommand(tok)
  return type(tok) == "string" and tok ~= "" and not tok:match("^%-") and tok:match("^[%w_%-.:]+$") ~= nil
end

---@param tok? string
---@return boolean
local function is_plain_executable(tok)
  return type(tok) == "string" and tok ~= "" and not tok:match("^%-") and tok:match("^[%w_%-./]+$") ~= nil
end

---@param cmd? string
---@return string? prefix
---@return boolean is_prefix
function M.extract_command_prefix(cmd)
  if type(cmd) ~= "string" then
    return nil, false
  end
  local trimmed = vim.trim(cmd)
  if trimmed == "" then
    return nil, false
  end
  -- Reject newlines or parentheses that would break rule wrappers like command(...).
  if trimmed:find("[\r\n%(%)]") then
    return nil, false
  end
  -- Shell chaining, redirection, pipelines, or variable/subshell expansion require exact match.
  if trimmed:find("[;&|<>`$]") then
    if #trimmed <= 120 then
      return trimmed, false
    end
    return nil, false
  end

  local tokens = vim.split(trimmed, "%s+", { trimempty = true })
  if #tokens == 0 then
    return nil, false
  end

  local first = tokens[1]
  local base = first:match("([^/]+)$") or first

  if EXACT_COMMANDS[base] then
    if #trimmed <= 120 then
      return trimmed, false
    end
    return nil, false
  end

  if base == "timeout" or base == "nice" then
    return nil, false
  end
  local function subcommand_prefix(tool, index)
    if not is_plain_subcommand(tokens[index]) then
      return nil, false
    end
    if RUN_SUBCOMMAND_TOOLS[tool] and tokens[index] == "run" then
      index = index + 1
      if not is_plain_subcommand(tokens[index]) then
        return nil, false
      end
    end
    return table.concat(tokens, " ", 1, index), true
  end
  if WRAPPER_COMMANDS[base] then
    local second = tokens[2]
    if is_plain_executable(second) then
      local sbase = second:match("([^/]+)$") or second
      if EXACT_COMMANDS[sbase] then
        if #trimmed <= 120 then
          return trimmed, false
        end
        return nil, false
      end
      if WRAPPER_COMMANDS[sbase] then
        return nil, false
      end
      if SUBCOMMAND_TOOLS[sbase] then
        return subcommand_prefix(sbase, 3)
      end
      return first .. " " .. second, true
    end
    if #trimmed <= 120 then
      return trimmed, false
    end
    return nil, false
  end

  if SUBCOMMAND_TOOLS[base] then
    return subcommand_prefix(base, 2)
  end

  if is_plain_executable(first) then
    return first, true
  end

  if #trimmed <= 120 then
    return trimmed, false
  end
  return nil, false
end

---Names of what the user can define by name in the configuration: commands, workflows and roles.
---@param defs table<any, any>?
---@return string[] names sorted
---@return string[] invalid what is wrong with each entry that is left out; `false` only disables a default
function M.definition_names(defs)
  local names, invalid = {}, {}
  for name, def in pairs(defs or {}) do
    if type(name) ~= "string" then
      invalid[#invalid + 1] = string.format("[%s] has no name; write it as name = { ... }", tostring(name))
    elseif type(def) == "table" then
      names[#names + 1] = name
    elseif def ~= false then
      invalid[#invalid + 1] = string.format("%s has to be a table or false, not a %s", name, type(def))
    end
  end
  table.sort(names)
  table.sort(invalid)
  return names, invalid
end

return M
