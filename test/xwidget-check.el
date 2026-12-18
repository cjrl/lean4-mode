;;; xwidget-check.el --- Check the infoview in a real xwidget buffer -*- lexical-binding: t -*-

;;; Commentary:

;; Xwidgets need a graphical frame, so this is not part of the batch test
;; suites.  Run it with an Emacs built with xwidgets, on a display or
;; under xvfb-run:
;;
;;   make xwidget EMACS=/path/to/emacs
;;
;; It opens the demo project, shows the infoview in an xwidget side
;; window, reads the page through WebKit, drives hovers with the keys of
;; `lean4-infoview-keys-mode', saves a screenshot (if ImageMagick's
;; `import' exists) and writes a report to $XWIDGET_CHECK_REPORT (default
;; /tmp/lean4-xwidget-check.txt).  Emacs then exits, with status 0 if all
;; checks passed.

;;; Code:

(require 'cl-lib)
(require 'lean4-integration-test)
(require 'lean4-infoview)
(unless (featurep 'xwidget-internal)
  (message "This Emacs is built without xwidgets.")
  (kill-emacs 2))
(require 'xwidget)

(defvar xwc-report (or (getenv "XWIDGET_CHECK_REPORT") "/tmp/lean4-xwidget-check.txt"))
(defvar xwc-lines nil)
(defvar xwc-failures 0)

(defun xwc-check (what ok &optional detail)
  "Record check WHAT, passed if OK, with DETAIL on failure."
  (push (format "%s %s%s" (if ok "  ok  " "  FAIL") what
                (if (or ok (not detail)) "" (format "  -- %S" detail)))
        xwc-lines)
  (unless ok (cl-incf xwc-failures))
  ok)

(defun xwc-wait (pred seconds)
  "Process events until PRED is non-nil, for up to SECONDS."
  (let ((deadline (+ (float-time) seconds)) result)
    (while (and (not (setq result (ignore-errors (funcall pred))))
                (< (float-time) deadline))
      (sit-for 0.1))
    result))

(defun xwc-js (xwidget code)
  "Evaluate CODE in XWIDGET's page and return its value (or :timeout)."
  (let ((result :timeout))
    (xwidget-webkit-execute-script xwidget code (lambda (v) (setq result v)))
    (xwc-wait (lambda () (not (eq result :timeout))) 10)
    result))

(defun xwc-press (buffer key)
  "Run the command KEY is bound to in BUFFER."
  (with-current-buffer buffer
    (let ((command (key-binding (kbd key))))
      (unless (commandp command) (error "%s is not bound in %s" key buffer))
      (call-interactively command))))

(defun xwc-run ()
  "Run the checks, write the report, and exit."
  (condition-case err
      (let* ((file (expand-file-name "Demo.lean" (lean4-itest--project)))
             (src (find-file-noselect file))
             (lean4-infoview-display 'xwidget))
        (switch-to-buffer src)
        (delete-other-windows)
        (with-current-buffer src
          (run-hooks 'post-command-hook)
          (xwc-check "Lean server connects" (xwc-wait #'eglot-current-server 60))
          (xwc-wait (lambda () (flymake-diagnostics)) 60)
          (lean4-itest--goto "exact hq")
          (lean4-infoview-open))
        (let* ((buf (lean4-infoview-xwidget-buffer))
               (win (and buf (get-buffer-window buf)))
               (xw (and buf (with-current-buffer buf (xwidget-webkit-current-session)))))
          (xwc-check "infoview shown in an xwidget side window"
                     (and win (window-parameter win 'window-side) xw)
                     (list buf win xw))
          (xwc-check "source window kept" (get-buffer-window src))
          (xwc-check "buffer keeps its name after the page loads"
                     (progn (xwc-wait (lambda () (> (length (lean4-infoview--ready-clients)) 0)) 60)
                            (sit-for 1)
                            (equal (buffer-name buf) lean4-infoview-buffer-name))
                     (buffer-name buf))
          (xwc-check "keys mode on in the infoview buffer"
                     (buffer-local-value 'lean4-infoview-keys-mode buf))
          (with-current-buffer buf
            (xwc-check (format "K is the infoview hover (evil state: %s)"
                               (bound-and-true-p evil-state))
                       (eq (key-binding (kbd "K")) #'lean4-infoview-show-type)
                       (key-binding (kbd "K")))
            (xwc-check "gd is the infoview's go to definition"
                       (eq (key-binding (kbd "g d")) #'lean4-infoview-definition)
                       (key-binding (kbd "g d"))))
          (xwc-check "page connected to Emacs"
                     (xwc-wait #'lean4-infoview--ready-clients 60))
          (xwc-check "goals rendered in WebKit"
                     (xwc-wait (lambda ()
                                 (let ((text (xwc-js xw "window.leanKeys ? leanKeys.text() : ''")))
                                   (and (stringp text) (string-match-p "hq : q" text))))
                               60))
          (xwc-js xw "(() => { leanKeys.setMode('term'); leanKeys.first(); for (let i = 0; i < 50 && leanKeys.current() !== 'q'; i++) leanKeys.next(); return leanKeys.current() })()")
          (xwc-press buf "K")
          (xwc-check "K opens a hover"
                     (xwc-wait (lambda () (equal (xwc-js xw "leanKeys.depth()") 1)) 15))
          (xwc-press buf "K")
          (xwc-check "K inside the hover opens a nested one"
                     (xwc-wait (lambda () (equal (xwc-js xw "leanKeys.depth()") 2)) 15))
          (let ((text (xwc-js xw "[...document.querySelectorAll('.tooltip')].map(t => t.innerText.replace(/\\u00a0/g, ' ')).join(' | ')")))
            (xwc-check "hover texts" (and (stringp text) (string-match-p "Prop : Type" text)) text))
          (when (executable-find "import")
            (sit-for 1)
            (let ((png (concat (file-name-sans-extension xwc-report) ".png")))
              (call-process "import" nil nil nil "-window"
                            (frame-parameter nil 'outer-window-id) png)
              (push (format "  screenshot: %s" png) xwc-lines)))
          (xwc-press buf "q")
          (xwc-press buf "q")
          (xwc-check "q closes the hovers"
                     (xwc-wait (lambda () (equal (xwc-js xw "leanKeys.depth()") 0)) 15))
          ;; The text cursor, the default: move it as in a buffer, then K.
          (xwc-js xw "leanKeys.setMode('text')")
          (with-current-buffer buf
            (lean4-infoview-search "hq")
            (xwc-wait (lambda () (equal (xwc-js xw "leanKeys.caret()?.lineText") "hq : q")) 10)
            (lean4-infoview-line-end 1))
          (xwc-check "the text cursor moves as in a buffer"
                     (xwc-wait (lambda () (equal (xwc-js xw "leanKeys.caret()?.term") "q")) 10)
                     (xwc-js xw "JSON.stringify(leanKeys.caret())"))
          (xwc-press buf "K")
          (xwc-check "K at the text cursor opens a hover"
                     (xwc-wait (lambda () (equal (xwc-js xw "leanKeys.depth() === 1 && leanKeys.caret()?.lineText") "q : Prop")) 15))
          (xwc-js xw "(async () => { while (leanKeys.depth() > 0) await leanKeys.close(); return true })()")
          ;; Theme and text scale restyle the page without reloading it.
          (xwc-js xw "window.xwcMarker = 1")
          (let ((before (xwc-js xw "getComputedStyle(document.body).backgroundColor")))
            (load-theme 'tango-dark t)
            (xwc-check "the page follows a theme change"
                       (xwc-wait (lambda () (not (equal (xwc-js xw "getComputedStyle(document.body).backgroundColor") before))) 10)
                       before)
            (disable-theme 'tango-dark)
            (xwc-check "and back"
                       (xwc-wait (lambda () (equal (xwc-js xw "getComputedStyle(document.body).backgroundColor") before)) 10)))
          (let ((before (xwc-js xw "parseFloat(getComputedStyle(document.body).fontSize)")))
            (with-current-buffer buf (text-scale-increase 2))
            (xwc-check "text-scale-increase enlarges the page's text"
                       (xwc-wait (lambda () (let ((now (xwc-js xw "parseFloat(getComputedStyle(document.body).fontSize)")))
                                              (and (numberp now) (numberp before) (> now before))))
                                 10)
                       before)
            (with-current-buffer buf (text-scale-set 0)))
          (xwc-check "restyling does not reload the page"
                     (equal (xwc-js xw "window.xwcMarker") 1))
          (with-current-buffer src
            (lean4-itest--goto "exact h2")
            (lean4-infoview-send-cursor))
          (xwc-check "goals follow the cursor"
                     (xwc-wait (lambda ()
                                 (string-match-p "h2 : b = c" (or (xwc-js xw "leanKeys.text()") "")))
                               30))
          (xwc-js xw "(() => { leanKeys.setMode('term'); leanKeys.first(); for (let i = 0; i < 80 && leanKeys.current() !== 'Nat'; i++) leanKeys.next(); return leanKeys.current() })()")
          (xwc-press buf "g d")
          (xwc-check "gd opens the definition in Emacs"
                     (xwc-wait (lambda () (get-buffer "Prelude.lean")) 30))))
    (error (xwc-check "no errors" nil err)))
  (let ((buf (lean4-infoview-xwidget-buffer)))
    (lean4-infoview-stop)
    (xwc-check "stopping closes the infoview buffer" (not (buffer-live-p buf))))
  (with-temp-file xwc-report
    (insert (mapconcat #'identity (reverse xwc-lines) "\n") "\n"
            (if (zerop xwc-failures) "All xwidget checks passed.\n"
              (format "%d xwidget check(s) failed.\n" xwc-failures))))
  (kill-emacs (if (zerop xwc-failures) 0 1)))

(add-hook 'emacs-startup-hook (lambda () (run-with-timer 1 nil #'xwc-run)))

;;; xwidget-check.el ends here
