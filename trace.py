#!/usr/bin/env python3
# Compact view of a TLC counterexample from BuildRunExecutor: one line per state.
import sys, re
txt = open(sys.argv[1]).read()
for st in re.split(r'\n(?=State \d+: <)', txt)[1:]:
    head = re.match(r'State (\d+): <(\w+)', st)
    def g(v):
        m = re.search(r'/\\ ' + v + r' = (.*?)(?=\n/\\ |\n\n|\Z)', st, re.S)
        return re.sub(r'\s+', ' ', m.group(1)) if m else '?'
    brs = re.findall(r'\[ ?rv \|-> (\d+), canceled \|-> (\w+), spec \|-> (\w+), exec \|-> (\d+), trName \|-> (\d+), completed \|-> (\w+), cond \|-> "(\w+)" ?\]', g('brLog'))
    b = brs[-1] if brs else None
    br = f"br rv{b[0]} {'cancel ' if b[1]=='TRUE' else ''}exec={b[3]} {'done ' if b[5]=='TRUE' else ''}{b[6]}" if b else '?'
    exs = []
    for i, seq in enumerate(re.findall(r'<<(.*?)>>(?=, <<|>>$|>> ?$)', g('exLog')[2:-2] + '>>')):
        vs = re.findall(r'st \|-> "(\w+)", cancelReq \|-> (\w+)', seq)
        if vs:
            exs.append(f"E{i+1}:{vs[-1][0]}{'+cr' if vs[-1][1]=='TRUE' else ''}")
    print(f"{head.group(1):>3} {head.group(2):<13} pc={g('pc'):<10} key={g('key'):<3} q={g('queue'):<8} {br:<40} {' '.join(exs)} seen={g('exSeen')}")
