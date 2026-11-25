#!/usr/bin/env bash
set -euo pipefail

log() { echo "[entrypoint] $*"; }
die() { echo "[entrypoint] FATAL: $*" >&2; exit 1; }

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

# ── 0. Tiền kiểm ────────────────────────────────────────────
log "multica=$(multica version 2>/dev/null || echo unknown)"
log "pi=$(pi --version 2>/dev/null || echo MISSING) path=$(command -v pi 2>/dev/null || echo MISSING)"
log "pi-bolt=$(pi-bolt --version 2>/dev/null || echo MISSING) path=$(command -v pi-bolt 2>/dev/null || echo MISSING)"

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

mkdir -p "$HOME/.multica" "$HOME/.pi" "$WS_ROOT"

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