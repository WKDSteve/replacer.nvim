-- Headless test: the answer of a language server under `--lsp` that does not fit the files as they are by then. It is
-- not written over other text, and a file the server creates, renames or deletes is neither lost nor passed by a veto.
-- Run:  nvim -l TESTS/lsp_rename_gaps_spec.lua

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

local function read(path)
  local fh = io.open(path, "rb")
  if not fh then
    return nil
  end
  local text = fh:read("*a")
  fh:close()
  return text
end
local function write(path, text)
  local fh = assert(io.open(path, "wb"))
  fh:write(text)
  fh:close()
end
---@return integer bufnr
local function load(path)
  local bufnr = vim.fn.bufadd(path)
  vim.fn.bufload(bufnr)
  return bufnr
end
local function add_line(path, text, row)
  vim.api.nvim_buf_set_lines(load(path), row or 0, row or 0, false, { text })
end

local number = 0
---The search finds foo in a.txt, the server knows it in b.txt, too. Nothing is loaded.
---@return { a: string, b: string, other: string }
local function project()
  number = number + 1
  local folder = ("%s/p%d"):format(tmp, number)
  vim.fn.mkdir(folder, "p")
  local p = { a = folder .. "/a.txt", b = folder .. "/b.txt", other = folder .. "/other.txt" }
  write(p.a, "foo = 1\n")
  write(p.b, "use foo\n")
  return p
end

local function edit(from, to, new)
  return {
    range = { start = { line = 0, character = from }, ["end"] = { line = 0, character = to } },
    newText = new or "bar",
  }
end
local function change(path, edits, version)
  local uri = path:find("^%a%a+:") and path or lsp_uri.from_fname(path)
  return { textDocument = { uri = uri, version = version }, edits = edits }
end
---The rename in both files, `...` behind it.
local function answer(p, ...)
  return {
    documentChanges = { change(p.a, { edit(0, 3) }), change(p.b, { edit(4, 7) }), ... },
  }
end
local function operation(kind, path, options)
  return { kind = kind, uri = lsp_uri.from_fname(path), options = options }
end

---`:Replace! foo <new> --lsp` with a server that takes a moment.
---@param opts? { new?: string, hooks?: table, meanwhile?: fun(), both?: boolean }
---@return integer spots
local function rename(p, result, opts)
  opts = opts or {}
  local clients = {}
  local function client_of(name)
    clients[name] = clients[name]
      or {
        offset_encoding = "utf-16",
        supports_method = function()
          return true
        end,
        request = function(_, _, _, handler)
          vim.defer_fn(function()
            handler(nil, vim.deepcopy(result))
          end, 30)
          if opts.meanwhile then
            vim.defer_fn(opts.meanwhile, 5)
          end
          return true
        end,
      }
    return clients[name]
  end
  local get_clients, get_active = vim.lsp.get_clients, vim.lsp.get_active_clients
  local function attached(filter)
    return { client_of(opts.both and vim.api.nvim_buf_get_name(filter.bufnr) or "one") }
  end
  vim.lsp.get_clients, vim.lsp.get_active_clients = attached, attached
  local cfg = config.resolve({
    lsp = true,
    confirm_all = false,
    confirm_wide_scope = false,
    checkpoint = true,
    write_changes = true,
    hooks = opts.hooks,
  })
  local new = opts.new or "bar"
  local items = { { id = 0, path = p.a, lnum = 1, col0 = 0, old = "foo", line = "foo = 1" } }
  if opts.both then
    items[2] = { id = 1, path = p.b, lnum = 1, col0 = 4, old = "foo", line = "use foo" }
  end
  said = {}
  local spots
  dispatch.dispatch({ old = "foo", new = new, all = true }, cfg, false, items, function(_, _, n)
    spots = n
  end)
  vim.wait(3000, function()
    return spots ~= nil
  end, 10)
  vim.lsp.get_clients, vim.lsp.get_active_clients = get_clients, get_active
  return spots
end

local not_b = {
  before_apply = function(ctx)
    return vim.fs.basename(ctx.path) ~= "b.txt"
  end,
}

-- the text is another one by the time the server answers
do
  local p = project()
  rename(p, answer(p), {
    meanwhile = function()
      add_line(p.a, "typed")
    end,
  })
  check("typed in the file of the match: not written over", read(p.a) == "foo = 1\n", read(p.a))
  check(
    "typed in the file of the match: the buffer is left alone",
    vim.api.nvim_buf_get_lines(load(p.a), 0, 1, false)[1] == "typed"
  )
  check("typed in the file of the match: named", heard("left out", "a.txt"), said)
