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

;; Two bits of feedback the Lean server sends that plain LSP clients drop:
;;
;; - "Goals accomplished" diagnostics.  The server only sends these
;;   (tagged `isSilent' and leanTag 2) to clients that advertise
;;   `lean.silentDiagnosticSupport'.  We advertise it, keep these
;;   diagnostics out of Flymake, and show a check mark in the fringe of
;;   each declaration whose proof is complete.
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
  (seq-contains-p (plist-get diagnostic :leanTags) tag))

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
    (seq-doseq (d diagnostics)
      (when (lean4-markers--tagged-p d lean4-markers--tag-goals-accomplished)
        (push (plist-get d :range) accomplished))
      (when (lean4-markers--stale-imports-p d)
        (setq stale t))
      (unless (lean4-markers--silent-p d)
        (push d shown)))
    (list (vconcat (nreverse shown)) (nreverse accomplished) stale)))

;;;; Per-buffer state

(defvar-local lean4-markers--accomplished nil
  "LSP ranges of declarations with finished proofs, from the last report.")

(defvar-local lean4-markers--overlays nil
  "Overlays currently drawing goals-accomplished marks.")

(defvar-local lean4-markers--stale nil
  "Non-nil if the server last reported this file's imports as stale.")

(defvar-local lean4-markers--restarted-for-stale nil
  "Non-nil if we already restarted the file for the current staleness.")

(defvar-local lean4-markers--saved-header-line nil
  "The `header-line-format' to restore once imports are up to date.")

(defun lean4-markers-record (accomplished stale)
  "Record ACCOMPLISHED ranges and the STALE flag for the current buffer."
  (setq lean4-markers--accomplished accomplished
        lean4-markers--stale stale))

;;;; Goals accomplished

(defun lean4-markers-update-goals-accomplished ()
  "Redraw the fringe check mark of each finished proof in this buffer."
  (mapc #'delete-overlay lean4-markers--overlays)
  (setq lean4-markers--overlays nil)
  (when lean4-show-goals-accomplished
    (save-restriction
      (widen)
      (dolist (range lean4-markers--accomplished)
        (let* ((line (plist-get (plist-get range :start) :line))
               (pos (save-excursion
                      (goto-char (point-min))
                      (forward-line line)
                      (point)))
               (ov (make-overlay pos pos)))
          (overlay-put ov 'lean4-goals-accomplished t)
          (overlay-put ov 'before-string
                       (propertize "✓" 'display
                                   '(left-fringe lean4-goals-accomplished
                                                 lean4-goals-accomplished-face)))
          (overlay-put ov 'help-echo "Goals accomplished")
          (push ov lean4-markers--overlays))))))

;;;; Stale imports

(defun lean4-markers--restart-button-action (&optional _event)
  "Rebuild the imports of the buffer whose header line was clicked."
  (interactive)
  (lean4-refresh-file-dependencies))

(defun lean4-markers--header-line ()
  "Return the header line shown while imports are out of date."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1] #'lean4-markers--restart-button-action)
    (concat
     (propertize " Imports are out of date. " 'face 'lean4-stale-imports-face)
     (propertize "[Rebuild imports]"
                 'face 'button
                 'mouse-face 'highlight
                 'help-echo "mouse-1: rebuild this file's imports"
                 'keymap map)
     (substitute-command-keys
      "  or \\[lean4-refresh-file-dependencies]"))))

(defun lean4-markers-update-stale-imports ()
  "React to the current buffer's stale-imports state.
See `lean4-stale-imports-action'."
  (cond
   ((not lean4-markers--stale)
    (when lean4-markers--saved-header-line
      (setq header-line-format (car lean4-markers--saved-header-line)
            lean4-markers--saved-header-line nil))
    (setq lean4-markers--restarted-for-stale nil))
   ((eq lean4-stale-imports-action 'restart)
    (unless lean4-markers--restarted-for-stale
      (setq lean4-markers--restarted-for-stale t)
      (message "Imports of %s are out of date; rebuilding..." (buffer-name))
      (lean4-refresh-file-dependencies)))
   ((eq lean4-stale-imports-action 'notify)
    (unless lean4-markers--saved-header-line
      (setq lean4-markers--saved-header-line (list header-line-format)
            header-line-format (lean4-markers--header-line))
      (message "%s"
               (substitute-command-keys
                "Imports are out of date: \\[lean4-refresh-file-dependencies] to rebuild them"))))))

(defun lean4-markers-update ()
  "Redraw all markers in the current buffer from the last diagnostics."
  (lean4-markers-update-goals-accomplished)
  (lean4-markers-update-stale-imports))

(provide 'lean4-markers)
;;; lean4-markers.el ends here
