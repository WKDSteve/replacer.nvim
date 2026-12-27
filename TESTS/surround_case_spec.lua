-- Headless test: `:Surround` wraps the pattern as typed only. The replacement is one fixed string built from the
-- pattern, so a match in another casing ("Todo" for "todo") would come out rewritten. ripgrep is a stand-in here:
-- only the argument list it would be given is looked at.
-- Run:  nvim -l TESTS/surround_case_spec.lua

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

local argv
vim.fn.executable = function()
  return 1
end
vim.system = function(cmd, _, on_exit)
  argv = cmd
  if on_exit then
    on_exit({ code = 1, signal = 0, stdout = "", stderr = "" })
  end
  return { kill = function() end }
end

local file = vim.fn.tempname() .. ".md"
vim.fn.writefile({ "todo Todo TODO" }, file)
vim.cmd.edit(vim.fn.fnameescape(file))

require("replacer").setup({ smart_case = true, deps_popup = false, tree = false })
require("replacer.surround").register(require("replacer").run)

for _, command in ipairs({ "Surround! todo ** %", "Surround! todo ** % --smart-case" }) do
  argv = nil
  vim.cmd(command)
  vim.wait(5000, function()
    return argv ~= nil
  end)
  check(command .. ": rg is asked", argv ~= nil)
  check(
    command .. ": the search is not case-insensitive",
    argv ~= nil and not vim.tbl_contains(argv, "-S"),
    argv
  )
end

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
