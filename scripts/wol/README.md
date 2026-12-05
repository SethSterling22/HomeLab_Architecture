# WOL Scripts
 
Scripts for remote power management of all cluster nodes from Sadida.
 
---
 
## Scripts
 
| Script | Description |
|--------|-------------|
| `wake.sh` | Sends a WOL magic packet to wake one or all nodes |
| `shutdown.sh` | Safely drains a node from k3s and powers it off |
 
---
 
## Node Reference
 
| Node | IP | MAC | WOL Method | Always On |
|------|----|-----|------------|-----------|
| sram | 192.168.68.108 | d8:9e:f3:89:8a:24 | `shutdown -h now` | Yes |
| ocra | 100.107.52.17 (Tailscale — see note below) | *(no WOL — not a target)* | `shutdown -h now` | Yes |
| xelor | 192.168.68.114 | 88:ae:1d:6c:e4:06 | `shutdown -h now` | No |
| sacro | 192.168.68.115 | 68:f7:28:83:d6:77 | `systemctl suspend` (hardware: BIOS cuts NIC power on full poweroff) | No |
| aery | 100.98.226.8 (Tailscale) | 30:65:ec:1d:fe:f7 | `systemctl suspend` (choice, not a limitation — faster resume for a personal-services node; excluded from `all`) | Yes (idle-managed) |
| sadida | 100.123.206.35 (Tailscale) | 08:8f:c3:59:e9:9d | `shutdown -h now` (blocked unless `CONTROL_API_ALLOW_SHUTDOWN_SADIDA=true`; WOL unverified) | Yes |
| omarchy | 100.72.211.80 (Tailscale — LAN IP `192.168.68.111` is a plain DHCP lease, not reserved) | 04:42:1a:f0:8b:1c | `shutdown -h now` | No |
| erizo | 100.81.114.43 (Tailscale — LAN IP is a plain DHCP lease, not reserved) | b8:27:eb:55:4e:94 (eth0) | `shutdown -h now`, suspend confirmed working via `--mode=suspend` | No |
| panda | 100.68.253.40 (Tailscale — LAN IP is a plain DHCP lease, not reserved) | b8:27:eb:a6:de:41 (eth0) | `shutdown -h now`, suspend confirmed working via `--mode=suspend` | No |

