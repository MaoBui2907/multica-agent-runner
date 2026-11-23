#!/bin/sh
# verify-runner — read-only health verdict for one runner pod after the
# concurrency change (HYP-48). Prints numbers, then PASS/WARN/FAIL per
# threshold. Changes nothing; safe to run in production.
#
# Run inside a runner pod:
#   kubectl -n multica exec <pod> -- /usr/local/lib/pi-runner/verify-runner
# or copy it in and run with sh.
#
# Thresholds (defined in deploy/k8s/README.md, section "Rollback and stop
# thresholds"). All memory numbers are WORKING SET — memory.current minus
# inactive_file — the same metric memory-brake fires on and the same one k8s
# uses to evict (HYP-49 MAJOR-2). memory.peak is printed for information only:
# it is the peak of memory.current, which counts reclaimable page cache, so it
# is not a threshold on a healthy pod.
#   working set sample max <= 80% of memory.max   PASS   >= 90% FAIL
#   oom_kill / oom_group_kill == 0                PASS   any increment FAIL
#   gate slot wait p90 <= 300 s                   PASS   > 900 s FAIL
#   cpu throttled_usec / usage_usec <= 5%         PASS   > 15% FAIL
set -u

CG=${CG:-/sys/fs/cgroup}
STATE_DIR=${PI_BUILD_SLOT_DIR:-$HOME/.pi-runner/build-slots}
GATE_LOG=${PI_BUILD_GATE_LOG:-$HOME/.pi-runner/build-gate.log}
BRAKE_LOG=${PI_MEM_BRAKE_LOG:-$HOME/.pi-runner/memory-brake.log}
DAEMON_LOG=${DAEMON_LOG:-$HOME/.multica/daemon.log}
# Working-set sampling: one reading is a snapshot of whatever build happened to
# be running; a short series is the cheapest honest substitute for a real peak
# of the working set (memory.peak tracks memory.current, not this).
SAMPLES=${VERIFY_SAMPLES:-6}
SAMPLE_INTERVAL=${VERIFY_SAMPLE_INTERVAL:-2}

WARN=0; FAIL=0
pass() { printf 'PASS  %-22s %s\n' "$1" "$2"; }
warn() { printf 'WARN  %-22s %s\n' "$1" "$2"; WARN=$((WARN + 1)); }
fail() { printf 'FAIL  %-22s %s\n' "$1" "$2"; FAIL=$((FAIL + 1)); }
num() { tr -dc '0-9' <"$1" 2>/dev/null; }
# count <pattern> <file> — `grep -c` prints 0 *and* exits 1 when nothing
# matches, so `x=$(grep -c ... || echo 0)` produced "0\n0" and later
# `[ "$x" -gt 0 ]` died with "Illegal number" (HYP-49 MINOR-2). Swallow the
# exit status and fall back to 0 without emitting a second value.
count() {
  _n=$(grep -c "$1" "$2" 2>/dev/null) || true
  case "${_n:-}" in ''|*[!0-9]*) _n=0 ;; esac
  printf '%s' "$_n"
}
stat_bytes() { awk -v k="$1" '$1 == k { print $2; exit }' "$CG/memory.stat" 2>/dev/null; }

echo "pod:            $(hostname)"
echo "cgroup:         $CG"
echo "concurrency:    ${MULTICA_DAEMON_MAX_CONCURRENT_TASKS:-<unset, image default 20>} per daemon"
echo "build slots:    ${PI_BUILD_SLOTS:-<unset, image default 2>} per pod"
echo "brake:          ${PI_MEM_BRAKE_PCT:-85}% of memory.max, metric=${PI_MEM_BRAKE_METRIC:-working_set}"
echo

