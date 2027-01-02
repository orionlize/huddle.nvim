# huddle.nvim

Multi-agent channels and direct CLI chats inside Neovim buffers: run `agy`, `claude`, and `codex` side by side with your code, and let them work with you and with each other.

Built for Neovim `0.13+`. Talks directly to each agent CLI over stdio — no external npm adapters, proxies, or wrapper servers required.

## Demo

https://github.com/user-attachments/assets/23cd8a34-2d9a-48e1-b54f-8d7dc992aadf

*3m36s walkthrough (2560×1440 · 30 FPS · no audio · English captions with smooth ~2× zoom on input, completion, and diff approval), recorded in real Neovim with scripted agent replies:*

| Time | Highlights |
| --- | --- |
| `00:05` | Single-agent chat: `@` file completion, inline diff approval, mid-turn steering, `<localleader>v` cross-provider review |
| `01:06` | Multi-agent channel: `/add` custom names, `after:` task chaining, `#r` answer references, `<CR>`/`<C-o>` full agent logs, parallel fan-out, `/handoff` across channels, `:Huddle` picker |
| `02:31` | Channel workflow & management: `/pin` persistent requirements, `role:`, `/tasks` live panel, `/reply` threads, `/focus` / `/context` / `/reset`, `/search` history |
| `03:28` | Quick command reference (`:Huddle`, `/tasks`, `/retry`, `/help`) |

The video is older than some changes: `/reply` no longer opens a thread, and `/resume` is now part of `/retry`.

## Capabilities at a Glance

