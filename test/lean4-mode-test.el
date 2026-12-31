;;; lean4-mode-test.el --- Unit tests for lean4-mode -*- lexical-binding: t -*-

;;; Commentary:

;; Fast tests that need neither a Lean toolchain nor a network.
;; Run with `make unit'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'lean4-mode)

;;;; Helpers

(defmacro lean4-test-with-buffer (content &rest body)
  "Run BODY in a `lean4-mode' buffer holding CONTENT.
Point starts at the position of the first \"|\" in CONTENT (which is
removed), or at the end of the buffer.  The buffer visits no file, so
no language server is started."
  (declare (indent 1) (debug (form body)))
  `(with-temp-buffer
     (let ((lean4-mode-hook nil))
       (insert ,content)
       (goto-char (point-min))
       (let ((cursor (search-forward "|" nil t)))
         (when cursor (delete-char -1))
         (lean4-mode)
         (font-lock-ensure)
         (goto-char (or (and cursor (1- cursor)) (point-max)))
         ,@body))))

(defmacro lean4-test-with-temp-dir (var &rest body)
  "Bind VAR to a fresh temporary directory while running BODY."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,var (file-name-as-directory (make-temp-file "lean4-test-" t))))
     (unwind-protect (progn ,@body)
       (delete-directory ,var t))))

(defun lean4-test-touch (dir &rest names)
  "Create empty files NAMES (relative paths) under DIR."
  (dolist (name names)
    (let ((file (expand-file-name name dir)))
      (make-directory (file-name-directory file) t)
      (write-region "" nil file nil 'silent))))

(defun lean4-test-face-at (string &optional nth)
  "Return the face of the NTH (default first) occurrence of STRING."
  (save-excursion
    (goto-char (point-min))
    (dotimes (_ (or nth 1)) (search-forward string))
    (get-text-property (match-beginning 0) 'face)))

;;;; Syntax and font-lock

(ert-deftest lean4-test-comments ()
  (lean4-test-with-buffer "def a := 1 -- line| comment\n/- block\n -/ def b := 2"
    (should (lean4-in-comment-p))
    (search-forward "block")
    (should (lean4-in-comment-p))
    (search-forward "def b")
    (should-not (lean4-in-comment-p))))

(ert-deftest lean4-test-nested-block-comment ()
  (lean4-test-with-buffer "/- outer /- inner -/ still| comment -/ def x := 1"
    (should (lean4-in-comment-p))
    (search-forward "def")
    (should-not (lean4-in-comment-p))))

(ert-deftest lean4-test-font-lock-declarations ()
  (lean4-test-with-buffer "theorem foo_bar : True := by\n  sorry\n"
    (should (eq (lean4-test-face-at "theorem") 'font-lock-keyword-face))
    (should (eq (lean4-test-face-at "foo_bar") 'font-lock-function-name-face))
    (should (eq (lean4-test-face-at "sorry") 'font-lock-warning-face))))

(ert-deftest lean4-test-font-lock-commands ()
  (lean4-test-with-buffer "#check Nat\n#eval 1 + 1\n"
    (should (eq (lean4-test-face-at "#check") 'font-lock-keyword-face))
    (should (eq (lean4-test-face-at "#eval") 'font-lock-keyword-face))))

(ert-deftest lean4-test-unicode-identifiers-are-words ()
  (lean4-test-with-buffer "def |α₁ := 1"
    (should (equal (thing-at-point 'symbol t) "α₁"))))

;;;; Indentation

(ert-deftest lean4-test-indent-blank-line-follows-previous ()
  (lean4-test-with-buffer "theorem t : True := by\n    trivial\n|"
    (let ((lean4-indent-blank-line-like-previous t))
      (lean4-indent-line)
      (should (= (current-indentation) 4))
      (should (= (current-column) 4)))))

(ert-deftest lean4-test-indent-blank-line-skips-blank-lines ()
  (lean4-test-with-buffer "def f :=\n  let x := 1\n\n\n|"
    (let ((lean4-indent-blank-line-like-previous t))
      (lean4-indent-line)
      (should (= (current-indentation) 2)))))

(ert-deftest lean4-test-indent-blank-line-option-off-uses-eri ()
  (let ((with-option-off
         (lean4-test-with-buffer "theorem t : True := by\n    trivial\n|"
           (let ((lean4-indent-blank-line-like-previous nil))
             (lean4-indent-line)
             (current-indentation))))
        (eri
         (lean4-test-with-buffer "theorem t : True := by\n    trivial\n|"
           (lean4-eri-indent)
           (current-indentation))))
    (should (= with-option-off eri))))

(ert-deftest lean4-test-indent-cycles-after-first-tab ()
  "A second TAB on a blank line keeps cycling instead of sticking."
  (lean4-test-with-buffer "theorem t : True := by\n    trivial\n|"
    (lean4-indent-line)
    (let ((first (current-indentation)))
      (lean4-indent-line)
      (should-not (= (current-indentation) first)))))

(ert-deftest lean4-test-indent-moves-point-to-indentation ()
  (lean4-test-with-buffer "def f :=\n |   1"
    (lean4-indent-line)
    (should (= (current-column) (current-indentation)))))

(ert-deftest lean4-test-eri-points-on-line ()
  (with-temp-buffer
    (insert "f x y = g 3")
    (should (equal (lean4-eri-calculate-indentation-points-on-line nil)
                   '(0 2 4 6 8 10)))
    (should (equal (lean4-eri-calculate-indentation-points-on-line 5)
                   '(0 2 4)))))

;;;; Server command

(ert-deftest lean4-test-server-command-default ()
  (let ((lean4-server-command '("lake" "serve"))
        (lean4-server-arguments nil))
    (should (equal (lean4--server-command) '("lake" "serve")))
    (should (equal (lean4--server-class-init)
                   '(lean4-eglot-lsp-server "lake" "serve")))))

(ert-deftest lean4-test-server-command-with-arguments ()
  (let ((lean4-server-command '("lake" "serve"))
        (lean4-server-arguments '("-M" "16384" "-j" "8")))
    (should (equal (lean4--server-command)
                   '("lake" "serve" "--" "-M" "16384" "-j" "8")))))

(ert-deftest lean4-test-eglot-server-program-registered ()
  (should (eq (cdr (assq 'lean4-mode eglot-server-programs))
              #'lean4--server-class-init)))

;;;; Project detection

(ert-deftest lean4-test-find-root-outermost-toolchain ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "lean-toolchain"
                      ".lake/packages/mathlib/lean-toolchain"
                      ".lake/packages/mathlib/Mathlib/Foo.lean")
    (let ((lean4-workspace-roots nil)
          (lean4-workspace-exclusions nil))
      (should (file-equal-p
               (lean4--find-root
                (expand-file-name ".lake/packages/mathlib/Mathlib/Foo.lean" dir))
               dir)))))

(ert-deftest lean4-test-find-root-no-toolchain ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "Scratch.lean")
    (let ((lean4-workspace-roots nil)
          (lean4-workspace-exclusions nil))
      (should-not (lean4--find-root (expand-file-name "Scratch.lean" dir))))))

(ert-deftest lean4-test-find-root-configured-root-wins ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "lean-toolchain" "sub/A.lean")
    (let ((lean4-workspace-roots (list (expand-file-name "sub" dir)))
          (lean4-workspace-exclusions nil))
      (should (file-equal-p (lean4--find-root (expand-file-name "sub/A.lean" dir))
                            (expand-file-name "sub" dir))))))

(ert-deftest lean4-test-find-root-exclusion ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "lean-toolchain" "vendored/A.lean")
    (let ((lean4-workspace-roots nil)
          (lean4-workspace-exclusions (list (expand-file-name "vendored" dir))))
      (should (eq (lean4--find-root (expand-file-name "vendored/A.lean" dir))
                  'excluded))
      (let ((eglot-lsp-context t))
        (should-not (lean4-project-find (expand-file-name "vendored/A.lean" dir)))))))

(ert-deftest lean4-test-project-find-only-in-eglot-context ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "lean-toolchain" "A.lean")
    (let ((file (expand-file-name "A.lean" dir)))
      (should-not (lean4-project-find file))
      (let ((eglot-lsp-context t))
        (should (eq (car (lean4-project-find file)) 'lake))))))

(ert-deftest lean4-test-project-root-errors-outside-project ()
  (lean4-test-with-temp-dir dir
    (let ((default-directory dir)
          (lean4-workspace-roots nil)
          (lean4-workspace-exclusions nil))
      (should-error (lean4-project-root) :type 'user-error))))

;;;; Mode activation

(defun lean4-test--ensured-outside-project (command)
  "Visit a file outside any project; return how often a server was ensured.
`lean4-standalone-server-command' is COMMAND."
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "Scratch.lean")
    (let ((ensured 0)
          (inhibit-message t)
          (lean4-standalone-server-command command))
      (cl-letf (((symbol-function 'eglot-ensure) (lambda () (cl-incf ensured))))
        (let ((buf (find-file-noselect (expand-file-name "Scratch.lean" dir))))
          (unwind-protect
              (with-current-buffer buf
                (should (derived-mode-p 'lean4-mode))
                (should lean4-abbrev-mode)
                (should-not current-input-method)
                ensured)
            (kill-buffer buf)))))))

(ert-deftest lean4-test-visiting-file-outside-project-starts-standalone-server ()
  (should (= (lean4-test--ensured-outside-project '("lean" "--server")) 1)))

(ert-deftest lean4-test-visiting-file-outside-project-without-standalone-command ()
  (should (= (lean4-test--ensured-outside-project nil) 0)))

(ert-deftest lean4-test-visiting-file-in-project-starts-server ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "lean-toolchain" "Demo/A.lean")
    (let ((ensured 0))
      (cl-letf (((symbol-function 'eglot-ensure) (lambda () (cl-incf ensured))))
        (let ((buf (find-file-noselect (expand-file-name "Demo/A.lean" dir))))
          (unwind-protect
              (with-current-buffer buf
                (should (derived-mode-p 'lean4-mode))
                (should (= ensured 1))
                (should (memq #'lean4-whitespace-cleanup before-save-hook)))
            (kill-buffer buf)))))))

(ert-deftest lean4-test-default-keybindings ()
  (should (eq (keymap-lookup lean4-mode-map "C-c C-i") #'lean4-toggle-info))
  (should (eq (keymap-lookup lean4-mode-map "C-c C-r") #'lean4-restart-server))
  (should (eq (keymap-lookup lean4-mode-map "C-c C-b") #'lean4-lake-build))
  (should (eq (keymap-lookup lean4-mode-map "C-c C-d")
              #'lean4-refresh-file-dependencies)))

;;;; Input method

(defun lean4-test-translation (key)
  "Return the first translation of KEY in the Lean input method, as a string."
  (let ((tr (car (quail-lookup-key key))))
    (cond ((integerp tr) (string tr))
          ((stringp tr) tr)
          ((vectorp tr) (let ((x (aref tr 0))) (if (integerp x) (string x) x))))))

(ert-deftest lean4-test-input-method-translates-abbreviations ()
  (require 'lean4-input)
  (with-temp-buffer
    (set-input-method "Lean")
    (should (equal (lean4-test-translation "\\alpha") "α"))
    (should (equal (lean4-test-translation "\\to") "→"))
    (should (equal (lean4-test-translation "\\N") "ℕ"))
    (should (equal (lean4-test-translation "\\<") "⟨"))))

;;;; Diagnostics

(ert-deftest lean4-test-diagnostics-coalesced-per-document ()
  "Bursts for one file coalesce, but no file's refresh is dropped."
  (let ((lean4--diagnostics-pending nil)
        (scheduled nil))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (_secs _repeat _fn &rest args) (push args scheduled))))
      (lean4--schedule-diagnostics 'server "file:///A.lean")
      (lean4--schedule-diagnostics 'server "file:///A.lean")
      (lean4--schedule-diagnostics 'server "file:///B.lean")
      (should (equal (reverse scheduled)
                     '((server "file:///A.lean") (server "file:///B.lean")))))))

(ert-deftest lean4-test-diagnostics-handled-clears-only-that-document ()
  (let ((lean4--diagnostics-pending (list (cons 'server "file:///A.lean")
                                          (cons 'server "file:///B.lean"))))
    (cl-letf (((symbol-function 'jsonrpc--sync-request-alist) #'ignore)
              ((symbol-function 'eglot--managed-buffers) #'ignore))
      (lean4--handle-diagnostics 'server "file:///A.lean")
      (should (equal lean4--diagnostics-pending
                     (list (cons 'server "file:///B.lean")))))))

(ert-deftest lean4-test-eglot-backend-marked-safe ()
  "Diagnostics must not be disabled in untrusted buffers by newer Flymake."
  (should (function-get 'eglot-flymake-backend 'flymake-always-safe)))

(defmacro lean4-test-with-lean-buffer (&rest body)
  "Run BODY in a temporary `lean4-mode' buffer."
  (declare (indent 0))
  `(with-temp-buffer
     (let ((lean4-mode-hook nil)) (lean4-mode))
     ,@body))

(ert-deftest lean4-test-flymake-compat-list-message-old-flymake ()
  (lean4-test-with-lean-buffer
    (let ((lean4--flymake-structured-text-p nil)
          (args (list (current-buffer) 1 2 :error
                      (list "Lean 4" nil "first line\nsecond line")
                      (list (cons 'eglot-lsp-diag nil)))))
      (lean4--flymake-diag-compat args)
      (should (equal (nth 4 args) "first line second line"))
      (should (equal (alist-get 'lean4-full-message (nth 5 args))
                     "first line\nsecond line"))
      (should (assq 'eglot-lsp-diag (nth 5 args))))))

(ert-deftest lean4-test-flymake-compat-list-message-new-flymake ()
  "Flymake 1.4+ keeps (ORIGIN CODE MESSAGE); only the message is flattened."
  (lean4-test-with-lean-buffer
    (let ((lean4--flymake-structured-text-p t)
          (args (list (current-buffer) 1 2 :error
                      (list "Lean 4" "E1" "first line\nsecond line")
                      nil)))
      (lean4--flymake-diag-compat args)
      (should (equal (nth 4 args) '("Lean 4" "E1" "first line second line"))))))

(ert-deftest lean4-test-flymake-compat-string-without-data ()
  (lean4-test-with-lean-buffer
    (let ((args (list (current-buffer) 1 2 :error "a\nb")))
      (lean4--flymake-diag-compat args)
      (should (equal args (list (current-buffer) 1 2 :error "a b"))))))

(ert-deftest lean4-test-flymake-compat-leaves-other-modes-alone ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (let ((args (list (current-buffer) 1 2 :error "line 1\nline 2" (list (cons 'x 1)))))
      (lean4--flymake-diag-compat args)
      (should (equal (nth 4 args) "line 1\nline 2"))
      (should (equal (nth 5 args) (list (cons 'x 1))))))
  (let ((args (list "/tmp/foo.py" '(1 . 0) nil :error "a\nb")))
    (lean4--flymake-diag-compat args)
    (should (equal (nth 4 args) "a\nb")))
  (let ((args (list "/tmp/Foo.lean" '(1 . 0) nil :error "a\nb")))
    (lean4--flymake-diag-compat args)
    (should (equal (nth 4 args) "a b"))))

;;;; Code actions

(defun lean4-test-try-this-action (title new-text)
  "Return a CodeAction plist titled TITLE that inserts NEW-TEXT."
  (list :title title
        :edit (list :documentChanges
                    (vector (list :textDocument (list :uri "file:///A.lean" :version 1)
                                  :edits (vector (list :range nil :newText new-text)))))))

(ert-deftest lean4-test-try-this-titles-disambiguated ()
  (let ((actions (list (lean4-test-try-this-action "Apply 'Try this'" "exact foo")
                       (lean4-test-try-this-action "Apply 'Try this'" "exact bar")
                       (lean4-test-try-this-action "Other" "x"))))
    (cl-letf (((symbol-function 'eglot-current-server) (lambda () 'srv))
              ((symbol-function 'lean4--lean-server-p) (lambda (s) (eq s 'srv))))
      (lean4-mode--before--eglot-read-execute-code-action (list actions)))
    (should (equal (mapcar (lambda (a) (plist-get a :title)) actions)
                   '("Apply 'Try this': exact foo"
                     "Apply 'Try this': exact bar"
                     "Other")))))

(ert-deftest lean4-test-try-this-tolerates-missing-document-changes ()
  (let ((actions (list (list :title "Apply 'Try this'"
                             :edit (list :changes (list :file:///A.lean [])))
                       (list :title "Apply 'Try this'"
                             :edit (list :documentChanges [])))))
    (cl-letf (((symbol-function 'eglot-current-server) (lambda () 'srv))
              ((symbol-function 'lean4--lean-server-p) (lambda (s) (eq s 'srv))))
      (lean4-mode--before--eglot-read-execute-code-action (list actions)))
    (should (equal (plist-get (car actions) :title) "Apply 'Try this'"))))

;;;; Info buffer

(ert-deftest lean4-test-fontify-string-skips-mode-hooks ()
  (let* ((runs 0)
         (hook (lambda () (cl-incf runs))))
    (add-hook 'prog-mode-hook hook)
    (unwind-protect
        (progn
          (lean4-info--fontify-string "x : Nat\n⊢ x = x")
          (lean4-info--fontify-string "y : Nat\n⊢ y = y")
          (should (= runs 0)))
      (remove-hook 'prog-mode-hook hook))))

(ert-deftest lean4-test-fontify-string-refontifies-on-reuse ()
  "The reused buffer must fontify every string, not just the first."
  (dolist (s '("h : p\n⊢ p" "hq : q\n⊢ q"))
    (let ((out (lean4-info--fontify-string s)))
      (should (equal (substring-no-properties out) s))
      (should (eq (get-text-property (string-search "⊢" out) 'face out)
                  'font-lock-keyword-face)))))

(ert-deftest lean4-test-parse-goal ()
  (let* ((text (lambda (s) (list :text s)))
         (tag (lambda (p expr) (list :tag (vector (list :info (list :p p)) expr))))
         (goal (list :userName "succ"
                     :goalPrefix "⊢ "
                     :ctx (list :p "ctx")
                     :hyps (vector (list :names ["a" "b"]
                                         :type (list :tag (vector (list :info (list :p "1"))
                                                                  (funcall text "Nat")))))
                     :type (list :tag (vector (list :info (list :p "2"))
                                              (list :append
                                                    (vector (funcall text "a + ")
                                                            (funcall tag "3" (funcall text "b"))
                                                            (funcall text " = b + a"))))))))
    (let ((s (lean4-info-parse-goal goal)))
      (should (equal (substring-no-properties s)
                     "case succ\na b : Nat\n⊢ a + b = b + a"))
      ;; The "b" inside the nested tag carries both its own and the parent tag.
      (should (equal (get-text-property (string-search "b =" s) 'lean4-p s)
                     '("3" "2" "ctx"))))))

(ert-deftest lean4-test-rpc-session-is-reused ()
  (let ((lean4--rpc-server nil) (lean4--rpc-uri nil) (lean4--rpc-sessionId nil)
        (lean4--rpc-textDocument nil) (lean4--rpc-position nil)
        (lean4--rpc-timer 'fake-timer)
        (server 'server-1) (uri "file:///A.lean") (line 0)
        (connects 0))
    (cl-letf (((symbol-function 'eglot-current-server) (lambda () server))
              ((symbol-function 'eglot--TextDocumentPositionParams)
               (lambda () (list :textDocument (list :uri uri)
                                :position (list :line line :character 0))))
              ((symbol-function 'jsonrpc-request)
               (lambda (_server method _params &rest _)
                 (should (eq method :$/lean/rpc/connect))
                 (list :sessionId (format "s%d" (cl-incf connects))))))
      (lean4--rpc-connect)
      (setq line 5)
      (lean4--rpc-connect)
      (should (= connects 1))
      (should (equal lean4--rpc-position '(:line 5 :character 0)))
      (setq uri "file:///B.lean")
      (lean4--rpc-connect)
      (should (= connects 2))
      (setq server 'server-2)
      (lean4--rpc-connect)
      (should (= connects 3))
      (should (equal lean4--rpc-sessionId "s3")))))

(ert-deftest lean4-test-rpc-connect-not-reentered ()
  "A refresh that starts while a connect waits does not connect again."
  (let ((lean4--rpc-server nil) (lean4--rpc-uri nil) (lean4--rpc-sessionId nil)
        (lean4--rpc-textDocument nil) (lean4--rpc-position nil)
        (lean4--rpc-timer 'fake-timer) (lean4--rpc-connecting nil)
        (connects 0) nested)
    (cl-letf (((symbol-function 'eglot-current-server) (lambda () 'server))
              ((symbol-function 'eglot--TextDocumentPositionParams)
               (lambda () (list :textDocument (list :uri "file:///A.lean")
                                :position (list :line 0 :character 0))))
              ((symbol-function 'jsonrpc-request)
               (lambda (&rest _)
                 (cl-incf connects)
                 ;; Emacs runs timers while it waits: one refreshes.
                 (setq nested (list (lean4--rpc-connect)))
                 (list :sessionId "s1"))))
      (should (lean4--rpc-connect))
      (should (= connects 1))
      (should (equal nested '(nil)))
      (should (equal lean4--rpc-sessionId "s1"))
      (should-not lean4--rpc-connecting)
      ;; A failed connect doesn't leave the flag set.
      (lean4--rpc-reset)
      (cl-letf (((symbol-function 'jsonrpc-request) (lambda (&rest _) (error "Timed out"))))
        (should-error (lean4--rpc-connect)))
      (should-not lean4--rpc-connecting))))

(ert-deftest lean4-test-rpc-expired-session-reconnects ()
  (let ((lean4--rpc-server 'srv) (lean4--rpc-uri "file:///A.lean")
        (lean4--rpc-sessionId "old") (refreshes 0))
    (with-temp-buffer
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (_secs _repeat fn &rest args) (apply fn args)))
                ((symbol-function 'lean4-info-buffer-refresh)
                 (lambda () (cl-incf refreshes))))
        (funcall (lean4--rpc-error-handler (current-buffer))
                 (list :code -32603 :message "other error"))
        (should (equal lean4--rpc-sessionId "old"))
        (funcall (lean4--rpc-error-handler (current-buffer))
                 (list :code -32900 :message "Outdated RPC session"))
        (should-not lean4--rpc-sessionId)
        (should (= refreshes 1))))))

;;;; Goal diffs and filters

(defun lean4-test-tag (p expr &optional diff)
  "Return a widget tag with id P around EXPR, with optional DIFF status."
  (list :tag (vector (append (list :info (list :p p) :subexprPos "/")
                             (when diff (list :diffStatus diff)))
                     expr)))

(defun lean4-test-hyp (names type &rest props)
  "Return a hypothesis bundle for NAMES of TYPE with extra PROPS."
  (append (list :names (vconcat names) :type (lean4-test-tag "h" (list :text type)))
          props))

(defun lean4-test-goal (hyps type &rest props)
  "Return an interactive goal with HYPS and TYPE (a widget expr)."
  (append (list :ctx (list :p "ctx") :goalPrefix "⊢ "
                :hyps (vconcat hyps) :type type)
          props))

(defun lean4-test-diff-at (string substring)
  "Return the lean4-diff status at the first SUBSTRING in STRING."
  (get-text-property (string-search substring string) 'lean4-diff string))

(ert-deftest lean4-test-diff-status-marks-subterms ()
  (let* ((lean4-info-show-diffs t)
         (type (lean4-test-tag "1" (list :append
                                         (vector (lean4-test-tag "2" '(:text "a") "willChange")
                                                 '(:text " = ")
                                                 (lean4-test-tag "3" '(:text "c"))))))
         (s (lean4-info-parse-goal (lean4-test-goal nil type))))
    (should (equal (substring-no-properties s) "⊢ a = c"))
    (should (equal (lean4-test-diff-at s "a") "willChange"))
    (should-not (lean4-test-diff-at s "c"))))

(ert-deftest lean4-test-diff-inner-status-wins ()
  (let* ((lean4-info-show-diffs t)
         (type (lean4-test-tag "1" (list :append
                                         (vector (lean4-test-tag "2" '(:text "x") "wasInserted")
                                                 '(:text " + y")))
                               "wasChanged"))
         (s (lean4-info-parse-goal (lean4-test-goal nil type))))
    (should (equal (lean4-test-diff-at s "x") "wasInserted"))
    (should (equal (lean4-test-diff-at s "y") "wasChanged"))))

(ert-deftest lean4-test-diff-hypothesis-and-goal-flags ()
  (let* ((lean4-info-show-diffs t)
         (hyps (list (lean4-test-hyp '("h") "p" :isInserted t)
                     (lean4-test-hyp '("old") "q" :isRemoved t)
                     (lean4-test-hyp '("same") "r" :isInserted :json-false)))
         (s (lean4-info-parse-goal (lean4-test-goal hyps '(:text "p")))))
    (should (equal (lean4-test-diff-at s "h :") "wasInserted"))
    (should (equal (lean4-test-diff-at s "old") "willDelete"))
    ;; :json-false is false.
    (should-not (lean4-test-diff-at s "same"))
    (let ((removed (lean4-info-parse-goal
                    (lean4-test-goal nil '(:text "p") :isRemoved t))))
      (should (equal (lean4-test-diff-at removed "p") "willDelete")))))

(ert-deftest lean4-test-diffs-can-be-turned-off ()
  (let* ((lean4-info-show-diffs nil)
         (s (lean4-info-parse-goal
             (lean4-test-goal (list (lean4-test-hyp '("h") "p" :isInserted t))
                              (lean4-test-tag "1" '(:text "a") "willChange")))))
    (should-not (text-property-not-all 0 (length s) 'lean4-diff nil s))))

(ert-deftest lean4-test-diff-faces-applied-after-fontification ()
  (let* ((lean4-info-show-diffs t)
         (s (lean4-info--fontify-string
             (lean4-info-parse-goal
              (lean4-test-goal nil (lean4-test-tag "1" (list :append
                                                             (vector (lean4-test-tag "2" '(:text "a") "willChange")
                                                                     '(:text " = ")
                                                                     (lean4-test-tag "3" '(:text "b") "wasChanged")))))))))
    (should (memq 'lean4-info-diff-removed
                  (ensure-list (get-text-property (string-search "a" s) 'face s))))
    (should (memq 'lean4-info-diff-inserted
                  (ensure-list (get-text-property (string-search "b" s) 'face s))))
    ;; Font-lock's own faces survive alongside the diff face.
    (should (memq 'font-lock-keyword-face
                  (ensure-list (get-text-property (string-search "⊢" s) 'face s))))))

(ert-deftest lean4-test-let-values-shown-and-hidable ()
  (let ((goal (lean4-test-goal (list (lean4-test-hyp '("n") "Nat" :val (lean4-test-tag "v" '(:text "3"))))
                               '(:text "True"))))
    (let ((lean4-info-hide-let-values nil))
      (should (equal (substring-no-properties (lean4-info-parse-goal goal))
                     "n : Nat := 3\n⊢ True")))
    (let ((lean4-info-hide-let-values t))
      (should (equal (substring-no-properties (lean4-info-parse-goal goal))
                     "n : Nat\n⊢ True")))))

(ert-deftest lean4-test-hypothesis-filters ()
  (let ((goal (lean4-test-goal
               (list (lean4-test-hyp '("α") "Type" :isType t)
                     (lean4-test-hyp '("inst") "Inhabited α" :isInstance t)
                     (lean4-test-hyp '("h✝" "x") "α")
                     (lean4-test-hyp '("h✝¹") "α")
                     (lean4-test-hyp '("y") "α" :isType :json-false))
               '(:text "x = y"))))
    (let ((lean4-info-hide-instances nil) (lean4-info-hide-types nil)
          (lean4-info-hide-inaccessible nil))
      (should (equal (substring-no-properties (lean4-info-parse-goal goal))
                     "α : Type\ninst : Inhabited α\nh✝ x : α\nh✝¹ : α\ny : α\n⊢ x = y")))
    (let ((lean4-info-hide-instances t) (lean4-info-hide-types t)
          (lean4-info-hide-inaccessible t))
      (should (equal (substring-no-properties (lean4-info-parse-goal goal))
                     "x : α\ny : α\n⊢ x = y")))))

(ert-deftest lean4-test-goal-without-hypotheses ()
  (should (equal (substring-no-properties
                  (lean4-info-parse-goal (lean4-test-goal nil '(:text "True"))))
                 "⊢ True")))

(ert-deftest lean4-test-parse-expr-direct-nested-tag ()
  "A tag whose body is itself a tag must not render as nothing."
  (should (equal (substring-no-properties
                  (lean4-info-parse-type
                   (lean4-test-tag "1" (lean4-test-tag "2" '(:text "inner"))) nil))
                 "inner")))

(ert-deftest lean4-test-toggle-filter-flips-and-rerenders ()
  (let ((lean4-info-hide-instances nil)
        (rerenders 0))
    (cl-letf (((symbol-function 'lean4-info-rerender) (lambda () (cl-incf rerenders)))
              (inhibit-message t))
      (lean4-info-toggle-filter 'lean4-info-hide-instances)
      (should lean4-info-hide-instances)
      (lean4-info-toggle-filter 'lean4-info-hide-instances)
      (should-not lean4-info-hide-instances)
      (should (= rerenders 2)))))

;;;; Go to definition from the goal buffer

(ert-deftest lean4-test-goal-buffer-xref-definitions ()
  (let ((lean4--rpc-server 'srv) (lean4--rpc-sessionId "s")
        (lean4--rpc-textDocument '(:uri "file:///A.lean"))
        (lean4--rpc-position '(:line 0 :character 0))
        sent)
    (with-temp-buffer
      (insert (propertize "Nat" 'lean4-p '("7" "6" "ctx")) " plain")
      (goto-char 2)
      (should (eq (lean4-info-xref-backend) 'lean4-info))
      (cl-letf (((symbol-function 'jsonrpc-request)
                 (lambda (_server _method params &rest _)
                   (setq sent params)
                   (vector (list :targetUri "file:///toolchain/Init/Prelude.lean"
                                 :targetSelectionRange
                                 (list :start (list :line 1356 :character 10)
                                       :end (list :line 1356 :character 13)))))))
        (let* ((id (xref-backend-identifier-at-point 'lean4-info))
               (xrefs (xref-backend-definitions 'lean4-info id))
               (loc (xref-item-location (car xrefs))))
          (should (equal (plist-get (plist-get sent :params) :info) '(:p "7")))
          (should (equal (plist-get (plist-get sent :params) :kind) "definition"))
          (should (equal (xref-file-location-file loc) "/toolchain/Init/Prelude.lean"))
          (should (= (xref-file-location-line loc) 1357))
          (should (= (xref-file-location-column loc) 10))))
      ;; Plain text has no widget info: fall through to other backends.
      (goto-char (point-max))
      (should-not (lean4-info-xref-backend)))))

(ert-deftest lean4-test-info-buffer-has-xref-backend ()
  (let ((name " *lean4-test-goal*"))
    (unwind-protect
        (progn
          (lean4-ensure-info-buffer name)
          (with-current-buffer name
            (should (memq #'lean4-info-xref-backend xref-backend-functions))))
      (kill-buffer name))))

;;;; Goals accomplished and stale imports

(defun lean4-test-diag (line message &rest props)
  "Return an LSP diagnostic at LINE with MESSAGE and extra PROPS."
  (append (list :range (list :start (list :line line :character 0)
                             :end (list :line (1+ line) :character 0))
                :message message :severity 1)
          props))

(ert-deftest lean4-test-split-diagnostics ()
  (pcase-let* ((diags (vector (lean4-test-diag 0 "Goals accomplished!" :isSilent t
                                               :leanTags [2] :severity 3)
                              (lean4-test-diag 4 "unsolved goals\n⊢ x = x" :leanTags [1])
                              (lean4-test-diag 7 "unknown identifier")))
               (`(,shown ,accomplished ,stale) (lean4-markers-split-diagnostics diags)))
    (should (equal (mapcar (lambda (d) (plist-get d :message)) shown)
                   '("unsolved goals\n⊢ x = x" "unknown identifier")))
    (should (vectorp shown))
    (should (equal (mapcar (lambda (r) (plist-get (plist-get r :start) :line)) accomplished)
                   '(0)))
    (should-not stale)))

(ert-deftest lean4-test-split-diagnostics-detects-stale-imports ()
  (dolist (msg '("Imports are out of date and must be rebuilt; use the \"Restart File\" command in your editor."
                 "Imports are out of date and should be rebuilt; use the \"Restart File\" command in your editor."))
    (should (nth 2 (lean4-markers-split-diagnostics
                    (vector (lean4-test-diag 0 msg :severity 3))))))
  (should-not (nth 2 (lean4-markers-split-diagnostics
                      (vector (lean4-test-diag 0 "my Imports are out of date"))))))

(defun lean4-test-marker-lines ()
  "Return the 1-based lines that have a goals-accomplished mark."
  (sort (mapcar (lambda (ov) (line-number-at-pos (overlay-start ov)))
                (seq-filter (lambda (ov) (overlay-get ov 'lean4-goals-accomplished))
                            (overlays-in (point-min) (point-max))))
        #'<))

(ert-deftest lean4-test-goals-accomplished-marks ()
  (with-temp-buffer
    (insert "theorem a : True := by\n  trivial\n\ntheorem b : True := by\n  trivial\n")
    (let ((lean4-show-goals-accomplished t)
          (ranges (list (plist-get (lean4-test-diag 0 "") :range)
                        (plist-get (lean4-test-diag 3 "") :range))))
      (lean4-markers-record ranges nil)
      (lean4-markers-update-goals-accomplished)
      (lean4-markers-update-goals-accomplished)
      (should (equal (lean4-test-marker-lines) '(1 4)))
      (let ((display (get-text-property 0 'display
                                        (overlay-get (car lean4-markers--overlays) 'before-string))))
        (should (eq (car display) 'left-fringe))
        (should (eq (nth 1 display) 'lean4-goals-accomplished)))
      ;; A later report with one proof broken drops its mark.
      (lean4-markers-record (list (car ranges)) nil)
      (lean4-markers-update-goals-accomplished)
      (should (equal (lean4-test-marker-lines) '(1)))
      (let ((lean4-show-goals-accomplished nil))
        (lean4-markers-update-goals-accomplished)
        (should-not (lean4-test-marker-lines))))))

(ert-deftest lean4-test-stale-imports-header-line ()
  (with-temp-buffer
    (let ((lean4-mode-hook nil)) (lean4-mode))
    (setq header-line-format "original")
    (let ((lean4-stale-imports-action 'notify)
          (inhibit-message t))
      (lean4-markers-record nil t)
      (lean4-markers-update-stale-imports)
      (lean4-markers-update-stale-imports)
      ;; (`format-mode-line' renders nothing in batch mode.)
      (should (string-match-p "Imports are out of date" header-line-format))
      (should (string-match-p "C-c C-d" header-line-format))
      (lean4-markers-record nil nil)
      (lean4-markers-update-stale-imports)
      (should (equal header-line-format "original")))))

(ert-deftest lean4-test-stale-imports-auto-restart-once ()
  (with-temp-buffer
    (let ((lean4-stale-imports-action 'restart)
          (restarts 0)
          (inhibit-message t))
      (cl-letf (((symbol-function 'lean4-refresh-file-dependencies)
                 (lambda () (cl-incf restarts))))
        (lean4-markers-record nil t)
        (lean4-markers-update-stale-imports)
        ;; Still stale (e.g. the dependency failed to build): no loop.
        (lean4-markers-update-stale-imports)
        (should (= restarts 1))
        (lean4-markers-record nil nil)
        (lean4-markers-update-stale-imports)
        (lean4-markers-record nil t)
        (lean4-markers-update-stale-imports)
        (should (= restarts 2))))))

;;;; Abbreviations (VS Code style input)

(defun lean4-test-type (keys)
  "Type KEYS as if each character were a separate command."
  (dolist (c (string-to-list keys))
    (let ((last-command-event c)
          (this-command 'self-insert-command))
      (if (eq c ?\d)
          (delete-char -1)
        (self-insert-command 1 c))
      (run-hooks 'post-command-hook))))

(defmacro lean4-test-typing (&rest body)
  "Run BODY in an empty `lean4-mode' buffer with abbreviations on."
  (declare (indent 0))
  `(with-temp-buffer
     (let ((lean4-mode-hook nil)
           (lean4-input-method 'abbrev)
           (lean4-abbrev-eager t))
       (lean4-mode)
       ,@body)))

(ert-deftest lean4-test-abbrev-eager-replacement ()
  (lean4-test-typing
    (lean4-test-type "\\alpha")
    (should (equal (buffer-string) "α"))
    (lean4-test-type "x")
    (should (equal (buffer-string) "αx"))
    (should (eobp))))

(ert-deftest lean4-test-abbrev-ambiguous-waits-for-delimiter ()
  (lean4-test-typing
    (lean4-test-type "\\to")
    ;; \to could still become \to_s etc.
    (should (equal (buffer-string) "\\to"))
    (lean4-test-type " x")
    (should (equal (buffer-string) "→ x"))))

(ert-deftest lean4-test-abbrev-common-symbols ()
  (dolist (case '(("\\N " . "ℕ ") ("\\R " . "ℝ ") ("\\forall " . "∀ ")
                  ("\\exists " . "∃ ") ("\\le " . "≤ ") ("\\ne " . "≠ ")
                  ("\\and " . "∧ ") ("\\<) " . "⟨) ") ("\\x " . "× ")
                  ("\\sub " . "⊆ ") ("\\in " . "∈ ") ("\\comp " . "∘ ")
                  ("\\l " . "← ") ("\\-> " . "→ ") ("\\^2 " . "² ")))
    (lean4-test-typing
      (lean4-test-type (car case))
      (should (equal (cons (car case) (buffer-string)) case)))))

(ert-deftest lean4-test-abbrev-back-to-back ()
  (lean4-test-typing
    (lean4-test-type "\\a\\b ")
    (should (equal (buffer-string) "αβ "))))

(ert-deftest lean4-test-abbrev-literal-backslash ()
  (lean4-test-typing
    (lean4-test-type "\\\\")
    (should (equal (buffer-string) "\\"))
    (lean4-test-type "x")
    (should (equal (buffer-string) "\\x"))))

(ert-deftest lean4-test-abbrev-unknown-left-alone ()
  (lean4-test-typing
    (lean4-test-type "\\qqqq rest")
    (should (equal (buffer-string) "\\qqqq rest"))))

(ert-deftest lean4-test-abbrev-not-in-strings ()
  (lean4-test-typing
    (lean4-test-type "def s := \"a\\n")
    (should (equal (buffer-string) "def s := \"a\\n"))))

(ert-deftest lean4-test-abbrev-in-comments ()
  (lean4-test-typing
    (lean4-test-type "-- \\alpha")
    (should (equal (buffer-string) "-- α"))))

(ert-deftest lean4-test-abbrev-backspace-cancels ()
  (lean4-test-typing
    (lean4-test-type "\\al\d\d\d")
    (should (equal (buffer-string) ""))
    (should-not (lean4-abbrev--active-p))
    (lean4-test-type "x")
    (should (equal (buffer-string) "x"))))

(ert-deftest lean4-test-abbrev-moving-away-finishes ()
  (lean4-test-typing
    (lean4-test-type "a \\to")
    (goto-char (point-min))
    (run-hooks 'post-command-hook)
    (should (equal (buffer-string) "a →"))
    (should (bobp))))

(ert-deftest lean4-test-abbrev-leaving-evil-insert-finishes ()
  (lean4-test-typing
    (lean4-test-type "\\to")
    (run-hooks 'evil-insert-state-exit-hook)
    (should (equal (buffer-string) "→"))))

(ert-deftest lean4-test-abbrev-never-touches-input-method-function ()
  (lean4-test-typing
    (should-not current-input-method)
    (should (eq input-method-function (default-value 'input-method-function)))))

(ert-deftest lean4-test-abbrev-not-eager-option ()
  (lean4-test-typing
    (let ((lean4-abbrev-eager nil))
      (lean4-test-type "\\alpha")
      (should (equal (buffer-string) "\\alpha"))
      (lean4-test-type " ")
      (should (equal (buffer-string) "α ")))))

(ert-deftest lean4-test-abbrev-completion-at-point ()
  (lean4-test-typing
    (lean4-test-type "x \\alp")
    (let* ((capf (lean4-abbrev-completion-at-point))
           (start (nth 0 capf)) (end (nth 1 capf))
           (table (nth 2 capf))
           (props (nthcdr 3 capf))
           (cands (all-completions (buffer-substring start end) table)))
      (should (equal (buffer-substring start end) "\\alp"))
      (should (member "\\alpha" cands))
      (should (equal (funcall (plist-get props :annotation-function) "\\alpha") " α"))
      ;; Simulate choosing the candidate.
      (delete-region start end)
      (goto-char start)
      (insert "\\alpha")
      (funcall (plist-get props :exit-function) "\\alpha" 'finished)
      (should (equal (buffer-string) "x α")))))

(ert-deftest lean4-test-abbrev-capf-ignores-plain-words ()
  (lean4-test-typing
    (lean4-test-type "theorem foo")
    (should-not (lean4-abbrev-completion-at-point))))

(ert-deftest lean4-test-abbrev-user-abbreviations ()
  (unwind-protect
      (let ((lean4-abbrev-user-abbreviations '(("qedd" . "∎"))))
        (lean4-abbrev-reload)
        (lean4-test-typing
          (lean4-test-type "\\qedd")
          (should (equal (buffer-string) "∎"))))
    (lean4-abbrev-reload)))

(ert-deftest lean4-test-abbrev-pairs-put-point-inside ()
  (lean4-test-typing
    (lean4-test-type "\\<>")
    (should (equal (buffer-string) "⟨⟩"))
    (should (looking-at "⟩"))
    (lean4-test-type "a, b")
    (should (equal (buffer-string) "⟨a, b⟩"))))

(ert-deftest lean4-test-abbrev-pair-carries-ending-char-inside ()
  (unwind-protect
      (let ((lean4-abbrev-user-abbreviations '(("<" . "⟨$CURSOR⟩"))))
        (lean4-abbrev-reload)
        (lean4-test-typing
          ;; \< is ambiguous (\<<, \<=, ...), so the x ends it and goes inside.
          (lean4-test-type "\\<x")
          (should (equal (buffer-string) "⟨x⟩"))
          (should (looking-at "⟩"))
          (erase-buffer)
          ;; A pair inside a pair.
          (lean4-test-type "\\<\\<y")
          (should (equal (buffer-string) "⟨⟨y⟩⟩"))))
    (lean4-abbrev-reload)))

(ert-deftest lean4-test-abbrev-pair-not-entered-after-moving-away ()
  "Finishing a pending pair because point moved away keeps point where it went."
  (lean4-test-typing
    (let ((lean4-abbrev-eager nil))
      (insert "start ")
      (lean4-test-type "\\norm")
      (should (lean4-abbrev--active-p))
      (goto-char (point-min))
      (run-hooks 'post-command-hook)
      (should (equal (buffer-string) "start ‖‖"))
      (should (bobp)))))

(ert-deftest lean4-test-describe-char ()
  (lean4-test-typing
    (insert "ℕ")
    (let ((msg (lean4-describe-char (point-min))))
      (should (string-match-p "\\\\N\\b" msg)))))

(ert-deftest lean4-test-quail-input-method-still-available ()
  (with-temp-buffer
    (let ((lean4-mode-hook nil)
          (lean4-input-method 'quail))
      (lean4-mode)
      (should (equal current-input-method "Lean"))
      (should-not lean4-abbrev-mode))))

;;;; Abbreviations outside Lean buffers

(ert-deftest lean4-test-convert-string ()
  (let ((lean4-abbrev-eager t))
    (dolist (case '(("\\forall x" . "∀ x")
                    ("\\alpha" . "α")          ; unambiguous at the end: eager
                    ("\\to" . "\\to")          ; ambiguous at the end: pending
                    ("\\to x" . "→ x")
                    ("\\a\\b " . "αβ ")
                    ("\\N, \\R" . "ℕ, \\R")
                    ("\\\\" . "\\")
                    ("\\qqq z" . "\\qqq z")
                    ("\\<> " . "⟨⟩ ")
                    ("plain" . "plain")))
      (should (equal (cons (car case) (lean4-abbrev-convert-string (car case))) case)))
    (should (equal (lean4-abbrev-convert-string "\\to" t) "→"))))

(defmacro lean4-test-isearch (content &rest body)
  "Run BODY during an isearch in a visible `lean4-mode' buffer with CONTENT."
  (declare (indent 1))
  `(let ((buf (generate-new-buffer "isearch-test.lean")))
     (unwind-protect
         (with-current-buffer buf
           (insert ,content)
           (let ((lean4-mode-hook nil)) (lean4-mode))
           (set-window-buffer (selected-window) buf)
           (goto-char (point-min))
           (isearch-mode t)
           (unwind-protect (progn ,@body)
             (isearch-done)))
       (kill-buffer buf))))

(defun lean4-test-isearch-type (keys)
  "Type KEYS into the running isearch."
  (dolist (c (string-to-list keys))
    (isearch-process-search-string (string c) (string c))))

(ert-deftest lean4-test-isearch-converts-and-finds ()
  (lean4-test-isearch "theorem foo : ∀ x : ℕ, x = x := by\n  intro x\n"
    (lean4-test-isearch-type "\\forall x")
    (should (equal isearch-string "∀ x"))
    (should isearch-success)
    (should (equal (buffer-substring (- (point) 3) (point)) "∀ x"))
    ;; DEL steps back past the whole abbreviation.
    (isearch-delete-char)
    (isearch-delete-char)
    (should (equal isearch-string "∀"))))

(ert-deftest lean4-test-isearch-ambiguous-then-delimiter ()
  (lean4-test-isearch "def f : ℕ → ℕ := id\n"
    (lean4-test-isearch-type "\\N \\to")
    (should (equal isearch-string "ℕ \\to"))
    (lean4-test-isearch-type " ")
    (should (equal isearch-string "ℕ → "))
    (should isearch-success)))

(ert-deftest lean4-test-isearch-plain-text-untouched ()
  (lean4-test-isearch "intro x\n"
    (lean4-test-isearch-type "intro")
    (should (equal isearch-string "intro"))
    (should isearch-success)))

(ert-deftest lean4-test-isearch-other-modes-untouched ()
  (let ((buf (generate-new-buffer "isearch-other")))
    (unwind-protect
        (with-current-buffer buf
          (insert "\\forall in text")
          (fundamental-mode)
          (set-window-buffer (selected-window) buf)
          (goto-char (point-min))
          (let ((lean4-abbrev-elsewhere 'lean))
            (lean4-abbrev-global-mode 1)
            (isearch-mode t)
            (unwind-protect
                (progn (lean4-test-isearch-type "\\forall ")
                       (should (equal isearch-string "\\forall ")))
              (isearch-done))))
      (kill-buffer buf))))

(ert-deftest lean4-test-minibuffer-gets-abbrevs-from-lean-buffers ()
  (let ((lean-buf (generate-new-buffer "src.lean"))
        (other (generate-new-buffer "notes.txt"))
        (mini (generate-new-buffer " *fake minibuffer*")))
    (unwind-protect
        (progn
          (with-current-buffer lean-buf (let ((lean4-mode-hook nil)) (lean4-mode)))
          (dolist (case `((,lean-buf lean t) (,other lean nil) (,other t t) (,lean-buf nil nil)))
            (with-current-buffer mini
              (lean4-abbrev-mode -1)
              (let ((lean4-abbrev-elsewhere (nth 1 case)))
                (cl-letf (((symbol-function 'minibuffer-selected-window)
                           (lambda () (let ((w (selected-window)))
                                        (set-window-buffer w (car case)) w))))
                  (lean4-abbrev--minibuffer-setup)))
              (should (eq (and lean4-abbrev-mode t) (nth 2 case))))))
      (mapc #'kill-buffer (list lean-buf other mini)))))

(ert-deftest lean4-test-abbrevs-in-prompts-ignore-quotes ()
  "Quotes are search syntax in prompts, not Lean strings."
  (with-temp-buffer
    (lean4-abbrev-mode 1)
    (lean4-test-type "\"\\forall")
    (should (equal (buffer-string) "\"∀"))))

(ert-deftest lean4-test-abbrev-survives-prompt-rewriting ()
  "Ivy writes its prompt anew, just before the input, after each key."
  (cl-letf (((symbol-function 'minibufferp) #'always))
    (with-temp-buffer
      (insert "Find: ")
      (lean4-abbrev-mode 1)
      (let ((end (point-marker)))
        (cl-flet ((type (keys)
                    (dolist (key (split-string keys "" t))
                      (lean4-test-type key)
                      (save-excursion
                        (goto-char (point-min))
                        (delete-region (point-min) end)
                        (insert "(1/9) Find: ")
                        (set-marker end (point))))))
          (type "\\alpha")
          (should (equal (buffer-string) "(1/9) Find: α"))
          (type " \\le x")
          (should (equal (buffer-string) "(1/9) Find: α ≤ x"))
          (delete-region end (point))
          (type "\\<>x")
          (should (equal (buffer-string) "(1/9) Find: ⟨x⟩")))))))

;;;; Typing hint

(ert-deftest lean4-test-typing-hint ()
  (lean4-test-typing
    (insert "x ∀ y")
    (let (hint)
      (goto-char 3)                     ; on ∀
      (lean4-abbrev-eldoc-function (lambda (doc &rest _) (setq hint doc)))
      (should (string-prefix-p "∀  " (substring-no-properties hint)))
      (should (string-match-p "\\\\forall" hint))
      ;; Right after the symbol works too.
      (setq hint nil)
      (goto-char 4)
      (lean4-abbrev-eldoc-function (lambda (doc &rest _) (setq hint doc)))
      (should (string-prefix-p "∀" (substring-no-properties hint)))
      ;; Plain ASCII gives no hint.
      (setq hint nil)
      (goto-char (point-max))
      (should-not (lean4-abbrev-eldoc-function (lambda (doc &rest _) (setq hint doc))))
      (should-not hint)
      (let ((lean4-abbrev-show-hint nil))
        (goto-char 3)
        (should-not (lean4-abbrev-eldoc-function #'ignore))))))

(ert-deftest lean4-test-typing-hint-registered ()
  (lean4-test-typing
    (should (memq #'lean4-abbrev-eldoc-function eldoc-documentation-functions))
    ;; Eglot appends its hover function (depth 90) after the mode is on;
    ;; the hint must still come after it.
    (add-hook 'eldoc-documentation-functions #'eglot-hover-eldoc-function t t)
    (let ((fns (remq t eldoc-documentation-functions)))
      (should (eq (car (last fns)) #'lean4-abbrev-eldoc-function))))
  (let ((name " *lean4-test-goal-hint*"))
    (unwind-protect
        (progn (lean4-ensure-info-buffer name)
               (with-current-buffer name
                 (should (memq #'lean4-abbrev-eldoc-function eldoc-documentation-functions))))
      (kill-buffer name))))

;;;; Newline indentation

(defun lean4-test-newline-indent (before)
  "Return the indentation RET gives after the text BEFORE (point at its end)."
  (lean4-test-with-buffer before
    (goto-char (point-max))
    (lean4-newline-and-indent)
    (should (looking-at-p "$"))
    (current-indentation)))

(ert-deftest lean4-test-newline-indentation-cases ()
  (dolist (case '(("theorem foo : True := by" . 2)
                  ("theorem foo : True := by -- the proof" . 2)
                  ("  have h : p := by" . 4)
                  ("  exact foo" . 2)
                  ("  · intro x" . 4)
                  ("  · have := by" . 6)
                  ("def f : Nat → Nat" . 4)
                  ("theorem foo (x : Nat)" . 4)
                  ("@[simp] lemma bar (x : Nat)" . 4)
                  ("def f (n : Nat) : Nat :=" . 2)
                  ("instance : Foo Nat where" . 2)
                  ("  fun x =>" . 4)
                  ("  fun x ↦" . 4)
                  ("  if h then" . 4)
                  ("  calc" . 4)
                  ("def f := 1" . 0)
                  ("theorem foo : True := trivial" . 0)
                  ("-- a comment" . 0)
                  ("  let s := \"a -- b := by\"" . 2)
                  ("" . 0)))
    (should (equal (cons (car case) (lean4-test-newline-indent (car case))) case))))

(ert-deftest lean4-test-newline-splits-line ()
  (lean4-test-with-buffer "theorem foo : True := by|   trivial"
    (lean4-newline-and-indent)
    (should (equal (buffer-string) "theorem foo : True := by\n  trivial"))
    (should (looking-at "trivial"))))

(ert-deftest lean4-test-newline-finishes-abbreviation ()
  (lean4-test-typing
    (lean4-test-type "theorem t : ∀ x, x \\to")
    (lean4-newline-and-indent)
    (should (string-match-p "x →\n" (buffer-string)))))

(ert-deftest lean4-test-evil-open-line-uses-context ()
  "Evil's o runs `indent-according-to-mode' on a blank line in column 0."
  (lean4-test-with-buffer "theorem foo : True := by|\n"
    (end-of-line)
    (newline)
    (indent-according-to-mode)
    (should (= (current-indentation) 2))))

(ert-deftest lean4-test-evil-open-line-at-top-level-stays-at-zero ()
  "Evil's o after a top-level line must not fall back to cycling."
  (dolist (line '("public import Mathlib.LinearAlgebra.Matrix.Notation"
                  "import Mathlib.Order.Basic"
                  "open Filter Topology"
                  "def f := 1"
                  "end Foo"))
    (lean4-test-with-buffer (concat "module\n\n" line "|\n")
      (end-of-line)
      (newline)
      (let ((this-command 'evil-open-below))
        (indent-according-to-mode))
      (should (equal (cons line (current-column)) (cons line 0))))))

(ert-deftest lean4-test-tab-on-top-level-blank-line-still-cycles ()
  "An explicit TAB where the context says 0 can still indent by hand."
  (lean4-test-with-buffer "theorem t : True := by\n    trivial\ndef f := 1\n|"
    (let ((this-command 'indent-for-tab-command))
      (lean4-indent-line))
    (should (> (current-indentation) 0))))

(ert-deftest lean4-test-backspace-removes-one-indentation-step ()
  (lean4-test-with-buffer "  · intro x\n    |"
    (lean4-delete-backward-indentation 1)
    (should (= (current-column) 2))
    (lean4-delete-backward-indentation 1)
    (should (= (current-column) 0)))
  ;; Odd columns go to the previous step.
  (lean4-test-with-buffer "   |"
    (lean4-delete-backward-indentation 1)
    (should (= (current-column) 2)))
  ;; After code, an ordinary backspace.
  (lean4-test-with-buffer "  foo  |"
    (lean4-delete-backward-indentation 1)
    (should (equal (buffer-string) "  foo "))))

(ert-deftest lean4-test-ret-and-del-bound ()
  (should (eq (keymap-lookup lean4-mode-map "RET") #'lean4-newline-and-indent))
  (should (eq (keymap-lookup lean4-mode-map "DEL") #'lean4-delete-backward-indentation)))

;;;; Import completion

(defun lean4-test-make-project (dir)
  "Create a fake Lake project with a package and sources under DIR."
  (lean4-test-touch dir "lean-toolchain" "lakefile.lean" "Demo.lean"
                    "Demo/Basic.lean" "Demo/Algebra/Group.lean" "Demo/Algebra/Ring.lean"
                    "Demo/Order.lean" "Demo/Order/Lattice.lean"
                    ".lake/build/lib/lean/Demo.olean"
                    ".lake/packages/batteries/Batteries.lean"
                    ".lake/packages/batteries/Batteries/Data/List.lean"
                    ".lake/packages/batteries/.lake/build/Junk.lean"
                    ".git/Hidden.lean"))

(ert-deftest lean4-test-import-modules-collected ()
  (lean4-test-with-temp-dir dir
    (lean4-test-make-project dir)
    (lean4-imports-refresh)
    (cl-letf (((symbol-function 'lean4-imports--toolchain-modules)
               (lambda (_) '("Init" "Init.Core" "Lean.Elab"))))
      (let ((modules (append (lean4-imports-modules dir) nil)))
        (should (equal modules (sort (copy-sequence modules) #'string<)))
        (dolist (m '("Demo" "Demo.Basic" "Demo.Algebra.Group" "Demo.Order.Lattice"
                     "Batteries" "Batteries.Data.List" "Init.Core" "Lean.Elab"))
          (should (member m modules)))
        (dolist (m '("lakefile" "Junk" "Hidden" ".lake.build.lib.lean.Demo"))
          (should-not (member m modules)))))
    (lean4-imports-refresh)))

(ert-deftest lean4-test-import-children-one-segment ()
  (let ((modules ["Demo" "Demo.Algebra.Group" "Demo.Algebra.Ring" "Demo.Basic"
                  "Demo.Order" "Demo.Order.Lattice" "Demo.OrderDual" "Init"]))
    (should (equal (lean4-imports-children modules "Demo.")
                   '("Demo.Algebra" "Demo.Basic" "Demo.Order" "Demo.OrderDual")))
    (let ((cands (lean4-imports-children modules "Demo.")))
      ;; Entries with deeper modules are marked; leaves are not.
      (should (get-text-property 0 'lean4-import-more (nth 0 cands)))
      (should (get-text-property 0 'lean4-import-more (nth 2 cands)))
      (should-not (get-text-property 0 'lean4-import-more (nth 1 cands))))
    (should (equal (lean4-imports-children modules "Demo.Alg")
                   '("Demo.Algebra")))
    (should (equal (lean4-imports-children modules "Demo.Algebra.")
                   '("Demo.Algebra.Group" "Demo.Algebra.Ring")))
    (should (equal (lean4-imports-children modules "") '("Demo" "Init")))
    (should-not (lean4-imports-children modules "Zzz"))))

(ert-deftest lean4-test-import-completion-at-point ()
  (lean4-test-with-temp-dir dir
    (lean4-test-make-project dir)
    (lean4-imports-refresh)
    (cl-letf (((symbol-function 'lean4-imports--toolchain-modules) (lambda (_) '("Init"))))
      (let ((lean4-mode-hook nil) (buf (find-file-noselect (expand-file-name "Demo/New.lean" dir))))
        (unwind-protect
            (with-current-buffer buf
              (cl-letf (((symbol-function 'eglot-ensure) #'ignore)) (lean4-mode))
              (insert "import Demo.Or")
              (let* ((capf (lean4-imports-completion-at-point))
                     (table (nth 2 capf))
                     (prefix (buffer-substring (nth 0 capf) (nth 1 capf))))
                (should (equal prefix "Demo.Or"))
                (should (equal (all-completions prefix table) '("Demo.Order")))
                (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function)
                                        (car (all-completions prefix table)))
                               " …")))
              ;; Second module on the same line, and `public import'.
              (erase-buffer)
              (insert "public import Demo.Basic Demo.Al")
              (should (equal (buffer-substring (nth 0 (lean4-imports-completion-at-point)) (point))
                             "Demo.Al"))
              ;; Not on other lines, nor on the keyword itself.
              (erase-buffer)
              (insert "theorem Demo.Or")
              (should-not (lean4-imports-completion-at-point))
              (erase-buffer)
              (insert "impo")
              (should-not (lean4-imports-completion-at-point))
              (should (memq #'lean4-imports-completion-at-point completion-at-point-functions))
              (set-buffer-modified-p nil))
          (kill-buffer buf))))
    (lean4-imports-refresh)))

;;;; Performance-related behavior

(ert-deftest lean4-test-lsp-ranges-to-regions-matches-eglot ()
  (with-temp-buffer
    (dotimes (i 50) (insert (format "line %d with some text ∀ x\n" i)))
    (let ((ranges (list (list :start '(:line 3 :character 2) :end '(:line 3 :character 9))
                        (list :start '(:line 40 :character 0) :end '(:line 45 :character 5))
                        (list :start '(:line 0 :character 0) :end '(:line 1 :character 0))
                        (list :start '(:line 10 :character 100) :end '(:line 10 :character 200)))))
      (should (equal (lean4-lsp-ranges-to-regions ranges)
                     (mapcar #'eglot-range-region ranges)))
      (should (equal (lean4-lsp-ranges-to-regions (vconcat ranges))
                     (mapcar #'eglot-range-region ranges))))))

(ert-deftest lean4-test-incremental-diagnostics-accumulate ()
  (with-temp-buffer
    (let ((d1 (lean4-test-diag 1 "error one"))
          (d2 (lean4-test-diag 5 "error two"))
          (done (lean4-test-diag 0 "Goals accomplished!" :isSilent t :leanTags [2]))
          (stale (lean4-test-diag 0 "Imports are out of date and should be rebuilt; ..." :severity 3)))
      ;; A full report, then increments for the same version.
      (should (equal (lean4-markers-accumulate (vector d1) nil 3) (vector d1)))
      (should (equal (lean4-markers-accumulate (vector done d2) t 3) (vector d1 d2)))
      (should (equal (length lean4-markers--accomplished) 1))
      ;; A late increment for an older version is ignored.
      (should (equal (lean4-markers-accumulate (vector stale) t 2) (vector d1 d2)))
      (should-not lean4-markers--stale)
      (lean4-markers-accumulate (vector stale) t 3)
      (should lean4-markers--stale)
      ;; A full report replaces everything.
      (should (equal (lean4-markers-accumulate (vector d2) nil 4) (vector d2)))
      (should-not lean4-markers--accomplished)
      (should-not lean4-markers--stale))))

(ert-deftest lean4-test-marks-not-redrawn-when-unchanged ()
  (with-temp-buffer
    (insert "a\nb\nc\n")
    (let ((lean4-show-goals-accomplished t)
          (ranges (list (plist-get (lean4-test-diag 1 "") :range))))
      (lean4-markers-record ranges nil)
      (lean4-markers-update-goals-accomplished)
      (let ((ov (car lean4-markers--overlays)))
        (lean4-markers-record (copy-tree ranges) nil)
        (lean4-markers-update-goals-accomplished)
        ;; Same overlay object: nothing was redrawn.
        (should (eq ov (car lean4-markers--overlays)))
        (should (overlay-buffer ov))))))

(ert-deftest lean4-test-idle-refresh-only-when-point-moves ()
  (lean4-test-with-buffer "theorem t : True := by\n  trivial\n"
    (let ((refreshes 0)
          (lean4--idle-buffer nil) (lean4--idle-tick nil) (lean4--idle-point nil))
      (cl-letf (((symbol-function 'lean4-info-buffer-refresh) (lambda () (cl-incf refreshes))))
        (lean4--idle-function)            ; new buffer: refresh
        (lean4--idle-function)            ; nothing changed: no refresh
        (lean4--idle-function)
        (should (= refreshes 1))
        (goto-char (point-min))
        (lean4--idle-function)            ; point moved: refresh
        (should (= refreshes 2))
        (lean4--idle-invalidate)          ; e.g. window layout changed
        (lean4--idle-function)
        (should (= refreshes 3))))))

(ert-deftest lean4-test-info-redisplay-skips-identical-content ()
  (let ((name lean4-info-buffer-name))
    (unwind-protect
        (lean4-test-with-buffer "theorem t : True := by\n  trivial\n"
          (lean4-ensure-info-buffer name)
          (cl-letf (((symbol-function 'lean4-info-buffer-active) (lambda (_) t))
                    ((symbol-function 'flymake-diagnostics) (lambda (&rest _) nil)))
            (let ((lean4-info--goals ["⊢ True"]) (lean4-info--term-goal nil))
              (lean4-info-buffer-redisplay)
              (let ((tick (with-current-buffer name (buffer-modified-tick))))
                (lean4-info-buffer-redisplay)
                (should (= tick (with-current-buffer name (buffer-modified-tick)))))
              ;; New content is drawn.
              (let ((lean4-info--goals ["⊢ False"]))
                (lean4-info-buffer-redisplay)
                (should (string-match-p "False" (with-current-buffer name (buffer-string)))))
              ;; So is the same content after the buffer was changed by someone else.
              (with-current-buffer name (let ((inhibit-read-only t)) (erase-buffer)))
              (let ((lean4-info--goals ["⊢ False"]))
                (lean4-info-buffer-redisplay)
                (should (string-match-p "False" (with-current-buffer name (buffer-string))))))))
      (when (get-buffer name) (kill-buffer name)))))

(ert-deftest lean4-test-uri-buffers-cached-and-revalidated ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "A.lean")
    (let* ((file (expand-file-name "A.lean" dir))
           (uri (eglot-path-to-uri file))
           (buf (find-file-noselect file))
           (slow 0))
      (unwind-protect
          (cl-letf (((symbol-function 'eglot--managed-buffers) (lambda (_) (list buf))))
            (advice-add 'lean4--uri-buffers-uncached :before (lambda (&rest _) (cl-incf slow))
                        '((name . count)))
            (unwind-protect
                (progn
                  (clrhash lean4--uri-buffer-cache)
                  (should (equal (lean4-uri-buffers 'srv uri) (list buf)))
                  (should (equal (lean4-uri-buffers 'srv uri) (list buf)))
                  (should (= slow 1))
                  ;; A killed buffer is not returned from the cache.
                  (kill-buffer buf)
                  (should-not (lean4-uri-buffers 'srv uri)))
              (advice-remove 'lean4--uri-buffers-uncached 'count)))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest lean4-test-send-changes-delay-is-buffer-local ()
  (let ((lean4-send-changes-delay 0.1))
    (lean4-test-with-buffer "x"
      (should (local-variable-p 'eglot-send-changes-idle-time))
      (should (= eglot-send-changes-idle-time 0.1)))
    (should (= (default-value 'eglot-send-changes-idle-time) 0.5))))

;;;; Infoview bridge (no browser)

(require 'lean4-infoview)

(defmacro lean4-test-with-infoview-server (&rest body)
  "Run BODY with the infoview server on a fake package; bind `url'."
  (declare (indent 0))
  `(lean4-test-with-temp-dir dir
     (lean4-test-touch dir "package-0.15.0/dist/loader.production.min.js"
                       "package-0.15.0/dist/index.css")
     (with-temp-file (expand-file-name "package-0.15.0/dist/index.css" dir)
       (insert "body{}"))
     (let ((lean4-infoview-directory dir)
           (lean4-infoview-package-version "0.15.0"))
       (unwind-protect
           (let ((url (lean4-infoview-start)))
             (ignore url)
             ,@body)
         (lean4-infoview-stop)))))

;; `y-or-n-p' and the download are replaced: ASKED and INSTALLED count them.
(ert-deftest lean4-test-infoview-asks-before-download ()
  (lean4-test-with-temp-dir dir
    (let ((lean4-infoview-directory dir)
          (lean4-infoview-display 'none)
          (lean4-infoview--declined nil)
          (inhibit-message t)
          (asked 0) (installed 0) (answer nil))
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (&rest _)
                   (cl-incf asked)
                   (if (eq answer 'quit) (signal 'quit nil) answer)))
                ((symbol-function 'url-copy-file)
                 (lambda (&rest _) (error "Unexpected download")))
                ((symbol-function 'lean4-infoview-install)
                 (lambda (&rest _)
                   (cl-incf installed)
                   (lean4-test-touch dir (format "package-%s/dist/loader.production.min.js"
                                                 lean4-infoview-package-version)))))
        (unwind-protect
            (progn
              ;; No: nothing is downloaded or started, and nothing signals,
              ;; so a mode hook goes on.
              (should-not (lean4-infoview-open))
              (should (equal (list asked installed) '(1 0)))
              (should-not (lean4-infoview-url))
              ;; From Lisp, such as that hook in the next file: not again.
              (should-not (lean4-infoview-open))
              (should (= asked 1))
              ;; The commands do ask again.
              (should-not (call-interactively #'lean4-infoview-open))
              (should-not (call-interactively #'lean4-infoview-toggle))
              (should (equal (list asked installed) '(3 0)))
              ;; Quitting the question counts as a no.
              (setq lean4-infoview--declined nil answer 'quit)
              (should (eq (condition-case nil (lean4-infoview-open) (quit 'quit)) 'quit))
              (should-not (lean4-infoview-open))
              (should (equal (list asked installed) '(4 0)))
              ;; Yes: downloaded and started; afterwards there is no question.
              (setq answer t)
              (should (call-interactively #'lean4-infoview-open))
              (should (equal (list asked installed) '(5 1)))
              (should (lean4-infoview-open))
              (should (equal (list asked installed) '(5 1))))
          (lean4-infoview-stop))))))

(defun lean4-test-http-raw (url chunks count)
  "Send CHUNKS (strings) on one connection to URL; return COUNT responses.
Each response is (STATUS . BODY).  The server keeps connections open,
so responses are delimited by their Content-Length."
  (let* ((port (string-to-number (car (last (split-string (string-trim-right url "/") ":")))))
         (data "")
         (proc (make-network-process :name "test-http" :host "127.0.0.1" :service port
                                     :coding 'binary :noquery t
                                     :filter (lambda (_ s) (setq data (concat data s)))))
         responses)
    (dolist (chunk chunks)
      (process-send-string proc chunk)
      (accept-process-output nil 0.05))
    (let ((deadline (+ (float-time) 5)))
      (while (and (< (length responses) count) (< (float-time) deadline))
        (accept-process-output nil 0.02)
        (let ((header-end (string-search "\r\n\r\n" data)))
          (when header-end
            (let* ((head (substring data 0 header-end))
                   (len (if (string-match "Content-Length: \\([0-9]+\\)" head)
                            (string-to-number (match-string 1 head)) 0))
                   (end (+ header-end 4 len)))
              (when (>= (length data) end)
                (push (cons (and (string-match "\\`HTTP/1.1 \\([0-9]+\\)" head)
                                 (string-to-number (match-string 1 head)))
                            (decode-coding-string (substring data (+ header-end 4) end) 'utf-8))
                      responses)
                (setq data (substring data end))))))))
    (delete-process proc)
    (nreverse responses)))

(defun lean4-test-http (url method path &optional body)
  "Send an HTTP request to the server at URL; return (STATUS . BODY)."
  (car (lean4-test-http-raw
        url (list (concat method " " path " HTTP/1.1\r\nHost: x\r\n"
                          (if body (format "Content-Type: application/json\r\nContent-Length: %d\r\n"
                                           (string-bytes body))
                            "")
                          "\r\n" (or body "")))
        1)))

(ert-deftest lean4-test-flymake-version-checked-at-load ()
  "Compiling against another Flymake doesn't settle which one Emacs runs."
  (let* ((form (with-temp-buffer
                 (insert-file-contents (locate-library "lean4-mode.el"))
                 (search-forward "(defconst lean4--flymake-structured-text-p")
                 (goto-char (match-beginning 0))
                 (nth 2 (read (current-buffer)))))
         (compiled (cl-letf (((symbol-function 'cl-struct-slot-info)
                              (lambda (_) '((message)))))
                     (byte-compile `(lambda () ,form)))))
    (cl-letf (((symbol-function 'cl-struct-slot-info) (lambda (_) '((text)))))
      (should-not (funcall compiled)))))

(ert-deftest lean4-test-infoview-quits-without-asking ()
  "Neither the server nor its connections make Emacs ask before exiting."
  (lean4-test-with-infoview-server
    (let ((client (make-network-process
                   :name "test-http" :host "127.0.0.1" :noquery t
                   :service (process-contact lean4-infoview--server :service)))
          (ours (lambda () (seq-filter (lambda (p) (string-prefix-p "lean4-infoview" (process-name p)))
                                       (process-list))))
          (deadline (+ (float-time) 5)))
      (unwind-protect
          (progn
            (while (and (< (length (funcall ours)) 2) (< (float-time) deadline))
              (accept-process-output nil 0.02))
            (should (= (length (funcall ours)) 2))
            (should-not (seq-some #'process-query-on-exit-flag (funcall ours))))
        (delete-process client)))))

(ert-deftest lean4-test-infoview-several-requests-per-connection ()
  "Requests sent together, or split across packets, are all answered."
  (lean4-test-with-infoview-server
    (let ((get (lambda (path) (concat "GET " path " HTTP/1.1\r\nHost: x\r\n\r\n"))))
      ;; Two requests in one packet (pipelined).
      (should (equal (mapcar #'car (lean4-test-http-raw
                                    url (list (concat (funcall get "/dist/index.css")
                                                      (funcall get "/host/keys.js")))
                                    2))
                     '(200 200)))
      ;; A request split across packets, then another on the same connection.
      (let ((r (funcall get "/dist/index.css")))
        (should (equal (lean4-test-http-raw
                        url (list (substring r 0 10) (substring r 10) r) 2)
                       '((200 . "body{}") (200 . "body{}"))))))))

(ert-deftest lean4-test-infoview-serves-page-and-files ()
  (lean4-test-with-infoview-server
    (let ((page (lean4-test-http url "GET" "/")))
      (should (= (car page) 200))
      (should (string-match-p "/host/client.js" (cdr page)))
      (should (string-match-p "--vscode-editor-background" (cdr page))))
    (should (equal (lean4-test-http url "GET" "/dist/index.css") '(200 . "body{}")))
    (should (= (car (lean4-test-http url "GET" "/host/client.js")) 200))
    (should (= (car (lean4-test-http url "GET" "/host/keys.js")) 200))
    ;; Nothing outside the package directories is served.
    (with-temp-file (expand-file-name "secret.txt" lean4-infoview-directory) (insert "secret"))
    (should (= (car (lean4-test-http url "GET" "/dist/../../secret.txt")) 404))
    (should (= (car (lean4-test-http url "GET" "/dist/%2e%2e/%2e%2e/secret.txt")) 404))
    (should (= (car (lean4-test-http url "GET" "/host/../../../../../../etc/passwd")) 404))
    ;; A ".." that stays inside is fine.
    (should (= (car (lean4-test-http url "GET" "/dist/../dist/index.css")) 200))
    (should (= (car (lean4-test-http url "GET" "/nope")) 404))))

(defmacro lean4-test-with-fake-page (&rest body)
  "Run BODY with a ready fake page \"p\" whose messages are collected in `sent'."
  (declare (indent 0))
  `(let ((sent nil)
         (lean4-infoview--clients (make-hash-table :test #'equal)))
     (puthash "p" (list :ready t) lean4-infoview--clients)
     (cl-letf (((symbol-function 'lean4-infoview--send)
                (lambda (id message) (push (cons id message) sent))))
       ,@body)))

(defun lean4-test-page-call (method &rest args)
  "Simulate the fake page calling EditorApi METHOD with ARGS (id 1)."
  (lean4-infoview--handle-call
   (json-serialize (list :client "p" :id 1 :method method :args (vconcat args)))))

(ert-deftest lean4-test-infoview-insert-text ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "A.lean")
    (let* ((file (expand-file-name "A.lean" dir))
           (buf (find-file-noselect file))
           (uri (eglot-path-to-uri file)))
      (unwind-protect
          (lean4-test-with-fake-page
            (with-current-buffer buf
              (insert "theorem t : True := by\n    trivial\n"))
            (cl-letf (((symbol-function 'lean4-infoview--uri-buffer) (lambda (_) buf)))
              ;; "above": on its own line(s) above, with the line's indentation.
              (lean4-test-page-call "insertText" "skip\nskip" "above"
                                    (list :textDocument (list :uri uri)
                                          :position (list :line 1 :character 4)))
              (should (equal (with-current-buffer buf (buffer-string))
                             "theorem t : True := by\n    skip\n    skip\n    trivial\n"))
              ;; "here": exactly at the position.
              (lean4-test-page-call "insertText" "X" "here"
                                    (list :textDocument (list :uri uri)
                                          :position (list :line 0 :character 0)))
              (should (string-prefix-p "Xtheorem" (with-current-buffer buf (buffer-string))))
              (should (equal (cdr (car sent)) '(:type "reply" :id 1 :result nil)))))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf)))))

(ert-deftest lean4-test-infoview-persistent-state-and-errors ()
  (lean4-test-with-fake-page
    (let ((lean4-infoview--persistent-state (make-hash-table :test #'equal)))
      (lean4-test-page-call "readPersistentState" "infoview" "k")
      (should (equal (cdr (pop sent)) '(:type "reply" :id 1 :result nil)))
      (lean4-test-page-call "savePersistentState" "infoview" "k" (list :a 1))
      (pop sent)
      (lean4-test-page-call "readPersistentState" "infoview" "k")
      (let ((value (plist-get (plist-get (cdr (pop sent)) :result) :value)))
        (should (equal (gethash "a" value) 1)))
      (lean4-test-page-call "deletePersistentState" "infoview" "k")
      (pop sent)
      (lean4-test-page-call "readPersistentState" "infoview" "k")
      (should (equal (cdr (pop sent)) '(:type "reply" :id 1 :result nil)))
      (lean4-test-page-call "noSuchMethod")
      (should (equal (plist-get (plist-get (cdr (pop sent)) :error) :code) -32601)))))

;; Each application in a goal adds a few levels of JSON; json-serialize
;; stops at 50.
(ert-deftest lean4-test-infoview-deep-messages ()
  "Messages too deep for `json-serialize' are encoded all the same."
  (let ((goal "n"))
    ;; Shaped like the interactive goal of `n + n + ... + n'.
    (dotimes (_ 40)
      (setq goal `(:tag [(:info (:p "1")) (:append [(:text "n + ") ,goal])])))
    (let* ((message `(:type "reply" :id 7 :result (:goals [(:type ,goal :isInserted :json-false
                                                             :ctx nil :names ["h" "𝓧"])])))
           (json (lean4-infoview--json-encode message)))
      ;; Emacs 30 and later fail here (Emacs 29's library had no such limit).
      (should (equal (lean4-infoview--json-decode json) message))
      (should (equal (lean4-infoview--json-encode-deep message) json))))
  ;; Deeper than Lisp recursion goes, as in a goal with thousands of terms.
  (let ((deep "n"))
    (dotimes (_ 3000) (setq deep (vector deep)))
    (should (equal (lean4-infoview--json-encode deep)
                   (concat (make-string 3000 ?\[) "\"n\"" (make-string 3000 ?\])))))
  ;; Exactly what `json-serialize' writes, for every kind of value.
  (let ((table (make-hash-table :test #'equal)))
    (puthash "k" [] table)
    (puthash 'sym (make-hash-table) table)
    (dolist (object `((:a 1 :b -2.5 :c "q\"é\n𝓧" :d t :e :json-false :f nil :g [])
                      ((a . 1) (b . [1 "two" :json-false]))
                      ,table
                      [1 [2 [3]] (:x [])]))
      (should (equal (lean4-infoview--json-encode-deep object)
                     (lean4-infoview--json-encode object))))))

(ert-deftest lean4-test-infoview-requests-keep-empty-objects ()
  "`{}' in the page's params must reach the server as {}, not null."
  (lean4-test-with-fake-page
    (let (forwarded)
      (cl-letf (((symbol-function 'lean4-infoview--server-for) (lambda (_) 'srv))
                ((symbol-function 'jsonrpc-async-request)
                 (lambda (_server method params &rest keys)
                   (setq forwarded (list method params))
                   (funcall (plist-get keys :success-fn) (list :ok t)))))
        (lean4-infoview--handle-call
         "{\"client\":\"p\",\"id\":1,\"method\":\"sendClientRequest\",\"args\":[\"file:///A.lean\",\"$/lean/rpc/call\",{\"method\":\"M\",\"params\":{},\"flag\":false}]}")
        (should (eq (car forwarded) :$/lean/rpc/call))
        (should (equal (lean4-infoview--json-encode (cadr forwarded))
                       "{\"method\":\"M\",\"params\":{},\"flag\":false}"))
        (should (equal (cdr (car sent)) '(:type "reply" :id 1 :result (:ok t))))))))

(ert-deftest lean4-test-infoview-notifications-only-to-subscribers ()
  (lean4-test-with-fake-page
    (puthash "q" (list :ready t) lean4-infoview--clients)
    (cl-letf (((symbol-function 'lean4--lean-server-p) (lambda (_) t)))
      (lean4-test-page-call "subscribeServerNotifications" "$/lean/fileProgress")
      (setq sent nil)
      (lean4-infoview-forward-server-notification 'srv '$/lean/fileProgress (list :x 1))
      (lean4-infoview-forward-server-notification 'srv 'window/logMessage (list :x 2))
      (should (equal sent '(("p" :type "call" :method "gotServerNotification"
                              :args ["$/lean/fileProgress" (:x 1)]))))
      ;; Client notifications (what Emacs sends) are duplicated the same way.
      (lean4-test-page-call "subscribeClientNotifications" "textDocument/didChange")
      (setq sent nil)
      (lean4-infoview--client-notification-advice 'srv :textDocument/didChange (list :y 1))
      (lean4-infoview--client-notification-advice 'srv :textDocument/didSave (list :y 2))
      (should (equal sent '(("p" :type "call" :method "sentClientNotification"
                              :args ["textDocument/didChange" (:y 1)])))))))

(ert-deftest lean4-test-infoview-apply-edit-both-eglot-signatures ()
  (let ((wedit (list :documentChanges
                     (vector (list :textDocument (list :uri "file:///A.lean" :version 1)
                                   :edits [])))))
    (should (equal (lean4-infoview--edit-uri wedit) "file:///A.lean"))
    (should (equal (lean4-infoview--edit-uri (list :changes (list :file:///B.lean [])))
                   "file:///B.lean"))
    (let (got)
      ;; Eglot <= 1.25: (WEDIT ORIGIN).
      (cl-letf (((symbol-function 'eglot--apply-workspace-edit)
                 (lambda (w origin) (setq got (list w origin)))))
        (lean4-infoview--apply-edit wedit)
        (should (equal got (list wedit 'lean4-infoview))))
      ;; Eglot 1.26: (SERVER WEDIT ORIGIN).
      (cl-letf (((symbol-function 'eglot--apply-workspace-edit)
                 (lambda (server w origin) (setq got (list server w origin))))
                ((symbol-function 'lean4-infoview--server-for) (lambda (_) 'srv)))
        (lean4-infoview--apply-edit wedit)
        (should (equal got (list 'srv wedit 'lean4-infoview)))))))

(ert-deftest lean4-test-infoview-integrity-check ()
  (lean4-test-with-temp-dir dir
    (let ((file (expand-file-name "x.bin" dir))) ; not .tgz: auto-compression would gzip it
      (with-temp-file file (insert "abc"))
      ;; sha512("abc") in base64, as computed by
      ;; printf abc | openssl dgst -sha512 -binary | base64
      (should (equal (lean4-infoview--integrity file)
                     "sha512-3a81oZNherrMQXNJriBBMRLm+k6JqX6iCp7u5ktV05ohkpkqJ0/BqDa6PCOj/uu9RU1EI2Q86A4qmslPpUyknw==")))))

(ert-deftest lean4-test-infoview-xwidget-keymap ()
  "The infoview's keys reach the page as Vim key names, with counts."
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "K") #'lean4-infoview-show-type))
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "g d") #'lean4-infoview-definition))
  ;; Emacs's keys too, where they don't clash with Vim's.
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "C-n") #'lean4-infoview-down))
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "M-w") #'lean4-infoview-copy-dwim))
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "C-f") #'lean4-infoview-right)) ; evil: page down
  (let (code)
    (cl-letf (((symbol-function 'lean4-infoview-eval) (lambda (c) (setq code c))))
      (lean4-infoview-hover)
      (should (equal code "window.leanKeys && leanKeys.hover()"))
      (lean4-infoview-down 3)
      (should (equal code "window.leanKeys && leanKeys.key(\"j\", 3)"))
      (lean4-infoview-search "a\"b")
      (should (equal code "window.leanKeys && leanKeys.search(\"a\\\"b\", false)")))))

(ert-deftest lean4-test-infoview-keys-like-a-read-only-buffer ()
  "The infoview zooms, pages and refuses edits as a read-only buffer."
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "+") #'text-scale-increase))
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "-") #'text-scale-decrease))
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "SPC") #'lean4-infoview-page-down))
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "DEL") #'lean4-infoview-page-up))
  ;; xwidget's own keys that would resize the widget or leave the page.
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "a") #'ignore))
  (should (eq (keymap-lookup lean4-infoview-keys-mode-map "f") #'ignore))
  ;; evil's editing keys and evil-collection's tab and URL keys are
  ;; taken over; none of them is one of the infoview's own keys.
  (should (member "x" lean4-infoview--read-only-keys))
  (should (member "J" lean4-infoview--ignored-keys))
  (dolist (key (append lean4-infoview--read-only-keys lean4-infoview--ignored-keys))
    (should-not (assoc key lean4-infoview--vim-keys)))
  (with-temp-buffer
    (should-error (lean4-infoview-read-only) :type 'buffer-read-only)))

(ert-deftest lean4-test-infoview-text-scale ()
  "Scaling the infoview's buffer's text scales the page's font."
  (let ((size (lambda ()
                (string-match "--vscode-editor-font-size: \\([0-9]+\\)px" (lean4-infoview--style))
                (string-to-number (match-string 1 (lean4-infoview--style))))))
    (with-temp-buffer
      (let ((lean4-infoview--xwidget-buffer (current-buffer))
            (base (funcall size)))
        (text-scale-set 2)
        (should (> (funcall size) base))
        ;; (A terminal frame, as in batch, can't scale text down.)
        (text-scale-set 0)
        (should (= (funcall size) base))))))

(ert-deftest lean4-test-infoview-refresh-style ()
  "A theme change restyles the pages, once for several changes in a row."
  (let (codes (lean4-infoview--style-timer nil))
    (cl-letf (((symbol-function 'lean4-infoview-eval) (lambda (c) (push c codes)))
              ((symbol-function 'lean4-infoview--style) (lambda () ":root { --x: 1 }")))
      (lean4-infoview-refresh-style)
      (should (string-match-p "getElementById('lean4-style')" (car codes)))
      (should (string-match-p "textContent = \":root { --x: 1 }\"" (car codes)))
      (should (string-match-p "classList.add(\"vscode-\\(dark\\|light\\)\")" (car codes)))
      (setq codes nil)
      (lean4-infoview--schedule-style 'some-theme)
      (lean4-infoview--schedule-style 'another-theme)
      (should-not codes)
      (with-timeout (2 (ert-fail "The style was not refreshed"))
        (while (not codes) (accept-process-output nil 0.02)))
      (accept-process-output nil 0.1)
      (should (= (length codes) 1))))
  (should (string-match-p "<style id=\"lean4-style\">" (lean4-infoview--page))))

(ert-deftest lean4-test-infoview-goto-name ()
  "gd on a hypothesis goes to where it was introduced, and back with xref."
  (let ((buf (generate-new-buffer "Goto.lean")))
    (unwind-protect
        (with-current-buffer buf
          (insert "theorem t1 (hq : q) : q := by\n  exact hq\n\n"
                  "example (a b c : Nat) (h : a = b) (h2 : b = c) : a = c := by\n"
                  "  rw [h]\n  intro hx\n  exact h2\n")
          (set-window-buffer (selected-window) buf)
          (search-backward "exact h2")
          (let ((lean4-infoview--last-buffer buf)
                (here (point)))
            (lean4-infoview-goto-name "h2")
            (should (looking-at-p "h2 : b = c"))
            (xref-go-back)
            (should (= (point) here))
            (lean4-infoview-goto-name "h")
            (should (looking-at-p "h : a = b"))
            (goto-char here)
            (lean4-infoview-goto-name "hx")
            (should (looking-at-p "hx\n"))
            ;; Not from another declaration, nor inaccessible names.
            (goto-char here)
            (lean4-infoview-goto-name "hq")
            (should (= (point) here))
            (lean4-infoview-goto-name "h✝")
            (should (= (point) here))))
      (kill-buffer buf))))

(ert-deftest lean4-test-infoview-yank-reads-a-motion ()
  "y copies the selection, or reads a motion as Vim's operator does."
  (with-temp-buffer
    (let (codes)
      (cl-letf (((symbol-function 'lean4-infoview-eval) (lambda (c) (push c codes))))
        (cl-letf (((symbol-function 'read-key)
                   (let ((keys (list ?i ?w ?y ?$ ?x)))
                     (lambda (&rest _) (pop keys)))))
          (lean4-infoview-yank 1)
          (lean4-infoview-yank 2)
          (lean4-infoview-yank 1)
          (should (equal (nreverse codes)
                         '("window.leanKeys && leanKeys.key(\"yiw\", 1)"
                           "window.leanKeys && leanKeys.key(\"yy\", 2)"
                           "window.leanKeys && leanKeys.key(\"y$\", 1)")))
          (setq codes nil)
          (lean4-infoview-yank 1)
          (should-not codes))
        ;; While selecting, y copies the selection and stops selecting.
        (lean4-infoview-visual)
        (should lean4-infoview--selecting)
        (lean4-infoview-yank 1)
        (should-not lean4-infoview--selecting)
        (should (equal (car codes) "window.leanKeys && leanKeys.key(\"y\", 1)"))))))

;; The page first assumes it has focus, though it opens beside the code.
(ert-deftest lean4-test-infoview-cursor-focus ()
  "A page is told at once whether the infoview's window is selected."
  (let* ((lean4-infoview--clients (make-hash-table :test #'equal))
         (lean4-infoview--last-buffer nil)
         (lean4-infoview--config nil)
         (iv (generate-new-buffer "*iv*"))
         (lean4-infoview--xwidget-buffer iv)
         codes)
    (unwind-protect
        (cl-letf (((symbol-function 'lean4-infoview-eval) (lambda (c) (push c codes)))
                  ((symbol-function 'frame-focus-state) (lambda (&rest _) t)))
          (lean4-infoview--initialize-client "p")
          (should (string-suffix-p "setFocused?.(false)" (car codes)))
          (save-window-excursion
            (switch-to-buffer iv)
            (lean4-infoview--focus)
            (should (string-suffix-p "setFocused?.(true)" (car codes)))
            ;; Emacs's frame lost focus: hollow, as Emacs's own cursor.
            (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) nil)))
              (lean4-infoview--focus)
              (should (string-suffix-p "setFocused?.(false)" (car codes))))))
      (kill-buffer iv))))

(ert-deftest lean4-test-infoview-style-region-foreground ()
  "A region with a light background and dark foreground (Solarized) stays readable."
  (let ((faces '((region :background "#93a1a1" :foreground "#002b36"))))
    (cl-letf* ((orig (symbol-function 'lean4-infoview--color))
               ((symbol-function 'lean4-infoview--color)
                (lambda (face attr fallback)
                  (let ((spec (cdr (assq face faces))))
                    (if (plist-member spec attr) (or (plist-get spec attr) fallback)
                      (funcall orig face attr fallback))))))
      (let ((css (lean4-infoview--style)))
        (should (string-match-p "--vscode-editor-selectionBackground: #93a1a1;" css))
        (should (string-match-p "--lean4-selection-foreground: #002b36;" css))
        (should (string-match-p "\\.highlight \\*.*color: var(--lean4-selection-foreground) !important" css))
        (should (string-match-p "--vscode-editorOverviewRuler-rangeHighlightForeground: #93a1a1;" css)))
      ;; A region with only a background leaves the text color alone.
      (setq faces '((region :background "#264f78" :foreground nil)))
      (let ((css (lean4-infoview--style)))
        (should (string-match-p "--lean4-selection-foreground: inherit;" css))
        (should-not (string-match-p "\\.highlight \\*" css))))))

(ert-deftest lean4-test-infoview-toggle-cursor ()
  (let ((lean4-infoview-cursor 'text) code)
    (should (string-match-p "data-cursor=\"text\"" (lean4-infoview--page)))
    (should (string-match-p "/host/caret.js" (lean4-infoview--page)))
    (should (string-match-p "--lean4-cursor: #" (lean4-infoview--style)))
    (let ((blink-cursor-mode t) (blink-cursor-interval 0.5) (blink-cursor-delay 0.2) (blink-cursor-blinks 10))
      (should (string-match-p "data-blink=\"0.5 0.2 10\"" (lean4-infoview--page))))
    (let ((blink-cursor-mode nil))
      (should (string-match-p "data-blink=\"off\"" (lean4-infoview--page))))
    (cl-letf (((symbol-function 'lean4-infoview-eval) (lambda (c) (setq code c))))
      (lean4-infoview-toggle-cursor)
      (should (eq lean4-infoview-cursor 'term))
      (should (equal code "window.leanKeys && leanKeys.setMode(\"term\")"))
      (should (string-match-p "data-cursor=\"term\"" (lean4-infoview--page))))))

;;;; Region indentation (evil's = operator)

(ert-deftest lean4-test-indent-region-keeps-code ()
  (lean4-test-with-buffer "theorem a : True := by\n  trivial\n   \ntheorem b : True := by\n    trivial\n"
    (indent-region (point-min) (point-max))
    (should (equal (buffer-string)
                   "theorem a : True := by\n  trivial\n\ntheorem b : True := by\n    trivial\n"))))

;;;; Fringe

(defun lean4-test-progress (kind from to)
  "Return a fileProgress item of KIND for the 0-based lines FROM to TO."
  (list :range (list :start (list :line from :character 0)
                     :end (list :line to :character 0))
        :kind kind))

(ert-deftest lean4-test-fringe-overlays-replaced-not-accumulated ()
  (with-temp-buffer
    (insert "line 1\nline 2\nline 3\n")
    (let ((lean4-show-file-progress 'both))
      (setq lean4-fringe-data (vector (lean4-test-progress 1 1 2))
            lean4-fringe--busy-since 0)
      (lean4-fringe-update-progress-overlays)
      (lean4-fringe-update-progress-overlays)
      (should (= (length (overlays-in (point-min) (point-max))) 1))
      (setq lean4-fringe-data [] lean4-fringe--busy-since nil)
      (lean4-fringe-update-progress-overlays)
      (should (= (length (overlays-in (point-min) (point-max))) 0)))))

(ert-deftest lean4-test-fringe-overlays-cleared-after-locals-reset ()
  "Bars drawn before the buffer's locals were reset are still cleared."
  (with-temp-buffer
    (insert "line 1\nline 2\nline 3\n")
    (let ((lean4-show-file-progress 'both))
      (setq lean4-fringe-data (vector (lean4-test-progress 1 0 3))
            lean4-fringe--busy-since 0)
      (lean4-fringe-update-progress-overlays)
      (should (= (length (overlays-in (point-min) (point-max))) 1))
      ;; As when the major mode runs again.
      (kill-all-local-variables)
      (setq lean4-fringe-data [])
      (lean4-fringe-update-progress-overlays)
      (should (= (length (overlays-in (point-min) (point-max))) 0)))))

(ert-deftest lean4-test-fringe-bar-waits-for-the-delay ()
  "No bar while processing is younger than `lean4-file-progress-delay'."
  (with-temp-buffer
    (insert "line 1\nline 2\nline 3\n")
    (let ((lean4-show-file-progress 'both)
          (lean4-file-progress-delay 0.5))
      (setq lean4-fringe-data (vector (lean4-test-progress 1 0 3))
            lean4-fringe--busy-since (float-time))
      (lean4-fringe-update-progress-overlays)
      (should-not (overlays-in (point-min) (point-max)))
      (setq lean4-fringe--busy-since (- (float-time) 1))
      (lean4-fringe-update-progress-overlays)
      (let ((ov (car (overlays-in (point-min) (point-max)))))
        (should ov)
        (should (equal (get-text-property 0 'display (overlay-get ov 'line-prefix))
                       '(left-fringe lean4-fringe-bar lean4-fringe-progress-face))))
      (let ((lean4-show-file-progress 'mode-line))
        (lean4-fringe-update-progress-overlays)
        (should-not (overlays-in (point-min) (point-max)))))))

(ert-deftest lean4-test-fringe-progress-in-the-mode-line ()
  (with-temp-buffer
    (insert (make-string 100 ?\n))
    (let ((lean4-show-file-progress 'both)
          (lean4-file-progress-delay 0.5))
      (cl-letf (((symbol-function 'lean4-markers-set-fatal) #'ignore)
                ((symbol-function 'lean4-fringe--schedule) #'ignore)
                ((symbol-function 'lean4-uri-buffers) (lambda (&rest _) (list (current-buffer)))))
        (lean4-fringe-update nil (vector (lean4-test-progress 1 64 100)) "file:///x.lean")
        (should (equal (substring-no-properties (lean4-fringe-mode-line)) " ⋯64%"))
        (let ((lean4-show-file-progress 'fringe))
          (should-not (lean4-fringe-mode-line)))
        (lean4-fringe-update nil [] "file:///x.lean")
        (should-not (lean4-fringe-mode-line))
        (should-not lean4-fringe--busy-since)))))

(ert-deftest lean4-test-fatal-error-notice ()
  "A fatal error shows a header line instead of a red bar, until it clears."
  (with-temp-buffer
    (let ((lean4-mode-hook nil)) (lean4-mode))
    (insert "line 1\nline 2\n")
    (setq header-line-format "original")
    (let ((lean4-show-file-progress 'both)
          (inhibit-message t))
      (cl-letf (((symbol-function 'lean4-fringe--schedule) #'ignore)
                ((symbol-function 'lean4-uri-buffers) (lambda (&rest _) (list (current-buffer)))))
        (lean4-fringe-update nil (vector (lean4-test-progress 2 0 2)) "file:///x.lean")
        (should (string-match-p "Lean stopped processing" header-line-format))
        (should (string-match-p "C-c C-d" header-line-format))
        (lean4-fringe-update-progress-overlays)
        (should-not (seq-filter (lambda (o) (overlay-get o 'lean4-fringe))
                                (overlays-in (point-min) (point-max))))
        (should-not (lean4-fringe-mode-line))
        (lean4-fringe-update nil [] "file:///x.lean")
        (should (equal header-line-format "original"))))))

(ert-deftest lean4-test-goals-accomplished-marks-do-not-pile-up ()
  "Re-running the major mode leaves one mark per line, not one more each time."
  (with-temp-buffer
    (insert "theorem a : True := trivial\ntheorem b : True := trivial\n")
    (let ((lean4-mode-hook nil)) (lean4-mode))
    (let ((lean4-show-goals-accomplished t)
          (ranges (list (list :start (list :line 0 :character 0)
                              :end (list :line 0 :character 7)))))
      (dotimes (_ 3)
        (let ((lean4-mode-hook nil)) (lean4-mode))
        (lean4-markers-record ranges nil)
        (lean4-markers-update-goals-accomplished))
      (should (= 1 (length (seq-filter (lambda (o) (overlay-get o 'lean4-goals-accomplished))
                                       (overlays-in (point-min) (point-max)))))))))

;;;; Hover popups

(defconst lean4-test-hover-markdown
  "```lean\nNat.succ (n : Nat) : Nat\n```\n***\nThe successor of `n`.\n\nUsing `Nat.succ n` should usually be avoided in favor of `n + 1`, which is the [simp normal\nform](https://lean-lang.org/x).\n***\n*import Init.Prelude*"
  "Lean's hover for `Nat.succ', shortened.")

(ert-deftest lean4-test-hover-render ()
  (let* ((text (lean4-hover-render lean4-test-hover-markdown 40))
         (lines (split-string text "\n")))
    (should (equal (car lines) "Nat.succ (n : Nat) : Nat"))
    ;; Code has Lean's highlighting.
    (let ((code (lean4-hover-render "```lean\nand_swap (p q : Prop) : q ∧ p\n```" 40)))
      (should (memq 'font-lock-type-face
                    (ensure-list (get-text-property (string-search "Prop" code) 'face code)))))
    (should (string-prefix-p "────" (nth 1 lines)))
    ;; Paragraphs are refilled, never inside a code span.
    (should (cl-every (lambda (l) (<= (length l) 40)) lines))
    (should (string-search "n + 1" text))
    (should-not (string-match-p "n +$" text))
    ;; Links open their URL; italics.
    (let ((link (string-search "simp normal form" text)))
      (should link)
      (should (equal (get-text-property link 'help-echo text) "https://lean-lang.org/x")))
    (should (eq (get-text-property (string-search "import" text) 'face text) 'italic))
    (should (equal (car (last lines)) "import Init.Prelude"))))

(ert-deftest lean4-test-hover-render-inline-code-terminates ()
  "Highlighting code must not clobber the match data the renderer walks with."
  (should (equal (substring-no-properties (lean4-hover--inline "a `n + 1` b `c` d"))
                 "a n + 1 b c d")))

(ert-deftest lean4-test-hover-render-drops-outer-rules ()
  (should (equal (substring-no-properties (lean4-hover-render "***\nhello\n***" 40)) "hello"))
  (should (equal (substring-no-properties (lean4-hover-render "a\n***\nb" 10))
                 (concat "a\n" (make-string 10 ?─) "\nb"))))

(ert-deftest lean4-test-hover-leaves-drags-alone ()
  "A drag over Lean code keeps the mouse, and tracking ends with it."
  (let ((before (default-value 'track-mouse))
        (binding (lookup-key special-event-map [mouse-movement]))
        (lean4-hover-popup 'mouse)
        (lean4-hover--tracking nil)
        (lean4-hover--resting nil)
        (lean4-hover--rest-timer nil))
    (with-temp-buffer
      (insert "theorem foo")
      (setq-local lean4-hover-mode t)
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (unwind-protect
            (progn
              ;; Resting on a term tracks the mouse...
              (lean4-hover--help-echo (selected-window) nil 2)
              (should lean4-hover--tracking)
              (should (default-value 'track-mouse))
              (lean4-hover-hide)
              (should (equal (default-value 'track-mouse) before))
              ;; ... but not during a drag.
              (track-mouse
                (lean4-hover--help-echo (selected-window) nil 2)
                (should-not lean4-hover--tracking)
                (should (equal (lookup-key special-event-map [mouse-movement]) binding)))
              (should (equal (default-value 'track-mouse) before))
              ;; A press in the popup stops tracking, but keeps the popup.
              (lean4-hover--help-echo (selected-window) nil 2)
              (cl-letf (((symbol-function 'lean4-hover--popup-frame-p) #'always)
                        (last-input-event
                         `(down-mouse-1 (,(selected-window) 1 (0 . 0) 0))))
                (lean4-hover--pre-command)
                (should lean4-hover--resting)
                (should-not lean4-hover--tracking)
                (should (equal (default-value 'track-mouse) before))))
          (lean4-hover-hide))))))

(ert-deftest lean4-test-hover-contents-string ()
  (should (equal (lean4-hover--contents-string "x") "x"))
  (should (equal (lean4-hover--contents-string '(:kind "markdown" :value "y")) "y"))
  (should (equal (lean4-hover--contents-string ["a" (:value "b")]) "a\n\nb")))

;;;; Flymake's diagnostics

(ert-deftest lean4-test-diagnostic-accessors-not-inlined ()
  "Compiled code must use the running Flymake's accessors, not a copy.
Inlined ones read the wrong field if Flymake was another version when
compiling, which left the goal buffer empty."
  (dolist (names '((lean4-diagnostic-data . flymake-diagnostic-data)
                   (lean4-diagnostic-text . flymake-diagnostic-text)))
    (let ((compiled (byte-compile (symbol-function (car names)))))
      (should (byte-code-function-p compiled))
      (cl-letf (((symbol-function (cdr names)) (lambda (diag) (list 'running diag))))
        (should (equal (funcall compiled 'diag) '(running diag))))))
  (dolist (file '("lean4-info.el" "lean4-mode.el"))
    (with-temp-buffer
      (insert-file-contents (expand-file-name file lean4-test-root))
      (should-not (re-search-forward "(flymake-diagnostic-\\(?:data\\|text\\)" nil t)))))

;;;; Names in docstrings

(defun lean4-test-docstring-name (text)
  "Return the name looked up at the `|' in the Lean TEXT, or nil."
  (with-temp-buffer
    (delay-mode-hooks (lean4-mode))
    (insert text)
    (goto-char (point-min))
    (search-forward "|")
    (delete-char -1)
    (let* ((bounds (lean4-docstring-bounds (point)))
           (span (and bounds (lean4-docstring--span (point) bounds)))
           (name (and span (lean4-docstring--name (point) span))))
      (and name (buffer-substring-no-properties (car name) (cdr name))))))

;;;; Peeking at definitions

(defconst lean4-test-peek-source "\
/-- One. -/
def one := 1

/-- Two,
with more. -/
@[simp, to_additive two']
theorem two :
    1 + 1 = 2 := by

  rfl

-- A remark.
open Nat in
/-- Three. -/
def three := 3
"
  "A file to peek at.")

(defun lean4-test-peek (name)
  "Return (TEXT NAMED) for peeking at the first NAME in the test source."
  (let ((file (make-temp-file "peek" nil ".lean" lean4-test-peek-source)))
    (unwind-protect
        (with-temp-buffer
          (insert lean4-test-peek-source)
          (goto-char (point-min))
          (search-forward name)
          (goto-char (match-beginning 0))
          (pcase-let ((`(,text ,beg ,end)
                       (lean4-peek--source file (line-number-at-pos) (current-column))))
            (list (substring-no-properties text)
                  (substring-no-properties text beg end))))
      (delete-file file))))

(ert-deftest lean4-test-peek-source ()
  "A peek shows a whole declaration, with what leads up to it."
  (should (equal (lean4-test-peek "one :=") '("/-- One. -/\ndef one := 1" "one")))
  (pcase-let ((`(,text ,name) (lean4-test-peek "two :")))
    (should (equal name "two"))
    (should (string-prefix-p "/-- Two," text))
    (should (string-suffix-p "\n\n  rfl" text))
    ;; Generated from the attribute.
    (should (equal (car (lean4-test-peek "two'")) text)))
  (should (equal (car (lean4-test-peek "three :="))
                 "open Nat in\n/-- Three. -/\ndef three := 3")))

(ert-deftest lean4-test-peek-keys ()
  (should (eq (lookup-key lean4-mode-map (kbd "C-c C-p")) #'lean4-peek-definition))
  (should (eq (lookup-key lean4-info-buffer-map (kbd "C-c C-p")) #'lean4-peek-definition))
  (should (eq (keymap-parent lean4-info-buffer-map) magit-section-mode-map))
  ;; Every key of the popup must keep it open until its command has run.
  (map-keymap (lambda (_ command)
                (when (commandp command)
                  (let ((lean4-peek--state '(:popup nil)) (this-command command))
                    (should (lean4-peek--keep-p)))))
              lean4-peek-map)
  (let ((lean4-peek--state '(:popup nil)) (this-command 'next-line) (last-input-event ?j))
    (should-not (lean4-peek--keep-p))))

(ert-deftest lean4-test-peek-other-window ()
  "Definitions open beside the code, never over the goals."
  (let ((code (get-buffer-create "peek-code")) (def (get-buffer-create "peek-def"))
        (goals (get-buffer-create "peek-goals")) (split-height-threshold nil)
        (split-width-threshold nil))
    (unwind-protect
        (save-window-excursion
          (with-current-buffer code (setq buffer-file-name "/x/Code.lean"))
          (with-current-buffer def (setq buffer-file-name "/x/Def.lean"))
          (dolist (from (list code goals))
            (delete-other-windows)
            (switch-to-buffer code)
            (set-window-buffer (split-window-right) goals)
            (select-window (get-buffer-window from))
            (lean4-peek--in-other-window (lambda () (pop-to-buffer def t)))
            (should (eq (window-buffer) def))
            (should (get-buffer-window code))
            (should (get-buffer-window goals)))
          ;; Showing one leaves the cursor alone, and reuses its window.
          (select-window (get-buffer-window code))
          (let ((windows (length (window-list))))
            (cl-letf (((symbol-function 'lean4-peek--definitions)
                       (lambda () (list (xref-make "d" (xref-make-buffer-location def 1))))))
              (lean4-show-definition-other-window)
              (lean4-show-definition-other-window))
            (should (eq (window-buffer) code))
            (should (eq (current-buffer) code))
            (should (get-buffer-window def))
            (should (= windows (length (window-list))))))
      (dolist (b (list code def goals))
        (with-current-buffer b (setq buffer-file-name nil) (set-buffer-modified-p nil))
        (kill-buffer b)))))

(ert-deftest lean4-test-docstring-name ()
  (dolist (case '(("/-- See `Nat.s|ucc`. -/" . "Nat.succ")
                  ("/-- See `|Nat.succ`. -/" . "Nat.succ")
                  ("/-! See `f x|₁ y'` -/" . "x₁")
                  ("/-- `a` and `b|b` -/" . "bb")
                  ("/-- {name}``Foo.b|ar!`` -/" . "Foo.bar!")
                  ("/-- `.sy|mm` -/" . "symm")
                  ("/-- `|sᶜ` -/" . "s")
                  ("/-- `|αᵐᵒᵖ` -/" . "α")
                  ("/-- ```\nfoo\n\nba|r\n``` -/" . "bar")
                  ("/- `fo|o` -/" . "foo")
                  ("def x := 1 -- `fo|o`" . "foo")
                  ;; Not names, not code, not comments.
                  ("/-- `a` an|d `b` -/")
                  ("/-- `x |+ y` -/")
                  ("/-- `1|2` -/")
                  ("/-- stray ` tick\n\nfo|o ` -/")
                  ("/- fo|o -/")
                  ("def f|oo := 1")))
    (should (equal (cons (car case) (lean4-test-docstring-name (car case)))
                   (cons (car case) (cdr case))))))

(ert-deftest lean4-test-docstring-nearest ()
  (should (equal (lean4-docstring--nearest 5 '(10 20 30 40)) '(10 20 30)))
  (should (equal (lean4-docstring--nearest 35 '(10 20 30 40 50)) '(30 20 40))))

(ert-deftest lean4-test-docstring-context ()
  (with-temp-buffer
    (delay-mode-hooks (lean4-mode))
    (insert "/-\nCopyright\n-/\nmodule\n\npublic import A.B\nimport C\n\n"
            "namespace Old\nopen Gone\nend Old\nopen X Y\nopen scoped Z\n"
            "namespace Foo.Bar\nsection\nopen W in\n/-- Doc `a`. -/\ntheorem t : True := trivial\n")
    (should (equal (save-excursion (lean4-docstring--header))
                   "module\npublic import A.B\nimport C\n"))
    (search-backward "`a`")
    (let ((context (lean4-docstring--context (point))))
      (should (equal (plist-get context :namespace) "Foo.Bar"))
      (should (equal (lean4-sticky-cmd-name (plist-get context :command)) "t"))
      (should (equal (sort (copy-sequence (plist-get context :opens)) #'string<) '("W" "X" "Y")))
      (should (equal (plist-get context :replay)
                     (concat "namespace Old\nend Old\nnamespace Foo.Bar\nend Foo.Bar\n"
                             "open X Y\nopen scoped Z\nnamespace Foo.Bar\nsection\nopen W\n")))
      (should (equal (seq-take (lean4-docstring--candidates "a" context) 3)
                     '("Foo.Bar.a" "Foo.a" "a"))))))

;;;; Compilation

(defun lean4-test-parse-compile-line (line)
  "Parse LINE in a compilation buffer; return (FILE LINE COL TYPE) or nil.
COL is 1-based, as compile.el stores it; Lean reports 0-based columns."
  (with-temp-buffer
    (compilation-mode)
    (let ((inhibit-read-only t))
      (insert line "\n"))
    (compilation--ensure-parse (point-max))
    (goto-char (point-min))
    (when-let* ((msg (get-text-property (point) 'compilation-message))
                (loc (compilation--message->loc msg)))
      (list (caar (compilation--loc->file-struct loc))
            (compilation--loc->line loc)
            (compilation--loc->col loc)
            (compilation--message->type msg)))))

(ert-deftest lean4-test-compile-regexp-lean-format ()
  (require 'compile)
  (should (equal (lean4-test-parse-compile-line
                  "Demo/Basic.lean:12:4: error: unknown identifier 'x'")
                 '("Demo/Basic.lean" 12 5 2)))
  (should (equal (lean4-test-parse-compile-line
                  "Demo/Basic.lean:3:0: warning: declaration uses 'sorry'")
                 '("Demo/Basic.lean" 3 1 1))))

(ert-deftest lean4-test-compile-regexp-lake-format ()
  (require 'compile)
  (should (equal (lean4-test-parse-compile-line
                  "error: ././Demo/Basic.lean:7:2: unsolved goals")
                 '("Demo/Basic.lean" 7 3 2)))
  (should (equal (lean4-test-parse-compile-line
                  "warning: ./Demo.lean:1:10: unused variable `h`")
                 '("Demo.lean" 1 11 1))))

(ert-deftest lean4-test-compile-regexp-tolerates-ansi-colors ()
  (require 'compile)
  (should (equal (lean4-test-parse-compile-line
                  "\e[1;31merror:\e[m Demo/Basic.lean:7:2: unsolved goals")
                 '("Demo/Basic.lean" 7 3 2)))
  (should (equal (lean4-test-parse-compile-line
                  "\e[1;34minfo:\e[m Demo.lean:1:0: Nat.succ (n : Nat) : Nat")
                 '("Demo.lean" 1 1 0))))

(ert-deftest lean4-test-lake-build-runs-in-project-root ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "lean-toolchain" "Demo/A.lean")
    (let (ran-in ran-command)
      (cl-letf (((symbol-function 'compilation-start)
                 (lambda (command &rest _)
                   (setq ran-in default-directory ran-command command)
                   (get-buffer-create " *fake lake build*")))
                ((symbol-function 'save-some-buffers) #'ignore))
        (with-temp-buffer
          (setq buffer-file-name (expand-file-name "Demo/A.lean" dir))
          (lean4-lake-build)
          (setq buffer-file-name nil)))
      (kill-buffer " *fake lake build*")
      (should (file-equal-p ran-in dir))
      (should (equal ran-command lean4-lake-build-command)))))

(ert-deftest lean4-test-cache-get-only-stops-this-project ()
  (lean4-test-with-temp-dir dir
    (lean4-test-touch dir "a/lean-toolchain" "a/A.lean" "b/lean-toolchain" "b/B.lean")
    (let ((stopped nil)
          (lean4-mode-hook nil)
          (fake (get-buffer-create " *fake cache get*"))
          (bufs nil))
      (unwind-protect
          (progn
            (cl-letf (((symbol-function 'eglot-ensure) #'ignore))
              (setq bufs (list (find-file-noselect (expand-file-name "a/A.lean" dir))
                               (find-file-noselect (expand-file-name "b/B.lean" dir)))))
            (cl-letf (((symbol-function 'eglot-current-server)
                       (lambda () (intern (file-name-base buffer-file-name))))
                      ((symbol-function 'eglot-shutdown) (lambda (s) (push s stopped)))
                      ((symbol-function 'compilation-start) (lambda (&rest _) fake)))
              (with-current-buffer (car bufs)
                (lean4-lake-cache-get)))
            (should (equal stopped '(A)))
            (with-current-buffer fake
              (should (local-variable-p 'compilation-finish-functions))))
        (mapc #'kill-buffer bufs)
        (kill-buffer fake)))))

(ert-deftest lean4-server-has-widgets-init-option ()
  "`lean4-server-has-widgets' decides the hasWidgets init option."
  ;; A bare instance: initializing a real one would want a process.
  (let ((server (cl-letf (((symbol-function 'initialize-instance) #'ignore))
                  (make-instance 'lean4-eglot-lsp-server))))
    (let ((lean4-server-has-widgets t))
      (should (eq (plist-get (eglot-initialization-options server) :hasWidgets) t)))
    (let ((lean4-server-has-widgets nil))
      (should (eq (plist-get (eglot-initialization-options server) :hasWidgets)
                  :json-false)))))

(ert-deftest lean4-adopt-file-only-outside-projects ()
  "Files outside Lean projects are handed to the server; others are not."
  (let* ((eglot--servers-by-xrefed-file (make-hash-table :test 'equal))
         (outside (make-temp-file "lean4-core" nil ".lean"))
         (project (make-temp-file "lean4-proj" t))
         (inside (expand-file-name "A.lean" project)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "lean-toolchain" project) (insert "x"))
          (lean4-adopt-file outside 'server)
          (lean4-adopt-file inside 'server)
          (should (eq (gethash (expand-file-name outside) eglot--servers-by-xrefed-file) 'server))
          (should-not (gethash inside eglot--servers-by-xrefed-file)))
      (delete-file outside)
      (delete-directory project t))))

(ert-deftest lean4-standalone-file-p-decisions ()
  "Standalone servers are only for unadopted files outside projects."
  (let* ((eglot--servers-by-xrefed-file (make-hash-table :test 'equal))
         (lean4-standalone-server-command '("lean" "--server"))
         (outside (make-temp-file "lean4-scratch" nil ".lean"))
         (adopted (make-temp-file "lean4-core" nil ".lean"))
         (project (make-temp-file "lean4-proj" t))
         (inside (expand-file-name "A.lean" project)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "lean-toolchain" project) (insert "x"))
          (lean4-adopt-file adopted 'server)
          (should (lean4--standalone-file-p outside))
          (should-not (lean4--standalone-file-p adopted))
          (should-not (lean4--standalone-file-p inside))
          (should (equal (lean4--server-command t) '("lean" "--server")))
          (let ((lean4-server-arguments '("-M" "4096")))
            (should (equal (lean4--server-command t) '("lean" "--server" "-M" "4096"))))
          (let ((lean4-standalone-server-command nil))
            (should-not (lean4--standalone-file-p outside))))
      (delete-file outside)
      (delete-file adopted)
      (delete-directory project t))))

;;;; Semantic highlighting

(ert-deftest lean4-semantic-decode-relative-utf16 ()
  "Tokens are decoded relative to each other, in UTF-16 columns."
  (with-temp-buffer
    (insert "theorem t (𝓝 : Nat) (h : 𝓝 = 𝓝) :\n  exact h\n")
    (let ((eglot-move-to-linepos-function #'eglot-move-to-utf-16-linepos)
          (faces (vector 'kw 'var nil)))
      ;; `h' at line 0, UTF-16 column 22 (the 𝓝 before it counts 2);
      ;; `exact' at line 1 column 2; `h' 6 further; a type-2 token
      ;; (no face) is skipped.
      (let ((tokens (lean4-semantic-decode [0 22 1 1 0  1 2 5 0 0  0 6 1 1 0  0 1 1 2 0]
                                           faces)))
        (should (equal (mapcar (lambda (tok)
                                 (list (buffer-substring-no-properties (nth 0 tok) (nth 1 tok))
                                       (nth 2 tok)))
                               tokens)
                       '(("h" var) ("exact" kw) ("h" var))))))))

(ert-deftest lean4-semantic-apply-replaces-only-its-region ()
  (with-temp-buffer
    (insert "aaaa bbbb cccc")
    (lean4-semantic-apply 1 15 '((1 5 x) (11 15 z)))
    (lean4-semantic-apply 1 10 '((6 10 y)))
    (should (equal (sort (mapcar (lambda (ov) (overlay-get ov 'face))
                                 (seq-filter (lambda (ov) (overlay-get ov 'lean4-semantic))
                                             (overlays-in 1 15)))
                         #'string<)
                   '(y z)))))

(defmacro lean4-semantic-test--with-fake-server (&rest body)
  "Run BODY in a Lean-mode buffer whose server requests are captured.
`requests' holds the (METHOD SUCCESS-FN) of each request made."
  (declare (indent 0) (debug (body)))
  `(with-temp-buffer
     (insert "example : True := trivial\n")
     (let ((requests nil)
           (doc-version 1))
       (cl-letf (((symbol-function 'eglot-current-server) (lambda () 'fake))
                 ((symbol-function 'eglot--capabilities)
                  (lambda (_) '(:semanticTokensProvider (:legend (:tokenTypes ["keyword"]) :range t))))
                 ((symbol-function 'eglot--signal-textDocument/didChange) #'ignore)
                 ((symbol-function 'eglot--TextDocumentIdentifier) (lambda () '(:uri "file:///x")))
                 ((symbol-function 'lean4-semantic--doc-version) (lambda () doc-version))
                 ((symbol-function 'jsonrpc-async-request)
                  (lambda (_server method _params &rest args)
                    (push (list method (plist-get args :success-fn)) requests))))
         (lean4-semantic-mode 1)
         (unwind-protect (progn ,@body)
           (lean4-semantic-mode -1))))))

(ert-deftest lean4-semantic-one-request-in-flight ()
  (lean4-semantic-test--with-fake-server
    (lean4-semantic-fetch)
    (lean4-semantic-fetch)
    (should (= (length requests) 1))
    (should (eq (car (car requests)) :textDocument/semanticTokens/range))
    (should lean4-semantic--again)))

(ert-deftest lean4-semantic-drops-stale-replies ()
  (lean4-semantic-test--with-fake-server
    (lean4-semantic-fetch)
    (setq doc-version 2)                          ; edited meanwhile
    (funcall (nth 1 (car requests)) '(:data [0 0 7 0 0]))
    (should-not (seq-some (lambda (ov) (overlay-get ov 'lean4-semantic))
                          (overlays-in (point-min) (point-max))))
    (should-not lean4-semantic--in-flight)
    ;; A fresh reply is applied.
    (lean4-semantic-fetch)
    (funcall (nth 1 (car requests)) '(:data [0 0 7 0 0]))
    (should (seq-some (lambda (ov) (overlay-get ov 'lean4-semantic))
                      (overlays-in (point-min) (point-max))))))

;;;; Breadcrumbs and the sticky statement

(defconst lean4-sticky-test-source "\
import Mathlib

/-! # Module doc
theorem not_a_decl : True := trivial
-/

@[expose] public section

variable {α : Type*} [Group α]

namespace Foo.Bar

/-- A docstring. -/
@[simp]
theorem long_one {a b : α}
    (h : a = b)
[Finite α] :
    b = a := by
  subst h
  rfl

variable (n : ℕ) in
lemma uses_n : n = n := rfl

section Inner

variable {β : Type*}

instance (priority := low) : Inhabited (List β) := ⟨[]⟩

def byCases : ℕ → ℕ
  | 0 => 1
  | n + 1 => n

structure Pt where
  x : ℕ

end Inner

example (x : ℕ) (hx : x = x) : x = x := by
  rfl

end Foo.Bar

end
"
  "A Lean file exercising the declaration scanner.")

(defmacro lean4-sticky-test--with-source (&rest body)
  "Run BODY in a `lean4-mode' buffer holding `lean4-sticky-test-source'."
  (declare (indent 0) (debug (body)))
  `(with-temp-buffer
     (insert lean4-sticky-test-source)
     (delay-mode-hooks (lean4-mode))
     (goto-char (point-min))
     ,@body))

(defun lean4-sticky-test--at (string)
  "Return the position just after the first STRING."
  (save-excursion (goto-char (point-min)) (search-forward string)))

(ert-deftest lean4-sticky-index-declarations ()
  (lean4-sticky-test--with-source
    (let* ((decls (seq-filter (lambda (c) (eq (lean4-sticky-cmd-kind c) 'declaration))
                              (lean4-sticky--build-index)))
           (summary (mapcar (lambda (c)
                              (list (lean4-sticky-cmd-keyword c) (lean4-sticky-cmd-name c)
                                    (buffer-substring-no-properties
                                     (lean4-sticky-cmd-start c) (lean4-sticky-cmd-stmt-end c))))
                            decls)))
      ;; Nothing inside the module docstring; docstrings and attributes
      ;; are not part of the statement; an unindented `[Finite α]' line
      ;; continues the signature; pattern-matching arms and fields are
      ;; not part of the statement.
      (should (equal summary
                     '(("theorem" "long_one"
                        "theorem long_one {a b : α}\n    (h : a = b)\n[Finite α] :\n    b = a := by")
                       ("lemma" "uses_n" "lemma uses_n : n = n := rfl")
                       ("instance" nil
                        "instance (priority := low) : Inhabited (List β) := ⟨[]⟩")
                       ("def" "byCases" "def byCases : ℕ → ℕ")
                       ("structure" "Pt" "structure Pt where")
                       ("example" nil
                        "example (x : ℕ) (hx : x = x) : x = x := by")))))))

(ert-deftest lean4-sticky-breadcrumbs ()
  (lean4-sticky-test--with-source
    (cl-flet ((crumbs (s) (substring-no-properties
                           (lean4-sticky-breadcrumbs (lean4-sticky-test--at s)))))
      ;; The unnamed file-wide section is left out.
      (should (equal (crumbs "subst h") "Foo.Bar › theorem long_one"))
      (should (equal (crumbs "| n + 1") "Foo.Bar › Inner › def byCases"))
      (should (equal (crumbs "  x : ℕ") "Foo.Bar › Inner › structure Pt"))
      ;; On `end Inner', the section still encloses point.
      (should (equal (crumbs "end Inner") "Foo.Bar › Inner"))
      (should (equal (crumbs "x = x := by\n  rf") "Foo.Bar › example"))
      (should (equal (crumbs "import Mathlib") "")))))

(defun lean4-sticky-test--band ()
  "Return the pinned statement atop the selected window, or nil."
  (lean4-sticky-band-string (selected-window)))

(ert-deftest lean4-sticky-band-pins-the-statement ()
  (lean4-sticky-test--with-source
    (set-window-buffer (selected-window) (current-buffer))
    (lean4-sticky-mode 1)
    (unwind-protect
        (progn
          ;; Scrolled to the proof: the whole statement is pinned.
          (set-window-start (selected-window)
                            (save-excursion (goto-char (lean4-sticky-test--at "subst h"))
                                            (line-beginning-position)))
          (let ((band (lean4-sticky-test--band)))
            (should band)
            (should (string-prefix-p "theorem long_one {a b : α}\n    (h : a = b)\n[Finite α] :\n    b = a := by"
                                     band))
            (should (memq 'lean4-sticky-face
                          (ensure-list (get-text-property 0 'face band)))))
          ;; With the statement's first line on screen, nothing is pinned.
          (set-window-start (selected-window)
                            (save-excursion (goto-char (lean4-sticky-test--at "/-- A docstring"))
                                            (line-beginning-position)))
          (should-not (lean4-sticky-test--band))
          ;; Outside any declaration, nothing either.
          (set-window-start (selected-window)
                            (save-excursion (goto-char (lean4-sticky-test--at "section Inner"))
                                            (line-beginning-position)))
          (should-not (lean4-sticky-test--band)))
      (lean4-sticky-mode -1))
    ;; No child frames on a terminal (or in batch).
    (should-not lean4-sticky--bands)))

(ert-deftest lean4-sticky-keeps-point-out-from-under-the-band ()
  (lean4-sticky-test--with-source
    (set-window-buffer (selected-window) (current-buffer))
    (let ((w (selected-window))
          (proof (save-excursion (goto-char (lean4-sticky-test--at "subst h"))
                                 (line-beginning-position)))
          (theorem (save-excursion (goto-char (lean4-sticky-test--at "theorem long_one"))
                                   (line-beginning-position))))
      ;; The 4-line statement is pinned over the proof's first 4 rows.
      (should (= (lean4-sticky--uncovered w proof)
                 (save-excursion (goto-char proof) (forward-line 4) (point))))
      ;; Moving point up under the band scrolls back just enough: `rfl'
      ;; is the 5th row from the statement's 2nd line, below the band.
      (set-window-start w proof)
      (set-window-point w (lean4-sticky-test--at "  rfl"))
      (let ((this-command 'previous-line))
        (lean4-sticky--keep-point-visible w))
      (should (= (window-start w) (save-excursion (goto-char theorem) (forward-line 1) (point))))
      ;; Up to `subst h': back to the statement, where nothing is pinned.
      (set-window-point w (lean4-sticky-test--at "  subst"))
      (let ((this-command 'previous-line))
        (lean4-sticky--keep-point-visible w))
      (should (= (window-start w) theorem))
      ;; Scrolling leaves the window alone and moves point below the band.
      (set-window-start w proof)
      (set-window-point w (+ proof 2))
      (lean4-sticky--keep-point-visible w t)
      (should (= (window-start w) proof))
      (should (equal (buffer-substring (line-beginning-position) (line-end-position))
                     "lemma uses_n : n = n := rfl"))
      (should (= (current-column) 2)))))

;; The clock is faked: (NOTCHES INTERVAL LINES) of scrolling.
(ert-deftest lean4-sticky-fast-scrolling ()
  (with-temp-buffer
    (dotimes (_ 2000) (insert "x\n"))
    (let ((w (selected-window)) (now 1000.0) (line 0))
      (set-window-buffer w (current-buffer))
      (set-window-parameter w 'lean4-sticky-scroll nil)
      (cl-letf (((symbol-function 'float-time) (lambda (&rest _) now)))
        (cl-flet ((scroll (n interval lines)
                    (let (fast)
                      (dotimes (_ n fast)
                        (setq now (+ now interval) line (+ line lines))
                        (set-window-start w (save-excursion (goto-char (point-min))
                                                            (forward-line line) (point)))
                        (setq fast (lean4-sticky--scrolling-fast-p w)))))
                  (wait (secs)
                    (setq now (+ now secs))
                    (lean4-sticky--scrolling-fast-p w)))
          ;; Slow: 6 notches of 2 lines a second; `j' 15 times a second.
          (should-not (scroll 1 0 0))
          (should-not (scroll 20 0.16 2))
          (should-not (scroll 60 0.067 1))
          ;; One or two long jumps.
          (wait 1)
          (should-not (scroll 2 0.1 300))
          (wait 1)
          ;; Fast, then still.
          (should (scroll 20 0.02 2))
          (should (wait 0.05))
          (should-not (wait 0.4))
          ;; Fast, then slow without a pause.
          (should (scroll 20 0.02 2))
          (should-not (scroll 5 0.16 2))
          ;; Turned off.
          (let ((lean4-sticky-fast-scroll nil))
            (should-not (scroll 20 0.02 2))))))))

(ert-deftest lean4-sticky-band-keeps-faces-and-elides ()
  (with-temp-buffer
    (insert "theorem t\n")
    (dotimes (i 12) (insert (format "    (h%d : True)\n" i)))
    (insert "    : True := by\n  trivial\n  trivial\n")
    (delay-mode-hooks (lean4-mode))
    (put-text-property 1 8 'face 'font-lock-keyword-face)
    (set-window-buffer (selected-window) (current-buffer))
    (let ((lean4-sticky-max-lines 5))
      (lean4-sticky-mode 1)
      (unwind-protect
          (progn
            (set-window-start (selected-window)
                              (save-excursion (goto-char (point-max)) (forward-line -1) (point)))
            (let* ((band (lean4-sticky-test--band))
                   (lines (split-string (substring-no-properties band) "\n")))
              ;; First 3 lines, the elision marker, the conclusion.
              (should (equal (seq-take lines 5)
                             '("theorem t" "    (h0 : True)" "    (h1 : True)"
                               "    ⋯ 10 more lines" "    : True := by")))
              (should (memq 'font-lock-keyword-face
                            (ensure-list (get-text-property 0 'face band))))))
        (lean4-sticky-mode -1)))))

(defun lean4-fold-test--visible ()
  "Return the buffer's text as displayed: folds by their placeholders."
  (let ((pos (point-min)) (out ""))
    (while (< pos (point-max))
      (let ((next (next-single-char-property-change pos 'invisible)))
        (if (invisible-p pos)
            (setq out (concat out (substring-no-properties
                                   (or (seq-some (lambda (ov) (overlay-get ov 'before-string))
                                                 (overlays-at pos))
                                       ""))))
          (setq out (concat out (buffer-substring-no-properties pos next))))
        (setq pos next)))
    out))

(ert-deftest lean4-fold-all-shows-statements ()
  (lean4-sticky-test--with-source
    (add-to-invisibility-spec 'lean4-fold)
    (lean4-fold-hide-all)
    (let ((shown (lean4-fold-test--visible)))
      ;; The multi-line statement stays whole; its proof is folded.
      (should (string-match-p (regexp-quote "[Finite α] :\n    b = a := by … 2 lines\n") shown))
      ;; Bodies on the statement's line are left alone.
      (should (string-match-p (regexp-quote "lemma uses_n : n = n := rfl\n") shown))
      ;; So are the fields of a structure.
      (should (string-match-p (regexp-quote "structure Pt where\n  x : ℕ") shown)))
    ;; Folding changes no text.
    (should (equal (buffer-string) lean4-sticky-test-source))
    (lean4-fold-toggle-all)
    (should-not (lean4-fold--overlays))))

(ert-deftest lean4-fold-flags-sorry ()
  (with-temp-buffer
    (insert "theorem a : True := by\n  -- no sorry here\n  trivial\n\n"
            "theorem b : True := by\n  have : 1 = 1 := sorry\n  trivial\n")
    (delay-mode-hooks (lean4-mode))
    (lean4-fold-hide-all)
    (let ((holders (mapcar (lambda (ov) (overlay-get ov 'before-string))
                           (sort (lean4-fold--overlays)
                                 (lambda (x y) (< (overlay-start x) (overlay-start y)))))))
      (should (equal (mapcar #'substring-no-properties holders)
                     '(" … 2 lines" " … 2 lines · sorry")))
      (should (eq (get-text-property 1 'face (nth 1 holders)) 'lean4-fold-sorry-face)))))

(ert-deftest lean4-fold-toggle-at-point ()
  (lean4-sticky-test--with-source
    (goto-char (lean4-sticky-test--at "subst h"))
    (lean4-fold-toggle)
    (should (= (length (lean4-fold--overlays)) 1))
    ;; Point leaves the hidden text, for the end of the statement.
    (should (looking-back (regexp-quote "b = a := by") (line-beginning-position)))
    (should (invisible-p (lean4-sticky-test--at "subst h")))
    (lean4-fold-toggle)
    (should-not (lean4-fold--overlays))
    ;; A one-line declaration has nothing to fold.
    (goto-char (lean4-sticky-test--at "lemma uses_n"))
    (should-error (lean4-fold-toggle) :type 'user-error)
    ;; Isearch shows a fold while it is in it.
    (goto-char (lean4-sticky-test--at "subst h"))
    (lean4-fold-hide)
    (let ((ov (car (lean4-fold--overlays))))
      (funcall (overlay-get ov 'isearch-open-invisible-temporary) ov nil)
      (should-not (overlay-get ov 'invisible))
      (funcall (overlay-get ov 'isearch-open-invisible-temporary) ov t)
      (should (overlay-get ov 'invisible)))))

;;;; Moving between declarations

(defconst lean4-test-defun-source
  "import Mathlib

namespace Foo

/-- Doc of a. -/
@[simp] theorem a : True := by
  trivial

lemma b (n : Nat) :
    n = n := rfl

variable (x : Nat)

def c : Nat := 3

end Foo
")

(defun lean4-test-defun-line ()
  "Return the text of the line at point."
  (buffer-substring-no-properties (line-beginning-position) (line-end-position)))

(ert-deftest lean4-test-beginning-of-defun ()
  (lean4-test-with-buffer lean4-test-defun-source
    (let (lines)
      (dotimes (_ 3) (should (beginning-of-defun)) (push (lean4-test-defun-line) lines))
      (should (equal (nreverse lines)
                     '("def c : Nat := 3" "lemma b (n : Nat) :"
                       "@[simp] theorem a : True := by")))
      (should-not (beginning-of-defun))
      (should (bobp)))))

(ert-deftest lean4-test-beginning-of-defun-forward ()
  "A negative argument moves forward, and does not stick on a keyword line."
  (lean4-test-with-buffer (concat "|" lean4-test-defun-source)
    (let (lines)
      (dotimes (_ 3) (beginning-of-defun -1) (push (lean4-test-defun-line) lines))
      (should (equal (nreverse lines)
                     '("@[simp] theorem a : True := by" "lemma b (n : Nat) :"
                       "def c : Nat := 3"))))))

(ert-deftest lean4-test-end-of-defun ()
  "`end-of-defun' skips namespaces and variables, and stops after the proof."
  (lean4-test-with-buffer (concat "|" lean4-test-defun-source)
    (let (lines)
      (dotimes (_ 3) (end-of-defun) (forward-line -1) (push (lean4-test-defun-line) lines)
               (forward-line 1))
      (should (equal (nreverse lines) '("  trivial" "    n = n := rfl" "def c : Nat := 3"))))))

(ert-deftest lean4-test-mark-defun ()
  "`mark-defun' marks the whole declaration, docstring included."
  (lean4-test-with-buffer lean4-test-defun-source
    (goto-char (point-min))
    (search-forward "trivial")
    (mark-defun)
    (should (equal (string-trim (buffer-substring-no-properties (region-beginning) (region-end)))
                   "/-- Doc of a. -/\n@[simp] theorem a : True := by\n  trivial"))))

;;;; Marks on unfinished proofs

(ert-deftest lean4-test-unsolved-goals-line ()
  "The mark goes on the last line of the proof, not of Flymake's range."
  (cl-flet ((line (start end &optional character)
              (lean4-markers--unsolved-line
               (list :range (list :start (list :line start :character 0)
                                  :end (list :line start :character 9))
                     :fullRange (list :start (list :line start :character 0)
                                      :end (list :line end :character (or character 3)))))))
    (should (= 5 (line 2 5)))
    ;; Ending before the first character of a line leaves that line out.
    (should (= 4 (line 2 5 0)))
    (should (= 2 (line 2 2 0)))))

(ert-deftest lean4-test-unsolved-goals-marks ()
  "Marks are drawn at the ends of lines, and can be turned off."
  (with-temp-buffer
    (insert "theorem a := by\n  skip\n\ntheorem b := by\n  skip\n")
    (let ((lean4-show-unsolved-goals " !")
          (diagnostic (lambda (line)
                        (list :leanTags [1] :range
                              (list :start (list :line line :character 0)
                                    :end (list :line line :character 6))))))
      (cl-flet ((marks () (sort (mapcar #'overlay-start
                                        (seq-filter (lambda (ov) (overlay-get ov 'lean4-unsolved-goals))
                                                    (overlays-in (point-min) (point-max))))
                                #'<)))
        (lean4-markers-accumulate (vector (funcall diagnostic 1) (funcall diagnostic 4)) nil 1)
        (lean4-markers-update-unsolved-goals)
        (should (equal (marks) (list (save-excursion (goto-char 1) (line-end-position 2))
                                     (save-excursion (goto-char 1) (line-end-position 5)))))
        (setq lean4-show-unsolved-goals nil)
        (lean4-markers-update-unsolved-goals)
        (should-not (marks))))))

;;;; Suggestions

(ert-deftest lean4-test-suggestions-are-not-imports ()
  "Fixes for unknown names are not taken for suggestions."
  (cl-flet ((p (title &optional (kind "quickfix") (edit '(:documentChanges [])))
              (lean4-actions--suggestion-p (list :title title :kind kind :edit edit))))
    (should (p "Try this: simp only [foo]"))
    (should (p "Remove unused variable"))
    (should-not (p "Import Foo.bar from Foo"))
    (should-not (p "Change to Foo.bar"))
    (should-not (p "Import all unambiguous unknown identifiers" "quickfix" nil))
    (should-not (p "Generate a skeleton" "refactor"))))

(ert-deftest lean4-test-accept-suggestion-first-or-chosen ()
  "The first suggestion is applied; a prefix argument asks."
  (let ((actions (mapcar (lambda (title) (list :title title :kind "quickfix" :edit '(:changes nil)))
                         '("Try this: a" "Try this: b" "Try this: b")))
        done)
    (cl-letf (((symbol-function 'lean4-actions--suggestions) (lambda () actions))
              ((symbol-function 'eglot-current-server) #'ignore)
              ((symbol-function 'eglot-execute) (lambda (_server action) (setq done action)))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _) (nth 2 (all-completions "" table)))))
      (lean4-accept-suggestion)
      (should (eq done (nth 0 actions)))
      (lean4-accept-suggestion t)
      ;; Titles can be the same: the third, not the second.
      (should (eq done (nth 2 actions))))))

;;;; Comparing goals

(ert-deftest lean4-test-compare-lcs ()
  "Comparisons keep the order and what both have."
  (cl-flet ((ops (a b) (mapconcat (pcase-lambda (`(,op . ,x)) (format "%s%c" op x))
                                  (lean4-compare--lcs (vconcat a) (vconcat b)) "")))
    (should (equal (ops "abc" "abc") "=a=b=c"))
    (should (equal (ops "abc" "axc") "=a-b+x=c"))
    (should (equal (ops "" "ab") "+a+b"))
    (should (equal (ops "ab" "") "-a-b"))
    (should (equal (ops "aa" "a") "=a-a"))
    (should (equal (ops "xaby" "xbay") "=x-a=b+a=y"))))

(ert-deftest lean4-test-compare-goal ()
  "A changed hypothesis stands beside its new version, its words marked."
  (let ((ops (lean4-compare--goal "a b : ℕ\nh : a = b\nk : p ∧\n    q\n⊢ a = 1"
                                  "a b : ℕ\nh : a = c\nk : p ∧\n    q\nn : ℕ\n⊢ a = 1")))
    (should (equal (mapcar #'car ops) '(= - + = + =)))
    (should (equal (cdr (nth 1 ops)) "h : a = b"))
    (should (equal (cdr (nth 2 ops)) "h : a = c"))
    (should (equal (cdr (nth 3 ops)) "k : p ∧\n    q"))
    (should (eq (get-text-property 8 'lean4-compare (cdr (nth 2 ops)))
                'lean4-compare-added-word))
    (should-not (get-text-property 0 'lean4-compare (cdr (nth 2 ops))))))

(ert-deftest lean4-test-compare-matches-goals ()
  "Goals are paired by equality, then by case, then in order."
  (should (equal (lean4-compare--match-goals '("case a\n⊢ p" "case b\n⊢ q") '("case b\n⊢ r"))
                 '(("case b\n⊢ q" . "case b\n⊢ r") ("case a\n⊢ p"))))
  (should (equal (lean4-compare--match-goals '("⊢ p") '("⊢ q" "⊢ p"))
                 '((nil . "⊢ q") ("⊢ p" . "⊢ p"))))
  (should (equal (lean4-compare--match-goals nil '("⊢ q")) '((nil . "⊢ q")))))

;;;; Projects

(ert-deftest lean4-test-project-commands ()
  "New projects start with the right version of Lean, safely quoted."
  (should (string-prefix-p "lake \\+leanprover/lean4\\:stable init my\\ project && lake update && lake build && "
                           (lean4-project--create-command "my project" nil)))
  (should (string-match-p " init p math && lake update && lake exe cache get && lake build && "
                          (lean4-project--create-command "p" t))))

(ert-deftest lean4-test-project-installed-toolchains ()
  "Elan's list is read without its notes."
  (cl-letf (((symbol-function 'executable-find) #'identity)
            ((symbol-function 'process-lines-ignore-status)
             (lambda (&rest _) '("leanprover/lean4:v4.38.0 (default)" "local" "no installed toolchains"
                                 "leanprover/lean4:v4.37.0 (resolved from default)"))))
    (should (equal (lean4-project--installed-toolchains)
                   '("leanprover/lean4:v4.38.0" "local" "leanprover/lean4:v4.37.0")))))

(ert-deftest lean4-test-new-keys ()
  "The commands that change code or show proof states have keys."
  (pcase-dolist (`(,key . ,command)
                 '(("C-c C-t" . lean4-accept-suggestion) ("C-c C-x" . lean4-code-actions)
                   ("C-c C-u" . lean4-import-unknown) ("C-c C-e" . lean4-rename)
                   ("C-c C-q" . lean4-format-buffer) ("C-c C-v" . lean4-compare-goals)
                   ("C-c C-y" . lean4-show-imports)))
    (should (eq (lookup-key lean4-mode-map (kbd key)) command)))
  (should (eq (lookup-key lean4-infoview-keys-mode-map "s") 'lean4-infoview-select))
  (should (eq (lookup-key lean4-infoview-keys-mode-map (kbd "RET")) 'lean4-infoview-activate)))

(provide 'lean4-mode-test)
;;; lean4-mode-test.el ends here
