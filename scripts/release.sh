#!/usr/bin/env bash
# Builds release assets into .local/dist/<version>/ for a GitHub release:
#
#   h9-<version>-<target>.tar.gz|zip      MIT: h9, with hcpu, h9's own CPUs,
#                                         as the hcpu engine (a .zip for
#                                         macOS and Windows)
#   h9-bare-<version>-<target>.tar.gz|zip MIT: the same h9 without the
#                                         built-in root's commands
#                                         (-Dbare), for hosts that always
#                                         pass a root
#   h9-web-<version>.tar.gz               MIT: the web host
#                                         (h9.wasm, h9-web.js, h9-node,
#                                         the demo page and its root archive)
#   h9ns-<version>.tar.gz                 MIT: the namespace kernel for the
#                                         web (h9ns.wasm, h9ns.js, and the
#                                         JS files they import)
#   h9ns-<version>-<target>.tar.gz        MIT: the namespace kernel as a
#                                         static library (libh9ns.a, h9ns.h)
#   libh9-<version>-<target>.tar.gz|zip   MIT: h9's C ABI as a shared
#                                         library (libh9.so, libh9.dylib, or
#                                         h9.dll, and h9.h), which go-libh9
#                                         fetches
#   SHA256SUMS
#
# Every binary is built from an unpacked `git archive` of HEAD, not the
# checkout, so what ships is exactly the commit. There's one licence:
# hcpu, always built in, is the emulator and there is no h9-emu
# (design/epoch-0/hcpu.md).
#
#   scripts/release.sh [version]    (default: git describe --tags --always;
#                                    a leading "v" is dropped, so v0.1.0
#                                    builds 0.1.0)
#
# H9_DIST overrides the .local/dist directory the version's folder goes in.
#
# SIGN_IDENTITY signs the macOS h9 and libh9 as that identity, such as
# "Developer ID Application: Name (TEAMID)", with the hardened runtime and a
# secure timestamp; without it they're signed ad hoc. NOTARY_PROFILE, a
# keychain profile saved with `xcrun notarytool store-credentials`, then
# notarizes the macOS h9 and h9-bare zips. A lone binary can't have a
# ticket stapled to it, so Gatekeeper checks it online the first time it runs.
#
# Needs a clean checkout (tracked files), and the built-in root's trees
# from `zig build slim -Darch=arm64`, `-Darch=amd64`, and `-Darch=386`
# (.local/9front/slim-<release>-<arch>), which every h9 and libh9 embeds.
# The source copy has no .local, so the builds take them from the
# checkout's, and fail without them. The web host's root archive
# comes from the 386 root tree (scripts/mkroot.py --arch 386), when there
# is one. Runs on macOS, which can build every target.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$H9_ROOT/scripts/pins.sh"
cd "$H9_ROOT"

# Targets for h9. Each runs on its host's hypervisor where there is one,
# and on hcpu where there isn't. Not Windows on ARM: the kernel's stack
# switch (src/kern/sched/cont.zig) has no Windows arm64 version yet.
H9_TARGETS="aarch64-macos aarch64-linux-musl x86_64-linux-musl x86_64-windows-gnu"

die() { echo "release: $*" >&2; exit 1; }

# "-" is codesign's ad hoc identity.
sign_identity=${SIGN_IDENTITY:--}
notary_profile=${NOTARY_PROFILE:-}
[ -z "$notary_profile" ] || [ "$sign_identity" != - ] ||
	die "NOTARY_PROFILE needs SIGN_IDENTITY (a Developer ID identity)"
[ "$sign_identity" = - ] || [ "$(uname)" = Darwin ] ||
	die "SIGN_IDENTITY needs macOS, for codesign"

# The built-in root (design/epoch-0/builtin-root.md): hcpu runs all three
# architectures, so every build embeds all three trees.
builtin_root="$H9_LOCAL/9front"
for arch in arm64 amd64 386; do
	[ -d "$builtin_root/slim-$NINEFRONT_RELEASE-$arch" ] ||
		die "no $builtin_root/slim-$NINEFRONT_RELEASE-$arch for the built-in root; run zig build slim -Darch=$arch (after zig build mkroot -- --arch $arch if the root has no /$arch)"
done

version=${1:-$(git describe --tags --always)}
version=${version#v}
[ -z "$(git status --porcelain --untracked-files=no)" ] ||
	die "uncommitted changes; release from a clean checkout"

out="${H9_DIST:-$H9_LOCAL/dist}/$version"
work="$out/.work"
rm -rf "$out" && mkdir -p "$work"

src="$work/h9-$version-source"
mkdir -p "$src"
git archive HEAD | tar -x -C "$src"

# build <prefix> <target> [flags...]: builds h9 from the source tree.
build() {
	local prefix=$1 target=$2
	shift 2
	(cd "$src" && zig build -p "$prefix" -Doptimize=ReleaseSafe -Dtarget="$target" -Dversion="$version" -Dsign-identity="$sign_identity" \
		-Dbuiltin-root="$builtin_root" -Drelease=true "$@")
}

# archive <dir> <name>: <out>/<name>.zip for Windows and the macOS h9 and
# h9-bare (which notarytool takes as a zip), else .tar.gz. libh9's stays a
# .tar.gz, which go-libh9 fetches.
archive() {
	local dir=$1 name=$2
	case "$name" in
	*windows* | "h9-$version-"*macos | "h9-bare-$version-"*macos) (cd "$(dirname "$dir")" && zip -qr "$out/$name.zip" "$(basename "$dir")") ;;
	*) tar -czf "$out/$name.tar.gz" -C "$(dirname "$dir")" "$(basename "$dir")" ;;
	esac
}

