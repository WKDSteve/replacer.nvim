-- :ReplaceDebug is promised by the docs: setup() must create it.
-- Run:  nvim -l TESTS/debug_command_spec.lua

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

local pass, fail = 0, 0
local function check(name, cond)
  if cond then
    pass = pass + 1
    print("PASS  " .. name)
  else
    fail = fail + 1
    print("FAIL  " .. name)
  end
end

check("not there before setup()", vim.fn.exists(":ReplaceDebug") == 0)
require("replacer").setup({ deps_popup = false })
check("setup() creates :ReplaceDebug", vim.fn.exists(":ReplaceDebug") == 2)

print(string.format("\n=== %d passed, %d failed ===", pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
