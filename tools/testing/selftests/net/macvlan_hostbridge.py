#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Helpers for macvlan_hostbridge.sh.

  send DEV DST SRC PROTO   transmit one raw Ethernet frame on DEV
"""

import socket
import struct
import sys


def mac(text):
    return bytes.fromhex(text.replace(":", ""))


def cmd_send(dev, dst, src, proto):
    frame = mac(dst) + mac(src) + struct.pack("!H", int(proto, 0)) + bytes(46)
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW) as sock:
        sock.bind((dev, 0))
        sock.send(frame)


def main():
    cmds = {
        "send": cmd_send,
    }
    if len(sys.argv) < 2 or sys.argv[1] not in cmds:
        sys.exit(__doc__)
    cmds[sys.argv[1]](*sys.argv[2:])


if __name__ == "__main__":
    main()
