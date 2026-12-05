#!/usr/bin/env python3
"""SPIRV-Tools' generated tables, as Dawn's CMake build makes them, for
zig build vulkan-driver (src/gpu/vulkan/build.zig).

Usage: gen_spirv_tools.py <dawn-src> <out-dir>
"""
import os
import subprocess
import sys

dawn, out = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
tools = os.path.join(dawn, "third_party/spirv-tools/src")
grammar = os.path.join(dawn, "third_party/spirv-headers/src/include/spirv/unified1")
os.makedirs(out, exist_ok=True)


def run(script, *args):
    subprocess.run([sys.executable, os.path.join(tools, "utils", script), *args], check=True, cwd=out)


run("update_build_version.py", os.path.join(tools, "CHANGES"), os.path.join(out, "build-version.inc"))
for name, g in (("DebugInfo.h", "extinst.debuginfo.grammar.json"),
                ("OpenCLDebugInfo100.h", "extinst.opencl.debuginfo.100.grammar.json")):
    run("generate_language_headers.py", "--extinst-grammar=" + os.path.join(grammar, g),
        "--extinst-output-path=" + os.path.join(out, name))
run("generate_registry_tables.py", "--xml=" + os.path.join(dawn, "third_party/spirv-headers/src/include/spirv/spir-v.xml"),
    "--generator-output=" + os.path.join(out, "generators.inc"))
# The extended instruction sets SPIRV-Tools' CMake build lists, in its
# order, with its prefixes.
extinst = ["--extinst=%s,%s" % (p, os.path.join(grammar, "extinst.%s.grammar.json" % g)) for p, g in (
    ("", "glsl.std.450"), ("", "opencl.std.100"), ("CLDEBUG100_", "opencl.debuginfo.100"),
    ("SHDEBUG100_", "nonsemantic.shader.debuginfo"), ("", "spv-amd-shader-explicit-vertex-parameter"),
    ("", "spv-amd-shader-trinary-minmax"), ("", "spv-amd-gcn-shader"), ("", "spv-amd-shader-ballot"),
    ("", "debuginfo"), ("", "nonsemantic.clspvreflection"), ("", "nonsemantic.vkspreflection"),
    ("TOSA_", "tosa.001000.1"), ("", "arm.motion-engine.100"), ("", "nonsemantic.graph.debuginfo"),
    ("", "arm.experimental-ml-operations"), ("", "nonsemantic.debugprintf"))]
run("ggt.py", "--core-tables-body-output=" + os.path.join(out, "core_tables_body.inc"),
    "--core-tables-header-output=" + os.path.join(out, "core_tables_header.inc"),
    "--spirv-core-grammar=" + os.path.join(grammar, "spirv.core.grammar.json"), *extinst)
