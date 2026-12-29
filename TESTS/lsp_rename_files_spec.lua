-- Headless test: what `--lsp` does to files. The server's rename reaches files the search did not name; they are written,
-- asked for (`before_apply`, `safe_mode`) and kept in the checkpoint like every other file of a replace. Unsaved work of
-- the user is neither written nor lost, and a rename that may not touch one of its files changes none.
-- Run:  nvim -l TESTS/lsp_rename_files_spec.lua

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

local api = vim.api
vim.o.swapfile = false
local tmp = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(tmp, "p")

-- the checkpoints go into a throwaway data folder
local stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  return what == "data" and tmp .. "/data" or stdpath(what)
end

local said = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg)
  said[#said + 1] = tostring(msg)
end
local function told(...)
  local wanted = { ... }
  for _, msg in ipairs(said) do
    local all = true
    for _, part in ipairs(wanted) do
      all = all and msg:find(part, 1, true) ~= nil
    end
    if all then
      return true
    end
  end
  return false
end

local lsp_uri = require("lib.nvim.uri")
local config, dispatch = require("replacer.config"), require("replacer.dispatch")
local checkpoint = require("replacer.checkpoint")

local function disk(path)
  local fh = io.open(path, "rb")
  if not fh then
    return nil
  end
  local text = fh:read("*a")
  fh:close()
  return text
end

local function put(path, text)
  local fh = assert(io.open(path, "wb"))
  fh:write(text)
  fh:close()
end

local function text_of(bufnr)
  return table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), "|")
end

local function base(path)
  return vim.fs.basename(path)
end

local number = 0
---Three files of one project: `a` is searched and open, `b` is not open, `c` is open with an unsaved line on top.
local function project()
  number = number + 1
  local root = ("%s/p%d"):format(tmp, number)
  vim.fn.mkdir(root, "p")
  local p = { a = root .. "/a.txt", b = root .. "/b.txt", c = root .. "/c.txt", root = root }
  put(p.a, "foo = 1 -- foo\n")
  put(p.b, "use foo\n")
  put(p.c, "c foo\n")
  p.abuf = vim.fn.bufadd(p.a)
  vim.fn.bufload(p.abuf)
  p.cbuf = vim.fn.bufadd(p.c)
  vim.fn.bufload(p.cbuf)
  api.nvim_buf_set_lines(p.cbuf, 0, 0, false, { "unsaved work" })
  return p
end

local function at(line, char, new)
  return {
    range = {
      start = { line = line, character = char },
      ["end"] = { line = line, character = char + 3 },
    },
    newText = new,
  }
end

---The rename of the symbol of a project, as the server sees it (the unsaved text of `c` included).
local function rename_of(p, new)
  return {
    [lsp_uri.from_fname(p.a)] = { at(0, 0, new) },
    [lsp_uri.from_fname(p.b)] = { at(0, 4, new) },
    [lsp_uri.from_fname(p.c)] = { at(1, 2, new) },
  }
end

local function match(path, lnum, col0, line)
  return { id = 0, path = path, lnum = lnum, col0 = col0, old = "foo", line = line }
end

local function symbol(p)
  return match(p.a, 1, 0, "foo = 1 -- foo")
end

