---A presentation index over the transcript. Saved answers have reply_to instead of task.msg.
local util = require("huddle.util")
local M = {}

---The phase of a goal: "planning", "running", "checking" or "collecting" while its agents work, "paused" or "blocked"
---if it cannot go on without the user, and else how it ended: "done", "confirmed" (only a `/goal`), "unconfirmed",
---"blocked", "failed", "cancelled", "stopped" or "recalled".
---@param goal table
---@param statuses table<huddle.GroupTask, huddle.Block>
---@param ending? string what the last answer of the lead says about it
---@param confirmation? string
---@return string
local function phase_of(goal, statuses, ending, confirmation)
  if goal.recalled then
    return "recalled"
  elseif not goal.active then
    local last
    for _, entry in ipairs(goal.entries) do
      last = entry.lead and entry.task or last
    end
    local outcome = last and last.outcome
    if confirmation then
      return "confirmed"
    elseif ending then
      return ending
    elseif outcome == "failed" or outcome == "dropped" then
      return "failed"
    elseif outcome ~= "done" then
      return outcome == "cancelled" and "cancelled" or "stopped"
    end
    return goal.kind == "goal" and "unconfirmed" or "done"
  end
  local found, running = {}, nil
  for _, entry in ipairs(goal.entries) do
    if entry.round == goal.round then
      for _, step in ipairs(entry.flow and entry.flow.steps or { entry }) do
        local task = step.task
        local status = statuses[task]
        found[status and status.status or ""] = true
        if task and task.state == "running" then
          running = entry.lead and "collecting" or entry.check and "checking" or running or "running"
        end
      end
    end
  end
  if not running and (found.paused or found.blocked) then
    return found.paused and "paused" or "blocked"
  end
  return goal.round == 0 and "planning" or running or "running"
end

local function finish(goal, turns, statuses)
  local active, count, done, total = false, 0, 0, 0
  local last, final, problem, confirmation, ending = goal.time, nil, nil, nil, nil
  for _, entry in ipairs(goal.entries) do
    local flow = entry.flow
    local task = entry.task
    if flow then
      task = flow.answer
      if flow.open or not task then
        for _, step in ipairs(flow.steps) do
          if step.task and (not task or step.task.state == "running") then
            task = step.task
          end
        end
      end
    end
    local status = statuses[task]
    local running = flow and flow.open or task and task.state ~= "over"
    active = active or running
    last = math.max(last, task and task.ended_at or 0)
    if entry.lead then
      if task and task.outcome == "skipped" then
        confirmation = task.detail
      elseif task then
        final = entry
      end
    else
      total = total + 1
      if entry.check and entry.round == goal.round and task and task.reply_id and task.outcome == "done"
        and require("huddle.group").parse_verdict(task.output) == "met" then
        confirmation = "The goal is reached: #r" .. task.reply_id
      end
      if entry.round == goal.round then
        count = count + 1
        if task and not running and task.outcome == "done" then
          done = done + 1
        end
      end
    end
    if status then
      local text = entry.label
      if status.level == "error" or status.status == "blocked" or status.status == "paused" or status.status == "cancelled" or status.status == "stopped" then
        text = status.text
        -- The lead has gone on after what went wrong in an earlier round.
        problem = entry.round == goal.round and entry.name .. " · " .. vim.fn.strcharpart(text:gsub("%s+", " "), 0, 80) or problem
      elseif entry.lead then
        text = running and status.text or (task.output or status.text):match("[^\n]+")
      end
      entry.row = vim.tbl_extend("force", status, {
        id = entry.key, kind = "step", agent = entry.name, text = text, hidden = false,
      })
      turns[entry.key] = task
    end
  end
  if final and (not active or goal.round == 0) then
    final.visible = true
    local answer = final.task.output or ""
    if not active and final.round == goal.round and final.task.outcome == "done" then
      -- The lead knew what had failed when it gave this answer.
      problem = nil
    end
    if answer:match("^Blocked:") or answer:find("\n\nBlocked:", 1, true) then
      problem, ending = "Blocked", "blocked"
    elseif answer:find("The goal is not confirmed:", 1, true) or answer:find("Not handed out:", 1, true) then
      problem, ending = "Not confirmed", "unconfirmed"
    end
  end
  goal.active, goal.done, goal.count, goal.total = active, done, count, total
  goal.problem, goal.confirmation = problem, confirmation
  goal.started_at, goal.ended_at = goal.time, not active and last or nil
  goal.phase = phase_of(goal, statuses, ending, confirmation)
  local progress = active and (goal.round == 0 and "Planning" or
    string.format("Round %d · %d/%d completed", goal.round, done, count))
    or string.format("%d round%s · %d task%s", goal.round, goal.round == 1 and "" or "s", total, total == 1 and "" or "s")
  local secs = math.max(0, (active and os.time() or last) - goal.time)
  local suffix = ""
  if problem then
    suffix = " · " .. problem
  elseif not active then
    suffix = confirmation and " · " .. confirmation or " ✓"
  end
  goal.title = {
    id = "fold_" .. goal.key, kind = "workflow", goal_card = true, level = problem and "error" or nil,
    text = goal.name .. " · " .. progress .. " · " .. util.format_secs(secs) .. suffix,
  }
