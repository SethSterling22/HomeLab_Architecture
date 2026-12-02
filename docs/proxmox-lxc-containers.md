# LXC Containers on Sadida (Proxmox)

Sadida runs Proxmox VE, which hosts its own **LXC containers** — OS-level
virtualization, managed directly by Proxmox via `pct`, completely separate
from both the k3s cluster (the "local" Kubernetes environment in Portainer)
and the standalone Docker containers covered by `PORTAINER.md`'s
`sadida-docker` environment. Neither Portainer nor `kubectl` can see these —
they are a third, independent layer. Manage and document them here.

## adguard (CTID 110)

**AdGuard Home** — network-wide DNS ad/tracker blocking, running as an LXC
guest rather than Docker. Discovered mid-session (2026-11) while it wasn't
documented anywhere in this repo; captured here so it doesn't get lost
again.

| | |
|---|---|
| CTID | `110` |
| Hostname | `adguard` |
| Base OS | Debian 13 (Trixie) |
| IP | `192.168.68.53/24` (LAN, static — not DHCP) |
| MAC | `BC:24:11:CA:FE:A9` |
| Bridge | `vmbr0` (Sadida's LAN bridge), gateway `192.168.68.1` |
| Resources | 1 core, 1024 MB RAM, 512 MB swap, 4G disk (`local-lvm`) |
| Privilege | Unprivileged container |
| Start on boot | Yes (`onboot: 1`) |
| Config file | `/opt/AdGuardHome/AdGuardHome.yaml` (inside the container) |

**Ports** (confirmed via `ss -tulpn` inside the container):

| Port | Protocol | Purpose |
|------|----------|---------|
| 53 | UDP + TCP | DNS (the actual ad/tracker-blocking resolver) |
| 3000 | TCP | AdGuard Home web UI (setup wizard port — still the active admin port here, not moved to 80) |
| 22 | TCP | SSH |
| 25 | TCP (loopback only) | Postfix mail transfer agent, local-only — unrelated to AdGuard, just the Debian base image's default mail setup |

Access the panel at `http://192.168.68.53:3000`.

### Managing it

```bash
# Run from Sadida (the Proxmox host) — NOT from inside the container
pct status 110              # running/stopped
pct start 110
pct stop 110
pct restart 110
pct config 110               # full resource/network config
pct enter 110                 # drop into a root shell inside the container
pct exec 110 -- <command>     # run a one-off command without a full shell
```

### Notes

- **Not visible in Portainer.** Neither the `local` (k3s) environment nor
  `sadida-docker` (Docker standalone — see `PORTAINER.md`) can see this
  container; LXC guests are a Proxmox-only concept. To look at it
  side-by-side with everything else, use the Proxmox web UI
  (`https://192.168.68.10:8006`) in parallel with Portainer.
- **Static LAN IP, not Tailscale.** Unlike most of this lab's monitoring
  targets (which deliberately use Tailscale IPs — see the header comment in
  `monitoring/prometheus/prometheus.yml`), this one only has a LAN address.
  If it ever needs to be reached from outside the LAN, it would need either
  a Tailscale client installed inside the container or a reverse-proxy hop
  through Ocra (same pattern as `edge/`'s wake-proxy for Aery) — neither is
  set up today.
- **If your router's DNS doesn't already point here**, AdGuard isn't
  actually filtering anything fleet-wide yet — it's just a resolver sitting
  on the LAN. Check the Deco/ISP gateway's configured DNS server to confirm
  whether `192.168.68.53` is actually in the path for every device, or only
  for whichever clients were pointed at it manually.
- **Not covered by this repo's Ansible or monitoring.** No `node_exporter`,
  no Prometheus scrape target, no Wake-on-LAN entry (it's always-on with
  Sadida anyway, no separate power state). If that ever becomes worth
  tracking, it would need its own addition to `monitoring/prometheus/prometheus.yml`
  the same way Omarchy was added — see `scripts/wol/README.md`'s pattern,
  though WOL itself doesn't apply to an LXC guest the way it does to a
  separate physical machine.
