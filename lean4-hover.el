;;; lean4-hover.el --- Hover popups in Lean buffers, like the infoview's -*- lexical-binding: t -*-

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

;; Rest the mouse on a term in a Lean buffer and, as in the infoview,
;; the whole term is highlighted and a popup below it shows its type
;; and documentation, from Lean's `textDocument/hover'.  The popup
;; takes the theme's colours and draws the signature with Lean's own
;; highlighting; moving the mouse off the term, or any key, closes it.
;; The mouse may move into the popup, to scroll it or follow a link.
;;
;; `lean4-hover-popup' can also show it for the term at point, after
;; point rests there.  The popup is a child frame, so it needs a
;; graphical display.
;;
;; Names in backticks in a docstring are looked up too; see
;; lean4-docstring.el.
;;
;; See "Watching the mouse" below for how the mouse is followed
;; without disturbing other modes or the infoview.

;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'jsonrpc)
(require 'lean4-docstring)
(require 'lean4-syntax)
(require 'lean4-util)

(defgroup lean4-hover nil
  "Hover popups in Lean buffers."
  :group 'lean4)

(defcustom lean4-hover-popup 'mouse
  "When to show the type and documentation of a term in a popup.
`mouse' when the mouse rests on it, `point' when point rests on it,
`both', or nil for never.  Eldoc shows the same at point in the
echo area either way."
  :type '(choice (const :tag "Mouse" mouse)
                 (const :tag "Point" point)
                 (const :tag "Mouse and point" both)
                 (const :tag "Never" nil)))

(defcustom lean4-hover-delay 0.5
  "Seconds the mouse (or point) must rest on a term before its popup."
  :type 'number)

(defcustom lean4-hover-max-width 80
  "Widest the hover popup gets, in characters."
  :type 'integer)

(defcustom lean4-hover-max-height 20
  "Tallest the hover popup gets, in lines; longer docs scroll."
  :type 'integer)

(defface lean4-hover-highlight-face
  '((t :inherit region))
  "Face of the term whose popup is shown, as the infoview highlights it."
  :group 'lean4-hover)

(defface lean4-hover-border-face
  '((t :inherit shadow))
  "Face whose foreground is the hover popup's border."
  :group 'lean4-hover)

(defface lean4-hover-rule-face
  '((t :inherit shadow))
  "Face of the rules between the parts of a hover popup."
  :group 'lean4-hover)

(defface lean4-hover-code-face
  '((t :inherit fixed-pitch))
  "Face added to code in a hover popup."
  :group 'lean4-hover)

;;;; Rendering Lean's Markdown

(defvar-local lean4-hover-mode nil)

(defun lean4-hover--fontify (code)
  "Return the Lean CODE with Lean's syntax highlighting as `face' properties."
  (with-temp-buffer
    (set-syntax-table lean4-syntax-table)
    (setq-local font-lock-defaults lean4-font-lock-defaults)
    (insert code)
    (font-lock-set-defaults)
    (font-lock-ensure)
    (let ((text (buffer-string)))
      (add-face-text-property 0 (length text) 'lean4-hover-code-face t text)
      text)))

(defun lean4-hover--link (text url)
  "Return TEXT as a button that opens URL."
  (let ((map (make-sparse-keymap))
        (open (lambda () (interactive) (browse-url url))))
    (define-key map [mouse-1] open)
    (define-key map (kbd "RET") open)
    (propertize text 'face 'link 'mouse-face 'highlight 'keymap map
                'help-echo url 'follow-link t)))

