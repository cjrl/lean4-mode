;;; lean4-mcp.el --- Let AI assistants see what Lean sees, over MCP -*- lexical-binding: t -*-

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

;; A Model Context Protocol (MCP) server inside Emacs, so an assistant
;; such as Claude Code can ask about the Lean files you have open: the
;; goal at a line or at point, the diagnostics, the statements, and the
;; `sorry's with their goals.
;;
;; It answers from Emacs's own Lean server, so Mathlib is not loaded a
;; second time, and from the buffers, so it sees unsaved edits.  The
;; tools only read.  The assistant edits files on disk as usual; those
;; edits are brought into the buffer as small changes (see
;; `lean4-mcp--revert'), so Lean re-elaborates only from there on.
;;
;; The commands of `lean4-claude' start it themselves.  To use it from
;; outside Emacs, set `lean4-mcp' to t to start it with `lean4-mode', and
;; run `lean4-mcp-setup' once to register it with Claude Code.
;;
;; It listens on the loopback interface only and every request needs a
;; secret token.  No request blocks Emacs: Lean is asked asynchronously
;; and the HTTP response is sent when it answers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'xdg)
(require 'eglot)
(require 'jsonrpc)
(require 'lean4-util)
(require 'lean4-fringe)
(require 'lean4-markers)
(require 'lean4-sticky)
(require 'lean4-fold)

(defgroup lean4-mcp nil
  "An MCP server for AI assistants working on Lean files."
  :group 'lean4)

(defcustom lean4-mcp nil
  "Whether `lean4-mode' starts the MCP server."
  :type 'boolean)

