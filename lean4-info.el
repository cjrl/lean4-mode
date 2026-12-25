;;; lean4-info.el --- Emacs mode for Lean theorem prover -*- lexical-binding: t -*-
;;
;; Copyright (c) 2016 Gabriel Ebner. All rights reserved.
;;
;; Author: Gabriel Ebner <gebner@gebner.org>
;; Maintainer: Gabriel Ebner <gebner@gebner.org>
;; Created: Oct 29, 2016
;; Keywords: languages
;; Version: 0.1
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

;; This library provides an advanced LSP feature for `lean4-mode'.

;;; Code:

(require 'cl-lib)
(require 'lean4-syntax)
(require 'lean4-settings)
(require 'lean4-util)
(require 'eglot)
(require 'magit-section)
(require 'xref)
(require 'lean4-peek)

(defgroup lean4-info nil
  "Lean Info."
  :group 'lean4)

;; Lean Info Mode (for "*lean4-info*" buffer)
;; Automode List
;;;###autoload
(define-derived-mode lean4-info-mode prog-mode "Lean-Info"
  "Helper mode for Lean 4 info buffer.
This mode is only used in temporary buffers, for fontification."
  :syntax-table lean4-syntax-table
  :group 'lean4
  (set (make-local-variable 'font-lock-defaults) lean4-info-font-lock-defaults))

(declare-function lean4--idle-invalidate "lean4-mode")
(declare-function lean4-adopt-file "lean4-mode")
(declare-function lean4-abbrev-eldoc-function "lean4-abbrev")

(defvar lean4-info-buffer-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (lean4-peek-define-keys map)
    map)
  "Keymap of the *Lean Goal* buffer.")

(defun lean4-ensure-info-buffer (buffer)
  "Create BUFFER if it does not exist.
Also choose settings used for the *Lean Goal* buffer."
  (unless (get-buffer buffer)
    (with-current-buffer (get-buffer-create buffer)
      (magit-section-mode)
      (use-local-map lean4-info-buffer-map)
      (buffer-disable-undo)
      (add-hook 'window-configuration-change-hook
                #'lean4--idle-invalidate nil t)
      (add-hook 'eldoc-documentation-functions #'lean4-info-eldoc-function
                nil t)
      (eldoc-mode)
      ;; M-. (and evil's gd) on a goal subterm jumps to its definition.
      (add-hook 'xref-backend-functions #'lean4-info-xref-backend nil t)
      ;; How to type the symbols in the goals.
      (add-hook 'eldoc-documentation-functions #'lean4-abbrev-eldoc-function 100 t)
      (when (eq lean4-input-method 'quail)
        (require 'lean4-input)
        (set-input-method "Lean"))
      (set-syntax-table lean4-syntax-table)
      (setq buffer-read-only t))))

(defun lean4-toggle-info-buffer (buffer)
  "Create or delete BUFFER.
The buffer is supposed to be the *Lean Goal* buffer."
  (let ((window (get-buffer-window buffer)))
    (if window
        (quit-window nil window)
      (lean4-ensure-info-buffer buffer)
      (display-buffer buffer))))

(defcustom lean4-info-refresh-even-if-invisible nil
  "If non-nil, refresh the info buffer even if it is not visible."
  :type 'boolean)

(defun lean4-info-buffer-active (buffer)
  "Check whether the given info BUFFER should show info for the current buffer."
  (and
   (if lean4-info-refresh-even-if-invisible
       ;; info buffer exists
       (get-buffer buffer)
     ;; info buffer visible (on any frame)
     (get-buffer-window buffer t))
   (get-buffer buffer)
   ;; current window of current buffer is selected (i.e., in focus)
   (eq (current-buffer) (window-buffer))
   ;; current buffer is visiting a file
   buffer-file-name))

(defconst lean4-info-buffer-name "*Lean Goal*")

(defvar lean4-info--goals nil)
(defvar lean4-info--term-goal nil)

(defun lean4-info--diagnostics ()
  "Return the LSP diagnostics of the current buffer, in order."
  (nreverse
   (cl-loop for diag in (flymake-diagnostics)
            when (cdr (assoc 'eglot-lsp-diag (lean4-diagnostic-data diag)))
            collect it)))

(defun lean4-info--diagnostic-start (diagnostic)
  "Return the 0-based start line of DIAGNOSTIC."
  (eglot--dbind ((Range) start) (cl-getf diagnostic :fullRange)
    (eglot--dbind ((Position) line) start
      line)))

(defun lean4-info--diagnostic-end (diagnostic)
  "Return the 0-based end line of DIAGNOSTIC."
  (eglot--dbind ((Range) end) (cl-getf diagnostic :fullRange)
    (eglot--dbind ((Position) line) end
      line)))

(defvar lean4-info--fontify-buffer nil
  "Hidden buffer reused by `lean4-info--fontify-string'.")

