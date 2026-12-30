---
name: simplify
description: Review the current git diff (staged and unstaged) to simplify code, remove dead code, unused imports, single-use wrappers, duplicate logic, and noisy comments while enforcing AGENTS.md architectural boundaries without changing behavior.
---

# Simplify Current Changes

Use this workflow after completing a feature or refactor to tighten the current diff with zero behavior change.

## Steps

1. **Inspect all current changes**
   - Run `git status` and review both unstaged (`git diff`) and staged (`git diff --cached`) diffs.
   - List every modified or newly added file.

2. **Audit each changed file**
   - Remove dead code, unused imports, unused variables/parameters, unreachable branches, and pointless comments that merely restate what the code does.
   - Collapse over-engineered single-use wrappers or speculative abstractions that add indirection without clarity.
   - Merge repeated logic within the diff into small, focused helpers.
   - Enforce `AGENTS.md` architectural boundaries:
     - `Sources/AgentPetCore/` must not import `SwiftUI` / `AppKit` / `Cocoa` and must not reference `DispatchQueue.main` / `NSWindow` / `NSPanel` / `NSApplication` / `CGWindow`.
     - `Sources/AgentPetApp/` views stay thin, delegate business/protocol logic to Core, and avoid ad-hoc `Timer.scheduledTimer` / `DispatchQueue.main.asyncAfter` patches outside centralized Scheduler/Animator files.

3. **Apply minimal behavior-preserving simplifications**
   - Reduce line count and complexity without changing any public APIs, protocol wire formats, or runtime behavior.
   - Do not reformat or touch unrelated files.

4. **Verify and report**
   - Run `swift build` (and `swift test --filter AgentPetCoreTests` when Core or tests changed) to confirm everything builds and passes cleanly.
   - Report a concise checklist of removed/simplified items together with `git diff --stat`.
