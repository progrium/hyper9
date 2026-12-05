#!/usr/bin/env bash
# Builds the GPU device's server for the web host (design/gpu-web.md):
# Dawn's wire server and emdawnwebgpu, with src/gpu/web/server.cpp, as an
# Emscripten module, into the directory named first (default zig-out/web/gpu): h9gpu-server.mjs
# and h9gpu-server.wasm, which src/web/gpu.js loads in a machine's host
# Worker.
#
# Needs Dawn's source at the pin (scripts/fetch.sh dawn, or DAWN_SRC) and
# Emscripten (emcc on PATH, or EMSDK set). Run by `zig build gpu-web`.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
dawn=${DAWN_SRC:-$root/.local/src/dawn}
out=${1:-${OUT:-$root/zig-out/web/gpu}}
work=${WORK:-$root/.local/cache/gpu-web}
python=${PYTHON:-python3}
jobs=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}

if ! command -v em++ >/dev/null; then
	if [ -n "${EMSDK:-}" ] && [ -f "$EMSDK/emsdk_env.sh" ]; then
		. "$EMSDK/emsdk_env.sh" >/dev/null 2>&1
	fi
fi
command -v em++ >/dev/null || { echo "gpu-web: needs Emscripten's em++ on PATH (or EMSDK)" >&2; exit 1; }
[ -f "$dawn/src/dawn/dawn.json" ] || { echo "gpu-web: no Dawn source at $dawn (scripts/fetch.sh dawn)" >&2; exit 1; }
rev=$(git -C "$dawn" rev-parse HEAD)
mkdir -p "$out" "$work"

# Dawn's headers and the wire server's generated code: the same targets
# gpu-client generates, from the same revision.
gen=$work/gen
if [ "$(cat "$gen/.rev" 2>/dev/null || true)" != "$rev" ]; then
	rm -rf "$gen"
	common=(--template-dir "$dawn/generator/templates" --root-dir "$dawn"
		--jinja2-path "$dawn/third_party/jinja2" --markupsafe-path "$dawn/third_party/markupsafe")
	"$python" "$dawn/generator/dawn_json_generator.py" \
		--dawn-json "$dawn/src/dawn/dawn.json" --wire-json "$dawn/src/dawn/dawn_wire.json" \
		--native-json "$dawn/src/dawn/dawn_native.json" --kotlin-json "$dawn/src/dawn/dawn_kotlin.json" \
		--webgpu-kt-docs "$dawn/src/dawn/webgpu_kt_docs.json" \
		--targets headers,cpp_headers,proc,wire "${common[@]}" --output-dir "$gen"
	"$python" "$dawn/generator/dawn_version_generator.py" gen --dawn-dir "$dawn" \
		--version-json "$dawn/src/dawn/dawn_version.json" "${common[@]}" --output-dir "$gen/version"
	# Dawn's own headers refuse Emscripten, which should use
	# emdawnwebgpu's; the wire server is Dawn's, so it takes Dawn's.
	grep -rl 'Use the headers provided by Emdawnwebgpu' "$gen/include" | while read -r f; do
		sed -i.bak '/Use the headers provided by Emdawnwebgpu/d' "$f" && rm -f "$f.bak"
	done
	echo "$rev" >"$gen/.rev"
fi

# emdawnwebgpu: its C++ and its JavaScript library, from Dawn's CMake.
em=$work/emdawnwebgpu
if [ "$(cat "$em/.rev" 2>/dev/null || true)" != "$rev" ] || [ ! -f "$em/src/emdawnwebgpu/libemdawnwebgpu_c.a" ]; then
	rm -rf "$em"
	emcmake cmake -S "$dawn" -B "$em" -G Ninja -DCMAKE_BUILD_TYPE=Release >"$work/emdawnwebgpu.log" 2>&1 ||
		{ tail -20 "$work/emdawnwebgpu.log" >&2; exit 1; }
	ninja -C "$em" emdawnwebgpu_c emdawnwebgpu_js_gen >>"$work/emdawnwebgpu.log" 2>&1 ||
		{ tail -20 "$work/emdawnwebgpu.log" >&2; exit 1; }
	echo "$rev" >"$em/.rev"
