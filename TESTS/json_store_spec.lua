-- Headless test: history.json and presets.json share one store (`replacer.util.json_store`). A damaged file is copied
-- aside before it is rewritten, one that may not be replaced stays as it is, and the messages name which of the two
-- it is. Everything happens in a throwaway data folder.
-- Run:  nvim -l TESTS/json_store_spec.lua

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

local data = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(data .. "/replacer", "p")
local real_stdpath = vim.fn.stdpath
vim.fn.stdpath = function(what)
  if what == "data" then
    return data
  end
  return real_stdpath(what)
end

local said = {}
local notify = require("replacer.util.notify")
for _, level in ipairs({ "info", "warn", "error" }) do
  notify[level] = function(msg)
    said[#said + 1] = msg
  end
end

local function text()
  return table.concat(said, "\n")
end

local request = { old = "a", new = "b", scope = "%", all = false }
local cases = {
  {
    name = "history",
    load = function()
      return require("replacer.history").load()
    end,
    write = function()
      require("replacer.history").add(request, { files = 1, spots = 1 })
    end,
  },
  {
    name = "presets",
    load = function()
      return require("replacer.presets").load()
    end,
    write = function()
      require("replacer.presets").save("one", request)
    end,
  },
}

for _, case in ipairs(cases) do
  local name, path = case.name, data .. "/replacer/" .. case.name .. ".json"

  -- reading a damaged file keeps its bytes and says which file it is
  write(path, "{ damaged")
  said = {}
  check(name .. ": a damaged file reads as empty", next(case.load()) == nil)
  check(name .. ": and its bytes are copied aside", read(path .. ".corrupt") == "{ damaged")
  check(name .. ": the warning names it", text():find(name .. " file is corrupt", 1, true), text())

  -- writing over one keeps the bytes too
  write(path, "{ damaged again")
  case.write()
  check(
    name .. ": a write over a damaged file keeps it",
    read(path .. ".corrupt.2") == "{ damaged again",
    read(path .. ".corrupt.2")
  )
  check(name .. ": and then saves", next(case.load()) ~= nil, read(path))

  -- where the file may not be replaced, it stays, and the message names it
  local lib_name = "lib.nvim.fs.may_replace"
  local kept = package.loaded[lib_name]
  package.loaded[lib_name] = function()
    return false, nil, "no copy possible"
  end
  write(path, "{ stays")
  said = {}
  case.write()
  package.loaded[lib_name] = kept
  check(name .. ": a file that may not be replaced stays", read(path) == "{ stays", read(path))
  check(name .. ": the error names it", text():find(name .. " not saved", 1, true), text())
end

vim.fn.stdpath = real_stdpath
vim.fn.delete(data, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
