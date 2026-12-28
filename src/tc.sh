# -----------------------------------------------------------------------------
# Traffic control: HTB aggregate shaper + FQ leaf, full verification and rollback.
# -----------------------------------------------------------------------------

TC_SESSION_HTB_IFACE=""
TC_BUILDING_HTB=""
TC_TRIAL_IFACE=""
TC_TRIAL_SNAPSHOT=""
QDISC_DEFAULT_TRANSACTION_ACTIVE=0
QDISC_DEFAULT_TRANSACTION_ORIGINAL=""
# Enough for 1 Tbit/s even at CONFIG_HZ=100. The actual value remains rate/HZ,
# so ordinary VPS rates do not inherit a large bucket merely because the cap
# supports modern 25/100/400G NICs.
HTB_BURST_CAP=2147483647

tc_dependencies() { require_commands ip tc awk; }

qdisc_module_hint() {
    local kind="$1" module="sch_$1"
    command_exists modprobe || return 0
    modprobe -q "$module" 2>/dev/null || true
    # A qdisc can be built into the kernel and therefore have no module entry.
    # The real replace operation below remains the authoritative capability
    # check and is always followed by structural verification.
    return 0
}

qdisc_default_kind_valid() {
    case "${1:-}" in fq|fq_codel|pfifo_fast|pfifo|bfifo|noqueue) return 0 ;; *) return 1 ;; esac
}

qdisc_default_transaction_restore() {
    local original actual
    (( ${QDISC_DEFAULT_TRANSACTION_ACTIVE:-0} == 1 )) || return 0
    original="$QDISC_DEFAULT_TRANSACTION_ORIGINAL"
    qdisc_default_kind_valid "$original" || return 1
    sysctl -q -w "net.core.default_qdisc=$original" >/dev/null 2>&1 || return 1
    actual=$(sysctl -n net.core.default_qdisc 2>/dev/null) || return 1
    [[ "$actual" == "$original" ]] || return 1
    QDISC_DEFAULT_TRANSACTION_ACTIVE=0
    QDISC_DEFAULT_TRANSACTION_ORIGINAL=""
}

qdisc_default_transaction_begin() {
    local target="$1" original actual
    qdisc_default_kind_valid "$target" || return 1
    (( ${QDISC_DEFAULT_TRANSACTION_ACTIVE:-0} == 0 )) || return 1
    original=$(sysctl -n net.core.default_qdisc 2>/dev/null) || return 1
    qdisc_default_kind_valid "$original" || return 1
    [[ "$original" != "$target" ]] || return 0
    # Publish the original value before the host-wide write. cleanup_core can
    # then restore it even if INT/TERM arrives in the following instructions.
    QDISC_DEFAULT_TRANSACTION_ORIGINAL="$original"
    QDISC_DEFAULT_TRANSACTION_ACTIVE=1
    if ! sysctl -q -w "net.core.default_qdisc=$target" >/dev/null 2>&1; then
        qdisc_default_transaction_restore || true
        return 1
    fi
    actual=$(sysctl -n net.core.default_qdisc 2>/dev/null) || {
        qdisc_default_transaction_restore || true
        return 1
    }
    if [[ "$actual" != "$target" ]]; then
        qdisc_default_transaction_restore || true
        return 1
    fi
}

network_tuning_preflight() {
    local iface="$1" need_shaping="${2:-0}" key
    tc_dependencies || return 1
    [[ -e "${BBRV3_SYS_CLASS_NET_ROOT:-/sys/class/net}/$iface" ]] || { die "网卡不存在: $iface"; return 1; }
    tc qdisc show dev "$iface" >/dev/null 2>&1 || { die "无法读取 $iface 的 qdisc；缺少 NET_ADMIN 或驱动不支持"; return 1; }
    for key in default_qdisc rmem_max wmem_max somaxconn netdev_max_backlog; do
        [[ -e "/proc/sys/net/core/$key" ]] || { die "内核缺少受管 sysctl: net.core.$key"; return 1; }
    done
    [[ -e /proc/sys/net/ipv4/tcp_congestion_control ]] || { die "内核缺少 TCP 拥塞控制 sysctl"; return 1; }
    [[ -e /proc/sys/net/ipv4/tcp_max_syn_backlog ]] || { die "内核缺少 TCP SYN backlog sysctl"; return 1; }
    qdisc_module_hint fq
    (( need_shaping == 0 )) || qdisc_module_hint htb
    hardware_profile_values "$iface" "${BANDWIDTH_MBIT:-0}" || return 1
    log INFO "硬件预检: ${HARDWARE_CLASS}, ${HARDWARE_CPU_COUNT} CPU, ${HARDWARE_MEMORY_MB} MiB RAM, ${HARDWARE_RX_QUEUES}/${HARDWARE_TX_QUEUES} RX/TX queues, link ${HARDWARE_LINK_MBIT} Mbit"
    log INFO "硬件建议: $(hardware_scaling_note)"
}

root_qdisc_kind_from_stream() {
    awk '$1=="qdisc" && $0 ~ / root([[:space:]]|$)/ {print $2; exit}'
}

root_qdisc_kind() {
    local text
    text=$(tc qdisc show dev "$1" 2>/dev/null) || return 1
    root_qdisc_kind_from_stream <<< "$text"
}

qdisc_replay_args_from_stream() {
    awk '
        $1=="qdisc" && $0~/ root([[:space:]]|$)/ {
            seen=0; bands=3;
            for(i=1;i<=NF;i++) {
                if(seen) {
                    if($i=="refcnt") {i++; continue}
                    if($i=="bands") {bands=$(i+1); i++; continue}
                    if($i=="priomap") {i+=16; continue}
                    if($i=="weights") {i+=bands; continue}
                    token=$i; if(token ~ /^[0-9]+[pb]$/) sub(/[pb]$/, "", token)
                    printf "%s%s", (out?" ":""), token; out=1
                }
                if($i=="root") seen=1
            }
            print ""; exit
        }'
}

root_qdisc_replay_args() {
    tc qdisc show dev "$1" 2>/dev/null | qdisc_replay_args_from_stream
}

qdisc_handle_valid() {
    [[ "${1:-}" =~ ^[[:xdigit:]]{1,4}:$ ]]
}

root_qdisc_handle_from_stream() {
    awk '$1=="qdisc" && $0~/ root([[:space:]]|$)/ {
        if ($3 ~ /^[[:xdigit:]]+:$/) print $3
        exit
    }'
}

root_qdisc_handle() {
    tc qdisc show dev "$1" 2>/dev/null | root_qdisc_handle_from_stream
}

replace_root_qdisc_snapshot() {
    local iface="$1" kind="$2" handle="$3"; shift 3
    qdisc_handle_valid "$handle" || return 1
    tc qdisc replace dev "$iface" root handle "$handle" "$kind" "$@"
}

replace_child_qdisc_snapshot() {
    local iface="$1" parent="$2" kind="$3" handle="$4"; shift 4
    qdisc_handle_valid "$handle" || return 1
    tc qdisc replace dev "$iface" parent "$parent" handle "$handle" "$kind" "$@"
}

root_qdisc_snapshot_matches() {
    local iface="$1" kind="$2" handle="$3" args_string="$4" actual_kind actual_handle actual_args
    actual_kind=$(root_qdisc_kind "$iface") || return 1
    actual_handle=$(root_qdisc_handle "$iface") || return 1
    actual_args=$(root_qdisc_replay_args "$iface") || return 1
    [[ "$actual_kind" == "$kind" && "$actual_handle" == "$handle" && "$actual_args" == "$args_string" ]]
}

restore_classless_root_snapshot() {
    local iface="$1" kind="$2" handle="$3" args_string="$4" default_kind rc=0 restore_default=0
    local -a args=()
    case "$kind" in fq|fq_codel|pfifo_fast) ;; *) return 1 ;; esac
    qdisc_handle_valid "$handle" || return 1
    root_qdisc_snapshot_matches "$iface" "$kind" "$handle" "$args_string" && return 0
    if [[ "$handle" == 0: ]]; then
        # Handle 0 is owned by the kernel's automatic default qdisc. `replace
        # ... handle 0:` reports success but Linux assigns a generated handle,
        # so recreate it through default_qdisc.  A per-NIC restore may need a
        # different kind than the host-wide current default; switch only for
        # the delete/recreate window, then restore the global value and verify
        # both pieces of state again.
        default_kind=$(sysctl -n net.core.default_qdisc 2>/dev/null) || return 1
        if [[ "$default_kind" != "$kind" ]]; then
            qdisc_default_transaction_begin "$kind" || return 1
            restore_default=1
        fi
        if ! tc qdisc del dev "$iface" root >/dev/null 2>&1; then
            rc=1
        elif ! root_qdisc_snapshot_matches "$iface" "$kind" "$handle" "$args_string"; then
            rc=1
        fi
        if (( restore_default )); then
            qdisc_default_transaction_restore || rc=1
        fi
        (( rc == 0 )) || return 1
        root_qdisc_snapshot_matches "$iface" "$kind" "$handle" "$args_string"
        return
    fi
    [[ -n "$args_string" ]] && read -r -a args <<< "$args_string"
    replace_root_qdisc_snapshot "$iface" "$kind" "$handle" "${args[@]}" >/dev/null 2>&1 || return 1
    root_qdisc_snapshot_matches "$iface" "$kind" "$handle" "$args_string"
}

