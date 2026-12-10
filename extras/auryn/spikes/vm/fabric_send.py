#!/usr/bin/env python3
"""Sends AURYN-shaped fabric packets at a steady rate, for the Lima spikes.

IPv6 to the destination SID, UDP to 6080 with a zero checksum
(UDP_NO_CHECK6_TX), GUE variant 1: an inner IPv4/UDP packet whose payload is
the spike's stamp, as the VPP plugin's generator writes it: magic "AURY",
a sequence number and a send time (here CLOCK_MONOTONIC in ns).

  fabric_send.py --src fd00:5b1e::1 --dst 5f00:5b1e:4001:c010::1 \
      --rate 10000 --duration 30 [--flows 16] [--size 64]
"""
import argparse
import socket
import struct
import time

UDP_NO_CHECK6_TX = 101
MAGIC = 0x41555259


def ip4_checksum(h):
    s = sum(struct.unpack("!10H", h))
    s = (s >> 16) + (s & 0xFFFF)
    s += s >> 16
    return ~s & 0xFFFF


def inner(seq, flow, size):
    payload = struct.pack("<IIQ", MAGIC, seq & 0xFFFFFFFF, time.monotonic_ns())
    payload += bytes(max(0, size - 28 - len(payload)))
    udp = struct.pack("!HHHH", 1024 + flow, 443, 8 + len(payload), 0)
    total = 20 + len(udp) + len(payload)
    dst = 0xC6120000 | (flow & 0x1FFFF)
    h = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total, 0, 0, 64, 17, 0,
                    socket.inet_aton("192.0.2.2"), struct.pack("!I", dst))
    h = h[:10] + struct.pack("!H", ip4_checksum(h)) + h[12:]
    return h + udp + payload


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True)
    ap.add_argument("--dst", required=True)
    ap.add_argument("--rate", type=float, default=10000)
    ap.add_argument("--duration", type=float, default=10)
    ap.add_argument("--flows", type=int, default=16)
    ap.add_argument("--size", type=int, default=64, help="inner packet bytes, at least 44")
    a = ap.parse_args()

    socks = []
    for i in range(a.flows):
        s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_UDP, UDP_NO_CHECK6_TX, 1)
        s.bind((a.src, 0xC000 | (i & 0x3FFF)))
        socks.append(s)

    interval = 1e9 / a.rate
    start = time.monotonic_ns()
    end = start + int(a.duration * 1e9)
    seq = 0
    nxt = start
    while True:
        now = time.monotonic_ns()
        if now >= end:
            break
        if now < nxt:
            continue
        f = seq % a.flows
        try:
            socks[f].sendto(inner(seq, f, a.size), (a.dst, 6080))
        except OSError:
            pass
        seq += 1
        nxt += interval
    print(f"sent {seq}")


if __name__ == "__main__":
    main()
