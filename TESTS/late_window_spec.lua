-- Headless test: the delimiter prompt of :Surround stays open while another
-- window is entered. Its answer is about the buffer and the lines it was asked
-- for, and the focus stays where the user has gone to.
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

vim.fn.delete(root, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
