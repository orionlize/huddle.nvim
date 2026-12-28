---What the workflows `review` and `plan` decide between their steps without an agent.
local M = {}

---@param text? string
---@return string?
local function verdict_of(text)
  return require("huddle.group").parse_verdict(text) -- not at the top: it needs the configuration, which needs this file
end

---The `output` of a step whose verdict decides what comes next. An agent that forgot it is asked once.
---@param text? string
---@return string? shown, table? data
function M.verdict(text)
  local verdict = verdict_of(text)
  if not verdict then
    return nil
  end
  return text, { verdict = verdict }
end

---The findings of parallel reviewers for the one who checks them. Only if all that answered say `clean` is nobody needed.
---@param reviewers string[]
---@return fun(run: huddle.WorkflowRunData): string?, string?, string?
function M.findings(reviewers)
  return function(run)
    local parts, clean, missing = {}, {}, {}
    for _, name in ipairs(reviewers) do
      local answer = run.answers[name]
      if not answer then
        missing[#missing + 1] = name
      elseif verdict_of(answer.text) == "clean" then
        clean[#clean + 1] = name
      else
        parts[#parts + 1] = string.format("Answer of %s:\n\n%s", name, answer.text)
      end
    end
    local notes = {}
    if #clean > 0 then
      notes[#notes + 1] = "No findings: " .. table.concat(clean, ", ") .. "."
    end
    if #missing > 0 then
      notes[#notes + 1] = "Not reviewed, since there is no answer: " .. table.concat(missing, ", ") .. "."
    end
    local note = table.concat(notes, "\n")
    if #parts > 0 then
      parts[#parts + 1] = note ~= "" and note or nil
      return table.concat(parts, "\n\n")
    elseif #clean > 0 then
      return nil, nil, note
    end
    return nil, "no reviewer gave an answer"
  end
end

---The review of a plan for its planner. A plan that passed is the answer as it is, so that the run ends with the plan.
---@param run huddle.WorkflowRunData
---@return string? input, string? reason, string? answer
function M.plan(run)
  local plan, review = run.answers.planner, run.answers.reviewer
  if not review then
    return nil, "the plan was not reviewed"
  elseif plan and verdict_of(review.text) == "ok" then
    return nil, nil, plan.text
  end
  return "Answer of reviewer:\n\n" .. review.text
end

return M
