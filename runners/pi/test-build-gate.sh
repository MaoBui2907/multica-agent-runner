#!/usr/bin/env bash
# Tests for runners/pi/build-gate and runners/pi/memory-brake.
#
# These run unprivileged (uid 1000) on any Linux host with bash + flock; no
# container, no Kubernetes, no cluster. They assert behaviour, not "it ran":
# peak observed concurrency, pass-through paths, timeout exit code, exit-code
# propagation, and that memory-brake kills only the build process groups.
#
# The suite is mutation-checked: every assert added for HYP-49 was verified to
# fail when its fix is reverted (see the PR comment for the exact mutants). In
# particular the SIGKILL case below reproduces the measured hole — with
# PI_BUILD_SLOTS=1 a killed wrapper must not let a second build run beside the
# orphaned first one.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
GATE=$HERE/build-gate
BRAKE=$HERE/memory-brake
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

pass=0 fail=0
ok()   { printf 'ok   %s\n' "$*"; pass=$((pass + 1)); }
bad()  { printf 'FAIL %s\n' "$*"; fail=$((fail + 1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi; }

# Field access on /proc/<pid>/stat, same rules as slot-record.sh (comm may hold
# spaces, so cut everything through the last ') '). Field N of the kernel's
# numbering is $((N-2)) in the tail.
stat_field() { # pid tail-position
  local l want=$2
  l=$(< "/proc/$1/stat") 2>/dev/null || return 1
  l=${l##*) }
  # shellcheck disable=SC2086
  set -- $l
  printf '%s' "${!want}"
}
pgid_of()      { stat_field "$1" 3; }    # kernel field 5
starttime_of() { stat_field "$1" 20; }   # kernel field 22

# ── harness: a fake heavy tool + a gate-bin dir that shadows it ─────────────
REALBIN=$WORK/realbin
GATEBIN=$WORK/gatebin
mkdir -p "$REALBIN" "$GATEBIN"
cat >"$REALBIN/heavytool" <<'EOF'
#!/usr/bin/env bash
# records enter/exit timestamps so the test can compute real concurrency
printf '%s enter %s\n' "$(date +%s.%N)" "$$" >> "$HEAVY_TRACE"
trap 'printf "%s exit %s\n" "$(date +%s.%N)" "$$" >> "$HEAVY_TRACE"; exit 143' TERM
[[ ${HEAVY_SLEEP:-1} == 0 ]] || sleep "${HEAVY_SLEEP:-1}"
printf '%s exit %s\n' "$(date +%s.%N)" "$$" >> "$HEAVY_TRACE"
exit "${HEAVY_RC:-0}"
EOF
chmod +x "$REALBIN/heavytool"
ln -s "$GATE" "$GATEBIN/heavytool"

peak_concurrency() {
  awk '{print $1, $2}' "$1" 2>/dev/null | sort -n | awk '
    $2=="enter"{n++; if(n>max)max=n} $2=="exit"{n--}
    END{print max+0}'
}

run_slots() { # $1=slots $2=jobs
  export HEAVY_TRACE=$WORK/trace.$1.$2 PI_BUILD_SLOTS=$1 \
         PI_BUILD_SLOT_DIR=$WORK/slots PI_BUILD_GATE_LOG=$WORK/gate.log \
         HEAVY_SLEEP=1 PATH=$GATEBIN:$REALBIN:/usr/bin:/bin
  : >"$HEAVY_TRACE"
  for _ in $(seq 1 "$2"); do heavytool & done
  wait
}

# fake cgroup writer: current, inactive_file, anon (bytes)
write_cg() { # $1=dir $2=current $3=inactive_file $4=anon
  mkdir -p "$1"
  printf '%s\n' "$2" >"$1/memory.current"
  printf 'anon %s\nfile %s\ninactive_anon 0\ninactive_file %s\nactive_file 0\n' \
    "$4" "$3" "$3" >"$1/memory.stat"
}

# ── 1. the cap actually binds ───────────────────────────────────────────────
run_slots 2 6
check "slots=2 with 6 jobs never exceeds 2 concurrent" "[ $(peak_concurrency $WORK/trace.2.6) -eq 2 ]"
check "all 6 jobs completed"                          "[ $(grep -c exit $WORK/trace.2.6) -eq 6 ]"
check "gate logged 6 acquires on 2 slots"             "[ $(grep -c 'action=acquire' $WORK/gate.log) -eq 6 ]"
check "gate log shows slot 1 and slot 2 in use"        "grep -q 'slot=1 ' $WORK/gate.log && grep -q 'slot=2 ' $WORK/gate.log"

run_slots 1 4
check "slots=1 serialises 4 jobs to peak 1"            "[ $(peak_concurrency $WORK/trace.1.4) -eq 1 ]"

run_slots 3 6
check "slots=3 with 6 jobs peaks at 3"                 "[ $(peak_concurrency $WORK/trace.3.6) -eq 3 ]"

# ── 2. pass-through paths must not serialise anything ──────────────────────
: >"$WORK/gate.log"
run_slots 0 3
check "PI_BUILD_SLOTS=0 disables the gate (peak 3)"    "[ $(peak_concurrency $WORK/trace.0.3) -eq 3 ]"
check "disabled gate logs no acquire"                  "! grep -q 'action=acquire' $WORK/gate.log"

# PI_BUILD_GATE_HELD must skip the semaphore *with the gate really on*.
# HYP-49 MINOR-1: the old version of this assert ran after run_slots 0 3, so
# PI_BUILD_SLOTS=0 was still exported and the gate was already disabled — the
# assert passed with the guard deleted. Now: gate enabled (SLOTS=1), its single
# slot held by another build, and the held command must run *without* waiting.
# Guard present -> immediate pass-through; guard removed -> waits for the slot
# and exits 75 inside PI_BUILD_WAIT_TIMEOUT.
export PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 \
       PI_BUILD_SLOT_DIR=$WORK/slots-held PI_BUILD_GATE_LOG=$WORK/gate-held.log \
       HEAVY_TRACE=$WORK/trace.held HEAVY_SLEEP=3
: >"$HEAVY_TRACE"
: >"$WORK/gate-held.log"
heavytool & holder=$!        # occupies the only slot
sleep 0.7
# HEAVY_SLEEP=0 for the nested call: this assert measures *waiting for a slot*,
# not how long the tool itself runs.
held_start=$SECONDS
HEAVY_SLEEP=0 PI_BUILD_GATE_HELD=1 PI_BUILD_WAIT_TIMEOUT=5 heavytool
held_rc=$?
held_elapsed=$((SECONDS - held_start))
wait "$holder" 2>/dev/null
check "PI_BUILD_GATE_HELD=1 runs with the gate enabled (rc=0)"  "[ $held_rc -eq 0 ]"
check "PI_BUILD_GATE_HELD=1 does not queue for a slot"          "[ $held_elapsed -lt 2 ]"
check "nested pass-through took no slot (no acquire in its window)" \
      "[ $(grep -c 'action=acquire' $WORK/gate-held.log) -eq 1 ]"

# ── 2b. no slot leak when a build leaves a grandchild behind ─────────────
cat >"$REALBIN/daemoniser" <<'EOF'
#!/usr/bin/env bash
# leaves a detached child behind that inherits the shell's fds
setsid sleep 5 >/dev/null 2>&1 </dev/null &
exit 0
EOF
chmod +x "$REALBIN/daemoniser"
ln -sfn "$GATE" "$GATEBIN/daemoniser"
: >"$WORK/gate.log"
export PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 \
       PI_BUILD_SLOT_DIR=$WORK/slots-leak PI_BUILD_GATE_LOG=$WORK/gate.log \
       HEAVY_SLEEP=0
daemoniser >/dev/null 2>&1
start=$SECONDS
timeout 10 env PI_BUILD_WAIT_TIMEOUT=3 heavytool
check "slot is released even if the build leaked a daemon child" "[ $? -eq 0 ] && [ $((SECONDS - start)) -lt 3 ]"

# ── 2c. login shells must not escape the gate ─────────────────────────────
# the profile script lives in /etc/profile.d in the image, next to this one in git
cp "${HERE}/gate-profile.sh" "$WORK/profile.sh" 2>/dev/null || cp /etc/profile.d/zz-pi-runner-gate.sh "$WORK/profile.sh"
out=$(env -i HOME="$HOME" PATH=/usr/local/bin:/usr/bin:/bin bash -c ". '$WORK/profile.sh'; printf '%s' \"\$PATH\"")
check "gate-profile.sh re-prepends the gate after PATH is reset" "printf '%s' \"\$out\" | grep -q 'gate-bin'"
out=$(env -i HOME="$HOME" PATH=/usr/local/lib/pi-runner/gate-bin:/usr/bin:/bin bash -c ". '$WORK/profile.sh'; printf '%s' \"\$PATH\"")
check "gate-profile.sh is idempotent"                          "printf '%s' \"\$out\" | grep -c 'gate-bin' | grep -qx 1"

# ── 2d. the recorded pid must be the process-group leader ────────────────
# memory-brake kills -PGID; if the gate recorded a non-leader pid it would kill
# the wrong thing (or nothing).
: >"$WORK/gate.log"
export PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 \
       PI_BUILD_SLOT_DIR=$WORK/slots-pgid PI_BUILD_GATE_LOG=$WORK/gate.log \
       HEAVY_SLEEP=3 HEAVY_TRACE=/dev/null
heavytool & gate_bg=$!
sleep 1
pidf=$(ls "$WORK/slots-pgid"/slot.*.record 2>/dev/null | head -n1)
rec=$(sed -n 's/^pid=//p' "$pidf" 2>/dev/null)
rec_st=$(sed -n 's/^starttime=//p' "$pidf" 2>/dev/null)
pgid=$(pgid_of "$rec" 2>/dev/null)
st_now=$(starttime_of "$rec" 2>/dev/null)
check "gate records the build's process-group leader" "[ -n '$rec' ] && [ '$rec' = '$pgid' ]"
check "gate records the leader's starttime (field 22)" "[ -n '$rec_st' ] && [ '$rec_st' = '$st_now' ]"
wait "$gate_bg" 2>/dev/null
check "record is removed once the build exited"        "[ ! -e '$pidf' ]"

# ── 3. exit code propagation and missing tool ──────────────────────────────
export PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOT_DIR=$WORK/slots \
       PI_BUILD_GATE_LOG=$WORK/gate.log HEAVY_SLEEP=0 HEAVY_TRACE=/dev/null
HEAVY_RC=7 heavytool; check "exit code 7 propagates through the gate" "[ $? -eq 7 ]"
HEAVY_RC=0 heavytool; check "exit code 0 propagates through the gate" "[ $? -eq 0 ]"
PATH=$GATEBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 heavytool 2>/dev/null
check "tool missing outside gate exits 127"            "[ $? -eq 127 ]"

# ── 4. slot wait timeout fails closed, with a clear message ────────────────
export PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 \
       PI_BUILD_SLOT_DIR=$WORK/slots2 PI_BUILD_GATE_LOG=$WORK/gate.log \
       HEAVY_SLEEP=3 HEAVY_TRACE=/dev/null
heavytool &            # holds the single slot
sleep 0.5
out=$(PI_BUILD_WAIT_TIMEOUT=1 heavytool 2>&1); rc=$?
wait
check "waiting past PI_BUILD_WAIT_TIMEOUT exits 75"    "[ $rc -eq 75 ]"
check "timeout message names the slots and the remedy" "printf '%s' \"\$out\" | grep -q 'heavy-work slots' && printf '%s' \"\$out\" | grep -q 'PI_BUILD_SLOTS'"
check "timeout is logged"                              "grep -q 'action=timeout' $WORK/gate.log"

# ── 5. MAJOR-1 + reaping: a SIGKILLed wrapper must not open the cap NOR
#       deadlock it forever ────────────────────────────────────────────────
# Reproduces the HYP-49 repro (SLOTS=1, wrapper killed by the tool watchdog,
# build still running in its own session) and the HYP-52 AC on top of it: the
# orphan must be reaped so the slot comes back — but only after its process
# group is really gone, never in parallel with B.
SL=$WORK/slots-sigkill
REAP_GRACE=2
export PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 \
       PI_BUILD_SLOT_DIR=$SL PI_BUILD_GATE_LOG=$WORK/gate-sigkill.log \
       PI_BUILD_GATE_REAP_GRACE=$REAP_GRACE \
       HEAVY_TRACE=$WORK/trace.sigkill HEAVY_SLEEP=25

# A tool that ignores TERM: the "stubborn orphan" the AC requires the gate to
# escalate to SIGKILL for. `trap '' TERM` is inherited by its children, so a
# plain `kill -TERM` on the group leaves the whole tree running.
cat >"$REALBIN/stubborn" <<'EOF'
#!/usr/bin/env bash
trap '' TERM
printf '%s enter %s\n' "$(date +%s.%N)" "$$" >> "$HEAVY_TRACE"
sleep "${HEAVY_SLEEP:-30}"
printf '%s exit %s\n' "$(date +%s.%N)" "$$" >> "$HEAVY_TRACE"
EOF
chmod +x "$REALBIN/stubborn"
ln -sfn "$GATE" "$GATEBIN/stubborn"

# start_orphan TOOL SLOT_DIR LOG — leaves an orphan behind a SIGKILLed wrapper.
# Sets ORPHAN_WRAPPER / ORPHAN_PID instead of echoing them: a command
# substitution would wait for its pipe to close, and the background build
# inherits that pipe (the test would block until the build finished).
ORPHAN_WRAPPER=""
ORPHAN_PID=""
start_orphan() {
  local tool=$1 dir=$2 glog=$3 i
  rm -f "$dir/slot.1.record"
  setsid env PATH="$PATH" PI_BUILD_SLOTS=1 PI_BUILD_SLOT_DIR="$dir" \
    PI_BUILD_GATE_LOG="$glog" PI_BUILD_GATE_REAP_GRACE=$REAP_GRACE \
    HEAVY_TRACE="$HEAVY_TRACE" HEAVY_SLEEP=25 "$tool" >/dev/null 2>&1 &
  ORPHAN_WRAPPER=$!
  ORPHAN_PID=""
  for ((i = 0; i < 60; i++)); do
    ORPHAN_PID=$(sed -n 's/^pid=//p' "$dir/slot.1.record" 2>/dev/null)
    [ -n "$ORPHAN_PID" ] && break
    sleep 0.05
  done
  sleep 1.0
  kill -9 -"$ORPHAN_WRAPPER" 2>/dev/null   # SIGKILL the wrapper's whole process group
  wait "$ORPHAN_WRAPPER" 2>/dev/null || true
  sleep 0.3
}

# ── 5a. orphan dies on TERM: gate reaps, B gets the slot, never side by side ─
: >"$HEAVY_TRACE"; : >"$WORK/gate-sigkill.log"
start_orphan heavytool "$SL" "$WORK/gate-sigkill.log"
recA=$ORPHAN_PID
check "SIGKILL leaves the build alive (setsid survives the group kill)" "kill -0 $recA 2>/dev/null"
check "kernel released the flock after SIGKILL"                        "flock -n '$SL/slot.1.lock' true"
check "record survived the SIGKILL (durable pointer)"                  "[ -s '$SL/slot.1.record' ] && [ '$(sed -n 's/^pid=//p' "$SL/slot.1.record")' = '$recA' ]"
check "record of an abnormal exit is NOT marked detached"              "grep -qx 'detached=0' '$SL/slot.1.record'"

B_start=$SECONDS
HEAVY_SLEEP=1 PI_BUILD_WAIT_TIMEOUT=15 heavytool 2>/dev/null
B_rc=$?
B_elapsed=$((SECONDS - B_start))
check "B gets the slot after the orphan is reaped (rc=0)"  "[ $B_rc -eq 0 ]"
check "…and the wait is bounded by REAP_GRACE, not by WAIT_TIMEOUT" "[ $B_elapsed -lt 10 ]"
check "gate logged the TERM reap and its completion"        "grep -q 'action=reap-orphan .*signal=TERM' $WORK/gate-sigkill.log && grep -q 'action=reap-done .*signal=TERM' $WORK/gate-sigkill.log"
check "the slot was reclaimed only after the reap"          "grep -q 'action=reclaim slot=1 state=reaped' $WORK/gate-sigkill.log"
check "orphan A is dead after the reap"                     "! kill -0 $recA 2>/dev/null"
check "peak concurrency after SIGKILL stays <= PI_BUILD_SLOTS (1)" \
      "[ $(peak_concurrency $WORK/trace.sigkill) -eq 1 ]"
# the gate recorded a second, different build group after the reap
check "a new build group was recorded after the reap (not the orphan)" \
      "[ $(grep -c 'action=exec' $WORK/gate-sigkill.log) -eq 2 ] && [ $(grep 'action=exec' $WORK/gate-sigkill.log | tail -1 | sed -n 's/.*pid=\([0-9]*\).*/\1/p') != '$recA' ]"
# ordering proof: the gate may grant only after reap-done
reap_line=$(grep -n 'action=reap-done' "$WORK/gate-sigkill.log" | head -1 | cut -d: -f1)
acq_line=$(grep -n 'action=acquire' "$WORK/gate-sigkill.log" | tail -1 | cut -d: -f1)
check "reap-done precedes B's acquire in the log"           "[ -n '$reap_line' ] && [ -n '$acq_line' ] && [ $reap_line -lt $acq_line ]"

# ── 5b. orphan that ignores TERM: gate must escalate to KILL ────────────────
SL2=$WORK/slots-sigkill-stubborn
: >"$HEAVY_TRACE"; : >"$WORK/gate-stubborn.log"
start_orphan stubborn "$SL2" "$WORK/gate-stubborn.log"
recS=$ORPHAN_PID
# B must contend for THIS slot directory, not the previous test's:
export PI_BUILD_SLOT_DIR=$SL2 PI_BUILD_GATE_LOG=$WORK/gate-stubborn.log
check "stubborn orphan is alive after SIGKILL"              "kill -0 $recS 2>/dev/null"
B_start=$SECONDS
HEAVY_SLEEP=1 PI_BUILD_WAIT_TIMEOUT=20 heavytool 2>/dev/null
B_rc=$?
B_elapsed=$((SECONDS - B_start))
check "gate escalated to KILL when the orphan ignored TERM" "grep -q 'action=reap-orphan .*signal=KILL' $WORK/gate-stubborn.log"
check "gate recorded that the KILL finished the group"      "grep -q 'action=reap-done .*signal=KILL' $WORK/gate-stubborn.log"
check "stubborn orphan is dead after the KILL"              "! kill -0 $recS 2>/dev/null"
check "B still gets the slot after the KILL (rc=0)"         "[ $B_rc -eq 0 ]"
check "the whole escalation stays inside grace + margin"    "[ $B_elapsed -lt $((REAP_GRACE + 10)) ]"

# ── 5c. the brake can still reach an orphan nobody reaped ──────────────────
# (gate is not involved: proves the brake path on its own)
SL3=$WORK/slots-brake-orphan
: >"$HEAVY_TRACE"; : >"$WORK/gate-brake-orphan.log"
start_orphan heavytool "$SL3" "$WORK/gate-brake-orphan.log"
recB=$ORPHAN_PID
write_cg "$WORK/cg-sigkill" 900000 1000 880000
printf '%s\n' 1000000 >"$WORK/cg-sigkill/memory.max"
PI_MEM_BRAKE_CG=$WORK/cg-sigkill PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=1 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=2 \
PI_BUILD_SLOT_DIR=$SL3 PI_MEM_BRAKE_LOG=$WORK/brake-sigkill.log \
timeout 10 "$BRAKE" >/dev/null 2>&1
check "brake killed the orphaned build group"           "! kill -0 $recB 2>/dev/null"
check "brake logged the kill with the group id"         "grep -q 'action=kill .*pgids=$recB' $WORK/brake-sigkill.log"
check "the brake reached an orphan whose wrapper died badly" "grep -qx 'detached=0' '$SL3/slot.1.record'"

# ── 5d. a detached leftover (`npm run dev`) must NEVER be reaped ───────────
# The wrapper exits on its normal path while children it started are still in
# its process group. cleanup() stamps detached=1; a later gate must hold the
# slot and leave those processes alone (killing them would break the task that
# started them).
ORPH=$WORK/slots-detached
mkdir -p "$ORPH"
cat >"$REALBIN/leaver" <<'EOF'
#!/usr/bin/env bash
# keeps a child in our process group, then exits: the leader dies first
sleep "${HEAVY_SLEEP:-30}" &
printf '%s\n' "$!" >"$CHILD_PIDFILE"
exit 0
EOF
chmod +x "$REALBIN/leaver"
ln -sfn "$GATE" "$GATEBIN/leaver"
CHILD_PIDFILE=$WORK/orphan.child
export CHILD_PIDFILE
: >"$WORK/gate-orphan.log"; rm -f "$CHILD_PIDFILE"
PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 PI_BUILD_SLOT_DIR="$ORPH" \
  PI_BUILD_GATE_LOG=$WORK/gate-orphan.log HEAVY_SLEEP=30 leaver >/dev/null 2>&1
recO=$(sed -n 's/^pid=//p' "$ORPH"/slot.1.record 2>/dev/null)
orph_child=$(cat "$CHILD_PIDFILE" 2>/dev/null)
check "wrapper exited normally: record kept, not deleted"  "[ -n '$recO' ] && [ -s '$ORPH/slot.1.record' ]"
check "record of a normal exit is marked detached=1"       "grep -qx 'detached=1' '$ORPH/slot.1.record'"
check "leader of that group is already gone"               "! kill -0 $recO 2>/dev/null"
check "the leftover child is alive in that process group"  "[ -n '$orph_child' ] && kill -0 $orph_child 2>/dev/null"
check "gate reports the slot as detached, not reaped"      "grep -q 'action=keep-record .*detached=1' $WORK/gate-orphan.log"
: >"$WORK/gate-detached-hold.log"
PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 PI_BUILD_SLOT_DIR="$ORPH" \
  PI_BUILD_GATE_LOG=$WORK/gate-detached-hold.log PI_BUILD_GATE_REAP_GRACE=$REAP_GRACE \
  PI_BUILD_WAIT_TIMEOUT=3 HEAVY_SLEEP=0 HEAVY_TRACE=/dev/null heavytool 2>/dev/null
hold_rc=$?
check "a later build waits instead of reaping a detached leftover (rc=75)" "[ $hold_rc -eq 75 ]"
check "…and the gate says why (reason=detached)"           "grep -q 'action=slot-held .*reason=detached' $WORK/gate-detached-hold.log"
check "no reap was attempted for the detached record"      "! grep -q 'action=reap-' $WORK/gate-detached-hold.log"
check "the detached child survived the attempt"            "kill -0 $orph_child 2>/dev/null"

# ── 5e. brake still kills a group whose leader died ────────────────────────
# `kill -TERM -PGID` must reach the children even though the recorded leader is
# gone (HYP-49 MAJOR-1 point 2).
write_cg "$WORK/cg-orphan" 900000 1000 880000
printf '%s\n' 1000000 >"$WORK/cg-orphan/memory.max"
PI_MEM_BRAKE_CG=$WORK/cg-orphan PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=1 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=2 \
PI_BUILD_SLOT_DIR=$ORPH PI_MEM_BRAKE_LOG=$WORK/brake-orphan.log \
timeout 10 "$BRAKE" >/dev/null 2>&1
check "brake kills a group whose leader is dead"        "! kill -0 $orph_child 2>/dev/null"
kill -KILL "-$orph_child" 2>/dev/null
rm -f "$CHILD_PIDFILE"

# ── 6. MINOR-4: a recycled pid must never be killed ───────────────────────
# Two shapes: (a) the pid is not a group leader any more (a plain background
# child of this shell has pgid != pid), (b) the pid is a group leader but its
# starttime is not the one in the record.
REUSED=$WORK/slots-reused
mkdir -p "$REUSED"
write_cg "$WORK/cg-reused" 900000 1000 880000
printf '%s\n' 1000000 >"$WORK/cg-reused/memory.max"

sleep 30 & unrelated=$!
printf 'pid=%s\nstarttime=1\ncmd=npm\nsince=2020-01-01T00:00:00Z\n' "$unrelated" >"$REUSED/slot.1.record"
PI_MEM_BRAKE_CG=$WORK/cg-reused PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=1 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=1 \
PI_BUILD_SLOT_DIR=$REUSED PI_MEM_BRAKE_LOG=$WORK/brake-reused.log \
timeout 8 "$BRAKE" >/dev/null 2>&1
check "brake refuses a pid that is not a group leader"  "grep -q 'action=skip-reused-pid' $WORK/brake-reused.log && kill -0 $unrelated 2>/dev/null"
kill -KILL "$unrelated" 2>/dev/null
wait "$unrelated" 2>/dev/null || true

# (b) group leader, wrong starttime: the record names a process that started at
# a different time, i.e. a recycled pid wearing our old number.
setsid sleep 30 & recycled=$!
sleep 0.3
recycled_st=$(( $(starttime_of "$recycled") + 1000 ))
printf 'pid=%s\nstarttime=%s\ncmd=npm\nsince=2020-01-01T00:00:00Z\n' "$recycled" "$recycled_st" >"$REUSED/slot.1.record"
: >"$WORK/brake-reused.log"
PI_MEM_BRAKE_CG=$WORK/cg-reused PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=1 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=1 \
PI_BUILD_SLOT_DIR=$REUSED PI_MEM_BRAKE_LOG=$WORK/brake-reused.log \
timeout 8 "$BRAKE" >/dev/null 2>&1
check "brake refuses a reused pid with a mismatched starttime" \
      "grep -q 'action=skip-reused-pid' $WORK/brake-reused.log && kill -0 $recycled 2>/dev/null"

# …and the gate must not treat a recycled record as an occupied slot. Still the
# same live leader, still the wrong starttime: the record is stale, not a build.
: >"$WORK/gate-reused.log"
PATH=$GATEBIN:$REALBIN:/usr/bin:/bin PI_BUILD_SLOTS=1 PI_BUILD_SLOT_DIR="$REUSED" \
  PI_BUILD_GATE_LOG=$WORK/gate-reused.log HEAVY_SLEEP=0 HEAVY_TRACE=/dev/null \
  PI_BUILD_WAIT_TIMEOUT=3 heavytool
check "gate reclaims a slot whose record is a recycled pid" \
      "[ $? -eq 0 ] && grep -q 'action=reclaim slot=1 state=recycled' $WORK/gate-reused.log"
kill -KILL "$recycled" 2>/dev/null
wait "$recycled" 2>/dev/null || true
rm -f "$REUSED"/slot.1.record

# ── 7. MAJOR-2: brake fires on working set, not on reclaimable page cache ──
FAKECG=$WORK/cg
mkdir -p "$FAKECG" "$WORK/slots3"
printf '%s\n' 1000000 >"$FAKECG/memory.max"          # 1 MB "limit"

# (a) cache-heavy, anon-tiny: memory.current is 90% of the limit but 88% of it
# is reclaimable page cache, so the working set is 2%. A build must survive —
# this is the pod state QA measured (current 40%, anon 3%) pushed to 90%.
write_cg "$FAKECG" 900000 880000 20000
setsid sleep 60 & BUILD_PID=$!
printf 'pid=%s\nstarttime=%s\ncmd=npm\nsince=now\n' "$BUILD_PID" "$(starttime_of "$BUILD_PID")" >"$WORK/slots3/slot.1.record"
setsid sleep 60 & AGENT_PID=$!
: >"$WORK/brake.log"
PI_MEM_BRAKE_CG=$FAKECG PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=2 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=2 \
PI_BUILD_SLOT_DIR=$WORK/slots3 PI_MEM_BRAKE_LOG=$WORK/brake.log \
timeout 8 "$BRAKE" >/dev/null 2>&1
check "cache-heavy cgroup (working set 2%) does NOT kill the build"  "! grep -q 'action=kill' $WORK/brake.log && kill -0 $BUILD_PID 2>/dev/null"
check "…and the agent session is untouched"                          "kill -0 $AGENT_PID 2>/dev/null"

# (b) same memory.current, anon high: nothing reclaimable, so it must kill.
write_cg "$FAKECG" 900000 20000 880000
: >"$WORK/brake.log"
PI_MEM_BRAKE_CG=$FAKECG PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=2 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=2 \
PI_BUILD_SLOT_DIR=$WORK/slots3 PI_MEM_BRAKE_LOG=$WORK/brake.log \
timeout 10 "$BRAKE" >/dev/null 2>&1
check "anon-heavy cgroup (working set 88%) DOES kill the build"      "grep -q 'action=kill .*victims=1' $WORK/brake.log"
check "…and that kill hit the build group, not the agent"            "! kill -0 $BUILD_PID 2>/dev/null && kill -0 $AGENT_PID 2>/dev/null"
check "brake log names the metric and both memory readings" \
      "grep -q 'metric=working_set' $WORK/brake.log && grep -q 'current=900000' $WORK/brake.log && grep -q 'inactive_file=20000' $WORK/brake.log && grep -q 'working_set=880000' $WORK/brake.log && grep -q 'pct=88' $WORK/brake.log"
kill -KILL "$AGENT_PID" 2>/dev/null
wait "$AGENT_PID" 2>/dev/null || true

# (c) PI_MEM_BRAKE_METRIC=anon opts into anonymous memory as the metric
write_cg "$FAKECG" 900000 880000 20000
setsid sleep 60 & BUILD_PID=$!
printf 'pid=%s\nstarttime=%s\ncmd=npm\nsince=now\n' "$BUILD_PID" "$(starttime_of "$BUILD_PID")" >"$WORK/slots3/slot.1.record"
: >"$WORK/brake.log"
PI_MEM_BRAKE_CG=$FAKECG PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_METRIC=anon \
PI_MEM_BRAKE_INTERVAL=1 PI_MEM_BRAKE_HOLD_SECS=2 PI_MEM_BRAKE_COOLDOWN=1 \
PI_MEM_BRAKE_TERM_GRACE=2 PI_BUILD_SLOT_DIR=$WORK/slots3 PI_MEM_BRAKE_LOG=$WORK/brake.log \
timeout 8 "$BRAKE" >/dev/null 2>&1
check "metric=anon stays quiet when anon is small"                   "! grep -q 'action=kill' $WORK/brake.log && kill -0 $BUILD_PID 2>/dev/null"
check "metric=anon is logged as the active metric"                   "grep -q 'metric=anon' $WORK/brake.log"
kill -KILL "$BUILD_PID" 2>/dev/null
wait "$BUILD_PID" 2>/dev/null || true
rm -f "$WORK/slots3"/slot.1.record

# below threshold -> no kill
write_cg "$FAKECG" 500000 10000 480000
setsid sleep 30 & BUILD_PID=$!
printf 'pid=%s\nstarttime=%s\ncmd=npm\nsince=now\n' "$BUILD_PID" "$(starttime_of "$BUILD_PID")" >"$WORK/slots3/slot.1.record"
: >"$WORK/brake.log"
PI_MEM_BRAKE_CG=$FAKECG PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=2 PI_BUILD_SLOT_DIR=$WORK/slots3 PI_MEM_BRAKE_LOG=$WORK/brake.log \
timeout 6 "$BRAKE" >/dev/null 2>&1
check "brake stays quiet below the threshold"          "! grep -q 'action=kill' $WORK/brake.log"
check "low-pressure build survives"                    "kill -0 $BUILD_PID 2>/dev/null"
kill -KILL "$BUILD_PID" 2>/dev/null
wait "$BUILD_PID" 2>/dev/null || true

# cgroup without a numeric memory.max (e.g. host cgroup v1) -> disabled, no crash
EMPTYCG=$WORK/cg-empty; mkdir -p "$EMPTYCG"; printf 'max\n' >"$EMPTYCG/memory.max"
PI_MEM_BRAKE_CG=$EMPTYCG PI_MEM_BRAKE_LOG=$WORK/brake2.log timeout 5 "$BRAKE" >/dev/null 2>&1
check "brake disables itself when memory.max is 'max'" "[ $? -eq 0 ] && grep -q 'action=disabled' $WORK/brake2.log"
# a cgroup with no memory.stat (old metric only) -> current is used as a last
# resort, but that is logged so nobody mistakes it for the working set
write_cg "$WORK/cg-nostat" 900000 0 880000
rm -f "$WORK/cg-nostat/memory.stat"
printf '%s\n' 1000000 >"$WORK/cg-nostat/memory.max"
: >"$WORK/brake-nostat.log"
PI_MEM_BRAKE_CG=$WORK/cg-nostat PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=1 PI_MEM_BRAKE_COOLDOWN=1 PI_BUILD_SLOT_DIR=$WORK/slots3 \
PI_MEM_BRAKE_LOG=$WORK/brake-nostat.log timeout 4 "$BRAKE" >/dev/null 2>&1
check "brake warns when memory.stat is unreadable"     "grep -q 'action=degraded reason=no-memory-stat' $WORK/brake-nostat.log && grep -q 'using=current' $WORK/brake-nostat.log"
check "degraded metric still reports the raw reading"  "grep -q 'action=pressure-no-build metric=current' $WORK/brake-nostat.log && grep -q 'inactive_file=0' $WORK/brake-nostat.log"

# ── 8. verify-runner output must be clean numbers (MINOR-2) ────────────────
# Empty logs are the case that produced "0\n0": grep -c prints 0 and exits 1.
mkdir -p "$WORK/vr/slots" "$WORK/vr/cg"
: >"$WORK/vr/gate.log"
write_cg "$WORK/vr/cg" 400000 300000 100000
printf '%s\n' 1000000 >"$WORK/vr/cg/memory.max"
printf 'oom_kill 0\noom_group_kill 0\n' >"$WORK/vr/cg/memory.events"
printf 'usage_usec 1000\nthrottled_usec 10\n' >"$WORK/vr/cg/cpu.stat"
: >"$WORK/vr/brake.log"
: >"$WORK/vr/daemon.log"
# The Dockerfile installs this script as /usr/local/lib/pi-runner/verify-runner
# (no .sh suffix), so resolving only "$HERE/verify-runner.sh" silently failed
# inside the image: sh printed "cannot open ..." and the greps below failed.
# Resolve whichever name exists, and fail loudly if neither does.
VERIFY_RUNNER=$HERE/verify-runner.sh
[ -f "$VERIFY_RUNNER" ] || VERIFY_RUNNER=$HERE/verify-runner
[ -f "$VERIFY_RUNNER" ] || { echo "FAIL test harness: verify-runner not found next to $HERE" >&2; exit 1; }
vr_out=$(CG=$WORK/vr/cg PI_BUILD_SLOT_DIR=$WORK/vr/slots PI_BUILD_GATE_LOG=$WORK/vr/gate.log \
         PI_MEM_BRAKE_LOG=$WORK/vr/brake.log DAEMON_LOG=$WORK/vr/daemon.log \
         VERIFY_SAMPLES=1 sh "$VERIFY_RUNNER" 2>&1)
check "verify-runner output has no shell errors"       "! printf '%s' \"\$vr_out\" | grep -qiE 'illegal number|cannot open|not found|No such file'"
check "verify-runner prints gate counters as single tokens" "printf '%s' \"\$vr_out\" | grep -q 'acquires=0 timeouts=0 slot_held=0 reaped=0'"
check "verify-runner prints the working-set metric"     "printf '%s' \"\$vr_out\" | grep -q 'working_set:'"
check "verify-runner no longer fails on memory.peak"    "! printf '%s' \"\$vr_out\" | grep -q 'FAIL  peak-memory'"
check "verify-runner reports the legacy pidfile count as 0" "printf '%s' \"\$vr_out\" | grep -q 'legacy_pidfiles=0'"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