end

function M.build(items, blocks, turns, cards, statuses)
  local goals, by_uid, by_flow, index = {}, {}, {}, {}
  for _, item in ipairs(items) do
    local msg = item.msg
    local mark = msg and msg.delegation
    if mark and msg.uid then
      local goal = goals[mark.id]
      if mark.kind == "root" then
        goal = { key = "goal_" .. mark.id, name = mark.lead, time = msg.time or os.time(), entries = {}, round = 0,
          kind = mark.condition and "goal" or "delegate", recalled = msg.recalled }
        goals[mark.id] = goal
        goal.root = item.block.id
      end
      if goal then
        local flow = msg.workflow and cards[item.block.id]
        local entry = flow and by_flow[flow]
        if not entry then
          entry = {
            goal = goal, msg = msg, key = "assignment_" .. msg.uid, round = mark.round, flow = flow,
            lead = mark.kind == "root" or mark.kind == "collect", check = mark.kind == "check",
            name = flow and "/" .. msg.workflow.name or (msg.to or {})[1] or mark.lead,
            label = flow and flow.goal.text or msg.text, blocks = {},
          }
          goal.entries[#goal.entries + 1] = entry
          goal.round = math.max(goal.round, mark.round)
          index[entry.key] = entry
          if flow then
            by_flow[flow] = entry
            index[flow.goal.id] = entry
            index[flow.title.id] = entry
          end
        end
        by_uid[msg.uid] = entry
        index[item.block.id] = entry
      end
    end
  end
  if not next(goals) then
    return index
  end
  for _, blk in ipairs(blocks) do
    local task = turns[blk.id]
    local entry = index[blk.id] or by_flow[cards[blk.id]] or
      (task and by_uid[task.msg and task.msg.uid or (task.result or {}).reply_to])
    if entry and blk.id ~= entry.goal.root then
      index[blk.id] = entry
      if not task then
        entry.prompt = blk.id
      end
      entry.blocks[#entry.blocks + 1] = blk
      if task then
        entry.task = task
      end
    end
  end
  for _, goal in pairs(goals) do
    finish(goal, turns, statuses)
  end
  return index
end

function M.expanded(entry, open)
  return open[entry.goal.key] or (entry.goal.active and (open[entry.key] or entry.round == entry.goal.round and not entry.lead))
end

function M.append(out, goal, open, append_block)
  goal.title.expanded = open[goal.key]
  out[#out + 1] = goal.title
  local round
  for _, entry in ipairs(goal.entries) do
    if not entry.visible and M.expanded(entry, open) then
      if open[goal.key] and round ~= entry.round and entry.round > 0 then
        round = entry.round
        out[#out + 1] = { id = goal.key .. "_" .. round, kind = "step", agent = "Round " .. round, text = "" }
      end
      if entry.row then
        out[#out + 1] = entry.row
      end
      if open[entry.key] then
        for _, blk in ipairs(entry.blocks) do
          append_block(blk)
        end
      end
    end
  end
end

return M
