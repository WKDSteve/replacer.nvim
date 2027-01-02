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
-- Windows refuses a rename (EPERM) for the moment in which a virus scanner has a file open that was just written
if vim.fn.has("win32") == 1 then
  local uv = vim.uv or vim.loop
  local fs_rename = uv.fs_rename
  ---@diagnostic disable-next-line: duplicate-set-field
  uv.fs_rename = function(...)
    local done, err, code
    for _ = 1, 20 do
      done, err, code = fs_rename(...)
      if done or code ~= "EPERM" then
        break
      end
      uv.sleep(25)
    end
    return done, err, code
  end
end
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
---Another program writes the file. Its time is set: written at once after it was loaded, a file often keeps the time it
---had, and Neovim sees no change.
local function write_elsewhere(path, text)
  write(path, text)
  local later = os.time() + 10
  assert(vim.uv.fs_utime(path, later, later))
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
---@param opts? { new?: string, hooks?: table, meanwhile?: fun(), both?: boolean, more?: table[], keep?: boolean }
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
    write_changes = not opts.keep,
    hooks = opts.hooks,
  })
  local new = opts.new or "bar"
  local items = { { id = 0, path = p.a, lnum = 1, col0 = 0, old = "foo", line = "foo = 1" } }
  if opts.both then
    items[2] = { id = 1, path = p.b, lnum = 1, col0 = 4, old = "foo", line = "use foo" }
  end
  vim.list_extend(items, opts.more or {})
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

-- a file is renamed without touching what nobody asked to change
---@param options? table
local function move(from, to, options)
  return {
    kind = "rename",
    oldUri = lsp_uri.from_fname(from),
    newUri = lsp_uri.from_fname(to),
    options = options,
  }
end
---The text of the loaded buffer with this name, nil when there is none.
local function buffer_text(path)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(bufnr):gsub("\\", "/")
    if vim.api.nvim_buf_is_loaded(bufnr) and vim.fs.basename(name) == vim.fs.basename(path) then
      if vim.fs.basename(vim.fs.dirname(name)) == vim.fs.basename(vim.fs.dirname(path)) then
        return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "|"), bufnr
      end
    end
  end
end

do
  local p = project()
  vim.env.ZZUSER, vim.env.zzuser = "other", "other"
  write(p.other, "precious\n")
  local new = vim.fs.dirname(p.b) .. "/$zzuser.txt"
  rename(p, answer(p, move(p.b, new)))
  check(
    "a new name with a $: no variable in it, the file it would name is left alone",
    read(new) == "use bar\n" and read(p.other) == "precious\n",
    { read(new), read(p.other) }
  )
end
do
  local p = project()
  local new = vim.fs.dirname(p.b) .. "/we ird [x] 100% #1.txt"
  rename(p, answer(p, move(p.b, new)))
  check("a new name with odd characters", read(new) == "use bar\n" and read(p.b) == nil, read(new))
end
do
  local p = project()
  local folder = vim.fs.dirname(p.a)
  write(p.other, "precious\n")
  add_line(p.other, "typing")
  rename(p, answer(p, move(folder, folder .. "-new")))
  local text, bufnr = buffer_text(folder .. "-new/other.txt")
  check(
    "a renamed folder: unsaved changes of the user in it stay unsaved",
    read(folder .. "-new/other.txt") == "precious\n"
      and text == "typing|precious"
      and vim.bo[bufnr].modified,
    { read(folder .. "-new/other.txt"), text }
  )
end
do
  local p = project()
  rename(p, answer(p, move(p.b, p.other)), { keep = true })
  check(
    "a renamed file without write_changes: not written",
    read(p.other) == "use foo\n" and read(p.b) == nil and buffer_text(p.other) == "use bar",
    { read(p.other), read(p.b), buffer_text(p.other) }
  )
  check("a renamed file without write_changes: said", heard("not written", "other.txt"), said)
