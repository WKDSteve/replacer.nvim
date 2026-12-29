-- Headless test: `checkpoint_max_entries`. A new checkpoint deletes the oldest beyond the limit, and nothing else.
-- Run:  nvim -l TESTS/checkpoint_limit_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, name in ipairs({ "lib", "ui" }) do
  if not dofile(dir .. "/resolve_" .. name .. "_nvim.lua")() then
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

vim.o.swapfile = false
local tmp = vim.fs.normalize(vim.fn.tempname())
vim.fn.mkdir(tmp .. "/data", "p")
-- the checkpoints of this test, not those of whoever runs it
local stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  return what == "data" and tmp .. "/$HOME/data" or stdpath(what)
end

local checkpoint = require("replacer.checkpoint")
local config = require("replacer.config")
local uv = vim.uv or vim.loop
-- `$HOME` is part of the name here: what lists a folder must not look into another one for it
local data = tmp .. "/$HOME/data"
local root = data .. "/replacer/checkpoints"
local file = tmp .. "/file.txt"

local said = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg)
  said[#said + 1] = tostring(msg)
end
local function heard(text)
  local count = 0
  for _, msg in ipairs(said) do
    count = count + (msg:find(text, 1, true) and 1 or 0)
  end
  return count
end

local function exists(path)
  return uv.fs_lstat(path) ~= nil
end
---The id of a checkpoint made `minutes` ago.
local function id_of(minutes)
  return os.date("%Y%m%d-%H%M%S", os.time() - minutes * 60) .. "-000001"
end
---@param folder string
---@param manifest? boolean
local function fill(folder, manifest)
  vim.fn.mkdir(folder, "p")
  vim.fn.writefile({ "old" }, folder .. "/1")
  vim.fn.writefile({}, folder .. "/1.touched")
  vim.fn.writefile({ "new" }, folder .. "/1.after")
  if manifest ~= false then
    local entry = { path = file, snapshot = "1", tracked = true }
    vim.fn.writefile({ vim.json.encode({ entry }) }, folder .. "/manifest.json")
  end
end
---An empty folder with `count` checkpoints, a day old and older; the first id is the oldest.
---@return string[] ids
local function start(count, limit)
  vim.fn.delete(root, "rf")
  local ids = {}
  for i = 1, count do
    ids[i] = id_of(24 * 60 + (count - i) * 10)
    fill(root .. "/" .. ids[i])
  end
  config.setup({ checkpoint = true, checkpoint_max_entries = limit })
  said = {}
  return ids
end
---A replace with a checkpoint begins.
local function apply()
  vim.fn.writefile({ "foo" }, file)
  checkpoint.before_apply(
    config.get(),
    { { id = 1, path = file, lnum = 1, col0 = 0, old = "foo", line = "foo" } }
  )
end
---Which of `ids` are left, as "x" and "-".
local function left(ids)
  return table.concat(vim.tbl_map(function(id)
    return exists(root .. "/" .. id) and "x" or "-"
  end, ids))
end

do
  local ids = start(49, nil)
  apply()
  check("49 and a new one: nothing is deleted", left(ids) == ("x"):rep(49), left(ids))
  ids = start(50, nil)
  -- not the time of the folder, but the one in its name
  uv.fs_utime(root .. "/" .. ids[1], os.time(), os.time())
  uv.fs_utime(root .. "/" .. ids[30], 1000, 1000)
  apply()
  check(
    "50 and a new one: exactly the oldest is deleted",
    left(ids) == "-" .. ("x"):rep(49),
    left(ids)
  )
  check(
    "50 and a new one: the new one is there",
    #checkpoint.list() == 50 and checkpoint.list()[1] > ids[50]
  )
  check("one for one is not worth a message", heard("deleted") == 0, said)
  local restored, err = checkpoint.undo(ids[1])
  check(
    "undo of a deleted one: not found",
    restored == 0 and err == "checkpoint '" .. ids[1] .. "' not found",
    err
  )
  check("undo of the oldest that is left", checkpoint.undo(ids[2], true) == 1)
  local count, limit = checkpoint.usage()
  check("count and limit for :checkhealth", count == 50 and limit == 50, { count, limit })
end
do
  local ids = start(6, 3)
  apply()
  check("far beyond the limit: down to it", left(ids) == "----xx", left(ids))
  check("far beyond the limit: it is said", heard("4 old checkpoints deleted") == 1, said)
  for _, none in ipairs({ 0, false }) do
    ids = start(60, none)
    apply()
    check(tostring(none) .. ": no limit", left(ids) == ("x"):rep(60), left(ids))
  end
end

-- a value that is none: nothing is deleted, and that is said
do
  for _, bad in ipairs({ -1, 2.5, "50", true }) do
    local ids = start(60, nil)
    config.setup({ checkpoint = true, checkpoint_max_entries = bad })
    local name = "invalid " .. vim.inspect(bad)
    check(
      name .. ": setup() says that nothing is deleted",
      heard("no checkpoint is deleted until it is corrected") == 1,
      said
    )
    apply()
    check(name .. ": nothing is deleted", left(ids) == ("x"):rep(60), left(ids))
    local lines = {}
    local function line(msg)
      lines[#lines + 1] = tostring(msg)
    end
    local health = vim.health
    vim.health = { start = line, ok = line, info = line, warn = line, error = line }
    pcall(require("replacer.health").check)
    vim.health = health
    local text = table.concat(lines, "\n")
    check(
      name .. ": :checkhealth shows it",
      text:find("no checkpoint is deleted until it is corrected", 1, true) ~= nil
        and text:find("Checkpoints: 61, limit: none", 1, true) ~= nil,
      text
    )
  end
  -- one run with a value of its own
  for _, own in ipairs({ -1, 0, false }) do
    local ids = start(5, 2)
    vim.fn.writefile({ "foo" }, file)
    checkpoint.before_apply(
      config.resolve({ checkpoint_max_entries = own }),
      { { id = 1, path = file, lnum = 1, col0 = 0, old = "foo", line = "foo" } }
    )
    check(tostring(own) .. " for one run: nothing is deleted", left(ids) == "xxxxx", left(ids))
  end
end

-- a new one that did not get written
do
  local ids = start(5, 2)
  local create = checkpoint.create
  checkpoint.create = function() end
  apply()
  checkpoint.create = create
  check("the new one fails: nothing is deleted", left(ids) == "xxxxx", left(ids))
  local name = "lib.nvim.fs.write.to_file"
  local to_file = package.loaded[name] or require(name)
  package.loaded[name] = function()
    return false, "No space left on device"
  end
  apply()
  package.loaded[name] = to_file
  check("its manifest fails: nothing is deleted", left(ids) == "xxxxx", left(ids))
  check("its manifest fails: it is said", heard("failed to create") == 2, said)
end

-- what is not replacer's
do
  local ids = start(3, 1)
  local outside = tmp .. "/outside"
  vim.fn.delete(outside, "rf")
  fill(outside)
  local foreign = {
    "20200101-000000-0000011", -- a digit too many
    "20200101-000000",
    "20209901-000000-000001",
    "backup",
    "x20200101-000000-000001",
  }
  for _, name in ipairs(foreign) do
    fill(root .. "/" .. name)
  end
  local bare = "20200102-000000-000001"
  fill(root .. "/" .. bare, false)
  local plain = "20200103-000000-000001"
  vim.fn.writefile({ "a file" }, root .. "/" .. plain)
  local with_more = "20200104-000000-000001"
  fill(root .. "/" .. with_more)
  vim.fn.writefile({ "mine" }, root .. "/" .. with_more .. "/notes.txt")
  local with_folder = "20200105-000000-000001"
  fill(root .. "/" .. with_folder)
  vim.fn.mkdir(root .. "/" .. with_folder .. "/2")
  local link = "20200106-000000-000001"
  local linked = uv.fs_symlink(outside, root .. "/" .. link, { dir = true })
  local inner, manifest_link = "20200107-000000-000001", "20200108-000000-000001"
  if linked then
    fill(root .. "/" .. inner)
    uv.fs_symlink(outside .. "/1", root .. "/" .. inner .. "/2")
    fill(root .. "/" .. manifest_link, false)
    uv.fs_symlink(outside .. "/manifest.json", root .. "/" .. manifest_link .. "/manifest.json")
  else
    print("n/a   this user may not make links: no link in the folder")
  end
  apply()
  check("foreign folders stay", left(foreign) == ("x"):rep(#foreign), left(foreign))
  check("a folder without a manifest stays", exists(root .. "/" .. bare .. "/1"))
  check("a file stays", exists(root .. "/" .. plain))
  check(
    "a checkpoint something else was put into stays whole",
    exists(root .. "/" .. with_more .. "/notes.txt")
      and exists(root .. "/" .. with_more .. "/manifest.json")
      and exists(root .. "/" .. with_folder .. "/2")
      and exists(root .. "/" .. with_folder .. "/manifest.json")
  )
  if linked then
    check("a link to elsewhere stays", exists(root .. "/" .. link))
    check(
      "one with a link in it stays",
      exists(root .. "/" .. inner .. "/2") and exists(root .. "/" .. inner .. "/1")
    )
    check("one whose manifest is a link stays", exists(root .. "/" .. manifest_link .. "/1"))
    check(
      "what the links lead to stays",
      exists(outside .. "/1")
        and exists(outside .. "/manifest.json")
        and exists(outside .. "/1.after")
    )
  end
  check("those of replacer are deleted beside them", left(ids) == "---", left(ids))
  check("nothing of this is an error", heard("could not delete") == 0, said)
end
do
  local ids = start(2, 3)
  for i = 1, 5 do
    fill(root .. "/other" .. i)
  end
  apply()
  check("what is not replacer's does not count", left(ids) == "xx", left(ids))
end

-- those somebody may still be writing to
do
  local ids = start(2, 1)
  local young = { id_of(110), id_of(30), id_of(1) }
  for _, id in ipairs(young) do
    fill(root .. "/" .. id)
  end
  local future = id_of(-24 * 60)
  fill(root .. "/" .. future)
  apply()
  check(
    "the old ones go, those of the last two hours stay",
    left(ids) == "--" and left(young) == "xxx",
    left(young)
  )
  check("one from the future stays", exists(root .. "/" .. future))
end
do
  -- the clock was set back: the new one is the oldest by its name
  local ids = start(2, 1)
  local time, now = uv.gettimeofday, os.time()
  uv.gettimeofday = function()
    return now - 30 * 24 * 3600, 7
  end
  apply()
  uv.gettimeofday = time
  local new = os.date("%Y%m%d-%H%M%S", now - 30 * 24 * 3600) .. "-000007"
  check("the one just made is never deleted", exists(root .. "/" .. new .. "/manifest.json"))
  check("the clock was set back: the next oldest go", left(ids) == "--", left(ids))
end

-- a deletion that fails
do
  local ids = start(4, 2)
  local unlink = uv.fs_unlink
  uv.fs_unlink = function(path, ...)
    if path:find(ids[1] .. "/manifest.json", 1, true) then
      return nil, "EACCES"
    end
    return unlink(path, ...)
  end
  apply()
  apply()
  uv.fs_unlink = unlink
  check(
    "a deletion fails: the checkpoint is whole",
    exists(root .. "/" .. ids[1] .. "/manifest.json") and exists(root .. "/" .. ids[1] .. "/1")
  )
  check("a deletion fails: said once in two runs", heard("could not delete") == 1, said)
  check("a deletion fails: the new checkpoints are made", heard("created") == 2, said)
end

vim.fn.stdpath = stdpath
vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
