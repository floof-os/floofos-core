#!/bin/bash

NIC_DIR="/run/floofos/nic"
NIC_SPEED_DIR="/run/floofos/nic-speed"
mkdir -p "$NIC_DIR" "$NIC_SPEED_DIR"

NOIOMMU="/sys/module/vfio/parameters/enable_unsafe_noiommu_mode"

IOMMU=0
for GROUP in /sys/kernel/iommu_groups/[0-9]*; do
    [ -d "$GROUP" ] && IOMMU=1 && break
done

modprobe vfio-pci 2>/dev/null || true
if [ $IOMMU -eq 1 ]; then
    TARGETS="vfio-pci"
    [ -e "$NOIOMMU" ] && echo N > "$NOIOMMU" 2>/dev/null
else
    TARGETS="vfio-pci uio_pci_generic"
    modprobe uio_pci_generic 2>/dev/null || true
    [ -e "$NOIOMMU" ] && echo Y > "$NOIOMMU" 2>/dev/null
fi

udevadm settle --timeout=30 2>/dev/null || true

nic_max_speed() {
    ethtool "$1" 2>/dev/null | awk '
        /Supported link modes:/ { block = 1 }
        block && !/Supported link modes:/ && /:/ { block = 0 }
        block {
            line = $0
            while (match(line, /[0-9]+base/)) {
                value = substr(line, RSTART, RLENGTH - 4) + 0
                if (value > max) max = value
                line = substr(line, RSTART + RLENGTH)
            }
        }
        /^[ \t]*Speed: [0-9]+Mb\/s/ { current = $2 + 0 }
        END {
            if (max > 0) print max
            else if (current > 0) print current
        }
    '
}

ethtool_max() {
    ethtool "$1" "$2" 2>/dev/null | awk -v key="$3:" '
        /^Pre-set maximums/ { block = 1; next }
        /^Current hardware settings/ { block = 0 }
        block && $1 == key && $2 ~ /^[0-9]+$/ { print $2; exit }
    '
}

nic_iface() {
    local NET
    for NET in "$1"/net/* "$1"/virtio*/net/*; do
        [ -d "$NET" ] && basename "$NET" && return
    done
}

current_driver() {
    [ -L "$1/driver" ] && basename "$(readlink "$1/driver")"
}

unsupported_driver() {
    case "$1" in
        tg3|bnx2x|sfc|sfc_siena|be2net|qlcnic|netxen_nic) return 0 ;;
    esac
    return 1
}

save_capabilities() {
    local PCI=$1 IFACE=$2 DRIVER=$3
    local SPEED=$(nic_max_speed "$IFACE")
    [ -n "$SPEED" ] && echo "$SPEED" > "$NIC_SPEED_DIR/$PCI"
    local COMBINED=$(ethtool_max -l "$IFACE" Combined)
    local RX_CHANNELS=$(ethtool_max -l "$IFACE" RX)
    local QUEUES=${COMBINED:-0}
    [ "${RX_CHANNELS:-0}" -gt "$QUEUES" ] && QUEUES=$RX_CHANNELS
    {
        echo "driver=$DRIVER"
        [ "$QUEUES" -gt 0 ] && echo "max_queues=$QUEUES"
        echo "max_rx_desc=$(ethtool_max -g "$IFACE" RX)"
        echo "max_tx_desc=$(ethtool_max -g "$IFACE" TX)"
    } > "$NIC_DIR/$PCI"
}

bind_to_dpdk() {
    local PCI=$1
    local DEV="/sys/bus/pci/devices/$PCI"
    local DRIVER=$(current_driver "$DEV")
    local IFACE=$(nic_iface "$DEV")
    local TARGET

    if unsupported_driver "$DRIVER"; then
        echo "NIC $PCI: VPP has no driver for $DRIVER cards, left to Linux"
        return 0
    fi

    case "$DRIVER" in
        vfio-pci|uio_pci_generic)
            return 0
            ;;
        mlx4_core|mlx5_core)
            [ -n "$IFACE" ] && save_capabilities "$PCI" "$IFACE" "$DRIVER"
            modprobe ib_uverbs 2>/dev/null || true
            modprobe "${DRIVER%_core}_ib" 2>/dev/null || true
            return 0
            ;;
    esac

    if [ -n "$IFACE" ]; then
        save_capabilities "$PCI" "$IFACE" "$DRIVER"
        ip link set "$IFACE" down 2>/dev/null
    fi

    for TARGET in $TARGETS; do
        [ -d "/sys/bus/pci/drivers/$TARGET" ] || continue
        echo "$TARGET" > "$DEV/driver_override" 2>/dev/null || continue
        [ -L "$DEV/driver" ] && echo "$PCI" > "$DEV/driver/unbind" 2>/dev/null
        echo "$PCI" > "/sys/bus/pci/drivers/$TARGET/bind" 2>/dev/null
        [ "$(current_driver "$DEV")" = "$TARGET" ] && return 0
    done

    echo > "$DEV/driver_override" 2>/dev/null
    echo "$PCI" > /sys/bus/pci/drivers_probe 2>/dev/null
    echo "WARNING: $PCI could not be bound to $TARGETS"
    return 1
}

for DEV in /sys/bus/pci/devices/*; do
    case "$(cat "$DEV/class" 2>/dev/null)" in
        0x0200*)
            ;;
        0x0280*)
            IFACE=$(nic_iface "$DEV")
            [ -n "$IFACE" ] || continue
            [ -e "/sys/class/net/$IFACE/wireless" ] || [ -e "/sys/class/net/$IFACE/phy80211" ] && continue
            ;;
        *)
            continue
            ;;
    esac
    bind_to_dpdk "$(basename "$DEV")"
done

exit 0
