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
;;   sections and the declaration, as clickable breadcrumbs.
;;
;; - When a window is scrolled into the middle of a declaration, its
;;   whole statement is pinned in a shaded band at the top of the
;;   window, in the buffer's own colours; long statements keep their
;;   first lines and their conclusion.  Clicking the band goes to the
;;   statement.  VS Code's "sticky scroll" pins only the first line of
;;   each scope, which in Mathlib style is rarely the conclusion.  The
;;   band floats over the text in a child frame, so it needs a
;;   graphical display.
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

(defcustom lean4-sticky-fast-scroll 20
  "Hide the pinned statement while scrolling faster than this.
The unit is lines per second.  The band comes back once the scrolling
slows to three quarters of this speed or stops.  nil means never hide it."
  :type '(choice (number :tag "Lines per second")
                 (const :tag "Never hide" nil)))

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
  (concat " " (lean4-sticky-breadcrumbs pos)))

;;;; The sticky statement

;; The band floats over the top of the window in a child frame, the way
;; VS Code draws its sticky lines over the editor.  Text in the window
;; itself (an overlay string, say) would push the buffer down whenever
;; the band appeared or changed size, and line-wise scrolling would step
;; through the band's rows instead of the buffer's.  Child frames need a
;; graphical display; on a terminal only the header line is shown.
;;
;; The window system draws a child frame separately from the text under
;; it.  Scrolled fast, a file of short declarations would show, resize
;; and hide the band many times a second, out of step with the text, so
;; the band stays hidden until the scrolling settles.

