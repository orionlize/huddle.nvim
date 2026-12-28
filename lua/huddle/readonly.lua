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

local WEB_SEARCHES = set({ "WebSearch", "search_web" })
local WEB_PAGES = set({ "WebFetch", "read_url", "read_url_content", "fetch_url" })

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

---@param url any
---@return boolean is_public not a service on this computer or in the local network, as far as the name shows it
local function is_public_url(url)
  -- Nothing but a host and a port: `http://a.org:x@127.0.0.1/` goes to what is after the `@`.
  local authority = type(url) == "string" and url:lower():match("^https?://([^/?#]*)") or ""
  local host = authority:match("^[%w.-]+$") or authority:match("^([%w.-]+):%d+$")
  if not host or not host:match("%.%a[%w-]*$") then
    return false
  end
  return not vim.iter({ "localhost", "local", "internal", "lan", "home", "arpa" }):any(function(suffix)
    return vim.endswith(host, "." .. suffix)
  end)
end

---@param path string
---@param root string without links, as `cwd`
---@param cwd string
---@return boolean
local function is_inside(path, root, cwd)
  path = vim.startswith(path, "/") and path or cwd .. "/" .. path
  -- Links count as what they point to.
  path = vim.uv.fs_realpath(path) or vim.fs.normalize(path, { expand_env = false })
  return path == root or vim.startswith(path, (root:gsub("/$", "")) .. "/")
end

---Whether no word can be a file outside the project. It is not known which words are files, so patterns such as `/x` count too.
---@param args string[]
---@param root string
---@param cwd string
---@return boolean
local function stays_inside(args, root, cwd)
  return vim.iter(args):all(function(arg)
    if not vim.startswith(arg, "-") then
      return is_inside(arg, root, cwd)
    end
    -- The value of an option can be a part of it: `-f/x`, `-f../x`, `--file=x`.
    local value = arg:match("^%-%-[%w-]+=(.*)$") or arg:match("^%-%w*(/.+)$") or arg:match("^%-%w(.+)$")
    return not arg:find("../", 1, true) and (not value or is_inside(value, root, cwd))
  end)
end

-- Not `--location`: a public page can lead to a local address.
local CURL_FLAGS = set({ "--silent", "--show-error", "--fail", "--head", "--compressed" })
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
    elseif not CURL_FLAGS[arg] and not arg:match("^%-[sSfI]+$") then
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
      for part = 1, 2 do
        -- An escaped slash does not end the part.
        while script:match("^[^/]", after) do
          local char = script:sub(after, after)
          if part == 1 and char == "[" then
            -- A slash in a bracket expression is not a delimiter. Accept only simple classes.
            after = script:match("^%[%^?()", after)
            after = script:match("^[^%[%]/\\]+%]()", after)
            if not after then
              return false
            end
          else
            after = after + (char == "\\" and 2 or 1)
          end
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
    -- `-L` follows links out of the project. The file of an `f` behind other letters would not be checked.
    local flags = arg:match("^%-([^-eg][^eg]*)") or ""
    return flags:match("L") ~= nil
      or flags:match(".f") ~= nil
      or arg:match("^%-%-in0?$") ~= nil
      or arg:match("^%-%-in0?=") ~= nil
      or arg:match("^%-%-follow") ~= nil
      or arg:match("^%-%-pre") ~= nil
      or arg:match("^%-%-hostname%-bin") ~= nil
  end)
end

-- Not `--dereference-recursive`, which follows links, nor what only ugrep has: it can run programs (`--filter`, `--pager`)
-- and write files (`--save-config`). GNU grep also takes the start of an option, so only whole names count.
local GREP_OPTIONS = set({
  "after-context", "basic-regexp", "before-context", "byte-offset", "color", "colour", "context", "count", "exclude",
  "exclude-dir", "extended-regexp", "file", "files-with-matches", "files-without-match", "fixed-strings", "ignore-case",
  "include", "invert-match", "line-number", "line-regexp", "max-count", "no-filename", "no-messages", "null",
  "only-matching", "perl-regexp", "quiet", "recursive", "regexp", "silent", "text", "with-filename", "word-regexp",
})

