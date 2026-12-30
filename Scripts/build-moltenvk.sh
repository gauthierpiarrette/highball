#!/bin/bash
# Reproducible build of the engine's MoltenVK component: a pinned upstream tag plus Highball's
# patches, x86_64 only (the engine's Wine is x86_64 under Rosetta), packaged as the tarball the
# engine manifest points at. Usage: Scripts/build-moltenvk.sh [tag] [out-dir]
# Set MVK_USE_METAL_PRIVATE_API=1 for a separate private-API archive. For X4:
# MVK_USE_METAL_PRIVATE_API=1 MVK_PATCHES="shadow-import linear-fallback shadow-readback" \
#   Scripts/build-moltenvk.sh v1.4.2
set -euo pipefail
TAG="${1:-v1.4.1}"
OUT="${2:-$(pwd)/build-moltenvk}"
PRIVATE_API="${MVK_USE_METAL_PRIVATE_API:-0}"
case "$PRIVATE_API" in
  0|1) ;;
  *) echo "MVK_USE_METAL_PRIVATE_API must be 0 or 1" >&2; exit 1 ;;
esac
PATCHES="$(cd "$(dirname "$0")/.." && pwd)/spike/patches"
WORK="$(mktemp -d)"
echo "[moltenvk] tag $TAG, work dir $WORK"
git clone -q --depth 1 --branch "$TAG" https://github.com/KhronosGroup/MoltenVK.git "$WORK/src"
cd "$WORK/src"
# Upstream's Makefile passes this setting through GCC_PREPROCESSOR_DEFINITIONS.
# Reject unsupported tags before fetching dependencies or building.
if [ "$PRIVATE_API" = 1 ]; then
  grep -q 'MVK_USE_METAL_PRIVATE_API=1' README.md || {
    echo "$TAG does not document the private-API build setting" >&2; exit 1;
  }
fi
# The patches, by name (spike/patches/moltenvk-<name>.patch), in this order: shadow-import (the Sims,
# 32-bit Vulkan titles) and linear-fallback (Red Dead Redemption 2's linear 3D and mipmapped images). The
# Wine 11 engines ship 1.4.2 with both; the Wine 10 engines ship 1.4.1 with shadow-import only, which
# MVK_PATCHES="shadow-import" builds. The package name lists the patches it carries.
# shadow-readback (2026-10-08, highball#283) goes after shadow-import: it copies what the GPU writes into the
# shadowed memory back to the game's pages when a submission completes, so a 32-bit game's readbacks stop being
# stale; MVK_PATCHES="shadow-import shadow-readback" built moltenvk-1.4.1-shadow-import-1-shadow-readback-1, published
# in the engine-components release and not yet referenced by any engine manifest.
# device-memory-cap (2026-10-27, highball#398) comes next: HB_MVK_DEVICE_MEMORY_PERCENT caps the device-local heap
# and its budget at that share of the Mac's memory, so a game that sizes its streaming from them stops growing
# into swap. Inert unless the variable is set.
# cache-drawid-present and lenient-interfaces (2026-10-29, highball#125) go last, ported from DiAvisoo's
# MoltenVK-Detroit (alexdremov's and squidbus's work in KhronosGroup/MoltenVK#2054) for Detroit: Become Human.
# cache-drawid-present fixes three bugs any game can hit, so it is always on: vkGetPipelineCacheData() wrote
# nothing when the cache size was not known yet, the draw ID of a direct draw was written at the wrong place, and
# a finished present read its swapchain after letting go of the image. lenient-interfaces is inert unless
# HB_MVK_LENIENT_INTERFACES=1: then a vertex attribute the pipeline does not describe gets a placeholder, and a
# color attachment whose float or integer kind differs from the fragment output takes the output's kind. Both
# apply on bare 1.4.2 too.
# idtech-features (2026-12-25, highball#666) goes after lenient-interfaces and applies on bare 1.4.2 too. It is inert
# unless HB_MVK_IDTECH_FEATURES=1, and an empty or any other value changes nothing. With it, MoltenVK reports
# subgroup operations in the vertex, geometry and tessellation evaluation stages and the geometryShader,
# depthBounds, wideLines and shaderCullDistance features on any GPU, with the line width range of 1 to 8 that
# follows from wideLines. Reports in KhronosGroup/MoltenVK#2830 say DOOM Eternal checks for all of them. voiatile's
# MoltenVK 1.4.3 reported the same and also set an AMD vendor ID inside MoltenVK, and with it the game reached its
# menu and over an hour of play (github.com/voiatile/doom-eternal-moltenvk). Highball sets the vendor ID in Wine
# instead (highball-engine patches/0058, HB_VK_VENDOR_ID), so MoltenVK keeps its Apple paths and the setup is not
# the same as that run. MoltenVK does not implement most of this. A pipeline's geometry shader is left out, the
# depth bounds test does nothing unless the GPU already has it, lines stay one pixel wide, and a shader that
# writes cull distances may fail to compile, so the variable is for games that only check for these.
# fragment-inputs (2026-12-26, highball#882) goes last and applies on bare 1.4.2 too. It is alexdremov's fragment
# input matching from DiAvisoo's MoltenVK-Detroit, which the 2026-10-29 port left out because it needs his SPIRV-Cross
# PR (KhronosGroup/SPIRV-Cross#2639, still open). Vulkan lets a fragment shader read an input the vertex shader never
# writes, Metal refuses to link that pipeline, and Detroit: Become Human crashes there in the chapter "Fugitives".
# Under HB_MVK_LENIENT_INTERFACES=1, the variable Detroit's recipe already sets, such an input of 32-bit float, int or
# uint type gets a vertex output of that type that is never written. A pipeline with nothing to pad converts as
# before, and the shader library cache never lets a library without the output serve a pipeline that needs it. The
# PR comes as spike/patches/spirv-cross-fragment-inputs.patch, applied to SPIRV-Cross below whenever fragment-inputs
# is named, with a check that pads only what this patch asks for. Measured 2026-12-26 on an M1 Pro under macOS 27.0
# with SPIRV-Cross's command line tool and MoltenVK's own converter on test shaders, linked by Metal: before, Metal
# refuses the pipeline with the error in highball#882, and with the patches and the variable it links float4, int4,
# uint4, float2 and array inputs. Without the variable, or with nothing to pad, the MSL is byte for byte 1.4.2's. A
# 16 or 8 bit input, two unwritten inputs packed into one location, a location the vertex shader writes with another
# type, and tessellated pipelines stay unfixed.
# The Wine 11 set, in order: shadow-import linear-fallback shadow-readback device-memory-cap cache-drawid-present
# lenient-interfaces idtech-features fragment-inputs. The .github/workflows/build-moltenvk.yml job runs
# this script with that set.
read -r -a PATCH_NAMES <<< "${MVK_PATCHES:-shadow-import linear-fallback}"
SPVC_NAMES=""
for NAME_ in "${PATCH_NAMES[@]}"; do
  PATCH="$PATCHES/moltenvk-$NAME_.patch"
  echo "[moltenvk] applying $(basename "$PATCH")"
  git apply --check "$PATCH"
  git apply "$PATCH"
  if [ -f "$PATCHES/spirv-cross-$NAME_.patch" ]; then SPVC_NAMES="$SPVC_NAMES $NAME_"; fi
