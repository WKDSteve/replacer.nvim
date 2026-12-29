-- TESTS/audit_spec.lua -- defects found by reading the plugin module by module, one case each: what a run
-- must not do to files, buffers and matches it was not asked about. Everything lives in a temp folder.
-- Run:  nvim -l TESTS/audit_spec.lua
---@diagnostic disable: need-check-nil, undefined-field, duplicate-set-field

local here = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/"):match("^(.*)/[^/]+$") or "."
vim.opt.runtimepath:append(vim.fn.fnamemodify(here, ":p:h:h"))
assert(dofile(here .. "/resolve_lib_nvim.lua")(), "lib.nvim not found")
assert(dofile(here .. "/resolve_ui_nvim.lua")(), "ui.nvim not found")

local apply = require("replacer.apply")
local config = require("replacer.config")

local tmp, said

---@param rel string
---@param content string
---@return string path
local function write_file(rel, content)
  local path = tmp .. "/" .. rel
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fh = assert(io.open(path, "wb"))
  fh:write(content)
  fh:close()
  return path
end

---@param path string
---@return string
local function read_file(path)
  local fh = assert(io.open(path, "rb"))
  local content = fh:read("*a")
  fh:close()
  return content
end

---@param path string
---@param lnum integer
---@param col0 integer
---@param old string
---@param line string|nil
---@return RP_Match
local function hit(path, lnum, col0, old, line)
  return {
    id = lnum * 1000 + col0,
    path = path,
    lnum = lnum,
    col0 = col0,
    old = old,
    line = line or old,
  }
end

---@param overrides table|nil
---@return RP_Config
local function cfg_with(overrides)
  return config.resolve(overrides or {})
end

---@param want any
---@param got any
---@param what string|nil
local function eq(want, got, what)
  if not vim.deep_equal(want, got) then
    local msg = ("%swant %s, got %s"):format(
      what and what .. ": " or "",
      vim.inspect(want),
      vim.inspect(got)
    )
    error(msg, 2)
  end
end

local pass, fail = 0, 0

-- checkpoints and history go into a throwaway data folder
local real_stdpath, data_dir = vim.fn.stdpath, vim.fn.tempname()
vim.fn.mkdir(data_dir, "p")
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  return what == "data" and data_dir or real_stdpath(what)
end

---One case in a fresh folder, with the default config and what was notified in `said`.
---@param name string
---@param body fun()
local function it(name, body)
  tmp = vim.fs.normalize(vim.uv.fs_realpath(vim.fs.dirname(vim.fn.tempname())))
    .. "/replacer-audit-"
    .. vim.uv.hrtime()
  vim.fn.mkdir(tmp, "p")
  config.setup({ confirm_all = false, deps_popup = false, tree = false })
  said = {}
  local real_notify = vim.notify
  vim.notify = function(msg)
    said[#said + 1] = tostring(msg)
  end
  local ok, err = xpcall(body, debug.traceback)
  vim.notify = real_notify
  vim.cmd("silent! %bwipeout!")
  vim.fn.delete(tmp, "rf")
  if ok then
    pass = pass + 1
    print("PASS  " .. name)
  else
    fail = fail + 1
    print("FAIL  " .. name .. "  -> " .. tostring(err))
  end
end

it("apply: unsaved edits of a file in which nothing was replaced are not written", function()
  local path = write_file("a.txt", "foo\n")
  vim.cmd("silent edit " .. path)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "not saved yet" })
  local files, spots =
    apply.apply_matches({ hit(path, 1, 0, "foo") }, "foo", "bar", true, cfg_with())
  eq({ 0, 0 }, { files, spots })
  eq("foo\n", read_file(path))
  eq(true, vim.bo.modified)
end)