# Linux sch_mq walks num_tx_queues classes but only hashes the active
# real_num_tx_queues children. Validate entire sets, never a prefix of tc output.
# A view is a summary followed by one canonical replay row per active queue.
# Both sides of a comparison must independently prove a complete class mapping.
mq_class_rows_validate() {
    local mode="$1" inventory="${2:-}" context="${3:-MQ}"
    LC_ALL=C awk -v mode="$mode" -v inventory="$inventory" -v context="$context" '
        function invalid(why) { if(!reason) reason=why }
        function hex(s,    i,v) {
            if(length(s)>4 || s !~ /^[[:xdigit:]]+$/) return -1
            for(i=1;i<=length(s);i++) v=16*v+index("0123456789abcdef",tolower(substr(s,i,1)))-1
            return v+0
        }
        function handle(s,    h) {
            if(s !~ /^[[:xdigit:]]+:$/) return -1
            h=hex(substr(s,1,length(s)-1))
            return h
        }
        function minor(s,    a,m) {
            if(split(s,a,":")!=2 || (a[1]!="" && hex(a[1])!=root)) return -1
            m=hex(a[2])
            return m>0 ? m : -1
        }
        function valid_mac(s,    a,i) {
            if(split(s,a,":")!=6) return 0
            for(i=1;i<=6;i++) if(length(a[i])!=2 || hex(a[i])<0) return 0
            return 1
        }
        function metadata(line,    a) {
            if(split(line,a,"\t")!=5 || a[1]!="MQ_TOPOLOGY" || a[2]!~/^[a-zA-Z0-9_.:-]+$/ ||
               length(a[2])>15 || a[2]~/^(auto|[.][.]?)$/ || !valid_mac(a[3]) ||
               a[4]!~/^[1-9][0-9]*$/ || a[4]>65535 ||
               (a[5]!="unknown" && (a[5]!~/^[1-9][0-9]*$/ || a[5]>65535))) {
                invalid("队列证据格式非法"); return
            }
            iface=a[2]; mac=a[3]; tx=a[4]+0; cap=a[5]
        }
        BEGIN { tx=cap="unknown"; iface=mac="-"; if(mode=="live") metadata(inventory) }
        !NF {next}
        $1=="KIND" || $1=="RATE" || $1=="ARGS" {
            if(mode=="live" || !((NR==1 && $0=="KIND\tmq") || (NR==2 && $0=="RATE\t") || (NR==3 && $0=="ARGS\t")))
                invalid("异常快照头")
            next
        }
        $1=="MQ_TOPOLOGY" {
            if(mode=="live" || meta++) invalid("重复或非预期的队列证据")
            else metadata($0)
            next
        }
        $1=="qdisc" && $4=="root" {
            roots++; root=handle($3)
            if($2!="mq" || root<0 || root==65535 ||
               !(NF==4 || (NF==6 && $5=="refcnt" && $6~/^[0-9]+$/))) invalid("MQ root 类型、handle 或参数非法")
            next
        }
        $1=="qdisc" && ($2=="clsact" || $2=="ingress") && $3=="ffff:" && $4=="parent" && $5=="ffff:fff1" {next}
        $1=="qdisc" {children[++n]=$0; next}
        $1=="class" {classes[++k]=$0; next}
        {invalid("无法识别的 TC 层级或快照记录")}
        END {
            if(roots!=1) invalid("缺少唯一的 MQ root")
            for(j=1;j<=n;j++) {
                $0=children[j]; m=minor($5); h=handle($3)
                if($4!="parent" || m<1) {invalid("子队列 parent 非法或 major 不匹配 " $5); continue}
                if(m in child) invalid("重复 parent " $5)
                if($2!~/^(fq|fq_codel|pfifo_fast|pfifo|bfifo|noqueue)$/) invalid("不支持的子队列 " $2)
                if(h<0 || h==65535 || (h && (h==root || handles[h]++)) || ($2=="noqueue" && h)) invalid("非法或重复的叶子 handle " $3)
                if(!h && zero!="" && zero!=$2) invalid("内核默认叶子类型不一致")
                if(!h) zero=$2
                child[m]=h; kind[m]=$2; args=""; bands=weights=0
                for(i=6;i<=NF;i++) {
                    if($i=="refcnt") {if($(++i)!~/^[0-9]+$/) invalid("refcnt 非法"); continue}
                    # tc versions differ in their ability to parse these dumps.
                    # Only omit verified kernel defaults from the replay argv.
                    if($i=="bands" || $i=="weights" || $i=="priomap") {
                        if($i=="bands" && ($2=="fq" || $2=="pfifo_fast") && !bands++)
                            defaults="3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1"
                        else if($i=="weights" && $2=="fq" && !weights++)
                            defaults="589824 196608 65536"
                        else {invalid("异常或重复的叶子调度参数"); break}
                        fields=split(defaults,expected," ")
                        for(t=1;t<=fields;t++) if($(++i)!=expected[t]) {
                            invalid("无法安全重放自定义 bands、priomap 或 weights"); break
                        }
                        continue
                    }
                    if($i~/^(parent|root|handle|leaf|classid|qdisc|class)$/) invalid("异常子队列层级")
                    token=$i; if(token~/^[0-9]+[pb]$/) sub(/[pb]$/,"",token)
                    args=args (args?" ":"") token
                }
                params[m]=args
            }
            if(tx=="unknown") active=n; else active=tx
            if(active<1) invalid("没有活动 TX 队列")
            for(i=1;i<=active;i++) if(!(i in child)) {invalid("tx-" (i-1) " 缺少对应的子 Qdisc"); break}
            if(n!=active) invalid("活动 TX 与可见子队列数量不一致")
            if(mode!="children") {
                for(j=1;j<=k;j++) {
                    $0=classes[j]; m=minor($3)
                    if($2!="mq" || $4!="root" || m<1 || !(NF==4 || (NF==6 && $5=="leaf"))) {
                        invalid("Class 类型、ID、major 或层级非法 " $3); continue
                    }
                    if(seen[m]++) invalid("重复 Class " $3)
                    if(m>active && NF!=4) invalid("非活动 Class 存在显式 leaf " $3)
                    if(m<=active && (NF==6 ? handle($6) : 0)!=child[m]) invalid("Class 与叶子 handle 不匹配 " $3)
                }
                for(i=1;i<=active;i++) if(!seen[i]) {invalid("tx-" (i-1) " 缺少活动 Class"); break}
                if(cap=="unknown" && k!=active) invalid("额外 Class 缺少独立 numtxqueues 容量证据")
                if(cap!="unknown" && k!=cap) invalid("Class 数与分配容量冲突")
                for(i=1;i<=k;i++) if(!seen[i]) {invalid("Class ID 越界或缺失 " sprintf(":%x",i)); break}
            }
            if(reason) {
                printf "%s 拓扑校验失败，活动 TX %s，可见子队列 %d，MQ Class %d，分配容量 %s，原因：%s\n",context,tx,n,k,cap,reason > "/dev/stderr"
                exit 1
            }
            if(mode!="children") printf "%x:\t%d\t%d\t%s\t%s\t%s\n",root,n,k,iface,mac,cap
            for(i=1;i<=n;i++)
                printf "%s:%x\t%s\t%x:\t%s\n",(root?sprintf("%x",root):""),i,kind[i],child[i],params[i]
        }'
}

mq_child_replay_rows_from_stream() { mq_class_rows_validate children; }

mq_zero_handle_default_kind_from_rows() {
    local rows="$1"
    awk -F'\t' '
        $3=="0:" {kinds[$2]=1; found=1}
        END {
            if(!found) exit 0
            for(kind in kinds) {count++; selected=kind}
            if(count!=1) exit 1
            print selected
        }
    ' <<< "$rows"
}

