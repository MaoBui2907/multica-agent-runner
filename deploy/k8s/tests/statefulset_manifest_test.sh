#!/usr/bin/env bash
# Static contract for the production workload shape (HYP-320).
#
# The bug this guards against cannot be seen in a healthy pod: a ConfigMap file
# mount inside `$HOME/.pi/agent` makes the kubelet create that directory as
# root:root 0755, and pi (uid 1000) then dies with
#   EACCES: permission denied, mkdir '/home/agent/.pi/agent/trust.json.lock'
# on exactly the ordinal whose PVC did not already have a writable `.pi/agent`
# (HYP-319). So the assertions below are about manifest SHAPE:
#   * nothing is mounted inside `$HOME/.pi/agent`;
#   * `pi-models` lives at the neutral `/run/pi-models` and is copied in by
#     entrypoint.sh, which runs as uid 1000;
#   * uid/gid 1000 everywhere, no root initContainer;
#   * the 3-pod / one-PVC / three-subPath shape of production is in git at all;
#   * manifest and entrypoint agree on the path (otherwise each is green alone
#     and the pod still breaks).
#
# Text-only: no cluster, no network, no yq. Like the other manifest test, the
# LAST steps sabotage copies of the file in the ways that caused the incident and
# require the test to go red on them — a text grep that cannot be made to fail
# proves nothing.
#
# Usage:
#   bash deploy/k8s/tests/statefulset_manifest_test.sh                 # full + mutation
#   bash deploy/k8s/tests/statefulset_manifest_test.sh --manifest F    # one file, no mutation
#   bash deploy/k8s/tests/statefulset_manifest_test.sh --no-kubeconform
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
MANIFEST="$REPO_ROOT/deploy/k8s/pi-runner-statefulset.yaml"
ENTRYPOINT="${ENTRYPOINT:-$REPO_ROOT/runners/pi/entrypoint.sh}"
README="$REPO_ROOT/deploy/k8s/README.md"
MUTATE=1
KUBECONFORM_CHECK=1

while [ $# -gt 0 ]; do
  case "$1" in
    --manifest) MANIFEST=${2:?--manifest needs a path}; MUTATE=0; shift 2 ;;
    --no-mutation) MUTATE=0; shift ;;
    --no-kubeconform) KUBECONFORM_CHECK=0; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

FAILS=0
PASSES=0
ok()  { printf 'PASS  %s\n' "$*"; PASSES=$((PASSES + 1)); }
bad() { printf 'FAIL  %s\n' "$*" >&2; FAILS=$((FAILS + 1)); }

