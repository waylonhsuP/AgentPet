# AgentPet Engineering Rules

## 1. Architectural Boundaries

AgentPet isolates platform-agnostic core logic from the macOS desktop shell so `AgentPetCore` can be migrated cleanly to Rust Core + Swift/C# UI.

- **`Sources/AgentPetCore/` (Pure Core Layer)**
  - Contains only state machines, protocol/IPC parsers, transport orchestration, process/session detection, domain models, and data transformations.
  - **MUST NOT** import `SwiftUI`, `AppKit`, or `Cocoa`, and **MUST NOT** reference `DispatchQueue.main`, `NSWindow`, `NSPanel`, `NSApplication`, or `CGWindow`.
  - Expose pure value types (`struct` / `enum` / `Sendable` DTOs) and callback/stream interfaces instead of leaking macOS UI or window types into Core.

- **`Sources/AgentPetApp/` (Thin UI Layer)**
  - Contains only windows/panels, pixel rendering, animations, focus/IDE helpers, and status-bar/context menus.
  - Route delayed or periodic UI scheduling through a centralized Scheduler/Animator; do not scatter ad-hoc `Timer.scheduledTimer` or `DispatchQueue.main.asyncAfter` patches inside Views (unless explicitly unavoidable and marked with `// agy:allow-timer` plus justification).
  - Delegate business logic, protocol parsing, and I/O state management to `AgentPetCore`.

- **`Sources/AgentPetMCP/` (MCP Adapter)**
  - Thin, zero-dependency stdio JSON-RPC 2.0 adapter forwarding tool calls to the local control API. Keep business rules and authorization checks in `AgentPetCore`.

## 2. Coding & Delivery Discipline

- **Types First, Minimal Diff**: Confirm core data types and state transitions before writing logic. Change only what is needed—do not rewrite unrelated files, stack single-use abstraction layers, or leave dead code and redundant comments.
- **No Runtime Evidence, Not Done**: Non-trivial tasks must include concrete verification evidence in the final report (actual build/test command outputs, or `/verify-agentpet` smoke-test logs and screenshot paths). Never claim a change works without running it.
- **Escalate Repeated Mistakes via `/correct`**: When the same class of bug occurs a second time, do not merely add prose reminders to `AGENTS.md`—use `/correct` to convert it into a deterministic check (type constraint, `scripts/agy-stop-check.sh` guard, or unit/invariant test).
- **Simplify Before Wrapping Up**: After substantial features or refactors, run `/simplify` on the current `git diff` to prune dead code, redundant wrappers, and boundary leaks.
