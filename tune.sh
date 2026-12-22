#!/usr/bin/env bash
# tune.sh - Smart network tuning for a Linux VPS (tunnel server)
#
# How it works:
#   1. Reads every parameter's CURRENT value on this server first.
#   2. Compares it with the script's target value, using a direction
#      per parameter (higher-is-better / lower-is-better / exact).
#   3. Only changes a parameter if the server's value is WORSE.
#      If the server is already better or equal, it is kept as-is.
#      There is NO maximum cap: very large server values are reported
#      but never lowered.
#   4. Writes the FINAL value of every parameter (the best of server
#      vs script) to /etc/sysctl.d/99-zz-custom-network.conf, so a reboot
#      keeps exactly what was verified live.
#   5. Prints a full report: changed vs kept, with before/after.
#
# It includes the mikan speed-tuning values in the same smart
# comparison:
#   - net.core.default_qdisc = fq                  (exact)
#   - net.ipv4.tcp_congestion_control = bbr        (exact)
#   - net.core.rmem_max = 16777216                 (higher-better)
#   - net.core.wmem_max = 16777216                 (higher-better)
# If BBR needs to be set, tcp_bbr is modprobed before applying.
#
# It never touches Ram.sh values: vm.swappiness,
# vm.vfs_cache_pressure, vm.overcommit_memory.
#
# Usage:
#   sudo bash tune.sh            apply smart tuning
#   TUNE_DRY_RUN=1 bash tune.sh  print what would happen, change nothing
#
# Testing hooks (dry-run only):
#   TUNE_FAKE_VALUES="net.core.somaxconn=128 ..."  fake current values
#   TUNE_FAKE_NOFILE=1024                          fake systemd NOFILE
#   TUNE_FAKE_THP=always                           fake THP state
#   TUNE_FAKE_SERVICES="snapd"                     fake present services

set -u

DRY_RUN="${TUNE_DRY_RUN:-0}"
SYSCTL_FILE="/etc/sysctl.d/99-zz-custom-network.conf"
LIMITS_FILE="/etc/systemd/system.conf.d/99-limits.conf"
THP_SERVICE="/etc/systemd/system/disable-thp.service"
TARGET_NOFILE=1048576

CHANGED=0
KEPT=0
BBR_CHANGED=0
REPORT_CHANGED=""
REPORT_KEPT=""
FINAL_LINES=""

# ---------------------------------------------------------------- helpers

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

# Current value of a sysctl key, or empty if unreadable.
# In dry-run with TUNE_FAKE_VALUES, reads from the fake list instead.
current_value() {
    local key="$1" pair
    if [ "$DRY_RUN" = "1" ] && [ -n "${TUNE_FAKE_VALUES:-}" ]; then
        for pair in $TUNE_FAKE_VALUES; do
            case "$pair" in
                "$key="*) printf '%s' "${pair#*=}" | tr ',' ' '; return 0 ;;
            esac
        done
        printf ''
        return 0
    fi
    sysctl -n "$key" 2>/dev/null | tr '\t' ' ' | sed 's/  */ /g; s/^ //; s/ $//'
}

is_number() { case "$1" in ''|*[!0-9-]*) return 1 ;; *) return 0 ;; esac; }

record_changed() { # key before after note
    CHANGED=$((CHANGED + 1))
    REPORT_CHANGED="${REPORT_CHANGED}  CHANGED  $1: $2 -> $3  ($4)
"
}
record_kept() { # key value note
    KEPT=$((KEPT + 1))
    REPORT_KEPT="${REPORT_KEPT}  KEPT     $1 = $2  ($3)
"
}
add_final() { # key value
    FINAL_LINES="${FINAL_LINES}$1 = $2
"
}

# Warn (but keep) when a kept server value is very large. No cap.
note_large() { # key value threshold
    if is_number "$2" && [ "$2" -gt "$3" ]; then
        warn "$1 = $2 is very large (above $3). Kept as-is (no cap), but watch RAM/OOM on a small VPS."
    fi
}

# ------------------------------------------------------- single-value keys