it("apply: a file another program changed keeps that change", function()
  local path = write_file("b.txt", "one\nfoo\n")
  vim.cmd("silent edit " .. path)
  vim.cmd("silent enew")
  write_file("b.txt", "one\nfoo\nadded by another program\n")
  -- a later time stamp, without waiting for one
  local later = os.time() + 10
  vim.uv.fs_utime(path, later, later)
  local confirm_write = vim.api.nvim_buf_call
  vim.api.nvim_buf_call = function(buf, fn)
    -- answer the question of `:write` with yes, as someone who wants the replacement would
    local cmd = vim.cmd
    vim.cmd = setmetatable({}, {
      __index = cmd,
      __call = function(_, c)
        return cmd((tostring(c):gsub("write$", "write!")))
      end,
    })
    local ok, err = pcall(confirm_write, buf, fn)
    vim.cmd = cmd
    assert(ok, err)
  end
  local ok, err =
    pcall(apply.apply_matches, { hit(path, 2, 0, "foo") }, "foo", "bar", true, cfg_with())
  vim.api.nvim_buf_call = confirm_write
  assert(ok, err)
  eq("one\nbar\nadded by another program\n", read_file(path))
end)

it("apply: a file without a final newline stays without one", function()
  local path = write_file("c.txt", "foo\nend")
  apply.apply_matches({ hit(path, 1, 0, "foo") }, "foo", "bar", true, cfg_with())
  eq("bar\nend", read_file(path))
  local crlf = write_file("d.txt", "foo\r\nend\r\n")
  apply.apply_matches({ hit(crlf, 1, 0, "foo") }, "foo", "bar", true, cfg_with())
  eq("bar\r\nend\r\n", read_file(crlf))
end)

it("backreferences: text is never replaced by groups that are not known", function()
  -- ripgrep's own syntax: Vim's matchlist() does not find this pattern
  local path = write_file("e.txt", "key=val\n")
  local pattern, cfg = [[(\w+)=(\w+)]], cfg_with({ literal = false })
  local matches = { hit(path, 1, 0, "key=val") }
  local _, spots = apply.apply_matches(matches, pattern, [[\2=\1]], true, cfg)
  eq(0, spots)
  eq("key=val\n", read_file(path))
  eq(true, table.concat(said, "\n"):find("backreference", 1, true) ~= nil, "said why")
  local planned = apply.compute_file_edits({ "key=val" }, matches, [[\2=\1]], cfg, pattern)
  eq({ "key=val" }, planned, "plan")
end)

it("backreferences: \\0 is the match itself, whatever the pattern", function()
  local path = write_file("f.txt", "Foo\n")
  -- smart case: ripgrep finds "Foo" for "foo", matchlist() does not
  apply.apply_matches(
    { hit(path, 1, 0, "Foo") },
    "foo",
    [[<\0>]],
    true,
    cfg_with({ literal = false })
  )
  eq("<Foo>\n", read_file(path))
end)

it("backreferences: a match that starts at \\zs has its groups", function()
  local cfg = cfg_with({ literal = false })
  local matches = { hit("x", 1, 3, "bar", "foobar") }
  local planned = apply.compute_file_edits({ "foobar" }, matches, [[<\1>]], cfg, [[foo\zs\(bar\)]])
  eq({ "foo<bar>" }, planned)
end)

it("backreferences: the replacement to the right does not hide a match", function()
  local path = write_file("w.txt", "ab12\n")
  local pattern = [[\([a-z][0-9]*\)]]
  local matches = { hit(path, 1, 0, "a", "ab12"), hit(path, 1, 1, "b12", "ab12") }
  local _, spots =
    apply.apply_matches(matches, pattern, [[9\1]], true, cfg_with({ literal = false }))
  eq(2, spots)
  eq("9a9b12\n", read_file(path))
end)

