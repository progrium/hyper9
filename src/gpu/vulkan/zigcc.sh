#!/bin/sh
# zig cc (or c++, with $1) for target $2, as a compiler Meson can drive
# when it cross-compiles Mesa (src/gpu/vulkan/build.zig). Mesa links its
# drivers with "-Wl,--version-script" and the script as the next
# argument, which ld takes but zig's linker driver reads as an input
# file, so the two are joined.
lang=$1 target=$2
shift 2
for a; do
	shift
	if [ -n "${vs-}" ]; then
		set -- "$@" "-Wl,--version-script=$a"
		unset vs
	elif [ "$a" = -Wl,--version-script ]; then
		vs=1
	else
		set -- "$@" "$a"
	fi
done
exec "${ZIG:-zig}" "$lang" -target "$target" "$@"
