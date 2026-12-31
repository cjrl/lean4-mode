;;; lean4-hierarchy.el --- Trees of imports -*- lexical-binding: t -*-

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

;; `lean4-show-imports' shows what the current file imports, as a tree
;; whose branches open one level at a time; `t' turns it around, to what
;; imports the file.  The server answers from the references it finds when
;; it starts (.ilean files) and from open files, so it knows only modules
;; that were built by then.
;;
;; Each line is a module.  Its text properties hold the module as the
;; server sent it (`lean4-module'), its depth in the tree (`lean4-depth')
;; and whether it is open (`lean4-open': t, nil, or `none' if there is
;; nothing below it).

;;; Code:

(require 'cl-lib)
(require 'eglot)
(require 'jsonrpc)

(declare-function lean4-adopt-file "lean4-mode")
(declare-function evil-define-key* "evil-core")
(declare-function evil-set-initial-state "evil-core")

(defconst lean4-hierarchy-buffer-name "*Lean Imports*")

(defvar-local lean4-hierarchy--server nil "The Lean server to ask.")
(defvar-local lean4-hierarchy--root nil "The module at the root of the tree.")
(defvar-local lean4-hierarchy--imported-by nil
  "Non-nil if the tree shows what imports a module, not what it imports.")

(defface lean4-hierarchy-root '((t :inherit bold))
  "Face for the module at the root of a tree of imports."
  :group 'lean4)

(defvar lean4-hierarchy-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "TAB") #'lean4-hierarchy-toggle)
    (define-key map (kbd "<mouse-1>") #'lean4-hierarchy-click)
    (define-key map (kbd "RET") #'lean4-hierarchy-visit)
    (define-key map (kbd "o") #'lean4-hierarchy-visit-other-window)
    (define-key map (kbd "t") #'lean4-hierarchy-turn-around)
    (define-key map (kbd "r") #'lean4-hierarchy-make-root)
    (define-key map (kbd "n") #'next-line)
    (define-key map (kbd "p") #'previous-line)
    map)
  "Keymap of the tree of imports.")

(define-derived-mode lean4-hierarchy-mode special-mode "Lean-Imports"
  "Tree of the modules a Lean file imports, or of those that import it.
\\{lean4-hierarchy-mode-map}"
  :group 'lean4
  (setq truncate-lines t)
  (setq-local revert-buffer-function (lambda (&rest _) (lean4-hierarchy--draw))))

(defun lean4-hierarchy--children (module)
  "Return the modules below MODULE in the tree, as (MODULE . NOTE).
NOTE describes the import, or is nil."
  (mapcar
   (lambda (import)
     (let ((kind (plist-get import :kind)))
       (cons (plist-get import :module)
             (let ((notes (delq nil (list (when (eq (plist-get kind :isAll) t) "all")
                                          (when (member (plist-get kind :metaKind) '("meta" "full"))
                                            "meta")))))
               (when notes (string-join notes " "))))))
   (jsonrpc-request lean4-hierarchy--server
                    (if lean4-hierarchy--imported-by
                        :$/lean/moduleHierarchy/importedBy
                      :$/lean/moduleHierarchy/imports)
                    (list :module module)
                    :timeout 30)))

(defun lean4-hierarchy--insert (module depth &optional note)
  "Insert a line for MODULE at DEPTH in the tree, with NOTE after it."
  (insert (propertize
           (concat (make-string (* 2 depth) ?\s) "▸ "
                   (propertize (plist-get module :name)
                               'face (if (zerop depth) 'lean4-hierarchy-root 'default)
                               'mouse-face 'highlight)
                   (when note (propertize (concat "  " note) 'face 'shadow))
                   "\n")
           'lean4-module module 'lean4-depth depth 'lean4-open nil)))

(defun lean4-hierarchy--get (property)
  "Return the text property PROPERTY of the current line."
  (get-text-property (line-beginning-position) property))

(defun lean4-hierarchy--set-open (open)
  "Record that the module on this line is OPEN, and show it."
  (let* ((inhibit-read-only t)
         (bol (line-beginning-position))
         (marker (+ bol (* 2 (lean4-hierarchy--get 'lean4-depth)))))
    (save-excursion
      (goto-char marker)
      (let ((properties (text-properties-at marker)))
        ;; Insert before deleting, so that point stays on the line.
        (insert (apply #'propertize (pcase open ('t "▾") ('none "·") (_ "▸")) properties))
        (delete-char 1)))
    (put-text-property bol (line-beginning-position 2) 'lean4-open open)))

(defun lean4-hierarchy--open ()
  "Show the modules below the one on this line; return how many."
  (let* ((inhibit-read-only t)
         (depth (lean4-hierarchy--get 'lean4-depth))
         (children (lean4-hierarchy--children (lean4-hierarchy--get 'lean4-module))))
    (lean4-hierarchy--set-open (if children t 'none))
    (save-excursion
      (forward-line 1)
      (pcase-dolist (`(,module . ,note) children)
        (lean4-hierarchy--insert module (1+ depth) note)))
    (length children)))

(defun lean4-hierarchy--close ()
  "Hide the modules below the one on this line."
  (let ((inhibit-read-only t)
        (depth (lean4-hierarchy--get 'lean4-depth)))
    (lean4-hierarchy--set-open nil)
    (save-excursion
      (forward-line 1)
      (let ((beg (point)))
        (while (and (not (eobp)) (> (lean4-hierarchy--get 'lean4-depth) depth))
          (forward-line 1))
        (delete-region beg (point))))))

(defun lean4-hierarchy--draw ()
  "Draw the tree from its root, with the first level open."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (lean4-hierarchy--insert lean4-hierarchy--root 0)
    (goto-char (point-min))
    (let ((count (lean4-hierarchy--open)))
      (setq header-line-format
            (concat " " (if lean4-hierarchy--imported-by "Imported by" "Imports")
                    (format " (%d)" count)
                    (propertize (substitute-command-keys
                                 "\\<lean4-hierarchy-mode-map>   \\[lean4-hierarchy-toggle] open  \\[lean4-hierarchy-visit] visit  \\[lean4-hierarchy-turn-around] turn around  \\[lean4-hierarchy-make-root] make root  \\[quit-window] quit")
                                'face 'shadow))))))

(defun lean4-hierarchy--module ()
  "Return the module on this line, or signal an error."
  (or (lean4-hierarchy--get 'lean4-module) (user-error "No module on this line")))

(defun lean4-hierarchy-toggle ()
  "Open or close the module on this line."
  (interactive nil lean4-hierarchy-mode)
  (lean4-hierarchy--module)
  (pcase (lean4-hierarchy--get 'lean4-open)
    ('t (lean4-hierarchy--close))
    ('none (message "Nothing below this module"))
    (_ (when (zerop (lean4-hierarchy--open))
         (message (if lean4-hierarchy--imported-by
                      "Nothing imports this module, or it wasn't built when Lean started"
                    "This module imports nothing, or it wasn't built when Lean started"))))))

(defun lean4-hierarchy-click (event)
  "Open or close the module clicked on with EVENT."
  (interactive "e" lean4-hierarchy-mode)
  (mouse-set-point event)
  (when (lean4-hierarchy--get 'lean4-module)
    (lean4-hierarchy-toggle)))

(defun lean4-hierarchy-visit (&optional other-window)
  "Visit the file of the module on this line, in OTHER-WINDOW if non-nil."
  (interactive nil lean4-hierarchy-mode)
  (let ((file (eglot-uri-to-path (plist-get (lean4-hierarchy--module) :uri))))
    (lean4-adopt-file file lean4-hierarchy--server)
    (if other-window (find-file-other-window file) (find-file file))))

(defun lean4-hierarchy-visit-other-window ()
  "Visit the file of the module on this line in another window."
  (interactive nil lean4-hierarchy-mode)
  (lean4-hierarchy-visit t))

(defun lean4-hierarchy-turn-around ()
  "Switch between what the root imports and what imports it."
  (interactive nil lean4-hierarchy-mode)
  (setq lean4-hierarchy--imported-by (not lean4-hierarchy--imported-by))
  (lean4-hierarchy--draw))

(defun lean4-hierarchy-make-root ()
  "Start the tree at the module on this line."
  (interactive nil lean4-hierarchy-mode)
  (setq lean4-hierarchy--root (lean4-hierarchy--module))
  (lean4-hierarchy--draw))

;;;###autoload
(defun lean4-show-imports (&optional imported-by)
  "Show the modules this file imports, as a tree.
With a prefix argument, or if IMPORTED-BY is non-nil, show those that
import it; \\<lean4-hierarchy-mode-map>\\[lean4-hierarchy-turn-around] in \
the tree switches between the two."
  (interactive "P")
  (let ((server (or (eglot-current-server) (user-error "No Lean server"))))
    ;; Its value is an empty object, which reads as nil.
    (unless (plist-member (plist-get (eglot--capabilities server) :experimental)
                          :moduleHierarchyProvider)
      (user-error "This project's version of Lean can't list imports (4.22 is the first that can)"))
    (let ((module (or (jsonrpc-request server :$/lean/prepareModuleHierarchy
                                       (list :textDocument (eglot--TextDocumentIdentifier)))
                      (user-error "Lean doesn't know which module this file is")))
          (buffer (get-buffer-create lean4-hierarchy-buffer-name)))
      (with-current-buffer buffer
        (lean4-hierarchy-mode)
        (setq lean4-hierarchy--server server
              lean4-hierarchy--root module
              lean4-hierarchy--imported-by (and imported-by t))
        (lean4-hierarchy--draw))
      (pop-to-buffer buffer))))

(with-eval-after-load 'evil
  (evil-set-initial-state 'lean4-hierarchy-mode 'motion)
  (evil-define-key* '(normal motion) lean4-hierarchy-mode-map
    (kbd "TAB") #'lean4-hierarchy-toggle
    (kbd "za") #'lean4-hierarchy-toggle
    (kbd "RET") #'lean4-hierarchy-visit
    (kbd "gd") #'lean4-hierarchy-visit
    (kbd "o") #'lean4-hierarchy-visit-other-window
    (kbd "t") #'lean4-hierarchy-turn-around
    (kbd "r") #'lean4-hierarchy-make-root
    (kbd "gr") #'revert-buffer
    (kbd "q") #'quit-window))

(provide 'lean4-hierarchy)
;;; lean4-hierarchy.el ends here
