;;; record-demos.el --- Record the README's tour on a virtual display -*- lexical-binding: t -*-

;;; Commentary:

;; Run by record.sh, in an Emacs with your own init.el (the tour was
;; recorded with evil, company, eldoc-box and solarized-dark), on a
;; virtual X display.  Scenes press real keys with `execute-kbd-macro'
;; while ffmpeg records the screen to SCENE.mkv in $DEMO_OUT; titles go
;; to SCENE-titles.txt, for captions.py to draw on afterwards.

;;; Code:

(require 'cl-lib)

(defvar demo-project
  (expand-file-name "project/" (file-name-directory (or load-file-name buffer-file-name))))
(defvar demo-dir (file-name-as-directory (or (getenv "DEMO_OUT") temporary-file-directory)))
(defvar demo-ffmpeg-program (or (getenv "DEMO_FFMPEG") "ffmpeg"))
(defvar demo-display (or (getenv "DISPLAY") ":99"))
(defvar demo-ffmpeg nil)
(defvar demo-scenes (split-string (or (getenv "DEMO_SCENES") "") "," t))

;; Keep the user's own state files untouched.
(setq recentf-save-file (expand-file-name "recentf" demo-dir)
      savehist-file (expand-file-name "history" demo-dir)
      custom-safe-themes t
      inhibit-message nil
      echo-keystrokes 0)

(defface demo-key '((t :inherit font-lock-keyword-face :weight bold
                       :box (:line-width (6 . 2) :style released-button)))
  "Face of the keys in captions.")

(defun demo-caption (keys text)
  "Show KEYS (or nil) and TEXT in the echo area."
  (let ((message-log-max nil))
    (message "%s%s" (if keys (concat (propertize (concat " " keys " ") 'face 'demo-key) "   ") "")
             (propertize text 'face '(:weight bold)))))

(defun demo-wait (seconds)
  "Let Emacs run (redisplay, processes, timers, idle timers) for SECONDS."
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end)
      (redisplay t)
      (sit-for 0.03))))

(defun demo-keys (keys text &optional pause)
  "Caption KEYS with TEXT, press them, and wait PAUSE seconds (default 1.6)."
  (demo-caption keys text)
  (demo-wait 0.5)
  (execute-kbd-macro (kbd keys))
  (demo-wait (or pause 1.6)))

(defun demo-type (keys text &optional pause)
  "As `demo-keys', but press KEYS one at a time, as typing."
  (demo-caption keys text)
  (demo-wait 0.4)
  (dolist (key (split-string keys " " t))
    (execute-kbd-macro (kbd key))
    (demo-wait 0.25))
  (demo-wait (or pause 1.4)))

(defun demo-record-start (name)
  "Start recording the screen to NAME.mkv."
  (setq demo-ffmpeg
        (make-process
         :name "ffmpeg" :buffer (get-buffer-create " *ffmpeg*") :connection-type 'pipe :noquery t
         :command (list demo-ffmpeg-program "-y" "-loglevel" "error" "-f" "x11grab"
                        "-draw_mouse" "0" "-framerate" "25" "-video_size" "1280x800" "-i" demo-display
                        "-c:v" "libx264rgb" "-preset" "ultrafast" "-crf" "0"
                        (expand-file-name (concat name ".mkv") demo-dir))))
  (setq demo-record-t0 (float-time) demo-titles nil demo-current-scene name)
  (demo-wait 0.6))

(defun demo-record-stop ()
  "Stop recording."
  (demo-wait 0.4)
  (process-send-string demo-ffmpeg "q")
  (while (process-live-p demo-ffmpeg) (accept-process-output demo-ffmpeg 0.1))
  (with-temp-file (expand-file-name (concat demo-current-scene "-titles.txt") demo-dir)
    (dolist (title (reverse demo-titles))
      (insert (format "%.2f\t%s\n" (car title) (or (cdr title) ""))))))

(defun demo-screenshot (name)
  "Save a still of the screen as NAME.png."
  (call-process "import" nil nil nil "-display" demo-display "-window" "root"
                (expand-file-name (concat name ".png") demo-dir)))

