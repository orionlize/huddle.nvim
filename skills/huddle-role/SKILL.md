---
name: huddle-role
description: Create, customize, validate, and test custom huddle.nvim agent roles for channels and workflows. Use when the user wants to add, edit, disable, or troubleshoot a role in huddle.nvim.
argument-hint: [role-goal]
---

# Building `huddle.nvim` Roles

Use this skill whenever the user wants to create a new custom role (`opts.roles.<name>`), customize or disable a built-in `huddle.nvim` role, configure per-provider role settings, or troubleshoot role validation and permissions.

## Procedure

### 1. Clarify the Role

From the user's request, identify:
- **Role name**: short, lowercase, matching `^[%w_\128-\255][%w_%-\128-\255]*$` (letters, digits, `_`, `-`; starts with a letter/digit/`_`; no spaces or `:`) so `/add <provider> role:<name>` accepts it.
- **Purpose & instructions**: concrete behavioral guidance injected on every turn (scope, constraints, verification expectations, output format).
- **Permission level**:
  - `"read-only"`: no file edits without approval (sandboxed on `codex`, `manual` on `claude`, instruction-only on `agy`); read-only requests are auto-allowed (`auto_allow_reads = true`).
  - `"edit"`: edits workspace files without asking; `claude` and `agy` still ask for shell commands per their permission rules, while `codex` runs commands inside its `workspace-write` sandbox without asking and asks only to leave it.
  - Omitted (`nil`): keeps each provider's default permission mode (`claude` `auto`, `agy` `auto`, `codex` `workspace-write` with `on-request`), so none prompts before every command. For commands that need manual approval, override per provider (for example `providers = { claude = { permission_mode = "manual" } }`).
- **Provider / model / effort preferences** (if any):
  - Default `provider` (used by workflow steps with this role, and scopes a top-level `model`).
  - Single-provider `model` vs. multi-provider `providers.<adapter>.model`.
  - `effort` level (e.g. `"low"`, `"medium"`, `"high"`).

If the goal is clear enough to draft, propose and implement a concise, focused role right away rather than over-questioning. Only ask clarifying questions when a key decision (such as read-only vs. editable/command access, or which Neovim config file to edit) is ambiguous.

### 2. Inspect the User's `huddle.nvim` Configuration

Before writing code, locate where `huddle.nvim` is configured:
1. Check Neovim config directories (`~/.config/nvim`, `$XDG_CONFIG_HOME/nvim`) with `rg -n "huddle" ~/.config/nvim` (or inspect `lua/huddle/config.lua` if editing the `huddle.nvim` plugin repository itself).
2. Read the user's existing `opts.providers`, `opts.default_provider`, `opts.review_provider`, `opts.roles`, and `opts.workflows` so you:
   - Only reference configured provider names (`agy`, `claude`, `codex`, or custom aliases) in `role.provider`.
   - Reuse or tweak built-in roles when they already fit:
     - Read-only (`permission = "read-only"`): `researcher`, `critic`, `reviewer`, `planner`, `investigator`.
     - Default permission: `developer` (instructions only).
   - Remember that `setup()` deep-merges `opts.roles` with the defaults (`vim.tbl_deep_extend("force", ...)`). Customizing an existing built-in role preserves its unspecified fields; set a field to `false` to clear an inherited value (`permission = false`, `instructions = false`, `provider = false`, `model = false`, `effort = false`, `providers = { claude = false }`), or set `<name> = false` to disable a built-in role completely.
   - Check the `lazy.nvim` spec shape: if the spec uses `opts = function(_, opts) ... end`, add to `opts.roles` inside that function rather than adding a second `opts` key, and never `require("huddle.*")` at the top level of a `lazy.nvim` plugin spec file.

### 3. Author the Role (`opts.roles.<name>`)

#### Role Schema

```lua
opts = {
  roles = {
    my_role = {
      instructions = "Concise instructions included on every turn.", -- string | false
      permission = "read-only", -- "read-only" | "edit" | false (omit to keep provider defaults)
      provider = "agy",         -- configured provider name | false (default provider for workflow steps)
      model = nil,              -- non-empty string | false (only pair with one provider; prefer `providers`)
      effort = "medium",        -- non-empty string | false
      providers = {             -- per-adapter or per-provider ProviderConfig overrides (or false to clear)
        claude = { model = "opus" },
        codex = { model = "gpt-5.4" },
        agy = { mode = "default" },
      },
    },
    -- Tweak a built-in role without rewriting its instructions:
    reviewer = { effort = "high" },
    -- Clear an inherited field on a built-in role:
    planner = { permission = false },
    -- Disable a built-in role (make sure no enabled workflow still uses it; `design` uses this one):
    critic = false,
  },
}
```

