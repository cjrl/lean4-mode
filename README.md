[![test](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![Emacs](https://img.shields.io/badge/Emacs-29.4%20%7C%2030.2%20%7C%20snapshot-7F5AB6?logo=gnuemacs&logoColor=white)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

# lean4-mode

> An unofficial, experimental fork of
> [lean4-mode](https://github.com/leanprover-community/lean4-mode). It
> moves quickly, so please report issues here rather than upstream.

An Emacs major mode for [Lean 4](https://lean-lang.org), built on Eglot.
This is a fork of the Eglot port of `lean4-mode` (bustercopley → ultronozm →
[ghseeli](https://github.com/ghseeli/lean4-mode)) that adds the VS Code
infoview, makes the mode much faster, and removes friction from everyday
editing.

![The Rubik's cube widget from ProofWidgets in the infoview, next to the Lean source: its slider plays the moves and dragging turns it](doc/images/demo-cube.gif)

## Features

### The VS Code infoview

This is not a reimplementation. `M-x lean4-infoview-toggle` runs the
infoview from [`@leanprover/infoview`](https://www.npmjs.com/package/@leanprover/infoview),
the npm package the VS Code extension itself uses, so you get the same
recursive hovers, goal diffs and filters, interactive messages, trace
explorer, "Try this" buttons, pinning, and user widgets such as
ProofWidgets and `#html`.

The infoview is optional. Without it, everything works through plain
Eglot as in other `lean4-mode` versions: Flymake diagnostics, eldoc hovers
and the built-in goal buffer (below).

![Nested hovers in the infoview: the type and documentation of Subsingleton](doc/images/infoview-hover.png)

Emacs hosts the page itself and relays its requests to the Lean server
through Eglot. With an Emacs built with xwidgets, the infoview opens in a
side window; otherwise it opens in a Chrome/Chromium app window, or in
your default browser if neither is installed. The package is downloaded
from npm on first use (this needs `tar`, not Node.js), pinned to a version
and verified against its checksum.

You move around it as in any buffer: a block cursor moves over the text,
with evil's keys (or Emacs's, without evil) in the xwidget buffer and
Vim's in the browser window. The term under the cursor is highlighted,
and `K` shows its type.

![Moving a block cursor over the goal with j, k, w and $, then K for the type of oddSum and K again for its documentation, and yy to copy a line](doc/images/demo-cursor.gif)

| Key                       | Action                                         |
|---------------------------|------------------------------------------------|
| `h` `j` `k` `l`           | character and line (counts work: `3j`)         |
| `w` `e` `b`, `0` `^` `$`  | words, start and end of the line               |
| `gg` `G`, `H` `M` `L`     | first and last line, top, middle, bottom       |
| `C-d` `C-u` `C-f` `C-b`   | half and whole windows; `zz` `zt` `zb` scroll  |
| `/` `?`, `n` `N`          | search, ignoring case unless you type capitals |
| `v` `V`, then `y`         | select characters or lines and copy them       |
| `yy` `yw` `y$` `yiw` `yt` | copy a line, word, …, the term at the cursor   |
| `K`, `RET`                | show the type; the cursor moves into the hover |
| `q`, `ESC`                | stop selecting, or close the innermost hover   |
| `gd`                      | go to definition; on a hypothesis, to where it was introduced (back with `C-o` or `M-,`) |
| `za`, `TAB`               | fold / unfold a section                        |
| `P`, `A`, `c`             | pin, all messages, copy goals to comment       |
| `+` `-`, `C-x C-+`        | bigger and smaller text, as in a buffer        |
| `C-c C-t`                 | switch to jumping from term to term and back   |

Without evil, `C-n` `C-p` `C-f` `C-b` `M-f` `M-b` `C-a` `C-e` `M-<` `M->`
`C-v` `M-v` `C-l` `C-s` `C-r`, `C-SPC` and `M-w` do what they do in a buffer.
Copies go to the kill ring. The cursor is hollow when the infoview's window
isn't selected, and a click puts it where you click.

The infoview takes its colors and font from your Emacs theme and follows
it when you change themes; `M-x lean4-infoview-refresh-style` catches up
after other face changes. Evil's window keys (`C-w`), `:` and your leader
key work as elsewhere. Editing keys (`x`, `i`, `p`, …) say the buffer is
read-only, and the keys evil-collection gives web pages (new tabs, other
URLs, history) do nothing, so the infoview can't be lost by accident.

![gd on the hypothesis ih jumps to where induction introduced it, C-o comes back, and gd on oddSum opens its definition](doc/images/demo-goto.gif)

![The infoview's text scaled with + and -, then a switch from Solarized Dark to Solarized Light that restyles the infoview at once](doc/images/demo-theme.gif)

The demos are recorded with [`doc/demo/record.sh`](doc/demo/record.sh),
which drives Emacs with real keys on a virtual display.

With `lean4-infoview-cursor` set to `term` (or after `C-c C-t`), `j`/`k`
jump between terms instead, `l`/`h` go into and out of them, `w`/`b` go
to sibling terms and `y` copies the term.

Emacs 30 refuses to build xwidgets against WebKitGTK 2.42 and later. The fix
from Emacs master ([`4e855f90d1`](https://github.com/emacs-mirror/emacs/commit/4e855f90d1))
applies cleanly to the `emacs-30` branch. With a working GPU (seen with
NVIDIA), WebKit's DMA-BUF renderer then makes Emacs abort when the
infoview opens; start Emacs with `WEBKIT_DISABLE_DMABUF_RENDERER=1` in its
environment to avoid it.

### Fast

- While a 1500-line Mathlib file elaborates, Emacs spends about 45 ms
  handling server messages (597 ms before) and receives less than half
  the data: the mode asks for incremental diagnostics, caches buffer
  lookups and skips redraws that would not change anything.
- Edits reach the server after 0.1 s instead of Eglot's 0.5 s, so Lean
  starts checking sooner.
- `import` lines complete locally, one name segment at a time. In a
  Mathlib project the first completion takes 0.1 s and each keystroke
  0.2 ms; the server needs 4 s and then 100 ms per keystroke.

### Unicode input

`\alpha` becomes `α` as you type, using the VS Code abbreviation table.
Unambiguous abbreviations are replaced at once; ambiguous ones such as `\to`
are replaced when you type a character that cannot continue them.
`\<>`, `\norm`, `\ceil` and `\floor` insert a pair with point inside, and
you can add your own.

This does not use an input method, so it works with evil, key-chord and
any completion UI. It also works in minibuffer prompts and isearch started
from a Lean buffer (`lean4-abbrev-elsewhere`), and eldoc shows how to type
the symbol at point (`∀  \forall \all`).

### Semantic highlighting

Once the server has elaborated a region, names are coloured by what they
are: hypotheses and other local names differ from library constants, and
all tactics, including Mathlib's and your own syntax, are keywords.
`sorry`, `admit`, `stop` and `#exit` are flagged; the last two silently
skip the rest of a proof or file. Only the visible part of the buffer is
requested, after a short pause, so this costs a few milliseconds per
screen.

### Where am I

The header line shows breadcrumbs for point, such as
`LatinSquare › Nonvacuous › instance n_nonempty`. Click a crumb to go
there.

When a window is scrolled into the middle of a proof, the whole statement
being proved is pinned in a shaded band at the top, in the buffer's
colours and with its line numbers. Statements longer than
`lean4-sticky-max-lines` (or a third of the window) keep their first
lines and their conclusion. Click the band to go to the statement; the
wheel over it scrolls the window. Like VS Code's, the band floats over
the text (in a child frame), so scrolling is unaffected, and point is
kept out from under it. VS Code's sticky scroll pins only each scope's
first line, which in Mathlib style rarely holds the conclusion. The band
needs a graphical display; in a terminal there are the breadcrumbs.

Both come from a local scan of the file, so they need no server and keep
up while you type: about 2 ms per Mathlib file on average.

### Statements only

`C-c C-s` folds every proof and definition body, so a file reads as its
list of results; `C-c C-s` again unfolds them all. `C-c C-f` folds or
unfolds the declaration at point. A fold shows how much it hides, and
says so if that includes a `sorry`:

```
theorem inter_mem_iff {s t : Set α} : s ∩ t ∈ f ↔ s ∈ f ∧ t ∈ f := … 3 lines
theorem sub_mem (h : s ∈ f) : s \ t ∈ f := by … 12 lines · sorry
```

Multi-line statements stay whole, and structures, classes and inductive
types stay open (`lean4-fold-skip-keywords`). Clicking a fold opens it,
and so does Isearch finding a match inside. With Evil, `za`, `zc`, `zo`,
`zM` and `zR` work. Like the sticky statement, this uses the local scan,
not the server's folding ranges, which would hide whole commands.

### Navigating

- `C-c C-w` shows who calls the declaration at point, as a tree you can
  expand and follow (with `C-u`, what it calls). This needs Eglot 1.18 or
  newer.
- Lean shows implicit arguments it adds automatically as inlay hints, such
  as ` {α}` in `def id (x : α)`. `C-c C-a` writes the hints on the current
  line into the text, as double-clicking one does in VS Code.

### Asking Claude

With [Claude Code](https://claude.com/claude-code) installed, put the
cursor on a goal, a proof or a statement and press:

| Key         | Claude will                                            | Edits |
|-------------|--------------------------------------------------------|-------|
| `C-c C-c p` | prove the goal, or fill in the `sorry`                 | yes   |
| `C-c C-c e` | explain the declaration or the region in plain English | no    |
| `C-c C-c g` | explain what is left to prove here                     | no    |
| `C-c C-c h` | give a hint without giving the proof away              | no    |
| `C-c C-c s` | simplify the proof                                     | yes   |
| `C-c C-c x` | fix the errors                                         | yes   |
| `C-c C-c d` | write a docstring                                      | yes   |
| `C-c C-c a` | do what you type                                       | yes   |

The answer appears in a chat beside the code, one per project. RET there
asks a follow-up, `C-c C-c k` stops Claude, `C-c C-c n` starts over and
`C-c C-c c` goes to the chat. Requests made while Claude is busy wait.

There is nothing to set up: Emacs starts Claude connected to its own Lean
server (see below). The file is saved first, edits appear in the buffer as
they are made, and undo takes them back. Claude can read, search and edit
files but has no shell, and for the requests marked "no" edits are refused
(unless your own Claude Code settings always allow them). Your code is
sent to Anthropic, as with any use of Claude Code, and counts towards your
usage.

`lean4-claude-arguments` adds command-line options, such as a model. For
commands of your own, use `lean4-claude-request`:

```elisp
(defun my-lean-generalize ()
  (interactive)
  (lean4-claude-request "Generalize %s" "Suggest how to generalize this theorem."))
```

### Other AI assistants (MCP)

Claude Code in a terminal, and other assistants that speak the Model
Context Protocol, can ask Emacs what Lean sees too. Set `lean4-mcp` to
`t`, then run `M-x lean4-mcp-setup` once to register Emacs with Claude
Code.

| Tool          | What it answers                                          |
|---------------|----------------------------------------------------------|
| `goal`        | the proof state at your cursor, or around a line         |
| `diagnostics` | errors and warnings, once Lean has checked the file      |
| `statements`  | a file's declarations without their proofs               |
| `sorries`     | every `sorry` with its goal                              |

Answers come from Emacs's own Lean server, so Mathlib isn't loaded twice,
and include your unsaved edits. The tools only read: the assistant edits
files on disk as usual. While the server runs, Lean buffers pick up such
edits by themselves, as small changes, so Lean rechecks from the edit on
rather than starting over. Buffers with unsaved edits are left alone, and
the assistant is told.

The server listens on this machine only (port `lean4-mcp-port`) and needs
a token, kept in `~/.local/state/lean4-mode/mcp-token`. It opens a file
that isn't open yet only if you have its project open. If several Emacsen
run, the first one answers there. For other MCP clients, give them the URL
`http://127.0.0.1:8737/mcp` and the header `Authorization: Bearer TOKEN`.

### The built-in goal buffer

The Emacs-native alternative to the infoview. `C-c C-i` shows goals and messages in an ordinary Emacs buffer, which works
in a terminal too. With `lean4-info-plain` set to `nil` it also shows goal
diffs, hides instances, types or inaccessible names on request
(`lean4-info-toggle-filter`), and `M-.` on any term jumps to its definition.

A ✓ in the fringe marks each declaration whose proof is complete.

Trace messages (`set_option trace.… true`) show only as `(trace)` here and
in Flymake, because the server sends traces as collapsible trees to clients
that render widgets; expand them in the infoview, or set
`lean4-server-has-widgets` to `nil` to get plain text everywhere (this
also removes message widgets from the infoview).

### Editing

- RET and evil's `o`/`O` indent from context: deeper after `by`, `:=`,
  `where`, `=>` and similar, to the content of a `·` bullet, and as
  Mathlib does for continued signatures. TAB cycles through the other
  sensible positions; DEL in indentation removes one step.
- When a file's imports go stale, a header line offers to rebuild them.

### Project commands

- `C-c C-b` runs `lake build`, with clickable errors.
- `M-x lean4-lake-cache-get` stops this project's server, fetches the
  Mathlib cache, and restarts it.
- `C-c C-r` restarts the server; `C-c C-d` re-elaborates the file and its
  imports.

## Installation

Requirements: Emacs 29.1 or newer, [Lean 4](https://lean-lang.org/install/)
via elan, and the Emacs packages Eglot (1.17 or newer) and magit-section.
The infoview also needs either Chrome/Chromium or an Emacs built with
xwidgets.

With straight.el:

```elisp
(use-package lean4-mode
  :straight (lean4-mode :type git :host github :repo "cjrl/lean4-mode"
                        :files ("*.el" "data")))
```

With Elpaca, use the same `:host`, `:repo` and `:files`. With Doom, add to
`packages.el`:

```elisp
(package! lean4-mode
  :recipe (:host github :repo "cjrl/lean4-mode" :files ("*.el" "data")))
```

Visiting a `.lean` file enables `lean4-mode` and starts the server: `lake
serve` inside a Lean project (a directory with a `lean-toolchain` file),
or `lean --server` with elan's default toolchain for a file outside any
project, such as a scratch file, as in VS Code.

## Key bindings

| Key       | Command                                        |
|-----------|------------------------------------------------|
| `C-c C-i` | toggle the goal buffer                         |
| `C-c C-b` | `lake build` (with `C-u`, edit the command)    |
| `C-c C-r` | restart the Lean server                        |
| `C-c C-d` | re-elaborate the file and its imports          |
| `C-c C-l` | list diagnostics                               |
| `C-c C-k` | show how to type the symbol at point           |
| `C-c C-s` | fold all bodies (statements only), or unfold   |
| `C-c C-f` | fold or unfold the declaration at point        |
| `C-c C-w` | who calls this (with `C-u`, choose direction)  |
| `C-c C-a` | insert the inlay hints on the current line     |

`lean4-infoview-toggle` has no default binding.

## Settings

Use `M-x customize-group RET lean4`. The ones you are most likely to change:

| Variable                         | Default            | Purpose                                     |
|----------------------------------|--------------------|---------------------------------------------|
| `lean4-server-arguments`         | `nil`              | flags for the server, e.g. `("-M" "16384")` |
| `lean4-infoview-display`         | `auto`             | `xwidget`, `browser` or `none`              |
| `lean4-infoview-cursor`          | `text`             | `term` to jump between terms in the infoview |
| `lean4-server-has-widgets`       | `t`                | `nil` for plain-text traces in Flymake      |
| `lean4-standalone-server-command`| `("lean" "--server")` | server outside projects; `nil` for none  |
| `lean4-semantic-highlighting`    | `t`                | colours from the server's token classes     |
| `lean4-sticky`                   | `t`                | breadcrumbs and the pinned statement        |
| `lean4-sticky-max-lines`         | `8`                | longest statement to pin in full            |
| `lean4-claude-arguments`         | `nil`              | more options for Claude Code                |
| `lean4-mcp`                      | `nil`              | `t` to let AI assistants query Lean (MCP)   |
| `lean4-info-plain`               | `t`                | `nil` for interactive goals in `C-c C-i`    |
| `lean4-input-method`             | `abbrev`           | `quail` for the old input method            |
| `lean4-abbrev-user-abbreviations`| `nil`              | your own abbreviations                      |
| `lean4-stale-imports-action`     | `notify`           | `restart` to rebuild imports automatically  |
| `lean4-send-changes-delay`       | `0.1`              | seconds before edits reach the server       |
| `lean4-show-goals-accomplished`  | `t`                | the ✓ fringe marks                          |
| `lean4-indent-offset`            | `2`                | indentation step                            |

## Development

```sh
make deps         # install test dependencies into .deps/
make compile      # byte-compile, warnings are errors
make unit         # unit tests (no Lean needed)
make integration  # tests against a real `lake serve`
make infoview     # the infoview in headless Chrome
make test         # all three
make test-eglot-latest   # compile and all three against the newest Eglot on ELPA
make bench FILE=/path/to/File.lean   # measure overhead on a real file
```

`test/xwidget-check.el` checks the infoview in a real xwidget buffer; it
needs a graphical Emacs built with xwidgets.

See [CHANGELOG.md](CHANGELOG.md) for what changed in each version.

## How the infoview works

`@leanprover/infoview` is a React app that talks to its editor through two
interfaces: the page calls the editor through `EditorApi`
(`sendClientRequest`, `insertText`, `showDocument`, `createRpcSession`, ...)
and the editor calls the page through `InfoviewApi` (`serverNotification`,
`changedCursorLocation`, `serverRestarted`, ...). In VS Code these travel
over the webview's `postMessage`; here they travel over HTTP on localhost.

- Emacs runs a small web server (`make-network-process`) that serves the
  page and the package's prebuilt `dist/` files.
- In the page, [`data/infoview/client.js`](data/infoview/client.js) passes
  an `EditorApi` to the package's own `loadRenderInfoview`. Each call
  becomes a `POST /api`; replies and calls from Emacs arrive on a
  Server-Sent Events stream, `GET /events`.
- Emacs maps each call onto Eglot's connection: `sendClientRequest`
  becomes an LSP request (hovers, goals, widget RPC calls),
  `createRpcSession` connects an RPC session and keeps it alive,
  `insertText`/`applyEdit` edit the buffer ("Try this"), `showDocument`
  jumps to a definition.
- Advice on `eglot-handle-notification` and `jsonrpc-notify` copies server
  notifications (diagnostics, progress) and Emacs's own `didOpen`/`didChange`
  to the page, and a post-command hook sends cursor moves. The Lean server
  sees a single client.

The page is an ordinary URL, so an xwidget buffer or any browser can show
it. In an xwidget buffer Emacs owns the keyboard: the keys in the table
above run [`data/infoview/keys.js`](data/infoview/keys.js) in the page.

Most of the work was in timing: the page reports ready only after React's
first effects run (otherwise early events are lost), calls into the page
run one at a time and in order, as in VS Code, and the server keeps
connections alive and handles several requests per read.