(defun demo-goto (string)
  "Put point at the start of STRING in the Lean buffer."
  (goto-char (point-min))
  (search-forward string)
  (goto-char (match-beginning 0))
  (run-hooks 'post-command-hook))

(defun demo-infoview-window ()
  (get-buffer-window (lean4-infoview-xwidget-buffer)))

(defvar demo-lean-buffer nil)

(defun demo-reset (string)
  "Select the Lean window, at STRING, with the infoview beside it."
  (select-window (get-buffer-window demo-lean-buffer))
  (evil-normal-state)
  (demo-goto string)
  (lean4-infoview-send-cursor)
  (lean4-infoview--key "gg")
  (message nil)
  (demo-wait 2.5))

;;;; Scenes

(defvar demo-cube-file (getenv "DEMO_CUBE")
  "Cube.lean, in a built project that requires ProofWidgets (see cube/).")

(defun demo-slider (value)
  "Set the cube's time slider to VALUE (0 to 100), as dragging it would."
  (lean4-infoview-eval
   (format "(() => { const i = document.querySelector('input[type=range]'); if (!i) return;
 Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(i, '%d');
 i.dispatchEvent(new Event('input', {bubbles: true})) })()" value)))

(defun demo-drag (dx dy steps)
  "Drag across the cube's canvas by DX, DY pixels in STEPS moves."
  (lean4-infoview-eval
   (format "(() => { const c = document.querySelector('canvas'); if (!c) return;
 const r = c.getBoundingClientRect(); const x = r.left + r.width / 2, y = r.top + r.height / 2;
 const ev = (type, px, py) => c.dispatchEvent(new PointerEvent(type, {bubbles: true, clientX: px, clientY: py,
   pointerId: 1, pointerType: 'mouse', button: 0, buttons: 1, isPrimary: true}));
 ev('pointerdown', x, y); let k = 0;
 const step = () => { k++; ev('pointermove', x + %d * k / %d, y + %d * k / %d);
   if (k < %d) requestAnimationFrame(step); else ev('pointerup', x + %d, y + %d) };
 requestAnimationFrame(step) })()" dx steps dy steps steps dx dy)))

(defvar demo-tour-file (expand-file-name "Tour.lean" demo-project))
(defvar demo-record-t0 nil "When the recording started.")
(defvar demo-current-scene nil)
(defvar demo-titles nil "Titles shown, newest first: (SECONDS . TEXT).")

(defun demo-title (text)
  "Caption the recording with TEXT from now on; nil for none.
The captions are drawn onto the video afterwards, from titles.txt."
  (let ((message-log-max nil)) (message nil))
  (push (cons (- (float-time) demo-record-t0) text) demo-titles))

(defun demo-insert-slowly (text &optional delay)
  "Type TEXT one character at a time, as keys."
  (dolist (c (string-to-list text))
    (unless (eq evil-state 'insert) (evil-insert-state))
    (execute-kbd-macro (vector c))
    (demo-wait (or delay 0.11))))

(defvar demo-frame nil "The frame being recorded.")

(defun demo-show (buffer)
  "Show BUFFER in the code window and select it."
  (unless (frame-live-p demo-frame) (setq demo-frame (selected-frame)))
  (select-frame demo-frame)
  (let ((win (window-main-window demo-frame)))
    (select-window win)
    (switch-to-buffer buffer)
    (evil-normal-state)))

(defvar demo-cube-buffer nil)

(defun demo-prepare-tour ()
  (setq demo-cube-buffer (find-file-noselect demo-cube-file))
  (setq demo-lean-buffer (find-file-noselect demo-tour-file))
  (dolist (b (list demo-cube-buffer demo-lean-buffer))
    (demo-show b)
    (run-hooks 'post-command-hook)
    (unless (eglot-current-server) (eglot-ensure) (run-hooks 'post-command-hook))
    (with-timeout (120 (error "Lean did not start for %s" b))
      (while (not (eglot-current-server)) (demo-wait 0.3)))
    ;; Docs go to eldoc's buffer (for the popup), not the echo area.
    (setq-local eldoc-display-functions '(eldoc-display-in-buffer)))
  ;; The proof to finish by completion, and a first completion to warm
  ;; the server up.
  (with-current-buffer demo-lean-buffer
    (demo-goto "sorry")
    (delete-region (point) (line-end-position))
    (evil-insert-state)
    (demo-insert-slowly "exact Nat.add_co" 0.05)
    (demo-wait 3)
    (with-temp-file (expand-file-name "company.txt" demo-dir)
      (insert (format "company-mode %S backends %S candidates %S\n"
                      (bound-and-true-p company-mode) company-backends
                      (seq-take company-candidates 8))))
    (company-abort)
    (delete-region (progn (back-to-indentation) (point)) (line-end-position))
    (insert "sorry")
    (evil-normal-state))
  (demo-show demo-cube-buffer)
  (demo-goto "#html")
  (lean4-infoview-send-cursor)
  (setq company-echo-delay 1e9)
  (message nil)
  (demo-wait 12))

(defun demo-scene-tour ()
  ;; 1. The infoview, with a user widget.
  (demo-show demo-cube-buffer)
  (demo-goto "#html")
  (demo-title "The VS Code infoview, widgets and all")
  (demo-wait 2.0)
  (dolist (v (number-sequence 100 0 -3)) (demo-slider v) (demo-wait 0.05))
  (demo-wait 0.6)
  (dolist (v (number-sequence 0 100 3)) (demo-slider v) (demo-wait 0.05))
  (demo-drag 260 40 45)
  (demo-wait 2.2)
  ;; 2. Hovers, in the code and in the goal.
  (demo-show demo-lean-buffer)
  (demo-goto "show triangle k")
  (forward-word 1) (forward-char 1)
  (lean4-infoview-send-cursor)
  (demo-title "Types and docs on hover, in the code and in the goal")
  (eldoc)
  (demo-wait 2.2)
  (eldoc-box-help-at-point)
  (demo-wait 3.0)
  (eldoc-box-quit-frame)
  (lean4-infoview--key "gg")
  (execute-kbd-macro (kbd "C-w l"))
  (demo-wait 0.6)
  (execute-kbd-macro (kbd "/ i h RET"))
  (demo-wait 0.5)
  (execute-kbd-macro (kbd "w w"))
  (demo-wait 0.8)
  (execute-kbd-macro (kbd "K"))
  (demo-wait 1.6)
  (execute-kbd-macro (kbd "K"))
  (demo-wait 2.8)
  (execute-kbd-macro (kbd "<escape> <escape>"))
  (execute-kbd-macro (kbd "C-w h"))
  (demo-wait 0.6)
  ;; 3. The statement stays pinned over its proof.
  (demo-show demo-lean-buffer)
  (demo-title "The statement stays pinned while you scroll its proof")
  (goto-char (point-min))
  (set-window-start nil (point-min))
  (demo-goto "theorem triangle_facts")
  (forward-line 6)
  (demo-wait 1.2)
  (dotimes (_ 14)
    (evil-scroll-line-down 1)
    (demo-wait 0.18))
  (demo-wait 2.4)
  (dotimes (_ 14)
    (evil-scroll-line-up 1)
    (demo-wait 0.1))
  (demo-wait 0.8)
  ;; 4. Completion.
  (demo-show demo-lean-buffer)
  (demo-title "Fast completion from Lean's own server")
  (demo-goto "sorry")
  (recenter 6)
  (demo-wait 0.8)
  (delete-region (point) (line-end-position))
  (evil-insert-state)
  (demo-wait 0.8)
  (demo-insert-slowly "exact Nat.add_comm")
  (demo-wait 1.6)
  (demo-insert-slowly " a b")
  (demo-wait 0.4)
  (execute-kbd-macro (kbd "<escape>"))
  (lean4-infoview-send-cursor)
  (demo-wait 3.0)
  (demo-title nil)
  (demo-wait 0.5))

(defun demo-scene-still ()
  (demo-reset "omega")
  (demo-screenshot "still"))

;;;; Driver

(defun demo-run ()
  (condition-case err
      (progn
        ;; A cursor that is always drawn reads better in a recording.
        (blink-cursor-mode -1)
        (set-face-attribute 'default nil
                            :height (round (* 1.1 (face-attribute 'default :height))))
        (set-frame-position nil 0 0)
        (set-frame-size nil 1280 800 t)
        ;; With no window manager, keyboard focus follows the pointer:
        ;; keep it in a corner, away from popups.
        (set-mouse-pixel-position (selected-frame) 2 2)
        (delete-other-windows)
        (find-file (expand-file-name "Demo.lean" demo-project))
        (setq demo-lean-buffer (current-buffer))
        ;; `eglot-ensure' connects from the command loop's next command.
        (run-hooks 'post-command-hook)
        (unless (eglot-current-server) (eglot-ensure) (run-hooks 'post-command-hook))
        (with-timeout (90 (error "Lean did not start"))
          (while (not (eglot-current-server)) (demo-wait 0.3))
          (demo-wait 6))
        (lean4-infoview-install)        ; without asking
        (lean4-infoview-open)
        (with-timeout (60 (error "The infoview did not load"))
          (while (not (lean4-infoview--ready-clients)) (demo-wait 0.3)))
        (demo-wait 4)
        (dolist (scene demo-scenes)
          (when (fboundp (intern (concat "demo-scene-" scene)))
            (when (fboundp (intern (concat "demo-prepare-" scene)))
              (funcall (intern (concat "demo-prepare-" scene))))
            (unless (equal scene "still") (demo-record-start scene))
            (handler-bind ((error (lambda (_e)
                                    (with-temp-file (expand-file-name "backtrace.txt" demo-dir)
                                      (insert (with-output-to-string (backtrace)))))))
              (funcall (intern (concat "demo-scene-" scene))))
            (unless (equal scene "still") (demo-record-stop)))))
    (error (with-temp-file (expand-file-name "error.txt" demo-dir)
             (insert (format "%S" err)))))
  (setq kill-emacs-hook nil)
  (kill-emacs 0))

(run-with-timer 1 nil #'demo-run)

;;; record-demos.el ends here
