;;; gandalf_test.el --- Tests for gandalf.el  -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with `make test'.  Tests that exercise gh use a fake gh script
;; (test/fake-gh) that replays canned responses and logs its arguments.

;;; Code:

(require 'ert)
(require 'gandalf)

(defconst gandalf-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding the tests.")

;;;; Diff parsing

(defconst gandalf-test--diff
  "diff --git a/src/main.go b/src/main.go
index 1111111..2222222 100644
--- a/src/main.go
+++ b/src/main.go
@@ -1,4 +1,5 @@
 package main
-import \"fmt\"
+import (
+\t\"fmt\"
+)

@@ -10,2 +11,2 @@ func main() {
 \tfmt.Println(\"a\")
-\tfmt.Println(\"b\")
+\tfmt.Println(\"c\")
\\ No newline at end of file
diff --git a/new.txt b/new.txt
new file mode 100644
index 0000000..3333333
--- /dev/null
+++ b/new.txt
@@ -0,0 +1 @@
+hello
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
--- a/gone.txt
+++ /dev/null
@@ -1 +0,0 @@
-bye
diff --git a/old name.txt b/new name.txt
similarity index 100%
rename from old name.txt
rename to new name.txt
diff --git a/logo.png b/logo.png
Binary files a/logo.png and b/logo.png differ
"
  "A diff covering the cases the parser has to handle.")

(ert-deftest gandalf-test-parse-diff-files ()
  (let ((files (gandalf--parse-diff gandalf-test--diff)))
    (should (equal (mapcar #'gandalf--file-path files)
                   '("src/main.go" "new.txt" "gone.txt" "new name.txt" "logo.png")))
    (should (equal (mapcar #'gandalf--file-status files)
                   '("modified" "added" "deleted" "renamed" "modified")))
    (should (equal (gandalf--file-old (nth 3 files)) "old name.txt"))
    (should (gandalf--file-binary (nth 4 files)))
    (should-not (gandalf--file-binary (nth 0 files)))))

(ert-deftest gandalf-test-parse-diff-line-numbers ()
  (let ((lines (gandalf--file-lines (car (gandalf--parse-diff gandalf-test--diff)))))
    (should (equal lines
                   '((hunk "@@ -1,4 +1,5 @@" nil nil)
                     (context "package main" 1 1)
                     (del "import \"fmt\"" 2 nil)
                     (add "import (" nil 2)
                     (add "\t\"fmt\"" nil 3)
                     (add ")" nil 4)
                     (context "" 3 5)
                     (hunk "@@ -10,2 +11,2 @@ func main() {" nil nil)
                     (context "\tfmt.Println(\"a\")" 10 11)
                     (del "\tfmt.Println(\"b\")" 11 nil)
                     (add "\tfmt.Println(\"c\")" nil 12)
                     (meta "\\ No newline at end of file" nil nil))))))

(ert-deftest gandalf-test-parse-diff-deleted-and-added ()
  (let ((files (gandalf--parse-diff gandalf-test--diff)))
    (should (equal (gandalf--file-lines (nth 1 files))
                   '((hunk "@@ -0,0 +1 @@" nil nil) (add "hello" nil 1))))
    (should (equal (gandalf--file-lines (nth 2 files))
                   '((hunk "@@ -1 +0,0 @@" nil nil) (del "bye" 1 nil))))))

(ert-deftest gandalf-test-parse-diff-crlf-and-empty ()
  (should (null (gandalf--parse-diff "")))
  (let ((f (car (gandalf--parse-diff
                 "diff --git a/x b/x\r\n--- a/x\r\n+++ b/x\r\n@@ -1 +1 @@\r\n-a\r\n+b\r\n"))))
    (should (equal (gandalf--file-lines f)
                   '((hunk "@@ -1 +1 @@" nil nil) (del "a" 1 nil) (add "b" nil 1))))))

(ert-deftest gandalf-test-parse-diff-header-looking-content ()
  "Lines inside a hunk that look like headers are content."
  (let ((f (car (gandalf--parse-diff
                 "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n--- a\n+++ b\n"))))
    (should (equal (gandalf--file-lines f)
                   '((hunk "@@ -1,2 +1,2 @@" nil nil) (del "-- a" 1 nil) (add "++ b" nil 1))))))

;;;; Suggestions

(ert-deftest gandalf-test-suggestions ()
  (should (equal (gandalf--suggestions "Looks good") nil))
  (should (equal (gandalf--suggestions "Try:\n```suggestion\nfoo()\nbar()\n```\nthanks")
                 '(("foo()" "bar()"))))
  (should (equal (gandalf--suggestions "```suggestion\n```") '(())))
  (should (equal (gandalf--suggestions "````suggestion\n```go\nx\n```\n````")
                 '(("```go" "x" "```"))))
  (should (equal (gandalf--suggestions "~~~ suggestion\r\na\r\n~~~") '(("a"))))
  (should (equal (gandalf--suggestions "```suggestion\nunterminated") nil))
  (should (equal (gandalf--suggestions "```go\nnot one\n```") nil))
  (should (equal (gandalf--suggestions "```suggestion\na\n```\n```suggestion\nb\n```")
                 '(("a") ("b")))))

(ert-deftest gandalf-test-hunk-target-lines ()
  (let ((hunk "@@ -1,4 +1,4 @@\n one\n-two\n+TWO\n three"))
    (should (equal (gandalf--hunk-target-lines hunk 1) '("three")))
    (should (equal (gandalf--hunk-target-lines hunk 2) '("TWO" "three")))
    (should (equal (gandalf--hunk-target-lines hunk 3) '("one" "TWO" "three")))))

(ert-deftest gandalf-test-find-lines ()
  (let ((lines '("a" "x" "b" "x" "c")))
    (should (= (gandalf--find-lines lines '("x") 2) 1))
    (should (= (gandalf--find-lines lines '("x") 4) 3))
    (should (= (gandalf--find-lines lines '("x" "c") 1) 3))
    (should (null (gandalf--find-lines lines '("y") 1)))
    (should (null (gandalf--find-lines lines '() 1)))
    (should (= (gandalf--find-lines '("a\r" "b\r") '("b") 1) 1))))

(ert-deftest gandalf-test-replace-lines ()
  (should (equal (gandalf--replace-lines "a\nb\nc\n" '("b") 2 '("B1" "B2"))
                 "a\nB1\nB2\nc\n"))
  (should (equal (gandalf--replace-lines "a\nb\nc" '("c") 3 '("C")) "a\nb\nC"))
  (should (equal (gandalf--replace-lines "a\nb\nc\n" '("a" "b") 1 '()) "c\n"))
  (should (equal (gandalf--replace-lines "a\n" '("a") 1 '()) ""))
  (should (equal (gandalf--replace-lines "a\r\nb\r\n" '("b") 2 '("X")) "a\r\nX\r\n"))
  (should (null (gandalf--replace-lines "a\nb\n" '("zz") 1 '("X")))))

;;;; Threads

(ert-deftest gandalf-test-threads ()
  (let* ((cs '(((id . 1) (body . "root a"))
               ((id . 2) (body . "root b"))
               ((id . 3) (in_reply_to_id . 1) (body . "reply a1"))
               ((id . 4) (in_reply_to_id . 99) (body . "orphan"))
               ((id . 5) (in_reply_to_id . 1) (body . "reply a2"))))
         (threads (gandalf--threads cs)))
    (should (equal (mapcar (lambda (th) (mapcar (lambda (c) (alist-get 'id c)) th)) threads)
                   '((1 3 5) (2) (4))))))

;;;; Helpers

(ert-deftest gandalf-test-json-encode-drops-nil ()
  (should (equal (json-parse-string (gandalf--json-encode '((a . 1) (b . nil) (c . "x")))
                                    :object-type 'alist)
                 '((a . 1) (c . "x")))))

(ert-deftest gandalf-test-humanize-and-faces ()
  (should (equal (gandalf--humanize "CHANGES_REQUESTED") "changes requested"))
  (should (equal (gandalf--humanize nil) ""))
  (should (eq (gandalf--review-face "APPROVED") 'gandalf-good))
  (should (eq (gandalf--review-face "CHANGES_REQUESTED") 'gandalf-bad))
  (should (eq (gandalf--review-face "") 'default)))

(ert-deftest gandalf-test-review-summary ()
  (cl-flet ((review (login state) `((author (login . ,login)) (state . ,state))))
    (let ((reviews (list (review "alice" "CHANGES_REQUESTED")
                         (review "bob" "APPROVED")
                         (review "alice" "APPROVED")
                         (review "alice" "COMMENTED")
                         (review "carol" "APPROVED")
                         (review "carol" "DISMISSED")
                         (review "dave" "CHANGES_REQUESTED"))))
      (should (equal (gandalf--reviewer-states reviews)
                     '(("alice" . "APPROVED") ("bob" . "APPROVED")
                       ("carol" . "DISMISSED") ("dave" . "CHANGES_REQUESTED"))))
      (let ((out (gandalf--review-summary "CHANGES_REQUESTED" reviews)))
        (should (equal (substring-no-properties out)
                       "approved by alice, bob; changes requested by dave"))
        (should (eq (get-text-property 0 'face out) 'gandalf-good))
        (should (get-text-property (string-search "bob" out) 'button out))))
    (should (equal (substring-no-properties
                    (gandalf--review-summary "REVIEW_REQUIRED" (list (review "bob" "APPROVED"))))
                   "review required, approved by bob"))
    (should (equal (substring-no-properties (gandalf--review-summary "APPROVED" nil))
                   "approved"))
    (should (null (gandalf--review-summary nil nil)))))

(ert-deftest gandalf-test-reviewer-link ()
  (let ((gandalf--pr '((url . "https://github.example/acme/app/pull/1")))
        (gandalf--repo "acme/app"))
    (let ((user (gandalf--reviewer-link '((login . "bob")))))
      (should (equal (substring-no-properties user) "bob"))
      (should (equal (get-text-property 0 'gandalf-uri user) "https://github.example/bob")))
    (let ((team (gandalf--reviewer-link '((slug . "core") (name . "Core team")))))
      (should (equal (substring-no-properties team) "Core team"))
      (should (equal (get-text-property 0 'gandalf-uri team)
                     "https://github.example/orgs/acme/teams/core")))
    (should (equal (get-text-property 0 'gandalf-uri
                                      (gandalf--reviewer-link '((slug . "other/devs"))))
                   "https://github.example/orgs/other/teams/devs"))
    (should (equal (get-text-property 0 'gandalf-uri
                                      (gandalf--reviewer-link
                                       '((slug . "devs") (organization (login . "corp")))))
                   "https://github.example/orgs/corp/teams/devs"))))

(ert-deftest gandalf-test-checks-summary ()
  (should (null (gandalf--checks-summary nil)))
  (should (equal (substring-no-properties
                  (gandalf--checks-summary '(((conclusion . "SUCCESS"))
                                             ((conclusion . "FAILURE"))
                                             ((state . "PENDING"))
                                             ((conclusion . "SKIPPED"))
                                             ((conclusion . "SUCCESS")))))
                 "1 failed, 1 pending, 2 passed, 1 skipped")))

;;;; Checks

(ert-deftest gandalf-test-check-helpers ()
  (should (equal (gandalf--check-job "https://github.com/a/b/actions/runs/7/job/701")
                 '("github.com" "a/b" "701")))
  (should (equal (gandalf--check-job "https://ghe.example.com/a/b/actions/runs/7/jobs/9?pr=1")
                 '("ghe.example.com" "a/b" "9")))
  (should-not (gandalf--check-job "https://jenkins.example.com/job/widgets/42/"))
  (should-not (gandalf--check-job nil))
  (should (equal (gandalf--check-name '((name . "test") (workflowName . "CI"))) "CI / test"))
  (should (equal (gandalf--check-name '((context . "ci/jenkins"))) "ci/jenkins"))
  (should (equal (gandalf--check-duration '((startedAt . "2026-12-02T10:00:00Z")
                                            (completedAt . "2026-12-02T10:01:05Z")))
                 "1m05s"))
  (let ((log (gandalf--format-check-log
              "2026-12-02T10:00:01.0000000Z a\r\n2026-12-02T10:00:02.1Z \e[32mok\e[0m\r\nmore\n")))
    ;; The text is just the log; the shortened time is display-only.
    (should (equal (substring-no-properties log) "a\nok\nmore\n"))
    (should (equal (get-text-property 0 'line-prefix log) "10:00:01 "))
    (should (equal (get-text-property 2 'line-prefix log) "10:00:02 "))
    (should (equal (get-text-property 5 'line-prefix log) "         "))))

(ert-deftest gandalf-test-checks-summary-link ()
  "RET on the checks summary in the header goes to the checks section."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            ;; Fold the section, so the jump has to unfold it.
            (push "checks" gandalf--folded)
            (gandalf--render)
            (goto-char (point-min))
            (re-search-forward "^Checks +\\(1 failed\\)")
            ;; The counts keep their colours.
            (should (eq (get-text-property (match-beginning 1) 'face) 'gandalf-bad))
            ;; RET works anywhere on the line: label, counts and line end.
            (dolist (pos (list (line-beginning-position) (match-beginning 1) (line-end-position)))
              (goto-char pos)
              (gandalf-visit)
              (should (looking-at-p "Checks (3)"))
              (should-not (member "checks" gandalf--folded)))
            (forward-line 1)
            (should-not (invisible-p (point))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-checks-section ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (should (re-search-forward "^Checks (3) 1 failed, 2 passed$" nil t))
            ;; A failure keeps the section open, failures listed first.
            (forward-line 1)
            (should-not (invisible-p (point)))
            (should (looking-at-p "  ✗ CI / test failure in 42s$"))
            (should (search-forward "ci/jenkins" nil t))
            (should (equal (gandalf--uri-at (point)) "https://jenkins.example.com/job/widgets/42/"))
            ;; RET on an Actions job opens its log.
            (goto-char (point-min))
            (search-forward "CI / test")
            (save-window-excursion
              (gandalf-visit)
              (let ((log (current-buffer)))
                (should (derived-mode-p 'gandalf-check-log-mode))
                (gandalf-test--wait (lambda () (with-current-buffer log
                                                 (string-match-p "exit code 1" (buffer-string)))))
                (with-current-buffer log
                  (should-not (string-match-p "2026-12-02T" (buffer-string)))
                  (should-not (string-match-p "\e" (buffer-string)))
                  ;; Point starts at the first error.
                  (should (looking-at-p "##\\[error\\]"))
                  (should (eq (key-binding "g") #'gandalf-check-log-refresh)))
                (kill-buffer log)))
            ;; A log that cannot be fetched says so.
            (goto-char (point-min))
            (search-forward "CI / build")
            (save-window-excursion
              (gandalf-visit)
              (let ((log (current-buffer)))
                (gandalf-test--wait (lambda () (with-current-buffer log
                                                 (string-match-p "logs expired" (buffer-string)))))
                (kill-buffer log))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-check-log-old-gh ()
  "A gh that does not know --allow-escape-sequences still shows the log."
  (gandalf-test--with-fake-gh
    (let ((process-environment (cons "FAKE_GH_OLD=1" process-environment))
          (buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "CI / test")
            (save-window-excursion
              (gandalf-visit)
              (let ((log (current-buffer)))
                (gandalf-test--wait (lambda () (with-current-buffer log
                                                 (string-match-p "exit code 1" (buffer-string)))))
                (kill-buffer log))))
        (kill-buffer buf)))))

;;;; Merging

(ert-deftest gandalf-test-merge-button-visibility ()
  "The [Merge PR] button is shown only when the PR is ready to be merged."
  (dolist (case '((("OPEN" nil "CLEAN") . t)
                  (("OPEN" nil "HAS_HOOKS") . t)
                  (("OPEN" t "CLEAN") . nil)
                  (("OPEN" nil "BLOCKED") . nil)
                  (("OPEN" nil "BEHIND") . nil)
                  (("OPEN" nil "DIRTY") . nil)
                  (("OPEN" nil "UNSTABLE") . nil)
                  (("OPEN" nil "UNKNOWN") . nil)
                  (("OPEN" nil nil) . nil)
                  (("MERGED" nil "CLEAN") . nil)
                  (("CLOSED" nil "CLEAN") . nil)))
    (pcase-let ((`((,state ,draft ,merge-state) . ,shown) case))
      (with-temp-buffer
        (setq gandalf--pr `((number . 1) (title . "t") (state . ,state)
                            (isDraft . ,draft) (mergeStateStatus . ,merge-state)))
        (gandalf--insert-header)
        (should (eq shown (and (string-match-p
                                "^\\[Review changes\\] \\[Add comment\\] \\[Merge PR\\]$"
                                (buffer-string))
                               t)))
        (should (string-match-p "^\\[Review changes\\] \\[Add comment\\]" (buffer-string)))))))

(ert-deftest gandalf-test-merge ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr))
          (gandalf-merge-method 'ask))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (should (search-forward "[Merge PR]" nil t))
            ;; Take the position now: rebinding primitives with
            ;; `cl-letf' may clobber the match data.
            (let ((button (match-beginning 0)))
              (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "squash"))
                        ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                (push-button button)))
            ;; Only the commit shown is merged.
            (gandalf-test--wait
             (lambda () (member "pr merge 42 --squash --match-head-commit abc123 <>"
                                (gandalf-test--calls))))
            ;; Declining the confirmation merges nothing.
            ;; Count only merges: the refresh after the merge above
            ;; may still be making calls of its own.
            (cl-flet ((merges () (seq-count (lambda (c) (string-prefix-p "pr merge" c))
                                            (gandalf-test--calls))))
              (let ((calls (merges)))
                (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
                  (gandalf-merge "merge"))
                (accept-process-output nil 0.2)
                (should (= calls (merges)))))
            ;; Refuses when the PR is not ready.
            (setf (alist-get 'mergeStateStatus gandalf--pr) "BLOCKED")
            (should-error (call-interactively #'gandalf-merge) :type 'user-error))
        (kill-buffer buf)))))

;;;; Commits

(ert-deftest gandalf-test-commits ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            ;; The commits come last.
            (goto-char (point-min))
            (should (re-search-forward "^Commits (2)\n" nil t))
            (should (looking-at-p "  1111111 Import fmt in a block carol [0-9]+[a-z]+ ago$"))
            (forward-line 1)
            (should (looking-at-p "  abc123f Print c Carol C "))
            (should (equal (gandalf--uri-at (point))
                           "https://github.com/acme/widgets/commit/abc123ffffffff"))
            (should (string-blank-p (buffer-substring (line-beginning-position 2) (point-max))))
            ;; RET shows the commit with its headers and diff.
            (let ((win (selected-window)))
              (save-window-excursion
                (gandalf-visit)
                (let ((commit (current-buffer)))
                  (should (derived-mode-p 'gandalf-commit-mode))
                  (should (derived-mode-p 'diff-mode))
                  (should buffer-read-only)
                  (gandalf-test--wait (lambda () (with-current-buffer commit
                                                   (string-match-p "^\\+\tfmt.Println(\"c\")"
                                                                   (buffer-string)))))
                  (should (string-match-p "^From: Carol C" (buffer-string)))
                  (should (string-match-p "^Subject: \\[PATCH\\] Print c" (buffer-string)))
                  ;; The keys of a read-only diff, as in `vc-diff', work.
                  (should (eq (key-binding "n") #'diff-hunk-next))
                  (should (eq (key-binding "p") #'diff-hunk-prev))
                  (should (eq (key-binding "N") #'diff-file-next))
                  (should (eq (key-binding (kbd "RET")) #'diff-goto-source))
                  ;; Whatever w does in a plain read-only diff, as newer Emacsen bind it.
                  (should (eq (key-binding "w")
                              (with-temp-buffer
                                (setq buffer-read-only t)
                                (diff-mode)
                                (key-binding "w"))))
                  (should (eq (key-binding "g") #'gandalf-commit-refresh))
                  (should (eq (key-binding (kbd "C-c C-c")) #'diff-goto-source))
                  (should (eq (key-binding (kbd "C-c C-o")) #'gandalf-commit-browse))
                  (goto-char (point-min))
                  (diff-hunk-next)
                  (should (looking-at-p "@@ -10,2 \\+11,2 @@"))
                  (should (eq (key-binding "q") #'gandalf-commit-quit))
                  ;; q closes it.
                  (gandalf-commit-quit)
                  (should-not (buffer-live-p commit))
                  (should (eq (selected-window) win))))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-commit-font-lock ()
  "The headers and message of a commit are highlighted as such, not as diff."
  (with-temp-buffer
    (gandalf-commit-mode)
    (let ((inhibit-read-only t))
      (insert "From abc123ffffffff Mon Sep 17 00:00:00 2001\n"
              "From: Carol C <carol@example.com>\n"
              "Date: Tue, 1 Dec 2026 10:00:00 +0000\n"
              "Subject: [PATCH] Print c\n\n"
              "- Drop b\n+ Add c\n\n"
              "---\n src/main.go | 2 +-\n\n"
              "diff --git a/src/main.go b/src/main.go\n"
              "--- a/src/main.go\n+++ b/src/main.go\n"
              "@@ -10,2 +11,2 @@ func main() {\n"
              " \tfmt.Println(\"a\")\n-\tfmt.Println(\"b\")\n+\tfmt.Println(\"c\")\n"))
    (setq gandalf--commit-preamble-end (gandalf--commit-find-preamble-end))
    (font-lock-ensure)
    (cl-flet ((face (s) (goto-char (point-min)) (search-forward s)
                (ensure-list (get-text-property (match-beginning 0) 'face))))
      (should (memq 'gandalf-commit-hash (face "abc123ffffffff")))
      (should (memq 'gandalf-commit-header-name (face "From:")))
      (should (memq 'gandalf-commit-author (face "Carol C")))
      (should (memq 'gandalf-commit-date (face "Tue, 1 Dec")))
      (should (memq 'gandalf-commit-subject (face "Print c")))
      (should-not (memq 'diff-removed (face "Drop b")))
      (should-not (memq 'diff-added (face "Add c")))
      ;; The diff itself is still a diff.
      (should (memq 'diff-removed (face "fmt.Println(\"b\")")))
      (should (memq 'diff-added (face "fmt.Println(\"c\")"))))))

(ert-deftest gandalf-test-checks-fold-when-green ()
  (let ((gandalf--folded nil) (gandalf--unfolded nil))
    (with-temp-buffer
      (gandalf--insert-checks '(((name . "build") (conclusion . "SUCCESS"))))
      (should (member "checks" gandalf--folded))
      (goto-char (point-min))
      (search-forward "build")
      (should (invisible-p (point))))))

(ert-deftest gandalf-test-url-path ()
  (should (equal (gandalf--url-path "dir/a file#1.txt") "dir/a%20file%231.txt")))

;;;; Async gh and rendering, against the fake gh

(defvar gandalf-test--log nil "File the fake gh logs its calls to.")

(defconst gandalf-test--url "https://github.example.com/acme/widgets/pull/42"
  "URL of the pull request the fake gh serves.")

(defmacro gandalf-test--with-fake-gh (&rest body)
  "Run BODY with `gandalf-gh-program' pointing at the fake gh."
  (declare (indent 0) (debug t))
  `(let* ((gandalf-test--log (make-temp-file "gandalf-log"))
          (gandalf-gh-program (expand-file-name "test/fake-gh" gandalf-test--dir))
          (process-environment
           (append (list (concat "FAKE_GH_LOG=" gandalf-test--log)
                         (concat "FAKE_GH_DATA=" (expand-file-name "test/data" gandalf-test--dir)))
                   process-environment)))
     (unwind-protect (progn ,@body)
       (delete-file gandalf-test--log))))

(defun gandalf-test--wait (pred &optional timeout)
  "Process events until PRED returns non-nil or TIMEOUT seconds pass."
  (let ((deadline (+ (float-time) (or timeout 10))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should (funcall pred))))

(defun gandalf-test--calls ()
  "Return the fake gh calls logged so far, one string per call."
  (with-temp-buffer
    (insert-file-contents gandalf-test--log)
    (split-string (buffer-string) "\n" t)))

(ert-deftest gandalf-test-gh-async ()
  "gandalf--gh returns at once and calls back later."
  (gandalf-test--with-fake-gh
    (let (result err)
      (let ((proc (gandalf--gh '("search" "prs" "--author=@me")
                               :json t
                               :callback (lambda (r) (setq result r)))))
        (should (processp proc))
        (should-not result))
      (gandalf-test--wait (lambda () result))
      (should (equal (alist-get 'number (car result)) 42))
      (gandalf--gh '("fail") :errback (lambda (m) (setq err m)))
      (gandalf-test--wait (lambda () err))
      (should (equal err "something went wrong")))))

(ert-deftest gandalf-test-gh-stdin-and-env ()
  (gandalf-test--with-fake-gh
    (let (out)
      (gandalf--gh '("echo-stdin") :input "hello\nworld"
                   :host "ghe.example.com" :repo "acme/widgets"
                   :callback (lambda (r) (setq out r)))
      (gandalf-test--wait (lambda () out))
      (should (equal out "host=ghe.example.com repo=ghe.example.com/acme/widgets\nhello\nworld")))))

(ert-deftest gandalf-test-api-paginate ()
  (gandalf-test--with-fake-gh
    (let (out)
      (gandalf--api "GET" "repos/acme/widgets/pulls/42/comments" :paginate t
                    :callback (lambda (r) (setq out r)))
      (gandalf-test--wait (lambda () out))
      (should (equal (mapcar (lambda (c) (alist-get 'id c)) out) '(100 101 102))))))

(defun gandalf-test--open-pr ()
  "Open PR 42 against the fake gh and wait until it is rendered."
  (let ((buf (save-window-excursion (gandalf-view-pr gandalf-test--url "/") (current-buffer))))
    (gandalf-test--wait (lambda () (buffer-local-value 'gandalf--pr buf)))
    buf))

(ert-deftest gandalf-test-view-pr-renders ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (let ((text (buffer-string)))
              (should (string-match-p "#42 Use fmt properly" text))
              (should (string-match-p "This PR fixes the imports" text))
              (should (string-match-p "Files changed (2)" text))
              (should (string-match-p "Reviews (1)" text))
              (should (string-match-p "Please use a constant" text))
              (should (string-match-p "Suggested change" text))
              (should (string-match-p "Outdated comments (1)" text))
              (should (string-match-p "Old remark" text))
              (should (string-match-p "1 failed, 2 passed" text)))
            ;; The thread is placed right after its diff line.
            (goto-char (point-min))
            (search-forward "+\tfmt.Println(\"c\")")
            (forward-line 1)
            (should (equal (alist-get 'id (get-text-property (point) 'gandalf-thread)) 100))
            (should (looking-at-p "alice"))
            ;; Reply is shown in the same thread.
            (should (search-forward "Agreed" nil t))
            (should (equal (alist-get 'id (get-text-property (point) 'gandalf-thread)) 100)))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-folding ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "src/main.go")
            (let ((line (save-excursion (forward-line 2) (point))))
              (should-not (invisible-p line))
              (gandalf-toggle-section)
              (should (invisible-p line))
              (should (member "file:src/main.go" gandalf--folded))
              ;; Fold state survives a re-render.
              (gandalf--render)
              (goto-char (point-min))
              (search-forward "src/main.go")
              (should (invisible-p (save-excursion (forward-line 2) (point))))
              (gandalf-toggle-section)
              (should-not (invisible-p (save-excursion (forward-line 2) (point))))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-next-section ()
  "n and p visit section headings, files and diff hunks, skipping folded ones."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (should (eq (key-binding "n") #'gandalf-next-section))
            (should (eq (key-binding "p") #'gandalf-previous-section))
            (cl-flet ((stops (move)
                        (let (seen)
                          (while (let ((before (point)))
                                   (funcall move)
                                   (/= before (point)))
                            (push (buffer-substring-no-properties
                                   (point) (line-end-position))
                                  seen))
                          (nreverse seen))))
              (goto-char (point-min))
              (let ((forward (stops #'gandalf-next-section)))
                (should (equal forward
                               '("Description" "Checks (3) 1 failed, 2 passed" "Reviews (1)"
                                 "Conversation (1)" "Files changed (2)"
                                 "modified  src/main.go +4 -2"
                                 "@@ -1,4 +1,5 @@" "@@ -10,2 +11,2 @@ func main() {"
                                 "added     README.md +1 -0" "@@ -0,0 +1 @@"
                                 "Outdated comments (1)" "Commits (2)")))
                ;; p retraces the same stops in reverse.
                (should (equal (stops #'gandalf-previous-section)
                               (cdr (reverse forward)))))
              ;; Hunks of a folded file are skipped.
              (goto-char (point-min))
              (search-forward "modified  src/main.go")
              (gandalf-toggle-section)
              (gandalf-next-section)
              (should (looking-at-p "added     README.md"))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-comment-target ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "+import (")
            (let ((t1 (gandalf--comment-target (point) (point))))
              (should (equal (plist-get t1 :path) "src/main.go"))
              (should (equal (plist-get t1 :line) 2))
              (should (equal (plist-get t1 :side) "RIGHT"))
              (should (null (plist-get t1 :start-line)))
              (should (equal (plist-get t1 :suggestion) "import (")))
            (let* ((beg (point))
                   (end (progn (forward-line 2) (point)))
                   (t2 (gandalf--comment-target beg end)))
              (should (equal (plist-get t2 :start-line) 2))
              (should (equal (plist-get t2 :line) 4))
              (should (equal (plist-get t2 :suggestion) "import (\n\t\"fmt\"\n)")))
            (goto-char (point-min))
            (search-forward "-import \"fmt\"")
            (let ((t3 (gandalf--comment-target (point) (point))))
              (should (equal (plist-get t3 :side) "LEFT"))
              (should (equal (plist-get t3 :line) 2))
              (should (null (plist-get t3 :suggestion))))
            (goto-char (point-min))
            (should-error (gandalf--comment-target (point) (point)) :type 'user-error))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-post-comment ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "+import (")
            (save-window-excursion
              (gandalf-comment (point) (point))
              (insert "Nice")
              (gandalf-compose-send))
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (string-match-p "POST repos/acme/widgets/pulls/42/comments" c))
                                 (gandalf-test--calls))))
            (let ((call (cl-find-if (lambda (c) (string-match-p "POST" c)) (gandalf-test--calls))))
              (should (string-match-p "\"body\":\"Nice\"" call))
              (should (string-match-p "\"line\":2" call))
              (should (string-match-p "\"side\":\"RIGHT\"" call))
              (should (string-match-p "\"commit_id\":\"abc123\"" call))
              (should-not (string-match-p "start_line" call))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-submit-review ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (save-window-excursion
              (gandalf-submit-review "request-changes")
              (insert "Needs work")
              (gandalf-compose-send))
            (gandalf-test--wait
             (lambda () (member "pr review 42 --request-changes --body-file - <Needs work>"
                                (gandalf-test--calls))))
            ;; An approval may be empty, and then sends no body.
            (save-window-excursion
              (gandalf-submit-review "approve")
              (gandalf-compose-send))
            (gandalf-test--wait
             (lambda () (member "pr review 42 --approve <>" (gandalf-test--calls)))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-request-review ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (gandalf-request-review '("@copilot" " bob " ""))
            (gandalf-test--wait
             (lambda () (member "pr edit 42 --add-reviewer @copilot,bob <>"
                                (gandalf-test--calls)))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-reviewer-candidates ()
  "Reviewers are completed from the repository's contributors."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (let (offered)
              (cl-letf (((symbol-function 'completing-read-multiple)
                         (lambda (_prompt table &rest _) (setq offered table) '("dave"))))
                (call-interactively #'gandalf-request-review))
              ;; Configured first, then past reviewers, then contributors;
              ;; no bots, and not the author, who cannot review their own PR.
              (should (equal offered '("@copilot" "alice" "dave" "bob"))))
            (gandalf-test--wait
             (lambda () (member "pr edit 42 --add-reviewer dave <>" (gandalf-test--calls))))
            ;; Fetched only once.
            (gandalf--reviewer-candidates)
            (should (= 1 (cl-count-if (lambda (c) (string-match-p "contributors" c))
                                      (gandalf-test--calls)))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-reviewer-candidates-without-contributors ()
  "Completion still works when the contributors can't be fetched."
  (gandalf-test--with-fake-gh
    (setenv "FAKE_GH_NO_CONTRIBUTORS" "1")
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (should (equal (gandalf--reviewer-candidates) '("@copilot" "alice"))))
        (setenv "FAKE_GH_NO_CONTRIBUTORS" nil)
        (kill-buffer buf)))))

(ert-deftest gandalf-test-author-link ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr))
          browsed)
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Author    ")
            (should (looking-at "carol$"))
            (should (equal (gandalf-copy-uri) "https://github.com/carol"))
            (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq browsed url))))
              (push-button (point)))
            (should (equal browsed "https://github.com/carol")))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-apply-suggestion-commit ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Please use a constant")
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (gandalf-apply-suggestion 'commit))
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (string-prefix-p "api -X PUT" c))
                                 (gandalf-test--calls))))
            (let* ((call (cl-find-if (lambda (c) (string-prefix-p "api -X PUT" c))
                                     (gandalf-test--calls)))
                   (json (json-parse-string (substring call (1+ (string-search "<" call)) -1)
                                            :object-type 'alist)))
              (should (string-match-p "repos/carol/fork/contents/src/main.go" call))
              (should (equal (alist-get 'branch json) "fix-imports"))
              (should (equal (alist-get 'sha json) "filesha"))
              (should (equal (decode-coding-string
                              (base64-decode-string (alist-get 'content json)) 'utf-8)
                             "package main\n\nimport (\n\t\"fmt\"\n)\n\nfunc main() {\n\tfmt.Println(\"a\")\n\tfmt.Println(msg)\n}\n"))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-apply-suggestion-local ()
  (gandalf-test--with-fake-gh
    (let* ((root (make-temp-file "gandalf-repo" t))
           (file (expand-file-name "src/main.go" root)))
      (let ((default-directory root))
        (call-process "git" nil nil nil "init" "-q")
        (call-process "git" nil nil nil "remote" "add" "origin"
                      "git@github.example.com:acme/widgets.git"))
      (make-directory (expand-file-name "src" root))
      (with-temp-file file
        (insert "package main\n\nfunc main() {\n\tfmt.Println(\"a\")\n\tfmt.Println(\"c\")\n}\n"))
      (let ((buf (save-window-excursion (gandalf-view-pr gandalf-test--url root) (current-buffer))))
        (gandalf-test--wait (lambda () (buffer-local-value 'gandalf--pr buf)))
        (unwind-protect
            (with-current-buffer buf
              (goto-char (point-min))
              (search-forward "Please use a constant")
              (save-window-excursion (gandalf-apply-suggestion 'local))
              (with-current-buffer (get-file-buffer file)
                (should (equal (buffer-string)
                               "package main\n\nfunc main() {\n\tfmt.Println(\"a\")\n\tfmt.Println(msg)\n}\n"))
                (set-buffer-modified-p nil)
                (kill-buffer)))
          (kill-buffer buf)
          (delete-directory root t))))))

(ert-deftest gandalf-test-agent-review ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (save-window-excursion
              (gandalf-agent-review "printf 'LGTM: '; grep -c 'diff --git'"))
            (let ((agent (get-buffer "*gandalf-agent: acme/widgets#42*")))
              (should agent)
              (with-current-buffer agent
                (gandalf-test--wait (lambda () gandalf--agent-output-end))
                (should (equal (buffer-substring-no-properties gandalf--agent-output-start
                                                               gandalf--agent-output-end)
                               "LGTM: 2\n"))
                (save-window-excursion
                  (gandalf-agent-post)
                  (with-current-buffer (window-buffer)
                    (should (equal (buffer-string) "LGTM: 2"))
                    (gandalf-compose-send))))
              (gandalf-test--wait
               (lambda () (member "pr comment 42 --body-file - <LGTM: 2>" (gandalf-test--calls))))
              (kill-buffer agent)))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-list-prs ()
  "Lists authored and assigned PRs from anywhere, merging duplicates."
  (gandalf-test--with-fake-gh
    (let ((default-directory temporary-file-directory)
          (gandalf-default-search "org:acme"))
      (let ((buf (save-window-excursion (gandalf-list-prs) (current-buffer))))
        (unwind-protect
            (with-current-buffer buf
              (gandalf-test--wait (lambda () tabulated-list-entries))
              (should (equal (sort (mapcar #'car tabulated-list-entries) #'string<)
                             '("https://github.example.com/acme/widgets/pull/42"
                               "https://github.example.com/acme/widgets/pull/7"
                               "https://github.example.com/other/thing/pull/3")))
              (let ((e (assoc gandalf-test--url tabulated-list-entries)))
                (should (equal (aref (cadr e) 0) "acme/widgets"))
                (should (equal (aref (cadr e) 4) "created, assigned")))
              (should (string-match-p "\\[draft\\] WIP" (buffer-string)))
              (should (cl-some (lambda (c) (string-match-p "search prs --author=@me .*--state=open org:acme" c))
                               (gandalf-test--calls)))
              (dolist (flag '("--assignee=@me" "--review-requested=@me" "--reviewed-by=@me"))
                (should (cl-some (lambda (c) (string-match-p (concat "search prs " flag) c))
                                 (gandalf-test--calls))))
              ;; RET opens the PR from its URL.
              (goto-char (point-min))
              (while (not (equal (tabulated-list-get-id) gandalf-test--url))
                (forward-line 1))
              (let ((pr (save-window-excursion (gandalf-list-view-pr) (current-buffer))))
                (gandalf-test--wait (lambda () (buffer-local-value 'gandalf--pr pr)))
                (should (equal (buffer-name pr) "*gandalf: acme/widgets#42*"))
                (kill-buffer pr)))
          (kill-buffer buf))))))

(ert-deftest gandalf-test-list-toggle-long ()
  "l toggles between open pull requests and all of them."
  (gandalf-test--with-fake-gh
    (let ((buf (save-window-excursion (gandalf-list-prs) (current-buffer))))
      (unwind-protect
          (with-current-buffer buf
            (gandalf-test--wait (lambda () tabulated-list-entries))
            (should (eq (key-binding "l") #'gandalf-list-toggle-long))
            (let ((n (length (gandalf-test--calls))))
              (gandalf-list-toggle-long)
              (should (equal gandalf--state "all"))
              (gandalf-test--wait (lambda () (>= (length (gandalf-test--calls))
                                                 (+ n (length gandalf-list-queries)))))
              (should (cl-every (lambda (c) (not (string-match-p "--state\\|--merged" c)))
                                (nthcdr n (gandalf-test--calls)))))
            (gandalf-list-toggle-long)
            (should (equal gandalf--state "open"))
            ;; Let the searches finish so they don't log into later tests.
            (gandalf-test--wait (lambda () (equal mode-line-process " [open]"))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-list-closed-entry ()
  (let ((title (aref (cadr (gandalf--list-entry
                            '((number . 1) (title . "Old") (state . "merged")
                              (updatedAt . "2026-12-01T10:00:00Z"))
                            nil))
                     2)))
    (should (equal title "[merged] Old"))
    (should (eq (get-text-property 0 'face title) 'gandalf-hint))))

(ert-deftest gandalf-test-list-state-args ()
  (with-temp-buffer
    (setq gandalf--state "merged")
    (should (equal (gandalf--list-state-args) '("--merged")))
    (setq gandalf--state "closed")
    (should (equal (gandalf--list-state-args) '("--state=closed" "--merged=false")))
    (setq gandalf--state "all")
    (should (null (gandalf--list-state-args)))))

(ert-deftest gandalf-test-parse-pr-url ()
  (should (equal (gandalf--parse-pr-url "https://github.com/acme/widgets/pull/42")
                 '("github.com" "acme/widgets" 42)))
  (should (equal (gandalf--parse-pr-url " https://ghe.example.com/a/b/pull/7/files#diff-1 ")
                 '("ghe.example.com" "a/b" 7)))
  (should (equal (gandalf--parse-pr-url "https://github.com/a/b/pulls/9") '("github.com" "a/b" 9)))
  (should (equal (gandalf--parse-pr-url "acme/widgets#42") '(nil "acme/widgets" 42)))
  (should (null (gandalf--parse-pr-url "https://github.com/acme/widgets/issues/42")))
  (should (null (gandalf--parse-pr-url "42")))
  (should (null (gandalf--parse-pr-url nil))))

(ert-deftest gandalf-test-view-pr-targets-repo ()
  "Every gh call for a PR names its host and repository explicitly."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (progn
            (should (equal (buffer-local-value 'gandalf--host buf) "github.example.com"))
            (should (equal (buffer-local-value 'gandalf--repo buf) "acme/widgets"))
            (should (cl-some (lambda (c) (string-match-p "pulls/42/comments.*--hostname github.example.com" c))
                             (gandalf-test--calls))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-log-buffer ()
  "gh commands, their stderr and messages are written to *gandalf*."
  (gandalf-test--with-fake-gh
    (when (get-buffer gandalf-log-buffer) (kill-buffer gandalf-log-buffer))
    (let ((gandalf-debug t) err)
      (gandalf--gh '("fail") :errback (lambda (m) (setq err m)))
      (gandalf-test--wait (lambda () err))
      (gandalf--message "hello %s" "log")
      (with-current-buffer gandalf-log-buffer
        (should (derived-mode-p 'gandalf-log-mode))
        (goto-char (point-min))
        (should (re-search-forward "^.*fake-gh fail$" nil t))
        ;; The time and "$ " are display-only, so the line can be copied
        ;; and run as is.
        (should (equal (thing-at-point 'line t)
                       (concat (gandalf--shell-quote gandalf-gh-program) " fail\n")))
        (should (string-match-p "\\$ " (get-text-property (line-beginning-position)
                                                          'line-prefix)))
        ;; The completion entry is the same command, with the status
        ;; in the display-only prefix, followed by stderr.
        (forward-line 1)
        (should (equal (thing-at-point 'line t)
                       (concat (gandalf--shell-quote gandalf-gh-program) " fail\n")))
        (should (string-match-p "\\`[0-9:]+ exit 1 ([0-9.]+s) \\$ \\'"
                                (get-text-property (point) 'line-prefix)))
        (forward-line 1)
        (should (looking-at-p "something went wrong$"))
        (should (string-match-p "hello log" (buffer-string)))))))

(ert-deftest gandalf-test-log-only-finished ()
  "Without `gandalf-debug', only finished commands are logged."
  (gandalf-test--with-fake-gh
    (when (get-buffer gandalf-log-buffer) (kill-buffer gandalf-log-buffer))
    (let ((gandalf-debug nil) done)
      (gandalf--gh '("pr" "view" "1") :repo "acme/widgets"
                   :callback (lambda (_) (setq done t)))
      (with-current-buffer (get-buffer-create gandalf-log-buffer)
        (should (string-empty-p (buffer-string))))
      (gandalf-test--wait (lambda () done))
      (with-current-buffer gandalf-log-buffer
        (should (equal (buffer-string)
                       (concat "GH_REPO=acme/widgets "
                               (gandalf--shell-quote gandalf-gh-program) " pr view 1\n")))
        (should (string-match-p " ok (" (get-text-property (point-min) 'line-prefix)))))))

(ert-deftest gandalf-test-shell-quote ()
  (should (equal (gandalf--shell-quote "--author=@me") "--author=@me"))
  (should (equal (gandalf--shell-quote "repos/a/b/pulls/1/comments") "repos/a/b/pulls/1/comments"))
  (should (equal (gandalf--shell-quote "GH_HOST=x") "GH_HOST=x"))
  ;; ? globs in zsh, failing with "no matches found".
  (should (equal (gandalf--shell-quote "repos/a/b/pulls/1/comments?per_page=100")
                 "'repos/a/b/pulls/1/comments?per_page=100'"))
  (should (equal (gandalf--shell-quote "a b") "'a b'"))
  (should (equal (gandalf--shell-quote "it's") "'it'\\''s'"))
  (should (equal (gandalf--shell-quote "") "''"))
  ;; Characters zsh would expand or glob are quoted.
  (dolist (arg '("q={x}" "a?b" "*" "~x" "=ls" "$X" "a!b" "x#y"))
    (should (string-prefix-p "'" (gandalf--shell-quote arg)))))

(ert-deftest gandalf-test-command-line-runs ()
  "Logged command lines give the same arguments, env and stdin when run."
  (let* ((args '("api" "graphql" "-f" "query=query { a(b: \"c\") }" "it's" "" "a b" "*"))
         (input "line 1\nit's $HOME `x` \\n %s\n")
         (line (gandalf--command-line
                (cons "sh" (cons "-c" (cons "printf \"%s|\" \"$GH_REPO\" \"$@\"; printf '<'; cat; printf '>'"
                                            (cons "sh" args))))
                '("GH_REPO=acme/wid gets") input)))
    (dolist (shell (seq-filter #'executable-find '("sh" "zsh" "bash")))
      (should (equal (with-output-to-string
                       (call-process shell nil standard-output nil "-c" line))
                     (concat "acme/wid gets|" (mapconcat (lambda (a) (concat a "|")) args "")
                             "<" input ">"))))))

(ert-deftest gandalf-test-repo-root-needs-matching-checkout ()
  (with-temp-buffer
    (setq gandalf--dir temporary-file-directory
          gandalf--repo "acme/widgets")
    (should-error (gandalf--repo-root) :type 'user-error)))

(ert-deftest gandalf-test-src-dir ()
  (with-temp-buffer
    (setq gandalf--repo "Rivendell/ifga-api"
          gandalf--pr '((url . "https://skybert.ghe.com/Rivendell/ifga-api/pull/1")))
    (let ((gandalf-src-base-dir nil))
      (should (equal (gandalf--src-dir) (expand-file-name "~/src/skybert/rivendell/ifga-api/"))))
    (let ((gandalf-src-base-dir "~/src"))
      (should (equal (gandalf--src-dir) (expand-file-name "~/src/ifga-api/"))))
    (setq gandalf--pr '((url . "https://github.com/acme/widgets/pull/1"))
          gandalf--repo "acme/widgets")
    (let ((gandalf-src-base-dir nil))
      (should (equal (gandalf--src-dir) (expand-file-name "~/src/github/acme/widgets/"))))))

(ert-deftest gandalf-test-repo-root-from-src-dir ()
  "Files are found in the conventional checkout when not opened from one."
  (let* ((base (make-temp-file "gandalf-src" t))
         (repo (expand-file-name "ifga-api" base)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "src" repo) t)
          (let ((default-directory repo))
            (call-process "git" nil nil nil "init" "-q")
            (call-process "git" nil nil nil "remote" "add" "origin"
                          "skybert@skybert.ghe.com:Rivendell/ifga-api.git"))
          (with-temp-file (expand-file-name "src/main.go" repo)
            (insert "package main\n\nfunc main() {}\n"))
          (with-temp-buffer
            (setq gandalf--dir temporary-file-directory
                  gandalf--repo "Rivendell/ifga-api"
                  gandalf--pr '((url . "https://skybert.ghe.com/Rivendell/ifga-api/pull/1")))
            (let ((gandalf-src-base-dir base))
              (should (equal (gandalf--repo-root) (file-name-as-directory repo)))
              ;; RET on a diff line visits that line of the local file.
              (insert (propertize "+func main() {}\n" 'gandalf-path "src/main.go" 'gandalf-new 3))
              (goto-char (point-min))
              (save-window-excursion
                (gandalf-visit-file)
                (should (equal buffer-file-name (expand-file-name "src/main.go" repo)))
                (should (= (line-number-at-pos) 3))
                (kill-buffer)))
            (let ((gandalf-src-base-dir (expand-file-name "elsewhere" base)))
              (should-error (gandalf--repo-root) :type 'user-error))))
      (delete-directory base t))))

(ert-deftest gandalf-test-fold-blocks ()
  "Threads, reviews and comments fold individually with TAB."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (dolist (case '(("alice [0-9]+[a-z]+ ago" "Please use a constant" "thread:100")
                            ("alice commented" "A few remarks." "review:")
                            ("bob [0-9]+[a-z]+ ago" "Thanks!" "comment:bob:")))
              (pcase-let ((`(,heading ,body ,key) case))
                (goto-char (point-min))
                (re-search-forward heading)
                (let ((pos (save-excursion (search-forward body) (point))))
                  (should-not (invisible-p pos))
                  (gandalf-toggle-section)
                  (should (invisible-p pos))
                  (should (cl-some (lambda (k) (string-prefix-p key k)) gandalf--folded))
                  ;; The heading stays visible.
                  (should-not (invisible-p (point)))
                  (gandalf--render)
                  (should (invisible-p (save-excursion (goto-char (point-min))
                                                       (search-forward body) (point))))
                  (goto-char (point-min))
                  (re-search-forward heading)
                  (gandalf-toggle-section)
                  (should-not (invisible-p (save-excursion (search-forward body) (point))))))))
        (kill-buffer buf)))))

;;;; Markdown

(ert-deftest gandalf-test-render-html ()
  (let ((out (gandalf--render-html
              (concat "<p>Hi <strong>bold</strong> <code>x</code></p>"
                      "<p><a href=\"https://example.com\">link</a></p>"
                      "<table><tr><th>a</th><th>b</th></tr><tr><td>1</td><td>2</td></tr></table>"))))
    (should-not (string-match-p "<\\|\\*\\*" out))
    (should (string-match-p "Hi bold x" out))
    (let ((pos (string-search "link" out)))
      (should (equal (get-text-property pos 'shr-url out) "https://example.com"))
      (should (eq (get-text-property pos 'keymap out) gandalf-link-map)))
    (should (string-match-p "a.*b" out))
    (should (string-match-p "1.*2" out))))

(ert-deftest gandalf-test-render-html-code ()
  (let ((out (gandalf--render-html
              (concat "<div class=\"highlight highlight-source-emacs-lisp\">"
                      "<pre class=\"notranslate\">(defun foo () \"doc\")</pre></div>"
                      "<pre lang=\"suggestion\"><code>x := 1\n</code></pre>"
                      "<ul><li><input type=\"checkbox\" checked> done</li>"
                      "<li><input type=\"checkbox\"> todo</li></ul>"))))
    (should (memq 'font-lock-keyword-face (ensure-list (get-text-property 1 'face out))))
    (should (string-match-p "Suggested change:\nx := 1" out))
    (should (memq 'gandalf-suggestion
                  (ensure-list (get-text-property (string-search "x := 1" out) 'face out))))
    (should (string-match-p "☑ done" out))
    (should (string-match-p "☐ todo" out))))

(ert-deftest gandalf-test-render-html-suggested-changes ()
  ;; The shape GitHub uses in `body_html' of review comments.
  (let ((out (gandalf--render-html
              (concat "<p>Why not this?</p>"
                      "<div class=\"my-2 border js-suggested-changes-blob diff-view\">"
                      "<div class=\"f6 p-2\"><div class=\"flex-auto\">Suggested change</div></div>"
                      "<div class=\"blob-wrapper\"><table><tbody>"
                      "<tr><td class=\"blob-num blob-num-deletion\" data-line-number=\"42\"></td>"
                      "<td class=\"blob-code-inner blob-code-deletion\"><span class=\"x\">old </span>line</td></tr>"
                      "<tr><td class=\"blob-num blob-num-addition\" data-line-number=\"42\"></td>"
                      "<td class=\"blob-code-inner blob-code-addition\"><span class=\"x\">new </span>line</td></tr>"
                      "</tbody></table></div><div class=\"js-apply-changes\"></div></div>"))))
    (should (string-match-p "Why not this\\?\n+Suggested change:\n-old line\n\\+new line" out))
    (should (memq 'gandalf-diff-removed
                  (ensure-list (get-text-property (string-search "-old" out) 'face out))))
    (should (memq 'gandalf-suggestion
                  (ensure-list (get-text-property (string-search "+new" out) 'face out))))))

(ert-deftest gandalf-test-details-fold ()
  "Closed details start folded, like in a browser; open ones do not."
  (with-temp-buffer
    (let ((gandalf--folded nil) (gandalf--unfolded nil) (gandalf--auto-folded nil)
          (html (concat "<p>No open issues 🎉</p>"
                        "<details><summary>3 resolved since last review</summary>"
                        "<ul><li>Reject missing tokens</li><li>Reject non-strings</li></ul></details>"
                        "<details open=\"\"><summary>1 open finding</summary>"
                        "<ul><li>Keep auth_time</li></ul></details>"
                        "<p>Review effort: Balanced</p>")))
      (gandalf--insert-indented (gandalf--render-html html) "  ")
      (add-to-invisibility-spec '(gandalf-fold . t))
      (cl-flet ((hidden (s) (goto-char (point-min)) (search-forward s)
                  (invisible-p (match-beginning 0))))
        (should-not (hidden "No open issues"))
        (should-not (hidden "3 resolved since last review"))
        (should (hidden "Reject missing tokens"))
        (should (hidden "Reject non-strings"))
        (should-not (hidden "1 open finding"))
        (should-not (hidden "Keep auth_time"))
        (should-not (hidden "Review effort"))
        ;; TAB on the summary unfolds it, and that survives a re-render.
        (goto-char (point-min))
        (search-forward "3 resolved")
        (gandalf-toggle-section)
        (should-not (hidden "Reject missing tokens"))
        (erase-buffer)
        (gandalf--insert-indented (gandalf--render-html html) "  ")
        (should-not (hidden "Reject missing tokens"))))))

(ert-deftest gandalf-test-markdown-fallback ()
  (let ((gandalf--html nil))
    (should (equal (gandalf--markdown "plain **text**\r\n") "plain **text**")))
  (let ((gandalf--html (gandalf--html-table '(((body . "a *b*") (body_html . "<p>a <em>b</em></p>"))))))
    (should (equal (substring-no-properties (gandalf--markdown "a *b*\n")) "a b"))
    (let ((gandalf-render-markdown nil))
      (should (equal (gandalf--markdown "a *b*") "a *b*")))))

(ert-deftest gandalf-test-view-pr-renders-markdown ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "This PR fixes the imports\\." text))
              (should (string-match-p "See the docs\\." text))
              (should (string-match-p "☑ done" text))
              (should (string-match-p "▸ Details" text))
              (should (string-match-p "Thanks!" text))
              (should (string-match-p "Suggested change:\n\tfmt.Println(msg)" text))
              (should-not (string-match-p "<p>\\|<strong>\\|```" text)))
            (goto-char (point-min))
            (search-forward "the docs")
            (should (equal (get-text-property (1- (point)) 'shr-url) "https://example.com/doc"))
            (should (cl-some (lambda (c) (string-match-p "pulls/42/comments.*full\\+json" c))
                             (gandalf-test--calls))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-markdown-optional ()
  "The PR still renders, from raw markdown, if the HTML cannot be fetched."
  (gandalf-test--with-fake-gh
    (let ((process-environment (cons "FAKE_GH_NO_HTML=1" process-environment)))
      (let ((buf (gandalf-test--open-pr)))
        (unwind-protect
            (with-current-buffer buf
              (should (string-match-p "This PR fixes the imports\\.\n" (buffer-string)))
              (should (string-match-p "Thanks!" (buffer-string))))
          (kill-buffer buf))))))

;;;; Copying URIs

(ert-deftest gandalf-test-copy-uri ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr))
          (kill-ring nil))
      (unwind-protect
          (with-current-buffer buf
            (cl-flet ((uri-at (text)
                        (goto-char (point-min))
                        (search-forward text)
                        (gandalf-copy-uri)
                        (current-kill 0)))
              ;; Review comment.
              (should (equal (uri-at "Please use a constant")
                             "https://github.com/acme/widgets/pull/42#discussion_r100"))
              ;; Conversation comment.
              (should (equal (uri-at "Thanks!")
                             "https://github.com/acme/widgets/pull/42#issuecomment-1"))
              ;; Added line: the head branch, in the fork it comes from.
              (should (equal (uri-at "+import (")
                             "https://github.com/carol/fork/blob/fix-imports/src/main.go#L2"))
              ;; Removed line: the base branch.
              (should (equal (uri-at "-import \"fmt\"")
                             "https://github.com/acme/widgets/blob/main/src/main.go#L2"))
              ;; File heading.
              (goto-char (point-min))
              (search-forward "src/main.go")
              (should (equal (gandalf-copy-uri)
                             "https://github.com/carol/fork/blob/fix-imports/src/main.go"))
              ;; Anywhere else: the pull request.
              (goto-char (point-min))
              (should (equal (gandalf-copy-uri) "https://github.com/acme/widgets/pull/42"))))
        (kill-buffer buf)))))

;;;; Resolving threads

(ert-deftest gandalf-test-thread-table ()
  (let ((table (gandalf--thread-table
                (list (gandalf--parse-json
                       "{\"data\":{\"repository\":{\"pullRequest\":{\"reviewThreads\":{\"nodes\":[{\"id\":\"T1\",\"isResolved\":true,\"comments\":{\"nodes\":[{\"databaseId\":5}]}}]}}}}}")
                      (gandalf--parse-json
                       "{\"data\":{\"repository\":{\"pullRequest\":{\"reviewThreads\":{\"nodes\":[{\"id\":\"T2\",\"comments\":{\"nodes\":[{\"databaseId\":6}]}}]}}}}}")))))
    (should (equal (alist-get 'id (gethash 5 table)) "T1"))
    (should (equal (alist-get 'id (gethash 6 table)) "T2")))
  (should-error (gandalf--thread-table '(((errors ((message . "bad")))))) :type 'error))

(ert-deftest gandalf-test-resolve-links ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            ;; The open thread has [Resolve] after [Reply].
            (goto-char (point-min))
            (search-forward "Please use a constant")
            (should (search-forward "[Reply] [Resolve]" nil t))
            ;; The resolved thread is marked, folded and offers [Unresolve].
            (goto-char (point-min))
            (search-forward "Outdated comments")
            (search-forward "bob")
            (should (looking-at-p ".*✓ resolved by carol"))
            (should (invisible-p (save-excursion (search-forward "Old remark") (point))))
            (should (member "thread:102" gandalf--folded))
            (gandalf-toggle-section)
            (should-not (invisible-p (save-excursion (search-forward "Old remark") (point))))
            (should (search-forward "[Unresolve]" nil t))
            ;; An unfolded resolved thread stays open after a refresh.
            (gandalf--render)
            (should-not (invisible-p (save-excursion (goto-char (point-min))
                                                     (search-forward "Old remark") (point)))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-next-unresolved ()
  "N and P skip resolved threads."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (should (eq (keymap-lookup gandalf-pr-mode-map "N") #'gandalf-next-unresolved))
            (should (eq (keymap-lookup gandalf-pr-mode-map "P") #'gandalf-previous-unresolved))
            (cl-flet ((thread-id () (alist-get 'id (get-text-property (point) 'gandalf-thread))))
              (goto-char (point-min))
              (gandalf-next-unresolved)
              (should (equal (thread-id) 100))
              ;; The resolved thread 102 is skipped.
              (let ((pos (point)))
                (gandalf-next-unresolved)
                (should-not (equal (thread-id) 102))
                (goto-char (point-max))
                (gandalf-previous-unresolved)
                (should-not (equal (thread-id) 102))
                (should (>= (point) pos)))))
        (kill-buffer buf)))))

;; Resolution state can change elsewhere between refreshes.
(ert-deftest gandalf-test-resolved-folding-follows-state ()
  "Resolved threads start folded, unresolved ones expanded."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (cl-flet ((hidden-p (text) (invisible-p (save-excursion
                                                      (goto-char (point-min))
                                                      (search-forward text) (point))))
                      (set-resolved (id resolved)
                        (setf (alist-get 'isResolved (gethash id gandalf--thread-info))
                              resolved)))
              (should (hidden-p "Old remark"))
              (should-not (hidden-p "Please use a constant"))
              ;; Someone unresolves the folded thread and resolves the open one.
              (set-resolved 102 nil)
              (set-resolved 100 t)
              (gandalf--render)
              (should-not (hidden-p "Old remark"))
              (should (hidden-p "Please use a constant"))
              ;; A thread the user folded stays folded when unresolved.
              (set-resolved 100 nil)
              (goto-char (point-min))
              (search-forward "Old remark")
              (gandalf-toggle-section)
              (set-resolved 102 nil)
              (gandalf--render)
              (should (hidden-p "Old remark"))
              (should-not (hidden-p "Please use a constant"))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-resolve-thread ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Please use a constant")
            (search-forward "[Resolve]")
            (push-button (match-beginning 0))
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (and (string-match-p "graphql" c)
                                                  (string-match-p "resolveReviewThread" c)
                                                  (string-match-p "id=PRRT_open" c)
                                                  (not (string-match-p "unresolve" c))))
                                 (gandalf-test--calls))))
            (goto-char (point-min))
            (search-forward "Old remark")
            (gandalf-toggle-resolved)
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (and (string-match-p "unresolveReviewThread" c)
                                                  (string-match-p "id=PRRT_done" c)))
                                 (gandalf-test--calls)))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-resolve-optional ()
  "The PR renders without resolve links if thread data cannot be fetched."
  (gandalf-test--with-fake-gh
    (let ((process-environment (cons "FAKE_GH_NO_GRAPHQL=1" process-environment)))
      (let ((buf (gandalf-test--open-pr)))
        (unwind-protect
            (with-current-buffer buf
              (should (string-match-p "Please use a constant" (buffer-string)))
              (should-not (string-match-p "\\[Resolve\\]\\|\\[Unresolve\\]" (buffer-string)))
              (goto-char (point-min))
              (search-forward "Please use a constant")
              (should-error (gandalf-toggle-resolved) :type 'user-error))
          (kill-buffer buf))))))

;;;; Editing comments

(ert-deftest gandalf-test-edit-own-comment ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (gandalf-test--wait (lambda () (gandalf--viewer)))
            (should (equal (gandalf--viewer) "carol"))
            ;; Only carol's own comment gets an Edit link.
            (goto-char (point-min))
            (search-forward "Please use a constant")
            (should-not (search-forward "[Edit]" (save-excursion (search-forward "Agreed")) t))
            (should-error (gandalf-edit-comment) :type 'user-error)
            (goto-char (point-min))
            (search-forward "Thanks!")
            (should-error (gandalf-edit-comment) :type 'user-error)
            (goto-char (point-min))
            (search-forward "Agreed")
            (should (search-forward "[Edit]" (line-end-position 2) t))
            ;; The link opens the comment for editing and saves it.
            (push-button (match-beginning 0))
            (let ((compose (window-buffer (selected-window))))
              (should (string-match-p "gandalf-compose" (buffer-name compose)))
              (with-current-buffer compose
                (should (equal (buffer-string) "Agreed"))
                (erase-buffer)
                (insert "Agreed, thanks")
                (gandalf-compose-send)))
            ;; The thread's buttons share a line with the last comment's.
            (with-current-buffer buf
              (goto-char (point-min))
              (search-forward "Agreed")
              (forward-line 1)
              (should (string-match-p "\\`\\[Reply\\] \\[Resolve\\] \\[React\\] \\[Edit\\]\\'"
                                      (buffer-substring-no-properties
                                       (point) (line-end-position)))))
            (gandalf-test--wait
             (lambda () (gandalf-test--logged-p "updatePullRequestReviewComment"
                                                "-f id=PRRC_101" "-f body=Agreed, thanks"))))
        (kill-buffer buf)))))

;;;; Reactions

(defun gandalf-test--logged-p (&rest strings)
  "Return non-nil if the fake gh log contains all of STRINGS.
Calls with multi-line arguments span several lines of the log."
  (let ((log (string-join (gandalf-test--calls) "\n")))
    (cl-every (lambda (s) (string-search s log)) strings)))

(ert-deftest gandalf-test-react-completion ()
  "The emoji is chosen by its name, shown with the emoji in front."
  (let ((gandalf--pr '((id . "PR_1")))
        (gandalf--reactions nil)
        table chosen)
    (cl-letf (((symbol-function 'gandalf--ensure-loaded) #'ignore)
              ((symbol-function 'gandalf--toggle-reaction)
               (lambda (id content) (setq chosen (list id content))))
              ((symbol-function 'completing-read)
               (lambda (_prompt coll &rest _) (setq table coll) "rocket")))
      (call-interactively #'gandalf-react))
    (should (equal chosen '("PR_1" "ROCKET")))
    (let ((md (cdr (funcall table "" nil 'metadata))))
      (should (eq (alist-get 'category md) 'gandalf-reaction))
      (should (equal (funcall (alist-get 'affixation-function md) '("rocket"))
                     '(("rocket" "🚀 " "")))))
    ;; Typing part of the name completes to it.
    (let ((completion-styles '(basic substring flex)))
      (should (equal (completion-all-completions "rock" table nil 4) '("rocket" . 0)))
      (should (member "thumbs up +1" (completion-all-completions "thup" table nil 4)))
      (should (member "heart" (completion-all-completions "hrt" table nil 3))))))

(ert-deftest gandalf-test-reactions ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (let ((text (buffer-string)))
              ;; Only reactions someone made are shown.
              (should (string-match-p "This PR fixes the imports[^🚀]*🚀 2" text))
              (should (string-match-p "Thanks![^❤]*❤️ 1" text))
              (should (string-match-p "Please use a constant[^👍]*👍 3" text))
              (should-not (string-match-p "👀" text)))
            (goto-char (point-min))
            (search-forward "🚀 2")
            (let ((pos (match-beginning 0)))
              (should (eq (get-text-property pos 'face) 'gandalf-reaction-mine))
              ;; Hovering with the mouse shows them in the echo area too.
              (let (shown)
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args) (setq shown (apply #'format fmt args)))))
                  (should-not (funcall (get-text-property pos 'help-echo) nil buf pos))
                  (gandalf-test--wait (lambda () shown) 2)
                  (should (equal shown "🚀 me, bob"))))
              ;; Moving onto a reaction says who made it.
              (should (memq #'gandalf--show-reactors post-command-hook))
              (let (shown echo)
                (cl-letf (((symbol-function 'message)
                           (lambda (fmt &rest args) (setq shown (apply #'format fmt args))))
                          ((symbol-function 'current-message) (lambda () echo)))
                  ;; On the emoji, the count and between them.
                  (dolist (p (list pos (1+ pos) (+ pos 2)))
                    (goto-char p)
                    (setq shown nil)
                    (gandalf--show-reactors)
                    (should (equal shown "🚀 me, bob")))
                  ;; Not shown again while still showing.
                  (setq shown nil echo "🚀 me, bob")
                  (gandalf--show-reactors)
                  (should-not shown)
                  ;; Nothing off a reaction.
                  (goto-char (point-min))
                  (setq echo nil)
                  (gandalf--show-reactors)
                  (should-not shown)))
              ;; Clicking a reaction you made removes it.
              (push-button pos))
            (gandalf-test--wait
             (lambda () (gandalf-test--logged-p "-f id=PR_42 -f content=ROCKET" "removeReaction")))
            ;; + reacts to the comment at point.
            (goto-char (point-min))
            (search-forward "Please use a constant")
            (should (equal (car (gandalf--reaction-subject)) "PRRC_100"))
            ;; Each review comment has its own React link, after its reactions.
            (should (search-forward "👍 3 [React]" nil t))
            (should (search-forward "Agreed" nil t))
            (should (search-forward "[React]" (line-end-position 2) t))
            (should (eq (key-binding "+") #'gandalf-react))
            ;; The [React] button asks for the emoji and reacts to its comment.
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (prompt &rest _)
                         (should (string-match-p "carol's comment" prompt))
                         "hooray")))
              (push-button (match-beginning 0)))
            (gandalf-test--wait
             (lambda () (gandalf-test--logged-p "-f id=PRRC_101 -f content=HOORAY" "addReaction")))
            (gandalf-react "PRRC_100" "HEART")
            (gandalf-test--wait
             (lambda () (gandalf-test--logged-p "-f id=PRRC_100 -f content=HEART" "addReaction")))
            ;; Conversation comments, and the PR elsewhere.
            (goto-char (point-min))
            (search-forward "Thanks!")
            (should (equal (car (gandalf--reaction-subject)) "IC_1"))
            (goto-char (point-min))
            (should (equal (gandalf--reaction-subject) '("PR_42" . "the pull request"))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-reactions-optional ()
  "The PR renders without reactions if they cannot be fetched."
  (gandalf-test--with-fake-gh
    (let ((process-environment (cons "FAKE_GH_NO_GRAPHQL=1" process-environment)))
      (let ((buf (gandalf-test--open-pr)))
        (unwind-protect
            (with-current-buffer buf
              (should (string-match-p "Please use a constant" (buffer-string)))
              (should-not (string-match-p "👍" (buffer-string))))
          (kill-buffer buf))))))

;;;; Syntax highlighting

(ert-deftest gandalf-test-mode-for-path ()
  (should (eq (gandalf--mode-for-path "lisp/foo.el") 'emacs-lisp-mode))
  (should (eq (gandalf--mode-for-path "lisp/foo.el.gz") 'emacs-lisp-mode))
  (should (eq (gandalf--mode-for-path "src/x.c") 'c-mode))
  (should (null (gandalf--mode-for-path "no-extension-here"))))

(ert-deftest gandalf-test-fontify-lines ()
  (let ((lines (gandalf--fontify-lines '("(defun foo ()" "  \"doc\")" "") 'emacs-lisp-mode)))
    (should (equal (mapcar #'substring-no-properties lines) '("(defun foo ()" "  \"doc\")" "")))
    (should (eq (get-text-property 1 'face (car lines)) 'font-lock-keyword-face))
    (should (eq (get-text-property 3 'face (cadr lines)) 'font-lock-doc-face))))

(ert-deftest gandalf-test-highlight-file ()
  "Old and new sides are fontified separately; line data is kept."
  (let* ((f (car (gandalf--parse-diff
                  (concat "diff --git a/x.el b/x.el\n--- a/x.el\n+++ b/x.el\n"
                          "@@ -1,2 +1,2 @@\n (defun a ()\n-  \"old\")\n+  (message \"new\"))\n"))))
         (lines (gandalf--highlight-file f)))
    (should (equal (mapcar (lambda (l) (list (car l) (substring-no-properties (cadr l))
                                             (nth 2 l) (nth 3 l)))
                           lines)
                   (mapcar (lambda (l) (list (car l) (cadr l) (nth 2 l) (nth 3 l)))
                           (gandalf--file-lines f))))
    ;; "old" is a docstring on the old side; "new" a plain string on the new.
    (should (eq (get-text-property 3 'face (cadr (nth 2 lines))) 'font-lock-doc-face))
    (should (eq (get-text-property 12 'face (cadr (nth 3 lines))) 'font-lock-string-face))
    (let ((gandalf-syntax-highlighting nil))
      (should (equal (gandalf--highlight-file f) (gandalf--file-lines f))))))

(ert-deftest gandalf-test-diff-keeps-syntax-faces ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "+# Widgets")
            (let ((face (get-text-property (- (point) 7) 'face)))
              (should (memq 'gandalf-diff-added (ensure-list face))))
            (should (equal (get-text-property (line-beginning-position) 'gandalf-text)
                           "# Widgets")))
        (kill-buffer buf)))))

;;;; Reply and comment links

(defun gandalf-test--push-button (label)
  "Move to the next button labelled LABEL and press it."
  (should (search-forward (concat "[" label "]") nil t))
  (push-button (match-beginning 0)))

(ert-deftest gandalf-test-reply-button ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Please use a constant")
            (save-window-excursion
              (gandalf-test--push-button "Reply")
              (with-current-buffer (window-buffer)
                (should gandalf-compose-mode)
                (should (eq (key-binding (kbd "C-c C-c")) #'gandalf-compose-send))
                (should (eq (key-binding (kbd "C-c C-k")) #'gandalf-compose-cancel))
                (should (string-prefix-p "> @carol wrote:\n> Agreed\n" (buffer-string)))
                (erase-buffer)
                (insert "Done")
                (gandalf-compose-send)))
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (and (string-match-p "addPullRequestReviewThreadReply" c)
                                                  (string-match-p "id=PRRT_open" c)
                                                  (string-match-p "body=Done" c)))
                                 (gandalf-test--calls)))))
        (kill-buffer buf)))))

(defun gandalf-test--reply-to (&rest texts)
  "Reply \"Done\" to the thread found by searching for TEXTS in turn."
  (goto-char (point-min))
  (dolist (text texts) (search-forward text))
  (save-window-excursion
    (gandalf-reply)
    (with-current-buffer (window-buffer)
      (erase-buffer)
      (insert "Done")
      (gandalf-compose-send))))

(ert-deftest gandalf-test-reply-quotes-comment ()
  "A reply starts with the comment at point quoted, then a blank line."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Agreed")
            (save-window-excursion
              (gandalf-reply)
              (with-current-buffer (window-buffer)
                (should (equal (buffer-string) "> @carol wrote:\n> Agreed\n\n"))
                (should (eobp))
                (should (bolp))
                (set-buffer-modified-p nil)
                (kill-buffer))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-reply-quotes-multi-line-comment ()
  "Every line of a multi-line comment is quoted, then a blank line."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Println(msg)")
            (save-window-excursion
              (gandalf-reply)
              (with-current-buffer (window-buffer)
                (should (equal (buffer-string)
                               (concat "> @alice wrote:\n"
                                       "> Please use a constant\n"
                                       "> ```suggestion\n"
                                       "> \tfmt.Println(msg)\n"
                                       "> ```\n\n")))
                (should (eobp))
                (should (bolp))
                (set-buffer-modified-p nil)
                (kill-buffer))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-quote ()
  "Quoting handles blank lines and any line ending."
  (should (equal (gandalf--quote "bob" "one\r\ntwo\n\nthree\rfour\n")
                 "> @bob wrote:\n> one\n> two\n>\n> three\n> four\n\n"))
  (should (equal (gandalf--quote nil nil) "> @ghost wrote:\n>\n\n")))

;; The REST replies endpoint answers HTTP 422 for outdated comments.
(ert-deftest gandalf-test-reply-to-outdated ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            ;; The heading of the folded, outdated thread.
            (gandalf-test--reply-to "Outdated comments" "bob")
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (and (string-match-p "addPullRequestReviewThreadReply" c)
                                                  (string-match-p "id=PRRT_done" c)))
                                 (gandalf-test--calls))))
            (should-not (cl-some (lambda (c) (string-match-p "/replies" c))
                                 (gandalf-test--calls))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-reply-without-thread-data ()
  "Replies fall back to REST when the GraphQL thread ids are unknown."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (setq gandalf--thread-info nil)
            (gandalf-test--reply-to "Please use a constant")
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (string-match-p "pulls/42/comments/100/replies.*\"body\":\"Done\"" c))
                                 (gandalf-test--calls)))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-compose-cancel ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (save-window-excursion
              (gandalf-test--push-button "Add comment")
              (let ((compose (window-buffer)))
                (with-current-buffer compose
                  (insert "never mind")
                  (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                    (gandalf-compose-cancel)))
                (should-not (buffer-live-p compose))))
            (should-not (cl-some (lambda (c) (string-prefix-p "pr comment" c))
                                 (gandalf-test--calls))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-edit-description-button ()
  "The [Edit description] button opens the current body and saves it with gh pr edit."
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (save-window-excursion
              (gandalf-test--push-button "Edit description")
              (with-current-buffer (window-buffer)
                (should gandalf-compose-mode)
                (should (equal (buffer-string) "This PR fixes the imports.\n\nAnd prints c."))
                (goto-char (point-max))
                (insert " Edited.")
                (gandalf-compose-send)))
            (gandalf-test--wait
             (lambda () (string-search "pr edit 42 --body-file - <This PR fixes the imports.\n\nAnd prints c. Edited.>"
                                       (with-temp-buffer
                                         (insert-file-contents gandalf-test--log)
                                         (buffer-string))))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-conversation-quote-reply ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "Conversation")
            (save-window-excursion
              (gandalf-test--push-button "Reply")
              (with-current-buffer (window-buffer)
                (should (equal (buffer-string) "> @bob wrote:\n> Thanks!\n\n"))
                (insert "You're welcome")
                (gandalf-compose-send)))
            ;; The body spans several lines, so read the raw log.
            (gandalf-test--wait
             (lambda () (string-search "pr comment 42 --body-file - <> @bob wrote:\n> Thanks!\n\nYou're welcome>"
                                       (with-temp-buffer
                                         (insert-file-contents gandalf-test--log)
                                         (buffer-string))))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-comment-on-file ()
  (gandalf-test--with-fake-gh
    (let ((buf (gandalf-test--open-pr)))
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min))
            (search-forward "README.md")
            (save-window-excursion
              (gandalf-test--push-button "Comment on file")
              (with-current-buffer (window-buffer)
                (insert "Add more")
                (gandalf-compose-send)))
            (gandalf-test--wait
             (lambda () (cl-some (lambda (c) (string-match-p "POST repos/acme/widgets/pulls/42/comments" c))
                                 (gandalf-test--calls))))
            (let ((call (cl-find-if (lambda (c) (string-match-p "POST" c)) (gandalf-test--calls))))
              (should (string-match-p "\"path\":\"README.md\"" call))
              (should (string-match-p "\"subject_type\":\"file\"" call))
              (should-not (string-match-p "\"line\"" call))))
        (kill-buffer buf)))))

(ert-deftest gandalf-test-file-level-thread-placement ()
  (let ((gandalf--files (gandalf--parse-diff "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-x\n+y\n")))
    (with-temp-buffer
      (let ((unplaced (gandalf--insert-files
                       (gandalf--threads '(((id . 1) (path . "a.txt") (subject_type . "file")
                                            (body . "whole file") (user (login . "eve"))))))))
        (should (null unplaced))
        (goto-char (point-min))
        (search-forward "whole file")
        (should (< (point) (progn (search-forward "+y") (point))))))))

(provide 'gandalf_test)
;;; gandalf_test.el ends here
