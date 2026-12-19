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
;; Show Lean processing progress in the editor fringe
;;
;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'lean4-settings)
(require 'lean4-util)

(defface lean4-fringe-face
  nil
  "Face to highlight Lean file progress."
  :group 'lean4)

(if (fboundp 'define-fringe-bitmap)
    (define-fringe-bitmap 'lean4-fringe-fringe-bitmap
      (vector) 16 8))

(defface lean4-fringe-fringe-processing-face
  '((((class color) (background light))
     :background "chocolate1")
    (((class color) (background dark))
     :background "navajo white")
    (t :inverse-video t))
  "Face to highlight the fringe of Lean file processing progress."
  :group 'lean4)

(defface lean4-fringe-fringe-fatal-error-face
  '((((class color) (background light))
     :background "red")
    (((class color) (background dark))
     :background "red")
    (t :inverse-video t))
  "Face to highlight the fringe of Lean file fatal errors."
  :group 'lean4)

(defun lean4-fringe-fringe-face (lean-file-progress-processing-info)
  "Return the fringe face for LEAN-FILE-PROGRESS-PROCESSING-INFO."
  (let ((kind (cl-getf lean-file-progress-processing-info :kind)))
    (cond
     ((eq kind 1) 'lean4-fringe-fringe-processing-face)
     (t 'lean4-fringe-fringe-fatal-error-face))))

(defvar-local lean4-fringe-data nil)

(defun lean4-fringe-update-progress-overlays ()
  "Update processing bars in the current buffer."
  ;; Find the old bars by their property, not a buffer-local list: a
  ;; list is wiped when the major mode runs again (`revert-buffer',
  ;; `normal-mode'), and its bars would then stay forever.
  (save-restriction
    (widen)
    (remove-overlays (point-min) (point-max) 'lean4-fringe t))
  (when lean4-show-file-progress
    (cl-loop
     for item across (vconcat lean4-fringe-data)
     for reg in (lean4-lsp-ranges-to-regions
                 (mapcar (lambda (item) (cl-getf item :range))
                         (append lean4-fringe-data nil)))
     do
     (let* ((ov (make-overlay (car reg) (cdr reg))))
       (overlay-put ov 'lean4-fringe t)
       (overlay-put ov 'face 'lean4-fringe-face)
       (overlay-put ov 'line-prefix
                    (propertize " " 'display
                                `(left-fringe lean4-fringe-fringe-bitmap ,(lean4-fringe-fringe-face item))))
       (overlay-put ov 'help-echo (format "processing..."))))))

(defvar-local lean4-fringe-delay-timer nil)

(defun lean4-fringe-update (server processing uri)
  "Record PROCESSING ranges for URI on SERVER and redraw them shortly."
  (lean4-with-uri-buffers server uri
    (setq lean4-fringe-data processing)
    ;; The callback clears the timer, so a non-nil value means one is
    ;; pending (no need to scan `timer-list' on every notification).
    (unless lean4-fringe-delay-timer
      (setq lean4-fringe-delay-timer
            (run-at-time 0.3 nil
                         (lambda (buf)
                           (when (buffer-live-p buf)
                             (with-current-buffer buf
                               (lean4-fringe-update-progress-overlays)
                               (setq lean4-fringe-delay-timer nil))))
                         (current-buffer))))))

(provide 'lean4-fringe)
;;; lean4-fringe.el ends here
