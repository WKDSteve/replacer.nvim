# Troubleshooting

Symptom-first. For "is my install even wired up" — a missing picker, an old
ripgrep, an option that did not take — run `:checkhealth replacer` first and
see [health.md](health.md).

`:ReplaceDebug` is the instrument for everything below. `setup()` registers it
(lazy.nvim calls it for `opts`); without a `setup()` call the command does not
exist, unlike the `:Replace*` commands.

| | |
| --- | --- |
| `:ReplaceDebug inspect` | Buffer state: path, line count, filetype, encoding, and the byte and character lengths of the first five lines |
| `:ReplaceDebug analyze <line> <pattern>` | Every literal, case-sensitive occurrence on that line, with byte *and* character offsets |

`inspect`/`analyze` open their result in a read-only viewer panel
(`q`/`<Esc>` closes) rather than printing it, so it stays yankable. Write the
pattern of `analyze` without quotes: it is taken as typed, quotes included.

## Quick diagnosis

### Scenario 1: "all matches are skipped"

```vim
" Symptom:
[replacer] file.lua: 2/2 spot(s) skipped — buffer may have changed; re-run :Replace
[replacer] 2 match(es) skipped due to changed content.

" Diagnosis, in the buffer of that file:
:ReplaceDebug inspect
:ReplaceDebug analyze 45 your-pattern

" Common causes:
" 1. The file changed in the meantime
" 2. A UTF-8 encoding problem
" 3. Ripgrep finds the pattern, but the offsets are wrong
```

A match is skipped when the text at its recorded position is no longer the text
that was found. The message gives the counts, not the positions.

---

### Scenario 2: "only the first occurrence is found"

```vim
" Symptom:
" The line has "test test test", but only 1 match in the picker

" Diagnosis:
:ReplaceDebug analyze 45 test
```

**Expected output** (viewer panel titled "Analyzing line 45"):
```
Pattern: 'test'
Line: 'test test test'
Byte length: 14
Char length: 14

Occurrences:
  #1: bytes [0:3] chars [0:4] text='test'
  #2: bytes [5:8] chars [5:9] text='test'
  #3: bytes [10:13] chars [10:14] text='test'
```

`analyze` does not use ripgrep, it searches the line itself. If it shows three
and the picker only one, check the filters and flags of the run (`--word`,
`--code-only`, a range). If it shows one, the line holds the text only once as
written: `analyze` is case-sensitive.

---

### Scenario 3: "UTF-8 characters (umlauts, emoji) are wrong"

```vim
" Symptom:
:Replace "Müller" "Mueller" %
[replacer] no matches found
```

**Diagnosis:**
```vim
:ReplaceDebug analyze 45 Müller
```

**Expected output (correct):**
```
Occurrences:
  #1: bytes [0:6] chars [0:6] text='Müller'
```

`ü` is two bytes in UTF-8 (`C3 BC`), so the match is 7 bytes and 6 characters
long. The end of `bytes` is the last byte of the match, the end of `chars` is
the position after its last character.

**If bytes/chars do not line up:**
→ check the file encoding: `:set fileencoding?`
→ it should be `utf-8`

**Fix:**
```vim
:set fileencoding=utf-8
:w
:Replace "Müller" "Mueller" %
```

---

### Scenario 4: "the pattern works in ripgrep, but not in the plugin"

```bash
# Terminal: works
$ rg --json "test" file.lua
{"type":"match","data":{...}}

# Plugin: finds nothing
:Replace "test" "new" %
[replacer] no matches found
```

**Case A: a ripgrep error**
```
[replacer] [SearchError] ripgrep failed: <error message>
```
→ check the ripgrep options in the config

**Case B: "no matches found"**

→ output of ripgrep that is not valid JSON is ignored without a message: check
`rg --version` (11.0 minimum)
→ compare the scope and the filters: `:Replace` searches `%` unless you name a
scope

---

### Scenario 5: "the replacement works, but is not saved"

```vim
:Replace "old" "new" %
[replacer] 5 spot(s) in 1 file(s)

" But the file is unchanged
```

**Check the config:**
```lua
require("replacer").setup({
  write_changes = true,  -- has to be true!
})
```

**Or save manually:**
```vim
:w
```

---

### Scenario 6: "performance: the replacement takes forever"

```vim
" On large files (>10k lines)
:Replace "common-word" "new" cwd
" ... hangs ...
```

**Diagnosis:**
```vim
:ReplaceDebug inspect
" Check: line_count

" If > 10,000:
```

