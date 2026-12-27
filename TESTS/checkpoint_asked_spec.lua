-- Headless test: `--checkpoint` takes its snapshot when something is about to be written, not before the question.
-- A run that was answered with "no" would else be the most recent checkpoint: `:ReplaceUndo` then "restores" it
-- instead of the run before, over whatever was edited since.
-- Run:  nvim -l TESTS/checkpoint_asked_spec.lua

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

-- the checkpoints go into a throwaway data folder
local data = vim.fn.tempname()
local stdpath = vim.fn.stdpath
vim.fn.stdpath = function(what)
  if what == "data" then
    return data
  end
  return stdpath(what)
end

-- the answer of every confirmation: a boolean for "apply all?", a choice for the per-file one
local answer
package.loaded["ui.kit.confirm"] = {
  open = function(o)
    o.on_answer(answer)
  end,
}

local config = require("replacer.config")
local checkpoint = require("replacer.checkpoint")
local dispatch = require("replacer.dispatch")

local function run(overrides, given)
  answer = given
  local file = vim.fn.tempname()
  vim.fn.writefile({ "old" }, file)
  local cfg = config.resolve(vim.tbl_extend("force", { checkpoint = true }, overrides))
  local items = { { id = 1, path = file, lnum = 1, col0 = 0, old = "old", line = "old" } }
  local before = #checkpoint.list()
  local reason
  dispatch.dispatch(
    { old = "old", new = "new", scope = file, all = true, overrides = overrides },
    cfg,
    true,
    items,
    function(r)
      reason = r
    end
  )
  return #checkpoint.list() - before, vim.fn.readfile(file)[1], reason
end

local made, text = run({ confirm_all = true }, false)
check("answered no: nothing written", text == "old", text)
check("answered no: no checkpoint", made == 0, made)

made, text = run({ confirm_all = true }, true)
check("answered yes: written", text == "new", text)
check("answered yes: one checkpoint", made == 1, made)

made = run({ confirm_per_file = true }, "Quit")
check("per file, Quit: no checkpoint", made == 0, made)

made, text = run({ confirm_per_file = true }, "All")
check("per file, All: written", text == "new", text)
check("per file, All: one checkpoint", made == 1, made)

local restored = checkpoint.undo(nil)
check("the checkpoint holds the file as it was", restored == 1, restored)

made = run({ confirm_all = false }, nil)
check("without a question: one checkpoint", made == 1, made)

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
