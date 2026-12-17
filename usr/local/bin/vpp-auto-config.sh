#!/bin/bash

LOG="/var/log/vpp/auto-config.log"
mkdir -p /var/log/vpp
exec > >(tee -a "$LOG") 2>&1

echo "FloofOS VPP auto-configuration started at $(date)"

TEMPLATE="/etc/vpp/startup.conf.template"
CONF="/etc/vpp/startup.conf"
INTERFACE_MAP="/etc/vpp/interface-map.json"
GRUB_DEFAULTS="/etc/default/grub"
NIC_DIR="/run/floofos/nic"
NIC_SPEED_DIR="/run/floofos/nic-speed"
NIC_SLOT_FILE="/etc/vpp/nic-slots"
INTERFACE_CONFIG_FILES="/etc/vpp/config/head.vpp /etc/vpp/config/vppcfg.vpp /etc/vpp/config/tail.vpp /etc/vpp/dataplane.yaml /etc/floofctl/routing.conf /etc/pathvector.yml /etc/bird/bird.conf /etc/bird/manual-floofos-ospf.conf /etc/bird/AS*.conf"
SYS_CPU="/sys/devices/system/cpu"
SYS_NODE="/sys/devices/system/node"
BUFFER_BYTES=2496
MAX_VPP_WORKERS=62
ROUTE_BUDGET=2000000
ACL_SESSION_BYTES=134

expand_list() {
    local ITEM
    for ITEM in ${1//,/ }; do
        if [[ $ITEM == *-* ]]; then
            seq "${ITEM%-*}" "${ITEM#*-}"
        else
            echo "$ITEM"
        fi
    done
}

compress_list() {
    printf '%s\n' "$@" | grep -E '^[0-9]+$' | sort -n -u | awk '
        NR == 1 { start = prev = $1; next }
        $1 == prev + 1 { prev = $1; next }
        { out = out sep (start == prev ? start : start "-" prev); sep = ","; start = prev = $1 }
        END { if (NR) print out sep (start == prev ? start : start "-" prev) }
    '
}

cpu_mask() {
    awk -v list="$1" 'BEGIN {
        n = split(list, parts, ",")
        top = 0
        for (i = 1; i <= n; i++) {
            if (split(parts[i], range, "-") == 2) { lo = range[1] + 0; hi = range[2] + 0 }
            else { lo = parts[i] + 0; hi = lo }
            for (c = lo; c <= hi; c++) { set[c] = 1; if (c > top) top = c }
        }
        for (g = int(top / 32); g >= 0; g--) {
            value = 0
            for (b = 31; b >= 0; b--) value = value * 2 + ((g * 32 + b) in set)
            printf "%08x%s", value, (g ? "," : "\n")
        }
    }'
}

min() {
    if [ "$1" -lt "$2" ]; then echo "$1"; else echo "$2"; fi
}

round_up() {
    echo $(( ($1 + $2 - 1) / $2 * $2 ))
}

pow2_floor() {
    local P=1
    while [ $((P * 2)) -le "$1" ]; do P=$((P * 2)); done
    echo "$P"
}

current_driver() {
    [ -L "$1/driver" ] && basename "$(readlink "$1/driver")"
}

nic_info() {
    sed -n "s/^$2=//p" "$NIC_DIR/$1" 2>/dev/null | head -1
}

MEM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
TOTAL_RAM=$((MEM_KB / 1024))
NOMINAL_RAM_GB=$((MEM_KB * 10 / 9 / 1048576))
PAGE_KB=$(awk '/^Hugepagesize:/ {print $2}' /proc/meminfo)
[ -n "$PAGE_KB" ] || PAGE_KB=2048
PAGE_MB=$(( (PAGE_KB + 1023) / 1024 ))
BUFFERS_PER_PAGE=$((PAGE_KB * 1024 / BUFFER_BYTES))

CPU_MODEL=$(lscpu 2>/dev/null | sed -n 's/^Model name:[[:space:]]*//p' | head -1)

IS_VM=0
if grep -qE 'hypervisor|VMware|VirtualBox|QEMU|Xen' /proc/cpuinfo 2>/dev/null || \
   dmidecode -s system-product-name 2>/dev/null | grep -qiE 'virtual|vmware|virtualbox|qemu|xen|kvm|proxmox'; then
    IS_VM=1
fi

IS_LIVE=0
grep -qw 'boot=live' /proc/cmdline 2>/dev/null && IS_LIVE=1

ONLINE_CPUS=$(echo $(expand_list "$(cat "$SYS_CPU/online" 2>/dev/null)"))
[ -n "$ONLINE_CPUS" ] || ONLINE_CPUS=$(echo $(seq 0 $(( $(nproc) - 1 ))))
BOOT_CPU=${ONLINE_CPUS%% *}

