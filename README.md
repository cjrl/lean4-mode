[![test](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![Emacs](https://img.shields.io/badge/Emacs-29.4%20%7C%2030.2%20%7C%20snapshot-7F5AB6?logo=gnuemacs&logoColor=white)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

# lean4-mode

**The batteries-included Lean 4 mode for Emacs.** Everything you'd switch
to VS Code for (the real infoview, widgets, hovers, sticky statements,
fast completion), plus AI help, in the editor you already live in.
Install one package and open a `.lean` file.

![A tour: the ProofWidgets Rubik's cube in the infoview; hovers with types and docs in the code and in the goal; the statement pinned while scrolling its proof; completion from Lean's server](doc/images/tour.gif)

```elisp
(use-package lean4-mode
  :straight (lean4-mode :type git :host github :repo "cjrl/lean4-mode"
                        :files ("*.el" "data")))
```

> An unofficial fork of
> [lean4-mode](https://github.com/leanprover-community/lean4-mode), built
> on Eglot (via bustercopley → ultronozm →
> [ghseeli](https://github.com/ghseeli/lean4-mode)). It moves quickly:
> please report issues here rather than upstream.

## What you get

| | |
|---|---|
| **The real infoview** | The same [`@leanprover/infoview`](https://www.npmjs.com/package/@leanprover/infoview) VS Code runs, inside Emacs: widgets, recursive hovers, goal diffs, "Try this", the trace explorer, pinning. It follows your theme and moves like any buffer. |
| **Hovers** | Types and docstrings for anything, in the code and in the goal, nested as deep as you like. |
| **Sticky statements** | Scroll into a long proof and its whole statement stays pinned at the top, with breadcrumbs in the header line. |
| **Fast completion** | Names and tactics from Lean's own server, `import` lines instantly, through `completion-at-point`, so company, corfu or the default UI all work. |
| **Statements only** | Fold every proof away and read a file as its list of results. |
| **Unicode input** | `\alpha` → `α` as you type, with VS Code's abbreviations, and it works with evil. |
| **Semantic colours** | Hypotheses, constants and tactics (including your own syntax) coloured by what they are; `sorry` and `#exit` flagged. |
| **Claude, built in** | Prove, explain, hint, simplify or fix with one key, no setup. Other AI assistants can query Lean through MCP. |
| **Fast** | About a tenth of the overhead of earlier Eglot-based versions on big Mathlib files, and edits reach Lean sooner. |

## The infoview

`M-x lean4-infoview-toggle` opens the infoview beside your code. It is not a
reimplementation: Emacs hosts the npm package the VS Code extension itself
uses and relays its requests to Lean through Eglot, so every feature and
every user widget (ProofWidgets, `#html`, your own) just works. It is
downloaded on first use, pinned and checksum-verified; no Node.js needed.

With an Emacs built with xwidgets it opens in a side window; otherwise in a
Chrome/Chromium app window, or your browser. It takes its colours and font
from your theme, follows theme switches, and scales with `C-x C-+`. You
move around it as in any buffer, with your usual keys: a cursor moves over
the goal, `K` shows a term's type, `gd` jumps to a definition, and copies
go to the kill ring.

<details>
<summary>Infoview keys</summary>

| Key                       | Action                                         |
|---------------------------|------------------------------------------------|
| `h` `j` `k` `l`, `w` `b` `e`, `0` `$`, `gg` `G` | move, as in a buffer (counts work) |
| `/` `?`, `n` `N`          | search                                         |
| `v` `V`, `y`              | select and copy (`yy`, `yw`, `yt` for a term)  |
| `K`, `RET`                | show the type; again inside it to go deeper    |
| `gd`                      | go to the definition, or to where a hypothesis was introduced |
| `za`, `TAB`               | fold a section                                 |
| `P`, `A`, `c`             | pin, all messages, copy goals to a comment     |
| `+` `-`                   | bigger and smaller text                        |
| `q`, `ESC`                | close the innermost hover                      |

Without evil, Emacs's keys work too: `C-n` `C-p` `C-f` `C-b` `M-f` `M-b`
`C-a` `C-e` `M-<` `M->` `C-v` `M-v` `C-s` `C-r` `C-SPC` `M-w`. Set
`lean4-infoview-cursor` to `term` to jump from term to term instead.

</details>

<details>
<summary>Building Emacs with xwidgets</summary>

Emacs 30 refuses to build xwidgets against WebKitGTK 2.42 and later. The fix
from Emacs master ([`4e855f90d1`](https://github.com/emacs-mirror/emacs/commit/4e855f90d1))
applies cleanly to the `emacs-30` branch. With some GPUs (seen with NVIDIA),
WebKit's DMA-BUF renderer makes Emacs abort when the infoview opens; start
Emacs with `WEBKIT_DISABLE_DMABUF_RENDERER=1` to avoid it.

</details>

## Hovers

Hover docs come from Lean through eldoc: the type and docstring of the name
at point, in the echo area or any eldoc UI (the tour uses
[eldoc-box](https://github.com/casouri/eldoc-box)). In the infoview, `K`
opens the same hover for any term in the goal, and hovers nest. `C-c C-k`
shows how to type the symbol at point.

## Where am I

When a window is scrolled into the middle of a proof, the statement being
proved is pinned in a band at the top: the whole statement, in the buffer's
colours, not just its first line as in VS Code's sticky scroll. Long
statements keep their first lines and their conclusion. Click the band to
jump there. The header line shows breadcrumbs such as
`LatinSquare › Nonvacuous › instance n_nonempty`.

Both come from a local scan of the file, so they need no server and keep up
as you type (about 2 ms per Mathlib file).

## Completion

Completion comes from Lean's server through `completion-at-point`: names
(with their namespaces), tactics, fields, options. `import` lines complete
locally, a segment at a time, in 0.2 ms per keystroke in a Mathlib project
(the server takes 100 ms, and 4 s for the first). Any completion UI that
uses `completion-at-point` works.

## Statements only

`C-c C-s` folds every proof and definition body, so a file reads as its
list of results; `C-c C-f` folds the declaration at point. Folds say how
much they hide, and flag a hidden `sorry`:

```
theorem inter_mem_iff {s t : Set α} : s ∩ t ∈ f ↔ s ∈ f ∧ t ∈ f := … 3 lines
theorem sub_mem (h : s ∈ f) : s \ t ∈ f := by … 12 lines · sorry
```

Clicking a fold or Isearch opens it, and evil's `za` `zc` `zo` `zM` `zR`
work.

## Unicode input

`\alpha` becomes `α` as you type, with the VS Code abbreviation table.
Unambiguous abbreviations are replaced at once; ambiguous ones such as `\to`
when you type a character that can't continue them. `\<>`, `\norm`,
`\ceil` and `\floor` insert a pair around point, and you can add your own
(`lean4-abbrev-user-abbreviations`). It isn't an input method, so it works
with evil, key-chord and any completion UI, and in the minibuffer and
Isearch too.

## Claude

With [Claude Code](https://claude.com/claude-code) installed, put the cursor
on a goal, a proof or a statement and press:

| Key         | Claude will                                            |
|-------------|--------------------------------------------------------|
| `C-c C-c p` | prove the goal, or fill in the `sorry`                 |
| `C-c C-c e` | explain it in plain English                            |
| `C-c C-c g` | explain what's left to prove                           |
| `C-c C-c h` | give a hint without giving the proof away              |
| `C-c C-c s` | simplify the proof                                     |
| `C-c C-c x` | fix the errors                                         |
| `C-c C-c d` | write a docstring                                      |
| `C-c C-c a` | do what you ask                                        |

There is nothing to set up. Claude works against Emacs's own Lean server,
its edits appear in the buffer as they're made, and undo takes them back.
Answers go to a chat beside the code (`RET` there asks a follow-up). The
explain and hint commands don't edit. Your code is sent to Anthropic, as with any
use of Claude Code.

Other AI assistants can ask Emacs what Lean sees through MCP: set
`lean4-mcp` to `t` and run `M-x lean4-mcp-setup` once. They get the goal at
your cursor, diagnostics, a file's statements and its `sorry`s, from the
Lean server Emacs already runs, unsaved edits included.

<details>
<summary>More on Claude and MCP</summary>

`C-c C-c k` stops Claude, `C-c C-c n` starts a new chat and `C-c C-c c`
goes to it. Requests made while Claude is busy wait their turn. Claude can
read, search and edit files but has no shell. `lean4-claude-arguments` adds
command-line options, such as a model, and `lean4-claude-request` makes
commands of your own:

```elisp
(defun my-lean-generalize ()
  (interactive)
  (lean4-claude-request "Generalize %s" "Suggest how to generalize this theorem."))
```

The MCP tools are `goal`, `diagnostics`, `statements` and `sorries`. They
only read; while the server runs, Lean buffers pick up edits the assistant
makes on disk as small changes, so Lean rechecks from the edit on. Buffers
with unsaved edits are left alone. The server listens on this machine only
(`lean4-mcp-port`) and needs a token, kept in
`~/.local/state/lean4-mode/mcp-token`. Other MCP clients can use
`http://127.0.0.1:8737/mcp` with the header `Authorization: Bearer TOKEN`.

</details>

## And also

- **Speed.** While a 1500-line Mathlib file elaborates, Emacs spends about
  45 ms handling server messages (597 ms in earlier versions), and receives
  less than half the data. Edits reach Lean after 0.1 s instead of 0.5 s.
- **Callers.** `C-c C-w` shows who calls the declaration at point as a tree
  (with `C-u`, what it calls).
- **Inlay hints.** Implicit arguments show inline; `C-c C-a` writes them
  into the text.
- **Indentation.** `RET` (and evil's `o`/`O`) indent from context: after
  `by`, `:=`, `where`, `=>`, inside `·` bullets, and Mathlib's continued
  signatures. `TAB` cycles the alternatives.
- **Goals in a buffer.** `C-c C-i` shows goals and messages in a plain
  Emacs buffer, which also works in a terminal, with goal diffs and `M-.`
  on any term. A ✓ in the fringe marks each finished proof.
- **Projects.** `C-c C-b` runs `lake build` with clickable errors,
  `M-x lean4-lake-cache-get` fetches the Mathlib cache, and when imports go
  stale a header line offers to rebuild them.
- **Standalone files.** A `.lean` file outside any project gets
  `lean --server` with elan's default toolchain, as in VS Code.

## Installation

You need Emacs 29.1 or newer and [Lean 4](https://lean-lang.org/install/)
via elan. Eglot (1.17 or newer) ships with Emacs; magit-section is
installed as a dependency. For the infoview, an Emacs built with xwidgets
or Chrome/Chromium.

**straight.el**

```elisp
(use-package lean4-mode
  :straight (lean4-mode :type git :host github :repo "cjrl/lean4-mode"
                        :files ("*.el" "data")))
```

**Elpaca**: the same `:host`, `:repo` and `:files`. **Doom**, in `packages.el`:

```elisp
(package! lean4-mode
  :recipe (:host github :repo "cjrl/lean4-mode" :files ("*.el" "data")))
```

Then open a `.lean` file. Lean starts by itself (`lake serve` in a project).

## Keys

| Key       | Command                                        |
|-----------|------------------------------------------------|
| `C-c C-i` | toggle the goal buffer                         |
| `C-c C-c` | Claude (see above)                             |
| `C-c C-s` | statements only, or everything                 |
| `C-c C-f` | fold or unfold the declaration at point        |
| `C-c C-w` | who calls this                                 |
| `C-c C-a` | insert the inlay hints on this line            |
| `C-c C-k` | how to type the symbol at point                |
| `C-c C-l` | list diagnostics                               |
| `C-c C-b` | `lake build`                                   |
| `C-c C-r` | restart Lean                                   |
| `C-c C-d` | re-elaborate the file and its imports          |

Bind `lean4-infoview-toggle` to a key you like; it has none by default.

## Settings

`M-x customize-group RET lean4`. The ones you're most likely to want:

| Variable                         | Default            | Purpose                                     |
|----------------------------------|--------------------|---------------------------------------------|
| `lean4-server-arguments`         | `nil`              | flags for Lean, e.g. `("-M" "16384")`       |
| `lean4-infoview-display`         | `auto`             | `xwidget`, `browser` or `none`              |
| `lean4-sticky`                   | `t`                | breadcrumbs and the pinned statement        |
| `lean4-semantic-highlighting`    | `t`                | colours from Lean                           |
| `lean4-abbrev-user-abbreviations`| `nil`              | your own `\` abbreviations                  |
| `lean4-claude-arguments`         | `nil`              | more options for Claude Code                |
| `lean4-mcp`                      | `nil`              | `t` to let AI assistants query Lean         |
| `lean4-stale-imports-action`     | `notify`           | `restart` to rebuild stale imports by itself |
| `lean4-info-plain`               | `t`                | `nil` for interactive goals in `C-c C-i`    |
| `lean4-indent-offset`            | `2`                | indentation step                            |

<details>
<summary>All the others</summary>

| Variable                          | Default               | Purpose                                     |
|-----------------------------------|-----------------------|---------------------------------------------|
| `lean4-infoview-cursor`           | `text`                | `term` to jump between terms in the infoview |
| `lean4-server-has-widgets`        | `t`                   | `nil` for plain-text traces in Flymake      |
| `lean4-standalone-server-command` | `("lean" "--server")` | Lean outside projects; `nil` for none       |
| `lean4-sticky-max-lines`          | `8`                   | longest statement to pin in full            |
| `lean4-input-method`              | `abbrev`              | `quail` for the old input method            |
| `lean4-send-changes-delay`        | `0.1`                 | seconds before edits reach Lean             |
| `lean4-show-goals-accomplished`   | `t`                   | the ✓ fringe marks                          |

</details>

## Development

```sh
make test               # unit, integration (real `lake serve`) and infoview (headless Chrome)
make test-eglot-latest  # the same against the newest Eglot on ELPA
make compile            # byte-compile; warnings are errors
make bench FILE=/path/to/File.lean   # measure overhead on a real file
```

See [CHANGELOG.md](CHANGELOG.md) for what changed.

<details>
<summary>How the infoview works</summary>

`@leanprover/infoview` is a React app that talks to its editor through two
interfaces: the page calls the editor through `EditorApi`
(`sendClientRequest`, `insertText`, `showDocument`, `createRpcSession`, …)
and the editor calls the page through `InfoviewApi` (`serverNotification`,
`changedCursorLocation`, `serverRestarted`, …). In VS Code these travel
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
  notifications and Emacs's own `didOpen`/`didChange` to the page, and a
  post-command hook sends cursor moves. Lean sees a single client.

In an xwidget buffer Emacs owns the keyboard: the infoview's keys run
[`data/infoview/keys.js`](data/infoview/keys.js) and
[`data/infoview/caret.js`](data/infoview/caret.js) in the page.

</details>
