#!/usr/bin/env bash
#
# Re-establish the direct FPGA link config on the host NIC.
#
# The FPGA has no ARP, so the host needs a static IP on the board's subnet and
# a static neighbour (ARP) entry for the board. Values match the FPGA RTL:
#   host IP   = DST_IP  in outbound_tx_generator.sv (192.168.0.2)
#   board IP  = SRC_IP  in outbound_tx_generator.sv (192.168.0.1)
#   board MAC = SRC_MAC in tx_mac_core.sv           (00:0a:35:01:02:03)
# The host NIC's own MAC must match DST_MAC in commontrader_top.sv, or the
# board's OUCH frames are not addressed to it.
#
# macOS drops manual ifconfig IPs and static ARP entries whenever the USB
# Ethernet adapter re-enumerates or the link flaps, so this has to be re-run
# after every unplug/replug.
#
# Linux sets the address and a permanent neighbour entry with `ip`.
#
# WSL2 (mirrored networking): the address belongs to the Windows adapter, so
# run setup/net_setup.ps1 on Windows first. Linux still does its own L2
# resolution, so this script only adds the neighbour entry, on the interface
# that already holds the host IP (setup/README.md, step 1).
#
# Usage:  sudo ./net_setup.sh [interface]
#   macOS: interface defaults to en5 (the USB 10/100/1000 LAN adapter).
#   Linux: interface is required, unless one already holds the host IP.
#   WSL:   interface defaults to the one holding the host IP.
# An interface whose default route goes through the board's IP (a home network
# with the same addresses) is never picked by itself, only when you name it.
set -euo pipefail

HOST_IP="192.168.0.2"
NETMASK="255.255.255.0"
PREFIX_LEN=24
BOARD_IP="192.168.0.1"
BOARD_MAC="00:0a:35:01:02:03"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "This script configures the NIC and ARP table; re-run with sudo:" >&2
  echo "  sudo $0 ${1:-}" >&2
  exit 1
fi

# Interface that currently holds the host IP, if any (Linux / WSL). A home network
# whose router has the board's IP can hold the same host IP, so it is skipped.
iface_with_host_ip() {
  local iface
  for iface in $(ip -br -4 addr show | awk -v ip="${HOST_IP}/" 'index($0, ip) { sub(/@.*/, "", $1); print $1 }'); do
    if [[ -n "$(ip route show default via "$BOARD_IP" dev "$iface")" ]]; then
      echo "Skipping $iface: its default route goes through $BOARD_IP, so it is not the board's link." >&2
      continue
    fi
    echo "$iface"
    break
  done
  return 0
}

case "$(uname -s)" in
  Darwin)
    IFACE="${1:-en5}"
    echo "Configuring $IFACE -> $HOST_IP/$NETMASK, static ARP $BOARD_IP -> $BOARD_MAC"

    # Assign the host IP on the board's subnet.
    ifconfig "$IFACE" inet "$HOST_IP" netmask "$NETMASK"

    # Pin the board's MAC so the (ARP-less) FPGA is reachable without resolution.
    arp -s "$BOARD_IP" "$BOARD_MAC"

    echo
    echo "--- Result ---"
    ifconfig "$IFACE" | grep -E 'inet |status' || true
    arp -n "$BOARD_IP" || true
    echo
    echo "Link config applied. If 'status' is not 'active', check the cable."
    ;;

  Linux)
    if grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
      # WSL2, mirrored networking: the address comes from Windows.
      IFACE="${1:-$(iface_with_host_ip)}"
      if [[ -z "$IFACE" ]]; then
        echo "No WSL interface holds $HOST_IP." >&2
        echo "Run setup/net_setup.ps1 in an Administrator PowerShell first, and check that" >&2
        echo "WSL uses mirrored networking (setup/README.md, step 0)." >&2
        exit 1
      fi
      echo "WSL: static neighbour $BOARD_IP -> $BOARD_MAC on $IFACE (address managed by Windows)"
    else
      IFACE="${1:-$(iface_with_host_ip)}"
      if [[ -z "$IFACE" ]]; then
        echo "Name the interface the board is cabled to:  sudo $0 <interface>" >&2
        echo "Interfaces:" >&2
        ip -br link show >&2
        exit 1
      fi
      echo "Configuring $IFACE -> $HOST_IP/$PREFIX_LEN, static neighbour $BOARD_IP -> $BOARD_MAC"

      ip link set dev "$IFACE" up
      # replace: idempotent, safe to re-run after a replug.
      ip addr replace "$HOST_IP/$PREFIX_LEN" dev "$IFACE"
    fi

    # Pin the board's MAC so the (ARP-less) FPGA is reachable without resolution.
    ip neigh replace "$BOARD_IP" lladdr "$BOARD_MAC" dev "$IFACE" nud permanent

    echo
    echo "--- Result ---"
    ip -br addr show dev "$IFACE" || true
    ip neigh show "$BOARD_IP" dev "$IFACE" || true
    # The board only works at 1000 Mb/s (its only clock comes from the PHY).
    if speed=$(cat "/sys/class/net/$IFACE/speed" 2>/dev/null) && [[ "$speed" -gt 0 ]]; then
      echo "link speed: ${speed} Mb/s$([[ "$speed" -ne 1000 ]] && echo '  <-- must be 1000')"
    fi
    echo
    echo "Link config applied. The neighbour entry must show PERMANENT."
    ;;

  *)
    echo "Unsupported OS '$(uname -s)'. On Windows use setup/net_setup.ps1." >&2
    exit 1
    ;;
esac

echo "Test raw wire activity with:  sudo ping -f $BOARD_IP"
echo "(100% packet loss is expected -- the FPGA does not answer ICMP.)"
