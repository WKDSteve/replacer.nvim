---@module 'replacer.asked'
--- What a scope meant when a question was opened. A list or a confirmation stays open while another window is entered,
--- and "%", "root", "cwd" or a relative path mean where it was asked, not where it is answered.

local notify = require("replacer.util.notify")

local M = {}

--- Remember the current buffer and directory. The returned function resolves a scope as of now, whenever it is called;
--- nil and the reason when the scope is a buffer that is not the same any more.
---@return fun(scope: string): { roots: string[], single_file: boolean }|nil resolved, string|nil why_not
function M.here()
  local api = vim.api
  local buf, cwd = api.nvim_get_current_buf(), vim.fn.getcwd()
  local name, tick = api.nvim_buf_get_name(buf), api.nvim_buf_get_changedtick(buf)
  local GONE = "the buffer it was asked for was closed or renamed"

  return function(scope)
    local there = api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == name
    local kind = scope:lower()
    local roots, single_file
    if kind == "%" or kind == "buf" then
      if not there then
        return nil, GONE
      end
      if name == "" then
        notify.error("the buffer it was asked for has no file path")
      end
      roots, single_file = { name ~= "" and name or nil }, true
    elseif kind == "cwd" then
      roots, single_file = { cwd }, false
    elseif kind == "root" then
      local best = require("replacer.root").detect_best(name ~= "" and vim.fs.dirname(name) or cwd)
      if not best then
        notify.warn(
          "no project root markers found (.git, package.json, go.mod, …) — using the cwd"
        )
      end
      roots, single_file = { best or cwd }, false
    else
      local path = require("lib.nvim.cross.fs.expand_path")(scope)
      if not path:find("^[/\\]") and not path:find("^%a:[/\\]") then
        path = path == "." and cwd or cwd .. "/" .. path
      end
      path = vim.fn.simplify(vim.fn.fnamemodify(path, ":p"))
      -- the file as the buffer calls it: on Windows the separators may differ
      if
        name ~= ""
        and vim.fs.normalize(path, { expand_env = false })
          == vim.fs.normalize(name, { expand_env = false })
      then
        path = name
      end
      roots, single_file = { path }, vim.fn.isdirectory(path) == 0
    end
    if single_file and roots[1] == name then
      if not there then
        return nil, GONE
      end
      if api.nvim_buf_get_changedtick(buf) ~= tick then
        return nil, "the buffer was changed since it was asked for"
      end
    end
    return { roots = roots, single_file = single_file }, nil
  end
end

return M
