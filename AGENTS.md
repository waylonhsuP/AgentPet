# AgentPet Engineering Rules

## 1. Architectural Boundaries

AgentPet separates platform-agnostic core logic from the desktop UI shell so the core can be extracted or ported cleanly (e.g. Rust Core + Swift / C# UI).

- **`Sources/AgentPetCore/` (Core Layer)**
  - Contains only pure state machines, protocol/IPC parsers, transport orchestration, process/session detection, domain models, and data transformations.
  - **MUST NOT** `import SwiftUI`, `import AppKit`, or `import Cocoa`.
  - Expose clean value types (`struct` / `enum` / `Sendable` DTOs) and callback/stream interfaces rather than leaking macOS-specific UI or window types into Core.

- **`Sources/AgentPetApp/` (Thin UI Layer)**
  - Contains only windows/panels, SwiftUI views, pixel rendering, animations, focus/IDE helpers, and status-bar/context menus.
  - **MUST NOT** embed complex business logic, protocol parsing, or I/O state management directly inside Views; delegate state transitions and side effects to `AgentPetCore`.

- **`Sources/AgentPetMCP/` (MCP Adapter)**
  - Thin, zero-dependency stdio JSON-RPC 2.0 adapter forwarding tool calls to AgentPet's local control API. Keep business rules and authorization checks in `AgentPetCore`.

## 2. Code Quality Standards

- **Minimal Diff**: Change only what is required for the task. Do not rewrite unrelated files, reformat untouched code, or introduce speculative abstraction layers.
- **Keep Units Small & Clean**: When a file or function grows overly long or repeats logic across call sites, extract a focused shared helper. Remove unused imports, dead code, and redundant defensive branches.
- **Verify Before Finishing**: Any code change must pass `swift build` before completion; when changes touch tested modules or tests, also run `swift test`.

## 3. Simplification Workflow

- After completing a substantial feature or refactor, invoke `/simplify` to review the current `git diff`, remove dead code or unnecessary indirection, verify architectural boundaries, and confirm `swift build` passes without altering external behavior.
