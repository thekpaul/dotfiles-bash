# shellcheck shell=bash
# ─────────────────────────────────────────────────────────────────────────────
# 05: TMPDIR.bash
# Selects and exports a persistent, per-user TMPDIR, preferring
# fast tmpfs scratch space and falling back to on-disk locations, with
# sticky-bit hardening and an optional SELinux relabel.
#
# Selection order (Linux):
#
#   Phase 0: Validate and reuse an inherited TMPDIR if it is still good.
#   Phase 1: Scan tmpfs mounts.
#            Drop anything matching TMPDIR_BLACKLIST, then
#            rank the remainder by tier (highest first):
#              A: site-specific scratch —
#                 any writable tmpfs in neither list below;
#              B: general-purpose tmpfs matching TMPDIR_GENERAL_TMPFS
#                 (typically /tmp);
#              C: reserved tmpfs matching TMPDIR_RESERVED_TMPFS
#                 (typically /dev/shm), used only when A and B are empty.
#            Within the highest tier that has a candidate, pick the one with
#            the most effective space.
#            Tier always outranks size: a small tier-B mount that
#            clears TMPDIR_MIN_MB wins over a larger tier-C one.
#   Phase 2: Create a persistent sticky public subdir on the winning mount.
#   Phase 3: Fall back to /var/tmp then /tmp on disk with the same permissions.
#   Phase 4: Last-resort /tmp/<user>-tmp guaranteed to emit a usable path.
#
# Directory setup, applied in order:
#
#   - Mode 1777 (public writable + sticky bit) set atomically via `install -d`.
#   - Optional SELinux type relabel via `chcon` (no root required).
#
# Platform handling:
#
#   - Linux: full selection logic above.
#   - macOS (darwin): defers to launchd's per-user TMPDIR under
#     /var/folders/<hash>/<hash>/T/,
#     which is already mode 0700 under SIP-protected /var/folders.
#     The Linux selection logic also depends on GNU coreutils options
#     (stat -c, df --output, install -d -m) absent from Darwin BSD tools, so
#     running it on macOS would fail mid-flight.
#   - Cygwin / MSYS: skipped entirely; native Windows temp handling applies.
#
# Hang protection:
#
#   Both external probes used here, df(1) and quota(1),
#   scan the whole mount table on every call, not just the provided path(s).
#   quota(1) in particular `statfs()`es every mounted filesystem
#   before it honours -f, so a dead NFS server or a stalled autofs trigger
#   anywhere on the host blocks it, and with it the whole shell startup.
#   Three independent guards keep selection bounded:
#     - quota(1) is consulted on tmpfs only when the mount carries
#       a quota option (Linux >= 6.6, read from /proc/mounts), and
#       never for devtmpfs or ramfs.
#       On hosts without such quotas that covers every Phase 1 candidate and
#       the common inherited /dev/shm TMPDIR in Phase 0.
#     - quota(1) runs with -i (--no-autofs) so autofs trigger directories, and
#       every mount beneath them, are left untouched.
#       (-l would skip NFS as well, but quota ignores it whenever -f is given.)
#     - Every df(1) / quota(1) invocation goes through _tmpdir_probe, which
#       caps it at TMPDIR_PROBE_TIMEOUT seconds via GNU timeout(1);
#       a probe that is cut off simply counts as "no answer".
#
# Idempotent: a previously selected TMPDIR that still validates is reused as-is
# (Phase 0), so re-sourcing converges on the same path without churn.
#
# Unit-test mode: set TMPDIR_NO_AUTORUN=1 before sourcing this file.
# On Linux, all helper functions and TMPDIR_* configuration variables remain
# in scope (the selection and cleanup blocks are skipped),
# allowing direct invocation in the same shell session:
#
#     TMPDIR_NO_AUTORUN=1 source conf.d/05_tmpdir.bash
#     declare -F _pick_tmpdir         # confirm helpers are in scope
#     _effective_avail_mb /tmp        # exercise directly
#
# This module may also be executed directly for a quick diagnostic;
# see the footer: `bash conf.d/05_tmpdir.bash` prints the resulting TMPDIR.
# ─────────────────────────────────────────────────────────────────────────────

_tmpdir_direct=0
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && _tmpdir_direct=1

