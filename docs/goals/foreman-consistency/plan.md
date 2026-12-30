# Plan: foreman-consistency

The floor and the capability order for the goal in `goal.md`. The human owns
this file. A foreman proposes a change to it in a round record; it does not
edit it.

## The floor

| Check | Command | Pass condition |
|---|---|---|
| Swift | `swift test`, once by the crew | exit 0 |
| Release | `swift build -c release --product kitterm`, once by the crew | exit 0 |
| CI | the pull request's `ci.yml` run | green on the head sha |

No round touches `Web/` or the output path, so the web floor and the bench
do not run. Each round adds at least one deterministic check for the
behaviour it closes.

`LoopWordCeilingTests` limits `LOOP.md`, the foreman skill and
`docs/foreman.md` to 11,500 words together. They hold 11,436 on 2026-12-29.
A round that adds a rule trims a duplicate in the same commit.

No test and no live check writes to the real `~/.claude`, `~/.gemini` or
`~/.kitterm`. Use `--dir`, a scratch home, and `KITTERM_STATE_DIR` with
`kitterm serve` on a free port.

## Capability order

| # | Capability | Proof |
|---|---|---|
| 1 | **A skill for each agent.** One source per skill renders three variants: `agy`, `gemini` and `claude`. A variant holds its own start command, guard, model table and dialog text. `kitterm skills install --agent` writes the variant of the agent. "Scan", step 2, gains the rule of the local edit in `corpus/00-request.md`: read `LOOP.md` and `facts.md` again only when their `shasum` changed. The crew posts a `PLAN` note that shows the source format, and waits for `FOREMAN: approved` before code. | Completion conditions 1 and 2. |
| 2 | **A stale skill is found and updated.** `kitterm skills check` compares each installed file with the shipped versions by SHA-256, as `GoalsTemplates.loopHistory` does for `LOOP.md`. The history starts with every version of `examples/foreman/` that a release shipped. After the installer ends, `kitterm upgrade` runs the check and the update with the new binary, because the old binary holds the old text. "Upkeep" runs the check. The crew measures if a running `claude` reads a changed `SKILL.md` when the skill is invoked again, and the "Upkeep" text follows that result. | Completion conditions 3, 4 and 5. The measurement, with the Claude Code version, goes in `facts.md`. |
| 3 | **One command opens a foreman.** `kitterm foreman start <scope>` spawns the pane through `POST /api/sessions` with the name and the two labels, and starts the agent. The conflict test is the one that `kitterm foreman catch-up` uses for a scope. `ForemanCommand.isForeman` stops matching a chore's crew: a chore carries `crew:<slug>` and `task:<slug>` with no `goal:` label. | Completion conditions 6 and 7, with a scratch daemon. |

Capability 2 depends on 1, because the history holds one entry per variant.
Capability 3 is independent.

After the release that ships capability 1, the installed Claude skill still
reads `edited`. The foreman compares its edit with the new text, then runs
`kitterm skills install --agent claude` once on the human's word.
