---The tree of `:Huddle sidebar` for one channel: its goals, workflows, messages to several agents, and tasks. It is made
---of what the session has worked out for the transcript, so that both say the same.
local task_store = require("huddle.task_store")
local util = require("huddle.util")

local M = {}

---Number of top entries that are over and shown without opening the rest.
M.KEEP = 5

---What needs the user most comes first. A folded entry shows the first one of those in it.
local RANK = {
  permission = 1, failed = 2, dropped = 2, blocked = 2, paused = 3, running = 4, queued = 5, cancelled = 6, stopped = 6, done = 7, skipped = 8,
}

local UNFINISHED = { permission = true, blocked = true, paused = true, running = true, queued = true }

---Status of a goal that does not go on by itself, by its phase.
local PHASE_STATUS = {
  blocked = "blocked", paused = "paused", done = "done", confirmed = "done", unconfirmed = "failed", failed = "failed",
  cancelled = "cancelled", stopped = "stopped", recalled = "skipped",
}

local PHASE_LABELS = { unconfirmed = "not confirmed" }

---@class huddle.TreeNode
---@field id string the same after a retry, and after a restart if its message has a uid
---@field kind "channel"|"goal"|"round"|"run"|"message"|"task"|"more"|"saved"|"note"
---@field label string
---@field text string
---@field status? string see render.STATUS_ICONS, or "running"; of the entry itself
---@field folded_status? string while it is folded, if that is not the same
---@field active? boolean something in it is not over
---@field open? boolean whether it is open if the user has not said otherwise
---@field task? huddle.GroupTask its last attempt
---@field log? huddle.GroupTask whose log it has, if that is not `task`
---@field target? string block to go to if there is no task
---@field recalled? boolean
---@field saved? { uid?: string, key: string } of a task that is only known from the file: its message, and its thread or bot
---@field secs? fun(): integer how long it has been running
---@field children huddle.TreeNode[]
---@field parent? huddle.TreeNode

---@class huddle.ChannelTree
---@field nodes huddle.TreeNode[] top ones, newest first
---@field by_id table<string, huddle.TreeNode>

---@param text? string
---@return string
local function one_line(text)
  local flat = vim.trim((util.strip_ansi(text or ""):gsub("%s+", " ")))
  return (util.truncate_chars(flat, 200))
end

---@param nodes huddle.TreeNode[]
---@return string?
local function worst(nodes)
  local found
  for _, node in ipairs(nodes) do
    local status = node.folded_status or node.status
    if status and (not found or (RANK[status] or 2) < (RANK[found] or 2)) then
      found = status
    end
  end
  return found
end

---What something that is not over is doing, whatever has failed in it.
---@param nodes huddle.TreeNode[]
---@return string
local function progress(nodes)
  local found = {}
  local function visit(list)
    for _, node in ipairs(list) do
      found[node.status or ""] = true
      visit(node.children)
    end
  end
  visit(nodes)
  for _, status in ipairs({ "permission", "running", "paused", "blocked" }) do
    if found[status] then
      return status
    end
  end
  return "queued"
end

---@param task? huddle.GroupTask
---@param msg? huddle.GroupMessage
---@return boolean?
local function is_recalled(task, msg)
  msg = msg or task and task.msg
  return (msg and msg.recalled) or (task and (task.recalled or (task.result and task.result.recalled))) or nil
end

