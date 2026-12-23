#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${SKYWATCH_PORT:-8765}"
TOKEN="${SKYWATCH_TOKEN:-$(python3 -c 'import secrets; print(secrets.token_hex(16))')}"

echo "[skywatch] Building Swift app..."
(cd "$ROOT_DIR/macos" && swift build)

echo "[skywatch] Starting Python Brain on 127.0.0.1:${PORT}..."
(
  cd "$ROOT_DIR/brain"
  SKYWATCH_PORT="$PORT" SKYWATCH_TOKEN="$TOKEN" uv run skywatch-brain
) &
BRAIN_PID=$!

cleanup() {
  echo "[skywatch] Shutting down Brain (pid=$BRAIN_PID)..."
  kill "$BRAIN_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

sleep 0.8

echo "[skywatch] Launching SkywatchApp..."
SKYWATCH_PORT="$PORT" SKYWATCH_TOKEN="$TOKEN" SKYWATCH_MANAGED_BRAIN=0 \
  "$ROOT_DIR/macos/.build/debug/SkywatchApp"
