---
name: huddle-workflow
description: Design, configure, validate, and test custom huddle.nvim workflows and roles for multi-agent Neovim channels. Use when the user wants to create, customize, or troubleshoot a /workflow pipeline in huddle.nvim.
argument-hint: [workflow-goal]
---

# Building `huddle.nvim` Workflows

Use this skill whenever the user wants to create a new `/workflow <name> <goal>` pipeline, customize a built-in `huddle.nvim` workflow, add custom agent roles, or troubleshoot a workflow definition.

## Procedure

### 1. Clarify the Workflow Shape

From the user's request, identify:
- **Workflow name** (short, lowercase; never `stats`, which shadows `/workflow stats`).
- **Stages & topology**:
  - Linear chain (`a → b → c`)
  - Conditional gate / loop (`verdicts` + `when`, e.g. `dev → reviewer → dev`)
  - Parallel fan-out + fan-in (`a, b, c → verifier` with `after = { "a", "b", "c" }` and `tolerant = true`)
  - Deterministic Lua pipeline (`input` / `output` hooks)
- **Permissions**: which stages edit files vs. read-only review/research/planning.
- **Result**: which step(s) produce the final `#r` **Workflow Summary** (`result = true`), or whether a final `summary = {}` step should synthesize all answers.
- **Provider / model / effort preferences** (if any).

If the goal is clear enough to draft, propose and implement a concise, minimal workflow right away rather than over-questioning. Only ask clarifying questions when a key decision (such as read-only vs. auto-edit, or target config file) is ambiguous.

### 2. Inspect the User's `huddle.nvim` Configuration

Before writing code, locate where `huddle.nvim` is configured:
1. Check Neovim config directories (`~/.config/nvim`, `$XDG_CONFIG_HOME/nvim`) with `rg -n "huddle" ~/.config/nvim` (or inspect `lua/huddle/config.lua` if editing the `huddle.nvim` plugin repository itself).
2. Read the user's existing `opts.providers`, `opts.default_provider`, `opts.review_provider`, `opts.roles`, and `opts.workflows` so you:
   - Only reference configured provider names (`agy`, `claude`, `codex`, or custom aliases).
   - Reuse built-in roles (`developer`, `tester`, `committer`, `reviewer`, `researcher`, `critic`, `planner`, `investigator`) when they fit.
   - Customize built-in workflows (`feature`, `bugfix`, `plan`, `review`, `deepresearch`, `design`) via `agents = { ... }` rather than duplicating their `steps`.

### 3. Author the Workflow & Roles

#### Workflow Schema (`opts.workflows.<name>`)

```lua
opts = {
  workflows = {
    my_flow = {
      description = "Short one-line summary shown in /workflow picker and completion",
      provider = "claude", -- optional default provider for steps; false clears an inherited default
      agents = {           -- optional per-agent overrides (provider, role, model, effort; false clears inherited; never fresh)
        dev = { provider = "codex", role = "developer", effort = "high" },
        reviewer = { provider = "claude", role = "reviewer", model = "opus" },
      },
      steps = {
        -- ordered WorkflowStep[] (non-empty)
      },
      summary = nil,       -- optional table: { agent?, prompt?, provider?, role?, model?, effort? }
    },
    -- Disable a built-in workflow:
    design = false,
  },
}
```

#### Step Schema (`WorkflowStep`)

| Field | Type | Rules & Behavior |
| --- | --- | --- |
| `agent` | `string` (required) | Internal agent name (`<= 60` chars, letters/digits/`-`/`_`, not a provider name, not `all` or `user`). Reusing a name continues that agent's session in the same run. |
| `prompt` | `string` (required) | Non-empty. `{goal}` expands to the user's text after `/workflow <name>` (`#r12` and `@file` work inside `{goal}`). Answers from `after` are passed automatically; `{goal}` is only included where written. |
| `after` | `string \| string[]` | Agents of **earlier** steps to wait for (never self, never forward refs). Receives the last complete answer of each listed agent (middle truncated if `> 16 kB`, with log path noted). |
| `verdicts` | `table<string, string>` | Keys must match `^[a-z][a-z0-9-]*$` (lowercase, no `_`, no trailing `-`); values are plain descriptions. The plugin automatically appends the `Verdict: <name>` instruction to the prompt. |
| `when` | `table<string, string \| string[]>` | Every key must be in `after`; every verdict must be declared on an earlier step of that agent. Runs if at least one listed agent emitted a matching verdict (or if a verdict is missing/ambiguous); skipped only if all listed agents emitted other verdicts or were skipped. |
| `tolerant` | `boolean` | If `true`, the step still runs when an agent in `after` failed. Useful on fan-in / verifier steps after parallel agents. |
| `result` | `boolean` | The last answered step with `result = true` becomes the channel's `#r` **Workflow Summary**. If no step sets `result`, steps without `verdicts` are used. |
| `fresh` | `boolean` | **First step of an agent only.** Starts a fresh session each run (recommended for independent reviewers/critics). Cannot be set in `workflow.agents`. |
| `provider`, `role`, `model`, `effort` | `string` | **First step of an agent only** (or in `workflow.agents.<name>`). Never repeat on later steps of the same `agent`. |
| `input` | `fun(run): string?, string?, string?` | Replaces default `after` input. Return `(text)` to run the agent with `text`; `(nil, skip_reason)` to skip; `(nil, nil, answer)` to finish the step immediately with `answer` and no agent call. `run` has `{ goal = string, answers = { [agent] = { text = string, data = table? } } }`. |
| `output` | `fun(text?, run): string?, table?` | Transforms what the channel shows and stores structured `data` for later `input` hooks. Returning `nil` prompts the agent once to correct the format (`text` is `nil` if the agent failed). |