case "${OSTYPE}" in
    cygwin|msys)
        # Skip entirely — native Windows temp handling applies.
        if (( _tmpdir_direct )); then
            printf 'TMPDIR -> %s\n' "${TMPDIR:-<unset>}"
            exit 0
        fi
        unset _tmpdir_direct
        return 0
        ;;

    darwin*)
        # macOS: trust launchd's per-user TMPDIR
        # (mode 0700, owner-only, under SIP-protected /var/folders).
        # Only fall back if launchd somehow failed
        # (corrupt user domain, rescue boot, etc.).
        # TMPDIR_NO_AUTORUN is honoured here for consistency even though
        # there are no testable helpers defined on this platform.
        if [[ -z "${TMPDIR_NO_AUTORUN:-}" ]]; then
            if [[ -n "$TMPDIR" && -d "$TMPDIR" && -w "$TMPDIR" ]]; then
                export TMPDIR
            else
                TMPDIR="/tmp/${USER:-$(id -un)}-tmp"
                mkdir -p  "$TMPDIR" 2>/dev/null
                chmod 0700 "$TMPDIR" 2>/dev/null
                export TMPDIR
            fi
        fi

        if (( _tmpdir_direct )); then
            printf 'TMPDIR -> %s\n' "${TMPDIR:-<unset>}"
            exit 0
        fi
        unset _tmpdir_direct
        return 0
        ;;
esac

# Linux (and any other POSIX platform not matched above): full selection.

# ── Configuration ────────────────────────────────────────────────────────────

# Minimum effective space (MiB) a candidate must offer to be viable.
TMPDIR_MIN_MB=1024

# Upper bound (seconds) on external probes (df, quota) during selection.
# Both tools scan the whole mount table, so a hung mount anywhere on the host
# would otherwise block shell startup indefinitely.
# Applied via GNU timeout(1); without it probes run unbounded as before.
# An inherited environment value wins, so callers (and tests) can tighten it.
: "${TMPDIR_PROBE_TIMEOUT:=2}"

# SELinux type to apply to TMPDIR via chcon.
# Empty disables relabeling.
# user_tmp_t is the most broadly accessible label achievable without root under
# RHEL 8 targeted policy from an unconfined_t user domain.
#   Recommended:  "user_tmp_t"  (broad service-domain compatibility)
#   Alternative:  "tmp_t"       (often blocked for non-root chcon)
TMPDIR_SELINUX_TYPE=""

# tmpfs mount points considered "general-purpose" — system-shared spaces
# meant for temporary files but not dedicated to scratchpad usage.
# Phase 1 prefers any writable tmpfs OUTSIDE this list and the reserved list
# (site-specific /scratch, /tmp_local, etc.) if existing with enough space.
# Bash glob syntax; space-separated.
TMPDIR_GENERAL_TMPFS="/tmp /var/tmp"

# tmpfs mount points reserved for system-wide purposes other than
# temporary files: POSIX shared memory (/dev/shm) and runtime state (/run).
# Phase 1 ranks these below every other tmpfs, so one is used only when
# no site-specific or general-purpose tmpfs qualifies;
# it still outranks the on-disk fallback of Phase 3.
# Checked before TMPDIR_GENERAL_TMPFS, so a match here always wins.
# To never use them at all, move the patterns to TMPDIR_BLACKLIST instead.
# Bash glob syntax; space-separated.
TMPDIR_RESERVED_TMPFS="/dev/* /run /run/*"

# Mount points that should never be used as TMPDIR,
# regardless of writability, capacity, or tier classification.
# Filtered before tier assignment in Phase 1.
# Bash glob syntax; space-separated.
#
# Default entries:
#   /sys/*  /proc/*  pseudo-filesystems, never appropriate for TMPDIR.
#   /run/lock        system lock directory, sized for very small files.
#   /run/user/*      user runtime dirs.
#                    Your own ($XDG_RUNTIME_DIR) is torn down at
#                    last-session-end unless lingering is enabled
#                    (`loginctl enable-linger`);
#                    other users' would already fail the writability test,
#                    but this makes the policy explicit.
#
# To opt back in to your runtime dir after enabling linger,
# remove the /run/user/* glob from this list.
TMPDIR_BLACKLIST="/sys/* /proc/* /run/lock /run/user/*"

