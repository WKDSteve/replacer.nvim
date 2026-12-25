-- Headless test: a lib.nvim without a module that one command needs. The
-- command is missing then, and the registration says why; the others are there.
-- The missing module is a loader that fails like `require` does.
-- Run:  nvim -l TESTS/old_lib_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())
local here = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/"):match("^(.*)/[^/]+$") or "."
for _, dep in ipairs({ "lib", "ui" }) do
  if not dofile(("%s/resolve_%s_nvim.lua"):format(here, dep))() then
    print(("FAIL  cannot locate %s.nvim (a runtime dependency of replacer.nvim)."):format(dep))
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

---@diagnostic disable: duplicate-set-field
local usrcmds = require("replacer.bindings.usrcmds")
local run = require("replacer").run
local said = {}
vim.notify = function(msg)
  said[#said + 1] = tostring(msg)
end

---Register everything while the module `name` fails to load with `err`.
---@param name string
---@param err string
---@return string[] registered
local function without(name, err)
  said = {}
  package.loaded["replacer.fnames"] = nil
  package.loaded["replacer.util.moved_buffers"] = nil
  local kept = package.loaded[name]
  package.loaded[name] = nil
  package.preload[name] = function()
    error(err, 0)
  end
  pcall(vim.api.nvim_del_user_command, "ReplaceFNames")
  local registered = usrcmds.setup(run)
  package.preload[name] = nil
  package.loaded[name] = kept
  return registered
end

local MISSING = "lib.nvim.fs.entry_key"
local registered = without(MISSING, ("module '%s' not found:\n\tno field"):format(MISSING))
check("old lib: every other command is there", #registered == #usrcmds.names() - 1, registered)
check("old lib: :Replace is one of them", vim.fn.exists(":Replace") == 2)
check("old lib: :ReplaceFNames is not there", vim.fn.exists(":ReplaceFNames") == 0)
check("old lib: it is said once", #said == 1, said)
local text = said[1] or ""
check("old lib: ... which command", text:find(":ReplaceFNames", 1, true) ~= nil, text)
check("old lib: ... which module", text:find(MISSING, 1, true) ~= nil, text)
check("old lib: ... what to do", text:find("update lib.nvim", 1, true) ~= nil, text)
check("old lib: ... in one line", not text:find("\n", 1, true), text)

without("replacer.util.moved_buffers", "something else\nand its trace")
text = said[1] or ""
check("another error: its first line is said", text:find("something else", 1, true) ~= nil, said)
check("another error: lib.nvim is not blamed", not text:find("lib.nvim", 1, true), said)

said = {}
package.loaded["replacer.fnames"] = nil
package.loaded["replacer.util.moved_buffers"] = nil
registered = usrcmds.setup(run)
check("nothing is missing: every command is there", #registered == #usrcmds.names(), registered)
check("nothing is missing: nothing is said", #said == 0, said)

print(("\n%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
