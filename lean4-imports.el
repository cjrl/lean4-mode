;;; lean4-imports.el --- Fast completion of import lines -*- lexical-binding: t -*-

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

;; The Lean server completes `import' lines by listing every importable
;; module: in a Mathlib project that is over 8000 names, which takes
;; seconds for the first request and ~100 ms for each one after it (the
;; whole list is resent on every keystroke).
;;
;; Instead, we collect the module names from the file system once per
;; project (the project's sources, its Lake packages and the toolchain's
;; library), warm the cache in the background when a Lean file is
;; opened, and complete one name segment at a time, like file names:
;; after "import Mathlib." you are offered Mathlib.Algebra,
;; Mathlib.Order, ...  This keeps the candidate lists short, which also
;; keeps completion UIs (sorting, popups) fast.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'lean4-settings)

(declare-function lean4--find-root "lean4-mode")

(defcustom lean4-import-completion t
  "When non-nil, complete module names on `import' lines locally.
See lean4-imports.el."
  :type 'boolean
  :group 'lean4)

(defcustom lean4-import-cache-ttl 600
  "Seconds after which a project's module list is collected again.
`lean4-imports-refresh' forgets it right away."
  :type 'number
  :group 'lean4)

(defvar lean4-imports--cache (make-hash-table :test #'equal)
  "Map from project root to (TIME . SORTED-VECTOR-OF-MODULES).")

(defvar lean4-imports--toolchain-cache (make-hash-table :test #'equal)
  "Map from toolchain library directory to its sorted module names.")

(defconst lean4-imports--line-regexp
  (concat "^[ \t]*\\(?:\\(?:public\\|private\\|meta\\)[ \t]+\\)*"
          "import[ \t]+\\(?:all[ \t]+\\)?")
  "Matches the start of an import command, up to the first module name.")

;;;; Collecting module names

(defun lean4-imports--files (dir suffix)
  "Return the files under DIR ending in SUFFIX, relative to DIR.
Hidden directories (such as .lake and .git) are skipped."
  (when (file-directory-p dir)
    (if (executable-find "find")
        (let ((default-directory (file-name-as-directory dir)))
          (mapcar (lambda (f) (string-remove-prefix "./" f))
                  (ignore-errors
                    (process-lines "find" "." "-mindepth" "1"
                                   "(" "-name" ".*" "-prune" ")" "-o"
                                   "(" "-type" "f" "-name" (concat "*" suffix) "-print" ")"))))
      (mapcar (lambda (f) (file-relative-name f dir))
              (directory-files-recursively
               dir (concat (regexp-quote suffix) "\\'") nil
               (lambda (d) (not (string-prefix-p "." (file-name-nondirectory d)))))))))

(defun lean4-imports--to-module (file suffix)
  "Return the module name of relative FILE with SUFFIX."
  (string-replace "/" "." (string-remove-suffix suffix file)))

(defun lean4-imports--source-modules (dir)
  "Return the module names of the Lean sources under DIR."
  (delete "lakefile"
          (mapcar (lambda (f) (lean4-imports--to-module f ".lean"))
                  (lean4-imports--files dir ".lean"))))

(defun lean4-imports--toolchain-lib (root)
  "Return the toolchain's library directory for project ROOT, or nil."
  (let ((default-directory (file-name-as-directory root)))
    (when-let* ((prefix (car (ignore-errors (process-lines "lean" "--print-prefix"))))
                (lib (expand-file-name "lib/lean" prefix)))
      (and (file-directory-p lib) lib))))

(defun lean4-imports--toolchain-modules (root)
  "Return the modules of the toolchain used by project ROOT (cached)."
  (when-let* ((lib (lean4-imports--toolchain-lib root)))
    (or (gethash lib lean4-imports--toolchain-cache)
        (puthash lib
                 (mapcar (lambda (f) (lean4-imports--to-module f ".olean"))
                         (lean4-imports--files lib ".olean"))
                 lean4-imports--toolchain-cache))))

(defun lean4-imports--collect (root)
  "Return a sorted vector of all modules importable in project ROOT."
  (let ((modules (lean4-imports--source-modules root))
        (packages (expand-file-name ".lake/packages" root)))
    (when (file-directory-p packages)
      (dolist (pkg (directory-files packages t "\\`[^.]"))
        (when (file-directory-p pkg)
          (setq modules (nconc (lean4-imports--source-modules pkg) modules)))))
    (setq modules (nconc (copy-sequence (lean4-imports--toolchain-modules root)) modules))
    (vconcat (sort (delete-dups modules) #'string<))))

(defun lean4-imports-modules (root)
  "Return the sorted vector of modules importable in project ROOT.
The list is cached for `lean4-import-cache-ttl' seconds."
  (let ((entry (gethash root lean4-imports--cache)))
    (if (and entry (< (- (float-time) (car entry)) lean4-import-cache-ttl))
        (cdr entry)
      (cdr (puthash root (cons (float-time) (lean4-imports--collect root))
                    lean4-imports--cache)))))

(defun lean4-imports-refresh ()
  "Forget the cached module names, so they are collected again."
  (interactive)
  (clrhash lean4-imports--cache)
  (clrhash lean4-imports--toolchain-cache))

(defun lean4-imports-warm (buffer)
  "Collect the module names for BUFFER's project in advance, when idle."
  (run-with-idle-timer
   1 nil
   (lambda ()
     (when (buffer-live-p buffer)
       (with-current-buffer buffer
         (when-let* (((and lean4-import-completion buffer-file-name))
                     (root (lean4--find-root buffer-file-name))
                     ((stringp root)))
           (lean4-imports-modules (expand-file-name root))))))))

;;;; Completion

(defun lean4-imports--lower-bound (modules prefix)
  "Return the index of the first element of MODULES not less than PREFIX."
  (let ((lo 0) (hi (length modules)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (string< (aref modules mid) prefix)
            (setq lo (1+ mid))
          (setq hi mid))))
    lo))

(defun lean4-imports-children (modules prefix)
  "Return the completions of PREFIX one name segment deep.
MODULES is a sorted vector.  A completion that is itself the start of
longer module names has the text property `lean4-import-more'."
  (let ((seen (make-hash-table :test #'equal))
        (plen (length prefix))
        (i (lean4-imports--lower-bound modules prefix))
        (n (length modules))
        result)
    (while (and (< i n) (string-prefix-p prefix (aref modules i)))
      (let* ((module (aref modules i))
             (dot (string-search "." module plen))
             (candidate (if dot (substring module 0 dot) module))
             (old (gethash candidate seen)))
        (cond ((not old)
               (when dot (setq candidate (propertize candidate 'lean4-import-more t)))
               (puthash candidate candidate seen)
               (push candidate result))
              ((and dot (not (get-text-property 0 'lean4-import-more old)))
               (put-text-property 0 (length old) 'lean4-import-more t old)))
        ;; All of CANDIDATE's descendants ("CANDIDATE.…") sort before
        ;; "CANDIDATE/" ("/" follows "."), so jump past them at once.
        (setq i (if dot
                    (max (1+ i) (lean4-imports--lower-bound
                                 modules (concat (substring module 0 dot) "/")))
                  (1+ i)))))
    (nreverse result)))

(defun lean4-imports--in-import-p ()
  "Return non-nil if point is in the module list of an import command."
  (save-excursion
    (let ((pos (point)))
      (beginning-of-line)
      (and (looking-at lean4-imports--line-regexp)
           (>= pos (match-end 0))))))

(defun lean4-imports-completion-at-point ()
  "Complete a module name on an `import' line from the local module list."
  (when (and lean4-import-completion (lean4-imports--in-import-p))
    (when-let* ((root (and buffer-file-name (lean4--find-root buffer-file-name)))
                ((stringp root)))
      (let* ((chars "[:alnum:]_.'!?«»")
             (beg (save-excursion (skip-chars-backward chars) (point)))
             (end (save-excursion (skip-chars-forward chars) (point)))
             (modules (lean4-imports-modules (expand-file-name root))))
        (list beg end
              (lambda (string pred action)
                (if (eq action 'metadata)
                    '(metadata (category . lean4-module))
                  (complete-with-action action (lean4-imports-children modules string)
                                        string pred)))
              :annotation-function
              (lambda (candidate)
                (when (get-text-property 0 'lean4-import-more candidate) " …"))
              :company-kind (lambda (_) 'module)
              :exclusive t)))))

(provide 'lean4-imports)
;;; lean4-imports.el ends here
