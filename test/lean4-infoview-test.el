;;; lean4-infoview-test.el --- End-to-end tests of the hosted infoview -*- lexical-binding: t -*-

;;; Commentary:

;; These tests run the real Lean server, the real @leanprover/infoview in
;; headless Chrome (driven by test/infoview-driver.mjs over the DevTools
;; protocol) and lean4-infoview.el in between.  They are skipped when
;; lake, node or Chrome is missing.  Run with `make infoview'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'lean4-integration-test)
(require 'lean4-infoview)

(defconst lean4-ivtest-chrome
  (seq-find #'executable-find '("google-chrome" "google-chrome-stable" "chromium" "chromium-browser"))
  "Chrome binary for the tests, or nil.")

(defvar lean4-ivtest--driver nil)
(defvar lean4-ivtest--lines nil)
(defvar lean4-ivtest--buffer nil)

(defun lean4-ivtest--available-p ()
  "Return non-nil if lake, node and Chrome are available."
  (and (executable-find "lake") (executable-find "node") lean4-ivtest-chrome))

(defun lean4-ivtest--driver-log ()
  "Return the driver's stderr output, for failure messages."
  (with-current-buffer (get-buffer-create " *infoview-driver-stderr*")
    (buffer-substring-no-properties (max (point-min) (- (point-max) 3000)) (point-max))))

(defun lean4-ivtest--read (seconds)
  "Read the driver's next reply, waiting up to SECONDS."
  (let ((deadline (+ (float-time) seconds)))
    (while (and (null lean4-ivtest--lines) (< (float-time) deadline)
                (process-live-p lean4-ivtest--driver))
      (accept-process-output nil 0.05))
    (when-let* ((line (pop lean4-ivtest--lines)))
      (json-parse-string line :object-type 'plist :false-object nil :null-object nil))))

(defun lean4-ivtest--command (cmd &rest args)
  "Send the driver command CMD with ARGS and return its reply."
  (process-send-string lean4-ivtest--driver
                       (concat (json-serialize (append (list :cmd cmd) args)) "\n"))
  (or (lean4-ivtest--read 120)
      (ert-fail (format "No reply from the browser driver:\n%s" (lean4-ivtest--driver-log)))))

(defun lean4-ivtest-eval (code)
  "Evaluate the JavaScript CODE in the page and return its value."
  (let ((reply (lean4-ivtest--command "eval" :code code)))
    (unless (plist-get reply :ok) (ert-fail (format "eval failed: %S" reply)))
    (plist-get reply :value)))

(defun lean4-ivtest-wait-for (code &optional what)
  "Wait until the JavaScript CODE is truthy in the page; return its value.
WHAT describes the condition in failure messages."
  (let ((reply (lean4-ivtest--command "waitFor" :code code :timeout 60000)))
    (unless (plist-get reply :ok)
      (ert-fail (format "Timed out waiting for %s; page text: %S" (or what code)
                        (lean4-ivtest-eval "leanKeys.text().slice(0, 2000)"))))
    (plist-get reply :value)))

(defun lean4-ivtest-key (&rest keys)
  "Press KEYS (strings like \"j\" or \"Escape\") in the page."
  (dolist (key keys)
    (lean4-ivtest-eval
     (format "document.dispatchEvent(new KeyboardEvent('keydown', {key: %s, bubbles: true})), true"
             (json-serialize key)))))

(defun lean4-ivtest--setup ()
  "Start Lean, the infoview server and the browser, once."
  (setq lean4-infoview-debug t)          ; trace the bridge in test output
  (unless (and lean4-ivtest--driver (process-live-p lean4-ivtest--driver))
    (setq lean4-infoview-directory
          (expand-file-name "lean4-infoview-test/" temporary-file-directory))
    (let* ((file (expand-file-name "Demo.lean" (lean4-itest--project)))
           (buf (find-file-noselect file)))
      (setq lean4-ivtest--buffer buf)
      (with-current-buffer buf
        (set-window-buffer (selected-window) buf)
        (run-hooks 'post-command-hook)
        (lean4-itest--wait-until #'eglot-current-server "server connection")
        (lean4-itest--wait-until (lambda () (seq-some #'lean4-itest--error-p (flymake-diagnostics)))
                                 "diagnostics")
        (lean4-itest--goto "exact hq")
        (lean4-infoview-install)        ; without asking
        (let ((url (lean4-infoview-start)))
          (setq lean4-ivtest--lines nil
                lean4-ivtest--driver
                (make-process
                 :name "infoview-driver" :connection-type 'pipe :noquery t
                 :command (list "node" (expand-file-name "test/infoview-driver.mjs" lean4-test-root)
                                url lean4-ivtest-chrome)
                 :stderr (get-buffer-create " *infoview-driver-stderr*")
                 :filter (lambda (_proc string)
                           (setq lean4-ivtest--lines
                                 (append lean4-ivtest--lines (split-string string "\n" t))))))
          (unless (plist-get (lean4-ivtest--read 120) :ready)
            (ert-fail (format "The browser driver did not start:\n%s"
                              (lean4-ivtest--driver-log))))
          (lean4-ivtest-wait-for "leanKeys.text().includes('⊢')" "the first goals"))))
    (add-hook 'kill-emacs-hook
              (lambda ()
                (when (process-live-p lean4-ivtest--driver)
                  (ignore-errors (process-send-string lean4-ivtest--driver "{\"cmd\":\"quit\"}\n"))
                  (sleep-for 0.2)
                  (delete-process lean4-ivtest--driver))
                (lean4-infoview-stop)))))

(defmacro lean4-ivtest-with-infoview (&rest body)
  "Run BODY in the Lean buffer, with the infoview up."
  (declare (indent 0) (debug (body)))
  `(progn
     (skip-unless (lean4-ivtest--available-p))
     (lean4-ivtest--setup)
     (with-current-buffer lean4-ivtest--buffer
       (set-window-buffer (selected-window) lean4-ivtest--buffer)
       ;; An earlier test may have left the infoview on another file.
       (setq lean4-infoview--last-buffer lean4-ivtest--buffer)
       ;; Leave the page without hovers from an earlier test.
       (lean4-ivtest-eval "(async () => { while (leanKeys.depth() > 0) await leanKeys.close(); return true })()")
       (lean4-ivtest-eval "leanKeys.setMode('text')")
       ,@body)))

