;;; lean4-claude.el --- Ask Claude about the Lean code at point -*- lexical-binding: t -*-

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

;; Commands that hand what is at point to Claude Code: prove this goal,
;; explain it in plain English, simplify this proof and so on.  They are
;; under C-c C-c in Lean buffers.
;;
;; The answers go to a chat buffer, one per project, where you can carry
;; on the conversation.  Claude runs as a subprocess of Emacs, connected
;; to the MCP server of `lean4-mcp', which is started when needed; there
;; is nothing to register.  It has Lean's goals and diagnostics and can
;; read, search and edit files, but has no shell.
;;
;; Each request says whether Claude may edit.  For those that only
;; explain, Claude Code itself refuses edits.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'lean4-info)
(require 'lean4-fold)
(require 'lean4-mcp)
(require 'lean4-sticky)

(defgroup lean4-claude nil
  "Asking Claude about Lean code."
  :group 'lean4)

(defcustom lean4-claude-program "claude"
  "The Claude Code program."
  :type 'string)

(defcustom lean4-claude-arguments nil
  "More arguments for Claude Code, such as (\"--model\" \"opus\")."
  :type '(repeat string))

(defconst lean4-claude--instructions
  "You are helping someone who is working on a Lean 4 file in Emacs. \
The lean4 tools show what Lean says about it: use them rather than guessing at goals, \
and there is no shell. Your replies appear in a narrow plain-text window beside the \
code: be brief, write mathematics in Unicode rather than LaTeX, avoid tables, and put Lean code \
in ```lean blocks. When you edit: change only what was asked, never weaken or \
alter a statement, never leave a new sorry, axiom or native_decide without saying so, \
and finish by checking diagnostics. If you cannot do it, put back what was there and say how far you got."
  "What Claude is told besides the request.")

(defface lean4-claude-request '((t :inherit font-lock-keyword-face :weight bold :extend t))
  "Face of your requests in the chat.")
(defface lean4-claude-activity '((t :inherit shadow))
  "Face of what Claude is doing.")
(defface lean4-claude-code '((t :inherit font-lock-constant-face))
  "Face of inline code.")

;;;; The chat buffer