fi
emgen=$em/gen/src/emdawnwebgpu
jslib=$dawn/third_party/emdawnwebgpu/pkg/webgpu/src

# The proc table: emdawnwebgpu's calls, and stubs for the rest.
llvm-nm --defined-only "$em/src/emdawnwebgpu/libemdawnwebgpu_c.a" >"$work/emdawnwebgpu.nm" 2>/dev/null
"$python" "$here/gen_procs.py" "$gen/include/dawn/dawn_proc_table.h" "$work/emdawnwebgpu.nm" \
	"$jslib/library_webgpu.js" "$work/procs.inc"

srcs=(
	src/dawn/wire/ChunkedCommandHandler.cpp
	src/dawn/wire/ChunkedCommandSerializer.cpp
	src/dawn/wire/InlineSharedMemoryManager.cpp
	src/dawn/wire/ObjectHandle.cpp
	src/dawn/wire/SupportedFeatures.cpp
	src/dawn/wire/Wire.cpp
	src/dawn/wire/WireDeserializeAllocator.cpp
	src/dawn/wire/WireServer.cpp
	src/dawn/wire/server/Server.cpp
	src/dawn/wire/server/ServerAdapter.cpp
	src/dawn/wire/server/ServerBuffer.cpp
	src/dawn/wire/server/ServerDevice.cpp
	src/dawn/wire/server/ServerInlineMemoryTransferService.cpp
	src/dawn/wire/server/ServerInstance.cpp
	src/dawn/wire/server/ServerQueue.cpp
	src/dawn/wire/server/ServerShaderModule.cpp
	src/dawn/wire/server/ServerSurface.cpp
	src/dawn/common/FutureUtils.cpp
	src/dawn/common/RefCounted.cpp
	src/dawn/common/StringViewUtils.cpp
	src/dawn/common/SystemHandle.cpp
	src/dawn/common/WGPUDeviceCallbackInfos.cpp
	src/utils/log.cc
	src/tint/lang/wgsl/enums.cc
	src/tint/lang/wgsl/feature_status.cc
)
gensrcs=(
	src/dawn/wire/WireCmd_autogen.cpp
	src/dawn/wire/wgpu_structs_autogen.cpp
	src/dawn/wire/server/ServerDoers_autogen.cpp
	src/dawn/wire/server/ServerHandlers_autogen.cpp
)
absl=(
	absl/base/internal/raw_logging.cc
	absl/base/internal/spinlock.cc
	absl/base/internal/spinlock_wait.cc
	absl/base/internal/sysinfo.cc
	absl/base/internal/thread_identity.cc
	absl/base/internal/cycleclock.cc
	absl/base/internal/low_level_alloc.cc
	absl/base/internal/unscaledcycleclock.cc
	absl/base/throw_delegate.cc
	absl/container/internal/hashtablez_sampler.cc
	absl/container/internal/hashtablez_sampler_force_weak_definition.cc
	absl/container/internal/raw_hash_set.cc
	absl/hash/internal/city.cc
	absl/hash/internal/hash.cc
	absl/numeric/int128.cc
	absl/strings/ascii.cc
	absl/strings/match.cc
	absl/strings/numbers.cc
	absl/strings/internal/memutil.cc
	absl/strings/charconv.cc
	absl/strings/internal/charconv_bigint.cc
	absl/strings/internal/charconv_parse.cc
	absl/strings/internal/str_format/arg.cc
	absl/strings/internal/str_format/bind.cc
	absl/strings/internal/str_format/extension.cc
	absl/strings/internal/str_format/float_conversion.cc
	absl/strings/internal/str_format/output.cc
	absl/strings/internal/str_format/parser.cc
	absl/strings/internal/utf8.cc
	absl/synchronization/internal/create_thread_identity.cc
	absl/synchronization/internal/futex_waiter.cc
	absl/synchronization/internal/kernel_timeout.cc
	absl/synchronization/internal/per_thread_sem.cc
	absl/synchronization/internal/waiter_base.cc
	absl/synchronization/mutex.cc
	absl/time/clock.cc
	absl/time/duration.cc
	absl/time/time.cc
	absl/time/internal/cctz/src/time_zone_fixed.cc
	absl/time/internal/cctz/src/time_zone_if.cc
	absl/time/internal/cctz/src/time_zone_impl.cc
	absl/time/internal/cctz/src/time_zone_info.cc
	absl/time/internal/cctz/src/time_zone_libc.cc
	absl/time/internal/cctz/src/time_zone_lookup.cc
	absl/time/internal/cctz/src/time_zone_posix.cc
	absl/time/internal/cctz/src/zone_info_source.cc
	absl/debugging/stacktrace.cc
	absl/debugging/internal/address_is_readable.cc
)
flags=(-std=c++20 -O2 -fno-exceptions -fno-rtti -DNDEBUG -DDAWN_HAVE_UTILS_BUILD_CONFIG
	-DTINT_BUILD_WGSL_READER=1 -DTINT_BUILD_IS_LINUX=0 -DTINT_BUILD_IS_MAC=0 -DTINT_BUILD_IS_WIN=0
	-I"$gen/version/include" -I"$gen/include" -I"$gen/src" -I"$dawn/include" -I"$dawn" -I"$dawn/src"
	-I"$dawn/third_party/abseil-cpp" -I"$dawn/src/dawn/partition_alloc" -Wno-everything)