(defun lean4-ivtest-move-to (string)
  "Move point to STRING in the Lean buffer and tell the infoview."
  (lean4-itest--goto string)
  (lean4-infoview-send-cursor))

(defun lean4-ivtest-select (text)
  "Put the keyboard cursor on the outermost term reading TEXT, in term mode."
  (should (lean4-ivtest-eval
           (format "(() => { leanKeys.setMode('term'); leanKeys.first(); for (let i = 0; i < 200; i++) {
                       if (leanKeys.current() === %s) return true; leanKeys.next() }
                     return false })()"
                   (json-serialize text)))))

;;;; Tests

(ert-deftest lean4-ivtest-goals-follow-the-cursor ()
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "exact hq")
    (lean4-ivtest-wait-for "leanKeys.text().includes('hq : q') && leanKeys.text().includes('⊢ q')"
                           "the goals at exact hq")
    (lean4-ivtest-move-to "exact h2")
    (lean4-ivtest-wait-for "leanKeys.text().includes('h2 : b = c')" "the goals at exact h2")))

(ert-deftest lean4-ivtest-follows-a-newly-visited-file ()
  "Visiting another Lean file switches the infoview to it."
  (lean4-ivtest-with-infoview
    (let ((other (find-file-noselect
                  (expand-file-name "Demo/User.lean" (lean4-itest--project)))))
      (unwind-protect
          (with-current-buffer other
            (set-window-buffer (selected-window) other)
            (run-hooks 'post-command-hook)
            (lean4-itest--wait-until #'eglot-current-server "server for User.lean")
            (lean4-itest--goto "rfl")
            ;; What the idle timer set up by the post-command hook does.
            (run-hooks 'post-command-hook)
            (lean4-infoview-send-cursor)
            (lean4-ivtest-wait-for "leanKeys.text().includes('User.lean') && leanKeys.text().includes('helper = 1')"
                                   "the goals in User.lean"))
        (kill-buffer other)))))

(ert-deftest lean4-ivtest-follows-into-core-library ()
  "After jumping into the toolchain's sources the infoview follows."
  (lean4-ivtest-with-infoview
    (lean4-itest--goto "Nat.succ")
    (forward-char 4)
    (let ((server (eglot-current-server))
          (xref-prompt-for-identifier nil))
      (call-interactively #'xref-find-definitions)
      (unwind-protect
          (progn
            (should (string-match-p "/src/lean/" (buffer-file-name)))
            (should (eq (eglot-current-server) server))
            (run-hooks 'post-command-hook)
            (lean4-infoview-send-cursor)
            (lean4-ivtest-wait-for
             (format "leanKeys.text().includes(%s)"
                     (json-serialize (file-name-nondirectory (buffer-file-name))))
             "the core library file in the infoview"))
        (unless (eq (current-buffer) lean4-ivtest--buffer)
          (kill-buffer (current-buffer)))))))

(ert-deftest lean4-ivtest-messages-at-the-cursor ()
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "undefinedThing")
    (lean4-ivtest-wait-for "leanKeys.text().includes('undefinedThing')" "the error message")))

(ert-deftest lean4-ivtest-recursive-hover-from-the-keyboard ()
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "exact hq")
    (lean4-ivtest-wait-for "leanKeys.text().includes('hq : q')")
    (lean4-ivtest-select "q")
    (lean4-ivtest-key "K")
    (lean4-ivtest-wait-for "leanKeys.depth() === 1" "the first hover")
    (should (string-match-p "q : Prop" (lean4-ivtest-eval "document.querySelector('.tooltip').innerText.replace(/\\u00a0/g, ' ')")))
    ;; The cursor moves into the hover once the server's answer has filled
    ;; it, which can be a poll (50 ms) after the tooltip itself appears.
    (lean4-ivtest-wait-for "leanKeys.current() === 'Prop'" "the cursor inside the hover")
    ;; Inside the hover, K again opens a hover of `Prop'.
    (lean4-ivtest-key "K")
    (lean4-ivtest-wait-for "leanKeys.depth() === 2" "the nested hover")
    (should (string-match-p "Prop : Type"
                            (lean4-ivtest-eval "[...document.querySelectorAll('.tooltip')].pop().innerText.replace(/\\u00a0/g, ' ')")))
    (lean4-ivtest-key "q")
    (lean4-ivtest-wait-for "leanKeys.depth() < 2" "closing the nested hover")
    (lean4-ivtest-key "Escape")
    (lean4-ivtest-wait-for "leanKeys.depth() === 0" "closing all hovers")))

(ert-deftest lean4-ivtest-emacs-commands-drive-the-page ()
  "The commands the xwidget keymap uses reach the page."
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "exact hq")
    (lean4-ivtest-wait-for "leanKeys.text().includes('hq : q')")
    (lean4-ivtest-select "q")
    (lean4-infoview-hover)
    (lean4-ivtest-wait-for "leanKeys.depth() === 1" "a hover opened from Emacs")
    (lean4-infoview-close-hover)
    (lean4-ivtest-wait-for "leanKeys.depth() === 0" "the hover closed from Emacs")
    (lean4-infoview-first)
    (lean4-infoview-next)
    (lean4-ivtest-wait-for "leanKeys.current() !== undefined" "a term selected from Emacs")))

(ert-deftest lean4-ivtest-goto-definition ()
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "exact h2")
    (lean4-ivtest-wait-for "leanKeys.text().includes('h2 : b = c')")
    (lean4-ivtest-select "Nat")
    (lean4-ivtest-key "g" "d")
    (lean4-itest--wait-until
     (lambda () (seq-find (lambda (b) (equal (buffer-name b) "Prelude.lean")) (buffer-list)))
     "Emacs to open the definition of Nat")
    (with-current-buffer "Prelude.lean"
      (should (looking-at-p "Nat")))
    (kill-buffer "Prelude.lean")))

(ert-deftest lean4-ivtest-goto-hypothesis ()
  "gd on a hypothesis's name goes to where the proof introduced it."
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "exact h2")
    (lean4-ivtest-wait-for "leanKeys.text().includes('h2 : b = c') && leanKeys.caret()")
    (lean4-infoview-search "h2 :")
    (lean4-ivtest-wait-for "leanKeys.caret().lineText === 'h2 : b = c'" "the search")
    (let ((here (point)))
      (lean4-ivtest-key "g" "d")
      (lean4-itest--wait-until (lambda () (looking-at-p "h2 : b = c)")) "point at h2's binder")
      (xref-go-back)
      (should (= (point) here)))))

(ert-deftest lean4-ivtest-restyle-live ()
  "A theme change restyles the open page without reloading it."
  (lean4-ivtest-with-infoview
    (lean4-ivtest-eval "window.lean4Marker = 1")
    (let ((orig (symbol-function 'lean4-infoview--style)))
      (cl-letf (((symbol-function 'lean4-infoview--style)
                 (lambda () (concat (funcall orig) ":root { --lean4-test: restyled; }\n"))))
        (run-hook-with-args 'enable-theme-functions 'some-theme)
        (lean4-ivtest-wait-for
         "getComputedStyle(document.documentElement).getPropertyValue('--lean4-test').trim() === 'restyled'"
         "the new style")))
    (should (equal (lean4-ivtest-eval "window.lean4Marker") 1))
    (lean4-infoview-refresh-style)
    (lean4-ivtest-wait-for
     "getComputedStyle(document.documentElement).getPropertyValue('--lean4-test').trim() === ''"
     "the style back")))

(ert-deftest lean4-ivtest-copy ()
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "exact h2")
    (lean4-ivtest-wait-for "leanKeys.text().includes('h2 : b = c')")
    (lean4-ivtest-select "b = c")
    (let ((kill-ring nil))
      (lean4-ivtest-key "y")
      (lean4-itest--wait-until (lambda () (car kill-ring)) "the copy")
      (should (equal (car kill-ring) "b = c")))))

;;;; The text cursor

(defun lean4-ivtest-caret ()
  "Return the text cursor's position: (CHARACTER LINE-TEXT COLUMN)."
  (let ((c (lean4-ivtest-eval "leanKeys.caret()")))
    (list (plist-get c :ch) (plist-get c :lineText) (plist-get c :column))))

(defmacro lean4-ivtest-with-goals (&rest body)
  "Run BODY with the goals at `exact hq' in the infoview, the cursor at the top."
  (declare (indent 0) (debug (body)))
  `(lean4-ivtest-with-infoview
     (lean4-ivtest-move-to "exact hq")
     (lean4-ivtest-wait-for "leanKeys.text().includes('hq : q') && leanKeys.caret()")
     (lean4-ivtest-key "g" "g")
     ,@body))

(ert-deftest lean4-ivtest-text-cursor-moves-like-a-buffer ()
  "In the page, Vim's motions move a cursor over lines, words and characters."
  (lean4-ivtest-with-goals
    (should (equal (lean4-ivtest-caret) '("D" "Demo.lean:3:4" 0)))
    (lean4-ivtest-key "3" "j")
    (should (equal (cadr (lean4-ivtest-caret)) "case left"))
    (lean4-ivtest-key "w")
    (should (equal (lean4-ivtest-caret) '("l" "case left" 5)))
    (lean4-ivtest-key "w")
    (should (equal (lean4-ivtest-caret) '("p" "p q : Prop" 0)))
    (lean4-ivtest-key "$")
    (should (equal (lean4-ivtest-caret) '("p" "p q : Prop" 9)))
    (lean4-ivtest-key "b" "b")
    (should (equal (lean4-ivtest-caret) '(":" "p q : Prop" 4)))
    (lean4-ivtest-key "0" "l" "l")
    (should (equal (lean4-ivtest-caret) '("q" "p q : Prop" 2)))
    ;; j and k keep to the column, as in a buffer.
    (lean4-ivtest-key "j" "j")
    (should (equal (lean4-ivtest-caret) '(" " "hq : q" 2)))
    (lean4-ivtest-key "k")
    (should (equal (cadr (lean4-ivtest-caret)) "hp : p"))
    (lean4-ivtest-key "G")
    (should-not (equal (cadr (lean4-ivtest-caret)) "hp : p"))
    (lean4-ivtest-key "g" "g")
    (should (equal (lean4-ivtest-caret) '("D" "Demo.lean:3:4" 0)))
    ;; The cursor is drawn over its character.
    (should (equal (lean4-ivtest-eval "document.getElementById('lean4-caret').textContent") "D"))))

(ert-deftest lean4-ivtest-text-cursor-search-and-copy ()
  (lean4-ivtest-with-goals
    (lean4-infoview-search "hq")
    (lean4-ivtest-wait-for "leanKeys.caret().lineText === 'hq : q'" "the search")
    (let ((kill-ring nil))
      (lean4-ivtest-key "y" "y")
      (lean4-itest--wait-until (lambda () (car kill-ring)) "yy")
      (should (equal (car kill-ring) "hq : q"))
      ;; A selection, made with v and motions.
      (lean4-ivtest-key "v" "e" "e" "y")
      (lean4-itest--wait-until (lambda () (cadr kill-ring)) "v e e y")
      (should (equal (car kill-ring) "hq :"))
      (should-not (lean4-ivtest-eval "leanKeys.selecting()"))
      ;; Search is smart about case, wraps, and n repeats it.
      (lean4-infoview-search "PROP")
      (should (equal (cadr (lean4-ivtest-caret)) "hq : q"))
      (lean4-infoview-search "prop")
      (lean4-ivtest-wait-for "leanKeys.caret().lineText === 'p q : Prop'" "a case-insensitive search")
      (lean4-infoview-search-next)
      (should (equal (cadr (lean4-ivtest-caret)) "p q : Prop")))))

(ert-deftest lean4-ivtest-text-cursor-hover ()
  "K shows the type of the term under the cursor, which then moves in the hover."
  (lean4-ivtest-with-goals
    (lean4-infoview-search "hq")
    (lean4-ivtest-wait-for "leanKeys.caret().lineText === 'hq : q'" "the search")
    (lean4-ivtest-key "$")
    (should (equal (lean4-ivtest-eval "leanKeys.caret().term") "q"))
    (lean4-ivtest-key "K")
    (lean4-ivtest-wait-for "leanKeys.depth() === 1 && leanKeys.caret()?.lineText === 'q : Prop'"
                           "the cursor in the hover")
    (lean4-ivtest-key "w" "w")
    (should (equal (car (lean4-ivtest-caret)) "P"))
    ;; K is done a little after the hover shows; that leaves the cursor alone.
    (sleep-for 0.2)
    (should (equal (car (lean4-ivtest-caret)) "P"))
    (lean4-ivtest-key "Escape")
    (lean4-ivtest-wait-for "leanKeys.depth() === 0" "the hover to close")
    (should (equal (lean4-ivtest-caret) '("q" "hq : q" 5)))))

;; React may show the hover or remove it a while before K or Escape is done.
(ert-deftest lean4-ivtest-text-cursor-hover-fast-keys ()
  "Keys pressed as soon as a hover opens or closes are not lost."
  (lean4-ivtest-with-goals
    (lean4-infoview-search "hq")
    (lean4-ivtest-wait-for "leanKeys.caret().lineText === 'hq : q'" "the search")
    (lean4-ivtest-key "$")
    (cl-flet ((press-when (key condition &rest keys)
                (lean4-ivtest-eval
                 (format "(async () => {
                            const done = leanKeys.key('%s');
                            const end = Date.now() + 10000;
                            while (!(%s) && Date.now() < end) await new Promise(r => setTimeout(r, 0));
                            for (const k of %s) leanKeys.key(k);
                            await done;
                            return true })()"
                         key condition (json-encode (vconcat keys))))))
      (press-when "K" "leanKeys.depth() === 1 && leanKeys.caret()?.lineText === 'q : Prop'"
                  "w" "w")
      (should (equal (car (lean4-ivtest-caret)) "P"))
      (press-when "Escape" "leanKeys.depth() === 0" "h" "h")
      (should (equal (lean4-ivtest-caret) '(":" "hq : q" 3))))))

(ert-deftest lean4-ivtest-text-cursor-from-emacs ()
  "The commands the xwidget buffer binds move the cursor; the toggle switches modes."
  (lean4-ivtest-with-goals
    (lean4-infoview-down 4)
    (lean4-infoview-line-end 1)
    (lean4-ivtest-wait-for "leanKeys.caret().lineText === 'p q : Prop' && leanKeys.caret().column === 9"
                           "C-n and C-e from Emacs")
    (unwind-protect
        (progn
          (lean4-infoview-toggle-cursor)
          (lean4-ivtest-wait-for "leanKeys.mode() === 'term'" "term mode")
          (should (lean4-ivtest-eval "document.getElementById('lean4-caret').hidden"))
          (lean4-infoview-down 1)
          (lean4-ivtest-wait-for "leanKeys.current() !== undefined" "a term selected"))
      (setq lean4-infoview-cursor 'text))))

(defun lean4-ivtest-click (code dx)
  "Click DX pixels right of the element CODE evaluates to, at its middle."
  (lean4-ivtest-eval
   (format "(() => { const r = (%s).getBoundingClientRect();
              document.dispatchEvent(new MouseEvent('mouseup', {bubbles: true, button: 0,
                clientX: r.right + %d, clientY: r.top + r.height / 2})); return true })()"
           code dx)))

(ert-deftest lean4-ivtest-text-cursor-click ()
  "A click puts the cursor on the nearest character, as in a buffer."
  (lean4-ivtest-with-goals
    (let ((prop "[...document.querySelectorAll('#react_root *')].find(e => e.childElementCount === 0 && e.textContent.trim() === 'Prop')"))
      (lean4-ivtest-click prop -3)
      (should (equal (lean4-ivtest-caret) '("p" "p q : Prop" 9)))
      ;; Past the end of the line: its last character.
      (lean4-ivtest-click prop 200)
      (should (equal (lean4-ivtest-caret) '("p" "p q : Prop" 9)))
      ;; Boxes without width, as WebKit gives collapsed white space, are
      ;; not characters: a zero-width space has one in Chrome.
      (unwind-protect
          (progn
            (lean4-ivtest-eval (format "(() => { const z = document.createElement('span');
                                         z.id = 'zero'; z.textContent = '\\u200b';
                                         (%s).after(z); return true })()" prop))
            (lean4-ivtest-wait-for "document.getElementById('zero')" "the zero-width space")
            (should (lean4-ivtest-eval "(() => { const r = document.createRange(); r.selectNodeContents(document.getElementById('zero'));
                                          const b = r.getClientRects()[0]; return b.width === 0 && b.height > 0 })()"))
            (lean4-ivtest-click prop 200)
            (lean4-ivtest-key "$")
            (should (equal (lean4-ivtest-caret) '("p" "p q : Prop" 9)))
            (should (> (lean4-ivtest-eval "parseFloat(document.getElementById('lean4-caret').style.width)") 3)))
        (lean4-ivtest-eval "document.getElementById('zero')?.remove(), true")))))

(ert-deftest lean4-ivtest-text-cursor-blinks ()
  "The cursor blinks as `blink-cursor-mode' says, starting again when it moves."
  (lean4-ivtest-with-goals
    (lean4-ivtest-eval "leanKeys.setFocused(true)")
    (let ((style "(() => { const s = getComputedStyle(document.getElementById('lean4-caret'));
                    return [s.animationName, s.animationIterationCount, s.animationDuration].join(' ') })()"))
      (should (equal (lean4-ivtest-eval style)
                     (if (bound-and-true-p blink-cursor-mode)
                         (format "lean4-caret-blink %d %gs" blink-cursor-blinks (* 2 blink-cursor-interval))
                       "none 1 0s")))
      (when (bound-and-true-p blink-cursor-mode)
        ;; Each move restarts it.
        (lean4-ivtest-eval "window.__anim = document.getElementById('lean4-caret').getAnimations()[0], true")
        (lean4-ivtest-key "j")
        (should (lean4-ivtest-eval "document.getElementById('lean4-caret').getAnimations()[0] !== window.__anim"))
        ;; Not when the window is not selected: then it is hollow.
        (lean4-ivtest-eval "leanKeys.setFocused(false)")
        (should (equal (lean4-ivtest-eval "document.getElementById('lean4-caret').className") "unfocused"))
        (should (equal (lean4-ivtest-eval style) "none 1 0s"))
        (lean4-ivtest-eval "leanKeys.setFocused(true)")))))

(ert-deftest lean4-ivtest-try-this-inserts-into-the-buffer ()
  (lean4-ivtest-with-infoview
    (lean4-ivtest-move-to "exact?")
    (lean4-ivtest-wait-for "leanKeys.text().includes('Try this')" "the Try this suggestion")
    ;; The [apply] button is a widget the server sends with the message.
    (lean4-ivtest-wait-for "[...document.querySelectorAll('*')].some(e => e.children.length === 0 && e.textContent.trim() === '[apply]')"
                           "the [apply] widget")
    (lean4-ivtest-eval "(() => { const e = [...document.querySelectorAll('*')].find(e => e.children.length === 0 && e.textContent.trim() === '[apply]'); e.click(); return true })()")
    (lean4-itest--wait-until (lambda () (not (save-excursion (goto-char (point-min))
                                                             (search-forward "exact?" nil t))))
                             "the suggestion to replace exact?")
    (should (save-excursion (goto-char (point-min)) (re-search-forward "exact .*h" nil t)))
    ;; Put the file back for the other tests.
    (goto-char (point-min))
    (re-search-forward "^  exact .*h.*$")
    (replace-match "  exact?")
    (set-buffer-modified-p nil)))

;;;; Selecting for widgets, and clicking from the keyboard

(defconst lean4-ivtest--widget-source "\
import Lean
open Lean Widget

@[widget_module] def countSelected : Widget.Module where
  javascript := \"
    import * as React from 'react'
    export default function (props) {
      return React.createElement('p', null, 'selected: ' + props.selectedLocations.length)
    }\"

show_panel_widgets [countSelected]

example (a b : Nat) (h : a = b) : b + 0 = a := by
  simp?
  exact h.symm
"
  "A file with a widget that acts on selected terms, as `conv?' does.")

(ert-deftest lean4-ivtest-select-and-click ()
  "s selects the term at the cursor for widgets, and RET clicks a suggestion."
  (lean4-ivtest-with-infoview
    (let* ((file (expand-file-name "Select.lean" (lean4-itest--project)))
           (other (progn (with-temp-file file (insert lean4-ivtest--widget-source))
                         (find-file-noselect file))))
      (unwind-protect
          (with-current-buffer other
            (set-window-buffer (selected-window) other)
            (run-hooks 'post-command-hook)
            (lean4-itest--wait-until #'eglot-current-server "server for Select.lean")
            (lean4-itest--goto "simp?")
            (run-hooks 'post-command-hook)
            (lean4-infoview-send-cursor)
            (lean4-ivtest-wait-for "leanKeys.text().includes('selected: 0')" "the widget")
            ;; The term under the cursor.
            (should (lean4-ivtest-eval "leanKeys.caretTo('b + 0 = a')"))
            (lean4-ivtest-key "s")
            (lean4-ivtest-wait-for "leanKeys.text().includes('selected: 1')" "a selected term")
            (should (equal "b" (lean4-ivtest-eval
                                "document.querySelector('.highlight-selected').innerText")))
            ;; The same key unselects.
            (lean4-ivtest-key "s")
            (lean4-ivtest-wait-for "leanKeys.text().includes('selected: 0')" "no selected term")
            ;; The smallest term around selected text.
            (lean4-ivtest-key "v" "l" "l" "l" "l" "s")
            (lean4-ivtest-wait-for "leanKeys.text().includes('selected: 1')" "a larger term")
            (should (equal "b + 0" (lean4-ivtest-eval
                                    "document.querySelector('.highlight-selected').innerText.replace(/\\u00a0/g, ' ')")))
            ;; A hypothesis, by its name; then none.
            (should (lean4-ivtest-eval "leanKeys.caretTo('h : a = b')"))
            (lean4-ivtest-key "s")
            (lean4-ivtest-wait-for "leanKeys.text().includes('selected: 2')" "the hypothesis")
            (lean4-ivtest-key "S")
            (lean4-ivtest-wait-for "leanKeys.text().includes('selected: 0')" "nothing selected")
            ;; RET on the suggestion of `simp?'.
            (lean4-ivtest-wait-for "leanKeys.caretTo('simp only')" "the suggestion")
            (lean4-ivtest-key "Enter")
            (lean4-itest--wait-until (lambda () (string-search "\n  simp only [" (buffer-string)))
                                     "the suggestion in the code"))
        (with-current-buffer other (set-buffer-modified-p nil))
        (kill-buffer other)
        (delete-file file)))))

(provide 'lean4-infoview-test)
;;; lean4-infoview-test.el ends here