#### Roles (`opts.roles.<name>`)

For standalone role creation, permission presets, and validation details, use the `huddle-role` skill.

Built-in roles:
- Read-only (`permission = "read-only"`): `reviewer`, `researcher`, `critic`, `planner`, `investigator`.
- Write/default: `developer`, `tester`, `committer` (defaults to `provider = "agy"`).

Custom role fields:
```lua
opts = {
  roles = {
    architect = {
      instructions = "Plan before coding. Compare trade-offs and recommend one approach.",
      permission = "read-only", -- "read-only" | "edit" | false (false clears inherited)
      provider = "claude",      -- default provider for workflow steps with this role
      model = "opus",           -- only when paired with one provider; prefer `providers` below
      effort = "high",
      providers = {             -- provider/adapter-specific overrides (take precedence over fields above)
        claude = { model = "opus" },
        codex = { model = "gpt-5.4" },
      },
    },
  },
}
```

Read-only enforcement caveat: `codex` enforces a `read-only` sandbox, `claude` uses `manual` approval, and `agy` is instruction-only (`default` mode). For strict read-only review steps, prefer `codex` or `claude`.

#### Provider Resolution Order

For each agent's first step:
1. Per-run CLI override: `/workflow <name> codex:dev claude:reviewer <goal>` (drops any `model` tied to another provider).
2. `workflow.agents[agent].provider` or the agent's first step `provider`.
3. `role.provider` when the role also fixes a `model` (and the step/agent sets no own `model`).
4. `workflow.provider` (unless `false`).
5. `role.provider`.
6. `review_provider` for `permission = "read-only"` roles; `default_provider` otherwise.
7. Fallback to another installed provider unless a fixed `model` is set (read-only prefers `codex`, then `claude`, then others).

#### Built-in Lua Helpers (`require("huddle.checks")`)

- `checks.verdict`: `output` hook that parses `Verdict:` and re-prompts the agent once if missing.
- `checks.findings(reviewers)`: `input` hook for a verifier step after parallel reviewers; skips the verifier and emits the summary directly if all answering reviewers returned `Verdict: clean`.
- `checks.plan`: `input` hook for a planner revision step after `reviewer`; if reviewer returned `Verdict: ok`, returns the original plan directly with no extra call.

> **Important (`lazy.nvim`):** Never `require("huddle.*")` (such as `require("huddle.checks")`) at the top level of a `lazy.nvim` plugin spec file—`lazy.nvim` evaluates spec files before registering the plugins on `rtp`, so a top-level `require` fails and drops the entire spec. Always require `huddle.*` inside `opts = function(_, opts) ... end` (or `config = function() ... end`), and move any existing static `opts` table into that function rather than keeping two `opts` keys.

#### Validation Pitfalls (`workflows.get()` Rejects These)

- Setting `provider`, `role`, `model`, `effort`, or `fresh` on a **second** step of the same `agent`.
- Setting `fresh` inside `workflow.agents.<name>`.
- Naming an agent in `workflow.agents` that does not appear in `steps` or `summary`.
- Referencing self or a later-step agent in `after`.
- Using an agent in `when` that is not in `after`, or a verdict not declared on an earlier step of that agent.
- Uppercase, underscores, or trailing `-` in `verdicts` keys (use `needs-fix`, not `needs_fix` or `NeedsFix`).
- Putting disallowed keys in `summary` (only `agent`, `prompt`, `provider`, `role`, `model`, `effort` are allowed; if `summary.agent` reuses a step agent, it cannot set `provider`/`role`/`model`/`effort`).

#### Design Principles

