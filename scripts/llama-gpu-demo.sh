#!/usr/bin/env bash
# The GPU device's demo (design/gpu-device.md): llama.cpp in a Linux guest,
# on the host's GPU through #G, against the same model on the guest's CPU.
#
#   scripts/llama-gpu-demo.sh [MODEL.gguf]
#
# It builds llama.cpp (scripts/pins.sh's LLAMA_CPP_REV, from
# `scripts/fetch.sh llama`) for the Alpine root's musl with zig, with
# ggml's WebGPU backend linked against libwebgpu_h9.so from
# `zig build gpu-client`, into .local/llama/<arch>. Then it runs
# llama-bench and a short greedy completion in the guest twice: without
# --gpu (ggml's CPU backend) and with it (every layer on WebGPU), and
# prints tokens per second for both.
#
# The model is MODEL, or else Qwen2.5-0.5B-Instruct at Q8_0 from Hugging
# Face, kept in .local/llama/models. Where that can't be downloaded, it's
# a model of the same shapes and tokenizer with random weights
# (scripts/llama-random-gguf.py, which needs numpy): its text is
# gibberish, but its speed is a 0.5B model's.
#
# Needs: h9 built with -Dgpu=dawn and, for honest speeds,
# -Doptimize=ReleaseSafe (on Linux, also -Dtarget=x86_64-linux-gnu.2.31
# or aarch64-linux-gnu.2.31), `zig build gpu-client`, the Alpine root for
# the host's architecture (scripts/fetch.sh alpine-<arch>), and cmake,
# ninja, and python3. Without a GPU, Dawn on Linux runs on lavapipe or
# SwiftShader: set VK_ICD_FILENAMES (speeds there say nothing about a GPU).
#
# Environment:
#   ENGINE   h9's --engine (default: sud on Linux without /dev/kvm, else auto)
#   THREADS  CPU threads for both runs (default: all of the host's)
#   MEMORY   h9's --memory for the guest (default 4G: the model and
#            llama.cpp's buffers don't fit h9's default 1 GB)
#   PROMPT   the completion's prompt
#   NGEN     tokens the completion generates (default 64)
#   BENCH    llama-bench's arguments (default: -p 128 -n 64 -r 3)
#   MCPU     zig's -mcpu for the guest build (default x86_64_v3 on amd64,
#            apple_m1 on arm64 Macs, neoverse_n1 on other arm64 hosts)
#   SKIP     "cpu" or "gpu" to run only the other
#   LLAMA_CMAKE  more CMake flags for llama.cpp, such as
#            -DGGML_WEBGPU_GPU_PROFILE=ON, built in LLAMA_BUILD (build-extra)
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$H9_ROOT/scripts/pins.sh"

case $(uname -m) in
x86_64 | amd64) arch=amd64 zarch=x86_64 mcpu=x86_64_v3 ;;
arm64 | aarch64)
	arch=arm64 zarch=aarch64
	if [ "$(uname)" = Darwin ]; then mcpu=apple_m1; else mcpu=neoverse_n1; fi
	;;
*) echo "llama-gpu-demo: no guest build for $(uname -m)" >&2; exit 2 ;;
esac
mcpu=${MCPU:-$mcpu}
if [ "$(uname)" = Linux ] && [ ! -w /dev/kvm ]; then engine=${ENGINE:-sud}; else engine=${ENGINE:-auto}; fi
threads=${THREADS:-$(getconf _NPROCESSORS_ONLN)}
memory=${MEMORY:-4G}
prompt=${PROMPT:-"Explain in one paragraph why the sky is blue."}
ngen=${NGEN:-64}
bench=${BENCH:-"-p 128 -n 64 -r 3"}

h9=${H9:-$H9_ROOT/zig-out/bin/h9}
root=$H9_LOCAL/linux/alpine-$arch
client=$H9_ROOT/zig-out/gpu-client/$arch-musl
work=$H9_LOCAL/llama/$arch
src=$H9_LOCAL/src/llama.cpp

