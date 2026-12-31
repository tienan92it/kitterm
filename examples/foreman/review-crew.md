---
name: review-crew
description: Review a chunk of work with a crew of independent review sessions through kitterm, one per dimension (security, accessibility, performance, reuse), then collect and dedupe their findings. Use when the user wants a multi-angle code review of a branch or a diff.
---

# Review crew

You run an independent review of a chunk of work. You spawn one review session
per dimension, each blind to the others, then collect their findings.

## Read before you type

Do this before every `send_input` into a pane that runs an interactive agent.

1. Call `screen_state` first. On `prompt-empty`, type the message now and
   skip to step 4. On `trust-dialog`, `permission-dialog`, `working`, or
   `waiting-on-own-job`, act as step 3 says, and call `read_screen` before
   any keystroke into a dialog. On `unknown`, `agent-exited`, or anything
   else, call `read_screen`, find the row the cursor is on, and follow the
   rest of these steps from step 2.
2. Type only when the prompt is at the cursor and the input box is empty: the
   cursor row reads {{agy,claude}}`❯`{{gemini}}`>`{{all}} and the cursor sits
   right after it. A `{dim}…{/dim}` run{{gemini}} or `Type your message`{{all}} at
   the cursor is a placeholder. Treat it as empty. Never treat it as text, and
   never press Enter on it.
3. When the screen shows something else, do not type the message. Act on what
   the screen shows:
   {{claude}}- Trust dialog — "Is this a project you created or one you trust?" with
     the options `No, exit` and `Yes, I trust this folder`. When the cwd is
     the repo the user named, move the mark to `Yes, I trust this folder`
     with `send_input keys=["down"]`. Read the screen to confirm `❯` sits
     on that option, then press Enter with `send_input keys=["enter"]`.
   {{agy}}- Trust dialog — "trust this workspace".
   {{gemini}}- Trust dialog — "Trust folder (<dir>)".
   {{agy,gemini}}  When the cwd is the repo the user named, move the mark to the trust option
     with `send_input keys=["down"]` if needed. Read the screen to confirm the
     mark sits on that option, then press Enter with `send_input keys=["enter"]`.
   {{all}}  Any other cwd: stop and tell the user.
   {{claude}}- Permission dialog — "Do you want to proceed?" or a numbered choice with
     a `Yes` and a `No`.
   {{agy}}- Permission dialog — a tool confirmation: `Always Allow` or `Allow once`.
   {{gemini}}- Permission dialog — `Allow once` or `Allow for this session`.
   {{all}}  Never answer it. Tell the user and link the pane.
   {{claude}}- In-progress turn — a spinner line with "esc to interrupt", or a `⏺`
     tool call above an empty prompt that has not returned.
   {{agy}}- In-progress turn — a spinner line with "esc to interrupt" or
     `(esc to cancel, …)`.
   {{gemini}}- In-progress turn — a `(esc to cancel, …)` timer.
   {{all}}  Wait. Call `wait_for_events` until the session reports `completed` or
     `needs-input`, then read the screen again.
4. Send the message with `send_input`. Send one dialog keystroke per call, and
   read the screen between keystrokes.
   A `cooked reader` error typed nothing (`docs/foreman.md`, "The loop"): go
   back to step 1. Set `force:true`
   only for a shell that reads lines under 1 KiB as they come.
5. Call `read_screen` again. Confirm the text you typed now appears above the
   input box as {{agy,claude}}`❯ <your text>`{{gemini}}`> <your text>`{{all}} and the box is
   empty again. When the text still sits in the box, press Enter alone
   (`send_input text=""`) and read once more.

## Steps

1. Pick the dimensions the work needs. Common ones: security, accessibility,
   database and performance, code reuse, test coverage. Do not run all of them
   on every change; choose the ones the diff touches.

2. Spawn one session per dimension. Give each the same diff and a different
   review criterion:
   {{agy}}`spawn_session name="review-<dimension>" labels={crew:"review", task:"<dimension>"} input="KITTERM_ROUND_GUARD=1 agy --model <id> --mode auto\n"`
   {{gemini}}`spawn_session name="review-<dimension>" labels={crew:"review", task:"<dimension>"} input="KITTERM_ROUND_GUARD=1 gemini --model <id> --skip-trust --policy ~/.gemini/skills/foreman-loop/crew-policy.toml\n"`
   {{claude}}`spawn_session name="review-<dimension>" labels={crew:"review", task:"<dimension>"} input="claude --model '<id>' --settings ~/.claude/skills/foreman-loop/crew-settings.json\n"`
{{all}}   `<id>` is the `agentModel` of your own pane in `get_session`; when that
   field is absent, leave out `--model`. Another model needs a reason from
   the human, the project's `facts.md` or the task (`foreman-loop`, "The model").
   Run "Read before you type", then `send_input` the review prompt: the diff
   to read, the one dimension to judge, the instruction to find issues, then
   try to refute each one and keep only the survivors, and the instruction
   to post the survivors with a note whose first line is `REVIEW <slug> r<n>: <blockers>
   blockers, <should-fix> should-fix, <nits> nits` (a chore: `REVIEW
   <slug>: ...`).

3. Wait for the crew with `wait_for_events since=<cursor> epoch=<epoch>`. Each
   session posts its findings as a `note` and then reports `completed`. A
   changed `epoch` means the daemon restarted and the crew is gone: list the
   sessions again and respawn the missing reviewers. A `daemon.started` with
   `takeover` set to `"true"` in the same `epoch` is an upgrade in place; the
   crew is still there, so keep waiting.

4. Collect the notes. Dedupe overlapping findings. Rank each from nit to
   blocking.

5. Give the user one merged, ranked list. Name the session each finding came
   from.

6. `kill_session` for every review session once you have its findings. A review
   session's job ends when it hands back its review.

## Rules

- The review sessions are independent. Do not let one see another's findings.
- A review before `gh pr ready` (the `foreman-loop` skill, "Review before
  ready") is one session that gets `goal.md` and the diff against the base,
  and nothing else.
- You collect and dedupe; you do not add your own findings.
- A finding is blocking only if it breaks correctness, security, or a shipped
  feature. Everything else is a nit or a suggestion.
- When a review session carries a `goal:` label, the merged findings also go
  into that round's record, `docs/goals/<slug>/rounds/NNN.md`, under "Effects" or
  "Gap". The foreman writes them there; a review session never edits the
  record. Spawn such a session with the `goal:` and `round:` labels of the
  round it serves.
