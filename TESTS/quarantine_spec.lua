-- Headless test: a broken history.json / presets.json is copied aside before it is rewritten, every
-- broken version to a file of its own. Everything happens in a throwaway data folder.
-- Run:  nvim -l TESTS/quarantine_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local test_dir = this_file:match("^(.*)/[^/]+$") or "."
for _, name in ipairs({ "lib", "ui" }) do
  if not dofile(test_dir .. "/resolve_" .. name .. "_nvim.lua")() then
    print("FAIL  cannot locate " .. name .. ".nvim (a runtime dependency of replacer.nvim).")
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

local function write(path, bytes)
  local fh = assert(io.open(path, "wb"))
  fh:write(bytes)
  fh:close()
end

local function read(path)
  local fh = io.open(path, "rb")
  if not fh then
    return nil
  end
  local bytes = fh:read("*a")
  fh:close()
  return bytes
end

---Run `fn` as if lib.nvim were too old to have `fs.quarantine`.
local function without_quarantine(fn)
  local name = "lib.nvim.fs.quarantine"
  local loaded, preload = package.loaded[name], package.preload[name]
  package.loaded[name] = nil
  -- lib.nvim.fs.may_replace holds its own reference to it, so that one has to be loaded anew
  local dependent = "lib.nvim.fs.may_replace"
  local kept = package.loaded[dependent]
  package.loaded[dependent] = nil
  package.preload[name] = function()
    error("not there")
  end
  local ok, err = pcall(fn)
  package.loaded[name], package.preload[name] = loaded, preload
  package.loaded[dependent] = kept
  assert(ok, err)
end

---Run `fn` with `require("lib.nvim.fs.may_replace")` answering `module`, or failing when it is nil (an older
---lib.nvim).
local function with_lib_may_replace(module, fn)
  local name = "lib.nvim.fs.may_replace"
  local loaded, preload = package.loaded[name], package.preload[name]
  package.loaded[name] = nil
  package.preload[name] = function()
    if module then
      return module
    end
    error("not there")
  end
  local ok, err = pcall(fn)
  package.loaded[name], package.preload[name] = loaded, preload
  assert(ok, err)
end

local data = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(data .. "/replacer", "p")
local real_stdpath = vim.fn.stdpath
vim.fn.stdpath = function(what)
  if what == "data" then
    return data
  end
  return real_stdpath(what)
end

local request = { old = "a", new = "b", scope = "%", all = false }
local cases = {
  {
    name = "history",
    path = data .. "/replacer/history.json",
    write = function()
      require("replacer.history").add(request, { files = 1, spots = 1 })
    end,
  },
  {
    name = "presets",
    path = data .. "/replacer/presets.json",
    write = function()
      require("replacer.presets").save("one", request)
    end,
  },
}

for _, case in ipairs(cases) do
  local path = case.path
  write(path, "{ broken one")
  case.write()
  write(path, "{ broken two")
  case.write()
  check(
    case.name .. ": the first version is still there",
    read(path .. ".corrupt") == "{ broken one"
  )
  check(
    case.name .. ": the second one has a file of its own",
    read(path .. ".corrupt.2") == "{ broken two"
  )

  without_quarantine(function()
    write(path, "{ broken three")
    case.write()
    check(
      case.name .. ": without a copy the file stays as it is",
      read(path) == "{ broken three",
      read(path)
    )
  end)
end

for _, case in ipairs(cases) do
  local path = case.path
  local valid = case.name == "history" and '[{"old":"keep","new":"me"}]'
    or '{"keep":{"old":"keep","new":"me"}}'

  -- a file that cannot be read right now is not an empty one
  write(path, valid)
  local real_readfile = vim.fn.readfile
  vim.fn.readfile = function(name, ...)
    if name == path then
      error("E484: locked")
    end
    return real_readfile(name, ...)
  end
  local ok, err = pcall(case.write)
  vim.fn.readfile = real_readfile
  check(
    case.name .. ": an unreadable file is not replaced",
    ok and read(path) == valid,
    err or read(path)
  )

  -- a BOM does not make valid data damaged
  vim.fn.delete(path .. ".corrupt")
  vim.fn.delete(path .. ".corrupt.2")
  write(path, "\239\187\191" .. valid)
  case.write()
  check(case.name .. ": no copy of valid data with a BOM", read(path .. ".corrupt") == nil)
  check(case.name .. ": and its entry is kept", read(path):find("keep", 1, true) ~= nil)
end

-- lib.nvim.fs.may_replace decides; an older lib.nvim copies nothing, so a broken file stays
for _, case in ipairs(cases) do
  local path = case.path
  local valid = case.name == "history" and '[{"old":"keep","new":"me"}]'
    or '{"keep":{"old":"keep","new":"me"}}'
  write(path, valid)
  with_lib_may_replace(function()
    return false, nil, "lib says no"
  end, case.write)
  check(
    case.name .. ": lib.nvim.fs.may_replace is asked and obeyed",
    read(path) == valid,
    read(path)
  )
  with_lib_may_replace(nil, function()
    vim.fn.delete(path .. ".corrupt")
    write(path, "{ broken four")
    case.write()
    check(
      case.name .. ": an older lib.nvim leaves a broken file as it is",
      read(path) == "{ broken four",
      read(path)
    )
    check(case.name .. ": and makes no copy", read(path .. ".corrupt") == nil)
    write(path, valid)
    case.write()
    check(case.name .. ": and still saves a healthy one", read(path) ~= valid, read(path))
    -- a refusal for another reason names that reason, not the older lib.nvim
    local may_replace = require("replacer.util.may_replace")
    local real_stat = vim.uv.fs_stat
    vim.uv.fs_stat = function(p, ...)
      local stat, err, code = real_stat(p, ...)
      if stat and p == path then
        stat.size = stat.size + 1
      end
      return stat, err, code
    end
    local ran, safe, _, why = pcall(may_replace, path, function()
      return true
    end)
    vim.uv.fs_stat = real_stat
    check(
      case.name .. ": a short read is refused and says so",
      ran and safe == false and tostring(why):find("short read", 1, true) ~= nil,
      why
    )
  end)
end

-- a write that fails is not reported as saved
do
  local name = "lib.nvim.fs.write.to_file"
  local loaded = package.loaded[name]
  package.loaded[name] = function()
    return false, "disk full"
  end
  local saved = require("replacer.presets").save("two", request)
  package.loaded[name] = loaded
  check("presets: a failed write answers false", saved == false, saved)
end

vim.fn.stdpath = real_stdpath
vim.fn.delete(data, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