declare -A CPU_NODE NODE_MEM_MB
ALL_NODES=""
POOL_NODES=""
for NODE_DIR in "$SYS_NODE"/node[0-9]*; do
    [ -d "$NODE_DIR" ] || continue
    NODE=${NODE_DIR##*/node}
    ALL_NODES="$ALL_NODES $NODE"
    NODE_MEM_MB[$NODE]=$(awk '/MemTotal:/ {print int($4 / 1024)}' "$NODE_DIR/meminfo" 2>/dev/null)
    NODE_CPUS=$(cat "$NODE_DIR/cpulist" 2>/dev/null)
    [ -n "$NODE_CPUS" ] || continue
    for CPU in $(expand_list "$NODE_CPUS"); do
        CPU_NODE[$CPU]=$NODE
    done
    [ "${NODE_MEM_MB[$NODE]:-0}" -gt 0 ] && POOL_NODES="$POOL_NODES $NODE"
done
ALL_NODES=$(echo $(printf '%s\n' $ALL_NODES | sort -n))
POOL_NODES=$(echo $(printf '%s\n' $POOL_NODES | sort -n))
if [ -z "$POOL_NODES" ]; then
    ALL_NODES=0
    POOL_NODES=0
    NODE_MEM_MB[0]=$TOTAL_RAM
fi

NUMA_AWARE=1
[ $IS_VM -eq 1 ] && NUMA_AWARE=0
[ $(echo $POOL_NODES | wc -w) -le 1 ] && NUMA_AWARE=0

ATOM_CPUS=" $(echo $(expand_list "$(cat /sys/devices/cpu_atom/cpus 2>/dev/null)")) "
HYBRID=0
[ -n "$(cat /sys/devices/cpu_core/cpus 2>/dev/null)" ] && [ -n "${ATOM_CPUS// /}" ] && HYBRID=1

declare -A CORE_OF CORE_CPUS CORE_NODE CORE_ATOM
CORES=""
PCORE_COUNT=0
for CPU in $ONLINE_CPUS; do
    NODE=${CPU_NODE[$CPU]:-0}
    [ $NUMA_AWARE -eq 1 ] || NODE=0
    CPU_NODE[$CPU]=$NODE
    SIBLINGS=$(cat "$SYS_CPU/cpu$CPU/topology/thread_siblings_list" 2>/dev/null)
    CORE=$(expand_list "${SIBLINGS:-$CPU}" | sort -n | head -1)
    CORE_OF[$CPU]=$CORE
    if [ -z "${CORE_CPUS[$CORE]}" ]; then
        CORES="$CORES $CORE"
        CORE_CPUS[$CORE]=$CPU
        CORE_NODE[$CORE]=$NODE
        CORE_ATOM[$CORE]=0
        if [ $HYBRID -eq 1 ] && [[ $ATOM_CPUS == *" $CPU "* ]]; then
            CORE_ATOM[$CORE]=1
        else
            PCORE_COUNT=$((PCORE_COUNT + 1))
        fi
    else
        CORE_CPUS[$CORE]="${CORE_CPUS[$CORE]} $CPU"
    fi
done
BOOT_NODE=${CPU_NODE[$BOOT_CPU]}
LOGICAL_COUNT=$(echo $ONLINE_CPUS | wc -w)
CORE_COUNT=$(echo $CORES | wc -w)

echo "Hardware: ${CPU_MODEL:-unknown}"
echo "CPU: $LOGICAL_COUNT logical, $CORE_COUNT physical cores ($PCORE_COUNT performance), NUMA nodes: $POOL_NODES$([ $HYBRID -eq 1 ] && echo ', hybrid')"
echo "RAM: ${TOTAL_RAM}MB, hugepage size ${PAGE_KB}kB"
echo "Environment: $([ $IS_VM -eq 1 ] && echo 'Virtual Machine' || echo 'Bare Metal')"
echo "IOMMU: $(ls /sys/kernel/iommu_groups 2>/dev/null | grep -q . && echo active || echo 'not active')"
for NODE in $ALL_NODES; do
    echo "NUMA $NODE: CPUs $(cat "$SYS_NODE/node$NODE/cpulist" 2>/dev/null), Memory ${NODE_MEM_MB[$NODE]:-0}MB"
done

get_pci_slot() {
    local PCI="$1"
    local bus=$(echo "$PCI" | cut -d':' -f2)
    local devfn=$(echo "$PCI" | cut -d':' -f3)
    local dev=$(echo "$devfn" | cut -d'.' -f1)
    echo "$bus:$dev"
}

get_pci_function() {
    local PCI="$1"
    echo "$PCI" | cut -d'.' -f2
}

load_nic_slots() {
    [ -f "$NIC_SLOT_FILE" ] || return 0
    local SLOT CARD
    while read -r SLOT CARD; do
        [ -n "$SLOT" ] && [[ "$CARD" =~ ^[0-9]+$ ]] || continue
        SLOT_TO_CARD[$SLOT]=$CARD
        [ "$CARD" -ge "$NEXT_CARD_ID" ] && NEXT_CARD_ID=$((CARD + 1))
    done < "$NIC_SLOT_FILE"
}

save_nic_slots() {
    local SLOT
    for SLOT in "${!SLOT_TO_CARD[@]}"; do
        echo "$SLOT ${SLOT_TO_CARD[$SLOT]}"
    done | sort > "$NIC_SLOT_FILE"
}

reconcile_interface_config() {
    [ ${#NIC_VPP_NAME[@]} -gt 0 ] || return 0
    NIC_NAMES="${NIC_VPP_NAME[*]}" perl -e '
        my %current = map { /^[a-z]+-(\d+-\d+)$/ ? ($1 => $_) : () } split " ", $ENV{NIC_NAMES};
        my $name = qr/(?<![\w\/-])(?:ge|mge|xe|et)-(\d+-\d+)(?![\w\/-])/;
        for my $file (@ARGV) {
            open(my $in, "<", $file) or next;
            my @old = <$in>;
            close($in);
            my @new;
            for my $line (@old) {
                my $eol = $line =~ /\n$/ ? "\n" : "";
                chomp(my $text = $line);
                $text =~ s/^comment \{ floofos-absent: (.*) \}$/$1/;
                $text =~ s/$name/exists $current{$1} ? $current{$1} : $&/ge;
                if ($file =~ /\.vpp$/ && grep { !exists $current{$_} } $text =~ /$name/g) {
                    $text = "comment { floofos-absent: $text }";
                }
                push @new, $text . $eol;
            }
            next if join("", @new) eq join("", @old);
            my $mode = (stat($file))[2] & 07777;
            open(my $backup, ">", "$file.pre-boot") or next;
            print $backup @old;
            close($backup);
            open(my $out, ">", "$file.tmp") or next;
            print $out @new;
            close($out);
            chmod($mode, "$file.tmp");
            rename("$file.tmp", $file);
            print "Interface config updated: $file\n";
        }
    ' $INTERFACE_CONFIG_FILES
}

nic_speed_from_text() {
    lspci -vmm -s "$1" 2>/dev/null \
        | sed -n 's/^S\{0,1\}Device:[[:space:]]*//p' \
        | grep -oE '(^|[^0-9A-Za-wyz.])((800|400|200|100|56|50|40|25|20|10|5|2\.5)[ -]?G|2500)' \
        | grep -oE '[0-9.]+' \
        | awk '{
            speed = ($1 < 1000) ? $1 * 1000 : $1
            if (speed > max) max = speed
        }
        END { if (max > 0) print max }'
}

nic_speed_from_pcie() {
    local DEVICE="/sys/bus/pci/devices/$1"
    local RATE=$(sed -n 's/^\([0-9.]*\) GT\/s.*/\1/p' "$DEVICE/max_link_speed" 2>/dev/null)
    local WIDTH=$(cat "$DEVICE/max_link_width" 2>/dev/null)
    [ -n "$RATE" ] && [ -n "$WIDTH" ] || return
    awk -v rate="$RATE" -v width="$WIDTH" 'BEGIN {
        bandwidth = rate * width
        if (bandwidth >= 450) print 400000
        else if (bandwidth >= 230) print 200000
        else if (bandwidth >= 110) print 100000
    }'
}

nic_speed_class() {
    local CLASS
    for CLASS in 400000 200000 100000 50000 40000 25000 10000 2500; do
        if [ "$1" -ge "$CLASS" ]; then
            echo "$CLASS"
            return
        fi
    done
    echo 1000
}

detect_nic_speed() {
    local SPEED=""
    [ -s "$NIC_SPEED_DIR/$1" ] && SPEED=$(cat "$NIC_SPEED_DIR/$1")
    [ -z "$SPEED" ] && SPEED=$(nic_speed_from_text "$1")
    [ -z "$SPEED" ] && SPEED=$(nic_speed_from_pcie "$1")
    nic_speed_class "${SPEED:-1000}"
}

nic_speed_prefix() {
    if [ "$1" -ge 25000 ]; then
        echo "et"
    elif [ "$1" -ge 10000 ]; then
        echo "xe"
    elif [ "$1" -ge 2500 ]; then
        echo "mge"
    else
        echo "ge"
    fi
}

unsupported_driver() {
    case "$1" in
        tg3|bnx2x|sfc|sfc_siena|be2net|qlcnic|netxen_nic) return 0 ;;
    esac
    return 1
}

