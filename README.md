[![test](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![Emacs](https://img.shields.io/badge/Emacs-29.4%20%7C%2030.2%20%7C%2031.1%20%7C%20snapshot-7F5AB6?logo=gnuemacs&logoColor=white)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

# lean4-mode

**The batteries-included Lean 4 mode for Emacs.** Everything you'd switch
to VS Code for (the real infoview, widgets, hovers, sticky statements,
fast completion), in the editor you already live in.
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
| **Hovers** | Rest the mouse on a term, in the code or the goal: it lights up and its type and docs pop up, nested as deep as you like in the goal. |
| **Sticky statements** | Scroll into a long proof and its whole statement stays pinned at the top, with breadcrumbs in the header line. |
| **Fast completion** | Names and tactics from Lean's own server, `import` lines instantly, through `completion-at-point`, so company, corfu or the default UI all work. |
| **Statements only** | Fold every proof away and read a file as its list of results. |
| **Unicode input** | `\alpha` → `α` as you type, with VS Code's abbreviations, and it works with evil. |
| **Semantic colours** | Hypotheses, constants and tactics (including your own syntax) coloured by what they are; `sorry` and `#exit` flagged. |
| **Fast** | About a tenth of the overhead of earlier Eglot-based versions on big Mathlib files, and edits reach Lean sooner. |

## The infoview

`M-x lean4-infoview-toggle` opens the infoview beside your code. It is not a
reimplementation: Emacs hosts the npm package the VS Code extension itself
uses and relays its requests to Lean through Eglot, so every feature and
every user widget (ProofWidgets, `#html`, your own) just works. Emacs
asks before downloading it on first use (`M-x lean4-infoview-install` does
it by hand); it is pinned and checksum-verified, and needs no Node.js.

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
| `RET` on a link           | click it: a "Try this", a message's place      |
| `s`, `S`                  | select a term for widgets (see below), unselect all |
| `gd`                      | go to the definition, or to where a hypothesis was introduced |
| `za`, `TAB`               | fold a section                                 |
| `P`, `A`, `c`             | pin, all messages, copy goals to a comment     |
| `+` `-`                   | bigger and smaller text                        |
| `q`, `ESC`                | close the innermost hover                      |

`s` is shift-click in VS Code: `conv?`, `calc` and other widgets act on the
terms you select. It takes the term under the cursor, or, after `v`, the
smallest one that holds the selected text. `s` again unselects it.

Without evil, Emacs's keys work too: `C-n` `C-p` `C-f` `C-b` `M-f` `M-b`
`C-a` `C-e` `M-<` `M->` `C-v` `M-v` `C-s` `C-r` `C-SPC` `M-w`. Set
`lean4-infoview-cursor` to `term` to jump from term to term instead.

</details>

<details>
<summary>Building Emacs with xwidgets</summary>

Configure Emacs with `--with-xwidgets`, with WebKitGTK's development
package installed (`libwebkit2gtk-4.1-dev` on Debian and Ubuntu).

- **Emacs 31:** builds as is.
- **Emacs 30 and earlier:** need the fix from Emacs 31,
  [`4e855f90d1`](https://github.com/emacs-mirror/emacs/commit/4e855f90d1).
  Without it, Emacs 30's configure refuses current WebKitGTK (2.42 and
  later), and Emacs 29 builds but aborts when the infoview opens. The patch
  applies cleanly to the `emacs-30` branch; on Emacs 29, make its
  `src/xwidget.c` change (turning off hardware acceleration) by hand.

With some GPUs (seen with NVIDIA),
WebKit's DMA-BUF renderer makes Emacs abort when the infoview opens; start
Emacs with `WEBKIT_DISABLE_DMABUF_RENDERER=1` to avoid it.

</details>

## Hovers

Rest the mouse on a term and, as in the infoview, the whole term lights
up and a popup below it shows its signature, in Lean's colours, and its
documentation. Move off the term, or press any key, and it goes; move into
it to scroll or follow a link. `lean4-hover-popup` set to `point` (or
`both`) shows it for the term at point too, after `lean4-hover-delay`.

Names in backticks in a docstring work too: `` `Nat.succ` `` shows what
hovering it in code would, whether it is a parameter, a constant (through
the `open`s and namespaces in force) or a tactic, in plain and Verso
docstrings and in ordinary comments. `M-.` (evil's `gd`) goes to its
definition. Words Lean doesn't know show nothing. The first lookup starts
a second Lean process with the file's imports, which closes after five
minutes without use; `lean4-docstring-lookup` set to `nil` turns it off.

### Peeking at a definition

`C-c C-p` (evil: `gK`) shows the source of the definition at point in a
popup: the whole declaration with its docstring, read from its file without
opening it. `j` `k` (or `C-n` `C-p`), `C-d` `C-u` and `SPC` `DEL` scroll it,
`RET` goes there, `o` goes there in another window, and `q` closes it. If
there are several, as for `+`, `n` and `p` go through them. Any other key
closes it and does what it always does.

`C-c C-o` (evil: `gD`) opens the definition in another window, beside your
code and the goals, and leaves the cursor where it is; the next one opens in
the same window. `C-x 4 .` does that and goes there. All of these work in
the goal buffer and on names in backticks in comments too.

### Eldoc

The same docs come through eldoc for the name at point, in the echo area
or any eldoc UI (the tour uses
[eldoc-box](https://github.com/casouri/eldoc-box)). In the infoview, `K`
opens the hover for any term in the goal, and hovers nest. `C-c C-k`
shows how to type the symbol at point.

## Where am I

When a window is scrolled into the middle of a proof, the statement being
proved is pinned in a band at the top: the whole statement, in the buffer's
colours, not just its first line as in VS Code's sticky scroll. Long
statements keep their first lines and their conclusion. Click the band to
jump there. It is hidden while you scroll fast and comes back when the
scrolling settles. The header line shows breadcrumbs such as
`LatinSquare › Nonvacuous › instance n_nonempty`.

`C-M-a` and `C-M-e` move to the start and end of declarations (theorems,
lemmas, defs, instances, structures, …), skipping namespaces, variables and
the like, and so do evil's `[[` `]]` `[]` `][`; `C-M-h` marks one, docstring
included.

All of these come from a local scan of the file, so they need no server and
keep up as you type (about 2 ms per Mathlib file).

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

## Changing code

- **Try this.** `C-c C-t` applies the suggestion on the current line, as
  from `simp?` or `exact?`. If there are several it takes the first;
  `C-u C-c C-t` lets you choose.
- **Missing imports.** `C-c C-u` imports the modules of all names in the
  file that Lean doesn't know, where only one module has them.
- **Other fixes.** `C-c C-x` lists what Lean offers at point: the modules
  of an unknown name, a skeleton for an instance, and so on.
- **Rename.** `C-c C-e` renames the name at point in the whole project.
- **Format.** `C-c C-q` formats the file, with Lean 4.38 or newer.

## Comparing proof states

`C-c C-v` pins the goals at point. A buffer then shows how the goals at the
cursor differ from them, wherever you move: hypotheses that are gone or new,
and the words that changed in the others. `C-c C-v` again ends it, and
`C-u C-c C-v` pins the goals at point instead.

## Projects

- `C-c C-y` shows what the file imports, as a tree. `TAB` opens a module,
  `RET` visits it, `t` turns the tree around to what imports it, and `r`
  starts it from the module at point. It covers modules that were built when
  Lean started; `C-c C-r` restarts it.
- `M-x lean4-project-create` makes a project, with Mathlib or without, and
  `M-x lean4-project-clone` downloads one.
- `M-x lean4-project-select-version` changes the project's version of Lean,
  `M-x lean4-project-update-dependency` updates a dependency, and
  `M-x lean4-project-clean` removes what was built.
- `C-c C-b` runs `lake build` with clickable errors.
  `M-x lean4-lake-cache-get` fetches the Mathlib cache, and
  `M-x lean4-project-cache-get-file` only what the current file needs.
- When imports go stale, or Lean stops processing a file, a header line
  offers to restart it.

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
  on any term.
- **Finished and unfinished proofs.** A ✓ in the fringe marks each finished
  proof, and a ⚒ after its last line one that leaves goals unsolved.
- **Progress.** While Lean works through a file, a thin bar in the fringe
  marks the lines still to go and the mode line shows how far along it is
  (`Lean 4 ⋯64%`).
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

**Recommended:** [company](https://company-mode.github.io/) and
[eldoc-box](https://github.com/casouri/eldoc-box), for the completion and
hover popups in the tour. Without them, completion and hovers still work,
in `*Completions*` and the echo area. Optionally:

```elisp
(use-package company
  :hook (lean4-mode . company-mode))

(use-package eldoc-box
  :hook (eglot-managed-mode . eldoc-box-hover-mode))
```

## Keys

| Key       | Command                                        |
|-----------|------------------------------------------------|
| `C-c C-i` | toggle the goal buffer                         |
| `C-c C-s` | statements only, or everything                 |
| `C-c C-f` | fold or unfold the declaration at point        |
| `C-c C-w` | who calls this                                 |
| `C-c C-a` | insert the inlay hints on this line            |
| `C-c C-p` | peek at the definition (evil: `gK`)             |
| `C-c C-o` | show the definition in another window (evil: `gD`) |
| `C-x 4 .` | go to the definition in another window         |
| `C-c C-t` | accept "Try this"                              |
| `C-c C-x` | list Lean's fixes at point                     |
| `C-c C-u` | import unknown names                           |
| `C-c C-e` | rename                                         |
| `C-c C-q` | format the file                                |
| `C-c C-v` | compare goals with those at point              |
| `C-c C-y` | show imports, as a tree                        |
| `C-c C-k` | how to type the symbol at point                |
| `C-c C-l` | list diagnostics                               |
| `C-c C-b` | `lake build`                                   |
| `C-c C-r` | restart Lean                                   |
| `C-c C-d` | re-elaborate the file and its imports          |
| `C-M-a` `C-M-e` | previous / next declaration (evil: `[[` `]]`) |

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
| `lean4-sticky-fast-scroll`        | `20`                  | lines per second that hide the band; `nil` never hides it |
| `lean4-input-method`              | `abbrev`              | `quail` for the old input method            |
| `lean4-send-changes-delay`        | `0.1`                 | seconds before edits reach Lean             |
| `lean4-show-goals-accomplished`   | `t`                   | the ✓ fringe marks                          |
| `lean4-show-unsolved-goals`       | `" ⚒"`                | text after the last line of an unfinished proof; `nil` for none |
| `lean4-show-file-progress`        | `both`                | `fringe`, `mode-line` or `nil` for progress |
| `lean4-hover-popup`               | `mouse`               | `point`, `both` or `nil` for hover popups   |
| `lean4-hover-delay`               | `0.5`                 | seconds before a hover popup appears        |
| `lean4-peek-max-height`           | `20`                  | lines in the peek popup (`lean4-peek-max-width`: 100 columns) |
| `lean4-docstring-lookup`          | `t`                   | look up names in backticks in comments      |
| `lean4-docstring-idle-time`       | `300`                 | seconds until its extra Lean process closes |
| `lean4-file-progress-delay`       | `0.5`                 | seconds before the fringe bar appears       |

</details>

## Development

```sh
make test               # unit, integration (real `lake serve`) and infoview (headless Chrome)
make test-eglot-latest  # the same against the newest Eglot on ELPA
make xwidget            # the infoview in a real xwidget buffer (Emacs with xwidgets; Xvfb if no display)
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
