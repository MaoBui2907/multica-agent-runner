#!/usr/bin/env bash
# slot-record.sh — the shared contract for build-gate slot records. Sourced by
# build-gate and memory-brake; both must agree on what "this slot is still
# occupied by a live build" means, or one of them will grant/kill the wrong
# process group.
#
# A slot record (slot.N.record) is the *durable pointer* to one in-flight build:
#
#   pid=<session/process-group leader pid>
#   starttime=<field 22 of /proc/<pid>/stat: clock ticks since boot>
#   cmd=<the tool name that was asked for>
#   since=<UTC timestamp>
#
# Why starttime: a bare pid is not an identity. PIDs are recycled, so a record
# left behind by a crashed wrapper can, minutes later, name an unrelated process
# that happens to reuse the number. starttime + pgid are what make the record
# safe to kill from.
#
# Why the record is written by the *build itself* before it execs the real tool
# (see build-gate --gate-exec): `trap cleanup EXIT` cannot run on SIGKILL. If the
# parent wrote the record after forking, a watchdog kill in that window would
# leave a build running with no pointer to it at all, and the kernel has already
# released the flock — the exact hole measured in HYP-49.

# ── /proc helpers ───────────────────────────────────────────────────────────

# Everything in /proc/PID/stat after "PID (comm) ". comm is attacker/user
# controlled: it may contain spaces and ")", so never field-split the raw line.
# In the remainder, position N corresponds to the kernel's field N+2.
proc_stat_rest() {
  local line
  # /proc/<pid>/stat normally ends with a newline, but do not depend on it:
  # `read` returns non-zero at EOF even when it filled the variable.
  line=$(< "/proc/$1/stat") 2>/dev/null || return 1
  [ -n "$line" ] || return 1
  printf '%s\n' "${line##*\) }"
}

# Field 5 of /proc/PID/stat — the process group id.
proc_pgid() {
  local rest
  rest=$(proc_stat_rest "$1") || return 1
  # shellcheck disable=SC2086  # intentional word splitting of the numeric tail
  set -- $rest
  printf '%s\n' "${3:-}"
}

# Field 22 of /proc/PID/stat — start time in clock ticks since boot.
proc_starttime() {
  local rest
  rest=$(proc_stat_rest "$1") || return 1
  # shellcheck disable=SC2086
  set -- $rest
  printf '%s\n' "${20:-}"
}

# pgid_members PGID — "pid starttime" for every *live* (non-zombie) process in
# that process group. Used both to decide whether a slot is still occupied and
# to kill a group whose leader has already exited: the kernel keeps the group
# (and `kill -TERM -PGID` works) as long as any member is alive.
pgid_members() {
  local want=$1
  [ -d /proc ] || return 1
  # Single awk over every stat file: hundreds of pids otherwise, and this runs
  # in the acquire path and in the brake's kill path.
  awk -v want="$want" '
    {
      tail = $0
      sub(/^.*\) /, "", tail)   # greedy: drops "pid (comm) ", even if comm has ") "
      n = split(tail, f, " ")
      if (n < 20) next
      if (f[1] == "Z") next     # zombie: unkillable, holds no memory
      if (f[3] != want) next
      print $1, f[20]
    }
  ' /proc/[0-9]*/stat 2>/dev/null
}

# ── record files ────────────────────────────────────────────────────────────

slot_record_file() { printf '%s/slot.%s.record\n' "$1" "$2"; }

# slot_record_write DIR SLOT PID CMD — write the record atomically (tmp+rename,
# so a reader never sees a half-written record) and stamp the pid's real
# starttime. Returns non-zero if /proc/<pid>/stat is unreadable, which is also
# how a caller detects "the process died before we could record it".
slot_record_write() {
  local dir=$1 slot=$2 pid=$3 cmd=$4 st tmp
  mkdir -p "$dir" 2>/dev/null || return 1
  st=$(proc_starttime "$pid" 2>/dev/null)
  tmp="$dir/.slot.$slot.record.$$"
  {
    printf 'pid=%s\n' "$pid"
    printf 'starttime=%s\n' "${st:-0}"
    printf 'cmd=%s\n' "$cmd"
    printf 'since=%s\n' "$(date -u +%FT%TZ)"
    printf 'detached=0\n'
  } >"$tmp" 2>/dev/null || return 1
  mv -f "$tmp" "$dir/slot.$slot.record" 2>/dev/null || {
    rm -f "$tmp" 2>/dev/null
    return 1
  }
}

