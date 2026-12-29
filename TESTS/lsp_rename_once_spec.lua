-- Headless test: `--lsp` never replaces a match a second time as text. The server spells the file in its own way (a
-- linked folder), answers for some matches only, or its answer cannot be put to a file at all.
-- Run:  nvim -l TESTS/lsp_rename_once_spec.lua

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

local api, uv = vim.api, vim.uv or vim.loop
vim.o.swapfile = false
local lsp_uri = require("lib.nvim.uri")
local config, dispatch = require("replacer.config"), require("replacer.dispatch")

local said = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg)
  said[#said + 1] = tostring(msg)
end

local tmp = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(tmp .. "/real", "p")

local number = 0
---A new file with `lines`, loaded.
---@param folder string
---@param lines string[]
---@return string path
---@return integer bufnr
local function open(folder, lines)
  number = number + 1
  local path = ("%s/f%d.txt"):format(folder, number)
  vim.fn.writefile(lines, path)
  local bufnr = vim.fn.bufadd(path)
  vim.fn.bufload(bufnr)
  return path, bufnr
end

---@param lnum integer
---@param col0 integer
---@param line string
local function match(path, lnum, col0, line)
  return { id = 0, path = path, lnum = lnum, col0 = col0, old = "foo", line = line }
end

---An edit of the three characters at `char`.
local function at(line, char, new)
  return {
    range = {
      start = { line = line, character = char },
      ["end"] = { line = line, character = char + 3 },
    },
    newText = new,
  }
end

---`:Replace foo <new> --lsp --all` on `items`, with a server that answers its n-th question with `answer(n, params)`
---(nil: an error).
---@return string text  the buffer afterwards
---@return integer spots  what the run reports
---@return string warned  the messages about matches left alone
local function replace(bufnr, items, new, answer)
  local asked = 0
  local client = {
    offset_encoding = "utf-16",
    supports_method = function()
      return true
    end,
    request = function(_, _, params, handler)
      asked = asked + 1
      local result = answer(asked, params)
      handler(result == nil and { message = "no" } or nil, result)
      return true
    end,
  }
  local get_clients, get_active = vim.lsp.get_clients, vim.lsp.get_active_clients
  local function clients()
    return { client }
  end
  vim.lsp.get_clients, vim.lsp.get_active_clients = clients, clients
  local cfg = config.resolve({
    lsp = true,
    confirm_all = false,
    confirm_wide_scope = false,
    checkpoint = false,
    write_changes = false,
  })
  local spots
  said = {}
  dispatch.dispatch({ old = "foo", new = new, all = true }, cfg, true, items, function(_, _, n)
    spots = n
  end)
  vim.wait(3000, function()
    return spots ~= nil
  end, 10)
  vim.lsp.get_clients, vim.lsp.get_active_clients = get_clients, get_active
  local warned = vim.tbl_filter(function(msg)
    return msg:find("left alone", 1, true) ~= nil
  end, said)
  return table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), "|"), spots, table.concat(warned)
end

-- the server names the folder by its other name
do
  local linked = uv.fs_symlink(tmp .. "/real", tmp .. "/link", { dir = true, junction = true })
  if not linked then
    print("n/a   the linked folder: this system lets this user make no link")
  else
    local line = "foo = foo"
    local path, bufnr = open(tmp .. "/link", { line })
    local base = "/" .. vim.fs.basename(path)
    local name = api.nvim_buf_get_name(bufnr):gsub("\\", "/")
    -- Unix resolves the folder in the name of a buffer, Windows does not
    local other = (name:find("/link/", 1, true) and tmp .. "/real" or tmp .. "/link") .. base
    local function both(spelled)
      return { changes = { [lsp_uri.from_fname(spelled)] = { at(0, 0, "foox"), at(0, 6, "foox") } } }
    end
    local items = { match(path, 1, 0, line), match(path, 1, 6, line) }
    local text, spots, warned = replace(bufnr, items, "foox", function()
      return both(other)
    end)
    check("linked folder: renamed once", text == "foox = foox", text)
    check("linked folder: both spots are counted", spots == 2 and warned == "", { spots, warned })

    api.nvim_buf_set_lines(bufnr, 0, -1, false, { line })
    text = replace(bufnr, items, "foox", function(n)
      return both(n == 1 and other or name)
    end)
    check("linked folder: two answers, two names, one rename", text == "foox = foox", text)
  end
end

