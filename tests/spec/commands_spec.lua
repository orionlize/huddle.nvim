local t = require("helpers")
local commands = require("huddle.commands")
local drivers = require("huddle.drivers")
local view = require("huddle.view")
local util = require("huddle.util")

local function resume_test(name, test)
  t.run_test("resume " .. name, function()
    local get, find, open = drivers.get, view.find_running, view.open
    local current, select, notify = view.get, vim.ui.select, util.notify
    view.get = function() return nil end
    local h = { requests = {}, picks = {}, opened = {}, notes = {} }
    drivers.get = function(adapter)
      return {
        list_sessions = function(_, cwd, cb, opts)
          local req = { adapter = adapter, cwd = cwd, finish = cb, opts = opts, cancelled = 0 }
          table.insert(h.requests, req)
          return function() req.cancelled = req.cancelled + 1 end
        end,
      }
    end
    view.find_running = function() return h.live end
    view.open = function(opts) table.insert(h.opened, opts) end
    vim.ui.select = function(items, opts, cb)
      table.insert(h.picks, { items = items, opts = opts, choose = cb })
    end
    util.notify = function(msg) table.insert(h.notes, msg) end
    local ok, err = xpcall(function() test(h) end, debug.traceback)
    -- Clear any outstanding request even when an assertion failed.
    commands.resume("mock_codex", "cleanup")
    drivers.get, view.find_running, view.open = get, find, open
    view.get, vim.ui.select, util.notify = current, select, notify
    if not ok then error(err, 0) end
  end)
end

local function warm(req)
  local client = { cwd = req.cwd, discarded = 0 }
  function client:discard() self.discarded = self.discarded + 1 end
  return { warm_client = client }
end

local saved = { { session_id = "saved", title = "Work", updated_at = "today" } }

