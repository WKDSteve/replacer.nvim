-- Headless test: "is ripgrep installed?" On Windows `vim.fn.executable()` also says yes for a file of the current
-- folder, so a cloned project that holds a `rg.cmd` made replacer take the ripgrep backend (and fail to start it)
-- instead of falling back to vimgrep. The planted file is empty and nothing is started: every start function is a
-- fake that records.
-- Run:  nvim -l TESTS/installed_check_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())
local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, dep in ipairs({ "lib", "ui" }) do
  if not dofile(("%s/resolve_%s_nvim.lua"):format(dir, dep))() then
    print(("FAIL  cannot locate %s.nvim (a runtime dependency of replacer.nvim)."):format(dep))
    os.exit(1)
  end
end

if vim.fn.has("win32") == 0 then
  print("n/a  only Windows looks into the current folder")
  return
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
local uv = vim.uv
local rg = require("replacer.rg")
local job = require("lib.nvim.system.job")
local types = require("lib.nvim.bindings.usercmd.composer.argtypes")
local argtypes = require("replacer.argtypes")
argtypes.register()

local root = vim.fn.tempname()
local project, bin = root .. "\\project", root .. "\\bin"
vim.fn.mkdir(project, "p")
vim.fn.mkdir(bin, "p")
vim.fn.writefile({ "old" }, project .. "\\a.txt")
vim.fn.writefile({}, project .. "\\rg.cmd")

local cfg = {
  literal = true,
  search_engine = "auto",
  hidden = true,
  file_types = {},
  globs = {},
  exclude = {},
}

---What the three checks say, and how many programs they tried to start.
---@return { backend: boolean, completion: boolean, health: boolean }
local function answers()
  local starts = {}
  local handle = {
    wait = function()
      return { code = 1, signal = 0, stdout = "", stderr = "" }
    end,
    kill = function() end,
    is_closing = function()
      return false
    end,
  }
  local kept = {
    system = vim.system,
    fn_system = vim.fn.system,
    jobstart = vim.fn.jobstart,
    spawn = uv.spawn,
    blocking = job.start_blocking,
    health = vim.health,
  }
  vim.system = function(argv)
    starts[#starts + 1] = argv[1]
    return handle
  end
  vim.fn.system = function(argv)
    starts[#starts + 1] = argv[1]
    return ""
  end
  vim.fn.jobstart = function(argv)
    starts[#starts + 1] = argv[1]
    return -1
  end
  uv.spawn = function(file)
    starts[#starts + 1] = file
    return nil, "not started in a test"
  end

  local out = {}
  local ok, err = pcall(function()
    rg.collect("old", { project }, cfg)
    out.backend = #starts > 0

    local listed = false
    job.start_blocking = function()
      listed = true
      return { code = 0, signal = 0, stdout = "lua: *.lua\n", stderr = "" }
    end
    argtypes._reset_cache()
    types.get("RP_RG_TYPE").complete("")
    out.completion = listed

    local warned = false
    local function say() end
    vim.health = {
      start = say,
      ok = say,
      info = say,
      error = say,
      warn = function(msg)
        warned = warned or tostring(msg):find("ripgrep (rg) not found", 1, true) ~= nil
      end,
    }
    require("replacer.health").check()
    out.health = not warned
  end)

  vim.system, vim.fn.system, vim.fn.jobstart = kept.system, kept.fn_system, kept.jobstart
  uv.spawn, job.start_blocking, vim.health = kept.spawn, kept.blocking, kept.health
  if not ok then
    error(err, 0)
  end
  return out
end

local function setenv(name, value)
  vim.fn.setenv(name, value == nil and vim.NIL or value)
end
local saved = {
  cwd = uv.cwd(),
  shell = vim.o.shell,
  path = uv.os_getenv("PATH"),
  pathext = uv.os_getenv("PATHEXT"),
  no_cwd = uv.os_getenv("NoDefaultCurrentDirectoryInExePath"),
}

local ran, problem = pcall(function()
  vim.o.shell = "cmd.exe"
  setenv("NoDefaultCurrentDirectoryInExePath", nil)
  setenv("PATHEXT", ".COM;.EXE;.BAT;.CMD")
  setenv("PATH", bin)
  uv.chdir(project)

  check("precondition: Vim takes the rg of the current folder", vim.fn.executable("rg") == 1)
  local got = answers()
  check("planted rg: the search falls back to vimgrep", got.backend == false, got)
  check("planted rg: no type list is asked for", got.completion == false, got)
  check("planted rg: health reports ripgrep as not found", got.health == false, got)

  vim.fn.writefile({}, bin .. "\\rg.cmd")
  require("lib.nvim.cross.executable").clear()
  got = answers()
  check("rg on $PATH: the search takes ripgrep", got.backend == true, got)
  check("rg on $PATH: the type list is asked for", got.completion == true, got)
  check("rg on $PATH: health finds ripgrep", got.health == true, got)
end)

uv.chdir(saved.cwd)
vim.o.shell = saved.shell
setenv("PATH", saved.path)
setenv("PATHEXT", saved.pathext)
setenv("NoDefaultCurrentDirectoryInExePath", saved.no_cwd)
vim.fn.delete(root, "rf")
if not ran then
  check("the spec ran to its end", false, problem)
end

print(("\n%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