done
# A patch that also needs SPIRV-Cross changed has spike/patches/spirv-cross-<name>.patch beside it. fetchDependencies
# checks External/SPIRV-Cross out by force at the revision MoltenVK pins, which would throw away a patch applied there
# first, and builds it in the same run. So the pinned revision is fetched and patched here, and --spirv-cross-root
# (an absolute path) makes fetchDependencies link it in instead. The headers MoltenVK compiles against come from the
# same folder. With no such patch named, fetchDependencies fetches SPIRV-Cross itself as before.
DEPS_ARGS=(--macos)
if [ -n "$SPVC_NAMES" ]; then
  SPVC="$WORK/SPIRV-Cross"
  SPVC_REV="$(cat ExternalRevisions/SPIRV-Cross_repo_revision)"
  echo "[moltenvk] SPIRV-Cross $SPVC_REV"
  git init -q "$SPVC"
  git -C "$SPVC" fetch -q --depth 1 https://github.com/KhronosGroup/SPIRV-Cross.git "$SPVC_REV"
  git -C "$SPVC" checkout -q FETCH_HEAD
  for NAME_ in $SPVC_NAMES; do
    PATCH="$PATCHES/spirv-cross-$NAME_.patch"
    echo "[moltenvk] applying $(basename "$PATCH") to SPIRV-Cross"
    git -C "$SPVC" apply --check "$PATCH"
    git -C "$SPVC" apply "$PATCH"
  done
  DEPS_ARGS+=(--spirv-cross-root "$SPVC")
fi
./fetchDependencies "${DEPS_ARGS[@]}"
xcodebuild build -project MoltenVKPackaging.xcodeproj -scheme "MoltenVK Package (macOS only)" \
  -destination "generic/platform=macOS" -configuration Release ARCHS=x86_64 ONLY_ACTIVE_ARCH=NO \
  GCC_PREPROCESSOR_DEFINITIONS="\$(inherited) MVK_USE_METAL_PRIVATE_API=$PRIVATE_API" -quiet
# The dynamic dylib, explicitly: 1.4.2's package also carries static and xcframework copies
# under Package/Release, and `find | head -1` picked one without the patch markers.
DYLIB="Package/Release/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib"
test -f "$DYLIB"
# Read the strings once: `strings | grep -q` under pipefail failed when grep stopped reading early
# and strings died of SIGPIPE, which reads as a missing patch (2026-10-07).
MARKS="$(strings -a "$DYLIB")"
for NAME_ in "${PATCH_NAMES[@]}"; do
  grep -q "HIGHBALL $NAME_" <<< "$MARKS" || { echo "patch missing from build: $NAME_"; exit 1; }
done
for NAME_ in $SPVC_NAMES; do
  grep -q "HIGHBALL spirv-cross $NAME_" <<< "$MARKS" || { echo "SPIRV-Cross patch missing from build: $NAME_"; exit 1; }
done
mkdir -p "$OUT/pkg" && cp "$DYLIB" "$OUT/pkg/libMoltenVK.dylib"
VARIANT=""
if [ "$PRIVATE_API" = 1 ]; then VARIANT="-private-api-1"; fi
NAME="moltenvk-${TAG#v}$(printf -- "-%s-1" "${PATCH_NAMES[@]}")${VARIANT}-x86_64.tar.gz"
tar -czf "$OUT/$NAME" -C "$OUT/pkg" libMoltenVK.dylib
echo "[moltenvk] $OUT/$NAME"
echo "  sha256: $(shasum -a 256 "$OUT/$NAME" | awk '{print $1}')"
echo "  size:   $(stat -f %z "$OUT/$NAME")"
