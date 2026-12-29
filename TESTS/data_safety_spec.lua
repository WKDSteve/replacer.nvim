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

-- the checkpoints go into a throwaway data folder
local stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  return what == "data" and tmp .. "/data" or stdpath(what)
end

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
    checkpoint.wrote(path, items)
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

  -- unsaved edits are part of the snapshot, beside the bytes of the file
  vim.api.nvim_buf_set_lines(0, 0, 1, false, { "edited" })
  items = { match(tmp .. "/crlf.txt", 0, "x", "x") }
  id = checkpoint.create(items)
  vim.cmd("silent edit!")
  checkpoint.wrote(tmp .. "/crlf.txt", items)
  checkpoint.undo(id)
  vim.cmd("silent write")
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

-- a run that changed nothing leaves no checkpoint, and undo does not take later work for its own
do
  local checkpoint, dispatch = require("replacer.checkpoint"), require("replacer.dispatch")
  local path = write_file("vetoed.txt", "old\n")
  local other = write_file("changed.txt", "old\n")
  ---@param refuse fun(path: string): boolean
  local function run(items, refuse)
    local cfg = config.resolve({
      checkpoint = true,
      confirm_all = false,
      confirm_wide_scope = false,
      hooks = {
        before_apply = function(ctx)
          return not refuse(ctx.path)
        end,
      },
    })
    dispatch.dispatch({ old = "old", new = "new", all = true }, cfg, true, items, function() end)
  end

  local good = #checkpoint.list()
  run({ match(path, 0, "old", "old") }, function()
    return true
  end)
  check("a vetoed run leaves no checkpoint", #checkpoint.list() == good, checkpoint.list())

  run({ match(path, 0, "old", "old"), match(other, 0, "old", "old") }, function(asked)
    return asked == path
  end)
  write_file("vetoed.txt", "later work\n")
  local restored, _, kept = checkpoint.undo()
  check(
    "undo: a file the run did not change keeps its later work",
    read_file(path) == "later work\n" and #kept == 1,
    { read_file(path), kept }
  )
  check(
    "undo: the file it did change is restored",
    restored == 1 and read_file(other) == "old\n",
    { restored, read_file(other) }
  )
end

-- write_changes = false: the replace is in the buffer only, undo still knows it for its own
do
  local checkpoint = require("replacer.checkpoint")
  local cfg = config.resolve({ checkpoint = true, write_changes = false })
  local path = write_file("buffer_only.txt", "old\n")
  local items = { match(path, 0, "old", "old") }
  checkpoint.before_apply(cfg, items)
  require("replacer.apply").apply_matches(items, "old", "new", false, cfg)
  local bufnr = vim.fn.bufadd(path)
  local restored = checkpoint.undo()
  check(
    "undo: a replace that was not written",
    restored == 1
      and vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)[1] == "old"
      and not vim.bo[bufnr].modified,
    vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  )
end

-- a NUL in unsaved text is a byte of the file, not a line end
do
  local checkpoint = require("replacer.checkpoint")
  local cfg = config.resolve({ checkpoint = true })
  local path = write_file("nul.txt", "a\0b\nold\n")
  local bufnr = vim.fn.bufadd(path)
  vim.fn.bufload(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "unsaved" })
  local items = { { id = 0, path = path, lnum = 3, col0 = 0, old = "old", line = "old" } }
  checkpoint.before_apply(cfg, items)
  require("replacer.apply").apply_matches(items, "old", "new", true, cfg)
  local written = read_file(path)
  checkpoint.undo()
  check(
    "undo: a NUL beside unsaved text",
    written == "unsaved\na\0b\nnew\n"
      and read_file(path) == "a\0b\nold\n"
      and vim.deep_equal(
        vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
        { "unsaved", "a\0b", "old" }
      ),
    { written, read_file(path), vim.api.nvim_buf_get_lines(bufnr, 0, -1, false) }
  )
end

