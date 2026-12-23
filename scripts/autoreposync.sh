#!/usr/bin/env bash
# autoreposync-af: keep the git checkouts of one repository, on this machine and
# on others reached over ssh, fast-forwarded to origin/<branch>.
#
# Usage:
#   scripts/autoreposync.sh                 # run the daemon in the foreground
#   scripts/autoreposync.sh --takeover      # stop the daemon on other runners, then run here
#   scripts/autoreposync.sh --once          # one tick, then exit
#   scripts/autoreposync.sh status          # where the daemon runs, last log lines
#   scripts/autoreposync.sh stop            # stop the daemon on this machine
#   scripts/autoreposync.sh print-snippet CHECKOUT [SYNC_DETACHED]
#                                           # show the program a target would run
#
# Settings come from a config file (bash syntax, sourced):
#   $AUTOREPOSYNC_CONFIG, or else
#   ${XDG_CONFIG_HOME:-~/.config}/autoreposync-af/<profile>.conf
# where <profile> is $AUTOREPOSYNC_PROFILE, "default" if unset.
# See examples/example.conf.

# No `set -e`: an offline host, a failed fetch and a missing checkout are
# normal inputs that the daemon logs and survives.
set -uo pipefail

RS_SCRIPTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 1

. "$RS_SCRIPTS_DIR/lib/owner_still_running.sh" || {
    echo "FATAL: cannot source $RS_SCRIPTS_DIR/lib/owner_still_running.sh" >&2
    exit 1
}

#---------------------------------------------------------------- defaults
TICK_SECONDS=120
SYNC_BRANCH="main"
TARGETS=""
RUNNERS=""
ENV_PATHS=""
ENV_COMMAND=""
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

# Ceiling on one target's sync, including ENV_COMMAND.
RS_TARGET_DEADLINE_S="${RS_TARGET_DEADLINE_S:-300}"
# Ceiling on the runner's own ls-remote.
RS_ORIGIN_DEADLINE_S="${RS_ORIGIN_DEADLINE_S:-60}"
# How long `stop` waits for a just-forked command to record its process group.
RS_STOP_PUBLISH_DEADLINE_S="${RS_STOP_PUBLISH_DEADLINE_S:-10}"

PIDFILE_NAME="autoreposync.pid"
LOGFILE_NAME="autoreposync.log"
STATUSFILE_NAME="status.json"
LASTGOOD_NAME="last-good.recs"
# Unit separator: unlike tab, `read` does not collapse empty fields around it.
RS_SEP=$(printf '\037')
# Records the process group that run_bounded owns. A file, because run_bounded
# is called from subshells and `stop` is a separate process.
BOUNDEDFILE_NAME="autoreposync.bounded"
BOUNDEDFILE=""

#---------------------------------------------------------------- config
RS_PROFILE="${AUTOREPOSYNC_PROFILE:-default}"

die() { printf 'FATAL: %s\n' "$*" >&2; exit 1; }

is_name() { case "$1" in "" | *[!a-z0-9_-]* | [!a-z]*) return 1 ;; esac; }

setting() { eval "printf '%s' \"\${$(upper "$1")_$2:-}\""; }

in_list() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