### Multi-Agent Channels (`:Huddle channel [name]`)
- **Multiple agents in one buffer**: Add any mix of `agy`, `claude`, and `codex` topics to a shared channel, with custom role names (`/add claude:dev`, `/add codex:reviewer`) or numbered topics (`claude#01`, `claude#02`).
- **Parallel fan-out**: Run several agents at once with `/add claude,codex` — each task gets an independent CLI session and context while working in the same directory.
- **Task chaining (`after:`)**: Relay work from one agent to the next in a single message or across turns (`/add codex after:dev review the fix`, `after:dev,reviewer`).
- **Answer references (`#r12`)**: Every answer gets an id; cite it with `#r12` (with `blink.cmp` preview), jump to it with `gf`, or press `<localleader>a` / `#` directly on any task header to reply or collect references.
- **Clean channel view + full agent logs**: Each task updates a single live status line in place, then renders its final output with duration, file count, and timestamp. Press `<CR>` or `gf` on any task header to inspect the full session log (thoughts, tool calls, diffs) in its own buffer, run that agent's own CLI commands (such as `/compact`), and press `<C-o>` to return.
- **Full task & context control**: Edit queued/waiting/blocked messages in place (`<localleader>e`), cancel individual tasks or everything (`/cancel`, `<C-c>`), withdraw mistakes from agent context (`/recall`, `<localleader>u`), remove agents (`/remove`), or archive and reset a channel (`/clear`).
- **Agent roles (`role:`)**: `/add codex:cr role:reviewer` gives an agent instructions, a permission level, and optionally a model and effort. `reviewer`, `researcher`, `critic`, `planner` and `investigator` (read-only), and `developer` are there from the start; define your own in `opts.roles`.
- **Task panel, retry & recovery**: `/tasks` shows the agents and what runs, waits, or failed; `/retry` runs failed tasks again together with what waited for them, and continues unfinished ones after a restart.
- **Workflows (`/feature`, `/bugfix`, `/review`, ...)**: Run a [workflow](#workflows) with one command to plan or implement a feature, fix a bug, review a change, research a question or create design assets.
- **Tokens, time & cost**: Every answer shows what it took, and `/tasks` has the sums for each agent and the channel.
- **Pinned context (`/pin`)**: Requirements and decisions that are in every agent's prompt and never trimmed.
- **One card for each fan-out**: A message to several agents shows one line for each of them, with its progress, and `za` opens one answer or all.
- **Find your way in long channels**: `/focus` shows one agent, `/reply #r12` replies to the author of an answer, `/search` finds messages in all channels and the archive, and a channel that worked in the background opens at the first new answer.
- **See and reset context**: `/context` shows the next prompt of an agent, `/reset` gives it a new session, and a warning appears when two agents edit one file at the same time.
- **Multiple project channels, forking & handoffs**: Separate work across channels (`main`, `review`, `release`) with `:Huddle`, `/channel <name>`, `/fork [name]` (copying a channel together with each agent's CLI session), and `/handoff <channel> <goal>`. Work keeps running in background channels with winbar status, notifications, and `:Huddle next`.
- **Sidebar & threads side by side**: `:Huddle sidebar` keeps the channels at the left as a tree, with the state of their goals, workflows and tasks, and `o` on a task title opens its session at the right of the channel.
- **Persistent across restarts**: Channel history, topic numbers, answer ids, and CLI sessions survive Neovim restarts — including reopening logs of finished tasks.

### Single-Agent Chats (`:Huddle chat [provider]`)
- **One buffer = one isolated CLI subprocess**: Lives in a standard `filetype=markdown` buffer, so your splits, tabs, `gf`, copy/paste, and file previews work as usual.
- **Live diff approvals & interactive questions**: File edit permission requests show a diff against the file on disk before you allow or reject (including **Reject with reason...**). Agent questions open directly via Neovim's UI.
- **Mid-turn steering**: Send follow-up instructions while the agent is still working, without aborting the turn. In channels, messages to a busy topic are queued, and `<localleader>i` sends a queued one right away (`claude` and `codex`).
- **Cross-provider read-only review (`<localleader>v`)**: Have another provider review the last answer and uncommitted git changes in a restricted new session.
- **Handoff without compaction (`/handoff`, `<localleader>h`)**: Ask the current agent to draft a clean prompt for a fresh chat, optionally switching providers.
- **Edited-file summaries & buffer sync**: Turns end with a list of edited files, auto-reload clean Neovim buffers (`autoread`), and open in quickfix with `<localleader>f`.
- **Collapsible blocks, full tool output & quoting**: Fold/expand thoughts and tool calls (`<CR>` / `za`), inspect full tool output (`<localleader>o`), visually quote transcript lines with a comment (`<localleader>q`), and jump across prompts (`]]`/`[[`), file changes (`]c`/`[c`), and errors (`]e`/`[e`).
- **Pick up where it broke**: A message to a chat whose CLI crashed or was stopped starts it again in the same session, `/retry` repeats a prompt whose turn did not finish, and `<C-p>` / `<C-n>` bring back earlier messages.
- **Session resume & live config**: Resume saved CLI sessions with `:Huddle resume [provider] [session_id]` and switch model, effort, or permission mode live (`/model`, `/effort`, `/mode`, or `<localleader>c`).

### Buffer-Native Workflow & Direct CLI Protocols
- **Native `blink.cmp` completion**: Auto-registers in Huddle prompt areas (never regular Markdown) for `/commands`, Codex `$skills`, `@files` & `@topics`, `#r12` answers, `after:` dependencies, and channel commands.
- **File & range references**: Insert `@path` or `@path:L1-L2` from any code buffer into the active chat prompt via `:[range]Huddle ref`.
- **File I/O and terminal stay on the CLI side**: Neovim focuses on presentation, diffs, permissions, and orchestration.

## Workflow Examples

### Single-agent chat with steering and cross-provider review

```text
1. :Huddle chat claude              Open a chat alongside your code split
2. Fix the bug in @parser.lua       @ completes workspace files; <C-s> sends
3. Inspect the inline diff          Approve or reject (optionally with a reason)
4. Also add a test for 1h30m        Send mid-turn while claude is still running
5. za / <localleader>o              Expand tool calls or view full output
6. <localleader>v                   Ask codex (read-only) to review the fix
```

### Multi-agent channel with relay, references, fan-out, and handoff

```text
:Huddle channel main
```

```markdown
/pin Keep Lua 5.1 compatibility
/add claude:dev role:developer fix the 1h30m duration bug in @parser.lua
/add codex:cr role:reviewer after:dev review the fix for edge cases
```

- The pinned constraint is included in every prompt. `dev` runs first; when it finishes, `cr` (read-only) starts automatically with `dev`'s output and replies as `#r2`.
- Press `<CR>` on either task header to open its full log buffer (`<C-o>` returns to the channel), or run `/tasks` to monitor progress.
- Share the review with a fresh developer task, or use `/reply #r2 ...` to continue the review:

```markdown
@dev address #r2 and add regression tests
```

- Ask several providers in parallel:

```markdown
/add agy,claude,codex is the public API ready for release?
```

- Hand off the conclusions to a new channel:

```markdown
/handoff release prepare the changelog and release checklist
```

## Providers & CLI Integration

| Provider | CLI command | Real CLI tests | Protocol & capabilities |
| --- | --- | --- | --- |
| `agy` | `agy acp --stdio` | Passed | Built-in Agent Client Protocol (ACP) server: streaming, interactive permissions, mid-turn messages, session resume, session fork (`session/fork`), live config changes. |
| `claude` | `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --replay-user-messages --permission-prompt-tool stdio` | Passed | Persistent NDJSON + control protocol (`can_use_tool`, `interrupt`, `set_permission_mode`, `set_model`, `apply_flag_settings`), mid-turn messages, session fork (`--fork-session`), session listing from `~/.claude/projects/`. |
| `codex` | `codex app-server --stdio` | Passed | Built-in Codex CLI JSON-RPC v2 stdio server (no `codex-acp`): streaming deltas, diffs, plans, approval prompts, mid-turn messages (`turn/steer`), `turn/interrupt`, `model/list`, `thread/list`, `thread/resume`, `thread/fork`, native `$skill` discovery & attachment. |

Authentication:
- `agy`: `agy login`
- `claude`: sign in via `claude` or export `ANTHROPIC_API_KEY`
- `codex`: `codex login` or export `CODEX_API_KEY` / `OPENAI_API_KEY`

## Setup (`lazy.nvim` / LazyVim)

```lua
{
  dir = "/path/to/huddle.nvim", -- or repo URL
  name = "huddle",
  lazy = false,
  opts = {
    default_provider = "agy",
    review_provider = "claude", -- reviews with <localleader>v; false asks each time
    -- log_file = vim.fn.stdpath("state") .. "/huddle.log",
  },
  keys = {
    { "<leader>aa", "<cmd>Huddle<cr>", desc = "Huddle: channels" },
    { "<leader>ac", "<cmd>Huddle chat<cr>", desc = "Huddle: new chat" },
    { "<leader>an", "<cmd>Huddle next<cr>", desc = "Huddle: next waiting chat" },
    { "<leader>af", ":Huddle ref<cr>", mode = { "n", "x" }, desc = "Huddle: insert reference" },
  },
}
```

### Selecting providers

`agy`, `claude`, and `codex`, and those that you add in `opts.providers`, are all selected at first. When one is not available, for example because its quota is used up, deselect it:

```vim
:Huddle provider               " switch providers on and off in a picker (vim.ui.select), then choose Save
:Huddle provider claude codex  " select exactly these
```

- The selection is saved for all projects. Another Neovim that is already running uses it after a restart.
- Deselected providers are not offered in completion and pickers, and not used where you have not named one. New chats then use another selected provider instead of `default_provider`, reviews one instead of `review_provider`, and so do workflow steps without a `provider` of their own and new workers of `/delegate`. A workflow step with a fixed `model` does not change its provider, so it is refused.
- The same happens with a provider whose CLI is not installed. A failed login or a used-up quota is not detected: deselect the provider yourself.
- You can still name a deselected provider, as in `:Huddle chat agy`, `/add agy`, or `provider = "agy"` in a workflow step. Agents that are already in a channel stay on their provider.

### Customizing providers

Override defaults or define alias providers via `opts.providers`:

```lua
opts = {
  providers = {
    agy = {
      mode = "accept-edits",
      effort = "high",
    },
    claude = {
      permission_mode = "acceptEdits",
      model = "sonnet",
    },
    codex_ro = {
      adapter = "codex",
      initial_mode = "read-only",
    },
  },
}
```

### Roles

Roles are used in channels with `/add <provider> role:<name>` and in workflows (`role = "<name>"`):

```lua
opts = {
  roles = {
    architect = {
      instructions = "Design before code. Name the trade-offs, and end with a decision.",
      permission = "read-only",       -- or "edit"; false clears an inherited permission
      provider = "claude",            -- default provider for workflow steps with this role
      effort = "high",
      providers = {                   -- settings by provider or adapter; these come before the fields above
        claude = { model = "opus" },
      },
    },
    reviewer = { effort = "high" },   -- changes a field of a default role
    critic = false,                   -- takes out a default role; the `design` workflow needs this one
  },
}
```

| `permission` | `claude` | `codex` | `agy` |
| --- | --- | --- | --- |
| `"read-only"` | `manual` | `read-only` sandbox | `default` |
| `"edit"` | `acceptEdits` | `workspace-write`, asks on request | `accept-edits` |

Only `codex` enforces `read-only` with a sandbox. `claude` asks before it edits unless your own permission settings allow it, and `agy` edits most files without asking even in `default` mode (see [Handoff & cross-provider review](#handoff--cross-provider-review)); both are also told not to change files.

> **Known limitation**: `role:reviewer` is not read-only on `agy`. In a test with `agy` 1.6.4 (2026-12-25), a reviewer that was explicitly asked to write a file did so without a permission request. For a review that must not change anything, use `codex` or `claude`.

With `"read-only"`, no provider asks for what only reads (`auto_allow_reads`): web searches, web pages, and simple commands such as `curl -s 'https://…'` to a public site, `rg`, `cat`, `git diff`, and pipes of them. Everything else is still asked for: scripts such as `python3 -c`, because they can do anything; files outside the project, also as an absolute pattern such as `rg '/api'`; `git` in another directory than that of the session; searches that follow links (`grep -R`, `rg -L`); environment variables (`jq env`); pages on this computer or in the local network; and `curl -L`, because a public page can lead there. This applies only to what the CLI asks for: `claude` runs some reading commands without a request, such as `grep -R`, also when they follow a link out of the project. `codex` runs commands in its sandbox without network, and asks to leave it; for the same simple commands, that is allowed without asking too. A page that misleads an agent could make it put what it has read into a URL or a search, such as an `.env` file in the project. On `codex` that can be any file, because its sandbox allows reading all of them without a request; to be asked for these too, set `providers = { claude = { auto_allow_reads = false }, agy = { auto_allow_reads = false }, codex = { auto_allow_reads = false } }` in the role.

Each `claude` session starts with its tools, skills and MCP servers in the context. A role that needs no skills and MCP servers can do without them:

```lua
roles = {
  reviewer = { providers = { claude = { args = { "--strict-mcp-config", "--disable-slash-commands" } } } },
}
```

In one setup with many skills, this took a new session from about 25,000 to 15,000 tokens. These `args` replace those of `providers.claude`, so repeat any that you have there. It is not the default, because reviewers could then not use the skills of your project.

The default roles are the six that the built-in workflows use. `developer` only has instructions, and the others are read-only.

**Upgrading with custom roles** — `setup()` merges your settings with the built-in roles. Existing roles named `researcher`, `critic`, `planner` or `investigator` inherit `permission = "read-only"` if you omit it; set `permission = false` (or `instructions = false`, `provider = false`, `model = false`, `effort = false`) to clear an inherited field. `tester` is no longer built in: if you use it, also for an agent that is already in a channel, define it in `opts.roles`.

### Workflows

A workflow is a list of messages that a command sends in a channel. Each workflow is a command of its own name, `/<name> <goal>`, such as `/bugfix it crashes on an empty file`; without a goal, it asks for one. A simple task takes one or two calls; later steps run only if the answer before them asks for it. The exceptions are `review` of a large change with up to six calls, and `deepresearch` with up to eight, for questions that are worth it. The built-in workflows are:

| Workflow | Always | Only if needed |
| --- | --- | --- |
| `feature` | `dev` implements the goal and tests it | `reviewer` reviews the change if there is one; `dev` fixes what the review found |
| `bugfix` | `dev` reproduces and fixes the bug, with a regression test | `investigator` if `dev` cannot confirm the cause, then `dev` fixes it; `reviewer` if the fix is risky; `dev` fixes what the review found |
| `plan` | `planner` compares solutions and plans the one it recommends, without changing files | `reviewer` checks the plan unless it is simple or blocked by a question for you; `planner` corrects it |
| `review` | `reader` looks how large the change is and reviews a small one (up to about 500 lines) on its own, without changing files | A larger one it only divides: `correctness`, `correctness2`, `security` and `tests` each review their part at the same time, and `verifier` checks every finding against the code, drops the wrong ones and merges the rest |
| `deepresearch` | `planner` splits a large question into up to four; `research1` to `research4` each collect up to six claims with evidence on one of them, at the same time; `verifier1` and `verifier2` share out all claims and check them; `writer` writes the report from those that passed | Researchers and verifiers for which there is no question or claim are skipped |
| `design` | `designer` sets the direction and acceptance criteria, creates UI/UX assets, images or 3D models, and checks the previews | `critic` judges the previews if there are any; `designer` fixes concrete defects |
| `goalcheck` | `checker` checks on its own whether a condition holds, without changing files. [`/goal`](#working-until-a-goal-is-reached-goal) uses it | |

`reviewer`, `critic`, `investigator` and all agents of `plan`, `review` and `deepresearch` have read-only roles. They use `review_provider`, except in `deepresearch`; how strict read-only is depends on the provider (see [Roles](#roles)). Commands that do more than read, such as running the tests, are asked for. Choose providers for one run with `/feature codex:dev claude:reviewer add a --json flag` or `/design claude:designer model a desk lamp and export GLB`.

`plan` ends with the plan, and nothing is implemented until you say so: `/feature implement #r12` hands it over, with your answers to its open questions. For `review`, say which change you mean, such as `/review the uncommitted changes` or `/review this branch against main`; `/feature fix the confirmed findings of #r15` fixes what it found. If a reviewer fails, the others go on, and the result says what was not reviewed. `reader` leaves out what your goal does not cover, so naming files or a topic makes a review of a large uncommitted diff cheaper, or small enough for one call.

What an agent reads for the first time costs most; what its later requests take from the prompt cache costs far less, but not nothing. So `reader` does not read a large diff: it names the files for each reviewer, and each reads only its own part. `tests` starts from the names of the changed functions and tests, and reads only the tests that belong to them. `correctness2` runs only if there is enough code for two, and a reviewer without a part is skipped, which the result says. The size limit and the parts are instructions for `reader`, so it can deviate from them. The reviewers go on from copies of its short session: on `claude`, a copy takes the introduction of the CLI from the prompt cache instead of loading it again. This works only between agents with the same provider, role, model and effort. With `agents = { tests = { model = "sonnet" } }`, `tests` starts with a new session, and still gets its part.

If `claude` writes its prompt cache for one hour (`ephemeral_1h_input_tokens` in its session logs), an environment variable for that workflow can make a review cheaper: writing for five minutes costs 1.25 times the input price instead of 2 times. The steps of a review follow each other quickly enough for that, while a chat with longer pauses keeps the hour:

```lua
workflows = { review = { env = { FORCE_PROMPT_CACHING_5M = "1" } } },
```

This was checked with `claude` 2.1.358. `env` is for all agents of the workflow, on top of the `env` of their provider. If a reviewer takes more than five minutes, `verifier` may have to write the shared part of the cache again.

The channel shows a run as one card: the goal, a line for each step with what its agent is doing or how it ended, and below it the **Workflow Summary** once the run is over. The summary is the only message of the run with an id such as `#r12`, so refer to it, pin it, search for it and recall it. The messages and answers of the steps are internal: they are in the log and in the card, but not in `/search` or in the completion of `#r`. If a run fails or is cancelled, the summary says where and has the last result; `/retry`, or `<localleader>r` on the summary, goes on, and changes the same message. Recalling the summary recalls all answers of the run, and recalling the goal the whole run. Runs of earlier versions keep the ids of their steps. Permission requests and questions of its agents are shown in full while they wait for you. `za` on the line of a step shows its answer, and `za` on `▸ deepresearch · 3/8` all messages and answers of the run; again folds them. The keys for the title of a task (`<CR>` for the log, `<localleader>a`, `#`, `<C-c>`, ...) work on the lines too, and going to an answer with `gf` on `#r12` or from a search opens it.

`deepresearch` follows `/deep-research` of [Grok Build](https://github.com/xai-org/grok-build). The agents return JSON, which the channel shows as lists, and the plugin decides what goes on: it drops claims without evidence or a source, all claims of a verifier that did not judge each of them exactly once, and a report that does not cite every claim correctly (the checked claims are listed instead). An agent whose answer has the wrong form is asked once to correct it. If an agent fails, the others go on without it. The plugin adds the sources and what is not covered, and the report starts with `Status: Verified`, or `Partial` if anything is uncertain or missing.

`deepresearch` runs on `agy`, or on another installed provider without it. As on `agy` in general, its read-only roles are then an instruction rather than a sandbox (see [the known limitation](#roles)). `workflows = { deepresearch = { provider = "claude" } }` in `setup()` changes the provider for all its steps, or `provider = false` clears it so `roles.researcher.provider` or `review_provider` applies.

In read-only roles, web searches and pages are not asked for (see [Roles](#roles)). `agy` has no tool to open a page, so its researchers are told to use `curl` instead of scripts; a script is still asked for. For Claude in other roles, **Always allow in this project: WebFetch(domain:…)** is only for that site. **Always allow in this project: WebFetch, every site** ends the questions for pages, also for later agents: it adds `WebFetch` to `.claude/settings.local.json`, which other Claude sessions in the project use too. Both also answer the requests in the channel that are waiting already and that they cover.

```lua
opts = {
  workflows = {
    -- Customize agents/roles of a built-in workflow without copying its steps:
    feature = {
      agents = {
        dev = { provider = "codex", role = "developer", effort = "high" },
        reviewer = { provider = "claude", role = "reviewer", model = "opus" },
      },
    },
    -- Define a custom workflow:
    compare = {
      description = "Two plans, then a decision",
      agents = {
        a = { provider = "claude", role = "architect" },
        b = { provider = "codex", role = "reviewer" },
        judge = { provider = "claude", model = "opus" },
      },
      steps = {
        { agent = "a", prompt = "Plan this, without changing files: {goal}" },
        { agent = "b", prompt = "Plan this: {goal}" },
        { agent = "judge", after = { "a", "b" }, prompt = "Compare both plans and choose one." },
      },
    },
    quickfix = {
      description = "Fix, then review only if something changed",
      steps = {
        {
          agent = "dev",
          prompt = "{goal}",
          verdicts = { changed = "you changed files", unchanged = "no file had to be changed" },
        },
        { agent = "reviewer", role = "reviewer", fresh = true, after = "dev", when = { dev = "changed" }, prompt = "Review what dev has changed." },
      },
    },
    design = false,                   -- takes out a default one
  },
}
```

- The name of a workflow is its command, so it has lowercase letters, digits, `-` and `_`, and is not that of a channel command such as `/stats`. A command of the same name in [`opts.commands`](#in-buffer-slash-commands) comes first: `/review` and `/plan` are such commands for their workflows, `/fix` and `/verify` are taken by others, and `commands.<name> = false` leaves the workflow without a command. `:checkhealth huddle` names workflows that cannot be run.
- `{goal}` is what you write after the name; `#r12` and `@files` work in it. Agents get the answers of the steps in their `after`, but the goal only where a prompt has `{goal}`.
- `verdicts` are the conclusions a step can come to, each with its meaning. The agent is told to end its answer with one, such as `Verdict: changed`. `when` runs a step only for the given verdicts (one or a list) of agents in its `after`; with several agents, one of them is enough. The step is skipped if they came to another verdict or were skipped themselves. If a verdict is missing or unclear, the step runs. A step without `when` always runs.
- The summary is the last answer of the steps with `result = true`, as it is. If no step has that, it is the last answer of a step without `verdicts`, since those with them mostly decide what runs next. To have an agent write it from all answers, which costs one more call, add `summary = {}` next to `steps`. It can have `agent` (`"summary"` by default; an agent of the steps goes on with its session), `prompt`, `role`, `provider`, `model` and `effort`.
- With `tolerant = true`, a step also runs if an agent in its `after` failed. `output = function(text, run)` returns what the channel shows as the answer and data for later steps; `nil` asks the agent once to correct the form. `input = function(run)` returns what the agent gets instead of the answers of its `after`; or `nil` and why the step is skipped; or `nil, nil` and an answer, so that no agent is needed. `run` has the `goal` and the `answers` (`text`, `data`) by agent. See `lua/huddle/checks.lua` and `lua/huddle/deepresearch.lua`.
- A step gets the last answer of each agent in its `after`. Of an answer over 16 kB, the middle is left out, and the prompt says where to read it.
- `role`, `model`, `effort`, and `provider` can be set in `agents.<name>` (overriding step defaults, with `false` clearing an inherited field) or on the first step of an agent. Without an agent or step `provider`, a step uses the role's `provider` when the role also fixes a `model` (and the step has no `model` of its own), otherwise the workflow's `provider` (unless `false`), then the role's `provider`, then `review_provider` for read-only roles and `default_provider` for all others. If it cannot be started or is [deselected](#selecting-providers), another selected and installed provider is used unless a fixed `model` is set. For read-only roles, fallback prefers the Codex sandbox, then Claude with manual approval. `/feature codex:dev claude:reviewer <goal>` chooses them for one run (dropping any `model` paired with a different configured provider).
- `env = { NAME = "value" }` next to `steps` sets environment variables for the CLIs of all agents of the workflow, on top of the `env` of their provider.
- Each run uses internal agents of its own, without adding bots to the channel (they do not appear in the winbar or `/remove`, and never conflict with agents of the same name in the channel). Their CLI processes stop when the run no longer needs them, while their logs stay viewable with `<CR>`.
- `fork = "reader"` on the first step of an agent lets it start with a copy of the session of `reader`, which has to be in its `after`, so that it does not have to read the same again. It starts with a new session, and gets the answer of `reader`, if the provider, role, model or effort differ, or the CLI cannot copy sessions (`claude` with a custom `cmd`, older versions of `agy`); if `reader` has failed, it also starts with a new one, provided it is `tolerant`. A copy pays for all that `reader` has read again with each request, so let `reader` read only what all copies need. A copy also knows what `reader` thought, so use it after an agent that only reads, and not to check the work of the agent it is a copy of.
- Waiting steps can still be edited, cancelled, or retried with `/retry`. If a workflow definition or `#r` reference is not valid, nothing runs. `:checkhealth huddle` checks the configured ones.

#### Building custom workflows and roles with an agent (`huddle-workflow`, `huddle-role` skills)

`huddle.nvim` ships bundled skills (`skills/huddle-workflow/SKILL.md` and `skills/huddle-role/SKILL.md`) that teach `agy`, `claude`, and `codex` how to design, configure, and validate custom workflows and roles. Inject them into your agents with:

```vim
:Huddle skill                   " open a picker for install, status, or uninstall
:Huddle skill install           " links into ~/.agents/skills (agy, codex) and ~/.claude/skills (claude)
:Huddle skill install project   " links into .agents/skills and .claude/skills of the current workspace
:Huddle skill status            " check installed links
:Huddle skill uninstall         " safely remove huddle-managed links
```

Pass provider or adapter names (for example `:Huddle skill install claude`) to act only on specific CLIs. Only what `huddle.nvim` installed is replaced or removed. Anything else at these paths, including a broken link it did not create, is reported as a conflict; `:Huddle skill install force` replaces such a link, but never a directory. Where links are not available on Windows, the files are copied, and uninstalling keeps files you added.

Or enable automatic linking on startup with `opts = { skills = { auto_install = true } }`. Once installed, ask any agent in a chat or channel to build a workflow or role (or invoke `/huddle-workflow` / `/huddle-role` in `agy`/`claude`, `$huddle-workflow` / `$huddle-role` in `codex`).

### Permission mode of `claude`

`claude` starts in `auto` permission mode by default; set `permission_mode` (e.g. `"manual"`) to override it. With a custom `cmd`, pass `--permission-mode` yourself. Reviews and roles with a `permission` add it to your command.

### Coming from `buffer-chat.nvim`

- The Lua module is `huddle` (`require("huddle").setup()`), and the plugin has one command, `:Huddle` (see [Commands](#commands)).
- Highlight groups start with `Huddle` instead of `BufferChat`, and the `blink.cmp` source is `huddle` instead of `buffer_chat`.
- Saved channels are kept: as long as there is no `stdpath("state")/huddle`, the old `stdpath("state")/buffer-chat` is used. To move them, close Neovim and run `mv ~/.local/state/nvim/buffer-chat ~/.local/state/nvim/huddle`.

## Commands

| Command | Description |
| --- | --- |
| `:Huddle` | Open the channel panel of the current directory: status, new answers, and last messages |
| `:Huddle channel [name]` | Open a channel of the current directory; without a name, open the channel panel |
| `:Huddle sidebar` | Open or close the [channel sidebar](#multiple-channels--channel-handoffs) at the left |
| `:Huddle chat [provider]` | Open a new single-provider chat in the current window |
| `:Huddle resume [provider] [session_id]` | Resume a saved session (interactive picker for `agy`, `claude`, and `codex`, or pass `session_id` directly) |
| `:Huddle provider [names]` | [Select the providers to use](#selecting-providers): switch them on and off in a picker, or name all that you want (`:Huddle provider claude codex`) |
| `:Huddle next` | Jump to another chat or channel that needs an answer, or finished while not visible; if there is none, open a closed channel of the directory that has new answers |
| `:[range]Huddle ref` | From a file buffer, insert `@path` or `@path:L1-L2` into the prompt of the last chat |
| `:Huddle log` | Open the CLI debug trace log (when `opts.log_file` is configured) |
| `:Huddle skill [install\|status\|uninstall]` | Inject, inspect, or remove bundled agent skills (`huddle-workflow`, `huddle-role`) for `agy`, `claude`, and `codex` |
| `:checkhealth huddle` | Check Neovim version, installed provider CLIs, configured roles, workflows, bundled skills, file finder, and `blink.cmp` integration |

### In-Buffer Slash Commands

| Scope | Commands |
| --- | --- |
| Single chat & agent log | `/model`, `/effort`, `/mode`, `/clear`, `/handoff [provider] <goal>`, `/retry` (single chat only), plus each CLI's own slash commands and skills |
| Channel | `/about`, `/add`, `/archive`, `/cancel`, `/channel`, `/clear`, `/context`, `/delegate`, `/focus`, `/fork`, `/goal`, `/handoff`, `/help`, `/pin`, `/recall`, `/remove`, `/rename`, `/reply`, `/reset`, `/restore`, `/retry`, `/search`, `/stats`, `/tasks`, `/unpin`, plus one for each [workflow](#workflows) (`/feature`, `/bugfix`, `/deepresearch`, `/design`, ...) and Bot commands (`/review`, `/plan`, `/fix`, `/verify`, and custom `opts.commands`) |

Unknown `/command` names in a channel are refused (with a hint to run `/help`) instead of being saved as plain notes; paths such as `/home/user/file` are unaffected, and prefixing text sends it as a note.

The log of an agent has only the commands and skills of that agent, not those of the channel (typing a channel command like `/add`, `/cancel`, or `/tasks` there reminds you to run it in the channel; use `<C-c>` in the log to cancel that session). Agent CLI commands such as `/compact` or `/context` are sent to the CLI verbatim, queued in order like any message, and show their result in the channel. `/clear` in a log resets only that agent's session while keeping channel messages (like `/reset` in the channel), and `/handoff` (or `<localleader>h`) opens a new single-agent chat (use `/handoff` in the channel to hand off to another channel). (Note: on `codex`, `/compact` is currently forwarded as plain text rather than compacting context, matching single-agent chat.)

`/help` in a channel opens a window that explains each channel command; `q` closes it.

## Single-Agent Chats

### Sending while a turn is running

Sending a prompt during a turn passes it to the running agent (`agy`, `claude`, and `codex`). The agent sees it at its next step (for example after the current tool call); it does not interrupt text being written or a running command. To stop immediately, cancel first (`<C-c>`). Cancelling also withdraws messages the agent has not picked up; they stay in the transcript, marked `not applied`.

While `agy` waits for a permission answer, your message is held and sent once you have answered. If `codex` refuses a mid-turn message because the turn is ending or compacting, it is sent right after as part of the same turn.

Slash commands cannot be sent during a turn. With a custom `cmd` for `claude`, include `--replay-user-messages` to enable mid-turn messages.

### Reviewing file changes & permissions

Permission requests for file edits show a diff against the file on disk. If an edit cannot be matched to the file, only the changed snippets are shown.

Press `<localleader>p` to reopen a dismissed permission picker or open it when `auto_prompt_permissions = false`. To bind individual actions directly, set `allow_once`, `allow_always`, `reject`, or `reject_reason` in `opts.keymaps`.

Choose **Reject with reason...** to explain a rejection. `claude` gets it with the rejection; `agy` and `codex` get it as a message during the turn (any provider without mid-turn messages gets it as the next prompt when the turn ends). If you cancel the turn first, the reason is not sent.

Interactive questions from agents open automatically when `auto_prompt_questions = true` (default), including single-select, multi-select, and custom text answers.

### After a turn

If the agent edited files, the turn ends with a list of them. It covers the agent's edit tools only, not files changed by shell commands. Neovim buffers of these files are reloaded automatically (when `autoread` is on); files with unsaved changes are left alone and marked in the list. Press `<localleader>f` to open the turn's edited files in the quickfix window.

When a turn ends in a chat that is not visible, you get a notification. Set `notify_turn_end = false` to turn it off.

The title of your message shows how long the turn took, and its tokens and cost (see [Tokens, time & cost](#tokens-time--cost)).

### Retry, reconnect & earlier messages

- **Retry (`/retry`)**: Sends the last prompt again if its turn failed or was cancelled. A `/retry` command of your own in the CLI comes first.
- **Reconnect**: If the CLI crashed or was stopped, your next message starts it again and continues the session, with the settings the chat was opened with. If you had changed the model, effort, or mode in the chat, the message stays in the prompt so that you can check them first.
- **Earlier messages**: In Normal mode in the prompt, `<C-p>` and `<C-n>` go through what you have sent. Your unsent text comes back after the newest. This also works in channels.

### Handoff & cross-provider review

- **Handoff (`/handoff [provider] <goal>` or `<localleader>h`)**: Continues in a new chat without compaction. The current agent drafts a prompt for the goal, which lands in the new chat's prompt area for you to edit and send. Without a provider, the current one is used.
- **Review (`<localleader>v`)**: Has another provider check the last answer and any uncommitted changes in a new chat that starts right away. It uses `opts.review_provider` (default `"claude"`), even when the current chat uses the same provider; the review always runs in a new session. If that one is [deselected](#selecting-providers) or not installed, you pick among the others. Set `review_provider = false` to do so each time.
  - Reviewers are told not to change files and start in a restricted mode: `codex` in `read-only`, `claude` in `manual`, and `agy` in `default`.
  - `claude` asks before editing unless your own permission settings already allow it. `agy` edits most files without asking even in `default` mode; to be asked, add `"ask": ["write_file(*)"]` under `permissions` in `~/.gemini/antigravity-cli/settings.json` (applies to all your `agy` sessions).

## Multi-Agent Channels

A channel is a chat shared with all configured providers. `:Huddle` (or `:Huddle channel`) lists the channels of the current working directory to choose from, and `:Huddle channel main` opens `main`. Each directory has its own channels.

### Adding and messaging agents

- **Add a numbered topic**: `/add claude fix the test` opens a new topic (`claude#01`) with a fresh session and gives it the task. The next `/add claude` opens `claude#02`. `/add claude` alone opens the topic without a task; its CLI starts on the first message.
- **Add a named agent**: `/add claude:reviewer check the parser` gives the topic a custom name. Use it everywhere like any other topic (`@reviewer`, `after:reviewer`, `/cancel reviewer`). It has no number. Names can use letters (including Unicode such as `评审`), digits, `-`, and `_`, are case-sensitive, and are unique within a channel; provider names, `all`, and `user` are reserved.
- **Choose model and effort**: `/add claude:dev model:opus effort:high fix the test` sets them for the new agent only. They follow the names, in any order and also next to an `after:`, and apply to every agent on that `/add` line; agents with different settings go on lines of their own. `model:` needs agents of one provider. Without them, the provider's configuration and last selected model apply. The settings are saved with the channel, kept by `/clear`, and used each time the agent's CLI starts; `/model` and `/effort` in the agent's log change only the running session. If the CLI does not offer the chosen effort, or starts with another model, the channel says so.
- **Give it a role**: `/add codex:cr role:reviewer check the parser` uses a [role](#roles). It goes next to `model:` and `effort:`, which come before the role's own. Its instructions are in every prompt of the agent, and it is saved with the channel. A name alone (`codex:reviewer`) has no role. The definition is looked up each time the CLI starts; an agent whose role is no longer configured does not start.
- **Add several agents at once**: `/add claude,codex compare the parsers` starts multiple agents concurrently in the same directory. A message can also contain multiple lines starting with `/add`; every agent in the message receives the full message.
- **The card of a message to several agents**: Below such a message, `▸ Agents · 1/3 completed` has a line for each agent with what it is doing or how it ended, also after a restart. `za` on a line shows its answer or full error, and `za` on `▸ Agents` all of them; again folds them. The keys for the title of a task (`<CR>` for the log, `<localleader>a`, `#`, `<C-c>`, ...) work on the lines too. Permission requests and questions are shown in full while they wait for you, and going to an answer opens it. A message to one agent has no card.
- **Start a task** with `@reviewer check the parser` or `@claude#01 check the docs` (`#1` and `#01` are equivalent). Each task starts a fresh session with the agent's configured role, model and effort. Give the same agent several tasks on separate lines to run them concurrently. The channel keeps one agent. The old `:new` suffix is rejected.
- **Add instructions while an agent works** with `/reply @reviewer check the tests` or press `<localleader>a` on its running task. If several tasks are running for that agent, use the number on the title, e.g. `/reply #t5 check the tests`. The number lasts for that turn. Claude and Codex can take instructions immediately. Agents such as agy queue them in the same session.
- **Continue a task** with `/reply #r12 explain the second finding`. This resumes the session that produced the answer, even after a restart. Replies to a busy session queue until its turn ends. A plain `@reviewer #r12 explain` starts fresh with a copy of the answer.
- **List agents**: `/tasks` also lists the agents that have nothing to do, with their last answer. `@` on a line inserts the agent's mention into the channel prompt, except for leads and workers added by `/delegate`.
- **Notes**: A message with no valid mention is saved as a note without starting any provider. There is no `@all`: name each agent that should answer. Only your mentions count — agents cannot call each other, unless you let one do so with [`/delegate`](#letting-an-agent-lead-delegate). Mentions inside quotes (`> `), code spans, code blocks, file paths (`@claude/file.lua`), or out-of-range numbers (`@claude#0`; valid range is `1`–`9999`) do not trigger agents.

### Chaining tasks (`after:`)

Put `after:` behind the agent that should wait. For example, with `reviewer`, `issue` and `dev` already in the channel, send these lines as one message.

```markdown
@reviewer check the parser
@reviewer check the renderer
@issue after:reviewer confirm the findings
@dev after:issue fix the confirmed problems
@reviewer after:dev verify the fix
```

- The first two reviews run in parallel. `issue` waits for both answers. The final review receives the fix in a fresh session.
- Use concrete names such as `after:dev,reviewer` or `after:claude#02`. `after:all` and provider-wide dependencies are refused. In a message that creates a numbered agent with `/add claude`, `after:claude` refers only to that new agent.
- The agent's earlier tasks in this message take precedence. Forward references are refused. If the message assigns no other task to that agent, the dependency waits for its unfinished tasks from earlier messages. Use `#r12` for an answer that already exists.
- Names in `after:` never start an agent. A list mixing valid and unknown names is refused. An `after:` with no recognized names is treated as ordinary text.
- **Only you decide who waits**: An agent that starts is told what the others are working on, so that it does not redo it, but it cannot put off its own task.
- **Failure & cancellation**: If an upstream task fails, tasks waiting for it are not run; [`/retry`](#task-panel-retry--recovery) brings them back with it. If an upstream task is cancelled, waiting tasks become **blocked** until you `/retry` it; other messages to its agent do not release them. You can also edit a blocked message to take the `after:` out, or cancel it.

### Letting an agent lead (`/delegate`)

`/delegate @claude fix the parser and have it reviewed` gives `claude` a goal, and lets it hand out tasks to the other agents of the channel until the goal is reached. You do not have to write anything in between.

This also works in an empty channel, without `/add`:

```markdown
/delegate @claude fix the parser
```

To choose who gets the tasks, add these agents first:

```markdown
/add codex:dev role:developer
/add claude:reviewer role:reviewer
/delegate @claude fix the parser and have it reviewed
```

- **The lead**: Name only the provider. The lead needs no `/add` and has no role: it is added as `lead#01`, and the next `/delegate @claude` goes to the same agent, in a new session. A lead on another provider becomes `lead#02`. Such a lead takes only goals and replies: go on with its answer with `/reply #r12` (or `<localleader>a` on it). `@lead#01` and `/delegate @lead#01` are refused and not completed, also in `/handoff`, which still uses a lead by itself if its answer is the last. A reply gives it one task, so mention it at most once there, and no other lead can give it a task. Agents you add with `/add` still accept direct mentions even after a lead gives them work. To lead with a certain model, add an agent for it, such as `/add claude:lead model:opus`, and name that one. An agent with a role is refused. Only agents of `agy`, `claude` and `codex` can lead, so a provider of your own is not offered; to let it lead, list it in `delegate = { providers = { "agy", "claude", "codex", "my_provider" } }`. Its agents can get tasks either way. Below, `lead` stands for the agent that leads.
- **Who gets the tasks** — The lead reuses agents suited to the task, including busy agents and agents with matching roles. Other leads created by `/delegate` and agents with an unavailable provider, CLI or role are excluded.
- **First round** — Every new goal requires at least one assignment in the first answer. A workflow also counts. If the lead skips this step or gives an invalid plan, Huddle asks once for a correction. A second failure leaves the goal unconfirmed. The lead of a `/goal` that is blocked can still explain what it needs from you.
- **Adding workers** — If no existing agent suits a task, the lead can add one and assign the task in a single request, such as `{"new":true,"provider":"codex","task":"Check the parser tests"}`. A Claude lead can assign this task to Codex and another to a different provider in the same round. The lead sees the providers in `delegate.providers` with an available CLI and a free worker number. Omitting `provider` selects the lead’s provider. Each request counts toward the round limit. Huddle validates the entire round before adding workers. Each worker starts with its provider’s default settings and no role. Leads can reuse it on later goals, including after `/clear`.
- **Replying to workers** — Use `/reply #r12` on an answer or `/reply @codex#01` while the task runs. Mention the worker at most once in the reply text. You can’t start a task with `@codex#01`, name the worker in `/handoff` or a bot command, or choose it as a lead with `/delegate @codex#01`. `/handoff` without a named agent still uses a worker by itself if its answer is the last. For a new goal, use the provider, such as `/delegate @codex`.
- **Goal card** — The channel shows the goal, a progress line and one line per task in the current round. A workflow counts as one task. When the lead finishes, only the progress line and its final answer remain below the goal. Pending permissions and questions stay visible, and the card flags failures and blocked tasks.
- **Details** — Use `za` on the progress line to see all rounds, then `za` on a task to see its assignment and answer or its workflow card. Use `<CR>` on an agent’s task to open its log. Jumping to a folded answer from `/search` or with `gf` on its `#r` reference reveals it. The underlying messages keep their IDs.
- **Rounds**: The lead ends its answer with a block of tasks. They run at the same time, each in a new session that gets the goal, the lead's answer and its task, unless it [resumes](#resuming-a-task) an earlier one. When all of them are over, the lead goes on in its own session with their answers, and hands out the next round or gives the result. After the first assignment, an answer without a block ends a `/delegate`.
- **Workflows as tasks**: The lead can give a task to a workflow such as `feature` or `review` instead of an agent. It runs with its own agents, counts as one task, and the lead gets only its result. A workflow alone creates no extra channel agent. A workflow can cost several calls; to keep one from the lead, disable it with `workflows = { deepresearch = false }`.
- <a id="resuming-a-task"></a>**Resuming a task**: With `"resume": "#r12"` in a task, the lead lets an agent go on in the session of its earlier answer for the same goal, such as a reviewer that checks the fixes for what it found. Its prompt has only what is new, and the title of the message says `reply`. If the CLI cannot resume the session, or its context is more than 30% full (200k tokens if the CLI does not tell the size of its window), the task gets a new session with that answer: each request of a session carries all of its context, so a full one soon costs more than a new one. This is saved with the answers, so it holds after a restart too. The first turn of a resumed session is cheap only while the provider still has it in its cache.
- **What it took**: `/stats` lists each goal with its rounds, turns, tokens, cost and the share of the input that came from the cache, then each turn of the lead, task and workflow. Attempts without an answer count too, unless the agent had no session yet. A `+` after the cost says that a part has no known cost.
- **Limits**: 3 rounds of at most 4 tasks. Change this with `delegate = { max_rounds = 3, max_tasks = 4 }`. A `/goal` has only the limit of tasks per round. A block after the last round is not run, and the answer says so.
- **Only with `/delegate` and `/goal`**: Such a block in any other answer is only text. Only the lead can assign tasks or request new workers. New workers must use a provider listed in `delegate.providers`. The lead cannot override their permissions. `@names` and `/commands` in its tasks are only text.
- **Permissions**: Each agent keeps its own role, model and permission settings, and still asks you where it would ask otherwise. What the lead reads, such as a web page, can influence its tasks, so add only agents that may do what they are able to.
- **Wrong blocks**: If the block is not valid, names an unknown agent, or refers to an answer that does not exist, none of its tasks is run. The lead is asked once to correct it; if it is still wrong, the delegation ends with a notice. Files that the lead edited before a correction are missing in the list of its answer.
- **Failures**: If a task fails or its agent is removed, the lead still gets the other answers and is told what happened. `/retry` of the lead does not run failed tasks again. A single task that you cancel blocks the lead until you `/retry` it.
- **Stop**: `/cancel @lead` cancels everything that the lead waits for, also if it is working on something else, and `/remove @lead` too. If it leads several goals, this stops each one that waits for tasks; to stop only one, use `<C-c>` on the waiting task of the lead. `/retry @lead` goes on after a cancel, and `/retry` after a restart.
- **Edit and recall**: `<localleader>e` on a waiting task changes its text, but not who gets it. Recalling the goal recalls all its tasks and their answers. Recalling a task that the lead has read already ends the delegation after its turn.

### Working until a goal is reached (`/goal`)

`/goal @claude fix the parser` works like [`/delegate`](#letting-an-agent-lead-delegate), with the same lead, tasks, workers and card, but without a limit of rounds: it goes on until a check confirms that the goal is reached.

```markdown
/goal @claude fix the parser until: all tests pass and the README describes the new flag
```

- **When it is reached**: Everything after the first `until:` (not in code or a quote) is the condition; without it, the whole goal is. An answer of the lead without a block only claims that it holds: the workflow `goalcheck` checks that in a new session, with its own look at the files and commands. If the verdict is `met`, the goal is reached; if not, the lead gets the findings and goes on by itself. A checker that gives neither `met` nor `unmet` is asked for it once; after that, the answer counts as not met. Name something that can be checked, such as a command and its result.
- **What stops it before**: You cancel or recall it, or remove the lead. The lead needs something that only you can give (`Blocked: ...`). The lead or the check itself fails, such as when a CLI ends; `/retry` goes on. The lead gives a block that is still wrong after one correction. You get a notice, or see it in the card.
- **Cost**: `max_rounds` does not apply, so nothing limits what a goal costs, and one that cannot be reached can go on until you stop it. `/stats` shows what it took, and `/cancel @lead` stops it.
- **Configure the check**: It is a [workflow](#workflows) like the others, so you can choose who checks, with `workflows = { goalcheck = { agents = { checker = { provider = "codex" } } } }`, or replace its steps; its result has to end with `Verdict: met` or `Verdict: unmet`. The checker has the read-only role `reviewer`, and depending on its CLI and your settings it asks you before it runs commands such as tests. `/goalcheck condition` runs it on its own.

### Task panel, retry & recovery

- **Panel (`/tasks` or `<localleader>t`)**: Lists running, blocked, paused, and queued tasks with their dependencies, those that did not finish, and the idle agents. It updates live. `<CR>` goes to the task or last answer, `l` opens its log, `@` mentions an agent you added yourself, `r` retries or continues, `e` edits a waiting message, `x` cancels, `q` closes.
- **Retry (`/retry` or `<localleader>r` on a title)**: `/retry @dev` gives a failed, cancelled, or dropped task to its agent again, in a new entry below the old one. The agent is told that the earlier attempt ended early, so that it checks what is already done.
  - Tasks that were dropped because of it are queued again and start when it succeeds. If several tasks they wait for failed, all of these have to be retried. Retrying a dropped task also retries what it waits for.
  - `/retry` alone continues everything that is paused and retries everything that failed, but nothing you cancelled, nor what waits for something you cancelled; `/retry @dev` runs a cancelled task again. Tasks whose agent has worked on a later message since are left out, unless others are blocked by them; retry them on their title.
- **Recovery after a restart**: Unfinished tasks and their dependencies are saved. After a restart, or when the channel's buffer was closed, they are **paused** and nothing runs by itself. `/retry` continues all of them (and retries failed ones), `/retry @dev` those of one agent with the tasks connected to it, and `/cancel all` gives up. Editing a paused message also continues it. Failed tasks can still be retried after a restart. A task that waits for a removed agent or a handoff that did not finish is not run; send a new message to run it without that.
- **Silent agents**: If the CLI of a working agent sends nothing for 10 minutes, the channel tells you once, since a hanging agent would keep everything after it waiting. It may also just run a long command, so nothing is stopped. Change this with `silence_notice_ms` (`0` turns it off). `/tasks` shows the silence after one minute.
- **If saving fails**: Messages that could not be written, for example because the disk was full, are saved with the next one. An unreadable task file is kept as `*.tasks.json.broken`, and the channel says so.
- **One Neovim per channel**: If another running Neovim has unfinished tasks in the channel, a warning is shown, and the tasks are neither restored nor overwritten.

### Tokens, time & cost

- An answer has them below its text: `5.1s · ↑4.7k ⟳50.0k ↓102 · $0.0034`. `↑` are the new tokens read in all requests of the turn, `⟳` (`+50.0k cached` where there is more room) those that came from the cache and cost much less, and `↓` the tokens written. Narrow windows leave them out.
- `/tasks` has the sums for each agent and, in its title, for the channel. They include failed and cancelled turns and removed agents, are saved with the channel, and start again after `/clear` and `/fork`.
- The cost is the estimate of the CLI at list prices, not a bill; with a subscription, you do not pay it. Only `claude` reports one. A `+` (`$0.12+`) means that a part of the tokens has no known cost, such as those of `codex` and `agy`.
- When a workflow is over, the title of its card says what it took. `/stats` compares the runs in the channel, below the goals of [`/delegate`](#letting-an-agent-lead-delegate), with the average and each run's summary, and each step's time, tokens, edited files and verdict. Turns that ended without an answer are not included.
- The winbar of a chat or log shows how full the context is, not what was used.

### Pinned messages

- `/pin Keep Lua 5.1 compatibility` adds a note and pins it, `/pin #r12` pins an answer, and `/pin` alone lets you choose a message. Names in a pinned note call nobody.
- Every prompt of every agent has all pinned messages in full, up to 20,000 bytes together; more is refused. An agent that is working gets a new one with its next message.
- `/unpin #r12`, `/unpin all`, or `/unpin` to choose. Pins are kept by restarts and `/clear`, and `/recall` takes a pinned message out like any other.

### Focus, replies & new answers

- **Focus (`/focus @dev` or `<localleader>z` on a title)**: Shows only the messages to and answers of one agent, your notes, and warnings, from the top. Open permission requests of the others stay visible. `/focus` alone or the key again shows everything; so does going to a hidden answer. Messages still need a mention.
- **Replies (`/reply #r12 text` or `<localleader>a` on an answer)**: Continue the session that wrote the answer. Explicit mentions direct the message to those agents and include the referenced answer.
- **New answers**: When a channel is shown again after agents finished in the background, a line marks the first new answer, and the cursor is there. This is kept across restarts.
  - An answer counts as seen once the channel is visible in the current tab page, also if you are not looking at it. Channels from earlier versions start with everything seen.
  - While `/focus` hides a new answer, all answers since then stay new. They are marked when you leave the focus, so some that you have seen may be counted again.
  - Failed tasks without an answer, and workflow results that a retry has changed after you saw them, count as new only until Neovim is closed.

### Context, reset & file conflicts

- **Preview (`/context @dev`)**: Shows the prompt that the agent gets next (for its next waiting task, or else for a message still to be written), with sizes, references, unfinished dependencies, and older messages that do not fit. What the CLI session itself remembers is not part of it.
- **Reset (`/reset @dev`, `/reset all`)**: The agent goes on in a new session without its earlier messages. Its role, model, and effort stay, and its answers can still be used with `#r12`. Your notes and pinned messages are given to it again. It must not be working.
- **File conflicts**: If two agents edit the same file while both are working, also in different channels of the directory, a warning names the file and the agents. Agents that start are told which files others have edited. Only edits by the agents' edit tools are known, not those by shell commands or of another Neovim.

### Bot Commands

- **One result for each workflow run**: Retrying a failed or cancelled workflow updates its existing summary (`#rN`) in place, which keeps its id and any pins on it.
- **Bot slash commands (`opts.commands`)**: Channels ship four default Bot commands — `/review [scope:uncommitted|branch] [input]`, `/plan <input>`, `/fix #r1 [note]`, and `/verify #r1 [note]` — and let you register custom declarative commands targeting a `workflow` or `agent` (`workflow = false` / `agent = false` clears an inherited field, `commands.<name> = false` disables a default command).
  - Options are parsed as `name:value` tokens at the start of the arguments (so URLs stay in `{input}`), validated with completion for option names and `choices`, and prompted interactively via `vim.ui.select` / `vim.ui.input` when required options or `input` are omitted.
  - Channels display the original command (e.g. `/fix #r2`, `/review scope:branch`) in the transcript, `/tasks`, and `<C-p>` history while agents receive the expanded prompt. Invalid definitions are reported by `:checkhealth huddle`.
  - If the `agent` of a command is already in the channel, the command uses it as it is. It is refused if the agent has another `role` or `provider` than the command sets. `model` and `effort` are only set when the command adds the agent; if they differ, a notice says so.
- **Action menu (`<localleader>m`, `opts.keymaps.actions`)**: On any message, answer, or workflow title, press `<localleader>m` to pick from all available actions (including `answer = true` Bot commands like `/fix` and `/verify` on answers).

### Referencing answers (`#r12`) & quick actions

- **Answer references**: Every answer has an id (`#r12`) in its title. Writing `@codex#01 check #r12` includes that answer in `codex#01`'s prompt. Type `#` to complete answers with previews, or press `gf` on any `#r12` (in messages, answers, prompts, or logs) to jump to it (`<C-o>` returns).
- **Quick reply (`<localleader>a`)**: On the title of an answer, press `<localleader>a` to open a small reply popup for that answer (`<CR>` sends, `<C-j>` inserts a newline, `<Esc><Esc>` / `<C-c>` / leaving closes while keeping unsent text). Your main channel prompt is untouched.
- **Quick reference (`#`)**: On the title or status line of a task, press `#` to append `#r12` to your prompt and continue typing there. Repeat `#` on several titles to collect multiple references (`<C-o>` in Normal mode jumps back). Anywhere else in the buffer, `#` keeps its normal Vim behavior.
- **Keys on the title line**: On the line of a title itself, `o` opens the thread at the right, `r` replies like `<localleader>a`, `c` edits a waiting message like `<localleader>e`, and `p` goes to the message that an answer is for (`<C-o>` returns). Everywhere else, and in the prompt, they are the usual Vim commands. Set `title_thread`, `title_reply`, `title_edit` or `title_question` to `false` to turn one off.
- **Action hints**: Placing the cursor on one of your messages or on a task title/status line displays the keys that work on that line right in the title.

### Agent logs & persistence

- **Live status + full log**: Each task displays one live status line (step, tool, or wait) beneath its title, plus any open permission requests or questions. When finished, the provider's final output (after its last tool call) replaces the status line, the right side of the title shows the answer id and time, and a line below the text shows the duration, edited file count, and tokens/cost. (Failed, cancelled, or empty tasks keep their status line.)
- **Inspecting logs**: Press `<CR>` or `gf` on a task title (`## claude#01 · #r12 · [log](...)`, rendered as `claude#01 … #r12 · log ↗`) to open the agent's full session log buffer, and `<C-o>` to return. The `huddle://...` link is the buffer name, so `:edit` works too. A prompt sent from an active log posts to the channel for that topic (queued if busy), and `<C-c>` cancels only that session. Slash commands in a log belong to that agent (not the channel): CLI commands such as `/compact` or `/context` are sent verbatim to its CLI in queue order with the result shown in the channel, `/clear` resets only that agent's session, and `/handoff` / `<localleader>h` open a new single-agent chat; channel commands (`/add`, `/cancel`, `/tasks`, etc.) are refused and must be run in the channel. Options like model and mode can be changed in a log with `<localleader>c` (`<localleader>v` is not available in channels/logs).
- **Threads beside the channel (`o`)**: `o` on a title opens the same log in a split at the right, and the next `o` uses that split again; `<C-o>` there goes back to the log before. What you send there goes to the session of that task and shows in the channel. If the channel has less than 100 columns, the log opens in its window instead. Two kinds of logs are no threads to reply in:
  - The log of a workflow step can only be read.
  - The log of a task from before a restart is a separate chat, and what you write there does not reach the channel. Use `r` on the title to go on with that task.
- **Reopening after restart**: Channel history is saved under `stdpath("state")/huddle/groups/` and restored when reopened (older chats upgrade `claude` to `claude#01` with sequential answer ids). Topics keep their numbers and resume saved CLI sessions (falling back to replaying topic messages if the CLI no longer has the session). Logs of finished tasks can still be opened via `<CR>` or `gf` after restarting Neovim; they resume as separate chats whose prompts do not post back to the channel.

### Editing, cancelling, recalling, removing & clearing

- **Send a queued message now (`<localleader>i`)**: Adds a queued message to the running turn instead of waiting for the end. The agent reads it at its next step, and one answer below the message covers both. Press it on the message or its task title; if only one message is queued, the cursor can be anywhere. This works for `claude` and `codex`; messages to `agy`, and those still waiting for an `after:`, stay queued.
- **Edit waiting messages (`<localleader>e`)**: On a message (or its task title/status line) while at least one of its agents has not started (queued, waiting, or blocked), press `<localleader>e` to pull it back into the prompt and pause its waiting tasks. If only one message is waiting, the cursor can be anywhere. `<C-c>` in Normal mode restores the message unchanged; your unsent draft is preserved in both cases.
  - You can modify mentions, `after:`, and `#r12` (adding agents starts tasks, removing agents cancels waiting tasks, removing a cancelled `after:` unblocks a task). Agents that already started keep their original text and mentions.
- **Cancel (`/cancel` or `<C-c>`)**: `/cancel @claude#01` cancels the running task of that topic, or its next waiting task if idle. Supports multiple names (`/cancel @claude#01 @codex#02`), `/cancel all` and bare provider names when unambiguous. In Normal mode, `<C-c>` on a task title/status line cancels that task, on a workflow card title cancels that workflow, and anywhere else in the channel cancels the latest unfinished task or workflow.
- **Recall (`/recall` or `<localleader>u`)**: `/recall #r12` withdraws an answer so wrong information does not remain in agents' context. `/recall` alone opens a picker of all messages and answers, and `<localleader>u` recalls the item at the cursor. Recalling one of your messages cancels its tasks and recalls its answers too.
  - Because CLI sessions cannot forget a single message, every agent that wrote or read the recalled item automatically starts a fresh session on its next task with the remaining messages of its topic (losing unread in-session context and `<localleader>c` overrides). Running tasks finish unless stopped with `/cancel`.
  - Recalled items show as `recalled` without text and can no longer be referenced by `#r12`. Their text is stripped from the channel log and moved to `archive/<channel>-recalled.jsonl` (delete it there if it contained a secret). File edits are not undone.
- **Remove agents (`/remove`)**: `/remove @claude#01` (or multiple names, or `/remove all`) ends the agent's session and cancels its tasks. Existing answers stay referenceable by `#r12`. Topic numbers are not reused until `/clear`, though a custom name like `claude:reviewer` can be added again with a fresh history.
- **Clear & archive (`/clear`)**: Empties the channel and ends provider sessions while keeping agent names/numbers (resetting `<localleader>c` overrides). Messages are archived — never deleted — to `archive/<channel>-<date>-<time>.jsonl` under `stdpath("state")/huddle/groups/`.

### Multiple channels & channel handoffs

- **Switch or create channels**: `/channel review` opens or creates `review` in the current window. `/channel` alone or `:Huddle` opens the channel panel. `main` holds messages from earlier group chats.
- **Channel panel**: Two lines for each channel: what goes on in it (open questions, running and waiting tasks, new answers), and what it is about with its last message. `main` comes first, then the channels that were used last. `▲` needs your answer, a colored `●` has new answers or is running, `○` is idle.
  - `<CR>` opens the channel, `n` creates one, `t` changes what it is about, `m` marks it as read, `A` lists the archived ones, `q` closes. `/` searches as in any buffer.
- **Sidebar (`:Huddle sidebar`)**: The same channels in a split at the left that stays open, as a tree like that of a file explorer, each with the number of new answers. The one in use is highlighted. `main` comes first and the others are sorted by name, so that new messages do not move them. It is updated every second, and `sidebar_width` (default `30`) sets its width.
  - **Tree**: An open channel has its goals (`/goal`, `/delegate`), workflows, messages to several agents, and tasks below it, newest first. A goal has its rounds with their tasks and workflows, and a workflow its steps. `/goal lead#01  R2 1/3` is in its second round, where one of three tasks is done. All that is not over is shown, and the last 5 that are; `… n more` has the rest. A channel that is not open has only its unfinished tasks, with the name of the agent and the state in which they were saved; `<CR>` opens it at the task, and only then can they be retried or cancelled. It also says if the channel may be open in another Neovim.
  - **State**: `▲` needs your answer, `✖` failed, `⊘` blocked, `‖` paused, `●` running, `◷` waiting, `✓` done, `—` cancelled or skipped. What is folded and not over shows the state in it that needs you most, in this order. The channel in use and goals that are not over are unfolded at first.
  - `<CR>` or a double click opens a channel in the window beside it, goes to a goal, workflow or task there, and folds or unfolds a round. `l` unfolds, `h` folds or goes to the parent, `E` and `W` unfold and fold all. On a task, `o` opens its log beside the channel, `r` retries or resumes it, and `x` cancels it.
  - `n`, `t`, `m` and `A` work as in the panel, and `q` or `:Huddle sidebar` closes it. There is one sidebar, which moves to the tab page where you open it.
  - In a channel, `<M-Down>` and `<M-Up>` go to the next and previous one in the same order, also without the sidebar.
  - Commands such as `:Huddle channel` and `:Huddle chat` never open in the sidebar or in the split of a thread, but in the window beside them.
- **Description (`/about rewrite the parser`)**: Says what the channel is about, in one line of up to 200 characters, below its title and in the panel. `/about` alone lets you change it, and an empty text removes it. It is only for you: agents do not get it (use `/pin` for that). It is kept by `/rename`, `/fork`, `/clear`, `/archive`, and `/restore`.
- **Isolation**: Each channel has its own messages, notes, topics, and answer ids (`claude#01` in `review` is separate from `claude#01` in `main`). Channel commands and `<C-c>` act only within the current channel. All channels edit the same working directory, and starting agents are informed about active tasks in other open channels.
- **Search (`/search parser from:dev since:3d`)**: Finds messages that have all the words, in all channels of the directory and in the archive, newest first (up to 200). `from:` takes an agent, a provider, or `me`; `in:` a channel; `since:` and `until:` a date (`2026-12-25`) or how long ago (`12h`, `3d`, `2w`). Choosing one goes to it; archived ones open read-only. Recalled messages are not found.
- **Organize**: `/rename parser` renames the channel (its agents are told), `/archive` moves it to the archive, and `/restore` (or `A` in the channel panel) brings one back with its agents' sessions. Messages archived by `/clear` can be restored under another name. `main` cannot be renamed or archived.
- **Fork (`/fork [name]`)**: Copies the channel to a new one and opens it, for example to try another approach (`main` can be forked too). Messages, answer ids (`#r12`), pins, and agents are copied, and each agent continues in a copy of its CLI session as it was at the time of the fork. The two channels do not affect each other, but they share the same working directory. Without a name it is called `<channel>-fork` (or `<channel>-fork-2`, etc. if taken).
  - Unfinished tasks stay in the original; the fork has only their messages, and an agent that was working is copied from its state before that turn started.
  - An agent whose session cannot be copied starts a fresh session with the messages of its topic. This applies to a `claude` provider with a custom `cmd`, to `agy` if the original session has moved on before the forked agent is first used (its CLI copies only the current state), and to agents invalidated by `/recall`.
- **Background work**: Channels keep running when not visible, preserve unsent prompts, notify on completion, and are reachable via `:Huddle next`.
- **Channel handoff (`/handoff` or `<localleader>h`)**: `/handoff review check the new parser` opens `review` and asks an agent in the current channel to draft its first message (decisions, state, relevant files), landing in `review`'s prompt for you to review and send (or appending to an existing unsent prompt).
  - By default, the last-answering topic writes the draft; mention another topic to choose it (`/handoff review @claude#02 ...`).
  - The draft defaults to `/add <same-provider>`; name target providers without numbers (`/handoff review @codex ...`) to change who receives it. Include `#r12` in the goal to pass that answer to the drafter.
  - `<localleader>h` prompts for the channel name and goal (using the topic at the cursor if on a task title).
- **Naming & cleanup**: Channel names are case-insensitive and allow letters (including Unicode such as `需求`), digits, `-`, `_`, and `.`. An empty channel disappears when closed (`/unpin all`, `/remove all`, `/clear`, then close the buffer; archives remain), unless it has a description (`/about`).

### Context isolation & process lifecycle

- Each session sees its own messages, your notes (older notes are trimmed if too long), referenced `#r12` answers, and outputs it waited for via `after:`, each with the files edited for it. If an agent it waited for gave no answer, or you recalled it, the prompt says so. It does not see other topics directly, but is informed of what others are currently doing and where the full channel JSONL log is stored if needed.
- Each active session runs as its own CLI subprocess. Up to **4 idle processes** are kept warm per channel; older idle ones are stopped and automatically resumed on the next message. Topics whose options were changed with `<localleader>c` are not stopped while idle.

## Completion (`blink.cmp`)

`huddle` registers a native `blink.cmp` source (`huddle.completion.blink`) automatically when `blink.cmp` is loaded (including lazy-loading via `lazy.nvim`). It activates **only inside the prompt area** of a `huddle` buffer, never in regular Markdown files or the transcript area.

| Trigger | Scope / Providers | Source |
| --- | --- | --- |
| `/` | `claude`, `agy`, `codex` (chats & agent logs), channels | Dynamic CLI commands & skills (`claude` `initialize` + `system.init` + `.claude/commands` & `.claude/skills`; `agy` `available_commands_update` + `.agents/skills`, `~/.gemini/config/skills`, `~/.agents/skills`, builtin skills; `codex` `~/.codex/prompts`) in single chats and agent logs; channel slash commands in channels |
| `$` | `codex` | Native Codex skills from `skills/list` (auto-refreshed on `skills/changed`, with disk fallback); referencing `$skill` attaches structured `{ type = "skill", name, path }` entries to `turn/start` |
| `@` | all | Workspace files & directories relative to session `cwd` (`fd` / `rg` / `git` / Lua fallback, open buffers prioritized), plus channel topics in channels, except leads and workers added by `/delegate` |
| `#` | channels & their logs | Answer references (`#r1`, `#r2`, ...) with Markdown preview documentation |
| `after:` | channels & their logs | Agents mentioned earlier in the message and agents with unfinished tasks, including after a comma (`after:dev,`) |
| `/add ` | channels | Configured providers; also after a comma (`/add claude,`); then `model:`, `effort:`, and `role:` with their values. For `codex` and `agy`, the CLI is asked once for its models and the efforts of each; `effort:` offers those of the chosen model |
| `/channel ` | channels | Channels of the current directory with live status |
| `/cancel ` | channels | Topics with unfinished tasks and `all` |
| `/remove `, `/reset `, `/focus `, `/context ` | channels | Channel agents and `all` (not for `/context`) |
| `/delegate `, `/goal ` | channels | Providers in `delegate.providers`, and agents you added on those providers without a role |
| `/retry ` | channels | Topics with failed or paused tasks and `all` |

Workers added by `/delegate` appear in `/reply @` while running, in management commands and in `after:` when eligible. Channel completion omits automatically added leads such as `lead#01` from all agent lists, including `/reply @`, management commands and `after:`. To reply, select a running task (`/reply #t1`) or an answer (`/reply #r1`).

Optional explicit `blink.cmp` configuration (not required when auto-registration is enabled):

```lua
{
  "saghen/blink.cmp",
  opts = {
    sources = {
      per_filetype = {
        markdown = { inherit_defaults = true, "huddle" },
      },
      providers = {
        huddle = {
          name = "Huddle",
          module = "huddle.completion.blink",
          min_keyword_length = 0,
          score_offset = 100,
        },
      },
    },
  },
}
```

Configuration defaults in `require("huddle").setup({ completion = ... })`:

```lua
completion = {
  enabled = true,
  blink = true,
  max_files = 5000,
  file_cache_ttl_ms = 10000,
  include_hidden = false,
  ignore_dirs = { ".git", "node_modules", ".venv", "__pycache__", "target", "dist", "build" },
}
```

## Buffer Keymaps (all configurable via `opts.keymaps`)

| Mode | Key | Option | Action |
| --- | --- | --- | --- |
| `i` | `<C-s>` | `send_insert` | Send prompt |
| `n` | `<CR>` | `send` | Send prompt (in prompt area) / open agent log (channel task header) / toggle Thought or Tool block |
| `n` | `i` | `focus_prompt` | Jump to prompt and enter Insert mode (when in transcript; `<C-o>` in Normal mode returns) |
| `n` | `za` | `toggle_block` | Toggle Thought/Tool block or card, or the answer of one of its lines, at cursor |
| `n` | `<C-c>` | `cancel` | Cancel active turn (channel: task or workflow at cursor, or latest unfinished task or workflow) |
| `n` | `<localleader>p` | `approve_select` | Pick permission response (direct bindings `allow_once`, `allow_always`, `reject`, `reject_reason` default to `false`) |
| `n` | `<localleader>c` | `select_config` | Chat or agent log: switch config option (mode, model, effort, etc.) |
| `n` | `<localleader>s` | `stop` | Stop session subprocess |
| `n` | `<localleader>h` | `handoff` | Hand off to a new chat (single chat / agent log) or another channel (channel) |
| `n` | `<localleader>v` | `review` | Single chat only: review the last answer and uncommitted changes with another provider |
| `x` | `<localleader>q` | `quote` | Quote the selected transcript text in the prompt with a comment; repeat to collect several |
| `n` | `<localleader>f` | `changed_files` | Open files edited in the turn at cursor (or the last turn) in the quickfix window |
| `n` | `<localleader>o` | `tool_output` | Show the full output of the tool block at cursor (`q` closes) |
| `n` | `<localleader>e` | `edit_message` | Channel: edit a waiting/queued/blocked message at cursor |
| `n` | `<localleader>i` | `send_now` | Channel: add the queued message at cursor to the running turn (`claude`, `codex`) |
| `n` | `<localleader>u` | `recall` | Channel: recall the message or answer at cursor |
| `n` | `<localleader>r` | `retry` | Channel: retry or resume the task at cursor |
| `n` | `<localleader>t` | `tasks` | Channel: open the task panel |
| `n` | `<localleader>a` | `reply_answer` | Channel: on a task title, add instructions or reply to its answer in a popup |
| `n` | `<localleader>z` | `focus_topic` | Channel: show only the agent at cursor, or all again |
| `n` | `o` | `title_thread` | Channel: on the line of a title, open its log in a split at the right |
| `n` | `r` | `title_reply` | Channel: on the line of a title, same as `reply_answer` |
| `n` | `c` | `title_edit` | Channel: on the line of a title, same as `edit_message` |
| `n` | `p` | `title_question` | Channel: on the line of the title of an answer, go to the message that it is for |
| `n` | `<M-Down>` / `<M-Up>` | `next_channel` / `prev_channel` | Channel: open the next / previous channel, in the order of the sidebar |
| `n` | `#` | `refer_answer` | Channel: on a task title or status line, append its `#r12` reference to the prompt |
| `n` | `gf` | *(built-in)* | Channel & log: open task log on a title/status line, jump to `#r12`, or fall back to standard `gf` |
| `n` | `]]` / `[[` | `next_prompt` / `prev_prompt` | Next / previous message of yours |
| `n` | `<C-p>` / `<C-n>` | `older_input` / `newer_input` | In the prompt: earlier / later message of yours |
| `n` | `]c` / `[c` | `next_change` / `prev_change` | Next / previous file change |
| `n` | `]e` / `[e` | `next_error` / `prev_error` | Next / previous error |

## Visuals & Highlights

- **Rails & token highlights**: Each message has a color-coded bar at the left by author, and your messages get a subtle background tint. In channels, `@mentions`, `#r12`, `after:`, and channel slash commands are highlighted both in messages and live as you type (in agent logs, channel commands are not highlighted).
- **Your messages at the right**: Your messages are shown as a rounded bubble at the right edge, with your name and avatar above it. The bubble sizes to its text, up to three quarters of the window, while agents write from the left edge. Only the display changes: searching and copying work on the plain Markdown text. In windows narrower than 60 columns, and while windows of different widths show the same chat, they use the whole width. Set `user_align = "left"` to always keep them at the left.
- **Quoted message above each answer**: In a channel, a card below the title of an answer shows which message it is for: who wrote it, when, and its first two lines. So answers that come late or in another order can still be told apart. `+1 earlier` means that it also answers messages that were added to its turn. The result of a workflow quotes the goal. The card is only drawn, so searching and copying do not see it. Its colors are `HuddleQuote`, `HuddleUserQuote`, and `HuddleAgent1Quote` to `HuddleAgent6Quote`.
- **Live winbar**: Channel winbars show up to four agents (busy ones first) with status icons: spinner (working), `▲` (needs your answer), `◷` (waiting), `⊘` (blocked), `‖` (paused), `●` (idle), or `○` (not running). Single chats show provider, active options, and status. Disable with `winbar = false`.
- **Avatars**: Every title displays an avatar over the `##` heading (`##` stays in the underlying Markdown buffer): a person icon for you and a provider icon for agents (`✦` agy, `✻` claude, `⬢` codex). Named agents display their provider alongside (`dev (claude)`). Agents in a channel cycle through six distinct accent colors in order of appearance.

The default user icon requires a [Nerd Font](https://www.nerdfonts.com). Any 1- or 2-cell icon or emoji works instead:

```lua
opts = {
  avatars = { user = "🧑", claude = "✻", agent = "🤖" }, -- `agent` is the fallback icon
}
```

Colors derive automatically from your colorscheme. To customize them, override `HuddleUser` and `HuddleAgent1`–`HuddleAgent6` (titles), or append `Line` (backgrounds), `Avatar`, or `Mention`; `HuddleUserBorder` styles the rounded bubble outline. Token and chrome groups include `HuddleMention`, `HuddleRef`, `HuddleDep`, `HuddleCmd`, `HuddleUnread`, `HuddleMeta` (right side of titles), and `HuddleActionHint` (inline key hints).

## Testing

The automated test suite uses mock CLI servers (`tests/mock_cli_servers.py`). Real CLI verification is tracked in the [Providers & CLI Integration](#providers--cli-integration) table above.

```bash
nvim --headless -u NONE -l tests/run_tests.lua                            # full suite
nvim --headless -u NONE -l tests/run_tests.lua channel_edit permission    # specific specs
TEST_SHARD=1/4 nvim --headless -u NONE -l tests/run_tests.lua             # shard for parallel runs
```

Specs live in `tests/spec/*_spec.lua` with shared utilities in `tests/helpers.lua`. New spec files are discovered automatically.
