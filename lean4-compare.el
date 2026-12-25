;;; lean4-compare.el --- Compare two proof states -*- lexical-binding: t -*-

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

;; `lean4-compare-goals' pins the goals at point.  From then on a buffer
;; shows how the goals at the cursor differ from them, wherever it moves:
;; hypotheses and targets that are gone, new ones, and, in those that
;; changed, the words that did.  The same command again ends it.
;;
;; Lean's own highlighting, in the infoview, compares with the step just
;; before; this compares any two places, such as the start and the end of
;; a long `simp', or two branches of a proof.

;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'jsonrpc)
(require 'lean4-settings)
(require 'lean4-syntax)

(declare-function lean4-info--fontify-string "lean4-info")

(defconst lean4-compare-buffer-name "*Lean Compare*")

(defface lean4-compare-pin '((t :inherit highlight))
  "Face for the place whose goals others are compared with."
  :group 'lean4)

(defface lean4-compare-removed '((t :inherit diff-removed :extend t))
  "Face for hypotheses and targets that are gone."
  :group 'lean4)

(defface lean4-compare-added '((t :inherit diff-added :extend t))
  "Face for hypotheses and targets that are new."
  :group 'lean4)

(defface lean4-compare-removed-word '((t :inherit diff-refine-removed))
  "Face for the parts of a hypothesis or target that changed, before."
  :group 'lean4)

(defface lean4-compare-added-word '((t :inherit diff-refine-added))
  "Face for the parts of a hypothesis or target that changed, after."
  :group 'lean4)

(defvar lean4-compare--pin nil
  "Overlay at the place whose goals others are compared with, or nil.")

(defvar lean4-compare--request 0
  "Number of the last comparison asked for, to drop answers to older ones.")

;;;; Comparing

(defun lean4-compare--lcs (a b)
  "Compare the vectors A and B by a longest common subsequence.
Return a list of (OP . ELEMENT) in order, OP being `=', `-' (only in A)
or `+' (only in B).  Where A and B differ, what A has comes first."
  (let* ((n (length a)) (m (length b))
         (start 0) (end 0)
         result)
    ;; Most of two goals is the same: leave out both ends.
    (while (and (< start n) (< start m) (equal (aref a start) (aref b start)))
      (cl-incf start))
    (while (and (< end (- n start)) (< end (- m start))
                (equal (aref a (- n end 1)) (aref b (- m end 1))))
      (cl-incf end))
    (let* ((rows (- n start end)) (columns (- m start end))
           ;; lengths[i][j]: of what A from i and B from j have in common.
           (lengths (make-vector (1+ rows) nil))
           (i 0) (j 0))
      (dotimes (k (1+ rows)) (aset lengths k (make-vector (1+ columns) 0)))
      (cl-loop for i from (1- rows) downto 0 do
               (cl-loop for j from (1- columns) downto 0 do
                        (aset (aref lengths i) j
                              (if (equal (aref a (+ start i)) (aref b (+ start j)))
                                  (1+ (aref (aref lengths (1+ i)) (1+ j)))
                                (max (aref (aref lengths (1+ i)) j)
                                     (aref (aref lengths i) (1+ j)))))))
      (dotimes (k start) (push (cons '= (aref a k)) result))
      (while (or (< i rows) (< j columns))
        (cond ((and (< i rows) (< j columns)
                    (equal (aref a (+ start i)) (aref b (+ start j))))
               (push (cons '= (aref a (+ start i))) result)
               (cl-incf i) (cl-incf j))
              ((and (< i rows)
                    (or (= j columns)
                        (>= (aref (aref lengths (1+ i)) j)
                            (aref (aref lengths i) (1+ j)))))
               (push (cons '- (aref a (+ start i))) result)
               (cl-incf i))
              (t (push (cons '+ (aref b (+ start j))) result)
                 (cl-incf j))))
      (dotimes (k end) (push (cons '= (aref a (+ (- n end) k))) result)))
    (nreverse result)))

(defun lean4-compare--entries (goal)
  "Split the text of GOAL into its case, hypotheses and target.
A hypothesis or target continued on indented lines is one entry."
  (let (entries)
    (dolist (line (split-string goal "\n" t))
      (if (and entries (string-match-p "\\`[ \t]" line))
          (setcar entries (concat (car entries) "\n" line))
        (push line entries)))
    (nreverse entries)))

(defun lean4-compare--name (entry)
  "Return what makes ENTRY the same one in another goal: its names, or ⊢."
  (cond ((string-prefix-p "⊢" entry) "⊢")
        ((string-prefix-p "case " entry) "case")
        ((string-match "\\`[^:\n]*? :" entry) (match-string 0 entry))
        (t entry)))

(defun lean4-compare--words (string)
  "Split STRING into a vector of words, blanks and symbols."
  (let ((pos 0) words)
    (while (string-match "[[:alnum:]_.'₀-₉✝]+\\|[ \t\n]+\\|[^[:alnum:]_ \t\n]" string pos)
      (push (match-string 0 string) words)
      (setq pos (match-end 0)))
    (vconcat (nreverse words))))

(defun lean4-compare--refine (before after)
  "Mark the words that differ between the entries BEFORE and AFTER.
Return the two as a cons of strings."
  (let ((ops (lean4-compare--lcs (lean4-compare--words before) (lean4-compare--words after))))
    (cl-flet ((side (op face)
                (mapconcat (pcase-lambda (`(,o . ,word))
                             (cond ((eq o '=) word)
                                   ((eq o op) (propertize word 'lean4-compare face))
                                   (t "")))
                           ops "")))
      (cons (side '- 'lean4-compare-removed-word)
            (side '+ 'lean4-compare-added-word)))))

(defun lean4-compare--goal (before after)
  "Compare the goals BEFORE and AFTER, strings, or nil for none.
Return a list of (OP . ENTRY), as `lean4-compare--lcs' does, with a
changed entry's old and new versions together and their words marked."
  (let* ((ops (lean4-compare--lcs (vconcat (and before (lean4-compare--entries before)))
                                  (vconcat (and after (lean4-compare--entries after)))))
         (added (cl-loop for op in ops when (eq (car op) '+) collect op))
         paired result)
    (dolist (op ops)
      (pcase (car op)
        ('- (let ((new (cl-find-if (lambda (new)
                                     (and (not (memq new paired))
                                          (equal (lean4-compare--name (cdr new))
                                                 (lean4-compare--name (cdr op)))))
                                   added)))
              (if (null new)
                  (push op result)
                (push new paired)
                (pcase-let ((`(,old . ,new) (lean4-compare--refine (cdr op) (cdr new))))
                  (push (cons '- old) result)
                  (push (cons '+ new) result)))))
        ('+ (unless (memq op paired) (push op result)))
        (_ (push op result))))
    (nreverse result)))

(defun lean4-compare--match-goals (before after)
  "Pair the goals BEFORE with the goals AFTER, lists of strings.
Return a list of (OLD . NEW), either of which can be nil.  Goals that are
the same go together first, then those of the same case, then the rest
in order."
  (let ((rest (copy-sequence before)) pairs)
    (cl-flet ((claim (test)
                (setq pairs
                      (mapcar (lambda (pair)
                                (let ((old (and (null (car pair))
                                                (cl-find-if (lambda (old) (funcall test old (cdr pair)))
                                                            rest))))
                                  (when old (setq rest (delq old rest)))
                                  (if old (cons old (cdr pair)) pair)))
                              pairs)))
              (case-of (goal) (and (string-match "\\`case .*" goal) (match-string 0 goal))))
      (setq pairs (mapcar (lambda (new) (cons nil new)) after))
      (claim #'equal)
      (claim (lambda (old new) (and (case-of new) (equal (case-of old) (case-of new)))))
      (claim (lambda (_old _new) t)))
    (append pairs (mapcar #'list rest))))

;;;; Showing

(defvar lean4-compare-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "q") #'lean4-compare-stop)
    map)
  "Keymap of the comparison of two proof states.")

(define-derived-mode lean4-compare-mode special-mode "Lean-Compare"
  "Shows how the goals at the cursor differ from pinned ones.
\\{lean4-compare-mode-map}"
  :group 'lean4
  :syntax-table lean4-syntax-table
  (setq truncate-lines nil)
  (setq-local revert-buffer-function (lambda (&rest _) (lean4-compare-refresh))))

(defun lean4-compare--insert-entry (op entry)
  "Insert ENTRY, marked as OP says."
  (let ((beg (point)))
    (insert (pcase op ('- "- ") ('+ "+ ") (_ "  "))
            ;; Keep continued lines under their first.
            (replace-regexp-in-string "\n" "\n  " (lean4-info--fontify-string entry) t t)
            "\n")
    (let ((pos beg))
      (while (setq pos (text-property-not-all pos (point) 'lean4-compare nil))
        (let ((end (next-single-property-change pos 'lean4-compare nil (point))))
          (add-face-text-property pos end (get-text-property pos 'lean4-compare))
          (setq pos end))))
    (pcase op
      ('- (add-face-text-property beg (point) 'lean4-compare-removed t))
      ('+ (add-face-text-property beg (point) 'lean4-compare-added t)))))

(defun lean4-compare--show (before after place)
  "Show how the goals AFTER differ from the pinned goals BEFORE.
Both are lists of strings, or `none' where there is no proof.  PLACE
describes the pinned place."
  (with-current-buffer (get-buffer-create lean4-compare-buffer-name)
    (unless (derived-mode-p 'lean4-compare-mode) (lean4-compare-mode))
    (setq header-line-format
          (list " " (propertize "-" 'face 'lean4-compare-removed) " " place "   "
                (propertize "+" 'face 'lean4-compare-added) " at the cursor"))
    (let ((inhibit-read-only t)
          (window (get-buffer-window nil t))
          (line (line-number-at-pos)))
      (erase-buffer)
      (cond
       ((eq before 'none) (insert "No goals at the pinned place.\n"))
       ((eq after 'none) (insert "No goals at the cursor.\n"))
       ((and (null before) (null after)) (insert "No goals left at either place.\n"))
       (t
        (when (equal before after) (insert "The goals are the same.\n\n"))
        (when (null after) (insert "No goals left at the cursor.\n\n"))
        (when (null before) (insert "No goals left at the pinned place.\n\n"))
        (let ((n 0) (total (max (length before) (length after))))
          (pcase-dolist (`(,old . ,new) (lean4-compare--match-goals before after))
            (cl-incf n)
            (when (> total 1)
              (insert (propertize (format "Goal %d%s\n" n
                                          (cond ((null old) " (new)") ((null new) " (gone)") (t "")))
                                  'face 'bold)))
            (pcase-dolist (`(,op . ,entry) (lean4-compare--goal old new))
              (lean4-compare--insert-entry op entry))
            (insert "\n")))))
      (goto-char (point-min))
      (forward-line (1- line))
      (when window (set-window-point window (point))))))

;;;; Following the cursor

(defun lean4-compare--pinned-p ()
  "Return non-nil if goals are pinned and their buffer still lives."
  (and lean4-compare--pin (overlay-buffer lean4-compare--pin) t))

(defun lean4-compare--ask (buffer position then)
  "Call THEN with the goals at POSITION in BUFFER.
They are a list of strings, or `none' outside of proofs."
  (with-current-buffer buffer
    (when-let* ((server (eglot-current-server)))
      (jsonrpc-async-request
       server :$/lean/plainGoal
       (list :textDocument (eglot--TextDocumentIdentifier)
             :position (save-restriction (widen) (eglot--pos-to-lsp-position position)))
       :success-fn (lambda (result)
                     (funcall then (if result (append (plist-get result :goals) nil) 'none)))
       ;; The position went away with an edit: the next refresh asks again.
       :error-fn #'ignore))))

(defun lean4-compare--place ()
  "Describe where the goals are pinned."
  (let ((pin lean4-compare--pin))
    (with-current-buffer (overlay-buffer pin)
      (format "%s:%d" (buffer-name)
              (line-number-at-pos (overlay-start pin) t)))))

(defun lean4-compare-refresh ()
  "Compare the goals at point with the pinned ones again.
Outside of Lean buffers, or while the comparison isn't on screen, do
nothing."
  (interactive)
  (when (and (lean4-compare--pinned-p)
             (derived-mode-p 'lean4-mode)
             (eq (current-buffer) (window-buffer))
             (get-buffer-window lean4-compare-buffer-name t))
    (let* ((request (cl-incf lean4-compare--request))
           (point (point))
           (buffer (current-buffer))
           (pin lean4-compare--pin))
      ;; The pinned goals too: edits above can change them.
      (lean4-compare--ask
       (overlay-buffer pin) (overlay-start pin)
       (lambda (before)
         (when (and (= request lean4-compare--request) (buffer-live-p buffer))
           (lean4-compare--ask
            buffer (min point (with-current-buffer buffer (save-restriction (widen) (point-max))))
            (lambda (after)
              (when (and (= request lean4-compare--request) (lean4-compare--pinned-p))
                (lean4-compare--show before after (lean4-compare--place)))))))))))

(defun lean4-compare--unpin ()
  "Forget the pinned goals."
  (when lean4-compare--pin
    (delete-overlay lean4-compare--pin)
    (setq lean4-compare--pin nil))
  (cl-incf lean4-compare--request))

(defun lean4-compare-stop ()
  "Stop comparing goals, and close the comparison."
  (interactive)
  (lean4-compare--unpin)
  (when-let* ((window (get-buffer-window lean4-compare-buffer-name t)))
    (quit-window nil window))
  (message "Stopped comparing goals"))

;;;###autoload
(defun lean4-compare-goals (&optional again)
  "Pin the goals at point, and show how those at the cursor differ.
The comparison follows the cursor.  The same command ends it; with a
prefix argument (AGAIN), it pins the goals at point instead."
  (interactive "P")
  (if (and (lean4-compare--pinned-p) (not again)
           (get-buffer-window lean4-compare-buffer-name t))
      (lean4-compare-stop)
    (unless (and (derived-mode-p 'lean4-mode) (eglot-current-server))
      (user-error "No Lean server here"))
    (lean4-compare--unpin)
    (setq lean4-compare--pin
          (make-overlay (point) (min (point-max) (1+ (point)))))
    (overlay-put lean4-compare--pin 'face 'lean4-compare-pin)
    (overlay-put lean4-compare--pin 'help-echo "Goals are compared with those here")
    (with-current-buffer (get-buffer-create lean4-compare-buffer-name)
      (lean4-compare-mode))
    (display-buffer lean4-compare-buffer-name)
    (lean4-compare-refresh)
    (message "%s" (substitute-command-keys
                   "Goals pinned: move to compare, \\[lean4-compare-goals] to stop"))))

(declare-function evil-define-key* "evil-core")
(declare-function evil-set-initial-state "evil-core")

(with-eval-after-load 'evil
  (evil-set-initial-state 'lean4-compare-mode 'motion)
  (evil-define-key* '(normal motion) lean4-compare-mode-map
    (kbd "q") #'lean4-compare-stop))

(provide 'lean4-compare)
;;; lean4-compare.el ends here
