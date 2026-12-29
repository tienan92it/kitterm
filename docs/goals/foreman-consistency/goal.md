# Goal: every foreman runs the current skill for its own agent

## Objective

A foreman follows the text of an installed skill, and that text goes stale
with no sign. After this goal, `kitterm skills install --agent <agent>`
writes a skill that starts crews with that agent. `kitterm upgrade` brings
each installed skill to the new release, and leaves a skill that the human
edited. A foreman learns at its start, and before each round, that its
skill is behind. One command opens a foreman's pane with the right name
and labels.

## Exclusions

- The default agent of `kitterm skills install` stays `agy`.
- No daemon route, no new event type, and no change under `Web/`. The
  foreman runs a check; the daemon does not announce a new skill.
- No separate skill for a crew. The round prompt names the sections of
  `LOOP.md` that a crew follows.
- No automatic end or restart of a running foreman. The foreman reports
  that it is behind, and the human decides.
- No merge of a skill that the human edited.

## Charter

This goal changes text that existing tests pin. It charters the rounds to
replace these assertions and keep their intent:

- in `CrewSettingsTests`, the assertions that every skill starts `agy`:
  each variant starts its own agent with that agent's guard;
- in `SkillsInstallTests`, `ForemanSkillsTests` and `ScreenStateSkillTests`,
  the assertions that one text serves every agent;
- in `ForemanCatchUpTests`, an assertion that a `crew:foreman-<anything>`
  session with no `goal:` label is always a foreman.

## Completion condition

All seven hold on the goal's branch:

1. `kitterm skills install --agent claude --dir <dir>` writes skills whose
   every crew start is `claude --model <id> --settings <crew-settings.json>`,
   with a model table of Claude models. `--agent agy` and `--agent gemini`
   do the same for their own agent. A test reads each variant and finds no
   start command of another agent.
2. The three variants come from one source per skill, so a rule of the
   procedure is written once.
3. `kitterm skills check [--agent <agent>] [--dir <path>]` writes nothing
   and prints one line per skill file: `current`, `behind`, `edited` or
   `missing`. A copy of any version that a release shipped reads `behind`.
4. `kitterm upgrade` updates each installed skill that is `behind`, leaves
   an `edited` one and names it, and installs nothing in a directory that
   holds no kitterm skill. A failed update prints its reason and does not
   fail the upgrade.
5. The skill's "Upkeep" runs `kitterm skills check` at the start and before
   each round. On `behind`, the foreman tells the human what to run.
6. `kitterm foreman start <scope> [--agent <agent>]` opens one pane named
   `foreman` in the scope, with the labels `crew:foreman` and
   `scope:<path>`, and starts the agent. It refuses, and changes nothing,
   when a live foreman holds the same scope, or a scope above or below it.
7. `kitterm foreman catch-up` never names a chore's crew as the
   predecessor. A test uses a chore with the slug `foreman-event-driven`.

The floor (`swift test`, the release build and the pull request's CI) is
green at every step.