# The name set must be exactly tx-0 .. tx-(N-1). Counting directories alone
# would accept a gap or a renamed queue. Keep inode evidence local to capture.
interface_tx_queue_count() {
    local dir="${BBRV3_SYS_CLASS_NET_ROOT:-/sys/class/net}/$1/queues" path count=0 max=-1 idx
    [[ -d "$dir" && -r "$dir" && -x "$dir" ]] || return 1
    for path in "$dir"/tx-*; do
        [[ "$path" != "$dir/tx-*" || -e "$path" ]] || continue
        [[ -d "$path" && ! -L "$path" ]] || return 1
        idx=${path##*/tx-}
        [[ "$idx" =~ ^(0|[1-9][0-9]{0,4})$ ]] && (( idx < 65535 )) || return 1
        if (( idx > max )); then max=$idx; fi
        ((count+=1))
    done
    (( max + 1 == count )) || return 1
    printf '%s\n' "$count"
}

mq_inventory() {
    local iface="$1" tx link capacity mac
    tx=$(interface_tx_queue_count "$iface") || { die "$iface 的 MQ 活动 TX 无法读取或索引不连续（unknown）"; return 1; }
    (( tx > 0 )) || { die "$iface 的 MQ 活动 TX 为 0，拒绝修改"; return 1; }
    mac=$(nic_current_mac "$iface") || return 1
    [[ "$mac" != unknown ]] || { die "$iface 的 MQ 网卡身份不可读"; return 1; }
    link=$(ip -d link show dev "$iface" 2>/dev/null) || { die "$iface 的 MQ 分配容量读取失败（numtxqueues unavailable）"; return 1; }
    capacity=$(awk '{
        for(i=1;i<=NF;i++) if($i=="numtxqueues") {hits++; value=$(i+1)}
    } END {
        if(!hits) print "unknown"
        else if(hits!=1 || value!~/^[1-9][0-9]*$/ || value>65535) exit 1
        else print value
    }' <<< "$link") || { die "$iface 的 numtxqueues 非法或不唯一"; return 1; }
    printf 'MQ_TOPOLOGY\t%s\t%s\t%s\t%s\n' "$iface" "$mac" "$tx" "$capacity"
}

mq_capture_identity() {
    local dir="${BBRV3_SYS_CLASS_NET_ROOT:-/sys/class/net}/$1"
    mq_inventory "$1" || return 1
    if [[ -e "$dir/ifindex" ]]; then
        local ifindex
        read -r ifindex < "$dir/ifindex" && is_uint "$ifindex" && (( ifindex > 0 )) || return 1
        printf 'ifindex=%s\n' "$ifindex"
    fi
    stat -Lc '%d:%i' "$dir" "$dir"/queues/tx-* || return 1
}

# Combined action snapshots keep their original header. Native baselines keep
# raw tc dumps byte-for-byte and store the same single evidence row separately.
mq_snapshot_view() {
    local file="$1" classes="${2:-$1}" evidence
    [[ -f "$file" && ! -L "$file" && -f "$classes" && ! -L "$classes" ]] || return 1
    if [[ "$classes" == "$file" ]]; then
        mq_class_rows_validate snapshot < "$file"
    else
        evidence="$(dirname "$file")/mq-topology.tsv"
        local -a inputs=("$file" "$classes")
        if [[ -e "$evidence" || -L "$evidence" ]]; then
            [[ -f "$evidence" && ! -L "$evidence" ]] && awk 'NR!=1 || $1!="MQ_TOPOLOGY" {exit 1} END {if(NR!=1) exit 1}' "$evidence" || return 1
            inputs+=("$evidence")
        fi
        local combined
        combined=$(awk '
            NF && FILENAME==ARGV[1] && $1!="qdisc" {exit 1}
            NF && FILENAME==ARGV[2] && $1!="class" {exit 1}
            NF {print}
        ' "${inputs[@]}") || return 1
        mq_class_rows_validate snapshot <<< "$combined"
    fi
}

# Metadata is optional only for the original one-class-per-child format.
# Never use a saved count instead of reading the current device.
mq_view_preflight() {
    local iface="$1" view="$2" inventory count classes name mac cap current_mac active allocated
    inventory=$(mq_inventory "$iface") || return 1
    IFS=$'\t' read -r _ _ current_mac active allocated <<< "$inventory"
    IFS=$'\t' read -r _ count classes name mac cap <<< "$view"
    if [[ "$mac" != - && ( "$name" != "$iface" || "$mac" != "$current_mac" ) ]]; then
        die "$iface 的 MQ 快照网卡身份漂移，拒绝恢复"; return 1
    fi
    if [[ "$active" != "$count" || ( "$allocated" != unknown && "$allocated" != "$classes" ) ||
          ( "$allocated" == unknown && "$cap" != unknown ) ]]; then
        die "$iface 的 MQ 拓扑与快照不兼容，活动 TX $active，快照子队列 $count，快照 MQ Class $classes，当前分配容量 $allocated"
        return 1
    fi
}

mq_snapshot_queue_preflight() {
    local iface="$1" file="$2" kind classes="$2" view
    [[ -f "$file" && ! -L "$file" ]] || return 1
    kind=$(root_qdisc_kind_from_stream < "$file") || return 1
    [[ "$kind" == mq ]] || return 0
    if [[ "${file##*/}" == qdisc.txt ]]; then classes="$(dirname "$file")/class.txt"; fi
    view=$(mq_snapshot_view "$file" "$classes") || return 1
    mq_view_preflight "$iface" "$view" || return 1
    # Check the current tree too, before a multi-NIC rollback writes sysctls.
    if [[ "$TC_BUILDING_HTB" == "$iface" ]]; then
        partial_htb_guard "$iface"
    else
        qdisc_guard "$iface"
    fi
}

# Return only validated, normalized data on stdout. Audit filters against the
# very same qdisc/class dump, including all inactive selectors.
mq_live_view() {
    local iface="$1" before after inventory qdisc_text class_text view driver
    before=$(mq_capture_identity "$iface") || return 1
    inventory="${before%%$'\n'*}"
    qdisc_text=$(tc qdisc show dev "$iface" 2>/dev/null) || { die "$iface 的 MQ qdisc 读取失败"; return 1; }
    class_text=$(tc class show dev "$iface" 2>/dev/null) || { die "$iface 的 MQ Class 读取失败"; return 1; }
    driver=$(mq_driver "$iface")
    view=$(mq_class_rows_validate live "$inventory" "[x] $iface（驱动 $driver）MQ" <<< "$qdisc_text"$'\n'"$class_text") || return 1
    qdisc_filter_guard "$iface" "$qdisc_text" "$class_text" || return 1
    after=$(mq_capture_identity "$iface") || return 1
    [[ "$before" == "$after" ]] || { die "$iface 的 MQ 快照采集期间网卡身份、TX 队列或容量发生变化"; return 1; }
    if [[ -n "${2:-}" ]]; then
        if [[ "${3:-}" == native ]]; then
            printf '%s\n' "$qdisc_text" > "$2/qdisc.txt" &&
                printf '%s\n' "$class_text" > "$2/class.txt" &&
                printf '%s\n' "$inventory" > "$2/mq-topology.tsv" || return 1
        else
            printf '%s\n' "$inventory" "$qdisc_text" "$class_text" >> "$2" || return 1
        fi
    fi
    printf '%s\n' "$view"
}

mq_driver() {
    local driver
    driver=$(detect_driver "$1") || driver=unknown
    [[ "$driver" != virtual && -n "$driver" ]] || driver=unknown
    printf '%s\n' "$driver"
}

mq_view_summary() {
    local active classes iface cap
    IFS=$'\t' read -r _ active classes iface _ cap <<< "$1"
    printf '%s（驱动 %s）MQ 拓扑检查通过，活动 TX %s，可见子队列 %s，MQ Class %s，非活动 Class %s，分配容量 %s\n' \
        "$iface" "$(mq_driver "$iface")" "$active" "$active" "$classes" "$((classes-active))" "$cap"
}

mq_qdisc_snapshot_matches() {
    local iface="$1" saved="$2" live="${3:-}" root count classes
    if [[ -z "$live" ]]; then live=$(mq_live_view "$iface") || return 1; fi
    IFS=$'\t' read -r root count classes _ <<< "$saved"
    [[ "$live" == "$root"$'\t'"$count"$'\t'"$classes"$'\t'* && "${live#*$'\n'}" == "${saved#*$'\n'}" ]] || return 1
    mq_view_preflight "$iface" "$saved"
}

restore_mq_qdisc_snapshot_replay() {
    local iface="$1" root_handle="$2" rows="$3"
    local parent kind args_string handle current_handle
    local -a args=()
    if [[ "$root_handle" == 0: ]]; then
        # An existing implicit mq 0: cannot itself be deleted. Only after
        # validation, move to an explicit root for the kernel recreation.
        current_handle=$(root_qdisc_handle "$iface") && qdisc_handle_valid "$current_handle" || return 1
        if [[ "$current_handle" == 0: ]]; then
            tc qdisc replace dev "$iface" root fq || return 1
        fi
        tc qdisc del dev "$iface" root >/dev/null 2>&1 || return 1
    else
        replace_root_qdisc_snapshot "$iface" mq "$root_handle" >/dev/null 2>&1 || return 1
    fi
    [[ "$(root_qdisc_kind "$iface")" == mq && "$(root_qdisc_handle "$iface")" == "$root_handle" ]] || return 1
    while IFS=$'\t' read -r parent kind handle args_string; do
        [[ "$handle" != 0: ]] || continue
        args=(); [[ -z "$args_string" ]] || read -r -a args <<< "$args_string"
        replace_child_qdisc_snapshot "$iface" "$parent" "$kind" "$handle" "${args[@]}" >/dev/null 2>&1 || return 1
    done <<< "$rows"
}

restore_mq_qdisc_snapshot() {
    local iface="$1" file="$2" class_file="${3:-$2}" saved root_handle rows zero_kind current live
    local rc=0
    saved=$(mq_snapshot_view "$file" "$class_file") || return 1
    mq_view_preflight "$iface" "$saved" || return 1
    current=$(root_qdisc_kind "$iface") || return 1
    if [[ "$current" == mq ]]; then
        live=$(mq_live_view "$iface") || return 1
        if mq_qdisc_snapshot_matches "$iface" "$saved" "$live"; then return 0; fi
    elif [[ "$current" == htb && "$TC_BUILDING_HTB" == "$iface" ]]; then
        # Only the root just created by this apply may lack its class/FQ leaf.
        # A concurrent extra class, custom leaf or filter still blocks rollback.
        partial_htb_guard "$iface" || return 1
    else
        qdisc_guard "$iface" || return 1
    fi
    mq_view_preflight "$iface" "$saved" || return 1
    root_handle="${saved%%$'\t'*}"; rows="${saved#*$'\n'}"
    zero_kind=$(mq_zero_handle_default_kind_from_rows "$rows") || return 1
    local original_default="" actual_default
    if [[ -n "$zero_kind" ]]; then
        original_default=$(sysctl -n net.core.default_qdisc 2>/dev/null) || return 1
        qdisc_default_transaction_begin "$zero_kind" || return 1
    fi
    restore_mq_qdisc_snapshot_replay "$iface" "$root_handle" "$rows" || rc=$?
    if (( rc == 0 )); then mq_qdisc_snapshot_matches "$iface" "$saved" || rc=1; fi
    if [[ -n "$zero_kind" ]]; then
        qdisc_default_transaction_restore || rc=1
        actual_default=$(sysctl -n net.core.default_qdisc 2>/dev/null) || rc=1
        [[ "$actual_default" == "$original_default" ]] || rc=1
    fi
    (( rc == 0 )) || return 1
    mq_qdisc_snapshot_matches "$iface" "$saved"
}

mq_child_rows_validate() {
    local rows="$1"
    [[ -n "$rows" ]] || return 1
    awk -F'\t' '
        NF < 3 {bad=1; next}
        $1 !~ /^([[:xdigit:]]+)?:[[:xdigit:]]+$/ {bad=1}
        $2!="fq" && $2!="fq_codel" && $2!="pfifo_fast" && $2!="pfifo" && $2!="bfifo" && $2!="noqueue" {bad=1}
        $3 !~ /^[[:xdigit:]]+:$/ {bad=1}
        seen_parent[$1]++ > 0 {bad=1}
        $3!="0:" && seen_handle[$3]++ > 0 {bad=1}
        END {exit bad || NR==0}
    ' <<< "$rows" || return 1
    mq_zero_handle_default_kind_from_rows "$rows" >/dev/null
}

qdisc_tree_selectors_from_stream() {
    awk '
        function major(s) {sub(/:.*/, "", s); sub(/^0+/, "", s); return tolower(s)}
        {
            lines[NR]=$0
            if($1=="qdisc" && $0~/ root([[:space:]]|$)/) {
                roots++
                if($3 ~ /^[[:xdigit:]]+:$/) root_handle=$3
            }
        }
        END {
            if(roots!=1 || root_handle=="") {print "!invalid-root"; exit}
            root_major=root_handle; sub(/:$/, "", root_major)
            print root_handle
            for(n=1;n<=NR;n++) {
                $0=lines[n]
                if($1=="qdisc" && $0!~/ root([[:space:]]|$)/) {
                    parent=""; for(i=1;i<=NF;i++) if($i=="parent") {parent=$(i+1); break}
                    parent_major=parent; sub(/:.*/, "", parent_major)
                    if(parent_major=="ffff") continue
                    if(parent !~ /^([[:xdigit:]]+)?:[[:xdigit:]]+$/ || $3 !~ /^[[:xdigit:]]+:$/) {
                        print "!invalid-qdisc"; continue
                    }
                    if(parent_major!="" && major(parent_major)!=major(root_major)) {
                        print "!foreign-qdisc"; continue
                    }
                    if(parent_major=="" && major(root_major)!="") parent=root_major parent
                    print parent; print $3
                } else if($1=="class") {
                    classid=$3; class_major=classid; sub(/:.*/, "", class_major)
                    if(class_major=="ffff") continue
                    if(classid !~ /^([[:xdigit:]]+)?:[[:xdigit:]]+$/) {
                        print "!invalid-class"; continue
                    }
                    if(class_major!="" && major(class_major)!=major(root_major)) {
                        print "!foreign-class"; continue
                    }
                    if(class_major=="" && major(root_major)!="") classid=root_major classid
                    print classid
                }
            }
        }
    '
}

qdisc_tree_filters_absent() {
    local iface="$1" qdisc_text class_text selectors selector output
    local -A seen=()
    if (( $# == 3 )); then
        qdisc_text="$2"; class_text="$3"
    else
        qdisc_text=$(tc qdisc show dev "$iface" 2>/dev/null) || return 2
        class_text=$(tc class show dev "$iface" 2>/dev/null) || return 2
    fi
    selectors=$(printf '%s\n%s\n' "$qdisc_text" "$class_text" | qdisc_tree_selectors_from_stream) || return 2
    [[ -n "$selectors" ]] || return 2
    while IFS= read -r selector; do
        [[ -n "$selector" && "$selector" != !* ]] || return 2
        seen["$selector"]=1
    done <<< "$selectors"
    for selector in "${!seen[@]}"; do
        output=$(tc filter show dev "$iface" parent "$selector" 2>/dev/null) || return 2
        [[ -z "$output" ]] || return 1
    done
    return 0
}

qdisc_filter_guard() {
    local iface="$1" rc=0
    qdisc_tree_filters_absent "$@" || rc=$?
    case "$rc" in
        0) return 0 ;;
        1)
            declare -F failure_set >/dev/null && failure_set TC_OWNERSHIP tc-ownership-conflict "external root/class/leaf filter on $iface" || true
            die "拒绝覆盖带外部 tc filter 的 root qdisc 树（$iface）；请先自行移除 filter"
            ;;
        *)
            declare -F failure_set >/dev/null && failure_set TC_OWNERSHIP tc-ownership-conflict "filter audit unavailable on $iface" || true
            die "无法完整审计 $iface 的 root qdisc filter；拒绝修改"
            ;;
    esac
}

managed_htb_topology_from_stream() {
    awk '
        $1=="qdisc" && $0~/ root([[:space:]]|$)/ {
            roots++
            default_count=0; default_value=""
            for(i=1;i<=NF;i++) if($i=="default") {
                default_count++; default_value=tolower($(i+1))
            }
            if($2=="htb" && $3=="1:" && default_count==1 &&
               (default_value=="10" || default_value=="0x10")) expected_root++
        }
        $1=="qdisc" && $0!~/ root([[:space:]]|$)/ {
            parent=""; for(i=1;i<=NF;i++) if($i=="parent") {parent=$(i+1); break}
            if(parent ~ /^1:/) {
                qtree++; if($2=="fq" && $3=="10:" && parent=="1:10") expected_leaf++
            }
        }
        $1=="class" && $3 ~ /^1:/ {
            ctree++
            if($2=="htb" && $3=="1:10" && ($4=="root" || ($4=="parent" && $5=="1:"))) expected++
        }
        END {
            exit !(roots==1 && expected_root==1 && qtree==1 && expected_leaf==1 && ctree==1 && expected==1)
        }
    '
}

managed_htb_topology() {
    local iface="$1" qdisc_text class_text
    qdisc_text=$(tc qdisc show dev "$iface" 2>/dev/null) || return 1
    class_text=$(tc class show dev "$iface" 2>/dev/null) || return 1
    printf '%s\n%s\n' "$qdisc_text" "$class_text" | managed_htb_topology_from_stream
}

managed_htb() {
    local iface="$1" values rate ceil
    managed_htb_topology "$iface" && qdisc_tree_filters_absent "$iface" || return 1
    values=$(managed_rate_ceil_bps "$iface") || return 1
    IFS=$'\t' read -r rate ceil <<< "$values"
    is_uint "$rate" && is_uint "$ceil" && (( rate > 0 && rate == ceil ))
}

managed_htb_interfaces() {
    local net_root="${BBRV3_SYS_CLASS_NET_ROOT:-/sys/class/net}" path iface
    [[ -d "$net_root" ]] || return 0
    for path in "$net_root"/*; do
        [[ -e "$path" ]] || continue
        iface="${path##*/}"
        validate_interface_name "$iface" || continue
        managed_htb "$iface" && printf '%s\n' "$iface"
    done
    return 0
}

