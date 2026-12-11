#!/usr/bin/env bash
set -euo pipefail

log() { echo "[entrypoint] $*"; }
die() { echo "[entrypoint] FATAL: $*" >&2; exit 1; }

# ── 0. Runner variant: kiểm TRƯỚC mọi thứ khác (HYP-456) ─────
# Image được build thành 3 variant (orchestrator / engineer / editor) từ một
# Dockerfile. Mỗi variant ghi /usr/local/lib/pi-runner/variant.conf: tên variant,
# tool BẮT BUỘC phải có, tool bị CẤM (đã thay bằng variant-guard ⇒ gọi vào là
# exit 127 kèm tên tool + tên variant). Nguyên tắc của HYP-456: "gặp vấn đề thì
# sửa sau" chỉ an toàn khi lỗi ỒN ÀO — nên ở đây thiếu tool là CHẾT ngay, không
# phải để agent chạy nửa vời rồi trả lời sai.
#
# Ví dụ sai lầm mà block này chặn: pod pin nhầm digest (image engineer) cho agent
# editor ⇒ không có tts; hoặc image orchestrator được gắn tag engineer ⇒ agent
# tưởng có cargo. Cả hai đều thoát ngay với tên tool + tên variant.
RUNNER_VARIANT_CONF="${RUNNER_VARIANT_CONF:-/usr/local/lib/pi-runner/variant.conf}"
conf_get() { sed -n "s/^$1=//p" "$RUNNER_VARIANT_CONF" 2>/dev/null | head -n 1; }

[ -r "$RUNNER_VARIANT_CONF" ] \
  || die "không đọc được $RUNNER_VARIANT_CONF — image không phải build từ runners/pi/Dockerfile (HYP-456); không đoán variant, không chạy tiếp"
image_variant=$(conf_get variant)
[ -n "$image_variant" ] \
  || die "$RUNNER_VARIANT_CONF thiếu dòng 'variant=' — image hỏng"
RUNNER_VARIANT="${RUNNER_VARIANT:-$image_variant}"
case "$RUNNER_VARIANT" in
  orchestrator|engineer|editor) ;;
  *) die "RUNNER_VARIANT='$RUNNER_VARIANT' không hợp lệ (chỉ orchestrator|engineer|editor)" ;;
esac
[ "$RUNNER_VARIANT" = "$image_variant" ] \
  || die "RUNNER_VARIANT=$RUNNER_VARIANT nhưng image này là variant '$image_variant' — deploy pin sai image cho agent; sửa image trong deploy/k8s, không sửa env"

required_tools=$(conf_get required)
[ -n "$required_tools" ] \
  || die "$RUNNER_VARIANT_CONF thiếu dòng 'required=' — image hỏng (không biết variant này cần tool gì)"

# In variant NGAY, trước cả tiền kiểm: log khởi động phải tự nói pod đang chạy
# image nào, kể cả khi lần start này chết vì thiếu tool.
log "RUNNER_VARIANT=$RUNNER_VARIANT"
log "variant_conf    = $RUNNER_VARIANT_CONF (required: $(printf '%s' "$required_tools" | wc -w) tool, guarded: $(conf_get guarded | wc -w))"

variant_missing=""
for variant_tool in $required_tools; do
  command -v "$variant_tool" >/dev/null 2>&1 || variant_missing="$variant_missing $variant_tool"
done
if [ -n "$variant_missing" ]; then
  log "PATH=$PATH"
  log "id=$(id 2>/dev/null || echo unknown)"
  for variant_tool in $variant_missing; do
    log "  thiếu: $variant_tool (command -v trả rỗng)"
  done
  die "RUNNER_VARIANT=$RUNNER_VARIANT thiếu tool bắt buộc:$variant_missing — image variant này build sai hoặc bị tag/digest nhầm; sửa image, đừng bỏ qua"
fi