nic_driver() {
    local DEV="/sys/bus/pci/devices/$1"
    local DRIVER=$(nic_info "$1" driver)
    [ -n "$DRIVER" ] || DRIVER=$(current_driver "$DEV")
    case "$DRIVER" in
        ""|vfio-pci|uio_pci_generic)
            DRIVER=$(modprobe -R "$(cat "$DEV/modalias" 2>/dev/null)" 2>/dev/null | head -1)
            ;;
    esac
    echo "${DRIVER//-/_}"
}

driver_queue_cap() {
    case "$1" in
        e1000|e1000e) echo 1 ;;
        igc) echo 4 ;;
        igb) echo 8 ;;
        ixgbe|iavf) echo 16 ;;
        i40e) echo 64 ;;
    esac
}

descriptors_for_speed() {
    if [ "$1" -ge 100000 ]; then
        echo 4096
    elif [ "$1" -ge 25000 ]; then
        echo 2048
    else
        echo 1024
    fi
}

clamp_descriptors() {
    if [[ $2 =~ ^[0-9]+$ ]] && [ "$2" -gt 0 ] && [ "$2" -lt "$1" ]; then
        pow2_floor "$2"
    else
        echo "$1"
    fi
}

PCI_DEVICES=""
for DEV in /sys/bus/pci/devices/*; do
    case "$(cat "$DEV/class" 2>/dev/null)" in
        0x0200*)
            DRIVER=$(current_driver "$DEV")
            if unsupported_driver "$DRIVER"; then
                echo "NIC ${DEV##*/}: VPP has no driver for $DRIVER cards, left to Linux"
                continue
            fi
            ;;
        0x0280*)
            case "$(current_driver "$DEV")" in
                vfio-pci|uio_pci_generic) ;;
                *) continue ;;
            esac
            ;;
        *)
            continue
            ;;
    esac
    PCI_DEVICES="$PCI_DEVICES ${DEV##*/}"
done
NIC_COUNT=$(echo $PCI_DEVICES | wc -w)

declare -A NIC_SPEEDS NIC_NUMA NIC_CARD_ID NIC_PORT_IDX NIC_VPP_NAME NIC_LINUX_NAME SLOT_TO_CARD
declare -A NIC_DRIVER NIC_CAP NIC_TX_CAP NIC_RX_DESC NIC_TX_DESC NIC_QUEUES NIC_WORKER_LIST NODE_BANDWIDTH
TOTAL_BANDWIDTH=0
NEXT_CARD_ID=1
load_nic_slots

for PCI in $PCI_DEVICES; do
    SPEED=$(detect_nic_speed "$PCI")
    NIC_SPEEDS[$PCI]=$SPEED
    TOTAL_BANDWIDTH=$((TOTAL_BANDWIDTH + SPEED))

    NODE=$(cat "/sys/bus/pci/devices/$PCI/numa_node" 2>/dev/null)
    [[ $NODE =~ ^[0-9]+$ ]] && [ $NUMA_AWARE -eq 1 ] && [[ " $POOL_NODES " == *" $NODE "* ]] || NODE=0
    NIC_NUMA[$PCI]=$NODE
    NODE_BANDWIDTH[$NODE]=$(( ${NODE_BANDWIDTH[$NODE]:-0} + SPEED ))

    pci_slot=$(get_pci_slot "$PCI")
    pci_func=$(get_pci_function "$PCI")
    if [ -z "${SLOT_TO_CARD[$pci_slot]}" ]; then
        SLOT_TO_CARD[$pci_slot]=$NEXT_CARD_ID
        NEXT_CARD_ID=$((NEXT_CARD_ID + 1))
    fi
    NIC_CARD_ID[$PCI]=${SLOT_TO_CARD[$pci_slot]}
    NIC_PORT_IDX[$PCI]=$pci_func
    NIC_VPP_NAME[$PCI]="$(nic_speed_prefix "$SPEED")-${NIC_CARD_ID[$PCI]}-${pci_func}"
    NIC_LINUX_NAME[$PCI]="${NIC_VPP_NAME[$PCI]}"

    DRIVER=$(nic_driver "$PCI")
    NIC_DRIVER[$PCI]=${DRIVER:-unknown}
    MAX_QUEUES=$(nic_info "$PCI" max_queues)
    TABLE_QUEUES=$(driver_queue_cap "$DRIVER")
    CAP=${MAX_QUEUES:-${TABLE_QUEUES:-1}}
    [ -n "$TABLE_QUEUES" ] && [ "$TABLE_QUEUES" -lt "$CAP" ] && CAP=$TABLE_QUEUES
    [ "$CAP" -gt 64 ] && CAP=64
    [ "$CAP" -lt 1 ] && CAP=1
    [ $IS_VM -eq 0 ] && [ "$SPEED" -lt 2500 ] && CAP=1
    NIC_CAP[$PCI]=$CAP
    NIC_TX_CAP[$PCI]=${MAX_QUEUES:-$CAP}

    DESCRIPTORS=$(descriptors_for_speed "$SPEED")
    NIC_RX_DESC[$PCI]=$(clamp_descriptors "$DESCRIPTORS" "$(nic_info "$PCI" max_rx_desc)")
    NIC_TX_DESC[$PCI]=$(clamp_descriptors "$DESCRIPTORS" "$(nic_info "$PCI" max_tx_desc)")

    echo "NIC $PCI: ${NIC_VPP_NAME[$PCI]} (${SPEED}Mbps, NUMA $NODE, driver ${NIC_DRIVER[$PCI]}, up to $CAP RX queues)"
