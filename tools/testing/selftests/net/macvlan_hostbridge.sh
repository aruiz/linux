#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Test switching between macvlan bridge-mode children and the lower device,
# with and without MACVLAN_FLAG_HOSTBRIDGE.
#
#   NS_LAN                      NS_HOST
#   lan0 192.0.2.1 <-- veth --> up0 192.0.2.2 (lower device)
#                                |- g1 bridge  -> NS_G1 192.0.2.11
#                                |- g2 bridge  -> NS_G2 192.0.2.12
#                                |- g3 bridge  -> NS_G3 192.0.2.13
#                                `- g4 private -> NS_G4 192.0.2.14
#
# Frames are counted by tc flower filters on the ingress of the receivers.

# shellcheck disable=SC1091,SC2034,SC2154,SC2317
source lib.sh

ALL_TESTS="
	lan_reach
	bridge_peers
	host_isolated
	bcast_baseline
	hb_flag
	hb_flag_mode
	hb_flag_perm
	hb_hook
	hb_hook_teardown
	hb_spoof
	hb_lower_addr
	hb_to_host
	hb_to_host_bcast
	hb_to_host_foreign
	hb_to_host_lldp
	hb_to_host_ordinary
	hb_from_host
	hb_from_host_bcast
	hb_from_host_mcast
	hb_ping
	hb_tcp
	hb_nft
	hb_macvtap
"

HELPER="$(dirname "$(readlink -e "${BASH_SOURCE[0]}")")/macvlan_hostbridge.py"
PROTO=0x88b5	# IEEE local experimental ethertype
BCAST=ff:ff:ff:ff:ff:ff
MCAST=01:00:5e:01:01:01
LLDP=01:80:c2:00:00:0e
HOSTBRIDGE=4	# MACVLAN_FLAG_HOSTBRIDGE
HB_SUPPORTED=no

declare -A MAC=(
	[lan0]=02:00:00:00:00:01 [up0]=02:00:00:00:00:02
	[g1]=02:00:00:00:00:11 [g2]=02:00:00:00:00:12
	[g3]=02:00:00:00:00:13 [g4]=02:00:00:00:00:14
)
declare -A IP4=(
	[lan0]=192.0.2.1 [up0]=192.0.2.2
	[g1]=192.0.2.11 [g2]=192.0.2.12 [g3]=192.0.2.13 [g4]=192.0.2.14
)
declare -A IP6=(
	[lan0]=2001:db8::1 [up0]=2001:db8::2
	[g1]=2001:db8::11 [g2]=2001:db8::12 [g3]=2001:db8::13 [g4]=2001:db8::14
)
# Device name -> namespace, filled in by setup_prepare.
declare -A NSOF

ping_ok()
{
	local src=$1; shift
	local dst=$1; shift

	ip netns exec "${NSOF[$src]}" \
		ping -q -c 2 -i 0.2 -W 1 "${IP4[$dst]}" &> /dev/null
}

ping6_ok()
{
	local src=$1; shift
	local dst=$1; shift

	ip netns exec "${NSOF[$src]}" \
		ping -6 -q -c 2 -i 0.2 -W 1 "${IP6[$dst]}" &> /dev/null
}

# send DEV DST SRC [PROTO]: transmit one raw frame on DEV.
send()
{
	local dev=$1; shift
	local dst=$1; shift
	local src=$1; shift
	local proto=${1:-$PROTO}

	ip netns exec "${NSOF[$dev]}" \
		python3 "$HELPER" send "$dev" "$dst" "$src" "$proto"
}

# tcp_xfer SRC DST: send 4 MB over TCP from SRC to DST.
tcp_xfer()
{
	local src=$1; shift
	local dst=$1; shift
	local size=4000000
	local out pid

	out=$(mktemp)
	defer rm -f "$out"
	ip netns exec "${NSOF[$dst]}" timeout 20 \
		python3 "$HELPER" tcp-recv "${IP4[$dst]}" 9000 > "$out" &
	pid=$!
	wait_local_port_listen "${NSOF[$dst]}" 9000 tcp
	ip netns exec "${NSOF[$src]}" timeout 20 \
		python3 "$HELPER" tcp-send "${IP4[$dst]}" 9000 "$size"
	wait "$pid"
	[ "$(cat "$out")" = "$size" ]
}

