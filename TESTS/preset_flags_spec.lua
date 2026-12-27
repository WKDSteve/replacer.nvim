-- Headless test: a preset keeps the flags that say "do not write" (`--dry`, `--export`, `--to-quickfix`,
-- `--to-loclist`). Saved without them, `:ReplacePreset` replaces where the person asked for a plan.
-- Run:  nvim -l TESTS/preset_flags_spec.lua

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

-- the presets go into a throwaway data folder
local data = vim.fn.tempname()
local stdpath = vim.fn.stdpath
vim.fn.stdpath = function(what)
  if what == "data" then
    return data
  end
  return stdpath(what)
end

local presets = require("replacer.presets")
local ran
presets.register(function(req)
  ran = req
end)

local function saved(flags)
  ran = nil
  vim.cmd("ReplaceSavePreset p old new cwd " .. flags)
  vim.cmd("ReplacePreset p")
  return ran or {}
end

check("--dry is kept", saved("--dry").dry == true, ran)
check("--export is kept", saved("--export=plan.patch").export == "plan.patch", ran)
check("--to-quickfix is kept", saved("--to-quickfix").to_quickfix == true, ran)
check("--to-loclist is kept", saved("--to-loclist").to_loclist == true, ran)

local plain = saved("")
check(
  "without them the preset writes",
  plain.dry == false and not plain.export and not plain.to_quickfix and not plain.to_loclist,
  plain
)

local odd = presets.request_from({ old = "a", new = "b", export = 7, to_quickfix = "yes" })
check(
  "a stored value of the wrong type is left out",
  odd and not odd.export and not odd.to_quickfix,
  odd
)

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