done

save_nic_slots
reconcile_interface_config

echo "Total bandwidth: ${TOTAL_BANDWIDTH}Mbps across $NIC_COUNT NICs"

NIC_NODES=$(echo $(printf '%s\n' "${!NODE_BANDWIDTH[@]}" | sort -n))
MAIN_NODE=$BOOT_NODE
BEST_BANDWIDTH=0
for NODE in $NIC_NODES; do
    if [ "${NODE_BANDWIDTH[$NODE]}" -gt $BEST_BANDWIDTH ]; then
        BEST_BANDWIDTH=${NODE_BANDWIDTH[$NODE]}
        MAIN_NODE=$NODE
    fi
done

declare -A HOUSEKEEPING NODE_CANDIDATES NODE_WORKERS NODE_WORKER_INDEXES NODE_NEXT

first_free_pcore() {
    local CORE
    for CORE in $CORES; do
        if [ "${CORE_NODE[$CORE]}" = "$1" ] && [ "${CORE_ATOM[$CORE]}" -eq 0 ] && [ -z "${HOUSEKEEPING[$CORE]}" ]; then
            echo "$CORE"
            return
        fi
    done
}

HOUSEKEEPING[${CORE_OF[$BOOT_CPU]}]=1
for CORE in $CORES; do
    [ "${CORE_ATOM[$CORE]}" -eq 1 ] && HOUSEKEEPING[$CORE]=1
done
if [ $PCORE_COUNT -ge 16 ]; then
    CORE=$(first_free_pcore "$BOOT_NODE")
    [ -n "$CORE" ] && HOUSEKEEPING[$CORE]=1
fi
for NODE in $NIC_NODES; do
    [ "$NODE" = "$BOOT_NODE" ] && continue
    CORE=$(first_free_pcore "$NODE")
    [ -n "$CORE" ] && HOUSEKEEPING[$CORE]=1
done

CANDIDATE_COUNT=0
for CORE in $CORES; do
    [ -z "${HOUSEKEEPING[$CORE]}" ] || continue
    NODE=${CORE_NODE[$CORE]}
    [[ " $NIC_NODES " == *" $NODE "* ]] || continue
    NODE_CANDIDATES[$NODE]="${NODE_CANDIDATES[$NODE]} $CORE"
    CANDIDATE_COUNT=$((CANDIDATE_COUNT + 1))
done

MAIN_CPU=$BOOT_CPU
MAIN_CORE=${CORE_OF[$BOOT_CPU]}
MAIN_DEDICATED=0
if [ "$MAIN_NODE" != "$BOOT_NODE" ]; then
    for CORE in $CORES; do
        if [ -n "${HOUSEKEEPING[$CORE]}" ] && [ "${CORE_NODE[$CORE]}" = "$MAIN_NODE" ]; then
            MAIN_CORE=$CORE
            MAIN_CPU=${CORE_CPUS[$CORE]%% *}
            break
        fi
    done