# slot_record_load FILE — sets REC_PID REC_STARTTIME REC_CMD REC_SINCE
# REC_DETACHED (1 when the wrapper exited normally and deliberately left a live
# process group behind, 0/missing when it died abnormally).
slot_record_load() {
  REC_PID=""
  REC_STARTTIME=""
  REC_CMD=""
  REC_SINCE=""
  REC_DETACHED="0"
  [ -r "$1" ] || return 1
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      pid) REC_PID=$v ;;
      starttime) REC_STARTTIME=$v ;;
      cmd) REC_CMD=$v ;;
      since) REC_SINCE=$v ;;
      detached) REC_DETACHED=$v ;;
    esac
  done <"$1" 2>/dev/null
  [ -n "$REC_PID" ]
}

# slot_record_mark_detached DIR SLOT PID — stamp detached=1 on *our* record.
#
# "Detached" means: the wrapper exited on its normal path (the build leader had
# finished) and deliberately left a process group behind — `npm run dev`,
# a watcher, a test server. Those must never be reaped by build-gate; they are
# legitimate long-lived children, and killing them would break the task that
# started them. A wrapper that dies from SIGKILL never runs this, so its record
# stays detached=0 and the gate knows the orphan is garbage.
slot_record_mark_detached() {
  local dir=$1 slot=$2 pid=$3 rec tmp
  rec=$(slot_record_file "$dir" "$slot")
  slot_record_load "$rec" || return 1
  # Only ever touch our own record: a recycled pid or a record another build
  # wrote must not be mislabelled as detached.
  [ "$REC_PID" = "$pid" ] || return 1
  tmp="$rec.tmp.$$"
  {
    grep -v '^detached=' "$rec" 2>/dev/null
    printf 'detached=1\n'
  } >"$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  mv -f "$tmp" "$rec" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

# slot_owner_state PID STARTTIME — live | orphan-live | recycled | gone
#
#   live        PID is alive, is a process-group leader, and its starttime
#               matches the record: this is our build.
#   orphan-live the leader is gone but processes with pgid == PID are still
#               alive (setsid children outlive their leader). Killable with
#               `kill -TERM -PID`, so the slot is still occupied.
#   recycled    PID exists but is not our build (different starttime, or not a
#               group leader). Never kill it; the record is stale.
#   gone        nothing is left in that process group.
slot_owner_state() {
  local pid=$1 starttime=$2 pgid st members
  case "$pid" in ''|*[!0-9]*) printf 'gone\n'; return ;; esac
  if pgid=$(proc_pgid "$pid" 2>/dev/null) && [ -n "$pgid" ]; then
    st=$(proc_starttime "$pid" 2>/dev/null)
    # Foreign process wearing our old pid number: not ours, never kill it.
    [ "$pgid" = "$pid" ] || { printf 'recycled\n'; return; }
    if [ -n "$starttime" ] && [ "$starttime" != "0" ] && [ "$st" != "$starttime" ]; then
      printf 'recycled\n'
      return
    fi
    printf 'live\n'
    return
  fi
  members=$(pgid_members "$pid" 2>/dev/null)
  if [ -n "$members" ]; then printf 'orphan-live\n'; else printf 'gone\n'; fi
}

# slot_file_state DIR SLOT — state of a slot's durable pointer:
#   live | orphan-live | recycled | gone | absent
# plus legacy-live | legacy-gone for a slot.N.pid written by an image older than
# this one (no starttime, so it can only be trusted for "is it still a group
# leader?"; both callers treat legacy-live as occupied and never kill it).
slot_file_state() {
  local dir=$1 slot=$2 rec old p st
  rec=$(slot_record_file "$dir" "$slot")
  if slot_record_load "$rec"; then
    slot_owner_state "$REC_PID" "$REC_STARTTIME"
    return
  fi
  old="$dir/slot.$slot.pid"
  if [ -r "$old" ]; then
    p=$(tr -dc '0-9' <"$old" 2>/dev/null)
    st=""
    if [ -n "$p" ]; then st=$(proc_pgid "$p" 2>/dev/null); fi
    if [ -n "$p" ] && [ "$st" = "$p" ]; then
      printf 'legacy-live\n'
    else
      printf 'legacy-gone\n'
    fi
    return
  fi
  printf 'absent\n'
}

# slot_state_of DIR SLOT — like slot_file_state, but also leaves the record
# fields (REC_PID, REC_DETACHED, …) in the *calling* shell.
#
# `state=$(slot_file_state …)` runs in a subshell: REC_* would be set there and
# lost, so a caller that needs both the state and the record (the reaping
# decision does) must use this instead.
slot_state_of() {
  local dir=$1 slot=$2
  REC_PID=""
  REC_STARTTIME=""
  REC_CMD=""
  REC_SINCE=""
  REC_DETACHED="0"
  if slot_record_load "$(slot_record_file "$dir" "$slot")"; then
    SLOT_STATE=$(slot_owner_state "$REC_PID" "$REC_STARTTIME")
    return 0
  fi
  SLOT_STATE=$(slot_file_state "$dir" "$slot")
}