# Mutation gates must distinguish "not managed" from "could not be
# inspected". Read every visible interface once and reject the whole operation
# if any qdisc/class query is unavailable.
managed_htb_interfaces_strict() {
    local net_root="${BBRV3_SYS_CLASS_NET_ROOT:-/sys/class/net}" path iface qdisc_text class_text
    [[ -d "$net_root" && ! -L "$net_root" ]] || { die "无法枚举宿主机网卡: $net_root"; return 1; }
    for path in "$net_root"/*; do
        [[ -e "$path" || -L "$path" ]] || continue
        iface="${path##*/}"
        validate_interface_name "$iface" && [[ "$iface" != auto ]] || {
            die "网卡目录包含非法名称，不能完成全接口 qdisc 审计: $iface"
            return 1
        }
        qdisc_text=$(tc qdisc show dev "$iface" 2>/dev/null) || {
            die "无法读取 $iface 的 qdisc；不能证明不存在遗留 HTB"
            return 1
        }
        class_text=$(tc class show dev "$iface" 2>/dev/null) || {
            die "无法读取 $iface 的 class；不能证明不存在遗留 HTB"
            return 1
        }
        if grep -Eq '^qdisc htb 1: root([[:space:]]|$)|^qdisc fq 10: parent 1:10([[:space:]]|$)' <<< "$qdisc_text" ||
           grep -Eq '^class htb 1:10 (root|parent 1:)' <<< "$class_text"; then
            managed_htb "$iface" || {
                die "检测到 $iface 的项目 HTB 形态已被外部 class/qdisc/filter 扩展或损坏；拒绝继续"
                return 1
            }
            printf '%s\n' "$iface"
        fi
    done
}