# Users a quota-less tmpfs is notionally shared between (the cap divisor).
#   auto  live count of logged-in regular users, clamped to 1..TMPDIR_SHARE_MAX
#   <N>   fixed divisor, e.g. TMPDIR_SHARE=10 on a host you know is shared
# An inherited environment value wins, as with TMPDIR_PROBE_TIMEOUT.
: "${TMPDIR_SHARE:=auto}"
TMPDIR_SHARE_MAX=10
: "${TMPDIR_RUNUSER_ROOT:=/run/user}"    # overridable for tests

# Mount table consulted for tmpfs quota options, in /proc/mounts format.
# An inherited environment value wins, so tests can supply a fixture
# instead of depending on how the host mounted its tmpfs.
: "${TMPDIR_MOUNTS:=/proc/mounts}"

# _tmpfs_share_divisor
# Emits the divisor for the tmpfs courtesy cap.
# Counts logind runtime directories (/run/user/<uid>, one per user with
# at least one session or with lingering enabled) for regular UIDs (>= 1000).
# Pure Bash: no fork, no root, no D-Bus, and
# nothing outside a local tmpfs is touched, so it cannot hang on a dead mount.
# When nothing can be counted (no logind, or a session without pam_systemd),
# assume a shared host and emit the maximum.
_tmpfs_share_divisor() {
    if [[ "$TMPDIR_SHARE" =~ ^[1-9][0-9]*$ ]]; then
        echo "$TMPDIR_SHARE"
        return 0
    fi

    local n=0 d uid
    for d in "$TMPDIR_RUNUSER_ROOT"/[0-9]*/; do
        [[ -d "$d" ]] || continue
        uid="${d%/}"
        uid="${uid##*/}"
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        (( 10#$uid >= 1000 )) || continue
        n=$(( n + 1 ))
    done

    if   (( n < 1 ));                then echo "$TMPDIR_SHARE_MAX"
    elif (( n > TMPDIR_SHARE_MAX )); then echo "$TMPDIR_SHARE_MAX"
    else                                  echo "$n"
    fi
}

# ── Internal helpers ─────────────────────────────────────────────────────────

# _tmpdir_probe COMMAND [ARG...]
# Runs COMMAND under GNU timeout(1) capped at TMPDIR_PROBE_TIMEOUT seconds.
# SIGTERM is followed by SIGKILL one second later (-k) because
# a process stuck in an NFS `statfs()` only responds to fatal signals.
# Falls back to running COMMAND directly when timeout(1) is unavailable.
# Exit status is the command's own, or 124/137 when cut off;
# callers treat any non-zero status as "no usable answer".
_tmpdir_probe() {
    if command -v timeout >/dev/null 2>&1; then
        timeout -k 1 "$TMPDIR_PROBE_TIMEOUT" "$@"
    else
        "$@"
    fi
}

# _tmpfs_has_quota MOUNTPOINT
# Returns 0 when the tmpfs at MOUNTPOINT was mounted with a quota option
# (usrquota / grpquota, Linux >= 6.6), 1 otherwise.
# Pure Bash over TMPDIR_MOUNTS (/proc/mounts) to
# view mount options without touching any mount.
# The last matching entry wins, so an over-mount is read correctly.
_tmpfs_has_quota() {
    local mountpoint="$1" _dev mnt _type opts _rest has=1
    [[ -r "$TMPDIR_MOUNTS" ]] || return 1
    while read -r _dev mnt _type opts _rest; do
        [[ "$mnt" == "$mountpoint" ]] || continue
        case ",${opts}," in
            *,usrquota,*|*,grpquota,*|*,quota,*|*,usrquota=*|*,grpquota=*) has=0 ;;
            *) has=1 ;;
        esac
    done < "$TMPDIR_MOUNTS"
    return "$has"
}

