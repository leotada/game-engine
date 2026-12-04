# GC Policy and GC-Safe Primitives

Reference for the engine's two-layer GC model. The rules summary lives in [AGENTS.md](../AGENTS.md#gc-policy);
the adoption history is [gc-safe-architecture-plan.md](gc-safe-architecture-plan.md); the research behind the
numbers is [incremental-gc-research.md](incremental-gc-research.md).

## Two layers

Strict in the engine core, permissive for gameplay.

| Layer | GC | `@nogc` | Who writes it |
|:---|:---|:---|:---|
| **Engine core** (`engine/`) | Forbidden in frame path | Required on all frame-loop functions | Engine developers |
| **Gameplay / public API** (systems, game logic) | Allowed by default | Opt-in for performance-critical systems | Game developers |

**The boundary is the frame loop.** Everything inside `engine/` called from `pollEvents()` through `endFrame()`
must be `@nogc`. Gameplay systems that consume `World.query()` ranges are free to use the GC.

**Component data is always strict:**
- Components must pass `isPod!T` (from `engine.core.pod`) — no slices, strings, delegates, class refs, or
  pointers to GC memory.
- Use `Pod!T` in every container declaration. It produces a clear compile error with a link to the docs if violated.
- This ensures the GC never scans the dense arrays in `ComponentStore`, even with thousands of entities.
- Dynamic arrays (`T[]`) used for internal ECS storage are GC roots, but their *contents* (POD structs) are never scanned.

**Gameplay system logic is free:**
- Systems are regular functions — they may allocate, use `string`, `format`, dynamic arrays, closures.
- For performance-critical systems, developers can opt into `@nogc` and use pre-allocated buffers.
- This mirrors Unity's model (C++ engine / C# gameplay) but within a single language.

## GC-safe primitives (`engine.core`)

Four primitives enforce the two-layer model at compile time. Use them whenever game code needs to store data
in engine memory.

### `Pod!T` / `isPod!T` — `engine.core.pod`

Compile-time gate for engine storage. Fails with a descriptive error if `T` contains any GC-traced indirection.

```d
import engine.core.pod : isPod, Pod;

struct Particle { float x, y, vx, vy; ushort kind; }  // ok
struct Bad { string label; }                           // compile error via Pod!Bad

struct ParticlePool(T) { Pod!T[] data; }  // fails loudly if T is not POD
```

**Rule:** Every array or container that lives in engine memory must use `Pod!T`. This is already enforced in
`ComponentStore`; apply it to any new buffer you add.

### `Handle!T` — `engine.core.handle`

8-byte POD typed reference to an engine-owned resource. Replaces class refs and raw pointers when crossing the
gameplay→engine boundary.

```d
import engine.core.handle : Handle;

struct NpcDomain {}
struct SafeNpc { Handle!NpcDomain target; uint hp; }  // POD, no GC cost
```

- `index` + `generation` for use-after-free detection.
- `isNull()` checks `index == 0` (zero-init is null).
- **Rule:** Never store a `class` reference or `T*` in engine storage. Use `Handle!T` instead.

### `StringId` + `StringTable` — `engine.core.strings`

4-byte POD string identifier. Replaces `string` in engine-owned data structures.

```d
import engine.core.strings : StringId, StringTable;

StringTable strings;                          // one per World / asset system
StringId mat = strings.intern("stone");       // game code can still use string
struct Vertex { float x,y,z; StringId mat; }  // POD — no GC cost per vertex
```

- All character data lives in one `char[]` buffer → the GC traces one root regardless of how many strings are interned.
- Intern stable identifiers (material names, dialog keys, asset paths). Use `FrameArena` for per-frame labels.
- **Rule:** Never store a `string` field in any struct that lives beyond one frame in engine memory.

### `FrameArena` — `engine.core.arena`

Per-frame bump-pointer allocator for transient POD data and formatted strings. The engine resets it once per
frame in `endFrame()`.

```d
import engine.core.arena : FrameArena;

void aiSystem(ref World w, ref FrameArena tmp, float dt) {
    auto scratch  = tmp.alloc!int(64);              // dies at frame end
    auto label    = tmp.fmt("npc=%d hp=%d", id, hp); // no GC allocation
    debugOverlay.draw(label);                        // reads it this frame
}
```

- Only `isPod!T` types may be allocated (enforced at compile time).
- `fmt()` wraps `sformat` — never allocates on the GC heap.
- **Rule:** Prefer `FrameArena` over `format()` / `new` for any string or scratch buffer used inside a single frame.

## Why this matters — measured numbers

Benchmark: 1200 frames, 4096 NPCs, same logical workload, `precise:1` GC.

| metric | class graph + `string` fields | `Pod!T` + `Handle!T` + `StringId` + `FrameArena` |
|---|---|---|
| max GC pause | **7.3 ms** | **1.9 ms** (−74%) |
| total pause | 197.9 ms | 3.8 ms (−98%) |
| max frame | 16.1 ms (stalls at 60Hz) | 8.6 ms (within budget) |
| collections | 40 | 3 |

Full methodology and results: [incremental-gc-research.md](incremental-gc-research.md) §7.5.
Implementation plan: [gc-safe-architecture-plan.md](gc-safe-architecture-plan.md).

## Optional plug-in GC: `steadygc` (`symgc`)

The engine ships with `steadygc` (`symgc`) as an **optional, plug-in collector** (`engine/core/gc.d`, `vendor/symgc/`).

- **No custom compiler required:** the engine compiles and runs out-of-the-box with **standard stock DMD**
  (`/usr/bin/dmd`) and **stock LDC**.
- **Three tiers of operation:**
  1. *Tier 1: Stock DMD / LDC + Stock GC (Default)*: plain `dub build` and `dub run`. All `gc.d` hooks gracefully no-op.
  2. *Tier 2: Stock DMD / LDC + SteadyGC*: run with `--DRT-gcopt=gc:sdcq`. SteadyGC runs concurrent sweeping
     without compiler barriers (~1.1–1.3 ms pause).
  3. *Tier 3: Custom Compiler + SteadyGC*: `dub build --config=player-symgc` or `benchmark-symgc`. Uses
     `-preview=gcbarrier` (DMD) / `-gc-card-marking` (LDC) to achieve 0.09–0.13 ms p99 pauses.
- **Graceful fallback:** all `gc.d` functions check `gcIsSteadyGcActive()`. Under stock GC, `gcStepFrameSlack`,
  `gcDefragment`, `gcExcludeCurrentThread`, and `gcBarrierRange` are safe, instant no-ops.
- **Off-hot-path OS reclamation (`gcReclaimToOs`):** `engine.core.gc.gcReclaimToOs()` calls `GC.collect()` +
  `GC.minimize()` to return unused pages/pools to the OS on both stock druntime GC and `steadygc` (draining
  quarantine and running `__sd_gc_defrag`). Call it only after load-time bursts (`GameApp.loadScene`,
  `ExportPipeline` pak builds, `PlayMode.stop`) — never inside the per-frame loop.
- Full architecture: [symgc-multiplatform-integration.md](symgc-multiplatform-integration.md).