fi
read -ra CANDIDATES <<< "${NODE_CANDIDATES[$MAIN_NODE]}"
if [ $CANDIDATE_COUNT -gt 6 ] && [ ${#CANDIDATES[@]} -gt 0 ]; then
    MAIN_CORE=${CANDIDATES[0]}
    MAIN_CPU=${CORE_CPUS[$MAIN_CORE]%% *}
    MAIN_DEDICATED=1
    NODE_CANDIDATES[$MAIN_NODE]="${CANDIDATES[*]:1}"
fi

TOTAL_WORKERS=0
for NODE in $NIC_NODES; do
    read -ra CANDIDATES <<< "${NODE_CANDIDATES[$NODE]}"
    AVAILABLE=${#CANDIDATES[@]}
    NEED=0
    FAST=$IS_VM
    for PCI in $PCI_DEVICES; do
        [ "${NIC_NUMA[$PCI]}" = "$NODE" ] || continue
        NEED=$((NEED + $(min "${NIC_CAP[$PCI]}" "$AVAILABLE")))
        [ "${NIC_SPEEDS[$PCI]}" -ge 10000 ] && FAST=1
    done
    [ $FAST -eq 1 ] || NEED=$(min "$NEED" $(( (${NODE_BANDWIDTH[$NODE]} + 1999) / 2000 )))
    NODE_WORKERS[$NODE]=$(min "$NEED" "$AVAILABLE")
    TOTAL_WORKERS=$((TOTAL_WORKERS + ${NODE_WORKERS[$NODE]}))
done
while [ $TOTAL_WORKERS -gt $MAX_VPP_WORKERS ]; do
    LARGEST=""
    for NODE in $NIC_NODES; do
        if [ -z "$LARGEST" ] || [ "${NODE_WORKERS[$NODE]}" -gt "${NODE_WORKERS[$LARGEST]}" ]; then
            LARGEST=$NODE
        fi
    done
    NODE_WORKERS[$LARGEST]=$(( ${NODE_WORKERS[$LARGEST]} - 1 ))
    TOTAL_WORKERS=$((TOTAL_WORKERS - 1))
done

WORKER_CORES=""
for NODE in $NIC_NODES; do
    read -ra CANDIDATES <<< "${NODE_CANDIDATES[$NODE]}"
    COUNT=${NODE_WORKERS[$NODE]}
    WORKER_CORES="$WORKER_CORES ${CANDIDATES[*]:0:COUNT}"
done
WORKER_CPUS=()
for CORE in $WORKER_CORES; do
    WORKER_CPUS+=("${CORE_CPUS[$CORE]%% *}")
done
read -ra WORKER_CPUS <<< "$(echo $(printf '%s\n' "${WORKER_CPUS[@]}" | sort -n))"
for INDEX in "${!WORKER_CPUS[@]}"; do
    NODE=${CPU_NODE[${WORKER_CPUS[$INDEX]}]}
    NODE_WORKER_INDEXES[$NODE]="${NODE_WORKER_INDEXES[$NODE]} $INDEX"
done
THREADS=$(( ${#WORKER_CPUS[@]} + 1 ))
WORKER_LIST=$(compress_list "${WORKER_CPUS[@]}")

for PCI in $PCI_DEVICES; do
    NODE=${NIC_NUMA[$PCI]}
    read -ra LOCAL <<< "${NODE_WORKER_INDEXES[$NODE]}"
    [ ${#LOCAL[@]} -gt 0 ] || LOCAL=("${!WORKER_CPUS[@]}")
    COUNT=${#LOCAL[@]}
    if [ $COUNT -eq 0 ]; then
        NIC_QUEUES[$PCI]=1
        NIC_WORKER_LIST[$PCI]=""
        continue
    fi
    QUEUES=$(min "${NIC_CAP[$PCI]}" "$COUNT")
    NEXT=${NODE_NEXT[$NODE]:-0}
    ASSIGNED=""
    for ((K = 0; K < QUEUES; K++)); do
        ASSIGNED="$ASSIGNED ${LOCAL[$(( (NEXT + K) % COUNT ))]}"
    done
    NODE_NEXT[$NODE]=$(( (NEXT + QUEUES) % COUNT ))
    NIC_QUEUES[$PCI]=$QUEUES
    NIC_WORKER_LIST[$PCI]=$(compress_list $ASSIGNED)
done

if [ $NOMINAL_RAM_GB -lt 8 ]; then
    HEAP_MB=$((NOMINAL_RAM_GB * 256))
elif [ $NOMINAL_RAM_GB -lt 32 ]; then
    HEAP_MB=2048
elif [ $NOMINAL_RAM_GB -lt 64 ]; then
    HEAP_MB=3072
elif [ $NOMINAL_RAM_GB -lt 256 ]; then
    HEAP_MB=4096
else
    HEAP_MB=6144
fi
ACL_SESSIONS=$(min 500000 $((NOMINAL_RAM_GB * 62500)))
ACL_HEAP_MB=$((ACL_SESSIONS * THREADS * ACL_SESSION_BYTES / 1048576 + 1))
ROUTE_HEAP_MB=$(min 1536 $((HEAP_MB * 5 / 6)))
[ $((ROUTE_HEAP_MB + ACL_HEAP_MB)) -gt $HEAP_MB ] && HEAP_MB=$((ROUTE_HEAP_MB + ACL_HEAP_MB))
HEAP_MB=$(round_up $HEAP_MB $PAGE_MB)
STATSEG_MB=$(( ROUTE_BUDGET * THREADS * 32 * 5 / 4 / 1048576 + 128 ))
[ $STATSEG_MB -lt 256 ] && STATSEG_MB=256
STATSEG_MB=$(round_up $STATSEG_MB $PAGE_MB)

declare -A NODE_BUFFERS NODE_FLOOR NODE_DPDK_MB NODE_PAGES NODE_LIMIT NODE_ACTUAL
MIN_BUFFERS=$(round_up 16384 $BUFFERS_PER_PAGE)
for NODE in $POOL_NODES; do
    RING=0
    QUEUE_COUNT=0
    for PCI in $PCI_DEVICES; do
        [ "${NIC_NUMA[$PCI]}" = "$NODE" ] || continue
        TX_QUEUES=$(min "$THREADS" "${NIC_TX_CAP[$PCI]}")
        RING=$(( RING + ${NIC_QUEUES[$PCI]} * ${NIC_RX_DESC[$PCI]} + TX_QUEUES * ${NIC_TX_DESC[$PCI]} ))
        QUEUE_COUNT=$(( QUEUE_COUNT + ${NIC_QUEUES[$PCI]} + TX_QUEUES ))
    done
    WANT=$(( RING * 3 / 2 + 2048 * THREADS ))
    [ $WANT -lt 16384 ] && WANT=16384
    NODE_BUFFERS[$NODE]=$(round_up $WANT $BUFFERS_PER_PAGE)
    NODE_FLOOR[$NODE]=$(round_up $(( RING + 2048 * THREADS )) $BUFFERS_PER_PAGE)
    NODE_DPDK_MB[$NODE]=$(( 16 + QUEUE_COUNT / 2 ))
done

LINUX_RESERVE_MB=$((TOTAL_RAM / 2))
[ $LINUX_RESERVE_MB -gt 2048 ] && LINUX_RESERVE_MB=2048
[ $((TOTAL_RAM / 4)) -gt $LINUX_RESERVE_MB ] && LINUX_RESERVE_MB=$((TOTAL_RAM / 4))
HUGE_LIMIT=$(( (TOTAL_RAM - LINUX_RESERVE_MB) / PAGE_MB ))
for NODE in $ALL_NODES; do
    NODE_LIMIT[$NODE]=$(( ${NODE_MEM_MB[$NODE]:-0} * 3 / 4 / PAGE_MB ))
done

buffer_pages() {
    echo $(( (${NODE_BUFFERS[$1]} - 1) / BUFFERS_PER_PAGE + 1 ))
}

compute_pages() {
    local NODE MB
    TOTAL_PAGES=0
    for NODE in $ALL_NODES; do
        NODE_PAGES[$NODE]=0
        MB=0
        if [[ " $POOL_NODES " == *" $NODE "* ]]; then
            NODE_PAGES[$NODE]=$(buffer_pages "$NODE")
            MB=${NODE_DPDK_MB[$NODE]}
        fi
        if [ "$NODE" = "$MAIN_NODE" ]; then
            [ $HEAP_HUGE -eq 1 ] && MB=$((MB + HEAP_MB + PAGE_MB))
            [ $STATSEG_HUGE -eq 1 ] && MB=$((MB + STATSEG_MB + PAGE_MB))
        fi
        NODE_PAGES[$NODE]=$(( ${NODE_PAGES[$NODE]} + (MB + PAGE_MB - 1) / PAGE_MB ))
        TOTAL_PAGES=$((TOTAL_PAGES + ${NODE_PAGES[$NODE]}))
    done
}

pages_fit() {
    local NODE
    [ $TOTAL_PAGES -le $HUGE_LIMIT ] || return 1
    for NODE in $ALL_NODES; do
        [ "${NODE_PAGES[$NODE]}" -le "${NODE_LIMIT[$NODE]}" ] || return 1
    done
}

shrink_buffers() {
    local NODE OTHER ALLOWED BUFFER_TOTAL EXCESS
    for NODE in $POOL_NODES; do
        OTHER=$(( ${NODE_PAGES[$NODE]} - $(buffer_pages "$NODE") ))
        ALLOWED=$(( (${NODE_LIMIT[$NODE]} - OTHER) * BUFFERS_PER_PAGE ))
        [ $ALLOWED -lt "${NODE_BUFFERS[$NODE]}" ] && NODE_BUFFERS[$NODE]=$ALLOWED
    done
    compute_pages
    BUFFER_TOTAL=0
    for NODE in $POOL_NODES; do
        BUFFER_TOTAL=$((BUFFER_TOTAL + $(buffer_pages "$NODE")))
    done
    EXCESS=$((TOTAL_PAGES - HUGE_LIMIT))
    if [ $EXCESS -gt 0 ] && [ $BUFFER_TOTAL -gt 0 ]; then
        for NODE in $POOL_NODES; do
            NODE_BUFFERS[$NODE]=$(( ${NODE_BUFFERS[$NODE]} * (BUFFER_TOTAL - EXCESS) / BUFFER_TOTAL ))
        done
    fi
    for NODE in $POOL_NODES; do
        NODE_BUFFERS[$NODE]=$(( ${NODE_BUFFERS[$NODE]} / BUFFERS_PER_PAGE * BUFFERS_PER_PAGE ))
        if [ "${NODE_BUFFERS[$NODE]}" -lt "${NODE_FLOOR[$NODE]}" ]; then
            NODE_BUFFERS[$NODE]=${NODE_FLOOR[$NODE]}
            echo "WARNING: NUMA $NODE has too little memory for the planned buffers, using the minimum for its RX/TX rings"
        fi
    done
    compute_pages
}

fit_memory() {
    compute_pages
    pages_fit && return
    if [ $STATSEG_HUGE -eq 1 ]; then
        STATSEG_HUGE=0
        compute_pages
        pages_fit && return
    fi
    if [ $HEAP_HUGE -eq 1 ]; then
        HEAP_HUGE=0
        compute_pages
        pages_fit && return
    fi
    shrink_buffers
}

apply_hugepages() {
    local NODE FILE SHORT=0
    for NODE in $ALL_NODES; do
        FILE="$SYS_NODE/node$NODE/hugepages/hugepages-${PAGE_KB}kB/nr_hugepages"
        if [ ! -f "$FILE" ]; then
            [ -d "$SYS_NODE/node$NODE" ] && continue
            FILE=/proc/sys/vm/nr_hugepages
        fi
        echo "${NODE_PAGES[$NODE]}" > "$FILE"
        NODE_ACTUAL[$NODE]=$(cat "$FILE")
        [ "${NODE_ACTUAL[$NODE]:-0}" -lt "${NODE_PAGES[$NODE]}" ] && SHORT=1
    done 2>/dev/null
    return $SHORT
}

HEAP_HUGE=1
STATSEG_HUGE=1
fit_memory
if ! apply_hugepages; then
    echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
    if ! apply_hugepages; then
        echo "WARNING: the kernel could not reserve all hugepages, fitting VPP into what was reserved"
        HUGE_LIMIT=0
        for NODE in $ALL_NODES; do
            NODE_LIMIT[$NODE]=${NODE_ACTUAL[$NODE]:-0}
            HUGE_LIMIT=$((HUGE_LIMIT + ${NODE_LIMIT[$NODE]}))
        done
        fit_memory
        apply_hugepages
    fi
fi

for NODE in $ALL_NODES; do
    echo "NUMA $NODE: ${NODE_PAGES[$NODE]} hugepages of ${PAGE_KB}kB, buffers ${NODE_BUFFERS[$NODE]:-0}"
done
echo "Main heap: ${HEAP_MB}MB$([ $HEAP_HUGE -eq 1 ] && echo ' on hugepages'), stats segment: ${STATSEG_MB}MB$([ $STATSEG_HUGE -eq 1 ] && echo ' on hugepages')"

MAX_MAP_COUNT=$((TOTAL_PAGES * 2 + 1024))
[ $MAX_MAP_COUNT -lt 65536 ] && MAX_MAP_COUNT=65536

cat > /etc/sysctl.d/80-vpp.conf <<EOFSYSCTL
vm.max_map_count=$MAX_MAP_COUNT
vm.hugetlb_shm_group=0
EOFSYSCTL

cat > /etc/sysctl.d/81-vpp-netlink.conf <<EOFNETLINK
net.core.rmem_default=67108864
net.core.wmem_default=67108864
net.core.rmem_max=268435456
net.core.wmem_max=268435456
net.core.netdev_max_backlog=65536
net.core.netdev_budget=600
net.core.netdev_budget_usecs=4000
net.core.somaxconn=65535
net.core.optmem_max=67108864
net.ipv4.tcp_max_syn_backlog=65535
net.ipv4.tcp_rmem=4096 87380 67108864
net.ipv4.tcp_wmem=4096 65536 67108864
net.ipv4.udp_rmem_min=16384
net.ipv4.udp_wmem_min=16384
net.ipv4.ip_local_port_range=1024 65535
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_fin_timeout=15
net.ipv4.tcp_syncookies=1
net.ipv4.conf.all.rp_filter=0
net.ipv4.conf.default.rp_filter=0
net.ipv6.conf.all.forwarding=1
net.ipv4.ip_forward=1
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.all.send_redirects=0
net.ipv6.conf.all.accept_redirects=0
EOFNETLINK

cat > /etc/sysctl.d/82-vpp-performance.conf <<EOFPERF
kernel.sched_autogroup_enabled=0
kernel.numa_balancing=0
vm.zone_reclaim_mode=0
vm.swappiness=10
vm.dirty_ratio=40
vm.dirty_background_ratio=10
vm.vfs_cache_pressure=50
EOFPERF

sysctl -q -p /etc/sysctl.d/80-vpp.conf >/dev/null 2>&1
sysctl -q -p /etc/sysctl.d/81-vpp-netlink.conf >/dev/null 2>&1
sysctl -q -p /etc/sysctl.d/82-vpp-performance.conf >/dev/null 2>&1

for GOVERNOR in "$SYS_CPU"/cpu[0-9]*/cpufreq/scaling_governor; do
    [ -w "$GOVERNOR" ] && echo performance > "$GOVERNOR"
done 2>/dev/null

ISOLATED=""
for CORE in $WORKER_CORES; do
    ISOLATED="$ISOLATED ${CORE_CPUS[$CORE]}"
done
[ $MAIN_DEDICATED -eq 1 ] && ISOLATED="$ISOLATED ${CORE_CPUS[$MAIN_CORE]}"
ISOLATED_LIST=$(compress_list $ISOLATED)
HOUSEKEEPING_LIST=$(compress_list $(for CPU in $ONLINE_CPUS; do [[ " $ISOLATED " == *" $CPU "* ]] || echo "$CPU"; done))
ISOLATION_ARGS=""
[ -n "$ISOLATED_LIST" ] && ISOLATION_ARGS="isolcpus=managed_irq,domain,$ISOLATED_LIST nohz_full=$ISOLATED_LIST rcu_nocbs=$ISOLATED_LIST irqaffinity=$HOUSEKEEPING_LIST"

if [ -n "$ISOLATED_LIST" ]; then
    cpu_mask "$HOUSEKEEPING_LIST" > /proc/irq/default_smp_affinity 2>/dev/null
    for IRQ in /proc/irq/[0-9]*; do
        echo "$HOUSEKEEPING_LIST" > "$IRQ/smp_affinity_list"
    done 2>/dev/null
fi

if [ -f /etc/systemd/system/vpp-irq-affinity.service ]; then
    systemctl disable vpp-irq-affinity.service >/dev/null 2>&1
    rm -f /etc/systemd/system/vpp-irq-affinity.service /usr/local/bin/vpp-irq-affinity.sh
    systemctl daemon-reload
fi

update_kernel_cmdline() {
    grep -q '^GRUB_CMDLINE_LINUX="' "$GRUB_DEFAULTS" 2>/dev/null || return 0
    local CURRENT=$(sed -n 's/^GRUB_CMDLINE_LINUX="\([^"]*\)".*$/\1/p' "$GRUB_DEFAULTS" | head -1)
    local ARG
    local -a ARGS KEPT WANTED
    read -ra ARGS <<< "$CURRENT"
    for ARG in "${ARGS[@]}"; do
        case "$ARG" in
            isolcpus=*|nohz_full=*|rcu_nocbs=*|irqaffinity=*|hugepages=*) ;;
            *) KEPT+=("$ARG") ;;
        esac
    done
    read -ra WANTED <<< "$ISOLATION_ARGS"
    WANTED=("${KEPT[@]}" "${WANTED[@]}")
    [ "${WANTED[*]}" = "${ARGS[*]}" ] && return 0
    cp "$GRUB_DEFAULTS" "$GRUB_DEFAULTS.backup.$(date +%Y%m%d%H%M%S)"
    awk -v line="GRUB_CMDLINE_LINUX=\"${WANTED[*]}\"" '
        /^GRUB_CMDLINE_LINUX="/ && !done { print line; done = 1; next }
        { print }
    ' "$GRUB_DEFAULTS" > "$GRUB_DEFAULTS.tmp" && mv "$GRUB_DEFAULTS.tmp" "$GRUB_DEFAULTS"
    if [ -d /run/floofos/persist/boot ]; then
        /usr/bin/floof-cli --boot-menu >/dev/null 2>&1
    else
        update-grub >/dev/null 2>&1
    fi
    echo "Kernel command line updated: ${WANTED[*]}"
}

running_argument() {
    tr ' ' '\n' < /proc/cmdline | sed -n "s/^$1=//p" | tail -1
}

REBOOT_REQUIRED=0
if [ $IS_LIVE -eq 0 ]; then
    update_kernel_cmdline
    [ "$(running_argument nohz_full)" = "$ISOLATED_LIST" ] || REBOOT_REQUIRED=1
fi

check_pcie_links() {
    [ $IS_VM -eq 0 ] || return 0
    local -A SLOT_SPEED SLOT_DEVICE
    local PCI SLOT DEVICE RATE WIDTH MAX_RATE MAX_WIDTH LANE AVAILABLE
    for PCI in $PCI_DEVICES; do
        SLOT=$(get_pci_slot "$PCI")
        SLOT_SPEED[$SLOT]=$(( ${SLOT_SPEED[$SLOT]:-0} + ${NIC_SPEEDS[$PCI]} ))
        [ -n "${SLOT_DEVICE[$SLOT]}" ] || SLOT_DEVICE[$SLOT]=$PCI
    done
    for SLOT in "${!SLOT_DEVICE[@]}"; do
        DEVICE="/sys/bus/pci/devices/${SLOT_DEVICE[$SLOT]}"
        RATE=$(awk '{print $1}' "$DEVICE/current_link_speed" 2>/dev/null)
        WIDTH=$(cat "$DEVICE/current_link_width" 2>/dev/null)
        MAX_RATE=$(awk '{print $1}' "$DEVICE/max_link_speed" 2>/dev/null)
        MAX_WIDTH=$(cat "$DEVICE/max_link_width" 2>/dev/null)
        case "$RATE" in
            2.5) LANE=2000 ;;
            5.0) LANE=4000 ;;
            8.0) LANE=7877 ;;
            16.0) LANE=15754 ;;
            32.0) LANE=31508 ;;
            64.0) LANE=60500 ;;
            *) continue ;;
        esac
        [[ $WIDTH =~ ^[0-9]+$ ]] || continue
        AVAILABLE=$((LANE * WIDTH))
        if [ "$RATE" != "$MAX_RATE" ] || [ "$WIDTH" != "$MAX_WIDTH" ]; then
            echo "WARNING: PCIe link of ${SLOT_DEVICE[$SLOT]} runs at $RATE GT/s x$WIDTH, the card supports $MAX_RATE GT/s x$MAX_WIDTH"
        fi
        if [ $AVAILABLE -lt "${SLOT_SPEED[$SLOT]}" ]; then
            echo "WARNING: PCIe link of ${SLOT_DEVICE[$SLOT]} carries about $((AVAILABLE / 1000))Gbps, its ports need $(( ${SLOT_SPEED[$SLOT]} / 1000 ))Gbps"
        fi
    done
}

