#!/usr/bin/env bash
# scripts/wol/shutdown.sh
# Safely powers off one or all cluster nodes.
# Drains the node from k3s before powering off to avoid stuck pods.
#
# Usage:
#   ./scripts/wol/shutdown.sh xelor
#   ./scripts/wol/shutdown.sh sacro
#   ./scripts/wol/shutdown.sh sram
#   ./scripts/wol/shutdown.sh ocra
#   ./scripts/wol/shutdown.sh aery
#   ./scripts/wol/shutdown.sh sadida   # blocked unless CONTROL_API_ALLOW_SHUTDOWN_SADIDA=true
#   ./scripts/wol/shutdown.sh omarchy
#   ./scripts/wol/shutdown.sh erizo
#   ./scripts/wol/shutdown.sh panda
#   ./scripts/wol/shutdown.sh all
#   ./scripts/wol/shutdown.sh all --skip-drain   # fast shutdown without draining
#   ./scripts/wol/shutdown.sh xelor --yes        # non-interactive (used by the Control API)
#
# Note: "all" deliberately does NOT include aery or sadida (see
# ON_DEMAND/MASTER-style exclusion below) — same reasoning as Ocra being
# excluded from "all": a storage/Nextcloud node, or the master itself,
# should never go down as a side effect of a blanket sweep, only when
# explicitly named (and, for Sadida, explicitly allowed via env var too).

set -euo pipefail

# ── Colors ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

