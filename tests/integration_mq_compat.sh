#!/usr/bin/env bash
# Disposable Linux namespaces only. Never select or modify the default route.
set -Eeuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../net-tcp-tune.sh
source "$ROOT_DIR/net-tcp-tune.sh"
require_commands ip tc ethtool
work=$(mktemp -d)
veth_created=0; tap_created=0
cleanup() {
    (( ! veth_created )) || ip link del b810v
    (( ! tap_created )) || ip tuntap del dev b810tap mode tap multi_queue
    rm -rf -- "$work"
}
trap cleanup EXIT

# Like integration_tc.sh, use the kernel-created leaf as read-only evidence
# when the namespace hides default_qdisc. A global write is never permitted.
sysctl() {
    [[ "$*" == '-n net.core.default_qdisc' ]] || return 1
    if [[ -e /proc/sys/net/core/default_qdisc ]]; then
        command sysctl "$@"
    else
        printf '%s\n' "$observed"
    fi
}
cycle() {
    local iface="$1" active="$2" capacity="$3" snap="$work/original" observed
    tc qdisc show dev "$iface" > "$work/q"
    tc class show dev "$iface" > "$work/c"
    [[ "$(interface_tx_queue_count "$iface")" == "$active" ]]
    [[ $(grep -c '^class mq ' "$work/c") == "$capacity" ]]
    [[ $(grep -c ' parent ' "$work/q") == "$active" ]]
    observed=$(awk '$1=="qdisc" && $3=="0:" && $4=="parent" {print $2; exit}' "$work/q")
    [[ -n "$observed" && "$(sysctl -n net.core.default_qdisc)" == "$observed" ]]
    action_qdisc_snapshot "$iface" "$snap"
    [[ $(grep -c '^class mq ' "$snap") == "$capacity" ]]
    apply_fq "$iface"
    [[ $(root_qdisc_kind "$iface") == fq ]]
    restore_action_qdisc "$iface" "$snap"
    apply_shaping "$iface" 100
    verify_shaping "$iface" 100
    restore_action_qdisc "$iface" "$snap"
    tc qdisc show dev "$iface" > "$work/after.q"
    tc class show dev "$iface" > "$work/after.c"
    diff -u <(LC_ALL=C sort "$work/q") <(LC_ALL=C sort "$work/after.q")
    diff -u <(LC_ALL=C sort "$work/c") <(LC_ALL=C sort "$work/after.c")
    printf 'PASS real MQ %s TX=%s classes=%s (FQ + HTB/FQ round trips)\n' "$iface" "$active" "$capacity"
}

for n in 1 2 4; do
    ip link add b810v numtxqueues 64 numrxqueues 64 type veth peer name b810p numtxqueues 64 numrxqueues 64
    veth_created=1
    ip link set b810v up; ip link set b810p up
    ethtool -L b810v tx "$n" rx "$n"
    tc qdisc replace dev b810v root handle 8003: mq
    cycle b810v "$n" 64
    ip link del b810v
    veth_created=0
done
ip link show dev b810tap >/dev/null 2>&1 && { echo 'test TAP already exists' >&2; exit 1; }
ip tuntap add dev b810tap mode tap multi_queue
tap_created=1
ip link set b810tap up
[[ $(root_qdisc_handle b810tap) == 0: ]]
slots=$(tc class show dev b810tap | grep -c '^class mq ')
(( slots > 1 ))
cycle b810tap 1 "$slots"
