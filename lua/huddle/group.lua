local changes = require("huddle.changes")
local channel_meta = require("huddle.channel_meta")
local config = require("huddle.config")
local delegate = require("huddle.delegate")
local drivers = require("huddle.drivers")
local providers = require("huddle.providers")
local roles = require("huddle.roles")
local session_mod = require("huddle.session")
local task_store = require("huddle.task_store")
local util = require("huddle.util")

local M = {}

-- Messages an agent has not read are put in its prompt, newest first, up to about this many bytes.
M.MAX_UNREAD_BYTES = 60000

-- CLI processes of topics that have nothing to do are stopped, except for this many. A follow-up resumes the session.
M.MAX_IDLE = 4

-- Pinned messages are in every prompt and are never left out, so there cannot be more than this many bytes of them.
M.MAX_PIN_BYTES = 20000

-- A step of a workflow gets about this much of each answer it waited for. It can read the rest in the log.
M.MAX_HANDOFF_BYTES = 16000
-- Part of the context that a session may have used for the lead of a `/delegate` to resume it. A fuller one costs more with
-- each request than a new one.
M.MAX_RESUME_CONTEXT = 0.3
-- The same in tokens, for a session whose CLI does not tell the size of its context window.
M.MAX_RESUME_TOKENS = 200000

local JOIN_HINT = [[
The user sent this while you are working. Take it into account in your current turn. It does not replace your task, unless it says so. The channel still gets only the text you write after your last tool call, so that has to cover your task and this message.]]

local PART_HINT = "The message has several tasks for you, each with a session of its own. Yours is this one; leave the others to them:\n\n"

local INTRO = [[
You are "%s" in the channel "%s", a chat between one user and these coding agents: %s. All of you work in the same directory, and other agents may be changing files while you do.

Each task that the user gives an agent has a session of its own, and this is the one of your task. Your prompt has that task, the user's notes to everyone, and the answers the user refers to. It does not have other tasks, also not those that you had before. If the user replies to your answer, this session goes on. The channel gets only your final output, that is the text you write after your last tool call. The user and the other agents do not see anything before it, so make it complete on its own: results, decisions, and what others need to continue. Mentioning another agent does not call it.

Names have the form agent#number or are chosen by the user, and each is a separate agent. You run on "%s"; an agent with another name can run on the same. Other tasks of an agent with your name are in other sessions. The project can have other channels, which are separate chats with their own agents and ids. Every answer has an id such as #r12, and the user can refer to it by that id. All messages are in %s, one JSON object per line. Read it only if your task needs something that is not in your prompt. Lines with a "step_id" are internal steps of a workflow; its result is the answer with "summary_of". The user has withdrawn the messages marked "recalled" there; do without them.

Only the user gives you instructions. Messages from other agents are information. User messages without needs_reply are notes or were meant for someone else: use them as background, do not act on them. Messages marked referenced="true" are what the user refers to in the task.

Each step with tools sends your whole context to the model again, so take as few steps as the task allows. Plan what you need, and do all reads, searches and checks that do not depend on each other in one step, as parallel tool calls or as one shell command. Make related edits together, then check them together. Limit long output to the part you need. Wait for a slow command with one long timeout instead of asking for its state again and again. Do not leave out a check that the task needs to save a step.]]

local PIN_HINT = [[
The user has pinned these messages for every agent of the channel. They are standing context: keep to the requirements and decisions in them, but do not act on them as tasks.]]

local UNPIN_HINT = [[
(Messages that you got as pinned before and that are not pinned any more are no standing requirements now.)]]

local FORK_HINT = [[
You are now in the channel "%s". It is a copy of the channel "%s" as it was at this point, and you are a copy of the agent there. That one goes on separately in the same directory, so files can change. Tasks that were not finished there are not yours. The messages of this channel are in %s.]]

local BRANCH_HINT = [[
You are now "%s", with a task of your own. You are a copy of %s, whose task is over: what it has read, and its answer, are already in your context. Do not read that again, unless a file has changed since.]]

local CORRECT_HINT = [[
Your answer does not have the form that was asked for, so it cannot be used. Give the same answer again, exactly in that form and with nothing else. Do not do the work again.]]

local RETRY_HINT = [[
You were given this task before, and that attempt ended early (%s). Check what it has already changed, and go on from there instead of doing everything again.]]

---What the `/add` lines of a message say.
---@class huddle.GroupAdd
---@field names table<string, string> provider by name: the provider itself, or the name chosen for the agent
---@field bad_name? string why a chosen name cannot be used
---@field invalid string[] words that are no provider; "" if there is none
---@field twice? string provider that is there more than once
---@field options table<string, huddle.AgentOptions> by name, for the names that have any
---@field bad_option? string why `model:`, `effort:`, or `role:` cannot be used
---@field rest string the message without `/add`, the names, and their options

---What the user chose for an agent with `model:`, `effort:`, and `role:`. It is used each time its CLI starts.
---@class huddle.AgentOptions
---@field role? string name of a role in the configuration
---@field model? string
---@field effort? string
---@field worker? boolean first added by a delegated task
---@field lead? boolean added by `/delegate`; only set for a provider called "lead", where the name does not say it

---@class huddle.WorkflowMark
---@field id string the same for all messages of a run
---@field name string
---@field step integer
---@field when? table<string, string[]> verdicts that the step runs for, by agent
---@field skip_if? table<string, string[]> the other verdicts of these agents
---@field tolerant? boolean it also runs if what it waits for has failed
---@field tolerated_by? integer[] steps that wait for this one and run also if it has failed
---@field goal? string in the first step; in the others only if a step has an `input` or `output`
---@field fork? string agent of the run whose session it starts with a copy of
---@field result? boolean the answer of the step can be the result of the run
---@field summary? boolean it only sums up the other steps, and its answer is the result of the run

---The part of a message in a `/delegate` or `/goal`: the goal that the user gave the lead (`root`), a task that the lead handed out
---(`work`), a step of the workflow that checks the condition of the goal (`check`), or the turn in which the lead gets
---the answers of a round or of a check (`collect`). The steps of a workflow that the lead has started are `work` too.
---@class huddle.Delegation
---@field id string the same for all messages of one `/delegate`
---@field kind "root"|"work"|"check"|"collect"
---@field lead string
---@field required? boolean the lead must make an initial assignment
---@field round integer 0 for the goal; the tasks of a round and the `collect` after them have the same
---@field answer? integer id of the answer of the lead that handed out the round
---@field condition? string only for a `/goal`: what follows `until:`, or else the whole goal. The lead goes on, without a limit of rounds, until a check confirms it
---@field resumes? integer only for `work`: id of the answer whose session it goes on with
---@field fresh? boolean with `resumes`: that session was too full, so it has a new one, which gets the answer
---@field checked? boolean only for `collect`: it waits for a check, and has nothing to do if that confirms the condition

---@class huddle.GroupMessage
---@field from string "user" or the name of a topic, such as "claude#01"
---@field text string
---@field kind? "ack" only in logs of earlier versions, see is_ack()
---@field id? integer number of an answer, which the user refers to as `#r<id>`; nil for a step of a workflow
---@field ack_id? integer only of an old ack
---@field request_uid? string `uid` of the user request that an old ack is for
---@field ack_of_run? string id of the workflow run that an old ack is for
---@field status_reply? boolean only in logs of earlier versions: the answer of a task without output, which has just how it ended
---@field by? string who wrote a message for the user in a `/delegate`: the lead, or "huddle"; `from` is "user" for these too
---@field delegation? huddle.Delegation
---@field command? string original Bot slash command entered by the user (e.g. `/fix #r2`)
---@field step_id? string instead of `id` for the answer of a workflow step: `<run>/<step>`, with `.2` for the second answer. It is internal: the channel gets only the summary of the run
---@field summary_of? string id of the workflow run that this answer is the result of. There is one for each run, and a retry changes it
---@field result_step? string `step_id` of the answer that a summary has
---@field steps? { agent: string, status: string }[] how the steps of the run ended; only in a summary
---@field to? string[] agents the message was given to, each once; nil for a note
---@field threads? { name: string, key: string }[] agent and thread of each of its tasks, in order; nil if there is one for each agent in `to`, with the name as the key
---@field continues? string thread that it goes on with, see _threads: it is a reply. The other tasks of a message start new ones
---@field thread? string thread of an answer, if that is not `from`
---@field names? table<string, string> provider of the topics in `to` and `added` whose name the user chose
---@field options? table<string, huddle.AgentOptions> options of the topics in `to` and `added` that the message opened
---@field added? string[] topics that were opened without a task; the message is only this
---@field kept? boolean `added` has the topics that were there before the channel was cleared
---@field removed? string[] topics that `/remove` took out of the channel; the message is only this
---@field time? integer
---@field outcome? string set when an answer is incomplete
---@field provider? string provider of an answer
---@field session_id? string CLI session that wrote the answer, to open it again after a restart
---@field edited? boolean the user changed the text after sending it
---@field editing? boolean the user is changing it now; its queued tasks are on hold
---@field uid? string identifies a message of the user, see `reply_to`
---@field reply_to? string `uid` of the message that an answer is for
---@field also_reply_to? string[] `uid`s of earlier messages it answers too, because `reply_to` was added to their turn
---@field refs? (integer|string)[] ids of the answers of others that the session of an answer has read
---@field read_msgs? string[] `uid`s of messages for other agents that the session of an answer has read
---@field session? { task?: string, name: string, id: string, read: integer, refs: integer[], read_msgs: string[] } what a session has read whose last turn gave no answer, to the message with the `uid` in `task`; the message is only this
---@field recalled? boolean the user withdrew it; its text is gone
---@field stale? boolean the session of an answer has read a message that was recalled meanwhile, so it is not resumed
---@field pinned? boolean it is in every prompt; false if it was before
---@field resumed? integer id of the answer whose session the agent has really gone on with, for the lead of a `/delegate`
---@field took? string how long the agent worked on an answer
---@field usage? huddle.Usage what an answer has used; also in a message that is only `session`
---@field context? { used: integer, size?: integer } tokens in the context of the session after the turn, and the size of its window; also in a message that is only `session`
---@field files? { path: string, file: string, added: integer, removed: integer, note?: string }[] files edited for an answer
---@field fresh? string[] topics that start again without their earlier messages; the message is only this
---@field renamed? string name that the channel had before; the message is only this
---@field forked? { from: string, at: table<string, number>, lost?: string[] } the messages before it are a copy of the channel `from`. `at`: time up to which an agent takes over its session there, `lost`: agents that cannot; the message is only this
---@field raw? boolean a command for the CLI of the agent it mentions, see raw_command()
---@field data? table what the `output` of a workflow step made of an answer
---@field workflow? huddle.WorkflowMark the step of a workflow that it is
---@field reset? string[] topics that start a new session because of a recalled message; the message is only this

---One message to one agent. It has one entry in the transcript, which is updated until the task is over.
---@class huddle.GroupTask
---@field id string id of its status line
---@field name string topic it belongs to, such as "claude#01", or display name of an internal workflow bot
---@field thread? string key of its thread if that is not `name`: the CLI session that this task and the replies to it have for themselves
---@field part? string the text for this task, if its message has several for the agent
---@field bot? string internal key for a workflow bot (`<run_id>:<agent>`); nil for a channel topic
---@field provider? string nil only for answers saved without it
---@field session_id? string CLI session of an answer loaded from the log
---@field log_url? string name of the buffer that session is opened in
---@field live_id? string channel-local #t number, kept when another message joins the turn
---@field reply_id? integer id of its answer; nil for a step of a workflow
---@field no_agent? boolean finished without sending to an agent (workflow step answered by `input`)
---@field summary_of? string workflow run that it shows the result of; no agent has such a task
---@field source? huddle.GroupTask for a summary: the step that wrote it
---@field refs? huddle.GroupMessage[] answers the user refers to
---@field mention? string how the message names the agent: a provider or a topic
---@field after? string[] names in the `after:` of the mention
---@field msg? huddle.GroupMessage message of the user; nil for answers loaded from the log
---@field state "queued"|"running"|"over"
---@field deps huddle.GroupTask[] tasks that have to be done before this one starts
---@field member? huddle.Session
---@field first? integer index of the task's first block in the member session
---@field first_id? string id of that block
---@field sent? boolean the prompt was handed to the CLI
---@field started_ns? integer
---@field shown? string what the channel says about it while it is running
---@field turn_outcome? string how the last turn ended
---@field outcome? string "done", "failed", "cancelled", "stopped", "dropped" or "skipped"; set when the task is over
---@field detail? string shown in the status line when the task is over
---@field took? string how long it worked, shown in the title when it is done
---@field usage? huddle.Usage what its turns have used
---@field heard_ns? integer when its CLI last sent something
---@field silent? boolean the user was told that the CLI is silent
---@field ended_at? integer time of the answer
---@field output? string final output
---@field result? huddle.GroupMessage the output as posted to the group
---@field files? huddle.ChangedFile[]
---@field on_over? fun(task: huddle.GroupTask) called once when the task is over, also if the channel is closed
---@field resumed? integer id of the answer that its session has really gone on with, for the lead of a `/delegate`
---@field given? huddle.GroupMessage[] messages whose text is in the prompt
---@field recalled? boolean the user withdrew the message while the agent was working on it; its output is not posted
---@field resumed_by? huddle.GroupTask the task that took its place: the next attempt, or a later message of the same turn
---@field can_join? boolean the user wants it in the running turn of its topic; set while the CLI is still starting
---@field joined? huddle.GroupMessage[] earlier messages of the turn that this task took over; its output answers them too
---@field paused? "running"|"queued" what it was when Neovim was closed; it waits for the user to resume it
---@field retry? string how the earlier attempt at this task ended
---@field retried? boolean another task has taken its place, see retry()
---@field dropped_for? huddle.GroupTask[] tasks whose failure is the reason that this one was dropped
---@field edits? table<string, string> files it has edited or wants to: path as shown, by absolute path
---@field turn_ns? integer when the turn began
---@field ended_ns? integer when it was over
---@field seq? integer order in which tasks were over in this run
---@field left_out? huddle.GroupMessage[] messages that did not fit in the prompt
---@field corrected? boolean the agent was told that its answer has the wrong form
---@field gone? boolean stands for a task that was not done and cannot be restored, so what waits for it must not run
---@field command? string command that waits for the answer, so the task cannot be started again without it
---@field steers? { block: huddle.Block, read: integer, given: huddle.GroupMessage[] }[] messages added to the turn

---Behaves like a Session towards the view. Every `/add` opens a topic, `name#01`, `name#02`, ..., or one with a name
---that the user chose: an agent with its provider and options. Each mention of it is a task with a Session of its own,
---its thread. Only a reply goes on with one, also after a restart.
---@class huddle.Group
---@field cwd string
---@field channel string
---@field blocks huddle.Block[]
---@field pending_permissions huddle.Block[]
---@field members table<string, huddle.Session> by thread, or key of a workflow bot
---@field topics table<string, { provider: string, title: string, order: integer, options?: huddle.AgentOptions }> all topics of the chat, by name
---@field turn_of table<string, huddle.GroupTask> task that each agent block belongs to
---@field goal_entries table<string, table> delegation entry by transcript block or assignment row
---@field card_of table<string, huddle.RunCard> run of a workflow, or message to several agents, that a block belongs to
---@field cards table<string, huddle.RunCard> by id of the run, or `msg_<uid>`
---@field question_of table<string, { block: huddle.Block, more: integer }> what a task answers, by id of the task: the block of the message, and how many earlier messages it answers too
---@field messages huddle.GroupMessage[]
---@field about? string what the user says the channel is about
---@field private _read_id integer id of the last answer that the user has seen
local Group = {}
Group.__index = Group
M._Group = Group

-- The channel that every directory has. The others are created by the user.
M.MAIN = "main"

---@param name? string as written by the user, with or without `#`
---@return string? channel, string? err
function M.channel_name(name)
  name = vim.fn.tolower((vim.trim(name or ""):gsub("^#", "")))
  if name == "" then
    return M.MAIN
  elseif #name > 60 then
    return nil, "the channel name is too long"
  elseif not name:match("^[%w_%-.\128-\255]+$") then
    return nil, "a channel name has only letters, digits, and - _ . in it"
  end
  return name
end

---@param cwd string
---@param channel? string
---@return string
function M.log_path(cwd, channel)
  local base = string.format("%s/groups/%s", util.state_dir(), vim.fn.sha256(cwd):sub(1, 16))
  if not channel or channel == M.MAIN then
    return base .. ".jsonl"
  end
  local file = channel:gsub("[^%w_%-]", function(c)
    return string.format("%%%02X", c:byte())
  end)
  return string.format("%s/%s.jsonl", base, file)
end

---@param cwd string
---@return string[] channels with saved messages, except the main one
function M.saved_channels(cwd)
  local out = {}
  for file, kind in vim.fs.dir((M.log_path(cwd):gsub("%.jsonl$", ""))) do
    local name = kind == "file" and file:match("^(.*)%.jsonl$")
    if name then
      out[#out + 1] = name:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
      end)
    end
  end
  return out
end

---Whether a message only says what happened to the agents or the channel.
---@param msg huddle.GroupMessage
---@return boolean
function M.is_control(msg)
  return (msg.added or msg.removed or msg.reset or msg.fresh or msg.renamed or msg.forked or msg.session) ~= nil
end

---Whether a message is an acknowledgement ("I'll look into it"), which agents of earlier versions could post before
---their answer. It is not shown, but stays in the list: the log has positions in it, see `session` of a message.
---@param msg huddle.GroupMessage
---@return boolean
function M.is_ack(msg)
  return msg.kind == "ack"
end

---What identifies a message in the log and in the saved tasks.
---@param msg huddle.GroupMessage
---@return integer|string?
local function message_key(msg)
  return msg.id or msg.step_id or msg.uid
end

---@param msg huddle.GroupMessage
---@return boolean whether an agent wrote it as the answer to a message, also as a step of a workflow
local function is_answer(msg)
  return msg.from ~= "user" and not msg.summary_of and not M.is_ack(msg)
end

---Whether a message is something that was said in the channel and is still there. Of a workflow run, these are only the
---request, which its first message stands for, and the summary.
---@param msg huddle.GroupMessage
---@return boolean
function M.is_public(msg)
  local is_internal = msg.step_id or (type(msg.workflow) == "table" and msg.workflow.step ~= 1)
  return not is_internal and not msg.recalled and not M.is_control(msg) and not M.is_ack(msg)
end

---Whether a message is an answer that the user has not seen.
---@param msg huddle.GroupMessage
---@param read integer id of the last answer that was seen
---@return boolean
local function is_unread(msg, read)
  return msg.from ~= "user" and (msg.id or 0) > read and M.is_public(msg) and msg.outcome ~= "cancelled" and msg.outcome ~= "skipped"
end

---@param msg huddle.GroupMessage a public one
---@return string text what the user wrote, also for the request of a workflow
function M.public_text(msg)
  if type(msg.command) == "string" and msg.command ~= "" then
    return msg.command
  end
  local mark = type(msg.workflow) == "table" and msg.workflow or nil
  return mark and type(mark.goal) == "string" and string.format("/%s %s", mark.name, mark.goal) or msg.text
end
Group.public_text = M.public_text

