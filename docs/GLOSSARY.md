# Glossary

The words this repository uses, explained as far as they matter here. It is not
a manual: each entry says what the term means in replacer.nvim and where to read
more. How to use the commands is in [commands.md](commands.md).

- [Terms of this plugin](#terms-of-this-plugin)
- [Concepts and architecture](#concepts-and-architecture)
- [Neovim](#neovim)
- [Tools and libraries](#tools-and-libraries)
- [Formats and standards](#formats-and-standards)

## Terms of this plugin

| Term | Meaning here | More |
| --- | --- | --- |
| **Occurrence** | One hit of the search text. Several hits on one line are several entries in the picker, each selectable on its own. | [SEARCH.md](FEATURES/SEARCH.md) |
| **Scope** | Where to search: `%` (current buffer), `cwd` or `.`, `root`, or a file or directory path. The default is `default_scope` (`%`). | [commands.md](commands.md#replace) |
| **Project root** | The directory the scope `root` resolves to, found by markers such as `.git`, `package.json` or `Cargo.toml`. | [commands.md](commands.md#scope-and-project-root) |
| **ALL mode** | Apply to every match without the picker, with `!` or `--all`. | [commands.md](commands.md#flags) |
| **Request** (`RP_Request`) | The structured form of one replace: old, new, scope, flags and filters. The commands build one, `require("replacer").run()` takes one. | [api.md](api.md) |
| **Plan / dry run** | `--dry` computes statistics and a diff and writes nothing; `--export=` writes the plan as a patch or JSON file. | [APPLY.md](FEATURES/APPLY.md) |
| **Safe mode** | `--safe` skips read-only, oversized and binary files. | [APPLY.md](FEATURES/APPLY.md#safe-mode) |
| **Checkpoint** | A byte-exact copy of every file an ALL apply is about to touch, restored with `:ReplaceUndo`. It is a plain file snapshot, not a git stash. | [commands.md](commands.md#checkpoints) |
| **Hook** | A callback around the apply: `before_apply`, `after_apply`, `before_write`, `after_write`. A `before_apply` hook that returns `false` skips the file. | [api.md](api.md) |
| **Preset** | A saved, named request that `:ReplacePreset {name}` runs again. | [BATCH_AND_PRESETS.md](FEATURES/BATCH_AND_PRESETS.md) |
| **Batch** | Several `old => new` pairs from a file, the clipboard or the quickfix list, run in one command. | [commands.md](commands.md#history-presets-and-batch) |
| **Filter clause** | A condition on the result list (path contains, content does not contain, ...). Clauses stack with AND. | [COMMANDS_UI.md](FEATURES/COMMANDS_UI.md) |
| **Surround / wrap** | Putting a delimiter around every match. Idempotent by default: a match that is already wrapped is skipped. | [commands.md](commands.md#surround--wrap) |
| **Backend** | The engine behind a job. Two kinds here: the search backend (ripgrep or `vimgrep`, option `search_engine`) and the picker (fzf-lua or Telescope, option `engine`). | [SEARCH.md](FEATURES/SEARCH.md) |

## Concepts and architecture

| Term | Meaning here | More |
| --- | --- | --- |
| **Idempotent** | Running it a second time changes nothing more, as `:Surround` does without `--nested`. | [MDN](https://developer.mozilla.org/en-US/docs/Glossary/Idempotent) |
| **Atomic** | All or nothing. A multi-file replace is *not* atomic: if it fails halfway, earlier files stay changed. | [Wikipedia](https://en.wikipedia.org/wiki/Atomicity_(database_systems)) |
| **Fallback** | The second way taken when the first is missing, for example `vimgrep` when `rg` is not installed. | [SEARCH.md](FEATURES/SEARCH.md) |
| **Hard / soft dependency** | Hard: the plugin does not load without it (lib.nvim, ui.nvim). Soft: only one feature needs it (pickers.nvim for the filter key). | [installation.md](installation.md#requirements) |

## Neovim

| Term | Meaning here | More |
| --- | --- | --- |
| **Buffer** | The in-memory text of a file. With `write_changes = false` an apply leaves buffers modified and unsaved. | [`:help buffers`](https://neovim.io/doc/user/windows/#buffers) |
| **Picker** | A fuzzy-searchable list with a preview, in which matches are selected. | [fzf-lua](https://github.com/ibhagwan/fzf-lua), [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) |
| **Quickfix / location list** | Neovim's lists of positions in files. `--to-quickfix` and `--to-loclist` fill them without writing. | [`:help quickfix`](https://neovim.io/doc/user/quickfix/) |
| **Extmark** | A marked range in a buffer. The match in the preview is highlighted with one (group `ReplacerTarget`). | [`:help extmarks`](https://neovim.io/doc/user/api/#api-extended-marks) |
| **Autocommand, `User` event** | Code that runs on an event. `User ReplacerDone` fires once when a run is over. | [`:help User`](https://neovim.io/doc/user/autocmd/#User) |
| **Health check** | `:checkhealth replacer`: reports the version, dependencies and detected backends. | [`:help health`](https://neovim.io/doc/user/health/) |
| **Tree-sitter** | Incremental parser that gives a syntax tree. `--code-only` uses it to skip matches in strings and comments. | [tree-sitter.github.io](https://tree-sitter.github.io/tree-sitter/) |
| **LSP** (Language Server Protocol) | Protocol between an editor and a language server. `--lsp` asks the server for a symbol rename when old and new look like identifiers. | [Specification](https://microsoft.github.io/language-server-protocol/) |

## Tools and libraries

| Term | Meaning here | More |
| --- | --- | --- |
| **ripgrep** (`rg`) | Recursive line search. The preferred search backend; its `--json` output gives exact match positions. | [ripgrep](https://github.com/BurntSushi/ripgrep) |
| **vimgrep** | Neovim's built-in search, the fallback backend. It does not know `.gitignore` the way ripgrep does. | [`:help :vimgrep`](https://neovim.io/doc/user/quickfix/#%3Avimgrep) |
| **lazy.nvim** | Plugin manager; the install instructions are written as its spec. | [lazy.nvim](https://github.com/folke/lazy.nvim) |
| **lib.nvim** | Shared base of the plugins of this family: command layer, notifications, file writes, progress. | [lib.nvim](https://github.com/WKDSteve/lib.nvim) |
| **ui.nvim** | Confirm, select and input floats (`ui.kit`) used for every question. | [ui.nvim](https://github.com/WKDSteve/ui.nvim) |
| **testing.nvim** | Test runner of this family; runs the specs headless. | [testing.nvim](https://github.com/WKDSteve/testing.nvim) |
| **Headless** | Neovim without a user interface (`--headless`), as the tests run it. | [`:help --headless`](https://neovim.io/doc/user/starting/#--headless) |
| **LuaCATS / EmmyLua annotations** | Type comments in Lua. The types `RP_Config`, `RP_Request` and `RP_Match` are declared this way. | [LuaLS annotations](https://luals.github.io/wiki/annotations/) |
| **luacheck, StyLua** | Linter and formatter run by CI. | [luacheck](https://github.com/lunarmodules/luacheck), [StyLua](https://github.com/JohnnyMorganz/StyLua) |

## Formats and standards

| Term | Meaning here | More |
| --- | --- | --- |
| **Unified diff / patch** | The text format of the dry run and of `--export=`; git can apply it. | [git apply](https://git-scm.com/docs/git-apply) |
| **JSON** | Format of `--export=*.json`, of batch files starting with `[`, and of stored history and presets. | [RFC 8259](https://www.rfc-editor.org/rfc/rfc8259) |
| **BOM** (byte order mark) | Bytes at the start of some UTF-8 files; stripped for matching so it does not end up in a diff. | [Unicode FAQ](https://www.unicode.org/faq/utf_bom.html) |
| **CRLF / LF** | Windows and Unix line endings; detected so that a replace keeps them. | [MDN](https://developer.mozilla.org/en-US/docs/Glossary/CRLF) |
| **Regex, backreference** | A search pattern; with `--regex`, `\0` to `\9` in the replacement refer to the match and its groups, read as a Vim regex. | [`:help pattern`](https://neovim.io/doc/user/pattern/) |
