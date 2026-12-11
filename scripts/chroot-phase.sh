#!/usr/bin/env bash
#
# chroot-phase.sh — the per-phase chroot lifecycle safety floor (S3-S8).
#
# Every in-chroot stage runs:
#   begin <root> [--esp DEV]   copy the host DNS file, mount dev/proc/sys
#                              (+run), mount the ESP, then the 5-check
#                              health gate.
#   exec  <root> -- <cmd>      chroot <root> /bin/bash -c "<cmd>", bounded by a
#                              timeout, process-group tracked and persisted.
#   end   <root>               kill every tracked group, then LIFO-unmount
#                              efi, run, sys, proc, dev.
#
# Ported from server-setup-live/src:
#   chroot.rs::copy_dns_info            chroot.rs:44-60     (dangling-symlink fix)
#   chroot.rs::prepare_env              chroot.rs:69-84     (mount.rs:120-169)
#   chroot.rs::execute                  chroot.rs:135-157   (`chroot ROOT /bin/bash -c CMD`)
#   chroot.rs::cleanup_env              chroot.rs:192-211   (pid list -> kill(-pid) per group)
#   mount.rs::MountManager              mount.rs:248-255    (LIFO unmount)
#   mount.rs::host_is_mounted           mount.rs:264-267
#   orchestrator.rs::run_phase          orchestrator.rs:600-761
#     - resolv.conf copy               orchestrator.rs:614
#     - prepare_env                    orchestrator.rs:615
#     - ESP mount at {root}/efi        orchestrator.rs:621-660 (skip when the host
#                                      path is already mounted, orchestrator.rs:651)
#     - health gate                    orchestrator.rs:662-746
#     - cleanup                        orchestrator.rs:750-752
#   portage.rs::sync                    portage.rs:21-45    (webrsync first, --sync fallback)
#   shell.rs timeout wrapper + setpgid + PR_SET_PDEATHSIG   shell.rs:212-288
#   signal_guard.rs ACTIVE_PGID model                        signal_guard.rs:1-21
#
# The structural difference from the Rust: begin/exec/end are SEPARATE process
# invocations, so the in-process `ACTIVE_PGID` (signal_guard.rs:29) cannot reach
# `end`. Every exec therefore appends its child's process-group id to
# <root>/.chroot-phase.pids (one pgid per line), and end kills EVERY group in
# that file. Killing only the last pgid would lose the groups of earlier execs
# (e.g. an emerge group still building when a later exec produced another one).
#
# Process-group contract (the execv fix, synthesis §4.1):
#   The exec wrapper (a python3 process) calls setpgid(0, 0) so its own pid is
#   a process-group id, reports it on the tag channel, and then exec(2)s the
#   `timeout` argv — it BECOMES `timeout` (no fork). `timeout` keeps the
#   command tree in its own process group (timeout.c: `setpgid(0, 0)` on itself
#   before forking; the child inherits the group), so
#       persisted pgid == timeout's pid == the tree's pgid
#   and the shell's `wait` on that pid returns the tree's exit status. A fork
#   (subprocess.Popen) between the wrapper and `timeout` would break exactly
#   this: the tree would sit in `timeout`'s group, not the wrapper's, and
#   kill(-wrapper_pid) would never reach the emerge. The setpriv/Popen path
#   exists only as a fallback (no prctl, no timeout binary).
#
# ESP ownership (synthesis §6):
#   `begin` writes <root>/.chroot-phase.efi-ours when IT mounts the ESP. `end`
#   unmounts the ESP only when the marker is present, so a host-owned ESP
#   (from `provision-disk attach`) is never dropped by a phase teardown.
#
# `end` idempotence (synthesis §4.3):
#   `end` works when called before `begin` (the "crashed phase, clean up"
#   case): it kills the tracked groups if the pidfile exists, unmounts what
#   is mounted, cleans the pidfile, and settles udev — without requiring
#   /proc to be mounted.
#
# Usage:
#   chroot-phase.sh begin <root> [--config FILE] [--esp DEV]
#   chroot-phase.sh exec <root> -- <cmd> [--timeout SECONDS] [--config FILE]
#   chroot-phase.sh end <root> [--config FILE]
#
# <root> is the host-side mount target of the Gentoo root ($ROOT, config ARGPY).
# --config supplies the health-gate and timeout settings:
#   begin: min_root_free_gb (default 5).
#   exec:  global_timeout (default 3600); --timeout wins over it.
#   end:   accepted for a uniform invocation (unused).
# --esp DEV overrides the ESP device (works with no config file at all).
# The health-gate auto-sync is hard-bounded at 1800 s, exactly as
# orchestrator.rs:679 `portage.sync(Some(1800))`.

set -euo pipefail

SUBCOMMAND=""
ROOT=""
CONFIG_FILE=""
CMD=""
TIMEOUT_OVERRIDE=""
ESP_DEV=""

# Config merged file (section:key \t value lines); removed on exit.
CFG_FILE=""
# Diagnostics from the exec wrapper, captured per exec; removed on exit.
EXEC_WRAPPER_LIB=""
EXEC_STDERR=""
# Private dir for the per-exec channel FIFOs (0700); removed on exit.
EXEC_TMP_DIR=""

# Health-gate / timeout defaults (config.rs:620; config/example.noml:59-61).
HEALTH_SYNC_TIMEOUT=1800
# Falls back to this when no config supplies global_timeout.
DEFAULT_GLOBAL_TIMEOUT=3600
MIN_ROOT_FREE_GB=5
MIN_ROOT_FREE_GB_SET=0

log() {
    printf 'chroot-phase: %s\n' "$*"
}