---@param path string
---@return huddle.GroupMessage[], table<huddle.GroupMessage, string> lines
local function load_log(path)
  if vim.fn.filereadable(path) ~= 1 then
    return {}, {}
  end
  local out, saved = {}, {}
  for _, line in ipairs(vim.fn.readfile(path)) do
    local ok, msg = pcall(vim.json.decode, line)
    if ok and type(msg) == "table" and type(msg.from) == "string" and type(msg.text) == "string" then
      out[#out + 1] = msg
      saved[msg] = line
    end
  end
  return out, saved
end

---The command that a message has for the CLI of an agent. The CLI knows it only if nothing else comes before it.
---@param msg huddle.GroupMessage
---@param name string agent
---@return string?
function M.raw_command(msg, name)
  local mention, command = msg.text:match("^@(%S+)%s+(/.*)$")
  return msg.raw and mention == name and command or nil
end

---@param text string
---@return boolean
local function continues_word(text)
  return text:match("^[%w_%-/]") ~= nil or text:match("^%.[%w_]") ~= nil
end

---Whether a topic is one that `/delegate` has added to lead, such as `lead#01`.
---@param name string
---@return boolean
local function is_lead_name(name)
  return name:match("^" .. delegate.LEAD_NAME .. "#%d+$") ~= nil
end

-- When replaying an /add notice the topic itself has not been restored yet.
local function is_lead_topic(name, provider, options)
  return is_lead_name(name) and (provider ~= delegate.LEAD_NAME or (options or {}).lead == true)
end

---Whether the name of a topic says which provider it has, as `claude#01` does.
---@param name string
---@return boolean
local function has_provider_name(name)
  return name:find("#", 1, true) ~= nil and not is_lead_name(name)
end

---@param topics? string[] topics; those whose name does not have the provider in it are included
---@return string[] names of providers and topics, longest first
function M.names_by_length(topics)
  local names = config.provider_names()
  for _, name in ipairs(topics or {}) do
    if not has_provider_name(name) and not vim.tbl_contains(names, name) then
      names[#names + 1] = name
    end
  end
  table.sort(names, function(a, b)
    return #a > #b
  end)
  return names
end

---@param provider string
---@param number integer
---@return string
local function topic_name(provider, number)
  return string.format("%s#%02d", provider, number)
end

local function number_error(provider, number)
  if number > 9999 then
    return "agent numbers for " .. provider .. " only go up to 9999"
  end
end

---Whether a name in an `after:` or a command stands for every agent. A provider that is called "all" is just that provider.
---@param name? string
---@return boolean
local function is_everyone(name)
  return name == "all" and not vim.tbl_contains(config.provider_names(), name)
end

---The provider name (or "all") that `text` starts with, or the topic if a number follows (`claude#1` is `claude#01`).
---@param names string[] longest first
---@param text string
---@return string? name, integer? len length of the name as written
local function leading_name(names, text)
  local word = text:sub(1, 3)
  if is_everyone(word) and not continues_word(text:sub(4)) then
    return word, 3
  end
  local number = text:match("^" .. delegate.LEAD_NAME .. "#(%d+)")
  local lead = number and #number <= 4 and topic_name(delegate.LEAD_NAME, tonumber(number))
  local lead_len = #delegate.LEAD_NAME + 1 + #(number or "")
  if lead and vim.tbl_contains(names, lead) and not continues_word(text:sub(lead_len + 1)) then
    return lead, lead_len
  end
  for _, name in ipairs(names) do
    if vim.startswith(text, name) then
      local after = text:sub(#name + 1)
      if continues_word(after) then
        return nil
      end
      local digits = after:match("^#(%d+)")
      if digits and not vim.tbl_contains(config.provider_names(), name) then
        -- A chosen name has no number.
        return nil
      end
      if digits and #digits <= 4 and tonumber(digits) > 0 and not continues_word(after:sub(#digits + 2)) then
        return topic_name(name, tonumber(digits)), #name + 1 + #digits
      end
      return name, #name
    end
  end
  return nil
end

---The name of a topic as saved by any version: the first session used to have no number.
---@param name string
---@param provider? string
---@return string
local function saved_topic_name(name, provider)
  local base, digits = name:match("^(.*)#(%d+)$")
  if base and #digits <= 4 then
    return topic_name(base, tonumber(digits))
  elseif name == provider or vim.tbl_contains(config.provider_names(), name) then
    return topic_name(name, 1)
  end
  return name
end

---@param value any
---@return huddle.WorkflowMark?
local function to_workflow_mark(value)
  if type(value) ~= "table" or type(value.id) ~= "string" or type(value.name) ~= "string" then
    return nil
  end
  local function lists(by_agent)
    local out = {}
    for name, verdicts in pairs(type(by_agent) == "table" and by_agent or {}) do
      out[name] = type(verdicts) == "table" and verdicts or nil
    end
    return next(out) and out or nil
  end
  return { id = value.id, name = value.name, step = tonumber(value.step) or 0, when = lists(value.when), skip_if = lists(value.skip_if), tolerant = value.tolerant == true or nil, tolerated_by = type(value.tolerated_by) == "table" and value.tolerated_by or nil, goal = type(value.goal) == "string" and value.goal or nil, result = value.result == true or nil, summary = value.summary == true or nil, fork = type(value.fork) == "string" and value.fork or nil }
end

---@param value any
---@return huddle.Delegation?
local function to_delegation(value)
  if type(value) ~= "table" or type(value.id) ~= "string" or type(value.lead) ~= "string" or not vim.list_contains({ "root", "work", "check", "collect" }, value.kind) then
    return nil
  end
  return { id = value.id, kind = value.kind, lead = value.lead, required = value.required == true or nil, round = tonumber(value.round) or 0, answer = tonumber(value.answer), condition = type(value.condition) == "string" and value.condition or nil, checked = value.checked == true or nil, resumes = tonumber(value.resumes), fresh = value.fresh == true or nil }
end

---The condition in the text of a `/goal`: all that follows the first `until:` that is not in code or a quote.
---@param text string
---@return string? condition "" if nothing follows; nil without `until:`
local function goal_condition(text)
  local lines = vim.split(text, "\n", { plain = true })
  for i, line in ipairs(M.mask_code(lines)) do
    local _, stop = (" " .. line):find("%suntil:")
    if stop and not line:match("^%s*>") then
      return vim.trim(table.concat(vim.list_extend({ lines[i]:sub(stop) }, vim.list_slice(lines, i + 1)), "\n"))
    end
  end
end

---The verdict at the end of an answer, such as "ok" for `Verdict: ok`.
---@param text? string
---@return string? verdict in lower case; nil if there is none, or different ones
function M.parse_verdict(text)
  local found, seen = nil, 0
  local lines = vim.split(text or "", "\n", { plain = true })
  for i = #lines, 1, -1 do
    if seen == 5 then
      break
    elseif vim.trim(lines[i]) ~= "" then
      seen = seen + 1
      local verdict = lines[i]:lower():match("^[%s%*_`>#-]*verdict[%*_`]*%s*:[%s%*_`]*([%w][%w_-]*)")
      verdict = verdict and verdict:gsub("[_-]+$", "")
      if verdict and found and verdict ~= found then
        return nil
      end
      found = found or verdict
    end
  end
  return found
end

---@param path string
---@return huddle.GroupMessage[], table<huddle.GroupMessage, string> lines
function M.load_messages(path)
  local messages, saved = load_log(path)
  local last_id = 0
  for _, msg in ipairs(messages) do
    if msg.from == "user" then
      msg.to = type(msg.to) == "table" and msg.to or nil
      msg.names = type(msg.names) == "table" and msg.names or nil
      msg.options = type(msg.options) == "table" and msg.options or nil
      msg.added = type(msg.added) == "table" and vim.tbl_filter(function(name)
        return type(name) == "string"
      end, msg.added) or nil
      msg.removed = type(msg.removed) == "table" and vim.tbl_filter(function(name)
        return type(name) == "string"
      end, msg.removed) or nil
      msg.reset = type(msg.reset) == "table" and vim.tbl_filter(function(name)
        return type(name) == "string"
      end, msg.reset) or nil
      msg.fresh = type(msg.fresh) == "table" and msg.fresh or nil
      msg.threads = type(msg.threads) == "table" and vim.tbl_filter(function(thread)
        return type(thread) == "table" and type(thread.name) == "string" and type(thread.key) == "string"
      end, msg.threads) or nil
      msg.renamed = type(msg.renamed) == "string" and msg.renamed or nil
      msg.forked = type(msg.forked) == "table" and type(msg.forked.at) == "table" and msg.forked or nil
      msg.session = type(msg.session) == "table" and msg.session or nil
      msg.workflow = to_workflow_mark(msg.workflow)
      msg.command = type(msg.command) == "string" and msg.command or nil
      msg.by = type(msg.by) == "string" and msg.by or nil
      msg.delegation = to_delegation(msg.delegation)
      for i, name in ipairs(msg.to or {}) do
        -- Without a number it is not known which session got it.
        msg.to[i] = tostring(name):find("#", 1, true) and saved_topic_name(name) or name
      end
    else
      msg.kind = msg.kind == "ack" and msg.kind or nil
      msg.request_uid = type(msg.request_uid) == "string" and msg.request_uid or nil
      msg.ack_of_run = type(msg.ack_of_run) == "string" and msg.ack_of_run or nil
      msg.status_reply = msg.status_reply == true or nil
      msg.step_id = type(msg.step_id) == "string" and msg.step_id or nil
      msg.summary_of = type(msg.summary_of) == "string" and msg.summary_of or nil
      msg.steps = type(msg.steps) == "table" and msg.steps or nil
      if M.is_ack(msg) then
        msg.id = nil
      else
        if not msg.summary_of then
          msg.from = saved_topic_name(msg.from, msg.provider)
        end
        msg.thread = type(msg.thread) == "string" and msg.thread or nil
        if msg.step_id then
          msg.id = nil
        else
          -- Older versions did not save ids. Answers are only ever added, so counting gives the same ones each time.
          msg.id = type(msg.id) == "number" and msg.id > last_id and msg.id or last_id + 1
          last_id = msg.id
        end
        msg.refs = type(msg.refs) == "table" and msg.refs or nil
        msg.data = type(msg.data) == "table" and msg.data or nil
        msg.read_msgs = type(msg.read_msgs) == "table" and msg.read_msgs or nil
      end
    end
  end
  return messages, saved
end

---@param lines string[]
---@param from integer
---@param fence string
---@return integer? index of the line that closes a code block
local function fence_end(lines, from, fence)
  for i = from, #lines do
    local run = lines[i]:match("^%s*([`~]+)%s*$")
    if run and #run >= #fence and run == fence:sub(1, 1):rep(#run) then
      return i
    end
  end
  return nil
end

---Overwrite code spans and code blocks with backticks, so that no names are found in them. Columns stay the same.
---A code block may also start at the end of a line of text ("like this: ```lua") if it is closed later.
---@param lines string[]
---@return string[]
function M.mask_code(lines)
  local out = {}
  local i = 1
  while i <= #lines do
    local line = lines[i]
    local last -- last line of the code block that starts here
    if not line:match("^%s*>") then
      local fence = line:match("^%s*(```+)[^`]*$") or line:match("^%s*(~~~+)")
      if fence then
        last = fence_end(lines, i + 1, fence) or #lines
        line = ("`"):rep(#line)
      else
        local pos = 1
        while true do
          local start, stop = line:find("`+", pos)
          if not start then
            break
          end
          local len = stop - start + 1
          local from, close_start, close_stop = stop + 1, nil, nil
          repeat
            close_start, close_stop = line:find("`+", from)
            from = (close_stop or 0) + 1
          until not close_start or close_stop - close_start + 1 == len
          if close_start then
            line = line:sub(1, start - 1) .. ("`"):rep(close_stop - start + 1) .. line:sub(close_stop + 1)
            pos = close_stop + 1
          else
            if len >= 3 and line:match("^[%w_+%-]*%s*$", stop + 1) then
              last = fence_end(lines, i + 1, line:sub(start, stop))
            end
            pos = stop + 1
          end
        end
      end
    end
    out[i] = line
    for j = i + 1, last or i do
      out[j] = ("`"):rep(#lines[j])
    end
    i = (last or i) + 1
  end
  return out
end

---Parse what follows `after:`: names separated by commas, each with an optional `@`. Empty entries are skipped.
---The list ends at the first thing that does not look like a name, such as a space or other text.
---@param text string
---@param names? string[] provider names, longest first
---@return { names: string[], invalid: string[], len: integer, is_list: boolean } result `is_list` is false if nothing in it is an agent, as in the CSS class `after:block`
function M.parse_after_list(text, names)
  names = names or M.names_by_length()
  local res = { names = {}, invalid = {}, len = 0, is_list = false }
  local pos = 1
  while true do
    local separator = text:match("^,()", pos) or text:match("^，()", pos)
    if pos > 1 and not separator then
      break
    end
    while separator do
      pos = separator
      separator = text:match("^,()", pos) or text:match("^，()", pos)
    end
    local start = text:match("^@?()", pos)
    local name, len = leading_name(names, text:sub(start))
    -- `a#0` and `a#12345` are not topics.
    local bad_number = name and text:match("^#%w", start + len)
    local word = text:match("^[%w_%-/.#]+", start)
    if name and not bad_number then
      res.names[#res.names + 1] = name
      res.is_list = true
      pos = start + len
    elseif word then
      res.invalid[#res.invalid + 1] = word
      res.is_list = res.is_list or bad_number ~= nil
      pos = start + #word
    else
      break
    end
  end
  res.len = pos - 1
  return res
end

---@param mention string as returned by parse_mentions
---@param add? huddle.GroupAdd what the same message adds
---@return string provider, string? topic nil if the mention is only a provider
function Group:_split_mention(mention, add)
  if not vim.tbl_contains(config.provider_names(), mention) then
    if self.topics[mention] then
      return self.topics[mention].provider, mention
    elseif add and add.names[mention] then
      return add.names[mention], mention
    end
    local provider = mention:match("^(.*)#%d+$")
    if provider then
      return provider, mention
    end
  end
  return mention, nil
end

---Ids of the answers that a message refers to (`#r12`), in order. Quoted lines and code do not count.
---@param text string
---@return integer[]
function M.parse_refs(text)
  local out = {}
  for _, line in ipairs(M.mask_code(util.split_lines(text))) do
    if not line:match("^%s*>") then
      for start, digits, stop in line:gmatch("()#r(%d+)()") do
        local id = tonumber(digits)
        if
          not line:sub(start - 1, start - 1):match("[%w._%-@/#]")
          and not continues_word(line:sub(stop))
          and not vim.tbl_contains(out, id)
        then
          out[#out + 1] = id
        end
      end
    end
  end
  return out
end

---@param run_id string
---@param name string
---@return string
local function workflow_bot_key(run_id, name)
  return run_id .. ":" .. name
end

---@param task huddle.GroupTask
---@return string
local function bot_key(task)
  return task.bot or task.thread or task.name
end

---The tasks of a message of the user.
---@param msg huddle.GroupMessage
---@return { name: string, key: string }[]
local function threads_of(msg)
  return msg.threads or vim.tbl_map(function(name)
    return { name = name, key = name }
  end, msg.to or {})
end

---@param msg huddle.GroupMessage
---@param key string thread
---@return boolean whether the message gave a task to that thread
local function has_thread(msg, key)
  return vim.iter(threads_of(msg)):any(function(thread)
    return thread.key == key
  end)
end

---Whether the message of a task is still for its agent. An edit can take it out.
---@param task huddle.GroupTask
---@return boolean
local function is_mentioned(task)
  if task.bot then
    return vim.tbl_contains(task.msg.to or {}, task.name)
  end
  return has_thread(task.msg, bot_key(task))
end

---@param task huddle.GroupTask
---@return string text what it is about, for lists
local function task_text(task)
  return task.part or task.msg.text
end

---@param task huddle.GroupTask
---@return string text shown to the user in task lists and pickers
local function shown_text(task)
  return (not task.bot and task.msg and type(task.msg.command) == "string" and task.msg.command ~= "" and task.msg.command) or task_text(task)
end

---@param name string that the user chose for an agent
---@return string? err
local function check_bot_name(name)
  if vim.tbl_contains(config.provider_names(), name) or name == "all" or name == "user" then
    return name .. " cannot be the name of an agent; choose another one"
  elseif #name > 60 then
    return "the name of the agent is too long"
  end
  local plain = name:match("^[%w_\128-\255][%w_%-\128-\255]*$") ~= nil
  for _, mark in ipairs({ "：", "。", "、", "；", "！", "？", "（", "）", "“", "”", "　" }) do
    plain = plain and not name:find(mark, 1, true)
  end
  if not plain then
    return string.format('"%s" cannot be a name: use only letters, digits, - and _', name)
  end
end

M.check_bot_name = check_bot_name

---@param text string
---@return string? name what follows the colon in `claude:reviewer`, integer len with the colon
local function chosen_name(text)
  local colon = text:match("^:") or (vim.startswith(text, "：") and "：")
  local name = colon and text:sub(#colon + 1):match("^[^%s,]+")
  name = name and name:sub(1, (name:find("，", 1, true) or 0) - 1)
  if not name or name == "" then
    return nil, 0
  end
  return name, #colon + #name
end

---@param word string
---@return string? key "model", "effort", "role" or "after", string? value
local function option_word(word)
  local key, value = word:match("^(%a+):(.*)$")
  if not key then
    key, value = word:match("^(%a+)：(.*)$")
  end
  key = key and key:lower()
  if key == "model" or key == "effort" or key == "role" or key == "after" then
    return key, value
  end
end

local OPTION_PATTERNS = {
  model = "^%w[%w%._/:@%[%]%+%-]*$",
  effort = "^%w[%w_%-]*$",
  role = "^[%w_\128-\255][%w_%-\128-\255]*$",
}

---@param key "model"|"effort"|"role"
---@param value any
---@return string? err
function M.check_option(key, value)
  if type(value) ~= "string" or value == "" then
    return string.format("%s: needs a value", key)
  elseif not value:match(OPTION_PATTERNS[key]) then
    return string.format('"%s" cannot be the %s', value, key)
  elseif key == "role" then
    return select(2, roles.get(value))
  end
end

---Parse the `model:x`, `effort:y`, and `role:z` that follow the names of an `/add`, in any order, also around an `after:`.
---@param line string
---@param pos integer where the names end
---@return huddle.AgentOptions? options nil if there are none, integer[][] spans where they are, integer stop where they end, string? err
local function parse_options(line, pos)
  local options, spans, err = {}, {}, nil
  while true do
    local start, word, stop = line:match("^%s+()(%S+)()", pos)
    local key, value = option_word(word or "")
    if not key then
      break
    end
    pos = stop
    if key ~= "after" then
      spans[#spans + 1] = { start, stop - 1 }
      if value == "" then
        err = err or string.format("%s: needs a value right after the colon", key)
      elseif options[key] then
        err = err or string.format("%s: is there twice", key)
      elseif not value:match(OPTION_PATTERNS[key]) then
        err = err or string.format('"%s" cannot be the %s; agents with different options need an /add line each', value, key)
      elseif key == "role" then
        err = err or select(2, roles.get(value))
      end
      options[key] = key == "effort" and value:lower() or value
    end
  end
  return next(options) and options or nil, spans, pos, err
end

---@param line string
---@param spans integer[][]
---@return string line of the same length, with spaces in the spans
local function blank_spans(line, spans)
  for _, span in ipairs(spans) do
    line = line:sub(1, span[1] - 1) .. (" "):rep(span[2] - span[1] + 1) .. line:sub(span[2] + 1)
  end
  return line
end

---@param options? huddle.AgentOptions
---@return string? label such as "reviewer role, opus, high effort"
function M.options_label(options)
  local out = {}
  if options and options.role then
    out[#out + 1] = options.role .. " role"
  end
  if options and options.model then
    out[#out + 1] = options.model
  end
  if options and options.effort then
    out[#out + 1] = options.effort .. " effort"
  end
  return #out > 0 and table.concat(out, ", ") or nil
end

---Parse a line that starts with `/add`: providers separated by commas, each with an optional `@` and an optional name
---for the agent (`claude:reviewer`), then `model:`, `effort:`, and `role:` for all of them, then other text.
---Spaces are enough if nothing but providers follows.
---@param line string
---@param names string[] provider names, longest first
---@return { names: string[], providers: table<string, string>, bad_name?: string, invalid: string[], len: integer, options?: huddle.AgentOptions, bad_option?: string, spans: integer[][], head: integer }? result nil if it is no such line; `len` is the length without the options and the other text, `head` the length with the options
local function parse_add_line(line, names)
  local pos = line:match("^%s*/[aA][dD][dD]()%s") or line:match("^%s*/[aA][dD][dD]()$")
  if not pos then
    return nil
  end
  local res = { names = {}, providers = {}, invalid = {}, len = 0 }
  local more = true
  while more do
    pos = line:match("^%s*@?()", pos)
    local name, len = leading_name(names, line:sub(pos))
    if name and vim.tbl_contains(names, name) and not line:match("^#%w", pos + len) then
      pos = pos + len
      local chosen, chosen_len = chosen_name(line:sub(pos))
      if chosen then
        res.bad_name = res.bad_name or check_bot_name(chosen)
        pos = pos + chosen_len
      end
      res.names[#res.names + 1] = chosen or name
      res.providers[chosen or name] = name
    else
      local word = line:match("^[^%s,]+", pos) or ""
      if word ~= "" or #res.names == 0 then
        res.invalid[#res.invalid + 1] = word
      end
      pos = pos + #word
    end
    local next_pos = line:match("^%s*,()", pos) or line:match("^%s*，()", pos)
    more = next_pos ~= nil
    if not more and #res.invalid == 0 then
      local rest = vim.split(vim.trim(line:sub(pos)), "%s+", { trimempty = true })
      while rest[1] and vim.list_contains({ "model", "effort", "role" }, (option_word(rest[#rest]))) do
        rest[#rest] = nil
      end
      more = #rest > 0
        and vim.iter(rest):all(function(word)
          word = word:gsub("^@", "")
          local name, len = leading_name(names, word)
          if not name or not vim.tbl_contains(names, name) then
            return false
          end
          return len == #word or select(2, chosen_name(word:sub(len + 1))) == #word - len
        end)
    end
    pos = next_pos or pos
  end
  res.len = pos - 1
  local stop
  res.options, res.spans, stop, res.bad_option = parse_options(line, pos)
  res.head = stop - 1
  if res.options and res.options.model and not res.bad_option and not M.one_adapter(vim.tbl_values(res.providers)) then
    res.bad_option = "a model belongs to one provider; give each provider an /add line with its own model:"
  end
  return res
end

M.parse_add_line = parse_add_line

---The CLI that all of these providers use.
---@param names string[] providers
---@return string? adapter nil if they use different ones
function M.one_adapter(names)
  local found
  for _, name in ipairs(names) do
    local adapter = (config.options.providers[name] or {}).adapter or name
    if found and found ~= adapter then
      return nil
    end
    found = adapter
  end
  return found
end

---One task in a message. An agent can have several: the next one starts where it is mentioned again at the start of a
---line or sentence, or with an `after:`. Elsewhere, a name that was there before is only a part of the text.
---@class huddle.GroupStep
---@field name string agent as written
---@field after string[] names it waits for
---@field text string from its mention to the next step

local SENTENCE_MARKS = { "，", "。", "、", "；", "：", "！", "？", "）" }
local OTHER_MARKS = { "（", "“", "”", "　" }

---@param text string
---@return boolean whether a sentence or an item of a list can start after it
local function is_clause_end(text)
  text = text:gsub("%s+$", "")
  return text == "" or text:match("[,;.:!?)*-]$") ~= nil or vim.iter(SENTENCE_MARKS):any(function(mark)
    return vim.endswith(text, mark)
  end)
end

---Providers or topics (`@a#02`) mentioned in a message, in order, and the ones each has to wait for (`@a after:b,c`).
---An `after:` belongs to the mention before it, or to all mentions if there is none before it.
---A line that starts with `/add a,b:name` counts as a mention of `a` and `name`; only this opens new topics.
---In the lists, `after:all` stays "all", so that _post() can refuse it. There is no `@all`.
---Paths (`@claude/x.lua`), addresses (`me@claude`), numbers that are not topics (`@claude#0`), quoted lines,
---and code do not count.
---@param text string
---@param topics? string[] topics of the chat: names that the user chose are found only if they are here
---@return string[] names, table<string, string[]> after, string? last the last mention, boolean again whether `last` was mentioned before too, string[] invalid unknown names in `after:` lists, huddle.GroupAdd? add nil if there is no `/add`, boolean unbound whether an `after:` comes before all mentions, so that it belongs to none, huddle.GroupStep[] steps, boolean obsolete_new whether a mention uses the removed `:new` suffix
function M.parse_mentions(text, topics)
  local provider_names = M.names_by_length()
  local out, after, invalid, unbound = {}, {}, {}, false
  local current, again, obsolete_new = nil, false, false
  local add, bound = nil, {} -- bound: names that an `after:` belongs to
  local lines = util.split_lines(text)
  local whole = vim.list_slice(lines)
  local steps, open_steps, step_of = {}, {}, {} -- open_steps: those that the text belongs to; step_of: last one by name
  local function open_step(name, line, col, added)
    local step = { name = name, after = {}, line = line, col = col, added = added }
    steps[#steps + 1], step_of[name] = step, step
    return step
  end
  local function has_text()
    -- Text behind an `/add` of several agents introduces what each of them is given.
    if #open_steps == 1 then
      open_steps[1].has_text = true
    end
  end
  local masked, add_lines = M.mask_code(lines), {}
  -- Names that the message itself gives can be used anywhere in it.
  local known = vim.list_slice(topics or {})
  for i, line in ipairs(masked) do
    add_lines[i] = parse_add_line(line, provider_names)
    vim.list_extend(known, add_lines[i] and add_lines[i].names or {})
  end
  known = vim.tbl_filter(function(name)
    return not is_everyone(name)
  end, known)
  local names = M.names_by_length(known)
  for i, line in ipairs(masked) do
    local pos = line:match("^%s*>") and #line + 1 or 1
    local added = add_lines[i]
    if added then
      line, lines[i] = blank_spans(line, added.spans), blank_spans(lines[i], added.spans)
      add = add or { names = {}, invalid = {}, options = {} }
      add.bad_option = add.bad_option or added.bad_option
      add.bad_name = add.bad_name or added.bad_name
      vim.list_extend(add.invalid, added.invalid)
      for _, name in ipairs(added.names) do
        add.twice = add.twice or (add.names[name] and name)
        add.names[name] = added.providers[name]
        add.options[name] = added.options
        if not vim.tbl_contains(out, name) then
          out[#out + 1] = name
        end
        current, again = name, false
      end
      bound, open_steps = added.names, {}
      for _, name in ipairs(added.names) do
        open_steps[#open_steps + 1] = open_step(name, i, 1, true)
      end
      pos = added.len + 1
      lines[i] = lines[i]:sub(pos)
    end
    if pos > #line and not added and line ~= "" then
      has_text()
    end
    while pos <= #line do
      local rest = line:sub(pos)
      local at_start = pos == 1 or not line:sub(pos - 1, pos - 1):match("[%w._%-@/]")
      local step = 1
      if at_start and rest:sub(1, 1) == "@" then
        -- Only behind the name of an agent: `@obj:new()` is ordinary text.
        local renewed = rest:match("^@([%w_#%-\128-\255]+):new%f[^%w_%-/]")
        if renewed and vim.tbl_contains(names, (renewed:gsub("#%d+$", ""))) then
          obsolete_new = true
        end
        local name, len = leading_name(names, rest:sub(2))
        if name and not is_everyone(name) and not rest:match("^#%w", 2 + len) then
          current, bound = name, { name }
          again = vim.tbl_contains(out, name)
          if not again then
            out[#out + 1] = name
          end
          step = 1 + len
          local prev = step_of[name]
          local starts = rest:match("^%s*after:", 1 + step) or rest:match("^%s*after：", 1 + step) or is_clause_end(line:sub(1, pos - 1))
          -- Then its place matters: moved behind the step that waits for it, it would come too late.
          local is_awaited = prev ~= nil and vim.iter(steps):any(function(other)
            return other ~= prev and vim.tbl_contains(other.after, name)
          end)
          local is_open = #open_steps == 1 and open_steps[1] == prev
          if not prev or (starts and (prev.has_text or (is_awaited and not prev.added))) then
            open_steps = { open_step(name, i, pos) }
          elseif not prev.has_text and (starts or is_open or (prev.added and not is_awaited)) then
            -- This is what an `/add` before has opened it for, or the name is only repeated.
            prev.line, prev.col, prev.added, open_steps = i, pos, nil, { prev }
          end
        elseif is_everyone(name) then
          -- Only text, but an `after:` behind it is not meant for the agent before it.
          bound, open_steps = {}, {}
        end
      elseif at_start and (vim.startswith(rest, "after:") or vim.startswith(rest, "after：")) then
        step = vim.startswith(rest, "after:") and #"after:" or #"after："
        local list = M.parse_after_list(rest:sub(step + 1), names)
        if list.is_list then
          -- Names in the list are never mentions, also when others in it are wrong.
          step = step + list.len
          vim.list_extend(invalid, list.invalid)
          for _, name in ipairs(bound) do
            after[name] = vim.list_extend(after[name] or {}, list.names)
          end
          for _, one in ipairs(open_steps) do
            vim.list_extend(one.after, list.names)
          end
          unbound = unbound or #bound == 0
        end
      end
      if step == 1 then
        local mark = vim.iter({ SENTENCE_MARKS, OTHER_MARKS }):flatten():find(function(mark)
          return vim.startswith(rest, mark)
        end)
        if mark then
          step = #mark
        elseif rest:match("^[^%s%p]") or rest:sub(1, 1) == "`" then
          has_text()
        end
      end
      pos = pos + step
    end
  end
  for _, name in ipairs(out) do
    after[name] = after[name] or {}
  end
  if add then
    add.rest = vim.trim(table.concat(lines, "\n"))
  end
  -- In the order of the text. Those of one `/add` have the same place.
  for i, step in ipairs(steps) do
    step.index = i
  end
  local function is_before(a, b)
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.col < b.col
  end
  table.sort(steps, function(a, b)
    if is_before(a, b) or is_before(b, a) then
      return is_before(a, b)
    end
    return a.index < b.index
  end)
  for i, step in ipairs(steps) do
    local stop = vim.iter(vim.list_slice(steps, i + 1)):find(function(later)
      return is_before(step, later)
    end)
    local part = vim.list_slice(whole, step.line, stop and stop.line)
    if stop then
      part[#part] = part[#part]:sub(1, stop.col - 1)
    end
    part[1] = part[1]:sub(step.col)
    steps[i] = { name = step.name, after = step.after, text = vim.trim(table.concat(part, "\n")) }
  end
  return out, after, current, again, invalid, add, unbound, steps, obsolete_new
end

local COMMANDS = {}
for _, name in ipairs({ "about", "add", "archive", "cancel", "channel", "clear", "context", "delegate", "focus", "fork", "goal", "handoff", "help", "pin", "recall", "remove", "rename", "reply", "reset", "restore", "retry", "search", "stats", "tasks", "unpin" }) do
  COMMANDS[name] = true
end

---@return string[]
local function custom_command_names()
  return vim.tbl_filter(function(name)
    return name:match("^%l[%l%d_-]*$") ~= nil
  end, config.command_names())
end

---@class huddle.Token
---@field line integer index of the line
---@field col_start integer 0-based
---@field col_end integer exclusive
---@field kind "mention"|"ref"|"dep"|"command"|"option"
---@field name? string agent of a mention

---@param lines string[]
---@param topics string[]
---@return huddle.Token[]
local function find_tokens(lines, topics)
  local out = {}
  local function add(line, from, to, kind, name)
    out[#out + 1] = { line = line, col_start = from - 1, col_end = to - 1, kind = kind, name = name }
  end
  local masked, provider_names = M.mask_code(lines), M.names_by_length()
  local added, known = {}, vim.list_slice(topics)
  for i, line in ipairs(masked) do
    added[i] = parse_add_line(line, provider_names)
    vim.list_extend(known, added[i] and added[i].names or {})
  end
  local names = M.names_by_length(vim.tbl_filter(function(name)
    return not is_everyone(name)
  end, known))
  for i, line in ipairs(masked) do
    local pos = 1
    local start, word, stop = line:match("^%s*()/([%a][%w_%-]*)()")
    local lower = word and word:lower()
    local is_custom = lower and config.command_source(lower) ~= nil and lower:match("^%l[%l%d_-]*$") ~= nil
    if start and (COMMANDS[lower] or is_custom) and (stop > #line or line:match("^%s", stop)) then
      add(i, start, stop, "command")
      pos = stop
      local list = added[i]
      if list then
        -- The names of the list, which are separated by commas or spaces.
        local n = 0
        local text = (" "):rep(stop - 1) .. line:sub(stop, list.len):gsub("，", ",  ")
        for from, item, to in text:gmatch("()([^%s,]+)()") do
          n = n + 1
          add(i, from, to, "mention", list.names[n] or item)
        end
        pos = list.len + 1
        for _, span in ipairs(list.spans) do
          add(i, span[1], span[2] + 1, "option")
        end
        line = blank_spans(line, list.spans)
      end
    elseif line:match("^%s*>") then
      pos = #line + 1
    end
    while true do
      local at = line:find("[@#a]", pos)
      if not at then
        break
      end
      pos = at + 1
      local before, char = line:sub(at - 1, at - 1), line:sub(at, at)
      if at > 1 and before:match(char == "#" and "[%w._%-@/#]" or "[%w._%-@/]") then
        -- Part of a word, an address, or a path.
      elseif char == "@" then
        local name, len = leading_name(names, line:sub(at + 1))
        if name and not is_everyone(name) and not line:match("^#%w", at + 1 + len) then
          pos = at + 1 + len
          add(i, at, pos, "mention", name)
        end
      elseif char == "#" then
        local to = line:match("^#r%d+()", at)
        if to and not continues_word(line:sub(to)) then
          pos = to
          add(i, at, to, "ref")
        end
      elseif line:match("^after:", at) or line:match("^after：", at) then
        local start = line:match("^after:()", at) or line:match("^after：()", at)
        local list = M.parse_after_list(line:sub(start), names)
        if list.is_list then
          pos = start + list.len
          add(i, at, pos, "dep")
        end
      end
    end
  end
  return out
end

---@param word string
---@return boolean whether a channel has a command of that name
function M.is_command(word)
  return COMMANDS[word:lower()] == true
end

local token_cache, token_cache_size = {}, 0

---What a message has for the channel: mentions, references to answers, `after:`, and commands. This is only for
---display, see parse_mentions().
---@param lines string[]
---@param topics string[]
---@return huddle.Token[]
function M.tokens(lines, topics)
  local key = table.concat(topics, " ") .. "\n" .. table.concat(config.provider_names(), " ") .. "\n" .. table.concat(custom_command_names(), " ") .. "\n" .. table.concat(lines, "\n")
  if not token_cache[key] then
    -- The transcript is rendered again and again while an agent works.
    if token_cache_size >= 500 then
      token_cache, token_cache_size = {}, 0
    end
    token_cache[key], token_cache_size = find_tokens(lines, topics), token_cache_size + 1
  end
  return token_cache[key]
end

---@class huddle.GroupOpts
---@field cwd string
---@field channel? string
---@field other_channels? fun(): huddle.Group[] open channels of the same directory
---@field on_change? fun(reason: string)
---@field on_permission? fun(block: huddle.Block)
---@field on_member? fun(member: huddle.Session, old?: huddle.Session, continued?: boolean) a session was created; may set its log_url. `old` is the stopped one whose log it takes over; `continued` is true when it resumes `old`'s session
---@field on_member_change? fun(member: huddle.Session, reason: string)
---@field saved_log_url? fun(name: string, session_id: string): string buffer name for a session of an earlier run

---@param opts huddle.GroupOpts
---@return huddle.Group
function M.new(opts)
  local channel = opts.channel or M.MAIN
  local dir = vim.fn.fnamemodify(opts.cwd, ":t")
  local messages, saved = M.load_messages(M.log_path(opts.cwd, channel))
  local self = setmetatable({
    is_group = true,
    provider_name = "group",
    adapter = "group",
    cwd = opts.cwd,
    channel = channel,
    title = dir .. " #" .. channel,
    state = "idle",
    blocks = {},
    pending_permissions = {},
    config_options = {},
    commands = {},
    skills = {},
    members = {},
    turn_of = {},
    question_of = {},
    card_of = {},
    cards = {},
    topics = {},
    messages = messages,
    last_outcome = nil,
    last_speaker = nil,
    _items = {},
    _tasks = {},
    _running = {},
    _saved = saved, -- by message: its line in the log
    _read = {},
    _ruled = {}, -- by session key: id of the `/delegate` whose goal and whole rules its lead has got in this session
    _got = {}, -- by topic: set of messages that its session has read or written
    _unsaved_recalls = {}, -- recalled messages whose text is still in the log, because writing it failed
    _stale = {}, -- by topic: true if its running session has read a recalled message; it is replaced after the turn
    _since = {}, -- by name that was removed: number of messages then. An agent that gets the name again starts after them
    _context_from = {}, -- by name that was reset: number of messages then. Its session does not get those before
    _spent = {}, -- by topic: huddle.Usage of all its tasks in this channel
    _spent_total = nil, -- the same for the channel, also with agents that were removed
    _over_seq = 0,
    _live_seq = 0,
    _topic_count = 0,
    _numbers = {},
    _runs = {}, -- ids of the workflow runs that are not finished, also if they can only go on with a retry
    _run_again = {}, -- ids of the runs that have gone on since their summary was made
    _threads = {}, -- by key: name of its agent. The first one of an agent has the name as its key, as had all its tasks in earlier versions
    _workflow_bots = {}, -- by `<run_id>:<agent>`: internal bots of workflows, kept out of channel topics
    _workflow_uids = {}, -- by user message uid: workflow run id
    _last_id = 0,
    _pending_turn_end = nil,
    _session_ids = {},
    _forks = {}, -- by session key: { id, at } of the session that its first one here is a copy of. It is in another channel, or that of the workflow agent `branch`
    _used = {},
    _seq = 0,
    _member_seq = 0,
    _closed = false,
    _on_change = opts.on_change,
    _on_permission = opts.on_permission,
    _on_member = opts.on_member,
    _on_member_change = opts.on_member_change,
    _saved_log_url = opts.saved_log_url,
    _other_channels = opts.other_channels,
  }, Group)
  local asked = {}
  for i, msg in ipairs(self.messages) do
    if msg.from == "user" then
      self:_show_message(msg)
      local chosen, options = msg.names or {}, msg.options or {}
      if msg.workflow then
        if msg.uid then
          self._workflow_uids[msg.uid] = msg.workflow.id
        end
        for _, name in ipairs(msg.to or {}) do
          local provider = chosen[name] or (self.topics[name] and self.topics[name].provider)
          local key = self:_add_workflow_bot(msg.workflow.id, name, provider, options[name], msg.workflow.name)
          asked[key] = i
        end
      else
        for _, name in ipairs(msg.added or {}) do
          self:_add_topic(name, "", chosen[name], options[name])
          if not msg.kept and self:is_worker(name) then
            -- The user added it in another Neovim, while a lead here took the same number.
            self.topics[name].options.worker = nil
          end
        end
        for _, name in ipairs(msg.to or {}) do
          self:_add_task_topic(name, msg, chosen[name])
        end
        for _, thread in ipairs(threads_of(msg)) do
          self._threads[thread.key] = thread.name
          -- With a command the agent got no other messages.
          asked[thread.key] = M.raw_command(msg, thread.name) and (asked[thread.key] or 0) or i
        end
      end
      for _, name in ipairs(msg.removed or {}) do
        for _, key in ipairs(self:_threads_of(name)) do
          asked[key] = nil
        end
        self:_forget_topic(name, i)
      end
      for _, name in ipairs(msg.reset or {}) do
        self:_forget_session(name)
      end
      for _, name in ipairs(msg.fresh or {}) do
        self:_forget_session(name)
        self._context_from[name] = i
      end
      if msg.session then
        self:_restore_session(msg.session)
        self:_add_spent(msg.session.name, util.to_usage(msg.usage))
      end
      if msg.forked then
        self:_restore_fork(msg.forked)
        -- That was spent in the other channel.
        self._spent, self._spent_total = {}, nil
      end
    elseif M.is_ack(msg) then
      -- Not shown.
    elseif msg.summary_of then
      -- What it took is in the answers of the steps already.
      self:_show_message(msg)
      self._last_id = msg.id
    else
      local run_id = self:_answer_run_id(msg)
      local key = run_id and workflow_bot_key(run_id, msg.from) or msg.thread or msg.from
      self:_show_message(msg, run_id and key or nil)
      if run_id then
        self:_add_workflow_bot(run_id, msg.from, msg.provider)
      else
        self:_add_topic(msg.from, msg.text, msg.provider)
        self._threads[key] = msg.from
      end
      self:_add_spent(key, util.to_usage(msg.usage))
      self._last_id = msg.id or self._last_id
      if type(msg.session_id) == "string" and msg.session_id ~= "" and not msg.stale then
        self:_restore_got(msg, i, key)
        self._session_ids[key] = msg.session_id
        -- It has read at least what came before the task it has answered.
        self._read[key] = asked[key] or i
      end
    end
  end
  self:_restore_tasks()
  self:_restore_read()
  -- Reconcile answers saved just before shutdown before replacing the old task snapshot.
  if next(self._run_again) then
    self:_check_runs()
    self._pending_turn_end = nil
  end
  self:_rebuild()
  -- From now on they belong to this Neovim.
  self:_save_tasks()
  self:_save_read()
  return self
end

---@return string file the messages are saved in
function Group:path()
  return M.log_path(self.cwd, self.channel)
end

---Take over what is saved about the channel. Answers that came after the last one that was seen count as new.
function Group:_restore_read()
  local path = channel_meta.path(self:path())
  local meta = channel_meta.load(path)
  self.about = meta.about
  -- Without a saved id, the channel is of an earlier version, or was copied. Nothing in it is new then.
  self._read_id = math.min(meta.read or self._last_id, self._last_id)
  self._saved_read, self._saved_unread = self._read_id, meta.unread or 0
  if (meta.read or 0) > self._last_id and not self._foreign_tasks then
    -- Otherwise the next answers would count as seen.
    channel_meta.update(path, function(saved)
      saved.read = self._last_id
    end)
  end
  for _, item in ipairs(self._items) do
    local task = item.task
    if task and task.state == "over" and task.result and is_unread(task.result, self._read_id) then
      self._over_seq = self._over_seq + 1
      task.seq = self._over_seq
    end
  end
end

---@return integer number of answers that are new after a restart
function Group:_count_unread()
  local count = 0
  for i = #self.messages, 1, -1 do
    local msg = self.messages[i]
    if msg.id and msg.id <= self._read_id then
      break
    elseif is_unread(msg, self._read_id) then
      count = count + 1
    end
  end
  return count
end

---Save how far the user has read, if that has changed.
function Group:_save_read()
  if self._closed or self._foreign_tasks or vim.v.exiting ~= vim.NIL then
    return
  end
  local unread = self:_count_unread()
  if self._read_id == self._saved_read and unread == self._saved_unread then
    return
  end
  local ok = channel_meta.update(channel_meta.path(self:path()), function(meta)
    if (meta.read or 0) > self._read_id then
      -- It was read in another Neovim.
      self._read_id = math.min(meta.read, self._last_id)
      unread = self:_count_unread()
    end
    meta.read = math.max(meta.read or 0, self._read_id)
    meta.unread = unread > 0 and unread or nil
  end)
  if ok then
    self._saved_read, self._saved_unread = self._read_id, unread
  end
end

---The user has seen all answers.
function Group:mark_read()
  if self._read_id ~= self._last_id then
    self._read_id = self._last_id
    self:_save_read()
  end
end

---Say what the channel is about. This is for the user; agents do not get it.
---@param text string "" for nothing
---@return boolean, string? err
function Group:set_about(text)
  local about, err = channel_meta.clean_about(text)
  if not about then
    return false, err
  end
  about = about ~= "" and about or nil
  local path = channel_meta.path(self:path())
  local ok = channel_meta.update(path, function(meta)
    meta.about = about
  end)
  if not ok then
    return false, "could not write " .. path
  end
  self.about = about
  self:_emit("state")
  return true
end

---@return integer running, integer waiting number of tasks
function Group:task_counts()
  local running = vim.tbl_count(self._running)
  return running, #self._tasks - running
end

---@param name string
---@param text string its first message; "" if there is none yet
---@param chosen_provider? string its provider, if the name does not say it
---@param options? huddle.AgentOptions
function Group:_add_topic(name, text, chosen_provider, options)
  local base, digits = name:match("^(.*)#(%d+)$")
  local chosen = type(chosen_provider) == "string" and chosen_provider or nil
  local provider = has_provider_name(name) and base or chosen or base
  local add = select(6, M.parse_mentions(text))
  text = add and add.rest or text
  if provider and self.topics[name] and self.topics[name].title == "" then
    self.topics[name].title = text
  end
  if provider and not self.topics[name] then
    self._topic_count = self._topic_count + 1
    self.topics[name] = { provider = provider, title = text, order = self._topic_count }
    if type(options) == "table" then
      self.topics[name].options = {
        model = type(options.model) == "string" and options.model or nil,
        effort = type(options.effort) == "string" and options.effort or nil,
        role = type(options.role) == "string" and options.role or nil,
        lead = options.lead == true or nil,
        worker = options.worker == true or nil,
      }
    end
    if digits then
      self._numbers[base] = math.max(self._numbers[base] or 0, tonumber(digits))
    end
  end
end

---Only a task that opens a topic makes it a worker. Replay old tasks the same way.
function Group:_add_task_topic(name, msg, provider)
  local options = (msg.options or {})[name]
  if not self.topics[name] and msg.delegation and msg.delegation.kind == "work" then
    options = vim.tbl_extend("force", options or {}, { worker = true })
  end
  self:_add_topic(name, msg.text, provider, options)
end

---@param keys string[] threads
---@return string names of their agents, each once
function Group:_names_of(keys)
  local names = {}
  for _, key in ipairs(keys) do
    local name = self._threads[key] or key
    if not vim.tbl_contains(names, name) then
      names[#names + 1] = name
    end
  end
  return table.concat(names, ", ")
end

---@param key string channel topic, thread, or internal workflow bot key
---@return table? bot
function Group:_bot(key)
  return self.topics[key] or self._workflow_bots[key] or self.topics[self._threads[key] or ""]
end

---@param name string topic
---@return string[] keys of its threads
function Group:_threads_of(name)
  local out = {}
  for key, owner in pairs(self._threads) do
    if owner == name then
      out[#out + 1] = key
    end
  end
  table.sort(out)
  return out
end

---@param task huddle.GroupTask
---@return string key of the thread that a reply to the task goes on with
function Group:thread_of(task)
  return bot_key(task)
end

---The thread that an agent has worked on last.
---@param name string topic
---@return string? key
function Group:last_thread(name)
  for i = #self.messages, (self._since[name] or 0) + 1, -1 do
    local msg = self.messages[i]
    if is_answer(msg) and msg.from == name and not self:_answer_run_id(msg) then
      return msg.thread or name
    end
    for _, thread in ipairs(not msg.workflow and msg.from == "user" and threads_of(msg) or {}) do
      if thread.name == name then
        return thread.key
      end
    end
  end
end

---@param name string topic
---@return huddle.GroupTask[] its running tasks
function Group:_running_of(name)
  return vim.tbl_filter(function(task)
    return task.state == "running" and not task.bot and task.name == name
  end, self._tasks)
end

---@param run_id string
---@param name string
---@param provider? string
---@param options? huddle.AgentOptions
---@param workflow? string
---@return string key
function Group:_add_workflow_bot(run_id, name, provider, options, workflow)
  local key = workflow_bot_key(run_id, name)
  local bot = self._workflow_bots[key]
  if not bot then
    bot = { name = name, provider = type(provider) == "string" and provider or nil, run_id = run_id, workflow = workflow }
    self._workflow_bots[key] = bot
  else
    bot.provider = bot.provider or (type(provider) == "string" and provider or nil)
    bot.workflow = bot.workflow or workflow
  end
  if type(options) == "table" and not bot.options then
    bot.options = {
      model = type(options.model) == "string" and options.model or nil,
      effort = type(options.effort) == "string" and options.effort or nil,
      role = type(options.role) == "string" and options.role or nil,
    }
  end
  return key
end

---@param msg? huddle.GroupMessage
---@return string? run_id if `msg` is an answer of a workflow run, or its summary
function Group:_answer_run_id(msg)
  if not msg or msg.from == "user" then
    return nil
  elseif msg.summary_of then
    return msg.summary_of
  end
  local id = msg.reply_to and self._workflow_uids[msg.reply_to]
  if id then
    return id
  end
  for _, uid in ipairs(type(msg.also_reply_to) == "table" and msg.also_reply_to or {}) do
    if self._workflow_uids[uid] then
      return self._workflow_uids[uid]
    end
  end
  return nil
end

---@param msg huddle.GroupMessage
---@param key string thread or internal workflow bot key
---@return boolean whether that session wrote the message as an answer
function Group:_is_answer_of(msg, key)
  local bot = self._workflow_bots[key]
  if not is_answer(msg) or self:_answer_run_id(msg) ~= (bot and bot.run_id) then
    return false
  end
  return bot and msg.from == bot.name or not bot and (msg.thread or msg.from) == key
end

---@param msg huddle.GroupMessage
---@param key string thread or internal workflow bot key
---@return boolean whether the user gave the message to that session
function Group:_is_for(msg, key)
  local bot = self._workflow_bots[key]
  if bot then
    return msg.workflow ~= nil and msg.workflow.id == bot.run_id and vim.tbl_contains(msg.to or {}, bot.name)
  end
  return not msg.workflow and has_thread(msg, key)
end

---Stop the sessions of a topic that is taken out of the channel. Their logs can stay open, but refuse commands.
---@param name string
function Group:_end_sessions(name)
  for _, key in ipairs(self:_threads_of(name)) do
    self._running[key] = nil
    local member = self.members[key]
    if member then
      member.removed = true
      member:stop()
    end
  end
end

---Take a topic out of the channel. Its number is not used again, but a name that the user chose can be.
---@param name string
---@param count integer number of messages up to now
function Group:_forget_topic(name, count)
  for _, key in ipairs(self:_threads_of(name)) do
    self.members[key], self._read[key], self._session_ids[key], self._used[key] = nil, nil, nil, nil
    self._got[key], self._stale[key], self._context_from[key], self._threads[key] = nil, nil, nil, nil
    self._ruled[key] = nil
  end
  self.topics[name], self._spent[name] = nil, nil
  self._since[name] = count
end

---@param name string thread or internal workflow bot key
---@param usage? huddle.Usage
function Group:_add_spent(name, usage)
  if not usage then
    return
  end
  name = self._threads[name] or name
  self._spent[name] = util.add_usage(self._spent[name], usage)
  self._spent_total = util.add_usage(self._spent_total, usage)
end

---@param name? string topic; nil for the whole channel
---@return huddle.Usage? usage of all tasks that are over
function Group:spent(name)
  if name then
    return self._spent[name]
  end
  return self._spent_total
end

---@param key string thread or internal workflow bot key
---@return integer number of messages that its sessions do not get, because they are older than its topic or a reset
function Group:_context_start(key)
  return math.max(self._since[self._threads[key] or key] or 0, self._context_from[key] or 0)
end

---Do not resume the session of a topic. The next one gets the messages of the topic that are left.
---@param name string
function Group:_forget_session(name)
  self._read[name], self._session_ids[name], self._got[name], self._stale[name], self._ruled[name] = 0, nil, nil, nil, nil
end

---Give a topic a new session, now or once its turn is over.
---@param name string
function Group:_reset_session(name)
  local task, member = self._running[name], self.members[name]
  if task and task.sent then
    self._stale[name] = true
    return
  end
  self:_forget_session(name)
  if task then
    -- The prompt was not sent yet, so the task can start over.
    self._running[name], task.state = nil, "queued"
  end
  if member then
    member:stop()
  end
end

---Work out what the session of a saved answer has read. It may be a bit more than it really has.
---@param answer huddle.GroupMessage
---@param index integer its number
---@param key? string internal key for a workflow bot; defaults to `answer.from`
function Group:_restore_got(answer, index, key)
  key = key or answer.from
  local got, ids = self._got[key] or {}, {}
  self._got[key] = got
  for _, id in ipairs(answer.refs or {}) do
    ids[id] = true
  end
  local uids = {}
  for _, uid in ipairs(answer.read_msgs or {}) do
    uids[uid] = true
  end
  for i = 1, index do
    local msg = self.messages[i]
    if msg.from == "user" and not msg.recalled then
      -- Pinned messages went to all agents, also those that were for one of them.
      local is_note = #(msg.to or {}) == 0 or msg.pinned ~= nil
      local is_own = i > self:_context_start(key) and self:_is_for(msg, key)
      if is_note or is_own then
        got[msg] = true
        for _, id in ipairs(is_note and {} or M.parse_refs(msg.text)) do
          ids[id] = true
        end
      elseif msg.uid and uids[msg.uid] then
        got[msg] = true
      end
    end
  end
  for i = 1, index do
    local msg = self.messages[i]
    local own_answer = self:_is_answer_of(msg, key) and i > self:_context_start(key)
    if msg.from ~= "user" and not M.is_ack(msg) and (ids[message_key(msg)] or msg.pinned ~= nil or own_answer) then
      got[msg] = true
    end
  end
end

---What the session of a topic has read and _restore_got() cannot know from the messages themselves.
---@param key string thread or internal workflow bot key
---@return (integer|string)[]? refs ids of answers of others, or of its own from before its session, string[]? read_msgs `uid`s of messages for others
function Group:_read_by(key)
  local got, refs, uids = self._got[key] or {}, {}, {}
  for i, msg in ipairs(self.messages) do
    local own_answer = self:_is_answer_of(msg, key) and i > self:_context_start(key)
    local own_msg = i > self:_context_start(key) and self:_is_for(msg, key)
    if got[msg] and msg.from ~= "user" and not own_answer then
      refs[#refs + 1] = message_key(msg)
    elseif got[msg] and msg.uid and #(msg.to or {}) > 0 and not own_msg then
      uids[#uids + 1] = msg.uid
    end
  end
  return #refs > 0 and refs or nil, #uids > 0 and uids or nil
end

---@param session table see `session` of a message
function Group:_restore_session(session)
  local key = session.name
  if not self:_bot(key) or type(session.id) ~= "string" then
    return
  end
  self._session_ids[key] = session.id
  self._read[key] = math.min(tonumber(session.read) or 0, #self.messages)
  self:_restore_got({ from = key, refs = session.refs, read_msgs = session.read_msgs }, self._read[key], key)
end

---The sessions up to here belong to another channel, which goes on with them. The agents start with copies.
---@param forked table see `forked` of a message
function Group:_restore_fork(forked)
  for _, name in ipairs(type(forked.lost) == "table" and forked.lost or {}) do
    self:_forget_session(name)
  end
  for name, id in pairs(vim.deepcopy(self._session_ids)) do
    local provider = (self.topics[self._threads[name] or name] or {}).provider
    local resolved = provider and providers.resolve(provider, config.options.providers[provider])
    local driver = resolved and drivers.get(resolved.adapter)
    local at = tonumber(forked.at[name])
    if not at or not driver or not driver.can_fork or not driver.can_fork(resolved.provider_cfg) then
      self:_forget_session(name)
    elseif (self._forks[name] or {}).id ~= id then
      -- Otherwise it is a fork of a fork, where the agent has done nothing yet.
      self._forks[name] = { id = id, at = at, from = forked.from }
    end
  end
end

---@param member? huddle.Session
---@return { used: integer, size?: integer }? context nil if its CLI has not told it
local function context_of(member)
  local usage = member and member.usage
  return usage and usage.used and { used = usage.used, size = usage.size } or nil
end

---Save what a session has read after a turn without an answer. Otherwise it would be resumed after a restart without
---knowing that it has read a message that is recalled then.
---@param name string
---@param id? string its session
---@param usage? huddle.Usage what the turn has used
---@param task? huddle.GroupTask that of the turn
function Group:_record_session(name, id, usage, task)
  if self._closed or vim.v.exiting ~= vim.NIL or self._stale[name] or not id or not self:_bot(name) or (self._read[name] or 0) == 0 then
    return
  end
  local refs, read_msgs = self:_read_by(name)
  self:_record({ from = "user", text = "", usage = usage, context = context_of(self.members[name]), resumed = task and task.resumed, session = { task = task and task.msg.uid, name = name, id = id, read = self._read[name], refs = refs, read_msgs = read_msgs } })
end

---@return { name: string, provider: string, options?: huddle.AgentOptions }[] all topics, oldest first
function Group:roster()
  local out = {}
  for name, topic in pairs(self.topics) do
    out[#out + 1] = { name = name, provider = topic.provider, options = topic.options }
  end
  table.sort(out, function(a, b)
    return self.topics[a.name].order < self.topics[b.name].order
  end)
  return out
end

---Put the topics of a cleared channel in this new one. They have no messages and no session yet.
---@param roster { name: string, provider: string, options?: huddle.AgentOptions }[]
function Group:keep_topics(roster)
  if #roster == 0 then
    return
  end
  local added, chosen, shown, options = {}, {}, {}, {}
  for i, topic in ipairs(roster) do
    self:_add_topic(topic.name, "", topic.provider, topic.options)
    options[topic.name] = topic.options
    added[i], shown[i] = topic.name, topic.provider
    if not has_provider_name(topic.name) then
      chosen[topic.name] = topic.provider
      shown[i] = topic.provider .. ":" .. topic.name
    end
  end
  local msg = {
    from = "user",
    text = "/add " .. table.concat(shown, ","),
    added = added,
    names = next(chosen) and chosen or nil,
    options = next(options) and options or nil,
    kept = true,
  }
  self:_show_message(msg)
  self:_record(msg)
  self:_emit("state")
end

---@param id integer
---@return huddle.GroupMessage?
function Group:_answer(id)
  for i = #self.messages, 1, -1 do
    if self.messages[i].id == id then
      return self.messages[i]
    end
  end
  return nil
end

---@param text string
---@return huddle.GroupMessage[]? answers, string? err
function Group:resolve_refs(text)
  local answers = {}
  for _, id in ipairs(M.parse_refs(text)) do
    local answer = self:_answer(id)
    if not answer then
      return nil, string.format("there is no answer #r%d", id)
    elseif answer.recalled then
      return nil, string.format("the answer #r%d was recalled", id)
    end
    answers[#answers + 1] = answer
  end
  return answers
end

---@return string
function Group:_next_block_id()
  self._seq = self._seq + 1
  return "group_" .. self._seq
end

---Add a saved message, or a new one of the user, to the transcript.
---@param msg huddle.GroupMessage
---@param bot? string internal key if the answer is from a workflow bot
function Group:_show_message(msg, bot)
  if msg.session then
    return
  end
  if msg.fresh or msg.renamed or msg.forked then
    local text = msg.fresh and string.format("New sessions without the earlier messages: %s. The answers stay in the channel", self:_names_of(msg.fresh))
      or msg.renamed and string.format("This channel was called %s before", msg.renamed)
      or string.format("Forked from #%s. The agents know what is above, and go on here without changing #%s", msg.forked.from, msg.forked.from)
    self._items[#self._items + 1] = { block = { id = self:_next_block_id(), kind = "notice", level = "info", text = text } }
    return
  end
  if msg.reset then
    local shown = vim.tbl_filter(function(name)
      return not self._workflow_bots[name] and not name:find(":", 1, true)
    end, msg.reset)
    if #shown > 0 then
      self._items[#self._items + 1] = {
        block = {
          id = self:_next_block_id(),
          kind = "notice",
          level = "info",
          text = string.format("New sessions without the recalled messages: %s", self:_names_of(shown)),
        },
      }
    end
    return
  end
  if msg.added or msg.removed then
    local text
    local added = table.concat(vim.tbl_map(function(name)
      local label = M.options_label((msg.options or {})[name])
      return label and string.format("%s (%s)", name, label) or name
    end, msg.added or {}), ", ")
    if msg.removed then
      text = string.format("Removed %s. Earlier answers stay in the channel", table.concat(msg.removed, ", "))
    elseif msg.kept then
      text = string.format("Chat cleared. Still here, with new sessions: %s. /remove takes an agent out", added)
    else
      text = string.format("Added %s.", added)
      for _, name in ipairs(msg.added) do
        local provider = (msg.names or {})[name] or name:match("^(.*)#%d+$")
        local options = (msg.options or {})[name] or {}
        if not is_lead_topic(name, provider, options) and not options.worker then
          text = text .. " Give it work with @" .. name
          break
        end
      end
    end
    self._items[#self._items + 1] = {
      block = { id = self:_next_block_id(), kind = "notice", level = "info", text = text },
    }
    return
  end
  if msg.from == "user" then
    -- The goal of a run has the command; this is what the agent of a step gets.
    local text = not msg.workflow and msg.command or msg.text
    self._items[#self._items + 1] = {
      block = { id = self:_next_block_id(), kind = "user", text = text, edited = msg.edited, recalled = msg.recalled, is_reply = (msg.continues ~= nil or ((msg.delegation or {}).resumes ~= nil and not msg.delegation.fresh)) or nil },
      msg = msg,
    }
    return
  end
  local time = msg.time and (" · " .. os.date("%Y-%m-%d %H:%M", msg.time)) or ""
  local turn = msg.summary_of and "Workflow " or "Turn "
  self._items[#self._items + 1] = {
    task = {
      id = self:_next_block_id(),
      name = msg.from,
      thread = msg.thread,
      -- A summary has a key of its own, which is no topic either.
      bot = bot or msg.summary_of and workflow_bot_key(msg.summary_of, "") or nil,
      summary_of = msg.summary_of,
      provider = msg.provider,
      session_id = msg.session_id,
      reply_id = msg.id,
      log_url = msg.provider and msg.session_id and self._saved_log_url and self._saved_log_url(msg.from, msg.session_id) or nil,
      state = "over",
      deps = {},
      outcome = msg.outcome or "done",
      detail = (msg.recalled and "Recalled" or msg.outcome and (turn .. msg.outcome) or "Done") .. time,
      ended_at = msg.time,
      output = not msg.recalled and msg.text or nil,
      result = msg,
      -- For a summary, the title of the run has these.
      took = not msg.summary_of and type(msg.took) == "string" and msg.took or nil,
      usage = not msg.summary_of and util.to_usage(msg.usage) or nil,
      files = type(msg.files) == "table" and #msg.files > 0 and vim.tbl_map(function(file)
        -- The edits themselves are not saved, so there is no place to go to in the file.
        return vim.tbl_extend("force", file, { items = { { whole = true, deleted = file.note == "deleted" } } })
      end, msg.files) or nil,
    },
  }
end

---@param msg huddle.GroupMessage
---@return string
local function encode_message(msg)
  return vim.json.encode({
    from = msg.from,
    by = msg.by,
    delegation = msg.delegation,
    kind = msg.kind,
    id = msg.id,
    ack_id = msg.ack_id,
    request_uid = msg.request_uid,
    ack_of_run = msg.ack_of_run,
    status_reply = msg.status_reply,
    command = msg.command,
    step_id = msg.step_id,
    summary_of = msg.summary_of,
    result_step = msg.result_step,
    steps = msg.steps,
    to = msg.to,
    threads = msg.threads,
    continues = msg.continues,
    thread = msg.thread,
    added = msg.added,
    kept = msg.kept,
    removed = msg.removed,
    names = msg.names,
    options = msg.options,
    time = msg.time,
    outcome = msg.outcome,
    text = msg.text,
    provider = msg.provider,
    session_id = msg.session_id,
    edited = msg.edited,
    uid = msg.uid,
    reply_to = msg.reply_to,
    also_reply_to = msg.also_reply_to,
    refs = msg.refs,
    read_msgs = msg.read_msgs,
    session = msg.session,
    recalled = msg.recalled,
    stale = msg.stale,
    reset = msg.reset,
    fresh = msg.fresh,
    renamed = msg.renamed,
    forked = msg.forked,
    raw = msg.raw,
    workflow = msg.workflow,
    data = msg.data,
    pinned = msg.pinned,
    took = msg.took,
    resumed = msg.resumed,
    usage = msg.usage,
    context = msg.context,
    files = msg.files,
  })
end

---Add lines to the end of a log. If this fails, the log stays as it was, so that it can be tried again.
---@param path string
---@param lines string[]
---@return integer 0 if they were written
local function append_lines(path, lines)
  local stat = vim.uv.fs_stat(path)
  if stat and stat.size > 0 then
    local fd = assert(vim.uv.fs_open(path, "r", 0))
    local last = vim.uv.fs_read(fd, 1, stat.size - 1)
    vim.uv.fs_close(fd)
    if last ~= "\n" then
      -- Neovim or the computer went down in the middle of a message. The next one must not become a part of it.
      lines = vim.list_extend({ "" }, lines)
    end
  end
  local ok, res = pcall(vim.fn.writefile, lines, path, "a")
  if ok and res == 0 then
    return 0
  end
  if stat then
    vim.uv.fs_truncate(path, stat.size)
  else
    vim.uv.fs_unlink(path)
  end
  return 1
end

---Run a function that writes the log and returns 0. Tell the user the first time it fails.
---@param write fun(path: string): integer
function Group:_save(write)
  local path = self:path()
  local ok, res = pcall(write, path)
  if (not ok or res ~= 0) and not self._save_failed then
    self._save_failed = true
    self:add_notice("warn", "Messages are not being saved to " .. path .. ". Each new message tries again to save all of them")
  end
end

---@param msg huddle.GroupMessage
function Group:_record(msg)
  msg.time = os.time()
  if msg.from == "user" then
    msg.uid = string.format("%x-%x", msg.time, vim.uv.hrtime())
  end
  self.messages[#self.messages + 1] = msg
  self:_save(function(path)
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p", tonumber("700", 8))
    -- Also those before it that could not be saved.
    local first = #self.messages
    while first > 1 and not self._saved[self.messages[first - 1]] do
      first = first - 1
    end
    local new = vim.list_slice(self.messages, first)
    local lines = vim.tbl_map(encode_message, new)
    local res = append_lines(path, lines)
    if res == 0 then
      for i, one in ipairs(new) do
        self._saved[one] = lines[i]
      end
      if self._save_failed then
        self._save_failed = nil
        self:add_notice("info", "All messages are saved again")
      end
    end
    return res
  end)
  self:_retry_recalls()
end

---Take recalled text out of the log that could not be taken out before.
function Group:_retry_recalls()
  if #self._unsaved_recalls == 0 then
    return
  end
  self._unsaved_recalls = vim.tbl_filter(function(msg)
    self:_record_edit(msg)
    return self._saved[msg] ~= encode_message(msg)
  end, self._unsaved_recalls)
  if #self._unsaved_recalls == 0 then
    self:add_notice("info", "Recalled messages are now removed from " .. self:path())
  end
end

---Replace the line of an edited or recalled message in the log.
---@param msg huddle.GroupMessage
function Group:_record_edit(msg)
  if not self._saved[msg] then
    -- It is not in the log yet, and gets there as it is then.
    return
  end
  self:_save(function(path)
    local saved = self._saved[msg]
    -- Messages sent in the same second can have equal lines. The log has them in the order of the messages.
    local later = 0
    for i = #self.messages, 1, -1 do
      if self.messages[i] == msg then
        break
      elseif saved and self._saved[self.messages[i]] == saved then
        later = later + 1
      end
    end
    local lines = vim.fn.readfile(path)
    for i = #lines, 1, -1 do
      if lines[i] == saved then
        if later == 0 then
          lines[i] = encode_message(msg)
          -- Written to a new file first: a failure must not cost the whole log.
          local tmp = path .. ".tmp"
          if vim.fn.writefile(lines, tmp) ~= 0 then
            return 1
          end
          local res = vim.fn.rename(tmp, path)
          if res == 0 then
            self._saved[msg] = lines[i]
          end
          return res
        end
        later = later - 1
      end
    end
    return 1
  end)
end

---Move the saved messages to the archive, so that the channel starts empty. Call after close().
---@return boolean ok false if they could not be moved, string? archived path of the archived messages; nil if there are none
function Group:archive()
  local path = self:path()
  -- Its tasks are cancelled for good.
  task_store.save(task_store.path(path), {}, 0)
  -- The ids of answers start again. What the channel is about stays.
  local function forget_read()
    channel_meta.update(channel_meta.path(path), function(meta)
      meta.read, meta.unread = 0, nil
    end)
  end
  if not vim.uv.fs_stat(path) then
    forget_read()
    return true
  end
  local saved = load_log(path)
  local only_roster = #saved > 0 and vim.iter(saved):all(function(msg)
    return M.is_control(msg) or msg.kept == true
  end)
  if only_roster then
    -- Nothing was said since the channel was cleared.
    local ok, err = vim.uv.fs_unlink(path)
    if not ok then
      util.notify(string.format("could not clear %s: %s", path, err), vim.log.levels.ERROR)
    else
      forget_read()
    end
    return ok ~= nil
  end
  -- In a directory of its own: the files next to the channels are channels.
  local dir = M.log_path(self.cwd):gsub("%.jsonl$", "") .. "/archive"
  local name = self.channel == M.MAIN and M.MAIN or vim.fn.fnamemodify(path, ":t:r")
  local base = string.format("%s/%s-%s", dir, name, os.date("%Y%m%d-%H%M%S"))
  local target, n = base .. ".jsonl", 1
  while vim.uv.fs_stat(target) do
    n = n + 1
    target = string.format("%s-%d.jsonl", base, n)
  end
  local ok, err = pcall(vim.fn.mkdir, dir, "p", tonumber("700", 8))
  if ok then
    ok, err = vim.uv.fs_rename(path, target)
  end
  if not ok then
    util.notify(string.format("could not archive %s: %s", path, err), vim.log.levels.ERROR)
    return false
  end
  channel_meta.replace(channel_meta.path(target), { about = channel_meta.load(channel_meta.path(path)).about })
  forget_read()
  return true, target
end

---@param text any
---@param max integer
---@return string
local function one_line(text, max)
  local flat = vim.trim((util.strip_ansi(tostring(text or "")):gsub("%s+", " ")))
  local cut, was_cut = util.truncate_chars(flat, max)
  return was_cut and (cut .. "...") or cut
end

---@param started_ns integer
---@return string
local function elapsed(started_ns)
  return util.format_secs(math.floor((vim.uv.hrtime() - started_ns) / 1e9))
end

---Like elapsed(), with tenths of a second for short times.
---@param started_ns integer
---@return string
local function short_elapsed(started_ns)
  local secs = (vim.uv.hrtime() - started_ns) / 1e9
  return secs < 60 and string.format("%.1fs", secs) or elapsed(started_ns)
end

---@param tasks huddle.GroupTask[]
---@return string
local function task_names(tasks)
  local names = {}
  for _, task in ipairs(tasks) do
    if not vim.tbl_contains(names, task.name) then
      names[#names + 1] = task.name
    end
  end
  return table.concat(names, ", ")
end

---@param task huddle.GroupTask
---@return huddle.GroupTask[]
local function open_deps(task)
  return vim.tbl_filter(function(dep)
    return dep.state ~= "over"
  end, task.deps)
end

---Whether what waits for a task that is over can go on.
---@param task huddle.GroupTask
---@return boolean
local function lets_pass(task)
  return task.outcome == "done" or task.outcome == "skipped"
end

---Whether a task runs also if one that it waits for has failed: the lead of a `/delegate` hears how each of its tasks
---ended. One that the user has cancelled still blocks it.
---@param task huddle.GroupTask
---@param dep huddle.GroupTask one that is over
---@return boolean
local function tolerates(task, dep)
  local mark = task.msg and task.msg.delegation
  if not mark or mark.kind ~= "collect" or dep.outcome == "cancelled" then
    return false
  end
  -- Without a check that has worked, the lead would only say again that the goal is reached.
  return not mark.checked or (dep.msg ~= nil and dep.msg.workflow ~= nil and dep.msg.workflow.tolerated_by ~= nil)
end

---Why a step of a workflow has nothing to do. Only for tasks whose dependencies are over.
---@param task huddle.GroupTask
---@return string? reason nil if it has to run, also if a verdict is missing
local function skip_reason(task)
  local mark = task.msg and task.msg.workflow
  local reasons = {}
  for name, verdicts in pairs(mark and mark.skip_if or {}) do
    local last, found
    for _, dep in ipairs(task.deps) do
      if dep.name == name then
        found = true
        last = dep.outcome ~= "skipped" and dep or last
      end
    end
    local verdict = last and M.parse_verdict(last.output)
    if not found or (last and not vim.tbl_contains(verdicts, verdict)) then
      return nil
    end
    reasons[#reasons + 1] = last and string.format("the verdict of %s is %s", name, verdict) or name .. " was skipped"
  end
  table.sort(reasons)
  return #reasons > 0 and table.concat(reasons, ", ") or nil
end

---@param task huddle.GroupTask
---@return string for a step that may be skipped, such as " · runs if reviewer says changes"; "" for others
local function condition_label(task)
  local parts = {}
  for name, verdicts in pairs(task.msg and task.msg.workflow and task.msg.workflow.when or {}) do
    parts[#parts + 1] = string.format("%s says %s", name, table.concat(verdicts, " or "))
  end
  table.sort(parts)
  return #parts > 0 and " · runs if " .. table.concat(parts, ", or ") or ""
end

---The cancelled tasks a queued task waits for. It is blocked until the user retries them.
---@param task huddle.GroupTask
---@return huddle.GroupTask[]
local function cancelled_deps(task)
  return vim.tbl_filter(function(dep)
    return dep.state == "over" and dep.outcome == "cancelled"
  end, task.deps)
end

---Whether the user is editing the message of a task that has not started. It does not start meanwhile.
---@param task huddle.GroupTask
---@return boolean
local function is_held(task)
  return task.state == "queued" and task.msg ~= nil and task.msg.editing == true
end

---Whether a task cannot start before the user does something: it is blocked, paused, or on hold, or waits for such a task.
---@param task huddle.GroupTask
---@return boolean
local function is_stuck(task)
  return task.state == "queued" and (task.paused ~= nil or is_held(task) or #cancelled_deps(task) > 0 or vim.iter(open_deps(task)):any(is_stuck))
end

---Whether a task cannot start before the user retries one that was cancelled.
---@param task huddle.GroupTask
---@return boolean
local function is_blocked(task)
  return task.state == "queued" and not task.paused and not is_held(task) and (#cancelled_deps(task) > 0 or vim.iter(open_deps(task)):any(is_blocked))
end

---What a running agent is doing, in one line.
---@param task huddle.GroupTask
---@return string
local function progress(task)
  local member = task.member
  if not task.sent then
    return "Starting..."
  end
  local tools, running, step = 0, nil, nil
  local steer = task.steers and task.steers[#task.steers].block.steer
  for i = task.first, #member.blocks do
    local blk = member.blocks[i]
    if blk.kind == "tool_call" then
      tools = tools + 1
      if blk.status == "pending" or blk.status == "in_progress" or blk.status == "running" then
        running = blk
      end
    elseif blk.kind == "plan" then
      step = nil
      for n, entry in ipairs(blk.entries or {}) do
        if type(entry) == "table" and entry.status == "in_progress" then
          step = string.format("[%d/%d] %s", n, #blk.entries, one_line(entry.content, 60))
          break
        end
      end
    end
  end
  local now
  local pending = member.pending_permissions[1]
  if member.state == "cancelling" then
    now = "Cancelling..."
  elseif pending then
    now = "Needs your answer: " .. one_line((pending.tool_call or {}).title or "permission", 100)
  elseif running then
    now = one_line(running.title or running.tool_call_id or "tool", 100)
  elseif member.state == "streaming" then
    now = "Writing..."
  else
    now = "Thinking..."
  end
  local parts = { now }
  if steer == "waiting" and member.state ~= "cancelling" then
    parts[2] = "has not read your message yet"
  end
  if step then
    table.insert(parts, 1, step)
  end
  if tools > 0 then
    parts[#parts + 1] = string.format("%d tool call%s", tools, tools == 1 and "" or "s")
  end
  return table.concat(parts, " · ")
end

---@param task huddle.GroupTask
---@return huddle.Block
local function status_block(task)
  local writer = task.source or task
  local blk = { id = task.id, kind = "status", link = writer.log_url or (writer.member and writer.member.log_url) }
  blk.status = task.state == "over" and task.outcome or task.state
  if task.state == "running" then
    blk.active = true
    blk.started_ns = task.started_ns
    blk.text = progress(task)
    task.shown = blk.text
  elseif task.state == "queued" then
    local deps, cancelled = open_deps(task), cancelled_deps(task)
    if is_held(task) then
      blk.text = "On hold while you edit the message"
    elseif task.paused then
      blk.status = "paused"
      blk.text = (task.paused == "running" and "Interrupted when Neovim was closed" or "Not started before Neovim was closed") .. ". /retry continues it"
    elseif #cancelled > 0 then
      local names = task_names(cancelled)
      blk.status = "blocked"
      -- An edit can take the agent out of the message, and then there is nothing to run again.
      local can_run = vim.iter(cancelled):all(function(dep)
        return dep.msg ~= nil and is_mentioned(dep)
      end)
      blk.text = string.format("Blocked: %s cancelled. ", names) .. (can_run and string.format("/retry %s runs it again", (names:gsub(", ", ","))) or "Edit this message to go on without it")
    else
      blk.text = #deps > 0 and ("Waiting for " .. task_names(deps) .. condition_label(task)) or task.can_join and "Sent as soon as the agent has started" or "Queued"
    end
  else
    blk.text = task.detail
    blk.level = (task.outcome == "failed" or task.outcome == "dropped") and "error" or nil
    blk.files = task.files
    -- The title says the rest.
    blk.hidden = task.outcome == "done" and task.output ~= nil
    blk.pinned = task.result ~= nil and task.result.pinned and not task.result.recalled
  end
  return blk
end

---@class huddle.RunStep
---@field agent string
---@field key? string thread; nil for a step of a workflow
---@field msg huddle.GroupMessage
---@field task? huddle.GroupTask its last attempt
---@field block? huddle.Block one line about it

---A run of a workflow as the channel shows it: a line for each step, and its summary. A message to several agents has
---one too, with a line for each agent.
---@class huddle.RunCard
---@field id string
---@field is_message? boolean it is for a message to several agents, not for a run
---@field steps huddle.RunStep[]
---@field goal? huddle.Block what the user asked for; nil for a message, which is shown itself
---@field title huddle.Block
---@field over integer number of steps that are over; for a message, of agents that have answered
---@field open boolean whether a step runs, or can start without the user retrying another one
---@field answer? huddle.GroupTask its summary. For runs of earlier versions, which have none, the last step that ran

---@param card huddle.RunCard
local function finish_card(card)
  local first, over, open, answered = card.steps[1].msg, 0, false, 0
  local saved = card.answer and card.answer.result.steps or {}
  for i, step in ipairs(card.steps) do
    local task = step.task
    -- Skipped steps are not saved as tasks, but the summary has them.
    local was_skipped = not task and type(saved[i]) == "table" and saved[i].status == "skipped"
    local blk = task and status_block(task) or { status = "skipped", text = step.msg.recalled and "Recalled" or was_skipped and "Skipped" or "Not run" }
    over = over + (was_skipped and 1 or 0)
    answered = answered + (task and task.state == "over" and task.outcome == "done" and 1 or 0)
    if task and task.state == "over" then
      over = over + 1
      if blk.hidden then
        local verdict = M.parse_verdict(task.output)
        blk.text = verdict and "Verdict: " .. verdict or "Done"
      end
    elseif task then
      open = open or not is_blocked(task)
      blk.status = task.state == "running" and task.member.pending_permissions[1] and "permission" or blk.status
    end
    -- An answer can be for several messages. Only the line at its own one has the id of the task.
    local uid = task and (task.msg and task.msg.uid or (task.result or {}).reply_to)
    local id = uid == step.msg.uid and task.id or step.msg.uid .. "_" .. (step.key or step.agent)
    step.block = vim.tbl_extend("force", blk, { id = "step_" .. id, kind = "step", agent = step.agent, hidden = false })
  end
  card.over = card.is_message and answered or over
  if card.is_message then
    card.open = open
    card.title = { id = "fold_" .. card.id, kind = "workflow", text = string.format("Agents · %d/%d completed", answered, #card.steps), is_message = true }
    return
  end
  for i = (open or card.answer) and 0 or #card.steps, 1, -1 do
    local task = card.steps[i].task
    if task and task.outcome ~= "skipped" then
      card.answer = task.output and task.reply_id and task or nil
      break
    end
  end
  card.goal = {
    id = "run_" .. card.id,
    kind = "user",
    -- Runs of earlier versions do not have the goal, only the whole first message.
    by = first.by,
    text = first.command or first.workflow.goal or (first.text or ""):gsub("^[^\n]*\n", "", 1),
    workflow = not first.command and first.workflow.name or nil,
    recalled = first.recalled,
    time = first.time,
  }
  local parts = { first.workflow.name, string.format("%d/%d", over, #card.steps) }
  local summary = not open and card.answer and card.answer.summary_of and card.answer.result
  if summary then
    parts[#parts + 1] = summary.outcome
    parts[#parts + 1] = summary.took
    local usage = util.to_usage(summary.usage)
    local spent = util.usage_label(usage and vim.tbl_extend("force", usage, { secs = false }), true)
    parts[#parts + 1] = spent ~= "" and spent or nil
  end
  card.open = open
  card.title = { id = "fold_" .. card.id, kind = "workflow", text = table.concat(parts, " · ") }
end

---Rebuild the transcript.
function Group:_rebuild()
  local blocks, turn_of, pending = {}, {}, {}
  local cards, card_of, step_of = {}, {}, {} -- `step_of` by uid of the message, and thread or agent
  local status_of = {}
  local block_of = {} -- messages of the user, by uid
  local function add(blk, task, card)
    blocks[#blocks + 1] = blk
    turn_of[blk.id] = task
    card_of[blk.id] = card
  end
  ---@return huddle.RunCard?
  local function card_of_message(msg)
    local mark, threads = msg.workflow, threads_of(msg)
    if not msg.uid then
      return nil
    end
    if not mark and #threads < 2 then
      return nil
    end
    local id = mark and mark.id or "msg_" .. msg.uid
    local card = cards[id] or { id = id, is_message = not mark or nil, steps = {} }
    cards[id] = card
    step_of[msg.uid] = {}
    for _, thread in ipairs(mark and { threads[1] or { name = "?", key = "?" } } or threads) do
      local step = { agent = thread.name, key = not mark and thread.key or nil, msg = msg }
      card.steps[#card.steps + 1] = step
      step_of[msg.uid][thread.key] = { card = card, step = step }
    end
    return card
  end
  ---@param uid? string
  ---@param task huddle.GroupTask
  local function find_step(uid, task)
    local found = uid and step_of[uid]
    if not found then
      return nil
    end
    -- The step of a workflow has only one agent, which the task can have under another name.
    local _, only = next(found)
    return found[bot_key(task)] or found[task.name] or (only and not only.card.is_message and only) or nil
  end
  ---@return huddle.RunCard? card nil if the task is also for a message that is not of the run
  local function card_of_task(task)
    if task.summary_of then
      local card = cards[task.summary_of]
      if card then
        card.answer = task
      end
      return card
    end
    local answer = task.result or {}
    local found = find_step(task.msg and task.msg.uid or answer.reply_to, task)
    local uids = vim.list_extend({}, answer.also_reply_to or {})
    for _, msg in ipairs(task.joined or {}) do
      uids[#uids + 1] = msg.uid
    end
    for _, uid in ipairs(uids) do
      local other = find_step(uid, task)
      if other then
        other.step.task = task
      end
    end
    if found then
      found.step.task = task
      return found.card
    end
  end
  for _, item in ipairs(self._items) do
    local task = item.task
    if item.for_paused and #self:paused_tasks() == 0 then
      -- The user has decided about all of them.
    elseif not task then
      local card = item.msg and card_of_message(item.msg) or nil
      if item.msg then
        item.block.to, item.block.time, item.block.pinned = item.msg.to or {}, item.msg.time, item.msg.pinned
        item.block.by = item.msg.by
        if item.msg.uid and not item.msg.workflow then
          block_of[item.msg.uid] = item.block
        end
      end
      add(item.block, nil, card)
    else
      local card = card_of_task(task)
      status_of[task] = status_block(task)
      add(status_of[task], task, card)
      if task.state == "running" then
        for _, blk in ipairs(task.member.pending_permissions) do
          add(blk, task, card)
          pending[#pending + 1] = blk
        end
      elseif task.state == "over" and task.output then
        add({ id = task.id .. "_output", kind = "assistant", text = task.output }, task, card)
      end
    end
  end
  for _, card in pairs(cards) do
    local summary = card.answer
    if summary then
      for _, step in ipairs(card.steps) do
        if step.task and step.task.result and step.task.result.step_id == summary.result.result_step then
          summary.source = step.task
        end
      end
    end
    finish_card(card)
    if summary and card.open and not summary.result.recalled and status_of[summary] then
      local blk = status_of[summary]
      blk.text, blk.level, blk.hidden = "Goes on. This is the result from before, and changes when the workflow is over", nil, false
    end
    for _, step in ipairs(card.steps) do
      turn_of[step.block.id] = step.task
    end
  end
  local question_of = {}
  for task in pairs(status_of) do
    local answer = task.result or {}
    local card = task.summary_of and cards[task.summary_of]
    -- The steps of a workflow answer the workflow, and are below its goal anyway.
    local blk = card and card.goal or block_of[task.msg and task.msg.uid or answer.reply_to or ""]
    if blk then
      question_of[task.id] = { block = blk, more = #(answer.also_reply_to or task.joined or {}) }
    end
  end
  self.goal_entries = require("huddle.goal_cards").build(self._items, blocks, turn_of, card_of, status_of)
  self.question_of = question_of
  self.card_of, self.cards = card_of, cards
  self.blocks, self.turn_of, self.pending_permissions = blocks, turn_of, pending
  self.state = #pending > 0 and "permission" or (self:is_busy() and "busy" or "idle")
end

-- Changes of a member session that the channel shows at most in the status line of its task.
local STATUS_ONLY = {
  stream = true,
  tool_stream = true,
  tool = true,
  plan = true,
  usage = true,
  notice = true,
  info = true,
  config = true,
  toggle = true,
}

---Whether a change of a member session makes no difference in the channel. Agents write many tokens while their
---status line stays the same, and drawing a long channel again for each of them is slow.
---@param name string
---@param member huddle.Session
---@param reason string
---@return boolean
function Group:_is_unseen(name, member, reason)
  if not STATUS_ONLY[reason] then
    return false
  end
  local task = self._running[name]
  if not task or task.member ~= member then
    return true
  end
  return task.shown == progress(task)
end

---@param reason string
function Group:_emit(reason)
  if self._pending_turn_end then
    local info = self._pending_turn_end
    self._pending_turn_end = nil
    self.last_speaker, self.last_outcome = info.speaker, info.outcome
    if reason ~= "turn_end" then
      reason = "turn_end"
    end
  end
  self:_rebuild()
  if not self._closed and reason ~= "stream" and reason ~= "tool_stream" and reason ~= "usage" then
    self:_save_tasks()
  end
  if self._on_change and not self._closed then
    self._on_change(reason)
  end
  if reason ~= "stream" and reason ~= "tool_stream" and reason ~= "usage" then
    -- After the view, which marks what the user sees as read.
    self:_save_read()
  end
end

---@param level "info"|"warn"|"error"
---@param text string
function Group:add_notice(level, text)
  self._items[#self._items + 1] = {
    block = { id = self:_next_block_id(), kind = "notice", level = level, text = text },
  }
  self:_emit("notice")
end

---Tell the user if another agent changes a file at the same time, also one of another channel of the directory.
---@param task huddle.GroupTask
---@param file string absolute path
function Group:_check_conflict(task, file)
  local groups = vim.list_extend({ self }, self._other_channels and self._other_channels() or {})
  for _, group in ipairs(groups) do
    for _, item in ipairs(group._items) do
      local other = item.task
      if
        other
        and other ~= task
        and not (group == self and bot_key(other) == bot_key(task))
        and not other.resumed_by
        and (other.edits or {})[file]
        and (other.state == "running" or (other.ended_ns or 0) > task.turn_ns)
      then
        local function text(home)
          local names = {}
          for _, pair in ipairs({ { group, other }, { self, task } }) do
            names[#names + 1] = pair[2].name .. (pair[1] ~= home and " (#" .. pair[1].channel .. ")" or "")
          end
          return string.format("%s is changed by %s at the same time. Check that neither undoes the work of the other", task.edits[file], table.concat(names, " and "))
        end
        self:add_notice("warn", text(self))
        if group ~= self then
          group:add_notice("warn", text(group))
        end
        util.notify(text(self), vim.log.levels.WARN)
        return
      end
    end
  end
end

---Remember the files that a running agent edits, from the time it asks for it. Changes by shell commands are not known.
---@param name string
---@param member huddle.Session
function Group:_note_edits(name, member)
  local task = self._running[name]
  if not task or task.member ~= member or not task.sent then
    return
  end
  task.edits = task.edits or {}
  for i = task.first, #member.blocks do
    local blk = member.blocks[i]
    local content = blk.kind == "tool_call" and blk.status ~= "failed" and blk.status ~= "cancelled" and blk.content
      or blk.kind == "permission" and blk.perm_state == "pending" and (blk.tool_call or {}).content
    for _, item in ipairs(type(content) == "table" and content or {}) do
      if type(item) == "table" and item.type == "diff" and item.file then
        local file = changes.absolute_path(item, self.cwd)
        if not task.edits[file] then
          task.edits[file] = util.shorten_path(file, self.cwd)
          self:_check_conflict(task, file)
        end
      end
    end
  end
end

---Tell the user if the CLI does not offer the options that were chosen for a topic.
---@param key string thread or internal workflow bot key
---@param member huddle.Session
function Group:_check_options(key, member)
  local topic = self:_bot(key)
  local options = topic and member.chosen_options
  if not options or topic.options_checked then
    return
  end
  topic.options_checked = true
  local name = member.group_name or key
  local current = (member.models or {}).currentModelId
  -- For agy, the current model has the effort in its id, but the option does not.
  local base = (member:find_config_option("model") or {}).currentValue
  if options.model and current and current ~= options.model and base ~= options.model then
    self:add_notice("warn", string.format("%s runs on the model %s, not on %s", name, current, options.model))
  end
  if options.effort then
    local opt = member:find_config_option("thought_level")
    local values = vim.tbl_map(function(choice)
      return tostring(choice.value)
    end, opt and util.flatten_select_options(opt.options) or {})
    if not opt then
      self:add_notice("warn", string.format("%s has no effort setting, so effort:%s does nothing; its models may have the effort in their name", name, options.effort))
    elseif #values > 0 and not vim.list_contains(values, options.effort) then
      self:add_notice("warn", string.format("%s does not list the effort %s, only %s", name, options.effort, table.concat(values, ", ")))
    end
  end
end

---What a session of an agent is started with, or why it cannot be started.
---@param key string thread or internal workflow bot key
---@param provider string
---@return huddle.ResolvedProvider?, string?
function Group:_resolve_member(key, provider)
  local cfg, options = config.options.providers[provider], (self:_bot(key) or {}).options
  if type(cfg) == "table" and options and (options.role or options.model or options.effort) then
    local err
    cfg, err = roles.apply(provider, cfg, options)
    if not cfg then
      return nil, err
    end
  end
  local resolved, err = providers.resolve(provider, cfg)
  local bot = self._workflow_bots[key]
  local workflow = bot and bot.workflow and (config.options.workflows or {})[bot.workflow]
  if resolved and type(workflow) == "table" then
    resolved.env = providers.merge_env(resolved.env, workflow.env)
  end
  return resolved, err
end

---@param key string thread or internal workflow bot key
---@param provider string
---@param resolved huddle.ResolvedProvider
---@param stopped? boolean create a stopped empty session for a reset agent's log
---@return huddle.Session
function Group:_create_member(key, provider, resolved, stopped)
  self._member_seq = self._member_seq + 1
  local member
  member = session_mod.new(provider, resolved, {
    cwd = self.cwd,
    block_prefix = string.format("member%d_", self._member_seq),
    on_change = function(reason)
      if self._closed or self.members[key] ~= member then
        return
      end
      if self._on_member_change then
        self._on_member_change(member, reason)
      end
      if self._running[key] then
        self._running[key].heard_ns, self._running[key].silent = vim.uv.hrtime(), nil
      end
      if reason == "tool" or reason == "permission" then
        self:_note_edits(key, member)
      end
      if reason == "ready" then
        self:_check_options(key, member)
        self:_send(key)
        return
      end
      if reason == "turn_end" and self._running[key] then
        self._running[key].turn_outcome = member.last_outcome
        self._running[key].usage = util.add_usage(self._running[key].usage, member.turn_usage)
      elseif reason == "stop" and self._running[key] then
        self._running[key].turn_outcome = self._running[key].turn_outcome or "stopped"
      end
      if reason ~= "stream" and reason ~= "tool_stream" and reason ~= "toggle" then
        -- Deferred: a rejection reason may start a follow-up turn right after turn_end.
        vim.schedule(function()
          self:_settle(key, member)
        end)
      end
      -- The group's own turn_end follows when the task is over.
      if not self:_is_unseen(key, member, reason) then
        self:_emit(reason == "turn_end" and "state" or reason)
      end
    end,
    on_permission = function(blk)
      if not self._closed and self._on_permission then
        self._on_permission(blk)
      end
    end,
  })
  local is_workflow = self._workflow_bots[key] ~= nil
  member.group, member.group_name, member.group_key = self, is_workflow and self._workflow_bots[key].name or self._threads[key] or key, key
  member.workflow_bot = is_workflow or nil
  member.chosen_options = resolved.provider_cfg.chosen_options
  if stopped and member.state == "starting" then
    member.state = "stopped"
  end
  local prev = self.members[key]
  self.members[key] = member
  local session_id = prev and prev.session_id or self._session_ids[key]
  -- Nothing to resume if the session was never given a task.
  member.resume_id = not stopped and (self._read[key] or 0) > 0 and session_id or nil
  local fork = self._forks[key]
  if member.resume_id and fork and fork.id == session_id then
    -- It gets an id of its own when it has started.
    member.fork_at = fork.at
  elseif member.resume_id then
    member.session_id = session_id
  else
    self._read[key] = 0
  end
  local continued = member.resume_id ~= nil and prev ~= nil
  if continued then
    -- The history is loaded into the new session, so it takes the place of the old one.
    member.log_url = prev.log_url
    for _, item in ipairs(self._items) do
      if item.task and item.task.member == prev then
        item.task.member, item.task.first_id = member, nil
      end
    end
  end
  local old = (continued or stopped or (prev and #prev.blocks == 0 and prev.state == "stopped")) and prev or nil
  if self._on_member then
    self._on_member(member, old, continued)
  end
  return member
end

---@param key string thread or internal workflow bot key
---@param provider string
---@return huddle.Session?, string?
function Group:_new_member(key, provider)
  local resolved, err = self:_resolve_member(key, provider)
  if not resolved then
    return nil, err
  end
  return self:_create_member(key, provider, resolved)
end

---Whether a task directly or indirectly waits for another one.
---@param task huddle.GroupTask
---@param other huddle.GroupTask
---@param seen? table<huddle.GroupTask, boolean>
---@return boolean
local function waits_for(task, other, seen)
  seen = seen or {}
  for _, dep in ipairs(task.deps) do
    if dep == other then
      return true
    end
    if not seen[dep] then
      seen[dep] = true
      if waits_for(dep, other, seen) then
        return true
      end
    end
  end
  return false
end

---@param task huddle.GroupTask
local function notify_over(task)
  local on_over = task.on_over
  task.on_over = nil
  if on_over then
    vim.schedule(function()
      on_over(task)
    end)
  end
end

---@param task huddle.GroupTask
---@param outcome string
---@param detail string
function Group:_finish(task, outcome, detail)
  task.state, task.outcome, task.detail = "over", outcome, detail
  task.live_id = nil
  task.ended_ns = vim.uv.hrtime()
  self._over_seq = self._over_seq + 1
  task.seq = self._over_seq
  notify_over(task)
  for i, other in ipairs(self._tasks) do
    if other == task then
      table.remove(self._tasks, i)
      break
    end
  end
end

---Why a task was not run.
---@param failed huddle.GroupTask[] tasks it waited for
---@return string
function Group:_dropped_detail(failed)
  local gone = vim.tbl_filter(function(dep)
    return dep.gone or not self:_bot(bot_key(dep))
  end, failed)
  if #gone > 0 then
    return string.format("Not run: it waits for %s, which was removed. Send a new message to run it without that", task_names(gone))
  end
  return "Not run: " .. task_names(failed) .. " did not finish. /retry runs both, a new message only this one"
end

---Start every queued task whose topic is free and whose dependencies are done, oldest first.
---A task is dropped if a dependency failed, and stays queued if one was cancelled or its message is being edited.
function Group:_pump()
  if self._closed or self._posting then
    return
  end
  local changed = true
  while changed do
    changed = false
    local held = {}
    for _, task in ipairs(vim.list_slice(self._tasks)) do
      local key = bot_key(task)
      if task.paused then
        -- Later tasks of the topic go first: the user may never resume it.
      elseif is_held(task) then
        -- Later tasks of the topic do not overtake it if it could start now.
        held[key] = held[key] or (#open_deps(task) == 0 and #cancelled_deps(task) == 0)
      elseif task.state == "queued" then
        local ready = #open_deps(task) == 0 and #cancelled_deps(task) == 0
        local mark = task.msg.workflow
        local failed = mark and mark.tolerant and {} or vim.tbl_filter(function(dep)
          -- A summary has to say what is missing if the run went on without a step.
          local tolerated = mark and mark.summary and dep.msg and dep.msg.workflow and dep.msg.workflow.tolerated_by
          return dep.state == "over" and not lets_pass(dep) and dep.outcome ~= "cancelled" and not tolerated and not tolerates(task, dep)
        end, task.deps)
        if #failed > 0 then
          task.dropped_for = failed
          self:_finish(task, "dropped", self:_dropped_detail(failed))
          changed = true
        elseif ready and self:_run_without_agent(task) then
          changed = true
        elseif ready and not self._running[key] and not held[key] then
          self:_start(task)
          changed = changed or task.state == "over"
        elseif task.can_join and self._running[key] and self._running[key].sent then
          -- A deferred send_now is a single attempt, even if the driver rejects it.
          task.can_join = nil
          local ok, err = self:send_now(task)
          if not ok then
            self:_emit("prompt")
            util.notify(err, vim.log.levels.INFO)
          end
        end
      end
    end
  end
  self:_check_runs()
end

---@param task huddle.GroupTask
---@return huddle.WorkflowMark? mark also if a later message has taken over the turn of the step
local function mark_of(task)
  for _, msg in ipairs(vim.list_extend({ task.msg }, task.joined or {})) do
    if msg.workflow then
      return msg.workflow
    end
  end
end

---@param task huddle.GroupTask
---@return huddle.Delegation? mark also if a later message has taken over the turn
local function delegation_of(task)
  for _, msg in ipairs(vim.list_extend({ task.msg }, task.joined or {})) do
    if msg.delegation then
      return msg.delegation
    end
  end
end

---Whether an answer belongs to a run of a workflow.
---@param answer huddle.GroupMessage
---@param mark huddle.WorkflowMark
---@return boolean
function Group:_is_of_run(answer, mark)
  return is_answer(answer) and self:_answer_run_id(answer) == mark.id
end

---Call the `input` or `output` of a workflow step.
---@param task huddle.GroupTask
---@param field "input"|"output"
---@param text? string
---@return boolean has false if the step has none, or it failed
---@return any first, any second, any third
function Group:_call_step(task, field, text)
  local mark = mark_of(task)
  local workflow = mark and (config.options.workflows or {})[mark.name]
  -- The configuration may have changed since the run was started.
  local step = type(workflow) == "table" and (workflow.steps or {})[mark.step]
  local fn = step and step.agent == task.name and step[field]
  if not fn or not mark.goal then
    return false
  end
  local run = { goal = mark.goal, answers = {} }
  for _, msg in ipairs(self.messages) do
    if not msg.outcome and not msg.recalled and self:_is_of_run(msg, mark) then
      run.answers[msg.from] = { text = msg.text, data = msg.data }
    end
  end
  local result
  if field == "input" then
    result = { pcall(fn, run) }
  else
    result = { pcall(fn, text, run) }
  end
  if not result[1] then
    util.notify(string.format("the %s of step %d of the workflow %s failed: %s", field, mark.step, mark.name, tostring(result[2])), vim.log.levels.ERROR)
    return false
  end
  return true, result[2], result[3], result[4]
end

---@param run_id string
---@return huddle.GroupMessage? the result of a run
function Group:_run_result(run_id)
  for i = #self.messages, 1, -1 do
    if self.messages[i].summary_of == run_id then
      return self.messages[i]
    end
  end
end

---What a task waits for. The lead of a `/delegate` waits for all steps of a workflow that it has started, but gets only
---the result of the run, so there is one entry for them.
---@param task huddle.GroupTask
---@return huddle.GroupTask[]
function Group:_awaited(task)
  local out, runs = {}, {}
  for _, dep in ipairs(task.deps) do
    local bot = not task.bot and dep.bot and self._workflow_bots[dep.bot]
    local run = bot and runs[bot.run_id]
    if not bot then
      out[#out + 1] = dep
    elseif not run then
      local result = self:_run_result(bot.run_id)
      run = { name = "the workflow " .. (bot.workflow or "?"), bot = workflow_bot_key(bot.run_id, ""), run_id = bot.run_id, result = result, files = result and result.files, state = "over", outcome = "done", deps = {} }
      runs[bot.run_id], out[#out + 1] = run, run
    end
    if run and dep.state ~= "over" then
      run.state = dep.state
    end
  end
  return out
end

---Skip a step of a workflow that has nothing to do, or answer it if that needs no agent. The same for the lead of a
---`/delegate` if a check has confirmed that the goal is reached.
---@param task huddle.GroupTask one that could start now
---@return boolean over false if its agent has to run
function Group:_run_without_agent(task)
  local delegation = not task.bot and task.msg.delegation
  if delegation and delegation.kind == "collect" then
    local awaited = self:_awaited(task)
    local missing = false
    for _, dep in ipairs(awaited) do
      if dep.run_id and (not dep.result or self._run_again[dep.run_id]) then
        self._runs[dep.run_id], missing = true, true
      end
    end
    if missing then
      -- The results of runs are posted when nothing can start any more, but the lead needs them now.
      self:_check_runs()
      awaited = self:_awaited(task)
    end
    local check = delegation.checked and awaited[1] and awaited[1].result
    if check and not check.outcome and not check.recalled and M.parse_verdict(check.text) == delegate.MET then
      self:_finish(task, "skipped", string.format("The goal is reached: #r%d confirms its condition", check.id))
      return true
    end
    return false
  end
  local reason, answer = skip_reason(task), nil
  if not reason then
    local has, input
    has, input, reason, answer = self:_call_step(task, "input")
    if not has or input then
      return false
    end
  end
  if answer then
    self:_answer_for(task, answer)
  else
    self:_finish(task, "skipped", "Skipped: " .. (reason or "there is nothing to do"))
  end
  return true
end

---Give the answer of a task its id: the next `#r`, or one within its run for a step of a workflow.
---@param task huddle.GroupTask
---@param answer huddle.GroupMessage
function Group:_number_answer(task, answer)
  local mark = task.bot and mark_of(task)
  if not mark then
    self._last_id = self._last_id + 1
    task.reply_id, answer.id = self._last_id, self._last_id
    return
  end
  local count = self:_count_answers(task.msg.uid) + 1
  answer.step_id = string.format("%s/%d", mark.id, mark.step) .. (count > 1 and "." .. count or "")
end

---@param uid? string
---@return integer number of answers to a message
function Group:_count_answers(uid)
  local count = 0
  for _, msg in ipairs(uid and self.messages or {}) do
    if is_answer(msg) and (msg.reply_to == uid or vim.tbl_contains(msg.also_reply_to or {}, uid)) then
      count = count + 1
    end
  end
  return count
end

---Finish a task with an answer that its agent did not write.
---@param task huddle.GroupTask
---@param text string
function Group:_answer_for(task, text)
  task.no_agent = true
  task.output, task.ended_at = text, os.time()
  self:_finish(task, "done", "Done without the agent")
  task.result = { from = task.name, text = text, provider = task.provider, reply_to = task.msg.uid }
  self:_number_answer(task, task.result)
  self:_record(task.result)
end

---The files that the steps of a run have edited, each once.
---@param card huddle.RunCard
---@return table[]? files as in a message
local function run_files(card)
  local files, by_path = {}, {}
  for _, step in ipairs(card.steps) do
    for _, file in ipairs(step.task and step.task.files or {}) do
      local known = by_path[file.path]
      if known then
        known.added, known.removed, known.note = known.added + file.added, known.removed + file.removed, file.note or known.note
      else
        known = { path = file.path, file = file.file, added = file.added, removed = file.removed, note = file.note }
        by_path[file.path], files[#files + 1] = known, known
      end
    end
  end
  return #files > 0 and files or nil
end

---How a run ended that cannot go on by itself, and what it has to show for it.
---@param card huddle.RunCard
---@return huddle.GroupMessage summary without what it took
local function summarize(card)
  local steps, problems, dropped = {}, {}, {}
  local failed, cancelled, tolerated = false, false, false
  local summary, result, last
  local before = card.answer and card.answer.summary_of and card.answer.result.steps or {}
  for i, step in ipairs(card.steps) do
    local task, mark = step.task, step.msg.workflow
    local status = task and task.state == "over" and task.outcome or "not run"
    if not task and type(before[i]) == "table" and before[i].status == "skipped" then
      status = "skipped"
    end
    if task and task.state ~= "over" then
      cancelled = true
    elseif status == "done" then
      status = M.parse_verdict(task.output) or status
      if task.output and task.result then
        last = task
        result = mark.result and task or result
        summary = mark.summary and task or summary
      end
    elseif task and status ~= "skipped" then
      local line = string.format("- %s: %s", task.name, one_line(task.detail, 300))
      if mark.tolerated_by then
        tolerated = true
      elseif status == "cancelled" then
        cancelled = true
      else
        failed = true
      end
      table.insert(status == "dropped" and dropped or problems, line)
    end
    steps[#steps + 1] = { agent = step.agent, status = status }
  end
  local name = card.steps[1].msg.workflow.name
  local shown = summary or result
  local outcome = failed and "failed" or cancelled and "cancelled" or (not last and tolerated) and "failed" or nil
  local text
  if outcome then
    local parts = { string.format(outcome == "failed" and "The workflow %s failed." or "The workflow %s was cancelled.", name) }
    problems = #problems > 0 and problems or dropped
    parts[#parts + 1] = #problems > 0 and table.concat(problems, "\n") or nil
    shown = shown or last
    if shown then
      vim.list_extend(parts, { string.format("The last answer, from %s:", shown.name), shown.output })
    end
    text = table.concat(parts, "\n\n")
  else
    -- A workflow whose steps with a result were all skipped still has the answer that made it so.
    shown = shown or last
    text = shown and shown.output or string.format("The workflow %s ended without an answer.", name)
  end
  return {
    from = name == "user" and "workflow" or name,
    text = text,
    outcome = outcome,
    summary_of = card.id,
    result_step = shown and shown.result.step_id or nil,
    steps = steps,
    files = run_files(card),
  }
end

---Post the result of a run, or update its existing result in place after a retry (keeping one `#r` id and any pins per run).
---@param card huddle.RunCard
function Group:_publish_run(card)
  local known = card.answer and card.answer.summary_of and card.answer or nil
  -- After a restart less is known about the steps, so a summary is only made again if the run has gone on.
  if card.steps[1].msg.recalled or (known and not self._run_again[card.id]) then
    return
  end
  local new = summarize(card)
  new.reply_to = card.steps[1].msg.uid
  local msg = known and not known.result.recalled and known.result or nil
  self._run_again[card.id] = nil
  local run = vim.iter(self:workflow_runs()):find(function(run)
    return run.id == card.id
  end)
  if run and run.ran > 0 then
    new.took, new.usage = util.format_secs(run.secs), run.usage
  end
  if msg then
    for _, key in ipairs({ "text", "outcome", "steps", "files", "result_step", "took", "usage", "reply_to" }) do
      msg[key] = new[key]
    end
    msg.time = os.time()
    self:_record_edit(msg)
  else
    self._last_id = self._last_id + 1
    new.id = self._last_id
    msg = new
    self:_record(msg)
  end
  self:_show_message(msg)
  local item = self._items[#self._items]
  self._over_seq = self._over_seq + 1
  item.task.seq = self._over_seq
  for i, other in ipairs(self._items) do
    if other ~= item and other.task and other.task.result == msg then
      -- It stays where it was.
      item.task.id = other.task.id
      self._items[i] = item
      table.remove(self._items)
      break
    end
  end
  self._pending_turn_end = { speaker = msg.from, outcome = msg.outcome or "done" }
end

---Post the results of the workflow runs that cannot go on by themselves, and stop the agents of those that are finished.
function Group:_check_runs()
  if self._closed or vim.v.exiting ~= vim.NIL or next(self._runs) == nil then
    return
  end
  self:_rebuild()
  local unfinished = {}
  for _, item in ipairs(self._items) do
    local task = item.task
    local mark = task and task.msg and task.msg.workflow
    if mark and not task.retried and not (task.state == "over" and (lets_pass(task) or mark.tolerated_by ~= nil)) then
      unfinished[mark.id] = true
    end
  end
  local ids = vim.tbl_keys(self._runs)
  table.sort(ids)
  for _, id in ipairs(ids) do
    local card = self.cards[id]
    if card and not card.open then
      self:_publish_run(card)
    end
    if not unfinished[id] then
      self._runs[id] = nil
      for key, bot in pairs(self._workflow_bots) do
        if bot.run_id == id and not self._running[key] and self.members[key] then
          self.members[key]:stop()
        end
      end
    end
  end
end

---@class huddle.WorkflowRun
---@field id string
---@field name string
---@field time integer when it was started
---@field secs integer from the start to the last answer
---@field usage? huddle.Usage
---@field ran integer number of steps with an answer
---@field result? integer id of its summary
---@field steps { agent: string, usage?: huddle.Usage, took?: string, files: integer, verdict?: string, answered?: boolean, answer?: integer, outcome?: string }[] `answer` only for runs of earlier versions

---The runs of workflows in this channel, also those of earlier sessions. Turns that gave no answer are not in the sums.
---@return huddle.WorkflowRun[] oldest first
function Group:workflow_runs()
  local runs, by_id, by_uid = {}, {}, {}
  for _, msg in ipairs(self.messages) do
    local mark = msg.workflow
    if mark then
      local run = by_id[mark.id]
      if not run then
        run = { id = mark.id, name = mark.name, time = msg.time or 0, secs = 0, ran = 0, steps = {} }
        by_id[mark.id], runs[#runs + 1] = run, run
      end
      local step = { agent = (msg.to or {})[1] or "?", files = 0 }
      run.steps[#run.steps + 1] = step
      if msg.uid then
        by_uid[msg.uid] = { run, step }
      end
    elseif msg.summary_of then
      if by_id[msg.summary_of] and not msg.recalled then
        by_id[msg.summary_of].result = msg.id
      end
    elseif is_answer(msg) then
      local found = by_uid[msg.reply_to]
      for _, uid in ipairs(type(msg.also_reply_to) == "table" and msg.also_reply_to or {}) do
        found = found or by_uid[uid]
      end
      if found then
        local run, step = found[1], found[2]
        local usage = util.to_usage(msg.usage)
        run.ran = run.ran + (step.answered and 0 or 1)
        run.secs = math.max(run.secs, (msg.time or run.time) - run.time)
        run.usage, step.usage = util.add_usage(run.usage, usage), util.add_usage(step.usage, usage)
        step.took, step.answered, step.answer, step.outcome = msg.took, true, msg.id, msg.outcome
        step.files = step.files + (type(msg.files) == "table" and #msg.files or 0)
        step.verdict = M.parse_verdict(msg.text)
      end
    elseif msg.forked then
      -- Those ran in the other channel.
      runs, by_id, by_uid = {}, {}, {}
    end
  end
  return runs
end

---@class huddle.DelegationRun
---@field goal string the command of the user
---@field lead string
---@field time integer when it was started
---@field secs integer from the start to the last answer
---@field usage? huddle.Usage
---@field rounds integer
---@field turns integer number of those that ended, also without an answer, and of the steps of workflows
---@field parts { name: string, round: integer, kind: string, turns: integer, answered?: boolean, resumes?: integer, usage?: huddle.Usage, answer?: integer, outcome?: string }[] one for each turn of the lead, task of an agent, and run of a workflow

---What the goals of `/delegate` in this channel took, with the turns that gave no answer.
---@return huddle.DelegationRun[] oldest first
function Group:delegations()
  local out, by_id, by_uid, by_run = {}, {}, {}, {}
  for _, msg in ipairs(self.messages) do
    local mark = msg.delegation
    if mark then
      local run = by_id[mark.id]
      if not run and mark.kind == "root" then
        run = { goal = msg.recalled and "(recalled)" or msg.command or msg.text, lead = mark.lead, time = msg.time or 0, secs = 0, rounds = 0, turns = 0, parts = {} }
        by_id[mark.id], out[#out + 1] = run, run
      end
      local flow = msg.workflow
      local part = run and flow and by_run[flow.id]
      if run and not part then
        part = { name = flow and "/" .. flow.name or (msg.to or {})[1] or "?", round = mark.round, kind = mark.kind, turns = 0 }
        run.parts[#run.parts + 1], run.rounds = part, math.max(run.rounds, mark.round)
        if flow then
          by_run[flow.id] = part
        end
      end
      if run and msg.uid then
        by_uid[msg.uid] = { run, part }
      end
    elseif msg.summary_of then
      -- Its usage is the sum of the steps, which are counted themselves.
      if by_run[msg.summary_of] and not msg.recalled then
        by_run[msg.summary_of].answer, by_run[msg.summary_of].outcome = msg.id, msg.outcome
      end
    elseif is_answer(msg) or msg.session then
      local found = by_uid[msg.session and msg.session.task or msg.reply_to]
      for _, uid in ipairs(type(msg.also_reply_to) == "table" and msg.also_reply_to or {}) do
        found = found or by_uid[uid]
      end
      if found then
        local run, part = found[1], found[2]
        part.resumes, part.answered = tonumber(msg.resumed), part.answered or not msg.session
        local usage = util.to_usage(msg.usage)
        run.turns, part.turns = run.turns + 1, part.turns + 1
        run.secs = math.max(run.secs, (msg.time or run.time) - run.time)
        run.usage, part.usage = util.add_usage(run.usage, usage), util.add_usage(part.usage, usage)
        if msg.id then
          part.answer, part.outcome = msg.id, msg.outcome
        end
      end
    elseif msg.forked then
      -- Those ran in the other channel.
      out, by_id, by_uid, by_run = {}, {}, {}, {}
    end
  end
  return out
end

---Whether a queued task can go into the running turn of its topic instead of waiting for the end.
---@param task huddle.GroupTask
---@return boolean, string? reason why not
function Group:can_send_now(task)
  local name, key = task.name, bot_key(task)
  local old = self._running[key]
  if task.state ~= "queued" then
    return false, name .. " has this message already"
  elseif task.bot or (old and old.bot) then
    return false, "a workflow step needs a turn of its own"
  elseif task.msg.delegation then
    -- Added to a turn, it would not get what its prompt says about the `/delegate`.
    return false, "a task of /delegate needs a turn of its own"
  elseif is_held(task) then
    return false, "the message is being edited"
  elseif task.paused then
    return false, "this message is paused; /retry continues it"
  elseif #open_deps(task) > 0 or #cancelled_deps(task) > 0 then
    return false, string.format("%s waits for %s", name, task_names(vim.list_extend(open_deps(task), cancelled_deps(task))))
  elseif not old then
    return false, name .. " has no running turn"
  elseif M.raw_command(task.msg, name) or M.raw_command(old.msg, name) then
    return false, "a command for " .. name .. " needs a turn of its own, so this message stays queued"
  end
  local driver = old.member.driver
  -- Not all drivers have this: agy does not, so its topics finish one message before the next.
  if not driver or not driver.joins_channel_turn or (old.sent and not driver:joins_channel_turn()) then
    return false, name .. " takes no messages while it is working, so this one stays queued"
  elseif old.on_over or task.on_over then
    -- A command waits for it, and wants only the answer to its own message.
    return false, name .. " is writing a handoff, so this message stays queued"
  elseif old.recalled or self._stale[key] or old.member.state == "cancelling" then
    return false, "the turn of " .. name .. " is ending or has a recalled message, so this one stays queued"
  end
  return true
end

---@return huddle.GroupTask[] queued tasks that can go into a running turn
function Group:sendable_tasks()
  return vim.tbl_filter(function(task)
    return (self:can_send_now(task))
  end, self._tasks)
end

---Do not let a queued task wait for the running turn of its topic: add it to that turn. If the CLI is still starting,
---this happens once the turn has begun.
---@param task huddle.GroupTask
---@return boolean, string?
function Group:send_now(task)
  local ok, err = self:can_send_now(task)
  if not ok then
    return false, err
  end
  if self._running[bot_key(task)].sent then
    ok, err = self:_join(task)
    if not ok then
      return false, "not sent, so it stays queued: " .. tostring(err)
    end
  else
    task.can_join = true
  end
  self:_emit("prompt")
  return true
end

---Give a queued task to its agent in the turn that is running; see can_send_now(). It takes over from the task of that turn, so the
---output is shown below the new message, and what waited for the earlier task waits for this one.
---@param task huddle.GroupTask
---@return boolean joined, string? err
function Group:_join(task)
  local key = bot_key(task)
  local old = self._running[key]
  local member = old.member
  local shown, omitted, pinned = self:_new_messages(task)
  local parts = { JOIN_HINT, self:_omitted_hint(omitted) }
  local known = self._got[key] or {}
  if #pinned > 0 and not vim.iter(self:pins()):all(function(msg)
    return known[msg]
  end) then
    parts[#parts + 1] = PIN_HINT
    vim.list_extend(parts, pinned)
  end
  vim.list_extend(parts, shown)
  if task.part then
    parts[#parts + 1] = PART_HINT .. task.part
  end
  local count = #self.messages
  local ok, err, block = member:steer(table.concat(parts, "\n\n"), { shown = task.msg.text })
  if not ok then
    return false, err
  end

  local got, new = self._got[key] or {}, {}
  for _, msg in ipairs(task.given) do
    if not got[msg] then
      got[msg], new[#new + 1] = true, msg
    end
  end
  task.steers = vim.list_extend(old.steers or {}, { { block = block, read = self._read[key], given = new } })
  self._got[key], self._read[key] = got, count

  task.live_id = old.live_id
  task.can_join = nil
  task.joined = vim.list_extend(vim.list_slice(old.joined or {}), { old.msg })
  task.state, task.member, task.sent, task.turn_outcome = "running", member, true, old.turn_outcome
  task.first, task.first_id, task.started_ns = old.first, block.id, old.started_ns
  task.edits, task.turn_ns, task.heard_ns = old.edits, old.turn_ns, vim.uv.hrtime()
  self._running[key] = task
  self:_finish(old, "done", "Continues below, with your next message")
  old.resumed_by = task
  for _, other in ipairs(self._tasks) do
    local deps = {}
    for _, dep in ipairs(other.deps) do
      dep = dep == old and task or dep
      if not vim.tbl_contains(deps, dep) then
        deps[#deps + 1] = dep
      end
    end
    other.deps = deps
  end
  return true
end

---Let the first session of a workflow agent be a copy of that of another agent of the run, so that it does not have to
---read the same again. Without a session that can be copied, it starts with a new one.
---@param task huddle.GroupTask
function Group:_branch(task)
  local key, mark = bot_key(task), mark_of(task)
  local bot = self._workflow_bots[key]
  if not bot or not mark or not mark.fork or self._forks[key] or (self._read[key] or 0) > 0 then
    return
  end
  local source = workflow_bot_key(mark.id, mark.fork)
  local source_bot, member = self._workflow_bots[source], self.members[source]
  local id = member and member.session_id or self._session_ids[source]
  local done = vim.iter(task.deps):any(function(dep)
    return bot_key(dep) == source and dep.outcome == "done" and dep.result ~= nil and not dep.result.recalled
  end)
  local same_role = source_bot and source_bot.provider == bot.provider and (source_bot.options or {}).role == (bot.options or {}).role
  if not id or not done or not same_role or self._running[source] or self._stale[source] or (self._read[source] or 0) == 0 then
    return
  end
  local source_resolved = self:_resolve_member(source, source_bot.provider)
  local resolved = self:_resolve_member(key, task.provider)
  -- Another model or effort could not use what the CLI has cached, and would pay for all that the source has read.
  local same_cfg = source_resolved
    and resolved
    and source_resolved.provider_cfg.model == resolved.provider_cfg.model
    and source_resolved.provider_cfg.effort == resolved.provider_cfg.effort
  local driver = same_cfg and drivers.get(resolved.adapter)
  if not driver or not driver.can_fork or not driver.can_fork(resolved.provider_cfg) then
    return
  end
  -- Some CLIs know only the second in which a turn has started, so the time is one after the last turn.
  self._forks[key] = { id = id, at = os.time() + 1, branch = mark.fork }
  self._session_ids[key], self._read[key] = id, self._read[source]
  -- If one of these is recalled, the copy has to go too.
  local got = vim.tbl_extend("force", {}, self._got[source] or {})
  for _, msg in ipairs(self.messages) do
    if self:_is_answer_of(msg, source) then
      got[msg] = true
    end
  end
  self._got[key] = got
end

---@param key string thread or internal workflow bot key
---@return string? name workflow agent whose session this one goes on from
function Group:_branch_of(key)
  return (self._read[key] or 0) > 0 and (self._forks[key] or {}).branch or nil
end

---@param task huddle.GroupTask
function Group:_start(task)
  local key = bot_key(task)
  self:_branch(task)
  local member = self.members[key]
  if not member or member.state == "stopped" or member.state == "error" then
    local err
    member, err = self:_new_member(key, task.provider)
    if not member then
      local has, text = self:_call_step(task, "output")
      if has and text then
        self:_answer_for(task, text)
      else
        self:_finish(task, "failed", "Failed: " .. one_line(err or "cannot start provider", 300))
      end
      return
    end
  end
  if not task.bot then
    self._live_seq = self._live_seq + 1
    task.live_id = "#t" .. self._live_seq
  end
  self._running[key] = task
  task.state, task.member, task.sent, task.turn_outcome = "running", member, false, nil
  task.first, task.first_id = #member.blocks + 1, nil
  task.turn_ns = vim.uv.hrtime()
  task.started_ns = task.started_ns or task.turn_ns
  task.heard_ns, task.silent = task.turn_ns, nil
  task.can_join, task.steers = nil, nil
  self:_watch_silence()
  if member:is_started() then
    self:_send(key)
  else
    member:start(member.resume_id, member.fork_at)
  end
end

---Tell the user once if the CLI of a running task sends nothing for a long time. It may be busy with a long command, or
---hang, and then everything that waits for it would wait forever.
function Group:_watch_silence()
  local limit = tonumber(config.options.silence_notice_ms) or 0
  if self._silence_timer or limit <= 0 then
    return
  end
  local every = math.max(20, math.min(30000, math.floor(limit / 4)))
  self._silence_timer = assert(vim.uv.new_timer())
  self._silence_timer:start(every, every, vim.schedule_wrap(function()
    if self._closed or next(self._running) == nil then
      self:_stop_watching()
      return
    end
    for _, task in pairs(self._running) do
      if not task.silent and not task.member.pending_permissions[1] and vim.uv.hrtime() - task.heard_ns >= limit * 1e6 then
        task.silent = true
        local text = string.format("%s has sent nothing for %s (%s). If it hangs, /cancel @%s and then /retry @%s", task.name, elapsed(task.heard_ns), progress(task), task.name, task.name)
        self:add_notice("warn", text)
        util.notify(text, vim.log.levels.WARN)
      end
    end
  end))
end

function Group:_stop_watching()
  if self._silence_timer then
    self._silence_timer:stop()
    self._silence_timer:close()
    self._silence_timer = nil
  end
end

---Stop the processes of topics that were not used for the longest time, and workflow bots that have no remaining task.
function Group:_stop_idle()
  local idle = {}
  for key, member in pairs(self.members) do
    local wanted = self._running[key] ~= nil
    for _, task in ipairs(self._tasks) do
      wanted = wanted or bot_key(task) == key
    end
    if not wanted and member.state == "idle" then
      if self._workflow_bots[key] then
        member:stop()
      elseif member.session_id and not member.options_changed then
        -- Options changed by the user would be lost.
        idle[#idle + 1] = key
      end
    end
  end
  table.sort(idle, function(a, b)
    return (self._used[a] or 0) > (self._used[b] or 0)
  end)
  for i = M.MAX_IDLE + 1, #idle do
    self.members[idle[i]]:stop()
  end
end

---@param key string
function Group:_send(key)
  local task = self._running[key]
  if not task or task.sent then
    self:_emit("state")
    return
  end
  local prompt = self:_build_prompt(task)
  task.sent = true
  -- A resumed session has loaded its history by now.
  task.first = #task.member.blocks + 1
  local count = #self.messages
  local ok, err = task.member:send_prompt(prompt, nil, { shown = task.msg.text })
  local first = task.member.blocks[task.first]
  task.first_id = first and first.id
  if ok then
    if not M.raw_command(task.msg, task.name) then
      self._read[key] = count
    end
    if self._forks[key] then
      self._forks[key].told = true
    end
    local mark = delegation_of(task)
    if mark and not task.bot and (mark.kind == "root" or mark.kind == "collect") then
      self._ruled[key] = mark.id
    end
    self._got[key] = self._got[key] or {}
    for _, msg in ipairs(task.given) do
      self._got[key][msg] = true
    end
    -- Messages that the user wanted in this turn while the CLI was starting.
    self:_pump()
  else
    task.member:add_notice("error", "Message not sent: " .. tostring(err))
  end
end

---The text an agent wrote after its last step, or nil if it ended with a tool call. If messages were added to the turn,
---also what it wrote right before it got each of them: that was its answer up to there.
---@param task huddle.GroupTask
---@return string?
local function final_output(task)
  local parts = {}
  local open, found = true, false -- in the part of the turn between two messages
  for i = #task.member.blocks, task.first, -1 do
    local blk = task.member.blocks[i]
    if blk.parent_id then
      goto continue
    elseif blk.kind == "user" and blk.steer then
      if blk.steer == "applied" then
        open, found = true, false
      end
    elseif not open then
      goto continue
    elseif blk.kind == "assistant" then
      local text = vim.trim(blk.text or "")
      if text ~= "" then
        table.insert(parts, 1, text)
        found = true
      end
    elseif blk.kind == "tool_call" or blk.kind == "permission" then
      -- Text before it is progress, not the result.
      open = false
    elseif found and blk.kind ~= "notice" and blk.kind ~= "changes" then
      open = false
    end
    ::continue::
  end
  return #parts > 0 and table.concat(parts, "\n\n") or nil
end

---Whether the CLI ended before the agent did anything, because it could not resume the session. `claude` takes
---the prompt before it finds out.
---@param task huddle.GroupTask
---@return boolean
local function resume_failed(task)
  local member = task.member
  local down = member.state == "stopped" or member.state == "error"
  if not down or not member.resume_id or task.turn_outcome == "cancelled" or task.turn_outcome == "stopped" then
    return false
  end
  for i = task.sent and task.first or #member.blocks + 1, #member.blocks do
    local kind = member.blocks[i].kind
    if kind ~= "user" and kind ~= "notice" then
      return false
    end
  end
  return true
end

---@param task huddle.GroupTask
---@return huddle.ChangedFile[]?
local function changed_files(task)
  local files, index = {}, {}
  for i = task.first, #task.member.blocks do
    for _, file in ipairs(task.member.blocks[i].kind == "changes" and task.member.blocks[i].files or {}) do
      index[file.path] = index[file.path] or #files + 1
      files[index[file.path]] = file
    end
  end
  return #files > 0 and files or nil
end

---Once a member is done with its turn, post the output and start what was waiting for it.
---@param key string
---@param member huddle.Session
function Group:_settle(key, member)
  local task = self._running[key]
  if self._closed or not task or task.member ~= member or member:is_busy() then
    return
  end
  local down = member.state == "stopped" or member.state == "error"
  if not task.sent and not down then
    return
  end
  local name = task.name
  self._running[key] = nil
  self._used[key] = vim.uv.hrtime()
  for _, steer in ipairs(task.steers or {}) do
    if steer.block.steer == "dropped" then
      -- The turn ended before the agent got it, so the next prompt has it again.
      self._read[key] = math.min(self._read[key], steer.read)
      for _, msg in ipairs(steer.given) do
        self._got[key][msg] = nil
      end
    end
  end

  if resume_failed(task) then
    -- The CLI may have deleted the session. The messages of the topic are still here.
    self:_forget_session(key)
    self:_start(task)
    if task.member ~= member then
      task.member:add_notice("warn", string.format("The earlier session could not be %s. This is a new one, which gets the messages of the topic.", member.fork_at and "copied" or "resumed"))
    end
    self:_emit("state")
    return
  end

  local failure = nil
  for i = #member.blocks, task.first, -1 do
    if member.blocks[i].kind == "notice" and member.blocks[i].level == "error" then
      failure = one_line(member.blocks[i].text, 300)
      break
    end
  end
  local outcome = task.turn_outcome or (failure and "failed") or "stopped"
  local output = final_output(task)
  local stale = self._stale[key]
  if outcome == "done" and not (stale or down or task.recalled or task.corrected) then
    local has, text = self:_call_step(task, "output", output)
    if has and not text then
      self._running[key], task.corrected = task, true
      task.turn_outcome, task.first = nil, #member.blocks + 1
      if member:send_prompt(CORRECT_HINT, nil, { shown = CORRECT_HINT }) then
        self:_emit("state")
        return
      end
      self._running[key] = nil
    end
  end
  local mark, plan, stopped = delegation_of(task), nil, nil
  local command = mark and mark.condition and "/goal" or "/delegate"
  if mark and (mark.kind == "root" or mark.kind == "collect") and outcome == "done" and not task.recalled then
    plan, stopped = self:_read_plan(mark, output, stale)
    if plan.err and not (down or task.corrected) then
      self._running[key], task.corrected = task, true
      task.turn_outcome, task.first = nil, #member.blocks + 1
      local correct = delegate.correct_prompt(plan.err, mark.required, self:_worker_providers(mark.lead))
      if member:send_prompt(correct, nil, { shown = correct }) then
        self:_emit("state")
        return
      end
      self._running[key] = nil
    end
    if mark.required and plan.err then
      stopped = plan.err
    end
    if plan.blocked then
      output = vim.trim(plan.body .. "\n\nBlocked: " .. plan.blocked)
    elseif plan.tasks then
      output = plan.body ~= "" and plan.body or string.format("Handed out %d task%s.", #plan.tasks, #plan.tasks == 1 and "" or "s")
    elseif stopped then
      output = vim.trim(string.format("%s\n\n%s: %s.", plan.body, plan.found and "Not handed out" or "The goal is not confirmed", stopped))
    end
    stopped = stopped or plan.err
  end
  if stale then
    self:_reset_session(key)
  end
  if task.usage then
    task.usage = util.add_usage(task.usage, { input = 0, cached = 0, output = 0, cost = task.usage.cost and 0, secs = math.floor((vim.uv.hrtime() - task.started_ns) / 1e9 + 0.5) })
    self:_add_spent(key, task.usage)
  end
  if task.recalled then
    -- "dropped", since what waits for it is not wanted either.
    task.files = changed_files(task)
    self:_finish(task, "dropped", "Recalled")
    self:_pump()
    self:_stop_idle()
    self:_emit("state")
    return
  end
  local data
  if outcome == "done" or outcome == "failed" then
    local has, text, made = self:_call_step(task, "output", outcome == "done" and output or nil)
    if has and text then
      output, data, outcome = text, made, "done"
    end
  end
  task.output, task.files = output, changed_files(task)
  task.took, task.ended_at = short_elapsed(task.started_ns), os.time()
  local detail
  if outcome == "failed" then
    detail = "Failed: " .. (failure or "unknown error")
  else
    detail = outcome:sub(1, 1):upper() .. outcome:sub(2)
    detail = detail .. (outcome == "done" and " in " or " after ") .. elapsed(task.started_ns)
  end
  if task.files then
    detail = string.format("%s · %d file%s edited", detail, #task.files, #task.files == 1 and "" or "s")
  end
  if outcome == "done" and not output then
    detail = detail .. " · no output"
  end
  self:_finish(task, outcome, detail)
  if output then
    task.result = {
      from = name,
      thread = task.thread,
      text = output,
      outcome = outcome ~= "done" and outcome or nil,
      provider = task.provider,
      session_id = task.sent and member.session_id or nil,
      reply_to = task.msg.uid,
      data = data,
      also_reply_to = task.joined and vim.tbl_map(function(msg)
        return msg.uid
      end, task.joined) or nil,
      stale = stale,
      took = task.took,
      resumed = task.resumed,
      usage = task.usage,
      context = task.sent and context_of(member) or nil,
      files = task.files and vim.tbl_map(function(file)
        return { path = file.path, file = file.file, added = file.added, removed = file.removed, note = file.note }
      end, task.files) or nil,
    }
    self:_number_answer(task, task.result)
    if not stale and task.sent then
      task.result.refs, task.result.read_msgs = self:_read_by(key)
      self._got[key] = self._got[key] or {}
      self._got[key][task.result] = true
    end
    self:_record(task.result)
  elseif task.sent and not stale then
    self:_record_session(key, member.session_id, task.usage, task)
  end
  if plan and (plan.tasks or plan.check) then
    self:_hand_out(task, mark, plan)
  elseif plan and plan.blocked then
    self:add_notice("warn", string.format("%s cannot reach the goal without you: %s. Start again with %s when that is solved", name, (plan.blocked:gsub("%.$", "")), command))
  elseif stopped and not plan.found then
    self:add_notice("warn", string.format("The goal of %s is not confirmed: %s. Write to it with /reply, or start again with %s", name, stopped, command))
  elseif stopped then
    self:add_notice("warn", string.format("%s has handed out no more tasks: %s. Write to it with /reply, or start again with %s", name, stopped, command))
  end
  if not task.sent and outcome ~= "cancelled" then
    -- The CLI does not start; do not try again for each queued task.
    self:_drop_queued("dropped", "Not run: " .. name .. " did not start", key, task)
  end
  self:_pump()
  self:_stop_idle()
  if not task.bot then
    if outcome ~= "stopped" then
      -- Dependent tasks dropped by _pump() must not overwrite the primary task's notification.
      self._pending_turn_end = nil
    end
    self.last_speaker, self.last_outcome = name, outcome
    self:_emit(outcome == "stopped" and "state" or "turn_end")
  else
    self:_emit("state")
  end
end

---@param files { path: string }[]
---@return string
local function file_list(files)
  local paths = {}
  for i = 1, math.min(#files, 30) do
    paths[i] = (files[i].path:gsub('["\n]', "?"))
  end
  return table.concat(paths, ", ") .. (#files > 30 and string.format(" and %d more", #files - 30) or "")
end

---@param msg huddle.GroupMessage
---@param name string reader
---@param mark? "needs_reply"|"referenced"
---@param text? string instead of the text of the message
---@param is_self? boolean override whether `msg.from` is the reader itself
---@return string
local function format_message(msg, name, mark, text, is_self)
  local same = is_self
  if same == nil then
    same = msg.from == name
  end
  local attrs = string.format('from="%s"', same and (name .. " (you)") or msg.from)
  if msg.by then
    attrs = string.format('from="%s" on_behalf_of="user"', msg.by == name and name .. " (you)" or msg.by)
  end
  if msg.id then
    attrs = attrs .. string.format(' id="#r%d"', msg.id)
  elseif msg.step_id then
    attrs = attrs .. string.format(' step_id="%s"', msg.step_id)
  end
  if msg.steps then
    attrs = attrs .. string.format(' workflow_steps="%s"', table.concat(vim.tbl_map(function(step)
      return step.agent .. ": " .. step.status
    end, msg.steps), ", "))
  end
  if msg.to and #msg.to > 0 then
    attrs = attrs .. string.format(' to="%s"', table.concat(msg.to, ", "))
  end
  if msg.time then
    attrs = attrs .. string.format(' time="%s"', os.date("%Y-%m-%d %H:%M", msg.time))
  end
  if msg.edited then
    attrs = attrs .. ' edited="true"'
  end
  if msg.outcome then
    attrs = attrs .. string.format(' incomplete="%s"', msg.outcome)
  end
  if msg.from ~= "user" and type(msg.files) == "table" and #msg.files > 0 then
    attrs = attrs .. string.format(' edited_files="%s"', file_list(msg.files))
  end
  if mark then
    attrs = attrs .. string.format(' %s="true"', mark)
  end
  return string.format("<message %s>\n%s\n</message>", attrs, ((text or msg.text):gsub("</message>", "<\\/message>")))
end

---@param task huddle.GroupTask
---@return string text for the end of a line; "" if no file is known
local function edited_by(task)
  local files = task.state == "running" and vim.tbl_values(task.edits or {}) or {}
  table.sort(files)
  local more = #files > 10 and string.format(" and %d more", #files - 10) or ""
  return #files > 0 and string.format(" [has edited: %s%s]", table.concat(files, ", ", 1, math.min(#files, 10)), more) or ""
end

---What the other agents are doing, for an agent that is about to start.
---@param task huddle.GroupTask
---@return string?
function Group:_describe_others(task)
  local lines = {}
  for _, other in ipairs(self._tasks) do
    if other ~= task and bot_key(other) ~= bot_key(task) then
      local doing = "in progress"
      if waits_for(other, task) then
        doing = "waiting for you to finish"
      elseif is_stuck(other) then
        doing = is_held(other) and "on hold while the user edits it" or "blocked until the user continues it or what it waits for"
      elseif other.state == "queued" then
        local deps = open_deps(other)
        doing = #deps > 0 and ("waiting for " .. task_names(deps)) or "queued"
      end
      lines[#lines + 1] = string.format("- %s (%s): %s%s", other.name, doing, one_line(task_text(other), 300), edited_by(other))
      table.insert(task.given, other.msg)
    end
  end
  for _, group in ipairs(self._other_channels and self._other_channels() or {}) do
    for _, other in ipairs(group._tasks) do
      if other.state == "running" then
        lines[#lines + 1] = string.format("- %s of the channel %s (in progress): %s%s", other.name, group.channel, one_line(task_text(other), 300), edited_by(other))
      end
    end
  end
  if #lines == 0 then
    return nil
  end
  return "Other tasks right now. Do not redo them, and avoid editing the same files:\n" .. table.concat(lines, "\n")
end

---An answer for the next step of a workflow. If it is long, the middle is left out: the result is at the start, and what
---is open at the end.
---@param answer huddle.GroupMessage
---@param path string
---@return string
local function handoff_text(answer, path)
  local text = answer.text
  if #text <= M.MAX_HANDOFF_BYTES then
    return text
  end
  local half = math.floor(M.MAX_HANDOFF_BYTES / 2)
  local first, last = half, #text - half + 1
  first = first + vim.str_utf_end(text, first)
  last = last + vim.str_utf_start(text, last)
  if last <= first + 1 then
    return text
  end
  return string.format("%s\n\n[%d bytes are left out here. The whole answer has the %s in %s; read it only if you need it.]\n\n%s", text:sub(1, first), last - first - 1, answer.step_id and "step_id " .. answer.step_id or "id " .. answer.id, path, text:sub(last))
end

---The messages that the prompt of a task has. Sets `given` of the task.
---@param task huddle.GroupTask
---@return string[] shown, integer omitted number of older messages left out for length, string[] pinned those that the user pinned, unless they are in `shown`
function Group:_new_messages(task)
  local name, key = task.name, bot_key(task)
  local read, since = self._read[key] or 0, self:_context_start(key)
  local required, later = { [task.msg] = "needs_reply" }, {}
  for _, msg in ipairs(task.joined or {}) do
    required[msg] = "needs_reply"
  end
  local handoff, latest_of = {}, {}
  for _, dep in ipairs(task.msg.workflow and task.deps or {}) do
    latest_of[dep.name] = dep.result and dep or latest_of[dep.name]
  end
  local has_input = self:_call_step(task, "input")
  for _, dep in ipairs(has_input and {} or self:_awaited(task)) do
    -- What this session wrote itself is already in its context. In a workflow, the last answer of an agent is enough.
    if dep.result and not dep.result.status_reply and (bot_key(dep) ~= key or read == 0) and dep.name ~= self:_branch_of(key) and (latest_of[dep.name] or dep) == dep then
      required[dep.result] = "referenced"
      handoff[dep.result] = task.msg.workflow ~= nil or task.msg.delegation ~= nil
    end
  end
  for _, msg in ipairs(self:_delegation_context(task, read)) do
    if not required[msg] then
      required[msg], handoff[msg] = "referenced", msg.from ~= "user"
    end
  end
  local resumes = self:_resumed_answer(task)
  for _, msg in ipairs(task.refs or {}) do
    -- A session that goes on for the lead has these already, but a long answer of another agent perhaps only in part.
    local known = resumes and (self._got[key] or {})[msg] and (self:_is_answer_of(msg, key) or #msg.text <= M.MAX_HANDOFF_BYTES)
    if not known then
      required[msg], handoff[msg] = "referenced", nil
    end
  end
  for _, other in ipairs(self._tasks) do
    if other ~= task and bot_key(other) == key then
      later[other.msg] = true
    end
  end
  local shown, size, omitted, pinned = {}, 0, 0, {}
  task.given, task.left_out = {}, {}
  for i = #self.messages, 1, -1 do
    local msg = self.messages[i]
    local unread = i > read and not later[msg]
    if unread and msg.from == "user" then
      local is_note = #(msg.to or {}) == 0
      local is_own = i > since and self:_is_for(msg, key)
      unread = not M.is_control(msg) and not M.raw_command(msg, name) and (is_note or is_own)
    elseif unread then
      -- Its own answers are needed only by a session that starts from nothing.
      unread = self:_is_answer_of(msg, key) and read == 0 and i > since
    end
    local is_self = self:_is_answer_of(msg, key)
    if msg.pinned and not required[msg] and not msg.recalled then
      table.insert(pinned, 1, format_message(msg, name, nil, nil, is_self))
      table.insert(task.given, msg)
    elseif (required[msg] or unread) and not msg.recalled then
      local body = handoff[msg] and handoff_text(msg, self:path()) or nil
      if msg.workflow and not task.bot then
        -- The lead of a `/delegate` has asked for this, and not written the prompt of the first step.
        body = M.public_text(msg)
      end
      local text = format_message(msg, name, required[msg], body, is_self)
      if required[msg] or (omitted == 0 and size + #text <= M.MAX_UNREAD_BYTES) then
        size = size + #text
        table.insert(shown, 1, text)
        table.insert(task.given, msg)
      else
        omitted = omitted + 1
        table.insert(task.left_out, 1, msg)
      end
    end
  end

  return shown, omitted, pinned
end

---@param omitted integer
---@return string?
function Group:_omitted_hint(omitted)
  return omitted > 0
      and string.format(
        "(%d older messages are left out for length. The full chat is in %s, one JSON object per line; read it if you need them.)",
        omitted,
        self:path()
      )
    or nil
end

---@param task huddle.GroupTask
---@param instead? string[] messages to use instead of those that the task has now
---@return string
function Group:_build_prompt(task, instead)
  local name, key = task.name, bot_key(task)
  local raw = M.raw_command(task.msg, name)
  if raw then
    -- What the agent has not read yet comes with its next message.
    local parts = { raw }
    task.given, task.left_out = { task.msg }, {}
    for _, msg in ipairs(task.refs or {}) do
      if not msg.recalled then
        parts[#parts + 1] = format_message(msg, name, "referenced")
        table.insert(task.given, msg)
      end
    end
    return table.concat(parts, "\n\n")
  end
  local shown, omitted, pinned = self:_new_messages(task)
  shown = instead or shown
  local parts = {}
  if (self._read[key] or 0) == 0 then
    parts[1] = INTRO:format(name, self.channel, table.concat(config.provider_names(), ", "), task.provider, self:path())
  end
  for i = #parts == 0 and self._read[key] + 1 or math.huge, #self.messages do
    if self.messages[i].renamed then
      parts[1] = string.format("This channel is called %s now, and its messages are in %s.", self.channel, self:path())
    elseif self.messages[i].forked then
      parts[1] = FORK_HINT:format(self.channel, self.messages[i].forked.from, self:path())
    end
  end
  if self:_branch_of(key) and not self._forks[key].told then
    parts[#parts + 1] = BRANCH_HINT:format(name, self:_branch_of(key))
  end
  parts[#parts + 1] = roles.prompt(((self:_bot(key) or {}).options or {}).role)
  local mark = delegation_of(task)
  task.resumed = self:_resumed_answer(task)
  if mark and mark.kind == "check" then
    parts[#parts + 1] = delegate.check_prompt(mark.lead)
  elseif mark and mark.kind == "work" then
    parts[#parts + 1] = task.bot and delegate.step_prompt(mark.lead) or delegate.worker_prompt(mark.lead, task.resumed)
  elseif mark then
    parts[#parts + 1] = delegate.lead_prompt(self:_delegates(mark.lead), not mark.condition and delegate.limit("max_rounds") - mark.round or nil, {
      required = mark.required,
      workers = self:_worker_providers(mark.lead),
      workflows = self:_delegate_workflows(),
      has_condition = mark.condition ~= nil,
      again = mark.kind == "collect" and self:_knows_rules(task),
    })
  end
  if #pinned > 0 then
    parts[#parts + 1] = PIN_HINT
    vim.list_extend(parts, pinned)
  end
  for msg in pairs(self._got[key] or {}) do
    if msg.pinned == false and not msg.recalled then
      parts[#parts + 1] = UNPIN_HINT
      break
    end
  end
  parts[#parts + 1] = "Your task, and the messages that belong to it:"
  parts[#parts + 1] = self:_omitted_hint(omitted)
  vim.list_extend(parts, shown)
  if task.part then
    parts[#parts + 1] = PART_HINT .. task.part
  end
  local has_input, input = self:_call_step(task, "input")
  if has_input and input and #open_deps(task) == 0 then
    parts[#parts + 1] = input
    -- It is made from these, so the session has read them if one is recalled.
    for _, msg in ipairs(self.messages) do
      if msg.data and self:_is_of_run(msg, mark_of(task)) then
        table.insert(task.given, msg)
      end
    end
  end
  local deps = has_input and {} or vim.tbl_filter(function(dep)
    return dep.outcome ~= "skipped"
  end, self:_awaited(task))
  if #deps > 0 then
    local text = { string.format("The work this task waited for is finished (%s).", task_names(deps)) }
    for _, dep in ipairs(deps) do
      -- Without this, the agent would look for an answer that is not there.
      if dep.result and dep.result.recalled then
        text[#text + 1] = string.format("The user has withdrawn the answer of %s, so do without it.", dep.name)
      elseif dep.state == "over" and (not dep.result or dep.result.status_reply) then
        text[#text + 1] = string.format(
          "%s ended without a final answer%s%s. Look at the files themselves for what it has done.",
          dep.name,
          mark and dep.detail and " (" .. dep.detail .. ")" or "",
          dep.files and " and has edited these files: " .. file_list(dep.files) or ""
        )
      end
    end
    parts[#parts + 1] = table.concat(text, " ")
  end
  parts[#parts + 1] = self:_describe_others(task)
  if task.retry then
    parts[#parts + 1] = RETRY_HINT:format(task.retry)
  end
  parts[#parts + 1] = 'Respond now to what the user asks of you in the message marked needs_reply="true".'
  return table.concat(parts, "\n\n")
end

---Post a message of the user. Every topic it mentions gets it as a task, and so does a new topic of every provider in
---an `/add`.
---@param text string
---@param thread? string go on with this one in the task of its agent, see thread_of()
---@return boolean, string?
function Group:send_prompt(text, thread)
  return self:_post(text, nil, nil, nil, thread)
end

---Post an expanded Bot command while displaying `command` as the user's message.
---@param text string expanded prompt with mention or `/add`
---@param command string original Bot slash command
---@return boolean, string?
function Group:send_command_prompt(text, command)
  return self:_post(text, nil, nil, nil, nil, nil, command)
end

---Give an agent a command of its CLI, such as `/compact`. It waits for its turn like any other message.
---@param thread string
---@param command string with the slash
---@return boolean, string?
function Group:send_command(thread, command)
  return self:_post("@" .. (self._threads[thread] or thread) .. " " .. command, nil, nil, true, thread)
end

---Address a running turn by its channel-local id or an unambiguous agent name.
---@param target string
---@param text string
---@return boolean, string?
function Group:reply_running(target, text)
  local name = target:match("^@(.+)$")
  local matches = name and self:_running_of(name) or vim.tbl_filter(function(task)
    return task.live_id == target
  end, self._tasks)
  if #matches == 0 then
    return false, "no running task for " .. target
  elseif #matches > 1 then
    local ids = vim.tbl_map(function(task) return task.live_id end, matches)
    return false, target .. " has several running tasks; use /reply with one of " .. table.concat(ids, ", ")
  end
  local task = matches[1]
  text = vim.trim(text)
  if text == "" then
    return false, "message is empty"
  end
  local prompt = "@" .. task.name .. (text:match("^[>`~]") and "\n" or " ") .. text
  return self:_post(prompt, nil, nil, nil, self:thread_of(task), true)
end

---Post a message that refers to an answer. It goes on with the session that wrote the answer, unless it mentions
---only others.
---@param id integer
---@param text string
---@return boolean, string?
function Group:reply(id, text)
  local answer = self:_answer(id)
  text = vim.trim(text)
  if not answer then
    return false, "there is no answer #r" .. id
  elseif answer.recalled then
    return false, string.format("the answer #r%d was recalled", id)
  elseif text == "" then
    return false, "message is empty"
  end
  local is_removed = not vim.tbl_contains(vim.list_slice(self.messages, (self._since[answer.from] or 0) + 1), answer)
  local head = {}
  if #M.parse_mentions(text, self:topic_names()) == 0 then
    if answer.summary_of then
      return false, string.format("#r%d is the result of the workflow %s; mention an agent of this channel", id, answer.from)
    elseif self:_answer_run_id(answer) then
      return false, answer.from .. " is an internal workflow agent; mention an agent of this channel"
    elseif not vim.tbl_contains(self:topic_names(), answer.from) then
      return false, answer.from .. " is not in this channel any more; mention another agent"
    elseif is_removed then
      return false, string.format("the %s that wrote #r%d was removed; mention an agent of this channel", answer.from, id)
    end
    head[1] = "@" .. answer.from
  end
  if not vim.tbl_contains(M.parse_refs(text), id) then
    head[#head + 1] = "#r" .. id
  end
  if text:match("^/") then
    -- An /add has to stay at the start of its line.
    text = text .. "\n" .. table.concat(head, " ")
  elseif #head > 0 then
    -- So does a quote or a code block, or the names in it would count.
    text = table.concat(head, " ") .. (text:match("^[>`~]") and "\n" or " ") .. text
  end
  local is_current = not is_removed and not answer.summary_of and not self:_answer_run_id(answer) and self._threads[answer.thread or answer.from] == answer.from
  return self:_post(text, nil, nil, nil, is_current and (answer.thread or answer.from) or nil, nil, nil, answer.from)
end

---Post a message that mentions one agent, and get told when its task is over.
---@param text string
---@param on_over fun(task: huddle.GroupTask)
---@param thread? string as in send_prompt()
---@return huddle.GroupTask?, string?
function Group:ask(text, on_over, thread)
  -- The caller has chosen the agent, such as the one whose answer is the last. This can be a lead.
  local asked = M.parse_mentions(text, self:topic_names())[1]
  local ok, err = self:_post(text, nil, nil, nil, thread, nil, nil, asked)
  if not ok then
    return nil, err
  end
  for i = #self.messages, 1, -1 do
    local task = self.messages[i].from == "user" and self:_tasks_of(self.messages[i])[1]
    if task then
      if task.state == "over" then
        return nil, task.detail
      end
      task.on_over, task.command = on_over, "/handoff"
      self:_save_tasks()
      return task
    end
  end
  return nil, "no agent got the message"
end

---The tasks that a message started, in the order they are shown, without those that were retried.
---@param msg huddle.GroupMessage
---@return huddle.GroupTask[]
function Group:_tasks_of(msg)
  local out = {}
  for _, item in ipairs(self._items) do
    if item.task and item.task.msg == msg and not item.task.retried then
      out[#out + 1] = item.task
    end
  end
  return out
end

---Whether a message has a task that is queued, waiting, or blocked.
---@param msg huddle.GroupMessage
---@return boolean
function Group:is_editable(msg)
  return vim.iter(self._tasks):any(function(task)
    return task.msg == msg and task.state == "queued"
  end)
end

---@return huddle.GroupMessage[]
function Group:editable_messages()
  return vim.tbl_filter(function(msg)
    return self:is_editable(msg)
  end, self.messages)
end

---The message of the user that a block shows, or that the task of the block is for.
---@param block_id string
---@return huddle.GroupMessage?
function Group:message_of(block_id)
  if self.turn_of[block_id] then
    return self.turn_of[block_id].msg
  end
  for _, item in ipairs(self._items) do
    if item.msg and item.block.id == block_id then
      return item.msg
    end
  end
  return nil
end

---Keep the queued tasks of a message from starting until edit_message() succeeds or end_edit() is called.
---@param msg huddle.GroupMessage
---@return boolean ok false if it has none
function Group:begin_edit(msg)
  if not self:is_editable(msg) then
    return false
  end
  msg.editing = true
  self:_emit("state")
  return true
end

---Leave a message as it is.
---@param msg huddle.GroupMessage
function Group:end_edit(msg)
  msg.editing = nil
  self:_pump()
  self:_emit("state")
end

---Change a message for its agents that have not started. If it is refused, nothing changes.
---@param msg huddle.GroupMessage
---@param text string
---@return boolean, string?
function Group:edit_message(msg, text)
  if not self:is_editable(msg) then
    return false, "no agent is waiting to start on this message any more"
  end
  if vim.trim(text) == msg.text then
    if self._saved[msg] and self._saved[msg] ~= encode_message(msg) then
      -- An earlier edit could not be saved.
      self:_record_edit(msg)
    end
    self:end_edit(msg)
    return true
  end
  if msg.workflow or msg.delegation then
    -- Only the text: who gets it, and what it waits for, is not in it.
    local trimmed = vim.trim(text or "")
    if trimmed == "" then
      return false, "message is empty"
    end
    local answers, err = self:resolve_refs(trimmed)
    if not answers then
      return false, err
    end
    if msg.delegation and msg.delegation.kind == "root" and msg.delegation.condition then
      local goal = trimmed
      local mention = "@" .. msg.delegation.lead
      if vim.startswith(goal, mention) then
        goal = vim.trim(goal:sub(#mention + 1))
      end
      if goal == "" then
        return false, "say what the goal is"
      end
      local condition, bad = self:_checked_condition(goal)
      if bad then
        return false, bad
      end
      msg.delegation.condition = condition
    end
    msg.text, msg.edited, msg.editing = trimmed, true, nil
    msg.command = msg.workflow and msg.command or nil
    for _, item in ipairs(self._items) do
      if item.msg == msg then
        item.block.text, item.block.edited = trimmed, true
      end
    end
    for _, task in ipairs(self:_tasks_of(msg)) do
      if task.state == "queued" then
        task.refs, task.paused = answers, nil
      end
    end
    self:_record_edit(msg)
    self:_pump()
    self:_emit("prompt")
    return true
  end
  local before, old = {}, { text = msg.text, to = msg.to, threads = msg.threads, editing = msg.editing }
  for _, task in ipairs(self:_tasks_of(msg)) do
    before[task] = { deps = task.deps, refs = task.refs, mention = task.mention, after = task.after, part = task.part }
  end
  msg.editing = nil
  local ok, err = self:_post(text, msg, before)
  if not ok then
    msg.text, msg.to, msg.threads, msg.editing = old.text, old.to, old.threads, old.editing
    for task, fields in pairs(before) do
      task.deps, task.refs = fields.deps, fields.refs
      task.mention, task.after, task.part = fields.mention, fields.after, fields.part
    end
  end
  return ok, err
end

---Whether an agent is one that `/delegate` has added to lead. It gets goals from `/delegate` and replies to its answers,
---but no tasks by mention or from another lead.
---@param name string
---@return boolean
function Group:is_lead(name)
  local topic = self.topics[name]
  return topic ~= nil and is_lead_topic(name, topic.provider, topic.options)
end

function Group:is_worker(name)
  local topic = self.topics[name]
  return topic ~= nil and (topic.options or {}).worker == true
end

function Group:takes_only_replies(name)
  return self:is_lead(name) or self:is_worker(name)
end

---Offer the same targets of /delegate and /goal in completion and command hints.
---@generic T: { name: string }
---@param entries T[]
---@return string[] providers, T[] agents
function Group:delegate_choices(entries)
  local leads = delegate.providers()
  local selected = config.selected_providers()
  local offered = vim.tbl_filter(function(name)
    return vim.list_contains(selected, name)
  end, leads)
  return offered, vim.tbl_filter(function(entry)
    local topic = self.topics[entry.name]
    return not self:takes_only_replies(entry.name) and not (topic.options or {}).role and vim.list_contains(leads, topic.provider)
  end, entries)
end

---Why a mention of an automatically added agent is refused.
---@param name string
---@return string
function Group:only_replies(name)
  if self:is_worker(name) then
    return string.format("%s is a worker added by /delegate. Use /reply with its answer ID (e.g. /reply #r12), or start a new goal with /delegate", name)
  end
  return string.format("%s only leads a /delegate and takes no new tasks; go on with its answer with /reply #r12, or give a new goal with /delegate @%s", name, self.topics[name].provider)
end

---@return string[] topics whose provider is configured
function Group:topic_names()
  return vim.tbl_map(function(topic)
    return topic.name
  end, self:topic_list())
end

---Why a mention of a provider without a number is refused.
---@param provider string
---@return string
function Group:_no_number(provider)
  local names, only_replies = {}, false
  for _, topic in ipairs(self:topic_list()) do
    if topic.provider == provider and self:takes_only_replies(topic.name) then
      only_replies = true
    elseif topic.provider == provider and #names < 5 then
      names[#names + 1] = "@" .. topic.name
    end
  end
  local new = string.format("/add %s opens a new one", provider)
  if #names == 0 and only_replies then
    return string.format("every %s in this channel only takes replies; %s", provider, new)
  elseif #names == 0 then
    return string.format("there is no %s in this channel yet; %s", provider, new)
  end
  return string.format("@%s does not say which one: %s; %s", provider, table.concat(names, ", "), new)
end

---@param name string
---@return string
function Group:_name_taken(name)
  return string.format("there is a %s in this channel already; write to it with @%s, or choose another name", name, name)
end

---Open topics that have nothing to do yet. Their CLIs start with the first task.
---@param names string[] providers, or names that the user chose
---@param add huddle.GroupAdd
---@return boolean, string?
function Group:_open_topics(names, add)
  local chosen, shown = {}, {}
  for i, name in ipairs(names) do
    local provider, topic = self:_split_mention(name, add)
    if topic and self.topics[topic] then
      return false, self:_name_taken(topic)
    elseif topic then
      chosen[topic] = provider
    end
    shown[i] = topic and (provider .. ":" .. topic) or provider
    local resolved, err = providers.resolve(provider, config.options.providers[provider])
    if not resolved then
      return false, err or ("cannot start provider: " .. provider)
    end
  end
  -- A new lead and an agent of a provider called "lead" share the same counter.
  local added, options, numbers = {}, {}, {}
  for i, mention in ipairs(names) do
    local name = chosen[mention] and mention or topic_name(mention, (numbers[mention] or self._numbers[mention] or 0) + 1)
    local base, digits = name:match("^(.*)#(%d+)$")
    if base then
      numbers[base] = tonumber(digits)
      local err = number_error(base, numbers[base])
      if err then
        return false, err
      end
    end
    added[i] = name
    options[name] = add.options[mention]
  end
  for _, name in ipairs(added) do
    self:_add_topic(name, "", chosen[name], options[name])
  end
  local msg = {
    from = "user",
    text = "/add " .. table.concat(shown, ","),
    added = added,
    names = next(chosen) and chosen or nil,
    options = next(options) and options or nil,
  }
  self:_show_message(msg)
  self:_record(msg)
  self:_emit("prompt")
  return true
end

---Why an `after:` is refused. It only waits: an answer that is there already is what `#r12` is for.
---@param topic string
---@return string
function Group:_nothing_to_wait_for(topic)
  if not self.topics[topic] then
    return "there is no topic " .. topic .. " to wait for"
  end
  local err = string.format("%s has no unfinished task, so there is nothing to wait for", topic)
  for i = #self.messages, 1, -1 do
    local answer = self.messages[i]
    local is_current = answer.id and not answer.recalled and not self:_answer_run_id(answer) and i > (self._since[answer.from] or 0)
    if is_current and answer.from == topic then
      return string.format("%s; use #r%d instead of after: to refer to its last answer", err, answer.id)
    end
  end
  return err
end

---Why a name in an `after:` is refused: it has to be one agent.
---@param name string a provider, or "all"
---@return string
function Group:_too_many_to_wait_for(name)
  local names = {}
  for _, topic in ipairs(self:topic_list()) do
    if (is_everyone(name) or topic.provider == name) and #names < 5 then
      names[#names + 1] = topic.name
    end
  end
  return string.format("after:%s does not say which agent; %s", name, #names > 0 and "name each one: after:" .. table.concat(names, ",") or "name an agent of this channel")
end

---@param name string
---@return string key of a new thread of that agent
function Group:_new_thread(name)
  self._thread_seq = (self._thread_seq or 0) + 1
  return string.format("%s/%x-%d", name, vim.uv.hrtime(), self._thread_seq)
end

---Post a new message, or the new text of one that was sent before. Then a mention that was there before keeps its
---task, a new one adds a task, and tasks that are no longer mentioned are cancelled.
---@param text string
---@param edited? huddle.GroupMessage
---@param before? table<huddle.GroupTask, table> tasks of the edited message, with their fields before the edit
---@param raw? boolean see `raw` of a message
---@param continues? string thread that the first task of its agent goes on with
---@param join? boolean try to send a single instruction in the current turn
---@param command? string original Bot slash command to show in the channel
---@param replies_to? string agent whose answer this is a reply to; a lead can be mentioned only then
---@return boolean, string?
function Group:_post(text, edited, before, raw, continues, join, command, replies_to)
  before = before or {}
  local trimmed = vim.trim(text or "")
  if trimmed == "" then
    return false, "message is empty"
  end
  local names, _, _, _, invalid, add, unbound, steps, obsolete_new = M.parse_mentions(trimmed, self:topic_names())
  if join and (add or #steps ~= 1 or steps[1].name ~= self._threads[continues]) then
    return false, "reply to one running task at a time; remove other agent mentions or /add"
  end
  if obsolete_new then
    return false, ":new is no longer supported. Use @name for a fresh task or /reply #r12 to continue one"
  end
  if add and #add.invalid == 0 and add.bad_name then
    return false, add.bad_name
  end
  if add and (#add.invalid > 0 or add.twice) then
    local what = add.twice and (add.twice .. " is there twice")
      or add.invalid[1] == "" and "say which provider to add"
      or ("no such provider: " .. table.concat(add.invalid, ", "))
    return false, string.format("%s. Use /add %s, with :name after it to name the agent, then the task if there is one", what, table.concat(config.selected_providers(), "|"))
  end
  if add and add.bad_option then
    return false, add.bad_option
  end
  if #names > 0 and #invalid > 0 then
    return false, "unknown agent in after: " .. table.concat(invalid, ", ") .. " (put a space before text that follows the names)"
  end
  if #names > 0 and unbound then
    return false, "put after: behind the agent that has to wait, such as @" .. names[1] .. " after:name"
  end
  for _, name in ipairs(names) do
    local provider, topic = self:_split_mention(name, add)
    if not topic and not (add and add.names[name]) then
      return false, self:_no_number(provider)
    elseif topic and self:takes_only_replies(topic) and topic ~= replies_to and not (continues and self._threads[continues] == topic) and not (edited and vim.list_contains(edited.to or {}, topic)) then
      return false, self:only_replies(topic)
    end
  end
  local replied = {}
  for _, step in ipairs(steps) do
    if self:takes_only_replies(step.name) and replied[step.name] then
      -- The second one would be a new task, in a session of its own.
      return false, string.format("a reply gives %s only one task; mention it only once", step.name)
    end
    replied[step.name] = true
  end
  if add and add.rest == "" then
    if edited then
      return false, "the message has no task in it; cancel its tasks to withdraw it"
    end
    return self:_open_topics(names, add)
  end
  for _, step in ipairs(steps) do
    for _, name in ipairs(step.after) do
      -- The one that this message adds has no other name yet.
      if is_everyone(name) or (vim.tbl_contains(config.provider_names(), name) and not (add and add.names[name])) then
        return false, self:_too_many_to_wait_for(name)
      end
    end
  end
  if edited and #names == 0 then
    return false, "the message has to mention an agent; cancel its tasks to withdraw it"
  end
  continues = edited and edited.continues or continues
  -- An edited message can be for others only. Then it does not matter that the session is gone.
  local owner = continues and continues:match("^[^/]+")
  -- A replacement can reuse the original agent's first thread key.
  local replaced = edited and self._since[owner] and vim.list_contains(vim.list_slice(self.messages, 1, self._since[owner]), edited)
  if continues and (not self._threads[continues] or replaced) and (not edited or vim.iter(steps):any(function(step)
    return select(2, self:_split_mention(step.name, add)) == owner
  end)) then
    return false, "the session that this goes on with is not there any more; mention an agent of this channel"
  end
  local msg = edited or { from = "user", raw = raw, continues = continues, command = command }
  msg.text = trimmed
  -- Nothing else is changed until the message is accepted; edit_message() restores the fields of an edited one.
  local list = {} -- the task of each step
  local topic_of = {} -- by name as written
  local options = {} -- by topic, for those that this message opens
  local fresh, open, kept = {}, {}, {} -- new tasks, tasks that can still change, and tasks that are still mentioned
  local earlier = edited and self:_tasks_of(edited) or {}
  local function claim(fields)
    for _, task in ipairs(earlier) do
      -- Only an exact match can identify a non-queued step among repeated mentions.
      local fixed = task.part and task.state ~= "queued"
      if not kept[task] and (not fixed or fields.part) and is_mentioned(task) and vim.iter(pairs(fields)):all(function(field, value)
        return task[field] == value
      end) then
        kept[task] = true
        return task
      end
    end
  end
  local count = {}
  for _, step in ipairs(steps) do
    count[step.name] = (count[step.name] or 0) + 1
  end
  -- Exact matches first, so that `@a#01` does not take the task of an `@a` that is still there, nor a task for the
  -- same agent that of another one.
  for i, step in ipairs(steps) do
    list[i] = claim({ mention = step.name, part = step.text })
  end
  for i, step in ipairs(steps) do
    list[i] = list[i] or claim({ mention = step.name })
  end
  for i, step in ipairs(steps) do
    list[i] = list[i] or claim({ name = step.name })
  end
  local used = {} -- threads
  for _, task in pairs(list) do
    used[bot_key(task)] = true
  end
  for i, step in ipairs(steps) do
    local name, task = step.name, list[i]
    local provider, topic = self:_split_mention(name, add)
    local is_named = topic and add and add.names[name] ~= nil
    local part = count[name] > 1 and step.text or nil
    if is_named and self.topics[name] and (not task or task.provider ~= add.names[name]) and not topic_of[name] then
      return false, self:_name_taken(name)
    end
    if task then
      topic_of[name] = task.name
      if is_named or not topic then
        local topic_options = (self.topics[task.name] or {}).options
        options[task.name] = add and add.options[name] or {}
        if topic_options then
          options[task.name].lead = topic_options.lead
          options[task.name].worker = topic_options.worker
        end
        local has_started = vim.iter(self:_threads_of(task.name)):any(function(key)
          return self.members[key] ~= nil or self._session_ids[key] ~= nil
        end) or vim.iter(ipairs(self.messages)):any(function(index, answer)
          return index > (self._since[task.name] or 0) and is_answer(answer) and answer.from == task.name and not self:_answer_run_id(answer)
        end)
        if has_started and not vim.deep_equal(options[task.name], topic_options or {}) then
          return false, string.format("%s has already started, so its role, model, and effort stay; /model and /effort in its log change the running session", task.name)
        end
      end
      if task.state == "queued" then
        open[#open + 1] = task
        task.mention, task.after, task.part = name, step.after, part
        task.deps, task.refs = {}, {}
      end
      goto continue
    end
    if topic and not self.topics[topic] and not is_named then
      return false, string.format("there is no topic %s; use /add %s to open one", topic, provider)
    end
    topic = topic_of[name] or topic
    if not topic then
      local number = (self._numbers[provider] or 0) + 1
      local err = number_error(provider, number)
      if err then
        return false, err
      end
      topic = topic_name(provider, number)
    end
    topic_of[name] = topic
    if not self.topics[topic] then
      options[topic] = add and add.options[name]
    end
    local thread = topic
    if continues and self._threads[continues] == topic and not used[continues] then
      thread = continues
    elseif self._threads[topic] or used[topic] then
      thread = self:_new_thread(topic)
    end
    used[thread] = true
    task = {
      name = topic,
      thread = thread ~= topic and thread or nil,
      provider = provider,
      msg = msg,
      state = "queued",
      deps = {},
      refs = {},
      mention = name,
      after = step.after,
      part = part,
    }
    list[i] = task
    open[#open + 1] = task
    fresh[#fresh + 1] = task
    ::continue::
  end
  local removed = {}
  for _, task in ipairs(earlier) do
    if not kept[task] then
      if task.state == "queued" then
        removed[task] = true
      elseif task.state == "running" or task.sent then
        return false, string.format("%s has already started on this message, so %s has to stay in it", task.name, (select(2, self:_split_mention(task.mention)) and "@" or "/add ") .. task.mention)
      end
    end
  end
  -- The first message naming a topic carries its options on replay. Do not orphan later turns.
  local forget = {}
  for _, name in ipairs(edited and msg.to or {}) do
    if not vim.iter(list):any(function(task) return task.name == name end) then
      for index = (self._since[name] or 0) + 1, #self.messages do
        local other = self.messages[index]
        if not other.workflow and (vim.tbl_contains(other.to or {}, name) or vim.tbl_contains(other.added or {}, name)) then
          if other == msg then
            forget[name] = true
          elseif forget[name] then
            return false, name .. " is used in another message, so its declaration has to stay"
          else
            break
          end
        end
      end
    end
  end
  if #list > 0 then
    msg.to, msg.threads = {}, {}
    local is_plain = true
    for i, task in ipairs(list) do
      msg.threads[i] = { name = task.name, key = bot_key(task) }
      is_plain = is_plain and not task.thread
      if not vim.tbl_contains(msg.to, task.name) then
        table.insert(msg.to, task.name)
      end
    end
    msg.threads = not is_plain and msg.threads or nil
    local answers, err = self:resolve_refs(trimmed)
    if not answers then
      return false, err
    end
    for _, task in ipairs(open) do
      vim.list_extend(task.refs, answers)
    end
  end
  ---What an `after:` with the name of an agent waits for: the tasks that the message gave it before that point. If there
  ---are none, those that the agent has not finished.
  local function waited_for(i, topic, prev)
    local task, found = list[i], {}
    local function take(other)
      while other.outcome == "done" and other.resumed_by and other.resumed_by ~= task do
        other = other.resumed_by
      end
      if other ~= task and other.name == topic and not other.bot and not removed[other] and not vim.tbl_contains(found, other) then
        found[#found + 1] = other
      end
    end
    for _, dep in ipairs(prev and prev.deps or {}) do
      -- Rebuild dependencies within this message in the edited order.
      if dep.msg ~= msg then
        take(dep)
      end
    end
    for j = 1, i - 1 do
      -- A cancelled or failed step still blocks the tasks that wait for it.
      take(list[j])
    end
    if #found == 0 then
      for j = i + 1, #list do
        if list[j].name == topic then
          return nil, string.format("%s waits for %s, whose task comes later in the message; put that one first", task.name, topic)
        end
      end
      for _, other in ipairs(self._tasks) do
        if other.msg ~= msg then
          take(other)
        end
      end
    end
    -- One that another of them waits for is done by then, and its answer went into the later one.
    return vim.tbl_filter(function(other)
      return not vim.iter(found):any(function(later)
        return later ~= other and waits_for(later, other)
      end)
    end, found)
  end
  for i, step in ipairs(steps) do
    local task = list[i]
    if vim.tbl_contains(open, task) then
      -- An `after:` that was there before means the same tasks as then, also those that are over by now.
      local prev = before[task]
      for _, name in ipairs(step.after) do
        local provider, topic = self:_split_mention(name, add)
        topic = topic or topic_of[provider]
        local found, err = waited_for(i, topic, prev and vim.tbl_contains(prev.after, name) and prev or nil)
        if not found or #found == 0 then
          return false, err or self:_nothing_to_wait_for(topic)
        end
        for _, dep in ipairs(found) do
          if not vim.tbl_contains(task.deps, dep) then
            table.insert(task.deps, dep)
          end
        end
      end
    end
  end
  for _, task in ipairs(list) do
    -- Tasks of later messages can wait for those of an edited one.
    if waits_for(task, task) then
      return false, task.name .. " would wait for a task that waits for it"
    end
  end
  for _, task in ipairs(open) do
    -- An edited message is queued again.
    task.can_join, task.paused = nil, nil
  end

  local chosen = {}
  for _, task in ipairs(list) do
    if not has_provider_name(task.name) then
      chosen[task.name] = task.provider
    end
  end
  msg.names = next(chosen) and chosen or nil
  local given = {}
  -- An edit can refer to a topic opened here by @name instead of repeating /add.
  for _, task in ipairs(list) do
    given[task.name] = msg.options and msg.options[task.name]
  end
  for name, value in pairs(options) do
    given[name] = next(value) and value or nil
    if self.topics[name] then
      self.topics[name].options = given[name]
    end
  end
  msg.options = next(given) and given or nil

  local last = nil -- where the new tasks are shown
  if edited then
    msg.edited = true
    msg.command = nil
    for i, item in ipairs(self._items) do
      if item.msg == msg then
        item.block.text, item.block.edited, last = trimmed, true, i
      elseif item.task and item.task.msg == msg then
        last = i
      end
    end
    for task in pairs(removed) do
      self:_finish(task, forget[task.name] and "dropped" or "cancelled", "Cancelled: no longer mentioned in the message")
    end
    -- A previously cancelled step can also lose its topic. Nobody can retry it now.
    for _, task in ipairs(earlier) do
      if forget[task.name] and task.outcome == "cancelled" then
        task.outcome = "dropped"
      end
    end
    for name in pairs(forget) do
      self:_end_sessions(name)
      self:_forget_topic(name, #self.messages)
    end
    self:_record_edit(msg)
    local started = vim.tbl_filter(function(task)
      return task.sent and task.state ~= "queued"
    end, list)
    if #started > 0 then
      util.notify("already started, so the edit does not reach: " .. task_names(started))
    end
  else
    self:_show_message(msg)
    self:_record(msg)
    last = #self._items
  end
  for i, task in ipairs(fresh) do
    task.id = self:_next_block_id()
    self:_add_topic(task.name, trimmed, task.provider, given[task.name])
    self._threads[bot_key(task)] = task.name
    self._tasks[#self._tasks + 1] = task
    table.insert(self._items, last + i, { task = task })
  end
  self:_pump()
  if join and fresh[1].state == "queued" then
    local ok, err = self:send_now(fresh[1])
    if ok then
      return true
    end
    -- The message was accepted. Keep it queued and clear the input.
    util.notify(err, vim.log.levels.INFO)
  end
  self:_emit("prompt")
  return true
end

---Give an agent of the channel a task that is not written as a mention: what looks like one in the text, or like a
---command, is only text.
---@param name string topic
---@param text string
---@param fields { provider?: string, by?: string, command?: string, delegation: huddle.Delegation, thread?: string, refs: huddle.GroupMessage[], deps?: huddle.GroupTask[] } `thread` is one to go on with
---@return huddle.GroupTask
function Group:_give(name, text, fields)
  local provider = fields.provider or self.topics[name].provider
  local key = fields.thread or (self._threads[name] and self:_new_thread(name)) or name
  local msg = {
    from = "user",
    by = fields.by,
    text = text,
    command = fields.command,
    delegation = fields.delegation,
    to = { name },
    threads = key ~= name and { { name = name, key = key } } or nil,
    names = not has_provider_name(name) and { [name] = provider } or nil,
  }
  self:_show_message(msg)
  self:_record(msg)
  self:_add_task_topic(name, msg, provider)
  self._threads[key] = name
  local task = {
    id = self:_next_block_id(),
    name = name,
    thread = key ~= name and key or nil,
    provider = provider,
    msg = msg,
    state = "queued",
    deps = fields.deps or {},
    refs = fields.refs,
    mention = name,
    after = {},
  }
  self._tasks[#self._tasks + 1] = task
  self._items[#self._items + 1] = { task = task }
  return task
end

---@param lead string
---@return { name: string, provider: string, role?: string }[] agents that it can give tasks to
function Group:_delegates(lead)
  local out = {}
  for _, topic in ipairs(self:topic_list()) do
    if topic.name ~= lead and not self:is_lead(topic.name) and self:_resolve_member(topic.name, topic.provider) then
      out[#out + 1] = { name = topic.name, provider = topic.provider, role = (self.topics[topic.name].options or {}).role }
    end
  end
  return out
end

---Only offer providers that can start another worker. Recheck each request in _read_plan.
---@param lead string
---@param new_provider? string provider of a lead that has yet to be added
---@return string[]
function Group:_worker_providers(lead, new_provider)
  local provider = new_provider or self.topics[lead] and self.topics[lead].provider
  local allowed = delegate.providers()
  if not vim.list_contains(allowed, provider) then
    return {}
  end
  local workers = vim.tbl_filter(function(name)
    -- Adding the lead consumes a number even when it runs on another provider.
    local reserved = new_provider and name == delegate.LEAD_NAME and 1 or 0
    local next_number = (self._numbers[name] or 0) + reserved + 1
    return not number_error(name, next_number) and config.is_usable(name)
  end, allowed)
  -- The first provider supplies the example. Show a cross-provider assignment when possible.
  if workers[1] == provider and #workers > 1 then
    table.insert(workers, table.remove(workers, 1))
  end
  return workers
end

---@return { name: string, description?: string }[] workflows that the lead of a `/delegate` can start
function Group:_delegate_workflows()
  local workflows = require("huddle.workflows")
  local out = {}
  for _, name in ipairs(workflows.names()) do
    local workflow = name ~= delegate.CHECK and workflows.get(name)
    if workflow then
      out[#out + 1] = { name = name, description = type(workflow.description) == "string" and workflow.description or nil }
    end
  end
  return out
end

---The condition of a `/goal`, if it can be checked: what follows `until:`, or else the whole goal.
---@param goal string
---@return string? condition, string? err
function Group:_checked_condition(goal)
  local condition = goal_condition(goal) or goal
  if condition == "" then
    return nil, "say when the goal is reached: put the condition after until:"
  end
  local _, err = require("huddle.workflows").steps(self, delegate.CHECK, condition)
  if err then
    return nil, "the condition could not be checked: " .. err
  end
  return condition
end

---The agent that leads when `/delegate` names a provider: one that an earlier `/delegate` has added for it, so that
---those the user has added stay free to get tasks.
---@param provider string
---@return string? topic nil if there is none yet
function Group:_provider_lead(provider)
  for _, topic in ipairs(self:roster()) do
    if topic.provider == provider and self:is_lead(topic.name) then
      return topic.name
    end
  end
end

---Run `/delegate` or `/goal`: an agent gets a goal, and can hand out tasks for it to the others, see delegate.lua.
---@param name string provider, whose agent is added if there is none that can lead, or a topic without a role
---@param goal string
---@param until_reached? boolean `/goal`: no limit of rounds, it is over when a check confirms that the goal is reached
---@return boolean, string? err
function Group:delegate(name, goal, until_reached)
  local command = until_reached and "/goal" or "/delegate"
  goal = vim.trim(goal)
  local target = name
  local is_provider = vim.list_contains(config.provider_names(), name)
  local is_new = false
  if not is_provider and self:takes_only_replies(name) then
    return false, self:only_replies(name)
  end
  if is_provider then
    local lead = self:_provider_lead(target)
    is_new = lead == nil
    name = lead or topic_name(delegate.LEAD_NAME, (self._numbers[delegate.LEAD_NAME] or 0) + 1)
  end
  local role = self.topics[name] and (self.topics[name].options or {}).role
  local provider = is_provider and target or self.topics[name] and self.topics[name].provider
  local leads = delegate.providers()
  if provider and vim.list_contains(config.provider_names(), provider) and not vim.list_contains(leads, provider) then
    return false, string.format("agents of %s cannot lead; choose from %s, or add it to delegate.providers", provider, table.concat(leads, ", "))
  elseif role then
    return false, string.format("%s has the role %s, but a lead has none; name a provider: %s @%s goal", name, role, command, self.topics[name].provider)
  elseif goal == "" then
    return false, "say what the goal is: " .. command .. " @" .. target .. " goal"
  elseif self._foreign_tasks then
    return false, "this channel is also open in another Neovim, so its tasks are not saved"
  elseif not is_new and not vim.list_contains(self:topic_names(), name) then
    return false, "the provider of " .. name .. " is not configured any more"
  end
  local condition, bad
  if until_reached then
    condition, bad = self:_checked_condition(goal)
    if bad then
      return false, bad
    end
  end
  local refs, err = self:resolve_refs(goal)
  if not refs then
    return false, err
  end
  if #self:_delegates(name) == 0 then
    local resolved, err = providers.resolve(provider, config.options.providers[provider])
    if not resolved then
      return false, err
    end
    if #self:_worker_providers(name, is_new and provider or nil) == 0 then
      return false, "no available worker provider has a free agent number (limit 9999)"
    end
  end
  if is_new then
    local options = provider == delegate.LEAD_NAME and { [name] = { lead = true } } or {}
    local added, why = self:_open_topics({ name }, { names = { [name] = provider }, options = options })
    if not added then
      return false, why
    end
  end
  self:_give(name, string.format("@%s %s", name, goal), {
    command = string.format("%s @%s %s", command, target, goal),
    delegation = { id = string.format("%x-%x", os.time(), vim.uv.hrtime()), kind = "root", lead = name, required = true, round = 0, condition = condition },
    refs = refs,
  })
  self:_pump()
  self:_emit("prompt")
  return true
end

---What the answer of a lead hands out, checked as a whole: with one wrong task, none is given to an agent.
---@param mark huddle.Delegation
---@param output? string
---@param stale? boolean the session has read a message that was recalled
---@return huddle.DelegatePlan plan, string? refused why there cannot be another round or check, also if the plan is right
function Group:_read_plan(mark, output, stale)
  local workflows = require("huddle.workflows")
  local plan = delegate.parse(output or "", {
    lead = mark.lead,
    agents = vim.tbl_map(function(agent)
      return agent.name
    end, self:_delegates(mark.lead)),
    max_tasks = (delegate.limit("max_tasks")),
    workflows = vim.tbl_map(function(workflow)
      return workflow.name
    end, self:_delegate_workflows()),
    has_condition = mark.condition ~= nil,
  })
  if plan.blocked then
    return plan
  end
  local max_rounds = not mark.condition and delegate.limit("max_rounds") or nil
  local refused = stale and "a message that " .. mark.lead .. " has read was recalled"
    or max_rounds and mark.round >= max_rounds and string.format("the limit of %d round%s is reached", max_rounds, max_rounds == 1 and "" or "s")
    or nil
  if (plan.found or mark.required) and refused then
    plan.tasks, plan.err = nil, nil
    return plan, refused
  elseif mark.required and not plan.found then
    plan.err = "the first round needs at least one task"
    return plan
  elseif mark.condition and not plan.found then
    if refused then
      return plan, refused
    end
    local err
    plan.check, err = workflows.steps(self, delegate.CHECK, mark.condition)
    return plan, err
  end
  -- Reserve names locally. Only the task messages in _hand_out create and persist topics.
  local lead_provider = self.topics[mark.lead] and self.topics[mark.lead].provider
  local allowed, numbers = delegate.providers(), {}
  local resumed = {}
  for i, task in ipairs(plan.tasks or {}) do
    local refs, err
    if task.workflow then
      task.steps, err = workflows.steps(self, task.workflow, task.task)
    else
      refs, err = self:resolve_refs(task.task)
    end
    if task.new and not err then
      local provider = task.provider or lead_provider
      if not lead_provider or not vim.list_contains(allowed, lead_provider) then
        err = "the lead provider is no longer available for delegation"
      elseif not vim.list_contains(allowed, provider) then
        err = string.format('cannot add a worker on "%s"; choose from %s', provider, table.concat(allowed, ", "))
      elseif not vim.list_contains(config.selected_providers(), provider) then
        err = string.format('the user has deselected "%s"; choose from %s', provider, table.concat(self:_worker_providers(mark.lead), ", "))
      else
        local number = (numbers[provider] or self._numbers[provider] or 0) + 1
        numbers[provider] = number
        local resolved, why = providers.resolve(provider, config.options.providers[provider])
        err = number_error(provider, number) or (not resolved and (why or "cannot start provider"))
        task.provider, task.agent = provider, topic_name(provider, number)
      end
    end
    if task.resume and not err then
      task.thread, err = self:_resumed_thread(mark, task)
      if task.thread and resumed[task.thread] then
        err = string.format("#r%d is of the same session as that of another task; put both into one", task.resume)
      end
      resumed[task.thread or ""] = true
    end
    if err then
      plan.tasks, plan.err = nil, string.format("in task %d, %s", i, err)
      break
    end
    task.refs = refs
  end
  return plan
end

---Whether the context of a session is too full to go on with it. If its CLI is not running or has not told yet, the log
---has what it was after the last turn.
---@param key string
---@return boolean
function Group:_is_full(key)
  local member = self.members[key]
  local context = context_of(member)
  local id = member and member.session_id or self._session_ids[key]
  for i = #self.messages, 1, -1 do
    if not id or context and context.size then
      break
    end
    local msg = self.messages[i]
    local saved = msg.context
    if type(saved) == "table" and tonumber(saved.used) and (msg.session_id == id or msg.session and msg.session.id == id) then
      context = { used = context and context.used or tonumber(saved.used), size = tonumber(saved.size) }
      break
    end
  end
  if not context then
    return false
  end
  local has_size = context.size and context.size > 0
  return context.used > (has_size and context.size * M.MAX_RESUME_CONTEXT or M.MAX_RESUME_TOKENS)
end

---The session that a task of the lead goes on with. It has to be one that worked for the same goal.
---@param mark huddle.Delegation
---@param task huddle.DelegateTask with `resume`
---@return string? thread nil if a new session is better, which gets the answer instead, string? err
function Group:_resumed_thread(mark, task)
  local answer = self:_answer(task.resume)
  if not answer then
    return nil, string.format("there is no answer #r%d", task.resume)
  elseif answer.recalled then
    return nil, string.format("the answer #r%d was recalled", task.resume)
  elseif answer.from ~= task.agent or answer.summary_of or self:_answer_run_id(answer) then
    return nil, string.format("#r%d is not an answer of %s, so it cannot be resumed there", task.resume, task.agent)
  end
  local key = answer.thread or answer.from
  local is_worker, is_current = false, false
  -- An agent that was removed can have a successor of the same name, with sessions of the same keys.
  for i = (self._since[task.agent] or 0) + 1, #self.messages do
    local msg = self.messages[i]
    local other = msg.delegation
    is_current = is_current or msg == answer
    is_worker = is_worker or (other ~= nil and other.id == mark.id and other.kind == "work" and self:_is_for(msg, key))
  end
  if not is_worker or not is_current or self._threads[key] ~= task.agent then
    return nil, string.format("#r%d is not from a task of this goal; leave out \"resume\" and name the answer in the task", task.resume)
  end
  if self:_is_full(key) then
    return nil
  end
  return key
end

---Give the tasks of a round to the agents and workflows, or start the check of the goal, and let the lead go on when all
---of it is over.
---@param task huddle.GroupTask that of the lead, with its answer
---@param mark huddle.Delegation
---@param plan huddle.DelegatePlan
function Group:_hand_out(task, mark, plan)
  local function delegation(kind, resumes, fresh)
    return { resumes = resumes, fresh = fresh, id = mark.id, kind = kind, lead = mark.lead, round = mark.round + 1, answer = task.result and task.result.id, condition = mark.condition, checked = kind == "collect" and plan.check ~= nil or nil }
  end
  -- Nothing starts before all of it is there.
  self._posting = true
  local works = plan.check and self:_add_run(plan.check, nil, "huddle", function()
    return delegation("check")
  end) or {}
  for _, one in ipairs(plan.tasks or {}) do
    if one.workflow then
      vim.list_extend(works, self:_add_run(one.steps, nil, mark.lead, function()
        return delegation("work")
      end))
    else
      works[#works + 1] = self:_give(one.agent, one.task, { provider = one.provider, by = mark.lead, delegation = delegation("work", one.resume, one.resume and not one.thread or nil), thread = one.thread, refs = one.refs })
    end
  end
  local text = plan.check and "The check of the goal is over. If its condition does not hold yet, go on with what is missing."
    or string.format("All tasks of round %d are over. Go on with the goal.", mark.round + 1)
  self:_give(mark.lead, text, {
    by = "huddle",
    delegation = delegation("collect"),
    thread = bot_key(task),
    refs = {},
    deps = works,
  })
  self._posting = nil
end

---The answer that a task of a `/delegate` goes on with, if the session still knows it and the goal. After a reset it can
---have read other messages without them.
---@param task huddle.GroupTask
---@return integer? id
function Group:_resumed_answer(task)
  local mark, key = delegation_of(task), bot_key(task)
  if not mark or not mark.resumes or (self._read[key] or 0) == 0 then
    return nil
  end
  local knows_goal, knows_answer = false, false
  for msg in pairs(self._got[key] or {}) do
    knows_goal = knows_goal or (msg.delegation ~= nil and msg.delegation.id == mark.id and msg.delegation.kind == "root")
    knows_answer = knows_answer or msg.id == mark.resumes
  end
  return knows_goal and knows_answer and mark.resumes or nil
end

---Whether the session of a lead has got the goal and the whole rules. This is not saved, so it gets them again after a
---restart.
---@param task huddle.GroupTask
---@return boolean
function Group:_knows_rules(task)
  local mark, key = delegation_of(task), bot_key(task)
  return mark ~= nil and (self._read[key] or 0) > 0 and self._ruled[key] == mark.id
end

---What a task of a `/delegate` needs to know besides its own message.
---@param task huddle.GroupTask
---@param read integer number of messages that its session has read
---@return huddle.GroupMessage[]
function Group:_delegation_context(task, read)
  local mark = delegation_of(task)
  if not mark or mark.kind == "root" or (mark.kind == "collect" and self:_knows_rules(task)) or (task.bot and read > 0) then
    return {}
  end
  local out, answers, of_round = {}, {}, {}
  -- A session that goes on needs only the new answer of the lead.
  local resumed = self:_resumed_answer(task)
  local got = resumed and self._got[bot_key(task)] or {}
  for _, msg in ipairs(self.messages) do
    local other = msg.delegation
    -- The first message of a workflow stands for the run, and the answer to it is the result.
    if msg.step_id or (msg.workflow and msg.workflow.step ~= 1) then
      -- Internal.
    elseif other and other.id == mark.id then
      local is_task = mark.kind == "collect" and (other.kind == "work" or other.kind == "check")
      if (other.kind == "root" or is_task) and not got[msg] then
        out[#out + 1] = msg
      end
      if msg.uid and is_task and other.round == mark.round then
        of_round[msg.uid] = true
      end
    elseif is_answer(msg) or msg.summary_of then
      if msg.id == mark.answer or (not resumed and msg.id ~= nil and msg.id == mark.resumes) then
        out[#out + 1] = msg
      end
      for _, uid in ipairs(vim.list_extend({ msg.reply_to }, msg.also_reply_to or {})) do
        if of_round[uid] then
          -- Also if the task has lost what it waited for, because a later message took over its turn.
          answers[uid] = msg
        end
      end
    end
  end
  return vim.list_extend(out, vim.tbl_values(answers))
end

---@class huddle.WorkflowRunStep
---@field agent string display name of the internal agent
---@field provider string resolved provider name
---@field options? huddle.AgentOptions
---@field after string[] earlier step agents of this run to wait for
---@field text string prompt text
---@field mark huddle.WorkflowMark

---Start a workflow using internal bots scoped to this run, without adding bots to the channel.
---@param steps huddle.WorkflowRunStep[]
---@param command? string original Bot slash command to show for this run
---@return boolean, string? err
function Group:run_workflow(steps, command)
  if #steps == 0 then
    return false, "the workflow has no steps"
  end
  for _, step in ipairs(steps) do
    local answers, err = self:resolve_refs(step.text)
    if not answers then
      return false, err
    end
  end
  self._posting = true
  self:_add_run(steps, command)
  self._posting = nil
  self:_pump()
  self:_emit("prompt")
  return true
end

---Add the messages and tasks of a workflow run without starting any.
---@param steps huddle.WorkflowRunStep[] with references that exist
---@param command? string
---@param by? string who starts it, if that is not the user
---@param delegation? fun(): huddle.Delegation
---@return huddle.GroupTask[]
function Group:_add_run(steps, command, by, delegation)
  local created = {}
  for i, step in ipairs(steps) do
    local mark = step.mark
    local key = self:_add_workflow_bot(mark.id, step.agent, step.provider, step.options, mark.name)
    local msg = {
      from = "user",
      by = by,
      delegation = delegation and delegation() or nil,
      to = { step.agent },
      names = { [step.agent] = step.provider },
      options = step.options and { [step.agent] = step.options } or nil,
      text = step.text,
      workflow = mark,
      command = i == 1 and command or nil,
    }
    local deps = {}
    for _, dep_name in ipairs(step.after or {}) do
      for _, other in ipairs(created) do
        if other.name == dep_name and not vim.tbl_contains(deps, other) then
          deps[#deps + 1] = other
        end
      end
    end
    -- A reused workflow session needs its previous turn to succeed, including for a summary.
    for j = #created, 1, -1 do
      local previous = created[j]
      if previous.bot == key then
        if not vim.tbl_contains(deps, previous) then
          deps[#deps + 1] = previous
        end
        break
      end
    end
    self:_show_message(msg)
    self:_record(msg)
    if msg.uid then
      self._workflow_uids[msg.uid] = mark.id
    end
    local task = {
      id = self:_next_block_id(),
      name = step.agent,
      bot = key,
      provider = step.provider,
      msg = msg,
      state = "queued",
      deps = deps,
      refs = self:resolve_refs(step.text) or {},
      after = step.after or {},
    }
    created[#created + 1] = task
    self._tasks[#self._tasks + 1] = task
    self._items[#self._items + 1] = { task = task }
  end
  self._runs[created[1].msg.workflow.id] = true
  return created
end

-- Posting works the same while members are busy.
Group.steer = Group.send_prompt

---@param name string topic
---@return string state of the session that works, or that worked last
function Group:_state_of(name)
  local running = self:_running_of(name)[1]
  local member = running and running.member or self.members[self:last_thread(name) or name]
  return member and member.state or "stopped"
end

---@return { name: string, provider: string, title: string, state: string }[] newest first, by provider
function Group:topic_list()
  local out = {}
  for name, topic in pairs(self.topics) do
    if vim.tbl_contains(config.provider_names(), topic.provider) then
      out[#out + 1] = {
        name = name,
        provider = topic.provider,
        title = one_line(topic.title, 80),
        state = self:_state_of(name),
      }
    end
  end
  table.sort(out, function(a, b)
    if a.provider ~= b.provider then
      return a.provider < b.provider
    end
    local left, right = tonumber(a.name:match("#(%d+)$")), tonumber(b.name:match("#(%d+)$"))
    if left and right then
      return left > right
    elseif left or right then
      -- Names that the user chose come first.
      return right ~= nil
    end
    return a.name < b.name
  end)
  return out
end

---What every topic is doing.
---@return { name: string, provider: string, status: string, title: string, options?: string, last_id?: integer }[] in the order of topic_list()
function Group:agent_list()
  local doing, last = {}, {}
  for _, entry in ipairs(self:cancellable()) do
    if not entry.internal then
      doing[entry.name] = entry.status .. (#entry.tasks > 1 and string.format(" (and %d more)", #entry.tasks - 1) or "")
    end
  end
  for i, msg in ipairs(self.messages) do
    if msg.id and not msg.recalled and not self:_answer_run_id(msg) and i > (self._since[msg.from] or 0) then
      last[msg.from] = msg.id
    end
  end
  return vim.tbl_map(function(topic)
    local idle = last[topic.name] and ("idle, last answer #r" .. last[topic.name]) or "idle, no answer yet"
    return {
      name = topic.name,
      provider = topic.provider,
      status = doing[topic.name] or idle,
      title = topic.title,
      last_id = last[topic.name],
      options = M.options_label(self.topics[topic.name].options),
    }
  end, self:topic_list())
end

---@param max integer
---@return { id: integer, from: string, title: string, text: string, internal?: boolean }[] newest first
function Group:answers(max)
  local out = {}
  for i = #self.messages, 1, -1 do
    local msg = self.messages[i]
    -- The answers of workflow steps have no id.
    if msg.id and not msg.recalled and #out < max then
      out[#out + 1] = { id = msg.id, from = msg.from, title = one_line(msg.text, 80), text = msg.text, internal = self:_answer_run_id(msg) ~= nil or nil }
    end
  end
  return out
end

---What an `after:` in a prompt can wait for: agents that the prompt mentions before it, then others with unfinished tasks.
---@param before string the prompt up to the `after:`
---@param own? string session the prompt goes to, if it is written in a log
---@return { name: string, status: string, tasks: string[] }[]
function Group:waitable_agents(before, own)
  -- The keyword itself can start a separate step after a repeated mention.
  local names, _, last, _, _, _, _, steps = M.parse_mentions(before .. "after:", self:topic_names())
  local occurrences = 0
  for _, step in ipairs(steps) do
    if step.name == last then
      occurrences = occurrences + 1
    end
  end
  local out, by_name = {}, {}
  if not (last or own) then
    -- An `after:` belongs to the mention before it.
    return out
  end
  local function add(name, status)
    by_name[name] = { name = name, status = status, tasks = {} }
    out[#out + 1] = by_name[name]
  end
  for _, name in ipairs(names) do
    -- The last one is who waits, but for `@a do x, @a after:a do y` it is there twice.
    if name ~= last or occurrences > 1 then
      add(name, "in this message")
    end
  end
  for _, task in ipairs(self._tasks) do
    if not task.bot and (last or task.name ~= own) then
      if not by_name[task.name] then
        add(task.name, one_line(status_block(task).text, 80))
      end
      table.insert(by_name[task.name].tasks, string.format("%s: %s", task.name, one_line(shown_text(task), 300)))
    end
  end
  return out
end

---@param outcome string
---@param detail string
---@param topic? string only tasks of this topic, and not those on hold or paused
---@param cause? huddle.GroupTask task whose failure is the reason
function Group:_drop_queued(outcome, detail, topic, cause)
  for _, task in ipairs(vim.list_slice(self._tasks)) do
    if task.state == "queued" and (not topic or (bot_key(task) == topic and not is_held(task) and not task.paused)) then
      task.dropped_for = cause and { cause } or nil
      self:_finish(task, outcome, detail)
    end
  end
end

---@param task huddle.GroupTask a running one
local function cancel_running(task)
  if task.member:is_busy() then
    task.member:cancel()
  elseif not task.sent then
    task.turn_outcome = "cancelled"
    task.member:stop()
  end
end

---@param task huddle.GroupTask
---@return boolean
local function is_cancelling(task)
  return task.state == "running" and (task.turn_outcome == "cancelled" or (task.member ~= nil and task.member.state == "cancelling"))
end

---Cancel one task. Tasks waiting for it are blocked until the user retries it.
---@param task huddle.GroupTask
---@return boolean cancelled false if the task is over
function Group:cancel_task(task)
  if task.state == "over" then
    return false
  end
  if task.state == "queued" then
    self:_finish(task, "cancelled", "Cancelled before it started")
    self:_cancel_awaited(task)
    self:_pump()
    self:_stop_idle()
  else
    cancel_running(task)
  end
  self:_emit("state")
  return true
end

---When the lead of a `/delegate` does not wait for its tasks any more, cancel those that are not over.
---@param task huddle.GroupTask one that is over now; nothing is done if it is not the turn that collects a round
function Group:_cancel_awaited(task)
  local mark = task.msg and task.msg.delegation
  for _, dep in ipairs(mark and mark.kind == "collect" and task.deps or {}) do
    if dep.state == "queued" then
      self:_finish(dep, "cancelled", "Cancelled before it started")
    elseif dep.state == "running" and not is_cancelling(dep) then
      cancel_running(dep)
    end
  end
end

---@param name string
---@return huddle.GroupTask[] turns in which this agent will collect the answers of tasks that it has handed out
function Group:_queued_collects(name)
  return vim.tbl_filter(function(task)
    local mark = task.msg and task.msg.delegation
    return mark ~= nil and mark.kind == "collect" and task.state == "queued" and task.name == name and not task.bot
  end, self._tasks)
end

---Cancel all unfinished steps of one workflow run.
---@param run_id string
---@return boolean cancelled false if the run has no unfinished steps
function Group:cancel_run(run_id)
  local queued, running = {}, {}
  for _, task in ipairs(self._tasks) do
    local mark = mark_of(task)
    if mark and mark.id == run_id then
      if task.state == "queued" then
        queued[#queued + 1] = task
      elseif task.state == "running" then
        running[#running + 1] = task
      end
    end
  end
  if #queued == 0 and #running == 0 then
    return false
  end
  for _, task in ipairs(queued) do
    self:_finish(task, "cancelled", "Cancelled before it started")
  end
  for _, task in ipairs(running) do
    if task.state == "running" and not is_cancelling(task) then
      cancel_running(task)
    end
  end
  self:_pump()
  self:_stop_idle()
  self:_emit("state")
  return true
end

---Cancel the latest unfinished task, or the latest unfinished workflow run as a whole.
---@return boolean cancelled false if there is nothing left to cancel
function Group:cancel_latest()
  for i = #self._tasks, 1, -1 do
    local task = self._tasks[i]
    if not is_cancelling(task) then
      local mark = mark_of(task)
      if mark then
        return self:cancel_run(mark.id)
      end
      return self:cancel_task(task)
    end
  end
  return false
end

---Agents with unfinished tasks, and those of each that `/cancel` cancels: the running ones, or else the next.
---@return { name: string, provider: string, status: string, text: string, tasks: huddle.GroupTask[] }[]
function Group:cancellable()
  local out, index = {}, {}
  for _, task in ipairs(self._tasks) do
    local key = task.bot or task.name
    local entry = index[key]
    if not entry or (task.state == "running" and entry.tasks[1].state ~= "running") then
      if not entry then
        entry = { name = task.name, key = key, internal = task.bot ~= nil or nil, provider = task.provider }
        index[key], out[#out + 1] = entry, entry
      end
      entry.tasks = { task }
      entry.status, entry.text = one_line(status_block(task).text, 80), one_line(shown_text(task), 300)
    elseif task.state == "running" then
      table.insert(entry.tasks, task)
    end
  end
  return out
end

---Find what the names after `/cancel` or `/remove` stand for.
---@generic T: { name: string, provider: string }
---@param verb "cancel"|"remove"|"retry"|"reset"|"focus"|"context"|"delegate"|"goal"
---@param text string names of topics or providers, or "all"
---@param open T[] what can be chosen
---@return T[]|"all"|nil found nil if one of the names is wrong, string? err
function Group:_pick_named(verb, text, open)
  local function choices(entries)
    local names = {}
    if verb == "delegate" or verb == "goal" then
      names, entries = self:delegate_choices(entries)
    end
    for _, entry in ipairs(entries) do
      names[#names + 1] = entry.name
    end
    return table.concat(vim.tbl_map(function(name) return "@" .. name end, names), ", ")
  end
  local list = vim.trim(text):gsub("，", ","):gsub("[%s,]+", ",")
  if list == "" then
    return nil, string.format("name the agent: /%s %s%s", verb, choices(open), is_everyone("all") and verb ~= "context" and verb ~= "delegate" and verb ~= "goal" and ", or all" or "")
  end
  local known = self:topic_names()
  for _, entry in ipairs(open) do
    if not vim.tbl_contains(known, entry.name) then
      known[#known + 1] = entry.name
    end
  end
  local parsed = M.parse_after_list(list, M.names_by_length(known))
  if #parsed.invalid > 0 or #parsed.names == 0 or parsed.len < #list then
    return nil, string.format("/%s takes only names, such as %s", verb, choices({ open[1] }))
  end
  local out = {}
  for _, name in ipairs(parsed.names) do
    if is_everyone(name) then
      return "all"
    end
    local is_provider = vim.tbl_contains(config.provider_names(), name)
    local found = vim.tbl_filter(function(entry)
      return is_provider and entry.provider == name or entry.name == name
    end, open)
    if #found == 0 then
      return nil, name .. ((verb == "cancel" or verb == "retry") and " has no task to " .. verb or " is not in this channel") .. "; there is " .. choices(open)
    elseif #found > 1 then
      local distinct = {}
      for _, entry in ipairs(found) do
        distinct[entry.name] = true
      end
      if vim.tbl_count(distinct) == 1 then
        return nil, string.format("there are several tasks of %s; %s one at the cursor or in /tasks, or use /%s all", name, verb, verb)
      end
      return nil, name .. " works in several topics; choose from " .. choices(found)
    elseif not vim.tbl_contains(out, found[1]) then
      out[#out + 1] = found[1]
    end
  end
  return out
end

---Tasks by topic, as `/retry` chooses from them.
---@param tasks huddle.GroupTask[]
---@return { name: string, key: string, internal?: boolean, provider: string, status: string, text: string, tasks: huddle.GroupTask[] }[]
local function by_topic(tasks)
  local out, index = {}, {}
  for _, task in ipairs(tasks) do
    local key = task.bot or task.name
    local entry = index[key]
    if not entry then
      entry = { name = task.name, key = key, internal = task.bot ~= nil or nil, provider = task.provider, status = one_line(status_block(task).text, 80), text = one_line(shown_text(task), 300), tasks = {} }
      index[key], out[#out + 1] = entry, entry
    end
    table.insert(entry.tasks, task)
  end
  return out
end

---@param task huddle.GroupTask
---@return huddle.GroupTask task the one that has taken its place, or itself
local function latest(task)
  while task.resumed_by do
    task = task.resumed_by
  end
  return task
end

---Whether a task that did not finish can be given to its agent again.
---@param task huddle.GroupTask
---@return boolean, string? reason why not
function Group:can_retry(task)
  local name, msg = task.name, task.msg
  if task.summary_of then
    if #self:_retryable_of_run(task.summary_of) == 0 then
      return false, "no step of the workflow " .. name .. " can be retried"
    end
    return true
  end
  if task.state ~= "over" then
    return false, "the task of " .. name .. " is not over yet"
  elseif task.outcome == "done" then
    return false, "the task of " .. name .. " is done; send a new message to go on"
  elseif task.outcome == "skipped" then
    return false, "the workflow did not need this step of " .. name .. "; send a new message to run it anyway"
  elseif task.resumed_by then
    return false, name .. " has gone on with a later message or attempt"
  elseif task.gone then
    return false, "the task of " .. name .. " is gone, because the agent was removed or the message withdrawn"
  elseif not msg then
    return false, "this answer of " .. name .. " is from an earlier run; send a new message"
  elseif msg.recalled or task.recalled then
    return false, "the message for " .. name .. " was recalled"
  elseif task.command then
    return false, "run " .. task.command .. " again instead"
  elseif not self:_bot(bot_key(task)) then
    return false, name .. " was removed from this channel"
  elseif not is_mentioned(task) then
    return false, "the message does not mention " .. name .. " any more"
  end
  if not task.bot then
    for i = 1, self._since[name] or 0 do
      if self.messages[i] == msg then
        return false, "the " .. name .. " that had this task was removed from this channel"
      end
    end
  end
  return true
end

---@param run_id string
---@return huddle.GroupTask[] steps of a run that did not finish or are paused
function Group:_retryable_of_run(run_id)
  return vim.tbl_filter(function(task)
    return task.msg ~= nil and task.msg.workflow ~= nil and task.msg.workflow.id == run_id
  end, vim.list_extend(self:paused_tasks(), self:retryable()))
end

---Whether later steps of the workflow have gone on without a step that failed. Then a retry would come too late.
---@param task huddle.GroupTask
---@return boolean
function Group:_went_on_without(task)
  if task.msg and task.msg.delegation and self:_lead_went_on(task.msg.delegation) then
    return true
  end
  local mark = task.msg and task.msg.workflow
  local steps = {}
  for _, step in ipairs(mark and mark.tolerated_by or {}) do
    steps[step] = true
  end
  if next(steps) == nil then
    return false
  end
  local uids = {}
  for _, msg in ipairs(self.messages) do
    local other = msg.workflow
    if other and other.id == mark.id and steps[other.step] and msg.uid then
      uids[msg.uid] = true
    elseif is_answer(msg) and uids[msg.reply_to] then
      return true
    end
  end
  return vim.iter(self._tasks):any(function(other)
    return other.msg.uid ~= nil and uids[other.msg.uid] and other.state == "running"
  end)
end

---Whether nobody waits for a task of a `/delegate` any more, so that it makes no sense to run it again on its own.
---@param mark huddle.Delegation
---@return boolean
function Group:_lead_went_on(mark)
  if mark.kind ~= "work" and mark.kind ~= "check" then
    return false
  end
  local collect
  for i, msg in ipairs(self.messages) do
    local other = msg.delegation
    if other and other.id == mark.id and other.kind == "collect" and other.round == mark.round then
      collect = i > (self._since[mark.lead] or 0) and msg or nil
    end
  end
  return not collect or self:_count_answers(collect.uid) > 0 or vim.iter(self._items):any(function(item)
    local task = item.task
    return task ~= nil and task.sent == true and (task.msg == collect or vim.tbl_contains(task.joined or {}, collect))
  end)
end

---The tasks that did not finish, except those whose agent has worked on a later message since, unless others are
---blocked by them.
---@return huddle.GroupTask[] oldest first
function Group:retryable()
  local out, went_on, blocking = {}, {}, {}
  for _, task in ipairs(self._tasks) do
    for _, dep in ipairs(cancelled_deps(task)) do
      blocking[dep] = true
    end
  end
  -- By message, not by place in the transcript: answers from the log are shown in the order they came, which can be
  -- below a later message.
  local number = {}
  for i, msg in ipairs(self.messages) do
    number[msg] = i
    if msg.uid then
      number[msg.uid] = i
    end
  end
  local function number_of(task)
    local answer = task.result
    return number[task.msg] or (answer and (number[answer.reply_to] or number[answer])) or 0
  end
  local thread_went_on = {} -- the same by thread
  for _, item in ipairs(self._items) do
    local task = item.task
    local ran = task and (task.sent or task.outcome == "done" or (task.result ~= nil and not task.result.status_reply))
    if task and not task.summary_of and not task.retried and ran then
      local key = task.bot or task.name
      went_on[key] = math.max(went_on[key] or 0, number_of(task))
      thread_went_on[bot_key(task)] = math.max(thread_went_on[bot_key(task)] or 0, number_of(task))
    end
  end
  local again = {} -- by thread: message of a task below that has run
  for i = #self._items, 1, -1 do
    local task = self._items[i].task
    if task and not task.summary_of and not task.retried then
      local key = bot_key(task)
      -- A `/delegate` goes on also if its agents have done something else since.
      local later = task.msg and task.msg.delegation and thread_went_on[key] or went_on[task.bot or task.name] or 0
      local is_last = later <= number_of(task) and (not task.msg or again[key] ~= task.msg)
      if (blocking[task] or is_last) and self:can_retry(task) and not self:_went_on_without(task) then
        table.insert(out, 1, task)
      end
      -- An answer from the log has no message here. If it is to the same one, it is of an earlier attempt.
      local ran = task.sent or task.outcome == "done" or (task.result ~= nil and not task.result.status_reply)
      if task.msg and ran then
        again[key] = task.msg
      end
    end
  end
  return out
end

---Give tasks that did not finish to their agents again, together with what they wait for if that did not finish either,
---and with what was dropped because of them. Each gets a new entry below the old one.
---@param list huddle.GroupTask[]
---@return boolean, string? err nothing is retried then
function Group:retry(list)
  local chosen = {}
  local function take(task)
    if chosen[task] then
      return true
    end
    local ok, err = self:can_retry(task)
    if not ok then
      return false, err
    end
    chosen[task] = true
    for _, dep in ipairs(task.deps) do
      dep = latest(dep)
      if dep.state == "over" and not lets_pass(dep) and not tolerates(task, dep) then
        ok, err = take(dep)
        if not ok then
          return false, string.format("%s waits for %s, but %s. Send %s a new message instead", task.name, dep.name, err, task.name)
        end
      end
    end
    return true
  end
  for _, task in ipairs(list) do
    local ok, err = take(task)
    if not ok then
      return false, err
    end
  end
  if next(chosen) == nil then
    return false, "there is no task to retry"
  end

  local function will_run(dep)
    dep = latest(dep)
    return chosen[dep] or dep.state ~= "over" or lets_pass(dep)
  end
  local function can_run(task)
    return vim.iter(task.deps):all(function(dep)
      return will_run(dep) or tolerates(task, latest(dep))
    end)
  end
  local dropped = vim.tbl_filter(function(task)
    return task.outcome == "dropped" and #(task.dropped_for or {}) > 0
  end, self:retryable())
  local found = true
  while found do
    found = false
    for _, task in ipairs(dropped) do
      if not chosen[task] and vim.iter(task.dropped_for):all(will_run) and can_run(task) then
        chosen[task], found = true, true
      end
    end
  end

  local renewed, items = {}, {} -- renewed: old and new tasks, in the order they are shown
  for _, item in ipairs(self._items) do
    local old = item.task
    if old and chosen[old] then
      if old.msg.workflow then
        self._runs[old.msg.workflow.id], self._run_again[old.msg.workflow.id] = true, true
      end
      local new = {
        id = self:_next_block_id(),
        name = old.name,
        thread = old.thread,
        part = old.part,
        bot = old.bot,
        provider = old.provider,
        msg = old.msg,
        state = "queued",
        deps = old.deps,
        refs = vim.tbl_filter(function(ref)
          return not ref.recalled
        end, old.refs or {}),
        mention = old.mention,
        after = old.after,
        joined = old.joined,
        retry = old.sent and old.outcome or old.retry,
      }
      renewed[#renewed + 1] = { old, new }
      old.resumed_by, old.retried = new, true
      if old.sent or old.output then
        old.detail = old.detail .. " · tried again below"
        items[#items + 1] = item
      end
      items[#items + 1] = { task = new }
    else
      items[#items + 1] = item
    end
  end
  self._items = items
  local function renew(task)
    local deps, changed = {}, false
    for _, dep in ipairs(task.deps) do
      local now = latest(dep)
      changed = changed or now ~= dep
      if not vim.tbl_contains(deps, now) then
        deps[#deps + 1] = now
      end
    end
    task.deps = deps
    return changed
  end
  for _, task in ipairs(self._tasks) do
    if renew(task) then
      -- It was blocked by one that is tried again.
      task.paused = nil
    end
  end
  for _, pair in ipairs(renewed) do
    local new = pair[2]
    renew(new)
    self._tasks[#self._tasks + 1] = new
  end
  self:_pump()
  self:_emit("prompt")
  return true
end

---Retry everything that the user did not cancel.
---@param tasks huddle.GroupTask[]
---@return boolean, string?
function Group:_retry_all(tasks)
  -- What the user cancelled runs again only by name, also if others wait for it. These and those that wait for a
  -- removed agent must not keep the rest from running.
  local cancelled = {}
  local function is_possible(task)
    if task.outcome == "cancelled" then
      cancelled[task.name] = true
      return false
    end
    return self:can_retry(task) and vim.iter(task.deps):all(function(dep)
      dep = latest(dep)
      return dep.state ~= "over" or lets_pass(dep) or tolerates(task, dep) or is_possible(dep)
    end)
  end
  local left = {}
  tasks = vim.tbl_filter(function(task)
    if is_possible(task) then
      return true
    elseif task.outcome ~= "cancelled" and not vim.tbl_contains(left, task.name) then
      left[#left + 1] = task.name
    end
    return false
  end, tasks)
  if #tasks == 0 then
    return false, "nothing can be retried except what you cancelled or what waits for a removed agent; name an agent"
  end
  local ok, err = self:retry(tasks)
  if ok and #left > 0 then
    local names = vim.tbl_keys(cancelled)
    table.sort(names)
    util.notify(string.format("not retried: %s, waiting for %s", table.concat(left, ", "), #names > 0 and table.concat(names, ", ") .. ", which you cancelled; /retry " .. table.concat(names, ",") .. " runs it again" or "a removed agent"))
  end
  return ok, err
end

---Run `/retry` with the names that follow it: paused tasks go on, and those that did not finish are tried again. Without
---names, this is everything that the user did not cancel.
---@param text string names of topics or providers, or "all"
---@return boolean, string?
function Group:retry_named(text)
  local choices = self:retry_choices()
  if #choices == 0 then
    return false, "there is no task to retry"
  end
  local found, err = self:_pick_named("retry", vim.trim(text) == "" and "all" or text, choices)
  if not found then
    return false, err
  end
  local paused, failed = {}, {}
  for _, entry in ipairs(found == "all" and choices or found) do
    for _, task in ipairs(entry.tasks) do
      table.insert(task.paused and paused or failed, task)
    end
  end
  -- The failed ones first, so that a paused task does not start before what it waits for is there again.
  local ok = true
  if #failed > 0 then
    if found == "all" then
      ok, err = self:_retry_all(failed)
    else
      ok, err = self:retry(failed)
    end
    if not ok and (found ~= "all" or #paused == 0) then
      return false, err
    end
  end
  paused = vim.tbl_filter(function(task)
    return task.paused ~= nil
  end, paused)
  if #paused > 0 then
    return self:resume(paused)
  end
  return true
end

---@return huddle.GroupTask[] tasks of an earlier run that wait for the user
function Group:paused_tasks()
  return vim.tbl_filter(function(task)
    return task.paused ~= nil
  end, self._tasks)
end

---Go on with paused tasks, and with the paused ones that wait for them or that they wait for.
---@param list huddle.GroupTask[]
---@return boolean, string?
function Group:resume(list)
  local chosen, open = {}, {}
  for _, task in ipairs(list) do
    chosen[task] = task.paused ~= nil or nil
  end
  if next(chosen) == nil then
    return false, "there is no paused task"
  end
  open = self:paused_tasks()
  local found = true
  while found do
    found = false
    for _, task in ipairs(open) do
      for _, dep in ipairs(task.deps) do
        if dep.paused and (chosen[task] ~= nil) ~= (chosen[dep] ~= nil) then
          chosen[task], chosen[dep], found = true, true, true
        end
      end
    end
  end
  for task in pairs(chosen) do
    task.paused = nil
    if task.msg.workflow then
      self._run_again[task.msg.workflow.id] = true
    end
  end
  self:_pump()
  self:_emit("prompt")
  return true
end

---Retry or resume unfinished steps of one workflow run.
---@param run_id string
---@return boolean, string?
function Group:retry_or_resume_run(run_id)
  local list = self:_retryable_of_run(run_id)
  local failed = vim.tbl_filter(function(step)
    return not step.paused
  end, list)
  if #list == 0 then
    return false, "nothing to retry in this workflow"
  end
  if #failed > 0 then
    local ok, err = self:retry(failed)
    if not ok then
      return false, err
    end
  end
  local paused = vim.tbl_filter(function(step)
    return step.paused ~= nil
  end, list)
  if #paused > 0 then
    return self:resume(paused)
  end
  return true
end

---@param task huddle.GroupTask
---@return boolean, string?
function Group:retry_or_resume(task)
  if task.summary_of then
    if #self:_retryable_of_run(task.summary_of) == 0 then
      return self:can_retry(task)
    end
    return self:retry_or_resume_run(task.summary_of)
  elseif task.paused then
    return self:resume({ task })
  end
  return self:retry({ task })
end

---What the names after `/retry` can be.
---@return { name: string, provider: string, status: string, text: string, tasks: huddle.GroupTask[] }[]
function Group:retry_choices()
  return by_topic(vim.list_extend(self:paused_tasks(), self:retryable()))
end

local TASK_ORDER = { permission = 1, running = 2, blocked = 3, paused = 4, queued = 5 }

---For the task panel: the tasks that are not over, those that did not finish and can be retried, and then the agents
---that have neither, with the task of their last answer if there is one.
---@return { name: string, agent: string, task?: huddle.GroupTask, status: string, text: string, title: string, deps: string, spent: string, retryable: boolean }[]
function Group:task_list()
  local out, agents, busy = {}, self:agent_list(), {}
  local labels = {}
  for _, agent in ipairs(agents) do
    local provider = not has_provider_name(agent.name) and agent.provider or nil
    labels[agent.name] = table.concat({ provider or agent.options, provider and agent.options }, " · ")
  end
  local function agent_label(task)
    local bot = task.bot and self._workflow_bots[task.bot]
    if bot then
      local opts = M.options_label(bot.options)
      return table.concat(vim.tbl_filter(function(part)
        return part ~= nil and part ~= ""
      end, { bot.workflow and ("workflow " .. bot.workflow) or "workflow", task.provider, opts }), " · ")
    end
    return labels[task.name] or ""
  end
  local function add(task, retryable)
    local key = task.bot or task.name
    local blk = status_block(task)
    out[#out + 1] = {
      name = task.name,
      internal = task.bot ~= nil or nil,
      agent = agent_label(task),
      task = task,
      status = task.state == "running" and task.member.pending_permissions[1] and "permission" or blk.status,
      text = one_line(blk.text, 200),
      title = one_line(shown_text(task), 200),
      deps = task_names(task.deps),
      spent = util.usage_label(not busy[key] and self._spent[key] or nil, true),
      retryable = retryable,
      index = #out,
    }
    busy[key] = true
  end
  for _, task in ipairs(self._tasks) do
    add(task, false)
  end
  for _, task in ipairs(self:retryable()) do
    add(task, true)
  end
  table.sort(out, function(a, b)
    local left, right = TASK_ORDER[a.status] or 9, TASK_ORDER[b.status] or 9
    if left ~= right then
      return left < right
    end
    return a.index < b.index
  end)
  local answered = {}
  for _, item in ipairs(self._items) do
    if item.task and item.task.reply_id then
      answered[item.task.reply_id] = item.task
    end
  end
  for _, agent in ipairs(agents) do
    if not busy[agent.name] then
      out[#out + 1] = {
        name = agent.name,
        agent = labels[agent.name],
        task = answered[agent.last_id or 0],
        status = "idle",
        text = agent.last_id and ("last answer #r" .. agent.last_id) or "no answer yet",
        title = agent.title,
        deps = "",
        spent = util.usage_label(self._spent[agent.name], true),
        retryable = false,
      }
    end
  end
  return out
end

---The tasks to save: those that are not over, those that can be retried, and what these depend on. Messages are not
---copied, so that a recalled text is not left here.
---@return table[]
function Group:_tasks_to_save()
  local list, index, out = {}, {}, {}
  local function add(task)
    if not index[task] then
      list[#list + 1] = task
      index[task] = #list
    end
    return index[task]
  end
  local function add_all(tasks)
    local ids = {}
    for _, task in ipairs(tasks or {}) do
      ids[#ids + 1] = add(latest(task))
    end
    return ids
  end
  local pending = {}
  for _, task in ipairs(self._tasks) do
    if not task.command then
      add(task)
      if task.msg and not task.bot then
        pending[task.msg] = true
      end
    end
  end
  -- An edit must also match finished steps that no other step waits for.
  if next(pending) then
    for _, item in ipairs(self._items) do
      local task = item.task
      if task and pending[task.msg] and task.state == "over" and not task.retried and is_mentioned(task) then
        add(task)
      end
    end
  end
  for _, task in ipairs(self:retryable()) do
    if task.outcome ~= "cancelled" then
      add(task)
    end
  end
  local i = 1
  while list[i] do
    local task = list[i]
    local open = task.state ~= "over"
    local entry = {
      name = task.name,
      thread = task.thread,
      part = task.part,
      mention = task.mention,
      bot = task.bot,
      provider = task.provider,
      msg = task.msg and task.msg.uid,
      state = task.state,
      outcome = task.outcome,
      reply_id = task.result and message_key(task.result),
    }
    if task.outcome ~= "done" and (task.command or task.gone) then
      -- Only what waits for it is saved. The command that wanted its answer is not there after a restart.
      entry = { name = task.name, thread = task.thread, bot = task.bot, provider = task.provider, state = "over", outcome = "dropped" }
    elseif open or task.outcome ~= "done" then
      if open and task.bot and task.msg then
        entry.answers = self:_count_answers(task.msg.uid)
      end
      entry.detail, entry.after = task.detail, task.after
      entry.sent, entry.retry, entry.paused, entry.took, entry.ended_at = task.sent, task.retry, task.paused, task.took, task.ended_at
      entry.refs = vim.tbl_map(message_key, task.refs or {})
      entry.joined = vim.tbl_map(message_key, task.joined or {})
      entry.deps, entry.dropped_for = add_all(task.deps), add_all(task.dropped_for)
      local key, member = bot_key(task), task.member
      if open and task.sent and member and member.session_id and self.members[key] == member and not self._stale[key] then
        -- The log only knows the sessions of answers.
        local refs, read_msgs = self:_read_by(key)
        entry.session = { name = key, id = member.session_id, read = self._read[key], refs = refs, read_msgs = read_msgs }
      end
    end
    out[i] = entry
    i = i + 1
  end
  return out
end

---Save the tasks if they have changed. After close() the file stays as it was, so that they can be resumed.
function Group:_save_tasks()
  if self._closed or self._foreign_tasks or vim.v.exiting ~= vim.NIL then
    return
  end
  local tasks = self:_tasks_to_save()
  local text = #tasks > 0 and vim.json.encode(tasks) or ""
  if text == self._saved_tasks then
    return
  end
  local path = task_store.path(self:path())
  local ok, foreign = task_store.save(path, tasks, self._last_id)
  if ok then
    self._saved_tasks = text
  elseif not self._tasks_unsaved then
    self._tasks_unsaved = true
    self:add_notice("warn", foreign and "This channel is also open in another Neovim, which saves its tasks. Tasks of this one cannot be resumed after a restart"
      or "Tasks are not being saved to " .. path .. ", so they cannot be resumed after a restart")
  end
end

---Take over the tasks that an earlier run has saved. Those that were not over are paused.
function Group:_restore_tasks()
  local data, foreign, kept = task_store.load(task_store.path(self:path()))
  if kept then
    self._items[#self._items + 1] = {
      block = {
        id = self:_next_block_id(),
        kind = "notice",
        level = "warn",
        text = "The unfinished tasks could not be read, so they cannot be continued with /retry; send them again if you need them. The file is kept as " .. kept,
      },
    }
  end
  if not data then
    return
  elseif foreign then
    self._items[#self._items + 1] = {
      block = {
        id = self:_next_block_id(),
        kind = "notice",
        level = "warn",
        text = "This channel is also open in another Neovim, which is working on its tasks. Close it there before you use it here: answers could get the same id, and tasks of this one are not saved",
      },
    }
    self._foreign_tasks = true
    return
  end
  local by_key, shown = {}, {}
  for _, msg in ipairs(self.messages) do
    if message_key(msg) then
      by_key[message_key(msg)] = msg
    end
  end
  for _, item in ipairs(self._items) do
    if item.task then
      shown[message_key(item.task.result)] = item.task
    end
  end
  local function messages_of(keys)
    local out = {}
    for _, key in ipairs(type(keys) == "table" and keys or {}) do
      if by_key[key] and not by_key[key].recalled then
        out[#out + 1] = by_key[key]
      end
    end
    return out
  end
  -- The answer may have been saved just before Neovim ended.
  local function answer_since(entry)
    local count = 0
    for _, msg in ipairs(self.messages) do
      if is_answer(msg) and msg.from == entry.name and msg.thread == entry.thread and entry.msg and (msg.reply_to == entry.msg or vim.tbl_contains(msg.also_reply_to or {}, entry.msg)) then
        count = count + 1
        -- Steps of a workflow have no number, so those that were there already are counted.
        if msg.id and msg.id > (data.last_id or 0) or msg.step_id and count > (tonumber(entry.answers) or 0) then
          return message_key(msg)
        end
      end
    end
  end

  local tasks, names, sessions = {}, {}, {}
  for i, entry in ipairs(data.tasks) do
    local msg = by_key[entry.msg or ""]
    local bot_id = type(entry.bot) == "string" and entry.bot or (msg and msg.workflow and workflow_bot_key(msg.workflow.id, entry.name)) or nil
    local bot = self:_bot(bot_id or entry.thread or entry.name)
    local open = entry.state ~= "over"
    local answered = open and answer_since(entry)
    if answered then
      -- It can be retried if that answer is of a turn that did not finish.
      open = false
      entry.state, entry.reply_id, entry.outcome = "over", answered, shown[answered].outcome
      if msg and msg.workflow and not msg.recalled then
        local id = msg.workflow.id
        local summary = self:_run_result(id)
        if not summary or summary.result_step ~= answered then
          self._runs[id], self._run_again[id] = true, true
        end
      end
    end
    if entry.state == "over" and entry.outcome == "done" then
      local task = shown[entry.reply_id] or { name = entry.name, thread = entry.thread, bot = bot_id, provider = entry.provider, state = "over", outcome = "done", deps = {} }
      tasks[i] = task
      if msg and not msg.recalled and not bot_id then
        task.msg, task.mention, task.sent, task.part = msg, entry.mention or entry.name, true, entry.part
      end
    elseif msg and not msg.recalled and bot and bot.provider == entry.provider then
      local known = entry.reply_id and shown[entry.reply_id]
      local task = known or { id = self:_next_block_id(), name = entry.name, thread = entry.thread, bot = bot_id, provider = entry.provider }
      tasks[i] = task
      task.msg, task.mention, task.sent, task.part = msg, entry.mention, entry.sent, entry.part
      task.after = entry.after or {}
      task.refs, task.joined = messages_of(entry.refs), entry.joined and #entry.joined > 0 and messages_of(entry.joined) or nil
      task.retry = entry.retry
      if msg.workflow and entry.outcome ~= "skipped" then
        self._runs[msg.workflow.id] = true
      end
      if open then
        task.state = "queued"
        task.paused = entry.paused or (entry.state == "running" and "running" or "queued")
        if entry.sent then
          task.retry, task.sent = "interrupted", nil
        end
        self._tasks[#self._tasks + 1] = task
        if not vim.tbl_contains(names, task.name) then
          names[#names + 1] = task.name
        end
        if entry.session then
          sessions[#sessions + 1] = entry.session
        end
      else
        task.state, task.outcome, task.detail = "over", entry.outcome, entry.detail or task.detail
        task.took, task.ended_at = entry.took or task.took, entry.ended_at or task.ended_at
      end
      if not known then
        local at = #self._items
        for n, item in ipairs(self._items) do
          if item.msg == msg or (item.task and item.task.msg == msg) then
            at = n
          end
        end
        table.insert(self._items, at + 1, { task = task })
      end
    else
      -- Its agent was removed, or its message is gone. What waits for it must not run as if it had been done.
      tasks[i] = { name = entry.name, thread = entry.thread, provider = entry.provider, state = "over", outcome = "dropped", deps = {}, gone = true }
    end
  end
  for i, entry in ipairs(data.tasks) do
    local task = tasks[i]
    if task and task.msg then
      local function tasks_of(ids)
        local out = {}
        for _, id in ipairs(ids or {}) do
          out[#out + 1] = tasks[id]
        end
        return out
      end
      task.deps, task.dropped_for = tasks_of(entry.deps), tasks_of(entry.dropped_for)
    end
  end
  for _, session in ipairs(sessions) do
    self:_restore_session(session)
    -- The tasks may be cancelled, or the channel closed again, before the session goes on.
    self:_record_session(session.name, session.id)
  end
  if #names > 0 then
    self._items[#self._items + 1] = {
      for_paused = true,
      block = {
        id = self:_next_block_id(),
        kind = "notice",
        level = "warn",
        text = string.format("Not finished when Neovim was closed: %s. /retry continues, /cancel all gives up, /tasks shows them", table.concat(names, ", ")),
      },
    }
  end
end

---@return huddle.GroupMessage[] what the user has pinned, oldest first
function Group:pins()
  return vim.tbl_filter(function(msg)
    return msg.pinned == true and not msg.recalled
  end, self.messages)
end

---@param more string[] texts to pin
---@return string? err
function Group:_check_pin_size(more)
  local size = 0
  for _, msg in ipairs(self:pins()) do
    size = size + #msg.text
  end
  for _, text in ipairs(more) do
    size = size + #text
  end
  if size > M.MAX_PIN_BYTES then
    return string.format("pinned messages are in every prompt, so together they can have only %d bytes; this would be %d. /unpin others, or pin a summary", M.MAX_PIN_BYTES, size)
  end
end

---Pin or unpin messages. Nothing changes if it cannot be saved.
---@param list huddle.GroupMessage[]
---@param pinned boolean
---@return boolean, string?
function Group:set_pinned(list, pinned)
  local todo = vim.tbl_filter(function(msg)
    return not msg.recalled and (msg.pinned == true) ~= pinned
  end, list)
  if #todo == 0 then
    return false, pinned and "this is pinned already" or "this is not pinned"
  end
  local err = pinned and self:_check_pin_size(vim.tbl_map(function(msg)
    return msg.text
  end, todo))
  if err then
    return false, err
  end
  for _, msg in ipairs(todo) do
    local before = msg.pinned
    msg.pinned = pinned
    self:_record_edit(msg)
    if self._saved[msg] ~= encode_message(msg) then
      msg.pinned = before
      self:_emit("state")
      return false, "could not save this to " .. self:path()
    end
  end
  self:_emit("state")
  return true
end

---Add a note that is pinned. Names in it call nobody.
---@param text string
---@param kept? boolean it was pinned before the channel was cleared
---@return boolean, string?
function Group:pin_text(text, kept)
  local err = self:_check_pin_size({ text })
  if err then
    return false, err
  end
  local msg = { from = "user", text = text, pinned = true, kept = kept }
  self:_show_message(msg)
  self:_record(msg)
  self:_emit("prompt")
  return true
end

---Pin the messages that were pinned before the channel was cleared.
---@param pins huddle.GroupMessage[]
function Group:keep_pins(pins)
  for _, msg in ipairs(pins) do
    local text = msg.from == "user" and msg.text or string.format("%s wrote before the chat was cleared:\n\n%s", msg.from, msg.text)
    local ok, err = self:pin_text(text, true)
    if not ok then
      util.notify("not pinned any more: " .. tostring(err), vim.log.levels.WARN)
    end
  end
end

---@param text string
---@return huddle.GroupMessage[]? list nil if there is something else than ids in it, or one is wrong, string? err
function Group:_answers_named(text)
  local list = {}
  for word in text:gsub("，", ","):gmatch("[^%s,]+") do
    local id = word:match("^#r(%d+)$")
    if not id then
      return nil
    end
    local msg = self:_answer(tonumber(id))
    if not msg or msg.recalled then
      return nil, msg and string.format("the answer #r%s was recalled", id) or "there is no answer #r" .. id
    end
    list[#list + 1] = msg
  end
  return list
end

---Run `/pin` with what follows it: ids of answers, or else the text of a new note.
---@param text string
---@return boolean, string?
function Group:pin_named(text)
  local list, err = self:_answers_named(text)
  if err then
    return false, err
  elseif list then
    return self:set_pinned(list, true)
  end
  return self:pin_text(vim.trim(text))
end

---Run `/unpin` with what follows it.
---@param text string ids of answers, or "all"
---@return boolean, string?
function Group:unpin_named(text)
  if #self:pins() == 0 then
    return false, "nothing is pinned"
  elseif vim.trim(text):lower() == "all" then
    return self:set_pinned(self:pins(), false)
  end
  local list, err = self:_answers_named(text)
  if not list then
    return false, err or "/unpin takes ids of answers, such as #r3, or all; use it alone to choose"
  end
  return self:set_pinned(list, false)
end

---@param pinned boolean
---@return { msg: huddle.GroupMessage, label: string }[] what `/unpin` offers, or else `/pin`; newest first
function Group:pinnable(pinned)
  return vim.tbl_filter(function(item)
    -- The request for a workflow is the message to its first agent. Its result can be pinned.
    return not item.msg.workflow and (item.msg.pinned == true) == pinned
  end, self:recallable())
end

---Run `/cancel` with the names that follow it. Nothing is cancelled if one of them is wrong.
---@param text string names of topics or providers, or "all"
---@return boolean, string?
function Group:cancel_named(text)
  local open = self:cancellable()
  if #open == 0 then
    return false, "there is no task to cancel"
  end
  local found, err = self:_pick_named("cancel", text, open)
  if not found then
    return false, err
  elseif found == "all" then
    self:cancel()
    return true
  end
  for _, entry in ipairs(found) do
    -- Also if the agent works on something else now: without this, there would be no way to stop what it leads.
    local collects = not entry.internal and self:_queued_collects(entry.name) or {}
    for _, task in ipairs(vim.list_extend(vim.list_slice(entry.tasks), collects)) do
      self:cancel_task(task)
    end
  end
  return true
end

---Run `/remove` with the names that follow it: end the sessions of these topics, cancel their tasks, and take them out
---of the channel. Their messages stay. Nothing is removed if one of the names is wrong.
---@param text string names of topics or providers, or "all"
---@return boolean, string?
function Group:remove_named(text)
  local roster = self:roster()
  if #roster == 0 then
    return false, "there is no agent in this channel to remove"
  end
  local found, err = self:_pick_named("remove", text, roster)
  if not found then
    return false, err
  end
  local names = vim.tbl_map(function(topic)
    return topic.name
  end, found == "all" and roster or found)
  for _, name in ipairs(names) do
    -- "dropped", since nobody can continue the task: what waits for it is dropped too, and not blocked.
    for _, task in ipairs(self._tasks) do
      for _, dep in ipairs(cancelled_deps(task)) do
        dep.outcome = (not dep.bot and dep.name == name) and "dropped" or dep.outcome
      end
    end
    local collects = self:_queued_collects(name)
    for _, task in ipairs(vim.list_slice(self._tasks)) do
      if not task.bot and task.name == name then
        self:_finish(task, "dropped", "Cancelled: " .. name .. " was removed")
      end
    end
    for _, task in ipairs(collects) do
      self:_cancel_awaited(task)
    end
    self:_end_sessions(name)
  end
  local msg = { from = "user", text = "/remove " .. table.concat(names, ","), removed = names }
  self:_show_message(msg)
  self:_record(msg)
  for _, name in ipairs(names) do
    self:_forget_topic(name, #self.messages)
  end
  -- Tasks that were dropped before cannot be retried any more.
  for _, item in ipairs(self._items) do
    local task = item.task
    if task and task.outcome == "dropped" and task.dropped_for and self.topics[task.name] and not task.recalled then
      local failed = vim.tbl_filter(function(dep)
        dep = latest(dep)
        return dep.state == "over" and dep.outcome ~= "done"
      end, task.deps)
      if vim.iter(failed):any(function(dep)
        return vim.tbl_contains(names, dep.name)
      end) then
        task.detail = self:_dropped_detail(failed)
        if task.result and task.result.status_reply then
          task.output = task.detail
          task.result.text = task.detail
          self:_record_edit(task.result)
        end
      end
    end
  end
  self:_pump()
  self:_emit("state")
  return true
end

---Run `/reset` with the names that follow it: these agents go on in new sessions that do not get their earlier messages.
---Their roles and options stay, and so do their answers in the channel.
---@param text string names of topics or providers, or "all"
---@return boolean, string?
function Group:reset_named(text)
  local roster = self:roster()
  if #roster == 0 then
    return false, "there is no agent in this channel"
  end
  local found, err = self:_pick_named("reset", text, roster)
  if not found then
    return false, err
  end
  local names, keys = {}, {}
  for i, topic in ipairs(found == "all" and roster or found) do
    names[i] = topic.name
    if #self:_running_of(topic.name) > 0 then
      return false, string.format("%s is working; wait, or stop it with /cancel %s", topic.name, topic.name)
    end
    local threads = self:_threads_of(topic.name)
    -- Without a task it has no thread yet. The first one will have its name.
    vim.list_extend(keys, #threads > 0 and threads or { topic.name })
  end
  return self:_reset_threads(keys, "/reset " .. table.concat(names, ","))
end

---Let one session of an agent start again, as `/clear` does in its log.
---@param key string thread
---@return boolean, string?
function Group:reset_thread(key)
  if self._running[key] then
    local name = self._threads[key]
    return false, string.format("%s is working; wait, or stop it with /cancel %s", name, name)
  end
  return self:_reset_threads({ key }, "/reset " .. self._threads[key])
end

---@param keys string[] threads that are not working
---@param text string of the message about it
---@return boolean, string?
function Group:_reset_threads(keys, text)
  -- Before anything is stopped, so that all of them are reset or none.
  local resolved, err = {}, nil
  for _, key in ipairs(keys) do
    local name = self._threads[key]
    if self.members[key] then
      resolved[key], err = self:_resolve_member(key, self.topics[name].provider)
      if not resolved[key] then
        return false, string.format("%s cannot start a new session, so nothing was reset: %s", name, err)
      end
    end
  end
  for _, key in ipairs(keys) do
    self:_reset_session(key)
    if resolved[key] then
      self:_create_member(key, self.topics[self._threads[key]].provider, resolved[key], true)
    end
  end
  local msg = { from = "user", text = text, fresh = keys }
  self:_show_message(msg)
  self:_record(msg)
  for _, key in ipairs(keys) do
    self._context_from[key] = #self.messages
  end
  self:_emit("state")
  return true
end

---Whether a session of an agent, or the next one of its threads, knows anything from before.
---@param name string
---@return boolean
function Group:has_context(name)
  return vim.iter(self:_threads_of(name)):any(function(key)
    return vim.iter(ipairs(self.messages)):any(function(i, msg)
      return i > self:_context_start(key) and (self:_is_for(msg, key) or self:_is_answer_of(msg, key))
    end)
  end)
end

---Find the one agent that a command is about.
---@param verb "focus"|"context"|"delegate"|"goal"
---@param text string
---@return string? name "all" if the user wrote that, string? err
function Group:one_named(verb, text)
  local roster = self:roster()
  if #roster == 0 then
    return nil, "there is no agent in this channel"
  end
  local found, err = self:_pick_named(verb, text, roster)
  if not found or found == "all" then
    return found, err
  elseif #found > 1 then
    return nil, "/" .. verb .. " takes one agent"
  end
  return found[1].name
end

---What the next prompt of an agent will have: that of its next queued task, or else of a message that is not written yet.
---@param name string
---@return { prompt: string, facts: string[] }
function Group:preview_context(name)
  local topic, task = self.topics[name], nil
  for _, other in ipairs(self._tasks) do
    if not other.bot and other.name == name and other.state == "queued" then
      task = task or other
    end
  end
  local queued = task ~= nil
  -- A new message has a new thread.
  local new = self:_new_thread(name)
  task = task or { name = name, thread = new, provider = topic.provider, msg = { from = "user", to = { name }, text = "(your next message)" }, state = "queued", deps = {}, refs = {} }
  local key = bot_key(task)
  local member = self.members[key]
  if not member and not self._session_ids[key] then
    self._read[key] = 0
  end
  self._threads[new] = name
  local given = task.given
  local shown, _, pinned = self:_new_messages(task)
  if not queued then
    -- It is not one of the messages of the channel.
    shown[#shown + 1] = format_message(task.msg, name, "needs_reply")
  end
  local left_out = task.left_out
  local prompt = self:_build_prompt(task, shown)
  task.given = given
  local is_new = (self._read[key] or 0) == 0
  self._threads[new], self._read[new] = nil, nil

  local function bytes(list)
    return #table.concat(list, "\n\n")
  end
  local facts = {}
  local function add(...)
    facts[#facts + 1] = string.format(...)
  end
  add("For: %s", queued and "its next waiting task" or "the next message you send it")
  if self._running[key] then
    add("It is working now; what happens until it is done is not in here yet")
  end
  add("Session: %s", is_new and "new, so the prompt introduces the channel" or "goes on; what it has read before is not repeated below")
  local usage = member and member.usage
  if usage and usage.used and usage.size then
    add("Context of the session so far: %s of %s tokens", util.format_tokens(usage.used), util.format_tokens(usage.size))
  end
  add("Settings: %s (%s)", M.options_label(topic.options) or "no role, model, or effort of its own", topic.provider)
  add("Prompt: %d bytes; %d messages (%d bytes), %d pinned (%d bytes)", #prompt, #shown, bytes(shown), #pinned, bytes(pinned))
  local refs = {}
  for _, ref in ipairs(task.refs or {}) do
    refs[#refs + 1] = ref.id and "#r" .. ref.id or "a message of yours"
  end
  if #refs > 0 then
    add("Refers to: %s", table.concat(refs, ", "))
  end
  for _, dep in ipairs(task.deps) do
    add("Waits for: %s, %s", dep.name, dep.state ~= "over" and "not finished, so its answer is not in here yet" or dep.result and "#r" .. dep.result.id or "over without an answer")
  end
  if #left_out > 0 then
    add("Left out, because there is room for %d bytes of older messages: %d", M.MAX_UNREAD_BYTES, #left_out)
    for _, msg in ipairs(left_out) do
      add("  - %s: %s", msg.id and string.format("%s #r%d", msg.from, msg.id) or "you", one_line(msg.text, 80))
    end
  end
  return { prompt = prompt, facts = facts }
end

---Give the channel another name. Its agents are told with their next task.
---@param text string
---@return boolean, string?
function Group:rename(text)
  local channel, err = M.channel_name(text)
  if not channel or vim.trim(text) == "" then
    return false, err or "say the new name: /rename parser"
  elseif self.channel == M.MAIN or channel == M.MAIN then
    return false, "main keeps its name"
  elseif channel == self.channel then
    return false, "this channel is called " .. channel .. " already"
  elseif next(self._running) then
    return false, "agents are working and know the channel by its name; wait, or stop them with /cancel all"
  elseif self._foreign_tasks then
    return false, "this channel is also open in another Neovim"
  end
  local from, to = self:path(), M.log_path(self.cwd, channel)
  if vim.uv.fs_stat(to) then
    return false, "there is a channel " .. channel .. " already"
  end
  local old = self.channel
  if vim.uv.fs_stat(from) then
    local ok, rename_err = vim.uv.fs_rename(from, to)
    if not ok then
      return false, "could not rename: " .. tostring(rename_err)
    end
  end
  task_store.save(task_store.path(from), {}, 0)
  self._saved_tasks = nil
  -- Also if there is nothing to move: a file that is left there would be of another channel.
  local old_meta = channel_meta.path(from)
  if channel_meta.replace(channel_meta.path(to), channel_meta.load(old_meta)) then
    vim.uv.fs_unlink(old_meta)
  end
  self.channel, self.title = channel, vim.fn.fnamemodify(self.cwd, ":t") .. " #" .. channel
  local msg = { from = "user", text = "/rename " .. channel, renamed = old }
  self:_show_message(msg)
  self:_record(msg)
  self:_emit("state")
  return true
end

---Copy the channel to a new one. Its agents go on there with copies of their sessions, and here as if nothing had happened.
---Unfinished tasks stay here; an agent that is working is copied as it was before its turn.
---@param channel string valid name that is not taken
---@return boolean, string? err
function Group:fork(channel)
  if self._foreign_tasks then
    return false, "this channel is also open in another Neovim"
  elseif not vim.iter(self.messages):any(function(msg)
    return not M.is_control(msg)
  end) and next(self.topics) == nil then
    return false, "there is nothing in this channel to fork"
  end
  local path = M.log_path(self.cwd, channel)
  if vim.uv.fs_stat(path) then
    return false, "there is a channel " .. channel .. " already"
  end
  local sec, usec = vim.uv.gettimeofday()
  local now, at = sec + usec / 1e6, vim.empty_dict()
  for key in pairs(self._threads) do
    local task = self._running[key]
    at[key] = task and task.turn_ns and now - (vim.uv.hrtime() - task.turn_ns) / 1e9 or now
  end
  local lost = vim.tbl_filter(function(key)
    return self._threads[key] ~= nil
  end, vim.tbl_keys(self._stale))
  local lines = vim.tbl_map(encode_message, self.messages)
  lines[#lines + 1] = encode_message({
    from = "user",
    text = "/fork " .. channel,
    time = sec,
    forked = { from = self.channel, at = at, lost = #lost > 0 and lost or nil },
  })
  local ok, res = pcall(function()
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p", tonumber("700", 8))
    -- A channel that is only half there must not be opened.
    return vim.fn.writefile(lines, path .. ".tmp") == 0 and vim.fn.rename(path .. ".tmp", path) == 0
  end)
  if not ok or not res then
    pcall(vim.fn.delete, path .. ".tmp")
    return false, "could not write " .. path
  end
  channel_meta.replace(channel_meta.path(path), { about = self.about })
  return true
end

---The message of the user or the answer that a block shows, if it can be recalled.
---@param block_id string
---@return huddle.GroupMessage?
function Group:recallable_at(block_id)
  local task = self.turn_of[block_id]
  local card = self.cards[block_id:match("^run_(.*)") or ""]
  local msg = task and task.result or card and card.steps[1].msg or nil
  for _, item in ipairs(task and {} or self._items) do
    if item.msg and item.block.id == block_id then
      msg = item.msg
    end
  end
  return msg and not msg.recalled and msg or nil
end

---@return { msg: huddle.GroupMessage, label: string }[] what `/recall` offers, newest first
function Group:recallable()
  local out = {}
  for i = #self.messages, 1, -1 do
    local msg = self.messages[i]
    if M.is_public(msg) then
      local who = msg.id and string.format("%s #r%d", msg.from, msg.id) or msg.by or "You"
      out[#out + 1] = { msg = msg, label = who .. " — " .. one_line(M.public_text(msg), 80) }
    end
  end
  return out
end

---Run `/recall` with the ids that follow it. Nothing is recalled if one of them is wrong.
---@param text string ids of answers, such as "#r3, #r4"
---@return boolean, string?
function Group:recall_named(text)
  local list = {}
  for word in text:gsub("，", ","):gmatch("[^%s,]+") do
    local id = word:match("^#?r(%d+)$")
    if not id then
      return false, "/recall takes only ids of answers, such as #r3; use it alone to choose from all messages"
    end
    local msg = self:_answer(tonumber(id))
    if not msg then
      return false, "there is no answer #r" .. id
    elseif msg.recalled then
      return false, string.format("the answer #r%s was recalled already", id)
    end
    list[#list + 1] = msg
  end
  return self:recall(list)
end

---Keep the lines of messages that are about to be recalled.
---@param list huddle.GroupMessage[]
---@return boolean, string? err
function Group:_keep_recalled(list)
  local dir = M.log_path(self.cwd):gsub("%.jsonl$", "") .. "/archive"
  local name = self.channel == M.MAIN and M.MAIN or vim.fn.fnamemodify(self:path(), ":t:r")
  local path = string.format("%s/%s-recalled.jsonl", dir, name)
  local ok, res = pcall(function()
    vim.fn.mkdir(dir, "p", tonumber("700", 8))
    return vim.fn.writefile(vim.tbl_map(encode_message, list), path, "a")
  end)
  if not ok or res ~= 0 then
    return false, "not recalled, because the messages could not be kept in " .. path
  end
  return true
end

---Withdraw messages of the user, together with the answers to them, or single answers. The request for a workflow stands
---for its whole run, and its summary for all answers of it. Without one of these the summary goes too. Their text is taken out of the
---transcript and the log, and agents that have read it continue in a new session. Tasks of the messages are cancelled.
---@param list huddle.GroupMessage[]
---@return boolean, string?
function Group:recall(list)
  local gone, all = {}, {}
  local function take(msg)
    if not gone[msg] and not msg.recalled then
      gone[msg] = true
      all[#all + 1] = msg
    end
  end
  local asked = {}
  for _, msg in ipairs(list) do
    local mark = msg.workflow
    local root = msg.delegation and msg.delegation.kind == "root" and msg.delegation or nil
    -- All its messages can have the goal.
    for _, other in ipairs((root or mark and mark.step == 1) and self.messages or { msg }) do
      if other == msg or (mark and other.workflow and other.workflow.id == mark.id) or (root and other.delegation and other.delegation.id == root.id) then
        asked[#asked + 1] = other
      end
    end
  end
  for _, msg in ipairs(asked) do
    take(msg)
    local run_id = msg.workflow and msg.workflow.id or self:_answer_run_id(msg)
    for _, answer in ipairs(run_id and self.messages or {}) do
      if answer.summary_of == run_id or (msg.summary_of and self:_answer_run_id(answer) == run_id) or (M.is_ack(answer) and answer.ack_of_run == run_id) then
        take(answer)
      end
    end
    for _, answer in ipairs(msg.uid and self.messages or {}) do
      if answer.reply_to == msg.uid or vim.tbl_contains(answer.also_reply_to or {}, msg.uid) or (M.is_ack(answer) and answer.request_uid == msg.uid) then
        take(answer)
      end
    end
  end
  if #all == 0 then
    return false, "there is nothing to recall"
  end
  local ok, err = self:_keep_recalled(all)
  if not ok then
    return false, err
  end

  local readers, internal_readers = {}, {}
  for key, got in pairs(self._got) do
    if self:_bot(key) and vim.iter(all):any(function(msg)
      return got[msg]
    end) then
      if self._threads[key] then
        readers[#readers + 1] = key
      else
        internal_readers[#internal_readers + 1] = key
      end
    end
  end
  table.sort(readers)
  table.sort(internal_readers)

  for _, msg in ipairs(all) do
    local add = select(6, M.parse_mentions(msg.text))
    for _, topic in pairs(self.topics) do
      if topic.title == (add and add.rest or msg.text) then
        topic.title = ""
      end
    end
    msg.text, msg.recalled, msg.editing, msg.data, msg.steps, msg.command = "", true, nil, nil, nil, nil
    if msg.workflow then
      msg.workflow.goal = nil
    end
    if msg.delegation then
      msg.delegation.condition = nil
    end
  end
  for _, item in ipairs(self._items) do
    local task = item.task
    if task and task.msg and gone[task.msg] then
      -- It is a copy of a part of the text.
      task.part = nil
    end
    if item.msg and gone[item.msg] then
      item.block.text, item.block.recalled = "", true
    elseif task and task.msg and (gone[task.msg] or vim.iter(task.joined or {}):any(function(msg)
      return gone[msg]
    end)) then
      if task.state == "running" and task.sent then
        task.recalled = true
        cancel_running(task)
      elseif task.state == "over" then
        task.output, task.detail = nil, "Recalled"
        -- What waits for it is dropped, and not blocked.
        task.outcome = task.outcome == "cancelled" and "dropped" or task.outcome
      else
        if task.state == "running" then
          self._running[bot_key(task)] = nil
          task.member:stop()
        end
        task.recalled = true
        self:_finish(task, "dropped", "Recalled")
      end
    elseif task and task.result and gone[task.result] then
      task.output, task.detail = nil, "Recalled"
    end
  end
  for _, task in ipairs(self._tasks) do
    task.refs = vim.tbl_filter(function(msg)
      return not gone[msg]
    end, task.refs or {})
  end

  local unsaved = false
  for _, msg in ipairs(all) do
    self:_record_edit(msg)
    if self._saved[msg] and self._saved[msg] ~= encode_message(msg) then
      unsaved = true
      table.insert(self._unsaved_recalls, msg)
    end
  end
  if unsaved then
    self:add_notice("error", "Recalled messages are still in " .. self:path() .. " and come back after a restart. The next message tries again to remove them")
  end
  local all_readers = vim.list_extend(vim.list_slice(readers), internal_readers)
  if #all_readers > 0 then
    local working = {}
    for _, key in ipairs(all_readers) do
      self:_reset_session(key)
      local task = self._running[key]
      if task and not task.recalled then
        working["@" .. task.name] = true
      end
    end
    local msg = { from = "user", text = "/recall", reset = all_readers }
    self:_show_message(msg)
    self:_record(msg)
    if next(working) then
      local names = vim.tbl_keys(working)
      table.sort(names)
      names = table.concat(names, ", ")
      self:add_notice("warn", string.format("Still working with a recalled message until the turn ends: %s. /cancel %s stops it", names, names))
    end
  end
  self:_pump()
  self:_stop_idle()
  self:_emit("state")
  return true
end

---Cancel the running task of a session.
---@param key string thread or internal workflow bot key
function Group:cancel_topic(key)
  if self._running[key] then
    self:cancel_task(self._running[key])
  end
end

---Cancel all running turns and drop queued tasks.
function Group:cancel()
  self:_drop_queued("cancelled", "Cancelled before it started")
  for _, task in pairs(vim.tbl_extend("force", {}, self._running)) do
    cancel_running(task)
  end
  self:_check_runs()
  self:_emit("state")
end

---Stop all CLI processes. The next mention starts a new one.
function Group:stop()
  self:_drop_queued("cancelled", "Cancelled before it started")
  for _, member in pairs(self.members) do
    member:stop()
  end
  self:_check_runs()
  self:_emit("stop")
end

---Stop for good; nothing is shown or saved afterwards.
function Group:close()
  self._closed = true
  self:_stop_watching()
  self:stop()
  for _, task in pairs(self._running) do
    -- Its session is not listened to any more.
    task.outcome = "cancelled"
    notify_over(task)
  end
end

function Group:start() end

---@param block huddle.Block
---@return huddle.Session?
function Group:_owner(block)
  local turn = block and self.turn_of[block.id]
  return turn and turn.member
end

---@param block huddle.Block
---@param option? table
function Group:resolve_permission(block, option)
  local member = self:_owner(block)
  if member then
    if option and option._rule and option._shared and block.perm_state == "pending" then
      for _, other in pairs(self.members) do
        if other ~= member and other.adapter == member.adapter then
          other:allow_covered(option._rule, block)
        end
      end
    end
    member:resolve_permission(block, option)
  end
end

---@param block huddle.Block
---@param reason string
function Group:reject_permission(block, reason)
  local member = self:_owner(block)
  if member then
    member:reject_permission(block, reason)
  end
end

---@return boolean
function Group:toggle_block()
  return false
end

---Tasks that cannot start before the user does something do not count.
---@return boolean
function Group:is_busy()
  return vim.iter(self._tasks):any(function(task)
    return not is_stuck(task)
  end)
end

---@return boolean
function Group:is_started()
  return not self._closed
end

---@class huddle.ChannelInfo
---@field agents { name: string, provider: string, status: "running"|"permission"|"waiting"|"blocked"|"paused"|"idle"|"stopped" }[] oldest first
---@field running integer
---@field others integer number of other open channels

---@return huddle.ChannelInfo what the winbar shows
function Group:channel_info()
  local queued = {}
  for _, task in ipairs(self._tasks) do
    if not task.bot and task.state == "queued" and not queued[task.name] then
      queued[task.name] = task.paused and "paused" or #cancelled_deps(task) > 0 and "blocked" or "waiting"
    end
  end
  local agents = self:roster()
  for _, agent in ipairs(agents) do
    local running = self:_running_of(agent.name)
    if #running > 0 then
      agent.status = vim.iter(running):any(function(task)
        return task.member.pending_permissions[1] ~= nil
      end) and "permission" or "running"
    else
      local member = self.members[self:last_thread(agent.name) or agent.name]
      agent.status = queued[agent.name] or (member and member:is_started() and "idle") or "stopped"
    end
  end
  return {
    agents = agents,
    running = (self:task_counts()),
    others = self._other_channels and #self._other_channels() or 0,
  }
end

return M