shaping_interface_list_text() {
    local interfaces="$1"
    [[ -n "$interfaces" ]] && tr '\n' ' ' <<< "$interfaces" | sed -E 's/[[:space:]]+$//' || printf 'none\n'
}

load_config_for_shaping_preflight() {
    local file="${1:-$CONFIG_FILE}" line key value lineno=0
    local -A seen=()
    # Current configurations use the full strict parser. A legacy configuration
    # still has to be inspected before capture_baseline/migrate_legacy_config,
    # but this preflight must remain read-only. Parse only the three shaping
    # fields needed to prevent a cross-NIC migration; never rewrite the file here.
    if load_config "$file" 2>/dev/null; then return 0; fi
    [[ -f "$file" ]] || return 0
    if grep -Fxq 'SCHEMA_VERSION=1' "$file" && ! grep -Fxq 'SYSCTL_PROFILE=balanced-minimal' "$file"; then
        die "当前 schema 配置未通过严格校验，拒绝把损坏配置当作旧版迁移: $file"
        return 1
    fi
    check_config_permissions "$file" || return 1
    reset_config
    while IFS= read -r line || [[ -n "$line" ]]; do
        ((lineno+=1))
        line="${line%$'\r'}"
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ ! "$line" =~ ^([A-Z][A-Z0-9_]*)=([a-zA-Z0-9_.:-]+)$ ]]; then
            die "旧配置含非法格式，无法执行只读整形预检: ${file}:${lineno}"
            return 1
        fi
        key="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
        [[ -z "${seen[$key]+x}" ]] || { die "旧配置字段重复，无法安全预检: ${file}:${lineno}: $key"; return 1; }
        seen[$key]=1
        case "$key" in
            TC_ENABLED|TC_INTERFACE|TC_RATE_MBIT)
                validate_config_value "$key" "$value" || {
                    die "旧配置含非法整形字段: ${file}:${lineno}: $key"
                    return 1
                }
                printf -v "$key" '%s' "$value"
                ;;
            # These are known current/legacy data fields. They are deliberately
            # ignored here and will be handled by migrate_legacy_config inside
            # the surrounding action transaction.
            SCHEMA_VERSION|BBR_ENABLED|SYSCTL_PROFILE|ROLE|BANDWIDTH_MBIT|RTT_MS|TC_KNEE_MBIT|TC_MARGIN_PERCENT|INITCWND|INITRWND|MULTI_NIC_ENABLED|TC_BASELINE_MBIT|TC_PERCENT) ;;
            *)
                die "旧配置含未知字段，拒绝在迁移前猜测整形归属: ${file}:${lineno}: $key"
                return 1
                ;;
        esac
    done < "$file"
}

# The configuration schema owns one shaping interface. Refuse an implicit
# migration while another managed HTB remains active: otherwise a default-route
# change can leave an orphan shaper on the old NIC and commit a second one on the
# new NIC. Disabling is deliberately explicit so recovery remains deterministic.
shaping_target_preflight() {
    local target="$1" action="$2" requested="${3:-$1}" interfaces other configured
    validate_interface_name "$target" || { die "整形目标网卡非法: $target"; return 1; }
    [[ "$action" == enable || "$action" == trial || "$action" == install || "$action" == auto || "$action" == disable ]] || {
        die "未知整形操作: $action"
        return 1
    }
    load_config_for_shaping_preflight || return 1
    if (( ${MULTI_NIC_ENABLED:-0} == 1 )); then
        declare -F nic_policy_ownership_preflight >/dev/null || { die "多网卡策略模块未加载"; return 1; }
        nic_policy_ownership_preflight "$target" || return 1
        if [[ "$action" == disable ]] && ! nic_policy_exists "$target"; then
            die "网卡没有受管策略: $target"
            return 1
        fi
        return 0
    fi
    configured="$TC_INTERFACE"
    interfaces=$(managed_htb_interfaces_strict) || return 1

    if [[ "$action" == disable ]]; then
        if (( TC_ENABLED == 1 )) && [[ "$configured" == auto && "$requested" == auto ]]; then
            die "检测到旧版 TC_INTERFACE=auto；不能猜测应关闭哪张网卡。受管 HTB: $(shaping_interface_list_text "$interfaces")。请显式执行 ${0##*/} tc disable --interface DEV"
            return 1
        fi
        if (( TC_ENABLED == 1 )) && [[ "$configured" != auto && "$target" != "$configured" ]]; then
            die "配置中的整形绑定 $configured，拒绝改为关闭 $target；请先对 $configured 执行 tc disable"
            return 1
        fi
        if (( TC_ENABLED == 1 )) && [[ "$configured" == auto ]] && ! grep -Fqx -- "$target" <<< "$interfaces"; then
            die "旧版 auto 配置无法证明 $target 是原受管接口；当前受管 HTB: $(shaping_interface_list_text "$interfaces")"
            return 1
        fi
        if [[ -n "$interfaces" ]] && ! grep -Fqx -- "$target" <<< "$interfaces"; then
            die "发现的受管 HTB 位于 $(shaping_interface_list_text "$interfaces")，拒绝把关闭操作应用到 $target"
            return 1
        fi
        return 0
    fi

    while IFS= read -r other; do
        [[ -n "$other" ]] || continue
        if [[ "$other" != "$target" ]]; then
            die "检测到另一张网卡 $other 上仍有受管 HTB；当前版本只允许一个持久化整形接口。请先执行 ${0##*/} tc disable --interface $other"
            return 1
        fi
    done <<< "$interfaces"

    if (( TC_ENABLED == 1 )); then
        if [[ "$configured" == auto ]]; then
            die "检测到旧版 TC_INTERFACE=auto，拒绝把旧速率隐式迁移到 $target。受管 HTB: $(shaping_interface_list_text "$interfaces")；请先显式关闭旧接口整形"
            return 1
        fi
        if [[ "$configured" != "$target" ]]; then
            die "现有整形绑定 $configured，当前目标为 $target；请先执行 ${0##*/} tc disable --interface $configured"
            return 1
        fi
    fi
}

managed_fq_leaf() {
    local text
    text=$(tc qdisc show dev "$1" 2>/dev/null) || return 1
    grep -Eq '^qdisc fq 10: parent 1:10([[:space:]]|$)' <<< "$text"
}

managed_rate_ceil_bps_from_stream() {
    awk '
        function to_bps(token, factor) {
            if(token ~ /^[0-9]+([.][0-9]+)?Tbit$/) {sub(/Tbit$/, "", token); factor=1000000000000}
            else if(token ~ /^[0-9]+([.][0-9]+)?Gbit$/) {sub(/Gbit$/, "", token); factor=1000000000}
            else if(token ~ /^[0-9]+([.][0-9]+)?Mbit$/) {sub(/Mbit$/, "", token); factor=1000000}
            else if(token ~ /^[0-9]+([.][0-9]+)?Kbit$/) {sub(/Kbit$/, "", token); factor=1000}
            else if(token ~ /^[0-9]+([.][0-9]+)?bit$/) {sub(/bit$/, "", token); factor=1}
            else return -1
            return token*factor
        }
        $1=="class" && $2=="htb" && $3=="1:10" {
            for(i=1;i<=NF;i++) {
                if($i=="rate") rate_token=$(i+1)
                if($i=="ceil") ceil_token=$(i+1)
            }
        }
        END {
            rate=to_bps(rate_token); ceil=to_bps(ceil_token)
            if(rate<0 || ceil<0) exit 1
            printf "%.0f\t%.0f\n", rate, ceil
        }
    '
}

rate_bps_to_mbit_text() {
    is_uint "${1:-}" || return 1
    awk -v b="$1" 'BEGIN {
        value=b/1000000
        if(value==int(value)) {printf "%.0f\n", value; exit}
        text=sprintf("%.6f", value)
        sub(/0+$/, "", text); sub(/[.]$/, "", text)
        print text
    }'
}

managed_rate_ceil_mbit_from_stream() {
    local values rate_bps ceil_bps rate_mbit ceil_mbit
    values=$(managed_rate_ceil_bps_from_stream) || return 1
    IFS=$'\t' read -r rate_bps ceil_bps <<< "$values"
    rate_mbit=$(rate_bps_to_mbit_text "$rate_bps") || return 1
    ceil_mbit=$(rate_bps_to_mbit_text "$ceil_bps") || return 1
    printf '%s\t%s\n' "$rate_mbit" "$ceil_mbit"
}

managed_rate_mbit_from_stream() {
    local values
    values=$(managed_rate_ceil_mbit_from_stream) || return 1
    printf '%s\n' "${values%%$'\t'*}"
}

managed_rate_ceil_mbit() {
    local iface="$1" text
    text=$(tc class show dev "$iface" 2>/dev/null) || return 1
    managed_rate_ceil_mbit_from_stream <<< "$text"
}

managed_rate_ceil_bps() {
    local iface="$1" text
    text=$(tc class show dev "$iface" 2>/dev/null) || return 1
    managed_rate_ceil_bps_from_stream <<< "$text"
}

managed_rate_bps() {
    local values
    values=$(managed_rate_ceil_bps "$1") || return 1
    printf '%s\n' "${values%%$'\t'*}"
}

managed_rate_mbit() {
    local iface="$1" text
    text=$(tc class show dev "$iface" 2>/dev/null) || return 1
    managed_rate_mbit_from_stream <<< "$text"
}

