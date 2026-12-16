.. SPDX-License-Identifier: GPL-2.0

=======
MACVLAN
=======

A macvlan device is a child of a lower Ethernet device with a MAC address of
its own. Frames received on the lower device are passed to the child they are
addressed to; the others go to the host stack on the lower device. A macvtap
device is a macvlan with a tap character device, ``/dev/tapN``, through which
user space, typically a virtual machine monitor, sends and receives frames.

Modes
=====

The mode of a child decides how it reaches the other children of the same
lower device:

``private``
  It does not talk to other children.

``vepa``
  Frames to other children are sent on the wire, and an external switch has
  to send them back (hairpin mode).

``bridge``
  Frames between bridge mode children are switched directly.

``passthru``
  A single child takes over the lower device.

``source``
  Frames are passed to the child by their source address.

By default, no child can talk to the host stack on the lower device: frames to
the lower device's address are sent on the wire and never come back, and so are
the host's frames to a child.

Host bridging
=============

The ``MACVLAN_FLAG_HOSTBRIDGE`` flag in ``IFLA_MACVLAN_FLAGS`` lets a bridge
mode child also exchange frames with the host stack on the lower device, as if
the host were one more bridge port. A virtual machine on a macvtap can then
reach the host, other virtual machines and the LAN with its own MAC address,
without a Linux bridge and without moving the host's addresses.

The rules are:

- The flag requires bridge mode. Enabling it requires ``CAP_NET_ADMIN`` in the
  lower device's network namespace; disabling it does not.

- Only untagged frames are exchanged. A child's frames reach the host only when
  they are sent from the child's own address. Host frames are the ones sent
  from the lower device's address. IEEE link-local frames (``01:80:c2:00:00:0x``)
  are never exchanged.

- While a lower device has hostbridge children, no child can send frames from
  the lower device's address, and the lower device cannot take an address used
  by a child.

- Each recipient gets a multicast frame once. A child's multicast reaches its
  bridge peers, the host and the wire. Host multicast reaches the hostbridge
  children whose filters accept it, and the wire. A multicast frame from the
  wire that claims the address of a hostbridge child only reaches the host.

Frames to the host enter the lower device's receive path, including tc and
nftables ingress, so host firewalls see a child as any other station on the
LAN.

Host frames to children are caught by a netfilter egress hook on the lower
device, so the flag needs ``CONFIG_NETFILTER_EGRESS``. The hook is registered
while the lower device has hostbridge children and is listed by
``nft list hooks netdev device <dev>``. It runs after nftables netdev egress
chains, which can filter these frames, and before tc egress and the qdisc,
which do not see them. Frames that skip netfilter egress, such as tc redirects,
AF_PACKET with ``PACKET_QDISC_BYPASS`` and XDP, are still sent on the wire.

A child with a smaller MTU than the lower device drops larger host frames, so
the MTUs should match, which is the default.