warn() {
    printf 'chroot-phase: WARNING: %s\n' "$*" >&2
}

die() {
    printf 'chroot-phase: ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage:
  chroot-phase.sh begin <root> [--config FILE] [--esp DEV]
  chroot-phase.sh exec <root> -- <cmd> [--timeout SECONDS] [--config FILE]
  chroot-phase.sh end <root> [--config FILE]

  begin   Copy the host /etc/resolv.conf into <root>/etc/; mount dev (rbind +
          --make-rslave), proc, sys (rbind + --make-rslave), run (bind +
          --make-slave); mount the ESP at <root>/efi if not already mounted
          (and write the ownership marker); run the 5-check health gate
          (DNS ping, portage tree with webrsync-first auto-sync, eselect
          profile, disk space, memory). Any failed check aborts.
  exec    chroot <root> /bin/bash -c "<cmd>" in its own process group, bounded
          by a timeout, and persist the group id to <root>/.chroot-phase.pids
          so a later end kills it.
  end     Idempotent: kill every tracked group in <root>/.chroot-phase.pids
          (SIGTERM, then SIGKILL on survivors), unmount the ESP we own
          (ownership marker) strictly first, then LIFO-unmount run, sys,
          proc, dev; settle udev. Safe to run before begin.

  --config FILE  NOML config (config/example.noml format) supplying
                 min_root_free_gb and global_timeout.
  --timeout N    exec timeout in seconds; overrides the config value.
  --esp DEV      ESP block device to mount at <root>/efi (overrides the
                 config's PRIMARY_DRIVE; works with no config file).
EOF
}

cleanup() {
    if [ -n "${CFG_FILE:-}" ] && [ -f "$CFG_FILE" ]; then
        rm -f "$CFG_FILE"
    fi
    if [ -n "${EXEC_WRAPPER_LIB:-}" ] && [ -f "$EXEC_WRAPPER_LIB" ]; then
        rm -f "$EXEC_WRAPPER_LIB"
    fi
    if [ -n "${EXEC_STDERR:-}" ] && [ -f "$EXEC_STDERR" ]; then
        rm -f "$EXEC_STDERR"
    fi
    if [ -n "${EXEC_TMP_DIR:-}" ] && [ -d "$EXEC_TMP_DIR" ]; then
        rm -r "$EXEC_TMP_DIR"
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Config. Parse the NOML subset the scripts need: top-level `key = value`
# lines, where the section is "top" until the first [TABLE] or [[ARRAY]].
# Emits one tab-separated "section:key\tvalue" line per key — the same shape as
# scripts/provision-disk.sh:123-175.
# ---------------------------------------------------------------------------
parse_config() {
    local file=$1
    [ -f "$file" ] || die "config file '$file' not found"
    rm -f "$CFG_FILE"
    CFG_FILE=$(mktemp) || die "cannot create temporary file"

    awk '
        function trim(s) { sub(/^[ \t\r]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
        function strip_comment(s,   i, c, quoted, out) {
            quoted = 0
            out = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (c == "\"") { quoted = 1 - quoted }
                if (c == "#" && quoted == 0) { break }
                out = out c
            }
            return out
        }
        BEGIN { section = "top" }
        {
            line = trim(strip_comment($0))
            if (line == "") { next }
            if (line ~ /^\[\[.*\]\]$/) { section = "array"; next }
            if (line ~ /^\[[A-Za-z0-9_-]+\]$/) {
                section = tolower(substr(line, 2, length(line) - 2))
                next
            }
            eq = index(line, "=")
            if (eq == 0) { next }
            key = trim(substr(line, 1, eq - 1))
            val = trim(substr(line, eq + 1))
            if (substr(val, 1, 1) == "\"") {
                rest = substr(val, 2)
                qpos = index(rest, "\"")
                if (qpos == 0) { val = "" } else { val = substr(rest, 1, qpos - 1) }
            } else {
                sub(/[ \t].*$/, "", val)
            }
            val = trim(val)
            print section ":" key "\t" val
        }
    ' "$file" > "$CFG_FILE" || die "failed to parse config '$file'"
}

# getval <section> <key> — prints the value, returns non-zero when absent.
getval() {
    local section=$1
    local key=$2
    awk -F '\t' -v want="$section:$key" '
        $1 == want { print $2; found = 1; exit }
        END { exit !found }
    ' "$CFG_FILE"
}

getval_int() {
    local section=$1
    local key=$2
    local value
    value=$(getval "$section" "$key" || true)
    [[ ${value:-} =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$((10#$value))"
}

# load_config — parse the config once. The helpers call this, so repeated calls
# must not lose earlier settings (MIN_ROOT_FREE_GB_SET tracks whether begin has
# already read min_root_free_gb). Returns non-zero when no --config was given.
load_config() {
    if [ -z "${CFG_FILE:-}" ] || ! [ -f "$CFG_FILE" ]; then
        [ -n "$CONFIG_FILE" ] || { warn "no config file (--config absent)"; return 1; }
        [ -f "$CONFIG_FILE" ] || die "config file '$CONFIG_FILE' not found"
        parse_config "$CONFIG_FILE"
    fi
    if [ "$MIN_ROOT_FREE_GB_SET" -eq 0 ]; then
        if value=$(getval_int top min_root_free_gb); then
            MIN_ROOT_FREE_GB=$value
            MIN_ROOT_FREE_GB_SET=1
        fi
    fi
    return 0
}
# ---------------------------------------------------------------------------
# Shared helpers.
# ---------------------------------------------------------------------------

# The app runs natively on the target (plan §0); only root can mount/chroot.
# Port of the root gate (lib.rs:54-58).
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "must be run as root (lib.rs:54-58)"
    fi
}

# validate_root <root> — the plan §7 guard (MIGRATION-PLAN.md:253-257): an empty
# or mis-specified root must never expand "$root/<point>" to the host's own
# /dev, /proc, /sys, /run, and must never resolve to '/'.
validate_root() {
    local root=$1
    if [ -z "$root" ] || ! [ -d "$root" ]; then
        die "root '$root' is empty or not a directory"
    fi
    if [ "$(realpath "$root")" = "/" ]; then
        die "refusing to operate on the host root '/'"
    fi
}

# get_partition_path <dev> <1-based number> — lib.rs:75-81: nvme/loop/mmcblk
# devices use "<dev>p<N>"; everything else "<dev><N>".
get_partition_path() {
    local dev=$1
    local num=$2
    case "$dev" in
        *nvme* | *loop* | *mmcblk*) printf '%s' "${dev}p${num}" ;;
        *) printf '%s' "${dev}${num}" ;;
    esac
}

# host_is_mounted <path> — mount.rs:264-267: match the realpath against the
# second field of /proc/mounts (the kernel normalises the mount-point path;
# bind mounts appear there too, so this is bind-mount-aware).
host_is_mounted() {
    local path=$1
    local resolved
    resolved=$(realpath "$path" 2>/dev/null || true)
    awk -v p="$path" -v r="$resolved" '$2 == p || $2 == r { found = 1 } END { exit !found }' /proc/mounts
}

# is_mounted <path> — a bare directory is not a mount. `mountpoint -q` is the
# exact probe: `findmnt --target` would report the ENCLOSING mount (e.g. a
# tmpfs /tmp) for a plain directory inside it, and the mount would be skipped.
is_mounted() {
    mountpoint -q "$1"
}

# mount_pseudo <root> <dev|proc|sys|run> — mount.rs::pseudo_new
# (mount.rs:120-169): dev/sys `--rbind` + `--make-rslave`, proc `--types proc`,
# run `--bind` + `--make-slave`. Idempotent: an already-mounted point is
# skipped, so a resumed phase does not stack a second layer.
mount_pseudo() {
    local root=$1
    local point=$2
    local target="$root/$point"
    mkdir -p "$target"
    if is_mounted "$target"; then
        log "$point already mounted at $target; skipping mount"
        return 0
    fi
    case "$point" in
        proc)
            mount --types proc /proc "$target" \
                || die "mount --types proc /proc $target failed (mount.rs:140)"
            ;;
        dev | sys)
            mount --rbind "/$point" "$target" \
                || die "mount --rbind /$point $target failed (mount.rs:141)"
            mount --make-rslave "$target" \
                || die "mount --make-rslave $target failed (mount.rs:155)"
            ;;
        run)
            mount --bind /run "$target" \
                || die "mount --bind /run $target failed (mount.rs:142)"
            mount --make-slave "$target" \
                || die "mount --make-slave $target failed (mount.rs:156)"
            ;;
        *)
            die "unsupported pseudo mount point '$point'"
            ;;
    esac
    log "mounted $point at $target"
}

