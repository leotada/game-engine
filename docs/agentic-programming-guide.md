# Agentic Programming Guide (Building Games with Dawnforge)

Token-efficient playbook for AI coding agents **building games with Dawnforge** (D, DUB, WGPU-native, SDL3, Box3D, sparse-set SoA ECS).

---

## 1. Copy Into Your Game's `AGENTS.md`

Build `<dawnforge>/df` once (`dub build --config=df` in your Dawnforge checkout), then put this in your game repo's `AGENTS.md` / `CLAUDE.md`:

```markdown
## Dawnforge Rules
- Engine checkout: `../dawnforge` (`DF=../dawnforge/df`). All `df` subcommands work directly from this game repo.
- Discover before coding: `$DF api <symbol|--search q>` (<300 tok; never grep engine source), `$DF asset presets`, `$DF scene schema`.
- Large engine docs (>=8k tok in `../dawnforge/docs/README.md`): `grep -n '^##' <doc>` first, read only the section needed.
- D invariants: `@safe:` top-level; `import engine.runtime;` (never `engine.editor.*`); `@component` structs must satisfy `static assert(isPod!T);`; call `game.world.ensureRegistered!T()` at startup.
- Cheapest-first verification (`DF_LOG=warn`): `dub build` -> `$DF scene validate <scene>` -> `$DF shader check <standalone.wgsl>` -> `dub test` (`SimHarness`, 0 GC) -> `$DF sim --scene=<scene> --headless-gpu --shot-at=60 --shot-views=main,top,side,iso --assert-no-gc --assert-no-warnings`.
- Reference templates (always CI-verified): `../dawnforge/examples/external-game/` and `../dawnforge/examples/golden/`.
```

---

## 2. Task-Driven Workflow (Do X -> Run Y)

All `$DF` subcommands (`api`, `asset`, `scene`, `shader check`, `sim`, `live`) auto-locate `<dawnforge>` from the `df` binary while resolving your game's relative paths against your game repo's `cwd`.

| Goal | Command / Action | Notes |
|:---|:---|:---|
| Look up any `engine.*` API | `$DF api <symbol\|--search q>` | `dmd -X` AST + docstrings; `--full`, `--json` |
| Prototype 3D with zero `.glb` files | `$DF asset presets` | 24 OpenPBR materials, 5 lighting presets, 6 `proc://` shapes (`--materials\|--lighting\|--shapes`) |
| Validate or format a KDL level | `$DF scene validate <file.dfscene>` | Checks syntax, `@range`/`@choices`, `proc://`, assets; `fmt` normalizes; `schema [Comp]` lists fields |
| Validate game standalone WGSL | `$DF shader check assets/shaders/*.wgsl` | Post/compute shaders via headless WGPU (~0.13s); `-D NAME`, `--base-dir=<dir>` |
| Validate `surface()`/`displace()` material | `scene.createSurfaceShader(wgsl)` in headless test | Snippets rely on OpenPBR template; see [03_surface_shader.d](../examples/golden/03_surface_shader.d) |
| Check physics, 0-GC & spatial health | `$DF sim --scene=<file> --frames=120 --inspect-at=0,120 --assert-no-gc --assert-no-warnings` | Textual World Oracle: AABBs, frustum visibility, coverage %, `[file:line]` provenance, 9 warning codes |
| Visually inspect layout in 1 image | Add `--headless-gpu --shot-at=120 --shot-views=main,top,side,iso` | Outputs one `768x432` 2x2 PNG contact sheet |
| Debug/tweak a running dev build | `GameConfig.ipcPath = "/tmp/dawnforge.sock";` + `$DF live <cmd>` | `inspect`, `pause`, `step [N]`, `resume`, `set <ent> <Comp.field> <val>`, `shot`, `profile [N]`, `quit` (excluded from release builds) |
| Export a Blender level | `$DF asset blender tools/blender_export_scene.py --blend=level.blend -- --name=level --format=dfscene` | Finds engine exporter automatically; outputs to your game repo (`--format=gesc` for streaming) |

---

## 3. Code vs. Data Architecture (Scaling Beyond One Scene)

Keep a strict separation so agents can iterate cleanly on multi-level games without bloating code or breaking assets:

- **D code (`source/`):** `GameApp` lifecycle, custom POD `@component` structs (`@component`, `@export_`, `@range`, `@choices` from `engine.reflect.attrs`), plain system functions (`world.query!(...)`), and input handling (`g.input.keyDown(Key.w)`). Gameplay systems may use GC during prototyping or opt into `@nogc` + `game.app.frameArena.fmt(...)` for hot loops ([gc-policy.md](gc-policy.md)).
- **KDL scenes (`assets/scenes/*.dfscene`):** static geometry (`proc://` shapes or `.glb`), hierarchy, `lighting="..."`, `fog`, physics bodies, and reflected `component` blocks (including `v1.2.0` nested objects `key prop=val` and arrays `key { item ... }`). Load with `game.loadScene(path)` (resets world + runs `gcReclaimToOs()`) or stream/merge with `loadSceneAdditive(...)`.
- **Live tunables (`assets/*.tune.json`):** gameplay constants reloaded without recompiling (`GameConfig.hotReload = true`, `TunableRegistry`, or `$DF live set`).
- **Deterministic regression tests (`SimHarness` + `.inputs`):** write one `SimHarness` test per mechanic using a fixed `seed` and `.inputs` script (`0 key_down w\n20 key_up w\n`), asserting `sim.inspect().warnings.length == 0` and `sim.measuredGcBytes() == 0` ([04_headless_sim_test.d](../examples/golden/04_headless_sim_test.d)).

**Always start from the CI-verified Golden Examples (do not memorize boilerplate):**
- [examples/external-game/](../examples/external-game/) — external `dub.json` path dependency + `app.d`
- [01_minimal_3d.d](../examples/golden/01_minimal_3d.d) — `GameApp`, `worldBuilder`, presets, `--headless-check`
- [02_ecs_physics.d](../examples/golden/02_ecs_physics.d) — custom POD `@component`, fixed-step system, Box3D bounce
- [03_surface_shader.d](../examples/golden/03_surface_shader.d) — custom WGSL `displace`/`surface` + `App.createHeadless` capture
- [04_headless_sim_test.d](../examples/golden/04_headless_sim_test.d) — `SimHarness`, `.inputs` replay, 0-GC & `WorldOracle` assertions
- [05_scene.dfscene](../examples/golden/05_scene.dfscene) & [proto_room.dfscene](../assets/scenes/proto_room.dfscene) — canonical KDL + zero-GLB `proc://` room

---

## 4. High-Cost Pitfalls

| Pitfall | Fix |
|:---|:---|
| Swapping `game.run(...)` callbacks | `onFixedUpdate` is **1st**, `onUpdate` is **2nd**: `game.run(fixedFn, updateFn)` |
| `string` / `T[]` / `delegate` / `class` in `@component` | Use `StringId` (`world.strings.intern`), `Handle!T`, `EntityId`, or fixed arrays + `static assert(isPod!T)` |
| Missing `game.world.ensureRegistered!MyComp()` | Register every custom component before `query!()` or `loadScene()` |
| Importing `engine.editor.*` in game code | Always `import engine.runtime;` |
| `format()` or `gcReclaimToOs()` inside frame loop | Use `game.app.frameArena.fmt()` per-frame; call `gcReclaimToOs()` only after load screens |
| Mixing D vs. KDL physics names | `EntityBuilder`: `staticBox`/`dynamicBox`/`staticMesh`/`convexHull`; KDL: `physics static triangleMesh` / `physics dynamic convexHull` |
| Passing `surface()`/`displace()` to `df shader check` | `df shader check` validates standalone WGSL only; test material snippets via `scene.createSurfaceShader` in `App.createHeadless` |

---

## 5. Performance Knobs (`v1.3.0`), Shipping (`GEPK` v2) & Deep Dives

- **Optional runtime GPU/quality scaling (`v1.3.0`):** `game.app.setRenderScale(0.5f .. 1.0f)` (scales 3D only, keeps UI native), `game.app.gpu.adapterInfo()`, `terrainRenderer.setQuality(game.app.gpu, TerrainQuality(...))`, and automatic zero-snapshot `WaterRenderer.draw` when `WaterFeature.refraction` and `WaterFeature.ssr` are off.
- **Release export (`GEPK` v2 VFS, `v1.2.0`):** all engine asset loaders read through the zstd-compressed/encrypted VFS. Export standalone Linux/Windows/macOS/Web bundles from `<dawnforge>`:
  `dub run --config=export -- --target=linux-x86_64 --project=/path/to/my-game --assets=assets --protect-assets --embed-pak` ([export-guide.md](export-guide.md)).
- **Subsystem guides (index: [docs/README.md](README.md)):** [game-development-guide.md](game-development-guide.md) · [graphics.md](graphics.md) · [physics-quickstart.md](physics-quickstart.md) · [animation-guide.md](animation-guide.md) · [audio-guide.md](audio-guide.md) · [navigation-guide.md](navigation-guide.md) · [world-pipeline-guide.md](world-pipeline-guide.md).
