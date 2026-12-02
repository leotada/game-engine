# ozz-animation test fixtures

Binary archives copied from ozz-animation (MIT, (c) Guillaume Blanc),
`media/bin/` at commit 744eb9d. Used by the `engine.animation` unit tests.
See `source/engine/animation/LICENSE-ozz-animation.md`.

## Offline pipeline fixtures

- `gltf/`: Khronos glTF 2.0 sample models (`box_animated`, `cesium_man`, `rigged_simple`: CC BY 4.0;
  `interpolation_test`: CC0), copied from ozz-animation `media/gltf/khronos/`. See `gltf/README.md`
  and `docs/third-party-licenses.md`.
- `offline/<model>/<set>/`: upstream `gltf2ozz` output for each config in
  `tools/ozz/golden/offline_configs/<set>.json`.
- `offline/synthetic/`: `offline_gen` cases, `<case>.raw` (inputs) + `<case>.ozz` (expected output).

Regenerate with `tools/ozz/golden/gen_offline.sh` (see `tools/ozz/golden/README.md`).