# higher-better: raise only if server is lower
tune_higher() { # key target explanation [large-threshold]
    local key="$1" target="$2" why="$3" large="${4:-0}"
    local cur; cur="$(current_value "$key")"
    if ! is_number "$cur"; then
        warn "Could not read $key (got '${cur:-empty}'); setting target $target."
        record_changed "$key" "${cur:-unknown}" "$target" "$why"
        add_final "$key" "$target"
        return
    fi
    if [ "$cur" -lt "$target" ]; then
        record_changed "$key" "$cur" "$target" "$why"
        add_final "$key" "$target"
    else
        record_kept "$key" "$cur" "server already >= $target; $why"
        add_final "$key" "$cur"
        [ "$large" -gt 0 ] && note_large "$key" "$cur" "$large"
    fi
}

# lower-better: lower only if server is higher
tune_lower() { # key target explanation
    local key="$1" target="$2" why="$3"
    local cur; cur="$(current_value "$key")"
    if ! is_number "$cur"; then
        warn "Could not read $key (got '${cur:-empty}'); setting target $target."
        record_changed "$key" "${cur:-unknown}" "$target" "$why"
        add_final "$key" "$target"
        return
    fi
    if [ "$cur" -gt "$target" ]; then
        record_changed "$key" "$cur" "$target" "$why"
        add_final "$key" "$target"
    else
        record_kept "$key" "$cur" "server already <= $target; $why"
        add_final "$key" "$cur"
    fi
}

# exact: set only if different (no bigger/smaller meaning)
tune_exact() { # key target explanation
    local key="$1" target="$2" why="$3"
    local cur; cur="$(current_value "$key")"
    if [ "$cur" = "$target" ]; then
        record_kept "$key" "$cur" "already exact; $why"
        add_final "$key" "$cur"
    else
        record_changed "$key" "${cur:-unknown}" "$target" "$why"
        add_final "$key" "$target"
        [ "$key" = "net.ipv4.tcp_congestion_control" ] && BBR_CHANGED=1
    fi
}

# ------------------------------------------------------- triple-value keys
# tcp_rmem / tcp_wmem / tcp_mem: compare each of the 3 numbers
# separately, raise only the fields that are lower (higher-better).
tune_triple() { # key "a b c" explanation [large-threshold-for-max]
    local key="$1" target="$2" why="$3" large="${4:-0}"
    local cur; cur="$(current_value "$key")"
    # shellcheck disable=SC2086
    set -- $target; local t1=$1 t2=$2 t3=$3
    # shellcheck disable=SC2086
    set -- $cur;    local c1=${1:-} c2=${2:-} c3=${3:-}
    if ! is_number "$c1" || ! is_number "$c2" || ! is_number "$c3"; then
        warn "Could not read $key (got '${cur:-empty}'); setting target $target."
        record_changed "$key" "${cur:-unknown}" "$target" "$why"
        add_final "$key" "$target"
        return
    fi
    local f1=$c1 f2=$c2 f3=$c3
    [ "$f1" -lt "$t1" ] && f1=$t1
    [ "$f2" -lt "$t2" ] && f2=$t2
    [ "$f3" -lt "$t3" ] && f3=$t3
    local final="$f1 $f2 $f3"
    if [ "$final" = "$c1 $c2 $c3" ]; then
        record_kept "$key" "$cur" "every field already >= target $target; $why"
        add_final "$key" "$cur"
        [ "$large" -gt 0 ] && note_large "$key (max field)" "$c3" "$large"
    else
        record_changed "$key" "$cur" "$final" "raised only the lower fields toward $target; $why"
        add_final "$key" "$final"
    fi
}

# ------------------------------------------------------------------- main

if [ "$DRY_RUN" != "1" ] && [ "$(id -u)" -ne 0 ]; then
    say "Please run as root:  sudo bash tune.sh"
    say "(Or preview safely with:  TUNE_DRY_RUN=1 bash tune.sh)"
    exit 1
fi

say "== Smart network tuning =="
if [ "$DRY_RUN" = "1" ]; then
    say "DRY-RUN mode: nothing will be changed."
fi
say "Rule: only change a parameter if this server's value is worse."
say "Better or equal server values are kept. No maximum cap."
say ""

# --- mikan speed tuning (same smart comparison, no cap) ---
tune_exact  net.core.default_qdisc            fq       "fq queueing discipline for BBR pacing"
tune_exact  net.ipv4.tcp_congestion_control   bbr      "BBR congestion control, better on a lossy path"
tune_higher net.core.rmem_max                 16777216 "max receive buffer, prevents UDP/WireGuard drops" 33554432
tune_higher net.core.wmem_max                 16777216 "max send buffer, prevents UDP/WireGuard drops" 33554432

