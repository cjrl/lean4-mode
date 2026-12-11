;;; lean4-abbrev.el --- VS Code style Unicode abbreviations for Lean 4 -*- lexical-binding: t -*-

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

;; `lean4-abbrev-mode' turns abbreviations such as \alpha into α as you
;; type, the way the VS Code extension does, using the same table
;; (data/abbreviations.json):
;;
;; - An abbreviation is replaced as soon as it is complete and cannot be
;;   the start of a longer one: \alpha becomes α on the final "a".
;; - An ambiguous one (\to could still become \to_s) is replaced when you
;;   type a character that cannot continue it (space, punctuation, ...),
;;   which is kept, or when you move away or leave evil's insert state.
;; - \\ gives a literal backslash.  Nothing is converted inside strings.
;;
;; Unlike the Quail input method, this works from `post-self-insert-hook'
;; and never touches `input-method-function', so it coexists with evil,
;; key-chord (e.g. "jk" to escape), company and yasnippet.  Completion
;; of \... prefixes is offered through `completion-at-point' (and hence
;; company-capf, corfu, ...), annotated with the resulting symbol.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'lean4-settings)

(defvar lean4-input-user-translations)

(defvar lean4-abbrev--table nil
  "Hash table from abbreviation (without leader) to its expansion.")

(defvar lean4-abbrev--completion-candidates nil
  "Cached list of \"\\abbrev\" completion candidates.")

(defun lean4-abbrev-reload ()
  "Forget the loaded abbreviations so they are read again on next use."
  (interactive)
  (setq lean4-abbrev--table nil
        lean4-abbrev--completion-candidates nil))