end
do
  local p = project()
  load(p.b)
  rename(p, answer(p), {
    meanwhile = function()
      add_line(p.b, "typed here")
    end,
  })
  check("typed in another file: not written over", read(p.b) == "use foo\n", read(p.b))
  check("typed in another file: named, the rest renamed", heard("left out", "b.txt"), said)
  check("typed in another file: the rest is renamed", read(p.a) == "bar = 1\n", read(p.a))
end
do
  local p = project()
  rename(p, answer(p), {
    meanwhile = function()
      write(p.b, "0123456789\nuse foo\n")
    end,
  })
  check(
    "a file no buffer holds, changed on disk: not written over",
    read(p.b) == "0123456789\nuse foo\n" and heard("left out", "b.txt"),
    { read(p.b), said }
  )
end
do
  local p = project()
  vim.lsp.util.buf_versions[load(p.b)] = 7
  local result = answer(p)
  result.documentChanges[2].textDocument.version = 3
  rename(p, result)
  check(
    "an answer for an older version: left out",
    read(p.b) == "use foo\n" and heard("left out", "b.txt"),
    { read(p.b), said }
  )
  result.documentChanges[2].textDocument.version = 7
  write(p.a, "foo = 1\n")
  rename(p, result)
  check("an answer for this version: written", read(p.b) == "use bar\n", { read(p.b), said })
end

-- another word stands at the place of the match
do
  local p = project()
  add_line(p.a, "baz = 0")
  local spots = rename(p, { documentChanges = { change(p.a, { edit(0, 3) }) } })
  check("a line added above: no other word is renamed", read(p.a) == "foo = 1\n", read(p.a))
  check("a line added above: the match is skipped, which is said", spots == 0 and heard("skipped"))
end

-- edits that do not go together
do
  local p = project()
  local crossing = change(p.b, { edit(4, 7), edit(5, 7) })
  rename(p, { documentChanges = { change(p.a, { edit(0, 3) }), crossing } })
  check(
    "edits that overlap: left out",
    read(p.b) == "use foo\n" and heard("left out", "b.txt"),
    { read(p.b), said }
  )
  p = project()
  local touching = change(p.b, { edit(4, 4, "bar = "), edit(4, 7) })
  rename(p, { documentChanges = { change(p.a, { edit(0, 3) }), touching } })
  check("an insertion right before the name: written", read(p.b) == "use bar = bar\n", read(p.b))
end
do
  local p = project()
  local result = {
    documentChanges = {
      change(p.a, { edit(0, 3, "foobar") }),
      change(p.b, { edit(4, 7, "foobar") }),
    },
  }
  local spots = rename(p, result, { both = true, new = "foobar" })
  check(
    "two servers with the same answer: renamed once",
    read(p.a) == "foobar = 1\n" and read(p.b) == "use foobar\n" and spots == 2,
    { read(p.a), read(p.b), spots }
  )
end
do
  local p = project()
  local result = answer(p)
  result.documentChanges[2].edits[1].annotationId = "outside"
  result.changeAnnotations = { outside = { label = "Outside", needsConfirmation = true } }
  rename(p, result)
  check(
    "an edit the server wants confirmed: left out",
    read(p.b) == "use foo\n" and heard("left out", "b.txt"),
    { read(p.b), said }
  )
end
do
  local p = project()
  write(p.b, "😀 '$foo'\n")
  rename(p, { documentChanges = { change(p.a, { edit(0, 3) }), change(p.b, { edit(3, 9) }) } })
  check("a name in quotes behind a wide character: renamed", read(p.b) == "😀 bar\n", read(p.b))
end
do
  local p = project()
  rename(p, answer(p, change(p.other, { edit(0, 3) })))
  check(
    "a file that is not there: not created",
    read(p.other) == nil and heard("left out", "other.txt") and read(p.b) == "use bar\n",
    said
  )
end

-- what the server does to files as a whole
do
  local p = project()
  rename(p, answer(p, operation("delete", p.b)), { hooks = not_b })
  check("a vetoed file is not deleted", read(p.b) == "use foo\n", { read(p.b), said })
end
do
  local p = project()
  write(p.other, "precious\n")
  rename(p, answer(p, operation("delete", p.other)))
  check("a deleted file is named", read(p.other) == nil and heard("deleted", "other.txt"), said)
  checkpoint.undo()
  check("a deleted file is in the checkpoint", read(p.other) == "precious\n", read(p.other))
end
do
  local p = project()
  write(p.other, "precious\n")
  add_line(p.other, "unsaved")
  rename(p, answer(p, operation("delete", p.other)))
  check(
    "a file with unsaved changes is not deleted",
    read(p.other) == "precious\n" and heard("left out", "other.txt"),
    { read(p.other), said }
  )