end
do
  local p = project()
  local applied, formatted = {}, false
  local id = vim.api.nvim_create_autocmd("BufWritePre", {
    callback = function()
      formatted = true
    end,
  })
  write(p.b, "use foo\r\nx")
  rename(p, answer(p, move(p.b, p.other)), {
    hooks = {
      after_apply = function(ctx)
        applied[#applied + 1] = vim.fs.basename(ctx.path)
      end,
    },
  })
  vim.api.nvim_del_autocmd(id)
  check("a renamed file is written as any other: no autocommand of the user", not formatted)
  check(
    "a renamed file is written as any other: no newline added",
    read(p.other) == "use bar\r\nx",
    read(p.other)
  )
  check(
    "a renamed file is written as any other: the hook hears its new name",
    vim.deep_equal(applied, { "a.txt", "other.txt" }),
    applied
  )
end
do
  local p = project()
  add_line(p.other, "my new text")
  rename(p, answer(p, move(p.b, p.other)))
  check(
    "the new name is an open buffer without a file: not renamed, and said",
    read(p.b) == "use bar\n"
      and read(p.other) == nil
      and (buffer_text(p.other) or ""):find("my new text", 1, true) ~= nil
      and heard("other.txt", "not renamed"),
    { read(p.b), read(p.other), said }
  )
end
do
  local p = project()
  local folder = vim.fs.dirname(p.a)
  rename(p, answer(p, move(p.b, p.other), move(folder, folder .. "-new")))
  check(
    "a file is renamed, then its folder",
    read(folder .. "-new/other.txt") == "use bar\n" and read(folder .. "-new/a.txt") == "bar = 1\n",
    { read(folder .. "-new/other.txt"), said }
  )
end
do
  local p = project()
  local folder = vim.fs.dirname(p.a)
  rename(
    p,
    answer(p, move(folder, folder .. "-new"), move(folder .. "-new/b.txt", folder .. "-new/c.txt"))
  )
  check(
    "a folder is renamed, then a file in it",
    read(folder .. "-new/c.txt") == "use bar\n" and read(folder .. "-new/b.txt") == nil,
    { read(folder .. "-new/c.txt"), said }
  )
end
do
  local p = project()
  local between = vim.fs.dirname(p.a) .. "/t"
  rename(p, answer(p, move(p.a, between), move(p.b, p.a), move(between, p.b)))
  check(
    "two files swap their names, each with its edits",
    read(p.a) == "use bar\n" and read(p.b) == "bar = 1\n",
    { read(p.a), read(p.b), said }
  )
end
do
  local p = project()
  write(p.a, "foo = 1\n-- foo\n")
  rename(p, answer(p, move(p.a, p.other)), {
    more = { { id = 1, path = p.a, lnum = 2, col0 = 3, old = "foo", line = "-- foo" } },
  })
  check(
    "a match the server left in a renamed file is replaced there",
    read(p.other) == "bar = 1\n-- bar\n" and read(p.a) == nil,
    { read(p.other), read(p.a), said }
  )
end
do -- a file beside the renamed ones, open in a window, is left as it is but for its name
  local p = project()
  local folder = vim.fs.dirname(p.a)
  local lines = {}
  for i = 1, 30 do
    lines[i] = "line " .. i
  end
  write(p.other, table.concat(lines, "\n") .. "\n")
  vim.cmd.edit(vim.fn.fnameescape(p.other))
  local bufnr = vim.api.nvim_get_current_buf()
  vim.cmd("setlocal foldmethod=manual readonly")
  vim.cmd("10,20fold")
  local undo, events, taken = vim.fn.undotree().seq_cur, {}, 0
  local seen = { "BufUnload", "BufReadPre", "BufReadPost", "BufWritePre", "BufWritePost" }
  local id = vim.api.nvim_create_autocmd(seen, {
    callback = function(event)
      if event.buf == bufnr then
        events[#events + 1] = event.event
      end
    end,
  })
  rename(p, answer(p, move(folder, folder .. "-new")))
  vim.api.nvim_del_autocmd(id)
  local name = vim.api.nvim_buf_get_name(bufnr):gsub("\\", "/")
  check("an open neighbour gets the new name", vim.endswith(name, "-new/other.txt"), name)
  check(
    "an open neighbour is not read or written: folds, undo and options stay",
    vim.fn.foldclosed(12) == 10
      and vim.fn.undotree().seq_cur == undo
      and vim.bo[bufnr].readonly
      and #events == 0,
    { vim.fn.foldclosed(12), vim.fn.undotree().seq_cur, vim.bo[bufnr].readonly, events }
  )
  vim.cmd("setlocal noreadonly")
  vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "typed" })
  local ok, err = pcall(vim.cmd, "silent write")
  check(
    "an open neighbour can be written by `:write`",
    ok and read(folder .. "-new/other.txt"):sub(1, 6) == "typed\n",
    err
  )

  -- who writes a file by an autocommand is not asked to
  local q = project()
  add_line(q.other, "typing")
  id = vim.api.nvim_create_autocmd("BufWriteCmd", {
    pattern = "other.txt",
    callback = function()
      taken = taken + 1
    end,
  })
  rename(q, answer(q, move(vim.fs.dirname(q.a), vim.fs.dirname(q.a) .. "-new")))
  vim.api.nvim_del_autocmd(id)
  check("an open neighbour somebody else writes: they are not called", taken == 0, taken)

  -- a pattern as Neovim reads it: in any case where files have none
  local r = project()
  local root, ignorecase = vim.fs.dirname(r.a), vim.o.fileignorecase
  add_line(r.other, "typing")
  vim.o.fileignorecase = true
  taken = 0
  id = vim.api.nvim_create_autocmd("BufWriteCmd", {
    pattern = "OTHER.TXT",
    callback = function()
      taken = taken + 1
    end,
  })
  rename(r, answer(r, move(root, root .. "-new")))
  vim.api.nvim_del_autocmd(id)
  vim.o.fileignorecase = ignorecase
  check(
    "an open neighbour somebody else writes, in another case: they are not called",
    taken == 0,
    taken
  )
  vim.cmd("enew!")