**Optimization:**
```lua
-- Narrow the scope
:Replace "word" "new" %  -- only the current buffer
:Replace "word" "new" src/  -- only the src/ directory
```

**Or ripgrep options:**
```lua
require("replacer").setup({
  exclude_git_dir = true,  -- Skip .git/
  git_ignore = true,  -- Respect .gitignore
})
```

---

### Scenario 7: "the fzf picker freezes while typing"

fzf 0.44 can hang for good on a key that arrives while it runs a command of its
own. fzf-lua has it run one when the query matches nothing, to empty the
preview, so it happens when you type on at `0/…`
([junegunn/fzf#3516](https://github.com/junegunn/fzf/issues/3516)).

```bash
fzf --version   # the package of Ubuntu 24.04 is 0.44.1
```

Every hang seen so far was with 0.44, so try a newer fzf than the packaged one.
Or use Telescope, which starts no fzf:

```lua
require("replacer").setup({
  engine = "telescope",
})
```

---

## Common Pitfalls

### 1. Literal vs Regex Mode

```lua
-- Default: Literal (fixed-strings)
:Replace "test.*" "new" %
" Finds: "test.*" (a literal dot-star)

-- Regex Mode:
require("replacer").setup({
  literal = false,
})
:Replace "test.*" "new" %
" Finds: "test" + arbitrary chars
```

### 2. Smart Case

```lua
-- With smart_case = true (default):
:Replace "Test" "new" %
" Finds only: "Test" (an uppercase letter makes the search case-sensitive)

:Replace "test" "new" %
" Finds: "test", "Test", "TEST" (all lowercase: case is ignored)
```

Smart case is ripgrep's. The vimgrep backend, and the scan of a buffer with
unsaved changes, always match case-sensitively.

### 3. Scope Confusion

```vim
" The current buffer:
:Replace "old" "new" %

" Current Working Directory:
:Replace "old" "new" cwd

" A specific path:
:Replace "old" "new" /path/to/project

" Scope omitted entirely:
:Replace "old" "new"  " → falls back to `default_scope`, which defaults to "%"
```

---

## Best practices

1. **Inspect before replacing** (check the buffer state)
   ```vim
   :ReplaceDebug inspect
   :Replace "pattern" "new" %
   ```

2. **Analyze on mismatches** (understand the offsets)
   ```vim
   " On skip warnings:
   :ReplaceDebug analyze <line> <pattern>
   ```

3. **Dry-run before large replacements**
   ```vim
   :Replace "pattern" "new" . --dry  " stats + diff, no writes
   :Replace "pattern" "new" .        " then the actual replace
   ```

---

## Reporting Bugs

If the problems persist, collect the following info:

```vim
:ReplaceDebug inspect
:Replace "your-pattern" "new" scope

" Copy the output and report:
" 1. Neovim version
:version

" 2. Ripgrep version
:!rg --version

" 3. File encoding
:set fileencoding?

" 4. Config
:lua print(vim.inspect(require("replacer.config").get()))

" 5. The panel of :ReplaceDebug inspect, and :messages
```

**GitHub Issue Template:**
````markdown
## Problem Description
"spot(s) skipped" warnings for all matches

## Environment
- Neovim: 0.11.0
- Ripgrep: 14.0.3
- File Encoding: utf-8

## Config
```lua
require("replacer").setup({
  engine = "telescope",
  literal = true,
})
```

## Output
```
[replacer] file.lua: 2/2 spot(s) skipped — buffer may have changed; re-run :Replace
[replacer] 2 match(es) skipped due to changed content.
```

## Minimal Reproduction
1. Create file with: "Müller test Müller"
2. :Replace "Müller" "Mueller" %
3. See skip warnings
````

---

## Summary: the debug workflow

```mermaid
graph TD
    A[Problem] --> B{Kind of problem?}
    B -->|All skipped| C[ReplaceDebug inspect]
    B -->|Some skipped| D[ReplaceDebug analyze LINE PATTERN]
    B -->|No matches| E[Check ripgrep directly]
    B -->|Slow| F[Narrow the scope]

    C --> J[Run the replace again]
    D --> J
    E --> H[rg --json PATTERN FILE]
    F --> I[Replace with a smaller scope]

    J --> L{Problem solved?}

    L -->|Yes| M[Done]
    L -->|No| N[GitHub issue with the output]
```

---

Still stuck? [`docs/commands.md`](commands.md) has the exact grammar and flag
semantics, [`docs/FEATURES/`](FEATURES/README.md) says which module implements
what, and [`docs/WORKFLOW.md`](WORKFLOW.md) covers how the flags are meant to
combine.
