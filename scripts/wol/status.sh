#!/usr/bin/env bash
# scripts/wol/status.sh
# Shows the status of every node in the home lab.
set -euo pipefail

# ── Colors ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; GRAY='\033[0;37m'; NC='\033[0m'
BOLD='\033[1m'

# ── Nodes ─────────────────────────────────────────────────────────
declare -A NODES=(
  [sadida]="192.168.68.10"
  [aery]="192.168.68.190"
  [sram]="192.168.68.108"
  # Raw Tailscale IP, not the LAN IP — Ocra is WiFi-connected (every other
  # node here is on Ethernet) and its LAN DHCP lease drifts over time
  # (observed: 192.168.68.100 -> .103). Matches scripts/wol/wake.sh and
  # shutdown.sh, which made the same switch for the same reason.
  [ocra]="100.107.52.17"
  [xelor]="192.168.68.114"
  [sacro]="192.168.68.115"
  # Raw Tailscale IP, not the LAN IP — Omarchy's LAN address (192.168.68.111)
  # is a plain DHCP lease, not a reservation, so it's addressed the same
  # drift-proof way as Ocra above.
  [omarchy]="100.72.211.80"
  # Raw Tailscale IPs — two Raspberry Pis (added 2026-12), same drift-proof
  # reasoning as Ocra/Omarchy above (plain DHCP on the LAN side).
  [erizo]="100.81.114.43"
  [panda]="100.68.253.40"
)
declare -A NODE_ROLES=(
  [sadida]="Proxmox VE · k3s master · Ollama (local, GPU)"
  [aery]="k3s worker · Debian 13 · Nextcloud · NFS (export pending re-setup)"
  [sram]="k3s worker · dev"
  [ocra]="Brain 24/7 · Docker Compose (n8n + Hermes + postgres)"
  [xelor]="k3s worker · staging / CI (on-demand)"
  [sacro]="k3s worker · observability (on-demand)"
  [omarchy]="Personal workstation (Omarchy/Arch) · not a k3s member"
  [erizo]="Raspberry Pi · not a k3s member"
  [panda]="Raspberry Pi · not a k3s member"
)
declare -A NODE_TIER=(
  [sadida]="always"
  [aery]="always"
  [sram]="always"
  [ocra]="always"
  [xelor]="ondemand"
  [sacro]="ondemand"
  [omarchy]="ondemand"
  [erizo]="ondemand"
  [panda]="ondemand"
)

# Ollama runs locally on Sadida (host service, not a pod).
OLLAMA_HOST="${OLLAMA_HOST:-http://sadida.stegosaurus-panga.ts.net:11434}"

# ── Functions ─────────────────────────────────────────────────────
ping_node() {
  local ip="$1"
  ping -c1 -W1 "$ip" &>/dev/null 2>&1
}

get_k3s_status() {
  local node="$1"
  if command -v kubectl &>/dev/null; then
    local status
    status=$(kubectl get node "$node" --no-headers 2>/dev/null | awk '{print $2}' || echo "unknown")
    echo "$status"
  else
    echo "n/a"
  fi
}

print_header() {
  echo ""
  echo -e "${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
  echo -e "${BOLD}║           🏠  HomeLab — Node Status                          ║${NC}"
  echo -e "${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
  echo -e "  $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo ""
  printf "  ${BOLD}%-10s %-16s %-10s %-12s  %s${NC}\n" "NODE" "IP" "PING" "k3s" "ROLE"
  echo -e "  ${GRAY}──────────────────────────────────────────────────────────────${NC}"
}

check_node() {
  local node="$1"
  local ip="${NODES[$node]}"
  local role="${NODE_ROLES[$node]}"
  local tier="${NODE_TIER[$node]}"

  local ping_ok k3s_status ping_icon k3s_icon

  if ping_node "$ip"; then
    ping_ok=true
    ping_icon="${GREEN}● online${NC}"
  else
    ping_ok=false
    if [[ "$tier" == "ondemand" ]]; then
      ping_icon="${YELLOW}○ sleeping${NC}"
    else
      ping_icon="${RED}✗ offline${NC}"
    fi
  fi

  k3s_status=$(get_k3s_status "$node")
  case "$k3s_status" in
    Ready)   k3s_icon="${GREEN}Ready${NC}" ;;
    NotReady) k3s_icon="${YELLOW}NotReady${NC}" ;;
    unknown|n/a) k3s_icon="${GRAY}${k3s_status}${NC}" ;;
    *)       k3s_icon="${GRAY}${k3s_status}${NC}" ;;
  esac

  printf "  ${BLUE}%-10s${NC} %-16s " "$node" "$ip"
  printf "%-26b " "$ping_icon"
  printf "%-24b  " "$k3s_icon"
  echo -e "${GRAY}${role}${NC}"
}

print_ollama_status() {
  echo ""
  echo -e "  ${BOLD}Ollama (local on Sadida)${NC}"
  echo -e "  ${GRAY}──────────────────────────────────────────────────────────────${NC}"
  if curl -sf "${OLLAMA_HOST}/api/tags" &>/dev/null; then
    local models
    models=$(curl -sf "${OLLAMA_HOST}/api/tags" | \
      python3 -c "import sys,json; d=json.load(sys.stdin); [print('   •',m['name']) for m in d.get('models',[])]" 2>/dev/null || echo "   (error reading models)")
    echo -e "  ${GREEN}● Ollama is responding${NC}"
    echo "$models"
  else
    echo -e "  ${YELLOW}○ Ollama not responding at ${OLLAMA_HOST}${NC}"
  fi
}

# ── Main ──────────────────────────────────────────────────────────
main() {
  print_header

  for node in sadida aery sram ocra xelor sacro omarchy erizo panda; do
    check_node "$node"
  done

  print_ollama_status

  echo ""
  echo -e "  ${GRAY}Tip: ./scripts/wol/wake.sh xelor   — wake an on-demand node${NC}"
  echo ""
}

main "$@"
