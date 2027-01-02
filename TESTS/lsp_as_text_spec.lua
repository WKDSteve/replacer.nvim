-- Headless test: `--lsp` says how many matches it replaced as text because no language server renamed them, once per run.
-- Run:  nvim -l TESTS/lsp_as_text_spec.lua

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
-- the checkpoints and the history of this test, not those of whoever runs it
local stdpath = vim.fn.stdpath
---@diagnostic disable-next-line: duplicate-set-field
vim.fn.stdpath = function(what)
  return what == "data" and tmp .. "/data" or stdpath(what)
end

local config, dispatch = require("replacer.config"), require("replacer.dispatch")

---@type { msg: string, level: integer|nil }[]
local said = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(msg, level)
  said[#said + 1] = { msg = tostring(msg), level = level }
end
---The messages that speak of a replace as text.
local function as_text()
  return vim.tbl_filter(function(one)
    return one.msg:find("as plain text", 1, true) ~= nil
  end, said)
end

local number = 0
---One file with a foo in each of two lines.
---@return string path, RP_Match[] items
local function file_with_two()
  number = number + 1
  local path = ("%s/f%d.txt"):format(tmp, number)
  vim.fn.writefile({ "foo = 1", "foo = 2" }, path)
  return path,
    {
      { id = 0, path = path, lnum = 1, col0 = 0, old = "foo", line = "foo = 1" },
      { id = 1, path = path, lnum = 2, col0 = 0, old = "foo", line = "foo = 2" },
    }
end

---A server that renames foo in the first `lines` lines of the file it is asked about.
---@param lines integer|nil  # nil: no server
local function serve(lines)
  vim.lsp.get_clients = function()
    return lines
        and {
          {
            offset_encoding = "utf-16",
            supports_method = function()
              return true
            end,
            request = function(_, _, params, handler)
              local edits = {}
              for l = 0, lines - 1 do
                edits[#edits + 1] = {
                  newText = params.newName,
                  range = {
                    start = { line = l, character = 0 },
                    ["end"] = { line = l, character = 3 },
                  },
                }
              end
              handler(nil, { changes = { [params.textDocument.uri] = edits } })
              return true
            end,
          },
        }
      or {}
  end
end

---@param opts? { lsp?: boolean, new?: string, quiet?: boolean, messages?: table<string, string>, before_apply?: fun(ctx: table): boolean }
local function run(items, opts)
  opts = opts or {}
  local cfg = config.resolve({
    lsp = opts.lsp ~= false,
    confirm_all = false,
    confirm_wide_scope = false,
    write_changes = true,
    quiet = opts.quiet,
    messages = opts.messages,
    hooks = { before_apply = opts.before_apply },
  })
  said = {}
  local ended = 0
  local request = { old = "foo", new = opts.new or "bar", all = true }
  dispatch.dispatch(request, cfg, false, items, function()
    ended = ended + 1
  end)
  vim.wait(3000, function()
    return ended > 0
  end, 10)
  return ended
end

local function lines_of(path)
  return table.concat(vim.fn.readfile(path), "|")
end

do
  local path, items = file_with_two()
  serve(nil)
  local ended = run(items)
  local found = as_text()
  check("no server: replaced as text", lines_of(path) == "bar = 1|bar = 2", lines_of(path))
  check(
    "no server: said once, with the number",
    #found == 1 and found[1].msg:find("2 spot(s)", 1, true),
    said
  )
  check("no server: as a warning", found[1] and found[1].level == vim.log.levels.WARN, found)
  check("no server: the run ends once", ended == 1, ended)
end
do
  local path, items = file_with_two()
  serve(1)
  run(items)
  local found = as_text()
  check(
    "one of two renamed: both are replaced",
    lines_of(path) == "bar = 1|bar = 2",
    lines_of(path)
  )
  check(
    "one of two renamed: only the other one is counted",
    #found == 1 and found[1].msg:find("1 spot(s)", 1, true),
    said
  )
end
do
  local path, items = file_with_two()
  serve(2)
  run(items)
  check(
    "all renamed: nothing is said",
    lines_of(path) == "bar = 1|bar = 2" and #as_text() == 0,
    said
  )
end
do
  local path, items = file_with_two()
  serve(nil)
  run(items, { lsp = false })
  check(
    "without --lsp: nothing is said",
    lines_of(path) == "bar = 1|bar = 2" and #as_text() == 0,
    said
  )
end
do
  local _, items = file_with_two()
  serve(2)
  run(items, { new = "two words" })
  check("a new text that is no name: no server is asked, and it is said", #as_text() == 1, said)
end
do
  local path, items = file_with_two()
  serve(nil)
  vim.fn.writefile({ "other", "other" }, path) -- changed since the search: nothing is replaced
  run(items)
  check(
    "nothing replaced: nothing is said",
    lines_of(path) == "other|other" and #as_text() == 0,
    said
  )
end
do
  local _, items = file_with_two()
  serve(nil)
  run(items, { quiet = true, messages = { lsp_as_text = "%d as plain text!" } })
  local found = as_text()
  check(
    "quiet does not hide it, and its text can be set",
    #found == 1 and found[1].msg:find("2 as plain text!", 1, true),
    said
  )
end

do -- an answer that is no edit, for matches a hook then keeps out: they do not hide the ones that were replaced
  local refused, items = file_with_two()
  local path, others = file_with_two()
  vim.list_extend(items, others)
  vim.lsp.get_clients = function(filter)
    local name = vim.api.nvim_buf_get_name(filter.bufnr):gsub("\\", "/")
    return vim.fs.basename(name) == vim.fs.basename(refused)
        and {
          {
            offset_encoding = "utf-16",
            supports_method = function()
              return true
            end,
            request = function(_, _, _, handler)
              handler(nil, "no edit")
              return true
            end,
          },
        }
      or {}
  end
  run(items, {
    before_apply = function(ctx)
      return vim.fs.basename(ctx.path) ~= vim.fs.basename(refused)
    end,
  })
  local found = as_text()
  check(
    "unreadable answers that were not replaced do not hide the others",
    lines_of(path) == "bar = 1|bar = 2" and #found == 1 and found[1].msg:find("2 spot(s)", 1, true),
    said
  )
end

-- several applies of one run (a picker applies what was marked, and is opened again)
do
  local path, items = file_with_two()
  serve(nil)
  local picker = require("replacer.pickers.telescope")
  local engine = require("replacer.pickers.engine")
  local real_run, real_resolve = picker.run, engine.resolve
  engine.resolve = function()
    return "telescope"
  end
  local between
  ---@diagnostic disable-next-line: duplicate-set-field
  picker.run = function(pick_items, new, _, apply_func, state)
    apply_func({ pick_items[1] }, new, true)
    apply_func({ pick_items[2] }, new, true)
    between = #as_text()
    state.on_close()
  end
  said = {}
  local cfg = config.resolve({ lsp = true, write_changes = true })
  dispatch.dispatch({ old = "foo", new = "bar" }, cfg, false, items, function() end)
  picker.run, engine.resolve = real_run, real_resolve
  local found = as_text()
  check(
    "two applies of one run: both replaced",
    lines_of(path) == "bar = 1|bar = 2",
    lines_of(path)
  )
  check("two applies of one run: not said in between", between == 0, between)
  check(
    "two applies of one run: said once, for both",
    #found == 1 and found[1].msg:find("2 spot(s)", 1, true),
    said
  )
end

vim.fn.delete(tmp, "rf")
print(("%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
