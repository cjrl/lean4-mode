;;; lean4-markers.el --- Proof status markers and stale-import notices -*- lexical-binding: t -*-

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

;; Feedback the Lean server sends that plain LSP clients drop:
;;
;; - "Goals accomplished" diagnostics.  The server only sends these
;;   (tagged `isSilent' and leanTag 2) to clients that advertise
;;   `lean.silentDiagnosticSupport'.  We advertise it, keep these
;;   diagnostics out of Flymake, and show a check mark in the fringe of
;;   each declaration whose proof is complete.
;;
;; - "Unsolved goals" errors (leanTag 1).  Flymake shows them like any
;;   other error, over the whole proof; a mark at the end of its last
;;   line shows where the proof has to go on.
;;
;; - "Imports are out of date" diagnostics.  When a file's dependencies
;;   change, the server asks the editor to restart the file.  We show a
;;   clickable header line (or restart automatically, see
;;   `lean4-stale-imports-action').

;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'lean4-settings)
(require 'lean4-util)

(declare-function lean4-refresh-file-dependencies "lean4-mode")

(defcustom lean4-show-goals-accomplished t
  "When non-nil, mark declarations with finished proofs in the fringe."
  :type 'boolean
  :group 'lean4)

(defcustom lean4-show-unsolved-goals " ⚒"
  "What to show at the end of a proof that leaves goals unsolved.
A string, shown after the line where the proof has to go on, or nil
for nothing."
  :type '(choice (string :tag "Text")
                 (const :tag "Nothing" nil))
  :group 'lean4)

(defcustom lean4-stale-imports-action 'notify
  "What to do when the server reports that a file's imports are out of date.
`notify' shows a header line with a button to rebuild the imports.
`restart' rebuilds them right away (once per change, so a dependency
that fails to build does not cause a loop).  nil does nothing beyond
the diagnostic itself."
  :type '(choice (const :tag "Show a header line" notify)
                 (const :tag "Restart the file automatically" restart)
                 (const :tag "Do nothing" nil))
  :group 'lean4)

(defface lean4-goals-accomplished-face
  '((t :inherit success))
  "Face for the fringe mark of a declaration whose proof is complete."
  :group 'lean4)

(defface lean4-unsolved-goals-face
  '((t :inherit font-lock-keyword-face))
  "Face for the mark where a proof leaves goals unsolved."
  :group 'lean4)

(defface lean4-stale-imports-face
  '((t :inherit warning))
  "Face for the header line shown when imports are out of date."
  :group 'lean4)

(when (fboundp 'define-fringe-bitmap)
  (define-fringe-bitmap 'lean4-goals-accomplished
    [#b00000000
     #b00000001
     #b00000011
     #b00000110
     #b10001100
     #b11011000
     #b01110000
     #b00100000]
    nil nil 'center))

(defconst lean4-markers--tag-unsolved-goals 1
  "`LeanDiagnosticTag' value for \"unsolved goals\" errors.")

(defconst lean4-markers--tag-goals-accomplished 2
  "`LeanDiagnosticTag' value for \"goals accomplished\" messages.")

(defconst lean4-markers--stale-imports-regexp
  "\\`Imports are out of date and \\(?:must\\|should\\) be rebuilt"
  "Matches the server's message asking the editor to restart a file.")

;;;; Classifying diagnostics

(defun lean4-markers--tagged-p (diagnostic tag)
  "Return non-nil if the LSP DIAGNOSTIC carries the Lean TAG."
  (when-let* ((tags (plist-get diagnostic :leanTags)))
    (cl-find tag tags)))

(defun lean4-markers--silent-p (diagnostic)
  "Return non-nil if DIAGNOSTIC is a silent (not-for-display) diagnostic."
  (eq (plist-get diagnostic :isSilent) t))

(defun lean4-markers--stale-imports-p (diagnostic)
  "Return non-nil if DIAGNOSTIC reports the file's imports as stale."
  (let ((message (plist-get diagnostic :message)))
    (and (stringp message)
         (string-match-p lean4-markers--stale-imports-regexp message))))

(defun lean4-markers-split-diagnostics (diagnostics)
  "Split the LSP DIAGNOSTICS vector for display.
Return (SHOWN ACCOMPLISHED STALE): the diagnostics to give to
Flymake (as a vector), the ranges of \"goals accomplished\"
diagnostics, and whether any diagnostic reports stale imports."
  (let (shown accomplished stale)
    (cl-loop for d across diagnostics do
             (if (eq (plist-get d :isSilent) t)
                 (when (lean4-markers--tagged-p d lean4-markers--tag-goals-accomplished)
                   (push (plist-get d :range) accomplished))
               (when (lean4-markers--stale-imports-p d)
                 (setq stale t))
               (push d shown)))
    (list (vconcat (nreverse shown)) (nreverse accomplished) stale)))

;;;; Per-buffer state

(defvar-local lean4-markers--accomplished nil
  "LSP ranges of declarations with finished proofs, from the last report.")

(defvar-local lean4-markers--overlays nil
  "Overlays currently drawing goals-accomplished marks.")

(defvar-local lean4-markers--drawn nil
  "The ranges the current marks were drawn from, or `none'.")

(defvar-local lean4-markers--stale nil
  "Non-nil if the server last reported this file's imports as stale.")

(defvar-local lean4-markers--restarted-for-stale nil
  "Non-nil if we already restarted the file for the current staleness.")

(defvar-local lean4-markers--saved-header-line nil
  "The `header-line-format' to restore once the notice goes.")

(defvar-local lean4-markers--fatal nil
  "Non-nil if Lean reported a fatal error for this file.")

(defvar-local lean4-markers--notice nil
  "The kind of header-line notice shown: `stale', `fatal' or nil.")

(defvar-local lean4-markers--shown []
  "Visible LSP diagnostics of the current document version.")

(defvar-local lean4-markers--version nil
  "Document version the accumulated diagnostics belong to.")

(defvar-local lean4-markers--raw []
  "All LSP diagnostics of the current document version, silent ones too.
This is what the infoview gets (see lean4-infoview.el).")

(defun lean4-markers-record (accomplished stale)
  "Record ACCOMPLISHED ranges and the STALE flag for the current buffer."
  (setq lean4-markers--accomplished accomplished
        lean4-markers--stale stale))

(defun lean4-markers-accumulate (diagnostics incremental version)
  "Merge a diagnostics report into the current buffer's state.
DIAGNOSTICS is the report's vector; if INCREMENTAL, it is to be
appended to the previous report of the same document VERSION (the
server sends only new diagnostics when the client advertises
`incrementalDiagnosticSupport'), otherwise it replaces it.  An
incremental report for another version is stale and ignored.
Return the vector of all visible diagnostics, for Flymake."
  (pcase-let ((`(,shown ,accomplished ,stale) (lean4-markers-split-diagnostics diagnostics)))
    (cond
     ((not incremental)
      (setq lean4-markers--raw (vconcat diagnostics))
      (setq lean4-markers--shown shown
            lean4-markers--accomplished accomplished
            lean4-markers--stale stale
            lean4-markers--version version))
     ((equal version lean4-markers--version)
      (setq lean4-markers--raw (vconcat lean4-markers--raw diagnostics))
      (setq lean4-markers--shown (vconcat lean4-markers--shown shown)
            lean4-markers--accomplished (append lean4-markers--accomplished accomplished)
            lean4-markers--stale (or lean4-markers--stale stale))))
    lean4-markers--shown))

;;;; Goals accomplished

(defun lean4-markers--mark-line-starts (lines)
  "Return the positions of the beginnings of the 0-based LINES.
LINES must be sorted; the buffer is walked once."
  (let ((current 0) positions)
    (save-excursion
      (goto-char (point-min))
      (dolist (line lines)
        ;; `forward-line' returns how many lines it could NOT move.
        (setq current (- line (forward-line (- line current))))
        (push (point) positions)))
    (nreverse positions)))

(defun lean4-markers-update-goals-accomplished ()
  "Redraw the fringe check mark of each finished proof in this buffer.
Nothing is redrawn if the marks are unchanged since the last call."
  (let ((wanted (and lean4-show-goals-accomplished lean4-markers--accomplished)))
    (unless (and (equal wanted lean4-markers--drawn)
                 (or wanted (null lean4-markers--overlays)))
      ;; By property, not the list: the list is wiped when the major
      ;; mode runs again, and its marks would then pile up.
      (lean4-markers-clear)
      (setq lean4-markers--overlays nil
            lean4-markers--drawn wanted)
      (when wanted
        (save-restriction
          (widen)
          (let ((lines (sort (delete-dups
                              (mapcar (lambda (range) (plist-get (plist-get range :start) :line))
                                      wanted))
                             #'<)))
            (dolist (pos (lean4-markers--mark-line-starts lines))
              (let ((ov (make-overlay pos pos)))
                (overlay-put ov 'lean4-goals-accomplished t)
                (overlay-put ov 'before-string
                             (propertize "✓" 'display
                                         '(left-fringe lean4-goals-accomplished
                                                       lean4-goals-accomplished-face)))
                (overlay-put ov 'help-echo "Goals accomplished")
                (push ov lean4-markers--overlays)))))))))

;;;; Unsolved goals

(defvar-local lean4-markers--unsolved-drawn nil
  "The lines the unsolved goals marks were drawn on, and the version.")

(defun lean4-markers--unsolved-line (diagnostic)
  "Return the 0-based line where the proof of DIAGNOSTIC has to go on.
Flymake's range ends with the first line; the proof's last line is in
the `:fullRange'."
  (let* ((range (or (plist-get diagnostic :fullRange) (plist-get diagnostic :range)))
         (end (plist-get range :end))
         (line (plist-get end :line)))
    ;; A range that ends at the start of a line excludes that line.
    (if (and (eql (plist-get end :character) 0)
             (> line (plist-get (plist-get range :start) :line)))
        (1- line)
      line)))

(defun lean4-markers--unsolved-lines ()
  "Return the sorted 0-based lines to mark as leaving goals unsolved."
  (when lean4-show-unsolved-goals
    (sort (delete-dups
           (cl-loop for d across lean4-markers--shown
                    when (lean4-markers--tagged-p d lean4-markers--tag-unsolved-goals)
                    collect (lean4-markers--unsolved-line d)))
          #'<)))

(defun lean4-markers-update-unsolved-goals ()
  "Redraw the marks at the ends of proofs that leave goals unsolved."
  (let* ((lines (lean4-markers--unsolved-lines))
         ;; The version: the same lines may be elsewhere after an edit.
         (wanted (and lines (list lines lean4-markers--version lean4-show-unsolved-goals))))
    (unless (equal wanted lean4-markers--unsolved-drawn)
      (setq lean4-markers--unsolved-drawn wanted)
      (save-restriction
        (widen)
        (remove-overlays (point-min) (point-max) 'lean4-unsolved-goals t)
        (dolist (pos (lean4-markers--mark-line-starts lines))
          (let* ((eol (save-excursion (goto-char pos) (line-end-position)))
                 (ov (make-overlay eol eol))
                 (mark (propertize (if (seq-every-p #'char-displayable-p
                                                    lean4-show-unsolved-goals)
                                       lean4-show-unsolved-goals
                                     " (unsolved)")
                                   'face 'lean4-unsolved-goals-face)))
            ;; Keep the cursor before the mark when point is there.
            (unless (string-empty-p mark)
              (put-text-property 0 1 'cursor t mark))
            (overlay-put ov 'lean4-unsolved-goals t)
            (overlay-put ov 'after-string mark)))))))

;;;; Stale imports

(defun lean4-markers--restart-button-action (&optional _event)
  "Rebuild the imports of the buffer whose header line was clicked."
  (interactive)
  (lean4-refresh-file-dependencies))

(defun lean4-markers--header-line (text help)
  "Return a header line saying TEXT, with a button to restart the file.
HELP describes what the button does."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1] #'lean4-markers--restart-button-action)
    (concat
     (propertize (concat " " text " ") 'face 'lean4-stale-imports-face)
     (propertize "[Restart file]"
                 'face 'button
                 'mouse-face 'highlight
                 'help-echo (concat "mouse-1: " help)
                 'keymap map)
     (substitute-command-keys
      "  or \\[lean4-refresh-file-dependencies]"))))

(defun lean4-markers--wanted-notice ()
  "Return the notice the header line should show, or nil."
  (cond ((and lean4-markers--stale (eq lean4-stale-imports-action 'notify)) 'stale)
        (lean4-markers--fatal 'fatal)))

(defun lean4-markers-update-stale-imports ()
  "Show or hide the header-line notice for stale imports and fatal errors.
See `lean4-stale-imports-action'."
  (if (not lean4-markers--stale)
      (setq lean4-markers--restarted-for-stale nil)
    (when (and (eq lean4-stale-imports-action 'restart)
               (not lean4-markers--restarted-for-stale))
      (setq lean4-markers--restarted-for-stale t)
      (message "Imports of %s are out of date; rebuilding..." (buffer-name))
      (lean4-refresh-file-dependencies)))
  (let ((wanted (lean4-markers--wanted-notice)))
    (unless (eq wanted lean4-markers--notice)
      (unless lean4-markers--saved-header-line
        (setq lean4-markers--saved-header-line (list header-line-format)))
      (pcase wanted
        ('stale
         (setq header-line-format
               (lean4-markers--header-line "Imports are out of date."
                                           "rebuild this file's imports"))
         (message "%s" (substitute-command-keys
                        "Imports are out of date: \\[lean4-refresh-file-dependencies] to rebuild them")))
        ('fatal
         (setq header-line-format
               (lean4-markers--header-line "Lean stopped processing this file."
                                           "rebuild the imports and process the file again"))
         (message "%s" (substitute-command-keys
                        "Lean stopped processing this file: \\[lean4-refresh-file-dependencies] to restart it")))
        (_
         (setq header-line-format (car lean4-markers--saved-header-line)
               lean4-markers--saved-header-line nil)))
      (setq lean4-markers--notice wanted))))

(defun lean4-markers-set-fatal (fatal)
  "Record whether Lean reported a FATAL error for this buffer."
  (unless (eq (not fatal) (not lean4-markers--fatal))
    (setq lean4-markers--fatal fatal)
    (lean4-markers-update-stale-imports)))

(defun lean4-markers-clear ()
  "Delete this buffer's marks on proofs, stray ones too."
  (setq lean4-markers--unsolved-drawn nil)
  (save-restriction
    (widen)
    (remove-overlays (point-min) (point-max) 'lean4-unsolved-goals t)
    (remove-overlays (point-min) (point-max) 'lean4-goals-accomplished t)))

(defun lean4-markers-update ()
  "Redraw all markers in the current buffer from the last diagnostics."
  ;; First: this may clear all marks.
  (lean4-markers-update-goals-accomplished)
  (lean4-markers-update-unsolved-goals)
  (lean4-markers-update-stale-imports))

(provide 'lean4-markers)
;;; lean4-markers.el ends here