resume_test("cancels a replaced provider and discards its late result", function(h)
  commands.resume("mock_agy")
  commands.resume("mock_codex")
  local old, current = unpack(h.requests)
  assert(old.cancelled == 1 and current.adapter == "codex" and current.opts.keep_client)
  local stale, ready = warm(old), warm(current)
  old.finish(nil, saved, stale)
  assert(stale.warm_client.discarded == 1 and #h.picks == 0)
  current.finish(nil, saved, ready)
  assert(#h.picks == 1 and h.picks[1].opts.format_item(saved[1]) == "Work (today)")
  h.picks[1].choose(saved[1])
  assert(#h.opened == 1 and h.opened[1].provider == "mock_codex")
  assert(h.opened[1].warm_client == ready.warm_client and ready.warm_client.discarded == 0)
end)

resume_test("releases failed and empty lists and allows immediate retry", function(h)
  commands.resume("mock_agy")
  local failed = warm(h.requests[1])
  h.requests[1].finish({ message = "list failed" }, nil, failed)
  assert(h.notes[#h.notes] == "list failed" and failed.warm_client.discarded == 1)
  commands.resume("mock_agy")
  local empty = warm(h.requests[2])
  h.requests[2].finish(nil, {}, empty)
  assert(h.notes[#h.notes]:find("no saved sessions found", 1, true))
  assert(empty.warm_client.discarded == 1 and #h.picks == 0 and #h.opened == 0)
end)

resume_test("discards a warm client when the picker throws", function(h)
  commands.resume("mock_agy")
  local meta = warm(h.requests[1])
  vim.ui.select = function() error("picker unavailable") end
  h.requests[1].finish(nil, saved, meta)
  assert(h.notes[#h.notes]:find("picker unavailable", 1, true))
  assert(meta.warm_client.discarded == 1 and #h.opened == 0)
end)

resume_test("opens a session in another cwd without the listing client", function(h)
  commands.resume("mock_agy")
  local req = h.requests[1]
  local meta = warm(req)
  local other = { session_id = "other", cwd = req.cwd .. "/other" }
  req.finish(nil, { other }, meta)
  h.picks[1].choose(other)
  assert(meta.warm_client.discarded == 1 and #h.opened == 1)
  assert(h.opened[1].cwd == other.cwd and h.opened[1].load_session_id == "other" and not h.opened[1].warm_client)
end)

resume_test("supersedes an open picker and ignores its late choice", function(h)
  commands.resume("mock_agy")
  local meta = warm(h.requests[1])
  h.requests[1].finish(nil, saved, meta)
  commands.resume("mock_codex", "explicit")
  h.picks[1].choose(saved[1])
  assert(#h.opened == 1 and h.opened[1].load_session_id == "explicit")
  assert(meta.warm_client.discarded == 1)
end)

resume_test("falls back once when a live driver exits during listing", function(h)
  local running, finish = true, nil
  h.live = { session = { driver = {
    list_sessions = function(_, _, cb) finish = cb end,
    is_running = function() return running end,
  } } }
  commands.resume("mock_agy")
  assert(#h.requests == 0)
  running = false
  finish({ message = "exited" })
  finish({ message = "late error" })
  assert(#h.requests == 1)
  h.requests[1].finish(nil, saved)
  h.picks[1].choose(saved[1])
  assert(#h.opened == 1 and h.opened[1].load_session_id == "saved")
end)

resume_test("ignores a provider choice after a newer request", function(h)
  commands.resume()
  assert(h.picks[1].opts.prompt == "Select provider to resume")
  commands.resume("mock_codex")
  h.picks[1].choose("mock_agy")
  assert(#h.requests == 1 and h.requests[1].cancelled == 0)
  h.requests[1].finish(nil, {})
end)

resume_test("closes the loading window and timer even with a frame queued", function(h)
  local list_uis, new_timer = vim.api.nvim_list_uis, vim.uv.new_timer
  local timer = {}
  function timer:start(_, _, tick) self.tick = tick end
  function timer:stop() self.stopped = true end
  function timer:close() self.closed = true end
  vim.api.nvim_list_uis = function() return { {} } end
  vim.uv.new_timer = function() return timer end
  local ok, err = pcall(commands.resume, "mock_agy")
  vim.api.nvim_list_uis, vim.uv.new_timer = list_uis, new_timer
  if not ok then error(err, 0) end

  local function loading_window()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.api.nvim_win_get_config(win).relative == "editor" and t.buf_text(buf):find("Loading mock_agy", 1, true) then
        return win, buf
      end
    end
  end
  timer.tick()
  t.wait_for(loading_window, 1000, "resume loading window")
  local win, buf = loading_window()
  timer.tick()
  h.requests[1].finish(nil, {})
  local drained = false
  vim.schedule(function() drained = true end)
  t.wait_for(function() return drained end, 1000, "queued loading frame")
  assert(timer.stopped and timer.closed)
  assert(not vim.api.nvim_win_is_valid(win) and not vim.api.nvim_buf_is_valid(buf))
  assert(not loading_window())
end)

resume_test("asks the same provider only once while it is loading", function(h)
  commands.resume("mock_agy")
  commands.resume("mock_agy")
  commands.resume()
  assert(#h.requests == 1 and h.requests[1].cancelled == 0 and #h.picks == 0)
  for i = #h.notes - 1, #h.notes do
    assert(h.notes[i]:find("still loading sessions from mock_agy", 1, true), vim.inspect(h.notes))
  end
  h.requests[1].finish(nil, saved)
  assert(#h.picks == 1)
  h.picks[1].choose(nil)
  assert(#h.opened == 0)
end)

resume_test("tells about providers that are unknown, broken, or cannot list", function(h)
  local options = require("huddle.config").options
  commands.resume("nobody")
  commands.resume("nobody", "some-id")
  assert(h.notes[1]:find("unknown provider: nobody", 1, true) and h.notes[2] == h.notes[1], vim.inspect(h.notes))
  t.with_stubs(options.providers, { mock_codex = { adapter = "codex", cmd = { "huddle-no-such-cli" } } }, function()
    commands.resume("mock_codex", "some-id")
    assert(h.notes[3]:find("huddle-no-such-cli", 1, true), vim.inspect(h.notes))
  end)
  drivers.get = function() return {} end
  commands.resume("mock_codex")
  assert(h.notes[4]:find("'mock_codex' does not support session listing", 1, true), vim.inspect(h.notes))
  t.with_stubs(options, { providers = {} }, function() commands.resume() end)
  assert(h.notes[5] == "no providers configured", vim.inspect(h.notes))
  assert(#h.requests == 0 and #h.picks == 0 and #h.opened == 0)
end)

resume_test("takes the provider of the chat, and opens the session there", function(h)
  local buf = vim.api.nvim_get_current_buf()
  view.get = function(b) return b == buf and { session = { provider_name = "mock_claude" } } or nil end
  commands.resume(nil, "some-id")
  assert(h.opened[1].provider == "mock_claude" and h.opened[1].load_session_id == "some-id" and h.opened[1].buf == buf, vim.inspect(h.opened))
  commands.resume()
  assert(#h.picks == 0 and h.requests[1].adapter == "claude", "no question which provider")
  -- A channel is not replaced, and does not say which provider is meant.
  view.get = function() return { session = { is_group = true, provider_name = "mock_claude" } } end
  commands.resume(nil, "other-id")
  assert(h.opened[2].provider == "mock_codex" and not h.opened[2].buf, vim.inspect(h.opened))
end)

---Run fn with the three mock providers only, and restore what is selected.
local function provider_test(name, fn)
  t.run_test("provider: " .. name, function()
    local config, state = require("huddle.config"), require("huddle.state")
    local all = config.options.providers
    local h = { notes = {}, picks = {}, config = config, state = state }
    local ok, err = xpcall(function()
      t.with_stubs(config.options, {
        providers = { mock_agy = all.mock_agy, mock_claude = all.mock_claude, mock_codex = all.mock_codex },
        default_provider = "mock_agy",
      }, function()
        t.with_stubs(util, { notify = function(msg) table.insert(h.notes, msg) end }, function()
          t.with_stubs(vim.ui, { select = function(items, opts, cb)
            table.insert(h.picks, { labels = vim.tbl_map(opts.format_item or tostring, items), choose = function(i) cb(items[i], i) end, cancel = function() cb(nil, nil) end })
          end }, function() fn(h) end)
        end)
      end)
    end, debug.traceback)
    state.set_disabled_providers({})
    if not ok then error(err, 0) end
  end)
end

local function same(got, want)
  assert(vim.deep_equal(got, want), vim.inspect(got))
end

provider_test("the picker switches several on and off, and saves only with Save", function(h)
  local function pick(n)
    t.wait_for(function() return #h.picks == n end, 1000, "picker " .. n)
    return h.picks[n]
  end
  vim.cmd("Huddle provider")
  same(pick(1).labels, { "Save", "[x] mock_agy", "[x] mock_claude", "[x] mock_codex" })
  pick(1).choose(2)
  same(pick(2).labels, { "Save", "[ ] mock_agy", "[x] mock_claude", "[x] mock_codex" })
  pick(2).cancel()
  same(h.config.selected_providers(), { "mock_agy", "mock_claude", "mock_codex" })

  vim.cmd("Huddle provider")
  pick(3).choose(2)
  pick(4).choose(3)
  pick(5).choose(4)
  pick(6).choose(1)
  assert(h.notes[1] == "select at least one provider", vim.inspect(h.notes))
  pick(7).choose(4)
  pick(8).choose(1)
  h.state._reset_cache()
  same(h.config.selected_providers(), { "mock_codex" })
  assert(h.notes[2] == "selected providers: mock_codex; new chats use mock_codex", vim.inspect(h.notes))
end)

provider_test("names on the command line are completed, checked, and selected", function(h)
  same(vim.fn.getcompletion("Huddle provider mock_c", "cmdline"), { "mock_claude", "mock_codex" })
  same(vim.fn.getcompletion("Huddle provider mock_claude mock_c", "cmdline"), { "mock_codex" })
  vim.cmd("Huddle provider mock_claude nobody")
  assert(h.notes[1]:find("unknown provider: nobody", 1, true) and #h.config.selected_providers() == 3)
  vim.cmd("Huddle provider mock_claude mock_codex")
  same(h.config.selected_providers(), { "mock_claude", "mock_codex" })
  same(vim.fn.getcompletion("Huddle chat mock_", "cmdline"), { "mock_claude", "mock_codex" })
  -- It can still be named, and a provider that is configured later is selected.
  assert(h.config.get_provider("mock_agy") == "mock_agy" and #h.config.provider_names() == 3)
  h.config.options.providers.later = { adapter = "codex" }
  assert(vim.list_contains(h.config.selected_providers(), "later"))
end)

provider_test("another one stands in for a default that is deselected or not installed", function(h)
  local workflows = require("huddle.workflows")
  assert(h.config.get_provider() == "mock_agy")
  h.state.set_disabled_providers({ "mock_agy", "mock_claude" })
  assert(h.config.get_provider() == "mock_codex" and h.config.get_provider("") == "mock_codex")
  assert(workflows.default_provider("dev", {}) == "mock_codex")
  assert(workflows.default_provider("dev", {}, "mock_claude") == "mock_codex", "provider of the workflow")
  local none, err = workflows.default_provider("dev", { model = "opus" }, "mock_claude")
  assert(not none and err:find(":Huddle provider", 1, true), "a model is only for its own provider")

  h.state.set_disabled_providers({})
  h.config.options.providers.mock_agy = { adapter = "agy", cmd = { "huddle-no-such-cli" } }
  assert(h.config.get_provider() == "mock_claude")
  local v = view.open({})
  assert(v and v._provider_name == "mock_claude" and h.notes[1]:find("mock_agy cannot be started", 1, true), vim.inspect(h.notes))
  vim.api.nvim_buf_delete(v.buf, { force = true })
  -- With nothing to stand in, the error is about the default.
  h.config.options.providers.mock_claude, h.config.options.providers.mock_codex = nil, nil
  assert(h.config.get_provider() == "mock_agy")
end)

provider_test("a removed selection is ignored, and what another Neovim saved is kept", function(h)
  h.state.set_disabled_providers({ "mock_agy", "mock_claude", "mock_codex" })
  assert(#h.config.selected_providers() == 3)
  local path = util.state_dir() .. "/state.json"
  vim.fn.writefile({ vim.json.encode({ last_models = { other = "m" }, disabled_providers = { "mock_agy" } }) }, path)
  h.state.set_last_model("mine", "n")
  same(h.config.selected_providers(), { "mock_claude", "mock_codex" })
  assert(h.state.get_last_model("other") == "m")
end)

provider_test("a deselected one does not review, and gets no new workers", function(h)
  local relay = require("huddle.relay")
  local source = view.open({ provider = "mock_agy" })
  source.session.blocks = { { id = "u", kind = "user", text = "Q" }, { id = "a", kind = "assistant", text = "A" } }
  local opened
  h.state.set_disabled_providers({ "mock_claude" })
  t.with_stubs(h.config.options, { review_provider = "mock_claude" }, function()
    t.with_stubs(view, { open = function(opts) opened = opts end }, relay.review)
  end)
  assert(opened and opened.provider == "mock_codex", vim.inspect({ opened, h.notes }))
  vim.api.nvim_buf_delete(source.buf, { force = true })
  t.with_group(function(c)
    c.open()
    h.state.set_disabled_providers({ "mock_claude" })
    local g = c.g
    same(g:_worker_providers("lead#01", "mock_codex"), { "mock_agy", "mock_codex" })
    same((g:delegate_choices({})), { "mock_agy", "mock_codex" })
  end)
end)

t.run_test(":Huddle ref confirms the inserted file or range after updating the last prompt", function()
  t.with_group(function(h)
    local file = vim.fn.bufadd(t.root .. "/README.md")
    vim.fn.bufload(file)
    local ref = "@" .. vim.fn.fnamemodify(vim.api.nvim_buf_get_name(file), ":.")
    vim.api.nvim_buf_call(file, function()
      local notes = {}
      t.with_stubs(util, { notify = function(msg, level)
        table.insert(notes, { msg, level, h.v:get_prompt_text() })
      end }, function()
        vim.cmd("Huddle ref")
        h.v:clear_prompt()
        vim.cmd("2,4Huddle ref")
      end)
      local range = ref .. ":L2-L4"
      assert(vim.deep_equal(notes, {
        { "inserted reference " .. ref, vim.log.levels.INFO, ref },
        { "inserted reference " .. range, vim.log.levels.INFO, range },
      }), vim.inspect(notes))
      assert(#h.g.messages == 0)
    end)
    vim.api.nvim_buf_delete(file, { force = true })
  end)
end)
