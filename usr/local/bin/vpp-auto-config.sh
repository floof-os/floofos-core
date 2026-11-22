#!/bin/bash

LOG="/var/log/vpp/auto-config.log"
mkdir -p /var/log/vpp
exec > >(tee -a "$LOG") 2>&1

echo "FloofOS VPP auto-configuration started at $(date)"

TEMPLATE="/etc/vpp/startup.conf.template"
CONF="/etc/vpp/startup.conf"
INTERFACE_MAP="/etc/vpp/interface-map.json"

TOTAL_RAM=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
FREE_RAM=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
LOGICAL_CORES=$(nproc)
CPU_SOCKETS=$(lscpu | grep "Socket(s):" | awk '{print $2}')
NUMA_NODES=$(lscpu | grep "NUMA node(s):" | awk '{print $3}')
CORES_PER_SOCKET=$(lscpu | grep "Core(s) per socket:" | awk '{print $4}')
THREADS_PER_CORE=$(lscpu | grep "Thread(s) per core:" | awk '{print $4}')
[ -z "$CPU_SOCKETS" ] && CPU_SOCKETS=1
[ -z "$NUMA_NODES" ] && NUMA_NODES=1
[ -z "$CORES_PER_SOCKET" ] && CORES_PER_SOCKET=$((LOGICAL_CORES / CPU_SOCKETS))
[ -z "$THREADS_PER_CORE" ] && THREADS_PER_CORE=1

PHYSICAL_CORES=$((LOGICAL_CORES / THREADS_PER_CORE))
HT_ENABLED=0
if [ $THREADS_PER_CORE -gt 1 ]; then
    HT_ENABLED=1
    CPU_CORES=$PHYSICAL_CORES
    PHYSICAL_CORE_LIST=""
    if [ -d /sys/devices/system/cpu/cpu0/topology ]; then
        for cpu in /sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list; do
            [ -f "$cpu" ] || continue
            first_thread=$(cat "$cpu" | cut -d',' -f1 | cut -d'-' -f1)
            if ! echo "$PHYSICAL_CORE_LIST" | grep -qw "$first_thread"; then
                [ -n "$PHYSICAL_CORE_LIST" ] && PHYSICAL_CORE_LIST="$PHYSICAL_CORE_LIST "
                PHYSICAL_CORE_LIST="${PHYSICAL_CORE_LIST}${first_thread}"
            fi
        done
        PHYSICAL_CORE_LIST=$(echo "$PHYSICAL_CORE_LIST" | tr ' ' '\n' | sort -n | tr '\n' ' ')
    fi
    echo "HT enabled: $LOGICAL_CORES logical, $PHYSICAL_CORES physical cores"
else
    CPU_CORES=$LOGICAL_CORES
    PHYSICAL_CORE_LIST=""
fi

CPU_MODEL=$(lscpu | grep "Model name:" | cut -d':' -f2 | xargs)
HAS_AVX512=$(grep -o 'avx512' /proc/cpuinfo | head -1)
[ -n "$HAS_AVX512" ] && CPU_FEATURES="AVX-512" || CPU_FEATURES="AVX2"

IS_VM=0
if grep -qE 'hypervisor|VMware|VirtualBox|QEMU|Xen' /proc/cpuinfo 2>/dev/null || \
   dmidecode -s system-product-name 2>/dev/null | grep -qiE 'virtual|vmware|virtualbox|qemu|xen|kvm|proxmox'; then
    IS_VM=1
fi

echo "Hardware: $CPU_MODEL"
echo "Sockets: $CPU_SOCKETS, NUMA nodes: $NUMA_NODES, Cores: $CPU_CORES"
echo "RAM: ${TOTAL_RAM}MB, Features: $CPU_FEATURES"
echo "Environment: $([ $IS_VM -eq 1 ] && echo 'Virtual Machine' || echo 'Bare Metal')"

declare -A NUMA_CPUS_START
declare -A NUMA_CPUS_END
declare -A NUMA_CPUS_LIST
declare -A NUMA_PHYSICAL_CORES
declare -A NUMA_MEM_MB
declare -A NUMA_NIC_COUNT
declare -A NUMA_NIC_LIST
declare -A NUMA_BANDWIDTH

for node in $(seq 0 $((NUMA_NODES-1))); do
    NUMA_NIC_COUNT[$node]=0
    NUMA_NIC_LIST[$node]=""
    NUMA_BANDWIDTH[$node]=0
    
    if [ -f "/sys/devices/system/node/node${node}/cpulist" ]; then
        cpulist=$(cat /sys/devices/system/node/node${node}/cpulist)
        NUMA_CPUS_LIST[$node]="$cpulist"
        
        if echo "$cpulist" | grep -q ","; then
            first_range=$(echo "$cpulist" | cut -d',' -f1)
            NUMA_CPUS_START[$node]=$(echo "$first_range" | cut -d'-' -f1)
            last_range=$(echo "$cpulist" | rev | cut -d',' -f1 | rev)
            NUMA_CPUS_END[$node]=$(echo "$last_range" | cut -d'-' -f2)
        elif echo "$cpulist" | grep -q "-"; then
            NUMA_CPUS_START[$node]=$(echo "$cpulist" | cut -d'-' -f1)
            NUMA_CPUS_END[$node]=$(echo "$cpulist" | cut -d'-' -f2)
        else
            NUMA_CPUS_START[$node]=$cpulist
            NUMA_CPUS_END[$node]=$cpulist
        fi
    else
        cores_per_node=$((CPU_CORES / NUMA_NODES))
        NUMA_CPUS_START[$node]=$((node * cores_per_node))
        NUMA_CPUS_END[$node]=$(( (node + 1) * cores_per_node - 1 ))
        NUMA_CPUS_LIST[$node]="${NUMA_CPUS_START[$node]}-${NUMA_CPUS_END[$node]}"
    fi
    
    if [ $HT_ENABLED -eq 1 ]; then
        phys_cores=""
        for cpu_id in $(seq ${NUMA_CPUS_START[$node]} ${NUMA_CPUS_END[$node]}); do
            [ -f "/sys/devices/system/cpu/cpu${cpu_id}/topology/thread_siblings_list" ] || continue
            first=$(cat /sys/devices/system/cpu/cpu${cpu_id}/topology/thread_siblings_list | cut -d',' -f1 | cut -d'-' -f1)
            if [ "$first" = "$cpu_id" ]; then
                [ -n "$phys_cores" ] && phys_cores="$phys_cores,"
                phys_cores="${phys_cores}${cpu_id}"
            fi
        done
        NUMA_PHYSICAL_CORES[$node]="$phys_cores"
    else
        NUMA_PHYSICAL_CORES[$node]="${NUMA_CPUS_START[$node]}-${NUMA_CPUS_END[$node]}"
    fi
    
    if [ -f "/sys/devices/system/node/node${node}/meminfo" ]; then
        NUMA_MEM_MB[$node]=$(awk '/MemTotal/ {print int($4/1024)}' /sys/devices/system/node/node${node}/meminfo)
    else
        NUMA_MEM_MB[$node]=$((TOTAL_RAM / NUMA_NODES))
    fi
    
    echo "NUMA $node: CPUs ${NUMA_CPUS_LIST[$node]}, Memory ${NUMA_MEM_MB[$node]}MB"
