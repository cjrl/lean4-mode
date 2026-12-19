;;; lean4-fold.el --- Fold proofs to read statements -*- lexical-binding: t -*-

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

;; Hide the bodies of declarations (proofs, definitions' values), so a
;; file reads as its list of statements:
;;
;;   theorem inter_mem_iff {s t : Set α} : s ∩ t ∈ f ↔ s ∈ f ∧ t ∈ f := … 3 lines
;;
;; `lean4-fold-toggle-all' folds every body or unfolds them all;
;; `lean4-fold-toggle' folds or unfolds the declaration at point.  A fold
;; hiding a `sorry' says so.  Clicking a fold opens it, as does Isearch
;; finding a match inside.  With Evil, za, zc, zo, zM and zR work.
;;
;; The server's folding ranges each cover a whole command, so they would
;; hide multi-line statements too.  Instead the bodies come from the scan
;; of top-level commands `lean4-sticky' makes, which knows where each
;; statement ends; it needs no server.

;;; Code:

(require 'cl-lib)
(require 'lean4-sticky)

(defgroup lean4-fold nil
  "Folding proofs in Lean 4."
  :group 'lean4)

(defcustom lean4-fold-skip-keywords '("structure" "class" "inductive" "coinductive")
  "Declarations `lean4-fold-all' leaves open.
Their bodies are fields and constructors, part of what they state."
  :type '(repeat string))

(defface lean4-fold-face
  '((t :inherit shadow))
  "The placeholder of a fold.")

(defface lean4-fold-sorry-face
  '((t :inherit warning))
  "The placeholder of a fold hiding a `sorry'.")

;;;; Finding bodies

(defun lean4-fold--index ()
  "Return the index of top-level commands, rebuilding it if stale."
  (let ((cmds (lean4-sticky-index)))
    (if (= (car lean4-sticky--index) (buffer-chars-modified-tick))
        cmds
      (setq lean4-sticky--index (cons (buffer-chars-modified-tick)
                                      (lean4-sticky--build-index)))
      (cdr lean4-sticky--index))))

(defun lean4-fold--body (cmd)
  "Return (BEG . END), the foldable body of CMD, or nil.
BEG is the end of the statement's last line, END the end of the
command; the body is folded only if it spans lines below the statement."
  (when (eq (lean4-sticky-cmd-kind cmd) 'declaration)
    (let ((beg (lean4-sticky-cmd-stmt-end cmd))
          (end (lean4-sticky-cmd-end cmd)))
      (when (and beg (< beg end)
                 (save-excursion (goto-char beg) (search-forward "\n" end t)))
        (cons beg end)))))

(defun lean4-fold--declaration-at (pos)
  "Return the declaration containing POS, or nil."
  (plist-get (save-excursion (lean4-fold--index) (lean4-sticky-context pos))
             :declaration))

(defun lean4-fold--sorry-p (beg end)
  "Return non-nil if there is a `sorry' or `admit' between BEG and END."
  (save-excursion
    (goto-char beg)
    (let (found)
      (while (and (not found)
                  (re-search-forward (rx symbol-start (or "sorry" "admit") symbol-end) end t))
        (unless (nth 8 (save-excursion (syntax-ppss (match-beginning 0))))
          (setq found t)))
      found)))

;;;; Folds

(defun lean4-fold--placeholder (beg end)
  "Return the placeholder for a fold from BEG to END."
  (let* ((lines (count-lines (1+ beg) end))
         (sorry (lean4-fold--sorry-p beg end))
         (map (make-sparse-keymap))
         (s (concat " … " (format "%d line%s" lines (if (= lines 1) "" "s"))
                    (if sorry " · sorry" ""))))
    (define-key map [mouse-1] #'lean4-fold-click)
    (propertize s 'face (if sorry 'lean4-fold-sorry-face 'lean4-fold-face)
                'mouse-face 'highlight
                'help-echo "mouse-1: unfold"
                'keymap map)))

(defun lean4-fold--overlays (&optional beg end)
  "Return the folds between BEG and END (default: the whole buffer)."
  (cl-remove-if-not (lambda (ov) (overlay-get ov 'lean4-fold))
                    (overlays-in (or beg (point-min)) (or end (point-max)))))

(defun lean4-fold--isearch-show-temporary (ov hide)
  "Show the fold OV while Isearch is in it; hide it again if HIDE."
  (overlay-put ov 'invisible (and hide 'lean4-fold))
  (overlay-put ov 'before-string (and hide (overlay-get ov 'lean4-fold-placeholder))))

(defun lean4-fold--make (beg end)
  "Fold the text from BEG to END, unless it already is."
  (unless (cl-some (lambda (ov) (and (= (overlay-start ov) beg) (= (overlay-end ov) end)))
                   (lean4-fold--overlays beg end))
    (let ((ov (make-overlay beg end nil t nil))
          (placeholder (lean4-fold--placeholder beg end)))
      (overlay-put ov 'lean4-fold t)
      (overlay-put ov 'invisible 'lean4-fold)
      (overlay-put ov 'lean4-fold-placeholder placeholder)
      (overlay-put ov 'before-string placeholder)
      (overlay-put ov 'evaporate t)
      (overlay-put ov 'isearch-open-invisible #'delete-overlay)
      (overlay-put ov 'isearch-open-invisible-temporary
                   #'lean4-fold--isearch-show-temporary)
      ;; Point hidden in the fold would edit text you can't see.
      (when (and (> (point) beg) (<= (point) end))
        (goto-char beg))
      ov)))

(defun lean4-fold--fold (cmd)
  "Fold the body of CMD; return non-nil if it has one."
  (when-let* ((body (lean4-fold--body cmd)))
    (lean4-fold--make (car body) (cdr body))
    t))

(defun lean4-fold--unfold (cmd)
  "Unfold the body of CMD; return non-nil if it was folded."
  (when-let* ((body (lean4-fold--body cmd))
              (ovs (lean4-fold--overlays (car body) (cdr body))))
    (mapc #'delete-overlay ovs)
    t))

;;;; Commands

(defun lean4-fold--cmd-at-point ()
  "Return the declaration at point, or signal a user error."
  (or (lean4-fold--declaration-at (point))
      (user-error "Not in a declaration")))

;;;###autoload
(defun lean4-fold-hide ()
  "Fold the body of the declaration at point."
  (interactive)
  (unless (lean4-fold--fold (lean4-fold--cmd-at-point))
    (user-error "Nothing to fold: the body is on the statement's line")))

;;;###autoload
(defun lean4-fold-show ()
  "Unfold the body of the declaration at point."
  (interactive)
  (lean4-fold--unfold (lean4-fold--cmd-at-point)))

;;;###autoload
(defun lean4-fold-toggle ()
  "Fold or unfold the body of the declaration at point."
  (interactive)
  (let ((cmd (lean4-fold--cmd-at-point)))
    (unless (lean4-fold--unfold cmd)
      (unless (lean4-fold--fold cmd)
        (user-error "Nothing to fold: the body is on the statement's line")))))

;;;###autoload
(defun lean4-fold-hide-all ()
  "Fold the bodies of all declarations, leaving their statements.
Structures, classes and inductive types stay open; see
`lean4-fold-skip-keywords'."
  (interactive)
  (let ((n 0))
    (cl-loop for cmd across (lean4-fold--index)
             unless (member (lean4-sticky-cmd-keyword cmd) lean4-fold-skip-keywords)
             do (when (lean4-fold--fold cmd) (cl-incf n)))
    (when (called-interactively-p 'interactive)
      (message "Folded %d declaration%s" n (if (= n 1) "" "s")))))

;;;###autoload
(defun lean4-fold-show-all ()
  "Unfold everything."
  (interactive)
  (mapc #'delete-overlay (lean4-fold--overlays)))

;;;###autoload
(defun lean4-fold-toggle-all ()
  "Unfold everything if anything is folded, else fold all bodies."
  (interactive)
  (if (lean4-fold--overlays)
      (lean4-fold-show-all)
    (if (called-interactively-p 'interactive)
        (call-interactively #'lean4-fold-hide-all)
      (lean4-fold-hide-all))))

(defun lean4-fold-click (event)
  "Unfold the fold whose placeholder was clicked in EVENT."
  (interactive "e")
  (let* ((posn (event-start event))
         (pos (posn-point posn)))
    (select-window (posn-window posn))
    (when pos
      (mapc #'delete-overlay
            (or (lean4-fold--overlays pos (1+ pos))
                (lean4-fold--overlays (max (point-min) (1- pos)) pos))))))

;;;; Evil

(with-eval-after-load 'evil
  (when (boundp 'evil-fold-list)
    (add-to-list 'evil-fold-list
                 '((lean4-mode)
                   :open-all lean4-fold-show-all
                   :close-all lean4-fold-hide-all
                   :toggle lean4-fold-toggle
                   :open lean4-fold-show
                   :open-rec lean4-fold-show
                   :close lean4-fold-hide))))

;;;; Moving between declarations

;; `beginning-of-defun' and `end-of-defun' move by declaration (theorem,
;; lemma, def, instance, structure, ...; see
;; `lean4-sticky-declaration-keywords'), landing on the keyword, past
;; docstrings and attributes.  `C-M-a', `C-M-e', `mark-defun',
;; `narrow-to-defun' and evil's `[[', `]]', `[]' and `][' use them.

(defun lean4-fold--declarations ()
  "Return the declarations of the buffer, in order, as `lean4-sticky-cmd's."
  (cl-remove-if-not (lambda (cmd) (eq (lean4-sticky-cmd-kind cmd) 'declaration))
                    (append (lean4-fold--index) nil)))

(defun lean4-beginning-of-defun (&optional arg)
  "Move back to the start of the ARGth declaration before point.
With a negative ARG, move forward to the start of the -ARGth one after
point.  Return non-nil if there was one; otherwise move to the edge
of the buffer.  This is `beginning-of-defun-function' in Lean buffers.

A declaration counts as before or after point by the start of its
keyword's line, since `beginning-of-defun' leaves point there."
  (let* ((arg (or arg 1))
         (starts (mapcar #'lean4-sticky-cmd-start (lean4-fold--declarations)))
         (bol (lambda (pos) (save-excursion (goto-char pos) (line-beginning-position))))
         (target
          (if (> arg 0)
              (nth (1- arg)
                   (nreverse (cl-remove-if-not
                              (lambda (s) (< (funcall bol s) (point))) starts)))
            (nth (1- (- arg))
                 (cl-remove-if-not (lambda (s) (> (funcall bol s) (point))) starts)))))
    (goto-char (or target (if (> arg 0) (point-min) (point-max))))
    (and target t)))

(defun lean4-end-of-defun ()
  "Move to the end of the declaration at point, or else the next one.
This is `end-of-defun-function' in Lean buffers."
  (let ((cmd (cl-find-if (lambda (cmd) (> (lean4-sticky-cmd-end cmd) (point)))
                         (lean4-fold--declarations))))
    (goto-char (if cmd (lean4-sticky-cmd-end cmd) (point-max)))))

(provide 'lean4-fold)
;;; lean4-fold.el ends here
