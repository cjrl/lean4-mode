;;; lean4-docstring.el --- Look up the code in Lean docstrings -*- lexical-binding: t -*-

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

;; Lean answers a hover inside a docstring with a description of the
;; docstring's own syntax ("One source line of inline code ..."), or not
;; at all.  Here a name in backticks is looked up instead, so that
;; hovering it shows what hovering it in code would.
;;
;; Lean's server has no request for "what is this name?", only for "what
;; is at this position?", so the name has to be found, or put, in code:
;;
;; 1. In a Verso docstring, Lean itself knows code with a role, such as
;;    {name}`foo'; its answer is used.
;; 2. In the documented declaration: its parameters, or itself.
;; 3. Among the declarations of the file, through the namespaces and
;;    `open's in force at the docstring.
;; 4. In a scratch document that exists only in the server's memory, with
;;    the same imports, namespaces and `open's: `#check NAME', and NAME as
;;    a tactic.  Nothing is written to disk and nothing is built.  Loading
;;    the imports makes the first lookup slower; later ones take
;;    milliseconds.  It is closed after `lean4-docstring-idle-time'.
;; 5. Elsewhere in the file's code, for constants the scan in 3 misses,
;;    such as fields, constructors and what `to_additive' makes.
;;
;; When all fail (a variable, prose, a name that no longer exists),
;; nothing is shown.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'eglot)
(require 'jsonrpc)
(require 'lean4-fold)
(require 'lean4-sticky)
(require 'lean4-syntax)

(defcustom lean4-docstring-lookup t
  "Whether hovering a name in backticks in a docstring looks it up.
If nil, hovers in docstrings show what Lean says about the docstring."
  :group 'lean4
  :type 'boolean)

(defcustom lean4-docstring-idle-time 300
  "Seconds after which the scratch document for docstring lookups closes.
It has a Lean process of its own, which holds the file's imports."
  :group 'lean4
  :type 'number)

;;;; What is at a position

(defun lean4-docstring-bounds (pos)
  "Return (BEG . END) of the docstring or module docstring around POS, or nil."
  (save-excursion
    (let* ((ppss (syntax-ppss pos))
           (beg (and (nth 4 ppss) (nth 8 ppss))))
      (when beg
        (goto-char beg)
        (when (looking-at-p "/-[-!]")
          (cons beg (if (forward-comment 1) (point) (point-max))))))))

(defun lean4-docstring--span (pos bounds)
  "Return (BEG . END) of the code in backticks around POS, or nil.
BOUNDS are the docstring's.  Code ends at as many backticks as it began
with; inline code does not go past a blank line."
  (save-excursion
    (goto-char (car bounds))
    (let (span)
      (while (and (not span) (<= (point) pos)
                  (re-search-forward "`+" (cdr bounds) t))
        (let* ((beg (point))
               (ticks (- beg (match-beginning 0)))
               (limit (if (>= ticks 3) (cdr bounds)
                        (or (save-excursion (re-search-forward "\n[ \t]*\n" (cdr bounds) t))
                            (cdr bounds))))
               end)
          (while (and (not end) (re-search-forward "`+" limit t))
            (when (= ticks (- (point) (match-beginning 0)))
              (setq end (match-beginning 0))))
          (cond ((null end) (goto-char beg))
                ((and (<= beg pos) (< pos end)) (setq span (cons beg end))))))
      span)))

(defconst lean4-docstring--name-chars "[:alnum:]_'!?.«»₀-₉ₐ-ₜᵢ-ᵪ"
  "The characters of Lean's names, for `skip-chars-forward'.")

(defun lean4-docstring--name (pos span)
  "Return (BEG . END) of the Lean name around POS within SPAN, or nil."
  (save-excursion
    (goto-char pos)
    (skip-chars-backward lean4-docstring--name-chars (car span))
    (skip-chars-forward "." pos)
    (let ((beg (point)))
      (skip-chars-forward lean4-docstring--name-chars (cdr span))
      (skip-chars-backward "." beg)
      (when (and (<= beg pos) (< pos (point))
                 (not (memq (get-char-code-property (char-after beg) 'general-category)
                            '(Nd No)))
                 (not (memq (char-after beg) '(?' ?! ??))))
        (cons beg (point))))))

(defun lean4-docstring--role-p (span)
  "Return non-nil if the code in SPAN has a Verso role, as in {name}`foo'."
  (save-excursion
    (goto-char (car span))
    (skip-chars-backward "`")
    (eq (char-before) ?\})))

;;;; Names in the file

(defun lean4-docstring--occurrences (name beg end limit)
  "Return up to LIMIT positions of NAME in the code between BEG and END.
Occurrences in comments and strings, or as part of a longer name, do
not count."
  (save-excursion
    (goto-char beg)
    (let ((case-fold-search nil)
          (chars (concat "[" lean4-docstring--name-chars "]"))
          found)
      (while (and (< (length found) limit) (search-forward name end t))
        (let ((start (match-beginning 0)))
          (unless (or (looking-at-p (concat "[.]?" (string-replace "." "" chars)))
                      (and (> start (point-min))
                           (string-match-p chars (string (char-before start))))
                      (nth 8 (save-excursion (syntax-ppss start))))
            (push start found))))
      (nreverse found))))

(defun lean4-docstring--join (&rest names)
  "Join the non-empty NAMES with dots."
  (string-join (seq-remove (lambda (n) (or (null n) (string-empty-p n))) names) "."))

(defun lean4-docstring--namespace (scopes)
  "Return the namespace that SCOPES (innermost first) amount to, or \"\"."
  (apply #'lean4-docstring--join
         (mapcar #'cadr (seq-filter (lambda (scope) (eq (car scope) 'namespace))
                                    (reverse scopes)))))

(defun lean4-docstring--context (pos)
  "Return where the docstring at POS is, as a plist.
:command is the `lean4-sticky-cmd' it belongs to, :namespace the current
namespace, :opens the opened namespaces, and :replay the Lean commands
that set up the same namespaces and `open's in an empty file."
  (let* ((cmds (append (lean4-fold--index) nil))
         (tail (seq-drop-while (lambda (cmd) (<= (lean4-sticky-cmd-end cmd) pos)) cmds))
         (before (butlast cmds (length tail)))
         (last (car (last before)))
         (scopes (and last (lean4-sticky-cmd-scopes last)))
         namespaces opens replay)
    (dolist (cmd before)
      (let ((its (lean4-sticky-cmd-scopes cmd))
            (kind (lean4-sticky-cmd-kind cmd)))
        (pcase kind
          ((or 'namespace 'section)
           (when (eq kind 'namespace)
             (cl-pushnew (lean4-docstring--namespace its) namespaces :test #'equal))
           (when (memq (car its) scopes)
             (push (string-trim (format "%s %s" kind (or (lean4-sticky-cmd-name cmd) "")))
                   replay)))
          ('open
           (let* ((text (buffer-substring-no-properties
                         (lean4-sticky-cmd-start cmd) (lean4-sticky-cmd-end cmd)))
                  (in (string-match "[ \t\n]+in\\'" text)))
             (when in (setq text (substring text 0 in)))
             ;; `open ... in' is for the next command only.
             (when (and (if in (eq cmd last)
                          ;; In a scope that is still open.
                          (or (null its) (memq (car its) scopes)))
                        (not (string-match-p "[ \t\n]in[ \t\n]\\|--\\|/-" text)))
               (push text replay)
               (unless (string-match-p "\\`open[ \t\n]+scoped\\_>\\|[(]\\|\\_<\\(?:hiding\\|renaming\\)\\_>"
                                       text)
                 (setq opens (append (cdr (split-string text)) opens)))))))))
    (list :command
          ;; A docstring or attribute on lines of its own is a command to
          ;; the index, with nothing in it: the declaration follows.
          (cl-find-if (lambda (cmd) (< (lean4-sticky-cmd-start cmd) (lean4-sticky-cmd-end cmd)))
                      tail)
          :namespace (lean4-docstring--namespace scopes)
          :opens opens
          ;; `open' fails on a namespace that only this file has, so
          ;; bring those into being first.
          :replay (concat
                   (mapconcat (lambda (n) (format "namespace %s\nend %s\n" n n))
                              (nreverse namespaces) "")
                   (mapconcat (lambda (line) (concat line "\n")) (nreverse replay) "")))))

(defun lean4-docstring--candidates (name context)
  "Return the full names that NAME may stand for in CONTEXT, best first."
  (let ((parts (split-string (plist-get context :namespace) "\\." t))
        prefixes)
    (while parts
      (push (string-join parts ".") prefixes)
      (setq parts (butlast parts)))
    (setq prefixes (append (nreverse prefixes) (list "")))
    (if (string-prefix-p "_root_." name)
        (list (substring name (length "_root_.")))
      (append (mapcar (lambda (p) (lean4-docstring--join p name)) prefixes)
              (cl-loop for o in (plist-get context :opens)
                       append (mapcar (lambda (p) (lean4-docstring--join p o name))
                                      prefixes))))))

(defun lean4-docstring--declaration-position (candidates)
  "Return where the first of CANDIDATES declared in this buffer has its name."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (cmd (lean4-fold--declarations))
      (when-let* ((name (lean4-sticky-cmd-name cmd)))
        (puthash (if (string-prefix-p "_root_." name)
                     (substring name (length "_root_."))
                   (lean4-docstring--join
                    (lean4-docstring--namespace (lean4-sticky-cmd-scopes cmd)) name))
                 cmd table)))
    (when-let* ((cmd (cl-some (lambda (c) (gethash c table)) candidates)))
      (car (lean4-docstring--occurrences (lean4-sticky-cmd-name cmd)
                                         (lean4-sticky-cmd-start cmd)
                                         (lean4-sticky-cmd-end cmd) 1)))))

;;;; Asking Lean

(defun lean4-docstring--value (result)
  "Return the Markdown of the LSP hover RESULT, or an empty string."
  (let ((contents (plist-get result :contents)))
    (or (cond ((stringp contents) contents)
              ((vectorp contents) (mapconcat (lambda (c) (if (stringp c) c (plist-get c :value)))
                                             contents "\n\n"))
              (t (plist-get contents :value)))
        "")))

(defun lean4-docstring--ask (server uri line character callback)
  "Ask SERVER for the hover at LINE and CHARACTER of URI.
CALLBACK gets the result, or nil if there is none or the request fails."
  (jsonrpc-async-request
   server :textDocument/hover
   (list :textDocument (list :uri uri) :position (list :line line :character character))
   :success-fn callback
   :error-fn (lambda (&rest _) (funcall callback nil))
   :timeout-fn (lambda () (funcall callback nil))
   ;; The first request to the scratch document waits for the imports.
   :timeout 60))

(defun lean4-docstring--ask-here (server pos callback)
  "Ask SERVER for the hover at POS of this buffer, and call CALLBACK with it."
  (let* ((params (save-excursion (goto-char pos) (eglot--TextDocumentPositionParams)))
         (position (plist-get params :position)))
    (lean4-docstring--ask server (plist-get (plist-get params :textDocument) :uri)
                          (plist-get position :line) (plist-get position :character)
                          callback)))

(defun lean4-docstring--markup-p (result)
  "Return non-nil if the hover RESULT only describes a docstring's syntax."
  (string-match-p (rx bos (or "One source line of" "A single source line of"
                              "Literal " "Inline code" "Code block"))
                  (lean4-docstring--value result)))

(defun lean4-docstring--term-p (result)
  "Return non-nil if the hover RESULT has a finished signature or type."
  (let ((value (lean4-docstring--value result)))
    (and (string-prefix-p "```lean" value)
         ;; `?m.1' is Lean's guess at the type of something unfinished.
         (not (string-search "?m." (substring value 0 (string-search "\n```" value)))))))

(defun lean4-docstring--constant-p (name result)
  "Return non-nil if the hover RESULT for NAME is surely of a constant.
A local variable's hover starts with just its name; a constant's with
its full name."
  (and (lean4-docstring--term-p result)
       (or (string-search "." name)
           (string-match-p (concat "\\````lean\n[^ \n]+\\." (regexp-quote name) "\\(?:\\.{\\|[ \n]\\)")
                           (lean4-docstring--value result)))))

;;;; The scratch document

(defconst lean4-docstring--scratch-name "lean4-mode-docstring-lookup.lean"
  "File name of the scratch document, which exists only in the server.")

(defvar lean4-docstring--scratches (make-hash-table :test #'eq :weakness 'key)
  "The open scratch document of each server: a plist.
It has the document's :uri, :header, :version and :timer (which closes
it), and :broken if its imports could not be loaded.")

(defun lean4-docstring-scratch-uri-p (uri)
  "Return non-nil if URI is a scratch document for docstring lookups."
  (and (stringp uri) (string-suffix-p lean4-docstring--scratch-name uri)))

(defun lean4-docstring-scratch-diagnostics (server diagnostics)
  "Note from DIAGNOSTICS whether SERVER's scratch document has its imports.
They may still be being built for the file itself, and Lean does not try
again by itself."
  (when-let* ((scratch (gethash server lean4-docstring--scratches))
              (lines (cl-count ?\n (plist-get scratch :header)))
              ((seq-some (lambda (d)
                           (and (eql 1 (plist-get d :severity))
                                (< (plist-get (plist-get (plist-get d :range) :start) :line)
                                   lines)))
                         diagnostics)))
    (plist-put scratch :broken t)))

(defun lean4-docstring--header ()
  "Return the lines of this buffer that say what it imports."
  (let* ((case-fold-search nil)
         (import (rx bol (* (or "public" "private" "meta") (+ blank))
                     (or (seq "import" (+ blank) (+ nonl))
                         (seq (or "module" "prelude") (* blank) eol))))
         lines)
    (cl-loop for cmd across (lean4-fold--index)
             do (goto-char (lean4-sticky-cmd-start cmd))
             (beginning-of-line)
             (cond ((looking-at import)
                    (push (match-string-no-properties 0) lines))
                   ;; A header ends at the first other command, but a
                   ;; comment such as the copyright notice may precede it.
                   ((not (looking-at-p "/-\\|--")) (cl-return))))
    (mapconcat (lambda (l) (concat l "\n")) (nreverse lines) "")))

(defun lean4-docstring--close-scratch (server)
  "Close the scratch document of SERVER, if it is open."
  (when-let* ((scratch (gethash server lean4-docstring--scratches)))
    (remhash server lean4-docstring--scratches)
    (cancel-timer (plist-get scratch :timer))
    (when (jsonrpc-running-p server)
      (ignore-errors
        (jsonrpc-notify server :textDocument/didClose
                        (list :textDocument (list :uri (plist-get scratch :uri))))))))

(defun lean4-docstring--scratch-set (server header body)
  "Make HEADER and BODY the text of SERVER's scratch document; return its URI."
  (let ((scratch (gethash server lean4-docstring--scratches)))
    (when (and scratch (or (plist-get scratch :broken)
                           (not (equal header (plist-get scratch :header)))))
      (lean4-docstring--close-scratch server)
      (setq scratch nil))
    (if scratch
        (let ((version (1+ (plist-get scratch :version))))
          (cancel-timer (plist-get scratch :timer))
          (setq scratch (plist-put scratch :version version))
          (jsonrpc-notify server :textDocument/didChange
                          (list :textDocument (list :uri (plist-get scratch :uri)
                                                    :version version)
                                :contentChanges (vector (list :text (concat header body))))))
      (setq scratch (list :uri (eglot-path-to-uri
                                (expand-file-name lean4-docstring--scratch-name
                                                  (project-root (eglot--project server))))
                          :header header :version 1 :timer nil))
      (jsonrpc-notify server :textDocument/didOpen
                      (list :textDocument (list :uri (plist-get scratch :uri)
                                                :languageId "lean" :version 1
                                                :text (concat header body))
                            ;; Never build anything for this.
                            :dependencyBuildMode "never")))
    (setq scratch (plist-put scratch :timer
                             (run-with-timer lean4-docstring-idle-time nil
                                             #'lean4-docstring--close-scratch server)))
    (puthash server scratch lean4-docstring--scratches)
    (plist-get scratch :uri)))

(defvar lean4-docstring--queues (make-hash-table :test #'eq :weakness 'key)
  "The lookups waiting for the scratch document of each server, in order.
Each is a function of no arguments; the first is under way.")

(defun lean4-docstring--ask-scratch (server name context callback)
  "Ask SERVER what NAME is in CONTEXT, using the scratch document.
CALLBACK gets the hover, or nil.  Lookups take turns, since each
replaces the document's text."
  (let* ((header (save-excursion (lean4-docstring--header)))
         (replay (plist-get context :replay))
         (line (cl-count ?\n (concat header replay)))
         (body (concat replay "#check " name "\nexample : True := by\n  skip; " name "\n"))
         (keyword (string-match-p (concat "\\`\\(?:" lean4-keywords1-regexp "\\)\\'") name))
         (finish
          (lambda (result)
            (let ((queue (cdr (gethash server lean4-docstring--queues))))
              (puthash server queue lean4-docstring--queues)
              (cond (queue (funcall (car queue)))
                    ;; Empty the document, or it would turn up among the
                    ;; references to NAME.
                    ((and (jsonrpc-running-p server)
                          (gethash server lean4-docstring--scratches)
                          (not (plist-get (gethash server lean4-docstring--scratches)
                                          :broken)))
                     (lean4-docstring--scratch-set server header ""))))
            (funcall callback result)))
         (ask-tactic
          (lambda (uri)
            (lean4-docstring--ask
             server uri (+ line 2) (length "  skip; ")
             (lambda (result)
               (funcall finish
                        (and (not (string-empty-p (lean4-docstring--value result)))
                             ;; Not the whole `by' block, if NAME is no tactic.
                             (equal (length "  skip; ")
                                    (plist-get (plist-get (plist-get result :range) :start)
                                                 :character))
                             result))))))
         (start
          (lambda ()
            (let ((uri (lean4-docstring--scratch-set server header body)))
              (if keyword
                  (funcall ask-tactic uri)
                (lean4-docstring--ask server uri line (length "#check ")
                                      (lambda (result)
                                        (if (or (lean4-docstring--term-p result)
                                                ;; `Prop' and `Type' have only docs.
                                                (not (string-match-p
                                                      "\\`\\(?:```\\|\\'\\)"
                                                      (lean4-docstring--value result))))
                                            (funcall finish result)
                                          (funcall ask-tactic uri)))))))))
    (puthash server (append (gethash server lean4-docstring--queues) (list start))
             lean4-docstring--queues)
    (unless (cdr (gethash server lean4-docstring--queues))
      (funcall start))))

;;;; Looking up

(defun lean4-docstring--try (lookups callback)
  "Call CALLBACK with the first answer that any function in LOOKUPS gives.
Each lookup is a function of one argument, a function to call with its
answer or nil.  CALLBACK gets nil if none has one."
  (if (null lookups)
      (funcall callback nil)
    (funcall (car lookups)
             (lambda (result)
               (if result
                   (funcall callback result)
                 (lean4-docstring--try (cdr lookups) callback))))))

(defun lean4-docstring--ask-occurrences (server buffer positions pred)
  "Return functions that ask SERVER about POSITIONS in BUFFER.
They are for `lean4-docstring--try'.  An answer counts if PRED, called
with it, returns non-nil."
  (mapcar (lambda (pos)
            (lambda (answer)
              (if (not (buffer-live-p buffer))
                  (funcall answer nil)
                (with-current-buffer buffer
                  (lean4-docstring--ask-here
                   server (min pos (point-max))
                   (lambda (result) (funcall answer (and (funcall pred result) result))))))))
          positions))

(defun lean4-docstring-hover (server pos callback)
  "Look up the code at POS of this buffer, which is in a docstring, with SERVER.
CALLBACK is called with the LSP hover and the region (BEG . END) that it
is about, or with nil and nil if there is nothing to show."
  (let* ((buffer (current-buffer))
         (bounds (lean4-docstring-bounds pos))
         (span (and bounds (lean4-docstring--span pos bounds)))
         (role (and span (lean4-docstring--role-p span)))
         (region (and span (lean4-docstring--name pos span)))
         steps)
    (when role
      (setq steps
            (lean4-docstring--ask-occurrences
             server buffer (list pos)
             (lambda (r) (and r (not (lean4-docstring--markup-p r)))))))
    (when region
      (let* ((name (buffer-substring-no-properties (car region) (cdr region)))
             (context (lean4-docstring--context pos))
             (cmd (plist-get context :command))
             (module-doc (save-excursion (goto-char (car bounds)) (looking-at-p "/-!")))
             (declared (lean4-docstring--declaration-position
                        (lean4-docstring--candidates name context)))
             (here (and cmd (not module-doc)
                        (lean4-docstring--occurrences
                         name (lean4-sticky-cmd-start cmd) (lean4-sticky-cmd-end cmd) 3))))
        (setq steps
              (append
               steps
               (lean4-docstring--ask-occurrences server buffer here #'lean4-docstring--term-p)
               (lean4-docstring--ask-occurrences server buffer (and declared (list declared))
                                                 #'lean4-docstring--term-p)
               (list (lambda (answer)
                       (if (buffer-live-p buffer)
                           (with-current-buffer buffer
                             (lean4-docstring--ask-scratch server name context answer))
                         (funcall answer nil))))
               (lean4-docstring--ask-occurrences
                server buffer
                (lean4-docstring--occurrences name (point-min) (point-max) 3)
                (lambda (r) (lean4-docstring--constant-p name r)))))))
    (lean4-docstring--try steps
                          (lambda (result)
                            (funcall callback result (and result (or region span)))))))

;;;; Eldoc

(defun lean4-docstring--eldoc (original callback &rest args)
  "Show the code at point through CALLBACK if point is in a Lean docstring.
Elsewhere call ORIGINAL, `eglot-hover-eldoc-function', with CALLBACK and
ARGS."
  (if (not (and lean4-docstring-lookup (derived-mode-p 'lean4-mode)
                (eglot-current-server) (lean4-docstring-bounds (point))))
      (apply original callback args)
    (let ((buffer (current-buffer)) (pos (point)))
      (when (lean4-docstring--span pos (lean4-docstring-bounds pos))
        (eglot--signal-textDocument/didChange)
        (lean4-docstring-hover
         (eglot-current-server) pos
         (lambda (result _region)
           (when (and (buffer-live-p buffer) (get-buffer-window buffer))
             (with-current-buffer buffer
               ;; A slow answer may come after point has moved on.
               (when (= pos (point))
                 (let ((info (and result
                                  (eglot--hover-info (plist-get result :contents)))))
                   (funcall callback info
                            :echo (and info (string-match "\n" info)))))))))
        t))))

(advice-add 'eglot-hover-eldoc-function :around #'lean4-docstring--eldoc)

(provide 'lean4-docstring)
;;; lean4-docstring.el ends here
