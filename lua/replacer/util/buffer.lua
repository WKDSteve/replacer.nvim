---@module 'replacer.util.buffer'
---@brief Find the buffer of a file by its exact path.
---@description
--- `vim.fn.bufnr()` treats its argument as a |file-pattern|, not a literal
--- path: `[`, `*`, `?` are special there, and it also substring-matches. A
--- directory then answers with the one open buffer below it, and `a.txt` with
--- an open `a.txt.bak`. Comparing full names is the literal equivalent.

local M = {}

local IS_WIN = vim.fn.has("win32") == 1

---@param path string
---@return string
local function key(path)
  local normalized = path:gsub("\\", "/")
  return IS_WIN and normalized:lower() or path
end

---@param path string
---@return integer bufnr  # -1 if no buffer has exactly this name
function M.exact(path)
  local wanted = key(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if key(vim.api.nvim_buf_get_name(b)) == wanted then
      return b
    end
  end
  return -1
end

return M
