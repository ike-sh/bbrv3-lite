#!/usr/bin/env bash
# All network reads and writes use this fixture. No host interfaces are queried.
# shellcheck disable=SC2034  # globals consumed by the sourced release
set -Eeuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work=$(mktemp -d /tmp/bbrv3-lite-test-mq.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
export BBRV3_SYS_CLASS_NET_ROOT="$work/net"
# shellcheck source=../net-tcp-tune.sh
source "$ROOT_DIR/net-tcp-tune.sh"

dev=ens42
net="$BBRV3_SYS_CLASS_NET_ROOT/$dev"
writes="$work/writes"
reads="$work/reads"
q="$work/qdisc"
c="$work/class"
snap="$work/action"
count=0
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS %s\n' "$*"; ((count+=1)); }
no_writes() { [[ ! -s "$writes" ]] || fail "$1 unexpected writes: $(<"$writes")"; }
reject() {
    local label="$1"; shift
    : > "$writes"
    if "$@" >"$work/out" 2>"$work/err"; then fail "$label accepted"; fi
    no_writes "$label"
    pass "$label"
}
fixture() {
    local tx="$1" classes="$2" kind="${3:-fq_codel}" major="${4:-}" i
    rm -rf -- "$net"
    mkdir -p "$net/queues" "$net/device"
    ln -s "$work/hv_netvsc" "$net/device/driver"
    printf '02:00:00:00:00:42\n' > "$net/address"
    printf '17\n' > "$net/ifindex"
    mock_capacity=$classes; fault=
    : > "$writes"; : > "$reads"; : > "$c"
    printf 'qdisc mq %s: root\n' "${major:-0}" > "$q"
    for ((i=1; i<=tx; i++)); do
        mkdir "$net/queues/tx-$((i-1))"
        printf 'qdisc %s 0: parent %s:%x' "$kind" "$major" "$i" >> "$q"
        case "$kind" in
            fq_codel) printf ' limit 10240p flows 1024 quantum 1514 target 5ms interval 100ms memory_limit 32Mb ecn drop_batch 64' >> "$q" ;;
            fq) printf ' limit 10000p flow_limit 100p buckets 1024 orphan_mask 1023 bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1 weights 589824 196608 65536 quantum 3028b' >> "$q" ;;
        esac
        printf '\n' >> "$q"
    done
    for ((i=1; i<=classes; i++)); do printf 'class mq %s:%x root\n' "$major" "$i" >> "$c"; done
    cp "$q" "$work/original.q"; cp "$c" "$work/original.c"
}
ip() {
    case "$*" in
        "-d link show dev $dev")
            [[ "$fault" != ip ]] || return 1
            if [[ "$fault" == missing-cap ]]; then echo "17: $dev: <UP>"; return 0; fi
            printf '17: %s: <UP> mtu 1500\n    link/ether 02:00:00:00:00:42 numtxqueues %s numrxqueues 1\n' "$dev" "$mock_capacity" ;;
        '-4 route show '*|'-6 route show '*) : ;;
        '-o link show') printf '17: %s: <UP> mtu 1500\n' "$dev" ;;
        *) return 1 ;;
    esac
}
tc() {
    case "$*" in
        "qdisc show dev $dev") [[ "$fault" != qdisc ]] || return 1; cat "$q" ;;
        "class show dev $dev")
            [[ "$fault" != class ]] || return 1
            cat "$c"
            case "$fault" in
                hotplug) mkdir -p "$net/queues/tx-1" ;;
                ifindex) echo 18 > "$net/ifindex" ;;
                rename) echo 02:00:00:00:00:99 > "$net/address" ;;
                replace-queue) mv "$net/queues/tx-0" "$net/old"; mkdir "$net/queues/tx-0" ;;
            esac ;;
        "filter show dev $dev parent "*)
            printf '%s\n' "$*" >> "$reads"
            if [[ "$fault" == filter && "$6" == :40 ]]; then echo 'filter protocol ip pref 10'; fi ;;
        'qdisc show dev ens43') cat "$work/other" ;;
        'class show dev ens43'|'filter show dev ens43 parent '*) : ;;
        *)
            printf 'tc %s\n' "$*" >> "$writes"
            case "$*" in
                "qdisc replace dev $dev root fq")
                    [[ "$fault" != replace ]] || return 1
                    echo 'qdisc fq 8001: root refcnt 65 limit 10000p' > "$q"; : > "$c" ;;
                "qdisc replace dev $dev root handle 1: htb default 10")
                    echo 'qdisc htb 1: root default 0x10' > "$q"; : > "$c" ;;
                "class replace dev $dev parent 1: classid 1:10 htb "*)
                    [[ "$fault" != htb ]] || return 1
                    echo 'class htb 1:10 root leaf 10: rate 100Mbit ceil 100Mbit' > "$c" ;;
                "qdisc replace dev $dev parent 1:10 handle 10: fq")
                    [[ "$fault" != leaf ]] || return 1
                    echo 'qdisc fq 10: parent 1:10' >> "$q" ;;
                "qdisc del dev $dev root")
                    [[ "$fault" != rollback && "$(sysctl -n net.core.default_qdisc)" == fq_codel ]] || return 1
                    cp "$work/original.q" "$q"; cp "$work/original.c" "$c"
                    if [[ "$fault" == bad-replay ]]; then sed -i 's/10240p/10241p/' "$q"; fi ;;
                'qdisc replace dev ens43 root fq') [[ "$fault" != secondary ]] || return 1
                    echo 'qdisc fq 8002: root' > "$work/other" ;;
                'qdisc replace dev ens43 root handle 222: fq_codel') echo 'qdisc fq_codel 222: root' > "$work/other" ;;
                *) return 1 ;;
            esac ;;
    esac
}
sysctl() {
    local key value
    if [[ "$1" == -n ]]; then
        if [[ "$2" == net.ipv4.tcp_available_congestion_control ]]; then echo 'reno bbr'; return; fi
        cat "$work/values/$2" || return 1; return 0
    fi
    printf 'sysctl %s\n' "$*" >> "$writes"
    case "$1 $2" in
        '-q -w') printf '%s\n' "${3#*=}" > "$work/values/${3%%=*}" ;;
        '-q -p')
            while IFS=' ' read -r key _ value; do
                [[ "$key" == net.* ]] || continue
                printf '%s\n' "$value" > "$work/values/$key"
                [[ "$fault" != sysctl ]] || return 1
            done < "$3" ;;
        *) return 1 ;;
    esac
}
accept() {
    qdisc_guard "$dev" > "$work/stdout" || fail "$1 guard"
    [[ ! -s "$work/stdout" ]] || fail "$1 data stream contaminated"
    action_qdisc_snapshot "$dev" "$snap" || fail "$1 snapshot"
    action_qdisc_snapshot_validate "$snap" || fail "$1 offline"
    if [[ $(snapshot_field "$snap" KIND) == mq ]]; then
        mq_child_replay_rows_from_stream < "$snap" > "$work/rows" || fail "$1 snapshot replay rows"
        [[ "$(wc -l < "$work/rows")" == "$(interface_tx_queue_count "$dev")" ]] || fail "$1 child count"
    fi
    no_writes "$1"
    pass "$1"
}

