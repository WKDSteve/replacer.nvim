-- Headless test: the one question of `--lsp` before anything is changed, and the checkpoint that is always made.
-- A rename that does what was asked for asks nothing; a "no" leaves disk, buffers and checkpoints as they were.
-- Run:  nvim -l TESTS/lsp_rename_ask_spec.lua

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

-- somebody sits in front of this editor
local uis = 1
---@diagnostic disable-next-line: duplicate-set-field
vim.api.nvim_list_uis = function()
  return uis == 1 and { { chan = 1 } } or {}
end

---The questions of the rename, answered by `reply`; every other one is answered with yes.
---@type string[]
local questions = {}
---@type fun(on_answer: fun(yes: boolean))
local reply
require("ui.kit.confirm").open = function(opts)
  if opts.choices then
    opts.on_answer("All")
  elseif opts.question:find("language server", 1, true) then
    questions[#questions + 1] = opts.question
    reply(opts.on_answer)
  else
    opts.on_answer(true)
  end
end
local function yes(on_answer)
  on_answer(true)
end
local function no(on_answer)
  on_answer(false)
end
---Whether the only question asked has a line with these parts.
local function asked(...)
  if #questions ~= 1 then
    return false
  end
  for line in questions[1]:gmatch("[^\n]+") do
    local all = true
    for _, part in ipairs({ ... }) do
      all = all and line:find(part, 1, true) ~= nil
    end
    if all then
      return true
    end
  end
  return false
end

local number = 0
---The search finds foo in a.txt and a2.txt, the server knows it in b.txt and c.txt, too. Nothing is loaded.
local function project()
  number = number + 1
  local folder = ("%s/p%d"):format(tmp, number)
  vim.fn.mkdir(folder, "p")
  local p = { new = folder .. "/new.txt", old = folder .. "/old.txt" }
  for _, name in ipairs({ "a", "a2", "b", "c" }) do
    p[name] = folder .. "/" .. name .. ".txt"
    write(p[name], "foo = 1\n")
  end
  return p
end
local function texts(p)
  return table.concat(
    vim.tbl_map(function(name)
      return vim.trim(
        (read(p[name]) or "gone"):gsub("\n", "|"):gsub("foo = 1|$", "-"):gsub("bar = 1|$", "x")
      )
    end, { "a", "a2", "b", "c" }),
    " "
  )
end

local function change(path, annotation)
  return {
    textDocument = { uri = lsp_uri.from_fname(path) },
    edits = {
      {
        range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } },
        newText = "bar",
        annotationId = annotation,
      },
    },
  }
end
---The rename in the four files, `...` behind it.
local function answer(p, ...)
  return {
    documentChanges = { change(p.a), change(p.a2), change(p.b), change(p.c), ... },
    changeAnnotations = { ask = { label = "outside", needsConfirmation = true } },
  }
end
local function match(path)
  return {
    id = path:match("(%w+)%.txt$"),
    path = path,
    lnum = 1,
    col0 = 0,
    old = "foo",
    line = "foo = 1",
  }
end

local reason
---A run with `--lsp`; `result` is what the server answers.
---@param opts? { cfg?: table, items?: RP_Match[], picker?: fun(items: RP_Match[], apply: function, rstate: table, cfg: table) }
---@return integer spots
local function rename(p, result, opts)
  opts = opts or {}
  local client = {
    offset_encoding = "utf-16",
    supports_method = function()
      return true
    end,
    request = function(_, _, _, handler)
      vim.schedule(function()
        handler(nil, vim.deepcopy(type(result) == "function" and result() or result))
      end)
      return true
    end,
  }
  local get_clients, get_active = vim.lsp.get_clients, vim.lsp.get_active_clients
  local function attached()
    return { client }
  end
  vim.lsp.get_clients, vim.lsp.get_active_clients = attached, attached
  local cfg = config.resolve(vim.tbl_extend("force", {
    lsp = true,
    confirm_all = true,
    confirm_wide_scope = false,
    checkpoint = false,
    write_changes = true,
  }, opts.cfg or {}))
  local engine = require("replacer.pickers.engine")
  local resolve, telescope = engine.resolve, package.loaded["replacer.pickers.telescope"]
  if opts.picker then
    engine.resolve = function()
      return "telescope"
    end
    package.loaded["replacer.pickers.telescope"] = {
      run = function(items, _, used, apply, rstate)
        opts.picker(items, apply, rstate, used)
      end,
    }
  end
  said, questions, reason = {}, {}, nil
  local spots
  dispatch.dispatch(
    { old = "foo", new = "bar", all = opts.picker == nil or cfg.confirm_per_file },
    cfg,
    false,
    opts.items or { match(p.a), match(p.a2) },
    function(why, _, n)
      reason, spots = why, n or 0
    end
  )
  vim.wait(3000, function()
    return spots ~= nil
  end, 10)
  vim.lsp.get_clients, vim.lsp.get_active_clients = get_clients, get_active
  engine.resolve, package.loaded["replacer.pickers.telescope"] = resolve, telescope
  return spots
