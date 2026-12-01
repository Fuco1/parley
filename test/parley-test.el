;;; parley-test.el --- Tests for parley -*- lexical-binding: t -*-

;;; Commentary:

;; Discovery reads three things about a session: the entry `claude
;; agents --json' printed for it, what its standard input resolves to
;; and its environment block.  All three are text, so all three come
;; from fixtures here and no test needs a live session.
;;
;; The fourth thing it reads is tmux, for where a pane is, and that is
;; a fixture map bound over `parley--pane-locations' -- so no test
;; here is answered by the panes of whatever server the machine
;; happens to be running.  The one test that does ask a real tmux
;; starts a server of its own, because the shape of a location is what
;; it is asserting.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'parley)
(require 'parley-fixtures
         (expand-file-name "parley-fixtures"
                           (file-name-directory (macroexp-file-name))))


;;; What discovery reads off the machine

;; Entries as `claude agents --json' really prints them: a session
;; in a tmux pane, one started outside tmux, a headless worker lane
;; reported as `interactive' all the same, one the command knows no
;; name or status for, and an entry whose pid it printed as null.
(defconst parley-test--agents-json "[
  {
    \"pid\": 4079793,
    \"cwd\": \"/home/matus/dev/go/orc\",
    \"kind\": \"interactive\",
    \"startedAt\": 1788627408524,
    \"sessionId\": \"9a5a5635-26c3-4705-b06e-4dc108d75439\",
    \"name\": \"orc-0c\",
    \"status\": \"idle\"
  },
  {
    \"pid\": 1334764,
    \"cwd\": \"/home/matus/dev/ydistri/Ydistri.Pairing\",
    \"kind\": \"interactive\",
    \"startedAt\": 1788535649889,
    \"sessionId\": \"eb6ab7cd-21e6-434f-9bf6-f561b5852de2\",
    \"name\": \"app-8e\",
    \"status\": \"busy\"
  },
  {
    \"pid\": 40796,
    \"cwd\": \"/home/matus/dev/orc/trees/worker-4/orc\",
    \"kind\": \"interactive\",
    \"startedAt\": 1788627408525,
    \"sessionId\": \"7c1d0f9a-0000-4000-8000-000000000001\",
    \"name\": \"orc-w4\",
    \"status\": null
  },
  {
    \"pid\": 652261,
    \"cwd\": \"/home/matus\",
    \"kind\": \"interactive\",
    \"startedAt\": 1788627408527,
    \"sessionId\": \"7c1d0f9a-0000-4000-8000-000000000003\",
    \"name\": null,
    \"status\": null
  },
  {
    \"pid\": null,
    \"cwd\": \"/home/matus/dev/orc\",
    \"kind\": \"background\",
    \"startedAt\": 1788627408526,
    \"sessionId\": \"7c1d0f9a-0000-4000-8000-000000000002\",
    \"name\": null,
    \"status\": null
  }
]")

;; Standard input per pid, as `readlink /proc/PID/fd/0' gave it: a
;; terminal for every entry but the lane running `claude -p', whose
;; standard input is a pipe.
;;
;; The pids from 3100 up are processes named `codex': a TUI, Codex's
;; daemon with the null device on standard input, a `codex exec' with
;; the prompt on a pipe, a TUI whose title carries no thread id and a
;; TUI on a thread nothing has been sent yet.
(defconst parley-test--stdin
  '((4079793 . "/dev/pts/44")
    (1334764 . "/dev/pts/23")
    (40796 . "pipe:[175832757]")
    (652261 . "/dev/pts/180")
    (3100 . "/dev/pts/50")
    (3101 . "/dev/null")
    (3102 . "pipe:[175833001]")
    (3103 . "/dev/pts/51")
    (3104 . "/dev/pts/52")))

;; Environment blocks per pid.  The worker lane has a TMUX_PANE too --
;; tmux exports it into every descendant of the pane -- which is why
;; nothing about the pane can be used to exclude it.  Codex's daemon
;; carries the TMUX_PANE of whichever pane started it, which here is
;; the TUI's.
(defconst parley-test--environ
  '((4079793 . "SHELL=/bin/bash\0TMUX_PANE=%61\0TMUX=/tmp/tmux-1000/default,3661208,3\0")
    (1334764 . "SHELL=/bin/bash\0TERM=xterm-256color\0")
    (40796 . "TMUX_PANE=%627\0TMUX=/tmp/tmux-1000/default,3661208,3\0")
    (652261 . "TMUX_PANE=%238\0SHELL=/bin/bash\0")
    (3100 . "TMUX_PANE=%70\0SHELL=/bin/bash\0")
    (3101 . "TMUX_PANE=%70\0SHELL=/bin/bash\0")
    (3102 . "TMUX_PANE=%72\0SHELL=/bin/bash\0")
    (3103 . "TMUX_PANE=%73\0SHELL=/bin/bash\0")
    (3104 . "TMUX_PANE=%74\0SHELL=/bin/bash\0")))

;; Working directories per pid, as `readlink /proc/PID/cwd' gave it.
(defconst parley-test--cwd
  '((3100 . "/home/matus/dev/parley")
    (3101 . "/home/matus/dev/parley")
    (3102 . "/home/matus/dev/orc/trees/review-1/parley")
    (3103 . "/home/matus/dev/orc")
    (3104 . "/home/matus")))

(defvar parley-test--codex-pids nil
  "The pids discovery finds named `codex'.
None, but in a test about Codex: a test that does not bind this
lists the Claude Code fixtures alone, whatever runs on the
machine.")

