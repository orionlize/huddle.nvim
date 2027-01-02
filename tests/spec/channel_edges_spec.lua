---Boundary cases for channel actions and transcript rendering.
local t = require("helpers")
local render = require("huddle.render")
local config = require("huddle.config")

local function channel(name, fn)
  t.run_test("channel: " .. name, function() t.with_group(fn) end)
end

channel("a note cannot start a handoff and has no collapsible task", function(h)
  local task, err = h.g:ask("just a note", function() error("unexpected task") end)
  assert(not task and err == "no agent got the message", tostring(err))
  assert(#h.g._tasks == 0 and h.last_user().text == "just a note")
  assert(h.g:toggle_block(h.g.blocks[1].id) == false)
end)

t.run_test("channel: a space after a comma ends the dependency list", function()
  local parsed = require("huddle.group").parse_after_list("dev, other", { "dev", "other" })
  assert(parsed.len == 4 and vim.deep_equal(parsed.names, { "dev" }) and #parsed.invalid == 0)
end)

channel("tool updates after a turn ends cannot add edits to it", function(h)
  h.say("/add mock_claude:a work")
  h.wait_prompt("a", 1)
  local task, member = h.running("a"), h.member("a")
  h.done("a", "finished")
  assert(not h.running("a") and h.g.members.a == member)
  member:_on_event({ type = "tool_call", id = "late", status = "completed", title = "Edit",
    content = { { type = "diff", file = h.cwd .. "/late.lua" } } })
  assert(not next(task.edits or {}) and not h.g:_answer(1).files)
end)

channel("a handoff keeps a multibyte character spanning both truncation boundaries", function(h)
  local flow = { provider = "mock_claude", steps = {
    { agent = "writer", prompt = "{goal}" },
    { agent = "reader", prompt = "review", after = "writer" },
  } }
  t.with_stubs(config.options.workflows, { edge = flow }, function()
    h.say("/edge demo")
    h.wait_prompt("writer", 1)
    local half = h.group.MAX_HANDOFF_BYTES / 2
    local text = ("a"):rep(half - 1) .. "界" .. ("b"):rep(half - 1)
    h.done("writer", text)
    local prompt = h.wait_prompt("reader", 1)
    assert(prompt:find(text, 1, true) and not prompt:find("bytes are left out", 1, true))
    h.done("reader", "ok")
  end)
end)

channel("a failed workflow retry propagates the refusal and leaves the step retryable", function(h)
  local flow = { provider = "mock_claude", steps = { { agent = "writer", prompt = "{goal}" } } }
  t.with_stubs(config.options.workflows, { edge = flow }, function()
    h.say("/edge demo")
    h.wait_prompt("writer", 1)
    h.finish.writer({ message = "failed" })
    t.wait_for(function() return h.g:_answer(1) end, 1000, "failed workflow")
    local run = h.g:workflow_runs()[1]
    local failed = assert(h.g:retryable()[1])
    t.with_stubs(h.g, { retry = function(_, tasks)
      assert(#tasks == 1 and tasks[1] == failed)
      return false, "dependency unavailable"
    end }, function()
      local ok, err = h.g:retry_or_resume_run(run.id)
      assert(ok == false and err == "dependency unavailable")
    end)
    assert(#h.g._tasks == 0 and h.g:retryable()[1] == failed and #h.prompts.writer == 1)
  end)
end)

channel("marking an already read closed channel does not create metadata", function(h)
  local panel = require("huddle.channel_panel")
  local meta = require("huddle.channel_meta")
  local path = meta.path(h.group.log_path(h.cwd, "quiet"))
  panel.mark_read(h.cwd, { name = "quiet", unread = 0 })
  assert(not vim.uv.fs_stat(path) and #h.notes == 0)
end)

channel("a queued channel panel refresh is harmless after close", function(h)
  local panel = require("huddle.channel_panel")
  panel.open(h.cwd)
  local closed = panel.current
  closed.close()
  closed.refresh()
  assert(not panel.current and not vim.api.nvim_win_is_valid(closed.win))
end)

channel("refresh releases the sidebar after closing without autocommands", function(h)
  local sidebar = require("huddle.channel_sidebar")
  sidebar.open(h.cwd)
  local panel = sidebar.current
  local ok, err = pcall(function()
    vim.cmd("noautocmd close")
    assert(not vim.api.nvim_win_is_valid(panel.win) and sidebar.current == panel)
    panel.refresh()
    assert(not sidebar.current and not vim.api.nvim_buf_is_valid(panel.buf))
  end)
  panel.close()
  assert(ok, err)
end)

channel("task actions on an empty panel keep it open without warnings", function(h)
  require("huddle.tasks").open(h.v)
  local panel = h.v._tasks_panel
  local ok, err = pcall(function()
    assert(#panel.list == 0)
    for _, key in ipairs({ "r", "x", "l", "e", "<CR>" }) do
      -- feedkeys catches mapping errors, so invoke the registered callback directly.
      local map = vim.fn.maparg(key, "n", false, true)
      assert(map.buffer == 1 and map.callback, key)
      map.callback()
      assert(h.v._tasks_panel == panel and vim.api.nvim_get_current_win() == panel.win)
    end
    assert(#h.notes == 0 and #h.g._tasks == 0)
  end)
  panel.close()
  assert(ok, err)
end)

t.run_test("render: empty replies have a row and untitled cancelled tools have only a muted badge", function()
  local lines, hls, ranges = render.build_transcript({ provider_name = "mock_claude", state = "idle", blocks = {
    { id = "empty", kind = "assistant", text = "" },
    { id = "tool", kind = "tool_call", title = "", tool_kind = "execute", status = "cancelled" },
  } })
  local row = ranges[2].anchor_row
  assert(row == ranges[1].title_row + 3 and lines[row - 1] == "" and lines[row] == "", vim.inspect(lines))
  assert(lines[row + 1]:find("[cancelled]", 1, true))
  local badge
  for _, hl in ipairs(hls) do
    assert(hl.hl_group ~= "HuddleShell", "no empty command highlight")
    if hl.row == row and lines[row + 1]:sub(hl.col_start + 1, hl.col_end) == "[cancelled]" then badge = hl.hl_group end
  end
  assert(badge == "HuddleMuted")
end)

t.run_test("render: nested tool output keeps the parent and child spinners on their badges", function()
  local lines, _, _, targets = render.build_transcript({ provider_name = "mock_claude", state = "thinking", blocks = {
    { id = "parent", kind = "tool_call", title = "Agent", status = "running" },
    { id = "child", parent_id = "parent", kind = "tool_call", title = "Read", status = "running",
      expanded = true, locations = { { path = "src/main.lua" } } },
  } })
  assert(#targets == 2 and targets[1].row < targets[2].row)
  for _, target in ipairs(targets) do
    local line = lines[target.row + 1]
    assert(line:sub(target.col_start + 1, target.col_end) == "[running]" and target.spinner_col == target.col_start)
  end
  assert(lines[targets[2].row + 2]:find("│   files: src/main.lua", 1, true))
end)

t.run_test("render: a colorless theme links action hints and shimmer to standard highlight groups", function()
  local defs = {}
  t.with_stubs(vim.api, {
    nvim_get_hl = function() return {} end,
    nvim_set_hl = function(_, name, spec) defs[name] = spec end,
  }, render.setup_highlights)
  assert(defs.HuddleActionHint.link == "Comment" and defs.HuddleActionHint.default)
  assert(defs.HuddleThinkingShimmer1.link == "Comment" and defs.HuddleToolShimmer5.link == "Special")
  assert(defs.HuddleRef.underline and not defs.HuddleRef.fg)
end)
