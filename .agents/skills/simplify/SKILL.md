---
name: simplify
description: Review the current git diff (staged and unstaged) to simplify code, remove dead code/unused imports, eliminate redundant abstractions, and enforce AGENTS.md architectural boundaries without changing behavior.
---

# Simplify Current Changes

Use this workflow after completing a feature or refactor to tighten the diff without altering external behavior.

## Steps

1. **Inspect all current changes**
   - Run `git status` and review both unstaged (`git diff`) and staged (`git diff --cached`) diffs.
   - Identify every modified or newly added file.

2. **Audit each changed file**
   - Remove unused imports, dead variables/functions, unreachable branches, and redundant defensive checks.
   - Inline over-engineered single-use wrappers or speculative abstractions that add indirection without clarity.
   - Deduplicate repeated logic within the diff into small, focused helpers.
   - Check architectural boundaries defined in `AGENTS.md`:
     - `Sources/AgentPetCore/` must not import `SwiftUI`, `AppKit`, or `Cocoa`, and should expose pure value types and callbacks/streams.
     - `Sources/AgentPetApp/` views should stay thin and delegate business logic / I/O state management to `AgentPetCore`.

3. **Simplify with zero behavior change**
   - Apply targeted edits that reduce line count and cognitive complexity while preserving 100% of external APIs and runtime behavior.
   - Keep the diff minimal—do not reformat or refactor unrelated files.

4. **Verify and summarize**
   - Run `swift build` (and `swift test` if tests or tested core logic were modified) to confirm everything compiles and passes cleanly.
   - Report a concise summary of what was removed/simplified alongside `git diff --stat`.
