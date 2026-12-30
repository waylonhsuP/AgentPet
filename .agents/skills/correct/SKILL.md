---
name: correct
description: Convert a recurring bug or review failure into a permanent deterministic safeguard (type constraint, scripts/agy-stop-check.sh guard, or unit/invariant test) with mandatory red-then-green verification instead of adding prose reminders to AGENTS.md.
---

# Turn Recurring Mistakes into Deterministic Guardrails

Invoke this skill whenever the same class of mistake happens a second time. Prefer machine-enforced checks over prose reminders.

## Steps

1. **Diagnose root cause and choose the strongest enforcement layer**
   Evaluate enforcement options in strict priority order:
   1. **Type / architectural constraint** (make the invalid state unrepresentable at compile time).
   2. **Deterministic hook check** in `scripts/agy-stop-check.sh` (static regex/structural check that blocks completion with `"decision": "continue"`).
   3. **Unit / fixture / invariant test** in `Tests/AgentPetCoreTests/` (fails under `swift test`).
   4. **Prose rule in `AGENTS.md`** — only as a last resort when no automated check is feasible.

2. **Implement the safeguard**
   - Add the minimal, focused constraint, hook rule, or test directly targeting the root cause.
   - Keep false positives low (scope rules cleanly and document any explicit escape hatch if needed).

3. **Mandatory Red-Light Verification (prove the check catches the bug)**
   - Introduce a temporary minimal change that intentionally violates the new rule or reproduces the bug.
   - Run the check (e.g., `echo '{"cwd": "'"$(pwd)"'"}' | (cd .agents && bash ../scripts/agy-stop-check.sh)` or `swift test --filter ...`) and confirm it **actually fails / blocks** with the expected diagnostic message.

4. **Revert temporary violation & Green-Light Verification**
   - Cleanly revert the temporary violation (`git checkout -- <file>` or remove the temp file).
   - Re-run the exact same check and confirm it **passes cleanly** (`{}` or exit code `0`).

5. **Report evidence**
   - Summarize the root cause, the newly added check/test, and both the **red-light** (blocked/failed) and **green-light** (passed) command outputs.
