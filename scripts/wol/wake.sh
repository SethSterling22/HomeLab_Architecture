#!/usr/bin/env bash
# scripts/wol/wake.sh
# Sends a magic packet to one or all cluster nodes.
#
# Usage:
#   ./scripts/wol/wake.sh xelor
#   ./scripts/wol/wake.sh sacro
#   ./scripts/wol/wake.sh sram
#   ./scripts/wol/wake.sh ocra
#   ./scripts/wol/wake.sh aery
#   ./scripts/wol/wake.sh sadida
#   ./scripts/wol/wake.sh omarchy
#   ./scripts/wol/wake.sh erizo
#   ./scripts/wol/wake.sh panda
#   ./scripts/wol/wake.sh all
#
# Erizo and Panda (two Raspberry Pis, added 2026-12) are on the same LAN
# switch as everything else. Both confirmed `Supports Wake-on: pumbag` /
# `Wake-on: g` on eth0 via ethtool — real WOL support, not assumed. Like
# Omarchy, they are personal/auxiliary devices, not k3s members, and are
# EXCLUDED from the "all" sweep below — wake them by name.
#
# Sadida (the Proxmox hypervisor + k3s master + GPU/Ollama host) was added
# 2026-08 — WOL support is UNVERIFIED (no confirmed poweroff+wake round
# trip yet, unlike every other node here). Waking it is safe to try (see
# monitoring/README.md, "Why waking is safe by default") — worst case it
# just doesn't come back and needs a physical power button press. Shutdown
# for sadida stays hard-blocked in shutdown.sh regardless, independent of
# whether wake works.
#
# Omarchy (seth's personal workstation, added 2026-10) is NOT on the same
# switch as Sadida — it's wired into the router that the switch itself
# uplinks to. This still works for WOL: the router's LAN ports and the
# switch share the same 192.168.68.0/24 broadcast domain (confirmed —
# Omarchy's enp6s0 has a 192.168.68.x address), so the magic packet
# broadcast to 192.168.68.255 reaches it the same as every switch-attached
# node. It is NOT a k3s member (personal desktop, not a cluster worker) —
# wait_k3s_ready() below will just time out harmlessly and log a one-line
# warning for it, same as it would for any non-cluster host.

set -euo pipefail

# ── Colors ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

