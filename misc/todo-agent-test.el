;;; misc/todo-agent-test.el -*- lexical-binding: t; -*-
;;
;; ERT tests for misc/todo-agent.el. Doom macros are shimmed so the files
;; load in a bare Emacs:
;;   emacs -Q --batch -l misc/todo-agent-test.el -f ert-run-tests-batch-and-exit

(require 'ert) (require 'org) (require 'cl-lib)
(dolist (m '(after! map! set-popup-rule! load! add-hook!))
  (unless (fboundp m)
    (eval `(defmacro ,m (&rest args)
             ,(when (eq m 'after!) '`(progn ,@(cdr args)))))))
(unless (fboundp 'setq!)
  (defmacro setq! (&rest args) `(setq ,@args)))
(setq org-todo-keywords '((sequence "TODO(t)" "STRT(s)" "WAIT(w)" "|" "DONE(d)" "KILL(k)")))
(defvar my/todo-agent-test-dir (file-name-directory (or load-file-name buffer-file-name)))
(load (expand-file-name "org.el" my/todo-agent-test-dir))
(load (expand-file-name "org-daily.el" my/todo-agent-test-dir))
(load (expand-file-name "todo-agent.el" my/todo-agent-test-dir))

(defconst my/todo-agent-test-todo
  "* STRT Integrate temporal to backend-go (genservice)<2026-11-12 Thu>
:PROPERTIES:
:ID:       parent-1
:END:
** TODO Check moments activity
:PROPERTIES:
:ID:       abc-123
:END:
Some body line with $HOME and \"quotes\"
*** DONE nested step<2026-11-13 Fri>
* TODO Other task
")

(defconst my/todo-agent-test-old
  "* DONE Archived task<2026-10-01 Thu>
:PROPERTIES:
:ID:       old-1
:END:
")

(defmacro my/todo-agent-test-with-fixture (&rest body)
  "Run BODY with `org-directory' on a temp dir holding TODO.org + TODO-old.org."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "todo-agent-test" t))
          (org-directory (file-name-as-directory dir))
          (my/todo-agent-file nil)
          (todo (expand-file-name "TODO.org" dir)))
     (with-temp-file todo (insert my/todo-agent-test-todo))
     (with-temp-file (expand-file-name "TODO-old.org" dir)
       (insert my/todo-agent-test-old))
     (unwind-protect (progn ,@body)
       (dolist (f (list todo (expand-file-name "TODO-old.org" dir)))
         (when-let* ((b (find-buffer-visiting f)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b)))
       (delete-directory dir t))))

(defun my/todo-agent-test-file-string (file)
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun my/todo-agent-test-goto (heading)
  "Visit TODO.org and move point to the heading containing HEADING."
  (set-buffer (find-file-noselect (my/todo-agent--todo-file)))
  (goto-char (point-min))
  (re-search-forward (concat "^\\*+ .*" (regexp-quote heading)))
  (org-back-to-heading t))

;;; Task 1

(ert-deftest todo-agent-slug ()
  (should (equal (my/todo-agent--slug "Add autocompletion of roles in the role ui")
                 "add-autocompletion-of-roles-in-the-role-ui"))
  (should (equal (my/todo-agent--slug "REDIS: get rid of REDIS_SHARDS_COUNT env var")
                 "redis-get-rid-of-redis-shards-count-env-var"))
  (should (<= (length (my/todo-agent--slug (make-string 80 ?a))) 50))
  (let ((s (my/todo-agent--slug "Improve resilience (regional clusters) - deploy some services to other clusters")))
    (should (<= (length s) 50))
    (should-not (string-suffix-p "-" s))
    (should-not (string-prefix-p "-" s))))

(ert-deftest todo-agent-todo-file ()
  (let ((org-directory "/tmp/x/") (my/todo-agent-file nil))
    (should (equal (my/todo-agent--todo-file) "/tmp/x/TODO.org")))
  (let ((my/todo-agent-file "/tmp/y.org"))
    (should (equal (my/todo-agent--todo-file) "/tmp/y.org"))))

(ert-deftest todo-agent-task-at-point ()
  (my/todo-agent-test-with-fixture
    (my/todo-agent-test-goto "Check moments activity")
    (forward-line 4)                    ; on the body line: still that task
    (let ((task (my/todo-agent--task-at-point)))
      (should (equal (plist-get task :state) "TODO"))
      (should (equal (plist-get task :id) "abc-123"))
      (should (equal (plist-get task :title) "Check moments activity"))
      (should (equal (plist-get task :parents)
                     '("Integrate temporal to backend-go (genservice)")))
      (should (string-match-p "Some body line with \\$HOME and \"quotes\""
                              (plist-get task :body)))
      (should (string-match-p "^\\*\\*\\* DONE nested step" (plist-get task :body)))
      (should-not (string-match-p ":PROPERTIES:\\|:ID:" (plist-get task :body)))
      (should (markerp (plist-get task :marker)))
      (should (equal (save-excursion (goto-char (plist-get task :marker))
                                     (org-get-heading t t t t))
                     "Check moments activity")))
    (my/todo-agent-test-goto "Other task")
    (let ((task (my/todo-agent--task-at-point)))
      (should (null (plist-get task :id)))
      (should (null (plist-get task :parents)))
      (should (equal (plist-get task :body) "")))))

(ert-deftest todo-agent-prompt-special-chars ()
  (let* ((task (list :title "Check moments activity"
                     :parents '("Integrate temporal" "Sub part")
                     :body "Some body line with $HOME and \"quotes\" `x`"))
         (p (my/todo-agent--prompt task "bereal-backend-go")))
    (should (string-match-p "fresh git worktree of the bereal-backend-go repository" p))
    (should (string-match-p "Context (parent tasks): Integrate temporal > Sub part" p))
    (should (string-match-p "^Task: Check moments activity$" p))
    (should (string-search "Some body line with $HOME and \"quotes\" `x`" p))
    (should (string-search "Do not commit, push or open a pull request" p)))
  (let ((p (my/todo-agent--prompt (list :title "T" :parents nil :body "") "r")))
    (should (string-search "(no details)" p))
    (should-not (string-search "Context (parent tasks)" p))))

(ert-deftest todo-agent-state-by-id ()
  (my/todo-agent-test-with-fixture
    (should (equal (my/todo-agent-state-by-id "abc-123") "TODO"))
    (should (equal (my/todo-agent-state-by-id "old-1") "ARCHIVED"))
    (should (equal (my/todo-agent-state-by-id "nope") "MISSING"))))

(ert-deftest todo-agent-mark-done-by-id ()
  (my/todo-agent-test-with-fixture
    (let ((today (format-time-string "<%Y-%m-%d %a>")))
      (should (equal (my/todo-agent-mark-done-by-id "abc-123") "done"))
      (should (string-search (concat "** DONE Check moments activity" today)
                             (my/todo-agent-test-file-string todo)))
      (should (equal (my/todo-agent-mark-done-by-id "abc-123") "already"))
      (should (equal (my/todo-agent-mark-done-by-id "old-1") "archived"))
      (should (equal (my/todo-agent-mark-done-by-id "nope") "missing")))))

(defun my/todo-agent-test-touch-on-disk (file text)
  "Append TEXT to FILE behind Emacs' back, with a newer mtime."
  (write-region text nil file t 'silent)
  (set-file-times file (time-add (current-time) 10)))

(ert-deftest todo-agent-mark-done-blocked ()
  (my/todo-agent-test-with-fixture
    (let ((org-enforce-todo-dependencies t)
          (org-blocker-hook '(org-block-todo-from-children-or-siblings-or-parent)))
      (should (equal (my/todo-agent-mark-done-by-id "parent-1") "blocked"))
      (should (string-search "* STRT Integrate temporal" (my/todo-agent-test-file-string todo))))))

(ert-deftest todo-agent-loads-without-org ()
  ;; Loaded from config.el at Doom startup: must not pull org in.
  (let ((out (shell-command-to-string
              (format "%s -Q --batch --eval %s"
                      (shell-quote-argument (expand-file-name invocation-name invocation-directory))
                      (shell-quote-argument
                       (format "(progn (load %S nil t) (princ (list :org (featurep 'org))))"
                               (expand-file-name "todo-agent.el" my/todo-agent-test-dir)))))))
    (should (string-search "(:org nil)" out))))

(ert-deftest todo-agent-mark-done-reverts-stale-buffer ()
  (my/todo-agent-test-with-fixture
    (find-file-noselect todo)            ; buffer open, unmodified
    (my/todo-agent-test-touch-on-disk todo "* TODO External\n")
    (should (equal (my/todo-agent-mark-done-by-id "abc-123") "done"))
    (let ((s (my/todo-agent-test-file-string todo)))
      (should (string-search "* TODO External" s))
      (should (string-search "** DONE Check moments activity" s)))))

(ert-deftest todo-agent-mark-done-conflict ()
  (my/todo-agent-test-with-fixture
    (with-current-buffer (find-file-noselect todo)
      (goto-char (point-max))
      (insert "* TODO Unsaved\n"))      ; buffer modified
    (my/todo-agent-test-touch-on-disk todo "* TODO External\n")
    (should (equal (my/todo-agent-mark-done-by-id "abc-123") "conflict"))
    (should-not (string-search "DONE Check moments"
                               (my/todo-agent-test-file-string todo)))))

;;; Reviewed PRs

(ert-deftest todo-agent-log-review ()
  (my/todo-agent-test-with-fixture
    (let ((today (format-time-string "<%Y-%m-%d %a>"))
          (url "https://github.com/o/r/pull/12"))
      (should (equal (my/todo-agent-log-review "o/r" "12" "Bump \"x\" \\y $HOME" url)
                     "added"))
      (should (string-suffix-p
               (concat "* TODO Other task\n"
                       "* DONE Review PR o/r#12: Bump \"x\" \\y $HOME (" url ")" today "\n")
               (my/todo-agent-test-file-string todo)))
      (should (equal (my/todo-agent-log-review "o/r" "12" "again" url) "already"))
      ;; prefix of an already logged URL: still added
      (should (equal (my/todo-agent-log-review "o/r" "1" "one"
                                               "https://github.com/o/r/pull/1")
                     "added"))
      (should (string-search "* DONE Review PR o/r#1: one"
                             (my/todo-agent-test-file-string todo))))))

(ert-deftest todo-agent-log-review-no-final-newline ()
  (my/todo-agent-test-with-fixture
    (with-temp-file todo (insert "* TODO a"))
    (should (equal (my/todo-agent-log-review "o/r" "7" "t" "https://github.com/o/r/pull/7")
                   "added"))
    (should (string-prefix-p "* TODO a\n* DONE Review PR o/r#7: t"
                             (my/todo-agent-test-file-string todo)))))

(ert-deftest todo-agent-log-review-missing ()
  (my/todo-agent-test-with-fixture
    (delete-file todo)
    (should (equal (my/todo-agent-log-review "o/r" "7" "t" "u") "missing"))))

(ert-deftest todo-agent-log-review-conflict ()
  (my/todo-agent-test-with-fixture
    (with-current-buffer (find-file-noselect todo)
      (goto-char (point-max))
      (insert "* TODO Unsaved\n"))
    (my/todo-agent-test-touch-on-disk todo "* TODO External\n")
    (should (equal (my/todo-agent-log-review "o/r" "7" "t" "u") "conflict"))
    (should-not (string-search "Review PR" (my/todo-agent-test-file-string todo)))))

;;; Task 4: SPC n O

(defun my/todo-agent-test-heading-line (heading)
  (with-current-buffer (find-buffer-visiting (my/todo-agent--todo-file))
    (save-excursion
      (goto-char (point-min))
      (re-search-forward (concat "^\\*+ .*" (regexp-quote heading) ".*$"))
      (match-string-no-properties 0))))

(defun my/todo-agent-test-id (heading)
  "Create (and save) an :ID: on HEADING, return it."
  (my/todo-agent-test-goto heading)
  (prog1 (org-id-get-create) (save-buffer)))

(defconst my/todo-agent-test-today (format-time-string "<%Y-%m-%d %a>"))

(ert-deftest todo-agent-started-stamps ()
  (my/todo-agent-test-with-fixture
    (let ((id (my/todo-agent-test-id "Other task")))
      (should (equal (my/todo-agent--started id) "started"))
      (should (equal (my/todo-agent-test-heading-line "Other task")
                     (concat "* TODO Other task" my/todo-agent-test-today)))
      (should-not (buffer-modified-p)))))

(ert-deftest todo-agent-started-stamps-dated ()
  (my/todo-agent-test-with-fixture
    (should (equal (my/todo-agent--started "parent-1") "started"))
    (find-file todo)
    (should (equal (my/todo-agent-test-heading-line "Integrate temporal")
                   (concat "* STRT Integrate temporal to backend-go (genservice)<2026-11-12 Thu> "
                           my/todo-agent-test-today)))))

(ert-deftest todo-agent-started-follows-heading ()
  (my/todo-agent-test-with-fixture
    (let ((id (my/todo-agent-test-id "Other task")))
      (goto-char (point-min))
      (insert "* TODO Inserted\n")
      (my/todo-agent--started id))
    (should (string-suffix-p my/todo-agent-test-today (my/todo-agent-test-heading-line "Other task")))
    (should (equal (my/todo-agent-test-heading-line "Inserted") "* TODO Inserted"))))

(ert-deftest todo-agent-started-buffer-killed ()
  (my/todo-agent-test-with-fixture
    (let ((id (my/todo-agent-test-id "Other task")))
      (kill-buffer (current-buffer))
      (should (equal (my/todo-agent--started id) "started"))
      (should (string-search (concat "* TODO Other task" my/todo-agent-test-today)
                             (my/todo-agent-test-file-string todo))))))

(ert-deftest todo-agent-started-stale-buffer ()
  (my/todo-agent-test-with-fixture
    (let ((id (my/todo-agent-test-id "Other task")))
      (my/todo-agent-test-touch-on-disk todo "* TODO External\n")
      (should (equal (my/todo-agent--started id) "started"))
      (let ((s (my/todo-agent-test-file-string todo)))
        (should (string-search (concat "* TODO Other task" my/todo-agent-test-today) s))
        (should (string-search "* TODO External" s))))))

(ert-deftest todo-agent-started-missing ()
  (my/todo-agent-test-with-fixture
    (should (equal (my/todo-agent--started "nope") "missing"))))

(defun my/todo-agent-test-helper (dir start-body)
  "Fake workmux-todo in DIR: repos/profiles canned, start runs START-BODY."
  (let ((f (expand-file-name "fake-helper" dir)))
    (with-temp-file f
      (insert "#!/bin/sh\n"
              "case \"$1\" in\n"
              "  repos) printf 'myrepo\\t/tmp/myrepo\\nother\\t/tmp/other\\n' ;;\n"
              "  profiles) printf 'opus\\nopenai\\n' ;;\n"
              "  start) " start-body " ;;\n"
              "esac\n"))
    (set-file-modes f #o755)
    f))

(defmacro my/todo-agent-test-with-answers (yes &rest body)
  "Stub the minibuffer (first candidate, default name, y-or-n-p = YES) and
run timers at once, so the AGNT flow runs synchronously."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'completing-read)
              (lambda (_p coll &rest _) (car coll)))
             ((symbol-function 'read-string)
              (lambda (_p &optional init &rest _) init))
             ((symbol-function 'y-or-n-p) (lambda (_p) ,yes))
             ((symbol-function 'pop-to-buffer) #'ignore)
             ((symbol-function 'run-at-time)
              (lambda (_time _repeat fn &rest args) (apply fn args) nil)))
     ,@body))

(defun my/todo-agent-test-wait ()
  "Wait for the todo-agent processes and their sentinels."
  (while (seq-some (lambda (p) (and (string-prefix-p "todo-agent" (process-name p))
                                    (process-live-p p)))
                   (process-list))
    (accept-process-output nil 0.05))
  (accept-process-output nil 0.1))

(defun my/todo-agent-test-select-agnt (heading &optional command)
  "C-c C-t AGNT on HEADING (COMMAND: `this-command', default `org-todo')."
  (my/todo-agent-test-goto heading)
  (let ((this-command (or command 'org-todo)))
    (org-todo "AGNT"))
  (my/todo-agent-test-wait))

(defun my/todo-agent-test-args-helper (dir args)
  "Fake helper whose start records its argv in ARGS."
  (my/todo-agent-test-helper
   dir (format "printf '%%s\\n' \"$@\" > %s; echo /tmp/wt" args)))

(ert-deftest todo-agent-agnt-keyword ()
  (let ((kws (car org-todo-keywords)))
    (should (member "AGNT(g)" kws))
    (should (< (cl-position "STRT(s)" kws :test #'equal)
               (cl-position "AGNT(g)" kws :test #'equal)
               (cl-position "|" kws :test #'equal)))))

(ert-deftest todo-agent-agnt-face ()
  (should (eq (cdr (assoc "AGNT" org-todo-keyword-faces)) 'my/org-todo-agent))
  (should (equal (face-attribute 'my/org-todo-agent :foreground nil t) "#82aaff")))

(ert-deftest todo-agent-agnt-success ()
  (my/todo-agent-test-with-fixture
    (let* ((args (expand-file-name "args" dir))
           (my/todo-agent-helper (my/todo-agent-test-args-helper dir args)))
      (my/todo-agent-test-with-answers nil
        (my/todo-agent-test-select-agnt "Other task"))
      (should (equal (my/todo-agent-test-heading-line "Other task")
                     (concat "* AGNT Other task" my/todo-agent-test-today)))
      (let* ((argv (split-string (my/todo-agent-test-file-string args) "\n" t))
             (id (save-excursion (my/todo-agent-test-goto "Other task")
                                 (org-entry-get nil "ID"))))
        (should id)
        (should (equal (seq-take argv 11)
                       (list "start" "--repo" "/tmp/myrepo" "--profile" "opus"
                             "--name" "other-task" "--prompt-file" (nth 8 argv)
                             "--task-id" id)))
        (should (equal (seq-drop argv 11) '("--task-title" "Other task")))
        (should-not (file-exists-p (nth 8 argv)))))))  ; temp prompt deleted

(ert-deftest todo-agent-agnt-resend-dated ()
  ;; STRT dated task with an :ID: (sent before): confirmed, then re-stamped.
  (my/todo-agent-test-with-fixture
    (let* ((args (expand-file-name "args" dir))
           (my/todo-agent-helper (my/todo-agent-test-args-helper dir args)))
      (my/todo-agent-test-with-answers t
        (my/todo-agent-test-select-agnt "Integrate temporal"))
      (should (equal (my/todo-agent-test-heading-line "Integrate temporal")
                     (concat "* AGNT Integrate temporal to backend-go (genservice)<2026-11-12 Thu> "
                             my/todo-agent-test-today))))))

(ert-deftest todo-agent-agnt-failure-reverts ()
  (my/todo-agent-test-with-fixture
    (let ((my/todo-agent-helper (my/todo-agent-test-helper dir "echo boom; exit 1")))
      (my/todo-agent-test-with-answers nil
        (my/todo-agent-test-select-agnt "Other task"))
      (should (equal (my/todo-agent-test-heading-line "Other task") "* TODO Other task"))
      (should (string-search "boom" (with-current-buffer " *todo-agent*" (buffer-string)))))))

(ert-deftest todo-agent-agnt-cancel-reverts ()
  (my/todo-agent-test-with-fixture
    (let* ((called (expand-file-name "called" dir))
           (my/todo-agent-helper (my/todo-agent-test-helper dir (format "touch %s" called))))
      (my/todo-agent-test-with-answers nil
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) (signal 'quit nil))))
          (my/todo-agent-test-select-agnt "Other task")))
      (should (equal (my/todo-agent-test-heading-line "Other task") "* TODO Other task"))
      (should-not (file-exists-p called)))))

(ert-deftest todo-agent-agnt-refuses-done ()
  (my/todo-agent-test-with-fixture
    (let* ((called (expand-file-name "called" dir))
           (my/todo-agent-helper (my/todo-agent-test-helper dir (format "touch %s" called))))
      (my/todo-agent-test-with-answers nil
        (my/todo-agent-test-select-agnt "nested step"))
      (should (equal (my/todo-agent-test-heading-line "nested step")
                     "*** DONE nested step<2026-11-13 Fri>"))
      (should-not (file-exists-p called)))))

(ert-deftest todo-agent-agnt-asks-when-id ()
  (my/todo-agent-test-with-fixture
    (let* ((called (expand-file-name "called" dir))
           (my/todo-agent-helper (my/todo-agent-test-helper dir (format "touch %s" called)))
           asked)
      (my/todo-agent-test-with-answers nil
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq asked p) nil)))
          (my/todo-agent-test-select-agnt "Check moments activity")))
      (should (string-search "already sent to an agent" asked))
      (should (equal (my/todo-agent-test-heading-line "Check moments activity")
                     "** TODO Check moments activity"))
      (should-not (file-exists-p called)))))

(ert-deftest todo-agent-agnt-cycling-ignored ()
  ;; S-left/S-right passing through AGNT: no agent, no revert.
  (my/todo-agent-test-with-fixture
    (let* ((called (expand-file-name "called" dir))
           (my/todo-agent-helper (my/todo-agent-test-helper dir (format "touch %s" called))))
      (my/todo-agent-test-with-answers nil
        (my/todo-agent-test-select-agnt "Other task" 'org-shiftright))
      (should (equal (my/todo-agent-test-heading-line "Other task") "* AGNT Other task"))
      (should-not (file-exists-p called)))))

(ert-deftest todo-agent-agnt-other-file-reverts ()
  (my/todo-agent-test-with-fixture
    (let* ((other (expand-file-name "other.org" dir))
           (called (expand-file-name "called" dir))
           (my/todo-agent-helper (my/todo-agent-test-helper dir (format "touch %s" called))))
      (with-temp-file other (insert "* TODO Elsewhere\n"))
      (set-buffer (find-file-noselect other))
      (goto-char (point-min))
      (my/todo-agent-test-with-answers nil
        (let ((this-command 'org-todo)) (org-todo "AGNT"))
        (my/todo-agent-test-wait))
      (should (equal (buffer-substring-no-properties (point-min) (line-end-position))
                     "* TODO Elsewhere"))
      (should-not (file-exists-p called))
      (set-buffer-modified-p nil)
      (kill-buffer))))

(defmacro my/todo-agent-test-no-prompts (&rest body)
  "Fail if repo / profile / worktree name is asked."
  `(cl-letf (((symbol-function 'completing-read)
              (lambda (p &rest _) (error "Unexpected prompt: %s" p)))
             ((symbol-function 'read-string)
              (lambda (p &rest _) (error "Unexpected prompt: %s" p))))
     ,@body))

(defun my/todo-agent-test-argv (args)
  (split-string (my/todo-agent-test-file-string args) "\n" t))

(defun my/todo-agent-test-prop (heading prop)
  (save-excursion (my/todo-agent-test-goto heading) (org-entry-get nil prop)))

(ert-deftest todo-agent-props-no-prompt ()
  (my/todo-agent-test-with-fixture
    (with-temp-file todo
      (insert "* TODO Set up\n:PROPERTIES:\n:AGENT_REPO: other\n"
              ":AGENT_PROFILE: openai\n:AGENT_WORKTREE: my-wt\n:END:\nBody\n"))
    (let* ((args (expand-file-name "args" dir))
           (my/todo-agent-helper (my/todo-agent-test-args-helper dir args)))
      (my/todo-agent-test-with-answers nil
        (my/todo-agent-test-no-prompts
         (my/todo-agent-test-select-agnt "Set up")))
      (should (string-prefix-p "* AGNT Set up" (my/todo-agent-test-heading-line "Set up")))
      (let ((argv (my/todo-agent-test-argv args)))
        (should (equal (seq-take argv 7)
                       '("start" "--repo" "/tmp/other" "--profile" "openai"
                         "--name" "my-wt")))))))

(ert-deftest todo-agent-props-inherited ()
  ;; repo from the parent, profile file-wide; AGENT_WORKTREE does not inherit.
  (my/todo-agent-test-with-fixture
    (with-temp-file todo
      (insert "#+PROPERTY: AGENT_PROFILE openai\n"
              "* STRT Parent\n:PROPERTIES:\n:AGENT_REPO: other\n"
              ":AGENT_WORKTREE: parent-wt\n:END:\n"
              "** TODO Child\n"))
    (let* ((args (expand-file-name "args" dir))
           (my/todo-agent-helper (my/todo-agent-test-args-helper dir args))
           asked)
      (my/todo-agent-test-with-answers nil
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (p &rest _) (error "Unexpected prompt: %s" p)))
                  ((symbol-function 'read-string)
                   (lambda (p &optional init &rest _) (push p asked) init)))
          (my/todo-agent-test-select-agnt "Child")))
      (should (equal asked '("Worktree name: ")))
      (should (equal (seq-take (my/todo-agent-test-argv args) 7)
                     '("start" "--repo" "/tmp/other" "--profile" "openai"
                       "--name" "child")))
      ;; inherited values are not copied onto the task
      (should-not (my/todo-agent-test-prop "Child" "AGENT_REPO"))
      (should-not (my/todo-agent-test-prop "Child" "AGENT_PROFILE")))))

(ert-deftest todo-agent-props-saved-after-asking ()
  (my/todo-agent-test-with-fixture
    (let* ((args (expand-file-name "args" dir))
           (my/todo-agent-helper (my/todo-agent-test-args-helper dir args)))
      (my/todo-agent-test-with-answers nil
        (my/todo-agent-test-select-agnt "Other task"))
      (should (equal (my/todo-agent-test-prop "Other task" "AGENT_REPO") "myrepo"))
      (should (equal (my/todo-agent-test-prop "Other task" "AGENT_PROFILE") "opus"))
      (should-not (my/todo-agent-test-prop "Other task" "AGENT_WORKTREE"))
      (should-not (buffer-modified-p (find-buffer-visiting todo))))))

(ert-deftest todo-agent-props-unknown-asked ()
  (my/todo-agent-test-with-fixture
    (with-temp-file todo
      (insert "* TODO Set up\n:PROPERTIES:\n:AGENT_REPO: nope\n"
              ":AGENT_PROFILE: opus\n:END:\n"))
    (let* ((args (expand-file-name "args" dir))
           (my/todo-agent-helper (my/todo-agent-test-args-helper dir args))
           prompts)
      (my/todo-agent-test-with-answers nil
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (p coll &rest _) (push p prompts) (cadr coll))))
          (my/todo-agent-test-select-agnt "Set up")))
      (should (equal prompts '("Repo (AGENT_REPO \"nope\" unknown): ")))
      (should (equal (seq-take (my/todo-agent-test-argv args) 5)
                     '("start" "--repo" "/tmp/other" "--profile" "opus")))
      (should (equal (my/todo-agent-test-prop "Set up" "AGENT_REPO") "other")))))

(ert-deftest todo-agent-props-not-in-prompt ()
  (let* ((task (list :title "T" :parents nil :body "Body")))
    (should-not (string-search "AGENT_" (my/todo-agent--prompt task "r"))))
  (my/todo-agent-test-with-fixture
    (with-temp-file todo
      (insert "* TODO Set up\n:PROPERTIES:\n:AGENT_REPO: other\n:END:\nBody\n"))
    (my/todo-agent-test-goto "Set up")
    (should (equal (plist-get (my/todo-agent--task-at-point) :body) "Body"))))

;;; Property completion (C-c C-x p)

(ert-deftest todo-agent-prop-keys-offered ()
  (with-temp-buffer
    (org-mode)
    (insert "* TODO A\n")
    (let ((keys (org-buffer-property-keys nil t t)))
      (dolist (k '("AGENT_REPO" "AGENT_PROFILE" "AGENT_WORKTREE"))
        (should (member k keys))))))

(ert-deftest todo-agent-prop-allowed-values ()
  (my/todo-agent-test-with-fixture
    (let ((my/todo-agent-helper (my/todo-agent-test-helper dir "true"))
          (my/todo-agent--cache nil))
      (my/todo-agent-test-goto "Check moments activity")
      (should (equal (org-property-get-allowed-values nil "AGENT_REPO")
                     '("myrepo" "other")))
      (should (equal (org-property-get-allowed-values nil "AGENT_PROFILE")
                     '("opus" "openai")))
      ;; worktree: the heading slug, free text allowed, even from the body
      (forward-line 4)
      (let ((wt (org-property-get-allowed-values nil "AGENT_WORKTREE")))
        (should (equal wt '("check-moments-activity")))
        (should (get-text-property 0 'org-unrestricted (car wt))))
      (should-not (org-property-get-allowed-values nil "OTHER")))))

(ert-deftest todo-agent-prop-allowed-values-cached ()
  (my/todo-agent-test-with-fixture
    (let ((my/todo-agent-helper (my/todo-agent-test-helper dir "true"))
          (my/todo-agent--cache nil)
          (calls 0))
      (advice-add 'process-lines :before (lambda (&rest _) (cl-incf calls))
                  '((name . todo-agent-test-count)))
      (unwind-protect
          (progn
            (my/todo-agent--prop-values "AGENT_REPO")
            (my/todo-agent--prop-values "AGENT_REPO")
            (should (= calls 1))
            (let ((my/todo-agent-completion-ttl 0))
              (my/todo-agent--prop-values "AGENT_REPO"))
            (should (= calls 2)))
        (advice-remove 'process-lines 'todo-agent-test-count)))))

(ert-deftest todo-agent-prop-allowed-values-helper-missing ()
  (with-temp-buffer
    (org-mode)
    (insert "* TODO A\n")
    (let ((my/todo-agent-helper "/nonexistent/workmux-todo")
          (my/todo-agent--cache nil))
      (should-not (org-property-get-allowed-values nil "AGENT_REPO"))
      (should-not (org-property-get-allowed-values nil "AGENT_PROFILE")))))

(ert-deftest todo-agent-prop-worktree-before-first-heading ()
  (with-temp-buffer
    (org-mode)
    (insert "#+TITLE: x\n")
    (should-not (org-property-get-allowed-values nil "AGENT_WORKTREE"))))

(ert-deftest todo-agent-prop-set-property-completion ()
  (my/todo-agent-test-with-fixture
    (let ((my/todo-agent-helper (my/todo-agent-test-helper dir "true"))
          (my/todo-agent--cache nil)
          seen)
      (my/todo-agent-test-goto "Other task")
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p coll _pred req &rest _)
                   (push (list (mapcar #'car coll) req) seen)
                   (caar coll))))
        (org-set-property "AGENT_REPO" nil)
        (org-set-property "AGENT_WORKTREE" nil))
      (should (equal (nreverse seen)
                     '((("myrepo" "other") t) (("other-task") nil))))
      (should (equal (org-entry-get nil "AGENT_REPO") "myrepo"))
      (should (equal (org-entry-get nil "AGENT_WORKTREE") "other-task")))))

(ert-deftest todo-agent-daily-counts-agnt ()
  (let* ((f (make-temp-file "daily" nil ".org" "* TODO A\n* AGNT B\n* STRT C\n")))
    (unwind-protect
        (progn
          (should (equal (my/daily-today-candidates f) '("B" "C" "A")))
          (should (equal (mapcar #'car (my/daily--with-file f (my/daily--open-headings)))
                         '("A" "B" "C"))))
      (delete-file f))))

;;; Agenda: excluded repos

(defconst my/todo-agent-test-agenda
  "#+PROPERTY: AGENT_REPO filerepo
* TODO Plain task
* TODO Hidden task
:PROPERTIES:
:AGENT_REPO: hidden
:END:
** TODO Hidden child
** TODO Visible child
:PROPERTIES:
:AGENT_REPO: shown
:END:
* TODO Shown task
:PROPERTIES:
:AGENT_REPO: shown
:END:
* TODO Hidden dated <2026-11-12 Thu>
:PROPERTIES:
:AGENT_REPO: hidden
:END:
* TODO Shown dated <2026-11-12 Thu>
")

(defun my/todo-agent-test-agenda-titles (excluded build)
  "Headings listed by BUILD (an agenda command) with EXCLUDED repos."
  (require 'org-agenda)
  (let* ((f (make-temp-file "agenda" nil ".org" my/todo-agent-test-agenda))
         (org-agenda-files (list f))
         (my/todo-agent-agenda-excluded-repos excluded)
         (org-agenda-buffer-name "*todo-agent-test-agenda*")
         (org-agenda-window-setup 'current-window)
         (org-agenda-sticky nil))
    (unwind-protect
        (progn
          (funcall build)
          (with-current-buffer org-agenda-buffer-name
            (let (titles)
              (goto-char (point-min))
              (while (re-search-forward ": *TODO \\([A-Za-z ]+[a-z]\\)" nil t)
                (push (match-string-no-properties 1) titles))
              (nreverse titles))))
      (when (get-buffer org-agenda-buffer-name)
        (kill-buffer org-agenda-buffer-name))
      (when-let* ((b (find-buffer-visiting f)))
        (kill-buffer b))
      (delete-file f))))

(ert-deftest todo-agent-agenda-skip-installed ()
  (require 'org-agenda)
  (should (eq org-agenda-skip-function-global #'my/todo-agent-agenda-skip)))

(ert-deftest todo-agent-agenda-excluded-p ()
  (with-temp-buffer
    (insert my/todo-agent-test-agenda)
    (org-mode)                          ; after: reads #+PROPERTY:
    (cl-flet ((excluded-at (heading)
                (goto-char (point-min))
                (re-search-forward (concat "^\\*+ TODO " (regexp-quote heading)))
                (my/todo-agent-agenda-excluded-p)))
      (let ((my/todo-agent-agenda-excluded-repos nil))
        (should-not (excluded-at "Hidden task")))
      (let ((my/todo-agent-agenda-excluded-repos '("hidden")))
        (should (excluded-at "Hidden task"))
        (should (excluded-at "Hidden child"))      ; inherited
        (should-not (excluded-at "Visible child")) ; overridden
        (should-not (excluded-at "Plain task"))
        (should-not (excluded-at "Shown task")))
      (let ((my/todo-agent-agenda-excluded-repos '("filerepo")))
        (should (excluded-at "Plain task"))        ; #+PROPERTY:
        (should-not (excluded-at "Hidden task"))))))

(ert-deftest todo-agent-agenda-wildcards ()
  (let ((calls 0)
        (process-environment (cons "HOME=/home/me" process-environment)))
    (cl-letf (((symbol-function 'my/todo-agent--helper-lines)
               (lambda (sub)
                 (should (equal sub "repos"))
                 (cl-incf calls)
                 '("doom\t/home/me/.config/doom"
                   "cocktails\t/home/me/work/perso/cocktails"
                   "nix-config\t/home/me/work/perso/nix-config/"
                   "bereal-sre-infra\t/home/me/work/pro/bereal/sre-infra"))))
      (let ((my/todo-agent-agenda-excluded-repos '("doom" "~/work/perso/*")))
        (should (my/todo-agent--repo-excluded-p "doom"))
        (should (my/todo-agent--repo-excluded-p "cocktails"))
        (should (my/todo-agent--repo-excluded-p "nix-config")) ; trailing /
        (should-not (my/todo-agent--repo-excluded-p "bereal-sre-infra"))
        (should-not (my/todo-agent--repo-excluded-p "unknown")))
      ;; Label-only patterns never ask the helper.
      (setq calls 0)
      (let ((my/todo-agent-agenda-excluded-repos '("bereal-*" "do?m")))
        (should (my/todo-agent--repo-excluded-p "bereal-sre-infra"))
        (should (my/todo-agent--repo-excluded-p "doom"))
        (should-not (my/todo-agent--repo-excluded-p "cocktails"))
        (should-not (my/todo-agent--repo-excluded-p "xbereal-x")) ; anchored
        (should (zerop calls)))
      ;; Path patterns: the helper is asked at most once per check.
      (setq calls 0)
      (let ((my/todo-agent-agenda-excluded-repos
             '("/home/me/work/pro/*" "~/work/perso/*")))
        (should-not (my/todo-agent--repo-excluded-p "doom"))
        (should (= calls 1)))))
  ;; Helper missing: path patterns match nothing, label patterns still work.
  (let ((my/todo-agent-helper "/nonexistent/workmux-todo")
        (my/todo-agent--cache nil)
        (my/todo-agent-agenda-excluded-repos '("~/work/perso/*" "doom")))
    (should-not (my/todo-agent--repo-excluded-p "cocktails"))
    (should (my/todo-agent--repo-excluded-p "doom"))))

(ert-deftest todo-agent-agenda-todo-list ()
  (should (equal (my/todo-agent-test-agenda-titles nil #'org-todo-list)
                 '("Plain task" "Hidden task" "Hidden child" "Visible child"
                   "Shown task" "Hidden dated" "Shown dated")))
  (should (equal (my/todo-agent-test-agenda-titles '("hidden") #'org-todo-list)
                 '("Plain task" "Visible child" "Shown task" "Shown dated")))
  (should (equal (my/todo-agent-test-agenda-titles '("hidden" "shown")
                                                   #'org-todo-list)
                 '("Plain task" "Shown dated")))
  (should (equal (my/todo-agent-test-agenda-titles '("filerepo") #'org-todo-list)
                 '("Hidden task" "Hidden child" "Visible child" "Shown task"
                   "Hidden dated"))))

(ert-deftest todo-agent-agenda-day-view ()
  (let ((day (lambda () (org-agenda-list nil "2026-11-12" 1))))
    (should (equal (my/todo-agent-test-agenda-titles nil day)
                   '("Hidden dated" "Shown dated")))
    (should (equal (my/todo-agent-test-agenda-titles '("hidden") day)
                   '("Shown dated")))))

(provide 'todo-agent-test)
;;; todo-agent-test.el ends here
