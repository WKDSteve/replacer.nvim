-- Headless test: the native backend leaves binary files alone when it walks a folder, as ripgrep does. A match in an
-- image or an archive would else be replaced, and the file rewritten with another length. A file that is named as the
-- scope is still searched, again as with ripgrep.
-- Run:  nvim -l TESTS/vimgrep_binary_spec.lua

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

local rg = require("replacer.rg")

local root = vim.fn.tempname()
vim.fn.mkdir(root, "p")
local function write(name, bytes)
  local fh = assert(io.open(root .. "/" .. name, "wb"))
  fh:write(bytes)
  fh:close()
end
write("text.txt", "needle\n")
write("image.bin", "needle\n\0\0PNG\n")

local cfg = {
  literal = true,
  search_engine = "vimgrep",
  hidden = true,
  safe_mode = false,
  file_types = {},
  globs = {},
  exclude = {},
}

local function names(items)
  local out = {}
  for _, it in ipairs(items or {}) do
    out[#out + 1] = vim.fn.fnamemodify(it.path, ":t")
  end
  table.sort(out)
  return table.concat(out, ",")
end

local found = names(rg.collect("needle", { root }, cfg))
check("a folder: the binary file is left out", found == "text.txt", found)

local async
rg.collect_async("needle", { root }, cfg, function(items)
  async = items
end)
vim.wait(10000, function()
  return async ~= nil
end)
check("a folder, async: the same", names(async) == "text.txt", names(async))

found = names(rg.collect("needle", { root .. "/image.bin" }, cfg))
check("a named file is searched", found == "image.bin", found)

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
