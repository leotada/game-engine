# Meshoptimizer Port Rules (`source/engine/meshopt/`)

- **Bit-exactness with upstream meshoptimizer v1.3:** never import `std.math` (80-bit `real` precision diverges from C float/double) or `std.algorithm.sort` inside `engine.meshopt`.
- Use `core.stdc.math` (`sqrtf`, `floorf`, etc.) and the internal sorts in `engine.meshopt.internal.sort` (enforced by `meshopt-no-std-math` in `tools/lint.d`).
- **Load-time only:** `optimizeMesh` (`engine.meshopt.pipeline`) and simplification/codec routines run at import/load time, never in the frame loop.
