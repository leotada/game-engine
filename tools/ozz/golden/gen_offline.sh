#!/bin/sh
# Regenerates the offline-pipeline fixtures (plan-ozz-animation-port.md §15):
#   assets/animation/test/gltf/<model>.gltf          inputs, copied from upstream media/gltf/khronos
#   assets/animation/test/offline/<model>/<set>/     upstream gltf2ozz output per config set
#   assets/animation/test/offline/synthetic/         offline_gen cases (<case>.raw + <case>.ozz)
# Usage: gen_offline.sh <ozz-animation-dir> <oracle-dir from build_offline.sh>
set -e
Z=$(cd "$1" && pwd)
O=$(cd "$2" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
IN="$ROOT/assets/animation/test/gltf"
OUT="$ROOT/assets/animation/test/offline"
MODELS="rigged_simple box_animated interpolation_test cesium_man"

mkdir -p "$IN"
for m in $MODELS; do cp "$Z/media/gltf/khronos/$m.gltf" "$IN/"; done
cp "$Z/media/gltf/khronos/interpolation_test.bin" "$Z/media/gltf/khronos/README.md" "$IN/"

rm -rf "$OUT"
for m in $MODELS; do
  for cfg in "$HERE"/offline_configs/*.json; do
    set_name=$(basename "$cfg" .json)
    dir="$OUT/$m/$set_name"
    mkdir -p "$dir"
    (cd "$dir" && "$O/gltf2ozz" --file="$IN/$m.gltf" --config_file="$cfg" --log_level=silent)
  done
done

# Raw (unoptimized) cesium_man archives feed the real-data optimizer case; they are not committed.
RAW=$(mktemp -d)
(cd "$RAW" && "$O/gltf2ozz" --file="$IN/cesium_man.gltf" --log_level=silent \
  --config='{"skeleton":{"import":{"raw":true}},"animations":[{"raw":true,"optimize":false}]}')
mkdir -p "$OUT/synthetic"
"$O/offline_gen" "$OUT/synthetic" "$RAW/skeleton.ozz" "$RAW/animation_0.ozz" cesium_man
rm -rf "$RAW"
