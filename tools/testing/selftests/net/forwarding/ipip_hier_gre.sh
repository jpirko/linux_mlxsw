#!/bin/bash
# SPDX-License-Identifier: GPL-2.0

# Test IP-in-IP GRE tunnels without key.
# This test uses hierarchical topology for IP tunneling tests. See
# ipip_lib.sh for more details.

ALL_TESTS="
	gre_hier4
	gre_ttl_inherit
	gre_mtu_change
"

NUM_NETIFS=6
source lib.sh
source tc_common.sh
source ipip_lib.sh

setup_prepare()
{
	h1=${NETIFS[p1]}
	ol1=${NETIFS[p2]}

	ul1=${NETIFS[p3]}
	ul2=${NETIFS[p4]}

	ol2=${NETIFS[p5]}
	h2=${NETIFS[p6]}

	forwarding_enable
	vrf_prepare
	h1_create
	h2_create
	sw1_hierarchical_create gre $ol1 $ul1
	sw2_hierarchical_create gre $ol2 $ul2
}

gre_hier4()
{
	RET=0

	ping_test $h1 192.0.2.18 " gre hierarchical"
}

outer_ttl_check()
{
	local ttl=$1; shift
	local pref=$((ttl - 1))
	local t0

	t0=$(tc_rule_stats_get "$ul2" "$pref" ingress)
	$MZ "$h1" -c 10 -p 64 -a own -b "$(mac_get "$ol1")" -A 192.0.2.1 \
		-B 192.0.2.18 -t udp "ttl=$ttl,sp=12345,dp=54321" -q \
		-d "$MZ_DELAY"
	busywait "$TC_HIT_TIMEOUT" until_counter_is ">= $((t0 + 10))" \
		 tc_rule_stats_get "$ul2" "$pref" ingress > /dev/null
	check_err $? "Outer TTL of packets sent with TTL $ttl is not $pref"
}

gre_ttl_inherit()
{
	local ttl

	RET=0

	# The tunnel does not set a TTL, so the outer header inherits the TTL
	# of the inner packet. SW1 decrements the TTL when forwarding the
	# packet into the tunnel. Each filter counts one outer TTL value and
	# uses that value as its preference.
	tc qdisc add dev "$ul2" clsact
	for ttl in 9 19; do
		tc filter add dev "$ul2" ingress pref "$ttl" protocol 802.1q \
			flower "$TC_FLAG" vlan_id 111 vlan_ethtype ipv4 \
			src_ip 192.0.2.65 dst_ip 192.0.2.66 ip_ttl "$ttl" \
			action pass
	done

	outer_ttl_check 10
	outer_ttl_check 20

	tc qdisc del dev "$ul2" clsact

	log_test "gre hierarchical: outer TTL inherited"
}

gre_mtu_change()
{
	test_mtu_change gre
}

cleanup()
{
	pre_cleanup

	sw2_hierarchical_destroy $ol2 $ul2
	sw1_hierarchical_destroy $ol1 $ul1
	h2_destroy
	h1_destroy
	vrf_cleanup
	forwarding_restore
}

trap cleanup EXIT

setup_prepare
setup_wait
tests_run

exit $EXIT_STATUS