check_pcie_links

[ -f "$CONF" ] && cp "$CONF" "${CONF}.backup.$(date +%Y%m%d%H%M%S)"

cp "$TEMPLATE" "$CONF"

if [ $IS_VM -eq 1 ]; then
    sed -i '/gid vpp/a\  poll-sleep-usec 100' "$CONF"
fi

CPU_SECTION="cpu {
  main-core $MAIN_CPU"
[ -n "$WORKER_LIST" ] && CPU_SECTION="$CPU_SECTION
  corelist-workers $WORKER_LIST"
CPU_SECTION="$CPU_SECTION
}"

MEMORY_SECTION="memory {
  main-heap-size ${HEAP_MB}M"
[ $HEAP_HUGE -eq 1 ] && MEMORY_SECTION="$MEMORY_SECTION
  main-heap-page-size default-hugepage"
MEMORY_SECTION="$MEMORY_SECTION
}"

STATSEG_SECTION="statseg {
  size ${STATSEG_MB}M"
[ $STATSEG_HUGE -eq 1 ] && STATSEG_SECTION="$STATSEG_SECTION
  page-size default-hugepage"
STATSEG_SECTION="$STATSEG_SECTION
  per-node-counters off
}"

BUFFERS_SECTION="buffers {
  buffers-per-numa $MIN_BUFFERS
  default data-size 2048"