end
do
  local p = project()
  write(p.other, "precious\n")
  rename(p, answer(p, operation("create", p.other)))
  check("a file that is there is not emptied", read(p.other) == "precious\n", read(p.other))
  rename(p, answer(p, operation("create", p.other, { overwrite = true })))
  checkpoint.undo()
  check("one to be overwritten is in the checkpoint", read(p.other) == "precious\n", read(p.other))
end
do
  local p = project()
  local moved = {
    kind = "rename",
    oldUri = lsp_uri.from_fname(p.b),
    newUri = lsp_uri.from_fname(p.other),
  }
  rename(p, answer(p, moved))
  check(
    "a renamed file: its edits are in it, it is named",
    read(p.other) == "use bar\n" and read(p.b) == nil and heard("renamed or deleted", "b.txt"),
    { read(p.other), read(p.b), said }
  )
  checkpoint.undo()
  check("a renamed file: undo brings back the old one", read(p.b) == "use foo\n", read(p.b))
end

do -- the file of the match, in a folder that is renamed; a neighbour with a longer name is none of it
  local p = project()
  local folder = vim.fs.dirname(p.a)
  local near = folder .. "x"
  vim.fn.mkdir(near, "p")
  write(near .. "/c.txt", "near\n")
  local kept = load(near .. "/c.txt")
  local moved = {
    kind = "rename",
    oldUri = lsp_uri.from_fname(folder),
    newUri = lsp_uri.from_fname(folder .. "-new"),
  }
  rename(p, answer(p, moved))
  check(
    "a renamed folder: the edits are in its new files, the old ones stay away",
    read(folder .. "-new/a.txt") == "bar = 1\n"
      and read(folder .. "-new/b.txt") == "use bar\n"
      and read(p.a) == nil
      and read(p.b) == nil,
    { read(folder .. "-new/a.txt"), read(folder .. "-new/b.txt"), read(p.a), read(p.b), said }
  )
  check(
    "a renamed folder: a buffer beside it keeps its name",
    vim.fs.basename(vim.fs.dirname(vim.api.nvim_buf_get_name(kept))) == vim.fs.basename(near)
  )
end

-- a file operation the server wants confirmed: it alone is left out, the edits are not
local function both_renamed(p)
  return read(p.a) == "bar = 1\n" and read(p.b) == "use bar\n"
end
local NOTES = { ask = { label = "Sure?", needsConfirmation = true } }
for kind, make in pairs({
  create = function(p)
    return operation("create", p.other), nil, "other.txt"
  end,
  delete = function(p)
    write(p.other, "precious\n")
    return operation("delete", p.other), "precious\n", "other.txt"
  end,
  rename = function(p)
    write(p.other, "precious\n")
    local new = vim.fs.dirname(p.other) .. "/new.txt"
    return {
      kind = "rename",
      oldUri = lsp_uri.from_fname(p.other),
      newUri = lsp_uri.from_fname(new),
    },
      "precious\n",
      "other.txt"
  end,
}) do
  local p = project()
  local change_, before, name = make(p)
  change_.annotationId = "ask"
  local result = answer(p, change_)
  result.changeAnnotations = NOTES
  local spots = rename(p, result)
  check(
    kind .. " to be confirmed: the rest is renamed",
    both_renamed(p) and spots == 1,
    { read(p.a), read(p.b), said }
  )
  check(kind .. " to be confirmed: not done", read(p.other) == before, read(p.other))
  check(
    kind .. " to be confirmed: its file is named, only that",
    heard("1 file(s) left out", name) and not heard("new.txt"),
    said
  )
end
do
  local p = project()
  local moved = {
    kind = "rename",
    oldUri = lsp_uri.from_fname(p.a),
    newUri = lsp_uri.from_fname(p.other),
    annotationId = "ask",
  }
  local result = answer(p, moved)
  result.changeAnnotations = NOTES
  rename(p, result)
  check("rename of an edited file to be confirmed: it is edited", both_renamed(p), said)
end

