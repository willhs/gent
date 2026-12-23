# Native project skill discovery in Claude Code, Codex and Pi

- **Date**: 2026-12-24
- **Steady task**: b9803cd0-b5ae-432d-977c-63820cd740b4
- **Versions**: Claude Code 2.1.357, Codex 0.177.3 (and 0.142.5, same results), Pi 0.85.0, macOS
- **Evidence**: [matrix.md](matrix.md), [matrix.json](matrix.json) (exact paths), [decisions.tsv](decisions.tsv)

## Question

Do `gent init` and `gent sync` make a project's own skills discoverable, without anyone naming
them, in all three runtimes and from the directories agents start in?

## Answer

**No. A fresh `gent init` gives project skills to Claude Code only.** Two separate causes:

1. **gent never links the others.** Claude, Codex, Pi and Antigravity share `AGENTS.md`. The first
   agent links it. The rest stop at "already a symlink" before they reach their skills.
   `gent sync` only says "Skills not linked".
2. **Older projects have `.claude/skills` and `.codex/skills` but nothing Pi reads.** Pi reads
   `.pi/skills` and `.agents/skills`.

Two committed links, `.claude/skills` and `.agents/skills`, cover all three runtimes.

## Path contract for scaffold authors

```
.gent/skills/<name>/SKILL.md         real files, committed
.claude/skills -> ../.gent/skills    Claude Code
.agents/skills -> ../.gent/skills    Codex and Pi
```

- Name the file `SKILL.md` exactly. Codex ignores `skill.md`, without an error.
- Use the same directory name and frontmatter `name`. Claude uses the directory name; Codex and Pi
  use the frontmatter.
- Commit the links. A linked worktree gets only what is committed (Claude is the exception, below).
- Start the agent inside the repo. From a parent directory, no runtime lists the repo's skills.
- Pi needs the project to be trusted. In `-p`, `json` and `rpc` modes it cannot ask, so with no
  saved decision it skips project skills.
- An existing `.codex/skills` link can stay. A skill reached by several links is listed once.

Check a scaffold. It exits 0 only if all three runtimes find every skill in `.gent/skills`:

```bash
ruby script/skill_discovery_probe.rb check PROJECT_DIR
```

Until gent is fixed, `create-project` has to make the `.agents/skills` link itself after `gent init`.

## What each runtime does

**O** = observed by the probe. **D** = stated in official docs. All rows are `[Direct]`.

| Behaviour | Claude Code | Codex | Pi (trusted) |
|---|---|---|---|
| Project directories read | `.claude/skills` O D | `.agents/skills` O D, `.codex/skills` O, not in docs | `.pi/skills`, `.agents/skills` O D |
| Started at the repo root | root skills O | root skills O | root skills O |
| Started in a child directory | child and root O D | child and root O D | child and root from `.agents`; child only from `.pi` O D |
| Started in a parent workspace | parent's only O | parent's only O | parent's only O |
| Parent start, after reading a repo file | adds the repo's skills O D | adds nothing O (0.177.3) | adds nothing O |
| Root start, after reading a child file | adds the child's O D | adds nothing O | adds nothing O |
| Skills directory is a symlink | works O | works O | works O |
| Each skill is a symlink | works O D | works O D | works O |
| Same skill through several links | listed once O D | listed once O | listed once O |
| Linked worktree, skills committed | its own copy O | its own copy O | its own copy O |
| Worktree without skill directories | uses the primary checkout's O D | none O | none O |
| Project not trusted | not tested | still loads O | none O D |
| File named `skill.md` | loads O | **missed** O | loads O (macOS only tested) |

Notes:

- **Claude's sandbox turns off "after reading a file".** With `sandbox.enabled`, reading a child or
  repo file added no skills, from the root or a parent workspace. The "adds" cells for Claude above
  are with the sandbox off. Skills listed at start did not change. Codex gave the same results with
  `read-only` and `workspace-write`. Rerun with `sandbox_modes.rb` in this folder. `[Direct]`
- Claude's worktree fallback includes skills that are uncommitted in the primary checkout.
- `claude --add-dir REPO` from a parent lists the repo's root skills at start (O, D).
- Codex prints that untrusted folders lose config and hooks "but skills still load".
- `codex exec` refuses to start outside a git repo. The probe does not override that, so
  `matrix.md` shows that one Codex cell as unknown. It was observed separately through
  `codex app-server`: `ruby docs/research/0001-native-project-skill-discovery/codex_parent_read.rb`.

