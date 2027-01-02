local t = require("helpers")

t.run_test("virtual lines: guard chat windows against conceal callbacks on Neovim 0.13.0", function()
  if not vim.version.eq(vim.version(), "0.13.0") then
    return t.skip("requires Neovim 0.13.0")
  end
  t.with_group(function(h)
    local global = vim.go.conceallevel
    vim.api.nvim_set_current_buf(h.v.buf)
    local first = vim.api.nvim_get_current_win()
    vim.wo[first][0].conceallevel = 2
    vim.cmd("split")
    local second = vim.api.nvim_get_current_win()
    vim.wo[second][0].conceallevel = 3
    h.v:render_now()
    for _, win in ipairs({ first, second }) do
      t.assert_true(vim.wo[win].conceallevel == 1, "limit conceal in every chat window")
    end
    vim.wo[first][0].conceallevel = 0
    vim.cmd("enew")
    vim.wo[second][0].conceallevel = 2
    h.v:render_now()
    t.assert_true(vim.wo[first].conceallevel == 0, "respect disabled conceal")
    t.assert_true(vim.wo[second].conceallevel == 2 and vim.go.conceallevel == global, "leave other buffers and defaults alone")
    vim.cmd("close")
  end)
end)