# ── memory: working set vs the ceiling ────────────────────────────────────
max=$(num "$CG/memory.max")
if [ -n "$max" ] && [ "$max" -gt 0 ]; then
  echo "memory.max:     $((max / 1048576)) MiB"
  ws_max=0 cur=0 inactive=0 anon=0 i=0
  while [ "$i" -lt "$SAMPLES" ]; do
    cur=$(num "$CG/memory.current")
    [ -n "$cur" ] || break
    inactive=$(stat_bytes inactive_file); case "${inactive:-}" in ''|*[!0-9]*) inactive=0 ;; esac
    anon=$(stat_bytes anon); case "${anon:-}" in ''|*[!0-9]*) anon=0 ;; esac
    ws=$((cur - inactive)); [ "$ws" -lt 0 ] && ws=0
    [ "$ws" -gt "$ws_max" ] && ws_max=$ws
    i=$((i + 1))
    [ "$i" -lt "$SAMPLES" ] && sleep "$SAMPLE_INTERVAL"
  done
  if [ "$i" -gt 0 ]; then
    pct=$((ws_max * 100 / max))
    echo "memory.current: $((cur / 1048576)) MiB"
    echo "inactive_file:  $((inactive / 1048576)) MiB (reclaimable page cache — excluded from the metric)"
    echo "anon:           $((anon / 1048576)) MiB"
    echo "working_set:    $((ws_max / 1048576)) MiB max over $i sample(s) (${pct}%)"
    if [ "$pct" -ge 90 ]; then
      fail working-set "${pct}% of limit — at or above the FAIL threshold (90%)"
    elif [ "$pct" -gt 80 ]; then
      warn working-set "${pct}% of limit — above the 80% WARN band"
    else
      pass working-set "${pct}% of limit"
    fi
  else
    warn working-set "memory.current/memory.stat unreadable (cgroup v1 host?) — measure with kubectl top"
  fi
  peak=$(num "$CG/memory.peak")
  if [ -n "$peak" ]; then
    echo "memory.peak:    $((peak / 1048576)) MiB (info only: peak of memory.current, includes page cache)"
  fi
else
  warn working-set "memory.max unreadable (cgroup v1 host?) — measure with kubectl top"
fi

# ── kernel oom events ─────────────────────────────────────────────────────
if [ -r "$CG/memory.events" ]; then
  echo "memory.events:  $(tr '\n' ' ' <"$CG/memory.events")"
  kills=$(awk '/^oom_kill /{print $2} /^oom_group_kill /{print $2}' "$CG/memory.events" | awk '{s+=$1} END{print s+0}')
  if [ "${kills:-0}" -gt 0 ]; then
    fail oom-kill "$kills cgroup kill(s). With oom.group=1 one kill takes every task on this runner."
  else
    pass oom-kill "0 oom/oom_group kills since pod start"
  fi
else
  warn oom-kill "memory.events unreadable"
fi

# ── CPU throttling ────────────────────────────────────────────────────────
usage=$(awk '/^usage_usec /{print $2}' "$CG/cpu.stat" 2>/dev/null | tr -dc '0-9')
throttled=$(awk '/^throttled_usec /{print $2}' "$CG/cpu.stat" 2>/dev/null | tr -dc '0-9')
if [ -n "$usage" ] && [ "${usage:-0}" -gt 0 ]; then
  tpct=$((throttled * 100 / usage))
  echo "cpu.throttled:  ${tpct}% of cpu time (usage_usec=$usage)"
  if [ "$tpct" -gt 15 ]; then
    fail cpu-throttle "${tpct}% throttled — CPU is the binding constraint, lower concurrency"
  elif [ "$tpct" -gt 5 ]; then
    warn cpu-throttle "${tpct}% throttled — above the 5% band, watch p90 task duration"
  else
    pass cpu-throttle "${tpct}% throttled"
  fi
else
  warn cpu-throttle "cpu.stat unreadable"
fi

