---@module 'replacer.pickers.engine'
--- Which picker a run opens. An explicit `engine` wins. `"auto"` takes the picker pickers.nvim (soft) is set to,
--- when that names one replacer has; else fzf-lua, then telescope, whichever is installed.

local M = {}

-- engine name -> the module that has to be there
local MODULES = { fzf = "fzf-lua", telescope = "telescope" }

--- The picker pickers.nvim is set to, when the setting names one replacer has. nil without pickers.nvim, with its
--- `engine = "auto"` (no choice made) and with "snacks" (replacer has no picker on it). "native" is pickers.nvim's
--- own list: the engine it hands the rest to counts.
---@return "fzf"|"telescope"|nil
function M.from_pickers()
  local ok, config = pcall(require, "pickers.config")
  if not ok or type(config) ~= "table" or type(config.get) ~= "function" then
    return nil
  end
  local ok_get, current = pcall(config.get)
  local want = ok_get and type(current) == "table" and current.engine or nil
  if want == "native" then
    want = nil
    local ok_engines, engines = pcall(require, "pickers.engines")
    if ok_engines and type(engines.probe) == "function" then
      local ok_probe, _, name = pcall(engines.probe)
      want = ok_probe and name or nil
    end
  end
  if want == "fzf" or want == "telescope" then
    return want
  end
  return nil
end

---@param cfg RP_Config|nil
---@return "fzf"|"telescope"|nil engine  nil: none is installed
---@return "config"|"pickers"|"installed"|nil source  where the choice comes from
function M.resolve(cfg)
  local e = cfg and cfg.engine or "auto"
  if e == "fzf" or e == "telescope" then
    ---@cast e "fzf"|"telescope"
    return e, "config"
  end
  local followed = M.from_pickers()
  if followed and pcall(require, MODULES[followed]) then
    return followed, "pickers"
  end
  for _, name in ipairs({ "fzf", "telescope" }) do
    if pcall(require, MODULES[name]) then
      ---@cast name "fzf"|"telescope"
      return name, "installed"
    end
  end
  return nil, nil
end

return M