#### Field Rules (`roles.get()`)

| Field | Type | Rules & Behavior |
| --- | --- | --- |
| `instructions` | `string \| false` | Trimmed and appended to every turn's prompt after `Your role in this channel is "<name>".` (and the read-only line if `permission == "read-only"`). `false` clears an inherited default. |
| `permission` | `"read-only" \| "edit" \| false` | Applies adapter-specific permission presets from `roles.PERMISSIONS`. Omit (`nil`) to keep provider defaults; `false` clears an inherited permission. Any other value fails validation. |
| `provider` | `string \| false` | Must match a key in `opts.providers`. Sets the default provider for **workflow steps** using this role and scopes a top-level `model` to that provider. Does **not** auto-select the provider in `/add <provider> role:<name>`. |
| `model` | `string \| false` | Non-empty string (empty string `""` fails validation). Ignored automatically if `role.provider` is set and differs from the actual provider; for multi-provider roles, prefer `providers.<adapter>.model`. |
| `effort` | `string \| false` | Non-empty string (empty string `""` fails validation), e.g. `"low"`, `"medium"`, `"high"`. |
| `providers` | `table<string, ProviderConfig \| false>` | Per-adapter (`agy`, `claude`, `codex`) or per-provider-alias settings (such as `model`, `effort`, `mode`, `permission_mode`, `sandbox`, `approval_policy`, `auto_allow_reads`, `agent`, `add_dirs`). `false` clears an inherited entry. |

#### Permission Presets & Read-Only Caveats

| `permission` | `claude` | `codex` | `agy` |
| --- | --- | --- | --- |
| `"read-only"` | `permission_mode = "manual"`, `auto_allow_reads = true` | `initial_mode = "read-only"`, `sandbox = "read-only"`, `approval_policy = "on-request"`, `auto_allow_reads = true` | `mode = "default"`, `dangerously_skip_permissions = false`, `auto_allow_reads = true` |
| `"edit"` | `permission_mode = "acceptEdits"` | `initial_mode = "workspace-write"`, `sandbox = "workspace-write"`, `approval_policy = "on-request"` | `mode = "accept-edits"`, `dangerously_skip_permissions = false` |

- **Read-only enforcement caveat**: only `codex` enforces `"read-only"` with a sandbox. `claude` asks before editing in `manual` mode (unless user rules allow it), and `agy` is instruction-only (`default` mode can still edit files without prompting). For strict read-only roles, prefer `codex` or `claude`.
- **`auto_allow_reads`**: applies only to permission requests the CLI sends. On `claude` and `agy`, `"read-only"` auto-allows read-only web tools and simple read-only shell commands (`rg`, `cat`, `git diff`, `curl -s` to public hosts, and safe pipes of them) while scripts, mutating commands, files outside the project, `git` in another directory, searches that follow links, local addresses, and `curl -L` still ask, and setting `auto_allow_reads = false` makes those reads ask too. On `codex`, local reads and scripts run inside the `read-only` sandbox without prompting, and `codex` asks only to leave its sandbox (such as for network commands like `curl`); `auto_allow_reads` only governs those escalated requests (`providers = { claude = { auto_allow_reads = false }, agy = { auto_allow_reads = false }, codex = { auto_allow_reads = false } }`).

#### Settings Precedence (`roles.apply()`)

When an agent starts with a role, settings merge from lowest to highest priority:
1. Base provider config (`opts.providers.<provider>`)
2. Role top-level `model` (only when `role.provider` is unset or equals `<provider>`) and `effort`
3. Role `permission` preset for the provider's adapter
4. `role.providers.<adapter>`
5. `role.providers.<provider>` (exact provider alias match)
6. Per-agent overrides from `/add <provider> role:<name> model:<m> effort:<e>` or workflow step/agent `model` & `effort`

#### How `role.provider` Interacts with Channels vs. Workflows

- **Channel `/add`**: you always specify the provider explicitly (e.g. `/add codex:cr role:reviewer`). `role.provider` does not pick the provider for `/add`, though it prevents a single-provider `role.model` from leaking to other providers.
- **Workflow `/workflow`**: when a step has `role = "<name>"` and no explicit CLI, `workflow.agents`, or step `provider`:
  - If the role sets both `provider` and `model` (and the step sets no `model`), `role.provider` wins even over `workflow.provider`.
  - Otherwise: `workflow.provider` (unless `false`) → `role.provider` → `review_provider` (if `permission == "read-only"`) or `default_provider`.