# ── 0a. Env file (HYP-108) ──────────────────────────────────
# Một file KEY=value mount từ Secret, source lúc container start — giống systemd
# `EnvironmentFile=`. Phải nằm TRƯỚC check MULTICA_SERVER_URL để biến đó cũng có
# thể khai trong file.
#
# Phạm vi ảnh hưởng: `exec multica daemon start` bên dưới thừa hưởng env này,
# nên MỌI agent run trên pod đều thấy các biến trong file. Env riêng của từng
# agent (`custom_env`) được daemon append SAU env của container ⇒ agent-level
# thắng khi trùng tên.
#
# KHÔNG đặt creds GitHub/Multica ở đây: repo cố ý đi đường file token
# (/run/secrets/git/multica-pat, github-token) + `git-credential-multica` +
# wrapper `gh`, để rotate token không cần restart pod. Env file chỉ dành cho
# creds của agent.
#
# File thiếu/không đọc được ⇒ WARN rồi đi tiếp. Contract "chỉ cần
# MULTICA_SERVER_URL + PAT để start" phải giữ nguyên.
RUNNER_ENV_FILE="${RUNNER_ENV_FILE:-/run/secrets/env/runner.env}"
if [ -r "$RUNNER_ENV_FILE" ]; then
  # set -a: mọi assignment trong file được export cho daemon con.
  # set +u: file có thể nhắc biến chưa set; không được chết vì `set -u`.
  set +u
  set -a
  # shellcheck source=/dev/null  # đường dẫn runtime, shellcheck không theo được
  . "$RUNNER_ENV_FILE"
  set +a
  set -u
  # Chỉ log đường dẫn + số key; KHÔNG bao giờ log giá trị.
  env_keys=$(grep -cE '^[A-Za-z_][A-Za-z0-9_]*=' "$RUNNER_ENV_FILE" || true)
  log "env_file        = $RUNNER_ENV_FILE (${env_keys:-0} keys)"
else
  log "WARN: env_file $RUNNER_ENV_FILE không đọc được — bỏ qua"
fi

: "${MULTICA_SERVER_URL:?MULTICA_SERVER_URL is required}"

PAT_FILE=/run/secrets/git/multica-pat
GH_TOKEN_FILE=/run/secrets/git/github-token
WS_ROOT="${MULTICA_WORKSPACES_ROOT:-/home/agent/workspaces}"
# HYP-320: nguồn của models.json/settings.json (ConfigMap `pi-models`). Đường dẫn
# TRUNG TÍNH: nó phải nằm ngoài $HOME để kubelet không bao giờ phải tạo
# $HOME/.pi/agent bằng root chỉ để đặt file mount.
PI_MODELS_DIR="${PI_MODELS_DIR:-/run/pi-models}"
# Trust store + proper-lockfile của pi nằm ở đây; lockfile là một THƯ MỤC
# (trust.json.lock) được tạo bằng mkdir ngay trong thư mục này.
PI_AGENT_DIR="$HOME/.pi/agent"
# HYP-389: engine của classifier (extension .ts) bake trong image ở đường NGOÀI
# $HOME, rồi được copy vào $PI_AGENT_DIR/extensions/ bằng uid hiện tại. Không đặt
# thẳng dưới $HOME trong image: /home/agent/.pi là subPath của PVC nên nội dung
# image ở đó bị volume che mất.
PI_EXTENSIONS_SRC="${PI_EXTENSIONS_SRC:-/usr/local/lib/pi-runner/pi-extensions}"