done

get_pci_address() {
    local DEV_PATH="$1"
    local RESOLVED=$(readlink -f "$DEV_PATH")
    if echo "$RESOLVED" | grep -qE '/virtio[0-9]+$'; then
        echo "$RESOLVED" | grep -oE '[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f]' | tail -1
    else
        basename "$RESOLVED"
    fi
}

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

NIC_SPEED_DIR="/run/floofos/nic-speed"
NIC_SLOT_FILE="/etc/vpp/nic-slots"
INTERFACE_CONFIG_FILES="/etc/vpp/config/head.vpp /etc/vpp/config/vppcfg.vpp /etc/vpp/config/tail.vpp /etc/vpp/dataplane.yaml /etc/floofctl/routing.conf /etc/pathvector.yml /etc/bird/bird.conf /etc/bird/manual-floofos-ospf.conf /etc/bird/AS*.conf"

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

PCI_DEVICES=""
for dev in /sys/class/net/*/device; do
    [ -L "$dev" ] || continue
    IFACE=$(basename $(dirname $dev))
    [ "$IFACE" = "lo" ] && continue
    PCI=$(get_pci_address "$dev")
    [ -n "$PCI" ] && echo "$PCI" | grep -qE '^[0-9a-f]{4}:' && PCI_DEVICES="$PCI_DEVICES $PCI"
done
PCI_DEVICES="$PCI_DEVICES $(lspci -D | grep -E 'Ethernet|Network' | awk '{print $1}')"
PCI_DEVICES=$(echo $PCI_DEVICES | tr ' ' '\n' | sort -u | tr '\n' ' ')
NIC_COUNT=$(echo "$PCI_DEVICES" | wc -w)

declare -A NIC_SPEEDS
declare -A NIC_NUMA
declare -A NIC_QUEUES
declare -A NIC_CARD_ID
declare -A NIC_PORT_IDX
declare -A NIC_VPP_NAME
declare -A NIC_LINUX_NAME
declare -A SLOT_TO_CARD
MAX_NIC_SPEED=0
TOTAL_BANDWIDTH=0
NEXT_CARD_ID=1
load_nic_slots

for PCI in $PCI_DEVICES; do
    SPEED=$(detect_nic_speed "$PCI")
    SPEED_PREFIX=$(nic_speed_prefix "$SPEED")
    
    NIC_SPEEDS[$PCI]=$SPEED
    TOTAL_BANDWIDTH=$((TOTAL_BANDWIDTH + SPEED))
    [ $SPEED -gt $MAX_NIC_SPEED ] && MAX_NIC_SPEED=$SPEED
    
    numa_node=-1
    if [ -f "/sys/bus/pci/devices/$PCI/numa_node" ]; then
        numa_node=$(cat /sys/bus/pci/devices/$PCI/numa_node 2>/dev/null)
    fi
    [ "$numa_node" = "-1" ] && numa_node=0
    [ $numa_node -ge $NUMA_NODES ] && numa_node=0
    NIC_NUMA[$PCI]=$numa_node
    
    pci_slot=$(get_pci_slot "$PCI")
    pci_func=$(get_pci_function "$PCI")
    
    if [ -z "${SLOT_TO_CARD[$pci_slot]}" ]; then
        SLOT_TO_CARD[$pci_slot]=$NEXT_CARD_ID
        NEXT_CARD_ID=$((NEXT_CARD_ID + 1))
    fi
    NIC_CARD_ID[$PCI]=${SLOT_TO_CARD[$pci_slot]}
    
    NIC_PORT_IDX[$PCI]=$pci_func
    
    NIC_VPP_NAME[$PCI]="${SPEED_PREFIX}-${NIC_CARD_ID[$PCI]}-${pci_func}"
    NIC_LINUX_NAME[$PCI]="${NIC_VPP_NAME[$PCI]}"
    
    NUMA_NIC_COUNT[$numa_node]=$((${NUMA_NIC_COUNT[$numa_node]} + 1))
    NUMA_NIC_LIST[$numa_node]="${NUMA_NIC_LIST[$numa_node]} $PCI"
    NUMA_BANDWIDTH[$numa_node]=$((${NUMA_BANDWIDTH[$numa_node]} + SPEED))
    
    if [ $SPEED -ge 100000 ]; then
        NIC_QUEUES[$PCI]=16
    elif [ $SPEED -ge 40000 ]; then
        NIC_QUEUES[$PCI]=8
    elif [ $SPEED -ge 10000 ]; then
        NIC_QUEUES[$PCI]=4
    elif [ $SPEED -ge 2500 ]; then
        NIC_QUEUES[$PCI]=2
    else
        NIC_QUEUES[$PCI]=1
    fi
    
    echo "NIC $PCI: ${NIC_VPP_NAME[$PCI]} (${SPEED}Mbps, NUMA $numa_node)"
done

save_nic_slots
reconcile_interface_config

echo "Total bandwidth: ${TOTAL_BANDWIDTH}Mbps across $NIC_COUNT NICs"
for node in $(seq 0 $((NUMA_NODES-1))); do
    echo "NUMA $node: ${NUMA_NIC_COUNT[$node]} NICs, ${NUMA_BANDWIDTH[$node]}Mbps"
done

# Deployment profile: combined RAM + CPU scoring (bottleneck determines profile)
if [ $TOTAL_RAM -lt 2048 ]; then
    ram_tier=0
elif [ $TOTAL_RAM -lt 8192 ]; then
    ram_tier=1
elif [ $TOTAL_RAM -lt 16384 ]; then
    ram_tier=2
elif [ $TOTAL_RAM -lt 32768 ]; then
    ram_tier=3
elif [ $TOTAL_RAM -lt 131072 ]; then
    ram_tier=4
else
    ram_tier=5
fi

if [ $PHYSICAL_CORES -le 2 ]; then
    cpu_tier=0
elif [ $PHYSICAL_CORES -le 4 ]; then
    cpu_tier=1
elif [ $PHYSICAL_CORES -le 8 ]; then
    cpu_tier=2
elif [ $PHYSICAL_CORES -le 16 ]; then
    cpu_tier=3
elif [ $PHYSICAL_CORES -le 32 ]; then
    cpu_tier=4
else
    cpu_tier=5
fi

combined_tier=$ram_tier
[ $cpu_tier -lt $combined_tier ] && combined_tier=$cpu_tier

# NIC speed can upgrade profile if hardware supports it
if [ $MAX_NIC_SPEED -ge 100000 ]; then
    min_hw=$ram_tier
    [ $cpu_tier -lt $min_hw ] && min_hw=$cpu_tier
    [ $combined_tier -lt 4 ] && [ $min_hw -ge 3 ] && combined_tier=4
    [ $ram_tier -ge 4 ] && [ $cpu_tier -ge 4 ] && combined_tier=5
fi

case $combined_tier in
    0) DEPLOYMENT_PROFILE="micro";   PROFILE_DESC="Embedded/IoT" ;;
    1) DEPLOYMENT_PROFILE="minimal"; PROFILE_DESC="Lab/Development" ;;
    2) DEPLOYMENT_PROFILE="small";   PROFILE_DESC="Small Production" ;;
    3) DEPLOYMENT_PROFILE="medium";  PROFILE_DESC="Medium Production" ;;
    4) DEPLOYMENT_PROFILE="large";   PROFILE_DESC="Large Production" ;;
    5) DEPLOYMENT_PROFILE="extreme"; PROFILE_DESC="Extreme Performance" ;;
esac

echo "Deployment Profile: $DEPLOYMENT_PROFILE ($PROFILE_DESC) [RAM tier=$ram_tier CPU tier=$cpu_tier]"

# BIRD/OS memory reservation (excluded from hugepages allocation)
if [ $TOTAL_RAM -lt 4096 ]; then
    BIRD_OS_RESERVE_MB=512
elif [ $TOTAL_RAM -lt 16384 ]; then
    BIRD_OS_RESERVE_MB=1024
elif [ $TOTAL_RAM -lt 32768 ]; then
    BIRD_OS_RESERVE_MB=2048
elif [ $TOTAL_RAM -lt 65536 ]; then
    BIRD_OS_RESERVE_MB=4096
elif [ $TOTAL_RAM -lt 131072 ]; then
    BIRD_OS_RESERVE_MB=8192
else
    BIRD_OS_RESERVE_MB=16384
fi
echo "BIRD/OS memory reserve: ${BIRD_OS_RESERVE_MB}MB"

declare -A SOCKET_MEM

for node in $(seq 0 $((NUMA_NODES-1))); do
    node_bandwidth=${NUMA_BANDWIDTH[$node]}
    node_nic_count=${NUMA_NIC_COUNT[$node]}
    
    case "$DEPLOYMENT_PROFILE" in
        micro)   base_mem=256; per_nic_mem=64; per_gbps_mem=1 ;;
        minimal) base_mem=512; per_nic_mem=128; per_gbps_mem=2 ;;
        small)   base_mem=1024; per_nic_mem=256; per_gbps_mem=4 ;;
        medium)  base_mem=2048; per_nic_mem=512; per_gbps_mem=8 ;;
        large)   base_mem=4096; per_nic_mem=1024; per_gbps_mem=16 ;;
        extreme) base_mem=8192; per_nic_mem=2048; per_gbps_mem=32 ;;
    esac
    
    bandwidth_gb=$((node_bandwidth / 1000))
    calculated_mem=$((base_mem + (node_nic_count * per_nic_mem) + (bandwidth_gb * per_gbps_mem)))
    
    power=1
    while [ $power -lt $calculated_mem ]; do
        power=$((power * 2))
    done
    calculated_mem=$power
    
    [ $calculated_mem -lt 512 ] && calculated_mem=512
    
    max_node_mem=$(( ${NUMA_MEM_MB[$node]} * 60 / 100 ))
    [ $calculated_mem -gt $max_node_mem ] && calculated_mem=$max_node_mem
    
    SOCKET_MEM[$node]=$calculated_mem
    echo "NUMA $node socket-mem: ${calculated_mem}MB"
done

SOCKET_MEM_STR=""
for node in $(seq 0 $((NUMA_NODES-1))); do
    [ -n "$SOCKET_MEM_STR" ] && SOCKET_MEM_STR="${SOCKET_MEM_STR},"
    SOCKET_MEM_STR="${SOCKET_MEM_STR}${SOCKET_MEM[$node]}"
done

total_queues=0
for PCI in $PCI_DEVICES; do
    total_queues=$((total_queues + ${NIC_QUEUES[$PCI]}))
done

bandwidth_gbps=$((TOTAL_BANDWIDTH / 1000))
base_buffers=$((total_queues * 2048))
bandwidth_buffers=$((bandwidth_gbps * 1024))

if [ $MAX_NIC_SPEED -ge 100000 ]; then
    burst_factor=4
elif [ $MAX_NIC_SPEED -ge 40000 ]; then
    burst_factor=2
else
    burst_factor=1
fi
bandwidth_buffers=$((bandwidth_buffers * burst_factor))

if [ $base_buffers -gt $bandwidth_buffers ]; then
    BUFFERS_PER_NUMA=$base_buffers
else
    BUFFERS_PER_NUMA=$bandwidth_buffers
fi

case "$DEPLOYMENT_PROFILE" in
    micro)   min_buffers=8192 ;;
    minimal) min_buffers=16384 ;;
    small)   min_buffers=32768 ;;
    medium)  min_buffers=65536 ;;
    large)   min_buffers=131072 ;;
    extreme) min_buffers=262144 ;;
esac

[ $BUFFERS_PER_NUMA -lt $min_buffers ] && BUFFERS_PER_NUMA=$min_buffers

power=1
while [ $power -lt $BUFFERS_PER_NUMA ]; do
    power=$((power * 2))
done
BUFFERS_PER_NUMA=$power

max_buffers=2097152
[ $BUFFERS_PER_NUMA -gt $max_buffers ] && BUFFERS_PER_NUMA=$max_buffers

echo "Buffers: $BUFFERS_PER_NUMA per-numa"

case "$DEPLOYMENT_PROFILE" in
    micro)   base_heap=256 ;;
    minimal) base_heap=512 ;;
    small)   base_heap=1024 ;;
    medium)  base_heap=2048 ;;
    large)   base_heap=4096 ;;
    extreme) base_heap=8192 ;;
esac

if [ $MAX_NIC_SPEED -ge 100000 ]; then
    feature_heap=4096
elif [ $MAX_NIC_SPEED -ge 40000 ]; then
    feature_heap=2048
elif [ $MAX_NIC_SPEED -ge 10000 ]; then
    feature_heap=1024
else
    feature_heap=512
fi

HEAP_SIZE_MB=$((base_heap + feature_heap))

power=1
while [ $power -lt $HEAP_SIZE_MB ]; do
    power=$((power * 2))
done
HEAP_SIZE_MB=$power

max_heap=65536
[ $HEAP_SIZE_MB -gt $max_heap ] && HEAP_SIZE_MB=$max_heap

echo "Heap: ${HEAP_SIZE_MB}MB"

# Core reservation: core 0 = OS+BIRD, core 1 = VPP main, core 2+ = workers
if [ $PHYSICAL_CORES -le 2 ]; then
    MAIN_CORE=0
    WORKER_CORES=1
elif [ $PHYSICAL_CORES -le 3 ]; then
    MAIN_CORE=1
    WORKER_CORES=1
else
    MAIN_CORE=1
    if [ $NUMA_NODES -gt 1 ] && [ $IS_VM -eq 0 ]; then
        # Dual+ socket: core 0=OS, core 1=VPP main on NUMA0, 1 core per extra NUMA for OS
        WORKER_CORES=$((PHYSICAL_CORES - 2 - (NUMA_NODES - 1)))
    else
        # Single socket: core 0=OS, core 1=VPP main
        WORKER_CORES=$((PHYSICAL_CORES - 2))
    fi
fi

[ $WORKER_CORES -lt 1 ] && WORKER_CORES=1

MAX_VPP_WORKERS=62
if [ $WORKER_CORES -gt $MAX_VPP_WORKERS ]; then
    echo "Note: Limiting workers from $WORKER_CORES to $MAX_VPP_WORKERS"
    WORKER_CORES=$MAX_VPP_WORKERS
fi

echo "CPU: $PHYSICAL_CORES physical cores, $NUMA_NODES NUMA, main=$MAIN_CORE, workers=$WORKER_CORES"

declare -A WORKERS_PER_NUMA
declare -A NUMA_WORKER_START
declare -A NUMA_AVAILABLE_WORKERS

if [ $NUMA_NODES -gt 1 ] && [ $IS_VM -eq 0 ]; then
    total_bw=0
    for node in $(seq 0 $((NUMA_NODES-1))); do
        total_bw=$((total_bw + ${NUMA_BANDWIDTH[$node]}))
    done
    
    remaining_workers=$WORKER_CORES
    
    if [ $total_bw -eq 0 ]; then
        for node in $(seq 0 $((NUMA_NODES-1))); do
            WORKERS_PER_NUMA[$node]=$((WORKER_CORES / NUMA_NODES))
        done
        WORKERS_PER_NUMA[0]=$((WORKERS_PER_NUMA[0] + WORKER_CORES % NUMA_NODES))
    else
        for node in $(seq 0 $((NUMA_NODES-1))); do
            node_bw=${NUMA_BANDWIDTH[$node]}
            if [ $node_bw -gt 0 ]; then
                node_workers=$(( (WORKER_CORES * node_bw) / total_bw ))
                [ $node_workers -lt 1 ] && node_workers=1
            else
                node_workers=0
            fi
            WORKERS_PER_NUMA[$node]=$node_workers
            remaining_workers=$((remaining_workers - node_workers))
        done
        
        for node in $(seq 0 $((NUMA_NODES-1))); do
            if [ $remaining_workers -gt 0 ] && [ ${NUMA_BANDWIDTH[$node]} -gt 0 ]; then
                WORKERS_PER_NUMA[$node]=$((WORKERS_PER_NUMA[$node] + remaining_workers))
                remaining_workers=0
                break
            fi
        done
    fi
    
    for node in $(seq 0 $((NUMA_NODES-1))); do
        echo "NUMA $node: ${WORKERS_PER_NUMA[$node]} workers allocated"
    done
    
    WORKER_LIST=""
    current_worker_id=0
    
    if [ $HT_ENABLED -eq 1 ]; then
        for node in $(seq 0 $((NUMA_NODES-1))); do
            NUMA_WORKER_START[$node]=$current_worker_id
            node_workers=${WORKERS_PER_NUMA[$node]}
            [ $node_workers -eq 0 ] && continue
            
            phys_cores="${NUMA_PHYSICAL_CORES[$node]}"
            core_array=($(echo "$phys_cores" | tr ',' ' '))

            if [ $node -eq 0 ]; then
                skip_count=2
            else
                skip_count=1
            fi
            added=0
            for core in "${core_array[@]}"; do
                if [ $skip_count -gt 0 ]; then
                    skip_count=$((skip_count - 1))
                    continue
                fi
                [ $added -ge $node_workers ] && break
                [ -n "$WORKER_LIST" ] && WORKER_LIST="${WORKER_LIST},"
                WORKER_LIST="${WORKER_LIST}${core}"
                added=$((added + 1))
                current_worker_id=$((current_worker_id + 1))
            done
            NUMA_AVAILABLE_WORKERS[$node]=$added
        done
    else
        for node in $(seq 0 $((NUMA_NODES-1))); do
            NUMA_WORKER_START[$node]=$current_worker_id
            node_workers=${WORKERS_PER_NUMA[$node]}
            [ $node_workers -eq 0 ] && continue
            
            node_start=${NUMA_CPUS_START[$node]}
            node_end=${NUMA_CPUS_END[$node]}
            
            if [ $node -eq 0 ]; then
                worker_start=$((node_start + 2))
            else
                worker_start=$((node_start + 1))
            fi

            worker_end=$((worker_start + node_workers - 1))
            [ $worker_end -gt $node_end ] && worker_end=$node_end

            actual_workers=$((worker_end - worker_start + 1))
            [ $actual_workers -lt 0 ] && actual_workers=0
            
            if [ $worker_start -le $worker_end ]; then
                [ -n "$WORKER_LIST" ] && WORKER_LIST="${WORKER_LIST},"
                if [ $worker_start -eq $worker_end ]; then
                    WORKER_LIST="${WORKER_LIST}${worker_start}"
                else
                    WORKER_LIST="${WORKER_LIST}${worker_start}-${worker_end}"
                fi
                current_worker_id=$((current_worker_id + actual_workers))
            fi
            NUMA_AVAILABLE_WORKERS[$node]=$actual_workers
        done
    fi
    echo "Workers: $WORKER_LIST"
else
    NUMA_WORKER_START[0]=0
    
    if [ $HT_ENABLED -eq 1 ]; then
        phys_cores="${NUMA_PHYSICAL_CORES[0]}"
        core_array=($(echo "$phys_cores" | tr ',' ' '))

        WORKER_LIST=""
        added=0
        for core in "${core_array[@]}"; do
            [ "$core" = "0" ] && continue
            [ "$core" = "$MAIN_CORE" ] && continue
            [ $added -ge $WORKER_CORES ] && break
            [ -n "$WORKER_LIST" ] && WORKER_LIST="${WORKER_LIST},"
            WORKER_LIST="${WORKER_LIST}${core}"
            added=$((added + 1))
        done
        NUMA_AVAILABLE_WORKERS[0]=$added
    else
        worker_start=$((MAIN_CORE + 1))
        worker_end=$((worker_start + WORKER_CORES - 1))
        
        if [ $worker_start -eq $worker_end ]; then
            WORKER_LIST="$worker_start"
        else
            WORKER_LIST="${worker_start}-${worker_end}"
        fi
        NUMA_AVAILABLE_WORKERS[0]=$WORKER_CORES
    fi
    WORKERS_PER_NUMA[0]=$WORKER_CORES
    echo "Workers: $WORKER_LIST"
fi

get_ideal_workers() {
    local speed=$1
    case $speed in
        400000) echo 16 ;;
        200000) echo 12 ;;
        100000) echo 8 ;;
        50000)  echo 6 ;;
        40000)  echo 4 ;;
        25000)  echo 2 ;;
        10000)  echo 1 ;;
        2500)   echo 1 ;;
        *)      echo 0 ;;
    esac
}

declare -A NUMA_NEXT_WORKER
declare -A NUMA_1G_WORKER
for node in $(seq 0 $((NUMA_NODES-1))); do
    NUMA_NEXT_WORKER[$node]=${NUMA_WORKER_START[$node]}
    NUMA_1G_WORKER[$node]=-1
done

declare -A NIC_WORKER_LIST

for PCI in $PCI_DEVICES; do
    nic_speed=${NIC_SPEEDS[$PCI]}
    nic_numa=${NIC_NUMA[$PCI]}
    
    ideal_workers=$(get_ideal_workers $nic_speed)
    available=${NUMA_AVAILABLE_WORKERS[$nic_numa]}
    next_worker=${NUMA_NEXT_WORKER[$nic_numa]}
    numa_start=${NUMA_WORKER_START[$nic_numa]}
    numa_end=$((numa_start + available - 1))
    
    if [ $nic_speed -le 1000 ]; then
        if [ ${NUMA_1G_WORKER[$nic_numa]} -eq -1 ]; then
            if [ $next_worker -le $numa_end ]; then
                NUMA_1G_WORKER[$nic_numa]=$next_worker
                NUMA_NEXT_WORKER[$nic_numa]=$((next_worker + 1))
            fi
        fi
        NIC_WORKER_LIST[$PCI]="${NUMA_1G_WORKER[$nic_numa]}"
    else
        remaining=$((numa_end - next_worker + 1))
        [ $remaining -lt 0 ] && remaining=0
        
        if [ $ideal_workers -gt $remaining ]; then
            actual_workers=$remaining
            echo "WARNING: ${NIC_VPP_NAME[$PCI]} assigned $actual_workers workers (ideal: $ideal_workers)"
        else
            actual_workers=$ideal_workers
        fi
        
        if [ $actual_workers -gt 0 ]; then
            worker_end=$((next_worker + actual_workers - 1))
            if [ $next_worker -eq $worker_end ]; then
                NIC_WORKER_LIST[$PCI]="$next_worker"
            else
                NIC_WORKER_LIST[$PCI]="${next_worker}-${worker_end}"
            fi
            NUMA_NEXT_WORKER[$nic_numa]=$((worker_end + 1))
        else
            NIC_WORKER_LIST[$PCI]=""
        fi
    fi
    
    workers_str=${NIC_WORKER_LIST[$PCI]}
    [ -z "$workers_str" ] && workers_str="none"
    echo "Interface ${NIC_VPP_NAME[$PCI]}: workers $workers_str"
done

case "$DEPLOYMENT_PROFILE" in
    micro)   base_statseg=64 ;;
    minimal) base_statseg=128 ;;
    small)   base_statseg=256 ;;
    medium)  base_statseg=512 ;;
    large)   base_statseg=1024 ;;
    extreme) base_statseg=2048 ;;
esac

worker_statseg=$((WORKER_CORES * 8))
nic_statseg=$((NIC_COUNT * 16))

STATSEG_SIZE=$((base_statseg + worker_statseg + nic_statseg))

power=1
while [ $power -lt $STATSEG_SIZE ]; do
    power=$((power * 2))
done
STATSEG_SIZE=$power

[ $STATSEG_SIZE -lt 64 ] && STATSEG_SIZE=64

max_statseg=4096
[ $STATSEG_SIZE -gt $max_statseg ] && STATSEG_SIZE=$max_statseg

BUFFER_SIZE_BYTES=2176
BUFFER_MEM_MB=$(( (BUFFERS_PER_NUMA * BUFFER_SIZE_BYTES * NUMA_NODES) / (1024 * 1024) ))

total_socket_mem=0
for node in $(seq 0 $((NUMA_NODES-1))); do
    total_socket_mem=$((total_socket_mem + ${SOCKET_MEM[$node]}))
done

API_MEM=256
OVERHEAD_PERCENT=25
BASE_MEM=$((HEAP_SIZE_MB + BUFFER_MEM_MB + STATSEG_SIZE + API_MEM + total_socket_mem))
OVERHEAD_MB=$(( (BASE_MEM * OVERHEAD_PERCENT) / 100 ))
TOTAL_HUGE_MEM_MB=$((BASE_MEM + OVERHEAD_MB))

NR_HUGEPAGES=$((TOTAL_HUGE_MEM_MB / 2))

case "$DEPLOYMENT_PROFILE" in
    micro)   min_hugepages=256 ;;
    minimal) min_hugepages=512 ;;
    small)   min_hugepages=1024 ;;
    medium)  min_hugepages=2048 ;;
    large)   min_hugepages=4096 ;;
    extreme) min_hugepages=8192 ;;
esac

[ $NR_HUGEPAGES -lt $min_hugepages ] && NR_HUGEPAGES=$min_hugepages

AVAILABLE_FOR_VPP=$((FREE_RAM - BIRD_OS_RESERVE_MB))
[ $AVAILABLE_FOR_VPP -lt 512 ] && AVAILABLE_FOR_VPP=512
MAX_HUGEPAGES=$(( (AVAILABLE_FOR_VPP * 70 / 100) / 2 ))
[ $NR_HUGEPAGES -gt $MAX_HUGEPAGES ] && NR_HUGEPAGES=$MAX_HUGEPAGES

power=1
while [ $power -lt $NR_HUGEPAGES ]; do
    power=$((power * 2))
done
NR_HUGEPAGES=$power

# Validate socket-mem fits within hugepages
TOTAL_HUGEPAGE_MB=$((NR_HUGEPAGES * 2))
total_socket_req=0
for node in $(seq 0 $((NUMA_NODES-1))); do
    total_socket_req=$((total_socket_req + ${SOCKET_MEM[$node]}))
done
if [ $total_socket_req -gt $TOTAL_HUGEPAGE_MB ]; then
    echo "WARNING: socket-mem (${total_socket_req}MB) > hugepages (${TOTAL_HUGEPAGE_MB}MB), reducing"
    for node in $(seq 0 $((NUMA_NODES-1))); do
        max_per_node=$((TOTAL_HUGEPAGE_MB / NUMA_NODES))
        [ ${SOCKET_MEM[$node]} -gt $max_per_node ] && SOCKET_MEM[$node]=$max_per_node
    done
    SOCKET_MEM_STR=""
    for node in $(seq 0 $((NUMA_NODES-1))); do
        [ -n "$SOCKET_MEM_STR" ] && SOCKET_MEM_STR="${SOCKET_MEM_STR},"
        SOCKET_MEM_STR="${SOCKET_MEM_STR}${SOCKET_MEM[$node]}"
    done
fi

VM_MAX_MAP_COUNT=$((NR_HUGEPAGES * 3 + 2048))
[ $VM_MAX_MAP_COUNT -lt 65536 ] && VM_MAX_MAP_COUNT=65536

KERNEL_SHMMAX=$((NR_HUGEPAGES * 2 * 1024 * 1024))

case "$DEPLOYMENT_PROFILE" in
    micro|minimal) NETLINK_MEM=67108864 ;;
    small)         NETLINK_MEM=134217728 ;;
    medium)        NETLINK_MEM=268435456 ;;
    large)         NETLINK_MEM=536870912 ;;
    extreme)       NETLINK_MEM=1073741824 ;;
esac

cat > /etc/sysctl.d/80-vpp.conf <<EOFSYSCTL
vm.nr_hugepages=$NR_HUGEPAGES
vm.max_map_count=$VM_MAX_MAP_COUNT
vm.hugetlb_shm_group=0
kernel.shmmax=$KERNEL_SHMMAX
EOFSYSCTL

cat > /etc/sysctl.d/81-vpp-netlink.conf <<EOFNETLINK
net.core.rmem_default=$NETLINK_MEM
net.core.wmem_default=$NETLINK_MEM
net.core.rmem_max=$((NETLINK_MEM * 2))
net.core.wmem_max=$((NETLINK_MEM * 2))
net.core.netdev_max_backlog=300000
net.core.netdev_budget=50000
net.core.netdev_budget_usecs=8000
net.core.somaxconn=65535
net.core.optmem_max=67108864
net.ipv4.tcp_max_syn_backlog=65535
net.ipv4.tcp_mem=67108864 134217728 268435456
net.ipv4.udp_mem=67108864 134217728 268435456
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
kernel.sched_min_granularity_ns=10000000
kernel.sched_wakeup_granularity_ns=15000000
kernel.sched_migration_cost_ns=5000000
kernel.sched_autogroup_enabled=0
kernel.numa_balancing=0
vm.zone_reclaim_mode=0
vm.swappiness=10
vm.dirty_ratio=40
vm.dirty_background_ratio=10
vm.vfs_cache_pressure=50
EOFPERF

sysctl -p -f /etc/sysctl.d/80-vpp.conf >/dev/null 2>&1
sysctl -p -f /etc/sysctl.d/81-vpp-netlink.conf >/dev/null 2>&1
sysctl -p -f /etc/sysctl.d/82-vpp-performance.conf >/dev/null 2>&1

if [ "$DEPLOYMENT_PROFILE" = "micro" ] || [ "$DEPLOYMENT_PROFILE" = "minimal" ]; then
    SCHEDULER_POLICY=""
    SCHEDULER_PRIORITY=""
else
    SCHEDULER_POLICY="rr"
    SCHEDULER_PRIORITY=10
fi

case "$DEPLOYMENT_PROFILE" in
    micro|minimal) RX_DESC=1024; TX_DESC=1024 ;;
    small)         RX_DESC=2048; TX_DESC=2048 ;;
    medium)        RX_DESC=4096; TX_DESC=4096 ;;
    large|extreme) RX_DESC=4096; TX_DESC=4096 ;;
esac

modprobe vfio-pci 2>/dev/null || true
modprobe uio_pci_generic 2>/dev/null || true

if [ -d /sys/module/vfio ]; then
    echo 1 > /sys/module/vfio/parameters/enable_unsafe_noiommu_mode 2>/dev/null || true
fi

bind_to_dpdk() {
    local PCI_ADDR=$1
    local IFACE=""
    
    for net in /sys/bus/pci/devices/$PCI_ADDR/net/*; do
        [ -d "$net" ] && IFACE=$(basename "$net") && break
    done
    
    local CURRENT_DRIVER=""
    [ -L "/sys/bus/pci/devices/$PCI_ADDR/driver" ] && \
        CURRENT_DRIVER=$(basename $(readlink /sys/bus/pci/devices/$PCI_ADDR/driver))
    
    case "$CURRENT_DRIVER" in
        mlx4_core|mlx5_core) return 0 ;;
    esac
    
    [ -n "$IFACE" ] && ip link set "$IFACE" down 2>/dev/null || true
    
    [ "$CURRENT_DRIVER" = "vfio-pci" ] || [ "$CURRENT_DRIVER" = "uio_pci_generic" ] && return 0
    
    [ -n "$CURRENT_DRIVER" ] && {
        echo "$PCI_ADDR" > /sys/bus/pci/devices/$PCI_ADDR/driver/unbind 2>/dev/null || true
        sleep 0.3
    }
    
    local VENDOR_ID=$(cat /sys/bus/pci/devices/$PCI_ADDR/vendor 2>/dev/null | sed 's/0x//')
    local DEVICE_ID=$(cat /sys/bus/pci/devices/$PCI_ADDR/device 2>/dev/null | sed 's/0x//')
    
    if [ -d /sys/bus/pci/drivers/vfio-pci ]; then
        echo "$VENDOR_ID $DEVICE_ID" > /sys/bus/pci/drivers/vfio-pci/new_id 2>/dev/null || true
        echo "$PCI_ADDR" > /sys/bus/pci/drivers/vfio-pci/bind 2>/dev/null || {
            echo "$VENDOR_ID $DEVICE_ID" > /sys/bus/pci/drivers/uio_pci_generic/new_id 2>/dev/null || true
            echo "$PCI_ADDR" > /sys/bus/pci/drivers/uio_pci_generic/bind 2>/dev/null || true
        }
    else
        echo "$VENDOR_ID $DEVICE_ID" > /sys/bus/pci/drivers/uio_pci_generic/new_id 2>/dev/null || true
        echo "$PCI_ADDR" > /sys/bus/pci/drivers/uio_pci_generic/bind 2>/dev/null || true
    fi
}

for PCI in $PCI_DEVICES; do
    bind_to_dpdk "$PCI"
done

[ -f "$CONF" ] && cp "$CONF" "${CONF}.backup.$(date +%Y%m%d%H%M%S)"

NUM_MBUFS=$((BUFFERS_PER_NUMA * NUMA_NODES * 2))
[ $NUM_MBUFS -lt 65536 ] && NUM_MBUFS=65536
[ $NUM_MBUFS -gt 1048576 ] && NUM_MBUFS=1048576

cp "$TEMPLATE" "$CONF"

if [ $IS_VM -eq 1 ]; then
    sed -i '/gid vpp/a\  poll-sleep-usec 100' "$CONF"
fi

CPU_SECTION="cpu {
  main-core $MAIN_CORE
  corelist-workers $WORKER_LIST"
[ -n "$SCHEDULER_POLICY" ] && CPU_SECTION="$CPU_SECTION
  scheduler-policy $SCHEDULER_POLICY
  scheduler-priority $SCHEDULER_PRIORITY"
CPU_SECTION="$CPU_SECTION
}"

MEMORY_SECTION="memory {
  main-heap-size ${HEAP_SIZE_MB}M
  main-heap-page-size default-hugepage
}"

STATSEG_SECTION="statseg {
  size ${STATSEG_SIZE}M
  page-size default-hugepage
  per-node-counters on
}"

BUFFERS_SECTION="buffers {
  buffers-per-numa ${BUFFERS_PER_NUMA}
  default data-size 2048
  page-size default-hugepage
}"

DPDK_SECTION="dpdk {
  socket-mem $SOCKET_MEM_STR"
[ $IS_VM -eq 0 ] && DPDK_SECTION="$DPDK_SECTION
  num-mbufs $NUM_MBUFS"

for PCI in $PCI_DEVICES; do
    nic_speed=${NIC_SPEEDS[$PCI]}
    nic_name=${NIC_VPP_NAME[$PCI]}
    nic_workers=${NIC_WORKER_LIST[$PCI]}
    
    if [ $nic_speed -ge 100000 ]; then
        nic_rx_desc=8192
        nic_tx_desc=8192
        nic_queues=16
    elif [ $nic_speed -ge 40000 ]; then
        nic_rx_desc=4096
        nic_tx_desc=4096
        nic_queues=8
    elif [ $nic_speed -ge 10000 ]; then
        nic_rx_desc=$RX_DESC
        nic_tx_desc=$TX_DESC
        nic_queues=4
    elif [ $nic_speed -ge 2500 ]; then
        nic_rx_desc=2048
        nic_tx_desc=2048
        nic_queues=2
    else
        nic_rx_desc=1024
        nic_tx_desc=1024
        nic_queues=1
    fi
    
    if [ -n "$nic_workers" ] && [ "$nic_workers" != "-1" ]; then
        worker_count=0
        if echo "$nic_workers" | grep -q "-"; then
            w_start=$(echo "$nic_workers" | cut -d'-' -f1)
            w_end=$(echo "$nic_workers" | cut -d'-' -f2)
            worker_count=$((w_end - w_start + 1))
        else
            worker_count=1
        fi
        [ $nic_queues -gt $worker_count ] && nic_queues=$worker_count
    fi
    
    [ $nic_queues -lt 1 ] && nic_queues=1
    
    DPDK_SECTION="$DPDK_SECTION
  dev $PCI {
    name $nic_name"
    [ -n "$nic_workers" ] && [ "$nic_workers" != "-1" ] && DPDK_SECTION="$DPDK_SECTION
    workers $nic_workers"
    DPDK_SECTION="$DPDK_SECTION
    num-rx-queues $nic_queues
    num-tx-queues $nic_queues
    num-rx-desc $nic_rx_desc
    num-tx-desc $nic_tx_desc
  }"
done

DPDK_SECTION="$DPDK_SECTION
}"

DYNAMIC_SECTIONS="$CPU_SECTION

$MEMORY_SECTION

$STATSEG_SECTION

$BUFFERS_SECTION
"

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

if [ "$DEPLOYMENT_PROFILE" != "minimal" ] && [ "$DEPLOYMENT_PROFILE" != "micro" ]; then
    if [ $IS_VM -eq 1 ]; then
        ACL_HEAP="64M"
    elif [ "$DEPLOYMENT_PROFILE" = "large" ] || [ "$DEPLOYMENT_PROFILE" = "extreme" ]; then
        ACL_HEAP="1G"
    else
        ACL_HEAP="256M"
    fi
    
    cat >> "$CONF" <<EOF

acl-plugin {
  connection hash buckets 65536
  connection hash memory $ACL_HEAP
  connection count max 500000
  hash lookup heap size $ACL_HEAP
  use tuple merge 1
}
EOF
fi

if [ "$DEPLOYMENT_PROFILE" != "micro" ] && [ "$DEPLOYMENT_PROFILE" != "minimal" ]; then
    IRQ_TARGET_CORE=0
    
    IRQ_SCRIPT="/usr/local/bin/vpp-irq-affinity.sh"
    
    cat > "$IRQ_SCRIPT" <<'EOFIRQSCRIPT'
#!/bin/bash
TARGET_CORE=${1:-0}

for pci_dir in /sys/bus/pci/devices/*; do
    [ -d "$pci_dir" ] || continue
    pci=$(basename "$pci_dir")
    
    driver_link="$pci_dir/driver"
    [ -L "$driver_link" ] || continue
    driver=$(basename $(readlink "$driver_link"))
    
    [ "$driver" = "vfio-pci" ] || [ "$driver" = "uio_pci_generic" ] || continue
    
    bus_id=$(echo $pci | cut -d':' -f2-)
    irq_nums=$(grep "$bus_id" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' ')
    
    for irq in $irq_nums; do
        [ -n "$irq" ] && [ -d "/proc/irq/$irq" ] && {
            echo $TARGET_CORE > /proc/irq/$irq/smp_affinity_list 2>/dev/null
        }
    done
done
EOFIRQSCRIPT
    
    chmod +x "$IRQ_SCRIPT"
    "$IRQ_SCRIPT" $IRQ_TARGET_CORE
    
    cat > /etc/systemd/system/vpp-irq-affinity.service <<EOFIRQSVC
[Unit]
Description=VPP IRQ Affinity Tuning
After=network-pre.target
Before=vpp.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$IRQ_SCRIPT $IRQ_TARGET_CORE

[Install]
WantedBy=multi-user.target
EOFIRQSVC
    
    systemctl daemon-reload
    systemctl enable vpp-irq-affinity.service >/dev/null 2>&1
fi

REBOOT_REQUIRED=0

if [ "$DEPLOYMENT_PROFILE" != "micro" ] && [ "$DEPLOYMENT_PROFILE" != "minimal" ]; then
    if [ $PHYSICAL_CORES -ge 4 ] && [ $IS_VM -eq 0 ]; then
        if [ $NUMA_NODES -gt 1 ]; then
            ISOLATE_RANGES=""
            for node in $(seq 0 $((NUMA_NODES-1))); do
                node_start=${NUMA_CPUS_START[$node]}
                node_end=${NUMA_CPUS_END[$node]}
                
                if [ $node -eq 0 ]; then
                    iso_start=$((node_start + 2))
                else
                    iso_start=$((node_start + 1))
                fi
                
                if [ $iso_start -lt $node_end ]; then
                    [ -n "$ISOLATE_RANGES" ] && ISOLATE_RANGES="${ISOLATE_RANGES},"
                    ISOLATE_RANGES="${ISOLATE_RANGES}${iso_start}-${node_end}"
                fi
            done
        else
            iso_start=2
            iso_end=$((LOGICAL_CORES - 1))
            [ $iso_start -lt $iso_end ] && ISOLATE_RANGES="${iso_start}-${iso_end}"
        fi
        
        if [ -n "$ISOLATE_RANGES" ]; then
            if ! grep -q "isolcpus=" /etc/default/grub 2>/dev/null; then
                cp /etc/default/grub /etc/default/grub.backup.$(date +%Y%m%d%H%M%S)
                
                sed -i "s/^GRUB_CMDLINE_LINUX=\"/GRUB_CMDLINE_LINUX=\"isolcpus=${ISOLATE_RANGES} nohz_full=${ISOLATE_RANGES} rcu_nocbs=${ISOLATE_RANGES} /" /etc/default/grub
                
                update-grub >/dev/null 2>&1
                
                REBOOT_REQUIRED=1
                echo "CPU isolation configured: $ISOLATE_RANGES (reboot required)"
            fi
        fi
    fi
fi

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

ACTUAL_WORKERS=$(echo "$WORKER_LIST" | tr ',' '\n' | while read range; do
    if echo "$range" | grep -q '-'; then
        start=$(echo "$range" | cut -d'-' -f1)
        end=$(echo "$range" | cut -d'-' -f2)
        echo $((end - start + 1))
    else
        echo 1
    fi
done | awk '{sum+=$1} END {print sum}')

echo ""
echo "VPP Configuration Summary"
echo "Profile: $DEPLOYMENT_PROFILE"
if [ $HT_ENABLED -eq 1 ]; then
    echo "CPU: $PHYSICAL_CORES physical ($LOGICAL_CORES logical), $NUMA_NODES NUMA"
else
    echo "CPU: $CPU_CORES cores, $NUMA_NODES NUMA"
fi
echo "Main: core $MAIN_CORE"
echo "Workers: $WORKER_LIST ($ACTUAL_WORKERS total)"
echo "Memory: socket-mem $SOCKET_MEM_STR MB, heap ${HEAP_SIZE_MB}MB"
echo "Buffers: $BUFFERS_PER_NUMA per-numa, hugepages $NR_HUGEPAGES"
echo "NICs: $NIC_COUNT interfaces"
for PCI in $PCI_DEVICES; do
    echo "  ${NIC_VPP_NAME[$PCI]} -> ${NIC_LINUX_NAME[$PCI]} (workers: ${NIC_WORKER_LIST[$PCI]:-shared})"
done
[ -n "$SCHEDULER_POLICY" ] && echo "Scheduler: $SCHEDULER_POLICY"
[ $REBOOT_REQUIRED -eq 1 ] && echo "Note: Reboot required for CPU isolation"
echo "Done at $(date)"

exit 0