---`:Replace foo <new> --lsp --all` on `items`; `answer(n, params)` is the server.
---@param attached integer|nil  # the only buffer the server knows
---@param second table|nil      # another server, for every other buffer than `attached`
---@param interactive boolean|nil # out of the picker, not `--all`
---@return integer spots, integer files
local function replace(items, new, overrides, answer, attached, second, interactive)
  local asked = 0
  local client = {
    id = attached and 4711,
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
  local function clients(filter)
    if attached and filter and filter.bufnr ~= attached then
      return { second }
    end
    return { client }
  end
  vim.lsp.get_clients, vim.lsp.get_active_clients = clients, clients
  local cfg = config.resolve(vim.tbl_extend("force", {
    lsp = true,
    confirm_all = false,
    confirm_wide_scope = false,
    checkpoint = false,
    write_changes = true,
  }, overrides))
  local files, spots
  said = {}
  dispatch.dispatch(
    { old = "foo", new = new, all = not interactive },
    cfg,
    true,
    items,
    function(_, f, n)
      files, spots = f, n
    end
  )
  vim.wait(3000, function()
    return spots ~= nil
  end, 10)
  vim.lsp.get_clients, vim.lsp.get_active_clients = get_clients, get_active
  return spots, files
end

---Whether nothing at all happened to the files and buffers of `p`.
local function untouched(p)
  local b = vim.fn.bufadd(p.b)
  local now = {
    disk(p.a),
    disk(p.b),
    disk(p.c),
    text_of(p.abuf),
    text_of(p.cbuf),
    vim.bo[p.abuf].modified,
    vim.bo[p.cbuf].modified,
    not api.nvim_buf_is_loaded(b) or text_of(b) == "use foo",
  }
  return vim.deep_equal(now, {
    "foo = 1 -- foo\n",
    "use foo\n",
    "c foo\n",
    "foo = 1 -- foo",
    "unsaved work|c foo",
    false,
    true,
    true,
  }),
    now
end

-- the files the server renames in
do
  local p = project()
  local asked = {}
  local spots, files = replace({ symbol(p) }, "foox", {
    hooks = {
      before_apply = function(ctx)
        asked[base(ctx.path)] = ctx
      end,
    },
  }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check("the searched file is written", disk(p.a) == "foox = 1 -- foo\n", disk(p.a))
  check("a file that was not open is written", disk(p.b) == "use foox\n", disk(p.b))
  check("unsaved work is not written", disk(p.c) == "c foo\n", disk(p.c))
  check(
    "unsaved work is there, with the rename",
    text_of(p.cbuf) == "unsaved work|c foox" and vim.bo[p.cbuf].modified,
    text_of(p.cbuf)
  )
  check("the file that is not written is named", told("not saved", "c.txt"), said)
  check("only that one is named", not told("not saved", "b.txt"), said)
  check(
    "one spot, two files: the unsaved one is not counted",
    spots == 1 and files == 2,
    { spots, files }
  )
  check("before_apply hears of every file", asked["a.txt"] and asked["b.txt"] and asked["c.txt"])
  local m = asked["b.txt"] and asked["b.txt"].matches[1] or {}
  check(
    "before_apply gets what is about to change",
    m.lnum == 1 and m.col0 == 4 and m.old == "foo" and m.line == "use foo",
    m
  )
end

-- a file it may not touch: a symbol is not renamed by half
for _, name in ipairs({ "a", "b", "c" }) do
  local p = project()
  local spots = replace({ symbol(p) }, "foox", {
    hooks = {
      before_apply = function(ctx)
        return base(ctx.path) ~= name .. ".txt"
      end,
    },
  }, function()
    return { changes = rename_of(p, "foox") }
  end)
  local same, now = untouched(p)
  check(("before_apply refuses %s: nothing is changed"):format(name), same and spots == 0, now)
  check(
    ("before_apply refuses %s: it is said"):format(name),
    told("left alone", "a.txt", name .. ".txt (before_apply)"),
    said
  )
end
do
  local p = project()
  vim.fn.setfperm(p.b, "r--r--r--")
  local spots = replace({ symbol(p) }, "foox", { safe_mode = true }, function()
    return { changes = rename_of(p, "foox") }
  end)
  vim.fn.setfperm(p.b, "rw-rw-rw-")
  local same, now = untouched(p)
  check("safe_mode, a read-only file: nothing is changed", same and spots == 0, now)
  check("safe_mode, a read-only file: it is said", told("b.txt (safe_mode: read-only)"), said)
end
do
  local p, q = project(), project()
  replace({ symbol(p), symbol(q) }, "foox", {
    hooks = {
      before_apply = function(ctx)
        return not vim.endswith(ctx.path:gsub("\\", "/"), base(p.root) .. "/b.txt")
      end,
    },
  }, function(n)
    return { changes = rename_of(n == 1 and p or q, "foox") }
  end)
  local same, now = untouched(p)
  check("two symbols: the refused one is left alone", same, now)
  check("two symbols: the other one is renamed", disk(q.b) == "use foox\n", disk(q.b))
end

-- :ReplaceUndo
do
  local p = project()
  -- the second match is a comment the server does not rename: replaced as text, behind the longer name
  local items = { symbol(p), match(p.a, 1, 11, "foo = 1 -- foo") }
  replace(items, "foox", { checkpoint = true }, function(n)
    if n == 1 then
      return { changes = rename_of(p, "foox") }
    end
  end)
  check("both ways in one file: written", disk(p.a) == "foox = 1 -- foox\n", disk(p.a))
  local restored, _, kept = checkpoint.undo()
  check("undo: every file is restored", restored == 3 and #kept == 0, { restored, kept })
  local same, now = untouched(p)
  check("undo: files and unsaved work are as before", same, now)
end
do
  local p = project()
  replace({ symbol(p) }, "foox", { checkpoint = true }, function()
    return { changes = rename_of(p, "foox") }
  end)
  api.nvim_buf_set_lines(p.cbuf, 0, 1, false, { "more work" })
  local _, _, kept = checkpoint.undo()
  check(
    "undo: a buffer edited since is left alone",
    text_of(p.cbuf) == "more work|c foox" and #kept == 1,
    { text_of(p.cbuf), kept }
  )
  checkpoint.undo(nil, true)
  check(
    "undo!: the buffer is put back, its file is not written",
    text_of(p.cbuf) == "unsaved work|c foo" and disk(p.c) == "c foo\n",
    { text_of(p.cbuf), disk(p.c) }
  )
end
do
  local p = project()
  replace({ symbol(p) }, "foox", { checkpoint = true }, function()
    return { changes = rename_of(p, "foox") }
  end)
  vim.cmd("bwipeout! " .. p.cbuf)
  checkpoint.undo()
  check("undo: discarded work is not written", disk(p.c) == "c foo\n", disk(p.c))
end
do
  local p = project()
  replace({ symbol(p) }, "foox", { checkpoint = true }, function()
    return { changes = rename_of(p, "foox") }
  end)
  api.nvim_buf_call(p.cbuf, function()
    vim.cmd("silent write")
  end)
  checkpoint.undo()
  check(
    "undo: what the user saved since goes back on disk",
    disk(p.c) == "unsaved work\nc foo\n",
    disk(p.c)
  )
end

do
  local p = project()
  -- "ä" in latin1, CRLF, no line end at the end of the file
  local raw = "\228 foo\r\nend"
  put(p.c, raw)
  api.nvim_buf_call(p.cbuf, function()
    vim.cmd("silent edit! ++enc=latin1 ++ff=dos")
  end)
  api.nvim_buf_set_lines(p.cbuf, 0, 0, false, { "ü unsaved" })
  replace({ symbol(p) }, "foox", { checkpoint = true }, function()
    return { changes = rename_of(p, "foox") }
  end)
  local renamed = text_of(p.cbuf)
  local _, _, kept = checkpoint.undo()
  check(
    "undo: a latin1 file with CRLF",
    renamed == "ü unsaved|ä foox|end"
      and text_of(p.cbuf) == "ü unsaved|ä foo|end"
      and disk(p.c) == raw
      and #kept == 0,
    { renamed, text_of(p.cbuf), kept }
  )
end

-- a text replace in the file the rename left unsaved
do
  local p = project()
  api.nvim_buf_set_lines(p.cbuf, 1, 2, false, { "c foo -- foo" })
  local spots, files = replace(
    { symbol(p), match(p.c, 2, 9, "c foo -- foo") },
    "foox",
    { checkpoint = true },
    function(n)
      if n == 1 then
        return { changes = rename_of(p, "foox") }
      end
    end
  )
  check("a match beside unsaved work: replaced", text_of(p.cbuf) == "unsaved work|c foox -- foox")
  check("a match beside unsaved work: not written", disk(p.c) == "c foo\n", disk(p.c))
  check("a match beside unsaved work: its file is not counted", spots == 2 and files == 2, files)
  local _, _, kept = checkpoint.undo()
  check(
    "a match beside unsaved work: undone",
    text_of(p.cbuf) == "unsaved work|c foo -- foo" and #kept == 0,
    { text_of(p.cbuf), kept }
  )
end

-- the server wants to do something to the files themselves
do
  local function uri(path)
    return lsp_uri.from_fname(path)
  end
  for _, kind in ipairs({ "rename", "create", "delete" }) do
    local p = project()
    local operation = kind == "rename"
        and { kind = kind, oldUri = uri(p.c), newUri = uri(p.root .. "/new.txt") }
      or { kind = kind, uri = uri(p.b) }
    local spots = replace({ symbol(p) }, "foox", { checkpoint = true }, function()
      return {
        documentChanges = {
          { textDocument = { uri = uri(p.a), version = 0 }, edits = { at(0, 0, "foox") } },
          operation,
        },
      }
    end)
    local same, now = untouched(p)
    check(kind .. " of a file: nothing is changed", same and spots == 0, now)
    check(kind .. " of a file: no new file", disk(p.root .. "/new.txt") == nil)
    check(kind .. " of a file: it is said", told("left alone", kind), said)
  end
end

-- the text is not the one the server answered for
do
  local p = project()
  replace({ symbol(p) }, "foox", {
    hooks = {
      before_apply = function(ctx)
        if base(ctx.path) == "b.txt" then
          api.nvim_buf_set_lines(p.abuf, 0, 0, false, { "foo from the hook" })
        end
      end,
    },
  }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(
    "a hook that edits: the rename is not put over it",
    text_of(p.abuf) == "foo from the hook|foo = 1 -- foo" and disk(p.b) == "use foo\n",
    text_of(p.abuf)
  )
end
do
  local p = project()
  local bbuf = vim.fn.bufadd(p.b)
  vim.fn.bufload(bbuf)
  put(p.b, "another program was here\nuse foo\n")
  replace({ symbol(p) }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(
    "a file changed on disk under its buffer: not overwritten",
    disk(p.b) == "another program was here\nuse foo\n",
    disk(p.b)
  )
  check("a file changed on disk: nothing else renamed", disk(p.a) == "foo = 1 -- foo\n", disk(p.a))
end
do
  local p = project()
  replace({ symbol(p) }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end, p.abuf)
  local same, now = untouched(p)
  check("unsaved work the server was not told of: nothing is changed", same, now)
end

-- two servers that rename in the same files: the second answer is about the text before the first
do
  local p = project()
  local second = {
    offset_encoding = "utf-16",
    supports_method = function()
      return true
    end,
    request = function(_, _, _, handler)
      handler(nil, { changes = rename_of(p, "foox") })
      return true
    end,
  }
  replace({ symbol(p), match(p.c, 2, 2, "c foo") }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end, p.abuf, second)
  check(
    "two servers: renamed once",
    disk(p.a) == "foox = 1 -- foo\n" and disk(p.b) == "use foox\n",
    { disk(p.a), disk(p.b) }
  )
  check("two servers: it is said", told("another server"), said)
end

-- an edit that raises on the way: nothing of it is written
do
  local p = project()
  local apply_edit = vim.lsp.util.apply_workspace_edit
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.lsp.util.apply_workspace_edit = function(...)
    apply_edit(...)
    error("raised on the way")
  end
  replace({ symbol(p) }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end)
  vim.lsp.util.apply_workspace_edit = apply_edit
  check(
    "a failed edit: nothing is written",
    disk(p.a) == "foo = 1 -- foo\n" and disk(p.b) == "use foo\n",
    { disk(p.a), disk(p.b) }
  )
  check("a failed edit: its files are named", told("not saved", "a.txt", "b.txt", "c.txt"), said)
end

-- a hook that closes a buffer does not keep the other files from being written
for _, event in ipairs({ "after_apply", "before_write" }) do
  local p = project()
  local spots, files = replace({ symbol(p) }, "foox", {
    hooks = {
      [event] = function(ctx)
        if base(ctx.path) == "a.txt" then
          vim.cmd("bwipeout! " .. p.abuf)
        end
      end,
    },
  }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(event .. " closes a buffer: the rest is written", disk(p.b) == "use foox\n", disk(p.b))
  check(event .. " closes a buffer: the rest is named", told("not saved", "c.txt"), said)
  check(event .. " closes a buffer: said as a failed write", told("failed to write", "a.txt"), said)
  check(
    event .. " closes a buffer: not counted",
    spots == 0 and files == 1 and disk(p.a) == "foo = 1 -- foo\n",
    { spots, files }
  )
end

---An edit from column `from` to `to` of a line.
local function edit(line, from, to, new)
  return {
    range = { start = { line = line, character = from }, ["end"] = { line = line, character = to } },
    newText = new,
  }
end

-- the match is not where it was found: the server is not asked for what stands there now
do
  local p = project()
  api.nvim_buf_set_lines(p.abuf, 0, 0, false, { "bar = 2" })
  local asked = 0
  replace({ symbol(p) }, "foox", {}, function()
    asked = asked + 1
    return { changes = { [lsp_uri.from_fname(p.b)] = { at(0, 4, "foox") } } }
  end)
  check(
    "an unsaved line above: another symbol is not renamed",
    asked == 0 and disk(p.b) == "use foo\n" and text_of(p.abuf) == "bar = 2|foo = 1 -- foo",
    { asked, disk(p.b), text_of(p.abuf) }
  )
end
do
  -- the same text at the same place, on another line
  local p = project()
  api.nvim_buf_set_lines(p.abuf, 0, 0, false, { "foo other" })
  local asked = 0
  replace({ symbol(p) }, "foox", {}, function()
    asked = asked + 1
  end)
  check(
    "an unsaved line above with the same name: not asked, not replaced",
    asked == 0 and text_of(p.abuf) == "foo other|foo = 1 -- foo",
    { asked, text_of(p.abuf) }
  )
end
do
  -- file after file: the rename of the first has moved the second match of b
  local p = project()
  put(p.b, "foo(foo,ab)\n")
  local line = "foo(foo,ab)"
  local first, second = match(p.b, 1, 0, line), match(p.b, 1, 4, line)
  local words = {}
  local function server(_, params)
    local buf = lsp_uri.to_buf(params.textDocument.uri)
    local at_line =
      api.nvim_buf_get_lines(buf, params.position.line, params.position.line + 1, false)
    local word = at_line[1]:sub(params.position.character + 1):match("^[%w_]+")
    words[#words + 1] = word
    if word == "foo" then
      return {
        changes = {
          [lsp_uri.from_fname(p.a)] = { edit(0, 0, 3, "x") },
          [lsp_uri.from_fname(p.b)] = { edit(0, 0, 3, "x"), edit(0, 4, 7, "x") },
        },
      }
    end
  end
  replace({ symbol(p) }, "x", {}, server)
  replace({ first, second }, "x", {}, server)
  check(
    "a shorter name, the next file: no other symbol is asked for",
    vim.deep_equal(words, { "foo" }) and disk(p.b) == "x(x,ab)\n",
    { words, disk(p.b) }
  )
end
do
  -- the searched file has changed on disk since it was opened
  local p = project()
  put(p.a, "new line\nfoo = 1 -- foo\n")
  replace({ match(p.a, 2, 0, "foo = 1 -- foo") }, "foox", {}, function()
    return {
      changes = {
        [lsp_uri.from_fname(p.a)] = { at(1, 0, "foox") },
        [lsp_uri.from_fname(p.b)] = { at(0, 4, "foox") },
      },
    }
  end)
  check(
    "a buffer older than its file is read again before the server is asked",
    disk(p.a) == "new line\nfoox = 1 -- foo\n" and disk(p.b) == "use foox\n",
    { disk(p.a), disk(p.b) }
  )
end

-- two symbols in one place: { foo } is the property and the variable
for name, answers in pairs({
  replaced = { edit(0, 19, 22, "foo: foox"), edit(0, 19, 22, "foox: foo") },
  inserted = { edit(0, 19, 19, "foox: "), edit(0, 19, 22, "foox") },
}) do
  local p = project()
  local line = "let foo = 1; x = { foo }; x.foo"
  put(p.b, line .. "\n")
  local uri = lsp_uri.from_fname(p.b)
  local spots = replace({ match(p.b, 1, 4, line), match(p.b, 1, 28, line) }, "foox", {}, function(n)
    return {
      changes = {
        [uri] = n == 1 and { edit(0, 4, 7, "foox"), answers[1] }
          or { answers[2], edit(0, 28, 31, "foox") },
      },
    }
  end)
  local wanted = name == "replaced" and "let foox = 1; x = { foo: foox }; x.foo\n"
    or "let foox = 1; x = { foox: foo }; x.foo\n"
  check(name .. " by two symbols: only the first is renamed", disk(p.b) == wanted, disk(p.b))
  check(
    name .. " by two symbols: the second is said",
    spots == 1 and told("1 spot(s) left alone", "b.txt (overlaps"),
    { spots, said }
  )
end
for name, answers in pairs({
  ["behind"] = { edit(0, 0, 4, "foox:"), edit(0, 3, 7, ":foox") },
  ["in front"] = { edit(0, 3, 7, ":foox"), edit(0, 0, 4, "foox:") },
}) do
  local p = project()
  put(p.b, "foo:foo\n")
  replace({ match(p.b, 1, 0, "foo:foo"), match(p.b, 1, 4, "foo:foo") }, "foox", {}, function(n)
    return { changes = { [lsp_uri.from_fname(p.b)] = { answers[n] } } }
  end)
  check(
    ("the edit of the second symbol begins %s: only the first is renamed"):format(name),
    disk(p.b) == (name == "behind" and "foox:foo\n" or "foo:foox\n") and told("b.txt (overlaps"),
    { disk(p.b), said }
  )
end
do
  local p = project()
  local spots = replace({ symbol(p) }, "foox", {}, function()
    return {
      changes = { [lsp_uri.from_fname(p.a)] = { edit(0, 0, 3, "foox"), edit(0, 0, 5, "foox =") } },
    }
  end)
  local same, now = untouched(p)
  check("one answer that overlaps itself: nothing is changed", same and spots == 0, now)
end

-- the server knows an older text of a file that is not open
do
  local p = project()
  put(p.b, "abcdefghij\nuse foo\n")
  replace({ symbol(p) }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(
    "an older text of a file that is not open: nothing is written",
    disk(p.b) == "abcdefghij\nuse foo\n" and disk(p.a) == "foo = 1 -- foo\n",
    { disk(p.a), disk(p.b) }
  )
  check("an older text of a file: it is said", told("left alone", "b.txt (no 'foo'"), said)
end
do
  -- part of a longer name is not the name
  local p = project()
  put(p.b, "use foobar\n")
  replace({ symbol(p) }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end)
  check("the start of a longer name: nothing is written", disk(p.b) == "use foobar\n", disk(p.b))
end
-- what servers send for a rename beside the plain word
for name, case in pairs({
  ["an insertion before the name"] = { edit(0, 4, 4, "foox: "), "use foox: foo\n" },
  ["an insertion behind the name"] = { edit(0, 7, 7, "x"), "use foox\n" },
  ["a part of the name"] = { edit(0, 5, 7, "oox"), "use foox\n" },
  ["a range around the name"] = { edit(0, 0, 7, "use foox"), "use foox\n" },
  ["the whole file"] = {
    {
      range = { start = { line = 0, character = 0 }, ["end"] = { line = 1, character = 0 } },
      newText = "use foox\n",
    },
    "use foox\n",
  },
}) do
  local p = project()
  replace({ symbol(p) }, "foox", {}, function()
    return {
      changes = {
        [lsp_uri.from_fname(p.a)] = { at(0, 0, "foox") },
        [lsp_uri.from_fname(p.b)] = { case[1] },
      },
    }
  end)
  check(name .. ": applied", disk(p.b) == case[2], { disk(p.b), said })
end

-- an edit that replaces more than the name: what stands around it has to come back
for name, case in pairs({
  ["another name with a sign in front"] = { "$foo = 1", 1, { edit(0, 0, 4, "foox") } },
  ["a name with a dash"] = { "foo-bar", 0, { edit(0, 0, 7, "foox") } },
  ["a letter outside of ASCII behind"] = {
    "foo fooä",
    0,
    { at(0, 0, "foox"), edit(0, 4, 8, "foox") },
  },
  ["a line without its end"] = { "foo + rest", 0, { edit(0, 0, 10, "foox + ") } },
  ["a line with something new in front"] = { "a + foo", 4, { edit(0, 0, 7, "b + a + foox") } },
  ["a line without its middle"] = { "foo + foo", 0, { edit(0, 0, 9, "foox foox") } },
}) do
  local p = project()
  put(p.b, case[1] .. "\n")
  replace({ match(p.b, 1, case[2], case[1]) }, "foox", {}, function()
    return { changes = { [lsp_uri.from_fname(p.b)] = case[3] } }
  end)
  check(name .. ": nothing is written", disk(p.b) == case[1] .. "\n", disk(p.b))
  check(name .. ": it is said", told("left alone", "b.txt ("), said)
end
do
  local p = project()
  put(p.b, "fooä = 1\n")
  local asked = 0
  replace({ match(p.b, 1, 0, "fooä = 1") }, "foox", {}, function()
    asked = asked + 1
    return { changes = { [lsp_uri.from_fname(p.b)] = { edit(0, 0, 4, "foox") } } }
  end)
  check(
    "the start of a name with an umlaut: replaced as text",
    disk(p.b) == "fooxä = 1\n",
    disk(p.b)
  )
  check("the start of a name with an umlaut: the server is not asked", asked == 0, asked)
end
for name, case in pairs({
  ["quotes around the name"] = {
    't["foo"] = t.foo',
    13,
    { edit(0, 2, 7, '"foox"'), at(0, 13, "foox") },
    't["foox"] = t.foox',
  },
  ["a line with the name twice"] = {
    "foo + (foo)",
    0,
    { edit(0, 0, 11, "foox + (foox)") },
    "foox + (foox)",
  },
  ["the whole file, up to the line behind the last"] = {
    "foo()",
    0,
    {
      {
        range = { start = { line = 0, character = 0 }, ["end"] = { line = 1, character = 0 } },
        newText = "foox()\n",
      },
    },
    "foox()",
  },
  ["the alias of an import"] = {
    'import "x/foo"; foo.A()',
    16,
    { edit(0, 7, 7, "foox "), at(0, 16, "foox") },
    'import foox "x/foo"; foox.A()',
  },
}) do
  local p = project()
  put(p.b, case[1] .. "\n")
  replace({ match(p.b, 1, case[2], case[1]) }, "foox", {}, function()
    return { changes = { [lsp_uri.from_fname(p.b)] = case[3] } }
  end)
  check(name .. ": applied", disk(p.b) == case[4] .. "\n", { disk(p.b), said })
end
do
  -- an insertion where the line does not have the name: the server knows an older text
  local p = project()
  replace({ symbol(p) }, "foox", {}, function()
    return {
      changes = {
        [lsp_uri.from_fname(p.a)] = { at(0, 0, "foox") },
        [lsp_uri.from_fname(p.c)] = { edit(0, 3, 3, "foox ") },
      },
    }
  end)
  local same, now = untouched(p)
  check("an insertion in a line without the name: nothing is changed", same, now)
end

-- many edits in one file: the work grows with their number, not with its square
do
  ---@return integer reads  # how often the place of an edit was looked at
  local function reads_for(count)
    local p = project()
    put(p.b, ("foo\n"):rep(count))
    local reads, edits = 0, {}
    for i = 1, count do
      local plain = at((i * 7) % count, 0, "foox") -- not in order; 7 and `count` have no common divisor
      edits[i] = {
        newText = plain.newText,
        range = setmetatable({}, {
          __index = function(_, key)
            reads = reads + 1
            return plain.range[key]
          end,
        }),
      }
    end
    replace({ match(p.b, 1, 0, "foo") }, "foox", {}, function()
      return { changes = { [lsp_uri.from_fname(p.b)] = edits } }
    end)
    check(count .. " edits in one file: applied", disk(p.b) == ("foox\n"):rep(count), said)
    return reads
  end
  local few, many = reads_for(200), reads_for(1600)
  check("eight times the edits: not much more than eight times the work", many < 14 * few, {
    few,
    many,
  })
end

-- one match taken in the picker: the server reaches other files all the same
do
  local engine, fzf = require("replacer.pickers.engine"), package.loaded["replacer.pickers.fzf"]
  local resolve = engine.resolve
  engine.resolve = function()
    return "fzf"
  end
  package.loaded["replacer.pickers.fzf"] = {
    run = function(_, items, new, cfg, apply_func, state)
      apply_func({ items[1] }, new, cfg.write_changes, function() end)
      state.on_close()
    end,
  }
  for _, lsp in ipairs({ true, false }) do
    local p = project()
    local before = #checkpoint.list()
    replace({ symbol(p) }, "foox", { checkpoint = true, lsp = lsp }, function()
      return { changes = rename_of(p, "foox") }
    end, nil, nil, true)
    local made = #checkpoint.list() - before
    if lsp then
      local changed = disk(p.b)
      checkpoint.undo()
      local same, now = untouched(p)
      check(
        "a single match in the picker, --lsp: every file is undone",
        made == 1 and changed == "use foox\n" and same,
        { made, changed, now }
      )
    else
      check("a single match in the picker, as text: no checkpoint", made == 0, made)
    end
  end
  engine.resolve, package.loaded["replacer.pickers.fzf"] = resolve, fzf
end

-- a hook saves a file and closes its buffer
do
  local p = project()
  local spots, files = replace({ symbol(p) }, "foox", {
    hooks = {
      after_apply = function(ctx)
        if base(ctx.path) == "a.txt" then
          api.nvim_buf_call(p.abuf, function()
            vim.cmd("silent write")
          end)
          vim.cmd("bdelete " .. p.abuf)
        end
      end,
    },
  }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(
    "after_apply saves and closes a buffer: no failed write, and counted",
    spots == 1 and files == 2 and not told("failed to write"),
    { spots, files, said }
  )
end

-- a hook saves the files itself: written, counted and in the checkpoint
do
  local p = project()
  local spots, files = replace({ symbol(p) }, "foox", {
    checkpoint = true,
    hooks = {
      after_apply = function(ctx)
        api.nvim_buf_call(vim.fn.bufadd(ctx.path), function()
          vim.cmd("silent write")
        end)
      end,
    },
  }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(
    "a hook saves the renamed files: counted",
    spots == 1 and files == 3 and disk(p.c) == "unsaved work\nc foox\n",
    { spots, files, disk(p.c) }
  )
  local restored, _, kept = checkpoint.undo()
  local same, now = untouched(p)
  check(
    "a hook saves the renamed files: undone, the unsaved work is unsaved again",
    same and restored == 3 and #kept == 0,
    { restored, kept, now }
  )
end

-- files that cannot be written, known before the first change
for name, prepare in pairs({
  ["a read-only file"] = function(p)
    vim.fn.setfperm(p.b, "r--r--r--")
  end,
  ["a buffer opened with :view"] = function(p)
    local b = vim.fn.bufadd(p.b)
    vim.fn.bufload(b)
    vim.bo[b].readonly = true
  end,
  ["a buffer that is not modifiable"] = function(p)
    local b = vim.fn.bufadd(p.b)
    vim.fn.bufload(b)
    vim.bo[b].modifiable = false
  end,
}) do
  local p = project()
  prepare(p)
  local spots = replace({ symbol(p) }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end)
  vim.fn.setfperm(p.b, "rw-rw-rw-")
  local same, now = untouched(p)
  check(name .. ": nothing is changed", same and spots == 0, now)
  local why = name:find("modifiable") and "not modifiable" or "read-only"
  check(name .. ": it is said", told("left alone", ("b.txt (%s)"):format(why)), said)
end
do
  local p = project()
  os.remove(p.b)
  local spots = replace({ symbol(p) }, "foox", {}, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(
    "a file that is gone: nothing is changed, no file is made",
    spots == 0 and disk(p.b) == nil and disk(p.a) == "foo = 1 -- foo\n",
    { spots, disk(p.a), disk(p.b) }
  )
  check("a file that is gone: it is said", told("left alone", "b.txt (no such file)"), said)
end

-- a write that fails all the same
do
  local p = project()
  local spots, files = replace({ symbol(p) }, "foox", {
    checkpoint = true,
    hooks = {
      before_write = function(ctx)
        if base(ctx.path) == "b.txt" then
          vim.fn.setfperm(p.b, "r--r--r--")
        end
      end,
    },
  }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check("a write that fails: it is said", told("failed to write", "b.txt"), said)
  check("a write that fails: not counted", spots == 1 and files == 1, { spots, files })
  said = {}
  local restored, _, kept = checkpoint.undo()
  vim.fn.setfperm(p.b, "rw-rw-rw-")
  local same, now = untouched(p)
  check(
    "undo after a write that failed: the buffer, too",
    same and restored == 3 and #kept == 0 and not vim.bo[vim.fn.bufadd(p.b)].modified,
    { restored, kept, now, said }
  )
end

-- a refused rename and :ReplaceUndo
do
  local p = project()
  replace({ symbol(p) }, "foox", { checkpoint = true }, function()
    return { changes = rename_of(p, "foox") }
  end)
  local good = checkpoint.list()[1]
  local again = match(p.a, 1, 0, "foox = 1 -- foo")
  again.old = "foox"
  replace({ again }, "fooy", {
    checkpoint = true,
    hooks = {
      before_apply = function()
        return false
      end,
    },
  }, function()
    return { changes = { [lsp_uri.from_fname(p.a)] = { edit(0, 0, 4, "fooy") } } }
  end)
  check("a refused rename leaves no checkpoint", checkpoint.list()[1] == good, checkpoint.list())
  checkpoint.undo()
  local same, now = untouched(p)
  check("undo after a refused rename: the one before it", same, now)
end
do
  -- one symbol renamed, the other refused: the file of the refused one is worked on afterwards
  local p, q = project(), project()
  replace({ symbol(p), symbol(q) }, "foox", {
    checkpoint = true,
    hooks = {
      before_apply = function(ctx)
        return not vim.endswith(ctx.path:gsub("\\", "/"), base(p.root) .. "/b.txt")
      end,
    },
  }, function(n)
    return { changes = rename_of(n == 1 and p or q, "foox") }
  end)
  api.nvim_buf_set_lines(p.abuf, 0, 0, false, { "an hour of work" })
  local _, _, kept = checkpoint.undo()
  check(
    "undo: later work in a file of a refused rename is kept",
    text_of(p.abuf) == "an hour of work|foo = 1 -- foo" and #kept == 1,
    { text_of(p.abuf), kept }
  )
  local same, now = untouched(q)
  check("undo: the rename beside it is taken back", same, now)
end

-- no snapshot: the file is loaded and gone from the disk
do
  local p = project()
  vim.fn.bufload(vim.fn.bufadd(p.b))
  os.remove(p.b)
  replace({ symbol(p) }, "foox", { checkpoint = true }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check("a file without a snapshot is named", told("no snapshot", "b.txt"), said)
end

-- unsaved text the encoding of the file does not have
do
  local p = project()
  put(p.c, "\228 foo\n")
  api.nvim_buf_call(p.cbuf, function()
    vim.cmd("silent edit! ++enc=latin1")
  end)
  api.nvim_buf_set_lines(p.cbuf, 0, 0, false, { "5 € 😀" })
  local function rename()
    replace({ match(p.a, 1, 0, "foo = 1 -- foo") }, "foox", { checkpoint = true }, function()
      return { changes = rename_of(p, "foox") }
    end)
  end
  rename()
  checkpoint.undo()
  check("undo: text the file cannot hold", text_of(p.cbuf) == "5 € 😀|ä foo", text_of(p.cbuf))
  rename()
  api.nvim_buf_set_lines(p.cbuf, 0, 1, false, { "5 € 🎉" })
  local _, _, kept = checkpoint.undo()
  check(
    "undo: a later change the file cannot hold is seen",
    text_of(p.cbuf) == "5 € 🎉|ä foox" and #kept == 1,
    { text_of(p.cbuf), kept }
  )
end

-- the hook gets bytes, whatever the server counts in
for encoding, column in pairs({ ["utf-8"] = 7, ["utf-16"] = 4, ["utf-32"] = 3 }) do
  local p = project()
  put(p.b, "ä😀 foo\n")
  local client = {
    offset_encoding = encoding,
    supports_method = function()
      return true
    end,
    request = function(_, _, _, handler)
      handler(nil, { changes = { [lsp_uri.from_fname(p.b)] = { at(0, column, "foox") } } })
      return true
    end,
  }
  local seen
  replace({ match(p.b, 1, 7, "ä😀 foo") }, "foox", {
    hooks = {
      before_apply = function(ctx)
        seen = ctx.matches[1]
      end,
    },
  }, function() end, p.abuf, client)
  check(
    encoding .. ": before_apply gets bytes",
    seen and seen.col0 == 7 and seen.old == "foo" and disk(p.b) == "ä😀 foox\n",
    { seen, disk(p.b) }
  )
end

-- an answer that is no edit is a failed request: replaced as text
do
  local p = project()
  replace({ symbol(p) }, "foox", {}, function()
    return { changes = { [lsp_uri.from_fname(p.a)] = { { newText = "foox" } } } }
  end)
  check("an unreadable answer: replaced as text", disk(p.a) == "foox = 1 -- foo\n", disk(p.a))
end

-- write_changes = false: nothing is written, and the files are named
do
  local p = project()
  replace({ symbol(p) }, "foox", { write_changes = false }, function()
    return { changes = rename_of(p, "foox") }
  end)
  check(
    "write_changes = false: nothing is written",
    disk(p.a) == "foo = 1 -- foo\n" and disk(p.b) == "use foo\n",
    { disk(p.a), disk(p.b) }
  )
  check(
    "write_changes = false: the files are named",
    told("not saved", "a.txt", "b.txt", "c.txt"),
    said
  )
end

vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
