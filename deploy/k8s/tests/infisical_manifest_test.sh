#!/usr/bin/env bash
# Static contract for the Infisical Operator sync (HYP-207 / Mức 1 of HYP-206).
#
# Needs no cluster and no network: the manifest is read as text, and the parts
# that matter (the MULTICA_ guard, the single runner.env key, the placeholder-only
# values) are the parts a text check can actually prove.
#
# A manifest test is the easiest kind to make vacuously green, so the LAST thing
# this script does is break a copy of the manifest on purpose and require the
# guard assertion to fail on it. If the sabotage still passes, this script fails.
# That is the same negative-control pattern as media_toolchain_test.sh.
#
# Usage:
#   bash deploy/k8s/tests/infisical_manifest_test.sh              # full run + mutation check
#   bash deploy/k8s/tests/infisical_manifest_test.sh --manifest F # one file, no mutation
#   bash deploy/k8s/tests/infisical_manifest_test.sh --no-kubeconform
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
MANIFEST="$REPO_ROOT/deploy/k8s/infisical-runner-env.yaml"
PI_MANIFEST="$REPO_ROOT/deploy/k8s/pi-runner.yaml"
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

# has <mô tả> <pattern> <file> — khẳng định pattern có mặt.
has() {
  if grep -qE -- "$2" "$3"; then ok "$1"; else bad "$1 (không khớp /$2/ trong ${3#"$REPO_ROOT"/})"; fi
}
# lacks <mô tả> <pattern> <file> — khẳng định pattern KHÔNG có mặt.
lacks() {
  if grep -qE -- "$2" "$3"; then
    bad "$1 (khớp /$2/: $(grep -nE -- "$2" "$3" | head -3 | tr '\n' ' '))"
  else
    ok "$1"
  fi
}

[ -f "$MANIFEST" ] || { echo "FAIL: không thấy $MANIFEST" >&2; echo "INFISICAL-MANIFEST: FAIL" >&2; exit 1; }
[ -f "$PI_MANIFEST" ] || { echo "FAIL: không thấy $PI_MANIFEST" >&2; echo "INFISICAL-MANIFEST: FAIL" >&2; exit 1; }

