-- Headless test: what `--lsp` changes goes the way of every replace. The files of the server's rename are asked about,
-- pass safe_mode and the hooks, are written, and come back with :ReplaceUndo; a rename that cannot do that is refused
-- before anything is changed.
-- Run:  nvim -l TESTS/lsp_rename_safe_spec.lua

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
vim.o.fixendofline = true
local lsp_uri = require("lib.nvim.uri")
local config, dispatch = require("replacer.config"), require("replacer.dispatch")
local checkpoint, hooks = require("replacer.checkpoint"), require("replacer.hooks")

-- never the checkpoints and the history of whoever runs this
local tmp = vim.fs.normalize(vim.fn.tempname())
vim.fn.mkdir(tmp .. "/data", "p")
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
---The messages that contain `text`.
local function heard(text)
  return table.concat(
    vim.tbl_filter(function(msg)
      return msg:find(text, 1, true) ~= nil
    end, said),
    "\n"
  )
end

-- the questions, answered by `reply`
local questions, reply = {}, nil
require("ui.kit.confirm").open = function(opts)
  questions[#questions + 1] = opts.question
  opts.on_answer(reply(opts.question))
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

local number = 0
---A folder of its own with a.txt ("foo = 1"), b.txt ("use foo") and c.txt ("foo, foo"), nothing loaded.
---@return table<string, string> paths
local function project()
  number = number + 1
  local dir_ = ("%s/p%d"):format(tmp, number)
  vim.fn.mkdir(dir_, "p")
  local p = { dir = dir_ }
  for name, text in pairs({ a = "foo = 1\n", b = "use foo\n", c = "foo, foo\n" }) do
    p[name] = ("%s/%s.txt"):format(dir_, name)
    write(p[name], text)
  end
  return p
end

---@return integer bufnr
local function load(path)
  local bufnr = vim.fn.bufadd(path)
  vim.fn.bufload(bufnr)
  return bufnr
end
local function text_of(path)
  local bufnr = vim.fn.bufnr(vim.fn.fnameescape(path))
  if bufnr < 1 or not api.nvim_buf_is_loaded(bufnr) then
    return "not loaded"
  end
  return table.concat(api.nvim_buf_get_lines(bufnr, 0, -1, false), "|")
    .. (vim.bo[bufnr].modified and " [+]" or "")
end

local function at(line, char, new)
  return {
    range = {
      start = { line = line, character = char },
      ["end"] = { line = line, character = char + 3 },
    },
    newText = new or "bar",
  }
end
---The rename of foo in the three files of `p`.
local function rename_of(p)
  return {
    changes = {
      [lsp_uri.from_fname(p.a)] = { at(0, 0) },
      [lsp_uri.from_fname(p.b)] = { at(0, 4) },
      [lsp_uri.from_fname(p.c)] = { at(0, 0), at(0, 5) },
    },
  }
end
---The same with versions and `more` behind it.
local function versioned(p, version, more)
  local changes = {}
  for _, name in ipairs({ "a", "b", "c" }) do
    local uri = lsp_uri.from_fname(p[name])
    changes[#changes + 1] = {
      textDocument = { uri = uri, version = version },
      edits = rename_of(p).changes[uri],
    }
  end
  return { documentChanges = vim.list_extend(changes, more or {}) }
end

local function match(path, col0, line, lnum)
  return { id = number, path = path, lnum = lnum or 1, col0 = col0, old = "foo", line = line }
end

---`:Replace! foo bar` with --lsp on `items` and a server that gives `answer` (nil: an error, a function: called).
---@param opts? { cfg?: table, reply?: fun(q: string): any, silent?: boolean }
---@return { files: integer, spots: integer, reason: string }
local function replace(items, answer, opts)
  opts = opts or {}
  reply = opts.reply or function()
    return true
  end
  said, questions = {}, {}
  local client = {
    offset_encoding = "utf-16",
    supports_method = function()
      return true
    end,
    request = function(_, _, _, handler)
      if opts.silent then
        return true
      end
      local result = answer
      if type(answer) == "function" then
        result = answer()
      end
      handler(result == nil and { message = "no" } or nil, result)
      return true
    end,
  }
  local get_clients = vim.lsp.get_clients
  vim.lsp.get_clients = function()
    return { client }
  end
  local cfg = config.resolve(vim.tbl_deep_extend("force", {
    lsp = true,
    confirm_all = true,
    confirm_wide_scope = false,
    checkpoint = true,
    write_changes = true,
  }, opts.cfg or {}))
  local ended
  dispatch.dispatch(
    { old = "foo", new = "bar", all = true },
    cfg,
    true,
    items,
    function(reason, files, spots)
      ended = { reason = reason, files = files, spots = spots }
    end
  )
  vim.wait(5000, function()
    return ended ~= nil
  end, 10)
  vim.lsp.get_clients = get_clients
  return ended or {}
end

local RENAMED = { a = "bar = 1\n", b = "use bar\n", c = "bar, bar\n" }
local BEFORE = { a = "foo = 1\n", b = "use foo\n", c = "foo, foo\n" }
---What is on disk, only what differs from `want`.
local function disk(p, want)
  local wrong = {}
  for name, text in pairs(want) do
    if read(p[name]) ~= text then
      wrong[name] = read(p[name]) or "gone"
    end
  end
  return next(wrong) == nil, wrong
end
local function buffers(p)
  return { a = text_of(p.a), b = text_of(p.b), c = text_of(p.c) }
end

-- a rename over three files, two of them not loaded and without a match
do
  local p = project()
  load(p.a)
  local ended = replace({ match(p.a, 0, "foo = 1") }, rename_of(p))
  local ok, wrong = disk(p, RENAMED)
  check("three files: every one is written", ok, wrong)
  check(
    "three files: nothing is left unsaved",
    not vim.inspect(buffers(p)):find("[+]", 1, true),
    buffers(p)
  )
  check("three files: the result counts them", ended.files == 3 and ended.spots == 4, ended)
  check(
    "three files: a question names the two that were not chosen",
    #questions == 2
      and questions[2]:find("2 file(s)", 1, true)
      and questions[2]:find("b.txt", 1, true)
      and questions[2]:find("c.txt", 1, true),
    questions
  )
  check("three files: one checkpoint", #checkpoint.list() == 1, checkpoint.list())
  local restored, _, kept = checkpoint.undo()
  ok, wrong = disk(p, BEFORE)
  check("three files: :ReplaceUndo brings all back", ok and restored == 3, { wrong, restored })
  check("three files: nothing kept", kept and #kept == 0, kept)
end

-- undo leaves a file alone that was changed after the rename, one the server alone has changed, too
do
  local p = project()
  replace({ match(p.a, 0, "foo = 1") }, rename_of(p))
  write(p.b, "later work\n")
  local restored, _, kept = checkpoint.undo()
  check(
    "undo: later work in a file only the server changed is kept",
    read(p.b) == "later work\n" and restored == 2 and kept and #kept == 1,
    { read(p.b), restored, kept }
  )
end

-- "no" to the second question
do
  local p = project()
  local count = #checkpoint.list()
  local ended = replace({ match(p.a, 0, "foo = 1") }, rename_of(p), {
    reply = function(q)
      return not q:find("server", 1, true)
    end,
  })
  local ok, wrong = disk(p, BEFORE)
  check("no: nothing is written", ok and #questions == 2, { wrong, questions })
  check("no: no buffer is changed", text_of(p.a) == "foo = 1", buffers(p))
  check("no: the run ends as cancelled", ended.reason == "cancelled", ended)
  check("no: no checkpoint is left", #checkpoint.list() == count, checkpoint.list())
end

-- the file was changed while the question was open
do
  local p = project()
  local line = "foo = 1"
  replace({ match(p.a, 0, line) }, rename_of(p), {
    reply = function(q)
      if q:find("server", 1, true) then
        api.nvim_buf_set_lines(load(p.c), 0, 0, false, { "typed meanwhile" })
      end
      return true
    end,
  })
  local ok, wrong = disk(p, BEFORE)
  check("changed at the question: nothing is applied", ok and #questions == 2, { wrong, questions })
  check(
    "changed at the question: what was typed is there",
    text_of(p.c) == "typed meanwhile|foo, foo [+]",
    buffers(p)
  )
  check("changed at the question: it is said", heard("c.txt was changed since") ~= "", said)
end

-- hooks and safe_mode
do
  local p = project()
  local asked, wrote = {}, {}
  hooks.on("before_apply", function(ctx)
    local name = vim.fs.basename(ctx.path)
    asked[name] = (asked[name] or 0) + #ctx.matches
    return name ~= "b.txt"
  end)
  hooks.on("after_write", function(ctx)
    wrote[#wrote + 1] = vim.fs.basename(ctx.path)
  end)
  local ended = replace({ match(p.a, 0, "foo = 1") }, rename_of(p))
  hooks.clear()
  check(
    "before_apply: asked for every file, with its spots",
    vim.deep_equal(asked, { ["a.txt"] = 1, ["b.txt"] = 1, ["c.txt"] = 2 }),
    asked
  )
  local ok, wrong = disk(p, { a = RENAMED.a, b = BEFORE.b, c = RENAMED.c })
  check("before_apply: the vetoed file is left alone", ok and text_of(p.b) == "use foo", wrong)
  check("before_apply: the write hooks hear of the files", #wrote == 2, wrote)
  check("before_apply: the result counts the rest", ended.files == 2 and ended.spots == 3, ended)
  check("before_apply: the gap is named", heard("incomplete"):find("b.txt", 1, true), said)
  write(p.b, "later work\n")
  checkpoint.undo()
  check(
    "before_apply: :ReplaceUndo leaves later work in the vetoed file alone",
    read(p.b) == "later work\n" and read(p.a) == BEFORE.a,
    { read(p.a), read(p.b) }
  )
end
do
  local p = project()
  write(p.c, "foo, foo" .. (" "):rep(100) .. "\n")
  replace(
    { match(p.a, 0, "foo = 1") },
    rename_of(p),
    { cfg = { safe_mode = true, max_file_size = 50 } }
  )
  check(
    "safe_mode: a file that is too large is skipped and named",
    read(p.c):sub(1, 8) == "foo, foo"
      and text_of(p.c):sub(1, 8) == "foo, foo"
      and heard("safe_mode"):find("c.txt", 1, true),
    { read(p.c), said }
  )
  check("safe_mode: the others are renamed", (disk(p, { a = RENAMED.a, b = RENAMED.b })), said)
end

-- a read-only file
do
  local p = project()
  uv.fs_chmod(p.b, 292) -- 0444
  if vim.fn.filewritable(p.b) == 1 then
    print("n/a   a read-only file: this user may write it all the same")
  else
    local ended = replace({ match(p.a, 0, "foo = 1") }, rename_of(p))
    local ok, wrong = disk(p, { a = RENAMED.a, b = BEFORE.b, c = RENAMED.c })
    check("read-only: the file on disk stays, the others are written", ok, wrong)
    check(
      "read-only: it is named as not saved",
      heard("not saved"):find("b.txt", 1, true) and ended.files == 2,
      { said, ended }
    )
  end
  uv.fs_chmod(p.b, 420) -- 0644
end

-- the user's own unsaved changes
do
  local p = project()
  api.nvim_buf_set_lines(load(p.a), 1, 1, false, { "mine a" })
  api.nvim_buf_set_lines(load(p.b), 1, 1, false, { "mine b" })
  replace({ match(p.a, 0, "foo = 1") }, rename_of(p))
  check(
    "unsaved changes: the question names the file",
    questions[2] and questions[2]:find("unsaved changes: [^)]*b%.txt"),
    questions
  )
  check(
    "unsaved changes: written with the rename, as every replace does",
    read(p.a) == "bar = 1\nmine a\n" and read(p.b) == "use bar\nmine b\n",
    { read(p.a), read(p.b) }
  )
  check(
    "unsaved changes: and that is said",
    heard("your own unsaved"):find("a.txt", 1, true)
      and heard("your own unsaved"):find("b.txt", 1, true),
    said
  )
  checkpoint.undo()
  check(
    "unsaved changes: :ReplaceUndo loses none of them",
    read(p.a) == "foo = 1\nmine a\n" and read(p.b) == "use foo\nmine b\n",
    { read(p.a), read(p.b) }
  )
end
do
  local p = project()
  api.nvim_buf_set_lines(load(p.b), 1, 1, false, { "mine b" })
  local ended = replace(
    { match(p.a, 0, "foo = 1") },
    rename_of(p),
    { cfg = { confirm_all = false } }
  )
  local ok, wrong = disk(p, BEFORE)
  check(
    "unsaved changes, no questions: they are not written, nothing is renamed",
    ok and text_of(p.b) == "use foo|mine b [+]" and ended.spots == 0,
    { wrong, buffers(p) }
  )
  check(
    "unsaved changes, no questions: the reason is said",
    heard("left alone"):find("b.txt has unsaved changes", 1, true),
    said
  )
end
do
  local p = project()
  replace({ match(p.a, 0, "foo = 1") }, rename_of(p), { cfg = { confirm_all = false } })
  check(
    "no questions: the files beyond the matches are written and named",
    disk(p, RENAMED) and heard("did not choose"):find("b.txt, ", 1, true),
    said
  )
end

-- write_changes = false
do
  local p = project()
  replace({ match(p.a, 0, "foo = 1") }, rename_of(p), { cfg = { write_changes = false } })
  local ok, wrong = disk(p, BEFORE)
  check("write_changes = false: nothing is written", ok, wrong)
  check(
    "write_changes = false: the unsaved files are named and listed",
    heard("3 renamed file(s) are not saved") ~= "" and vim.bo[load(p.c)].buflisted,
    said
  )
end

-- file operations of the server
for kind, op in pairs({
  create = function(p)
    return { kind = "create", uri = lsp_uri.from_fname(p.dir .. "/new.txt") }
  end,
  rename = function(p)
    return {
      kind = "rename",
      oldUri = lsp_uri.from_fname(p.b),
      newUri = lsp_uri.from_fname(p.dir .. "/bar.txt"),
    }
  end,
  delete = function(p)
    return { kind = "delete", uri = lsp_uri.from_fname(p.b) }
  end,
}) do
  local p = project()
  local count = #checkpoint.list()
  replace({ match(p.a, 0, "foo = 1") }, versioned(p, 0, { op(p) }))
  local ok, wrong = disk(p, BEFORE)
  local others = vim.fn.glob(p.dir .. "/*", true, true)
  check(kind .. " operation: no file is touched", ok and #others == 3, { wrong, others })
  check(kind .. " operation: no buffer is changed", text_of(p.a) == "foo = 1", buffers(p))
  check(
    kind .. " operation: the refusal and its reason are said",
    heard("creates, renames or deletes"):find("a.txt", 1, true),
    said
  )
  check(kind .. " operation: no checkpoint is left", #checkpoint.list() == count)
end

-- an answer for another text
do
  local p = project()
  local bufnr = load(p.c)
  local versions = vim.lsp.util.buf_versions
  versions[bufnr] = 7
  replace({ match(p.a, 0, "foo = 1") }, versioned(p, 3))
  local ok, wrong = disk(p, BEFORE)
  check("old version: nothing is applied", ok and text_of(p.a) == "foo = 1", wrong)
  check(
    "old version: it is said",
    heard("left alone"):find("c.txt was changed after", 1, true),
    said
  )
  versions[bufnr] = 3
  replace({ match(p.a, 0, "foo = 1") }, versioned(p, 3))
  check("same version: applied", (disk(p, RENAMED)), buffers(p))
end
do
  local p = project()
  load(p.c)
  replace({ match(p.a, 0, "foo = 1") }, function()
    write(p.c, "a new first line\nfoo, foo\n")
    return rename_of(p)
  end)
  check(
    "changed on disk, loaded: neither the change nor the rename is lost half way",
    read(p.c) == "a new first line\nfoo, foo\n" and read(p.a) == BEFORE.a,
    { read(p.c), read(p.a) }
  )
  check("changed on disk, loaded: it is said", heard("c.txt has changed on disk") ~= "", said)
end
do
  local p = project()
  replace({ match(p.a, 0, "foo = 1") }, function()
    write(p.c, "a new first line\nfoo, foo\n")
    return rename_of(p)
  end)
  check(
    "changed on disk, not loaded: the edits do not hit other text",
    read(p.c) == "a new first line\nfoo, foo\n" and read(p.a) == BEFORE.a,
    { read(p.c), read(p.a) }
  )
  check("changed on disk, not loaded: it is said", heard("c.txt does not hold") ~= "", said)
end
do
  local p = project()
  local bufnr = load(p.a)
  api.nvim_buf_set_lines(bufnr, 0, 0, false, { "fob = 0" })
  local asked = 0
  replace({ match(p.a, 0, "foo = 1") }, function()
    asked = asked + 1
  end)
  check(
    "a line added above: the server is not asked about another word",
    asked == 0 and read(p.a) == BEFORE.a,
    { asked, read(p.a) }
  )
end

-- an answer that is no plain edit of files on disk
do
  local p = project()
  local answer = rename_of(p)
  answer.changes[lsp_uri.from_fname(p.dir .. "/none.txt")] = { at(0, 0) }
  replace({ match(p.a, 0, "foo = 1") }, answer)
  check(
    "a file that is not there: not created, nothing applied",
    disk(p, BEFORE) and read(p.dir .. "/none.txt") == nil,
    said
  )
  answer = rename_of(p)
  answer.changes[lsp_uri.from_fname(p.c)] = { at(0, 0), at(0, 2) }
  replace({ match(p.a, 0, "foo = 1") }, answer)
  check("edits that overlap: nothing applied", disk(p, BEFORE) and heard("overlap") ~= "", said)
  answer = versioned(p, 0)
  answer.changeAnnotations = { x = { label = "sure?", needsConfirmation = true } }
  replace({ match(p.a, 0, "foo = 1") }, answer)
  check("to be confirmed: nothing applied", disk(p, BEFORE) and heard("confirmed") ~= "", said)
end

do
  local p = project()
  local path = p.dir .. "/new.txt"
  local bufnr = vim.fn.bufadd(path)
  vim.fn.bufload(bufnr)
  api.nvim_buf_set_lines(bufnr, 0, -1, false, { "foo = 1" })
  replace({ match(path, 0, "foo = 1") }, {
    changes = { [lsp_uri.from_fname(path)] = { at(0, 0) } },
  })
  check(
    "a new file with a match, never written: renamed and written",
    read(path) == RENAMED.a,
    said
  )
end

-- no answer: the matches are replaced as text, by the same rules
do
  local p = project()
  local ended = replace({ match(p.a, 0, "foo = 1") }, nil)
  check(
    "an error: only the match is replaced, as text",
    disk(p, { a = RENAMED.a, b = BEFORE.b, c = BEFORE.c }) and ended.files == 1 and #questions == 1,
    { ended, questions }
  )
  p = project()
  ended = replace({ match(p.a, 0, "foo = 1") }, nil, { silent = true })
  check(
    "a timeout: only the match is replaced, as text",
    disk(p, { a = RENAMED.a, b = BEFORE.b, c = BEFORE.c }) and ended.files == 1,
    ended
  )
end

-- more files than one step of the apply takes, and a comment the server leaves out
do
  local p = project()
  local answer, items = { changes = {} }, {}
  for i = 1, 25 do
    local path = ("%s/n%02d.txt"):format(p.dir, i)
    write(path, "foo -- foo\r\n")
    answer.changes[lsp_uri.from_fname(path)] = { at(0, 0) }
    if i <= 2 then
      items[#items + 1] = match(path, 0, "foo -- foo")
      items[#items + 1] = match(path, 7, "foo -- foo")
    end
  end
  local once = {}
  hooks.on("before_apply", function(ctx)
    once[ctx.path] = (once[ctx.path] or 0) + 1
  end)
  local n = 0
  local ended = replace(items, function()
    n = n + 1
    return n % 2 == 1 and answer or nil
  end)
  hooks.clear()
  check("25 files: all counted", ended.files == 25 and ended.spots == 27, ended)
  check(
    "25 files: symbol and comment in one go, line ends kept",
    read(p.dir .. "/n01.txt") == "bar -- bar\r\n" and read(p.dir .. "/n25.txt") == "bar -- foo\r\n",
    { read(p.dir .. "/n01.txt"), read(p.dir .. "/n25.txt") }
  )
  local counts = vim.tbl_values(once)
  table.sort(counts)
  check("25 files: before_apply once per file", #counts == 25 and counts[25] == 1, once)
  local restored = checkpoint.undo()
  check(
    "25 files: undone",
    restored == 25 and read(p.dir .. "/n01.txt") == "foo -- foo\r\n",
    restored
  )
end

-- a server that sends the whole text, and a wide character before the name
do
  local p = project()
  write(p.a, "😀 foo\n")
  write(p.c, "one\nfoo\ntwo")
  local answer = {
    changes = {
      [lsp_uri.from_fname(p.a)] = { at(0, 3) },
      [lsp_uri.from_fname(p.c)] = {
        {
          range = { start = { line = 0, character = 0 }, ["end"] = { line = 2, character = 3 } },
          newText = "one\nbar\ntwo",
        },
      },
    },
  }
  replace({ match(p.a, 5, "😀 foo") }, answer)
  check("wide character: renamed", read(p.a) == "😀 bar\n", { read(p.a), said })
  check("whole text: renamed, no line end added", read(p.c) == "one\nbar\ntwo", read(p.c))
end

-- file after file: one checkpoint for all of it
do
  local p = project()
  local count = #checkpoint.list()
  replace({ match(p.a, 0, "foo = 1"), match(p.b, 4, "use foo") }, rename_of(p), {
    cfg = { confirm_per_file = true },
    reply = function(q)
      return q:find("server", 1, true) and true or (q:find("a.txt", 1, true) and "All" or "Skip")
    end,
  })
  check("per file: renamed after the question", (disk(p, RENAMED)), { questions, said })
  check(
    "per file: one checkpoint, with every file",
    #checkpoint.list() == count + 1 and checkpoint.undo() == 3 and disk(p, BEFORE),
    #checkpoint.list() - count
  )
end

-- one entry taken in a picker: no question, a checkpoint of its own
do
  local p = project()
  local count = #checkpoint.list()
  local engine = require("replacer.pickers.engine")
  local resolve, telescope = engine.resolve, package.loaded["replacer.pickers.telescope"]
  engine.resolve = function()
    return "telescope"
  end
  package.loaded["replacer.pickers.telescope"] = {
    run = function(items, new, cfg, apply_func, rstate)
      apply_func({ items[1] }, new, cfg.write_changes, function()
        rstate.on_close()
      end)
    end,
  }
  local dispatch_all = dispatch.dispatch
  dispatch.dispatch = function(request, ...)
    request.all = false
    return dispatch_all(request, ...)
  end
  replace({ match(p.a, 0, "foo = 1") }, rename_of(p))
  dispatch.dispatch = dispatch_all
  engine.resolve, package.loaded["replacer.pickers.telescope"] = resolve, telescope
  check(
    "picker, one entry: written and named without a question",
    #questions == 0 and disk(p, RENAMED) and heard("did not choose") ~= "",
    { questions, said }
  )
  check(
    "picker, one entry: undone",
    #checkpoint.list() == count + 1 and checkpoint.undo() == 3 and disk(p, BEFORE),
    #checkpoint.list() - count
  )
end

vim.fn.stdpath = stdpath
vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