session_owned_htb() {
    local iface="$1" rate
    [[ -n "$TC_SESSION_HTB_IFACE" && "$TC_SESSION_HTB_IFACE" == "$iface" ]] || return 1
    managed_htb "$iface" || return 1
    rate=$(managed_rate_bps "$iface") || return 1
    is_uint "$rate" && (( rate > 0 ))
}

managed_htb_diagnostic() {
    local iface="$1" qdisc_text class_text root=no class=no leaf=no rate
    qdisc_text=$(tc qdisc show dev "$iface" 2>/dev/null || true)
    class_text=$(tc class show dev "$iface" 2>/dev/null || true)
    grep -Eq '^qdisc htb 1: root([[:space:]]|$)' <<< "$qdisc_text" && root=yes
    grep -Eq '^class htb 1:10 (root|parent 1:)' <<< "$class_text" && class=yes
    grep -Eq '^qdisc fq 10: parent 1:10([[:space:]]|$)' <<< "$qdisc_text" && leaf=yes
    rate=$(managed_rate_mbit "$iface") || rate=""
    rate="${rate:--}"
    printf 'root-1=%s class-1:10=%s fq-10=%s rate=%sMbit' "$root" "$class" "$leaf" "$rate"
}

tc_ownership_conflict_report() {
    local iface="$1" section output qdisc_text class_text selectors selector
    for section in qdisc class; do
        output=$(tc "$section" show dev "$iface" 2>&1 || printf '[unavailable]')
        log ERR "$iface $section state:"
        printf '%s\n' "$output" >&2
    done
    qdisc_text=$(tc qdisc show dev "$iface" 2>/dev/null || true)
    class_text=$(tc class show dev "$iface" 2>/dev/null || true)
    selectors=$(printf '%s\n%s\n' "$qdisc_text" "$class_text" | qdisc_tree_selectors_from_stream 2>/dev/null || true)
    log ERR "$iface root-tree filter state:"
    while IFS= read -r selector; do
        [[ -n "$selector" && "$selector" != !* ]] || continue
        output=$(tc filter show dev "$iface" parent "$selector" 2>&1 || printf '[unavailable]')
        printf 'parent %s:\n%s\n' "$selector" "${output:-[none]}" >&2
    done <<< "$selectors"
}

MQ_LAST_SUMMARY=""

qdisc_guard() {
    local iface="$1" kind detail qdisc_text class_text view summary
    kind=$(root_qdisc_kind "$iface") || { die "无法读取 $iface 的 root qdisc"; return 1; }
    if [[ "$kind" == mq ]]; then
        view=$(mq_live_view "$iface") || return 1
        summary=$(mq_view_summary "$view") || return 1
        if [[ "$summary" != "$MQ_LAST_SUMMARY" ]]; then log INFO "$summary"; MQ_LAST_SUMMARY="$summary"; fi
        return 0
    fi
    qdisc_filter_guard "$iface" || return 1
    if managed_htb "$iface" || session_owned_htb "$iface"; then return 0; fi
    case "$kind" in
        ""|fq|fq_codel|noqueue|pfifo_fast) return 0 ;;
        htb)
            detail=$(managed_htb_diagnostic "$iface")
            declare -F failure_set >/dev/null && failure_set TC_OWNERSHIP tc-ownership-conflict "root htb; $detail" || true
            tc_ownership_conflict_report "$iface"
            die "拒绝覆盖未管理的 root qdisc 'htb'（$iface；$detail）"
            return 1
            ;;
        *)
            qdisc_text=$(tc qdisc show dev "$iface" 2>/dev/null || true)
            class_text=$(tc class show dev "$iface" 2>/dev/null || true)
            declare -F failure_set >/dev/null && failure_set TC_OWNERSHIP tc-ownership-conflict "root=$kind; qdisc=${qdisc_text//$'\n'/ }; classes=${class_text//$'\n'/ }" || true
            tc_ownership_conflict_report "$iface"
            die "拒绝覆盖未管理的 root qdisc '$kind'（$iface）；请先自行恢复或删除"
            return 1
            ;;
    esac
}

action_qdisc_snapshot() {
    local iface="$1" file="$2" kind rate="" replay_args_string=""
    kind=$(root_qdisc_kind "$iface") || return 1
    if [[ "$kind" == mq ]]; then
        printf 'KIND\tmq\nRATE\t\nARGS\t\n' > "$file" || return 1
        mq_live_view "$iface" "$file" >/dev/null || return 1
        action_qdisc_snapshot_validate "$file" || return 1
        return 0
    fi
    qdisc_filter_guard "$iface" || return 1
    if managed_htb "$iface" || session_owned_htb "$iface"; then
        kind="managed-htb"
        rate=$(managed_rate_mbit "$iface") || return 1
    fi
    case "$kind" in managed-htb|fq|fq_codel|noqueue|pfifo_fast) ;; *) return 1 ;; esac
    [[ "$kind" == fq || "$kind" == fq_codel || "$kind" == pfifo_fast ]] && replay_args_string=$(root_qdisc_replay_args "$iface")
    printf 'KIND\t%s\nRATE\t%s\nARGS\t%s\n' "$kind" "$rate" "$replay_args_string" > "$file" || return 1
    tc qdisc show dev "$iface" >> "$file" 2>/dev/null || return 1
    tc class show dev "$iface" >> "$file" 2>/dev/null || return 1
    action_qdisc_snapshot_validate "$file"
}

snapshot_field() { awk -F'\t' -v key="$2" '$1==key {print $2; exit}' "$1"; }

action_qdisc_snapshot_validate() {
    local file="$1" kind rate args extra root_count root_kind handle raw_args raw_rate
    local -a snapshot_header=()
    [[ -f "$file" && ! -L "$file" ]] || return 1
    mapfile -t snapshot_header < <(head -n 3 "$file") || return 1
    (( ${#snapshot_header[@]} == 3 )) || return 1
    [[ "${snapshot_header[0]}" == KIND$'\t'* && "${snapshot_header[0]#*$'\t'}" != *$'\t'* ]] || return 1
    [[ "${snapshot_header[1]}" == RATE$'\t'* && "${snapshot_header[1]#*$'\t'}" != *$'\t'* ]] || return 1
    [[ "${snapshot_header[2]}" == ARGS$'\t'* && "${snapshot_header[2]#*$'\t'}" != *$'\t'* ]] || return 1
    kind="${snapshot_header[0]#*$'\t'}"; rate="${snapshot_header[1]#*$'\t'}"; args="${snapshot_header[2]#*$'\t'}"
    root_count=$(awk '$1=="qdisc" && $0~/ root([[:space:]]|$)/ {count++} END {print count+0}' "$file") || return 1
    root_kind=$(awk '$1=="qdisc" && $0~/ root([[:space:]]|$)/ {print $2; exit}' "$file")
    case "$kind" in
        managed-htb)
            is_uint "$rate" && (( rate > 0 && rate <= 1000000 )) && [[ -z "$args" ]] || return 1
            managed_htb_topology_from_stream < "$file" || return 1
            raw_rate=$(managed_rate_mbit_from_stream < "$file") || return 1
            [[ "$raw_rate" == "$rate" ]] || return 1
            ;;
        fq|fq_codel|pfifo_fast)
            [[ -z "$rate" ]] || return 1
            (( root_count == 1 )) && [[ "$root_kind" == "$kind" ]] || return 1
            handle=$(root_qdisc_handle_from_stream < "$file")
            qdisc_handle_valid "$handle" || return 1
            raw_args=$(qdisc_replay_args_from_stream < "$file") || return 1
            [[ "$raw_args" == "$args" ]] || return 1
            ;;
        mq)
            [[ -z "$rate" && -z "$args" ]] || return 1
            (( root_count == 1 )) && [[ "$root_kind" == mq ]] || return 1
            mq_snapshot_view "$file" >/dev/null || return 1
            ;;
        noqueue)
            [[ -z "$rate" && -z "$args" ]] || return 1
            (( root_count == 1 )) && [[ "$root_kind" == noqueue ]] || return 1
            handle=$(root_qdisc_handle_from_stream < "$file")
            qdisc_handle_valid "$handle" || return 1
            ;;
        "")
            [[ -z "$rate" && -z "$args" ]] && (( root_count == 0 )) || return 1
            ;;
        *) return 1 ;;
    esac
    extra=$(awk -F'\t' '$1=="KIND" || $1=="RATE" || $1=="ARGS" {count++} END {print count+0}' "$file") || return 1
    (( extra == 3 ))
}

restore_action_qdisc() {
    local iface="$1" file="$2" kind rate args_string handle
    action_qdisc_snapshot_validate "$file" || { die "qdisc 操作快照格式非法: $file"; return 1; }
    qdisc_filter_guard "$iface" || return 1
    kind=$(snapshot_field "$file" KIND)
    rate=$(snapshot_field "$file" RATE)
    args_string=$(snapshot_field "$file" ARGS)
    handle=$(root_qdisc_handle_from_stream < "$file")
    case "$kind" in
        managed-htb) _apply_shaping_raw "$iface" "$rate" ;;
        fq|fq_codel|pfifo_fast)
            if restore_classless_root_snapshot "$iface" "$kind" "$handle" "$args_string"; then
                if [[ "$TC_SESSION_HTB_IFACE" == "$iface" ]]; then TC_SESSION_HTB_IFACE=""; fi
            else return 1
            fi
            ;;
        mq)
            restore_mq_qdisc_snapshot "$iface" "$file" || return 1
            if [[ "$TC_SESSION_HTB_IFACE" == "$iface" ]]; then TC_SESSION_HTB_IFACE=""; fi
            ;;
        ""|noqueue)
            tc qdisc del dev "$iface" root >/dev/null 2>&1 || true
            if [[ "$kind" == noqueue ]]; then
                root_qdisc_snapshot_matches "$iface" noqueue "$handle" "" || return 1
            else
                [[ -z "$(root_qdisc_kind "$iface")" ]] || return 1
            fi
            if [[ "$TC_SESSION_HTB_IFACE" == "$iface" ]]; then TC_SESSION_HTB_IFACE=""; fi
            ;;
        *) die "无法安全恢复 qdisc 类型: $kind" ;;
    esac
}

