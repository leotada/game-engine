# Math Subsystem Rules (`source/engine/math/`)

- **DMD `-inline` SIMD struct return bug:** DMD 2.113+ segfaults with `-inline` when returning a struct constructor call from a union-based SIMD struct (e.g., `return V(v * o.v);`).
- Always build the result in a named local first (`V r; r.v = ...; return r;`). See [docs/dmd-inline-crash.md](../../../docs/dmd-inline-crash.md).
- Keep all math operations `pure nothrow @nogc @safe` where possible.
