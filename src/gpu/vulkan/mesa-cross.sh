#!/bin/sh
# Cross-compiles the h9 Vulkan driver (libvulkan_h9.so) for an h9 guest
# with zig cc, for zig build vulkan-driver (src/gpu/vulkan/build.zig):
#
#   mesa-cross.sh mesa build zig-target cpu-family dawn-gen \
#     dawn-version dawn-include webgpu-libdir tint-libdir out [wayland-root]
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
# The build is without DRM, zlib, zstd, Expat, or LLVM, so the driver
# needs only libc, libwebgpu_h9.so, and libh9_tint.so, which it finds
# beside itself. With wayland-root, a Linux root for the same target with
# libwayland-client, libxcb, libX11, and libxshmfence and their headers
# (h9wl's gui-<arch>), it has Wayland and X11 WSI too, and needs those
# libraries from the guest; without it, it's headless
# (VK_EXT_headless_surface).
set -eu
mesa=$1 build=$2 target=$3 family=$4 gen=$5 ver=$6 inc=$7 webgpu=$8 tint=$9 out=${10} wl=${11:-}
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
platforms=
rm -f "$build/pc/wayland-"*.pc "$build/pc/x"*.pc "$build/pc/"*proto.pc "$build/pc/libffi.pc" "$build/native.ini"
if [ -n "$wl" ]; then
	# The root's .pc files, made to name it: a pkg-config sysroot would
	# apply to the ones above too. X11's WSI takes xcb and its extensions,
	# x11-xcb, and xshmfence, with what they require (x11, xau, xdmcp, and
	# xorgproto's xproto and kbproto).
	for f in "$wl"/usr/lib/pkgconfig/wayland-client.pc "$wl"/usr/lib/pkgconfig/wayland-server.pc \
		"$wl"/usr/lib/pkgconfig/x*.pc "$wl"/usr/lib/pkgconfig/*proto.pc; do
		[ -f "$f" ] || continue
		sed "s|^prefix=.*|prefix=$wl/usr|" "$f" >"$build/pc/$(basename "$f")"
	done
	# libwayland-client.so's own dependency, for the linker, and a .pc for
	# it, which the root (without libffi-dev) lacks.
	cp -L "$wl"/usr/lib/libffi.so.* "$build/deps/lib/"
	printf 'Name: libffi\nDescription: libffi\nVersion: 3\n' >"$build/pc/libffi.pc"
	platforms=wayland
	[ -f "$build/pc/xcb.pc" ] && [ -f "$build/pc/x11-xcb.pc" ] && [ -f "$build/pc/xshmfence.pc" ] && platforms=wayland,x11
	# A wayland-scanner of the root's libwayland version, which Mesa
	# requires: the build machine's, or else the Alpine root's for the
	# build machine (gui-amd64 or gui-arm64 beside wl), run by its own
	# musl loader.
	want=$(sed -n 's/^Version: *//p' "$wl/usr/lib/pkgconfig/wayland-client.pc")
	scanner=$(command -v wayland-scanner || true)
	if [ -z "$scanner" ] || [ "$("$scanner" --version 2>&1)" != "wayland-scanner $want" ]; then
		case $(uname -m) in x86_64) h=amd64 l=x86_64 ;; aarch64) h=arm64 l=aarch64 ;; *) h= ;; esac
		r=$(dirname "$wl")/gui-$h
		[ -n "$h" ] && [ -x "$r/usr/bin/wayland-scanner" ] ||
			{ echo "mesa-cross: needs wayland-scanner $want, or $r" >&2; exit 1; }
		scanner=$build/wayland-scanner
		printf '#!/bin/sh\nexec "%s" --library-path "%s" "%s" "$@"\n' \
			"$r/lib/ld-musl-$l.so.1" "$r/usr/lib:$r/lib" "$r/usr/bin/wayland-scanner" >"$scanner"
		chmod +x "$scanner"
	fi
	# Meson's Wayland module asks the build machine's pkg-config first.
	mkdir -p "$build/pc-native"
	printf 'wayland_scanner=%s\nName: Wayland Scanner\nDescription: x\nVersion: %s\n' \
		"$scanner" "$want" >"$build/pc-native/wayland-scanner.pc"
	printf "[binaries]\nwayland-scanner = '%s'\n\n[built-in options]\npkg_config_path = '%s'\n" \
		"$scanner" "$build/pc-native" >"$build/native.ini"
fi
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
# the dependencies it found, and a --wipe the options it was given).
native=
[ -f "$build/native.ini" ] && native="--native-file $build/native.ini"
config=$(cat "$build/cross.ini" "$build/pc/"*.pc; echo "$platforms $native")
if [ ! -f "$build/meson/build.ninja" ]; then setup=
elif [ "$config" != "$(cat "$build/config" 2>/dev/null)" ]; then rm -rf "$build/meson"; setup=
else setup=skip
fi
[ "$setup" = skip ] || meson setup $setup $native "$build/meson" "$mesa" --cross-file "$build/cross.ini" \
	--prefix=/usr --libdir=lib -Dbuildtype=release -Db_ndebug=true \
	-Dvulkan-drivers=h9 -Dh9-webgpu=webgpu_h9 -Dgallium-drivers= -Dplatforms=$platforms \
	-Dvulkan-layers= -Dtools= -Dvideo-codecs= -Dllvm=disabled -Dglx=disabled \
	-Degl=disabled -Dgbm=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled \
	-Dzlib=disabled -Dzstd=disabled -Dexpat=disabled -Dxmlconfig=disabled \
	-Dshader-cache=disabled -Dlibunwind=disabled -Dvalgrind=disabled \
	-Dlmsensors=disabled >"$build/setup.log" || { cat "$build/setup.log" >&2; exit 1; }
printf '%s' "$config" >"$build/config"
# Only the driver: wayland-protocols' own headers need a newer
# wayland-scanner than Alpine's. Installing takes off the build tree's
# RUNPATH entries, leaving $ORIGIN.
ninja -C "$build/meson" src/h9/driver/libvulkan_h9.so src/h9/driver/h9_icd.$family.json >"$build/ninja.log" ||
	{ cat "$build/ninja.log" >&2; exit 1; }
rm -rf "$build/dest"
meson install -C "$build/meson" --no-rebuild --destdir "$build/dest" --tags runtime --quiet >"$build/install.log" 2>&1 ||
	{ cat "$build/install.log" >&2; exit 1; }
cp "$build/dest/usr/lib/libvulkan_h9.so" "$build/dest/usr/share/vulkan/icd.d/h9_icd.$family.json" "$out/"