load_config() {
    local conf t
    case "$RS_PROFILE" in
        "" | *[!A-Za-z0-9_-]*) die "AUTOREPOSYNC_PROFILE '$RS_PROFILE' may contain only letters, digits, _ and -" ;;
    esac
    conf="${AUTOREPOSYNC_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/autoreposync-af/$RS_PROFILE.conf}"
    [ -f "$conf" ] || die "no config file at $conf (copy examples/example.conf there, or set AUTOREPOSYNC_CONFIG)"
    case "$conf" in */*) ;; *) conf="./$conf" ;; esac
    . "$conf" || die "cannot load $conf"
    [ -n "$TARGETS" ] || die "TARGETS is empty in $conf"
    [ -n "$RUNNERS" ] || die "RUNNERS is empty in $conf"
    case "$SYNC_BRANCH" in
        "" | -* | *[!A-Za-z0-9._/-]*) die "SYNC_BRANCH '$SYNC_BRANCH' is not a supported branch name" ;;
    esac
    for t in $TARGETS; do
        is_name "$t" || die "target name '$t' must be lower case letters, digits, _ or -, starting with a letter"
        [ -n "$(setting "$t" CHECKOUT)" ] || die "set $(upper "$t")_CHECKOUT in $conf"
    done
    for t in $RUNNERS; do
        in_list "$t" "$TARGETS" || die "runner '$t' is not listed in TARGETS"
    done
    if [ -n "$ENV_COMMAND" ]; then
        [ -n "$ENV_PATHS" ] || die "ENV_COMMAND is set, so ENV_PATHS must list the files that trigger it"
        RS_ENV_WORK=1
    else
        RS_ENV_WORK=0
    fi
}

require_ssh_settings() {
    local t
    for t in $TARGETS; do
        [ "$t" = "$LOCAL_MACHINE" ] && continue
        [ "$(target_enabled "$t")" = "1" ] || in_list "$t" "$RUNNERS" || continue
        [ -n "$(target_ssh "$t")" ] || die "set $(upper "$t")_SSH: '$t' is not this machine"
    done
}

#---------------------------------------------------------------- target lookups
target_enabled() {
    local v
    v=$(setting "$1" ENABLED)
    printf '%s' "${v:-1}"
}
target_ssh() { setting "$1" SSH; }
target_checkout() { # target_checkout TARGET
    local configured
    configured=$(setting "$1" CHECKOUT)
    # A literal $HOME/ is expanded by the machine that holds the checkout.
    case "$configured" in
        '$HOME/'*)
            if [ "${LOCAL_MACHINE:-}" = "$1" ]; then
                printf '%s/%s' "$HOME" "${configured#\$HOME/}"
            else
                printf '%s' "$configured"
            fi
            ;;
        *) printf '%s' "$configured" ;;
    esac
}
target_sync_detached() {
    local v
    v=$(setting "$1" SYNC_DETACHED)
    printf '%s' "${v:-0}"
}
target_env_work() {
    local v
    v=$(setting "$1" ENV_WORK)
    if [ "${v:-1}" = "0" ]; then printf '0'; else printf '%s' "$RS_ENV_WORK"; fi
}
upper() { printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_'; }

shell_quote() { # shell_quote STRING -> one single-quoted POSIX shell word
    local rest="$1" out="'"
    while :; do
        case "$rest" in
            *"'"*)
                out="$out${rest%%\'*}'\\''"
                rest="${rest#*\'}"
                ;;
            *) break ;;
        esac
    done
    printf "%s%s'" "$out" "$rest"
}

state_get() { eval "printf '%s' \"\${STATE_$(upper "$1")_$2:-}\""; }
state_set() { eval "STATE_$(upper "$1")_$2=\"\$3\""; }

#---------------------------------------------------------------- runtime paths
# Runtime files live outside the checkout, so they never make it dirty.
local_runtime_dir() {
    printf '%s/autoreposync-af/%s' "${XDG_STATE_HOME:-$HOME/.local/state}" "$RS_PROFILE"
}

peer_runtime_file() { # peer_runtime_file NAME -> path expression for the peer's shell
    printf '${XDG_STATE_HOME:-$HOME/.local/state}/autoreposync-af/%s/%s' "$RS_PROFILE" "$1"
}

init_runtime_files() {
    local dir
    dir=$(local_runtime_dir)
    mkdir -p "$dir" || die "cannot create $dir"
    PIDFILE="$dir/$PIDFILE_NAME"
    LOGFILE="$dir/$LOGFILE_NAME"
    STATUSFILE="$dir/$STATUSFILE_NAME"
    BOUNDEDFILE="$dir/$BOUNDEDFILE_NAME.$$"
}

#---------------------------------------------------------------- host identity
# AUTOREPOSYNC_HOST names this machine outright. Otherwise the machine's name
# (macOS ComputerName, else hostname) is matched against <RUNNER>_HOSTNAME, a
# shell pattern that defaults to the runner's own name.
detect_local_machine() {
    local name r pattern
    if [ -n "${AUTOREPOSYNC_HOST:-}" ]; then
        in_list "$AUTOREPOSYNC_HOST" "$RUNNERS" || die "AUTOREPOSYNC_HOST '$AUTOREPOSYNC_HOST' is not listed in RUNNERS"
        printf '%s' "$AUTOREPOSYNC_HOST"
        return
    fi
    name=$(scutil --get ComputerName 2>/dev/null || hostname)
    for r in $RUNNERS; do
        pattern=$(setting "$r" HOSTNAME)
        case "$name" in
            ${pattern:-$r}) printf '%s' "$r"; return ;;
        esac
    done
    die "this machine ('$name') matches no runner; set <RUNNER>_HOSTNAME or AUTOREPOSYNC_HOST"
}

#---------------------------------------------------------------- logging
rs_log() { # rs_log LEVEL MESSAGE
    local line
    line="$(date -u '+%Y-%m-%dT%H:%M:%SZ') [$1] $2"
    printf '%s\n' "$line" >> "$LOGFILE"
    printf '%s\n' "$line"
}

# The POSIX sh program run on each target. It prints RS_* result lines. The
# heredoc is unquoted, so it must not contain backticks: they would run here, on
# the runner, while the program is being rendered.
build_sync_snippet() { # build_sync_snippet CHECKOUT SYNC_DETACHED ENV_WORK
    # The path is data: quoted, apart from a leading $HOME/ the target expands.
    local checkout
    case "$1" in
        '$HOME/'*) checkout="\"\$HOME\"/$(shell_quote "${1#\$HOME/}")" ;;
        *) checkout=$(shell_quote "$1") ;;
    esac
    cat <<SNIP
export PATH="\$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:\$PATH"
checkout=$checkout
if ! cd "\$checkout" 2>/dev/null; then echo "RS_MISSING no checkout at \$checkout"; exit 0; fi
branch=\$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || { echo "RS_MISSING not a git checkout at \$checkout"; exit 0; }
# Fetch before any gate: it touches refs only, so a dirty or parked checkout
# still gets a current origin ref.
fetch_failed=0
if ! fetch_out=\$(git fetch --quiet origin "$SYNC_BRANCH" 2>&1); then
    fetch_failed=1
    echo "RS_WARN fetch failed: \$(printf '%s' "\$fetch_out" | head -1)"
fi
rs_status() {
    branch=\$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
    if status_out=\$(git status --porcelain --untracked-files=normal 2>&1); then
        dirty=\$(printf '%s' "\$status_out" | grep -c . | tr -d ' ')
    else
        dirty=unknown
    fi
    head_short=\$(git rev-parse --short HEAD 2>/dev/null)
    om_short=\$(git rev-parse --short "origin/$SYNC_BRANCH" 2>/dev/null || printf 'none')
    behind=\$(git rev-list --count "HEAD..origin/$SYNC_BRANCH" 2>/dev/null || printf '?')
    echo "RS_STATUS branch=\$branch dirty=\$dirty head=\$head_short origin_head=\$om_short behind_ge=\$behind"
}
rs_status
sync_detached=$(shell_quote "${2:-0}")
on_sync_ref() {
    ref_now=\$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || return 1
    [ "\$ref_now" = "$SYNC_BRANCH" ] && return 0
    [ "\$sync_detached" = "1" ] && [ "\$ref_now" = "HEAD" ] || return 1
    for op in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG; do
        op_path=\$(git rev-parse --git-path "\$op" 2>/dev/null) || return 1
        [ -e "\$op_path" ] && return 1
    done
    return 0
}
env_work=${3:-0}
env_paths=$(shell_quote "$ENV_PATHS")
env_command=$(shell_quote "$ENV_COMMAND")
# Owed work: the range whose ENV_COMMAND has not finished is recorded in the
# git dir before the merge, so an interrupted run is retried on a later tick.
pending_env=\$(git rev-parse --git-path autoreposync-pending-env 2>/dev/null)
if [ -z "\$pending_env" ]; then
    echo "RS_WARN cannot resolve the git dir; refusing to merge without a place to record owed work"
    exit 0
fi
marker_lock="\$pending_env.lock"
marker_lock_held=0
done_env="\$pending_env.done"
env_work_owed() {
    [ "\$env_work" = "1" ] || return 1
    [ -s "\$pending_env" ] || return 1
    [ "\$(cat "\$pending_env" 2>/dev/null)" != "\$(cat "\$done_env" 2>/dev/null)" ]
}
# A symlink as lock: creating it and naming its owner is one step.
take_marker_lock() {
    [ "\$env_work" = "1" ] || return 0
    lock_tries=0
    while [ "\$lock_tries" -lt 10 ]; do
        if ln -s \$\$ "\$marker_lock" 2>/dev/null; then
            if [ "\$(readlink "\$marker_lock" 2>/dev/null)" = "\$\$" ]; then
                marker_lock_held=1
                return 0
            fi
            rm -f "\$marker_lock/\$\$"
        fi
        lock_holder=\$(readlink "\$marker_lock" 2>/dev/null)
        lock_holder_dead=0
        if [ -z "\$lock_holder" ] || ! kill -0 "\$lock_holder" 2>/dev/null; then
            lock_holder_dead=1
        else
            case "\$(ps -o state= -p "\$lock_holder" 2>/dev/null | tr -d ' ')" in
                Z*) lock_holder_dead=1 ;;
            esac
        fi
        if [ "\$lock_holder_dead" = "1" ]; then
            if [ "\$(readlink "\$marker_lock" 2>/dev/null)" = "\$lock_holder" ]; then
                rm -rf "\$marker_lock"
            fi
        else
            sleep 1
        fi
        lock_tries=\$((lock_tries + 1))
    done
    return 1
}
holding_marker_lock() {
    [ "\$marker_lock_held" = "1" ] && [ "\$(readlink "\$marker_lock" 2>/dev/null)" = "\$\$" ]
}
drop_marker_lock() {
    if holding_marker_lock; then rm -f "\$marker_lock"; fi
    marker_lock_held=0
}
record_owed_range() { # record_owed_range START TARGET - the lock must already be held
    [ "\$env_work" = "1" ] || return 0
    pend_tmp="\$pending_env.\$\$"
    if ! printf '%s %s\\n' "\$1" "\$2" > "\$pend_tmp"; then
        rm -f "\$pend_tmp"
        echo "RS_WARN cannot record owed ENV_COMMAND work at \$pending_env"; return 1
    fi
    if [ "\$(cat "\$pend_tmp")" != "\$1 \$2" ]; then
        rm -f "\$pend_tmp"
        echo "RS_WARN owed-work marker did not land intact at \$pend_tmp"; return 1
    fi
    if [ -d "\$pending_env" ]; then
        rm -f "\$pend_tmp"
        echo "RS_WARN a directory stands where the owed-work marker belongs at \$pending_env"; return 1
    fi
    if ! holding_marker_lock; then
        rm -f "\$pend_tmp"; marker_lock_held=0
        echo "RS_WARN another sync reclaimed the owed-work marker lock mid-section; refusing to record"; return 1
    fi
    if ! mv -f "\$pend_tmp" "\$pending_env"; then
        rm -f "\$pend_tmp"
        echo "RS_WARN cannot record owed ENV_COMMAND work at \$pending_env"; return 1
    fi
    if [ ! -f "\$pending_env" ] || [ "\$(cat "\$pending_env" 2>/dev/null)" != "\$1 \$2" ]; then
        rm -f "\$pend_tmp"
        echo "RS_WARN owed ENV_COMMAND work is not readable at \$pending_env after recording it"; return 1
    fi
    return 0
}
owed_target_superseded() {
    on_sync_ref || return 1
    env_work_owed || return 1
    sup_target=\$(awk 'NR==1{print \$2}' "\$pending_env")
    [ -n "\$sup_target" ] || return 1
    sup_head=\$(git rev-parse HEAD 2>/dev/null) || return 1
    [ -n "\$sup_head" ] || return 1
    [ "\$sup_head" != "\$sup_target" ] || return 1
    git merge-base --is-ancestor "\$sup_target" "\$sup_head" 2>/dev/null
}
widen_owed_work_to_head() {
    owed_target_superseded || return 0
    take_marker_lock || return 0
    if owed_target_superseded; then
        sup_start=\$(awk 'NR==1{print \$1}' "\$pending_env")
        if record_owed_range "\$sup_start" "\$sup_head"; then
            echo "RS_WARN owed ENV_COMMAND work widened from \$sup_target to \$sup_head, which this checkout has already moved to"
        fi
    fi
    drop_marker_lock
}

run_env_work() { # run_env_work OLD NEW
notes=""
if [ "\$env_work" != "1" ]; then notes=" env-work-disabled"; return 0; fi
head_now=\$(git rev-parse HEAD 2>/dev/null)
if [ "\$head_now" != "\$2" ]; then
    notes=" env-work-deferred"
    echo "RS_WARN ENV_COMMAND work owed at \$1 -> \$2, but this checkout is at \${head_now:-an unreadable HEAD}; keeping the marker rather than running ENV_COMMAND against a different tree"
    return 1
fi
set -f
paths_state=\$(git status --porcelain -- \$env_paths 2>/dev/null)
set +f
if [ -n "\$paths_state" ]; then
    notes=" env-work-deferred"
    echo "RS_WARN ENV_COMMAND work owed at \$1 -> \$2, but the ENV_PATHS files are modified here; keeping the marker rather than using what is on disk"
    return 1
fi
set -f
if ! environment_changes=\$(git diff --name-only "\$1" "\$2" -- \$env_paths); then
    set +f
    notes=" env-work-deferred"
    echo "RS_WARN ENV_COMMAND work owed at \$1 -> \$2, but git diff could not read what changed; keeping the marker"
    return 1
fi
set +f
if [ -n "\$environment_changes" ]; then
    if env_out=\$(sh -c "\$env_command" </dev/null 2>&1); then notes="\$notes env-command-ok"
    else notes="\$notes env-command-FAILED"; echo "RS_WARN ENV_COMMAND failed: \$(printf '%s' "\$env_out" | tail -1)"; fi
fi
done_tmp="\$done_env.\$\$"
if [ ! -d "\$done_env" ] \\
    && printf '%s %s\\n' "\$1" "\$2" > "\$done_tmp" \\
    && mv -f "\$done_tmp" "\$done_env" \\
    && [ -f "\$done_env" ] \\
    && [ "\$(cat "\$done_env" 2>/dev/null)" = "\$1 \$2" ]; then
    :
else
    rm -f "\$done_tmp"
    echo "RS_WARN cannot record the completed range at \$done_env; the next tick will redo it"
fi
}

resume_owed_work_before_exiting() { # resume_owed_work_before_exiting REASON
    env_work_owed || return 0
    widen_owed_work_to_head
    env_work_owed || return 0
    pend_old=\$(awk 'NR==1{print \$1}' "\$pending_env")
    pend_new=\$(awk 'NR==1{print \$2}' "\$pending_env")
    echo "RS_WARN \$1, but ENV_COMMAND work is owed at \$pend_old -> \$pend_new; ENV_COMMAND runs now"
    if run_env_work "\$pend_old" "\$pend_new"; then
        echo "RS_WARN resumed ENV_COMMAND work at \$pend_old -> \$pend_new\${notes:+ (\${notes# })}"
    fi
}

if [ "\$fetch_failed" = "1" ]; then
    resume_owed_work_before_exiting "fetch failed, origin/$SYNC_BRANCH is stale"
    echo "RS_SKIP fetch failed, origin/$SYNC_BRANCH is stale"; exit 0
fi
if ! on_sync_ref; then
    resume_owed_work_before_exiting "not on $SYNC_BRANCH (on \$branch)"
    echo "RS_SKIP not on $SYNC_BRANCH (on \$branch)"; exit 0
fi
if [ "\$dirty" = "unknown" ]; then
    echo "RS_WARN cannot read the working tree: \$(printf '%s' "\$status_out" | head -1)"
    echo "RS_SKIP working tree state is unknown"; exit 0
fi
if [ "\$dirty" -gt 0 ]; then
    if env_work_owed; then
        echo "RS_WARN dirty tree AND ENV_COMMAND work owed at \$(cat "\$pending_env"): an interrupted tick may have left this checkout part way through a merge; MERGING will skip here until a human looks"
        resume_owed_work_before_exiting "the working tree is dirty"
    fi
    echo "RS_SKIP working tree is dirty"; exit 0
fi
old=\$(git rev-parse HEAD)
target=\$(git rev-parse "origin/$SYNC_BRANCH")
if [ "\$old" != "\$target" ] || owed_target_superseded; then
    if ! take_marker_lock; then
        echo "RS_WARN another sync on this checkout still owns the owed-work marker; refusing to merge without recording what this run would owe"
        exit 0
    fi
    old=\$(git rev-parse HEAD)
    target=\$(git rev-parse "origin/$SYNC_BRANCH")
    branch=\$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
    if ! on_sync_ref; then
        drop_marker_lock
        resume_owed_work_before_exiting "the checkout moved to \$branch while this tick was fetching or waiting"
        echo "RS_SKIP not on $SYNC_BRANCH (on \$branch)"; exit 0
    fi
    if ! status_out=\$(git status --porcelain --untracked-files=normal 2>&1); then
        drop_marker_lock
        echo "RS_WARN cannot read the working tree: \$(printf '%s' "\$status_out" | head -1)"
        echo "RS_SKIP working tree state is unknown"; exit 0
    fi
    dirty=\$(printf '%s' "\$status_out" | grep -c . | tr -d ' ')
    if [ "\$dirty" != "0" ]; then
        drop_marker_lock
        resume_owed_work_before_exiting "the working tree went dirty while this tick was fetching or waiting"
        echo "RS_SKIP working tree is dirty (\$dirty)"; exit 0
    fi
fi
if [ "\$old" != "\$target" ] || owed_target_superseded; then
    pend_start="\$old"
    if env_work_owed; then
        pend_start=\$(awk 'NR==1{print \$1}' "\$pending_env")
        echo "RS_WARN carrying forward ENV_COMMAND work left unfinished at \$pend_start"
    fi
    if ! record_owed_range "\$pend_start" "\$target"; then
        drop_marker_lock; exit 0
    fi
fi
if [ "\$old" = "\$target" ] && ! owed_target_superseded; then
    new="\$old"
elif ! pull_out=\$(git merge --ff-only "\$target" 2>&1); then
    drop_marker_lock
    echo "RS_SKIP pull failed: \$(printf '%s' "\$pull_out" | tail -1)"; exit 0
else
    new=\$(git rev-parse HEAD)
fi
drop_marker_lock
if [ "\$old" = "\$new" ]; then
    if env_work_owed; then
        pend_old=\$(awk 'NR==1{print \$1}' "\$pending_env")
        pend_new=\$(awk 'NR==1{print \$2}' "\$pending_env")
        echo "RS_WARN resuming ENV_COMMAND work left unfinished at \$pend_old -> \$pend_new"
        if run_env_work "\$pend_old" "\$pend_new"; then
            rs_status
            echo "RS_SYNCED \$pend_old -> \$pend_new (resumed\${notes:+, \${notes# }})"
        else
            rs_status
            echo "RS_SKIP ENV_COMMAND work still owed at \$pend_old -> \$pend_new\${notes:+ (\${notes# })}"
        fi
        exit 0
    fi
    echo "RS_UPTODATE \$new"; exit 0
fi
run_env_work "\$pend_start" "\$target"
rs_status
echo "RS_SYNCED \$old -> \$new\${notes:+ (\${notes# })}"
SNIP
}

# Run a command in its own process group under a deadline. rc 124 = deadline
# hit and the group killed; rc 125 = the group could not be recorded, so the
# command was not allowed to run. No timeout(1): stock macOS lacks it.
run_bounded() { # run_bounded DEADLINE_S COMMAND [ARG...]
    local deadline="$1" outfile pid waited=0 rc=0 had_monitor=0
    shift
    outfile=$(mktemp "${TMPDIR:-/tmp}/autoreposync-out.XXXXXX") || return 1
    case "$-" in *m*) had_monitor=1 ;; esac
    set -m
    "$@" < /dev/null > "$outfile" 2>/dev/null &
    pid=$!
    if [ -n "$BOUNDEDFILE" ] && ! publish_bounded_owner "$pid"; then
        kill -TERM -"$pid" 2>/dev/null
        sleep 1
        kill -KILL -"$pid" 2>/dev/null
        wait "$pid" 2>/dev/null || true
        [ "$had_monitor" -eq 1 ] || set +m
        rm -f "$outfile"
        rs_log WARN "cannot publish the bounded child's process group at $BOUNDEDFILE; killed it rather than running it untracked"
        return 125
    fi
    [ "$had_monitor" -eq 1 ] || set +m
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$deadline" ]; then
            kill -TERM -"$pid" 2>/dev/null
            sleep 1
            kill -KILL -"$pid" 2>/dev/null
            wait "$pid" 2>/dev/null || true
            [ -z "$BOUNDEDFILE" ] || rm -f "$BOUNDEDFILE"
            rm -f "$outfile"
            return 124
        fi
        sleep 1
        waited=$((waited + 1))
    done
    wait "$pid" || rc=$?
    [ -z "$BOUNDEDFILE" ] || rm -f "$BOUNDEDFILE"
    cat "$outfile"
    rm -f "$outfile"
    return $rc
}

# bash defers a trap while a command substitution runs, so `stop` also signals
# the recorded process group directly.
install_daemon_traps() {
    if [ -z "${BOUNDEDFILE:-}" ]; then
        echo "REFUSING to arm the daemon: BOUNDEDFILE is unset" >&2
        exit 1
    fi
    trap 'kill_bounded_child; rm -f "$PIDFILE"' EXIT
    trap 'rs_log INFO "daemon stopping (signal)"; exit 0' INT TERM
}

bounded_record_of() { # bounded_record_of PID -> the record that PID's run_bounded owns
    printf '%s/%s.%s' "$(dirname "$PIDFILE")" "$BOUNDEDFILE_NAME" "$1"
}

publish_bounded_owner() { # publish_bounded_owner PID -> 0 if the record is on disk
    if [ -d "$BOUNDEDFILE" ]; then return 1; fi
    printf '%s' "$1" > "$BOUNDEDFILE.new" 2>/dev/null \
        && mv -f "$BOUNDEDFILE.new" "$BOUNDEDFILE" 2>/dev/null \
        && [ -f "$BOUNDEDFILE" ] \
        && [ "$(cat "$BOUNDEDFILE" 2>/dev/null)" = "$1" ] && return 0
    rm -f "$BOUNDEDFILE.new" 2>/dev/null
    return 1
}

# End process groups left behind by a runner that died without cleaning up.
sweep_orphan_bounded_records() {
    local record owner
    for record in "$(dirname "$PIDFILE")/$BOUNDEDFILE_NAME".*; do
        [ -f "$record" ] || continue
        owner=${record##*.}
        case "$owner" in ""|*[!0-9]*) continue ;; esac
        owner_still_running "$owner" && continue
        kill_bounded_child "$record"
    done
}

wait_out_the_publish_window() { # wait_out_the_publish_window DAEMON_PID
    local record deadline start
    record=$(bounded_record_of "$1")
    deadline="$RS_STOP_PUBLISH_DEADLINE_S"
    start=$SECONDS
    while [ $((SECONDS - start)) -lt "$deadline" ]; do
        if [ -f "$record" ]; then
            kill_bounded_child "$record"
            return 0
        fi
        sleep 1
    done
    if [ -f "$record" ]; then
        kill_bounded_child "$record"
    fi
    return 0
}

kill_bounded_child() { # kill_bounded_child [RECORD]
    local pgid record
    record="${1:-${BOUNDEDFILE:-}}"
    [ -n "$record" ] && [ -f "$record" ] || return 0
    pgid=$(cat "$record" 2>/dev/null)
    rm -f "$record"
    [ -n "$pgid" ] || return 0
    kill -TERM -"$pgid" 2>/dev/null || true
    sleep 1
    kill -KILL -"$pgid" 2>/dev/null || true
}

run_on_target() { # run_on_target TARGET SNIPPET
    if [ "$1" = "$LOCAL_MACHINE" ]; then
        run_bounded "$RS_TARGET_DEADLINE_S" sh -c "$2"
    else
        # The far side runs this in the login shell, which may be zsh: it would not
        # split $env_paths into words. Run the program with sh, as locally.
        run_bounded "$RS_TARGET_DEADLINE_S" ssh $SSH_OPTS "$(target_ssh "$1")" "sh -c $(shell_quote "$2")"
    fi
}

fetch_remote_sha() {
    local out rc
    out=$(run_bounded "$RS_ORIGIN_DEADLINE_S" \
        git -C "$LOCAL_CHECKOUT" ls-remote origin "refs/heads/$SYNC_BRANCH")
    rc=$?
    [ $rc -eq 0 ] || return 0
    out=$(printf '%s\n' "$out" | awk 'NR==1{print $1}')
    is_object_id "$out" || return 0
    printf '%s\n' "$out"
}

is_object_id() { # is_object_id STRING - true only for a full git object id
    case "$1" in
        *[!0-9a-f]* | "") return 1 ;;
    esac
    case "${#1}" in
        40 | 64) return 0 ;;
    esac
    return 1
}

process_target() { # process_target TARGET
    local t="$1" out rc line last_event snippet
    snippet=$(build_sync_snippet "$(target_checkout "$t")" "$(target_sync_detached "$t")" "$(target_env_work "$t")")
    out=$(run_on_target "$t" "$snippet" 2>/dev/null)
    rc=$?
    if [ $rc -eq 124 ]; then
        rs_log WARN "$t: exceeded the ${RS_TARGET_DEADLINE_S}s deadline, killed"
        case "$(state_get "$t" REACH)" in
            "timed out"*) ;;
            *) state_set "$t" REACH "timed out after ${RS_TARGET_DEADLINE_S}s since $(date -u '+%Y-%m-%dT%H:%M:%SZ')" ;;
        esac
        return
    fi
    if [ $rc -eq 125 ]; then
        rs_log WARN "$t: refused, the bounded child's ownership could not be recorded (see the line above)"
        case "$(state_get "$t" REACH)" in
            "not attempted"*) ;;
            *) state_set "$t" REACH "not attempted, state directory unwritable since $(date -u '+%Y-%m-%dT%H:%M:%SZ')" ;;
        esac
        return
    fi
    if [ $rc -eq 255 ] || { [ $rc -ne 0 ] && ! printf '%s' "$out" | grep -q '^RS_'; }; then
        rs_log WARN "$t: unreachable (rc=$rc)"
        case "$(state_get "$t" REACH)" in
            "unreachable"*) ;;
            *) state_set "$t" REACH "unreachable (rc=$rc) since $(date -u '+%Y-%m-%dT%H:%M:%SZ')" ;;
        esac
        return
    fi
    state_set "$t" REACH "ok"
    last_event=$(state_get "$t" EVENT)
    while IFS= read -r line; do
        case "$line" in
            "RS_SYNCED "*)
                rs_log INFO "$t: synced ${line#RS_SYNCED }"
                state_set "$t" EVENT "$line"
                ;;
            "RS_UPTODATE "*)
                if [ "$line" != "$last_event" ]; then rs_log INFO "$t: up to date at ${line#RS_UPTODATE }"; fi
                state_set "$t" EVENT "$line"
                ;;
            "RS_SKIP "*)
                if [ "$line" != "$last_event" ]; then rs_log INFO "$t: skipped: ${line#RS_SKIP }"; fi
                state_set "$t" EVENT "$line"
                ;;
            "RS_MISSING "*)
                rs_log WARN "$t: ${line#RS_MISSING }"
                state_set "$t" EVENT "$line"
                state_set "$t" STATUS "${line#RS_MISSING }"
                state_set "$t" STATUS_AT "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
                ;;
            "RS_WARN "*)
                rs_log WARN "$t: ${line#RS_WARN }"
                ;;
            "RS_STATUS "*)
                state_set "$t" STATUS "${line#RS_STATUS }"
                state_set "$t" STATUS_AT "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
                ;;
            *)
                rs_log WARN "$t: unexpected output: $line"
                ;;
        esac
    done <<EOF
$out
EOF
}

json_escape() { # backslashes first, then quotes; values are single lines
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Keep the last measurement on disk so a restart does not blank status.json.
write_last_good() {
    local t scratch dest
    dest=$(last_good_path)
    if [ -d "$dest" ]; then return 1; fi
    scratch=$(mktemp "${dest}.XXXXXX") || return 1
    {
        for t in $TARGETS; do
            if [ "$(target_enabled "$t")" != "1" ]; then continue; fi
            if [ -z "$(state_get "$t" STATUS)" ]; then continue; fi
            printf '%s%s%s%s%s%s%s\n' "$t" "$RS_SEP" "$(state_get "$t" STATUS_AT)" \
                "$RS_SEP" "$(one_line "$(state_get "$t" EVENT)")" \
                "$RS_SEP" "$(one_line "$(state_get "$t" STATUS)")"
        done
    } > "$scratch" || { rm -f "$scratch"; return 1; }
    mv "$scratch" "$dest" || { rm -f "$scratch"; return 1; }
    [ -f "$dest" ] || return 1
}

one_line() { printf '%s' "$1" | tr '\t\n\037' '   '; }

last_good_path() {
    printf '%s' "${STATUSFILE%/*}/$LASTGOOD_NAME"
}

seed_state_from_last_good() {
    local t at ev st k known src
    src=$(last_good_path)
    if [ ! -f "$src" ]; then return 0; fi
    while IFS="$RS_SEP" read -r t at ev st; do
        known=0
        for k in $TARGETS; do
            if [ "$k" = "$t" ]; then known=1; fi
        done
        if [ "$known" != "1" ]; then continue; fi
        if [ -n "$(state_get "$t" STATUS)" ]; then continue; fi
        state_set "$t" STATUS_AT "$at"
        state_set "$t" EVENT "$ev"
        state_set "$t" STATUS "$st"
    done < "$src"
}

# Atomic rewrite: unique scratch file, then rename.
write_status_json() { # write_status_json REMOTE_SHA
    local t sep="" status status_at event reach scratch
    if [ -d "$STATUSFILE" ]; then return 1; fi
    scratch=$(mktemp "${STATUSFILE}.XXXXXX") || return 1
    {
        printf '{"generated":"%s","origin_head":"%s","targets":{' \
            "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1"
        for t in $TARGETS; do
            if [ "$(target_enabled "$t")" != "1" ]; then continue; fi
            status=$(json_escape "$(state_get "$t" STATUS)")
            status_at=$(state_get "$t" STATUS_AT)
            event=$(json_escape "$(state_get "$t" EVENT)")
            reach=$(state_get "$t" REACH)
            printf '%s"%s":{"reachable":"%s","status":"%s","as_of":"%s","last_event":"%s"}' \
                "$sep" "$t" "${reach:-not yet measured}" "$status" "$status_at" "$event"
            sep=","
        done
        printf '}}\n'
    } > "$scratch" || { rm -f "$scratch"; return 1; }
    mv "$scratch" "$STATUSFILE" || { rm -f "$scratch"; return 1; }
    [ -f "$STATUSFILE" ] || return 1
}

run_tick() {
    local remote_sha t
    remote_sha=$(fetch_remote_sha)
    if [ -z "$remote_sha" ]; then
        rs_log WARN "cannot read origin/$SYNC_BRANCH sha (git ls-remote failed)"
        remote_sha="unreachable"
    fi
    for t in $TARGETS; do
        if [ "$(target_enabled "$t")" != "1" ]; then continue; fi
        process_target "$t"
    done
    write_last_good || rs_log WARN "cannot publish $(last_good_path): a restart will lose the last good measurement"
    if ! write_status_json "$remote_sha"; then
        rs_log WARN "cannot publish $STATUSFILE: the snapshot is now stale or absent"
    fi
}

local_instance_pid() { # prints pid if a live local instance holds the pidfile
    local pid
    [ -f "$PIDFILE" ] || return 1
    pid=$(cat "$PIDFILE" 2>/dev/null)
    [ -n "$pid" ] && owner_still_running "$pid" || return 1
    printf '%s' "$pid"
}

peer_instance_check() { # peer_instance_check RUNNER -> "RUNNING <pid>" | "NONE" | "UNREACHABLE"
    local peer_pidfile out
    peer_pidfile=$(peer_runtime_file "$PIDFILE_NAME")
    out=$(ssh $SSH_OPTS "$(target_ssh "$1")" \
        "pid=\$(cat \"$peer_pidfile\" 2>/dev/null); if [ -n \"\$pid\" ] && kill -0 \"\$pid\" 2>/dev/null && ! ps -o state= -p \"\$pid\" 2>/dev/null | tr -d ' ' | grep -q '^Z'; then echo \"RUNNING \$pid\"; else echo NONE; fi" 2>/dev/null)
    case "$out" in
        "RUNNING "* | NONE) printf '%s' "$out" ;;
        *) printf 'UNREACHABLE' ;;
    esac
}

kill_peer_instance() { # kill_peer_instance RUNNER PID
    local peer_pidfile peer_bounded
    case "$2" in "" | *[!0-9]*) return 1 ;; esac
    peer_pidfile=$(peer_runtime_file "$PIDFILE_NAME")
    peer_bounded=$(peer_runtime_file "$BOUNDEDFILE_NAME.$2")
    # Also end the peer daemon's running command, waiting briefly for its
    # record to appear.
    ssh $SSH_OPTS "$(target_ssh "$1")" \
        "kill '$2' 2>/dev/null; rm -f \"$peer_pidfile\"; \
         tries=0; \
         while [ \$tries -lt 6 ]; do \
           [ -s \"$peer_bounded\" ] && break; \
           kill -0 '$2' 2>/dev/null || break; \
           sleep 1; tries=\$((tries + 1)); \
         done; \
         pg=\$(cat \"$peer_bounded\" 2>/dev/null); rm -f \"$peer_bounded\"; \
         [ -n \"\$pg\" ] && { kill -TERM -\"\$pg\" 2>/dev/null; sleep 1; kill -KILL -\"\$pg\" 2>/dev/null; }; true"
}

#---------------------------------------------------------------- subcommands
cmd_status() { # exits 1 when another runner could not be measured
    local m pid out logfile rc=0
    echo "profile: $RS_PROFILE"
    for m in $RUNNERS; do
        if [ "$m" = "$LOCAL_MACHINE" ]; then
            if pid=$(local_instance_pid); then echo "$m (this machine): RUNNING (pid $pid)"
            else echo "$m (this machine): not running"; fi
        else
            out=$(peer_instance_check "$m")
            case "$out" in
                "RUNNING "*) echo "$m: RUNNING (pid ${out#RUNNING })" ;;
                NONE) echo "$m: not running" ;;
                *) echo "$m: unreachable, not measured"; rc=1 ;;
            esac
        fi
    done
    echo "--- last log lines ($LOCAL_MACHINE: $LOGFILE)"
    tail -n 8 "$LOGFILE" 2>/dev/null || echo "(no local log yet)"
    for m in $RUNNERS; do
        [ "$m" = "$LOCAL_MACHINE" ] && continue
        logfile=$(peer_runtime_file "$LOGFILE_NAME")
        echo "--- last log lines ($m)"
        ssh $SSH_OPTS "$(target_ssh "$m")" "tail -n 8 \"$logfile\" 2>/dev/null || echo '(no log)'" 2>/dev/null \
            || echo "(unreachable)"
    done
    return "$rc"
}

cmd_stop() {
    local pid
    if pid=$(local_instance_pid); then
        kill "$pid" && rm -f "$PIDFILE"
        wait_out_the_publish_window "$pid"
        sweep_orphan_bounded_records
        echo "stopped local instance (pid $pid)"
    else
        sweep_orphan_bounded_records
        echo "no local instance running"
    fi
}

# Like the daemon traps, but --once does not own the pidfile.
install_once_traps() {
    if [ -z "${BOUNDEDFILE:-}" ]; then
        echo "REFUSING to run a tick: BOUNDEDFILE is unset, so a bounded child would be unreachable" >&2
        exit 1
    fi
    trap 'kill_bounded_child' EXIT
    trap 'rs_log INFO "tick cancelled (signal)"; exit 130' INT TERM
}

cmd_once() {
    echo "autoreposync --once on $LOCAL_MACHINE (one tick, no daemon, no instance lock)"
    install_once_traps
    seed_state_from_last_good
    run_tick
    echo "tick complete"
}

# A supervisor that restarts on failure sets AUTOREPOSYNC_SUPERVISED=1, so that
# "another instance holds the job" is a clean exit and not a restart loop.
refuse_start() { # refuse_start LINE...
    printf '%s\n' "$@" >&2
    if [ "${AUTOREPOSYNC_SUPERVISED:-0}" = "1" ]; then
        exit 0
    fi
    exit 1
}

cmd_daemon() { # cmd_daemon TAKEOVER(0|1)
    local pid peer peer_state
    if pid=$(local_instance_pid); then
        refuse_start "REFUSING to start: already running on $LOCAL_MACHINE (pid $pid)." \
            "Stop it with: scripts/autoreposync.sh stop"
    fi
    rm -f "$PIDFILE"
    sweep_orphan_bounded_records
    seed_state_from_last_good
    for peer in $RUNNERS; do
        [ "$peer" = "$LOCAL_MACHINE" ] && continue
        peer_state=$(peer_instance_check "$peer")
        case "$peer_state" in
            "RUNNING "*)
                if [ "$1" = "1" ]; then
                    rs_log INFO "takeover: stopping instance on $peer (pid ${peer_state#RUNNING })"
                    kill_peer_instance "$peer" "${peer_state#RUNNING }"
                else
                    refuse_start "REFUSING to start: autoreposync already runs on $peer (pid ${peer_state#RUNNING })." \
                        "To move it here: scripts/autoreposync.sh --takeover"
                fi
                ;;
            UNREACHABLE)
                rs_log WARN "runner $peer unreachable at startup; starting anyway, so two daemons may run until one is stopped"
                ;;
        esac
    done
    printf '%s' "$$" > "$PIDFILE"
    install_daemon_traps
    rs_log INFO "daemon started on $LOCAL_MACHINE (pid $$, tick ${TICK_SECONDS}s, targets: $TARGETS, branch: $SYNC_BRANCH)"
    while true; do
        run_tick
        sleep "$TICK_SECONDS" &
        wait $! || true
    done
}

case "${1:-}" in
    --help | -h | help)
        sed -n '/^# autoreposync-af:/,/^# See /p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    "" | --takeover | --once | status | stop | print-snippet) ;;
    *) die "unknown argument '$1' (try --help)" ;;
esac
load_config
if [ "${1:-}" = "print-snippet" ]; then
    build_sync_snippet "${2:?usage: print-snippet CHECKOUT [SYNC_DETACHED]}" "${3:-0}" "$RS_ENV_WORK"
    exit 0
fi
LOCAL_MACHINE=$(detect_local_machine) || exit 1
require_ssh_settings
LOCAL_CHECKOUT=$(target_checkout "$LOCAL_MACHINE")
if [ ! -d "$LOCAL_CHECKOUT/.git" ] && [ ! -f "$LOCAL_CHECKOUT/.git" ]; then
    die "local checkout not found at $LOCAL_CHECKOUT"
fi
init_runtime_files

case "${1:-}" in
    "")           cmd_daemon 0 ;;
    --takeover)   cmd_daemon 1 ;;
    --once)       cmd_once ;;
    status)       cmd_status ;;
    stop)         cmd_stop ;;
esac