restore_qdisc_text_snapshot() {
    local iface="$1" file="$2" kind args_string handle class_file
    kind=$(awk '$1=="qdisc" && $0~/ root([[:space:]]|$)/ {print $2; exit}' "$file" 2>/dev/null)
    qdisc_filter_guard "$iface" || return 1
    handle=$(root_qdisc_handle_from_stream < "$file")
    args_string=$(qdisc_replay_args_from_stream < "$file")
    case "$kind" in
        fq|fq_codel|pfifo_fast) restore_classless_root_snapshot "$iface" "$kind" "$handle" "$args_string" ;;
        mq)
            class_file="$(dirname "$file")/class.txt"
            restore_mq_qdisc_snapshot "$iface" "$file" "$class_file"
            ;;
        ""|noqueue)
            tc qdisc del dev "$iface" root 2>/dev/null || true
            if [[ "$kind" == noqueue ]]; then
                root_qdisc_snapshot_matches "$iface" noqueue "$handle" ""
            else
                [[ -z "$(root_qdisc_kind "$iface")" ]]
            fi
            ;;
        *) return 2 ;;
    esac
}

detect_kernel_hz() {
    local file value
    for file in "/boot/config-$(uname -r)" /proc/config; do
        [[ -r "$file" ]] || continue
        value=$(awk -F= '$1=="CONFIG_HZ" {print $2; exit}' "$file" 2>/dev/null || true)
        if is_uint "${value:-}" && (( value >= 100 && value <= 2000 )); then printf '%s\n' "$value"; return 0; fi
    done
    if [[ -r /proc/config.gz ]] && command_exists zcat; then
        value=$(zcat /proc/config.gz 2>/dev/null | awk -F= '$1=="CONFIG_HZ" {print $2; exit}' || true)
        if is_uint "${value:-}" && (( value >= 100 && value <= 2000 )); then printf '%s\n' "$value"; return 0; fi
    fi
    # Debian/Ubuntu generic cloud kernels commonly use 250 Hz. USER_HZ from
    # getconf CLK_TCK is deliberately not used because it is a different clock.
    printf '250\n'
}

calc_htb_burst() {
    local rate="$1" hz mtu="$2" bytes
    hz=$(detect_kernel_hz)
    bytes=$(( (rate * 1000000 + 8 * hz - 1) / (8 * hz) ))
    (( bytes < 32768 )) && bytes=32768
    (( bytes < mtu * 10 )) && bytes=$((mtu * 10))
    (( bytes > HTB_BURST_CAP )) && bytes=$HTB_BURST_CAP
    printf '%s\n' "$bytes"
}

calc_htb_quantum() {
    local mtu="$1" quantum
    quantum=$((mtu * 10))
    (( quantum > 60000 )) && quantum=60000
    printf '%s\n' "$quantum"
}

verify_shaping() {
    local iface="$1" expected_rate="${2:-}" values actual_rate actual_ceil expected_bps display_values display_rate display_ceil
    managed_htb "$iface" || { die "HTB -> FQ 层级验证失败: $iface"; return 1; }
    values=$(managed_rate_ceil_bps "$iface") || { die "HTB rate/ceil 无法解析: $iface"; return 1; }
    IFS=$'\t' read -r actual_rate actual_ceil <<< "$values"
    if [[ "$actual_rate" != "$actual_ceil" ]]; then
        display_values=$(managed_rate_ceil_mbit "$iface" 2>/dev/null || true)
        IFS=$'\t' read -r display_rate display_ceil <<< "$display_values"
        die "HTB rate/ceil 不一致: $iface (${display_rate:-unknown}/${display_ceil:-unknown} Mbit)"
        return 1
    fi
    if [[ -n "$expected_rate" ]]; then
        is_uint "$expected_rate" || { die "非法期望整形速率: $expected_rate"; return 1; }
        expected_bps=$((expected_rate * 1000000))
    fi
    if [[ -n "$expected_rate" && "$actual_rate" != "$expected_bps" ]]; then
        display_rate=$(rate_bps_to_mbit_text "$actual_rate" 2>/dev/null || printf 'unknown')
        die "HTB 速率漂移: $iface（当前 ${display_rate} Mbit，期望 ${expected_rate} Mbit）"
        return 1
    fi
}

partial_htb_guard() {
    local iface="$1" qdiscs classes
    qdiscs=$(tc qdisc show dev "$iface" 2>/dev/null) || return 1
    classes=$(tc class show dev "$iface" 2>/dev/null) || return 1
    qdisc_filter_guard "$iface" "$qdiscs" "$classes" || return 1
    awk '
        $1=="qdisc" && $2=="htb" && $3=="1:" && $4=="root" && / default (0x)?10( |$)/ {roots++; next}
        $1=="qdisc" && ($2=="clsact" || $2=="ingress") && $3=="ffff:" && $5=="ffff:fff1" {next}
        $1=="qdisc" && $4=="parent" && $5=="1:10" && ($3=="0:" || ($2=="fq" && $3=="10:")) {leaves++; next}
        $1=="class" && $2=="htb" && $3=="1:10" && $4=="root" {classes++; next}
        NF {bad=1}
        END {exit bad || roots!=1 || classes>1 || leaves>classes}
    ' <<< "$qdiscs"$'\n'"$classes"
}

_apply_shaping_raw() {
    local iface="$1" rate="$2" mtu burst quantum cburst hierarchy_exists=0 kind
    is_uint "$rate" && (( rate > 0 && rate <= 1000000 )) || { die "非法整形速率: $rate"; return 1; }
    qdisc_module_hint htb; qdisc_module_hint fq
    mtu=$(detect_mtu "$iface"); is_uint "$mtu" || mtu=1500
    burst=$(calc_htb_burst "$rate" "$mtu")
    quantum=$(calc_htb_quantum "$mtu")
    cburst=$((mtu * 2))
    if managed_htb "$iface" || session_owned_htb "$iface"; then
        hierarchy_exists=1
    else
        kind=$(root_qdisc_kind "$iface")
        [[ "$kind" != htb ]] || { die "拒绝修改来源不明的 HTB root（$iface）"; return 1; }
    fi
    if (( ! hierarchy_exists )); then
        tc qdisc replace dev "$iface" root handle 1: htb default 10 || return 1
        TC_BUILDING_HTB="$iface"
    fi
    tc class replace dev "$iface" parent 1: classid 1:10 htb \
        rate "${rate}mbit" ceil "${rate}mbit" burst "$burst" cburst "$cburst" quantum "$quantum" || return 1
    if ! managed_fq_leaf "$iface"; then
        tc qdisc replace dev "$iface" parent 1:10 handle 10: fq || return 1
    fi
    verify_shaping "$iface" "$rate" || return 1
    TC_SESSION_HTB_IFACE="$iface"
    TC_BUILDING_HTB=""
}

apply_shaping() {
    local iface="$1" rate="$2" snapshot rollback_rc=0 TC_BUILDING_HTB=""
    tc_dependencies || return 1; qdisc_guard "$iface" || return 1
    snapshot=$(mktemp) || return 1
    action_qdisc_snapshot "$iface" "$snapshot" || { rm -f -- "$snapshot"; return 1; }
    if ! _apply_shaping_raw "$iface" "$rate"; then
        log ERR "应用 ${rate} Mbit 整形失败，正在恢复操作前 qdisc"
        restore_action_qdisc "$iface" "$snapshot" || rollback_rc=$?
        if (( rollback_rc == 0 )); then
            rm -f -- "$snapshot"
        else
            log ERR "整形失败且 qdisc 回滚不完整；快照保留在 $snapshot，请人工检查"
        fi
        return 1
    fi
    rm -f -- "$snapshot"
}

apply_fq() {
    local iface="$1" snapshot rollback_rc=0
    tc_dependencies || return 1; qdisc_guard "$iface" || return 1; qdisc_module_hint fq
    snapshot=$(mktemp) || return 1
    action_qdisc_snapshot "$iface" "$snapshot" || { rm -f -- "$snapshot"; return 1; }
    if ! tc qdisc replace dev "$iface" root fq || [[ "$(root_qdisc_kind "$iface")" != fq ]]; then
        restore_action_qdisc "$iface" "$snapshot" || rollback_rc=$?
        if (( rollback_rc == 0 )); then
            rm -f -- "$snapshot"
            die "root FQ 应用失败，已恢复操作前 qdisc"
        else
            die "root FQ 应用失败且 qdisc 回滚不完整；快照保留在 $snapshot，请人工检查"
        fi
        return 1
    fi
    [[ "$TC_SESSION_HTB_IFACE" == "$iface" ]] && TC_SESSION_HTB_IFACE=""
    rm -f -- "$snapshot"
}

