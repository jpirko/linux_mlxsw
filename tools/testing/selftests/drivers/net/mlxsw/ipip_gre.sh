#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Test various aspects of GRE tunnel offloading which are specific to mlxsw,
# such as offload indication, tunnel configurations that cannot be offloaded,
# local address conflicts and changes of the underlay.
#
#shellcheck disable=SC2034 # SC doesn't see our uses of global variables

ALL_TESTS="
	offload_flag_routes
	offload_flag_teardown
	decap_order_addr_after_tunnel
	decap_order_addr_before_tunnel
	decap_order_addr_readd
	decap_tunnel_down
	decap_underlay_down
	decap_tunnel_create_underlay_down
	unoffloadable_create_fixed_tos
	unoffloadable_create_fixed_ttl
	unoffloadable_create_csum
	unoffloadable_change_fixed_tos
	unoffloadable_change_fixed_ttl
	same_addr_other_vrf
	conflict_on_underlay_move
	conflict_on_tunnel_create
	unbound_tunnel_in_vrf
	shared_underlay_migration
"

lib_dir=$(dirname "$0")/../../../net/forwarding
NUM_NETIFS=6
: "${TIMEOUT:=1000}" # ms
: "${IPIP_PKT_COUNT:=10}"
# shellcheck disable=SC1091
source "$lib_dir"/lib.sh
# shellcheck disable=SC1091
source "$lib_dir"/tc_common.sh
# shellcheck disable=SC1091
source "$lib_dir"/ipip_lib.sh

g1a_restore()
{
	g1a_create "$@"
	g1a_encap_route_add
}

g1a_recreate()
{
	g1a_destroy
	g1a_restore "$@"
}

adf_g1a_destroy()
{
	g1a_destroy
	defer g1a_restore
}

g2a_recreate()
{
	tunnel_destroy g2a
	tunnel_create g2a gre 192.0.2.66 192.0.2.65 tos inherit dev dummy2 "$@"
	ip link set dev g2a master "v$ol2"
	ip route add vrf "v$ol2" 192.0.2.0/28 nexthop dev g2a
}

# Tear down SW1 so that a test can build its own, and restore it afterwards.
sw1_teardown_do()
{
	sw1_hierarchical_destroy "$ol1" "$ul1"
}

sw1_teardown_restore()
{
	sw1_hierarchical_create gre "$ol1" "$ul1"
	setup_wait
}

encap_route_wait()
{
	local flag=$1; shift
	local family=${1:-4}; shift
	local prefix=192.0.2.16/28

	if [[ $family == 6 ]]; then
		prefix=2001:db8:2::/64
	fi

	busywait "$TIMEOUT" "wait_for_$flag" ip "-$family" route show \
		vrf "v$ol1" "$prefix"
	check_err $? "IPv$family encap route is not marked with \"$flag\""
}

decap_route_wait()
{
	local flag=$1; shift
	local dev=${1:-dummy1}; shift

	busywait "$TIMEOUT" "wait_for_$flag" ip route show table all \
		192.0.2.65 dev "$dev"
	check_err $? "Decap route on $dev is not marked with \"$flag\""
}

traffic_check_dir()
{
	local expect=$1; shift
	local sif=$1; shift
	local rp=$1; shift
	local dif=$1; shift
	local sip=$1; shift
	local dip=$1; shift
	local got

	defer_scope_push

	tc filter add dev "$dif" ingress pref 1 handle 101 protocol ip \
		flower "$TC_FLAG" ip_proto udp src_ip "$sip" dst_ip "$dip" \
		action pass
	defer tc filter del dev "$dif" ingress pref 1 handle 101 flower

	$MZ "$sif" -c "$IPIP_PKT_COUNT" -p 64 -a own -b "$(mac_get "$rp")" \
		-A "$sip" -B "$dip" -t udp sp=12345,dp=54321 -q -d "$MZ_DELAY"

	if ! tc_check_packets "dev $dif ingress" 101 "$expect"; then
		got=$(tc_rule_handle_stats_get "dev $dif ingress" 101)
		check_err 1 "$sip -> $dip: expected $expect packets, got $got"
	fi

	defer_scope_pop
}

traffic_check()
{
	local expect=$1; shift
	local h1_ip=${1:-192.0.2.1}; shift
	local h2_ip=${1:-192.0.2.18}; shift

	# H1 -> H2: encapsulated by SW1, decapsulated by SW2.
	traffic_check_dir "$expect" "$h1" "$ol1" "$h2" "$h1_ip" "$h2_ip"
	# H2 -> H1: encapsulated by SW2, decapsulated by SW1.
	traffic_check_dir "$expect" "$h2" "$ol2" "$h1" "$h2_ip" "$h1_ip"
}