end
do -- what another program had written before the rename is not forgotten
  for _, typed in ipairs({ true, false }) do
    local p = project()
    local folder = vim.fs.dirname(p.a)
    write(p.other, "precious\n")
    local bufnr = load(p.other)
    vim.bo[bufnr].autoread = false
    if typed then
      add_line(p.other, "typing")
    end
    write_elsewhere(p.other, "written by another program\n")
    rename(p, answer(p, move(folder, folder .. "-new")))
    local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
      vim.cmd("silent write")
    end)
    check(
      (typed and "a changed" or "an unchanged")
        .. " neighbour with a file changed before: `:write` refuses, and it is said",
      not ok
        and tostring(err):find("E13", 1, true) ~= nil
        and read(folder .. "-new/other.txt") == "written by another program\n"
        and heard("other.txt", "another program"),
      { ok, err, read(folder .. "-new/other.txt"), said }
    )
  end
end
do -- nor by a second rename, in the same answer or in a later one: Neovim itself does not tell the change any longer
  for _, typed in ipairs({ true, false }) do
    for _, later in ipairs({ false, true }) do
      local p = project()
      local folder = vim.fs.dirname(p.a)
      write(p.other, "precious\n")
      local bufnr = load(p.other)
      vim.bo[bufnr].autoread = false
      if typed then
        add_line(p.other, "typing")
      end
      write_elsewhere(p.other, "written by another program\n")
      local second = move(folder .. "-2", folder .. "-3")
      if later then
        rename(p, answer(p, move(folder, folder .. "-2")))
        local q = { a = folder .. "-2/a.txt", b = folder .. "-2/b.txt" }
        for path, text in pairs({ [q.a] = "foo = 1", [q.b] = "use foo" }) do
          vim.api.nvim_buf_set_lines(load(path), 0, -1, false, { text })
          vim.api.nvim_buf_call(load(path), function()
            vim.cmd("silent write")
          end)
        end
        rename(q, answer(q, second))
      else
        rename(p, answer(p, move(folder, folder .. "-2"), second))
      end
      local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
        vim.cmd("silent write")
      end)
      check(
        ("%s neighbour with a file changed before, renamed twice %s: `:write` refuses, and it is said"):format(
          typed and "a changed" or "an unchanged",
          later and "one after another" or "in one answer"
        ),
        not ok
          and tostring(err):find("E13", 1, true) ~= nil
          and read(folder .. "-3/other.txt") == "written by another program\n"
          and heard("-3/other.txt", "refuse"),
        { ok, err, read(folder .. "-3/other.txt"), said }
      )
    end
  end
  -- a file nobody has written yet has nothing that could be lost
  local p = project()
  local folder = vim.fs.dirname(p.a)
  add_line(p.other, "a new file")
  rename(p, answer(p, move(folder, folder .. "-new")))
  check(
    "a neighbour without a file: nothing is said of `:write`",
    not heard("other.txt", "refuse"),
    said
  )
