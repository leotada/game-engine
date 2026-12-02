#!/bin/sh
# Builds the offline-pipeline oracles against an upstream ozz-animation checkout (pinned: 744eb9d):
#   <out-dir>/offline_gen  synthetic builder / optimizer / extractor cases (offline_gen.cc)
#   <out-dir>/gltf2ozz     upstream's glTF importer, built with upstream's CMake (FBX off)
# Usage: build_offline.sh <ozz-animation-dir> <out-dir>
set -e
Z=$(cd "$1" && pwd)
mkdir -p "$2"
O=$(cd "$2" && pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
g++ -std=c++17 -O2 -w -I"$Z/include" -I"$Z/src" -o "$O/offline_gen" "$HERE/offline_gen.cc" \
  $(find "$Z/src/base" "$Z/src/animation/runtime" -name '*.cc') \
  $(find "$Z/src/animation/offline" -maxdepth 1 -name '*.cc')
mkdir -p "$O/cmake"
cmake -S "$Z" -B "$O/cmake" -DCMAKE_BUILD_TYPE=Release -Dozz_build_fbx=OFF -Dozz_build_samples=OFF \
  -Dozz_build_howtos=OFF -Dozz_build_tests=OFF -Dozz_build_postfix=OFF > "$O/cmake.log"
cmake --build "$O/cmake" --target gltf2ozz -j > "$O/build.log"
cp "$O/cmake/src/animation/offline/gltf/gltf2ozz" "$O/gltf2ozz"