setup_prepare()
{
	h1=${NETIFS[p1]}
	ol1=${NETIFS[p2]}

	ul1=${NETIFS[p3]}
	ul2=${NETIFS[p4]}

	ol2=${NETIFS[p5]}
	h2=${NETIFS[p6]}

	adf_vrf_prepare
	adf_forwarding_enable

	h1_create
	defer h1_destroy
	h2_create
	defer h2_destroy
	sw1_hierarchical_create gre "$ol1" "$ul1"
	defer sw1_hierarchical_destroy "$ol1" "$ul1"
	sw2_hierarchical_create gre "$ol2" "$ul2"
	defer sw2_hierarchical_destroy "$ol2" "$ul2"

	tc qdisc add dev "$h1" clsact
	defer tc qdisc del dev "$h1" clsact
	tc qdisc add dev "$h2" clsact
	defer tc qdisc del dev "$h2" clsact
}

offload_flag_routes()
{
	RET=0

	adf_ip_route_add vrf "v$ol1" 2001:db8:2::/64 dev g1a

	encap_route_wait offload
	encap_route_wait offload 6
	decap_route_wait offload

	log_test "offload indication: encapsulation and decapsulation routes"
}

# Delete the tunnel and check that its local route, which remains on the
# dummy device, is no longer offloaded as a decapsulation route.
offload_flag_teardown()
{
	RET=0

	adf_g1a_destroy

	decap_route_wait trap

	log_test "offload indication: decapsulation route after tunnel deletion"
}

decap_order_addr_after_tunnel()
{
	RET=0

	g1a_destroy
	ip address del 192.0.2.65/32 dev dummy1
	g1a_restore
	ip address add 192.0.2.65/32 dev dummy1

	decap_route_wait offload
	traffic_check "$IPIP_PKT_COUNT"

	log_test "offload indication: local address added after the tunnel"
}

decap_order_addr_before_tunnel()
{
	RET=0

	g1a_recreate

	decap_route_wait offload
	traffic_check "$IPIP_PKT_COUNT"

	log_test "offload indication: local address added before the tunnel"
}

# Remove the local address of a live tunnel and check that decapsulation stops.
# Add it back and check that decapsulation is offloaded again.
decap_order_addr_readd()
{
	RET=0

	ip address del 192.0.2.65/32 dev dummy1
	traffic_check_dir 0 "$h2" "$ol2" "$h1" 192.0.2.18 192.0.2.1

	ip address add 192.0.2.65/32 dev dummy1
	decap_route_wait offload
	traffic_check "$IPIP_PKT_COUNT"

	log_test "offload indication: local address re-added to a live tunnel"
}

# Decapsulation is only offloaded for a tunnel that is up, also when the local
# address is added while the tunnel is down.
decap_tunnel_down()
{
	RET=0

	# Setting the tunnel down flushes its encapsulation route.
	defer g1a_encap_route_add
	adf_ip_link_set_down g1a

	decap_route_wait trap
	ip address del 192.0.2.65/32 dev dummy1
	ip address add 192.0.2.65/32 dev dummy1
	decap_route_wait trap

	ip link set dev g1a up
	decap_route_wait offload

	log_test "offload indication: tunnel down and up"
}

# A down underlay prevents encapsulation, but decapsulation keeps working, so
# the decapsulation route stays offloaded.
decap_underlay_down()
{
	RET=0

	adf_ip_link_set_down dummy1

	decap_route_wait offload

	log_test "offload indication: underlay down"
}

decap_tunnel_create_underlay_down()
{
	RET=0

	adf_ip_link_set_down dummy1
	g1a_recreate

	decap_route_wait offload

	log_test "offload indication: tunnel created, underlay down"
}

__unoffloadable_create()
{
	local desc=$1; shift

	RET=0

	g1a_recreate "$@"
	defer g1a_recreate

	encap_route_wait trap
	decap_route_wait trap
	traffic_check "$IPIP_PKT_COUNT"

	log_test "unoffloadable: tunnel created with $desc"
}

unoffloadable_create_fixed_tos()
{
	__unoffloadable_create "fixed TOS" tos 0x10
}

unoffloadable_create_fixed_ttl()
{
	__unoffloadable_create "fixed TTL" ttl 64
}

unoffloadable_create_csum()
{
	RET=0

	# Both endpoints need to agree on the use of checksums.
	g1a_recreate csum
	defer g1a_recreate
	g2a_recreate csum
	defer g2a_recreate

	encap_route_wait trap
	decap_route_wait trap
	traffic_check "$IPIP_PKT_COUNT"

	log_test "unoffloadable: tunnel created with csum"
}

