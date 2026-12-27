-- Headless test: `:ReplaceBatch --export=<path>` keeps the plan of every pair. Each pair is its own run, so under one
-- name each would overwrite the plan before and only the last one would be left; the files are numbered instead.
-- The pairs run through the real pipeline with the native search backend.
-- Run:  nvim -l TESTS/batch_export_spec.lua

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

local replacer = require("replacer")
local batch = require("replacer.batch")
replacer.setup({ search_engine = "vimgrep" })

local tmp = vim.fn.tempname():gsub("\\", "/")
local src = tmp .. "/src"
vim.fn.mkdir(src, "p")
vim.fn.writefile({ "alpha", "beta" }, src .. "/a.txt")
local pairs_file = tmp .. "/pairs.txt"

local function exists(path)
  return vim.fn.filereadable(path) == 1
end

local function text(path)
  return exists(path) and table.concat(vim.fn.readfile(path), "\n") or ""
end

--- Run the batch with `--export=out` and wait for the end of every pair.
local function export_batch(lines, out)
  vim.fn.writefile(lines, pairs_file)
  local ended = 0
  local id = vim.api.nvim_create_autocmd("User", {
    pattern = replacer.DONE_EVENT,
    callback = function()
      ended = ended + 1
    end,
  })
  batch.run(pairs_file, src, {
    old = "",
    new = "",
    scope = "",
    all = false,
    dry = true,
    export = out,
    line_range = nil,
    overrides = {},
    filters = { file_types = {}, globs = {}, exclude = {} },
  }, replacer.run)
  vim.wait(10000, function()
    return ended >= #lines
  end, 20)
  vim.api.nvim_del_autocmd(id)
end

-- two pairs, a patch: one file each
export_batch({ "alpha => one", "beta => two" }, tmp .. "/plan.patch")
check(
  "patch: the plan of the first pair",
  text(tmp .. "/plan-1.patch"):find("+one", 1, true) ~= nil
)
check(
  "patch: the plan of the second pair",
  text(tmp .. "/plan-2.patch"):find("+two", 1, true) ~= nil
)
check("patch: nothing under the plain name", not exists(tmp .. "/plan.patch"))

-- the extension decides the format, so the number goes before it
export_batch({ "alpha => one", "beta => two" }, tmp .. "/plan.json")
for i, new in ipairs({ "one", "two" }) do
  local ok, doc = pcall(vim.json.decode, text(tmp .. "/plan-" .. i .. ".json"))
  check("json: plan " .. i, ok and doc.new_text == new, doc)
end

-- no extension, and a folder with a dot in its name
export_batch({ "alpha => one", "beta => two" }, tmp .. "/v1.0/plan")
check(
  "no extension: the number at the end",
  exists(tmp .. "/v1.0/plan-1") and exists(tmp .. "/v1.0/plan-2")
)

-- one pair: the name as given
export_batch({ "alpha => one" }, tmp .. "/single.patch")
check(
  "one pair: the name as given",
  exists(tmp .. "/single.patch") and not exists(tmp .. "/single-1.patch")
)

check("nothing was replaced", text(src .. "/a.txt") == "alpha\nbeta", text(src .. "/a.txt"))

vim.fn.delete(tmp, "rf")

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