-- one run, one checkpoint
do
  local checkpoint, dispatch = require("replacer.checkpoint"), require("replacer.dispatch")
  local notify = require("replacer.util.notify")
  local said = {}
  local info, warn, err = notify.info, notify.warn, notify.error
  for _, level in ipairs({ "info", "warn", "error" }) do
    notify[level] = function(text)
      said[#said + 1] = text
    end
  end
  local function told(...)
    for _, text in ipairs(said) do
      local all = true
      for _, part in ipairs({ ... }) do
        all = all and text:find(part, 1, true) ~= nil
      end
      if all then
        return true
      end
    end
    return false
  end
  ---@return fun(): string|nil, integer|nil, integer|nil  # waits for the end of the run: reason, files, spots
  local function run(items, overrides)
    local cfg = config.resolve(vim.tbl_extend("force", {
      checkpoint = true,
      confirm_all = false,
      confirm_wide_scope = false,
    }, overrides or {}))
    local result
    dispatch.dispatch({ old = "old", new = "new", all = true }, cfg, false, items, function(...)
      result = { ... }
    end)
    return function()
      vim.wait(5000, function()
        return result ~= nil
      end, 5)
      return unpack(result or {})
    end
  end
  local function save(path)
    vim.api.nvim_buf_call(vim.fn.bufadd(path), function()
      vim.cmd("silent write")
    end)
  end
  ---@return integer bufnr  # of a file "old", with an unsaved line behind it
  local function edited(path, line)
    local bufnr = vim.fn.bufadd(path)
    vim.fn.bufload(bufnr)
    vim.api.nvim_buf_set_lines(bufnr, 1, 1, false, { line })
    return bufnr
  end
  local function text_of(bufnr)
    return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "|")
  end
  local function hit(name)
    return match(write_file(name, "old\n"), 0, "old", "old")
  end

  -- a hook saves the file itself (a formatter does): the run has changed it all the same
  for name, saves in pairs({ ["both files"] = { true, true }, ["one of two"] = { true, false } }) do
    local items = { hit("hook_1.txt"), hit("hook_2.txt") }
    local before = #checkpoint.list()
    local reason, files, spots = run(items, {
      hooks = {
        after_apply = function(ctx)
          if saves[ctx.path == items[1].path and 1 or 2] then
            save(ctx.path)
          end
        end,
      },
    })()
    check(
      "a hook saves " .. name .. ": the files are counted",
      reason == "applied" and files == 2 and spots == 2,
      { reason, files, spots }
    )
    check(
      "a hook saves " .. name .. ": the checkpoint stays",
      #checkpoint.list() == before + 1,
      checkpoint.list()
    )
    local restored, _, kept = checkpoint.undo()
    check(
      "a hook saves " .. name .. ": undone",
      restored == 2
        and #kept == 0
        and read_file(items[1].path) == "old\n"
        and read_file(items[2].path) == "old\n",
      { restored, kept, read_file(items[1].path), read_file(items[2].path) }
    )
  end

  -- a hook closes the buffer before it is written
  do
    local item = hit("closed_by_hook.txt")
    said = {}
    local reason, files = run({ item }, {
      hooks = {
        after_apply = function(ctx)
          vim.cmd("bwipeout! " .. vim.fn.bufadd(ctx.path))
        end,
      },
    })()
    check(
      "a hook closes the buffer: said as a failed write",
      reason ~= nil and files == 0 and told("failed to write", "closed_by_hook.txt"),
      { reason, files, said }
    )
  end

  -- a run over many files is applied in the background, another one starts meanwhile
  do
    local items = {}
    for i = 1, 25 do
      items[i] = hit(("many_%02d.txt"):format(i))
    end
    local first = run(items)
    local id = checkpoint.list()[1]
    local second = run({ hit("meanwhile.txt") })
    first()
    second()
    local restored, _, kept = checkpoint.undo(id)
    check("two runs at once: each has its own checkpoint", restored == 25 and #kept == 0, {
      restored,
      kept,
    })
  end

  -- file by file: all of the first, some of the second (the picker asks for a checkpoint of its own), all of the third
  do
    local items = { hit("step_1.txt"), hit("step_2.txt"), hit("step_3.txt") }
    local before = #checkpoint.list()
    local perfile = package.loaded["replacer.perfile"]
    package.loaded["replacer.perfile"] = {
      run = function(_, new, write, apply_func, _, done)
        apply_func({ items[1] }, new, write, function() end)
        checkpoint.before_apply(config.resolve({ checkpoint = true }), { items[2] })
        apply_func({ items[2] }, new, write, function() end)
        apply_func({ items[3] }, new, write, done)
      end,
    }
    run(items, { confirm_per_file = true })()
    package.loaded["replacer.perfile"] = perfile
    check("file by file: one checkpoint", #checkpoint.list() == before + 1, checkpoint.list())
    local restored, _, kept = checkpoint.undo()
    check("file by file: undone as a whole", restored == 3 and #kept == 0, { restored, kept })
  end
  do
    -- "Only some" for the first file: the picker asks before the run does
    local items = { hit("some_1.txt"), hit("some_2.txt") }
    local before = #checkpoint.list()
    local cfg = config.resolve({ checkpoint = true })
    checkpoint.before_apply(cfg, { items[1] })
    checkpoint.before_apply(cfg, items)
    require("replacer.apply").apply_matches(items, "old", "new", true, cfg)
    local restored = checkpoint.undo()
    check(
      "some of the first file, then the rest: one checkpoint with both",
      restored == 2 and #checkpoint.list() == before + 1,
      { restored, checkpoint.list() }
    )
  end

  -- a run that raised: it is not known what it changed
  do
    local items = { hit("raised.txt") }
    local before = #checkpoint.list()
    checkpoint.before_apply(config.resolve({ checkpoint = true }), items)
    checkpoint.close(items, true)
    check("a run that raised keeps its checkpoint", #checkpoint.list() == before + 1)
  end

  -- the same out of a run: the first file is changed already when it raises
  do
    local items = {}
    for i = 1, 11 do
      items[i] = hit(("raises_%02d.txt"):format(i))
    end
    local before = #checkpoint.list()
    local wrote = checkpoint.wrote
    checkpoint.wrote = function()
      error("boom")
    end
    local reason = run(items)()
    checkpoint.wrote = wrote
    check(
      "a run that raises out of an apply keeps its checkpoint",
      reason == "error" and #checkpoint.list() == before + 1 and read_file(items[1].path) == "new\n",
      { reason, #checkpoint.list() - before }
    )
  end
  do
    -- files about to be changed by a server: from here on it is not known that nothing was
    local items = { hit("extended.txt") }
    local before = #checkpoint.list()
    checkpoint.before_apply(config.resolve({ checkpoint = true }), items)
    checkpoint.extend(items, { hit("reached.txt").path })
    checkpoint.close(items)
    check("a checkpoint taken further files stays", #checkpoint.list() == before + 1)
  end

  -- a hook saves the file and closes the buffer
  do
    local item = hit("saved_and_closed.txt")
    said = {}
    local reason, files = run({ item }, {
      hooks = {
        after_apply = function(ctx)
          save(ctx.path)
          vim.cmd("bdelete " .. vim.fn.bufadd(ctx.path))
        end,
      },
    })()
    check(
      "a hook saves and closes: no failed write",
      reason == "applied" and files == 1 and not told("failed to write"),
      { reason, files, said }
    )
    local restored = checkpoint.undo()
    check("a hook saves and closes: undone", restored == 1 and read_file(item.path) == "old\n")
  end

  -- a buffer that never was a file
  for _, since in ipairs({ "nothing", "edited" }) do
    local path = tmp .. "/fresh_" .. since .. ".txt"
    local bufnr = vim.fn.bufadd(path)
    vim.fn.bufload(bufnr)
    vim.bo[bufnr].fileformat = "unix"
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "old", "mine" })
    run({ match(path, 0, "old", "old") })()
    local written = read_file(path)
    if since == "edited" then
      write_file("fresh_edited.txt", "later\n")
    end
    local restored, _, kept = checkpoint.undo()
    local wanted = since == "nothing" and "old\nmine\n" or "later\n"
    check(
      ("undo of a file the run has made (%s since)"):format(since),
      written == "new\nmine\n"
        and read_file(path) == wanted
        and restored == (since == "nothing" and 1 or 0)
        and #kept == (since == "nothing" and 0 or 1),
      { written, read_file(path), restored, kept }
    )
  end

  -- a snapshot that is gone, or cannot be read
  do
    local items = { hit("gone_1.txt"), hit("gone_2.txt") }
    run(items)()
    vim.fn.delete(tmp .. "/data/replacer/checkpoints/" .. checkpoint.list()[1] .. "/1")
    said = {}
    local restored = checkpoint.undo()
    check(
      "undo without the snapshot of one file: named, the other is restored",
      restored == 1
        and told("not restored", "gone_1.txt")
        and read_file(items[1].path) == "new\n"
        and read_file(items[2].path) == "old\n",
      { restored, said }
    )
  end
  for _, damage in ipairs({ "garbage", "gone" }) do
    for _, closed in ipairs({ false, true }) do
      local item = hit(("broken_%s_%s.txt"):format(damage, tostring(closed)))
      local bufnr = edited(item.path, "mine")
      run({ item })()
      if closed then
        vim.cmd("bwipeout! " .. bufnr)
      end
      local part = "data/replacer/checkpoints/" .. checkpoint.list()[1] .. "/1.buffer"
      if damage == "gone" then
        vim.fn.delete(tmp .. "/" .. part)
      else
        write_file(part, "\255garbage")
      end
      said = {}
      local restored = checkpoint.undo()
      bufnr = vim.fn.bufadd(item.path)
      check(
        ("undo, the unsaved text is %s (%s): the file is restored, no text is lost, it is said"):format(
          damage,
          closed and "closed" or "open"
        ),
        restored == 1
          and read_file(item.path) == "old\n"
          and text_of(bufnr) == "new|mine"
          and vim.bo[bufnr].modified
          and told("unsaved text", vim.fs.basename(item.path), "only the file"),
        { restored, read_file(item.path), text_of(bufnr), said }
      )
    end
  end

  -- unsaved text the encoding of the file does not have, written by the run
  for _, closed in ipairs({ false, true }) do
    local name = closed and "closed since" or "still open"
    local item = hit(closed and "euro_closed.txt" or "euro.txt")
    local bufnr = edited(item.path, "5 €")
    vim.bo[bufnr].fileencoding = "latin1"
    run({ item })()
    local written = read_file(item.path)
    if closed then
      vim.cmd("bwipeout! " .. bufnr)
    end
    local restored = checkpoint.undo()
    bufnr = vim.fn.bufadd(item.path)
    check(
      ("undo: text the file cannot hold, %s: the bytes from before"):format(name),
      written ~= "old\n" and restored == 1 and read_file(item.path) == "old\n",
      { written, restored, read_file(item.path) }
    )
    check(
      ("undo: text the file cannot hold, %s: the unsaved line is there"):format(name),
      vim.api.nvim_buf_is_loaded(bufnr)
        and text_of(bufnr) == "old|5 €"
        and vim.bo[bufnr].modified
        and vim.bo[bufnr].fileencoding == "latin1",
      text_of(bufnr)
    )
  end

  -- write_changes = false beside unsaved work: undo does not write it either
  for _, since in ipairs({ "nothing", "saved", "edited" }) do
    local item = hit("work_" .. since .. ".txt")
    local bufnr = edited(item.path, "mine")
    run({ item }, { write_changes = false })()
    if since == "saved" then
      save(item.path)
    elseif since == "edited" then
      vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "later" })
    end
    checkpoint.undo()
    local wanted = ({
      nothing = { "old\n", "old|mine", true },
      saved = { "old\nmine\n", "old|mine", false },
      edited = { "old\n", "later|new|mine", true },
    })[since]
    local now = { read_file(item.path), text_of(bufnr), vim.bo[bufnr].modified }
    check(
      ("undo: unsaved work beside a replace that was not written (%s since)"):format(since),
      vim.deep_equal(now, wanted),
      now
    )
  end

  -- a checkpoint of an older version does not say what its run has changed
  do
    local item = hit("older.txt")
    checkpoint.create({ item })
    write_file("older.txt", "new\n")
    checkpoint.register()
    said = {}
    vim.cmd("ReplaceUndo")
    check(
      "undo of an older checkpoint: left alone, and not called a later change",
      read_file(item.path) == "new\n" and told("left 1 file(s) alone", "or not known", "older.txt"),
      said
    )
    vim.cmd("ReplaceUndo!")
    check("undo of an older checkpoint: ! restores it", read_file(item.path) == "old\n")
  end
  notify.info, notify.warn, notify.error = info, warn, err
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