-- what a server may leave out or send as null
do
  local null = vim.NIL
  for name, make in pairs({
    ["null for everything optional"] = function(p)
      local result = answer(p)
      for _, c in ipairs(result.documentChanges) do
        c.textDocument.version = null
        c.edits[1].annotationId = null
      end
      result.changeAnnotations, result.changes = null, null
      return result
    end,
    ["null for documentChanges, the edits in changes"] = function(p)
      return {
        documentChanges = null,
        changes = {
          [lsp_uri.from_fname(p.a)] = { edit(0, 3) },
          [lsp_uri.from_fname(p.b)] = { edit(4, 7) },
        },
      }
    end,
    ["empty documentChanges, the edits in changes"] = function(p)
      return {
        documentChanges = {},
        changes = {
          [lsp_uri.from_fname(p.a)] = { edit(0, 3) },
          [lsp_uri.from_fname(p.b)] = { edit(4, 7) },
        },
      }
    end,
    ["an annotation that is not there"] = function(p)
      local result = answer(p)
      result.documentChanges[2].edits[1].annotationId = "gone"
      return result
    end,
    ["null for an annotation"] = function(p)
      local result = answer(p)
      result.documentChanges[2].edits[1].annotationId = "ask"
      result.changeAnnotations = { ask = null }
      return result
    end,
    ["null for the options of an operation"] = function(p)
      write(p.other, "precious\n")
      return answer(p, operation("create", p.other, null))
    end,
  }) do
    local p = project()
    rename(p, make(p))
    check(name .. ": both files are renamed", both_renamed(p), { read(p.a), read(p.b), said })
    check(
      name .. ": no other file is touched",
      read(p.other) == nil or read(p.other) == "precious\n"
    )
  end

  for name, uri in pairs({
    ["another scheme"] = "jdt://contents/A.class",
    ["no address"] = "just text",
    ["null"] = null,
  }) do
    local p = project()
    rename(p, answer(p, { kind = "create", uri = uri }))
    check(
      "a file operation on " .. name .. ": left out, the rest is renamed",
      both_renamed(p) and heard("left out", uri == null and "create" or uri),
      { read(p.a), read(p.b), said }
    )
    check("a file operation on " .. name .. ": no folder is made", vim.fn.isdirectory("jdt:") == 0)
    p = project()
    rename(p, answer(p, { kind = "rename", oldUri = lsp_uri.from_fname(p.b), newUri = uri }))
    check(
      "a file renamed to " .. name .. ": it stays, with its edits",
      both_renamed(p) and heard("left out", "b.txt"),
      { read(p.a), read(p.b), said }
    )
  end
  local p = project()
  rename(p, answer(p, change("jdt://contents/A.class", { edit(0, 3) })))
  check("edits in another scheme: left out", both_renamed(p) and heard("left out", "jdt:"), said)
  p = project()
  rename(p, answer(p, { kind = "no such operation" }))
  check(
    "an unknown operation: the unsaved files are named, nothing raises on the way",
    heard("not written", "a.txt", "b.txt") and not heard("rename failed"),
    said
  )
end

-- an answer that is no edit is said, one without an edit is not
for name, result in pairs({
  ["edits = null"] = {
    documentChanges = { { textDocument = { uri = "file:///x" }, edits = vim.NIL } },
  },
  ["no textDocument"] = { documentChanges = { { edits = {} } } },
  ["null in the list"] = { documentChanges = { vim.NIL } },
  ["changes is text"] = { changes = "none" },
  ["text"] = "none",
}) do
  local p = project()
  rename(p, result)
  check("unreadable, " .. name .. ": said", heard("cannot be read", "1 spot(s)", "a.txt"), said)
  check(
    "unreadable, " .. name .. ": the match is replaced as text",
    read(p.a) == "bar = 1\n" and read(p.b) == "use foo\n",
    read(p.a)
  )
end
for name, result in pairs({
  ["empty"] = {},
  ["null"] = vim.NIL,
  ["null lists"] = { changes = vim.NIL, documentChanges = vim.NIL },
  ["empty lists"] = { changes = {}, documentChanges = {} },
}) do
  local p = project()
  rename(p, result)
  check(
    "without an edit, " .. name .. ": replaced as text, and that is said",
    read(p.a) == "bar = 1\n" and heard("--lsp: 1 spot(s)", "as plain text") and not heard("read"),
    said
  )
end

-- an error on the way is said, and nothing is replaced as text behind it
do
  local p = project()
  local lsp = require("replacer.lsp_rename")
  local real = lsp.prepare
  lsp.prepare = function()
    error("out of cheese\nsecond line")
  end
  local spots = rename(p, answer(p))
  lsp.prepare = real
  check("an error: it is said", heard("--lsp: the rename failed", "out of cheese"), said)
  check("an error: the first line of it", not heard("second line"), said)
  check(
    "an error: the match is left alone and named",
    read(p.a) == "foo = 1\n" and spots == 0 and heard("left alone", "a.txt"),
    { read(p.a), said }
  )
end

vim.fn.stdpath = stdpath
vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