for NODE in $POOL_NODES; do
    BUFFERS_SECTION="$BUFFERS_SECTION
  numa $NODE {
    buffers ${NODE_BUFFERS[$NODE]}
  }"
done
BUFFERS_SECTION="$BUFFERS_SECTION
}"

PHYSMEM_SECTION=""
BUFFER_MEM_MB=0
for NODE in $POOL_NODES; do
    BUFFER_MEM_MB=$(( BUFFER_MEM_MB + $(buffer_pages "$NODE") * PAGE_MB ))
done
if [ $BUFFER_MEM_MB -gt 12288 ]; then
    PHYSMEM_SECTION="physmem {
  max-size $(( (BUFFER_MEM_MB * 5 / 4 + 1023) / 1024 ))G
}
"
fi

DPDK_SECTION="dpdk {"
for PCI in $PCI_DEVICES; do
    DPDK_SECTION="$DPDK_SECTION
  dev $PCI {
    name ${NIC_VPP_NAME[$PCI]}"
    [ -n "${NIC_WORKER_LIST[$PCI]}" ] && DPDK_SECTION="$DPDK_SECTION
    workers ${NIC_WORKER_LIST[$PCI]}"
    DPDK_SECTION="$DPDK_SECTION
    num-rx-queues ${NIC_QUEUES[$PCI]}
    num-rx-desc ${NIC_RX_DESC[$PCI]}
    num-tx-desc ${NIC_TX_DESC[$PCI]}
  }"
