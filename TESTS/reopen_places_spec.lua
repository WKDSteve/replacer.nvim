-- Headless test: after "apply this one, reopen with the rest" the remaining matches are where their text is now. The
-- replacement moves what stands behind it on the line, and the lines below when it has a newline. With the old places
-- the next apply was skipped as "changed content", or hit other text that happened to stand there ("x" -> "xx" in
-- "xxx": the second apply wrote into the first replacement).
-- fzf-lua is a stand-in here, the apply is the real one.
-- Run:  nvim -l TESTS/reopen_places_spec.lua

vim.opt.runtimepath:append(vim.fn.getcwd())

local this_file = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
local dir = this_file:match("^(.*)/[^/]+$") or "."
for _, dep in ipairs({ "resolve_lib_nvim", "resolve_ui_nvim" }) do
  if not dofile(dir .. "/" .. dep .. ".lua")() then
    print("FAIL  cannot locate a runtime dependency of replacer.nvim (" .. dep .. ").")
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
    print("FAIL  " .. name .. (extra and ("  -> " .. vim.inspect(extra)) or ""))
  end
end

local shown ---@type { source: string[], opts: table }|nil
package.loaded["fzf-lua"] = {
  fzf_exec = function(source, opts)
    shown = { source = source, opts = opts }
  end,
}

local apply = require("replacer.apply")
local picker = require("replacer.pickers.fzf")
local config = require("replacer.config")
local rg = require("replacer.rg")

--- Apply the rows of the picker one by one with the reopen key, always the first row, until none is left.
local function one_by_one(lines, old, new)
  local file = vim.fn.tempname()
  vim.fn.writefile(lines, file)
  local cfg = config.resolve({ search_engine = "vimgrep" })
  local items = rg.collect(old, { file }, cfg)

  local function apply_func(chosen, replacement, write, on_result)
    local files, spots = apply.apply_matches(chosen, old, replacement, write, cfg)
    if on_result then
      on_result(files, spots)
    end
  end

  shown = nil
  picker.run(old, items, new, cfg, apply_func, {})
  for _ = 1, #items do
    local now = shown
    if not now then
      break
    end
    shown = nil
    local row = now.source[1]
    now.opts.actions["ctrl-r"].fn({ row })
    now.opts.actions.default({ row }, {})
    vim.wait(200, function()
      return shown ~= nil
    end)
  end
  return vim.fn.readfile(file)
end

local function case(name, lines, old, new, want)
  local got = one_by_one(lines, old, new)
  check(name, vim.deep_equal(got, want), got)
end

case("a longer replacement, three on a line", { "a a a" }, "a", "bb", { "bb bb bb" })
case("a shorter replacement, three on a line", { "aaa-aaa-aaa" }, "aaa", "b", { "b-b-b" })
case("the replacement holds the pattern", { "ab ab" }, "ab", "ab1ab", { "ab1ab ab1ab" })
case("other lines stay where they are", { "a", "a a" }, "a", "cc", { "cc", "cc cc" })

-- a replacement with a newline (reachable through the Lua API and :ReplaceBatch with JSON pairs)
case("a replacement of two lines", { "a a", "a" }, "a", "1\n2", { "1", "2 1", "2", "1", "2" })

print(("\n%d passed, %d failed"):format(pass, fail))
if fail > 0 then
  vim.cmd("cquit 1")
end