Docs read on 2026-12-24: [Claude Code](https://code.claude.com/docs/en/skills),
[Codex](https://learn.chatgpt.com/docs/build-skills), and the `docs/skills.md` and
`docs/security.md` files shipped with Pi 0.85.0.

## What gent does

All observed under temporary homes. Tests: `test/local_skills_lifecycle_test.rb`.

| Action | Result |
|---|---|
| `init` in a new repo | links `AGENTS.md`, `.windsurfrules`, `.claude/skills`. No Codex or Pi skills |
| `init` or `sync` again | changes nothing, repairs nothing |
| `link codex` after `init` | refused: "already a symlink" |
| `init` over a real `AGENTS.md` and `.claude/skills` | content becomes the shared copy, originals backed up |
| `init` over real `.codex/skills` or `.agents/skills` | left alone, not merged |
| `.claude/skills` links elsewhere | `init` leaves it. **`sync` repoints it without a backup** |
| Any link that dangles | **`init` crashes** with `Errno::EEXIST` |
| `unlink claude` after `init` | restores the originals, or leaves a copy if there were none |
| `unlink codex` when `AGENTS.md` is a real file | **overwrote it with `.gent/rules.md`, no backup**. Since fixed: local `unlink` leaves real files and foreign links alone |

`[Supported]` Cause 1 dates from `f700440` (9 Oct 2026), which moved Claude from `CLAUDE.md` to the
shared `AGENTS.md`. Before it, Codex linked `AGENTS.md` first and so got its skills.

## Effect on current projects

A read-only survey of `~/projects`:

- Seven projects have skills but no Codex link: `director`, `hci`, `homework`, `invincible`,
  `media-server`, `opsec`, `social-lab`.
- No project has `.pi/skills`. One, `herdr`, has `.agents`.
- Glory Lab: Claude finds 12 of 12 skills, Codex 8 of 12, Pi 0 of 12. Codex misses
  `fresh-game-pipeline`, `glory-league`, `offload-drain` and `research-verdict` because their files
  are named `skill.md`.

## Project files versus Manager

This note covers only what a runtime finds by itself. Skills that Manager passes in explicitly, such
as plugins, are not evidence that gent's layout works. The task said Manager starts above the
worktree. This job started inside its only worktree, where discovery works. Jobs that do start above
it get the "parent workspace" rows. Agent behaviour in those jobs belongs to pilot 845c8533.

## Recommendation

Make one small change to gent, as its own task:

1. In `AgentManager.link`, when a local rules link already points at `.gent/rules.md`, go on to link
   skills instead of returning.
2. In `config/config.yml`, set the local skill directory for `codex` and `pi` to `.agents/skills`.

I tried this on a scratch copy (about 8 lines). A fresh `init` then passed `check` for all three
runtimes, and so did rerunning `init` in a project the current gent had set up.

Decide one thing in that task: with a shared directory, `unlink codex` also removes Pi's link, as
already happens with `AGENTS.md`.

Handle one case in that task too: in a project that already has a real `.agents/skills`, the tried
change moves it to `.gent/original_configs/skills/codex` and does not merge it. Codex and Pi stop
seeing those skills. Today gent leaves them alone, so merge them or leave the directory in place.

Separate follow-ups:

- ~~Stop `unlink` overwriting a real `AGENTS.md`.~~ Done for local `unlink`; `--global` is unchanged.
- Handle dangling links in `init`.
- Rename Glory Lab's four `skill.md` files to `SKILL.md`.

Not recommended: also linking `.pi/skills`. It works but adds nothing over `.agents/skills`.

## What we don't know

- Linux or any case-sensitive disk. Only macOS was tested.
- Claude's interactive trust prompt. `claude -p` skips it, so its effect on skills was not seen.
- Codex with `danger-full-access`, and Claude's file *edits* with the sandbox on.
- How long Codex will keep reading `.codex/skills`. Its docs do not mention it, and I found no
  deprecation notice.
- Whether models choose to use the skills they can see. The probe uses a mock model.

## Method

`ruby script/skill_discovery_probe.rb matrix` rebuilds the matrix in about 11 seconds. It makes a
temporary repo, linked worktree and parent workspace. Each place and directory holds one uniquely
named inert skill, so a name shows where it was loaded from. Each CLI gets an empty home, a scrubbed
environment and a mock model on `127.0.0.1`. No login, credit or real config is used, and trust is
set only in the disposable homes.

It reads each runtime's own listing (Claude's `init` event, Codex `skills/list`, Pi `get_commands`)
and the prompt actually sent to the model, before and after a file read. A launch that fails is
reported as unknown, not as "not found". Claude's listing has names but no paths.
