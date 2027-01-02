---Security and boundary tests for huddle.readonly.
local t = require("helpers")
local readonly = require("huddle.readonly")

local root = t.root
local assert_true = t.assert_true
local run_test = t.run_test

run_test("readonly: URL checks block SSRF, IPv6, encoded IPs, private suffixes, and non-HTTP schemes", function()
  local blocked_urls = {
    "",
    "http://[::1]/",
    "http://[::1]:8080/secret",
    "http://[fe80::1]/",
    "http://2130706433/",
    "http://0x7f000001/",
    "http://0177.0.0.1/",
    "http://127.0.0.1:8080/",
    "http://localhost/",
    "HTTP://LOCALHOST/admin",
    "http://sub.localhost:3000/",
    "https://api.internal/v1",
    "https://router.lan/",
    "https://printer.home/",
    "https://1.0.0.127.in-addr.arpa/",
    "https://box.local/",
    "https://example.com./",
    "ftp://example.com/file",
    "gopher://example.com/",
    "file:///etc/passwd",
    "https:///etc/passwd",
    "https://user:pass@example.com/",
    "http://example.com@127.0.0.1/",
  }
  for _, url in ipairs(blocked_urls) do
    for _, tool in ipairs({ "WebFetch", "read_url", "read_url_content", "fetch_url" }) do
      assert_true(not readonly.request(tool, { url = url }, root), tool .. " must block " .. url)
      assert_true(not readonly.request(tool, { Url = url }, root), tool .. " (Url) must block " .. url)
    end
    if url ~= "" then
      assert_true(not readonly.command("curl -s '" .. url .. "'", root), "curl must block " .. url)
    end
  end

  -- Public URLs allowed across all web page tool aliases, and search_web/WebSearch allowed.
  for _, tool in ipairs({ "WebFetch", "read_url", "read_url_content", "fetch_url" }) do
    assert_true(readonly.request(tool, { url = "https://example.com/docs" }, root), tool .. " url should be allowed")
    assert_true(readonly.request(tool, { Url = "https://example.com:443/docs" }, root), tool .. " Url should be allowed")
    assert_true(readonly.request(tool, { url = "https://example.com/a", Url = "https://example.com/a" }, root), tool .. " matching url/Url")
    assert_true(not readonly.request(tool, { url = "https://example.com/a", Url = "https://example.com/b" }, root), tool .. " mismatched url/Url must be blocked")
  end
  for _, tool in ipairs({ "WebSearch", "search_web" }) do
    assert_true(readonly.request(tool, { query = "neovim lua" }, root), tool .. " should be allowed")
    assert_true(readonly.request(tool, nil, root), tool .. " with nil input should be allowed")
  end
  assert_true(not readonly.request("unknown_tool", { url = "https://example.com" }, root), "unknown tool must be blocked")
end)

run_test("readonly: Claude Bash dangerouslyDisableSandbox and agy BypassSandbox are always blocked", function()
  assert_true(readonly.request("Bash", { command = "git status" }, root), "plain Bash git status allowed")
  assert_true(not readonly.request("Bash", { command = "git status", dangerouslyDisableSandbox = true }, root), "dangerouslyDisableSandbox must be blocked")
  assert_true(not readonly.request("Bash", { command = "curl -s https://example.com", dangerouslyDisableSandbox = true }, root), "dangerouslyDisableSandbox with curl must be blocked")
  assert_true(not readonly.request("Bash", { command = "git status" }, root, false), "unknown shell cwd (false) must be blocked")
  assert_true(not readonly.request("Bash", { command = 123 }, root), "non-string command must be blocked")

  assert_true(readonly.request("run_command", { CommandLine = "git status", Cwd = root }, root), "plain agy run_command allowed")
  assert_true(not readonly.request("run_command", { CommandLine = "git status", BypassSandbox = true }, root), "BypassSandbox must be blocked")
  assert_true(not readonly.request("run_command", { CommandLine = "cat a", Cwd = "/tmp" }, root), "agy Cwd outside root must be blocked")
end)

