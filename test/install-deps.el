;;; install-deps.el --- Install test dependencies into .deps/ -*- lexical-binding: t -*-

;;; Commentary:

;; Usage: emacs -Q --batch -l test/test-init.el -l test/install-deps.el

;;; Code:

(defconst lean4-test-dependencies '(magit-section package-lint)
  "Packages needed to build, test, and lint lean4-mode.")

(defconst lean4-test-min-eglot "1.17"
  "Oldest Eglot the tests run against; older built-ins get upgraded.")

(let ((missing (append (seq-remove #'package-installed-p lean4-test-dependencies)
                       ;; magit-section complains loudly about an old transient.
                       (unless (package-installed-p 'transient '(0 13))
                         '(transient))))
      (old-eglot (not (package-installed-p 'eglot (version-to-list lean4-test-min-eglot)))))
  (when (or missing old-eglot)
    (package-refresh-contents)
    (let ((package-install-upgrade-built-in t))
      (dolist (pkg missing)
        (package-install pkg))
      (when old-eglot
        (package-install 'eglot)))))

;;; install-deps.el ends here
