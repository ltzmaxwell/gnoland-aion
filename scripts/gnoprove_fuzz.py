#!/usr/bin/env python3
"""Fuzz gnoprove: run every "proven" random contract at edge values and check its
@ensures with exact integers. usage: gnoprove_fuzz.py <gnovm binary> <cases> <seed>
"""
import collections, os, random, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

G = os.path.abspath(sys.argv[1])
N, seed = int(sys.argv[2]), int(sys.argv[3])
D = tempfile.mkdtemp(prefix="gnoprove_fuzz.")
T={'int':(-2**63,2**63-1),'int8':(-128,127),'int16':(-2**15,2**15-1),'int32':(-2**31,2**31-1),'uint8':(0,255),'uint16':(0,65535),'uint32':(0,2**32-1),'uint64':(0,2**64-1),'uint':(0,2**64-1),'int64':(-2**63,2**63-1),'byte':(0,255),'rune':(-2**31,2**31-1)}
def gen(r):
    ty=r.choice(list(T)); lo,hi=T[ty]; ps=['a','b']
    lim=min(hi,2**63-1)
    def c():
        k=r.choice([0,1,2,5,100,127,lim,lim-1,lim//2]); return str(min(k,lim))
    vs=list(ps)
    def e(d=0):
        x=r.random()
        if d>1 or x<.45: return r.choice(vs)
        if x<.6: return c()
        if x<.75: return f"({e(d+1)} - {e(d+1)})"
        if x<.9: return f"({e(d+1)} + {e(d+1)})"
        if x<.96: return f"({e(d+1)} * {r.choice(['2','3'])})"
        return f"(-{e(d+1)})" if r.random()<.5 else f"{ty}({r.choice(vs)})"
    def cond(d=0):
        x=r.random()
        if d<1 and x<.3: return f"{cond(1)} {r.choice(['&&','||'])} {cond(1)}"
        if d<1 and x<.35: return f"!({cond(1)})"
        return f"{e(1)} {r.choice(['<','<=','>','>=','==','!='])} {e(1)}"
    def stmts(n,depth):
        out=[]
        for _ in range(n):
            x=r.random()
            if x<.45: out.append(f"if {cond()} {{ {r.choice(['panic(\"p\")','panic(\"p\")','return '+e(1)])} }}")
            elif x<.6: out.append(f"{r.choice(vs)} {r.choice(['=','+=','-='])} {e(1)}")
            elif x<.68: out.append(f"{r.choice(vs)}{r.choice(['++','--'])}")
            elif x<.78 and depth==0 and len(vs)<4:
                v='v%d'%len(vs); out.append(f"{v} := {e()}" if r.random()<.6 else f"var {v} {ty} = {e()}"); vs.append(v); out.append(f"_ = {v}")
            elif x<.86 and depth<1:
                k=len(vs); body='; '.join(stmts(2,depth+1)); del vs[k:]
                sh=r.random()
                if sh<.3: body=f"{r.choice(['a','b'])} := {ty}({c()}); "+body
                out.append(f"if {cond()} {{ {body} }}"+(f" else {{ {'; '.join(stmts(1,depth+1))} }}" if r.random()<.4 else ''))
            elif x<.92 and depth==0:
                if r.random()<.5:
                    # Tag-less switch (sometimes with default first!)
                    c1, c2 = cond(), cond()
                    b1, b2, bd = r.choice(['panic("p")', 'return '+e(1)]), r.choice(['panic("p")', 'return '+e(1)]), r.choice(['return '+e(1), f"{r.choice(vs)} = {e(1)}"])
                    if r.random()<.4:
                        out.append(f"switch {{\n\tdefault:\n\t\t{bd}\n\tcase {c1}:\n\t\t{b1}\n\tcase {c2}:\n\t\t{b2}\n\t}}")
                    else:
                        out.append(f"switch {{\n\tcase {c1}:\n\t\t{b1}\n\tcase {c2}:\n\t\t{b2}\n\tdefault:\n\t\t{bd}\n\t}}")
                else:
                    # Tagged switch with multi-value case
                    vsw = r.choice(vs)
                    out.append(f"switch {vsw} {{\n\tcase 0:\n\t\t{r.choice(['return '+e(1), vsw+' = '+e(1)])}\n\tcase 1, 2:\n\t\t{r.choice(['return '+e(1), 'panic(\"p\")'])}\n\tdefault:\n\t\t{r.choice(['return '+e(1), vsw+' = '+e(1)])}\n\t}}")
            elif x<.96 and depth==0 and ty in ('int','int64','int32'):
                # Bounded inductive loop (max 3 iterations so runtime edge-value check is instant)
                v = r.choice(vs)
                inv = r.choice([f"{v} >= 0", f"{v} <= a", f"{v} >= a"])
                step_op = r.choice([f"{v} = {v} + 1", f"{v} = {v} - 1", f"{v} = -1; {v} := 5; _ = {v}"])
                out.append(f"// @invariant idx >= 0\n\t// @invariant idx <= 3\n\t// @invariant {inv}\n\tfor idx := 0; idx < 3; idx++ {{\n\t\t{step_op}\n\t}}")
            elif x<.98 and depth==0:
                out.append(f"// @assert {cond(1)}\n\t_ = {r.choice(vs)}")
            else: out.append(f"{{ {r.choice(vs)} = {e(1)} }}")
        return out
    body=stmts(r.randint(1,4),0); body.append("return "+e())
    vsave=['a','b','result']
    def s():
        a=r.choice(['result','result','a','b','0',c()]); b=r.choice(['a','b','0',c(),'a - b','a + b','result'])
        return f"result {r.choice(['>=','<=','>','<','=='])} {b}" if r.random()<.8 else f"{a} {r.choice(['>=','<='])} {b}"
    return ty,body,s()
def pyeval(cl,a,b,res): return eval(cl,{},{'a':a,'b':b,'result':res})
def one(i):
    r=random.Random(seed*1000003+i); ty,body,ens=gen(r)
    fn=f"// @ensures {ens}\nfunc F(a {ty}, b {ty}) {ty} {{\n\t"+"\n\t".join(body)+"\n}\n"
    p=f"{D}/c{seed}_{i}.gno"; open(p,'w').write("package p\n\n"+fn)
    q=subprocess.run([G,'prove',p],capture_output=True,text=True); m=re.search(r'status:\s+(\w+)',q.stdout)
    if not m: return ('CRASH',fn,q.stderr[:300])
    if m.group(1)!='proven': os.unlink(p); return (m.group(1),None,None)
    lo,hi=T[ty]; vals=sorted({v for v in [lo,lo+1,-101,-100,-5,-2,-1,0,1,2,3,5,6,99,100,101,126,127,128,hi//2,hi//2+1,hi-5,hi-1,hi,2**63-1,2**63-2] if lo<=v<=hi})
    pr=[(x,y) for x in vals for y in vals]
    lit=lambda v: f"({v+1} - 1)" if v==-2**63 else str(v)
    main="func T(i int, a, b "+ty+") {\n\tdefer func() { recover() }()\n\tprintln(i, F(a, b))\n}\n\nfunc main() {\n"+"".join(f"\tT({k}, {lit(x)}, {lit(y)})\n" for k,(x,y) in enumerate(pr))+"}\n"
    open(p,'w').write("package main\n\n"+fn+"\n"+main)
    q=subprocess.run([G,'run',p],capture_output=True,text=True); n=0
    for l in q.stdout.splitlines():
        w=l.split()
        if len(w)==2 and w[0].isdigit():
            n+=1; x,y=pr[int(w[0])]
            if not pyeval(ens,x,y,int(w[1])): return ('UNSOUND',fn,f"F({x},{y})={w[1]} {p}")
    if q.returncode!=0: return ('RUNERR',fn,(q.stdout[-200:]+q.stderr[:200]))
    os.unlink(p); return ('proven-checked' if n else 'proven-noreturn',fn,n)
with ThreadPoolExecutor(8) as ex: res=list(ex.map(one,range(N)))
print(collections.Counter(x[0] for x in res), 'calls checked', sum(x[2] for x in res if x[0]=='proven-checked'))
for k in ('UNSOUND','CRASH'):
    for x in [x for x in res if x[0]==k][:3]: print('-----',k); print(x[1]); print(x[2])
n = collections.Counter(x[0] for x in res)
# RUNERR is a generated program the type checker refuses; a run with nothing proven tests nothing.
if n["UNSOUND"] or n["CRASH"] or not n["proven-checked"]:
    print("GNOPROVE_FUZZ_FAIL programs kept in", D)
    sys.exit(1)
print("GNOPROVE_FUZZ_PASS")