exe() { case "$1" in *windows*) echo "$2.exe" ;; *) echo "$2" ;; esac; }

# notarize <zip>: submits it with NOTARY_PROFILE and waits for Apple's
# verdict, failing the release unless it's accepted.
notarize() {
	local zip=$1 log="$work/notary.log"
	echo "release: notarizing $(basename "$zip")"
	xcrun notarytool submit "$zip" --keychain-profile "$notary_profile" --wait >"$log" 2>&1 || true
	cat "$log"
	grep -q 'status: Accepted' "$log" ||
		die "notarization failed; see xcrun notarytool log <submission id> --keychain-profile \"$notary_profile\""
}

for t in $H9_TARGETS; do
	name="h9-$version-$t"
	build "$work/build-$t" "$t"
	mkdir -p "$work/$name"
	cp "$work/build-$t/bin/$(exe "$t" h9)" "$work/$name/"
	cp "$src/LICENSE" "$work/$name/LICENSE"
	cp "$src/third_party/drawterm/LICENSE" "$work/$name/LICENSE.drawterm"
	archive "$work/$name" "$name"
	case "$t" in *macos) [ -z "$notary_profile" ] || notarize "$out/$name.zip" ;; esac

	# The bare h9 (-Dbare): the same command, h9, without the built-in
	# root's commands.
	name="h9-bare-$version-$t"
	build "$work/build-bare-$t" "$t" -Dbare=true
	mkdir -p "$work/$name"
	cp "$work/build-bare-$t/bin/$(exe "$t" h9)" "$work/$name/"
	cp "$src/LICENSE" "$work/$name/LICENSE"
	cp "$src/third_party/drawterm/LICENSE" "$work/$name/LICENSE.drawterm"
	archive "$work/$name" "$name"
	case "$t" in *macos) [ -z "$notary_profile" ] || notarize "$out/$name.zip" ;; esac
done

# The web host (design/epoch-0/browser-host.md): one archive for every
# platform.
name="h9-web-$version"
# ${a[@]+...}: macOS's bash 3.2 calls an empty array unbound under set -u.
web_root=()
[ -f "$H9_LOCAL/9front/root386/386/bin/rc" ] && web_root=(-Dweb-root="$H9_LOCAL/9front/root386")
(cd "$src" && zig build web -p "$work/build-web" -Dversion="$version" -Dbuiltin-root="$builtin_root" ${web_root[@]+"${web_root[@]}"})
cp -R "$work/build-web/web" "$work/$name"
cp "$src/LICENSE" "$work/$name/LICENSE"
cp "$src/third_party/drawterm/LICENSE" "$work/$name/LICENSE.drawterm"
archive "$work/$name" "$name"

# The namespace kernel (design/epoch-0/namespace-kernel.md): the web files once,
# and the native library for each target but Windows.
for t in $H9_TARGETS; do
	case $t in *windows*) continue ;; esac
	(cd "$src" && zig build nskernel -p "$work/build-ns-$t" -Doptimize=ReleaseSmall -Dtarget="$t" -Dversion="$version")
	name="h9ns-$version-$t"
	mkdir -p "$work/$name"
	cp "$work/build-ns-$t/nskernel/libh9ns.a" "$work/build-ns-$t/nskernel/h9ns.h" "$work/$name/"
	cp "$src/LICENSE" "$work/$name/LICENSE"
	cp "$src/third_party/drawterm/LICENSE" "$work/$name/LICENSE.drawterm"
	archive "$work/$name" "$name"
	ns_web="$work/build-ns-$t/nskernel"
done
name="h9ns-$version"
mkdir -p "$work/$name"
for f in h9ns.wasm h9ns.js h9ns-worker.js h9-web.js wasi-mem.js statictree.js; do cp "$ns_web/$f" "$work/$name/"; done
cp "$src/LICENSE" "$work/$name/LICENSE"
cp "$src/third_party/drawterm/LICENSE" "$work/$name/LICENSE.drawterm"
archive "$work/$name" "$name"

# libh9 (src/capi.zig): Linux's against glibc, since a program that loads
# it, such as a Go one through purego, has glibc's loader.
for t in x86_64-linux-gnu aarch64-linux-gnu aarch64-macos x86_64-windows-gnu; do
	name="libh9-$version-$t"
	build "$work/build-lib-$t" "$t" libh9
	cp -R "$work/build-lib-$t/libh9" "$work/$name"
	cp "$src/LICENSE" "$work/$name/LICENSE"
	cp "$src/third_party/drawterm/LICENSE" "$work/$name/LICENSE.drawterm"
	archive "$work/$name" "$name"
done

rm -rf "$work"
(cd "$out" && shasum -a 256 h9-* h9ns-* libh9-* >SHA256SUMS)
echo "release: $out"
ls -1 "$out"
