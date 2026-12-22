;;; gandalf.el --- Review GitHub pull requests using gh  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Torstein Krause Johansen

;; Author: Torstein Krause Johansen
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, vc
;; URL: https://github.com/skybert/gandalf

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Gandalf is an Emacs client for reviewing pull requests on GitHub.  It
;; drives the `gh' command line tool in the background through
;; asynchronous processes, so Emacs never blocks while talking to GitHub.
;;
;; Entry points:
;;
;;   M-x gandalf-list-prs   list pull requests you created, are assigned
;;                          or review
;;   M-x gandalf-view-pr    open a pull request by its URL
;;   M-x gandalf-show-log   show the *gandalf* buffer with all output
;;
;; Everything is fetched through gh, so these work from any directory
;; as long as `gh auth status' is happy.
;;
;; In a pull request buffer, press `?' for all commands.  The main ones:
;;
;;   n/p move to the next/previous section heading, file or diff hunk
;;   N/P move to the next/previous unresolved comment thread
;;   TAB fold or unfold the section at point
;;   c   comment on the diff line at point (or the active region),
;;       or on the whole file when on a file heading
;;   r   reply to the comment thread at point
;;   C   add a conversation comment
;;   e   edit the pull request description
;;   s   submit a review (comment, approve, request changes)
;;   A   apply the suggested change at point
;;   R   resolve the comment thread at point (or unresolve it)
;;   +   react with an emoji to the comment at point, or the PR
;;   E   edit your own comment or review at point
;;   w   copy the web URI of the thing at point (comment, line, PR)
;;   M   merge the pull request, when it is ready to be merged
;;   v   request reviewers, including agents such as @copilot
;;   V   run a local review agent (e.g. Claude Code) on the PR
;;   g   refresh
;;
;; Each review comment thread has [Resolve] / [Unresolve] links;
;; resolved threads start folded.
;;
;; Clickable [Reply], [Add comment] and [Comment on file] links are
;; rendered wherever GitHub's web interface lets you comment.  They, like
;; the keys above, open a buffer where the comment is written; send it
;; with C-c C-c or cancel with C-c C-k.
;;
;; Diff code is syntax highlighted with the major mode of each file.


;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'diff-mode)
(require 'tabulated-list)
(require 'transient)
(require 'text-property-search)
(require 'thingatpt)
(require 'url-util)
(require 'shr)
(require 'dom)
(require 'ansi-color)

;;;; Customization

(defgroup gandalf nil
  "Review GitHub pull requests."
  :group 'tools
  :prefix "gandalf-")

(defcustom gandalf-debug nil
  "Non-nil means also log each gh command when it starts.
Normally only finished commands are written to the log buffer."
  :type 'boolean)

(defcustom gandalf-gh-program "gh"
  "The gh executable."
  :type 'string)

(defcustom gandalf-pr-limit 50
  "Maximum number of pull requests to list."
  :type 'integer)

(defcustom gandalf-default-search ""
  "Extra search terms always applied by `gandalf-list-prs'.
For example \"org:acme\".  Empty means no extra filter."
  :type 'string)