(defvar lean4-sticky--bands nil
  "Alist of (WINDOW . STATE) for the bands, in all buffers.
STATE is a plist: :buffer, the buffer WINDOW showed; :frame, the child
frame; :band-buffer, the buffer it shows; :key, what it shows;
:height, its height in pixels; :geometry, where it is.")

(defvar-local lean4-sticky--band-window nil
  "In a band's buffer: the window the band belongs to.")

(defvar-local lean4-sticky--band-target nil
  "In a band's buffer: where clicking the band goes.")

(defvar-local lean4-sticky--last-start nil
  "The selected window's start before the current command.")

(defvar lean4-sticky--pending nil
  "Windows whose band to update once redisplay is done.")

(defvar lean4-sticky--pending-timer nil)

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

(defun lean4-sticky--max-lines (window)
  "Return the most lines of a band atop WINDOW.
That is `lean4-sticky-max-lines', but at most a third of the window."
  (max 2 (min lean4-sticky-max-lines
              (/ (window-body-height window) 3))))

(defun lean4-sticky--elide (lines max)
  "Return LINES cut to MAX lines, keeping the last line.
LINES are (LINE-NUMBER . TEXT); the marker for the elided lines has no
line number."
  (let ((n (length lines)))
    (if (<= n max)
        lines
      (append (seq-take lines (- max 2))
              (list (cons nil (propertize (format "    ⋯ %d more lines" (- n (1- max)))
                                          'face 'shadow)))
              (last lines)))))

(defun lean4-sticky--decl-bol (decl)
  "Return the start of the line where DECL begins."
  (save-excursion (goto-char (lean4-sticky-cmd-start decl))
                  (line-beginning-position)))

(defun lean4-sticky--band-rows (decl window)
  "Return how many lines the band for DECL has atop WINDOW."
  (min (count-lines (lean4-sticky--decl-bol decl) (lean4-sticky-cmd-stmt-end decl))
       (lean4-sticky--max-lines window)))

(defun lean4-sticky--line-number (window line)
  "Return the number of LINE, formatted like WINDOW's line numbers.
Return \"\" if WINDOW has none.
LINE nil gives a blank of the same width."
  (with-selected-window window
    (if (not display-line-numbers)
        ""
      (let* ((area (line-number-display-width t))
             (cw (default-font-width))
             (num (if line (number-to-string line) "")))
        (concat (propertize " " 'display
                            `(space :align-to (,(max 0 (- area (* (1+ (length num)) cw))))))
                (propertize num 'face 'line-number)
                (propertize " " 'display `(space :align-to (,area))))))))

(defun lean4-sticky-band (decl window)
  "Return the string pinning the statement of DECL atop WINDOW."
  (let* ((beg (lean4-sticky--decl-bol decl))
         (first (line-number-at-pos beg))
         (i -1)
         (lines (lean4-sticky--elide
                 (mapcar (lambda (text) (cons (+ first (cl-incf i)) text))
                         (split-string (lean4-sticky--fontified
                                        beg (lean4-sticky-cmd-stmt-end decl))
                                       "\n"))
                 (lean4-sticky--max-lines window)))
         (band (mapconcat (lambda (cell)
                            (concat (lean4-sticky--line-number window (car cell))
                                    (cdr cell)))
                          lines "\n")))
    (add-face-text-property 0 (length band) 'lean4-sticky-face t band)
    band))

(defun lean4-sticky--band-decl (window &optional start)
  "Return the declaration whose statement to pin atop WINDOW, or nil.
That is the declaration containing the window's first line, or START,
if its first line is above it."
  (let* ((start (or start (window-start window)))
         (decl (plist-get (lean4-sticky-context start) :declaration)))
    (when (and decl
               (< (lean4-sticky--decl-bol decl) start)
               (< start (lean4-sticky-cmd-end decl)))
      decl)))

(defun lean4-sticky-band-string (window)
  "Return the band to pin atop WINDOW, or nil."
  (when-let* ((decl (and lean4-sticky-statement (lean4-sticky--band-decl window))))
    (lean4-sticky-band decl window)))

;;;;; The child frame

(defvar lean4-sticky-band-map
  (let ((map (make-sparse-keymap)))
    (define-key map [down-mouse-1] #'ignore)
    (define-key map [mouse-1] #'lean4-sticky-band-click)
    (dolist (key '(wheel-up wheel-down wheel-left wheel-right
                   mouse-4 mouse-5 mouse-6 mouse-7))
      (dolist (mod '("" "C-" "M-" "S-"))
        (define-key map (vector (intern (concat mod (symbol-name key))))
                    #'lean4-sticky-band-scroll)))
    map)
  "Keymap of the band: clicks go to the statement, the wheel scrolls.")

(defun lean4-sticky--event-window (event)
  "Return the window under the band EVENT happened in, or nil."
  (let* ((w (posn-window (event-start event)))
         (window (and (windowp w)
                      (buffer-local-value 'lean4-sticky--band-window (window-buffer w)))))
    (and (window-live-p window) window)))

(defun lean4-sticky--refocus (window)
  "Select WINDOW's frame again if a click selected a band's frame."
  (unless (eq (selected-frame) (window-frame window))
    (select-frame-set-input-focus (window-frame window))))

(defun lean4-sticky-band-click (event)
  "Go to the statement shown in the band clicked in EVENT."
  (interactive "e")
  (when-let* ((window (lean4-sticky--event-window event))
              (target (buffer-local-value 'lean4-sticky--band-target
                                          (window-buffer (posn-window (event-start event))))))
    (lean4-sticky--refocus window)
    (select-window window)
    (push-mark)
    (goto-char target)
    (recenter 0)))

(defun lean4-sticky-band-scroll (event)
  "Scroll the window under the band as the wheel EVENT would."
  (interactive "e")
  (when-let* ((window (lean4-sticky--event-window event)))
    (let* ((posn (copy-sequence (event-start event)))
           (start (window-start window)))
      (setcar posn window)
      (setcar (nthcdr 1 posn) start)
      (when (> (length posn) 5) (setcar (nthcdr 5 posn) start))
      (let* ((event (append (list (car event) posn) (nthcdr 2 event)))
             (command (with-current-buffer (window-buffer window)
                        (key-binding (vector (car event))))))
        (lean4-sticky--refocus window)
        (when (commandp command)
          (setq last-input-event event)
          (with-selected-window window
            (call-interactively command nil (vector event))
            (when lean4-sticky-mode
              (lean4-sticky--keep-point-visible window t)
              (lean4-sticky--update-window window))))))))

(defun lean4-sticky--band-buffer (window)
  "Return a new buffer for the band atop WINDOW."
  (let ((buf (generate-new-buffer " *lean4-sticky*" t)))
    (with-current-buffer buf
      (setq-local mode-line-format nil
                  header-line-format nil
                  tab-line-format nil
                  cursor-type nil
                  cursor-in-non-selected-windows nil
                  truncate-lines t
                  display-line-numbers nil
                  show-trailing-whitespace nil
                  lean4-sticky--band-window window)
      (use-local-map lean4-sticky-band-map))
    buf))

(defun lean4-sticky--make-frame (window buffer)
  "Return a hidden child frame of WINDOW's frame showing BUFFER."
  (let* ((parent (window-frame window))
         (after-make-frame-functions nil)
         (before-make-frame-hook nil)
         (frame (make-frame
                 `((parent-frame . ,parent)
                   (minibuffer . ,(minibuffer-window parent))
                   (visibility . nil)
                   (no-accept-focus . t)
                   (no-focus-on-map . t)
                   (undecorated . t)
                   (no-other-frame . t)
                   (no-special-glyphs . t)
                   (skip-taskbar . t)
                   (unsplittable . t)
                   (desktop-dont-save . t)
                   (internal-border-width . 0)
                   (child-frame-border-width . 0)
                   (left-fringe . 0)
                   (right-fringe . 0)
                   (vertical-scroll-bars . nil)
                   (horizontal-scroll-bars . nil)
                   (menu-bar-lines . 0)
                   (tool-bar-lines . 0)
                   (tab-bar-lines . 0)
                   (font . ,(frame-parameter parent 'font))
                   (cursor-type . nil)
                   (width . 20)
                   (height . 1)
                   (lean4-sticky . t)))))
    (let ((root (frame-root-window frame)))
      (set-window-buffer root buffer)
      (set-window-dedicated-p root t))
    frame))

(defun lean4-sticky--delete-band (cell)
  "Delete the band of CELL, an element of `lean4-sticky--bands'."
  (let ((frame (plist-get (cdr cell) :frame))
        (buf (plist-get (cdr cell) :band-buffer)))
    (when (frame-live-p frame) (delete-frame frame))
    (when (buffer-live-p buf) (kill-buffer buf)))
  (setq lean4-sticky--bands (delq cell lean4-sticky--bands)))

(defun lean4-sticky--hide (window)
  "Hide the band atop WINDOW, if any."
  (when-let* ((frame (plist-get (cdr (assq window lean4-sticky--bands)) :frame)))
    (when (and (frame-live-p frame) (frame-visible-p frame))
      (make-frame-invisible frame))))

(defun lean4-sticky--fill (buf band window)
  "Put BAND and a rule under it in BUF, shown in WINDOW's band frame.
Return (TEXT-END TEXT-HEIGHT LAST-LINE-HEIGHT): where the text ends,
and its height and that of its last line, in pixels."
  (let ((rule (propertize " \n" 'face `(:background ,(or (face-foreground 'lean4-sticky-separator-face
                                                                          (window-frame window) t)
                                                         "grey50")
                                       :extend t))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert band)
        (let ((end (point)))
          ;; The frame is cut just below the rule's first pixel row.
          (insert "\n" rule)
          (goto-char (point-min))
          (let* ((w (get-buffer-window buf t))
                 (height (cdr (window-text-pixel-size w (point-min) end 100000 100000)))
                 (above (cdr (window-text-pixel-size
                              w (point-min) (save-excursion (goto-char end) (line-beginning-position))
                              100000 100000 nil t))))
            (list end height (- height above))))))))

(defun lean4-sticky--show (window decl)
  "Show the statement of DECL in the band atop WINDOW."
  (let* ((cell (or (assq window lean4-sticky--bands)
                   (car (push (list window) lean4-sticky--bands))))
         (state (cdr cell))
         (frame (plist-get state :frame))
         (buf (plist-get state :band-buffer))
         (parent (window-frame window))
         (fringes (window-fringes window))
         ;; Cover the fringes too, so no wrap arrows peek out beside it.
         (edges (window-inside-pixel-edges window))
         (left (- (nth 0 edges) (nth 0 fringes)))
         (width (- (nth 2 edges) (nth 0 edges))) ; the frame's fringes come on top
         (bg (face-background 'lean4-sticky-face parent 'default))
         (key (list decl bg width fringes
                    (with-selected-window window
                      (and display-line-numbers (line-number-display-width t)))
                    face-remapping-alist line-spacing (face-foreground 'lean4-sticky-separator-face parent t))))
    (unless (buffer-live-p buf)
      (setq buf (lean4-sticky--band-buffer window)
            state nil))
    (unless (and (frame-live-p frame) (eq (frame-parent frame) parent))
      (when (frame-live-p frame) (delete-frame frame))
      (setq frame (lean4-sticky--make-frame window buf)
            state nil))
    (unless (equal key (plist-get state :key))
      (let ((remap face-remapping-alist)
            (spacing line-spacing)
            (target (lean4-sticky-cmd-start decl)))
        (with-current-buffer buf
          (setq-local face-remapping-alist remap
                      line-spacing spacing
                      lean4-sticky--band-target target)))
      (unless (equal bg (frame-parameter frame 'background-color))
        (set-frame-parameter frame 'background-color bg)
        (set-face-background 'fringe bg frame))
      (modify-frame-parameters frame `((left-fringe . ,(nth 0 fringes))
                                       (right-fringe . ,(nth 1 fringes))))
      (let ((frame-resize-pixelwise t)
            (window-min-width 1))
        (set-frame-width frame width nil t))
      (cl-destructuring-bind (end height last)
          (lean4-sticky--fill buf (lean4-sticky-band decl window) window)
        (setq state (list :key key :text-end end :text-height height
                          :last-height last :pad 0))))
    ;; Snap the band's bottom to a row boundary in the window, so no
    ;; row peeks out half hidden: rows of symbols are often taller.
    (let* ((height (cdr (lean4-sticky--cover window (window-start window)
                                             (1+ (plist-get state :text-height)))))
           (pad (max 0 (- height 1 (plist-get state :text-height)))))
      (unless (eql pad (plist-get state :pad))
        (with-current-buffer buf
          (with-silent-modifications
            (let ((end (plist-get state :text-end)))
              (if (> pad 0)
                  ;; Below the last line (`line-height' would add it above).
                  (put-text-property end (1+ end) 'line-spacing pad)
                (remove-text-properties end (1+ end) '(line-spacing nil)))))))
      (let ((geometry (list left (nth 1 edges) width height)))
        (unless (equal geometry (plist-get state :geometry))
          (let ((frame-resize-pixelwise t)
                ;; Else a frame is at least 4 lines tall.
                (window-min-height 1)
                (window-min-width 1))
            (set-frame-size frame width height t)
            (set-frame-position frame left (nth 1 edges))))
        (setcdr cell (append (list :buffer (current-buffer) :frame frame :band-buffer buf
                                   :decl decl :pad pad :geometry geometry)
                             state))))
    (unless (frame-visible-p frame)
      (make-frame-visible frame))))

(defconst lean4-sticky--scroll-span 0.4
  "Seconds over which the scrolling speed is measured.")

(defun lean4-sticky--scrolling-fast-p (window)
  "Return non-nil if WINDOW is scrolling fast, noting where it is now.
See `lean4-sticky-fast-scroll'.  One or two jumps, however long, are
not fast scrolling.  The `lean4-sticky-scroll' parameter of WINDOW
holds (BUFFER START FAST . LOG), LOG being the recent scrolls, each
\(TIME . LINES)."
  (let* ((now (float-time))
         (buf (window-buffer window))
         (start (window-start window))
         (state (window-parameter window 'lean4-sticky-scroll))
         (same (eq (nth 0 state) buf))
         (log (and same
                   (seq-filter (lambda (e) (< (- now (car e)) lean4-sticky--scroll-span))
                               (nthcdr 3 state)))))
    (when (and same (/= start (nth 1 state)))
      (push (cons now (with-current-buffer buf (count-lines (nth 1 state) start))) log))
    (let* ((speed (/ (apply #'+ (mapcar #'cdr log)) lean4-sticky--scroll-span))
           (fast (and lean4-sticky-fast-scroll
                      (if (and same (nth 2 state))
                          (> speed (* 0.75 lean4-sticky-fast-scroll))
                        (and (nthcdr 2 log) (> speed lean4-sticky-fast-scroll))))))
      (set-window-parameter window 'lean4-sticky-scroll `(,buf ,start ,fast . ,log))
      fast)))

(defvar lean4-sticky--settle-timer nil
  "Timer to bring back the bands hidden during fast scrolling.")

(defun lean4-sticky--settle ()
  "Bring back the bands of windows whose fast scrolling is over."
  (setq lean4-sticky--settle-timer nil)
  (dolist (window (window-list-1 nil 'no-minibuf t))
    (when (nth 2 (window-parameter window 'lean4-sticky-scroll))
      (with-current-buffer (window-buffer window)
        (when lean4-sticky-mode
          (lean4-sticky--update-window window)
          ;; While the band was hidden its height was only estimated.
          (when (and lean4-sticky-statement
                     (eq window (selected-window))
                     (not (nth 2 (window-parameter window 'lean4-sticky-scroll))))
            (lean4-sticky--keep-point-visible window t)))))))

(defun lean4-sticky--update-window (window)
  "Show, update or hide the band atop WINDOW.
It is hidden while WINDOW scrolls fast; see `lean4-sticky-fast-scroll'."
  (let ((decl (and lean4-sticky-statement
                   (window-live-p window)
                   (eq (window-buffer window) (current-buffer))
                   (display-graphic-p (window-frame window))
                   (>= (window-body-height window) 6)
                   (if (lean4-sticky--scrolling-fast-p window)
                       (progn
                         (unless lean4-sticky--settle-timer
                           (setq lean4-sticky--settle-timer
                                 (run-with-timer 0.05 nil #'lean4-sticky--settle)))
                         nil)
                     (lean4-sticky--band-decl window)))))
    (if decl
        (lean4-sticky--show window decl)
      (lean4-sticky--hide window))))

(defun lean4-sticky--update-windows ()
  "Update the bands of all windows showing this buffer."
  (dolist (w (get-buffer-window-list (current-buffer) nil t))
    (lean4-sticky--update-window w)))

(defun lean4-sticky--cleanup (&rest _)
  "Delete the bands of dead windows, and of windows now on another buffer."
  (dolist (cell lean4-sticky--bands)
    (let ((buf (plist-get (cdr cell) :buffer)))
      (unless (and (window-live-p (car cell))
                   (buffer-live-p buf)
                   (eq (window-buffer (car cell)) buf)
                   (buffer-local-value 'lean4-sticky-mode buf))
        (lean4-sticky--delete-band cell)))))

(defun lean4-sticky--run-pending ()
  "Update the bands of the windows redisplay scrolled or resized."
  (setq lean4-sticky--pending-timer nil)
  (let ((windows lean4-sticky--pending))
    (setq lean4-sticky--pending nil)
    (dolist (w windows)
      (when (window-live-p w)
        (with-current-buffer (window-buffer w)
          (when lean4-sticky-mode
            (lean4-sticky--update-window w)))))))

(defun lean4-sticky--schedule (window &rest _)
  "Update WINDOW's band once redisplay is done.
Frames are not resized or moved from inside redisplay."
  (when (and (window-live-p window)
             (display-graphic-p (window-frame window)))
    (cl-pushnew window lean4-sticky--pending)
    (unless lean4-sticky--pending-timer
      (setq lean4-sticky--pending-timer
            (run-with-timer 0 nil #'lean4-sticky--run-pending)))))

;;;;; Keeping point out from under the band

(defun lean4-sticky--cover (window start height)
  "Return the first row of WINDOW at least HEIGHT pixels below START.
That is, were the window to start at START.  The value is (POS . Y):
the row's start, and its distance from START in pixels."
  (with-current-buffer (window-buffer window)
    (save-excursion
      (goto-char start)
      (let ((y 0))
        (while (and (< y height) (< (point) (point-max)))
          (vertical-motion 1 window)
          (setq y (cdr (window-text-pixel-size window start (point) nil nil nil t))))
        (cons (point) y)))))

(defun lean4-sticky--band-height (window decl)
  "Return the height in pixels of the band for DECL atop WINDOW.
Estimated from its number of lines if it isn't shown."
  (let ((state (cdr (assq window lean4-sticky--bands))))
    (if (eq (plist-get state :decl) decl)
        (1+ (plist-get state :text-height))
      (+ (* (lean4-sticky--band-rows decl window)
            (with-selected-window window (default-line-height)))
         (if (display-graphic-p (window-frame window)) 1 0)))))

(defun lean4-sticky--uncovered (window start)
  "Return where WINDOW's first row below the band is, if it started at START."
  (let ((decl (lean4-sticky--band-decl window start)))
    (if (not decl)
        start
      (car (lean4-sticky--cover window start (lean4-sticky--band-height window decl))))))

(defun lean4-sticky--scroll-command-p (command)
  "Whether COMMAND scrolls (the wheel, \\[scroll-up-command], ...)."
  (and (symbolp command)
       (or (get command 'scroll-command)
           (string-match-p "scroll" (symbol-name command)))))

(defun lean4-sticky--keep-point-visible (window &optional scrolled)
  "Keep point in WINDOW from hiding under its band.
After a scroll (SCROLLED, or a scroll command moved the window start),
point moves down below the band; otherwise the window scrolls back just
enough, as `scroll-conservatively' would have it scroll."
  (let* ((start (window-start window))
         (pt (window-point window))
         (scrolled (or scrolled
                       (and (lean4-sticky--scroll-command-p this-command)
                            (not (eql start lean4-sticky--last-start)))))
         (limit (lean4-sticky--uncovered window start)))
    (cond
     ((>= pt limit))                   ; visible, or below the window
     (scrolled
      (when (>= pt start)
        (let* ((col (save-excursion (goto-char pt) (current-column)))
               (to (save-excursion (goto-char limit) (move-to-column col) (point))))
          (set-window-point window to)
          (when (eq window (selected-window)) (goto-char to)))))
     ((or (>= pt start)
          ;; Point moved above the window: scroll only if Emacs would
          ;; have scrolled rather than recentred.
          (<= (count-lines pt start) scroll-conservatively))
      (let ((s (save-excursion (goto-char pt) (vertical-motion 0 window) (point))))
        (catch 'found
          (dotimes (_ (+ 4 (* 3 lean4-sticky-max-lines)))
            (when (<= (lean4-sticky--uncovered window s) pt)
              (set-window-start window s)
              (throw 'found t))
            (when (<= s (point-min)) (throw 'found nil))
            (setq s (save-excursion (goto-char s) (vertical-motion -1 window) (point))))))))))

(defun lean4-sticky--pre-command ()
  "Remember the window start before a command."
  (setq lean4-sticky--last-start (window-start)))

(defun lean4-sticky--post-command ()
  "Update the bands after a command; keep point out from under them."
  (when lean4-sticky-mode
    (let ((w (selected-window)))
      (when (and lean4-sticky-statement
                 (eq (window-buffer w) (current-buffer))
                 (display-graphic-p (window-frame w)))
        (lean4-sticky--keep-point-visible w)))
    (lean4-sticky--update-windows)))

;;;; The mode

(defconst lean4-sticky--header-element '(:eval (lean4-sticky-header-line))
  "Our part of `header-line-format'.")

(defun lean4-sticky--delete-buffer-bands ()
  "Delete the bands of the windows showing this buffer."
  (let ((buf (current-buffer)))
    (dolist (cell lean4-sticky--bands)
      (when (eq (plist-get (cdr cell) :buffer) buf)
        (lean4-sticky--delete-band cell)))))

;;;###autoload
(define-minor-mode lean4-sticky-mode
  "Show where you are in a Lean file.
The header line shows breadcrumbs for point, and the statement of the
declaration a window is scrolled into is pinned atop the window."
  :lighter nil
  (lean4-sticky--delete-buffer-bands)
  (setq lean4-sticky--index nil)
  (when (timerp lean4-sticky--rebuild-timer)
    (cancel-timer lean4-sticky--rebuild-timer)
    (setq lean4-sticky--rebuild-timer nil))
  (setq header-line-format
        (delete lean4-sticky--header-element
                (if (listp header-line-format) (copy-sequence header-line-format)
                  (list header-line-format))))
  (when (equal header-line-format '(nil)) (setq header-line-format nil))
  (remove-hook 'window-scroll-functions #'lean4-sticky--schedule t)
  (remove-hook 'window-size-change-functions #'lean4-sticky--schedule t)
  (remove-hook 'pre-command-hook #'lean4-sticky--pre-command t)
  (remove-hook 'post-command-hook #'lean4-sticky--post-command t)
  (remove-hook 'kill-buffer-hook #'lean4-sticky--delete-buffer-bands t)
  (when lean4-sticky-mode
    (when lean4-sticky-header
      (setq header-line-format
            (cons lean4-sticky--header-element
                  (if (listp header-line-format) header-line-format
                    (list header-line-format)))))
    (add-hook 'window-scroll-functions #'lean4-sticky--schedule nil t)
    (add-hook 'window-size-change-functions #'lean4-sticky--schedule nil t)
    (add-hook 'pre-command-hook #'lean4-sticky--pre-command nil t)
    (add-hook 'post-command-hook #'lean4-sticky--post-command nil t)
    (add-hook 'kill-buffer-hook #'lean4-sticky--delete-buffer-bands nil t)
    (add-hook 'window-buffer-change-functions #'lean4-sticky--cleanup)
    (lean4-sticky--update-windows)))

(provide 'lean4-sticky)
;;; lean4-sticky.el ends here