#### Runtime Lifecycle Notes

- Role prompts are re-injected on **every turn** so long sessions do not lose their role instructions.
- An agent's role is fixed once started; to change roles, add a new agent.
- Removing or disabling a role that an existing channel topic still references causes that topic to fail cleanly (`Failed: there is no role <name>`) instead of starting without its restrictions.

#### Pitfalls

Rejected by `roles.get()`:
- Setting `permission` to anything other than `"read-only"`, `"edit"`, `false`, or `nil`.
- Setting `provider` to a name not defined in `opts.providers`.
- Passing a non-string `instructions`, or an empty/non-string `model` or `effort`.
- Passing a non-table `providers`, or a non-table/non-`false` entry inside `providers.<name>`.

Not caught by `roles.get()`:
- Naming a role with spaces, `:`, `/`, or leading `-`: `roles.get()` accepts it, but `/add ... role:<name>` rejects anything not matching `^[%w_\128-\255][%w_%-\128-\255]*$`.
- Putting a provider-specific `model` at the top level without `provider`: passes `roles.get()`, and `roles.apply()` sends that model to every provider (failing on incompatible providers); use `providers = { claude = { model = ... }, codex = { model = ... } }` instead.
- Disabling a built-in role (`researcher`, `critic`, `reviewer`, `planner`, `investigator`, `developer`) that an enabled built-in workflow still uses: only `:checkhealth huddle` or running that workflow catches it.

### 4. Ready-to-Adapt Templates

#### A. Customize or Disable a Built-in Role

```lua
opts = {
  roles = {
    reviewer = {
      effort = "high",
      providers = {
        claude = { model = "opus" },
      },
    },
    critic = false, -- used by the built-in `design` workflow, so disable that too
  },
  workflows = { design = false },
}
```

#### B. Read-Only Specialist Role (Multi-Provider)

```lua
opts = {
  roles = {
    architect = {
      permission = "read-only",
      provider = "claude",
      effort = "high",
      instructions = "Design before coding without changing files. Inspect the existing codebase, compare concrete trade-offs, name the files affected, and end with one clear recommendation.",
      providers = {
        claude = { model = "opus" },
        codex = { model = "gpt-5.4" },
      },
    },
  },
}
```

#### C. Workspace-Editing Role

```lua
opts = {
  roles = {
    docs = {
      permission = "edit",
      instructions = "Update documentation to match the actual implementation. Edit only documentation files, verify every command, option, and path against the code, and summarize what changed.",
    },
  },
}
```

#### D. Provider-Pinned Task Role (Shell Commands Needed)

When a role needs shell commands (such as release scripts or deployment checks), omit `permission = "read-only"` so it uses the provider's default mode (`claude` `auto`, `agy` `auto`, `codex` `workspace-write` — none asks before every command; if you want manual command approval on `claude`, add `providers = { claude = { permission_mode = "manual" } }`):

```lua
opts = {
  roles = {
    release = {
      provider = "agy",
      instructions = "Prepare a release checklist and changelog entry. Inspect recent commits since the last tag, verify version files and tests, never tag or push without explicit approval, and report the proposed version, changelog, and remaining steps.",
    },
  },
}
```

> If the user also wants a `/workflow` command that runs this role automatically with `role.provider` (for example `/workflow commit ...`), use the `huddle-workflow` skill to wire up a workflow step referencing `role = "<name>"`.

### 5. Validate and Hand Off

After editing the configuration:
1. Validate the role definition with headless Neovim when possible:
   - Check `require("huddle.roles").get("<name>")` returns the role table and `nil` error.
   - Check `require("huddle.roles").apply("<provider>", require("huddle.config").options.providers["<provider>"], { role = "<name>" })` resolves expected permissions/model/effort.
   - Check `require("huddle.roles").prompt("<name>")` renders the expected role prompt.
2. Tell the user to **restart Neovim** to load the new configuration, since the running instance keeps the old `setup()` options (`roles.get()` does not hot-reload). Unfinished channel tasks are paused by a restart and continue with `/retry`.
3. After restarting, tell the user to run `:checkhealth huddle` to verify all configured roles and workflows.
4. Give the exact usage examples:
   - Add an agent with the role in a channel: `/add <provider>:<agent> role:<name> <task>` (or `/add <provider> role:<name>`)
   - Override model/effort for one agent: `/add <provider>:<agent> role:<name> effort:high`
   - Reference in a workflow step: `{ agent = "<agent>", role = "<name>", prompt = "..." }`
