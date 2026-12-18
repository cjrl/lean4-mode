;;; record-demos.el --- Record the README's demos on a virtual display -*- lexical-binding: t -*-

;;; Commentary:

;; Run by record.sh, in an Emacs with your own init.el (the demos were
;; recorded with evil and solarized-dark), on a virtual X display.  Each
;; scene presses real keys with `execute-kbd-macro', captioned in the
;; echo area, while ffmpeg records the screen to SCENE.mkv in $DEMO_OUT.
;; The cube scene drives the widget's slider and canvas with page events.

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
  "Let Emacs run (redisplay, processes, timers) for SECONDS."
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end)
      (redisplay t)
      (accept-process-output nil 0.03))))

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
                        "-framerate" "25" "-video_size" "1280x800" "-i" demo-display
                        "-c:v" "libx264rgb" "-preset" "ultrafast" "-crf" "0"
                        (expand-file-name (concat name ".mkv") demo-dir))))
  (demo-wait 0.6))

(defun demo-record-stop ()
  "Stop recording."
  (demo-wait 0.4)
  (process-send-string demo-ffmpeg "q")
  (while (process-live-p demo-ffmpeg) (accept-process-output demo-ffmpeg 0.1)))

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

(defun demo-scene-cursor ()
  (demo-reset "omega")
  (demo-caption nil "The real Lean infoview, inside Emacs, beside the proof")
  (demo-wait 2.4)
  (demo-keys "C-w l" "Into the infoview, as into any window")
  (demo-type "j j j j j j" "j k move a block cursor over the goal")
  (demo-type "w w w w w" "w b e move by words, as in a buffer" 1.0)
  (demo-keys "$" "$ and 0: end and start of the line")
  (demo-keys "0" "$ and 0: end and start of the line" 1.0)
  (demo-keys "k" "The term under the cursor is highlighted" 0.8)
  (demo-type "w w" "The term under the cursor is highlighted" 1.4)
  (demo-keys "K" "K shows its type" 2.4)
  (demo-keys "K" "K again: hovers inside hovers, with the docs" 3.2)
  (demo-keys "<escape> <escape>" "ESC closes them" 1.2)
  (demo-keys "y y" "yy, yw, yiw, yt copy to the kill ring" 2.2)
  (demo-keys "C-w h" "And back to the code" 1.6))

(defun demo-scene-goto ()
  (demo-reset "omega")
  (demo-caption nil "gd works on hypotheses too")
  (demo-wait 1.8)
  (demo-keys "C-w l" "Into the infoview")
  (demo-keys "/ i h RET" "Find the induction hypothesis ih")
  (demo-keys "g d" "gd goes to where the proof introduced it" 2.6)
  (demo-keys "C-o" "C-o comes back, as after any jump" 2.0)
  (demo-keys "C-w l" "On a constant, gd opens its definition")
  (demo-keys "/ o d d S u m RET" "On a constant, gd opens its definition")
  (demo-keys "g d" "On a constant, gd opens its definition" 2.6)
  (demo-keys "C-o" "C-o comes back" 1.8))

(defun demo-scene-theme ()
  (demo-reset "omega")
  (demo-caption nil "The infoview takes its colors and font from Emacs")
  (demo-wait 2.0)
  (demo-keys "C-w l" "Into the infoview")
  (demo-type "+ +" "+ - (or C-x C-+ C-x C--) scale its text" 1.4)
  (demo-type "- -" "+ - (or C-x C-+ C-x C--) scale its text" 1.4)
  (demo-keys "j j j j j w w" "Theme colors, highlights included" 1.2)
  (demo-caption "M-x load-theme" "A new theme restyles it at once")
  (demo-wait 1.0)
  (mapc #'disable-theme custom-enabled-themes)
  (load-theme 'solarized-light t)
  (demo-wait 1.2)
  (demo-keys "K" "A new theme restyles it at once" 3.0)
  (demo-keys "<escape>" "A new theme restyles it at once" 0.8)
  (demo-caption "M-x load-theme" "A new theme restyles it at once")
  (demo-wait 0.6)
  (mapc #'disable-theme custom-enabled-themes)
  (load-theme 'solarized-dark t)
  (demo-wait 2.4)
  (demo-keys "C-w h" "Back to the code" 1.2))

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

(defun demo-prepare-cube ()
  (find-file demo-cube-file)
  (run-hooks 'post-command-hook)
  (unless (eglot-current-server) (eglot-ensure) (run-hooks 'post-command-hook))
  (with-timeout (120 (error "Lean did not start for the cube"))
    (while (not (eglot-current-server)) (demo-wait 0.3)))
  (setq demo-lean-buffer (current-buffer))
  (demo-goto "#html")
  (lean4-infoview-send-cursor)
  (demo-wait 12))

(defun demo-scene-cube ()
  (demo-reset "#html")
  (demo-caption nil "User widgets run in the infoview: the ProofWidgets Rubik's cube")
  (demo-wait 3.0)
  (demo-caption nil "Its slider plays the moves back")
  (dolist (v (number-sequence 100 0 -2)) (demo-slider v) (demo-wait 0.06))
  (demo-wait 1.0)
  (dolist (v (number-sequence 0 100 2)) (demo-slider v) (demo-wait 0.06))
  (demo-wait 1.0)
  (demo-caption nil "and it turns as you drag it")
  (demo-drag 260 40 50)
  (demo-wait 2.2)
  (demo-drag -160 -90 40)
  (demo-wait 2.4))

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
        (delete-other-windows)
        (find-file (expand-file-name "Demo.lean" demo-project))
        (setq demo-lean-buffer (current-buffer))
        ;; `eglot-ensure' connects from the command loop's next command.
        (run-hooks 'post-command-hook)
        (unless (eglot-current-server) (eglot-ensure) (run-hooks 'post-command-hook))
        (with-timeout (90 (error "Lean did not start"))
          (while (not (eglot-current-server)) (demo-wait 0.3))
          (demo-wait 6))
        (lean4-infoview-open)
        (with-timeout (60 (error "The infoview did not load"))
          (while (not (lean4-infoview--ready-clients)) (demo-wait 0.3)))
        (demo-wait 4)
        (dolist (scene demo-scenes)
          (when (fboundp (intern (concat "demo-scene-" scene)))
            (when (fboundp (intern (concat "demo-prepare-" scene)))
              (funcall (intern (concat "demo-prepare-" scene))))
            (unless (equal scene "still") (demo-record-start scene))
            (funcall (intern (concat "demo-scene-" scene)))
            (unless (equal scene "still") (demo-record-stop)))))
    (error (with-temp-file (expand-file-name "error.txt" demo-dir)
             (insert (format "%S" err)))))
  (setq kill-emacs-hook nil)
  (kill-emacs 0))

(run-with-timer 1 nil #'demo-run)

;;; record-demos.el ends here
