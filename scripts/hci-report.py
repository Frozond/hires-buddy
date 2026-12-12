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
        # "auto quality: hq → sq …" (older builds' own controller) and "auto quality (ABR): sq → q0 …" (Sony's ABR,
        # whose ladder adds q0 = 492 and q1 = 396 kbps between sq and mq)
        if re.search(r"auto quality(?: \(ABR\))?:", msg):
            m = re.search(r"auto quality(?: \(ABR\))?:\s*(\w+)\s*(?:→|->)\s*(\w+)", msg)
            if m:
                order = {"mq": 0, "q1": 1, "q0": 2, "sq": 3, "hq": 4}
                x, y = m.groups()
                if x in order and y in order:
                    return "auto-down" if order[y] < order[x] else "auto-up"
            return "auto-other"
        # end / restore patterns first, so "streaming" never shadows them
        if re.match(r"disable\b", msg):
            return "app-disable"
        if cat == "app" and re.match(r"stopped\b", msg):
            return "app-stopped"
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
        if cat == "app" and re.match(r"streaming\b", msg):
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


ENDS = ("app-disable", "app-sysaudio", "app-stopped")


def split_streams(events):
    """Index ranges (start, stop) of stream segments. The app logs `enable:` before its AVDTP session
    logs `taking over`, so a segment opens at an `enable:`; a `taking over` opens one only when no segment
    is open (a log that starts mid-enable, or a takeover after the previous stream ended) and never splits
    a segment from its own `enable:`. A segment runs up to and including the next disable / `stopped` /
    reconnect-for-system-audio, or up to the next `enable:`. The app's `streaming:` line (its stream is up)
    anchors the stream window when present."""
    segs, cur = [], None
    for i, e in enumerate(events):
        if e.kind == "app-enable":
            if cur is not None:
                segs.append((cur, i))
            cur = i
        elif e.kind == "app-takeover":
            if cur is None:
                cur = i
        elif e.kind in ENDS and cur is not None:
            segs.append((cur, i + 1))
            cur = None
    if cur is not None:
        segs.append((cur, len(events)))
    return segs


def analyse_segment(seg, label_all):
    """Window and counters for one stream segment (a slice of events)."""
    def first(k): return next((e for e in seg if e.kind == k), None)

    nego = [e for e in seg if e.kind in ("app-attempt", "app-endpoint")]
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
        end = next((e for e in seg[seg.index(anchor) + 1:] if e.kind in ENDS), None)
        stream_end = end.t if end else seg[-1].t
        label_text = label
    else:
        s, stream_end = seg[0].t, seg[-1].t
        label_text = label_all
    win = [e for e in seg if s <= e.t <= stream_end]
    retries = [e for e in win if e.kind == "avdtp-connect" and e.ours]
    return {
        "stream_start": s, "stream_end": stream_end, "window_label": label_text,
        "anchored": anchor is not None, "retries": retries,
        "first_retry_s": (retries[0].t - s).total_seconds() if retries else None,
        "downs": sum(1 for e in win if e.kind == "auto-down"),
        "ups": sum(1 for e in win if e.kind == "auto-up"),
        "other_device": [e for e in win if e.kind in ("a2dp-delay", "sco-hfp") and e.addr and not e.ours],
    }


def analyse(events, addr=None, stream=None):
    """stream: 1-based index of the stream for the summary (default: the last one)."""
    events = sorted(events, key=lambda e: e.t)
    inferred = False
    if addr is None:
        addr = infer_addr(events)
        inferred = addr is not None
    else:
        addr = norm_addr(addr)
    for e in events:
        e.ours = e.addr is None or addr is None or e.addr == addr
    segs = split_streams(events)
    if segs:
        streams = [analyse_segment(events[a:b], "") for a, b in segs]
    else:
        streams = [analyse_segment(events, "no app anchor: counting over the whole log")]
    idx = len(streams) if stream is None else stream
    if not 1 <= idx <= len(streams):
        raise ValueError("--stream %d: the log has %d stream(s)" % (idx, len(streams)))
    res = dict(streams[idx - 1])
    res.update({"events": events, "t0": events[0].t, "addr": addr, "addr_inferred": inferred,
                "streams": streams, "stream_index": idx})
    return res


def render(res):
    out = []
    t0 = res["t0"]
    out.append("Timeline (seconds from first event)")
    for e in res["events"]:
        who = "" if e.ours else " [OTHER DEVICE %s]" % e.addr
        out.append("%9.3f  %-16s %s%s" % ((e.t - t0).total_seconds(), e.kind, e.text, who))
    out.append("")
    if len(res["streams"]) > 1:
        out.append("Streams")
        for n, st in enumerate(res["streams"], 1):
            out.append("  #%d at %+.1f s, %.1f s: %d retries, %d down / %d up%s" % (
                n, (st["stream_start"] - t0).total_seconds(),
                (st["stream_end"] - st["stream_start"]).total_seconds(), len(st["retries"]),
                st["downs"], st["ups"], ", OTHER-DEVICE AUDIO" if st["other_device"] else ""))
        out.append("")
    out.append("Summary" + (" (stream %d of %d)" % (res["stream_index"], len(res["streams"]))
                            if len(res["streams"]) > 1 else ""))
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
    ap.add_argument("--stream", type=int, help="1-based stream number for the summary (default: the last)")
    a = ap.parse_args(argv)
    if a.file.lower().endswith((".pklg", ".pcap", ".pcapng")):
        return report_pklg(a.file)
    events = parse_log(a.file)
    if not events:
        print("no relevant events found in %s" % a.file, file=sys.stderr)
        return 1
    try:
        res = analyse(events, a.addr, a.stream)
    except ValueError as err:
        print(err, file=sys.stderr)
        return 2
    print(render(res))
    return 0


if __name__ == "__main__":
    sys.exit(main())
