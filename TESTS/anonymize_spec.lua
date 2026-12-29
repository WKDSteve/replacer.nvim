-- Headless test: :[range]Anonymize replaces in the lines of the range only, without a range in the whole buffer.
-- Run:  nvim -l TESTS/anonymize_spec.lua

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

if not pcall(require, "lib.nvim.anonymize") then
  print("n/a  this lib.nvim has no lib.nvim.anonymize")
  os.exit(0)
end

require("replacer.anonymize").register()

local function fresh()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "from jane.doe@acme.example",
    "server 10.20.30.40",
    "to john.roe@acme.example",
  })
  return buf
end

local function lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local buf = fresh()
vim.cmd("1,2Anonymize")
check(
  "the lines of the range",
  lines(buf)[1] == "from [E-Mail]" and lines(buf)[2] == "server [IP]",
  lines(buf)
)
check("the line outside stays", lines(buf)[3] == "to john.roe@acme.example", lines(buf))

buf = fresh()
vim.cmd("Anonymize nolocations")
check("without a range the whole buffer", lines(buf)[3] == "to [E-Mail]", lines(buf))
check(
  "nolocations keeps the address of a machine",
  lines(buf)[2] == "server 10.20.30.40",
  lines(buf)
)

buf = fresh()
vim.bo[buf].modifiable = false
pcall(vim.cmd, "Anonymize") -- the error is told as a message, which headless raises
check(
  "a buffer that cannot be changed stays",
  lines(buf)[1]:find("jane", 1, true) ~= nil,
  lines(buf)
)

print(("\n%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