(defcustom gandalf-show-line-numbers t
  "Whether to show old and new line numbers next to diff lines."
  :type 'boolean)

(defcustom gandalf-syntax-highlighting t
  "Whether to highlight diff code with the major mode of its file."
  :type 'boolean)

(defcustom gandalf-syntax-highlighting-max-lines 5000
  "Files with more diff lines than this are not syntax highlighted."
  :type 'integer)

(defcustom gandalf-render-markdown t
  "Whether to render the markdown of descriptions and comments.
GitHub renders the markdown to HTML, which is displayed with `shr'.
When nil, or when the HTML is not available, the raw text is shown."
  :type 'boolean)

(defcustom gandalf-markdown-width 100
  "Maximum width of rendered descriptions and comments."
  :type 'integer)

(defcustom gandalf-apply-suggestion-method 'ask
  "How `gandalf-apply-suggestion' applies a suggested change.
`commit' commits it to the pull request branch on GitHub, `local'
edits the file in your working tree, and `ask' asks every time."
  :type '(choice (const :tag "Ask" ask)
                 (const :tag "Commit to the PR branch" commit)
                 (const :tag "Edit local working tree" local)))

(defcustom gandalf-merge-method 'ask
  "How `gandalf-merge' merges a pull request.
`merge' makes a merge commit, `squash' squashes the commits into one,
`rebase' rebases them onto the base branch, and `ask' asks every time.
The repository must allow the method."
  :type '(choice (const :tag "Ask" ask)
                 (const :tag "Merge commit" merge)
                 (const :tag "Squash and merge" squash)
                 (const :tag "Rebase and merge" rebase)))

(defcustom gandalf-src-base-dir nil
  "Directory where local checkouts of repositories are looked for.
When nil, a repository is looked for in ~/src/HOST/ORG/REPO, where
HOST is the first part of the GitHub host name and ORG is the
organization in lower case, so skybert.ghe.com:Rivendell/ifga-api is
looked for in ~/src/skybert/rivendell/ifga-api.  When a directory, the
repository is looked for directly inside it, as DIRECTORY/REPO.

This is used when the pull request was not opened from inside a
checkout of its repository, for instance to visit files with RET."
  :type '(choice (const :tag "~/src/HOST/ORG/REPO" nil)
                 (directory :tag "DIRECTORY/REPO")))

(defcustom gandalf-reviewer-candidates '("@copilot")
  "Reviewers offered by `gandalf-request-review'.
Users are given by login, teams as ORG/TEAM, and GitHub's Copilot
code review agent as \"@copilot\"."
  :type '(repeat string))

(defcustom gandalf-agent-commands '(("Claude Code" . "claude -p"))
  "Local review agents for `gandalf-agent-review'.
Each entry is (NAME . SHELL-COMMAND).  The command receives the
review prompt, the pull request description and its diff on standard
input, and is run from the repository directory."
  :type '(alist :key-type string :value-type string))

(defcustom gandalf-agent-prompt
  "You are reviewing a GitHub pull request.  Point out bugs, security
problems and unclear code, referencing files and line numbers from the
diff.  Be concise.  Here is the pull request:\n"
  "Prompt sent to local review agents before the pull request."
  :type 'string)

(defcustom gandalf-compose-major-mode
  (if (fboundp 'markdown-mode) 'markdown-mode 'text-mode)
  "Major mode for buffers where comments and reviews are written."
  :type 'function)

;;;; Faces

(defface gandalf-title '((t :inherit bold :height 1.2))
  "Face for the pull request title.")
(defface gandalf-heading '((t :inherit (bold font-lock-keyword-face)))
  "Face for section headings.")
(defface gandalf-label '((t :inherit font-lock-constant-face))
  "Face for field labels in the pull request header.")
(defface gandalf-file-header '((t :inherit diff-file-header))
  "Face for file headers in the diff.")
(defface gandalf-diff-hunk-header '((t :inherit diff-hunk-header))
  "Face for hunk headers.")
(defface gandalf-diff-added '((t :inherit diff-added))
  "Face for added lines.")
(defface gandalf-diff-removed '((t :inherit diff-removed))
  "Face for removed lines.")
(defface gandalf-diff-context '((t :inherit diff-context))
  "Face for context lines.")
(defface gandalf-comment-header '((t :inherit (bold font-lock-function-name-face)))
  "Face for comment author lines.")
(defface gandalf-comment-bar '((t :inherit font-lock-comment-face))
  "Face for the bar in front of comments.")
(defface gandalf-suggestion '((t :inherit diff-refine-added))
  "Face for the replacement lines of a suggested change.")
(defface gandalf-hint '((t :inherit shadow :slant italic))
  "Face for hints and secondary information.")
(defface gandalf-reaction '((t :inherit shadow))
  "Face for reactions on comments.")
(defface gandalf-reaction-mine '((t :inherit (bold link) :underline nil))
  "Face for reactions you have made yourself.")
(defface gandalf-good '((t :inherit success))
  "Face for approvals and passing checks.")
(defface gandalf-bad '((t :inherit error))
  "Face for requested changes and failing checks.")
(defface gandalf-pending '((t :inherit warning))
  "Face for pending reviews and checks.")
(defface gandalf-button '((t :inherit (link shadow) :underline t))
  "Face for reply and comment links.")
(defface gandalf-commit-hash '((t :inherit font-lock-constant-face))
  "Face for the hash of the commit shown in a commit buffer.")
(defface gandalf-commit-header-name '((t :inherit font-lock-keyword-face))
  "Face for header names, such as From: and Date:, in a commit buffer.")
(defface gandalf-commit-author '((t :inherit font-lock-function-name-face))
  "Face for the author of the commit shown in a commit buffer.")
(defface gandalf-commit-date '((t :inherit font-lock-string-face))
  "Face for the date of the commit shown in a commit buffer.")
(defface gandalf-commit-subject '((t :inherit bold))
  "Face for the subject of the commit shown in a commit buffer.")
(defface gandalf-commit-message '((t :inherit default))
  "Face for the message of the commit shown in a commit buffer.")

;;;; Buffer state

(defvar-local gandalf--dir nil
  "Local directory used for working tree operations and to run gh in.")
(defvar-local gandalf--host nil
  "GitHub host of the buffer's pull request, or nil for gh's default.")
(defvar-local gandalf--repo nil
  "OWNER/REPO of the buffer's pull request.")
(defvar-local gandalf--generation 0
  "Incremented on each refresh so stale responses can be ignored.")

;;;; Log

(defconst gandalf-log-buffer "*gandalf*"
  "Name of the buffer all gandalf output is written to.")

(define-derived-mode gandalf-log-mode special-mode "Gandalf-Log"
  "Major mode for the gandalf log buffer."
  (setq-local truncate-lines nil))

(defun gandalf--log-insert (text &optional marker)
  "Append TEXT as an entry to the `gandalf-log-buffer'.
The time, followed by MARKER if non-nil, is shown before the entry
as a display-only prefix, so copying the entry gives just TEXT."
  (let* ((buf (get-buffer-create gandalf-log-buffer))
         (head (concat (format-time-string "%H:%M:%S ") marker))
         (prefix (propertize head 'face 'gandalf-hint))
         (indent (make-string (string-width head) ?\s)))
    (with-current-buffer buf
      (unless (derived-mode-p 'gandalf-log-mode)
        (gandalf-log-mode))
      (let* ((inhibit-read-only t)
             (end (point-max))
             (followers (cl-remove-if-not (lambda (w) (= (window-point w) end))
                                          (get-buffer-window-list buf nil t))))
        (save-excursion
          (goto-char end)
          (insert text (if (string-suffix-p "\n" text) "" "\n"))
          (put-text-property end (point) 'line-prefix indent)
          (put-text-property end (point) 'wrap-prefix indent)
          (put-text-property end (save-excursion (goto-char end) (line-end-position))
                             'line-prefix prefix))
        (dolist (w followers)
          (set-window-point w (point-max)))))
    text))

(defun gandalf--log (fmt &rest args)
  "Append a line built from FMT and ARGS to the `gandalf-log-buffer'."
  (gandalf--log-insert (apply #'format fmt args)))

(defun gandalf--log-command (command &optional env input)
  "Log COMMAND, a list of program and arguments, as a runnable shell command.
ENV is a list of VAR=VALUE entries it runs with, and INPUT what it
reads from standard input."
  (gandalf--log-insert (gandalf--command-line command env input) "$ "))

(defun gandalf--message (fmt &rest args)
  "Log a message built from FMT and ARGS and show it in the echo area."
  (message "%s" (apply #'gandalf--log fmt args)))

(defun gandalf--error (fmt &rest args)
  "Log and report an error message built from FMT and ARGS without signaling."
  (let ((text (apply #'format fmt args)))
    (gandalf--log "error: %s" text)
    (message "%s" (propertize (concat "gandalf: " text) 'face 'error))))

;;;###autoload
(defun gandalf-show-log ()
  "Show the buffer gandalf writes all its output to."
  (interactive)
  (let ((buf (get-buffer-create gandalf-log-buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'gandalf-log-mode) (gandalf-log-mode)))
    (display-buffer buf)))

;;;; Running gh asynchronously

(defun gandalf--shell-quote (arg)
  "Quote ARG for a POSIX shell or zsh only if it needs it.
Single quotes are used, so the result stays readable and can be
pasted into a terminal."
  (if (string-match-p "\\`[[:alnum:]_@%+:,./-][[:alnum:]_@%+=:,./-]*\\'" arg)
      arg
    (concat "'" (string-replace "'" "'\\''" arg) "'")))

(defun gandalf--command-line (command &optional env input)
  "Return a shell command line running COMMAND, a list of strings.
ENV is a list of VAR=VALUE entries to set and INPUT, if non-nil, is
piped to its standard input."
  (concat (if input (format "printf %%s %s | " (gandalf--shell-quote input)) "")
          (mapconcat (lambda (e)
                       (let ((i (string-search "=" e)))
                         (concat (substring e 0 (1+ i))
                                 (gandalf--shell-quote (substring e (1+ i))))))
                     env " ")
          (if env " " "")
          (mapconcat #'gandalf--shell-quote command " ")))

(defmacro gandalf--with-live-buffer (buffer &rest body)
  "Run BODY in BUFFER if it is still live."
  (declare (indent 1) (debug t))
  (let ((b (make-symbol "buffer")))
    `(let ((,b ,buffer))
       (when (buffer-live-p ,b)
         (with-current-buffer ,b ,@body)))))

(defun gandalf--parse-json (string)
  "Parse STRING as JSON into alists and lists.  Blank input gives nil."
  (if (string-blank-p string)
      nil
    (json-parse-string string :object-type 'alist :array-type 'list
                       :null-object nil :false-object nil)))

(defun gandalf--json-encode (alist)
  "Encode ALIST as a JSON object, leaving out keys whose value is nil."
  (json-serialize (cl-remove-if-not #'cdr alist)))

(defun gandalf--gh-env (host repo)
  "Return the environment entries that point gh at HOST and REPO."
  (append (and host (list (concat "GH_HOST=" host)))
          (and repo (list (concat "GH_REPO=" (if host (concat host "/" repo) repo))))))

(cl-defun gandalf--gh (args &key input callback errback json
                            (dir (or gandalf--dir default-directory))
                            (host gandalf--host)
                            (repo gandalf--repo))
  "Run gh with ARGS asynchronously and return the process.
INPUT, if non-nil, is written to its standard input.  On success,
CALLBACK is called with the output, parsed as JSON when JSON is
non-nil.  On failure ERRBACK, or `gandalf--error' if nil, is called
with an error message.  DIR is the working directory.  HOST and
REPO (OWNER/REPO) tell gh which repository to use, so it never has
to infer one from a local git checkout.

The command, its exit status and anything it prints on standard
error are written to the `gandalf-log-buffer'."
  (let* ((default-directory (file-name-as-directory
                             (if (file-directory-p dir) (expand-file-name dir) "~/")))
         (env (gandalf--gh-env host repo))
         (process-environment
          (append env
                  '("GH_PROMPT_DISABLED=1" "GH_PAGER=cat" "NO_COLOR=1"
                    "GH_NO_UPDATE_NOTIFIER=1")
                  process-environment))
         (command (cons gandalf-gh-program args))
         (start (float-time))
         (out (generate-new-buffer " *gandalf-gh*" t))
         (err (generate-new-buffer " *gandalf-gh-stderr*" t))
         (errback (or errback (lambda (msg) (gandalf--error "%s" msg))))
         (proc
          (make-process
           :name "gandalf-gh"
           :buffer out
           :stderr err
           :command command
           :connection-type 'pipe
           :coding 'utf-8-unix
           :noquery t
           :sentinel
           (lambda (p _event)
             (unless (process-live-p p)
               ;; The sentinel can run before all output has been read.
               (while (accept-process-output p 0 nil t))
               (let ((ep (get-buffer-process err)))
                 (when (process-live-p ep)
                   (accept-process-output ep 0.1 nil t)))
               (let ((ok (and (eq (process-status p) 'exit)
                              (zerop (process-exit-status p))))
                     (stdout (with-current-buffer out (buffer-string)))
                     (stderr (with-current-buffer err
                               (string-trim (buffer-string)))))
                 (kill-buffer out)
                 (kill-buffer err)
                 ;; The status goes in the display-only prefix, so the
                 ;; entry copies as the complete command.
                 (gandalf--log-insert
                  (gandalf--command-line command env input)
                  (format "%s (%.1fs) $ "
                          (if ok "ok" (format "exit %s" (process-exit-status p)))
                          (- (float-time) start)))
                 (unless (string-empty-p stderr)
                   (gandalf--log-insert stderr "│ "))
                 (condition-case-unless-debug e
                     (cond
                      ((not ok)
                       (funcall errback
                                (if (string-empty-p stderr)
                                    (format "gh %s failed (%s)"
                                            (car args) (process-exit-status p))
                                  stderr)))
                      (callback
                       (funcall callback
                                (if json (gandalf--parse-json stdout) stdout))))
                   (error (funcall errback (error-message-string e))))))))))
    (when gandalf-debug
      (gandalf--log-command command env input))
    (set-process-sentinel (get-buffer-process err) #'ignore)
    (when input
      (process-send-string proc input))
    (process-send-eof proc)
    proc))

(cl-defun gandalf--api (method path &rest keys &key body paginate accept
                               (host gandalf--host) &allow-other-keys)
  "Call the GitHub REST API with METHOD on PATH via `gh api'.
BODY is an alist sent as JSON.  PAGINATE fetches all pages of a list
endpoint and concatenates them.  ACCEPT is the media type to ask
for.  HOST is the GitHub host.  Other KEYS are as for `gandalf--gh'."
  (let ((args (list "api" "-X" method path))
        (callback (plist-get keys :callback)))
    (when accept
      (setq args (append args (list "-H" (concat "Accept: " accept)))))
    (when paginate
      (setq args (append args '("--paginate" "--slurp"))))
    (when body
      (setq args (append args '("--input" "-"))))
    (when host
      (setq args (append args (list "--hostname" host))))
    (cl-remf keys :body)
    (cl-remf keys :paginate)
    (cl-remf keys :accept)
    (cl-remf keys :callback)
    (apply #'gandalf--gh args
           :json t
           :input (and body (gandalf--json-encode body))
           :callback (lambda (res)
                       (when callback
                         (funcall callback (if paginate (apply #'append res) res))))
           keys)))

(defconst gandalf--threads-query
  "query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved viewerCanResolve viewerCanUnresolve
          resolvedBy { login }
          comments(first: 1) { nodes { databaseId } }
        }
      }
    }
  }
}"
  "GraphQL query for the review threads of a pull request.")

(defconst gandalf--reactions-query
  "query($owner: String!, $name: String!, $number: Int!) {
  viewer { login }
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id reactionGroups { ...R }
      comments(last: 100) { nodes { id reactionGroups { ...R } } }
      reviews(last: 100) { nodes { id reactionGroups { ...R } } }
      reviewThreads(first: 100) {
        nodes { comments(first: 100) { nodes { id reactionGroups { ...R } } } }
      }
    }
  }
}
fragment R on ReactionGroup {
  content viewerHasReacted
  reactors(first: 10) { totalCount nodes { ... on User { login } ... on Bot { login } } }
}"
  "GraphQL query for the reactions on a pull request and its comments.")

(defconst gandalf--update-comment-mutations
  '(("IC" . "mutation($id: ID!, $body: String!) {
  updateIssueComment(input: {id: $id, body: $body}) { issueComment { id } } }")
    ("PRRC" . "mutation($id: ID!, $body: String!) {
  updatePullRequestReviewComment(input: {pullRequestReviewCommentId: $id, body: $body}) {
    pullRequestReviewComment { id } } }")
    ("PRR" . "mutation($id: ID!, $body: String!) {
  updatePullRequestReview(input: {pullRequestReviewId: $id, body: $body}) {
    pullRequestReview { id } } }"))
  "GraphQL mutations editing a comment, by the prefix of its node id.")

(defconst gandalf--add-reaction-mutation
  "mutation($id: ID!, $content: ReactionContent!) {
  addReaction(input: {subjectId: $id, content: $content}) { reaction { content } } }"
  "GraphQL mutation adding a reaction.")

(defconst gandalf--remove-reaction-mutation
  "mutation($id: ID!, $content: ReactionContent!) {
  removeReaction(input: {subjectId: $id, content: $content}) { reaction { content } } }"
  "GraphQL mutation removing a reaction.")

(cl-defun gandalf--graphql (query variables &rest keys &key paginate callback
                                  (host gandalf--host) &allow-other-keys)
  "Run the GraphQL QUERY with VARIABLES, an alist, via `gh api graphql'.
With PAGINATE, fetch every page; the query must take $endCursor and
select pageInfo.  CALLBACK gets the parsed result, a list of pages
when PAGINATE.  HOST is the GitHub host.  Other KEYS are as for
`gandalf--gh'."
  (let ((args (list "api" "graphql")))
    (when paginate
      (setq args (append args '("--paginate" "--slurp"))))
    (pcase-dolist (`(,k . ,v) variables)
      (setq args (append args (list (if (stringp v) "-f" "-F")
                                    (format "%s=%s" k v)))))
    (setq args (append args (list "-f" (concat "query=" query))))
    (when host
      (setq args (append args (list "--hostname" host))))
    (cl-remf keys :paginate)
    (cl-remf keys :callback)
    (cl-remf keys :host)
    (apply #'gandalf--gh args :json t :host host
           :callback (lambda (res)
                       (when callback
                         (funcall callback (if paginate res (list res)))))
           keys)))

(defun gandalf--thread-table (pages)
  "Return a table of review threads in the GraphQL result PAGES.
It maps the database id of each thread's first comment to the thread."
  (let ((table (make-hash-table :test 'eql)))
    (dolist (page pages)
      (let-alist page
        (when .errors
          (error "%s" (mapconcat (lambda (e) (alist-get 'message e)) .errors "; ")))
        (dolist (th .data.repository.pullRequest.reviewThreads.nodes)
          (let ((first (car (let-alist th .comments.nodes))))
            (when-let* ((id (alist-get 'databaseId first)))
              (puthash id th table))))))
    table))

(defun gandalf--reaction-table (pages)
  "Return a table mapping node ids to reaction groups in the GraphQL result PAGES."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (page pages)
      (let-alist page
        (when .errors
          (error "%s" (mapconcat (lambda (e) (alist-get 'message e)) .errors "; ")))
        (let-alist .data.repository.pullRequest
          (let ((nodes (append (list `((id . ,.id) (reactionGroups . ,.reactionGroups)))
                               .comments.nodes .reviews.nodes
                               (mapcan (lambda (th) (copy-sequence (let-alist th .comments.nodes)))
                                       .reviewThreads.nodes))))
            (dolist (n nodes)
              (when-let* ((id (alist-get 'id n)))
                (puthash id (alist-get 'reactionGroups n) table)))))
        (when .data.viewer.login
          (puthash :viewer .data.viewer.login table))))
    table))

;;;; Small helpers

(defun gandalf--parse-pr-url (string)
  "Parse STRING as a pull request reference.
Accepts URLs such as https://HOST/OWNER/REPO/pull/N (with or without
a trailing /files and the like), and the short form OWNER/REPO#N.
Return (HOST OWNER/REPO NUMBER), with HOST nil for the short form,
or nil if STRING is not a pull request reference."
  (let ((s (string-trim (or string ""))))
    (cond
     ((string-match "\\`https?://\\([^/]+\\)/\\([^/]+/[^/]+\\)/pulls?/\\([0-9]+\\)\\(?:[/?#].*\\)?\\'" s)
      (list (match-string 1 s) (match-string 2 s) (string-to-number (match-string 3 s))))
     ((string-match "\\`\\([^/ \t]+/[^/# \t]+\\)#\\([0-9]+\\)\\'" s)
      (list nil (match-string 1 s) (string-to-number (match-string 2 s)))))))

(defun gandalf--pr-url-default ()
  "Return a pull request URL near point or in the kill ring, or nil."
  (cl-find-if #'gandalf--parse-pr-url
              (delq nil (list (and (derived-mode-p 'gandalf-list-mode)
                                   (tabulated-list-get-id))
                              (thing-at-point 'url t)
                              (car kill-ring)))))

(defun gandalf--read-pr-url ()
  "Read a pull request URL from the minibuffer."
  (let* ((default (gandalf--pr-url-default))
         (url (read-string (format-prompt "Pull request URL" default) nil nil default)))
    (unless (gandalf--parse-pr-url url)
      (user-error "Not a pull request URL: %s" url))
    url))

(defun gandalf--ago (timestamp)
  "Return TIMESTAMP (ISO 8601) as a short relative time."
  (if (not (stringp timestamp))
      ""
    (let ((secs (condition-case nil
                    (float-time (time-subtract nil (date-to-time timestamp)))
                  (error nil))))
      (cond ((null secs) timestamp)
            ((< secs 60) "just now")
            ((< secs 3600) (format "%dm ago" (/ secs 60)))
            ((< secs 86400) (format "%dh ago" (/ secs 3600)))
            ((< secs (* 86400 30)) (format "%dd ago" (/ secs 86400)))
            ((< secs (* 86400 365)) (format "%dmo ago" (/ secs (* 86400 30))))
            (t (format "%dy ago" (/ secs (* 86400 365))))))))

(defun gandalf--normalize (text)
  "Return TEXT with CRLF line endings turned into LF, or \"\" if nil."
  (string-replace "\r\n" "\n" (or text "")))

(defun gandalf--review-face (decision)
  "Return the face for review DECISION or state."
  (pcase decision
    ("APPROVED" 'gandalf-good)
    ("CHANGES_REQUESTED" 'gandalf-bad)
    ((or "REVIEW_REQUIRED" "PENDING") 'gandalf-pending)
    (_ 'default)))

(defun gandalf--reviewer-states (reviews)
  "Return an alist of (LOGIN . STATE) from REVIEWS, in order of first review.
STATE is each reviewer's latest approval, change request or
dismissal; comment-only reviews do not change it."
  (let (states)
    (dolist (r reviews)
      (let-alist r
        (when (and .author.login
                   (member .state '("APPROVED" "CHANGES_REQUESTED" "DISMISSED")))
          (setf (alist-get .author.login states nil 'remove #'equal) .state))))
    (nreverse states)))

(defun gandalf--review-summary (decision reviews)
  "Return the review DECISION with who approved or requested changes.
REVIEWS are the reviews of the pull request."
  (let* ((states (gandalf--reviewer-states reviews))
         (parts
          (delq nil
                (mapcar
                 (lambda (state)
                   (when-let* ((logins (mapcar #'car (cl-remove-if-not
                                                      (lambda (s) (equal (cdr s) state))
                                                      states))))
                     (concat (propertize (concat (gandalf--humanize state) " by ")
                                         'face (gandalf--review-face state))
                             (mapconcat #'gandalf--user-link logins ", "))))
                 '("APPROVED" "CHANGES_REQUESTED")))))
    (cond
     ((and (member decision '("APPROVED" "CHANGES_REQUESTED")) parts)
      (string-join parts "; "))
     ((or decision parts)
      (let ((d (and decision (not (string-empty-p decision))
                    (propertize (gandalf--humanize decision)
                                'face (gandalf--review-face decision))))
            (p (and parts (string-join parts "; "))))
        (if (and d p) (concat d ", " p) (or d p)))))))

(defun gandalf--humanize (s)
  "Turn an enum string S such as CHANGES_REQUESTED into readable text."
  (if (or (null s) (string-empty-p s))
      ""
    (downcase (string-replace "_" " " s))))

;;;; Diff parsing

(cl-defstruct (gandalf--file (:constructor gandalf--file-create))
  "A file in a pull request diff."
  old new (status "modified") binary lines)

(defun gandalf--file-path (file)
  "Return the path review comments on FILE are attached to."
  (if (equal (gandalf--file-status file) "deleted")
      (gandalf--file-old file)
    (gandalf--file-new file)))

(defun gandalf--strip-diff-path (p)
  "Strip the a/ or b/ prefix and any timestamp from diff path P."
  (setq p (car (split-string p "\t")))
  (cond ((equal p "/dev/null") nil)
        ((string-match "\\`[ab]/" p) (substring p 2))
        (t p)))

(defun gandalf--parse-hunk-header (line)
  "Return (OLD-START . NEW-START) parsed from hunk header LINE, or nil."
  (when (string-match "\\`@@+ -\\([0-9]+\\)\\(?:,[0-9]+\\)? \\+\\([0-9]+\\)" line)
    (cons (string-to-number (match-string 1 line))
          (string-to-number (match-string 2 line)))))

(defun gandalf--parse-diff (text)
  "Parse the multi-file git diff TEXT into a list of `gandalf--file'.
Each file's lines are lists (KIND TEXT OLD-LINE NEW-LINE) where KIND
is one of `hunk', `add', `del', `context' or `meta'."
  (let ((lines (split-string (gandalf--normalize text) "\n"))
        files cur acc (old 0) (new 0) in-hunk)
    (when (equal (car (last lines)) "")
      (setq lines (butlast lines)))
    (cl-flet ((flush ()
                (when cur
                  (setf (gandalf--file-lines cur) (nreverse acc))
                  (push cur files)
                  (setq cur nil acc nil))))
      (dolist (l lines)
        (cond
         ((string-prefix-p "diff --git " l)
          (flush)
          (let ((rest (substring l 11)) o n)
            (if (string-match "\\`a/\\(.*\\) b/\\(.*\\)\\'" rest)
                (setq o (match-string 1 rest) n (match-string 2 rest))
              (setq o rest n rest))
            (setq cur (gandalf--file-create :old o :new n)
                  in-hunk nil)))
         ((null cur))
         ((and (not in-hunk) (string-prefix-p "new file mode" l))
          (setf (gandalf--file-status cur) "added"))
         ((and (not in-hunk) (string-prefix-p "deleted file mode" l))
          (setf (gandalf--file-status cur) "deleted"))
         ((and (not in-hunk) (string-prefix-p "rename from " l))
          (setf (gandalf--file-status cur) "renamed"
                (gandalf--file-old cur) (substring l 12)))
         ((and (not in-hunk) (string-prefix-p "rename to " l))
          (setf (gandalf--file-status cur) "renamed"
                (gandalf--file-new cur) (substring l 10)))
         ((and (not in-hunk) (or (string-prefix-p "Binary files " l)
                                 (string-prefix-p "GIT binary patch" l)))
          (setf (gandalf--file-binary cur) t))
         ((and (not in-hunk) (string-prefix-p "--- " l))
          (when-let* ((p (gandalf--strip-diff-path (substring l 4))))
            (setf (gandalf--file-old cur) p)))
         ((and (not in-hunk) (string-prefix-p "+++ " l))
          (when-let* ((p (gandalf--strip-diff-path (substring l 4))))
            (setf (gandalf--file-new cur) p)))
         ((string-prefix-p "@@" l)
          (when-let* ((start (gandalf--parse-hunk-header l)))
            (setq old (car start) new (cdr start) in-hunk t)
            (push (list 'hunk l nil nil) acc)))
         ((not in-hunk))
         ((string-prefix-p "+" l)
          (push (list 'add (substring l 1) nil new) acc)
          (cl-incf new))
         ((string-prefix-p "-" l)
          (push (list 'del (substring l 1) old nil) acc)
          (cl-incf old))
         ((string-prefix-p "\\" l)
          (push (list 'meta l nil nil) acc))
         (t
          (push (list 'context (if (string-empty-p l) "" (substring l 1)) old new)
                acc)
          (cl-incf old)
          (cl-incf new))))
      (flush))
    (nreverse files)))

;;;; Comments and suggestions

(defun gandalf--threads (comments)
  "Group review COMMENTS into threads.
Return a list of threads, each a list of comments with the root
first, in the order the roots appear in COMMENTS."
  (let ((by-root (make-hash-table :test 'eql))
        (ids (make-hash-table :test 'eql))
        roots)
    (dolist (c comments)
      (puthash (alist-get 'id c) t ids))
    (dolist (c comments)
      (let ((parent (alist-get 'in_reply_to_id c)))
        (if (and parent (gethash parent ids))
            (push c (gethash parent by-root))
          (push c roots))))
    (mapcar (lambda (root)
              (cons root (nreverse (gethash (alist-get 'id root) by-root))))
            (nreverse roots))))

(defconst gandalf--fence-regexp
  "\\`[ \t]*\\(`\\{3,\\}\\|~\\{3,\\}\\)[ \t]*suggestion[ \t]*\\'"
  "Regexp matching the opening fence of a suggested change.")

(defun gandalf--suggestions (body)
  "Return the suggested changes in comment BODY.
Each is a list of replacement lines; an empty list means the
commented lines should be deleted."
  (let ((lines (split-string (gandalf--normalize body) "\n"))
        result)
    (while lines
      (let ((l (pop lines)))
        (when (string-match gandalf--fence-regexp l)
          (let* ((fence (match-string 1 l))
                 (char (substring fence 0 1))
                 (close (concat "\\`[ \t]*" (regexp-quote char)
                                (format "\\{%d,\\}" (length fence)) "[ \t]*\\'"))
                 block closed)
            (while (and lines (not closed))
              (let ((b (pop lines)))
                (if (string-match close b)
                    (setq closed t)
                  (push b block))))
            (when closed
              (push (nreverse block) result))))))
    (nreverse result)))

(defun gandalf--hunk-target-lines (hunk n)
  "Return the last N lines of HUNK that exist in the new file.
HUNK is a comment's diff_hunk, which ends at the commented line."
  (let ((lines (cl-remove-if
                (lambda (l) (or (string-prefix-p "@@" l)
                                (string-prefix-p "-" l)
                                (string-prefix-p "\\" l)))
                (split-string (gandalf--normalize hunk) "\n"))))
    (when (equal (car (last lines)) "")
      (setq lines (butlast lines)))
    (mapcar (lambda (l) (if (string-empty-p l) "" (substring l 1)))
            (last lines n))))

(defun gandalf--find-lines (lines target hint)
  "Return the 0-based index in LINES where TARGET occurs.
When TARGET occurs several times, prefer the occurrence closest to
the 1-based line HINT.  Trailing carriage returns are ignored.
Return nil if TARGET does not occur."
  (let* ((strip (lambda (s) (string-remove-suffix "\r" s)))
         (vec (vconcat (mapcar strip lines)))
         (target (mapcar strip target))
         (n (length target))
         best)
    (when (> n 0)
      (dotimes (i (1+ (- (length vec) n)))
        (when (cl-loop for tl in target
                       for j from i
                       always (equal tl (aref vec j)))
          (when (or (null best)
                    (< (abs (- (1+ i) hint)) (abs (- (1+ best) hint))))
            (setq best i)))))
    best))

(defun gandalf--replace-lines (content target hint replacement)
  "Replace TARGET lines in string CONTENT with REPLACEMENT lines.
HINT is the line where TARGET is expected.  Line endings and the
final newline are preserved.  Return the new content, or nil if
TARGET is not found."
  (let* ((crlf (string-search "\r\n" content))
         (trailing (string-suffix-p "\n" content))
         (body (if trailing (substring content 0 -1) content))
         (lines (and (or trailing (not (string-empty-p body)))
                     (split-string body "\n")))
         (i (gandalf--find-lines lines target hint)))
    (when i
      (let ((out (append (seq-take lines i)
                         (mapcar (lambda (l) (if crlf (concat l "\r") l))
                                 replacement)
                         (seq-drop lines (+ i (length target))))))
        (if (null out)
            ""
          (concat (string-join out "\n") (if trailing "\n" "")))))))

;;;; Pull request list

(defcustom gandalf-list-queries
  '(("created" . "--author=@me")
    ("assigned" . "--assignee=@me")
    ("review" . "--review-requested=@me")
    ("reviewed" . "--reviewed-by=@me"))
  "Searches combined by `gandalf-list-prs'.
Each entry is (ROLE . FLAG) where FLAG is a `gh search prs' option.
ROLE is shown in the list.  By default the list has the pull requests
you created, are assigned, are asked to review and have reviewed;
GitHub drops the review request once you review, so \"reviewed\" keeps
those listed."
  :type '(alist :key-type string :value-type string))

(defvar-local gandalf--search nil
  "Extra search terms of the pull request list.")
(defvar-local gandalf--state "open"
  "State filter of the pull request list.")

(defvar-keymap gandalf-list-mode-map
  :doc "Keymap for `gandalf-list-mode'."
  "RET" #'gandalf-list-view-pr
  "s" #'gandalf-list-set-search
  "f" #'gandalf-list-set-state
  "l" #'gandalf-list-toggle-long
  "o" #'gandalf-list-browse
  "w" #'gandalf-copy-uri
  "$" #'gandalf-show-log)

(define-derived-mode gandalf-list-mode tabulated-list-mode "Gandalf-PRs"
  "Major mode listing GitHub pull requests.

\\{gandalf-list-mode-map}"
  (setq tabulated-list-format
        [("Repository" 28 t)
         ("#" 6 gandalf--list-sort-number :right-align t)
         ("Title" 55 t)
         ("Author" 16 t)
         ("Role" 16 t)
         ("Updated" 10 gandalf--list-sort-updated)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key '("Updated" . nil))
  (setq-local revert-buffer-function (lambda (&rest _) (gandalf-list-refresh)))
  (tabulated-list-init-header))

(defun gandalf--list-sort-number (a b)
  "Sort list entries A and B by pull request number."
  (< (get-text-property 0 'gandalf-number (aref (cadr a) 1))
     (get-text-property 0 'gandalf-number (aref (cadr b) 1))))

(defun gandalf--list-sort-updated (a b)
  "Sort list entries A and B with the most recently updated first."
  (string> (or (get-text-property 0 'gandalf-updated (aref (cadr a) 5)) "")
           (or (get-text-property 0 'gandalf-updated (aref (cadr b) 5)) "")))

;;;###autoload
(defun gandalf-list-prs ()
  "List the pull requests you have created, been assigned or review.
They are found with `gh search prs' across every repository on
your GitHub host, so this works from any directory.  See
`gandalf-list-queries' for what is included."
  (interactive)
  (let ((dir default-directory)
        (buf (get-buffer-create "*gandalf: pull requests*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'gandalf-list-mode)
        (gandalf-list-mode)
        (setq gandalf--search gandalf-default-search))
      (setq gandalf--dir dir)
      (gandalf-list-refresh))
    (pop-to-buffer-same-window buf)))

(defun gandalf--list-state-args ()
  "Return `gh search prs' arguments for the list's state filter."
  (pcase gandalf--state
    ("open" '("--state=open"))
    ("closed" '("--state=closed" "--merged=false"))
    ("merged" '("--merged"))
    (_ nil)))

(defun gandalf-list-refresh ()
  "Fetch the pull request list again."
  (interactive nil gandalf-list-mode)
  (let* ((buf (current-buffer))
         (gen (cl-incf gandalf--generation))
         (pending (length gandalf-list-queries))
         (by-url (make-hash-table :test 'equal))
         order
         failed)
    (setq mode-line-process " loading…")
    (force-mode-line-update)
    (pcase-dolist (`(,role . ,flag) gandalf-list-queries)
      (gandalf--gh
       (append (list "search" "prs" flag
                     "--limit" (number-to-string gandalf-pr-limit)
                     "--json" "number,title,repository,author,isDraft,state,updatedAt,url")
               (gandalf--list-state-args)
               (unless (string-blank-p (or gandalf--search ""))
                 (split-string-shell-command gandalf--search)))
       :json t
       :callback
       (lambda (prs)
         (gandalf--with-live-buffer buf
           (when (and (= gen gandalf--generation) (not failed))
             (dolist (pr prs)
               (let* ((url (alist-get 'url pr))
                      (seen (gethash url by-url)))
                 (if seen
                     (setcdr seen (append (cdr seen) (list role)))
                   (push url order)
                   (puthash url (list pr role) by-url))))
             (when (zerop (cl-decf pending))
               (setq tabulated-list-entries
                     (mapcar (lambda (url)
                               (let ((e (gethash url by-url)))
                                 (gandalf--list-entry
                                  (car e)
                                  ;; Searches finish in any order; show
                                  ;; roles in the configured order.
                                  (cl-remove-if-not
                                   (lambda (r) (member r (cdr e)))
                                   (mapcar #'car gandalf-list-queries)))))
                             (nreverse order)))
               (setq mode-line-process (gandalf--list-status))
               (tabulated-list-print t)
               (gandalf--message "%d %s pull requests"
                                 (length tabulated-list-entries) gandalf--state)))))
       :errback
       (lambda (msg)
         (gandalf--with-live-buffer buf
           (when (and (= gen gandalf--generation) (not failed))
             (setq failed t
                   mode-line-process " error")
             (force-mode-line-update)
             (gandalf--error "%s" msg))))))))

(defun gandalf--list-status ()
  "Return the mode line status of the pull request list."
  (format " [%s%s]" gandalf--state
          (if (string-blank-p (or gandalf--search ""))
              "" (concat " " gandalf--search))))

(defun gandalf--list-entry (pr roles)
  "Return a `tabulated-list-entries' entry for PR found by ROLES."
  (let-alist pr
    (list .url
          (vector (or .repository.nameWithOwner "")
                  (propertize (number-to-string .number) 'face 'gandalf-label
                              'gandalf-number .number)
                  (let ((closed (and .state (not (equal (downcase .state) "open")))))
                    (propertize (concat (cond (closed (format "[%s] " (downcase .state)))
                                              (.isDraft "[draft] "))
                                        .title)
                                'face (if (or closed .isDraft) 'gandalf-hint 'default)))
                  (or .author.login "")
                  (string-join roles ", ")
                  (propertize (gandalf--ago .updatedAt) 'face 'gandalf-hint
                              'gandalf-updated .updatedAt)))))

(defun gandalf-list-set-search (query)
  "Narrow the pull request list with extra GitHub search terms QUERY.
For example \"repo:OWNER/REPO\" or \"label:bug\"."
  (interactive (list (read-string "Extra search terms (e.g. repo:owner/name): "
                                  gandalf--search))
               gandalf-list-mode)
  (setq gandalf--search query)
  (gandalf-list-refresh))

(defun gandalf-list-set-state (state)
  "Show pull requests in STATE."
  (interactive (list (completing-read "State: " '("open" "closed" "merged" "all")
                                      nil t nil nil gandalf--state))
               gandalf-list-mode)
  (setq gandalf--state state)
  (gandalf-list-refresh))

(defun gandalf-list-toggle-long ()
  "Toggle between listing only open pull requests and all of them.
The long list also shows merged and closed pull requests."
  (interactive nil gandalf-list-mode)
  (gandalf-list-set-state (if (equal gandalf--state "open") "all" "open")))

(defun gandalf-list-view-pr ()
  "Open the pull request at point."
  (interactive nil gandalf-list-mode)
  (gandalf-view-pr (or (tabulated-list-get-id) (user-error "No pull request at point"))
                   gandalf--dir))

(defun gandalf-list-browse ()
  "Open the pull request at point in a web browser."
  (interactive nil gandalf-list-mode)
  (browse-url (or (tabulated-list-get-id) (user-error "No pull request at point"))))

;;;; Pull request buffer

(defvar-local gandalf--number nil "Number of the pull request shown.")
(defvar-local gandalf--pr nil "Pull request details from `gh pr view'.")
(defvar-local gandalf--files nil "Parsed diff, a list of `gandalf--file'.")
(defvar-local gandalf--raw-diff nil "The pull request diff as text.")
(defvar-local gandalf--comments nil "Review comments from the REST API.")
(defvar-local gandalf--folded nil "Keys of folded sections.")
(defvar-local gandalf--unfolded nil
  "Keys of sections the user unfolded that would start folded.")
(defvar-local gandalf--auto-folded nil
  "Keys of threads folded because they are resolved, not by the user.
Such a thread is unfolded again when it becomes unresolved.")
(defvar-local gandalf--thread-info nil
  "Hash table mapping the id of a thread's first comment to its GraphQL data.
The data has the keys id, isResolved, viewerCanResolve,
viewerCanUnresolve and resolvedBy.")
(defvar-local gandalf--html nil
  "Hash table mapping markdown bodies to the HTML GitHub rendered them as.")
(defvar-local gandalf--reactions nil
  "Hash table mapping GraphQL node ids to their reaction groups.")

(defconst gandalf--full-media-type "application/vnd.github.full+json"
  "Media type making the REST API include rendered `body_html'.")

(defconst gandalf--pr-fields
  (concat "number,title,body,author,state,isDraft,url,headRefName,headRefOid,"
          "baseRefName,reviewDecision,mergeable,mergeStateStatus,additions,deletions,changedFiles,"
          "reviewRequests,reviews,comments,labels,statusCheckRollup,createdAt,"
          "updatedAt,headRepository,headRepositoryOwner,commits,id")
  "Fields requested from `gh pr view'.")

(defvar-keymap gandalf-pr-mode-map
  :doc "Keymap for `gandalf-pr-mode'."
  "TAB" #'gandalf-toggle-section
  "n" #'gandalf-next-section
  "p" #'gandalf-previous-section
  "M-n" #'gandalf-next-thread
  "M-p" #'gandalf-previous-thread
  "N" #'gandalf-next-unresolved
  "P" #'gandalf-previous-unresolved
  "RET" #'gandalf-visit
  "c" #'gandalf-comment
  "r" #'gandalf-reply
  "C" #'gandalf-conversation-comment
  "e" #'gandalf-edit-description
  "s" #'gandalf-submit-review
  "A" #'gandalf-apply-suggestion
  "R" #'gandalf-toggle-resolved
  "+" #'gandalf-react
  "E" #'gandalf-edit-comment
  "v" #'gandalf-request-review
  "V" #'gandalf-agent-review
  "k" #'gandalf-checkout
  "M" #'gandalf-merge
  "o" #'gandalf-browse
  "w" #'gandalf-copy-uri
  "$" #'gandalf-show-log
  "?" #'gandalf-dispatch)

(define-derived-mode gandalf-pr-mode special-mode "Gandalf-PR"
  "Major mode for reviewing a GitHub pull request.

\\{gandalf-pr-mode-map}"
  (setq-local revert-buffer-function (lambda (&rest _) (gandalf-refresh)))
  (setq-local truncate-lines t)
  (add-hook 'post-command-hook #'gandalf--show-reactors nil t)
  (add-to-invisibility-spec '(gandalf-fold . t)))

;;;###autoload
(defun gandalf-view-pr (url &optional dir)
  "Show the pull request at URL for review.
URL is like https://github.com/OWNER/REPO/pull/123; OWNER/REPO#123
also works and uses gh's default host.  The data is fetched with
gh, so no local checkout is needed.  DIR, defaulting to
`default-directory', is where a local checkout is looked for when
applying suggestions locally or visiting files."
  (interactive (list (gandalf--read-pr-url)))
  (pcase-let* ((`(,host ,repo ,number)
                (or (gandalf--parse-pr-url url)
                    (user-error "Not a pull request URL: %s" url)))
               (dir (or dir default-directory))
               (buf (get-buffer-create (format "*gandalf: %s#%d*" repo number))))
    (with-current-buffer buf
      (unless (derived-mode-p 'gandalf-pr-mode)
        (gandalf-pr-mode))
      (setq gandalf--dir dir
            gandalf--host host
            gandalf--repo repo
            gandalf--number number)
      (gandalf-refresh))
    (pop-to-buffer-same-window buf)))

(defun gandalf-refresh ()
  "Fetch the pull request again and redisplay it.
The pull request, its diff and its review comments are required.
The rendered HTML of the description, reviews and conversation is
fetched alongside; if that fails the raw markdown is shown."
  (interactive nil gandalf-pr-mode)
  (let* ((buf (current-buffer))
         (gen (cl-incf gandalf--generation))
         (n (number-to-string gandalf--number))
         (base (format "repos/%s" gandalf--repo))
         (html (and gandalf-render-markdown t))
         (results (make-vector 8 nil))
         (pending (if html 8 5))
         failed)
    (setq mode-line-process " loading…")
    (force-mode-line-update)
    (when (= (buffer-size) 0)
      (let ((inhibit-read-only t))
        (insert (propertize "Loading…" 'face 'gandalf-hint))))
    (cl-flet* ((done (i value)
                 (gandalf--with-live-buffer buf
                   (when (and (= gen gandalf--generation) (not failed))
                     (aset results i value)
                     (when (zerop (cl-decf pending))
                       (setq gandalf--pr (aref results 0)
                             gandalf--raw-diff (aref results 1)
                             gandalf--files (gandalf--parse-diff (aref results 1))
                             gandalf--comments (aref results 2)
                             gandalf--html (gandalf--html-table
                                            (cons (aref results 3)
                                                  (append (aref results 4) (aref results 5))))
                             gandalf--thread-info (or (aref results 6)
                                                      (make-hash-table :test 'eql))
                             gandalf--reactions (aref results 7)
                             mode-line-process nil)
                       (gandalf--render)))))
               (fail (msg)
                 (gandalf--with-live-buffer buf
                   (when (and (= gen gandalf--generation) (not failed))
                     (setq failed t
                           mode-line-process " error")
                     (force-mode-line-update)
                     (gandalf--error "%s" msg))))
               (optional (i what)
                 (lambda (msg)
                   (gandalf--log "%s unavailable: %s" what msg)
                   (done i nil))))
      (gandalf--gh (list "pr" "view" n "--json" gandalf--pr-fields)
                   :json t
                   :callback (lambda (pr) (done 0 pr))
                   :errback #'fail)
      (gandalf--gh (list "pr" "diff" n "--color" "never")
                   :callback (lambda (d) (done 1 d))
                   :errback #'fail)
      (gandalf--api "GET" (format "%s/pulls/%s/comments?per_page=100" base n)
                    :paginate t
                    :accept (and html gandalf--full-media-type)
                    :callback (lambda (cs) (done 2 cs))
                    :errback #'fail)
      (when html
        (gandalf--api "GET" (format "%s/pulls/%s" base n)
                      :accept gandalf--full-media-type
                      :callback (lambda (pr) (done 3 pr))
                      :errback (optional 3 "rendered markdown"))
        (gandalf--api "GET" (format "%s/issues/%s/comments?per_page=100" base n)
                      :paginate t
                      :accept gandalf--full-media-type
                      :callback (lambda (cs) (done 4 cs))
                      :errback (optional 4 "rendered markdown"))
        (gandalf--api "GET" (format "%s/pulls/%s/reviews?per_page=100" base n)
                      :paginate t
                      :accept gandalf--full-media-type
                      :callback (lambda (rs) (done 5 rs))
                      :errback (optional 5 "rendered markdown")))
      (pcase-let ((`(,owner ,name) (split-string gandalf--repo "/")))
        (gandalf--graphql gandalf--threads-query
                          `((owner . ,owner) (name . ,name) (number . ,gandalf--number))
                          :paginate t
                          :callback (lambda (pages) (done 6 (gandalf--thread-table pages)))
                          :errback (optional 6 "thread resolution state"))
        (gandalf--graphql gandalf--reactions-query
                          `((owner . ,owner) (name . ,name) (number . ,gandalf--number))
                          :callback (lambda (pages) (done 7 (gandalf--reaction-table pages)))
                          :errback (optional 7 "reactions"))))))

(defun gandalf--body-key (body)
  "Return the key BODY is looked up by in `gandalf--html'."
  (string-trim (gandalf--normalize body)))

(defun gandalf--html-table (items)
  "Return a table mapping the `body' of ITEMS to their `body_html'."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (item items)
      (let ((body (alist-get 'body item))
            (html (alist-get 'body_html item)))
        (when (and body html)
          (puthash (gandalf--body-key body) html table))))
    table))

;;;;; Markdown

(defvar-keymap gandalf-link-map
  :doc "Keymap for links in rendered descriptions and comments."
  :parent shr-map
  "TAB" #'gandalf-toggle-section
  "<backtab>" nil
  "v" #'gandalf-request-review)

(defun gandalf--mode-for-language (lang)
  "Return a major mode for the code block language LANG, or nil."
  (when (and lang (not (string-empty-p lang)))
    (let ((name (downcase lang)))
      (or (gandalf--mode-for-path (concat "x." name))
          (cl-find-if #'fboundp
                      (mapcar #'intern (list (concat name "-ts-mode")
                                             (concat name "-mode"))))))))

(defun gandalf--dom-text (dom)
  "Return all the text inside DOM."
  (if (fboundp 'dom-inner-text)
      (dom-inner-text dom)
    (with-no-warnings (dom-texts dom ""))))

(defun gandalf--shr-code-block (text lang)
  "Insert code block TEXT written in LANG."
  (let ((lines (split-string (string-trim-right text "\n+") "\n")))
    (setq lines
          (cond ((equal lang "suggestion")
                 (mapcar (lambda (l) (propertize l 'face 'gandalf-suggestion)) lines))
                ((and gandalf-syntax-highlighting (gandalf--mode-for-language lang))
                 (condition-case-unless-debug nil
                     (gandalf--fontify-lines lines (gandalf--mode-for-language lang))
                   (error lines)))
                (t lines)))
    (shr-ensure-newline)
    (when (equal lang "suggestion")
      (insert (propertize "Suggested change:" 'face 'gandalf-hint) "\n"))
    (let ((start (point)))
      (insert (string-join lines "\n") "\n")
      (add-face-text-property start (point) 'fixed-pitch t))
    (shr-ensure-newline)))

(defun gandalf--shr-tag-pre (dom)
  "Render the pre element DOM, highlighting its code."
  (gandalf--shr-code-block (gandalf--dom-text dom) (dom-attr dom 'lang)))

(defun gandalf--shr-tag-div (dom)
  "Render the div element DOM; GitHub wraps highlighted code in one."
  (let ((class (or (dom-attr dom 'class) "")))
    (cond
     ((string-match-p "\\bjs-suggested-changes-blob\\b" class)
      (gandalf--shr-suggested-changes dom))
     ((and (string-match "\\bhighlight-source-\\([[:alnum:]+#_-]+\\)" class)
           (dom-by-tag dom 'pre))
      (gandalf--shr-code-block (gandalf--dom-text (car (dom-by-tag dom 'pre)))
                               (match-string 1 class)))
     (t (shr-tag-div dom)))))

(defun gandalf--shr-suggested-changes (dom)
  "Render DOM, GitHub's diff table for a suggested change."
  (shr-ensure-newline)
  (insert (propertize "Suggested change:" 'face 'gandalf-hint) "\n")
  (let ((start (point)))
    (dolist (td (dom-by-tag dom 'td))
      (let ((class (or (dom-attr td 'class) "")))
        (when (string-match-p "\\bblob-code-inner\\b" class)
          (let ((text (string-trim-right (gandalf--dom-text td) "\n+")))
            (insert
             (cond ((string-match-p "\\bblob-code-deletion\\b" class)
                    (propertize (concat "-" text) 'face 'gandalf-diff-removed))
                   ((string-match-p "\\bblob-code-addition\\b" class)
                    (propertize (concat "+" text) 'face 'gandalf-suggestion))
                   (t (concat " " text)))
             "\n")))))
    (add-face-text-property start (point) 'fixed-pitch t))
  (shr-ensure-newline))

(defun gandalf--shr-tag-input (dom)
  "Render the input element DOM, as used for task list checkboxes."
  (when (equal (dom-attr dom 'type) "checkbox")
    (insert (if (dom-attr dom 'checked) "☑ " "☐ "))))

(defun gandalf--shr-tag-details (dom)
  "Render the details element DOM with its summary first.
The summary and the end are marked so `gandalf--fold-details' can
make the rest foldable under the summary, starting folded unless
DOM has the open attribute, as in a browser."
  (let ((summary (car (dom-by-tag dom 'summary)))
        ;; A fresh cons per element, told apart with `eq'.
        (id (cons (and (dom-attr dom 'open) t) nil)))
    (shr-ensure-newline)
    (when summary
      (let ((start (point)))
        (insert "▸ ")
        (shr-generic summary)
        (add-face-text-property start (point) 'bold t)
        (put-text-property start (point) 'gandalf-details id))
      (shr-ensure-newline))
    (dolist (child (dom-children dom))
      (unless (eq child summary)
        (if (stringp child) (shr-insert child) (shr-descend child))))
    (shr-ensure-newline)
    (when (and summary (> (point) (point-min)))
      (put-text-property (1- (point)) (point) 'gandalf-details-end id))))

(defun gandalf--fold-details (start end)
  "Make the details elements rendered between START and END foldable.
Closed ones start folded, unless the user has unfolded them."
  (save-excursion
    (goto-char start)
    (let (match)
      (while (setq match (text-property-search-forward 'gandalf-details nil nil t))
        (let* ((id (prop-match-value match))
               (hstart (save-excursion (goto-char (prop-match-beginning match))
                                       (line-beginning-position)))
               (bstart (save-excursion (goto-char (prop-match-end match))
                                       (min end (1+ (line-end-position)))))
               (close (let ((p bstart))
                        (while (and p (< p end)
                                    (not (eq (get-text-property p 'gandalf-details-end) id)))
                          (setq p (next-single-property-change p 'gandalf-details-end nil end)))
                        (and p (< p end) p)))
               (bend (if close (1+ close) end))
               (key (format "details:%s" (md5 (buffer-substring-no-properties hstart bend)))))
          (unless (or (car id) (member key gandalf--unfolded) (member key gandalf--folded))
            (push key gandalf--folded))
          (gandalf--make-foldable key hstart bstart bend))))))

(defun gandalf--render-html (html)
  "Return HTML rendered by `shr' as a string with text properties."
  (with-temp-buffer
    (let ((dom (with-temp-buffer
                 (insert html)
                 (libxml-parse-html-region (point-min) (point-max))))
          (shr-width gandalf-markdown-width)
          (shr-max-width gandalf-markdown-width)
          (shr-use-fonts nil)
          (shr-use-colors nil)
          (shr-inhibit-images t)
          (shr-external-rendering-functions
           (append '((pre . gandalf--shr-tag-pre)
                     (div . gandalf--shr-tag-div)
                     (input . gandalf--shr-tag-input)
                     (details . gandalf--shr-tag-details))
                   shr-external-rendering-functions)))
      (shr-insert-document dom))
    ;; Use a link map that leaves TAB for folding.
    (let ((pos (point-min)))
      (while (setq pos (text-property-not-all pos (point-max) 'keymap nil))
        (let ((end (or (next-single-property-change pos 'keymap) (point-max))))
          (when (eq (get-text-property pos 'keymap) shr-map)
            (put-text-property pos end 'keymap gandalf-link-map))
          (setq pos end))))
    (string-trim (buffer-string) "[ \t\n]+" "[ \t\n]+")))

(defun gandalf--markdown (body &optional html)
  "Return BODY for display, rendered from HTML when possible.
HTML defaults to the rendering of BODY in `gandalf--html'."
  (let ((html (or html (and gandalf--html (gethash (gandalf--body-key body) gandalf--html)))))
    (or (and gandalf-render-markdown html
             (condition-case-unless-debug e
                 (gandalf--render-html html)
               (error (gandalf--log "rendering markdown failed: %s"
                                    (error-message-string e))
                      nil)))
        (gandalf--fontify-body (gandalf--body-key body)))))

;;;;; Syntax highlighting

(defun gandalf--mode-for-path (path)
  "Return the major mode `auto-mode-alist' gives for PATH, or nil.
This follows the lookup done by `set-auto-mode'."
  (let ((name (file-name-sans-versions path))
        mode)
    (while name
      (let ((entry (or (let ((case-fold-search nil))
                         (assoc-default name auto-mode-alist #'string-match))
                       (and auto-mode-case-fold
                            (let ((case-fold-search t))
                              (assoc-default name auto-mode-alist #'string-match))))))
        (if (and (consp entry) (cadr entry))
            ;; (FUNCTION t): strip the matched suffix (e.g. ".gz") and retry.
            (progn
              (setq mode (or (car entry) mode))
              (setq name (substring name 0 (match-beginning 0))))
          (setq mode (or (if (consp entry) (car entry) entry) mode)
                name nil))))
    (and mode (symbolp mode) (fboundp mode) mode)))

(defvar gandalf--fontify-buffers nil
  "Alist of (MODE . BUFFER) used to fontify diff code.")

(defun gandalf--fontify-buffer (mode)
  "Return a hidden buffer in major MODE for fontifying code."
  (let ((buf (alist-get mode gandalf--fontify-buffers)))
    (unless (buffer-live-p buf)
      (setq buf (generate-new-buffer (format " *gandalf-fontify-%s*" mode) t))
      (with-current-buffer buf
        ;; Delaying the mode hooks keeps things like LSP clients from
        ;; starting in this throwaway buffer.
        (let ((inhibit-message t)
              (message-log-max nil))
          (delay-mode-hooks (funcall mode))))
      (setf (alist-get mode gandalf--fontify-buffers) buf))
    buf))

(defun gandalf--fontify-lines (lines mode)
  "Return LINES fontified by major MODE, as a list of strings."
  (with-current-buffer (gandalf--fontify-buffer mode)
    (let ((inhibit-read-only t)
          (inhibit-modification-hooks t))
      (erase-buffer)
      (insert (string-join lines "\n"))
      (font-lock-ensure)
      (let ((result (split-string (buffer-string) "\n")))
        (if (= (length result) (length lines)) result lines)))))

(defun gandalf--highlight-file (file)
  "Return FILE's diff lines with their text syntax highlighted.
The old side (removed and context lines) and the new side (added and
context lines) are fontified separately so each is valid code."
  (let* ((lines (gandalf--file-lines file))
         (mode (and gandalf-syntax-highlighting
                    (not (gandalf--file-binary file))
                    (<= (length lines) gandalf-syntax-highlighting-max-lines)
                    (gandalf--mode-for-path (gandalf--file-path file)))))
    (if (null mode)
        lines
      (condition-case-unless-debug nil
          (let* ((old (cl-remove-if-not (lambda (l) (memq (car l) '(context del))) lines))
                 (new (cl-remove-if-not (lambda (l) (memq (car l) '(context add))) lines))
                 (old-text (gandalf--fontify-lines (mapcar #'cadr old) mode))
                 (new-text (gandalf--fontify-lines (mapcar #'cadr new) mode)))
            (mapcar (lambda (l)
                      (pcase (car l)
                        ('del (cons 'del (cons (pop old-text) (cddr l))))
                        ('add (cons 'add (cons (pop new-text) (cddr l))))
                        ('context (pop old-text)
                                  (cons 'context (cons (pop new-text) (cddr l))))
                        (_ l)))
                    lines))
        (error lines)))))

;;;;; Rendering

(defun gandalf--button (label action &optional help)
  "Insert a button showing LABEL that calls ACTION with no arguments.
HELP is shown as its tooltip."
  (insert-text-button (concat "[" label "]")
                      'face 'gandalf-button
                      'follow-link t
                      'help-echo (or help label)
                      'action (lambda (_) (funcall action))))

(defun gandalf--react-button ()
  "Insert a button adding a reaction to the comment or review it is in."
  (insert " ")
  (gandalf--button "React" #'gandalf--react-at-point "Add or remove a reaction"))

(defun gandalf--gutter (old new)
  "Return the line number gutter for OLD and NEW line numbers."
  (when gandalf-show-line-numbers
    (propertize (format "%4s %4s " (or old "") (or new "")) 'face 'line-number)))

(defun gandalf--comment-prefix ()
  "Return the `line-prefix' for comment lines."
  (concat (gandalf--gutter nil nil) (propertize "  ┃ " 'face 'gandalf-comment-bar)))

(defun gandalf--insert-indented (text prefix &rest props)
  "Insert TEXT followed by a newline, displayed with PREFIX before each line.
PROPS are added as text properties."
  (let ((start (point)))
    (insert text "\n")
    (add-text-properties start (point)
                         (append (list 'line-prefix prefix 'wrap-prefix prefix) props))
    (gandalf--fold-details start (point))))

(defun gandalf--section (key heading body-fn)
  "Insert a foldable section identified by KEY.
HEADING is inserted on its own line and BODY-FN is called to insert
the body.  Folded state is kept in `gandalf--folded'."
  (let ((hstart (point)))
    (insert heading "\n")
    (put-text-property hstart (1+ hstart) 'gandalf-stop t)
    (let ((bstart (point)))
      (funcall body-fn)
      (gandalf--make-foldable key hstart bstart (point)))))

(defun gandalf--make-foldable (key hstart bstart end)
  "Make the text from BSTART to END fold under the heading at HSTART.
KEY identifies the block in `gandalf--folded'.  The heading runs
from HSTART to BSTART, which must be at the start of a line."
  (when (> end bstart)
    (let ((ov (make-overlay (1- bstart) (1- end))))
      (overlay-put ov 'gandalf-section key)
      (overlay-put ov 'evaporate t)
      (overlay-put ov 'before-string nil)
      (when (member key gandalf--folded)
        (gandalf--fold ov t))
      (put-text-property hstart bstart 'gandalf-fold ov))))

(defun gandalf--fold (ov fold)
  "Fold the block of overlay OV if FOLD is non-nil, else unfold it."
  (overlay-put ov 'invisible (and fold 'gandalf-fold))
  (overlay-put ov 'after-string (and fold (propertize " …" 'face 'gandalf-hint))))

(defun gandalf--insert-block (key heading-fn body-fn)
  "Insert a foldable block identified by KEY.
HEADING-FN inserts its first line, including the newline, and
BODY-FN the rest."
  (let ((hstart (point)))
    (funcall heading-fn)
    (let ((bstart (point)))
      (funcall body-fn)
      (gandalf--make-foldable key hstart bstart (point)))))

(defun gandalf--render ()
  "Redisplay the pull request from the buffer's data."
  (add-hook 'post-command-hook #'gandalf--show-reactors nil t)
  (let ((inhibit-read-only t)
        (positions (gandalf--save-positions)))
    (delete-all-overlays)
    (erase-buffer)
    (let-alist gandalf--pr
      (gandalf--insert-header)
      (gandalf--section "description" (propertize "Description" 'face 'gandalf-heading)
                        (lambda ()
                          (gandalf--insert-indented
                           (if (string-blank-p (or .body ""))
                               (propertize "No description provided." 'face 'gandalf-hint)
                             (gandalf--markdown .body))
                           "  ")
                          (gandalf--insert-reactions .id "  ")
                          (insert "  ")
                          (gandalf--button "Edit description" #'gandalf-edit-description
                                           "Edit the description of this pull request")
                          (insert " ")
                          (gandalf--button "React" #'gandalf--react-at-point
                                           "Add or remove a reaction on the pull request")
                          (insert "\n")))
      (insert "\n")
      (gandalf--insert-checks .statusCheckRollup)
      (gandalf--insert-reviews .reviews)
      (gandalf--insert-conversation .comments)
      (let ((unplaced (gandalf--insert-files (gandalf--threads gandalf--comments))))
        (when unplaced
          (insert "\n")
          (gandalf--section
           "outdated"
           (propertize (format "Outdated comments (%d)" (length unplaced))
                       'face 'gandalf-heading)
           (lambda () (mapc #'gandalf--insert-outdated-thread unplaced)))))
      (gandalf--insert-commits .commits))
    (gandalf--restore-positions positions)))

;;;;; Commits

(defun gandalf--insert-commits (commits)
  "Insert the section listing the pull request's COMMITS."
  (when commits
    (insert "\n")
    (gandalf--section
     "commits"
     (propertize (format "Commits (%d)" (length commits)) 'face 'gandalf-heading)
     (lambda ()
       (dolist (c commits)
         (let-alist c
           (let ((start (point))
                 (author (let-alist (car .authors)
                           (cond ((and .login (not (string-empty-p .login))) .login)
                                 (.name)
                                 (t "")))))
             (insert "  ")
             (insert-text-button (substring (or .oid "") 0 (min 7 (length .oid)))
                                 'face 'gandalf-button
                                 'follow-link t
                                 'help-echo "Show this commit"
                                 'action (lambda (_) (gandalf--open-commit c)))
             (insert " " (or .messageHeadline "")
                     " " (propertize (concat author
                                             (if (string-empty-p author) "" " ")
                                             (gandalf--ago (or .committedDate .authoredDate)))
                                     'face 'gandalf-hint)
                     "\n")
             (add-text-properties
              start (point)
              (list 'gandalf-commit c
                    'gandalf-uri (format "%s/%s/commit/%s"
                                         (gandalf--web-base) gandalf--repo .oid))))))))))

(defvar-local gandalf--commit nil "The commit shown in a commit buffer.")
(defvar-local gandalf--commit-web-base nil "Web URL of the host of the commit shown.")

(defvar-keymap gandalf-commit-mode-map
  :doc "Keymap for `gandalf-commit-mode', on top of `diff-mode-map'."
  "C-c C-o" #'gandalf-commit-browse
  "C-c C-w" #'gandalf-commit-copy-uri)

(defvar-keymap gandalf-commit-read-only-map
  :doc "Short keys of `gandalf-commit-mode'.
They add to the keys of read-only `diff-mode' buffers, as in
`vc-diff', such as n/p for hunks, N/P for files and RET to visit the
source."
  ;; Not `diff-read-only-map' by name: older Emacsen lack it, but every
  ;; `diff-mode' registers its read-only map under this minor mode.
  :parent (cdr (assq 'diff-mode-read-only minor-mode-map-alist))
  "q" #'gandalf-commit-quit
  "g" #'gandalf-commit-refresh)

(defvar-local gandalf--commit-preamble-end nil
  "End of the headers and message before the diff in a commit buffer.")

(defun gandalf--commit-find-preamble-end ()
  "Return where the headers and message of the patch shown end.
That is the --- line before the diffstat, or else the first diff."
  (save-excursion
    (goto-char (point-min))
    (when (looking-at-p "From [0-9a-f]+ ")
      (let ((diff (if (re-search-forward "^diff " nil t)
                      (match-beginning 0)
                    (point-max))))
        (goto-char diff)
        (if (re-search-backward "^---$" nil t) (match-beginning 0) diff)))))

(defun gandalf--commit-preamble-matcher (regexp)
  "Return a font-lock matcher for REGEXP before the diff only."
  (lambda (limit)
    (when gandalf--commit-preamble-end
      (re-search-forward regexp (min limit gandalf--commit-preamble-end) t))))

(defun gandalf--commit-message-matcher (limit)
  "Match the preamble from point to LIMIT, so diff faces are undone there."
  (when (and gandalf--commit-preamble-end (< (point) gandalf--commit-preamble-end))
    (let ((end (min limit gandalf--commit-preamble-end)))
      (set-match-data (list (point) end))
      (goto-char end)
      t)))

(defvar gandalf--commit-font-lock-keywords
  `((gandalf--commit-message-matcher (0 'gandalf-commit-message t))
    (,(gandalf--commit-preamble-matcher "^\\(From\\) \\([0-9a-f]+\\) \\(.*\\)$")
     (1 'gandalf-commit-header-name t)
     (2 'gandalf-commit-hash t)
     (3 'gandalf-hint t))
    (,(gandalf--commit-preamble-matcher "^\\(From:\\) \\(.*\\)$")
     (1 'gandalf-commit-header-name t)
     (2 'gandalf-commit-author t))
    (,(gandalf--commit-preamble-matcher "^\\(Date:\\) \\(.*\\)$")
     (1 'gandalf-commit-header-name t)
     (2 'gandalf-commit-date t))
    (,(gandalf--commit-preamble-matcher
       "^\\(Subject:\\) \\(\\[PATCH[^]]*\\] \\)?\\(.*\\(?:\n[ \t].*\\)*\\)$")
     (1 'gandalf-commit-header-name t)
     (2 'gandalf-hint t t)
     (3 'gandalf-commit-subject t)))
  "Font-lock keywords for the headers and message of a commit buffer.
They come after those of `diff-mode' and override them, as lines of
the message such as bullets would otherwise look like diff lines.")

(define-derived-mode gandalf-commit-mode diff-mode "Gandalf-Commit"
  "Major mode showing a commit of a pull request, with its headers and diff.
It is a read-only `diff-mode' buffer, like the ones `vc-diff' makes.

\\{gandalf-commit-read-only-map}
\\{gandalf-commit-mode-map}"
  (setq buffer-read-only t)
  ;; `diff-mode' only enables its short keys when the buffer is already
  ;; read-only as it starts, which a derived mode cannot arrange.  The
  ;; keys come from a minor mode map, so ours override them there.
  (setq diff-mode-read-only t)
  (setq-local minor-mode-overriding-map-alist
              (list (cons 'diff-mode-read-only gandalf-commit-read-only-map)))
  (setq-local font-lock-defaults
              (cons (append diff-font-lock-keywords gandalf--commit-font-lock-keywords)
                    (cdr diff-font-lock-defaults)))
  (setq-local revert-buffer-function (lambda (&rest _) (gandalf-commit-refresh))))

(defun gandalf--open-commit (commit)
  "Show COMMIT, from a pull request buffer, in its own buffer."
  (let* ((oid (alist-get 'oid commit))
         (buf (get-buffer-create (format "*gandalf-commit: %s %s*"
                                         gandalf--repo (substring oid 0 (min 7 (length oid))))))
         (dir gandalf--dir) (host gandalf--host) (repo gandalf--repo)
         (base (gandalf--web-base)))
    (with-current-buffer buf
      (unless (derived-mode-p 'gandalf-commit-mode)
        (gandalf-commit-mode))
      (setq gandalf--commit commit
            gandalf--dir dir
            gandalf--host host
            gandalf--repo repo)
      (setq-local gandalf--commit-web-base base)
      ;; Lets RET (`diff-goto-source') find files in a local checkout.
      (when-let* ((root (ignore-errors (gandalf--repo-root))))
        (setq default-directory root))
      (gandalf-commit-refresh))
    (pop-to-buffer buf)))

(defun gandalf-commit-refresh ()
  "Fetch the commit shown again."
  (interactive nil gandalf-commit-mode)
  (let ((buf (current-buffer))
        (oid (alist-get 'oid gandalf--commit)))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (setq gandalf--commit-preamble-end nil)
      (insert (propertize (format "Loading commit %s…\n" oid) 'face 'gandalf-hint)))
    (setq mode-line-process " loading…")
    ;; The patch media type gives the commit headers, message and diff
    ;; like `git format-patch'.
    (gandalf--gh (append (list "api" "-X" "GET"
                               (format "repos/%s/commits/%s" gandalf--repo oid)
                               "-H" "Accept: application/vnd.github.patch")
                         (and gandalf--host (list "--hostname" gandalf--host)))
                 :callback
                 (lambda (patch)
                   (gandalf--with-live-buffer buf
                     (let ((inhibit-read-only t))
                       (erase-buffer)
                       (insert (string-replace "\r\n" "\n" patch))
                       (setq gandalf--commit-preamble-end (gandalf--commit-find-preamble-end))
                       (font-lock-flush)
                       (goto-char (point-min))
                       (set-buffer-modified-p nil))
                     (setq mode-line-process nil)))
                 :errback
                 (lambda (msg)
                   (gandalf--with-live-buffer buf
                     (let ((inhibit-read-only t))
                       (erase-buffer)
                       (insert (propertize (format "Could not fetch commit %s:\n%s\n" oid msg)
                                           'face 'gandalf-bad)))
                     (setq mode-line-process " error"))))))

(defun gandalf--commit-uri ()
  "Return the web URI of the commit shown."
  (format "%s/%s/commit/%s" gandalf--commit-web-base gandalf--repo
          (alist-get 'oid gandalf--commit)))

(defun gandalf-commit-browse ()
  "Open the commit shown in a web browser."
  (interactive nil gandalf-commit-mode)
  (browse-url (gandalf--commit-uri)))

(defun gandalf-commit-copy-uri ()
  "Copy the web URI of the commit shown."
  (interactive nil gandalf-commit-mode)
  (let ((uri (gandalf--commit-uri)))
    (kill-new uri)
    (gandalf--message "Copied %s" uri)))

(defun gandalf-commit-quit ()
  "Close the commit buffer and the window showing it, if it was made for it."
  (interactive nil gandalf-commit-mode)
  (quit-window t))

(defun gandalf--save-positions ()
  "Return the line positions of point and of windows showing the buffer."
  (cons (line-number-at-pos)
        (mapcar (lambda (w)
                  (list w (line-number-at-pos (window-start w))
                        (line-number-at-pos (window-point w))))
                (get-buffer-window-list nil nil t))))

(defun gandalf--restore-positions (positions)
  "Restore POSITIONS saved by `gandalf--save-positions'."
  (cl-flet ((pos (line) (save-excursion
                          (goto-char (point-min))
                          (forward-line (1- line))
                          (point))))
    (goto-char (pos (car positions)))
    (pcase-dolist (`(,w ,start ,pt) (cdr positions))
      (when (window-live-p w)
        (set-window-start w (pos start) t)
        (set-window-point w (pos pt))))))

(defun gandalf--field (label value &optional face)
  "Insert header field LABEL with VALUE, using FACE for VALUE."
  (when (and value (not (equal value "")))
    (insert (propertize (format "%-10s" label) 'face 'gandalf-label)
            (if face (propertize value 'face face) value)
            "\n")))

(defun gandalf--user-link (login)
  "Return LOGIN as a button opening the user's GitHub profile."
  (gandalf--web-link login (format "%s/%s" (gandalf--web-base) (url-hexify-string login))))

(defun gandalf--web-link (text url)
  "Return TEXT as a button opening URL in a browser."
  (make-text-button (copy-sequence text) nil
                    'face 'gandalf-button
                    'follow-link t
                    'help-echo (concat "Open " url)
                    'gandalf-uri url
                    'action (lambda (_) (browse-url url))))

(defun gandalf--reviewer-link (request)
  "Return the reviewer of review REQUEST as a link to them on GitHub.
REQUEST is a user with a login or a team with a slug, which may
be prefixed with the organization as ORG/SLUG."
  (let-alist request
    (cond
     (.login (gandalf--user-link .login))
     (.slug
      (let* ((parts (split-string .slug "/"))
             (org (cond ((cdr parts) (car parts))
                        (.organization.login)
                        (t (car (split-string (or gandalf--repo "") "/")))))
             (team (car (last parts))))
        (gandalf--web-link (if (cdr parts) .slug (or .name .slug))
                           (format "%s/orgs/%s/teams/%s" (gandalf--web-base)
                                   (url-hexify-string org) (url-hexify-string team)))))
     (t (or .name "")))))

(defun gandalf--checks-summary (rollup)
  "Summarize the status check ROLLUP, or return nil if there are none."
  (when rollup
    (let ((passed 0) (failed 0) (pending 0) (skipped 0))
      (dolist (c rollup)
        (pcase (gandalf--check-state c)
          ('passed (cl-incf passed))
          ('failed (cl-incf failed))
          ('skipped (cl-incf skipped))
          (_ (cl-incf pending))))
      (string-join
       (delq nil
             (list (and (> failed 0) (propertize (format "%d failed" failed) 'face 'gandalf-bad))
                   (and (> pending 0) (propertize (format "%d pending" pending) 'face 'gandalf-pending))
                   (and (> passed 0) (propertize (format "%d passed" passed) 'face 'gandalf-good))
                   (and (> skipped 0) (format "%d skipped" skipped))))
       ", "))))

(defun gandalf--check-state (check)
  "Return the outcome of CHECK: `failed', `pending', `passed' or `skipped'."
  (let-alist check
    (pcase (or .conclusion .state)
      ("SUCCESS" 'passed)
      ((or "FAILURE" "ERROR" "TIMED_OUT" "CANCELLED" "ACTION_REQUIRED" "STARTUP_FAILURE")
       'failed)
      ((or "NEUTRAL" "SKIPPED" "STALE") 'skipped)
      (_ 'pending))))

(defun gandalf--check-name (check)
  "Return the display name of CHECK, a check run or commit status."
  (let-alist check
    (cond ((and .workflowName .name (not (equal .workflowName .name)))
           (format "%s / %s" .workflowName .name))
          (t (or .name .context "check")))))

(defun gandalf--check-url (check)
  "Return the web URL of CHECK, if any."
  (let-alist check (or .detailsUrl .targetUrl)))

(defun gandalf--check-job (url)
  "Return (HOST OWNER/REPO JOB-ID) if URL is a GitHub Actions job, else nil."
  (when (and url (string-match
                  "\\`https?://\\([^/]+\\)/\\([^/]+/[^/]+\\)/actions/runs/[0-9]+/jobs?/\\([0-9]+\\)"
                  url))
    (list (match-string 1 url) (match-string 2 url) (match-string 3 url))))

(defun gandalf--check-duration (check)
  "Return how long CHECK ran as a short string, or nil."
  (let-alist check
    (when (and .startedAt .completedAt)
      (let ((secs (ignore-errors
                    (round (float-time (time-subtract (date-to-time .completedAt)
                                                      (date-to-time .startedAt)))))))
        (when (and secs (>= secs 0))
          (if (< secs 60) (format "%ds" secs) (format "%dm%02ds" (/ secs 60) (% secs 60))))))))

(defun gandalf--insert-checks (rollup)
  "Insert the checks of the status ROLLUP, one line each.
The section starts folded when no check failed."
  (when rollup
    (let ((checks (cl-sort (copy-sequence rollup) #'<
                           :key (lambda (c) (cl-position (gandalf--check-state c)
                                                         '(failed pending passed skipped))))))
      (unless (or (memq 'failed (mapcar #'gandalf--check-state checks))
                  (member "checks" gandalf--unfolded))
        (cl-pushnew "checks" gandalf--folded :test #'equal))
      (gandalf--section
       "checks"
       (concat (propertize (format "Checks (%d)" (length checks)) 'face 'gandalf-heading)
               " " (gandalf--checks-summary checks))
       (lambda ()
         (dolist (c checks)
           (let* ((start (point))
                  (state (gandalf--check-state c))
                  (url (gandalf--check-url c))
                  (duration (gandalf--check-duration c)))
             (insert "  "
                     (pcase state
                       ('passed (propertize "✓" 'face 'gandalf-good))
                       ('failed (propertize "✗" 'face 'gandalf-bad))
                       ('pending (propertize "●" 'face 'gandalf-pending))
                       (_ (propertize "-" 'face 'gandalf-hint)))
                     " ")
             (if url
                 (insert-text-button (gandalf--check-name c)
                                     'face 'gandalf-button
                                     'follow-link t
                                     'help-echo (if (gandalf--check-job url)
                                                    "Show the console log"
                                                  (concat "Open " url))
                                     'action (lambda (_) (gandalf--open-check c)))
               (insert (gandalf--check-name c)))
             (insert " " (propertize (concat (gandalf--humanize
                                              (let-alist c (or .conclusion .state .status)))
                                             (if duration (concat " in " duration) ""))
                                     'face 'gandalf-hint)
                     "\n")
             (add-text-properties start (point)
                                  (append (list 'gandalf-check c)
                                          (and url (list 'gandalf-uri url))))))))
      (insert "\n"))))

;;;;; Check logs

(defvar-local gandalf--check nil "The check whose log the buffer shows.")
(defvar-local gandalf--check-job nil "(HOST OWNER/REPO JOB-ID) of the check's job.")

(defvar-keymap gandalf-check-log-mode-map
  :doc "Keymap for `gandalf-check-log-mode'."
  "g" #'gandalf-check-log-refresh
  "o" #'gandalf-check-log-browse
  "e" #'gandalf-check-log-next-error
  "E" #'gandalf-check-log-previous-error)

(define-derived-mode gandalf-check-log-mode special-mode "Gandalf-Log"
  "Major mode showing the console log of a pull request check.

\\{gandalf-check-log-mode-map}"
  (setq-local revert-buffer-function (lambda (&rest _) (gandalf-check-log-refresh)))
  (setq-local truncate-lines t))

(defun gandalf--open-check (check)
  "Show the console log of CHECK, or open it in a browser.
Logs can be shown for GitHub Actions jobs; other checks are opened
in a web browser."
  (let* ((url (gandalf--check-url check))
         (job (gandalf--check-job url)))
    (cond
     (job
      (let ((buf (get-buffer-create (format "*gandalf-check: %s*" (gandalf--check-name check))))
            (dir gandalf--dir))
        (with-current-buffer buf
          (gandalf-check-log-mode)
          (setq gandalf--check check
                gandalf--check-job job
                gandalf--dir dir)
          (gandalf-check-log-refresh))
        (pop-to-buffer buf)))
     (url (browse-url url))
     (t (user-error "This check has no link")))))

(defconst gandalf--log-timestamp-regexp
  "^[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]T\\([0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\)[0-9.]*Z "
  "Regexp matching the timestamp GitHub Actions puts before each log line.")

(defconst gandalf--log-error-regexp "^##\\[error\\]\\|^Error:\\|^error\\b"
  "Regexp matching error lines in a check log.")

(defun gandalf--format-check-log (text)
  "Return the Actions log TEXT with shortened timestamps and colors applied.
Each line's timestamp is shortened to HH:MM:SS (UTC, as GitHub logs
it) and shown dimmed as a display-only prefix, so copying a line
gives just its text."
  (let ((ansi-color-context nil)
        (blank (propertize "         " 'face 'gandalf-hint)))
    (with-temp-buffer
      (insert (string-replace "\r\n" "\n" text))
      (goto-char (point-min))
      (while (not (eobp))
        (let ((prefix blank))
          (when (looking-at gandalf--log-timestamp-regexp)
            (setq prefix (propertize (concat (match-string 1) " ") 'face 'gandalf-hint))
            (replace-match ""))
          (put-text-property (line-beginning-position)
                             (min (point-max) (1+ (line-end-position)))
                             'line-prefix prefix))
        (forward-line 1))
      (goto-char (point-min))
      (while (re-search-forward "^##\\[group\\]\\(.*\\)$" nil t)
        (put-text-property (match-beginning 0) (match-end 0) 'face 'gandalf-heading))
      (ansi-color-apply-on-region (point-min) (point-max))
      (goto-char (point-min))
      (while (re-search-forward gandalf--log-error-regexp nil t)
        (add-face-text-property (line-beginning-position) (line-end-position) 'gandalf-bad))
      (buffer-string))))

(defun gandalf-check-log-refresh ()
  "Fetch the console log of the check shown again."
  (interactive nil gandalf-check-log-mode)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (propertize (format "%s — loading log…\n" (gandalf--check-name gandalf--check))
                        'face 'gandalf-hint)))
  (setq mode-line-process " loading…")
  (gandalf--fetch-check-log t))

(defun gandalf--fetch-check-log (allow-escapes)
  "Fetch the log of the check shown in the current buffer and insert it.
Logs contain terminal color codes, which gh only prints when
ALLOW-ESCAPES passes --allow-escape-sequences.  If gh is too old to
know that flag, the log is fetched again without it."
  (pcase-let ((`(,host ,repo ,id) gandalf--check-job)
              (buf (current-buffer))
              (check gandalf--check))
    (gandalf--gh (append (list "api" "-X" "GET" (format "repos/%s/actions/jobs/%s/logs" repo id)
                               "--hostname" host)
                         (and allow-escapes '("--allow-escape-sequences")))
                 :host host :repo repo
                 :callback
                 (lambda (text)
                   (gandalf--with-live-buffer buf
                     (let ((inhibit-read-only t))
                       (erase-buffer)
                       (insert (propertize (format "%s  %s\n%s\n\n"
                                                   (gandalf--check-name check)
                                                   (gandalf--humanize
                                                    (let-alist check (or .conclusion .status)))
                                                   (gandalf--check-url check))
                                           'face 'gandalf-hint)
                               (gandalf--format-check-log text))
                       (setq mode-line-process nil)
                       ;; Start at the first error, which is usually why one looks.
                       (goto-char (point-min))
                       (if (re-search-forward gandalf--log-error-regexp nil t)
                           (beginning-of-line)
                         (goto-char (point-min))))))
                 :errback
                 (lambda (msg)
                   (gandalf--with-live-buffer buf
                     (if (and allow-escapes
                              (string-match-p "unknown flag.*allow-escape-sequences" msg))
                         (gandalf--fetch-check-log nil)
                       (let ((inhibit-read-only t))
                         (erase-buffer)
                         (insert (propertize (format "Could not fetch the log of %s:\n%s\n\n"
                                                     (gandalf--check-name check) msg)
                                             'face 'gandalf-bad)
                                 (substitute-command-keys
                                  (concat
                                   (if (equal (let-alist check .status) "COMPLETED")
                                       ""
                                     "The job may still be running.  ")
                                   "\\[gandalf-check-log-refresh] retries, \\[gandalf-check-log-browse] opens it in a browser.\n"))))
                       (setq mode-line-process " error")))))))

(defun gandalf-check-log-browse ()
  "Open the check shown in a web browser."
  (interactive nil gandalf-check-log-mode)
  (browse-url (gandalf--check-url gandalf--check)))

(defun gandalf-check-log-next-error ()
  "Move to the next error line in the log."
  (interactive nil gandalf-check-log-mode)
  (end-of-line)
  (if (re-search-forward gandalf--log-error-regexp nil t)
      (beginning-of-line)
    (beginning-of-line)
    (user-error "No more errors")))

(defun gandalf-check-log-previous-error ()
  "Move to the previous error line in the log."
  (interactive nil gandalf-check-log-mode)
  (beginning-of-line)
  (unless (re-search-backward gandalf--log-error-regexp nil t)
    (user-error "No earlier errors")))

(defun gandalf--insert-header ()
  "Insert the pull request title and metadata."
  (let-alist gandalf--pr
    (insert (propertize (format "#%d %s" .number .title) 'face 'gandalf-title) "\n\n")
    (gandalf--field "State" (concat (gandalf--humanize .state) (if .isDraft " (draft)" ""))
                    (pcase .state ("OPEN" 'gandalf-good) ("MERGED" 'font-lock-keyword-face)
                           (_ 'gandalf-bad)))
    (gandalf--field "Author" (and .author.login (gandalf--user-link .author.login)))
    (gandalf--field "Branch" (format "%s → %s" .headRefName .baseRefName))
    (gandalf--field "Review" (gandalf--review-summary .reviewDecision .reviews))
    ;; RET anywhere on the line, not just on the counts, goes to the
    ;; checks.  Not a button, which would hide the colours of the counts.
    (let ((start (point)))
      (gandalf--field "Checks" (gandalf--checks-summary .statusCheckRollup))
      (add-text-properties start (point)
                           '(gandalf-section-link "checks"
                             mouse-face highlight
                             help-echo "RET: go to the checks")))
    (gandalf--field "Changes" (format "%s %s in %d files"
                                      (propertize (format "+%d" (or .additions 0))
                                                  'face 'gandalf-good)
                                      (propertize (format "-%d" (or .deletions 0))
                                                  'face 'gandalf-bad)
                                      (or .changedFiles (length gandalf--files))))
    (gandalf--field "Requested"
                    (mapconcat #'gandalf--reviewer-link .reviewRequests ", "))
    (gandalf--field "Labels" (string-join (mapcar (lambda (l) (alist-get 'name l)) .labels)
                                          ", "))
    (gandalf--field "Updated" (gandalf--ago .updatedAt) 'gandalf-hint)
    (gandalf--field "URL" .url 'link)
    (insert "\n")
    (gandalf--button "Review changes" (lambda () (call-interactively #'gandalf-submit-review))
                     "Comment, approve or request changes")
    (insert " ")
    (gandalf--button "Add comment" #'gandalf-conversation-comment
                     "Add a comment to the conversation")
    (when (gandalf--mergeable-p)
      (insert " ")
      (gandalf--button "Merge PR" (lambda () (call-interactively #'gandalf-merge))
                       "Merge this pull request"))
    (insert "\n\n")))

(defun gandalf--mergeable-p ()
  "Return non-nil if the pull request is ready to be merged.
That is, it is open, not a draft, and GitHub reports its merge state
as clean: no conflicts, required reviews and checks satisfied, and
the branch up to date if the base branch requires that."
  (let-alist gandalf--pr
    (and (equal .state "OPEN")
         (not .isDraft)
         (member .mergeStateStatus '("CLEAN" "HAS_HOOKS")))))

(defun gandalf--insert-reviews (reviews)
  "Insert the REVIEWS section, skipping empty comment-only reviews."
  (let ((reviews (cl-remove-if (lambda (r)
                                 (let-alist r
                                   (and (equal .state "COMMENTED")
                                        (string-blank-p (or .body "")))))
                               reviews)))
    (when reviews
      (gandalf--section
       "reviews" (propertize (format "Reviews (%d)" (length reviews)) 'face 'gandalf-heading)
       (lambda ()
         (dolist (r reviews)
           (let-alist r
             (let ((start (point)))
               (gandalf--insert-block
                (format "review:%s:%s" .author.login .submittedAt)
                (lambda ()
                  (insert "  " (propertize (or .author.login "ghost") 'face 'gandalf-comment-header)
                          " " (propertize (gandalf--humanize .state) 'face (gandalf--review-face .state))
                          " " (propertize (gandalf--ago .submittedAt) 'face 'gandalf-hint) "\n"))
                (lambda ()
                  (unless (string-blank-p (or .body ""))
                    (gandalf--insert-indented (gandalf--markdown .body) "    ")
                    (gandalf--insert-reactions .id "    ")
                    (insert "    ")
                    (let ((author .author.login) (body .body))
                      (gandalf--button "Reply" (lambda () (gandalf--quote-reply author body))
                                       "Reply, quoting this review"))
                    (gandalf--react-button)
                    (gandalf--edit-button .author.login .id .body "review")
                    (insert "\n"))))
               (when .url
                 (put-text-property start (point) 'gandalf-uri .url))
               (when .id
                 (put-text-property start (point) 'gandalf-reaction-subject
                                    (cons .id (format "%s's review" (or .author.login "ghost"))))
                 (put-text-property start (point) 'gandalf-editable
                                    (list .id .author.login .body "review"))))))))
      (insert "\n"))))

(defun gandalf--insert-conversation (comments)
  "Insert the conversation COMMENTS section."
  (gandalf--section
   "conversation"
   (propertize (format "Conversation (%d)" (length comments)) 'face 'gandalf-heading)
   (lambda ()
     (dolist (c comments)
       (let-alist c
         (let ((start (point)))
           (gandalf--insert-block
            (format "comment:%s:%s" .author.login .createdAt)
            (lambda ()
              (insert "  " (propertize (or .author.login "ghost") 'face 'gandalf-comment-header)
                      " " (propertize (gandalf--ago .createdAt) 'face 'gandalf-hint) "\n"))
            (lambda ()
              (gandalf--insert-indented (gandalf--markdown .body) "    ")
              (gandalf--insert-reactions .id "    ")
              (insert "    ")
              (let ((author .author.login) (body .body))
                (gandalf--button "Reply" (lambda () (gandalf--quote-reply author body))
                                 "Reply, quoting this comment"))
              (gandalf--react-button)
              (gandalf--edit-button .author.login .id .body "comment")
              (insert "\n")))
           (when .url
             (put-text-property start (point) 'gandalf-uri .url))
           (when .id
             (put-text-property start (point) 'gandalf-reaction-subject
                                (cons .id (format "%s's comment" (or .author.login "ghost"))))
             (put-text-property start (point) 'gandalf-editable
                                (list .id .author.login .body "comment"))))))
     (insert "  ")
     (gandalf--button "Add comment" #'gandalf-conversation-comment
                      "Add a comment to the conversation")
     (insert "\n")))
  (insert "\n"))

(defun gandalf--thread-key (path side line)
  "Return the key used to place a thread on PATH at SIDE and LINE."
  (format "%s\0%s\0%s" path side line))

(defun gandalf--insert-files (threads)
  "Insert the diff with THREADS placed below their lines.
Return the threads that could not be placed."
  (let ((table (make-hash-table :test 'equal))
        unplaced)
    (dolist (th threads)
      (let-alist (car th)
        (cond ((equal .subject_type "file")
               (push th (gethash (gandalf--thread-key .path "FILE" nil) table)))
              (.line
               (push th (gethash (gandalf--thread-key .path (or .side "RIGHT") .line) table)))
              (t (push th unplaced)))))
    (maphash (lambda (k v) (puthash k (nreverse v) table)) table)
    (gandalf--section
     "files"
     (propertize (format "Files changed (%d)" (length gandalf--files)) 'face 'gandalf-heading)
     (lambda ()
       (dolist (f gandalf--files)
         (gandalf--insert-file f table))))
    (maphash (lambda (_ v) (setq unplaced (append unplaced v))) table)
    unplaced))

(defun gandalf--insert-file (file table)
  "Insert FILE's diff, placing threads from TABLE and removing them."
  (let* ((path (gandalf--file-path file))
         (lines (gandalf--highlight-file file))
         (file-key (gandalf--thread-key path "FILE" nil))
         (adds (cl-count 'add lines :key #'car))
         (dels (cl-count 'del lines :key #'car))
         (heading (concat
                   (propertize (format "%-9s " (gandalf--file-status file))
                               'face 'gandalf-hint)
                   (propertize (if (equal (gandalf--file-status file) "renamed")
                                   (format "%s → %s" (gandalf--file-old file) path)
                                 path)
                               'face 'gandalf-file-header)
                   " "
                   (propertize (format "+%d" adds) 'face 'gandalf-good)
                   " "
                   (propertize (format "-%d" dels) 'face 'gandalf-bad))))
    (gandalf--section
     (concat "file:" path)
     (propertize heading 'gandalf-file-header path 'gandalf-path path)
     (lambda ()
       (let ((start (point)))
         (insert "  ")
         (gandalf--button "Comment on file" (lambda () (gandalf--comment-on-file path))
                          (format "Write a comment about %s" path))
         (insert "\n")
         (put-text-property start (point) 'gandalf-path path))
       (dolist (th (gethash file-key table))
         (gandalf--insert-thread th))
       (remhash file-key table)
       (when (gandalf--file-binary file)
         (insert (propertize "  Binary file not shown.\n" 'face 'gandalf-hint)))
       (dolist (l lines)
         (gandalf--insert-diff-line path l)
         (pcase-let ((`(,kind ,_ ,old ,new) l))
           (dolist (key (delq nil
                              (list (and new (memq kind '(add context))
                                         (gandalf--thread-key path "RIGHT" new))
                                    (and old (memq kind '(del context))
                                         (gandalf--thread-key path "LEFT" old)))))
             (dolist (th (gethash key table))
               (gandalf--insert-thread th))
             (remhash key table))))))))

(defun gandalf--insert-diff-line (path line)
  "Insert diff LINE of file PATH."
  (pcase-let* ((`(,kind ,text ,old ,new) line)
               (start (point)))
    (insert (pcase kind
              ('add "+")
              ('del "-")
              ('context " ")
              (_ ""))
            text
            "\n")
    ;; Appending keeps the syntax highlighting foreground on top of
    ;; the diff background.
    (add-face-text-property start (point)
                            (pcase kind
                              ('add 'gandalf-diff-added)
                              ('del 'gandalf-diff-removed)
                              ('hunk 'gandalf-diff-hunk-header)
                              ('meta 'gandalf-hint)
                              (_ 'gandalf-diff-context))
                            t)
    (add-text-properties
     start (point)
     (list 'line-prefix (gandalf--gutter old new)
           'gandalf-stop (eq kind 'hunk)
           'gandalf-path path
           'gandalf-kind kind
           'gandalf-text (substring-no-properties text)
           'gandalf-old old
           'gandalf-new new))))

(defun gandalf--thread-of (root)
  "Return the GraphQL data of the thread whose first comment is ROOT."
  (and gandalf--thread-info (gethash (alist-get 'id root) gandalf--thread-info)))

(defun gandalf--insert-thread (thread)
  "Insert the comments of THREAD.
Resolved threads start folded, like on GitHub."
  (let* ((start (point))
         (root (car thread))
         (info (gandalf--thread-of root))
         (key (format "thread:%s" (alist-get 'id root))))
    ;; Resolved threads start folded, unresolved ones expanded, unless
    ;; the user has toggled them.
    (cond ((and (alist-get 'isResolved info)
                (not (member key gandalf--unfolded))
                (not (member key gandalf--folded)))
           (push key gandalf--folded)
           (push key gandalf--auto-folded))
          ((and (not (alist-get 'isResolved info))
                (member key gandalf--auto-folded))
           (setq gandalf--folded (delete key gandalf--folded)
                 gandalf--auto-folded (delete key gandalf--auto-folded))))
    (let ((buttons
           (lambda ()
             (gandalf--button "Reply" (lambda () (gandalf--reply-to root (car (last thread))))
                              "Reply to this thread")
             (cond
              ((and (alist-get 'isResolved info) (alist-get 'viewerCanUnresolve info))
               (insert " ")
               (gandalf--button "Unresolve" (lambda () (gandalf--set-resolved root nil))
                                "Mark this conversation as unresolved"))
              ((and info (not (alist-get 'isResolved info)) (alist-get 'viewerCanResolve info))
               (insert " ")
               (gandalf--button "Resolve" (lambda () (gandalf--set-resolved root t))
                                "Resolve this conversation"))))))
      (dolist (c (butlast thread))
        (gandalf--insert-comment c))
      ;; The thread's buttons share the line of the last comment's buttons.
      (gandalf--insert-comment (car (last thread)) buttons))
    (when (alist-get 'isResolved info)
      (save-excursion
        (goto-char start)
        (end-of-line)
        (insert (propertize (format "  ✓ resolved%s"
                                    (if-let* ((by (let-alist info .resolvedBy.login)))
                                        (concat " by " by) ""))
                            'face 'gandalf-good))))
    (gandalf--make-foldable key
                            start
                            (save-excursion (goto-char start) (forward-line 1) (point))
                            (point))
    (insert (propertize "\n" 'line-prefix (gandalf--gutter nil nil)))
    (add-text-properties start (point) (list 'gandalf-thread (car thread)))
    (put-text-property start (1+ start) 'gandalf-thread-start t)
    (unless (alist-get 'isResolved info)
      (put-text-property start (1+ start) 'gandalf-unresolved-start t))))

(defun gandalf--insert-comment (comment &optional thread-buttons)
  "Insert review COMMENT.
THREAD-BUTTONS, if non-nil, is a function inserting the buttons of
the thread, which go first on the comment's line of buttons."
  (let-alist comment
    (let ((prefix (gandalf--comment-prefix))
          (start (point))
          (suggestions (gandalf--suggestions .body)))
      (gandalf--insert-indented
       (concat (propertize (or .user.login "ghost") 'face 'gandalf-comment-header)
               " " (propertize (gandalf--ago .created_at) 'face 'gandalf-hint)
               (if (and (null .line) (null .in_reply_to_id)
                        (not (equal .subject_type "file")))
                   (propertize " (outdated)" 'face 'gandalf-pending)
                 ""))
       prefix)
      (gandalf--insert-indented (gandalf--markdown .body .body_html) prefix)
      (when (or .node_id thread-buttons)
        (let ((line (and .node_id (gandalf--reactions-line .node_id)))
              (bstart (point)))
          (when line (insert line " "))
          (when thread-buttons
            (funcall thread-buttons)
            (when .node_id (insert " ")))
          (when .node_id
            (gandalf--button "React" #'gandalf--react-at-point
                             "Add or remove a reaction on this comment")
            (gandalf--edit-button .user.login .node_id .body "comment"))
          (insert "\n")
          (add-text-properties bstart (point) (list 'line-prefix prefix 'wrap-prefix prefix))))
      (when suggestions
        (gandalf--insert-indented
         (propertize (substitute-command-keys
                      (if (cdr suggestions)
                          (format "%d suggested changes: \\[gandalf-apply-suggestion] to apply"
                                  (length suggestions))
                        "Suggested change: \\[gandalf-apply-suggestion] to apply"))
                     'face 'gandalf-hint)
         prefix))
      (add-text-properties start (point) (list 'gandalf-comment comment))
      (when .node_id
        (put-text-property start (point) 'gandalf-reaction-subject
                           (cons .node_id (format "%s's comment" (or .user.login "ghost"))))
        (put-text-property start (point) 'gandalf-editable
                           (list .node_id .user.login .body "comment"))))))

(defun gandalf--fontify-body (body)
  "Return comment BODY with suggestion blocks highlighted."
  (let ((lines (split-string body "\n"))
        in-block close out)
    (dolist (l lines)
      (cond
       ((and (not in-block) (string-match gandalf--fence-regexp l))
        (let ((fence (match-string 1 l)))
          (setq in-block t
                close (concat "\\`[ \t]*" (regexp-quote (substring fence 0 1))
                              (format "\\{%d,\\}" (length fence)) "[ \t]*\\'")))
        (push (propertize l 'face 'gandalf-hint) out))
       ((and in-block (string-match close l))
        (setq in-block nil)
        (push (propertize l 'face 'gandalf-hint) out))
       (in-block (push (propertize l 'face 'gandalf-suggestion) out))
       (t (push l out))))
    (string-join (nreverse out) "\n")))

(defun gandalf--insert-outdated-thread (thread)
  "Insert THREAD, whose lines are no longer in the diff, with context."
  (let-alist (car thread)
    (insert "  " (propertize (format "%s:%s" .path (or .original_line .line "?"))
                             'face 'gandalf-file-header)
            "\n")
    (let ((context (last (split-string (gandalf--normalize .diff_hunk) "\n") 4)))
      (dolist (l context)
        (unless (string-empty-p l)
          (insert (propertize (concat l "\n")
                              'face (cond ((string-prefix-p "+" l) 'gandalf-diff-added)
                                          ((string-prefix-p "-" l) 'gandalf-diff-removed)
                                          ((string-prefix-p "@@" l) 'gandalf-diff-hunk-header)
                                          (t 'gandalf-diff-context))
                              'line-prefix (gandalf--gutter nil nil))))))
    (gandalf--insert-thread thread)))

;;;;; Navigation and folding

(defun gandalf-toggle-section ()
  "Fold or unfold the section at point."
  (interactive nil gandalf-pr-mode)
  (let ((ov (get-text-property (line-beginning-position) 'gandalf-fold)))
    (unless ov
      (let ((inner (car (sort (cl-remove-if-not (lambda (o) (overlay-get o 'gandalf-section))
                                                (overlays-at (point)))
                              (lambda (a b) (< (- (overlay-end a) (overlay-start a))
                                               (- (overlay-end b) (overlay-start b))))))))
        (unless inner (user-error "Not in a section"))
        (goto-char (overlay-start inner))
        (setq ov (get-text-property (line-beginning-position) 'gandalf-fold))))
    (when ov
      (let ((key (overlay-get ov 'gandalf-section)))
        (setq gandalf--auto-folded (delete key gandalf--auto-folded))
        (if (overlay-get ov 'invisible)
            (progn (gandalf--fold ov nil)
                   (setq gandalf--folded (delete key gandalf--folded))
                   (cl-pushnew key gandalf--unfolded :test #'equal))
          (gandalf--fold ov t)
          (setq gandalf--unfolded (delete key gandalf--unfolded))
          (push key gandalf--folded))
        (beginning-of-line)))))

(defun gandalf--goto-prop (prop forward)
  "Move to the next region with non-nil PROP, or previous unless FORWARD."
  (let ((match (save-excursion
                 (if forward
                     (text-property-search-forward prop nil nil t)
                   (text-property-search-backward prop nil nil t)))))
    (if match
        (goto-char (prop-match-beginning match))
      (message "No %s %s" (if forward "next" "previous")
               (pcase prop
                 ('gandalf-file-header "file")
                 ('gandalf-unresolved-start "unresolved comment")
                 (_ "comment"))))))

(defun gandalf--stop-p (pos)
  "Return non-nil if POS starts a visible section heading or diff hunk."
  (and (get-text-property pos 'gandalf-stop)
       (not (invisible-p pos))))

(defun gandalf--next-stop (forward)
  "Move to the next section heading or diff hunk, or previous unless FORWARD.
Headings and hunks hidden in folded sections are skipped."
  (let ((pos (save-excursion
               (if forward (end-of-line) (beginning-of-line))
               (catch 'found
                 (while (if forward (not (eobp)) (not (bobp)))
                   (if forward (forward-line 1) (forward-line -1))
                   (when (gandalf--stop-p (point))
                     (throw 'found (point))))))))
    (if pos
        (goto-char pos)
      (message "No %s section or hunk" (if forward "next" "previous")))))

(defun gandalf-next-section ()
  "Move to the next section heading, file or diff hunk."
  (interactive nil gandalf-pr-mode)
  (gandalf--next-stop t))

(defun gandalf-previous-section ()
  "Move to the previous section heading, file or diff hunk."
  (interactive nil gandalf-pr-mode)
  (gandalf--next-stop nil))

(defun gandalf-next-file ()
  "Move to the next file."
  (interactive nil gandalf-pr-mode)
  (gandalf--goto-prop 'gandalf-file-header t))

(defun gandalf-previous-file ()
  "Move to the previous file."
  (interactive nil gandalf-pr-mode)
  (gandalf--goto-prop 'gandalf-file-header nil))

(defun gandalf-next-thread ()
  "Move to the next comment thread."
  (interactive nil gandalf-pr-mode)
  (gandalf--goto-prop 'gandalf-thread-start t))

(defun gandalf-previous-thread ()
  "Move to the previous comment thread."
  (interactive nil gandalf-pr-mode)
  (gandalf--goto-prop 'gandalf-thread-start nil))

;; Threads whose resolution state is unknown count as unresolved.
(defun gandalf-next-unresolved ()
  "Move to the next unresolved comment thread."
  (interactive nil gandalf-pr-mode)
  (gandalf--goto-prop 'gandalf-unresolved-start t))

(defun gandalf-previous-unresolved ()
  "Move to the previous unresolved comment thread."
  (interactive nil gandalf-pr-mode)
  (gandalf--goto-prop 'gandalf-unresolved-start nil))

(defun gandalf--remote-matches-p (root repo)
  "Return non-nil if a git remote of the checkout at ROOT is REPO."
  (let ((default-directory root)
        (re (concat "[:/]" (regexp-quote repo) "\\(?:\\.git\\)?/?\\'"))
        (case-fold-search t))
    (with-temp-buffer
      (and (eq 0 (ignore-errors (process-file "git" nil t nil "remote" "-v")))
           (cl-some (lambda (l) (let ((f (split-string l)))
                                  (and (cadr f) (string-match-p re (cadr f)))))
                    (split-string (buffer-string) "\n" t))))))

(defun gandalf--src-dir ()
  "Return where the pull request's repository is checked out by convention.
See `gandalf-src-base-dir'."
  (pcase-let* ((`(,org ,name) (split-string gandalf--repo "/"))
               (base (gandalf--web-base))
               (host (and (string-match "//\\([^/.:]+\\)" base) (match-string 1 base))))
    (file-name-as-directory
     (if gandalf-src-base-dir
         (expand-file-name name gandalf-src-base-dir)
       (expand-file-name (concat host "/" (downcase org) "/" name) "~/src")))))

(defun gandalf--repo-root ()
  "Return the root of the local checkout of the pull request's repository.
That is the checkout `gandalf--dir' is in, or else the one where
`gandalf-src-base-dir' says it is.  Signal a user error if neither
is a checkout of the repository."
  (let ((root (and gandalf--dir (locate-dominating-file gandalf--dir ".git")))
        (src (gandalf--src-dir)))
    (cond ((and root (gandalf--remote-matches-p root gandalf--repo)) root)
          ((and (file-directory-p src) (gandalf--remote-matches-p src gandalf--repo)) src)
          (t (user-error "No checkout of %s found in %s%s"
                         gandalf--repo (abbreviate-file-name src)
                         (if gandalf-src-base-dir "" "; see `gandalf-src-base-dir'"))))))

(defun gandalf--goto-section (key)
  "Move to the heading of the section KEY, unfolding it if folded."
  (let ((match (save-excursion
                 (goto-char (point-min))
                 (text-property-search-forward
                  'gandalf-fold key
                  (lambda (key ov) (and ov (equal (overlay-get ov 'gandalf-section) key)))))))
    (unless match (user-error "No %s section" key))
    (goto-char (prop-match-beginning match))
    (let ((ov (get-text-property (point) 'gandalf-fold)))
      (when (overlay-get ov 'invisible)
        (gandalf-toggle-section)))))

(defun gandalf-visit ()
  "Show the commit or check log at point, or visit the file at point.
On the checks summary in the header, go to the checks section."
  (interactive nil gandalf-pr-mode)
  (let ((commit (get-text-property (point) 'gandalf-commit))
        (check (get-text-property (point) 'gandalf-check))
        (section (get-text-property (point) 'gandalf-section-link)))
    (cond (commit (gandalf--open-commit commit))
          (check (gandalf--open-check check))
          (section (gandalf--goto-section section))
          (t (gandalf-visit-file)))))

(defun gandalf-visit-file ()
  "Visit the file at point in the local working tree."
  (interactive nil gandalf-pr-mode)
  (let* ((pos (line-beginning-position))
         (path (or (get-text-property pos 'gandalf-path)
                   (user-error "No file at point")))
         (line (get-text-property pos 'gandalf-new))
         (file (expand-file-name path (gandalf--repo-root))))
    (unless (file-exists-p file)
      (user-error "%s does not exist locally" path))
    (find-file-other-window file)
    (when line
      (goto-char (point-min))
      (forward-line (1- line)))))

(defun gandalf-browse ()
  "Open the pull request in a web browser."
  (interactive nil gandalf-pr-mode)
  (gandalf--ensure-loaded)
  (browse-url (alist-get 'url gandalf--pr)))

(defun gandalf--web-base ()
  "Return the web URL of the host serving the pull request, like https://github.com."
  (let ((url (alist-get 'url gandalf--pr)))
    (if (and url (string-match "\\`\\(https?://[^/]+\\)/" url))
        (match-string 1 url)
      (concat "https://" (or gandalf--host "github.com")))))

(defun gandalf--blob-uri (path &optional side line)
  "Return the web URI of PATH, at LINE of SIDE if given.
The RIGHT side links to the head branch, in the head repository for
pull requests from forks, and the LEFT side to the base branch."
  (let-alist gandalf--pr
    (let* ((left (equal side "LEFT"))
           (repo (if (and (not left) .headRepositoryOwner.login .headRepository.name)
                     (format "%s/%s" .headRepositoryOwner.login .headRepository.name)
                   gandalf--repo))
           (branch (if left .baseRefName .headRefName)))
      (format "%s/%s/blob/%s/%s%s" (gandalf--web-base) repo
              (gandalf--url-path branch) (gandalf--url-path path)
              (if line (format "#L%d" line) "")))))

(defun gandalf--uri-at (pos)
  "Return the web URI of the thing at POS in a pull request buffer.
That is a review comment, conversation comment or review, a diff
line, a file, or else the pull request itself."
  (let ((bol (save-excursion (goto-char pos) (line-beginning-position))))
    (or (alist-get 'html_url (get-text-property pos 'gandalf-comment))
        (alist-get 'html_url (get-text-property pos 'gandalf-thread))
        (get-text-property pos 'gandalf-uri)
        (when-let* ((l (gandalf--line-at bol)))
          (gandalf--blob-uri (plist-get l :path) (plist-get l :side) (plist-get l :line)))
        (when-let* ((path (get-text-property bol 'gandalf-path)))
          (gandalf--blob-uri path))
        (alist-get 'url gandalf--pr))))

(defun gandalf-copy-uri ()
  "Copy the web URI of the thing at point to the kill ring.
On a comment, this is the link to the comment; on a diff line, the
link to that line on the pull request's branch; elsewhere, the link
to the pull request."
  (interactive nil gandalf-pr-mode gandalf-list-mode)
  (let ((uri (if (derived-mode-p 'gandalf-list-mode)
                 (or (tabulated-list-get-id) (user-error "No pull request at point"))
               (gandalf--ensure-loaded)
               (gandalf--uri-at (point)))))
    (kill-new uri)
    (gandalf--message "Copied %s" uri)
    uri))

(defun gandalf--ensure-loaded ()
  "Signal a user error unless the pull request has been loaded."
  (unless gandalf--pr
    (user-error "The pull request is still loading")))

;;;; Composing comments

(defvar-local gandalf--compose-send nil
  "Function called with the text and a completion callback to send it.")
(defvar-local gandalf--compose-allow-empty nil
  "Non-nil if an empty message may be sent.")
(defvar-local gandalf--compose-suggestion nil
  "Text of the commented lines, used to start a suggested change.")

(defvar-keymap gandalf-compose-mode-map
  :doc "Keymap for `gandalf-compose-mode'."
  "C-c C-c" #'gandalf-compose-send
  "C-c C-k" #'gandalf-compose-cancel
  "C-c C-s" #'gandalf-compose-insert-suggestion)

(define-minor-mode gandalf-compose-mode
  "Minor mode for writing a comment or review to send to GitHub.

\\{gandalf-compose-mode-map}"
  :lighter " Gandalf-Compose")

(cl-defun gandalf--compose (title send &key allow-empty suggestion initial)
  "Pop up a buffer to write a message described by TITLE.
SEND is called with the text and a callback taking nil on success or
an error message.  ALLOW-EMPTY permits an empty message.  SUGGESTION
is the text of the commented lines.  INITIAL is the initial text."
  (let ((buf (generate-new-buffer (format "*gandalf-compose: %s*" title))))
    (with-current-buffer buf
      (funcall gandalf-compose-major-mode)
      (gandalf-compose-mode 1)
      (setq gandalf--compose-send send
            gandalf--compose-allow-empty allow-empty
            gandalf--compose-suggestion suggestion)
      (when initial
        (insert initial)
        (set-buffer-modified-p nil))
      (setq header-line-format
            (concat
             (propertize title 'face 'bold) "  "
             (substitute-command-keys
              (concat "\\[gandalf-compose-send] send, \\[gandalf-compose-cancel] cancel"
                      (if suggestion ", \\[gandalf-compose-insert-suggestion] suggest change"
                        ""))))))
    (pop-to-buffer buf '((display-buffer-reuse-window display-buffer-below-selected)
                         (window-height . 12)))))

(defun gandalf-compose-send ()
  "Send the message in the current buffer."
  (interactive nil gandalf-compose-mode)
  (let ((text (string-trim (buffer-string)))
        (buf (current-buffer)))
    (when (and (string-empty-p text) (not gandalf--compose-allow-empty))
      (user-error "Nothing to send"))
    (setq mode-line-process " sending…")
    (force-mode-line-update)
    (funcall gandalf--compose-send text
             (lambda (err)
               (gandalf--with-live-buffer buf
                 (if err
                     (progn (setq mode-line-process " failed")
                            (force-mode-line-update)
                            (gandalf--error "%s" err))
                   (let ((win (get-buffer-window buf)))
                     (if win (quit-window t win) (kill-buffer buf)))))))))

(defun gandalf-compose-cancel ()
  "Discard the message in the current buffer."
  (interactive nil gandalf-compose-mode)
  (when (or (string-blank-p (buffer-string))
            (y-or-n-p "Discard this message? "))
    (quit-window t)))

(defun gandalf-compose-insert-suggestion ()
  "Insert a suggested change block holding the commented lines."
  (interactive nil gandalf-compose-mode)
  (unless gandalf--compose-suggestion
    (user-error "Suggestions can only be made on lines of the new file"))
  (unless (bolp) (insert "\n"))
  (let ((start (point)))
    (insert "```suggestion\n" gandalf--compose-suggestion "\n```\n")
    (goto-char (+ start (length "```suggestion\n")))))

;;;; Commenting and reviewing

(defun gandalf--line-at (pos)
  "Return a plist describing the diff line at POS, or nil."
  (let ((kind (get-text-property pos 'gandalf-kind)))
    (when (memq kind '(add del context))
      (list :path (get-text-property pos 'gandalf-path)
            :kind kind
            :text (get-text-property pos 'gandalf-text)
            :side (if (eq kind 'del) "LEFT" "RIGHT")
            :line (if (eq kind 'del)
                      (get-text-property pos 'gandalf-old)
                    (get-text-property pos 'gandalf-new))))))

(defun gandalf--comment-target (beg end)
  "Return a plist describing a comment on the diff lines from BEG to END."
  (let* ((bpos (save-excursion (goto-char beg) (line-beginning-position)))
         (epos (save-excursion (goto-char end) (line-beginning-position)))
         (a (or (gandalf--line-at bpos) (user-error "Not on a diff line")))
         (b (or (gandalf--line-at epos) (user-error "Region does not end on a diff line")))
         texts left)
    (unless (equal (plist-get a :path) (plist-get b :path))
      (user-error "A comment cannot span several files"))
    (save-excursion
      (goto-char bpos)
      (while (<= (point) epos)
        (let ((l (gandalf--line-at (point))))
          (cond ((null l))
                ((eq (plist-get l :kind) 'del) (setq left t))
                (t (push (plist-get l :text) texts))))
        (forward-line 1)))
    (let ((single (= bpos epos)))
      (list :path (plist-get a :path)
            :line (plist-get b :line)
            :side (plist-get b :side)
            :start-line (unless single (plist-get a :line))
            :start-side (unless single (plist-get a :side))
            :suggestion (and texts (not left) (string-join (nreverse texts) "\n"))
            :label (format "%s:%s%s" (plist-get a :path)
                           (if single "" (format "%s-" (plist-get a :line)))
                           (plist-get b :line))))))

(defun gandalf--after-change (buf message)
  "Return a function to report success with MESSAGE and refresh BUF.
The returned function takes the completion callback DONE and returns
a callback for `gandalf--gh'."
  (lambda (done)
    (lambda (&rest _)
      (funcall done nil)
      (gandalf--message "%s" message)
      (gandalf--with-live-buffer buf (gandalf-refresh)))))

(defun gandalf-comment (beg end)
  "Comment on the diff line at point, or the lines from BEG to END.
On a comment, reply to its thread instead."
  (interactive (if (use-region-p)
                   (list (region-beginning) (max (region-beginning) (1- (region-end))))
                 (list (point) (point)))
               gandalf-pr-mode)
  (gandalf--ensure-loaded)
  (cond
   ((and (= beg end) (get-text-property (point) 'gandalf-thread))
    (gandalf-reply))
   ((and (= beg end) (get-text-property (line-beginning-position) 'gandalf-file-header))
    (gandalf--comment-on-file (get-text-property (line-beginning-position) 'gandalf-path)))
   (t
    (let* ((target (gandalf--comment-target beg end))
           (buf (current-buffer))
           (number gandalf--number)
           (oid (alist-get 'headRefOid gandalf--pr))
           (ok (gandalf--after-change buf "Comment posted")))
      (deactivate-mark)
      (gandalf--compose
       (format "Comment on %s" (plist-get target :label))
       (lambda (text done)
         (gandalf--with-live-buffer buf
           (gandalf--api "POST" (format "repos/%s/pulls/%d/comments" gandalf--repo number)
                         :body `((body . ,text)
                                 (commit_id . ,oid)
                                 (path . ,(plist-get target :path))
                                 (line . ,(plist-get target :line))
                                 (side . ,(plist-get target :side))
                                 (start_line . ,(plist-get target :start-line))
                                 (start_side . ,(plist-get target :start-side)))
                         :callback (funcall ok done)
                         :errback done)))
       :suggestion (plist-get target :suggestion))))))

(defun gandalf-reply ()
  "Reply to the comment thread at point."
  (interactive nil gandalf-pr-mode)
  (gandalf--ensure-loaded)
  (let ((root (or (get-text-property (point) 'gandalf-thread)
                  (user-error "Not on a comment thread"))))
    (gandalf--reply-to root (or (get-text-property (point) 'gandalf-comment) root))))

(defconst gandalf--reply-mutation
  (concat "mutation($id: ID!, $body: String!) {"
          " addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $id, body: $body})"
          " { comment { id } } }")
  "GraphQL mutation replying to a review thread.")

(defun gandalf--reply-to (root &optional quoted)
  "Reply to the review thread whose first comment is ROOT.
The reply starts with the comment QUOTED, if given, quoted.
The reply goes through GraphQL, like on GitHub, since the REST API
refuses replies to outdated comments with HTTP 422.  REST is only
used when the GraphQL id of the thread is not known."
  (let* ((buf (current-buffer))
         (number gandalf--number)
         (thread-id (alist-get 'id (gandalf--thread-of root)))
         (ok (gandalf--after-change buf "Reply posted")))
    (let-alist root
      (gandalf--compose
       (format "Reply to %s on %s" .user.login .path)
       (lambda (text done)
         (gandalf--with-live-buffer buf
           (if thread-id
               (gandalf--graphql gandalf--reply-mutation
                                 `((id . ,thread-id) (body . ,text))
                                 :callback
                                 (lambda (pages)
                                   (if-let* ((errors (alist-get 'errors (car pages))))
                                       (funcall done (mapconcat (lambda (e) (alist-get 'message e))
                                                                errors "; "))
                                     (funcall (funcall ok done))))
                                 :errback done)
             (gandalf--api "POST" (format "repos/%s/pulls/%d/comments/%d/replies" gandalf--repo
                                          number .id)
                           :body `((body . ,text))
                           :callback (funcall ok done)
                           :errback done))))
       :initial (when quoted
                  (gandalf--quote (alist-get 'login (alist-get 'user quoted))
                                  (alist-get 'body quoted)))))))

(defun gandalf--quote (author body)
  "Return BODY by AUTHOR quoted for a reply.
Every line of BODY is quoted, and the result ends with a blank line,
so point goes on the line after it."
  (concat "> @" (or author "ghost") " wrote:\n"
          (mapconcat (lambda (l) (if (string-empty-p l) ">" (concat "> " l)))
                     (split-string (string-trim (gandalf--normalize body))
                                   "\r\n\\|[\r\n]")
                     "\n")
          "\n\n"))

(defun gandalf--quote-reply (author body)
  "Write a conversation comment replying to BODY by AUTHOR."
  (gandalf-conversation-comment (gandalf--quote author body)))

(defun gandalf--comment-on-file (path)
  "Write a comment about the file PATH as a whole."
  (gandalf--ensure-loaded)
  (let* ((buf (current-buffer))
         (number gandalf--number)
         (oid (alist-get 'headRefOid gandalf--pr))
         (ok (gandalf--after-change buf "Comment posted")))
    (gandalf--compose
     (format "Comment on %s" path)
     (lambda (text done)
       (gandalf--with-live-buffer buf
         (gandalf--api "POST" (format "repos/%s/pulls/%d/comments" gandalf--repo number)
                       :body `((body . ,text)
                               (commit_id . ,oid)
                               (path . ,path)
                               (subject_type . "file"))
                       :callback (funcall ok done)
                       :errback done))))))

(defconst gandalf--resolve-mutation
  "mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }"
  "GraphQL mutation resolving a review thread.")

(defconst gandalf--unresolve-mutation
  "mutation($id: ID!) { unresolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }"
  "GraphQL mutation unresolving a review thread.")

(defun gandalf--set-resolved (root resolve)
  "Resolve the thread whose first comment is ROOT, or unresolve it unless RESOLVE."
  (let ((info (or (gandalf--thread-of root)
                  (user-error "The resolution state of this thread is not known; try g")))
        (buf (current-buffer))
        (key (format "thread:%s" (alist-get 'id root))))
    (gandalf--graphql (if resolve gandalf--resolve-mutation gandalf--unresolve-mutation)
                      `((id . ,(alist-get 'id info)))
                      :callback
                      (lambda (pages)
                        (let-alist (car pages)
                          (when .errors
                            (error "%s" (mapconcat (lambda (e) (alist-get 'message e))
                                                   .errors "; "))))
                        (gandalf--with-live-buffer buf
                          ;; Fold on resolve, unfold on unresolve.
                          (if resolve
                              (setq gandalf--unfolded (delete key gandalf--unfolded))
                            (setq gandalf--folded (delete key gandalf--folded)
                                  gandalf--auto-folded (delete key gandalf--auto-folded)))
                          (gandalf--message "Conversation %s" (if resolve "resolved" "unresolved"))
                          (gandalf-refresh))))))

(defun gandalf-toggle-resolved ()
  "Resolve the comment thread at point, or unresolve it if it is resolved."
  (interactive nil gandalf-pr-mode)
  (gandalf--ensure-loaded)
  (let* ((root (or (get-text-property (point) 'gandalf-thread)
                   (user-error "Not on a comment thread")))
         (info (gandalf--thread-of root)))
    (gandalf--set-resolved root (not (alist-get 'isResolved info)))))

(defun gandalf-conversation-comment (&optional initial)
  "Add a comment to the pull request conversation.
INITIAL is the initial text of the comment."
  (interactive nil gandalf-pr-mode)
  (let* ((buf (current-buffer))
         (n (number-to-string gandalf--number))
         (ok (gandalf--after-change buf "Comment posted")))
    (gandalf--compose
     (format "Comment on #%s" n)
     (lambda (text done)
       (gandalf--with-live-buffer buf
         (gandalf--gh (list "pr" "comment" n "--body-file" "-")
                      :input text
                      :callback (funcall ok done)
                      :errback done)))
     :initial initial)))

(defun gandalf-edit-description ()
  "Edit the description of the pull request."
  (interactive nil gandalf-pr-mode)
  (gandalf--ensure-loaded)
  (let* ((buf (current-buffer))
         (n (number-to-string gandalf--number))
         (body (or (alist-get 'body gandalf--pr) ""))
         (ok (gandalf--after-change buf "Description updated")))
    (gandalf--compose
     (format "Description of #%s" n)
     (lambda (text done)
       (gandalf--with-live-buffer buf
         (gandalf--gh (list "pr" "edit" n "--body-file" "-")
                      :input text
                      :callback (funcall ok done)
                      :errback done)))
     :allow-empty t
     :initial (gandalf--normalize body))))

(defun gandalf-submit-review (event)
  "Submit a review of type EVENT: \"comment\", \"approve\" or \"request-changes\"."
  (interactive (list (completing-read "Review: " '("comment" "approve" "request-changes")
                                      nil t))
               gandalf-pr-mode)
  (let* ((buf (current-buffer))
         (n (number-to-string gandalf--number))
         (ok (gandalf--after-change buf (format "Review submitted (%s)" event))))
    (gandalf--compose
     (format "Review #%s: %s" n event)
     (lambda (text done)
       (gandalf--with-live-buffer buf
         (gandalf--gh (append (list "pr" "review" n (concat "--" event))
                              (unless (string-empty-p text) (list "--body-file" "-")))
                      :input (unless (string-empty-p text) text)
                      :callback (funcall ok done)
                      :errback done)))
     :allow-empty (equal event "approve"))))

;;;; Editing comments

(defun gandalf--viewer ()
  "Return your GitHub login, or nil if it is not known yet."
  (and gandalf--reactions (gethash :viewer gandalf--reactions)))

(defun gandalf--own-p (login)
  "Return non-nil if LOGIN is you."
  (and login (equal login (gandalf--viewer))))

(defun gandalf--edit-button (login id body what)
  "Insert a button editing comment ID with BODY, if LOGIN is you.
WHAT describes it, like \"comment\" or \"review\"."
  (when (and id (gandalf--own-p login))
    (insert " ")
    (gandalf--button "Edit" (lambda () (gandalf--edit-comment id body what))
                     (format "Edit your %s" what))))

(defun gandalf--edit-comment (id body what)
  "Edit the comment or review ID, whose text is BODY, described by WHAT."
  (let* ((buf (current-buffer))
         (mutation (or (cdr (assoc (car (split-string id "_")) gandalf--update-comment-mutations))
                       (user-error "Cannot edit this %s" what))))
    (gandalf--compose
     (format "Edit your %s" what)
     (lambda (text done)
       (gandalf--with-live-buffer buf
         (gandalf--graphql
          mutation `((id . ,id) (body . ,text))
          :callback (lambda (pages)
                      (let-alist (car pages)
                        (if .errors
                            (funcall done (mapconcat (lambda (e) (alist-get 'message e))
                                                     .errors "; "))
                          (funcall done nil)
                          (gandalf--message "Your %s was updated" what)
                          (gandalf--with-live-buffer buf (gandalf-refresh)))))
          :errback done)))
     :initial (gandalf--normalize body))))

(defun gandalf-edit-comment ()
  "Edit your own comment or review at point."
  (interactive nil gandalf-pr-mode)
  (gandalf--ensure-loaded)
  (pcase-let ((`(,id ,login ,body ,what)
               (or (get-text-property (point) 'gandalf-editable)
                   (let ((root (get-text-property (point) 'gandalf-thread)))
                     (and root (let-alist root (list .node_id .user.login .body "comment"))))
                   (user-error "Not on a comment"))))
    (cond ((null (gandalf--viewer))
           (user-error "Your GitHub login is not known yet; try g"))
          ((not (gandalf--own-p login))
           (user-error "You can only edit your own comments"))
          (t (gandalf--edit-comment id body what)))))

;;;; Reactions

(defconst gandalf--reaction-emojis
  '(("THUMBS_UP" "👍" "thumbs up +1")
    ("THUMBS_DOWN" "👎" "thumbs down -1")
    ("LAUGH" "😄" "laugh")
    ("HOORAY" "🎉" "hooray")
    ("CONFUSED" "😕" "confused")
    ("HEART" "❤️" "heart")
    ("ROCKET" "🚀" "rocket")
    ("EYES" "👀" "eyes"))
  "The reactions GitHub offers: (CONTENT EMOJI NAME).")

(add-to-list 'completion-category-defaults
             '(gandalf-reaction (styles basic substring flex)))

(defun gandalf--reaction-emoji (content)
  "Return the emoji for the reaction CONTENT, such as ROCKET."
  (or (cadr (assoc content gandalf--reaction-emojis)) content))

(defun gandalf--reaction-groups (id)
  "Return the reaction groups of the node ID that someone has reacted with."
  (cl-remove-if (lambda (g) (zerop (or (let-alist g .reactors.totalCount) 0)))
                (and id gandalf--reactions (gethash id gandalf--reactions))))

(defun gandalf--reactions-line (id)
  "Return the reactions on node ID as a line of buttons, or nil if there are none.
Each button toggles your own reaction of that kind."
  (when-let* ((groups (gandalf--reaction-groups id)))
    (mapconcat
     (lambda (g)
       (let-alist g
         (let* ((emoji (or (cadr (assoc .content gandalf--reaction-emojis)) .content))
                (logins (delq nil (mapcar (lambda (n) (alist-get 'login n)) .reactors.nodes)))
                (more (- .reactors.totalCount (length logins)))
                (who (format "%s %s%s" emoji (string-join logins ", ")
                             (if (> more 0) (format " and %d more" more) "")))
                (content .content))
           (make-text-button
            (format "%s %d" emoji .reactors.totalCount) nil
            'face (if .viewerHasReacted 'gandalf-reaction-mine 'gandalf-reaction)
            'follow-link t
            'gandalf-reactors who
            'help-echo #'gandalf--reactors-help-echo
            'action (lambda (_) (gandalf--toggle-reaction id content))))))
     groups "  ")))

(defun gandalf--show-reactors ()
  "Show who made the reaction at point in the echo area.
Run from `post-command-hook' in `gandalf-pr-mode'.  Each command
clears the echo area, so this shows them again after every command
on a reaction, unless they are still showing."
  (when-let* ((who (get-text-property (point) 'gandalf-reactors)))
    (unless (equal (current-message) who)
      (gandalf--echo-reactors who))))

(defun gandalf--echo-reactors (who)
  "Show WHO, the people behind a reaction, in the echo area."
  (unless (or (active-minibuffer-window) cursor-in-echo-area)
    (let ((message-log-max nil))
      (message "%s" who))))

(defun gandalf--reactors-help-echo (_window object pos)
  "Show who made the reaction at POS in OBJECT when the mouse is over it.
The names go in the echo area, not a tooltip.  This runs during
redisplay, where a message may be lost, so it is shown right after."
  (when-let* ((who (get-text-property pos 'gandalf-reactors
                                      (if (bufferp object) object (current-buffer)))))
    (run-at-time 0 nil #'gandalf--echo-reactors who)
    nil))

(defun gandalf--insert-reactions (id prefix)
  "Insert the reactions on node ID, if any, displayed with PREFIX."
  (when-let* ((line (gandalf--reactions-line id)))
    (gandalf--insert-indented line prefix)))

(defun gandalf--reaction-subject ()
  "Return (ID . DESCRIPTION) of what a reaction at point goes on.
That is the comment or review at point, or else the pull request."
  (or (get-text-property (point) 'gandalf-reaction-subject)
      ;; On a thread's own buttons, react to its first comment.
      (when-let* ((root (get-text-property (point) 'gandalf-thread))
                  (id (alist-get 'node_id root)))
        (cons id (format "%s's comment" (or (let-alist root .user.login) "ghost"))))
      (cons (or (alist-get 'id gandalf--pr)
                (user-error "The pull request id is not known; try g"))
            "the pull request")))

(defun gandalf--toggle-reaction (id content)
  "Add the reaction CONTENT to node ID, or remove it if you have already made it."
  (let* ((mine (cl-find-if (lambda (g) (and (equal (alist-get 'content g) content)
                                            (alist-get 'viewerHasReacted g)))
                           (gandalf--reaction-groups id)))
         (emoji (cadr (assoc content gandalf--reaction-emojis)))
         (buf (current-buffer)))
    (gandalf--graphql (if mine gandalf--remove-reaction-mutation gandalf--add-reaction-mutation)
                      `((id . ,id) (content . ,content))
                      :callback
                      (lambda (pages)
                        (let-alist (car pages)
                          (when .errors
                            (error "%s" (mapconcat (lambda (e) (alist-get 'message e))
                                                   .errors "; "))))
                        (gandalf--message "%s %s" (if mine "Removed" "Reacted with") emoji)
                        (gandalf--with-live-buffer buf
                          (gandalf--refresh-reactions))))))

(defun gandalf--refresh-reactions ()
  "Fetch the reactions again and redisplay the pull request."
  (let ((buf (current-buffer)))
    (pcase-let ((`(,owner ,name) (split-string gandalf--repo "/")))
      (gandalf--graphql gandalf--reactions-query
                        `((owner . ,owner) (name . ,name) (number . ,gandalf--number))
                        :callback (lambda (pages)
                                    (gandalf--with-live-buffer buf
                                      (setq gandalf--reactions (gandalf--reaction-table pages))
                                      (gandalf--render)))))))

(defun gandalf--react-at-point ()
  "Run `gandalf-react' interactively, for buttons."
  (call-interactively #'gandalf-react))

(defun gandalf-react (id content)
  "Toggle your reaction CONTENT on node ID.
Interactively, react to the comment or review at point, or to the
pull request itself elsewhere, choosing the emoji.  Choosing one you
have already reacted with removes it, like on GitHub."
  (interactive
   (progn
     (gandalf--ensure-loaded)
     (pcase-let* ((`(,id . ,what) (gandalf--reaction-subject))
                  (mine (mapcar (lambda (g) (alist-get 'content g))
                                (cl-remove-if-not (lambda (g) (alist-get 'viewerHasReacted g))
                                                  (gandalf--reaction-groups id))))
                  (choices (mapcar (pcase-lambda (`(,content ,_emoji ,name))
                                     (cons name content))
                                   gandalf--reaction-emojis))
                  (annotate (lambda (name)
                              (when (member (cdr (assoc name choices)) mine)
                                "  (remove)")))
                  (choice (completing-read
                           (format "React to %s: " what)
                           (lambda (string pred action)
                             (if (eq action 'metadata)
                                 `(metadata (category . gandalf-reaction)
                                            (display-sort-function . identity)
                                            (affixation-function
                                             . ,(lambda (names)
                                                  (mapcar (lambda (name)
                                                            (list name
                                                                  (concat (gandalf--reaction-emoji
                                                                           (cdr (assoc name choices)))
                                                                          " ")
                                                                  (or (funcall annotate name) "")))
                                                          names))))
                               (complete-with-action action choices string pred)))
                           nil t)))
       (list id (cdr (assoc choice choices)))))
   gandalf-pr-mode)
  (gandalf--toggle-reaction id content))

;;;; Suggestions

(defun gandalf--suggestion-target (comment)
  "Return (TARGET-LINES . HINT) for the lines a suggestion in COMMENT replaces."
  (let-alist comment
    (unless (equal (or .side "RIGHT") "RIGHT")
      (user-error "This suggestion is on removed lines and cannot be applied"))
    (let* ((end (or .original_line .line))
           (start (or .original_start_line .start_line end))
           (n (and end (1+ (- end start))))
           (target (and n (gandalf--hunk-target-lines .diff_hunk n))))
      (unless (and target (= (length target) n))
        (user-error "Cannot work out which lines this suggestion replaces"))
      (cons target (or .start_line .line start)))))

(defun gandalf--read-suggestion (comment)
  "Return the replacement lines of a suggestion in COMMENT, asking if several."
  (let ((blocks (or (gandalf--suggestions (alist-get 'body comment))
                    (user-error "This comment has no suggested change"))))
    (if (null (cdr blocks))
        (car blocks)
      (let* ((choices (cl-loop for b in blocks for i from 1
                               collect (cons (format "%d: %s" i
                                                     (truncate-string-to-width
                                                      (or (car b) "(delete lines)") 60))
                                             b)))
             (choice (completing-read "Suggestion: " choices nil t)))
        (cdr (assoc choice choices))))))

(defun gandalf-apply-suggestion (&optional method)
  "Apply the suggested change in the comment at point.
METHOD is `commit' or `local'; it defaults to
`gandalf-apply-suggestion-method'."
  (interactive nil gandalf-pr-mode)
  (gandalf--ensure-loaded)
  (let* ((comment (or (get-text-property (point) 'gandalf-comment)
                      (user-error "Not on a comment")))
         (replacement (gandalf--read-suggestion comment))
         (target (gandalf--suggestion-target comment))
         (method (or method
                     (if (eq gandalf-apply-suggestion-method 'ask)
                         (intern (completing-read
                                  "Apply suggestion: "
                                  '("commit" "local") nil t nil nil "commit"))
                       gandalf-apply-suggestion-method))))
    (pcase method
      ('commit (gandalf--apply-suggestion-commit comment (car target) (cdr target) replacement))
      ('local (gandalf--apply-suggestion-local comment (car target) (cdr target) replacement))
      (_ (user-error "Unknown method %s" method)))))

(defun gandalf--url-path (path)
  "URL-escape each segment of repository PATH."
  (mapconcat #'url-hexify-string (split-string path "/") "/"))

(defun gandalf--apply-suggestion-commit (comment target hint replacement)
  "Commit REPLACEMENT for TARGET lines (near HINT) of COMMENT's file.
The commit is made on the pull request's head branch."
  (let-alist gandalf--pr
    (let* ((buf (current-buffer))
           (owner (or .headRepositoryOwner.login
                      (user-error "The head repository of this pull request is gone")))
           (repo .headRepository.name)
           (branch .headRefName)
           (path (alist-get 'path comment))
           (contents (format "repos/%s/%s/contents/%s" owner repo (gandalf--url-path path))))
      (unless (y-or-n-p (format "Commit suggestion to %s on %s/%s:%s? "
                                path owner repo branch))
        (user-error "Cancelled"))
      (gandalf--message "Fetching %s…" path)
      (gandalf--api
       "GET" (concat contents "?ref=" (url-hexify-string branch))
       :callback
       (lambda (file)
         (let* ((content (decode-coding-string
                          (base64-decode-string
                           (replace-regexp-in-string "\n" "" (alist-get 'content file)))
                          'utf-8))
                (new (gandalf--replace-lines content target hint replacement)))
           (unless new
             (error "The lines this suggestion replaces have changed on %s" branch))
           (gandalf--with-live-buffer buf
             (gandalf--api
              "PUT" contents
              :body `((message . ,(format "Apply suggestion from code review\n\nSuggested by @%s in %s"
                                          (let-alist comment .user.login)
                                          (alist-get 'html_url comment)))
                      (content . ,(base64-encode-string (encode-coding-string new 'utf-8) t))
                      (sha . ,(alist-get 'sha file))
                      (branch . ,branch))
              :callback
              (lambda (res)
                (let ((sha (or (let-alist res .commit.sha) "")))
                  (gandalf--message "Committed suggestion to %s (%s)" branch
                           (substring sha 0 (min 8 (length sha)))))
                (gandalf--with-live-buffer buf (gandalf-refresh)))))))))))

(defun gandalf--apply-suggestion-local (comment target hint replacement)
  "Replace TARGET lines (near HINT) of COMMENT's file with REPLACEMENT locally."
  (let* ((path (alist-get 'path comment))
         (file (expand-file-name path (gandalf--repo-root)))
         (number gandalf--number))
    (unless (file-exists-p file)
      (user-error "%s does not exist locally" path))
    (with-current-buffer (find-file-noselect file)
      (let* ((lines (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n"))
             (i (or (gandalf--find-lines lines target hint)
                    (user-error "The lines this suggestion replaces are not in %s; is PR #%d checked out?"
                                path number))))
        (save-excursion
          (goto-char (point-min))
          (forward-line i)
          (let ((beg (point)))
            (forward-line (length target))
            (let ((no-final-newline (and (eobp) (not (bolp)))))
              (delete-region beg (point))
              (goto-char beg)
              (insert (mapconcat #'identity replacement "\n")
                      (if (and no-final-newline replacement) "" (if replacement "\n" ""))))))
        (pop-to-buffer (current-buffer))
        (goto-char (point-min))
        (forward-line i)
        (gandalf--message "Applied suggestion to %s; save the buffer to keep it" path)))))

;;;; Reviewers and agents

(defvar-local gandalf--contributors nil
  "Logins of the repository's contributors, or `failed'.
Fetched the first time reviewers are asked for.")

(defun gandalf--contributors ()
  "Return the logins of the repository's contributors, most active first.
They are fetched once per buffer; on failure the list is empty."
  (unless gandalf--contributors
    (let ((buf (current-buffer)) done)
      (gandalf--api "GET" (format "repos/%s/contributors?per_page=100" gandalf--repo)
                    :callback
                    (lambda (users)
                      (gandalf--with-live-buffer buf
                        (setq gandalf--contributors
                              (or (delq nil (mapcar
                                             (lambda (u)
                                               (let-alist u
                                                 (unless (or (equal .type "Bot")
                                                             (string-suffix-p "[bot]" (or .login "")))
                                                   .login)))
                                             users))
                                  'failed)))
                      (setq done t))
                    :errback
                    ;; gh's error is already in the log; completing
                    ;; without contributors is better than failing.
                    (lambda (_)
                      (gandalf--with-live-buffer buf (setq gandalf--contributors 'failed))
                      (setq done t)))
      (let ((deadline (+ (float-time) 10)))
        (while (and (not done) (< (float-time) deadline))
          (accept-process-output nil 0.05)))))
  (and (listp gandalf--contributors) gandalf--contributors))

(defun gandalf--reviewer-candidates ()
  "Return the reviewers to offer: configured ones, past reviewers and contributors.
The pull request's author is left out, since GitHub does not let
them review their own pull request."
  (let ((author (let-alist gandalf--pr .author.login)))
    (remove author
            (delete-dups
             (delq nil
                   (append gandalf-reviewer-candidates
                           (mapcar (lambda (r) (let-alist r .author.login))
                                   (alist-get 'reviews gandalf--pr))
                           (gandalf--contributors)))))))

(defun gandalf-request-review (reviewers)
  "Request reviews from REVIEWERS.
Reviewers are user logins, ORG/TEAM names, or \"@copilot\" for
GitHub's Copilot code review agent."
  (interactive
   (progn
     (gandalf--ensure-loaded)
     (list (completing-read-multiple
            "Request review from (comma separated): "
            (gandalf--reviewer-candidates))))
   gandalf-pr-mode)
  (let ((reviewers (cl-remove-if #'string-blank-p (mapcar #'string-trim reviewers)))
        (buf (current-buffer)))
    (unless reviewers (user-error "No reviewers given"))
    (gandalf--gh (list "pr" "edit" (number-to-string gandalf--number)
                       "--add-reviewer" (string-join reviewers ","))
                 :callback (lambda (_)
                             (gandalf--message "Requested review from %s" (string-join reviewers ", "))
                             (gandalf--with-live-buffer buf (gandalf-refresh))))))

(defvar-local gandalf--agent-source nil
  "Pull request buffer an agent review buffer belongs to.")
(defvar-local gandalf--agent-output-start nil
  "Marker at the start of the agent's output.")
(defvar-local gandalf--agent-output-end nil
  "Marker at the end of the agent's output, set when it finishes.")

(defvar-keymap gandalf-agent-mode-map
  :doc "Keymap for `gandalf-agent-mode'."
  "C" #'gandalf-agent-post)

(define-derived-mode gandalf-agent-mode special-mode "Gandalf-Agent"
  "Major mode showing the output of a local review agent.

\\{gandalf-agent-mode-map}"
  (setq-local truncate-lines nil)
  (visual-line-mode 1))

(defun gandalf--agent-input ()
  "Return the text sent to a local review agent."
  (let-alist gandalf--pr
    (format "%s\n# Pull request #%d: %s\n\n%s\n\n```diff\n%s```\n"
            gandalf-agent-prompt .number .title
            (string-trim (gandalf--normalize .body))
            gandalf--raw-diff)))

(defun gandalf-agent-review (command)
  "Run the local review agent COMMAND on the pull request.
The output is streamed into a buffer as it arrives."
  (interactive
   (progn
     (gandalf--ensure-loaded)
     (list (let* ((choice (completing-read "Review agent (or a shell command): "
                                           gandalf-agent-commands nil nil nil nil
                                           (caar gandalf-agent-commands))))
             (or (cdr (assoc choice gandalf-agent-commands)) choice))))
   gandalf-pr-mode)
  (let* ((source (current-buffer))
         (input (gandalf--agent-input))
         (dir (or (ignore-errors (gandalf--repo-root))
                  temporary-file-directory))
         (buf (get-buffer-create (format "*gandalf-agent: %s*"
                                         (string-trim (buffer-name) "\\*gandalf: " "\\*")))))
    (with-current-buffer buf
      (when-let* ((p (get-buffer-process buf)))
        (delete-process p))
      (gandalf-agent-mode)
      (setq default-directory dir
            gandalf--agent-source source)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (format "$ %s\n\n" command) 'face 'gandalf-hint)))
      (setq gandalf--agent-output-start (point-max-marker)
            gandalf--agent-output-end nil)
      (setq mode-line-process " running…")
      (gandalf--log-insert (concat "cd " (gandalf--shell-quote dir) " && "
                                   (format "printf %%s %s | " (gandalf--shell-quote input))
                                   command)
                           "$ ")
      (let ((proc (make-process
                   :name "gandalf-agent"
                   :buffer buf
                   :command (list shell-file-name shell-command-switch command)
                   :connection-type 'pipe
                   :noquery t
                   :filter #'gandalf--agent-filter
                   :sentinel #'gandalf--agent-sentinel)))
        (set-marker (process-mark proc) (point-max))
        (process-send-string proc input)
        (process-send-eof proc)))
    (display-buffer buf)))

(defun gandalf--agent-filter (proc string)
  "Insert agent output STRING from PROC at the end of its buffer."
  (gandalf--with-live-buffer (process-buffer proc)
    (let ((inhibit-read-only t)
          (follow (= (point) (process-mark proc))))
      (save-excursion
        (goto-char (process-mark proc))
        (insert string)
        (set-marker (process-mark proc) (point)))
      (when follow (goto-char (process-mark proc))))))

(defun gandalf--agent-sentinel (proc _event)
  "Report when the agent PROC finishes."
  (unless (process-live-p proc)
    (gandalf--with-live-buffer (process-buffer proc)
      (let ((inhibit-read-only t)
            (ok (and (eq (process-status proc) 'exit) (zerop (process-exit-status proc)))))
        (setq mode-line-process (if ok " done" " failed"))
        (setq gandalf--agent-output-end (copy-marker (process-mark proc)))
        (gandalf--log "agent output:\n%s"
                      (buffer-substring-no-properties gandalf--agent-output-start
                                                      gandalf--agent-output-end))
        (save-excursion
          (goto-char (point-max))
          (insert (propertize
                   (if ok
                       (substitute-command-keys
                        "\n\nAgent finished.  \\<gandalf-agent-mode-map>\\[gandalf-agent-post] posts this review as a PR comment.\n")
                     (format "\n\nAgent exited with status %s.\n" (process-exit-status proc)))
                   'face 'gandalf-hint)))
        (gandalf--message "Review agent %s" (if ok "finished" "failed"))))))

(defun gandalf-agent-post ()
  "Edit the agent's output and post it as a conversation comment."
  (interactive nil gandalf-agent-mode)
  (unless gandalf--agent-output-end
    (user-error "The agent has not finished yet"))
  (let ((text (buffer-substring-no-properties gandalf--agent-output-start
                                              gandalf--agent-output-end))
        (source gandalf--agent-source))
    (unless (buffer-live-p source)
      (user-error "The pull request buffer is gone"))
    (with-current-buffer source
      (let* ((n (number-to-string gandalf--number))
             (ok (gandalf--after-change source "Agent review posted")))
        (gandalf--compose
         (format "Comment on #%s" n)
         (lambda (body done)
           (gandalf--with-live-buffer source
             (gandalf--gh (list "pr" "comment" n "--body-file" "-")
                          :input body
                          :callback (funcall ok done)
                          :errback done)))
         :initial (string-trim text))))))

(defun gandalf-merge (method)
  "Merge the pull request with METHOD: \"merge\", \"squash\" or \"rebase\".
The merge only goes through if the head of the branch is still the
commit shown, so commits pushed since the last refresh are never
merged unseen."
  (interactive
   (progn
     (gandalf--ensure-loaded)
     (unless (gandalf--mergeable-p)
       (user-error "This pull request is not ready to be merged; try g"))
     (list (if (eq gandalf-merge-method 'ask)
               (completing-read "Merge method: " '("squash" "merge" "rebase") nil t)
             (symbol-name gandalf-merge-method))))
   gandalf-pr-mode)
  (let ((buf (current-buffer))
        (n (number-to-string gandalf--number)))
    (let-alist gandalf--pr
      (when (y-or-n-p (format "%s PR #%s \"%s\" into %s? "
                              (pcase method
                                ("squash" "Squash and merge")
                                ("rebase" "Rebase and merge")
                                (_ "Merge"))
                              n .title .baseRefName))
        (gandalf--message "Merging #%s…" n)
        (gandalf--gh (list "pr" "merge" n (concat "--" method)
                           "--match-head-commit" .headRefOid)
                     :callback (lambda (_)
                                 (gandalf--message "Merged PR #%s" n)
                                 (gandalf--with-live-buffer buf (gandalf-refresh))))))))

(defun gandalf-checkout ()
  "Check out the pull request branch in the local repository."
  (interactive nil gandalf-pr-mode)
  (let ((n (number-to-string gandalf--number)))
    (when (y-or-n-p (format "Check out PR #%s in %s? " n (gandalf--repo-root)))
      (gandalf--message "Checking out #%s…" n)
      (gandalf--gh (list "pr" "checkout" n)
                   :callback (lambda (_) (gandalf--message "Checked out PR #%s" n))))))

;;;; Menu

(transient-define-prefix gandalf-dispatch ()
  "Commands for reviewing a pull request."
  [["Review"
    ("c" "Comment on line/region" gandalf-comment)
    ("r" "Reply to thread" gandalf-reply)
    ("C" "Conversation comment" gandalf-conversation-comment)
    ("e" "Edit description" gandalf-edit-description)
    ("s" "Submit review" gandalf-submit-review)
    ("A" "Apply suggestion" gandalf-apply-suggestion)
    ("R" "Resolve/unresolve thread" gandalf-toggle-resolved)
    ("+" "React with emoji" gandalf-react)
    ("E" "Edit your comment" gandalf-edit-comment)]
   ["Reviewers"
    ("v" "Request reviewers" gandalf-request-review)
    ("V" "Run local agent" gandalf-agent-review)]
   ["Navigate"
    ("n" "Next section/hunk" gandalf-next-section :transient t)
    ("p" "Previous section/hunk" gandalf-previous-section :transient t)
    ("M-n" "Next comment" gandalf-next-thread :transient t)
    ("M-p" "Previous comment" gandalf-previous-thread :transient t)
    ("N" "Next unresolved comment" gandalf-next-unresolved :transient t)
    ("P" "Previous unresolved comment" gandalf-previous-unresolved :transient t)
    ("TAB" "Fold section" gandalf-toggle-section)]
   ["Pull request"
    ("g" "Refresh" gandalf-refresh)
    ("o" "Open in browser" gandalf-browse)
    ("w" "Copy URI at point" gandalf-copy-uri)
    ("k" "Check out" gandalf-checkout)
    ("M" "Merge" gandalf-merge)
    ("$" "Show log" gandalf-show-log)
    ("RET" "Visit file, commit or check log" gandalf-visit)]])

(provide 'gandalf)
;;; gandalf.el ends here
