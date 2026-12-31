# Changelog

All notable changes to this fork of `lean4-mode` are listed here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

This fork is based on [ghseeli/lean4-mode](https://github.com/ghseeli/lean4-mode)
at commit `1d83698`, itself the Eglot port of `lean4-mode`
(bustercopley → ultronozm → ghseeli).

## [Unreleased]

### Added
- `C-c C-t` (`lean4-accept-suggestion`) applies the "Try this" on the
  current line; with a prefix argument it lists them (`lean4-actions.el`).
  In the infoview, `RET` on a suggestion or another link clicks it.
- A ⚒ after the last line of a proof that leaves goals unsolved, as in VS
  Code. `lean4-show-unsolved-goals` changes or removes it.
- `C-c C-u` (`lean4-import-unknown`) imports the modules of all unknown
  names that only one module has, and `C-c C-q` (`lean4-format-buffer`)
  formats the file, with Lean 4.38 or newer. Eglot's code actions and
  renaming have keys: `C-c C-x` and `C-c C-e`.
- In the infoview, `s` selects a term for widgets such as `conv?`, as
  shift-click does, or after `v` the smallest term that holds the selected
  text; `S` unselects all.
- `C-c C-y` (`lean4-show-imports`) shows what a file imports, or what
  imports it, as a tree (`lean4-hierarchy.el`; Lean 4.22 or newer).
- `C-c C-v` (`lean4-compare-goals`) pins the goals at point and shows how
  those at the cursor differ, down to the words (`lean4-compare.el`).
- Project commands (`lean4-project.el`): create or download a project,
  choose its version of Lean, update a dependency, remove what was built,
  and fetch the Mathlib cache for the current file only.
- `C-c C-p` (evil's `gK`, `lean4-peek-definition`) shows the source of the
  definition at point in a popup, without leaving your code or opening the
  file (`lean4-peek.el`). `j`/`k` scroll, `RET` goes there, `q` closes it.
- `C-c C-o` (evil's `gD`, `lean4-show-definition-other-window`) opens the
  definition in another window and leaves the cursor where it is.
  `C-x 4 .` goes there too. Neither takes the goals' window.
- `M-.` (evil's `gd`) on a name in backticks in a docstring or comment goes
  to its definition; for a tactic, to its syntax. Hovering such names now
  works in ordinary comments (`--`, `/- -/`) too, not only in docstrings.
- Hovering a name in backticks in a docstring, with the mouse or through
  eldoc, shows its signature and documentation, as hovering it in code
  does, instead of what a docstring is (`lean4-docstring.el`). It knows
  parameters, constants (through namespaces and `open`s) and tactics, in
  plain and Verso docstrings, and shows nothing for the rest. The first
  lookup starts a second Lean process with the file's imports, closed
  after `lean4-docstring-idle-time` (5 minutes); `lean4-docstring-lookup`
  turns it off.
- `C-M-a`/`C-M-e` (`beginning-of-defun`/`end-of-defun`) move between
  declarations (theorem, lemma, def, instance, ...), so evil's `[[`, `]]`,
  `[]` and `][` do too, and `C-M-h` marks a declaration with its docstring.
- Hover popups in the code, as in the infoview: rest the mouse on a term
  and the whole term is highlighted while a popup below it shows its
  signature (with Lean's highlighting) and documentation, in your theme's
  colours (`lean4-hover.el`). `lean4-hover-popup` can show it for the term
  at point too; `lean4-hover-delay` sets the wait (0.5 s). It follows the
  mouse through `help-echo` and briefly tracked motion, never by asking the
  window system on a timer, which delays the xwidget infoview.
- The infoview has a text cursor, so it reads like any other buffer:
  `hjkl`, words, lines, counts, search, `v`/`V` selection and `y` copies
  with evil's keys (Emacs's without evil); `K` shows the type of the term
  under it. `C-c C-t` (or `lean4-infoview-cursor`) switches back to
  jumping between terms.
- The infoview follows your Emacs theme when it changes and scales its
  text with `C-x C-+`/`C-x C--` (or `+`/`-`). `gd` on a hypothesis goes to
  where the proof introduced it, and `C-o` (evil) or `M-,` comes back.
  Editing keys say the infoview is read-only, and evil-collection's web
  page keys, which would open other URLs or close it, do nothing.
  The xwidget buffer no longer shows "WebKit: Lean Infoview" as a
  header line.
- Statements only (`lean4-fold.el`): `C-c C-s` folds every proof and
  definition body, leaving the statements, and `C-c C-f` folds the
  declaration at point. Folds show how many lines they hide and flag a
  hidden `sorry`; clicking or Isearch opens them; Evil's fold keys work.
- `C-c C-w` (`lean4-show-callers`) shows the call hierarchy of the
  declaration at point (Eglot 1.18 or newer).
- `C-c C-a` (`lean4-insert-hints`) writes the inlay hints on the current
  line (automatically bound implicits) into the text.
- Breadcrumbs and the sticky statement (`lean4-sticky.el`): the header
  line shows the namespaces, sections and declaration around point, as
  clickable crumbs; a window scrolled into a declaration pins its whole
  statement at the top, eliding the middle of long ones, in a child frame
  floating over the text as VS Code's sticky scroll does, so scrolling is
  unaffected. From a local scan of the file, checked against
  all of Mathlib (2 ms per file on average).
- Semantic highlighting (`lean4-semantic.el`): local names, keywords and
  tactics, fields and recursive calls are coloured as the server
  classifies them, and `sorry`, `admit`, `stop` and `#exit` are flagged.
  Only the visible text (plus a margin) is requested, asynchronously and
  once Emacs is idle; replies for an outdated buffer are dropped.
  `lean4-semantic-highlighting` turns it off.
- `lean4-server-has-widgets` (default `t`) decides whether the server is
  told the client renders widgets. With it on, the server sends trace
  messages as collapsible trees whose plain text is only `(trace)`, so
  Flymake and the goal buffer don't show trace contents; set it to `nil`
  for plain-text traces, at the cost of message widgets in the infoview.
- Files outside any Lean project (a scratch file, say) get a server:
  `lean --server` with elan's default toolchain, one per directory, as
  in VS Code. `lean4-standalone-server-command` sets the command; `nil`
  restores the old behaviour of starting none.
- `make test-eglot-latest` compiles and runs every suite against the
  newest Eglot on GNU ELPA, kept apart in `.deps-latest/`; CI runs it on
  Emacs 30.2 as well as the built-in Eglot.

### Changed (affects existing setups)
- The infoview package is no longer downloaded without asking: the first
  `lean4-infoview-open` or `lean4-infoview-toggle` asks. After a no, opening
  it from a hook stays quiet for the session; the commands ask again.
  `M-x lean4-infoview-install` downloads it without a question.
- File progress looks like VS Code's: a thin bar in your theme's warning
  colour at the edge of the fringe, shown only once Lean has been at it
  for `lean4-file-progress-delay` (0.5 s), instead of a full-width
  navajo-white or red fringe; the mode line shows how far along the file
  is (`Lean 4 ⋯64%`). A fatal error no longer paints the file red: a
  header line says Lean stopped processing it, with a button to restart.
  `lean4-show-file-progress` now takes `both` (the default), `fringe`,
  `mode-line` or nil; t still means `both`. The stale-imports button now
  reads [Restart file].

### Fixed
- Lean's messages no longer break after the package is compiled against a
  newer Flymake than Emacs runs, as straight.el may do.
- In the infoview, keys typed right after `K` or `Escape` are no longer
  undone: the cursor could jump back to where it was when the hover opened
  or closed.
- Quitting Emacs no longer asks whether to kill the infoview's connections.
- Selecting text with the mouse in a Lean file no longer gets stuck, nor
  leaves mouse tracking on for the rest of the session, which made every
  mouse movement a command.
- An abbreviation typed first in an ivy prompt, such as `\alpha` in
  `counsel-rg`, now becomes its symbol, as it already did after other text.
- The pinned statement no longer flickers when scrolling fast through
  short declarations: it is hidden above `lean4-sticky-fast-scroll` lines
  per second (20) and comes back once the scrolling slows or stops.
- The goal buffer no longer stays empty when the package was compiled
  against another version of Flymake than Emacs runs, as straight.el may do.
- A red (or orange) processing bar could stay in the fringe for good if
  the major mode ran again while it was shown (`revert-buffer`,
  `normal-mode`), and ✓ marks piled up, one more per line each time.
  Both are now found by an overlay property, not a buffer-local list.
- The goal buffer could open a second RPC session when a refresh started
  while another was still connecting (Emacs runs timers while it waits).
- A hovered or selected term in the infoview is readable under themes whose
  region has a light background and a dark foreground, such as Solarized
  Dark: the term now takes the region's foreground as well.
- Eldoc in Flymake's diagnostics list (`C-c C-l`) signalled
  `wrong-type-argument flymake--diag` instead of showing the full message.
- The infoview no longer fails on deeply nested goals and messages, such as
  a sum of a dozen terms: `json-serialize` stops at 50 levels, so deeper
  replies to the page are now encoded without it.
- Going to a definition outside any Lean project (the core library in
  the toolchain, say) left that file without a server, so it had no
  goals, hovers or diagnostics and the infoview could not show it. Such
  files are now managed by the server of the buffer you came from, for
  `M-.`, the goal buffer and the infoview's go to definition alike.
- The infoview now switches to a newly visited Lean file as soon as
  Eglot manages it, instead of waiting for the next command.

## [1.6.0] - 2026-12-11

### Added
- **The real infoview** (`lean4-infoview.el`): `lean4-infoview-open`,
  `-toggle`, `-stop` show the VS Code infoview (`@leanprover/infoview`
  0.15.0) for the current Lean buffer.
  - Emacs implements the infoview's editor API: it serves the page from a
    local HTTP server, receives the page's calls as POSTs and sends
    replies, notifications and calls as Server-Sent Events. Requests go
    to the Lean server over Eglot's connection; server and client
    notifications (diagnostics, progress, `didChange`, ...) are duplicated
    to the page; RPC sessions are kept alive; the cursor is followed.
  - "Try this" (`insertText`, `applyEdit`), go to definition
    (`showDocument`), restart file, copy, pinning and the other infoview
    actions work.
  - Shown in an xwidget buffer (side window) when Emacs has xwidgets, else
    in a Chrome/Chromium `--app` window or the default browser
    (`lean4-infoview-display`, `lean4-infoview-browser-program`).
  - The theme follows Emacs: the infoview's VS Code color and font
    variables are generated from your faces.
  - The package is downloaded from the npm registry on first use, pinned
    (`lean4-infoview-package-version`) and checked against its sha512
    integrity before unpacking.
  - **Keyboard layer**: `j`/`k` (next/previous term), `l`/`h` (into/out
    of a term), `w`/`b` (siblings), `gg`/`G`, `K`/`RET` (hover; again
    inside it for nested hovers), `q`/`ESC` (close), `gd` (go to
    definition), `y` (copy), `za`/`TAB` (fold), `P` (pin), `A` (all
    messages), `c` (copy goals to a comment). In a browser window the page
    handles the keys; in an xwidget buffer `lean4-infoview-keys-mode`
    binds them as Emacs/evil keys (taking precedence over evil-collection).
- `make infoview`: end-to-end tests with the real Lean server and the real
  infoview in headless Chrome (driven over the DevTools protocol), also
  run in CI. They pass with Eglot 1.17, 1.18 and 1.26 (whose
  `eglot--apply-workspace-edit` takes the server as a new first argument).

### Fixed (during development, seen in CI)
- On slow machines the infoview could stay at "Waiting for Lean server to
  start...": it fired `serverRestarted` before React had run the effect
  that listens for it. The page now reports ready only after the
  infoview's first subscription (i.e. after its effects ran), and calls
  into the infoview run one at a time, as in VS Code. Reproduced and
  verified with Chrome CPU throttling (`LEAN4_TEST_CPU_THROTTLE`), which
  CI now also runs.

- The local HTTP server answered one request per connection and dropped any
  further request sent on it (pipelined, or on a reused connection). It now
  keeps connections open and answers every request. The page also reopens
  its event stream if it has not connected within 5 s, and reports its
  JavaScript errors to `*Messages*` (WebKit in an xwidget has no console).
- Showing the infoview in an xwidget no longer deletes the selected window
  (it failed when that was the only window).

### Changed (affects existing setups)
- The client sends `initializationOptions.hasWidgets`, as VS Code does,
  so messages carry their interactive parts (such as the `[apply]` button
  of "Try this"). In Flymake's plain-text messages, widget parts no longer
  show their fallback text (e.g. "[apply]").

### Notes
- With a working GPU (seen with NVIDIA), WebKitGTK's DMA-BUF renderer makes
  Emacs abort when an xwidget is created, even with the patch below. Set
  `WEBKIT_DISABLE_DMABUF_RENDERER=1` in Emacs's environment (it must be in
  the process environment before WebKit starts; `setenv` from Lisp is too
  late), or patch `Fmake_xwidget` to `g_setenv` it.
- Emacs 30 refuses to build xwidgets against WebKitGTK ≥ 2.41.92. Upstream
  fixed this on master in `4e855f90d1` ("xwidgets: re-enable with newer
  webkit2gtk", bug#80728) by turning off hardware acceleration; that patch
  applies cleanly to the emacs-30 branch.

## [1.5.0] - 2026-12-11

### Changed (affects existing setups)
- RET is bound to `lean4-newline-and-indent` and DEL to
  `lean4-delete-backward-indentation` in `lean4-mode-map` (evil's insert
  state does not bind them, so they apply there too).
- TAB on a blank line (and evil's `o`) uses the same context-aware
  indentation as RET, not just the previous line's.

### Added
- **Local import completion** (`lean4-imports.el`): module names on
  `import` lines (also `public`/`meta import`, several per line) come
  from the project's sources, its `.lake/packages` and the toolchain
  library, one name segment at a time, annotated with `…` where deeper
  modules exist. In a Mathlib checkout: collecting all 12068 modules takes
  ~0.1 s once (and is done in the background when a file is opened), and
  each keystroke ~0.1-0.2 ms. The server needed 3.9 s for the first
  request and ~100 ms with 8328 candidates for every keystroke after it.
  `lean4-import-completion`, `lean4-import-cache-ttl`,
  `lean4-imports-refresh`.
- **Context-aware newlines** (`lean4-new-line-indentation`): one step
  deeper after a line ending in `by`, `do`, `where`, `then`, `else`,
  `calc`, `from`, `:=`, `=>`, `↦` or `<|`; the content column after a `·`
  bullet; two steps when continuing a declaration's signature; otherwise
  the line above. Trailing `--` comments are ignored.
- **Indentation-aware DEL**: in leading whitespace, delete back to the
  previous indentation step.
- `lean4-indent-offset` (it was documented but did not exist).

### Fixed
- Evil's `o`/`O` after a top-level line (an `import`, `open`, a finished
  `def`, ...) indented the new line by 2: when the context indentation was
  0, the cycling indenter took over. Now only an explicit TAB on a blank
  line at column 0 cycles.

## [1.4.0] - 2026-12-11

Measured with `make bench` on a 1565-line Mathlib file
(`MeasureTheory/Measure/MeasureSpace.lean`, Eglot 1.18): time spent
handling server notifications while it elaborates went from 597 ms to
about 45 ms, and the JSON the server sends from 7.8 MB to 3.4 MB (5.0 to
1.6 MB per edit).

### Changed (affects existing setups)
- Edits are sent to the server after 0.1 s of idle time instead of
  Eglot's 0.5 s (`lean4-send-changes-delay`, buffer-local), so Lean starts
  re-elaborating sooner.
- The goal display follows point after 0.15 s instead of 0.3 s
  (`lean4-idle-delay`).

### Performance
- Advertise `lean.incrementalDiagnosticSupport`: while a file elaborates
  the server sends only new diagnostics instead of the whole growing set
  (which includes every "goals accomplished" message) each time. Reports
  are merged per document version; a late increment for an older version
  is ignored.
- Progress notifications find their buffer through a cache instead of
  comparing file names (`file-equal-p`) for every message: 491 ms → 10 ms.
- The goal display is refreshed on idle only when point or the buffer
  changed, not every idle period (43 → 1 requests over 3 s idle).
- The goal buffer is not rebuilt when its contents would be identical,
  which also keeps folded sections and scroll position.
- Proof check marks are redrawn only when they change, and all line
  positions are found in one pass through the buffer (79 → 6 ms).
- Progress bars convert all their ranges in one pass
  (`lean4-lsp-ranges-to-regions`): 17.5 → 3 ms.

### Added
- `make bench FILE=...` reports server traffic, time in each handler,
  and the cost of idling and editing on a real file.

## [1.3.0] - 2026-12-11

### Changed (affects existing setups)
- **Unicode input no longer uses an input method by default.** `\alpha`
  is converted by `lean4-abbrev-mode` instead of the Quail "Lean" input
  method. Set `lean4-input-method` to `quail` to get the old behavior.
- `C-c C-k` runs `lean4-describe-input` (instead of `quail-show-key`),
  which works for both input styles.
- `indent-region` (and evil's `=`) no longer re-runs the cycling line
  indenter over every line, which shuffled code; it now only clears
  whitespace on blank lines.

### Added
- **VS Code style abbreviations** (`lean4-abbrev-mode`), using the VS Code
  table:
  - Unambiguous abbreviations are replaced as soon as they are typed
    (`\alpha` → `α`). Ambiguous ones (`\to`, which could become `\to_s`)
    are replaced when a character that cannot continue them is typed (it
    is kept), when point moves away, or when evil's insert state is left.
  - `\\` gives a literal backslash. Nothing is converted inside strings.
  - Pair abbreviations put point inside: `\<>` → `⟨|⟩`, plus `\<<>>`,
    `\[[]]`, `\norm`, `\ceil` and `\floor`
    (`lean4-abbrev-pair-abbreviations`). The character that ends an
    ambiguous pair moves inside it.
  - `lean4-abbrev-user-abbreviations` for your own abbreviations, with
    `$CURSOR` marking where point goes.
  - A `completion-at-point` source for `\…` prefixes, annotated with the
    resulting symbol (works with company-capf, corfu, ...).
  - Works with evil, key-chord and company, since `input-method-function`
    is never touched.
- **Abbreviations in the minibuffer and isearch** (`lean4-abbrev-global-mode`,
  enabled by `lean4-mode`): prompts opened from Lean buffers, the goal
  buffer or `lean4-find` results, and isearch (including evil's `/`),
  convert abbreviations as you type. Controlled by `lean4-abbrev-elsewhere`
  (`lean`, `t` or `nil`). `lean4-abbrev-convert-string` applies the same
  rules to a string.
- **Typing hints**: eldoc (and so eldoc-box) shows how to type the symbol
  at point, e.g. `∀  \forall \all`, after the server's hover, in Lean
  buffers and the goal buffer (`lean4-abbrev-show-hint`).
- **Goal diffs**: in widget mode the goal buffer highlights what the
  tactic at point is about to change (`lean4-info-diff-removed`) or has
  just changed (`lean4-info-diff-inserted`) (`lean4-info-show-diffs`).
- **Goal filters**: `lean4-info-toggle-filter` hides instances, types,
  `let` values or inaccessible hypotheses (`lean4-info-hide-instances`,
  `-types`, `-let-values`, `-inaccessible`).
- **Go to definition from the goal buffer**: `M-.` (or evil's `gd`) on a
  subterm jumps to its definition through an xref backend;
  `lean4-info-goto-type-definition` jumps to its type.
- **Proof check marks**: a ✓ in the fringe marks each declaration whose
  proof is complete (`lean4-show-goals-accomplished`). The client now
  advertises `lean.silentDiagnosticSupport`, and the resulting silent
  diagnostics are kept out of Flymake.
- **Stale imports**: when the server reports that a file's imports are
  out of date, a header line offers to rebuild them
  (`lean4-stale-imports-action`: `notify`, `restart` or `nil`).

### Fixed
- `let` values were dropped from widget goals (`n : Nat := 3` showed as
  `n : Nat`).
- A goal subterm whose body was itself a tag rendered as nothing.
- The Flymake diagnostic advice rewrote diagnostics from every backend in
  every mode; it now only touches Lean buffers and files.
- With Flymake 1.4+, Lean diagnostics lost their origin and code and got
  leading spaces; the structured `(ORIGIN CODE MESSAGE)` form is now kept.
- Eglot 1.26 names diagnostic types `refactor-error` etc.; nothing in the
  mode depends on those names any more.

## [1.2.0] - 2026-12-11

### Changed (affects existing setups)
- `lean4-mode` now binds keys under `C-c C-…` by default: `C-c C-i`
  (info buffer), `C-c C-k`, `C-c C-d` (refresh dependencies), `C-c C-r`
  (restart server), `C-c C-b` (`lake build`) and `C-c C-l` (diagnostics).
- TAB on a blank line first jumps to the previous non-blank line's
  indentation, then cycles as before (`lean4-indent-blank-line-like-previous`).

### Added
- `lean4-server-command` and `lean4-server-arguments`, to pass flags such
  as `-M` and `-j` through `lake serve -- …`.
- `lean4-lake-build`: run `lake build` (`lean4-lake-build-command`) in the
  project root.
- `lean4-lake-cache-get`: stop only the current project's server, run
  `lake exe cache get`, then restart it.
- `lean4-restart-server` and `lean4-project-root`.
- Compilation error regexps for Lean and Lake messages, tolerant of
  Lake's ANSI colors, with Lean's 0-based columns converted; Lake's colors
  are rendered in the build buffers.
- Test suite and tooling: ERT unit tests, integration tests against a
  real `lake serve`, `make compile` (warnings are errors), `make checkdoc`,
  `make lint`, and GitHub Actions on Emacs 29.4, 30.2 and snapshot.
  `LEAN4_TEST_DEPS_DIR` runs the suite against other dependency versions.

### Performance
- Goals are fontified in one reused hidden buffer with mode hooks delayed,
  instead of a fresh major mode (running your whole `prog-mode-hook`) per
  goal on every refresh.
- In widget mode the RPC session is reused per server and document,
  instead of a synchronous `$/lean/rpc/connect` on every refresh; it
  reconnects when the session expires.
- Fringe progress overlays are tracked directly instead of scanning every
  overlay in the buffer.

### Fixed
- Diagnostic refreshes are coalesced per document. Previously a single
  global flag dropped the refresh of any other file whose diagnostics
  arrived within the same 50 ms.
- Loading `lean4-mode` before Flymake set `flymake-start-on-flymake-mode`
  and `flymake-start-on-save-buffer` to nil globally, disabling Flymake's
  auto-start in every other mode.
- Diagnostics no longer break on Emacs 31, where
  `jsonrpc--sync-request-alist` was removed.
- With an older Eglot and a newer Flymake (1.4+), Lean diagnostics were
  disabled in untrusted buffers; `eglot-flymake-backend` is now marked safe.
- "Try this" code actions no longer error when an action has no
  `documentChanges` or edits.
- The menu's Customize entry and several faces used the wrong `lean`
  group instead of `lean4`.
- The package now declares the Eglot ≥ 1.17 dependency it already
  relied on.

[1.6.0]: https://github.com/cjrl/lean4-mode/compare/fe3733d...main
[1.5.0]: https://github.com/cjrl/lean4-mode/compare/abc3065...fe3733d
[1.4.0]: https://github.com/cjrl/lean4-mode/compare/402f1d9...abc3065
[1.3.0]: https://github.com/cjrl/lean4-mode/compare/f6c34f7...402f1d9
[1.2.0]: https://github.com/cjrl/lean4-mode/compare/1d83698...f6c34f7
