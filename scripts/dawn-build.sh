#!/usr/bin/env bash
# Builds Dawn at the pin (DAWN_REV) for the host, with Zig's clang and
# libc++, so its static libraries link into h9's zig build with no
# other C++ runtime: -Dgpu=dawn (design/gpu-device.md). Needs
# `scripts/fetch.sh dawn` first, and cmake and ninja.
#
#   scripts/dawn-build.sh [target]   (default: the host's, as fetch.sh names it)
#
# Leaves .local/dawn/<target>/{include,lib} and, in .local/dawn,
# dawn-<rev>-<target>.tar.gz, the tarball fetch.sh unpacks from
# $H9_DAWN_DIST. Linux builds Vulkan and Null; macOS Metal and Null.
# The first build takes about 15 minutes on 4 cores.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$H9_ROOT/scripts/pins.sh"

src="$H9_LOCAL/src/dawn"
[ -d "$src/third_party/abseil-cpp" ] || { echo "dawn-build: run scripts/fetch.sh dawn first" >&2; exit 1; }
case "${1:-$(uname -s)-$(uname -m)}" in
Linux-x86_64|x86_64-linux-gnu) target=x86_64-linux-gnu zt=x86_64-linux-gnu.2.31 ;;
Linux-aarch64|aarch64-linux-gnu) target=aarch64-linux-gnu zt=aarch64-linux-gnu.2.31 ;;
Darwin-arm64|aarch64-macos) target=aarch64-macos zt=native ;;
Darwin-x86_64|x86_64-macos) target=x86_64-macos zt=native ;;
*) echo "dawn-build: unknown target ${1:-}" >&2; exit 2 ;;
esac

wrap="$H9_LOCAL/dawn/zig-$target"
mkdir -p "$wrap"
# The macOS SDK's Metal headers use INFINITY without including math.h,
# which Apple's libc++ includes on the way and Zig's doesn't.
pre=
case $target in *-macos) pre='-include math.h ' ;; esac
for t in cc c++; do
	printf '#!/bin/sh\nexec zig %s -target %s %s"$@"\n' "$t" "$zt" "$pre" >"$wrap/$t"
done
printf '#!/bin/sh\nexec zig ar "$@"\n' >"$wrap/ar"
printf '#!/bin/sh\nexec zig ranlib "$@"\n' >"$wrap/ranlib"
chmod +x "$wrap"/*

backends=(-DDAWN_ENABLE_VULKAN=ON -DDAWN_ENABLE_METAL=OFF)
case $target in *-macos) backends=(-DDAWN_ENABLE_VULKAN=OFF -DDAWN_ENABLE_METAL=ON) ;; esac

out="$H9_LOCAL/dawn/build-$target"
prefix="$H9_LOCAL/dawn/$target"
cmake -S "$src" -B "$out" -G Ninja -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_C_COMPILER="$wrap/cc" -DCMAKE_CXX_COMPILER="$wrap/c++" \
	-DCMAKE_AR="$wrap/ar" -DCMAKE_RANLIB="$wrap/ranlib" \
	-DDAWN_BUILD_MONOLITHIC_LIBRARY=STATIC -DDAWN_ENABLE_INSTALL=ON -DTINT_ENABLE_INSTALL=OFF \
	"${backends[@]}" -DDAWN_ENABLE_NULL=ON -DDAWN_ENABLE_SWIFTSHADER=OFF \
	-DDAWN_ENABLE_DESKTOP_GL=OFF -DDAWN_ENABLE_OPENGLES=OFF \
	-DDAWN_USE_X11=OFF -DDAWN_USE_WAYLAND=OFF -DDAWN_USE_GLFW=OFF \
	-DDAWN_BUILD_SAMPLES=OFF -DDAWN_BUILD_TESTS=OFF -DDAWN_BUILD_BENCHMARKS=OFF \
	-DTINT_BUILD_TESTS=OFF -DTINT_BUILD_CMD_TOOLS=OFF -DTINT_BUILD_SPV_READER=OFF \
	-DTINT_BUILD_GLSL_WRITER=OFF -DTINT_BUILD_HLSL_WRITER=OFF -DTINT_BUILD_GLSL_VALIDATOR=OFF \
	-DDAWN_ENABLE_SPIRV_VALIDATION=OFF -DDAWN_WERROR=OFF \
	-DCMAKE_INSTALL_PREFIX="$prefix" >/dev/null
ninja -C "$out" webgpu_dawn dawn_wire dawn_proc
rm -rf "$prefix"
# Dawn's install step also wants targets this build skips; what it
# installs before failing is the headers and libwebgpu_dawn.
cmake --install "$out" >/dev/null 2>&1 || true
cp "$out/src/dawn/wire/libdawn_wire.a" "$out/src/dawn/libdawn_proc.a" "$prefix/lib/"
cp -R "$src/include/dawn/wire/." "$prefix/include/dawn/wire/"
cp "$out"/gen/include/dawn/wire/client/*.h "$prefix/include/dawn/wire/client/"
if command -v strip >/dev/null && [ "${target%-macos}" = "$target" ]; then strip -g "$prefix"/lib/*.a; fi
echo "$DAWN_REV" >"$prefix/REVISION"
stage="$H9_LOCAL/dawn/stage"
rm -rf "$stage" && mkdir -p "$stage" && cp -R "$prefix" "$stage/dawn-$DAWN_REV-$target"
tar czf "$H9_LOCAL/dawn/dawn-$DAWN_REV-$target.tar.gz" -C "$stage" "dawn-$DAWN_REV-$target"
rm -rf "$stage"
echo "dawn: $prefix, $H9_LOCAL/dawn/dawn-$DAWN_REV-$target.tar.gz"
