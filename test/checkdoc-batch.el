;;; checkdoc-batch.el --- Run checkdoc on files, fail on warnings -*- lexical-binding: t -*-

;;; Commentary:

;; Usage: emacs --batch -l test/checkdoc-batch.el FILE...

;;; Code:

(require 'checkdoc)

(let ((failed nil))
  (dolist (file command-line-args-left)
    (with-current-buffer (find-file-noselect file)
      (let ((checkdoc-diagnostic-buffer "*checkdoc*"))
        (when (get-buffer checkdoc-diagnostic-buffer)
          (kill-buffer checkdoc-diagnostic-buffer))
        (checkdoc-current-buffer t)
        (when-let* ((buf (get-buffer checkdoc-diagnostic-buffer)))
          (with-current-buffer buf
            (goto-char (point-min))
            (while (re-search-forward "^\\(.+\\.el:[0-9]+: .*\\)$" nil t)
              (setq failed t)
              (message "%s" (match-string 1))))))))
  (setq command-line-args-left nil)
  (kill-emacs (if failed 1 0)))

;;; checkdoc-batch.el ends here
