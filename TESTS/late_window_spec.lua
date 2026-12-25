-- Headless test: the delimiter prompt of :Surround and the list of
-- :ReplaceHistory stay open while another window is entered. The answer is about
-- the buffer and the lines it was asked for, and the focus stays where the user
-- has gone to.
-- Run:  nvim -l TESTS/late_window_spec.lua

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
require("replacer").setup({ confirm_all = false })
require("replacer.surround").register(require("replacer").run)

-- `kit.input` as :Surround sees it: the answer comes when `submit` is called
local submit
require("ui.kit").input = function(o)
  submit = o.on_submit
end
local said = {}
vim.notify = function(msg)
  said[#said + 1] = tostring(msg)
end

local root = vim.fn.tempname():gsub("\\", "/")
vim.fn.mkdir(root, "p")
-- A run whose scope is the current directory must never find this repository.
vim.cmd.cd(vim.fn.fnameescape(root))

local a, b
local function fresh()
  vim.cmd("silent! only!")
  local tmp = root .. "/" .. #vim.fn.readdir(root)
  vim.fn.mkdir(tmp, "p")
  a, b, said, submit = {}, {}, {}, nil
  for t, name in pairs({ [a] = "a", [b] = "b" }) do
    t.path = tmp .. "/" .. name .. ".txt"
    vim.fn.writefile({ "foo 1", "foo 2" }, t.path)
  end
  vim.cmd.edit(vim.fn.fnameescape(b.path))
  b.win, b.buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  vim.cmd.split(vim.fn.fnameescape(a.path))
  a.win, a.buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
end

---Ask in `a`, go to `b`, answer there.
local function detour(cmd, before)
  local over = false
  local group = api.nvim_create_augroup("late_window_spec", { clear = true })
  api.nvim_create_autocmd("User", {
    group = group,
    pattern = "ReplacerDone",
    callback = function()
      over = true
    end,
  })
  vim.cmd(cmd)
  api.nvim_set_current_win(b.win)
  if before then
    before()
  end
  submit("*")
  vim.wait(before and 300 or 5000, function()
    return over
  end, 10)
end

local function text(t)
  return table.concat(vim.fn.readfile(t.path), "|")
end

local function other_is_untouched(what)
  check(what .. ": the other file", text(b) == "foo 1|foo 2", text(b))
  check(what .. ": the focus stays", api.nvim_get_current_win() == b.win)
end

for cmd, want in pairs({
  ["2Surround! foo"] = "foo 1|*foo* 2",
  ["Surround! foo"] = "*foo* 1|*foo* 2",
}) do
  fresh()
  detour(cmd)
  check(cmd .. ": the asked file", text(a) == want, text(a))
  other_is_untouched(cmd)

  -- the window is gone, the buffer is not
  fresh()
  vim.o.hidden = true
  detour(cmd, function()
    api.nvim_win_close(a.win, true)
  end)
  vim.wait(5000, function()
    return text(a) == want
  end, 10)
  check(cmd .. ", window closed: the asked file", text(a) == want, text(a))
  other_is_untouched(cmd .. ", window closed")

  fresh()
  detour(cmd, function()
    api.nvim_buf_delete(a.buf, { force = true })
  end)
  check(cmd .. ", buffer gone: nothing replaced", text(a) == "foo 1|foo 2", text(a))
  check(
    cmd .. ", buffer gone: said, with the answer",
    table.concat(said, "|"):find("delimiter: *", 1, true) ~= nil,
    said
  )
  other_is_untouched(cmd .. ", buffer gone")
end

-- a line above the selected one: line 2 is another line now
fresh()
detour("2Surround! foo", function()
  api.nvim_buf_set_lines(a.buf, 0, 0, false, { "foo 0" })
  api.nvim_buf_call(a.buf, function()
    vim.cmd("silent write")
  end)
end)
check("lines moved: nothing replaced", text(a) == "foo 0|foo 1|foo 2", text(a))
check("lines moved: said", table.concat(said, "|"):find("was changed", 1, true) ~= nil, said)
other_is_untouched("lines moved")

-- ── :ReplaceHistory ───────────────────────────────────────────────────────────
-- `kit.select` as it sees it: the pick comes when `submit` is called
require("ui.kit").select = function(o)
  submit = function()
    o.on_select(o.items[1], 1)
  end
end
local history = require("replacer.history")
history.register(require("replacer").run)
local OLD, NEW = "foo 1|foo 2", "bar 1|bar 2"

---Repeat a run from the list that was opened in `a`, and is answered in `b`.
---@param entry { scope: string|fun(): string, line_range?: integer[] }
---@param before? fun()
---@param own_dir? boolean `a` is a file in a directory of its own, which is the one of its window
local function repeat_run(entry, before, own_dir)
  fresh()
  if own_dir then
    local sub = vim.fs.dirname(a.path) .. "/sub"
    vim.fn.mkdir(sub)
    a.path = sub .. "/c.txt"
    vim.fn.writefile({ "foo 1", "foo 2" }, a.path)
    vim.cmd.lcd(vim.fn.fnameescape(sub))
  end
  local scope = type(entry.scope) == "function" and entry.scope() or entry.scope
  history.load = function()
    return {
      {
        timestamp = 0,
        old = "foo",
        new = "bar",
        scope = scope,
        all = true,
        line_range = entry.line_range,
      },
    }
  end
  detour("ReplaceHistory", before)
end

local function close_a()
  api.nvim_win_close(a.win, true)
end

---@param what string
---@param pattern string what is said
local function nothing_done(what, pattern)
  check(what .. ": nothing replaced", text(a) == OLD, text(a))
  local all = table.concat(said, "|")
  check(what .. ": said, with the run", all:find(pattern) and all:find("foo -> bar", 1, true), said)
  other_is_untouched(what)
end

local function path_of_a()
  return a.path
end
for name, scope in pairs({ ["%"] = "%", buf = "buf", default = "", path = path_of_a }) do
  local what = "history, scope " .. name
  repeat_run({ scope = scope })
  check(what .. ": the asked file", text(a) == NEW, text(a))
  other_is_untouched(what)

  repeat_run({ scope = scope }, close_a)
  check(what .. ", window closed: the asked file", text(a) == NEW, text(a))
  other_is_untouched(what .. ", window closed")

  repeat_run({ scope = scope }, function()
    api.nvim_buf_delete(a.buf, { force = true })
  end)
  nothing_done(what .. ", buffer gone", "closed or renamed")

  if name ~= "path" then -- the path is still the one of the file
    repeat_run({ scope = scope }, function()
      api.nvim_buf_set_name(a.buf, a.path .. ".new")
    end)
    nothing_done(what .. ", buffer renamed", "closed or renamed")
  end

  repeat_run({ scope = scope }, function()
    api.nvim_buf_set_lines(a.buf, 0, 0, false, { "foo 0" })
  end)
  nothing_done(what .. ", buffer changed", "was changed")
end
repeat_run({
  scope = function()
    return "./" .. vim.fs.basename(vim.fs.dirname(a.path)) .. "/a.txt"
  end,
}, function()
  api.nvim_buf_set_lines(a.buf, 0, 0, false, { "foo 0" })
end)
nothing_done("history, a relative path of the changed buffer", "was changed")

repeat_run({ scope = "%", line_range = { 2, 2 } })
check("history, line 2: of the asked file", text(a) == "foo 1|bar 2", text(a))
other_is_untouched("history, line 2")

-- a scope that is not the buffer: what became of the buffer does not matter
repeat_run({
  scope = function()
    return vim.fs.dirname(a.path)
  end,
}, function()
  api.nvim_buf_delete(a.buf, { force = true })
end)
vim.wait(5000, function()
  return text(a) == NEW and text(b) == NEW
end, 10)
check("history, a folder: all its files", text(a) == NEW and text(b) == NEW, { text(a), text(b) })

-- the project of the asked file, also when its buffer is gone
for _, gone in ipairs({ false, true }) do
  local what = "history, scope root" .. (gone and ", buffer gone" or "")
  repeat_run({
    scope = function()
      vim.fn.mkdir(vim.fs.dirname(a.path) .. "/.git")
      return "root"
    end,
  }, function()
    if gone then
      api.nvim_buf_delete(a.buf, { force = true })
    end
  end, true)
  check(what .. ": its project", text(a) == NEW, text(a))
  other_is_untouched(what)
end

-- a directory of the window it was asked in
for _, scope in ipairs({ "cwd", ".", "c.txt" }) do
  local what = "history, scope " .. scope
  repeat_run({ scope = scope }, nil, true)
  check(what .. ": there", text(a) == NEW, text(a))
  other_is_untouched(what)
  repeat_run({ scope = scope }, close_a, true)
  check(what .. ", window closed: there", text(a) == NEW, text(a))
  other_is_untouched(what .. ", window closed")
end

-- ── :ReplaceBatch ─────────────────────────────────────────────────────────────
require("replacer.batch").register(require("replacer").run)
require("ui.kit.confirm").open = function(o)
  submit = function()
    o.on_answer(true)
  end
end

---Two pairs for the current file; `ask`: with the confirmation, answered in `b`.
---@param ask boolean
---@param before? fun()
local function batch(ask, before)
  require("replacer").setup({ confirm_all = ask })
  fresh()
  vim.fn.setreg('"', "foo 1 => one\nfoo 2 => two")
  if ask then
    detour("ReplaceBatch unnamed", before)
  else
    vim.cmd("ReplaceBatch unnamed")
    api.nvim_set_current_win(b.win)
  end
  vim.wait(before and 300 or 5000, function()
    return text(a) == "one|two" or text(b) == "one|two"
  end, 10)
end

for _, ask in ipairs({ true, false }) do
  local what = ask and "batch, confirmed elsewhere" or "batch, window left while it runs"
  batch(ask)
  check(what .. ": every pair in the asked file", text(a) == "one|two", { text(a), said })
  other_is_untouched(what)
end
for what, before in pairs({
  ["gone"] = function()
    api.nvim_buf_delete(a.buf, { force = true })
  end,
  ["changed"] = function()
    api.nvim_buf_set_lines(a.buf, 0, 0, false, { "foo 1" })
  end,
}) do
  batch(true, before)
  what = "batch, buffer " .. what
  check(what .. ": nothing replaced", text(a) == OLD, text(a))
  check(what .. ": said", table.concat(said, "|"):find("nothing replaced") ~= nil, said)
  other_is_untouched(what)
end

vim.fn.delete(root, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
