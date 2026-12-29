-- TESTS/own_dirs.lua -- points Neovim's data, state, cache and config folders at throwaway ones.
--
-- replacer keeps history.json, presets.json and the checkpoints below stdpath("data"). A script that is started
-- directly (`nvim -l TESTS/<suite>.lua`) would write them into the folders of whoever runs it; only scripts/test.sh
-- has a sandbox around it. stdpath() reads the environment at every call, so this has to run before replacer asks
-- for a path. The folders are below Neovim's own temp directory, which goes when the process ends. A child
-- process inherits them.
--
-- Loaded with `dofile`: by resolve_lib_nvim.lua (so by nearly every script) and by the scripts that do without
-- it. Loading it again changes nothing. spec_coverage.lua fails when a script loads replacer without it.

local KEY = "TESTS.own_dirs"
if package.loaded[KEY] then
  return package.loaded[KEY]
end

---@class RP_TestOwnDirs
---@field data string  The data folder from before: a plugin manager's checkouts are looked up there.
---@field root string  The folder that holds the throwaway ones.
local M = {
  data = vim.fs.normalize(vim.fn.stdpath("data")),
  root = vim.fs.normalize(vim.fn.tempname()),
}

for _, name in ipairs({ "data", "state", "cache", "config" }) do
  local dir = M.root .. "/" .. name
  vim.fn.mkdir(dir, "p")
  vim.env["XDG_" .. name:upper() .. "_HOME"] = dir
end

package.loaded[KEY] = M
return M
