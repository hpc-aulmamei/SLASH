#!/usr/bin/env python3
"""Check the QDMA NoC streams in a NoC solution (.ncr, written by the NoC
compiler next to the implementation run, e.g. impl_1/top_wrapper.ncr).

    check_qnoc_noc.py <file.ncr> [-v]

PASS needs:
  - h2c0 and h2c1 share no NoC link, and neither do c2h0 and c2h1. A NoC link
    carries about 16 GB/s; the two ports of one direction together carry up to
    25 GB/s (390 MHz x 64 B), and the static splits beats evenly across them,
    so a shared link caps that direction at the link rate (the 2026-11-14
    smart static: h2c0/h2c1 on one link, 126 Gb/s of TCP payload).
  - no link carries more than LINK_MBPS of requested data-stream bandwidth
    (h2c0/h2c1/c2h0/c2h1: the busy traffic when the NIC runs; HBM and the
    rest of the shell idle). evt, cmpt and cmd carry one beat per packet or
    less, a few hundred MB/s with jumbo frames; links they share with a data
    stream are listed as notes.
Reported, not checked: requested vs achieved bandwidth per stream. The
achieved value is the compiler's QoS reservation, not a rate cap; it falls
short when the solver relaxes (Ipconfig 75-4216), e.g. for HBM paths that
share links but are idle in the NIC.
"""
import collections
import json
import re
import sys

LINK_MBPS = 16000
STREAMS = {  # name: (from substring, to substring)
    "h2c0": ("aved/qnoc_nmu/inst/S00_AXIS", "qnoc_rm_nsu/inst/M00_AXIS"),
    "h2c1": ("aved/qnoc_nmu/inst/S01_AXIS", "qnoc_rm_nsu/inst/M01_AXIS"),
    "evt":  ("aved/qnoc_nmu/inst/S02_AXIS", "qnoc_rm_nsu/inst/M02_AXIS"),
    "c2h0": ("qnoc_rm_nmu/inst/S00_AXIS", "aved/qnoc_nsu/inst/M00_AXIS"),
    "c2h1": ("qnoc_rm_nmu/inst/S01_AXIS", "aved/qnoc_nsu/inst/M01_AXIS"),
    "cmpt": ("qnoc_rm_nmu/inst/S02_AXIS", "aved/qnoc_nsu/inst/M02_AXIS"),
    "cmd":  ("qnoc_rm_nmu/inst/S03_AXIS", "aved/qnoc_nsu/inst/M03_AXIS"),
}
PAIRS = [("h2c0", "h2c1"), ("c2h0", "c2h1")]
DATA = ("h2c0", "h2c1", "c2h0", "c2h1")


def links(net):
    """directed links of a routed net: 'node.port_out>node'"""
    c = net["Connections"]
    toks = [(c[0], c[1])] + [(c[i], c[i + 1]) for i in range(2, len(c) - 1, 2)]
    return [f"{a[0]}.{a[1]}>{b[0]}" for a, b in zip(toks, toks[1:])
            if a[1].endswith("out") and b[1].endswith("in")]


def main():
    args = [a for a in sys.argv[1:] if a != "-v"]
    verbose = "-v" in sys.argv[1:]
    if len(args) != 1:
        sys.exit(__doc__)
    d = json.load(open(args[0]))
    paths = d["Paths"]
    print(f"solution {d.get('SolutionType', '?')}, {len(paths)} paths")
    found, ok = {}, True
    for name, (fr, to) in STREAMS.items():
        m = [p for p in paths if fr in p["From"] and to in p["To"]]
        if len(m) != 1:
            print(f"FAIL {name}: {len(m)} paths match {fr} -> {to}")
            ok = False
            continue
        found[name] = m[0]
    wl = {}
    for name, p in found.items():
        nets = [n for n in p["Nets"] if n["CommType"] == "WRITE"]
        wl[name] = [l for n in nets for l in links(n)]
        site = f"{nets[0]['PhyInstanceStart']} -> {nets[0]['PhyInstanceEnd']}" if nets else "?"
        print(f"  {name:5s} {site:36s} req {p['WriteBW']:6d} got {p['WriteAchievedBW']:6d} "
              f"MB/s  {len(wl[name])} links")
    for a, b in PAIRS:
        if a in wl and b in wl:
            s = set(wl[a]) & set(wl[b])
            print(f"{'FAIL' if s else 'ok  '} {a}/{b} share {len(s)} links")
            for l in (x for x in wl[a] if x in s):
                print(f"       {l}")
            ok &= not s
    load = collections.defaultdict(list)
    for name, ls in wl.items():
        for l in set(ls):
            load[l].append(name)
    def data_bw(n):
        return sum(found[x]["WriteBW"] for x in n if x in DATA)
    over = {l: n for l, n in load.items() if data_bw(n) > LINK_MBPS}
    for l, n in sorted(over.items()):
        print(f"FAIL {l}: {'+'.join(n)} = {data_bw(n)} MB/s of data streams > {LINK_MBPS}")
    ok &= not over
    side = collections.Counter("+".join(sorted(n)) for n in load.values()
                               if len(n) > 1 and any(x in DATA for x in n) and not set(n) <= set(DATA))
    for k, c in sorted(side.items()):
        print(f"note {k} share {c} links")
    if verbose:
        allload = collections.defaultdict(int)
        for p in paths:
            for n in p["Nets"]:
                bw = p["WriteBW"] if n["CommType"] == "WRITE" else p["ReadBW"] if n["CommType"] == "READ" else 0
                for l in links(n):
                    allload[l] += bw
        for name, ls in wl.items():
            print(f"  {name}:")
            for l in ls:
                print(f"    {l}  qdma {'+'.join(load[l])}  all-requested {allload[l]}")
    print("PASS" if ok else "FAIL")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
