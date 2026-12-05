# AI Agent Instructions — Dawnforge (D game engine)

Code-first 3D game engine in **D** (**DUB** only; **DMD** dev, **LDC2** release). GPU: **WGPU-native**, window/input: **SDL3** (`extern(C)` bindings). Platform: Linux Wayland/X11. ECS: sparse-set SoA templates.

## Discovery & Quiet CLI (`df`)

Build once: `dub build --config=df`. Prefer `./df` over reading large files or raw DUB output:
- `./df api <symbol|package|--search q>` — query public `engine.*` APIs from `dmd -X` (`.engine/api.json`).
- `./df check [module_or_path] [--all] [--lint-only]` — run 9 guardrail rules + unit tests (`--all` also builds/runs Golden Examples).
- `./df scene <validate|fmt|schema> ...` — KDL `*.dfscene` validation, formatting, reflection schema.
- `./df shader check [paths...]` — offline WGSL validation via headless WGPU.
- `./df sim [--scene=...] [--frames=N] [--inspect-at=...] [--shot-at=...]` — deterministic headless simulation + Textual World Oracle.
- `./df live [--sock=/tmp/dawnforge.sock] <inspect|shot|profile|pause|resume|step|set|quit>` — optional local Unix-socket IPC for `--ipc` dev builds.
- **Docs:** start at [docs/README.md](docs/README.md) (never read >8k-tok docs whole; `grep -n '^##' docs/<doc>.md` first). **Agentic workflow:** [docs/agentic-programming-guide.md](docs/agentic-programming-guide.md). **Examples:** [examples/golden/](examples/golden/). **Source of truth:** code > guides > `CHANGELOG.md` > plans.

## Top-Level Invariants

- **Safety:** every module starts with `@safe:` at top level. Wrap C interop in minimal `@trusted` blocks. **DIP1000** is enabled (`-preview=dip1000`). Avoid `@system`.
- **Architecture:** components are POD structs (`!hasIndirections!T`, no classes/inheritance). Entities are `uint` (`EntityId`). Systems are plain/template functions. Engine code uses structs + `@disable this(this)`, no classes.
- **GC policy ([docs/gc-policy.md](docs/gc-policy.md)):** engine frame loop (`pollEvents()` → `endFrame()`) must be `@nogc`. Engine storage uses `Pod!T`, `Handle!T`, `StringId`, and `FrameArena.fmt()` — never `string` fields or `format()` in hot paths (enforced by `tools/lint.d`).
- **Style:** module path matches directory; fully qualified imports; `package.d` re-exports; `engine.core.log` (`info`/`warn`/`err`/`fatal`).
- **Dependencies:** pure-D libraries are allowed, but adding or changing external DUB dependencies requires **human review/approval** first.
- **Scoped rules:** read the local `AGENTS.md` when editing `source/bindings/`, `source/engine/gpu/`, `source/engine/meshopt/`, or `source/engine/math/`.

## Docs & Workflow

- All docs, comments, docstrings, and commits are in **English**.
- Update `docs/*.md`, `docs/README.md` (catalog), docstrings, and `CHANGELOG.md` (`[Unreleased]`) in the same delivery as any API/CLI/feature change.
- **Small, focused local commits** per feature/sub-step (never push unless asked; every commit leaves tests green). Record decisions/progress in `ai-memory`.
- **Common configs:** `dub test --config=library`, `dub run --config=lint`, `dub build --config=editor`, `dub run --config=player -- --headless-frames=600 --assert-no-gc`, `dub run --config=render-check -- --headless`.
