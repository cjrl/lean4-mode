;;; lean4-actions.el --- Suggestions, imports, renaming and formatting -*- lexical-binding: t -*-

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
;;; Commentary:

;; Changes to the code that Lean's server offers:
;;
;; - `lean4-accept-suggestion' applies the "Try this" of `simp?', `exact?'
;;   and others on the current line, without a menu.
;; - `lean4-import-unknown' imports the modules of all names in the file
;;   that Lean doesn't know and exactly one module provides.
;; - `lean4-format-buffer' formats the file, with Lean 4.38 or newer.
;;
;; `lean4-code-actions' lists everything Lean offers at point, and
;; `lean4-rename' renames; both are Eglot's own commands, whose names
;; depend on its version.

;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'jsonrpc)

;;;; Eglot, old and new

;; Eglot 1.27 handed code actions, renaming and edits over to refactor.el,
;; and declared its own commands obsolete.

(defun lean4-actions--apply-edits (edits)
  "Apply the LSP text EDITS to the current buffer."
  (funcall (if (fboundp 'eglot--apply-lsp-edits)
               'eglot--apply-lsp-edits
             'eglot--apply-text-edits)
           edits))

;;;###autoload
(defun lean4-code-actions ()
  "List all of Lean's code actions at point, and do the one chosen."
  (interactive)
  (call-interactively
   (if (fboundp 'eglot-refactor-backend) 'refactor 'eglot-code-actions)))

;;;###autoload
(defun lean4-rename ()
  "Rename the name at point in the whole project."
  (interactive)
  (call-interactively
   (if (fboundp 'eglot-refactor-backend) 'refactor-rename 'eglot-rename)))

(defun lean4-actions--server ()
  "Return the Lean server of this buffer, told of all edits so far."
  (let ((server (or (eglot-current-server) (user-error "No Lean server"))))
    (eglot--signal-textDocument/didChange)
    server))

(defun lean4-actions--params (beg end &optional only)
  "Return the parameters asking for code actions between BEG and END.
ONLY is the kind of action to ask for, or nil for all that apply."
  (list :textDocument (eglot--TextDocumentIdentifier)
        :range (list :start (eglot--pos-to-lsp-position beg)
                     :end (eglot--pos-to-lsp-position end))
        :context `(:diagnostics [] ,@(when only `(:only [,only])))))

;;;; Try this

(defconst lean4-actions--not-suggestions
  "\\`\\(?:Import \\|Change to \\|Import all \\)"
  "Matches the titles of actions for names Lean doesn't know.
The others that come with their edit are suggestions of a tactic,
a linter or an error message.")

(defun lean4-actions--suggestion-p (action)
  "Return non-nil if the code ACTION is a suggestion such as \"Try this\"."
  (and (plist-get action :edit)
       (equal (plist-get action :kind) "quickfix")
       (not (string-match-p lean4-actions--not-suggestions
                            (or (plist-get action :title) "")))))

(defun lean4-actions--suggestions ()
  "Return the suggestions on the current line, or in the active region."
  (let ((server (lean4-actions--server))
        (beg (if (use-region-p) (region-beginning) (line-beginning-position)))
        (end (if (use-region-p) (region-end) (line-end-position))))
    (seq-filter
     #'lean4-actions--suggestion-p
     (condition-case err
         (jsonrpc-request server :textDocument/codeAction
                          (lean4-actions--params beg end)
                          :timeout 10)
       (jsonrpc-error
        (if (string-match-p "[Tt]imed out" (error-message-string err))
            (user-error "Lean is still working on this line")
          (signal (car err) (cdr err))))))))

(defun lean4-actions--title (action)
  "Return the title of ACTION on one line."
  (replace-regexp-in-string "[ \t]*\n[ \t]*" " " (plist-get action :title)))

(defun lean4-actions--choose (actions)
  "Ask which of ACTIONS to take, and return it."
  (let* ((n 0)
         ;; Numbered, as titles can be the same.
         (choices (mapcar (lambda (action)
                            (cons (format "%d. %s" (cl-incf n) (lean4-actions--title action))
                                  action))
                          actions))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      ;; Lean lists the best first.
                      '(metadata (display-sort-function . identity)
                                 (cycle-sort-function . identity))
                    (complete-with-action action choices string pred)))))
    (cdr (assoc (completing-read "Suggestion: " table nil t nil nil (caar choices))
                choices))))

;;;###autoload
(defun lean4-accept-suggestion (&optional choose)
  "Apply Lean's suggestion on the current line, such as a \"Try this\".
If Lean has several, apply the first; with a prefix argument, CHOOSE one
from a list.  If the region is active, look in all of it."
  (interactive "P")
  (let* ((actions (or (lean4-actions--suggestions)
                      (user-error "Lean suggests nothing on this line")))
         (action (if (and choose (cdr actions))
                     (lean4-actions--choose actions)
                   (car actions))))
    (eglot-execute (eglot-current-server) action)
    (if (or choose (null (cdr actions)))
        (message "%s" (lean4-actions--title action))
      (message "%s" (substitute-command-keys
                     (format-message
                      "The first of %d suggestions (undo, then \\[universal-argument] \\[lean4-accept-suggestion] to choose)"
                      (length actions)))))))

;;;; Edits that need the whole file

(defun lean4-actions--async (server method params what then)
  "Send METHOD with PARAMS to SERVER and call THEN with the result.
The answer can take as long as Lean needs for the file.  WHAT says in the
echo area what it is for.  THEN runs in this buffer, unless its text has
changed since: then the answer no longer fits."
  (let ((buffer (current-buffer))
        (tick (buffer-chars-modified-tick)))
    (message "%s..." what)
    (jsonrpc-async-request
     server method params
     :timeout 600
     :success-fn
     (lambda (result)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (if (= tick (buffer-chars-modified-tick))
               (funcall then result)
             (message "%s: the text changed meanwhile, so nothing was done" what)))))
     :error-fn (lambda (err) (message "%s: %s" what (plist-get err :message)))
     :timeout-fn (lambda () (message "%s: Lean did not answer" what)))))

;;;###autoload
(defun lean4-import-unknown ()
  "Import the modules of all names in this file that Lean doesn't know.
Only names that exactly one module provides are imported.  For the
others, \\[lean4-code-actions] on the name lists the modules."
  (interactive)
  (let* ((server (lean4-actions--server))
         (what "Importing unknown names"))
    (lean4-actions--async
     server :textDocument/codeAction
     ;; At the start of the file: the server looks at all of the file
     ;; anyway, and waits for the position asked about first.
     (lean4-actions--params (point-min) (point-min) "source.organizeImports") what
     (lambda (actions)
       (if-let* ((action (seq-find (lambda (action)
                                     (equal (plist-get action :kind) "source.organizeImports"))
                                   actions)))
           (lean4-actions--async server :codeAction/resolve action what
                                 (lambda (action)
                                   (lean4-actions--apply-imports server action)))
         (message "Lean knows all names in this file"))))))

(defun lean4-actions--apply-imports (server action)
  "Apply the resolved ACTION of SERVER for imports, and report them."
  (let* ((changes (plist-get (plist-get action :edit) :documentChanges))
         (edits (seq-mapcat (lambda (change) (append (plist-get change :edits) nil)) changes))
         (modules (seq-keep (lambda (edit)
                              (let ((text (plist-get edit :newText)))
                                (when (string-match "\\_<import \\(.+\\)\n" text)
                                  (match-string 1 text))))
                            edits)))
    (cond ((null edits)
           (message "%s" (substitute-command-keys
                          "No unknown name has exactly one module; \\[lean4-code-actions] on one lists them")))
          (t (eglot-execute server action)
             (message (if modules "Imported %s" "Corrected unknown names")
                      (string-join modules ", "))))))

;;;###autoload
(defun lean4-format-buffer ()
  "Format this file with Lean's formatter, in Lean 4.38 or newer.
This waits until Lean has processed the whole file."
  (interactive)
  (let ((server (lean4-actions--server)))
    (unless (eglot-server-capable :documentFormattingProvider)
      (user-error "This project's version of Lean has no formatter (4.38 is the first that has)"))
    (lean4-actions--async
     server :textDocument/formatting
     (list :textDocument (eglot--TextDocumentIdentifier)
           :options (list :tabSize 2 :insertSpaces t))
     "Formatting"
     (lambda (edits)
       (cond ((null edits)
              (message "Lean can't format this file; does it have syntax errors?"))
             (t (let ((before (buffer-chars-modified-tick)))
                  (lean4-actions--apply-edits edits)
                  (message (if (= before (buffer-chars-modified-tick))
                               "Already formatted"
                             "Formatted")))))))))

(provide 'lean4-actions)
;;; lean4-actions.el ends here
