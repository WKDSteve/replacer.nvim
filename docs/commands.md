# Commands

Fourteen user commands. This page is the grammar and the flag reference; for
the one-line-per-binding table see [BINDINGS.md](BINDINGS.md), and for what
each feature actually does see [FEATURES/](FEATURES/README.md).

## `:Replace`

```vim
:[range]Replace[!] {old} {new} [scope] [--flags]
```

`:Replacer` is an alias.

| Parameter | | |
| --- | --- | --- |
| `{old}` | required | Literal text, or a regex with `--regex` |
| `{new}` | required | Replacement text. `""` deletes the matches |
| `[scope]` | optional | `%` (current buffer) · `cwd` / `.` (working directory) · `root` (auto-detected project root) · a file or directory path. Defaults to `default_scope` (`%`) |
| `[range]` | optional | `:'<,'>Replace` restricts matching to the selected lines |
| `!` | optional | Shorthand for `--all` (non-interactive) |

Each occurrence on a line is its own selectable entry — several hits on one
line are all offered, not collapsed.

```vim
:Replace foo bar                             " picker over the current buffer
:Replace foo bar cwd                         " picker over the working directory
:Replace "very old" "brand new" ./src        " picker over ./src
:Replace foo "" %                            " delete every match in this buffer
:Replace foo bar cwd --all                   " apply to all, no picker
:Replace TODO DONE cwd --type=lua --exclude=node_modules
:'<,'>Replace foo bar                        " only within the visual selection
:Replace foo bar cwd --dry                   " stats + diff, no writes
:Replace foo bar cwd --export=changes.patch  " a git-applyable patch
:Replace foo bar cwd --changed=staged        " only staged files
```

### Flags

Forty-one of them, and they may appear anywhere in the line. A lone `--`
stops flag parsing, so a `{new}` that starts with dashes is still reachable.
Every `--x` boolean has a `--no-x` counterpart that switches the configured
default off for this run, except `--dry`, `--all`, `--to-quickfix` and
`--to-loclist`; only `--x` is listed below.

| Flag | Effect |
| --- | --- |
| `--literal` / `--regex` | Literal (default) or regex search |
| `--smart-case` | ripgrep smart-case |
| `--hidden` | Include dotfiles |
| `--ignore` | Respect `.gitignore` (`--no-ignore` to search anyway) |
| `--word` | Whole-word matches only |
| `--code-only` | Skip matches inside strings/comments (Tree-sitter, best-effort) |
| `--case-preserve` | Re-case the replacement per match: `foo→bar`, `Foo→Bar`, `FOO→BAR`, `fooBar→bazQux` |
| `--preserve-ws` | Keep the match's own leading/trailing whitespace around the replacement |
| `--type=<ft>` *(repeatable)* | Restrict to a ripgrep filetype |
| `--glob=<pat>` *(repeatable)* | Include glob |
| `--exclude=<pat>` *(repeatable)* | Exclude path or glob |
| `--changed[=<kinds>]` | Only git-changed files. Bare = modified+staged+untracked; or a comma-list subset |
| `--engine=<fzf｜telescope>` | Override the picker for this run |
| `--context=<n>` | Preview context lines |
| `--stream` | Incremental ripgrep `--json` parsing, for smoother progress |
| `--all` | Non-interactive: apply to every match |
| `--dry` | Plan only: stats and diff, no writes |
| `--export=<path>` | Write the planned diff (or `.json`) to a file. Implies `--dry` |
| `--to-quickfix` / `--to-loclist` | Send matches to the quickfix/location list and open it. Never writes |
| `--safe` | Skip read-only, oversized and binary files |
| `--max-filesize=<bytes>` | Override the safe-mode size threshold for this run |
| `--confirm-per-file` | ALL-mode (`:Replace!`) only: ask All/Skip/Only-some/Quit per file. The picker's apply-all does not ask per file |
| `--checkpoint` | Snapshot every touched file before `:Replace!`, the picker's apply-all or a marked apply, for `:ReplaceUndo` |
| `--lsp` | Try an LSP rename for identifier-shaped matches, falling back to plain text. Always makes a checkpoint |
| `--also-rename-file` | Single-file scope only: offer to rename the file itself the same way |

`<Tab>` completes at every slot — scope keywords, every flag name at a bare
`--`, and the values of `--type=`, `--changed=`, `--engine=` and `--export=`.
`--glob=`/`--exclude=` deliberately do not complete; see
[BINDINGS.md](BINDINGS.md#tab-completion-on-replacereplacersurroundwrap).

## `:Surround` / `:Wrap`

```vim
:[range]Surround[!] {pattern} [delim] [scope] [--flags]
```

Wraps every occurrence of `{pattern}` with a delimiter. Search is always
literal and matches the pattern's casing only (`todo` leaves `TODO` alone,
whatever `smart_case` says); every other `:Replace` flag applies, plus
`--nested` (alias `--allow-nested`).