(defvar-local lean4-claude--process nil "The Claude Code process.")
(defvar-local lean4-claude--busy nil "Non-nil while Claude is answering.")
(defvar-local lean4-claude--editing nil "Non-nil if Claude may edit in this turn.")
(defvar-local lean4-claude--queue nil "Requests waiting: (TITLE PROMPT EDIT), oldest first.")
(defvar-local lean4-claude--partial nil
  "Marker where the text being streamed starts, or nil.
That text is replaced by the formatted version when it is complete.")

(defvar lean4-claude-map
  (let ((map (make-sparse-keymap)))
    (define-key map "p" #'lean4-claude-prove)
    (define-key map "e" #'lean4-claude-explain)
    (define-key map "g" #'lean4-claude-explain-goal)
    (define-key map "h" #'lean4-claude-hint)
    (define-key map "s" #'lean4-claude-simplify)
    (define-key map "x" #'lean4-claude-fix)
    (define-key map "d" #'lean4-claude-document)
    (define-key map "a" #'lean4-claude-ask)
    (define-key map "c" #'lean4-claude-show)
    (define-key map "k" #'lean4-claude-stop)
    (define-key map "n" #'lean4-claude-new)
    map)
  "Keys of the Claude commands, a prefix map in Lean buffers and the chat.")
(fset 'lean4-claude-map lean4-claude-map)

(defvar lean4-claude-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") 'lean4-claude-map)
    (define-key map (kbd "C-c C-k") #'lean4-claude-stop)
    (define-key map (kbd "RET") #'lean4-claude-ask)
    (define-key map [remap evil-ret] #'lean4-claude-ask)
    (define-key map "a" #'lean4-claude-ask)
    map)
  "Keymap of the chat buffer.")

(define-derived-mode lean4-claude-mode special-mode "Claude"
  "Major mode for talking to Claude about a Lean project.
\\{lean4-claude-mode-map}"
  (setq-local word-wrap t
              truncate-lines nil
              mode-line-process '(lean4-claude--busy " working…"))
  (add-hook 'kill-buffer-hook #'lean4-claude--kill nil t))

(declare-function evil-set-initial-state "evil-core")
(with-eval-after-load 'evil
  (evil-set-initial-state 'lean4-claude-mode 'motion))

(defun lean4-claude--kill ()
  "End this chat's Claude process."
  (when lean4-claude--process
    (let ((process lean4-claude--process))
      (setq lean4-claude--process nil)
      (delete-process process))))

(defun lean4-claude--root (file)
  "Return the directory Claude works in for FILE: its project."
  (file-name-as-directory
   (expand-file-name
    (or (locate-dominating-file file "lean-toolchain")
        (locate-dominating-file file "lakefile.toml")
        (locate-dominating-file file "lakefile.lean")
        (file-name-directory file)))))

(defun lean4-claude--buffer ()
  "Return the chat buffer for the current Lean file, or the current one."
  (if (derived-mode-p 'lean4-claude-mode)
      (current-buffer)
    (let* ((root (with-current-buffer (lean4-mcp--current-buffer)
                   (lean4-claude--root buffer-file-name)))
           (chats (seq-filter (lambda (b)
                                (with-current-buffer b (derived-mode-p 'lean4-claude-mode)))
                              (buffer-list))))
      (or (seq-find (lambda (b) (equal (buffer-local-value 'default-directory b) root)) chats)
          (with-current-buffer
              (generate-new-buffer
               (format "*Claude: %s*" (file-name-nondirectory (directory-file-name root))))
            (lean4-claude-mode)
            (setq default-directory root)
            (current-buffer))))))

(defun lean4-claude--display (chat)
  "Show CHAT without selecting it: under another window, or else to the right."
  (let ((other (seq-find (lambda (w) (not (eq w (selected-window))))
                         (window-list nil 'no-minibuffer))))
    (or (get-buffer-window chat)
        (display-buffer chat `((display-buffer-in-direction display-buffer-pop-up-window)
                               (window . ,(or other (selected-window)))
                               (direction . ,(if other 'below 'right)))))))

(defun lean4-claude--insert (text &optional face)
  "Add TEXT, in FACE if non-nil, to the end of the chat.
While Claude edits, windows at the end stay there.  An explanation is
left where it starts, to be read from the top."
  (let ((inhibit-read-only t)
        (windows (and lean4-claude--editing
                      (seq-filter (lambda (w) (= (window-point w) (point-max)))
                                  (get-buffer-window-list nil nil t)))))
    (save-excursion
      (goto-char (point-max))
      (insert (if face (propertize text 'face face) text)))
    (dolist (w windows) (set-window-point w (point-max)))))

(defun lean4-claude--new-paragraph ()
  "Leave one empty line at the end of the chat."
  (unless (= (point-min) (point-max))
    (lean4-claude--insert
     (save-excursion
       (goto-char (point-max))
       (cond ((not (bolp)) "\n\n")
             ((eq (char-before (1- (point))) ?\n) "")
             (t "\n"))))))

(defun lean4-claude--format (text)
  "Return TEXT, in Markdown, as it should look in the chat."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let ((start (point)))
      (while (re-search-forward "^[ \t]*```\\(.*\\)\n" nil t)
        (let ((lang (string-trim (match-string 1)))
              ;; A marker: formatting what precedes it moves it.
              (fence (copy-marker (match-beginning 0))))
          (replace-match "")
          (lean4-claude--format-prose start fence)
          (goto-char fence)
          (let* ((found (re-search-forward "^[ \t]*```[ \t]*$" nil t))
                 (end (if found (match-beginning 0) (point-max))))
            (when found
              (delete-region end (min (point-max) (1+ (match-end 0)))))
            (let* ((code (buffer-substring fence end))
                   (shown (if (member (downcase lang) '("" "lean" "lean4"))
                              (lean4-info--fontify-string code)
                            (propertize code 'face 'lean4-claude-code))))
              (delete-region fence end)
              (goto-char fence)
              (insert (replace-regexp-in-string "^\\(.\\)" "  \\1" shown))
              (setq start (copy-marker (point)))))))
      (lean4-claude--format-prose start (point-max)))
    (buffer-string)))

(defun lean4-claude--format-prose (beg end)
  "Format headings, bold text and inline code from BEG to END."
  (save-excursion
    (save-restriction
      (narrow-to-region beg end)
      (cl-loop for (regexp . face) in
               '(("`\\([^`\n]+\\)`" . lean4-claude-code)
                 ("\\*\\*\\([^*\n]+\\)\\*\\*" . bold)
                 ("^#+ +\\(.*\\)$" . bold))
               do (goto-char (point-min))
               (while (re-search-forward regexp nil t)
                 ;; Not ** or # inside inline code.
                 (unless (text-property-any (match-beginning 0) (match-end 0)
                                            'lean4-claude-done t)
                   (let ((s (match-string 1)))
                     (replace-match
                      (if (eq face 'lean4-claude-code)
                          (propertize s 'face face 'lean4-claude-done t)
                        (propertize s 'face face))
                      t t))))))))

;;;; The process

(defun lean4-claude--program ()
  "Return the path of Claude Code."
  (or (executable-find lean4-claude-program)
      ;; Where its installer puts it, which a desktop session may not have
      ;; on PATH.
      (and (equal lean4-claude-program "claude")
           (let ((file (expand-file-name "~/.local/bin/claude")))
             (and (file-executable-p file) file)))
      (user-error "Claude Code (`%s') is not installed or not on PATH"
                  lean4-claude-program)))

(defun lean4-claude--start ()
  "Start Claude Code for the current chat buffer unless it is running."
  (unless (process-live-p lean4-claude--process)
    (let ((program (lean4-claude--program)))
      (lean4-mcp-start)
      (unless (process-live-p lean4-mcp--process)
        (user-error "The MCP server could not be started"))
      (let* ((process-environment
              ;; Not on the command line, which other users can see.
              (cons (concat "LEAN4_MCP_TOKEN=" (lean4-mcp--token)) process-environment))
             (config `(:mcpServers
                       (:lean4 (:type "http" :url ,(lean4-mcp-url)
                                :headers (:Authorization "Bearer ${LEAN4_MCP_TOKEN}"))))))
        (setq lean4-claude--busy nil
              lean4-claude--process
              (make-process
               :name "lean4-claude" :buffer (current-buffer) :noquery t
               :connection-type 'pipe :coding '(utf-8-unix . binary)
               :command `(,program "-p" "--input-format" "stream-json"
                                   "--output-format" "stream-json"
                                   "--verbose" "--include-partial-messages"
                                   "--mcp-config" ,(lean4-claude--json config)
                                   "--strict-mcp-config"
                                   "--tools" "Read,Edit,Grep,Glob"
                                   "--allowedTools" "mcp__lean4,Read,Grep,Glob"
                                   "--permission-mode" "default"
                                   "--append-system-prompt" ,lean4-claude--instructions
                                   ,@lean4-claude-arguments)
               :filter #'lean4-claude--filter
               :sentinel #'lean4-claude--sentinel))))))

(defun lean4-claude--json (object)
  "Return OBJECT as JSON, encoded."
  (let ((json (json-serialize object)))
    (if (multibyte-string-p json) (encode-coding-string json 'utf-8) json)))

(defun lean4-claude--write (object)
  "Send OBJECT to this chat's Claude."
  (process-send-string lean4-claude--process (concat (lean4-claude--json object) "\n")))

(defun lean4-claude--control (&rest request)
  "Send the control REQUEST to this chat's Claude."
  (lean4-claude--write (list :type "control_request"
                             :request_id (format "emacs-%d" (random most-positive-fixnum))
                             :request request)))

(defun lean4-claude--filter (process string)
  "Handle the complete lines of PROCESS's output, of which STRING is the next part."
  (when (buffer-live-p (process-buffer process))
    (let ((chunks (cons string (process-get process 'chunks))))
      (if (not (string-search "\n" string))
          (process-put process 'chunks chunks)
        (let ((lines (split-string (apply #'concat (nreverse chunks)) "\n")))
          (process-put process 'chunks (last lines))
          (dolist (line (butlast lines))
            (when (and (buffer-live-p (process-buffer process))
                       (not (string-blank-p line)))
              (with-current-buffer (process-buffer process)
                (let ((event (ignore-errors
                               (json-parse-string line :object-type 'plist
                                                  :null-object nil :false-object nil))))
                  (if (and (consp event) (plist-get event :type))
                      (with-demoted-errors "lean4-claude: %S"
                        (lean4-claude--handle event))
                    ;; Errors at startup are plain text.
                    (lean4-claude--insert (concat line "\n") 'error)))))))))))

(defun lean4-claude--sentinel (process _event)
  "Tell the chat if PROCESS ended by itself."
  (when (and (memq (process-status process) '(exit signal))
             (buffer-live-p (process-buffer process)))
    (with-current-buffer (process-buffer process)
      (when (eq process lean4-claude--process)
        (setq lean4-claude--process nil lean4-claude--queue nil lean4-claude--partial nil)
        (lean4-claude--new-paragraph)
        (lean4-claude--insert "Claude Code has ended; the next request starts a new conversation.\n"
                              'error)
        (lean4-claude--set-busy nil)))))

(defun lean4-claude--set-busy (busy)
  "Note whether Claude is BUSY."
  (setq lean4-claude--busy busy)
  (force-mode-line-update t))

(defun lean4-claude--activity (tool)
  "Return a description of the use of TOOL, an event."
  (let* ((input (plist-get tool :input))
         (name (string-remove-prefix "mcp__lean4__" (plist-get tool :name)))
         (file (or (plist-get input :file_path) (plist-get input :file) (plist-get input :path)))
         (line (plist-get input :line)))
    (string-join
     (delq nil (list name
                     (and (stringp file) (file-name-nondirectory (directory-file-name file)))
                     (and line (format "line %s" line))
                     (plist-get input :pattern)))
     " ")))

(defun lean4-claude--drop-partial ()
  "Delete the text streamed so far."
  (when lean4-claude--partial
    (let ((inhibit-read-only t))
      (delete-region lean4-claude--partial (point-max)))
    (setq lean4-claude--partial nil)))

(defun lean4-claude--handle (event)
  "Show EVENT, a message from Claude Code, in the chat."
  (pcase (plist-get event :type)
    ((guard (plist-get event :parent_tool_use_id)))
    ("stream_event"
     (let* ((delta (plist-get (plist-get event :event) :delta))
            (text (and (equal (plist-get delta :type) "text_delta") (plist-get delta :text))))
       (when text
         (unless lean4-claude--partial
           (lean4-claude--new-paragraph)
           (setq lean4-claude--partial (copy-marker (point-max))))
         (lean4-claude--insert text))))
    ("assistant"
     (seq-doseq (part (plist-get (plist-get event :message) :content))
       (pcase (plist-get part :type)
         ("text"
          (lean4-claude--drop-partial)
          (lean4-claude--new-paragraph)
          (lean4-claude--insert
           (concat (string-trim (lean4-claude--format (plist-get part :text))) "\n")))
         ("tool_use"
          (lean4-claude--drop-partial)
          (unless (save-excursion (goto-char (point-max)) (forward-line -1) (looking-at-p "· "))
            (lean4-claude--new-paragraph))
          (lean4-claude--insert (format "· %s\n" (lean4-claude--activity part))
                                'lean4-claude-activity)))))
    ("user"
     ;; The result of a tool, which may have edited a file.
     (when lean4-claude--editing (lean4-claude--update-buffers)))
    ("result"
     (setq lean4-claude--partial nil)
     (when lean4-claude--editing (lean4-claude--update-buffers))
     (let ((stopped (eq lean4-claude--busy 'stopping)))
       (cond
        (stopped
         (lean4-claude--new-paragraph)
         (lean4-claude--insert "Stopped.\n" 'lean4-claude-activity))
        ((plist-get event :is_error)
         (lean4-claude--new-paragraph)
         (lean4-claude--insert
          (format "%s\n" (or (plist-get event :result) (plist-get event :subtype))) 'error)))
       (lean4-claude--set-busy nil)
       (if lean4-claude--queue
           (apply #'lean4-claude--send (pop lean4-claude--queue))
         (unless stopped
           (message "Claude has answered in %s" (buffer-name))))))))

(defun lean4-claude--update-buffers ()
  "Bring edits made on disk into this project's Lean buffers at once."
  (let ((root default-directory))
    (dolist (buf (buffer-list))
      (when (lean4-mcp--lean-buffer-p buf)
        (with-current-buffer buf
          (when (string-prefix-p root (expand-file-name buffer-file-name))
            (lean4-mcp--sync)))))))

(defun lean4-claude--send (title prompt edit)
  "Send PROMPT to this chat's Claude, shown as TITLE.
Claude may edit files only if EDIT is non-nil.  If Claude is busy the
request waits."
  (lean4-claude--start)
  (if lean4-claude--busy
      (progn
        (setq lean4-claude--queue (append lean4-claude--queue (list (list title prompt edit))))
        (message "Claude will do this next"))
    (lean4-claude--new-paragraph)
    (let ((start (point-max)))
      (setq lean4-claude--editing edit)
      (lean4-claude--insert (concat title "\n") 'lean4-claude-request)
      (dolist (w (get-buffer-window-list nil nil t))
        (if edit
            (set-window-point w (point-max))
          (set-window-point w start)
          (set-window-start w start))))
    (lean4-claude--control :subtype "set_permission_mode"
                           :mode (if edit "acceptEdits" "default"))
    (lean4-claude--write `(:type "user" :message (:role "user" :content ,prompt)))
    (lean4-claude--set-busy t)))

;;;; Saying what is at point

(defun lean4-claude--declaration ()
  "Return the declaration at point, or nil."
  (lean4-fold--index)
  (plist-get (lean4-sticky-context (point)) :declaration))

(defun lean4-claude--describe (decl)
  "Return the name of DECL for people."
  (string-trim (format "%s %s" (lean4-sticky-cmd-keyword decl)
                       (or (lean4-sticky-cmd-name decl) ""))))

(defun lean4-claude--place (decl)
  "Return a description of point, in DECL if non-nil, for Claude."
  (format "\n\nFile: %s\nCursor: line %d, column %d%s%s"
          buffer-file-name (line-number-at-pos)
          (1+ (- (point) (line-beginning-position)))
          (if decl
              (format ", in %s (lines %d-%d)" (lean4-claude--describe decl)
                      (line-number-at-pos (lean4-sticky-cmd-start decl))
                      (line-number-at-pos (max (point-min) (1- (lean4-sticky-cmd-end decl)))))
            "")
          (if (use-region-p)
              (format "\nSelected (lines %d-%d):\n%s"
                      (line-number-at-pos (region-beginning))
                      (line-number-at-pos (region-end))
                      (buffer-substring-no-properties (region-beginning) (region-end)))
            "")))

(defun lean4-claude-request (title prompt &optional edit need)
  "Ask Claude PROMPT about the place at point in the current Lean file.
TITLE is what the chat shows, with %s standing for what is at point.
Claude may edit files only if EDIT is non-nil.  NEED is `declaration'
if there has to be one at point.  Use this for commands of your own."
  (let ((buffer (lean4-mcp--current-buffer)))
    (with-current-buffer buffer
      (save-excursion
        (when-let* ((window (get-buffer-window buffer t)))
          (goto-char (window-point window)))
        (save-restriction
          (widen)
          (let* ((decl (lean4-claude--declaration))
                 (what (cond ((use-region-p) "the selection")
                             (decl (lean4-claude--describe decl))
                             (t (format "line %d" (line-number-at-pos))))))
            (when (and (eq need 'declaration) (not decl))
              (user-error "Point is not in a declaration"))
            ;; Claude reads and edits the file, not the buffer.
            (when (buffer-modified-p) (save-buffer))
            (let ((text (concat prompt (lean4-claude--place decl)
                                (if edit "" "\n\nDon't edit any file for this.")))
                  (chat (lean4-claude--buffer)))
              (with-current-buffer chat (lean4-claude--start))
              (lean4-claude--display chat)
              (with-current-buffer chat
                (lean4-claude--send (format title what) text edit)))))))))

;;;; Commands

(defun lean4-claude-prove ()
  "Have Claude prove the goal at point, or fill in the `sorry' there."
  (interactive)
  (lean4-claude-request
   "Prove the goal in %s"
   "Prove the goal at the cursor. If the cursor is on a sorry, replace that one; \
otherwise the sorry or unfinished step nearest the cursor in this declaration. Leave other sorries \
alone. Then say in a sentence or two how the proof goes."
   t))

(defun lean4-claude-explain ()
  "Have Claude explain the declaration at point, or the region, in plain English."
  (interactive)
  (lean4-claude-request
   "Explain %s in plain English"
   "Explain this in plain English (the selection if there is one, else the \
declaration at the cursor), as you would to a mathematician who doesn't know Lean. First what it says, \
without Lean notation. Then, if it has a proof, the idea of the proof and its main steps; \
don't go tactic by tactic."))

(defun lean4-claude-explain-goal ()
  "Have Claude say in plain English what is left to prove at point."
  (interactive)
  (lean4-claude-request
   "Explain the goal in %s"
   "Get the goal at the cursor and say in plain English what we know and what is \
left to show, and why it should be true (or that it looks false, if so). Don't prove it."))

(defun lean4-claude-hint ()
  "Have Claude give a hint for the goal at point without giving it away."
  (interactive)
  (lean4-claude-request
   "Give me a hint for %s"
   "Give me a hint for the goal at the cursor: one nudge towards the next step, such as \
an idea or the name of a useful lemma or tactic. I want to prove it myself, so don't show the proof. If \
I ask again, be a bit more specific."))

(defun lean4-claude-simplify ()
  "Have Claude simplify the proof of the declaration at point."
  (interactive)
  (lean4-claude-request
   "Simplify the proof of %s"
   "Simplify the proof of the declaration at the cursor: shorter and easier to read, \
using library lemmas where they fit, but not golfed into something obscure. Keep the statement \
exactly. Leave it alone if it is already good. Then say briefly what changed."
   t 'declaration))

(defun lean4-claude-fix ()
  "Have Claude fix the errors in the declaration at point."
  (interactive)
  (lean4-claude-request
   "Fix the errors in %s"
   "Fix Lean's errors at the cursor, or else in the declaration there. If the mistake is in \
a statement rather than a proof, explain it and suggest a correction instead of changing it. \
Then say what was wrong."
   t))

(defun lean4-claude-document ()
  "Have Claude write a docstring for the declaration at point."
  (interactive)
  (lean4-claude-request
   "Document %s"
   "Write or improve the docstring of the declaration at the cursor, in Mathlib's style: \
what it says in words, in a sentence or two, not how it is proved. Change nothing else."
   t 'declaration))

(defun lean4-claude-ask (question)
  "Ask Claude QUESTION about the place at point.
Claude may edit the file if you ask for that."
  (interactive (list (read-string "Ask Claude: ")))
  (when (string-blank-p question) (user-error "Nothing to ask"))
  (lean4-claude-request
   (string-replace "%" "%%" question)
   (concat question "\n\n(Edit files only if that asks you to change something.)")
   t))

(defun lean4-claude-show ()
  "Show the conversation with Claude and go there."
  (interactive)
  (select-window (lean4-claude--display (lean4-claude--buffer))))

(defun lean4-claude-stop ()
  "Stop what Claude is doing, and forget requests that are waiting."
  (interactive)
  (with-current-buffer (lean4-claude--buffer)
    (setq lean4-claude--queue nil)
    (if (not (and lean4-claude--busy (process-live-p lean4-claude--process)))
        (message "Claude is not working on anything")
      (lean4-claude--control :subtype "interrupt")
      (lean4-claude--set-busy 'stopping))))

(defun lean4-claude-new ()
  "Start a new conversation, forgetting the current one."
  (interactive)
  (with-current-buffer (lean4-claude--buffer)
    (lean4-claude--kill)
    (setq lean4-claude--queue nil lean4-claude--partial nil)
    (lean4-claude--set-busy nil)
    (let ((inhibit-read-only t)) (erase-buffer))))

(provide 'lean4-claude)
;;; lean4-claude.el ends here
