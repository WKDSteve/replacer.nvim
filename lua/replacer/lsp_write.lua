---@module 'replacer.lsp_write'
--- What `--lsp` does with the files a language server renames in, so that they get the same treatment as the files of a
--- text replace: `safe_mode` and the `before_apply` hook are asked first, a checkpoint holds them as they were, and they
--- are written afterwards. The server also names files the search did not look at; they are no exception.

local notify = require("replacer.util.notify")

local M = {}

---@class RP_LspFile
---@field key string        # what tells the file apart, however it is spelled
---@field path string       # as the search spelled it, else the name of its buffer
---@field bufnr integer
---@field spots integer     # how many edits the server makes in it
---@field matches RP_Match[] # those of the search that lie in it, may be empty
---@field unfit boolean|nil  # the server's answer cannot be applied to it
---@field operated boolean|nil # the server creates, renames or deletes it
---@field fits fun(): boolean # loads it; false: it does not hold the text the edit was made for

---@internal
--- The files as they are shown to the user: the first five, relative to the current folder.
---@param files { path: string }[]
---@return string
function M.names(files)
  local shown, seen, count = {}, {}, 0
  for _, file in ipairs(files) do
    if not seen[file.path] then
      seen[file.path] = true
      count = count + 1
      if count <= 5 then
        shown[count] = vim.fn.fnamemodify(file.path, ":.")
      end
    end
  end
  return table.concat(shown, ", ") .. (count > 5 and ", ..." or "")
end

---@internal
---@param cfg RP_Config
---@param key string
---@param files { path: string }[]
---@return nil
local function warn(cfg, key, files)
  if #files > 0 then
    notify.warn(require("replacer.messages").fmt(cfg, key, #files, M.names(files)))
  end
end

--- The two halves around the server's edit, for `replacer.lsp_rename.try_rename_batch`.
---@param cfg RP_Config
---@param write_changes boolean
---@param chosen RP_Match[]  # the matches of this apply
---@return RP_LspAround
function M.around(cfg, write_changes, chosen)
  local apply = require("replacer.apply")
  local checkpoint = require("replacer.checkpoint")
  local hooks = require("replacer.hooks")

  return {
    -- Which files the server may not change: left out of its edit, named in one warning.
    before = function(files, new_text)
      local refused, kept, left_out = {}, {}, {}
      for _, file in ipairs(files) do
        local ok = not file.unfit
          and apply.safe_mode_allows(file.path, cfg)
          and hooks.run(
            "before_apply",
            { path = file.path, matches = file.matches, new_text = new_text },
            cfg
          )
        if ok and file.fits() then
          kept[#kept + 1] = file
        else
          refused[file.key] = true
          left_out[#left_out + 1] = file
        end
      end
      warn(cfg, "lsp_left_out", left_out)
      if #kept > 0 then
        checkpoint.add_files(chosen, kept)
      end
      return refused
    end,

    -- Writes what the server changed. An edit that raised on the way (`broken`) is not written: what it reached is
    -- not known, so the user is told which files to look at.
    after = function(files, broken, operated)
      local unsaved, beyond = {}, {}
      for _, file in ipairs(files) do
        if file.operated then
          checkpoint.touched(file.path, chosen)
        end
        if vim.api.nvim_buf_is_valid(file.bufnr) and vim.bo[file.bufnr].modified then
          checkpoint.touched(file.path, chosen)
          if not broken then
            hooks.run("after_apply", { path = file.path, spots = file.spots, skipped = 0 }, cfg)
          end
          if broken or not write_changes then
            unsaved[#unsaved + 1] = file
          else
            local err = apply.write_buffer(file.path, file.bufnr, cfg)
            if err then
              notify.error(require("replacer.error").format(err))
              unsaved[#unsaved + 1] = file
            else
              checkpoint.wrote(file.path, chosen)
              if #file.matches == 0 then
                beyond[#beyond + 1] = file
              end
            end
          end
        end
      end
      warn(cfg, "lsp_unsaved", unsaved)
      warn(cfg, "lsp_operated", operated)
      if #beyond > 0 then
        local messages = require("replacer.messages")
        messages.info(cfg, messages.fmt(cfg, "lsp_beyond", #beyond, M.names(beyond)))
      end
    end,
  }
end

return M