# --- Higher is better: raise only if the server is lower ---
tune_higher net.core.somaxconn            4096    "listen queue for many connections"
tune_higher net.core.netdev_max_backlog   16384   "receive queue before drops"
tune_higher net.ipv4.tcp_max_syn_backlog  4096    "half-open connection queue"
tune_higher net.core.rmem_default         131072  "default receive buffer" 1048576
tune_higher net.core.wmem_default         131072  "default send buffer" 1048576
tune_triple net.ipv4.tcp_rmem "4096 87380 16777216" "TCP receive buffer min/default/max" 33554432
tune_triple net.ipv4.tcp_wmem "4096 65536 16777216" "TCP send buffer min/default/max" 33554432
tune_higher net.ipv4.tcp_max_orphans      4096    "orphan sockets allowed"
tune_higher fs.file-max                   2097152 "system-wide open files"
tune_higher net.ipv4.tcp_syn_retries      6       "SYN retries on a lossy path"

# --- Lower is better: lower only if the server is higher ---
tune_lower net.ipv4.tcp_fin_timeout       15  "closed sockets freed sooner"
tune_lower net.ipv4.tcp_keepalive_time    300 "dead connections detected sooner"
tune_lower net.ipv4.tcp_keepalive_intvl   15  "keepalive probe interval"
tune_lower net.ipv4.tcp_synack_retries    2   "SYN-ACK retries"
tune_lower net.ipv4.tcp_orphan_retries    2   "orphan retries"

# --- Exact value: set only if different ---
tune_exact net.ipv4.tcp_tw_reuse          1 "reuse TIME_WAIT sockets"
tune_exact net.ipv4.tcp_fastopen          3 "TCP Fast Open client+server (bitmask)"
tune_exact net.ipv4.tcp_mtu_probing       1 "path MTU probing when black holes appear"
tune_exact net.ipv4.tcp_keepalive_probes  5 "keepalive probes before drop"
tune_exact net.ipv4.ip_forward            1 "forwarding for the tunnel"
tune_exact net.ipv6.conf.all.forwarding   1 "IPv6 forwarding for the tunnel"
tune_exact net.ipv4.conf.all.rp_filter    2 "loose reverse-path filter for reverse tunnels"
tune_exact net.ipv4.conf.default.rp_filter 2 "loose reverse-path filter for new interfaces"
tune_triple net.ipv4.tcp_mem "16384 32768 65536" "TCP memory pages low/pressure/max" 131072

# ------------------------------------------------------------ report first
say "-- Changed ($CHANGED) --"
[ -n "$REPORT_CHANGED" ] && printf '%s' "$REPORT_CHANGED" || say "  (none)"
say ""
say "-- Kept, server already better or equal ($KEPT) --"
[ -n "$REPORT_KEPT" ] && printf '%s' "$REPORT_KEPT" || say "  (none)"
say ""

# ------------------------------------------------------------ apply sysctl
if [ "$DRY_RUN" = "1" ]; then
    say "DRY-RUN: would write final values to $SYSCTL_FILE:"
    printf '%s' "$FINAL_LINES" | sed 's/^/  /'
    [ "$BBR_CHANGED" -eq 1 ] && say "DRY-RUN: would run: modprobe tcp_bbr (before applying BBR)"
    say "DRY-RUN: would run: sysctl --system"
else
    if [ -f /etc/sysctl.d/99-custom-network.conf ]; then
        cp -a /etc/sysctl.d/99-custom-network.conf /etc/sysctl.d/99-custom-network.conf.bak
        rm -f /etc/sysctl.d/99-custom-network.conf
        say "Migrated old /etc/sysctl.d/99-custom-network.conf (backup kept)"
    fi
    if [ -f "$SYSCTL_FILE" ]; then
        cp -a "$SYSCTL_FILE" "${SYSCTL_FILE}.bak"
        say "Backed up existing $SYSCTL_FILE to ${SYSCTL_FILE}.bak"
    fi
    {
        say "# Written by tune.sh - final values (best of server vs script)."
        say "# Ram.sh values (swappiness/cache_pressure/overcommit) are"
        say "# intentionally not here. mikan values (fq/BBR/rmem_max/wmem_max)"
        say "# are included above as final best-of values."
        printf '%s' "$FINAL_LINES"
    } > "$SYSCTL_FILE"
    say "Wrote final values to $SYSCTL_FILE"
    if [ "$BBR_CHANGED" -eq 1 ]; then
        modprobe tcp_bbr 2>/dev/null || warn "modprobe tcp_bbr failed; BBR may not apply if the module is unavailable."
        say "Loaded tcp_bbr module before applying BBR."
    fi
    sysctl --system >/dev/null
    say "Applied live with: sysctl --system"