run_test("readonly: curl option value boundaries, multi-URL checks, and headers", function()
  for _, allowed in ipairs({
    "curl -s https://example.com",
    "curl -sSfI --compressed --max-time 10 --connect-timeout 5 --retry 2 -A 'agent/1.0' https://example.com/a",
    "curl -H 'Accept: application/json' -H 'Accept-Language: en-US' https://example.com",
    "curl --header 'accept-encoding: gzip' https://example.com https://docs.example.org/page",
  }) do
    assert_true(readonly.command(allowed, root), "curl should allow: " .. allowed)
  end

  for _, blocked in ipairs({
    "curl -s",
    "curl --silent --head",
    "curl https://example.com -m",
    "curl https://example.com --max-time",
    "curl https://example.com -A",
    "curl https://example.com --user-agent",
    "curl https://example.com --header",
    "curl -H 'Authorization: Bearer tok' https://example.com",
    "curl -H 'X-Forwarded-For: 127.0.0.1' https://example.com",
    "curl -s https://example.com http://127.0.0.1/",
    "curl -sSL https://example.com",
    "curl -sSo out.txt https://example.com",
    "curl --unknown-flag https://example.com",
  }) do
    assert_true(not readonly.command(blocked, root), "curl must block: " .. blocked)
  end
end)

run_test("readonly: quoting, escape, operator, path-option, and shell_command boundaries", function()
  for _, allowed in ipairs({
    [[rg "a \"quoted\" \\ \$ \`" lua]],
    [[rg 'literal $HOME !bang `tick`' lua]],
    [[cat README.md 2>/dev/null | head -n 5]],
    [[cat README.md 2>&1 | wc -l]],
    [[git status; git diff --stat]],
    [[ls -la lua && pwd]],
  }) do
    assert_true(readonly.command(allowed, root), "command should allow: " .. allowed)
  end

  for _, blocked in ipairs({
    "| cat README.md",
    "&& cat README.md",
    "; cat README.md",
    "cat README.md || | head -1",
    [[rg "history!expansion" lua]],
    [[rg "unclosed quote lua]],
    [[rg 'unclosed single lua]],
    "cat --file=/etc/passwd",
    "head -f../secret",
    "cat -C/etc/passwd",
    "cat README.md > /tmp/out",
    "cat README.md 1>/tmp/out",
    "cat README.md < /etc/passwd",
    "cat README.md\t$(id)",
    "git diff --ext-diff",
    "git diff --e",
    "rg --hostname-bin=sh a",
    "ls --dereference-command-line lua",
  }) do
    assert_true(not readonly.command(blocked, root), "command must block: " .. blocked)
  end

  -- shell_command wrapper variants
  for _, allowed in ipairs({
    "/bin/sh -c 'git status'",
    "/usr/bin/bash -c 'cat README.md | wc -l'",
    "zsh -lc 'rg -n foo lua'",
    "bash -lc 'ls -la lua'",
  }) do
    assert_true(readonly.shell_command(allowed, root), "shell_command should allow: " .. allowed)
  end

  for _, blocked in ipairs({
    "/bin/bash -x 'cat README.md'",
    "/bin/bash -l 'cat README.md'",
    "/bin/sh -ic 'cat README.md'",
    "/bin/sh -c 'cat /etc/passwd'",
    "/bin/sh -c 'cat README.md' extra_arg",
    "/bin/sh -c 'cat README.md'; rm x",
    "fish -c 'cat README.md'",
    123,
  }) do
    assert_true(not readonly.shell_command(blocked, root), "shell_command must block: " .. tostring(blocked))
  end
end)

run_test("readonly: relative working directories follow links and keep git at the session root", function()
  local dir = vim.fn.tempname()
  local project = dir .. "/project"
  vim.fn.mkdir(project .. "/sub", "p")
  local ok, err = pcall(function()
    vim.fn.writefile({ "inside" }, project .. "/sub/info")
    vim.fn.mkdir(dir .. "/project-other", "p")
    assert(vim.uv.fs_symlink(project .. "/sub", project .. "/inside", { dir = true }))
    assert(vim.uv.fs_symlink(dir .. "/project-other", project .. "/outside", { dir = true }))
    assert(readonly.request("Bash", { command = "cat info" }, project, "inside"))
    assert(not readonly.request("Bash", { command = "pwd" }, project, "outside"))
    assert(not readonly.request("run_command", { CommandLine = "pwd", Cwd = "outside" }, project))
    assert(not readonly.shell_command("bash -lc 'git status'", project, "inside"))
    assert(readonly.shell_command("bash -lc 'git status'", project, "."))
  end)
  vim.fn.delete(dir, "rf")
  assert(ok, err)
end)
