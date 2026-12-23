---@module 'replacer.completion'
---@brief `<Tab>` completion for the commands that are not composer verbs.
---@description
--- `:Replace` and `:Surround` are composer verbs and get their completion from the route they declare.
--- `:ReplaceRoot`, `:ReplaceBatch`, `:ReplaceFNames` and `:ReplaceSavePreset` parse their line themselves with the
--- same tokenizer and flags. They declare the same kind of route here, for `<Tab>` only: nothing of it is
--- validated or dispatched.

local M = {}

---Build the `complete` callback of a command from its positional arguments and flags.
---@param args table[]  composer ArgSpecs, in order
---@param flags table[] composer FlagSpecs
---@return fun(arg_lead: string, cmd_line: string, cursor_pos: integer): string[]
function M.make(args, flags)
  local callback
  return function(arg_lead, cmd_line, cursor_pos)
    if not callback then
      local root = require("lib.nvim.bindings.usercmd.composer.tree").build({
        { path = {}, args = args, flags = flags, run = function() end },
      })
      -- `true`: a quoted run is one token, as for `command.tokenize`
      callback = require("lib.nvim.bindings.usercmd.composer.complete").make(function()
        return root
      end, true)
    end
    return callback(arg_lead, cmd_line, cursor_pos)
  end
end

---The entries of `command.FLAGS` with these names, for a command that acts on a few of them only.
---@param names string[]
---@return table[]
function M.flags(names)
  local out = {}
  for _, flag in ipairs(require("replacer.command").FLAGS) do
    if vim.tbl_contains(names, flag.name) then
      out[#out + 1] = flag
    end
  end
  return out
end

return M