for f in "$h9" "$client/libwebgpu_h9.so" "$H9_ROOT/zig-out/gpu-client/include/webgpu/webgpu_cpp.h" "$root/lib/ld-musl-$zarch.so.1"; do
	if [ ! -e "$f" ]; then
		echo "llama-gpu-demo: no $f: build h9 with -Dgpu=dawn, run zig build gpu-client, and scripts/fetch.sh alpine-$arch" >&2
		exit 1
	fi
done
[ "$(git -C "$src" rev-parse -q --verify HEAD 2>/dev/null || true)" = "$LLAMA_CPP_REV" ] || "$H9_ROOT/scripts/fetch.sh" llama

# --- the guest build ---------------------------------------------------

mkdir -p "$work/cmake" "$work/run"
# zig's clang for the guest's musl, with libc++ linked in statically.
for t in cc c++; do
	printf '#!/bin/sh\nexec zig %s -target %s-linux-musl -mcpu=%s "$@"\n' "$t" "$zarch" "$mcpu" >"$work/zig-$t"
	chmod +x "$work/zig-$t"
done
# ggml-webgpu asks CMake for Dawn's package (dawn::webgpu_dawn); this one
# is libwebgpu_h9.so with the pinned headers.
cat >"$work/cmake/DawnConfig.cmake" <<EOF
if(NOT TARGET dawn::webgpu_dawn)
  add_library(dawn::webgpu_dawn SHARED IMPORTED)
  set_target_properties(dawn::webgpu_dawn PROPERTIES
    IMPORTED_LOCATION "$client/libwebgpu_h9.so"
    IMPORTED_SONAME libwebgpu_h9.so
    INTERFACE_INCLUDE_DIRECTORIES "$H9_ROOT/zig-out/gpu-client/include")
endif()
set(Dawn_FOUND TRUE)
EOF
flags=()
[ $arch = amd64 ] && flags=(-DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON)
# On a Mac, CMake would pass Apple flags (-arch, -isysroot) to the Linux
# compiler unless it knows the build is for Linux, and Apple's ranlib
# breaks archives of ELF objects, so zig's ar and ranlib make them.
if [ "$(uname)" = Darwin ]; then
	for t in ar ranlib; do
		printf '#!/bin/sh\nexec zig %s "$@"\n' "$t" >"$work/zig-$t"
		chmod +x "$work/zig-$t"
	done
	flags+=(-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=$zarch -DCMAKE_AR="$work/zig-ar" -DCMAKE_RANLIB="$work/zig-ranlib")
fi
# LLAMA_CMAKE adds CMake flags, such as -DGGML_WEBGPU_GPU_PROFILE=ON, in a
# build directory of its own (LLAMA_BUILD, build-extra by default).
build=$work/build
if [ -n "${LLAMA_CMAKE:-}" ]; then
	build=$work/${LLAMA_BUILD:-build-extra}
	read -r -a extra <<<"$LLAMA_CMAKE"
	flags+=("${extra[@]}")
fi
if [ ! -f "$build/build.ninja" ]; then
	cmake -S "$src" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_C_COMPILER="$work/zig-cc" -DCMAKE_CXX_COMPILER="$work/zig-c++" \
		-DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF ${flags[@]+"${flags[@]}"} -DGGML_OPENMP=OFF \
		-DGGML_WEBGPU=ON -DDawn_DIR="$work/cmake" \
		-DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
		-DLLAMA_BUILD_TESTS=ON -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON -DCMAKE_INSTALL_RPATH='$ORIGIN' >/dev/null
fi
ninja -C "$build" llama-bench llama-completion test-backend-ops | grep -v '^\[' || true
for b in llama-bench llama-completion test-backend-ops; do
	cp "$build/bin/$b" "$work/run/$b"
