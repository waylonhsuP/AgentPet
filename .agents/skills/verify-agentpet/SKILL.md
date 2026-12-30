---
name: verify-agentpet
description: Run deterministic build, Core/fixture tests, and live AgentPet binary smoke verification (process health, stderr/stdout log check, optional macOS screencapture) grounded in docs/FEATURE_MAP.md, producing an evidence table before claiming completion.
---

# Verify AgentPet with Runtime Evidence

Use this skill before declaring any non-trivial change complete. Never claim "should work"—always produce concrete execution evidence.

## Steps

1. **Map affected features**
   - Read `docs/FEATURE_MAP.md` and compare against `git status` / `git diff --stat`.
   - Write a short, targeted acceptance checklist covering every affected feature and edge case.

2. **Run build & automated tests**
   - Run `swift build` and confirm exit code `0`.
   - Run `swift test` (or `swift test --filter AgentPetCoreTests`) and record total passed/failed counts.
   - If `Sources/AgentPetCore/` state machines, hooks, or protocol parsers were modified, verify there are fixture/edge-case tests covering out-of-order events, malformed lines, and boundary inputs; add missing tests before proceeding.

3. **Live binary smoke test**
   - Prepare `/tmp/agentpet-verify/` for logs and screenshots:
     ```bash
     mkdir -p /tmp/agentpet-verify
     ```
   - Launch the compiled binary in the background, capturing stdout/stderr:
     ```bash
     .build/debug/AgentPet > /tmp/agentpet-verify/stdout.log 2> /tmp/agentpet-verify/stderr.log &
     APP_PID=$!
     sleep 2
     ```
   - Verify the process is still alive (`kill -0 "$APP_PID"`), check `curl -sf http://127.0.0.1:17890/health`, and inspect `/tmp/agentpet-verify/stdout.log` and `/tmp/agentpet-verify/stderr.log` for crashes, unhandled exceptions, or unexpected error logs.
   - On macOS desktop sessions where screen capture is permitted, capture a verification screenshot:
     ```bash
     screencapture -x /tmp/agentpet-verify/verify-$(date +%Y%m%d-%H%M%S).png || true
     ```
   - Always terminate and reap the temporary test process cleanly when done:
     ```bash
     kill "$APP_PID" 2>/dev/null || true
     wait "$APP_PID" 2>/dev/null || true
     ```

4. **Output Verification Evidence Table**
   - End with a concise Markdown table listing every verification step, exact command run, observed exit code / result, and log or screenshot file path. If any environment constraint prevented a step (e.g., headless runner without screen-recording permission), state it explicitly rather than guessing.