__unoffloadable_change()
{
	local desc=$1; shift
	local opt=$1; shift
	local val=$1; shift

	RET=0

	ip link set dev g1a type gre "$opt" "$val"
	encap_route_wait trap
	decap_route_wait trap
	traffic_check "$IPIP_PKT_COUNT"
	log_test "unoffloadable: tunnel changed to $desc"

	RET=0

	# The tunnel is offloadable again. The driver currently only offloads a
	# tunnel when it is created, so only check that traffic keeps flowing.
	ip link set dev g1a type gre "$opt" inherit
	traffic_check "$IPIP_PKT_COUNT"
	log_test "unoffloadable: tunnel changed back to $opt inherit"

	RET=0

	g1a_recreate
	encap_route_wait offload
	decap_route_wait offload
	traffic_check "$IPIP_PKT_COUNT"
	log_test "unoffloadable: re-created tunnel offloaded again after $desc"
}

unoffloadable_change_fixed_tos()
{
	__unoffloadable_change "fixed TOS" tos 0x10
}

unoffloadable_change_fixed_ttl()
{
	__unoffloadable_change "fixed TTL" ttl 64
}

same_addr_other_vrf()
{
	RET=0

	adf_vrf_create vrf3
	adf_ip_link_set_up vrf3
	adf_ip_link_add dummy3 type dummy
	adf_ip_link_set_master dummy3 vrf3
	adf_ip_link_set_up dummy3

	# The same local address in another VRF must not be matched with the
	# tunnel.
	adf_ip_addr_add dummy3 192.0.2.65/32

	decap_route_wait offload
	decap_route_wait trap dummy3
	traffic_check "$IPIP_PKT_COUNT"
	log_test "local address: same address in another VRF"

	RET=0

	# Deleting the tunnel must only release its own decapsulation route.
	adf_g1a_destroy

	decap_route_wait trap
	decap_route_wait trap dummy3
	log_test "local address: same address in another VRF, tunnel deleted"
}

conflict_on_underlay_move()
{
	RET=0

	adf_vrf_create vrf_ul1b
	adf_ip_link_set_up vrf_ul1b
	adf_ip_link_add dummy1b type dummy
	adf_ip_link_set_master dummy1b vrf_ul1b
	adf_ip_link_set_up dummy1b

	# The conflict below moves g1a to the slow path. Re-create it after g1b
	# is destroyed.
	defer g1a_recreate

	# A second tunnel with the same local address, but a different
	# underlay table. No conflict.
	adf_tunnel_create g1b gre 192.0.2.65 192.0.2.68 tos inherit dev dummy1b

	encap_route_wait offload
	decap_route_wait offload
	traffic_check "$IPIP_PKT_COUNT"
	log_test "local address: same address, different underlay tables"

	RET=0

	# Same local address in the same underlay table. Both tunnels are moved
	# to the slow path, but traffic keeps flowing.
	ip link set dev dummy1b master "v$ul1"

	encap_route_wait trap
	decap_route_wait trap
	traffic_check "$IPIP_PKT_COUNT"
	log_test "local address: conflict after underlay move"

	RET=0

	# The driver currently only offloads a tunnel when it is created, so
	# only check that traffic keeps flowing after the conflict is resolved.
	ip link set dev dummy1b master vrf_ul1b

	traffic_check "$IPIP_PKT_COUNT"
	log_test "local address: conflict resolved by underlay move"
}

conflict_on_tunnel_create()
{
	RET=0

	# Same local address in the same underlay table. Both tunnels are moved
	# to the slow path, but traffic keeps flowing.
	defer_scope_push
	adf_tunnel_create g1b gre 192.0.2.65 192.0.2.68 tos inherit dev dummy1

	encap_route_wait trap
	decap_route_wait trap
	traffic_check "$IPIP_PKT_COUNT"
	log_test "local address: conflict after tunnel creation"

	RET=0

	# The driver currently only offloads a tunnel when it is created, so
	# only check that traffic keeps flowing after the conflict is resolved.
	defer_scope_pop

	traffic_check "$IPIP_PKT_COUNT"
	log_test "local address: conflict resolved by tunnel deletion"

	RET=0

	g1a_recreate
	encap_route_wait offload
	decap_route_wait offload
	traffic_check "$IPIP_PKT_COUNT"
	log_test "local address: tunnel re-created after conflict"
}

