;;; lean4-peek.el --- See a definition without leaving your code -*- lexical-binding: t -*-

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

;; `lean4-peek-definition' shows the source of the definition of the
;; name at point in a popup below it: the whole declaration, with its
;; docstring.  Point stays where it is, and so does the focus; while
;; the popup is open a few keys scroll it, RET goes to the definition,
;; and any key it doesn't use closes it and does what it always does.
;; The file is only read, not visited, so Lean has nothing to elaborate.
;;
;; `lean4-show-definition-other-window' opens the definition in another
;; window, but leaves you where you are;
;; `lean4-find-definition-other-window' goes there.  Neither takes the
;; window of the goals.
;;
;; Both ask Xref, so they work wherever `M-.' does: in code, on names in
;; backticks in comments, and on the terms in the goal buffer.

;;; Code:

(require 'cl-lib)
(require 'xref)
(require 'lean4-fold)
(require 'lean4-hover)
(require 'lean4-sticky)
(require 'lean4-syntax)

(defgroup lean4-peek nil
  "Seeing a definition without leaving your code."
  :group 'lean4)

(defcustom lean4-peek-max-width 100
  "Widest the popup of `lean4-peek-definition' gets, in characters."
  :type 'integer)

(defcustom lean4-peek-max-height 20
  "Tallest the popup of `lean4-peek-definition' gets, in lines."
  :type 'integer)

;;;; What to show

(defun lean4-peek--prefix-p (cmd)
  "Return non-nil if CMD, from the index, only leads up to the next command.
Such are a docstring or attributes on their own lines, and `open ... in'."
  (or (>= (lean4-sticky-cmd-start cmd) (lean4-sticky-cmd-end cmd))
      (save-excursion
        (goto-char (lean4-sticky-cmd-end cmd))
        (and (looking-back "[ \t\n]in" (- (point) 3))
             (not (nth 8 (syntax-ppss)))))))

(defun lean4-peek--bounds (pos)
  "Return (BEG . END) of the top-level command around POS in this buffer.
Its docstring and attributes are included.  Return nil if there is none."
  (let ((beg (point-min)) (cmds (append (lean4-sticky--build-index) nil)))
    (while (and cmds (or (< (lean4-sticky-cmd-end (car cmds)) pos)
                         (and (cdr cmds) (lean4-peek--prefix-p (car cmds)))))
      (let ((cmd (pop cmds)))
        (unless (lean4-peek--prefix-p cmd)
          (setq beg (lean4-sticky-cmd-end cmd)))))
    (when cmds
      (save-excursion
        (goto-char beg)
        (skip-chars-forward " \t\n")
        (cons (line-beginning-position) (lean4-sticky-cmd-end (car cmds)))))))

(defun lean4-peek--source (file line column)
  "Return the declaration at LINE and COLUMN of FILE, as (TEXT BEG END).
BEG and END are where the name defined there is in TEXT."
  (let ((visiting (find-buffer-visiting file)))
    (with-temp-buffer
      (set-syntax-table lean4-syntax-table)
      (if visiting
          ;; It may have changes that aren't saved.
          (insert (with-current-buffer visiting
                    (save-restriction
                      (widen)
                      (buffer-substring-no-properties (point-min) (point-max)))))
        (insert-file-contents file))
      (goto-char (point-min))
      (forward-line (1- line))
      (forward-char (min column (- (line-end-position) (point))))
      (let* ((pos (point))
             (bounds (or (lean4-peek--bounds pos)
                         (cons (line-beginning-position) (point-max))))
             (name (or (bounds-of-thing-at-point 'symbol) (cons pos pos))))
        (list (lean4-hover--fontify (buffer-substring (car bounds) (cdr bounds)))
              (max 0 (- (car name) (car bounds)))
              (max 0 (- (min (cdr name) (cdr bounds)) (car bounds))))))))

(defun lean4-peek--short-name (file)
  "Return FILE as Lean's imports would have it, where that is known."
  (if (string-match (rx (or "/src/lean/" (seq "/.lake/packages/" (+ (not "/")) "/"))
                        (group (+ nonl)) eos)
                    file)
      (match-string 1 file)
    (let ((root (locate-dominating-file file "lean-toolchain")))
      (if root (file-relative-name file root) (abbreviate-file-name file)))))

(defun lean4-peek--identifier ()
  "Return what is at point, for the Xref backend here.
Signal an error if that isn't one that asks Lean."
  (let ((backend (xref-find-backend)))
    (unless (memq backend '(eglot lean4-docstring lean4-info))
      (user-error "Lean is not running here, or not ready yet"))
    (or (xref-backend-identifier-at-point backend)
        ;; New Eglots have none for an operator, but Lean does know it.
        (and (char-after) (string (char-after)))
        (user-error "Nothing at point"))))

(defun lean4-peek--definitions ()
  "Return the xrefs of the definitions of what is at point."
  (let ((identifier (lean4-peek--identifier)))
    (or (xref-backend-definitions (xref-find-backend) identifier)
        (user-error "No definition found for what is at point"))))

;;;; The popup

(defconst lean4-peek--buffer-name " *lean4-peek*")

(defvar lean4-peek--frame nil
  "The child frame showing definitions, reused between them.")

(defvar lean4-peek--state nil
  "What is being peeked at, or nil: a plist.
It has the :window that asked, the :popup window, the :xrefs, which one
is shown (:index), the :overlay in the code and the function :exit,
which ends it all.")

(defun lean4-peek--render (xrefs index)
  "Fill the popup's buffer with number INDEX of XREFS.
Return the width of its header line and the line of the name."
  (let* ((location (xref-item-location (nth index xrefs)))
         (file (xref-file-location-file location))
         (line (xref-file-location-line location))
         (header (concat " " (lean4-peek--short-name file) (format ":%d" line)
                         (when (cdr xrefs)
                           (format "  (%d of %d; n, p)" (1+ index) (length xrefs))))))
    (pcase-let ((`(,text ,beg ,end)
                 (lean4-peek--source file line (xref-file-location-column location))))
      (with-current-buffer (lean4-hover--popup-buffer lean4-peek--buffer-name)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert text)
          (add-face-text-property (1+ beg) (1+ end) 'lean4-hover-highlight-face)
          (setq header-line-format (string-replace "%" "%%" header))
          (goto-char (point-min))
          (list (string-width header) (line-number-at-pos (1+ beg))))))))

(defun lean4-peek--show (index)
  "Show definition number INDEX in the popup."
  (let* ((window (plist-get lean4-peek--state :window))
         (graphic (display-graphic-p (window-frame window)))
         (pos (overlay-start (plist-get lean4-peek--state :overlay))))
    (when graphic
      (setq lean4-peek--frame
            (lean4-hover--frame-for lean4-peek--frame (window-frame window)
                                    lean4-peek--buffer-name)))
    (pcase-let* ((`(,width ,line)
                  (lean4-peek--render (plist-get lean4-peek--state :xrefs) index))
                 (popup (if graphic
                            (frame-root-window lean4-peek--frame)
                          (lean4-peek--display-below window))))
      (setq lean4-peek--state (plist-put lean4-peek--state :index index)
            lean4-peek--state (plist-put lean4-peek--state :popup popup))
      (set-window-start popup (point-min))
      (set-window-point popup (point-min))
      (when graphic
        (lean4-hover--place lean4-peek--frame window pos lean4-peek-max-width
                            lean4-peek-max-height width)
        (make-frame-visible lean4-peek--frame))
      ;; Start at the docstring, unless it leaves no room for the rest.
      (when (> line (* 0.6 (window-body-height popup)))
        (lean4-peek--scroll (- line 3))))))

(defun lean4-peek--display-below (window)
  "Show the popup's buffer in a window below WINDOW, and return that.
This is for text terminals, which have no child frames."
  (with-selected-window window
    (display-buffer
     (get-buffer lean4-peek--buffer-name)
     `((display-buffer-reuse-window display-buffer-below-selected)
       (window-height . ,(lambda (w) (fit-window-to-buffer w lean4-peek-max-height)))))))

(defun lean4-peek--scroll (lines)
  "Scroll the popup by LINES, but not beyond its text."
  (when-let* ((popup (plist-get lean4-peek--state :popup))
              ((window-live-p popup)))
    (with-current-buffer (window-buffer popup)
      (save-excursion
        (goto-char (window-start popup))
        (if (< lines 0)
            (forward-line lines)
          (while (and (> lines 0) (not (pos-visible-in-window-p (point-max) popup)))
            (forward-line 1)
            (set-window-start popup (point))
            (cl-decf lines)))
        (set-window-start popup (point))
        ;; Else redisplay would scroll back to it.
        (set-window-point popup (point))))))

(defun lean4-peek--page ()
  "Return the height of the popup in lines, less one."
  (max 1 (1- (window-body-height (plist-get lean4-peek--state :popup)))))

(defun lean4-peek-scroll-up (count)
  "Scroll the popup up by COUNT lines, to see what follows."
  (interactive "p")
  (lean4-peek--scroll count))

(defun lean4-peek-scroll-down (count)
  "Scroll the popup down by COUNT lines, to see what is before."
  (interactive "p")
  (lean4-peek--scroll (- count)))

(defun lean4-peek-page-up ()
  "Scroll the popup by a page, to see what follows."
  (interactive)
  (lean4-peek--scroll (lean4-peek--page)))

(defun lean4-peek-page-down ()
  "Scroll the popup back by a page."
  (interactive)
  (lean4-peek--scroll (- (lean4-peek--page))))

(defun lean4-peek-half-page-up ()
  "Scroll the popup by half a page, to see what follows."
  (interactive)
  (lean4-peek--scroll (max 1 (/ (lean4-peek--page) 2))))

(defun lean4-peek-half-page-down ()
  "Scroll the popup back by half a page."
  (interactive)
  (lean4-peek--scroll (- (max 1 (/ (lean4-peek--page) 2)))))

(defun lean4-peek-next (count)
  "Show the definition COUNT further on, when there are several."
  (interactive "p")
  (lean4-peek--show (mod (+ (plist-get lean4-peek--state :index) count)
                         (length (plist-get lean4-peek--state :xrefs)))))

(defun lean4-peek-previous (count)
  "Show the definition COUNT back, when there are several."
  (interactive "p")
  (lean4-peek-next (- count)))

(defun lean4-peek-quit ()
  "Close the popup."
  (interactive)
  (when-let* ((exit (plist-get lean4-peek--state :exit)))
    (funcall exit))
  (lean4-peek--close))

(defun lean4-peek--close ()
  "Close the popup and remove the highlight in the code."
  (when-let* ((state lean4-peek--state))
    (setq lean4-peek--state nil)
    (delete-overlay (plist-get state :overlay))
    (let ((popup (plist-get state :popup)) (window (plist-get state :window)))
      ;; A click in the popup may have selected it.
      (when (and (eq popup (selected-window)) (window-live-p window))
        (select-frame-set-input-focus (window-frame window))
        (select-window window))
      (cond ((not (window-live-p popup)))
            ((eq (window-frame popup) lean4-peek--frame)
             (make-frame-invisible lean4-peek--frame))
            (t (quit-window nil popup))))))

(declare-function evil-set-jump "evil-jumps")

(defun lean4-peek--goto (action)
  "Go to the definition shown, displaying it as `xref-pop-to-location' ACTION."
  (let ((xref (nth (plist-get lean4-peek--state :index)
                   (plist-get lean4-peek--state :xrefs)))
        (window (plist-get lean4-peek--state :window)))
    (lean4-peek-quit)
    (select-window window)
    (xref-push-marker-stack)
    (when (bound-and-true-p evil-local-mode) (evil-set-jump))
    (if action
        (lean4-peek--in-other-window (lambda () (xref-pop-to-location xref action)))
      (xref-pop-to-location xref))))

(defun lean4-peek-goto ()
  "Go to the definition shown in the popup."
  (interactive)
  (lean4-peek--goto nil))

(defun lean4-peek-goto-other-window ()
  "Go to the definition shown in the popup, in another window."
  (interactive)
  (lean4-peek--goto 'window))

(defvar lean4-peek-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,command . ,keys)
                   '((lean4-peek-scroll-up "j" "C-n" "C-e" "<down>")
                     (lean4-peek-scroll-down "k" "C-p" "C-y" "<up>")
                     (lean4-peek-half-page-up "C-d")
                     (lean4-peek-half-page-down "C-u")
                     (lean4-peek-page-up "SPC" "C-f" "C-v" "<next>")
                     (lean4-peek-page-down "DEL" "S-SPC" "C-b" "M-v" "<prior>")
                     (lean4-peek-next "n")
                     (lean4-peek-previous "p")
                     (lean4-peek-goto "RET" "<return>")
                     (lean4-peek-goto-other-window "o")
                     (lean4-peek-quit "q" "C-g" "<escape>")))
      (dolist (key keys) (define-key map (kbd key) command)))
    map)
  "Keys in force while the popup of `lean4-peek-definition' is open.
Any other key closes it.")

(defun lean4-peek--keep-p ()
  "Return non-nil if the popup stays open for the command about to run."
  (and lean4-peek--state
       (or (memq this-command '(lean4-peek-scroll-up lean4-peek-scroll-down
                                lean4-peek-half-page-up lean4-peek-half-page-down
                                lean4-peek-page-up lean4-peek-page-down
                                lean4-peek-next lean4-peek-previous
                                ;; These close it themselves.
                                lean4-peek-goto lean4-peek-goto-other-window
                                lean4-peek-quit
                                handle-switch-frame ignore))
           ;; The mouse wheel, over the popup.
           (let ((event last-input-event))
             (and (consp event) (consp (cdr event)) (posnp (event-start event))
                  (eq (posn-window (event-start event))
                      (plist-get lean4-peek--state :popup)))))))

;;;###autoload
(defun lean4-peek-definition ()
  "Show the source of the definition of the name at point in a popup.
Point stays where it is.  While the popup is open:
\\<lean4-peek-map>
\\[lean4-peek-scroll-up] and \\[lean4-peek-scroll-down] scroll it by a line,
\\[lean4-peek-half-page-up] and \\[lean4-peek-half-page-down] by half a page,
\\[lean4-peek-next] and \\[lean4-peek-previous] show the others, if there are several,
\\[lean4-peek-goto] goes there, \\[lean4-peek-goto-other-window] in another window,
\\[lean4-peek-quit] closes it.

Any other key closes it too, and then does what it always does."
  (interactive)
  (lean4-peek-quit)
  (let* ((xrefs (lean4-peek--definitions))
         (name (or (bounds-of-thing-at-point 'symbol)
                   (cons (point) (min (1+ (point)) (point-max))))))
    (lean4-hover-hide)
    (setq lean4-peek--state
          (list :window (selected-window) :popup nil :xrefs xrefs :index 0 :exit nil
                :overlay (lean4-hover--highlight (selected-window) (car name) (cdr name))))
    (condition-case err
        (lean4-peek--show 0)
      (error (lean4-peek--close) (signal (car err) (cdr err))))
    (setq lean4-peek--state
          (plist-put lean4-peek--state :exit
                     (set-transient-map lean4-peek-map #'lean4-peek--keep-p
                                        #'lean4-peek--close)))))

;;;; In another window

(defun lean4-peek--display-in-code-window (buffer alist)
  "Display BUFFER, if it has a file, in another window with a file.
If there is none, split the window of the code.  So the code, the goals,
the infoview and the like stay.  ALIST is as for any display action."
  (when (buffer-file-name buffer)
    (let* ((selected (selected-window))
           (others (seq-filter (lambda (w)
                                 (and (not (eq w selected))
                                      (not (window-dedicated-p w))
                                      (not (window-parameter w 'window-side))
                                      (buffer-file-name (window-buffer w))))
                               (window-list nil 'no-minibuffer)))
           ;; From the goals, the first is the code they are about.
           (from-goals (not (buffer-file-name (window-buffer selected))))
           (code (or (and from-goals (car others)) selected))
           (candidates (if from-goals (cdr others) others))
           ;; Rather the one that already shows definitions.
           (window (or (seq-find (lambda (w) (window-parameter w 'lean4-definitions))
                                 candidates)
                       (car candidates)
                       (with-selected-window code (split-window-sensibly code))
                       (ignore-errors (split-window code nil 'below)))))
      (when window
        (set-window-parameter window 'lean4-definitions t)
        (window--display-buffer buffer window 'reuse alist)))))

(defun lean4-peek--in-other-window (function)
  "Call FUNCTION, with other files shown beside the code, not over the goals."
  (let ((display-buffer-overriding-action '(lean4-peek--display-in-code-window)))
    (funcall function)))

;;;###autoload
(defun lean4-find-definition-other-window (&optional ask)
  "Go to the definition of the name at point, in another window.
It opens in a window that shows a file, or else in a new one, so your
code and the goals stay on screen.  If there are several definitions,
Xref lists them, as it does for \\[xref-find-definitions].  With a prefix
argument, ASK for the name."
  (interactive "P")
  (lean4-peek--in-other-window
   (lambda ()
     (if ask
         (call-interactively #'xref-find-definitions-other-window)
       (xref-find-definitions-other-window (lean4-peek--identifier))))))

;;;###autoload
(defun lean4-show-definition-other-window ()
  "Show the definition of the name at point in another window.
The cursor stays where it is.  Use this again on another name, and its
definition replaces the last one.  If there are several definitions,
this shows the first; \\[lean4-peek-definition] goes through them all."
  (interactive)
  (let ((xrefs (lean4-peek--definitions)))
    (save-selected-window
      (lean4-peek--in-other-window
       (lambda () (xref-pop-to-location (car xrefs) 'window))))
    (when (cdr xrefs)
      (message "The first of %d definitions" (length xrefs)))))

;;;; Keys

(declare-function evil-define-key* "evil-core")
(declare-function evil-declare-not-repeat "evil-common")

(defun lean4-peek-define-keys (map)
  "Bind this file's commands in MAP, also for evil if it is used."
  (define-key map (kbd "C-c C-p") #'lean4-peek-definition)
  (define-key map (kbd "C-c C-o") #'lean4-show-definition-other-window)
  (define-key map [remap xref-find-definitions-other-window]
              #'lean4-find-definition-other-window)
  (with-eval-after-load 'evil
    (evil-declare-not-repeat #'lean4-peek-definition)
    (evil-declare-not-repeat #'lean4-find-definition-other-window)
    (evil-declare-not-repeat #'lean4-show-definition-other-window)
    ;; `K' shows the type in the infoview, `gp' and `gP' paste.
    (evil-define-key* 'motion map
      (kbd "gK") #'lean4-peek-definition
      (kbd "gD") #'lean4-show-definition-other-window)))

(provide 'lean4-peek)
;;; lean4-peek.el ends here
