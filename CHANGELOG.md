# Changelog

All notable changes to this fork of `lean4-mode` are listed here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

This fork is based on [ghseeli/lean4-mode](https://github.com/ghseeli/lean4-mode)
at commit `1d83698`, itself the Eglot port of `lean4-mode`
(bustercopley → ultronozm → ghseeli).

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
  buffer or `lean-search` results, and isearch (including evil's `/`),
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

[1.3.0]: https://github.com/cjrl/lean4-mode/compare/f6c34f7...main
[1.2.0]: https://github.com/cjrl/lean4-mode/compare/1d83698...f6c34f7
