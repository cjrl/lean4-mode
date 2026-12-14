;;; lean4-semantic.el --- Semantic highlighting from the Lean server -*- lexical-binding: t -*-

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

;; The Lean server classifies tokens once it has elaborated them:
;; local names (hypotheses, bound variables) as `variable', keywords
;; and tactic names as `keyword', fields and dot notation as
;; `property', recursive calls as `function', and `sorry', `admit',
;; `stop' and `#exit' as `leanSorryLike'.  This shows those classes
;; with faces, on top of the regexp-based font-lock, which stays as the
;; instant first layer.
;;
;; To stay cheap, only the part of the buffer shown in windows (plus a
;; margin) is requested, with `textDocument/semanticTokens/range',
;; asynchronously, after Emacs has been idle briefly.  The server
;; answers once it has elaborated that region.  At most one request per
;; buffer is in flight; a reply for an outdated buffer version is
;; dropped and the request is made again.  VS Code instead re-fetches
;; the whole file's tokens repeatedly while a file elaborates.

;;; Code:

(require 'cl-lib)
(require 'eglot)

(defgroup lean4-semantic nil
  "Semantic highlighting for Lean 4."
  :group 'lean4)

(defcustom lean4-semantic-highlighting t
  "Whether to highlight tokens as classified by the Lean server."
  :type 'boolean)

(defcustom lean4-semantic-delay 0.2
  "Seconds of idle time before fetching semantic tokens."
  :type 'number)

(defcustom lean4-semantic-margin 40
  "Lines above and below the visible text to fetch tokens for.
Scrolling within the margin then shows highlighted text at once."
  :type 'integer)

(defface lean4-semantic-variable-face
  '((t :inherit font-lock-variable-use-face))
  "Face for local names: hypotheses, bound and pattern variables.")

(defface lean4-semantic-keyword-face
  '((t :inherit font-lock-keyword-face))
  "Face for keywords and tactic names, including user-defined syntax.")

(defface lean4-semantic-property-face
  '((t :inherit font-lock-property-use-face))
  "Face for fields and dot notation, such as `le' in `h.le'.")

(defface lean4-semantic-function-face
  '((t :inherit font-lock-function-call-face))
  "Face for recursive calls to the definition being defined.")

(defface lean4-semantic-sorry-face
  '((t :inherit font-lock-warning-face :weight bold))
  "Face for `sorry', `admit', `stop' and `#exit'.
The last two silently skip the rest of a proof or file.")

(defcustom lean4-semantic-faces
  '(("variable" . lean4-semantic-variable-face)
    ("keyword" . lean4-semantic-keyword-face)
    ("property" . lean4-semantic-property-face)
    ("function" . lean4-semantic-function-face)
    ("leanSorryLike" . lean4-semantic-sorry-face))
  "Faces for semantic token types, by name.
Token types not listed here are not highlighted."
  :type '(alist :key-type string :value-type face))

(defvar-local lean4-semantic--timer nil
  "Idle timer for the next fetch in this buffer, or nil.")

(defvar-local lean4-semantic--in-flight nil
  "Non-nil while a request for this buffer is outstanding.")

(defvar-local lean4-semantic--again nil
  "Non-nil if a fetch was wanted while a request was in flight.")

;;;; Decoding

(defun lean4-semantic--legend (server)
  "Return the vector of token type names of SERVER."
  (plist-get (plist-get (plist-get (eglot--capabilities server)
                                   :semanticTokensProvider)
                        :legend)
             :tokenTypes))

(defun lean4-semantic--faces-by-index (legend)
  "Return a vector mapping the token types in LEGEND to faces."
  (cl-map 'vector (lambda (name) (cdr (assoc name lean4-semantic-faces))) legend))

(defun lean4-semantic--simple-chars ()
  "Return the characters whose LSP column width is one character, or nil.
On a line made only of these, an LSP column is a character offset, so
no conversion is needed.  That depends on the position encoding
Eglot negotiated (see `eglot-move-to-linepos-function'); nil means
every character is simple."
  (pcase eglot-move-to-linepos-function
    ('eglot-move-to-utf-32-linepos nil)
    ('eglot-move-to-utf-16-linepos "\u0000-\uFFFF")
    (_ "\u0000-\u007F")))

(defun lean4-semantic-decode (data faces)
  "Return (BEG END FACE) triples for the semantic token DATA.
DATA is the LSP relative encoding: five integers per token (line
delta, start delta, length, type, modifiers), lines and columns
counted from the start of the buffer, columns in the units of
`eglot-move-to-linepos-function'.  FACES maps type indices to faces;
tokens of a type without a face are skipped."
  (let* ((simple (lean4-semantic--simple-chars))
         (col 0) (i 0) (n (length data)) (nfaces (length faces))
         (lbp nil) (plain nil) result)
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (while (< i n)
          (let ((dline (aref data i))
                (dcol (aref data (+ i 1)))
                (len (aref data (+ i 2)))
                (type (aref data (+ i 3))))
            (if (or (> dline 0) (null lbp))
                (progn (forward-line dline)
                       (setq col dcol lbp (point)
                             ;; Most lines need no column conversion:
                             ;; check once per line, in C.
                             plain (or (null simple)
                                       (let ((eol (line-end-position)))
                                         (= (progn (skip-chars-forward simple eol) (point))
                                            eol))))
                       (goto-char lbp))
              (setq col (+ col dcol)))
            (when-let* ((face (and (< type nfaces) (aref faces type))))
              (let (beg end)
                (if plain
                    (setq beg (min (+ lbp col) (line-end-position))
                          end (min (+ lbp col len) (line-end-position)))
                  (funcall eglot-move-to-linepos-function col)
                  (setq beg (point))
                  (goto-char lbp)
                  (funcall eglot-move-to-linepos-function (+ col len))
                  (setq end (point))
                  (goto-char lbp))
                (when (< beg end)
                  (push (list beg end face) result)))))
          (setq i (+ i 5)))))
    (nreverse result)))

;;;; Applying

(defun lean4-semantic--clear (beg end)
  "Delete the semantic overlays between BEG and END."
  (dolist (ov (overlays-in beg end))
    (when (overlay-get ov 'lean4-semantic)
      (delete-overlay ov))))

(defun lean4-semantic-apply (beg end tokens)
  "Replace the semantic highlighting between BEG and END with TOKENS.
TOKENS are (BEG END FACE) triples, as from `lean4-semantic-decode'."
  (lean4-semantic--clear beg end)
  (pcase-dolist (`(,b ,e ,face) tokens)
    (let ((ov (make-overlay b e nil t nil)))
      (overlay-put ov 'face face)
      (overlay-put ov 'lean4-semantic t)
      (overlay-put ov 'evaporate t))))

;;;; Fetching

(defun lean4-semantic--region ()
  "Return (BEG . END) of the text to fetch: the windows' text plus a margin.
The end is estimated from the window height, rather than with
`window-end', which can force a redisplay."
  (let ((beg (point-max)) (end (point-min)))
    (dolist (w (get-buffer-window-list (current-buffer) nil t))
      (setq beg (min beg (window-start w))
            end (max end (save-excursion
                           (goto-char (window-start w))
                           (forward-line (window-body-height w))
                           (point)))))
    (when (> beg end)                   ; not shown in any window
      (setq beg (point) end (point)))
    (save-excursion
      (cons (progn (goto-char beg) (forward-line (- lean4-semantic-margin)) (point))
            (progn (goto-char end) (forward-line lean4-semantic-margin)
                   (line-end-position))))))

(defun lean4-semantic--doc-version ()
  "Return the LSP version of the current buffer's text.
Read through Eglot's identifier, as the variable holding it was renamed
\(`eglot--versioned-identifier', `eglot--docver' since Eglot 1.27)."
  (plist-get (eglot--VersionedTextDocumentIdentifier) :version))

(defun lean4-semantic-fetch ()
  "Fetch and apply semantic tokens for the visible part of the buffer."
  (setq lean4-semantic--timer nil)
  (when-let* ((server (and lean4-semantic-mode (eglot-current-server))))
    (if lean4-semantic--in-flight
        (setq lean4-semantic--again t)
      (let* ((buf (current-buffer))
             (region (lean4-semantic--region))
             (version (lean4-semantic--doc-version)))
        (setq lean4-semantic--in-flight t
              lean4-semantic--again nil)
        ;; Make sure the server has our latest text before asking.
        (eglot--signal-textDocument/didChange)
        (jsonrpc-async-request
         server :textDocument/semanticTokens/range
         (list :textDocument (eglot--TextDocumentIdentifier)
               :range (list :start (eglot--pos-to-lsp-position (car region))
                            :end (eglot--pos-to-lsp-position (cdr region))))
         :success-fn
         (lambda (result)
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (setq lean4-semantic--in-flight nil)
               (if (and lean4-semantic-mode
                        (equal version (lean4-semantic--doc-version)))
                   (lean4-semantic-apply
                    (car region) (cdr region)
                    (lean4-semantic-decode
                     (plist-get result :data)
                     (lean4-semantic--faces-by-index (lean4-semantic--legend server))))
                 (setq lean4-semantic--again t))
               (when lean4-semantic--again (lean4-semantic-schedule)))))
         :error-fn
         (lambda (_err)
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (setq lean4-semantic--in-flight nil)
               (when lean4-semantic--again (lean4-semantic-schedule)))))
         :timeout-fn
         (lambda ()
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (setq lean4-semantic--in-flight nil))))
         ;; The server answers once the region is elaborated, which can
         ;; take a while in a big file.
         :timeout 600)))))

(defun lean4-semantic-schedule (&rest _)
  "Fetch semantic tokens for this buffer once Emacs is idle."
  (when (and lean4-semantic-mode (not (timerp lean4-semantic--timer)))
    (let ((buf (current-buffer)))
      (setq lean4-semantic--timer
            (run-with-idle-timer
             lean4-semantic-delay nil
             (lambda ()
               (when (buffer-live-p buf)
                 (with-current-buffer buf (lean4-semantic-fetch)))))))))

(defun lean4-semantic--after-change (&rest _)
  "Refetch after an edit."
  (lean4-semantic-schedule))

(defun lean4-semantic--scroll (window _start)
  "Refetch: WINDOW now displays another part of its buffer."
  (with-current-buffer (window-buffer window)
    (lean4-semantic-schedule)))

;;;###autoload
(define-minor-mode lean4-semantic-mode
  "Highlight Lean tokens by the classes the Lean server gives them."
  :lighter nil
  (save-restriction
    (widen)
    (lean4-semantic--clear (point-min) (point-max)))
  (when (timerp lean4-semantic--timer)
    (cancel-timer lean4-semantic--timer))
  (setq lean4-semantic--timer nil
        lean4-semantic--in-flight nil
        lean4-semantic--again nil)
  (if lean4-semantic-mode
      (progn
        (add-hook 'after-change-functions #'lean4-semantic--after-change nil t)
        (add-hook 'window-scroll-functions #'lean4-semantic--scroll nil t)
        (lean4-semantic-schedule))
    (remove-hook 'after-change-functions #'lean4-semantic--after-change t)
    (remove-hook 'window-scroll-functions #'lean4-semantic--scroll t)))

(defun lean4-semantic--maybe-enable ()
  "Turn on `lean4-semantic-mode' in Lean buffers whose server supports it.
For `eglot-managed-mode-hook'."
  (when (derived-mode-p 'lean4-mode)
    (lean4-semantic-mode
     (if (and lean4-semantic-highlighting
              (bound-and-true-p eglot--managed-mode)
              (plist-get (plist-get (eglot--capabilities (eglot-current-server))
                                    :semanticTokensProvider)
                         :range))
         1 -1))))

(add-hook 'eglot-managed-mode-hook #'lean4-semantic--maybe-enable)

(provide 'lean4-semantic)
;;; lean4-semantic.el ends here
