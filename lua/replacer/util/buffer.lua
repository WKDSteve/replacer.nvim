---@module 'replacer.util.buffer'
---@brief Find the buffer of a file by its exact path.
---@description
--- `vim.fn.bufnr()` treats its argument as a |file-pattern|, not a literal
--- path: `[`, `*`, `?` are special there, and it also substring-matches. A
--- directory then answers with the one open buffer below it, and `a.txt` with
--- an open `a.txt.bak`. `bufexists()` takes the name literally and, like
--- `:edit`, also knows the file behind it: below a linked directory (`/var` on
--- macOS) the buffer carries another name than the path a search reports.

local M = {}

---@param path string
---@return integer bufnr  # -1 if no buffer holds exactly this file
function M.exact(path)
  if vim.fn.bufexists(path) == 0 then
    return -1
  end
  -- no buffer is created here: `bufadd()` answers with the one that exists
  return vim.fn.bufadd(path)
end

return M