end
do -- Neovim tells such a change once, to whoever asks first, or not at all: nothing may rest on that
  for _, how in ipairs({ "the user has heard of it", "a rename failed", "'eventignorewin'" }) do
    for _, typed in ipairs({ true, false }) do
      local p = project()
      local folder = vim.fs.dirname(p.a)
      write(p.other, "precious\n")
      vim.cmd("silent edit " .. vim.fn.fnameescape(p.other))
      local bufnr, window = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
      vim.bo[bufnr].autoread = false
      if typed then
        add_line(p.other, "typing")
      end
      write_elsewhere(p.other, "written by another program\n")
      local request = answer(p, move(folder, folder .. "-new"))
      local real = (vim.uv or vim.loop).fs_rename
      if how == "the user has heard of it" then
        vim.api.nvim_create_autocmd("FileChangedShell", {
          buffer = bufnr,
          once = true,
          callback = function()
            vim.v.fcs_choice = ""
          end,
        })
        vim.cmd("silent! checktime " .. bufnr)
      elseif how == "a rename failed" then
        ---@diagnostic disable-next-line: duplicate-set-field
        (vim.uv or vim.loop).fs_rename = function()
          return nil, "EPERM: not now"
        end
        pcall(rename, p, request);
        (vim.uv or vim.loop).fs_rename = real
        -- what it has to find again
        for path, text in pairs({ [p.a] = "foo = 1", [p.b] = "use foo" }) do
          vim.api.nvim_buf_set_lines(load(path), 0, -1, false, { text })
          vim.api.nvim_buf_call(load(path), function()
            vim.cmd("silent write!")
          end)
        end
        said = {}
        request = answer(p, move(folder, folder .. "-new"))
      elseif vim.fn.exists("+eventignorewin") == 1 then
        vim.wo[window].eventignorewin = "FileChangedShell"
      end
      rename(p, request)
      if vim.fn.exists("+eventignorewin") == 1 then
        vim.wo[window].eventignorewin = ""
      end
      local named = vim.api.nvim_buf_get_name(bufnr):find("-new", 1, true) ~= nil
      -- under the old name Neovim would ask, and wait
      local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
        assert(named, "not renamed")
        vim.cmd("silent write")
      end)
      check(
        ("%s neighbour with a file changed before, %s: `:write` refuses, and it is said"):format(
          typed and "a changed" or "an unchanged",
          how
        ),
        named
          and not ok
          and tostring(err):find("E13", 1, true) ~= nil
          and read(folder .. "-new/other.txt") == "written by another program\n"
          and heard("-new/other.txt", "refuse"),
        { named, ok, err, read(folder .. "-new/other.txt"), said }
      )
    end
  end
end
do -- a plugin reads and writes the files of the old name: the file does not hold the text of the buffer
  local p = project()
  local folder = vim.fs.dirname(p.a)
  write(folder .. "/x.enc", "decoded\n") -- the same by chance: also then it is the plugin's
  local ids = {
    vim.api.nvim_create_autocmd("BufReadCmd", {
      pattern = "*.enc",
      callback = function(args)
        vim.api.nvim_buf_set_lines(args.buf, 0, -1, false, { "decoded" })
        vim.bo[args.buf].fileformat = "unix"
        vim.bo[args.buf].modified = false
      end,
    }),
    vim.api.nvim_create_autocmd("BufWriteCmd", { pattern = "*.enc", callback = function() end }),
  }
  vim.cmd("silent edit " .. vim.fn.fnameescape(folder .. "/x.enc"))
  local bufnr = vim.api.nvim_get_current_buf()
  rename(p, answer(p, move(folder .. "/x.enc", folder .. "/x.bak")))
  for _, id in ipairs(ids) do
    vim.api.nvim_del_autocmd(id)
  end
  local named = vim.api.nvim_buf_get_name(bufnr):find("x.bak", 1, true) ~= nil
  local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
    vim.cmd("silent write")
  end)
  check(
    "a file that a plugin writes, renamed out of its names: `:write` refuses",
    named and not ok and tostring(err):find("E13", 1, true) ~= nil,
    { named, ok, err, said }
  )
