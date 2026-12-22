# smart-tune — Smart Network Tuning for a Linux VPS

A small bash script that tunes a Linux VPS (especially a tunnel server)
**without ever making a value worse than it already is**.

Unlike a fixed sysctl file that blindly overwrites everything,
smart-tune first reads the server's current values, compares each one
with its target, and **only changes a parameter if the server's value
is worse**. If the server is already better or equal, the value is
kept exactly as it is.

## One-line install

```bash
curl -fsSL https://raw.githubusercontent.com/mhrdd47/smart-tune/main/install.sh | sudo bash
```

This downloads `tune.sh` from this repository, installs it as
`/usr/local/bin/smart-tune`, and makes it executable. Then:

```bash
# 1. Preview first — changes nothing
TUNE_DRY_RUN=1 smart-tune

# 2. Apply
sudo smart-tune
```

A reboot is recommended after applying, so the service
file-descriptor limit applies everywhere.

## Manual install / run

```bash
curl -fsSLO https://raw.githubusercontent.com/mhrdd47/smart-tune/main/tune.sh
chmod +x tune.sh

# Preview first — changes nothing
TUNE_DRY_RUN=1 bash tune.sh

# Apply
sudo bash tune.sh
```

## How it works

1. It reads every parameter's **current** value on the server first.
2. Each parameter has a direction:
   - **Higher is better** — raised only if the server is lower
     (for example `net.core.somaxconn` → 4096).
   - **Lower is better** — lowered only if the server is higher
     (for example `net.ipv4.tcp_fin_timeout` → 15).
   - **Exact** — set only if different, because bigger/smaller has
     no meaning (for example `net.ipv4.ip_forward` → 1,
     `net.ipv4.tcp_fastopen` → 3, which is a bitmask).
   - Triple values (`tcp_rmem`, `tcp_wmem`, `tcp_mem`) are compared
     field by field; only the lower fields are raised.
3. If the server's value is already better or equal, it is **kept**.
   There is **no maximum cap**: very large server values are reported
   with a warning but are never lowered.
4. The **final** value of every parameter (the best of server vs
   script) is written to `/etc/sysctl.d/99-zz-custom-network.conf`, so a
   reboot keeps exactly what was verified live. An existing file is
   backed up to `99-zz-custom-network.conf.bak` first, and the values
   are applied live with `sysctl --system`.
5. A full report is printed: what changed (before → after) and what
   was kept, with a short explanation per parameter.

Running it a second time changes nothing (idempotent).

## The 28 parameters

| Parameter | Target | Direction | Why |
|---|---|---|---|
| `net.core.default_qdisc` | `fq` | exact | fq queueing discipline for BBR pacing (mikan) |
| `net.ipv4.tcp_congestion_control` | `bbr` | exact | BBR congestion control, better on a lossy path (mikan) |
| `net.core.rmem_max` | 16777216 | higher | max receive buffer, prevents UDP/WireGuard drops (mikan) |
| `net.core.wmem_max` | 16777216 | higher | max send buffer, prevents UDP/WireGuard drops (mikan) |
| `net.core.somaxconn` | 4096 | higher | listen queue for many connections |
| `net.core.netdev_max_backlog` | 16384 | higher | receive queue before drops |
| `net.ipv4.tcp_max_syn_backlog` | 4096 | higher | half-open connection queue |
| `net.core.rmem_default` | 131072 | higher | default receive buffer |
| `net.core.wmem_default` | 131072 | higher | default send buffer |
| `net.ipv4.tcp_rmem` | `4096 87380 16777216` | higher, per field | TCP receive buffer min/default/max |
| `net.ipv4.tcp_wmem` | `4096 65536 16777216` | higher, per field | TCP send buffer min/default/max |
| `net.ipv4.tcp_max_orphans` | 4096 | higher | orphan sockets allowed |
| `fs.file-max` | 2097152 | higher | system-wide open files |
| `net.ipv4.tcp_syn_retries` | 6 | higher | SYN retries on a lossy path |
| `net.ipv4.tcp_fin_timeout` | 15 | lower | closed sockets freed sooner |
| `net.ipv4.tcp_keepalive_time` | 300 | lower | dead connections detected sooner |
| `net.ipv4.tcp_keepalive_intvl` | 15 | lower | keepalive probe interval |
| `net.ipv4.tcp_synack_retries` | 2 | lower | SYN-ACK retries |
| `net.ipv4.tcp_orphan_retries` | 2 | lower | orphan retries |
| `net.ipv4.tcp_tw_reuse` | 1 | exact | reuse TIME_WAIT sockets |
| `net.ipv4.tcp_fastopen` | 3 | exact | TCP Fast Open client+server (bitmask) |
| `net.ipv4.tcp_mtu_probing` | 1 | exact | path MTU probing when black holes appear |
| `net.ipv4.tcp_keepalive_probes` | 5 | exact | keepalive probes before drop |
| `net.ipv4.ip_forward` | 1 | exact | forwarding for the tunnel |
| `net.ipv6.conf.all.forwarding` | 1 | exact | IPv6 forwarding for the tunnel |
| `net.ipv4.conf.all.rp_filter` | 2 | exact | loose reverse-path filter for reverse tunnels |
| `net.ipv4.conf.default.rp_filter` | 2 | exact | loose reverse-path filter for new interfaces |
| `net.ipv4.tcp_mem` | `16384 32768 65536` | higher, per field | TCP memory pages low/pressure/max |

