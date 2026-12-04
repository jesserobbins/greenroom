# AGENTS.md -- {{PROJECT_NAME}} (wrapper)

This is the **launch home** for the `{{PROJECT_NAME}}` project. It is a plain directory, not a git repo. It holds the project's repos as subdirectories. Launch your agent here to work on this project.

## How to launch (any editor)

From a terminal:

```bash
cd <this directory> && claude   # or: codex, gemini, duet, dot, evener, aider, ...
```

That is the whole rule. It works the same for every agent — Claude Code, Codex, Gemini CLI, Duet, Dot, Evener, Cursor, Aider, and whatever ships next. New agents appear constantly; they all read `AGENTS.md`.

This directory is the launch cwd. As a result:

- Every child repo below is readable and writable with no extra wiring.
- Session history stays in **one** bucket.
- Each child repo's own `AGENTS.md` loads the first time you touch its files.

If you use a VS Code-family editor, look for a `*.code-workspace` file in this directory. If that file is present, you can open it instead, or run the `Claude Code ({{CANONICAL_DIR_NAME}})` task. The repo map is in `README.md` in this directory.

## What each tool reads

| Tool | What it reads here |
|---|---|
| Codex, Cursor, Aider, Copilot, Windsurf, Zed, Warp, Jules, Devin, Duet, Dot, Evener, and most new agents | `AGENTS.md` (this file), natively |
| Claude Code | `CLAUDE.md`, which is a one-line pointer to this file |
| Gemini CLI | `.gemini/settings.json`, which points it at this file |
| VS Code family (VS Code, Cursor, Windsurf) | open `<project>.code-workspace` if present; the terminal task launches at the wrapper |
| Zed, JetBrains, Helix, vim | open the wrapper as a folder; the terminal is the entry point |

Whatever agent or editor you are: the launch rule above is yours. If your tool reads `AGENTS.md` natively, you need nothing else.

## Where to work

- `{{CANONICAL_DIR_NAME}}/` -- the public code (the published repo). The "stage."
- `*-private/` -- private notes, never published. The "green room."
- Other sibling repos (forks, docs) -- see the README map.

## Commit messages

When you commit in any repo under this wrapper, use conventional-commit style: a type prefix (`feat:`, `fix:`, `docs:`, `test:`, `chore:`), imperative mood, one line that says what changed and why. Example: `feat: sync refreshes greenroom-authored wrapper AGENTS.md`. The repo's own `AGENTS.md` may override this; follow it if it does.

Never put a path into this wrapper, or into a `*-private/` repo, in a commit message.

## Leak hygiene (read this before you touch any repo)

- The `*-private` repo and this wrapper are **never published.** Nothing in them ships.
- Reference public artifacts by GitHub URL (commit SHA or PR number), never by local path.
- The path itself is a small leak. When you paste from private notes into a public PR or commit, remove the path references.
- New design thinking, drafts, and review notes go in `*-private/`, not in the public repo.
