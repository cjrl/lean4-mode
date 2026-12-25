;;; lean4-util.el --- Utilities for lean4-mode -*- lexical-binding: t -*-

;; Copyright (c) 2014 Microsoft Corporation. All rights reserved.
;; Released under Apache 2.0 license as described in the file LICENSE.
;;
;; Author: Soonho Kong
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

;; This library provides utilities for `lean4-mode'.

;;; Code:

(require 'cl-lib)
(require 'lean4-settings)

(defun lean4-line-offset (&optional pos)
  "Return the byte-offset of POS or current position.
Counts from the beginning of the line."
  (interactive)
  (let* ((pos (or pos (point)))
         (bol-pos
          (save-excursion
            (goto-char pos)
            (beginning-of-line)
            (point))))
    (- pos bol-pos)))

(defun lean4-pos-at-line-col (l c)
  "Return the point of the given line L and column C."
  ;; http://emacs.stackexchange.com/a/8083
  (save-excursion
    (goto-char (point-min))
    (forward-line (- l 1))
    (move-to-column c)
    (point)))

(defun lean4-whitespace-cleanup ()
  "Delete trailing whitespace if `lean4-delete-trailing-whitespace' is t."
  (when lean4-delete-trailing-whitespace
    (delete-trailing-whitespace)))

;; Flymake's accessors are inlined when compiled, with the layout of the
;; Flymake found then.  A package manager may compile us against another
;; version than the one Emacs runs (straight.el does so when Flymake is
;; both installed and declared built-in), and the inlined code then reads
;; the wrong field.  Looking the functions up when called avoids that.

(defun lean4-diagnostic-data (diag)
  "Return the data of the Flymake diagnostic DIAG."
  (funcall (symbol-function 'flymake-diagnostic-data) diag))

(defun lean4-diagnostic-text (diag)
  "Return the text of the Flymake diagnostic DIAG."
  (funcall (symbol-function 'flymake-diagnostic-text) diag))

(defun lean4-in-comment-p ()
  "Return t if a current point is inside of comment block.  Return nil otherwise."
  (nth 4 (syntax-ppss)))

(defun lean4-lsp-ranges-to-regions (ranges)
  "Return the buffer regions (BEG . END) of the LSP RANGES, in order.
Converting each position separately walks from the start of the
buffer every time; here all line starts are found in one pass.
Characters are counted as code points, which is exact for the ASCII
and common Unicode text of Lean sources (LSP counts UTF-16 units)."
  (let* ((lines (sort (delete-dups
                       (mapcan (lambda (r)
                                 (list (plist-get (plist-get r :start) :line)
                                       (plist-get (plist-get r :end) :line)))
                               (append ranges nil)))
                      #'<))
         (bols (make-hash-table :size (length lines)))
         (current 0))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (dolist (line lines)
          ;; `forward-line' returns how many lines it could NOT move.
          (setq current (- line (forward-line (- line current))))
          (puthash line (cons (point) (line-end-position)) bols))))
    (mapcar (lambda (r)
              (cl-flet ((pos (p)
                          (let ((bol (gethash (plist-get p :line) bols)))
                            (min (+ (car bol) (plist-get p :character)) (cdr bol)))))
                (cons (pos (plist-get r :start)) (pos (plist-get r :end)))))
            (append ranges nil))))

(defvar lean4--uri-buffer-cache (make-hash-table :test #'equal :weakness 'value)
  "Cache from document URI to (BUFFER . FILE-NAME).
The server sends a notification for every progress update, so looking
buffers up by comparing file names (which touches the file system) on
each one is a measurable cost; see `lean4-uri-buffers'.")

(defun lean4--uri-buffers-uncached (server uri)
  "Return the buffers managed by SERVER that visit URI, the slow way."
  (let ((path (eglot-uri-to-path uri))
        result)
    (dolist (buf (eglot--managed-buffers server))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (and buffer-file-name
                     (or (string= (expand-file-name buffer-file-name)
                                  (expand-file-name path))
                         (ignore-errors (file-equal-p buffer-file-name path))))
            (push buf result)))))
    (nreverse result)))

(defun lean4-uri-buffers (server uri)
  "Return the live buffers managed by SERVER that visit URI.
The result is cached per URI and revalidated cheaply: the buffer must
still be live, managed by SERVER and visiting the same file."
  (let ((cached (gethash uri lean4--uri-buffer-cache)))
    (if (and cached
             (buffer-live-p (car cached))
             (eq (buffer-local-value 'buffer-file-name (car cached)) (cdr cached))
             (memq (car cached) (eglot--managed-buffers server)))
        (list (car cached))
      (let ((bufs (lean4--uri-buffers-uncached server uri)))
        (if (= (length bufs) 1)
            (puthash uri (cons (car bufs) (buffer-local-value 'buffer-file-name (car bufs)))
                     lean4--uri-buffer-cache)
          (remhash uri lean4--uri-buffer-cache))
        bufs))))

(defmacro lean4-with-uri-buffers (server uri &rest body)
  "Run BODY in each buffer managed by SERVER that visits URI."
  (declare (indent 2)
           (debug (form form &rest form)))
  `(dolist (buf (lean4-uri-buffers ,server ,uri))
     (with-current-buffer buf
       ,@body)))

(provide 'lean4-util)
;;; lean4-util.el ends here