# copy_dns_info <root> — chroot.rs::copy_dns_info (chroot.rs:44-60): remove the
# destination when it exists OR is a dangling symlink (cp refuses to write
# through one), then `cp --dereference /etc/resolv.conf`.
# /etc/hosts is deliberately NOT copied: render-config.sh generates the
# target's hosts file from the configured hostname (chroot.rs:36-40).
copy_dns_info() {
    local root=$1
    local dest="$root/etc/resolv.conf"
    mkdir -p "$root/etc"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        rm -f "$dest" || die "cannot remove stale $dest"
    fi
    cp --dereference /etc/resolv.conf "$dest" \
        || die "cp --dereference /etc/resolv.conf $dest failed (chroot.rs:56-59)"
    log "copied host /etc/resolv.conf -> $dest"
}

# mount_esp <root> [esp_dev] — orchestrator.rs:621-660. The ESP is
# PRIMARY_DRIVE's efi partition (get_partition_path, orchestrator.rs:627-636);
# the optional esp_dev argument (from --esp) overrides the config lookup, so
# the ESP can be mounted with no config file at all. Mount it at {root}/efi
# only when the host path is not already a mount point (orchestrator.rs:651:
# the long-lived host mount manager owns that mount, and re-mounting it would
# be a no-op at best). When WE mount it, write the ownership marker so `end`
# knows the ESP is ours to unmount (a host-owned ESP must survive teardown).
mount_esp() {
    local root=$1
    local esp_dev="${2:-}"
    local dev

    mkdir -p "$root/efi"

    if [ -z "$esp_dev" ]; then
        if ! load_config; then
            warn "skipping the ESP mount at $root/efi (no config for PRIMARY_DRIVE; pass --esp DEV)"
            return 0
        fi
        dev=$(getval top PRIMARY_DRIVE || true)
        if [ -z "$dev" ]; then
            warn "PRIMARY_DRIVE not found in the config; skipping the ESP mount at $root/efi (pass --esp DEV)"
            return 0
        fi
        esp_dev=$(get_partition_path "$dev" 1)
    fi

    if host_is_mounted "$root/efi"; then
        log "ESP already mounted at $root/efi; skipping (host-owned; end will not unmount it)"
        return 0
    fi
    mount "$esp_dev" "$root/efi" \
        || die "mount $esp_dev -> $root/efi failed (orchestrator.rs:653)"
    printf '%s\n' "$esp_dev" > "$root/.chroot-phase.efi-ours" \
        || die "cannot write the ESP ownership marker $root/.chroot-phase.efi-ours"
    log "mounted ESP $esp_dev -> $root/efi (ownership marker written; tracked for end)"
}