fixture 1 64
accept 'A01 hv_netvsc 1/1/64 fq_codel'
[[ $(grep -c '^class mq ' "$snap") == 64 ]] || fail 'class truncation'
fixture 1 64 fq
accept 'A02 hv_netvsc 1/1/64 fq'
fixture 2 64
accept 'A03 synthetic 2/2/64'
fixture 4 64
accept 'A04 synthetic 4/4/64'
fixture 3 16
ln -sfn "$work/virtio_net" "$net/device/driver"
accept 'A05 synthetic virtio 3/3/16'
fixture 2 2 pfifo_fast
accept 'A06 2/2/2'
fixture 8 8
accept 'A07 8/8/8'
fixture 4 4 fq 8003
accept 'A08 nonzero root 4/4/4'
sed -i '2s/fq 0:/fq 123:/' "$q"
sed -i '1s/$/ leaf 123:/' "$c"
accept 'A09 explicit leaf'
tac "$c" > "$work/reverse"; mv "$work/reverse" "$c"
accept 'A10 reordered classes'
fixture 16 64
sed -i 's/parent :a /parent 0:0A /' "$q"
accept 'A11 hex minor 0:0A, :10, :20, :40'
for kind in fq fq_codel; do
    fixture 1 1
    echo "qdisc $kind 8001: root refcnt 65" > "$q"; : > "$c"
    accept "A$((count+1)) root $kind"
