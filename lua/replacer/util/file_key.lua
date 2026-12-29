---@module 'replacer.util.file_key'
--- Whether two spellings of a path are one file. Neovim resolves a linked folder in the name of a buffer; a path that was
--- typed, stored in the history or sent by a language server still goes through the link. Names are compared resolved.
--- A file on a share is not looked at again: there only the spelling counts.

local M = {}

--- What tells the file `name` apart from every other one, nil when it is not to be looked at.
---@param name string
---@return string|nil
function M.of(name)
  if vim.fn.has("win32") == 1 then
    name = name:gsub("\\", "/")
  elseif name:find("\\", 1, true) then
    return nil -- part of the name here, a separator for normkey
  end
  if name == "" or name:find("^//") or name:find("^%a[%w+.-]+:") then
    return nil
  end
  return require("lib.nvim.fs.normkey")(name)
end

--- `of` for a table index: the spelling where the file is not to be looked at.
---@param name string
---@return string
function M.id(name)
  return M.of(name) or vim.fs.normalize(name, { expand_env = false })
end

--- Remember the file `name` as it is now. The returned function says whether a path is that file, also when the file is
--- gone by then: the folder alone is enough, where a link to a file could not be followed any more.
---@param name string
---@return fun(path: string): boolean
function M.same_as(name)
  local function spelled(path)
    return vim.fs.normalize(path, { expand_env = false })
  end
  local function in_folder(path)
    local folder = M.of(path) and M.of(vim.fs.dirname(path))
    return folder and folder .. "/" .. vim.fs.basename(path)
  end
  local text, file, entry = spelled(name), M.of(name), in_folder(name)
  return function(path)
    if name == "" then
      return false
    end
    return spelled(path) == text
      or (file ~= nil and M.of(path) == file)
      or (entry ~= nil and in_folder(path) == entry)
  end
end

return M
