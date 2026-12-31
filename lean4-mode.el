;;; lean4-mode.el --- A major mode for the Lean language -*- lexical-binding: t -*-

;; Copyright (c) 2013, 2014 Microsoft Corporation. All rights reserved.
;; Copyright (c) 2014, 2015 Soonho Kong. All rights reserved.

;; Author: Leonardo de Moura <leonardo@microsoft.com>
;;         Soonho Kong       <soonhok@cs.cmu.edu>
;;         Gabriel Ebner     <gebner@gebner.org>
;;         Sebastian Ullrich <sebasti@nullri.ch>
;; Maintainer: Sebastian Ullrich <sebasti@nullri.ch>
;; Created: Jan 09, 2014
;; Keywords: languages
;; Version: 1.6.0
;; Package-Requires: ((emacs "29.1") (eglot "1.17") (magit-section "2.90.1"))
;; URL: https://github.com/leanprover/lean4-mode
;; SPDX-License-Identifier: Apache-2.0

;;; License:

;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at:
;;
;;     http://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.

;;; Commentary:

;; Provides a major mode for the Lean programming language.

;; Provides highlighting, diagnostics, goal visualization,
;; and many other useful features for Lean users.

;; See the README.md for more advanced features and the
;; associated keybindings.

;;; Code:

