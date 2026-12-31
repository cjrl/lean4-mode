;;; lean4-project.el --- Create and maintain Lean projects -*- lexical-binding: t -*-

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
;;; Commentary:

;; What else there is to do with a Lean project than to build it, as in
;; the menu of the VS Code extension: create one, with Mathlib or without;
;; download one; choose its version of Lean; update a dependency; remove
;; what was built.  Everything runs in a compilation buffer, which shows
;; the commands and what they print.

;;; Code:

(require 'cl-lib)
(require 'compile)
(require 'eglot)
(require 'subr-x)

(declare-function lean4-project-root "lean4-mode")
(declare-function lean4--compilation-start "lean4-mode")
(declare-function lean4--project-lean-buffers "lean4-mode")

(defconst lean4-project--stable "leanprover/lean4:stable"
  "The toolchain new projects without Mathlib start with.")

(defconst lean4-project--mathlib-toolchain "leanprover-community/mathlib4:lean-toolchain"
  "The toolchain new projects with Mathlib start with: Mathlib's own.")

(defvar lean4-project-repositories
  '(("Mathlib" . "https://github.com/leanprover-community/mathlib4")
    ("Mathematics in Lean" . "https://github.com/leanprover-community/mathematics_in_lean"))
  "Projects that `lean4-project-clone' offers by name.")

;;;; Running commands

(defun lean4-project--command (&rest commands)
  "Return a shell command to run COMMANDS in turn, until one fails.
Each is a list of a program and its arguments, or a string that is
shell code already."
  (mapconcat (lambda (step)
               (if (stringp step) step (mapconcat #'shell-quote-argument step " ")))
             commands " && "))

(defun lean4-project--run (command directory name then)
  "Run the shell COMMAND in DIRECTORY, in a compilation buffer called NAME.
When it is done call THEN, with non-nil if it succeeded."
  (let ((default-directory (file-name-as-directory directory)))
    (with-current-buffer (lean4--compilation-start command name)
      (add-hook 'compilation-finish-functions
                (lambda (_buffer status)
                  (funcall then (string-prefix-p "finished" status)))
                nil t))))

(defun lean4-project--run-stopped (command root name what)
  "Run the shell COMMAND in the project at ROOT with its Lean server stopped.
The server holds compiled files open.  It starts again when COMMAND is
done, even if it failed.  NAME is for the compilation buffer; WHAT says
in the echo area what was done."
  (let ((servers (delete-dups
                  (delq nil (mapcar (lambda (buffer)
                                      (with-current-buffer buffer (eglot-current-server)))
                                    (lean4--project-lean-buffers root))))))
    (dolist (server servers)
      (ignore-errors (eglot-shutdown server)))
    (lean4-project--run
     command root name
     (lambda (success)
       (dolist (buffer (lean4--project-lean-buffers root))
         (with-current-buffer buffer (eglot-ensure)))
       (message (if success "%s" "%s: failed, see the compilation buffer") what)))))

;;;; New projects

(defun lean4-project--read-new-directory (prompt &optional name)
  "Read with PROMPT a directory that doesn't exist yet, or is empty.
NAME is the suggested name."
  (let ((dir (expand-file-name
              (read-directory-name prompt nil nil nil name))))
    (when (and (file-exists-p dir)
               (not (and (file-directory-p dir) (directory-empty-p dir))))
      (user-error "%s exists already" (abbreviate-file-name dir)))
    (directory-file-name dir)))

(defun lean4-project--open (directory)
  "Show the first module of the project in DIRECTORY, or list its files.
It replaces the current buffer, the commands that made the project, in
its window.  Creating a project can take minutes, so this doesn't take
the cursor from where you went meanwhile."
  (let* ((window (get-buffer-window (current-buffer) t))
         (buffer (find-file-noselect
                  (or (seq-find (lambda (file)
                                  (not (member (file-name-nondirectory file)
                                               '("lakefile.lean" "Main.lean"))))
                                (directory-files directory t "\\`[^.].*\\.lean\\'"))
                      directory))))
    (if window
        (set-window-buffer window buffer)
      (display-buffer buffer))))

(defun lean4-project--create-command (name mathlib)
  "Return the shell command to create project NAME in the current directory.
If MATHLIB is non-nil, it uses Mathlib."
  (apply #'lean4-project--command
         `(("lake" ,(concat "+" (if mathlib lean4-project--mathlib-toolchain
                                  lean4-project--stable))
            "init" ,name ,@(when mathlib '("math")))
           ;; From here on in the version that `lake init' wrote down.
           ("lake" "update")
           ,@(when mathlib '(("lake" "exe" "cache" "get")))
           ("lake" "build")
           ;; Without a name for the author Git refuses the commit, but
           ;; the project is fine.
           "{ git add --all && git commit --quiet -m 'Initial commit' || true; }")))

;;;###autoload
(defun lean4-project-create (directory mathlib)
  "Create a Lean project in the new DIRECTORY, and show it.
If MATHLIB is non-nil, make Mathlib available in it, and download it
compiled, which takes several gigabytes."
  (interactive
   (list (lean4-project--read-new-directory "Create Lean project in new directory: ")
         (y-or-n-p "Use Mathlib? ")))
  (make-directory directory t)
  (let ((name (file-name-nondirectory directory)))
    (lean4-project--run
     (lean4-project--create-command name mathlib)
     directory (format "*lake init: %s*" name)
     (lambda (success)
       (if (not success)
           (message "Creating %s failed, see the compilation buffer" name)
         (lean4-project--open directory)
         (message "Created %s" name))))))

(defun lean4-project--manifest (root)
  "Return the packages in the lake-manifest.json at ROOT, as plists."
  (let ((file (expand-file-name "lake-manifest.json" root)))
    (when (file-readable-p file)
      (append (plist-get (with-temp-buffer
                           (insert-file-contents file)
                           (json-parse-buffer :object-type 'plist :null-object nil
                                              :false-object nil))
                         :packages)
              nil))))

(defun lean4-project--uses-mathlib-p (root)
  "Return non-nil if the project at ROOT is Mathlib or depends on it."
  (or (file-directory-p (expand-file-name "Mathlib" root))
      (seq-some (lambda (package) (equal (plist-get package :name) "mathlib"))
                (lean4-project--manifest root))))

;;;###autoload
(defun lean4-project-clone (url directory)
  "Download the Lean project at URL into the new DIRECTORY, and show it.
URL is a Git repository's; some are offered by name.  If the project uses
Mathlib, download it compiled too."
  (interactive
   (let* ((choice (completing-read "Git repository (URL or name): "
                                   lean4-project-repositories))
          (url (or (cdr (assoc choice lean4-project-repositories)) choice)))
     (when (string-empty-p url) (user-error "No repository given"))
     (list url (lean4-project--read-new-directory
                "Into new directory: "
                (file-name-base (directory-file-name url))))))
  (let ((name (file-name-nondirectory directory))
        (parent (file-name-directory directory)))
    (make-directory parent t)
    (cl-flet ((finish (success)
                (lean4-project--open directory)
                (message (if success "Downloaded %s"
                           "Downloaded %s, but not Mathlib compiled: see the compilation buffer")
                         name)))
      (lean4-project--run
       (lean4-project--command (list "git" "clone" "--" url directory))
       parent (format "*git clone: %s*" name)
       (lambda (success)
         (cond ((not success) (message "Downloading %s failed, see the compilation buffer" name))
               ((lean4-project--uses-mathlib-p directory)
                (lean4-project--run (lean4-project--command '("lake" "exe" "cache" "get"))
                                    directory (format "*lake cache get: %s*" name) #'finish))
               (t (finish t))))))))

;;;; Existing projects

(defun lean4-project--toolchain-file (root)
  "Return the lean-toolchain file of the project at ROOT."
  (expand-file-name "lean-toolchain" root))

(defun lean4-project--toolchain (root)
  "Return the version of Lean for the project at ROOT, or nil."
  (let ((file (lean4-project--toolchain-file root)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (string-trim (buffer-string))))))

(defun lean4-project--installed-toolchains ()
  "Return the versions of Lean that elan has installed."
  (when (executable-find "elan")
    (seq-keep (lambda (line)
                ;; "NAME (default)", or an older elan's messages.
                (when (string-match "\\`\\([^ \t]+\\)\\(?: (.*)\\)?\\'" line)
                  (match-string 1 line)))
              (ignore-errors (process-lines-ignore-status "elan" "toolchain" "list")))))

;;;###autoload
(defun lean4-project-select-version (toolchain)
  "Make the current project use the version of Lean called TOOLCHAIN.
This writes it to the project's lean-toolchain file and restarts Lean,
which downloads that version if it isn't installed."
  (interactive
   (let* ((root (lean4-project-root))
          (current (lean4-project--toolchain root)))
     (list (completing-read
            (format-prompt "Lean version" current)
            (delete-dups (append (lean4-project--installed-toolchains)
                                 (list lean4-project--stable "leanprover/lean4:nightly")))
            nil nil nil nil current))))
  (let* ((root (lean4-project-root))
         (current (lean4-project--toolchain root))
         ;; A bare version, such as 4.38.0 or v4.38.0.
         (toolchain (if (string-match "\\`v?\\([0-9]+\\.[0-9].*\\)\\'" toolchain)
                        (concat "leanprover/lean4:v" (match-string 1 toolchain))
                      toolchain))
         (dependencies (mapcar (lambda (package) (plist-get package :name))
                               (lean4-project--manifest root))))
    (cond
     ((equal toolchain current) (message "This project uses %s already" toolchain))
     ((and dependencies
           (not (y-or-n-p (format "%s may not build with another version of Lean.  Change it anyway? "
                                  (if (cdr dependencies)
                                      (format "The %d dependencies" (length dependencies))
                                    (car dependencies))))))
      (message "Still using %s" current))
     (t
      (with-temp-file (lean4-project--toolchain-file root)
        (insert toolchain "\n"))
      (lean4-project--run-stopped
       ;; Download it here, where one can see it, not when Lean starts.
       (lean4-project--command '("lake" "--version"))
       root "*Lean version*" (format "This project now uses %s" toolchain))))))

;;;###autoload
(defun lean4-project-update-dependency (name)
  "Update the current project's dependency NAME to its newest version.
Lake may change the project's version of Lean to go with it."
  (interactive
   (let ((names (seq-keep (lambda (package)
                            (and (not (plist-get package :inherited))
                                 (equal (plist-get package :type) "git")
                                 (plist-get package :name)))
                          (lean4-project--manifest (lean4-project-root)))))
     (unless names (user-error "This project depends on no other"))
     (list (completing-read "Update dependency: " names nil t nil nil
                            (unless (cdr names) (car names))))))
  (when (y-or-n-p (format "Code that uses %s may need changes.  Update it to its newest version? " name))
    (lean4-project--run-stopped (lean4-project--command (list "lake" "update" name))
                                (lean4-project-root) (format "*lake update: %s*" name)
                                (format "Updated %s" name))))

;;;###autoload
(defun lean4-project-clean ()
  "Remove everything built in the current project, but not its dependencies.
`lean4-lake-build' builds it again."
  (interactive)
  (let ((root (lean4-project-root)))
    (when (y-or-n-p (format "Remove what was built in %s? " (abbreviate-file-name root)))
      (lean4-project--run-stopped (lean4-project--command '("lake" "clean"))
                                  root "*lake clean*" "Removed what was built"))))

;;;###autoload
(defun lean4-project-cache-get-file ()
  "Download the parts of Mathlib that the current file imports, compiled.
This is faster than `lean4-lake-cache-get', which downloads all of it."
  (interactive)
  (unless buffer-file-name (user-error "This buffer has no file"))
  (let ((root (lean4-project-root)))
    (lean4-project--run-stopped
     (lean4-project--command
      (list "lake" "exe" "cache" "get" (file-relative-name buffer-file-name root)))
     root "*lake cache get*" "Mathlib cache ready for this file")))

(provide 'lean4-project)
;;; lean4-project.el ends here
