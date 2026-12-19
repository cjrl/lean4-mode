;;; lean4-settings.el --- Custom variables for lean4-mode -*- lexical-binding: t -*-

;; Copyright (c) 2014 Microsoft Corporation. All rights reserved.
;; Released under Apache 2.0 license as described in the file LICENSE.
;;
;; Author: Soonho Kong
;; SPDX-License-Identifier: Apache-2.0
;;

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

;; This library defines custom variables for `lean4-mode'.

;;; Code:

(require 'cl-lib)

(defgroup lean4 nil
  "Lean 4 programming language and theorem prover."
  :prefix "lean4-"
  :group 'languages
  :link '(url-link :tag "Website" "http://leanprover.github.io")
  :link '(url-link :tag "Github"  "https://github.com/leanprover/lean4"))

(defcustom lean4-delete-trailing-whitespace nil
  "Automatically delete trailing whitespace.
Set this variable to true to automatically delete trailing
whitespace when a buffer is loaded from a file or when it is
written."
  :type 'boolean)

(defcustom lean4-highlight-inaccessible-names t
  "Use font to highlight inaccessible names.
Set this variable to t to highlight inaccessible names in the info display
using `font-lock-comment-face' instead of the `✝` suffix used by Lean."
  :type 'boolean)

(defcustom lean4-show-file-progress 'both
  "Where to show how far Lean is through the current file.
`fringe' draws a thin bar beside the lines still being processed,
`mode-line' shows a percentage after the mode name, `both' does
both, and nil neither.  t means `both'.  When Lean stops processing a
file (a fatal error), a header line says so unless this is nil."
  :type '(choice (const :tag "Fringe bar and mode line" both)
                 (const :tag "Fringe bar" fringe)
                 (const :tag "Mode line" mode-line)
                 (const :tag "Nowhere" nil)))

(defcustom lean4-file-progress-delay 0.5
  "Seconds Lean must have been processing before the fringe bar appears.
Quick re-checks while typing then show no bar at all."
  :type 'number)


(defcustom lean4-autodetect-lean3 nil
  "Autodetect Lean version.
Use elan to check if current project uses Lean 3 or Lean 4 and initialize the
right mode when visiting a file.  If elan has a default Lean version, Lean files
outside a project will default to that mode."
  :type 'boolean)

(defcustom lean4-idle-delay 0.15
  "Seconds of idle time before the goal display follows point.
This is also the interval for `lean4-idle-hook' functions."
  :type 'number)

(defcustom lean4-send-changes-delay 0.1
  "Seconds of idle time before edits are sent to the Lean server.
This sets `eglot-send-changes-idle-time' (default 0.5) in Lean buffers.
Lean starts re-elaborating only once it has the edit, so a short delay
gets diagnostics and goals back sooner."
  :type 'number)

(defcustom lean4-enable-file-watchers nil
  "Honour requests from the server to watch for file modifications.
This is disabled by default because the server wants to watch \"**/*.ilean\",
and in many cases there are too many directories to watch each individually."
  :type 'boolean)

(defcustom lean4-server-command '("lake" "serve")
  "Command used to start the Lean 4 language server.
The first element is the program, the rest are its arguments.
Extra arguments for the Lean server itself go in
`lean4-server-arguments'."
  :type '(repeat string))

(defcustom lean4-server-arguments nil
  "Extra arguments passed through to the Lean server.
They are appended to `lean4-server-command' after a \"--\"
separator, which `lake serve' forwards to the Lean server.  For
example, (\"-M\" \"16384\" \"-j\" \"8\") sets a 16 GB memory limit and
eight worker threads."
  :type '(repeat string))

(defcustom lean4-standalone-server-command '("lean" "--server")
  "Command for the Lean server of files outside any Lean project.
Such files (a scratch file, say) have no `lean-toolchain' above
them, so they cannot use `lake serve'; with elan, \"lean\" runs
the default toolchain, as in VS Code.  One server runs per
directory.  Set this to nil to start no server for such files.
`lean4-server-arguments' are appended."
  :type '(choice (repeat string)
                 (const :tag "No server outside projects" nil)))

(defcustom lean4-server-has-widgets t
  "Whether to tell the Lean server that the client renders widgets.
When non-nil, messages carry interactive parts: widgets such as
`#html' output and the \"[apply]\" button of \"Try this\", and
collapsible trace trees.  The infoview (`lean4-infoview-toggle')
renders these, as in VS Code.  The server then sends plain-text
clients only a \"(trace)\" placeholder for each trace node, so
Flymake and the native goal buffer do not show trace contents.

Set this to nil to see full trace text in Flymake and the goal
buffer, at the cost of message widgets in the infoview.  Takes
effect when the server next starts (\\[eglot-reconnect])."
  :type 'boolean)

(defcustom lean4-indent-offset 2
  "Number of columns of one indentation step."
  :type 'integer)

(defcustom lean4-indent-blank-line-like-previous t
  "When non-nil, TAB on a blank line indents it as the context suggests.
This applies only when point is in column 0 of a line containing
nothing but whitespace; the indentation is that of
`lean4-new-line-indentation' (also used by RET and evil's `o').
Further presses of TAB cycle through the usual indentation points
\(see `lean4-eri-indent')."
  :type 'boolean)

(defcustom lean4-input-method 'abbrev
  "How \\alpha-style abbreviations are turned into Unicode symbols.
`abbrev' (the default) replaces them as you type, like the VS Code
extension, without an input method, so it works with evil, key-chord
and completion frameworks (see `lean4-abbrev-mode').  `quail' uses the
classic \"Lean\" Quail input method.  nil disables both."
  :type '(choice (const :tag "VS Code style abbreviations" abbrev)
                 (const :tag "Quail input method" quail)
                 (const :tag "None" nil)))

(provide 'lean4-settings)
;;; lean4-settings.el ends here
