---
name: eng-loop
description: >-
  Executable 5-stage engineering, verification, cloud bug-hunting, and compound learning loop for EduMatch.
  Use for feature work, bug fixes, AWS staging bug-hunting, and independent code/spec reviews.
---

# EduMatch Engineering Loop (`eng-loop`)

## 1. Frame, Risk & Immutable AC
- Classify `DeclaredRisk` (`R0`–`R3`); actual risk is enforced by `engineering/risk-policy.json`.
- For `R2`–`R3`, create a spec in `docs/specs/<TASK-ID>.md` using `templates/spec-ac.md` with immutable Acceptance Criteria (`AC-01`, `AC-02`, ...).
- Compare 2 options **only when** a meaningful architecture/performance trade-off exists.

## 2. Scoped Execution (Branch/Worktree + TDD)
- Preserve all uncommitted user changes; work on a feature branch when on `main`.
- For `R2`–`R3` business bugs: write a failing regression test first (Red) -> minimal fix (Green) -> refactor.
- Respect `engineering/budget.config.json` (3 same errors -> re-analyze; 3 stalled rounds -> switch approach; 5 failed rounds -> stop & report `BLOCKED`).

## 3. Unified Verification & Cloud/UI Checks
- Run `pwsh -NoProfile -File .\scripts\verify.ps1 -DeclaredRisk <R*> [-SpecPath docs/specs/<ID>.md]`.
- For UI changes (`R1`–`R3`): verify via browser against baseline (no unexpected console/network errors; validation tests may expect HTTP 400/422), Desktop + Mobile screenshots. Stay within EduMatch's agreed design system.
- Confirm freshness before reporting: `pwsh -NoProfile -File .\scripts\verify.ps1 -CheckFreshness [-SpecPath ...]`.

## 4. Isolated Independent Critic (`R2`–`R3`)
- Run Critic in a **fresh subagent context** receiving ONLY: `docs/specs/<ID>.md`, full diff (`staged + unstaged + untracked` or CI `base...head`), `.agents/evidence/latest.json`, and directly relevant source files.
- Critic MUST verify both implementation **and tests** against original AC.
- **0 findings is valid.** Every reported finding MUST include:
  1. `Location` (`file:line` or endpoint)
  2. `Trigger Condition`
  3. `Real Impact`
  4. `Verifiable Evidence / Reasoning`
  5. `Severity` (`P0`/`P1`/`P2`)
  6. `Confidence` (`High`/`Medium`/`Low`)

## 5. Triage, Cloud Bug-Hunt & Knowledge Routing
- In-scope `P0`/`P1`: fix + regression test + re-verify.
- Out-of-scope bugs / `P2` / cloud audit findings: append structured draft (`templates/issue-draft.md`) to `BACKLOG.md` (`Root Cause: TBD` allowed).
- Route verified lessons to the right layer:
  - Business bug -> Regression test
  - Automatable rule -> Linter / `scripts/verify.ps1`
  - Procedure -> `.agents/skills/eng-loop/SKILL.md`
  - Architecture choice -> `docs/adr/`
  - Hard invariant -> `AGENTS.md`
  - Unautomatable heuristic -> `LESSONS.md` (prune periodically; do not log user preference changes).
- Log pilot tasks into `.agents/metrics/pilot-log.csv`.
