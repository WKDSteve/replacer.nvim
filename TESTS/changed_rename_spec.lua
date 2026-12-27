-- Headless test: --also-rename-file together with --changed and a single file as scope offers the rename, as without
-- --changed. A folder as scope still renames nothing. Real git and real files in a temp folder, native search backend.
-- Run:  nvim -l TESTS/changed_rename_spec.lua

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
    print("FAIL  " .. name .. (extra ~= nil and ("  -> " .. vim.inspect(extra)) or ""))
  end
end

if vim.fn.executable("git") ~= 1 then
  print("n/a  git is not installed")
  return
end

vim.o.swapfile = false
local replacer = require("replacer")
local command = require("replacer.command")
replacer.setup({ search_engine = "vimgrep" })

local asked = {}
require("ui.kit.confirm").open = function(opts)
  asked[#asked + 1] = opts.question
  opts.on_answer(true)
end

local root = vim.fs.normalize(vim.fn.tempname())

local function exists(path)
  return vim.fn.filereadable(path) == 1
end

local function text(path)
  return exists(path) and table.concat(vim.fn.readfile(path), "\n") or nil
end

--- A fresh repository with two untracked files whose name and content hold "widget".
local function repo(name)
  local top = root .. "/" .. name
  vim.fn.mkdir(top, "p")
  vim.fn.system({ "git", "-C", top, "init", "-q" })
  vim.fn.writefile({ "local widget = 1" }, top .. "/widget.lua")
  vim.fn.writefile({ "local widget = 2" }, top .. "/widget_other.lua")
  return top
end

local function run(args)
  local ended = false
  local ok, request, err = command.parse_request(args, { bang = true })
  assert(ok, err)
  request.on_end = function()
    ended = true
  end
  asked = {}
  replacer.run(request)
  vim.wait(10000, function()
    return ended
  end, 20)
  -- the rename is asked and done before the run ends
  return ended
end

local function renames()
  return vim.tbl_filter(function(q)
    return q:find("Also rename", 1, true) ~= nil
  end, asked)
end

for _, case in ipairs({
  { name = "plain", flags = "" },
  { name = "changed", flags = " --changed" },
}) do
  local top = repo(case.name)
  check(
    case.name .. ": the run ends",
    run(("widget gadget %s/widget.lua --also-rename-file%s"):format(top, case.flags))
  )
  check(case.name .. ": the rename is offered", #renames() == 1, asked)
  check(
    case.name .. ": renamed, with the new content",
    text(top .. "/gadget.lua") == "local gadget = 1"
  )
  check(case.name .. ": the old name is gone", not exists(top .. "/widget.lua"))
  check(
    case.name .. ": the other file is as it was",
    text(top .. "/widget_other.lua") == "local widget = 2"
  )
end

-- a folder as scope: --also-rename-file is for one file only
local top = repo("folder")
check("folder: the run ends", run(("widget gadget %s --also-rename-file --changed"):format(top)))
check("folder: no rename is offered", #renames() == 0, asked)
check(
  "folder: the names stay, the contents are replaced",
  text(top .. "/widget.lua") == "local gadget = 1"
    and text(top .. "/widget_other.lua") == "local gadget = 2"
)

vim.fn.delete(root, "rf")

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