# ── 0. Tiền kiểm ────────────────────────────────────────────
log "multica=$(multica version 2>/dev/null || echo unknown)"
log "pi=$(pi --version 2>/dev/null || echo MISSING) path=$(command -v pi 2>/dev/null || echo MISSING)"
log "pi-bolt=$(pi-bolt --version 2>/dev/null || echo MISSING) path=$(command -v pi-bolt 2>/dev/null || echo MISSING)"
# HYP-426: Playwright + Chromium nằm sẵn trong image. Chỉ để QUAN SÁT (fail-soft,
# không die): một pod chạy image cũ sẽ in MISSING và người vận hành biết ngay vì
# sao task phải tự cài browser, thay vì đoán.
# HYP-456: variant không có Playwright thì nói thẳng "absent", KHÔNG gọi vào guard
# (log sẽ vừa MISSING vừa FATAL của guard, đọc như hai lỗi khác nhau).
case " $required_tools " in
  *" playwright "*)
    log "playwright=$(playwright --version 2>/dev/null || echo MISSING) path=$(command -v playwright 2>/dev/null || echo MISSING)" ;;
  *)
    log "playwright=absent (RUNNER_VARIANT=$RUNNER_VARIANT cố ý không có — task cần browser phải chọn variant engineer|editor)" ;;
esac

# On failure print enough context to diagnose without another round-trip:
# PATH, identity and where `pi` actually resolves to.
diag() {
  log "PATH=$PATH"
  log "id=$(id 2>/dev/null || echo unknown)"
  log "readlink pi=$(readlink -f "$(command -v pi 2>/dev/null || echo /nonexistent)" 2>/dev/null || echo MISSING)"
  log "readlink pi-bolt=$(readlink -f "$(command -v pi-bolt 2>/dev/null || echo /nonexistent)" 2>/dev/null || echo MISSING)"
}

command -v pi      >/dev/null || { diag; die "pi not on PATH (daemon sẽ từ chối start)"; }
command -v pi-bolt >/dev/null || { diag; die "pi-bolt not on PATH"; }
command -v git     >/dev/null || die "git not on PATH"
command -v multica >/dev/null || die "multica CLI not on PATH"

# ── 0b. Thư mục ghi được, do uid hiện tại sở hữu (HYP-320) ──
# Ba thư mục dưới $HOME đều là subPath của PVC trong production, và subPath có
# đúng một cái bẫy: kubelet tạo thư mục subPath còn thiếu bằng root:root 0755,
# còn `fsGroup` chỉ chown volume ROOT — nó không đi vào trong subPath. Khi đó mọi
# thứ chạy bằng uid 1000 đều chết với một lỗi khó hiểu ở tầng trên:
#
#   $HOME/.pi/agent      ⇒ pi: EACCES mkdir 'trust.json.lock'   (sự cố HYP-319)
#   $HOME/.multica       ⇒ `multica login` không ghi được credential
#   $HOME/workspaces     ⇒ agent không tạo được workspace của task
#
# `mkdir -p` KHÔNG phát hiện trường hợp này: nó exit 0 khi thư mục đã tồn tại dù
# không ghi được. Vì vậy mỗi thư mục được kiểm bằng một mkdir thật rồi xoá —
# không dùng `test -w`, thứ chỉ tin mode bits và bỏ qua read-only mount/ACL/quyền
# suy ra từ group.
pi_owner_mode() { # <path> → "owner=x mode=y"
  local p=$1 o m
  if command -v stat >/dev/null 2>&1; then
    o=$(stat -c '%U' "$p" 2>/dev/null || echo '?')
    m=$(stat -c '%a' "$p" 2>/dev/null || echo '?')
  else
    o=$(ls -ld "$p" 2>/dev/null | awk '{print $3}' || true)
    m=$(ls -ld "$p" 2>/dev/null | awk '{print $1}' || true)
  fi
  printf 'owner=%s mode=%s' "${o:-?}" "${m:-?}"
}

