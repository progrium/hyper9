# The dEQP-VK subset the h9 Vulkan driver is measured on
# (design/vulkan-driver.md): up to 150 cases sampled from each of a set of
# groups of the default mustpass list, with a fixed seed, plus all of
# api.smoke, info, and two draw groups. Runs in chunks, so a crash costs
# only its case, and writes {case: [status, message]} as JSON.
#
#   deqp-subset.py <cts-build-dir> <h9|lvp> <out.json>
#
# LVP_ICD names the driver beneath h9 (and the lvp run's), lavapipe's by
# default; H9_DEQP_DEVICE is deqp-vk's 1-based device to test.
#
# h9 runs with H9_ICD (the driver's manifest) ahead of lavapipe's, lvp on
# lavapipe alone, for comparison.
import random, subprocess, sys, os, re, json
D=sys.argv[1]+'/external/vulkancts/modules/vulkan'
LVP=os.environ.get('LVP_ICD','/usr/share/vulkan/icd.d/lvp_icd.json')
L=D+'/vk-default/'
random.seed(9)
groups=['api','draw','compute','glsl','memory','renderpasses','ubo','ssbo','texture','rasterization','clipping','fragment-operations','dynamic-state','query-pool','synchronization','binding-model','pipeline/monolithic' if os.path.exists(L+'pipeline/monolithic.txt') else None]
cases=[]
for g in groups:
    if not g: continue
    p=L+g+'.txt'
    if not os.path.exists(p): continue
    c=[l.strip() for l in open(p) if l.strip()]
    cases+= sorted(random.sample(c, min(150,len(c))))
fixed=('dEQP-VK.api.smoke.','dEQP-VK.info.','dEQP-VK.draw.renderpass.simple_draw.','dEQP-VK.draw.renderpass.negative_viewport_height.')
for g in ['api','info','draw']:
    for l in open(L+g+'.txt'):
        l=l.strip()
        if l.startswith(fixed) and l not in cases: cases.append(l)
driver=sys.argv[2]; out=sys.argv[3]
env=dict(os.environ)
env['VK_DRIVER_FILES']=os.environ['H9_ICD']+':'+LVP if driver=='h9' else LVP
# The first device, where h9's manifest comes first, unless the loader
# sorts the driver beneath it ahead (a discrete GPU, LVP_ICD naming
# NVIDIA's): then H9_DEQP_DEVICE=2.
dev=os.environ.get('H9_DEQP_DEVICE','1')
res={}
import tempfile
tmp=tempfile.mkdtemp()
chunkf=tmp+'/chunk.txt'
todo=list(cases)
while todo:
    chunk=todo[:100]
    open(chunkf,'w').write('\n'.join(chunk)+'\n')
    try:
        r=subprocess.run([D+'/deqp-vk','--deqp-caselist-file='+chunkf,'--deqp-log-filename='+tmp+'/'+driver+'.qpa','--deqp-log-images=disable','--deqp-log-shader-sources=disable','--deqp-vk-device-id='+dev],cwd=D,env=env,capture_output=True,text=True,timeout=900,errors='replace')
        o=r.stdout
    except subprocess.TimeoutExpired as e:
        o=(e.stdout or b'').decode('utf-8','replace') if isinstance(e.stdout,bytes) else (e.stdout or '')
    cur=None; done=set()
    for line in o.splitlines():
        m=re.match(r'Test case \'(.*)\'\.\.',line)
        if m: cur=m.group(1); continue
        m=re.match(r'\s+(Pass|Fail|NotSupported|QualityWarning|CompatibilityWarning|InternalError|ResourceError|Crash|Timeout)\s*\((.*)\)',line)
        if m and cur:
            res[cur]=(m.group(1),m.group(2)[:200]); done.add(cur); cur=None
    if cur and cur not in done:
        res[cur]=('Crash',(o.splitlines() or [''])[-1][:200]); done.add(cur)
    # drop processed; if nothing processed, mark first as crash
    rest=[c for c in chunk if c not in done]
    if len(rest)==len(chunk):
        res[chunk[0]]=('Crash','no output'); rest=chunk[1:]
    # cases after a crash in this chunk are retried
    todo=rest+todo[100:]
    print(len(res),'/',len(cases),flush=True)
json.dump(res,open(out,'w'),indent=0)
from collections import Counter
print(Counter(v[0] for v in res.values()))
