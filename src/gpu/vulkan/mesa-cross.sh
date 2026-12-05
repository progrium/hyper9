#!/bin/sh
# Cross-compiles the h9 Vulkan driver (libvulkan_h9.so) for an h9 guest
# with zig cc, for zig build vulkan-driver (src/gpu/vulkan/build.zig):
#
#   mesa-cross.sh mesa build zig-target cpu-family dawn-gen \
#     dawn-version dawn-include webgpu-libdir tint-libdir out
#
# mesa is Mesa's source with mesa.patch applied and src/h9 linked, build
# a directory to build in (kept, so a rebuild is incremental),
# zig-target a zig target such as aarch64-linux-gnu.2.28, cpu-family
# Meson's (aarch64 or x86_64), dawn-gen, dawn-version, and dawn-include
# the directories with Dawn's generated, version, and own headers
# for webgpu.h, and
# webgpu-libdir and tint-libdir the
# directories with libwebgpu_h9.so and libh9_tint.so. The driver and its
# manifest, h9_icd.<cpu>.json, which names /usr/lib/libvulkan_h9.so,
# go into out.
#
# The build is headless (no X11 or Wayland WSI) and without DRM, zlib,
# zstd, Expat, or LLVM, so the driver needs only libc,
# libwebgpu_h9.so, and libh9_tint.so, which it finds beside itself.
set -eu
mesa=$1 build=$2 target=$3 family=$4 gen=$5 ver=$6 inc=$7 webgpu=$8 tint=$9 out=${10}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$build/pc" "$build/deps/lib" "$out"

# Copies at fixed paths, which Meson's configuration keeps, of what comes
# from zig's cache, whose paths change with their contents.
rm -rf "$build/deps/gen" "$build/deps/ver"
cp -R "$gen" "$build/deps/gen"
cp -R "$ver" "$build/deps/ver"
cp "$webgpu/libwebgpu_h9.so" "$tint/libh9_tint.so" "$build/deps/lib/"
gen=$build/deps/gen ver=$build/deps/ver
case $inc in /*) ;; *) inc=$PWD/$inc ;; esac

cat >"$build/pc/webgpu_h9.pc" <<PC
Name: webgpu_h9
Description: The h9 guest's webgpu.h over Dawn Wire
Version: 0
Cflags: -I$gen -I$ver -I$inc
Libs: -L$build/deps/lib -lwebgpu_h9
PC
cat >"$build/pc/h9_tint.pc" <<PC
Name: h9_tint
Description: SPIR-V to WGSL for the h9 Vulkan driver
Version: 0
Libs: -L$build/deps/lib -lh9_tint
PC
cat >"$build/cross.ini" <<INI
[binaries]
c = ['$here/zigcc.sh', 'cc', '$target']
cpp = ['$here/zigcc.sh', 'c++', '$target']
ar = ['${ZIG:-zig}', 'ar']
ranlib = ['${ZIG:-zig}', 'ranlib']
pkg-config = 'pkg-config'

[properties]
pkg_config_libdir = '$build/pc'

[built-in options]
c_link_args = ['-s', '-Wl,-rpath,\$ORIGIN']
cpp_link_args = ['-s', '-Wl,-rpath,\$ORIGIN']

[host_machine]
system = 'linux'
cpu_family = '$family'
cpu = '$family'
endian = 'little'
INI

# Meson reads the cross file and the .pc files only when it configures, so
# a change to them configures again, from scratch (a --reconfigure keeps
# the dependencies it found).
config=$(cat "$build/cross.ini" "$build/pc/"*.pc)
if [ ! -f "$build/meson/build.ninja" ]; then setup=
elif [ "$config" != "$(cat "$build/config" 2>/dev/null)" ]; then setup=--wipe
else setup=skip
fi
[ "$setup" = skip ] || meson setup $setup "$build/meson" "$mesa" --cross-file "$build/cross.ini" \
	--prefix=/usr --libdir=lib -Dbuildtype=release -Db_ndebug=true \
	-Dvulkan-drivers=h9 -Dh9-webgpu=webgpu_h9 -Dgallium-drivers= -Dplatforms= \
	-Dvulkan-layers= -Dtools= -Dvideo-codecs= -Dllvm=disabled -Dglx=disabled \
	-Degl=disabled -Dgbm=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled \
	-Dzlib=disabled -Dzstd=disabled -Dexpat=disabled -Dxmlconfig=disabled \
	-Dshader-cache=disabled -Dlibunwind=disabled -Dvalgrind=disabled \
	-Dlmsensors=disabled >"$build/setup.log" || { cat "$build/setup.log" >&2; exit 1; }
printf '%s' "$config" >"$build/config"
# Installing takes off the build tree's RUNPATH entries, leaving $ORIGIN.
rm -rf "$build/dest"
meson install -C "$build/meson" --destdir "$build/dest" --tags runtime --quiet >"$build/install.log" 2>&1 ||
	{ cat "$build/install.log" >&2; exit 1; }
cp "$build/dest/usr/lib/libvulkan_h9.so" "$build/dest/usr/share/vulkan/icd.d/h9_icd.$family.json" "$out/"