writable_diag() { # <path> — in đủ để xử lý mà không cần round-trip
  local d=$1 parent
  parent=$(dirname "$d")
  log "  id=$(id 2>/dev/null || echo unknown)"
  log "  ls -ld $d: $(ls -ld "$d" 2>/dev/null || echo MISSING)"
  log "  ls -ld $parent: $(ls -ld "$parent" 2>/dev/null || echo MISSING)"
  log "  $d → $(pi_owner_mode "$d"), $parent → $(pi_owner_mode "$parent")"
  if command -v findmnt >/dev/null 2>&1; then
    # Chỉ SOURCE/TARGET/FSTYPE: options của một overlay/Longhorn mount dài hàng
    # nghìn ký tự và không giúp xác định "thư mục này nằm trên volume nào".
    log "  mount($d) = $(findmnt -no SOURCE,TARGET,FSTYPE -T "$d" 2>/dev/null || echo 'not a separate mount')"
  elif grep -qF " $d " /proc/mounts 2>/dev/null; then
    log "  mount($d) = $(grep -F " $d " /proc/mounts | awk '{print $1, $2, $3}' | head -1)"
  else
    log "  mount($d) = không có trong /proc/mounts (không phải mount riêng)"
  fi
  log "  cách xử lý: deploy/k8s/README.md → §11 (EACCES ... trust.json.lock)"
}

# require_writable_dir <path> <vì-sao-cần-ghi>
require_writable_dir() {
  local d=$1 why=$2 probe attempt
  if ! mkdir -p "$d" 2>/dev/null; then
    writable_diag "$d"
    die "$d không tạo được bởi uid $(id -u) ($(pi_owner_mode "$(dirname "$d")")) — $why; sửa owner/mode của subPath trên volume (một lần) rồi restart pod, xem deploy/k8s/README.md §11"
  fi
  # Probe = mkdir THẬT (không `test -w`). Tên có PID vì hai container không được
  # giẫm lên nhau — nhưng PID bị TÁI SỬ DỤNG: entrypoint là con của tini và một
  # lần start bị kill giữa mkdir và rmdir để lại đúng tên đó. `mkdir` fail vì tên
  # đã tồn tại KHÔNG phải lỗi quyền ⇒ phải dọn/thử tên khác, nếu không preflight
  # sẽ FATAL oan trên thư mục hoàn toàn ghi được (và đẩy user đi chown vô ích).
  probe="$d/.write-probe.$$"
  attempt=0
  while ! mkdir "$probe" 2>/dev/null; do
    if [ -d "$probe" ]; then
      # mkdir của mình chỉ tạo thư mục RỖNG, nên `rmdir` thành công là rác của
      # lần chạy trước (không phải dữ liệu ai đó đang dùng) ⇒ dọn rồi thử lại
      # chính tên đó, thay vì bỏ mặc rác tích thêm mỗi lần container restart.
      if rmdir "$probe" 2>/dev/null; then
        log "WARN: $probe đã tồn tại (rác của lần chạy trước bị kill) — đã dọn, thử lại"
      else
        log "WARN: $probe đã tồn tại và không dọn được — thử tên khác"
        probe="$d/.write-probe.$$.$RANDOM"
      fi
    else
      writable_diag "$d"
      die "$d không ghi được bởi uid $(id -u) ($(pi_owner_mode "$d")) — $why; sửa owner/mode của thư mục này (một lần, xem deploy/k8s/README.md §11) rồi restart pod"
    fi
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 5 ]; then
      writable_diag "$d"
      die "$d không tạo được thư mục thử sau 5 lần (còn rác .write-probe?) — $why; dọn rác rồi restart pod, xem deploy/k8s/README.md §11"
    fi
  done
  rmdir "$probe" 2>/dev/null || log "WARN: không xoá được $probe (bỏ qua)"
  log "dir_writable    = $d ($(pi_owner_mode "$d"))"
}

# $HOME/.pi/agent: pi lấy trust lock bằng cách mkdir `trust.json.lock` BÊN TRONG
# thư mục này, nên đây là thư mục đã gây ra sự cố HYP-319 và là thư mục quan
# trọng nhất phải do uid 1000 sở hữu.
require_writable_dir "$PI_AGENT_DIR" "pi cần mkdir trust.json.lock trong thư mục này"
require_writable_dir "$HOME/.multica" "daemon ghi credential/cache vào thư mục này"
require_writable_dir "$WS_ROOT" "agent tạo workspace của task trong thư mục này"

