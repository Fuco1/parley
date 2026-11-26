;;; parley-transcript.el --- A comint buffer over a session transcript -*- lexical-binding: t -*-

;; Copyright (C) 2026 Matúš Goljer <matus.goljer@gmail.com>

;; Author: Matúš Goljer <matus.goljer@gmail.com>
;; Maintainer: Matúš Goljer <matus.goljer@gmail.com>

;; This program is free software; you can redistribute it and/or
;; modify it under the terms of the GNU General Public License
;; as published by the Free Software Foundation; either version 3
;; of the License, or (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <http://www.gnu.org/licenses/>.

;;; Commentary:

;; The buffer that shows a session: a comint buffer over the
;; session's JSONL transcript, fed by a `tail'/`jq' pipeline, rendered
;; into conversation on the way in, and typing into the session's tmux
;; pane.
;;
;; One process reads the whole transcript: `tail -c +1 -F' starts at
;; the first byte and then follows, so the history and every later
;; append come down one pipe.  Reading the file and then starting a
;; tail would lose whatever was appended in between, and a gap in a
;; conversation is one nobody can see.
;;
;; `jq' does the filtering because Emacs has one thread.  The bulk of
;; a transcript is tool payloads parley never shows, and a pass over
;; them in Lisp would hold up the whole of Emacs while it ran; through
;; the pipeline they never reach Emacs at all.  What does reach it is
;; rendered before comint inserts it, rather than inserted and then
;; rewritten in place.
;;
;; The buffer's process reads a transcript and is not the session, so
;; nothing written to it reaches anybody.  What is submitted at the
;; prompt goes to the session's tmux pane instead, because the pane is
;; the only way into a session parley did not start -- and a session
;; with no pane can be read but not typed into.
;;
;; The session is ended through the pane as well, by `/exit' typed
;; there: `parley-transcript-exit', and
;; `parley-transcript-exit-and-archive' to archive it once its process
;; has ended, with `ccarchive', or with `codex archive' for a Codex
;; session.  Killing the buffer stops its pipeline and nothing else.
;;
;; A caller that has just started Claude Code in a tmux pane hands
;; the pane to `parley-transcript-follow-pane', which waits for the
;; session to appear there and opens its transcript.

;;; Code:

(require 'comint)
(require 'imenu)
(require 'seq)
(require 'subr-x)
(require 'markdown-mode)
(require 'parley)


;;; The pipeline

(defconst parley-transcript--claude-projection
  (concat
   "def joined: if type == \"string\" then ."
   "  else [.[] | select(.type == \"text\") | .text] | join(\"\\n\") end;"
   " def ended: if startswith(\"<task-notification>\")"
   "  then [scan(\"<task-id>([^<]+)</task-id>\")[0]] else [] end;"
   " def peer: .kind == \"peer\" and .handback != true"
   "  and (.name | type) == \"string\" and (.body | type) == \"string\";"
   " def received: {role: \"assistant\", meta: false, text: .body, from: .name};"
   " def sent: .type == \"tool_use\" and .name == \"SendMessage\""
   "  and .input.recipient_kind == \"name\""
   "  and (.input.to | type) == \"string\""
   "  and (.input.message | type) == \"string\";"
   " def segments: reduce .[] as $block ([[]];"
   "  if $block | sent then . + [$block, []]"
   "  else .[length - 1] += [$block] end);"
   " if .type == \"user\" and .isCompactSummary == true then"
   "   {role: .type, meta: true, compacted: true}"
   " elif .type == \"user\" and .isMeta == true and (.origin | peer) then"
   "   .origin | received"
   " elif .type == \"user\" or .type == \"assistant\" then"
   "   {role: .type, meta: (.isMeta == true)} as $turn"
   "   | (.message.content // \"\")"
   "   | if type == \"array\" then segments[] else . end"
   "   | if type == \"object\" then"
   "       {role: \"assistant\", meta: false, text: .input.message,"
   "        to: .input.to}"
   "     else . as $content"
   "       | [$content | arrays | .[] | select(.type == \"tool_result\")"
   "          | .content // \"\" | joined] as $results"
   "       | $turn"
   "         + { text: ($content | joined),"
   "             tools: ($content | if type == \"array\""
   "                                then [.[] | select(.type == \"tool_use\")]"
   "                                     | length"
   "                                else 0 end),"
   "             shells: [$results[] | select(startswith(\"Command \"))"
   "                      | capture(\"\\\\A.*background.*?ID: (?<id>[0-9a-z]+)\").id],"
   "             agents: [$results[] | select(startswith(\"Async agent launched\"))"
   "                      | capture(\"agentId: (?<id>[0-9a-z]+)\").id] }"
   "       | .ended = (if .role == \"user\" then .text | ended else [] end)"
   "       | select(.text != \"\" or .tools > 0 or .shells != [] or .agents != [])"
   "       | del(.[] | select(. == [])) end"
   " elif .type == \"queue-operation\" and .operation == \"enqueue\" then"
   "   {ended: (.content | strings | ended)} | select(.ended != [])"
   " elif .type == \"attachment\" and .attachment.type == \"queued_command\" then"
   "   if .attachment.origin | peer then .attachment.origin | received"
   "   else {ended: (.attachment.prompt | strings | ended)}"
   "        | select(.ended != []) end"
   " else empty end")
  "The jq program every line of a Claude Code transcript is passed through.

It emits what parley renders and no more: the role, whether the
harness injected the turn, the text, how many tool calls the
message made and the session a message between two sessions came
from or went to.  A tool result never reaches Emacs, because the
object is built from scratch rather than pruned -- the payload
lives in a `tool_result' block and in a top-level
`toolUseResult' field, and neither is read.

The one thing taken out of a tool result is the id of a task it
launched: `shells' for a background shell, whichever of the three
ways the harness words one -- run in the background, moved there
at a timeout, or backgrounded by the operator -- and `agents' for
a subagent.  The id alone, because the launch is in nothing else
a session writes and the text it came out of is a tool payload:
emitting that would put the tool results back on the pipe to get
at one word of each.  The shell's wording is matched on the
result's first line only, which `\\A' and a `.' that stops at a
newline hold it to, so a result quoting a launch further down --
an agent reading a transcript -- launched nothing.

`ended' is the id a task notification carries, read from each
record the harness writes one into: the `user' turn it delivers,
the queue it enqueues it on and the attachment a turn absorbs it
as.  All three, because a notification absorbed mid-turn never
becomes a `user' turn, and not every notification is queued.
Every one is matched at the first character, as
`parley-transcript--notification-rx' is.

An id list that comes out empty is deleted rather than emitted,
so a message launching nothing costs the pipe what it did
before.

`meta' is the transcript's own `isMeta', which every turn the
harness injected carries and no turn the operator typed does.  It
is compared against true rather than emitted as it stands,
because the field is absent far more often than it is written and
an absent one would come through as null: outside the turns the
harness injected it is absent, or written false on a `system'
line, which this projection drops.

A compaction summary is an injection the transcript marks with a
field of its own, `isCompactSummary', and not with `isMeta'.  It
is projected as `compacted' with `meta' on and no text at all:
the summary is addressed to the agent and renders to one line
saying the conversation was compacted, so none of it is worth the
pipe.  The field and not the text, because the sentence a summary
opens with is one the operator can quote in a turn of his own.

A message between two sessions is emitted at both ends as an
assistant turn saying it, with `from' or `to' naming the other
session: what is said is an agent's words, and the render pass
heads them with a line saying which session they came from or
went to.  The receiving end is an `origin' whose `kind' is `peer'
and which has a `name', on the `user' record the harness marks
or on the `queued_command' attachment a turn absorbs the message
as, and the message is its `body', without the wrapper the
record's own text puts around it.  A hand-back carries `handback'
and is a subagent's report to the session that launched it, so
it takes the path every other injection takes -- whether or not
it names the subagent's type.  The sending end is a `SendMessage'
call whose `recipient_kind' is `name', and the content of the
record it is in is cut at each such call: the blocks before it
are emitted as one object, the call as the message, and the
blocks after it as another, so a call made after the send is
counted after it and in no run the send ends.  One addressed to
the session's own subagent stays a tool call like any other.
Its result is not read, so a send that failed is emitted as sent.
Each field the buffer shows has to be a string, and a record
whose field is not stays on the path it would take as no message.
Fields and not the text decide all of this, because the operator
can quote a `<cross-session-message>' in a turn of his own.

A message that renders to nothing is dropped rather than emitted
empty, which is what becomes of a `tool_result' turn and of an
assistant turn that was only thinking.  A message between two
sessions is the exception, emitted even when its body is blank,
because the line heading it is what says a message passed.

The count is per message and the run is not collapsed here.  A
run cannot be counted until it ends, so collapsing it would hold
back the line saying the agent is working until the agent had
stopped working -- exactly the frozen session `--unbuffered'
exists to prevent.  Consecutive tool-only objects are the run,
and joining them is the renderer's job.")

(defconst parley-transcript--codex-projection
  (concat
   "def injected: startswith(\"<environment_context>\")"
   "  or startswith(\"<recommended_plugins>\")"
   "  or startswith(\"# AGENTS.md instructions\");"
   " if .type != \"response_item\" then empty"
   " elif .payload.type == \"message\" then"
   "   .payload"
   "   | select(.role == \"user\" or .role == \"assistant\")"
   "   | {role, meta: false,"
   "      text: ([.content[]?.text | strings] | join(\"\\n\"))}"
   "   | select(.text != \"\""
   "            and (.role == \"assistant\" or (.text | injected | not)))"
   " elif .payload.type | IN(\"custom_tool_call\", \"function_call\","
   "                         \"local_shell_call\", \"web_search_call\","
   "                         \"tool_search_call\", \"image_generation_call\")"
   " then {tools: 1}"
   " else empty end")
  "The jq program every line of a Codex rollout is passed through.

It emits the objects `parley-transcript--claude-projection' emits
for a Claude Code transcript, so the render pass reads a Codex
session as it reads any other, and it reads two kinds of line to
make them.  A `response_item' message from the `user' or the
`assistant' is a turn, its text the `text' of each of its content
parts joined with newlines.  A `response_item' of one of the six
call items is one tool call, emitted as a count of one: the run
it belongs to is joined by the renderer, as a Claude Code run is.

Every other line emits nothing.  That is reasoning, the `_output'
item answering each call, which is a tool payload, and every
line that is not a `response_item' at all.  An `event_msg' of
type `item_completed' repeats every user and assistant message
the rollout already holds as a `response_item', so reading it
would show every turn twice.

Codex writes no field marking what it injected, so its injected
context is known by the head of its text: a `user' message whose
text opens with `<environment_context>', `<recommended_plugins>'
or `# AGENTS.md instructions', at its first character and with
nothing tolerated in front -- the rule
`parley-transcript--notification-rx' follows.  A turn quoting one
of them anywhere else is the operator's.  A `developer' message
is Codex's own instructions, every time.  Both are dropped here
rather than emitted marked, because what an injection with no
line of its own renders to is nothing, and the instructions are
the bulk of a rollout's text.

`meta' is written false on every turn because the render pass
marks an injection Claude Code leaves unmarked by setting that
field, and a Codex turn is read there as one of those is.")

(defun parley-transcript--command (session)
  "Return the shell pipeline that projects the transcript of SESSION.

SESSION is a record as `parley-transcript' takes one, and its
transcript is the file its `:transcript' names.  The program the
transcript is projected through is the one for whoever wrote it:
`parley-transcript--claude-projection' for a record whose
`:vendor' is `claude', and `parley-transcript--codex-projection'
for one whose `:vendor' is `codex', the thread's rollout.  Any
other vendor signals an error, and so does a record without the
key, because either program over a format it was not written for
emits nothing, and an empty buffer would not say why.

`-F' rather than `-f' because a session that has not spoken yet
has no transcript to open; tail says so on stderr, which shares
the buffer, and picks the file up when it appears.  A line in the
buffer is therefore not always JSON.

`--unbuffered' is not optional: jq block buffers a pipe, and
without the flag nothing arrives until the buffer fills, so a
live session looks frozen.  `-c' keeps one object to one line,
and a newline inside a JSON string stays escaped, so one message
stays one line too.

`-M' costs three characters and closes a trap.  jq colourises
when its stdout is a terminal and this one is a pipe, so it would
not colourise anyway -- but `parley-transcript-mode' has taken
the escape stripping out of the buffer, and `-M' is what keeps
that safe if the pipeline ever ran on a terminal again.  It
leaves no escape byte in the stream at all: a control character
inside a JSON string is written as the six characters \\u001b."
  (concat "tail -c +1 -F "
          (shell-quote-argument (plist-get session :transcript))
          " | jq -M -c --unbuffered "
          (shell-quote-argument
           (pcase (plist-get session :vendor)
             ('claude parley-transcript--claude-projection)
             ('codex parley-transcript--codex-projection)
             (vendor (error "No projection for a session of vendor %S"
                            vendor))))))

;;; Rendering

(defface parley-user
  '((((background light)) :inherit bold :background "#e6e6e6" :extend t)
    (((background dark)) :inherit bold :background "#2e2e2e" :extend t)
    (t :inherit bold :extend t))
  "Face for a turn the operator took.
`:extend' is what carries the background past the last character
of a line to the window edge, and a face that sets only
`:background' leaves it unspecified -- measured on Emacs 28.2,
`(face-attribute f :extend nil t)' is `unspecified' for such a
face and t only when the face says so."
  :group 'parley)

(defface parley-user-marker '((t :inherit (parley-user shadow)))
  "Face for the `❯ ' at the head of each line of a turn the operator took.
It inherits `parley-user' first, so the marker stands on the same
background as the turn it marks, and takes only what that face
leaves unspecified -- the foreground -- from `shadow'.  The
marker is the renderer's and the words after it are the
operator's, and the two are worth telling apart."
  :group 'parley)

(defconst parley-transcript--quote-marker "❯ "
  "What stands at the head of every line of a turn the operator took.
`parley-transcript--quote' writes it in front of every line of
every turn of his, and `parley-transcript--input-marker' heads
the zone he types in with the same string: what he is typing is
the turn it is about to be, so the two are one constant and
cannot come out looking different.")

(defface parley-tool-run '((t :inherit shadow))
  "Face for a line the renderer wrote rather than anyone in the conversation.
The one line each of these collapses to: a run of tool calls, a
skill load, a task notification carrying a summary, and a
compaction summary.  And the line heading a message between two
sessions, which says which session it came from or went to."
  :group 'parley)

(defface parley-bash-output '((t :inherit fixed-pitch))
  "Face for what a `!' command the operator ran printed.
It is the reason the command ran and is read the way a terminal
shows it, in columns, so it inherits `fixed-pitch' and nothing of
`parley-user': it is not a turn of his.  Nor is it markdown, and
it is not fontified as an assistant turn is."
  :group 'parley)

(defvar parley-transcript--markdown-buffer nil
  "The buffer assistant text is fontified in, nil before there is one.")

(defun parley-transcript--fontify-buffer ()
  "Return the buffer assistant text is fontified in, creating it if there is none.

One buffer for every message of every session, reused rather than
made per message, because turning `markdown-mode' on costs about
as much as fontifying a paragraph does, and a buffer per message
would pay that again for every message.

The function `delay-mode-hooks' keeps the operator's
`markdown-mode-hook' out of a buffer he will never see.  With the
leading space in the name it keeps font lock out too:
`font-lock-mode' refuses a buffer whose name starts with a space,
and nothing here runs `after-change-major-mode-hook' for
`global-font-lock-mode' to act on -- so there is no jit-lock here
and `font-lock-ensure' is the plain fontify-region it looks like.

`markdown-toggle-markup-hiding' is on because the markup that is
hidden with a `display' property -- a heading's `#', a
blockquote's `>', a list bullet, a horizontal rule -- is the
markup markdown-mode only marks when `markdown-hide-markup' is
non-nil.  What it marks `invisible' it marks either way."
  (unless (buffer-live-p parley-transcript--markdown-buffer)
    (setq parley-transcript--markdown-buffer
          (get-buffer-create " *parley-markdown*"))
    (with-current-buffer parley-transcript--markdown-buffer
      (delay-mode-hooks (markdown-mode))
      (markdown-toggle-markup-hiding 1)))
  ;; Every cell is measured here, and a cell may hold a `│' of the
  ;; agent's, so this buffer counts one as the transcript does.  This
  ;; buffer outlives every transcript buffer, so its table is rebuilt
  ;; whenever the environment's is no longer the one it is a child of:
  ;; a transcript buffer set up after a switch measures under the new one.
  (with-current-buffer parley-transcript--markdown-buffer
    (unless (and (local-variable-p 'char-width-table)
                 (eq (char-table-parent char-width-table)
                     (default-value 'char-width-table)))
      (setq-local char-width-table (parley-transcript--drawn-width-table))))
  parley-transcript--markdown-buffer)

(defconst parley-transcript--fontified-properties
  '((face . font-lock-face) (invisible . invisible) (display . display))
  "The properties copied out of the fontify buffer, and what each becomes.
`face' becomes `font-lock-face' because font lock runs in the
transcript buffer and strips `face'.  `invisible' and `display'
are what markdown-mode hides markup with, and neither is in
`font-lock-extra-managed-props', so both come through it.")

(defconst parley-transcript--cell-properties
  '((face . font-lock-face) (invisible . invisible))
  "The properties a table cell carries out of the fontify buffer.

`parley-transcript--fontified-properties' less the `display',
because a grid is characters standing in columns and what a
`display' property shows is a width no measurement of those
characters can take: `parley-transcript--string-width' counts the
`2' of `x^2^' as the one column it is a character of, and the
property markdown-mode raises and shrinks it with puts it on
screen narrower than one.  The markers around it are hidden
either way -- that is `invisible', and a hidden character is a
character the measurement and the screen agree costs nothing.")

(defvar parley-transcript--fontified-tables nil
  "The tables the last `parley-transcript--fontify' found, newest call only.
A list of (START . END) offsets into the text that call was
given.  It is set on every call and read by the render pass right
after it, which is the whole of its life: a table's place in the
buffer is the overlay's business from then on.

Not buffer local, because the buffer it is written in is the
fontify buffer and the buffer it is read in is the transcript.")

(defun parley-transcript--tables ()
  "Return the tables in this buffer, as (START . END) offsets from `point-min'.

A table is what markdown-mode calls one, and a table inside a
fenced code block is not one: `markdown-table-at-point-p' asks
`markdown-code-block-at-point-p', which reads the syntax
markdown-mode propertized the fence with.  Here is the only
place that is known -- the transcript buffer is a comint buffer
and holds no markdown syntax at all, so a pass over the finished
text could not tell a table an agent wrote from one it was
quoting.

END of a table is the end of its last line and not the newline
after it, so that the overlay laid over one covers the table and
nothing else."
  (let ((start (point-min))
        (tables nil))
    (save-excursion
      (goto-char start)
      (while (not (eobp))
        (if (not (markdown-table-at-point-p))
            (forward-line 1)
          (let ((begin (markdown-table-begin))
                (end (markdown-table-end)))
            (goto-char end)
            (when (eq (char-before end) ?\n)
              (setq end (1- end)))
            (push (cons (- begin start) (- end start)) tables)))))
    (nreverse tables)))

(defun parley-transcript--fontify (text)
  "Return TEXT as markdown-mode fontifies it, in `font-lock-face' properties.

The fontification happens in `parley-transcript--fontify-buffer'
and not in the transcript buffer, because markdown fontification
is not a set of keywords that can be lifted out of markdown-mode:
fences and inline code are found by its syntax table and its
`syntax-propertize-function', so the keywords alone would give a
broken subset -- and font lock in the transcript buffer would
refontify the whole conversation on every append.

`parley-transcript--fontified-properties' is copied onto a clean
string rather than the buffer string being taken whole, because
markdown-mode also leaves `markdown-heading', `font-lock-multiline'
and, over an HTML comment, a `syntax-table' property behind, and
the transcript buffer has business with none of them -- a
`syntax-table' property in a comint buffer least of all.  `face'
in particular has to go: comint sets `font-lock-defaults' to
`(nil t)', which is not nil, so global font lock turns font lock
on in that buffer with no keywords at all, where the only thing
it can do is strip -- and `face' is exactly what
`font-lock-default-unfontify-region' removes.  `font-lock-face'
survives it, and is what comint itself puts on its prompt and its
input.  Both were measured.

The tables TEXT holds are left in
`parley-transcript--fontified-tables' on the way past, because
this is the one buffer that knows where they are."
  (with-current-buffer (parley-transcript--fontify-buffer)
    (erase-buffer)
    (insert text)
    (font-lock-ensure)
    (setq parley-transcript--fontified-tables (parley-transcript--tables))
    (parley-transcript--fontified-string
     parley-transcript--fontified-properties)))

(defun parley-transcript--fontified-string (properties)
  "Return this buffer's text carrying PROPERTIES, and nothing else it carries.

PROPERTIES is an alist of the property to read and the property
to write it as, which is
`parley-transcript--fontified-properties' for a whole message and
`parley-transcript--cell-properties' for the cells of a table.
Called in `parley-transcript--fontify-buffer' with the
fontification already run.

Each property is walked over its own runs and not over the face
runs, because `markdown-fontify-sub-superscripts' puts `display'
on text that carries no face at all."
  (let ((string (substring-no-properties (buffer-string)))
        (start (point-min)))
    (dolist (copy properties)
      (let ((property (car copy))
            (position start))
        (while (< position (point-max))
          (let ((next (next-single-property-change
                       position property nil (point-max)))
                (value (get-text-property position property)))
            (when value
              (put-text-property (- position start) (- next start)
                                 (cdr copy) value string))
            (setq position next)))))
    string))

(defun parley-transcript--record (line)
  "Return the projected object LINE holds, nil if it holds none.
A line in this buffer is not always JSON: `tail -F' reports a
transcript that does not exist yet on stderr, which shares the
buffer, and a pipeline that died mid-object left half of one.

JSON false is read as nil and not as the `:false' the default
would give, because every symbol but nil is true in Emacs Lisp.
The projection writes `meta' false on every record that is no
harness injection, which is nearly all of them, and `:false'
would make each of those say it is one."
  (and (string-prefix-p "{" line)
       (ignore-errors
         (json-parse-string line :object-type 'alist :false-object nil))))

(defun parley-transcript--block (string)
  "Return STRING as one block of buffer text, or nothing if it says nothing.
A block is a blank line, then STRING, then a newline.  So turns
stand apart, and the last line of the buffer is always the last
line of the last block -- which is what
`parley-transcript--take-back-run' stands on."
  (let ((trimmed (string-trim-right string)))
    (if (string= trimmed "") "" (concat "\n" trimmed "\n"))))

(defun parley-transcript--quote (text)
  "Return the block of buffer text the operator's turn TEXT renders to.
It is quoted and otherwise left alone: what he typed at a
terminal is not markdown, and fontifying it as though it were
would invent emphasis he never wrote.  The `❯ ' the quoting adds
carries `parley-user-marker' and the words it stands in front of
carry `parley-user', so the renderer's mark and the operator's
text can be coloured apart.

It is trimmed at both ends, and not only on the right.  The first
character of the block is where the imenu index points and the
first line of it is what the entry is labelled with, so a prompt
that opened with a blank line would put a quoted blank line under
both.

Every turn of his comes through here, the one the transcript
delivered and the one he submitted at the prompt alike, so that
the two cannot come out looking different."
  (let ((trimmed (string-trim text)))
    (if (string= trimmed "")
        ""
      (let ((block (parley-transcript--block
                    (propertize (replace-regexp-in-string
                                 "^" parley-transcript--quote-marker trimmed)
                                'font-lock-face 'parley-user)))
            (marker (concat "^" (regexp-quote parley-transcript--quote-marker)))
            (position 0))
        ;; The newline ending a line is what its background is painted
        ;; from, so the one the block closes with carries the face
        ;; too: without it the last line of a turn stops at its last
        ;; character while every line above it runs to the edge.  The
        ;; newline the block opens with is left bare, because that
        ;; blank line is between two turns and belongs to neither.
        (put-text-property (1- (length block)) (length block)
                           'font-lock-face 'parley-user block)
        (while (string-match marker block position)
          (put-text-property (match-beginning 0) (match-end 0)
                             'font-lock-face 'parley-user-marker block)
          (setq position (match-end 0)))
        block))))

(defun parley-transcript--speech (record)
  "Return the block of buffer text RECORD said, nothing if it said nothing.
An assistant turn is markdown and is fontified as markdown, and
the operator's own is quoted by `parley-transcript--quote'."
  (let ((text (string-trim-right (or (alist-get 'text record) ""))))
    (cond
     ((string= text "") "")
     ((equal (alist-get 'role record) "assistant")
      (parley-transcript--block (parley-transcript--fontify text)))
     (t (parley-transcript--quote text)))))

(defun parley-transcript--renderer-line (text)
  "Return the block of buffer text the renderer's own line TEXT renders to.
The bullet heads every line in this buffer that nobody in the
conversation wrote, so a line the renderer is telling the
operator something on cannot be read as one an agent typed, and
`parley-tool-run' is the face all of them are in.

The whole block is in that face, both its newlines included,
because a line is as tall as the face of the newline ending it:
a face the operator sets smaller than his text shrinks the line
and the blank line above it only if those two newlines carry it.
The blank line below is the next block's, and
`parley-transcript--under' is how its writer faces it."
  (propertize (parley-transcript--block (concat "● " text))
              'font-lock-face 'parley-tool-run))

(defun parley-transcript--under (above block)
  "Return BLOCK as written directly under a newline in the face ABOVE.
ABOVE is the `font-lock-face' on the newline ending the block
before, nil when there is none.  When it is `parley-tool-run',
that block is a renderer line, and the newline BLOCK opens with
-- the blank line under the renderer line -- is put in it too, so
that blank line is as short as the line above it.  Every other
face is left off it: the blank line under a turn of the
operator's belongs to neither turn, and his face on it would run
his band into the next one.

BLOCK is changed in place."
  (when (and (eq above 'parley-tool-run) (not (string= block "")))
    (put-text-property 0 1 'font-lock-face above block))
  block)

(defun parley-transcript--face-before (position)
  "Return the `font-lock-face' on the character before POSITION.
Nil at the start of the buffer.  Read widened, because the
operator may have narrowed the buffer away from where a block is
being written."
  (save-restriction
    (widen)
    (and (> position (point-min))
         (get-text-property (1- position) 'font-lock-face))))

(defun parley-transcript--tool-run (count)
  "Return the block of buffer text a run of COUNT tool calls collapses to.
The operator wants the conversation, so the calls an agent made
on its way to an answer are worth exactly one line however many
of them there were.  The pane is still there for anyone who wants
to watch the work."
  (parley-transcript--renderer-line
   (format "%d tool call%s" count (if (= count 1) "" "s"))))

(defun parley-transcript--message-line (record)
  "Return the renderer line heading RECORD, nil if RECORD is no message.
A message between two sessions is a record carrying `from', the
session it came from, or `to', the session it went to, and the
text under the line is what was said in it.  Under no line it
would read as this session's agent answering the operator, which
it is at neither end, so the line says whose it is first.

It is a block shaped and faced as `parley-transcript--renderer-line'
makes one, but the name in it is written whole: its trailing
whitespace is part of it, so nothing trims it.  A carriage return
or a backspace in it is written as the `^M' or `^H' Emacs shows
such a character as, because comint carries out either one it
inserts, and would erase the heading in front of it."
  (let* ((from (alist-get 'from record))
         (name (or from (alist-get 'to record))))
    (when name
      (propertize
       (concat "\n● Message " (if from "from " "to ")
               (replace-regexp-in-string
                "[\b\r]" (lambda (char) (text-char-description (aref char 0)))
                name t t)
               "\n")
       'font-lock-face 'parley-tool-run))))

(defconst parley-transcript--skill-base-rx
  "\\`Base directory for this skill: \\(.*\\)"
  "What a skill load opens with, around the directory the skill was read from.
Anchored at the start of the text, because this is the first line
of a skill load and nothing else -- a body that merely mentions
the phrase further down is a skill quoting one.")

(defconst parley-transcript--notification-rx
  "\\`<task-notification>"
  "What a task notification opens with, and nothing else does.
Anchored at the very first character and tolerating nothing in
front of it -- not a space and above all not a newline.  The
harness writes the tag as the whole of the record's opening: a
notification opens with it at character zero.  So anything
standing in front of the tag was typed by the operator, and a turn
of his that quotes it on any line but the first is his own words.")

(defconst parley-transcript--notification-summary-rx
  "<summary>\\(.*\\)</summary>"
  "The tag a task notification's summary reaches the transcript in.
The group does not cross a newline because the summary does not:
a notification carrying one holds it on one line.")

(defconst parley-transcript--bash-output-rx
  "\\`<bash-stdout>"
  "What the output of a `!' command opens with, and nothing else does.
Anchored at the very first character, for the reason
`parley-transcript--notification-rx' is: the harness writes the
tag there, and a turn of the operator's that quotes it anywhere
else is his own words.")

(defconst parley-transcript--escape-rx
  (concat "\e\\(?:\\[[0-?]*[ -/]*[@-~]?"
          "\\|[]PX^_][^\a\e]*\\(?:\a\\|\e\\\\\\)?"
          "\\|[ -/]*[0-~]\\)?")
  "An escape sequence as ECMA-48 frames one, or an ESC opening none.

A control sequence, which is what colour is written in; a command
string, which is what a hyperlink and a window title are written
in, to the BEL or the string terminator that ends it; and every
other escape sequence, which is what `tput sgr0' opens with.  An
ESC that opens none of them is matched alone, so no ESC is left
once every match is taken out.

`ansi-color-filter-apply' is not used because it takes out the
control sequences alone, and leaves the ESC of every other
sequence in the text.")

(defun parley-transcript--bash-stream (text)
  "Return the stream TEXT of a `!' command's output as the buffer shows it.

Every escape sequence in it is taken out, by
`parley-transcript--escape-rx'.  This buffer has
`ansi-color-process-output' out of its filters, so nothing else
would, and a command run with `--color=always' writes them.

It is trimmed of the blank lines it opens with and of the
whitespace it ends with, and of nothing more.  The indent of its
first line is a column the lines under it are aligned against --
`wc -l' right-aligns its counts and `ps' its header -- so taking
it off would shift that line alone."
  (string-trim (replace-regexp-in-string parley-transcript--escape-rx "" text
                                         t t)
               "\\(?:[ \t\r]*\n\\)+"))

(defun parley-transcript--bash-output (text)
  "Return the block of buffer text the output of a `!' command, TEXT, renders to.

The harness writes it as `<bash-stdout>', the stdout, a closing
tag, `<bash-stderr>', the stderr and a closing tag.  The block is
the stdout and then the stderr from the line under the stdout's
last, each as `parley-transcript--bash-stream' shows it, and a
stream with nothing in it renders no line.  It is in
`parley-bash-output' from its first line to the newline it ends
with, which is what the height of its last line comes from.  The
blank line it opens with is left bare, being between two blocks.

The streams are split at the last `</bash-stdout><bash-stderr>'
in TEXT and not at the first.  A command can print those tags
itself -- grepping a transcript does -- and it prints them to its
stdout, which stands in front of the split."
  (let ((between "</bash-stdout><bash-stderr>")
        (split nil)
        (from 0))
    (while (setq from (string-search between text from))
      (setq split from
            from (1+ from)))
    (let ((block
           (parley-transcript--block
            (string-join
             (delete ""
                     (mapcar #'parley-transcript--bash-stream
                             (list (substring text (length "<bash-stdout>")
                                              split)
                                   (if split
                                       (string-remove-suffix
                                        "</bash-stderr>"
                                        (substring text
                                                   (+ split (length between))))
                                     ""))))
             "\n"))))
      (unless (string= block "")
        (put-text-property 1 (length block)
                           'font-lock-face 'parley-bash-output block))
      block)))

(defun parley-transcript--injection (text)
  "Return the block of buffer text the harness injection TEXT renders to.

A task notification is worth a line, and the line is its
`<summary>'.  That is the whole of what the harness is telling
the operator he can act on: the task id, the tool-use id and the
output path are addressed to the agent, and `<status>' says
nothing the summary does not already say in its own words.  One
carrying no summary renders nothing, which is what a notification
with nothing new to say is.

A skill load is the other injection worth a line, and it names
itself.  Both ways into one -- the `Skill' tool and the slash
command the operator types for it -- open with the line
`parley-transcript--skill-base-rx' matches, and the skill's own
first `# ' heading stands under it.  That heading is the name,
because it is what the skill calls itself; a skill whose body
opens with no heading is named by the last segment of the
directory instead.  The name is quoted, so a heading of several
words cannot read as prose an agent wrote.

What a `!' command printed renders as written, in a block of its
own: `parley-transcript--bash-output' is where.  It is no turn of
the operator's or of the agent's, and is an injection for that
reason -- `parley-transcript--unwrapped' marks it one -- but
unlike every other injection it is the very thing he ran the
command to read.

Every other injection renders nothing at all.  That is the empty
string a turn which said nothing renders to, so such an injection
is no break in a run of tool calls either.  A constant line
saying an injection happened carries no information, and the ones
there are -- the caveat a local command prepends, the expansion
of a personal command, the notice the `Agent' tool writes about a
fork -- each stand under a turn of the operator's that already
says what he did."
  (cond
   ((string-match-p parley-transcript--bash-output-rx text)
    (parley-transcript--bash-output text))
   ((string-match-p parley-transcript--notification-rx text)
    (if (string-match parley-transcript--notification-summary-rx text)
        (parley-transcript--renderer-line (match-string 1 text))
      ""))
   ((not (string-match parley-transcript--skill-base-rx text)) "")
   (t
    (let ((directory (string-trim-right (match-string 1 text))))
      (parley-transcript--renderer-line
       (format "Loaded skill \"%s\""
               (if (string-match "^# +\\(.*[^ \t\n]\\)" text)
                   (match-string 1 text)
                 (file-name-nondirectory
                  (directory-file-name directory)))))))))

(defconst parley-transcript--local-output-rx
  "\\`[ \t\n]*<local-command-stdout>"
  "What a local command's own output opens with, and nothing else does.
Anchored at the start of the text, past whatever whitespace opens
it: a turn of the operator's that quotes the tag further down is
his own words.")

(defconst parley-transcript--command-name-rx
  "<command-name>\\(.*?\\)</command-name>"
  "The tag a slash command's name reaches the transcript in, slash and all.")

(defconst parley-transcript--command-args-rx
  "<command-args>\\(\\(?:.\\|\n\\)*?\\)</command-args>"
  "The tag a slash command's argument reaches the transcript in.
The argument holds the newlines of a paste, so the group crosses
them -- `.' does not -- and it is the first closing tag that ends
it.")

(defconst parley-transcript--paste-rx
  "\\(?:\n\n\\)?\\(?:^\\)<pasted_content id=\"\\([^\"\n]+\\)\">\n"
  "The line a pasted block opens with, and the blank line above it.
Group 1 is the id the closing line has to carry too.  The tag
stands at the start of a line, and the two newlines the harness
writes above it are taken with it when they are there.")

(defun parley-transcript--unpasted (text)
  "Return TEXT with each pasted block in it replaced by what was pasted.

Claude Code writes a paste to the transcript as a block: a blank
line, a `<pasted_content id=\"ID\">' line, the paste, and a
`</pasted_content id=\"ID\">' line with the same ID, with a blank
line under it when the operator typed on after the paste.  The
tags and the line breaks around them are the harness's and come
off, so a block inside a prompt he typed gives back the line he
typed, and a prompt that is nothing but a block gives back the
paste.

An opening line with no closing line of its ID after it is left
as written: it is a turn of his that mentions the tag, and those
are his own words.  A closing tag with more on its line after it
is not a closing line.

The closing line is looked up on its own, past the opening one,
and not by a regexp spanning the block: a paste can be any
length, and a regexp spanning one runs the matcher out of stack
on a long one."
  (let ((from 0))
    (while (string-match parley-transcript--paste-rx text from)
      (let* ((open (match-beginning 0))
             (body (match-end 0))
             (close (format "\n</pasted_content id=\"%s\">"
                            (match-string 1 text)))
             (end (and (string-match (concat (regexp-quote close) "$")
                                     text body)
                       (match-beginning 0))))
        (if (not end)
            (setq from body)
          ;; Matches at its start whatever follows, empty if need be.
          (string-match "\\(?:\n\n\\)?" text (+ end (length close)))
          (setq text (concat (substring text 0 open)
                             (substring text body end)
                             (substring text (match-end 0)))
                from (+ open (- end body))))))
    text))

(defun parley-transcript--unwrapped (record)
  "Return RECORD with what the harness wrapped around its text dealt with.

Five `user' records are a wrapper the harness wrote: the tags
Claude Code writes when the operator types a slash command, the
output a local command printed at his terminal, the notification
the harness writes when a background task reports back, and the
two a `!' command writes -- the line he typed and what it
printed.  None carries `isMeta', so none reaches
`parley-transcript--injection' on the mark, and all five would be
quoted as his own words, tags and all.

A slash command is three tags, and what he typed is the name and
the argument on one line -- `<command-message>' is the name a
second time without its slash and says nothing `<command-name>'
does not.  The argument is empty under a command he gave none, as
it is under `/plugin', and the trim is what leaves that turn the
name alone.  The tags arrive in either order and under an indent,
so each is looked up on its own.

A `!' command he typed is the `<bash-input>' tag around what
followed the `!', its space included, so the `!' in front of it
is the line he typed: what `parley-transcript--send-input' sent,
when he typed it here.  It is the tag opening the text at its
first character and closing it at its last, as the harness writes
it, and a turn of his quoting the tag anywhere else is his own
words.

A local command's own output renders nothing at all: it is the
terminal answering, and his own turn invoking that command stands
right above it saying what he did.

A task notification and a `!' command's output are marked here
and otherwise left alone.  Each is an injection the harness did
not mark, and the mark is the whole of the rule: an injection is
already what the render pass hands to
`parley-transcript--injection' and already what the imenu index
passes over, so neither needs a path of its own through the pass.
Its text stands as it arrived, and what it renders to is read out
of it there.

A paste is wrapped too, whether it is the whole prompt or stands
in one the operator typed around it.  `parley-transcript--unpasted'
takes the tags off and leaves what was pasted where they stood.

Here, before the record is read for anything: what it renders to,
what `parley-transcript--echoed-p' compares against what was
sent, and what the imenu entry is labelled with all come off this
text.  RECORD is rewritten rather than copied, having been parsed
out of one line a moment earlier and reaching nobody else."
  (let ((text (and record
                   (equal (alist-get 'role record) "user")
                   (not (alist-get 'meta record))
                   (alist-get 'text record))))
    (when text
      (if (or (string-match-p parley-transcript--notification-rx text)
              (string-match-p parley-transcript--bash-output-rx text))
          (setcdr (assq 'meta record) t)
        (setq text (parley-transcript--unpasted text))
        (setcdr (assq 'text record)
                (cond
                 ((string-match-p parley-transcript--local-output-rx text) "")
                 ((and (string-prefix-p "<bash-input>" text)
                       (string-suffix-p "</bash-input>" text))
                  (concat "!" (substring text (length "<bash-input>")
                                         (- (length "</bash-input>")))))
                 ((string-match parley-transcript--command-name-rx text)
                  (let ((name (match-string 1 text)))
                    (string-trim
                     (concat name " "
                             (and (string-match
                                   parley-transcript--command-args-rx text)
                                  (match-string 1 text))))))
                 (t text))))))
  record)

(defvar-local parley-transcript--partial ""
  "Output that has arrived without the newline that would end it.")

;; Permanent for the reason `parley-transcript--tasks' is: the pipe does
;; not deliver the head of the line again over a reentered major mode,
;; so a reentry that cleared it would leave the rest of that line to be
;; read as a line of its own.
(put 'parley-transcript--partial 'permanent-local t)

(defvar-local parley-transcript--run 0
  "How many tool calls the run of them at the end of the buffer made.
Zero when the buffer does not end in a run.")

;; Permanent, because the run line it counts stays in the buffer over a
;; reentered major mode.  Cleared, it would leave that line where it is
;; for `parley-transcript--filter' not to take back, and the next call
;; would start a second run line under it.
(put 'parley-transcript--run 'permanent-local t)

(defvar-local parley-transcript--pending nil
  "The prompts the last render pass produced, as a list of (TEXT . OFFSET).
OFFSET counts from the first character of the string that pass
returned.  It is an offset and not a buffer position because the
string has not been inserted yet, which is also why the list
outlives the pass: `parley-transcript--index-output' turns each
into a position once comint has inserted it, and empties this.")

(defvar-local parley-transcript--pending-tables nil
  "The tables the last render pass produced, as a list of (START . END).
Offsets into the string that pass returned, for the reason
`parley-transcript--pending' holds offsets, and turned into the
overlay over each table by `parley-transcript--align-output' once
comint has inserted that string.")

(defvar-local parley-transcript--tasks nil
  "The background tasks the transcript has started or ended, as an alist.
Each entry is (ID . STATE): STATE is `shell' or `agent' while the
task runs, and `ended' once a task notification carrying ID has
arrived.  An ended task is kept rather than dropped, because a
shell that finishes at once can have its notification written
before its launch, and the launch arriving second must not start
it again.  What `parley-transcript--header-line' counts.")

;; Permanent, because the pipe does not deliver the history again when
;; the major mode is entered again over a live buffer: a cleared list
;; would drop every task still running, and nothing would put one back.
;; A pipeline that is restarted does deliver it again, from the first
;; byte, and that is harmless: a launch already on the list is ignored
;; and an end only ever marks a task ended, so reading one record twice
;; leaves the list as reading it once did.
(put 'parley-transcript--tasks 'permanent-local t)

(defun parley-transcript--track-tasks (record)
  "Note on `parley-transcript--tasks' what RECORD launched and what it ended.
RECORD is a projected object, nil for a line that held none.  A
launch whose id is already there is ignored, which is what keeps
a task whose notification came first from starting again."
  (dolist (kind '((shells . shell) (agents . agent)))
    (mapc (lambda (id)
            (unless (assoc id parley-transcript--tasks)
              (push (cons id (cdr kind)) parley-transcript--tasks)))
          (alist-get (car kind) record)))
  (mapc (lambda (id)
          (setf (alist-get id parley-transcript--tasks nil nil #'equal) 'ended))
        (alist-get 'ended record)))

(defun parley-transcript--take-back-run ()
  "Delete the tool run block at the end of the buffer, and say if it went.

A run cannot be counted until it has ended, so a line that waited
for the count would appear only once the agent had stopped
working -- which is the frozen session `--unbuffered' exists to
prevent.  The line is written as soon as the run starts and
rewritten as the run grows instead, and taking the old one back
out is how it is rewritten.

Only if it is still there to take.  The operator can type into
this buffer, and comint moves the process mark past what he
typed, so what sits at the end may not be this line at all.  Text
that is not the block this run emitted is left alone and the
caller starts the count over, which is the truth about the
buffer: something else is now between the calls."
  (let* ((end (marker-position
               (process-mark (get-buffer-process (current-buffer)))))
         (start (save-excursion (goto-char end) (forward-line -2) (point)))
         (block (parley-transcript--tool-run parley-transcript--run)))
    (when (equal (buffer-substring-no-properties start end)
                 (substring-no-properties block))
      (let ((inhibit-read-only t))
        ;; comint binds this around its own insertion but not around
        ;; the preoutput filters, which is where this runs.
        (delete-region start end))
      t)))

(defun parley-transcript--filter (string)
  "Return the buffer text the newly arrived STRING renders to.

STRING is whatever the pipeline has written since the last time,
and it holds whole lines only by luck, so the tail of it after
the last newline is held in `parley-transcript--partial' until
the rest of that line arrives.

This runs on `comint-preoutput-filter-functions' rather than on
`comint-output-filter-functions': the projected objects are
replaced by what they render to on the way in, instead of being
inserted and then rewritten in place."
  (let* ((lines (split-string (concat parley-transcript--partial string) "\n"))
         (complete (butlast lines)))
    (setq parley-transcript--partial (car (last lines)))
    (if (null complete)
        ;; Nothing to render, and in particular no reason to take the
        ;; run line at the end of the buffer back out and put the very
        ;; same one back.
        ""
      (let ((run parley-transcript--run)
            (blocks nil)
            (offset 0))
        (when (and (> run 0) (not (parley-transcript--take-back-run)))
          (setq run 0))
        (dolist (line complete)
          (let* (;; Unwrapped on the way in, so that nothing below
                 ;; reads the wrapper the harness wrote around a
                 ;; `user' record that is not speech.
                 (record (parley-transcript--unwrapped
                          (parley-transcript--record line)))
                 ;; What the harness injected under the operator's
                 ;; role, which the transcript marks and he never
                 ;; does.  The mark is the whole of the test: a
                 ;; pattern in the text would take the turn a slash
                 ;; command writes for what the command pulled in.
                 (meta (and record (alist-get 'meta record)))
                 (speech (cond
                          ((null record) (parley-transcript--block line))
                          ;; Before `meta', which it also carries: the
                          ;; projection sent no text to make a line of.
                          ((alist-get 'compacted record)
                           (parley-transcript--renderer-line
                            "Conversation compacted"))
                          (meta (parley-transcript--injection
                                 (or (alist-get 'text record) "")))
                          ;; comint has already put this one in the
                          ;; buffer; the transcript is only agreeing.
                          ((parley-transcript--echoed-p record) "")
                          (t (parley-transcript--speech record))))
                 ;; A message between two sessions is headed by a
                 ;; block of its own, which says a message passed
                 ;; even when what was said in it is blank.
                 (heading (parley-transcript--message-line record)))
            ;; Anything the turn said ends the run that came before it,
            ;; and the calls it went on to make carry into the next
            ;; turn.  A turn that said nothing and only called tools is
            ;; therefore not a break in the run.
            (unless (and (string= speech "") (null heading))
              (when (> run 0)
                (push (parley-transcript--tool-run run) blocks)
                (setq offset (+ offset (length (car blocks))))
                (setq run 0))
              ;; What the message said is offset past its heading as a
              ;; turn is past the run line above.
              (when heading
                (push heading blocks)
                (setq offset (+ offset (length heading))))
              ;; The rest is what was said, and a message with nothing
              ;; said in it has its heading alone.
              (unless (string= speech "")
                ;; A prompt is an imenu entry, and here is where its
                ;; position is known: one character into the block it is
                ;; about to be, past the blank line every block opens
                ;; with.  Nothing an agent said or did is indexed, and
                ;; neither is an injection: it is not a prompt, so the
                ;; operator jumping through the index cannot land on
                ;; one.
                (when (and (equal (alist-get 'role record) "user")
                           (not meta))
                  (push (cons (alist-get 'text record) (1+ offset))
                        parley-transcript--pending))
                ;; A table is recorded here for the same reason, and the
                ;; same one character in: `parley-transcript--fontify'
                ;; found it in the fontify buffer, which is the only
                ;; buffer that can tell a table from a table inside a
                ;; fence, and left where it was behind it.  Only what
                ;; that call rendered, so the branch has to be the one
                ;; that called it.
                (when (equal (alist-get 'role record) "assistant")
                  (dolist (table parley-transcript--fontified-tables)
                    (push (cons (+ offset 1 (car table))
                                (+ offset 1 (cdr table)))
                          parley-transcript--pending-tables)))
                (push speech blocks)
                (setq offset (+ offset (length speech)))))
            (setq run (+ run (or (alist-get 'tools record) 0)))
            (parley-transcript--track-tasks record)))
        (setq parley-transcript--run run)
        (when (> run 0)
          (push (parley-transcript--tool-run run) blocks))
        ;; The first block goes in directly under what the buffer ends
        ;; with once the run line is out, and each one after it under
        ;; the block before.
        (let ((above (parley-transcript--face-before
                      (process-mark (get-buffer-process (current-buffer))))))
          (mapconcat (lambda (block)
                       (prog1 (parley-transcript--under above block)
                         (setq above (get-text-property
                                      (1- (length block)) 'font-lock-face
                                      block))))
                     (nreverse blocks) ""))))))


;;; The conversation is read-only

;; Everything before the process mark is read-only, and every writer
;; above the mark binds `inhibit-read-only' around its write -- see
;; Info node `(parley)Transcript' for why.  Deletion is refused by
;; `read-only' alone and insertion by its stickiness: rear-nonsticky
;; leaves the operator typing at the mark, and would leave him typing
;; anywhere in the conversation were it not front-sticky as well.

(defconst parley-transcript--span-faces
  '(markdown-inline-code-face markdown-bold-face markdown-italic-face)
  "The faces of the spans whose hidden opening delimiter point moves past.
markdown-mode puts each on the text between two delimiters it
hides, so where one of them starts the delimiter before it ends,
and where one of them ends the delimiter after it starts.")

(defun parley-transcript--leaves-span-p (position other)
  "Return non-nil if the character at POSITION is in a span OTHER is not in.
A span is text in a face of `parley-transcript--span-faces', and
OTHER is a position too."
  (let ((faces (ensure-list (get-text-property other 'font-lock-face))))
    (seq-some (lambda (face)
                (and (memq face parley-transcript--span-faces)
                     (not (memq face faces))))
              (ensure-list (get-text-property position 'font-lock-face)))))

(defun parley-transcript--openings (start end)
  "Return the hidden delimiters opening a span between START and END.
A list of (FROM . TO), one for each place a span starts, a span
being text in a face of `parley-transcript--span-faces': the
hidden characters in front of it, walked back to a visible
character or to the first character after a span, and taking in
neither.  The first character after a span is where its closing
delimiter starts, and the position in front of it is where
\\[forward-word] stops at the end of the word inside.  Without a
space between them, a closing delimiter and the next span's
opening one are one hidden run, and markdown-mode may hide one
asterisk as part of both."
  (let ((at start)
        (openings nil))
    (while (< (setq at (next-single-property-change at 'font-lock-face
                                                    nil end))
              end)
      (when (parley-transcript--leaves-span-p at (1- at))
        (let ((from at))
          (while (and (> from start)
                      (get-text-property (1- from) 'invisible)
                      (not (and (> (1- from) start)
                                (parley-transcript--leaves-span-p
                                 (- from 2) (1- from)))))
            (setq from (1- from)))
          (when (< from at)
            (push (cons from at) openings)))))
    openings))

(defun parley-transcript--seal (start end)
  "Make the text from START to END read-only, insertion inside it included.
`read-only' joins the region's `front-sticky' and `rear-nonsticky',
which comint may have already set over its own output and which
are read at START: an insertion between two characters is refused
only by the one after it when the one before it is rear-nonsticky,
and an insertion after the last one, at the mark, is let through
and not made read-only only when that one is.

`font-lock-face' joins `rear-nonsticky' as well, so what the
operator types at the mark does not come out in the face of the
newline before it.  That newline ends a block and carries the
block's face: `parley-tool-run' under a renderer line, and
`parley-user' under a turn of his.

`invisible' joins both over each hidden delimiter
`parley-transcript--openings' finds.  The cursor drawn in front of
one stands on the first character shown after it, and that
stickiness is what makes the command loop carry point a command
left there onto that character: see Info node
`(elisp)Adjusting Point'.  Only an opening delimiter, because the
position in front of a closing one is where \\[forward-word] stops
at the end of the word inside.  Here, because this is the last
write of stickiness over the region, and both it and comint write
one list over the whole of it.

Comint makes both rear-nonsticky itself only while
`comint-use-prompt-regexp' is nil, and only over its own output,
so the sealing does not leave either to comint.  Silently,
because it is no edit of the operator's and nothing for `undo' to
reach."
  (when (< start end)
    (with-silent-modifications
      (let* ((front (get-text-property start 'front-sticky))
             (rear (get-text-property start 'rear-nonsticky))
             (stickiness
              (lambda (more)
                (list 'front-sticky
                      (if (eq front t) t (append more '(read-only) front))
                      'rear-nonsticky
                      (if (eq rear t)
                          t
                        (append more '(read-only font-lock-face) rear))))))
        (add-text-properties start end (funcall stickiness nil))
        (pcase-dolist (`(,from . ,to) (parley-transcript--openings start end))
          (add-text-properties from to (funcall stickiness '(invisible)))))
      (put-text-property start end 'read-only t))))

(defun parley-transcript--output (process string)
  "Insert STRING from PROCESS as `comint-output-filter' does, then seal it.
The process filter, and not a function on
`comint-output-filter-functions': comint puts its own
`front-sticky' over what it inserted after those have run, and
would take the sealing back out."
  (comint-output-filter process string)
  (let ((buffer (process-buffer process)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (parley-transcript--seal comint-last-output-start
                                 (process-mark process))))))


;;; Writing the tables

;; Why a table is a grid this file writes, with the agent's table kept
;; on an overlay over it, is Info node `(parley)Transcript'.

(defvar-local parley-transcript--aligned-width nil
  "The width this buffer's tables were last aligned to, nil for none.
`parley-transcript--realign-tables' runs on hooks that a resize or
a change of font is only one of the reasons for, and this is what
tells those from the rest.")

(defvar-local parley-transcript-table-functions nil
  "Functions called with the bounds of a table just rendered into the buffer.

Each is called with two arguments, START and END, the positions
the form written in place of a table's region now runs between,
in the transcript buffer and with that buffer current.  A render
deletes the region and inserts the form, so whatever was laid
over the text there goes with it -- an overlay collapses and a
text property leaves with its characters -- and this is where it
is laid again.

Called on a table's first render and on every render a change of
width writes, after the form is in and outside
`with-silent-modifications', so the modification hooks are bound
as they are anywhere else.  A render that writes nothing calls
nothing: the region then holds what it held.

Buffer local: add to it with the LOCAL argument of `add-hook',
from `parley-transcript-mode-hook'.")

(defun parley-transcript--width ()
  "Return the columns a table in this buffer has to fit in.

How many characters of `markdown-table-face', as this buffer
remaps it, fit in the body of a window showing the buffer, and in
the selected window's when none does -- which is what an
alignment computed before the buffer was ever displayed has to
stand on.

A rendered table is the buffer's text and not a window's, so a
buffer shown in two windows of different widths is aligned to
whichever of them changed last."
  (let ((window (or (get-buffer-window (current-buffer) t)
                    (selected-window))))
    (/ (window-body-width window t)
       (parley-transcript--table-char-width window))))

(defun parley-transcript--table-char-width (window)
  "Return the pixels a character of the table face takes in WINDOW.

The face is `markdown-table-face' merged over `default', both
through this buffer's `face-remapping-alist', which is how
redisplay realizes it: `window-font-width' given the face alone
merges it over the frame's `default' and so misses a remapped
`default' -- under `text-scale-set' 2 it answers 8 pixels where
the grid is drawn 11 wide, measured under Emacs 28.2.  A frame
with no fonts, a terminal's or batch Emacs's, answers nil from
`font-at' and has one width for every face."
  (let ((font (font-at 0 window (propertize
                                 " " 'face
                                 '(markdown-table-face default)))))
    (if (not font)
        (frame-char-width (window-frame window))
      (let* ((info (font-info font))
             (average (aref info 11)))
        (if (> average 0) average (aref info 10))))))

(defun parley-transcript--aligned (text width)
  "Return the grid parley writes for the table TEXT, laid out to fit WIDTH.

`parley-transcript--written' writes it, and writes every table:
one that fits WIDTH is the grid with no column narrowed and one
that does not is the same grid with its cells wrapped over as
many lines as they need.  A column no wrapping can narrow -- one
holding a piece longer than the room the rest of the grid leaves
it, a word or a wiki link a bar stands in -- keeps the table
wider than WIDTH, which is the honest outcome: a word broken
across two lines is one the operator cannot read back, and a link
broken across two is no longer a link at all.

Nil for everything `parley-transcript--written' refuses, which is
all that either is refused for: what the operator sees is then
the table as the agent wrote it.  None of those refusals is a
question of width, so a table that renders to nothing here
renders to nothing at any size of window."
  (let ((form (parley-transcript--written text width)))
    (when form
      (parley-transcript--table-faced form))))

(defun parley-transcript--table-faced (form)
  "Return FORM with `markdown-table-face' over everything the writer wrote.

The cells reach the writer carrying the faces markdown-mode
paints them with -- `markdown-table-face' over the whole of a
table line and the face of a construct over the construct -- so
what comes out of the writer with no face on it is the grid
itself: the bars, and the spaces a cell is padded out with.
Filling those in is what leaves a cell's own markup painted as
markdown-mode paints it.

The face is in `font-lock-face', which is the property every
other face this file writes ends up in --
`parley-transcript--fontified-properties' is where the render
pass maps it.  `face' is what global font lock strips in this
buffer: `font-lock-defaults' is `(nil t)' in a comint buffer, so
font lock turns on there with no keywords and unfontifying is the
only thing left for it to do."
  (let ((position 0)
        (end (length form)))
    (while (< position end)
      (let ((next (next-single-property-change position 'font-lock-face
                                               form end)))
        (unless (get-text-property position 'font-lock-face form)
          (put-text-property position next 'font-lock-face
                             'markdown-table-face form))
        (setq position next))))
  form)

(defun parley-transcript--delimiter-row-p (line)
  "Non-nil if LINE is a delimiter row, the one under a table's header.

It opens with a bar and a dash or a colon, blanks allowed either
side of the bar, and holds nothing but bars, dashes, colons and
blanks.  The blank after the bar is the case to get right:
`| --- | --- |' is a delimiter row, and a predicate reading only
the character after the bar takes it for a row of data."
  (string-match-p "\\`[ \t]*|[ \t]*[-:][-:| \t]*\\'" line))

(defun parley-transcript--written (text width)
  "Return the table TEXT written out as a grid of WIDTH columns, nil for no table.

The grid is written from the cells, and from them alone: the
widths are decided here and the padding follows from them, so
there is nothing for a second parse to read back but what has
just been written.  A table that fits WIDTH is this grid with no
column narrowed and a table that does not is this grid with its
cells wrapped, which is one writer and one layout for both.

The body is the rows under the delimiter row, and when any of them
wraps over more than two lines at WIDTH every two of them are
ruled apart, the short ones too; when none does, none are.  The
header rule under the delimiter row is `╞═╪═╡' either way.

It happens in `parley-transcript--fontify-buffer' because that is
where the cells can be read with what markdown-mode marked on
them still there -- `parley-transcript--cell-properties' is what
they come away with -- and because `parley-transcript--string-width'
reads `buffer-invisibility-spec' to know what is hidden -- the spec
that names `markdown-markup' is that buffer's, put there by
`markdown-toggle-markup-hiding'.

Nil if TEXT is not a table, which is markdown-mode's own
question.  Nil as well for a table of nothing but delimiter rows,
which has nothing in it to line up: the widths come from the
cells, a delimiter row carries none, and a grid of no columns is
a row of two bars.  Whether a row is a delimiter row is
`parley-transcript--delimiter-row-p' both times, so the table
refused for holding nothing else is the table every row would be
sorted out of.

A cell may hold a bar that is no column boundary -- one escaped
with a backslash, and the one inside a wiki link, both of which
`parley-transcript--table-cells' reads over.  It reaches the
buffer as the agent wrote it, inside its cell, because the
boundaries are drawn where the writer knows they are and nothing
scans a cell for a bar.  `parley-transcript--cell-words' is what
hands the wrap such a link whole rather than as words it may
break apart."
  (with-current-buffer (parley-transcript--fontify-buffer)
    (erase-buffer)
    (insert text)
    (font-lock-ensure)
    (goto-char (point-min))
    (when (and (markdown-table-at-point-p)
               (not (seq-every-p #'parley-transcript--delimiter-row-p
                                 (split-string text "\n"))))
      (let* ((lines (split-string (parley-transcript--fontified-string
                                   parley-transcript--cell-properties)
                                  "\n"))
             (rows (mapcar (lambda (line)
                             (unless (parley-transcript--delimiter-row-p line)
                               (parley-transcript--table-cells line)))
                           lines))
             (widths (parley-transcript--column-widths (remq nil rows) width))
             (marks (markdown-table-colfmt
                     (seq-find #'parley-transcript--delimiter-row-p lines)))
             (drawn (mapcar (lambda (row)
                              (and row (parley-transcript--wrapped-row
                                        row widths marks)))
                            rows))
             (ruled (seq-some (lambda (row)
                                (and row (< 2 (length (split-string
                                                       row "\n")))))
                              (cdr (memq nil drawn))))
             (header-rule (parley-transcript--table-rule
                           widths "╞" "╪" "╡" ?═))
             (row-rule (parley-transcript--table-rule widths "├" "┼" "┤"))
             (under-header nil)
             (after-body-row nil)
             (grid (list (parley-transcript--table-rule
                          widths "┌" "┬" "┐"))))
        (dolist (row drawn)
          (cond ((null row)
                 (push header-rule grid)
                 (setq under-header t))
                (t
                 (when (and ruled after-body-row)
                   (push row-rule grid))
                 (push row grid)))
          (setq after-body-row (and row under-header)))
        (push (parley-transcript--table-rule widths "└" "┴" "┘") grid)
        (string-join (nreverse grid) "\n")))))

(defun parley-transcript--table-cells (line)
  "Return the cells LINE holds, each carrying the properties LINE carries.

LINE is split at every bar but three: the one it opens with, one
escaped with a backslash, and one inside a wiki link --
`[[target|link words]]' is one cell and not two, and
`parley-transcript--wiki-links' is where such a link stands.  The
blanks either side of a cell go with the bar.

A last cell no bar closes is a cell like any other.  The bar at
the end of a row is optional and an agent writing a table by hand
leaves it off, and a cell lost on the way into the grid is a cell
the operator cannot read at all.

A cell is a substring of LINE, so what the fontification marked
is on it, taken from the cell's own place in the row."
  (let ((links (parley-transcript--wiki-links line))
        (cells nil)
        (from 0)
        (at 0))
    (while (string-match "|" line at)
      (let ((bar (match-beginning 0)))
        (setq at (1+ bar))
        (unless (or (and (> bar 0) (eq (aref line (1- bar)) ?\\))
                    (seq-some (lambda (link) (< (car link) bar (cdr link)))
                              links))
          (let ((cell (string-trim (substring line from bar))))
            (unless (and (= from 0) (string-empty-p cell))
              (push cell cells)))
          (setq from at))))
    (let ((cell (string-trim (substring line from))))
      (unless (string-empty-p cell)
        (push cell cells)))
    (nreverse cells)))

(defun parley-transcript--wiki-links (text)
  "Return where each wiki link in TEXT holding a bar stands, as (START . END).

The bar is what says where the target ends and the words begin,
and it is no column boundary while the link is whole.  None while
`markdown-enable-wiki-links' is off, which is markdown-mode's own
switch: with links off that bar is a boundary, what stands either
side of it is a cell of its own, and no link holds it."
  (let ((links nil)
        (from 0))
    (while (and markdown-enable-wiki-links
                (string-match markdown-regex-wiki-link text from))
      (setq from (match-end 1))
      (when (match-beginning 4)
        (push (cons (match-beginning 1) (match-end 1)) links)))
    links))

(defun parley-transcript--cell-words (text)
  "Return the pieces of TEXT a wrap may put on lines of their own.

The words, except that a wiki link holding a bar is one piece
however many spaces stand inside it.  That bar is not a column
boundary -- `parley-transcript--table-cells' reads over it, so
`[[target|link words]]' is one cell and not two, and every
boundary in the grid is a `│' the writer drew -- so it stands in
the cell the agent put it in and the operator reads it there.
What a break costs is the link: `[[target|link' on a line of its
own is that construct left open, and nothing reading the form
back has a link there any more.

The links held together are `parley-transcript--wiki-links', the
ones the cell reader reads over, so there is none while
`markdown-enable-wiki-links' is off: that bar is then a boundary
and there is nothing here to hold together.

A link carrying no bar is broken like any other run of words,
because it is the bar that says where the target ends and the
words begin.  A piece held together is a piece the column it
stands in cannot be narrowed past, which is width the table pays
for."
  (let ((links (parley-transcript--wiki-links text))
        (words nil)
        (cut 0)
        (at 0))
    (while (string-match "[ \t]+" text at)
      (let ((beginning (match-beginning 0))
            (end (match-end 0)))
        (setq at end)
        (unless (seq-some (lambda (link)
                            (and (< (car link) beginning) (< end (cdr link))))
                          links)
          (when (< cut beginning)
            (push (substring text cut beginning) words))
          (setq cut end))))
    (when (< cut (length text))
      (push (substring text cut) words))
    (nreverse words)))

(defun parley-transcript--string-width (text)
  "Return the columns TEXT takes on screen, a hidden character taking none.

A character is hidden when `invisible-p' says the `invisible'
property on it is one `buffer-invisibility-spec' hides.  The spec
is the current buffer's, and the fontify buffer's is the one
`markdown-toggle-markup-hiding' put `markdown-markup' into, so
this answers as the operator reads only when it is asked there.
What is left is `string-width', which counts a CJK character as
the two columns it takes."
  (let ((shown nil)
        (at 0)
        (end (length text)))
    (while (< at end)
      (let ((next (next-single-property-change at 'invisible text end)))
        (unless (invisible-p (get-text-property at 'invisible text))
          (push (substring-no-properties text at next) shown))
        (setq at next)))
    (string-width (apply #'concat (nreverse shown)))))

(defun parley-transcript--column-widths (rows width)
  "Return the width each column of ROWS is wrapped to, to fit WIDTH in all.

What a column wants is its widest cell.  What it gets is that,
narrowed a column at a time and the widest of them first -- so
the cell of prose gives before the cells of one word each do --
until the grid fits WIDTH.

A column is never narrowed past the longest piece standing in it,
which is a word or a whole wiki link -- what
`parley-transcript--cell-words' returns.  That floor is not what
keeps a piece whole, which `parley-transcript--wrapped-cell' does
whatever width it is handed; it is what stops the columns beside
an incompressible one being packed tighter than the table they
share will ever be, and it is why a table holding a piece longer
than the window settles wider than WIDTH rather than at it.

A grid of N columns spends 3N+1 of WIDTH on what is not a cell: a
bar between two columns and one at each end, and a space on each
side of every cell.

Every width is `parley-transcript--string-width', which is what
the rendering shows -- a character hidden by `invisible
markdown-markup' costs no column, so a cell of `**bold**' asks
its column for the four the operator reads and not the eight the
agent typed."
  (let* ((columns (apply #'max 0 (mapcar #'length rows)))
         (widths (make-vector columns 1))
         (floors (make-vector columns 1))
         (room (- width (1+ (* 3 columns)))))
    (dolist (row rows)
      (dotimes (column columns)
        (let ((cell (or (nth column row) "")))
          (aset widths column
                (max (aref widths column)
                     (parley-transcript--string-width cell)))
          (dolist (word (parley-transcript--cell-words cell))
            (aset floors column
                  (max (aref floors column)
                       (parley-transcript--string-width word)))))))
    (while (and (> (seq-reduce #'+ widths 0) room)
                (let ((widest nil))
                  (dotimes (column columns)
                    (when (and (> (aref widths column) (aref floors column))
                               (or (null widest)
                                   (> (aref widths column)
                                      (aref widths widest))))
                      (setq widest column)))
                  (when widest
                    (aset widths widest (1- (aref widths widest)))
                    t))))
    (append widths nil)))

(defun parley-transcript--wrapped-cell (text width)
  "Return the pieces of TEXT packed into lines of at most WIDTH columns.

A piece is what `parley-transcript--cell-words' returns: a word,
and a wiki link holding a bar however many words stand in it.

Whole pieces only: one that will not fit starts the next line
rather than being broken across two, and one wider than WIDTH
stands alone and over the end of it.  Breaking one is the thing
wrapping a table may not do -- what a broken word costs the
operator is the word and what a broken link costs him is the
link, where a table over the edge of the window costs him only
the grid, which he can still read back.

`parley-transcript--column-widths' is what keeps a table from
asking for that overflow at all, by never narrowing a column past
the longest piece standing in it.  The two together are why a
table holding a piece longer than the window comes out wider than
the window and not with a word broken in half.

A cell with nothing in it is one empty line, because a row is as
tall as its tallest cell and every cell of it has to reach the
foot of the row.

A cell already inside WIDTH is one line and is that cell, which
is not the same as packing it: packing puts one space between two
pieces, and a cell the agent wrote two spaces into is a cell he
can have them back in when nothing has to be moved to fit.  It is
the cheaper answer as well, and every cell of a table that fits
the window is one of them."
  (if (<= (parley-transcript--string-width text) width)
      (list text)
    (let ((lines nil)
          (line ""))
      (dolist (word (parley-transcript--cell-words text))
        (setq line (cond ((equal line "") word)
                         ((<= (+ (parley-transcript--string-width line) 1
                                 (parley-transcript--string-width word))
                              width)
                          (concat line " " word))
                         (t (push line lines) word))))
      (nreverse (cons line lines)))))

(defun parley-transcript--wrapped-row (cells widths marks)
  "Return the lines CELLS wrapped to WIDTHS takes up, as one string.

As many lines as the cell that took the most of them, and each of
them a whole row of boundaries: a cell with nothing left to show
on a line stands empty there rather than the line stopping short,
so every line of a row carries the boundaries the table has.

A boundary is `│', at each end of the line as well as between two
cells, and it takes the one column the bar it stands for took.
A bar the operator reads in the grid is therefore one a cell
holds -- the one inside `[[target|link words]]' among them --
because the writer puts none anywhere else.

MARKS is what `markdown-table-colfmt' read off the delimiter row,
one for each column, and says which side of a cell its padding
goes on."
  (let* ((wrapped (seq-map-indexed
                   (lambda (cell column)
                     (parley-transcript--wrapped-cell cell (nth column widths)))
                   cells))
         (height (apply #'max 1 (mapcar #'length wrapped))))
    (mapconcat
     (lambda (line)
       (concat "│"
               (mapconcat (lambda (column)
                            (parley-transcript--padded
                             (or (nth line (nth column wrapped)) "")
                             (nth column widths)
                             (nth column marks)))
                          (number-sequence 0 (1- (length widths)))
                          "│")
               "│"))
     (number-sequence 0 (1- height))
     "\n")))

(defun parley-transcript--table-rule (widths left junction right &optional line)
  "Return the rule across WIDTHS that LEFT, JUNCTION, RIGHT and LINE draw.

LINE is the character a rule runs in, `─' unless another is given.
Four rules are drawn from this and they differ in nothing else:
`┌┬┐' over the head of a grid, `╞╪╡' in `═' between its header
and its body, `├┼┤' between two rows of a body that is ruled, and
`└┴┘' under its foot.  JUNCTION stands where a boundary stands,
because the stretch it divides is a column's width and the space
either side of a cell -- which is what a row spends there too.

The row between the header and the body is drawn and not written:
the `:---:' of the delimiter row the agent typed says how a
column is aligned, which is not something anyone reads off a
drawn table, and `parley-transcript--padded' is what says it in
the grid instead.  So no dash and no colon of that row reaches
the buffer.

Every character here takes the one column the character it stands
for took, so a rule is exactly as wide as a row of the grid."
  (concat left
          (mapconcat (lambda (width) (make-string (+ 2 width) (or line ?─)))
                     widths junction)
          right))

(defconst parley-transcript--drawn-characters "│─┌┬┐├┼┤└┴┘═╞╪╡"
  "Every character the writer draws a grid in.")

(defun parley-transcript--drawn-width-table ()
  "Return `char-width-table' with every drawn character one column wide.

A CJK language environment makes box-drawing characters two
columns wide while `|' and `-' stay one: measured on Emacs 28.2
under Japanese, `│' is 2 and a rule of two one-column cells is 18
columns over a row of 12.  The same measurement has `═╞╪╡' at one
column already, and they are in the table all the same, because
one column is what the grid needs of them and not what an
environment happens to answer.  This table takes the drawn
characters back to the one column each character it stands for
took and leaves every other width to the table it is a child of,
so a CJK character in a cell is still the two columns it is.

The parent is the default value of `char-width-table' when this
is called, and never a buffer's own, which would be a table of
this function's.  `set-language-environment' installs a table of
its own rather than editing the one it finds, so a transcript
buffer set up before a switch keeps the widths of the environment
it was set up under."
  ;; ponytail: a transcript buffer's parent is captured once; watch
  ;; `char-width-table' if a mid-session environment switch matters.
  (let ((table (make-char-table nil)))
    (set-char-table-parent table (default-value 'char-width-table))
    (dolist (character (string-to-list parley-transcript--drawn-characters))
      (aset table character 1))
    table))

(defun parley-transcript--padded (text width mark)
  "Return TEXT as a cell of WIDTH columns, padded as MARK says, a space each side.

MARK is this column's entry in what `markdown-table-colfmt' read
off the delimiter row: `r' puts the padding in front of TEXT and
`c' splits it either side, the odd column going behind.  Anything
else puts it behind, which is where a column nobody marked wants
it.

`parley-transcript--string-width' and not `length', because a
cell of CJK text takes two columns to the character and a
character hidden by `invisible markdown-markup' takes none -- a
grid padded by the character lines up under neither."
  (let ((pad (max 0 (- width (parley-transcript--string-width text)))))
    (pcase mark
      ('r (concat " " (make-string pad ?\s) text " "))
      ('c (let ((left (/ pad 2)))
            (concat " " (make-string left ?\s) text
                    (make-string (- pad left) ?\s) " ")))
      (_ (concat " " text (make-string pad ?\s) " ")))))

(defun parley-transcript--render-table (overlay width)
  "Write the table OVERLAY carries into its region, rendered to WIDTH columns.

Rendered from the table the agent wrote, which OVERLAY carries in
`parley-table'.  What the region holds is a grid this file wrote,
and reading the cells back out of one would render the last
render rather than the table: a row wrapped over three lines
would come back as three rows of a table nobody wrote.

Only while the region still holds the text written there, which
is what `parley-table-form' carries.  `comint-truncate-buffer'
takes the top of the conversation away, and a region that no
longer holds what parley put in it is not parley's to write over
-- what is left of a table cut in half stands as it stands.  The
overlay is dropped then, and nothing puts it back.

Dropped as well when the table renders to nothing, which
`parley-transcript--aligned' answers at every width alike: there
is no width to come back for.

The region is written over unless it already holds this form with
its properties.  A form is never the table it was rendered from,
whatever the agent lined up himself: the grid is drawn and the
table is his bars and his dashes, so the first render of one
always writes.

`equal-including-properties' compares two property values with
`eq', and a face markdown-mode painted a cell with is a fresh
list every fontification, so two computations of one form do not
agree under it either: what a width that changes the window
without changing the grid costs is the write, and not the render,
which has happened by then either way."
  (let ((form (and (equal (buffer-substring-no-properties (overlay-start overlay)
                                                          (overlay-end overlay))
                          (overlay-get overlay 'parley-table-form))
                   (parley-transcript--aligned
                    (overlay-get overlay 'parley-table) width))))
    (cond ((null form) (delete-overlay overlay))
          ((not (equal-including-properties
                 form (overlay-get overlay 'parley-table-form)))
           (parley-transcript--replace-table overlay form)))))

(defun parley-transcript--replace-table (overlay form)
  "Put FORM in the buffer in place of OVERLAY's region, and record it on OVERLAY.

A render is not an edit the operator made and not one he may
undo, which is the whole of what `with-silent-modifications'
says here: it binds `buffer-undo-list' away, so what `undo'
reaches past a table rendered again is his own last change, and
it binds the modification hooks away with it, so nothing takes a
render for text that has to be fontified again.

Point is put back where it stood, which comint reads back off the
buffer once its output filters have run -- it is the operator's,
and a filter that moved it has moved his.  Point outside the
table is a marker that follows the replacement; point inside one
is put the distance into the form that it stood into what was
there, and `save-excursion' alone would not do it -- a marker in
what a deletion takes survives at the boundary of it, which here
is the head of the table.  The distance is the most a grid laid
out again can promise, and the form it is measured into is as far
as it goes: a table point stood in is a table it stays in.

The process mark is a marker past the end of this region, because
a table ends before the newline that closes the block around it,
and it follows the replacement as the overlay over every other
table does.  The overlay over this one is moved by hand: the
deletion leaves it empty and it takes in nothing inserted at
either end, which is what keeps the text around a table out of
it.

`parley-transcript-table-functions' runs last, once the overlay
covers the form, and outside `with-silent-modifications': what is
on it decorates the text as any other caller would, and nothing
else can see that a render took the decoration away."
  (let* ((start (overlay-start overlay))
         (end (overlay-end overlay))
         (into (and (<= start (point) end) (- (point) start))))
    (with-silent-modifications
      (save-excursion
        (delete-region start end)
        (goto-char start)
        (insert form)
        (parley-transcript--seal start (point))))
    (when into
      (goto-char (+ start (min into (length form)))))
    (move-overlay overlay start (+ start (length form)))
    (overlay-put overlay 'parley-table-form form)
    (run-hook-with-args 'parley-transcript-table-functions
                        start (+ start (length form)))))

(defun parley-transcript--align-output (_string)
  "Lay an overlay over each table the last render pass produced, and render it.

On `comint-output-filter-functions', for the reason
`parley-transcript--index-output' is: the render pass ran before
the insertion and could only say how far into its string each
table was, and comint has just inserted that string at
`comint-last-output-start'.

Every overlay is laid before any table is rendered, because a
render replaces buffer text and moves everything after it -- an
overlay follows that move and an offset into the inserted string
does not.

What stands in the region as an overlay is laid is the table
itself, so it goes on the overlay as both the table a render is
computed from and the form standing there -- which is what leaves
a table the agent had already aligned untouched.

The overlay takes in neither what is inserted at its start nor
what is inserted at its end, because a table's own text is all it
stands for.

STRING is what the hook is called with and is not looked at: what
arrived is already in the buffer."
  (when parley-transcript--pending-tables
    (let ((width (parley-transcript--width))
          (overlays nil))
      (dolist (table parley-transcript--pending-tables)
        (let* ((overlay (make-overlay (+ comint-last-output-start (car table))
                                      (+ comint-last-output-start (cdr table))
                                      nil t))
               (text (buffer-substring-no-properties (overlay-start overlay)
                                                     (overlay-end overlay))))
          (overlay-put overlay 'parley-table text)
          (overlay-put overlay 'parley-table-form text)
          (push overlay overlays)))
      (dolist (overlay overlays)
        (parley-transcript--render-table overlay width)))
    (setq parley-transcript--pending-tables nil)))

(defun parley-transcript--realign-tables ()
  "Render this buffer's tables again for the width of the window showing it.

On `window-configuration-change-hook', whose buffer-local value
Emacs runs for each window showing the buffer once that window
has changed its body size -- with the window selected, so the
width read here is that window's.

On `buffer-face-mode-hook' and `text-scale-mode-hook' as well,
with the buffer current: a change of font changes the width
without changing any window.

It runs on a window being added, deleted or given another buffer
as well, and the tables are rendered again on none of those: the
form follows from the table the overlay carries and the width
alone, so nothing but a width that has changed can change it."
  (let ((width (parley-transcript--width)))
    (unless (eq width parley-transcript--aligned-width)
      (setq parley-transcript--aligned-width width)
      (dolist (overlay (overlays-in (point-min) (point-max)))
        (when (overlay-get overlay 'parley-table)
          (parley-transcript--render-table overlay width))))))


;;; The imenu index

;; Why the index is recorded as messages are inserted, and never
;; parsed back out of the buffer, is Info node `(parley)Transcript'.

(defvar-local parley-transcript--index nil
  "The prompts in this buffer as (LABEL START END), newest first.
START is where the prompt begins, and is what the imenu entry
made of this points at.  END is the end of the line START is on,
which is the line LABEL names: it is there to say whether that
line is still in the buffer, because deleting it is what brings
the two markers together and nothing else does.")

;; Permanent, because a prompt is indexed only as it renders, and the
;; pipe does not deliver it again over a reentered major mode: a cleared
;; index would list only the prompts that came after the reentry.
(put 'parley-transcript--index 'permanent-local t)

(defun parley-transcript--index-truncate (string limit)
  "Return STRING cut to LIMIT, in characters as well as in columns.

`truncate-string-to-width' counts the columns a string displays
in, and `imenu--truncate-items' cuts with `substring', which
counts characters -- and a combining mark is a character that
displays in no column at all.  A label cut to the limit in
columns is therefore not always inside it in characters, and
imenu would cut what is over a second time, taking the end off a
label this file had already made as long as it may be.

Cutting both ways leaves imenu nothing to cut: the columns first,
which is what puts the ellipsis on the end, and the characters
after."
  (let ((short (truncate-string-to-width string limit nil nil t)))
    (if (> (length short) limit) (substring short 0 limit) short)))

(defun parley-transcript--index-label (text)
  "Return the imenu label for the prompt TEXT, nil if it has nothing to say.

The first line of the prompt that says anything, which is what
the operator will look for; how many messages ago it was is no
help to him.  The
prompt is trimmed first and its first line taken after that, so
that the line this names is the line the entry points at --
`parley-transcript--speech' trims it the same way before quoting
it, and the two would otherwise disagree about where a prompt
that opened with a blank line begins.  A prompt that says nothing
at all has no label, and so gets no entry.

Truncated to `imenu-max-item-length', imenu's own variable for
this length and the reason there is not a second one here.  Doing
it here is what puts an ellipsis on the end, where
`imenu--truncate-items' cuts with `substring' -- and it leaves
that function nothing left to do."
  (let ((line (car (split-string (string-trim text) "\n"))))
    (cond ((string= line "") nil)
          ((numberp imenu-max-item-length)
           (parley-transcript--index-truncate line imenu-max-item-length))
          (t line))))

(defun parley-transcript--index-numbered (label n)
  "Return LABEL with `<N>' on the end, short enough for imenu to keep whole.

`imenu--truncate-items' cuts a label to `imenu-max-item-length'
with `substring', and it does so after
`imenu-create-index-function' has returned -- so a suffix hung
off a label already that long would be cut straight back off, and
the two entries it is there to tell apart would be under one name
again.  The label gives up the characters the suffix needs
instead, counted the way imenu counts them -- which is what
`parley-transcript--index-truncate' is for.  What comes back is
inside the limit already, so imenu leaves it alone.

All of them, when the suffix needs the whole of the limit: a
label that kept so much as its first character there would lose
the suffix in exchange, which is the one part of the name that
tells the two entries apart.  The number alone is what is left,
and it is still a name no other entry has.

A limit narrower than the number itself is where that stops, and
it is a limit too short to name anything by: the suffix is
returned whole, `imenu--truncate-items' cuts the number, and two
prompts numbered far enough apart can come back under one name
again -- at a limit of 3, `<100>' is cut to `<10' and lands on
the tenth.  Cutting it here instead would hand the entry a number
that is not its own, which is no better and no longer a number."
  (let* ((suffix (format "<%d>" n))
         (room (and (numberp imenu-max-item-length)
                    (- imenu-max-item-length (length suffix)))))
    (concat (cond ((null room) label)
                  ((<= room 0) "")
                  (t (parley-transcript--index-truncate label room)))
            suffix)))

(defun parley-transcript--index-prompt (text position)
  "Record the prompt TEXT, whose quote begins at POSITION, in the imenu index.

POSITION is the first character of the quote and not the blank
line the block around it opens with, because the line POSITION is
on is the line the label names.  `parley-transcript--quote' trims
the prompt before quoting it, so those are the same line whatever
the prompt opened with.

Positions are kept as markers and not as the numbers they are
now, because this buffer is deleted from as well as appended to
-- the tool run line at the end is taken back out whenever its
run grows, and `comint-truncate-buffer' takes the top away.  An entry
has to go on pointing at its prompt through all of that, or say
that its prompt is gone."
  (let ((label (parley-transcript--index-label text)))
    (when label
      (save-excursion
        (goto-char position)
        (push (list label (point-marker) (copy-marker (line-end-position)))
              parley-transcript--index)))))

(defun parley-transcript--index-output (_string)
  "Place the prompts the last render pass produced in the imenu index.

On `comint-output-filter-functions', which is the first moment
the text exists: `parley-transcript--filter' ran before the
insertion and could only say how far into its string each prompt
was, and comint has just inserted that string at
`comint-last-output-start'.

Ahead of `parley-transcript--align-output' on that hook, because
writing a table aligned moves every prompt after it away from the
offset it arrived at.  A prompt placed first is a marker by then,
and the marker follows the move."
  (dolist (prompt (nreverse parley-transcript--pending))
    (parley-transcript--index-prompt
     (car prompt) (+ comint-last-output-start (cdr prompt))))
  (setq parley-transcript--pending nil))

(defun parley-transcript--imenu-index ()
  "Return this buffer's prompts as an imenu index, in buffer order.

The buffer's `imenu-create-index-function', and it parses
nothing: every entry was recorded as its prompt was inserted, so
all this does is hand over what is already there.

All but the prompts that have since been deleted, which is the
one thing the recording cannot know.  `comint-truncate-buffer' is
how a comint buffer is kept from growing without end and it
deletes from the top, as does an operator killing a stretch of
conversation he is done with.  A marker in what went does not die
with it -- it survives at the boundary of the deletion, where it
points at whatever text is there now -- so an entry is dropped
once its two markers have met, which is to say once the line its
label names has been deleted out from between them.  Dropping it
from the list is also what lets those two markers go.

Two prompts whose first line is the same have one label, and
`imenu' resolves what the operator picked back to an entry with
`assoc' -- so the second of them would be in the index, would be
offered once, and would answer with the first.  A label an entry
here already carries therefore gets `<2>' on the end and the one
after that `<3>', the way Emacs tells two buffers of one name
apart.  The number is read off the entries already placed here,
because those are what the operator is choosing between: how many
messages came before a prompt is no more help in telling two of
them apart than it was in naming one.

One pass over the prompts in buffer order, which is also all
`generate-new-buffer-name' takes: a prompt whose own first line
is `foo<2>' collides with the `foo<2>' an earlier duplicate of
`foo' was handed, and is renamed `foo<2><2>' as a buffer of that
name would be."
  (setq parley-transcript--index
        (seq-filter (lambda (entry) (< (nth 1 entry) (nth 2 entry)))
                    parley-transcript--index))
  ;; Two tables and not a walk over the list being built, because
  ;; this runs on every `M-x imenu' -- `imenu-auto-rescan' is on in
  ;; this buffer -- and the conversation it is here for is the one
  ;; with hundreds of prompts in it.  `names' answers what `assoc'
  ;; over that list would, without the walk per prompt that would
  ;; make the pass quadratic in the prompts.  `counts' holds the number the
  ;; last prompt of a label took, so the next of them builds one
  ;; candidate instead of every candidate from 2 up, which is
  ;; quadratic again in the prompts under one label.
  (let ((index nil)
        (names (make-hash-table :test 'equal))
        (counts (make-hash-table :test 'equal)))
    (dolist (entry (reverse parley-transcript--index) (nreverse index))
      (let ((label (car entry))
            (n (gethash (car entry) counts 1)))
        (while (gethash label names)
          (setq n (1+ n))
          (setq label (parley-transcript--index-numbered (car entry) n)))
        (puthash (car entry) n counts)
        (puthash label t names)
        (push (cons label (nth 1 entry)) index)))))

(defun parley-transcript-next-prompt (n)
  "Move point to the start of the Nth prompt after it.
With N negative, move to the start of the -Nth prompt before it.
Past the last prompt is the end of the buffer, where the next one
is typed.  Asked for more prompts before point than there are, it
goes back as far as they reach, and with none before point it
stays where it is.  That is how `comint-next-prompt' counts.

A prompt is an entry of the imenu index, and it starts where that
entry points, so every prompt is a stop whichever way it reached
the buffer and nothing else is.  `comint-next-prompt' stops where
the `field' property turns nil, and in this buffer that is rarely
a prompt: a prompt the transcript delivered is `field output'
like everything around it, while a prompt typed here and a table
written again at a new width carry no `field' at all.  An entry
whose line has been deleted is dropped by the index, and so is
not a stop either.

`parley-transcript-mode-map' remaps `comint-next-prompt' to this,
so it is what that command's key and menu item run here."
  (interactive "^p")
  (let* ((here (point))
         (starts (mapcar #'cdr (parley-transcript--imenu-index)))
         (before (nreverse (seq-filter (lambda (start) (< start here)) starts)))
         (after (seq-filter (lambda (start) (> start here)) starts)))
    (cond ((> n 0) (goto-char (or (nth (1- n) after) (point-max))))
          ((and (< n 0) before)
           (goto-char (or (nth (- -1 n) before) (car (last before))))))))

(defun parley-transcript-previous-prompt (n)
  "Move point to the start of the Nth prompt before it.
With N negative, move to the start of the -Nth prompt after it.
This is `parley-transcript-next-prompt' the other way, and what it
says about where a prompt starts and about running out of prompts
holds here too.

`parley-transcript-mode-map' remaps `comint-previous-prompt' to
this, so it is what that command's key and menu item run here."
  (interactive "^p")
  (parley-transcript-next-prompt (- n)))

;;; The buffer

(define-derived-mode parley-transcript-mode comint-mode "Parley"
  "Major mode for the transcript of a Claude Code or Codex session.

The process writes one projected JSON object per message and
`parley-transcript--filter' renders each into the buffer text
that stands for it, so what the buffer holds is the conversation
and never the objects."
  ;; `ansi-color-process-output' is in the default value of
  ;; `comint-output-filter-functions' as of Emacs 28, and `jq -M'
  ;; leaves it nothing to find: not one escape byte reaches the
  ;; buffer.  Scanning the whole history for them anyway spends
  ;; Emacs's one thread on a search that cannot succeed, and not
  ;; spending it is the whole reason jq is in this pipeline.
  (setq-local comint-output-filter-functions
              (remq 'ansi-color-process-output comint-output-filter-functions))
  ;; The markup markdown-mode marked `invisible markdown-markup' is
  ;; hidden by the reading buffer's spec and not by the property, and
  ;; the default spec of t would hide it without this -- but it is one
  ;; `add-to-invisibility-spec' from anywhere else away from being a
  ;; list this value is not in.
  (add-to-invisibility-spec 'markdown-markup)
  ;; A preoutput filter, so the objects are turned into conversation on
  ;; the way in rather than inserted and rewritten in place.
  (add-hook 'comint-preoutput-filter-functions #'parley-transcript--filter
            nil t)
  ;; The pipeline reads a file and nothing else, so its stdin is not a
  ;; way to reach the session.  What the operator submits goes to the
  ;; session's tmux pane instead, which is the door that does reach it.
  (setq-local comint-input-sender #'parley-transcript--send-input)
  ;; What RET on a past turn sends.  comint's default reads the `field'
  ;; property, which stands for something else in this buffer.
  (setq-local comint-get-old-input #'parley-transcript--old-input)
  (setq-local imenu-create-index-function #'parley-transcript--imenu-index)
  ;; imenu remembers the index it built for a buffer and, left at its
  ;; default, never builds it again; switched on, it gives up again
  ;; above `imenu-auto-rescan-maxout'.  Both guards are there to keep
  ;; imenu from re-parsing a large buffer, and there is nothing here to
  ;; parse -- the index is recorded as the conversation arrives and the
  ;; function above only hands it over.  A transcript grows for as long
  ;; as its session runs and a long one renders past that limit, so
  ;; the operator would be reading a conversation whose index stopped
  ;; at the message he opened it on.
  (setq-local imenu-auto-rescan t)
  (setq-local imenu-auto-rescan-maxout most-positive-fixnum)
  ;; After `comint-output-filter-functions' has been given its local
  ;; value above, and not before: `add-hook' would otherwise create
  ;; that binding itself, with the t in it that runs the global value
  ;; as well -- and the global value is where
  ;; `ansi-color-process-output' is, which this mode has just taken
  ;; pains to drop.
  ;;
  ;; Where the tables the render pass found are is known here and not
  ;; afterwards, for the reason the index is.
  (add-hook 'comint-output-filter-functions
            #'parley-transcript--align-output nil t)
  ;; Added after the tables so that it runs before them, `add-hook'
  ;; putting a function at the front of the hook.
  (add-hook 'comint-output-filter-functions
            #'parley-transcript--index-output nil t)
  ;; The grid a table is written to is what fits the window, so it is
  ;; written again when the window changes width.  Buffer locally,
  ;; which is what has Emacs run it for each window showing this
  ;; buffer with that window selected.
  (add-hook 'window-configuration-change-hook
            #'parley-transcript--realign-tables nil t)
  ;; A change of font changes how many characters of the table face
  ;; fit the same window, and changes no window.  Last in each hook,
  ;; so a function of the operator's that remaps `fixed-pitch' along
  ;; with the mode has done so before the width is read.
  (add-hook 'buffer-face-mode-hook
            #'parley-transcript--realign-tables 90 t)
  (add-hook 'text-scale-mode-hook
            #'parley-transcript--realign-tables 90 t)
  ;; The zone the operator types in starts at the process mark, and
  ;; comint has just moved that mark past what it inserted, so the
  ;; overlay that marks the zone is put back after every output.
  (add-hook 'comint-output-filter-functions
            #'parley-transcript--mark-input-zone nil t)
  ;; Nothing announces what the session is doing, so the buffer reads
  ;; its file on a tick of its own -- see the section that starts at
  ;; `parley-transcript--status-interval'.
  (parley-transcript--watch-status)
  (setq-local adaptive-fill-regexp "^[ \t]*\\(\\([-*+>#·•‣⁃◦✓○●✗›]\\|[0-9]+\\.\\)[ \t]+\\)")
  (visual-line-mode 1)
  (declare-function adaptive-wrap-prefix-mode "adaptive-wrap")
  (when (require 'adaptive-wrap nil t)
    (adaptive-wrap-prefix-mode 1))
  ;; The grid is drawn in box-drawing characters, which a CJK language
  ;; environment makes two columns wide.
  (setq-local char-width-table (parley-transcript--drawn-width-table))
  ;; An `:eval', so the line is built on every redisplay: which session
  ;; the buffer follows is fixed, and what it is doing is not.
  (setq-local header-line-format '(:eval (parley-transcript--header-line))))

;; comint has no variable for its prompt motion to go through, so its
;; two commands are remapped instead, which carries `C-c C-p', `C-c
;; C-n' and the In/Out menu over to the index along with them.
(define-key parley-transcript-mode-map [remap comint-previous-prompt]
            #'parley-transcript-previous-prompt)
(define-key parley-transcript-mode-map [remap comint-next-prompt]
            #'parley-transcript-next-prompt)

(defun parley-transcript--buffer-name (session)
  "Return the name of the buffer that follows SESSION.
The name carries the session's name and its tag.  The name
`claude agents' gives a session is not unique -- two in sibling
worktrees come back under one, and two live sessions can even
share a pane -- so what makes this name one session's own is
`parley-session-tag'."
  (format "*parley: %s %s*"
          (parley-session-name session)
          (parley-session-tag session)))

(defun parley-transcript--buffer (session)
  "Return the buffer to show SESSION in, creating it if there is none.
A buffer already there is the one `parley-session-buffer' finds,
which is the lookup a switcher row is marked by as well.

`generate-new-buffer' is what creates it: a session that has
ended leaves its buffer behind with its name still on it, and a
name taken by such a leftover is not a name this session can
have."
  (or (parley-session-buffer session)
      (generate-new-buffer (parley-transcript--buffer-name session))))

;;;###autoload
(defun parley-transcript (session)
  "Show the transcript of SESSION in the selected window.
SESSION is a record as `parley-sessions' returns them.
Interactively, one is read in the minibuffer with
`parley-read-session', which is the reader the switcher falls
back to when sallet is missing: the same rows, in the same order.

The buffer's process delivers the transcript from its first byte
and then follows the file, so nothing appended while the history
was arriving is missed.  It is stopped when the buffer is killed.

A buffer already following SESSION is shown as it stands, process
and history and all."
  (interactive (list (parley-read-session)))
  (let ((buffer (parley-transcript--buffer session)))
    (unless (comint-check-proc buffer)
      (with-current-buffer buffer
        (parley-transcript-mode)
        ;; The session's own working directory, so that what the
        ;; operator does in this buffer happens where the session he is
        ;; reading is working.  Only if it is still there: a worktree
        ;; can be removed out from under a session that is still
        ;; running, and a process cannot be started in a directory that
        ;; is gone -- which would leave the conversation unreadable
        ;; over a directory nothing here needs.
        (let ((cwd (plist-get session :cwd)))
          (when (and cwd (file-directory-p cwd))
            (setq default-directory (file-name-as-directory cwd))))
        ;; `sh' by name and not `shell-file-name', which is whatever
        ;; the operator's SHELL is: `shell-quote-argument' quotes for
        ;; POSIX sh, so a login shell with other quoting rules -- fish,
        ;; say -- would be handed a command quoted for a shell it is
        ;; not.
        ;;
        ;; A pipe, and bound here rather than inherited:
        ;; `comint-exec-1' calls `start-file-process' without binding
        ;; `process-connection-type', so whatever it happens to be is
        ;; what parley would get.
        ;;
        ;; Why a pipe and not a pty is Info node `(parley)Transcript'.
        (let ((process-connection-type nil))
          (make-comint-in-buffer
           (buffer-name) buffer "sh" nil "-c"
           (parley-transcript--command session)))
        ;; The pipeline has no state to lose, so there is nothing to
        ;; stop and ask the operator about.
        (set-process-query-on-exit-flag (get-buffer-process buffer) nil)
        (set-process-filter (get-buffer-process buffer)
                            #'parley-transcript--output)
        ;; Before anything has arrived, because a session whose
        ;; transcript is still empty renders nothing at all: no output
        ;; means no output filter, and the operator would be typing
        ;; into a buffer with nothing in it to type at.
        (parley-transcript--mark-input-zone)))
    ;; Outside the guard above, because a buffer already following this
    ;; session is following the record it was opened with, and what
    ;; `claude agents' says about a session goes stale.
    (with-current-buffer buffer (setq parley-buffer-session session))
    ;; The window the operator is already in, which is what every
    ;; caller of this asked for: go to this session.  `pop-to-buffer'
    ;; would hand the transcript to some other window and select that
    ;; one, taking over a window he was reading something else in.
    (switch-to-buffer buffer)))


;;; Following a session as it starts

;; Why a session a caller has just started is found by its pane is Info
;; node `(parley)Following'.

(defconst parley-transcript--follow-interval 1
  "Seconds between two looks for the session starting in a pane.
Each look runs `claude agents --json', and Emacs waits on it.")

(defconst parley-transcript--follow-timeout 30
  "Seconds a pane is looked at for a session before the wait gives up.")

;;;###autoload
(defun parley-transcript-follow-pane (pane)
  "Open the transcript of the session that starts in tmux pane PANE.
PANE is a pane id in the `%N' form, as a caller that has just
started Claude Code in that pane knows it.  The session's id is
no use to that caller: it exists only once the process has
started, and its transcript only once the session has been sent
a message.  Every process in the pane inherits TMUX_PANE, which
is what `parley-sessions' reads into a record's `:pane'.

Return nil at once, before the first look.  Every
`parley-transcript--follow-interval' seconds a timer calls
`parley-sessions' and looks for a record whose `:pane' is PANE,
and Emacs takes input between two looks.

The first such record is opened with `parley-transcript' in the
window that was selected when this was called, or in the selected
window if that one is gone, and the operator is left in whichever
window he is in.  `parley-transcript' follows a transcript that
does not exist yet, so the session is shown before it has said
anything.

After `parley-transcript--follow-timeout' seconds with no such
record, the wait stops, nothing is opened and a message names
PANE.  A pane whose command failed, or started something other
than Claude Code, never gets a session.  Nor is a session listed
while it is held at Claude Code's dialog asking whether to trust
its directory, so a wait on a pane showing that dialog runs out
as well."
  (run-with-timer parley-transcript--follow-interval nil
                  #'parley-transcript--follow-pane
                  pane (selected-window)
                  (+ (float-time) parley-transcript--follow-timeout))
  nil)

(defun parley-transcript--follow-pane (pane window deadline)
  "Open the session in tmux PANE in WINDOW, or look again in a moment.
DEADLINE is the `float-time' past which a look that finds no
session in PANE gives up, with a message naming PANE.  Each look
is one run of this from a timer, so Emacs takes input between two
of them, and a look schedules the next one only when it neither
opened a session nor gave up.

The sessions are looked at before the deadline is, so a look
Emacs ran late still opens a session it finds there: the bound is
on how long nothing is found, and the session found is the one
that was asked for."
  (let ((session (seq-find (lambda (session)
                             (equal (plist-get session :pane) pane))
                           (parley-sessions))))
    (cond
     (session
      (if (window-live-p window)
          (with-selected-window window (parley-transcript session))
        (parley-transcript session)))
     ((>= (float-time) deadline)
      (message "No Claude Code session started in tmux pane %s: not opening one"
               pane))
     (t
      (run-with-timer parley-transcript--follow-interval nil
                      #'parley-transcript--follow-pane
                      pane window deadline)))))


;;; The session's live status

;; Why the buffer reads its session's status itself, on a tick and not
;; a watch, is Info node `(parley)Discovery'.

(defconst parley-transcript--status-interval 1
  "Seconds between two reads of what the session is doing.
About a second, which is the rate a status is read at and well
under the time the operator would otherwise spend looking at a
stale one.")

(defvar-local parley-transcript-status 'unknown
  "What the session this buffer follows is doing, as of the last tick.
One of `working', `waiting', `idle' and `unknown' -- see
`parley-session-status', which is what puts it here.

This is the one place on the buffer the status is held, so
everything that draws it draws the same value and the file is
read once a tick however many of them there are.  `unknown' until
the first tick has run, which is what a buffer nothing is showing
stays at.")

;; Permanent for the reason `parley-buffer-session' is: what the
;; session is doing does not change because the major mode was entered
;; again over the buffer.  The animation in front of the prompt reads
;; this on a tick ten times as fast as the one that writes it, so a
;; reentry that cleared it would stop a working session's spinner
;; within a frame and leave it stopped until the next status tick put
;; the value back.
(put 'parley-transcript-status 'permanent-local t)

(defvar-local parley-transcript--status-timer nil
  "The timer reading this buffer's status, nil in a buffer with none.")

;; Permanent, and it has to be.  Reentering the major mode clears every
;; buffer-local binding that is not, and the timer this one names goes
;; on running with nothing left holding it: it is not the buffer's to
;; cancel any more, and killing the buffer would stop only whichever
;; timer was started last.
(put 'parley-transcript--status-timer 'permanent-local t)

(defun parley-transcript--read-status (buffer)
  "Put what BUFFER's session is doing on its `parley-transcript-status'.
Nothing is read for a buffer no window is showing: a status is
for whoever is looking at the conversation, and one nobody has on
screen is one nothing will draw.

The session is asked about whole, so a session that has ended
under a buffer still open reads as `unknown' on this same tick --
nothing announces that, and the file it left behind still says
what it was doing when it died."
  (when (and (buffer-live-p buffer) (get-buffer-window buffer t))
    (with-current-buffer buffer
      (setq parley-transcript-status
            (parley-session-status parley-buffer-session))
      ;; What draws it is `parley-transcript--show-status', in the
      ;; section below: the cell it changes is part of the mark at the
      ;; head of the input zone, and the zone is that section's.
      (parley-transcript--show-status))))

(defun parley-transcript--watch-status ()
  "Read this buffer's status on a tick, until the buffer is killed.
Whatever was reading it before is stopped first: the major mode
runs this, and a mode reentered over a buffer that already has a
tick would otherwise leave that one running for good."
  (parley-transcript--unwatch-status)
  (setq parley-transcript--status-timer
        (run-with-timer parley-transcript--status-interval
                        parley-transcript--status-interval
                        #'parley-transcript--read-status
                        (current-buffer)))
  (add-hook 'kill-buffer-hook #'parley-transcript--unwatch-status nil t))

(defun parley-transcript--unwatch-status ()
  "Stop reading this buffer's status."
  (when parley-transcript--status-timer
    (cancel-timer parley-transcript--status-timer)
    (setq parley-transcript--status-timer nil)))


;;; The header line

;; Why the header line, and not the buffer's name or the mode line,
;; names the session is Info node `(parley)Transcript'.

(defun parley-transcript--running (state noun)
  "Return how many tasks in STATE are running, counted in NOUN.
Nil when none is, so a line with nothing running says nothing
about it.  STATE is `shell' or `agent', as
`parley-transcript--tasks' holds them."
  (let ((count (seq-count (lambda (task) (eq (cdr task) state))
                          parley-transcript--tasks)))
    (and (> count 0)
         (format "%d %s%s" count noun (if (= count 1) "" "s")))))

(defun parley-transcript--header-line ()
  "Return what the top line of this buffer says about the session it follows.
Its name, what it is doing, how many background shells and
subagents it has running, where its pane is, and the mark saying
it cannot be typed into.  The name is taken from
`parley-session-name' and the mark from `parley-session-mark',
which is where the switcher row takes them from too.

What it is doing is `parley-transcript-status', which is what the
session is doing now: the record carries what `claude agents'
said when the buffer was opened, and a conversation is read for
minutes.  All four states are told apart, `waiting' from `idle'
above all -- see `parley-session-status'.

What it has running is counted off `parley-transcript--tasks',
which the render pass keeps, and a count of none is left off the
line.  No id is shown: like the pane id, it locates nothing the
operator can act on.  A task stopped from the UI, by a `Monitor'
timeout or by an agent's teardown leaves no notification in the
transcript, so it is counted until the session ends -- and a
session's end writes nothing there either, so a buffer left open
over an ended session keeps the count it last had.

The location is `parley-known-pane-location', which looks the
pane up in what tmux last answered, and is not asked of
`parley-session-tag', which asks tmux when nothing has been asked
since the sessions were listed.  Asking runs `tmux list-panes -a'
-- a `call-process' from redisplay, in every transcript buffer on
screen, every time `parley-sessions' drops the answer.  The
lookup is also what keeps the location current: tmux is asked
again whenever the sessions are listed, so a pane the operator
moved is shown where it is now while the buffer name still
carries where it was.

A pane that answer holds nothing for shows no location, and
neither does any pane while tmux has not been asked.  The pane id
is never shown in its place: `%15' locates nothing the operator
can act on.

The working directory is not here.  It is a switcher column
because the operator is choosing between sessions; in the buffer
it is `default-directory', and a line repeating what the buffer
already is spends a line on nothing."
  (let* ((session parley-buffer-session)
         (pane (plist-get session :pane))
         (location (and pane (parley-known-pane-location pane))))
    (string-join
     (delq nil (list (parley-session-name session)
                     (symbol-name parley-transcript-status)
                     (parley-transcript--running 'shell "background shell")
                     (parley-transcript--running 'agent "subagent")
                     location
                     (parley-session-mark session)))
     "  ")))


;;; Typing into the pane

;; `comint-accumulate' opens a line in the input zone and submits
;; nothing, which is the whole of what a block needs.  comint binds it
;; to `C-c SPC', which nobody guesses, and `S-<return>' is where every
;; chat program puts it.
(define-key parley-transcript-mode-map (kbd "S-<return>") #'comint-accumulate)

;; Why the input zone is marked by an overlay that writes nothing into
;; the buffer is Info node `(parley)Typing'.

(defface parley-input
  '((((background light)) :background "#e3ebf6" :extend t)
    (((background dark)) :background "#232b38" :extend t)
    (t :extend t))
  "Face for the zone at the end of the buffer holding what is not yet sent.
It is worn by an overlay and not by the text, which is what lets
an empty zone carry it.  `:extend' is what carries the background
past the last character of a line to the window edge."
  :group 'parley)

(defface parley-input-marker '((t :inherit (parley-input shadow)))
  "Face for the mark at the head of the input zone.
It inherits `parley-input' first, so the mark stands on the same
band as the zone it marks, and takes only what that face leaves
unspecified -- the foreground -- from `shadow'."
  :group 'parley)

(defface parley-input-rule-above '((t :inherit shadow :underline t))
  "Face for the rule that closes the input zone from above.
`:underline' draws at the foot of the row the rule is on, which
is the edge of that row nearest the zone.

Neither rule inherits `parley-input': a rule stands outside the
zone it closes, and one carrying the band would read as a line of
the zone rather than its edge."
  :group 'parley)

(defface parley-input-rule-below '((t :inherit shadow :overline t))
  "Face for the rule that closes the input zone from below.
`:overline' draws at the head of the row the rule is on, which is
the edge of that row nearest the zone -- so both rules stand
against the zone and the zone is closed evenly.  Underlining this
one instead leaves the whole of its row between the last line
typed and the line closing it.

A terminal draws no rule here: measured on Emacs 28.2 in a 40
column tmux pane, `capture-pane -e' over an overlined stretch of
space shows no SGR at all where the underlined one shows
`ESC[4m'.  Emacs emits `smul' for an underline and has nothing to
emit for an overline."
  :group 'parley)

(defconst parley-transcript--input-rule-above
  (propertize " " 'display '(space :align-to right)
              'face 'parley-input-rule-above)
  "The rule that closes the input zone from above.

A space stretched to the right edge, which is what makes the line
run the width of the window whatever that is: measured on Emacs
28.2 in a 60 column tmux pane, `capture-pane -e' shows the
underline SGR over every column of that row.  A line of `---'
characters instead would be a string as wide as the window, and
nothing rewrites this buffer after an insertion, so it would
still be the old width after a resize.")

(defconst parley-transcript--input-rule-below
  (propertize " " 'display '(space :align-to right)
              'face 'parley-input-rule-below)
  "The rule that closes the input zone from below.
The stretched space of `parley-transcript--input-rule-above', in
the face that draws the line at the other edge of its row.")

(defcustom parley-input-spinner-frames
  '("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
  "The frames the cell in front of the prompt cycles while the session works.
Shown in order, one per tick of `parley-transcript--spinner-interval',
and round again.

Every frame has to be one column wide, because the cell stands in
front of the prompt mark and a cell that changes width moves the
`❯' under the operator's hands.  Braille by default: the block is
neutral width, so Emacs lays every one of these out in one
column, and where the font has no glyph for them a terminal
usually draws two -- which is the case this variable exists for.

An empty list is a session that works with a blank in front of
its prompt, which is the whole of turning the animation off."
  :type '(repeat string)
  :group 'parley)

(defconst parley-transcript--input-waiting-mark
  "◆"
  "The cell in front of the prompt of a session waiting for the operator.
It does not move, and that is the point: motion says wait, and a
mark that stays says answer me.  The state that wants him is the
one that is not busy.

No frame of `parley-input-spinner-frames' and no glyph of their
block, so a spinner stopped on its last frame and a session
asking a question cannot be read for each other -- and not the
`●' a run of tool calls collapses to either, which stands in the
same conversation.  One column wide, as every frame is.")

(defun parley-transcript--status-cell ()
  "Return the cell that stands between the rule and the prompt mark.
One column in every state, so `parley-transcript--quote-marker'
stands in the same place whatever the session is doing: a frame
of `parley-input-spinner-frames' while it is working,
`parley-transcript--input-waiting-mark' while it waits for the
operator, and a space when it is idle or nothing is known about
it.

It wears the mark's own face, so the band under the zone runs
through it rather than breaking for a column."
  (propertize
   (pcase parley-transcript-status
     ('working (if parley-input-spinner-frames
                   (nth (mod parley-transcript--spinner-frame
                             (length parley-input-spinner-frames))
                        parley-input-spinner-frames)
                 " "))
     ('waiting parley-transcript--input-waiting-mark)
     (_ " "))
   'face 'parley-input-marker))

(defun parley-transcript--input-marker ()
  "Return what stands at the head of the input zone.
The zone's overlay shows it as its `before-string', which is
displayed and is not in the buffer -- and what
`comint-send-input' sends is buffer text from the process mark
on.

A rule across the window on its own line, then
`parley-transcript--status-cell' and
`parley-transcript--quote-marker' -- the mark every turn of the
operator's is quoted with, because what he is typing is the turn
it is about to be.  The rule is what separates that turn from the
one above it, and `parley-transcript--input-fill' closes the zone
with the other of the pair.

The cell is part of this string and not of the marker constant,
which is written into the buffer in front of every line of every
turn the operator took: a cell added there would put a spinner
down the whole conversation, and `parley-transcript--old-input'
strips that constant with a `^' anchored regexp to send a past
turn again.

It is built on each draw rather than held, because the cell
changes while the buffer is open and the rest of it does not
change at all."
  (concat parley-transcript--input-rule-above "\n"
          (parley-transcript--status-cell)
          (propertize parley-transcript--quote-marker
                      'face 'parley-input-marker)))

(defconst parley-transcript--input-fill
  (concat (propertize " " 'display '(space :width text)
                      'face 'parley-input 'cursor t)
          "\n" parley-transcript--input-rule-below)
  "What carries the band across the last line of the input zone, and closes it.
The zone's overlay shows it as its `after-string'.  `:extend'
paints from the newline that ends a line, and the last line of
the zone is the last line of the buffer and ends in none, so the
background there stops at the last character typed.  That one
line is painted by a space stretched instead.

The space is as wide as the window's text area, which is more
room than any line has left, and on a line Emacs does not
truncate, it cuts a stretch that would run past the window edge
down to what reaches that edge.  So the band runs to the edge
from wherever the zone's last line ends: on the first screen row
of that line, or on the row it has word-wrapped to, which a
transcript buffer does to a message wider than its window under
`visual-line-mode'.

A space stretched to `right' by `:align-to' cannot do it alone,
because `:align-to' counts from the start of the logical line and
not from the start of the screen row.  On a row the line has
wrapped to, the right edge is already behind that count, and the
space comes out with no width at all.

`cursor' is what keeps point drawn at the head of the space,
right after the last character typed, rather than at the far end
of this string, past the rule below -- where the operator would
be watching his cursor as he typed.  It needs a glyph with a
width to be drawn on, which a space of no width does not give
it, and neither does a newline ending the line in the band's
face: that would paint the row, and point would still be drawn
at the far end.

The rule after it is the other of the pair
`parley-transcript--input-marker' opens the zone with, so the
zone is bounded whether or not anything has been typed in it.")

(defvar-local parley-transcript--input-overlay nil
  "The overlay marking the input zone, nil in a buffer that has none.")

;; Permanent, and for a sharper reason than the timers below: an
;; overlay belongs to the buffer and not to the binding, so reentering
;; the major mode leaves it on screen -- marker, cell and all -- while
;; clearing the only name the buffer had for it.  Everything that
;; redraws the cell goes through that name, so the mark would stand at
;; whatever the reentry caught it on for as long as the buffer lived,
;; and the next `parley-transcript--mark-input-zone' would hang a
;; second overlay over the first rather than move it.
(put 'parley-transcript--input-overlay 'permanent-local t)

(defun parley-transcript--mark-input-zone (&optional _string)
  "Put the overlay that marks the input zone over the end of the buffer.

The zone runs from the process mark, which is where
`comint-send-input' reads what it sends from, to the end of the
buffer.  The overlay takes text in at its end and not at its
start, so that what the operator types joins the zone and what
the render pass inserts at the mark does not.

It is put back and not merely made, because the mark it starts at
moves: comint inserts output at that mark and moves the mark past
what it inserted, so the zone is pushed down the buffer every
time the session says anything.  That is what
`comint-output-filter-functions' runs after, and
`comint-send-input' runs the same hook with an empty string once
the sender has returned, so a send is covered by it too -- the
block `parley-transcript--render-input' leaves behind has moved
the mark by then.

Nothing here writes to the buffer, so the two lines before the
mark that `parley-transcript--take-back-run' compares against the
block it last wrote read as they read before.

STRING is what that hook is called with and is not looked at: the
zone is wherever the mark is now."
  (let* ((process (get-buffer-process (current-buffer)))
         (start (and process (marker-position (process-mark process)))))
    (when start
      (if (overlayp parley-transcript--input-overlay)
          (move-overlay parley-transcript--input-overlay start (point-max))
        (setq parley-transcript--input-overlay
              (make-overlay start (point-max) nil nil t))
        (overlay-put parley-transcript--input-overlay 'face 'parley-input)
        (overlay-put parley-transcript--input-overlay 'after-string
                     parley-transcript--input-fill))
      (parley-transcript--draw-input-marker))))

(defun parley-transcript--draw-input-marker ()
  "Show this buffer's status in the cell in front of its prompt.
The whole marker is redrawn, since the cell is part of it, and
only when the text has changed: the marker is drawn on every tick
and after every output, and an `overlay-put' of what is already
there is a window marked for redisplay that has nothing to
redisplay.  `equal' over two strings is their text, which is the
whole of what changes here."
  (when (overlayp parley-transcript--input-overlay)
    (let ((marker (parley-transcript--input-marker)))
      (unless (equal marker (overlay-get parley-transcript--input-overlay
                                         'before-string))
        (overlay-put parley-transcript--input-overlay 'before-string marker)))))

(defconst parley-transcript--spinner-interval 0.1
  "Seconds between two frames of the spinner in front of the prompt.
Ten frames a second, which reads as motion rather than as a mark
that keeps changing.")

(defvar-local parley-transcript--spinner-frame 0
  "Which frame of `parley-input-spinner-frames' the prompt shows, as a count.
It only ever goes up, and the frame is taken modulo the frames
there are: the operator may set that list to another length while
the spinner is running.")

;; Permanent, as everything else the animation stands on is: where a
;; spinner has got to is part of the animation, and one snapped back
;; to its first frame because the major mode was entered again jumps
;; on screen.
(put 'parley-transcript--spinner-frame 'permanent-local t)

(defvar-local parley-transcript--spinner-timer nil
  "The timer animating this buffer's spinner, nil when nothing is animating.")

;; Permanent for the reason `parley-transcript--status-timer' is:
;; reentering the major mode clears every buffer-local binding that is
;; not, and the timer this one names goes on running with nothing left
;; holding it.
(put 'parley-transcript--spinner-timer 'permanent-local t)

(defun parley-transcript--on-screen-p (buffer)
  "Non-nil when a window on a frame the operator can see is showing BUFFER.
`get-buffer-window' answers a near enough question and not this
one, whichever of its selectors it is given: t counts a window on
a frame that is not on screen, and `visible' counts only frames
on the terminal of the selected one -- an Emacs holding a
graphical frame and an `emacsclient -t' frame has two terminals,
and on that selector the spinner would stop in whichever of them
the operator is not typing in.  So the windows showing BUFFER are
asked for whole and their frames are asked whether they are up.
`frame-visible-p' answers `icon' for an iconified frame, which is
a frame nobody is reading."
  (seq-some (lambda (window) (eq t (frame-visible-p (window-frame window))))
            (get-buffer-window-list buffer nil t)))

(defun parley-transcript--show-status ()
  "Draw this buffer's status in front of its prompt, animating a working one.
The animation is started and stopped from here, which
`parley-transcript--read-status' calls on the tick that learns
the status: a session that has stopped working stops its spinner
within that tick, and a spinner is never left running over a
session that is doing nothing.

A buffer that is on no screen never starts one, though its status
is read: the reader takes a window on any frame at all for
looking at it, and `parley-transcript--on-screen-p' is the
question the animation has to ask."
  (if (and (eq parley-transcript-status 'working)
           (parley-transcript--on-screen-p (current-buffer)))
      (parley-transcript--animate-marker)
    (parley-transcript--unanimate-marker))
  (parley-transcript--draw-input-marker))

(defun parley-transcript--animate-marker ()
  "Advance this buffer's spinner on a tick of its own, if it is not already.
Idempotent, because what calls it is itself a tick: a second
timer over the same buffer would animate it twice as fast and be
half unstoppable."
  (unless (timerp parley-transcript--spinner-timer)
    (setq parley-transcript--spinner-timer
          (run-with-timer parley-transcript--spinner-interval
                          parley-transcript--spinner-interval
                          #'parley-transcript--advance-marker
                          (current-buffer)))
    ;; The hook is what stops a spinner running over a buffer about to
    ;; be killed, and it is kept over a major mode reentered on this
    ;; buffer as the timer above is: `kill-buffer-hook' carries
    ;; `permanent-local' itself (Emacs 28.2), so a reentry that cleared
    ;; it would be clearing every buffer-local kill hook in Emacs and
    ;; not this one alone.
    (add-hook 'kill-buffer-hook #'parley-transcript--unanimate-marker nil t)))

(defun parley-transcript--unanimate-marker ()
  "Stop animating this buffer's spinner."
  (when (timerp parley-transcript--spinner-timer)
    (cancel-timer parley-transcript--spinner-timer)
    (setq parley-transcript--spinner-timer nil)))

(defun parley-transcript--advance-marker (buffer)
  "Show BUFFER's spinner one frame on, and stop if there is nothing to animate.

It stops itself on a buffer that has gone off screen, which is
the case `parley-transcript--read-status' cannot stop: that one
reads nothing for a buffer no window is showing, so it never
reaches the status that would have stopped this.  A frame
redrawn where nobody is looking is a redisplay bought for no one,
and the status it would draw is stale anyway.

BUFFER coming back on screen starts it back up, on the tick that
reads the status.

What it reads is the status the buffer holds and not the session's
file.  `parley-transcript--read-status' is the one thing in the
package that goes to the file, on a tick of its own, and this one
runs ten times as often."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (and (eq parley-transcript-status 'working)
               (parley-transcript--on-screen-p buffer))
          (progn
            (setq parley-transcript--spinner-frame
                  (1+ parley-transcript--spinner-frame))
            (parley-transcript--draw-input-marker))
        (parley-transcript--unanimate-marker)))))

(defvar-local parley-transcript--sent nil
  "What has been sent from this buffer and not yet come back, as a list of texts.
Every send is outstanding until the transcript delivers it, and
not only the last one: a session that is working holds everything
submitted at it until the turn it is on has finished, so the
operator can have several messages in flight at once.

What order the list is in does not matter, since what is looked
up in it is the text.  Two entries saying the same thing stand
for two messages, and the one that arrives may be taken for
either.")

;; Permanent, because what was sent is in the buffer already and stays
;; there over a reentered major mode, while the session's copy of it is
;; still to come.  Cleared, that copy would no longer be known for an
;; echo, and the prompt would be shown twice.
(put 'parley-transcript--sent 'permanent-local t)

(defun parley-transcript--echoed-p (record)
  "Non-nil if RECORD is the transcript delivering what was sent from here.

`parley-transcript--render-input' has already put what the
operator submitted in the buffer, and the session writes the same
message to its transcript seconds later, so without this every
prompt appears twice.

One entry is spent on the first user message that matches it, and
not every entry of that text: a second message saying the very
same thing was typed at the pane, or submitted here twice, and is
shown.  So is everything else the operator typed at the pane,
which matches nothing that was sent from here.

There is no bound on how late the transcript's copy may be,
because there is no bound on how late it comes: a session that
was busy when the message arrived holds the input until the turn
it was working on has finished, and writes it minutes later if
that turn was long -- and the message has to appear once whenever
it lands.  What that costs is a message that never reaches the
transcript at all, which leaves its entry standing: the next
message of the same text typed at the pane is then taken for it
and dropped."
  (and (equal (alist-get 'role record) "user")
       (let ((rest (member (string-trim (or (alist-get 'text record) ""))
                           parley-transcript--sent)))
         (when rest
           (setq parley-transcript--sent
                 (nconc (butlast parley-transcript--sent (length rest))
                        (cdr rest)))
           t))))

(defun parley-transcript--render-input (string)
  "Rewrite STRING, which comint has just inserted at the prompt, as a block.

`comint-send-input' puts what the operator submitted into the
buffer itself before the sender runs, and that insertion goes
nowhere near the render pass: it lands with no blank line before
it, no quote, and comint's `comint-highlight-input' where every
other turn of his carries `parley-user'.  What comint inserted is
replaced here by what `parley-transcript--quote' makes of the
same text, so his turn has one shape however it reached the
buffer.

Here, in the sender, and not on `comint-input-filter-functions':
`comint-send-input' puts its own properties on the input after
that hook has run and before this, so a block written there would
be highlighted as input anyway.  By this point the text carries
them, and deleting it takes them with it.

The markers `comint-send-input' just set over the input are moved
onto the block.  The process mark in particular, because it is
where the next output is inserted and the block is what the
buffer ends with now.

The prompt is indexed here for the reason the render pass indexes
its own: this is where its position is known.  It is also the
only place, since the transcript's copy of this message is
dropped by `parley-transcript--echoed-p' when it arrives."
  (let ((start (marker-position comint-last-input-start))
        (process (get-buffer-process (current-buffer))))
    (delete-region start comint-last-input-end)
    (goto-char start)
    (insert (parley-transcript--under (parley-transcript--face-before start)
                                      (parley-transcript--quote string)))
    (parley-transcript--seal start (point))
    (set-marker comint-last-input-end (point))
    (set-marker (process-mark process) (point))
    ;; One character into the block, past the blank line it opens
    ;; with, which is where the render pass indexes a prompt too.  A
    ;; prompt that says nothing renders to no block at all, and has no
    ;; label either, so nothing is looked up at a position past the
    ;; end of the buffer.
    (parley-transcript--index-prompt string (1+ start))))

(defun parley-transcript--tmux (input &rest arguments)
  "Run tmux with ARGUMENTS, INPUT on its standard input if it is a string.

What tmux said is signalled if it exited non-zero, because the
usual reason is that the pane has gone -- the session was quit,
or its window closed -- and a message that vanished quietly would
leave the operator waiting for an answer to something nobody
received."
  (with-temp-buffer
    (let ((status (if input
                      (progn
                        (insert input)
                        (apply #'call-process-region
                               (point-min) (point-max) "tmux" t t nil
                               arguments))
                    (apply #'call-process "tmux" nil t nil arguments))))
      (unless (eq status 0)
        (user-error "Running tmux %s failed: %s" (car arguments)
                    (string-trim (buffer-string)))))))

(defun parley-transcript--pane ()
  "Return the tmux pane of this buffer's session.
Signal a `user-error' naming the session if it has none.  A
session started outside tmux has no pane, and neither has a
background agent, though it runs inside tmux; neither can be
typed into at all, and an error beats a send that silently goes
nowhere.  The name is the one `parley-session-name' gives, which
every other display of the session shows it under."
  (or (plist-get parley-buffer-session :pane)
      (user-error "Session %s has no pane: read only"
                  (parley-session-name parley-buffer-session))))

(defun parley-transcript--paste (pane string)
  "Paste STRING into tmux PANE as one bracketed paste, and submit it.

`paste-buffer -p' wraps the text in a bracketed paste, which the
CLI takes as one paste and so as one message however many lines
it has, and the `Enter' after it is what submits it.  Every
message goes this way, of one line or several, for the reason
Info node `(parley)Typing' gives: Codex reads a line typed key by
key as a paste, and the `Enter' after it as a newline inside that
paste, so a typed line stands unsent in its input box.

Signal a `user-error' carrying what tmux said if any of the three
tmux runs fails."
  ;; From standard input, so a paste is never an argument vector
  ;; however long it is, and tmux parses no command separator there:
  ;; a message ending in `;' arrives with it.
  (parley-transcript--tmux string "load-buffer" "-b" "parley" "-")
  ;; Named and deleted on the way out, so the operator's own paste
  ;; buffer stack is where he left it.
  (parley-transcript--tmux nil "paste-buffer" "-d" "-p"
                           "-b" "parley" "-t" pane)
  (parley-transcript--tmux nil "send-keys" "-t" pane "Enter"))

(defun parley-transcript--send-input (_process string)
  "Paste STRING into the pane of this buffer's session and submit it.

This is the buffer's `comint-input-sender', which comint calls
with what was submitted instead of writing it to the process.  It
has to be: the process is a `tail' over a file, and its standard
input reaches nobody.  The pane is the session's own terminal and
is the only way in, and `parley-transcript--paste' is how
anything goes through it.

A session started outside tmux has no pane and cannot be typed
into at all, and `parley-transcript--pane' is where the operator
finds that out."
  (let ((pane (parley-transcript--pane)))
    (parley-transcript--paste pane string)
    (push (string-trim string) parley-transcript--sent)
    ;; Last, so that a send that raised leaves the operator his text
    ;; where he typed it rather than quoted into the conversation as
    ;; though it had gone.
    (parley-transcript--render-input string)))

(defun parley-transcript--turn-line-p ()
  "Non-nil if the line point is on is one line of a turn of the operator's.
Read at the beginning of the line, which is where
`parley-transcript--quote' puts the `❯ ' it marks every line of a
turn with -- and reading there rather than under point is what
leaves point at the end of a line still on it."
  (eq (get-text-property (line-beginning-position) 'font-lock-face)
      'parley-user-marker))

(defun parley-transcript--old-input ()
  "Return the turn point stands in, with the renderer's mark taken off.

This is the buffer's `comint-get-old-input', which is what RET on
a past turn resubmits.  comint's default reads the `field'
property and is wrong here in two ways at once.  A turn the
transcript delivered carries `field output', because
`comint-output-filter' puts that on everything it inserts, so the
default takes the line under point whole -- measured on Emacs
28.2 over the rendered turn `what is here', it returns \"❯ what
is here\", and the session is asked a question opening with the
mark the renderer put there.  A turn submitted here carries no `field' at all,
because `parley-transcript--render-input' deleted the text comint
had just put `field input' on and inserted a block that inherits
nothing, so the default returns the whole unfielded run around
it: \"\\n❯ what is here\\n\" over the same buffer.  Both are one
line where the turn may be four.

A turn is the run of lines whose head carries
`parley-user-marker', the face `parley-transcript--quote' puts on
the `❯ ' it writes in front of every line of every turn of the
operator's whichever door it came in by.  The face rather than
the mark itself, because a turn of his may open a line with one
too, and a mark he typed is his text rather than the renderer's
to strip.

Anything else -- an assistant turn, a line the renderer wrote, a
blank line between two blocks -- is nobody's turn for the
operator to send again, and a `user-error' naming that beats
typing a line of somebody else's markdown into a live session."
  (unless (parley-transcript--turn-line-p)
    (user-error "Only a turn of yours can be sent again, and point is not on one"))
  (save-excursion
    (beginning-of-line)
    (while (and (not (bobp))
                (save-excursion (forward-line -1)
                                (parley-transcript--turn-line-p)))
      (forward-line -1))
    (let ((start (point)))
      (end-of-line)
      (while (and (not (eobp))
                  (save-excursion (forward-line 1)
                                  (parley-transcript--turn-line-p)))
        (forward-line 1)
        (end-of-line))
      (replace-regexp-in-string
       (concat "^" (regexp-quote parley-transcript--quote-marker)) ""
       (buffer-substring-no-properties start (point))))))


;;; Ending the session

;; A session is ended by typing `/exit' at its pane, the door a message
;; goes through, so what the keys mean depends on what the session is
;; doing.  Why only an idle session is ended, and why the archive waits
;; for the process, is Info node `(parley)Ending'.

(defcustom parley-ccarchive-program "ccarchive"
  "The `ccarchive' executable `parley-transcript-exit-and-archive' runs.
It is given `archive' and the session's id, and it refuses to move
a session whose process is still running."
  :type 'string
  :group 'parley)

(defcustom parley-codex-program "codex"
  "The `codex' executable `parley-transcript-exit-and-archive' runs on Codex.
It archives a session whose `:vendor' is `codex', given `archive'
and the thread's id, and `codex unarchive' with that id undoes
it."
  :type 'string
  :group 'parley)

(defun parley-transcript--archive-program (session)
  "Return the program that archives SESSION.
`parley-ccarchive-program' for a record whose `:vendor' is
`claude', and `parley-codex-program' for one whose `:vendor' is
`codex'.  Any other vendor signals an error, and so does a record
without the key, rather than handing its id to a program that
archives something else."
  (pcase (plist-get session :vendor)
    ('claude parley-ccarchive-program)
    ('codex parley-codex-program)
    (vendor (error "No archive program for a session of vendor %S" vendor))))

(defconst parley-transcript--archive-interval 0.5
  "Seconds between two looks at whether an exited session's process is gone.")

(defconst parley-transcript--archive-timeout 30
  "Seconds an exited session's process is waited for before the archive gives up.
A session that has not ended by then is left where it is, and
running its archive program by hand is what archives it: see
`parley-transcript--archive-program' for which that is.")

(defun parley-transcript--exit-pane ()
  "Return the pane of this buffer's session, if `/exit' may be typed there.
Signal a `user-error', having run nothing, for a session whose
`parley-transcript-status' is anything but `idle', naming that
status, and for a session with no pane.  The status is looked at
first, so a session that is not idle is refused by its status
whether or not it has a pane.

Typed into a working session, `/exit' is the next message it is
sent; typed into one waiting on a permission prompt, its keys are
answers to the dialog.  `unknown' is refused too, because it
cannot be told from either.  The status is the one the buffer
holds, which is what its header line shows, so the command refuses
on what the operator was looking at when he ran it."
  (unless (eq parley-transcript-status 'idle)
    (user-error "Session %s is %s, not idle: not exiting it"
                (parley-session-name parley-buffer-session)
                parley-transcript-status))
  (parley-transcript--pane))

(defun parley-transcript-exit ()
  "End this buffer's session by typing `/exit' into its pane.
It goes as every message does, by `parley-transcript--paste'.
Only an idle session is ended, and one with no pane cannot be --
see `parley-transcript--exit-pane' for why each is refused.

The buffer is left as it is, and so is its process: killing it is
the operator's to do, and does nothing to the session."
  (interactive)
  (parley-transcript--paste (parley-transcript--exit-pane) "/exit"))

(defun parley-transcript-exit-and-archive ()
  "End this buffer's session as `parley-transcript-exit' does, then archive it.
The archive is the session's program run with `archive' and the
session's id: `parley-ccarchive-program' for a session whose
`:vendor' is `claude', and `parley-codex-program' for one whose
`:vendor' is `codex'.  It runs only once the process the
session's `:pid' names has ended, because `ccarchive' refuses a
session whose process is still running, and a Codex thread is
archived once its TUI has ended, the state `codex archive' is
known to work in.
The process is looked for on a timer and Emacs takes input
meanwhile; a session still running after
`parley-transcript--archive-timeout' seconds is not archived, and
a message says which.

The session is refused as `parley-transcript-exit' refuses one,
and so is the whole command when the program cannot be found:
nothing is typed into the pane, rather than a session ended that
nothing can then archive.

The buffer is left as it is, and so is its process.  The timer is
not the buffer's, so killing the buffer does not stop the
archive."
  (interactive)
  (let* ((pane (parley-transcript--exit-pane))
         (session parley-buffer-session)
         (program (parley-transcript--archive-program session)))
    (unless (executable-find program)
      (user-error "No `%s' to archive session %s with: not exiting it"
                  program (parley-session-name session)))
    (parley-transcript--paste pane "/exit")
    (run-with-timer parley-transcript--archive-interval nil
                    #'parley-transcript--archive-once-ended session
                    (+ (float-time) parley-transcript--archive-timeout))))

(defun parley-transcript--archive-once-ended (session deadline)
  "Archive SESSION if its process has ended, or look again in a moment.
DEADLINE is the `float-time' past which the wait is given up on:
SESSION is then left where it is and a message names it.  Each
look is one run of this from a timer, so Emacs takes input
between two of them.

The deadline is looked at before the process, so a look that
Emacs ran late gives up even if the process ended meanwhile, and
nothing is archived past the bound the wait promises."
  (cond
   ((>= (float-time) deadline)
    (message "Session %s (%s) did not end in time: not archived"
             (parley-session-name session)
             (plist-get session :session-id)))
   ;; A process by that pid existing is what `ccarchive' itself calls
   ;; running, so a pid handed on to another process is refused here
   ;; as it would be there.
   ((not (process-attributes (plist-get session :pid)))
    (parley-transcript--archive session))
   (t
    (run-with-timer parley-transcript--archive-interval nil
                    #'parley-transcript--archive-once-ended
                    session deadline))))

(defun parley-transcript--archive (session)
  "Run SESSION's archive program on it, and say how it went.
The program is the one `parley-transcript--archive-program'
returns.  One that exits non-zero has what it printed put in the
message, since that is what says why, and from a timer a message
is the one way it reaches the operator."
  (with-temp-buffer
    (if (eq 0 (call-process (parley-transcript--archive-program session)
                            nil t nil
                            "archive" (plist-get session :session-id)))
        (message "Archived session %s (%s)"
                 (parley-session-name session)
                 (plist-get session :session-id))
      (message "Archiving session %s (%s) failed: %s"
               (parley-session-name session)
               (plist-get session :session-id)
               (string-trim (buffer-string))))))

(provide 'parley-transcript)
;;; parley-transcript.el ends here