- **Keep the common path cheap**: 1–2 calls by default; gate deeper investigation or revision with `verdicts` + `when`.
- **Isolate independent checks**: set `fresh = true` and a read-only role on reviewers, critics, and verifiers.
- **Make the summary clean**: set `result = true` on deliverable steps so `#r12` holds the actual deliverable rather than a short verdict-only gate.
- **Handle parallel partial failures**: add `tolerant = true` on fan-in steps waiting on multiple parallel agents.

### 4. Ready-to-Adapt Templates

#### A. Customize a Built-in Workflow Without Duplicating Steps

```lua
workflows = {
  feature = {
    agents = {
      dev = { provider = "codex", effort = "high" },
      reviewer = { provider = "claude", model = "opus" },
    },
  },
}
```

#### B. Implement → Conditional Review → Conditional Fix

```lua
workflows = {
  ship = {
    description = "Implement with tests, review if files changed, fix confirmed issues",
    steps = {
      {
        agent = "dev",
        result = true,
        role = "developer",
        prompt = "{goal}\n\nImplement the change, add or update tests, and run them. Summarize what changed, where, and test results.",
        verdicts = { changed = "files were changed", unchanged = "no file needed changes" },
      },
      {
        agent = "reviewer",
        role = "reviewer",
        fresh = true,
        after = "dev",
        when = { dev = "changed" },
        prompt = "Review only dev's changes for:\n\n{goal}\n\nReport concrete bugs, regressions, or missing tests with file:line and minimal fixes.",
        verdicts = { changes = "at least one finding must be fixed", ok = "nothing needs fixing" },
      },
      {
        agent = "dev",
        result = true,
        after = "reviewer",
        when = { reviewer = "changes" },
        prompt = "Verify each finding against the code, fix valid ones, re-run relevant tests, and report what was fixed or skipped.",
      },
    },
  },
}
```

#### C. Parallel Specialists → Verifier (Using `huddle.checks`)

When a workflow uses `require("huddle.checks")` inside a `lazy.nvim` spec, use an `opts` function (and merge any existing static `opts` table into it instead of keeping a second `opts` key):

```lua
opts = function(_, opts)
  local checks = require("huddle.checks")
  opts.workflows = vim.tbl_extend("force", opts.workflows or {}, {
    audit = {
      description = "Check API compatibility and performance in parallel, then verify findings",
      steps = {
        {
          agent = "api",
          role = "reviewer",
          fresh = true,
          prompt = "Check only API compatibility and breaking changes for:\n\n{goal}\n\nGive concrete findings with file:line.",
          verdicts = { findings = "at least one finding", clean = "no finding" },
          output = checks.verdict,
        },
        {
          agent = "perf",
          role = "reviewer",
          fresh = true,
          prompt = "Check only performance regressions and hot-path allocations for:\n\n{goal}\n\nGive concrete findings with file:line.",
          verdicts = { findings = "at least one finding", clean = "no finding" },
          output = checks.verdict,
        },
        {
          agent = "verifier",
          result = true,
          role = "reviewer",
          fresh = true,
          after = { "api", "perf" },
          tolerant = true,
          prompt = "Verify every finding against the code for:\n\n{goal}\n\nKeep confirmed findings with file:line and smallest fix; briefly note refuted ones.",
          input = checks.findings({ "api", "perf" }),
        },
      },
    },
  })
  return opts
end
```

#### D. Multi-Perspective Comparison with Synthesized Summary

```lua
workflows = {
  compare = {
    description = "Two independent proposals synthesized into a recommendation",
    agents = {
      plan_a = { provider = "claude", role = "planner" },
      plan_b = { provider = "codex", role = "planner" },
    },
    steps = {
      { agent = "plan_a", fresh = true, prompt = "Propose an approach without changing files:\n\n{goal}" },
      { agent = "plan_b", fresh = true, prompt = "Propose an approach without changing files:\n\n{goal}" },
    },
    summary = {
      agent = "judge",
      role = "planner",
      prompt = "Compare both proposals for:\n\n{goal}\n\nRecommend one with concrete trade-offs and next steps.",
    },
  },
}
```

### 5. Validate and Hand Off

After editing the configuration:
1. Validate the workflow definition with headless Neovim when possible (loading the user's config or testing the Lua table against `require("huddle.workflows").get("<name>")` and `require("huddle.workflows").summary("<name>")`).
2. Tell the user to restart Neovim to load the new configuration, since the running instance keeps the old `setup()` options (`workflows.get()` does not hot-reload). Unfinished channel tasks are paused by a restart and continue with `/retry`.
3. After restarting, tell the user to run `:checkhealth huddle` to verify all configured roles and workflows.
4. Give the exact invocation examples:
   - Run: `/workflow <name> <goal>`
   - Override providers for one run: `/workflow <name> codex:<agent> <goal>`
   - Inspect timing/token stats: `/workflow stats <name>`
