;;; lean4-sticky.el --- Where am I: breadcrumbs and the sticky statement -*- lexical-binding: t -*-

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

;; Two aids for reading long Lean files, in `lean4-sticky-mode':
;;
;; - The header line shows where point is: the enclosing namespaces and
;;   sections and the declaration, as clickable breadcrumbs, followed by
;;   the `variable' binders in scope, dimmed.
;;
;; - When a window is scrolled into the middle of a declaration, its
;;   whole statement is pinned in a shaded band at the top of the
;;   window, in the buffer's own colours; long statements keep their
;;   first lines and their conclusion.  Clicking the band goes to the
;;   statement.  VS Code's "sticky scroll" pins only the first line of
;;   each scope, which in Mathlib style is rarely the conclusion.
;;
;; Both come from a scan of the buffer's top-level commands (no server
;; needed), cached until the buffer changes and rebuilt when idle.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'hl-line)                      ; for the `hl-line' face

(defgroup lean4-sticky nil
  "Breadcrumbs and the sticky statement for Lean 4."
  :group 'lean4)

(defcustom lean4-sticky t
  "Whether `lean4-mode' turns on `lean4-sticky-mode'."
  :type 'boolean)

(defcustom lean4-sticky-header t
  "Whether `lean4-sticky-mode' shows breadcrumbs in the header line."
  :type 'boolean)

(defcustom lean4-sticky-statement t
  "Whether `lean4-sticky-mode' pins the current statement atop windows."
  :type 'boolean)

(defcustom lean4-sticky-max-lines 8
  "The most lines of a statement to pin.
Longer statements show their first lines, a marker for the elided
lines, and their last line, which holds the conclusion."
  :type 'integer)

(defcustom lean4-sticky-declaration-keywords
  '("theorem" "lemma" "def" "abbrev" "instance" "example" "structure"
    "class" "inductive" "coinductive" "opaque" "axiom" "irreducible_def")
  "Keywords that start a declaration."
  :type '(repeat string))

(defface lean4-sticky-face
  '((t :inherit hl-line :extend t))
  "Background of the pinned statement.")

(defface lean4-sticky-separator-face
  '((t :inherit shadow))
  "The line under the pinned statement.")

(defface lean4-sticky-namespace-face
  '((t :inherit font-lock-type-face))
  "Namespaces in the breadcrumbs.")

(defface lean4-sticky-section-face
  '((t :inherit shadow :slant italic))
  "Sections in the breadcrumbs.")

(defface lean4-sticky-keyword-face
  '((t :inherit font-lock-keyword-face))
  "The declaration keyword in the breadcrumbs.")

(defface lean4-sticky-name-face
  '((t :inherit font-lock-function-name-face :weight bold))
  "The declaration name in the breadcrumbs.")

(defface lean4-sticky-variables-face
  '((t :inherit shadow))
  "The `variable' binders in scope, in the header line.")

;;;; The index

(cl-defstruct (lean4-sticky-cmd (:constructor lean4-sticky--make-cmd))
  "A top-level command."
  start        ; where the command begins (docstrings and attributes excluded)
  end          ; where the next command begins, less trailing blank lines
  kind         ; namespace, section, end, variable, open, declaration, other
  keyword      ; for declarations: "theorem", "def", ...
  name         ; namespace or section name, or the declaration's name
  stmt-end     ; for declarations: end of the line ending the statement
  scopes)      ; scopes open after this command: list of (KIND NAME START)

(defvar-local lean4-sticky--index nil
  "Cached index: (TICK . VECTOR of `lean4-sticky-cmd').")

(defvar-local lean4-sticky--rebuild-timer nil)

(defconst lean4-sticky--modifiers
  (rx (* (or (seq "@[" (* (not (any "]"))) "]")
             (seq word-start
                  (or "private" "protected" "public" "noncomputable" "partial"
                      "unsafe" "nonrec" "meta" "scoped" "local")
                  word-end))
         (+ (any " \t\n"))))
  "Modifiers and attributes that may precede a command.")

(defun lean4-sticky--continuation-p ()
  "Return non-nil if the line at point continues the previous command.
Point is at the start of a line that does not begin with whitespace."
  ;; No command begins with a bracket or a colon, so such lines
  ;; continue a signature, even when not indented.
  (looking-at-p (rx (or "|" ")" "]" "}" "⟩" "»" "(" "[" "{" "⦃" "⟨" ":"
                        (seq (or "deriving" "where" "termination_by"
                                 "decreasing_by" "with")
                             word-end)))))

(defun lean4-sticky--command-starts ()
  "Return the positions where top-level commands begin, in order.
That is each line beginning with a non-blank character outside
comments and strings that does not continue the previous command."
  (let (starts)
    (save-excursion
      (goto-char (point-min))
      (while (re-search-forward "^[^ \t\n]" nil t)
        (let ((bol (match-beginning 0)))
          (goto-char bol)
          (unless (or (nth 8 (save-excursion (syntax-ppss bol)))
                      (lean4-sticky--continuation-p))
            (push bol starts))
          (forward-line 1))))
    (nreverse starts)))

(defun lean4-sticky--skip-preamble (limit)
  "Move past a docstring, attributes and modifiers, but not beyond LIMIT."
  (let ((moved t))
    (while (and moved (< (point) limit))
      (setq moved nil)
      (skip-chars-forward " \t\n" limit)
      (when (looking-at-p "/--")
        (let ((p (point)))
          (forward-comment 1)
          (setq moved (> (point) p))))
      (when (and (looking-at lean4-sticky--modifiers) (> (match-end 0) (point)))
        (goto-char (min limit (match-end 0)))
        (setq moved t)))))

(defun lean4-sticky--statement-end (start limit)
  "Return the end of the line ending the statement that begins at START.
The statement ends at the first `:=', `where' or line-initial `|' at
the nesting depth of START, outside comments and strings, before
LIMIT; at LIMIT if there is none."
  (save-excursion
    (goto-char start)
    (let ((depth (car (save-excursion (syntax-ppss start))))
          found)
      (while (and (not found)
                  (re-search-forward
                   (rx (or ":=" (seq word-start "where" word-end)
                           (seq bol (* (any " \t")) "|")))
                   limit t))
        ;; `syntax-ppss' moves point to its argument.
        (let ((ppss (save-excursion (syntax-ppss (match-beginning 0)))))
          (when (and (not (nth 8 ppss)) (= (car ppss) depth))
            (setq found (match-beginning 0)))))
      (if found
          (progn (goto-char found)
                 ;; A pattern-matching arm is not part of the statement.
                 (if (save-excursion (beginning-of-line)
                                     (looking-at-p "[ \t]*|"))
                     (progn (forward-line -1) (line-end-position))
                   (min limit (line-end-position))))
        (save-excursion
          (goto-char limit)
          (skip-chars-backward " \t\n" start)
          (point))))))

(defun lean4-sticky--name-at-point ()
  "Return the identifier at point, or nil if there is none."
  (when (looking-at (rx (or (seq "«" (* (not (any "»"))) "»")
                            (+ (not (any " \t\n:([{⦃⟨@"))))))
    (match-string-no-properties 0)))

(defun lean4-sticky--pop-scope (scopes name)
  "Return SCOPES with the innermost scope closed by `end NAME' removed.
A named `end' closes up to the matching scope; an unmatched one
closes only the innermost."
  (let ((tail (and name scopes)))
    (while (and tail (not (equal (nth 1 (car tail)) name)))
      (setq tail (cdr tail)))
    (cond (tail (cdr tail))
          (t (cdr scopes)))))

(defun lean4-sticky--build-index ()
  "Scan the buffer and return a vector of `lean4-sticky-cmd'."
  (save-excursion
    (save-restriction
      (widen)
      (let* ((starts (lean4-sticky--command-starts))
             (decl-re (concat (regexp-opt lean4-sticky-declaration-keywords 'words)
                              "\\(?:[ \t]+\\|$\\)"))
             scopes cmds)
        (while starts
          (let* ((bol (pop starts))
                 (next (or (car starts) (point-max)))
                 (end (save-excursion (goto-char next)
                                      (skip-chars-backward " \t\n" bol)
                                      (point)))
                 (cmd (lean4-sticky--make-cmd :end end :kind 'other)))
            (goto-char bol)
            (lean4-sticky--skip-preamble end)
            (setf (lean4-sticky-cmd-start cmd) (point))
            (cond
             ((looking-at (rx (or "namespace" "section") word-end (* (any " \t"))))
              (let* ((kind (if (eq (char-after) ?n) 'namespace 'section))
                     (name (progn (goto-char (match-end 0))
                                  (when (looking-at "[^ \t\n]+")
                                    (match-string-no-properties 0)))))
                (setf (lean4-sticky-cmd-kind cmd) kind
                      (lean4-sticky-cmd-name cmd) name)
                (push (list kind name (lean4-sticky-cmd-start cmd)) scopes)))
             ((looking-at (rx "end" word-end (* (any " \t"))))
              (let ((name (progn (goto-char (match-end 0))
                                 (when (looking-at "[^ \t\n]+")
                                   (match-string-no-properties 0)))))
                (setf (lean4-sticky-cmd-kind cmd) 'end
                      (lean4-sticky-cmd-name cmd) name)
                (setq scopes (lean4-sticky--pop-scope scopes name))))
             ((looking-at (rx (or "variable" "open") word-end))
              (setf (lean4-sticky-cmd-kind cmd)
                    (if (eq (char-after) ?v) 'variable 'open)))
             ((looking-at decl-re)
              (let ((keyword (match-string-no-properties 1)))
                ;; `class inductive' and `class abbrev' are classes.
                (goto-char (match-end 0))
                (when (and (equal keyword "class")
                           (looking-at (rx (or "inductive" "abbrev") word-end (+ blank))))
                  (goto-char (match-end 0)))
                ;; `instance (priority := low)', `instance [simp]'.
                (while (looking-at (rx (* blank) (or "(priority" "[")))
                  (goto-char (match-beginning 0))
                  (skip-chars-forward " \t")
                  (forward-sexp 1)
                  (skip-chars-forward " \t"))
                (setf (lean4-sticky-cmd-kind cmd) 'declaration
                      (lean4-sticky-cmd-keyword cmd) keyword
                      (lean4-sticky-cmd-name cmd)
                      (and (not (member keyword '("example")))
                           (lean4-sticky--name-at-point))
                      (lean4-sticky-cmd-stmt-end cmd)
                      (lean4-sticky--statement-end (lean4-sticky-cmd-start cmd) end)))))
            (setf (lean4-sticky-cmd-scopes cmd) scopes)
            (push cmd cmds)))
        (vconcat (nreverse cmds))))))

(defun lean4-sticky-index ()
  "Return the index of the current buffer, building it if there is none.
A stale index (from before the last change) is returned as is; it is
rebuilt when Emacs is idle."
  (unless lean4-sticky--index
    (setq lean4-sticky--index (cons (buffer-chars-modified-tick)
                                    (lean4-sticky--build-index))))
  (unless (= (car lean4-sticky--index) (buffer-chars-modified-tick))
    (lean4-sticky--schedule-rebuild))
  (cdr lean4-sticky--index))

(defun lean4-sticky--schedule-rebuild ()
  "Rebuild the index of the current buffer once Emacs is idle."
  (unless (timerp lean4-sticky--rebuild-timer)
    (let ((buf (current-buffer)))
      (setq lean4-sticky--rebuild-timer
            (run-with-idle-timer
             0.3 nil
             (lambda ()
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (setq lean4-sticky--rebuild-timer nil)
                   (setq lean4-sticky--index
                         (cons (buffer-chars-modified-tick)
                               (lean4-sticky--build-index)))
                   (lean4-sticky--update-windows)
                   (force-mode-line-update)))))))))

(defun lean4-sticky--command-at (pos)
  "Return the index of the last command starting at or before POS, or nil."
  (let* ((cmds (lean4-sticky-index))
         (lo 0) (hi (1- (length cmds))) found)
    (while (<= lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (<= (lean4-sticky-cmd-start (aref cmds mid)) pos)
            (setq found mid lo (1+ mid))
          (setq hi (1- mid)))))
    found))

(defun lean4-sticky-context (pos)
  "Return the context of POS: a plist (:scopes SCOPES :declaration CMD).
SCOPES are the namespaces and sections open at POS, outermost first,
each (KIND NAME START).  CMD is the declaration containing POS, if any."
  (let* ((cmds (lean4-sticky-index))
         (i (lean4-sticky--command-at pos))
         (cmd (and i (aref cmds i)))
         (decl (and cmd (eq (lean4-sticky-cmd-kind cmd) 'declaration)
                    (<= pos (lean4-sticky-cmd-end cmd))
                    cmd))
         (scopes (and cmd (lean4-sticky-cmd-scopes cmd))))
    ;; On an `end' line, the scope it closes still encloses point.
    (when (and cmd (eq (lean4-sticky-cmd-kind cmd) 'end) (> i 0))
      (setq scopes (lean4-sticky-cmd-scopes (aref cmds (1- i)))))
    (list :scopes (reverse scopes) :declaration decl)))

(defun lean4-sticky-variables (pos)
  "Return the `variable' commands in scope at POS, as strings, in order.
These are the `variable' commands before POS in sections and namespaces
that are still open at POS, or at top level."
  (let* ((cmds (lean4-sticky-index))
         (i (lean4-sticky--command-at pos))
         (open (and i (lean4-sticky-cmd-scopes (aref cmds i))))
         result)
    (when i
      (dotimes (j (1+ i))
        (let ((cmd (aref cmds j)))
          (when (eq (lean4-sticky-cmd-kind cmd) 'variable)
            (let* ((text (string-trim
                          (replace-regexp-in-string
                           "[ \t\n]+" " "
                           (buffer-substring-no-properties
                            (+ (lean4-sticky-cmd-start cmd) (length "variable"))
                            (lean4-sticky-cmd-end cmd)))))
                   ;; `variable ... in' applies to the next command only.
                   (one-shot (string-match-p "\\_<in\\'" text)))
              (when (if one-shot
                        (= j (1- i))
                      ;; Its innermost scope is still open (or top level).
                      (let ((s (car (lean4-sticky-cmd-scopes cmd))))
                        (or (null s) (memq s open))))
                (push (if one-shot (string-trim (substring text 0 -2)) text)
                      result)))))))
    (nreverse result)))

;;;; The header line

(defun lean4-sticky--goto-button (string pos help face)
  "Return STRING with FACE, as a button to go to POS; HELP describes it."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (event)
                  (interactive "e")
                  (select-window (posn-window (event-start event)))
                  (push-mark)
                  (goto-char pos)))
    (propertize string 'face face 'mouse-face 'highlight
                'help-echo help 'keymap map)))

(defun lean4-sticky-breadcrumbs (pos)
  "Return the breadcrumbs for POS, as a string."
  (let* ((ctx (lean4-sticky-context pos))
         (decl (plist-get ctx :declaration))
         (sep (propertize " › " 'face 'shadow))
         (parts
          (append
           ;; Unnamed sections (often one around the whole file) only
           ;; scope `variable's; they say nothing about where you are.
           (mapcar (pcase-lambda (`(,kind ,name ,start))
                     (lean4-sticky--goto-button
                      name start
                      (format "%s %s\nmouse-1: go there" kind name)
                      (if (eq kind 'namespace) 'lean4-sticky-namespace-face
                        'lean4-sticky-section-face)))
                   (seq-filter #'cadr (plist-get ctx :scopes)))
           (when decl
             (list (lean4-sticky--goto-button
                    (concat (propertize (lean4-sticky-cmd-keyword decl)
                                        'face 'lean4-sticky-keyword-face)
                            (when-let* ((name (lean4-sticky-cmd-name decl)))
                              (concat " " (propertize name 'face 'lean4-sticky-name-face))))
                    (lean4-sticky-cmd-start decl)
                    "mouse-1: go to the statement" nil))))))
    (string-join parts sep)))

(defvar-local lean4-sticky--header-cache nil
  "(KEY . STRING): the last header line and what it depends on.")

(defun lean4-sticky-header-line ()
  "Return the header line for the selected window's point.
It is cached: it changes only when point moves to another command or
in or out of a declaration, when the index is rebuilt, or when the
window's width changes."
  (let* ((pos (window-point))
         (i (lean4-sticky--command-at pos))
         (key (list lean4-sticky--index i (window-body-width)
                    (plist-get (lean4-sticky-context pos) :declaration))))
    (if (equal key (car lean4-sticky--header-cache))
        (cdr lean4-sticky--header-cache)
      (cdr (setq lean4-sticky--header-cache
                 (cons key (lean4-sticky--header-line-1 pos)))))))

(defun lean4-sticky--header-line-1 (pos)
  "Return the header line for POS."
  (let* ((pos pos)
         (crumbs (lean4-sticky-breadcrumbs pos))
         (vars (lean4-sticky-variables pos))
         (width (window-body-width nil))
         (room (- width (string-width crumbs) 4)))
    (concat
     " " crumbs
     (when (and vars (> room 12))
       (let ((text (concat "variable " (string-join vars " "))))
         (concat
          (propertize " " 'display `(space :align-to (- right ,(min room (string-width text)) 1)))
          (propertize (truncate-string-to-width text room nil nil "…")
                      'face 'lean4-sticky-variables-face
                      'help-echo (concat "In scope:\n"
                                         (mapconcat (lambda (v) (concat "variable " v))
                                                    vars "\n")))))))))

;;;; The sticky statement

(defvar-local lean4-sticky--overlays nil
  "Alist of (WINDOW . OVERLAY) of the pinned statements in this buffer.")

(defun lean4-sticky--fontified (beg end)
  "Return the text from BEG to END with only its faces, as displayed.
Font-lock faces and the faces of semantic highlighting overlays are
kept; other properties are dropped."
  (when (fboundp 'font-lock-ensure)
    (with-demoted-errors "lean4-sticky: %S" (font-lock-ensure beg end)))
  (let ((s (buffer-substring-no-properties beg end))
        (pos beg))
    (while (< pos end)
      (let ((next (min end (next-property-change pos nil end)))
            (face (or (get-text-property pos 'face) (get-text-property pos 'font-lock-face))))
        (when face
          (put-text-property (- pos beg) (- next beg) 'face face s))
        (setq pos next)))
    (dolist (ov (overlays-in beg end))
      (when (overlay-get ov 'lean4-semantic)
        (add-face-text-property (max 0 (- (overlay-start ov) beg))
                                (min (length s) (- (overlay-end ov) beg))
                                (overlay-get ov 'face) nil s)))
    s))

(defun lean4-sticky--elide (lines)
  "Return LINES cut to `lean4-sticky-max-lines', keeping the last line."
  (let ((max (max 2 lean4-sticky-max-lines))
        (n (length lines)))
    (if (<= n max)
        lines
      (append (seq-take lines (- max 2))
              (list (propertize (format "    ⋯ %d more lines" (- n (1- max)))
                                'face 'shadow))
              (last lines)))))

(defun lean4-sticky-band (decl window)
  "Return the string pinning the statement of DECL atop WINDOW."
  (let* ((text (lean4-sticky--fontified
                (save-excursion (goto-char (lean4-sticky-cmd-start decl))
                                (line-beginning-position))
                (lean4-sticky-cmd-stmt-end decl)))
         (lines (lean4-sticky--elide (split-string text "\n")))
         (map (make-sparse-keymap))
         (start (lean4-sticky-cmd-start decl))
         (band (mapconcat #'identity lines "\n")))
    (define-key map [mouse-1]
                (lambda (event)
                  (interactive "e")
                  (select-window (posn-window (event-start event)))
                  (push-mark)
                  (goto-char start)
                  (recenter 0)))
    (setq band (concat band "\n"))
    (add-face-text-property 0 (length band) 'lean4-sticky-face t band)
    (add-text-properties 0 (length band)
                         (list 'keymap map 'mouse-face 'highlight
                               'help-echo "mouse-1: go to the statement"
                               'display-line-numbers-disable t)
                         band)
    (concat band
            (if (display-graphic-p (window-frame window))
                ;; A thin rule, like the shadow under VS Code's sticky scroll.
                (concat (propertize " " 'display '(space :align-to right)
                                    'face '(:inherit lean4-sticky-separator-face
                                                     :strike-through t :height 0.4))
                        (propertize "\n" 'face '(:height 0.4)))
              (concat (propertize (make-string (max 1 (window-body-width window)) ?─)
                                  'face 'lean4-sticky-separator-face)
                      "\n")))))

(defun lean4-sticky--band-decl (window)
  "Return the declaration whose statement to pin atop WINDOW, or nil.
That is the declaration containing the window's first line, if its
first line is above it."
  (let* ((start (window-start window))
         (decl (plist-get (lean4-sticky-context start) :declaration)))
    (when (and decl
               (< (save-excursion (goto-char (lean4-sticky-cmd-start decl))
                                  (line-beginning-position))
                  start)
               (< start (lean4-sticky-cmd-end decl)))
      decl)))

(defun lean4-sticky--update-window (window)
  "Pin, move or remove the statement atop WINDOW."
  (let* ((cell (assq window lean4-sticky--overlays))
         (ov (cdr cell))
         (decl (and lean4-sticky-statement (window-live-p window)
                    (eq (window-buffer window) (current-buffer))
                    (lean4-sticky--band-decl window))))
    (if (not decl)
        (when ov
          (delete-overlay ov)
          (setq lean4-sticky--overlays (delq cell lean4-sticky--overlays)))
      (let ((start (window-start window)))
        (unless ov
          (setq ov (make-overlay start start nil t nil))
          (overlay-put ov 'window window)
          (overlay-put ov 'lean4-sticky t)
          (overlay-put ov 'priority 1000)
          (push (cons window ov) lean4-sticky--overlays))
        (unless (and (= (overlay-start ov) start)
                     (eq (overlay-get ov 'lean4-sticky-decl) decl))
          (move-overlay ov start start)
          (overlay-put ov 'lean4-sticky-decl decl)
          (overlay-put ov 'before-string (lean4-sticky-band decl window)))))))

(defun lean4-sticky--update-windows ()
  "Update the pinned statements of all windows showing this buffer."
  (dolist (cell lean4-sticky--overlays)
    (unless (and (window-live-p (car cell))
                 (eq (window-buffer (car cell)) (current-buffer)))
      (delete-overlay (cdr cell))
      (setq lean4-sticky--overlays (delq cell lean4-sticky--overlays))))
  (dolist (w (get-buffer-window-list (current-buffer) nil t))
    (lean4-sticky--update-window w)))

(defun lean4-sticky--scroll (window _start)
  "Update the statement pinned atop WINDOW, which scrolled."
  (with-current-buffer (window-buffer window)
    (when lean4-sticky-mode
      (lean4-sticky--update-window window))))

(defun lean4-sticky--post-command ()
  "Update the pinned statements after a command (e.g. after an edit)."
  (when lean4-sticky-mode
    (lean4-sticky--update-windows)))

;;;; The mode

(defconst lean4-sticky--header-element '(:eval (lean4-sticky-header-line))
  "Our part of `header-line-format'.")

;;;###autoload
(define-minor-mode lean4-sticky-mode
  "Show where you are in a Lean file.
The header line shows breadcrumbs for point, and the statement of the
declaration a window is scrolled into is pinned atop the window."
  :lighter nil
  (dolist (cell lean4-sticky--overlays) (delete-overlay (cdr cell)))
  (setq lean4-sticky--overlays nil
        lean4-sticky--index nil)
  (when (timerp lean4-sticky--rebuild-timer)
    (cancel-timer lean4-sticky--rebuild-timer)
    (setq lean4-sticky--rebuild-timer nil))
  (setq header-line-format
        (delete lean4-sticky--header-element
                (if (listp header-line-format) (copy-sequence header-line-format)
                  (list header-line-format))))
  (when (equal header-line-format '(nil)) (setq header-line-format nil))
  (remove-hook 'window-scroll-functions #'lean4-sticky--scroll t)
  (remove-hook 'post-command-hook #'lean4-sticky--post-command t)
  (when lean4-sticky-mode
    (when lean4-sticky-header
      (setq header-line-format
            (cons lean4-sticky--header-element
                  (if (listp header-line-format) header-line-format
                    (list header-line-format)))))
    (add-hook 'window-scroll-functions #'lean4-sticky--scroll nil t)
    (add-hook 'post-command-hook #'lean4-sticky--post-command nil t)
    (lean4-sticky--update-windows)))

(provide 'lean4-sticky)
;;; lean4-sticky.el ends here
