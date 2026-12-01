;;; parley-transcript-test.el --- Tests for parley-transcript -*- lexical-binding: t -*-

;;; Commentary:

;; What is worth testing here is not the elisp, which is short, but
;; the pipeline and the render pass: whether jq really drops the
;; payloads, whether a line appended after the history has arrived
;; really shows up, whether killing the buffer really takes `tail' and
;; `jq' with it, and whether the faces the renderer inserts are still
;; on the text once font lock has been over it.  None of those can be
;; established by reading the code, so every test below but one runs
;; the real `parley-transcript' over a real temporary transcript and
;; looks at what came out.
;;
;; Those tests need `jq' on PATH and are skipped without it.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'parley-transcript)
(require 'parley-fixtures
         (expand-file-name "parley-fixtures"
                           (file-name-directory (macroexp-file-name))))


;;; The transcript a session writes

;; A string every payload in the fixture carries and no projected
;; object may: a tool call's input, a tool result, its top-level
;; `toolUseResult' twin, an assistant's thinking and the transcript's
;; non-message lines.  Finding it in the buffer means something that
;; should have stayed in the pipe reached Emacs.
(defconst parley-transcript-test--payload "PAYLOAD-MUST-NOT-REACH-EMACS")

;; Nine lines in the shapes a Claude Code transcript really holds: a
;; user turn whose content is a bare string, an assistant turn that
;; spoke and then made two tool calls, the `tool_result' turn that came
;; back, an assistant turn that was only thinking, a `system' line, a
;; `summary' line, an assistant turn whose text spans two lines, a user
;; turn with no content at all, and an assistant turn with markdown in
;; it.
(defconst parley-transcript-test--lines
  '("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"what is here\"}}"
    "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Let me look.\"},{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Bash\",\"input\":{\"command\":\"ls PAYLOAD-MUST-NOT-REACH-EMACS\"}},{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"Read\",\"input\":{\"file_path\":\"/PAYLOAD-MUST-NOT-REACH-EMACS\"}}]}}"
    "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"PAYLOAD-MUST-NOT-REACH-EMACS\"}]},\"toolUseResult\":{\"stdout\":\"PAYLOAD-MUST-NOT-REACH-EMACS\"}}"
    "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"PAYLOAD-MUST-NOT-REACH-EMACS\"}]}}"
    "{\"type\":\"system\",\"content\":\"PAYLOAD-MUST-NOT-REACH-EMACS\",\"level\":\"info\"}"
    "{\"type\":\"summary\",\"summary\":\"PAYLOAD-MUST-NOT-REACH-EMACS\"}"
    "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"first line\\nsecond line\"}]}}"
    "{\"type\":\"user\",\"message\":{\"role\":\"user\"}}"
    "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"**done** now\"}]}}")
  "The transcript the tests project, one JSONL line per element.")

(defun parley-transcript-test--tool-turn (count)
  "Return a transcript line for an assistant turn that made COUNT tool calls.
It says nothing besides the calls, which is the shape an agent
working produces: the run is what the renderer has to join, and
the payload in every call is what must not come with it."
  (format "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[%s]}}"
          (mapconcat
           (lambda (n)
             (format (concat "{\"type\":\"tool_use\",\"id\":\"toolu_%d\","
                             "\"name\":\"Bash\",\"input\":{\"command\":\"echo %s\"}}")
                     n parley-transcript-test--payload))
           (number-sequence 1 count) ",")))

(defun parley-transcript-test--text-turn (text)
  "Return a transcript line for an assistant turn that said TEXT.
TEXT is encoded on the way in, so a message with the newlines of
a table or a fence in it is written here as itself."
  (format (concat "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\","
                  "\"content\":[{\"type\":\"text\",\"text\":%s}]}}")
          (json-serialize text)))

(defun parley-transcript-test--user-turn (text)
  "Return a transcript line for a user turn that said TEXT."
  (format (concat "{\"type\":\"user\",\"message\":"
                  "{\"role\":\"user\",\"content\":\"%s\"}}")
          text))

(defun parley-transcript-test--command-turn (name args)
  "Return a transcript line for the turn the slash command NAME with ARGS writes.
Three tags and not one, and the name twice over: the harness
writes it again without its slash in `<command-message>'.  ARGS
is empty under a command the operator gave none, which is what
`/plugin' is.  Nothing here carries `isMeta', because the
transcript marks none of this."
  (parley-transcript-test--user-turn
   (format (concat "<command-message>%s</command-message>\\n"
                   "<command-name>%s</command-name>\\n"
                   "<command-args>%s</command-args>")
           (string-remove-prefix "/" name) name args)))

(defun parley-transcript-test--local-output (text)
  "Return a transcript line for a local command printing TEXT at the terminal.
Under the operator's role and unmarked, as the harness writes it."
  (parley-transcript-test--user-turn
   (concat "<local-command-stdout>" text "</local-command-stdout>")))

(defun parley-transcript-test--paste (body &optional id)
  "Return the block Claude Code writes to its transcript for a paste of BODY.
A blank line, the opening tag on a line of its own, BODY, and the
closing tag carrying the same ID on a line of its own -- byte for
byte what a session on this machine wrote.  A prompt the operator
typed on after the paste has a blank line under the block too,
which is the caller's to add.  ID is `c192' by default."
  (let ((id (or id "c192")))
    (concat "\n\n<pasted_content id=\"" id "\">\n" body
            "\n</pasted_content id=\"" id "\">\n")))

(defun parley-transcript-test--prompt (text)
  "Return a transcript line for a user turn that said TEXT.
TEXT is encoded on the way in, which the tags of a paste need:
their quotes would end the JSON string they stand in."
  (format (concat "{\"type\":\"user\",\"message\":"
                  "{\"role\":\"user\",\"content\":%s}}")
          (json-serialize text)))

(defun parley-transcript-test--meta-turn (text)
  "Return a transcript line for an injected turn carrying TEXT.
A harness injection reaches a transcript under the operator's
role and with `isMeta' on it, which is the mark the transcript
puts on what he did not type."
  (format (concat "{\"type\":\"user\",\"isMeta\":true,\"message\":"
                  "{\"role\":\"user\",\"content\":%s}}")
          (json-serialize text)))

(defun parley-transcript-test--bash-input (command)
  "Return a transcript line for the `!' command the operator typed as COMMAND.
COMMAND is what followed the `!', its space included, which is
what the harness keeps.  Unmarked and under his role, the tag at
the first character, as a session on this machine wrote it."
  (parley-transcript-test--prompt
   (concat "<bash-input>" command "</bash-input>")))

(defun parley-transcript-test--bash-output (stdout stderr)
  "Return a transcript line for a `!' command that printed STDOUT and STDERR.
Both streams in their tags, nothing between the two and both
there even when one is empty, unmarked and under the operator's
role -- the shape a session on this machine wrote."
  (parley-transcript-test--prompt
   (concat "<bash-stdout>" stdout "</bash-stdout><bash-stderr>" stderr
           "</bash-stderr>")))

