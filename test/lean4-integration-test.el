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

(defun lean4-itest--mcp (name &rest args)
  "Return the text the MCP tool NAME answers to ARGS."
  (let (result)
    (lean4-mcp--call-tool name args (lambda (r) (setq result r)))
    (lean4-itest--wait-until (lambda () result) (concat "the MCP tool " name))
    (should (eq (plist-get result :isError) :json-false))
    (plist-get (aref (plist-get result :content) 0) :text)))

(ert-deftest lean4-itest-mcp-proves-a-theorem ()
  "Follow an assistant from a sorry to a checked proof, editing on disk."
  (skip-unless (executable-find "lake"))
  (let* ((file (expand-file-name "Demo/Mcp.lean" (lean4-itest--project)))
         (reopened 0)
         (count (lambda (_server method &rest _)
                  (when (memq method '(:textDocument/didClose :textDocument/didOpen))
                    (cl-incf reopened))))
         buf)
    (cl-flet ((write (proof)
                (with-temp-file file
                  (insert "theorem sw (p q : Prop) (hp : p) (hq : q) : q ∧ p := by\n"
                          "  constructor\n" proof "\ntheorem one : 1 = 1 := rfl\n"))))
      (write "  · sorry\n  · exact hp\n")
      (unwind-protect
          (progn
            (setq buf (find-file-noselect file))
            (with-current-buffer buf
              (set-window-buffer (selected-window) buf)
              (run-hooks 'post-command-hook)
              (lean4-itest--wait-until #'eglot-current-server "server connection")
              (advice-add 'jsonrpc-notify :before count)
              (let ((text (lean4-itest--mcp "sorries" :file file)))
                (should (string-match-p "1 sorries" text))
                (should (string-match-p "3:5 in theorem sw" text))
                (should (string-match-p "hq : q\n⊢ q" text)))
              (let ((text (lean4-itest--mcp "goal" :file file :line 2)))
                (should (string-match-p "Before the line\np q : Prop" text))
                (should (string-match-p "⊢ q ∧ p" text))
                (should (string-match-p "After the line\ncase left" text)))
              ;; Without a file or line: where the user is.
              (goto-char (point-min))
              (search-forward "· exact ")
              (set-window-point (selected-window) (point))
              (let ((text (lean4-itest--mcp "goal")))
                (should (string-match-p "^4:   · exact hp\n" text))
                (should (string-match-p "Before the line\n\\(.+\n\\)+⊢ p" text))
                (should (string-match-p "At the cursor\nNo goals" text)))
              (should (string-match-p "0 errors, 1 warnings"
                                      (lean4-itest--mcp "diagnostics" :file file)))
              ;; A wrong proof, then a right one.
              (write "  · exact hp\n  · exact hp\n")
              (let ((text (lean4-itest--mcp "diagnostics" :file file)))
                (should (string-match-p "1 errors" text))
                (should-not (string-match-p "without errors" text))
                (should (string-match-p "3:[0-9]+-3:[0-9]+ error: .*mismatch" text)))
              (write "  · exact hq\n  · exact hp\n")
              (should (string-match-p "0 errors, 0 warnings\n\nLean has checked the whole file"
                                      (lean4-itest--mcp "diagnostics" :file file)))
              ;; Lean kept the document open throughout.
              (should (= reopened 0))))
        (advice-remove 'jsonrpc-notify count)
        (when buf
          (let ((server (with-current-buffer buf (eglot-current-server))))
            (with-current-buffer buf (set-buffer-modified-p nil))
            (kill-buffer buf)
            (when server (ignore-errors (eglot-shutdown server)))))
        (delete-file file)))))

;; Lean's goals at the term `sorry' of a tactic are those after the tactic.
(ert-deftest lean4-itest-mcp-goals-of-sorries ()
  "Each `sorry' is listed with what it stands for, however it is written."
  (skip-unless (executable-find "lake"))
  (let ((file (expand-file-name "Demo/Sorries.lean" (lean4-itest--project)))
        buf)
    (with-temp-file file
      (insert "theorem a (p q : Prop) (h : p) : p ∧ q := by\n"
              "  have k : q := sorry\n"
              "  exact ⟨h, k⟩\n"
              "theorem b (p q : Prop) (h : p) : p ∧ q := by\n"
              "  exact ⟨h, sorry⟩\n"
              "theorem c (p : Prop) : p := sorry\n"
              "theorem d (p q : Prop) (h : p) : p ∧ q := by\n"
              "  refine ⟨h, ?_⟩; sorry\n"
              "def 𝓧x : Nat := 𝓨\n"))
    (unwind-protect
        (progn
          (setq buf (find-file-noselect file))
          (with-current-buffer buf
            (set-window-buffer (selected-window) buf)
            (run-hooks 'post-command-hook)
            (lean4-itest--wait-until #'eglot-current-server "server connection")
            (let ((text (lean4-itest--mcp "sorries" :file file)))
              (dolist (goal '("2:17 in theorem a\np q : Prop\nh : p\n⊢ q"
                              "5:13 in theorem b\np q : Prop\nh : p\n⊢ q"
                              "6:29 in theorem c\np : Prop\n⊢ p"
                              "8:19 in theorem d\np q : Prop\nh : p\n⊢ q"))
                (should (string-match-p (concat "## " (regexp-quote goal) "\\(\n\\|\\'\\)")
                                        text))))
            ;; Columns count characters, not UTF-16 units; a narrowed
            ;; buffer is still checked whole.
            (narrow-to-region (point-min) (1+ (point-min)))
            (should (string-match-p "^9:17-9:18 error"
                                    (lean4-itest--mcp "diagnostics" :file file)))))
      (when buf
        (let ((server (with-current-buffer buf (eglot-current-server))))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf)
          (when server (ignore-errors (eglot-shutdown server)))))
      (delete-file file))))

(provide 'lean4-integration-test)
;;; lean4-integration-test.el ends here