(defcustom lean4-mcp-port 8737
  "Port of the MCP server, on the loopback interface.
Clients are registered with this port, so it has to stay the same; run
`lean4-mcp-setup' again after changing it."
  :type 'integer)

(defcustom lean4-mcp-timeout 45
  "Seconds to wait for Lean before answering with what there is.
The assistant is then told Lean is still working, and can ask again."
  :type 'number)

(defconst lean4-mcp--max-sorries 30
  "The most `sorry's to report goals for at once.")

(defconst lean4-mcp--max-request (* 1024 1024)
  "The most bytes to accept in a request.")

(defvar lean4-mcp--process nil
  "The listening process, or nil.")

(defvar lean4-mcp--last-buffer nil
  "The Lean buffer most recently selected.")

;;;; The token

(defun lean4-mcp--token-file ()
  "Return the file holding the token.
It is not under `user-emacs-directory', which people put in Git."
  (expand-file-name "lean4-mode/mcp-token" (xdg-state-home)))

(defun lean4-mcp--token ()
  "Return the secret token clients have to send, creating it if needed."
  (let ((file (lean4-mcp--token-file)))
    (unless (file-exists-p file)
      (let ((bytes (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (let ((coding-system-for-read 'binary))
                       (call-process "head" "/dev/urandom" t nil "-c" "32"))
                     (buffer-string))))
        (unless (= (length bytes) 32)
          (error "Could not make a token for the MCP server"))
        (with-file-modes #o700
          (make-directory (file-name-directory file) t))
        (with-file-modes #o600
          (write-region (secure-hash 'sha256 bytes) nil file nil 'silent))))
    (with-temp-buffer
      (insert-file-contents file)
      (string-trim (buffer-string)))))

;;;; Bringing in edits made on disk

(defun lean4-mcp--revert (&optional ignore-auto noconfirm)
  "Make the buffer match its file by changing only what differs.
A `revert-buffer-function'; IGNORE-AUTO and NOCONFIRM are as there.
Eglot closes and reopens the document around an ordinary revert, so
Lean would start over, imports included."
  (if (not (and noconfirm buffer-file-name (file-readable-p buffer-file-name)))
      (revert-buffer--default ignore-auto noconfirm)
    (let ((buf (current-buffer))
          (file buffer-file-name)
          (coding buffer-file-coding-system)
          (case-fold-search nil)
          (inhibit-read-only t)
          (create-lockfiles nil))
      (with-temp-buffer
        (let ((new (current-buffer))
              (modtime (file-attribute-modification-time (file-attributes file))))
          (let ((coding-system-for-read coding))
            (insert-file-contents file))
          (with-current-buffer buf
            ;; First, or Emacs asks whether to edit a buffer whose file
            ;; has changed.
            (set-visited-file-modtime modtime)
            (save-excursion
              (save-restriction
                (widen)
                (let ((diff (compare-buffer-substrings nil nil nil new nil nil)))
                  (unless (zerop diff)
                    (let* ((beg (abs diff)) ; the first difference
                           (end (point-max))
                           (new-end (with-current-buffer new (point-max))))
                      (while (and (> end beg) (> new-end beg)
                                  (eq (char-before end)
                                      (with-current-buffer new (char-before new-end))))
                        (cl-decf end)
                        (cl-decf new-end))
                      (undo-boundary) ; so each edit is undone by itself
                      (atomic-change-group
                        (goto-char beg)
                        (delete-region beg end)
                        (insert-buffer-substring new beg new-end)))))))
            (set-buffer-modified-p nil)))))
    t))

(defun lean4-mcp--sync ()
  "Bring the buffer up to date; return a warning about it, or nil."
  (let ((stale (and (file-exists-p buffer-file-name)
                    (not (verify-visited-file-modtime (current-buffer))))))
    (cond
     ((not (file-exists-p buffer-file-name))
      "WARNING: this file no longer exists on disk; these results are for the Emacs \
buffer that is still open. If you renamed it, ask about the new file.")
     ((and stale (buffer-modified-p))
      "WARNING: the file changed on disk, but its Emacs buffer has unsaved edits. \
These results are for the buffer, not the file on disk. Ask the user to resolve this.")
     (stale (lean4-mcp--revert t t) nil)
     ((buffer-modified-p)
      "Note: the Emacs buffer has unsaved edits, which these results include. \
Ask the user to save it before you edit the file."))))

(defun lean4-mcp--setup-buffer ()
  "Keep this Lean buffer up to date with edits made on disk."
  (when buffer-file-name
    (setq-local revert-buffer-function #'lean4-mcp--revert)
    (unless (bound-and-true-p global-auto-revert-mode)
      (auto-revert-mode 1))))

;;;; Finding the buffer

(defun lean4-mcp--lean-buffer-p (buf)
  "Return non-nil if BUF is a live Lean buffer visiting a file."
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and (derived-mode-p 'lean4-mode) buffer-file-name t))))

(defun lean4-mcp--note-buffer (&rest _)
  "Remember the selected window's buffer if it is a Lean one."
  (let ((buf (window-buffer (selected-window))))
    (when (lean4-mcp--lean-buffer-p buf)
      (setq lean4-mcp--last-buffer buf))))

(defun lean4-mcp--current-buffer ()
  "Return the Lean buffer the user is in, or was in last."
  (lean4-mcp--note-buffer)
  (or (and (lean4-mcp--lean-buffer-p lean4-mcp--last-buffer) lean4-mcp--last-buffer)
      (seq-find #'lean4-mcp--lean-buffer-p (buffer-list))
      (error "No Lean file is open in Emacs")))

(defun lean4-mcp--buffer (file)
  "Return the Lean buffer for FILE, or the current one if FILE is nil.
A file not open yet is opened only if its project already has a Lean
server: elaborating a file runs the code in it, and which projects to
run is the user's choice."
  (cond
   ((null file) (lean4-mcp--current-buffer))
   ((not (and (stringp file) (file-name-absolute-p file)
              (not (file-remote-p file)) (string-suffix-p ".lean" file)))
    (error "`file' must be the absolute path of a .lean file"))
   ((let ((buf (find-buffer-visiting file)))
      (and (lean4-mcp--lean-buffer-p buf) buf)))
   ((not (file-regular-p file)) (error "No such file: %s" file))
   ((seq-some (lambda (buf)
                (and (lean4-mcp--lean-buffer-p buf)
                     (with-current-buffer buf
                       (when-let* (((eglot-current-server))
                                   (root (locate-dominating-file buffer-file-name
                                                                 "lean-toolchain")))
                         (file-equal-p root (or (locate-dominating-file file "lean-toolchain")
                                                "/"))))))
              (buffer-list))
    (find-file-noselect file t))
   (t (error "Open a file of this project in Emacs first: %s" file))))

(defun lean4-mcp--server ()
  "Return the Lean server of the current buffer, up to date with its text."
  (let ((server (or (eglot-current-server)
                    (error "Lean is not running for %s (yet); try again shortly"
                           buffer-file-name))))
    (eglot--signal-textDocument/didChange)
    server))

;;;; Asking Lean

(defun lean4-mcp--request (server method params callback)
  "Send METHOD with PARAMS to SERVER; call CALLBACK once, with two arguments.
They are the result and nil, or nil and a string saying what went
wrong; the string is \"timeout\" if Lean took too long."
  (let ((buf (current-buffer)))
    (cl-flet ((finish (result err)
                (if (buffer-live-p buf)
                    (with-current-buffer buf
                      (save-restriction
                        (widen)
                        (funcall callback result err)))
                  (funcall callback nil "The buffer was closed"))))
      (jsonrpc-async-request
       server method params
       :timeout lean4-mcp-timeout
       :success-fn (lambda (result) (finish result nil))
       :error-fn (lambda (err) (finish nil (format "%s" (or (plist-get err :message) err))))
       :timeout-fn (lambda () (finish nil "timeout"))))))

(defun lean4-mcp--collect (items ask callback)
  "Call ASK on each of ITEMS with a function taking its answer.
Once all have answered call CALLBACK with the answers, in order."
  (let* ((n (length items))
         (answers (make-vector n nil))
         (left n))
    (if (zerop n)
        (funcall callback nil)
      (cl-loop for item in items for i from 0
               do (let ((i i))
                    (funcall ask item
                             (lambda (answer)
                               (aset answers i answer)
                               (when (zerop (cl-decf left))
                                 (funcall callback (append answers nil))))))))))

(defun lean4-mcp--at-sorry-p ()
  "Return non-nil if point is on a `sorry' or `admit'."
  (and (looking-at-p "[[:alpha:]]")
       (member (thing-at-point 'symbol t) '("sorry" "admit"))))

(defun lean4-mcp--goal-at (server pos callback)
  "Call CALLBACK with a description of the goals at POS, asking SERVER.
In a term rather than a tactic proof, that is the expected type.  So it
is at a `sorry' standing for a term inside a tactic, as in
`have h : p := sorry': the tactic's goals are not what is missing there."
  (save-excursion
    (goto-char pos)
    (let ((params (eglot--TextDocumentPositionParams)))
      (cl-labels
          ((failure (err)
             (if (equal err "timeout")
                 "Lean is still elaborating this; ask again."
               (concat "Lean could not answer: " err)))
           ;; Both call NEXT if there is no goal of their kind.
           (tactic (next)
             (lean4-mcp--request
              server :$/lean/plainGoal params
              (lambda (result err)
                (let ((goals (append (plist-get result :goals) nil)))
                  (cond (err (funcall callback (failure err)))
                        (goals (funcall callback (string-join goals "\n\n")))
                        (result (funcall callback "No goals"))
                        (t (funcall next)))))))
           (term (next)
             (lean4-mcp--request
              server :$/lean/plainTermGoal params
              (lambda (result err)
                (cond (err (funcall callback (failure err)))
                      ((plist-get result :goal)
                       (funcall callback (plist-get result :goal)))
                      (t (funcall next))))))
           (none () (funcall callback "No goal here")))
        (if (lean4-mcp--at-sorry-p)
            (term (lambda () (tactic #'none)))
          (tactic (lambda () (term #'none))))))))

;;;; Tools

(defun lean4-mcp--integer (args key)
  "Return the positive integer at KEY in ARGS, or nil if there is none."
  (when-let* ((n (plist-get args key)))
    (unless (and (integerp n) (> n 0))
      (error "`%s' must be a positive integer" (substring (symbol-name key) 1)))
    n))

(defun lean4-mcp--line-start (line)
  "Return the start of LINE, or signal an error if there is none."
  (save-excursion
    (goto-char (point-min))
    (if (and (zerop (forward-line (1- line))) (or (bolp) (= line 1)))
        (point)
      (error "The file has no line %d" line))))

(defun lean4-mcp--number-lines (beg end)
  "Return the lines from BEG to END, each with its number."
  (let ((n (line-number-at-pos beg)))
    (mapconcat (lambda (line)
                 (prog1 (format "%d: %s" n line) (cl-incf n)))
               (split-string (buffer-substring-no-properties beg end) "\n")
               "\n")))

(defun lean4-mcp--tool-goal (args reply)
  "Answer the goal tool with ARGS, calling REPLY with the text."
  (let* ((line (lean4-mcp--integer args :line))
         (column (lean4-mcp--integer args :column))
         (server (lean4-mcp--server))
         (window (get-buffer-window (current-buffer) t))
         (point (if window (window-point window) (point)))
         (bol (if line (lean4-mcp--line-start line)
                (save-excursion (goto-char point) (line-beginning-position))))
         (eol (save-excursion (goto-char bol) (line-end-position)))
         (before (cons "Before the line"
                       (save-excursion (goto-char bol) (skip-chars-forward " \t") (point))))
         (places
          (cond
           ;; Past the start of a tactic, Lean gives the goals after it.
           ((not line) (append (and (> point (cdr before)) (list before))
                               (list (cons "At the cursor" point))))
           (column (list (cons (format "At column %d" column)
                               (min eol (+ bol (1- column))))))
           (t (list before (cons "After the line" eol))))))
    (let ((header (format "%s\n%s" buffer-file-name (lean4-mcp--number-lines bol eol))))
      (lean4-mcp--collect
       places
       (lambda (place done) (lean4-mcp--goal-at server (cdr place) done))
       (lambda (goals)
         (funcall reply
                  (concat header "\n\n"
                          (string-join (cl-mapcar (lambda (place goal)
                                                    (format "## %s\n%s" (car place) goal))
                                                  places goals)
                                       "\n\n"))))))))

(defun lean4-mcp--format-position (position)
  "Return POSITION, an LSP position, as line:column.
LSP counts columns in UTF-16 units; the tools count characters."
  (save-excursion
    (goto-char (eglot--lsp-position-to-point position))
    (format "%d:%d" (1+ (plist-get position :line))
            (1+ (- (point) (line-beginning-position))))))

(defun lean4-mcp--format-diagnostic (diag)
  "Return DIAG, an LSP diagnostic, as text."
  (let ((range (or (plist-get diag :fullRange) (plist-get diag :range))))
    (format "%s-%s %s: %s"
            (lean4-mcp--format-position (plist-get range :start))
            (lean4-mcp--format-position (plist-get range :end))
            (pcase (plist-get diag :severity)
              (1 "error") (2 "warning") (_ "info"))
            (string-trim-right (plist-get diag :message)))))

(defun lean4-mcp--tool-diagnostics (args reply)
  "Answer the diagnostics tool with ARGS, calling REPLY with the text."
  (let* ((severity (pcase (plist-get args :severity)
                     ('nil 2) ("error" 1) ("warning" 2) ("info" 4)
                     (_ (error "`severity' must be error, warning or info"))))
         (server (lean4-mcp--server))
         (id (eglot--VersionedTextDocumentIdentifier))
         (version (plist-get id :version)))
    (lean4-mcp--request
     server :textDocument/waitForDiagnostics
     (list :uri (plist-get id :uri) :version version)
     (lambda (_result err)
       (if (and err (not (equal err "timeout")))
           (funcall reply (concat "Lean could not answer: " err) t)
         (let* ((current (eql lean4-markers--version version))
                (diags (and current
                            (append (car (lean4-markers-split-diagnostics lean4-markers--raw))
                                    nil)))
                (counts (mapcar (lambda (s)
                                  (cl-count s diags :key (lambda (d) (plist-get d :severity))))
                                '(1 2)))
                (shown (sort (seq-filter (lambda (d) (<= (or (plist-get d :severity) 3) severity))
                                         diags)
                             (lambda (a b)
                               (< (plist-get (plist-get (plist-get a :range) :start) :line)
                                  (plist-get (plist-get (plist-get b :range) :start) :line))))))
           (funcall
            reply
            (string-join
             (delq nil
                   (list
                    (format "%s: %d errors, %d warnings%s" buffer-file-name
                            (nth 0 counts) (nth 1 counts)
                            (if (or err (not current)) " so far" ""))
                    (cond
                     ;; Never report success from an older version's diagnostics.
                     ((or err (not current)) "Lean is STILL ELABORATING the file, so this is incomplete; ask again.")
                     ((zerop (car counts)) "Lean has checked the whole file without errors."))
                    (and shown (mapconcat #'lean4-mcp--format-diagnostic shown "\n\n"))))
             "\n\n"))))))))

(defun lean4-mcp--sorries (beg end)
  "Return the positions of the `sorry's between BEG and END."
  (save-excursion
    (goto-char beg)
    (let (found)
      (while (re-search-forward (rx symbol-start (or "sorry" "admit") symbol-end) end t)
        (let ((pos (match-beginning 0)))
          (unless (nth 8 (save-excursion (syntax-ppss pos)))
            (push pos found))))
      (nreverse found))))

(defun lean4-mcp--tool-statements (_args reply)
  "Answer the statements tool, calling REPLY with the text."
  (let ((statements
         (cl-loop for cmd across (lean4-fold--index)
                  when (memq (lean4-sticky-cmd-kind cmd) '(declaration namespace section end))
                  collect
                  (let* ((decl (eq (lean4-sticky-cmd-kind cmd) 'declaration))
                         (beg (lean4-sticky-cmd-start cmd))
                         (end (lean4-sticky-cmd-end cmd))
                         ;; The fields of a structure are what it states.
                         (whole (or (not decl)
                                    (member (lean4-sticky-cmd-keyword cmd)
                                            lean4-fold-skip-keywords)))
                         (text (lean4-mcp--number-lines
                                beg (if whole end (lean4-sticky-cmd-stmt-end cmd)))))
                    (if (and decl (lean4-mcp--sorries beg end))
                        (concat text "  -- [unfinished: contains sorry]")
                      text)))))
    (funcall reply (concat buffer-file-name "\n\n"
                           (if statements (string-join statements "\n")
                             "No declarations")))))

(defun lean4-mcp--tool-sorries (_args reply)
  "Answer the sorries tool, calling REPLY with the text."
  (lean4-fold--index)
  (let* ((all (lean4-mcp--sorries (point-min) (point-max)))
         (shown (seq-take all lean4-mcp--max-sorries))
         (server (and all (lean4-mcp--server)))
         (file buffer-file-name)
         (titles
          (mapcar
           (lambda (pos)
             (let ((decl (plist-get (lean4-sticky-context pos) :declaration)))
               (format "## %d:%d%s" (line-number-at-pos pos)
                       (save-excursion (goto-char pos) (1+ (- pos (line-beginning-position))))
                       (if decl
                           (format " in %s %s" (lean4-sticky-cmd-keyword decl)
                                   (or (lean4-sticky-cmd-name decl) ""))
                         ""))))
           shown)))
    (lean4-mcp--collect
     shown
     (lambda (pos done) (lean4-mcp--goal-at server pos done))
     (lambda (goals)
       (funcall reply
                (string-join
                 (append
                  (list (format "%s: %d sorries%s" file (length all)
                                (if (length> all (length shown))
                                    (format ", the first %d shown" (length shown))
                                  "")))
                  (cl-mapcar (lambda (title goal) (concat title "\n" goal)) titles goals))
                 "\n\n"))))))

(defconst lean4-mcp--file-property
  '(:file (:type "string"
           :description "Absolute path of a .lean file. Default: the file the user is in."))
  "Schema of the argument all tools take.")

(defconst lean4-mcp--tools
  `(("goal" lean4-mcp--tool-goal
     "Show the Lean proof state (hypotheses and goals). Without a line, at the user's cursor: \
use that when they say \"this goal\" or \"here\". With a line, before and after that line's \
tactic. Lines and columns count from 1."
     (,@lean4-mcp--file-property
      :line (:type "integer" :minimum 1)
      :column (:type "integer" :minimum 1
               :description "Show the goal at this column of the line instead.")))
    ("diagnostics" lean4-mcp--tool-diagnostics
     "Wait for Lean to check the file, then list its errors and warnings with full messages. \
Use this after each edit instead of running lake build. Positions are line:column from 1."
     (,@lean4-mcp--file-property
      :severity (:type "string" :enum ["error" "warning" "info"]
                 :description "Least severity to list. Default: warning. \
Use info to see #eval output and \"Try this\" suggestions.")))
    ("statements" lean4-mcp--tool-statements
     "List what a Lean file states, with line numbers: every declaration without its proof, \
marking those that contain sorry. Read this rather than the whole file for an overview."
     ,lean4-mcp--file-property)
    ("sorries" lean4-mcp--tool-sorries
     "List every sorry in a Lean file with its position, declaration and goal."
     ,lean4-mcp--file-property))
  "The tools: (NAME FUNCTION DESCRIPTION PROPERTIES).
FUNCTION is called in the Lean buffer with the arguments, a plist, and
a function to call with the answer's text and whether it is an error.")

(defun lean4-mcp--tool-list ()
  "Return the tools as MCP describes them."
  (vconcat
   (mapcar (pcase-lambda (`(,name ,_ ,description ,properties))
             (list :name name :description description
                   :inputSchema (list :type "object" :properties properties)
                   :annotations (list :readOnlyHint t :openWorldHint :json-false)))
           lean4-mcp--tools)))

(defun lean4-mcp--call-tool (name args reply)
  "Run the tool NAME with ARGS; call REPLY once with its MCP result."
  (let* ((answered nil)
         (answer (lambda (text &optional error)
                   (unless answered
                     (setq answered t)
                     (funcall reply
                              (list :content (vector (list :type "text" :text text))
                                    :isError (if error t :json-false)))))))
    (condition-case err
        (let ((tool (or (assoc name lean4-mcp--tools) (error "No tool named %s" name))))
          (with-current-buffer (lean4-mcp--buffer (plist-get args :file))
            (save-excursion
              (save-restriction
                (widen)
                (let ((note (lean4-mcp--sync)))
                  (funcall (nth 1 tool) args
                           (lambda (text &optional error)
                             (funcall answer (if note (concat note "\n\n" text) text)
                                      error))))))))
      (error (funcall answer (error-message-string err) t)))))

;;;; MCP

(defconst lean4-mcp--versions '("2025-06-18" "2025-03-26")
  "The protocol versions spoken, newest first.")

(defun lean4-mcp--handle (message reply)
  "Handle MESSAGE, a JSON-RPC request; call REPLY once with the response.
For a notification, call it with nil."
  (let ((id (plist-get message :id))
        (method (plist-get message :method))
        (params (plist-get message :params)))
    (cl-flet ((result (value) (funcall reply (list :jsonrpc "2.0" :id id :result value)))
              (failure (code text)
                (funcall reply (list :jsonrpc "2.0" :id id
                                     :error (list :code code :message text)))))
      (cond
       ((not (stringp method)) (failure -32600 "Not a request"))
       ((null id) (funcall reply nil))
       (t
        (pcase method
          ("initialize"
           (result (list :protocolVersion
                         (let ((asked (plist-get params :protocolVersion)))
                           (if (member asked lean4-mcp--versions) asked
                             (car lean4-mcp--versions)))
                         :capabilities (list :tools (make-hash-table))
                         :serverInfo (list :name "lean4-mode" :version "1.0")
                         :instructions "Lean 4 as seen by the user's Emacs. After editing a \
.lean file, call diagnostics to check it. Do not change the statement of a theorem to make \
it provable unless asked to.")))
          ("ping" (result (make-hash-table)))
          ("tools/list" (result (list :tools (lean4-mcp--tool-list))))
          ("tools/call"
           (lean4-mcp--call-tool (plist-get params :name) (plist-get params :arguments)
                                 #'result))
          (_ (failure -32601 (format "No method %s" method)))))))))

;;;; HTTP

(defun lean4-mcp--respond (proc status &optional object)
  "Send a response with STATUS, and OBJECT as JSON if non-nil, on PROC."
  (when (process-live-p proc)
    (let ((body (if object
                    (encode-coding-string
                     (json-serialize object :null-object nil :false-object :json-false)
                     'utf-8)
                  "")))
      (process-send-string
       proc (concat "HTTP/1.1 " status "\r\n"
                    (if object "Content-Type: application/json\r\n" "")
                    "Content-Length: " (number-to-string (length body)) "\r\n\r\n"
                    body)))))

(defun lean4-mcp--authorized-p (headers)
  "Return non-nil if HEADERS carry the token and come from no web page."
  (and (not (assoc "origin" headers))
       (equal (cdr (assoc "authorization" headers))
              (concat "Bearer " (lean4-mcp--token)))))

(defun lean4-mcp--handle-http (proc request headers body)
  "Handle the HTTP REQUEST line with HEADERS and BODY on PROC."
  (pcase-let ((`(,method ,path) (split-string request " ")))
    (cond
     ((not (lean4-mcp--authorized-p headers)) (lean4-mcp--respond proc "401 Unauthorized"))
     ((not (equal path "/mcp")) (lean4-mcp--respond proc "404 Not Found"))
     ((not (equal method "POST")) (lean4-mcp--respond proc "405 Method Not Allowed"))
     (t
      (let ((message (condition-case nil
                         (json-parse-string (decode-coding-string body 'utf-8)
                                            :object-type 'plist :null-object nil
                                            :false-object :json-false)
                       (error nil))))
        (if (not (and (consp message) (keywordp (car message))))
            (lean4-mcp--respond proc "400 Bad Request")
          (lean4-mcp--handle message
                             (lambda (response)
                               (lean4-mcp--respond proc (if response "200 OK" "202 Accepted")
                                                   response)))))))))

(defun lean4-mcp--filter (proc string)
  "Collect the HTTP requests arriving on PROC in STRING and handle each."
  (let ((data (concat (process-get proc :data) string))
        (continue t))
    (while continue
      (setq continue nil)
      (if-let* ((header-end (string-search "\r\n\r\n" data)))
          (let* ((lines (split-string (substring data 0 header-end) "\r\n"))
                 (headers (delq nil
                                (mapcar (lambda (l)
                                          (when (string-match "\\`\\([^:]+\\):[ \t]*\\(.*\\)\\'" l)
                                            (cons (downcase (match-string 1 l))
                                                  (match-string 2 l))))
                                        (cdr lines))))
                 (length (string-to-number (or (cdr (assoc "content-length" headers)) "0")))
                 (beg (+ header-end 4))
                 (end (+ beg length)))
            (cond
             ((or (< length 0) (> length lean4-mcp--max-request)) (delete-process proc))
             ((>= (length data) end)
              (let ((body (substring data beg end)))
                (setq data (substring data end)
                      continue (process-live-p proc))
                (lean4-mcp--handle-http proc (car lines) headers body)))))
        (when (> (length data) lean4-mcp--max-request)
          (delete-process proc))))
    (process-put proc :data data)))

;;;; Commands

(defun lean4-mcp--listen (port)
  "Listen on PORT, or on any free one if it is t."
  (make-network-process :name "lean4-mcp" :server t :host "127.0.0.1"
                        :service port :family 'ipv4
                        :coding 'binary :noquery t
                        :filter #'lean4-mcp--filter))

(defun lean4-mcp-url ()
  "Return the URL of the MCP server."
  (format "http://127.0.0.1:%d/mcp"
          (if (process-live-p lean4-mcp--process)
              (process-contact lean4-mcp--process :service)
            lean4-mcp-port)))

;;;###autoload
(defun lean4-mcp-start ()
  "Start the MCP server, unless it is running.
If `lean4-mcp-port' is taken, usually by another Emacs, use a free one:
`lean4-claude' finds it there, other clients talk to that other Emacs."
  (interactive)
  (unless (process-live-p lean4-mcp--process)
    (lean4-mcp--token)
    (condition-case err
        (progn
          (setq lean4-mcp--process
                (condition-case nil
                    (lean4-mcp--listen lean4-mcp-port)
                  (file-error (lean4-mcp--listen t))))
          (add-hook 'window-selection-change-functions #'lean4-mcp--note-buffer)
          (add-hook 'window-buffer-change-functions #'lean4-mcp--note-buffer)
          (add-hook 'lean4-mode-hook #'lean4-mcp--setup-buffer)
          (dolist (buf (buffer-list))
            (when (lean4-mcp--lean-buffer-p buf)
              (with-current-buffer buf (lean4-mcp--setup-buffer)))))
      (file-error ; don't get in the way of `lean4-mode'
       (message "lean4-mcp: cannot listen: %s" (error-message-string err))))))

(defun lean4-mcp-stop ()
  "Stop the MCP server."
  (interactive)
  (when (process-live-p lean4-mcp--process)
    (delete-process lean4-mcp--process))
  (setq lean4-mcp--process nil)
  (remove-hook 'window-selection-change-functions #'lean4-mcp--note-buffer)
  (remove-hook 'window-buffer-change-functions #'lean4-mcp--note-buffer)
  (remove-hook 'lean4-mode-hook #'lean4-mcp--setup-buffer))

;;;###autoload
(defun lean4-mcp-setup ()
  "Start the MCP server and register it with Claude Code, for all projects.
It is added to your Claude Code settings as \"lean4\", replacing an
earlier registration."
  (interactive)
  (unless (executable-find "claude")
    (user-error "Claude Code (`claude') is not on PATH"))
  (lean4-mcp-start)
  (unless (and (process-live-p lean4-mcp--process)
               (eql (process-contact lean4-mcp--process :service) lean4-mcp-port))
    (user-error "Port %d is taken, perhaps by another Emacs" lean4-mcp-port))
  (call-process "claude" nil nil nil "mcp" "remove" "--scope" "user" "lean4")
  (with-temp-buffer
    (unless (eql 0 (call-process "claude" nil t nil "mcp" "add" "--scope" "user"
                                 "--transport" "http" "lean4" (lean4-mcp-url)
                                 "--header" (concat "Authorization: Bearer "
                                                    (lean4-mcp--token))))
      (error "Claude Code did not accept the server: %s" (string-trim (buffer-string)))))
  (message "Registered with Claude Code as \"lean4\"; restart running sessions%s"
           (if lean4-mcp "" ", and set `lean4-mcp' to t to start it with lean4-mode")))

(provide 'lean4-mcp)
;;; lean4-mcp.el ends here
