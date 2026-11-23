#!/usr/bin/env bash
# Tests for runners/pi/build-gate and runners/pi/memory-brake.
#
# These run unprivileged (uid 1000) on any Linux host with bash + flock; no
# container, no Kubernetes, no cluster. They assert behaviour, not "it ran":
# peak observed concurrency, pass-through paths, timeout exit code, exit-code
# propagation, and that memory-brake kills only build process groups.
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

: # ── 2. pass-through paths must not serialise anything ──────────────────────
: >"$WORK/gate.log"
: >"$WORK/gate.log"
run_slots 0 3
check "PI_BUILD_SLOTS=0 disables the gate (peak 3)"    "[ $(peak_concurrency $WORK/trace.0.3) -eq 3 ]"
check "disabled gate logs no acquire"                  "! grep -q 'action=acquire' $WORK/gate.log"
: >"$WORK/gate.log"

: >"$WORK/trace.nested"
export HEAVY_TRACE=$WORK/trace.nested PATH=$GATEBIN:$REALBIN:/usr/bin:/bin \
       PI_BUILD_SLOT_DIR=$WORK/slots PI_BUILD_GATE_LOG=$WORK/gate.log HEAVY_SLEEP=0
PI_BUILD_GATE_HELD=1 heavytool
check "PI_BUILD_GATE_HELD=1 re-enters without a slot" "[ $(grep -c enter $WORK/trace.nested) -eq 1 ]"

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
       PI_BUILD_SLOT_DIR=$WORK/slots-leak PI_BUILD_GATE_LOG=$WORK/gate.log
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
pidf=$(ls "$WORK/slots-pgid"/slot.*.pid 2>/dev/null | head -n1)
rec=$(tr -dc '0-9' <"$pidf" 2>/dev/null)
pgid=$(awk '{print $5}' "/proc/$rec/stat" 2>/dev/null)
check "gate records the build's process-group leader" "[ -n '$rec' ] && [ '$rec' = '$pgid' ]"
wait "$gate_bg" 2>/dev/null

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

# ── 5. memory-brake: fires on the threshold, kills only the build group ────
FAKECG=$WORK/cg
mkdir -p "$FAKECG" "$WORK/slots3"
printf '%s\n' 1000000      >"$FAKECG/memory.max"      # 1 MB "limit"
printf '%s\n' 900000       >"$FAKECG/memory.current"  # 90% -> above 85%
setsid sleep 60 &                                   # stand-in for a heavy build
BUILD_PID=$!
printf '%s\n' "$BUILD_PID" >"$WORK/slots3/slot.1.pid"
setsid sleep 60 &                                   # stand-in for an agent session
AGENT_PID=$!

PI_MEM_BRAKE_CG=$FAKECG PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=2 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=2 \
PI_BUILD_SLOT_DIR=$WORK/slots3 PI_MEM_BRAKE_LOG=$WORK/brake.log \
timeout 12 "$BRAKE" >/dev/null 2>&1
brake_rc=$?

check "brake fired and logged a kill"                  "grep -q 'action=kill .*victims=1' $WORK/brake.log"
check "brake killed the build process group"           "! kill -0 $BUILD_PID 2>/dev/null"
check "brake left the non-build process group alive"   "kill -0 $AGENT_PID 2>/dev/null"
kill -KILL $AGENT_PID 2>/dev/null

# stale pid file whose PID is not a group leader any more -> must not be killed
printf '%s\n' 900000 >"$FAKECG/memory.current"
: >"$WORK/brake.log"
sleep 30 & unrelated=$!
# a plain background child inherits the shell's pgid, so pgid != pid: exactly
# the stale-pid-file case where killing -PID would hit someone else
echo "$unrelated" >"$WORK/slots3/slot.1.pid"
PI_MEM_BRAKE_CG=$FAKECG PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=2 PI_MEM_BRAKE_COOLDOWN=1 PI_MEM_BRAKE_TERM_GRACE=1 \
PI_BUILD_SLOT_DIR=$WORK/slots3 PI_MEM_BRAKE_LOG=$WORK/brake.log \
timeout 8 "$BRAKE" >/dev/null 2>&1
check "brake refuses a pid that is not a group leader (PID-reuse guard)" \
      "grep -q 'action=skip-reused-pid' $WORK/brake.log && kill -0 $unrelated 2>/dev/null"
kill -KILL $unrelated 2>/dev/null

# below threshold -> no kill
printf '%s\n' 500000 >"$FAKECG/memory.current"
setsid sleep 30 & BUILD_PID=$!
printf '%s\n' "$BUILD_PID" >"$WORK/slots3/slot.1.pid"
: >"$WORK/brake.log"
PI_MEM_BRAKE_CG=$FAKECG PI_MEM_BRAKE_PCT=85 PI_MEM_BRAKE_INTERVAL=1 \
PI_MEM_BRAKE_HOLD_SECS=2 PI_BUILD_SLOT_DIR=$WORK/slots3 PI_MEM_BRAKE_LOG=$WORK/brake.log \
timeout 6 "$BRAKE" >/dev/null 2>&1
check "brake stays quiet below the threshold"          "! grep -q 'action=kill' $WORK/brake.log"
check "low-pressure build survives"                    "kill -0 $BUILD_PID 2>/dev/null"
kill -KILL $BUILD_PID 2>/dev/null

# cgroup without a numeric memory.max (e.g. host cgroup v1) -> disabled, no crash
EMPTYCG=$WORK/cg-empty; mkdir -p "$EMPTYCG"; printf 'max\n' >"$EMPTYCG/memory.max"
PI_MEM_BRAKE_CG=$EMPTYCG PI_MEM_BRAKE_LOG=$WORK/brake2.log timeout 5 "$BRAKE" >/dev/null 2>&1
check "brake disables itself when memory.max is 'max'" "[ $? -eq 0 ] && grep -q 'action=disabled' $WORK/brake2.log"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
