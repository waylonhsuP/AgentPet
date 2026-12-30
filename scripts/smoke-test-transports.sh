#!/usr/bin/env bash
# Smoke-test AgentPet's structured worker control plane across installed CLIs (claude / codex / agy).
# Requires AgentPet to be running locally (with ~/.config/agentpet/control.token present).
set -euo pipefail

PORT="${AGENTPET_HTTP_PORT:-17890}"
TOKEN_FILE="${AGENTPET_CONTROL_TOKEN_PATH:-$HOME/.config/agentpet/control.token}"
BASE_URL="http://127.0.0.1:${PORT}"

if [[ ! -f "$TOKEN_FILE" ]]; then
  echo "ERROR: Control token not found at $TOKEN_FILE. Start AgentPet first." >&2
  exit 1
fi
TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")"
CALLER_PID="$$"

echo "==> Checking AgentPet health at $BASE_URL/health"
curl -fsS "$BASE_URL/health" | sed 's/^/  /'

TMP_DIR="$(mktemp -d -t agentpet-smoke)"
trap 'rm -rf "$TMP_DIR"' EXIT

test_provider() {
  local provider="$1"
  if ! command -v "$provider" >/dev/null 2>&1; then
    echo "==> [$provider] SKIPPED (not installed in PATH)"
    return 0
  fi

  echo "==> [$provider] Spawning structured worker in $TMP_DIR"
  local spawn_resp
  spawn_resp="$(curl -fsS -X POST "$BASE_URL/agents/spawn" \
    -H "Authorization: Bearer $TOKEN" \
    -H "X-AgentPet-Caller-PID: $CALLER_PID" \
    -H "Content-Type: application/json" \
    -d "{\"providerId\":\"$provider\",\"directoryPath\":\"$TMP_DIR\",\"initialPrompt\":\"Reply with exactly SMOKE-OK and nothing else.\"}")"
  echo "  spawn: $spawn_resp"

  local pid
  pid="$(printf '%s' "$spawn_resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("pid",""))')"
  if [[ -z "$pid" ]]; then
    echo "ERROR: [$provider] failed to extract PID" >&2
    return 1
  fi

  echo "==> [$provider] Waiting for PID $pid"
  local wait_resp
  wait_resp="$(curl -fsS -X POST "$BASE_URL/agents/wait" \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    -d "{\"pids\":[$pid],\"timeoutSeconds\":60,\"mode\":\"all\"}")"
  echo "  wait: $wait_resp"

  echo "==> [$provider] Reading in-memory output for PID $pid"
  local out_resp
  out_resp="$(curl -fsS "$BASE_URL/agents/$pid/output?limit=5&includeScreen=false" \
    -H "Authorization: Bearer $TOKEN")"
  echo "  output: $out_resp"

  echo "==> [$provider] Stopping PID $pid"
  local del_resp
  del_resp="$(curl -fsS -X DELETE "$BASE_URL/agents/$pid" \
    -H "Authorization: Bearer $TOKEN" \
    -H "X-AgentPet-Caller-PID: $CALLER_PID")"
  echo "  delete: $del_resp"

  sleep 0.3
  if ps -p "$pid" >/dev/null 2>&1; then
    echo "ERROR: [$provider] PID $pid still present in ps after stop!" >&2
    ps -p "$pid" -o pid,ppid,stat,comm >&2
    return 1
  fi
  echo "==> [$provider] PASS (clean exit, zero zombie)"
}

for p in claude codex agy; do
  test_provider "$p"
done

echo "==> Smoke test complete."
