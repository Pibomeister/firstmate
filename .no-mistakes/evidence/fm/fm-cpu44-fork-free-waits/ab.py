"""ab.py <window-secs> <lanes,..> <label=tree[@bashdir]>...  Real hosts; CPU from /proc, process starts from a fork() counter."""
import ctypes,os,sys,subprocess,tempfile,time,collections
ctypes.CDLL(None).prctl(36,1,0,0,0)
HZ=os.sysconf('SC_CLK_TCK')
def tree():
    st={}
    for p in os.listdir('/proc'):
        if p.isdigit():
            try:
                f=open(f'/proc/{p}/stat').read(); r=f.rsplit(')',1)[1].split(); st[int(p)]=(int(r[1]),r)
            except OSError: pass
    kids=collections.defaultdict(list)
    for p,(pp,_) in st.items(): kids[pp].append(p)
    out={};q=[os.getpid()]
    while q:
        for c in kids[q.pop()]: out[c]=st[c][1]; q.append(c)
    return out
def kind(p):
    try: c=open(f'/proc/{p}/cmdline').read().replace('\0',' ')
    except OSError: return 'other'
    if 'fm-supervision-host.sh' in c and 'claude -c' not in c: return 'host'
    if 'fm-watch-arm.sh' in c: return 'arm'
    if 'fm-watch.sh' in c: return 'watcher'
    return 'other'
def cpu(): # live u+s+reaped children, by script
    d=collections.Counter()
    for p,r in tree().items(): d[kind(p)]+=sum(map(int,r[11:15]))/HZ
    return d
def reap():
    while True:
        try:
            if os.waitpid(-1,os.WNOHANG)[0]==0: break
        except ChildProcessError: break
secs=int(sys.argv[1])
print(f'{"tree":<16}{"lanes":>5} | {"host+arm starts/min":>20}{"host+arm CPU ms/s":>19} | {"whole-lane starts/min":>22}{"whole-lane CPU ms/s":>20}',flush=True)
for n in map(int,sys.argv[2].split(',')):
    for a in sys.argv[3:]:
        label,t=a.split('=',1); t,_,b=t.partition('@')
        ctl=tempfile.mkdtemp(prefix='fmlive-ab.'); log=ctl+'/forks'
        env=dict(os.environ,LD_PRELOAD='/tmp/fmlive/forkcount.so',FORKLOG=log)
        env.pop('NO_MISTAKES_GATE',None) if False else None
        if b: env['PATH']=b+':'+env['PATH']
        pr=subprocess.Popen(['/bin/bash',os.path.dirname(os.path.abspath(__file__))+'/lanes.sh',t,str(n),ctl],env=env,stdout=open(ctl+'/out','w'),stderr=subprocess.STDOUT)
        end=time.time()+90
        while not os.path.exists(ctl+'/homes'):
            if time.time()>end or pr.poll() is not None: print(open(ctl+'/out').read()); sys.exit(1)
            time.sleep(.2)
        time.sleep(8)
        s0=os.path.getsize(log); c0=cpu(); t0=time.time(); time.sleep(secs)
        c1=cpu(); dt=time.time()-t0
        with open(log) as f: f.seek(s0); fk=collections.Counter(l.split()[0] for l in f)
        ha=lambda c:c['host']+c['arm']; al=lambda c:ha(c)+c['watcher']
        print(f'{label:<16}{n:>5} | {ha(fk)*60/dt:>20.0f}{1000*(ha(c1)-ha(c0))/dt:>19.1f} | {al(fk)*60/dt:>22.0f}{1000*(al(c1)-al(c0))/dt:>20.1f}',flush=True)
        open(ctl+'/stop','w').close(); pr.wait(); reap()
        subprocess.run(['rm','-rf',ctl])