unbound_tunnel_in_vrf()
{
	RET=0

	sw1_teardown_do
	defer sw1_teardown_restore

	adf_simple_if_init "$ol1" 192.0.2.2/28

	# Unlike in the standard SW1, the underlay is in the default VRF.
	adf_ip_link_set_up "$ul1"
	adf_vlan_create "$ul1" 111 "" 192.0.2.129/28
	adf_ip_link_add dummy1 type dummy
	adf_ip_link_set_up dummy1
	adf_ip_addr_add dummy1 192.0.2.65/32

	# Unbound: the underlay is the main table, not the tunnel's own VRF.
	adf_tunnel_create g1a gre 192.0.2.65 192.0.2.66 tos inherit
	adf_ip_link_set_master g1a "v$ol1"

	adf_ip_route_add 192.0.2.66/32 via 192.0.2.130
	adf_ip_route_add vrf "v$ol1" 192.0.2.16/28 nexthop dev g1a

	setup_wait

	encap_route_wait offload
	decap_route_wait offload
	traffic_check "$IPIP_PKT_COUNT"

	log_test "underlay: unbound tunnel in a VRF"
}

shared_underlay_migration_create()
{
	# SW2: a second tunnel, reachable only through a second underlay VRF.
	adf_vrf_create vrf_ul2b
	adf_ip_link_set_up vrf_ul2b
	adf_vlan_create "$ul2" 222 vrf_ul2b 192.0.2.146/28
	adf_ip_link_add dummy2b type dummy
	adf_ip_link_set_master dummy2b vrf_ul2b
	adf_ip_link_set_up dummy2b
	adf_ip_addr_add dummy2b 192.0.2.68/32
	adf_ip_route_add vrf vrf_ul2b 192.0.2.67/32 via 192.0.2.145

	adf_tunnel_create g2b gre 192.0.2.68 192.0.2.67 tos inherit dev dummy2b
	adf_ip_link_set_master g2b "v$ol2"

	# A second overlay subnet on each side, routed through the second
	# tunnel.
	adf_ip_addr_add "$h2" 198.51.100.18/28
	adf_ip_route_add vrf "v$h2" 198.51.100.0/28 via 198.51.100.17
	adf_ip_addr_add "$ol2" 198.51.100.17/28
	adf_ip_route_add vrf "v$ol2" 198.51.100.0/28 nexthop dev g2b

	adf_ip_addr_add "$h1" 198.51.100.1/28
	adf_ip_route_add vrf "v$h1" 198.51.100.16/28 via 198.51.100.2
	adf_ip_addr_add "$ol1" 198.51.100.2/28

	# SW1: a second underlay VRF, with a path only to the second tunnel.
	adf_vrf_create vrf_ul1b
	adf_ip_link_set_up vrf_ul1b
	adf_vlan_create "$ul1" 222 vrf_ul1b 192.0.2.145/28
	adf_ip_route_add vrf vrf_ul1b 192.0.2.68/32 via 192.0.2.146

	# Both SW1 tunnels are bound to dummy1.
	adf_ip_addr_add dummy1 192.0.2.67/32
	adf_tunnel_create g1b gre 192.0.2.67 192.0.2.68 tos inherit dev dummy1
	adf_ip_link_set_master g1b "v$ol1"
	adf_ip_route_add vrf "v$ol1" 198.51.100.16/28 nexthop dev g1b

	defer ip link set dev dummy1 master "v$ul1"
}

migration_check()
{
	local desc=$1; shift
	local g1a_works=$1; shift
	local g1b_works=$1; shift

	RET=0

	traffic_check $((g1a_works ? IPIP_PKT_COUNT : 0))
	traffic_check $((g1b_works ? IPIP_PKT_COUNT : 0)) \
		      198.51.100.1 198.51.100.18

	log_test "underlay: shared underlay $desc"
}

# Two tunnels are bound to the same dummy device, and each has a path to its
# remote endpoint only through one underlay VRF. Move the dummy device between
# the VRFs and check that only the tunnel whose underlay has a path works.
shared_underlay_migration()
{
	shared_underlay_migration_create

	migration_check "in the first VRF" 1 0

	ip link set dev dummy1 master vrf_ul1b
	migration_check "moved to the second VRF" 0 1

	ip link set dev dummy1 master "v$ul1"
	migration_check "moved back to the first VRF" 1 0

	ip link set dev dummy1 master vrf_ul1b
	migration_check "moved to the second VRF again" 0 1

	# Neither remote endpoint has a path in the main table. Do not let
	# the encapsulated packets take a default route, such as the one to
	# the management network.
	adf_ip_route_add unreachable 192.0.2.66/32
	adf_ip_route_add unreachable 192.0.2.68/32
	ip link set dev dummy1 nomaster
	migration_check "moved to the main table" 0 0
}

trap cleanup EXIT

setup_prepare
setup_wait
tests_run

exit "$EXIT_STATUS"
