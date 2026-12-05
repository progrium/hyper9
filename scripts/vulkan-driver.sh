#!/usr/bin/env bash
# Builds the h9 Vulkan driver (design/vulkan-driver.md) for the Linux
# host, against native Dawn, for developing it outside a guest:
#
#   scripts/vulkan-driver.sh
#
# 1. Dawn at the pin (.local/src/dawn, from `scripts/fetch.sh dawn`),
#    with src/gpu/vulkan/tint/tint.patch applied, built shared with its
#    SPIR-V reader, and with src/gpu/vulkan/tint
#    (libh9_tint.so, Tint's SPIR-V to WGSL behind a C API) added to its
#    CMake tree, into .local/vulkan-driver/dawn.
# 2. Mesa at the pin (MESA_REV) in .local/src/mesa, with
#    src/gpu/vulkan/mesa.patch applied and src/h9 linked to
#    src/gpu/vulkan, built with -Dvulkan-drivers=h9 into
#    .local/vulkan-driver/mesa.
#
# The driver is .local/vulkan-driver/mesa/src/h9/driver/libvulkan_h9.so,
# and its manifest for running from the build tree is
# h9_devenv_icd.<cpu>.json beside it. Needs cmake, ninja, meson (1.5 or
# later, as Mesa requires; Ubuntu 24.04's is 1.3, so pip install it), clang,
# glslang, and Mesa's build dependencies (python3-mako, libdrm,
# wayland, and xcb). The first build takes about 30 minutes on 4 cores.
#
# Dawn's Vulkan backend loads the Vulkan loader itself, and the loader
# holds a global lock while it creates an instance, so the driver can't
# call into a Dawn that's on the same loader. The script copies the
# loader into Dawn's library directory, where Dawn's dlopen finds it
# first, as a second loader with its own lock.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$H9_ROOT/scripts/pins.sh"

dawn="$H9_LOCAL/src/dawn"
[ -d "$dawn/third_party/abseil-cpp" ] || { echo "vulkan-driver: run scripts/fetch.sh dawn first" >&2; exit 1; }
out="$H9_LOCAL/vulkan-driver"
mkdir -p "$out/pc"

# Tint fixes h9 carries (src/gpu/vulkan/tint/tint.patch), applied to
# a clean copy of the files they touch.
git -C "$dawn" checkout -q -- src/tint/lang/core/ir/validator src/tint/lang/spirv/reader
git -C "$dawn" apply "$H9_ROOT/src/gpu/vulkan/tint/tint.patch"

dout="$out/dawn"
cmake -S "$dawn" -B "$dout" -G Ninja -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
	-DDAWN_BUILD_MONOLITHIC_LIBRARY=SHARED -DDAWN_ENABLE_VULKAN=ON -DDAWN_ENABLE_NULL=ON \
	-DDAWN_ENABLE_SWIFTSHADER=OFF -DDAWN_ENABLE_DESKTOP_GL=OFF -DDAWN_ENABLE_OPENGLES=OFF \
	-DDAWN_USE_X11=OFF -DDAWN_USE_WAYLAND=OFF -DDAWN_USE_GLFW=OFF \
	-DDAWN_BUILD_SAMPLES=OFF -DDAWN_BUILD_TESTS=OFF -DDAWN_BUILD_BENCHMARKS=OFF \
	-DTINT_BUILD_TESTS=OFF -DTINT_BUILD_CMD_TOOLS=OFF -DTINT_BUILD_SPV_READER=ON \
	-DTINT_BUILD_GLSL_WRITER=OFF -DTINT_BUILD_HLSL_WRITER=OFF -DTINT_BUILD_GLSL_VALIDATOR=OFF \
	-DDAWN_WERROR=OFF -DCMAKE_PROJECT_Dawn_INCLUDE="$H9_ROOT/src/gpu/vulkan/tint/dawn.cmake" >/dev/null
ninja -C "$dout" webgpu_dawn h9_tint
loader=$(ldconfig -p | awk '/libvulkan.so.1 / && !f {print $NF; f=1}')
[ -n "$loader" ] && cp -L "$loader" "$dout/src/dawn/native/"

cat >"$out/pc/webgpu_dawn.pc" <<PC
Name: webgpu_dawn
Description: Dawn's native webgpu.h
Version: 0
Cflags: -I$dout/gen/include -I$dawn/include
Libs: -L$dout/src/dawn/native -lwebgpu_dawn -Wl,-rpath,$dout/src/dawn/native
PC
cat >"$out/pc/h9_tint.pc" <<PC
Name: h9_tint
Description: SPIR-V to WGSL for the h9 Vulkan driver
Version: 0
Libs: -L$dout/h9_tint -lh9_tint -Wl,-rpath,$dout/h9_tint
PC

mesa="$H9_LOCAL/src/mesa"
[ -d "$mesa/.git" ] || git init -q "$mesa"
if [ "$(git -C "$mesa" rev-parse -q --verify HEAD || true)" != "$MESA_REV" ]; then
	git -C "$mesa" fetch -q --depth 1 "$MESA_REPO" "$MESA_REV"
	git -C "$mesa" checkout -q --detach "$MESA_REV"
fi
git -C "$mesa" checkout -q -- meson.build meson.options src/meson.build
git -C "$mesa" apply "$H9_ROOT/src/gpu/vulkan/mesa.patch"
ln -sfn "$H9_ROOT/src/gpu/vulkan" "$mesa/src/h9"

mout="$out/mesa"
[ -f "$mout/build.ninja" ] || PKG_CONFIG_PATH="$out/pc" meson setup "$mout" "$mesa" \
	-Dvulkan-drivers=h9 -Dgallium-drivers= -Dplatforms=x11,wayland -Dllvm=disabled \
	-Dglx=disabled -Degl=disabled -Dgbm=disabled -Dopengl=false -Dgles1=disabled \
	-Dgles2=disabled -Dbuildtype=debugoptimized -Dvulkan-layers= -Dtools= -Dvideo-codecs= >/dev/null
ninja -C "$mout" src/h9/driver/libvulkan_h9.so src/h9/driver/h9_devenv_icd.$(uname -m).json
echo "VK_DRIVER_FILES=$mout/src/h9/driver/h9_devenv_icd.$(uname -m).json"
