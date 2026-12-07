#!/usr/bin/env bash
# The one run that measures gpu-spike's readback fix, on the M4 or the g6.
#
#   final-run.sh HYPER9_CHECKOUT OUTDIR
#
# HYPER9_CHECKOUT is the checkout scripts/llama-gpu-demo.sh already ran in
# (it needs .local/dawn, .local/linux/alpine-<arch>, and
# .local/llama/<arch>/run with llama-bench and model.gguf). It isn't
# changed: each commit is built in its own worktree under OUTDIR.
#
# Builds, each with that commit's own libwebgpu_h9.so:
#   old-debug  9974068 Debug        what every earlier remote run measured
#   old-rel    9974068 ReleaseSafe  the release build alone
#   new-rel    NEW     ReleaseSafe  the readback fix (NEW defaults to origin/gpu-spike)
# Runs:
#   llama-bench tg64 x3 on each build, then on new-rel with
#   H9_GPU_COPY=dawn and (Mac only) H9_GPU_SPONTANEOUS=0;
#   rt 200 and rt 100 read on old-debug, old-rel, and new-rel;
#   one H9_GPU_PROFILE=timeline tg64 on new-rel, summarized by tl.py;
#   powermetrics GPU clocks around new-rel's bench, if sudo needs no password;
#   NATIVE_BENCH=/path/to/native/llama-bench, if set, as the native reference.
# Everything lands in OUTDIR/summary.txt; raw logs beside it.
set -uo pipefail
repo=$(cd "$1" && pwd) out=$2
NEW=${NEW:-origin/gpu-spike} OLD=${OLD:-9974068} N=${N:-64} R=${R:-3}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out" && out=$(cd "$out" && pwd)
sum=$out/summary.txt
: >"$sum"
say() { echo "$*" | tee -a "$sum"; }

case $(uname -m) in
x86_64 | amd64) arch=amd64 zarch=x86_64 ;;
*) arch=arm64 zarch=aarch64 ;;
esac
if [ "$(uname)" = Darwin ]; then
	engine=auto target=() mac=1
else
	engine=${ENGINE:-sud} target=(-Dtarget=$zarch-linux-gnu.2.31) mac=0
	[ -w /dev/kvm ] && engine=${ENGINE:-auto}
fi
threads=${THREADS:-$(getconf _NPROCESSORS_ONLN)}
root=$repo/.local/linux/alpine-$arch
run=$repo/.local/llama/$arch/run
for f in "$run/llama-bench" "$run/model.gguf" "$root/lib/ld-musl-$zarch.so.1"; do
	[ -e "$f" ] || { echo "final-run: no $f: run scripts/llama-gpu-demo.sh in $repo first" >&2; exit 2; }
done
cp "$run/libwebgpu_h9.so" "$out/libwebgpu_h9.so.orig"
restore() { cp "$out/libwebgpu_h9.so.orig" "$run/libwebgpu_h9.so"; }
trap restore EXIT
cp "$here/rt-$arch" "$run/rt" 2>/dev/null || cp "$here/rt-arm64" "$run/rt"
chmod +x "$run/rt"

git -C "$repo" fetch -q origin gpu-spike
say "final-run on $(uname -sm), $threads threads, engine $engine, $(date -u '+%Y-%m-%d %H:%M UTC')"
say "NEW=$(git -C "$repo" rev-parse --short "$NEW") OLD=$(git -C "$repo" rev-parse --short "$OLD")"