REL=${MANIFEST#"$REPO_ROOT"/}

# ── 1. Đúng ba CR, không ConfigMap ──────────────────────────────────────────
# ConfigMap cho secret là thứ phải không bao giờ xuất hiện: nó readable bởi mọi
# SA trong namespace và không được kubelet che như Secret.
lacks "không có ConfigMap"                    '^\s*kind:\s*ConfigMap\s*$'           "$MANIFEST"

cr_kinds=$(grep -cE '^kind:\s*Infisical' "$MANIFEST" || true)
if [ "$cr_kinds" = "3" ]; then ok "đúng 3 custom resource Infisical"; else bad "có $cr_kinds custom resource Infisical, cần đúng 3"; fi
for k in InfisicalConnection InfisicalAuth InfisicalStaticSecret; do
  has "có $k" "^kind:\\s*$k\\s*\$" "$MANIFEST"
done
has "apiVersion v1beta1" '^apiVersion:\s*secrets\.infisical\.com/v1beta1\s*$' "$MANIFEST"

# ── 2. Guard MULTICA_ còn nguyên ────────────────────────────────────────────
# Đây là phòng thủ thật, không phải trang trí: daemon strip MULTICA_* rồi dựng
# lại token của chính nó, nên key MULTICA_* từ nguồn ngoài làm mọi lệnh
# `multica` trong run fail.
has 'guard hasPrefix "MULTICA_"' 'hasPrefix\s+"MULTICA_"\s+[$]k' "$MANIFEST"
has 'guard bị phủ định bằng not (...)' 'if\s+not\s+\(hasPrefix\s+"MULTICA_"\s+[$]k\)' "$MANIFEST"

# ── 3. Template: engineVersion v1, đúng MỘT key dữ liệu runner.env ──────────
has 'engineVersion: v1' '^\s*engineVersion:\s*v1\s*$' "$MANIFEST"

# Đếm key ở cấp con trực tiếp của `data:` trong block template. Làm bằng awk để
# không phụ thuộc số space cụ thể — chỉ dựa vào thụt lề tương đối.
data_keys=$(awk '
  /^[[:space:]]*data:[[:space:]]*$/ { ind=match($0,/[^ ]/)-1; inblock=1; next }
  inblock {
    line=$0
    if (line ~ /^[[:space:]]*(#|$)/) next
    cur=match(line,/[^ ]/)-1
    if (cur <= ind) { inblock=0; next }
    if (line ~ /^[[:space:]]*[A-Za-z0-9_.-]+:[[:space:]]/) print line
  }
' "$MANIFEST")
data_key_count=$(printf '%s\n' "$data_keys" | grep -c '[^[:space:]]' || true)
if [ "$data_key_count" = "1" ]; then
  ok "template.data có đúng một key"
else
  bad "template.data có $data_key_count key, cần đúng 1 (chỉ runner.env)"
fi
# HYP-335: here-string, không `printf | grep -q` — dưới `set -o pipefail` SIGPIPE
# (141) vào printf làm cả pipeline non-zero dù grep đã khớp ⇒ false FAIL.
if grep -qE '^[[:space:]]*runner\.env:[[:space:]]*\|' <<<"$data_keys"; then
  ok "key duy nhất là runner.env (block scalar) — khớp tên file pi-runner.yaml mount"
else
  bad "key duy nhất không phải 'runner.env: |' (got: $(printf '%s' "$data_keys" | tr '\n' ' '))"
fi

# ── 3b. Escape của template thực sự source được ─────────────────────────────
# README hứa "giá trị có space/$/#/'" vẫn source được — đây là chỗ chứng minh.
# Không chạy được Go template (không có Go), nhưng chạy đúng hai bước của nó:
# replace ' → '\'' rồi squote. Chuỗi đó không source được thì template cũng hỏng.
if grep -qF -- "'\\''" "$MANIFEST"; then
  ok "template escape ' → '\\'' trước khi squote"
else
  bad "không thấy phép escape ' trong template — giá trị chứa ' sẽ làm hỏng cả file env"
fi
has "template dùng squote" 'squote' "$MANIFEST"

# shellcheck disable=SC2016  # $dollar là dữ liệu, không phải biến
for probe in 'has space' 'has$dollar' 'has#hash' "has'quote" 'back\slash'; do
  escaped=${probe//\'/\'\\\'\'}
  # $escaped đúng là thứ template render ra; PROBE là giá trị `source` đọc lại.
  # shellcheck disable=SC2153
  if value=$(eval "PROBE='${escaped}'"; printf '%s' "$PROBE"); then
    if [ "$value" = "$probe" ]; then
      ok "giá trị [$probe] round-trip qua source"
    else
      bad "giá trị [$probe] bị đổi khi source (got [$value])"
    fi
  else
    bad "giá trị [$probe] không source được với escape của template"
  fi
done

# ── 4. Không có giá trị secret literal ──────────────────────────────────────
# Chỉ được có ref (tên Secret/key) và placeholder <your-...>.
lacks "không có INFISICAL_TOKEN"                    'INFISICAL_TOKEN'                        "$MANIFEST"
lacks "không có password="                          '[A-Za-z_]*[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd][A-Za-z_]*\s*='  "$MANIFEST"
lacks "không có clientSecret: <giá trị>"            'clientSecret:\s*[^<[:space:]]'           "$MANIFEST"
lacks "không có clientId: <giá trị>"                'clientId:\s*[^<[:space:]]'               "$MANIFEST"
lacks "không có stringData"                        '^[[:space:]]*stringData:'              "$MANIFEST"
# `data:` ở cột 0 = Secret khai inline (giá trị base64). `template.data:` là
# chỗ hợp lệ duy nhất của chữ data trong file này.
lacks "không có Secret data: inline (base64)"       '^data:'                                "$MANIFEST"
# Secret universal-auth phải được tạo out-of-band; manifest không được chứa nó.
lacks "không tự khai Secret universal-auth"         '^kind:\s*Secret\s*$'                    "$MANIFEST"

# Placeholder tồn tại thật (nếu không, assertion trên chỉ đang soát file rỗng).
if grep -qE '<your-[a-z-]+>' "$MANIFEST"; then
  ok "dùng placeholder <your-...> cho giá trị phụ thuộc instance ($(grep -oE '<your-[a-z-]+>' "$MANIFEST" | sort -u | tr '\n' ' '))"
else
  bad "không thấy placeholder <your-...> nào — kiểm tra lại xem giá trị thật có bị commit không"
fi

# ── 5. address: self-host, không phải US Cloud ──────────────────────────────
# Chỉ soát dòng `address:`, không soát comment — comment có nhắc tên miền đó
# đúng mục đích (cảnh báo đừng dùng nó).
lacks "address không trỏ app.infisical.com" '^\s*address:.*app\.infisical\.com' "$MANIFEST"
has   "address là placeholder https"         '^\s*address:\s*https://infisical\.example\.com\s*$' "$MANIFEST"

# ── 6. syncOptions / target ─────────────────────────────────────────────────
has "có refreshInterval"        '^\s*refreshInterval:\s*[0-9]+[smh]\s*$' "$MANIFEST"
has "creationPolicy: Owner"     '^\s*creationPolicy:\s*Owner\s*$'       "$MANIFEST"
has "target kind: Secret"       '^\s*kind:\s*Secret\s*$'                "$MANIFEST"
has "target tên runner-env"     '^\s*name:\s*runner-env\s*$'            "$MANIFEST"
has "target namespace multica"  '^\s*namespace:\s*multica\s*$'          "$MANIFEST"

# ── 7. Regression HYP-108: ổ cắm vẫn được mount ─────────────────────────────
# Nếu mount biến mất thì sync vẫn "thành công" mà không agent nào thấy biến.
has "pi-runner.yaml mount runner-env"      'secretName:\s*runner-env\s*$'   "$PI_MANIFEST"
has "pi-runner.yaml mountPath /run/secrets/env" 'mountPath:\s*/run/secrets/env\s*$' "$PI_MANIFEST"
has "pi-runner.yaml defaultMode 0440"      'defaultMode:\s*0440\s*$'        "$PI_MANIFEST"

# ── 7b. README §3d: cài đặt + không rò giá trị ─────────────────────────────
# Test từng chỉ soát manifest, nên README sai (URL 404, lệnh dump `.data`) vẫn
# xanh — đúng lỗ hổng CTO bắt được (L1/L2/L4). Chỉ soát lệnh trong fenced block:
# phần văn xuôi có nhắc tên miền/pattern sai một cách hợp lệ ("đừng dùng X"),
# nên soát cả file sẽ bắt chính câu cảnh báo.
[ -f "$README" ] || { bad "không thấy ${README#"$REPO_ROOT"/}"; }
if [ -f "$README" ]; then
  readme_cmds=$(mktemp "${TMPDIR:-/tmp}/readme-cmds.XXXXXX")
  trap 'rm -f "$readme_cmds"' EXIT
  awk '/^[[:space:]]*```/ { infence = !infence; next } infence' "$README" > "$readme_cmds"

  # L1: repo Helm cũ trả 404. URL đúng là Cloudsmith.
  if grep -qF 'infisical.github.io/infisical-helm-charts' "$readme_cmds"; then
    bad "README còn lệnh dùng repo Helm 404 (infisical.github.io/...)"
  else
    ok "README không dùng repo Helm 404"
  fi
  has "README trỏ repo Helm Cloudsmith" 'dl\.cloudsmith\.io/public/infisical/helm-charts' "$readme_cmds"

  # L2: tên repo/tag cũ trả 404 (tag có prefix `infisical-k8-operator/`).
  if grep -qE '/Infisical/infisical-k8-operator/' "$readme_cmds"; then
    bad "README còn URL operator 404 (Infisical/infisical-k8-operator)"
  else
    ok "README không dùng URL operator 404"
  fi
  has "README dùng repo Infisical/kubernetes-operator" 'Infisical/kubernetes-operator' "$readme_cmds"

  # Chart version không có tiền tố `v` (appVersion mới có). Pin sai ⇒ helm 404.
  has   "README pin chart 0.11.19"            '--version\s+0\.11\.19\s*$'    "$readme_cmds"
  lacks "README không pin chart 'v0.11.19'"    '--version\s+v0\.11\.19'       "$readme_cmds"

  # L3: bundle kubectl-install chỉ có CRD v1alpha1 ⇒ CR của ta không apply được.
  # `grep` chạy theo dòng nên `.*` là đúng; `[^\n]*` sẽ loại luôn ký tự 'n' và '\\'
  # và bỏ sót đúng URL có "usercontent".
  if grep -qE 'kubectl[[:space:]]+apply.*kubectl-install/install-secrets-operator' "$readme_cmds"; then
    bad "README bảo apply kubectl-install bundle — bundle đó không có CRD v1beta1"
  else
    ok "README không bảo apply kubectl-install bundle"
  fi

  # L4: `.data` của Secret là base64 của MỌI key ⇒ in ra là rò toàn bộ giá trị.
  # Chỉ chấp nhận `.data.<key>` đi kèm base64 -d và một bộ lọc (cut -d= -f1 / wc).
  leak=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # Cùng lỗi này ở dạng khác: in env của process / echo thẳng biến.
    case "$line" in
      *'env | grep'*|*'env|grep'*|*'printenv'*)
        leak=1; printf 'FAIL  README có lệnh dump env (in cả giá trị): %s\n' "$line" >&2 ;;
      *'echo $'*|*'echo "$'*)
        leak=1; printf 'FAIL  README echo thẳng biến (= in giá trị): %s\n' "$line" >&2 ;;
    esac
    case "$line" in
      *'.data'*)
        case "$line" in
          *'.data.'*'base64 -d'*'cut -d= -f1'*) ;;
          *'.data.'*'base64 -d'*'wc -'*) ;;
          *'.data.'*'wc -'*) ;;
          *) leak=1; printf 'FAIL  README có lệnh đọc giá trị Secret mà không lọc (chỉ được in tên key hoặc độ dài): %s\n' "$line" >&2 ;;
        esac ;;
    esac
  done < "$readme_cmds"
  if [ "$leak" = "0" ]; then
    ok "README không in giá trị secret (chỉ tên key / độ dài)"
  else
    bad "README có lệnh in giá trị secret (.data)"
  fi