log()  { echo -e "${CYAN}[shutdown]${NC} $*"; }
ok()   { echo -e "${GREEN}[✓]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }

# ── Cluster nodes ─────────────────────────────────────────────────
# All workers — edit SSH_USER if your user differs on any node.
declare -A NODE_IPS=(
  [ocra]="100.107.52.17"
  [sram]="100.87.145.104"
  [xelor]="100.92.255.18"
  [sacro]="100.127.196.32"
  # Raw Tailscale IP, same as every other node (from `tailscale status`).
  # This USED to be the MagicDNS hostname (aery.stegosaurus-panga.ts.net),
  # but that stopped resolving correctly on Ocra at some point — it fell
  # through to public DNS and returned an unrelated anycast IP instead of
  # a NXDOMAIN, so shutdown silently tried to SSH into the wrong host
  # ("Network is unreachable") rather than failing loudly. Pin the raw IP
  # to remove the DNS dependency entirely, matching every other node here.
  [aery]="100.98.226.8"
  # Raw Tailscale IP. Present here so the master-protection override below
  # can actually work — see the "Protect the master" block in main().
  [sadida]="100.123.206.35"
  # Raw Tailscale IP — same reasoning as every node above. Personal
  # workstation, added 2026-10. Deliberately EXCLUDED from the "all" target
  # below (not a lab compute node — a blanket sweep shouldn't shut down
  # seth's desktop as a side effect); shut it down explicitly by name.
  [omarchy]="100.72.211.80"
  # Raw Tailscale IPs — two Raspberry Pis (added 2026-12), same reasoning
  # as every other node: LAN address is plain DHCP, not reserved. Both
  # confirmed `Wake-on: g` on eth0 via ethtool. EXCLUDED from "all" below,
  # same as omarchy — auxiliary personal devices, not lab compute nodes.
  [erizo]="100.81.114.43"
  [panda]="100.68.253.40"
)
declare -A NODE_USERS=(
  [ocra]="seth"
  [sram]="seth"
  [xelor]="seth"
  [sacro]="seth"
  [aery]="seth"
  # Proxmox's default (and in this lab, only) account is root — no `seth`
  # user exists on Sadida. `sudo shutdown -h now` still works fine when
  # already logged in as root: PAM's pam_rootok.so lets root run sudo
  # without a password, so no sudoers change is needed for this node.
  [sadida]="root"
  # Assumed "seth" to match every other node — VERIFY this is the actual
  # login user on Omarchy and edit if it differs; this was never confirmed
  # against the machine itself.
  [omarchy]="seth"
  # SSH user on each Pi matches its hostname, not "seth".
  [erizo]="erizo"
  [panda]="panda"
)
# On-demand nodes (always drained before powering off; drain is a no-op if
# the node was never a k3s member, like omarchy/erizo/panda — see
# drain_node()/k3s_node_ready() below, which already handle "not in the
# cluster" gracefully)
ON_DEMAND_NODES=(xelor sacro omarchy erizo panda)

# Sadida is the master — blocked by default (see "Protect the master" in
# main() below). It hosts the k3s control-plane, the Ollama GPU service and
# IS the Proxmox hypervisor itself, and unlike every other node here, a
# poweroff+WOL round trip has NOT been confirmed working yet. Override with
# CONTROL_API_ALLOW_SHUTDOWN_SADIDA=true only after testing that Sadida
# actually comes back from a real magic packet — see monitoring/README.md.
MASTER_NODE="sadida"

# ── Flags ─────────────────────────────────────────────────────────
SKIP_DRAIN=false
# ASSUME_YES skips the interactive prompt. Required when this script is
# invoked by a non-interactive caller such as monitoring/control-api,
# which has no TTY to answer the prompt.
ASSUME_YES=false
# MODE: "" (use each node's own default — see shutdown_node()), "shutdown"
# (full poweroff), or "suspend". Set via --mode=shutdown|suspend.
MODE=""

# ── Functions ─────────────────────────────────────────────────────
check_deps() {
  for cmd in ssh kubectl; do
    command -v "$cmd" &>/dev/null || err "Missing dependency: $cmd"
  done
}

is_ondemand() {
  local node="$1"
  # Pre-existing bug fixed here: this loop used to reuse the bare name `n`,
  # which is NOT function-local in bash unless declared so. That silently
  # clobbered any caller's own `n` loop variable (e.g. usage()'s `for n in
  # ocra sram xelor sacro aery`), corrupting its output. `local candidate`
  # makes this function's loop variable actually local.
  local candidate
  for candidate in "${ON_DEMAND_NODES[@]}"; do
    [[ "$candidate" == "$node" ]] && return 0
  done
  return 1
}

node_is_up() {
  local ip="$1"
  ping -c1 -W2 "$ip" &>/dev/null 2>&1
}

k3s_node_ready() {
  local node="$1"
  kubectl get node "$node" --no-headers 2>/dev/null | grep -q "Ready"
}

drain_node() {
  local node="$1"

  if ! k3s_node_ready "$node"; then
    warn "${node} is not in the k3s cluster — skipping drain"
    return 0
  fi

  log "Draining ${BLUE}${node}${NC} (moving pods to other workers)..."
  kubectl drain "$node" \
    --ignore-daemonsets \
    --delete-emptydir-data \
    --timeout=60s \
    --grace-period=30 2>/dev/null || warn "Drain completed with warnings on ${node}"

  ok "${node} drained"
}

shutdown_node() {
  local node="$1"
  # Explicit mode ("shutdown" = full poweroff, "suspend"), or empty to fall
  # back to this node's own default below — see --mode in usage().
  local requested_mode="${2:-}"
  local ip="${NODE_IPS[$node]:-}"
  local user="${NODE_USERS[$node]:-seth}"

  [[ -z "$ip" ]] && err "Unknown node: '$node'. Available: ${!NODE_IPS[*]}"

  # Lenovo G50-45, Realtek r8169: a HARDWARE limitation, not fixable.
  # `ethtool` works fine here (Supports Wake-on: pumbg, Wake-on: g already
  # active) — the board simply doesn't route standby power to the NIC when
  # fully powered off (S5), so no magic packet can ever be received in that
  # state on this hardware. Refuse an explicit full-poweroff request
  # outright rather than silently stranding the node — this is a fact about
  # the board, not a configurable preference. See scripts/wol/README.md.
  if [[ "$node" == "sacro" && "$requested_mode" == "shutdown" ]]; then
    err "sacro cannot be fully powered off — WOL never arrives after a real poweroff on this hardware (confirmed BIOS/board limitation). Use suspend instead (the default for this node if you omit --mode)."
  fi

  # Xelor incident, 2026-12: a real suspend+wake test hung on resume —
  # neither WOL nor repeated wake attempts recovered it, requiring a full
  # physical power disconnect/reconnect. Unlike sacro (packet never
  # arrives), this looks like a resume-from-S3 bug in Xelor's own
  # hardware/kernel. Full poweroff is unaffected and remains Xelor's
  # default — see scripts/wol/README.md for the write-up.
  if [[ "$node" == "xelor" && "$requested_mode" == "suspend" ]]; then
    err "xelor must not be suspended — a 2026-12 test hung on resume and required a physical power cycle to recover (see scripts/wol/README.md). Full poweroff (the default for this node) is unaffected."
  fi

  # Resolve the effective mode: an explicit --mode wins; otherwise fall back
  # to each node's own default. sacro: hardware-forced (see above). aery:
  # a DELIBERATE CHOICE (2026-11), not a limitation — both a full-poweroff
  # +WOL round-trip (42s) and a suspend+WOL round-trip (8s) are CONFIRMED
  # working (docs/aery-wol-alx-fix.md), and suspend's faster resume suits a
  # personal-services node (Nextcloud) better. Every other node defaults to
  # a full poweroff (0W standby) unless --mode=suspend is passed explicitly.
  local mode="$requested_mode"
  if [[ -z "$mode" ]]; then
    case "$node" in
      sacro|aery) mode="suspend" ;;
      *)          mode="shutdown" ;;
    esac
  fi

  if ! node_is_up "$ip"; then
    warn "${node} (${ip}) is not responding to ping — it may already be off"
    return 0
  fi

  # Drain if on-demand or if drain was not skipped
  if [[ "$SKIP_DRAIN" == "false" ]]; then
    drain_node "$node"
  else
    warn "Skipping drain on ${node} (--skip-drain active)"
  fi

  if [[ "$mode" == "suspend" ]]; then
    log "Suspending ${BLUE}${node}${NC} (${ip})..."
    ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      "${user}@${ip}" "sudo systemctl suspend"
  else
    log "Powering off ${BLUE}${node}${NC} (${ip})..."
    ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      "${user}@${ip}" "sudo shutdown -h now"
  fi

  # Wait for it to stop responding
  local elapsed=0
  while [[ $elapsed -lt 30 ]]; do
    if ! ping -c1 -W1 "$ip" &>/dev/null 2>&1; then
      if [[ "$mode" == "suspend" ]]; then
        ok "${node} suspended"
      else
        ok "${node} powered off"
      fi
      # Mark as unschedulable in k3s
      kubectl cordon "$node" &>/dev/null 2>&1 || true
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done
  warn "${node} took longer than expected to go down"
}

