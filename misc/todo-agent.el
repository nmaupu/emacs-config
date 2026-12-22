;;; misc/todo-agent.el -*- lexical-binding: t; -*-
;;
;; Hand a ~/org/TODO.org task to a Pi agent in a background workmux worktree.
;;
;; - C-c C-t g (AGNT, see org.el) on a TODO.org task, from any open state:
;;   the state is set at once, then `my/todo-agent--send' asks repo, Pi
;;   profile and worktree name and runs `workmux-todo start' (nix-config,
;;   files/tmux/workmux-todo.sh) asynchronously. Success dates the task (like
;;   STRT); cancel / failure puts the previous state back.
;;   Cycling (S-left/S-right) through AGNT does not start anything.
;; - Answers can be set in the task's properties (C-c C-x p) to skip the
;;   questions: AGENT_REPO (repo label, as in the list), AGENT_PROFILE (Pi
;;   profile) are inherited from parent tasks / #+PROPERTY:, AGENT_WORKTREE
;;   only counts on the task itself. Only missing/unknown values are asked;
;;   an asked repo/profile is saved on the task.
;;   C-c C-x p offers the three keys and completes their values: repo labels
;;   and profiles from the helper (cached `my/todo-agent-completion-ttl' s),
;;   the heading's slug for AGENT_WORKTREE (any other name accepted).
;; - The task gets an org :ID:; workmux-todo stores it in the worktree.
;; - Agenda: tasks whose AGENT_REPO (inherited too) is in
;;   `my/todo-agent-agenda-excluded-repos' (glob patterns on the label, or on
;;   the repo path when they contain a /) are left out of every agenda view
;;   (`org-agenda-skip-function-global').
;; - prefix X merge / approve-merge / local (workmux-finish.sh) call
;;   `my/todo-agent-state-by-id' and `my/todo-agent-mark-done-by-id' through
;;   emacsclient to offer marking the task DONE.
;; - prefix X merge / approve-merge of someone else's PR (a review) call
;;   `my/todo-agent-log-review' to log it in TODO.org as a DONE entry.
;;
;; No Doom macros here: misc/todo-agent-test.el loads it in `emacs -Q'.
;; Loaded from config.el at startup: org is only required when used.
;; Relies on `my/daily--clean', `my/daily--with-file' (org-daily.el) and
;; `my/org-stamp-heading', `my/org-todo-archive-file' (org.el).

(require 'org-macs)                     ; macros only: org itself loads lazily
(require 'subr-x)

(defvar org-state)                      ; dynamically bound by `org-todo'
(defvar org-last-state)
(declare-function my/daily--clean "org-daily" (s))
(declare-function my/org-stamp-heading "org" (done &optional time))
(declare-function my/org-todo-archive-file "org" ())

(defvar my/todo-agent-file nil
  "When non-nil, path of the TODO file (default: TODO.org in `org-directory').")

(defvar my/todo-agent-slug-max 50
  "Maximum length of a default worktree name.")

(defconst my/todo-agent-prompt-format
  "You are in a fresh git worktree of the %s repository.
Implement the following task from my TODO list.
%s
Task: %s

Details:
%s

Work autonomously: explore the repository, implement the change, then run the
repo's build, lint and tests if you can work out how (devenv, Makefile,
package scripts, CI workflows...).
Do not commit, push or open a pull request: I review and do that myself.
Finish with a short summary of what you changed and what is left.
"
  "Agent prompt: repo label, outline line, title, body.")

(defun my/todo-agent--require-org ()
  (require 'org)
  (require 'org-id))

(defun my/todo-agent--todo-file ()
  (or my/todo-agent-file (expand-file-name "TODO.org" org-directory)))

;;; Task at point

(defun my/todo-agent--title ()
  (my/daily--clean (org-get-heading t t t t)))

(defun my/todo-agent--task-at-point ()
  "Plist describing the org task at point.
(:state :id :title :parents :body :marker). Body: the subtree text after
the heading and its meta-data (planning, :PROPERTIES:), trimmed."
  (save-excursion
    (org-back-to-heading t)
    (let* ((marker (point-marker))
           (state (org-get-todo-state))
           (id (org-entry-get nil "ID"))
           (title (my/todo-agent--title))
           (end (save-excursion (org-end-of-subtree t t) (point)))
           (body (save-excursion
                   (org-end-of-meta-data t)
                   (if (< (point) end)
                       (string-trim (buffer-substring-no-properties (point) end))
                     "")))
           parents)
      (save-excursion
        (while (org-up-heading-safe)
          (push (my/todo-agent--title) parents)))
      (list :state state :id id :title title :parents parents
            :body body :marker marker))))

(defun my/todo-agent--slug (title)
  "Worktree/branch name from TITLE: lowercase words joined by -, at most
`my/todo-agent-slug-max' chars, cut at a word boundary when possible."
  (let ((s (string-trim (replace-regexp-in-string "[^a-z0-9]+" "-" (downcase title))
                        "-+" "-+")))
    (when (> (length s) my/todo-agent-slug-max)
      (setq s (substring s 0 my/todo-agent-slug-max))
      (when-let* ((cut (string-match "-[^-]*\\'" s))
                  ((> cut 0)))
        (setq s (substring s 0 cut)))
      (setq s (string-trim s "-+" "-+")))
    s))

(defun my/todo-agent--prompt (task repo-label)
  "Agent prompt for TASK (plist from `my/todo-agent--task-at-point')."
  (let ((parents (plist-get task :parents))
        (body (plist-get task :body)))
    (format my/todo-agent-prompt-format
            repo-label
            (if parents
                (concat "Context (parent tasks): " (string-join parents " > "))
              "")
            (plist-get task :title)
            (if (string-empty-p (or body "")) "(no details)" body))))

;;; Lookup by ID (called from workmux-finish.sh through emacsclient)

(defmacro my/todo-agent--with-file (file &rest body)
  "Like `my/daily--with-file', reverting a stale unmodified buffer first."
  (declare (indent 1))
  `(my/daily--with-file ,file
     (unless (or (verify-visited-file-modtime (current-buffer))
                 (buffer-modified-p))
       (revert-buffer t t t))
     ,@body))

(defun my/todo-agent--find (id)
  "Position of the heading with :ID: ID in the current buffer, or nil."
  (org-find-property "ID" id))

(defun my/todo-agent--archived-p (id)
  (let ((old (my/org-todo-archive-file)))
    (and (file-exists-p old)
         (my/todo-agent--with-file old
           (and (my/todo-agent--find id) t)))))

(defun my/todo-agent-state-by-id (id)
  "TODO keyword of the task with :ID: ID in TODO.org (\"\" if none).
\"ARCHIVED\" if it is only in TODO-old.org, \"MISSING\" if nowhere."
  (my/todo-agent--require-org)
  (let* ((file (my/todo-agent--todo-file))
         (state (and (file-exists-p file)
                     (my/todo-agent--with-file file
                       (when-let* ((pos (my/todo-agent--find id)))
                         (goto-char pos)
                         (or (org-get-todo-state) ""))))))
    (cond (state)
          ((my/todo-agent--archived-p id) "ARCHIVED")
          (t "MISSING"))))

(defun my/todo-agent-mark-done-by-id (id)
  "Mark the task with :ID: ID DONE in TODO.org and save.
Returns \"done\", \"already\" (DONE/KILL...), \"archived\", \"missing\",
\"conflict\" (buffer has unsaved changes and the file changed on disk) or
\"blocked\" (org refused the change, e.g. open sub-tasks with
`org-enforce-todo-dependencies')."
  (my/todo-agent--require-org)
  (let* ((file (my/todo-agent--todo-file))
         (res (and (file-exists-p file)
                   (my/todo-agent--with-file file
                     (when-let* ((pos (my/todo-agent--find id)))
                       (goto-char pos)
                       (cond ((member (org-get-todo-state) org-done-keywords)
                              "already")
                             ((not (verify-visited-file-modtime (current-buffer)))
                              "conflict")
                             (t (org-todo "DONE")
                                (if (member (org-get-todo-state) org-done-keywords)
                                    (progn (save-buffer) "done")
                                  "blocked"))))))))
    (cond (res)
          ((my/todo-agent--archived-p id) "archived")
          (t "missing"))))

;;; Reviewed PRs (called from workmux-finish.sh through emacsclient)

(defun my/todo-agent--review-entry (repo number title url)
  (format "Review PR %s#%s: %s (%s)" repo number title url))

(defun my/todo-agent-log-review (repo number title url)
  "Log the merged PR NUMBER of REPO (owner/name), reviewed, in TODO.org.
Appends a top-level DONE entry stamped today (like SPC n T):
  * DONE Review PR REPO#NUMBER: TITLE (URL)<today>
and saves. Returns \"added\", \"already\" (URL already in TODO.org, e.g.
merge run again), \"missing\" (no TODO.org) or \"conflict\" (buffer has
unsaved changes and the file changed on disk)."
  (my/todo-agent--require-org)
  (let ((file (my/todo-agent--todo-file)))
    (if (not (file-exists-p file))
        "missing"
      (my/todo-agent--with-file file
        (cond ((not (verify-visited-file-modtime (current-buffer))) "conflict")
              ((progn (goto-char (point-min))
                      ;; .../pull/1 must not match .../pull/12
                      (re-search-forward
                       (concat (regexp-quote url) "\\([^0-9]\\|$\\)") nil t))
               "already")
              (t (goto-char (point-max))
                 (unless (bolp) (insert "\n"))
                 (insert "* DONE "
                         (my/todo-agent--review-entry repo number title url)
                         "\n")
                 (forward-line -1)
                 (my/org-stamp-heading t)
                 (save-buffer)
                 "added"))))))

;;; SPC n O: send the task at point to an agent

(defvar my/todo-agent-helper "workmux-todo"
  "The workmux-todo helper (nix-config, files/tmux/workmux-todo.sh).")

(defun my/todo-agent--started (id)
  "The agent on the task with :ID: ID is running: stamp today on its heading.
Looked up by ID in the TODO file (it may have moved, its buffer may have
been killed or be stale meanwhile). Returns \"started\", \"missing\" or
\"conflict\" (unsaved changes and the file changed on disk)."
  (my/todo-agent--require-org)
  (let ((file (my/todo-agent--todo-file)))
    (or (and (file-exists-p file)
             (my/todo-agent--with-file file
               (when-let* ((pos (my/todo-agent--find id)))
                 (goto-char pos)
                 (if (not (verify-visited-file-modtime (current-buffer)))
                     "conflict"
                   (my/org-stamp-heading t)
                   (save-buffer)
                   "started"))))
        "missing")))

(defun my/todo-agent--set-state (state)
  "Set the heading at point to STATE (nil = no keyword), without hooks."
  (let ((org-after-todo-state-change-hook nil)
        (org-blocker-hook nil))
    (org-todo (or state 'none))))

(defun my/todo-agent--revert (id prev)
  "Put PREV back on the task with :ID: ID if it is still AGNT."
  (let ((file (my/todo-agent--todo-file)))
    (and (file-exists-p file)
         (my/todo-agent--with-file file
           (when-let* ((pos (my/todo-agent--find id)))
             (goto-char pos)
             (when (equal (org-get-todo-state) "AGNT")
               (my/todo-agent--set-state prev)
               (save-buffer)))))))

;;; AGNT: send the task to an agent

(defvar my/todo-agent-helper "workmux-todo"
  "The workmux-todo helper (nix-config, files/tmux/workmux-todo.sh).")

(defvar my/todo-agent-trigger-commands '(org-todo org-agenda-todo)
  "Commands setting AGNT that start an agent (C-c C-t, agenda t).")

(defun my/todo-agent--repos ()
  "Alist (LABEL . PATH) of the known repos."
  (mapcar (lambda (line)
            (let ((f (split-string line "\t")))
              (cons (car f) (cadr f))))
          (process-lines my/todo-agent-helper "repos")))

(defun my/todo-agent--pick (what prop value choices)
  "VALUE (of property PROP) if it is one of CHOICES, else ask WHAT."
  (if (member value choices)
      value
    (completing-read (if value
                         (format "%s (%s %S unknown): " what prop value)
                       (format "%s: " what))
                     choices nil t)))

(defun my/todo-agent--save-answer (prop value inherited)
  "Store VALUE in the task's PROP unless it came from INHERITED."
  (unless (equal value inherited)
    (org-entry-put nil prop value)))

(defun my/todo-agent-state-changed-h ()
  "On AGNT set by C-c C-t (or agenda t): send the task to an agent.
Deferred so the state change (and its fast-selection window) completes."
  (when (and (equal org-state "AGNT")
             (memq this-command my/todo-agent-trigger-commands))
    (run-at-time 0 nil #'my/todo-agent--send
                 (save-excursion (org-back-to-heading t) (point-marker))
                 (and org-last-state (substring-no-properties org-last-state)))))
(add-hook 'org-after-todo-state-change-hook #'my/todo-agent-state-changed-h)

(defun my/todo-agent--send (marker prev)
  "Send the task at MARKER (now AGNT, previously PREV) to a Pi agent.
Asks repo, Pi profile and worktree name; on cancel or refusal, PREV is put
back. Returns the `workmux-todo start' process, or nil."
  (my/todo-agent--require-org)
  (when (buffer-live-p (marker-buffer marker))
    (with-current-buffer (marker-buffer marker)
      (let (proc)
        (condition-case err
            (save-excursion
              (goto-char marker)
              (setq proc (my/todo-agent--send-at-point marker prev)))
          ((quit user-error error)
           (save-excursion
             (goto-char marker)
             (when (equal (org-get-todo-state) "AGNT")
               (my/todo-agent--set-state prev)))
           (message "Agent not started, back to %s: %s" (or prev "no state")
                    (if (eq (car err) 'quit) "cancelled" (error-message-string err)))))
        (unless proc (set-marker marker nil))
        proc))))

(defun my/todo-agent--send-at-point (marker prev)
  "Body of `my/todo-agent--send', point on the heading. Signals to cancel."
  (unless (and buffer-file-name
               (file-equal-p buffer-file-name (my/todo-agent--todo-file)))
    (user-error "Not in %s" (abbreviate-file-name (my/todo-agent--todo-file))))
  (when (member prev org-done-keywords)
    (user-error "%s tasks can't be sent to an agent" prev))
  (let* ((task (my/todo-agent--task-at-point))
         (title (plist-get task :title)))
    (set-marker (plist-get task :marker) nil)
    (when (and (plist-get task :id)
               (not (y-or-n-p "This task was already sent to an agent (another one may still be working on it). Send it again? ")))
      (user-error "Cancelled"))
    (let* ((repos (my/todo-agent--repos))
           (repo-prop (org-entry-get nil "AGENT_REPO" t))
           (label (my/todo-agent--pick "Repo" "AGENT_REPO" repo-prop
                                       (mapcar #'car repos)))
           (repo (cdr (assoc label repos)))
           (profile-prop (org-entry-get nil "AGENT_PROFILE" t))
           (profile (my/todo-agent--pick
                     "Pi profile" "AGENT_PROFILE" profile-prop
                     (process-lines my/todo-agent-helper "profiles")))
           (name (string-trim
                  (or (org-entry-get nil "AGENT_WORKTREE")
                      (read-string "Worktree name: " (my/todo-agent--slug title)))))
           id prompt-file buf)
      (when (string-empty-p name) (user-error "Empty worktree name"))
      (my/todo-agent--save-answer "AGENT_REPO" label repo-prop)
      (my/todo-agent--save-answer "AGENT_PROFILE" profile profile-prop)
      (setq id (org-id-get-create))
      (save-buffer)
      (setq prompt-file (make-temp-file "todo-agent-" nil ".md"
                                        (my/todo-agent--prompt task label))
            buf (get-buffer-create " *todo-agent*"))
      (with-current-buffer buf (erase-buffer))
      (make-process
       :name "todo-agent"
       :buffer buf
       :noquery t
       :connection-type 'pipe
       :command (list my/todo-agent-helper "start"
                      "--repo" repo "--profile" profile "--name" name
                      "--prompt-file" prompt-file
                      "--task-id" id "--task-title" title)
       :sentinel
       (lambda (proc _event)
         (unless (process-live-p proc)
           (unwind-protect
               (if (zerop (process-exit-status proc))
                   (let ((res (condition-case err (my/todo-agent--started id)
                                (error (error-message-string err)))))
                     (if (equal res "started")
                         (message "Agent started on %s (%s, %s)" name label profile)
                       (message "Agent started on %s, but date the task by hand (%s)"
                                name res)))
                 (ignore-errors (my/todo-agent--revert id prev))
                 (pop-to-buffer buf)
                 (message "workmux-todo start failed for %s: back to %s"
                          name (or prev "no state")))
             (delete-file prompt-file)
             (set-marker marker nil))))))))

;;; Property completion (C-c C-x p, S-left/S-right in the drawer)

(defvar org-default-properties)
(defvar org-property-allowed-value-functions)

(defconst my/todo-agent-properties '("AGENT_REPO" "AGENT_PROFILE" "AGENT_WORKTREE")
  "Task properties read by the AGNT flow, offered as property keys.")

(defvar my/todo-agent-completion-ttl 60
  "Seconds the helper's repos/profiles stay cached for property completion.")

(defvar my/todo-agent--cache nil
  "Alist ((HELPER . SUBCOMMAND) TIME . LINES) of helper outputs.")

(defun my/todo-agent--helper-lines (sub)
  "Lines of `my/todo-agent-helper' SUB, cached; nil if the helper fails."
  (let* ((key (cons my/todo-agent-helper sub))
         (hit (assoc key my/todo-agent--cache)))
    (if (and hit (< (- (float-time) (cadr hit)) my/todo-agent-completion-ttl))
        (cddr hit)
      (when-let* ((lines (ignore-errors (process-lines my/todo-agent-helper sub))))
        (setf (alist-get key my/todo-agent--cache nil nil #'equal)
              (cons (float-time) lines))
        lines))))

(defun my/todo-agent--prop-values (prop)
  "Allowed values of PROP for `org-property-allowed-value-functions'.
AGENT_REPO: repo labels, AGENT_PROFILE: Pi profiles (from the helper),
AGENT_WORKTREE: the heading's slug, any other name allowed (:ETC).
nil for other properties, or when there is nothing to offer."
  (pcase prop
    ("AGENT_REPO"
     (mapcar (lambda (l) (car (split-string l "\t")))
             (my/todo-agent--helper-lines "repos")))
    ("AGENT_PROFILE" (my/todo-agent--helper-lines "profiles"))
    ("AGENT_WORKTREE"
     (when (and (derived-mode-p 'org-mode) (not (org-before-first-heading-p)))
       (save-excursion
         (org-back-to-heading t)
         (let ((slug (my/todo-agent--slug (my/todo-agent--title))))
           (unless (string-empty-p slug) (list slug ":ETC"))))))))

;;; Agenda: hide tasks of some repos

(defvar org-agenda-skip-function-global)

(defvar my/todo-agent-agenda-excluded-repos nil
  "Repos whose tasks are left out of the agenda, as glob patterns.
A task is hidden when its AGENT_REPO, set on it or inherited from a parent
task / #+PROPERTY:, matches one of them. nil (default) hides nothing.
Patterns use shell wildcards (* ? [...], see `wildcard-to-regexp'):
- without a /, matched against the AGENT_REPO label (\"doom\", \"bereal-*\");
- with a /, matched against the repo's path as listed by
  `my/todo-agent-helper' repos (~ is expanded), e.g. \"~/work/perso/*\".
  Labels the helper does not know only match label patterns.
E.g. in config.el:
  (setq my/todo-agent-agenda-excluded-repos \='(\"doom\" \"~/work/perso/*\"))")

(defun my/todo-agent--repo-path (label)
  "Path of the repo LABEL from the helper (cached), or nil."
  (seq-some (lambda (line)
              (let ((f (split-string line "\t")))
                (and (equal (car f) label) (cadr f))))
            (my/todo-agent--helper-lines "repos")))

(defun my/todo-agent--repo-excluded-p (label)
  "Non-nil if the repo LABEL matches `my/todo-agent-agenda-excluded-repos'."
  (let (path path-done)
    (seq-some
     (lambda (pat)
       (if (not (string-search "/" pat))
           (string-match-p (wildcard-to-regexp pat) label)
         (unless path-done
           (setq path (my/todo-agent--repo-path label) path-done t))
         (and path
              (string-match-p (wildcard-to-regexp (expand-file-name pat))
                              (directory-file-name (expand-file-name path))))))
     my/todo-agent-agenda-excluded-repos)))

(defun my/todo-agent-agenda-excluded-p ()
  "Non-nil if the entry at point belongs to an excluded repo.
See `my/todo-agent-agenda-excluded-repos'."
  (when-let* ((my/todo-agent-agenda-excluded-repos)
              (label (org-entry-get nil "AGENT_REPO" t)))
    (and (my/todo-agent--repo-excluded-p label) t)))

(defun my/todo-agent-agenda-skip ()
  "Agenda skip function: skip entries of excluded repos.
Returns the position of the next heading (sub-tasks are checked on their
own: they may set another AGENT_REPO), or nil to keep the entry."
  (when (my/todo-agent-agenda-excluded-p)
    (save-excursion (or (outline-next-heading) (point-max)))))

(with-eval-after-load 'org-agenda
  (setq org-agenda-skip-function-global #'my/todo-agent-agenda-skip))

(with-eval-after-load 'org
  (dolist (p my/todo-agent-properties)
    (add-to-list 'org-default-properties p t))
  (add-hook 'org-property-allowed-value-functions #'my/todo-agent--prop-values))

(provide 'todo-agent)
;;; todo-agent.el ends here
