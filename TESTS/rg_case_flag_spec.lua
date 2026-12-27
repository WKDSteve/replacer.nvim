-- Headless test: with `smart_case = false` ripgrep is told to search case-sensitively. Without the flag a
-- `--smart-case` or `--ignore-case` in the user's ripgrep config (RIPGREP_CONFIG_PATH) still applies, and matches in
-- other casings are replaced. ripgrep is a stand-in here: only the argument list is looked at.
-- Run:  nvim -l TESTS/rg_case_flag_spec.lua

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
vim.system = function(cmd)
  argv = cmd
  return {
    wait = function()
      return { code = 1, signal = 0, stdout = "", stderr = "" }
    end,
  }
end

local file = vim.fn.tempname()
vim.fn.writefile({ "todo" }, file)

local function args_for(smart_case)
  argv = nil
  require("replacer.rg").collect("todo", { file }, {
    literal = true,
    smart_case = smart_case,
    search_engine = "ripgrep",
    hidden = true,
    file_types = {},
    globs = {},
    exclude = {},
  })
  return argv or {}
end

local off = args_for(false)
check("smart_case off: --case-sensitive", vim.tbl_contains(off, "--case-sensitive"), off)
check("smart_case off: no -S", not vim.tbl_contains(off, "-S"), off)

local on = args_for(true)
check("smart_case on: -S", vim.tbl_contains(on, "-S"), on)
check("smart_case on: not case-sensitive", not vim.tbl_contains(on, "--case-sensitive"), on)

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
