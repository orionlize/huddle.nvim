local M = {}

---@class huddle.ProviderConfig
---@field adapter? "agy"|"claude"|"codex"
---@field cmd? string[]
---@field args? string[]
---@field env? table<string, string>
---@field cwd? string
---@field auth_hint? string
---@field model? string
---@field effort? string
---@field chosen_options? huddle.AgentOptions set for an agent of a channel whose `/add` has `model:`, `effort:`, or `role:`
---@field mode? string
---@field initial_mode? string
---@field permission_mode? string
---@field approval_policy? string
---@field sandbox? boolean|"read-only"|"workspace-write"|"danger-full-access"
---@field dangerously_skip_permissions? boolean
---@field settings_path? string
---@field agent? string
---@field add_dirs? string[]

---What an agent that is added with `role:` does in a channel.
---@class huddle.RoleConfig
---@field instructions? string part of every prompt of the agent
---@field permission? "read-only"|"edit" what it may do without asking; the provider's settings apply without it
---@field model? string only for roles that are used with one provider; see `providers`
---@field effort? string
---@field providers? table<string, huddle.ProviderConfig> settings by provider or adapter, which come before the fields above

---@class huddle.KeymapsConfig
---@field send string|false
---@field send_insert string|false
---@field focus_prompt string|false
---@field toggle_block string|false
---@field cancel string|false
---@field allow_once string|false
---@field allow_always string|false
---@field reject string|false
---@field reject_reason string|false
---@field approve_select string|false
---@field select_config string|false
---@field stop string|false
---@field handoff string|false
---@field review string|false
---@field quote string|false
---@field changed_files string|false
---@field tool_output string|false
---@field edit_message string|false
---@field send_now string|false
---@field recall string|false
---@field retry string|false
---@field tasks string|false
---@field reply_thread string|false
---@field focus_topic string|false
---@field mention_topic string|false
---@field refer_answer string|false
---@field next_prompt string|false
---@field prev_prompt string|false
---@field next_change string|false
---@field prev_change string|false
---@field next_error string|false
---@field prev_error string|false

---@class huddle.CompletionConfig
---@field enabled boolean
---@field blink boolean
---@field max_files integer
---@field file_cache_ttl_ms integer
---@field include_hidden boolean
---@field ignore_dirs string[]

---@class huddle.Config
---@field default_provider string
---@field review_provider string|false provider for the `review` key; false asks each time
---@field providers table<string, huddle.ProviderConfig>
---@field roles table<string, huddle.RoleConfig|false> by name; false takes out a default one
---@field request_timeout_ms integer
---@field render_throttle_ms integer
---@field max_tool_output_lines integer
---@field max_tool_output_chars integer
---@field expand_thoughts boolean
---@field expand_tools boolean
---@field auto_prompt_questions boolean
---@field auto_prompt_permissions boolean
---@field notify_turn_end boolean notify when a turn ends in a chat that is not visible
---@field winbar boolean
---@field avatars table<string, string> icon in titles: `user`, a provider or adapter name, or `agent` for all others
---@field log_file? string
---@field completion huddle.CompletionConfig
---@field keymaps huddle.KeymapsConfig

---@type huddle.Config
M.defaults = {
  default_provider = "agy",
  review_provider = "claude",
  providers = {
    agy = {
      adapter = "agy",
    },
    claude = {
      adapter = "claude",
    },
    codex = {
      adapter = "codex",
    },
  },
  roles = {
    reviewer = {
      permission = "read-only",
      instructions = "Review the work of the others against the code itself, not only their reports. List concrete problems first, most severe first, each with file:line and why it is wrong. Say what you could not verify. If you find no real problem, say so plainly.",
    },
    developer = {
      instructions = "Implement what the user asks for, in the style of the code that is there. Run the tests that cover your change. End with what you changed, why, and what is still open.",
    },
    tester = {
      instructions = "Test the work of the others: run the existing tests, and add tests for behavior that has none. Change only test code. If you find a bug, report how to reproduce it instead of fixing it.",
    },
  },
  request_timeout_ms = 60000,
  render_throttle_ms = 32,
  max_tool_output_lines = 40,
  max_tool_output_chars = 4000,
  expand_thoughts = false,
  expand_tools = false,
  auto_prompt_questions = true,
  auto_prompt_permissions = true,
  notify_turn_end = true,
  winbar = true,
  avatars = {
    user = "\u{f007}", -- Nerd Font
    agy = "✦",
    claude = "✻",
    codex = "⬢",
    agent = "●",
  },
  log_file = nil,
  completion = {
    enabled = true,
    blink = true,
    max_files = 5000,
    file_cache_ttl_ms = 10000,
    include_hidden = false,
    ignore_dirs = { ".git", "node_modules", ".venv", "__pycache__", "target", "dist", "build" },
  },
  keymaps = {
    send = "<CR>",
    send_insert = "<C-s>",
    focus_prompt = "i",
    toggle_block = "za",
    cancel = "<C-c>",
    allow_once = false,
    allow_always = false,
    reject = false,
    reject_reason = false,
    approve_select = "<localleader>p",
    select_config = "<localleader>c",
    stop = "<localleader>s",
    handoff = "<localleader>h",
    review = "<localleader>v",
    quote = "<localleader>q",
    changed_files = "<localleader>f",
    tool_output = "<localleader>o",
    edit_message = "<localleader>e",
    send_now = "<localleader>i",
    recall = "<localleader>u",
    retry = "<localleader>r",
    tasks = "<localleader>t",
    reply_thread = "<localleader>a",
    focus_topic = "<localleader>z",
    mention_topic = "@",
    refer_answer = "#",
    next_prompt = "]]",
    prev_prompt = "[[",
    next_change = "]c",
    prev_change = "[c",
    next_error = "]e",
    prev_error = "[e",
  },
}

---@type huddle.Config
M.options = vim.deepcopy(M.defaults)

---@param opts? table
---@return huddle.Config
function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

---@param name? string
---@return string, huddle.ProviderConfig?
function M.get_provider(name)
  local provider_name = name
  if not provider_name or provider_name == "" then
    provider_name = M.options.default_provider
  end
  return provider_name, M.options.providers[provider_name]
end

---@return string[]
function M.provider_names()
  local names = vim.tbl_keys(M.options.providers)
  table.sort(names)
  return names
end

return M