end
do -- a text the buffer knows is not a change: written by the user, then typed
  local p = project()
  local folder = vim.fs.dirname(p.a)
  write(p.other, "precious\n")
  local bufnr = add_line(p.other, "typing") or vim.fn.bufnr(p.other)
  vim.api.nvim_buf_call(bufnr, function()
    vim.cmd("silent write")
    vim.cmd("let &l:undolevels = &l:undolevels") -- what follows is another change, as it is when typed
  end)
  add_line(p.other, "more")
  rename(p, answer(p, move(folder, folder .. "-new")))
  local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
    vim.cmd("silent write")
  end)
  check(
    "a neighbour that was written and changed again: `:write` works",
    ok and read(folder .. "-new/other.txt"):find("more", 1, true) ~= nil,
    { ok, err, said }
  )
end
do -- where no autocommand runs, the unsaved text beside the renamed files is not written either
  for _, how in ipairs({ "eventignore", "in an autocommand" }) do
    local p = project()
    local folder = vim.fs.dirname(p.a)
    write(p.other, "precious\n")
    add_line(p.other, "typing")
    local function run()
      rename(p, answer(p, move(folder, folder .. "-new")))
    end
    if how == "eventignore" then
      vim.o.eventignore = "all"
      run()
      check("eventignore is as it was", vim.o.eventignore == "all", vim.o.eventignore)
      vim.o.eventignore = ""
    else
      vim.api.nvim_create_autocmd("User", { pattern = "ReplacerSpec", once = true, callback = run })
      vim.cmd("doautocmd User ReplacerSpec")
    end
    local text, bufnr = buffer_text(folder .. "-new/other.txt")
    check(
      how .. ": unsaved changes in a renamed folder stay unsaved",
      read(folder .. "-new/other.txt") == "precious\n"
        and text == "typing|precious"
        and vim.bo[bufnr].modified
        and vim.bo[bufnr].buftype == "",
      { read(folder .. "-new/other.txt"), text, said }
    )
  end
end
do -- what another program writes in the meantime is noticed: no write by force, and the time of the file is known
  local p = project()
  local commands, reason = {}, nil
  local cmd = vim.cmd
  rename(p, answer(p, move(p.b, p.other)), {
    hooks = {
      before_write = function(ctx)
        if vim.fs.basename(ctx.path) == "other.txt" then
          vim.cmd = setmetatable({}, {
            __index = cmd,
            __call = function(_, command)
              commands[#commands + 1] = command
              return cmd(command)
            end,
          })
        end
      end,
      after_write = function()
        vim.cmd = cmd
      end,
    },
  })
  vim.cmd = cmd
  check(
    "a renamed file is not written by force",
    #commands == 1 and not commands[1]:find("!", 1, true),
    commands
  )

  local q = project()
  rename(q, answer(q, move(q.b, q.other)), { keep = true })
  local _, bufnr = buffer_text(q.other)
  write_elsewhere(q.other, "written by another program\n")
  local id = vim.api.nvim_create_autocmd("FileChangedShell", {
    buffer = bufnr,
    callback = function()
      reason = vim.v.fcs_reason
    end,
  })
  vim.cmd("silent! checktime " .. bufnr)
  vim.api.nvim_del_autocmd(id)
  check("a renamed file: a change by another program is noticed", reason == "conflict", reason)
end
do -- a link in the name of a buffer: the rest of its path is that of the file
  local p = project()
  local folder = vim.fs.dirname(p.a)
  vim.fn.mkdir(folder .. "/realdir")
  write(folder .. "/realdir/x.txt", "text\n")
  local linked = (vim.uv or vim.loop).fs_symlink(
    folder .. "/realdir",
    folder .. "/ln",
    { junction = true }
  )
  local bufnr = load(folder .. "/ln/x.txt")
  rename(p, answer(p, move(folder, folder .. "-new")))
  local name = vim.api.nvim_buf_get_name(bufnr):gsub("\\", "/")
  check(
    "a renamed folder with a link in it: the buffer behind it keeps file and text",
    linked
      and vim.endswith(name, "-new/realdir/x.txt")
      and vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1] == "text",
    { linked, name }
  )