done
printf 'qdisc htb 1: root default 0x10\nqdisc fq 10: parent 1:10\n' > "$q"
echo 'class htb 1:10 root leaf 10: rate 100Mbit ceil 100Mbit' > "$c"
accept 'A14 managed HTB/FQ'
fixture 1 64; rmdir "$net/queues/tx-0"; reject B01 qdisc_guard "$dev"
fixture 1 64; mkdir "$net/queues/tx-1"; reject B02 apply_fq "$dev"
grep -Fq 'tx-1' "$work/err" || fail 'missing TX identifier'
fixture 2 64; sed -i '1d' "$c"; reject B03 qdisc_guard "$dev"
fixture 1 64; echo 'class mq :1 root' >> "$c"; reject B04 qdisc_guard "$dev"
fixture 2 64; sed -i 's/parent :2 /parent :1 /' "$q"; reject B05 qdisc_guard "$dev"
fixture 2 64; sed -i '2s/:2/0:01/' "$c"; reject B06 qdisc_guard "$dev"
fixture 1 64; sed -i 's/:40 /:41 /' "$c"; reject B07 qdisc_guard "$dev"
fixture 1 64; sed -i 's/parent :1/parent 8003:1/' "$q"; reject B08 qdisc_guard "$dev"
fixture 1 64; sed -i '$s/$/ leaf 123:/' "$c"; reject B09 qdisc_guard "$dev"
fixture 1 64 cake; reject B10 apply_shaping "$dev" 100
fixture 1 64; fault=filter; reject B11 apply_fq "$dev"
grep -q 'parent :40$' "$reads" || fail 'inactive filter not inspected'
fixture 1 64; sed -i '1s/0:/10000:/' "$q"; reject B12 qdisc_guard "$dev"
fixture 1 64; mv "$net/queues" "$net/unavailable"; reject B13 qdisc_guard "$dev"
fixture 1 64; fault=qdisc; reject B14a qdisc_guard "$dev"
fault=class; reject B14b qdisc_guard "$dev"
fixture 1 64; fault=ip; reject B15 qdisc_guard "$dev"
fixture 1 64; mock_capacity=32; reject B16 qdisc_guard "$dev"
fixture 2 64; mv "$net/queues/tx-1" "$net/queues/tx-2"; reject B17 qdisc_guard "$dev"
fixture 1 64; echo 'qdisc htb 55: root default 0x1' > "$q"; : > "$c"; reject B18 qdisc_guard "$dev"
fixture 2 64
action_qdisc_snapshot "$dev" "$snap"
sed '/parent :2 /d' "$snap" > "$snap.bad"
reject B19 action_qdisc_snapshot_validate "$snap.bad"
reject B19-replay restore_action_qdisc "$dev" "$snap.bad"
fixture 1 64; fault=missing-cap; reject B20 qdisc_guard "$dev"
fixture 2 2; fault=missing-cap; accept 'A15 ordinary MQ without numtxqueues'
fixture 1 64; mock_capacity='64 numtxqueues 64'; reject B21 qdisc_guard "$dev"
fixture 1 64; sed -i 's/parent :1/parent :0/' "$q"; reject B22 qdisc_guard "$dev"
fixture 1 64; sed -i 's/root$/root leaf 123: leaf 124:/' "$c"; reject B23 qdisc_guard "$dev"
fixture 1 64; echo 'qdisc cake 1: parent ffff:1' >> "$q"; reject B24 qdisc_guard "$dev"
fixture 1 64; sed -i 's/:40 /:10000 /' "$c"; reject B25 qdisc_guard "$dev"
fixture 2 64; sed -i 's/parent :2 /parent 0:01 /' "$q"; reject B26 qdisc_guard "$dev"
fixture 1 64; action_qdisc_snapshot "$dev" "$snap"
sed '/^MQ_TOPOLOGY/d' "$snap" > "$snap.bad"; reject B27 action_qdisc_snapshot_validate "$snap.bad"
sed '$d' "$snap" > "$snap.bad"; reject B28 action_qdisc_snapshot_validate "$snap.bad"
sed -n '1,4p' "$snap" >> "$snap.bad"; reject B29 action_qdisc_snapshot_validate "$snap.bad"
echo 'qdisc cake 1: root' > "$q"; : > "$c"; reject B30 restore_action_qdisc "$dev" "$snap"
fixture 1 64; ln -sfn "$work/ena" "$net/device/driver"; accept 'A16 synthetic ena'
ln -sfn "$work/vmxnet3" "$net/device/driver"; accept 'A17 synthetic vmxnet3'
fixture 1 64; sed -i 's/:1 /0:1 /' "$c"; accept 'A18 canonical 0:1 + :1'
fixture 1 64; sed -i '1s/root/root refcnt 65/' "$q"; accept 'A19 refcnt is not TX'
fixture 1 64; sed -i '2s/0: parent/123: parent/' "$q"; reject B31 qdisc_guard "$dev"
fixture 1 64; sed -i 's/:40 /8003:40 /' "$c"; reject B32 qdisc_guard "$dev"
fixture 1 64 fq; sed -i 's/589824/580000/' "$q"; reject B33 apply_fq "$dev"
fixture 1 64 fq; sed -i 's/priomap 1/priomap 0/' "$q"; reject B34 qdisc_guard "$dev"
fixture 1 64; action_qdisc_snapshot "$dev" "$snap"
printf 'KIND\tmq\n' >> "$snap"; reject B35 restore_action_qdisc "$dev" "$snap"