tc_trial_transaction_begin() {
    local iface="$1" snapshot
    [[ -z "$TC_TRIAL_IFACE" && -z "$TC_TRIAL_SNAPSHOT" ]] || {
        die "已有未提交的临时 TC 操作"
        return 1
    }
    snapshot=$(mktemp) || return 1
    if ! action_qdisc_snapshot "$iface" "$snapshot"; then
        rm -f -- "$snapshot"
        return 1
    fi
    chmod 0600 "$snapshot" 2>/dev/null || true
    TC_TRIAL_IFACE="$iface"
    TC_TRIAL_SNAPSHOT="$snapshot"
}

tc_trial_transaction_commit() {
    local snapshot="$TC_TRIAL_SNAPSHOT"
    TC_TRIAL_IFACE=""
    TC_TRIAL_SNAPSHOT=""
    [[ -z "$snapshot" ]] || rm -f -- "$snapshot"
}

tc_trial_transaction_rollback() {
    local iface="$TC_TRIAL_IFACE" snapshot="$TC_TRIAL_SNAPSHOT" rc=0
    [[ -n "$iface" && -n "$snapshot" && -f "$snapshot" ]] || {
        TC_TRIAL_IFACE=""; TC_TRIAL_SNAPSHOT=""
        return 0
    }
    restore_action_qdisc "$iface" "$snapshot" || rc=1
    if (( rc == 0 )); then
        rm -f -- "$snapshot"
        TC_TRIAL_IFACE=""
        TC_TRIAL_SNAPSHOT=""
    else
        log ERR "临时 TC 回滚失败；qdisc 快照保留在 $snapshot"
    fi
    return "$rc"
}

tc_trial() {
    require_root || return 1; require_host_network_control || return 1; acquire_lock || return 1; tc_dependencies || return 1
    local rate="$1" requested="${2:-auto}" iface rc=0 rollback_rc=0
    is_uint "$rate" && (( rate > 0 && rate <= 1000000 )) || { die "非法整形速率: $rate"; return 1; }
    iface=$(detect_interface "$requested") || return 1
    [[ "$requested" != auto ]] || auto_tune_route_guard "$iface" "" || return 1
    shaping_target_preflight "$iface" trial "$requested" || return 1
    BANDWIDTH_MBIT="$rate"; network_tuning_preflight "$iface" 1 || return 1
    capture_baseline "$iface" || return 1
    tc_trial_transaction_begin "$iface" || return 1
    if apply_shaping "$iface" "$rate"; then
        tc_trial_transaction_commit || return 1
    else
        rc=$?
        tc_trial_transaction_rollback || rollback_rc=$?
        (( rollback_rc == 0 )) || return "$rollback_rc"
        return "$rc"
    fi
    log OK "临时整形已生效: $iface ${rate} Mbit（未写配置，重启后失效）"
}

tc_enable() {
    local rate="$1" requested="${2:-auto}" knee="${3:-0}" margin="${4:-3}" iface profile role bandwidth rtt
    is_uint "$rate" && (( rate > 0 && rate <= 1000000 )) || { die "非法整形速率: $rate"; return 1; }
    is_uint "$knee" && (( knee <= 1000000 )) || { die "非法拐点速率: $knee"; return 1; }
    is_uint "$margin" && (( margin <= 25 )) || { die "非法退让比例: $margin"; return 1; }
    (( knee == 0 || knee >= rate )) || { die "拐点速率不能低于最终整形速率"; return 1; }
    iface=$(detect_interface "$requested") || return 1
    [[ "$requested" != auto ]] || auto_tune_route_guard "$iface" "" || return 1
    load_config || return 1
    profile="$SYSCTL_PROFILE"; role="$ROLE"; bandwidth="$BANDWIDTH_MBIT"; rtt="$RTT_MS"
    if (( MULTI_NIC_ENABLED == 1 )); then
        # The global model may belong to a completely different, higher-BDP
        # interface.  A qdisc-only compatibility command must never copy that
        # aggregate metadata into a newly managed NIC.
        profile=balanced; role=mixed; bandwidth=0; rtt=0
        if nic_policy_exists "$iface"; then
            nic_policy_load_file "$(nic_policy_path "$iface")" || return 1
            profile="$NIC_POLICY_PROFILE"; role="$NIC_POLICY_ROLE"; bandwidth="$NIC_POLICY_BANDWIDTH_MBIT"; rtt="$NIC_POLICY_RTT_MS"
        fi
    fi
    if [[ "$profile" == balanced ]] && (( bandwidth == 0 )); then rtt=0; fi
    nic_manage "$iface" shape "$rate" "$knee" "$margin" "$profile" "$role" "$bandwidth" "$rtt"
}

tc_disable() {
    local requested="${1:-auto}" iface interfaces count profile role bandwidth rtt margin=3
    load_config || return 1
    if (( MULTI_NIC_ENABLED == 1 )) && [[ "$requested" == auto ]]; then
        interfaces=""
        while IFS= read -r iface; do
            [[ -n "$iface" ]] || continue
            nic_policy_load_file "$(nic_policy_path "$iface")" || return 1
            [[ "$NIC_POLICY_MODE" == shape ]] && interfaces+="${interfaces:+$'\n'}$iface"
        done < <(nic_policy_interface_list)
        count=$(grep -c . <<< "$interfaces" || true)
        (( count == 1 )) || { die "多网卡模式下 tc disable 必须显式指定 --interface（当前整形接口: $(shaping_interface_list_text "$interfaces")）"; return 1; }
        requested="$interfaces"
    fi
    if (( TC_ENABLED == 1 )) && [[ "$TC_INTERFACE" == auto && "$requested" == auto ]]; then
        interfaces=$(managed_htb_interfaces)
        count=$(grep -c . <<< "$interfaces" || true)
        die "检测到旧版 TC_INTERFACE=auto；拒绝根据当前默认路由猜测旧整形接口。发现 ${count} 个受管 HTB: $(shaping_interface_list_text "$interfaces")。请显式指定 --interface DEV"
        return 1
    fi
    [[ "$requested" == auto && "$TC_INTERFACE" != auto ]] && requested="$TC_INTERFACE"
    iface=$(detect_interface "$requested") || return 1
    profile="$SYSCTL_PROFILE"; role="$ROLE"; bandwidth="$BANDWIDTH_MBIT"; rtt="$RTT_MS"
    if (( MULTI_NIC_ENABLED == 1 )); then
        nic_policy_exists "$iface" || { die "网卡没有受管策略: $iface"; return 1; }
        nic_policy_load_file "$(nic_policy_path "$iface")" || return 1
        profile="$NIC_POLICY_PROFILE"; role="$NIC_POLICY_ROLE"; bandwidth="$NIC_POLICY_BANDWIDTH_MBIT"; rtt="$NIC_POLICY_RTT_MS"; margin="$NIC_POLICY_MARGIN_PERCENT"
    fi
    if [[ "$profile" == balanced ]] && (( bandwidth == 0 )); then rtt=0; fi
    nic_manage "$iface" fq 0 0 "$margin" "$profile" "$role" "$bandwidth" "$rtt"
}

tc_status() {
    local requested="${1:-auto}" iface interfaces count
    load_config || return 1
    if (( MULTI_NIC_ENABLED == 1 )) && [[ "$requested" == auto ]]; then
        nic_inventory
        return
    fi
    if (( MULTI_NIC_ENABLED == 1 )); then
        iface=$(detect_interface "$requested") || return 1
        printf 'Interface: %s\n' "$iface"
        if nic_policy_exists "$iface"; then
            nic_policy_load_file "$(nic_policy_path "$iface")" || return 1
            printf 'Configured: mode=%s rate=%sMbit knee=%sMbit margin=%s%%\n' "$NIC_POLICY_MODE" "$NIC_POLICY_RATE_MBIT" "$NIC_POLICY_KNEE_MBIT" "$NIC_POLICY_MARGIN_PERCENT"
        else printf 'Configured: unmanaged\n'; fi
        tc -s -d qdisc show dev "$iface"
        tc -s -d class show dev "$iface"
        return
    fi
    if (( TC_ENABLED == 1 )) && [[ "$TC_INTERFACE" == auto && "$requested" == auto ]]; then
        interfaces=$(managed_htb_interfaces)
        count=$(grep -c . <<< "$interfaces" || true)
        if (( count == 1 )); then
            requested="$interfaces"
            log WARN "旧版 auto 配置未固化接口；只读状态暂按唯一受管 HTB $requested 展示"
        elif (( count > 1 )); then
            die "旧版 auto 配置对应多个受管 HTB ($(shaping_interface_list_text "$interfaces"))；请显式指定 --interface"
            return 1
        fi
    fi
    [[ "$requested" == auto && "$TC_INTERFACE" != auto ]] && requested="$TC_INTERFACE"
    iface=$(detect_interface "$requested") || return 1
    printf 'Interface: %s\n' "$iface"
    printf 'Configured: enabled=%s rate=%sMbit knee=%sMbit margin=%s%%\n' "$TC_ENABLED" "$TC_RATE_MBIT" "$TC_KNEE_MBIT" "$TC_MARGIN_PERCENT"
    tc -s -d qdisc show dev "$iface"
    tc -s -d class show dev "$iface"
}