# ── heavy-work gate: is it in force, and is it starving builds? ───────────
gp=$(command -v npm 2>/dev/null || echo none)
case "$gp" in
  */pi-runner/gate-bin/*) pass gate-on-path "npm -> $gp" ;;
  none) warn gate-on-path "npm not on PATH — cannot confirm the gate is in force" ;;
  *) fail gate-on-path "npm -> $gp (real tool, NOT the gate): builds run unmetered" ;;
esac

if [ -r "$GATE_LOG" ]; then
  acquires=$(count 'action=acquire' "$GATE_LOG")
  timeouts=$(count 'action=timeout' "$GATE_LOG")
  blocked=$(count 'action=slot-held' "$GATE_LOG")
  reaped=$(count 'action=reap-done' "$GATE_LOG")
  reapfailed=$(count 'action=reap-failed' "$GATE_LOG")
  p90wait=$(grep 'action=acquire' "$GATE_LOG" 2>/dev/null |
    sed -n 's/.*waited=\([0-9]*\)s.*/\1/p' | sort -n |
    awk '{a[NR]=$1} END{if(NR==0){print 0; exit} i=int((NR*9+9)/10); if(i<1)i=1; if(i>NR)i=NR; print a[i]}')
  echo "gate:           acquires=$acquires timeouts=$timeouts slot_held=$blocked reaped=$reaped p90_wait=${p90wait:-0}s"
  if [ "${timeouts:-0}" -gt 0 ]; then
    warn gate-timeout "$timeouts build(s) gave up waiting for a slot (PI_BUILD_WAIT_TIMEOUT)"
  fi
  if [ "${reapfailed:-0}" -gt 0 ]; then
    warn gate-reap-failed "$reapfailed orphan group(s) survived TERM+KILL — slots stay closed; inspect the pod by hand"
  fi
  if [ "${p90wait:-0}" -ge 900 ]; then
    fail gate-wait "p90 slot wait ${p90wait}s — builds queue longer than the 15 min band"
  elif [ "${p90wait:-0}" -gt 300 ]; then
    warn gate-wait "p90 slot wait ${p90wait}s — above the 5 min band"
  else
    pass gate-wait "p90 ${p90wait:-0}s"
  fi
  # A slot can be held by a build whose wrapper was killed: the record's process
  # group is still alive, and the gate reaps it (HYP-52) or leaves it alone when
  # the wrapper marked it detached (a deliberate `npm run dev`). Count records,
  # live leaders, detached leftovers and legacy pid files.
  if [ -d "$STATE_DIR" ]; then
    records=0 live=0 detached=0
    for rec in "$STATE_DIR"/slot.*.record; do
      [ -e "$rec" ] || continue
      records=$((records + 1))
      rpid=$(sed -n 's/^pid=//p' "$rec" 2>/dev/null | tr -dc '0-9')
      [ -n "$rpid" ] && kill -0 "$rpid" 2>/dev/null && live=$((live + 1))
      grep -qx "detached=1" "$rec" 2>/dev/null && detached=$((detached + 1))
    done
    old=$(ls "$STATE_DIR"/slot.*.pid 2>/dev/null | wc -l | tr -dc '0-9')
    echo "gate slots:     records=$records leader_alive=$live detached=$detached legacy_pidfiles=${old:-0}"
    if [ "$blocked" -gt 0 ]; then
      warn gate-slot-known "$blocked slot(s) were held back; a detached record (npm run dev) or an orphan under reap explains it (see action=slot-held / action=reap-orphan)"
    fi
  fi
else
  warn gate-log "no gate log at $GATE_LOG yet (no heavy build since start?)"
fi

# ── memory-brake: did it have to kill anything? ──────────────────────────
if [ -r "$BRAKE_LOG" ]; then
  killed=$(count 'action=kill ' "$BRAKE_LOG")
  reused=$(count 'action=skip-reused-pid' "$BRAKE_LOG")
  if [ "${killed:-0}" -gt 0 ]; then
    fail memory-brake "$killed brake kill(s) — the pod reached the brake, not the ceiling"
  else
    pass memory-brake "no kills"
  fi
  [ "${reused:-0}" -gt 0 ] && echo "brake:          refused ${reused} stale/reused pid record(s) (never killed them)"
else
  pass memory-brake "no brake log (never armed/never fired)"
fi

# ── hang signal: HYP-47 showed the real failure mode is slowdown/hang ────
if [ -r "$DAEMON_LOG" ]; then
  aborted=$(count 'status=aborted' "$DAEMON_LOG")
  lastmin=$(grep -E 'starting agent|agent finished' "$DAEMON_LOG" 2>/dev/null | tail -1 | cut -c1-8)
  echo "daemon:         aborted=${aborted:-0} last_task_event=${lastmin:-none}"
  if [ "${aborted:-0}" -gt 0 ]; then
    warn hang "$aborted aborted session(s) — check whether they were watchdog kills under memory pressure"
  else
    pass hang "no aborted sessions"
  fi
else
  warn hang "daemon log unreadable"
fi

echo
if [ "$FAIL" -gt 0 ]; then
  echo "VERDICT: FAIL ($FAIL) — roll back (deploy/k8s/README.md -> Rollback)."
  exit 2
elif [ "$WARN" -gt 0 ]; then
  echo "VERDICT: WARN ($WARN) — keep observing; roll back if it turns into FAIL."
  exit 1
fi
echo "VERDICT: PASS"
exit 0
