# Installation

## Requirements

| | |
| --- | --- |
| **Neovim** | 0.11 or newer |
| **[`lib.nvim`](https://github.com/WKDSteve/lib.nvim)** | **required** — the `:Replace`/`:Surround` command layer, notifications, confirm dialogs, file writes and the progress indicator all resolve through it at load time |
| **[`ui.nvim`](https://github.com/WKDSteve/ui.nvim)** | **required** — `ui.kit.confirm`/`ui.kit.select`/`ui.kit.input` back the confirm dialogs, root/rename pickers and prompts; `replacer.init` requires it unconditionally, same tier as `lib.nvim` |
| **A picker** | **required** — [`fzf-lua`](https://github.com/ibhagwan/fzf-lua), or [`telescope.nvim`](https://github.com/nvim-telescope/telescope.nvim) (+ [`plenary.nvim`](https://github.com/nvim-lua/plenary.nvim)). `engine = "auto"` takes the picker pickers.nvim is set to, else prefers fzf-lua when both are present |
| **[ripgrep](https://github.com/BurntSushi/ripgrep)** | recommended, not required — without `rg` on `PATH` the native `vimgrep` backend takes over automatically, at the cost of `.gitignore` awareness and rich `--type` filtering |
| [`fidget.nvim`](https://github.com/j-hui/fidget.nvim) | optional — only for `progress_style = "fidget"` |
| [`which-key.nvim`](https://github.com/folke/which-key.nvim) | optional — labels the picker keymaps it can see, see [BINDINGS.md](BINDINGS.md) |
| Tree-sitter parsers | optional — `--code-only`, which skips matches in comments and strings |
| An LSP server | optional — `--lsp`, which upgrades an identifier-shaped match to a real symbol rename |
| [pickers.nvim](https://github.com/WKDSteve/pickers.nvim) | optional — `<C-f>`, the stacked path and content filter over the result list; `engine = "auto"` follows its picker setting |

With `fzf-tmux` (fzf-lua's `fzf_bin = "fzf-tmux"`) and an fzf older than 0.45 no picker opens, and no message says
so. Use a newer fzf, or fzf-lua without `fzf-tmux`.

`lib.nvim` and `ui.nvim` are both hard dependencies, not soft ones. Roughly
every module in `lua/replacer/` opens with a bare `require("lib.nvim…")` or
`require("ui.kit…")`; without either, the plugin does not load at all. The
*progress indicator specifically* is the one part guarded by `pcall`, which
is why it is sometimes described as optional — that description applies to
the indicator, never to `lib.nvim`/`ui.nvim` themselves.

## lazy.nvim

`version = "*"` loads the newest release tag; without that line lazy.nvim loads the `main` branch.

```lua
{
  "WKDSteve/replacer.nvim",
  version = "*",
  cmd = { -- lazy-load on first use
    "Replace", "Replacer", "Surround", "Wrap", "ReplaceRoot", "ReplaceBatch",
    "ReplaceFNames", "ReplaceHistory", "ReplacePreset", "ReplaceSavePreset",
    "ReplaceUndo", "ReplaceEscape", "ReplaceTest", "ReplaceDebug",
  },
  dependencies = {
    "WKDSteve/lib.nvim",
    "WKDSteve/ui.nvim",
    "ibhagwan/fzf-lua", -- or nvim-telescope/telescope.nvim + nvim-lua/plenary.nvim
  },
  opts = {}, -- engine defaults to "auto": pickers.nvim's setting, else fzf-lua, then telescope
}
```

Every option that can go into `opts` is listed in
[configuration.md](configuration.md).

## Declared CLI tools

replacer declares ripgrep in [`install.json`](install.json), which
`lib.nvim`'s [`deps`](https://github.com/WKDSteve/lib.nvim/blob/main/lua/lib/nvim/deps/README.md)
module reads: a popup explains the tool and its package names once, on the
first `setup()` after installing. `:Lib deps show replacer.nvim` repeats it on
demand, and `:checkhealth replacer` folds the same information in.

Three ways to turn the popup off, narrowest first:

```lua
require("replacer").setup({ deps_popup = false })     -- this plugin only
vim.g.lib_nvim_deps_disabled_plugins = { "replacer.nvim" } -- this plugin, from anywhere
vim.g.lib_nvim_deps_disable_first_run = true          -- every plugin
```

## Verifying the install

```vim
:checkhealth replacer
```

reports Neovim's version, whether `lib.nvim` and the modules replacer
needs from it (`lib.nvim.bindings.usercmd.composer`, `lib.nvim.hooks`,
`lib.lua.config`, `lib.lua.strings`) resolved, whether ripgrep and a picker are
there, the configured search backend, config validity, UTF-8 support, and the
declared tools. See [health.md](health.md).