If BBR needs to be set, `modprobe tcp_bbr` runs before the values
are applied, so the module is loaded first. After a reboot this is
not needed again: the sysctl file sets the value and the kernel
loads the module itself.

Note: BBR is a TCP congestion control. UDP has no congestion
control, so BBR does not act on WireGuard's UDP traffic directly;
it helps the TCP connections that pass through the tunnel. For UDP,
the large `rmem_max`/`wmem_max` buffers are what prevent drops.

## Report example

```text
== Smart network tuning ==
Rule: only change a parameter if this server's value is worse.
Better or equal server values are kept. No maximum cap.

-- Changed (19) --
  CHANGED  net.core.somaxconn: 128 -> 4096  (listen queue for many connections)
  CHANGED  net.ipv4.tcp_fin_timeout: 60 -> 15  (closed sockets freed sooner)
  ...

-- Kept, server already better or equal (9) --
  KEPT     net.core.rmem_default = 212992  (server already >= 131072; default receive buffer)
  ...

Wrote final values to /etc/sysctl.d/99-zz-custom-network.conf
Applied live with: sysctl --system
...
Done. Changed: 19, kept: 9.
```

## Dry-run (preview)

```bash
TUNE_DRY_RUN=1 smart-tune
# or, from a downloaded copy:
TUNE_DRY_RUN=1 bash tune.sh
```

Dry-run prints the full changed/kept report and the exact final
values it would write, but changes nothing. It does not need root.
Always preview first on a new server.

## What it does not touch

- **Ram.sh** values: `vm.swappiness`, `vm.vfs_cache_pressure`,
  `vm.overcommit_memory` are never read or written by smart-tune.

So it can run on the same server as
[Ram.sh](https://github.com/mhrdd47/Ram) without conflicts.

The 4 mikan speed-tuning values (`fq`, BBR, `rmem_max`, `wmem_max`)
**are** included in smart-tune's own comparison, so on a server
where smart-tune runs, separate mikan / WireGuard-manager speed
tuning is no longer needed for those values.

## Extra system parts (also check-before-touch)

- **Service file-descriptor limit**: writes
  `DefaultLimitNOFILE=1048576` to
  `/etc/systemd/system.conf.d/99-limits.conf` only if the current
  setting is lower or missing. Without this, `fs.file-max` alone
  does not raise per-service limits.
- **Transparent Huge Pages (THP)**: creates a small
  `disable-thp.service` that disables THP now and on every boot,
  only if THP is not already disabled persistently.
- **Extra services**: disables `snapd` / `multipathd` only if they
  are present.

## Reboot behavior

- All 28 final sysctl values are stored in
  `/etc/sysctl.d/99-zz-custom-network.conf`, including values that were
  kept because the server was already better — so a reboot restores
  exactly the verified live state, not the script's targets.
- The THP service and the systemd limit file also persist.
- A reboot is recommended after the first apply so the service
  file-descriptor limit applies everywhere.

## Honest limits

- The comparison logic, dry-run, and idempotency have been tested
  with fake server values (typical defaults, a server that is better
  everywhere, and a second run changing nothing). The **live apply
  path has not yet been tested on a real server** — preview with
  `TUNE_DRY_RUN=1` first, then apply, and check the report.
- `net.ipv4.ip_forward = 1` and IPv6 forwarding are set because this
  is meant for a tunnel server. Do not run it unchanged on a server
  that must not forward traffic.
- `rp_filter = 2` (loose) is chosen for reverse tunnels; strict `1`
  can drop asymmetric tunnel traffic.
- There is deliberately **no maximum cap**: if a server already has
  a very large value (for example a 256 MB buffer), smart-tune warns
  about it but keeps it. On a small VPS such values can risk OOM —
  lowering them is left to you.
- On a 1-CPU VPS the CPU is usually the real bottleneck; tuning
  helps, but it cannot replace CPU or a faster network port.