end

---A file the user is working in: not written, and its text is `foo = 1` and the line typed.
local function type_in(path)
  local bufnr = load(path)
  vim.api.nvim_buf_set_lines(bufnr, 1, 1, false, { "typed" })
  return bufnr
end
local calls = {}
---A hook that keeps the server out of the file called `name`.
local function veto(name)
  calls = {}
  return {
    before_apply = function(ctx)
      local base = vim.fs.basename(ctx.path)
      calls[base] = (calls[base] or 0) + 1
      return base ~= name
    end,
  }
end

-- everything as asked for: no question
do
  local p = project()
  reply = no
  rename(p, answer(p))
  check("clean: no question, though the server reaches further", #questions == 0, questions)
  check("clean: renamed everywhere", texts(p) == "x x x x", texts(p))
  check(
    "clean: the files nobody chose are named afterwards",
    heard("did not find", "b.txt", "c.txt"),
    said
  )
  p = project()
  type_in(p.b)
  rename(p, answer(p), { cfg = { write_changes = false } })
  check("unsaved changes that nobody writes: no question", #questions == 0, questions)
end

-- a file that is left out
do
  local p = project()
  reply = yes
  rename(p, answer(p), { cfg = { hooks = veto("b.txt") } })
  check("left out: one question names the file", asked("1 left out", "b.txt"), questions)
  check("left out: and the one nobody chose", asked("1 you did not choose", "c.txt"), questions)
  check("left out: yes renames the rest", texts(p) == "x x - x", texts(p))
  check("left out: it is said afterwards, too", heard("left out", "b.txt"), said)
  check(
    "left out: the hook ran once for each file",
    vim.deep_equal(calls, { ["a.txt"] = 1, ["a2.txt"] = 1, ["b.txt"] = 1, ["c.txt"] = 1 }),
    calls
  )
  p = project()
  rename(p, answer(p), {
    items = { match(p.a) },
    cfg = { hooks = {
      before_apply = function()
        return false
      end,
    } },
  })
  check("nothing is left to do: no question", #questions == 0 and texts(p) == "- - - -", questions)
  check("nothing is left to do: it is said", heard("left out", "a.txt"), said)
end
do
  local p = project()
  local open = load(p.b)
  vim.fn.setfperm(p.b, "r--r--r--")
  vim.cmd("checktime " .. open)
  vim.bo[open].readonly = false -- the buffer does not tell
  if vim.fn.filewritable(p.b) == 1 then
    print("n/a   this user may write everything: no file that cannot be written")
  else
    reply = yes
    rename(p, answer(p))
    check("not writable: the question names it", asked("1 left out", "b.txt"), questions)
    check("not writable: the rest is renamed", texts(p) == "x x - x", texts(p))
    check("not writable: its buffer is not changed either", not vim.bo[vim.fn.bufnr(p.b)].modified)
  end
  vim.fn.setfperm(p.b, "rw-r--r--")
end

-- a "no" leaves everything as it was
do
  local p = project()
  rename(p, answer(p)) -- an earlier run, with a checkpoint
  local before = checkpoint.list()
  p = project()
  local bufnr = type_in(p.b)
  local function state()
    return {
      texts(p),
      vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
      vim.api.nvim_buf_get_changedtick(bufnr),
      vim.api.nvim_buf_call(bufnr, vim.fn.undotree),
      vim.bo[bufnr].modified,
      vim.tbl_map(function(b)
        return { b, vim.api.nvim_buf_is_loaded(b) }
      end, vim.api.nvim_list_bufs()),
      checkpoint.list(),
      vim.fn.glob(tmp .. "/data/replacer/checkpoints/*/*", true, true),
    }
  end
  vim.fn.bufadd(p.c) -- known, not loaded
  local was = state()
  reply = no
  local scratch
  local spots = rename(p, function()
    scratch = scratch or vim.api.nvim_create_buf(false, true) -- of somebody else, while the server works
    return answer(p)
  end)
  check("no: a buffer that is not of this run stays", vim.api.nvim_buf_is_valid(scratch))
  pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  check("no: asked about the unsaved changes", asked("1 with unsaved changes", "b.txt"), questions)
  check(
    "no: disk, buffers, undo history and checkpoints are as before",
    vim.deep_equal(was, state()),
    {
      was,
      state(),
    }
  )
  check(
    "no: there was a checkpoint to keep",
    #before > 0 and vim.deep_equal(before, checkpoint.list())
  )
  check(
    "no: the run is cancelled and says so",
    reason == "cancelled" and spots == 0 and heard("cancelled"),
    {
      reason,
      said,
    }
  )
  check("no: and gives no other result", not heard("spot(s) in"), said)
end

-- changes of the user that would be written along
do
  local p = project()
  type_in(p.b)
  reply = yes
  rename(p, answer(p))
  check("unsaved: yes writes them along", texts(p) == "x x bar = 1|typed| x", texts(p))
  p = project()
  type_in(p.a)
  rename(p, answer(p))
  check("unsaved in a chosen file: asked as well", asked("unsaved", "a.txt"), questions)

  for _, case in ipairs({ { "confirmations off", { confirm_all = false } }, { "no UI" } }) do
    p = project()
    type_in(p.b)
    uis = case[1] == "no UI" and 0 or 1
    rename(p, answer(p), { cfg = case[2] })
    uis = 1
    check(case[1] .. ": no question", #questions == 0, questions)
    check(
      case[1] .. ": the unsaved file is left out, the rest goes on",
      texts(p) == "x x - x",
      texts(p)
    )
    check(case[1] .. ": and named", heard("left out", "b.txt"), said)
    check(case[1] .. ": its buffer still has the changes", vim.bo[vim.fn.bufnr(p.b)].modified)
  end

  p = project()
  type_in(p.b)
  rename(p, answer(p), { cfg = { confirm_all = false, confirm_wide_scope = true } })
  check("confirm_wide_scope alone: asked", #questions == 1, questions)
end

-- what the server wants confirmed
do
  local function to_confirm(p)
    write(p.old, "kept\n")
    local result = answer(p, {
      kind = "rename",
      oldUri = lsp_uri.from_fname(p.old),
      newUri = lsp_uri.from_fname(p.new),
      annotationId = "ask",
    })
    result.documentChanges[4] = change(p.c, "ask")
    return result
  end
  local p = project()
  reply = yes
  rename(p, to_confirm(p))
  check(
    "to confirm: the question names edit and operation",
    asked("2 the server wants confirmed", "rename", "old.txt", "c.txt"),
    questions
  )
  check(
    "to confirm: yes applies both",
    texts(p) == "x x x x" and read(p.new) == "kept\n" and not read(p.old),
    texts(p)
  )
  p = project()
  rename(p, to_confirm(p), { cfg = { confirm_all = false, hooks = veto("") } })
  check(
    "to confirm, nobody asked: both are left out",
    texts(p) == "x x x -" and read(p.old) == "kept\n" and not read(p.new),
    texts(p)
  )
  check(
    "to confirm, nobody asked: both are named",
    heard("2 file(s) left out", "old.txt", "c.txt"),
    said
  )
  check(
    "to confirm, nobody asked: no hook for what stays",
    not calls["old.txt"] and not calls["c.txt"],
    calls
  )
end

do
  -- the server renames a file the user is working in, and nobody can be asked
  local p = project()
  write(p.old, "foo = 1\n")
  type_in(p.old)
  local result = answer(p, {
    kind = "rename",
    oldUri = lsp_uri.from_fname(p.old),
    newUri = lsp_uri.from_fname(p.new),
    annotationId = "ask",
  })
  rename(p, result, { cfg = { confirm_all = false } })
  check(
    "to confirm, nobody asked: unsaved changes in the file it is about are not written",
    read(p.old) == "foo = 1\n" and texts(p) == "x x x x" and vim.bo[vim.fn.bufnr(p.old)].modified,
    read(p.old)
  )
  -- one that a hook refuses is left out, whatever the answer is
  p = project()
  write(p.old, "kept\n")
  result = answer(p, {
    kind = "rename",
    oldUri = lsp_uri.from_fname(p.old),
    newUri = lsp_uri.from_fname(p.new),
    annotationId = "ask",
  })
  reply = yes
  rename(p, result, { cfg = { hooks = veto("old.txt") } })
  check(
    "to confirm, but refused: only named as left out",
    asked("1 left out", "old.txt") and not asked("wants confirmed") and read(p.old) == "kept\n",
    questions
  )
  table.remove(result.documentChanges, 1)
  result.documentChanges = { result.documentChanges[#result.documentChanges] }
  rename(p, result, { items = {}, cfg = { hooks = veto("old.txt") } })
  check("to confirm, but refused, and nothing else: no question", #questions == 0, questions)
end

-- the files are looked at again after the answer
do
  local p = project()
  type_in(p.b)
  reply = function(on_answer)
    vim.schedule(function()
      vim.api.nvim_buf_set_lines(load(p.c), 0, 0, false, { "typed meanwhile" })
      write(p.a2, "other\nfoo = 1\n")
      on_answer(true)
    end)
  end
  rename(p, answer(p))
  check(
    "changed while the question was open: not written over",
    texts(p) == "x other|- bar = 1|typed| -",
    texts(p)
  )
  check("changed while the question was open: named", heard("left out", "a2.txt", "c.txt"), said)
end

-- the checkpoint, with the option off
do
  local p = project()
  rename(p, answer(p))
  local older = p
  p = project()
  rename(p, answer(p))
  check("a run without --checkpoint renames", texts(p) == "x x x x", texts(p))
  checkpoint.undo()
  check("undo brings back every file of the run", texts(p) == "- - - -", texts(p))
  check("undo leaves the run before it alone", texts(older) == "x x x x", texts(older))
  local count = #checkpoint.list()
  p = project()
  rename(p, answer(p), {
    cfg = {
      confirm_all = false,
      hooks = {
        before_apply = function()
          return false
        end,
      },
    },
  })
  check("a run that may change nothing makes none", #checkpoint.list() == count)
  local create = checkpoint.create
  checkpoint.create = function() end
  rename(p, answer(p))
  checkpoint.create = create
  check(
    "one that cannot be made is said, the rename goes on",
    heard("failed to create a checkpoint") and texts(p) == "x x x x",
    said
  )
end

-- out of a picker: one entry after the other
do
  ---The server renames in the file it is asked about, and in c.txt when that is a.txt.
  local p = project()
  reply = yes
  local before = #checkpoint.list()
  rename(p, { documentChanges = { change(p.a), change(p.c) } }, {
    picker = function(items, apply, rstate, cfg)
      local common = require("replacer.pickers.common")
      apply({ items[1] }, "bar", true, common.session_result(rstate, cfg))
    end,
  })
  check("one entry: a checkpoint of its own", #checkpoint.list() == before + 1)
  check("one entry: renamed", texts(p) == "x - - x", texts(p))
  checkpoint.undo()
  check("one entry: undo brings back both files", texts(p) == "- - - -", texts(p))
end
do
  local p = project()
  local before, turn = #checkpoint.list(), 0
  type_in(p.b)
  type_in(p.c)
  reply = yes
  rename(p, function()
    turn = turn + 1
    return {
      documentChanges = turn == 1 and { change(p.a), change(p.b) } or { change(p.a2), change(p.c) },
    }
  end, {
    picker = function(items, apply, rstate, cfg)
      local common = require("replacer.pickers.common")
      apply({ items[1] }, "bar", true, function()
        apply({ items[2] }, "bar", true, common.session_result(rstate, cfg))
      end)
    end,
  })
  check("two entries: one question for the run", asked("unsaved", "b.txt"), questions)
  check(
    "two entries: what it did not name is left out",
    texts(p) == "x x bar = 1|typed| -",
    texts(p)
  )
  check("two entries: and named", heard("left out", "c.txt"), said)
  check("two entries: a checkpoint for each", #checkpoint.list() == before + 2)
  checkpoint.undo()
  check("two entries: undo takes back the last one", texts(p) == "x - bar = 1|typed| -", texts(p))
end
do
  -- "apply this one and open the list again" waits for the answer
  local common = require("replacer.pickers.common")
  local results = {}
  local function apply(_, _, _, on_result)
    vim.schedule(function()
      on_result(0, 0, true)
    end)
  end
  local p = project()
  common.apply_and_move(apply, match(p.a), {}, "bar", true, function(...)
    results[#results + 1] = { ... }
  end)
  check("open the list again: not before the answer", #results == 0)
  vim.wait(1000, function()
    return #results > 0
  end, 5)
  check("open the list again: the no arrives", vim.deep_equal(results, { { 0, 0, true } }), results)
end

-- file by file
do
  local per_file = { confirm_per_file = true }
  local p = project()
  local before = #checkpoint.list()
  type_in(p.b)
  reply = yes
  local turn = 0
  local function by_file()
    turn = turn + 1
    return {
      documentChanges = turn == 1 and { change(p.a), change(p.b) } or { change(p.a2), change(p.c) },
    }
  end
  rename(p, by_file, { cfg = per_file })
  check(
    "file by file: one question",
    #questions == 1 and texts(p) == "x x bar = 1|typed| x",
    { questions, texts(p) }
  )
  check("file by file: one checkpoint for the run", #checkpoint.list() == before + 1)
  checkpoint.undo()
  check("file by file: undo brings back all of it", texts(p) == "- - foo = 1|typed| -", texts(p))

  p, turn = project(), 0
  type_in(p.b)
  reply = no
  rename(p, by_file, { cfg = per_file })
  check(
    "file by file: a no ends the run",
    turn == 1 and texts(p) == "- - - -" and reason == "cancelled",
    { turn, texts(p), reason }
  )
end

vim.fn.stdpath = stdpath
vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