> **Omarchy** is seth's personal workstation, added 2026-10. It is **not**
> plugged into the same switch as Sadida — it connects to the router that
> the switch itself uplinks to. This still works for WOL because both are
> on the same flat `192.168.68.0/24` broadcast domain (no VLAN separation
> between the router's LAN ports and the switch); a magic packet broadcast
> to `192.168.68.255` reaches it exactly like a switch-attached node. It is
> **not** a k3s member and is deliberately excluded from `shutdown.sh all`
> (a blanket sweep of lab nodes shouldn't power off a personal desktop as a
> side effect) — wake/shut it down by name instead.

> **Erizo and Panda** are two Raspberry Pis, added 2026-12. Both have
> `eth0` AND `wlan0` up simultaneously (confirmed via `ip a` on each) — the
> MAC used for WOL is always `eth0` (the wired one), since `wlan0` does not
> sit on the same L2 broadcast domain. `ethtool eth0 | grep -i wake`
> confirmed `Supports Wake-on: pumbag` / `Wake-on: g` on both before either
> was wired into `wake.sh`/`shutdown.sh` — same discipline as Aery, don't
> promise WOL/suspend without checking first. SSH user on each matches its
> own hostname (`erizo`, `panda`), not `seth`. Both are **not** k3s members
> and are deliberately excluded from `shutdown.sh all`, same reasoning as
> Omarchy — wake/shut down/suspend by name instead.

> **Ocra's IP is its Tailscale address, not a LAN IP.** Ocra is the only
> WiFi-connected node here (everything else is Ethernet), and its LAN DHCP
> lease has been observed drifting over time (192.168.68.100 -> .103). It
> is also not a WOL target at all — see "How WOL Works" below for why WiFi
> disqualifies it. The Tailscale IP above is only used for the
> ping-liveness checks in `wake.sh`/`status.sh`.
 
---
 
## Usage
 
```bash
# Wake a node
./wake.sh xelor
./wake.sh sacro
./wake.sh all
 
# Shut down a node (drains k3s pods first) — uses each node's own default
# (full poweroff, except sacro/aery which default to suspend)
./shutdown.sh xelor
./shutdown.sh sacro
./shutdown.sh all
 
# Shut down immediately without draining pods
./shutdown.sh all --skip-drain

# Force an explicit mode instead of the per-node default (2026-11+)
./shutdown.sh aery --mode=shutdown   # full poweroff instead of Aery's default suspend
./shutdown.sh sram --mode=suspend    # suspend instead of Sram's default full poweroff
./shutdown.sh sacro --mode=shutdown  # REFUSED — sacro can never receive WOL after a real poweroff
```

The same choice is exposed as a third "Suspend" option (alongside "Wake" and
"Shut down") in Grafana's Power control panel, backed by
`monitoring/control-api/`'s `/control` endpoint — see its header comment in
`server.js` for the exact routes.
 
---
 
## Prerequisites — sudoers configuration
 
Each worker node requires passwordless sudo for the shutdown command so the scripts can execute remotely over SSH without an interactive terminal.
 
### All nodes (sram, ocra, xelor, sacro)

Sadida is the exception: it has no `seth` user (Proxmox's only account is
`root`), and root does not need a sudoers entry to run `sudo` — PAM's
`pam_rootok.so` lets root through without a password. Nothing to configure
there beyond authorizing the Control API's SSH key on `root`'s
`authorized_keys` (see `monitoring/README.md`, "Adding Sadida to
wake/shutdown").
 
Run as root on each node:
 
```bash
echo "seth ALL=(ALL) NOPASSWD: /sbin/shutdown" > /etc/sudoers.d/shutdown
chmod 440 /etc/sudoers.d/shutdown
```
 
### Sacro and Aery — additional suspend permission

> **Erizo and Panda also have this sudoers line** (added 2026-12, same
> `systemctl suspend` NOPASSWD entry) so `--mode=suspend` works for them
> too — their *default* mode is still full poweroff (`shutdown -h now`),
> suspend is opt-in via the flag, unlike Sacro/Aery below where it's the
> default.
>
> **⚠️ Xelor also has this sudoers line, but DO NOT USE `--mode=suspend`
> on it (2026-12 incident).** A real test via the Control API/dashboard
> suspended Xelor successfully, but it never woke back up — neither a WOL
> magic packet nor repeated wake attempts recovered it, and it required a
> full physical power disconnect/reconnect to come back. This looks like a
> resume-from-S3 bug specific to Xelor's hardware/kernel (different from
> Aery's issue, which was "packet never arrives" — here the packet likely
> arrives but the resume itself hangs). Root cause not yet investigated.
> Full poweroff (`shutdown -h now`, Xelor's actual default) is unaffected
> and safe to keep using. Do not remove the sudoers line (harmless by
> itself), but avoid selecting "Suspend" for Xelor anywhere until this is
> debugged — see the Known gaps section.

Two different nodes use `systemctl suspend` instead of `shutdown -h now` **by default**, for two unrelated reasons:

- **Sacro** has an **InsydeH20 BIOS** that does not maintain power to the NIC after a full poweroff (S5) or hibernate (S4). WOL magic packets are only received when the machine is in **suspend (S3)**, which keeps a small current running to RAM and the network card. This is a permanent hardware limitation — there is no driver-level fix.
- **Aery** has no such limitation — its `alx` driver's WOL support was fixed via the DKMS patch in `docs/aery-wol-alx-fix.md`, and both full-poweroff+WOL and suspend+WOL round-trips are confirmed working. Suspend was chosen deliberately (2026-11) over full poweroff because it resumes much faster (8s vs. 42s) — a better fit for a personal-services node (Nextcloud) under idle-management. See `monitoring/README.md`, "Before enabling Aery specifically", for the full history.

Because of this, `shutdown.sh` sends `systemctl suspend` to both Sacro and Aery instead of `shutdown -h now`. This command also requires passwordless sudo on **each** of those two nodes, which must be added explicitly:

```bash
echo "seth ALL=(ALL) NOPASSWD: /usr/bin/systemctl suspend" >> /etc/sudoers.d/shutdown
chmod 440 /etc/sudoers.d/shutdown
```

The final `/etc/sudoers.d/shutdown` on Sacro and on Aery should each contain both lines:
 
```
seth ALL=(ALL) NOPASSWD: /sbin/shutdown
seth ALL=(ALL) NOPASSWD: /usr/bin/systemctl suspend
```

> **Aery specifically:** if it previously ran with the old (pre-alx-fix)
> suspend exemption, this line may already be there — check with
> `sudo cat /etc/sudoers.d/shutdown` on Aery before re-adding it, since the
> `>>` above would otherwise duplicate the line (harmless, but untidy).
 
Without the suspend permission, SSH will fail with:
```
sudo: a terminal is required to read the password
```
 
> **Why not use the same approach on all nodes?**
> Suspend keeps ~1-2W of power consumption to maintain RAM and NIC state.
> For nodes that support WOL from full poweroff, `shutdown -h now` is preferred
> since it consumes 0W and is cleaner for a node that may stay off for long periods.
> Aery is the deliberate exception to that default, traded for faster resume.
 
---
 
## How WOL Works
 
Magic packets are Layer 2 broadcasts — they travel over Ethernet within the same
broadcast domain (same switch). This means:
 
- All nodes must be connected via **Ethernet cable**, not WiFi
- Sadida must be on the **same switch** as the target node
- The NIC must remain powered after shutdown — this is guaranteed by the BIOS
  on all nodes except Sacro (hardware limitation) and Aery (powered fine
  either way, but suspend is used by choice — see "Sacro and Aery" above)

This is exactly why **Ocra is not a WOL target**: it is the one node
connected over WiFi, not Ethernet, so it is structurally excluded from all
of the above. `shutdown.sh` never powers Ocra off in the first place, and
its entry in `wake.sh`'s node list exists only so the ping-liveness check
has an address to check — that address is Ocra's Tailscale IP, precisely
because its LAN IP (unlike the Ethernet nodes') is not stable.
---
 
## SSH Authentication
 
These scripts use standard SSH with password authentication. No SSH keys are
required, but each node must have the sudoers file configured as described above
so that `sudo shutdown` and `sudo systemctl suspend` do not prompt for a password
over a non-interactive SSH session.
 
The SSH password is **never stored in these scripts**. You will be prompted once
per node when running the scripts interactively.