(require 'cl-lib)
(require 'compile)
(require 'eglot)
(require 'lean4-eri)
(require 'lean4-util)
(require 'lean4-settings)
(require 'lean4-syntax)
(require 'lean4-info)
(require 'lean4-fringe)
(require 'lean4-markers)
(require 'lean4-abbrev)
(require 'lean4-imports)
(require 'lean4-semantic)
(require 'lean4-sticky)
(require 'lean4-fold)
(require 'lean4-docstring)
(require 'lean4-hover)
(require 'lean4-peek)
(require 'lean4-actions)
(require 'lean4-compare)
(require 'lean4-hierarchy)
(require 'lean4-project)

;; Silence byte-compiler
(defvar markdown-code-lang-modes)
(defvar flymake-no-changes-timeout)
;; Declare without a value: giving one here would set the *global*
;; default if flymake is not loaded yet, disabling it for other modes.
(defvar flymake-start-on-flymake-mode)
(defvar flymake-start-on-save-buffer)

(declare-function lean-mode "ext:lean-mode")
(declare-function flymake-proc-init-create-temp-buffer-copy "flymake-proc")
(declare-function flymake-goto-next-error "flymake")
(declare-function quail-show-key "quail")
(declare-function tabulated-list-get-id "tabulated-list")
(declare-function flymake--diagnostics-buffer-name "flymake")
(declare-function ansi-color-compilation-filter "ansi-color")
(declare-function lean4-infoview-forward-diagnostics "lean4-infoview")
(autoload 'lean4-infoview-open "lean4-infoview" "Show the Lean infoview." t)
(autoload 'lean4-infoview-toggle "lean4-infoview" "Open or close the Lean infoview." t)
(autoload 'lean4-infoview-install "lean4-infoview" "Download the Lean infoview package." t)
(autoload 'lean4-infoview-stop "lean4-infoview" "Close the Lean infoview." t)

(defun lean4-refresh-file-dependencies ()
  "Refresh the file dependencies.

This function restarts the server subprocess for the current
file, recompiling, and reloading all imports."
  (interactive)
  (when eglot--managed-mode
    (lean4-docstring--close-scratch (eglot-current-server))
    (eglot--signal-textDocument/didClose)
    (eglot--signal-textDocument/didOpen)))

(defconst lean4--indent-after-regexp
  (concat "\\(?:\\_<\\(?:by\\|do\\|where\\|then\\|else\\|calc\\|from\\)"
          "\\|:=\\|=>\\|↦\\|<|\\)\\'")
  "Matches the end of a line after which the next line is indented.")

(defconst lean4--declaration-regexp
  (concat "\\`\\(?:@\\[[^]]*\\][ \t]*\\)?"
          "\\(?:\\(?:private\\|protected\\|noncomputable\\|partial\\|unsafe"
          "\\|nonrec\\|scoped\\|local\\)[ \t]+\\)*"
          "\\(?:theorem\\|lemma\\|def\\|instance\\|example\\|abbrev\\|structure"
          "\\|class\\|inductive\\|opaque\\|axiom\\)\\_>")
  "Matches the start of a declaration.")

(defun lean4--line-code (pos)
  "Return the code on the line at POS: no indentation or trailing comment."
  (save-excursion
    (goto-char pos)
    (let* ((bol (line-beginning-position))
           (eol (line-end-position))
           (end eol))
      ;; Drop a trailing line comment ("-- ..."), if it is not in a string.
      (goto-char bol)
      (while (and (re-search-forward "--" eol t)
                  (not (eq end (match-beginning 0)))
                  ;; `syntax-ppss' may move point; keep the search going.
                  (if (save-excursion (nth 3 (syntax-ppss (match-beginning 0))))
                      t
                    (setq end (match-beginning 0))
                    nil)))
      (string-trim (buffer-substring-no-properties bol end)))))

(defun lean4--previous-nonblank-line ()
  "Return the start of the closest non-blank line above point, or nil."
  (save-excursion
    (beginning-of-line)
    (when (re-search-backward "[^[:space:]\n]" nil t)
      (line-beginning-position))))

(defun lean4--previous-nonblank-indentation ()
  "Return the indentation of the closest non-blank line above point.
Return nil if there is no such line."
  (when-let* ((pos (lean4--previous-nonblank-line)))
    (save-excursion (goto-char pos) (current-indentation))))

(defun lean4-new-line-indentation ()
  "Return the indentation for a new line at point, from the line above.
- After a line ending in `by', `do', `where', `then', `else', `calc',
  `from', `:=', `=>', `↦' or `<|': one step (`lean4-indent-offset')
  deeper than that line's content.
- Inside a focusing bullet (`·'): the bullet's content column.
- Continuing a declaration's signature: two steps deeper, as in Mathlib.
- Otherwise: the same as the line above."
  (let ((prev (lean4--previous-nonblank-line)))
    (if (not prev)
        0
      (let* ((indent (save-excursion (goto-char prev) (current-indentation)))
             (code (lean4--line-code prev))
             (content (if (string-match "\\`[·•.][ \t]+" code)
                          (+ indent (match-end 0))
                        indent)))
        (cond
         ((string-match-p lean4--indent-after-regexp code)
          (+ content lean4-indent-offset))
         ((and (string-match-p lean4--declaration-regexp code)
               (not (string-search ":=" code)))
          (+ indent (* 2 lean4-indent-offset)))
         (t content))))))

(defun lean4-newline-and-indent ()
  "Insert a newline and indent the new line according to the context.
See `lean4-new-line-indentation'."
  (interactive "*")
  (delete-horizontal-space t)
  ;; Interactively, so that `post-self-insert-hook' (abbreviations) runs.
  (newline nil t)
  (indent-line-to (lean4-new-line-indentation)))

(defun lean4-delete-backward-indentation (n)
  "Delete N characters backward, or one indentation step in leading space.
In the whitespace before a line's code, delete back to the previous
multiple of `lean4-indent-offset', so leaving a bullet or a `by' block
takes one keypress."
  (interactive "p")
  (let ((col (current-column)))
    (if (and (= n 1) (> col 0) (not (use-region-p))
             (save-excursion (skip-chars-backward " ") (bolp)))
        (let ((target (* lean4-indent-offset (/ (1- col) lean4-indent-offset))))
          (delete-region (- (point) (- col target)) (point)))
      (call-interactively #'backward-delete-char-untabify))))

(defun lean4-indent-line ()
  "Lean 4 indent line function.
On a blank line with point in column 0, indent as the context
suggests (see `lean4-new-line-indentation' and
`lean4-indent-blank-line-like-previous').  Otherwise, if point is at
the end of the current indentation, use `lean4-eri-indent'; or if
point is before that position, move it there; or do nothing, to
allow tab completion (if configured)."
  (let ((cur-column (current-column))
        (cur-indent (current-indentation))
        prev-indent)
    (cond ((and lean4-indent-blank-line-like-previous
                (= cur-column 0)
                (save-excursion (beginning-of-line) (looking-at-p "[[:space:]]*$"))
                (setq prev-indent (lean4-new-line-indentation))
                ;; A new line (RET, evil's o/O) always gets the context's
                ;; indentation, even 0.  Only an explicit TAB on a line
                ;; already there cycles, to allow indenting by hand.
                (not (and (= prev-indent 0)
                          (eq this-command 'indent-for-tab-command))))
           (indent-line-to prev-indent))
          ((= cur-column cur-indent)
           (lean4-eri-indent))
          ((< cur-column cur-indent)
           (move-to-column cur-indent)))))

(defun lean4-insert-hints ()
  "Insert the inlay hints on the current line into the text.
Lean shows implicit arguments it adds automatically as hints, such as
the ` {α}' in `def id (x : α)'; this writes them out, as double-clicking
a hint does in VS Code."
  (interactive)
  (let ((server (or (eglot-current-server) (user-error "No Lean server"))))
    (eglot--signal-textDocument/didChange)
    (let* ((hints (jsonrpc-request
                   server :textDocument/inlayHint
                   (list :textDocument (eglot--TextDocumentIdentifier)
                         :range (list :start (eglot--pos-to-lsp-position (line-beginning-position))
                                      :end (eglot--pos-to-lsp-position (line-end-position))))))
           (edits (sort (mapcan (lambda (hint)
                                  (mapcar (lambda (edit)
                                            (let ((region (eglot-range-region (plist-get edit :range))))
                                              (list (car region) (cdr region) (plist-get edit :newText))))
                                          (plist-get hint :textEdits)))
                                (append hints nil))
                        ;; Last first, so earlier positions stay valid.
                        (lambda (a b) (> (car a) (car b))))))
      (unless edits
        (user-error "No hints to insert on this line"))
      (save-excursion
        (dolist (edit edits)
          (goto-char (nth 0 edit))
          (delete-region (nth 0 edit) (nth 1 edit))
          (insert (nth 2 edit))))
      (message "Inserted %d hint%s" (length edits) (if (cdr edits) "s" "")))))

(declare-function eglot-show-call-hierarchy "eglot" (direction))

(defun lean4--declaration-name-position ()
  "Return where the name of the declaration at point is, or nil.
Only when point is not already on an identifier other than a keyword."
  (let ((sym (thing-at-point 'symbol t)))
    (when (or (null sym) (member sym lean4-sticky-declaration-keywords))
      (when-let* ((decl (plist-get (lean4-sticky-context (point)) :declaration))
                  ((lean4-sticky-cmd-name decl)))
        (save-excursion
          (goto-char (lean4-sticky-cmd-start decl))
          (when (search-forward (lean4-sticky-cmd-name decl) (lean4-sticky-cmd-end decl) t)
            (match-beginning 0)))))))

(defun lean4-show-callers ()
  "Show the callers of the identifier at point, as a tree.
Off an identifier, show those of the declaration at point.  Expand an
entry to see its own callers; RET goes to it.  With a prefix argument,
choose between callers and callees."
  (interactive)
  (unless (fboundp 'eglot-show-call-hierarchy)
    (user-error "Call hierarchies need Eglot 1.18 or newer"))
  (save-excursion
    (goto-char (or (lean4--declaration-name-position) (point)))
    (if current-prefix-arg
        (call-interactively #'eglot-show-call-hierarchy)
      (eglot-show-call-hierarchy 'incoming))))

(defun lean4-describe-input ()
  "Show how to type the symbol at point."
  (interactive)
  (if (eq lean4-input-method 'quail)
      (quail-show-key)
    (lean4-describe-char)))

(defun lean4-indent-region (start end)
  "Indent the region from START to END.
Lean has no canonical indentation that could be recomputed line by
line, and `lean4-indent-line' cycles between candidate positions, so
re-indenting a region (evil's `=' operator, `indent-region') would
shuffle lines.  Instead, only clear whitespace from blank lines."
  (save-excursion
    (let ((end (copy-marker end)))
      (goto-char start)
      (while (and (< (point) end) (not (eobp)))
        (when (looking-at "[ \t]+$")
          (delete-region (match-beginning 0) (match-end 0)))
        (forward-line 1))
      (set-marker end nil))))

(define-abbrev-table 'lean4-abbrev-table
  '())

(defvar lean4-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-i") #'lean4-toggle-info)
    (define-key map (kbd "C-c C-k") #'lean4-describe-input)
    (define-key map (kbd "C-c C-d") #'lean4-refresh-file-dependencies)
    (define-key map (kbd "C-c C-r") #'lean4-restart-server)
    (define-key map (kbd "C-c C-b") #'lean4-lake-build)
    (define-key map (kbd "C-c C-l") #'flymake-show-buffer-diagnostics)
    (define-key map (kbd "C-c C-f") #'lean4-fold-toggle)
    (define-key map (kbd "C-c C-s") #'lean4-fold-toggle-all)
    (define-key map (kbd "C-c C-w") #'lean4-show-callers)
    (define-key map (kbd "C-c C-a") #'lean4-insert-hints)
    (define-key map (kbd "C-c C-t") #'lean4-accept-suggestion)
    (define-key map (kbd "C-c C-x") #'lean4-code-actions)
    (define-key map (kbd "C-c C-u") #'lean4-import-unknown)
    (define-key map (kbd "C-c C-e") #'lean4-rename)
    (define-key map (kbd "C-c C-q") #'lean4-format-buffer)
    (define-key map (kbd "C-c C-v") #'lean4-compare-goals)
    (define-key map (kbd "C-c C-y") #'lean4-show-imports)
    (lean4-peek-define-keys map)
    (define-key map (kbd "RET") #'lean4-newline-and-indent)
    (define-key map (kbd "DEL") #'lean4-delete-backward-indentation)
    map)
  "Keymap used in Lean mode.")

(easy-menu-define lean4-mode-menu lean4-mode-map
  "Menu for the Lean major mode."
  `("Lean 4"
    ["Toggle info display"  lean4-toggle-info                  t]
    ["List of errors"       flymake-show-buffer-diagnostics flymake-mode]
    ["Restart lean process" lean4-restart-server               t]
    ["Refresh file dependencies" lean4-refresh-file-dependencies t]
    ["Build project (lake build)" lean4-lake-build            t]
    ["Fetch Mathlib cache"  lean4-lake-cache-get               t]
    ("Project"
     ["Fetch Mathlib cache for this file" lean4-project-cache-get-file t]
     ["Update a dependency..." lean4-project-update-dependency t]
     ["Choose Lean version..." lean4-project-select-version    t]
     ["Remove what was built" lean4-project-clean              t]
     "---"
     ["Create a project..." lean4-project-create               t]
     ["Download a project..." lean4-project-clone              t])
    ["Customize lean4-mode" (customize-group 'lean4)           t]
    ["Show keystroke for symbol" lean4-describe-input      t]
    "---"
    ["Fold/unfold declaration" lean4-fold-toggle               t]
    ["Statements only (fold all)" lean4-fold-toggle-all       t]
    ["Who calls this" lean4-show-callers                       t]
    ["Insert inlay hints on line" lean4-insert-hints           t]
    ["Show imports" lean4-show-imports                         t]
    ["Compare goals with those here" lean4-compare-goals       t]
    "---"
    ["Accept \"Try this\"" lean4-accept-suggestion             t]
    ["Lean's fixes at point..." lean4-code-actions             t]
    ["Import unknown names" lean4-import-unknown               t]
    ["Rename..." lean4-rename                                  t]
    ["Format file" lean4-format-buffer                         t]
    "---"
    ["Peek definition" lean4-peek-definition                   t]
    ["Show definition in other window" lean4-show-definition-other-window t]
    ["Go to definition in other window" lean4-find-definition-other-window t]))

(defvar lean4-idle-hook nil
  "Functions to run after Emacs has idled.
The idle delay is `lean4-idle-delay' seconds.  The functions are
run only once for each time Emacs becomes idle.")

(defvar lean4--idle-timer nil)
(defvar lean4--idle-buffer nil)
(defvar lean4--idle-tick nil)
(defvar lean4--idle-point nil
  "Point when the info buffer was last refreshed from the idle timer.")

(defun lean4--idle-invalidate ()
  "Cause lean4--idle-function to run the next time it can."
  (setq lean4--idle-buffer nil))

(defun lean4--idle-function ()
  "Run `lean4-idle-hook' (unless it's already been run)."
  (when (eq major-mode 'lean4-mode)
    (let ((old-buffer lean4--idle-buffer)
          (old-tick lean4--idle-tick)
          (old-point lean4--idle-point))
      (setq lean4--idle-buffer (current-buffer))
      (setq lean4--idle-tick (buffer-modified-tick))
      (setq lean4--idle-point (point))
      ;; Refresh the info buffer when the user has switched buffer, or
      ;; moved point in an unmodified buffer.  If the buffer was modified,
      ;; do nothing: the server's next diagnostics refresh it.  If nothing
      ;; changed, there is nothing new to ask the server about.
      (when (or (not (eq lean4--idle-buffer old-buffer))
                (and (eq lean4--idle-tick old-tick)
                     (not (eq lean4--idle-point old-point))))
        (lean4-info-buffer-refresh)
        (lean4-compare-refresh)
        ;; Run the lean4-idle-hook
        (run-hooks 'lean4-idle-hook)))))

(defun lean4--start-idle-timer ()
  "Start the global idle timer that refreshes the info buffer."
  (unless lean4--idle-timer
    (setq lean4--idle-timer
          (run-with-idle-timer lean4-idle-delay t #'lean4--idle-function))))

(defun lean4--cancel-idle-timer ()
  "Cancel the global idle timer."
  (when lean4--idle-timer
    (cancel-timer lean4--idle-timer)
    (setq lean4--idle-timer nil)))

(defun lean4--maybe-cancel-idle-timer ()
  "Cancel `lean4--idle-timer' when no `lean4-mode' buffers remain."
  (unless (seq-some (lambda (buf)
                      (with-current-buffer buf
                        (eq major-mode 'lean4-mode)))
                    (buffer-list))
    (lean4--cancel-idle-timer)))

(cl-defmethod project-root ((project (head lake)))
  "Return the root of PROJECT, a pair (lake . DIR) whose root is DIR.
This will allow us to use Emacs when a repo contains multiple lean packages."
  (cdr project))

(defcustom lean4-workspace-exclusions nil
  "A set of directories in which not to start a Lean 4 language server."
  :group 'lean4
  :type '(repeat directory))

(defcustom lean4-workspace-roots nil
  "A set of directories in which to start a Lean 4 language server."
  :group 'lean4
  :type '(repeat directory))

(defvar lean4--workspace-message-enabled nil)

(defun lean4--find-root (file-name)
  "Return the Lean 4 workspace root directory for FILE-NAME.
Return the symbol `excluded' if FILE-NAME lies in one of
`lean4-workspace-exclusions', and nil if it belongs to no workspace.
See `lean4-project-find' for the search rules."
  (let* ((normalize (lambda (dir) (abbreviate-file-name (file-truename dir))))
         (roots (mapcar normalize lean4-workspace-roots))
         (excls (mapcar normalize lean4-workspace-exclusions))
         (contains (lambda (file-name list)
                     (seq-some (lambda (f)
                                 (file-equal-p file-name f))
                               list)))
         root
         excluded)
    ;; Search for configured roots and exclusions.
    (let ((dir (locate-dominating-file
                file-name
                (lambda (file-name)
                  (when (file-directory-p file-name)
                    (or (funcall contains file-name roots)
                        (setq excluded
                              (funcall contains file-name excls))))))))
      (if dir
          (unless excluded
            (setq root dir))
        ;; Configured directory not found. Now search for a toolchain file.
        (while-let ((dir (locate-dominating-file file-name "lean-toolchain")))
          ;; We found a toolchain file, but maybe it belongs to a package.
          ;; Continue looking until there are no more toolchain files.
          (setq root dir)
          (setq file-name (file-name-directory (directory-file-name dir))))))
    (cond (excluded 'excluded)
          (root root))))

(defun lean4-project-find (file-name)
  "Find the workspace root directory for a Lean 4 file.
Files under the same root directory use the same instance of
the Lean 4 language server.

Look up the directory hierarchy starting from FILE-NAME for the
first member of `lean4-workspace-roots' or
`lean4-workspace-exclusions'.  If no such directory is found,
search again and use the *last* directory containing a file
\"lean-toolchain\".  If the second search fails, or if the search
encounters a member of `lean4-workspace-exclusions', do not start
a language server instance."
  (when (or (bound-and-true-p eglot-lsp-context)
            lean4--workspace-message-enabled)
    (let ((root (lean4--find-root file-name)))
      (cond
       ((stringp root) (cons 'lake root))
       ((and lean4--workspace-message-enabled (not (eq root 'excluded)))
        (message
         "File does not belong to a workspace and no lakefile found. \
Customize the variables `lean4-workspace-roots' and \
`lean4-workspace-exclusions' to define workspaces.")
        nil)))))

(defun lean4-project-root (&optional file-name)
  "Return the Lean workspace root for FILE-NAME, or signal a `user-error'.
FILE-NAME defaults to the current buffer's file or `default-directory'."
  (let* ((file-name (or file-name buffer-file-name default-directory))
         (root (lean4--find-root file-name)))
    (if (stringp root)
        (expand-file-name root)
      (user-error "Not inside a Lean project (no lean-toolchain found)"))))

(add-hook 'project-find-functions #'lean4-project-find)

;;;###autoload
(define-derived-mode lean4-mode prog-mode "Lean 4"
  "Major mode for Lean.
\\{lean4-mode-map}
Invokes `lean4-mode-hook'."
  :syntax-table lean4-syntax-table
  :abbrev-table lean4-abbrev-table
  :group 'lean4
  (lean4--start-idle-timer)
  (add-hook 'kill-buffer-hook #'lean4--maybe-cancel-idle-timer nil 'local)
  (set (make-local-variable 'comment-start) "--")
  (set (make-local-variable 'comment-start-skip) "[-/]-[ \t]*")
  (set (make-local-variable 'comment-end) "")
  (set (make-local-variable 'comment-end-skip) "[ \t]*\\(-/\\|\\s>\\)")
  (set (make-local-variable 'comment-padding) 1)
  (set (make-local-variable 'comment-use-syntax) t)
  (set (make-local-variable 'font-lock-defaults) lean4-font-lock-defaults)
  (set (make-local-variable 'indent-tabs-mode) nil)
  (pcase lean4-input-method
    ('abbrev (lean4-abbrev-mode 1)
             (lean4-abbrev-global-mode 1))
    ('quail (require 'lean4-input)
            (set-input-method "Lean")))
  (setq-local eglot-send-changes-idle-time lean4-send-changes-delay)
  ;; Files outside any project reached by going to a definition (the
  ;; Lean core library in the toolchain, say) are managed by the server
  ;; of the buffer we came from; see `lean4-adopt-file'.
  (setq-local eglot-extend-to-xref t)
  (setq-local indent-line-function 'lean4-indent-line)
  (setq-local beginning-of-defun-function #'lean4-beginning-of-defun)
  (setq-local end-of-defun-function #'lean4-end-of-defun)
  (setq-local indent-region-function #'lean4-indent-region)
  (when lean4-import-completion
    (add-hook 'completion-at-point-functions #'lean4-imports-completion-at-point -60 t)
    (when buffer-file-name (lean4-imports-warm (current-buffer))))
  ;; Inhibit flymake from starting automatically. Since diagnostics
  ;; are updated only by the language server, we call `flymake-start'
  ;; on their receipt.
  (setq-local flymake-no-changes-timeout nil)
  (setq-local flymake-start-on-flymake-mode nil)
  (setq-local flymake-start-on-save-buffer nil)
  ;; Let the `next-error' and `previous-error' commands navigate
  ;; diagnostics.
  (setq-local next-error-function 'flymake-goto-next-error)
  (when lean4-sticky (lean4-sticky-mode 1))
  (when lean4-hover-popup (lean4-hover-mode 1))
  ;; Before Eglot's, which knows nothing about names in comments.
  (add-hook 'xref-backend-functions #'lean4-docstring-xref-backend -90 t)
  (add-to-invisibility-spec 'lean4-fold)
  ;; Marks and bars drawn before the mode ran again (`revert-buffer',
  ;; `normal-mode') would otherwise stay: their bookkeeping is reset.
  (lean4-fringe-clear)
  (lean4-markers-clear)
  (setq-local mode-line-process '(:eval (lean4-fringe-mode-line)))

  (if (fboundp 'electric-indent-local-mode)
      (electric-indent-local-mode -1))
  ;; (abbrev-mode 1)
  (when buffer-file-truename
    (cond ((stringp (lean4--find-root buffer-file-truename))
           (eglot-ensure)
           (add-hook 'before-save-hook #'lean4-whitespace-cleanup nil 'local))
          ;; A file outside any project, e.g. a scratch file: a server
          ;; for its directory, with the default toolchain.
          ((lean4--standalone-file-p buffer-file-truename)
           (eglot-ensure))
          ((not (lean4--find-root buffer-file-truename))
           (unless (gethash (expand-file-name buffer-file-truename)
                            eglot--servers-by-xrefed-file)
             (message "Not in a Lean project (no lean-toolchain above it), \
and `lean4-standalone-server-command' is nil: no Lean server"))))))

(defun lean4-adopt-file (file server)
  "Let SERVER manage FILE when it is outside any Lean project.
This is for definitions in files such as the toolchain's own
sources, which have no `lean-toolchain' above them: when visited,
they are elaborated by SERVER, so goals, hovers and the infoview
work there too.  Eglot does the same for `xref-find-definitions'
when `eglot-extend-to-xref' is non-nil (it is in Lean buffers);
this covers jumps made by other means."
  (when (and file server (not (stringp (lean4--find-root file))))
    (puthash (expand-file-name file) server eglot--servers-by-xrefed-file)))

(defun lean4--version ()
  "Return Lean version as a list `(MAJOR MINOR PATCH)'."
  (with-temp-buffer
    (call-process "lean" nil '(t nil) nil "-v")
    (goto-char (point-min))
    (re-search-forward (rx bol "Lean (version " (group (+ digit) (+ "." (+ digit)))))
    (version-to-list (match-string 1))))

(defun lean4-show-version ()
  "Print Lean 4 version."
  (interactive)
  (message "Lean %s" (mapconcat #'number-to-string (lean4--version) ".")))

;;;###autoload
(defun lean4-select-mode ()
  "Automatically select mode (Lean 3 vs Lean 4)."
  (if (and lean4-autodetect-lean3
           (eq 3 (car (lean4--version))))
      (lean-mode)
    (lean4-mode)))

;; Automatically use lean4-mode for .lean files.
;;;###autoload
(add-to-list 'auto-mode-alist '("\\.lean\\'" . lean4-select-mode))

;;;###autoload
(with-eval-after-load 'markdown-mode
  (add-to-list 'markdown-code-lang-modes '("lean" . lean4-select-mode)))

;; Use utf-8 encoding
;;;###autoload
(modify-coding-system-alist 'file "\\.lean\\'" 'utf-8)

;; Lean diagnostics are often multi-line, but the Flymake diagnostics
;; buffer (`flymake-show-buffer-diagnostics') is a `tabulated-list-mode'
;; buffer that only shows the first line of a message.  For Lean
;; diagnostics we flatten newlines to spaces there, and keep the full
;; message in the diagnostic's DATA under `lean4-full-message' for eldoc
;; (see `lean4--flymake-diagnostics-eldoc').
;;
;; Eglot 1.17+ passes the text as a list (ORIGIN CODE MESSAGE).  Flymake
;; 1.4+ understands that form and shows ORIGIN and CODE separately, so
;; we keep it and only flatten MESSAGE.  Older Flymake needs a string.

(defconst lean4--flymake-structured-text-p
  ;; `funcall' keeps the compiler from answering this for good: it may
  ;; see another Flymake than the one Emacs runs, as with straight.el.
  (and (fboundp 'cl-struct-slot-info)
       (assq 'message (ignore-errors
                        (funcall (symbol-function 'cl-struct-slot-info) 'flymake--diag)))
       t)
  "Non-nil if Flymake accepts diagnostic text as (ORIGIN CODE MESSAGE).")

(defun lean4--flymake-lean-locus-p (locus)
  "Return non-nil if Flymake LOCUS (a buffer or file name) is Lean source."
  (if (bufferp locus)
      (and (buffer-live-p locus)
           (provided-mode-derived-p (buffer-local-value 'major-mode locus)
                                    'lean4-mode))
    (and (stringp locus) (string-suffix-p ".lean" locus))))

(defun lean4--flymake-diag-compat (args)
  "Adjust ARGS of `flymake-make-diagnostic' for Lean diagnostics.
ARGS is (LOCUS BEG END TYPE TEXT &optional DATA OVERLAY-PROPERTIES).
For Lean loci, flatten newlines in the message so the diagnostics
buffer shows all of it, convert a list TEXT to a string when Flymake
is too old to understand lists, and record the original message in
DATA under `lean4-full-message'.  Other modes' diagnostics are
returned unchanged."
  (when (lean4--flymake-lean-locus-p (car args))
    (let* ((text (nth 4 args))
           (full-message (cond ((consp text) (or (nth 2 text) ""))
                               ((stringp text) text)
                               (t "")))
           (flat (replace-regexp-in-string "\n" " " full-message)))
      (setcar (nthcdr 4 args)
              (if (and (consp text) lean4--flymake-structured-text-p)
                  (list (nth 0 text) (nth 1 text) flat)
                flat))
      ;; `(nthcdr 5 args)' is nil when DATA was not supplied.
      (when-let* ((data-cell (nthcdr 5 args)))
        (setcar data-cell
                (cons (cons 'lean4-full-message full-message)
                      (let ((d (car data-cell)))
                        (if (listp d) d '())))))))
  args)
(advice-add 'flymake-make-diagnostic :filter-args
            #'lean4--flymake-diag-compat)

;; Eldoc support for the flymake diagnostics buffer.
;; When `flymake-show-buffer-diagnostics' is used, the displayed messages
;; are truncated to a single line.  The following code makes the full
;; multi-line message available via eldoc:
;;   - Moving point over a diagnostic line shows the full message in
;;     the echo area (or in an eldoc-box popup if `eldoc-box' is enabled).
;;   - Pressing RET on a diagnostic line opens the `*eldoc*' buffer with
;;     the full message, which is convenient for very long messages.

(defun lean4--flymake-diagnostics-eldoc (callback)
  "Eldoc documentation function for the flymake diagnostics buffer.
Passes the full (untruncated) Lean 4 diagnostic message for the entry
at point to CALLBACK."
  ;; Each entry's id is a plist holding the diagnostic.
  (let ((diag (plist-get (tabulated-list-get-id) :diagnostic)))
    (when diag
      (let* ((data (lean4-diagnostic-data diag))
             (full-msg (cdr (assoc 'lean4-full-message data)))
             (msg (or full-msg (lean4-diagnostic-text diag))))
        (funcall callback msg)
        t))))

(defun lean4--flymake-show-buffer-diagnostics-setup (&rest _)
  "Set up Lean 4 eldoc support in the flymake diagnostics buffer.
Called as `:after' advice on `flymake-show-buffer-diagnostics'.
At that point the current buffer is still the lean4-mode source buffer, so
`derived-mode-p' works correctly.  Enables `eldoc-mode', registers
`lean4--flymake-diagnostics-eldoc' as an eldoc documentation function, and
binds RET to `eldoc-doc-buffer' (opening a dedicated buffer with the full
diagnostic message).  This also enables hover popups when
`eldoc-box-hover-mode' is active."
  (when (derived-mode-p 'lean4-mode)
    (when-let* ((diag-buf (get-buffer (flymake--diagnostics-buffer-name))))
      (with-current-buffer diag-buf
        (unless (memq #'lean4--flymake-diagnostics-eldoc
                      eldoc-documentation-functions)
          (add-hook 'eldoc-documentation-functions
                    #'lean4--flymake-diagnostics-eldoc nil t)
          (eldoc-mode 1)
          ;; Copy the mode keymap buffer-locally so RET is only overridden
          ;; in this buffer and `flymake-diagnostics-buffer-mode-map' is
          ;; left unmodified.
          (use-local-map (copy-keymap (current-local-map)))
          (define-key (current-local-map) (kbd "RET") #'eldoc-doc-buffer))))))

(advice-add 'flymake-show-buffer-diagnostics :after
            #'lean4--flymake-show-buffer-diagnostics-setup)

;; Newer Flymake (Emacs 31, or Flymake from GNU ELPA) only runs backends
;; in untrusted buffers if they are marked safe.  Eglot's backend just
;; relays what the language server reports, so it is; recent Eglot
;; versions say so themselves, but older ones paired with a newer Flymake
;; would silently show no Lean diagnostics at all.
(put 'eglot-flymake-backend 'flymake-always-safe t)

;; Eglot init
(defun lean4--server-command (&optional standalone)
  "Return the full server command as a list of strings.
This is `lean4-server-command', followed by \"--\" and
`lean4-server-arguments' when the latter is non-nil.  With
STANDALONE, for a file outside any project, it is
`lean4-standalone-server-command' followed by the arguments."
  (if standalone
      (append lean4-standalone-server-command lean4-server-arguments)
    (append lean4-server-command
            (when lean4-server-arguments
              (cons "--" lean4-server-arguments)))))

(defun lean4--standalone-file-p (file)
  "Return non-nil if FILE should get a standalone Lean server.
That is a file outside any Lean project (and not excluded by
`lean4-workspace-exclusions'), that no project's server has
adopted (see `lean4-adopt-file'), when
`lean4-standalone-server-command' is set."
  (and file lean4-standalone-server-command
       (null (lean4--find-root file))
       (not (gethash (expand-file-name file) eglot--servers-by-xrefed-file))))

(defun lean4--server-class-init (&optional _interactive)
  "Return the Eglot contact for the Lean 4 server."
  (cons 'lean4-eglot-lsp-server
        (lean4--server-command (lean4--standalone-file-p buffer-file-name))))

(setq eglot-server-programs (assq-delete-all 'lean4-mode eglot-server-programs))
(add-to-list 'eglot-server-programs (cons 'lean4-mode #'lean4--server-class-init))

(defclass lean4-eglot-lsp-server (eglot-lsp-server) nil
  :documentation "Eglot LSP server subclass for the Lean 4 server.")

(cl-defmethod eglot-initialization-options ((_server lean4-eglot-lsp-server))
  "Tell the Lean server whether the client can show widgets.
See `lean4-server-has-widgets'."
  (list :hasWidgets (if lean4-server-has-widgets t :json-false)))

(cl-defmethod eglot-client-capabilities :around ((_server lean4-eglot-lsp-server))
  "Advertise Lean-specific client capabilities.
`silentDiagnosticSupport' makes the server send \"goals accomplished\"
diagnostics, which we turn into fringe marks (see `lean4-markers').
`incrementalDiagnosticSupport' makes it send only new diagnostics while
a file elaborates, instead of the whole (growing) set every time."
  (append (cl-call-next-method)
          (list :lean (list :silentDiagnosticSupport t
                            :incrementalDiagnosticSupport t))))

(cl-defmethod eglot-handle-notification ((server lean4-eglot-lsp-server)
                                         (_method (eql $/lean/fileProgress))
                                         &key textDocument processing)
  "Handle notification $/lean/fileProgress from SERVER.
PROCESSING lists the ranges of TEXTDOCUMENT still being elaborated."
  (eglot--dbind ((VersionedTextDocumentIdentifier) uri) textDocument
    (unless (lean4-docstring-scratch-uri-p uri)
      (lean4-fringe-update server processing uri))))

;; We call `lean4-info-buffer-refresh' and `flymake-start' from a timer
;; to reduce nesting of synchronous json requests, with a (short) nonzero
;; delay in case the server sends diagnostics excessively frequently.
(defvar lean4--diagnostics-pending nil
  "List of (SERVER . URI) pairs with a diagnostics refresh scheduled.
Bursts of notifications for the same document are coalesced into a
single refresh; notifications for different documents are kept
apart so none of them is dropped.")

(defun lean4--sync-request-pending-p (server)
  "Return non-nil if SERVER is waiting on a synchronous request.
Only older jsonrpc versions (before Emacs 31) expose this; newer ones
handle nesting themselves, so we just proceed."
  (and (fboundp 'jsonrpc--sync-request-alist)
       (with-no-warnings (jsonrpc--sync-request-alist server))))

(defun lean4--handle-diagnostics (server uri)
  "Refresh flymake and the info buffer for URI on SERVER."
  (if (lean4--sync-request-pending-p server)
      ;; Wait another moment, jsonrpc is anxious
      (run-with-timer 0.05 nil #'lean4--handle-diagnostics server uri)
    (setq lean4--diagnostics-pending
          (cl-remove (cons server uri) lean4--diagnostics-pending :test #'equal))
    (lean4-with-uri-buffers server uri
      (lean4-info-buffer-refresh)
      (lean4-compare-refresh)
      (flymake-start)
      (lean4-markers-update))))

(defun lean4--schedule-diagnostics (server uri)
  "Schedule a diagnostics refresh for URI on SERVER, unless one is pending."
  (let ((key (cons server uri)))
    (unless (member key lean4--diagnostics-pending)
      (push key lean4--diagnostics-pending)
      (run-with-timer 0.05 nil #'lean4--handle-diagnostics server uri))))

(cl-defmethod eglot-handle-notification :around ((server lean4-eglot-lsp-server)
                                                 (method (eql textDocument/publishDiagnostics))
                                                 &rest args
                                                 &key uri diagnostics version isIncremental
                                                 &allow-other-keys)
  "Handle notification textDocument/publishDiagnostics from SERVER.
Incremental reports (ISINCREMENTAL) are merged with the previous ones
of the same document VERSION.  Silent diagnostics (\"goals
accomplished\") are kept out of Flymake and recorded for the fringe
marks, together with stale-imports reports.  Eglot then gets the full
set of visible diagnostics, and a refresh of Flymake, the info buffer
and the marks is scheduled.  METHOD, URI, DIAGNOSTICS and the other
ARGS are the notification's."
  (if (lean4-docstring-scratch-uri-p uri)
      ;; Full of errors, which are nobody's business.
      (lean4-docstring-scratch-diagnostics server diagnostics)
    (let* ((incremental (eq isIncremental t))
           (buffers (lean4-uri-buffers server uri))
           (shown nil))
      (if buffers
          (dolist (buf buffers)
            (with-current-buffer buf
              (setq shown (lean4-markers-accumulate diagnostics incremental version))
              (when (featurep 'lean4-infoview)
                (lean4-infoview-forward-diagnostics server uri lean4-markers--version
                                                    lean4-markers--raw))))
        (setq shown (car (lean4-markers-split-diagnostics diagnostics))))
      (apply #'cl-call-next-method server method
             (plist-put (copy-sequence args) :diagnostics shown)))
    (lean4--schedule-diagnostics server uri)))

(cl-defmethod eglot-register-capability ((_server lean4-eglot-lsp-server)
                                         (_method (eql workspace/didChangeWatchedFiles))
                                         _id &key _watchers)
  "Handle dynamic registration of workspace/didChangeWatchedFiles."
  (when lean4-enable-file-watchers
    (cl-call-next-method)))

(cl-defmethod eglot-unregister-capability ((_server lean4-eglot-lsp-server)
                                           (_method (eql workspace/didChangeWatchedFiles))
                                           _id)
  "Handle dynamic unregistration of workspace/didChangeWatchedFiles."
  (when lean4-enable-file-watchers
    (cl-call-next-method)))

;; Workarounds for code actions, see
;;   https://debbugs.gnu.org/cgi/bugreport.cgi?bug=66552
;;   https://github.com/leanprover/lean4/pull/2721
(defun lean4--lean-server-p (server)
  "Return non-nil if SERVER is a Lean 4 Eglot server."
  (cl-typep server 'lean4-eglot-lsp-server))

(defun lean4-mode--before--eglot-read-execute-code-action (args)
  "Filter ARGS of `eglot--read-execute-code-action' for the Lean 4 server.
For \"Try this\" quickfixes, append the new text to the title, so the user knows
which item is which."
  (when (lean4--lean-server-p (eglot-current-server))
    (dolist (action (car args))
      (eglot--dbind ((CodeAction) edit) action
        (when edit
          (eglot--dbind ((WorkspaceEdit) documentChanges) edit
            ;; Eglot cannot handle duplicate titles in a list of code actions
            ;; because the title is used as a key in the alist passed to
            ;; `completing-read'. To disambiguate (and incidentally, let the
            ;; user know which action is which), append the newText to the
            ;; title. Do this only if the original title is "Apply 'Try this'".
            ;; Currently only the "Try this" quickfixes from Mathlib library
            ;; search tactics (exact?, apply?, rw?) are sent as a list of code
            ;; actions with identical titles.
            (let* ((title (cl-getf action :title))
                   (change0 (and (> (length documentChanges) 0)
                                 (elt documentChanges 0)))
                   (edits (and change0 (cl-getf change0 :edits)))
                   (edit0 (and (> (length edits) 0) (elt edits 0)))
                   (newText (and edit0 (cl-getf edit0 :newText))))
              (when (and (stringp newText)
                         (equal title "Apply 'Try this'"))
                (setf (cl-getf action :title)
                      (concat title ": " newText)))))))))
  args)

(advice-add 'eglot--read-execute-code-action :filter-args
            #'lean4-mode--before--eglot-read-execute-code-action)

(cl-defmethod eglot-execute :before ((_server lean4-eglot-lsp-server) action)
  "Massage a `CodeAction' before Eglot handles it.
If ACTION is a fully resolved `CodeAction' (that is, if it contains edits)
and if any text document version number is zero, set it to nil to tell
Eglot not to validate the version."
  (eglot--dcase action
    (((CodeAction) edit)
     (when edit
       (eglot--dbind ((WorkspaceEdit) documentChanges) edit
         ;; Set each document version to nil if it is zero
         (mapc (eglot--lambda ((TextDocumentEdit) textDocument)
                 (when (eq (cl-getf textDocument :version) 0)
                   (setf (cl-getf textDocument :version) nil)))
               documentChanges))))))


;;; Project commands

(defun lean4-restart-server ()
  "Restart the Lean server for the current project."
  (interactive)
  (if-let* ((server (eglot-current-server)))
      (eglot-reconnect server)
    (eglot-ensure)
    (message "Starting Lean server...")))

(defconst lean4--ansi-regexp "\\(?:\e\\[[0-9;]*m\\)*"
  "Matches any run of ANSI color escapes, which Lake emits.")

(defconst lean4-compilation-error-regexp-alist-alist
  ;; Columns reported by Lean are 0-based; compile.el expects 1-based.
  `((lean4-prefixed
     ;; Lake: "error: ./Foo/Bar.lean:12:4: message"
     ,(concat "^" lean4--ansi-regexp
              "\\(?:error\\|\\(warning\\)\\|\\(info\\)\\):" lean4--ansi-regexp " "
              "\\(?:\\./\\)*\\([^ \e\n:][^\e\n:]*\\.lean\\):\\([0-9]+\\):\\([0-9]+\\)")
     3 4 ,(lambda () (1+ (string-to-number (match-string 5)))) (1 . 2))
    (lean4-suffixed
     ;; lean: "Foo/Bar.lean:12:4: error: message"
     ,(concat "^\\(?:\\./\\)*\\([^ \e\n:][^\e\n:]*\\.lean\\):\\([0-9]+\\):\\([0-9]+\\): "
              lean4--ansi-regexp "\\(?:error\\|\\(warning\\)\\|\\(info\\)\\)")
     1 2 ,(lambda () (1+ (string-to-number (match-string 3)))) (4 . 5)))
  "Compilation error regexps for messages from `lake' and `lean'.")

(defun lean4--compilation-start (command name)
  "Run COMMAND with `compilation-start' in a buffer called NAME.
ANSI colors from Lake are rendered rather than shown as escapes.
Return the compilation buffer."
  (require 'ansi-color)
  (let ((buf (compilation-start command nil (lambda (_) name))))
    (with-current-buffer buf
      (add-hook 'compilation-filter-hook #'ansi-color-compilation-filter nil t))
    buf))

(defun lean4--setup-compilation-regexps ()
  "Teach `compile' how to parse Lean and Lake messages."
  (dolist (entry lean4-compilation-error-regexp-alist-alist)
    (setf (alist-get (car entry) compilation-error-regexp-alist-alist)
          (cdr entry))
    (add-to-list 'compilation-error-regexp-alist (car entry))))

(lean4--setup-compilation-regexps)

(defcustom lean4-lake-build-command "lake build"
  "Command run by `lean4-lake-build'."
  :type 'string
  :group 'lean4)

(defun lean4-lake-build (&optional arg)
  "Run `lean4-lake-build-command' in the current Lean project root.
With prefix ARG, edit the command before running it."
  (interactive "P")
  (let* ((default-directory (lean4-project-root))
         (command (if arg
                      (read-shell-command "Build command: " lean4-lake-build-command)
                    lean4-lake-build-command)))
    (save-some-buffers (not compilation-ask-about-save))
    (lean4--compilation-start
     command (format "*lake build: %s*"
                     (file-name-nondirectory (directory-file-name default-directory))))))

(defun lean4--project-lean-buffers (root)
  "Return the live `lean4-mode' buffers visiting files under ROOT."
  (seq-filter (lambda (buf)
                (with-current-buffer buf
                  (and (derived-mode-p 'lean4-mode)
                       buffer-file-name
                       (file-in-directory-p buffer-file-name root))))
              (buffer-list)))

(defun lean4-lake-cache-get ()
  "Download the Mathlib build cache for the current project.
Stop this project's Lean server first (the server holds the
.olean files open), run \"lake exe cache get\", and start the
server again when the download succeeds.  Servers for other
projects are left alone."
  (interactive)
  (let* ((root (lean4-project-root))
         (default-directory root))
    (dolist (server (seq-uniq
                     (delq nil (mapcar (lambda (buf)
                                         (with-current-buffer buf
                                           (eglot-current-server)))
                                       (lean4--project-lean-buffers root)))))
      (ignore-errors (eglot-shutdown server)))
    (with-current-buffer
        (lean4--compilation-start "lake exe cache get" "*lake cache get*")
      (add-hook 'compilation-finish-functions
                (lambda (_buf status)
                  (when (string-prefix-p "finished" status)
                    (dolist (buf (lean4--project-lean-buffers root))
                      (with-current-buffer buf (eglot-ensure)))
                    (message "Mathlib cache ready; Lean server restarting.")))
                nil t))))

(provide 'lean4-mode)
;;; lean4-mode.el ends here
