-- Headless test: `.git` stays out of a folder search whatever `--glob` the user gives. In ripgrep the later glob
-- wins, so the exclude has to come after the user's; the native backend also leaves out the `.git` file of a
-- worktree or submodule. A file that is named as the scope is treated as before. ripgrep is a stand-in here: only
-- the argument lists are looked at.
-- Run:  nvim -l TESTS/rg_git_exclude_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, dep in ipairs({ "resolve_lib_nvim", "resolve_ui_nvim" }) do
  if not dofile(dir .. "/" .. dep .. ".lua")() then
    print("FAIL  cannot locate a runtime dependency of replacer.nvim (" .. dep .. ").")
    os.exit(1)
  end
end

local pass, fail = 0, 0
local function check(name, cond, extra)
  if cond then
    pass = pass + 1
    print("PASS  " .. name)
  else
    fail = fail + 1
    print("FAIL  " .. name .. (extra and ("  -> " .. vim.inspect(extra)) or ""))
  end
end

local calls = {}
vim.fn.executable = function()
  return 1
end
vim.system = function(cmd)
  calls[#calls + 1] = cmd
  return {
    wait = function()
      return { code = 1, signal = 0, stdout = "", stderr = "" }
    end,
  }
end

local rg = require("replacer.rg")

local root = vim.fn.tempname()
vim.fn.mkdir(root .. "/.git", "p")
vim.fn.mkdir(root .. "/sub", "p")
vim.fn.writefile({ "todo" }, root .. "/a.txt")
vim.fn.writefile({ "todo" }, root .. "/.git/config")
vim.fn.writefile({ "todo" }, root .. "/sub/.git")

local function cfg(engine, extra)
  return vim.tbl_extend("force", {
    literal = true,
    smart_case = false,
    search_engine = engine,
    hidden = true,
    exclude_git_dir = true,
    file_types = {},
    globs = {},
    exclude = {},
  }, extra or {})
end

--- The values of the `--glob` arguments, in order.
local function globs(argv)
  local out = {}
  for i, arg in ipairs(argv or {}) do
    if arg == "--glob" then
      out[#out + 1] = argv[i + 1]
    end
  end
  return out
end

local filters = { globs = { "*" }, exclude = { "vendor" } }

-- ripgrep, a folder
rg.collect("todo", { root }, cfg("ripgrep", filters))
local got = globs(calls[#calls])
check("ripgrep: the .git exclude is the last glob", got[#got] == "!.git", got)
check("ripgrep: the user's glob is there", vim.tbl_contains(got, "*"), got)

rg.collect("todo", { root }, cfg("ripgrep", { globs = { "*" }, exclude_git_dir = false }))
got = globs(calls[#calls])
check("ripgrep: no .git exclude when it is switched off", not vim.tbl_contains(got, "!.git"), got)

-- ripgrep, a named file: the listing that applies --glob to it keeps the user's glob on top
calls = {}
rg.collect("todo", { root .. "/sub/.git" }, cfg("ripgrep", { globs = { "*" } }))
got = globs(calls[1])
check("named file: listed with --files", calls[1] and calls[1][2] == "--files", calls[1])
check("named file: the user's glob still wins", vim.deep_equal(got, { "!.git", "*" }), got)

-- the native backend walks the folder itself
local function found(extra, scope)
  local out = {}
  for _, it in ipairs(rg.collect("todo", { scope or root }, cfg("vimgrep", extra))) do
    out[#out + 1] = (it.path:gsub("\\", "/"):sub(#(root:gsub("\\", "/")) + 2))
  end
  table.sort(out)
  return table.concat(out, ",")
end

local names = found()
check("vimgrep: .git directory and .git file are left out", names == "a.txt", names)
names = found({ globs = { "*" } })
check("vimgrep: also with a glob that matches them", names == "a.txt", names)
names = found({ exclude_git_dir = false })
check("vimgrep: both are searched when switched off", names == ".git/config,a.txt,sub/.git", names)
names = found(nil, root .. "/sub/.git")
check("vimgrep: a named .git file is still searched", names == "sub/.git", names)

vim.fn.delete(root, "rf")

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