[ -f "$MANIFEST" ] || { echo "FAIL: không thấy $MANIFEST" >&2; echo "STATEFULSET-MANIFEST: FAIL" >&2; exit 1; }
REL=${MANIFEST#"$REPO_ROOT"/}

# ── helpers ────────────────────────────────────────────────────────────────
# doc <kind>: in ra document YAML có `kind: <kind>`. File này nhiều document
# (Namespace, Service, StatefulSet) nên không được grep cả file: một dòng
# `runAsUser: 1000` ở doc khác sẽ làm assertion xanh-giả.
doc() {
  awk -v want="$1" '
    function flush() {
      if (buf ~ ("(^|\n)kind:[[:space:]]*" want "[[:space:]]*(\n|$)")) printf "%s", buf
      buf = ""
    }
    /^---[[:space:]]*$/ { flush(); next }
    { buf = buf $0 "\n" }
    END { flush() }
  ' "$MANIFEST"
}

# has_s <mô tả> <regex> <chuỗi>
# HYP-335: here-string, KHÔNG `printf | grep -q`. Dưới `set -o pipefail`, `grep -q`
# thoát ngay khi khớp ⇒ printf nhận SIGPIPE (141) ⇒ cả pipeline non-zero dù grep
# đã khớp. Đo được 6/3000 lượt trên payload 7 KB của file này (và 13/120 lượt
# chạy song song trước khi sửa), assert fail rải rác chứ không cố định.
has_s() {
  if grep -qE -- "$2" <<<"$3"; then ok "$1"
  else bad "$1 (không khớp /$2/)"; fi
}
# lacks_s <mô tả> <regex> <chuỗi>
# HYP-335: ở đây SIGPIPE gây hậu quả NẶNG HƠN false-FAIL — pipeline non-zero làm
# `lacks_s` coi như "không khớp" và cho PASS một vi phạm THẬT (false-GREEN, đo
# 4/1000 trên mutant HYP-319). Vì vậy here-string ở đây là yêu cầu contract,
# không phải làm cho đẹp.
lacks_s() {
  if grep -qE -- "$2" <<<"$3"; then
    bad "$1 (khớp /$2/: $(grep -nE -- "$2" <<<"$3" | head -3 | tr '\n' ' '))"
  else ok "$1"; fi
}

STS=$(doc StatefulSet)
SVC=$(doc Service)
[ -n "$STS" ] || { echo "FAIL: không có document kind: StatefulSet trong $REL" >&2; echo "STATEFULSET-MANIFEST: FAIL" >&2; exit 1; }

# ── 1. Hình dạng production: StatefulSet 3 ordinal + PVC + 3 subPath ───────
has_s "có StatefulSet"                     '^kind:[[:space:]]*StatefulSet[[:space:]]*$'            "$STS"
has_s "tên multica-agent (pod multica-agent-0/1/2)" '^[[:space:]]*name:[[:space:]]*multica-agent[[:space:]]*$' "$STS"
has_s "replicas: 3"                        '^[[:space:]]*replicas:[[:space:]]*3[[:space:]]*$'       "$STS"
has_s "podManagementPolicy: Parallel"      '^[[:space:]]*podManagementPolicy:[[:space:]]*Parallel[[:space:]]*$' "$STS"
has_s "serviceName trỏ headless Service"   '^[[:space:]]*serviceName:[[:space:]]*multica-agent[[:space:]]*$' "$STS"
has_s "Service headless (clusterIP: None)" '^[[:space:]]*clusterIP:[[:space:]]*None[[:space:]]*$'    "$SVC"
has_s "có volumeClaimTemplates"            '^[[:space:]]*volumeClaimTemplates:[[:space:]]*$'        "$STS"
has_s "claim template tên data"            '^[[:space:]]*name:[[:space:]]*data[[:space:]]*$'        "$STS"
has_s "volume mount dùng claim template (claimName: data)" '^[[:space:]]*claimName:[[:space:]]*data[[:space:]]*$' "$STS"
has_s "storageClass Longhorn"              '^[[:space:]]*storageClassName:[[:space:]]*longhorn[[:space:]]*$' "$STS"

claims=$(printf '%s\n' "$STS" | grep -cE '^[[:space:]]*volumeClaimTemplates:[[:space:]]*$' || true)
# 1 template + 3 subPath = hình dạng production. Nhiều template nghĩa là 3 PVC
# riêng: cũng chạy được, nhưng KHÔNG phải thứ đang chạy, và test này phải phản
# ánh đúng cluster chứ không phải một biến thể cũng hợp lệ.
if [ "$claims" = "1" ]; then
  ok "đúng 1 volumeClaimTemplates (3 pod × PVC riêng theo ordinal, cùng một shape)"
else
  bad "có $claims volumeClaimTemplates, cần đúng 1"
fi

for sp in pi multica workspaces; do
  has_s "subPath '$sp' được mount" "^[[:space:]]*subPath:[[:space:]]*$sp[[:space:]]*\$" "$STS"
done
for mp in /home/agent/.pi /home/agent/.multica /home/agent/workspaces; do
  has_s "mountPath $mp" "^[[:space:]]*mountPath:[[:space:]]*${mp//./\\.}[[:space:]]*\$" "$STS"
done
sp_count=$(printf '%s\n' "$STS" | grep -cE '^[[:space:]]*subPath:[[:space:]]*[^[:space:]]+[[:space:]]*$' || true)
if [ "$sp_count" = "3" ]; then
  ok "đúng 3 subPath mount (không thừa mount lạ nào)"
else
  bad "có $sp_count subPath mount, cần đúng 3 (pi/multica/workspaces)"
fi

# ── 2. Nguyên nhân gốc: KHÔNG có gì mount vào $HOME/.pi/agent ─────────────
# Đây là assertion quan trọng nhất. Mount một file ConfigMap (hoặc bất cứ volume
# nào) vào $HOME/.pi/agent làm kubelet tự tạo thư mục cha bằng root ⇒ đúng lỗi
# HYP-319. `lacks` cho cả path và cả dạng có subPath trỏ vào 'agent'.
lacks_s "không mount gì vào \$HOME/.pi/agent (kubelet sẽ tạo nó bằng root)" \
  '^[[:space:]]*mountPath:[[:space:]]*/home/agent/\.pi/agent(/[^[:space:]]*)?[[:space:]]*$' "$STS"

# Bất kỳ mountPath nào TRONG $HOME/.pi (trừ chính /home/agent/.pi) đều là cùng
# một lỗi: kubelet phải tạo thư mục con bên trong volume bằng root.
if grep -qE '^[[:space:]]*mountPath:[[:space:]]*/home/agent/\.pi/[^[:space:]]+[[:space:]]*$' <<<"$STS"; then
  bad "có mountPath nằm TRONG \$HOME/.pi: $(grep -E '^[[:space:]]*mountPath:[[:space:]]*/home/agent/\.pi/' <<<"$STS" | tr '\n' ' ')"
else
  ok "không có mountPath nào nằm trong \$HOME/.pi (chỉ có chính .pi, là subPath)"
fi

# pi-models: đúng một mount, ở /run/pi-models, readOnly, từ ConfigMap.
has_s "pi-models mount tại /run/pi-models" '^[[:space:]]*mountPath:[[:space:]]*/run/pi-models[[:space:]]*$' "$STS"
has_s "volume pi-models là configMap"      '^[[:space:]]*configMap:[[:space:]]*$'                "$STS"
has_s "configMap name: pi-models"          '^[[:space:]]*name:[[:space:]]*pi-models[[:space:]]*$' "$STS"
has_s "pi-models optional (thiếu vẫn start)" '^[[:space:]]*optional:[[:space:]]*true[[:space:]]*$' "$STS"
# readOnly trên đúng mount của pi-models (không phải readOnly của mount khác):
pi_models_block=$(printf '%s\n' "$STS" | awk '
  /^[[:space:]]*-[[:space:]]*name:[[:space:]]*pi-models[[:space:]]*$/ { inb=1; print; next }
  inb && /^[[:space:]]*-[[:space:]]*name:/ { inb=0 }
  inb { print }
')
if grep -qE '^[[:space:]]*readOnly:[[:space:]]*true[[:space:]]*$' <<<"$pi_models_block"; then
  ok "mount pi-models là readOnly"
else
  bad "mount pi-models không readOnly (ConfigMap phải readOnly: nó là nguồn, không phải nơi ghi)"
fi

# ── 3. uid/gid 1000, không cần quyền, không initContainer ─────────────────
has_s "runAsNonRoot: true"                 '^[[:space:]]*runAsNonRoot:[[:space:]]*true[[:space:]]*$'  "$STS"
has_s "runAsUser: 1000"                    '^[[:space:]]*runAsUser:[[:space:]]*1000[[:space:]]*$'     "$STS"
has_s "runAsGroup: 1000"                   '^[[:space:]]*runAsGroup:[[:space:]]*1000[[:space:]]*$'    "$STS"
has_s "fsGroup: 1000"                      '^[[:space:]]*fsGroup:[[:space:]]*1000[[:space:]]*$'       "$STS"
has_s "fsGroupChangePolicy OnRootMismatch" '^[[:space:]]*fsGroupChangePolicy:[[:space:]]*OnRootMismatch[[:space:]]*$' "$STS"
lacks_s "không có initContainer (root init + runAsNonRoot là mâu thuẫn)" \
  '^[[:space:]]*initContainers?[[:space:]]*:' "$STS"
lacks_s "không có privileged: true"        '^[[:space:]]*privileged:[[:space:]]*true[[:space:]]*$'  "$STS"
lacks_s "không dùng hostPath"              '^[[:space:]]*hostPath:[[:space:]]*$'                      "$STS"
has_s "allowPrivilegeEscalation: false"    '^[[:space:]]*allowPrivilegeEscalation:[[:space:]]*false[[:space:]]*$' "$STS"
has_s "drop ALL capabilities"              '^[[:space:]]*drop:[[:space:]]*\["ALL"\][[:space:]]*$'     "$STS"

# ── 4. Manifest ↔ entrypoint phải khớp, nếu không fix là vô nghĩa ─────────
[ -f "$ENTRYPOINT" ] || { bad "không thấy ${ENTRYPOINT#"$REPO_ROOT"/}"; }
if [ -f "$ENTRYPOINT" ]; then
  ENTRY_REL=${ENTRYPOINT#"$REPO_ROOT"/}
  if grep -qE '^PI_MODELS_DIR="\$\{PI_MODELS_DIR:-/run/pi-models\}"$' "$ENTRYPOINT"; then
    ok "entrypoint default PI_MODELS_DIR=/run/pi-models ⇒ khớp mountPath của manifest"
  else
    bad "entrypoint không còn default PI_MODELS_DIR=/run/pi-models (manifest mount /run/pi-models sẽ không được dùng)"
  fi
  if grep -qE '^PI_AGENT_DIR="\$HOME/\.pi/agent"$' "$ENTRYPOINT"; then
    ok "$ENTRY_REL: PI_AGENT_DIR=\$HOME/.pi/agent"
  else
    bad "$ENTRY_REL: không còn PI_AGENT_DIR=\$HOME/.pi/agent"
  fi
  # entrypoint phải (a) TẠO thư mục, (b) chứng minh GHI ĐƯỢC bằng mkdir thử.
  if grep -qE '^require_writable_dir "\$PI_AGENT_DIR" ' "$ENTRYPOINT"; then
    ok "entrypoint tự tạo + preflight \$HOME/.pi/agent (bằng uid hiện tại)"
  else
    bad "entrypoint không tạo/preflight \$HOME/.pi/agent"
  fi
  if grep -qE 'mkdir -p "\$d"' "$ENTRYPOINT" && grep -qE 'mkdir "\$probe"' "$ENTRYPOINT" \
     && grep -qE '\.write-probe' "$ENTRYPOINT"; then
    ok "entrypoint có write-probe thật (mkdir thử), không dựa vào test -w"
  else
    bad "entrypoint thiếu write-probe (mkdir thử) cho các thư mục dưới \$HOME"
  fi
  # Vì sao phải assert TĨNH: case động (entrypoint_test case10/12b) dùng thư mục
  # 0555 thuộc chính user chạy test, nên `test -w` cũng trả false — đổi
  # `mkdir "$probe"` thành `test -w "$d"` vẫn PASS hết case động. Chỉ có phép
  # thử tĩnh dưới đây giết được mutation đó (đề bài §3 cấm `test -w` vì nó chỉ
  # tin mode bits, bỏ qua read-only mount/ACL/quyền suy ra từ group).
  probe_fn=$(awk '/^require_writable_dir\(\)/,/^}/' "$ENTRYPOINT")
  # Bỏ comment trước khi so khớp: comment của hàm có nhắc `test -w` để giải thích
  # vì sao KHÔNG dùng nó — lấy nguyên văn sẽ tự tố cáo chính nó.
  probe_code=$(printf '%s\n' "$probe_fn" | sed 's/#.*//')
  if [ -z "$probe_fn" ]; then
    bad "không tách được hàm require_writable_dir() trong $ENTRY_REL"
  elif grep -qE '(^|[^[:alnum:]_])test[[:space:]]+-w' <<<"$probe_code"; then
    bad "require_writable_dir dùng 'test -w' — không chứng minh ghi được (bỏ qua ACL/read-only mount)"
  else
    ok "require_writable_dir KHÔNG dùng 'test -w' (chỉ mkdir thật mới chứng minh được)"
  fi
  if grep -qE 'mkdir[[:space:]]+"\$probe"' <<<"$probe_code"; then
    ok "require_writable_dir probe bằng mkdir thật trên \$probe"
  else
    bad "require_writable_dir không còn 'mkdir \"\$probe\"' — mất phép thử ghi thật"
  fi
  # Rác `.write-probe.<pid>` từ lần chạy trước bị kill: mkdir fail vì tên đã tồn
  # tại KHÔNG phải lỗi quyền ⇒ phải có nhánh thử tên khác, không được die ngay.
  if grep -qE '\[ -d "\$probe" \]' <<<"$probe_code"; then
    ok "require_writable_dir phân biệt rác .write-probe (tên đã tồn tại) với lỗi quyền"
  else
    bad "require_writable_dir die ngay khi mkdir \"\$probe\" fail — FATAL oan nếu còn rác cùng PID"
  fi
  if grep -qE 'rmdir "\$probe"' <<<"$probe_code"; then
    ok "require_writable_dir dọn rác .write-probe (rmdir) thay vì bỏ mặc nó tích lại"
  else
    bad "require_writable_dir không dọn rác .write-probe — mỗi lần restart lại thêm một thư mục"
  fi
  if grep -qE 'không ghi được bởi uid' "$ENTRYPOINT" && grep -qE 'owner=' "$ENTRYPOINT"; then
    ok "entrypoint fail-fast nêu path + uid + owner/mode"
  else
    bad "entrypoint không có thông điệp fail-fast kèm chẩn đoán"
  fi
fi

# ── 5. Deployment tham chiếu cũng không được tái tạo lỗi này ───────────────
# pi-runner.yaml là workload 1 replica; người dựng tay một runner thường copy nó.
# Nó không được hướng dẫn (bằng ví dụ) mount vào $HOME/.pi/agent.
DEPLOY_MANIFEST="$REPO_ROOT/deploy/k8s/pi-runner.yaml"
if [ -f "$DEPLOY_MANIFEST" ]; then
  lacks_s "pi-runner.yaml không mount gì vào \$HOME/.pi/agent" \
    '^[[:space:]]*mountPath:[[:space:]]*/home/agent/\.pi/agent(/[^[:space:]]*)?[[:space:]]*$' \
    "$(cat "$DEPLOY_MANIFEST")"
else
  bad "không thấy ${DEPLOY_MANIFEST#"$REPO_ROOT"/}"
fi

# ── 6. README: runbook mà user thực sự dùng ───────────────────────────────
if [ -f "$README" ]; then
  README_REL=${README#"$REPO_ROOT"/}
  readme_cmds=$(mktemp "${TMPDIR:-/tmp}/sts-readme-cmds.XXXXXX")
  trap 'rm -f "$readme_cmds"' EXIT
  awk '/^[[:space:]]*```/ { infence = !infence; next } infence' "$README" > "$readme_cmds"

  for probe in 'trust.json.lock' 'stat -c' 'findmnt' 'rollout undo statefulset/multica-agent' 'pi-runner-statefulset.yaml'; do
    if grep -qF -- "$probe" "$README"; then
      ok "$README_REL nhắc '$probe'"
    else
      bad "$README_REL thiếu '$probe' (runbook chưa đủ để user tự xử lý)"
    fi
  done
  # Lệnh chẩn đoán phải nằm trong fenced block (copy/paste được), không chỉ văn xuôi.
  for probe in 'stat -c' 'findmnt'; do
    if grep -qF -- "$probe" "$readme_cmds"; then
      ok "$README_REL: lệnh chẩn đoán '$probe' nằm trong block copy-paste được"
    else
      bad "$README_REL: '$probe' chỉ có ở văn xuôi, không ở fenced block"
    fi
  done
  # Không được in giá trị secret (cùng luật với infisical_manifest_test.sh).
  if grep -qE '(^|[^a-zA-Z])echo[[:space:]]+"?\$' "$readme_cmds" || grep -qE '\.data([^.]|$)' "$readme_cmds"; then
    bad "$README_REL có lệnh echo biến hoặc in .data của Secret"
  else
    ok "$README_REL không echo biến, không in .data của Secret"
  fi
  # Runbook "fix the pod once" phải chạy được ở CẢ HAI biến thể (HYP-321/B1).
  # `mkdir -p $HOME/.pi/agent` exit 0 trên thư mục đã tồn tại nhưng không ghi được
  # ⇒ đó là ngõ cụt đã bị bắt: không được có nó như một BƯỚC SỬA trong fenced block.
  if grep -qE 'mkdir[[:space:]]+-p[[:space:]]+"?\$HOME/\.pi/agent' "$readme_cmds"; then
    bad "$README_REL: fenced block còn 'mkdir -p \$HOME/.pi/agent' — no-op trên thư mục không ghi được (ngõ cụt biến thể A)"
  else
    ok "$README_REL: không dùng 'mkdir -p \$HOME/.pi/agent' như bước sửa (no-op trên thư mục không ghi được)"
  fi
  # Bước kiểm lại phải là mkdir THẬT (cùng phép thử với entrypoint), không `test -w`.
  if grep -qE 'write-check|mkdir[[:space:]]+"?\$p"' "$readme_cmds"; then
    ok "$README_REL: có bước kiểm lại ghi được bằng mkdir thật trước khi coi là xong"
  else
    bad "$README_REL: thiếu bước kiểm lại ghi được (mkdir thật) sau khi sửa quyền"
  fi
else
  bad "không thấy ${README#"$REPO_ROOT"/}"
fi

# ── 7. kubeconform (tuỳ chọn) ─────────────────────────────────────────────
if [ "$KUBECONFORM_CHECK" = "1" ]; then
  if command -v kubeconform >/dev/null 2>&1; then
    kc_out=$(kubeconform -strict -summary "$MANIFEST" 2>&1) && kc_rc=0 || kc_rc=$?
    if [ "$kc_rc" = "0" ] && grep -q 'Invalid: 0' <<<"$kc_out"; then
      ok "kubeconform -strict: $(grep -oE 'Valid: [0-9]+, Invalid: [0-9]+.*' <<<"$kc_out")"
    else
      bad "kubeconform -strict thất bại (rc=$kc_rc): $(tail -3 <<<"$kc_out" | tr '\n' ' ')"
    fi
  else
    echo "SKIP  kubeconform không có trên PATH — bỏ qua kiểm schema"
  fi
fi

# ── 8. Mutation check: đúng thứ đã gây sự cố phải làm test ĐỎ ─────────────
# Mỗi mutation là một cách quay lại trạng thái đã làm chết pod HYP-319 (hoặc vô
# hiệu hoá uid 1000). Không có bước này thì assertions ở trên chỉ là grep.
run_mutation() { # run_mutation <mô tả> <file-đã-sửa>
  local desc=$1 broken=$2
  if cmp -s "$MANIFEST" "$broken"; then
    bad "mutation '$desc': không sửa được bản copy (pattern không khớp) — phép thử không chứng minh gì"
  elif bash "${BASH_SOURCE[0]}" --manifest "$broken" --no-kubeconform >/dev/null 2>&1; then
    bad "mutation '$desc': bản copy đã hỏng mà test vẫn PASS — assertion xanh-giả"
  else
    ok "mutation '$desc' ⇒ FAIL, khôi phục ⇒ PASS"
  fi
}

if [ "$MUTATE" = "1" ]; then
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/sts-manifest.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT

  # (a) Mount lại ConfigMap vào $HOME/.pi/agent — đúng biến thể (A) của HYP-319.
  broken="$tmp/configmap-in-pi-agent.yaml"
  sed 's|^\([[:space:]]*\)mountPath: /run/pi-models$|\1mountPath: /home/agent/.pi/agent|' \
    "$MANIFEST" > "$broken"
  run_mutation "mount ConfigMap vào \$HOME/.pi/agent (biến thể A)" "$broken"

  # (b) Mất uid 1000 ⇒ pod chạy root, mọi assertion về quyền thành vô nghĩa.
  broken="$tmp/run-as-root.yaml"
  sed 's|^\([[:space:]]*\)runAsNonRoot: true$|\1runAsNonRoot: false|' "$MANIFEST" > "$broken"
  run_mutation "runAsNonRoot: false" "$broken"

  # (c) Thêm initContainer root — cách "fix" bị loại vì mâu thuẫn runAsNonRoot.
  broken="$tmp/root-initcontainer.yaml"
  awk '{ print }
       /^[[:space:]]*containers:[[:space:]]*$/ && !done {
         print "      initContainers:"
         print "        - name: chown"
         print "          image: busybox"
         print "          command: [\"chown\", \"-R\", \"1000:1000\", \"/home/agent\"]"
         done=1
       }' "$MANIFEST" > "$broken"
  run_mutation "thêm initContainer chown (chạy root)" "$broken"

  # (d) Bỏ một subPath ⇒ mất hình dạng production (workspaces rơi vào image).
  broken="$tmp/missing-subpath.yaml"
  sed '/subPath: workspaces/d' "$MANIFEST" > "$broken"
  run_mutation "bỏ subPath workspaces" "$broken"

  # (e)-(f) Mutation trên LOGIC PROBE của entrypoint. Không có hai phép thử này
  # thì `mkdir "$probe"` có thể bị đổi thành `test -w "$d"` (hoặc mất nhánh xử lý
  # rác .write-probe) mà toàn bộ case động vẫn xanh — đúng N1 của HYP-321.
  run_entrypoint_mutation() { # run_entrypoint_mutation <mô tả> <biểu-thức-sed>
    local desc=$1 expr=$2 ep="$tmp/entrypoint.$((++mutation_idx)).sh"
    sed -E "$expr" "$ENTRYPOINT" > "$ep"
    if cmp -s "$ENTRYPOINT" "$ep"; then
      bad "entrypoint mutation '$desc': không sửa được bản copy (pattern không khớp) — phép thử không chứng minh gì"
    elif ENTRYPOINT="$ep" bash "${BASH_SOURCE[0]}" --manifest "$MANIFEST" --no-kubeconform >/dev/null 2>&1; then
      bad "entrypoint mutation '$desc': bản copy đã hỏng mà test vẫn PASS — assertion xanh-giả"
    else
      ok "entrypoint mutation '$desc' ⇒ FAIL, khôi phục ⇒ PASS"
    fi
  }
  mutation_idx=0
  run_entrypoint_mutation "probe mkdir thật → test -w (đề bài §3 cấm)" \
    's/while ! mkdir "\$probe" 2>\/dev\/null; do/while ! test -w "$d"; do/'
  run_entrypoint_mutation "bỏ nhánh xử lý rác .write-probe cùng PID" \
    's/if \[ -d "\$probe" \]; then/if false; then/'
fi

echo
if [ "$FAILS" -ne 0 ]; then
  echo "STATEFULSET-MANIFEST: FAIL ($FAILS/$((PASSES + FAILS)) phép thử fail) trên $REL" >&2
  exit 1
fi
echo "STATEFULSET-MANIFEST: PASS ($PASSES phép thử) trên $REL"