# _check_quota_avail_mb MOUNTPOINT [FSTYPE]
# Emits the quota-limited free space (MiB) for the caller's user on MOUNTPOINT,
# or returns 1 when no quota applies or none can be determined.
_check_quota_avail_mb() {
    local mountpoint="$1"
    local fstype="${2:-}"

    # tmpfs carries a per-user quota only when mounted with a quota option
    # (Linux >= 6.6); without one, quota(1) would only pay for its
    # mount-table scan and answer "none".
    # devtmpfs and ramfs have no quota mechanism at all.
    # Capacity is otherwise bounded by the courtesy cap in _effective_avail_mb.
    case "$fstype" in
        tmpfs)          _tmpfs_has_quota "$mountpoint" || return 1 ;;
        devtmpfs|ramfs) return 1 ;;
    esac

    command -v quota >/dev/null 2>&1 || return 1

    # -i (--no-autofs): do not touch autofs trigger directories or
    # the mounts beneath them during quota's mount-table scan, which otherwise
    # blocks on a flaky or unreachable automounted share.
    # -l is deliberately absent: quota ignores it when -f is given, so
    # a hung statically mounted NFS share is bounded by _tmpdir_probe alone.
    local qout
    qout="$(_tmpdir_probe quota -i -f "$mountpoint" -w -p 2>/dev/null)" || return 1

    local used_kb='' limit_kb='' line
    local -a fields
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(Filesystem|Disk[[:space:]]quotas) ]] && continue
        read -ra fields <<< "$line"
        (( ${#fields[@]} >= 4 )) || continue
        used_kb="${fields[1]%\*}"
        limit_kb="${fields[3]}"
        break
    done <<< "$qout"

    [[ -z "$limit_kb" ]] && return 1
    (( limit_kb == 0 ))  && return 1

    local avail_kb=$(( limit_kb - used_kb ))
    (( avail_kb < 0 )) && avail_kb=0

    echo $(( avail_kb / 1024 ))
}

# _effective_avail_mb PATH
_effective_avail_mb() {
    local path="$1"

    command -v df >/dev/null 2>&1 || return 1

    local info
    info="$(_tmpdir_probe df --output=avail,size,fstype,target -m "$path" \
            2>/dev/null | tail -1)"
    [[ -z "$info" ]] && return 1

    local fs_avail total_mb fstype mountpoint
    read -r fs_avail total_mb fstype mountpoint <<< "$info"
    [[ -z "$fs_avail" || -z "$mountpoint" ]] && return 1

    local quota_mb
    quota_mb="$(_check_quota_avail_mb "$mountpoint" "$fstype")"

    if [[ -n "$quota_mb" ]]; then
        (( quota_mb < fs_avail )) && echo "$quota_mb" || echo "$fs_avail"
    elif [[ "$fstype" == "tmpfs" ]]; then
        local courtesy_cap=$(( total_mb / $(_tmpfs_share_divisor) ))
        (( fs_avail < courtesy_cap )) && echo "$fs_avail" || echo "$courtesy_cap"
    else
        echo "$fs_avail"
    fi
}

# _selinux_active
# Returns 0 when /sys/fs/selinux/enforce is readable —
# i.e. SELinux-loaded kernel with selinuxfs pseudo-filesystem mounted —
# and 1 otherwise.
# Pure Bash; no fork, no dependency on the libselinux-utils package.
#
# Both enforcing and permissive modes count as "active" because
# file labelling still happens in permissive mode.
_selinux_active() {
    [[ -r /sys/fs/selinux/enforce ]]
}

# _mac_system
# Diagnostic-only: identifies the active mandatory-access-control LSM by
# inspecting /sys/kernel/security/lsm.
# Outputs one of:  selinux | apparmor | tomoyo | smack | none
_mac_system() {
    _selinux_active && { echo "selinux"; return 0; }

    [[ -r /sys/kernel/security/lsm ]] || { echo "none"; return 0; }
    local lsm_list
    read -r lsm_list < /sys/kernel/security/lsm 2>/dev/null

    # Sentinel commas avoid partial matches (e.g. "smackfs" vs "smack").
    case ",${lsm_list}," in
        *,apparmor,*) echo "apparmor" ;;
        *,tomoyo,*)   echo "tomoyo"   ;;
        *,smack,*)    echo "smack"    ;;
        *)            echo "none"     ;;
    esac
}

# _apply_selinux_label DIR
# Applies $TMPDIR_SELINUX_TYPE to DIR via chcon.
# No-op when the variable is empty, when SELinux is not active, or
# when chcon is unavailable.
# Failures are warnings only.
#
# Without root, chcon can only transition to types your current domain
# has a transition rule for.
# Under RHEL 8 targeted policy an "unconfined_u:unconfined_r:unconfined_t" user
# can typically reach user_tmp_t;
# attempts to reach tmp_t, httpd_tmp_t, etc. will fail.
_apply_selinux_label() {
    local dir="$1"

    [[ -n "$TMPDIR_SELINUX_TYPE" ]] || return 0
    _selinux_active                 || return 0

    command -v chcon >/dev/null 2>&1 || {
        printf '_pick_tmpdir: warning: chcon not found, skipping SELinux relabel\n' >&2
        return 1
    }

    if ! chcon -t "$TMPDIR_SELINUX_TYPE" "$dir" 2>/dev/null; then
        printf '_pick_tmpdir: warning: chcon -t %q on %s failed (transition not allowed?)\n' \
            "$TMPDIR_SELINUX_TYPE" "$dir" >&2
        return 1
    fi
}

