# Zombie-aware "can this PID still act" probe. `kill -0` alone succeeds for a
# zombie. An unreadable process state counts as running, so that a failing `ps`
# is never taken as permission to treat the daemon as gone.
#
# Source it, do not execute it. No `set` options here: they would leak into the
# caller.
owner_still_running() { # owner_still_running PID -> 0 if PID can still act
    kill -0 "$1" 2>/dev/null || return 1
    case "$(ps -o state= -p "$1" 2>/dev/null | tr -d ' ')" in
        Z*) return 1 ;;
    esac
    return 0
}