# Run production transaction, baseline, policy, config, persistence and restore
# functions over an isolated filesystem. Stub the OS boundary and hardware only.
require_root() { :; }
require_host_network_control() { :; }
require_systemd_runtime() { :; }
require_commands() { :; }
network_tuning_preflight() { :; }
auto_tune_route_guard() { :; }
detect_interface() { echo "$dev"; }
detect_mtu() { echo 1500; }
detect_kernel_hz() { echo 250; }
modprobe() { :; }
interface_counter() { echo 0; }
hardware_profile_values() {
    HARDWARE_CPU_COUNT=2; HARDWARE_MEMORY_MB=1024; HARDWARE_CLASS=small
    HARDWARE_LINK_MBIT=1000; HARDWARE_LINK_TRUST=unknown
    HARDWARE_RX_QUEUES=1; HARDWARE_TX_QUEUES=1; EFFECTIVE_BANDWIDTH_MBIT=1000
}
# Never let the uninstaller inspect or remove an actual installed CLI.
remove_cli_command() { printf 'remove-cli\n' >> "$writes"; }
legacy_shell_commands_preflight() { :; }
systemctl() {
    case "$1" in
        show)
            if [[ -f "$SERVICE_FILE" && "$*" != *bbr-optimize-persist* ]]; then
                printf 'LoadState=loaded\nUnitFileState=enabled\nActiveState=active\n'
            else printf 'LoadState=not-found\nUnitFileState=\nActiveState=inactive\n'; fi ;;
        is-active|is-enabled) [[ -f "$SERVICE_FILE" ]] ;;
        status) : ;;
        *) printf 'systemctl %s\n' "$*" >> "$writes"; [[ "$fault" != "$1" ]] ;;
    esac
}
reset_lab() {
    fixture 1 64
    reset_config
    lab=$(mktemp -d "$work/case.XXXXXX")
    STATE_DIR="$lab/state"; BASELINE_DIR="$STATE_DIR/baseline"; HISTORY_DIR="$STATE_DIR/history"
    FINAL_PATH_PROFILE_FILE="$STATE_DIR/final-path-profile.tsv"
    NIC_STATE_DIR="$STATE_DIR/interfaces"; NIC_POLICY_DIR="$lab/etc/interfaces.d"
    LEGACY_BACKUP_DIR="$STATE_DIR/original"; DNS_BACKUP_DIR="$STATE_DIR/dns"; IPV6_BACKUP_DIR="$STATE_DIR/ipv6"
    SERVICE_FILE="$lab/unit/bbrv3-lite.service"; LEGACY_SERVICE_FILE="$lab/unit/bbr-optimize-persist.service"
    CONFIG_FILE="$lab/etc/bbrv3-lite.conf"; SYSCTL_FILE="$lab/etc/sysctl.conf"; LEGACY_SYSCTL_FILE="$lab/etc/legacy.conf"
    PERSIST_DIR="$lab/persist"; PERSIST_SCRIPT="$PERSIST_DIR/net-tcp-tune.sh"
    HOME="$lab/home"; LOCK_FILE="$work/lock"; TMPDIR="$lab/tmp"; mkdir -p "$TMPDIR" "$HOME" "$lab/etc" "$lab/unit" "$work/values"
    local key value
    while read -r key; do
        case "$key" in
            net.core.default_qdisc) value=fq_codel ;;
            net.ipv4.tcp_congestion_control) value=bbr ;;
            net.ipv4.tcp_rmem|net.ipv4.tcp_wmem) value='4096 65536 16777216' ;;
            *) value=1 ;;
        esac
        echo "$value" > "$work/values/$key"
    done < <(tcp_baseline_sysctl_keys)
    capture_runtime_sysctls > "$lab/before"
    TC_SESSION_HTB_IFACE=""
}
original() {
    cmp "$q" "$work/original.q" && cmp "$c" "$work/original.c" || fail "$1 incorrect MQ replay"
}
restored() {
    original "$1"
    capture_runtime_sysctls > "$lab/after"
    cmp "$lab/before" "$lab/after" || fail "$1 sysctl drift"
    [[ ! -e "$CONFIG_FILE" && ! -e "$SERVICE_FILE" && ! -e "$PERSIST_SCRIPT" && ! -e "$NIC_POLICY_DIR" && ! -e "$SYSCTL_FILE" ]] || fail "$1 persistent residue"
}
must_fail() {
    if "$@" >"$work/out" 2>"$work/err"; then fail "unexpected success $*"; fi
}
reset_lab
cmd_install
verify_system_state
[[ $(root_qdisc_kind "$dev") == fq && $(sysctl -n net.core.default_qdisc) == fq ]]
grep -Fxq "systemctl restart $SERVICE_NAME" "$writes"
pass 'C01 install'
cp -a "$BASELINE_DIR" "$lab/first"
cp -a "$NIC_STATE_DIR" "$lab/first-nic"
cmd_install --interface "$dev"
verify_system_state
pass 'C02 reinstall'
diff -r "$lab/first" "$BASELINE_DIR"; diff -r "$lab/first-nic" "$NIC_STATE_DIR"
pass 'C03 immutable global + NIC originals'
cmp "$BASELINE_DIR/class.txt" "$work/original.c"
cmp "$BASELINE_DIR/qdisc.txt" "$work/original.q"
grep -Fxq $'net.core.default_qdisc\tfq_codel' "$BASELINE_DIR/sysctl.tsv"
pass 'C04 complete 64-class baseline'
nic_baseline_restore "$dev"; original C05
pass 'C05 MQ -> FQ -> MQ'
[[ $(sysctl -n net.core.default_qdisc) == fq ]]
grep -Fq 'sysctl -q -w net.core.default_qdisc=fq_codel' "$writes"
grep -Fq 'sysctl -q -w net.core.default_qdisc=fq' "$writes"
pass 'C15 temporary default and restoration'
apply_shaping "$dev" 100; verify_shaping "$dev" 100
nic_baseline_restore "$dev"; original C06
pass 'C06 MQ -> HTB/FQ -> MQ'
sed -i 's/qdisc fq_codel /qdisc fq /' "$q"
apply_configured_state
verify_system_state
pass 'C09 service apply from reboot-like mq/fq'
mkdir "$net/queues/tx-1"
reject C13-unmanage nic_unmanage "$dev"
reject C13 restore_baseline
rmdir "$net/queues/tx-1"
echo '02:00:00:00:00:99' > "$net/address"
reject C14 uninstall_managed 1
echo '02:00:00:00:00:42' > "$net/address"
mock_capacity=32; reject C13-capacity restore_baseline; mock_capacity=64
restore_baseline; restored C10
pass 'C10 restore'
cmd_install
uninstall_managed 0; restored C11
[[ -s "$BASELINE_DIR/class.txt" ]]
pass 'C11 uninstall (keep state)'
cmd_install
uninstall_managed 1; restored C11-purge
[[ ! -e "$STATE_DIR" ]]
pass 'C11-purge uninstall --purge-state'
for injected in replace htb leaf; do
    reset_lab; fault=$injected
    case "$fault" in
        replace) must_fail apply_fq "$dev"; grep -Fq "tc qdisc replace dev $dev root fq" "$writes" ;;
        htb) must_fail apply_shaping "$dev" 100; grep -Fq 'tc class replace' "$writes" ;;
        leaf) must_fail apply_shaping "$dev" 100; grep -Fq 'parent 1:10 handle 10: fq' "$writes" ;;
    esac
    restored "$injected"; pass "C07 $injected failure rollback"