# _secure_mkdir DIR
# Creates / repairs DIR with mode 1777 and applies the SELinux label.
# Each setup step is independent:
# failure of a later step does not roll back earlier successful ones.
_secure_mkdir() {
    local dir="$1"

    if [[ -d "$dir" ]]; then
        command -v stat >/dev/null 2>&1 || return 1

        local owner_uid
        owner_uid="$(stat -c '%u' "$dir" 2>/dev/null)"
        [[ "$owner_uid" == "$(id -u)" ]] || return 1

        chmod 1777 "$dir" 2>/dev/null || return 1
    else
        command -v install >/dev/null 2>&1 || return 1
        install -d -m 1777 "$dir" 2>/dev/null || return 1
    fi

    _apply_selinux_label "$dir"
    return 0
}

# _validate_existing_tmpdir
# Validates inherited TMPDIR; repairs mode and re-applies the SELinux label
# so configuration changes propagate without manual intervention.
_validate_existing_tmpdir() {
    local dir="$TMPDIR"

    [[ -n "$dir" ]] || return 1
    [[ -d "$dir" ]] || return 1
    [[ -w "$dir" ]] || return 1

    command -v stat >/dev/null 2>&1 || return 1

    local owner_uid
    owner_uid="$(stat -c '%u' "$dir" 2>/dev/null)"
    [[ "$owner_uid" == "$(id -u)" ]] || return 1

    local perms
    perms="$(stat -c '%a' "$dir" 2>/dev/null)"
    if [[ "$perms" != "1777" ]]; then
        chmod 1777 "$dir" 2>/dev/null || return 1
    fi

    local avail
    avail="$(_effective_avail_mb "$dir")" || return 1
    (( avail >= TMPDIR_MIN_MB ))           || return 1

    _apply_selinux_label "$dir"
    return 0
}

# _is_tmpfs_blacklisted MOUNTPOINT
# Returns 0 (true) if MOUNTPOINT matches any pattern in TMPDIR_BLACKLIST.
# Splits TMPDIR_BLACKLIST via `read -r -a` so configured globs like
# /sys/* and /proc/* are not pathname-expanded against the real filesystem
# during iteration; globbing only happens inside `[[ == $pat ]]`.
_is_tmpfs_blacklisted() {
    local mountpoint="$1"
    local -a patterns
    local pat
    read -r -a patterns <<< "$TMPDIR_BLACKLIST"
    for pat in "${patterns[@]}"; do
        # shellcheck disable=SC2053
        if [[ "$mountpoint" == $pat ]]; then
            return 0
        fi
    done
    return 1
}

# _classify_tmpfs MOUNTPOINT
# Outputs the priority tier of a tmpfs mountpoint:
#   A: site-specific scratch — writable tmpfs in neither list.
#   B: general-purpose tmpfs — matches a TMPDIR_GENERAL_TMPFS pattern
#      (typically /tmp).
#   C: reserved tmpfs — matches a TMPDIR_RESERVED_TMPFS pattern
#      (typically /dev/shm); tested first, so it wins over a tier-B match.
# Both lists are split the same way as TMPDIR_BLACKLIST to
# suppress pathname expansion.
_classify_tmpfs() {
    local mountpoint="$1"
    local -a patterns
    local pat
    read -r -a patterns <<< "$TMPDIR_RESERVED_TMPFS"
    for pat in "${patterns[@]}"; do
        # shellcheck disable=SC2053
        if [[ "$mountpoint" == $pat ]]; then
            echo "C"
            return 0
        fi
    done
    read -r -a patterns <<< "$TMPDIR_GENERAL_TMPFS"
    for pat in "${patterns[@]}"; do
        # shellcheck disable=SC2053
        if [[ "$mountpoint" == $pat ]]; then
            echo "B"
            return 0
        fi
    done
    echo "A"
}