(defun lean4-info--get-fontify-buffer ()
  "Return the hidden fontification buffer, creating it if needed.
The buffer is set up once with `lean4-info-mode', with mode hooks
suppressed.  Running `prog-mode-hook' (company, yasnippet, ...) for
every goal on every refresh is the main cost otherwise."
  (unless (buffer-live-p lean4-info--fontify-buffer)
    (setq lean4-info--fontify-buffer
          (generate-new-buffer " *lean4-info-fontify*" t))
    (with-current-buffer lean4-info--fontify-buffer
      (delay-mode-hooks (lean4-info-mode))
      (font-lock-set-defaults)
      (buffer-disable-undo)))
  lean4-info--fontify-buffer)

(defun lean4-info--fontify-string (s)
  "Return S fontified as Lean info text."
  (with-current-buffer (lean4-info--get-fontify-buffer)
    (let ((inhibit-read-only t)
          (inhibit-modification-hooks t))
      (erase-buffer)
      (insert s)
      (font-lock-fontify-region (point-min) (point-max))
      (let ((pos (point-min)))
        (while (setq pos (text-property-not-all pos (point-max) 'lean4-diff nil))
          (let ((end (next-single-property-change pos 'lean4-diff nil (point-max))))
            (add-face-text-property pos end
                                    (lean4-info--diff-face (get-text-property pos 'lean4-diff)))
            (setq pos end))))
      (buffer-string))))

(defun lean4-mk-message-section (value caption errors)
  "Add a section of type VALUE with caption CAPTION and contents ERRORS."
  (when errors
    (magit-insert-section (magit-section value)
      (magit-insert-heading caption)
      (magit-insert-section-body
        (dolist (e errors)
          (magit-insert-section (magit-section)
            (magit-insert-section-body
              (eglot--dbind ((Diagnostic) message range) e
                (eglot--dbind ((Range) start) range
                  (eglot--dbind ((Position) line character) start
                    (magit-insert-heading (format "%d:%d" (1+ line) character))
                    (insert (if (stringp message)
                                message
                              (format "%s" message))
                            "\n")))))))))))

(defmacro lean4-info--split (head tail predicate)
  "Split list HEAD at the first element failing PREDICATE.
HEAD keeps the elements before it; TAIL gets the rest."
  (declare (indent 2)
           (debug (symbolp symbolp form)))
  (let ((previous (make-symbol "previous")))
    `(let (,previous)
       (setq ,tail ,head)
       (while (and ,tail (funcall ,predicate (car ,tail)))
         (setq ,previous ,tail
               ,tail (cdr ,tail)))
       (if ,previous
           (setcdr ,previous nil)
         (setq ,head nil)))))

(defvar-local lean4-info--render-key nil
  "What the info buffer currently displays, to skip identical redraws.")

(defvar-local lean4-info--render-tick nil
  "`buffer-modified-tick' of the info buffer after the last redraw.")

(defun lean4-info-buffer-redisplay ()
  "Redraw the info buffer from the last goals and diagnostics."
  (let ((inhibit-message t)
        (inhibit-read-only t))
    (when (lean4-info-buffer-active lean4-info-buffer-name)
      (let ((deactivate-mark)           ; keep transient mark
            (line (save-restriction (widen) (1- (line-number-at-pos nil t))))
            (goals lean4-info--goals)
            (term-goal lean4-info--term-goal)
            (errors-above (sort (lean4-info--diagnostics)
                                (lambda (a b)
                                  (< (lean4-info--diagnostic-end a)
                                     (lean4-info--diagnostic-end b)))))
            errors-here errors-below)
        (lean4-info--split errors-above errors-here
                           (lambda (e) (< (lean4-info--diagnostic-end e) line)))
        (lean4-info--split errors-here errors-below
                           (lambda (e) (<= (lean4-info--diagnostic-start e) line)))
        (with-current-buffer lean4-info-buffer-name
          (let ((render-key (list goals term-goal errors-here errors-below errors-above
                                  lean4-highlight-inaccessible-names)))
            ;; Rebuilding an unchanged display costs time, flickers, and
            ;; loses the user's folded sections and scroll position.
            (unless (and (equal-including-properties render-key lean4-info--render-key)
			 (eq (buffer-modified-tick) lean4-info--render-tick))
              (erase-buffer)
              (magit-insert-section (magit-section 'root)
				    (when goals
				      (magit-insert-section (magit-section 'goals)
							    (magit-insert-heading "Goals:")
							    (magit-insert-section-body
							     (if (> (length goals) 0)
								 (seq-doseq (g goals)
								   (magit-insert-section (magit-section)
											 (insert (lean4-info--fontify-string g) "\n\n")))
							       (insert "goals accomplished\n\n")))))
				    (when term-goal
				      (magit-insert-section (magit-section 'term-goal)
							    (magit-insert-heading "Expected type:")
							    (magit-insert-section-body
							     (insert (lean4-info--fontify-string term-goal) "\n\n"))))
				    (lean4-mk-message-section 'errors-here "Messages here:" errors-here)
				    (lean4-mk-message-section 'errors-below "Messages below:" errors-below)
				    (lean4-mk-message-section 'errors-above "Messages above:" errors-above)
				    (when lean4-highlight-inaccessible-names
				      (goto-char 1)
				      (save-match-data
					(while (re-search-forward "\\(\\sw+\\)✝\\([¹²³⁴-⁹⁰]*\\)" nil t)
					  (replace-match
					   (propertize (concat (match-string-no-properties 1)
							       (match-string-no-properties 2))
						       'font-lock-face 'font-lock-comment-face)
					   'fixedcase 'literal)))))
              (setq lean4-info--render-key render-key
                    lean4-info--render-tick (buffer-modified-tick)))))))))

(defcustom lean4-info-plain t
  "If t, then use plain text for info buffer.
If nil, then enable \"hover docs\" in the info buffer.  This is
an experimental feature that requires further testing."
  :type
  '(choice
    (const :tag "Plain text" t)
    (const :tag "Hover docs" nil)))

(defvar lean4--rpc-server nil)
(defvar lean4--rpc-textDocument nil)
(defvar lean4--rpc-position nil)
(defvar lean4--rpc-sessionId nil)
(defvar lean4--rpc-timer nil)

(defvar lean4--rpc-uri nil
  "URI of the document `lean4--rpc-sessionId' belongs to.")

(defun lean4--rpc-reset ()
  "Forget the current RPC session."
  (setq lean4--rpc-server nil
        lean4--rpc-uri nil
        lean4--rpc-textDocument nil
        lean4--rpc-position nil
        lean4--rpc-sessionId nil))

(defvar lean4--rpc-connecting nil
  "Non-nil while a connect request waits for its session.")

(defun lean4--rpc-connect (&optional buf)
  "Make sure an RPC session for BUF exists, and record the current position.
This sets the variables lean4--rpc-*.  A session is reused for as
long as the server and document stay the same, so the (synchronous)
connect request is only sent when switching files or after the
server restarts, not on every refresh.

Return non-nil when the session is ready.  Return nil if another
connect is still waiting for its answer: Emacs runs timers while it
waits, so a refresh can start inside another's connect, and it must
not open a second session."
  (unless buf (setq buf (current-buffer)))
  (with-current-buffer buf
    (let* ((server (eglot-current-server))
           (textdoc-pos (eglot--TextDocumentPositionParams))
           (textdoc (plist-get textdoc-pos :textDocument))
           (uri (plist-get textdoc :uri)))
      (unless (or lean4--rpc-connecting
                  (and lean4--rpc-sessionId
                       (eq server lean4--rpc-server)
                       (equal uri lean4--rpc-uri)))
        (setq lean4--rpc-connecting t)
        (unwind-protect
            (let ((response (jsonrpc-request server :$/lean/rpc/connect `(:uri ,uri))))
              (setq lean4--rpc-server server
                    lean4--rpc-uri uri
                    lean4--rpc-sessionId (plist-get response :sessionId)))
          (setq lean4--rpc-connecting nil)))
      (unless lean4--rpc-connecting
        (setq lean4--rpc-textDocument textdoc
              lean4--rpc-position (plist-get textdoc-pos :position))
        (unless lean4--rpc-timer
          (setq lean4--rpc-timer
                (run-with-timer 0 5 #'lean4-info--rpc-keepalive)))
        t))))

(defconst lean4--rpc-needs-reconnect -32900
  "JSON-RPC error code the Lean server uses for an expired RPC session.")

(defun lean4--rpc-error-handler (buf)
  "Return an RPC error handler that reconnects and refreshes BUF if needed."
  (lambda (err)
    (when (eql (plist-get err :code) lean4--rpc-needs-reconnect)
      (lean4--rpc-reset)
      (when (buffer-live-p buf)
        (run-with-timer 0 nil
                        (lambda ()
                          (when (buffer-live-p buf)
                            (with-current-buffer buf
                              (lean4-info-buffer-refresh)))))))))

(defun lean4-info--rpc-keepalive ()
  "Keep the current RPC session alive, or forget it if that fails."
  (when lean4--rpc-server
    (condition-case nil
        (jsonrpc-notify lean4--rpc-server :$/lean/rpc/keepAlive
                        `(:uri ,(plist-get lean4--rpc-textDocument :uri)
                               :sessionId ,lean4--rpc-sessionId))
      (error (cancel-timer lean4--rpc-timer)
             (setq lean4--rpc-timer nil)
             (lean4--rpc-reset)))))

;;;; Goal display options

(defcustom lean4-info-show-diffs t
  "When non-nil, highlight what the tactic at point changes in the goals.
Parts about to change are shown with `lean4-info-diff-removed', parts
that just changed with `lean4-info-diff-inserted'.  This needs widget
goals (`lean4-info-plain' set to nil)."
  :type 'boolean
  :group 'lean4-info)

(defcustom lean4-info-hide-instances nil
  "When non-nil, hide typeclass instance hypotheses in the goal display."
  :type 'boolean
  :group 'lean4-info)

(defcustom lean4-info-hide-types nil
  "When non-nil, hide hypotheses that are types (such as `α : Type')."
  :type 'boolean
  :group 'lean4-info)

(defcustom lean4-info-hide-let-values nil
  "When non-nil, hide the values of `let' hypotheses (`x : T := v')."
  :type 'boolean
  :group 'lean4-info)

(defcustom lean4-info-hide-inaccessible nil
  "When non-nil, hide hypotheses with inaccessible names (`h✝')."
  :type 'boolean
  :group 'lean4-info)

(defface lean4-info-diff-inserted
  '((t :inherit diff-refine-added))
  "Face for goal parts the tactic at point has just introduced or changed."
  :group 'lean4-info)

(defface lean4-info-diff-removed
  '((t :inherit diff-refine-removed))
  "Face for goal parts the tactic at point is about to change or remove."
  :group 'lean4-info)

(defun lean4-info--true-p (value)
  "Return non-nil if the JSON VALUE is true (not nil or :json-false)."
  (eq value t))

(defun lean4-info--mark-diff (string status)
  "Mark the parts of STRING that have no diff status yet with STATUS.
STATUS is a Lean DiffTag such as \"wasChanged\" or \"willDelete\".
Inner (more specific) statuses take precedence over outer ones."
  (when (and lean4-info-show-diffs status (stringp status))
    (let ((pos 0) (len (length string)))
      (while (< pos len)
        (let ((next (next-single-property-change pos 'lean4-diff string len)))
          (unless (get-text-property pos 'lean4-diff string)
            (put-text-property pos next 'lean4-diff status string))
          (setq pos next)))))
  string)

(defun lean4-info--diff-face (status)
  "Return the face for Lean diff STATUS."
  (if (string-prefix-p "will" status)
      'lean4-info-diff-removed
    'lean4-info-diff-inserted))

(defun lean4-info--hyp-visible-names (hyp)
  "Return the names of HYP to display, or nil to hide it entirely."
  (let ((names (append (plist-get hyp :names) nil)))
    (unless (or (and lean4-info-hide-instances
                     (lean4-info--true-p (plist-get hyp :isInstance)))
                (and lean4-info-hide-types
                     (lean4-info--true-p (plist-get hyp :isType))))
      (if lean4-info-hide-inaccessible
          (seq-remove (lambda (name) (string-search "✝" name)) names)
        names))))

(defun lean4-info-parse-goal (goal)
  "Parse GOAL into propertized string.
Hypotheses are filtered according to `lean4-info-hide-instances',
`lean4-info-hide-types' and `lean4-info-hide-inaccessible'."
  (let* ((userName (plist-get goal :userName))
         (type (plist-get goal :type))
         (hyps (plist-get goal :hyps))
         (goalPrefix (plist-get goal :goalPrefix))
         (ctx (plist-get goal :ctx))
         (p (plist-get ctx :p))
         (hyp-strings (delq nil (mapcar (lambda (hyp)
                                          (lean4-info-parse-hyp hyp (list p)))
                                        hyps)))
         (result
          (concat
           (when userName (concat "case " userName "\n"))
           (mapconcat #'identity hyp-strings "\n")
           (when hyp-strings "\n")
           goalPrefix
           (lean4-info-parse-type type (list p)))))
    (cond ((lean4-info--true-p (plist-get goal :isInserted))
           (lean4-info--mark-diff result "wasInserted"))
          ((lean4-info--true-p (plist-get goal :isRemoved))
           (lean4-info--mark-diff result "willDelete"))
          (t result))))

(defun lean4-info-parse-hyp (hyp ps)
  "Parse hypothesis HYP into propertized string, or nil if it is hidden.
PS is a list of tag IDs."
  (when-let* ((names (lean4-info--hyp-visible-names hyp)))
    (let* ((type (plist-get hyp :type))
           (val (plist-get hyp :val))
           (result
            (concat (mapconcat #'identity names (propertize " " 'lean4-p ps))
                    (propertize " : " 'lean4-p ps)
                    (lean4-info-parse-type type ps)
                    (when (and val (not lean4-info-hide-let-values))
                      (concat (propertize " := " 'lean4-p ps)
                              (lean4-info-parse-type val ps))))))
      (cond ((lean4-info--true-p (plist-get hyp :isInserted))
             (lean4-info--mark-diff result "wasInserted"))
            ((lean4-info--true-p (plist-get hyp :isRemoved))
             (lean4-info--mark-diff result "willDelete"))
            (t result)))))

(defun lean4-info-parse-type (type ps)
  "Parse TYPE into propertized string.
PS is a list of tag IDs."
  (let* ((tag (plist-get type :tag)))
    (if tag
        (lean4-info-parse-tag tag ps)
      (lean4-info-parse-expr type ps))))

(defun lean4-info-parse-tag (tag ps)
  "Parse TAG into propertized string.
PS is a list of tag IDs."
  (let* ((tag0 (aref tag 0))
         (info (plist-get tag0 :info))
         (p (plist-get info :p))
         (tag1 (aref tag 1)))
    (lean4-info--mark-diff (lean4-info-parse-expr tag1 (cons p ps))
                           (plist-get tag0 :diffStatus))))

(defun lean4-info-parse-expr (expr &optional ps)
  "Parse EXPR into propertized string.
PS is a list of tag IDs."
  (pcase (car expr)
    (:text (if ps
               (propertize (cadr expr) 'lean4-p ps)
             (copy-sequence (cadr expr))))
    (:append (mapconcat (lambda (item) (lean4-info-parse-expr item ps))
                        (cadr expr)))
    (:tag (lean4-info-parse-tag (cadr expr) ps))
    (_ "")))

(defvar lean4-info--source-buffer nil
  "The Lean buffer whose goals the info buffer last showed.")

(defun lean4-info-buffer-refresh ()
  "Refresh the *Lean Goal* buffer."
  (let* ((server (eglot-current-server))
         (buf (current-buffer))
         (goals :none)
         (term-goal :none)
         (handle-response
          (lambda ()
            (when (and (not (eq goals :none))
                       (not (eq term-goal :none))
                       (buffer-live-p buf))
              (with-current-buffer buf
                (setq lean4-info--goals goals)
                (setq lean4-info--term-goal term-goal)
                (lean4-info-buffer-redisplay))))))
    (when (and server (lean4-info-buffer-active lean4-info-buffer-name))
      (setq lean4-info--source-buffer buf)
      (if lean4-info-plain
          (progn
            (jsonrpc-async-request
             server :$/lean/plainGoal (eglot--TextDocumentPositionParams)
             :success-fn (lambda (result)
                           (setq goals (cl-getf result :goals))
                           (funcall handle-response)))
            (jsonrpc-async-request
             server :$/lean/plainTermGoal (eglot--TextDocumentPositionParams)
             :success-fn (lambda (result)
                           (setq term-goal (cl-getf result :goal))
                           (funcall handle-response))))
        ;; It might be more elegant to do the following once, when we
        ;; switch to a lean buffer, but putting it here seems more
        ;; robust.
        (if (not (lean4--rpc-connect)) ;; sets the variables lean4--rpc-*
            ;; Another refresh is connecting: try again once it's done.
            (run-with-timer 0.1 nil (lambda ()
                                      (when (buffer-live-p buf)
                                        (with-current-buffer buf
                                          (lean4-info-buffer-refresh)))))
        (jsonrpc-async-request
         server :$/lean/rpc/call
         `(:method "Lean.Widget.getInteractiveGoals"
                   :sessionId ,lean4--rpc-sessionId
                   :textDocument ,lean4--rpc-textDocument
                   :position ,lean4--rpc-position
                   :params (:textDocument ,lean4--rpc-textDocument
                                          :position ,lean4--rpc-position))
         :error-fn (lean4--rpc-error-handler buf)
         :success-fn
         (lambda (result)
           (setq goals (when result
                         (vconcat (mapcar #'lean4-info-parse-goal
                                          (cl-getf result :goals)))))
           (funcall handle-response)))
        (jsonrpc-async-request
         server :$/lean/rpc/call
         `(:method "Lean.Widget.getInteractiveTermGoal"
                   :sessionId ,lean4--rpc-sessionId
                   :textDocument ,lean4--rpc-textDocument
                   :position ,lean4--rpc-position
                   :params (:textDocument ,lean4--rpc-textDocument
                                          :position ,lean4--rpc-position))
         :error-fn (lean4--rpc-error-handler buf)
         :success-fn
         (lambda (result)
           (setq term-goal (when result (lean4-info-parse-goal result)))
           (funcall handle-response))))))))

(defun lean4-toggle-info ()
  "Show infos at the current point."
  (interactive)
  (lean4-toggle-info-buffer lean4-info-buffer-name)
  (lean4-info-buffer-refresh))

(defconst lean4-info--filters
  '(("instances" . lean4-info-hide-instances)
    ("types" . lean4-info-hide-types)
    ("let values" . lean4-info-hide-let-values)
    ("inaccessible names" . lean4-info-hide-inaccessible)
    ("diffs (show)" . lean4-info-show-diffs))
  "Goal display options toggled by `lean4-info-toggle-filter'.")

(defun lean4-info-toggle-filter (option)
  "Toggle the goal display OPTION and redraw the goals.
Interactively, choose among hiding instances, types, `let' values
and inaccessible hypotheses, and showing goal diffs."
  (interactive
   (let ((choices (mapcar (lambda (f)
                            (cons (format "%s [%s]" (car f)
                                          (if (symbol-value (cdr f)) "on" "off"))
                                  (cdr f)))
                          lean4-info--filters)))
     (list (cdr (assoc (completing-read "Toggle: " choices nil t) choices)))))
  (set option (not (symbol-value option)))
  (message "%s: %s" option (if (symbol-value option) "on" "off"))
  (lean4-info-rerender))

(defun lean4-info-rerender ()
  "Fetch and redraw the goals for the Lean buffer last shown."
  (interactive)
  (when (buffer-live-p lean4-info--source-buffer)
    (with-current-buffer lean4-info--source-buffer
      (lean4-info-buffer-refresh))))

;;;; Go to definition from the goal buffer

(defun lean4-info-xref-backend ()
  "Xref backend for subterms of widget goals in the info buffer."
  (when (and (get-text-property (point) 'lean4-p) lean4--rpc-server)
    'lean4-info))

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql lean4-info)))
  "Return the goal subterm at point, carrying its widget tags."
  (when-let* ((ps (get-text-property (point) 'lean4-p)))
    (propertize (or (thing-at-point 'symbol t) "term") 'lean4-p ps)))

(defun lean4-info--location-to-xref (summary link)
  "Return an xref for the LSP LocationLink LINK, described by SUMMARY."
  (let* ((uri (plist-get link :targetUri))
         (range (or (plist-get link :targetSelectionRange)
                    (plist-get link :targetRange)))
         (start (plist-get range :start)))
    (lean4-adopt-file (eglot-uri-to-path uri) lean4--rpc-server)
    (xref-make summary
               (xref-make-file-location (eglot-uri-to-path uri)
                                        (1+ (plist-get start :line))
                                        (plist-get start :character)))))

(defun lean4-info--goto-locations (kind ps)
  "Ask the server where the subterm tagged PS is defined.
KIND is \"definition\" or \"type\".  Return a list of LocationLinks."
  (append
   (jsonrpc-request lean4--rpc-server :$/lean/rpc/call
                    `(:method "Lean.Widget.getGoToLocation"
                              :sessionId ,lean4--rpc-sessionId
                              :textDocument ,lean4--rpc-textDocument
                              :position ,lean4--rpc-position
                              :params (:kind ,kind :info (:p ,(car ps)))))
   nil))

(cl-defmethod xref-backend-definitions ((_backend (eql lean4-info)) identifier)
  "Return where the goal subterm IDENTIFIER is defined."
  (let ((ps (get-text-property 0 'lean4-p identifier)))
    (mapcar (lambda (link) (lean4-info--location-to-xref identifier link))
            (lean4-info--goto-locations "definition" ps))))

(cl-defmethod xref-backend-identifier-completion-table ((_backend (eql lean4-info)))
  "Goal subterms cannot be completed by name."
  nil)

(defun lean4-info-goto-type-definition ()
  "Jump to the definition of the type of the goal subterm at point."
  (interactive)
  (let ((ps (or (get-text-property (point) 'lean4-p)
                (user-error "No goal subterm at point"))))
    (if-let* ((links (lean4-info--goto-locations "type" ps)))
        (xref-pop-to-location
         (lean4-info--location-to-xref (or (thing-at-point 'symbol t) "type")
                                       (car links)))
      (user-error "No type definition found"))))

(defun lean4-info--widget-region (&optional pos)
  "Return the region of the widget at POS.
POS defaults to the current point."
  (unless pos (setq pos (point)))
  (let ((ps (get-text-property pos 'lean4-p)))
    (when ps
      (let ((p (car ps))
            (start (point-min))
            (end (point-max)))
        (while (and start
                    (< start (point-max))
                    (not (member p (get-text-property start 'lean4-p))))
          (setq start (next-single-property-change start 'lean4-p nil (point-max))))
        (while (and end
                    (> end (point-min))
                    (not (member p (get-text-property end 'lean4-p))))
          (setq end (previous-single-property-change end 'lean4-p nil (point-min))))
        (setq end (next-single-property-change end 'lean4-p nil (point-max)))
        (cons start end)))))

(defun lean4-info-eldoc-function (cb)
  "Eldoc function for info buffer.
CB is the callback function provided by Eldoc."
  (unless lean4-info-plain
    (let* ((pos (point))
           (p (car (get-text-property pos 'lean4-p))))
      (let* ((region (lean4-info--widget-region pos))
             (min (car region))
             (max (cdr region)))
        (when (and min max)
          (pulse-momentary-highlight-region min max)))
      (when (and lean4--rpc-server p)
        (jsonrpc-async-request
         lean4--rpc-server :$/lean/rpc/call
         `(:method "Lean.Widget.InteractiveDiagnostics.infoToInteractive"
                   :sessionId ,lean4--rpc-sessionId
                   :textDocument ,lean4--rpc-textDocument
                   :position ,lean4--rpc-position
                   :params (:p ,p))
         :success-fn
         (lambda (result)
           (let* ((doc (plist-get result :doc))
                  (type (lean4-info-parse-type (plist-get result :type)
                                               nil))
                  (expr (lean4-info-parse-expr (plist-get result :exprExplicit)))
                  (expr-type (and type expr (concat expr " : " type)))
                  (sep (when (and expr-type doc)
                         "\n")))
             (funcall cb
                      (concat expr-type sep doc)
                      :echo (concat expr-type sep
                                    (when doc
                                      (substring doc 0 (string-match-p "\n" doc))))))))))))

(provide 'lean4-info)
;;; lean4-info.el ends here
