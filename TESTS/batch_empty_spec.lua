-- Headless test: in the line format of :ReplaceBatch, "old => " (nothing after the arrow) is an empty replacement; how
-- every other line is read stays as it was. The end-to-end part runs :ReplaceBatch! on files in a temp folder with the
-- native search backend.
-- Run:  nvim -l TESTS/batch_empty_spec.lua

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
local batch = require("replacer.batch")
replacer.setup({ search_engine = "vimgrep" })

-- one line -> the pair it is read as; false = the input is rejected
local function read_as(line, old, new)
  local pairs_list, err = batch.parse(line)
  local got = pairs_list and pairs_list[1]
  if old == false then
    check(("%q is rejected"):format(line), pairs_list == nil and err ~= nil, pairs_list)
  else
    check(
      ("%q is read as %q -> %q"):format(line, old, new),
      got ~= nil and #pairs_list == 1 and got.old == old and got.new == new,
      pairs_list or err
    )
  end
end

-- the empty replacement
read_as("old => ", "old", "")
read_as("old => \r\n", "old", "")
read_as("old =>    ", "old", "")
read_as("old =>\t", "old", "")
read_as("  old => ", "old", "")
read_as("two words => ", "two words", "")

-- nothing below changed with it
read_as("old => new", "old", "new")
read_as("old => new   ", "old", "new")
read_as("old => new\r\n", "old", "new")
read_as("old =>   new", "old", "  new")
read_as("old  => new", "old ", "new")
read_as("a => b => ", "a", "b =>")
read_as("old =>", false)
read_as("old =>\r\n", false)
read_as("old=> ", false)
read_as("=> ", false)
read_as(" => ", false)
read_as("=> new", false)
read_as("no separator here", false)

local one = batch.parse("# gone => \n\nx => \ny => z\n")
check(
  "comments and blank lines are still skipped",
  one ~= nil and #one == 2 and one[1].old == "x" and one[1].new == "" and one[2].new == "z",
  one
)

local _, err = batch.parse("x => y\nold =>")
check(
  "the rejection says which line and how to write an empty replacement",
  err ~= nil and err:find("line 2", 1, true) ~= nil and err:find("after =>", 1, true) ~= nil,
  err
)

-- end to end: a CRLF pair file, one deletion and one replacement, nothing else touched
local tmp = vim.fs.normalize(vim.fn.tempname())
local src = tmp .. "/src"
vim.fn.mkdir(src, "p")
local function write(path, content)
  local fh = assert(io.open(path, "wb"))
  fh:write(content)
  fh:close()
end
local function read(path)
  local fh = io.open(path, "rb")
  if not fh then
    return nil
  end
  local content = fh:read("*a")
  fh:close()
  return content
end
write(src .. "/a.txt", "keep drop keep\nbeta\n")
write(src .. "/b.txt", "untouched\n")
write(tmp .. "/outside.txt", "drop beta\n")
write(tmp .. "/pairs.txt", "drop => \r\nbeta => two\r\n")

require("replacer.batch").register(replacer.run)
require("ui.kit.confirm").open = function(opts)
  opts.on_answer(true)
end

local ended = 0
vim.api.nvim_create_autocmd("User", {
  pattern = replacer.DONE_EVENT,
  callback = function()
    ended = ended + 1
  end,
})
vim.cmd(("ReplaceBatch! %s %s"):format(tmp .. "/pairs.txt", src))
vim.wait(10000, function()
  return ended >= 2
end, 20)

check(
  "the match is deleted, the next pair runs",
  read(src .. "/a.txt") == "keep  keep\ntwo\n",
  read(src .. "/a.txt")
)
check("a file without a match is as it was", read(src .. "/b.txt") == "untouched\n")
check("a file outside the scope is as it was", read(tmp .. "/outside.txt") == "drop beta\n")

vim.fn.delete(tmp, "rf")

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