done
DPDK_SECTION="$DPDK_SECTION
}"

DYNAMIC_SECTIONS="$CPU_SECTION

$MEMORY_SECTION

$STATSEG_SECTION

$BUFFERS_SECTION

$PHYSMEM_SECTION"

TEMP_FILE=$(mktemp)
awk -v insert="$DYNAMIC_SECTIONS" '
/^dpdk \{/ { print insert }
{ print }
' "$CONF" > "$TEMP_FILE"
mv "$TEMP_FILE" "$CONF"

TEMP_FILE=$(mktemp)
awk -v replacement="$DPDK_SECTION" '
/^dpdk \{/,/^\}/ {
    if (/^dpdk \{/) { print replacement; skip=1 }
    if (/^\}/ && skip) { skip=0; next }
    if (skip) next
    next
}
{ print }
' "$CONF" > "$TEMP_FILE"
mv "$TEMP_FILE" "$CONF"
chmod 644 "$CONF"

if [ $NOMINAL_RAM_GB -lt 8 ]; then
    ACL_MEMORY="256M"
else
    ACL_MEMORY="1G"
fi

cat >> "$CONF" <<EOF

acl-plugin {
  connection hash buckets 65536
  connection hash memory $ACL_MEMORY
  connection count max $ACL_SESSIONS
  use tuple merge 1
}
EOF

{
    echo "{"
    echo "  \"generated\": \"$(date -Iseconds)\","
    echo "  \"interfaces\": ["
    first=1
    for PCI in $PCI_DEVICES; do
        [ $first -eq 0 ] && echo "    ,"
        first=0
        workers_json=${NIC_WORKER_LIST[$PCI]}
        [ -z "$workers_json" ] && workers_json="null" || workers_json="\"$workers_json\""
        cat <<EOFJSON
    {
      "pci": "$PCI",
      "vpp_name": "${NIC_VPP_NAME[$PCI]}",
      "linux_name": "${NIC_LINUX_NAME[$PCI]}",
      "speed": ${NIC_SPEEDS[$PCI]},
      "numa": ${NIC_NUMA[$PCI]},
      "card_id": ${NIC_CARD_ID[$PCI]},
      "port_idx": ${NIC_PORT_IDX[$PCI]},
      "workers": $workers_json
    }
EOFJSON
    done
    echo "  ]"
    echo "}"
} > "$INTERFACE_MAP"

echo "Interface map written to $INTERFACE_MAP"

echo ""
echo "VPP Configuration Summary"
echo "CPU: $LOGICAL_COUNT logical, $CORE_COUNT physical, NUMA nodes $POOL_NODES"
echo "Main: CPU $MAIN_CPU ($([ $MAIN_DEDICATED -eq 1 ] && echo dedicated || echo 'shared with Linux'))"
echo "Workers: ${WORKER_LIST:-none} (${#WORKER_CPUS[@]} total)"
echo "Linux and BIRD: CPU $HOUSEKEEPING_LIST"
echo "Memory: heap ${HEAP_MB}MB, stats ${STATSEG_MB}MB, hugepages $TOTAL_PAGES x ${PAGE_KB}kB"
echo "NICs: $NIC_COUNT interfaces"
for PCI in $PCI_DEVICES; do
    echo "  ${NIC_VPP_NAME[$PCI]} -> ${NIC_LINUX_NAME[$PCI]} (rx queues ${NIC_QUEUES[$PCI]}, workers ${NIC_WORKER_LIST[$PCI]:-any}, desc ${NIC_RX_DESC[$PCI]}/${NIC_TX_DESC[$PCI]})"
done
[ $REBOOT_REQUIRED -eq 1 ] && echo "Note: Reboot required to apply CPU isolation ${ISOLATED_LIST:-removal}"
echo "Done at $(date)"

exit 0
