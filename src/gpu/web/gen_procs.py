#!/usr/bin/env python3
# Writes procs.inc for src/gpu/web/server.cpp: a line per member of
# Dawn's DawnProcTable, PROC(member, Type) when emdawnwebgpu implements
# wgpuMember (its C++ in libemdawnwebgpu_c.a, or its JavaScript library)
# and MISSING(member, Type) when it doesn't, as Dawn-only calls such as
# shared texture memory aren't.
#
#   gen_procs.py dawn_proc_table.h nm-output library_webgpu.js out.inc
import re
import sys

table, nm, jslib, out = sys.argv[1:5]
have = set()
for line in open(nm):
    f = line.split()
    if len(f) >= 3 and f[1] in ('T', 'W') and f[2].startswith('wgpu'):
        have.add(f[2])
for m in re.finditer(r'^\s+(wgpu[A-Z]\w*)\s*:', open(jslib).read(), re.M):
    have.add(m.group(1))

lines = []
for m in re.finditer(r'^\s*(WGPUProc\w+)\s+(\w+)\s*(?:=\s*nullptr\s*)?;', open(table).read(), re.M):
    typ, member = m.group(1), m.group(2)
    fn = 'wgpu' + member[0].upper() + member[1:]
    lines.append(f'{"PROC" if fn in have else "MISSING"}({member}, {typ}, {fn})')
if not lines:
    sys.exit('gen_procs: no members found in ' + table)
open(out, 'w').write('\n'.join(lines) + '\n')
