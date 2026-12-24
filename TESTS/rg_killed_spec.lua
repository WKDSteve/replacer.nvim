-- Headless test: a ripgrep ended by a signal (the OOM killer, a cancelled search) is a
-- failed search. vim.system reports it as `code = 0, signal = N` with the matches up to
-- that point, so a replacement would have run over part of the files as if over all.
-- Run:  nvim -l TESTS/rg_killed_spec.lua

-- Windows: nobody ends a process with a signal from outside, but the cancel does (libuv's kill),
-- and there it is `code = 1, signal = 15`: rg's own "no match".
local windows = vim.fn.has("win32") == 1

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
if not dofile(dir .. "/resolve_lib_nvim.lua")() then
  print("FAIL  cannot locate lib.nvim (a runtime dependency of replacer.nvim).")
  os.exit(1)
end
if not dofile(dir .. "/resolve_ui_nvim.lua")() then
  print("FAIL  cannot locate ui.nvim (a runtime dependency of replacer.nvim).")
  os.exit(1)
end

local rg = require("replacer.rg")

local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then
    pass = pass + 1
    print("PASS  " .. name)
  else
    fail = fail + 1
    print("FAIL  " .. name .. (extra and ("  -> " .. tostring(extra)) or ""))
  end
end

local cfg = {
  literal = true,
  search_engine = "ripgrep",
  hidden = true,
  file_types = {},
  globs = {},
  exclude = {},
}

-- A real `rg` on PATH: one match, then it dies (or waits to be stopped).
local bin = vim.fn.tempname()
vim.fn.mkdir(bin, "p")
local MATCH = vim.json.encode({
  type = "match",
  data = {
    path = { text = "/x/first.txt" },
    lines = { text = "foo here\n" },
    line_number = 1,
    absolute_offset = 0,
    submatches = { { match = { text = "foo" }, start = 0, ["end"] = 3 } },
  },
})
local real_system = vim.system
local function fake_rg(last)
  if windows then
    -- no shell script can stand in there: a Neovim that prints the match and waits
    local script = bin .. "/rg.lua"
    vim.fn.writefile({
      ("io.stdout:write(%q, string.char(10))"):format(MATCH),
      "io.stdout:flush()",
      "vim.wait(4000)",
    }, script)
    vim.system = function(_, opts, on_exit)
      local argv = { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", script }
      return real_system(argv, opts, on_exit)
    end
    return
  end
  vim.fn.writefile({ "#!/bin/sh", "cat <<'EOF'", MATCH, "EOF", last }, bin .. "/rg")
  vim.uv.fs_chmod(bin .. "/rg", 493)
end
local path = vim.env.PATH
if not windows then
  vim.env.PATH = bin .. ":" .. path
end

---@param start fun(on_done: fun(items: table|nil, err: table|nil))
local function wait_for(start)
  local got
  start(function(items, err)
    got = { items = items, err = err }
  end)
  vim.wait(5000, function()
    return got ~= nil
  end, 20)
  return got or {}
end
local function async(on_done)
  rg.collect_async("foo", { "/x" }, cfg, on_done)
end
local function streaming(on_done)
  rg.collect_streaming("foo", { "/x" }, cfg, function() end, on_done)
end

if not windows then
  fake_rg("exit 0")
  local items, err = rg.collect("foo", { "/x" }, cfg)
  check("control: a search that ends has its match", err == nil and #items == 1, vim.inspect(err))

  fake_rg("kill -9 $$")
  items, err = rg.collect("foo", { "/x" }, cfg)
  check("sync: a killed rg is an error", err ~= nil and err.type == "SearchError")
  check("sync: ... and has no matches", #items == 0, #items)
  for name, start in pairs({ async = async, streaming = streaming }) do
    local got = wait_for(start)
    check(name .. ": a killed rg is an error", got.err ~= nil and got.err.type == "SearchError")
    check(name .. ": ... and has no matches", got.items == nil)
  end
end

-- The user's own cancel ends rg with SIGTERM.
local progress_mod = require("lib.nvim.progress")
local real_create = progress_mod.create
progress_mod.create = function()
  local handle = { update = function() end, finish = function() end, cancel = function() end }
  function handle:on_cancel(fn)
    vim.defer_fn(function()
      self.cancelled = true
      fn()
    end, windows and 1000 or 200) -- after the match, a Neovim takes a while to start
  end
  return handle
end
fake_rg("exec sleep 4")
for name, start in pairs({ async = async, streaming = streaming }) do
  local got = wait_for(start)
  check(
    name .. ": a cancelled search says so",
    got.err ~= nil and tostring(got.err.message):find("cancelled", 1, true) ~= nil,
    vim.inspect(got)
  )
end
progress_mod.create = real_create
vim.system = real_system

vim.env.PATH = path
vim.fn.delete(bin, "rf")

print(string.format("\n=== %d passed, %d failed ===", pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
