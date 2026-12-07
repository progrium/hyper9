# Source this after scripts/pins.sh: helpers that download a pinned file
# from the first of several places that has it. POSIX sh.

# sha256_ok sha file: whether file's SHA-256 is sha.
sha256_ok() {
	if command -v sha256sum >/dev/null; then
		echo "$1  $2" | sha256sum -c --quiet --status 2>/dev/null
	else
		echo "$1  $2" | shasum -a 256 -c --quiet --status 2>/dev/null
	fi
}

# fetch_pinned out sha url...: downloads the first url that serves a file
# with SHA-256 sha to out. A url that fails or serves anything else is
# reported on stderr and the next one is tried; if none has it, it fails
# naming the file.
fetch_pinned() {
	_out=$1 _sha=$2
	shift 2
	for _url in "$@"; do
		if curl -fsSL --retry 2 --connect-timeout 20 -o "$_out.part" "$_url"; then
			if sha256_ok "$_sha" "$_out.part"; then
				mv "$_out.part" "$_out"
				return 0
			fi
			echo "fetch: $_url: hash mismatch, not $_sha" >&2
		else
			echo "fetch: $_url: not fetched" >&2
		fi
	done
	rm -f "$_out.part"
	echo "fetch: ${_out##*/}: no source had it with sha256 $_sha" >&2
	return 1
}

# alpine_urls repo arch file: the URLs a pinned Alpine package is tried
# at: each of ALPINE_MIRRORS, then the project's archive.
alpine_urls() {
	for _m in $ALPINE_MIRRORS; do
		printf '%s\n' "$_m/$ALPINE_BRANCH/$1/$2/$3"
	done
	printf '%s\n' "$H9_PINS_ARCHIVE/$2-$3"
}

# deb_urls path: the URLs a pinned diod .deb (a path under pool/) is
# tried at: each of DIOD_DEB_MIRRORS, then the project's archive.
deb_urls() {
	for _m in $DIOD_DEB_MIRRORS; do
		printf '%s\n' "$_m/pool/$1"
	done
	printf '%s\n' "$H9_PINS_ARCHIVE/${1##*/}"
}
