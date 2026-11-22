#!/usr/bin/env bash
set -euo pipefail

: "${MULTICA_SERVER_URL:?MULTICA_SERVER_URL is required}"
: "${MULTICA_WORKSPACE_SLUG:?MULTICA_WORKSPACE_SLUG is required}"

echo "[entrypoint] multica=$(multica version 2>/dev/null || echo unknown)"
echo "[entrypoint] pi=$(pi --version 2>/dev/null || echo MISSING)"

# pi bắt buộc phải có, nếu không daemon từ chối start
command -v pi >/dev/null || { echo "[entrypoint] FATAL: pi not on PATH"; exit 1; }

# Login bằng PAT. Re-login cùng token là vô hại (không tạo PAT mới).
if [[ -f /run/secrets/multica-pat ]]; then
  echo "[entrypoint] logging in with PAT"
  multica --server-url "$MULTICA_SERVER_URL" login --token < /run/secrets/multica-pat
else
  echo "[entrypoint] WARN: no PAT mounted, assuming already logged in"
fi

multica auth status || { echo "[entrypoint] FATAL: auth failed"; exit 1; }

# Chọn workspace (idempotent)
multica workspace switch "$MULTICA_WORKSPACE_SLUG" \
  || { echo "[entrypoint] FATAL: cannot switch to $MULTICA_WORKSPACE_SLUG"; exit 1; }

echo "[entrypoint] starting daemon"
exec multica daemon start --foreground --no-auto-update