(defconst parley-transcript-test--skill-body
  "You are a lazy senior developer, and laziness is the whole of the law."
  "A line of the instructions a skill load carries into a transcript.
The buffer shows no line of them, and finding this one in it
means a skill body reached the conversation.")

(defun parley-transcript-test--skill-load (directory heading)
  "Return the text a skill read from DIRECTORY injects, under HEADING.
HEADING is nil for a skill whose body opens with none, which is
what `unslop', `ponytail-review' and `ponytail-audit' do."
  (concat "Base directory for this skill: " directory "\n\n"
          (if heading (concat "# " heading "\n\n") "")
          parley-transcript-test--skill-body "\n"))

(defun parley-transcript-test--notification-text (summary &optional id)
  "Return the text a task notification carrying SUMMARY arrives as.
Six lines of XML as the harness writes them -- a task id, a
tool-use id, the path the output was left at, a status and the
summary -- of which only the summary is the operator's to act on.
SUMMARY is nil for a notification carrying none, which is what a
`<fork-source>' notice is.  ID is the task's, a shell's by default."
  (let ((id (or id "b6v36vu3p")))
    (concat "<task-notification>\n"
            "<task-id>" id "</task-id>\n"
            "<tool-use-id>toolu_013evn7VG22QBizmAxQKcKfk</tool-use-id>\n"
            "<output-file>/tmp/claude-1000/-home-x-dev-orc/ef8159c3/tasks/"
            id ".output</output-file>\n"
            "<status>completed</status>\n"
            (if summary (concat "<summary>" summary "</summary>\n") "")
            "</task-notification>")))

(defun parley-transcript-test--notification (summary &optional id)
  "Return a transcript line for a task notification carrying SUMMARY.
Under the operator's role and unmarked, as the harness writes it:
it is an injection carrying no `isMeta', which is why the render
pass has to know the tag.  ID is the task's, as
`parley-transcript-test--notification-text' takes it."
  (format (concat "{\"type\":\"user\",\"message\":"
                  "{\"role\":\"user\",\"content\":%s}}")
          (json-serialize
           (parley-transcript-test--notification-text summary id))))

(defconst parley-transcript-test--compaction-opening
  (concat "This session is being continued from a previous conversation"
          " that ran out of context.")
  "The sentence every compaction summary opens with.")

(defconst parley-transcript-test--compaction-body
  "Primary Request and Intent: the operator asked for the tables to line up."
  "A line of what a compaction summary carries, which the buffer shows nowhere.")

(defun parley-transcript-test--compaction ()
  "Return the transcript line a session compacting writes its summary as.
Under the operator's role, carrying `isCompactSummary' and no
`isMeta', its text opening with the sentence every summary opens
with -- the shape a session on this machine wrote."
  (format (concat "{\"type\":\"user\",\"message\":{\"role\":\"user\","
                  "\"content\":%s},\"isVisibleInTranscriptOnly\":true,"
                  "\"isCompactSummary\":true}")
          (json-serialize
           (concat parley-transcript-test--compaction-opening
                   " The summary below covers the earlier portion of the"
                   " conversation.\n\nSummary:\n1. "
                   parley-transcript-test--compaction-body "\n"))))

(defun parley-transcript-test--enqueued (text)
  "Return the transcript line the harness queues the notification TEXT on.
It writes one for every notification the moment the task ends,
before the notification is delivered as a turn or absorbed into
one."
  (format (concat "{\"type\":\"queue-operation\",\"operation\":\"enqueue\","
                  "\"sessionId\":\"ef8159c3\",\"content\":%s}")
          (json-serialize text)))

(defun parley-transcript-test--absorbed (text)
  "Return the transcript line a turn absorbing the notification TEXT writes.
A notification that arrives while the agent is mid-turn reaches
it as this attachment, and never as a `user' turn of its own."
  (format (concat "{\"type\":\"attachment\",\"attachment\":"
                  "{\"type\":\"queued_command\",\"prompt\":%s,"
                  "\"commandMode\":\"task-notification\"}}")
          (json-serialize text)))

;; A message between two sessions, in the shapes a session on this
;; machine wrote.  Everything the harness writes around the message --
;; the socket it came over, the wrapper, the line over the wrapper and
;; the copy beside a send -- is something the buffer shows none of.

(defconst parley-transcript-test--sender "foreman /home/x/dev/orc"
  "The name a session sending a message goes by: its own, then its directory.")

(defconst parley-transcript-test--peer-opening
  "Another Claude session sent a message:"
  "The line the harness writes over a message it delivers to an idle session.")

(defun parley-transcript-test--peer-origin (body &optional name)
  "Return the `origin' a message saying BODY reaches its receiver under.
From NAME, or `parley-transcript-test--sender' without one, over
its socket, with the fields the harness writes beside the ones
parley reads."
  `((kind . "peer") (from . "uds:/run/user/1000/cc-socks/8381.sock")
    (verifiedPeerPid . 8381)
    (name . ,(or name parley-transcript-test--sender))
    (fromMode . "prompting") (body . ,body) (verifiedLocal . t)))

(defun parley-transcript-test--handback-origin (body &optional type)
  "Return the `origin' a subagent's report BODY reaches its session under.
A peer origin, carrying `handback' and the subagent's id where a
session's socket would stand.  TYPE is the subagent's type, which
a hand-back from a typed subagent carries as its `name'; without
TYPE the origin has no `name' at all."
  `((kind . "peer") (from . "aeb877616de729bfb")
    (senderTaskId . "aeb877616de729bfb")
    ,@(and type `((name . ,type)))
    (body . ,body) (handback . t) (handbackReportText . ,body)))

(defconst parley-transcript-test--copy-sender "worker-3 /home/x/dev/orc/trees"
  "The sender a fixture's wrapper names, which is not the origin's `name'.
The harness writes the origin's `name' into the wrapper, and a
fixture doing the same could not tell which of the two the line
heading a message was read from.")

(defun parley-transcript-test--wrapped (body)
  "Return BODY in the wrapper the harness puts around a message it delivers.
The wrapper names `parley-transcript-test--copy-sender' as the
session that sent it."
  (concat "<cross-session-message from=\"uds:/run/user/1000/cc-socks/8381.sock\""
          " from-name=\"" parley-transcript-test--copy-sender
          "\" from-mode=\"prompting\">\n" body "\n</cross-session-message>"))

(defconst parley-transcript-test--copy-line
  "The record's own copy, which the buffer never shows."
  "The line a fixture's wrapper carries above the message.
The harness writes the message into the wrapper as the origin's
`body' holds it, and a fixture doing the same could not tell
which of the two reached the buffer.")

(defun parley-transcript-test--copy (body)
  "Return the wrapper a fixture delivers BODY in, holding more than BODY.
`parley-transcript-test--copy-line' and then BODY, so a buffer
showing the wrapper's message shows a line the origin's lacks."
  (parley-transcript-test--wrapped
   (concat parley-transcript-test--copy-line "\n" body)))

(defun parley-transcript-test--delivered (origin text)
  "Return the `user' record a message under ORIGIN is delivered in while idle.
Marked `isMeta', and its text is TEXT: the whole of what the
harness writes around the message, which is not what the buffer
shows."
  (json-serialize
   `((type . "user") (isMeta . t) (origin . ,origin)
     (message . ((role . "user") (content . ,text))))))

(defun parley-transcript-test--received (body)
  "Return the `user' record a message saying BODY reaches an idle session in.
The line over the wrapper, the wrapper, and the paragraph under
it telling the agent how far to trust a peer."
  (parley-transcript-test--delivered
   (parley-transcript-test--peer-origin body)
   (concat parley-transcript-test--peer-opening "\n"
           (parley-transcript-test--copy body)
           "\n\nThis came from another Claude session -- not typed by your"
           " user.")))

(defun parley-transcript-test--queued (origin text)
  "Return the attachment a turn absorbs the message under ORIGIN as.
A message that arrives mid-turn reaches the session as this, and
never as a `user' record of its own.  TEXT is its prompt."
  (json-serialize
   `((type . "attachment")
     (attachment . ((type . "queued_command") (prompt . ,text)
                    (commandMode . "prompt") (origin . ,origin))))))

(defun parley-transcript-test--received-mid-turn (body)
  "Return the attachment a message saying BODY reaches a working session in."
  (parley-transcript-test--queued (parley-transcript-test--peer-origin body)
                                  (parley-transcript-test--copy body)))

(defun parley-transcript-test--send (kind to message)
  "Return the assistant record of a `SendMessage' call sending MESSAGE to TO.
KIND is the `recipient_kind' the harness resolves TO to: `name'
for another session and `agent' for one of the session's own
subagents.  The `content' beside the message is the cut copy of
it the harness writes, and is the payload here, so a copy that
reached Emacs is one a test can find."
  (json-serialize
   `((type . "assistant")
     (message
      . ((role . "assistant")
         (content . [((type . "tool_use") (id . "toolu_01")
                      (name . "SendMessage")
                      (input . ((to . ,to) (message . ,message)
                                (type . "message") (recipient . ,to)
                                (recipient_kind . ,kind)
                                (content . ,parley-transcript-test--payload))))]))))))

(defun parley-transcript-test--result-turn (content)
  "Return a transcript line for the `tool_result' turn answering in CONTENT.
CONTENT is a string, or a list of the text blocks an answer in
parts is -- the first is how a shell's launch comes back and the
second how a subagent's does."
  (format (concat "{\"type\":\"user\",\"message\":{\"role\":\"user\","
                  "\"content\":[{\"tool_use_id\":\"toolu_1\","
                  "\"type\":\"tool_result\",\"content\":%s}]}}")
          (json-serialize
           (if (stringp content)
               content
             (vconcat (mapcar (lambda (text) `((type . "text") (text . ,text)))
                              content))))))

(defconst parley-transcript-test--shell-launches
  '("Command running in background with ID: %s. Output is being written to: %s. You will be notified when it completes."
    "Command did not complete within its 120s timeout and was moved to the background (ID: %s). Output is being written to: %s. You will be notified when it completes."
    "Command was manually backgrounded by user with ID: %s. Output is being written to: %s.")
  "The three ways the harness words a shell going to the background.
Run there from the start, moved there at a timeout, and moved
there by the operator.  Each takes the id and the output path.")

(defun parley-transcript-test--shell-launch (id &optional wording)
  "Return a transcript line for a background shell ID launched in WORDING.
WORDING is one of `parley-transcript-test--shell-launches', the
first by default.  The output path carries the payload, so a
result that reached Emacs is one a test can find."
  (parley-transcript-test--result-turn
   (format (or wording (car parley-transcript-test--shell-launches))
           id
           (format "/tmp/claude-1000/%s/tasks/%s.output"
                   parley-transcript-test--payload id))))

(defun parley-transcript-test--agent-launch (id)
  "Return a transcript line for a subagent ID launched in the background.
In parts, as the harness writes it, the id on a line of its own
under the one saying the launch worked."
  (parley-transcript-test--result-turn
   (list (concat "Async agent launched successfully. (This tool result is"
                 " internal metadata.)\n"
                 "agentId: " id " (internal ID - do not mention to user.)\n"
                 "The agent is working in the background.\n"
                 "output_file: /tmp/claude-1000/"
                 parley-transcript-test--payload "/tasks/" id ".output"))))

(defconst parley-transcript-test--caveat
  (concat "<local-command-caveat>Caveat: The messages below were generated"
          " by the user while running local commands."
          "</local-command-caveat>")
  "The injection a local command prepends, which the buffer shows nowhere.")

;; What the nine lines above render to, blank lines dropped.  The tool
;; result, the thinking, the two non-message lines and the empty turn
;; contribute nothing at all; what the operator said is quoted; the two
;; tool calls are one line, and it stands where the run happened rather
;; than inside the turn that started it.
(defconst parley-transcript-test--rendered
  '("❯ what is here"
    "Let me look."
    "● 2 tool calls"
    "first line"
    "second line"
    "**done** now")
  "The conversation `parley-transcript-test--lines' must render to.")

;; A Codex rollout, in the shapes codex-cli 0.162.1 wrote them on this
;; machine.  Every line carries the envelope Codex writes, a timestamp
;; and a type around a payload, and a line the buffer shows nothing of
;; carries the payload string, so one that reached Emacs is one a test
;; can find.

(defun parley-transcript-test--codex-line (type payload)
  "Return a rollout line of TYPE around PAYLOAD, an alist."
  (json-serialize `((timestamp . "2026-11-02T13:47:38.600Z")
                    (type . ,type)
                    (payload . ,payload))))

(defun parley-transcript-test--codex-message (role &rest texts)
  "Return a rollout line for a message from ROLE in parts saying TEXTS.
ROLE is `user', `assistant' or `developer', as Codex spells them,
and each of TEXTS is one content part, of the type Codex writes
for ROLE.  An injection of Codex's own context comes in two parts
as often as in one."
  (parley-transcript-test--codex-line
   "response_item"
   `((type . "message")
     (role . ,role)
     (content . ,(vconcat
                  (mapcar (lambda (text)
                            `((type . ,(if (equal role "assistant")
                                           "output_text"
                                         "input_text"))
                              (text . ,text)))
                          texts))))))

(defconst parley-transcript-test--codex-calls
  '("custom_tool_call" "function_call" "local_shell_call" "web_search_call"
    "tool_search_call" "image_generation_call")
  "The six call items the codex binary lists, each of them one tool call.")

(defun parley-transcript-test--codex-call (type)
  "Return a rollout line for a call item of TYPE.
Its input is the payload, which is what must not come with it."
  (parley-transcript-test--codex-line
   "response_item"
   `((type . ,type) (status . "completed") (call_id . "call_1")
     (name . "exec") (input . ,parley-transcript-test--payload))))

(defun parley-transcript-test--codex-output ()
  "Return a rollout line for what a custom tool call sent back."
  (parley-transcript-test--codex-line
   "response_item"
   `((type . "custom_tool_call_output") (call_id . "call_1")
     (output . ,parley-transcript-test--payload))))

(defun parley-transcript-test--codex-completed (role text)
  "Return the `event_msg' line repeating the message ROLE said as TEXT.
Codex writes one of type `item_completed' for every user and
assistant message beside the `response_item' that is the message,
so a rollout holds each turn twice."
  (parley-transcript-test--codex-line
   "event_msg"
   `((type . "item_completed")
     (thread_id . "01a19c83-f4da-7763-b88e-73235e9f28bb")
     (item . ((type . ,(if (equal role "user") "UserMessage" "AgentMessage"))
              (id . "01a19c83-fee3-79f1-bef3-1ca9dac1261a")
              (content . [((type . ,(if (equal role "user") "text" "Text"))
                           (text . ,text))]))))))

(defconst parley-transcript-test--codex-tags
  '("<environment_context>" "<recommended_plugins>" "# AGENTS.md instructions")
  "What each user message carrying Codex's injected context opens with.")

(defun parley-transcript-test--codex-injection (tag)
  "Return the text of a user message Codex injects, opening with TAG."
  (concat tag "\n  <cwd>/home/x/" parley-transcript-test--payload "</cwd>\n"))


;;; Driving a real buffer

(defun parley-transcript-test--write (file lines)
  "Append LINES to FILE, each as its own line."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (mapconcat (lambda (line) (concat line "\n")) lines "")
                  nil file :append :silent)))

(defun parley-transcript-test--wait (predicate)
  "Wait up to ten seconds for PREDICATE to return non-nil.
Return what it last returned, so a caller can `should' it.
`accept-process-output' with no process is the wait, so the
pipeline's output is read while the test blocks."
  (let ((deadline (+ (float-time) 10))
        (result nil))
    (while (and (not (setq result (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    result))

(defun parley-transcript-test--shown (buffer)
  "Return the non-blank lines BUFFER shows."
  (split-string (with-current-buffer buffer
                  (buffer-substring-no-properties (point-min) (point-max)))
                "\n" t))

(defun parley-transcript-test--runs (buffer)
  "Return the lines of BUFFER a run of tool calls collapsed to."
  (seq-filter (lambda (line) (string-match-p "tool calls?\\'" line))
              (parley-transcript-test--shown buffer)))

(defun parley-transcript-test--settled (buffer)
  "Wait for the whole projected history to have rendered in BUFFER."
  (parley-transcript-test--wait
   (lambda () (equal (parley-transcript-test--shown buffer)
                     parley-transcript-test--rendered))))

(defun parley-transcript-test--commands (predicate)
  "Return the command line of every live process PREDICATE accepts.
PREDICATE is called with the attribute alist of each process.
`process-attributes' rather than a `pgrep' subprocess, which
would have the pattern it is looking for in the command line of
the shell that ran it and find itself."
  (delq nil (mapcar (lambda (pid)
                      (let ((attributes (process-attributes pid)))
                        (and (funcall predicate attributes)
                             (alist-get 'args attributes))))
                    (list-system-processes))))

(defun parley-transcript-test--group (pgid)
  "Return the command line of every live process in process group PGID."
  (parley-transcript-test--commands
   (lambda (attributes) (eq (alist-get 'pgrp attributes) pgid))))

(defun parley-transcript-test--naming (file)
  "Return the command line of every live process whose own names FILE.
This is the check the process group cannot make: a `tail' that
left the group -- and so escaped the signal that killing the
buffer sends it -- still has the transcript in its command line."
  (parley-transcript-test--commands
   (lambda (attributes)
     (let ((args (alist-get 'args attributes)))
       (and args (string-search file args))))))

(defun parley-transcript-test--running (pgid program)
  "Return the command of PROGRAM in process group PGID, nil if it has none.
Matched on the head of the command line, so the shell whose -c
argument merely mentions `tail' is not mistaken for it."
  (seq-find (lambda (command) (string-prefix-p (concat program " ") command))
            (parley-transcript-test--group pgid)))

(defun parley-transcript-test--session (name lines)
  "Return a Claude Code record called NAME over a fresh transcript of LINES.
Its transcript doubles as its session id, which no other record
built here can share -- and which is what the buffers are told
apart by."
  (let ((file (make-temp-file "parley-transcript-test-" nil ".jsonl")))
    (parley-transcript-test--write file lines)
    ;; Its pid is this Emacs, which is a process really running: what
    ;; the status reader compares a session's file against is the start
    ;; time /proc reports for that pid, and an invented pid has none.
    ;; Its `:status' is what `claude agents' said when the record was
    ;; built, and a buffer holding that instead of what the session's
    ;; file says now is what the status tests are looking for.
    (list :vendor 'claude :name name :cwd temporary-file-directory
          :pid (emacs-pid) :status "idle" :session-id file :transcript file)))

(defun parley-transcript-test--buffers ()
  "Return every buffer following a session."
  (seq-filter (lambda (buffer)
                (buffer-local-value 'parley-buffer-session buffer))
              (buffer-list)))

(defmacro parley-transcript-test--with-record (record &rest body)
  "Run BODY over a transcript buffer following the session RECORD.
BODY sees `file', the transcript RECORD names, and `buffer', the
buffer `parley-transcript' opened for RECORD.  The buffer is the
one that turned up rather than the one the naming looked up, so a
test that leaked one is a test that fails here and not one that
quietly reads someone else's buffer.  Both the buffer and the
file are gone afterwards, and so -- this being the point of the
last test -- is the pipeline."
  (declare (indent 1) (debug (form body)))
  `(let* ((session ,record)
          (file (plist-get session :transcript))
          (buffer nil))
     (unwind-protect
         (progn
           (save-window-excursion (parley-transcript session))
           (should (= 1 (length (parley-transcript-test--buffers))))
           (setq buffer (car (parley-transcript-test--buffers)))
           ,@body)
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (delete-file file))))

(defmacro parley-transcript-test--with-session (lines &rest body)
  "Run BODY over a transcript buffer following a file holding LINES.
The record is a Claude Code session's, and BODY sees what
`parley-transcript-test--with-record' gives it."
  (declare (indent 1) (debug (form body)))
  `(parley-transcript-test--with-record
       (parley-transcript-test--session "test" ,lines)
     ,@body))

(defmacro parley-transcript-test--with-rollout (lines &rest body)
  "Run BODY over a transcript buffer following a Codex rollout of LINES.
The record's `:vendor' is `codex', and BODY sees what
`parley-transcript-test--with-record' gives it."
  (declare (indent 1) (debug (form body)))
  `(parley-transcript-test--with-record
       (plist-put (parley-transcript-test--session "test" ,lines)
                  :vendor 'codex)
     ,@body))


;;; The pipeline

(ert-deftest parley-transcript-test-drops-the-tool-payloads ()
  "Nothing a tool sent or received reaches the Emacs process."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--write
     file (list (parley-transcript-test--tool-turn 3)))
    (should (parley-transcript-test--wait
             (lambda () (member "● 3 tool calls"
                                (parley-transcript-test--shown buffer)))))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward parley-transcript-test--payload nil t)))))

(ert-deftest parley-transcript-test-projects-a-task-id-and-not-its-result ()
  "A launch and a notification cross the pipe as the id each carries, alone.
The `tool_result' a task was launched in is a payload like any
other, and the queue and the attachment a notification is written
into are records the render pass has no text to take from.  So
what the projection emits for each is the id and nothing it was
read out of: no wording, and no output path.

A launch is the harness's wording at the head of the result, and
a result quoting one anywhere else -- an agent reading a
transcript -- launched nothing and projects to nothing at all."
  (skip-unless (executable-find "jq"))
  (let ((projected
         (with-temp-buffer
           (insert
            (mapconcat
             (lambda (line) (concat line "\n"))
             (list (parley-transcript-test--result-turn
                    (concat "x.jsonl:3: "
                            (format (car parley-transcript-test--shell-launches)
                                    "bquoted01" "/tmp/out")))
                   (parley-transcript-test--result-turn
                    (concat "Command exited with code 1\n"
                            (format (car parley-transcript-test--shell-launches)
                                    "bquoted02" "/tmp/out")))
                   (parley-transcript-test--result-turn
                    "x.jsonl:4: Async agent launched successfully.\nagentId: aquoted03")
                   (parley-transcript-test--shell-launch "blyeiflqe")
                   (parley-transcript-test--agent-launch "a50ad8c674992fc1f")
                   (parley-transcript-test--enqueued
                    (parley-transcript-test--notification-text
                     "done" "blyeiflqe"))
                   (parley-transcript-test--absorbed
                    (parley-transcript-test--notification-text
                     "done" "a50ad8c674992fc1f")))
             ""))
           (call-process-region (point-min) (point-max) "jq" t t nil
                                "-M" "-c" parley-transcript--claude-projection)
           (split-string (buffer-string) "\n" t))))
    (should (equal projected
                   (list (concat "{\"role\":\"user\",\"meta\":false,\"text\":\"\","
                                 "\"tools\":0,\"shells\":[\"blyeiflqe\"]}")
                         (concat "{\"role\":\"user\",\"meta\":false,\"text\":\"\","
                                 "\"tools\":0,\"agents\":[\"a50ad8c674992fc1f\"]}")
                         "{\"ended\":[\"blyeiflqe\"]}"
                         "{\"ended\":[\"a50ad8c674992fc1f\"]}")))))

(ert-deftest parley-transcript-test-projects-a-message-and-not-its-wrapper ()
  "A message between two sessions crosses the pipe as what was said, alone.
At the receiving end that is the origin's `body' and `name', from
the `user' record and the attachment alike, and none of the
wrapper, the socket or the paragraph the harness writes round it.
The body is taken whole even where it quotes a wrapper of its
own, which the record's text then holds nested in the harness's.
At the sending end it is the call's `message' and `to', standing
where the call stands in the record it is in: the text and the
call before it are one object ahead of it, and the two calls
after it another object after it, so the send is counted in
neither.  A send to a subagent is a call like any other and is
only counted."
  (skip-unless (executable-find "jq"))
  (let* ((from (concat "\"from\":"
                       (json-serialize parley-transcript-test--sender)))
         (idle (concat "Did yours arrive as\n"
                       (parley-transcript-test--wrapped "idle") "\ntoo?"))
         (working (concat (parley-transcript-test--wrapped "working")
                          "\nis what I got."))
         (projected
          (with-temp-buffer
            (insert
             (mapconcat
              (lambda (line) (concat line "\n"))
              (list (parley-transcript-test--received idle)
                    (parley-transcript-test--received-mid-turn working)
                    (json-serialize
                     `((type . "assistant")
                       (message
                        . ((role . "assistant")
                           (content
                            . [((type . "text") (text . "Telling them."))
                               ((type . "tool_use") (name . "Read")
                                (input . ((file_path . "/x"))))
                               ((type . "tool_use") (name . "SendMessage")
                                (input . ((to . "extended orc watch")
                                          (message . "rebase now")
                                          (recipient_kind . "name"))))
                               ((type . "tool_use") (name . "Bash")
                                (input . ((command . "ls"))))
                               ((type . "tool_use") (name . "Bash")
                                (input . ((command . "pwd"))))])))))
                    (parley-transcript-test--send
                     "agent" "a02b55cf3006a3ef4" "look again"))
              ""))
            (call-process-region (point-min) (point-max) "jq" t t nil
                                 "-M" "-c" parley-transcript--claude-projection)
            (split-string (buffer-string) "\n" t))))
    (should (equal projected
                   (list (concat "{\"role\":\"assistant\",\"meta\":false,"
                                 "\"text\":" (json-serialize idle) "," from "}")
                         (concat "{\"role\":\"assistant\",\"meta\":false,"
                                 "\"text\":" (json-serialize working) ","
                                 from "}")
                         (concat "{\"role\":\"assistant\",\"meta\":false,"
                                 "\"text\":\"Telling them.\",\"tools\":1}")
                         (concat "{\"role\":\"assistant\",\"meta\":false,"
                                 "\"text\":\"rebase now\","
                                 "\"to\":\"extended orc watch\"}")
                         (concat "{\"role\":\"assistant\",\"meta\":false,"
                                 "\"text\":\"\",\"tools\":2}")
                         (concat "{\"role\":\"assistant\",\"meta\":false,"
                                 "\"text\":\"\",\"tools\":1}"))))))

(ert-deftest parley-transcript-test-follows-the-file ()
  "A line appended after the history has arrived arrives too.
Without `--unbuffered' jq holds the append until its block fills,
which is never on a transcript this size, and this test is what
notices."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--write
     file '("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"and now this\"}}"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (> (length shown)
                                (length parley-transcript-test--rendered))
                             (car (last shown))))))
                   "❯ and now this"))))

(ert-deftest parley-transcript-test-kill-stops-the-pipeline ()
  "Killing the buffer leaves no `tail' and no `jq' behind.
Emacs puts the pipeline's shell in a process group of its own, so
the group is where `tail' and `jq' are found and where they have
to be gone from.  The transcript is looked for across every
process afterwards as well, because a `tail' that had left the
group would have left that check with it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (let ((pgid (process-id (get-buffer-process buffer))))
      (should (parley-transcript-test--wait
               (lambda () (parley-transcript-test--running pgid "tail"))))
      (should (parley-transcript-test--running pgid "jq"))
      (kill-buffer buffer)
      (should (parley-transcript-test--wait
               (lambda () (null (parley-transcript-test--group pgid)))))
      (should-not (parley-transcript-test--naming file)))))

(ert-deftest parley-transcript-test-holds-back-a-split-line ()
  "A message too big for one chunk of output still renders once, and whole.
Emacs reads at most `read-process-output-max' bytes of process
output at a time and a projected object is one line however long
the message was, so any answer over that -- which is an ordinary
answer -- arrives split down the middle.  The half a line is held
back until the rest of it comes: what a chunk boundary must never
do is leave JSON in the buffer.

The message is sized from that variable rather than written out,
since its default is not the same in every Emacs."
  (skip-unless (executable-find "jq"))
  (let ((text (mapconcat #'identity (make-list (1+ (/ read-process-output-max 13)) "a long answer") " ")))
    (should (> (length text) read-process-output-max))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--text-turn text))
      (should (equal (parley-transcript-test--wait
                      (lambda () (car (parley-transcript-test--shown buffer))))
                     text))
      (should (= 1 (length (parley-transcript-test--shown buffer)))))))

(ert-deftest parley-transcript-test-shows-what-tail-says ()
  "A line that is not JSON is shown as it stands.
A session that has not spoken yet has no transcript to open and
`tail -F' says so on stderr, which shares this buffer.  Dropping
what cannot be parsed would leave the operator watching an empty
buffer with no idea why."
  (skip-unless (executable-find "jq"))
  (let* ((file (make-temp-file "parley-transcript-test-" nil ".jsonl"))
         (session (list :vendor 'claude :name "unspoken" :session-id file
                        :transcript file))
         (buffer nil))
    (delete-file file)
    (unwind-protect
        (progn
          (save-window-excursion (parley-transcript session))
          (setq buffer (car (parley-transcript-test--buffers)))
          (should (parley-transcript-test--wait
                   (lambda ()
                     (seq-find (lambda (line)
                                 (string-match-p (regexp-quote file) line))
                               (parley-transcript-test--shown buffer))))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest parley-transcript-test-projects-only-the-turns-and-calls-of-a-rollout ()
  "A Codex rollout crosses the pipe as its turns and one count per call.
One line of every kind a rollout holds goes in, and an object
comes out for a user or an assistant message and for each of the
six call items, and for nothing else: not the session's metadata,
its turn context, its world state or its token usage, not the
reasoning, not what a call sent back, and not the `event_msg'
lines -- the `item_completed' ones among them repeating the two
messages, which would put each turn on the pipe a second time.

What comes out of a message is its role and the text of its parts
joined, and a call is a count of one.  The payload the skipped
lines and the calls carry is in none of it."
  (skip-unless (executable-find "jq"))
  (let ((payload parley-transcript-test--payload)
        (projected
         (with-temp-buffer
           (insert
            (mapconcat
             (lambda (line) (concat line "\n"))
             (append
              (list (parley-transcript-test--codex-line
                     "session_meta"
                     `((id . "01a19c83") (cwd . ,parley-transcript-test--payload)
                       (originator . "codex-tui")))
                    (parley-transcript-test--codex-line
                     "turn_context"
                     `((cwd . ,parley-transcript-test--payload)
                       (model . "gpt-5.6-terra")))
                    (parley-transcript-test--codex-line
                     "world_state"
                     `((full . t) (state . ,parley-transcript-test--payload)))
                    (parley-transcript-test--codex-line
                     "event_msg" '((type . "task_started")))
                    (parley-transcript-test--codex-message "user" "list it")
                    (parley-transcript-test--codex-completed "user" "list it")
                    (parley-transcript-test--codex-line
                     "response_item"
                     `((type . "reasoning") (summary . [])
                       (encrypted_content . ,parley-transcript-test--payload))))
              (mapcar #'parley-transcript-test--codex-call
                      parley-transcript-test--codex-calls)
              (list (parley-transcript-test--codex-output)
                    (parley-transcript-test--codex-line
                     "response_item"
                     `((type . "function_call_output") (call_id . "call_2")
                       (output . ,parley-transcript-test--payload)))
                    (parley-transcript-test--codex-message
                     "assistant" "Here it is." "All of it.")
                    (parley-transcript-test--codex-completed
                     "assistant" "Here it is.\nAll of it.")
                    (parley-transcript-test--codex-line
                     "event_msg"
                     `((type . "token_count")
                       (info . ,parley-transcript-test--payload)))
                    (parley-transcript-test--codex-line
                     "token_usage_record"
                     `((usage . ,parley-transcript-test--payload)))))
             ""))
           (call-process-region (point-min) (point-max) "jq" t t nil
                                "-M" "-c" parley-transcript--codex-projection)
           (split-string (buffer-string) "\n" t))))
    (should (equal projected
                   (append
                    (list "{\"role\":\"user\",\"meta\":false,\"text\":\"list it\"}")
                    (make-list 6 "{\"tools\":1}")
                    (list (concat "{\"role\":\"assistant\",\"meta\":false,"
                                  "\"text\":\"Here it is.\\nAll of it.\"}")))))
    (should-not (seq-find (lambda (line) (string-search payload line))
                          projected))))

(ert-deftest parley-transcript-test-follows-a-codex-rollout ()
  "A record whose `:vendor' is `codex' is followed through the Codex program.
The Claude Code program emits nothing for a rollout's lines, none
of them being a `user' or an `assistant' record, so a turn
showing at all is the Codex program at work -- and so is the
turn showing once, past the `event_msg' repeating it.  Any other
vendor is refused, because neither program would show it a
thing."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-rollout
      (list (parley-transcript-test--codex-message "user" "what is here")
            (parley-transcript-test--codex-completed "user" "what is here")
            (parley-transcript-test--codex-message "assistant" "Nothing yet.")
            (parley-transcript-test--codex-completed "assistant" "Nothing yet."))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 2 (length shown)) shown))))
                   (list "❯ what is here" "Nothing yet.")))
    (should (string-search
             (shell-quote-argument parley-transcript--codex-projection)
             (car (last (process-command (get-buffer-process buffer)))))))
  (should-error (parley-transcript--command
                 (list :vendor 'gemini :transcript "/tmp/x.jsonl"))))

(ert-deftest parley-transcript-test-projects-no-record-without-a-vendor ()
  "A record without `:vendor' is refused, and not read as Claude Code's.
Nothing says which format its transcript is in, and either
program over the other's format shows nothing at all."
  (should (equal (should-error (parley-transcript--command
                                (list :transcript "/tmp/x.jsonl")))
                 '(error "No projection for a session of vendor nil"))))


;;; Rendering

(ert-deftest parley-transcript-test-renders-the-conversation ()
  "The whole history reaches the buffer as a conversation and nothing else.
The turn that was only thinking and the `tool_result' turn
produce no buffer text whatever -- there is no line for either in
what the buffer shows."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= (length shown)
                                (length parley-transcript-test--rendered))
                             shown))))
                   parley-transcript-test--rendered))
    ;; The markdown faces in that text came from somewhere else: this
    ;; buffer has comint's own font lock and no markdown rules in it.
    (with-current-buffer buffer
      (should (equal '(nil t) font-lock-defaults)))))

(ert-deftest parley-transcript-test-joins-a-split-line-across-a-mode-reentry ()
  "A line split over two outputs renders as one record, a mode reentered between.
The pipe hands Emacs whatever it has written so far, which holds
whole lines only by luck, and the head of a line it has handed
over it does not hand over again.  So a reentry that forgot the
head would read the rest of the line as a line of its own, and
show it as written.

The two halves go through the process's own filter, which is the
one place a test can choose where the pipe splits a line."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (let* ((process (get-buffer-process buffer))
           (line (concat "{\"role\":\"assistant\",\"meta\":false,"
                         "\"text\":\"said in one piece\",\"tools\":0}\n"))
           (split (string-search "said" line)))
      (funcall (process-filter process) process (substring line 0 split))
      (with-current-buffer buffer (parley-transcript-mode))
      (funcall (process-filter process) process (substring line split))
      (should (equal (parley-transcript-test--shown buffer)
                     (append parley-transcript-test--rendered
                             '("said in one piece")))))))

(ert-deftest parley-transcript-test-collapses-a-run-of-tool-calls ()
  "A run of tool calls is one line, however many messages it spans.
The count cannot be known when the line is first written, since a
run cannot be counted until it has ended and a line that waited
for that would appear only once the agent had stopped working.
So the line is rewritten as the run grows: the twelve calls of
one message and the three of the next are one line saying
fifteen, not two lines and not fifteen.

The line then stays where the run happened, above whatever the
agent said when it was done, and the earlier run of two is still
its own line further up."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--write
     file (list (parley-transcript-test--tool-turn 12)))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((runs (parley-transcript-test--runs buffer)))
                        (and (= 2 (length runs)) runs))))
                   '("● 2 tool calls" "● 12 tool calls")))
    (parley-transcript-test--write
     file (list (parley-transcript-test--tool-turn 3)))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((runs (parley-transcript-test--runs buffer)))
                        (and (member "● 15 tool calls" runs) runs))))
                   '("● 2 tool calls" "● 15 tool calls")))
    (parley-transcript-test--write
     file (list (parley-transcript-test--text-turn "and here it is")))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (equal "and here it is" (car (last shown)))
                             (last shown 2)))))
                   '("● 15 tool calls" "and here it is")))
    (should (equal (parley-transcript-test--runs buffer)
                   '("● 2 tool calls" "● 15 tool calls")))))

(ert-deftest parley-transcript-test-collapses-a-run-across-a-mode-reentry ()
  "A run of tool calls stays one line across a major mode reentered over the buffer.
The line counting the run stays in the buffer, so the count has to
stay with it: the next call is what takes the line back out and
writes it again one call longer, and a count forgotten is a line
left where it is and a second run line under it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2))
    (should (parley-transcript-test--wait
             (lambda () (equal (parley-transcript-test--shown buffer)
                               '("● 2 tool calls")))))
    (with-current-buffer buffer (parley-transcript-mode))
    (parley-transcript-test--write
     file (list (parley-transcript-test--tool-turn 3)))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (not (equal shown '("● 2 tool calls"))) shown))))
                   '("● 5 tool calls")))))

(ert-deftest parley-transcript-test-faces-a-renderer-line-newline-to-newline ()
  "A line the renderer writes is in `parley-tool-run' from newline to newline.
A line is as tall as the face of the newline ending it, so a face
the operator sets smaller than his text shrinks the `●' line and
the blank line above it only if the newline the block opens with
and the one ending that line carry it as well as the text between
them.  All three the renderer writes are asserted -- a run of
tool calls, a skill load and a task notification -- since each
reaches the one function that faces them by a way of its own."
  (should (equal (mapcar #'parley-transcript-test--shape
                         (list (parley-transcript--tool-run 2)
                               (parley-transcript--injection
                                (parley-transcript-test--skill-load
                                 "/home/x/skills/ponytail" "Ponytail"))
                               (parley-transcript--injection
                                (parley-transcript-test--notification-text
                                 "Background command finished"))))
                 '((("\n● 2 tool calls\n" . parley-tool-run))
                   (("\n● Loaded skill \"Ponytail\"\n" . parley-tool-run))
                   (("\n● Background command finished\n" . parley-tool-run))))))

(ert-deftest parley-transcript-test-faces-the-blank-line-under-a-run ()
  "The blank line under a run of tool calls is in the run's face.
That blank line is the newline the next block opens with, so the
render pass writing that block is what faces it.  The run line is
taken back out and written again by the call that writes the turn
ending the run, so here the two blocks are in one call's output.

The blank line between two assistant turns is in no face at all:
only a renderer line passes its face to the blank line under it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--text-turn "before")
            (parley-transcript-test--tool-turn 2))
    (should (parley-transcript-test--wait
             (lambda () (member "● 2 tool calls"
                                (parley-transcript-test--shown buffer)))))
    (parley-transcript-test--write
     file (list (parley-transcript-test--text-turn "after")
                (parley-transcript-test--text-turn "later")))
    (should (parley-transcript-test--wait
             (lambda () (member "later" (parley-transcript-test--shown buffer)))))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   '(("\nbefore\n" . nil)
                     ("\n● 2 tool calls\n\n" . parley-tool-run)
                     ("after\n\nlater\n" . nil))))))

(ert-deftest parley-transcript-test-faces-the-blank-line-under-a-line-written-before ()
  "The blank line under a renderer line already in the buffer is in its face.
A task notification is not taken back out the way a run is, so
the turn under it is written by a later call, whose first block
goes in under what the buffer already ends with."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--notification
             "Background command finished"))
    (should (parley-transcript-test--wait
             (lambda () (member "● Background command finished"
                                (parley-transcript-test--shown buffer)))))
    (parley-transcript-test--write
     file (list (parley-transcript-test--text-turn "after")))
    (should (parley-transcript-test--wait
             (lambda () (member "after" (parley-transcript-test--shown buffer)))))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   '(("\n● Background command finished\n\n" . parley-tool-run)
                     ("after\n" . nil))))))

(ert-deftest parley-transcript-test-backs-a-turn-to-the-window-edge ()
  "The background on a turn of the operator's runs to the window edge.
A face that sets only `:background' leaves `:extend' unspecified
and the colour stops at the last character of a line, which makes
a turn of short lines a ragged patch rather than the band the eye
finds it by.

What the colour to the edge is painted from is the newline that
ends a line, so the newline the block closes with has to carry
the face as well as the text before it -- a turn faced by its
text alone has every line but its last running to the edge."
  (let ((block (parley-transcript--quote "first line\nsecond")))
    (should (stringp (face-attribute 'parley-user :background nil t)))
    (should (eq t (face-attribute 'parley-user :extend nil t)))
    (should (equal "\n❯ first line\n❯ second\n"
                   (substring-no-properties block)))
    (should (eq ?\n (aref block (1- (length block)))))
    (should (eq 'parley-user
                (get-text-property (1- (length block)) 'font-lock-face
                                   block)))))

(ert-deftest parley-transcript-test-marks-a-turn-in-a-face-of-its-own ()
  "The `❯ ' at the head of a quoted line is faced apart from the turn's text.
The mark is the renderer's and the words after it are the
operator's, so `parley-user-marker' is what the first two
characters of every line of a turn carry and `parley-user' -- the
face that carries the background -- is what the rest of the line
carries, its newline included.

The two faces stand on one band: the marker inherits
`parley-user' before it inherits anything else, so the background
is unbroken across a mark the operator never typed."
  (let ((block (parley-transcript--quote "first line\nsecond")))
    (should (equal (parley-transcript-test--shape block)
                   '(("\n" . nil)
                     ("❯ " . parley-user-marker)
                     ("first line\n" . parley-user)
                     ("❯ " . parley-user-marker)
                     ("second\n" . parley-user))))
    (should (stringp (face-attribute 'parley-user :background nil t)))
    (should (equal (face-attribute 'parley-user-marker :background nil t)
                   (face-attribute 'parley-user :background nil t)))))

(ert-deftest parley-transcript-test-fontifies-in-another-buffer ()
  "Assistant text is fontified by markdown-mode, and not here.
The fontification happens in a buffer of its own because markdown
fontification is not a set of keywords that can be lifted out of
markdown-mode: fences and inline code are found by its syntax
table and its `syntax-propertize-function'.

That buffer is reused from message to message, which is the
hazard worth a test: whatever state one message leaves it in, the
next message has to come back fontified too.  And what comes back
carries `font-lock-face' and not `face'."
  (let ((bold (parley-transcript--fontify "**first**"))
        (code (parley-transcript--fontify "`second`")))
    (should (eq 'markdown-mode
                (buffer-local-value 'major-mode
                                    (parley-transcript--fontify-buffer))))
    ;; The text is what it was; only properties were added to it.
    (should (equal "**first**" (substring-no-properties bold)))
    (should (memq 'markdown-bold-face
                  (ensure-list (get-text-property 2 'font-lock-face bold))))
    (should (memq 'markdown-inline-code-face
                  (ensure-list (get-text-property 2 'font-lock-face code))))
    (dolist (string (list bold code))
      (dolist (position '(0 2))
        (should-not (plist-get (text-properties-at position string) 'face))))))

(ert-deftest parley-transcript-test-marks-the-markup-hidden ()
  "Markup comes back carrying the two properties markdown-mode hides it with.
`invisible markdown-markup' is what the emphasis, code and fence
markers carry, and `display' is what a heading's `#' carries --
and a horizontal rule, a blockquote's `>' and a list bullet,
which markup hiding turns into glyphs rather than removes.

The superscript is the case a walk over the face runs cannot
reach: `markdown-fontify-sub-superscripts' raises the 2 with a
`display' property and gives it no face at all, so a copy that
only looked where a face was would drop it."
  (let ((bold (parley-transcript--fontify "**first**"))
        (heading (parley-transcript--fontify "# Heading"))
        (super (parley-transcript--fontify "x^2^")))
    (should (eq 'markdown-markup (get-text-property 0 'invisible bold)))
    (should-not (get-text-property 2 'invisible bold))
    (should (get-text-property 0 'display heading))
    (should-not (get-text-property 2 'display heading))
    (should (get-text-property 2 'display super))
    (should-not (get-text-property 2 'font-lock-face super))))

(ert-deftest parley-transcript-test-copies-three-properties-and-no-others ()
  "What comes back carries `font-lock-face', `invisible', `display' and nothing else.
markdown-mode leaves `markdown-heading', `font-lock-multiline'
and, on an HTML comment, a `syntax-table' property behind in the
buffer it fontifies in.  The transcript buffer has business with
none of them -- a `syntax-table' property in a comint buffer
least of all -- so the copy is a selected set rather than the
buffer string taken whole.

The fontify buffer is checked for those properties afterwards, so
that a fontification that stopped happening at all would fail
this test rather than pass it with a string carrying nothing."
  (let ((string (parley-transcript--fontify
                 (concat "# Heading\n\n<!-- note -->\n\n"
                         "```sh\nls\n```\n\n- item **bold** x^2^\n")))
        (position 0))
    (while (< position (length string))
      (let ((properties (text-properties-at position string)))
        (while properties
          (should (memq (car properties)
                        '(font-lock-face invisible display)))
          (setq properties (cddr properties))))
      (setq position (or (next-property-change position string)
                         (length string))))
    (with-current-buffer (parley-transcript--fontify-buffer)
      (dolist (property '(face markdown-heading font-lock-multiline
                               syntax-table))
        (should (text-property-not-all (point-min) (point-max)
                                       property nil))))))

(ert-deftest parley-transcript-test-mode-hides-the-markdown-markup ()
  "The mode names `markdown-markup' in the buffer's invisibility spec.
The default spec is t, under which any non-nil `invisible' hides,
so naming it changes nothing on its own -- and one
`add-to-invisibility-spec' from anywhere else makes the default a
list this value would not be in."
  (with-temp-buffer
    (parley-transcript-mode)
    (should (memq 'markdown-markup (ensure-list buffer-invisibility-spec)))))

(ert-deftest parley-transcript-test-faces-survive-font-lock ()
  "What was inserted still carries its faces after font lock has run.
comint sets `font-lock-defaults' to `(nil t)', which is not nil,
so global font lock turns font lock on in this buffer with no
keywords at all, where the only thing it can do is strip.  A
`face' property does not survive that -- the control inserted
here is proof, since it is gone by the end of the test -- and the
`font-lock-face' the renderer inserts does.

The properties are read with `text-properties-at' and not
`get-text-property', because font lock makes `face' an alias for
`font-lock-face' in the buffer it is on in, and the alias would
answer for a `face' property that is not there."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (emphasis nil)
            (control nil))
        (goto-char (point-min))
        (should (search-forward "**done**" nil t))
        ;; Inside the word, which is what carries the face; the two
        ;; characters before point are the closing markup.
        (setq emphasis (- (point) 3))
        (goto-char (point-max))
        (setq control (point))
        (insert (propertize "CONTROL" 'face 'markdown-bold-face))
        (font-lock-ensure)
        (should (memq 'markdown-bold-face
                      (ensure-list (get-text-property emphasis
                                                      'font-lock-face))))
        (should-not (plist-get (text-properties-at emphasis) 'face))
        (should-not (plist-get (text-properties-at control) 'face))))))

(ert-deftest parley-transcript-test-hiding-survives-font-lock ()
  "The markup hidden in what was inserted is still hidden after font lock has run.
The whole feature rests on it: neither `invisible' nor `display'
is in `font-lock-extra-managed-props', so the strip that takes
`face' out of this buffer leaves both of them alone.

The control is what makes that a claim about font lock and not
about a pass that never happened -- it carries a `face' property,
and font lock is the only thing here that can take one away."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--text-turn "# Heading with **bold**"))
    (with-current-buffer buffer
      (should (parley-transcript-test--wait
               (lambda () (save-excursion
                            (goto-char (point-min))
                            (search-forward "**bold**" nil t)))))
      (let ((inhibit-read-only t)
            (marker nil)
            (asterisk nil)
            (control nil))
        (goto-char (point-min))
        (should (search-forward "# Heading" nil t))
        (setq marker (match-beginning 0))
        (goto-char (point-min))
        (should (search-forward "**bold**" nil t))
        (setq asterisk (match-beginning 0))
        (goto-char (point-max))
        (setq control (point))
        (insert (propertize "CONTROL" 'face 'markdown-bold-face))
        (font-lock-ensure)
        (should-not (plist-get (text-properties-at control) 'face))
        (should (eq 'markdown-markup (get-text-property asterisk 'invisible)))
        (should (get-text-property marker 'display))))))

(ert-deftest parley-transcript-test-collapses-a-skill-load-to-one-line ()
  "A skill load is one line naming the skill, and no other injection is shown.

Four shapes, which is what the render pass has to tell apart.  A
skill whose body opens with a heading is named by that heading,
because it is what the skill calls itself; one whose body opens
with none is named by the last segment of the directory it was
read from.  The caveat a local command prepends is shown nowhere
at all, a constant line saying an injection happened carrying no
information.  And the turn a slash command writes is not marked,
so it is quoted and indexed as any turn of his is -- the mark is
the whole of the test, and the tags in that turn's text decide
nothing about which of the two it is.

The instructions a load carries are the point of collapsing it:
a skill body is a thousand lines of them, and none belongs in a
buffer whose subject is the conversation."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--meta-turn
             (parley-transcript-test--skill-load
              "/home/x/.claude/plugins/cache/ponytail/4.9.0/skills/ponytail"
              "Ponytail"))
            (parley-transcript-test--meta-turn
             (parley-transcript-test--skill-load
              "/home/x/.claude/plugins/cache/ydistri/3.2.0/skills/unslop" nil))
            (parley-transcript-test--meta-turn parley-transcript-test--caveat)
            (parley-transcript-test--command-turn "/ydistri:unslop" ""))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 3 (length shown)) shown))))
                   (list "● Loaded skill \"Ponytail\""
                         "● Loaded skill \"unslop\""
                         "❯ /ydistri:unslop")))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward parley-transcript-test--skill-body nil t))
      ;; The line is the renderer's and not anyone's in the
      ;; conversation, so it stands in the face the tool run line
      ;; stands in.
      (goto-char (point-min))
      (should (search-forward "● Loaded skill" nil t))
      (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                  'parley-tool-run)))
    ;; Marked and indexed as well as quoted: the unmarked turn is a
    ;; prompt like any other, and the two loads above it are in no
    ;; index however they render.
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "/ydistri:unslop")))))

(ert-deftest parley-transcript-test-keeps-a-run-unbroken-across-an-injection ()
  "An injection the buffer does not show is no break in a run of tool calls.

It renders the empty string, which is what a turn that said
nothing renders to, and a run carries across one of those.  Two
calls, the caveat, three calls: one line saying five, and no
blank block where the caveat was."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2)
            (parley-transcript-test--meta-turn parley-transcript-test--caveat)
            (parley-transcript-test--tool-turn 3))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (equal shown (list "● 5 tool calls")) shown))))
                   (list "● 5 tool calls")))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward "\n\n\n" nil t)))))

(ert-deftest parley-transcript-test-shows-nothing-for-a-local-commands-output ()
  "The output a local command printed is no turn, and is shown nowhere.

It renders the empty string a turn that said nothing renders to,
so the run of tool calls it stands in is unbroken and there is no
blank block where it was: two calls, two of these, three calls,
and one line saying five.

The escape bytes settle with it.  A compaction notice arrives
wrapped in a real ESC[2m -- jq hands the byte through as the six
characters of its JSON escape and `json-parse-string' turns them
back into it -- and nothing strips one out of this buffer, which
has `ansi-color-process-output' taken out of its filters."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2)
            (parley-transcript-test--local-output
             "\\u2713 Installed orc. Plugin is now active.")
            (parley-transcript-test--local-output
             "\\u001b[2mCompacted (ctrl+o to see full summary)\\u001b[22m")
            (parley-transcript-test--tool-turn 3))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (equal shown (list "● 5 tool calls")) shown))))
                   (list "● 5 tool calls")))
    (with-current-buffer buffer
      (dolist (absent (list "\n\n\n" "Installed orc" "Compacted" "\e"
                            "local-command-stdout"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))
    ;; None of it is a prompt either, so the operator jumping through
    ;; the index cannot land where one was.
    (should-not (parley-transcript-test--index buffer))))

(ert-deftest parley-transcript-test-renders-a-command-turn-as-the-line-typed ()
  "A slash command's turn is the one line the operator typed, quoted.

Three shapes of it.  A command with an argument is its name and
that argument on one line, which is what he typed at the prompt;
a command he gave no argument -- `/plugin' -- is the name alone,
the space of the joining gone with the trim; and an argument he
pasted over several lines keeps them, each quoted as the first
is.

No tag reaches the buffer and neither does `<command-message>',
which is the name a second time without its slash and says
nothing the name does not."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--command-turn
             "/one" "so what's the actual fix then")
            (parley-transcript-test--command-turn "/plugin" "")
            (parley-transcript-test--command-turn
             "/note" "write this down:\\nand this under it"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 4 (length shown)) shown))))
                   (list "❯ /one so what's the actual fix then"
                         "❯ /plugin"
                         "❯ /note write this down:"
                         "❯ and this under it")))
    (with-current-buffer buffer
      (dolist (absent (list "<command" "</command" "one</" ">plugin<"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))))

(ert-deftest parley-transcript-test-renders-a-bash-input-as-the-line-typed ()
  "A `!' command's input is the line the operator typed, quoted as his turn.

The harness keeps what followed the `!', its space included, so
the `!' in front of it is the line he typed: with the space and
without it.  A command spanning two lines renders as both, each
quoted as the first is, and neither tag reaches the buffer.

The whole buffer is compared against literal runs of text and
face, so the mark and the band are the ones every turn of his
carries."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--bash-input
             " cd ~/dev/ydistri && rm CLAUDE.md")
            (parley-transcript-test--bash-input "mkdir -p ~/.config/lcc")
            (parley-transcript-test--bash-input
             "for f in *.el; do\n  wc -l $f; done"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 4 (length shown)) shown))))
                   (list "❯ ! cd ~/dev/ydistri && rm CLAUDE.md"
                         "❯ !mkdir -p ~/.config/lcc"
                         "❯ !for f in *.el; do"
                         "❯   wc -l $f; done")))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   '(("\n" . nil) ("❯ " . parley-user-marker)
                     ("! cd ~/dev/ydistri && rm CLAUDE.md\n" . parley-user)
                     ("\n" . nil) ("❯ " . parley-user-marker)
                     ("!mkdir -p ~/.config/lcc\n" . parley-user)
                     ("\n" . nil) ("❯ " . parley-user-marker)
                     ("!for f in *.el; do\n" . parley-user)
                     ("❯ " . parley-user-marker)
                     ("  wc -l $f; done\n" . parley-user))))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward "bash-input" nil t)))))

(ert-deftest parley-transcript-test-renders-a-bash-output-as-written ()
  "A `!' command's output is its stdout and then its stderr, as written.

Each stream is trimmed of the blank lines it opens with and the
whitespace it ends with, and the stderr starts on the line under
the stdout's last.  The indent of the first line is kept, because
the lines under it are aligned against it.  A stream that is
empty once trimmed renders no line: the first output here has
both, the second an empty stderr, the third a stdout of
whitespace, and the fourth nothing in either -- which renders no
block at all, so the turn under it follows the third directly.

No tag reaches the buffer, and the output is in a face of its
own from its first line to the newline it ends with."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--bash-output
             "\n\n   693 parley.el\n   156 parley-switch.el\n  \n"
             "\nShell cwd was reset to /home/x/dev/orc\n")
            (parley-transcript-test--bash-output
             "(Bash completed with no output)" "")
            (parley-transcript-test--bash-output
             "  \n" "ls: cannot access 'x': No such file or directory")
            (parley-transcript-test--bash-output "" "\n")
            (parley-transcript-test--text-turn "after"))
    (should (parley-transcript-test--wait
             (lambda () (member "after" (parley-transcript-test--shown buffer)))))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   `(("\n" . nil)
                     (,(concat "   693 parley.el\n"
                               "   156 parley-switch.el\n"
                               "Shell cwd was reset to /home/x/dev/orc\n")
                      . parley-bash-output)
                     ("\n" . nil)
                     ("(Bash completed with no output)\n" . parley-bash-output)
                     ("\n" . nil)
                     ("ls: cannot access 'x': No such file or directory\n"
                      . parley-bash-output)
                     ("\nafter\n" . nil))))
    (with-current-buffer buffer
      (dolist (absent (list "bash-stdout" "bash-stderr"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))))

(ert-deftest parley-transcript-test-renders-a-bash-output-as-nobodys-turn ()
  "A `!' command's output is neither quoted nor fontified.

It is not the operator's turn, so no line of it carries the `❯ '
mark, `parley-user' or `parley-user-marker'.  It is not an
assistant turn, so the asterisks around a word are the
characters it printed: both are in the buffer, neither hidden,
and the word carries no emphasis face.  The one face on it is
`parley-bash-output'."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--bash-output "*word*" "err"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 2 (length shown)) shown))))
                   (list "*word*" "err")))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   '(("\n" . nil) ("*word*\nerr\n" . parley-bash-output))))
    (with-current-buffer buffer
      (should-not (text-property-not-all (point-min) (point-max)
                                         'invisible nil))
      (goto-char (point-min))
      (should-not (search-forward parley-transcript--quote-marker nil t)))))

(ert-deftest parley-transcript-test-draws-a-bash-output-in-fixed-pitch ()
  "The face a `!' command's output is in is parley's own, over `fixed-pitch'.
Defined with `defface', so a theme or the operator can set it, and
inheriting `fixed-pitch' because what a shell prints is laid out
in columns."
  (should (get 'parley-bash-output 'face-defface-spec))
  (should (eq 'fixed-pitch (face-attribute 'parley-bash-output :inherit))))

(ert-deftest parley-transcript-test-strips-the-escapes-from-a-bash-output ()
  "No escape sequence a `!' command printed reaches the buffer.
This buffer has `ansi-color-process-output' out of its filters,
so an escape byte in the output would be inserted raw.  The colour
a `--color=always' command writes comes off, and so does every
other kind of sequence: a hyperlink to its string terminator, a
window title to its BEL, the charset escape `tput sgr0' opens
with and a cursor save -- the ones whose ESC
`ansi-color-filter-apply' leaves behind."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--bash-output "\e[31mred\e[0m" "")
            (parley-transcript-test--bash-output
             (concat "\e]8;;file:///tmp/x\e\\link\e]8;;\e\\ and"
                     "\e]0;title\a \e(B\e[mplain\e7")
             "\e[1m"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 2 (length shown)) shown))))
                   (list "red" "link and plain")))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward "\e" nil t)))))

(ert-deftest parley-transcript-test-renders-a-pasted-prompt-as-the-paste ()
  "A prompt that is one pasted block is the operator's turn, showing the paste.

The tags are the harness's and the body is his words, so the turn
is the body quoted as every turn of his is -- each line under the
mark, in his face -- and neither tag reaches the buffer.  One
line and two, because a prompt sent as a single line comes back
wrapped as well as one that went as a paste."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--prompt
             (parley-transcript-test--paste "first line\nsecond line"))
            (parley-transcript-test--prompt
             (parley-transcript-test--paste "one line" "d228")))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 3 (length shown)) shown))))
                   (list "❯ first line" "❯ second line" "❯ one line")))
    (with-current-buffer buffer
      (dolist (absent (list "pasted_content" "c192" "d228"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t)))
      (goto-char (point-min))
      (should (search-forward "❯ first line" nil t))
      (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                  'parley-user-marker))
      (should (eq (get-text-property (1- (point)) 'font-lock-face)
                  'parley-user)))))

(ert-deftest parley-transcript-test-renders-a-paste-in-the-prompt-around-it ()
  "A paste inside a prompt the operator typed stands where he pasted it.

The harness wraps only the pasted part, and the line breaks it
puts around the block are its own, so taking them off with the
tags gives back the one line he typed.  The second prompt carries
two pastes, so the first coming off does not stop the search for
the next."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--prompt
             (concat "when I run `"
                     (parley-transcript-test--paste
                      "claude agents --json" "d228")
                     "\n` this session is listed as background, why?"))
            (parley-transcript-test--prompt
             (concat "compare `"
                     (parley-transcript-test--paste "a.el" "1a2b")
                     "\n` with `"
                     (parley-transcript-test--paste "b.el" "3c4d")
                     "\n`")))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 2 (length shown)) shown))))
                   (list (concat "❯ when I run `claude agents --json`"
                                 " this session is listed as background, why?")
                         "❯ compare `a.el` with `b.el`")))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward "pasted_content" nil t)))))

(ert-deftest parley-transcript-test-renders-an-unpaired-paste-tag-as-written ()
  "An opening tag with no closing tag of its id is the operator's own words.

A turn that mentions the tag carries no pair of one id, so it is
quoted as written, tag and all: one whose block is closed under
another id, one that nothing closes, and one whose closing tag
has prose after it on its line, which is no closing line."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--prompt
             (concat "<pasted_content id=\"c192\">\nwhat is this\n"
                     "</pasted_content id=\"d228\">"))
            (parley-transcript-test--prompt
             "it opens with\n<pasted_content id=\"c192\">\nand nothing closes it")
            (parley-transcript-test--prompt
             (concat "<pasted_content id=\"c192\">\nbody\n"
                     "</pasted_content id=\"c192\"> prose")))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 9 (length shown)) shown))))
                   (list "❯ <pasted_content id=\"c192\">"
                         "❯ what is this"
                         "❯ </pasted_content id=\"d228\">"
                         "❯ it opens with"
                         "❯ <pasted_content id=\"c192\">"
                         "❯ and nothing closes it"
                         "❯ <pasted_content id=\"c192\">"
                         "❯ body"
                         "❯ </pasted_content id=\"c192\"> prose")))))


(ert-deftest parley-transcript-test-renders-a-task-notification-as-its-summary ()
  "A task notification is one renderer line carrying its summary.

The harness saying that a background shell finished, that a
`Monitor' fired or that a subagent returned is not a turn of the
conversation, and quoted as it stands it puts six lines of XML in
front of the operator as his own words.  The summary is the whole
of what such a record says he can act on, so the line is the
summary and nothing else: the task id, the tool-use id, the
output path and the status are addressed to the agent, and none
of them reaches the buffer.

The line is the renderer's and not anyone's in the conversation,
so it stands in the bullet and the face every line the renderer
wrote stands in."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--notification
             "Background command \"go test ./...\" completed (exit code 0)")
            (parley-transcript-test--user-turn "and what did it say"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 2 (length shown)) shown))))
                   (list (concat "● Background command \"go test ./...\""
                                 " completed (exit code 0)")
                         "❯ and what did it say")))
    (with-current-buffer buffer
      (dolist (absent (list "task-notification" "task-id" "toolu_"
                            "output-file" "<status" "<summary"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t)))
      (goto-char (point-min))
      (should (search-forward "● Background" nil t))
      (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                  'parley-tool-run)))))

(ert-deftest parley-transcript-test-shows-nothing-for-a-summaryless-notification ()
  "A task notification carrying no summary renders nothing at all.

The summary is the whole of what one says, so a notification
without one has nothing to say, and it renders the empty string a
turn that said nothing renders to.  That makes it no break in a
run of tool calls and leaves no blank block where it was: two
calls, the notification, three calls, and one line saying five."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2)
            (parley-transcript-test--notification nil)
            (parley-transcript-test--tool-turn 3))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (equal shown (list "● 5 tool calls")) shown))))
                   (list "● 5 tool calls")))
    (with-current-buffer buffer
      (dolist (absent (list "\n\n\n" "task-notification" "task-id" "toolu_"
                            "output-file" "completed"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))))

(ert-deftest parley-transcript-test-indexes-no-task-notification ()
  "A task notification is not a prompt, so it takes no imenu entry.

It reaches the buffer as the line carrying its summary and the
index holds only the prompt under it: the operator jumping
through that index is looking for what he typed, and the harness
telling his agent that a task finished is not that."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--notification
             "Agent \"review the diff\" completed")
            (parley-transcript-test--user-turn "what did it find"))
    (should (parley-transcript-test--wait
             (lambda ()
               (equal (parley-transcript-test--shown buffer)
                      (list "● Agent \"review the diff\" completed"
                            "❯ what did it find")))))
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "what did it find")))))

(ert-deftest parley-transcript-test-quotes-a-turn-that-mentions-a-notification ()
  "A turn of the operator's that quotes the tag is his own words, tag and all.

The pattern is anchored at the very first character of the text,
so what makes a record a notification is that the harness wrote
the whole of it.  A turn of his that mentions
`<task-notification>' on any line but the first is a turn: quoted
whole, tag and summary alike, and indexed under its first line.

Two of them, and what stands in front of the tag is what tells
them apart from a notification -- a line of his words in the
first, and in the second nothing but the newline of the blank
line he opened with.  A pattern that stepped over whitespace
before the tag would take that second one for the harness's, and
the words it swallowed would be as gone as the ones under the
first."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--user-turn
             (concat "why does this show up as mine\\n"
                     "<task-notification>\\n"
                     "<summary>Monitor fired</summary>\\n"
                     "</task-notification>"))
            (parley-transcript-test--user-turn
             (concat "\\n<task-notification>\\n"
                     "<summary>Monitor fired</summary>\\n"
                     "</task-notification>")))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 7 (length shown)) shown))))
                   (list "❯ why does this show up as mine"
                         "❯ <task-notification>"
                         "❯ <summary>Monitor fired</summary>"
                         "❯ </task-notification>"
                         "❯ <task-notification>"
                         "❯ <summary>Monitor fired</summary>"
                         "❯ </task-notification>")))
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "why does this show up as mine"
                         "<task-notification>")))))

(ert-deftest parley-transcript-test-renders-a-compaction-as-one-line ()
  "A compaction summary renders one line, and none of the summary.

The summary is what the session hands the agent to go on with,
written under the operator's role, and quoted as it stands it is
pages of prose in front of him as his own turn.  An automatic
compaction leaves nothing else in the buffer, so the line is the
only sign it happened -- and it stands between the turns it
happened between."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--user-turn "line the tables up")
            (parley-transcript-test--compaction)
            (parley-transcript-test--user-turn "go on"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 3 (length shown)) shown))))
                   (list "❯ line the tables up"
                         "● Conversation compacted"
                         "❯ go on")))
    (with-current-buffer buffer
      (dolist (absent (list parley-transcript-test--compaction-opening
                            parley-transcript-test--compaction-body
                            "Summary:"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))))