---@param args string[]
---@return boolean
local function grep_reads(args)
  return vim.iter(args):all(function(arg)
    if arg:match("^%-%-.") then
      return GREP_OPTIONS[arg:match("^%-%-([^=]*)")] == true
    end
    -- `-R`, and `-S` and `-d` of ugrep, follow links; `-Q` of ugrep is interactive. For `f` see `rg_reads`.
    local flags = arg:match("^%-([^e]*)") or ""
    return not flags:match("[RSQd]") and not flags:match(".f")
  end)
end

---@param args string[]
---@return boolean
local function ls_reads(args)
  return not vim.iter(args):any(function(arg)
    -- With `-R` it lists what links point to.
    return arg:match("^%-%w*L") ~= nil or arg:match("^%-%-d") ~= nil
  end)
end

---@param args string[]
---@return boolean
local function jq_reads(args)
  return not vim.iter(args):any(function(arg)
    -- The environment can have keys and tokens; modules and program files can read it too.
    return arg:match("%f[%w_]env%f[^%w_]") ~= nil
      or arg:match("%f[%w_]ENV%f[^%w_]") ~= nil
      or arg:match("%f[%w_]import%f[^%w_]") ~= nil
      or arg:match("%f[%w_]include%f[^%w_]") ~= nil
      or arg:match("^%-%a*f") ~= nil
      or arg:match("^%-%-from%-file") ~= nil
  end)
end

-- Not `--files0-from`, whose list can name files outside the project. GNU wc also takes the start of an option, so only
-- whole names count.
local WC_OPTIONS = set({ "--bytes", "--chars", "--lines", "--max-line-length", "--words" })

---@param args string[]
---@return boolean
local function wc_reads(args)
  return vim.iter(args):all(function(arg)
    return not arg:match("^%-%-") or WC_OPTIONS[arg] == true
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
  grep = grep_reads,
  head = always,
  jq = jq_reads,
  ls = ls_reads,
  pwd = always,
  rg = rg_reads,
  sed = sed_reads,
  tail = always,
  tr = always,
  wc = wc_reads,
}

-- Their words are never files.
local NO_FILES = set({ "curl", "pwd", "tr" })

---@param text any
---@param root string directory of the session; files outside it are asked for
---@param cwd? any where the command runs, if the request says so
---@return boolean
function M.command(text, root, cwd)
  if cwd == nil or cwd == vim.NIL or cwd == "" then
    cwd = root
  elseif type(cwd) ~= "string" then
    return false
  end
  cwd = vim.uv.fs_realpath(vim.startswith(cwd, "/") and cwd or root .. "/" .. cwd)
  root = vim.uv.fs_realpath(root)
  if not cwd or not root or not is_inside(cwd, root, root) then
    return false
  end
  local commands = type(text) == "string" and split(vim.trim(text))
  return commands and vim.iter(commands):all(function(words)
    local name, args = words[1], vim.list_slice(words, 2)
    local reads = COMMANDS[name]
    return reads ~= nil
      and reads(args)
      -- The settings of a repository can make git run programs, so only that of the session is trusted.
      and (name ~= "git" or cwd == root)
      and (NO_FILES[name] or stays_inside(args, root, cwd))
  end) or false
end

---@param text any as codex shows it, such as `/bin/bash -lc 'git status'`
---@param root string
---@param cwd? any
---@return boolean
function M.shell_command(text, root, cwd)
  local commands = type(text) == "string" and split(vim.trim(text)) or {}
  local words = commands[1] or {}
  if #commands == 1 and #words == 3 and SHELLS[words[1]] and (words[2] == "-lc" or words[2] == "-c") then
    return M.command(words[3], root, cwd)
  end
  return M.command(text, root, cwd)
end

---@param name any name of the tool
---@param input any
---@param root string directory of the session
---@param cwd? any where its shell is, if the request does not say so itself; `false` if that is not known
---@return boolean
function M.request(name, input, root, cwd)
  input = type(input) == "table" and input or {}
  if WEB_SEARCHES[name] then
    return true
  elseif WEB_PAGES[name] then
    local url = input.url or input.Url
    return is_public_url(url) and (input.url == nil or input.Url == nil or input.url == input.Url)
  elseif name == "Bash" then
    return not input.dangerouslyDisableSandbox and M.command(input.command, root, cwd)
  elseif name == "run_command" then
    return not input.BypassSandbox and M.command(input.CommandLine, root, input.Cwd)
  end
  return false
end

return M
