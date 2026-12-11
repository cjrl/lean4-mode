;;; test-init.el --- Load path setup for lean4-mode tests -*- lexical-binding: t -*-

;;; Commentary:

;; Loaded first by every Makefile target.  Dependencies are installed
;; with package.el into .deps/ (see install-deps.el), so the tests never
;; touch the user's own Emacs configuration.

;;; Code:

(require 'package)

(setq load-prefer-newer t)

(defconst lean4-test-root
  (file-name-directory
   (directory-file-name
    (file-name-directory (or load-file-name buffer-file-name))))
  "Root directory of the lean4-mode checkout.")

(setq package-user-dir (let ((dir (getenv "LEAN4_TEST_DEPS_DIR")))
                         ;; Point this at another package dir to test against
                         ;; other dependency versions (e.g. the newest Eglot).
                         (if (and dir (not (string-empty-p dir)))
                             dir
                           (expand-file-name ".deps/elpa" lean4-test-root)))
      package-archives '(("gnu" . "https://elpa.gnu.org/packages/")
                         ("nongnu" . "https://elpa.nongnu.org/nongnu/")
                         ("melpa" . "https://melpa.org/packages/")))
(package-initialize)

(add-to-list 'load-path lean4-test-root)
(add-to-list 'load-path (expand-file-name "test" lean4-test-root))

(provide 'test-init)
;;; test-init.el ends here