done
for injected in sysctl config enable restart; do
    reset_lab; fault=$injected
    (
        if [[ "$fault" == config ]]; then save_config() { echo config >> "$writes"; return 1; }; fi
        must_fail cmd_install
        [[ -z "$ACTION_TRANSACTION_DIR" ]] || fail "$fault rollback incomplete"
    )
    grep -Fq "tc qdisc del dev $dev root" "$writes" || fail "$fault did not restore after FQ"
    grep -Fq "$injected" "$writes" || fail "did not inject $fault"
    restored "$injected"; pass "C08 $injected failure rollback"
done
reset_lab
(
    WIZARD_PEER=""
    verify_system_state() { echo final-verify >> "$writes"; return 1; }
    must_fail auto_tune_run_transaction "$dev" balanced mixed 0 100 0
    grep -Fxq final-verify "$writes"
    restored auto
)
pass 'C08-auto final verification rollback'
reset_lab
cmd_install
mkdir -p "$BBRV3_SYS_CLASS_NET_ROOT/ens43/queues/tx-0"
echo 02:00:00:00:00:43 > "$BBRV3_SYS_CLASS_NET_ROOT/ens43/address"
echo 'qdisc fq_codel 222: root' > "$work/other"
nic_baseline_capture ens43
nic_policy_write ens43 fq 0 0 3 balanced mixed 0 0
cp "$work/original.q" "$q"; cp "$work/original.c" "$c"
fault=secondary
must_fail apply_configured_state
grep -Fq 'tc qdisc replace dev ens43 root fq' "$writes"
original C12
[[ $(<"$work/other") == 'qdisc fq_codel 222: root' && -z "$NIC_RUNTIME_TRANSACTION_DIR" ]]
fault=; apply_configured_state
nic_unmanage ens43
[[ $(root_qdisc_kind "$dev") == fq && $(<"$work/other") == 'qdisc fq_codel 222: root' ]]
restore_baseline; restored C12
pass 'C12 mixed multi-NIC apply, rollback and unmanage'
reset_lab
fixture 2 2
capture_baseline "$dev"
rm "$BASELINE_DIR/mq-topology.tsv"
sed -i 's/^CREATED_BY.*/CREATED_BY\t8.0.9/' "$BASELINE_DIR/manifest"
tcp_baseline_validate "$BASELINE_DIR"
mq_snapshot_queue_preflight "$dev" "$BASELINE_DIR/qdisc.txt"
[[ ! -e "$BASELINE_DIR/mq-topology.tsv" ]]
pass 'C16 legacy schema 3 without queue evidence'
reset_lab
(
    WIZARD_PEER=""
    verify_system_state() { fault=rollback; return 1; }
    rc=0; auto_tune_run_transaction "$dev" balanced mixed 0 100 0 >"$work/out" 2>"$work/err" || rc=$?
    [[ "$rc" == "$ROLLBACK_FAILURE_RC" && -s "$ACTION_TRANSACTION_DIR/qdiscs/$dev.snapshot" && "$ACTION_TRANSACTION_ROLLBACK_FAILED" == 1 ]] || fail "rollback status $rc"
    grep -Fq 'class mq :40 root' "$ACTION_TRANSACTION_DIR/qdiscs/$dev.snapshot"
)
pass 'C17 failed rollback RC73 retains evidence'
reset_lab
fault=filter; reject C18 cmd_install
for injected in hotplug rename replace-queue ifindex; do
    reset_lab; fault=$injected
    reject "C18 $injected during capture" action_qdisc_snapshot "$dev" "$snap"
done
reset_lab
tc_trial_transaction_begin "$dev"; apply_shaping "$dev" 100
tc_trial_transaction_rollback; original trial
pass 'C19 temporary TC rollback'
reset_lab
measure_begin "$dev"; apply_fq "$dev"; measure_restore; original measure
pass 'C20 measurement/compare restore'
reset_lab
rc=0
(
    trap cleanup_core_exit EXIT
    trap 'exit 143' TERM
    tc_trial_transaction_begin "$dev" || exit 1
    apply_shaping "$dev" 100 || exit 1
    kill -TERM "$BASHPID"
) || rc=$?
[[ "$rc" == 143 ]]; original signal
pass 'C21 TERM cleanup'
reset_lab
action_qdisc_snapshot "$dev" "$snap"
apply_fq "$dev"; fault=bad-replay
echo fq > "$work/values/net.core.default_qdisc"
must_fail restore_action_qdisc "$dev" "$snap"
[[ $(sysctl -n net.core.default_qdisc) == fq ]]
pass 'C22 replay parameter drift fails and resets default'
printf 'v8.0.10 MQ compatibility: PASS (%d fixture cases)\n' "$count"
