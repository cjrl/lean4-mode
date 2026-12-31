;;; lean4-infoview.el --- The real Lean infoview, hosted by Emacs -*- lexical-binding: t -*-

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

;; `lean4-infoview-open' shows the infoview the VS Code extension uses
;; (the @leanprover/infoview package): recursive hovers, goal diffs and
;; filters, the trace explorer, interactive messages, "Try this", user
;; widgets (ProofWidgets, #html, ...).
;;
;; The infoview is a web page.  It talks to its host editor through a
;; small API (`EditorApi' / `InfoviewApi' in @leanprover/infoview-api).
;; Emacs implements that API: it serves the page from a local HTTP
;; server, receives the page's calls as POST requests, and sends
;; replies, notifications and calls into the page as Server-Sent Events.
;; Requests from the infoview go to the Lean server through Eglot's
;; connection, and notifications in both directions are duplicated to
;; the page.
;;
;; The page is shown in an xwidget buffer when Emacs has xwidgets, and
;; otherwise in a browser window (Chrome/Chromium "app" windows look
;; best).  See `lean4-infoview-display'.
;;
;; The infoview package is downloaded from the npm registry on first
;; use, after asking (or by `lean4-infoview-install'), pinned to
;; `lean4-infoview-package-version' and checked against
;; `lean4-infoview-package-integrity'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'eglot)
(require 'jsonrpc)
(require 'url)
(require 'xref)
(require 'lean4-settings)
(require 'lean4-util)

(declare-function lean4--lean-server-p "lean4-mode")
(declare-function lean4-refresh-file-dependencies "lean4-mode")
(declare-function lean4-adopt-file "lean4-mode")
(declare-function xwidget-webkit-browse-url "xwidget")
(declare-function xwidget-webkit-execute-script "xwidget")
(declare-function xwidget-webkit-current-session "xwidget")
(declare-function xwidget-webkit-goto-url "xwidget")
(defvar lean4-fringe-data)
(defvar lean4-markers--raw)
(defvar lean4-markers--version)
(defvar xwidget-webkit-last-session-buffer)
(defvar text-scale-mode-step)
(defvar text-scale-mode-amount)

(defgroup lean4-infoview nil
  "The Lean infoview, as in VS Code, hosted by Emacs."
  :group 'lean4)

(defcustom lean4-infoview-display 'auto
  "Where `lean4-infoview-open' shows the infoview.
`auto' uses an xwidget buffer if Emacs was built with xwidgets, and a
browser window otherwise.  `xwidget' and `browser' force one of them;
`none' only starts the server (open the URL yourself)."
  :type '(choice (const auto) (const xwidget) (const browser) (const none)))

(defcustom lean4-infoview-browser-program nil
  "Browser used to show the infoview, or nil to pick one.
Chromium-based browsers are started with --app=URL, which gives a
plain window without tabs or address bar.  Other browsers get the URL
as their argument."
  :type '(choice (const :tag "Automatic" nil) string))

(defcustom lean4-infoview-directory (locate-user-emacs-file "lean4-infoview/")
  "Directory for the downloaded infoview package and browser profile."
  :type 'directory)

(defcustom lean4-infoview-package-version "0.15.0"
  "Version of the @leanprover/infoview npm package to use."
  :type 'string)

(defcustom lean4-infoview-package-integrity
  "sha512-/WxSohVVK87yS1qx7Y4RL5q6SrMLqMsmxeO2I8YLLLLP6L/3sA5XgSuzr9rRf3HvSOR9mbazEIRZq8G3UVsgfA=="
  "Subresource integrity of the package tarball (as in the npm registry).
When changing `lean4-infoview-package-version', set this to the new
version's `dist.integrity' (shown by \"npm view @leanprover/infoview@VERSION\"),
or to nil to skip the check."
  :type '(choice string (const nil)))

(defvar lean4-infoview-debug nil
  "When non-nil, log the messages between Emacs and the infoview page.")

(defun lean4-infoview--log (format-string &rest args)
  "Log FORMAT-STRING with ARGS when `lean4-infoview-debug' is on."
  (when lean4-infoview-debug
    (let ((text (apply #'format format-string args)))
      (message "lean4-infoview: %s" (truncate-string-to-width text 300)))))

(defcustom lean4-infoview-cursor 'text
  "How you move around the infoview from the keyboard.
`text': a cursor moves over the text by character, word and line, as in
any buffer, with search and selection; K or RET shows the type of the
term under it.  `term': the cursor jumps from term to term.
`lean4-infoview-toggle-cursor' switches between them."
  :type '(choice (const :tag "Text cursor, as in a buffer" text)
                 (const :tag "Jump between terms" term)))

(defcustom lean4-infoview-cursor-delay 0.05
  "Seconds of idle time before the infoview follows point."
  :type 'number)

;;;; Installing the infoview package

(defun lean4-infoview--package-dir ()
  "Return the directory of the unpacked infoview package."
  (expand-file-name (concat "package-" lean4-infoview-package-version "/")
                    lean4-infoview-directory))

(defun lean4-infoview--dist-dir ()
  "Return the dist/ directory of the infoview package."
  (expand-file-name "dist/" (lean4-infoview--package-dir)))

(defun lean4-infoview-installed-p ()
  "Return non-nil if the pinned infoview package is installed."
  (file-exists-p (expand-file-name "loader.production.min.js" (lean4-infoview--dist-dir))))

(defun lean4-infoview--integrity (file)
  "Return the sha512 subresource integrity string of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (concat "sha512-" (base64-encode-string
                       (secure-hash 'sha512 (current-buffer) nil nil t)
                       t))))

(defun lean4-infoview-install (&optional force)
  "Download and unpack the pinned @leanprover/infoview package.
With FORCE (interactively, a prefix argument), reinstall it."
  (interactive "P")
  (when (or force (not (lean4-infoview-installed-p)))
    (let* ((version lean4-infoview-package-version)
           (url (format "https://registry.npmjs.org/@leanprover/infoview/-/infoview-%s.tgz"
                        version))
           (dir (lean4-infoview--package-dir))
           (tarball (make-temp-file "lean4-infoview-" nil ".tgz")))
      (unwind-protect
          (progn
            (message "Downloading %s..." url)
            (url-copy-file url tarball t)
            (when lean4-infoview-package-integrity
              (let ((actual (lean4-infoview--integrity tarball)))
                (unless (equal actual lean4-infoview-package-integrity)
                  (error "Infoview package checksum mismatch: expected %s, got %s"
                         lean4-infoview-package-integrity actual))))
            (when (file-directory-p dir) (delete-directory dir t))
            (make-directory dir t)
            (unless (zerop (call-process "tar" nil nil nil "-xzf" tarball
                                         "-C" dir "--strip-components=1"))
              (error "Could not unpack %s" tarball))
            (message "Installed @leanprover/infoview %s in %s" version dir))
        (delete-file tarball))))
  (lean4-infoview--dist-dir))

(defvar lean4-infoview--declined nil
  "The package version whose download the user declined in this session.")

(defun lean4-infoview--ensure-installed (&optional ask-again)
  "Return non-nil if the infoview package is installed, offering to download it.
After a no, don't ask again in this session unless ASK-AGAIN, so that
opening the infoview from a hook doesn't ask for every file."
  (cond
   ((lean4-infoview-installed-p))
   ((and (or ask-again
             (not (equal lean4-infoview--declined lean4-infoview-package-version)))
         (progn
           ;; Set first, so that quitting the question counts as a no.
           (setq lean4-infoview--declined lean4-infoview-package-version)
           (y-or-n-p (format "Download the Lean infoview (@leanprover/infoview %s) from npmjs.org? "
                             lean4-infoview-package-version))))
    (setq lean4-infoview--declined nil)
    (lean4-infoview-install)
    t)
   (t
    (message "The Lean infoview is not installed; %s downloads it"
             (substitute-command-keys "\\[lean4-infoview-install]"))
    nil)))

;;;; State

(defvar lean4-infoview--server nil
  "The listening network process, or nil.")

(defvar lean4-infoview--clients (make-hash-table :test #'equal)
  "Map from page id to its state, a plist:
:events (the Server-Sent Events connection), :ready, :server-subs and
:client-subs (subscribed notification methods), :sessions (RPC
session ids).")

(defvar lean4-infoview--last-buffer nil
  "The Lean buffer whose cursor the infoview follows.")

(defvar lean4-infoview--last-location nil
  "The last location sent to the infoview, to skip duplicates.")

(defvar lean4-infoview--cursor-timer nil)

(defvar lean4-infoview--sessions (make-hash-table :test #'equal)
  "Map from RPC session id to (SERVER URI CLIENT-ID).")

(defvar lean4-infoview--keepalive-timer nil)

(defvar lean4-infoview--persistent-state (make-hash-table :test #'equal)
  "Persistent state of the infoview, keyed by \"CONTAINER/KEY\".")

(defvar lean4-infoview--config nil
  "The infoview configuration (a plist), or nil for the defaults.")

(defvar lean4-infoview--xwidget-buffer nil
  "The xwidget buffer showing the infoview, if any.")

(defvar lean4-infoview--browser nil
  "The browser process showing the infoview, if we started one.")

(defun lean4-infoview-url ()
  "Return the URL of the running infoview server, or nil."
  (when (process-live-p lean4-infoview--server)
    (format "http://127.0.0.1:%d/" (process-contact lean4-infoview--server :service))))

;;;; JSON

(defun lean4-infoview--json-encode (object)
  "Encode OBJECT (plists, hash tables, vectors) as a JSON string.
Interactive goals nest deeply: each application in a term adds a few
levels, so `n + n + ... + n' with a dozen terms is already too deep for
`json-serialize' (it stops at 50 levels).  Such objects are encoded by
`lean4-infoview--json-encode-deep' instead."
  (condition-case nil
      (json-serialize object :null-object nil :false-object :json-false)
    (error (lean4-infoview--json-encode-deep object))))

(defun lean4-infoview--json-encode-deep (object)
  "Encode OBJECT as JSON however deeply it nests, as `json-serialize' would.
Objects and arrays are written here, with a stack of their own rather
than by recursion, which would only go a few hundred levels deeper;
everything else is written by `json-serialize'.  Like it, return UTF-8
bytes (Emacs 31 may return text instead)."
  (let ((todo (list object))          ; values, and strings to emit as they are
        (out nil))
    (cl-flet ((scalar (x)
                ;; Inside an array: Emacs 29 serializes only those.
                (let ((json (json-serialize (vector x) :null-object nil
                                            :false-object :json-false)))
                  (substring (if (multibyte-string-p json) json
                               (decode-coding-string json 'utf-8))
                             1 -1)))
              (members (pairs)
                ;; What to do for the object with PAIRS ((KEY . VALUE) ...).
                (let ((items nil) (first t))
                  (dolist (p pairs)
                    (let ((k (car p)))
                      (push (propertize (concat (if first "" ",")
                                                (lean4-infoview--json-encode-deep
                                                 (cond ((keywordp k) (substring (symbol-name k) 1))
                                                       ((symbolp k) (symbol-name k))
                                                       (t k)))
                                                ":")
                                        'lean4-json t)
                            items)
                      (push (cdr p) items)
                      (setq first nil)))
                  (append (list (propertize "{" 'lean4-json t))
                          (nreverse items)
                          (list (propertize "}" 'lean4-json t))))))
      (while todo
        (let ((x (pop todo)))
          (cond
           ((and (stringp x) (get-text-property 0 'lean4-json x))
            (push (substring-no-properties x) out))
           ((vectorp x)
            (let ((items nil) (first t))
              (seq-doseq (e x)
                (unless first (push (propertize "," 'lean4-json t) items))
                (push e items)
                (setq first nil))
              (setq todo (append (list (propertize "[" 'lean4-json t))
                                 (nreverse items)
                                 (list (propertize "]" 'lean4-json t))
                                 todo))))
           ((hash-table-p x)
            (let (pairs)
              (maphash (lambda (k v) (push (cons k v) pairs)) x)
              (setq todo (append (members (nreverse pairs)) todo))))
           ;; An alist, or else a plist.
           ((and (consp x) (consp (car x)))
            (setq todo (append (members x) todo)))
           ((consp x)
            (setq todo (append (members (cl-loop for (k v) on x by #'cddr collect (cons k v)))
                               todo)))
           (t (push (scalar x) out))))))
    (let ((json (apply #'concat (nreverse out))))
      (if (multibyte-string-p (json-serialize ["é"]))
          json
        (encode-coding-string json 'utf-8)))))

(defun lean4-infoview--json-decode (string &optional object-type)
  "Decode the JSON STRING with OBJECT-TYPE `plist' (default) or `hash-table'.
JSON null becomes nil and false becomes :json-false, as in jsonrpc."
  (json-parse-string string :object-type (or object-type 'plist)
                     :array-type 'array :null-object nil :false-object :json-false))

;;;; Talking to pages

(defun lean4-infoview--client (id)
  "Return the state plist of the page with ID."
  (gethash id lean4-infoview--clients))

(defun lean4-infoview--client-put (id prop value)
  "Set PROP of the page with ID to VALUE."
  (puthash id (plist-put (lean4-infoview--client id) prop value)
           lean4-infoview--clients))

(defun lean4-infoview--send (id message)
  "Send MESSAGE (a plist) to the page with ID."
  (lean4-infoview--log "-> %s %s %s" id (plist-get message :type)
                       (or (plist-get message :method) (plist-get message :id)))
  (when-let* ((proc (plist-get (lean4-infoview--client id) :events)))
    (when (process-live-p proc)
      (process-send-string
       proc (concat "data: "
                    (encode-coding-string (lean4-infoview--json-encode message) 'utf-8)
                    "\n\n")))))

(defun lean4-infoview--ready-clients ()
  "Return the ids of the pages that finished loading."
  (let (ids)
    (maphash (lambda (id state) (when (plist-get state :ready) (push id ids)))
             lean4-infoview--clients)
    ids))

(defun lean4-infoview--call (id method &rest args)
  "Call the page's InfoviewApi METHOD with ARGS on the page with ID."
  (lean4-infoview--send id (list :type "call" :method method :args (vconcat args))))

(defun lean4-infoview--broadcast (method &rest args)
  "Call InfoviewApi METHOD with ARGS on every ready page."
  (dolist (id (lean4-infoview--ready-clients))
    (apply #'lean4-infoview--call id method args)))

(defun lean4-infoview-eval (code)
  "Evaluate the JavaScript CODE in every ready infoview page."
  (dolist (id (lean4-infoview--ready-clients))
    (lean4-infoview--send id (list :type "eval" :code code))))

(defun lean4-infoview--reply (id call-id &optional result error)
  "Answer the call CALL-ID from the page ID with RESULT or ERROR."
  (when call-id
    (lean4-infoview--send id (if error
                                 (list :type "reply" :id call-id :error error)
                               (list :type "reply" :id call-id :result result)))))

;;;; HTTP

(defun lean4-infoview--respond (proc status content-type body)
  "Send an HTTP response with STATUS, CONTENT-TYPE and BODY on PROC.
The connection stays open for further requests (HTTP/1.1 keep-alive):
browsers may send more than one request on a connection, and a
request sent on a connection we had closed would be lost."
  (let ((body (if (multibyte-string-p body) (encode-coding-string body 'utf-8) body)))
    (when (process-live-p proc)
      (process-send-string
       proc (concat "HTTP/1.1 " status "\r\n"
                    "Content-Type: " content-type "\r\n"
                    "Content-Length: " (number-to-string (length body)) "\r\n"
                    "Cache-Control: no-cache\r\n"
                    "Connection: keep-alive\r\n\r\n"
                    body)))))

(defconst lean4-infoview--content-types
  '(("js" . "text/javascript; charset=utf-8")
    ("css" . "text/css; charset=utf-8")
    ("ttf" . "font/ttf")
    ("html" . "text/html; charset=utf-8")
    ("map" . "application/json"))
  "Content types by file extension.")

(defun lean4-infoview--serve-file (proc dir relative)
  "Send the file RELATIVE under DIR on PROC, or 404."
  (let* ((root (file-name-as-directory (expand-file-name dir)))
         (file (expand-file-name relative root)))
    (if (and (string-prefix-p root file) (file-regular-p file))
        (lean4-infoview--respond
         proc "200 OK"
         (or (cdr (assoc (file-name-extension file) lean4-infoview--content-types))
             "application/octet-stream")
         (with-temp-buffer
           (set-buffer-multibyte nil)
           (insert-file-contents-literally file)
           (buffer-string)))
      (lean4-infoview--respond proc "404 Not Found" "text/plain" "not found"))))

(defun lean4-infoview--data-dir ()
  "Return the directory with the infoview host files of this package."
  (expand-file-name "data/infoview/"
                    (file-name-directory (or (locate-library "lean4-infoview")
                                             load-file-name buffer-file-name))))

(defun lean4-infoview--filter (proc string)
  "Collect HTTP requests arriving on PROC in STRING and handle each.
A connection can carry several requests, possibly arriving together."
  (unless (process-get proc :client)     ; an event stream: nothing to read
    (let ((data (concat (or (process-get proc :data) "") string))
          (continue t))
      (while continue
        (setq continue nil)
        (when-let* ((header-end (string-search "\r\n\r\n" data)))
          (let* ((lines (split-string (substring data 0 header-end) "\r\n"))
                 (request (split-string (car lines) " "))
                 (headers (mapcar (lambda (l)
                                    (when (string-match "\\`\\([^:]+\\): *\\(.*\\)\\'" l)
                                      (cons (downcase (match-string 1 l)) (match-string 2 l))))
                                  (cdr lines)))
                 (length (string-to-number (or (cdr (assoc "content-length" headers)) "0")))
                 (body-start (+ header-end 4))
                 (body-end (+ body-start length)))
            (when (>= (length data) body-end)
              (let ((body (decode-coding-string (substring data body-start body-end) 'utf-8)))
                (setq data (substring data body-end)
                      continue (> (length data) 0))
                (process-put proc :data data)
                (lean4-infoview--handle-request proc (nth 0 request) (nth 1 request) body))))))
      (process-put proc :data (if (process-get proc :client) nil data)))))

(defun lean4-infoview--handle-request (proc method target body)
  "Handle the HTTP request METHOD TARGET with BODY on PROC."
  (let* ((path (car (split-string target "?")))
         (query (cadr (split-string target "?"))))
    (pcase (cons method path)
      (`("GET" . "/")
       (lean4-infoview--respond proc "200 OK" "text/html; charset=utf-8"
                                (lean4-infoview--page)))
      (`("GET" . "/events")
       (let ((id (and query (string-match "client=\\([^&]+\\)" query)
                      (match-string 1 query))))
         (lean4-infoview--log "events stream opened by %s" id)
         (process-send-string
          proc (concat "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                       "Cache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n"
                       ": connected\n\n"))
         (process-put proc :client id)
         (lean4-infoview--client-put id :events proc)))
      (`("POST" . "/api")
       (lean4-infoview--respond proc "204 No Content" "text/plain" "")
       (lean4-infoview--handle-call body))
      (`("GET" . ,(and file (pred (string-prefix-p "/dist/"))))
       (lean4-infoview--serve-file proc (lean4-infoview--dist-dir)
                                   (url-unhex-string (substring file 6))))
      (`("GET" . ,(and file (pred (string-prefix-p "/host/"))))
       (lean4-infoview--serve-file proc (lean4-infoview--data-dir)
                                   (url-unhex-string (substring file 6))))
      (_ (lean4-infoview--respond proc "404 Not Found" "text/plain" "not found")))))

(defun lean4-infoview--sentinel (proc _event)
  "Forget the page whose event stream PROC closed."
  (unless (process-live-p proc)
    (when-let* ((id (process-get proc :client))
                (state (lean4-infoview--client id)))
      (when (eq (plist-get state :events) proc)
        (lean4-infoview--forget-client id)))))

(defun lean4-infoview--forget-client (id)
  "Forget the page ID and close its RPC sessions."
  (maphash (lambda (session entry)
             (when (equal (nth 2 entry) id)
               (remhash session lean4-infoview--sessions)))
           lean4-infoview--sessions)
  (remhash id lean4-infoview--clients))

;;;; The page

(defun lean4-infoview--color (face attribute fallback)
  "Return the color of FACE's ATTRIBUTE as a CSS color, or FALLBACK."
  (let ((color (ignore-errors (face-attribute face attribute nil t))))
    (if (and (stringp color) (not (string-prefix-p "unspecified" color))
             (color-values color))
        (apply #'format "#%02x%02x%02x"
               (mapcar (lambda (c) (/ c 256)) (color-values color)))
      fallback)))

(defun lean4-infoview--text-scale ()
  "Return how much the infoview's buffer is scaled by `text-scale-adjust'."
  (if-let* ((buf (lean4-infoview-xwidget-buffer)))
      (with-current-buffer buf
        (if (bound-and-true-p text-scale-mode)
            (expt text-scale-mode-step text-scale-mode-amount)
          1))
    1))

(defun lean4-infoview--style ()
  "Return CSS that maps the infoview's VS Code theme variables to Emacs faces."
  (let* ((dark (eq (frame-parameter nil 'background-mode) 'dark))
         (bg (lean4-infoview--color 'default :background (if dark "#1e1e1e" "#ffffff")))
         (fg (lean4-infoview--color 'default :foreground (if dark "#d4d4d4" "#1f1f1f")))
         (hl (lean4-infoview--color 'highlight :background (if dark "#2a2d2e" "#e8e8e8")))
         (region (lean4-infoview--color 'region :background (if dark "#264f78" "#add6ff")))
         ;; Themes such as Solarized draw the region with a light
         ;; background and a dark foreground: without the foreground
         ;; too, highlighted text would be unreadable.
         (region-fg (lean4-infoview--color 'region :foreground nil))
         (link (lean4-infoview--color 'link :foreground (if dark "#3794ff" "#006ab1")))
         (err (lean4-infoview--color 'error :foreground "#f14c4c"))
         (border (lean4-infoview--color 'shadow :foreground (if dark "#454545" "#c8c8c8")))
         (cursor (lean4-infoview--color 'cursor :background fg))
         (added (lean4-infoview--color 'diff-refine-added :background "#9bb95533"))
         (removed (lean4-infoview--color 'diff-refine-removed :background "#ff000033"))
         (family (or (ignore-errors (face-attribute 'default :family nil t)) "monospace"))
         (height (ignore-errors (face-attribute 'default :height nil t)))
         (px (round (* (if (integerp height) (max 10 (* height 0.1333)) 14)
                       (lean4-infoview--text-scale))))
         (vars
          `(("foreground" . ,fg) ("editor-foreground" . ,fg) ("editor-background" . ,bg)
            ("panel-background" . ,bg) ("sideBar-background" . ,bg)
            ("editorHoverWidget-background" . ,bg) ("editorHoverWidget-foreground" . ,fg)
            ("editorHoverWidget-border" . ,border) ("editorWidget-border" . ,border)
            ("widget-border" . ,border) ("editorGroup-border" . ,border)
            ("menu-background" . ,bg) ("menu-foreground" . ,fg) ("menu-border" . ,border)
            ("menu-selectionBackground" . ,region) ("menu-selectionForeground" . ,fg)
            ("list-hoverBackground" . ,hl) ("list-hoverForeground" . ,fg)
            ("list-activeSelectionBackground" . ,region)
            ("list-activeSelectionForeground" . ,fg)
            ("list-inactiveSelectionBackground" . ,hl)
            ("list-focusOutline" . ,link) ("focusBorder" . ,link)
            ("editor-selectionBackground" . ,region)
            ("editorOverviewRuler-rangeHighlightForeground" . ,region)
            ("editor-findMatchBackground" . ,hl)
            ("textLink-foreground" . ,link) ("textPreformat-foreground" . ,fg)
            ("textCodeBlock-background" . ,hl) ("errorForeground" . ,err)
            ("inputValidation-errorBorder" . ,err)
            ("button-background" . ,link) ("button-foreground" . ,bg)
            ("button-hoverBackground" . ,link) ("button-secondaryBackground" . ,hl)
            ("button-secondaryForeground" . ,fg)
            ("input-placeholderForeground" . ,border)
            ("settings-textInputBackground" . ,bg) ("settings-textInputForeground" . ,fg)
            ("settings-textInputBorder" . ,border) ("dropdown-background" . ,bg)
            ("dropdown-foreground" . ,fg) ("dropdown-border" . ,border)
            ("diffEditor-insertedTextBackground" . ,added)
            ("diffEditor-removedTextBackground" . ,removed)
            ("scrollbarSlider-background" . ,(concat border "80"))
            ("scrollbarSlider-hoverBackground" . ,border)
            ("icon-foreground" . ,fg) ("disabledForeground" . ,border)
            ("font-family" . ,(format "%S, sans-serif" family))
            ("editor-font-family" . ,(format "%S, monospace" family))
            ("font-size" . ,(format "%dpx" px)) ("editor-font-size" . ,(format "%dpx" px))
            ("font-weight" . "normal") ("editor-font-weight" . "normal")
            ("editor-line-height" . ,(format "%dpx" (round (* px 1.4)))))))
    (push (cons "lean4-cursor" cursor) vars)
    (push (cons "lean4-selection-foreground" (or region-fg "inherit")) vars)
    (concat ":root {\n"
            (mapconcat (lambda (v)
                         (format (if (string-prefix-p "lean4-" (car v)) "  --%s: %s;" "  --vscode-%s: %s;")
                                 (car v) (cdr v)))
                       vars "\n")
            "\n}\nbody { background: var(--vscode-editor-background); "
            "color: var(--vscode-foreground); font-family: var(--vscode-font-family); "
            "font-size: var(--vscode-font-size); margin: 0; padding: 0 8px; }\n"
            ;; The infoview colors only the background of hovered and
            ;; selected terms; give them the region's foreground too.
            (if region-fg
                (concat ".highlight, .highlight *, .highlight-selected, .highlight-selected * "
                        "{ color: var(--lean4-selection-foreground) !important; }\n")
              "")
            "::selection { background: var(--vscode-editor-selectionBackground); "
            "color: var(--lean4-selection-foreground); }\n")))

(defun lean4-infoview--blink ()
  "Return how the infoview's cursor blinks, following `blink-cursor-mode'.
That is \"INTERVAL DELAY BLINKS\", or \"off\"."
  (if (bound-and-true-p blink-cursor-mode)
      (format "%s %s %d" blink-cursor-interval blink-cursor-delay blink-cursor-blinks)
    "off"))

(defun lean4-infoview--theme-class ()
  "Return the infoview's VS Code theme class: dark or light, as Emacs's frame."
  (if (eq (frame-parameter nil 'background-mode) 'dark) "vscode-dark" "vscode-light"))

(defun lean4-infoview-refresh-style ()
  "Restyle the open infoviews from Emacs's faces.
This happens by itself when the theme changes or the infoview's text
is scaled; call it after changing a face by other means."
  (interactive)
  (lean4-infoview-eval
   (format "(() => { const s = document.getElementById('lean4-style'); if (s) s.textContent = %s;
 document.body.classList.remove('vscode-dark', 'vscode-light'); document.body.classList.add(%s) })()"
           (lean4-infoview--json-encode (lean4-infoview--style))
           (lean4-infoview--json-encode (lean4-infoview--theme-class)))))

(defvar lean4-infoview--style-timer nil)

(defun lean4-infoview--schedule-style (&rest _)
  "Restyle the infoviews soon: once, however many themes were just switched."
  (unless (timerp lean4-infoview--style-timer)
    (setq lean4-infoview--style-timer
          (run-with-timer 0.05 nil (lambda ()
                                     (setq lean4-infoview--style-timer nil)
                                     (lean4-infoview-refresh-style))))))

(defun lean4-infoview--page ()
  "Return the HTML of the infoview page."
  (concat "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"UTF-8\">\n"
          "<title>Lean Infoview</title>\n"
          "<link rel=\"stylesheet\" href=\"/dist/index.css\">\n"
          "<style id=\"lean4-style\">\n" (lean4-infoview--style) "</style>\n"
          ;; Report page errors to Emacs (WebKit in an xwidget has no
          ;; console we could look at).  Classic script: runs first.
          "<script>\n"
          "(() => { const report = (kind, text) => { try { fetch('/api', {method: 'POST',"
          " headers: {'Content-Type': 'application/json'}, body: JSON.stringify({client: 'page',"
          " method: '__pageError', args: [kind, String(text)]})}) } catch (e) {} };\n"
          "  window.addEventListener('error', e => report('error', (e.message || e) + ' at '"
          " + (e.filename || (e.target && (e.target.src || e.target.href)) || '?') + ':' + (e.lineno || '')), true);\n"
          "  window.addEventListener('unhandledrejection', e => report('rejection',"
          " e.reason && (e.reason.stack || e.reason.message) || e.reason)); })();\n"
          "</script>\n"
          "</head>\n<body class=\"" (lean4-infoview--theme-class)
          "\" data-cursor=\"" (symbol-name lean4-infoview-cursor)
          "\" data-blink=\"" (lean4-infoview--blink) "\">\n<div id=\"react_root\"></div>\n"
          "<script type=\"module\" src=\"/host/client.js\"></script>\n"
          "<script type=\"module\" src=\"/host/keys.js\"></script>\n"
          "<script type=\"module\" src=\"/host/caret.js\"></script>\n"
          "</body>\n</html>\n"))

;;;; The editor API

(defun lean4-infoview--uri-buffer (uri)
  "Return a live Lean buffer visiting URI, or nil."
  (let ((path (expand-file-name (eglot-uri-to-path uri))))
    (seq-find (lambda (buf)
                (with-current-buffer buf
                  (and (derived-mode-p 'lean4-mode)
                       buffer-file-name
                       (string= (expand-file-name buffer-file-name) path))))
              (buffer-list))))

(defun lean4-infoview--server-for (uri)
  "Return the Lean server responsible for URI, or signal an error."
  (or (when-let* ((buf (lean4-infoview--uri-buffer uri)))
        (with-current-buffer buf (eglot-current-server)))
      (when (buffer-live-p lean4-infoview--last-buffer)
        (with-current-buffer lean4-infoview--last-buffer (eglot-current-server)))
      (error "No Lean server for %s" uri)))

(defun lean4-infoview--method-keyword (method)
  "Return the jsonrpc method keyword for the method name METHOD."
  (intern (concat ":" method)))

(defun lean4-infoview--error-object (err)
  "Return a JSON-RPC style error object for ERR.
ERR is a jsonrpc error plist or a Lisp error condition."
  (if (and (consp err) (keywordp (car err)))
      (list :code (plist-get err :code) :message (or (plist-get err :message) "error"))
    (list :code -32603 :message (format "%s" (if (consp err) (error-message-string err) err)))))

(defun lean4-infoview--handle-call (body)
  "Handle an EditorApi call from a page, sent as the JSON BODY."
  (let* ((message (lean4-infoview--json-decode body))
         (raw (lean4-infoview--json-decode body 'hash-table))
         (id (plist-get message :client))
         (call-id (plist-get message :id))
         (method (plist-get message :method))
         (args (append (plist-get message :args) nil))
         (raw-args (append (gethash "args" raw) nil)))
    (lean4-infoview--log "<- %s %s %s" id method call-id)
    (unless (lean4-infoview--client id)
      (puthash id (list :ready nil) lean4-infoview--clients))
    (condition-case err
        (pcase method
          ("__ready" (lean4-infoview--initialize-client id))
          ("__evalResult" nil)
          ("__gotoName" (lean4-infoview-goto-name (nth 0 args)))
          ("__pageError"
           (message "lean4-infoview page %s: %s" (nth 0 args)
                    (truncate-string-to-width (nth 1 args) 500)))
          ("sendClientRequest"
           (lean4-infoview--client-request id call-id (nth 0 args) (nth 1 args) (nth 2 raw-args)))
          ("sendClientNotification"
           (jsonrpc-notify (lean4-infoview--server-for (nth 0 args))
                           (lean4-infoview--method-keyword (nth 1 args))
                           (nth 2 raw-args))
           (lean4-infoview--reply id call-id))
          ("subscribeServerNotifications"
           (lean4-infoview--subscribe id :server-subs (nth 0 args) t)
           (lean4-infoview--reply id call-id))
          ("unsubscribeServerNotifications"
           (lean4-infoview--subscribe id :server-subs (nth 0 args) nil)
           (lean4-infoview--reply id call-id))
          ("subscribeClientNotifications"
           (lean4-infoview--subscribe id :client-subs (nth 0 args) t)
           (lean4-infoview--reply id call-id))
          ("unsubscribeClientNotifications"
           (lean4-infoview--subscribe id :client-subs (nth 0 args) nil)
           (lean4-infoview--reply id call-id))
          ("copyToClipboard"
           (kill-new (nth 0 args))
           (message "Copied to kill ring: %s" (truncate-string-to-width (nth 0 args) 60))
           (lean4-infoview--reply id call-id))
          ("insertText"
           (lean4-infoview--insert-text (nth 0 args) (nth 1 args) (nth 2 args))
           (lean4-infoview--reply id call-id))
          ("applyEdit"
           (lean4-infoview--apply-edit (nth 0 args))
           (lean4-infoview--reply id call-id))
          ("showDocument"
           (lean4-infoview--show-document (nth 0 args))
           (lean4-infoview--reply id call-id))
          ("restartFile"
           (when-let* ((buf (lean4-infoview--uri-buffer (nth 0 args))))
             (with-current-buffer buf (lean4-refresh-file-dependencies)))
           (lean4-infoview--reply id call-id))
          ("createRpcSession"
           (lean4-infoview--create-session id call-id (nth 0 args)))
          ("closeRpcSession"
           (remhash (nth 0 args) lean4-infoview--sessions)
           (lean4-infoview--reply id call-id))
          ("saveConfig"
           (setq lean4-infoview--config (nth 0 args))
           (lean4-infoview--broadcast "changedInfoviewConfig" lean4-infoview--config)
           (lean4-infoview--reply id call-id))
          ("readPersistentState"
           (let ((key (concat (nth 0 args) "/" (nth 1 args))))
             (lean4-infoview--reply
              id call-id
              (when-let* ((cell (gethash key lean4-infoview--persistent-state)))
                (list :value (car cell))))))
          ("savePersistentState"
           (puthash (concat (nth 0 args) "/" (nth 1 args)) (list (nth 2 raw-args))
                    lean4-infoview--persistent-state)
           (lean4-infoview--reply id call-id))
          ("deletePersistentState"
           (remhash (concat (nth 0 args) "/" (nth 1 args)) lean4-infoview--persistent-state)
           (lean4-infoview--reply id call-id))
          (_ (lean4-infoview--reply id call-id nil
                                    (list :code -32601
                                          :message (format "Unknown method %s" method)))))
      (error
       ;; Never fail silently: a lost reply or initialization leaves the
       ;; page waiting forever.
       (message "lean4-infoview: %s failed: %s" method (error-message-string err))
       (lean4-infoview--reply id call-id nil (lean4-infoview--error-object err))))))

(defun lean4-infoview--edit-uri (wedit)
  "Return the URI of a document edited by the WorkspaceEdit WEDIT, or nil."
  (or (when-let* ((changes (plist-get wedit :documentChanges))
                  ((> (length changes) 0)))
        (plist-get (plist-get (elt changes 0) :textDocument) :uri))
      (when-let* ((changes (plist-get wedit :changes)))
        (substring (symbol-name (car changes)) 1))))

(defun lean4-infoview--apply-edit (wedit)
  "Apply the WorkspaceEdit WEDIT the infoview asked for."
  (let ((uri (lean4-infoview--edit-uri wedit)))
    ;; Eglot 1.26 added a SERVER argument in front; each branch is right
    ;; for some Eglot version, so don't let the compiler check arity.
    (with-no-warnings
      (if (>= (car (func-arity 'eglot--apply-workspace-edit)) 3)
          (eglot--apply-workspace-edit (lean4-infoview--server-for (or uri ""))
                                       wedit 'lean4-infoview)
        (eglot--apply-workspace-edit wedit 'lean4-infoview)))))

(defun lean4-infoview--subscribe (id prop method on)
  "Add (ON non-nil) or remove METHOD in the subscription list PROP of page ID."
  (let ((subs (plist-get (lean4-infoview--client id) prop)))
    (lean4-infoview--client-put id prop (if on
                                            (cl-adjoin method subs :test #'equal)
                                          (remove method subs)))))

(defun lean4-infoview--client-request (id call-id uri method params)
  "Forward the request METHOD with PARAMS about URI from page ID to the server.
The answer goes back to the page as the reply to CALL-ID."
  (jsonrpc-async-request
   (lean4-infoview--server-for uri) (lean4-infoview--method-keyword method) params
   :success-fn (lambda (result) (lean4-infoview--reply id call-id result))
   :error-fn (lambda (err) (lean4-infoview--reply id call-id nil (lean4-infoview--error-object err)))
   :timeout-fn (lambda () (lean4-infoview--reply id call-id nil
                                                (list :code -32603 :message "Request timed out")))
   :timeout 600))

(defun lean4-infoview--create-session (id call-id uri)
  "Open an RPC session about URI for page ID and answer CALL-ID with its id."
  (let ((server (lean4-infoview--server-for uri)))
    (jsonrpc-async-request
     server :$/lean/rpc/connect (list :uri uri)
     :success-fn (lambda (result)
                   (let ((session (plist-get result :sessionId)))
                     (puthash session (list server uri id) lean4-infoview--sessions)
                     (lean4-infoview--ensure-keepalive)
                     (lean4-infoview--reply id call-id session)))
     :error-fn (lambda (err) (lean4-infoview--reply id call-id nil (lean4-infoview--error-object err))))))

(defun lean4-infoview--ensure-keepalive ()
  "Keep the infoview's RPC sessions alive (the server drops idle ones)."
  (unless (timerp lean4-infoview--keepalive-timer)
    (setq lean4-infoview--keepalive-timer
          (run-with-timer 10 10 #'lean4-infoview--keepalive))))

(defun lean4-infoview--keepalive ()
  "Send a keep-alive for every open RPC session."
  (maphash (lambda (session entry)
             (pcase-let ((`(,server ,uri ,_) entry))
               (if (jsonrpc-running-p server)
                   (ignore-errors
                     (jsonrpc-notify server :$/lean/rpc/keepAlive
                                     (list :uri uri :sessionId session)))
                 (remhash session lean4-infoview--sessions))))
           lean4-infoview--sessions))

(defun lean4-infoview--position-point (position)
  "Return the point of the LSP POSITION in the current buffer."
  (eglot--lsp-position-to-point position))

(defun lean4-infoview--insert-text (text kind position)
  "Insert TEXT as the infoview asks: KIND is \"here\" or \"above\".
POSITION is a TextDocumentPositionParams, or nil for point in the
Lean buffer the infoview follows."
  (let ((buf (if position
                 (lean4-infoview--uri-buffer (plist-get (plist-get position :textDocument) :uri))
               lean4-infoview--last-buffer)))
    (unless (buffer-live-p buf) (error "No buffer to insert into"))
    (with-current-buffer buf
      (let ((pos (if position
                     (lean4-infoview--position-point (plist-get position :position))
                   (with-current-buffer buf (window-point (or (get-buffer-window buf t)
                                                              (selected-window)))))))
        (if (equal kind "above")
            (save-excursion
              (goto-char pos)
              (let* ((indent (current-indentation))
                     (margin (make-string indent ?\s)))
                (beginning-of-line)
                (insert margin (string-replace "\n" (concat "\n" margin) text) "\n")))
          (goto-char pos)
          (insert text))))
    (when-let* ((win (get-buffer-window buf t)))
      (select-window win))))

(declare-function evil-set-jump "evil-jumps")

(defun lean4-infoview--push-jump ()
  "Remember point before a jump, for \\[xref-go-back] and evil's \\`C-o'."
  (xref-push-marker-stack)
  (when (bound-and-true-p evil-local-mode)
    (evil-set-jump)))

(defconst lean4-infoview--declaration-regexp
  (concat "^\\(?:@\\[[^]]*\\][ \t]*\\)?"
          "\\(?:\\(?:private\\|protected\\|noncomputable\\|partial\\|unsafe"
          "\\|nonrec\\|scoped\\|local\\)[ \t]+\\)*"
          "\\(?:theorem\\|lemma\\|def\\|instance\\|example\\|abbrev\\|structure"
          "\\|class\\|inductive\\|opaque\\|axiom\\)\\_>")
  "Matches the line that starts a declaration.")

(defun lean4-infoview-goto-name (name)
  "Go to where the hypothesis NAME was introduced, in the Lean buffer.
That is its first mention in the declaration around the infoview's
position."
  (let* ((buf lean4-infoview--last-buffer)
         (window (and (buffer-live-p buf) (get-buffer-window buf t))))
    (cond
     ((not window) (message "No Lean window to go to"))
     ((string-search "\u271d" name)
      (message "%s is inaccessible: it has no name in the source" name))
     (t
      (select-window window)
      (let* ((here (point))
             (start (save-excursion
                      (end-of-line)
                      (if (re-search-backward lean4-infoview--declaration-regexp nil t)
                          (point) (point-min))))
             (found (save-excursion
                      (goto-char start)
                      (let ((case-fold-search nil))
                        (and (re-search-forward
                              (concat "\\_<" (regexp-quote name) "\\_>") (max here (line-end-position)) t)
                             (match-beginning 0))))))
        (if (not found)
            (message "Can't find where %s was introduced" name)
          (lean4-infoview--push-jump)
          (goto-char found)))
      (when (display-graphic-p)
        (ignore-errors (select-frame-set-input-focus (window-frame window))))))))

(defun lean4-infoview--show-document (show)
  "Show the document and selection described by SHOW (ShowDocumentParams)."
  (let* ((path (eglot-uri-to-path (plist-get show :uri)))
         (selection (plist-get show :selection))
         (window (or (and (buffer-live-p lean4-infoview--last-buffer)
                          (get-buffer-window lean4-infoview--last-buffer t))
                     (selected-window))))
    (lean4-adopt-file path (ignore-errors
                             (lean4-infoview--server-for (plist-get show :uri))))
    (select-window window)
    (lean4-infoview--push-jump)
    (find-file path)
    (when selection
      (goto-char (lean4-infoview--position-point (plist-get selection :start))))
    (when (display-graphic-p)
      (ignore-errors (select-frame-set-input-focus (window-frame window))))))

;;;; Initialization, notifications and the cursor

(defun lean4-infoview--location (&optional buffer)
  "Return the LSP Location of point (or the region) in BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (let* ((uri (plist-get (eglot--TextDocumentIdentifier) :uri))
           (beg (if (use-region-p) (region-beginning) (point)))
           (end (if (use-region-p) (region-end) (point))))
      (list :uri uri
            :range (list :start (eglot--pos-to-lsp-position beg)
                         :end (eglot--pos-to-lsp-position end))))))

(defun lean4-infoview--initialize-result (server)
  "Return the LSP InitializeResult of SERVER."
  (list :capabilities (eglot--capabilities server)
        :serverInfo (ignore-errors (eglot--server-info server))))

(defun lean4-infoview--initialize-client (id)
  "Bring the freshly loaded page ID up to date, as VS Code does."
  (lean4-infoview--client-put id :ready t)
  (let ((buf (and (buffer-live-p lean4-infoview--last-buffer) lean4-infoview--last-buffer)))
    (when buf
      (lean4-infoview--call id "initialize" (lean4-infoview--location buf)))
    (when lean4-infoview--config
      (lean4-infoview--call id "changedInfoviewConfig" lean4-infoview--config))
    (when-let* ((server (and buf (with-current-buffer buf (eglot-current-server)))))
      (lean4-infoview--call id "serverStopped")
      (lean4-infoview--call id "serverRestarted" (lean4-infoview--initialize-result server))
      (dolist (b (eglot--managed-buffers server))
        (with-current-buffer b
          (let ((uri (plist-get (eglot--TextDocumentIdentifier) :uri)))
            (when (bound-and-true-p lean4-markers--raw)
              (lean4-infoview--call id "gotServerNotification" "textDocument/publishDiagnostics"
                                    (list :uri uri :version lean4-markers--version
                                          :diagnostics lean4-markers--raw)))
            (lean4-infoview--call id "gotServerNotification" "$/lean/fileProgress"
                                  (list :textDocument (list :uri uri :version 0)
                                        :processing (vconcat lean4-fringe-data)))))))
    (when buf
      (setq lean4-infoview--last-location (lean4-infoview--location buf))
      (lean4-infoview--call id "changedCursorLocation" lean4-infoview--last-location))
    ;; The page assumes it has focus; it usually opens beside the code.
    (lean4-infoview--focus)))

(defun lean4-infoview--subscribed (prop method)
  "Return the ready pages subscribed to METHOD in PROP."
  (seq-filter (lambda (id) (member method (plist-get (lean4-infoview--client id) prop)))
              (lean4-infoview--ready-clients)))

(defun lean4-infoview-forward-server-notification (server method params)
  "Forward the notification METHOD with PARAMS from SERVER to subscribed pages.
METHOD is a symbol, as in `eglot-handle-notification'."
  (when (and (> (hash-table-count lean4-infoview--clients) 0)
             (lean4--lean-server-p server))
    (let ((name (symbol-name method)))
      (dolist (id (lean4-infoview--subscribed :server-subs name))
        (lean4-infoview--call id "gotServerNotification" name params)))))

(defun lean4-infoview--notification-advice (server method &rest params)
  "Duplicate server notifications (except diagnostics) to the infoview.
SERVER, METHOD and PARAMS are those of `eglot-handle-notification'.
Diagnostics are forwarded after incremental reports were merged; see
`lean4-infoview-forward-diagnostics'."
  (unless (eq method 'textDocument/publishDiagnostics)
    (lean4-infoview-forward-server-notification server method params)))

(defun lean4-infoview-forward-diagnostics (server uri version diagnostics)
  "Send the full DIAGNOSTICS of URI (document VERSION) from SERVER.
They go to the infoview pages subscribed to diagnostics."
  (lean4-infoview-forward-server-notification
   server 'textDocument/publishDiagnostics
   (list :uri uri :version version :diagnostics diagnostics)))

(defun lean4-infoview--client-notification-advice (connection method &optional params)
  "Duplicate notifications Emacs sends to a Lean server to the infoview.
CONNECTION, METHOD and PARAMS are those of `jsonrpc-notify'."
  (when (and (> (hash-table-count lean4-infoview--clients) 0)
             (ignore-errors (lean4--lean-server-p connection)))
    (let ((name (substring (symbol-name method) 1)))
      (dolist (id (lean4-infoview--subscribed :client-subs name))
        (lean4-infoview--call id "sentClientNotification" name params)))))

(defun lean4-infoview--server-connected (server)
  "Tell the infoview that the Lean SERVER (re)started."
  (when (and (lean4--lean-server-p server) (lean4-infoview--ready-clients))
    (lean4-infoview--broadcast "serverRestarted" (lean4-infoview--initialize-result server))))

(defun lean4-infoview-send-cursor ()
  "Tell the infoview where point is, if it moved."
  (when (and (buffer-live-p lean4-infoview--last-buffer)
             (lean4-infoview--ready-clients))
    (with-current-buffer lean4-infoview--last-buffer
      (when (eglot-current-server)
        (let ((loc (lean4-infoview--location)))
          (unless (equal loc lean4-infoview--last-location)
            (setq lean4-infoview--last-location loc)
            (lean4-infoview--broadcast "changedCursorLocation" loc)))))))

(defun lean4-infoview--buffer-managed ()
  "Follow a Lean buffer shown in the selected window once Eglot manages it.
A newly visited file may get its server only after the command that
visited it, so `lean4-infoview--post-command' could not yet send its
position; without this the infoview would wait for the next command."
  (when (and (bound-and-true-p eglot--managed-mode)
             (eq (current-buffer) (window-buffer (selected-window))))
    (lean4-infoview--post-command)))

(defun lean4-infoview--post-command ()
  "Follow point in Lean buffers."
  (when (and (derived-mode-p 'lean4-mode) buffer-file-name
             (> (hash-table-count lean4-infoview--clients) 0))
    (setq lean4-infoview--last-buffer (current-buffer))
    (unless (timerp lean4-infoview--cursor-timer)
      (setq lean4-infoview--cursor-timer
            (run-with-idle-timer lean4-infoview-cursor-delay nil
                                 (lambda ()
                                   (setq lean4-infoview--cursor-timer nil)
                                   (lean4-infoview-send-cursor)))))))

;;;; Starting and showing

(defun lean4-infoview-start (&optional ask-again)
  "Start the infoview server and return its URL.
If the infoview package is not installed, ask whether to download it,
and return nil if the answer is no.  After a no, only ask again in this
session if ASK-AGAIN is non-nil."
  (when (lean4-infoview--ensure-installed ask-again)
    (lean4-infoview--start-server)
    (when (derived-mode-p 'lean4-mode)
      (setq lean4-infoview--last-buffer (current-buffer)))
    (lean4-infoview-url)))

(defun lean4-infoview--start-server ()
  "Start the infoview server unless it is running."
  (unless (process-live-p lean4-infoview--server)
    (setq lean4-infoview--server
          (make-network-process :name "lean4-infoview" :server t :host "127.0.0.1"
                                :service t :family 'ipv4 :coding 'binary :noquery t
                                :filter #'lean4-infoview--filter
                                :sentinel #'lean4-infoview--sentinel
                                ;; Connections don't inherit `:noquery'.
                                :log (lambda (_server client _message)
                                       (set-process-query-on-exit-flag client nil))))
    (add-hook 'post-command-hook #'lean4-infoview--post-command)
    (add-hook 'eglot-connect-hook #'lean4-infoview--server-connected)
    (add-hook 'eglot-managed-mode-hook #'lean4-infoview--buffer-managed)
    (advice-add 'eglot-handle-notification :before #'lean4-infoview--notification-advice)
    (advice-add 'jsonrpc-notify :before #'lean4-infoview--client-notification-advice)
    (add-hook 'enable-theme-functions #'lean4-infoview--schedule-style)
    (add-hook 'disable-theme-functions #'lean4-infoview--schedule-style)))

(defun lean4-infoview-stop ()
  "Stop the infoview server and close the infoview."
  (interactive)
  (when (process-live-p lean4-infoview--browser)
    (delete-process lean4-infoview--browser))
  (when-let* ((buf (lean4-infoview-xwidget-buffer)))
    (setq lean4-infoview--xwidget-buffer nil)
    (dolist (win (get-buffer-window-list buf nil t))
      (ignore-errors (delete-window win)))
    (let ((kill-buffer-query-functions nil))
      (kill-buffer buf)))
  (maphash (lambda (_ state)
             (when (process-live-p (plist-get state :events))
               (delete-process (plist-get state :events))))
           lean4-infoview--clients)
  (clrhash lean4-infoview--clients)
  (clrhash lean4-infoview--sessions)
  (when (timerp lean4-infoview--keepalive-timer)
    (cancel-timer lean4-infoview--keepalive-timer))
  (setq lean4-infoview--keepalive-timer nil
        lean4-infoview--last-location nil)
  (when (process-live-p lean4-infoview--server)
    (delete-process lean4-infoview--server))
  (setq lean4-infoview--server nil)
  (remove-hook 'post-command-hook #'lean4-infoview--post-command)
  (remove-hook 'eglot-connect-hook #'lean4-infoview--server-connected)
  (remove-hook 'eglot-managed-mode-hook #'lean4-infoview--buffer-managed)
  (remove-hook 'enable-theme-functions #'lean4-infoview--schedule-style)
  (remove-hook 'disable-theme-functions #'lean4-infoview--schedule-style)
  (advice-remove 'eglot-handle-notification #'lean4-infoview--notification-advice)
  (advice-remove 'jsonrpc-notify #'lean4-infoview--client-notification-advice))

(defun lean4-infoview--browser-command (url)
  "Return the command to display URL in a browser window, or nil."
  (let ((program (or lean4-infoview-browser-program
                     (seq-find #'executable-find
                               '("google-chrome" "google-chrome-stable" "chromium"
                                 "chromium-browser" "brave-browser" "microsoft-edge")))))
    (when program
      (if (string-match-p "chrom\\|brave\\|edge" (file-name-nondirectory program))
          (list program (concat "--app=" url)
                (concat "--user-data-dir="
                        (expand-file-name "browser-profile" lean4-infoview-directory))
                "--no-first-run" "--no-default-browser-check")
        (list program url)))))

(defun lean4-infoview--xwidget-p ()
  "Return non-nil if the infoview should be shown in an xwidget."
  (pcase lean4-infoview-display
    ('xwidget t)
    ('auto (featurep 'xwidget-internal))
    (_ nil)))

(defvar lean4-infoview-buffer-name "*Lean Infoview*"
  "Name of the xwidget buffer showing the infoview.")

(defvar xwidget-webkit-buffer-name-format)

(defun lean4-infoview-xwidget-buffer ()
  "Return the live xwidget buffer showing the infoview, or nil."
  (and (buffer-live-p lean4-infoview--xwidget-buffer) lean4-infoview--xwidget-buffer))

(defun lean4-infoview--show-xwidget (url)
  "Show URL in an xwidget buffer in a side window.
An infoview buffer that is already open is reused (and reloaded)."
  (require 'xwidget)
  (let ((buf (lean4-infoview-xwidget-buffer)))
    (if buf
        (with-current-buffer buf (xwidget-webkit-goto-url url))
      ;; `xwidget-webkit-browse-url' shows its buffer in the selected
      ;; window; create it without touching the user's windows.
      (save-window-excursion
        (xwidget-webkit-browse-url url t)
        (setq buf (current-buffer))
        (with-current-buffer buf
          ;; Xwidget renames its buffer after the page title on every
          ;; load; keep our name.
          (setq-local xwidget-webkit-buffer-name-format lean4-infoview-buffer-name)
          (rename-buffer lean4-infoview-buffer-name t)
          ;; Not "WebKit: Lean Infoview" above the page, as a browser's
          ;; title bar: the mode line already names the buffer.
          (setq-local header-line-format nil)
          (lean4-infoview-keys-mode 1)))
      (setq lean4-infoview--xwidget-buffer buf))
    (display-buffer-in-side-window buf '((side . right) (window-width . 0.4)))
    buf))

(defun lean4-infoview-open (&optional ask-again)
  "Show the Lean infoview, as in VS Code, for the current Lean buffer.
The first time, ask whether to download the infoview package.  From
Lisp, a no lasts for the session unless ASK-AGAIN is non-nil."
  (interactive (list t))
  (when-let* ((url (lean4-infoview-start ask-again)))
    (pcase (cond ((eq lean4-infoview-display 'none) 'none)
                 ((lean4-infoview--xwidget-p) 'xwidget)
                 (t 'browser))
      ('none (message "Lean infoview at %s" url))
      ('xwidget (lean4-infoview--show-xwidget url))
      ('browser
       (if-let* ((command (lean4-infoview--browser-command url)))
           (progn
             (when (process-live-p lean4-infoview--browser)
               (delete-process lean4-infoview--browser))
             (setq lean4-infoview--browser
                   (make-process :name "lean4-infoview-browser" :command command
                                 :noquery t :buffer nil
                                 :stderr (get-buffer-create " *lean4-infoview-browser*"))))
         (browse-url url))))
    url))

(defun lean4-infoview-toggle (&optional ask-again)
  "Open the infoview, or close it if it is open.
ASK-AGAIN is as for `lean4-infoview-open'."
  (interactive (list t))
  (if (process-live-p lean4-infoview--server)
      (lean4-infoview-stop)
    (lean4-infoview-open ask-again)))

;;;; Keyboard layer (for xwidget buffers, where Emacs owns the keyboard)

(defun lean4-infoview--keys (method &rest args)
  "Call the page's keyboard-layer METHOD with ARGS (strings)."
  (lean4-infoview-eval
   (format "window.leanKeys && leanKeys.%s(%s)" method
           (mapconcat (lambda (a) (lean4-infoview--json-encode a)) args ", "))))

(defmacro lean4-infoview--define-key-command (name method doc &rest args)
  "Define the command NAME, documented by DOC.
It calls the keyboard-layer METHOD with ARGS."
  (declare (indent 2))
  `(defun ,name ()
     ,doc
     (interactive)
     (lean4-infoview--keys ,method ,@args)))

(lean4-infoview--define-key-command lean4-infoview-next "next"
  "Move to the next term in the infoview.")
(lean4-infoview--define-key-command lean4-infoview-prev "prev"
  "Move to the previous term in the infoview.")
(lean4-infoview--define-key-command lean4-infoview-child "child"
  "Move into the current term.")
(lean4-infoview--define-key-command lean4-infoview-parent "parent"
  "Move out of the current term.")
(lean4-infoview--define-key-command lean4-infoview-next-sibling "nextSibling"
  "Move to the next term at the same level.")
(lean4-infoview--define-key-command lean4-infoview-prev-sibling "prevSibling"
  "Move to the previous term at the same level.")
(lean4-infoview--define-key-command lean4-infoview-first "first"
  "Move to the first term.")
(lean4-infoview--define-key-command lean4-infoview-last "last"
  "Move to the last term.")
(lean4-infoview--define-key-command lean4-infoview-hover "hover"
  "Show the type of the current term; repeat inside it to go deeper.")
(lean4-infoview--define-key-command lean4-infoview-close-hover "close"
  "Close the innermost hover.")
(lean4-infoview--define-key-command lean4-infoview-goto-definition "gotoDefinition"
  "Go to the definition of the current term.")
(lean4-infoview--define-key-command lean4-infoview-copy "copy"
  "Copy the current term.")
(lean4-infoview--define-key-command lean4-infoview-toggle-fold "toggleFold"
  "Fold or unfold the section around the current term.")

(defvar-local lean4-infoview--selecting nil
  "Non-nil while text is selected in the infoview (after v or V).")

(defun lean4-infoview--key (name &optional count)
  "Do what the key NAME (a Vim key, such as \"j\" or \"yiw\") does in the page.
COUNT repeats it."
  (lean4-infoview--keys "key" name (or count 1)))

(defmacro lean4-infoview--define-keys (&rest specs)
  "Define a command for each (COMMAND NAME DOC) in SPECS.
COMMAND does what the key NAME does in the infoview, with a count."
  `(progn
     ,@(mapcar (pcase-lambda (`(,command ,name ,doc))
                 `(defun ,command (count)
                    ,(concat doc "\nWith COUNT, do it that many times.")
                    (interactive "p")
                    (lean4-infoview--key ,name count)))
               specs)))

(lean4-infoview--define-keys
 (lean4-infoview-down "j" "Move down a line in the infoview (or to the next term).")
 (lean4-infoview-up "k" "Move up a line in the infoview (or to the previous term).")
 (lean4-infoview-left "h" "Move left a character in the infoview (or out of a term).")
 (lean4-infoview-right "l" "Move right a character in the infoview (or into a term).")
 (lean4-infoview-word-forward "w" "Move to the next word in the infoview.")
 (lean4-infoview-word-end "e" "Move to the end of the word in the infoview.")
 (lean4-infoview-word-backward "b" "Move to the previous word in the infoview.")
 (lean4-infoview-line-start "0" "Move to the start of the line in the infoview.")
 (lean4-infoview-line-text-start "^" "Move to the line's first non-blank in the infoview.")
 (lean4-infoview-line-end "$" "Move to the end of the line in the infoview.")
 (lean4-infoview-beginning "gg" "Move to the start of the infoview.")
 (lean4-infoview-end "G" "Move to the end of the infoview.")
 (lean4-infoview-window-top "H" "Move to the top of the window in the infoview.")
 (lean4-infoview-window-middle "M" "Move to the middle of the window in the infoview.")
 (lean4-infoview-window-bottom "L" "Move to the bottom of the window in the infoview.")
 (lean4-infoview-half-page-down "C-d" "Move down half a window in the infoview.")
 (lean4-infoview-half-page-up "C-u" "Move up half a window in the infoview.")
 (lean4-infoview-page-down "C-f" "Move down a window in the infoview.")
 (lean4-infoview-page-up "C-b" "Move up a window in the infoview.")
 (lean4-infoview-recenter "zz" "Scroll the infoview to put the cursor in the middle.")
 (lean4-infoview-scroll-cursor-top "zt" "Scroll the infoview to put the cursor at the top.")
 (lean4-infoview-scroll-cursor-bottom "zb" "Scroll the infoview to put the cursor at the bottom.")
 (lean4-infoview-activate "Enter"
  "Click the link at the infoview's cursor, such as a \"Try this\", or show the type.")
 (lean4-infoview-unselect-all "S" "Unselect all terms selected for widgets.")
 (lean4-infoview-show-type "K" "Show the type of the term at the infoview's cursor.")
 (lean4-infoview-fold "za" "Fold or unfold the section at the infoview's cursor.")
 (lean4-infoview-definition "gd" "Go to the definition of the term at the infoview's cursor."))

(defun lean4-infoview-visual (&optional linewise)
  "Start or stop selecting text in the infoview; by lines if LINEWISE."
  (interactive)
  (setq lean4-infoview--selecting (not lean4-infoview--selecting))
  (lean4-infoview--key (if linewise "V" "v")))

(defun lean4-infoview-visual-line ()
  "Start or stop selecting lines in the infoview."
  (interactive)
  (lean4-infoview-visual t))

(defun lean4-infoview-escape ()
  "Stop selecting, or else close the innermost hover."
  (interactive)
  (setq lean4-infoview--selecting nil)
  (lean4-infoview--key "Escape"))

(defun lean4-infoview-select ()
  "Select the term at the infoview's cursor for widgets, or unselect it.
This is shift-click in VS Code: `conv?', `calc' and other widgets act on
the selected terms.  If text is selected (with v), select the smallest
term that holds it."
  (interactive)
  (setq lean4-infoview--selecting nil)
  (lean4-infoview--key "s"))

(defun lean4-infoview-yank (count)
  "Copy the selection, or the text a motion read next covers, to the kill ring.
y copies a line, w e b 0 $ j k as far as they move, i w the word and t
the term at the cursor.  COUNT repeats the motion."
  (interactive "p")
  (if lean4-infoview--selecting
      (progn (setq lean4-infoview--selecting nil)
             (lean4-infoview--key "y"))
    (let* ((key (read-key "y-"))
           (name (pcase key
                   (?i (and (eq (read-key "yi-") ?w) "yiw"))
                   ((or ?y ?w ?e ?b ?0 ?$ ?j ?k ?t) (format "y%c" key)))))
      (if name
          (lean4-infoview--key name count)
        (message "Nothing to copy with y%s" (single-key-description key))))))

(defun lean4-infoview-copy-dwim ()
  "Copy the selection, or else the term at the cursor, to the kill ring."
  (interactive)
  (if lean4-infoview--selecting
      (lean4-infoview-yank 1)
    (lean4-infoview--key "yt")))

(defvar lean4-infoview--search-history nil)

(defun lean4-infoview-search (query &optional backward)
  "Move the infoview's cursor to the next match for QUERY; BACKWARD if non-nil.
QUERY ignores case unless it has upper case letters."
  (interactive (list (read-string "Search infoview: " nil 'lean4-infoview--search-history)))
  (lean4-infoview--keys "search" query (if backward t :json-false)))

(defun lean4-infoview-search-backward (query)
  "Move the infoview's cursor to the previous match for QUERY."
  (interactive (list (read-string "Search infoview backward: " nil 'lean4-infoview--search-history)))
  (lean4-infoview-search query t))

(defun lean4-infoview-search-next ()
  "Repeat the last infoview search."
  (interactive)
  (lean4-infoview--keys "searchAgain" :json-false))

(defun lean4-infoview-search-previous ()
  "Repeat the last infoview search, the other way."
  (interactive)
  (lean4-infoview--keys "searchAgain" t))

(defun lean4-infoview-toggle-cursor ()
  "Switch the infoview between a text cursor and one that jumps between terms."
  (interactive)
  (setq lean4-infoview-cursor (if (eq lean4-infoview-cursor 'text) 'term 'text))
  (lean4-infoview--keys "setMode" (symbol-name lean4-infoview-cursor))
  (message "Infoview cursor: %s" (if (eq lean4-infoview-cursor 'text)
                                    "text, as in a buffer"
                                  "jumps between terms")))

(defconst lean4-infoview--vim-keys
  '(("j" . lean4-infoview-down) ("k" . lean4-infoview-up)
    ("h" . lean4-infoview-left) ("l" . lean4-infoview-right)
    ("<down>" . lean4-infoview-down) ("<up>" . lean4-infoview-up)
    ("<left>" . lean4-infoview-left) ("<right>" . lean4-infoview-right)
    ("w" . lean4-infoview-word-forward) ("e" . lean4-infoview-word-end)
    ("b" . lean4-infoview-word-backward)
    ("0" . lean4-infoview-line-start) ("^" . lean4-infoview-line-text-start)
    ("$" . lean4-infoview-line-end)
    ("g g" . lean4-infoview-beginning) ("G" . lean4-infoview-end)
    ("H" . lean4-infoview-window-top) ("M" . lean4-infoview-window-middle)
    ("L" . lean4-infoview-window-bottom)
    ("C-d" . lean4-infoview-half-page-down) ("C-u" . lean4-infoview-half-page-up)
    ("C-f" . lean4-infoview-page-down) ("C-b" . lean4-infoview-page-up)
    ("z z" . lean4-infoview-recenter) ("z t" . lean4-infoview-scroll-cursor-top)
    ("z b" . lean4-infoview-scroll-cursor-bottom) ("z a" . lean4-infoview-fold)
    ("TAB" . lean4-infoview-fold)
    ("K" . lean4-infoview-show-type) ("RET" . lean4-infoview-activate)
    ("s" . lean4-infoview-select) ("S" . lean4-infoview-unselect-all)
    ("q" . lean4-infoview-escape) ("<escape>" . lean4-infoview-escape)
    ("g d" . lean4-infoview-definition)
    ("v" . lean4-infoview-visual) ("V" . lean4-infoview-visual-line)
    ("y" . lean4-infoview-yank)
    ("/" . lean4-infoview-search) ("?" . lean4-infoview-search-backward)
    ("n" . lean4-infoview-search-next) ("N" . lean4-infoview-search-previous)
    ("P" . lean4-infoview-toggle-pin) ("A" . lean4-infoview-toggle-all-messages)
    ("c" . lean4-infoview-copy-to-comment)
    ("C-c C-t" . lean4-infoview-toggle-cursor)
    ("+" . text-scale-increase) ("=" . text-scale-increase)
    ("-" . text-scale-decrease))
  "Vim's keys in the infoview, for evil and for the buffer itself.")

(defconst lean4-infoview--read-only-keys
  '("x" "X" "i" "I" "a" "o" "O" "p" "d" "D" "r" "R" "u" "C")
  "Evil's editing keys, which would edit the xwidget buffer's placeholder.
In the infoview they say it is read-only, as in any read-only buffer.")

(defconst lean4-infoview--ignored-keys
  '("t" "T" "J" "f" "F" "g u" "g t" "<" ">" "C-o")
  "Keys that evil-collection binds in xwidget buffers to open tabs or URLs.
In the infoview they would replace it with another page.")

(defun lean4-infoview-read-only ()
  "Say that the infoview can't be edited."
  (interactive)
  (signal 'buffer-read-only (list (current-buffer))))

(defconst lean4-infoview--emacs-keys
  '(("C-n" . lean4-infoview-down) ("C-p" . lean4-infoview-up)
    ("C-f" . lean4-infoview-right) ("C-b" . lean4-infoview-left)
    ("M-f" . lean4-infoview-word-forward) ("M-b" . lean4-infoview-word-backward)
    ("C-a" . lean4-infoview-line-start) ("C-e" . lean4-infoview-line-end)
    ("M-<" . lean4-infoview-beginning) ("M->" . lean4-infoview-end)
    ("C-v" . lean4-infoview-page-down) ("M-v" . lean4-infoview-page-up)
    ("C-l" . lean4-infoview-recenter)
    ("C-s" . lean4-infoview-search) ("C-r" . lean4-infoview-search-backward)
    ("C-SPC" . lean4-infoview-visual) ("M-w" . lean4-infoview-copy-dwim)
    ("C-g" . lean4-infoview-escape)
    ("SPC" . lean4-infoview-page-down) ("S-SPC" . lean4-infoview-page-up)
    ("DEL" . lean4-infoview-page-up)
    ;; xwidget's: adjust the widget's size, go forward in its history.
    ("a" . ignore) ("f" . ignore))
  "Emacs's keys in the infoview, without evil.")

(defvar lean4-infoview-keys-mode-map
  (let ((map (make-sparse-keymap)))
    (pcase-dolist (`(,key . ,command) (append lean4-infoview--vim-keys
                                             lean4-infoview--emacs-keys))
      (define-key map (kbd key) command))
    map)
  "Keys for moving around the infoview, as in a buffer.
Vim's, and Emacs's where they don't clash with them.")

(declare-function evil-define-minor-mode-key "evil-core")

(defun lean4-infoview--focus (&rest _)
  "Show the infoview's cursor hollow unless its window is selected.
As Emacs's own cursor, it is also hollow when Emacs's frame is not
focused."
  (when-let* ((buf lean4-infoview--xwidget-buffer)
              ((buffer-live-p buf)))
    (lean4-infoview-eval
     (format "document.body.dataset.emacsFocus = '1'; window.leanKeys?.setFocused?.(%s)"
             (if (and (eq (window-buffer (selected-window)) buf)
                      (eq (frame-focus-state) t))
                 "true" "false")))))

(define-minor-mode lean4-infoview-keys-mode
  "Move around the infoview in an xwidget buffer as in any other buffer.
\\{lean4-infoview-keys-mode-map}"
  :keymap lean4-infoview-keys-mode-map
  (if lean4-infoview-keys-mode
      (progn
        (add-hook 'window-selection-change-functions #'lean4-infoview--focus)
        (add-function :after after-focus-change-function #'lean4-infoview--focus)
        (add-hook 'text-scale-mode-hook #'lean4-infoview--schedule-style nil t))
    (remove-hook 'window-selection-change-functions #'lean4-infoview--focus)
    (remove-function after-focus-change-function #'lean4-infoview--focus)
    (remove-hook 'text-scale-mode-hook #'lean4-infoview--schedule-style t)))

(with-eval-after-load 'evil
  ;; Take precedence over evil's (and evil-collection's xwidget) keys.
  (dolist (state '(normal motion visual))
    (pcase-dolist (`(,key . ,command) lean4-infoview--vim-keys)
      (evil-define-minor-mode-key state 'lean4-infoview-keys-mode (kbd key) command)))
  (dolist (state '(normal motion))
    (dolist (key lean4-infoview--read-only-keys)
      (evil-define-minor-mode-key state 'lean4-infoview-keys-mode (kbd key) #'lean4-infoview-read-only))
    (dolist (key lean4-infoview--ignored-keys)
      (evil-define-minor-mode-key state 'lean4-infoview-keys-mode (kbd key) #'ignore))))

;;;; Commands that act on the infoview

(defun lean4-infoview-action (kind)
  "Ask the infoview to perform the action KIND.
KIND is one of \"toggleAllMessages\", \"togglePaused\", \"togglePin\",
\"copyToComment\" or \"toggleExpectedType\"."
  (lean4-infoview--broadcast "requestedAction" (list :kind kind)))

(defun lean4-infoview-toggle-pin ()
  "Pin or unpin the infoview at the current position."
  (interactive)
  (lean4-infoview-action "togglePin"))

(defun lean4-infoview-toggle-paused ()
  "Pause or resume the infoview."
  (interactive)
  (lean4-infoview-action "togglePaused"))

(defun lean4-infoview-toggle-all-messages ()
  "Show or hide all messages in the infoview."
  (interactive)
  (lean4-infoview-action "toggleAllMessages"))

(defun lean4-infoview-copy-to-comment ()
  "Copy the current goal into the buffer as a comment."
  (interactive)
  (lean4-infoview-action "copyToComment"))

(provide 'lean4-infoview)
;;; lean4-infoview.el ends here
