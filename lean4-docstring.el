;;; lean4-docstring.el --- Look up the code in Lean comments -*- lexical-binding: t -*-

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
;;
;; Ordinary comments, about which Lean says nothing at all, work the same
;; way.  Going to a definition (M-., evil's gd) finds the name as above
;; and asks Lean where what is there is defined.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'eglot)
(require 'jsonrpc)
(require 'lean4-fold)
(require 'lean4-sticky)
(require 'lean4-syntax)
(require 'xref)

(declare-function lean4-adopt-file "lean4-mode")

(defcustom lean4-docstring-lookup t
  "Whether to look up names in backticks in docstrings and comments.
Hovering one then shows its type and documentation, and going to its
definition works.  If nil, hovers in docstrings show what Lean says
about the docstring."
  :group 'lean4
  :type 'boolean)

(defcustom lean4-docstring-idle-time 300
  "Seconds after which the scratch document for docstring lookups closes.
It has a Lean process of its own, which holds the file's imports."
  :group 'lean4
  :type 'number)

;;;; What is at a position

(defun lean4-docstring-bounds (pos)
  "Return (BEG . END) of the docstring or other comment around POS, or nil."
  (save-excursion
    (let* ((ppss (syntax-ppss pos))
           (beg (and (nth 4 ppss) (nth 8 ppss))))
      (when beg
        (goto-char beg)
        (cons beg (if (forward-comment 1) (point) (point-max)))))))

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

(defconst lean4-docstring--superscripts "ʰ-ʸᴬ-ᵡᶜ-ᶿⁱⁿ"
  "Letters to Emacs that end a name in Lean, as in the complement `sᶜ'.")

(defun lean4-docstring--name (pos span)
  "Return (BEG . END) of the Lean name around POS within SPAN, or nil."
  (save-excursion
    (goto-char pos)
    (skip-chars-backward lean4-docstring--name-chars (car span))
    (skip-chars-forward "." pos)
    (let ((beg (point)))
      (skip-chars-forward lean4-docstring--name-chars (cdr span))
      (let ((end (point)))
        (goto-char beg)
        (skip-chars-forward (concat "^" lean4-docstring--superscripts) end))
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

(defun lean4-docstring--last-component (name)
  "Return the index in NAME of its last component."
  (if (string-match "\\.[^.]*\\'" name) (1+ (match-beginning 0)) 0))

(defun lean4-docstring--occurrences (name beg end limit)
  "Return up to LIMIT positions of NAME in the code between BEG and END.
They are where its last component starts.
Occurrences in comments and strings, or as part of a longer name, do
not count."
  (save-excursion
    (goto-char beg)
    (let ((case-fold-search nil)
          (chars (concat "[" lean4-docstring--name-chars "]"))
          found)
      (while (and (< (length found) limit) (search-forward name end t))
        (let ((start (match-beginning 0)))
          (unless (or (and (looking-at-p (concat "[.]?" (string-replace "." "" chars)))
                           (not (looking-at-p (concat "[" lean4-docstring--superscripts "]"))))
                      (and (> start (point-min))
                           (string-match-p chars (string (char-before start))))
                      (nth 8 (save-excursion (syntax-ppss start))))
            ;; In `f.map' Lean takes the start to be about `f'.
            (push (+ start (lean4-docstring--last-component name)) found))))
      (nreverse found))))

(defun lean4-docstring--nearest (pos positions)
  "Return the first three of POSITIONS to try for a name in a comment at POS.
Before the code, as in a docstring, those are the first ones; within it,
the last ones before the comment, where the same variables are in scope,
and then the next ones."
  (let ((before (seq-filter (lambda (p) (< p pos)) positions))
        (after (seq-filter (lambda (p) (> p pos)) positions)))
    (seq-take (append (seq-take (reverse before) 2) after) 3)))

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
          ;; the index, with nothing in it: the declaration follows.  So is
          ;; a comment, which is all there is in it.
          (cl-find-if (lambda (cmd)
                        (and (< (lean4-sticky-cmd-start cmd) (lean4-sticky-cmd-end cmd))
                             (not (save-excursion
                                    (goto-char (lean4-sticky-cmd-start cmd))
                                    (looking-at-p "--\\|/-")))))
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
CALLBACK gets the result, or nil if there is none or the request fails.
The result has the position it is about added, as :at."
  (let ((at (list :textDocument (list :uri uri)
                  :position (list :line line :character character))))
    (lean4-docstring--send server :textDocument/hover at
                           (lambda (result)
                             (funcall callback (and result (append result (list :at at))))))))

(defun lean4-docstring--send (server method params callback)
  "Send SERVER the request METHOD with PARAMS.
CALLBACK gets the answer, or nil if the request fails."
  (jsonrpc-async-request
   server method params
   :success-fn callback
   :error-fn (lambda (&rest _) (funcall callback nil))
   :timeout-fn (lambda () (funcall callback nil))
   ;; The first request to the scratch document waits for the imports.
   :timeout 60))

(defun lean4-docstring--here (result)
  "Return a list of the LSP location that the hover RESULT is about."
  (let ((at (plist-get result :at)))
    (list (list :uri (plist-get (plist-get at :textDocument) :uri)
                :range (list :start (plist-get at :position)
                             :end (plist-get at :position))))))

(defun lean4-docstring--text-at (location)
  "Return the source text at LOCATION, an LSP location, or nil."
  (let* ((range (or (plist-get location :targetSelectionRange) (plist-get location :range)))
         (start (plist-get range :start))
         (end (plist-get range :end))
         (file (eglot-uri-to-path (or (plist-get location :targetUri)
                                      (plist-get location :uri))))
         (buffer (find-buffer-visiting file)))
    (when (and (or buffer (file-readable-p file))
               (equal (plist-get start :line) (plist-get end :line)))
      (with-temp-buffer
        (if buffer (insert-buffer-substring-no-properties buffer)
          (insert-file-contents file))
        (goto-char (point-min))
        (forward-line (plist-get start :line))
        (let ((line (buffer-substring (point) (line-end-position))))
          (ignore-errors (substring line (plist-get start :character)
                                    (plist-get end :character))))))))

(defun lean4-docstring--locate (server result name callback)
  "Ask SERVER where NAME, which the hover RESULT is about, is defined.
CALLBACK gets RESULT with the LSP locations added, as :definitions, or
nil if there are none."
  (let* ((at (plist-get result :at))
         (local (string-prefix-p (format "```lean\n%s : " name)
                                 (lean4-docstring--value result)))
         (finish
          (lambda (answer)
            (let ((locations (if (vectorp answer) (append answer nil)
                               (and answer (list answer)))))
              ;; Where a variable is bound, Lean's answer is its type.
              (when (and local
                         (not (and locations
                                   (equal name (lean4-docstring--text-at (car locations))))))
                (setq locations (lean4-docstring--here result)))
              (funcall callback
                       (and locations
                            (append result (list :definitions locations))))))))
    (lean4-docstring--send
     server :textDocument/definition at
     (lambda (answer)
       (if (or local (not (seq-empty-p answer)))
           (funcall finish answer)
         ;; For most tactics Lean has only a declaration, their syntax.
         (lean4-docstring--send server :textDocument/declaration at finish))))))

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

(defun lean4-docstring--ask-scratch (server name context locate callback)
  "Ask SERVER what NAME is in CONTEXT, using the scratch document.
CALLBACK gets the hover, or nil.  If LOCATE is non-nil, the hover comes
with where NAME is defined; see `lean4-docstring--locate'.  Lookups take
turns, since each replaces the document's text."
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
         (found
          (lambda (result)
            (if (and result locate)
                (lean4-docstring--locate server result name finish)
              (funcall finish result))))
         (ask-tactic
          (lambda (uri)
            (lean4-docstring--ask
             server uri (+ line 2) (length "  skip; ")
             (lambda (result)
               (funcall found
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
                (lean4-docstring--ask server uri line
                                      ;; At the start, `Foo.gone' would be
                                      ;; `Foo'.  LSP counts UTF-16 units.
                                      (+ (length "#check ")
                                         (/ (length (encode-coding-string
                                                     (substring name 0 (lean4-docstring--last-component name))
                                                     'utf-16le))
                                            2))
                                      (lambda (result)
                                        (if (or (lean4-docstring--term-p result)
                                                ;; `Prop' and `Type' have only docs.
                                                (not (string-match-p
                                                      "\\`\\(?:```\\|\\'\\)"
                                                      (lean4-docstring--value result))))
                                            (funcall found result)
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

(defun lean4-docstring--ask-occurrences (server buffer positions locate pred)
  "Return functions that ask SERVER about POSITIONS in BUFFER.
They are for `lean4-docstring--try'.  An answer counts if PRED, called
with it, returns non-nil.  If LOCATE is non-nil the answers come
with definitions: LOCATE is the name to find, or `here' if POSITIONS are
where it is declared."
  (mapcar (lambda (pos)
            (lambda (answer)
              (if (not (buffer-live-p buffer))
                  (funcall answer nil)
                (with-current-buffer buffer
                  (lean4-docstring--ask-here
                   server (min pos (point-max))
                   (lambda (result)
                     (cond ((not (funcall pred result)) (funcall answer nil))
                           ((eq locate 'here)
                            (funcall answer (append result
                                                    (list :definitions
                                                          (lean4-docstring--here result)))))
                           (locate (lean4-docstring--locate server result locate answer))
                           (t (funcall answer result)))))))))
          positions))

(defun lean4-docstring-hover (server pos callback &optional locate)
  "Look up the code at POS of this buffer, which is in a comment, with SERVER.
CALLBACK is called with the LSP hover and the region (BEG . END) that it
is about, or with nil and nil if there is nothing to show.  If LOCATE is
non-nil, the hover also has the LSP locations of the definition, as
:definitions, and only what has a definition counts."
  (let* ((buffer (current-buffer))
         (bounds (lean4-docstring-bounds pos))
         (span (and bounds (lean4-docstring--span pos bounds)))
         (role (and span (lean4-docstring--role-p span)))
         (region (and span (lean4-docstring--name pos span)))
         steps)
    (when role
      (setq steps
            (lean4-docstring--ask-occurrences
             server buffer (list pos) (and locate
                                                (if region (buffer-substring-no-properties
                                                            (car region) (cdr region))
                                                  ""))
             (lambda (r) (and r (not (lean4-docstring--markup-p r)))))))
    (when region
      (let* ((name (buffer-substring-no-properties (car region) (cdr region)))
             (context (lean4-docstring--context pos))
             (cmd (plist-get context :command))
             (module-doc (save-excursion (goto-char (car bounds)) (looking-at-p "/-!")))
             (declared (lean4-docstring--declaration-position
                        (lean4-docstring--candidates name context)))
             (code (and locate name))
             (here (and cmd (not module-doc)
                        (lean4-docstring--nearest
                         pos (lean4-docstring--occurrences
                              name (lean4-sticky-cmd-start cmd) (lean4-sticky-cmd-end cmd)
                              most-positive-fixnum)))))
        ;; The documented declaration itself, rather than a variable in it.
        (when (memq declared here) (setq here nil))
        (setq steps
              (append
               steps
               (lean4-docstring--ask-occurrences server buffer here code
                                                 #'lean4-docstring--term-p)
               (lean4-docstring--ask-occurrences server buffer (and declared (list declared))
                                                 (and locate 'here) #'lean4-docstring--term-p)
               (list (lambda (answer)
                       (if (buffer-live-p buffer)
                           (with-current-buffer buffer
                             (lean4-docstring--ask-scratch server name context locate answer))
                         (funcall answer nil))))
               (lean4-docstring--ask-occurrences
                server buffer
                (lean4-docstring--occurrences name (point-min) (point-max) 3)
                code
                (lambda (r) (lean4-docstring--constant-p name r)))))))
    (lean4-docstring--try steps
                          (lambda (result)
                            (funcall callback result (and result (or region span)))))))

;;;; Go to definition

(defun lean4-docstring--identifier ()
  "Return the name in backticks at point, if point is on one in a comment."
  (when-let* ((bounds (lean4-docstring-bounds (point)))
              (span (lean4-docstring--span (point) bounds))
              (name (lean4-docstring--name (point) span)))
    (buffer-substring-no-properties (car name) (cdr name))))

(defun lean4-docstring-xref-backend ()
  "Xref backend for names in backticks in Lean comments."
  (and lean4-docstring-lookup (eglot-current-server)
       (lean4-docstring--identifier)
       'lean4-docstring))

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql lean4-docstring)))
  "Return the name in backticks at point."
  (lean4-docstring--identifier))

(defconst lean4-docstring--definition-timeout 20
  "Seconds to wait for a definition: Emacs does nothing else meanwhile.")

(defun lean4-docstring--location-to-xref (summary location server)
  "Return an xref for the LSP LOCATION of SERVER, described by SUMMARY."
  (let* ((uri (or (plist-get location :targetUri) (plist-get location :uri)))
         (range (or (plist-get location :targetSelectionRange)
                    (plist-get location :range)))
         (start (plist-get range :start))
         (file (eglot-uri-to-path uri)))
    (lean4-adopt-file file server)
    (xref-make summary
               (xref-make-file-location file (1+ (plist-get start :line))
                                        (plist-get start :character)))))

(cl-defmethod xref-backend-definitions ((_backend (eql lean4-docstring)) identifier)
  "Return where IDENTIFIER, the name in backticks at point, is defined."
  (if (not (equal identifier (lean4-docstring--identifier)))
      ;; Typed in, or completed.
      (xref-backend-definitions 'eglot identifier)
    (let ((server (eglot-current-server)) (answer nil)
          (deadline (+ (float-time) lean4-docstring--definition-timeout)))
      (eglot--signal-textDocument/didChange)
      (lean4-docstring-hover server (point)
                             (lambda (result _region) (setq answer (list result)))
                             t)
      (while (null answer)
        (when (> (float-time) deadline)
          (user-error "Lean is still busy; try again once it has caught up"))
        (accept-process-output nil 0.05))
      (mapcar (lambda (location)
                (lean4-docstring--location-to-xref identifier location server))
              (plist-get (car answer) :definitions)))))

;; The rest is as elsewhere in the buffer.

(cl-defmethod xref-backend-identifier-completion-table ((_backend (eql lean4-docstring)))
  "Complete names as Eglot does."
  (xref-backend-identifier-completion-table 'eglot))

(cl-defmethod xref-backend-references ((_backend (eql lean4-docstring)) identifier)
  "Return Eglot's references to IDENTIFIER."
  (xref-backend-references 'eglot identifier))

(cl-defmethod xref-backend-apropos ((_backend (eql lean4-docstring)) pattern)
  "Return the matches of Eglot for PATTERN."
  (xref-backend-apropos 'eglot pattern))

;;;; Eldoc

(defun lean4-docstring--eldoc (original callback &rest args)
  "Show the code at point through CALLBACK if point is in a Lean comment.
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