fi
say ""

# ------------------------------------------------- ulimit for systemd svcs
say "-- Service file-descriptor limit --"
cur_nofile=""
if [ "$DRY_RUN" = "1" ] && [ -n "${TUNE_FAKE_NOFILE:-}" ]; then
    cur_nofile="$TUNE_FAKE_NOFILE"
elif [ -f "$LIMITS_FILE" ]; then
    cur_nofile="$(sed -n 's/^[[:space:]]*DefaultLimitNOFILE=//p' "$LIMITS_FILE" | tail -1)"
fi
if is_number "$cur_nofile" && [ "$cur_nofile" -ge "$TARGET_NOFILE" ]; then
    say "  KEPT     DefaultLimitNOFILE = $cur_nofile (already >= $TARGET_NOFILE)"
elif [ "$DRY_RUN" = "1" ]; then
    say "  CHANGED  DefaultLimitNOFILE: ${cur_nofile:-missing} -> $TARGET_NOFILE (dry-run, not written)"
else
    mkdir -p "$(dirname "$LIMITS_FILE")"
    printf '[Manager]\nDefaultLimitNOFILE=%s\n' "$TARGET_NOFILE" > "$LIMITS_FILE"
    systemctl daemon-reexec
    say "  CHANGED  DefaultLimitNOFILE: ${cur_nofile:-missing} -> $TARGET_NOFILE (reboot or service restart to take effect)"
fi
say ""

# ------------------------------------------------------------- THP disable
say "-- Transparent Huge Pages (THP) --"
thp_state=""
if [ "$DRY_RUN" = "1" ] && [ -n "${TUNE_FAKE_THP:-}" ]; then
    thp_state="$TUNE_FAKE_THP"
elif [ -r /sys/kernel/mm/transparent_hugepage/enabled ]; then
    thp_state="$(sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/kernel/mm/transparent_hugepage/enabled)"
fi
if [ -f "$THP_SERVICE" ] && [ "$thp_state" = "never" ]; then
    say "  KEPT     THP already disabled persistently ($THP_SERVICE exists)"
elif [ "$DRY_RUN" = "1" ]; then
    say "  CHANGED  THP state '${thp_state:-unknown}' -> would create $THP_SERVICE and enable it (dry-run)"
else
    cat > "$THP_SERVICE" <<'EOF'
[Unit]
Description=Disable Transparent Huge Pages
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c "echo never > /sys/kernel/mm/transparent_hugepage/enabled; echo never > /sys/kernel/mm/transparent_hugepage/defrag"
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now disable-thp.service
    say "  CHANGED  THP disabled now and on every boot ($THP_SERVICE)"
fi
say ""

# ------------------------------------------------------- extra services off
say "-- Extra services --"
for svc in snapd multipathd; do
    present=0
    if [ "$DRY_RUN" = "1" ] && [ -n "${TUNE_FAKE_SERVICES:-}" ]; then
        case " $TUNE_FAKE_SERVICES " in *" $svc "*) present=1 ;; esac
    elif command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files "${svc}.service" >/dev/null 2>&1 \
         && systemctl list-unit-files "${svc}.service" 2>/dev/null | grep -q "^${svc}\.service"; then
        present=1
    fi
    if [ "$present" -eq 0 ]; then
        say "  KEPT     $svc not present, nothing to do"
    elif [ "$DRY_RUN" = "1" ]; then
        say "  CHANGED  $svc present -> would disable it (dry-run)"
    elif systemctl is-enabled "$svc" >/dev/null 2>&1 || systemctl is-active --quiet "$svc" 2>/dev/null; then
        systemctl disable --now "$svc" 2>/dev/null || true
        say "  CHANGED  $svc disabled"
    else
        say "  KEPT     $svc already disabled"
    fi
done
say ""
say "Done. Changed: $CHANGED, kept: $KEPT."
if [ "$DRY_RUN" != "1" ]; then
    say "Reboot recommended so the service limit applies everywhere."
    say "Running tune.sh again should change nothing (idempotent)."
fi
