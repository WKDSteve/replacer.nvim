---@module 'replacer.config'
--- Central configuration for replacer.
--- Responsibilities:
---   - Build the effective config with `lib.lua.config.new` (LUA-98)
---   - Expose `setup(opts)` for user init
---   - Expose `get()` to read the effective config (copy)
---   - Expose `resolve(partial)` to merge+validate ad-hoc overrides
---
--- Notes:
---   - `get()` returns a deep copy to avoid accidental mutation by callers.
---   - `engine` selects the picker UI ("fzf"|"telescope"|"auto").
---   - `search_engine` selects the match collector ("ripgrep"|"vimgrep"|"auto").
---     "auto" prefers ripgrep when the `rg` executable is available and falls
---     back to the native (vimgrep-style) scanner otherwise.
---   - Pure default values live in `replacer.config.DEFAULTS`; this module only
---     holds what a default value cannot say: the closed value sets, the
---     lenient spellings and the checks of single fields.

local M = {}

---@type RP_Config
local Defaults = require("replacer.config.DEFAULTS")

local lib_config = require("lib.lua.config")

---Accepted spellings of the two engine options, after lowercasing, dropping
---blanks and turning "-" into "_".
---@type table<string, table<string, string>>
local ALIASES = {
  engine = { fzf = "fzf", fzf_lua = "fzf", telescope = "telescope", auto = "auto" },
  search_engine = {
    ripgrep = "ripgrep",
    rg = "ripgrep",
    vimgrep = "vimgrep",
    native = "vimgrep",
    vim = "vimgrep",
    auto = "auto",
  },
}

---Whole numbers >= 0.
local WHOLE_NUMBERS =
  { "preview_context", "max_file_size", "history_max_entries", "checkpoint_max_entries" }

---Picker tables whose defaults are a map.
local PICKER_TABLES = { "fzf", "telescope" }

---Lists of non-empty strings.
local STRING_LISTS = { "file_types", "globs", "exclude" }

local SCHEMA = {
  engine = { "string", enum = { "fzf", "telescope", "auto" } },
  search_engine = { "string", enum = { "ripgrep", "vimgrep", "auto" } },
  progress_style = {
    "string",
    enum = { "auto", "notify", "statusline", "fidget", "float", "kit" },
  },
  preview_context = { "number", min = 0 },
  max_file_size = { "number", min = 0 },
  history_max_entries = { "number", min = 0 },
  checkpoint_max_entries = { "number", min = 0 },
  progress_throttle_ms = { "number", min = 0 },
  -- a boolean, or a table with the key(s) of the tree action
  tree = "boolean|table",
  -- open tables: what is in them is the picker's (or the user's) business
  hooks = { "table" },
  messages = { "table" },
  fzf = { "table" },
  telescope = { "table" },
}

---@internal
---Booleans also arrive as `1`/`0` and `"true"`/`"false"`.
---@param v any
---@return any  # the boolean, or `v` unchanged (the type check then reports it)
local function as_bool(v)
  if v == 1 or v == "1" or v == "true" then
    return true
  end
  if v == 0 or v == "0" or v == "false" then
    return false
  end
  return v
end

