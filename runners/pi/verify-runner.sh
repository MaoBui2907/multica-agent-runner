#!/bin/sh
# verify-runner — read-only health verdict for one runner pod after the
# concurrency change (HYP-48). Prints numbers, then PASS/WARN/FAIL per
# threshold. Changes nothing; safe to run in production.
#
# Run inside a runner pod:
#   kubectl -n multica exec <pod> -- /usr/local/lib/pi-runner/verify-runner
# or copy it in and run with sh.
#
# Thresholds (defined in deploy/k8s/README.md, section "Verify after apply"):
#   memory.peak  <= 80% of memory.max        PASS   > 90% FAIL
#   oom_kill / oom_group_kill == 0           PASS   any increment FAIL
#   gate slot wait p90 <= 300 s              PASS   > 900 s FAIL
#   cpu throttled_usec / usage_usec <= 5%    PASS   > 15% FAIL
set -u

CG=${CG:-/sys/fs/cgroup}
STATE_DIR=${PI_BUILD_SLOT_DIR:-$HOME/.pi-runner/build-slots}
GATE_LOG=${PI_BUILD_GATE_LOG:-$HOME/.pi-runner/build-gate.log}
BRAKE_LOG=${PI_MEM_BRAKE_LOG:-$HOME/.pi-runner/memory-brake.log}
DAEMON_LOG=${DAEMON_LOG:-$HOME/.multica/daemon.log}

WARN=0; FAIL=0
pass() { printf 'PASS  %-22s %s\n' "$1" "$2"; }
warn() { printf 'WARN  %-22s %s\n' "$1" "$2"; WARN=$((WARN + 1)); }
fail() { printf 'FAIL  %-22s %s\n' "$1" "$2"; FAIL=$((FAIL + 1)); }
num() { tr -dc '0-9' <"$1" 2>/dev/null; }

echo "pod:            $(hostname)"
echo "cgroup:         $CG"
echo "concurrency:    ${MULTICA_DAEMON_MAX_CONCURRENT_TASKS:-<unset, image default 20>} per daemon"
echo "build slots:    ${PI_BUILD_SLOTS:-<unset, image default 2>} per pod"
echo "brake:          ${PI_MEM_BRAKE_PCT:-85}% of memory.max"
echo

# ── memory ceiling vs peak ────────────────────────────────────────────────
max=$(num "$CG/memory.max")
peak=$(num "$CG/memory.peak")
if [ -n "$max" ] && [ -n "$peak" ] && [ "$max" -gt 0 ]; then
  pct=$((peak * 100 / max))
  echo "memory.max:     $((max / 1048576)) MiB"
  echo "memory.peak:    $((peak / 1048576)) MiB (${pct}%)"
  if [ "$pct" -ge 90 ]; then
    fail peak-memory "${pct}% of limit — at or above the FAIL threshold (90%)"
  elif [ "$pct" -gt 80 ]; then
    warn peak-memory "${pct}% of limit — above the 80% WARN band"
  else
    pass peak-memory "${pct}% of limit"
  fi
else
  warn peak-memory "memory.max/memory.peak unreadable (cgroup v1 host?) — measure with kubectl top"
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
  acquires=$(grep -c 'action=acquire' "$GATE_LOG" 2>/dev/null || echo 0)
  timeouts=$(grep -c 'action=timeout' "$GATE_LOG" 2>/dev/null || echo 0)
  p90wait=$(grep 'action=acquire' "$GATE_LOG" 2>/dev/null |
    sed -n 's/.*waited=\([0-9]*\)s.*/\1/p' | sort -n |
    awk '{a[NR]=$1} END{if(NR==0){print 0; exit} i=int((NR*9+9)/10); if(i<1)i=1; if(i>NR)i=NR; print a[i]}')
  echo "gate:           acquires=$acquires timeouts=$timeouts p90_wait=${p90wait:-0}s"
  if [ "${timeouts:-0}" -gt 0 ]; then
    warn gate-timeout "$timeouts build(s) gave up waiting for a slot (PI_BUILD_WAIT_TIMEOUT)"
  fi
  if [ "${p90wait:-0}" -ge 900 ]; then
    fail gate-wait "p90 slot wait ${p90wait}s — builds queue longer than the 15 min band"
  elif [ "${p90wait:-0}" -gt 300 ]; then
    warn gate-wait "p90 slot wait ${p90wait}s — above the 5 min band"
  else
    pass gate-wait "p90 ${p90wait:-0}s"
  fi
  if [ -e "$STATE_DIR" ]; then
    held=$(ls "$STATE_DIR"/slot.*.pid 2>/dev/null | wc -l | tr -dc '0-9')
    echo "gate slots:     ${held:-0} held right now"
  fi
else
  warn gate-log "no gate log at $GATE_LOG yet (no heavy build since start?)"
fi

# ── memory-brake: did it have to kill anything? ──────────────────────────
if [ -r "$BRAKE_LOG" ]; then
  killed=$(grep -c 'action=kill ' "$BRAKE_LOG" 2>/dev/null || echo 0)
  if [ "${killed:-0}" -gt 0 ]; then
    fail memory-brake "$killed brake kill(s) — the pod reached the brake, not the ceiling"
  else
    pass memory-brake "no kills"
  fi
else
  pass memory-brake "no brake log (never armed/never fired)"
fi

# ── hang signal: HYP-47 showed the real failure mode is slowdown/hang ────
if [ -r "$DAEMON_LOG" ]; then
  aborted=$(grep -c 'status=aborted' "$DAEMON_LOG" 2>/dev/null || echo 0)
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
