---
name: project-lifecycle
description: >-
  Structured workflow for triaging problems, naming new projects, making
  architecture and code-vs-data decisions, and automatically bootstrapping the
  new repo and launching a fresh agy session in Rex. Use when the user wants to
  start a new project, evaluate whether to build vs. configure, brainstorm
  speaking names, or hand off an idea into its own repo.
---

# Project Lifecycle & Inception Workflow

Follow these stages in order whenever a new problem, idea, or tool comes up. Keep language direct and pragmatic — no filler or corporate jargon.

## Stage 1: Problem Triage (Build vs. Reuse)

Before creating a new repo, classify the problem and pick the lightest fit:

| Trigger / Problem | Default Path | Target Location |
| :--- | :--- | :--- |
| Annoyance with an existing website | Write a ViolentMonkey userscript | `userscripts` repo |
| Unhappy with an installed app/tool | Research alternatives, test, record pros/cons & choice | `~/dotfiles` (e.g. `brew.sh`) or PKM |
| Existing self-hostable app fits well | Write a `docker-compose.yml` for thin client / VPS | Self-hosting / infra repo |
| No existing tool fits cleanly | Build a focused tool (proceed to Stage 2) | `~/dev/c/<name>` |

Check `~/dev` and `~/dev/c` first for overlapping repos or prior experiments before starting from scratch.

## Stage 2: Context & Scope Discovery

Establish and confirm:
1. **Concrete friction**: What exact manual work or limitation triggered this?
2. **UI surface**: Start with CLI/TUI if sufficient; add a Web UI only where rich visuals (images, graphs, timelines, media) genuinely need a browser.
3. **Code vs. Data boundary**: Code repos must stay publishable with **zero personal data, secrets, or machine-specific paths**. Personal data lives in a configurable `$DATA_DIR` (e.g. `~/.local/share/<name>`).

## Stage 3: Speaking Name & Collision Check

Every project gets a speaking name that reflects what it solves:
1. Propose **4–6 distinct candidates** across 2–3 angles (problem solved, core data model, user outcome).
2. **Run a web & GitHub collision check** on the shortlist before recommending names — flag crowded/taken names explicitly.
3. Once the user picks a name, write `naming.md` using [naming-template.md](./resources/naming-template.md) and link to it from `README.md`.

## Stage 4: Lightweight Tech ADR & Plan

Write `PLAN.md` (referencing `naming.md`, source notes, and `conversation://<id>`) confirming:
- **Default stack**: TypeScript + **Bun**, **Zod** (runtime validation + inferred types), **Drizzle ORM** (`bun:sqlite` for local-first apps), **OpenTUI** (`@opentui/core` + `@opentui/react`) for TUIs, **Next.js (App Router + HeroUI)** for web apps. Avoid Python unless ecosystem constraints leave no alternative.
- **Portable paths**: Never hardcode user-specific absolute paths in code, docs, or configs.
- **Verification**: Fast local checks (`tsc --noEmit`, `bun test`, headless TUI render tests).

## Stage 5: Automated Repo Bootstrap & Rex Launch

New repos start in `~/dev/c/<name>` (and graduate to `~/dev/<Category>/<name>` once mature).

If inception happened in a brainstorming workspace (such as `~/ideas`), **do not** scaffold code inside the brainstorming workspace or ask the user to manually copy files and prompts. Instead, once the user approves `PLAN.md` and `naming.md`, run [bootstrap-project.sh](./scripts/bootstrap-project.sh):

```bash
./scripts/bootstrap-project.sh <project-name> <source-dir> [--mode tab|split|session] [--prompt "<opening prompt>"]
```

The script handles the entire transition automatically:
1. Creates `~/dev/c/<project-name>` and runs `git init` (non-destructively; never overwrites existing `PLAN.md` or `naming.md`).
2. Copies `PLAN.md` and `naming.md` (preserving the back-link to `conversation://<id>`) and creates the initial git commit.
3. Opens a new **Rex** tab (default), right split (`--mode split` beside `$REX_BLOCK`), or dedicated session (`--mode session`) in `~/dev/c/<project-name>` and launches `agy -i "<opening prompt>"` directly.

## Verification

Before running bootstrap:
- [ ] Existing `~/dev` repos checked for overlap.
- [ ] Name collision check performed and documented in `naming.md`.
- [ ] Code-vs-data boundary and `$DATA_DIR` default defined in `PLAN.md`.
- [ ] Origin conversation ID (`conversation://<id>`) linked in both `PLAN.md` and `naming.md`.
- [ ] Zero machine-specific absolute paths in generated files.
