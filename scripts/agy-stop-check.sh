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

# 0. 沒有任何 Swift 檔被修改、暫存或新增時直接放行
CHANGED_SWIFT_STATUS="$(git status --porcelain -- '*.swift' 2>/dev/null || true)"
if [ -z "$CHANGED_SWIFT_STATUS" ]; then
  echo '{}'
  exit 0
fi

CHANGED_SWIFT_FILES="$(printf '%s\n' "$CHANGED_SWIFT_STATUS" | awk '{print $NF}')"

# 1. Core 邊界檢查：AgentPetCore 必須保持純淨、無 UI/平台依賴
if [ -d "Sources/AgentPetCore" ]; then
  BAD_IMPORTS="$(grep -rnE '^\s*import\s+(SwiftUI|AppKit|Cocoa)\b' Sources/AgentPetCore/ 2>/dev/null || true)"
  if [ -n "$BAD_IMPORTS" ]; then
    MSG="$(printf 'Architectural boundary violation: Sources/AgentPetCore must not import SwiftUI/AppKit/Cocoa.\n%s\nMove UI-specific code to Sources/AgentPetApp and expose pure data/callbacks from AgentPetCore.' "$BAD_IMPORTS")"
    emit_continue "$MSG"
  fi

  BAD_SYMBOLS="$(grep -rnE '\b(DispatchQueue\.main|NSWindow|NSPanel|NSApplication|CGWindow)\b' Sources/AgentPetCore/ 2>/dev/null || true)"
  if [ -n "$BAD_SYMBOLS" ]; then
    MSG="$(printf 'Platform-leak violation: Sources/AgentPetCore must not reference UI/AppKit main-thread or window symbols.\n%s\nKeep AgentPetCore pure so it can be migrated to Rust Core cleanly.' "$BAD_SYMBOLS")"
    emit_continue "$MSG"
  fi
fi

# 2. 防補丁計時器檢查：只攔截本次改動的 AgentPetApp 檔案（允許 *Scheduler*.swift / *Animator*.swift 或 // agy:allow-timer）
BAD_TIMERS=""
while IFS= read -r f; do
  [ -z "$f" ] && continue
  [ ! -f "$f" ] && continue
  case "$f" in
    Sources/AgentPetApp/*Scheduler*.swift|Sources/AgentPetApp/*Animator*.swift)
      continue
      ;;
    Sources/AgentPetApp/*.swift)
      MATCHES="$(grep -nE '\b(Timer\.scheduledTimer|DispatchQueue\.main\.asyncAfter)\b' "$f" 2>/dev/null | grep -v 'agy:allow-timer' || true)"
      if [ -n "$MATCHES" ]; then
        BAD_TIMERS="$(printf '%s%s:\n%s\n' "$BAD_TIMERS" "$f" "$MATCHES")"
      fi
      ;;
  esac
done <<< "$CHANGED_SWIFT_FILES"

if [ -n "$BAD_TIMERS" ]; then
  MSG="$(printf 'Ad-hoc timer detected in AgentPetApp:\n%sRoute delayed/periodic work through a centralized Scheduler/Animator (or add // agy:allow-timer with justification if unavoidable).' "$BAD_TIMERS")"
  emit_continue "$MSG"
fi

# 3. 編譯檢查
if [ -f "Package.swift" ] && command -v swift >/dev/null 2>&1; then
  BUILD_OUT=""
  if ! BUILD_OUT="$(swift build 2>&1)"; then
    TAIL_OUT="$(printf '%s\n' "$BUILD_OUT" | tail -n 40)"
    MSG="$(printf 'swift build failed. Fix the compiler errors before finishing:\n%s' "$TAIL_OUT")"
    emit_continue "$MSG"
  fi

  # 4. 若 Core 或 CoreTests 有改動且存在 AgentPetCoreTests，自動跑核心單元/fixture 測試
  if [ -d "Tests/AgentPetCoreTests" ] && printf '%s\n' "$CHANGED_SWIFT_FILES" | grep -qE '^(Sources/AgentPetCore|Tests/AgentPetCoreTests)/'; then
    TEST_OUT=""
    if ! TEST_OUT="$(swift test --filter AgentPetCoreTests 2>&1)"; then
      TAIL_OUT="$(printf '%s\n' "$TEST_OUT" | tail -n 40)"
      MSG="$(printf 'AgentPetCoreTests failed. Fix the failing Core/fixture tests before finishing:\n%s' "$TAIL_OUT")"
      emit_continue "$MSG"
    fi
  fi
fi

echo '{}'
exit 0