# Objects, compiled in parallel; each rebuilds when its source is newer.
obj=$work/obj
mkdir -p "$obj"
objs=()
compile() { # src out [extra flags]
	local s=$1 o=$2
	shift 2
	if [ ! -f "$o" ] || [ "$s" -nt "$o" ] || [ "$work/procs.inc" -nt "$o" -a "$s" = "$here/server.cpp" ]; then
		echo "em++ -c $s -o $o ${flags[*]} $*"
	fi
}
{
	for s in "${srcs[@]}"; do o=$obj/$(echo "$s" | tr / _).o; objs+=("$o"); compile "$dawn/$s" "$o"; done
	for s in "${gensrcs[@]}"; do o=$obj/gen_$(echo "$s" | tr / _).o; objs+=("$o"); compile "$gen/$s" "$o"; done
	for s in "${absl[@]}"; do o=$obj/$(echo "$s" | tr / _).o; objs+=("$o"); compile "$dawn/third_party/abseil-cpp/$s" "$o"; done
	o=$obj/server.o; objs+=("$o"); compile "$here/server.cpp" "$o" -I"$work" -DH9GPU_REV="\\\"$rev\\\""
	printf '%s\n' "${objs[@]}" >"$work/objs"
} >"$work/cmds"
if [ -s "$work/cmds" ]; then
	tr '\n' '\0' <"$work/cmds" | xargs -0 -P "$jobs" -I{} sh -c '{}' || { echo "gpu-web: compile failed" >&2; exit 1; }
fi
mapfile -t objs <"$work/objs"

em++ -O2 "${objs[@]}" "$em/src/emdawnwebgpu/libemdawnwebgpu_c.a" \
	--js-library="$emgen/library_webgpu_enum_tables.js" \
	--js-library="$emgen/library_webgpu_generated_sig_info.js" \
	--js-library="$emgen/library_webgpu_generated_struct_info.js" \
	--js-library="$jslib/library_webgpu.js" \
	-sMODULARIZE -sEXPORT_ES6 -sEXPORT_NAME=H9GpuServer -sENVIRONMENT=web,worker,node \
	-sALLOW_MEMORY_GROWTH -sMAXIMUM_MEMORY=2GB -sSTACK_SIZE=1MB \
	-sEXPORTED_FUNCTIONS=_h9w_revision,_h9w_new,_h9w_inject,_h9w_handle,_h9w_drain,_h9w_pending,_h9w_lost,_h9w_free,_malloc,_free \
	-sEXPORTED_RUNTIME_METHODS=HEAPU8,UTF8ToString \
	-o "$out/h9gpu-server.mjs"
echo "$rev" >"$out/REVISION"
echo "gpu-web: $out/h9gpu-server.mjs (dawn $rev)"
