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

local completion = vim.fn.getcompletion("ReplaceDebug ", "cmdline")
check(
  "completion offers only inspect and analyze",
  vim.deep_equal(completion, { "inspect", "analyze" })
)
local definition = vim.api.nvim_get_commands({}).ReplaceDebug.definition
check("desc no longer mentions the flag", not definition:find("flag", 1, true))

local dbg = require("replacer.debug")
check("no enable()/disable()/status() left", not (dbg.enable or dbg.disable or dbg.status))

local notify = require("replacer.util.notify")
local messages = {}
local orig_info, orig_warn = notify.info, notify.warn
notify.info = function(msg)
  messages[#messages + 1] = { "info", msg }
end
notify.warn = function(msg)
  messages[#messages + 1] = { "warn", msg }
end

local usage = "Usage: :ReplaceDebug {inspect|analyze <line> <pattern>}"
for _, gone in ipairs({ "on", "off", "status", "enable", "disable" }) do
  messages = {}
  vim.cmd("ReplaceDebug " .. gone)
  local got = messages[1] or {}
  check(
    ("removed '%s' warns and names the usage"):format(gone),
    #messages == 1
      and got[1] == "warn"
      and got[2] == ("Unknown :ReplaceDebug argument '%s'. %s"):format(gone, usage)
  )
end

for _, bare in ipairs({ "", "analyze" }) do
  messages = {}
  vim.cmd("ReplaceDebug " .. bare)
  local got = messages[1] or {}
  check(
    ("'ReplaceDebug %s' prints the usage"):format(bare),
    #messages == 1 and got[1] == "info" and got[2] == usage
  )
end
notify.info, notify.warn = orig_info, orig_warn

print(string.format("\n=== %d passed, %d failed ===", pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