log()  { echo -e "${CYAN}[WOL]${NC} $*"; }
ok()   { echo -e "${GREEN}[✓]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }

# ── Real nodes and MACs ───────────────────────────────────────────
declare -A NODE_MACS=(
  [sram]="d8:9e:f3:89:8a:24"
  [xelor]="88:ae:1d:6c:e4:06"
  [sacro]="68:f7:28:83:d6:77"
  [ocra]="40:49:0f:a7:c4:03"
  # enp1s0f0 — the only wired interface that's actually up on Aery (wlp5s0
  # is present but down/unused). Confirmed via `ip link show` on Aery itself.
  [aery]="30:65:ec:1d:fe:f7"
  # nic0 (Proxmox's physical NIC, bridged into vmbr0 — the bridge inherits
  # this same MAC). wlp0s20f3 exists but is down/unused, same pattern as
  # Aery. Confirmed via `ip a` on Sadida itself. WOL support/BIOS setting
  # is NOT yet verified — this MAC being configured only means wake.sh CAN
  # send the packet, not that Sadida is confirmed to receive it from a full
  # poweroff (S5). Test with a real poweroff+wake round trip before relying
  # on this.
  [sadida]="08:8f:c3:59:e9:9d"
  # enp6s0 on Omarchy (seth's personal workstation), confirmed via `ip link
  # show`. Not bridged/virtual — the real Ethernet NIC.
  [omarchy]="04:42:1a:f0:8b:1c"
  # eth0 (wired) — both Pis also have wlan0 up with its own IP, but WOL
  # needs the wired MAC specifically (magic packets are L2 broadcasts, and
  # wlan0 does not sit on the same broadcast domain the way eth0 does — see
  # "How WOL Works" in scripts/wol/README.md). Confirmed via `ip a` on each
  # Pi itself.
  [erizo]="b8:27:eb:55:4e:94"
  [panda]="b8:27:eb:a6:de:41"
)
declare -A NODE_IPS=(
  [sram]="100.87.145.104"
  [xelor]="100.92.255.18"
  [sacro]="100.127.196.32"
  # Raw Tailscale IP, not the LAN IP. Ocra is the one node connected over
  # WiFi rather than Ethernet (see scripts/wol/README.md, "How WOL Works"),
  # and its LAN DHCP lease has been observed drifting (192.168.68.100 ->
  # .103) — same class of problem the MagicDNS hostnames had elsewhere in
  # this repo, just at the LAN-IP layer instead of DNS. This IP is only
  # ever used here for the ping-liveness check, never for the WOL magic
  # packet itself (Ocra has no WOL support — see the "all" loop below).
  [ocra]="100.107.52.17"
  # Raw Tailscale IP, same as the other nodes (from `tailscale status`).
  # The MagicDNS hostname (aery.stegosaurus-panga.ts.net) used to work here
  # but silently started resolving to an unrelated public anycast IP instead
  # of Aery — a DNS hijack/fallback, not an NXDOMAIN, so nothing errored
  # loudly until shutdown.sh tried to SSH into the wrong host. Pinned IP
  # removes that dependency entirely.
  [aery]="100.98.226.8"
  # Raw Tailscale IP, same reasoning as every other node above — used only
  # for the ping-liveness check here.
  [sadida]="100.123.206.35"
  # Raw Tailscale IP. Omarchy's LAN IP (192.168.68.111) is a plain DHCP
  # lease, not a reservation — exactly the kind of drift that's the reason
  # every other node here is addressed by Tailscale IP instead of LAN IP.
  # Consider adding a DHCP reservation for its MAC on the router anyway
  # (doesn't affect WOL itself, which only needs the MAC, but keeps direct
  # LAN access predictable if you ever need it).
  [omarchy]="100.72.211.80"
  # Raw Tailscale IPs — same reasoning as every other node: both Pis get
  # their LAN address via plain DHCP (no reservation), so Tailscale is the
  # stable address to target.
  [erizo]="100.81.114.43"
  [panda]="100.68.253.40"
)
declare -A NODE_TAGS=(
  [sram]="worker 24/7"
  [ocra]="worker 24/7"
  [xelor]="on-demand · staging"
  [sacro]="on-demand · observability"
  [aery]="24/7 · Nextcloud (idle-managed)"
  [sadida]="24/7 · Proxmox + k3s master + GPU (WOL unverified)"
  [omarchy]="on-demand · personal workstation (not a k3s node)"
  [erizo]="on-demand · Raspberry Pi (not a k3s node)"
  [panda]="on-demand · Raspberry Pi (not a k3s node)"
)

BROADCAST="192.168.68.255"
WOL_PORT=9
WAIT_TIMEOUT=120   # seconds to wait for a ping response

# ── Functions ─────────────────────────────────────────────────────
check_deps() {
  local missing=()
  for cmd in wakeonlan ping; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    err "Missing dependencies: ${missing[*]}"
    echo "  Install with: sudo apt install wakeonlan iputils-ping"
    exit 1
  fi
}

wake_node() {
  local node="$1"
  local mac="${NODE_MACS[$node]:-}"
  local ip="${NODE_IPS[$node]:-}"

  [[ -z "$ip" ]]  && err "Unknown node: '$node'. Available: ${!NODE_IPS[*]}"
  [[ -z "$mac" ]] && err "MAC not configured for '${node}' — edit NODE_MACS in this script"

  # If it is already up, do nothing
  if ping -c1 -W1 "$ip" &>/dev/null 2>&1; then
    ok "${node} is already up (${ip})"
    return 0
  fi

  log "Sending magic packet to ${BLUE}${node}${NC} (MAC: $mac)"
  wakeonlan -i "$BROADCAST" -p "$WOL_PORT" "$mac"

  log "Waiting for ${node} to respond (max ${WAIT_TIMEOUT}s)..."
  local elapsed=0
  while [[ $elapsed -lt $WAIT_TIMEOUT ]]; do
    if ping -c1 -W1 "$ip" &>/dev/null 2>&1; then
      ok "${node} woke up in ${elapsed}s"
      wait_k3s_ready "$node"
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
    printf "."
  done
  echo ""
  warn "${node} did not respond within ${WAIT_TIMEOUT}s — check WOL in the BIOS"
  return 1
}

wait_k3s_ready() {
  local node="$1"
  log "Waiting for ${node} to appear as Ready in k3s..."
  local elapsed=0
  while [[ $elapsed -lt 180 ]]; do
    if kubectl get node "$node" --no-headers 2>/dev/null | grep -q "Ready"; then
      # Uncordon in case it was previously drained
      kubectl uncordon "$node" &>/dev/null 2>&1 || true
      ok "${node} is ready in the k3s cluster"
      return 0
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
  warn "${node} is not Ready in k3s yet — it can join with: ./scripts/k3s/join-worker.sh ${node}"
}

usage() {
  echo ""
  echo -e "  ${BOLD}Usage:${NC} $0 <node|all>"
  echo ""
  echo "  Available nodes:"
  for n in sram ocra xelor sacro aery sadida omarchy erizo panda; do
    local mac="${NODE_MACS[$n]:-not configured}"
    printf "    ${BLUE}%-8s${NC}  %-18s  %-20s  %s\n" \
      "$n" "${NODE_IPS[$n]}" "$mac" "${NODE_TAGS[$n]}"
  done
  echo ""
  echo "  Examples:"
  echo "    $0 xelor      # Wake Xelor"
  echo "    $0 sacro      # Wake Sacro"
  echo "    $0 all        # Wake all workers"
  echo ""
}

# ── Main ──────────────────────────────────────────────────────────
main() {
  check_deps

  if [[ $# -eq 0 ]]; then
    usage; exit 0
  fi

  local target="$1"

  if [[ "$target" == "all" ]]; then
    log "Waking all workers..."
    for node in sram ocra xelor sacro aery sadida omarchy; do
      [[ -n "${NODE_MACS[$node]}" ]] && wake_node "$node" &
    done
    wait
    ok "All nodes processed"
    echo ""
    kubectl get nodes -o wide
  else
    [[ -z "${NODE_IPS[$target]:-}" ]] && { usage; err "Unknown node: '$target'"; }
    wake_node "$target"
  fi
}

main "$@"