# nl NS ARGS...: run a netlink command of the helper in NS.
nl()
{
	local ns=$1; shift

	ip netns exec "$ns" python3 "$HELPER" "$@"
}

# hb_set DEV on|off
hb_set()
{
	local dev=$1; shift
	local flags=0

	[ "$1" = on ] && flags=$HOSTBRIDGE
	nl "${NSOF[$dev]}" set "$dev" "$flags"
}

# hb_enable DEV...: enable hostbridge until the end of the test.
hb_enable()
{
	local dev

	for dev in "$@"; do
		hb_set "$dev" on || return
		defer hb_set "$dev" off
	done
}

# hb_supported TEST_NAME: log a skip if the kernel lacks hostbridge.
hb_supported()
{
	[ "$HB_SUPPORTED" = yes ] && return 0
	log_test_skip "$1" "kernel lacks MACVLAN_FLAG_HOSTBRIDGE"
	return 1
}

# check_errno WANT STATUS WHAT
check_errno()
{
	local want=$1; shift
	local got=$1; shift
	local what=$1; shift

	[ "$got" -eq "$want" ]
	check_err $? "$what: status $got, expected $want"
}

# hook_count NS DEV: number of macvlan egress hooks on DEV.
hook_count()
{
	local ns=$1; shift
	local dev=$1; shift

	ip netns exec "$ns" nft list hooks netdev device "$dev" |
		grep -c macvlan_hb_egress
}

# check_hooks NS DEV WANT
check_hooks()
{
	local ns=$1; shift
	local dev=$1; shift
	local want=$1; shift
	local got

	got=$(hook_count "$ns" "$dev")
	[ "$got" = "$want" ]
	check_err $? "$dev has $got macvlan hooks, expected $want"
}

userns_entered()
{
	local pid=$1; shift

	[ "$(readlink "/proc/$pid/ns/user")" != "$(readlink /proc/self/ns/user)" ]
}

# count_start PROTO MATCH DEV...: count frames matching the flower
# MATCH on the ingress of each DEV until the end of the test.
count_start()
{
	local proto=$1; shift
	local match=$1; shift
	local dev ns

	for dev in "$@"; do
		ns=${NSOF[$dev]}
		tc -n "$ns" qdisc add dev "$dev" clsact
		defer tc -n "$ns" qdisc del dev "$dev" clsact
		# shellcheck disable=SC2086
		tc -n "$ns" filter add dev "$dev" ingress pref 1 \
			protocol "$proto" flower $match action pass
	done
}

count_get()
{
	local dev=$1; shift

	tc -n "${NSOF[$dev]}" -j -s filter show dev "$dev" ingress pref 1 |
		jq '[.[] | select(.options.actions) |
		     .options.actions[0].stats.packets] | add // 0'
}

