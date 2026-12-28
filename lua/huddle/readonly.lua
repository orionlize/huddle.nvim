---Which requests of an agent with read-only access are answered without the user (`auto_allow_reads`).
---Anything that is not known to only read is still asked for.
local M = {}

---@param list string[]
---@return table<string, true>
local function set(list)
  local out = {}
  for _, item in ipairs(list) do
    out[item] = true
  end
  return out
end

local WEB_TOOLS = set({ "WebSearch", "WebFetch", "search_web", "read_url", "read_url_content", "fetch_url" })

---@param text string
---@param at integer where the quote opens
---@return string? inner, integer? after nil if it has expansions or line breaks, or does not end
local function quoted(text, at)
  local quote, inner, i = text:sub(at, at), {}, at + 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == quote then
      return table.concat(inner), i + 1
    elseif quote == '"' and c == "\\" and text:match('^[\\"$`]', i + 1) then
      i = i + 1
      c = text:sub(i, i)
    elseif c:match("[\r\n]") or (quote == '"' and c:match("[$`\\!]")) then
      return nil
    end
    inner[#inner + 1] = c
    i = i + 1
  end
end

---Split a command line into its commands and their words. Only what is certain to mean the same to the shell is taken.
---@param text string
---@return string[][]? commands nil if it has expansions, redirections to files, or other syntax
local function split(text)
  local commands, words, word = {}, {}, nil
  local function end_word()
    words[#words + 1], word = word, nil
  end
  local i = 1
  while i <= #text do
    local c, rest = text:sub(i, i), text:sub(i)
    local quiet = not word and (rest:match("^2?>%s?/dev/null%f[%s;|&%z]") or rest:match("^2>&1%f[%s;|&%z]"))
    local operator = rest:match("^&&") or rest:match("^||") or rest:match("^[|;]")
    if quiet then
      i = i + #quiet
    elseif operator then
      end_word()
      if #words == 0 then
        return nil
      end
      commands[#commands + 1], words = words, {}
      i = i + #operator
    elseif c == " " or c == "\t" then
      end_word()
      i = i + 1
    elseif c == "'" or c == '"' then
      local inner, after = quoted(text, i)
      if not inner then
        return nil
      end
      word = (word or "") .. inner
      i = after
    elseif c == "\\" and rest:match("^\\[%p ]") then
      word = (word or "") .. text:sub(i + 1, i + 1)
      i = i + 2
    elseif c:match("[%w_./:=,@%%+-]") or (c == "?" and word and word:match("^https?://")) then
      word = (word or "") .. c
      i = i + 1
    else
      return nil
    end
  end
  end_word()
  if #words > 0 then
    commands[#commands + 1] = words
  end
  return #commands > 0 and commands or nil
end

---@param url string
---@return boolean is_public not a service on this computer or in the local network, as far as the name shows it
local function is_public_url(url)
  local host, after = url:lower():match("^https?://([%w.-]+)(.?)")
  if not host or not after:match("^[/:?#]?$") or not host:match("%.%a[%w-]*$") then
    return false
  end
  return not vim.iter({ "localhost", "local", "internal", "lan", "home", "arpa" }):any(function(suffix)
    return vim.endswith(host, "." .. suffix)
  end)
end

local CURL_FLAGS = set({ "--silent", "--show-error", "--location", "--fail", "--head", "--compressed" })
local CURL_VALUES = set({ "-m", "--max-time", "--connect-timeout", "--retry", "-A", "--user-agent" })

---@param args string[]
---@return boolean
local function curl_reads(args)
  local i, urls = 1, 0
  while i <= #args do
    local arg = args[i]
    if arg == "-H" or arg == "--header" then
      -- Others could send something along, or read a file (`@name`).
      i = i + 1
      if not (args[i] or ""):match("^[Aa]ccept[%a-]*: ") then
        return false
      end
    elseif CURL_VALUES[arg] then
      i = i + 1
      if not args[i] then
        return false
      end
    elseif is_public_url(arg) then
      urls = urls + 1
    elseif not CURL_FLAGS[arg] and not arg:match("^%-[sSLfI]+$") then
      return false
    end
    i = i + 1
  end
  return urls > 0
end

---Whether a script for sed has only `s/a/b/g` and `1,20p`, separated by `;`. Others can write files (`w`) or run commands (`e`).
---@param script string
---@return boolean
local function is_sed_print(script)
  local at = 1
  while true do
    local after = script:match("^%d+,?%d*p()", at)
    if not after and script:match("^s/", at) then
      after = at + 2
      for _ = 1, 2 do
        -- An escaped slash does not end the part.
        while script:match("^[^/]", after) do
          after = after + (script:sub(after, after) == "\\" and 2 or 1)
        end
        after = after + 1
      end
      after = after <= #script + 1 and script:match("^[gI]*()", after) or nil
    end
    if not after then
      return false
    elseif after > #script then
      return true
    end
    at = script:match("^%s*;%s*()", after)
    if not at then
      return false
    end
  end
end

---@param args string[]
---@return boolean
local function sed_reads(args)
  local has_script = false
  for _, arg in ipairs(args) do
    if not has_script and not arg:match("^%-") then
      if not is_sed_print(arg) then
        return false
      end
      has_script = true
    elseif arg:match("^%-") and not arg:match("^%-[nEr]+$") then
      return false
    end
  end
  return has_script
end

local GIT_COMMANDS = set({ "status", "diff", "log", "show" })

---@param args string[]
---@return boolean
local function git_reads(args)
  return GIT_COMMANDS[args[1]] == true
    and not vim.iter(args):any(function(arg)
      -- `--output` and `--ext-diff`; git also takes the start of an option.
      return arg:match("^%-%-o") ~= nil or arg:match("^%-%-e") ~= nil
    end)
end

---@param args string[]
---@return boolean
local function rg_reads(args)
  return not vim.iter(args):any(function(arg)
    return arg:match("^%-%-pre") ~= nil or arg:match("^%-%-hostname%-bin") ~= nil
  end)
end

local SHELLS = set({ "bash", "/bin/bash", "/usr/bin/bash", "sh", "/bin/sh", "/usr/bin/sh", "zsh", "/bin/zsh", "/usr/bin/zsh" })

local function always()
  return true
end

---@type table<string, fun(args: string[]): boolean>
local COMMANDS = {
  cat = always,
  curl = curl_reads,
  cut = always,
  git = git_reads,
  grep = always,
  head = always,
  jq = always,
  ls = always,
  pwd = always,
  rg = rg_reads,
  sed = sed_reads,
  tail = always,
  tr = always,
  wc = always,
}

---@param text any
---@return boolean
function M.command(text)
  local commands = type(text) == "string" and split(vim.trim(text))
  return commands and vim.iter(commands):all(function(words)
    local reads = COMMANDS[words[1]]
    return reads ~= nil and reads(vim.list_slice(words, 2))
  end) or false
end

---@param text any as codex shows it, such as `/bin/bash -lc 'git status'`
---@return boolean
function M.shell_command(text)
  local commands = type(text) == "string" and split(vim.trim(text)) or {}
  local words = commands[1] or {}
  if #commands == 1 and #words == 3 and SHELLS[words[1]] and (words[2] == "-lc" or words[2] == "-c") then
    return M.command(words[3])
  end
  return M.command(text)
end

---@param name any name of the tool
---@param input any
---@return boolean
function M.request(name, input)
  if WEB_TOOLS[name] then
    return true
  end
  input = type(input) == "table" and input or {}
  if name == "Bash" then
    return not input.dangerouslyDisableSandbox and M.command(input.command)
  elseif name == "run_command" then
    return not input.BypassSandbox and M.command(input.CommandLine)
  end
  return false
end

return M
