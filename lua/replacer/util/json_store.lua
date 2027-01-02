---@module 'replacer.util.json_store'
--- One JSON file that is read and rewritten as a whole (history.json, presets.json).
---
--- A file that does not decode is not the same as no file: every save rewrites the whole file, so reading it as empty
--- would silently replace it with one new entry, and everything stored before would be gone. Its bytes are copied
--- aside first, and where that is not possible it stays as it is.

local notify = require("replacer.util.notify")
local may_replace = require("replacer.util.may_replace")

---@class RP_JsonStore
---@field load fun(): table, string|nil  the data, {} when there is none; err when the file is there but cannot be read
---@field save fun(data: table): boolean

---@class RP_JsonStoreSpec
---@field name string  what the file holds, as the messages name it ("history", "presets")
---@field path fun(): string  asked on every access: stdpath("data") is not fixed at load time
---@field valid fun(data: any): boolean  whether decoded content is a file of this kind

---@param spec RP_JsonStoreSpec
---@return RP_JsonStore
return function(spec)
  ---@param raw string
  ---@return boolean
  local function is_stored(raw)
    -- `load` reads through `readfile`, which drops a BOM
    local ok, data = pcall(vim.json.decode, (raw:gsub("^\239\187\191", "")))
    return ok and spec.valid(data)
  end

  local store = {}

  --- Never errors; {} on any read or parse failure (e.g. first run, no file yet).
  function store.load()
    local path = spec.path()
    local ok, lines = pcall(vim.fn.readfile, path)
    if not ok then
      local stat, _, code = (vim.uv or vim.loop).fs_stat(path)
      if stat or code ~= "ENOENT" then
        -- not "empty": whoever rewrites the file has to leave it alone
        return {}, tostring(lines)
      end
      return {}
    end
    if type(lines) ~= "table" or #lines == 0 then
      return {}
    end
    local ok_json, data = pcall(vim.json.decode, table.concat(lines, "\n"))
    if not ok_json or not spec.valid(data) then
      local _, backup, kerr = may_replace(path, is_stored)
      if backup then
        notify.warn(("%s file is corrupt, original kept at %s"):format(spec.name, backup))
      elseif kerr then
        notify.warn(("%s file is corrupt and is not overwritten: %s"):format(spec.name, kerr))
      end
      return {}
    end
    return data
  end

  function store.save(data)
    local path = spec.path()
    -- a file that does not decode (or cannot be read) is only replaced once its bytes are kept
    local safe, _, kerr = may_replace(path, is_stored)
    if not safe then
      notify.error(("%s not saved, %s stays as it is: %s"):format(spec.name, path, tostring(kerr)))
      return false
    end
    local written, werr = require("lib.nvim.fs.write.to_file")(path, vim.json.encode(data))
    if not written then
      notify.error(("%s not saved: %s"):format(spec.name, tostring(werr)))
      return false
    end
    return true
  end

  return store
end