# count_check DEV=N...: check the counters set up by count_start.
count_check()
{
	local spec dev want got

	# Local deliveries go through the backlog.
	sleep 0.5
	for spec in "$@"; do
		dev=${spec%=*}
		want=${spec#*=}
		got=$(count_get "$dev")
		[ "$got" = "$want" ]
		check_err $? "$dev received $got frames, expected $want"
	done
}

setup_prepare()
{
	local dev mode i

	setup_ns NS_LAN NS_HOST NS_G1 NS_G2 NS_G3 NS_G4
	defer cleanup_all_ns
	NSOF=([lan0]=$NS_LAN [up0]=$NS_HOST [g1]=$NS_G1 [g2]=$NS_G2
	      [g3]=$NS_G3 [g4]=$NS_G4)

	ip -n "$NS_HOST" link add up0 address "${MAC[up0]}" type veth \
		peer name lan0 address "${MAC[lan0]}" netns "$NS_LAN"

	for i in 1 2 3 4; do
		mode=bridge
		((i == 4)) && mode=private
		ip -n "$NS_HOST" link add "g$i" link up0 \
			address "${MAC[g$i]}" type macvlan mode "$mode"
		ip -n "$NS_HOST" link set "g$i" netns "${NSOF[g$i]}"
	done

	for dev in lan0 up0 g1 g2 g3 g4; do
		ip -n "${NSOF[$dev]}" addr add "${IP4[$dev]}/24" dev "$dev"
		ip -n "${NSOF[$dev]}" addr add "${IP6[$dev]}/64" dev "$dev" nodad
		ip -n "${NSOF[$dev]}" link set "$dev" up
	done

	if hb_set g1 on 2> /dev/null; then
		HB_SUPPORTED=yes
		hb_set g1 off
	fi
}

lan_reach()
{
	local dev

	RET=0

	for dev in g1 g2 g3 g4; do
		ping_ok lan0 "$dev"
		check_err $? "lan0 cannot reach $dev"
	done

	log_test "LAN reaches all children"
}

bridge_peers()
{
	RET=0

	ping_ok g1 g2
	check_err $? "g1 cannot reach bridge peer g2"
	ping_ok g1 g4
	check_fail $? "g1 reached private child g4"

	log_test "Bridge peers reach each other, private children do not"
}

host_isolated()
{
	RET=0

	ping_ok up0 g1
	check_fail $? "host reached g1"
	ping_ok up0 g3
	check_fail $? "host reached g3"

	log_test "Host cannot reach ordinary children"
}

bcast_baseline()
{
	RET=0

	count_start "$PROTO" "src_mac ${MAC[g1]}" g1 g2 g3 g4 up0 lan0
	send g1 "$BCAST" "${MAC[g1]}"
	count_check g1=0 g2=1 g3=1 g4=0 up0=0 lan0=1

	log_test "Broadcast from a bridge child reaches bridge peers and LAN"
}

hb_flag()
{
	local name="hostbridge flag can be set and cleared"

	RET=0
	hb_supported "$name" || return 0

	hb_enable g1
	check_err $? "cannot enable hostbridge on g1"
	[ "$(nl "$NS_G1" flags g1)" = "$HOSTBRIDGE" ]
	check_err $? "hostbridge not reported"

	hb_set g1 off
	check_err $? "cannot disable hostbridge on g1"
	[ "$(nl "$NS_G1" flags g1)" = 0 ]
	check_err $? "hostbridge still reported"

	log_test "$name"
}

hb_flag_mode()
{
	local name="hostbridge requires bridge mode"

	RET=0
	hb_supported "$name" || return 0

	nl "$NS_HOST" add t0 up0 macvlan vepa "$HOSTBRIDGE" 2> /dev/null
	check_errno 22 $? "creating a vepa child"
	nl "$NS_G4" set g4 "$HOSTBRIDGE" 2> /dev/null
	check_errno 22 $? "enabling on a private child"

	nl "$NS_HOST" add t0 up0 macvlan bridge "$HOSTBRIDGE"
	check_err $? "cannot create a bridge macvlan with hostbridge"
	defer ip -n "$NS_HOST" link del t0
	nl "$NS_HOST" add t1 up0 macvtap bridge "$HOSTBRIDGE"
	check_err $? "cannot create a bridge macvtap with hostbridge"
	defer ip -n "$NS_HOST" link del t1

	nl "$NS_HOST" set t0 "$HOSTBRIDGE" vepa 2> /dev/null
	check_errno 22 $? "leaving bridge mode"
	nl "$NS_HOST" set t0 0 vepa
	check_err $? "cannot clear hostbridge and leave bridge mode together"

	log_test "$name"
}

hb_flag_perm()
{
	local name="Enabling hostbridge requires lower device admin"
	local helper pid

	RET=0
	hb_supported "$name" || return 0

	# The child user namespace may not be able to read $HELPER.
	helper=$(mktemp)
	defer rm -f "$helper"
	cp "$HELPER" "$helper"
	chmod 644 "$helper"

	ip -n "$NS_HOST" link add g5 link up0 type macvlan mode bridge
	unshare -Urn sleep 60 &
	pid=$!
	defer kill_process "$pid"
	slowwait 5 userns_entered "$pid"
	ip -n "$NS_HOST" link set g5 netns "$pid"

	nsenter -t "$pid" -U -n python3 "$helper" set g5 "$HOSTBRIDGE" \
		2> /dev/null
	check_errno 1 $? "enabling from the child's user namespace"
	nsenter -t "$pid" -n python3 "$helper" set g5 "$HOSTBRIDGE"
	check_err $? "cannot enable as lower device admin"
	nsenter -t "$pid" -U -n python3 "$helper" set g5 0
	check_err $? "cannot disable from the child's user namespace"

	log_test "$name"
}

hb_hook()
{
	local name="Hostbridge children share one egress hook"

	RET=0
	hb_supported "$name" || return 0
	if ! ip netns exec "$NS_HOST" nft list hooks &> /dev/null; then
		log_test_skip "$name" "nft cannot list hooks"
		return 0
	fi

	check_hooks "$NS_HOST" up0 0
	hb_enable g1 g2
	check_hooks "$NS_HOST" up0 1
	hb_set g1 off
	check_hooks "$NS_HOST" up0 1
	hb_set g2 off
	check_hooks "$NS_HOST" up0 0

	nl "$NS_HOST" add t0 up0 macvtap bridge "$HOSTBRIDGE"
	check_hooks "$NS_HOST" up0 1
	ip -n "$NS_HOST" link del t0
	check_hooks "$NS_HOST" up0 0

	log_test "$name"
}

hb_hook_teardown()
{
	local name="Hostbridge hook follows the lower device"

	RET=0
	hb_supported "$name" || return 0
	if ! ip netns exec "$NS_HOST" nft list hooks &> /dev/null; then
		log_test_skip "$name" "nft cannot list hooks"
		return 0
	fi

	setup_ns NS_TMP
	defer cleanup_ns "$NS_TMP"
	ip -n "$NS_HOST" link add d0 up type dummy
	nl "$NS_HOST" add t0 d0 macvlan bridge "$HOSTBRIDGE"
	ip -n "$NS_HOST" link set t0 up

	ip -n "$NS_HOST" link set d0 netns "$NS_TMP"
	check_err $? "cannot move the lower device"
	check_hooks "$NS_TMP" d0 1
	nl "$NS_HOST" set t0 0
	check_hooks "$NS_TMP" d0 0
	nl "$NS_HOST" set t0 "$HOSTBRIDGE"
	check_hooks "$NS_TMP" d0 1

	ip -n "$NS_TMP" link del d0
	ip -n "$NS_HOST" link show t0 &> /dev/null
	check_fail $? "t0 survived its lower device"

	log_test "$name"
}

hb_spoof()
{
	local name="Children cannot send as the lower device"

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac ${MAC[up0]}" lan0
	hb_enable g1
	send g4 "$BCAST" "${MAC[up0]}"
	count_check lan0=0

	hb_set g1 off
	send g4 "$BCAST" "${MAC[up0]}"
	count_check lan0=1

	log_test "$name"
}

hb_lower_addr()
{
	local name="Lower device cannot take a hostbridge child's address"

	RET=0
	hb_supported "$name" || return 0

	hb_enable g1
	ip -n "$NS_HOST" link set up0 address "${MAC[g1]}" 2> /dev/null
	check_fail $? "lower device took g1's address"
	ip -n "$NS_HOST" link set up0 address "${MAC[up0]}"

	log_test "$name"
}

hb_to_host()
{
	local name="Hostbridge child reaches the host"

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac ${MAC[g1]}" up0 lan0
	hb_enable g1
	send g1 "${MAC[up0]}" "${MAC[g1]}"
	count_check up0=1 lan0=0

	log_test "$name"
}

hb_to_host_bcast()
{
	local name="Hostbridge child broadcast reaches each receiver once"

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac ${MAC[g1]}" g1 g2 g3 g4 up0 lan0
	hb_enable g1 g2
	send g1 "$BCAST" "${MAC[g1]}"
	count_check g1=0 g2=1 g3=1 g4=0 up0=1 lan0=1

	log_test "$name"
}

hb_to_host_foreign()
{
	local name="Host ignores hostbridge frames from other addresses"
	local other=02:00:00:00:00:99

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac $other" g2 g4 up0 lan0
	hb_enable g1
	send g1 "$BCAST" "$other"
	count_check g2=1 g4=0 up0=0 lan0=1

	log_test "$name"
}

hb_to_host_lldp()
{
	local name="Host ignores link-local frames from hostbridge children"

	RET=0
	hb_supported "$name" || return 0

	count_start 0x88cc "src_mac ${MAC[g1]}" up0 lan0
	hb_enable g1
	send g1 "$LLDP" "${MAC[g1]}" 0x88cc
	count_check up0=0 lan0=1

	log_test "$name"
}

hb_to_host_ordinary()
{
	local name="Ordinary children still cannot reach the host"

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac ${MAC[g3]}" up0 lan0
	hb_enable g1
	send g3 "${MAC[up0]}" "${MAC[g3]}"
	count_check up0=0 lan0=1

	log_test "$name"
}

hb_from_host()
{
	local name="Host reaches hostbridge children only"

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac ${MAC[up0]}" g1 g3 lan0
	hb_enable g1
	send up0 "${MAC[g1]}" "${MAC[up0]}"
	count_check g1=1 g3=0 lan0=0
	send up0 "${MAC[g3]}" "${MAC[up0]}"
	count_check g1=1 g3=0 lan0=1

	log_test "$name"
}

hb_from_host_bcast()
{
	local name="Host broadcast reaches each receiver once"

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac ${MAC[up0]}" g1 g2 g3 g4 lan0
	hb_enable g1 g2
	send up0 "$BCAST" "${MAC[up0]}"
	count_check g1=1 g2=1 g3=0 g4=0 lan0=1

	log_test "$name"
}

hb_from_host_mcast()
{
	local name="Host multicast honours child filters"

	RET=0
	hb_supported "$name" || return 0

	count_start "$PROTO" "src_mac ${MAC[up0]}" g1 lan0
	hb_enable g1
	send up0 "$MCAST" "${MAC[up0]}"
	count_check g1=0 lan0=1

	ip -n "$NS_G1" link set g1 allmulticast on
	defer ip -n "$NS_G1" link set g1 allmulticast off
	send up0 "$MCAST" "${MAC[up0]}"
	count_check g1=1 lan0=2

	log_test "$name"
}

hb_ping()
{
	local name="Host and hostbridge children ping without the wire"

	RET=0
	hb_supported "$name" || return 0

	count_start ip "ip_proto icmp" lan0
	hb_enable g1 g2

	ping_ok up0 g1
	check_err $? "host cannot reach g1"
	ping_ok g2 up0
	check_err $? "g2 cannot reach the host"
	ping6_ok up0 g1
	check_err $? "host cannot reach g1 over IPv6"
	ping6_ok g2 up0
	check_err $? "g2 cannot reach the host over IPv6"
	ping_ok up0 g3
	check_fail $? "host reached ordinary child g3"
	count_check lan0=0

	log_test "$name"
}

hb_tcp()
{
	local name="TCP between host and hostbridge children"

	RET=0
	hb_supported "$name" || return 0

	hb_enable g1
	tcp_xfer up0 g1
	check_err $? "host to g1 transfer failed"
	tcp_xfer g1 up0
	check_err $? "g1 to host transfer failed"

	log_test "$name"
}

nft_flush()
{
	ip netns exec "$NS_HOST" nft delete table netdev hb_test 2> /dev/null
	return 0
}

hb_nft()
{
	local name="nftables egress filters host frames to children"

	RET=0
	hb_supported "$name" || return 0
	if ! check_command nft > /dev/null; then
		log_test_skip "$name" "nft not installed"
		return 0
	fi

	hb_enable g1
	ip netns exec "$NS_HOST" nft -f - <<-EOF
		table netdev hb_test {
			chain egress {
				type filter hook egress device up0 priority 0;
				ether daddr ${MAC[g1]} drop
			}
		}
	EOF
	check_err $? "cannot add the nftables egress chain"
	defer nft_flush

	ping_ok up0 g1
	check_fail $? "host reached g1 through the drop rule"
	ip netns exec "$NS_HOST" nft delete table netdev hb_test
	ping_ok up0 g1
	check_err $? "host cannot reach g1 once the rule is gone"

	log_test "$name"
}

hb_macvtap()
{
	local name="Host answers ARP through a hostbridge macvtap"
	local addr=02:00:00:00:00:21
	local tap

	RET=0
	hb_supported "$name" || return 0

	nl "$NS_HOST" add mvt1 up0 macvtap bridge "$HOSTBRIDGE" "$addr"
	check_err $? "cannot create the macvtap"
	defer ip -n "$NS_HOST" link del mvt1
	ip -n "$NS_HOST" link set mvt1 up

	tap=/dev/tap$(ip -n "$NS_HOST" -j link show mvt1 | jq '.[0].ifindex')
	if ! slowwait 5 test -c "$tap"; then
		log_test_skip "$name" "$tap does not exist"
		return 0
	fi

	ip netns exec "$NS_HOST" python3 "$HELPER" tap-arp "$tap" "$addr" \
		192.0.2.21 "${IP4[up0]}"
	check_err $? "no ARP reply from the host"

	log_test "$name"
}

require_command jq
require_command python3

trap defer_scopes_cleanup EXIT
setup_prepare
tests_run

exit "$EXIT_STATUS"
