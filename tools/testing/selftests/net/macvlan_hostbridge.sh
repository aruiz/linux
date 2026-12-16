#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Test switching between macvlan bridge-mode children and the lower device.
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
"

HELPER="$(dirname "$(readlink -e "${BASH_SOURCE[0]}")")/macvlan_hostbridge.py"
PROTO=0x88b5	# IEEE local experimental ethertype
BCAST=ff:ff:ff:ff:ff:ff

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

require_command jq
require_command python3

trap defer_scopes_cleanup EXIT
setup_prepare
tests_run

exit "$EXIT_STATUS"
