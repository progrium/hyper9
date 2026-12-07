# Summarizes an H9_GPU_PROFILE=timeline log (h9's stderr and the guest's,
# together): "h9tl s ..." lines from the server, "h9tl c ..." from the
# guest library. The two clocks are aligned on the frames the guest sent.
# Prints, for each gap where the GPU's queue was empty for 1 ms or more,
# the guest's and server's events inside it, then medians by step.
import sys, statistics
ev = []
for l in open(sys.argv[1], errors="replace"):
    i = l.find("h9tl ")
    if i < 0: continue
    p = l[i:].split()
    if len(p) == 5:
        try: ev.append((int(p[2]), p[1], p[3], int(p[4])))
        except ValueError: pass
cs = [e for e in ev if e[1] == "c" and e[2] == "sent"]
sf = [e for e in ev if e[1] == "s" and e[2] == "frame"]
offs, j = [], 0
for e in cs:
    while j < len(sf) and sf[j][3] != e[3]: j += 1
    if j < len(sf): offs.append(sf[j][0] - e[0]); j += 1
off = min(offs) if offs else 0
ev = sorted((t + off if s == "c" else t, s, w, n) for t, s, w, n in ev)
show = int(sys.argv[2]) if len(sys.argv) > 2 else 3
steps = {}
shown = 0
for i, e in enumerate(ev):
    if not (e[1] == "s" and e[2] == "done" and e[3] == 0): continue
    k = i + 1
    while k < len(ev) and not (ev[k][1] == "s" and ev[k][2] == "submit"): k += 1
    if k >= len(ev) or ev[k][0] - e[0] < 1_000_000: continue
    seg = []
    for x in ev[i:k + 1]:
        # Runs of writes, and of ticks, collapse into their first and last.
        quiet = ("tick", "ticked", "write")
        if x[2] in quiet and len(seg) >= 2 and seg[-1][2] in quiet and seg[-2][2] in quiet:
            seg[-1] = x
        else:
            seg.append(x)
    if shown < show:
        print("gap of %.2f ms:" % ((ev[k][0] - e[0]) / 1e6))
        for a, b in zip(seg, seg[1:]):
            print("  %8.1f us  %s %s %d -> %s %s %d" % ((b[0] - a[0]) / 1e3, a[1], a[2], a[3], b[1], b[2], b[3]))
        shown += 1
    for a, b in zip(seg, seg[1:]):
        steps.setdefault((a[1] + " " + a[2], b[1] + " " + b[2]), []).append((b[0] - a[0]) / 1e3)
print("medians over all gaps (us, count):")
for (a, b), v in sorted(steps.items(), key=lambda kv: -sum(kv[1])):
    print("  %-14s -> %-14s %9.1f  %d  (total %.1f ms)" % (a, b, statistics.median(v), len(v), sum(v) / 1e3))