---@internal
---Rewrite the lenient spellings before the type check. Works on a private copy.
---@param opts table
---@param issues string[]
---@param defaults table  what `opts` is merged over
---@return table
local function normalize(opts, issues, defaults)
  for key, default in pairs(Defaults) do
    if type(default) == "boolean" and key ~= "tree" and opts[key] ~= nil then
      opts[key] = as_bool(opts[key])
    end
  end

  for key, aliases in pairs(ALIASES) do
    local v = opts[key]
    if type(v) == "string" then
      local spelling = v:lower():gsub("%s+", ""):gsub("%-", "_")
      opts[key] = aliases[spelling] or v
    end
  end
  if type(opts.progress_style) == "string" then
    local style = opts.progress_style:lower():gsub("%s+", "")
    opts.progress_style = style
  end

  -- What a limit deletes is gone: a value that is none (-1 is meant as "unlimited") must not end up as the default.
  local limit = opts.checkpoint_max_entries
  if limit == false then
    opts.checkpoint_max_entries = 0 -- no limit
  elseif limit ~= nil and (type(limit) ~= "number" or limit < 0 or limit ~= math.floor(limit)) then
    issues[#issues + 1] = ("option 'checkpoint_max_entries' must be a whole number >= 0 or false, got %s -- no checkpoint is deleted until it is corrected"):format(
      vim.inspect(limit)
    )
    opts.checkpoint_max_entries = 0
  end
  for _, key in ipairs(WHOLE_NUMBERS) do
    local v = opts[key]
    if v == math.huge then
      -- "no limit": the schema takes finite numbers only
      opts[key] = 2 ^ 53
    elseif type(v) == "number" and v ~= math.floor(v) then
      issues[#issues + 1] = ("option '%s' must be a whole number, got %s -- using the default"):format(
        key,
        tostring(v)
      )
      opts[key] = nil
    end
  end

  -- Not rejected like the whole numbers above: a fraction is floored.
  local throttle = opts.progress_throttle_ms
  if throttle == math.huge then
    -- "never redraw": the schema takes finite numbers only
    opts.progress_throttle_ms = 2 ^ 53
  elseif type(throttle) == "number" and throttle >= 0 then
    opts.progress_throttle_ms = math.floor(throttle)
  end

  -- "" means "not set".
  if opts.default_scope == "" then
    opts.default_scope = nil
  end
  if type(opts.keymaps) == "table" then
    for action, lhs in pairs(opts.keymaps) do
      if lhs == "" then
        opts.keymaps[action] = nil
      end
    end
  end

  -- A single string is a list of one; anything that is no string is dropped.
  for _, key in ipairs(STRING_LISTS) do
    local v = opts[key]
    if type(v) == "string" then
      opts[key] = v ~= "" and { v } or {}
    elseif type(v) == "table" then
      local out = {}
      for i = 1, #v do
        if type(v[i]) == "string" and v[i] ~= "" then
          out[#out + 1] = v[i]
        end
      end
      opts[key] = out
    end
  end

  -- The merge replaces a map by a list, but `fzf = { "max-perf" }` (a fzf-lua profile) only adds
  -- to the defaults.
  for _, key in ipairs(PICKER_TABLES) do
    local v = opts[key]
    if type(v) == "table" and v[1] ~= nil then
      opts[key] = vim.tbl_extend("keep", v, defaults[key])
    end
  end

  if type(opts.tree) == "table" then
    local key = opts.tree.key
    if key == nil or key == false or type(key) == "string" or type(key) == "table" then
      opts.tree = { key = key or nil }
    else
      issues[#issues + 1] = ("option 'tree.key' must be a key, a list of keys or false, got %s -- using the default"):format(
        type(key)
      )
      opts.tree = nil
    end
  end

  return opts
end

---@internal
---A config object over `defaults`.
---@param defaults table
local function new_store(defaults)
  if type(lib_config.new) ~= "function" then
    error(
      "replacer.nvim needs a newer lib.nvim (no lib.lua.config.new): update 'WKDSteve/lib.nvim'",
      0
    )
  end
  return lib_config.new(defaults, {
    name = "replacer",
    schema = SCHEMA,
    normalize = function(opts, issues)
      return normalize(opts, issues, defaults)
    end,
  })
end

local current_store

---@internal
---The store of `setup()`. Made on first use, not while this module loads: a second `require` of a
---module that failed to load only says "loop or previous error", not what is wrong.
local function store()
  current_store = current_store or new_store(Defaults)
  return current_store
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

--- Initialize/override configuration. Every call starts from the defaults.
---
--- Unknown keys and present-but-invalid values (ERR-50, ERR-22) are left out,
--- so the default applies; they are warned about here and kept for
--- `M.issues()`/`:checkhealth`.
--- @param opts RP_Config|table|nil
--- @return nil
function M.setup(opts)
  store().setup(opts)
  local issues = store().issues()
  if #issues > 0 then
    require("replacer.util.notify").warn("setup(): ignored config: " .. table.concat(issues, "; "))
  end
end

--- Get the current effective configuration (deep copy, read-only for callers).
--- @return RP_Config
function M.get()
  return store().snapshot()
end

--- What the last `setup()` had to reject or degrade, one human-readable line
--- each. Empty when everything was accepted. See `:checkhealth replacer`.
--- @return string[]
function M.issues()
  return store().issues()
end

--- Resolve a partial override against the current state (without mutating it).
--- Useful for per-run overrides (e.g., flags from :Replace). Nothing is
--- reported: the command layer's own override tables intentionally carry
--- non-RP_Config keys (`changed_only`, `also_rename_file`), which are dropped.
--- @param partial table|nil
--- @return RP_Config
function M.resolve(partial)
  local run = new_store(store().snapshot())
  run.setup(type(partial) == "table" and partial or {})
  return run.snapshot()
end

return M ---@type ReplacerConfigModule
