;;; lean4-integration-test.el --- End-to-end tests with a real Lean server -*- lexical-binding: t -*-

;;; Commentary:

;; These tests create a tiny Lake project in a temporary directory,
;; open it in `lean4-mode', and talk to a real `lake serve'.  They are
;; skipped when `lake' is not on PATH.  Run with `make integration'.
;;
;; The toolchain is taken from LEAN4_TEST_TOOLCHAIN, or else from the
;; version of `lean' on PATH, so no download is needed locally.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'lean4-mode)

(defconst lean4-itest-timeout (string-to-number (or (getenv "LEAN4_TEST_TIMEOUT") "60"))
  "Seconds to wait for the Lean server before failing.")

(defconst lean4-itest-source "\
theorem and_swap (p q : Prop) (hp : p) (hq : q) : q ∧ p := by
  constructor
  · exact hq
  · exact hp

#check Nat.succ

def broken : Nat := undefinedThing

example (a b c : Nat) (h : a = b) (h2 : b = c) : a = c := by
  rw [h]
  exact h2

example : True := by
  let n := 3
  trivial

example (a b : Nat) (h : a = b) : b = a := by
  exact?

/-- Not `Nat.succ`: gives `x` back. -/
def idish (x : α) : α := x

theorem swap_again (p q : Prop) (hp : p) (hq : q) : q ∧ p :=
  and_swap p q hp hq
"
  "Contents of the test project's Demo.lean.")

(defvar lean4-itest--project nil
  "Directory of the shared test project, created on first use.")

(defun lean4-itest--toolchain ()
  "Return the toolchain string for the test project."
  (or (getenv "LEAN4_TEST_TOOLCHAIN")
      (with-temp-buffer
        ;; Only stdout: elan reports its own updates, versions and all,
        ;; on stderr.
        (call-process "lean" nil '(t nil) nil "--version")
        (goto-char (point-min))
        (when (re-search-forward "^Lean (version \\([0-9][^ ,]*\\)" nil t)
          (concat "leanprover/lean4:v" (match-string 1))))))

(defun lean4-itest--project ()
  "Return the shared test project directory, creating it if needed."
  (unless lean4-itest--project
    (let ((dir (file-name-as-directory (make-temp-file "lean4-itest-" t))))
      (with-temp-file (expand-file-name "lean-toolchain" dir)
        (insert (lean4-itest--toolchain) "\n"))
      (with-temp-file (expand-file-name "lakefile.toml" dir)
        (insert "name = \"demo\"\ndefaultTargets = [\"Demo\"]\n\n"
                "[[lean_lib]]\nname = \"Demo\"\n"))
      (with-temp-file (expand-file-name "Demo.lean" dir)
        (insert lean4-itest-source))
      (make-directory (expand-file-name "Demo" dir))
      (with-temp-file (expand-file-name "Demo/Helper.lean" dir)
        (insert "def helper : Nat := 1\n"))
      (with-temp-file (expand-file-name "Demo/User.lean" dir)
        (insert "import Demo.Helper\n\ntheorem uses : helper = 1 := by\n  rfl\n"))
      (add-hook 'kill-emacs-hook (lambda () (delete-directory dir t)))
      (setq lean4-itest--project dir)))
  lean4-itest--project)

(defun lean4-itest--wait-until (pred what)
  "Process events until PRED returns non-nil; fail naming WHAT on timeout."
  (let ((deadline (+ (float-time) lean4-itest-timeout))
        result)
    (while (and (not (setq result (funcall pred)))
                (< (float-time) deadline))
      (accept-process-output nil 0.1))
    (or result (ert-fail (format "Timed out waiting for %s" what)))))

(defmacro lean4-itest-with-demo (&rest body)
  "Visit Demo.lean with a connected Lean server and run BODY there."
  (declare (indent 0) (debug (body)))
  `(progn
     (skip-unless (executable-find "lake"))
     (let* ((file (expand-file-name "Demo.lean" (lean4-itest--project)))
            (buf (find-file-noselect file)))
       (unwind-protect
           (with-current-buffer buf
             (set-window-buffer (selected-window) buf)
             ;; `eglot-ensure' connects from `post-command-hook', which
             ;; never runs in batch mode.
             (run-hooks 'post-command-hook)
             (lean4-itest--wait-until #'eglot-current-server "server connection")
             (lean4-itest--wait-until
              (lambda () (seq-some #'lean4-itest--error-p (flymake-diagnostics)))
              "diagnostics")
             ,@body)
         (let ((server (with-current-buffer buf (eglot-current-server))))
           (kill-buffer buf)
           (when server
             (let ((inhibit-message t))
               (ignore-errors (eglot-shutdown server)))))))))

(defun lean4-itest--error-p (diag)
  "Return non-nil if flymake diagnostic DIAG is an error.
Check the LSP severity the server sent: Eglot's Flymake type symbols
differ between versions (`eglot-error', `refactor-error', ...)."
  (eql 1 (plist-get (alist-get 'eglot-lsp-diag (flymake-diagnostic-data diag))
                    :severity)))

(defun lean4-itest--goto (string)
  "Move point to the start of the first STRING in the buffer."
  (goto-char (point-min))
  (search-forward string)
  (goto-char (match-beginning 0)))

(defun lean4-itest--goal-buffer-text ()
  "Return the text of the info buffer, or nil if it is empty."
  (when-let* ((buf (get-buffer lean4-info-buffer-name)))
    (with-current-buffer buf
      (let ((s (buffer-substring-no-properties (point-min) (point-max))))
        (unless (string-empty-p s) s)))))

(ert-deftest lean4-itest-diagnostics ()
  (lean4-itest-with-demo
    (let* ((diags (flymake-diagnostics))
           (error (seq-find #'lean4-itest--error-p diags))
           (info (seq-find (lambda (d) (string-match-p "Nat.succ" (flymake-diagnostic-text d)))
                           diags)))
      (should error)
      (should (string-match-p "undefinedThing" (flymake-diagnostic-text error)))
      (should (= (line-number-at-pos (flymake-diagnostic-beg error)) 8))
      ;; The #check output is reported, on one line, in full.
      (should info)
      (should-not (string-search "\n" (flymake-diagnostic-text info))))))

(ert-deftest lean4-itest-plain-goals ()
  (lean4-itest-with-demo
    (let ((lean4-info-plain t)
          (lean4-info-refresh-even-if-invisible t))
      (lean4-ensure-info-buffer lean4-info-buffer-name)
      (lean4-itest--goto "exact hq")
      (with-current-buffer lean4-info-buffer-name
        (let ((inhibit-read-only t)) (erase-buffer)))
      (lean4-info-buffer-refresh)
      (let ((text (lean4-itest--wait-until #'lean4-itest--goal-buffer-text "plain goals")))
        (should (string-match-p "hq : q" text))
        (should (string-match-p "⊢ q" text))))))

(ert-deftest lean4-itest-widget-goals-reuse-rpc-session ()
  (lean4-itest-with-demo
    (let ((lean4-info-plain nil)
          (lean4-info-refresh-even-if-invisible t)
          (connects 0)
          (count-connects nil))
      (setq count-connects (lambda (_server method &rest _)
                            (when (eq method :$/lean/rpc/connect)
                              (cl-incf connects))))
      (lean4--rpc-reset)
      (advice-add 'jsonrpc-request :before count-connects)
      (unwind-protect
          (progn
            (lean4-ensure-info-buffer lean4-info-buffer-name)
            (dolist (target '("exact hq" "exact hp" "constructor"))
              (lean4-itest--goto target)
              (with-current-buffer lean4-info-buffer-name
                (let ((inhibit-read-only t)) (erase-buffer)))
              (lean4-info-buffer-refresh)
              (lean4-itest--wait-until #'lean4-itest--goal-buffer-text
                                       (format "widget goals at %s" target)))
            (should (string-match-p "⊢ q ∧ p" (lean4-itest--goal-buffer-text)))
            ;; Three refreshes in one file share a single RPC session.
            (should (= connects 1)))
        (advice-remove 'jsonrpc-request count-connects)))))

(ert-deftest lean4-itest-server-arguments-reach-lean ()
  (let ((lean4-server-arguments '("-M" "4096")))
    (lean4-itest-with-demo
      (let ((command (process-command (jsonrpc--process (eglot-current-server)))))
        (should (equal (last command 3) '("--" "-M" "4096")))))))

(defun lean4-itest--trace-text (has-widgets)
  "Return the Flymake texts for a simp trace, with HAS-WIDGETS."
  (let* ((lean4-server-has-widgets has-widgets)
         (file (expand-file-name "TraceText.lean" (lean4-itest--project)))
         buf)
    (with-temp-file file
      (insert "set_option trace.Meta.Tactic.simp.rewrite true in\n"
              "example (n : Nat) : n + 0 = n := by\n  simp\n"))
    (setq buf (find-file-noselect file))
    (unwind-protect
        (with-current-buffer buf
          (set-window-buffer (selected-window) buf)
          (run-hooks 'post-command-hook)
          (lean4-itest--wait-until #'eglot-current-server "server connection")
          (lean4-itest--wait-until
           (lambda ()
             (seq-some (lambda (d) (string-match-p "trace\\|Meta.Tactic"
                                                   (flymake-diagnostic-text d)))
                       (flymake-diagnostics)))
           "trace diagnostic")
          (mapconcat #'flymake-diagnostic-text (flymake-diagnostics) "\n"))
      (let ((server (with-current-buffer buf (eglot-current-server))))
        (kill-buffer buf)
        (when server
          (let ((inhibit-message t))
            (ignore-errors (eglot-shutdown server))))))))

(ert-deftest lean4-itest-has-widgets-controls-trace-text ()
  "Without `hasWidgets', Flymake shows trace contents, not \"(trace)\"."
  (skip-unless (executable-find "lake"))
  (should (string-search "(trace)" (lean4-itest--trace-text t)))
  (let ((plain (lean4-itest--trace-text nil)))
    (should (string-search "Nat.add_zero" plain))
    (should-not (string-search "(trace)" plain))))

;; Not `lean4-itest-with-demo': this file is outside any project.
(ert-deftest lean4-itest-standalone-file-gets-a-server ()
  "A file outside any Lean project is checked by `lean --server'."
  (skip-unless (executable-find "lean"))
  (let* ((dir (make-temp-file "lean4-scratch" t))
         (file (expand-file-name "Scratch.lean" dir))
         buf)
    (with-temp-file file
      (insert "theorem t : 1 + 1 = 2 := rfl\n#eval undefinedThing\n"))
    (should-not (lean4--find-root file))
    (setq buf (find-file-noselect file))
    (unwind-protect
        (with-current-buffer buf
          (set-window-buffer (selected-window) buf)
          (run-hooks 'post-command-hook)
          (lean4-itest--wait-until #'eglot-current-server "a standalone server")
          (should (equal (seq-take (process-command
                                    (jsonrpc--process (eglot-current-server)))
                                   2)
                         '("lean" "--server")))
          (lean4-itest--wait-until
           (lambda () (seq-some #'lean4-itest--error-p (flymake-diagnostics)))
           "diagnostics in the scratch file")
          (should (string-match-p
                   "undefinedThing"
                   (flymake-diagnostic-text
                    (seq-find #'lean4-itest--error-p (flymake-diagnostics))))))
      (let ((server (with-current-buffer buf (eglot-current-server))))
        (kill-buffer buf)
        (when server
          (let ((inhibit-message t))
            (ignore-errors (eglot-shutdown server)))))
      (delete-directory dir t))))

(ert-deftest lean4-itest-no-standalone-server-when-disabled ()
  "With `lean4-standalone-server-command' nil, no server starts."
  (let* ((lean4-standalone-server-command nil)
         (dir (make-temp-file "lean4-scratch" t))
         (file (expand-file-name "Scratch.lean" dir))
         buf)
    (with-temp-file file (insert "#check Nat\n"))
    (setq buf (find-file-noselect file))
    (unwind-protect
        (with-current-buffer buf
          (run-hooks 'post-command-hook)
          (should-not (eglot-current-server)))
      (kill-buffer buf)
      (delete-directory dir t))))

(defun lean4-itest--semantic-face-at (string &optional offset)
  "Return the semantic face on the first STRING (plus OFFSET chars)."
  (save-excursion
    (lean4-itest--goto string)
    (forward-char (or offset 0))
    (seq-some (lambda (ov) (and (overlay-get ov 'lean4-semantic) (overlay-get ov 'face)))
              (overlays-at (point)))))

(defun lean4-itest--semantic-fetch ()
  "Fetch semantic tokens for the whole buffer and wait for them."
  (let ((lean4-semantic-margin 10000))
    (lean4-semantic-fetch))
  (lean4-itest--wait-until (lambda () (not lean4-semantic--in-flight)) "semantic tokens")
  (should (seq-some (lambda (ov) (overlay-get ov 'lean4-semantic))
                    (overlays-in (point-min) (point-max)))))

(ert-deftest lean4-itest-semantic-highlighting ()
  (lean4-itest-with-demo
    (should lean4-semantic-mode)
    (lean4-itest--semantic-fetch)
    ;; Hypotheses are local names; tactics are keywords.
    (should (eq (lean4-itest--semantic-face-at "exact hq" 6) 'lean4-semantic-variable-face))
    (should (eq (lean4-itest--semantic-face-at "rw [h]" 4) 'lean4-semantic-variable-face))
    (should (eq (lean4-itest--semantic-face-at "constructor") 'lean4-semantic-keyword-face))
    ;; Global constants are not classified.
    (should-not (lean4-itest--semantic-face-at "Nat.succ" 4))))

(ert-deftest lean4-itest-semantic-sorry-like-and-wide-characters ()
  "`stop' is flagged, and columns after non-BMP characters are right."
  (skip-unless (executable-find "lake"))
  (let* ((file (expand-file-name "Semantic.lean" (lean4-itest--project)))
         buf)
    (with-temp-file file
      (insert "example (𝓧 : Nat) (h𝓧 : 𝓧 = 1) : 𝓧 = 1 := by exact h𝓧\n"
              "example : 1 = 1 := by\n  stop\n  rfl\n"))
    (setq buf (find-file-noselect file))
    (unwind-protect
        (with-current-buffer buf
          (set-window-buffer (selected-window) buf)
          (run-hooks 'post-command-hook)
          (lean4-itest--wait-until #'eglot-current-server "server connection")
          (lean4-itest--wait-until (lambda () lean4-semantic-mode) "semantic mode")
          (lean4-itest--semantic-fetch)
          (should (eq (lean4-itest--semantic-face-at "stop") 'lean4-semantic-sorry-face))
          ;; The overlay on the last h𝓧 covers exactly that name.
          (goto-char (point-min))
          (search-forward "exact ")
          (let ((ov (seq-find (lambda (ov) (overlay-get ov 'lean4-semantic))
                              (overlays-at (point)))))
            (should ov)
            (should (equal (buffer-substring-no-properties (overlay-start ov) (overlay-end ov))
                           "h𝓧"))
            (should (eq (overlay-get ov 'face) 'lean4-semantic-variable-face))))
      (let ((server (with-current-buffer buf (eglot-current-server))))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)
        (when server
          (let ((inhibit-message t))
            (ignore-errors (eglot-shutdown server))))))))

(ert-deftest lean4-itest-lake-build-errors-are-navigable ()
  (skip-unless (executable-find "lake"))
  (let* ((default-directory (lean4-itest--project))
         (lean4-lake-build-command "lake build")
         (compilation-buffer nil)
         (done nil))
    (cl-letf (((symbol-function 'save-some-buffers) #'ignore))
      (with-temp-buffer
        (setq buffer-file-name (expand-file-name "Demo.lean" default-directory))
        (setq compilation-buffer (lean4-lake-build))
        (setq buffer-file-name nil)))
    (with-current-buffer compilation-buffer
      (add-hook 'compilation-finish-functions (lambda (&rest _) (setq done t)) nil t))
    (lean4-itest--wait-until (lambda () done) "lake build")
    (with-current-buffer compilation-buffer
      (goto-char (point-min))
      ;; Skip the info message from #check; find the first real error.
      (let (msg)
        (while (progn (compilation-next-error 1)
                      (setq msg (get-text-property (point) 'compilation-message))
                      (/= (compilation--message->type msg) 2)))
        (should (string-match-p "undefinedThing"
                                (buffer-substring (point) (line-end-position))))
      (let* ((loc (compilation--message->loc msg)))
        (should (equal (file-name-nondirectory
                        (caar (compilation--loc->file-struct loc)))
                       "Demo.lean"))
        (should (= (compilation--loc->line loc) 8))
        ;; Lean's 0-based column 20 is compile.el's 1-based column 21:
        ;; the start of "undefinedThing".
        (should (= (compilation--loc->col loc) 21)))))
    (kill-buffer compilation-buffer)))

;;;; Goal display, markers, imports

(defun lean4-itest--show-goals-at (target)
  "Show widget goals at the start of TARGET; return the goal buffer text."
  (lean4-ensure-info-buffer lean4-info-buffer-name)
  (lean4-itest--goto target)
  (with-current-buffer lean4-info-buffer-name
    (let ((inhibit-read-only t)) (erase-buffer)))
  (lean4-info-buffer-refresh)
  (lean4-itest--wait-until #'lean4-itest--goal-buffer-text
                           (format "goals at %s" target)))

(defun lean4-itest--face-at-goal-text (regexp group)
  "Return the faces at match GROUP of REGEXP in the goal buffer."
  (with-current-buffer lean4-info-buffer-name
    (goto-char (point-min))
    (re-search-forward regexp)
    (ensure-list (get-text-property (match-beginning group) 'face))))

(ert-deftest lean4-itest-goals-accomplished-marks ()
  (lean4-itest-with-demo
    ;; The first theorem's proof is complete; the error in `broken' is
    ;; not a tactic proof and gets no mark.
    (lean4-itest--wait-until (lambda () lean4-markers--overlays) "goal marks")
    (let ((lines (mapcar (lambda (ov) (line-number-at-pos (overlay-start ov)))
                         lean4-markers--overlays)))
      (should (memq 1 lines))
      (should-not (memq 8 lines)))
    ;; The silent "Goals accomplished!" messages stay out of Flymake.
    (should-not (seq-some (lambda (d) (string-search "Goals accomplished"
                                                      (flymake-diagnostic-text d)))
                          (flymake-diagnostics)))))

(ert-deftest lean4-itest-goal-diffs ()
  (lean4-itest-with-demo
    (let ((lean4-info-plain nil)
          (lean4-info-show-diffs t)
          (lean4-info-refresh-even-if-invisible t))
      (let ((text (lean4-itest--show-goals-at "rw [h]")))
        (should (string-match-p "⊢ a = c" text)))
      ;; `rw [h]' is about to change the `a' in the goal.
      (should (memq 'lean4-info-diff-removed
                    (lean4-itest--face-at-goal-text "⊢ \\(a\\) = c" 1)))
      (should-not (memq 'lean4-info-diff-removed
                        (lean4-itest--face-at-goal-text "⊢ a = \\(c\\)" 1))))))

(ert-deftest lean4-itest-let-values-in-widget-goals ()
  (lean4-itest-with-demo
    (let ((lean4-info-plain nil)
          (lean4-info-refresh-even-if-invisible t))
      (should (string-match-p "n : Nat := 3" (lean4-itest--show-goals-at "trivial"))))))

(ert-deftest lean4-itest-goal-buffer-goto-definition ()
  (lean4-itest-with-demo
    (let ((lean4-info-plain nil)
          (lean4-info-refresh-even-if-invisible t))
      (lean4-itest--show-goals-at "exact h2")
      (with-current-buffer lean4-info-buffer-name
        (goto-char (point-min))
        (search-forward "Nat")
        (backward-char 1)
        (let* ((backend (xref-find-backend))
               (xrefs (xref-backend-definitions
                       backend (xref-backend-identifier-at-point backend)))
               (file (xref-file-location-file (xref-item-location (car xrefs)))))
          (should (eq backend 'lean4-info))
          (should (string-suffix-p "Init/Prelude.lean" file)))))))

(ert-deftest lean4-itest-stale-imports-notice ()
  (skip-unless (executable-find "lake"))
  (let* ((root (lean4-itest--project))
         (lean4-stale-imports-action 'notify)
         (user (find-file-noselect (expand-file-name "Demo/User.lean" root)))
         (helper nil)
         (inhibit-message t))
    (unwind-protect
        (progn
          (with-current-buffer user
            (set-window-buffer (selected-window) user)
            (run-hooks 'post-command-hook)
            (lean4-itest--wait-until #'eglot-current-server "server connection")
            (lean4-itest--wait-until (lambda () lean4-markers--overlays)
                                     "User.lean to elaborate"))
          ;; Change the dependency and save it.
          (setq helper (find-file-noselect (expand-file-name "Demo/Helper.lean" root)))
          (with-current-buffer helper
            (run-hooks 'post-command-hook)
            (goto-char (point-min))
            (search-forward ":= 1")
            (replace-match ":= 2")
            (save-buffer))
          (with-current-buffer user
            (lean4-itest--wait-until (lambda () lean4-markers--stale) "stale imports report")
            (lean4-itest--wait-until (lambda () (stringp header-line-format)) "header line")
            (should (string-match-p "Imports are out of date" header-line-format))
            ;; Rebuilding clears the notice, and the proof now fails.
            (lean4-refresh-file-dependencies)
            (lean4-itest--wait-until (lambda () (not lean4-markers--stale)) "fresh diagnostics")
            (lean4-itest--wait-until (lambda () (seq-some #'lean4-itest--error-p (flymake-diagnostics)))
                                     "the error from the changed dependency")
            (should-not (stringp header-line-format))))
      (when helper
        (with-current-buffer helper
          (goto-char (point-min))
          (when (search-forward ":= 2" nil t) (replace-match ":= 1") (save-buffer)))
        (kill-buffer helper))
      (let ((server (with-current-buffer user (eglot-current-server))))
        (kill-buffer user)
        (when server (ignore-errors (eglot-shutdown server)))))))

(ert-deftest lean4-itest-import-completion-is-local ()
  "Import lines complete from the file system, without asking the server."
  (skip-unless (executable-find "lake"))
  (lean4-imports-refresh)
  (let* ((root (lean4-itest--project))
         (buf (find-file-noselect (expand-file-name "Demo/User.lean" root)))
         (requests 0)
         (count (lambda (_server method &rest _)
                  (when (eq method :textDocument/completion) (cl-incf requests)))))
    (advice-add 'jsonrpc-request :before count)
    (advice-add 'jsonrpc-async-request :before count)
    (unwind-protect
        (with-current-buffer buf
          (goto-char (point-min))
          (end-of-line)
          (insert " Demo.")
          (let* ((capf (run-hook-wrapped 'completion-at-point-functions
                                         (lambda (f) (and (functionp f) (funcall f)))))
                 (cands (all-completions "Demo." (nth 2 capf))))
            (should (member "Demo.Helper" cands))
            (should (member "Demo.User" cands)))
          ;; The toolchain's modules come from the real `lean --print-prefix'.
          (let ((mods (append (lean4-imports-modules (expand-file-name root)) nil)))
            (should (member "Init" mods))
            (should (member "Lean.Elab.Command" mods)))
          (should (= requests 0))
          (set-buffer-modified-p nil))
      (advice-remove 'jsonrpc-request count)
      (advice-remove 'jsonrpc-async-request count)
      (kill-buffer buf))))

(ert-deftest lean4-itest-insert-hints ()
  (lean4-itest-with-demo
    (lean4-itest--goto "def idish")
    ;; Inlay hints come once the declaration is elaborated.
    (lean4-itest--wait-until
     (lambda () (condition-case nil (progn (lean4-insert-hints) t) (user-error nil)))
     "an inlay hint")
    (should (equal (buffer-substring (line-beginning-position) (line-end-position))
                   "def idish {α} (x : α) : α := x"))
    (should-error (lean4-insert-hints) :type 'user-error)
    (beginning-of-line)
    (search-forward " {α}" (line-end-position))
    (replace-match "")
    (set-buffer-modified-p nil)))

(ert-deftest lean4-itest-show-callers ()
  (skip-unless (fboundp 'eglot-show-call-hierarchy))
  (lean4-itest-with-demo
    (lean4-itest--goto "theorem and_swap")
    (lean4-itest--wait-until
     (lambda ()
       ;; On the keyword: the declaration's name is used.
       (ignore-errors (lean4-show-callers))
       (let ((buf (seq-find (lambda (b) (string-match-p "call hierarchy" (buffer-name b)))
                            (buffer-list))))
         (and buf (with-current-buffer buf
                    (string-match-p "swap_again" (buffer-string))))))
     "the callers of and_swap")))

(defconst lean4-itest-docstring-source "\
/-
Copyright: `Nat.succ`
-/
import Demo.Helper

/-! Module doc about `Nat.pred`, `Foo.Bar.baz` and prose. -/

open List in
/-- About `zipWith`. -/
theorem opened : True := trivial

namespace Foo

/-- The number `n`, by `Nat.succ` or `succ n`; `helper`, `gone`, `Nat.gone_too`,
`omega`, `Bar.baz`, `Prop` and `inside`. -/
theorem first (n : Nat) (hn : n = n) : n = n := hn

namespace Bar
/-- Its own `baz`; not `map` or `x + y`. -/
def baz : Nat := 1
end Bar

structure Point where
  /-- Unlike `yCoord`. -/
  xCoord : Nat
  yCoord : Nat

/-- Compare `yCoord` in `p.xCoord`. -/
def far (p : Point) : Nat := p.xCoord
def use (q : Point) := Point.yCoord q
#print Foo.Point.yCoord

open List
/-- Now `map` is known. -/
def later := 1
end Foo
"
  "A file with docstrings about all sorts of names.")

(defun lean4-itest--elaborated-p ()
  "Return non-nil once Lean has answered for the end of the buffer."
  (let ((params (save-excursion (goto-char (point-max)) (eglot--TextDocumentPositionParams))))
    (jsonrpc-request (eglot-current-server) :textDocument/hover params :timeout 60)
    t))

(defun lean4-itest--docstring-hover (before name)
  "Return the start of the hover for the first NAME after BEFORE, or `none'."
  (goto-char (point-min))
  (search-forward before)
  (search-forward name)
  (let ((pos (1- (point))) (buffer (current-buffer)) (answer nil))
    (lean4-docstring-hover (eglot-current-server) pos
                           (lambda (result region)
                             (setq answer (if result
                                              (list (lean4-docstring--value result)
                                                    (with-current-buffer buffer
                                                      (buffer-substring-no-properties
                                                       (car region) (cdr region))))
                                            '(none)))))
    (lean4-itest--wait-until (lambda () answer) (format "the hover of %s" name))
    (if (cdr answer)
        (progn (should (equal (cadr answer) (string-trim name "`" "`")))
               (car answer))
      'none)))

(defmacro lean4-itest-with-docstrings (source &rest body)
  "Visit a file of the test project with SOURCE and run BODY there."
  (declare (indent 1) (debug (form body)))
  `(lean4-itest-with-demo
     (let ((file (expand-file-name "Demo/Docs.lean" (lean4-itest--project))))
       (with-temp-file file (insert ,source))
       (let ((buf (find-file-noselect file)))
         (unwind-protect
             (with-current-buffer buf
               (set-window-buffer (selected-window) buf)
               (run-hooks 'post-command-hook)
               (lean4-itest--wait-until (lambda () (bound-and-true-p eglot--managed-mode))
                                        "Eglot managing the file")
               ;; The first time, Lean builds the imports.
               (lean4-itest--wait-until
                (lambda () (lean4-itest--elaborated-p)) "elaboration")
               ,@body)
           (kill-buffer buf))))))

(ert-deftest lean4-itest-docstring-hover ()
  (lean4-itest-with-docstrings lean4-itest-docstring-source
    (cl-flet ((is (before name regexp)
                (let ((value (lean4-itest--docstring-hover before name)))
                  (ert-info ((format "%s after %S" name before))
                    (should (stringp value))
                    (should (string-match-p regexp value)))))
              (none (before name)
                (should (eq 'none (lean4-itest--docstring-hover before name)))))
      ;; Parameters of the documented theorem.
      (is "The number" "`n" "\\````lean\nn : Nat")
      (is "`succ" "n" "\\````lean\nn : Nat")
      ;; Constants of the library and of an import, with their docs.
      (is "by" "Nat.succ" "\\````lean\nNat.succ (n : Nat) : Nat\n```\n\\*\\*\\*\nThe successor")
      (is "`; " "`helper" "\\````lean\nhelper : Nat")
      (is "" "Nat.pred" "\\````lean\nNat.pred")
      (is "`x + y" "yCoord" "Foo.Point.yCoord")
      (is "Compare" "yCoord" "Foo.Point.yCoord")
      (is "" "omega" "omega")
      (is "" "Prop" "universe of propositions")
      ;; Declarations of this file, through the namespaces.
      (is "" "Foo.Bar.baz" "\\````lean\nFoo.Bar.baz : Nat")
      (is "`omega`" "Bar.baz" "Foo.Bar.baz : Nat")
      (is "Its own" "baz" "Foo.Bar.baz : Nat")
      ;; `open' counts where it is in force.
      (is "About" "zipWith" "List.zipWith")
      (none "not" "map")
      (is "Now" "map" "\\````lean\nList.map")
      ;; Nothing for what is no name.
      (none "" "gone")
      ;; Not `Nat', the part of it that exists.
      (none "" "Nat.gone_too")
      (none "" "inside")
      (none "not `map` or" "x")
      (none "" "prose"))
    ;; The lookups leave nothing behind.
    (should-not (seq-some (lambda (d) (string-match-p "docstring-lookup" (format "%S" d)))
                          flymake-list-only-diagnostics))
    (should-not (directory-files-recursively (lean4-itest--project) "docstring-lookup"))
    (lean4-docstring--close-scratch (eglot-current-server))
    (should-not (gethash (eglot-current-server) lean4-docstring--scratches))))

(ert-deftest lean4-itest-comment-definition ()
  "M-. on a name in backticks in a comment goes to its definition."
  (lean4-itest-with-docstrings "\
import Demo.Helper

/-- See `Nat.succ`, `helper`, `n`, `target`, `omega`, `nope`. -/
theorem first (n : Nat) : n = n := by
  have h : n = n := rfl
  -- By `h` and {name}`target`.
  exact h

/- In a block comment, `target` and `List.map`. -/
def target := 1
set_option doc.verso true
/-- With a role: {name}`target`. -/
def verso := 2
"
    (let ((docs (current-buffer)) (case-fold-search nil))
      (cl-flet ((goes (before name file line)
                  (switch-to-buffer docs)
                  (goto-char (point-min))
                  (search-forward before)
                  (search-forward name)
                  (backward-char)
                  (should (eq (xref-find-backend) 'lean4-docstring))
                  (let ((xref-prompt-for-identifier nil))
                    (call-interactively #'xref-find-definitions))
                  (ert-info ((format "%s after %S: at %s:%s" name before
                                     buffer-file-name (line-number-at-pos)))
                    (should (string-suffix-p file buffer-file-name))
                    (should (looking-at-p line)))))
        (goes "See" "Nat.succ" "Prelude.lean" "succ ")
        (goes "See" "helper" "Demo/Helper.lean" "helper : Nat")
        (goes "See" "`n" "Demo/Docs.lean" "n : Nat) :")
        (goes "See" "target" "Demo/Docs.lean" "target := 1")
        (goes "See" "omega" "Init/Tactics.lean" "omega")
        (goes "By" "`h" "Demo/Docs.lean" "h : n = n := rfl")
        (goes "By" "target" "Demo/Docs.lean" "target := 1")
        (goes "block" "target" "Demo/Docs.lean" "target := 1")
        (goes "block" "List.map" "Init/Prelude.lean" "List.map ")
        (goes "role" "target" "Demo/Docs.lean" "target := 1"))
      (switch-to-buffer docs)
      (goto-char (point-min))
      (search-forward "`nope")
      (backward-char)
      (should-error (xref-find-definitions "nope") :type 'user-error)
      ;; Peeking shows the same, and leaves point alone.
      (goto-char (point-min))
      (search-forward "`helper")
      (backward-char)
      (let ((here (point)))
        (lean4-peek-definition)
        (should (= here (point)))
        (with-current-buffer lean4-peek--buffer-name
          (should (string-search "helper : Nat" (buffer-string)))
          (should (string-search "Demo/Helper.lean" header-line-format)))
        (should (get-buffer-window lean4-peek--buffer-name))
        (lean4-peek-quit)
        (should-not (get-buffer-window lean4-peek--buffer-name)))
      ;; In code Eglot answers, as before.
      (search-forward "exact")
      (should (eq (xref-find-backend) 'eglot)))))

(ert-deftest lean4-itest-docstring-hover-verso ()
  (lean4-itest-with-docstrings "\
set_option doc.verso true
/-- With roles: {name}`Nat.succ` and {name}`gone`. Without: `Nat.pred`, `m`, `omega`, `nope`. -/
def verso (m : Nat) : Nat := m
"
    (should (string-match-p "Nat.succ" (lean4-itest--docstring-hover "" "Nat.succ")))
    (should (string-match-p "Nat.pred" (lean4-itest--docstring-hover "" "Nat.pred")))
    (should (string-match-p "m : Nat" (lean4-itest--docstring-hover "" "`m")))
    (should (string-match-p "omega" (lean4-itest--docstring-hover "" "omega")))
    (should (eq 'none (lean4-itest--docstring-hover "" "gone")))
    (should (eq 'none (lean4-itest--docstring-hover "" "nope")))
    (should (eq 'none (lean4-itest--docstring-hover "" "Without")))))

(ert-deftest lean4-itest-docstring-hover-imports-built-later ()
  "A lookup that failed for want of the imports works once they are built."
  (lean4-itest-with-docstrings "import Demo.Late\n\n/-- See `late`. -/\ndef x := 1\n"
    (should (eq 'none (lean4-itest--docstring-hover "" "`late")))
    (with-temp-file (expand-file-name "Demo/Late.lean" (lean4-itest--project))
      (insert "def late : Nat := 1\n"))
    (let ((default-directory (lean4-itest--project)))
      (call-process "lake" nil nil nil "build" "Demo.Late"))
    (should (progn (sit-for 0.5) (string-match-p "late : Nat" (lean4-itest--docstring-hover "" "`late"))))))

(ert-deftest lean4-itest-docstring-eldoc ()
  "Eldoc shows the same in docstrings, and Lean's own hover elsewhere."
  (lean4-itest-with-docstrings lean4-itest-docstring-source
    (cl-flet ((eldoc (before name)
                (goto-char (point-min))
                (search-forward before)
                (search-forward name)
                (backward-char)
                (let ((answer 'waiting))
                  (when (eglot-hover-eldoc-function (lambda (s &rest _) (setq answer (list s))))
                    (lean4-itest--wait-until (lambda () (consp answer)) "eldoc")
                    (car answer)))))
      (should (string-match-p "The successor" (eldoc "by" "Nat.succ")))
      (should-not (eldoc "" "prose"))
      (should-not (eldoc "" "gone"))
      (should (string-match-p "True" (eldoc "opened : " "True"))))))


;;;; Changes that Lean offers, proof states, imports

(defmacro lean4-itest-with-file (name contents &rest body)
  "Visit the test project's file NAME with CONTENTS and run BODY there.
BODY runs once Lean has processed the whole file."
  (declare (indent 2) (debug (form form body)))
  `(progn
     (skip-unless (executable-find "lake"))
     (let* ((file (expand-file-name ,name (lean4-itest--project)))
            (buf (progn (with-temp-file file (insert ,contents))
                        (find-file-noselect file))))
       (unwind-protect
           (with-current-buffer buf
             (set-window-buffer (selected-window) buf)
             (run-hooks 'post-command-hook)
             (lean4-itest--wait-until #'eglot-current-server "server connection")
             (lean4-itest--wait-for-lean)
             ,@body)
         (let ((server (with-current-buffer buf (eglot-current-server))))
           (with-current-buffer buf (set-buffer-modified-p nil))
           (kill-buffer buf)
           (delete-file file)
           (when server
             (let ((inhibit-message t))
               (ignore-errors (eglot-shutdown server)))))))))

(defun lean4-itest--wait-for-lean ()
  "Wait until Lean has processed the current version of this buffer."
  (eglot--signal-textDocument/didChange)
  (jsonrpc-request (eglot-current-server) :textDocument/waitForDiagnostics
                   (list :uri (plist-get (eglot--TextDocumentIdentifier) :uri)
                         :version (plist-get (eglot--VersionedTextDocumentIdentifier) :version))
                   :timeout lean4-itest-timeout)
  (accept-process-output nil 0.2))

(ert-deftest lean4-itest-accept-suggestion ()
  "The suggestion of a tactic replaces it, and undo brings it back."
  (lean4-itest-with-file "Suggest.lean" "\
example (a b : Nat) (h : a = b) : b = a := by
  exact?

example (a : Nat) : a + 0 = a := by
  simp?

example : True := trivial
"
    (lean4-itest--goto "exact?")
    (lean4-accept-suggestion)
    ;; Which lemma it finds depends on the version of Lean.
    (should-not (string-search "exact?" (buffer-string)))
    (should (string-match-p "^  exact .*h" (buffer-string)))
    (undo-boundary)
    (let ((last-command nil)) (undo))
    (should (string-search "\n  exact?\n" (buffer-string)))
    (lean4-itest--wait-for-lean)
    (lean4-itest--goto "simp?")
    (end-of-line)
    (lean4-accept-suggestion)
    (should (string-search "\n  simp only [Nat.add_zero]\n" (buffer-string)))
    (lean4-itest--goto "trivial")
    (should-error (lean4-accept-suggestion) :type 'user-error)))

(ert-deftest lean4-itest-unsolved-goals-marked ()
  "The end of an unfinished proof is marked, until it is finished."
  (lean4-itest-with-file "Unsolved.lean" "\
theorem t (p q : Prop) (hp : p) (hq : q) : p ∧ q := by
  constructor
  · exact hp
  · have := hp

theorem u : True := trivial
"
    (cl-flet ((marks ()
                (sort (seq-keep (lambda (ov)
                                  (when (overlay-get ov 'lean4-unsolved-goals)
                                    (line-number-at-pos (overlay-start ov))))
                                (overlays-in (point-min) (point-max)))
                      #'<)))
      (lean4-itest--wait-until (lambda () (equal (marks) '(4))) "a mark on line 4")
      (lean4-itest--goto "have := hp")
      (delete-region (point) (line-end-position))
      (insert "exact hq")
      (lean4-itest--wait-for-lean)
      (lean4-itest--wait-until (lambda () (null (marks))) "no marks"))))

(ert-deftest lean4-itest-import-unknown ()
  "Names that one module of the project provides get imported."
  (skip-unless (executable-find "lake"))
  ;; The server finds modules through their compiled references.
  (let ((default-directory (lean4-itest--project)))
    (should (zerop (call-process "lake" nil nil nil "build" "Demo.Helper"))))
  (lean4-itest-with-file "Unknown.lean" "example : Nat := helper\n"
    (lean4-import-unknown)
    (lean4-itest--wait-until
     (lambda () (string-prefix-p "import Demo.Helper\n" (buffer-string)))
     "the import")
    (lean4-itest--wait-for-lean)
    ;; In batch mode there is no `current-message'.
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args) (push (apply #'format format args) messages))))
        (lean4-import-unknown)
        (lean4-itest--wait-until
         (lambda () (member "Lean knows all names in this file" messages))
         "nothing more to import")))
    (should (equal (buffer-string) "import Demo.Helper\nexample : Nat := helper\n"))))

(ert-deftest lean4-itest-format-buffer ()
  "Lean's formatter changes the layout only, where Lean has one."
  (lean4-itest-with-file "Format.lean" "theorem   t :   True   :=   trivial\n"
    (skip-unless (eglot-server-capable :documentFormattingProvider))
    (lean4-format-buffer)
    (lean4-itest--wait-until (lambda () (equal (buffer-string) "theorem t : True := trivial\n"))
                             "formatting")))

(ert-deftest lean4-itest-show-imports ()
  "The tree shows imports, opens and closes, and turns around."
  (skip-unless (executable-find "lake"))
  (let ((default-directory (lean4-itest--project)))
    (should (zerop (call-process "lake" nil nil nil "build" "Demo.Helper" "Demo.User"))))
  (lean4-itest-with-file "Top.lean" "import Demo.User\n"
    (save-window-excursion
      (lean4-show-imports)
      (with-current-buffer lean4-hierarchy-buffer-name
        (goto-char (point-min))
        (should (string-search "▾ Top\n" (buffer-string)))
        (should (re-search-forward "^  ▸ Demo\\.User" nil t))
        (lean4-hierarchy-toggle)
        (should (string-match-p "^  ▾ Demo\\.User.*\n    ▸ Demo\\.Helper" (buffer-string)))
        (lean4-hierarchy-toggle)
        (should-not (string-search "Demo.Helper" (buffer-string)))
        (lean4-hierarchy-toggle)
        (search-forward "Demo.Helper")
        (lean4-hierarchy-make-root)
        (lean4-hierarchy-turn-around)
        (should (string-match-p "\\`▾ Demo\\.Helper\n  ▸ Demo\\.User" (buffer-string)))
        (search-forward "Demo.User")
        (lean4-hierarchy-visit)
        (should (string-suffix-p "Demo/User.lean" buffer-file-name))
        (kill-buffer)))))

(ert-deftest lean4-itest-compare-goals ()
  "The comparison follows the cursor and shows what changed."
  (lean4-itest-with-file "Compare.lean" "\
example (a b c : Nat) (h : a = b) (h2 : b = c) : a = c := by
  rw [h]
  exact h2
"
    (cl-flet ((text () (with-current-buffer lean4-compare-buffer-name (buffer-string))))
      (save-window-excursion
        (delete-other-windows)
        (lean4-itest--goto "rw [h]")
        (lean4-compare-goals)
        (lean4-itest--wait-until (lambda () (string-search "goals are the same" (text)))
                                 "the same goals")
        (lean4-itest--goto "exact h2")
        (lean4-compare-refresh)
        (lean4-itest--wait-until (lambda () (string-search "- ⊢ a = c\n+ ⊢ b = c\n" (text)))
                                 "the changed target")
        (should (string-search "\n  h : a = b\n" (text)))
        (lean4-compare-goals)
        (should-not lean4-compare--pin)
        (should-not (get-buffer-window lean4-compare-buffer-name))))))

;;;; Projects

(defmacro lean4-itest-with-commands (&rest body)
  "Run BODY, answering yes to every question, with the installed Lean.
In BODY, (finish) waits until the last project command is done and
returns what was reported."
  (declare (indent 0) (debug (body)))
  `(let ((lean4-project--stable (lean4-itest--toolchain))
         (git-variables '("GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@example.org"
                          "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@example.org"))
         reports)
     (cl-letf* ((process-environment (append git-variables process-environment))
                (message-function (symbol-function 'message))
                ((symbol-function 'y-or-n-p) #'always)
                ((symbol-function 'message)
                 (lambda (format &rest args)
                   (when format (push (apply #'format format args) reports))
                   (apply message-function format args))))
       (cl-flet ((finish (regexp)
                   (lean4-itest--wait-until
                    (lambda () (seq-find (lambda (report) (string-match-p regexp report)) reports))
                    regexp)))
         ,@body))))

(defun lean4-itest--shown-file ()
  "Return the file that one of the windows shows."
  (seq-some (lambda (window) (buffer-file-name (window-buffer window))) (window-list)))

(ert-deftest lean4-itest-project-create-and-maintain ()
  "Create a project, download it, use it as a dependency, and clean it."
  (skip-unless (and (executable-find "lake") (executable-find "git")))
  (let* ((parent (file-name-as-directory (make-temp-file "lean4-itest-new-" t)))
         (library (expand-file-name "mylib" parent))
         (copy (expand-file-name "copy" parent))
         (default-directory parent))
    (unwind-protect
        ;; The files visited along the way need no server.
        (cl-letf (((symbol-function 'eglot-ensure) #'ignore))
          (save-window-excursion
            (lean4-itest-with-commands
              (lean4-project-create library nil)
              (finish "\\`Created mylib")
              (should (equal (lean4-itest--shown-file) (expand-file-name "Mylib.lean" library)))
              (should (file-directory-p (expand-file-name ".lake/build" library)))
              (should (equal (let ((default-directory library))
                               (process-lines "git" "log" "--format=%s"))
                             '("Initial commit")))
              (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) library)))
                (should-error (lean4-project--read-new-directory "") :type 'user-error))
              ;; Download it.
              (lean4-project-clone library copy)
              (finish "\\`Downloaded copy")
              (should (equal (lean4-itest--shown-file) (expand-file-name "Mylib.lean" copy)))
              (set-window-buffer (selected-window)
                                 (find-file-noselect (expand-file-name "Mylib.lean" copy)))
              (set-buffer (window-buffer))
              ;; Depend on the first, and update it.
              (with-temp-file (expand-file-name "lakefile.toml" copy)
                (insert (format "name = \"copy\"\n\n[[require]]\nname = \"mylib\"\ngit = %S\n\n[[lean_lib]]\nname = \"Mylib\"\n"
                                library)))
              (let ((default-directory copy))
                (should (zerop (call-process "lake" nil nil nil "update"))))
              (should (equal (mapcar (lambda (p) (plist-get p :name))
                                     (lean4-project--manifest copy))
                             '("mylib")))
              (lean4-project-update-dependency "mylib")
              (finish "\\`Updated mylib\\'")
              (lean4-project-clean)
              (finish "\\`Removed what was built\\'")
              ;; Failures say so.
              (lean4-project-update-dependency "nosuchpackage")
              (finish "\\`Updated nosuchpackage: failed"))))
      (dolist (buffer (buffer-list))
        (when (string-prefix-p parent (or (buffer-file-name buffer) ""))
          (kill-buffer buffer)))
      (delete-directory parent t))))

(provide 'lean4-integration-test)
;;; lean4-integration-test.el ends here