# ── 0c. models.json/settings.json từ ConfigMap, copy bằng uid hiện tại (HYP-320) ──
# Trước HYP-320 ConfigMap `pi-models` được mount THẲNG vào $HOME/.pi/agent. Khi
# thư mục đó chưa có trên volume, kubelet phải tạo nó bằng root:root 0755 để đặt
# file mount ⇒ uid 1000 mất quyền ghi ⇒ đúng EACCES của HYP-319 (biến thể A).
# Nay manifest mount ConfigMap ở $PI_MODELS_DIR (mặc định /run/pi-models,
# readOnly) và entrypoint tự copy vào $HOME/.pi/agent: thư mục cha luôn do uid
# 1000 tạo, kubelet không bao giờ phải tạo nó.
# Thiếu $PI_MODELS_DIR ⇒ WARN rồi đi tiếp: contract "chỉ cần MULTICA_SERVER_URL +
# PAT để start" giữ nguyên, ConfigMap pi-models là tuỳ chọn.
if [ -d "$PI_MODELS_DIR" ]; then
  pi_models_installed=0
  # classifiers.json (HYP-389) đi cùng đường với models.json/settings.json: config
  # của classifier là ConfigMap, không phải code — thêm/đổi model chỉ sửa JSON.
  # Thiếu file này là trạng thái BÌNH THƯỜNG (image cũ, user chưa tạo key): chỉ
  # bỏ qua, không WARN, không die.
  for pi_model_file in models.json settings.json classifiers.json; do
    pi_model_src="$PI_MODELS_DIR/$pi_model_file"
    [ -f "$pi_model_src" ] || continue
    if cp -f "$pi_model_src" "$PI_AGENT_DIR/$pi_model_file" 2>/dev/null; then
      # ConfigMap là 0444/0440; bản copy trong $HOME thuộc uid hiện tại nên pi có
      # thể sửa (ConfigMap mount readOnly thì không).
      chmod u+w "$PI_AGENT_DIR/$pi_model_file" 2>/dev/null || true
      pi_models_installed=$((pi_models_installed + 1))
    else
      log "WARN: không copy được $pi_model_src → $PI_AGENT_DIR/$pi_model_file (pi sẽ dùng model config sẵn trong image)"
    fi
  done
  log "pi_models       = $PI_MODELS_DIR ($pi_models_installed file(s) → $PI_AGENT_DIR)"
else
  log "WARN: pi_models $PI_MODELS_DIR không có — dùng model config sẵn trong image"
fi

