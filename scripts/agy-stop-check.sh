#!/usr/bin/env bash
set -euo pipefail

STDIN_DATA=""
if [ ! -t 0 ]; then
  STDIN_DATA="$(cat || true)"
fi

REPO_ROOT=""
if [ -n "$STDIN_DATA" ]; then
  REPO_ROOT="$(python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
    print(data.get("cwd", ""))
except Exception:
    pass
' "$STDIN_DATA" 2>/dev/null || true)"
fi

if [ -z "$REPO_ROOT" ] || [ ! -d "$REPO_ROOT" ]; then
  REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
fi

cd "$REPO_ROOT"

emit_continue() {
  python3 -c 'import json, sys; print(json.dumps({"decision": "continue", "reason": sys.argv[1]}, ensure_ascii=False))' "$1"
  exit 0
}

# 沒有任何 Swift 檔被修改、暫存或新增時直接放行
CHANGED_SWIFT="$(git status --porcelain -- '*.swift' 2>/dev/null || true)"
if [ -z "$CHANGED_SWIFT" ]; then
  echo '{}'
  exit 0
fi

# 1. 架構邊界檢查：AgentPetCore 禁止引入 UI 框架
if [ -d "Sources/AgentPetCore" ]; then
  BAD_IMPORTS="$(grep -rnE '^\s*import\s+(SwiftUI|AppKit|Cocoa)\b' Sources/AgentPetCore/ 2>/dev/null || true)"
  if [ -n "$BAD_IMPORTS" ]; then
    MSG="$(printf 'Architectural boundary violation: Sources/AgentPetCore must not import SwiftUI/AppKit/Cocoa.\n%s\nMove UI-specific code to Sources/AgentPetApp and expose pure data/callbacks from AgentPetCore.' "$BAD_IMPORTS")"
    emit_continue "$MSG"
  fi
fi

# 2. 編譯檢查
if [ -f "Package.swift" ] && command -v swift >/dev/null 2>&1; then
  BUILD_OUT=""
  if ! BUILD_OUT="$(swift build 2>&1)"; then
    TAIL_OUT="$(printf '%s\n' "$BUILD_OUT" | tail -n 40)"
    MSG="$(printf 'swift build failed. Fix the compiler errors before finishing:\n%s' "$TAIL_OUT")"
    emit_continue "$MSG"
  fi
fi

echo '{}'
exit 0
