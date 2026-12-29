# Request: keep every foreman on the current skill

2026-10-27. The human asked how to keep every foreman and crew consistent
across projects and up to date with kitterm's skills. The foreman proposed
the goal `foreman-consistency`. The human deferred it on 2026-10-29.

2026-12-29. The foreman asked: "Do you want me to use `claude` for crews,
turn on the `screen-state` capture, and create the `foreman-consistency`
goal folder with a draft plan for your review?" The human answered "yes".

## Evidence, read on 2026-12-29 with v0.56.0

| Finding | Source |
|---|---|
| The skill installed for Claude Code was the text of v0.53.0 (2026-11-18). v0.54.0 and v0.55.0 changed the skill, and nothing reported it. | `git show v0.53.0:examples/foreman/foreman-loop.md` against `~/.claude/skills/foreman-loop/SKILL.md` |
| The same file gained a local edit on 2026-12-29: the foreman reads `LOOP.md` and `facts.md` again only when their `shasum` changed. An update that overwrites the file loses this edit. | the same `diff`, run again after the edit |
| `--agent` selects only the directory. `--agent claude` writes the text that starts `agy` with Gemini models. | `SkillsCommand.install`, `ForemanSkills.installed` |
| Of the three skill directories on this machine, one holds the text of the release: `agy`. The `gemini` and `claude` copies differ. | `cmp` of each installed `SKILL.md` |
| `kitterm upgrade` does not touch a skill. | `KittermMain.upgrade`, `scripts/install.sh` |
| `docs/foreman.md` gives `~/.gemini/skills` as the default directory. The code writes to `~/.gemini/config/skills`. | `docs/foreman.md`, "Example skills"; `SkillsCommand.agyDefaultDirectory` |
| A new foreman's pane had no name and no labels. The foreman set them by hand. | `GET /api/sessions` |
| `kitterm foreman catch-up` named the archived crew of the chore `foreman-event-driven` as the previous foreman. | `ForemanCommand.isForeman` accepts `crew:foreman-<anything>` with no `goal:` label, and a chore has no `goal:` label |

## Changes from the proposal of 2026-10-27

- Added: a skill variant for each agent. The proposal predates the `agy` and
  `gemini` support of 2026-12-05.
- Added: the local edit above moves into the source of the skill. The
  installed copy then has no local difference to keep.
- Removed: the `skills.updated` event, the mark on the fleet page and the
  skill for a crew. A check that the foreman runs covers the need with no
  daemon change and no web change.
- Cost of that removal: a foreman that already runs an older skill has no
  check in its text. The human restarts it once after the release.
