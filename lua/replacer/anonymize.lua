---@module 'replacer.anonymize'
---@brief `:[range]Anonymize`: replace what identifies someone by placeholders, in the buffer.
---@description
--- The rules are `lib.nvim.anonymize`: secrets, e-mail addresses and their domains, phone numbers, profile paths,
--- hosts, IP and MAC addresses. It finds shapes, not names: a person in running text stays, so read the result
--- before it goes out. Without a range the whole buffer; `u` takes it back. Nothing is written to a file.

local notify = require("replacer.util.notify")

local M = {}

---@param counts table<string, integer>
---@return string
local function summary(counts)
  local parts = {}
  for name, n in pairs(counts) do
    parts[#parts + 1] = ("%d %s"):format(n, (name:gsub("_", " ")))
  end
  table.sort(parts)
  return table.concat(parts, ", ")
end

---Anonymize the lines `first`..`last` (1-based, inclusive) of `buf`.
---@param buf integer
---@param first integer
---@param last integer
---@param opts? Lib.Anonymize.Opts
---@return table<string, integer>|nil counts  nil: the buffer cannot be changed
function M.lines(buf, first, last, opts)
  if not vim.bo[buf].modifiable or vim.bo[buf].readonly then
    return nil
  end
  local old = vim.api.nvim_buf_get_lines(buf, first - 1, last, false)
  local text, counts = require("lib.nvim.anonymize").redact(table.concat(old, "\n"), opts)
  if next(counts) then
    vim.api.nvim_buf_set_lines(buf, first - 1, last, false, vim.split(text, "\n", { plain = true }))
  end
  return counts
end

--- Register :[range]Anonymize [nolocations].
---@return nil
function M.register()
  -- said at registration, so an older lib.nvim names what it lacks instead of failing on use
  require("lib.nvim.anonymize")
  require("lib.nvim.bindings.usercmd").create("Anonymize", function(cmd)
    local arg = vim.trim(cmd.args or "")
    if arg ~= "" and arg ~= "nolocations" then
      notify.error("Anonymize: unknown argument '" .. arg .. "' (only 'nolocations')")
      return
    end
    local buf = vim.api.nvim_get_current_buf()
    local first, last = cmd.line1, cmd.line2
    if cmd.range == 0 then
      first, last = 1, vim.api.nvim_buf_line_count(buf)
    end
    local counts = M.lines(buf, first, last, { locations = arg ~= "nolocations" })
    if not counts then
      notify.error("Anonymize: the buffer cannot be changed")
    elseif not next(counts) then
      notify.info("Anonymize: nothing found (names in running text are never found)")
    else
      notify.info(
        "Anonymize: replaced "
          .. summary(counts)
          .. ". Names in running text are not found: read it over."
      )
    end
  end, {
    range = true,
    nargs = "?",
    complete = function()
      return { "nolocations" }
    end,
    desc = "Replace secrets, addresses, numbers, paths and hosts in the range (or buffer) by placeholders",
  })
end

return M
