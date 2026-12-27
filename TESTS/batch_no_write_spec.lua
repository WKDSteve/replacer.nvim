-- Headless test: :ReplaceBatch asks "Apply N pairs?" only when something is going to be written. --dry, --export,
-- --to-quickfix and --to-loclist write nothing to the searched files, so there is no question; a real run still asks.
-- Temp folder, native search backend.
-- Run:  nvim -l TESTS/batch_no_write_spec.lua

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

local replacer = require("replacer")
replacer.setup({ search_engine = "vimgrep", confirm_all = true, confirm_wide_scope = true })
require("replacer.batch").register(replacer.run)

local asked = {}
require("ui.kit.confirm").open = function(opts)
  asked[#asked + 1] = opts.question
  opts.on_answer(false)
end

local tmp = vim.fs.normalize(vim.fn.tempname())
local src = tmp .. "/src"
vim.fn.mkdir(src, "p")
vim.fn.writefile({ "alpha", "beta" }, src .. "/a.txt")
vim.fn.writefile({ "alpha => one", "beta => two" }, tmp .. "/pairs.txt")

local ended = 0
vim.api.nvim_create_autocmd("User", {
  pattern = replacer.DONE_EVENT,
  callback = function()
    ended = ended + 1
  end,
})

--- Run the batch and give every pair time to end (none does when the question was answered "no").
local function run(flags)
  asked, ended = {}, 0
  vim.fn.setqflist({}, "r")
  vim.fn.setloclist(0, {}, "r")
  vim.cmd(("ReplaceBatch %s %s %s"):format(tmp .. "/pairs.txt", src, flags))
  vim.wait(#asked > 0 and 100 or 10000, function()
    return ended >= 2
  end, 20)
  pcall(vim.cmd, "silent! only")
end

local function untouched()
  return table.concat(vim.fn.readfile(src .. "/a.txt"), "\n") == "alpha\nbeta"
end

for _, flags in ipairs({
  "--dry",
  "--export=" .. tmp .. "/plan.patch",
  "--to-quickfix",
  "--to-loclist",
}) do
  local name = flags:match("^%-%-[%a-]+")
  run(flags)
  check(name .. ": no question", #asked == 0, asked)
  check(name .. ": every pair ran", ended == 2, ended)
  check(name .. ": nothing written to the file", untouched())
end

check(
  "--export: a plan per pair",
  vim.fn.filereadable(tmp .. "/plan-1.patch") == 1
    and vim.fn.filereadable(tmp .. "/plan-2.patch") == 1
)

run("")
check(
  "a real run still asks",
  #asked == 1 and asked[1]:find("Apply 2 replace pair", 1, true) ~= nil,
  asked
)
check("answered with no: nothing written", untouched() and ended == 0, ended)

vim.fn.delete(tmp, "rf")

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
