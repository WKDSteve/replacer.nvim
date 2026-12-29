-- Headless test: a run touches the files and spots it names, and the ways back
-- really lead back. Checkpoint/undo, the buffer lookup, patterns that start with
-- a dash, backreferences per match, `.git` under :ReplaceFNames, --lsp.
-- Run:  nvim -l TESTS/data_safety_spec.lua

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

local tmp = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(tmp .. "/foo", "p")
vim.fn.mkdir(tmp .. "/.git", "p")

local function write_file(name, content)
  local fh = assert(io.open(tmp .. "/" .. name, "wb"))
  fh:write(content)
  fh:close()
  return tmp .. "/" .. name
end

local function read_file(path)
  local fh = assert(io.open(path, "rb"))
  local content = fh:read("*a")
  fh:close()
  return content
end

local function match(path, col0, old, line)
  return { id = 1, path = path, lnum = 1, col0 = col0, old = old, line = line }
end

local config = require("replacer.config")
local rg = require("replacer.rg")

-- checkpoint: two paths that differ only in a separator, and the exact bytes
do
  local checkpoint = require("replacer.checkpoint")
  local contents = {
    [write_file("foo/bar.txt", "slash\n")] = "slash\n",
    [write_file("foo_bar.txt", "underscore\n")] = "underscore\n",
    [write_file("crlf.txt", "one\r\ntwo\r\n")] = "one\r\ntwo\r\n",
  }
  vim.cmd.edit(vim.fn.fnameescape(tmp .. "/crlf.txt"))
  local items = {}
  for path in pairs(contents) do
    items[#items + 1] = match(path, 0, "x", "x")
  end
  local id = checkpoint.create(items)
  for path in pairs(contents) do
    write_file(path:sub(#tmp + 2), "changed\n")
  end
  local restored = checkpoint.undo(id)
  check("checkpoint: every file is restored", restored == 3, restored)
  for path, content in pairs(contents) do
    check(
      "checkpoint: own bytes back in " .. path:sub(#tmp + 2),
      read_file(path) == content,
      read_file(path)
    )
  end

  -- unsaved edits are part of the snapshot, in the line endings of the file
  vim.api.nvim_buf_set_lines(0, 0, 1, false, { "edited" })
  id = checkpoint.create({ match(tmp .. "/crlf.txt", 0, "x", "x") })
  vim.cmd("silent edit!")
  checkpoint.undo(id)
  local after = read_file(tmp .. "/crlf.txt")
  check("checkpoint: unsaved edits keep CRLF", after == "edited\r\ntwo\r\n", after)
  vim.cmd("silent bwipeout!")
end

-- :ReplaceUndo leaves a file alone that was changed after the replace
do
  local checkpoint = require("replacer.checkpoint")
  local cfg = config.resolve({ checkpoint = true })
  local path = write_file("later.txt", "old\n")
  local items = { match(path, 0, "old", "old") }
  checkpoint.before_apply(cfg, items)
  require("replacer.apply").apply_matches(items, "old", "new", true, cfg)
  write_file("later.txt", "new\nwork done afterwards\n")
  local restored, _, kept = checkpoint.undo()
  check("undo: a later change is kept", restored == 0 and #kept == 1, { restored, kept })
  check(
    "undo: and its bytes stay",
    read_file(path) == "new\nwork done afterwards\n",
    read_file(path)
  )
  check("undo: force restores it", checkpoint.undo(nil, true) == 1 and read_file(path) == "old\n")
  write_file("later.txt", "new\n")
  check(
    "undo: an untouched result is restored",
    checkpoint.undo() == 1 and read_file(path) == "old\n"
  )
end

-- a file of the checkpoint that the replace skipped: nothing in it is there to be undone
do
  local checkpoint = require("replacer.checkpoint")
  local cfg = config.resolve({
    checkpoint = true,
    hooks = {
      before_apply = function(ctx)
        return ctx.path:find("vetoed", 1, true) == nil
      end,
    },
  })
  local function run(write_changes)
    local done, vetoed = write_file("done.txt", "old\n"), write_file("vetoed.txt", "old\n")
    vim.cmd("silent! checktime")
    local items = { match(done, 0, "old", "old"), match(vetoed, 0, "old", "old") }
    checkpoint.before_apply(cfg, items)
    require("replacer.apply").apply_matches(items, "old", "new", write_changes, cfg)
    return done, vetoed
  end

  local done, vetoed = run(true)
  write_file("vetoed.txt", "work done afterwards\n")
  local restored, _, kept = checkpoint.undo()
  check(
    "undo: later work in a skipped file is kept and named",
    restored == 1 and #kept == 1 and read_file(vetoed) == "work done afterwards\n",
    { restored, kept, read_file(vetoed) }
  )
  check("undo: the replaced file beside it is restored", read_file(done) == "old\n")
  check(
    "undo: force restores the skipped one, too",
    checkpoint.undo(nil, true) == 2 and read_file(vetoed) == "old\n"
  )

  local bufnr = vim.fn.bufadd(tmp .. "/vetoed.txt")
  vim.fn.bufload(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, 1, 1, false, { "unsaved" })
  run(true)
  restored = checkpoint.undo()
  check(
    "undo: unsaved changes in a skipped file are not written",
    restored == 1 and read_file(vetoed) == "old\n" and vim.bo[bufnr].modified,
    { restored, read_file(vetoed) }
  )
  vim.api.nvim_buf_delete(bufnr, { force = true })

  done = run(false)
  vim.api.nvim_buf_call(vim.fn.bufadd(done), function()
    vim.cmd("silent write")
  end)
  check("undo: a replace saved by hand is taken back", read_file(done) == "new\n")
  checkpoint.undo()
  check("undo: ... and only that", read_file(done) == "old\n", read_file(done))
end

-- the buffer of a file is found by the file, not by a pattern or by one spelling of its path
do
  local exact = require("replacer.util.buffer").exact
  vim.fn.mkdir(tmp .. "/linked/real", "p")
  local real = write_file("linked/real/a.txt", "one\n")
  write_file("linked/real/a.txt.bak", "one\n")
  write_file("linked/real/[a].txt", "one\n")
  vim.cmd.edit(vim.fn.fnameescape(real .. ".bak"))
  local count = #vim.api.nvim_list_bufs()
  check("buffer: a longer name is another file", exact(real) == -1, exact(real))
  check("buffer: a directory is no buffer", exact(tmp .. "/linked/real") == -1)
  check("buffer: brackets are no pattern", exact(tmp .. "/linked/real/[a].txt") == -1)
  check("buffer: asking creates none", #vim.api.nvim_list_bufs() == count)
  vim.cmd.edit(vim.fn.fnameescape(real))
  local buf = vim.api.nvim_get_current_buf()
  check("buffer: the file itself", exact(real) == buf, exact(real))
  local link = tmp .. "/linked/link"
  if vim.uv.fs_symlink(tmp .. "/linked/real", link, { dir = true, junction = true }) then
    check("buffer: the same file through a linked directory", exact(link .. "/a.txt") == buf)
    vim.uv.fs_unlink(link)
  else
    print("n/a  no permission to create a link here")
  end
  vim.cmd("silent! %bwipeout!")
end

-- one modified buffer below the root must not stand in for the whole root
do
  local a = write_file("foo/a.txt", "needle\n")
  write_file("foo/b.txt", "needle\n")
  vim.cmd.edit(vim.fn.fnameescape(a))
  vim.api.nvim_buf_set_lines(0, -1, -1, false, { "unsaved" })
  local items = rg.collect("needle", { tmp .. "/foo" }, config.resolve({}))
  check("search: a directory is searched whole", #items == 2, items)
  vim.cmd("silent bwipeout!")
end

-- a pattern that starts with a dash
do
  write_file("foo/a.txt", "-- needle --flag -x\n")
  for _, old in ipairs({ "-- needle", "--flag", "-x" }) do
    local items, err = rg.collect(old, { tmp .. "/foo" }, config.resolve({}))
    check("search: finds " .. old, #items == 1 and err == nil, err or items)
  end
end

-- backreferences belong to the match they replace
do
  local cfg = config.resolve({ literal = false })
  local line = "f1 f2"
  local pattern = "f\\(\\d\\)"
  local path = write_file("refs.txt", line .. "\n")
  local function matches()
    return { match(path, 0, "f1", line), match(path, 3, "f2", line) }
  end
  local apply = require("replacer.apply")
  local planned = apply.compute_file_edits({ line }, matches(), "g\\1", cfg, pattern)
  check("backrefs: the plan uses each match's own groups", planned[1] == "g1 g2", planned)
  apply.apply_matches(matches(), pattern, "g\\1", true, cfg)
  check("backrefs: so does the apply", vim.trim(read_file(path)) == "g1 g2", read_file(path))
end

-- the .git directory is no rename candidate
do
  local fnames = require("replacer.fnames")
  local found = fnames.collect("git", "hub", tmp, config.resolve({}))
  check("fnames: .git itself is left alone", #found == 0, found)
  found = fnames.collect("git", "hub", tmp, config.resolve({ exclude_git_dir = false }))
  check("fnames: unless exclude_git_dir is off", #found == 1, found)
end

-- --lsp: a server that renames every whole-word "foo" of the file
do
  local path = write_file("sym.txt", "")
  local bufnr = vim.fn.bufadd(path)
  vim.fn.bufload(bufnr)
  local line = "ä foo = foo + foobar"
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { line })
  local uri = require("lib.nvim.uri").from_buf(bufnr)
  -- Neovim 0.13 has `vim.uri` and reports a call of `vim.uri_from_bufnr` as deprecated.
  local uri_from_bufnr, uri_ns = vim.uri_from_bufnr, rawget(vim, "uri")
  local old_calls = 0
  vim.uri = uri_ns or { from_buf = uri_from_bufnr, to_buf = vim.uri_to_bufnr }
  vim.uri_from_bufnr = function(...)
    old_calls = old_calls + 1
    return uri_from_bufnr(...)
  end
  local asked = {}
  local late
  local client = {
    offset_encoding = "utf-16",
    supports_method = function()
      return true
    end,
    request = function(_, _, params, handler)
      asked[#asked + 1] = params.position.character
      local edits = {}
      for _, char in ipairs({ 2, 8 }) do
        edits[#edits + 1] = {
          range = {
            start = { line = 0, character = char },
            ["end"] = { line = 0, character = char + 3 },
          },
          newText = params.newName,
        }
      end
      local function answer()
        handler(nil, { changes = { [uri] = edits } })
      end
      if late then
        late[#late + 1] = answer
      else
        answer()
      end
      return true
    end,
  }
  local get_clients, get_active = vim.lsp.get_clients, vim.lsp.get_active_clients
  local function clients()
    return { client }
  end
  vim.lsp.get_clients, vim.lsp.get_active_clients = clients, clients

  local lsp_rename = require("replacer.lsp_rename")
  local items =
    { match(path, 3, "foo", line), match(path, 9, "foo", line), match(path, 15, "foo", line) }
  local renamed, fallback = lsp_rename.try_rename_batch(items, "foox", 100)
  vim.uri, vim.uri_from_bufnr = uri_ns, uri_from_bufnr
  check("lsp: the URI comes from vim.uri where Neovim has it", old_calls == 0, old_calls)
  local got = vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1]
  check("lsp: a symbol with two matches is renamed once", got == "ä foox = foox + foobar", got)
  check(
    "lsp: asks in the server's columns, for whole identifiers only",
    vim.deep_equal(asked, { 2, 8 }),
    asked
  )
  check(
    "lsp: part of a longer name stays plain text",
    #renamed == 2 and #fallback == 1,
    { renamed, fallback }
  )

  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { line })
  late = {}
  fallback = select(2, lsp_rename.try_rename_batch({ items[1] }, "foox", 20))
  for _, answer in ipairs(late) do
    answer()
  end
  got = vim.api.nvim_buf_get_lines(bufnr, 0, 1, false)[1]
  check("lsp: an answer after the timeout changes nothing", got == line and #fallback == 1, got)
  vim.lsp.get_clients, vim.lsp.get_active_clients = get_clients, get_active
end

-- a line that moved is not edited, even where it holds the same text at the same column
do
  local path = write_file("moved.txt", "foo disk\n")
  local bufnr = vim.fn.bufadd(path)
  vim.fn.bufload(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "foo unsaved" })
  require("replacer.apply").apply_matches(
    { match(path, 0, "foo", "foo disk") },
    "foo",
    "Z",
    true,
    config.options or {}
  )
  local got = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  check(
    "apply: an unsaved line above keeps both lines as they are",
    got[1] == "foo unsaved" and got[2] == "foo disk",
    got
  )
  check("apply: and nothing was written", read_file(path) == "foo disk\n", read_file(path))
  vim.api.nvim_buf_delete(bufnr, { force = true })
end

-- lines that are not UTF-8 have no columns we can trust
if vim.fn.executable("rg") == 1 then
  local path = write_file("latin1.txt", "foobar caf\233\nfoo plain\n")
  local items = rg.collect(
    "foo",
    { path },
    { literal = true, word_boundary = true, engine = "ripgrep" }
  )
  check(
    "rg: a match inside a word of a latin1 line is not offered",
    #items == 1 and items[1].lnum == 2,
    items
  )
end

vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
