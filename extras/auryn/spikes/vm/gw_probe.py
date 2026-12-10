#!/usr/bin/env python3
"""M7's probes: what a device can learn about its gateway, run from inside
the device's namespace. One "probe result" a line, so two gateways' outputs
diff line by line.

  gw_probe.py --gw4 192.0.2.1 --gw6 2001:db8:1::1 --far4 198.51.100.10 \
      --far6 2001:db8:f::10 --dev eth0
"""
import argparse
import os
import select
import socket
import struct
import subprocess
import time

IPPROTO_ICMPV6 = 58


def out(name, value):
    print(f"{name:28s} {value}", flush=True)


def ping(args, target, extra=()):
    r = subprocess.run(["ping", "-c", "3", "-i", "0.2", "-W", "1", *extra, target],
                       capture_output=True, text=True)
    ttls = sorted({w.split("=")[1] for l in r.stdout.splitlines() for w in l.split()
                   if w.startswith(("ttl=", "hlim="))})
    got = next((l.split()[3] for l in r.stdout.splitlines() if "received" in l), "0")
    return f"replies {got}/3 ttl {','.join(ttls) or '-'}"


def icmp_listener(v6):
    if v6:
        s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, IPPROTO_ICMPV6)
    else:
        s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP)
    s.setblocking(False)
    return s


def drain(s, v6, seconds, want_types):
    """ICMP messages of want_types within seconds: (src, type, code, bytes, ttl)."""
    got = []
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        r, _, _ = select.select([s], [], [], max(0, end - time.monotonic()))
        if not r:
            break
        data, addr = s.recvfrom(4096)
        if v6:
            t, c = data[0], data[1]
            ttl = "-"
            body = len(data) - 8
        else:
            ihl = (data[0] & 0xF) * 4
            ttl = data[8]
            t, c = data[ihl], data[ihl + 1]
            body = len(data) - ihl - 8
        if t in want_types:
            got.append((addr[0], t, c, body, ttl))
    return got


def udp_probe(v6, dst, ttl=None, port=33434, payload=b"x" * 32, count=1, spread=0):
    fam = socket.AF_INET6 if v6 else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_DGRAM)
    if ttl is not None:
        if v6:
            s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_UNICAST_HOPS, ttl)
        else:
            s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, ttl)
    for i in range(count):
        d = dst
        if spread:
            if v6:
                d = dst.rsplit(":", 1)[0] + ":" + format(0x10 + i % spread, "x")
            else:
                d = ".".join(dst.split(".")[:3] + [str(10 + i % spread)])
        try:
            s.sendto(payload, (d, port))
        except OSError:
            pass
    s.close()


def ttl_exceeded(v6, far):
    lis = icmp_listener(v6)
    udp_probe(v6, far, ttl=1, payload=b"q" * 1200)
    got = drain(lis, v6, 1.0, (3,) if v6 else (11,))
    if not got:
        return "none"
    src, t, c, body, ttl = got[0]
    return f"from {src} type {t} code {c} quoted {body} ttl {ttl}"


def rate(v6, far, spread):
    lis = icmp_listener(v6)
    udp_probe(v6, far, ttl=1, count=1000, spread=spread)
    got = drain(lis, v6, 2.0, (3,) if v6 else (11,))
    return f"{len(got)}/1000 answered"


def port_unreach(v6, gw):
    lis = icmp_listener(v6)
    udp_probe(v6, gw, port=33434)
    got = drain(lis, v6, 1.0, (1,) if v6 else (3,))
    if not got:
        return "none"
    src, t, c, body, ttl = got[0]
    return f"type {t} code {c} quoted {body} ttl {ttl}"


def proto_unreach(gw):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, 253)
    lis = icmp_listener(False)
    s.sendto(b"z" * 16, (gw, 0))
    got = drain(lis, False, 1.0, (3,))
    return "none" if not got else f"type {got[0][1]} code {got[0][2]}"


def tcp(v6, gw, port):
    s = socket.socket(socket.AF_INET6 if v6 else socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(1.5)
    try:
        s.connect((gw, port))
        return "open"
    except ConnectionRefusedError:
        return "refused (RST)"
    except socket.timeout:
        return "timeout"
    except OSError as e:
        return f"error {e.errno}"
    finally:
        s.close()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gw4", required=True)
    ap.add_argument("--gw6", required=True)
    ap.add_argument("--far4", required=True)
    ap.add_argument("--far6", required=True)
    ap.add_argument("--dev", default="eth0")
    a = ap.parse_args()

    out("echo4", ping(a, a.gw4))
    out("echo6", ping(a, a.gw6))
    out("echo6_link_local", ping(a, f"fe80::1%{a.dev}"))
    out("echo4_fragmented", ping(a, a.gw4, ("-s", "3000")))
    out("echo6_fragmented", ping(a, a.gw6, ("-s", "3000")))
    out("ttl_exceeded4", ttl_exceeded(False, a.far4))
    out("ttl_exceeded6", ttl_exceeded(True, a.far6))
    time.sleep(1.5)
    out("rate4_one_dst", rate(False, a.far4, 0))
    time.sleep(1.5)
    out("rate4_100_dsts", rate(False, a.far4, 100))
    time.sleep(1.5)
    out("rate6_one_dst", rate(True, a.far6, 0))
    time.sleep(1.5)
    out("rate6_100_dsts", rate(True, a.far6, 100))
    out("port_unreach4", port_unreach(False, a.gw4))
    out("port_unreach6", port_unreach(True, a.gw6))
    out("proto_unreach4", proto_unreach(a.gw4))
    out("tcp4_22", tcp(False, a.gw4, 22))
    out("tcp6_22", tcp(True, a.gw6, 22))
    out("tcp4_179", tcp(False, a.gw4, 179))


if __name__ == "__main__":
    main()