(ert-deftest parley-transcript-test-faces-a-compaction-as-a-renderer-line ()
  "The line a compaction renders to is in the face of the tool-run line.
Nobody in the conversation wrote it, so it stands in the bullet
and the face every line the renderer wrote stands in."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--compaction))
    (should (parley-transcript-test--wait
             (lambda ()
               (equal (parley-transcript-test--shown buffer)
                      (list "● Conversation compacted")))))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "● Conversation compacted" nil t))
      (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                  'parley-tool-run)))))

(ert-deftest parley-transcript-test-quotes-a-turn-that-quotes-a-compaction ()
  "A turn of the operator's opening as a summary does is his own words.
What marks a compaction is the field the transcript writes on
it, so a turn of his quoting the sentence a summary opens with is
quoted and indexed as any turn of his is."
  (skip-unless (executable-find "jq"))
  (let ((quoted (concat "❯ " parley-transcript-test--compaction-opening)))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--user-turn
               parley-transcript-test--compaction-opening))
      (should (parley-transcript-test--wait
               (lambda ()
                 (equal (parley-transcript-test--shown buffer)
                        (list quoted)))))
      ;; The label is cut to `imenu-max-item-length', so the entry is
      ;; told by the line it points at.
      (let ((index (parley-transcript-test--index buffer)))
        (should (= 1 (length index)))
        (should (equal (parley-transcript-test--at buffer (car index))
                       quoted))))))

(defconst parley-transcript-test--message
  "**Merged.** Rebase onto `master`.\nThen run the checks."
  "What one session says to another in these tests: markdown, on two lines.")

(defun parley-transcript-test--message-shape (body)
  "Return the shape BODY takes as an assistant turn's text, its newline and all."
  (parley-transcript-test--shape
   (concat (parley-transcript--fontify body) "\n")))

(defun parley-transcript-test--markdown-p (buffer)
  "Non-nil if BUFFER shows `parley-transcript-test--message' as markdown.
Its bold word in the bold face, and the asterisks around it
hidden: neither a quoted turn nor text left as written carries
either."
  (with-current-buffer buffer
    (goto-char (point-min))
    (and (search-forward "**Merged.**" nil t)
         (eq 'markdown-markup
             (get-text-property (match-beginning 0) 'invisible))
         (memq 'markdown-bold-face
               (ensure-list (get-text-property (+ 2 (match-beginning 0))
                                               'font-lock-face))))))

(ert-deftest parley-transcript-test-renders-a-message-received-while-idle ()
  "A message another session sent to this one while idle is headed and shown.
The harness delivers it as a `user' record it marks injected, and
the peer origin on that record is what makes it a message.  It
renders as a line in the renderer's face naming the session that
sent it, then what that session said, fontified as an assistant
turn is, since it is an agent's words and not the operator's.
The line over the wrapper, the wrapper, the copy of the message
it holds and the paragraph under it reach the buffer nowhere."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--received parley-transcript-test--message))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 3 (length shown)) shown))))
                   (list (concat "● Message from " parley-transcript-test--sender)
                         "**Merged.** Rebase onto `master`."
                         "Then run the checks.")))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   (cons (cons (concat "\n● Message from "
                                       parley-transcript-test--sender "\n\n")
                               'parley-tool-run)
                         (parley-transcript-test--message-shape
                          parley-transcript-test--message))))
    (should (parley-transcript-test--markdown-p buffer))
    (with-current-buffer buffer
      (dolist (absent (list parley-transcript-test--peer-opening
                            parley-transcript-test--copy-line
                            parley-transcript-test--copy-sender
                            "cross-session-message" "cc-socks" "This came from"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))))

(ert-deftest parley-transcript-test-renders-a-message-received-mid-turn ()
  "A message absorbed mid-turn renders as one delivered while idle does.
The turn it arrived in absorbs it as an attachment carrying the
origin an idle session's record carries, so it is headed and
shown the same way.  It is something said, so it ends the run of
calls it arrived in the middle of, and the calls after it start
another.  The wrapper and the copy of the message it holds reach
the buffer nowhere."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2)
            (parley-transcript-test--received-mid-turn
             parley-transcript-test--message)
            (parley-transcript-test--tool-turn 1))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 5 (length shown)) shown))))
                   (list "● 2 tool calls"
                         (concat "● Message from " parley-transcript-test--sender)
                         "**Merged.** Rebase onto `master`."
                         "Then run the checks."
                         "● 1 tool call")))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   `((,(concat "\n● 2 tool calls\n\n● Message from "
                               parley-transcript-test--sender "\n\n")
                      . parley-tool-run)
                     ,@(parley-transcript-test--message-shape
                        parley-transcript-test--message)
                     ("\n● 1 tool call\n" . parley-tool-run))))
    (should (parley-transcript-test--markdown-p buffer))
    (with-current-buffer buffer
      (dolist (absent (list parley-transcript-test--copy-line
                            parley-transcript-test--copy-sender
                            "cross-session-message" "cc-socks"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))))

(ert-deftest parley-transcript-test-renders-a-message-sent-to-another-session ()
  "A `SendMessage' call to another session is headed and shown, and is no call.
It renders as a line in the renderer's face naming the session
the message went to, then what was said, fontified as an
assistant turn is.  It is counted in no run: the run before it
ends at its line and the calls after it start another.

It comes the way a live session writes it, after the line of the
run before it is already in the buffer, so that line is taken
back and written again above the message.  The cut copy of the
message the harness writes beside it reaches the buffer nowhere."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2))
    (should (parley-transcript-test--wait
             (lambda () (equal (parley-transcript-test--shown buffer)
                               (list "● 2 tool calls")))))
    (parley-transcript-test--write
     file (list (parley-transcript-test--send
                 "name" "extended orc watch" parley-transcript-test--message)
                (parley-transcript-test--tool-turn 3)))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 5 (length shown)) shown))))
                   (list "● 2 tool calls"
                         "● Message to extended orc watch"
                         "**Merged.** Rebase onto `master`."
                         "Then run the checks."
                         "● 3 tool calls")))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   `(("\n● 2 tool calls\n\n● Message to extended orc watch\n\n"
                      . parley-tool-run)
                     ,@(parley-transcript-test--message-shape
                        parley-transcript-test--message)
                     ("\n● 3 tool calls\n" . parley-tool-run))))
    (should (parley-transcript-test--markdown-p buffer))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward parley-transcript-test--payload nil t)))))

(ert-deftest parley-transcript-test-renders-a-send-where-it-stands-in-its-record ()
  "A send renders between the calls made before it and the calls made after it.
One record holding a call, the send and two more calls renders a
line saying one call, the message, and a line saying two.  The
two calls after the send are made after it, so the run the send
ends counts neither of them.  A send with nothing said in it
stands in the same place, its line alone."
  (skip-unless (executable-find "jq"))
  (pcase-dolist (`(,message . ,lines) '(("rebase now" "rebase now")
                                        (" \n ")))
    (parley-transcript-test--with-session
        (list (json-serialize
               `((type . "assistant")
                 (message
                  . ((role . "assistant")
                     (content
                      . [((type . "tool_use") (name . "Bash")
                          (input . ((command . "ls"))))
                         ((type . "tool_use") (name . "SendMessage")
                          (input . ((to . "extended orc watch")
                                    (message . ,message)
                                    (recipient_kind . "name"))))
                         ((type . "tool_use") (name . "Bash")
                          (input . ((command . "pwd"))))
                         ((type . "tool_use") (name . "Read")
                          (input . ((file_path . "/x"))))]))))))
      (let ((expected `("● 1 tool call" "● Message to extended orc watch"
                        ,@lines "● 2 tool calls")))
        (should (equal (parley-transcript-test--wait
                        (lambda ()
                          (let ((shown (parley-transcript-test--shown buffer)))
                            (and (= (length expected) (length shown)) shown))))
                       expected))))))

(ert-deftest parley-transcript-test-renders-the-whole-body-of-a-message ()
  "A message's body renders whole, a line the harness writes included.
What the record's text holds outside the origin's `body' is the
harness's, and none of it reaches the buffer.  What the body
holds is what the other session said, even the line the harness
writes over a message it delivers, which a session forwarding a
message it received quotes.  Received while idle and mid-turn,
that line shows once for each, under the line heading it."
  (skip-unless (executable-find "jq"))
  (let ((body (concat parley-transcript-test--peer-opening "\nrebase now"))
        (from (concat "● Message from " parley-transcript-test--sender)))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--received body)
              (parley-transcript-test--received-mid-turn body))
      (should (equal (parley-transcript-test--wait
                      (lambda ()
                        (let ((shown (parley-transcript-test--shown buffer)))
                          (and (= 6 (length shown)) shown))))
                     (list from parley-transcript-test--peer-opening "rebase now"
                           from parley-transcript-test--peer-opening
                           "rebase now"))))))

(ert-deftest parley-transcript-test-heads-a-message-with-nothing-said-in-it ()
  "A message whose text is blank still renders its line, and still ends a run.
Received while idle, received mid-turn and sent, each with
nothing but whitespace said in it: each is the line naming the
other session and nothing under it.  A message passed whatever
it said, and the line is what says so.  The run of calls before
the three ends at the first, and the calls after them start
another, so the buffer is five renderer lines and nothing else."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2)
            (parley-transcript-test--received "  \n")
            (parley-transcript-test--received-mid-turn " ")
            (parley-transcript-test--send "name" "extended orc watch" " \n ")
            (parley-transcript-test--tool-turn 3))
    (let ((from (concat "● Message from " parley-transcript-test--sender)))
      (should (equal (parley-transcript-test--wait
                      (lambda ()
                        (let ((shown (parley-transcript-test--shown buffer)))
                          (and (= 5 (length shown)) shown))))
                     (list "● 2 tool calls" from from
                           "● Message to extended orc watch"
                           "● 3 tool calls")))
      (should (equal (parley-transcript-test--shape
                      (with-current-buffer buffer (buffer-string)))
                     `((,(concat "\n● 2 tool calls\n\n" from "\n\n" from
                                 "\n\n● Message to extended orc watch\n"
                                 "\n● 3 tool calls\n")
                        . parley-tool-run)))))))

(ert-deftest parley-transcript-test-heads-a-message-with-the-whole-name ()
  "The line heading a message names the other session whole, on one line.
A session's directory may end in spaces and may hold a carriage
return or a backspace, and the name is that directory.  The
spaces stay, and either character is shown as the `^M' or `^H'
Emacs shows it as, where comint would otherwise carry it out and
erase the heading in front of it.  Received while idle, received
mid-turn and sent alike."
  (skip-unless (executable-find "jq"))
  (let ((name "foreman /tmp/a\rb\bc  ")
        (shown "foreman /tmp/a^Mb^Hc  "))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--delivered
               (parley-transcript-test--peer-origin "idle" name)
               (parley-transcript-test--copy "idle"))
              (parley-transcript-test--queued
               (parley-transcript-test--peer-origin "working" name)
               (parley-transcript-test--copy "working"))
              (parley-transcript-test--send "name" name "sent"))
      (should (equal (parley-transcript-test--wait
                      (lambda ()
                        (let ((lines (parley-transcript-test--shown buffer)))
                          (and (= 6 (length lines)) lines))))
                     (list (concat "● Message from " shown) "idle"
                           (concat "● Message from " shown) "working"
                           (concat "● Message to " shown) "sent"))))))

(ert-deftest parley-transcript-test-shows-nothing-for-a-hand-back ()
  "A subagent's report to its session renders nothing, peer origin though it has.
It carries `handback', and that is what tells it from a message
another session sent.  Delivered while idle or absorbed mid-turn
it renders the empty string, so the run of calls around it goes
on across it and no line says a message arrived.  The one from a
typed subagent carries the type as its `name', where a session's
name would stand, and renders nothing either, delivered or
absorbed."
  (skip-unless (executable-find "jq"))
  (let* ((report "## Audit\n\nThe guide is stale in three places.")
         (wrapped (concat "<agent-message from=\"aeb877616de729bfb\">\n"
                          "[Subagent hand-back] " report "\n</agent-message>"))
         (delivered (concat parley-transcript-test--peer-opening "\n" wrapped)))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--tool-turn 2)
              (parley-transcript-test--delivered
               (parley-transcript-test--handback-origin report) delivered)
              (parley-transcript-test--queued
               (parley-transcript-test--handback-origin report) wrapped)
              (parley-transcript-test--delivered
               (parley-transcript-test--handback-origin report "general-purpose")
               delivered)
              (parley-transcript-test--queued
               (parley-transcript-test--handback-origin report "general-purpose")
               wrapped)
              (parley-transcript-test--tool-turn 3))
      (should (equal (parley-transcript-test--wait
                      (lambda ()
                        (let ((shown (parley-transcript-test--shown buffer)))
                          (and (equal shown (list "● 5 tool calls")) shown))))
                     (list "● 5 tool calls")))
      (with-current-buffer buffer
        (dolist (absent (list "\n\n\n" "Audit" "stale" "agent-message"
                              "general-purpose" "Message from"))
          (goto-char (point-min))
          (should-not (search-forward absent nil t)))))))

(ert-deftest parley-transcript-test-counts-a-send-to-a-subagent-as-a-call ()
  "A `SendMessage' call to one of the session's own subagents is one more call.
Talking to a subagent is a step of the work, as launching one is,
so the run it stands in goes on across it and counts it, and
nothing it said reaches the buffer: two calls, the send, one
call, and one line saying four."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2)
            (parley-transcript-test--send
             "agent" "a02b55cf3006a3ef4" "look again at the diff")
            (parley-transcript-test--tool-turn 1))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (equal shown (list "● 4 tool calls")) shown))))
                   (list "● 4 tool calls")))
    (with-current-buffer buffer
      (dolist (absent (list "look again" "Message to" "a02b55cf3006a3ef4"))
        (goto-char (point-min))
        (should-not (search-forward absent nil t))))))

(ert-deftest parley-transcript-test-quotes-a-turn-that-quotes-a-message ()
  "A turn of the operator's quoting a message's wrapper is his own words.
What makes a record a message is the origin the harness writes on
it and not the text, so a turn of his that carries the wrapper is
quoted whole, tags and all, and indexed under its first line.
Twice: the wrapper opening the turn, where the harness puts it,
and under a line of his."
  (skip-unless (executable-find "jq"))
  (let ((first (parley-transcript-test--wrapped "is this how it arrives"))
        (second (concat "why is this here\n"
                        (parley-transcript-test--wrapped "hi"))))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--prompt first)
              (parley-transcript-test--prompt second))
      (should (equal (parley-transcript-test--wait
                      (lambda ()
                        (let ((shown (parley-transcript-test--shown buffer)))
                          (and (= 7 (length shown)) shown))))
                     (mapcar (lambda (line) (concat "❯ " line))
                             (split-string (concat first "\n" second) "\n"))))
      (with-current-buffer buffer
        (goto-char (point-min))
        (should-not (search-forward "● " nil t)))
      (should (equal (mapcar (lambda (entry)
                               (parley-transcript-test--at buffer entry))
                             (parley-transcript-test--index buffer))
                     (list (concat "❯ " (car (split-string first "\n")))
                           "❯ why is this here"))))))

(ert-deftest parley-transcript-test-quotes-a-codex-user-turn ()
  "A Codex user message is the operator's turn, quoted and indexed.
Its text is quoted as typed and in his face, and not fontified:
the asterisks he typed stand, and the word between them is his
and no markdown emphasis.  The imenu entry points at it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-rollout
      (list (parley-transcript-test--codex-message
             "user" "list the *files* here"))
    (should (parley-transcript-test--wait
             (lambda ()
               (equal (parley-transcript-test--shown buffer)
                      (list "❯ list the *files* here")))))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "files" nil t))
      (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                  'parley-user)))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index) (list "list the *files* here")))
      (should (equal (parley-transcript-test--at buffer (car index))
                     "❯ list the *files* here")))))

(ert-deftest parley-transcript-test-fontifies-a-codex-assistant-turn ()
  "A Codex assistant message is markdown, fontified from the text of its parts.
Two parts, and both are shown, the second under the first.  It is
no prompt and takes no imenu entry."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-rollout
      (list (parley-transcript-test--codex-message
             "assistant" "**done** now" "and that is all"))
    (should (parley-transcript-test--wait
             (lambda ()
               (equal (parley-transcript-test--shown buffer)
                      (list "**done** now" "and that is all")))))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "done" nil t))
      (should (memq 'markdown-bold-face
                    (ensure-list (get-text-property (match-beginning 0)
                                                    'font-lock-face)))))
    (should-not (parley-transcript-test--index buffer))))

(ert-deftest parley-transcript-test-shows-nothing-for-codex-injected-context ()
  "A user message opening with Codex's injected context renders nothing.
One opening with each of the three tags, at its first character,
and none of them reaches the buffer or the index: what stands
there is the operator's own turn under them, and the index holds
that turn alone.  Rendering nothing, none of them breaks the run
of tool calls it stands in either.

The tag that opens a message of two parts is the first part's,
which is how Codex writes its recommended plugins and its
environment together."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-rollout
      (append
       (list (parley-transcript-test--codex-call "custom_tool_call"))
       (mapcar (lambda (tag)
                 (parley-transcript-test--codex-message
                  "user" (parley-transcript-test--codex-injection tag)))
               parley-transcript-test--codex-tags)
       (list (parley-transcript-test--codex-message
              "user"
              (parley-transcript-test--codex-injection "<recommended_plugins>")
              (parley-transcript-test--codex-injection "<environment_context>"))
             (parley-transcript-test--codex-call "custom_tool_call")
             (parley-transcript-test--codex-message "user" "go on")))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (member "❯ go on" shown) shown))))
                   (list "● 2 tool calls" "❯ go on")))
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "go on")))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward parley-transcript-test--payload nil t)))))

(ert-deftest parley-transcript-test-quotes-a-codex-turn-quoting-injected-context ()
  "A user message with a Codex tag anywhere but its head is the operator's turn.
Each of the three tags after words of his, and two of them after
nothing but whitespace -- the blank line he opened with, and a
space.  A pattern that stepped over whitespace before the tag
would take those two for Codex's, and drop his words with them.
Every one of the five is quoted and indexed as any turn of his
is."
  (skip-unless (executable-find "jq"))
  (let ((tags parley-transcript-test--codex-tags))
    (parley-transcript-test--with-rollout
        (append
         (mapcar (lambda (tag)
                   (parley-transcript-test--codex-message
                    "user" (concat "why is this here " tag)))
                 tags)
         (list (parley-transcript-test--codex-message
                "user" (concat "\n" (nth 0 tags) " after a blank line"))
               (parley-transcript-test--codex-message
                "user" (concat " " (nth 2 tags) " after a space"))))
      (should (equal (parley-transcript-test--wait
                      (lambda ()
                        (let ((shown (parley-transcript-test--shown buffer)))
                          (and (= 5 (length shown)) shown))))
                     (list "❯ why is this here <environment_context>"
                           "❯ why is this here <recommended_plugins>"
                           "❯ why is this here # AGENTS.md instructions"
                           "❯ <environment_context> after a blank line"
                           "❯ # AGENTS.md instructions after a space")))
      (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                     (list "why is this here <environment_context>"
                           "why is this here <recommended_plugins>"
                           "why is this here # AGENTS.md instructions"
                           "<environment_context> after a blank line"
                           "# AGENTS.md instructions after a space"))))))

(ert-deftest parley-transcript-test-shows-nothing-for-a-codex-developer-message ()
  "A Codex developer message renders nothing and takes no imenu entry.
Every one is Codex's own instructions, so its role decides and
not its text: the one in the middle of the run opens with no tag
at all, and is still not shown, and is no break in the run
either."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-rollout
      (list (parley-transcript-test--codex-message
             "developer"
             (concat "<permissions instructions>\n"
                     parley-transcript-test--payload)
             (concat "You are `/root`, the primary agent. "
                     parley-transcript-test--payload))
            (parley-transcript-test--codex-message "user" "start")
            (parley-transcript-test--codex-call "custom_tool_call")
            (parley-transcript-test--codex-message
             "developer"
             (concat "Keep going. " parley-transcript-test--payload))
            (parley-transcript-test--codex-call "custom_tool_call"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (member "● 2 tool calls" shown) shown))))
                   (list "❯ start" "● 2 tool calls")))
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "start")))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should-not (search-forward parley-transcript-test--payload nil t)))))

(ert-deftest parley-transcript-test-counts-each-codex-call-item-as-one-call ()
  "Each of the six call items is one call in the line a run collapses to.
A `custom_tool_call', which is the call Codex writes, is a line
saying one call, and the line is rewritten as the other five
arrive -- each between the reasoning before it and the output
after it, neither of which is a call or a break in the run.  The
answer the agent gave once it was done stands under the line
saying six."
  (skip-unless (executable-find "jq"))
  (let ((reasoning (parley-transcript-test--codex-line
                    "response_item"
                    `((type . "reasoning") (summary . [])
                      (encrypted_content . ,parley-transcript-test--payload)))))
    (parley-transcript-test--with-rollout
        (list (parley-transcript-test--codex-message "user" "go")
              reasoning
              (parley-transcript-test--codex-call "custom_tool_call")
              (parley-transcript-test--codex-output))
      (should (parley-transcript-test--wait
               (lambda ()
                 (equal (parley-transcript-test--shown buffer)
                        (list "❯ go" "● 1 tool call")))))
      (parley-transcript-test--write
       file (apply #'append
                   (mapcar (lambda (type)
                             (list reasoning
                                   (parley-transcript-test--codex-call type)
                                   (parley-transcript-test--codex-output)))
                           (cdr parley-transcript-test--codex-calls))))
      (should (parley-transcript-test--wait
               (lambda ()
                 (equal (parley-transcript-test--shown buffer)
                        (list "❯ go" "● 6 tool calls")))))
      (parley-transcript-test--write
       file (list (parley-transcript-test--codex-message
                   "assistant" "Six of them.")))
      (should (equal (parley-transcript-test--wait
                      (lambda ()
                        (let ((shown (parley-transcript-test--shown buffer)))
                          (and (= 3 (length shown)) shown))))
                     (list "❯ go" "● 6 tool calls" "Six of them.")))
      (with-current-buffer buffer
        (goto-char (point-min))
        (should-not (search-forward parley-transcript-test--payload nil t))))))


;;; The buffer

