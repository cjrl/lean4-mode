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

(defcustom lean4-abbrev-elsewhere 'lean
  "Where abbreviations work outside Lean source buffers.
They apply in the minibuffer (search prompts, `query-replace', evil's
ex commands, ...) and in isearch (including evil's / and ?).
`lean' means: when started from a Lean buffer, the goal buffer, or a
buffer in one of `lean4-abbrev-lean-modes'.  t means everywhere, nil
nowhere."
  :type '(choice (const :tag "When started from Lean buffers" lean)
                 (const :tag "Everywhere" t)
                 (const :tag "Nowhere" nil)))

(defcustom lean4-abbrev-lean-modes '(lean4-mode lean4-info-mode lean4-find-results-mode)
  "Major modes whose minibuffer prompts and searches get abbreviations.
See `lean4-abbrev-elsewhere'."
  :type '(repeat symbol))

(defcustom lean4-abbrev-show-hint t
  "When non-nil, eldoc shows how to type the Unicode symbol at point.
The hint (e.g. \"∀  \\forall \\all\") is combined with other eldoc
sources such as the Lean server's hover, so it also appears in popups
like eldoc-box."
  :type 'boolean)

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
  ;; In a prompt, text inserted at the leader goes before it: ivy writes its
  ;; prompt anew, right before the input, after each key.  Elsewhere it is
  ;; part of the abbreviation, as when a completion replaces it.
  (let ((prompt (minibufferp)))
    (setq lean4-abbrev--start (copy-marker pos prompt)
          lean4-abbrev--end (copy-marker (1+ pos) t)
          lean4-abbrev--overlay (make-overlay pos (1+ pos) nil prompt t)))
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
  "Return non-nil if POS is inside a Lean string literal.
Only Lean buffers are checked: in a minibuffer, quotes are search
syntax, not strings."
  (and (derived-mode-p 'lean4-mode)
       (save-excursion (nth 3 (syntax-ppss pos)))))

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

;;;; Converting strings

(defun lean4-abbrev-convert-string (string &optional finish)
  "Return STRING with its \\abbreviations converted.
The rules are those for typing: a complete abbreviation followed by a
character that cannot continue it is replaced, as is (when
`lean4-abbrev-eager') an unambiguous one at the very end.  An
ambiguous abbreviation at the end is left for more input, unless
FINISH is non-nil.  For pairs, \"$CURSOR\" is dropped."
  (let ((len (length string)) (i 0) (parts nil))
    (while (< i len)
      (if (not (eq (aref string i) lean4-abbrev-leader))
          (progn (push (substring string i (1+ i)) parts)
                 (setq i (1+ i)))
        ;; Extend the abbreviation as far as it stays a valid prefix.
        (let ((k (1+ i)))
          (while (and (< k len)
                      (lean4-abbrev--prefix-p (substring string (1+ i) (1+ k))))
            (setq k (1+ k)))
          (let* ((text (substring string (1+ i) k))
                 (expansion (lean4-abbrev-expansion text)))
            (cond
             ((and (= k len) expansion
                   (or finish
                       (and lean4-abbrev-eager (not (lean4-abbrev--extendable-p text)))))
              (push (lean4-abbrev--display expansion) parts))
             ((= k len)
              (push (substring string i) parts))
             (expansion
              (push (lean4-abbrev--display expansion) parts))
             (t
              (push (substring string i k) parts)))
            (setq i k)))))
    (apply #'concat (nreverse parts))))

;;;; Minibuffer and isearch

(defvar isearch-string)
(defvar isearch-message)
(declare-function isearch-text-char-description "isearch")
(declare-function isearch-search-and-update "isearch")
(declare-function isearch-pop-state "isearch")
(defvar isearch-cmds)
(defvar isearch-success)

(defun lean4-abbrev--lean-context-p (&optional buffer)
  "Return non-nil if abbreviations apply to input started from BUFFER."
  (pcase lean4-abbrev-elsewhere
    ('t t)
    ('nil nil)
    (_ (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (or (apply #'derived-mode-p lean4-abbrev-lean-modes)
               (bound-and-true-p lean4-abbrev-mode)
               (equal (buffer-name) "*Lean Goal*")))))))

(defun lean4-abbrev--minibuffer-setup ()
  "Turn on `lean4-abbrev-mode' in a minibuffer opened from a Lean buffer."
  (when (lean4-abbrev--lean-context-p
         (window-buffer (minibuffer-selected-window)))
    (lean4-abbrev-mode 1)))

(defvar-local lean4-abbrev--isearch-active nil
  "Non-nil while an isearch with abbreviations runs in this buffer.")

(defun lean4-abbrev--isearch-setup ()
  "Enable abbreviations for an isearch started in a Lean buffer."
  (setq lean4-abbrev--isearch-active
        (lean4-abbrev--lean-context-p (current-buffer))))

(defun lean4-abbrev--isearch-process-search-string (orig string message)
  "Around advice for `isearch-process-search-string'.
Call ORIG with STRING and MESSAGE, unless appending STRING completes
an abbreviation in the search string.  In that case, rewind isearch
to its state before the abbreviation (as DEL would) and search for
the converted text from there, so the search resumes from the right
place even though the half-typed abbreviation matched nothing."
  (if (not lean4-abbrev--isearch-active)
      (funcall orig string message)
    (let* ((full (concat isearch-string string))
           (converted (lean4-abbrev-convert-string full)))
      (if (equal converted full)
          (funcall orig string message)
        (let ((keep (or (compare-strings isearch-string nil nil converted nil nil) 0)))
          ;; `compare-strings' returns t when equal, else ±(index+1).
          (setq keep (if (eq keep t) (length converted) (1- (abs keep))))
          (while (and (> (length isearch-string) keep) (cdr isearch-cmds))
            (isearch-pop-state))
          (if (string-prefix-p isearch-string converted)
              (let ((rest (substring converted (length isearch-string))))
                (funcall orig rest (mapconcat #'isearch-text-char-description rest "")))
            ;; The history did not line up (e.g. yanked text): set directly.
            (setq isearch-string converted
                  isearch-message (mapconcat #'isearch-text-char-description
                                             converted "")
                  isearch-success t)
            (isearch-search-and-update)))))))

;;;###autoload
(define-minor-mode lean4-abbrev-global-mode
  "Use Lean abbreviations in minibuffers and isearch.
Where exactly is controlled by `lean4-abbrev-elsewhere'.  Enabled
automatically by `lean4-mode'."
  :global t
  (if lean4-abbrev-global-mode
      (progn
        (add-hook 'minibuffer-setup-hook #'lean4-abbrev--minibuffer-setup)
        (add-hook 'isearch-mode-hook #'lean4-abbrev--isearch-setup)
        (advice-add 'isearch-process-search-string :around
                    #'lean4-abbrev--isearch-process-search-string))
    (remove-hook 'minibuffer-setup-hook #'lean4-abbrev--minibuffer-setup)
    (remove-hook 'isearch-mode-hook #'lean4-abbrev--isearch-setup)
    (advice-remove 'isearch-process-search-string
                   #'lean4-abbrev--isearch-process-search-string)))

;;;; Typing hint

(defun lean4-abbrev--hint-at (pos)
  "Return the typing hint for the character at POS, or nil."
  (when (and pos (< pos (point-max)) (>= pos (point-min)))
    (let ((char (buffer-substring-no-properties pos (1+ pos))))
      (when (> (string-to-char char) 127)
        (when-let* ((abbrevs (lean4-abbrev-abbreviations-for char)))
          (concat (propertize char 'face 'bold) "  "
                  (mapconcat (lambda (a)
                               (propertize (concat (string lean4-abbrev-leader) a)
                                           'face 'font-lock-constant-face))
                             (seq-take abbrevs 4) " ")))))))

(defun lean4-abbrev-eldoc-function (callback &rest _)
  "Eldoc function: pass CALLBACK how to type the symbol at point.
Looks at the character after point, then the one before it."
  (when lean4-abbrev-show-hint
    (when-let* ((hint (or (lean4-abbrev--hint-at (point))
                          (lean4-abbrev--hint-at (1- (point))))))
      (funcall callback hint)
      t)))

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
        (add-hook 'completion-at-point-functions #'lean4-abbrev-completion-at-point -50 t)
        (unless (minibufferp)
          ;; Depth 100: after Eglot's functions, which it appends (depth 90).
          (add-hook 'eldoc-documentation-functions #'lean4-abbrev-eldoc-function 100 t)))
    (lean4-abbrev-finish)
    (remove-hook 'post-self-insert-hook #'lean4-abbrev--post-self-insert t)
    (remove-hook 'post-command-hook #'lean4-abbrev--post-command t)
    (remove-hook 'evil-insert-state-exit-hook #'lean4-abbrev-finish t)
    (remove-hook 'completion-at-point-functions #'lean4-abbrev-completion-at-point t)
    (remove-hook 'eldoc-documentation-functions #'lean4-abbrev-eldoc-function t)))

(provide 'lean4-abbrev)
;;; lean4-abbrev.el ends here
