;;; install-deps.el --- Install test dependencies into .deps/ -*- lexical-binding: t -*-

;;; Commentary:

;; Usage: emacs -Q --batch -l test/test-init.el -l test/install-deps.el
;;
;; With LEAN4_TEST_LATEST_EGLOT set, Eglot (and the newer jsonrpc,
;; Flymake, etc. it asks for) is upgraded to the newest release on GNU
;; ELPA every run, so `make test-eglot-latest' catches breakage from
;; Eglot internals before users do.

;;; Code:

(defconst lean4-test-dependencies '(magit-section package-lint)
  "Packages needed to build, test, and lint lean4-mode.")

(defconst lean4-test-min-eglot "1.17"
  "Oldest Eglot the tests run against; older built-ins get upgraded.")

(defun lean4-test-latest-eglot-p ()
  "Non-nil when the tests should run against the newest Eglot."
  (let ((v (getenv "LEAN4_TEST_LATEST_EGLOT")))
    (and v (not (member v '("" "0"))))))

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

(when (lean4-test-latest-eglot-p)
  (package-refresh-contents)
  (let* ((newest (car (sort (copy-sequence
                             (cdr (assq 'eglot package-archive-contents)))
                            (lambda (a b)
                              (version-list-< (package-desc-version b)
                                              (package-desc-version a))))))
         (version (package-version-join (package-desc-version newest))))
    (if (package-installed-p 'eglot (package-desc-version newest))
        (message "Eglot %s (newest) already installed" version)
      (let ((package-install-upgrade-built-in t))
        (package-install newest))
      (message "Installed Eglot %s" version))))

;;; install-deps.el ends here