usage() {
  echo ""
  echo -e "  ${BOLD}Usage:${NC} $0 <node|all> [--skip-drain]"
  echo ""
  echo "  Available nodes:"
  for n in ocra sram xelor sacro aery sadida omarchy erizo panda; do
    local tag=""
    is_ondemand "$n" && tag=" ${YELLOW}(on-demand)${NC}"
    [[ "$n" == "aery" ]] && tag=" ${YELLOW}(idle-managed, suspends — excluded from 'all')${NC}"
    [[ "$n" == "sadida" ]] && tag=" ${RED}(master; blocked unless CONTROL_API_ALLOW_SHUTDOWN_SADIDA=true)${NC}"
    [[ "$n" == "omarchy" ]] && tag=" ${YELLOW}(personal workstation; excluded from 'all')${NC}"
    [[ "$n" == "erizo" || "$n" == "panda" ]] && tag=" ${YELLOW}(Raspberry Pi; excluded from 'all')${NC}"
    printf "    ${BLUE}%-8s${NC} →  %s%b\n" "$n" "${NODE_IPS[$n]}" "$tag"
  done
  echo ""
  echo "  Options:"
  echo "    --skip-drain       Power off without draining pods (emergency shutdown)"
  echo "    --yes, -y          Do not prompt for confirmation (non-interactive callers)"
  echo "    --mode=shutdown    Force a full poweroff (default for most nodes)"
  echo "    --mode=suspend     Force systemctl suspend instead (default for sacro/aery)"
  echo "                       Not accepted for sacro: --mode=shutdown is REFUSED there"
  echo "                       (hardware can never receive WOL after a real poweroff)."
  echo ""
  echo "  Examples:"
  echo "    $0 xelor                 # Drain and power off Xelor"
  echo "    $0 aery --mode=shutdown  # Full poweroff instead of Aery's default suspend"
  echo "    $0 all                   # Drain and power off all workers"
  echo "    $0 all --skip-drain      # Power everything off without moving pods"
  echo ""
  echo -e "  ${YELLOW}Note:${NC} Sadida (master) cannot be powered off with this script."
  echo ""
}

