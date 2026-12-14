;;; bench.el --- Measure lean4-mode overhead on a real file -*- lexical-binding: t -*-

;;; Commentary:

;; Usage: make bench FILE=/path/to/Some.lean
;;
;; Opens FILE in `lean4-mode', waits until the server has elaborated it,
;; and reports:
;; - server traffic (notifications by method, bytes read from the process),
;; - time Emacs spent in lean4-mode's own handlers vs. Eglot/Flymake,
;; - the cost of an edit and of idle goal refreshes.
;;
;; Nothing is saved: the edits are undone and the buffer is killed.

;;; Code:

(require 'cl-lib)
(require 'lean4-mode)

(defvar bench-file (or (getenv "FILE") (error "Set FILE")))
(defvar bench-timeout (string-to-number (or (getenv "BENCH_TIMEOUT") "600")))

;;;; Instrumentation

(defvar bench-times (make-hash-table :test #'eq)
  "Function -> (CALLS . SECONDS).")

(defun bench--instrument (fn)
  "Accumulate call count and time of FN in `bench-times'."
  (advice-add fn :around
              (lambda (orig &rest args)
                (let ((t0 (float-time)))
                  (unwind-protect (apply orig args)
                    (let ((cell (gethash fn bench-times (cons 0 0.0))))
                      (puthash fn (cons (1+ (car cell)) (+ (cdr cell) (- (float-time) t0)))
                               bench-times)))))
              '((name . bench) (depth . -100))))

(defvar bench-bytes 0)
(defvar bench-notifications (make-hash-table :test #'equal))

(defun bench--reset ()
  (clrhash bench-times)
  (clrhash bench-notifications)
  (setq bench-bytes 0))

(advice-add 'eglot-handle-notification :before
            (lambda (_server method &rest _)
              (puthash method (1+ (gethash method bench-notifications 0))
                       bench-notifications)))

(defun bench--count-bytes (proc string)
  (when (string-prefix-p "EGLOT" (process-name proc))
    (cl-incf bench-bytes (string-bytes string))))

(dolist (fn '(eglot-handle-notification
              lean4-fringe-update
              lean4-fringe-update-progress-overlays
              lean4--handle-diagnostics
              lean4-markers-update
              lean4-markers-split-diagnostics
              lean4-info-buffer-refresh
              lean4-info-buffer-redisplay
              lean4--flymake-diag-compat
              lean4--idle-function
              lean4-abbrev--post-self-insert
              lean4-abbrev--post-command
              lean4-semantic-fetch
              lean4-semantic-decode
              lean4-semantic-apply
              flymake-start
              json-parse-buffer
              json-parse-string))
  (when (fboundp fn) (bench--instrument fn)))

(defun bench--report (title)
  (princ (format "\n== %s\n" title))
  (princ (format "  bytes from server: %.1f MB\n" (/ bench-bytes 1e6)))
  (let (notes)
    (maphash (lambda (k v) (push (cons k v) notes)) bench-notifications)
    (dolist (n (sort notes (lambda (a b) (> (cdr a) (cdr b)))))
      (princ (format "  %6d  %s\n" (cdr n) (car n)))))
  (let (rows)
    (maphash (lambda (k v) (push (list k (car v) (cdr v)) rows)) bench-times)
    (dolist (r (sort rows (lambda (a b) (> (nth 2 a) (nth 2 b)))))
      (princ (format "  %8.1f ms %7d calls  %s\n" (* 1000 (nth 2 r)) (nth 1 r) (nth 0 r))))))

(defun bench--wait (pred timeout)
  (let ((deadline (+ (float-time) timeout)))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall pred)))

;;;; Run

(let* ((buf (find-file-noselect bench-file))
       (proc-filter-added nil))
  (set-window-buffer (selected-window) buf)
  (with-current-buffer buf
    (lean4-ensure-info-buffer lean4-info-buffer-name)
    (display-buffer lean4-info-buffer-name)
    (bench--reset)
    (let ((t0 (float-time)))
      (run-hooks 'post-command-hook)
      (bench--wait #'eglot-current-server 60)
      (let ((proc (jsonrpc--process (eglot-current-server))))
        (add-function :before (process-filter proc) (lambda (s str) (bench--count-bytes s str)))
        (setq proc-filter-added t))
      ;; Elaborated: progress reported at least once and now empty.
      (let ((seen nil))
        (bench--wait (lambda ()
                       (when (> (length lean4-fringe-data) 0) (setq seen t))
                       (and seen (= (length lean4-fringe-data) 0)
                            (not lean4--diagnostics-pending)))
                     bench-timeout))
      (accept-process-output nil 1)
      (princ (format "\nFILE %s (%d lines)\n" bench-file (count-lines (point-min) (point-max))))
      (princ (format "elaborated in %.1f s; %d diagnostics; %d goals-accomplished marks\n"
                     (- (float-time) t0) (length (flymake-diagnostics))
                     (length lean4-markers--overlays)))
      (bench--report "open + elaborate"))

    ;; Idle goal refreshes: 3 s of idling at one position.
    (goto-char (point-min))
    (re-search-forward "^  \\(simp\\|rw\\|exact\\|intro\\|apply\\)" nil t)
    (bench--reset)
    (let ((t0 (float-time)))
      (while (< (float-time) (+ t0 3))
        (lean4--idle-function)
        (accept-process-output nil 0.3)))
    (bench--report "3 s idle at one tactic (idle function called every 0.3 s)")

;; Semantic highlighting: scroll through the file a window at a
    ;; time, fetching the visible range at each stop, as when reading.
    (when lean4-semantic-mode
      (bench--reset)
      (let ((stops 0) (t0 (float-time)))
        (goto-char (point-min))
        (while (< (point) (point-max))
          (set-window-start (selected-window) (point))
          (lean4-semantic-fetch)
          (bench--wait (lambda () (not lean4-semantic--in-flight)) 60)
          (cl-incf stops)
          (forward-line 60))
        (princ (format "\nsemantic tokens: %d windows fetched in %.1f s; %d overlays\n"
                       stops (- (float-time) t0)
                       (cl-count-if (lambda (ov) (overlay-get ov 'lean4-semantic))
                                    (overlays-in (point-min) (point-max))))))
      (bench--report "semantic highlighting, scrolling through the file"))

    ;; An edit in the middle of the file, then wait for re-elaboration.
    (bench--reset)
    (let ((t0 (float-time)))
      (goto-char (/ (point-max) 2))
      (end-of-line)
      (dolist (c (string-to-list " "))
        (let ((last-command-event c) (this-command 'self-insert-command))
          (self-insert-command 1 c)
          (run-hooks 'post-command-hook)))
      (eglot--signal-textDocument/didChange)
      (let ((seen nil))
        (bench--wait (lambda ()
                       (when (> (length lean4-fringe-data) 0) (setq seen t))
                       (and seen (= (length lean4-fringe-data) 0)))
                     bench-timeout))
      (princ (format "\nre-elaborated after edit in %.1f s\n" (- (float-time) t0)))
      (bench--report "edit + re-elaborate"))
    (set-buffer-modified-p nil))
  (let ((server (with-current-buffer buf (eglot-current-server))))
    (kill-buffer buf)
    (when server (ignore-errors (eglot-shutdown server)))))

;;; bench.el ends here
