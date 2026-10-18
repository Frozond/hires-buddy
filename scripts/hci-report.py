#!/usr/bin/env python3
"""Timeline and summary from a hci-capture.sh log (or a PacketLogger .pklg via tshark).

Usage: hci-report.py <bt-*.log | *.pklg> [--addr xx:xx:xx:xx:xx:xx]
Python 3 standard library only.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from collections import Counter
from datetime import datetime

LINE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)\s+(.*)$")
CAT = re.compile(r"\[([A-Za-z][\w.\-]*):([\w.\-]+)\]\s*(.*)$")
ADDR = re.compile(r"\b([0-9A-Fa-f]{2}(?:[:\-][0-9A-Fa-f]{2}){5})\b")


def norm_addr(a):
    return a.replace("-", ":").lower()


class Event:
    def __init__(self, t, kind, text, addr=None, ours=True):
        self.t, self.kind, self.text, self.addr, self.ours = t, kind, text, addr, ours


def classify(sub, cat, msg):
    """Return a kind string or None."""
    if sub == "HiResBuddy":
        if "auto quality:" in msg:
            m = re.search(r"auto quality:\s*(\w+)\s*(?:→|->)\s*(\w+)", msg)
            if m:
                order = {"sq": 0, "mq": 1, "hq": 2}
                x, y = m.groups()
                if x in order and y in order:
                    return "auto-down" if order[y] < order[x] else "auto-up"
            return "auto-other"
        # end / restore patterns first, so "streaming" never shadows them
        if re.match(r"disable\b", msg):
            return "app-disable"
        if "reconnect for system audio" in msg:
            return "app-sysaudio"
        if "restore:" in msg:
            return "app-restore"
        if re.match(r"enable:", msg):
            return "app-enable"
        if "taking over" in msg:
            return "app-takeover"
        if "signaling attempt" in msg:
            return "app-attempt"
        if "endpoint seid" in msg:
            return "app-endpoint"
        if re.match(r"streaming\b", msg):
            return "app-streaming"
        return None
    if sub != "com.apple.bluetooth":
        return None
    if "LinkQualityReport" in msg or "SNR" in msg or "Retransmission" in msg:
        return "link-quality"
    if "AVDTP_Connect(" in msg:
        return "avdtp-connect"
    if "AVDTP_CONNECT_CFM" in msg:
        return "avdtp-result"
    if "Received DISCOVER" in msg:
        return "avdtp-discover"
    if cat == "Stack.AVDTP" and "State transition" in msg:
        return "avdtp-state"
    if "ACL connected:" in msg:
        return "acl-up"
    if "ACL disconnected" in msg:
        return "acl-down"
    if "connectedCB" in msg:
        return "l2cap-up"
    if "disconnectedCB" in msg:
        return "l2cap-down"
    if "DelayReport" in msg or "A2DP Latency" in msg:
        return "a2dp-delay"
    if "SCO" in msg or cat == "Server.Handsfree" or "HFP" in msg:
        return "sco-hfp"
    return None


def parse_log(path):
    events = []
    with open(path, errors="replace") as f:
        for raw in f:
            m = LINE.match(raw.rstrip("\n"))
            if not m:
                continue
            ts = datetime.strptime(m.group(1)[:26], "%Y-%m-%d %H:%M:%S.%f")
            rest = m.group(2)
            c = CAT.search(rest)
            if not c:
                continue
            kind = classify(c.group(1), c.group(2), c.group(3))
            if kind is None:
                continue
            am = ADDR.search(c.group(3))
            events.append(Event(ts, kind, c.group(3).strip(),
                                norm_addr(am.group(1)) if am else None))
    return events


def infer_addr(events):
    for e in events:
        if e.kind == "app-enable" and e.addr:
            return e.addr
    cnt = Counter(e.addr for e in events if e.addr and e.kind.startswith(("acl", "l2cap", "a2dp", "avdtp")))
    return cnt.most_common(1)[0][0] if cnt else None


def analyse(events, addr=None):
    events = sorted(events, key=lambda e: e.t)
    inferred = False
    if addr is None:
        addr = infer_addr(events)
        inferred = addr is not None
    else:
        addr = norm_addr(addr)
    for e in events:
        e.ours = e.addr is None or addr is None or e.addr == addr
    t0 = events[0].t if events else None

    ENDS = ("app-disable", "app-sysaudio")

    def first(k): return next((e for e in events if e.kind == k), None)

    # bound the search to this stream's own negotiation: from its enable/takeover
    # up to the first end marker after that
    begin = next((i for i, e in enumerate(events) if e.kind in ("app-enable", "app-takeover")), 0)
    stop = next((i for i in range(begin, len(events)) if events[i].kind in ENDS), len(events))
    nego = [e for e in events[begin:stop] if e.kind in ("app-attempt", "app-endpoint")]
    anchor = None
    if first("app-streaming"):
        anchor, label = first("app-streaming"), "stream start"
    elif nego:
        anchor, label = nego[-1], "stream start (assumed from negotiation)"
    elif first("app-takeover"):
        anchor, label = first("app-takeover"), "stream start (assumed from takeover)"
    elif first("app-enable"):
        anchor, label = first("app-enable"), "stream start (assumed from enable)"
    if anchor:
        s = anchor.t
        ai = events.index(anchor)
        end = next((e for e in events[ai + 1:] if e.kind in ENDS), None)
        stream_end = end.t if end else events[-1].t
        window_label = label
    else:
        s, stream_end = events[0].t, events[-1].t
        window_label = "no app anchor: counting over the whole log"
    in_stream = lambda e: s <= e.t <= stream_end
    retries = [e for e in events if e.kind == "avdtp-connect" and e.ours and in_stream(e)]
    other = [e for e in events if e.kind in ("a2dp-delay", "sco-hfp") and e.addr and not e.ours and in_stream(e)]
    return {
        "events": events, "t0": t0, "addr": addr, "addr_inferred": inferred,
        "stream_start": s, "stream_end": stream_end, "window_label": window_label,
        "anchored": anchor is not None,
        "retries": retries,
        "first_retry_s": (retries[0].t - s).total_seconds() if retries else None,
        "downs": sum(1 for e in events if e.kind == "auto-down"),
        "ups": sum(1 for e in events if e.kind == "auto-up"),
        "other_device": other,
    }


def render(res):
    out = []
    t0 = res["t0"]
    out.append("Timeline (seconds from first event)")
    for e in res["events"]:
        who = "" if e.ours else " [OTHER DEVICE %s]" % e.addr
        out.append("%9.3f  %-16s %s%s" % ((e.t - t0).total_seconds(), e.kind, e.text, who))
    out.append("")
    out.append("Summary")
    if res["addr"]:
        out.append("  device: %s%s" % (res["addr"], " (inferred)" if res["addr_inferred"] else ""))
    out.append("  window: %s (%.1f s, at %+.1f s)" % (res["window_label"],
               (res["stream_end"] - res["stream_start"]).total_seconds(),
               (res["stream_start"] - t0).total_seconds()))
    out.append("  bluetoothd A2DP retries during our stream (AVDTP_Connect): %d" % len(res["retries"]))
    fr = res["first_retry_s"]
    out.append("  stream start to first retry: %s" % ("%.1f s" % fr if fr is not None else "n/a"))
    out.append("  auto step-downs: %d, step-ups: %d" % (res["downs"], res["ups"]))
    if res["other_device"]:
        addrs = sorted({e.addr for e in res["other_device"] if e.addr})
        out.append("  !! OTHER-DEVICE AUDIO during the stream: %d event(s) from %s"
                   % (len(res["other_device"]), ", ".join(addrs) or "unknown"))
    else:
        out.append("  other-device audio during the stream: none")
    return "\n".join(out)


def report_pklg(path):
    tshark = shutil.which("tshark") or ("/opt/homebrew/bin/tshark" if os.path.exists("/opt/homebrew/bin/tshark") else None)
    if not tshark:
        print("tshark not found (brew install wireshark); cannot read .pklg", file=sys.stderr)
        return 2
    cmd = [tshark, "-r", path, "-Y", "avdtp || btl2cap", "-T", "fields",
           "-e", "frame.time_relative", "-e", "btavdtp.signal_id", "-e", "btl2cap.psm",
           "-e", "btl2cap.cid", "-e", "bthci_acl.src.bd_addr"]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        print(p.stderr, file=sys.stderr)
        return p.returncode
    print("time_s\tavdtp_signal\tl2cap_psm\tcid\tsrc")
    sig = 0
    for line in p.stdout.splitlines():
        print(line)
        if line.split("\t")[1:2] and line.split("\t")[1]:
            sig += 1
    print("\nAVDTP signalling packets: %d" % sig)
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("file")
    ap.add_argument("--addr", help="headphones Bluetooth address (default: inferred)")
    a = ap.parse_args(argv)
    if a.file.lower().endswith((".pklg", ".pcap", ".pcapng")):
        return report_pklg(a.file)
    events = parse_log(a.file)
    if not events:
        print("no relevant events found in %s" % a.file, file=sys.stderr)
        return 1
    print(render(analyse(events, a.addr)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