(defun lean4-hover--inline (text)
  "Render the inline Markdown of TEXT: code, links, bold and italics."
  (let ((pos 0) (parts nil)
        (re (concat "`\\([^`]+\\)`"                       ; 1 code
                    "\\|\\[\\([^]]+\\)\\](\\([^)]+\\))"    ; 2 3 link
                    "\\|\\*\\*\\([^*]+\\)\\*\\*"           ; 4 bold
                    "\\|\\*\\([^* ][^*]*\\)\\*"            ; 5 italic
                    "\\|\\_<_\\([^_ ][^_]*\\)_\\_>")))     ; 6 italic
    (while (string-match re text pos)
      (push (substring text pos (match-beginning 0)) parts)
      (setq pos (match-end 0))
      ;; Font-locking code clobbers the match data: read it all first.
      (push (save-match-data
              (cond ((match-beginning 1) (propertize (lean4-hover--fontify (match-string 1 text))
                                                      'lean4-hover-code t))
                  ((match-beginning 2) (lean4-hover--link (match-string 2 text) (match-string 3 text)))
                  ((match-beginning 4) (propertize (match-string 4 text) 'face 'bold))
                  ((match-beginning 5) (propertize (match-string 5 text) 'face 'italic))
                  (t (propertize (match-string 6 text) 'face 'italic))))
            parts))
    (push (substring text pos) parts)
    (apply #'concat (nreverse parts))))

(defun lean4-hover--rule (width)
  "Return a horizontal rule WIDTH characters wide."
  (propertize (make-string width ?─) 'face 'lean4-hover-rule-face))

(defun lean4-hover-render (markdown width)
  "Return Lean's hover MARKDOWN as text for a popup WIDTH characters wide.
Code blocks get Lean's highlighting, `***' becomes a rule, and
paragraphs are refilled to WIDTH."
  (let ((lines (split-string markdown "\n"))
        (blocks nil) (para nil))
    (cl-flet ((flush ()
                (when para
                  (push (list 'para (mapconcat #'identity (nreverse para) " ")) blocks)
                  (setq para nil))))
      (while lines
        (let ((line (pop lines)))
          (cond
           ((string-match "\\`[ \t]*```" line)
            (flush)
            (let (code)
              (while (and lines (not (string-match-p "\\`[ \t]*```" (car lines))))
                (push (pop lines) code))
              (pop lines)
              (push (list 'code (mapconcat #'identity (nreverse code) "\n")) blocks)))
           ((string-match-p "\\`[ \t]*\\(\\*\\*\\*+\\|---+\\|___+\\)[ \t]*\\'" line)
            (flush)
            (push (list 'rule) blocks))
           ((string-match-p "\\`[ \t]*\\'" line)
            (flush))
           ((string-match "\\`\\(#+\\)[ \t]+\\(.*\\)" line)
            (flush)
            (push (list 'heading (match-string 2 line)) blocks))
           ((string-match "\\`[ \t]*\\([-*+]\\|[0-9]+\\.\\)[ \t]+" line)
            (flush)
            (push line para))
           (t (push (string-trim-left line) para)))))
      (flush))
    ;; Drop rules at the ends (Lean ends some hovers with one).
    (setq blocks (nreverse blocks))
    (while (eq (car (car blocks)) 'rule) (pop blocks))
    (setq blocks (nreverse blocks))
    (while (eq (car (car blocks)) 'rule) (pop blocks))
    (setq blocks (nreverse blocks))
    (with-temp-buffer
      (let ((fill-column width) (previous nil))
        (dolist (block blocks)
          (when previous
            (insert (if (or (eq previous 'rule) (eq (car block) 'rule)) "\n" "\n\n")))
          (pcase block
            (`(code ,code) (insert (lean4-hover--fontify code)))
            (`(rule) (insert (lean4-hover--rule width)))
            (`(heading ,text) (insert (propertize (lean4-hover--inline text) 'face 'bold)))
            (`(para ,text)
             (let ((start (point))
                   ;; Never break a line inside a code span.
                   (fill-nobreak-predicate
                    (list (lambda () (and (get-text-property (point) 'lean4-hover-code)
                                          (> (point) (point-min))
                                          (get-text-property (1- (point)) 'lean4-hover-code))))))
               (insert (lean4-hover--inline text))
               (fill-region start (point)))))
          (setq previous (car block))))
      (buffer-string))))

;;;; The popup

(defvar lean4-hover--frame nil
  "The child frame showing hover popups, reused between them.")

(defvar lean4-hover--overlay nil
  "Overlay highlighting the term whose popup is shown.")

(defvar lean4-hover--shown nil
  "Where the shown popup belongs: (SOURCE WINDOW BEG END), or nil.
SOURCE is `mouse' or `point'.")

(defconst lean4-hover--buffer-name " *lean4-hover*")

(defvar lean4-hover--resting nil
  "Where the mouse rests: (WINDOW BEG END POS), or nil.
BEG..END is the symbol under it, so moving within it keeps the delay.")

(defvar lean4-hover--rest-timer nil
  "Timer asking Lean about the term the mouse rests on.")

(defvar lean4-hover--tracking nil
  "Non-nil while mouse motion is tracked: (OLD-TRACK-MOUSE OLD-BINDING).")


(defun lean4-hover--color (face attribute fallback)
  "Return FACE's ATTRIBUTE as a colour, or FALLBACK."
  (let ((color (face-attribute face attribute nil t)))
    (if (and (stringp color) (not (string-prefix-p "unspecified" color))) color fallback)))

(defun lean4-hover--popup-buffer (name)
  "Return the buffer called NAME, set up to be shown in a popup."
  (let ((buffer (get-buffer-create name)))
    (with-current-buffer buffer
      (setq-local mode-line-format nil
                  header-line-format nil
                  tab-line-format nil
                  cursor-type nil
                  truncate-lines t
                  left-margin-width 1
                  right-margin-width 1
                  buffer-read-only t))
    buffer))

(defun lean4-hover--make-frame (parent name)
  "Return a hidden child frame of PARENT, for the buffer called NAME."
  (let* ((after-make-frame-functions nil)
         (before-make-frame-hook nil)
         (buffer (lean4-hover--popup-buffer name))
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
                   (internal-border-width . 1)
                   (child-frame-border-width . 1)
                   (left-fringe . 0)
                   (right-fringe . 0)
                   (vertical-scroll-bars . nil)
                   (horizontal-scroll-bars . nil)
                   (menu-bar-lines . 0)
                   (tool-bar-lines . 0)
                   (tab-bar-lines . 0)
                   (cursor-type . nil)
                   (width . 20)
                   (height . 1)
                   (lean4-hover . t)))))
    (let ((root (frame-root-window frame)))
      (set-window-buffer root buffer)
      (set-window-dedicated-p root t))
    ;; Should the popup get the focus anyway, keys still go to PARENT.
    (redirect-frame-focus frame parent)
    frame))

(defun lean4-hover--frame-for (frame parent name)
  "Return FRAME if it is a popup of PARENT, or else a new one.
It shows the buffer called NAME."
  (if (and (frame-live-p frame) (eq (frame-parent frame) parent))
      frame
    (when (frame-live-p frame) (delete-frame frame))
    (lean4-hover--make-frame parent name)))

(defun lean4-hover--place (frame window pos max-width max-height &optional min-width)
  "Give FRAME the theme's colours, and put it below POS in WINDOW.
It goes above if there is no room, and is as large as its text, up to
MAX-WIDTH characters and MAX-HEIGHT lines, and at least MIN-WIDTH
characters wide."
  (let* ((parent (window-frame window))
         (popup-window (frame-root-window frame))
         (bg (lean4-hover--color 'default :background "white"))
         (fg (lean4-hover--color 'default :foreground "black"))
         (border (lean4-hover--color 'lean4-hover-border-face :foreground fg)))
    ;; The theme may have changed since the last popup.
    (modify-frame-parameters frame `((background-color . ,bg) (foreground-color . ,fg)
                                     (font . ,(frame-parameter parent 'font))))
    (dolist (face '(child-frame-border internal-border))
      (when (facep face) (set-face-background face border frame)))
    (let* ((size (window-text-pixel-size popup-window nil nil 10000 10000 t))
           (char-width (frame-char-width frame))
           ;; The side margins, the borders and a character of slack.
           (margins (+ (* 3 char-width) 4))
           (width (min (+ (max (car size) (* (or min-width 0) char-width)) margins)
                       (+ (* max-width char-width) margins)
                       (- (frame-inner-width parent) 2)))
           (edges (window-inside-pixel-edges window))
           (posn (posn-at-point pos window))
           (xy (and posn (posn-x-y posn)))
           ;; POSN has a height of 0 when FRAME has only just been made.
           (line-height (with-selected-window window
                          (save-excursion (goto-char pos) (line-pixel-height))))
           (x (+ (nth 0 edges) (or (car xy) 0)))
           (top (+ (nth 1 edges) (or (cdr xy) 0)))
           (below (+ top line-height))
           (room-below (- (frame-inner-height parent) below))
           (room-above (- top 2))
           (height (min (cdr size)
                        (* max-height (frame-char-height frame))
                        (max room-below room-above)))
           (y (if (<= height room-below) below (- top height 2)))
           ;; Else a frame is at least 4 lines tall.
           (window-min-height 1)
           (frame-resize-pixelwise t))
      (set-frame-size frame width height t)
      (set-frame-position frame (max 0 (min x (- (frame-inner-width parent) width 2))) y))))

(defun lean4-hover--highlight (window beg end)
  "Highlight BEG..END in WINDOW only, and return the overlay."
  (let ((overlay (make-overlay beg end (window-buffer window))))
    (overlay-put overlay 'face 'lean4-hover-highlight-face)
    (overlay-put overlay 'window window)
    (overlay-put overlay 'priority 100)
    overlay))

(defun lean4-hover--popup-frame-p (frame)
  "Return non-nil if FRAME is the hover popup, or that of `lean4-peek'."
  (and (frame-live-p frame) (frame-parameter frame 'lean4-hover)))

(defun lean4-hover--track (on)
  "Start tracking mouse motion if ON, else stop."
  (cond
   ((and on (not lean4-hover--tracking))
    (setq lean4-hover--tracking
          (list (default-value 'track-mouse)
                (lookup-key special-event-map [mouse-movement])))
    (set-default 'track-mouse t)
    (define-key special-event-map [mouse-movement] #'lean4-hover--motion))
   ((and (not on) lean4-hover--tracking)
    (pcase-let ((`(,old-track ,old-binding) lean4-hover--tracking))
      (set-default 'track-mouse old-track)
      (define-key special-event-map [mouse-movement] old-binding))
    (setq lean4-hover--tracking nil))))

(defun lean4-hover--close ()
  "Close the hover popup and its highlight; keep following the mouse."
  (when (overlayp lean4-hover--overlay)
    (delete-overlay lean4-hover--overlay))
  (when (and (frame-live-p lean4-hover--frame) (frame-visible-p lean4-hover--frame))
    (make-frame-invisible lean4-hover--frame))
  (setq lean4-hover--shown nil))

(defun lean4-hover-hide ()
  "Close the hover popup, forget where the mouse rests and stop following it."
  (interactive)
  (when (timerp lean4-hover--rest-timer) (cancel-timer lean4-hover--rest-timer))
  (setq lean4-hover--rest-timer nil
        lean4-hover--resting nil)
  (lean4-hover--close)
  (lean4-hover--track nil))

(defun lean4-hover--show (source window beg end text)
  "Show TEXT in a popup below BEG..END in WINDOW, which SOURCE asked for."
  (let* ((frame (setq lean4-hover--frame
                      (lean4-hover--frame-for lean4-hover--frame (window-frame window)
                                              lean4-hover--buffer-name)))
         (popup-window (frame-root-window frame)))
    (with-current-buffer (window-buffer popup-window)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (goto-char (point-min))))
    (set-window-start popup-window 1)
    (lean4-hover--place frame window beg lean4-hover-max-width lean4-hover-max-height)
    (when (overlayp lean4-hover--overlay) (delete-overlay lean4-hover--overlay))
    (setq lean4-hover--overlay (lean4-hover--highlight window beg end))
    (setq lean4-hover--shown (list source window beg end))
    (make-frame-visible frame)))

;;;; Asking Lean

(defvar lean4-hover--generation 0
  "Counts hover requests, so that only the latest one's answer is shown.")

(defun lean4-hover--contents-string (contents)
  "Return the Markdown of an LSP hover's CONTENTS."
  (cond ((stringp contents) contents)
        ((plist-get contents :value))
        ((vectorp contents)
         (mapconcat (lambda (c) (if (stringp c) c (plist-get c :value))) contents "\n\n"))
        (t "")))

;; Lean says nothing useful about the names in a docstring: those are
;; looked up by `lean4-docstring-hover'.

(defun lean4-hover--ask (server pos callback)
  "Ask SERVER for the hover at POS of this buffer.
CALLBACK is called with the LSP hover and the region (BEG . END) it is
about, unless there is none."
  (if (and lean4-docstring-lookup (lean4-docstring-bounds pos))
      (lean4-docstring-hover server pos
                             (lambda (result region)
                               (when result (funcall callback result region))))
    (let ((buffer (current-buffer)))
      (jsonrpc-async-request
       server :textDocument/hover
       (save-excursion (goto-char pos) (eglot--TextDocumentPositionParams))
       :success-fn
       (lambda (result)
         (when (and result (buffer-live-p buffer))
           (let ((range (plist-get result :range)))
             (funcall callback result
                      (and range (with-current-buffer buffer
                                   (car (lean4-lsp-ranges-to-regions (list range)))))))))
       :error-fn #'ignore
       :timeout-fn #'ignore))))

(defun lean4-hover--still-there-p (source window pos)
  "Return non-nil if SOURCE has not left POS in WINDOW since it asked."
  (pcase source
    ('mouse (pcase lean4-hover--resting
              (`(,w ,beg ,end ,_) (and (eq w window) (<= beg pos) (<= pos end)))))
    (_ (and (eq window (selected-window)) (= pos (window-point window))))))

(defun lean4-hover--request (source window pos)
  "Ask Lean about POS in WINDOW's buffer and show the answer, for SOURCE."
  (let ((buffer (window-buffer window))
        (generation (cl-incf lean4-hover--generation)))
    (with-current-buffer buffer
      (when-let* ((server (eglot-current-server)))
        (when (fboundp 'eglot--signal-textDocument/didChange)
          (eglot--signal-textDocument/didChange))
        (lean4-hover--ask
         server pos
         (lambda (result region)
           (when (and (= generation lean4-hover--generation)
                      (window-live-p window)
                      (eq (window-buffer window) buffer)
                      (lean4-hover--still-there-p source window pos))
             (let* ((markdown (string-trim (lean4-hover--contents-string
                                            (plist-get result :contents))))
                    (beg (or (car region) pos))
                    (end (max (or (cdr region) (1+ pos)) (1+ beg))))
               (unless (string-empty-p markdown)
                 (with-current-buffer buffer
                   (lean4-hover--show
                    source window beg end
                    (lean4-hover-render markdown (min lean4-hover-max-width
                                                      (max 20 (- (window-width window) 4)))))))))))))))

;;;; Watching the mouse and point

;; Emacs calls a `help-echo' function each time the mouse moves over
;; text that has one, with the window and the position: an overlay over
;; the whole buffer with such a function tells us where the mouse is,
;; without asking the window system (doing that on a timer delays the
;; WebKit infoview's replies).  Leaving the text is not reported that
;; way, so from the moment the mouse rests on a term until its popup
;; closes, mouse motion is tracked too, by a handler in
;; `special-event-map' (which runs no command hooks).  Any command,
;; such as a click starting a drag, stops that first, and during the drag
;; the mouse is left to whoever tracks it.  Our handler would take the
;; motion that the drag is waiting for; and `track-mouse' would stay on for
;; good, as we and the drag each restore the value the other had set.

(defvar-local lean4-hover--tracker nil
  "Overlay over the whole buffer whose `help-echo' reports the mouse.")

(defun lean4-hover--wants (source)
  "Return non-nil if popups are wanted for SOURCE (`mouse' or `point')."
  (memq lean4-hover-popup (list source 'both)))

(defun lean4-hover--text-at-p (window pos)
  "Return non-nil if POS in WINDOW's buffer is a character worth a hover."
  (and (window-live-p window) (integer-or-marker-p pos)
       (buffer-local-value 'lean4-hover-mode (window-buffer window))
       (let ((char (with-current-buffer (window-buffer window) (char-after pos))))
         (and char (not (memq char '(?\n ?\s ?\t)))))))

(defun lean4-hover--symbol-bounds (window pos)
  "Return (BEG . END) of the symbol at POS in WINDOW's buffer, or of POS."
  (with-current-buffer (window-buffer window)
    (save-excursion
      (goto-char pos)
      (or (bounds-of-thing-at-point 'symbol) (cons pos (1+ pos))))))

(defun lean4-hover--cancel-rest ()
  "Forget where the mouse rested."
  (when (timerp lean4-hover--rest-timer) (cancel-timer lean4-hover--rest-timer))
  (setq lean4-hover--rest-timer nil
        lean4-hover--resting nil))

(defun lean4-hover--mouse-at (window pos)
  "React to the mouse being over POS in WINDOW (nil if off text)."
  (let ((on-text (lean4-hover--text-at-p window pos)))
    ;; Off the shown term: close the popup.
    (pcase lean4-hover--shown
      (`(mouse ,w ,beg ,end)
       (unless (and on-text (eq w window) (<= beg pos) (< pos end))
         (lean4-hover--close))))
    (cond
     ((not (and on-text (lean4-hover--wants 'mouse)))
      (lean4-hover--cancel-rest)
      (unless lean4-hover--shown (lean4-hover--track nil)))
     ((eq (car lean4-hover--shown) 'mouse))     ; on the shown term
     ((pcase lean4-hover--resting
        (`(,w ,beg ,end ,_) (and (eq w window) (<= beg pos) (< pos end))))
      (setf (nth 3 lean4-hover--resting) pos))  ; still on the same symbol
     (t
      (lean4-hover--cancel-rest)
      (let ((bounds (lean4-hover--symbol-bounds window pos)))
        (setq lean4-hover--resting (list window (car bounds) (cdr bounds) pos)
              lean4-hover--rest-timer
              (run-with-timer lean4-hover-delay nil
                              (lambda ()
                                (setq lean4-hover--rest-timer nil)
                                (pcase lean4-hover--resting
                                  (`(,w ,_ ,_ ,p) (lean4-hover--request 'mouse w p)))))))
      (lean4-hover--track t)))))

(defun lean4-hover--help-echo (window _object pos)
  "Note that the mouse is over POS in WINDOW; show no tooltip.
This is the `help-echo' of `lean4-hover--tracker'.
Do nothing while something else, such as a drag, tracks the mouse."
  (when (and (windowp window)
             (or lean4-hover--tracking (not track-mouse)))
    (lean4-hover--mouse-at window pos))
  nil)

(defun lean4-hover--motion (event)
  "Follow the mouse motion EVENT while a popup is pending or shown."
  (interactive "e")
  (let* ((posn (event-start event))
         (window (posn-window posn)))
    (unless (and (windowp window) (lean4-hover--popup-frame-p (window-frame window)))
      (lean4-hover--mouse-at (and (windowp window) (null (posn-area posn)) window)
                             (posn-point posn)))))

(defun lean4-hover--pre-command ()
  "Before any command, close the popup and stop following the mouse.
A command that scrolls the popup itself keeps it."
  (when (or lean4-hover--shown lean4-hover--resting lean4-hover--tracking)
    (let ((event last-input-event))
      (unless (and (consp event) (consp (cdr event)) (posnp (event-start event))
                   (windowp (posn-window (event-start event)))
                   (lean4-hover--popup-frame-p (window-frame (posn-window (event-start event)))))
        (lean4-hover-hide))
      ;; A press in the popup may start a drag there.
      (when (memq 'down (event-modifiers event))
        (lean4-hover--track nil)))))

(defvar lean4-hover--idle-timer nil
  "Idle timer showing the popup for the term at point.")

(defun lean4-hover--at-point ()
  "Show the popup for the term at point, if point has rested on one."
  (when (and lean4-hover-mode (lean4-hover--wants 'point) (not lean4-hover--shown)
             (not (minibufferp)) (char-after) (not (memq (char-after) '(?\n ?\s ?\t))))
    (lean4-hover--request 'point (selected-window) (point))))

(define-minor-mode lean4-hover-mode
  "Show a term's type and documentation in a popup when the mouse rests on it.
See `lean4-hover-popup' and `lean4-hover-delay'."
  :lighter nil
  (when (overlayp lean4-hover--tracker) (delete-overlay lean4-hover--tracker))
  (setq lean4-hover--tracker nil)
  (if lean4-hover-mode
      (when (display-graphic-p)
        (setq lean4-hover--tracker (make-overlay (point-min) (point-max) nil nil t))
        (overlay-put lean4-hover--tracker 'help-echo #'lean4-hover--help-echo)
        (overlay-put lean4-hover--tracker 'priority -100)
        (add-hook 'pre-command-hook #'lean4-hover--pre-command)
        (unless (timerp lean4-hover--idle-timer)
          (setq lean4-hover--idle-timer
                (run-with-idle-timer lean4-hover-delay t
                                     (lambda ()
                                       (when (bound-and-true-p lean4-hover-mode)
                                         (lean4-hover--at-point)))))))
    (lean4-hover-hide)))

(provide 'lean4-hover)
;;; lean4-hover.el ends here