fi

# ── 8. kubeconform (tuỳ chọn, thiếu thì SKIP chứ không FAIL) ────────────────
if [ "$KUBECONFORM_CHECK" = "1" ]; then
  if command -v kubeconform >/dev/null 2>&1; then
    kc_out=$(kubeconform -strict -summary \
      -schema-location default \
      -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
      "$MANIFEST" 2>&1) && kc_rc=0 || kc_rc=$?
    # HYP-335: here-string (xem ghi chú ở mục template.data).
    if [ "$kc_rc" = "0" ] && grep -q 'Invalid: 0' <<<"$kc_out"; then
      ok "kubeconform -strict: $(grep -oE 'Valid: [0-9]+, Invalid: [0-9]+.*' <<<"$kc_out")"
    else
      bad "kubeconform -strict thất bại (rc=$kc_rc): $(tail -3 <<<"$kc_out" | tr '\n' ' ')"
    fi
  else
    echo "SKIP  kubeconform không có trên PATH — bỏ qua kiểm schema CRD"
  fi
fi

# ── 9. Mutation check: phép thử phải đỏ khi guard bị xoá ────────────────────
# Không có bước này thì "có guard" chỉ là grep tìm chuỗi, và một guard bị vô hiệu
# (đổi thành `if true`, bỏ `not`, xoá cả block) vẫn có thể lọt.
if [ "$MUTATE" = "1" ]; then
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/infisical-manifest.XXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  broken="$tmp/broken.yaml"
  # Bỏ đúng dòng guard, giữ nguyên phần còn lại — mô phỏng "ai đó xoá guard".
  grep -vE 'hasPrefix\s+"MULTICA_"' "$MANIFEST" > "$broken"
  if cmp -s "$MANIFEST" "$broken"; then
    bad "mutation check: không xoá được guard khỏi bản copy (pattern không khớp) — test này không chứng minh được gì"
  elif bash "${BASH_SOURCE[0]}" --manifest "$broken" --no-kubeconform >/dev/null 2>&1; then
    bad "mutation check: bản copy ĐÃ XOÁ guard MULTICA_ mà test vẫn PASS — assertion về guard xanh-giả"
  else
    ok "mutation check: xoá guard MULTICA_ ⇒ FAIL, khôi phục ⇒ PASS"
  fi
fi

echo
if [ "$FAILS" -ne 0 ]; then
  echo "INFISICAL-MANIFEST: FAIL ($FAILS/$((PASSES + FAILS)) phép thử fail) trên $REL" >&2
  exit 1
fi
echo "INFISICAL-MANIFEST: PASS ($PASSES phép thử) trên $REL"
