[![test](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![Emacs](https://img.shields.io/badge/Emacs-29.4%20%7C%2030.2%20%7C%20snapshot-7F5AB6?logo=gnuemacs&logoColor=white)](https://github.com/cjrl/lean4-mode/actions/workflows/test.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

This repository is an unofficial fork of `lean4-mode`, based on the Eglot
port (bustercopley → ultronozm → ghseeli), with a focus on speed and
friction-free defaults.

What this fork adds
===================

See [CHANGELOG.md](CHANGELOG.md) for the full list of changes.

* **Faster goal display.** The info buffer no longer spins up a fresh
  major mode (and your whole `prog-mode-hook`) for every goal on every
  refresh, and widget mode (`lean4-info-plain nil`) reuses one RPC session
  per file instead of making a blocking connect request on every refresh.
* **No dropped diagnostics.** Diagnostic refreshes are coalesced per file;
  previously a burst from one file could swallow another file's update.
* **Server arguments.** `lean4-server-arguments` passes flags such as
  `-M`/`-j` through `lake serve -- ...`.
* **Project commands.** `lean4-lake-build` (`C-c C-b`),
  `lean4-lake-cache-get` (stops *only this project's* server, fetches the
  Mathlib cache, restarts it), `lean4-restart-server` (`C-c C-r`).
* **Clickable build errors.** Lean and Lake messages (including Lake's ANSI
  colors) are parsed by `compile`, with correct 0-based column handling.
* **Smarter TAB on blank lines.** Jumps to the previous line's indentation
  first, then cycles as before (`lean4-indent-blank-line-like-previous`).
* **Goal diffs.** In widget mode (`lean4-info-plain nil`) the goal buffer
  highlights what the tactic at point is about to change (red) or has just
  changed (green), like VS Code (`lean4-info-show-diffs`).
* **Goal filters.** `M-x lean4-info-toggle-filter` hides instances, types,
  `let` values or inaccessible hypotheses. `let` values are shown again in
  widget mode (they were silently dropped).
* **Go to definition from goals.** `M-.` (or evil's `gd`) on any subterm in
  the goal buffer jumps to its definition; `lean4-info-goto-type-definition`
  jumps to its type.
* **Proof check marks.** A ✓ in the fringe marks each declaration whose
  proof is complete (`lean4-show-goals-accomplished`).
* **Stale imports.** When a dependency changes, a header line offers to
  rebuild the file's imports (or set `lean4-stale-imports-action` to
  `restart` to do it automatically).
* **VS Code style Unicode input.** `\alpha` becomes `α` as you type, using
  the VS Code abbreviation table: unambiguous abbreviations are replaced
  at once, ambiguous ones (`\to` vs `\to_s`) when you type a character
  that ends them or move away. `\<>`, `\norm`, ... insert pairs with
  point inside, and you can add your own (`lean4-abbrev-user-abbreviations`,
  `$CURSOR` marks point). There is no input method involved, so it works
  with evil, key-chord and company; `\al…` completions with their
  symbols come through `completion-at-point`. Abbreviations also work in
  minibuffer prompts and isearch (including evil's `/`) started from Lean
  buffers (`lean4-abbrev-elsewhere`), and eldoc (so also eldoc-box) shows
  how to type the symbol at point, e.g. `∀  \forall \all`; `C-c C-k`
  shows it too. Set `lean4-input-method` to `quail` for the old input
  method.
* **The real infoview.** `M-x lean4-infoview-open` shows the infoview the
  VS Code extension uses (the `@leanprover/infoview` package), with
  everything it does: recursive hovers, goal diffs and filters, the trace
  explorer, interactive messages, "Try this" buttons, pinning and user
  widgets (ProofWidgets, `#html`, ...). Emacs hosts it: it serves the page
  locally and relays its calls to the Lean server through Eglot. It is
  shown in an xwidget buffer when Emacs has xwidgets, otherwise in a
  Chrome/Chromium app window (`lean4-infoview-display`). Vim-style keys
  move over terms and open nested hovers from the keyboard (`j`/`k`,
  `l`/`h`, `K` to hover, `q` to close, `gd`, `y`, ...), in the browser
  window directly and, in an xwidget buffer, as evil bindings. The package
  is downloaded from npm on first use, pinned and checksum-verified
  (`lean4-infoview-package-version`). Emacs 30 needs a small upstream
  patch to build xwidgets against current WebKitGTK; see the CHANGELOG.
* **Fast import completion.** `import Mathlib.` completes from the
  project's files, its Lake packages and the toolchain, one name segment
  at a time (`Mathlib.Order`, then `Mathlib.Order.Filter`, ...): the
  module list is collected once in ~0.1 s and each keystroke takes
  ~0.2 ms, instead of the server's seconds for the first request and
  ~100 ms with 8000+ candidates for each one after it
  (`lean4-import-completion`, `lean4-imports-refresh`).
* **Smart newlines.** RET (and evil's `o`, TAB on a blank line) indents
  from context: one step after `by`, `do`, `where`, `:=`, `=>`, `↦`, ...,
  the bullet's content column after `·`, two steps when continuing a
  declaration's signature, else the line above. In leading whitespace,
  DEL removes one indentation step (`lean4-indent-offset`).
* **Evil friendly.** Leaving insert state finishes a pending abbreviation;
  `gd` works in the goal buffer; and `=` no longer reshuffles code (Lean
  has no canonical indentation, so region indentation only cleans blank
  lines).
* **Default key bindings** under `C-c C-...` (see below).
* **Fixes:** no longer clobbers Flymake's global auto-start setting;
  compatible with Emacs 31's jsonrpc; robust "Try this" code-action
  titles; correct customization groups.
* **Tests and CI:** ERT unit tests, end-to-end tests against a real
  `lake serve`, byte-compilation with warnings as errors, and checkdoc.

Installation
============

Before using this major mode, you need to [install Lean 4](https://leanprover.github.io/lean4/doc/setup.html#basic-setup).

To use `lean4-mode` in Emacs, clone the repository and add the following to your `init.el`:
```
;; You need to modify the following line
(add-to-list 'load-path "/path/to/lean4-mode")

;; Install the Emacs dependencies via your preferred package manager:
;;   eglot, magit-section, markdown-mode

(require 'lean4-mode)
```
Alternatively if you are a fan of `use-package` and `straight.el` you
can use the following:
```
(use-package lean4-mode
  :straight (lean4-mode
	            :type git
             :host github
	            :repo "<forkname>/lean4-mode" ;; replace with name of fork
	            :files ("*.el" "data")))
```
If you are an Elpaca user, a similar recipe works:
```
(use-package lean4-mode
  :elpaca (lean4-mode
           ;; Replace this with your fork.
           :host github
           :repo "<forkname>/lean4-mode"
           :files ("*.el" "data")))
```
If you are a doom-emacs user, adding the following to `packages.el` should work:
```
(package! lean4-mode :recipe
  (:host github
   :repo "<forkname>/lean4-mode"
   :files ("*.el" "data")))
```

After installation, visiting a `.lean` file should automatically load and enable `lean4-mode`.

Trying It Out
=============

If things are working correctly, you should see the word ``Lean 4`` in the
Emacs mode line when you open a file with extension `.lean`.  If you then type
```lean
#check id
```
the word ``#check`` should be underlined once the language server is running.

Settings
========

Set these with e.g. `M-x customize-variable` / `M-x customize-group RET lean4 RET`.

Some useful variables:

* `lean4-indent-offset`: indentation step (default: 2)
* `lean4-idle-delay`: refresh delay for goals/messages at point (default: 0.3)
* `lean4-info-plain`: plain goals (t) vs widget-based hover docs (nil; experimental)
* `lean4-show-file-progress`: highlight server processing progress (default: t)
* `lean4-server-arguments`: extra flags for the Lean server, e.g. `'("-M" "16384" "-j" "8")`
* `lean4-server-command`: how to start the server (default: `("lake" "serve")`)
* `lean4-indent-blank-line-like-previous`: TAB on a blank line matches the previous line (default: t)
* `lean4-lake-build-command`: command for `lean4-lake-build` (default: `"lake build"`)

Key Bindings and Commands
=========================

`lean4-mode` binds these keys by default:

| Key                | Function                                   |
|--------------------|--------------------------------------------|
| <kbd>C-c C-i</kbd> | toggle goal/messages buffer                |
| <kbd>C-c C-k</kbd> | show how to type the symbol at point       |
| <kbd>C-c C-d</kbd> | refresh file dependencies (re-elaborate)   |
| <kbd>C-c C-r</kbd> | restart the Lean server                    |
| <kbd>C-c C-b</kbd> | `lake build` (with <kbd>C-u</kbd>: edit command) |
| <kbd>C-c C-l</kbd> | list diagnostics                           |

`M-x lean4-lake-cache-get` fetches the Mathlib cache for the current project.

Diagnostics are provided via Flymake (through Eglot). Use `next-error` / `previous-error`
(e.g. <kbd>M-g n</kbd> / <kbd>M-g p</kbd>) to navigate them.

Compiling
=========
Emacs has built-in support for running compilation commands.
You can build your project using `M-x project-compile` (`C-x p c`) and, e.g., `lake build`.
To set a default compilation command in `lean4-mode` buffers, use, e.g.,
```elisp
(add-hook 'lean4-mode-hook
          (lambda ()
            (setq-local compile-command "lake build ")))
```
To set compilation commands on a per-project basis, use a directory local variable, e.g., by putting
```elisp
((nil . ((compile-command . "lake build "))))
```
in `/path/to/project/root/.dir-locals.el`.

You can build individual files using `M-x compile` and, e.g., `lake env lean Foo.lean`.

Development
===========

```sh
make deps         # install test dependencies into .deps/ (once)
make compile      # byte-compile, warnings are errors
make unit         # fast unit tests, no Lean needed
make integration  # end-to-end tests against a real `lake serve` (needs elan)
make infoview     # the hosted infoview in headless Chrome (needs elan, node, Chrome)
make checkdoc     # docstring conventions
make lint         # package-lint (advisory)
```

To run the suite against other dependency versions (say, the newest
Eglot), point `LEAN4_TEST_DEPS_DIR` at another `package-user-dir`.

The integration tests create a throwaway Lake project using the `lean` on
your `PATH` (override with `LEAN4_TEST_TOOLCHAIN`).
