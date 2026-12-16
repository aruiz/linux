#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Helpers for macvlan_hostbridge.sh.

  send DEV DST SRC PROTO              transmit one raw Ethernet frame on DEV
  add NAME LINK KIND MODE FLAGS [MAC] create a macvlan/macvtap
  set DEV FLAGS [MODE]                change IFLA_MACVLAN_FLAGS (and mode)
  flags DEV                           print IFLA_MACVLAN_FLAGS
  tcp-recv ADDR PORT                  print the bytes received on one connection
  tcp-send ADDR PORT SIZE             send SIZE bytes over TCP
  tap-arp TAP MAC IP TARGET           ARP for TARGET through a macvtap device

Netlink errors are printed and returned as the exit status (errno).
"""

import errno
import os
import select
import socket
import struct
import sys
import time

SOL_NETLINK = 270
NETLINK_EXT_ACK = 11
NLMSG_ERROR = 2
NLMSGERR_ATTR_MSG = 1
NLM_F_REQUEST = 0x1
NLM_F_ACK = 0x4
NLM_F_CAPPED = 0x100
NLM_F_EXCL = 0x200
NLM_F_CREATE = 0x400
NLA_F_NESTED = 0x8000
RTM_NEWLINK = 16
RTM_GETLINK = 18
IFLA_ADDRESS = 1
IFLA_IFNAME = 3
IFLA_LINK = 5
IFLA_LINKINFO = 18
IFLA_INFO_KIND = 1
IFLA_INFO_DATA = 2
IFLA_MACVLAN_MODE = 1
IFLA_MACVLAN_FLAGS = 2
MODES = {"private": 1, "vepa": 2, "bridge": 4, "passthru": 8, "source": 16}


def mac(text):
    return bytes.fromhex(text.replace(":", ""))


def nla(atype, data):
    length = 4 + len(data)
    return struct.pack("=HH", length, atype) + data + bytes(-length % 4)


def nla_parse(buf):
    attrs = {}
    while len(buf) >= 4:
        length, atype = struct.unpack_from("=HH", buf)
        if length < 4:
            break
        attrs[atype & ~NLA_F_NESTED] = buf[4:length]
        buf = buf[(length + 3) & ~3:]
    return attrs


def rtnl(msg_type, flags, ifindex, attrs=b""):
    body = struct.pack("=BxHiII", socket.AF_UNSPEC, 0, ifindex, 0, 0) + attrs
    msg = struct.pack("=IHHII", 16 + len(body), msg_type,
                      NLM_F_REQUEST | flags, 1, 0) + body
    with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW,
                       socket.NETLINK_ROUTE) as sock:
        sock.setsockopt(SOL_NETLINK, NETLINK_EXT_ACK, 1)
        sock.send(msg)
        reply = sock.recv(65536)

    _, rtype, rflags = struct.unpack_from("=IHH", reply)
    if rtype != NLMSG_ERROR:
        return reply[32:]
    err = -struct.unpack_from("=i", reply, 16)[0]
    if err:
        tlvs = 36 if rflags & NLM_F_CAPPED else 20 + len(msg)
        text = nla_parse(reply[tlvs:]).get(NLMSGERR_ATTR_MSG, b"")
        text = text.rstrip(b"\0").decode()
        print(f"{os.strerror(err)}{': ' + text if text else ''}",
              file=sys.stderr)
        sys.exit(err)
    return None


def linkinfo(kind, mode, flags):
    data = b""
    if mode:
        data += nla(IFLA_MACVLAN_MODE, struct.pack("=I", MODES[mode]))
    data += nla(IFLA_MACVLAN_FLAGS, struct.pack("=H", int(flags, 0)))
    info = nla(IFLA_INFO_KIND, kind.encode() + b"\0")
    info += nla(IFLA_INFO_DATA | NLA_F_NESTED, data)
    return nla(IFLA_LINKINFO | NLA_F_NESTED, info)


def link_info(dev):
    reply = rtnl(RTM_GETLINK, 0, socket.if_nametoindex(dev))
    info = nla_parse(nla_parse(reply)[IFLA_LINKINFO])
    data = nla_parse(info.get(IFLA_INFO_DATA, b""))
    kind = info[IFLA_INFO_KIND].rstrip(b"\0").decode()
    flags = struct.unpack("=H", data[IFLA_MACVLAN_FLAGS][:2])[0]
    return kind, flags


def cmd_send(dev, dst, src, proto):
    frame = mac(dst) + mac(src) + struct.pack("!H", int(proto, 0)) + bytes(46)
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW) as sock:
        sock.bind((dev, 0))
        try:
            sock.send(frame)
        except OSError as e:
            # Dropped on transmit, which some tests expect.
            if e.errno != errno.ENOBUFS:
                raise


def cmd_add(name, link, kind, mode, flags, addr=None):
    attrs = nla(IFLA_IFNAME, name.encode() + b"\0")
    attrs += nla(IFLA_LINK, struct.pack("=I", socket.if_nametoindex(link)))
    if addr:
        attrs += nla(IFLA_ADDRESS, mac(addr))
    attrs += linkinfo(kind, mode, flags)
    rtnl(RTM_NEWLINK, NLM_F_CREATE | NLM_F_EXCL | NLM_F_ACK, 0, attrs)


def cmd_set(dev, flags, mode=None):
    kind, _ = link_info(dev)
    rtnl(RTM_NEWLINK, NLM_F_ACK, socket.if_nametoindex(dev),
         linkinfo(kind, mode, flags))


def cmd_flags(dev):
    print(link_info(dev)[1])


def cmd_tcp_recv(addr, port):
    total = 0
    with socket.create_server((addr, int(port))) as srv:
        conn, _ = srv.accept()
        with conn:
            while data := conn.recv(65536):
                total += len(data)
    print(total)


def cmd_tcp_send(addr, port, size):
    with socket.create_connection((addr, int(port)), timeout=10) as sock:
        sock.sendall(bytes(int(size)))


def cmd_tap_arp(path, src, sip, tip):
    vnet_hdr = bytes(10)  # struct virtio_net_hdr, on by default
    arp = struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) + mac(src) + \
        socket.inet_aton(sip) + bytes(6) + socket.inet_aton(tip)
    frame = b"\xff" * 6 + mac(src) + struct.pack("!H", 0x0806) + arp

    fd = os.open(path, os.O_RDWR)
    try:
        os.write(fd, vnet_hdr + frame)
        deadline = time.monotonic() + 5
        while (left := deadline - time.monotonic()) > 0:
            if not select.select([fd], [], [], left)[0]:
                break
            pkt = os.read(fd, 65536)[len(vnet_hdr):]
            if pkt[:6] == mac(src) and pkt[12:14] == b"\x08\x06" and \
               pkt[20:22] == b"\x00\x02" and \
               pkt[28:32] == socket.inet_aton(tip):
                return
    finally:
        os.close(fd)
    sys.exit("no ARP reply")


def main():
    cmds = {
        "send": cmd_send,
        "add": cmd_add,
        "set": cmd_set,
        "flags": cmd_flags,
        "tcp-recv": cmd_tcp_recv,
        "tcp-send": cmd_tcp_send,
        "tap-arp": cmd_tap_arp,
    }
    if len(sys.argv) < 2 or sys.argv[1] not in cmds:
        sys.exit(__doc__)
    cmds[sys.argv[1]](*sys.argv[2:])


if __name__ == "__main__":
    main()
