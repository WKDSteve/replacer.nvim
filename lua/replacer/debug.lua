---@module 'replacer.debug'
--- Debug utilities for troubleshooting replacer issues.
--- Usage: :ReplaceDebug {on|off|status|inspect|analyze <line> <pattern>}
---
--- `on`/`off` only set a flag that `status` reports: no other module reads it,
--- so they do not change what a `:Replace` run prints.

local notify = require("replacer.util.notify")
local usercmd = require("lib.nvim.bindings.usercmd")

local M = {}

---@type boolean
local debug_enabled = false

--- Enable debug mode
function M.enable()
  debug_enabled = true
  notify.info("Debug mode ENABLED")
end

--- Disable debug mode
function M.disable()
  debug_enabled = false
  notify.info("Debug mode DISABLED")
end

--- Get debug status
function M.status()
  notify.info(string.format("Debug: %s", debug_enabled and "ON" or "OFF"))
  return debug_enabled
end

--- Inspect current buffer for debugging
function M.inspect_buffer()
  local bufnr = vim.api.nvim_get_current_buf()
  local path = vim.api.nvim_buf_get_name(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

  local info = {
    bufnr = bufnr,
    path = path,
    line_count = #lines,
    modified = vim.bo[bufnr].modified,
    filetype = vim.bo[bufnr].filetype,
    encoding = vim.bo[bufnr].fileencoding or "utf-8",
  }

  local out = vim.split(vim.inspect(info), "\n", { plain = true })
  out[#out + 1] = ""
  out[#out + 1] = "First 5 lines (with byte lengths):"
  for i = 1, math.min(5, #lines) do
    local line = lines[i]
    out[#out + 1] =
      string.format("Line %d: len=%d bytes, %d chars: '%s'", i, #line, vim.fn.strchars(line), line)
  end

  require("lib.nvim.output.viewer").show_lines("Buffer Inspection", out)
end

---@internal
--- Byte index -> character index, across the signature change in 0.11.
---
--- `vim.str_utfindex`'s second argument was the byte index up to 0.10 and is
--- the encoding since 0.11. Neovim before 0.11 is unsupported, but this probes
--- rather than picks -- and the old form is what `:ReplaceDebug`'s line
--- analysis used, which means it raised on every current build.
---@param str string
---@param byte_index integer
---@return integer # character index, or -1 when it cannot be determined
local function char_index(str, byte_index)
  local ok, idx = pcall(vim.str_utfindex, str, "utf-32", byte_index, false)
  if ok and type(idx) == "number" then
    return idx
  end
  ---@diagnostic disable-next-line: param-type-mismatch, missing-parameter
  ok, idx = pcall(vim.str_utfindex, str, byte_index)
  if ok and type(idx) == "number" then
    return idx
  end
  return -1
end

--- Analyze specific line for match issues
---@param lnum integer 1-based line number
---@param pattern string Pattern to find
function M.analyze_line(lnum, pattern)
  local bufnr = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)
  if not lines or #lines == 0 then
    notify.error("Line not found")
    return
  end

  local line = lines[1]
  local out = {
    string.format("Pattern: '%s'", pattern),
    string.format("Line: '%s'", line),
    string.format("Byte length: %d", #line),
    string.format("Char length: %d", vim.fn.strchars(line)),
    "",
    "Occurrences:",
  }

  -- Find all occurrences
  local pos = 1
  local count = 0
  while true do
    -- find() returns both bounds or neither; guarding only `s` leaves `e`
    -- optional for every read below it.
    local s, e = line:find(pattern, pos, true)
    if not s or not e then
      break
    end
    count = count + 1

    local matched = line:sub(s, e)
    out[#out + 1] = string.format(
      "  #%d: bytes [%d:%d] chars [%d:%d] text='%s'",
      count,
      s - 1,
      e - 1, -- 0-based byte offsets
      char_index(line, s - 1),
      char_index(line, e),
      matched
    )

    pos = e + 1
    if pos > #line then
      break
    end
  end

  if count == 0 then
    out[#out + 1] = "  No occurrences found"
  end

  require("lib.nvim.output.viewer").show_lines(("Analyzing line %d"):format(lnum), out)
end

--- Register debug command
function M.register_command()
  usercmd.create("ReplaceDebug", function(opts)
    local arg = opts.args or ""
    local cmd = arg:lower()

    if cmd == "on" or cmd == "enable" then
      M.enable()
    elseif cmd == "off" or cmd == "disable" then
      M.disable()
    elseif cmd == "status" then
      M.status()
    elseif cmd == "inspect" then
      M.inspect_buffer()
    elseif cmd:match("^analyze%s+") then
      -- PRIN-25: `cmd` is case-folded for verb dispatch above; the search
      -- pattern payload must come from the ORIGINAL `arg` so an uppercase
      -- identifier isn't silently lowercased before reaching the literal,
      -- case-sensitive line:find() in analyze_line.
      local lnum, pattern = arg:match("^%S+%s+(%d+)%s+(.+)$")
      local _lnum = tonumber(lnum)
      if _lnum and pattern then
        M.analyze_line(_lnum, pattern)
      else
        notify.error("Usage: :ReplaceDebug analyze <line> <pattern>")
      end
    else
      notify.info("Usage: :ReplaceDebug {on|off|status|inspect|analyze <line> <pattern>}")
    end
  end, {
    nargs = "*",
    complete = function()
      return { "on", "off", "status", "inspect", "analyze" }
    end,
    desc = "Inspect the buffer or analyze a line for replacer (on/off only set the flag status shows)",
  })
end

return M