(defmacro parley-test--with-fixtures (&rest body)
  "Run BODY with discovery reading the fixtures instead of the machine."
  (declare (indent 0))
  `(let ((parley-claude-projects-directory "/home/matus/.claude/projects"))
     (cl-letf (((symbol-function 'parley--agents-json)
                (lambda () parley-test--agents-json))
               ((symbol-function 'parley--stdin-target)
                (lambda (pid) (alist-get pid parley-test--stdin)))
               ((symbol-function 'parley--process-environ)
                (lambda (pid) (alist-get pid parley-test--environ)))
               ((symbol-function 'parley--processes-named)
                (lambda (name)
                  (and (equal name "codex") parley-test--codex-pids)))
               ((symbol-function 'parley--process-cwd)
                (lambda (pid) (alist-get pid parley-test--cwd))))
       ,@body)))


;;; Discovery

(ert-deftest parley-test-a-terminal-passes-and-a-pipe-does-not ()
  "A terminal is a terminal; a pipe, a socket and /dev/null are not."
  (dolist (target '("/dev/pts/0" "/dev/pts/44" "/dev/pts/180" "/dev/tty"
                    "/dev/tty1" "/dev/ttyS0"))
    (should (parley--terminal-device-p target)))
  (dolist (target '("pipe:[175832757]" "pipe:[1]" "socket:[175832757]"
                    "/dev/null" "anon_inode:[eventpoll]" "/home/matus/log"
                    "/dev/pts/" "/dev/pts/44 (deleted)" "" nil))
    (should-not (parley--terminal-device-p target))))

(ert-deftest parley-test-sessions-exclude-headless-lanes ()
  "Only the sessions with a terminal on standard input get a record."
  (parley-test--with-fixtures
    (should (equal (mapcar (lambda (s) (plist-get s :pid)) (parley-sessions))
                   '(4079793 1334764 652261)))))

(ert-deftest parley-test-sessions-carry-the-agents-fields ()
  "Every field of the record comes from the entry it was built from."
  (parley-test--with-fixtures
    (let ((session (car (parley-sessions))))
      (should (equal (plist-get session :name) "orc-0c"))
      (should (equal (plist-get session :kind) "interactive"))
      (should (equal (plist-get session :status) "idle"))
      (should (equal (plist-get session :cwd) "/home/matus/dev/go/orc"))
      (should (equal (plist-get session :session-id)
                     "9a5a5635-26c3-4705-b06e-4dc108d75439")))
    (should (equal (plist-get (nth 1 (parley-sessions)) :name) "app-8e"))
    (should (equal (plist-get (nth 1 (parley-sessions)) :status) "busy"))
    ;; A JSON null reaches the record as nil, and not as a symbol some
    ;; caller would have to know about.
    (should (equal (plist-get (nth 2 (parley-sessions)) :name) nil))
    (should (equal (plist-get (nth 2 (parley-sessions)) :status) nil))))

(ert-deftest parley-test-marks-every-claude-code-record-claude ()
  "Every Claude Code session is listed with `:vendor' `claude'.
What reads a record dispatches on the key and refuses a record
without it, so a Claude Code record missing it could be listed
and then not opened."
  (parley-test--with-fixtures
    (should (equal (mapcar (lambda (s) (plist-get s :vendor))
                           (parley-sessions))
                   '(claude claude claude)))))

(ert-deftest parley-test-reads-tmux-pane-whole-and-only-when-it-is-there ()
  "TMUX_PANE is read whole, and only when it is really there."
  (should (equal (parley--environ-tmux-pane "TMUX_PANE=%61\0TERM=dumb\0")
                 "%61"))
  (should (equal (parley--environ-tmux-pane "TERM=dumb\0TMUX_PANE=%624")
                 "%624"))
  (should (equal (parley--environ-tmux-pane "A=1\0TMUX_PANE=%7\0B=2\0")
                 "%7"))
  ;; A variable that merely ends in the name is not the name, and
  ;; neither is one that merely starts with it.
  (should-not (parley--environ-tmux-pane "OLD_TMUX_PANE=%99\0TERM=dumb\0"))
  (should-not (parley--environ-tmux-pane
               "TMUX_PANE_BACKUP=%99\0TMUX_PLUGIN_MANAGER_PATH=/x\0"))
  ;; Outside tmux there is no TMUX_PANE, and an empty one is no pane
  ;; either -- `tmux send-keys -t ""' is not a target.
  (should-not (parley--environ-tmux-pane "TERM=dumb\0SHELL=/bin/bash\0"))
  (should-not (parley--environ-tmux-pane "TMUX_PANE=\0TERM=dumb\0"))
  ;; An unreadable /proc/PID/environ.
  (should-not (parley--environ-tmux-pane nil)))

(ert-deftest parley-test-sessions-carry-the-pane ()
  "The pane comes from the session's own environment, nil outside tmux."
  (parley-test--with-fixtures
    (should (equal (mapcar (lambda (s) (plist-get s :pane)) (parley-sessions))
                   '("%61" nil "%238")))))

(defconst parley-test--pane-locations
  '(("%61" . "orc-orc-b3743fe3:3.1")
    ("%238" . "home:0.0"))
  "Where the fixture sessions' panes are, as tmux reports them.
The two panes the fixture records carry, and nothing for the pane
`%627' of the headless lane -- which is no record at all.")

(ert-deftest parley-test-tag-is-the-location-and-the-id ()
  "A tag is where the session's pane is and then its session id.
And the id alone in the two cases there is no location: a session
with no pane, which is a background agent or one started outside
tmux, and a session whose pane tmux does not report -- a window
closed under a session that outlived it.

The pane id survives in none of them.  It is what
`tmux send-keys -t' takes and the record keeps it; it is not what
a switcher row or a buffer name shows.  A `%' in a location is
not one: it came from the tmux session name, which tmux prints as
it is."
  (let ((parley--pane-locations parley-test--pane-locations))
    (should (equal (parley-session-tag
                    (list :pane "%61" :session-id "1111ffff-0001"))
                   "orc-orc-b3743fe3:3.1 1111ffff-0001"))
    (should (equal (parley-session-tag
                    (list :pane nil :session-id "2222ffff-0002"))
                   "2222ffff-0002"))
    (should (equal (parley-session-tag
                    (list :pane "%999" :session-id "3333ffff-0003"))
                   "3333ffff-0003"))
    (dolist (session (list (list :pane "%61" :session-id "1111ffff-0001")
                           (list :pane nil :session-id "2222ffff-0002")
                           (list :pane "%999" :session-id "3333ffff-0003")))
      (let ((pane (plist-get session :pane)))
        (should-not (and pane
                         (string-match-p (regexp-quote pane)
                                         (parley-session-tag session))))))))

(ert-deftest parley-test-asks-tmux-once-for-a-whole-list ()
  "The locations of a whole session list cost one tmux call, not one each.
`list-panes -a' prints every pane on the server, so the first tag
that needs a location resolves every session's; a
`display-message' per session would cost a subprocess per row.

And the next list asks again: a pane moved to another window is
somewhere else now, so the map is dropped by `parley-sessions'
and not kept for the rest of the Emacs session.

A tmux that reports no pane at all still costs one call and not
one per session, which is why `unasked' and nil are two states
and not one: a server that died under the list answers nothing
for every session in it, and asking it again per session is the
dozen subprocesses the one call exists to avoid."
  (parley-test--with-fixtures
    (let ((calls nil)
          (parley--pane-locations 'unasked))
      (cl-letf (((symbol-function 'call-process)
                 (lambda (program &rest arguments)
                   (push (cons program (nthcdr 3 arguments)) calls)
                   (insert "%61 orc-orc-b3743fe3:3.1\tparmenides\n"
                           "%238 home:0.0\tparmenides\n")
                   0)))
        (let ((sessions (parley-sessions)))
          (should (equal (mapcar #'parley-session-tag sessions)
                         (list (concat "orc-orc-b3743fe3:3.1 "
                                       "9a5a5635-26c3-4705-b06e-4dc108d75439")
                               "eb6ab7cd-21e6-434f-9bf6-f561b5852de2"
                               (concat "home:0.0 "
                                       "7c1d0f9a-0000-4000-8000-000000000003"))))
          (should (equal (length calls) 1))
          (should (equal (car calls)
                         '("tmux" "list-panes" "-a" "-F"
                           "#{pane_id} #{session_name}:#{window_index}.#{pane_index}\t#{pane_title}"))))
        (mapc #'parley-session-tag (parley-sessions))
        (should (equal (length calls) 2))))
    (let ((calls nil)
          (parley--pane-locations 'unasked))
      (cl-letf (((symbol-function 'call-process)
                 (lambda (program &rest arguments)
                   (push (cons program (nthcdr 3 arguments)) calls)
                   0)))
        (let ((sessions (parley-sessions)))
          (should (equal (mapcar #'parley-session-tag sessions)
                         '("9a5a5635-26c3-4705-b06e-4dc108d75439"
                           "eb6ab7cd-21e6-434f-9bf6-f561b5852de2"
                           "7c1d0f9a-0000-4000-8000-000000000003")))
          (should (equal (length calls) 1)))))))

(ert-deftest parley-test-a-known-location-never-asks-tmux ()
  "A known location is what tmux last answered, and asking it is not.
A pane the answer holds is where it says, and one it holds
nothing for is nowhere.  Before tmux has been asked every pane is
nowhere, the map stays unasked, and no subprocess runs -- which
is what lets a header line look a pane up on every redisplay.

The tmux standing in here would answer for `%61', so a lookup
that asked it would find the pane rather than nothing."
  (let ((parley--pane-locations parley-test--pane-locations))
    (should (equal (parley-known-pane-location "%61")
                   "orc-orc-b3743fe3:3.1"))
    (should-not (parley-known-pane-location "%999")))
  (let ((calls nil)
        (parley--pane-locations 'unasked))
    (cl-letf (((symbol-function 'call-process)
               (lambda (program &rest _)
                 (push program calls)
                 (insert "%61 orc-orc-b3743fe3:3.1\tparmenides\n")
                 0)))
      (should-not (parley-known-pane-location "%61"))
      (should (eq parley--pane-locations 'unasked))
      (should-not calls))))

(ert-deftest parley-test-a-location-is-the-session-the-window-and-the-pane ()
  "A location is the tmux session, window index and pane index of a pane.
Only tmux knows, so this asks a real one -- a server of its own
under a `TMUX_TMPDIR' of its own, so the operator's server is
neither read nor written.  Started with `-f /dev/null' because a
`base-index' or a `pane-base-index' in a configuration file moves
every index this asserts.

The session is named `parley %test', which tmux allows and
`list-panes' prints as it is.  The space says a location is
everything after the first space of a line and not the second
field of it.  The `%' says a location may legally carry one --
tmux 3.2a sanitises `:' and `.' in a session name and nothing
else, measured here -- so what the tag is free of is the pane id
and not the character it begins with.

A pane's title is read in the same call, after a tab, and a title
holding spaces, a `%' and what reads as a location of its own
leaves the location where it was.  A session named with a tab in
it is printed with the two characters \\t, which is why no
location runs past the tab.

A pane the server does not report resolves to no location and to
no error either, which is the third tag shape."
  (skip-unless (executable-find "tmux"))
  (let* ((directory (make-temp-file "parley-tmux-" t))
         (process-environment
          (cons (concat "TMUX_TMPDIR=" directory)
                (seq-remove (lambda (variable)
                              (string-prefix-p "TMUX=" variable))
                            process-environment)))
         (parley--pane-locations 'unasked))
    (unwind-protect
        (progn
          (parley-fixtures-tmux "-f" "/dev/null" "new-session" "-d"
                             "-s" "parley %test")
          ;; The split runs `cat', which sets no title of its own over
          ;; the one set here, as a shell drawing its prompt may.
          (let ((split (parley-fixtures-tmux "split-window" "-d" "-P"
                                          "-F" "#{pane_id}"
                                          "-t" "parley %test:" "cat"))
                (window (parley-fixtures-tmux "new-window" "-d" "-P"
                                           "-F" "#{pane_id}"
                                           "-t" "parley %test:")))
            (should (string-prefix-p "%" split))
            (should (string-prefix-p "%" window))
            (parley-fixtures-tmux "select-pane" "-t" split "-T"
                                  "Ready | x %test:2.0 y")
            (parley-fixtures-tmux "new-session" "-d" "-s" "tab\there")
            (let ((panes (parley--tmux-panes)))
              (should (equal (assoc split panes)
                             (list split "parley %test:0.1"
                                   "Ready | x %test:2.0 y")))
              (should (equal (nth 1 (assoc window panes)) "parley %test:1.0"))
              (should (equal (sort (mapcar (lambda (pane) (nth 1 pane)) panes)
                                   #'string<)
                             '("parley %test:0.0" "parley %test:0.1"
                               "parley %test:1.0" "tab\\there:0.0"))))
            (should (equal (parley-session-tag
                            (list :pane window :session-id "abc"))
                           "parley %test:1.0 abc"))
            (should-not (string-match-p (regexp-quote window)
                                        (parley-session-tag
                                         (list :pane window
                                               :session-id "abc"))))
            (should-not (parley--pane-location "%999"))
            (should (equal (parley-session-tag
                            (list :pane "%999" :session-id "abc"))
                           "abc"))))
      (parley-fixtures-tmux "kill-server")
      (delete-directory directory t))))

(ert-deftest parley-test-slugs-the-working-directory-into-the-transcript-path ()
  "The slug is the working directory with every non-alphanumeric dashed."
  (let ((parley-claude-projects-directory "/home/matus/.claude/projects"))
    (should (equal (parley--claude-transcript-file "/home/matus/dev/go/orc"
                                                   "abc")
                   "/home/matus/.claude/projects/-home-matus-dev-go-orc/abc.jsonl"))
    ;; A dot is not a separator and is replaced all the same, which is
    ;; the case a slug built by splitting on `/' gets wrong.
    (should (equal (parley--claude-transcript-file
                    "/home/matus/dev/ydistri/Ydistri.Pairing" "abc")
                   (concat "/home/matus/.claude/projects/"
                           "-home-matus-dev-ydistri-Ydistri-Pairing/abc.jsonl")))
    ;; Case survives; `/.claude' doubles the dash.
    (should (equal (parley--claude-transcript-file "/home/matus/.emacs.d" "abc")
                   "/home/matus/.claude/projects/-home-matus--emacs-d/abc.jsonl")))
  ;; The path is absolute even though the directory is written with a ~.
  (let ((parley-claude-projects-directory "~/.claude/projects"))
    (should (file-name-absolute-p
             (parley--claude-transcript-file "/tmp" "abc")))
    (should-not (string-prefix-p
                 "~" (parley--claude-transcript-file "/tmp" "abc")))))

(ert-deftest parley-test-sessions-carry-the-transcript ()
  "Each record names the transcript of that session, under its own slug."
  (parley-test--with-fixtures
    (should (equal (mapcar (lambda (s) (plist-get s :transcript))
                           (parley-sessions))
                   (list (concat "/home/matus/.claude/projects"
                                 "/-home-matus-dev-go-orc"
                                 "/9a5a5635-26c3-4705-b06e-4dc108d75439.jsonl")
                         (concat "/home/matus/.claude/projects"
                                 "/-home-matus-dev-ydistri-Ydistri-Pairing"
                                 "/eb6ab7cd-21e6-434f-9bf6-f561b5852de2.jsonl")
                         (concat "/home/matus/.claude/projects"
                                 "/-home-matus"
                                 "/7c1d0f9a-0000-4000-8000-000000000003.jsonl"))))))


;;; Discovering a Codex session

;; Every fixture thread was created at 2026-10-26T20:00:00Z, which is
;; what the first twelve hex digits of each id say in milliseconds.
;; That is the 26th in UTC and the 27th in Japan, and the tests run in
;; Japan's time, so a rollout looked for by the UTC day is not found.

(defconst parley-test--codex-id "01a179cc-6200-7a1c-8e2d-4f60b1c2d3e4"
  "The thread the fixture TUI is on.")

(defconst parley-test--codex-other-id "01a179cc-6200-7b33-9c41-0a1b2c3d4e5f"
  "Another thread with a rollout, which the `codex exec' is on.")

(defconst parley-test--codex-unsent-id "01a179cc-6200-7d55-a2b6-112233445566"
  "A thread nothing has been sent yet, which has no rollout.")

(defconst parley-test--codex-rollout
  "sessions/2026/10/27/rollout-2026-10-27T05-00-00-%s.jsonl"
  "Where Codex files the rollout of a fixture thread, the id for the %s.")

(defun parley-test--codex-title (format id)
  "Return a pane title in FORMAT about the thread ID.
Codex writes the first twenty-nine characters of the id and three
dots, and FORMAT has a %s where they go."
  (format format (concat (substring id 0 29) "...")))

(defconst parley-test--codex-titles
  `(("%70" . ,(parley-test--codex-title "Ready | %s" parley-test--codex-id))
    ("%72" . ,(parley-test--codex-title "Working ⠦ %s"
                                        parley-test--codex-other-id))
    ("%73" . "Ready | parley")
    ("%74" . ,(parley-test--codex-title "Ready | %s"
                                        parley-test--codex-unsent-id)))
  "The title tmux reports for each fixture Codex pane.")

(defvar parley-test--titles nil
  "The title of each pane the tmux standing in for the real one reports.")

(defun parley-test--write-rollout (id &optional path)
  "Write an empty rollout of thread ID under `parley-codex-home'.
PATH is where it goes in the home, with a %s for ID, and
`parley-test--codex-rollout' by default.  Return its absolute
path."
  (let ((file (expand-file-name (format (or path parley-test--codex-rollout)
                                        id)
                                parley-codex-home)))
    (make-directory (file-name-directory file) t)
    (write-region "" nil file nil 'silent)
    file))

(defun parley-test--write-index (&rest names)
  "Write `session_index.jsonl' under `parley-codex-home'.
NAMES are (ID . NAME), one line each and in that order, as Codex
appends one on each rename."
  (with-temp-file (expand-file-name "session_index.jsonl" parley-codex-home)
    (dolist (name names)
      (insert (json-serialize
               `((id . ,(car name))
                 (thread_name . ,(cdr name))
                 (updated_at . "2026-10-26T20:05:02.784346296Z")))
              "\n"))))

(defmacro parley-test--with-codex-home (pids &rest body)
  "Run BODY with discovery finding the fixture Codex processes PIDS.
Over the Claude Code fixtures, with `parley-codex-home' an empty
directory of its own and the local time Japan's."
  (declare (indent 1))
  (let ((zone (make-symbol "zone")))
    `(let ((parley-test--codex-pids ,pids)
           (parley-codex-home (make-temp-file "parley-test-codex-" t))
           (,zone (getenv "TZ")))
       (unwind-protect
           (progn
             (set-time-zone-rule "JST-9")
             (parley-test--with-fixtures ,@body))
         (set-time-zone-rule ,zone)
         (delete-directory parley-codex-home t)))))

(defmacro parley-test--with-codex (pids &rest body)
  "Run BODY as `parley-test--with-codex-home' does, over a fixture tmux.
The tmux reports the panes of `parley-test--titles', which starts
as `parley-test--codex-titles', and reads it when it is asked, so
BODY changes a title by setting it there."
  (declare (indent 1))
  `(parley-test--with-codex-home ,pids
     (let ((parley-test--titles (copy-alist parley-test--codex-titles)))
       (cl-letf (((symbol-function 'parley--tmux-panes)
                  (lambda ()
                    (mapcar (lambda (pane)
                              (list (car pane) "codex:0.0" (cdr pane)))
                            parley-test--titles))))
         ,@body))))

(ert-deftest parley-test-finds-a-process-by-its-name ()
  "A process is found by the name /proc gives it, and by that name only.
This Emacs is the process, and its name is taken from
`process-attributes', which reads it out of `/proc/PID/stat' and
not out of the file the finder reads."
  (let ((name (alist-get 'comm (process-attributes (emacs-pid)))))
    (should (memq (emacs-pid) (parley--processes-named name)))
    (should-not (memq (emacs-pid) (parley--processes-named (concat name "x"))))
    (should-not (memq (emacs-pid)
                      (parley--processes-named (substring name 0 -1))))))

(defun parley-test--codex-sessions ()
  "Return the records `parley-sessions' lists for Codex."
  (seq-filter (lambda (session) (eq (plist-get session :vendor) 'codex))
              (parley-sessions)))

(ert-deftest parley-test-builds-a-codex-record-from-its-process-and-pane ()
  "A Codex TUI is listed after the Claude Code sessions, from what it left.
The pid, the pane and the working directory are the process's,
the status the word its pane's title opens with, the id the one
its rollout's file name ends in -- whole, where the title cuts it
short -- and the name what the operator called the thread.

Codex's daemon is named `codex' as well and carries the TUI's
pane, and the `codex exec' is in a pane whose title names a
thread with a rollout.  Standard input is all that leaves either
out."
  (parley-test--with-codex '(3100 3101 3102)
    (let ((rollout (parley-test--write-rollout parley-test--codex-id)))
      (parley-test--write-rollout parley-test--codex-other-id)
      (parley-test--write-index (cons parley-test--codex-id "Reply with pong"))
      (let ((sessions (parley-sessions)))
        (should (equal (mapcar (lambda (s) (plist-get s :pid)) sessions)
                       '(4079793 1334764 652261 3100)))
        (should (equal (car (last sessions))
                       (list :vendor 'codex
                             :pid 3100
                             :name "Reply with pong"
                             :status "Ready"
                             :cwd "/home/matus/dev/parley"
                             :session-id parley-test--codex-id
                             :pane "%70"
                             :transcript rollout)))
        ;; A row lists the word as the value it is read as, which is
        ;; what a Claude Code session's status is listed as too.
        (should (equal (plist-get (parley-session-fields (car (last sessions)))
                                  :status)
                       "idle"))
        (should (string-suffix-p
                 (concat "/sessions/2026/10/27/rollout-2026-10-27T05-00-00-"
                         parley-test--codex-id ".jsonl")
                 rollout))))))

(ert-deftest parley-test-a-codex-title-without-a-thread-id-gets-no-record ()
  "A TUI whose pane title carries no thread id is not listed.
That is a Codex whose `tui.terminal_title' leaves out `thread-id'.
The TUI beside it is listed, so the fixture is one that lists a
TUI when it can."
  (parley-test--with-codex '(3100 3103)
    (parley-test--write-rollout parley-test--codex-id)
    (should (equal (mapcar (lambda (s) (plist-get s :pid))
                           (parley-test--codex-sessions))
                   '(3100)))))

(ert-deftest parley-test-a-codex-thread-without-a-rollout-gets-no-record ()
  "A TUI on a thread with no rollout is not listed until it has one.
Codex writes the rollout when the thread is sent its first
message, and a thread nothing has been sent has nothing to read."
  (parley-test--with-codex '(3100 3104)
    (parley-test--write-rollout parley-test--codex-id)
    (should (equal (mapcar (lambda (s) (plist-get s :pid))
                           (parley-test--codex-sessions))
                   '(3100)))
    (parley-test--write-rollout parley-test--codex-unsent-id)
    (should (equal (mapcar (lambda (s) (plist-get s :pid))
                           (parley-test--codex-sessions))
                   '(3100 3104)))))

(ert-deftest parley-test-looks-for-a-rollout-only-on-its-local-day ()
  "A rollout is looked for under the day its id was created on, locally.
The fixture id was created on the 26th in UTC and the 27th in
Japan, where the tests run.  A rollout under the 26th, under the
28th or straight under `sessions' is not found, and one under the
27th is."
  (parley-test--with-codex '(3100)
    (dolist (path '("sessions/2026/10/26/rollout-2026-10-26T20-00-00-%s.jsonl"
                    "sessions/2026/10/28/rollout-2026-10-27T05-00-00-%s.jsonl"
                    "sessions/rollout-2026-10-27T05-00-00-%s.jsonl"))
      (parley-test--write-rollout parley-test--codex-id path))
    (should-not (parley-test--codex-sessions))
    (parley-test--write-rollout parley-test--codex-id)
    (should (equal (mapcar (lambda (s) (plist-get s :pid))
                           (parley-test--codex-sessions))
                   '(3100)))))

(ert-deftest parley-test-names-a-codex-thread-by-its-last-index-line ()
  "A thread's name is the one on the last index line with its id.
Codex appends a line on each rename, so an earlier line is a name
the thread had.  A thread no line names, and a home with no index
at all, leave the name nil."
  (parley-test--with-codex '(3100)
    (parley-test--write-rollout parley-test--codex-id)
    (should-not (plist-get (car (parley-test--codex-sessions)) :name))
    (parley-test--write-index
     (cons parley-test--codex-id "Reply with pong")
     (cons parley-test--codex-other-id "Review the diff")
     (cons parley-test--codex-id "Pong, renamed")
     (cons parley-test--codex-other-id "Review it again"))
    (should (equal (plist-get (car (parley-test--codex-sessions)) :name)
                   "Pong, renamed"))
    (parley-test--write-index
     (cons parley-test--codex-other-id "Review the diff"))
    (should-not (plist-get (car (parley-test--codex-sessions)) :name))))

(ert-deftest parley-test-asks-tmux-once-for-codex-titles-and-the-rows ()
  "A Codex title and every pane's location cost one tmux call together.
The `list-panes' that reads a TUI's title says where every pane
is as well, so the tags drawn from the list ask tmux nothing
more.  Without a Codex TUI on the machine, discovery asks tmux
nothing, which the Claude Code test of the one call already says."
  (parley-test--with-codex-home '(3100)
    (parley-test--write-rollout parley-test--codex-id)
    (let ((calls 0)
          (parley--pane-locations 'unasked))
      (cl-letf (((symbol-function 'call-process)
                 (lambda (&rest _)
                   (setq calls (1+ calls))
                   (insert "%61 orc-orc-b3743fe3:3.1\tparmenides\n"
                           "%70 codex:2.0\t"
                           (cdr (assoc "%70" parley-test--codex-titles))
                           "\n")
                   0)))
        (let ((sessions (parley-sessions)))
          (should (equal (mapcar #'parley-session-tag sessions)
                         (list (concat "orc-orc-b3743fe3:3.1 "
                                       "9a5a5635-26c3-4705-b06e-4dc108d75439")
                               "eb6ab7cd-21e6-434f-9bf6-f561b5852de2"
                               "7c1d0f9a-0000-4000-8000-000000000003"
                               (concat "codex:2.0 " parley-test--codex-id))))
          (should (equal calls 1)))))))


;;; What a session is doing

;; The status reader is pointed at a directory of its own, and the pid
;; in it is this Emacs, for the reason `parley-fixtures' gives.  The one
;; test about a process that is gone picks a pid /proc has nothing
;; under.

(defconst parley-test--session-id "0b1b9b7c-1111-4000-8000-000000000001"
  "The session the status fixtures are about.")

(defun parley-test--dead-pid ()
  "Return a pid no process on this machine has."
  (let ((pid 999999))
    (while (file-exists-p (format "/proc/%d" pid))
      (setq pid (1+ pid)))
    pid))

(defun parley-test--status (&optional pid)
  "Return what the reader says the fixture session is doing.
PID defaults to this Emacs, which is the process the fixtures are
written about."
  (parley-session-status (list :pid (or pid (emacs-pid))
                               :session-id parley-test--session-id)))

(ert-deftest parley-test-reads-the-statuses-a-session-reports ()
  "Each status a live session writes about itself reads as its own value.
Waiting is its own value and not a kind of idle: an idle session
will read what is typed at it next and a waiting one is going
nowhere until the operator answers it."
  (dolist (pair '(("busy" . working) ("waiting" . waiting) ("idle" . idle)
                  ("shell" . idle)))
    (parley-fixtures-with-sessions-directory
      (parley-fixtures-write-session-file
       (emacs-pid) parley-test--session-id (car pair))
      (should (eq (parley-test--status) (cdr pair))))))

(ert-deftest parley-test-a-status-the-reader-does-not-know-is-unknown ()
  "A status nobody here has a value for is unknown and never working."
  (dolist (status '("compacting" "busy " "BUSY" ""))
    (parley-fixtures-with-sessions-directory
      (parley-fixtures-write-session-file
       (emacs-pid) parley-test--session-id status)
      (should (eq (parley-test--status) 'unknown)))))

(ert-deftest parley-test-another-sessions-file-is-unknown ()
  "A file about another session says nothing about this one.
A pane is reused, and the session started in it next is another
conversation with the same pid in front of it."
  (parley-fixtures-with-sessions-directory
    (parley-fixtures-write-session-file
     (emacs-pid) "0b1b9b7c-2222-4000-8000-000000000002" "busy")
    (should (eq (parley-test--status) 'unknown))))

(ert-deftest parley-test-a-missing-file-is-unknown ()
  "A session with no file at all is unknown and not an error."
  (parley-fixtures-with-sessions-directory
    (should (eq (parley-test--status) 'unknown))))

(ert-deftest parley-test-a-reused-pid-is-unknown ()
  "A file whose `procStart' is not the running process's is unknown.
A pid is handed on, and /proc having something under it says only
that some process has it -- without this a session would read as
working for as long as whatever inherited its pid lives."
  (parley-fixtures-with-sessions-directory
    (parley-fixtures-write-session-file
     (emacs-pid) parley-test--session-id "busy" :proc-start "1613841")
    (should (eq (parley-test--status) 'unknown))))

(ert-deftest parley-test-a-session-whose-process-is-gone-is-unknown ()
  "A session that died leaves a file still saying what it was doing.
Nothing in the file says otherwise, so what says so is the pid:
/proc has nothing under it.  A file carrying no start time at all
is the same answer and not a match against the nothing /proc has
to say about a process that is not there."
  (parley-fixtures-with-sessions-directory
    (let ((pid (parley-test--dead-pid)))
      (parley-fixtures-write-session-file
       pid parley-test--session-id "busy" :proc-start "1613841")
      (should (eq (parley-test--status pid) 'unknown))
      (parley-fixtures-write-session-file
       pid parley-test--session-id "busy" :proc-start :null)
      (should (eq (parley-test--status pid) 'unknown)))))


;; A Codex session's status is its pane's title, read by the fixture
;; tmux of `parley-test--with-codex'.  Each test lists the session
;; under one title and asks again under another, so a reader that
;; answered from the record rather than the pane gets one of the two
;; wrong.

(defun parley-test--reads-a-codex-title (title word value)
  "Assert a Codex session whose pane says TITLE reads as VALUE.
TITLE has a %s for the thread id.  The record lists WORD as its
status, `parley--statuses' reads WORD as VALUE, and so does
`parley-session-status' while the pane says TITLE.  Under a
title saying another status it reads that one, which is the pane
being read when asked and not the record."
  (let ((other (if (eq value 'idle) "Working ⠦ %s" "Ready | %s")))
    (parley-test--with-codex '(3100)
      (parley-test--write-rollout parley-test--codex-id)
      (setf (alist-get "%70" parley-test--titles nil nil #'equal)
            (parley-test--codex-title title parley-test--codex-id))
      (let ((session (car (parley-test--codex-sessions))))
        (should (equal (plist-get session :status) word))
        (should (eq (cdr (assoc word parley--statuses)) value))
        (should (eq (parley-session-status session) value))
        (setf (alist-get "%70" parley-test--titles nil nil #'equal)
              (parley-test--codex-title other parley-test--codex-id))
        (should-not (eq (parley-session-status session) value))
        (setf (alist-get "%70" parley-test--titles nil nil #'equal)
              (parley-test--codex-title title parley-test--codex-id))
        (should (eq (parley-session-status session) value))))))

(ert-deftest parley-test-reads-a-ready-codex-title-as-idle ()
  "A Codex TUI that says `Ready' has finished and reads what is typed next."
  (parley-test--reads-a-codex-title "Ready | %s" "Ready" 'idle))

(ert-deftest parley-test-reads-a-working-codex-title-as-working ()
  "A Codex TUI that says `Working' is going."
  (parley-test--reads-a-codex-title "Working ⠦ %s" "Working" 'working))

(ert-deftest parley-test-reads-a-thinking-codex-title-as-working ()
  "A Codex TUI that says `Thinking' is going too, and not waiting."
  (parley-test--reads-a-codex-title "Thinking ⠴ %s" "Thinking" 'working))

(ert-deftest parley-test-reads-an-action-required-codex-title-as-waiting ()
  "A Codex TUI that says `Action Required' waits on the operator.
It said so while it held an approval prompt open, with `[ ! ]'
and `[ . ]' taking turns in front of the words, and either of
them reads the same."
  (parley-test--reads-a-codex-title
   "[ ! ] Action Required | %s" "Action Required" 'waiting)
  (parley-test--reads-a-codex-title
   "[ . ] Action Required | %s" "Action Required" 'waiting))

(ert-deftest parley-test-a-codex-title-on-another-thread-is-unknown ()
  "A title that has moved to another thread says nothing about this one.
Codex moves the title to the new thread on `/new' and `/resume',
and what it says there is that thread's status.  A title with no
id in it is unknown too, and so is a pane tmux no longer reports.
The thread's own id put back reads again, so the fixture is one
that reads a status when it can."
  (parley-test--with-codex '(3100)
    (parley-test--write-rollout parley-test--codex-id)
    (let ((session (car (parley-test--codex-sessions))))
      (dolist (title (list (parley-test--codex-title
                            "Working ⠦ %s" parley-test--codex-other-id)
                           "Working ⠦ parley"
                           ""))
        (setf (alist-get "%70" parley-test--titles nil nil #'equal) title)
        (should (eq (parley-session-status session) 'unknown)))
      (setf (alist-get "%70" parley-test--titles nil 'remove #'equal) nil)
      (should (eq (parley-session-status session) 'unknown))
      (push (cons "%70" (parley-test--codex-title
                         "Working ⠦ %s" parley-test--codex-id))
            parley-test--titles)
      (should (eq (parley-session-status session) 'working)))))


;;; Telling a repeated name apart

(ert-deftest parley-test-numbers-a-repeat-as-a-buffer-name-is ()
  "A repeated name is numbered the way Emacs makes a buffer name unique.
The first `foo' keeps its name, the second is `foo<2>' with no
space between, and a name that is itself `foo<2>' collides with
that and becomes `foo<2><2>' rather than being left bare.  The
last `foo' takes `<3>', the smallest number still free.

`generate-new-buffer-name' is asked as well as quoted: four
buffers made under the same names in the same order take the same
four names, so the rule is Emacs's and not one that agrees with
it on these four."
  (let ((names '("foo" "foo" "foo<2>" "foo"))
        (buffers nil)
        (emacs nil))
    (unwind-protect
        (setq emacs (mapcar (lambda (name)
                              (let ((buffer (generate-new-buffer name)))
                                (push buffer buffers)
                                (buffer-name buffer)))
                            names))
      (mapc #'kill-buffer buffers))
    (should (equal (parley-number-repeats names)
                   '("foo" "foo<2>" "foo<2><2>" "foo<3>")))
    (should (equal (parley-number-repeats names) emacs))))

(ert-deftest parley-test-numbers-a-repeat-behind-the-shortened-name ()
  "A shortening is handed the name and its suffix, and the suffix goes on after.
The label checked against the earlier ones is the whole of it,
shortened name and suffix together: `abd' shortened for `<2>' is
`a<2>', which the second `abc' already took, so it is `a<3>'.
A name no earlier label uses is never shortened.

The third `abc' starts from the `<2>' the second took and not
from the beginning again, which is what the calls show: it asks
for `<3>', finds `a<3>' taken, and takes `<4>', and is never
handed `<2>' a second time."
  (let ((calls nil))
    (should (equal (parley-number-repeats
                    '("abc" "abd" "abc" "abd" "abc")
                    (lambda (name suffix)
                      (push (list name suffix) calls)
                      (substring name 0 (- 4 (length suffix)))))
                   '("abc" "abd" "a<2>" "a<3>" "a<4>")))
    (should (equal (nreverse calls)
                   '(("abc" "<2>") ("abd" "<2>") ("abd" "<3>")
                     ("abc" "<3>") ("abc" "<4>"))))))


;;; Listing a session, and reading one

(ert-deftest parley-test-lists-waiting-first-then-idle-then-busy ()
  "Sessions are listed by what their status asks of the operator.
A waiting session is stopped until he answers it and leads; an
idle one merely reads him next and follows; a busy one needs
nothing from him and comes last.  A status neither the order nor
`parley--statuses' names sorts after every status they do, and so
does the nil `claude agents' reports for a session it knows no
status for.

The records are handed over in an order none of that would
produce, and two share a status: `sort' is stable, so those two
come out in the order discovery returned them in."
  (let ((sessions (list (list :pid 1 :status "busy")
                        (list :pid 2 :status "compacting")
                        (list :pid 3 :status "idle")
                        (list :pid 4 :status nil)
                        (list :pid 5 :status "waiting")
                        (list :pid 6 :status "busy"))))
    (cl-letf (((symbol-function 'parley-sessions) (lambda () sessions)))
      (should (equal (mapcar (lambda (session) (plist-get session :pid))
                             (parley-sessions-by-status))
                     '(5 3 1 6 2 4))))))

(ert-deftest parley-test-a-session-is-four-fields ()
  "A session is four fields: name, status, mark and window.
The window is the WINDOW.PANE of the session's pane, without the
tmux session in front of it, and the empty string for a session
with no pane and for one whose pane tmux does not report."
  (let ((parley--pane-locations parley-test--pane-locations))
    (should (equal (parley-session-fields
                    (list :name "orc-w1" :status "idle" :pane "%61"
                          :cwd "/srv/orc/trees/worker-1/orc"
                          :session-id "1111ffff-0001"))
                   (list :name "orc-w1" :status "idle" :mark ""
                         :window "3.1")))
    (should (equal (plist-get (parley-session-fields
                               (list :name "orc-w1" :status "idle"
                                     :pane "%999" :cwd "/srv/orc"
                                     :session-id "3333ffff-0003"))
                              :window)
                   ""))
    ;; A name and a status `claude agents' did not report still leave
    ;; four fields.
    (should (equal (parley-session-fields
                    (list :name nil :status nil :pane nil :cwd "/srv/matus"
                          :session-id "7c1d0f9a-0003"))
                   (list :name "unnamed" :status "unknown" :mark "[RO]"
                         :window "")))))

(ert-deftest parley-test-a-placeholder-stands-in-only-for-what-is-missing ()
  "The name placeholder and the read only mark each stand in for one field.
`parley-session-name' gives the placeholder for a record with no
name and the name for one with it, and `parley-session-mark' gives
the mark for a record with no pane and nothing for one with a
pane.  Every display of a session takes both from these two, so
this is what the switcher row and the header line both show."
  (should (equal (parley-session-name (list :name nil :pane "%61"))
                 parley-session-no-name))
  (should (equal (parley-session-name (list :pane nil))
                 parley-session-no-name))
  (should (equal (parley-session-name (list :name "orc-w1" :pane nil))
                 "orc-w1"))
  (should (equal (parley-session-mark (list :name "orc-w1" :pane nil))
                 parley-session-read-only-mark))
  (should (equal (parley-session-mark (list :name "orc-w1"))
                 parley-session-read-only-mark))
  (dolist (pane '("%61" "%999"))
    (should (null (parley-session-mark (list :name nil :pane pane))))))

(ert-deftest parley-test-marks-a-session-with-no-pane-read-only ()
  "A session with no pane is listed as one that cannot be typed into.
The mark is in the row before anything has been submitted, which
is the only point at which the operator can still pick another
session.

It is read from the pane and not from the kind: both sessions
here without a pane are reported interactive, and a session
started outside tmux is as unreachable as a background agent
dispatched from the agent view.

It is read from the pane and not from its location either: one
session here has a pane tmux reports nothing for, so its row has
no window to show, and `send-keys -t' still takes that pane."
  (let ((parley--pane-locations parley-test--pane-locations))
    (dolist (session (list (list :name "app-8e" :kind "interactive"
                                 :status "busy" :pane nil :cwd "/srv/app"
                                 :session-id "eb6ab7cd-0001")
                           (list :name nil :kind "interactive" :status nil
                                 :pane nil :cwd "/srv/matus"
                                 :session-id "7c1d0f9a-0003")))
      (let ((fields (parley-session-fields session)))
        (should (equal (plist-get session :kind) "interactive"))
        (should (equal (plist-get fields :mark) "[RO]"))
        (should (string-match-p "\\[RO\\]" (parley-session-row fields)))))
    ;; And a session with a pane carries no mark, so the row says
    ;; something about this session rather than about every session.
    (dolist (pane '("%61" "%238" "%999"))
      (let ((fields (parley-session-fields
                     (list :name "orc-w1" :kind "interactive" :status "idle"
                           :pane pane :cwd "/srv/orc"
                           :session-id "1111ffff-0001"))))
        (should (equal (plist-get fields :mark) ""))
        (should-not (string-match-p "\\[RO\\]"
                                    (parley-session-row fields)))))))

(ert-deftest parley-test-a-row-is-the-name-the-status-and-the-window ()
  "A row is three columns: the name, the status and the window.
The status carries the read only mark after it, and the window
is the WINDOW.PANE of the session's pane, empty for a session
with no pane and for one whose pane tmux does not report.

The rows are written out whole, so a column added anywhere, or
one dropped, is a row that differs.  And what the records carry
beyond those three is in no row: not the working directory, not
the tmux session the pane is in and not the session id."
  (let ((parley--pane-locations parley-test--pane-locations)
        (sessions (list (list :name "orc-w1" :status "idle" :pane "%61"
                              :cwd "/srv/orc/trees/worker-1/orc"
                              :session-id "1111ffff-0001")
                        (list :name "app-8e" :status "busy" :pane "%999"
                              :cwd (expand-file-name "dev/app" "~")
                              :session-id "eb6ab7cd-0002")
                        (list :name nil :status nil :pane nil
                              :cwd "/srv/matus"
                              :session-id "7c1d0f9a-0003"))))
    (should (equal (mapcar (lambda (session)
                             (parley-session-row
                              (parley-session-fields session)))
                           sessions)
                   (list (concat "orc-w1" (make-string 64 ?\s)
                                 "  idle" (make-string 8 ?\s) "  3.1")
                         (concat "app-8e" (make-string 64 ?\s)
                                 "  working" (make-string 5 ?\s) "  ")
                         (concat "unnamed" (make-string 63 ?\s)
                                 "  unknown [RO]  "))))
    (dolist (session sessions)
      (let ((row (parley-session-row (parley-session-fields session))))
        (dolist (absent (list (plist-get session :cwd)
                              (abbreviate-file-name (plist-get session :cwd))
                              "orc-orc-b3743fe3"
                              (plist-get session :session-id)))
          (should-not (string-search absent row)))))))

;; The offsets below are the columns themselves: the name is 70 wide
;; and the status 12, and two spaces stand between one column and the
;; next.  So a row begins its name at 0, its status at 72 and its
;; window at 86, and a test that reads a face at one of those is
;; reading the column the width puts there.

(defun parley-test--display-column (row string)
  "Return the display column ROW draws STRING at.
Measured the way the row is drawn and not by counting
characters: a glyph two columns wide is one character, so an
index into the string says nothing about where the operator sees
it."
  (string-width (substring row 0 (string-match-p (regexp-quote string) row))))

(ert-deftest parley-test-every-column-is-faced-apart ()
  "Each of the three columns of a row carries a face of its own.
The faces are on the row `parley-session-row' returns and not put
there by whatever draws it, so the `completing-read' fallback
shows what the sallet source shows.

A face runs the width of its column and not the length of the
value in it -- the padding after a short name is the name
column -- so a face a theme gives a background to colours a
column and not a ragged stripe down the list.  The two spaces
between one column and the next are no column's and carry
nothing.

The whole of each run is asserted and not its first character: a
face on the value alone passes an assertion made at the offset
the value starts at, which is the one place the two cannot
differ."
  (let ((parley--pane-locations parley-test--pane-locations))
    (let ((row (parley-session-row
                (parley-session-fields
                 (list :name "app-8e" :status "busy" :pane "%61"
                       :cwd "/srv/app" :session-id "eb6ab7cd-0001")))))
      (should (equal (get-text-property 0 'face row) 'parley-row-name))
      (should (equal (get-text-property 72 'face row)
                     'parley-row-status-working))
      (should (equal (get-text-property 86 'face row) 'parley-row-window))
      ;; Where each run ends: the name at 70 and the status at 84,
      ;; which is each column's own width and none of the gap after
      ;; it.  The window is last and runs to the end of the row.
      (should (equal (next-single-property-change 0 'face row) 70))
      (should (equal (next-single-property-change 70 'face row) 72))
      (should (equal (next-single-property-change 72 'face row) 84))
      (should (equal (next-single-property-change 84 'face row) 86))
      (should-not (next-single-property-change 86 'face row))
      (should (equal (substring row 86) "3.1"))
      (dolist (gap '(70 71 84 85))
        (should-not (get-text-property gap 'face row))))))

(ert-deftest parley-test-an-open-row-faces-its-name-column-and-nothing-else ()
  "A row drawn open has its whole name column in a face of its own.
The padding after a short name is the name column too, so the
face runs the whole seventy and not the length of the name.

The rest of the row is the rest of the row built from the same
fields and not drawn open, face for face: the status colours
carry the status, and the read only mark inside that column keeps
its own.  Every status value is drawn, with the mark and without,
so a face that leaked past the name into one of them is found."
  (dolist (status '("idle" "working" "waiting" "unknown"))
    (dolist (mark '("" "[RO]"))
      (let* ((fields (list :name "orc-b3" :status status :mark mark
                           :window "1.0"))
             (plain (parley-session-row fields))
             (open (parley-session-row fields t)))
        (should (equal (get-text-property 0 'face open) 'parley-row-name-open))
        (should (equal (next-single-property-change 0 'face open) 70))
        (should (equal (get-text-property 0 'face plain) 'parley-row-name))
        (should (equal (next-single-property-change 0 'face plain) 70))
        (should (equal-including-properties (substring open 70)
                                            (substring plain 70)))))))

(ert-deftest parley-test-a-status-is-shown-and-faced-by-its-value ()
  "The status column holds the value a status is read as, in its face.
A session that wrote `busy' is listed `working', the word the
transcript's header line shows for it, and a status parley does
not name -- or none at all -- is listed `unknown'.  The word and
the colour both follow from that value, so a row cannot keep its
colour and lose its word or the other way round.

`idle', `working' and `waiting' are the three the operator scans
a list for and no two of them look alike; `unknown' is a fourth
colour rather than one of theirs."
  (let ((parley--pane-locations parley-test--pane-locations))
    (let ((columns
           (mapcar (lambda (status)
                     (let ((row (parley-session-row
                                 (parley-session-fields
                                  (list :name "orc-w1" :status status
                                        :pane "%61" :cwd "/srv/orc"
                                        :session-id "1111ffff-0001")))))
                       (list (car (split-string (substring row 72 84)))
                             (get-text-property 72 'face row))))
                   '("idle" "busy" "waiting" "compacting" nil))))
      (should (equal columns '(("idle" parley-row-status-idle)
                               ("working" parley-row-status-working)
                               ("waiting" parley-row-status-waiting)
                               ("unknown" parley-row-status-other)
                               ("unknown" parley-row-status-other))))
      (should (equal (length (delete-dups (mapcar #'cadr columns))) 4)))))

(ert-deftest parley-test-the-name-column-is-seventy-wide ()
  "Every name puts the status where a seventy-column name does.
Seventy is what the name is padded to, and what a wider one is
cut to, so the status after it lines up down the list whatever
the sessions are called.

A name wider than seventy columns is drawn as its first
sixty-nine and an ellipsis: a background agent is named after its
prompt, and a name drawn whole would push its row's status out
of line with every other row's.

Seventy columns as they are drawn, and not seventy characters:
the name of a session working in a Japanese or Chinese tree is
drawn two columns to the glyph, and a column counted in
characters would put that row's status past every other row's.
Cut, such a name is the glyphs that fit, a space where half a
glyph would have been, and then the ellipsis: the ellipsis is the
last display column of the name on every row it is drawn on, the
space in the name's face like the rest of the column."
  (cl-flet ((row (name)
              (parley-session-row
               (list :name name :status "idle" :mark "" :window "3.1"))))
    (let ((short (row "orc-w1"))
          (seventy (row (make-string 70 ?n)))
          (wide (row "追跡"))
          (long (row (concat (make-string 69 ?n) "tail")))
          (long-wide (row (make-string 40 ?追))))
      (dolist (row (list short seventy wide long long-wide))
        (should (= (parley-test--display-column row "idle") 72))
        (should (equal (get-text-property (string-match-p "idle" row) 'face row)
                       'parley-row-status-idle)))
      ;; Four display columns of name and two characters of it, so
      ;; the row a character count lines up is the row it lines up
      ;; wrong: its status would start two columns late.
      (should (= (string-width "追跡") 4))
      ;; A name of exactly seventy is not cut.
      (should (string-prefix-p (concat (make-string 70 ?n) "  idle") seventy))
      ;; A wider one is cut to seventy with an ellipsis as the last,
      ;; and the ellipsis is the name column's and is faced like it.
      (should (string-prefix-p (concat (make-string 69 ?n) "…  idle") long))
      (should-not (string-search "tail" long))
      (should (equal (get-text-property 69 'face long) 'parley-row-name))
      (should (string-prefix-p (concat (make-string 34 ?追) " …  idle")
                               long-wide))
      (dolist (row (list long long-wide))
        (should (= (parley-test--display-column row "…") 69))
        (should (equal (get-text-property 0 'face row) 'parley-row-name))
        (should (= (next-single-property-change 0 'face row)
                   (1+ (string-match-p "…" row))))))))

(ert-deftest parley-test-a-status-never-runs-past-its-column ()
  "A status of any length leaves the window after it in line.
A status of any length at all is what `claude agents' may report
tomorrow, and the one thing it may not do is carry the window out
of line on that row.  It is listed as the value it is read as,
`unknown', which fits the status column with the read only mark
beside it, so the status is never cut."
  (let ((row (parley-session-row
              (parley-session-fields
               (list :name "orc-w1" :status "awaiting-approval" :pane nil
                     :cwd "/srv/go/orc" :session-id "9a5a5635-0005")))))
    (should (equal (substring row 72 84) "unknown [RO]"))
    (should (= (length row) 86))))

(ert-deftest parley-test-the-read-only-mark-shares-the-status-column ()
  "The mark is drawn after the status, in the status column.
No column is kept for it: one would be blank on every session
that has a pane.  `waiting [RO]' is the longest the two come to
together and is what twelve characters leave room for, so the
window begins at the same offset marked or not."
  (let ((marked (parley-session-row
                 (list :name "orc-w1" :status "waiting" :mark "[RO]"
                       :window "3.1")))
        (plain (parley-session-row
                (list :name "orc-w1" :status "waiting" :mark ""
                      :window "3.1"))))
    (should (equal (substring marked 72 84) "waiting [RO]"))
    (should (equal (get-text-property 80 'face marked) 'parley-row-read-only))
    ;; The space between the two is the status column's own, so
    ;; nothing inside the column is left in the default face.
    (should (equal (next-single-property-change 72 'face marked) 80))
    (should (equal (next-single-property-change 80 'face marked) 84))
    (should (equal (substring marked 86) "3.1"))
    (should (equal (substring plain 86) "3.1"))
    (should-not (string-match-p "\\[RO\\]" plain))))

(ert-deftest parley-test-the-placeholders-are-faced-like-a-value ()
  "A session reported with no name and no status is coloured too.
Its `unnamed' and `unknown' stand in the same columns as any
other session's name and status and carry the same faces: a row
drawn in the default face is the row the operator cannot pick out
of a dozen, and the session nothing is known about is not the one
to hide."
  (let ((row (parley-session-row
              (parley-session-fields
               (list :name nil :status nil :pane nil :cwd "/srv/matus"
                     :session-id "7c1d0f9a-0003")))))
    (should (string-prefix-p "unnamed" row))
    (should (equal (get-text-property 0 'face row) 'parley-row-name))
    (should (equal (substring row 72 84) "unknown [RO]"))
    (should (equal (get-text-property 72 'face row)
                   'parley-row-status-other))
    (should (equal (get-text-property 80 'face row)
                   'parley-row-read-only))))

(ert-deftest parley-test-two-sessions-drawing-one-row-are-two-candidates ()
  "Two sessions that draw one row are two candidates, each its own.
A row is resolved back to its record by the string itself, so two
records offered under one row would both resolve to the first of
them and the operator would land in the other one's conversation.

`claude agents' really can report two such sessions.  One
suspended in a pane and another started there share a name, a
status and a window; so do two in panes of two tmux sessions at
the same window and pane index, the tmux session being no column
of the row.  Two background agents named after one prompt share a
name and a status and have no pane.  Each pair here is offered as
two candidates, the second being the row followed directly by
`<2>', and picking either returns that session's own record and
not the other's."
  (let ((parley--pane-locations '(("%61" . "orc-orc-b3743fe3:3.1")
                                  ("%72" . "home:3.1"))))
    (dolist (pair (list (list (list :pid 11 :name "orc-w1" :status "idle"
                                    :cwd "/srv/orc" :pane "%61"
                                    :session-id "11111111-0001")
                              (list :pid 12 :name "orc-w1" :status "idle"
                                    :cwd "/srv/orc" :pane "%61"
                                    :session-id "11111111-0002"))
                        (list (list :pid 13 :name "orc-w1" :status "idle"
                                    :cwd "/srv/orc" :pane "%61"
                                    :session-id "11111111-0003")
                              (list :pid 14 :name "orc-w1" :status "idle"
                                    :cwd "/srv/home" :pane "%72"
                                    :session-id "11111111-0004"))
                        (list (list :pid 15 :name "fix the tests" :status "busy"
                                    :cwd "/srv/orc" :pane nil
                                    :session-id "11111111-0005")
                              (list :pid 16 :name "fix the tests" :status "busy"
                                    :cwd "/srv/orc" :pane nil
                                    :session-id "11111111-0006"))))
      (should (equal (parley-session-row (parley-session-fields (car pair)))
                     (parley-session-row (parley-session-fields (cadr pair)))))
      (let ((offered nil))
        (cl-letf (((symbol-function 'parley-sessions) (lambda () (copy-sequence pair)))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt collection &rest _)
                     (setq offered (all-completions "" collection))
                     (car offered))))
          (parley-read-session))
        (should (= (length (delete-dups (copy-sequence offered))) 2))
        (should (equal (cadr offered) (concat (car offered) "<2>")))
        (dolist (picked (list 0 1))
          (cl-letf (((symbol-function 'parley-sessions) (lambda () (copy-sequence pair)))
                    ((symbol-function 'completing-read)
                     (lambda (&rest _) (nth picked offered))))
            (should (eq (parley-read-session) (nth picked pair)))))))))

(ert-deftest parley-test-reading-with-nothing-running-says-so ()
  "Reading a session when none is running says so instead of asking.
The minibuffer is never reached: an empty prompt the operator can
only abort tells him nothing about why it is empty."
  (let ((asked nil))
    (cl-letf (((symbol-function 'parley-sessions) (lambda () nil))
              ((symbol-function 'completing-read)
               (lambda (&rest _) (setq asked t) "")))
      (should-error (parley-read-session) :type 'user-error)
      (should-not asked))))

(provide 'parley-test)
;;; parley-test.el ends here
