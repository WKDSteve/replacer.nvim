-- Headless test: `--lsp` asks the server for the match in the unit the server counts in, without a deprecated call of
-- `vim.str_utfindex`, and with the form Neovim had up to 0.10 too.
-- Run:  nvim -l TESTS/lsp_rename_column_spec.lua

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
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function() end
local config, dispatch = require("replacer.config"), require("replacer.dispatch")

-- before `foo`: 8 bytes, 4 characters, 5 units of UTF-16
local LINE = "ü 😀 foo"
local path = vim.fn.tempname():gsub("\\", "/") .. ".txt"
vim.fn.writefile({ LINE }, path)
vim.fn.bufload(vim.fn.bufadd(path))

---@param encoding string
---@return integer|nil character  what the server was asked for
---@return string[] deprecated  the deprecated functions called on the way
local function asked_column(encoding)
  local character
  local client = {
    offset_encoding = encoding,
    supports_method = function()
      return true
    end,
    request = function(_, _, params, handler)
      character = params.position.character
      handler({ message = "no" }, nil)
      return true
    end,
  }
  local function clients()
    return { client }
  end
  local get_clients, get_active, deprecate =
    vim.lsp.get_clients, vim.lsp.get_active_clients, vim.deprecate
  local deprecated = {}
  vim.lsp.get_clients, vim.lsp.get_active_clients = clients, clients
  vim.deprecate = function(name)
    deprecated[#deprecated + 1] = tostring(name)
  end
  local cfg = config.resolve({
    lsp = true,
    confirm_all = false,
    confirm_wide_scope = false,
    checkpoint = false,
    write_changes = false,
  })
  local item = { id = 0, path = path, lnum = 1, col0 = 8, old = "foo", line = LINE }
  local done = false
  dispatch.dispatch({ old = "foo", new = "foo", all = true }, cfg, true, { item }, function()
    done = true
  end)
  vim.wait(3000, function()
    return done
  end, 10)
  vim.lsp.get_clients, vim.lsp.get_active_clients, vim.deprecate =
    get_clients, get_active, deprecate
  return character, deprecated
end

local WANT = { ["utf-8"] = 8, ["utf-16"] = 5, ["utf-32"] = 4 }

for encoding, want in pairs(WANT) do
  local got, deprecated = asked_column(encoding)
  check(encoding .. ": the column of the match", got == want, got)
  check(encoding .. ": no deprecated call", #deprecated == 0, deprecated)
end

-- Neovim 0.10: `str_utfindex(s, index)` answers with both counts and refuses a text as the index
local now = vim.str_utfindex
---@diagnostic disable-next-line: duplicate-set-field
vim.str_utfindex = function(s, index)
  assert(index == nil or type(index) == "number", "index: expected number")
  return now(s, "utf-32"), now(s, "utf-16")
end
for encoding, want in pairs(WANT) do
  local got = asked_column(encoding)
  check(encoding .. ": the same column on Neovim 0.10", got == want, got)
end
vim.str_utfindex = now

vim.fn.delete(path)
print(("\n%d passed, %d failed"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