end
do -- an autocommand of somebody that raises after the new name was given
  local p = project()
  local id = vim.api.nvim_create_autocmd("BufFilePost", {
    callback = function()
      error("no")
    end,
  })
  rename(p, answer(p, move(p.b, p.other)))
  vim.api.nvim_del_autocmd(id)
  check(
    "an error in BufFilePost: the renamed file is written",
    read(p.other) == "use bar\n",
    read(p.other)
  )
end
do
  local p = project()
  local folder = vim.fs.dirname(p.a)
  write(folder .. "-new", "a file\n")
  rename(p, answer(p, move(folder, folder .. "-new", { overwrite = true })))
  check(
    "a folder does not take the place of a file",
    read(folder .. "-new") == "a file\n" and heard("not of the same kind"),
    said
  )
end
do -- a file that is not looked at again, as on a share: the spelling has to do
  local p = project()
  local file_key = require("replacer.util.file_key")
  local of = file_key.of
  file_key.of = function() end
  rename(p, answer(p, move(p.b, p.other)))
  file_key.of = of
  check(
    "a renamed file on a share: the old one stays away",
    read(p.other) == "use bar\n" and read(p.b) == nil,
    { read(p.other), read(p.b) }
  )
end
do -- the client of Neovim: the server hears that the file has another name
  local p = project()
  local told = {}
  local _, bufnr = nil, load(p.b)
  local id = vim.lsp.start({
    name = "names",
    root_dir = vim.fs.dirname(p.b),
    cmd = function()
      return {
        request = function(method, _, callback)
          vim.schedule(function()
            callback(
              nil,
              method == "initialize" and { capabilities = { textDocumentSync = 1 } } or {}
            )
          end)
          return true, 1
        end,
        notify = function(method, params)
          if method == "textDocument/didOpen" or method == "textDocument/didClose" then
            told[#told + 1] = method:match("did%u%l+")
              .. " "
              .. vim.fs.basename(params.textDocument.uri)
          end
          return true
        end,
        is_closing = function()
          return false
        end,
        terminate = function() end,
      }
    end,
  }, { bufnr = bufnr })
  vim.wait(2000, function()
    return #told > 0
  end, 10)
  local get_clients = vim.lsp.get_clients
  local client = vim.lsp.get_client_by_id(id)
  client.request = function(_, _, _, handler)
    handler(nil, answer(p, move(p.b, p.other)))
    return true
  end
  client.supports_method = function(_, method)
    -- for anything else Neovim would ask it on its own
    return vim.list_contains(
      { "textDocument/rename", "textDocument/didOpen", "textDocument/didClose" },
      method
    )
  end
  vim.lsp.get_clients = function()
    return { client }
  end
  local cfg = config.resolve({
    lsp = true,
    confirm_all = false,
    confirm_wide_scope = false,
    write_changes = true,
  })
  local items = { { id = 0, path = p.a, lnum = 1, col0 = 0, old = "foo", line = "foo = 1" } }
  local ended = false
  dispatch.dispatch({ old = "foo", new = "bar", all = true }, cfg, false, items, function()
    ended = true
  end)
  vim.wait(3000, function()
    return ended
  end, 10)
  vim.lsp.get_clients = get_clients
  check(
    "the server hears of the new name",
    vim.list_contains(told, "didClose b.txt") and told[#told] == "didOpen other.txt",
    told
  )
  check(
    "the server hears of the new name: the text is written",
    read(p.other) == "use bar\n",
    read(p.other)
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