# ── 0d. Extensions bake trong image → $HOME/.pi/agent/extensions (HYP-389, HYP-392) ──
# Pi tự quét ~/.pi/agent/extensions/*.ts (docs extensions.md), nên chỉ cần copy
# đúng chỗ là extension được load — không cần khai trong settings.json.
# Thư mục này có NHIỀU extension (classifier engine + trần thời gian bash), nên
# mỗi WARN phải nói về "extension" chứ không được nói về classifier: câu WARN
# sai địa chỉ làm người vận hành đi tìm lỗi ở đúng chỗ không có lỗi.
# Contract giữ nguyên: thiếu nguồn / một file lỗi ⇒ WARN rồi đi tiếp, KHÔNG die.
pi_ext_installed=0
pi_ext_names=""
if [ -d "$PI_EXTENSIONS_SRC" ]; then
  if mkdir -p "$PI_AGENT_DIR/extensions" 2>/dev/null; then
    for pi_ext_src in "$PI_EXTENSIONS_SRC"/*.ts; do
      [ -f "$pi_ext_src" ] || continue
      pi_ext_name=$(basename "$pi_ext_src")
      pi_ext_dst="$PI_AGENT_DIR/extensions/$pi_ext_name"
      if cp -f "$pi_ext_src" "$pi_ext_dst" 2>/dev/null; then
        chmod u+w "$pi_ext_dst" 2>/dev/null || true
        pi_ext_installed=$((pi_ext_installed + 1))
        pi_ext_names="${pi_ext_names:+$pi_ext_names }$pi_ext_name"
      else
        # Một file lỗi không được làm chết container và không được che file kia.
        log "WARN: không copy được $pi_ext_src → $pi_ext_dst (extension $pi_ext_name sẽ không được load)"
      fi
    done
    log "pi_extensions   = $PI_EXTENSIONS_SRC ($pi_ext_installed file(s) → $PI_AGENT_DIR/extensions)"
    # Liệt kê từng file đã cài: log tổng ở trên không nói file NÀO đã tới $HOME,
    # nên khi thư mục có 2 extension và một cái mất tích thì log vẫn "xanh".
    log "pi_extension    = ${pi_ext_names:-(không file nào)}"
    # Thư mục tồn tại nhưng KHÔNG traverse được là lỗi image, không phải "chưa
    # cấu hình": `COPY --chmod=0644 <dir>/` áp 0644 cho cả thư mục đích ⇒ mất bit
    # `x` (search) ⇒ glob `*.ts` vẫn khớp tên nhưng `[ -f "$f" ]` trên từng entry
    # trả false (EACCES khi stat con) ⇒ extension không bao giờ được cài mà không
    # có lỗi nào. Đây đúng là lỗi đã làm `image-contract` đỏ ở HYP-389. Nói thẳng
    # nguyên nhân thay vì log "0 file(s)" như một trạng thái bình thường.
    if [ "$pi_ext_installed" -eq 0 ] && [ ! -x "$PI_EXTENSIONS_SRC" ]; then
      log "WARN: $PI_EXTENSIONS_SRC không traverse được (thiếu bit x, $(pi_owner_mode "$PI_EXTENSIONS_SRC" 2>/dev/null || echo 'mode=?')) — image sai mode thư mục, extension sẽ không được cài"
    fi
  else
    log "WARN: không tạo được $PI_AGENT_DIR/extensions — extension sẽ không được cài (runtime vẫn chạy)"
  fi
else
  log "WARN: pi_extensions $PI_EXTENSIONS_SRC không có — không cài extension nào (runtime vẫn chạy)"
fi

# Hai nửa của cùng một tính năng, cả hai đều là tuỳ chọn: extension classifier
# mà không có classifiers.json thì không đăng ký provider nào; config mà không có
# extension thì không ai đọc. Nói rõ ra thay vì để classifier "im lặng không tồn tại".
if [ -f "$PI_AGENT_DIR/classifiers.json" ]; then
  if [ ! -f "$PI_AGENT_DIR/extensions/router-classifier.ts" ]; then
    log "WARN: có classifiers.json nhưng không cài được classifier extension từ $PI_EXTENSIONS_SRC — classifier sẽ không hoạt động (image cũ?)"
  fi
  # codemode là đường duy nhất agent gọi tới classifier trong lượt; thiếu nó thì
  # model có đăng ký cũng không với tới được. settings.json là ConfigMap của user
  # (entrypoint KHÔNG tự sửa) — chỉ cảnh báo to và rõ.
  if [ -f "$PI_AGENT_DIR/settings.json" ] \
     && ! grep -qF '+codemode' "$PI_AGENT_DIR/settings.json" 2>/dev/null; then
    log "WARN: classifiers.json đã cài nhưng settings.json THIẾU \"defaultTools\": [\"+codemode\"] — agent không gọi được classifier (sửa key settings.json trong ConfigMap pi-models)"
  fi
fi

# ── 1. Multica login (idempotent: re-login cùng PAT là vô hại) ──
if [ -r "$PAT_FILE" ]; then
  log "logging in with PAT"
  multica --server-url "$MULTICA_SERVER_URL" login --token < "$PAT_FILE" \
    || die "multica login failed"
else
  log "WARN: no PAT at $PAT_FILE — dùng credential đã cache"
fi

multica auth status >/dev/null 2>&1 || die "auth failed (kiểm tra PAT / server URL)"

# ── 2. Workspace ────────────────────────────────────────────
# Không chọn workspace ở đây: một runner phục vụ mọi workspace mà PAT thấy.
# Daemon tự gọi ListWorkspaces và đăng ký runtime cho từng workspace (lúc start
# và định kỳ), còn mỗi run được daemon set sẵn MULTICA_WORKSPACE_ID — nên
# container không cần (và không nên) gắn với một workspace mặc định.

# ── 3. Git identity + credential (không cần gh) ─────────────
if [ -r "$GH_TOKEN_FILE" ] || [ -n "${GITHUB_TOKEN:-}" ]; then
  git config --global credential.helper /usr/local/bin/git-credential-multica
  git config --global user.name  "${GIT_AUTHOR_NAME:-multica-agent}"
  git config --global user.email "${GIT_AUTHOR_EMAIL:-agent@multica.local}"
  git config --global init.defaultBranch main
  git config --global --add safe.directory '*'
  log "git credential helper configured"
else
  log "WARN: no GitHub token — agent sẽ không push/PR được"
fi

# ── 4. In cấu hình để dễ debug ──────────────────────────────
# Best-effort: chỉ để quan sát, lệnh fail thì log WARN rồi đi tiếp (không die).
ws_count=$(multica workspace list --output json 2>/dev/null | jq 'length' 2>/dev/null) \
  || log "WARN: không liệt kê được workspace (PAT-scoped) — daemon vẫn tự đồng bộ"
log "server          = $MULTICA_SERVER_URL"
log "workspaces      = ${ws_count:-unknown} (PAT-scoped)"
log "workspaces_root = $WS_ROOT"
log "max_concurrent  = ${MULTICA_DAEMON_MAX_CONCURRENT_TASKS:-<default 20>}"

# ── 4b. Heavy-work gate + memory brake (HYP-48) ─────────────
# The daemon cap above bounds concurrent *tasks*; it does not bound how many
# `npm install` / build processes run inside those tasks, and those are what
# actually fill the 3 GiB cgroup. build-gate caps them at PI_BUILD_SLOTS
# (default 2) per pod; memory-brake kills a build process group (never an
# agent session) before the kernel kills the whole cgroup, because this pod
# runs with memory.oom.group=1 and swap disabled.
if [ -d /usr/local/lib/pi-runner/gate-bin ]; then
  case ":$PATH:" in
    *:/usr/local/lib/pi-runner/gate-bin:*) ;;
    *) export PATH="/usr/local/lib/pi-runner/gate-bin:$PATH" ;;
  esac
  log "build_gate      = slots=${PI_BUILD_SLOTS:-2} wait=${PI_BUILD_WAIT_TIMEOUT:-900}s reap_grace=${PI_BUILD_GATE_REAP_GRACE:-10}s on PATH=$(command -v npm 2>/dev/null || echo none)"
else
  log "WARN: build_gate MISSING (/usr/local/lib/pi-runner/gate-bin) — heavy builds are NOT capped"
fi

if [ -x /usr/local/lib/pi-runner/memory-brake ] && [ "${PI_MEM_BRAKE_DISABLE:-0}" != "1" ]; then
  log "memory_brake    = metric=${PI_MEM_BRAKE_METRIC:-working_set} pct=${PI_MEM_BRAKE_PCT:-85} hold=${PI_MEM_BRAKE_HOLD_SECS:-20}s"
  setsid /usr/local/lib/pi-runner/memory-brake >/dev/null 2>&1 &
else
  log "WARN: memory_brake disabled — a single cgroup-wide OOMKill can take the whole runner down"
fi

# ── 5. Daemon ───────────────────────────────────────────────
# --foreground     : container runtime quản lifecycle, KHÔNG dùng daemon autostart
# --no-auto-update : không ghi đè binary trong container; nâng cấp = đổi image tag
log "starting daemon"
exec multica daemon start --foreground --no-auto-update