`[delim]` is a literal string (`` ` `` `"` `'` `*` `**` `_`), a named alias,
or a bracket opener that pairs with its closer (`(` `[` `{` `<`). Omit it to
be prompted.

Aliases: `b`→`` ` `` · `q`→`"` · `s`→`'` · `star`→`*` · `bold`→`**` ·
`italic`→`_` · `paren`→`( )` · `bracket`→`[ ]` · `brace`→`{ }` ·
`angle`→`< >`.

**Idempotent by default.** A match already wrapped by the chosen delimiter is
skipped, so `:Surround test **` on `**test**` leaves it alone rather than
producing `****test****`. `--nested` forces another layer.

```vim
:Surround word `                 " `word` in the current buffer
:Surround "foo bar" ** cwd       " **foo bar** across the working directory
:Surround TODO ( .               " (TODO) project-wide
:Surround! name q %              " "name" everywhere in the buffer, no picker
:Surround word                   " prompts: "Surround with: "
:Surround word ** --nested       " wrap even already-**bold** matches
```

The prompt is about the buffer and the lines it was opened for, also when
another window was entered before it is answered. Closed, renamed or (with a
range) changed by then: nothing is replaced, and a message says so.

A **charwise** range on a **single line** narrows to the columns of the
selection; a linewise or multi-line range keeps the whole-line behaviour.

```vim
" "foo bar foo baz", only the FIRST foo charwise-selected:
:'<,'>Surround foo *             " *foo* bar foo baz
" the same line with a linewise V selection:
:'<,'>Surround foo *             " *foo* bar *foo* baz
```

## Scope and project root

`root` as a scope walks up from the current buffer's directory looking for
markers (`.git`, `package.json`, `go.mod`, `Cargo.toml`, `pyproject.toml`, …)
and deterministically prefers the outermost `.git` candidate, without
prompting — except the home directory itself, which is never picked just
because it happens to hold a dotfiles `.git`; the nearest marker match wins
instead.

```vim
:Replace old new root
```

`:ReplaceRoot[!] {old} {new} [--flags]` is the interactive counterpart: same
grammar minus the scope positional, and it *prompts* when detection finds
more than one candidate.

## Regex helpers

| Command | |
| --- | --- |
| `:ReplaceEscape {text}` | Escape `{text}` for use as a Vim regex pattern; echoes it and copies it to the unnamed register |
| `:ReplaceTest [pattern] [sample]` | A floating live test panel — line 1 the pattern, line 2 the sample, matches highlight as you type. `<Esc>` or `q` closes |

In regex mode, `{new}` may use `\0` (the whole match) and `\1`–`\9` (the
`\(...\)` groups of `{old}`). The search itself speaks the syntax of the backend:
ripgrep's by default, where `\(` is a literal parenthesis. The groups are read
as a Vim regex, so `\1`–`\9` need a search that is one too: with
`search_engine = "vimgrep"`, or on a buffer with unsaved changes and scope `%`.

```vim
" with search_engine = "vimgrep"
:Replace "\(\w\+\)=\(\w\+\)" "\2_\1" % --regex   " foo=bar → bar_foo
```

## History, presets and batch

| Command | |
| --- | --- |
| `:ReplaceHistory` | A chooser (`ui.kit` select) over the last `history_max_entries` real applies (never dry-run/export/quickfix); picking one re-runs it where the list was opened: a scope like `%`, `root` or `cwd` means the buffer and directory of then, also when you visited another window meanwhile. If that buffer was closed, renamed or changed, nothing is replaced and it says so |
| `:ReplaceSavePreset {name} {old} {new} [scope] [--flags]` | Save a named, reusable request including its flags |
| `:ReplacePreset {name}` | Run a saved preset exactly as saved. `<Tab>` completes names |
| `:ReplaceBatch[!] {source} [scope] [--flags]` | Run multiple `{old → new}` pairs, one full `:Replace` dispatch each, all in the scope the command was given in; a buffer closed, renamed or changed before the confirmation is answered is left alone, and it says so |

```vim
:ReplaceSavePreset fix-imports "import old" "import new" src/ --type=ts
:ReplacePreset fix-imports
```

`{source}` for `:ReplaceBatch` is a file path, or one of `clipboard`/`+`,
`unnamed`/`"`, `qf`/`quickfix`. Pairs are one `old => new` per line (`#`
comments and blank lines ignored), or a `[{"old":"…","new":"…"}, …]` JSON
array, auto-detected from a leading `[`.

Leading and trailing blanks of a line are cut. `old => ` with a blank after the
arrow and nothing else deletes `old`; `old =>` without that blank is rejected,
and so is the whole input. A replacement that ends in blanks needs JSON.

```vim
:ReplaceBatch pairs.txt src/          " from a file
:ReplaceBatch clipboard cwd --dry     " from the clipboard, plan-only first
```

With `--export=` and more than one pair, each pair writes its own file, numbered
by its position: `--export=plan.patch` gives `plan-1.patch`, `plan-2.patch`, ….
A pair without matches writes none. Each plan is made against the files as they
are, not on top of the pairs before it.

History and presets are stored as JSON under `stdpath("data")/replacer/`. A
damaged file is backed up beside it (`.corrupt`, `.corrupt.2`, …) before it is
written again. One that cannot be read or backed up stays as it is, and the
save is reported as failed.

## Renaming files

| Command | |
| --- | --- |
| `:ReplaceFNames[!] {old} {new} [scope] [--dry]` | Rename every file/directory under scope whose **basename** contains `{old}` — names, not contents |

Renames are computed from one snapshot of the tree; a match nested inside
another match is skipped in favour of its already-renamed ancestor. It does
**not** follow the rename through source references. For the narrow case of a
single file whose contents and name change together, use
`--also-rename-file` on `:Replace` instead.

Of the flags of `:Replace` it acts on `--dry`, `--all`, `--hidden` and
`--no-hidden`. The others have no effect on file names:

- A flag that would limit what `:Replace` changes stops the command, also with
  `!`, and nothing is renamed: `--export`, `--to-quickfix`, `--to-loclist`,
  `--type`, `--glob`, `--exclude`, `--changed`, `--ignore`, `--word`,
  `--code-only`, `--safe`, `--max-filesize`, `--confirm-per-file`. With `--dry`
  the plan is shown, without that limit.
- `--checkpoint` stops it the same way: no snapshot is made here, so
  `:ReplaceUndo` could not bring the names back.
- Any other one (`--regex`, `--case-preserve`, …) is named in one message, and
  the rename goes on without it.

## Checkpoints

| Command | |
| --- | --- |
| `:ReplaceUndo[!] [id]` | Restore files from a `--checkpoint` snapshot. Most recent when `[id]` is omitted; `<Tab>` completes existing ids. A file changed since the replace is left alone unless `!` |

`--checkpoint` snapshots every file that `:Replace!`, the picker's apply-all or an apply of several marked entries is
about to touch
(byte-exact, buffer content preferred over disk; a single entry taken in the picker makes none, unless `--lsp` is on) into
`stdpath("data")/replacer/checkpoints/<id>/`. It is a plain file snapshot,
not a git stash, so it never touches unrelated uncommitted work.
With `--lsp` a snapshot is always made, whatever `checkpoint` says.

The newest 50 are kept (`checkpoint_max_entries`; `0` or `false` for no limit). **When a new one is complete, the oldest
beyond that are deleted for good**, `:ReplaceUndo <id>` then says "not found". One made less than two hours ago is never
deleted, since another Neovim may still be writing to it: after many replaces in a row there can be more for a while.
With an invalid value nothing is deleted until it is corrected.
Anything in the folder that replacer did not make is left alone and not counted, and so are checkpoints of early versions,
whose id ends in four digits instead of six. `:checkhealth replacer` shows how many there are.

`--type`, `--glob` and `--exclude` also hold for a file that is named as the scope, although ripgrep itself would search
it.
To do that, replacer asks rg for its type table (limit 10 s) and for the files of the named file's folder (limit 30 s).
If rg does not answer in time, fails or is killed, you get an error that says so and nothing is searched or replaced.

## Debugging

| Command | |
| --- | --- |
| `:ReplaceDebug inspect｜analyze <line> <pattern>` | Developer utility: `inspect` shows the buffer state, `analyze` the occurrences on a line. Registered by `setup()` rather than at load |

See [troubleshooting.md](troubleshooting.md).

## Safety notes

- `--dry` (or `--export=`) first, on anything past a single-file scope. It
  computes exactly what the real apply would.
- Edits are applied bottom-up per file, each guarded with `pcall`, so an
  index shift or one bad edit cannot corrupt the rest.
- Every occurrence is verified against the original text before the edit;
  a mismatch is skipped and reported rather than written blind.
- A multi-file replace is **not atomic**. If it fails halfway, earlier files
  stay changed — which is what `--checkpoint` exists for.
- With `write_changes = false` the buffers stay modified and unsaved; review
  and `:write` yourself, or stage hunks in your VCS.
