-- Headless test: Windows looks for a bare program name in the current folder before $PATH, so a cloned project that
-- holds a `rg.exe` would have it started. Every program replacer starts is resolved through
-- lib.nvim.cross.executable first; with a lib.nvim that does not have that, nothing changes.
-- Nothing is started: `vim.system` is a fake that records the argv, and the library that resolves it is a fake
-- that puts a marker folder in front (the real one only in a throwaway folder).
-- Run:  nvim -l TESTS/planted_program_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())
local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, dep in ipairs({ "lib", "ui" }) do
  if not dofile(("%s/resolve_%s_nvim.lua"):format(dir, dep))() then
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
    print("FAIL  " .. name .. (extra and ("  -> " .. tostring(extra)) or ""))
  end
end

local LIB = "lib.nvim.cross.executable"
local had_lib, real_lib = pcall(require, LIB)
local with_argv = setmetatable({
  argv = function(argv)
    local out = vim.list_slice(argv)
    out[1] = "X:/of-path/" .. out[1]
    return out
  end,
}, { __index = had_lib and real_lib or {} })
-- a lib.nvim from before the module could answer with an argv
local without_argv = setmetatable({}, {
  __index = function(_, key)
    if key ~= "argv" and had_lib then
      return real_lib[key]
    end
  end,
})

local rg = require("replacer.rg")

local work = vim.fn.tempname()
vim.fn.mkdir(work, "p")
work = vim.fs.normalize(assert(vim.uv.fs_realpath(work)))
vim.fn.writefile({ "old" }, work .. "/a.txt")

local cfg = {
  literal = true,
  search_engine = "ripgrep",
  hidden = true,
  file_types = {},
  globs = {},
  exclude = {},
}

---The program the first start of `run` names. No process: the start is recorded and answered with a handle that
---does nothing.
---@param run function
---@return string
local function started(run)
  local first
  local real_system = vim.system
  vim.system = function(argv) ---@diagnostic disable-line: duplicate-set-field
    first = first or argv[1]
    return {
      wait = function()
        return { code = 1, signal = 0, stdout = "", stderr = "" }
      end,
      kill = function() end,
      is_closing = function()
        return false
      end,
    }
  end
  local ok, err = pcall(run)
  vim.system = real_system
  return first or ("nothing started: " .. tostring(ok) .. " " .. tostring(err))
end

local function nothing() end

local cases = {
  {
    "collect",
    function()
      rg.collect("old", { work }, cfg)
    end,
  },
  {
    "collect_async",
    function()
      rg.collect_async("old", { work }, cfg, nothing)
    end,
  },
  {
    "collect_streaming",
    function()
      rg.collect_streaming("old", { work }, cfg, nothing, nothing)
    end,
  },
}

local stood_in = package.loaded["replacer.start_argv"]
package.loaded["replacer.start_argv"] = nil
for _, case in ipairs(cases) do
  local what, run = case[1], case[2]
  package.loaded[LIB] = with_argv
  local got = started(run)
  check(what .. ": the rg of $PATH", got == "X:/of-path/rg", got)
  package.loaded[LIB] = without_argv
  got = started(run)
  check(what .. ": as before with an older lib.nvim", got == "rg", got)
end
package.loaded[LIB] = had_lib and real_lib or nil

-- with the real library, in a folder that brings its own rg
if vim.fn.has("win32") == 1 and had_lib and type(real_lib.argv) == "function" then
  local back = vim.fn.getcwd()
  vim.fn.writefile({ "not a program" }, work .. "/rg.exe")
  vim.cmd.cd(vim.fn.fnameescape(work))
  local got = started(cases[1][2])
  vim.cmd.cd(vim.fn.fnameescape(back))
  check(
    "a planted rg.exe is not what gets started",
    got:find("^%a:") ~= nil and not vim.fs.normalize(got):lower():find(work:lower(), 1, true),
    got
  )
end

-- no start past the helper
do
  local lua =
    vim.fs.dirname(debug.getinfo(require("replacer.start_argv"), "S").source:sub(2)):gsub("\\", "/")
  local past = {}
  for name, kind in vim.fs.dir(lua, { depth = 10 }) do
    -- `start_text` starts the argv its caller got from the helper
    if kind == "file" and name:sub(-4) == ".lua" and not name:find("start_text", 1, true) then
      local lines = vim.fn.readfile(lua .. "/" .. name)
      for i, line in ipairs(lines) do
        local code = line:gsub("%-%-.*$", "")
        if code:find("%.system%(") or code:find("uv%.spawn%(") or code:find("jobstart%(") then
          local near = table.concat(lines, "\n", math.max(1, i - 2), math.min(#lines, i + 2))
          if not near:find("start_argv", 1, true) then
            past[#past + 1] = name .. ":" .. i
          end
        end
      end
    end
  end
  check("every start goes through replacer.start_argv", #past == 0, table.concat(past, " "))
end

package.loaded["replacer.start_argv"] = stood_in
vim.fn.delete(work, "rf")
print(("\n%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
