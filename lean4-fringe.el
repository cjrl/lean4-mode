;;; lean4-fringe.el --- Show Lean processing progress in the editor fringe -*- lexical-binding: t; -*-
;;
;; Copyright (c) 2016 Microsoft Corporation. All rights reserved.
;; Released under Apache 2.0 license as described in the file LICENSE.
;;
;; Authors: Gabriel Ebner, Sebastian Ullrich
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
;;
;; Show Lean processing progress: a thin bar in the fringe beside the
;; lines still being elaborated (as VS Code's gutter does), and how far
;; along the file is in the mode line.  See `lean4-show-file-progress'.
;; When Lean stops processing a file (a fatal error, usually imports
;; that failed to build), lean4-markers.el says so in the header line.
;;
;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'lean4-settings)
(require 'lean4-util)

(declare-function lean4-markers-set-fatal "lean4-markers")

(defface lean4-fringe-face
  nil
  "Face of the text whose processing bar is shown (unused by default)."
  :group 'lean4)

(defface lean4-fringe-progress-face
  '((t :inherit warning))
  "Face of the processing bar in the fringe.
Only its foreground is used: the bar is a thin stripe in that colour."
  :group 'lean4)

(defface lean4-fringe-mode-line-face
  '((t :inherit shadow))
  "Face of the progress shown in the mode line."
  :group 'lean4)

(when (fboundp 'define-fringe-bitmap)
  ;; A two-pixel stripe at the outer edge of the left fringe, repeated
  ;; to fill each line, like VS Code's 4/18 gutter bar.
  (define-fringe-bitmap 'lean4-fringe-bar [#b01100000] nil 8 '(center t)))

(defvar-local lean4-fringe-data nil
  "The last `$/lean/fileProgress' ranges for this buffer.")

(defvar-local lean4-fringe--busy-since nil
  "When Lean started processing this buffer, or nil while it is idle.")

(defvar-local lean4-fringe--percent nil
  "How far through the file Lean is, as a percentage, or nil.")

(defvar-local lean4-fringe-delay-timer nil)

(defun lean4-fringe--in (place)
  "Return non-nil if progress is to be shown in PLACE (`fringe' or `mode-line')."
  (memq lean4-show-file-progress (list t 'both place)))

(defun lean4-fringe--processing ()
  "Return the progress items for ranges still being processed."
  (cl-remove-if-not (lambda (item) (eql (cl-getf item :kind 1) 1))
                    (append lean4-fringe-data nil)))

(defun lean4-fringe--fatal-p ()
  "Return non-nil if Lean reported a fatal error for this buffer."
  (cl-some (lambda (item) (eql (cl-getf item :kind) 2))
           (append lean4-fringe-data nil)))

(defun lean4-fringe--compute-percent (items)
  "Return how far through the buffer ITEMS begin, as a percentage."
  (when items
    (let ((first (apply #'min (mapcar (lambda (item)
                                        (cl-getf (cl-getf (cl-getf item :range) :start) :line))
                                      items)))
          (total (save-restriction (widen) (max 1 (count-lines (point-min) (point-max))))))
      (min 99 (/ (* 100 first) total)))))

(defun lean4-fringe-mode-line ()
  "Return the progress shown in the mode line, or nil while Lean is idle."
  (when (and lean4-fringe--percent (lean4-fringe--in 'mode-line))
    (propertize (format " ⋯%d%%" lean4-fringe--percent)
                'face 'lean4-fringe-mode-line-face
                'help-echo "Lean is processing this file")))

(defun lean4-fringe-update-progress-overlays ()
  "Update processing bars in the current buffer."
  ;; Find the old bars by their property, not a buffer-local list: a
  ;; list is wiped when the major mode runs again (`revert-buffer',
  ;; `normal-mode'), and its bars would then stay forever.
  (save-restriction
    (widen)
    (remove-overlays (point-min) (point-max) 'lean4-fringe t))
  (when (and (lean4-fringe--in 'fringe)
             lean4-fringe--busy-since
             (>= (- (float-time) lean4-fringe--busy-since) lean4-file-progress-delay))
    (let ((items (lean4-fringe--processing)))
      (dolist (reg (lean4-lsp-ranges-to-regions
                    (mapcar (lambda (item) (cl-getf item :range)) items)))
        (let ((ov (make-overlay (car reg) (cdr reg))))
          (overlay-put ov 'lean4-fringe t)
          (overlay-put ov 'face 'lean4-fringe-face)
          (overlay-put ov 'line-prefix
                       (propertize " " 'display
                                   '(left-fringe lean4-fringe-bar lean4-fringe-progress-face)))
          (overlay-put ov 'help-echo "Lean is processing this"))))))

(defun lean4-fringe--schedule (delay)
  "Redraw the processing bars of the current buffer in DELAY seconds."
  (unless lean4-fringe-delay-timer
    (setq lean4-fringe-delay-timer
          (run-at-time delay nil
                       (lambda (buf)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (setq lean4-fringe-delay-timer nil)
                             (lean4-fringe-update-progress-overlays)
                             ;; Still within the delay: come back when it ends.
                             (when lean4-fringe--busy-since
                               (let ((left (- (+ lean4-fringe--busy-since lean4-file-progress-delay)
                                              (float-time))))
                                 (when (> left 0) (lean4-fringe--schedule left)))))))
                       (current-buffer)))))

(defun lean4-fringe-update (server processing uri)
  "Record PROCESSING ranges for URI on SERVER and redraw them shortly."
  (lean4-with-uri-buffers server uri
			  (setq lean4-fringe-data processing)
			  (let ((items (lean4-fringe--processing)))
			    (setq lean4-fringe--busy-since (and items (or lean4-fringe--busy-since (float-time)))
				  lean4-fringe--percent (lean4-fringe--compute-percent items)))
			  (force-mode-line-update)
			  (lean4-markers-set-fatal (and lean4-show-file-progress (lean4-fringe--fatal-p)))
			  ;; Bars appear only once processing has lasted `lean4-file-progress-delay',
			  ;; so quick re-checks while typing do not flicker; they go at once.
			  (lean4-fringe--schedule
			   (if lean4-fringe--busy-since
			       (max 0.3 (- (+ lean4-fringe--busy-since lean4-file-progress-delay) (float-time)))
			     0))))

(defun lean4-fringe-clear ()
  "Remove this buffer's processing bars, including ones left by an earlier mode."
  (save-restriction
    (widen)
    (remove-overlays (point-min) (point-max) 'lean4-fringe t)))

(provide 'lean4-fringe)
;;; lean4-fringe.el ends here