-- the answer names a file nobody knows: whether it is this one cannot be said
do
  local line = "foo = 1"
  local path, bufnr = open(tmp .. "/real", { line })
  local text, spots, warned = replace(bufnr, { match(path, 1, 0, line) }, "foox", function()
    return {
      changes = { [lsp_uri.from_fname(tmp .. "/real/elsewhere.txt")] = { at(0, 0, "foox") } },
    }
  end)
  check("unknown file: nothing is replaced as text", text == line and spots == 0, { text, spots })
  check(
    "unknown file: it is said, with the file",
    warned:find("1 spot(s)", 1, true) and warned:find(vim.fs.basename(path), 1, true),
    said
  )
end

-- one answer holds the edits of both matches, the other question fails
do
  local line = "foo = foo"
  local path, bufnr = open(tmp .. "/real", { line })
  local items = { match(path, 1, 0, line), match(path, 1, 6, line) }
  local text, spots = replace(bufnr, items, "foox", function(n, params)
    if n == 1 then
      return { changes = { [params.textDocument.uri] = { at(0, 0, "foox"), at(0, 6, "foox") } } }
    end
  end)
  check("one answer for two: renamed once", text == "foox = foox" and spots == 2, { text, spots })
end

-- a match the server does not rename (a comment) moves with the text around it
do
  local line = "foo = 1 -- foo"
  local path, bufnr = open(tmp .. "/real", { line })
  local items = { match(path, 1, 0, line), match(path, 1, 11, line) }
  local text, spots = replace(bufnr, items, "longer_foo", function(n, params)
    if n == 1 then
      return { changes = { [params.textDocument.uri] = { at(0, 0, "longer_foo") } } }
    end
  end)
  check(
    "a comment behind the symbol is replaced where it is now",
    text == "longer_foo = 1 -- longer_foo" and spots == 2,
    { text, spots }
  )
end
do
  local line = "foo foo"
  local path, bufnr = open(tmp .. "/real", { line })
  local items = { match(path, 1, 0, line), match(path, 1, 4, line) }
  -- the end of the new name comes to stand where the second match was
  local text = replace(bufnr, items, "xxxxfoo", function(n, params)
    if n == 1 then
      return { changes = { [params.textDocument.uri] = { at(0, 0, "xxxxfoo") } } }
    end
  end)
  check("the new name itself is no match", text == "xxxxfoo xxxxfoo", text)
end

-- an edit that fails on the way: what it reached is not known
do
  local line = "foo = 1"
  local path, bufnr = open(tmp .. "/real", { line })
  local apply_edit = vim.lsp.util.apply_workspace_edit
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.lsp.util.apply_workspace_edit = function(...)
    apply_edit(...)
    error("raised on the way")
  end
  local text, _, warned = replace(bufnr, { match(path, 1, 0, line) }, "foox", function(_, params)
    return { changes = { [params.textDocument.uri] = { at(0, 0, "foox") } } }
  end)
  vim.lsp.util.apply_workspace_edit = apply_edit
  check("a failed edit: not replaced a second time", text == "foox = 1", text)
  check("a failed edit: it is said", warned ~= "", said)
end

-- file after file (--confirm-per-file), or spot after spot out of a picker: the first rename reached the second spot
do
  local line = "foo = 1"
  local path, bufnr = open(tmp .. "/real", { line, line })
  local function first(_, params)
    return { changes = { [params.textDocument.uri] = { at(0, 0, "foox"), at(1, 0, "foox") } } }
  end
  replace(bufnr, { match(path, 1, 0, line) }, "foox", first)
  local text, spots, warned = replace(bufnr, { match(path, 2, 0, line) }, "foox", function() end)
  check("a later spot of the same rename: not replaced again", text == "foox = 1|foox = 1", text)
  check("a later spot of the same rename: it is said", spots == 0 and warned ~= "", said)
end
do
  local line = "foobar = 1"
  local path, bufnr = open(tmp .. "/real", { line })
  local text, spots = replace(bufnr, { match(path, 1, 0, line) }, "foox", function() end)
  check(
    "part of a longer name from the start: replaced as text",
    text == "fooxbar = 1" and spots == 1,
    text
  )
end

-- nothing in the answer: the server changed nothing, so the text is replaced as before
do
  local line = "foo = 1"
  local path, bufnr = open(tmp .. "/real", { line })
  local text, spots, warned = replace(bufnr, { match(path, 1, 0, line) }, "foox", function()
    return {}
  end)
  check(
    "an empty answer: replaced as text",
    text == "foox = 1" and spots == 1 and warned == "",
    said
  )
end

vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
