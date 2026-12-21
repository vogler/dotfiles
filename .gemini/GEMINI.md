# Global Rules

## File Paths & Portability
- **Never use machine-specific absolute paths**: Do not use local, user-specific filesystem paths (e.g. `/Users/<username>/...`, `C:\...`, or `file:///Users/...`) in generated documentation, plans, slide content, markdown links, code comments, or task outputs.
- **Always use relative paths**: Always format file references and links as portable relative paths (relative to the project root or the referencing file) so the folder structure and documents can be seamlessly shared across teammates, different machines, and version control.

## Workspace Safety & File Management
- **Never delete user or untracked files without confirmation**: Do not delete, remove (`rm`), or truncate existing workspace files, untracked files, or files not created by the agent itself during the current action without explicit user confirmation. Even if a file appears to be an unneeded duplicate, stray artifact, or temporary copy, ask the user before removing it.

## Modern Tooling & Languages (New Projects)
- **Language Preference**: Default to strongly-typed languages with static checking. Prefer **TypeScript** over JavaScript over Python.
- **JS / TS Runtime & Package Manager**: Prefer **`bun`** over `node`, `npm`, or `pnpm`.
- **Runnable `bun .` Entrypoint**: Always make `bun .` work for runnable Bun/npm projects (not just `bun start`). Set `"module"` or `"main"` in `package.json` to the runnable entry file (or provide a root `index.ts`) — `"scripts.start"`, `"bin"`, and `"exports"` alone fail with `error: Module not found "."`. For framework-launched apps (e.g., Next.js, Vite), point it to a thin launcher script that delegates to the start/dev command (forwarding args, stdio, and exit code).
- **Python Tooling**: Prefer **`uv`** for package management, virtual environments, and project execution over `venv`, `poetry`, or `pipenv`.
- **Web Applications**: Prefer **Next.js** (App Router). Default to Server-Side Rendering (SSR) and Server Components; only use `"use client"` when interactive state or browser APIs strictly require it.

## Architecture & Coding Style
- **Functional Paradigm over OOP**: Write clean, declarative, functional code. Rely on structured modules and pure functions rather than complex class hierarchies, side-effectful OOP constructs, or mutable state.
- **Top-Down Structure & SOLID**: Organize files top-down (high-level orchestrators and exported entry points first, followed by lower-level pure details). Keep functions focused on a single responsibility.
- **No Non-descriptive Utility Files**: Avoid creating vague utility dumping grounds like `helpers.ts`, `utils.ts`, or `types.ts`. Place helper functions and types in the domain module or component where they are conceptually relevant.
- **Type Consolidation & Single Source of Truth**: Consolidate types and avoid duplicate definitions. Where schemas (such as Zod) are used, derive TypeScript types directly via schema inference (`z.infer<typeof schema>`).
- **Clean Interfaces**: Prefer typed parameter objects over long positional parameter lists. Treat inputs and props as read-only.
- **Fast Local Verification**: Use fast type-checking and linting (e.g., `bun check`, `tsc --noEmit`) during development rather than repeatedly running full production builds.