# _pick_tmpdir
# Selection driver. Always emits a path.
_pick_tmpdir() {
    local best=""
    local best_a="" best_a_mb=0
    local best_b="" best_b_mb=0
    local best_c="" best_c_mb=0
    local mountpoint effective_mb tier _unused
    local user_slug="${USER:-$(id -un)}-tmp"
    local candidate dir fb_avail fallback

    if _validate_existing_tmpdir; then
        echo "$TMPDIR"
        return 0
    fi

    if command -v df >/dev/null 2>&1; then
        while read -r _unused mountpoint; do
            [[ -w "$mountpoint" ]] || continue
            _is_tmpfs_blacklisted "$mountpoint" && continue
            effective_mb="$(_effective_avail_mb "$mountpoint")" || continue
            (( effective_mb >= TMPDIR_MIN_MB )) || continue
            tier="$(_classify_tmpfs "$mountpoint")"
            case "$tier" in
                A)
                    if (( effective_mb > best_a_mb )); then
                        best_a="$mountpoint"
                        best_a_mb="$effective_mb"
                    fi
                    ;;
                B)
                    if (( effective_mb > best_b_mb )); then
                        best_b="$mountpoint"
                        best_b_mb="$effective_mb"
                    fi
                    ;;
                C)
                    if (( effective_mb > best_c_mb )); then
                        best_c="$mountpoint"
                        best_c_mb="$effective_mb"
                    fi
                    ;;
            esac
        done < <(_tmpdir_probe df --output=avail,target -m -t tmpfs 2>/dev/null \
                 | tail -n +2)

        # Prefer A → B → C; within the chosen tier, the largest already won.
        if   [[ -n "$best_a" ]]; then best="$best_a"
        elif [[ -n "$best_b" ]]; then best="$best_b"
        elif [[ -n "$best_c" ]]; then best="$best_c"
        fi
    fi

    if [[ -n "$best" ]]; then
        dir="${best}/${user_slug}"
        if _secure_mkdir "$dir"; then
            echo "$dir"
            return 0
        fi
    fi

    for candidate in /var/tmp /tmp; do
        dir="${candidate}/${user_slug}"
        if _secure_mkdir "$dir"; then
            fb_avail="$(_effective_avail_mb "$dir")" || continue
            if (( fb_avail >= TMPDIR_MIN_MB )); then
                echo "$dir"
                return 0
            fi
        fi
    done

    fallback="/tmp/${user_slug}"
    _secure_mkdir "$fallback" 2>/dev/null || {
        mkdir -p "$fallback" 2>/dev/null
        chmod 1777 "$fallback" 2>/dev/null
    }
    echo "$fallback"
}

# ── Selection & cleanup ──────────────────────────────────────────────────────
# When TMPDIR_NO_AUTORUN is set, skip both selection and cleanup so
# all helpers and TMPDIR_* configuration variables remain in scope
# for the current shell session.
# This is the unit-test hook described in the header.
#
# Usage:
#     TMPDIR_NO_AUTORUN=1 source conf.d/05_tmpdir.bash
#     declare -F _pick_tmpdir         # confirm helpers are in scope
#     _effective_avail_mb /tmp        # exercise directly
if [[ -z "${TMPDIR_NO_AUTORUN:-}" ]]; then
    TMPDIR="$(_pick_tmpdir)"
    export TMPDIR

    unset -f _pick_tmpdir _validate_existing_tmpdir _effective_avail_mb \
        _check_quota_avail_mb _secure_mkdir _apply_selinux_label \
        _classify_tmpfs _is_tmpfs_blacklisted _selinux_active \
        _mac_system _tmpfs_has_quota _tmpdir_probe _tmpfs_share_divisor
    unset TMPDIR_MIN_MB TMPDIR_PROBE_TIMEOUT TMPDIR_SELINUX_TYPE \
        TMPDIR_GENERAL_TMPFS TMPDIR_RESERVED_TMPFS TMPDIR_BLACKLIST \
        TMPDIR_SHARE TMPDIR_SHARE_MAX TMPDIR_RUNUSER_ROOT TMPDIR_MOUNTS
fi

# ── Direct execution: emit the selected TMPDIR as a basic diagnostic ─────────
# Sourced loads stay silent; running `bash conf.d/05_tmpdir.bash` prints the
# resulting path (helpers have already been cleaned up by this point).
if (( _tmpdir_direct )); then
    printf 'TMPDIR -> %s\n' "${TMPDIR:-<unset>}"
else
    unset _tmpdir_direct
fi