# run_in_chroot <root> <cmd> — `chroot <root> /bin/bash -c "<cmd>"`
# (chroot.rs:135-143).
run_in_chroot() {
    chroot "$1" /bin/bash -c "$2"
}

# ---------------------------------------------------------------------------
# Health gate — orchestrator.rs:662-746. Five checks, each aborts on failure:
#   1. DNS:      ping -c1 -W2 google.com                  orchestrator.rs:662-669
#   2. Tree:     ls -d /var/db/repos/gentoo; if missing, auto-sync
#                (emerge-webrsync first, emerge --sync fallback, each bounded
#                1800 s — portage.rs:21-45), then re-check
#                                                       orchestrator.rs:671-693
#   3. Profile:  eselect profile list                    orchestrator.rs:695-700
#   4. Disk:     df -Pk / available KB >= min_root_free_gb GiB
#                                                       orchestrator.rs:702-724
#   5. Memory:   free -m available MB >= 1024            orchestrator.rs:726-746
# The Rust runs these checks in a chroot exec. Each is spawned through
# exec_bounded so a hung probe is killable and every group stays tracked.
#
# Die-swallow fix (synthesis §4.5): a COMMAND failure of the probe
# (timeout/kill, exit 124/137/143, wrapper death) and INVALID probe output are
# distinct errors, matching the Rust's two branches
# (orchestrator.rs:704-710 "Could not check disk space" vs :720-724 "Invalid
# disk space output"). The old `kb=$(... || true)` swallowed the timeout's 124
# and reported "Invalid ... output" on an empty value.
# ---------------------------------------------------------------------------
health_gate() {
    local root=$1
    local kb mb required_kb

    log "health gate 1/5: DNS resolution (ping -c1 -W2 google.com)"
    exec_bounded "$root" 'ping -c1 -W2 google.com' 120 >/dev/null 2>&1 \
        || die "Environment Health Gate failed: DNS resolution not working (orchestrator.rs:662-669)"

    log "health gate 2/5: portage tree (/var/db/repos/gentoo)"
    if ! exec_bounded "$root" 'ls -d /var/db/repos/gentoo' 120 >/dev/null 2>&1; then
        # webrsync first, plain --sync as the fallback (portage.rs:21-45);
        # each bounded at 1800 s (orchestrator.rs:679).
        log "portage tree missing; syncing (emerge-webrsync, fallback emerge --sync, timeout ${HEALTH_SYNC_TIMEOUT}s) (portage.rs:21-45)"
        if ! exec_bounded "$root" 'emerge-webrsync' "$HEALTH_SYNC_TIMEOUT" >/dev/null 2>&1; then
            exec_bounded "$root" 'emerge --sync' "$HEALTH_SYNC_TIMEOUT" >/dev/null 2>&1 \
                || die "Environment Health Gate failed: Portage tree missing and sync failed (orchestrator.rs:679-683)"
        fi
        exec_bounded "$root" 'ls -d /var/db/repos/gentoo' 120 >/dev/null 2>&1 \
            || die "Environment Health Gate failed: Portage tree still missing after sync (orchestrator.rs:685-692)"
        log "portage tree present after sync"
    fi

    log "health gate 3/5: eselect profile list"
    exec_bounded "$root" 'eselect profile list' 120 >/dev/null 2>&1 \
        || die "Environment Health Gate failed: Profile not configured (orchestrator.rs:695-700)"

    log "health gate 4/5: disk space on / (min_root_free_gb=${MIN_ROOT_FREE_GB})"
    kb=""
    if ! kb=$(exec_bounded "$root" "df -Pk / | awk 'NR==2 {print \$4}'" 120 2>/dev/null | tr -d '[:space:]'); then
        die "Environment Health Gate failed: Could not check disk space (orchestrator.rs:704-710)"
    fi
    [[ ${kb:-} =~ ^[0-9]+$ ]] \
        || die "Environment Health Gate failed: Invalid disk space output (orchestrator.rs:720-724)"
    required_kb=$((MIN_ROOT_FREE_GB * 1024 * 1024))
    ((10#$kb >= required_kb)) \
        || die "Environment Health Gate failed: Insufficient disk space. Only $kb KB available, ${MIN_ROOT_FREE_GB} GB required (min_root_free_gb) (orchestrator.rs:713-719)"

    log "health gate 5/5: memory on the target (min 1024 MB)"
    mb=""
    if ! mb=$(exec_bounded "$root" "free -m | grep Mem | awk '{print \$4}'" 120 2>/dev/null | tr -d '[:space:]'); then
        die "Environment Health Gate failed: Could not check memory (orchestrator.rs:726-730)"
    fi
    [[ ${mb:-} =~ ^[0-9]+$ ]] \
        || die "Environment Health Gate failed: Invalid memory output (orchestrator.rs:742-746)"
    ((10#$mb >= 1024)) \
        || die "Environment Health Gate failed: Insufficient memory. Only $mb MB available, 1GB required (orchestrator.rs:736-741)"

    log "health gate passed (DNS, portage tree, profile, disk space, memory)"
}
# ---------------------------------------------------------------------------
# Process-group kill.
# ---------------------------------------------------------------------------

# pids_file <root> — the persisted pgid store for the root. It lives in the
# root itself so `end` finds it without a config.
pids_file() {
    printf '%s/.chroot-phase.pids' "$1"
}

# read_pgids <file> — one integer per line. A malformed or zero line is
# skipped: `kill(-0)` would target OUR own process group, so 0 is the reserved
# "nothing to kill" sentinel (signal_guard.rs:26-29).
read_pgids() {
    local file=$1
    local pgid
    while IFS= read -r pgid || [ -n "$pgid" ]; do
        pgid=${pgid//[[:space:]]/}
        [[ $pgid =~ ^[0-9]+$ ]] || continue
        ((10#$pgid > 0)) || continue
        printf '%s\n' "$((10#$pgid))"
    done < "$file"
}

# kill_wrapper <pid> — synthesis §4.2 guard. A `kill -TERM -- -<pid>` is only
# safe when <pid> really is a process-group leader (pgid == pid). If the
# wrapper died BEFORE its setpgid, its pid still sits in the CALLER's group
# (the install shell's) and the group kill would hit the shell itself. When
# the pgid cannot be verified (process already gone, not a leader), a
# single-pid TERM is always safe.
kill_wrapper() {
    local pid=$1
    local pgid
    pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)
    if [ -n "$pgid" ] && [ "$pgid" = "$pid" ]; then
        kill -TERM -- "-$pid" 2>/dev/null || true
    else
        kill -TERM -- "$pid" 2>/dev/null || true
    fi
}

# kill_tracked <root> — read the pidfile and kill(-pgid) EVERY group in it
# (chroot.rs:192-211: iterate the accumulated pid list, ignore an
# already-exited group). SIGTERM first so emerge/xz can flush and its
# subprocesses go down with the group; SIGKILL survivors after a short grace
# period (4 x 0.5 s), so `end` never leaves a mount-busy orphan.
kill_tracked() {
    local root=$1
    local file pgid ticks grace_ticks=4
    local alive=0
    local -a pgids=()

    file=$(pids_file "$root")
    if ! [ -f "$file" ]; then
        log "no pidfile at $file; nothing to kill"
        return 0
    fi

    mapfile -t pgids < <(read_pgids "$file")
    if [ "${#pgids[@]}" -eq 0 ]; then
        log "pidfile $file lists no live groups"
        rm -f "$file"
        return 0
    fi

    log "killing ${#pgids[@]} tracked process group(s) from $file"
    for pgid in "${pgids[@]}"; do
        kill -TERM -- "-$pgid" 2>/dev/null || true
        log "SIGTERM -> process group $pgid"
    done

    # Grace period: poll for the groups to disappear, then SIGKILL survivors.
    for ((ticks = 0; ticks < grace_ticks; ticks++)); do
        alive=0
        for pgid in "${pgids[@]}"; do
            if kill -0 -- "-$pgid" 2>/dev/null; then
                alive=1
                break
            fi
        done
        ((alive == 0)) && break
        sleep 0.5
    done
    if ((alive)); then
        for pgid in "${pgids[@]}"; do
            if kill -0 -- "-$pgid" 2>/dev/null; then
                log "SIGKILL -> still-live process group $pgid"
                kill -KILL -- "-$pgid" 2>/dev/null || true
            fi
        done
    fi

    rm -f "$file"
    log "tracked groups killed; removed $file"
}

# ---------------------------------------------------------------------------
# The exec wrapper. Port of the Rust pre_exec + timeout wrapper (shell.rs:212-288)
# and ACTIVE_PGID registration (shell.rs:241):
#   1. setpgid(0, 0)  -> own process group (pgid == pid), so kill(-pgid)
#      reaches only this command tree;
#   2. PR_SET_PDEATHSIG(SIGTERM) -> a caller that dies (including SIGKILL)
#      kills the direct child, so no build runs into an unmounted tree;
#   3. report the pgid on fd 3 exactly once (a line, flushed) BEFORE the
#      command starts, so the shell can persist it;
#   4. exec(2) `timeout -k 10 SECONDS chroot ROOT /bin/bash -c CMD` (NO fork):
#      the wrapper BECOMES timeout, so persisted pgid == timeout pid == the
#      tree's pgid (synthesis §4.1), and the shell's `wait` returns the tree's
#      exit status. `timeout` SIGTERMs at SECONDS and SIGKILLs 10 s later.
#   5. fallback ONLY (no prctl, no timeout binary): setpriv + Popen — the
#      wrapper keeps its pid as the wait target; the pgid contract degrades
#      to the wrapper's group for this path.
# The Python is written to a temp file rather than `python3 -c "..."` so a
# shell-checkable heredoc can hold it; the code itself is constant.
#
# Only the wrapper writes fd 3, so a lost write dies visibly (the tag line is
# absent) instead of silently losing a group.
# ---------------------------------------------------------------------------
install_exec_wrapper() {
    [ -n "$EXEC_WRAPPER_LIB" ] && return 0
    EXEC_WRAPPER_LIB=$(mktemp) || die "cannot create the exec wrapper temp file"
    cat > "$EXEC_WRAPPER_LIB" <<'PYTHON'
import os
import sys

# argv: TIMEOUT_SECONDS, CHROOT_ROOT, BASH_SCRIPT
limit = sys.argv[1]
root = sys.argv[2]
script = sys.argv[3]

# fd 3 = the tag channel (the shell reads our pgid from it).
# fd 4 = the go channel (the shell writes one line when the tag is filed).

# 1. Own process group: pgid == pid, so kill(-pgid) reaches exactly this
#    command tree. The wrapper is a background child of the calling shell
#    (not a session leader), so setpgid(0, 0) always succeeds here.
os.setpgid(0, 0)

# 2. PR_SET_PDEATHSIG(SIGTERM): if this process dies without signaling the
#    tree (e.g. SIGKILL), the kernel terminates the direct child.
have_pdeath = False
try:
    import ctypes
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(1, 15) == 0:  # PR_SET_PDEATHSIG, SIGTERM
        have_pdeath = True
except Exception:
    have_pdeath = False

# 3. Report the pgid on fd 3 (close-on-exec off, so it survives the exec) —
#    ONE line, flushed BEFORE the command starts. The shell blocks on it.
os.set_inheritable(3, True)
os.set_inheritable(4, True)
os.write(3, ("%d\n" % os.getpid()).encode())

# 4. The go signal releases the command tree only after the shell has filed
#    the tag and pointed our stdout at the phase log.
os.read(4, 8)

argv = ["timeout", "-k", "10", limit, "chroot", root, "/bin/bash", "-c", script]

if have_pdeath:
    # 5. Primary: exec(2) the timeout argv — NO fork. This process BECOMES
    #    `timeout`: its pid is timeout's pid, and `timeout` keeps the command
    #    tree in its own process group (timeout.c: `setpgid(0, 0)` on itself
    #    before forking; the child inherits the group). Therefore
    #        persisted pgid == timeout's pid == the tree's pgid
    #    and the shell's `wait` on this pid returns the tree's exit status.
    #    (A fork — subprocess.Popen — would break exactly this: `timeout`
    #    would own the tree's group, the wrapper's pid would not, and
    #    kill(-wrapper_pid) would never reach the emerge. Synthesis §4.1.)
    try:
        os.execvp("timeout", argv)
    except OSError:
        pass  # no `timeout` on PATH: fall through to the setpriv fallback

# Fallback: setpriv carries the PDEATHSIG layer; the wrapper keeps its pid as
# the shell's wait target (Popen, not exec). The persisted-pgid contract
# degrades to the wrapper's group for this path only.
import subprocess

setpriv = None
for cand in ("/usr/bin/setpriv", "/bin/setpriv"):
    if os.path.exists(cand):
        setpriv = cand
        break
if setpriv is None:
    sys.stderr.write("chroot-phase: neither `timeout` nor `setpriv` is available\n")
    sys.exit(125)

proc = subprocess.Popen([setpriv, "--pdeathsig", "TERM", "--"] + argv,
                        stdin=None, stdout=None, stderr=None)
sys.exit(proc.wait())
PYTHON

    "$(command -v python3)" -c "import subprocess, ctypes" >/dev/null 2>&1 \
        || die "python3 with subprocess is required for the exec wrapper (stage3 base system)"
}

# exec_bounded <root> <cmd> <timeout_seconds> — run one bounded command with the
# wrapper, then the command tree, in its own process group. Maps the exit status:
# 0 = success, 124/137/143 = killed by the timeout.
#
# The wrapper protocol (exactly the same as the Rust: chroot.rs:135-157 and
# shell.rs:212-268; ACTIVE_PGID = the spawned pid, shell.rs:241):
#   * spawn the wrapper as a background child: bash's $! is its pid and (because
#     the wrapper calls setpgid(0,0) before anything else) its pgid too;
#   * fd 3 = the tag channel — the wrapper writes "<pgid>" on it, ONE line,
#     flushed, BEFORE any exec. The shell's `IFS= read` blocks until that line.
#     Only the wrapper writes fd 3 and it never closes it, so the shell's tail
#     reader (a second fd 3 reader, after filing) sees EOF when the WRAPPER tree
#     exits, not when the writer fd closes;
#   * fd 4 = the go channel — the shell signals "tag filed, stdout now points at
#     the log" with one line; the wrapper only then execs `timeout ...`, so a
#     fast command can never interleave with the tag or finish before the tag is
#     filed. The command's stdout (fd 1 of the exec'd timeout) lands on the log
#     because both the wrapper and its exec inherit the shell's `>>"$log"`
#     redirect;
#   * the shell then `wait`s on the wrapper pid (its exit status is the command
#     tree's, because the wrapper exec'd into `timeout`), relays the log to
#     stdout, and only `end` kills the group.
#
# Channels are unnamed FIFOs: no file path lookup, no lock, so this also works
# on a target root that is not mounted yet. Both the wrapper and the shell hold
# O_RDWR endpoints of the FIFOs, so no side can deadlock on an open().
exec_bounded() {
    local root=$1
    local cmd=$2
    local timeout=$3
    local line wrapper_pid rc log_path
    local tagf gof

    install_exec_wrapper

    [ -n "${EXEC_TMP_DIR:-}" ] || { EXEC_TMP_DIR=$(mktemp -d) && chmod 700 "$EXEC_TMP_DIR"; } \
        || die "cannot create the exec temp dir"
    EXEC_STDERR="$EXEC_TMP_DIR/stderr"
    : > "$EXEC_STDERR"

    log_path="$(pids_file "$root")"
    log_path="${log_path%.pids}.phase.log"
    rm -f "$log_path"

    tagf="$EXEC_TMP_DIR/tag.$BASHPID"
    gof="$EXEC_TMP_DIR/go.$BASHPID"
    rm -f "$tagf" "$gof"
    mkfifo "$tagf" "$gof" || die "cannot create the exec channel FIFOs"

    # Open each FIFO read/write in THIS shell, so no side ever deadlocks on
    # open(). fds 3 (tag) / 4 (go) stay held by us; the wrapper inherits copies.
    exec 3<>"$tagf"
    exec 4<>"$gof"
    rm -f "$tagf" "$gof"

    # fd 3/4 survive the wrapper's exec (close-on-exec off), so the tag is
    # filed before the command starts and the go byte releases it.
    python3 "$EXEC_WRAPPER_LIB" "$timeout" "$root" "$cmd" \
        3>&3 4>&4 >>"$log_path" 2>>"$EXEC_STDERR" &
    wrapper_pid=$!

    # Read the tag line. fd 3 is our reader-writer endpoint of the tag FIFO; a
    # read returns the wrapper's line (we wrote no bytes on it).
    if ! IFS= read -r line <&3 || [ -z "$line" ]; then
        # Fail closed: the wrapper cannot report a pgid, so nothing it starts is
        # tracked. Kill any half-started wrapper tree (if it exists) before the
        # temp dir goes; a wrapper still blocked on the go read is released
        # first (the go byte), so the kill has a target. §4.2: the group kill
        # is guarded (the wrapper may have died before its setpgid).
        printf 'go\n' >&4 2>/dev/null || true
        kill_wrapper "$wrapper_pid"
        wait "$wrapper_pid" 2>/dev/null || true
        exec 3<&- 2>/dev/null || true
        exec 4<&- 2>/dev/null || true
        die "exec wrapper did not report a process-group id (stderr: $(cat "$EXEC_STDERR" 2>/dev/null || true))"
    fi
    if ! [[ $line =~ ^[0-9]+$ ]] || ((10#$line == 0)); then
        printf 'go\n' >&4 2>/dev/null || true
        kill_wrapper "$wrapper_pid"
        wait "$wrapper_pid" 2>/dev/null || true
        exec 3<&- 2>/dev/null || true
        exec 4<&- 2>/dev/null || true
        die "exec wrapper did not report a valid process-group id ('$line'; stderr: $(cat "$EXEC_STDERR" 2>/dev/null || true))"
    fi
    wrapper_pid=$((10#$line))

    # Persist immediately, before the command can finish or this caller die:
    # `end` must find every group started this phase.
    printf '%s\n' "$wrapper_pid" >> "$(pids_file "$root")"
    log "tracked process group $wrapper_pid -> $(pids_file "$root")"

    # Go: the wrapper is released and execs `timeout chroot ...`; its stdout is
    # the log. Then close OUR copies of the go channel (fd 4), so the wrapper's
    # blocking read gets our byte and exits its wait.
    printf 'go\n' >&4

    set +e
    wait "$wrapper_pid"
    rc=$?
    set -e

    exec 3<&- 2>/dev/null || true
    exec 4<&- 2>/dev/null || true

    # The command's stdout IS the log (the tag travels over the FIFO, not the
    # log), so relay it whole.
    if [ -f "$log_path" ]; then
        cat "$log_path"
    fi

    case "$rc" in
        0) return 0 ;;
        124 | 137 | 143)
            warn "bounded command timed out after ${timeout}s (exit $rc)"
            return "$rc"
            ;;
        *) return "$rc" ;;
    esac
}
# ---------------------------------------------------------------------------
# Subcommands.
# ---------------------------------------------------------------------------

# cmd_begin <root>
cmd_begin() {
    local root=$1
    local point

    require_root
    validate_root "$root"
    load_config || true   # defaults stand when --config is absent

    log "begin phase for $root"

    # 1. DNS: copy the host's resolv.conf into the chroot (chroot.rs:44-60).
    copy_dns_info "$root"

    # 2. The pseudo-filesystem mounts, in the Rust's order (chroot.rs:70-81).
    for point in dev proc sys run; do
        mount_pseudo "$root" "$point"
    done

    # 3. ESP at {root}/efi (orchestrator.rs:621-660); --esp overrides the
    #    config's PRIMARY_DRIVE.
    mount_esp "$root" "$ESP_DEV"

    # 4. The 5-check health gate (orchestrator.rs:662-746).
    health_gate "$root"

    log "phase ready: $root"
}

# cmd_exec <root> -- <cmd> [--timeout N]
cmd_exec() {
    local root=$1
    local cmd=$2
    local timeout rc

    require_root
    validate_root "$root"
    [ -n "$cmd" ] || die "exec needs a command: chroot-phase.sh exec <root> -- <cmd>"

    timeout=""
    if load_config; then
        # `global_timeout` lives before the first [TABLE].
        timeout=$(getval_int top global_timeout || true)
    fi
    timeout=${timeout:-$DEFAULT_GLOBAL_TIMEOUT}
    if [ -n "$TIMEOUT_OVERRIDE" ]; then
        timeout=$TIMEOUT_OVERRIDE
    fi
    if ! [[ $timeout =~ ^[0-9]+$ ]] || ((10#$timeout == 0)); then
        die "invalid timeout '$timeout'"
    fi
    timeout=$((10#$timeout))

    command -v python3 >/dev/null 2>&1 \
        || die "python3 is required for the exec process-group wrapper (stage3 base system)"

    [ -f "$(pids_file "$root")" ] || : > "$(pids_file "$root")"

    log "exec (timeout ${timeout}s): chroot $root /bin/bash -c <$cmd>"

    rc=0
    exec_bounded "$root" "$cmd" "$timeout" || rc=$?
    if [ "$rc" -eq 0 ]; then
        log "exec finished (its pgid stays in the pidfile for end)"
        return 0
    fi
    case "$rc" in
        124 | 137 | 143)
            die "exec timed out or was killed after ${timeout}s (exit $rc); run chroot-phase.sh end to reclaim the mount"
            ;;
        *)
            die "in-chroot command failed with exit code $rc: $cmd"
            ;;
    esac
}

# cmd_end <root> — idempotent (synthesis §4.3): safe to run when begin never
# ran (or died mid-run). Nothing here requires /proc to be mounted:
#   * kill_tracked is a no-op when the pidfile is absent;
#   * unmount_lifo skips points that are not mount points (mountpoint -q);
#   * udevadm settle is best-effort.
cmd_end() {
    local root=$1

    require_root
    validate_root "$root"

    # 1. Kill every tracked group (chroot.rs:192-211) before unmounting, so no
    #    build keeps the tree busy.
    kill_tracked "$root"

    # 2. LIFO unmount: the ESP first (strict — it stacks on the host mount
    #    point, and a lazy ESP unmount can drop the writes S7 just made),
    #    then run, sys, proc, dev (MountManager::drop, mount.rs:248-255; the
    #    Rust test asserts efi -> run -> sys -> proc -> dev, chroot.rs:325-334).
    log "unmounting in LIFO order (efi, run, sys, proc, dev)"
    unmount_lifo "$root"
    udevadm settle 2>/dev/null || true

    log "END complete: $root unmounted"
}

# unmount_lifo <root> —
#   * efi: STRICT-first umount (no lazy) so S7's post-verify reads a cleanly
#     unmounted ESP, and only when WE own it (the ownership marker written by
#     begin). A host-owned ESP (no marker) is left in place.
#   * run/sys/proc/dev: loop until each point is no longer a mount, so stacked
#     layers (a crashed earlier phase) are all detached, with the lazy
#     `umount -l` fallback for busy pseudo mounts (the Rust unmounts with
#     `umount -l`, mount.rs:196-217).
unmount_lifo() {
    local root=$1
    local target point tries

    # 1. The ESP (we own it only when the marker is present).
    target="$root/efi"
    if [ -f "$root/.chroot-phase.efi-ours" ]; then
        tries=0
        while mountpoint -q "$target"; do
            tries=$((tries + 1))
            ((tries > 10)) \
                && die "cannot unmount $target (still busy after 10 attempts; inspect with lsof/fuser)"
            umount "$target" 2>/dev/null || true
            mountpoint -q "$target" || break
            sleep 0.1
        done
        if mountpoint -q "$target"; then
            die "unmounting $target failed (the ESP must unmount cleanly; S7 post-verify reads it)"
        fi
        rm -f "$root/.chroot-phase.efi-ours"
        log "$target unmounted"
    elif mountpoint -q "$target"; then
        log "ESP at $target is host-owned (no ownership marker); leaving it mounted"
    fi

    # 2. The pseudo mounts.
    for point in run sys proc dev; do
        target="$root/$point"
        tries=0
        while mountpoint -q "$target"; do
            tries=$((tries + 1))
            ((tries > 50)) \
                && die "cannot unmount $target (still busy after 50 attempts; inspect with lsof/fuser)"
            umount -l "$target" 2>/dev/null || true
            mountpoint -q "$target" || break
            sleep 0.1
        done
        if mountpoint -q "$target"; then
            die "unmounting $target failed (still a mount point after lazy unmounts)"
        fi
        log "$target unmounted"
    done
}

# ---------------------------------------------------------------------------
# CLI.
# ---------------------------------------------------------------------------
main() {
    local arg

    [ "$#" -ge 1 ] || { usage; exit 2; }
    SUBCOMMAND=$1
    shift

    case "$SUBCOMMAND" in
        begin | exec | end) ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown subcommand '$SUBCOMMAND'" ;;
    esac

    if [ "$SUBCOMMAND" = "exec" ]; then
        # exec <root> -- <cmd...> [--timeout N] [--config FILE]
        # The root is the first non-option argument before `--`; the command is
        # the words after `--`, ending at the first option that carries a value
        # (--timeout / --config). Everything else belongs to the command.
        while [ "$#" -gt 0 ]; do
            arg=$1
            case "$arg" in
                --)
                    shift
                    break
                    ;;
                --config)
                    [ "$#" -ge 2 ] || die "--config needs a value"
                    CONFIG_FILE=$2
                    shift 2
                    ;;
                --timeout)
                    [ "$#" -ge 2 ] || die "--timeout needs a value"
                    TIMEOUT_OVERRIDE=$2
                    shift 2
                    ;;
                -*)
                    die "unknown argument '$arg'"
                    ;;
                *)
                    [ -z "$ROOT" ] || die "unexpected argument '$arg' (only ROOT goes before '--')"
                    ROOT=$arg
                    shift
                    ;;
            esac
        done
        [ -n "$ROOT" ] || die "exec requires <root>"
        [ "$#" -gt 0 ] || die "exec requires -- <cmd>"

        CMD=""
        while [ "$#" -gt 0 ]; do
            arg=$1
            if [ "$arg" = "--timeout" ] && [ "$#" -ge 2 ]; then
                TIMEOUT_OVERRIDE=$2
                shift 2
            elif [ "$arg" = "--config" ] && [ "$#" -ge 2 ]; then
                CONFIG_FILE=$2
                shift 2
            else
                # Keep the argument verbatim; the words are re-joined with a
                # single space, so a quoted shell expression survives.
                CMD+="${CMD:+ }$arg"
                shift
            fi
        done
        [ -n "$CMD" ] || die "exec requires a non-empty <cmd>"
        cmd_exec "$ROOT" "$CMD"
        return
    fi

    # begin/end: <root> [--config FILE] [--esp DEV]
    while [ "$#" -gt 0 ]; do
        arg=$1
        case "$arg" in
            --config)
                [ "$#" -ge 2 ] || die "--config needs a value"
                CONFIG_FILE=$2
                shift 2
                ;;
            --esp)
                [ "$#" -ge 2 ] || die "--esp needs a value"
                ESP_DEV=$2
                shift 2
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            -*)
                die "unknown argument '$arg'"
                ;;
            *)
                [ -z "$ROOT" ] || die "unexpected argument '$arg'"
                ROOT=$arg
                shift
                ;;
        esac
    done
    [ -n "$ROOT" ] || die "$SUBCOMMAND requires <root>"

    if [ "$SUBCOMMAND" = "begin" ]; then
        cmd_begin "$ROOT"
    else
        cmd_end "$ROOT"
    fi
}

main "$@"
