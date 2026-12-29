---@module 'replacer.bindings.usrcmds'
---@brief Every user command replacer.nvim registers, and who owns it.
---@description
--- The command *specs* stay in the feature modules -- `:ReplaceUndo` cannot be
--- described without checkpoint.lua's snapshot model, and a spec kept away from
--- the code it drives is a spec that drifts. What lives here is the answer to
--- "which commands does this plugin create, and where does each one come from",
--- which used to exist only as a hand-maintained `pcall(require, ...)` ladder
--- inside `plugin/replacer.lua`.
---
--- `:ReplaceDebug` is deliberately absent: it is a developer tool that
--- `replacer.setup()` registers (through `replacer.debug`), not a command the
--- plugin needs at load.

local M = {}

---Which module registers which commands, in registration order.
---
---`needs_run` marks the modules whose `register()` takes the core `run`
---function -- they build a request and hand it to the same executor `:Replace`
---uses, rather than reimplementing the apply path.
---@type { module: string, commands: string[], needs_run: boolean }[]
M.REGISTRY = {
  { module = "replacer.command", commands = { "Replace", "Replacer" }, needs_run = true },
  { module = "replacer.surround", commands = { "Surround", "Wrap" }, needs_run = true },
  { module = "replacer.regex", commands = { "ReplaceEscape", "ReplaceTest" }, needs_run = false },
  { module = "replacer.root", commands = { "ReplaceRoot" }, needs_run = true },
  { module = "replacer.checkpoint", commands = { "ReplaceUndo" }, needs_run = false },
  { module = "replacer.history", commands = { "ReplaceHistory" }, needs_run = true },
  {
    module = "replacer.presets",
    commands = { "ReplacePreset", "ReplaceSavePreset" },
    needs_run = true,
  },
  { module = "replacer.batch", commands = { "ReplaceBatch" }, needs_run = true },
  { module = "replacer.fnames", commands = { "ReplaceFNames" }, needs_run = false },
  { module = "replacer.anonymize", commands = { "Anonymize" }, needs_run = false },
}

---@internal
---Why the module of some commands did not load or register, as one line.
---@param err any
---@return string
local function reason(err)
  local text = tostring(err)
  -- a plugin manager can update this plugin and leave lib.nvim behind
  local missing = text:match("module '(lib%.nvim[%w_.]*)'")
  if missing then
    return ("needs %s, which the installed lib.nvim does not have: update lib.nvim"):format(missing)
  end
  return (text:gsub("\n.*", ""))
end

---Register every command in `REGISTRY`.
---
---Both the `require` and the `register()` call are pcall'd: `register()` is
---itself a system boundary (it calls into lib.nvim's `composer.verb`/
---`usercmd.create` and into ui.nvim), so a throw from either step must not
---abort the whole loop -- one feature module failing to load or register
---must not cost the user every command after it, including `:Replace`
---itself. What is missing is said, with the reason: without that a command would
---just be unknown.
---@param run fun(request: table)  `replacer.run`
---@return string[] registered  Names of the commands that were created
function M.setup(run)
  local registered = {}

  for _, entry in ipairs(M.REGISTRY) do
    local ok, mod = pcall(require, entry.module)
    local err = not ok and mod or nil
    if ok and type(mod) == "table" and type(mod.register) == "function" then
      local ok_register, register_err = pcall(mod.register, entry.needs_run and run or nil)
      if not ok_register then
        err = register_err
      else
        for _, name in ipairs(entry.commands) do
          registered[#registered + 1] = name
        end
      end
    end
    if err ~= nil then
      local ok_notify, notify = pcall(require, "replacer.util.notify")
      if ok_notify then
        notify.warn(
          (":%s not available: %s"):format(table.concat(entry.commands, ", :"), reason(err))
        )
      end
    end
  end

  return registered
end

---Every command name this module can create, flattened -- for `:checkhealth`
---and the generated binding docs, neither of which should have to walk
---`REGISTRY` itself.
---@return string[]
function M.names()
  local out = {}
  for _, entry in ipairs(M.REGISTRY) do
    for _, name in ipairs(entry.commands) do
      out[#out + 1] = name
    end
  end
  return out
end

return M
