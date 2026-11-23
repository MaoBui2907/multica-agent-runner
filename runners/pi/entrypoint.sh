#!/usr/bin/env bash
set -euo pipefail

: "${MULTICA_SERVER_URL:?MULTICA_SERVER_URL is required}"

PAT_FILE=/run/secrets/git/multica-pat
GH_TOKEN_FILE=/run/secrets/git/github-token
WS_ROOT="${MULTICA_WORKSPACES_ROOT:-/home/agent/workspaces}"

log() { echo "[entrypoint] $*"; }
die() { echo "[entrypoint] FATAL: $*" >&2; exit 1; }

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

# ── 5. Daemon ───────────────────────────────────────────────
# --foreground     : container runtime quản lifecycle, KHÔNG dùng daemon autostart
# --no-auto-update : không ghi đè binary trong container; nâng cấp = đổi image tag
log "starting daemon"
exec multica daemon start --foreground --no-auto-update