---@param session huddle.Group
---@return huddle.ChannelTree
function M.build(session)
  local status_of, joined, goals = {}, {}, {}
  for _, blk in ipairs(session.blocks) do
    if blk.kind == "status" then
      status_of[blk.id] = blk.status
    end
  end
  for _, item in ipairs(session._items) do
    local task = item.task
    if task and not task.retried then
      for _, msg in ipairs(task.joined or {}) do
        joined[msg.uid or ""] = task
      end
      for _, uid in ipairs(task.result and task.result.also_reply_to or {}) do
        joined[uid] = task
      end
    end
  end

  ---@param fields table
  ---@return huddle.TreeNode
  local function new_node(fields)
    fields.children = fields.children or {}
    fields.text = fields.recalled and "(recalled)" or one_line(fields.text)
    for _, child in ipairs(fields.children) do
      child.parent = fields
    end
    return fields
  end

  ---@param id string
  ---@param name string
  ---@param task? huddle.GroupTask
  ---@param fields table
  local function task_node(id, name, task, fields)
    local status = fields.status or (task and (status_of[task.id] or (task.state == "over" and task.outcome or task.state))) or "skipped"
    if task and task.state == "running" then
      status = task.member and task.member.pending_permissions[1] and "permission" or status
      fields.secs = task.started_ns and function()
        return math.floor((vim.uv.hrtime() - task.started_ns) / 1e9)
      end or nil
    end
    return new_node(vim.tbl_extend("force", fields, {
      id = id, kind = "task", label = name, task = task, status = status, active = UNFINISHED[status],
      text = status == "permission" and "needs you · " .. (fields.text or "") or fields.text,
    }))
  end

  local claimed = {} -- tasks that are in a goal

  ---@param card huddle.RunCard
  ---@param target string block of the message, for one to several agents
  local function card_node(card, target)
    local first, children = card.steps[1].msg, {}
    for _, step in ipairs(card.steps) do
      local task = step.task
      local uid = task and (task.msg and task.msg.uid or (task.result or {}).reply_to)
      -- A turn that answers several messages is listed once, at the last of them.
      if not (card.is_message and task and (claimed[task] or uid ~= step.msg.uid)) then
        children[#children + 1] = task_node(step.msg.uid .. ":" .. (step.key or step.agent), step.agent, task, {
          text = step.block.text, status = step.block.status, recalled = is_recalled(task, step.msg), target = target,
        })
      end
    end
    local unfinished = vim.iter(children):any(function(child)
      return child.active
    end)
    local status
    if card.open then
      status = progress(children)
    elseif unfinished then
      status = "blocked"
    elseif card.answer and not card.is_message then
      status = card.answer.outcome or "done"
      status = RANK[status] and status or "failed"
    else
      status = worst(children)
    end
    local label, text = nil, string.format("%d/%d", card.over, #card.steps)
    if card.is_message then
      label = #card.steps .. " agents"
      text = text .. " · " .. (first.command or first.text or "")
    else
      label = "/" .. first.workflow.name
      text = text .. " · " .. (first.workflow.goal or "")
    end
    return new_node({
      id = card.id, kind = card.is_message and "message" or "run", label = label, text = text,
      status = first.recalled and "skipped" or status, folded_status = unfinished and worst(children) or nil,
      active = unfinished, children = children, target = target, log = card.answer, recalled = first.recalled,
    })
  end

  ---@param goal table see goal_cards
  local function goal_node(goal)
    local children, round_node, current = {}, nil, {}
    for _, entry in ipairs(goal.entries) do
      local task = entry.task or joined[entry.msg.uid]
      local node
      if entry.flow then
        node = card_node(entry.flow, entry.flow.goal.id)
      else
        local text = entry.label
        if entry.lead then
          text = entry.round == 0 and "plans" or "collects the answers"
        end
        node = task_node(entry.key, entry.name, task, { text = text, recalled = is_recalled(task, entry.msg), target = goal.root })
        claimed[task or false] = true
      end
      if entry.round == goal.round then
        current[#current + 1] = node
      end
      if entry.round == 0 then
        children[#children + 1] = node
      else
        if not round_node or round_node.round ~= entry.round then
          round_node = new_node({ id = goal.key .. ":" .. entry.round, kind = "round", round = entry.round, label = "Round " .. entry.round })
          children[#children + 1] = round_node
        end
        node.parent = round_node
        table.insert(round_node.children, node)
      end
    end
    for _, child in ipairs(children) do
      if child.kind == "round" then
        child.status = worst(child.children)
        child.active = vim.iter(child.children):any(function(node)
          return node.active
        end)
        child.open = goal.active and child.round == goal.round
      end
    end
    local text = PHASE_LABELS[goal.phase] or goal.phase
    if goal.active and goal.round > 0 then
      text = string.format("R%d %d/%d", goal.round, goal.done, goal.count) .. (goal.phase ~= "running" and " · " .. text or "")
    end
    local status = PHASE_STATUS[goal.phase] or progress(current)
    return new_node({
      id = goal.key, kind = "goal", label = "/" .. goal.kind .. " " .. goal.name, text = text, children = children,
      status = status, folded_status = goal.active and worst(current) or nil, active = goal.active, open = goal.active,
      target = goal.root, recalled = goal.phase == "recalled",
      secs = goal.active and function()
        return math.max(0, os.time() - goal.started_at)
      end or nil,
    })
  end

  local nodes, index = {}, {}
  local function add(node)
    -- After a restart, nothing but the message says that an answer is of an earlier attempt.
    if index[node.id] then
      nodes[index[node.id]] = node
      return
    end
    nodes[#nodes + 1] = node
    index[node.id] = #nodes
  end
  -- A goal can have a task that also answers an earlier message.
  for _, item in ipairs(session._items) do
    local entry = item.msg and session.goal_entries[item.block.id]
    if entry and not goals[entry.goal] then
      goals[entry.goal] = goal_node(entry.goal)
    end
  end
  for _, item in ipairs(session._items) do
    local task = item.task
    local id = task and task.id or item.block.id
    local entry, card = session.goal_entries[id], session.card_of[id]
    if entry then
      if id == entry.goal.root then
        add(goals[entry.goal])
      end
    elseif card then
      if not index[card.id] and not task then
        local node = card_node(card, card.is_message and id or card.goal.id)
        if #node.children > 0 then
          add(node)
        end
      end
    elseif task and not (task.retried or task.resumed_by or task.summary_of or claimed[task]) then
      local answer = task.result or {}
      local uid = task.msg and task.msg.uid or answer.reply_to
      local question = session.question_of[task.id]
      local text = task.part or question and question.block.text or ""
      -- The row has the name of the agent already.
      text = text:gsub("^%s*/add%s+%S+%s+", ""):gsub("^%s*@%S+%s+", "")
      local key = uid and uid .. ":" .. (task.bot or task.thread or task.name) or "answer:" .. (answer.id or answer.step_id or task.id)
      add(task_node(key, task.name, task, { text = text, recalled = is_recalled(task), target = task.id }))
    end
  end

  local shown, older, over = {}, {}, 0
  for i = #nodes, 1, -1 do
    local node = nodes[i]
    over = over + (node.active and 0 or 1)
    table.insert((node.active or over <= M.KEEP) and shown or older, node)
  end
  if #older > 0 then
    shown[#shown + 1] = new_node({ id = "more", kind = "more", label = "… " .. #older .. " more", children = older })
  end
  local tree = { nodes = shown, by_id = {} }
  local function register(list)
    for _, node in ipairs(list) do
      tree.by_id[node.id] = node
      register(node.children)
    end
  end
  register(shown)
  return tree
end

local cache = setmetatable({}, { __mode = "k" }) ---@type table<huddle.Group, { blocks: huddle.Block[], tree: huddle.ChannelTree }>

---The tree of a channel. It is only built again if the transcript has changed, which makes a new list of blocks.
---@param session huddle.Group
---@return huddle.ChannelTree
function M.get(session)
  local known = cache[session]
  if not known or known.blocks ~= session.blocks then
    known = { blocks = session.blocks, tree = M.build(session) }
    cache[session] = known
  end
  return known.tree
end

local saved = {} ---@type table<string, { stamp: string, data?: huddle.SavedTasks, trees: table<boolean, huddle.ChannelTree> }>

---@param data? huddle.SavedTasks
---@param foreign boolean
---@return huddle.ChannelTree
local function build_saved(data, foreign)
  local tree = { nodes = {}, by_id = {} }
  local function add(node)
    node.children = {}
    tree.nodes[#tree.nodes + 1] = node
    tree.by_id[node.id] = node
  end
  for i, task in ipairs(data and data.tasks or {}) do
    if task.state ~= "over" then
      local key = task.bot or task.thread or task.name
      local uid = type(task.msg) == "string" and task.msg or nil
      local text = (task.paused or task.state) == "running" and "was running" or "not started"
      add({
        -- The same as in the tree of the open channel, as far as the file says enough.
        id = uid and uid .. ":" .. (task.bot and task.name or key) or "saved:" .. i,
        kind = "saved", label = task.name, text = foreign and "" or text,
        -- They are paused when the channel is opened here.
        status = foreign and not task.paused and task.state or "paused", active = true,
        saved = { uid = uid, key = key },
      })
    end
  end
  if foreign and #tree.nodes > 0 then
    add({ id = "foreign", kind = "note", label = "may be open in another Neovim", text = "" })
    table.insert(tree.nodes, 1, table.remove(tree.nodes))
  end
  return tree
end

---The unfinished tasks of a channel that is not open, as they were saved. The file is only read again if it has changed.
---@param path string see task_store.path()
---@return huddle.ChannelTree
function M.get_saved(path)
  local stat = vim.uv.fs_stat(path)
  local stamp = stat and table.concat({ stat.ino, stat.size, stat.mtime.sec, stat.mtime.nsec }, ":") or ""
  local known = saved[path]
  if not known or known.stamp ~= stamp then
    known = { stamp = stamp, data = stat and task_store.peek(path) or nil, trees = {} }
    saved[path] = known
  end
  -- The other Neovim can end without changing the file.
  local foreign = known.data ~= nil and task_store.may_be_foreign(known.data)
  known.trees[foreign] = known.trees[foreign] or build_saved(known.data, foreign)
  return known.trees[foreign]
end

return M
