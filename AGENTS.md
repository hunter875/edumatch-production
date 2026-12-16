# EduMatch Engineering Invariants

1. **Risk Classification (`R0`–`R3`)**: `EffectiveRisk = Max(DeclaredRisk, engineering/risk-policy.json)`. High risk always overrides MVP mode.
   - `R0` (docs/md): full diff audit (`staged + unstaged + untracked`).
   - `R1` (UI/copy/CSS): build + smoke test.
   - `R2` (CRUD/API/matching/frontend logic): `scripts/verify.ps1` (static + regression + integration).
   - `R3` (auth, payment, db/migrations, gateway, infra, verification/CI): full `verify.ps1` + Isolated Critic + rollback plan.
2. **Tamper Protection**: Builder MUST NOT modify `engineering/**`, `scripts/verify*`, `.github/workflows/**`, or approved `docs/specs/**` without a dedicated policy-review PR (`-AllowPolicyChange`). Never weaken assertions or skip tests to pass.
3. **No Self-Certification**: Only `VERIFY_STATUS=PASS` with fresh `.agents/evidence/latest.json` (`verify.ps1 -CheckFreshness` = `0`) may be reported as complete. Terminal states: `PASS`, `FAIL`, `BLOCKED`, `PARTIAL`, `STALE`, `BUDGET_EXCEEDED`.
4. **Execution Budget**: Stop and report `BLOCKED` or `BUDGET_EXCEEDED` on 3 identical consecutive failures (re-analyze root cause), 3 rounds without progress (switch approach), 5 failed rounds, or exceeding `engineering/budget.config.json`.
5. **Zero Scope Creep & Data Safety**: Out-of-scope bugs/ideas go to local `BACKLOG.md` (auto-publish to external trackers is OFF during pilot). Never send client logs, credentials, or source to external services without opt-in.
6. **Cloud Safety (AWS)**: Never start/stop EC2, mutate IAM/SG, or delete cloud data without explicit user approval.
