-- Headless test: a script of this folder that is started directly (`nvim -l TESTS/<suite>.lua`) leaves the data,
-- state, cache and config folders of whoever runs it alone (own_dirs.lua). The "person" here is a throwaway home.
-- Run:  nvim -l TESTS/own_dirs_spec.lua

local this_file = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local dir = vim.fs.dirname(this_file)

local before = vim.fs.normalize(vim.fn.stdpath("data"))
local own = dofile(dir .. "/own_dirs.lua")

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

for _, what in ipairs({ "data", "state", "cache", "config" }) do
  local path = vim.fs.normalize(vim.fn.stdpath(what))
  check(what .. " is below the throwaway folder", vim.startswith(path, own.root .. "/"), path)
end
check("the data folder from before is known", own.data == before, own.data)
local now = vim.fn.stdpath("data")
check(
  "loading it again changes nothing",
  dofile(dir .. "/own_dirs.lua") == own and vim.fn.stdpath("data") == now
)

---The files below `path` that belong to replacer.
---@param path string
---@return string[]
local function written(path)
  return vim.fs.find(function(_, parent)
    return vim.fs.normalize(parent):find("/replacer", #path + 1, true) ~= nil
  end, { path = path, type = "file", limit = math.huge })
end

-- Real suites in an editor of their own: one writes a history, the other checkpoints too.
for _, name in ipairs({ "async_utf8.lua", "audit_spec.lua" }) do
  local home = vim.fs.normalize(vim.fn.tempname())
  local env = {}
  for _, what in ipairs({ "data", "state", "cache", "config" }) do
    vim.fn.mkdir(home .. "/" .. what, "p")
    env["XDG_" .. what:upper() .. "_HOME"] = home .. "/" .. what
  end
  local argv =
    { vim.v.progpath, "-n", "-i", "NONE", "--headless", "-u", "NONE", "-l", dir .. "/" .. name }
  local res =
    vim.system(argv, { cwd = vim.fs.dirname(dir), env = env, text = true, timeout = 60000 }):wait()
  check(
    name .. " passes when started directly",
    res.code == 0,
    (res.stdout or "") .. (res.stderr or "")
  )
  local files = written(home)
  check(name .. " writes nothing into the folders of the person", #files == 0, files)
end

print(string.format("%d passed, %d failed", pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