build() { # build TAG COMMIT OPTIMIZE
	local tag=$1 wt=$out/src-$1
	rm -rf "$wt"; git -C "$repo" worktree prune
	git -C "$repo" worktree add -q --detach "$wt" "$2" || return 1
	ln -s "$repo/.local" "$wt/.local"
	(cd "$wt" && zig build -Dgpu=dawn -Doptimize="$3" ${target[@]+"${target[@]}"} &&
		zig build gpu-client) >"$out/build-$tag.log" 2>&1 || { say "$tag: build failed, see build-$tag.log"; return 1; }
	mkdir -p "$out/$tag"
	cp "$wt/zig-out/bin/h9" "$out/$tag/h9"
	cp "$wt/zig-out/gpu-client/$arch-musl/libwebgpu_h9.so" "$out/$tag/"
}
guest() { # guest TAG ENV... -- PROGRAM ARGS...
	local tag=$1; shift
	local env=()
	while [ "$1" != -- ]; do env+=("$1"); shift; done; shift
	cp "$out/$tag/libwebgpu_h9.so" "$run/libwebgpu_h9.so"
	env ${env[@]+"${env[@]}"} "$out/$tag/h9" --engine "$engine" --memory 4G --gpu \
		--dir "$root:#L" --cwd "$run" "/mnt/term/cwd/$1" "${@:2}"
}
bench() { # bench TAG LABEL ENV...
	local tag=$1 label=$2; shift 2
	guest "$tag" "$@" -- llama-bench -m /mnt/term/cwd/model.gguf -p 0 -n "$N" -r "$R" -ngl 99 -t "$threads" \
		>"$out/bench-$label.log" 2>&1
	say "$label: $(grep -E "tg$N" "$out/bench-$label.log" | awk -F'|' '{print $(NF-1)}' | tr -s ' ') tok/s"
}
rts() { # rts TAG
	local r
	r=$(guest "$1" -- rt 200 2>&1 | grep -E 'round trips') ; say "$1: $r"
	r=$(guest "$1" -- rt 100 read 2>&1 | grep -E 'readbacks') ; say "$1: $r"
}

build old-debug "$OLD" Debug
build old-rel "$OLD" ReleaseSafe
build new-rel "$NEW" ReleaseSafe

say ""; say "== llama-bench tg$N, $R reps"
for t in old-debug old-rel; do [ -x "$out/$t/h9" ] && bench $t $t; done
pm=0
if [ $mac = 1 ] && sudo -n true 2>/dev/null; then
	sudo -n powermetrics --samplers gpu_power -i 500 >"$out/powermetrics-new-rel.txt" 2>&1 &
	pm=$!
fi
bench new-rel new-rel
[ $pm != 0 ] && { sudo -n kill $pm; wait $pm 2>/dev/null; say "new-rel GPU MHz while running: $(grep -E 'GPU HW active frequency' "$out/powermetrics-new-rel.txt" | awk '{print $5}' | sort -n | awk '{a[NR]=$1} END {if (NR) print "median " a[int((NR+1)/2)] ", max " a[NR]}')"; }
bench new-rel new-rel-copy-dawn H9_GPU_COPY=dawn
[ $mac = 1 ] && bench new-rel new-rel-no-spontaneous H9_GPU_SPONTANEOUS=0
if [ -n "${NATIVE_BENCH:-}" ]; then
	"$NATIVE_BENCH" -m "$run/model.gguf" -p 0 -n "$N" -r "$R" -ngl 99 -t "$threads" >"$out/bench-native.log" 2>&1
	say "native: $(grep -E "tg$N" "$out/bench-native.log" | awk -F'|' '{print $(NF-1)}' | tr -s ' ') tok/s"
fi

say ""; say "== round trips (rt)"
for t in old-debug old-rel new-rel; do [ -x "$out/$t/h9" ] && rts $t; done
[ -x "$here/rt-native" ] && say "native: $("$here/rt-native" 200 2>&1 | grep -E 'round trips')"

say ""; say "== timeline, new-rel, tg$N once"
cp "$out/new-rel/libwebgpu_h9.so" "$run/libwebgpu_h9.so"
H9_GPU_PROFILE=timeline "$out/new-rel/h9" --engine "$engine" --memory 4G --gpu --env H9_GPU_PROFILE=timeline \
	--dir "$root:#L" --cwd "$run" /mnt/term/cwd/llama-bench \
	-m /mnt/term/cwd/model.gguf -p 0 -n "$N" -r 1 -ngl 99 -t "$threads" >"$out/timeline.log" 2>&1
say "$(grep -E "tg$N" "$out/timeline.log" | awk -F'|' '{print "timeline run:" $(NF-1) " tok/s"}')"
python3 "$here/tl.py" "$out/timeline.log" 4 >"$out/timeline-tl.txt" 2>&1
tail -40 "$out/timeline-tl.txt" | tee -a "$sum"

for t in old-debug old-rel new-rel; do git -C "$repo" worktree remove --force "$out/src-$t" 2>/dev/null; done
say ""; say "done: $sum"
