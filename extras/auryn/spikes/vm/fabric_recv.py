#!/usr/bin/env python3
"""Receives fabric packets on an interface and reports loss and gaps.

Reads every IPv6 frame the interface receives (AF_PACKET), keeps those to UDP
6080 under --prefix whose inner payload has the spike's stamp, and records
arrival times by sequence number. On SIGTERM, SIGINT or after --duration it
prints one "key value" a line:

  received, first_seq, last_seq, lost, max_gap_ms, max_gap_at (seconds from
  the first packet), gaps_over_<n>ms, latency_p50_us and _p99_us (send time
  to arrival, valid when sender and receiver share CLOCK_MONOTONIC, as two
  namespaces on one host do).

  fabric_recv.py --iface sg0 --prefix 5f00:5b1e:4fff [--duration 30] [--gap-ms 5]
"""
import argparse
import ipaddress
import signal
import socket
import struct
import sys
import time

ETH_P_IPV6 = 0x86DD
PACKET_OUTGOING = 4
MAGIC = 0x41555259
OFF_STAMP = 14 + 40 + 8 + 28

stop = False


def on_signal(*_):
    global stop
    stop = True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--iface", required=True)
    ap.add_argument("--prefix", required=True, help="first 48 bits, e.g. 5f00:5b1e:4fff")
    ap.add_argument("--duration", type=float, default=0)
    ap.add_argument("--gap-ms", type=float, default=5)
    a = ap.parse_args()
    want = ipaddress.IPv6Address(a.prefix + "::").packed[:6]

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ETH_P_IPV6))
    s.bind((a.iface, 0))
    s.settimeout(0.2)

    end = time.monotonic() + a.duration if a.duration else None
    arrivals = []  # (t, seq)
    lat = []
    while not stop and (end is None or time.monotonic() < end):
        try:
            frame, addr = s.recvfrom(2048)
        except socket.timeout:
            continue
        t = time.monotonic_ns()
        wall = time.time()
        if addr[2] == PACKET_OUTGOING or len(frame) < OFF_STAMP + 16:
            continue
        if frame[20] != 17 or frame[38:44] != want:
            continue
        if struct.unpack_from("!H", frame, 56)[0] != 6080:
            continue
        magic, seq, sent = struct.unpack_from("<IIQ", frame, OFF_STAMP)
        if magic != MAGIC:
            continue
        arrivals.append((t, seq, wall))
        lat.append((t - sent) / 1e3)

    if not arrivals:
        print("received 0")
        return
    seqs = sorted({q for _, q, _ in arrivals})
    gaps = [(arrivals[i][0] - arrivals[i - 1][0], arrivals[i - 1][0], arrivals[i - 1][2])
            for i in range(1, len(arrivals))]
    worst = max(gaps, default=(0, arrivals[0][0], arrivals[0][2]))
    lat.sort()
    print(f"received {len(arrivals)}")
    print(f"first_seq {seqs[0]}")
    print(f"last_seq {seqs[-1]}")
    print(f"lost {seqs[-1] - seqs[0] + 1 - len(seqs)}")
    print(f"max_gap_ms {worst[0] / 1e6:.3f}")
    print(f"max_gap_at {(worst[1] - arrivals[0][0]) / 1e9:.3f}")
    over = [g for g in gaps if g[0] / 1e6 > a.gap_ms]
    print(f"gaps_over_{a.gap_ms:g}ms {len(over)}")
    for g, _, w in over:
        print(f"gap {w:.6f} {g / 1e6:.3f}")  # wall-clock start, length in ms
    print(f"latency_p50_us {lat[len(lat) // 2]:.1f}")
    print(f"latency_p99_us {lat[int(len(lat) * 0.99)]:.1f}")
    sys.stdout.flush()


if __name__ == "__main__":
    main()
