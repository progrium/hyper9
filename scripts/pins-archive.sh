#!/bin/sh
# Uploads every pinned Alpine package and diod .deb (scripts/pins.sh)
# that the "pins" release doesn't have yet, so scripts/fetch.sh still
# finds it once the upstream mirrors drop it. Each file is fetched as
# scripts/fetch.sh fetches it and checked against its pinned hash before
# it's uploaded. Run it after bumping one of those pins. Needs gh, signed
# in with write access to H9_PINS_REPO; creates the release if it's
# missing.
#
#   scripts/pins-archive.sh [-n]   (-n: list what's missing, upload nothing)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
. "$here/pins.sh"
. "$here/pinned.sh"
dry=0
[ "${1:-}" = -n ] && dry=1

rel=$(gh api "repos/$H9_PINS_REPO/releases/tags/$H9_PINS_TAG" --jq .id 2>/dev/null) || rel=
have=
if [ -n "$rel" ]; then
	page=1
	while got=$(gh api "repos/$H9_PINS_REPO/releases/$rel/assets?per_page=100&page=$page" --jq '.[].name') && [ -n "$got" ]; do
		have="$have$got
"
		page=$((page + 1))
	done
elif [ $dry = 0 ]; then
	rel=$(gh api "repos/$H9_PINS_REPO/releases" -f tag_name="$H9_PINS_TAG" -f name="Pinned dependencies" \
		-F prerelease=true -f body="Copies of the Alpine packages and Ubuntu .debs pinned in scripts/pins.sh, for scripts/fetch.sh to fall back on when the upstream mirrors drop them. Managed by scripts/pins-archive.sh." --jq .id)
fi

t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
missing=0
# put name sha url...: fetches and uploads name unless the release has it.
put() {
	name=$1 sha=$2
	shift 2
	printf '%s\n' "$have" | grep -qxF "$name" && return 0
	missing=$((missing + 1))
	echo "pins: $name"
	[ $dry = 1 ] && return 0
	fetch_pinned "$t/$name" "$sha" "$@" </dev/null
	gh api "https://uploads.github.com/repos/$H9_PINS_REPO/releases/$rel/assets?name=$name" \
		-H 'Content-Type: application/octet-stream' --input "$t/$name" --jq .name >/dev/null </dev/null
	rm -f "$t/$name"
}

# The archive's own URL is last in each list; leave it out here.
drop_last() { sed '$d'; }
while read -r f sha; do
	[ -n "$f" ] || continue
	put "aarch64-$f" "$sha" $(alpine_urls main aarch64 "$f" | drop_last)
done <<E
$ALPINE_ARM64_WEB_PKGS
E
while read -r repo f sha; do
	[ -n "$f" ] || continue
	put "x86_64-$f" "$sha" $(alpine_urls "$repo" x86_64 "$f" | drop_last)
done <<E
$WORKLOADS_AMD64_PKGS
E
while read -r path sha; do
	[ -n "$path" ] || continue
	put "${path##*/}" "$sha" $(deb_urls "$path" | drop_last)
done <<E
$DIOD_DEBS
E
echo "pins: $missing missing from $H9_PINS_REPO@$H9_PINS_TAG$([ $dry = 1 ] || echo ', now uploaded')"