(ert-deftest parley-transcript-test-opens-a-comint-buffer ()
  "The command opens a live comint buffer for a session record."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (with-current-buffer buffer
      (should (derived-mode-p 'comint-mode))
      (should (eq major-mode 'parley-transcript-mode))
      (should (process-live-p (get-buffer-process buffer)))
      (should (equal (plist-get parley-buffer-session :transcript) file))
      ;; In the session's own directory, so that what the operator does
      ;; here happens where the session he is reading is working.
      (should (equal default-directory
                     (file-name-as-directory temporary-file-directory))))))

(ert-deftest parley-transcript-test-reads-a-session-when-called-with-none ()
  "Called as a command with nothing in hand, it reads a session first.
It reads it with `parley-read-session', which is the reader the
switcher falls back to as well, so what the minibuffer offers is
a row of that one's making -- the name, the status with the read
only mark, and the window.  The record that row resolves to is
what the buffer ends up following."
  (skip-unless (executable-find "jq"))
  (let* ((session (parley-transcript-test--session
                   "test" parley-transcript-test--lines))
         (file (plist-get session :transcript))
         (offered nil)
         (buffer nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'parley-sessions) (lambda () (list session)))
                    ((symbol-function 'completing-read)
                     (lambda (_prompt collection &rest _)
                       (setq offered (all-completions "" collection))
                       (car offered))))
            (save-window-excursion (call-interactively #'parley-transcript)))
          (should (equal offered
                         (list (parley-session-row
                                (parley-session-fields session)))))
          (should (= 1 (length (parley-transcript-test--buffers))))
          (setq buffer (car (parley-transcript-test--buffers)))
          (should (eq (buffer-local-value 'parley-buffer-session buffer)
                      session)))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-file file))))

(ert-deftest parley-transcript-test-shows-a-session-in-the-selected-window ()
  "The transcript replaces the buffer of the window the operator is in.

The frame is split first, because a frame of one window cannot
tell the two ways of showing a buffer apart.  Under `emacs -Q
--batch' it is about 80 by 25, under both
`split-height-threshold' and `split-width-threshold', so
`display-buffer' can pop no window up and reuses the only window
there is -- and over that frame `pop-to-buffer' passes as well.
Given a second window it takes that one instead, which is the
window holding whatever the operator was reading beside the
session he asked for."
  (skip-unless (executable-find "jq"))
  (let* ((session (parley-transcript-test--session
                   "test" parley-transcript-test--lines))
         (file (plist-get session :transcript))
         (elsewhere (get-buffer-create "*parley-transcript-test-elsewhere*"))
         (buffer nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let* ((here (selected-window))
                 (other (split-window)))
            (set-window-buffer other elsewhere)
            (parley-transcript session)
            (should (= 1 (length (parley-transcript-test--buffers))))
            (setq buffer (car (parley-transcript-test--buffers)))
            (should (eq (selected-window) here))
            (should (eq (window-buffer here) buffer))
            (should (eq (window-buffer other) elsewhere))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (kill-buffer elsewhere)
      (delete-file file))))

(ert-deftest parley-transcript-test-names-two-sessions-of-one-name-apart ()
  "Two live sessions reported under one name get two buffer names.

`claude agents' names a session after the directory it was
started in, so sessions in sibling worktrees come back under the
same name and the name alone cannot say which buffer is whose.
Nor can where a session's pane is on its own: two live sessions
share a pane, and so a location, when the session running in it
is suspended and another is started there, which is `same' and
`sharing' below.  What ends every name is therefore the session
id, the one thing two records cannot both carry -- and a session
with no location is named by that alone.  Two have none: `gone',
whose pane tmux no longer reports because the window closed under
it, and `outside', which was started outside tmux and never had a
pane at all.

Whole, and not a head of it: `same' and `sharing' agree on their
name, their location and the first eight characters of their id,
so a name built from a prefix is one name for two live sessions.

No name carries the pane id its location was resolved from.  That
is what `tmux send-keys -t' takes, the record keeps it for that,
and a buffer name with one in it reads as a name with a stray
format directive in it.  `app%8e' is not one: a tmux session name
may carry a `%' -- tmux 3.2a sanitises `:' and `.' in one and
nothing else -- and the location is printed as tmux prints it.

This needs no session to be running, which is why it is the one
test here that does not start a pipeline."
  (parley-fixtures-with-pane-locations
    (let* ((one (list :name "orc-w1" :pane "%61"
                      :session-id "1111ffff-0000-4000-8000-000000000001"))
           (two (list :name "orc-w1" :pane "%62"
                      :session-id "2222ffff-0000-4000-8000-000000000002"))
           (same (list :name "shared" :pane "%23"
                       :session-id "44444444-0000-4000-8000-000000000004"))
           (sharing (list :name "shared" :pane "%23"
                          :session-id "44444444-ffff-4000-8000-000000000005"))
           (gone (list :name "orc-w1" :pane "%99"
                       :session-id "5555ffff-0000-4000-8000-000000000006"))
           (outside (list :name "orc-w1" :pane nil
                          :session-id "9a5a5635-26c3-4705-b06e-4dc108d75439"))
           (unnamed (list :name nil :pane nil
                          :session-id "7c1d0f9a-0000-4000-8000-000000000003"))
           (names (mapcar #'parley-transcript--buffer-name
                          (list one two same sharing gone outside unnamed))))
      (should (equal names
                     '("*parley: orc-w1 orc-b3743fe3:2.0 1111ffff-0000-4000-8000-000000000001*"
                       "*parley: orc-w1 orc-b3743fe3:3.1 2222ffff-0000-4000-8000-000000000002*"
                       "*parley: shared app%8e:1.0 44444444-0000-4000-8000-000000000004*"
                       "*parley: shared app%8e:1.0 44444444-ffff-4000-8000-000000000005*"
                       "*parley: orc-w1 5555ffff-0000-4000-8000-000000000006*"
                       "*parley: orc-w1 9a5a5635-26c3-4705-b06e-4dc108d75439*"
                       "*parley: unnamed 7c1d0f9a-0000-4000-8000-000000000003*")))
      (dolist (session (list one two same sharing gone outside unnamed))
        (let ((pane (plist-get session :pane)))
          (should-not
           (and pane (string-match-p
                      (regexp-quote pane)
                      (parley-transcript--buffer-name session))))))
      (should (equal (length (delete-dups (copy-sequence names))) 7)))))

(ert-deftest parley-transcript-test-one-buffer-per-session ()
  "A session gets one buffer however often the command is called.
Two sessions get one each even when they share a name, which two
in sibling worktrees do: what tells the buffers apart is the
session id each records, and looking them up by name would give
the second session the first one's buffer -- or, since the name
is then taken, a fresh buffer and a fresh pipeline every time it
was asked for."
  (skip-unless (executable-find "jq"))
  (let ((one (parley-transcript-test--session
              "shared" parley-transcript-test--lines))
        (two (parley-transcript-test--session
              "shared" parley-transcript-test--lines))
        (buffers nil))
    (unwind-protect
        (progn
          (dolist (session (list one two two one two))
            (save-window-excursion (parley-transcript session)))
          (setq buffers (parley-transcript-test--buffers))
          (should (= 2 (length buffers)))
          (should (equal (sort (mapcar
                                (lambda (buffer)
                                  (plist-get (buffer-local-value
                                              'parley-buffer-session buffer)
                                             :session-id))
                                buffers)
                               #'string<)
                         (sort (list (plist-get one :session-id)
                                     (plist-get two :session-id))
                               #'string<))))
      (mapc #'kill-buffer buffers)
      (delete-file (plist-get one :transcript))
      (delete-file (plist-get two :transcript)))))

(ert-deftest parley-transcript-test-a-row-is-drawn-open-over-its-buffer ()
  "The row of a session with a buffer has its whole name column drawn open.
The two sessions here share a name and a status and have no
pane, so they draw one row, and the fallback offers the second
under a number; which is which is the order they are listed in.
One of them has a buffer, opened by `parley-transcript' itself,
and its row in the `completing-read' fallback has its name
column -- padding and all -- in `parley-row-name-open'.  The
other has none and its row has it in `parley-row-name'.

The records the rows are built from are fresh copies, as
`parley-sessions' returns them every time, so the buffer is found
by the id its record carries and not by the record being the one
it was opened with.  The buffer found is the one switching to the
session reuses, and once it is killed the row is plain again."
  (skip-unless (executable-find "jq"))
  (let ((opened (parley-transcript-test--session
                 "orc-b3" parley-transcript-test--lines))
        (other (parley-transcript-test--session
                "orc-b3" parley-transcript-test--lines))
        (buffer nil))
    (cl-flet ((name-face (session)
                ;; The face over the name column of SESSION's row, or
                ;; nil if that column is not one face across all
                ;; seventy.
                (let ((offered nil))
                  (cl-letf (((symbol-function 'parley-sessions)
                             (lambda ()
                               (list (copy-sequence opened)
                                     (copy-sequence other))))
                            ((symbol-function 'completing-read)
                             (lambda (_prompt collection &rest _)
                               (setq offered (all-completions "" collection))
                               (car offered))))
                    (parley-read-session))
                  (let ((row (nth (if (eq session opened) 0 1) offered)))
                    (and (equal (next-single-property-change 0 'face row) 70)
                         (get-text-property 0 'face row))))))
      (unwind-protect
          (progn
            (save-window-excursion (parley-transcript opened))
            (should (= 1 (length (parley-transcript-test--buffers))))
            (setq buffer (car (parley-transcript-test--buffers)))
            (should (eq (name-face opened) 'parley-row-name-open))
            (should (eq (name-face other) 'parley-row-name))
            (should (eq (parley-session-buffer (copy-sequence opened)) buffer))
            (should (eq (parley-transcript--buffer (copy-sequence opened))
                        buffer))
            (should-not (parley-session-buffer other))
            (kill-buffer buffer)
            (should (eq (name-face opened) 'parley-row-name)))
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (delete-file (plist-get opened :transcript))
        (delete-file (plist-get other :transcript))))))

(ert-deftest parley-transcript-test-keeps-the-pipeline-for-a-newer-record ()
  "Called again for a session it follows, the buffer keeps its pipeline.
The second call hands over a record of its own -- the same
session as `claude agents' reports it a moment later -- so
finding the buffer by the record rather than by the session it
names would open a second one.  The process is the one the first
call started, so the history already in the buffer is still there
and no second pipeline runs, and the record the buffer follows is
the newer one, because what `claude agents' said goes stale."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (let ((process (get-buffer-process buffer))
          (again (plist-put (copy-sequence
                             (buffer-local-value 'parley-buffer-session
                                                 buffer))
                            :status "busy")))
      (should (process-live-p process))
      (save-window-excursion (parley-transcript again))
      (should (equal (parley-transcript-test--buffers) (list buffer)))
      (should (eq (get-buffer-process buffer) process))
      (should (process-live-p process))
      (should (eq (buffer-local-value 'parley-buffer-session buffer)
                  again)))))


;;; The session's live status

;; The buffer reads the session's own file, so the fixture is that
;; file, in a directory of its own.  The pid in it is this Emacs, which
;; is the pid `parley-transcript-test--session' gives a record, and the
;; session id is `file', because that record's transcript is its id.

(defun parley-transcript-test--status (buffer)
  "Return the status BUFFER holds."
  (buffer-local-value 'parley-transcript-status buffer))

(ert-deftest parley-transcript-test-holds-what-the-session-file-says ()
  "The buffer holds the status its session's file gives it, and follows it.
Nothing announces a change, so what the buffer holds after the
file has been written again is what the tick found there.  The
record the buffer was opened with says `idle' throughout and the
file never does, so a buffer holding the record's status would
hold `idle' at both of the reads below.

And nothing is read at all for a buffer no window is showing:
before the buffer is put in a window it stays at `unknown' with a
file beside it saying otherwise."
  (skip-unless (executable-find "jq"))
  (parley-fixtures-with-sessions-directory
    (parley-transcript-test--with-session parley-transcript-test--lines
      (parley-fixtures-write-session-file (emacs-pid) file "busy")
      (parley-transcript--read-status buffer)
      (should (eq (parley-transcript-test--status buffer) 'unknown))
      (set-window-buffer (selected-window) buffer)
      (should (parley-transcript-test--wait
               (lambda ()
                 (eq (parley-transcript-test--status buffer) 'working))))
      (parley-fixtures-write-session-file (emacs-pid) file "waiting")
      (should (parley-transcript-test--wait
               (lambda ()
                 (eq (parley-transcript-test--status buffer) 'waiting)))))))

(ert-deftest parley-transcript-test-kill-stops-the-status-tick ()
  "Killing the buffer cancels every timer that has read its status.
The tick is the buffer's own, so there is nothing else to stop.

Reentering the major mode is where one gets left behind: the mode
is what starts a tick, and every buffer-local binding it does not
keep is cleared on the way in -- so the second tick would be
started with nothing left naming the first, and killing the
buffer would cancel the second alone."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (let ((first (buffer-local-value 'parley-transcript--status-timer buffer)))
      (should (memq first timer-list))
      (with-current-buffer buffer (parley-transcript-mode))
      (let ((second (buffer-local-value 'parley-transcript--status-timer buffer)))
        (should-not (eq first second))
        (should (memq second timer-list))
        (kill-buffer buffer)
        (should-not (memq first timer-list))
        (should-not (memq second timer-list))))))


;;; The header line

(defun parley-transcript-test--header (buffer)
  "Return the line BUFFER shows at its top, by evaluating its own format.
`format-mode-line' returns the empty string under `emacs -Q
--batch', there being no frame to format a line for, so the
`:eval' form the buffer carries is evaluated here instead -- in
the buffer, which is what redisplay does with it.  Read off the
buffer rather than named, so a mode that stopped installing the
line fails every test below."
  (with-current-buffer buffer
    (should (eq (car header-line-format) :eval))
    (substring-no-properties (eval (cadr header-line-format) t))))

(defun parley-transcript-test--header-for (session status)
  "Return the line a transcript buffer following SESSION at STATUS shows."
  (with-temp-buffer
    (parley-transcript-mode)
    (setq parley-buffer-session session
          parley-transcript-status status)
    (parley-transcript-test--header (current-buffer))))

(defconst parley-transcript-test--in-pane
  (list :name "orc-w1" :pane "%61" :cwd "/home/me/worktrees/orc-w1"
        :session-id "1111ffff-0000-4000-8000-000000000001")
  "A session record living in a tmux pane, for the lines below.
Its working directory is one no line may carry: inside the buffer
that is `default-directory', and a header line repeating it
spends a line on what the buffer already is.")

(ert-deftest parley-transcript-test-header-line-names-the-session-and-its-state ()
  "The header line names the session, what it is doing and where its pane is.

All four states are told apart in words, and waiting is a word of
its own: it is the state that wants the operator, and a line
drawing it as a shade of idle would say nothing about the one
session he has to answer.  The cell in front of the prompt says
that something is working, in one column, where he is typing;
this says which session and what it is doing, wherever in the
buffer he is.

A session `claude agents' named none shows the placeholder a
switcher row shows for it, and the mark saying a session cannot
be typed into is read from the record having no pane -- a
background agent and a session started outside tmux both have
none, and `:kind' names only the first.

The location is where tmux last said the record's pane is, which
it was asked when the buffer was named.  A pane it said nothing
for shows no location at all and never the pane id, which locates
nothing the operator can act on."
  (parley-fixtures-with-pane-locations
    (let ((unnamed (list :name nil :pane nil :cwd "/home/me/worktrees/orc-w1"
                         :session-id "7c1d0f9a-0000-4000-8000-000000000003"))
          (moved (plist-put (copy-sequence parley-transcript-test--in-pane)
                            :pane "%99")))
      ;; What names the buffer is the tag, and the tag is what asks tmux.
      (parley-session-tag parley-transcript-test--in-pane)
      (should (equal (mapcar (lambda (status)
                               (parley-transcript-test--header-for
                                parley-transcript-test--in-pane status))
                             '(working waiting idle unknown))
                     '("orc-w1  working  orc-b3743fe3:2.0"
                       "orc-w1  waiting  orc-b3743fe3:2.0"
                       "orc-w1  idle  orc-b3743fe3:2.0"
                       "orc-w1  unknown  orc-b3743fe3:2.0")))
      (should (equal (parley-transcript-test--header-for unnamed 'idle)
                     "unnamed  idle  [RO]"))
      (should (equal (parley-transcript-test--header-for moved 'working)
                     "orc-w1  working"))
      (dolist (line (list (parley-transcript-test--header-for
                           parley-transcript-test--in-pane 'working)
                          (parley-transcript-test--header-for unnamed 'idle)
                          (parley-transcript-test--header-for moved 'working)))
        (should-not (string-match-p (regexp-quote "%99") line))
        (should-not (string-match-p (regexp-quote "worktrees") line))))))

(ert-deftest parley-transcript-test-header-line-carries-no-vendor-mark ()
  "The header line of a Codex session carries no mark saying it is one.
The minibuffer reader marks a Codex row, because one list has no
header to say which CLI a row runs.  The header line takes its
mark from `parley-session-mark', as a sallet row does, and that
gives a session with a pane none."
  (parley-fixtures-with-pane-locations
    (let ((session (list :vendor 'codex :name "triage" :pane "%64"
                         :cwd "/srv/orc/trees/worker-3/orc"
                         :session-id "019a4a3c-5d10-7c42-9e2a-5d1c0b6f8a21")))
      (parley-session-tag session)
      (should (equal (parley-transcript-test--header-for session 'working)
                     "triage  working  orc-b3743fe3:4.0")))))

(ert-deftest parley-transcript-test-header-line-asks-tmux-nothing ()
  "Drawing the header line runs no subprocess, whatever tmux was asked.
`parley-session-tag' asks tmux when nothing has asked it since the
sessions were listed, and asking is a `tmux list-panes -a' -- from
redisplay, in every transcript buffer on screen, every time
`parley-sessions' drops the answer.  So the lookup is bare: a line
drawn before tmux has been asked shows no location rather than
asking tmux for one.

The tmux standing in here would answer for the record's pane, so
a line that asked it would carry the location -- and what it was
asked is counted besides, because a line that asked and then
dropped the answer would carry none."
  (parley-fixtures-with-pane-locations
    (should (equal (parley-transcript-test--header-for
                    parley-transcript-test--in-pane 'working)
                   "orc-w1  working"))
    (should-not parley-fixtures-asked)))

(ert-deftest parley-transcript-test-header-line-follows-the-live-status ()
  "A real transcript buffer carries the line, and it says what is true now.
The record the buffer was opened with says `idle' throughout and
the session's own file never does, so a line built from that
record would read `idle' at both of the reads below."
  (skip-unless (executable-find "jq"))
  (parley-fixtures-with-sessions-directory
    (parley-transcript-test--with-session parley-transcript-test--lines
      (should (equal (parley-transcript-test--header buffer)
                     "test  unknown  [RO]"))
      (set-window-buffer (selected-window) buffer)
      (parley-fixtures-write-session-file (emacs-pid) file "busy")
      (should (parley-transcript-test--wait
               (lambda ()
                 (equal (parley-transcript-test--header buffer)
                        "test  working  [RO]"))))
      (parley-fixtures-write-session-file (emacs-pid) file "waiting")
      (should (parley-transcript-test--wait
               (lambda ()
                 (equal (parley-transcript-test--header buffer)
                        "test  waiting  [RO]")))))))

(defun parley-transcript-test--header-becomes (buffer line)
  "Wait for BUFFER's header line to say LINE, and say whether it did."
  (parley-transcript-test--wait
   (lambda () (equal (parley-transcript-test--header buffer) line))))

(ert-deftest parley-transcript-test-header-line-counts-a-task-as-it-launches ()
  "A background shell or a subagent joins the count when its launch arrives.
Each of the three ways the harness words a shell going to the
background counts as one more shell, and a subagent is counted
apart from them.  What the launch carried stays off the line: not
the id, and not the path the output is written to."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--user-turn "go"))
    (should (parley-transcript-test--wait
             (lambda () (equal (parley-transcript-test--shown buffer)
                               (list "❯ go")))))
    (should (equal (parley-transcript-test--header buffer)
                   "test  unknown  [RO]"))
    (cl-loop for wording in parley-transcript-test--shell-launches
             for id in '("blyeiflqe" "b11qzpn54" "b8hzi3m6z")
             for line in '("test  unknown  1 background shell  [RO]"
                           "test  unknown  2 background shells  [RO]"
                           "test  unknown  3 background shells  [RO]")
             do (parley-transcript-test--write
                 file (list (parley-transcript-test--shell-launch id wording)))
             (should (parley-transcript-test--header-becomes buffer line)))
    (parley-transcript-test--write
     file (list (parley-transcript-test--agent-launch "a50ad8c674992fc1f")))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  3 background shells  1 subagent  [RO]"))))

(ert-deftest parley-transcript-test-header-line-drops-a-task-at-its-notification ()
  "A task leaves the count when a notification carrying its id arrives.
Wherever the harness wrote it: as a turn of its own, on the queue
alone, or in the attachment a turn absorbed it as.  Each is one
shell's only notification, so each is the one thing that can take
that shell off the line.  A notification for a task nothing
launched here -- a `Monitor', say -- takes nothing off it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--shell-launch "blyeiflqe")
            (parley-transcript-test--shell-launch "b11qzpn54")
            (parley-transcript-test--shell-launch "b8hzi3m6z")
            (parley-transcript-test--agent-launch "a50ad8c674992fc1f"))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  3 background shells  1 subagent  [RO]"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--notification
                 "Monitor event: \"suite finished\"" "birwrrg8x")))
    (should (parley-transcript-test--wait
             (lambda () (member "● Monitor event: \"suite finished\""
                                (parley-transcript-test--shown buffer)))))
    (should (equal (parley-transcript-test--header buffer)
                   "test  unknown  3 background shells  1 subagent  [RO]"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--notification "done" "blyeiflqe")))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  2 background shells  1 subagent  [RO]"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--enqueued
                 (parley-transcript-test--notification-text "done" "b11qzpn54"))))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  1 background shell  1 subagent  [RO]"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--absorbed
                 (parley-transcript-test--notification-text "done" "b8hzi3m6z"))))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  1 subagent  [RO]"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--notification
                 "done" "a50ad8c674992fc1f")))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  [RO]"))))

(ert-deftest parley-transcript-test-header-line-says-nothing-while-nothing-runs ()
  "A session with no task running says nothing about tasks at all.
Not a count of none for either: the line is the one a session
that never launched anything shows.  Every task here was launched
and heard back from before the buffer was opened, and the turn
after them is what says the render pass has read them all."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--shell-launch "blyeiflqe")
            (parley-transcript-test--agent-launch "a50ad8c674992fc1f")
            (parley-transcript-test--notification "done" "blyeiflqe")
            (parley-transcript-test--notification "done" "a50ad8c674992fc1f")
            (parley-transcript-test--user-turn "and now"))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ and now"
                                (parley-transcript-test--shown buffer)))))
    (should (equal (parley-transcript-test--header buffer)
                   "test  unknown  [RO]"))))

(ert-deftest parley-transcript-test-header-line-keeps-the-count-across-a-mode-reentry ()
  "A major mode reentered over the buffer leaves every running task counted.
The pipe has delivered the launches already and does not deliver
them again, so a count cleared with the other buffer-local
bindings would say nothing of a shell and a subagent that are
still running.  The notification arriving after the reentry is
then what takes the shell off, as it would have without one."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--shell-launch "blyeiflqe")
            (parley-transcript-test--agent-launch "a50ad8c674992fc1f"))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  1 background shell  1 subagent  [RO]"))
    (with-current-buffer buffer (parley-transcript-mode))
    (should (equal (parley-transcript-test--header buffer)
                   "test  unknown  1 background shell  1 subagent  [RO]"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--notification "done" "blyeiflqe")))
    (should (parley-transcript-test--header-becomes
             buffer "test  unknown  1 subagent  [RO]"))))

(ert-deftest parley-transcript-test-header-line-never-counts-a-task-that-ended-first ()
  "A shell whose notification came before its launch is never counted.
A shell that finishes at once can be enqueued as done before the
harness writes the result saying it was launched, and the launch
then arriving must not start a task that has already ended."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--enqueued
             (parley-transcript-test--notification-text "done" "bzo35q6ta"))
            (parley-transcript-test--shell-launch "bzo35q6ta")
            (parley-transcript-test--user-turn "and now"))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ and now"
                                (parley-transcript-test--shown buffer)))))
    (should (equal (parley-transcript-test--header buffer)
                   "test  unknown  [RO]"))))



;;; Typing into the pane

;; A real tmux would need a real server, a real pane and a real Claude
;; Code in it before it could say whether the right thing arrived.  The
;; argument vector is the whole of what parley decides, so the argument
;; vector is what these tests capture -- from a `tmux' on `exec-path'
;; that writes down what it was given and nothing else.

(defmacro parley-transcript-test--with-tmux (&rest body)
  "Run BODY with a fake `tmux' first on `exec-path'.
BODY sees `tmux-log', the file every call appends a record to;
`parley-transcript-test--calls' reads them back."
  (declare (indent 0) (debug t))
  `(let* ((directory (make-temp-file "parley-tmux-" t))
          (tmux-log (expand-file-name "log" directory))
          (program (expand-file-name "tmux" directory))
          (exec-path (cons directory exec-path)))
     (unwind-protect
         (progn
           (with-temp-file program
             (insert "#!/bin/sh\n"
                     "{ printf '%s\\n' \"$@\" '--stdin--'\n"
                     "  cat\n"
                     "  printf '%s\\n' '' '--end--'\n"
                     "} >> " (shell-quote-argument tmux-log) "\n"))
           (set-file-modes program #o755)
           ,@body)
       (delete-directory directory t))))

(defun parley-transcript-test--calls (log)
  "Return one record per call in LOG, as (ARGUMENTS . STANDARD-INPUT)."
  (mapcar (lambda (record)
            (let ((halves (split-string record "\n--stdin--\n")))
              (cons (split-string (car halves) "\n" t) (cadr halves))))
          (split-string (with-temp-buffer
                          (insert-file-contents log)
                          (buffer-string))
                        "\n--end--\n" t)))

(defun parley-transcript-test--paste-runs (pane)
  "Return the argument vectors of the three tmux runs pasting a message into PANE.
The text goes into a named paste buffer from standard input,
which is the first run's, the buffer is pasted bracketed and
deleted, and an `Enter' submits it."
  `(("load-buffer" "-b" "parley" "-")
    ("paste-buffer" "-d" "-p" "-b" "parley" "-t" ,pane)
    ("send-keys" "-t" ,pane "Enter")))

(defun parley-transcript-test--pasted (calls)
  "Return what each `load-buffer' run among CALLS read, in order.
CALLS is what `parley-transcript-test--calls' returned."
  (mapcar #'cdr (seq-filter (lambda (call) (equal (caar call) "load-buffer"))
                            calls)))

(defun parley-transcript-test--pane (buffer pane)
  "Tell BUFFER's session that it lives in tmux pane PANE."
  (with-current-buffer buffer
    (setq parley-buffer-session
          (plist-put parley-buffer-session :pane pane))))

(defun parley-transcript-test--submit (buffer text)
  "Type TEXT at BUFFER's prompt and submit it, as the operator would."
  (with-current-buffer buffer
    (goto-char (point-max))
    (insert text)
    (comint-send-input)))

(defun parley-transcript-test--tail (buffer characters)
  "Return the last CHARACTERS characters of BUFFER, properties and all."
  (with-current-buffer buffer
    (buffer-substring (max (point-min) (- (point-max) characters))
                      (point-max))))

(defun parley-transcript-test--shape (string)
  "Return STRING as the runs of `font-lock-face' over it, as (TEXT . FACE).
The shape of a turn is its text and the face on it, so every
other property is dropped: comint marks what it inserts at the
prompt as a field and the render pass marks nothing, and a
comparison of the two has no business failing over that."
  (let ((runs nil)
        (position 0))
    (while (< position (length string))
      (let ((next (or (next-single-property-change position 'font-lock-face
                                                   string)
                      (length string))))
        (push (cons (substring-no-properties string position next)
                    (get-text-property position 'font-lock-face string))
              runs)
        (setq position next)))
    (nreverse runs)))

(ert-deftest parley-transcript-test-pastes-a-line-into-the-pane ()
  "A submitted line reaches the session's pane as one bracketed paste.
It leaves by `comint-input-sender' and not down the process,
whose standard input is a `tail' reading a file and reaches
nobody.  Codex reads a line typed key by key as a paste and the
`Enter' after it as a newline in that paste, so a typed line
stands unsent in its input box; a bracketed paste with the
`Enter' after it is submitted.

The second line ends in a semicolon, which tmux reads at the end
of an argument as the separator between two of its own commands
and drops.  It reads none in what it is given on standard input,
so the line is pasted as it was written, with no backslash in
front of the semicolon -- `select 1;' and not `select 1', which
is a different question."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (with-current-buffer buffer
      (should (eq comint-input-sender #'parley-transcript--send-input)))
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there")
      (parley-transcript-test--submit buffer "select 1;")
      (let ((calls (parley-transcript-test--calls tmux-log)))
        (should (equal (mapcar #'car calls)
                       (append (parley-transcript-test--paste-runs "%7")
                               (parley-transcript-test--paste-runs "%7"))))
        (should (equal (parley-transcript-test--pasted calls)
                       '("hello there" "select 1;")))))))

(ert-deftest parley-transcript-test-pastes-input-with-a-newline-in-it ()
  "Input with a newline in it reaches the pane as one bracketed paste.
`send-keys' would type the newline and the CLI would submit at
it, so a message of three lines would arrive as three messages.
`paste-buffer -p' wraps it in a bracketed paste instead, which
the CLI takes as one paste however many lines it has.

The text goes to tmux on standard input rather than in the
argument vector, and the paste buffer it lands in is named and
deleted on the way out so that the operator's own buffer stack is
where he left it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "first line\nsecond line")
      (let ((calls (parley-transcript-test--calls tmux-log)))
        (should (equal (mapcar #'car calls)
                       (parley-transcript-test--paste-runs "%7")))
        (should (equal (parley-transcript-test--pasted calls)
                       '("first line\nsecond line")))))))

(defun parley-transcript-test--open-line (buffer)
  "Press S-<return> in BUFFER, as the operator does to open a line.
The binding is looked up rather than the command called directly,
because the binding is half of what is under test."
  (with-current-buffer buffer
    (let ((command (key-binding (kbd "S-<return>"))))
      (should command)
      (call-interactively command))))

(defun parley-transcript-test--zone (buffer)
  "Return the input standing unsent in BUFFER.
That is everything past the process mark, which is where
`comint-send-input' reads the input from."
  (with-current-buffer buffer
    (buffer-substring-no-properties
     (process-mark (get-buffer-process buffer))
     (point-max))))

(defun parley-transcript-test--three-lines (buffer)
  "Stand three lines unsent in BUFFER, opening each with S-<return>."
  (with-current-buffer buffer
    (goto-char (point-max))
    (insert "first line"))
  (parley-transcript-test--open-line buffer)
  (with-current-buffer buffer (insert "second line"))
  (parley-transcript-test--open-line buffer)
  (with-current-buffer buffer (insert "third line")))

(ert-deftest parley-transcript-test-opens-a-line-without-submitting ()
  "S-<return> opens a line in the input zone and submits nothing.
The zone is a block the operator may edit before he sends it, and
the only other way to open a line in it is `comint-accumulate'
under `C-c SPC', which nobody guesses.

Nothing having been sent is asserted by the fake tmux never
having been run at all: its log is written by the program itself,
so the file not existing is the strongest form of that claim."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--three-lines buffer)
      (should (equal (parley-transcript-test--zone buffer)
                     "first line\nsecond line\nthird line"))
      (should-not (file-exists-p tmux-log)))))

(ert-deftest parley-transcript-test-sends-the-whole-zone-from-inside-it ()
  "The whole input zone goes as one message however point stands in it.
comint is not line oriented on the way out: unsent input carries
no `field' property, so `comint-eol-on-send' moves point to the
end of the buffer and `comint-send-input' hands
`comint-input-sender' everything from the process mark as one
string.  Measured against Emacs 28.2, which is why the send is
driven with point on the second of three lines and two lines of
text standing after it.

One paste and not three is what says the three lines arrived as
one string, since every string submitted is one paste and the
text tmux was given on standard input is that string."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--three-lines buffer)
      (with-current-buffer buffer
        (goto-char (point-max))
        (search-backward "second line")
        (forward-char 3)
        (should (equal (buffer-substring-no-properties (point) (point-max))
                       "ond line\nthird line"))
        (comint-send-input))
      (let ((calls (parley-transcript-test--calls tmux-log)))
        (should (equal (mapcar #'car calls)
                       (parley-transcript-test--paste-runs "%7")))
        (should (equal (cdar calls)
                       "first line\nsecond line\nthird line"))))))

(ert-deftest parley-transcript-test-says-a-session-without-a-pane-is-read-only ()
  "Submitting in a buffer whose session has no pane says so and sends nothing.
A session started outside tmux inherited no TMUX_PANE, so there
is no terminal to type into and the buffer can only be read.  A
silent no-op would look exactly like a message that had been
sent, which is the worst thing this could do."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (should-not (plist-get (buffer-local-value 'parley-buffer-session buffer)
                           :pane))
    (parley-transcript-test--with-tmux
      (let ((signalled (should-error
                        (parley-transcript-test--submit buffer "hello there")
                        :type 'user-error)))
        (should (string-match-p "read only" (cadr signalled))))
      (should-not (file-exists-p tmux-log)))))

(ert-deftest parley-transcript-test-names-a-session-without-a-pane-as-every-display-does ()
  "The error for a session with no pane names it by `parley-session-name'.
A session `claude agents' named none is shown everywhere else
under `parley-session-no-name', and an error naming it by its
session id names it as no other display does."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-record
      (parley-transcript-test--session nil parley-transcript-test--lines)
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--with-tmux
      (let ((message (cadr (should-error
                            (parley-transcript-test--submit buffer "hello there")
                            :type 'user-error))))
        (should (string-match-p (regexp-quote parley-session-no-name) message))
        (should-not (string-match-p
                     (regexp-quote (plist-get session :session-id)) message))))))

(ert-deftest parley-transcript-test-quotes-what-was-submitted-at-the-prompt ()
  "A line submitted at the prompt stands in the buffer as a rendered turn does.
`comint-send-input' inserts what the operator submitted itself,
before the sender runs and without passing the render pass, so
what lands is raw text under `comint-highlight-input'.  The
sender rewrites it into the block a `user' record renders to: the
blank line it opens with, the quote, and `parley-user'.

The transcript then delivers that message twice.  The first is
the echo and is dropped; the second was typed at the pane and is
rendered -- so the buffer ends with the two renderings side by
side and the comparison is one assertion.  Which is what keeps
them from drifting apart, and the literal shape is what keeps
that comparison from being satisfied by two identical wrongs."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there"))
    (should (equal (parley-transcript-test--shape
                    (parley-transcript-test--tail buffer 15))
                   '(("\n" . nil) ("❯ " . parley-user-marker)
                     ("hello there\n" . parley-user))))
    (with-current-buffer buffer
      (should-not (text-property-any (point-min) (point-max) 'font-lock-face
                                     'comint-highlight-input)))
    (parley-transcript-test--write
     file (make-list 2 (parley-transcript-test--user-turn "hello there")))
    (should (parley-transcript-test--wait
             (lambda () (= 2 (seq-count (lambda (line) (equal line "❯ hello there"))
                                        (parley-transcript-test--shown buffer))))))
    (should (equal (parley-transcript-test--shape
                    (parley-transcript-test--tail buffer 30))
                   '(("\n" . nil) ("❯ " . parley-user-marker)
                     ("hello there\n" . parley-user)
                     ("\n" . nil) ("❯ " . parley-user-marker)
                     ("hello there\n" . parley-user))))))

(ert-deftest parley-transcript-test-quotes-every-line-of-what-was-submitted ()
  "A submission of several lines is quoted on every one of them.
A `user' record of several lines is, and the two are the same
turn seen from two sides: the block the sender writes for what
the operator submitted here is compared against the block the
render pass writes for the same message coming back."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "first line\nsecond line"))
    (parley-transcript-test--write
     file (make-list 2 (parley-transcript-test--user-turn
                        "first line\\nsecond line")))
    (should (parley-transcript-test--wait
             (lambda () (= 2 (seq-count (lambda (line) (equal line "❯ second line"))
                                        (parley-transcript-test--shown buffer))))))
    (should (equal (parley-transcript-test--shape
                    (parley-transcript-test--tail
                     buffer (* 2 (length "\n❯ first line\n❯ second line\n"))))
                   '(("\n" . nil)
                     ("❯ " . parley-user-marker) ("first line\n" . parley-user)
                     ("❯ " . parley-user-marker) ("second line\n" . parley-user)
                     ("\n" . nil)
                     ("❯ " . parley-user-marker) ("first line\n" . parley-user)
                     ("❯ " . parley-user-marker)
                     ("second line\n" . parley-user))))))

(ert-deftest parley-transcript-test-faces-the-blank-line-over-a-turn-under-a-run ()
  "A turn submitted under a renderer line opens with a blank line in its face.
The block the sender writes is the next one under that line, so
it is the sender that faces the newline the block opens with, as
the render pass does for a block of its own."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--tool-turn 2))
    (should (parley-transcript-test--wait
             (lambda () (member "● 2 tool calls"
                                (parley-transcript-test--shown buffer)))))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there"))
    (should (equal (parley-transcript-test--shape
                    (with-current-buffer buffer (buffer-string)))
                   '(("\n● 2 tool calls\n\n" . parley-tool-run)
                     ("❯ " . parley-user-marker)
                     ("hello there\n" . parley-user))))))

(ert-deftest parley-transcript-test-does-not-render-its-own-echo ()
  "A message sent from the prompt is not shown again when it comes back.
The sender has already put it in the buffer, and the session
writes the same message to its transcript seconds later; without
the guard every prompt appears twice.

The turn that follows it is what says the transcript's copy went
by: it is behind the message in the file, so a buffer holding it
is a buffer that has seen the message too."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "hello there")
                (parley-transcript-test--text-turn "of course")))
    (should (parley-transcript-test--wait
             (lambda () (member "of course"
                                (parley-transcript-test--shown buffer)))))
    (should (= 1 (seq-count (lambda (line) (equal line "❯ hello there"))
                            (parley-transcript-test--shown buffer))))))

(ert-deftest parley-transcript-test-drops-an-echo-across-a-mode-reentry ()
  "A message in flight is shown once, a major mode reentered while it was.
What was sent is in the buffer already and stays there over the
reentry, so the transcript's copy arriving after it is still this
buffer's own echo, and showing it would show the prompt twice."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there"))
    (with-current-buffer buffer (parley-transcript-mode))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "hello there")
                (parley-transcript-test--text-turn "of course")))
    (should (parley-transcript-test--wait
             (lambda () (member "of course"
                                (parley-transcript-test--shown buffer)))))
    (should (= 1 (seq-count (lambda (line) (equal line "❯ hello there"))
                            (parley-transcript-test--shown buffer))))))

(ert-deftest parley-transcript-test-does-not-render-a-command-twice ()
  "A slash command submitted at the prompt appears once and not twice.

The transcript's copy of it is three tags around what he typed,
and `parley-transcript--echoed-p' recognises a copy by comparing
the text that was sent -- so the copy has to be unwrapped before
it is compared or it matches nothing and the turn stands in the
buffer a second time.

The turn that follows it is what says the copy went by: it is
behind the message in the file, so a buffer holding it is a
buffer that has seen the copy too."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit
       buffer "/one so what's the actual fix then"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--command-turn
                 "/one" "so what's the actual fix then")
                (parley-transcript-test--text-turn "of course")))
    (should (parley-transcript-test--wait
             (lambda () (member "of course"
                                (parley-transcript-test--shown buffer)))))
    (let ((shown (parley-transcript-test--shown buffer))
          (quoted "❯ /one so what's the actual fix then"))
      ;; Once, and as the line he typed.  The count on its own is
      ;; satisfied by a copy rendered as its three tags, which is no
      ;; line it looks at; the two lines on their own are satisfied by
      ;; a second copy of the line, which is what stands above the
      ;; answer when the guard misses it.
      (should (= 1 (seq-count (lambda (line) (equal line quoted)) shown)))
      (should (equal (last shown 2) (list quoted "of course"))))))

(ert-deftest parley-transcript-test-does-not-render-a-bash-command-twice ()
  "A `!' command submitted at the prompt appears once and not twice.

Its transcript copy is the `<bash-input>' tag around what
followed the `!', so it matches what was sent only once it has
been unwrapped into the line he typed.  The output that follows
it is what says the copy went by, and is the line under the one
copy of the command -- a copy rendered as its tags would stand
between the two."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "! git status --short"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--bash-input " git status --short")
                (parley-transcript-test--bash-output "?? notes.org" "")))
    (should (parley-transcript-test--wait
             (lambda () (member "?? notes.org"
                                (parley-transcript-test--shown buffer)))))
    (let ((shown (parley-transcript-test--shown buffer))
          (quoted "❯ ! git status --short"))
      (should (= 1 (seq-count (lambda (line) (equal line quoted)) shown)))
      (should (equal (last shown 2) (list quoted "?? notes.org"))))))

(ert-deftest parley-transcript-test-does-not-render-a-pasted-echo-twice ()
  "A message whose transcript copy comes back as a paste appears once.

Every message is sent as a bracketed paste, so its copy can
arrive as one pasted block, a single line as well as several.
`parley-transcript--echoed-p' recognises a
copy by the text that was sent, so the block has to come off
before it compares or the copy matches nothing and stands in the
buffer a second time, tags and all.  One message of each shape.

The turn that follows them is what says the copies went by."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there")
      (parley-transcript-test--submit buffer "first line\nsecond line"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--prompt
                 (parley-transcript-test--paste "hello there" "d228"))
                (parley-transcript-test--prompt
                 (parley-transcript-test--paste "first line\nsecond line"))
                (parley-transcript-test--text-turn "of course")))
    (should (parley-transcript-test--wait
             (lambda () (member "of course"
                                (parley-transcript-test--shown buffer)))))
    (let ((shown (parley-transcript-test--shown buffer)))
      ;; Each line once, and the answer straight under the second
      ;; message: a copy the guard missed stands between them.
      (dolist (quoted '("❯ hello there" "❯ first line" "❯ second line"))
        (should (= 1 (seq-count (lambda (line) (equal line quoted)) shown))))
      (should (equal (last shown 4)
                     (list "❯ hello there" "❯ first line" "❯ second line"
                           "of course")))
      (should-not (seq-find (lambda (line) (string-search "pasted_content" line))
                            shown)))))

(ert-deftest parley-transcript-test-does-not-render-a-codex-echo-twice ()
  "A message sent from a Codex session's buffer appears once when its copy lands.
Codex writes what was pasted to its rollout as the text sent, a
message of two lines as well as one, and that text is what
`parley-transcript--echoed-p' compares.  The rollout holds each
copy twice, as the message and as the `event_msg' repeating it,
and the projection reads only the first.

The turn that follows them is what says the copies went by, and
the whole buffer is compared: a copy the guard missed stands
anywhere in it a second time."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-rollout
      (list (parley-transcript-test--codex-message "assistant" "Ready."))
    (should (parley-transcript-test--wait
             (lambda () (equal (parley-transcript-test--shown buffer)
                               '("Ready.")))))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there")
      (parley-transcript-test--submit buffer "first line\nsecond line"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--codex-message "user" "hello there")
                (parley-transcript-test--codex-completed "user" "hello there")
                (parley-transcript-test--codex-message
                 "user" "first line\nsecond line")
                (parley-transcript-test--codex-completed
                 "user" "first line\nsecond line")
                (parley-transcript-test--codex-message "assistant" "of course")))
    (should (parley-transcript-test--wait
             (lambda () (member "of course"
                                (parley-transcript-test--shown buffer)))))
    (should (equal (parley-transcript-test--shown buffer)
                   '("Ready." "❯ hello there" "❯ first line" "❯ second line"
                     "of course")))))

(ert-deftest parley-transcript-test-drops-an-echo-however-late-it-comes-back ()
  "Messages submitted at the prompt appear once each, however late they land.
A session that is working holds everything submitted at it until
the turn it is on has finished, so the operator can have more
than one message in flight and the transcript can deliver them
minutes later -- behind the whole of the turn that was running
when they arrived, which is what stands between them here.

Neither the conversation that went by in between nor the time it
took spends the guard: both messages are still this buffer's own
echoes when they land."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "first question")
      (parley-transcript-test--submit buffer "second question"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--tool-turn 3)
                (parley-transcript-test--text-turn "still working")
                (parley-transcript-test--user-turn "first question")
                (parley-transcript-test--user-turn "second question")
                (parley-transcript-test--text-turn "both answered")))
    (should (parley-transcript-test--wait
             (lambda () (member "both answered"
                                (parley-transcript-test--shown buffer)))))
    (let ((shown (parley-transcript-test--shown buffer)))
      (dolist (quoted '("❯ first question" "❯ second question"))
        (should (= 1 (seq-count (lambda (line) (equal line quoted)) shown)))))))

(ert-deftest parley-transcript-test-drops-one-echo-for-each-copy-submitted ()
  "The same message submitted twice is dropped twice when both come back.
Each send stands on its own, so the first copy to arrive spends
one of them and the second spends the other.  A guard that took
every entry of that text at the first copy would have nothing
left for the second, and would show it under the two the buffer
already holds."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "say it again")
      (parley-transcript-test--submit buffer "say it again"))
    (parley-transcript-test--write
     file (append (make-list 2 (parley-transcript-test--user-turn
                                "say it again"))
                  (list (parley-transcript-test--text-turn "twice then"))))
    (should (parley-transcript-test--wait
             (lambda () (member "twice then"
                                (parley-transcript-test--shown buffer)))))
    (should (= 2 (seq-count (lambda (line) (equal line "❯ say it again"))
                            (parley-transcript-test--shown buffer))))))

(ert-deftest parley-transcript-test-renders-what-was-typed-at-the-pane ()
  "A user message parley did not send is rendered, guard or no guard.
The operator can type at the pane instead, and what he says there
has to reach the buffer like everything else.

The guard is spent on the first message that matches it, which is
what makes that true even of a message identical to the one just
sent: the first `hello there' here is the echo and is dropped,
the second was typed at the pane and is shown -- beside the one
the sender wrote when it was submitted, which is why there are
two of them and not one."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "hello there")
                (parley-transcript-test--user-turn "hello there")
                (parley-transcript-test--user-turn "typed at the pane")))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ typed at the pane"
                                (parley-transcript-test--shown buffer)))))
    (should (= 2 (seq-count (lambda (line) (equal line "❯ hello there"))
                            (parley-transcript-test--shown buffer))))))

(defun parley-transcript-test--after (buffer text)
  "Return the position in BUFFER just past the first TEXT in it.
That is the end of the rendered line, where a reader's point
naturally stands and where the block carries no face of its own."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (should (search-forward text nil t))
      (point))))

(defun parley-transcript-test--resubmit (buffer position)
  "Press RET in BUFFER with point at POSITION, as the operator sends a turn again.
The binding is looked up rather than `comint-send-input' called
directly, because RET is how he reaches this at all."
  (with-current-buffer buffer
    (goto-char position)
    (call-interactively (key-binding (kbd "RET")))))

(ert-deftest parley-transcript-test-sends-a-past-turn-without-the-quote ()
  "RET on a turn the operator took sends it again without the renderer's quote.
`comint-get-old-input-default' branches on the `field' property,
and `comint-output-filter' puts `field output' on everything it
inserts -- so over a turn the transcript delivered it takes the
line whole.  Measured on Emacs 28.2 over this fixture with point
in the rendered `what is here', it returns \"❯ what is here\",
and the session is asked a question opening with a quote mark.

What was pasted is the one line, which is also what says no
newline came with it, the shape the other branch returns."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--resubmit
       buffer (parley-transcript-test--after buffer "what is here"))
      (let ((calls (parley-transcript-test--calls tmux-log)))
        (should (equal (mapcar #'car calls)
                       (parley-transcript-test--paste-runs "%7")))
        (should (equal (parley-transcript-test--pasted calls)
                       '("what is here")))))))

(ert-deftest parley-transcript-test-sends-every-line-of-a-past-turn ()
  "RET on a turn of several lines sends all of them and not the one under point.
The operator means the prompt when he sends one again, and both
of comint's default branches are line oriented.  Point stands on
the second of three lines, and one paste rather than three sends
is what says the three reached the pane as one message."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn
                 "alpha line\\nbeta line\\ngamma line")))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ gamma line"
                                (parley-transcript-test--shown buffer)))))
    (parley-transcript-test--with-tmux
      (parley-transcript-test--resubmit
       buffer (parley-transcript-test--after buffer "beta line"))
      (let ((calls (parley-transcript-test--calls tmux-log)))
        (should (equal (mapcar #'car calls)
                       (parley-transcript-test--paste-runs "%7")))
        (should (equal (cdar calls)
                       "alpha line\nbeta line\ngamma line"))))))

(ert-deftest parley-transcript-test-sends-a-turn-submitted-here-alike ()
  "The two doors a turn reaches the buffer by send the same text again.
A turn submitted here carries no `field' property at all:
`parley-transcript--render-input' deleted the text comint had
just put `field input' on and inserted a block that inherits
nothing.  So `comint-get-old-input-default' takes its other
branch and returns the whole unfielded run -- measured on Emacs
28.2 over this buffer, \"\\n❯ what is here\\n\" rather than the
turn.

The same text is sent through both doors and both positions are
taken before either is resubmitted, so the two calls compared are
the delivered turn and the submitted one and not a resubmission
of one of them."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "what is here"))
    (let ((delivered (parley-transcript-test--after buffer "what is here"))
          (submitted (with-current-buffer buffer
                       (goto-char (point-max))
                       (should (search-backward "what is here" nil t))
                       (+ (point) 3)))
          (first nil)
          (second nil))
      (parley-transcript-test--with-tmux
        (parley-transcript-test--resubmit buffer delivered)
        (setq first (parley-transcript-test--calls tmux-log)))
      (parley-transcript-test--with-tmux
        (parley-transcript-test--resubmit buffer submitted)
        (setq second (parley-transcript-test--calls tmux-log)))
      (should (equal (mapcar #'car first)
                     (parley-transcript-test--paste-runs "%7")))
      (should (equal (parley-transcript-test--pasted first) '("what is here")))
      (should (equal first second)))))

(ert-deftest parley-transcript-test-refuses-a-turn-that-is-not-the-operators ()
  "RET on an assistant turn or on a tool-run line sends nothing and says why.
Neither is the operator's to send again, and a line of somebody
else's markdown typed into a live session is worse than an error
saying nothing went.

Nothing having been sent is asserted by the fake tmux never
having run at all: its log is written by the program itself, so
the file not existing is the strongest form of that claim.  The
buffer standing untouched is the rest of it, since comint inserts
what this hands back at the prompt before the sender ever sees
it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (let ((before (parley-transcript-test--shown buffer)))
      (parley-transcript-test--with-tmux
        (dolist (line '("Let me look." "● 2 tool calls"))
          (let ((signalled (should-error
                            (parley-transcript-test--resubmit
                             buffer (parley-transcript-test--after buffer line))
                            :type 'user-error)))
            (should (string-match-p "sent again" (cadr signalled)))))
        (should-not (file-exists-p tmux-log)))
      (should (equal (parley-transcript-test--shown buffer) before)))))


(defun parley-transcript-test--marked-zone (buffer)
  "Return the overlay marking the input zone of BUFFER, nil if it is unmarked.
It is looked up by its face and not in the variable holding it,
because an overlay the buffer has lost is one the operator cannot
see either.  Marking the zone is standing over the whole of it:
from the process mark, which is where `comint-send-input' reads
what it sends from, to the end of the buffer."
  (with-current-buffer buffer
    (let ((overlay (seq-find (lambda (overlay)
                               (eq (overlay-get overlay 'face) 'parley-input))
                             (overlays-in (point-min) (point-max)))))
      (and overlay
           (= (overlay-start overlay)
              (marker-position (process-mark (get-buffer-process buffer))))
           (= (overlay-end overlay) (point-max))
           overlay))))

(ert-deftest parley-transcript-test-marks-the-input-zone-with-nothing-in-it ()
  "The zone the operator types in is marked before he has typed anything.
Nothing else in the buffer says where typing begins: the pipeline
emits no prompt, so his text is the tail of a buffer whose tail
is otherwise conversation -- and an empty zone is when he most
needs to see where it is.  A text property cannot mark it, since
there is no text under it to carry one; an overlay has a position
either way, and this one is empty.

What the overlay shows is shown and is not in the buffer, which
is what the two strings assert: the mark stands before the zone
and the space that carries the band across its last line stands
after it.  The mark is named rather than built again from the
code that put it there, which would agree with it whatever either
of them showed.  Nothing has been read about this session yet, so
it stands at `unknown' and its cell is a blank."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (let ((overlay (parley-transcript-test--marked-zone buffer)))
      (should overlay)
      (should (equal "" (parley-transcript-test--zone buffer)))
      (should (= (overlay-start overlay) (overlay-end overlay)))
      (should (eq 'unknown (parley-transcript-test--status buffer)))
      (should (equal (overlay-get overlay 'before-string)
                     (concat parley-transcript--input-rule-above "\n"
                             " " parley-transcript--quote-marker)))
      (should (equal (overlay-get overlay 'after-string)
                     parley-transcript--input-fill)))))

(ert-deftest parley-transcript-test-marks-the-input-zone-before-anything-arrives ()
  "A session that has said nothing yet still shows the operator where to type.
Its transcript is there and holds nothing, so the pipeline writes
nothing and no output filter runs at all.  The zone is marked
when the process is started as well as after every output, or the
first message of a session would be typed into an empty buffer
with nothing in it to type at."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session nil
    (with-current-buffer buffer
      (should (= (point-min) (point-max))))
    (should (parley-transcript-test--marked-zone buffer))))

(ert-deftest parley-transcript-test-marks-the-input-zone-again-after-output ()
  "Output arriving moves the process mark, and the zone is marked at the new one.
The transcript is followed, so output arrives while the operator
is typing: comint inserts it at the process mark and moves the
mark past what it inserted, which pushes the zone down the buffer
every time.  The overlay starts at that mark and has to be put
back at it.

What he had typed is still the zone and still all of it.  The
output went in in front of it, so an overlay left where it was
would hold the message the session sent as well as the message he
is writing."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (with-current-buffer buffer
      (goto-char (point-max))
      (insert "half a thought"))
    (let ((mark (marker-position (process-mark (get-buffer-process buffer)))))
      (parley-transcript-test--write
       file (list (parley-transcript-test--text-turn "a late answer")))
      (should (parley-transcript-test--wait
               (lambda () (member "a late answer"
                                  (parley-transcript-test--shown buffer)))))
      (should (> (marker-position (process-mark (get-buffer-process buffer)))
                 mark))
      (should (parley-transcript-test--marked-zone buffer))
      (should (equal "half a thought" (parley-transcript-test--zone buffer))))))

(ert-deftest parley-transcript-test-sends-the-zone-and-not-what-marks-it ()
  "What is submitted from a marked zone is what was typed and nothing else.
`comint-send-input' sends the buffer text from the process mark
to the end of the field, so anything the mark or the band put
into the buffer after that mark would be typed into the session.
Neither puts anything there: one is an overlay's `before-string'
and the other its face and its `after-string'.

The block the send leaves behind moves the process mark again,
and the zone is marked at that one -- empty, because what stood
in it has gone to the pane."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (should (parley-transcript-test--marked-zone buffer))
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there")
      (let ((calls (parley-transcript-test--calls tmux-log)))
        (should (equal (mapcar #'car calls)
                       (parley-transcript-test--paste-runs "%7")))
        (should (equal (parley-transcript-test--pasted calls) '("hello there"))))
      (should (parley-transcript-test--marked-zone buffer))
      (should (equal "" (parley-transcript-test--zone buffer))))))

(ert-deftest parley-transcript-test-bands-the-input-zone-to-the-window-edge ()
  "The band under the input zone runs to the window edge on every line of it.
`:extend' is what carries a background past the last character of
a line, and it is painted from the newline that ends the line.
Every line of the zone ends in one except the last, which is the
last line of the buffer: that one is carried by a stretched space
in the band's face instead, and `cursor' on it is what keeps point
drawn at the head of that space rather than at the far end of it.
Whether the space reaches the edge is a question for a terminal,
which the test after this one puts.

The mark at the head of the zone stands on the same band, because
it inherits the face that carries it before it inherits anything
else."
  (should (stringp (face-attribute 'parley-input :background nil t)))
  (should (eq t (face-attribute 'parley-input :extend nil t)))
  (should (eq 'parley-input
              (get-text-property 0 'face parley-transcript--input-fill)))
  (should (get-text-property 0 'cursor parley-transcript--input-fill))
  (should (equal (face-attribute 'parley-input-marker :background nil t)
                 (face-attribute 'parley-input :background nil t))))

(defun parley-transcript-test--backgrounds (capture)
  "Return CAPTURE, what `tmux capture-pane -e' printed, as rows of cells.
A row is a list of one element per cell, non-nil where the cell
has a background colour.  tmux prints only what changes from one
cell to the next, and from the end of a row to the head of the
next, so a row starts in the colour the row above it ended in.  A
colour parameter takes its arguments with it, so the `2;R;G;B' of
a foreground is never read as a background."
  (let ((rows nil) (cells nil) (background nil) (start 0))
    (while (string-match "\e\\[\\([0-9;:]*\\)m\\|\n\\|." capture start)
      (setq start (match-end 0))
      (cond
       ((match-beginning 1)
        (let ((parameters (split-string (match-string 1 capture) "[;:]")))
          (while parameters
            (let ((code (string-to-number (pop parameters))))
              (cond ((memq code '(0 49)) (setq background nil))
                    ((memq code '(38 48 58))
                     (setq parameters
                           (nthcdr (if (equal (pop parameters) "2") 3 1)
                                   parameters))
                     (when (= code 48) (setq background t)))
                    ((or (<= 40 code 47) (<= 100 code 107))
                     (setq background t)))))))
       ((eq (aref capture (match-beginning 0)) ?\n)
        (push (nreverse cells) rows)
        (setq cells nil))
       (t (push background cells))))
    (nreverse (cons (nreverse cells) rows))))

(defun parley-transcript-test--zone-end (tmux word)
  "Read the cursor of the pane TMUX runs on, and the row the last WORD is on.
TMUX is called with tmux's arguments.  Return (CURSOR END WRAPPED
UNBANDED): the cursor, and the cell right after the last WORD on
screen, each as (COLUMN ROW); whether WORD's row is below the
last row the prompt mark is on; and the columns from END to the
one before the pane's last that carry no background.  The last is
left out because a terminal keeps it for the continuation glyph."
  (let* ((capture (let ((coding-system-for-read 'utf-8))
                    (funcall tmux "capture-pane" "-p" "-e" "-N")))
         (shown (split-string
                 (replace-regexp-in-string "\e\\[[0-9;:]*m" "" capture) "\n"))
         (row (cl-position word shown :test #'string-search :from-end t))
         (mark (cl-position parley-transcript--quote-marker shown
                            :test #'string-search :from-end t)))
    (when row
      (let ((column (+ (string-search word (nth row shown)) (length word)))
            (cells (nth row (parley-transcript-test--backgrounds capture)))
            (pane (mapcar #'string-to-number
                          (split-string
                           (funcall tmux "display" "-p"
                                    "#{cursor_x} #{cursor_y} #{pane_width}")))))
        (list (butlast pane)
              (list column row)
              (and mark (> row mark))
              (seq-remove (lambda (at) (nth at cells))
                          (number-sequence column (- (nth 2 pane) 2))))))))

(ert-deftest parley-transcript-test-bands-a-wrapped-last-line-to-the-window-edge ()
  "A last line that wraps is banded to the edge, and point drawn at its end.
A message wider than the window word-wraps, and the screen row
it wraps to is the one the operator is typing on.  A space
aligned to the right edge is no width at all there, since
`:align-to' counts from the start of the logical line: no band,
and point drawn past the rule below.

A batch Emacs draws nothing, so a child Emacs is run in a tmux pane 50
columns wide, a message is typed into its zone, and the pane is
read back: point right after the last character typed, and a
background on every cell from there to the edge.
`capture-pane -N' is what keeps the blank cells at the end of a
row, which it drops otherwise whatever their colour."
  (skip-unless (and (executable-find "jq") (executable-find "tmux")))
  (let* ((directory (make-temp-file "parley-zone-" t))
         (socket (expand-file-name "tmux" directory))
         (open (expand-file-name "open.el" directory))
         (tmux (lambda (command &rest arguments)
                 (apply #'parley-fixtures-tmux "-S" socket command
                        (append (and (member command '("capture-pane" "display"
                                                       "send-keys"))
                                     '("-t" "zone"))
                                arguments))))
         (session (parley-transcript-test--session
                   "zone"
                   (list (parley-transcript-test--user-turn "what is here")
                         (parley-transcript-test--text-turn "Let me look."))))
         (typed "the quick brown fox jumps over the lazy dog and keeps on going"))
    (unwind-protect
        (progn
          (with-temp-file open
            (prin1 `(progn
                      (setq load-path
                            (append ',(mapcar (lambda (library)
                                                (file-name-directory
                                                 (locate-library library)))
                                              '("parley-transcript"
                                                "markdown-mode"))
                                    load-path))
                      (require 'parley-transcript)
                      (parley-transcript ',session)
                      (delete-other-windows))
                   (current-buffer)))
          (funcall tmux "-f" "/dev/null" "new-session" "-d" "-s" "zone"
                   "-x" "50" "-y" "14"
                   (mapconcat #'shell-quote-argument
                              (list (expand-file-name invocation-name
                                                      invocation-directory)
                                    "-nw" "-Q" "-l" open)
                              " "))
          (funcall tmux "resize-window" "-t" "zone" "-x" "50" "-y" "14")
          (should (parley-transcript-test--wait
                   (lambda () (string-search "Let me look."
                                             (funcall tmux "capture-pane" "-p")))))
          (funcall tmux "send-keys" "Escape" ">")
          (funcall tmux "send-keys" "-l" typed)
          (let ((settled (lambda ()
                           (let ((end (parley-transcript-test--zone-end
                                       tmux "going")))
                             (and end
                                  (equal (nth 0 end) (nth 1 end))
                                  (null (nth 3 end)))))))
            (parley-transcript-test--wait settled))
          (let ((end (parley-transcript-test--zone-end tmux "going")))
            (should (nth 2 end))
            (should (equal (nth 0 end) (nth 1 end)))
            (should-not (nth 3 end))))
      (funcall tmux "kill-server")
      (delete-file (plist-get session :transcript))
      (delete-directory directory t))))

(ert-deftest parley-transcript-test-closes-the-input-zone-with-a-rule ()
  "A rule across the window stands above the input zone and another below it.
What the operator is writing is closed off from the conversation
above it and from the end of the buffer below, and both rules are
shown and are not in the buffer: one is a line of the overlay's
`before-string' and the other a line of its `after-string', for
the reason the mark itself is neither.

Each line runs the width of the window because it is drawn on a
space stretched to the right edge, so nothing has to redraw it
when the window changes size -- and each is drawn at the edge of
its own row nearest the zone, which is what `:underline' above
and `:overline' below come to."
  (dolist (rule (list parley-transcript--input-rule-above
                      parley-transcript--input-rule-below))
    (should (equal '(space :align-to right)
                   (get-text-property 0 'display rule))))
  (should (face-attribute 'parley-input-rule-above :underline nil t))
  (should (face-attribute 'parley-input-rule-below :overline nil t))
  (should (string-prefix-p (concat parley-transcript--input-rule-above "\n")
                           (parley-transcript--input-marker)))
  (should (string-suffix-p (concat "\n" parley-transcript--input-rule-below)
                           parley-transcript--input-fill)))

(defun parley-transcript-test--cell (buffer)
  "Return the cell BUFFER draws in front of its prompt mark.
Read back off the overlay rather than built again, so what this
returns is what is on screen: the character between the rule's
line and `parley-transcript--quote-marker', which the marker
ends with."
  (let* ((marker (overlay-get (buffer-local-value
                               'parley-transcript--input-overlay buffer)
                              'before-string))
         (end (- (length marker) (length parley-transcript--quote-marker))))
    (substring-no-properties marker (1- end) end)))

(defun parley-transcript-test--cell-changes (buffer seconds)
  "Return how many times the cell BUFFER draws changes over SECONDS.
Sampled far faster than anything that redraws it, so what this
counts is how often a frame really reached the overlay and not
how often this looked."
  (let ((last (parley-transcript-test--cell buffer))
        (changes 0)
        (deadline (+ (float-time) seconds)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.01)
      (let ((now (parley-transcript-test--cell buffer)))
        (unless (equal now last)
          (setq changes (1+ changes)
                last now))))
    changes))

(ert-deftest parley-transcript-test-shows-the-status-in-front-of-the-prompt ()
  "The cell before the prompt mark shows what the session is doing, in four states.
A frame of the spinner while it is working, a steady mark while
it waits for the operator, and a blank while it is idle or
nothing is known about it.  The mark that wants him does not
move, because motion says wait: it is no frame of the spinner, so
a spinner stopped on its last frame cannot be read for a session
asking him something.

The cell stands between the rule that opens the zone and the
prompt mark, on the prompt's own line, and it is the whole marker
that is compared in every one of the four states: the cell on its
own leaves the state where the marker is put together free to
show something else.  The frames are the operator's here, so what
a working session's marker has to be is a string this test names
rather than one it works out the way the code does -- and the
second of them says the counter is what chooses between them."
  (with-temp-buffer
    (setq-local parley-transcript-status 'working)
    (should (member (substring-no-properties (parley-transcript--status-cell))
                    parley-input-spinner-frames))
    (setq-local parley-transcript--spinner-frame
                (1+ parley-transcript--spinner-frame))
    (should (member (substring-no-properties (parley-transcript--status-cell))
                    parley-input-spinner-frames))
    (should-not (member parley-transcript--input-waiting-mark
                        parley-input-spinner-frames))
    (let ((parley-input-spinner-frames '("1" "2")))
      (setq-local parley-transcript--spinner-frame 0)
      (pcase-dolist (`(,status . ,cell)
                     `((working . "1")
                       (waiting . ,parley-transcript--input-waiting-mark)
                       (idle . " ")
                       (unknown . " ")))
        (setq-local parley-transcript-status status)
        (should (equal cell (substring-no-properties
                             (parley-transcript--status-cell))))
        (should (equal (parley-transcript--input-marker)
                       (concat parley-transcript--input-rule-above "\n"
                               cell parley-transcript--quote-marker))))
      (setq-local parley-transcript-status 'working)
      (setq-local parley-transcript--spinner-frame 1)
      (should (equal (parley-transcript--input-marker)
                     (concat parley-transcript--input-rule-above "\n"
                             "2" parley-transcript--quote-marker))))))

(ert-deftest parley-transcript-test-keeps-the-prompt-mark-in-one-column ()
  "Every cell the prompt can be headed by is one column, so the mark never moves.
A marker that came out shorter when a turn ended would move the
`❯' under the operator's hands at the moment he starts typing at
it.

Asserted over the frames `parley-input-spinner-frames' is
declared with and not over whatever it holds now: the variable is
the operator's to set, and what this pins is the set parley
ships."
  (let ((frames (eval (car (get 'parley-input-spinner-frames 'standard-value))
                      t)))
    (should frames)
    (dolist (cell (append frames (list parley-transcript--input-waiting-mark)))
      (should (= 1 (string-width cell))))
    (let ((parley-input-spinner-frames frames)
          (widths nil))
      (with-temp-buffer
        (dolist (status '(working waiting idle unknown))
          (setq-local parley-transcript-status status)
          (should (= 1 (string-width (parley-transcript--status-cell))))
          (push (string-width (car (last (split-string
                                          (parley-transcript--input-marker)
                                          "\n"))))
                widths)))
      (should (equal widths (make-list 4 (1+ (string-width
                                              parley-transcript--quote-marker))))))))

(ert-deftest parley-transcript-test-animates-the-cell-while-the-session-works ()
  "The spinner advances on its own while the session works, and stops when it does.
Nothing redraws it: the cell is animated by a tick of the
buffer's own, started on the status tick that finds the session
working and cancelled on the one that finds it doing anything
else.  A session that has stopped therefore leaves a mark that
has stopped too, and not a spinner turning over nothing."
  (skip-unless (executable-find "jq"))
  (parley-fixtures-with-sessions-directory
    (parley-transcript-test--with-session parley-transcript-test--lines
      (should (parley-transcript-test--settled buffer))
      (parley-fixtures-write-session-file (emacs-pid) file "busy")
      (set-window-buffer (selected-window) buffer)
      (should (parley-transcript-test--wait
               (lambda () (timerp (buffer-local-value
                                   'parley-transcript--spinner-timer buffer)))))
      (should (member (parley-transcript-test--cell buffer)
                      parley-input-spinner-frames))
      ;; Counted and not merely waited for, so that the tick reading the
      ;; status cannot stand in for the animation: that one runs once a
      ;; second and redraws the whole marker, which changes the cell
      ;; about twice over the window below where the animation changes
      ;; it about fifteen times.
      (should (>= (parley-transcript-test--cell-changes buffer 1.5) 5))
      (parley-fixtures-write-session-file (emacs-pid) file "idle")
      (should (parley-transcript-test--wait
               (lambda () (null (buffer-local-value
                                 'parley-transcript--spinner-timer buffer)))))
      (should (equal " " (parley-transcript-test--cell buffer)))
      ;; And it stays stopped across the status ticks that follow.  A
      ;; tick that started one over a session doing nothing would leave
      ;; a timer that cancels itself on its own first fire, which polling
      ;; for a nil finds stopped nine times out of ten.
      (let ((deadline (+ (float-time) 2.5)))
        (while (< (float-time) deadline)
          (accept-process-output nil 0.05)
          (should-not (buffer-local-value 'parley-transcript--spinner-timer
                                          buffer)))))))

(ert-deftest parley-transcript-test-animates-only-where-it-can-be-seen ()
  "A buffer no window is showing animates nothing.
A frame redrawn where nobody is looking is a redisplay bought for
no one, and a timer doing it in every transcript ever opened in
this Emacs buys nothing at all.

The status tick cannot be what stops it: it reads nothing for a
buffer nobody is showing, so the status it left behind still says
`working' after the window has gone."
  (skip-unless (executable-find "jq"))
  (parley-fixtures-with-sessions-directory
    (parley-transcript-test--with-session parley-transcript-test--lines
      (should (parley-transcript-test--settled buffer))
      (parley-fixtures-write-session-file (emacs-pid) file "busy")
      (set-window-buffer (selected-window) buffer)
      (should (parley-transcript-test--wait
               (lambda () (timerp (buffer-local-value
                                   'parley-transcript--spinner-timer buffer)))))
      (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
      (should (parley-transcript-test--wait
               (lambda () (null (buffer-local-value
                                 'parley-transcript--spinner-timer buffer)))))
      (should (eq (parley-transcript-test--status buffer) 'working)))))

(ert-deftest parley-transcript-test-animates-only-on-a-frame-that-is-up ()
  "A window on a frame that is not on screen is no window showing the buffer.
A frame goes down without its windows going anywhere: it can be
made invisible and it can be iconified, and either way
`get-buffer-window' with t hands back the window it still holds.
That is how a transcript nobody can see keeps a timer redrawing
it, so the frame is asked whether it is up.

Batch Emacs has one frame and nothing that puts it down --
`make-frame' finds no terminal type it can use, and
`make-frame-invisible' over a frame opened on a pty leaves
`frame-visible-p' answering t (Emacs 28.2).  So the answer is
stubbed, which is that same question and the only way this Emacs
can be made to give it.

The window stays on the buffer throughout and the session stays
at work: what stops the animation is the frame, and the tick that
reads the status is not what stopped it.  A window coming back up
starts it again, which is what the second round waits for."
  (skip-unless (executable-find "jq"))
  (parley-fixtures-with-sessions-directory
    (parley-transcript-test--with-session parley-transcript-test--lines
      (should (parley-transcript-test--settled buffer))
      (parley-fixtures-write-session-file (emacs-pid) file "busy")
      (set-window-buffer (selected-window) buffer)
      (dolist (down '(nil icon))
        (should (parley-transcript-test--wait
                 (lambda () (timerp (buffer-local-value
                                     'parley-transcript--spinner-timer buffer)))))
        (cl-letf (((symbol-function 'frame-visible-p) (lambda (_frame) down)))
          (should (parley-transcript-test--wait
                   (lambda () (null (buffer-local-value
                                     'parley-transcript--spinner-timer buffer)))))
          (should (get-buffer-window buffer t))
          (should (eq (parley-transcript-test--status buffer) 'working)))))))

(ert-deftest parley-transcript-test-animates-across-a-mode-reentry ()
  "A major mode reentered over the buffer leaves the cell animating, with no gap.
`kill-all-local-variables' clears every buffer-local binding whose
symbol does not carry `permanent-local', and entering the mode
again changes neither which session the buffer follows nor what
that session is doing.  So nothing the animation stands on is
lost -- not the record, not the status, not the frame the spinner
has got to, not the timer, and not the overlay, which belongs to
the buffer and would be left on screen with nothing naming it.
Each of the five is what one of the assertions below comes to.

What is asserted here is the animation and not any one of those.
The frame after the reentry is drawn the way the timer draws it
and before anything else can have run, because that is where a
cleared binding shows: the animation fires 0.1 s after the
reentry and the tick that would put a value back is a second
away, so a frame that has to wait for that tick is a spinner
stopped for most of a second under a session that never stopped
working.  Then the status is read again, from the session's own
file, which a buffer that has forgotten its session cannot do.
Then the cell is counted really changing -- a timer on
`timer-list' is not the animation reaching the screen.

Then the session says something, which is what puts the zone back
over the end of the buffer: that is the one path that would make
an overlay again, and after it there is still exactly one drawing
a marker.  Two would draw the rule and the prompt twice."
  (skip-unless (executable-find "jq"))
  (parley-fixtures-with-sessions-directory
    (parley-transcript-test--with-session parley-transcript-test--lines
      (should (parley-transcript-test--settled buffer))
      (parley-fixtures-write-session-file (emacs-pid) file "busy")
      (set-window-buffer (selected-window) buffer)
      (should (parley-transcript-test--wait
               (lambda () (timerp (buffer-local-value
                                   'parley-transcript--spinner-timer buffer)))))
      (with-current-buffer buffer
        ;; On a frame of its own first, so that a spinner snapped back
        ;; to the head of its list by the reentry cannot be read for one
        ;; that carried on from where it was.
        (setq parley-transcript--spinner-frame 5)
        (parley-transcript--draw-input-marker))
      (let ((overlay (buffer-local-value 'parley-transcript--input-overlay
                                         buffer)))
        (should (overlayp overlay))
        (with-current-buffer buffer (parley-transcript-mode))
        ;; Nothing has waited for anything since the reentry, so no
        ;; timer has run: this is the next frame the animation's own
        ;; timer would draw, drawn here instead.  It is the frame after
        ;; the one that was up, and the animation goes on being a timer
        ;; the buffer can still name.
        (parley-transcript--advance-marker buffer)
        (should (equal (parley-transcript-test--cell buffer)
                       (nth 6 parley-input-spinner-frames)))
        (should (timerp (buffer-local-value 'parley-transcript--spinner-timer
                                            buffer)))
        (should (eq overlay (buffer-local-value
                             'parley-transcript--input-overlay buffer)))
        ;; And the first read of the file after the reentry is a read of
        ;; this buffer's own session.
        (parley-transcript--read-status buffer)
        (should (eq (parley-transcript-test--status buffer) 'working))
        (should (>= (parley-transcript-test--cell-changes buffer 1.5) 5))
        (parley-transcript-test--write
         file (list (parley-transcript-test--text-turn "and one thing more")))
        (should (parley-transcript-test--wait
                 (lambda () (member "and one thing more"
                                    (parley-transcript-test--shown buffer)))))
        (should (eq overlay (buffer-local-value
                             'parley-transcript--input-overlay buffer)))
        (should (equal (list overlay)
                       (with-current-buffer buffer
                         (seq-filter
                          (lambda (o) (overlay-get o 'before-string))
                          (overlays-in (point-min) (point-max))))))))))

(ert-deftest parley-transcript-test-kill-stops-the-animation ()
  "Killing the buffer cancels the timer animating its cell, reentered mode or not.
The animation is stopped by a buffer-local `kill-buffer-hook',
put on the buffer by whatever started the timer.  Both survive a
major mode reentered over this buffer -- the timer because
`parley-transcript--spinner-timer' is declared permanent, and the
hook because `kill-buffer-hook' carries `permanent-local' itself
(Emacs 28.2) -- so the kill reaches whichever timer is running by
then.

A reentry is where one would be left behind, so the buffer goes
through one while the session works: the spinner has to be
running again by the time the buffer is killed, and nothing of
either generation may be left on `timer-list' afterwards."
  (skip-unless (executable-find "jq"))
  (parley-fixtures-with-sessions-directory
    (parley-transcript-test--with-session parley-transcript-test--lines
      (should (parley-transcript-test--settled buffer))
      (parley-fixtures-write-session-file (emacs-pid) file "busy")
      (set-window-buffer (selected-window) buffer)
      (should (parley-transcript-test--wait
               (lambda () (timerp (buffer-local-value
                                   'parley-transcript--spinner-timer buffer)))))
      (let ((first (buffer-local-value 'parley-transcript--spinner-timer buffer)))
        (with-current-buffer buffer (parley-transcript-mode))
        (should (parley-transcript-test--wait
                 (lambda () (timerp (buffer-local-value
                                     'parley-transcript--spinner-timer buffer)))))
        (let ((second (buffer-local-value
                       'parley-transcript--spinner-timer buffer)))
          (kill-buffer buffer)
          (should-not (memq first timer-list))
          (should-not (memq second timer-list)))))))

(ert-deftest parley-transcript-test-leaves-a-rendered-turn-without-a-cell ()
  "No line of a turn already taken carries the cell, and none of it is buffer text.
`parley-transcript--quote-marker' heads every line of every turn
of the operator's and the input zone alike, and the cell is added
to the mark at the head of the zone and not to that constant: a
cell on the constant would put a spinner down the whole
conversation, and `parley-transcript--old-input' strips it with a
`^' anchored regexp to send a past turn again.

Nothing the zone's mark draws is in the buffer either --
`comint-send-input' sends the buffer text from the process mark
on, so a cell written there is a cell typed into the session --
which is what the buffer holding no frame of a running spinner
comes to."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (should (equal "❯ " parley-transcript--quote-marker))
    (with-current-buffer buffer
      (setq parley-transcript-status 'working)
      (parley-transcript--draw-input-marker)
      (should (member (parley-transcript-test--cell buffer)
                      parley-input-spinner-frames))
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (dolist (cell (cons parley-transcript--input-waiting-mark
                            parley-input-spinner-frames))
          (should-not (string-search cell text))))
      (should (member (concat parley-transcript--quote-marker "what is here")
                      (parley-transcript-test--shown buffer)))
      (goto-char (point-min))
      (should (search-forward "what is here" nil t))
      (should (equal "what is here" (parley-transcript--old-input))))))


;;; Ending the session

;; The archive program is faked the way tmux is, and for the same
;; reason: its argument vector is the whole of what parley decides.
;; What the archive waits on is a process really running, because
;; whether a pid is running is the one thing the wait asks and an
;; answer injected for it would be the same answer at every look.

(defun parley-transcript-test--fake-archiver (program log status)
  "Write PROGRAM, a fake archive program that exits with STATUS.
Every run appends its arguments to LOG, one per line, and says
`refused by the fake' on standard error, which is where a real
one says why it failed."
  (with-temp-file program
    (insert "#!/bin/sh\n"
            "printf '%s\\n' \"$@\" >> " (shell-quote-argument log) "\n"
            "echo 'refused by the fake' >&2\n"
            (format "exit %d\n" status)))
  (set-file-modes program #o755))

(defmacro parley-transcript-test--with-archivers (status &rest body)
  "Run BODY with both archive programs fakes that exit with STATUS.
`parley-ccarchive-program' and `parley-codex-program' are each
bound to one, and BODY sees `ccarchive-log' and `codex-log', the
files each appends its arguments to.  Both are faked, so a test
in which the wrong one runs finds it in its log rather than
having run the real program."
  (declare (indent 1) (debug (form body)))
  `(let* ((directory (make-temp-file "parley-archive-" t))
          (ccarchive-log (expand-file-name "ccarchive.log" directory))
          (codex-log (expand-file-name "codex.log" directory))
          (parley-ccarchive-program (expand-file-name "ccarchive" directory))
          (parley-codex-program (expand-file-name "codex" directory)))
     (unwind-protect
         (progn
           (parley-transcript-test--fake-archiver
            parley-ccarchive-program ccarchive-log ,status)
           (parley-transcript-test--fake-archiver
            parley-codex-program codex-log ,status)
           ,@body)
       ;; A test that failed half way leaves its look scheduled, and the
       ;; next test would have it archiving under that test's fake.
       (cancel-function-timers #'parley-transcript--archive-once-ended)
       (delete-directory directory t))))

(defmacro parley-transcript-test--with-exiting (&rest body)
  "Run BODY in a buffer following an idle session run by a live process.
BODY sees `process', a `sleep' standing in for the session's
process and killed afterwards, and `session', the record whose
`:pid' names it.  The session lives in pane `%7'."
  (declare (indent 0) (debug t))
  `(let* ((process (make-process :name "parley-test-session"
                                 :command '("sleep" "60") :noquery t))
          (session (list :vendor 'claude :name "exiting" :pane "%7"
                         :pid (process-id process)
                         :session-id "0f6c2b7e-3a51-4d8e-9c1f-5b2a7d4e8c90")))
     (unwind-protect
         (with-temp-buffer
           (setq parley-buffer-session session)
           (setq parley-transcript-status 'idle)
           ,@body)
       (delete-process process))))

(defun parley-transcript-test--idle-for (seconds)
  "Let SECONDS pass with timers and process output running."
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end)
      (accept-process-output nil 0.05))))

(defmacro parley-transcript-test--recording-messages (&rest body)
  "Run BODY with what it says in the echo area pushed onto `said' instead."
  (declare (indent 0) (debug t))
  `(let ((said nil))
     (cl-letf (((symbol-function 'message)
                (lambda (format &rest arguments)
                  (when format
                    (push (apply #'format-message format arguments) said)))))
       ,@body)))

(defun parley-transcript-test--said-p (said text)
  "Non-nil if one of the messages in SAID has TEXT in it."
  (seq-find (lambda (message) (string-search text message)) said))

(defun parley-transcript-test--lines-of (file)
  "Return the lines of FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (split-string (buffer-string) "\n" t)))

(ert-deftest parley-transcript-test-exit-pastes-exit-into-an-idle-session ()
  "Exiting an idle session pastes `/exit' into its pane and submits it.
As every message is sent, as one bracketed paste with an `Enter'
after it: Codex leaves a line typed key by key unsent.  The
buffer and its pipeline are left as they were, because killing
them is the operator's act."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (with-current-buffer buffer
        (setq parley-transcript-status 'idle)
        (call-interactively #'parley-transcript-exit))
      (let ((calls (parley-transcript-test--calls tmux-log)))
        (should (equal (mapcar #'car calls)
                       (parley-transcript-test--paste-runs "%7")))
        (should (equal (parley-transcript-test--pasted calls) '("/exit"))))
      (should (buffer-live-p buffer))
      (should (process-live-p (get-buffer-process buffer))))))

(defconst parley-transcript-test--no-program
  "/nonexistent/parley-transcript-test/ccarchive"
  "An archive program that cannot be found.")

(ert-deftest parley-transcript-test-exit-refuses-a-session-that-is-not-idle ()
  "Neither command types anything into a session that is not idle.
A working session would take `/exit' as its next message, and one
waiting on a permission prompt would read the keys as answers to
the dialog.  `unknown' cannot be told from either.  Every status
but `idle' is tried, under both commands, and the error names it.

No archive program can be found, and every status is tried on a
session with a pane and on one without: a status looked at only
after the program or the pane would have the error name that
instead."
  (parley-transcript-test--with-exiting
    (parley-transcript-test--with-tmux
      (let ((parley-ccarchive-program parley-transcript-test--no-program))
        (dolist (pane '("%7" nil))
          (setq parley-buffer-session (plist-put session :pane pane))
          (dolist (command '(parley-transcript-exit
                             parley-transcript-exit-and-archive))
            (dolist (status '(working waiting unknown))
              (setq parley-transcript-status status)
              (let ((signalled (should-error (call-interactively command)
                                             :type 'user-error)))
                (should (string-search (symbol-name status)
                                       (cadr signalled)))))))
        (should-not (file-exists-p tmux-log))))))

(ert-deftest parley-transcript-test-exit-refuses-a-session-with-no-pane ()
  "Neither command runs tmux for a session that has no pane.
It is idle, so the pane is the only thing about the session
refusing it, and no archive program can be found, for the reason
it cannot in the test of a session that is not idle."
  (parley-transcript-test--with-exiting
    (setq parley-buffer-session (plist-put session :pane nil))
    (parley-transcript-test--with-tmux
      (let ((parley-ccarchive-program parley-transcript-test--no-program))
        (dolist (command '(parley-transcript-exit
                           parley-transcript-exit-and-archive))
          (let ((signalled (should-error (call-interactively command)
                                         :type 'user-error)))
            (should (string-search "no pane" (cadr signalled)))))
        (should-not (file-exists-p tmux-log))))))

(ert-deftest parley-transcript-test-archive-refuses-without-its-program ()
  "With the session's archive program not to be found, nothing is typed.
A session ended and then not archived for want of the program is
half of what was asked, and the half that cannot be taken back.

A Claude Code session is tried without `parley-ccarchive-program'
and a Codex one without `parley-codex-program', each with the
other program there to be found: a refusal that looked for the
wrong one would type `/exit' into the pane."
  (parley-transcript-test--with-exiting
    (parley-transcript-test--with-tmux
      (parley-transcript-test--with-archivers 0
        (dolist (vendor '(claude codex))
          (setq parley-buffer-session (plist-put session :vendor vendor))
          (let* ((missing parley-transcript-test--no-program)
                 (parley-ccarchive-program (if (eq vendor 'claude) missing
                                             parley-ccarchive-program))
                 (parley-codex-program (if (eq vendor 'codex) missing
                                         parley-codex-program))
                 (signalled (should-error
                             (call-interactively
                              #'parley-transcript-exit-and-archive)
                             :type 'user-error)))
            (should (string-search missing (cadr signalled)))))
        (should-not (file-exists-p tmux-log))))))

(ert-deftest parley-transcript-test-archives-only-once-the-session-has-ended ()
  "The archive runs with the whole session id once the process is gone.
`ccarchive' refuses a session whose process is still running, so
nothing is run while it is -- several looks' worth of time -- and
the archive follows the process ending without anything else
being done."
  (parley-transcript-test--with-exiting
    (parley-transcript-test--with-tmux
      (parley-transcript-test--with-archivers 0
        (call-interactively #'parley-transcript-exit-and-archive)
        (let ((calls (parley-transcript-test--calls tmux-log)))
          (should (equal (mapcar #'car calls)
                         (parley-transcript-test--paste-runs "%7")))
          (should (equal (parley-transcript-test--pasted calls) '("/exit"))))
        (parley-transcript-test--idle-for
         (* 3 parley-transcript--archive-interval))
        (should-not (file-exists-p ccarchive-log))
        (delete-process process)
        (should (parley-transcript-test--wait
                 (lambda () (file-exists-p ccarchive-log))))
        (should (equal (parley-transcript-test--lines-of ccarchive-log)
                       '("archive" "0f6c2b7e-3a51-4d8e-9c1f-5b2a7d4e8c90")))
        (should-not (file-exists-p codex-log))))))

(ert-deftest parley-transcript-test-archives-no-record-without-a-vendor ()
  "A record without `:vendor' is refused, and not archived as Claude Code's.
Nothing says which program owns its id, and each program is
handed only ids of its own.  A vendor neither program is for is
refused the same way."
  (should (equal (should-error (parley-transcript--archive-program
                                (list :session-id "x")))
                 '(error "No archive program for a session of vendor nil")))
  (should (equal (should-error (parley-transcript--archive-program
                                (list :vendor 'gemini :session-id "x")))
                 '(error "No archive program for a session of vendor gemini"))))

(ert-deftest parley-transcript-test-archives-a-codex-session-with-codex ()
  "A Codex session is archived by `parley-codex-program' once its TUI is gone.
It is given `archive' and the thread's id, as `ccarchive' is given
a Claude Code session's, and `ccarchive' is not run at all: a
Codex thread is nothing it knows.  The archive waits for the
process as a Claude Code session's does."
  (parley-transcript-test--with-exiting
    (setq parley-buffer-session (plist-put session :vendor 'codex))
    (parley-transcript-test--with-tmux
      (parley-transcript-test--with-archivers 0
        (call-interactively #'parley-transcript-exit-and-archive)
        (should (equal (parley-transcript-test--pasted
                        (parley-transcript-test--calls tmux-log))
                       '("/exit")))
        (parley-transcript-test--idle-for
         (* 3 parley-transcript--archive-interval))
        (should-not (file-exists-p codex-log))
        (delete-process process)
        (should (parley-transcript-test--wait
                 (lambda () (file-exists-p codex-log))))
        (should (equal (parley-transcript-test--lines-of codex-log)
                       '("archive" "0f6c2b7e-3a51-4d8e-9c1f-5b2a7d4e8c90")))
        (should-not (file-exists-p ccarchive-log))))))

(ert-deftest parley-transcript-test-archive-gives-up-on-a-session-still-running ()
  "A session whose process outlives the wait is not archived, and is named.
The message carries the session id, which is what running the
archive program by hand takes.  Giving up is for good: the
process ending afterwards archives nothing."
  (parley-transcript-test--with-exiting
    (parley-transcript-test--with-tmux
      (parley-transcript-test--with-archivers 0
        (parley-transcript-test--recording-messages
          (let ((parley-transcript--archive-timeout 1))
            (call-interactively #'parley-transcript-exit-and-archive))
          (should (parley-transcript-test--wait
                   (lambda ()
                     (parley-transcript-test--said-p
                      said "0f6c2b7e-3a51-4d8e-9c1f-5b2a7d4e8c90"))))
          (should (process-live-p process))
          (should-not (file-exists-p ccarchive-log))
          (delete-process process)
          (parley-transcript-test--idle-for
           (* 3 parley-transcript--archive-interval))
          (should-not (file-exists-p ccarchive-log)))))))

(ert-deftest parley-transcript-test-archive-gives-up-on-a-look-run-late ()
  "A look Emacs ran past the deadline archives nothing, though the process is gone.
A timer runs when Emacs gets to it, which can be after the
deadline, and a process that ended in that delay ended past the
bound the wait promises.  The look gives up as any look past the
deadline does, and names the session.

The process is gone before the look runs, and is waited for until
no pid of it is left, so a look that asked about the process first
would archive here."
  (parley-transcript-test--with-exiting
    (parley-transcript-test--with-archivers 0
      (parley-transcript-test--recording-messages
        (delete-process process)
        (should (parley-transcript-test--wait
                 (lambda () (not (process-attributes
                                  (plist-get session :pid))))))
        (parley-transcript--archive-once-ended session (- (float-time) 1))
        (should (parley-transcript-test--said-p
                 said "0f6c2b7e-3a51-4d8e-9c1f-5b2a7d4e8c90"))
        (parley-transcript-test--idle-for
         (* 3 parley-transcript--archive-interval))
        (should-not (file-exists-p ccarchive-log))))))

(ert-deftest parley-transcript-test-archive-says-what-a-failed-run-printed ()
  "An archive program that exits non-zero has what it printed reach the operator.
It runs from a timer, so a message is the way there, and what the
program printed is what says why."
  (parley-transcript-test--with-exiting
    (parley-transcript-test--with-tmux
      (parley-transcript-test--with-archivers 1
        (parley-transcript-test--recording-messages
          (call-interactively #'parley-transcript-exit-and-archive)
          (delete-process process)
          (should (parley-transcript-test--wait
                   (lambda ()
                     (parley-transcript-test--said-p
                      said "refused by the fake")))))))))


;;; Following a session as it starts

;; `parley-sessions' is answered by a list a test hands over, one answer
;; per look, because which sessions are live is the whole of what the
;; wait asks and a real one would have to start Claude Code.  Which
;; record is the one in the pane is left to the code under test: the
;; decoys sit in panes whose ids hold `%7' and are not it.

(defmacro parley-transcript-test--with-looks (answers &rest body)
  "Run BODY with `parley-sessions' answering each of ANSWERS in turn.
ANSWERS is a list of session lists: the first look gets the first,
and every look past the last gets the last.  BODY sees `looks', how
many looks there have been.  A look comes every twentieth of a
second and the wait gives up after one, and no look is left
scheduled afterwards for the next test to run under its own stub."
  (declare (indent 1) (debug (form body)))
  `(let ((parley-transcript--follow-interval 0.05)
         (parley-transcript--follow-timeout 1)
         (remaining ,answers)
         (looks 0))
     (unwind-protect
         (cl-letf (((symbol-function 'parley-sessions)
                    (lambda ()
                      (setq looks (1+ looks))
                      (if (cdr remaining) (pop remaining) (car remaining)))))
           ,@body)
       (cancel-function-timers #'parley-transcript--follow-pane))))

(defmacro parley-transcript-test--recording-opened (&rest body)
  "Run BODY with every session `parley-transcript' is given pushed onto `opened'.
Nothing is opened for real, so a session that should not have been
is a record on a list and not a buffer to find and kill."
  (declare (indent 0) (debug t))
  `(let ((opened nil))
     (cl-letf (((symbol-function 'parley-transcript)
                (lambda (session) (push session opened))))
       ,@body)))

(defconst parley-transcript-test--decoys
  (list (list :name "prefixed" :pane "%70"
              :session-id "70707070-0000-4000-8000-000000000070")
        (list :name "suffixed" :pane "%17"
              :session-id "17171717-0000-4000-8000-000000000017")
        (list :name "outside" :pane nil
              :session-id "00000000-0000-4000-8000-000000000000"))
  "Sessions in a pane that is not `%7', though two of the ids hold it.")

(ert-deftest parley-transcript-test-follows-the-session-that-starts-in-a-pane ()
  "A session turning up in the pane on a later look is opened where the wait began.
The command returns before the first look, which is what has Emacs
take input while the session starts.  Nothing is in the pane on
the first look and only the decoys are on the second, so the
session is the third look's.

The operator moves to the other window while the session starts.
The transcript replaces what the window he called from was
showing, the other window keeps its buffer, and he is left in the
one he moved to -- a look that opened it wherever he was by then
would land it in the other window.  No look follows the one that
opened it."
  (skip-unless (executable-find "jq"))
  (let* ((session (plist-put (parley-transcript-test--session
                              "fresh" parley-transcript-test--lines)
                             :pane "%7"))
         (elsewhere (get-buffer-create "*parley-transcript-test-elsewhere*"))
         (buffer nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let* ((here (selected-window))
                 (there (split-window)))
            (set-window-buffer there elsewhere)
            (parley-transcript-test--with-looks
                (list nil
                      parley-transcript-test--decoys
                      (append parley-transcript-test--decoys (list session)))
              (parley-transcript-follow-pane "%7")
              (should (= looks 0))
              (select-window there)
              (should (parley-transcript-test--wait
                       #'parley-transcript-test--buffers))
              (should (= looks 3))
              (should (= 1 (length (parley-transcript-test--buffers))))
              (setq buffer (car (parley-transcript-test--buffers)))
              (should (eq (buffer-local-value 'parley-buffer-session buffer)
                          session))
              (should (eq (window-buffer here) buffer))
              (should (eq (window-buffer there) elsewhere))
              (should (eq (selected-window) there))
              (parley-transcript-test--idle-for
               (* 3 parley-transcript--follow-interval))
              (should (= looks 3)))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (kill-buffer elsewhere)
      (delete-file (plist-get session :transcript)))))

(ert-deftest parley-transcript-test-follow-opens-in-the-selected-window-once-its-own-is-gone ()
  "A session that turns up after its window was deleted opens in the selected one.
The window the wait began in is deleted before the session is in
the pane, and opening it there would signal from the timer and
open nothing."
  (skip-unless (executable-find "jq"))
  (let* ((session (plist-put (parley-transcript-test--session
                              "fresh" parley-transcript-test--lines)
                             :pane "%7"))
         (buffer nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let ((here (selected-window))
                (there (split-window)))
            (parley-transcript-test--with-looks (list nil nil (list session))
              (select-window there)
              (parley-transcript-follow-pane "%7")
              (delete-window there)
              (should (parley-transcript-test--wait
                       #'parley-transcript-test--buffers))
              (setq buffer (car (parley-transcript-test--buffers)))
              (should (eq (selected-window) here))
              (should (eq (window-buffer here) buffer)))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-file (plist-get session :transcript)))))

(ert-deftest parley-transcript-test-follow-opens-no-session-in-another-pane ()
  "Sessions in other panes are never opened, however long they are there.
Two of them are in panes whose ids hold `%7' at either end, which
is what a pane matched by its head or its tail would take, and one
is outside tmux.  The wait gives up on `%7' as it does on a pane
with nothing in it."
  (parley-transcript-test--with-looks (list parley-transcript-test--decoys)
    (parley-transcript-test--recording-opened
      (parley-transcript-test--recording-messages
        (parley-transcript-follow-pane "%7")
        (should (parley-transcript-test--wait
                 (lambda () (parley-transcript-test--said-p said "%7"))))
        (should (> looks 1))
        (should-not opened)))))

(ert-deftest parley-transcript-test-follow-gives-up-on-a-pane-with-no-session ()
  "A pane no session turns up in is given up on, named, and not looked at again.
Several looks find nothing before the bound runs out, and
`parley-transcript' is never called.  Giving up is for good: a
session turning up in the pane afterwards is not opened, because
no look is left to find it."
  (let ((late (list :name "late" :pane "%7"
                    :session-id "1a7e1a7e-0000-4000-8000-000000000007")))
    (parley-transcript-test--with-looks (list nil)
      (parley-transcript-test--recording-opened
        (parley-transcript-test--recording-messages
          (parley-transcript-follow-pane "%7")
          (should (parley-transcript-test--wait
                   (lambda () (parley-transcript-test--said-p said "%7"))))
          (should (> looks 1))
          (let ((given-up-after looks))
            (setq remaining (list (list late)))
            (parley-transcript-test--idle-for
             (* 3 parley-transcript--follow-interval))
            (should (= looks given-up-after)))
          (should-not opened))))))


;;; Writing the tables

(defconst parley-transcript-test--table
  (concat "| name | what it does |\n"
          "|---|---|\n"
          "| a | short |\n"
          "| bbbbbb | a much longer cell |")
  "A table as an agent writes one, whose columns do not line up.
Its grid is 31 columns wide and so is the widest line it is
written from, so a window of 20 has room for neither and the
cells have to be wrapped to fit one.")

(defun parley-transcript-test--tables (buffer)
  "Return the overlays over a table in BUFFER, in buffer order."
  (with-current-buffer buffer
    (sort (seq-filter (lambda (overlay) (overlay-get overlay 'parley-table))
                      (overlays-in (point-min) (point-max)))
          (lambda (one other) (< (overlay-start one) (overlay-start other))))))

(defun parley-transcript-test--form (overlay)
  "Return the buffer text OVERLAY covers, which is the form parley rendered."
  (with-current-buffer (overlay-buffer overlay)
    (buffer-substring-no-properties (overlay-start overlay)
                                    (overlay-end overlay))))

(defun parley-transcript-test--source (overlay)
  "Return the table OVERLAY carries, which is the table the agent wrote."
  (overlay-get overlay 'parley-table))

(defun parley-transcript-test--text (buffer)
  "Return the whole of BUFFER's text, properties and all dropped."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defconst parley-transcript-test--drawn "│┌┬┐├┼┤╞╪╡└┴┘"
  "Every character a drawn grid stands a column boundary in.
The boundary itself, the four junctions a rule crosses one with,
and the eight a rule begins and ends in -- so a line of a grid
and a rule over, under or inside it answer
`parley-transcript-test--boundaries' the same way exactly when
each junction stands in the column a boundary stands in.")

(defun parley-transcript-test--boundaries (text &optional characters)
  "Return the columns CHARACTERS stand in on each line of TEXT, one per line.
A grid is drawn when every line of it answers this the same way,
rules and rows alike.

CHARACTERS is `parley-transcript-test--drawn' unless another set
is given, and the set to give is `|' -- the table an agent wrote
is the case that says a test of this can fail, its bars standing
in a different place on every line.

A column and not a character, which is
`parley-transcript-test--width' over what stands before the
boundary: a character hidden by
`invisible markdown-markup' takes no column, so a boundary behind
a cell of `**bold**' stands four characters further along its
line than the column it is in."
  (let ((characters (or characters parley-transcript-test--drawn)))
    (mapcar (lambda (line)
              (let ((columns nil))
                (dotimes (position (length line))
                  (when (seq-contains-p characters (aref line position))
                    (push (parley-transcript-test--width
                           (substring line 0 position))
                          columns)))
                (nreverse columns)))
            (split-string text "\n"))))

(defun parley-transcript-test--column (text column)
  "Return what COLUMN of the table TEXT holds, its cells joined with a space.
Read down the lines, which is the order a wrap leaves the cells
of a row in: a cell packed over three lines comes back as the
three pieces it was packed into, and the empty cells a
neighbouring column's wrap left behind come back as nothing.  A
rule carries no boundary a cell could stand between and so
carries no cell."
  (string-join
   (seq-remove
    #'string-empty-p
    (mapcar (lambda (line)
              (or (nth column (parley-transcript-test--cells line)) ""))
            (split-string text "\n")))
   " "))

(defun parley-transcript-test--columns (text)
  "Return how many columns the widest line of TEXT takes up on screen.
`parley-transcript-test--width' and not `length', because a table
of CJK text is aligned in columns and lines up in none, and
because a character hidden by `invisible markdown-markup' is a
character that takes up none of them -- which is the measure the
writer takes every width in a grid with."
  (apply #'max 0 (mapcar #'parley-transcript-test--width
                         (split-string text "\n"))))

(defun parley-transcript-test--unnarrowed (text)
  "Return the grid parley writes for TEXT with no column narrowed.
A width no fixture here is wider than, which is the grid a table
gets when it fits the window: every column as wide as its widest
cell."
  (parley-transcript--aligned text 1000))

(defun parley-transcript-test--visible (text)
  "Return TEXT as the operator reads it, with the hidden markup taken out.
What markdown-mode hides it marks `invisible markdown-markup', and
that value is what is taken out.  It is asked of the property and
not of `invisible-p', which is how the writer asks, so the writer
and the test measuring it are not one question asked twice."
  (let ((shown nil)
        (at 0)
        (end (length text)))
    (while (< at end)
      (let ((next (next-single-property-change at 'invisible text end)))
        (unless (eq 'markdown-markup (get-text-property at 'invisible text))
          (push (substring text at next) shown))
        (setq at next)))
    (apply #'concat (nreverse shown))))

(defun parley-transcript-test--width (text)
  "Return the columns TEXT takes up on screen, its hidden markup taking none.
`string-width' over `parley-transcript-test--visible', so a CJK
character is two columns and a character marked `invisible
markdown-markup' is none.  That markup is hidden wherever a test
asks this: a transcript buffer's `buffer-invisibility-spec' names
it, and batch Emacs's default of t hides every `invisible'."
  (string-width (parley-transcript-test--visible text)))

(defun parley-transcript-test--face-at (text string)
  "Return the faces TEXT carries where STRING first stands in it, as a list.
markdown-mode paints a table by appending `markdown-table-face'
to whatever a construct already carries, so a cell's markup comes
with two faces and the grid around it with one."
  (ensure-list (get-text-property (string-search string text)
                                  'font-lock-face text)))

(defun parley-transcript-test--all-faced-p (text face)
  "Return non-nil when every character of TEXT is painted in FACE."
  (seq-every-p (lambda (position)
                 (memq face (ensure-list
                             (get-text-property position 'font-lock-face
                                                text))))
               (number-sequence 0 (1- (length text)))))

(defun parley-transcript-test--resize (buffer width)
  "Give the selected frame WIDTH columns and render BUFFER's tables again.
BUFFER has to be in the selected window, which is the window
`parley-transcript--width' reads.

Batch Emacs never redisplays and
`parley-transcript--realign-tables' runs during redisplay, so the
hook it is on is run here by hand.  What is under test is what
the hook does; that `parley-transcript-mode' puts it on the
buffer's own value is what makes it the hook Emacs will call."
  (set-frame-width (selected-frame) width)
  (with-current-buffer buffer
    (run-hooks 'window-configuration-change-hook)))

(defun parley-transcript-test--cells (line)
  "Return the cells LINE holds, trimmed, one for each column of the table.
What stands between two `│', less the two outer ones, which are
the edges of the grid and not cells.  A line of a wrapped row
answers this with as many cells as any other row of the grid, and
with an empty one wherever that row's cell has run out of words
before its neighbours have; a rule carries no `│' at all and so
holds no cell.

A bar a cell holds is none of this: `│' is the only character the
writer draws a boundary in, so the `|' inside `[[target|link
words]]' divides nothing here."
  (mapcar #'string-trim (butlast (cdr (split-string line "│")))))

(ert-deftest parley-transcript-test-draws-the-grid-it-renders-a-table-into ()
  "The grid a table is rendered into is drawn, at a width it fits and at one it does not.

Every column boundary is `│', at each end of a line as well as
between two cells.  The rule between the header and the body is
drawn from `╞', `╪', `╡' and `═', with none of the agent's dashes
or colons left in it: how a column is aligned is not something
anyone reads off a drawn table, and the padding is what says it
here.  And a rule of `┌─┬─┐' opens the grid with `└─┴─┘' to
close, each junction standing in the column a boundary stands in.

A wrapped grid is drawn the same way.  Every line of a row
carries the boundaries, and the rules stand above the first row
and below the last however many lines the rows between them take.
Its last row takes three, so a rule of `├─┼─┤' stands between its
two body rows as well, where the grid that fits has none.

The drawing costs the grid no width: the fixture's grid is the 31
columns it would be written in bars and dashes, and wrapped into
20 it is 20.  Each character drawn here takes the one column the
character it stands for took.

Both grids are pinned line for line, because where a junction
stands is the whole of what is under test and no measurement of a
line can say where one is.  That no bar is left in either is
pinned beside them: a cell holds the only bars a drawn grid can
show, and neither of these cells holds one."
  (let ((aligned (parley-transcript-test--unnarrowed
                  parley-transcript-test--table))
        (wrapped (parley-transcript--aligned parley-transcript-test--table 20)))
    (should (equal '("┌────────┬────────────────────┐"
                     "│ name   │ what it does       │"
                     "╞════════╪════════════════════╡"
                     "│ a      │ short              │"
                     "│ bbbbbb │ a much longer cell │"
                     "└────────┴────────────────────┘")
                   (split-string aligned "\n")))
    (should (equal '("┌────────┬─────────┐"
                     "│ name   │ what it │"
                     "│        │ does    │"
                     "╞════════╪═════════╡"
                     "│ a      │ short   │"
                     "├────────┼─────────┤"
                     "│ bbbbbb │ a much  │"
                     "│        │ longer  │"
                     "│        │ cell    │"
                     "└────────┴─────────┘")
                   (split-string wrapped "\n")))
    (should (= 31 (parley-transcript-test--columns aligned)))
    (should (= 20 (parley-transcript-test--columns wrapped)))
    (should-not (string-search "|" aligned))
    (should-not (string-search "|" wrapped))))

(ert-deftest parley-transcript-test-rules-apart-the-rows-of-a-tall-body ()
  "Every two body rows are ruled apart when one of them is over two lines tall.

At 20 the last row of the first table takes three lines, so a
rule of `├─┼─┤' stands between every two of its body rows, the
two short ones included.  At 25 its tallest takes two and there
is none: it is the width a table is rendered to that decides, on
the one table.  The header of the second takes four lines at 20
and its body one each, and it has none either, because the header
is not a body row.  Nor is either of the two rows the third holds
above its delimiter row, so its tall body row rules its body
apart and nothing stands between those two.  The rule under the
header is `╞═╪═╡' in all four.

Each grid is pinned line for line: a writer that ruled every
table, or none, or ruled on the header's height, or between the
rows of a header, fails one of them, and so does one ruling on
rows of two lines."
  (let ((table (concat "| name | what it does |\n"
                       "|---|---|\n"
                       "| a | short |\n"
                       "| c | brief |\n"
                       "| bbbbbb | a much longer cell |"))
        (tall-header (concat "| a very long header cell that wraps a lot | b |\n"
                             "|---|---|\n"
                             "| x | y |\n"
                             "| z | w |"))
        (two-headers (concat "| h | i |\n"
                             "| j | k |\n"
                             "|---|---|\n"
                             "| x | a much longer cell |\n"
                             "| z | w |")))
    (should (equal '("┌────────┬─────────┐"
                     "│ name   │ what it │"
                     "│        │ does    │"
                     "╞════════╪═════════╡"
                     "│ a      │ short   │"
                     "├────────┼─────────┤"
                     "│ c      │ brief   │"
                     "├────────┼─────────┤"
                     "│ bbbbbb │ a much  │"
                     "│        │ longer  │"
                     "│        │ cell    │"
                     "└────────┴─────────┘")
                   (split-string (parley-transcript--aligned table 20) "\n")))
    (should (equal '("┌────────┬──────────────┐"
                     "│ name   │ what it does │"
                     "╞════════╪══════════════╡"
                     "│ a      │ short        │"
                     "│ c      │ brief        │"
                     "│ bbbbbb │ a much       │"
                     "│        │ longer cell  │"
                     "└────────┴──────────────┘")
                   (split-string (parley-transcript--aligned table 25) "\n")))
    (should (equal '("┌──────────────┬───┐"
                     "│ a very long  │ b │"
                     "│ header cell  │   │"
                     "│ that wraps a │   │"
                     "│ lot          │   │"
                     "╞══════════════╪═══╡"
                     "│ x            │ y │"
                     "│ z            │ w │"
                     "└──────────────┴───┘")
                   (split-string (parley-transcript--aligned tall-header 20)
                                 "\n")))
    (should (equal '("┌───┬──────────┐"
                     "│ h │ i        │"
                     "│ j │ k        │"
                     "╞═══╪══════════╡"
                     "│ x │ a much   │"
                     "│   │ longer   │"
                     "│   │ cell     │"
                     "├───┼──────────┤"
                     "│ z │ w        │"
                     "└───┴──────────┘")
                   (split-string (parley-transcript--aligned two-headers 16)
                                 "\n")))))

(defconst parley-transcript-test--grid-tables
  (list (concat "| name | what it does |\n"
                "|---|---|\n"
                "| bbbbbb | a much longer cell |\n"
                "| [[target|link words]] | y |")
        (concat "| a | b |\n"
                "|---|---|\n"
                "| α | 漢字 |"))
  "The tables the drawn grid is held over in both environments.
The first carries a wiki link whose bar is the agent's and no
boundary, and it is the one a narrow window wraps.  The second
holds `α', which the default environment counts one column and
Japanese two, and `漢字', two columns a character in both.")

(defun parley-transcript-test--grids (environment width)
  "Return the grids of `parley-transcript-test--grid-tables' under ENVIRONMENT.
ENVIRONMENT is set before the transcript buffer is set up, and
the tables are rendered into a window WIDTH columns wide.  Each
grid comes back as its lines, as the operator reads them.

Measured in the transcript buffer, which is where the operator
reads it, every grid is asserted here to be drawn one column to
each drawn character, every line as wide as every other, and
every boundary standing in one column on every line -- rules and
rows alike, so a junction stands where a boundary does.

The environment is put back afterwards, and the fontify buffer
is left as the last render left it: it outlives every transcript
buffer, so a grid measured there under the previous environment
is the thing the second call of a pair would catch."
  (let ((environment-before current-language-environment)
        (columns (frame-width))
        (markdown-enable-wiki-links t))
    (unwind-protect
        (progn
          (set-language-environment environment)
          (parley-transcript-test--with-session
              (mapcar #'parley-transcript-test--text-turn
                      parley-transcript-test--grid-tables)
            (parley-transcript-test--wait
             (lambda () (= 2 (length (parley-transcript-test--tables buffer)))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (parley-transcript-test--resize buffer width))
            (with-current-buffer buffer
              (mapcar
               (lambda (overlay)
                 (let* ((form (buffer-substring (overlay-start overlay)
                                                (overlay-end overlay)))
                        (lines (split-string form "\n")))
                   (dolist (character (string-to-list
                                       parley-transcript--drawn-characters))
                     (should (= 1 (char-width character))))
                   (should (= 1 (length
                                (seq-uniq
                                 (mapcar #'parley-transcript-test--width
                                         lines)))))
                   (should (= 1 (length (seq-uniq
                                         (parley-transcript-test--boundaries
                                          form)))))
                   (split-string (parley-transcript-test--visible form)
                                 "\n")))
               (parley-transcript-test--tables buffer)))))
      (set-frame-width (selected-frame) columns)
      (set-language-environment environment-before))))

(ert-deftest parley-transcript-test-draws-the-grid-in-both-environments ()
  "Each of the three tables is drawn to the column in both language environments.

The first table is rendered where it fits and in a window of 34,
where the column the wiki link stands in cannot narrow past the
link and the other wraps; the second where it fits.  Each grid is
pinned line for line: every boundary `│', the rule between the
header and the body `╞═╪═╡', a rule of `┌─┬─┐' opening it and one
of `└─┴─┘' closing it.  In the wrapped grid every line of a row
carries the boundaries, the rules stand above its first row and
below its last, and a row three lines tall puts `├─┼─┤' between
its two body rows.  `parley-transcript-test--grids' holds each
of them to one column a drawn character and one column a boundary
on every line, measured in the transcript buffer.

The bar in `[[target|link words]]' is the agent's and stands in
its cell as he wrote it: the line holding the link has three
boundaries and that one bar, and nothing drawn in its place.

Japanese counts box-drawing characters two columns and `α' two,
where the default counts both one, which the environment is
asserted to do before its grids are, so a run where it did not
could not pass by measuring nothing.  So the `α' table is pinned
a column wider in Japanese -- the cell is measured under the
environment -- while its drawn characters stay one column each.
The default runs first, because the buffer every cell is measured
in outlives the transcript buffer, and a Japanese grid measured
under the default's widths is what that order catches."
  (skip-unless (executable-find "jq"))
  (let ((wide '("┌───────────────────────┬────────────────────┐"
                "│ name                  │ what it does       │"
                "╞═══════════════════════╪════════════════════╡"
                "│ bbbbbb                │ a much longer cell │"
                "│ [[target|link words]] │ y                  │"
                "└───────────────────────┴────────────────────┘"))
        (wrapped '("┌───────────────────────┬────────┐"
                   "│ name                  │ what   │"
                   "│                       │ it     │"
                   "│                       │ does   │"
                   "╞═══════════════════════╪════════╡"
                   "│ bbbbbb                │ a much │"
                   "│                       │ longer │"
                   "│                       │ cell   │"
                   "├───────────────────────┼────────┤"
                   "│ [[target|link words]] │ y      │"
                   "└───────────────────────┴────────┘")))
    (dolist (case `(("English" 1
                     ("┌───┬──────┐"
                      "│ a │ b    │"
                      "╞═══╪══════╡"
                      "│ α │ 漢字 │"
                      "└───┴──────┘"))
                    ("Japanese" 2
                     ("┌────┬──────┐"
                      "│ a  │ b    │"
                      "╞════╪══════╡"
                      "│ α │ 漢字 │"
                      "└────┴──────┘"))))
      (pcase-let ((`(,environment ,drawn ,alpha) case))
        (let ((environment-before current-language-environment))
          (unwind-protect
              (progn
                (set-language-environment environment)
                (should (= drawn (string-width "│")))
                (should (= drawn (string-width "α"))))
            (set-language-environment environment-before)))
        (should (equal (list wide alpha)
                       (parley-transcript-test--grids environment 100)))
        (let ((grids (parley-transcript-test--grids environment 34)))
          (should (equal (list wrapped alpha) grids))
          (dolist (grid grids)
            (dolist (line grid)
              (should-not (string-search "-" line))
              (should-not (string-search ":" line))))
          (let ((line (seq-find (lambda (line)
                                  (string-search "[[target|link words]]" line))
                                (car grids))))
            (should (= 3 (seq-count (lambda (c) (eq c ?│)) line)))
            (should (= 1 (seq-count (lambda (c) (eq c ?|)) line)))))))))

(ert-deftest parley-transcript-test-holds-the-header-rule-to-one-column ()
  "The header rule is one column a character whatever an environment answers.

Japanese, Chinese-GB and Korean count `═', `╞', `╪' and `╡' one
column already, so no environment this suite can switch to tells
a width table holding them to one from one leaving them to its
parent.  The widths here are those of an environment counting
them two, installed as the default the way
`set-language-environment' installs its own, and they are
asserted to be two under it before the grid is measured, so the
case cannot pass by measuring nothing.  Under the table a
transcript buffer carries, every line of the grid is as wide as
every other, the header rule's among them."
  (let ((grid (split-string (parley-transcript--aligned
                             (concat "| name | what it does |\n"
                                     "|---|---|\n"
                                     "| a | short |\n"
                                     "| bbbbbb | a much longer cell |")
                             20)
                            "\n"))
        (wide (make-char-table nil)))
    (set-char-table-parent wide (default-value 'char-width-table))
    (dolist (character (string-to-list "═╞╪╡"))
      (aset wide character 2))
    (with-temp-buffer
      (let ((char-width-table wide))
        (should (= 8 (string-width "═╞╪╡")))
        (setq-local char-width-table (parley-transcript--drawn-width-table))
        (should (member "╞════════╪═════════╡" grid))
        (should (equal '(20) (seq-uniq (mapcar #'string-width grid))))))))

(ert-deftest parley-transcript-test-renders-a-table-as-the-buffers-own-text ()
  "A table stands in the buffer as the text of the form parley rendered.

The buffer is a rendering throughout and a table is no exception:
what stands there is the aligned form as text, with no `display'
property over any of it.  A form shown through one is not text --
the buffer's own machinery never looks inside it, so nothing in
such a table could ever be a button, which `button-at' and
`next-button' find by walking buffer positions.

The table the agent wrote is on the overlay instead, and is gone
from the buffer: a rendering that left the text alone fails the
alignment, and one that kept the source under the form fails the
last assertion.

The faces are in `font-lock-face' and nothing carries `face'.
`font-lock-defaults' is `(nil t)' in a comint buffer, so global
font lock turns on there with no keywords at all and stripping
`face' is the only thing left for it to do.

Two turns, each with a table in it, because where a table is is
an offset into what the render pass returned: the second table's
is one the length of the first turn's block into that string, and
a pass that forgot to count the turns before it would render over
the wrong text and pass everything else here.

The rows of that second one end without the closing bar the first
one's have, which is the other way an agent writes a table, and
its last cell is one column wide -- which is the cell a reader
loses first when it takes the closing bar for granted.  Every
cell of it is read out of what was rendered for that reason, and
each of those one-column cells is a character the rest of the
table does not hold."
  (skip-unless (executable-find "jq"))
  (let ((other (concat "| id | flag\n"
                       "|---|---\n"
                       "| 1 | x\n"
                       "| 22 | q")))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--text-turn
               (concat "Here it is:\n\n" parley-transcript-test--table
                       "\n\nand that is all"))
              (parley-transcript-test--text-turn (concat "And again:\n\n" other)))
      (let* ((overlays (parley-transcript-test--wait
                        (lambda ()
                          (let ((found (parley-transcript-test--tables buffer)))
                            (and (= 2 (length found)) found)))))
             (forms (mapcar #'parley-transcript-test--form overlays)))
        (should (= 2 (length overlays)))
        (should (equal (list parley-transcript-test--table other)
                       (mapcar #'parley-transcript-test--source overlays)))
        (dolist (form forms)
          (should (= 1 (length (seq-uniq (parley-transcript-test--boundaries form))))))
        (should (< 1 (length (seq-uniq (parley-transcript-test--boundaries
                                        parley-transcript-test--table "|")))))
        (dolist (cell '("name" "what it does" "bbbbbb" "a much longer cell"))
          (should (string-search cell (car forms))))
        (dolist (cell '("id" "flag" "1" "x" "22" "q"))
          (should (string-search cell (cadr forms))))
        (dolist (overlay overlays)
          (should-not (overlay-get overlay 'display))
          (with-current-buffer buffer
            (let ((start (overlay-start overlay))
                  (end (overlay-end overlay)))
              (should-not (text-property-not-all start end 'display nil))
              (should-not (text-property-not-all start end 'face nil))
              (should (parley-transcript-test--all-faced-p
                       (buffer-substring start end) 'markdown-table-face)))))
        (should-not (string-search parley-transcript-test--table
                                   (parley-transcript-test--text buffer)))))))

(ert-deftest parley-transcript-test-draws-a-table-a-message-carries ()
  "A table in a message between two sessions is drawn as an agent's is.
What was said is rendered as an assistant turn's text is, its
tables with it, at the receiving end and at the sending one.
Where a table is is an offset into what the render pass returned,
and the line heading a message stands in front of what was said,
so a pass that forgot to count that line would lay the overlay
over the wrong text.  What was received is the origin's body, so
the heading stands directly over the body's first line."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--received
             (concat "Here:\n\n" parley-transcript-test--table))
            (parley-transcript-test--send
             "name" "extended orc watch"
             (concat "And here:\n\n" parley-transcript-test--table)))
    (let ((overlays (parley-transcript-test--wait
                     (lambda ()
                       (let ((found (parley-transcript-test--tables buffer)))
                         (and (= 2 (length found)) found))))))
      (should (equal (mapcar #'parley-transcript-test--source overlays)
                     (list parley-transcript-test--table
                           parley-transcript-test--table)))
      (dolist (form (mapcar #'parley-transcript-test--form overlays))
        (should (= 1 (length (seq-uniq
                              (parley-transcript-test--boundaries form))))))
      (should (string-prefix-p (concat "\n● Message from "
                                       parley-transcript-test--sender
                                       "\n\nHere:\n\n")
                               (parley-transcript-test--text buffer))))))

(ert-deftest parley-transcript-test-draws-a-table-that-needs-no-aligning ()
  "A table the agent lined up himself is drawn like every other one.

There is no column to narrow and no cell to move, and the grid is
drawn all the same: what he typed is the source and what stands
in the buffer is the rendering of it, so the two are not the same
text and the table he typed is nowhere in the buffer.  It is
still his, on the overlay, which is the only place it is now.

The grid is pinned character for character first, so a writer
that handed this table back untouched fails here rather than
passing the rest by having done nothing."
  (skip-unless (executable-find "jq"))
  (let ((text (concat "| name | power |\n"
                      "|------|-------|\n"
                      "| a    | b     |"))
        (grid (concat "┌──────┬───────┐\n"
                      "│ name │ power │\n"
                      "╞══════╪═══════╡\n"
                      "│ a    │ b     │\n"
                      "└──────┴───────┘")))
    (should (equal grid (parley-transcript-test--unnarrowed text)))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--text-turn text))
      (let ((overlay (car (parley-transcript-test--wait
                           (lambda ()
                             (parley-transcript-test--tables buffer))))))
        (should (equal text (parley-transcript-test--source overlay)))
        (should (equal grid (parley-transcript-test--form overlay)))
        (should-not (string-search text (parley-transcript-test--text buffer)))
        (with-current-buffer buffer
          (let ((start (overlay-start overlay))
                (end (overlay-end overlay)))
            (should-not (text-property-not-all start end 'display nil))
            (should-not (text-property-not-all start end 'invisible nil))
            (should (parley-transcript-test--all-faced-p
                     (buffer-substring start end) 'markdown-table-face))))))))

(ert-deftest parley-transcript-test-renders-a-table-again-at-a-new-width ()
  "A table is rendered again for the width of the window, from the agent's table.

Wide enough and it is aligned; too narrow for the aligned form
and its cells are wrapped into the window instead, over as many
lines as they need.  Widened again it comes back to exactly the
form it had before, and that is what says the render reads the
table off the overlay and not the grid out of the buffer: every
line of a wrapped row reads back as a row of its own, so a table
parsed out of the wrapped form would come back aligned to
something the agent never wrote.

The table on the overlay is asserted unchanged through all three
widths.  It is what a render is computed from and the text is
what a render throws away, which is the trade this rendering
makes: the source is the overlay's and no longer the buffer's."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn parley-transcript-test--table))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda () (parley-transcript-test--tables buffer)))))
                (aligned nil))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (parley-transcript-test--resize buffer 100)
              (setq aligned (parley-transcript-test--form overlay))
              (should (= 1 (length (seq-uniq
                                    (parley-transcript-test--boundaries aligned)))))
              (should (equal parley-transcript-test--table
                             (parley-transcript-test--source overlay)))
              (parley-transcript-test--resize buffer 20)
              (let ((wrapped (parley-transcript-test--form overlay))
                    (narrow (window-body-width (selected-window))))
                (should (> (parley-transcript-test--columns aligned) narrow))
                (should (<= (parley-transcript-test--columns wrapped) narrow))
                (should (< (length (split-string aligned "\n"))
                           (length (split-string wrapped "\n"))))
                (should (= 1 (length (seq-uniq
                                      (parley-transcript-test--boundaries wrapped)))))
                (should (string-search wrapped
                                       (parley-transcript-test--text buffer)))
                (should (equal parley-transcript-test--table
                               (parley-transcript-test--source overlay))))
              (parley-transcript-test--resize buffer 100)
              (should (equal aligned (parley-transcript-test--form overlay))))
            (should (equal parley-transcript-test--table
                           (parley-transcript-test--source overlay)))))
      (set-frame-width (selected-frame) columns))))

;; Batch Emacs draws every face one pixel wide, so a font twice the
;; frame's character is stood in for the table face.
(defmacro parley-transcript-test--with-wide-table-face (&rest body)
  "Run BODY with the table face remapped twice as wide as the frame's character.
`font-at' answers a font of that width for a string faced in
`markdown-table-face' and asked about in a buffer with any face
remapping in it -- which is what `buffer-face-mode',
`text-scale-mode' and an operator's `face-remap-add-relative' all
leave -- and nil, a frame with no fonts, for everything else."
  (declare (indent 0) (debug (body)))
  `(cl-letf* ((wide (* 2 (frame-char-width)))
              ((symbol-function 'font-at)
               (lambda (position &optional _window string)
                 (and string face-remapping-alist
                      (memq 'markdown-table-face
                            (ensure-list (get-text-property position 'face
                                                            string)))
                      'parley-transcript-test--wide-font)))
              ((symbol-function 'font-info)
               (lambda (font &optional _frame)
                 (should (eq font 'parley-transcript-test--wide-font))
                 (let ((info (make-vector 12 0)))
                   (aset info 11 wide)
                   info))))
     ,@body))

(ert-deftest parley-transcript-test-fits-a-table-in-characters-of-its-face ()
  "A table face twice as wide as the frame's character gets half the columns.

The window is 40 columns and the grid 31, so in the frame's
character the table is aligned; with the table face remapped
twice as wide it has room for 20 characters, and the form is the
one a width of 20 writes."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn parley-transcript-test--table))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda () (parley-transcript-test--tables buffer)))))
                (half (with-current-buffer buffer
                        (parley-transcript--aligned parley-transcript-test--table
                                                    20))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (parley-transcript-test--resize buffer 40)
              (should (= 40 (window-body-width)))
              (let ((aligned (parley-transcript-test--form overlay)))
                (should-not (equal half aligned))
                (parley-transcript-test--with-wide-table-face
                  (with-current-buffer buffer
                    (face-remap-add-relative 'fixed-pitch :height 2.0))
                  (parley-transcript-test--resize buffer 40)
                  (should (equal half (parley-transcript-test--form overlay))))))))
      (set-frame-width (selected-frame) columns))))

(ert-deftest parley-transcript-test-renders-a-table-again-at-a-change-of-font ()
  "Turning a font mode on or off renders the tables again, with no window changed.

`buffer-face-mode' and `text-scale-mode' each remap the face the
grid is drawn in, turned on the table is rendered to the half of
the window the wider face has room for, and turned off it comes
back to the form it had.  Nothing here runs a window hook."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn parley-transcript-test--table))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda () (parley-transcript-test--tables buffer)))))
                (half (with-current-buffer buffer
                        (parley-transcript--aligned parley-transcript-test--table
                                                    20))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (parley-transcript-test--resize buffer 40)
              (let ((aligned (parley-transcript-test--form overlay)))
                (should-not (equal half aligned))
                (parley-transcript-test--with-wide-table-face
                  (with-current-buffer buffer
                    (buffer-face-mode 1)
                    (should (equal half (parley-transcript-test--form overlay)))
                    (buffer-face-mode -1)
                    (should (equal aligned (parley-transcript-test--form overlay)))
                    (text-scale-set 1)
                    (should (equal half (parley-transcript-test--form overlay)))
                    (text-scale-set 0)
                    (should (equal aligned
                                   (parley-transcript-test--form overlay)))))))))
      (set-frame-width (selected-frame) columns))))

;; A test's own hook is put on through the mode hook, which is where an
;; operator's goes: the buffer-local value is cleared on the way into
;; the mode, and the first render comes after it.
(defmacro parley-transcript-test--with-table-calls (&rest body)
  "Run BODY with `calls' the list of calls to `parley-transcript-table-functions'.
Each call is recorded as (START END TEXT INHIBITED), newest first:
the bounds it was called with, the text between them, and the
value `inhibit-modification-hooks' had in it."
  (declare (indent 0) (debug (body)))
  `(let* ((calls nil)
          (parley-transcript-mode-hook
           (list (lambda ()
                   (add-hook 'parley-transcript-table-functions
                             (lambda (start end)
                               (push (list start end
                                           (buffer-substring-no-properties
                                            start end)
                                           inhibit-modification-hooks)
                                     calls))
                             nil t)))))
     ,@body))

(ert-deftest parley-transcript-test-hands-a-rendered-table-to-the-hook ()
  "Every render calls the hook with the bounds of the form it wrote.

The first render, as the table arrives, and the render a change
of width writes: each time the bounds are the overlay's, and the
text between them is the form -- so a caller decorating from them
decorates the table and nothing either side of it.  The width
changes from one the aligned form fits to one it does not, so the
second form is a different length from the first and bounds left
over from the first render would not delimit it.

The hook is called with the modification hooks bound, which is
what says it ran outside `with-silent-modifications'."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-table-calls
          (parley-transcript-test--with-session
              (list (parley-transcript-test--text-turn parley-transcript-test--table))
            (let ((overlay (car (parley-transcript-test--wait
                                 (lambda () (parley-transcript-test--tables buffer))))))
              (should (equal (list (list (overlay-start overlay)
                                         (overlay-end overlay)
                                         (parley-transcript-test--form overlay)
                                         nil))
                             calls))
              (save-window-excursion
                (set-window-buffer (selected-window) buffer)
                (parley-transcript-test--resize buffer 100)
                (let ((aligned (parley-transcript-test--form overlay)))
                  (setq calls nil)
                  (parley-transcript-test--resize buffer 20)
                  (should-not (equal aligned
                                     (parley-transcript-test--form overlay))))
                (should (equal (list (list (overlay-start overlay)
                                           (overlay-end overlay)
                                           (parley-transcript-test--form overlay)
                                           nil))
                               calls))))))
      (set-frame-width (selected-frame) columns))))

(ert-deftest parley-transcript-test-hands-the-hook-nothing-it-did-not-write ()
  "A render that writes no form calls the hook with nothing.

A table of delimiter rows alone renders to nil, and a table the
operator has edited is dropped at the next render: in neither is
there text parley wrote for the bounds to delimit.  The table
with rows in it arrives after the one of delimiters, so waiting
for it is waiting past the other, and its one call is what says
the hook was on the buffer while both were rendered."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-table-calls
          (parley-transcript-test--with-session
              (list (parley-transcript-test--text-turn "| --- | --- |")
                    (parley-transcript-test--text-turn parley-transcript-test--table))
            (let ((overlay (car (parley-transcript-test--wait
                                 (lambda ()
                                   (parley-transcript-test--tables buffer))))))
              (should (= 1 (length calls)))
              (should (equal (parley-transcript-test--form overlay)
                             (nth 2 (car calls))))
              (save-window-excursion
                (set-window-buffer (selected-window) buffer)
                (parley-transcript-test--resize buffer 100)
                (with-current-buffer buffer
                  (let ((inhibit-read-only t))
                    (save-excursion
                      (goto-char (+ 2 (overlay-start overlay)))
                      (insert "!"))))
                (setq calls nil)
                (parley-transcript-test--resize buffer 20)
                (should-not (parley-transcript-test--tables buffer))
                (should-not calls)))))
      (set-frame-width (selected-frame) columns))))

(ert-deftest parley-transcript-test-wraps-a-cell-of-prose-into-the-width ()
  "A table a cell of prose takes past the width is wrapped into it.

Lining a wide table up makes it wider: the cell of prose sets its
column's width and the table runs off the window.  Wrapping that
cell over several lines and growing the row to match is what
makes it fit, and the grid with nothing narrowed is measured here
too so that a rendering which merely stopped wrapping would fail
rather than pass by having done nothing.

Every line of the wrapped row stands in the same columns as the
rest of the table, which is asserted three ways: the bars of
every line are in one place, the row of short cells is still one
line with each cell in its own column, and the lines the prose
wrapped over carry an empty first cell rather than stopping
short.

The prose is read back out of the column it was wrapped in and
joined, because a wrap that dropped a word or put one in the
wrong column would leave the grid as square as ever.

The table is written with its first column marked left and its
second right, because the marks are the agent's and the wrapped
form has to carry them: a column he marked is one he meant to be
read that way.  What carries them is the padding, which
`parley-transcript-test-pads-a-cell-as-its-column-is-marked'
pins; the row between the header and the body is drawn, and what
is asserted of it here is that his colons and dashes are gone
from it."
  (let* ((prose "a cell of prose long enough to run past the edge of the window")
         (text (concat "| step | what it does |\n"
                       "|:---|---:|\n"
                       "| one | " prose " |\n"
                       "| two | short |"))
         (width 40)
         (form (parley-transcript--aligned text width))
         (rows (mapcar #'parley-transcript-test--cells (split-string form "\n"))))
    (should form)
    (should (> (parley-transcript-test--columns
                (parley-transcript-test--unnarrowed text))
               width))
    (should (<= (parley-transcript-test--columns form) width))
    (should (= 1 (length (seq-uniq (parley-transcript-test--boundaries form)))))
    (should (member '("step" "what it does") rows))
    (should (member '("two" "short") rows))
    (should (string-match-p "\\`╞═+╪═+╡\\'" (nth 2 (split-string form "\n"))))
    (let ((wrapped (seq-take-while
                    (lambda (row) (member (car row) '("one" "")))
                    (seq-drop-while (lambda (row) (not (equal (car row) "one")))
                                    rows))))
      (should (< 1 (length wrapped)))
      (should (equal "one" (car (car wrapped))))
      (should (seq-every-p (lambda (row) (equal "" (car row))) (cdr wrapped)))
      (should (equal prose (string-join (mapcar #'cadr wrapped) " "))))))

(ert-deftest parley-transcript-test-wraps-a-column-that-is-not-the-last ()
  "A table with a column wrapped before its last one is written all the same.

A wrap takes the cells of one row down the lines it spreads over,
so read across a line the grid says the head of the first cell,
the head of the second and the head of the third where the table
says the whole of the first before the second begins.

Each column is read back down the lines of the grid here and
joined, which is the order that survives a wrap, and has to say
what the table's own column says.  What it has to say is written
out rather than read out of the table: the table is written in
bars and the grid is drawn in boundaries, so one reading cannot
be asked of both.

That two columns wrapped is asserted rather than assumed: the
grid is taller than the table and every line of it stands in the
same columns."
  (let ((text (concat "| step | what it does | when |\n"
                      "|---|---|---|\n"
                      "| one | a first cell of prose | before the rest |\n"
                      "| two | short | after |"))
        (width 34))
    (let ((form (parley-transcript--aligned text width)))
      (should form)
      (should (<= (parley-transcript-test--columns form) width))
      (should (< (length (split-string text "\n"))
                 (length (split-string form "\n"))))
      (should (= 1 (length (seq-uniq (parley-transcript-test--boundaries form)))))
      (dolist (column '((0 . "step one two")
                        (1 . "what it does a first cell of prose short")
                        (2 . "when before the rest after")))
        (should (equal (cdr column)
                       (parley-transcript-test--column form (car column))))))))

(ert-deftest parley-transcript-test-keeps-the-spacing-of-a-cell-that-fits ()
  "A cell inside its column stands as the agent typed it, spacing and all.

Packing puts one space between two pieces, which is what a wrap
has to do to a cell it spreads over lines.  A cell nothing has to
be moved in is not packed at all, so two spaces he typed are two
spaces the operator reads -- and that is every cell of every
table that fits the window.

The same table narrowed is asserted packed beside it, so a form
that merely looked untouched could not pass this by being the
only form this cell has."
  (let ((text "| id | note |\n|---|---|\n| 1 | two  spaces here |"))
    (should (string-search "two  spaces here"
                           (parley-transcript-test--unnarrowed text)))
    (let ((narrow (parley-transcript--aligned text 20)))
      (should (string-search "two spaces" narrow))
      (should-not (string-search "two  spaces" narrow)))))

(ert-deftest parley-transcript-test-leaves-a-table-nothing-narrows-too-wide ()
  "A table holding a word longer than the window stays wider than the window.

Wrapping packs words and never breaks one, so a column holding a
word that will not fit gives nothing and the table settles wider
than the width it was rendered for.  That is the honest outcome:
a table past the edge is one the operator can still read back,
where a word broken across two lines costs him the word.

The width it settles at is what this pins, and 45 is that width
by arithmetic: 34 columns for the word, 4 for `step', and 7 for
the bars and the spaces a grid of two columns spends.  The floor
under the incompressible column is what puts it there -- without
one the packing would narrow both columns to nothing, the word
would stand past its column's edge anyway, and the bars of the
line it stands on would land nowhere near the bars of the rest.
Both assertions fail then, which is the case the floor is for:
the word stands whole at any width and asserting that alone would
pass however the columns were computed.

The packing is then asked directly for a cell at a width the
floor would never hand it, because the floor is exactly what
keeps it from being asked: a packing that broke a word is
unreachable through the table and is pinned here instead."
  (let* ((word "supercalifragilisticexpialidocious")
         (text (concat "| step | note |\n"
                       "|---|---|\n"
                       "| one | " word " |\n"
                       "| two | a cell of prose that wrapping can narrow |"))
         (form (parley-transcript--aligned text 20))
         (rows (mapcar #'parley-transcript-test--cells (split-string form "\n"))))
    (should form)
    (should (member (list "one" word) rows))
    (should (= 45 (parley-transcript-test--columns form)))
    (should (= 1 (length (seq-uniq (parley-transcript-test--boundaries form)))))
    (should (equal (list word "and")
                   (parley-transcript--wrapped-cell (concat word " and") 5)))))

(ert-deftest parley-transcript-test-wraps-a-cell-of-cjk-by-the-columns-it-takes ()
  "A table of CJK text is wrapped by the columns it displays in, not its characters.

A CJK character is one character and two columns, so a grid
padded to the character is a grid that lines up in none: every
line would carry the same number of characters and each a
different number of columns.  What that costs is the grid
itself, which is the whole of what a table is for.

The lines are measured in columns for that reason, and against
each other rather than against the width alone -- padding by the
character leaves a line short of the width rather than past it,
so a table that merely fits says nothing about it.

Two widths, because the column is measured twice over and each
measurement binds at one of them.  At 30 it is the packing that
decides, which fills a column it is given; at 14 there is no
width left to give and it is the floor under the column, which is
the widest word standing in it.  A floor counted in characters
sits under a CJK column at half the height it needs, the word it
was meant to keep room for stands past the edge of its column,
and the grid the other width asserts goes with it."
  (let* ((text (concat "| id | note |\n"
                       "|---|---|\n"
                       "| 1 | 日本語 の テキスト が ここ に あります |\n"
                       "| 22 | short |"))
         (wide (parley-transcript--aligned text 30))
         (narrow (parley-transcript--aligned text 14)))
    (should (> (parley-transcript-test--columns
                (parley-transcript-test--unnarrowed text))
               30))
    (should (<= (parley-transcript-test--columns wide) 30))
    (dolist (form (list wide narrow))
      (should form)
      (should (= 1 (length (seq-uniq (mapcar #'string-width
                                             (split-string form "\n")))))))))

(ert-deftest parley-transcript-test-hides-the-markup-in-a-cell ()
  "A cell's markup is painted and hidden, and the grid stands at either width.

Everywhere else in a message `**bold**' shows as bold and
`code' as code, because the fontification has markup hiding
on and the render pass copies what markdown-mode marked
`invisible'.  A cell is no exception, and what it takes is one
writer: a character hidden by `invisible markdown-markup' costs
no column, and every width in the grid is measured so that it
costs none.

The markers are read back out of the form with
`parley-transcript-test--visible', which is what the operator
sees, and the faces are read off the text the markers stand
around.

The first column is what says the measurement is the rendering's:
`**bold**' is eight characters and four columns, `plainlonger' is
eleven of each, and they are one field of eleven.  Measured by
the character they are a field of eleven and one of eight, and
every bar behind the first on that line lands four columns early
-- which is the assertion over the bars, at both widths.

Both widths through the window, because a table that fits it and
a table wrapped into it are the same writer and the properties
have to survive the buffer either way: font lock runs in a comint
buffer with no keywords at all, and `invisible' is not what it
strips."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width))
        (text (concat "| name | note |\n"
                      "|---|---|\n"
                      "| **bold** | `code` and [text](http://example.com)"
                      " and more words here |\n"
                      "| plainlonger | x |")))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn text))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda ()
                                 (parley-transcript-test--tables buffer))))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (dolist (width '(100 40))
                (parley-transcript-test--resize buffer width)
                (with-current-buffer buffer
                  (let* ((form (buffer-substring (overlay-start overlay)
                                                 (overlay-end overlay)))
                         (shown (parley-transcript-test--visible form)))
                    (should (<= (parley-transcript-test--columns form) width))
                    (should (= 1 (length (seq-uniq
                                          (parley-transcript-test--boundaries form)))))
                    (dolist (marker '("**" "`" "[" "]" "(" ")"
                                      "http://example.com"))
                      (should-not (string-search marker shown)))
                    (dolist (word '("bold" "code" "text" "plainlonger"))
                      (should (string-search word shown)))
                    (should (memq 'markdown-bold-face
                                  (parley-transcript-test--face-at form "bold")))
                    (should (memq 'markdown-inline-code-face
                                  (parley-transcript-test--face-at form "code")))
                    (should (memq 'markdown-link-face
                                  (parley-transcript-test--face-at form "text")))
                    (should (parley-transcript-test--all-faced-p
                             form 'markdown-table-face))))))
            (should (equal text (parley-transcript-test--source overlay)))))
      (set-frame-width (selected-frame) columns))))

(ert-deftest parley-transcript-test-paints-a-cell-from-its-own-place-in-the-row ()
  "Two cells of one text are each painted from where it stands.

A cell carries what the fontification marked on the line it was
read from at its own place in that line -- and a row holding
`**bold**' in one column and `bold' in the next is the case that
says whose place it is.  Painted from the first place its text
stands on the line, the plain cell would come back bold, with the
hidden markers of the other cell either side of it.

The cells are read back out of the grid by its boundaries, which
is where the writer put them, so a reading that painted the wrong
one has the two to tell apart and not one.  The row they are on
is the fourth line of the grid: the rule over it, the header and
the rule under that come first."
  (let* ((form (parley-transcript-test--unnarrowed
                "| a | b |\n|---|---|\n| **bold** | bold |"))
         (cells (parley-transcript-test--cells
                 (nth 3 (split-string form "\n")))))
    (should (equal '("**bold**" "bold") cells))
    (should (memq 'markdown-bold-face
                  (parley-transcript-test--face-at (nth 0 cells) "bold")))
    (should-not (memq 'markdown-bold-face
                      (parley-transcript-test--face-at (nth 1 cells) "bold")))
    (should-not (text-property-not-all 0 (length (nth 1 cells))
                                       'invisible nil (nth 1 cells)))))

(ert-deftest parley-transcript-test-keeps-a-display-property-out-of-the-grid ()
  "A cell markdown-mode would show through a `display' property is written plain.

A grid is characters standing in columns and a `display' property
is a width no measurement of those characters can take: the `2'
of `x^2^' is one character and the writer's measure counts it as
one column, where the property markdown-mode raises and
shrinks it with puts it on screen as less than one.  So
`parley-transcript--cell-properties' leaves that property behind
and takes what hides the markers around it, which is `invisible'
-- a hidden character is one the measurement and the screen agree
costs nothing.

The markers are asserted hidden in the same breath, so a writer
that took none of markdown-mode's properties at all would fail
here rather than pass by carrying no `display' either."
  (let ((form (parley-transcript-test--unnarrowed
               "| name | power |\n|---|---|\n| a | x^2^ |")))
    (should form)
    (should-not (text-property-not-all 0 (length form) 'display nil form))
    (should (string-search "x^2^" form))
    (should-not (string-search "^" (parley-transcript-test--visible form)))
    (should (= 1 (length (seq-uniq (parley-transcript-test--boundaries form)))))))

(ert-deftest parley-transcript-test-pads-a-cell-as-its-column-is-marked ()
  "A column the delimiter row marks right or centred has its cells padded that way.

The marks are the agent's -- `markdown-table-colfmt' is what
reads them -- and a column he marked is one he meant to be read
that way.  The padding is the whole of what says so in a drawn
grid: the row between the header and the body is drawn and
carries none of his colons.  All three marks are pinned at once,
against the grid the writer puts out: a writer that ignored them
writes the same widths with every cell flush left, so the left
column alone could not tell one from the other.

The marks are read once and every line the writer puts out is
padded by them, which the wrapped row is here for: the lines a
cell was packed over stand in the same column as the line its row
began on."
  (should (equal '("┌────────┬────────┬────────┐"
                   "│ a      │      b │   c    │"
                   "╞════════╪════════╪════════╡"
                   "│ 1      │      2 │   3    │"
                   "│ longer │ longer │ longer │"
                   "└────────┴────────┴────────┘")
                 (split-string (parley-transcript-test--unnarrowed
                                (concat "| a | b | c |\n"
                                        "|:---|---:|:---:|\n"
                                        "| 1 | 2 | 3 |\n"
                                        "| longer | longer | longer |"))
                               "\n")))
  (should (equal '("┌────┬─────────────┐"
                   "│ id │ note        │"
                   "╞════╪═════════════╡"
                   "│  1 │ some words  │"
                   "│    │ here        │"
                   "└────┴─────────────┘")
                 (split-string (parley-transcript--aligned
                                "| id | note |\n|---:|---|\n| 1 | some words here |"
                                20)
                               "\n"))))

(ert-deftest parley-transcript-test-holds-the-grid-around-a-broken-link ()
  "A link the wrap breaks costs the grid nothing, only the link.

A markdown link carries no bar, so a wrap may break one where it
may not break a wiki link: what the operator reads is the link's
text over as many lines as the cell took, and what he loses is
that clicking it would have gone anywhere.

Each piece the break leaves hides a different amount -- the piece
ending the first line hides one bracket, the piece starting the
second hides a bracket, two parentheses and the whole of a URL --
so the pieces are what say every width here is measured on what
is shown.  What the operator reads is pinned line by line: by the
character those pieces are far wider than they show, the packing
fits fewer of them on a line, and the cell comes out over four
lines with one word on each of the last three.

The lines are equal in columns and unequal in characters, which
is the other half of it: the padding is measured on what is shown
too, and by the character the grid would be square in characters
and ragged on screen."
  (let* ((text (concat "| id | note |\n|---|---|\n"
                       "| 1 | see [the long link text]"
                       "(http://example.com/page) now |"))
         (form (parley-transcript--aligned text 24))
         (lines (split-string form "\n")))
    (should form)
    (should (equal '("┌────┬─────────────────┐"
                     "│ id │ note            │"
                     "╞════╪═════════════════╡"
                     "│ 1  │ see the long    │"
                     "│    │ link text now   │"
                     "└────┴─────────────────┘")
                   (split-string (parley-transcript-test--visible form) "\n")))
    (should (= 24 (parley-transcript-test--columns form)))
    (should (= 1 (length (seq-uniq (mapcar #'parley-transcript-test--width
                                           lines)))))
    (should (< 1 (length (seq-uniq (mapcar #'length lines)))))))

(ert-deftest parley-transcript-test-keeps-a-bar-inside-a-cell-out-of-the-grid ()
  "A bar standing inside a cell is the agent's, and the grid is drawn around it.

The bar inside a wiki link is one the cell reader reads over, so
`[[target|link words]]' is one cell and not two -- and it is read
over only while the link is whole.  A wrap that broke the link at
its space would leave `[[target|link' standing on a line of its
own, which is that construct left open and no link to anything
reading the form back.

So the link is one piece of the wrap, and every line of the
wrapped form is read back here by the boundaries the writer drew.
Every line that carries a cell has to hold the two columns the
table has, and the link has to come back whole in one of them;
the three that carry none are the rules over the grid, between
its header and its body, and under its foot.

The bar the link holds is counted in the whole of the grid, and
it is the only one there: the writer draws every boundary in `│',
so a `|' the operator reads in a grid is one an agent typed
inside a cell.

A word stands before the link in that cell, and it is what makes
the packing the thing under test rather than the width: a wrap
which packed words would fit `[[target|link' onto the line that
word begins and break the link there, where one packing the link
whole starts a line for it.  Without that word the link begins
its column's first line either way and no packing can be told
from another.

That the table was wrapped at all is asserted beside it, because
a rendering which stopped wrapping this table would keep its
columns too: the link and the prose after it each stand on a line
of their own, in the column they were written in, under a first
cell left empty.

At 25 the link is a piece nothing can narrow, exactly as a long
word is, and the table settles at 30: 21 columns for the link, 2
for `id', and 7 for the boundaries and the spaces a grid of two
columns spends.  Wider than the window is the honest outcome --
the other way out is a link broken in half.

The floor under that column is what puts it there, and what says
so is the grid asserted at 25 beside the width: narrow the column
past the link and the link stands over the edge of it, so the
line it is on comes out longer than every other line of the table
and the widest line is 30 either way.

Wiki links are markdown-mode's own and off by default, so they
are turned on here: with them off that bar is a boundary, what
stands either side of it is a cell of its own, and there is
nothing here to hold together."
  (let* ((markdown-enable-wiki-links t)
         (link "[[target|link words]]")
         (text (concat "| id | note |\n"
                       "|---|---|\n"
                       "| 1 | first " link " more prose all fit |"))
         (form (parley-transcript--aligned text 34))
         (rows (mapcar #'parley-transcript-test--cells
                       (split-string form "\n"))))
    (should form)
    (should (<= (parley-transcript-test--columns form) 34))
    (should (= 1 (length (seq-uniq (mapcar #'string-width
                                           (split-string form "\n"))))))
    (should (= 3 (seq-count #'null rows)))
    (should (seq-every-p (lambda (row) (= 2 (length row)))
                         (seq-remove #'null rows)))
    (should (member (list "1" "first") rows))
    (should (member (list "" link) rows))
    (should (member (list "" "more prose all fit") rows))
    (should (= 1 (seq-count (lambda (character) (eq character ?|))
                            (string-to-list form))))
    (let* ((tight (parley-transcript--aligned text 25))
           (lines (split-string tight "\n")))
      (should (= 30 (parley-transcript-test--columns tight)))
      (should (= 1 (length (seq-uniq (mapcar #'string-width lines)))))
      (should (member (list "" link)
                      (mapcar #'parley-transcript-test--cells lines))))))

(ert-deftest parley-transcript-test-keeps-an-escaped-bar-inside-its-cell ()
  "A bar escaped with a backslash stands inside its cell, and the grid around it.

`\\|' is how an agent puts a bar into a cell of a table, and it is
no column boundary: `x \\| y' is one cell and not two.  Every line
of the grid is read back by the boundaries the writer drew, so a
reader that split at the escaped bar puts a third cell on the row
it is on, where the header has two.

The escaped bar is counted in the whole of the grid, and it is
the only one there: the writer draws every boundary in `│', so a
`|' in a grid is one an agent typed inside a cell."
  (let* ((form (parley-transcript-test--unnarrowed
                "| name | note |\n|---|---|\n| x \\| y | z |"))
         (rows (seq-remove #'null
                           (mapcar #'parley-transcript-test--cells
                                   (split-string form "\n")))))
    (should (equal '(("name" "note") ("x \\| y" "z")) rows))
    (should (= 1 (seq-count (lambda (character) (eq character ?|))
                            (string-to-list form))))
    (should (= 1 (length (seq-uniq (parley-transcript-test--boundaries form)))))))

(ert-deftest parley-transcript-test-shows-a-table-with-no-data-row-as-written ()
  "A table of nothing but delimiter rows is shown as the agent wrote it.

There is nothing in it to line up: the widths come from the
cells, a delimiter row carries none, and a grid of no columns is
a row of two bars.  Nothing may come back out of here but the
grid or nil, because this is called from an output filter and
from a hook run during redisplay, where a signal is a
conversation that stops rendering and says nothing about why.

A delimiter row is asked with the predicate the cells are sorted
out by: `| --- | --- |' is a delimiter row with a space after the
bar, which reads as a row of data to anything matching on the
character after it.

The table with rows in it is aligned in the same breath, so a
guard tightened until nothing at all is aligned fails here."
  (dolist (text '("| --- | --- |" "|---|---|" "| :-: | --: |\n|---|---|"))
    (should-not (parley-transcript--aligned text 80)))
  (should (parley-transcript--aligned parley-transcript-test--table 80)))

(ert-deftest parley-transcript-test-aligns-a-table-whose-rows-end-without-a-bar ()
  "A table whose rows leave the closing bar off is aligned, and all of it is there.

The outer bar at the end of a row is optional, which is how an
agent writes a table by hand, so a last cell no bar closes is a
cell like any other.  Every cell of the text has to stand in the
grid, because a grid that lost a cell is a cell of the agent's
the operator cannot read at all.

The last of them is a table of one column of one character each,
where a reader that lost the cell no bar closes loses the only
cell there is.

The grid stands two lines taller than the table it was written
from, which are the rule over its head and the rule under its
foot."
  (dolist (case '(("| a | b |\n|---|---|\n| 1 | 2" . ("a" "b" "1" "2"))
                  ("| name | note |\n|---|---|\n| x | a longer cell"
                   . ("name" "note" "x" "a longer cell"))
                  ("| a\n|---\n| 1" . ("a" "1"))))
    (let ((aligned (parley-transcript--aligned (car case) 80)))
      (should aligned)
      (should (= 1 (length (seq-uniq (parley-transcript-test--boundaries aligned)))))
      (should (= (+ 2 (length (split-string (car case) "\n")))
                 (length (split-string aligned "\n"))))
      (dolist (cell (cdr case))
        (should (string-search cell aligned))))))

(ert-deftest parley-transcript-test-leaves-a-table-in-a-fence-as-written ()
  "A table inside a fenced code block is shown as the agent wrote it.

It is not a table, it is text he is showing, and aligning it
would rewrite what he quoted.  The difference is markdown-mode's
syntax over the fence and is known in the buffer the render pass
fontifies in -- the transcript buffer holds no markdown syntax at
all, so a pass over the finished text could not tell the two
apart.

The message holds the same table twice, fenced and not, so a
render pass that found no table anywhere fails the first
assertion rather than passing this test by having done nothing.
The fenced one is the only copy left standing as the agent wrote
it, because the other has been replaced by the form parley rendered
-- so the search that finds it is the search that says so."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--text-turn
             (concat parley-transcript-test--table
                     "\n\nwhich is written:\n\n```\n"
                     parley-transcript-test--table "\n```")))
    (let ((overlays (parley-transcript-test--wait
                     (lambda () (parley-transcript-test--tables buffer)))))
      (should (= 1 (length overlays)))
      (should (equal parley-transcript-test--table
                     (parley-transcript-test--source (car overlays))))
      (with-current-buffer buffer
        (save-excursion
          (goto-char (point-min))
          (should (search-forward parley-transcript-test--table nil t))
          (let ((begin (match-beginning 0))
                (end (match-end 0)))
            (should-not (seq-find (lambda (overlay)
                                    (overlay-get overlay 'parley-table))
                                  (overlays-in begin end)))
            (goto-char end)
            (should-not (search-forward parley-transcript-test--table
                                        nil t))))))))

(ert-deftest parley-transcript-test-leaves-a-truncated-table-as-it-stands ()
  "A table `comint-truncate-buffer' cut the head off is left as it stands.

Truncation is how a comint buffer is kept from growing without
end and it takes the top of the conversation away, which can be
the first lines of a table.  What is left there is not the form
parley wrote, and rendering the table again over it would put back
lines the operator watched go -- so the overlay is dropped and
what is left of the table is never touched again.

That the cut landed inside the table is asserted rather than
assumed: what the overlay covers afterwards has to be the end of
the form and not the whole of it.

The width is changed after the cut, from one the aligned form
fits to one it does not, so a render that went ahead would have
wrapped the table into text nothing here could mistake for what
stands there."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn parley-transcript-test--table))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda ()
                                 (parley-transcript-test--tables buffer))))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (parley-transcript-test--resize buffer 100)
              (let ((form (parley-transcript-test--form overlay))
                    (left nil))
                (with-current-buffer buffer
                  ;; Cut to the lines from the table's second line on,
                  ;; which is the head of the conversation going and
                  ;; the head of the table with it.
                  (let ((comint-buffer-maximum-size
                         (count-lines (save-excursion
                                        (goto-char (overlay-start overlay))
                                        (forward-line 1)
                                        (point))
                                      (point-max))))
                    (comint-truncate-buffer))
                  (setq left (parley-transcript-test--text buffer)))
                (should (string-suffix-p (parley-transcript-test--form overlay)
                                         form))
                (should (< (length (parley-transcript-test--form overlay))
                           (length form)))
                (parley-transcript-test--resize buffer 20)
                (should-not (parley-transcript-test--tables buffer))
                (should (equal left (parley-transcript-test--text buffer)))))))
      (set-frame-width (selected-frame) columns))))

(ert-deftest parley-transcript-test-leaves-a-table-the-operator-edited ()
  "A table the operator has edited is left as he left it.

This is his buffer and he can type in it.  What stands in a
region he has changed is not the form parley wrote there and is
not parley's to write over: the overlay is dropped and the table
is never rendered again, where a render that went ahead would take
his edit back out at the next resize.

The character goes inside the region and not at either end of it,
which is where an overlay takes nothing in: the table is what he
edited, not the text around it."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn parley-transcript-test--table))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda ()
                                 (parley-transcript-test--tables buffer))))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (parley-transcript-test--resize buffer 100)
              (let ((form (parley-transcript-test--form overlay))
                    (left nil))
                (with-current-buffer buffer
                  (let ((inhibit-read-only t))
                    (save-excursion
                      (goto-char (+ 2 (overlay-start overlay)))
                      (insert "!")))
                  (setq left (parley-transcript-test--text buffer)))
                (should-not (equal form (parley-transcript-test--form overlay)))
                (parley-transcript-test--resize buffer 20)
                (should-not (parley-transcript-test--tables buffer))
                (should (equal left (parley-transcript-test--text buffer)))))))
      (set-frame-width (selected-frame) columns))))

(ert-deftest parley-transcript-test-renders-a-table-and-disturbs-nothing ()
  "Rendering a table again leaves his undo, his point and comint its mark.

The replacement is parley's and is none of his: `undo' reaches
past it to his own last change, so the buffer's undo list carries
no entry for it at all.

Point stands where he left it.  comint reads point back off the
buffer once its output filters have run -- it is the operator's,
and a render that moved it would have moved his -- so it is
pinned on the text it was on and not on a number.

Point inside the table is pinned too, and separately: the
deletion takes the text it stands in, so a marker is not what
keeps it and `save-excursion' alone brings it to the head of the
grid.  It stands the same distance into the form, which the
table's own start is measured from because that start does not
move.  And from a distance the next form is too short for --
point at the end of the wrapped form, widened to the aligned one
eighteen characters shorter, 209 against 191 -- it stands at the
end of the table and not in the sentence after it.

The process mark is where comint left it, which is where the
next output the session writes goes in.

The width is changed from one the aligned form fits to one it
does not, and the buffer really does change length across it: a
render that did nothing at all would pass every other assertion
here."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn
                   (concat parley-transcript-test--table "\n\nand that is all")))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda ()
                                 (parley-transcript-test--tables buffer))))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (parley-transcript-test--resize buffer 100)
              (with-current-buffer buffer
                (let ((mark (process-mark (get-buffer-process (current-buffer))))
                      (size (buffer-size)))
                  (should (= (marker-position mark) (point-max)))
                  (buffer-enable-undo)
                  (setq buffer-undo-list nil)
                  (goto-char (point-min))
                  (should (search-forward "and that is all" nil t))
                  (goto-char (match-beginning 0))
                  (parley-transcript-test--resize buffer 20)
                  (should (/= size (buffer-size)))
                  (should (null buffer-undo-list))
                  (should (looking-at-p "and that is all"))
                  (should (= (marker-position mark) (point-max)))
                  (goto-char (overlay-end overlay))
                  (parley-transcript-test--resize buffer 100)
                  (should (= (point) (overlay-end overlay)))
                  (goto-char (+ 5 (overlay-start overlay)))
                  (parley-transcript-test--resize buffer 20)
                  (should (= (point) (+ 5 (overlay-start overlay))))
                  (should (null buffer-undo-list)))))))
      (set-frame-width (selected-frame) columns))))


;;; The conversation is read-only

(defun parley-transcript-test--type (buffer text)
  "Type TEXT at BUFFER's process mark, one `self-insert-command' a character.
That command inserts inheriting the sticky properties around it,
which is how the operator's typing meets the text before the mark
and what a bare `insert' would not test."
  (with-current-buffer buffer
    (goto-char (process-mark (get-buffer-process buffer)))
    (dolist (character (string-to-list text))
      (let ((last-command-event character))
        (self-insert-command 1)))))

(defun parley-transcript-test--refuses-deleting-back (buffer)
  "Assert DEL at BUFFER's process mark is refused and changes nothing."
  (with-current-buffer buffer
    (let ((before (buffer-string)))
      (goto-char (process-mark (get-buffer-process buffer)))
      (should (> (point) (point-min)))
      (should-error (delete-backward-char 1) :type 'text-read-only)
      (should (equal-including-properties before (buffer-string))))))

(defun parley-transcript-test--takes-typing (buffer)
  "Assert text typed at BUFFER's process mark goes in, neither read-only nor faced.
The newline before the mark ends a block and carries that block's
face, and typing inherits whatever the character before it does
not mark rear-nonsticky."
  (let ((mark (with-current-buffer buffer
                (marker-position (process-mark (get-buffer-process buffer))))))
    (parley-transcript-test--type buffer "typed")
    (should (equal "typed" (parley-transcript-test--zone buffer)))
    (with-current-buffer buffer
      (should-not (text-property-not-all mark (point-max) 'read-only nil))
      (should-not (text-property-not-all mark (point-max)
                                         'font-lock-face nil)))))

(ert-deftest parley-transcript-test-refuses-deleting-the-conversation ()
  "DEL at the prompt is refused, and the conversation above it stands.
Before a turn has been sent from here, when what precedes the
mark is the output comint inserted, and after one, when it is the
block that turn was rewritten as."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--refuses-deleting-back buffer)
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "hello there"))
    (should (string-suffix-p
             (concat parley-transcript--quote-marker "hello there\n")
             (with-current-buffer buffer
               (buffer-substring-no-properties
                (point-min) (process-mark (get-buffer-process buffer))))))
    (parley-transcript-test--refuses-deleting-back buffer)))

(ert-deftest parley-transcript-test-refuses-typing-into-the-conversation ()
  "Text typed inside the conversation, and not at the prompt, is refused.
Comint makes `read-only' rear-nonsticky on its output, which lets
an insertion between two of its characters through unless the
property is front-sticky as well."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (with-current-buffer buffer
      (let ((before (buffer-string)))
        (goto-char (point-min))
        (should (search-forward "second" nil t))
        (should-error (let ((last-command-event ?x)) (self-insert-command 1))
                      :type 'text-read-only)
        (should (equal-including-properties before (buffer-string)))))))

(ert-deftest parley-transcript-test-takes-typing-at-the-prompt ()
  "Text typed at the prompt goes in, and is not read-only itself.
Before a turn has been sent from here and after one, since the
text before the mark is comint's output in the one case and the
block the sent turn was rewritten as in the other."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--takes-typing buffer)
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (with-current-buffer buffer (comint-send-input)))
    (parley-transcript-test--takes-typing buffer)))

(ert-deftest parley-transcript-test-takes-typing-at-a-prompt-found-by-regexp ()
  "Text typed at the prompt goes in under `comint-use-prompt-regexp' too.
Comint makes its output rear-nonsticky only while it finds prompts
by their fields, so under the regexp nothing but the sealing does."
  (skip-unless (executable-find "jq"))
  (let ((comint-use-prompt-regexp t))
    (parley-transcript-test--with-session parley-transcript-test--lines
      (should (parley-transcript-test--settled buffer))
      (parley-transcript-test--takes-typing buffer))))


(ert-deftest parley-transcript-test-takes-typing-under-a-renderer-line ()
  "Text typed under a renderer line takes none of that line's face.
The newline ending the line carries `parley-tool-run', and comint
makes `font-lock-face' rear-nonsticky only while it finds prompts
by their fields, so under `comint-use-prompt-regexp' nothing but
the sealing keeps what the operator types out of it."
  (skip-unless (executable-find "jq"))
  (dolist (comint-use-prompt-regexp '(nil t))
    (parley-transcript-test--with-session
        (list (parley-transcript-test--tool-turn 2))
      (should (parley-transcript-test--wait
               (lambda () (member "● 2 tool calls"
                                  (parley-transcript-test--shown buffer)))))
      (parley-transcript-test--takes-typing buffer))))

(ert-deftest parley-transcript-test-keeps-a-table-rendered-again-read-only ()
  "A table written again for a new width is as read-only as it was.
A resize writes the grid outside comint's insertion, so nothing
but the write itself can seal what it put there."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--text-turn parley-transcript-test--table))
          (let ((overlay (car (parley-transcript-test--wait
                               (lambda () (parley-transcript-test--tables buffer))))))
            (save-window-excursion
              (set-window-buffer (selected-window) buffer)
              (dolist (width '(100 20))
                (parley-transcript-test--resize buffer width)
                (with-current-buffer buffer
                  (should-not (text-property-any (overlay-start overlay)
                                                 (overlay-end overlay)
                                                 'read-only nil))
                  (goto-char (overlay-end overlay))
                  (should-error (delete-backward-char 1)
                                :type 'text-read-only))))))
      (set-frame-width (selected-frame) columns))))

(defconst parley-transcript-test--spans
  '("`word`" "**word**" "*word*" "**`word`**" "`word`**b**"
    "*word***b**" "**word****b**")
  "Spans an agent writes around the one word `word'.
Inline code, bold and italic; inline code inside bold, which
opens two spans in one hidden run; and spans that bold follows
with no space, whose closing delimiter and the bold's opening
asterisks are one hidden run too.  After italic, markdown-mode
hides the asterisk closing the italic as the first of the bold's
opening two.  The last is bold after bold, which markdown-mode
may render as one span followed by literal asterisks, and either
way the word is all a mark from it takes.")

(defmacro parley-transcript-test--with-span (span &rest body)
  "Run BODY over the transcript of an agent's turn saying `a SPAN b'.
SPAN is markup around the one word `word', such as one of
`parley-transcript-test--spans'.  The buffer is current and in
the selected window, because the command loop moves point out of
hidden text only in the selected window's buffer, and BODY sees
`opening', where SPAN starts, and `word', where the word inside
it does.  The markup in front of the word is asserted hidden
first: were it shown, \\[forward-char] from in front of a
one-character delimiter would reach the word anyway."
  (declare (indent 1) (debug (form body)))
  `(parley-transcript-test--with-session
       (list (parley-transcript-test--text-turn (concat "a " ,span " b")))
     (with-current-buffer buffer
       (should (parley-transcript-test--wait
                (lambda () (save-excursion
                             (goto-char (point-min))
                             (search-forward ,span nil t)))))
       (goto-char (point-min))
       (search-forward ,span)
       (let* ((opening (match-beginning 0))
              (word (+ opening (string-search "word" ,span))))
         (should (invisible-p opening))
         (should (invisible-p (1- word)))
         (should-not (invisible-p word))
         (save-window-excursion
           (set-window-buffer (selected-window) buffer)
           ,@body)))))

(ert-deftest parley-transcript-test-moves-point-past-an-opening-delimiter ()
  "C-f onto a hidden opening delimiter leaves point on the word after it.
The cursor is drawn on the first character shown, so point left
in front of the delimiter is on markup the operator cannot see,
and a mark set there takes the markup in.  Through the command
loop, which is what moves point out of hidden text, and after a
command only."
  (skip-unless (executable-find "jq"))
  (dolist (span parley-transcript-test--spans)
    (parley-transcript-test--with-span span
      (goto-char (1- opening))
      (execute-kbd-macro (kbd "C-f"))
      (should (equal (list span word) (list span (point)))))))

(ert-deftest parley-transcript-test-marks-the-word-in-a-span-and-no-markup ()
  "C-SPC M-f from the first character of a span's word marks that word alone.
M-f stops in front of the closing delimiter, and point stays
there only because the delimiter that moves point past it is the
opening one and no other."
  (skip-unless (executable-find "jq"))
  (dolist (span parley-transcript-test--spans)
    (parley-transcript-test--with-span span
      (goto-char word)
      (execute-kbd-macro (kbd "C-SPC M-f"))
      (should (equal (list span "word")
                     (list span (buffer-substring-no-properties
                                 (region-beginning) (region-end))))))))

(ert-deftest parley-transcript-test-marks-the-word-of-a-link-and-no-markup ()
  "C-SPC M-f from the first character of a link's word marks that word alone.
markdown-mode hides the markup after a link's text, the URL with
it, as it hides a closing delimiter, and the face of a link's
text is none a span is found by.  So the point the command loop
leaves in front of that markup stays there, and the region is
not carried past the URL."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-span "[word](https://example.com)"
    (goto-char word)
    (execute-kbd-macro (kbd "C-SPC M-f"))
    (should (equal "word" (buffer-substring-no-properties
                           (region-beginning) (region-end))))))


;;; The imenu index

(defun parley-transcript-test--index (buffer)
  "Return BUFFER's imenu index, as whatever imenu would ask it for."
  (with-current-buffer buffer (funcall imenu-create-index-function)))

(defun parley-transcript-test--index-prompts (text n)
  "Record N prompts of TEXT in the current buffer's index, one line each.
The way the render pass records them, which is all the index
needs and is what lets a test of the index start no pipeline."
  (dotimes (_ n)
    (let ((start (point)))
      (insert text "\n")
      (parley-transcript--index-prompt text start))))

(defun parley-transcript-test--at (buffer entry)
  "Return the line of BUFFER that imenu ENTRY points at."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (cdr entry))
      (buffer-substring-no-properties (point) (line-end-position)))))

(ert-deftest parley-transcript-test-indexes-the-prompts ()
  "The imenu index of the buffer is its prompts and nothing else.

The nine fixture lines hold one prompt that renders, so the index
has one entry: what the agent said, the line its two tool calls
collapsed to and the turns that rendered to nothing are all
absent, and an operator jumping through the index lands only on
his own turns.

The entry points at the prompt itself and not at the blank line
the block it stands in opens with."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (with-current-buffer buffer
      (should (eq imenu-create-index-function
                  #'parley-transcript--imenu-index)))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index) '("what is here")))
      (should (equal (parley-transcript-test--at buffer (car index))
                     "❯ what is here")))
    ;; And an entry is something imenu can act on, not merely something
    ;; shaped like one: the command itself is what has to land on the
    ;; prompt.
    (with-current-buffer buffer
      (goto-char (point-min))
      (imenu "what is here")
      (should (looking-at-p "❯ what is here")))))

(ert-deftest parley-transcript-test-indexes-the-prompts-across-a-mode-reentry ()
  "A prompt rendered before a major mode reentered over the buffer stays indexed.
A prompt is indexed as it renders, and the pipe does not render it
again, so an index forgotten would list only what came after the
reentry -- the prompt that does here, under the one that did not."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (with-current-buffer buffer (parley-transcript-mode))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "and one more")))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ and one more"
                                (parley-transcript-test--shown buffer)))))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index) '("what is here" "and one more")))
      (should (equal (parley-transcript-test--at buffer (car index))
                     "❯ what is here")))))

(ert-deftest parley-transcript-test-indexes-no-injected-turn ()
  "A turn the transcript marked as injected takes no imenu entry.

The site that records an entry is reached only for a record the
transcript did not mark, so nothing indexes an injection whether
or not it reaches the buffer -- the skill load here does reach
it, as the line naming the skill, and the index still holds only
the prompt under it.  An injection is not a prompt, and the
operator jumping through the index is looking for what he
typed."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--meta-turn
             (parley-transcript-test--skill-load
              "/home/x/.claude/skills/commit-messages"
              "A commit message is one line"))
            (parley-transcript-test--user-turn "and now commit it"))
    (should (parley-transcript-test--wait
             (lambda ()
               (equal (parley-transcript-test--shown buffer)
                      (list "● Loaded skill \"A commit message is one line\""
                            "❯ and now commit it")))))
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "and now commit it")))))

(ert-deftest parley-transcript-test-indexes-no-compaction ()
  "A compaction summary is not a prompt, so it takes no imenu entry.
It reaches the buffer as the line saying the conversation was
compacted, and the index holds only the two prompts around it:
the operator jumping through that index is looking for what he
typed, and the summary is the harness's."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--user-turn "line the tables up")
            (parley-transcript-test--compaction)
            (parley-transcript-test--user-turn "go on"))
    (should (parley-transcript-test--wait
             (lambda ()
               (equal (parley-transcript-test--shown buffer)
                      (list "❯ line the tables up"
                            "● Conversation compacted"
                            "❯ go on")))))
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "line the tables up" "go on")))))

(ert-deftest parley-transcript-test-indexes-no-message-between-sessions ()
  "A message between two sessions takes no imenu entry, at either end.
Neither is a prompt the operator typed: one is another session's
words and the other this session's agent's.  One received while
idle, one absorbed mid-turn and one sent all reach the buffer
under their line, and the index holds only the two prompts around
them, the entry for the one under them pointing at it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--user-turn "ask the foreman")
            (parley-transcript-test--received "idle")
            (parley-transcript-test--received-mid-turn "working")
            (parley-transcript-test--send "name" "extended orc watch" "sent")
            (parley-transcript-test--user-turn "and now"))
    (should (equal (parley-transcript-test--wait
                    (lambda ()
                      (let ((shown (parley-transcript-test--shown buffer)))
                        (and (= 8 (length shown)) shown))))
                   (list "❯ ask the foreman"
                         (concat "● Message from " parley-transcript-test--sender)
                         "idle"
                         (concat "● Message from " parley-transcript-test--sender)
                         "working"
                         "● Message to extended orc watch"
                         "sent"
                         "❯ and now")))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index) (list "ask the foreman" "and now")))
      (should (equal (parley-transcript-test--at buffer (cadr index))
                     "❯ and now")))))

(ert-deftest parley-transcript-test-labels-an-entry-with-the-first-line ()
  "An entry is labelled with the first line of its prompt, truncated.

The first line, because that is what the operator will search the
index for; the rest of the message is not in the label and a
count of messages would tell him nothing.

Truncated to `imenu-max-item-length' -- bound low here, to a
length no default could be mistaken for -- which is imenu's own
variable for this and the reason parley does not have one of its
own.

The entries come back in the order the prompts were inserted,
which is the order they stand in the buffer, and the prompt that
was there before these two arrived still points at itself."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (let ((imenu-max-item-length 20))
      (parley-transcript-test--write
       file (list (parley-transcript-test--user-turn
                   "first line of it\\nsecond line")
                  (parley-transcript-test--user-turn (make-string 100 ?x))
                  (parley-transcript-test--text-turn "seen")))
      (should (parley-transcript-test--wait
               (lambda () (member "seen"
                                  (parley-transcript-test--shown buffer))))))
    (let* ((index (parley-transcript-test--index buffer))
           (labels (mapcar #'car index)))
      (should (equal (butlast labels) '("what is here" "first line of it")))
      (should (= 20 (length (car (last labels)))))
      (should (string-prefix-p (make-string 15 ?x) (car (last labels))))
      (should (equal (mapcar (lambda (entry)
                               (parley-transcript-test--at buffer entry))
                             index)
                     (list "❯ what is here"
                           "❯ first line of it"
                           (concat "❯ " (make-string 100 ?x))))))))

(ert-deftest parley-transcript-test-labels-a-command-turn-by-what-is-shown ()
  "A command turn is indexed under the line the buffer shows, not the wrapper.

The index is recorded from the record's text in the render pass,
so a turn indexed before it was unwrapped would be labelled
`<command-message>one</command-message>' -- one label for every
slash command of that name, and two of them told apart by a
number rather than by what he asked."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--command-turn "/one" "what is here")
            (parley-transcript-test--command-turn "/one" "and what is there")
            (parley-transcript-test--command-turn "/plugin" ""))
    (should (parley-transcript-test--wait
             (lambda () (= 3 (length (parley-transcript-test--shown buffer))))))
    (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                   (list "/one what is here" "/one and what is there"
                         "/plugin")))))

(ert-deftest parley-transcript-test-indexes-a-bash-input-and-not-its-output ()
  "A `!' command's input is a prompt, and the output it printed is not.

The input is indexed under the `!' line the buffer shows and points
at it.  The output is the shell answering, which is not what the
operator jumps through the index looking for, so the prompt typed
under it is the only other entry."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--bash-input " git log --oneline -1")
            (parley-transcript-test--bash-output "ce7675e feat: render it" "")
            (parley-transcript-test--user-turn "and what did that do"))
    (should (parley-transcript-test--wait
             (lambda () (= 3 (length (parley-transcript-test--shown buffer))))))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index)
                     (list "! git log --oneline -1" "and what did that do")))
      (should (equal (parley-transcript-test--at buffer (car index))
                     "❯ ! git log --oneline -1")))))

(ert-deftest parley-transcript-test-labels-a-pasted-prompt-by-the-paste ()
  "A prompt that is one pasted block is indexed under the paste's first line.

The index is recorded from the record's text, so a block indexed
before its tags came off would be labelled with the opening tag
-- one label for every paste of that id, and nothing he pasted in
it.  The entry points at the line it names."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--prompt
             (parley-transcript-test--paste "first line of it\nsecond line"))
            (parley-transcript-test--prompt
             (parley-transcript-test--paste "and another" "d228")))
    (should (parley-transcript-test--wait
             (lambda () (= 3 (length (parley-transcript-test--shown buffer))))))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index)
                     (list "first line of it" "and another")))
      (should (equal (mapcar (lambda (entry)
                               (parley-transcript-test--at buffer entry))
                             index)
                     (list "❯ first line of it" "❯ and another"))))))

(ert-deftest parley-transcript-test-tells-two-prompts-of-one-line-apart ()
  "Two prompts with one first line get a name each, and both can be reached.

`imenu' carries what the operator picked back to an entry with
`assoc' on its name, so two entries under one name are one entry
he can act on: the second is in the index, is offered once, and
answers with the first.  The later of the two is numbered `<2>'
instead, the way Emacs tells two buffers of one name apart, and
the first keeps the name he was going to search for.

`continue' is not a contrived prompt.  A long conversation is
full of it, of `yes', and of the same question asked twice, which
are exactly the short prompts an index is navigated by.

The command itself is what has to land on each of the three,
because `assoc' is the whole of the resolution and an index that
merely looks right says nothing about it.  The prompts differ on
their second line, which is how this can tell which of them it
arrived at.

The numbering counts the entries that share the label and not the
messages before the prompt: nine lines of fixture and a prompt of
their own stand in front of the first `continue', and it is still
`continue'.

No length limit is in force over the labels, which is what lets
them be read whole here.  What a limit does to the number is the
next two tests."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "continue\\nwith the first")
                (parley-transcript-test--user-turn "continue\\nwith the second")
                (parley-transcript-test--user-turn "continue\\nwith the third")))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ with the third"
                                (parley-transcript-test--shown buffer)))))
    (let ((imenu-max-item-length nil))
      (should (equal (mapcar #'car (parley-transcript-test--index buffer))
                     '("what is here" "continue" "continue<2>" "continue<3>"))))
    (with-current-buffer buffer
      (dolist (entry '(("continue" . "❯ with the first")
                       ("continue<2>" . "❯ with the second")
                       ("continue<3>" . "❯ with the third")))
        (goto-char (point-min))
        (imenu (car entry))
        (should (looking-at-p "❯ continue"))
        (forward-line 1)
        (should (looking-at-p (regexp-quote (cdr entry))))))))

(ert-deftest parley-transcript-test-renames-a-first-line-shaped-like-a-number ()
  "A first line that is itself a suffix is renamed like any other duplicate.

The index is built in one pass over the prompts in buffer order
and the number is read off the entries already in it, so a prompt
whose first line is `foo<2>' collides with the `foo<2>' an
earlier duplicate of `foo' was handed and is renamed
`foo<2><2>'.  The distinct first lines are not reserved in a pass
of their own, which would leave that one bare.

`generate-new-buffer-name' is what that is the transcript's copy
of, and it is asked here rather than quoted: four buffers made in
the same order under the same four names take the same four
names, so the two rules are one rule and not two that happen to
agree on the fixtures above.

No length limit is in force, because what the limit does to a
number is the next two tests and it would cut these names short
of the point."
  (let ((names '("foo" "foo" "foo<2>" "foo"))
        (buffers nil)
        (emacs nil)
        (parley nil))
    (unwind-protect
        (setq emacs (mapcar (lambda (name)
                              (let ((buffer (generate-new-buffer name)))
                                (push buffer buffers)
                                (buffer-name buffer)))
                            names))
      (mapc #'kill-buffer buffers))
    (with-temp-buffer
      (parley-transcript-mode)
      (let ((imenu-max-item-length nil))
        (dolist (name names)
          (parley-transcript-test--index-prompts name 1))
        (setq parley (mapcar #'car (parley-transcript--imenu-index)))))
    (should (equal parley '("foo" "foo<2>" "foo<2><2>" "foo<3>")))
    (should (equal parley emacs))))

(ert-deftest parley-transcript-test-numbers-a-label-inside-the-length-limit ()
  "The number on a label at the limit does not push itself off the end.

`imenu--truncate-items' cuts every label to
`imenu-max-item-length' with `substring', and it does so after
`imenu-create-index-function' has returned -- so a `<2>' hung off
a label already that long is cut straight back off, leaving two
entries under one name again and the second of them out of reach.
The label gives up the characters the number needs instead.

Two prompts whose first line is longer than the limit are what
shows it, and `imenu--make-index-alist' is what is asked, because
imenu's own truncation is the thing under test and the index
function returns before it runs.

The limit is bound low here, to a length no default could be
mistaken for.  It has to stay bound for the jump as well: the
labels were truncated to it when the prompts arrived, and imenu
rebuilds the index on every look."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (let ((imenu-max-item-length 20))
      (parley-transcript-test--write
       file (list (parley-transcript-test--user-turn
                   (concat (make-string 30 ?x) "\\nthe first of them"))
                  (parley-transcript-test--user-turn
                   (concat (make-string 30 ?x) "\\nthe second of them"))))
      (should (parley-transcript-test--wait
               (lambda () (member "❯ the second of them"
                                  (parley-transcript-test--shown buffer)))))
      (with-current-buffer buffer
        (let ((labels (mapcar #'car (imenu--make-index-alist))))
          (should (= 3 (length labels)))
          (should (= 3 (length (delete-dups (copy-sequence labels)))))
          (should (seq-every-p (lambda (label) (<= (length label) 20)) labels))
          (should (string-suffix-p "<2>" (car (last labels))))
          (goto-char (point-min))
          (imenu (car (last labels)))
          (forward-line 1)
          (should (looking-at-p "❯ the second of them")))))))

(ert-deftest parley-transcript-test-numbers-a-label-a-short-limit-crowds-out ()
  "A number that fills the limit takes the label's place rather than its own.

`imenu-max-item-length' can be shorter than the number needs the
label to give up.  A label that kept so much as its first
character there would be cut back to exactly that by
`imenu--truncate-items', losing the number -- which is the one
part of the name telling it from the entry above it.

A limit of 4 is the whole of the room `<10>' needs, and eleven
prompts under one label reach it: the label is down to its
ellipsis while the number is one digit and gone once it is two.
Eleven, because the tenth is the first with nowhere to put a
second digit.

What is asserted is the resolution and not the strings: every
label is looked up the way `imenu' looks one up, and the eleven
have to come back pointing at eleven different places.  Two
entries under one name resolve to one of them.

The last two names are read as well, because a number imenu cut
the end off is still a name of its own and the resolution alone
would not notice: the tenth and eleventh are the number and
nothing else, and the closing bracket is still on it.

A limit narrower than the number is past what the numbering can
hold -- imenu cuts the number itself there, which
`parley-transcript--index-shortened' says -- and what is left to
ask of it is that it come back: the eleven are all entries, and
the search for a free number ends rather than going round after
one it can never take.

This starts no pipeline.  The prompts go into the index through
the function the render pass puts them there with, which is all
the index needs, and `imenu--make-index-alist' is what is asked
for them because imenu's own truncation is the thing under test."
  (with-temp-buffer
    (parley-transcript-mode)
    (let ((imenu-max-item-length 4))
      (parley-transcript-test--index-prompts "continue with it" 11)
      (let* ((index (imenu--make-index-alist))
             (found (mapcar (lambda (entry) (cdr (assoc (car entry) index)))
                            index)))
        (should (= 11 (length index)))
        (should (= 11 (length (delete-dups found))))
        (should (equal (last (mapcar #'car index) 2) '("<10>" "<11>")))
        (should (seq-every-p (lambda (entry) (<= (length (car entry)) 4))
                             index)))))
  (with-temp-buffer
    (parley-transcript-mode)
    (let ((imenu-max-item-length 2))
      (parley-transcript-test--index-prompts "continue with it" 11)
      (should (= 11 (length (imenu--make-index-alist)))))))

(ert-deftest parley-transcript-test-numbers-a-label-imenu-counts-longer ()
  "The number survives on a label whose characters outrun its columns.

The two lengths are not the same length.  `imenu--truncate-items'
cuts with `substring', which counts characters, and a label is
made to fit with `truncate-string-to-width', which counts the
columns it displays in -- so a label of five characters in two
columns is inside a limit of five by one count and not by the
other, and the `<2>' hung off it is what imenu takes back.

The prompt here is `a' wearing three combining acute accents and
then `b': five characters and two columns, which no room
reserved in columns alone can keep the number on.  Both prompts
are the same prompt, so the second is the one that has to be
numbered, and it is the one the collision would swallow."
  (with-temp-buffer
    (parley-transcript-mode)
    (let ((imenu-max-item-length 5)
          (text (concat "a" (make-string 3 ?́) "b")))
      (parley-transcript-test--index-prompts text 2)
      (let* ((index (imenu--make-index-alist))
             (found (mapcar (lambda (entry) (cdr (assoc (car entry) index)))
                            index)))
        (should (= 2 (length index)))
        (should (= 2 (length (delete-dups found))))
        (should (string-suffix-p "<2>" (car (nth 1 index))))
        (should (seq-every-p (lambda (entry) (<= (length (car entry)) 5))
                             index))))))

(ert-deftest parley-transcript-test-labels-a-prompt-that-opens-blank ()
  "A prompt that opens with a blank line is named and pointed at its first line.

The label and the position have to be the same line.  So the
prompt is trimmed before it is quoted: the block opens with the
first thing the prompt says, the label is that line, and the
entry points at it.

The alternative was to take the prompt's literal first line --
which for this prompt is the empty string, so the entry would be
labelled with nothing and the operator could not search for it at
all."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn
                 "\\n  \\nfind the bug\\nand fix it")))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ and fix it"
                                (parley-transcript-test--shown buffer)))))
    ;; The blank lines the prompt opened with are not quoted into the
    ;; buffer, which is what leaves the label and the entry on one line.
    (should-not (member "❯ " (parley-transcript-test--shown buffer)))
    (let ((entry (assoc "find the bug"
                        (parley-transcript-test--index buffer))))
      (should entry)
      (should (equal (parley-transcript-test--at buffer entry)
                     "❯ find the bug")))))

(ert-deftest parley-transcript-test-indexes-a-prompt-sent-from-the-prompt ()
  "A message submitted at the prompt is one entry, pointing at it.

The guard on the echo drops the transcript's copy of it when it
comes back, so the render pass never sees the prompts the
operator sent from here.  They are also the prompts he is most
likely to go looking for, so the sender records them as it
rewrites them into the buffer.

One entry and not two, which is what makes this the echo and not
a second message."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "ask it something"))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "ask it something")
                (parley-transcript-test--text-turn "of course")))
    (should (parley-transcript-test--wait
             (lambda () (member "of course"
                                (parley-transcript-test--shown buffer)))))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index)
                     '("what is here" "ask it something")))
      (should (equal (parley-transcript-test--at buffer (cadr index))
                     "❯ ask it something")))))

(ert-deftest parley-transcript-test-indexes-a-prompt-typed-below-a-blank-line ()
  "A message submitted at the prompt is entered at the first thing it says.

The entry is labelled with the first line the prompt says
something on, so that is the line it has to point at -- an entry
on the blank line above would be pointing at a line the operator
cannot see and which nothing in the buffer holds in place.  The
sender trims the prompt before it quotes it, which is what leaves
those the same line here as for a prompt the transcript
delivered."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "\n  \nask it something"))
    (should-not (member "❯ " (parley-transcript-test--shown buffer)))
    (let ((entry (assoc "ask it something"
                        (parley-transcript-test--index buffer))))
      (should entry)
      (should (equal (parley-transcript-test--at buffer entry)
                     "❯ ask it something")))))

(ert-deftest parley-transcript-test-index-survives-a-truncated-buffer ()
  "The top of the buffer going takes its entries and moves the rest.

`comint-truncate-buffer' is how a comint buffer is kept from
growing without end, and it deletes from the top -- as does an
operator killing a stretch of conversation he is done with.

Either moves every prompt below it, which is why an entry holds a
marker rather than the number that marker had when the prompt
arrived; and either deletes the prompts above it, which a marker
does not notice.  A marker in deleted text survives at the
boundary of the deletion, so the entry for a prompt that is no
longer in the buffer would keep its label and point at whatever
text is at that boundary now -- here, at the message after the
one it names.  It has to go instead."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "the last word")))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ the last word"
                                (parley-transcript-test--shown buffer)))))
    (with-current-buffer buffer
      (let ((comint-buffer-maximum-size 4))
        (comint-truncate-buffer))
      (should-not (member "❯ what is here" (parley-transcript-test--shown buffer))))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index) '("the last word")))
      (should (equal (parley-transcript-test--at buffer (car index))
                     "❯ the last word")))))

(ert-deftest parley-transcript-test-index-does-not-go-stale ()
  "imenu finds a prompt that arrived after it last looked.

`imenu--make-index-alist' remembers the index it built for a
buffer and, left at its default, never builds it again.  A
transcript grows for as long as
its session runs, so the remembered index is the conversation as
it stood when the operator first opened the index -- and this one
costs a `reverse' to rebuild, since it was never parsed out of the
buffer in the first place.

The size at which imenu gives up rebuilding anyway is lifted in
the mode as well, which this cannot show: no fixture here renders
the 600 KB that guard turns on."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (with-current-buffer buffer
      (should (equal (mapcar #'car (imenu--make-index-alist))
                     '("what is here"))))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "and one more thing")))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ and one more thing"
                                (parley-transcript-test--shown buffer)))))
    (with-current-buffer buffer
      (should (equal (mapcar #'car (imenu--make-index-alist))
                     '("what is here" "and one more thing"))))))

(ert-deftest parley-transcript-test-indexes-a-prompt-after-a-run ()
  "A prompt that arrives with a rewritten tool run line still points at itself.

The prompt ends the run of two, so the chunk that carries it
takes the line that run collapsed to back out of the buffer and
writes it again above the prompt.  The prompt therefore does not
land at the start of what that chunk rendered, and neither the
take-back nor the line put back in front of it may move the entry
off it."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--write
     file (list (parley-transcript-test--tool-turn 2)))
    (should (parley-transcript-test--wait
             (lambda () (member "● 2 tool calls"
                                (parley-transcript-test--shown buffer)))))
    (parley-transcript-test--write
     file (list (parley-transcript-test--user-turn "after the run")
                (parley-transcript-test--tool-turn 3)))
    (should (parley-transcript-test--wait
             (lambda () (member "● 3 tool calls"
                                (parley-transcript-test--shown buffer)))))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index)
                     '("what is here" "after the run")))
      (should (equal (parley-transcript-test--at buffer (cadr index))
                     "❯ after the run")))))

(ert-deftest parley-transcript-test-indexes-a-prompt-after-a-table ()
  "A prompt that arrives with a table before it points at itself.

The render pass says how far into what it rendered each prompt
and each table is, and the table is then written aligned, which
moves every prompt after it in the same chunk.  An entry placed
by its offset after that would point into the table instead, and
the table written again at a new width would delete what it
points at and the entry with it.  Both lines are written at once,
so they arrive in one chunk."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session
      (list (parley-transcript-test--text-turn parley-transcript-test--table)
            (parley-transcript-test--user-turn "after the table"))
    (should (parley-transcript-test--wait
             (lambda () (member "❯ after the table"
                                (parley-transcript-test--shown buffer)))))
    (should (parley-transcript-test--tables buffer))
    (let ((index (parley-transcript-test--index buffer)))
      (should (equal (mapcar #'car index) '("after the table")))
      (should (equal (parley-transcript-test--at buffer (car index))
                     "❯ after the table")))))

(defun parley-transcript-test--press (key &optional n)
  "Run what KEY is bound to here, N its prefix argument, and return where it went.
The binding is looked up rather than the command called, because
the key is how the operator reaches it.  What comes back is the
line from point to its end, which is the prompt's own line when
point is at the start of one and the empty input zone when point
is at the end of the buffer."
  (let ((current-prefix-arg n))
    (call-interactively (key-binding (kbd key))))
  (buffer-substring-no-properties (point) (line-end-position)))

(defconst parley-transcript-test--three-prompts
  (list (parley-transcript-test--user-turn "the first prompt")
        (parley-transcript-test--text-turn "an answer")
        (parley-transcript-test--user-turn "the second prompt")
        (parley-transcript-test--text-turn "another answer")
        (parley-transcript-test--user-turn "the third prompt"))
  "A transcript of three prompts, with an answer between each two.")

(ert-deftest parley-transcript-test-steps-through-the-prompts-it-read ()
  "\\`C-c C-p' and \\`C-c C-n' stop at each prompt the transcript delivered.

`comint-previous-prompt' stops where the `field' property turns
nil, and `comint-output-filter' marks a prompt the transcript
delivered `field output' like the rest of the output, so from the
end of this buffer it does not move at all.  The keys run
parley's commands instead, reached by remapping comint's, so the
In/Out menu reaches them as well.

Back from the end one prompt at a time and no further than the
first, from where there is no prompt before point to go to;
forward again one at a time and on to the end of the buffer,
where the next prompt will be typed.  A numeric argument moves
that many prompts, the other way when it is negative, and as far
as there are prompts when it asks for more: back to the first,
forward to the end -- as comint's own commands do."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--three-prompts
    (should (parley-transcript-test--wait
             (lambda () (member "❯ the third prompt"
                                (parley-transcript-test--shown buffer)))))
    (with-current-buffer buffer
      (should (eq (key-binding (kbd "C-c C-p") t t) #'comint-previous-prompt))
      (should (eq (key-binding (kbd "C-c C-n") t t) #'comint-next-prompt))
      (should (eq (key-binding (kbd "C-c C-p"))
                  #'parley-transcript-previous-prompt))
      (should (eq (key-binding (kbd "C-c C-n"))
                  #'parley-transcript-next-prompt))
      (goto-char (point-max))
      (should (equal (parley-transcript-test--press "C-c C-p")
                     "❯ the third prompt"))
      (should (equal (parley-transcript-test--press "C-c C-p")
                     "❯ the second prompt"))
      (should (equal (parley-transcript-test--press "C-c C-p")
                     "❯ the first prompt"))
      (let ((first (point)))
        (parley-transcript-test--press "C-c C-p")
        (should (= (point) first)))
      (goto-char (point-min))
      (parley-transcript-test--press "C-c C-p")
      (should (bobp))
      (should (equal (parley-transcript-test--press "C-c C-n")
                     "❯ the first prompt"))
      (should (equal (parley-transcript-test--press "C-c C-n")
                     "❯ the second prompt"))
      (should (equal (parley-transcript-test--press "C-c C-n")
                     "❯ the third prompt"))
      (parley-transcript-test--press "C-c C-n")
      (should (eobp))
      (should (equal (parley-transcript-test--press "C-c C-p" 2)
                     "❯ the second prompt"))
      (should (equal (parley-transcript-test--press "C-c C-n" -1)
                     "❯ the first prompt"))
      (should (equal (parley-transcript-test--press "C-c C-p" -2)
                     "❯ the third prompt"))
      (should (equal (parley-transcript-test--press "C-c C-p" 5)
                     "❯ the first prompt"))
      (parley-transcript-test--press "C-c C-n" 5)
      (should (eobp)))))

(ert-deftest parley-transcript-test-steps-onto-a-prompt-typed-here ()
  "A prompt typed into the buffer is a stop, at its start, as a prompt read is.

`parley-transcript--render-input' writes a typed prompt with no
`field' property, so comint's own command stops on the blank line
its block opens with rather than at the prompt, and can go no
further back than that: the conversation before it is all `field
output'.  From the end of the buffer the keys go to the typed
prompt and then on to the one the transcript delivered, and
forward again the same way."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--lines
    (should (parley-transcript-test--settled buffer))
    (parley-transcript-test--pane buffer "%7")
    (parley-transcript-test--with-tmux
      (parley-transcript-test--submit buffer "ask it something"))
    (with-current-buffer buffer
      (goto-char (point-max))
      (should (equal (parley-transcript-test--press "C-c C-p")
                     "❯ ask it something"))
      (should (equal (parley-transcript-test--press "C-c C-p")
                     "❯ what is here"))
      (should (equal (parley-transcript-test--press "C-c C-n")
                     "❯ ask it something"))
      (parley-transcript-test--press "C-c C-n")
      (should (eobp)))))

(ert-deftest parley-transcript-test-steps-over-a-table-written-again ()
  "A table rendered again at a new width is passed over, whichever way.

`parley-transcript--replace-table' writes the table again with no
`field' property, so comint's own command stops at its top
border.  Each prompt here has a table after it, so a stop at
either table is a stop the keys would make on the way to a
prompt or on the way to the end of the buffer.  The tables are
asserted to have been written again first, or the test would be
over the tables the transcript delivered and nothing else."
  (skip-unless (executable-find "jq"))
  (let ((columns (frame-width)))
    (unwind-protect
        (parley-transcript-test--with-session
            (list (parley-transcript-test--user-turn "before the table")
                  (parley-transcript-test--text-turn
                   parley-transcript-test--table)
                  (parley-transcript-test--user-turn "after the table")
                  (parley-transcript-test--text-turn
                   parley-transcript-test--table))
          (should (parley-transcript-test--wait
                   (lambda () (= 2 (length (parley-transcript-test--tables
                                            buffer))))))
          (save-window-excursion
            (set-window-buffer (selected-window) buffer)
            (parley-transcript-test--resize buffer 100)
            (let ((aligned (mapcar #'parley-transcript-test--form
                                   (parley-transcript-test--tables buffer))))
              (parley-transcript-test--resize buffer 20)
              (should-not (seq-intersection
                           aligned
                           (mapcar #'parley-transcript-test--form
                                   (parley-transcript-test--tables buffer)))))
            (with-current-buffer buffer
              (goto-char (point-max))
              (should (equal (parley-transcript-test--press "C-c C-p")
                             "❯ after the table"))
              (should (equal (parley-transcript-test--press "C-c C-p")
                             "❯ before the table"))
              (should (equal (parley-transcript-test--press "C-c C-n")
                             "❯ after the table"))
              (parley-transcript-test--press "C-c C-n")
              (should (eobp)))))
      (set-frame-width (selected-frame) columns))))

(ert-deftest parley-transcript-test-steps-over-a-deleted-prompt ()
  "A prompt whose line has been deleted is no longer a stop.

A marker in deleted text survives at the boundary of the
deletion, so an entry for the deleted prompt would stop the keys
at whatever line follows it now.  The operator who killed a prompt
out of the conversation steps from the one after it straight to
the one before it, and back."
  (skip-unless (executable-find "jq"))
  (parley-transcript-test--with-session parley-transcript-test--three-prompts
    (should (parley-transcript-test--wait
             (lambda () (member "❯ the third prompt"
                                (parley-transcript-test--shown buffer)))))
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "❯ the second prompt" nil t))
      (let ((inhibit-read-only t))
        (delete-region (line-beginning-position) (line-beginning-position 2)))
      (should-not (member "❯ the second prompt"
                          (parley-transcript-test--shown buffer)))
      (goto-char (point-max))
      (should (equal (parley-transcript-test--press "C-c C-p")
                     "❯ the third prompt"))
      (should (equal (parley-transcript-test--press "C-c C-p")
                     "❯ the first prompt"))
      (should (equal (parley-transcript-test--press "C-c C-n")
                     "❯ the third prompt")))))

(provide 'parley-transcript-test)
;;; parley-transcript-test.el ends here