it("search: ^ matches at the start of the line only", function()
  local scan = require("replacer.rg.scan")
  eq(1, #scan.find_all_occurrences("    indented", "^ ", false))
  eq(1, #scan.find_all_occurrences("--- x", "^-", false))
  eq(1, #scan.find_all_occurrences("foofoo", [[\<foo]], false))
  eq(2, #scan.find_all_occurrences("foo foo", "foo", false))
end)

it("run: an empty search text changes nothing", function()
  local path = write_file("g.txt", "abc\n")
  local ended
  require("replacer").run({
    old = "",
    new = "X",
    scope = path,
    all = true,
    overrides = {},
    filters = { file_types = {}, globs = {}, exclude = {} },
    on_end = function(result)
      ended = result
    end,
  })
  vim.wait(5000, function()
    return ended ~= nil
  end, 5)
  eq("abc\n", read_file(path))
  eq("error", ended and ended.reason)
end)

it("--word: a letter outside ASCII is part of the word", function()
  local path = write_file("h.txt", "über ber „ber“ Oberö ber_x 🎉ber\n")
  local cfg = cfg_with({ word_boundary = true, search_engine = "vimgrep" })
  local cols = vim.tbl_map(function(m)
    return m.col0
  end, require("replacer.rg").collect("ber", { path }, cfg))
  eq({ 6, 13, 37 }, cols)
end)

it("--word: a long line with many matches is no matter of minutes", function()
  local path = write_file("x.txt", ("ab, "):rep(20000) .. "\n")
  local cfg = cfg_with({ word_boundary = true, search_engine = "vimgrep" })
  local start = vim.uv.hrtime()
  eq(20000, #require("replacer.rg").collect("ab", { path }, cfg))
  local ms = (vim.uv.hrtime() - start) / 1e6
  eq(true, ms < 5000, ("%d ms"):format(ms))
end)

it("ripgrep: a regex to the end of the line fits CRLF files", function()
  local path = write_file("i.txt", "foo one\r\nlast foo\r\n")
  local rg = require("replacer.rg")
  local cfg = cfg_with({ literal = false, search_engine = "ripgrep" })
  local all, err = rg.collect("foo.*", { path }, cfg)
  eq(nil, err)
  eq({ "foo one", "foo" }, { all[1].old, all[2].old })
  eq(1, #rg.collect("foo$", { path }, cfg))
  apply.apply_matches(all, "foo.*", "bar", true, cfg)
  eq("bar\r\nlast bar\r\n", read_file(path))
end)

it("vimgrep: an exclude with a wildcard is a glob, as for ripgrep", function()
  write_file("p/a.min.js", "foo\n")
  write_file("p/a.js", "foo\n")
  write_file("p/dist/b.js", "foo\n")
  write_file("p/sub/dist/c.js", "foo\n")
  ---@param exclude string[]
  local function found(engine, exclude)
    local cfg = cfg_with({ search_engine = engine, exclude = exclude })
    local names = vim.tbl_map(function(m)
      return vim.fs.normalize(m.path):sub(#tmp + 4)
    end, require("replacer.rg").collect("foo", { tmp .. "/p" }, cfg))
    table.sort(names)
    return names
  end
  eq({ "a.js", "dist/b.js", "sub/dist/c.js" }, found("vimgrep", { "*.min.js" }))
  eq({ "a.js", "a.min.js" }, found("vimgrep", { "dist" }))
  eq({ "a.js", "a.min.js" }, found("vimgrep", { "**/dist/**" }))
end)

it("vimgrep: an exclude glob that names a folder excludes what is in it, as for ripgrep", function()
  for _, rel in ipairs({
    "build-x/a.js",
    "dist/b.js",
    "sub/dist/c.js",
    "src/gen/d/e.js",
    "src/f.js",
    "g.a",
  }) do
    write_file("u/" .. rel, "foo\n")
  end
  ---@param engine string
  ---@param exclude string
  local function found(engine, exclude)
    local cfg = cfg_with({ search_engine = engine, exclude = { exclude } })
    local names = vim.tbl_map(function(m)
      return vim.fs.normalize(m.path):sub(#tmp + 4)
    end, require("replacer.rg").collect("foo", { tmp .. "/u" }, cfg))
    table.sort(names)
    return names
  end
  local cwd = vim.fn.getcwd()
  vim.cmd.cd(tmp .. "/u") -- ripgrep reads a glob with a slash from the working directory on
  local ok, err = pcall(function()
    for exclude, left in pairs({
      ["build*"] = 5,
      ["**/dist"] = 4,
      ["dis?/"] = 4,
      ["src/*/"] = 5,
      ["src/*.js"] = 5,
      ["src/**/e.js"] = 5,
      ["g.{a,b}"] = 5,
      ["s*.js"] = 6,
    }) do
      local native = found("vimgrep", exclude)
      eq(left, #native, exclude)
      eq(found("ripgrep", exclude), native, exclude)
    end
  end)
  vim.cmd.cd(cwd)
  assert(ok, err)
end)

---Every file written in `body` takes 10 bytes, then its disk is full.
---@param body fun()
local function with_full_disk(body)
  local open = io.open
  rawset(io, "open", function(path, mode)
    local fh, err = open(path, mode)
    if not fh or not mode or not mode:find("w") then
      return fh, err
    end
    return {
      write = function(self, content)
        fh:write(content:sub(1, 10))
        if #content > 10 then
          return nil, "No space left on device", 28
        end
        return self
      end,
      close = function()
        return fh:close()
      end,
    }
  end)
  local ok, err = pcall(body)
  rawset(io, "open", open)
  assert(ok, err)
end

it("checkpoint: before the first one the list is empty and nothing is said", function()
  local checkpoint = require("replacer.checkpoint")
  local stdpath = vim.fn.stdpath
  vim.fn.stdpath = function()
    return tmp .. "/no-data"
  end
  vim.cmd("messages clear")
  local ran, err = pcall(function()
    eq({}, checkpoint.list())
    eq({ 0, "no checkpoints found" }, { checkpoint.undo() })
    eq("", vim.api.nvim_exec2("messages", { output = true }).output, ":messages")
  end)
  vim.fn.stdpath = stdpath
  assert(ran, err)
end)

it("checkpoint: a snapshot cut off by a full disk is no checkpoint", function()
  local checkpoint = require("replacer.checkpoint")
  local path = write_file("j.txt", ("foo %s\n"):format(("x"):rep(100)))
  local before, id = #checkpoint.list(), nil
  with_full_disk(function()
    id = checkpoint.create({ hit(path, 1, 0, "foo") })
  end)
  eq(nil, id)
  eq(before, #checkpoint.list(), "nothing left for :ReplaceUndo")
end)

it("checkpoint: one without a manifest does not hide the one before", function()
  local checkpoint = require("replacer.checkpoint")
  local path = write_file("v.txt", "foo\n")
  local before = #checkpoint.list()
  local id
  local to_file = package.loaded["lib.nvim.fs.write.to_file"]
  package.loaded["lib.nvim.fs.write.to_file"] = function() -- the snapshot fits, the manifest does not
    return false, "No space left on device"
  end
  local ran, err = pcall(function()
    id = checkpoint.create({ hit(path, 1, 0, "foo") })
  end)
  package.loaded["lib.nvim.fs.write.to_file"] = to_file
  assert(ran, err)
  eq(nil, id)
  eq(nil, checkpoint.create({ hit(tmp .. "/gone.txt", 1, 0, "foo") }), "no file to save")
  eq(before, #checkpoint.list())
end)

it("checkpoint: undo does not count a file it could not write", function()
  local checkpoint = require("replacer.checkpoint")
  local path = write_file("k.txt", ("foo %s\n"):format(("x"):rep(100)))
  local items = { hit(path, 1, 0, "foo") }
  local id = assert(checkpoint.create(items))
  write_file("k.txt", "bar\n") -- the apply
  checkpoint.wrote(path, items)
  with_full_disk(function()
    eq(0, (checkpoint.undo(id)))
  end)
  eq(1, (checkpoint.undo(id)), "the snapshot is still there")
end)

it("checkpoint: of several in one second the last is the most recent", function()
  local checkpoint = require("replacer.checkpoint")
  local path = write_file("l.txt", "foo\n")
  for _ = 1, 8 do
    local id = checkpoint.create({ hit(path, 1, 0, "foo") })
    eq(id, checkpoint.list()[1])
  end
end)

it("history: a run is repeated with its flags, filters and line range", function()
  local history = require("replacer.history")
  local kit = require("ui.kit")
  local again
  local select = kit.select
  kit.select = function(opts)
    opts.on_select(opts.items[1], 1)
  end
  local request = {
    old = "fo+",
    new = "bar",
    scope = tmp,
    all = true,
    dry = false,
    line_range = { 2, 3 },
    overrides = { literal = false, word_boundary = true },
    filters = { file_types = { "md" }, globs = { "*.md" }, exclude = { "dist" } },
  }
  local stored = vim.deepcopy(request)
  stored.overrides.confirm_all = false -- as :ReplaceBatch sets it: must not be repeated
  history.add(stored, { files = 1, spots = 1 })
  local ok, err = pcall(history.pick, function(req)
    again = req
  end)
  kit.select = select
  assert(ok, err)
  eq(request.overrides, again.overrides)
  eq(request.filters, again.filters)
  eq(request.line_range, again.line_range)
end)

it("ReplaceFNames: a link whose target is missing is not overwritten", function()
  local fnames = require("replacer.fnames")
  local old, new = write_file("q/old.txt", "x"), tmp .. "/q/new.txt"
  if not vim.uv.fs_symlink("not-mounted/data", new) then
    return -- no right to make links (Windows)
  end
  local renamed, errors = fnames.apply({ { old_path = old, new_path = new, is_dir = false } })
  eq({ 0, 1 }, { renamed, #errors })
  eq("not-mounted/data", vim.uv.fs_readlink(new))
end)

it("ReplaceFNames: another file with the same rounded file number is not overwritten", function()
  local fnames = require("replacer.fnames")
  local old, new = write_file("q2/a_old.txt", "mine\n"), write_file("q2/a_new.txt", "theirs\n")
  -- what Windows gives when two file numbers above 2^53 are rounded to one
  local lstat = vim.uv.fs_lstat
  vim.uv.fs_lstat = function(path, ...)
    local stat = lstat(path, ...)
    if stat and vim.fs.normalize(path) == vim.fs.normalize(new) then
      local other = lstat(old)
      stat.dev, stat.ino = other.dev, other.ino
    end
    return stat
  end
  local ok, renamed, errors =
    pcall(fnames.apply, { { old_path = old, new_path = new, is_dir = false } })
  vim.uv.fs_lstat = lstat
  assert(ok, renamed)
  eq({ 0, 1 }, { renamed, #errors })
  eq({ "theirs" }, vim.fn.readfile(new))
  eq({ "mine" }, vim.fn.readfile(old))
end)

it("ReplaceFNames: a name changes its upper and lower case only", function()
  local fnames = require("replacer.fnames")
  local old, new = write_file("q3/Readme.txt", "one\n"), tmp .. "/q3/readme.txt"
  local renamed, errors = fnames.apply({ { old_path = old, new_path = new, is_dir = false } })
  eq({ 1, 0 }, { renamed, #errors })
  eq({ "readme.txt" }, vim.fn.readdir(tmp .. "/q3"))
end)

it("ReplaceFNames: an open file can be saved under its new name", function()
  local fnames = require("replacer.fnames")
  write_file("r/dir_old/in.txt", "one\n")
  local file = write_file("r/a_old.txt", "one\n")
  local dirty = write_file("r/b_old.txt", "one\n")
  local cwd = vim.fn.getcwd()
  vim.cmd.cd(tmp .. "/r") -- a relative name gives the buffer the separators of the system
  for _, path in ipairs({ "dir_old/in.txt", dirty, file }) do
    vim.cmd("silent edit " .. path)
    vim.bo.bufhidden = "hide"
  end
  vim.cmd.cd(cwd)
  local dirty_buf = vim.fn.bufnr(dirty)
  vim.api.nvim_buf_set_lines(dirty_buf, 0, -1, false, { "not saved yet" })
  local in_dir = vim.fn.bufnr(tmp .. "/r/dir_old/in.txt")
  -- the scope as a command gives it: with the separators of the system
  local scope = vim.fn.fnamemodify(tmp .. "/r", ":p")
  local _, errors = fnames.apply(fnames.collect("_old", "_new", scope, {}))
  eq({}, errors)
  eq(tmp .. "/r/dir_new/in.txt", vim.fs.normalize(vim.api.nvim_buf_get_name(in_dir)))
  for _, name in ipairs({ "/r/a_new.txt", "/r/dir_new/in.txt" }) do
    vim.cmd("silent buffer " .. vim.fn.bufadd(tmp .. name))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "two" })
    vim.cmd("silent write")
    eq("two\n", read_file(tmp .. name))
  end
  eq({ "not saved yet" }, vim.api.nvim_buf_get_lines(dirty_buf, 0, -1, false))
end)

it("--no-hidden: files in a hidden folder are hidden, too", function()
  write_file("s/.cfg/git1.txt", "foo\n")
  write_file("s/sub/.cfg/git2.txt", "foo\n")
  write_file("s/sub/git3.txt", "foo\n")
  local names = require("replacer.fnames").collect("git", "x", tmp .. "/s", { hidden = false })
  eq(
    { tmp .. "/s/sub/git3.txt" },
    vim.tbl_map(function(m)
      return m.old_path
    end, names)
  )
  local cfg = cfg_with({ hidden = false, search_engine = "vimgrep" })
  eq(1, #require("replacer.rg").collect("foo", { tmp .. "/s" }, cfg))
  -- the scope itself was named: what it is below does not count
  eq(1, #require("replacer.rg").collect("foo", { tmp .. "/s/.cfg" }, cfg))
end)

it("apply: a replacement of several lines is written", function()
  local path = write_file("t.txt", "a foo b foo c\nend\n")
  local matches =
    { hit(path, 1, 2, "foo", "a foo b foo c"), hit(path, 1, 8, "foo", "a foo b foo c") }
  local _, spots = apply.apply_matches(matches, "foo", "x\ny", true, cfg_with())
  eq(2, spots)
  eq("a x\ny b x\ny c\nend\n", read_file(path))
end)

it("export: git applies the patch to CRLF, BOM and unterminated files @spawn", function()
  if vim.fn.executable("git") == 0 then
    print("n/a  export: git apply (git not found)")
    return
  end
  local export = require("replacer.export")
  local files = {
    ["crlf.txt"] = { "\239\187\191one\r\nfoo\r\nend\r\n", "\239\187\191one\r\nbar\r\nend\r\n" },
    ["mixed.txt"] = { "one\r\nfoo\nend\r\n", "one\r\nbar\nend\r\n" },
    ["open crlf.txt"] = { "one\r\nfoo\r\nend", "one\r\nbar\r\nend" },
    ["with blank.txt"] = { "one\nfoo\nend", "one\nbar\nend" },
  }
  local matches = {}
  for name, content in pairs(files) do
    matches[#matches + 1] = hit(write_file(name, content[1]), 2, 0, "foo")
  end
  vim.cmd("silent edit " .. vim.fn.fnameescape(tmp .. "/open crlf.txt"))
  local cwd = vim.fn.getcwd()
  vim.cmd.cd(tmp)
  local results = export.build_results(matches, "bar", cfg_with(), "foo")
  local ok = export.write_export(tmp .. "/plan.patch", results, "bar")
  vim.cmd.cd(cwd)
  eq(true, ok)
  vim.fn.system({ "git", "-C", tmp, "init", "-q" })
  -- with core.autocrlf (the default of Git for Windows) git writes line ends of its own
  local out =
    vim.fn.system({ "git", "-C", tmp, "-c", "core.autocrlf=false", "apply", "plan.patch" })
  eq({ 0, "" }, { vim.v.shell_error, out:gsub("[^\n]*warning[^\n]*\n", ""):match("error.*") or "" })
  for name, content in pairs(files) do
    eq(content[2], read_file(tmp .. "/" .. name), name)
  end
end)

print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