(defgroup lean4-abbrev nil
  "Unicode abbreviations for Lean 4."
  :group 'lean4)

(defcustom lean4-abbrev-leader ?\\
  "Character that starts an abbreviation."
  :type 'character)

(defcustom lean4-abbrev-eager t
  "When non-nil, replace an abbreviation as soon as it is unambiguous.
When nil, abbreviations are only replaced when a character that cannot
continue them is typed, or point moves away."
  :type 'boolean)

(defcustom lean4-abbrev-pair-abbreviations
  '(("<>" . "⟨$CURSOR⟩")
    ("<<>>" . "⟪$CURSOR⟫")
    ("[[]]" . "⟦$CURSOR⟧")
    ("norm" . "‖$CURSOR‖")
    ("ceil" . "⌈$CURSOR⌉")
    ("floor" . "⌊$CURSOR⌋"))
  "Abbreviations that insert a pair of delimiters around point.
Each element is (ABBREVIATION . EXPANSION); \"$CURSOR\" in EXPANSION
marks where point goes.  See also `lean4-abbrev-user-abbreviations'."
  :type '(alist :key-type string :value-type string)
  :set (lambda (sym val)
         (set-default sym val)
         (lean4-abbrev-reload)))

(defcustom lean4-abbrev-user-abbreviations nil
  "Extra abbreviations, as an alist of (ABBREVIATION . EXPANSION) strings.
ABBREVIATION is written without the leader, e.g. (\"qed\" . \"∎\").
\"$CURSOR\" in EXPANSION marks where point goes, e.g.
\(\"<\" . \"⟨$CURSOR⟩\").  These take precedence over the built-in table."
  :type '(alist :key-type string :value-type string)
  :set (lambda (sym val)
         (set-default sym val)
         (lean4-abbrev-reload)))

(defface lean4-abbrev-pending-face
  '((t :underline t))
  "Face for an abbreviation that is being typed.")

;;;; The abbreviation table

(defvar lean4-abbrev--prefixes nil
  "Hash table whose keys are all prefixes of abbreviations.
The value is t if the prefix is the proper prefix of a longer one.")

(defvar lean4-abbrev--reverse nil
  "Hash table from expansion to the list of its abbreviations.")

(defun lean4-abbrev--data-file ()
  "Return the path of abbreviations.json."
  (expand-file-name "data/abbreviations.json"
                    (file-name-directory
                     (or (locate-library "lean4-abbrev") load-file-name
                         buffer-file-name))))

(defun lean4-abbrev--read-json (file)
  "Return the abbreviations in FILE as an alist of strings."
  (with-temp-buffer
    (insert-file-contents file)
    (let (result)
      (maphash (lambda (k v) (push (cons k v) result)) (json-parse-buffer))
      result)))

(defun lean4-abbrev--display (expansion)
  "Return EXPANSION as it will appear, without the cursor marker."
  (string-replace "$CURSOR" "" expansion))

(defun lean4-abbrev--add (abbrev expansion)
  "Register ABBREV for EXPANSION in the lookup tables."
  (puthash abbrev expansion lean4-abbrev--table)
  (push abbrev (gethash (lean4-abbrev--display expansion) lean4-abbrev--reverse))
  (dotimes (i (length abbrev))
    (let ((prefix (substring abbrev 0 (1+ i))))
      (when (< (1+ i) (length abbrev))
        (puthash prefix t lean4-abbrev--prefixes))
      (unless (gethash prefix lean4-abbrev--prefixes)
        (puthash prefix nil lean4-abbrev--prefixes)))))

(defun lean4-abbrev--ensure-table ()
  "Load the abbreviation table if needed."
  (unless lean4-abbrev--table
    (setq lean4-abbrev--table (make-hash-table :test #'equal :size 2048)
          lean4-abbrev--prefixes (make-hash-table :test #'equal :size 8192)
          lean4-abbrev--reverse (make-hash-table :test #'equal :size 2048))
    (dolist (pair (lean4-abbrev--read-json (lean4-abbrev--data-file)))
      ;; Entries with a cursor position need snippet support; skip them.
      (unless (string-search "$CURSOR" (cdr pair))
        (lean4-abbrev--add (car pair) (cdr pair))))
    (dolist (pair (bound-and-true-p lean4-input-user-translations))
      (when-let* ((first (car (append (cdr pair) nil))))
        (lean4-abbrev--add (car pair) first)))
    (dolist (pair (append lean4-abbrev-pair-abbreviations
                          lean4-abbrev-user-abbreviations))
      (lean4-abbrev--add (car pair) (cdr pair)))
    (maphash (lambda (k v) (puthash k (sort v (lambda (a b) (< (length a) (length b)))) lean4-abbrev--reverse))
             lean4-abbrev--reverse))
  lean4-abbrev--table)

(defun lean4-abbrev-expansion (abbrev)
  "Return the expansion of ABBREV (written without the leader), or nil."
  (gethash abbrev (lean4-abbrev--ensure-table)))

(defun lean4-abbrev--prefix-p (text)
  "Return non-nil if TEXT is a prefix of (or equal to) some abbreviation."
  (lean4-abbrev--ensure-table)
  (let ((v (gethash text lean4-abbrev--prefixes 'absent)))
    (not (eq v 'absent))))

(defun lean4-abbrev--extendable-p (text)
  "Return non-nil if TEXT is the beginning of a longer abbreviation."
  (lean4-abbrev--ensure-table)
  (eq (gethash text lean4-abbrev--prefixes) t))

;;;; Tracking the abbreviation being typed

(defvar-local lean4-abbrev--start nil
  "Marker at the leader of the abbreviation being typed, or nil.")

(defvar-local lean4-abbrev--end nil
  "Marker at the end of the abbreviation being typed.")

(defvar-local lean4-abbrev--overlay nil
  "Overlay underlining the abbreviation being typed.")

(defun lean4-abbrev--active-p ()
  "Return non-nil if an abbreviation is being typed in this buffer."
  (and lean4-abbrev--start (marker-buffer lean4-abbrev--start)))

(defun lean4-abbrev--text ()
  "Return the abbreviation typed so far, without the leader."
  (buffer-substring-no-properties (1+ lean4-abbrev--start) lean4-abbrev--end))

(defun lean4-abbrev--valid-p ()
  "Return non-nil if the tracked abbreviation is still intact."
  (and (lean4-abbrev--active-p)
       (<= (1+ lean4-abbrev--start) lean4-abbrev--end)
       (eq (char-after lean4-abbrev--start) lean4-abbrev-leader)))

(defun lean4-abbrev--begin (pos)
  "Start tracking an abbreviation whose leader is at POS."
  (lean4-abbrev--cancel)
  (setq lean4-abbrev--start (copy-marker pos)
        lean4-abbrev--end (copy-marker (1+ pos) t)
        lean4-abbrev--overlay (make-overlay pos (1+ pos) nil nil t))
  (overlay-put lean4-abbrev--overlay 'face 'lean4-abbrev-pending-face))

(defun lean4-abbrev--cancel ()
  "Stop tracking the current abbreviation, leaving the text as it is."
  (when lean4-abbrev--overlay (delete-overlay lean4-abbrev--overlay))
  (when lean4-abbrev--start (set-marker lean4-abbrev--start nil))
  (when lean4-abbrev--end (set-marker lean4-abbrev--end nil))
  (setq lean4-abbrev--start nil lean4-abbrev--end nil lean4-abbrev--overlay nil))

(defun lean4-abbrev--replace (length &optional carry)
  "Replace the leader and the first LENGTH typed characters by their expansion.
If the expansion contains \"$CURSOR\", point goes there, and the CARRY
characters typed right after the abbreviation (the one that ended it)
move inside, so \\<x gives ⟨x⟩.  Stop tracking.  Return non-nil if a
replacement was made."
  (let* ((start (marker-position lean4-abbrev--start))
         (region-end (+ start 1 length))
         (abbrev (buffer-substring-no-properties (1+ start) region-end))
         (expansion (lean4-abbrev-expansion abbrev)))
    (lean4-abbrev--cancel)
    (when expansion
      (let* ((pt (point))
             (cursor (string-search "$CURSOR" expansion))
             (text (lean4-abbrev--display expansion))
             (carry (or carry 0))
             ;; Only place point in the pair if it is right at the end
             ;; of what was typed (not if the user moved elsewhere).
             (at-end (= pt (+ region-end carry)))
             (carried (when (and cursor at-end (> carry 0))
                        (buffer-substring region-end (+ region-end carry))))
             (removed-end (if carried (+ region-end carry) region-end))
             (new-end (+ start (length text))))
        (delete-region start removed-end)
        (goto-char start)
        (insert text)
        (cond ((and cursor at-end)
               (goto-char (+ start cursor))
               (when carried (insert carried)))
              ((<= pt start) (goto-char pt))
              ((>= pt region-end) (goto-char (+ pt (- new-end region-end))))
              (t (goto-char new-end))))
      t)))

(defun lean4-abbrev-finish ()
  "Replace the abbreviation being typed if it is complete, then stop tracking."
  (interactive)
  (when (lean4-abbrev--active-p)
    (if (and (lean4-abbrev--valid-p)
             (lean4-abbrev-expansion (lean4-abbrev--text)))
        (lean4-abbrev--replace (length (lean4-abbrev--text)))
      (lean4-abbrev--cancel))))

(defun lean4-abbrev--in-string-p (pos)
  "Return non-nil if POS is inside a string literal."
  (save-excursion (nth 3 (syntax-ppss pos))))

(defun lean4-abbrev--post-self-insert ()
  "Track and replace abbreviations as characters are typed."
  (let ((char (char-before)))
    (cond
     ((not (lean4-abbrev--active-p))
      (when (and (eq char lean4-abbrev-leader)
                 (not (lean4-abbrev--in-string-p (1- (point)))))
        (lean4-abbrev--begin (1- (point)))))
     ((not (and (lean4-abbrev--valid-p) (= (point) lean4-abbrev--end)))
      ;; Typed somewhere else: settle the old abbreviation first.
      (lean4-abbrev-finish))
     (t
      (let ((text (lean4-abbrev--text)))
        (move-overlay lean4-abbrev--overlay lean4-abbrev--start lean4-abbrev--end)
        (cond
         ((lean4-abbrev--prefix-p text)
          (when (and lean4-abbrev-eager
                     (lean4-abbrev-expansion text)
                     (not (lean4-abbrev--extendable-p text)))
            (lean4-abbrev--replace (length text))))
         (t
          ;; CHAR cannot continue the abbreviation: replace what came
          ;; before it, if that was complete, and keep CHAR.
          (let ((before (substring text 0 -1)))
            (if (lean4-abbrev-expansion before)
                (lean4-abbrev--replace (length before) 1)
              (lean4-abbrev--cancel)))
          (when (eq char lean4-abbrev-leader)
            (lean4-abbrev--begin (1- (point)))))))))))

(defun lean4-abbrev--post-command ()
  "Settle the abbreviation if point left it or it was edited away."
  (when (lean4-abbrev--active-p)
    (cond
     ((not (lean4-abbrev--valid-p)) (lean4-abbrev--cancel))
     ((or (<= (point) lean4-abbrev--start) (> (point) lean4-abbrev--end))
      (lean4-abbrev-finish)))))

;;;; Completion

(defun lean4-abbrev--candidates ()
  "Return all abbreviations, with the leader, as completion candidates."
  (or lean4-abbrev--completion-candidates
      (let ((leader (string lean4-abbrev-leader)) result)
        (maphash (lambda (k _) (push (concat leader k) result))
                 (lean4-abbrev--ensure-table))
        (setq lean4-abbrev--completion-candidates result))))

(defun lean4-abbrev-completion-at-point ()
  "Complete the \\abbreviation before point, showing each expansion."
  (let ((start (cond ((lean4-abbrev--valid-p) (marker-position lean4-abbrev--start))
                     ((save-excursion
                        (and (re-search-backward
                              (concat (regexp-quote (string lean4-abbrev-leader))
                                      "[^ \t\n" (regexp-quote (string lean4-abbrev-leader)) "]*\\=")
                              (line-beginning-position) t)
                             (point)))))))
    (when start
      (list start (point)
            (completion-table-dynamic (lambda (_) (lean4-abbrev--candidates)))
            :annotation-function
            (lambda (cand)
              (concat " " (lean4-abbrev--display (lean4-abbrev-expansion (substring cand 1)))))
            :company-kind (lambda (_) 'text)
            :exclusive 'no
            :exit-function
            (lambda (cand status)
              (when (memq status '(finished sole exact))
                (unless (lean4-abbrev--active-p)
                  (lean4-abbrev--begin (- (point) (length cand))))
                (lean4-abbrev-finish)))))))

;;;; Describing symbols

(defun lean4-abbrev-abbreviations-for (string)
  "Return the abbreviations that produce STRING, shortest first."
  (lean4-abbrev--ensure-table)
  (gethash string lean4-abbrev--reverse))

(defun lean4-describe-char (&optional pos)
  "Show how to type the character at POS (default: at or before point)."
  (interactive)
  (let* ((pos (or pos (if (and (eolp) (not (bolp))) (1- (point)) (point))))
         (char (buffer-substring-no-properties pos (min (1+ pos) (point-max))))
         (abbrevs (lean4-abbrev-abbreviations-for char)))
    (if abbrevs
        (message "Type %s with %s" char
                 (mapconcat (lambda (a) (concat (string lean4-abbrev-leader) a))
                            (seq-take abbrevs 6) ", "))
      (message "No abbreviation for %S" char))))

;;;; Minor mode

(declare-function evil-insert-state-p "evil-states")

;;;###autoload
(define-minor-mode lean4-abbrev-mode
  "Replace \\abbreviations such as \\alpha with Unicode symbols as you type.
See the commentary of lean4-abbrev.el for the rules."
  :lighter nil
  (if lean4-abbrev-mode
      (progn
        (lean4-abbrev--ensure-table)
        (add-hook 'post-self-insert-hook #'lean4-abbrev--post-self-insert nil t)
        (add-hook 'post-command-hook #'lean4-abbrev--post-command nil t)
        (add-hook 'evil-insert-state-exit-hook #'lean4-abbrev-finish nil t)
        (add-hook 'completion-at-point-functions #'lean4-abbrev-completion-at-point -50 t))
    (lean4-abbrev-finish)
    (remove-hook 'post-self-insert-hook #'lean4-abbrev--post-self-insert t)
    (remove-hook 'post-command-hook #'lean4-abbrev--post-command t)
    (remove-hook 'evil-insert-state-exit-hook #'lean4-abbrev-finish t)
    (remove-hook 'completion-at-point-functions #'lean4-abbrev-completion-at-point t)))

(provide 'lean4-abbrev)
;;; lean4-abbrev.el ends here
