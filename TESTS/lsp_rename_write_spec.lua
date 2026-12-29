-- Headless test: the files a language server renames in under `--lsp` are treated like those of a text replace. They are
-- written, `safe_mode` and `before_apply` may refuse them, a checkpoint holds them, and what stays unsaved is named.
-- That includes a file the search did not find.
-- Run:  nvim -l TESTS/lsp_rename_write_spec.lua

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
local tmp = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(tmp .. "/data", "p")
-- the checkpoints of this test, not those of whoever runs it
local stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  return what == "data" and tmp .. "/data" or stdpath(what)
end

local lsp_uri = require("lib.nvim.uri")
local config, dispatch = require("replacer.config"), require("replacer.dispatch")
local checkpoint = require("replacer.checkpoint")

local said = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg)
  said[#said + 1] = tostring(msg)
end
local function heard(...)
  for _, msg in ipairs(said) do
    local all = true
    for _, part in ipairs({ ... }) do
      all = all and msg:find(part, 1, true) ~= nil
    end
    if all then
      return true
    end
  end
  return false
end

local FOUND, BEYOND = "foo = 1", "print(foo)"
local number = 0
---Two files with the symbol: the search found it in the first only, the server knows both.
---@return string found, string beyond
local function two_files()
  number = number + 1
  local found = ("%s/found%d.txt"):format(tmp, number)
  local beyond = ("%s/beyond%d.txt"):format(tmp, number)
  vim.fn.writefile({ FOUND }, found)
  vim.fn.writefile({ BEYOND }, beyond)
  return found, beyond
end

local function on_disk(path)
  return table.concat(vim.fn.readfile(path), "|")
end

local function edit(line, char, new)
  return {
    range = {
      start = { line = line, character = char },
      ["end"] = { line = line, character = char + 3 },
    },
    newText = new,
  }
end

---`:Replace foo bar --lsp --all` with a server that renames in both files.
---@param options table  # over the options of the run
---@param broken boolean|nil  # the answer ends in an operation that raises
---@param more table|nil  # a second match in the found file, which the server does not answer for
local function rename(found, beyond, options, broken, more)
  local asked = 0
  local client = {
    offset_encoding = "utf-16",
    supports_method = function()
      return true
    end,
    request = function(_, _, _, handler)
      asked = asked + 1
      if asked > 1 then
        handler({ message = "no" })
        return true
      end
      local changes = {}
      for path, char in pairs({ [found] = 0, [beyond] = 6 }) do
        changes[#changes + 1] = {
          textDocument = { uri = lsp_uri.from_fname(path), version = 0 },
          edits = { edit(0, char, "bar") },
        }
      end
      if broken then
        changes[#changes + 1] = { kind = "no such operation" }
      end
      handler(nil, { documentChanges = changes })
      return true
    end,
  }
  local get_clients, get_active = vim.lsp.get_clients, vim.lsp.get_active_clients
  local function clients()
    return { client }
  end
  vim.lsp.get_clients, vim.lsp.get_active_clients = clients, clients
  local cfg = config.resolve(vim.tbl_extend("force", {
    lsp = true,
    confirm_all = false,
    confirm_wide_scope = false,
    checkpoint = false,
    write_changes = true,
  }, options))
  said = {}
  local spots
  local items = { { id = 0, path = found, lnum = 1, col0 = 0, old = "foo", line = FOUND } }
  items[2] = more
  dispatch.dispatch({ old = "foo", new = "bar", all = true }, cfg, false, items, function(_, _, n)
    spots = n
  end)
  vim.wait(3000, function()
    return spots ~= nil
  end, 10)
  vim.lsp.get_clients, vim.lsp.get_active_clients = get_clients, get_active
  return spots
end

do
  local found, beyond = two_files()
  local before, after = {}, {}
  local spots = rename(found, beyond, {
    hooks = {
      before_write = function(ctx)
        before[#before + 1] = vim.fs.basename(ctx.path)
      end,
      after_write = function(ctx)
        after[#after + 1] = ctx.ok
      end,
    },
  })
  check(
    "both files are written",
    on_disk(found) == "bar = 1" and on_disk(beyond) == "print(bar)",
    { on_disk(found), on_disk(beyond) }
  )
  check("the spots of the search are counted", spots == 1, spots)
  check("the file the search did not find is named", heard("did not find", "beyond1.txt"), said)
  check("the write hooks run for each", #before == 2 and vim.deep_equal(after, { true, true }), {
    before,
    after,
  })
end

do
  local found, beyond = two_files()
  local asked = {}
  rename(found, beyond, {
    hooks = {
      before_apply = function(ctx)
        asked[vim.fs.basename(ctx.path)] = #ctx.matches
        return ctx.path:find("beyond", 1, true) == nil
      end,
    },
  })
  check(
    "a vetoed file stays as it is, the other one is renamed",
    on_disk(found) == "bar = 1" and on_disk(beyond) == BEYOND,
    { on_disk(found), on_disk(beyond) }
  )
  check(
    "the hook is told the matches of each file",
    asked["found2.txt"] == 1 and asked["beyond2.txt"] == 0,
    asked
  )
  check("the vetoed file is named", heard("left out", "beyond2.txt"), said)
  check("its buffer has no unsaved change either", vim.bo[vim.fn.bufadd(beyond)].modified == false)
end

do
  local found, beyond = two_files()
  local calls = 0
  local spots = rename(found, beyond, {
    hooks = {
      before_apply = function(ctx)
        calls = calls + 1
        return ctx.path:find("found", 1, true) == nil
      end,
    },
  })
  check(
    "a veto on the file of the match: it is not replaced as text instead",
    on_disk(found) == FOUND and on_disk(beyond) == "print(bar)" and spots == 0,
    { on_disk(found), on_disk(beyond), spots }
  )
  check("and it is asked once", calls == 2, calls)
end

do
  local found, beyond = two_files()
  vim.fn.writefile({ BEYOND, ("x"):rep(500) }, beyond)
  rename(found, beyond, { safe_mode = true, max_file_size = 100 })
  check(
    "safe_mode keeps the server out of a file it would skip",
    on_disk(beyond):find("print(foo)", 1, true) == 1 and on_disk(found) == "bar = 1",
    on_disk(beyond):sub(1, 20)
  )
  check("safe_mode says why", heard("safe_mode", "too large"), said)
end

do
  local found, beyond = two_files()
  rename(found, beyond, { checkpoint = true })
  check("with a checkpoint both are renamed", on_disk(beyond) == "print(bar)", on_disk(beyond))
  local restored, err, kept = checkpoint.undo()
  check(
    ":ReplaceUndo brings both back",
    restored == 2 and on_disk(found) == FOUND and on_disk(beyond) == BEYOND,
    { restored, err, on_disk(found), on_disk(beyond) }
  )
  check("nothing is left alone", #(kept or {}) == 0, kept)
end

do
  local found, beyond = two_files()
  rename(found, beyond, { checkpoint = true })
  vim.fn.writefile({ "later work" }, beyond)
  local restored, _, kept = checkpoint.undo()
  check(
    ":ReplaceUndo leaves a file of the server alone that changed since",
    restored == 1 and #(kept or {}) == 1 and on_disk(beyond) == "later work",
    { restored, kept, on_disk(beyond) }
  )
end

-- the server renames the symbol, the word in the comment behind it is replaced as text
do
  local found, beyond = two_files()
  vim.fn.writefile({ FOUND, "-- foo" }, found)
  local comment = { id = 1, path = found, lnum = 2, col0 = 3, old = "foo", line = "-- foo" }
  rename(found, beyond, { checkpoint = true }, false, comment)
  check("symbol and comment", on_disk(found) == "bar = 1|-- bar", on_disk(found))
  local restored, _, kept = checkpoint.undo()
  check(
    ":ReplaceUndo takes both changes of one file back",
    restored == 2 and #(kept or {}) == 0 and on_disk(found) == "foo = 1|-- foo",
    { restored, kept, on_disk(found) }
  )
end

do
  local found, beyond = two_files()
  rename(found, beyond, { write_changes = false })
  check(
    "without writing the files on disk stay",
    on_disk(found) == FOUND and on_disk(beyond) == BEYOND
  )
  check("the unsaved ones are named", heard("not written", "found", "beyond"), said)
end

do
  local found, beyond = two_files()
  rename(found, beyond, {}, true)
  check(
    "an edit that failed on the way is not written",
    on_disk(found) == FOUND and on_disk(beyond) == BEYOND,
    { on_disk(found), on_disk(beyond) }
  )
  check("the files it reached are named", heard("not written", "found", "beyond"), said)
end

-- the buffer of a file the server names is older than the file: written, it would undo what another program did
do
  local found, beyond = two_files()
  local bufnr = vim.fn.bufadd(beyond)
  vim.fn.bufload(bufnr)
  vim.fn.writefile({ BEYOND, "a line of another program" }, beyond)
  rename(found, beyond, {})
  check(
    "a file that changed on disk is left out",
    on_disk(beyond) == BEYOND .. "|a line of another program",
    on_disk(beyond)
  )
  check("and named", heard("left out", "beyond"), said)
end

vim.fn.stdpath = stdpath
vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