done
cp "$client/libwebgpu_h9.so" "$work/run/"

# --- the model -----------------------------------------------------------

models=$H9_LOCAL/llama/models
mkdir -p "$models"
model=${1:-${MODEL:-}}
if [ -z "$model" ]; then
	model=$models/qwen2.5-0.5b-instruct-q8_0.gguf
	if [ ! -s "$model" ] && ! curl -fL --progress-bar -o "$model.part" \
		https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q8_0.gguf; then
		rm -f "$model.part"
		model=$models/random-qwen2.5-0.5b-q8_0.gguf
		echo "llama-gpu-demo: no download; using random weights in $model (gibberish text, real speed)" >&2
		[ -s "$model" ] || python3 -I "$H9_ROOT/scripts/llama-random-gguf.py" "$src" "$model"
	fi
	[ -f "$model.part" ] && mv "$model.part" "$model"
fi
# The guest sees the run directory as its cwd: the model goes in it.
ln -f "$model" "$work/run/model.gguf" 2>/dev/null || cp "$model" "$work/run/model.gguf"

# --- the runs ------------------------------------------------------------

guest() { "$h9" --engine "$engine" --memory "$memory" "$@"; }
run() { # run cpu|gpu PROGRAM ARGS...
	local how=$1 prog=$2
	shift 2
	local gpu=() ngl=0
	[ "$how" = gpu ] && gpu=(--gpu) ngl=99
	guest ${gpu[@]+"${gpu[@]}"} --dir "$root:#L" --cwd "$work/run" "/mnt/term/cwd/$prog" "$@" -ngl $ngl
}

echo "llama-gpu-demo: $(basename "$model") on $arch, engine $engine, $threads threads"
for how in cpu gpu; do
	[ "${SKIP:-}" = $how ] && continue
	echo
	echo "== $how: llama-bench"
	# shellcheck disable=SC2086
	run $how llama-bench -m /mnt/term/cwd/model.gguf -t "$threads" $bench 2> >(grep -v 'artificially reduced' >&2) |
		tee "$work/bench-$how.md"
	echo "== $how: llama-completion, greedy"
	# llama-completion writes its text to standard error with its log:
	# the text is the lines from the prompt to the next log line.
	# A 2048-token context: the model's own (32768) needs about 400 MB
	# of KV cache, which with the weights is over h9's 1 GiB --gpu-memory.
	run $how llama-completion -m /mnt/term/cwd/model.gguf -t "$threads" -no-cnv -c 2048 --temp 0 -n "$ngen" -p "$prompt" \
		>"$work/completion-$how.log" 2>&1 || true
	awk -v p="${prompt%%$'\n'*}" 'index($0, p) == 1 { on = 1 } on && /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ [IWE] / { exit } on' \
		"$work/completion-$how.log" | tee "$work/completion-$how.txt"
	grep -E 'prompt eval time|^.* eval time' "$work/completion-$how.log" | sed 's/^.*common_perf_print: */  /' || true
done

# llama-bench's rows are a Markdown table whose columns vary with
# llama.cpp's version and backend (this one has "threads"), so the
# "test" and "t/s" columns are found by their headers.
tps() {
	awk -F'|' -v t="$2" '
		/\| *model *\|/ { for (i = 1; i <= NF; i++) { h = $i; gsub(/ /, "", h); if (h == "test") ct = i; if (h == "t/s") cs = i } next }
		ct && $ct ~ t { v = $cs; gsub(/ /, "", v); split(v, a, "±"); print a[1] }' "$work/bench-$1.md" 2>/dev/null
}
echo
echo "== tokens/sec (llama-bench)"
printf '%-8s %12s %12s\n' "" "prompt" "generation"
for how in cpu gpu; do
	[ -f "$work/bench-$how.md" ] || continue
	printf '%-8s %12s %12s\n' "$how" "$(tps $how pp)" "$(tps $how tg)"
done