confirm() {
  local target="$1"

  if [[ "$ASSUME_YES" == "true" ]]; then
    warn "Non-interactive mode (--yes): powering off ${target} without prompting"
    return 0
  fi

  echo ""
  echo -e "  ${YELLOW}⚠️  You are about to power off: ${BOLD}${target}${NC}"
  [[ "$SKIP_DRAIN" == "true" ]] && echo -e "  ${RED}⚠️  No drain — active pods will be interrupted${NC}"
  echo ""
  read -r -p "  Confirm? [y/N] " response
  [[ "$response" =~ ^[yY]$ ]] || { echo "  Cancelled."; exit 0; }
  echo ""
}

# ── Main ──────────────────────────────────────────────────────────
main() {
  check_deps

  if [[ $# -eq 0 ]]; then
    usage; exit 0
  fi

  local target="$1"
  shift

  # Parse additional flags
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --skip-drain) SKIP_DRAIN=true; shift ;;
      --yes|-y)     ASSUME_YES=true; shift ;;
      --mode=*)
        MODE="${1#--mode=}"
        [[ "$MODE" == "shutdown" || "$MODE" == "suspend" ]] || err "Invalid --mode: '${MODE}' (expected 'shutdown' or 'suspend')"
        shift ;;
      *) err "Unknown argument: $1" ;;
    esac
  done

  # Protect the master — overridable via the SAME env var the Control API
  # checks (CONTROL_API_ALLOW_SHUTDOWN_SADIDA). When invoked BY the Control
  # API, this variable is already in its environment and passed through to
  # this script's own env (see runScript() in control-api/server.js), so
  # both layers stay in sync automatically. Running this script directly
  # from a terminal without exporting it first stays blocked — that is
  # intentional, not a bug.
  if [[ "$target" == "$MASTER_NODE" ]] && [[ "${CONTROL_API_ALLOW_SHUTDOWN_SADIDA:-false}" != "true" ]]; then
    err "Cannot power off the master '${MASTER_NODE}' without an explicit override. Set CONTROL_API_ALLOW_SHUTDOWN_SADIDA=true if you really mean it — see monitoring/README.md first."
  fi

  if [[ "$target" == "all" ]]; then
    confirm "all workers (sram, xelor, sacro)"
    log "Powering off all workers..."
    # Deliberately not draining/powering off Ocra here: it does not support
    # Wake-on-LAN (see the shutdown_node loop below), so including it in
    # "all" would power off a node this script cannot bring back. Same
    # exclusion reasoning as Aery (see the header comment) — "all" only
    # ever touches nodes this script can also wake back up.
    if [[ "$SKIP_DRAIN" == "false" ]]; then
      for node in sram xelor sacro; do
        drain_node "$node" &
      done
      wait
    fi
    for node in sram xelor sacro; do # Skip Ocra since it does not support Wake-on-LAN
      shutdown_node "$node" "$MODE"
    done
    ok "All workers powered off"
  else
    [[ -z "${NODE_IPS[$target]:-}" ]] && { usage; err "Unknown node: '$target'"; }
    confirm "$target"
    shutdown_node "$target" "$MODE"
  fi
}

main "$@"
