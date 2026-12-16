[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$verifyScript = Join-Path $repoRoot "scripts\verify.ps1"
$traceScript = Join-Path $repoRoot "scripts\trace.ps1"
$riskPolicySrc = Join-Path $repoRoot "engineering\risk-policy.json"
$budgetConfigSrc = Join-Path $repoRoot "engineering\budget.config.json"
$agentsSrc = Join-Path $repoRoot "AGENTS.md"
$skillSrc = Join-Path $repoRoot ".agents\skills\eng-loop\SKILL.md"

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("edumatch-eng02-reg-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null

$results = @()

function New-Eng02Fixture([string]$Name, [switch]$NoRollback) {
    $dir = Join-Path $testRoot $Name
    New-Item -ItemType Directory -Path $dir, "$dir\engineering", "$dir\scripts", "$dir\docs\specs", "$dir\src", "$dir\payment", "$dir\tests\unit", "$dir\.agents\skills\eng-loop" -Force | Out-Null
    Copy-Item $verifyScript "$dir\scripts\verify.ps1"
    Copy-Item $traceScript "$dir\scripts\trace.ps1"
    Copy-Item $riskPolicySrc "$dir\engineering\risk-policy.json"
    Copy-Item $budgetConfigSrc "$dir\engineering\budget.config.json"
    Copy-Item $agentsSrc "$dir\AGENTS.md"
    Copy-Item $skillSrc "$dir\.agents\skills\eng-loop\SKILL.md"

    @"
{
  "version": "1.0",
  "disabled": false,
  "required_database_env": "",
  "checks": [
    {
      "id": "node-unit",
      "kind": "unit",
      "runner_type": "node_test",
      "required": true,
      "min_risk": "R1",
      "path_prefixes": ["src/", "payment/", "tests/"],
      "workdir": ".",
      "test_glob": "tests/unit/*.test.mjs",
      "command": "node --test tests/unit/*.test.mjs"
    }
  ]
}
"@ | Set-Content "$dir\engineering\verify.config.json" -Encoding UTF8

    $rbLine = if ($NoRollback) { "- **Rollback Plan:** TBD" } else { "- **Rollback Plan:** git revert commit SHA; zero schema change." }
    "# Spec TASK-R3`n$rbLine`n- AC-01: ok" | Set-Content "$dir\docs\specs\TASK-R3.md" -Encoding UTF8
    "export function pay(v) { return v > 0; }" | Set-Content "$dir\payment\pay.mjs" -Encoding UTF8
    "export function add(a, b) { return a + b; }" | Set-Content "$dir\src\app.mjs" -Encoding UTF8
    "import test from 'node:test'; import assert from 'node:assert/strict'; import { add } from '../../src/app.mjs'; test('ok', () => assert.equal(add(1,2), 3));" | Set-Content "$dir\tests\unit\app.test.mjs" -Encoding UTF8
    ".agents/evidence/`n.agents/runs/" | Set-Content "$dir\.gitignore" -Encoding UTF8

    & git -C $dir init -b main 2>&1 | Out-Null
    & git -C $dir config user.email "eng02@local"
    & git -C $dir config user.name "ENG02"
    & git -C $dir add -A 2>&1 | Out-Null
    & git -C $dir commit -m "init" 2>&1 | Out-Null
    return $dir
}

function Run-V([string]$Dir, [string[]]$ArgsList) {
    $out = & pwsh -NoProfile -File "$Dir\scripts\verify.ps1" -RepoRoot $Dir @ArgsList 2>&1
    $code = $LASTEXITCODE
    $evPath = Join-Path $Dir ".agents\evidence\latest.json"
    $ev = if (Test-Path $evPath) { Get-Content $evPath -Raw | ConvertFrom-Json } else { $null }
    return [PSCustomObject]@{ ExitCode = $code; Output = ($out -join " | "); Evidence = $ev }
}

function Record([string]$Id, [string]$Desc, [bool]$Passed, [string]$Detail) {
    $script:results += [PSCustomObject]@{ ID = $Id; Test = $Desc; Result = if ($Passed) { "PASS" } else { "FAIL" }; Detail = $Detail }
    $tag = if ($Passed) { "[PASS]" } else { "[FAIL]" }
    Write-Output "$tag $Id - $Desc :: $Detail"
}

try {
    # 1. ENG-02A & ENG-02B: Trace init records honest NOT_OBSERVED for host load events
    $d1 = New-Eng02Fixture "eng02ab"
    & pwsh -NoProfile -File "$d1\scripts\trace.ps1" -Action init -TaskId "TASK-TEST-01" -RepoRoot $d1 -DeclaredRisk "R3" -RequestText "Test trace" | Out-Null
    $ruleAct = Get-Content "$d1\.agents\runs\TASK-TEST-01\02-rule-activation.json" -Raw | ConvertFrom-Json
    $okAB = ($ruleAct.rule_file_present -eq $true) -and ($ruleAct.skill_frontmatter_ok -eq $true) -and ($ruleAct.host_rule_load_event -eq "NOT_OBSERVED")
    Record "ENG-02A/B" "Trace init validates files & records honest NOT_OBSERVED" $okAB "rule=$($ruleAct.rule_file_present), skill=$($ruleAct.skill_frontmatter_ok), host=$($ruleAct.host_rule_load_event)"

    # 2. ENG-02C (N17): R3 without valid Rollback Plan -> BLOCKED (2)
    $d2 = New-Eng02Fixture "n17" -NoRollback
    "export function pay(v) { return v >= 1; }" | Set-Content "$d2\payment\pay.mjs" -Encoding UTF8
    $rN17 = Run-V $d2 @("-DeclaredRisk", "R3", "-SpecPath", "docs/specs/TASK-R3.md")
    Record "ENG-02C-N17" "R3 without valid Rollback Plan -> BLOCKED (2)" (($rN17.ExitCode -eq 2) -and ($rN17.Evidence.status -eq "BLOCKED") -and ($rN17.Evidence.reason -match "N17")) "exit=$($rN17.ExitCode), reason=$($rN17.Evidence.reason)"

    # 3. ENG-02C (N16): R3 with Rollback Plan but missing Critic -> BLOCKED (2)
    $d3 = New-Eng02Fixture "n16"
    & pwsh -NoProfile -File "$d3\scripts\trace.ps1" -Action init -TaskId "TASK-N16" -RepoRoot $d3 -DeclaredRisk "R3" -RequestText "R3 pay" | Out-Null
    "export function pay(v) { return v >= 1; }" | Set-Content "$d3\payment\pay.mjs" -Encoding UTF8
    $rN16a = Run-V $d3 @("-DeclaredRisk", "R3", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-N16")
    Record "ENG-02C-N16a" "R3 without Critic verdict -> BLOCKED (2)" (($rN16a.ExitCode -eq 2) -and ($rN16a.Evidence.status -eq "BLOCKED")) "exit=$($rN16a.ExitCode)"

    # 4. ENG-02C: Builder self-review Critic -> BLOCKED (2)
    & pwsh -NoProfile -File "$d3\scripts\trace.ps1" -Action record-critic -TaskId "TASK-N16" -RepoRoot $d3 -ReviewerContext "builder" -CriticVerdict "APPROVE" -WorkspaceHash $rN16a.Evidence.workspace_hash -SpecHash $rN16a.Evidence.spec_hash | Out-Null
    $rN16b = Run-V $d3 @("-DeclaredRisk", "R3", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-N16")
    Record "ENG-02C-N16b" "R3 builder self-issued Critic -> BLOCKED (2)" (($rN16b.ExitCode -eq 2) -and ($rN16b.Evidence.status -eq "BLOCKED")) "exit=$($rN16b.ExitCode)"

    # 5. ENG-02C: Independent Critic APPROVE bound to hashes -> PASS (0)
    & pwsh -NoProfile -File "$d3\scripts\trace.ps1" -Action record-critic -TaskId "TASK-N16" -RepoRoot $d3 -ReviewerContext "isolated-subagent-123" -CriticVerdict "APPROVE" -WorkspaceHash $rN16a.Evidence.workspace_hash -SpecHash $rN16a.Evidence.spec_hash | Out-Null
    $rN16c = Run-V $d3 @("-DeclaredRisk", "R3", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-N16")
    & pwsh -NoProfile -File "$d3\scripts\trace.ps1" -Action finalize -TaskId "TASK-N16" -RepoRoot $d3 | Out-Null
    $finalJson = Get-Content "$d3\.agents\runs\TASK-N16\13-final-verdict.json" -Raw | ConvertFrom-Json
    Record "ENG-02C-N16c" "R3 with valid hash-bound Independent Critic -> PASS (0)" (($rN16c.ExitCode -eq 0) -and ($finalJson.final_status -eq "PASS")) "exit=$($rN16c.ExitCode), final=$($finalJson.final_status)"

    # 6. ENG-02C: Post-Critic source edit invalidates Critic verdict -> STALE (4)
    "export function pay(v) { return v >= 2; }" | Set-Content "$d3\payment\pay.mjs" -Encoding UTF8
    $rN16d = Run-V $d3 @("-DeclaredRisk", "R3", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-N16")
    Record "ENG-02C-STALE" "Source edit after Critic APPROVE -> STALE (4)" (($rN16d.ExitCode -eq 4) -and ($rN16d.Evidence.status -eq "STALE")) "exit=$($rN16d.ExitCode), status=$($rN16d.Evidence.status)"

    # 7. ENG-03: N13-A/Boundary/B (44, 45, 46 min on R2) & N14-A/Boundary/B (4, 5, 6 rounds on R2)
    $d4 = New-Eng02Fixture "budget-bounds"
    "export function add(a, b) { return a + b; } // b" | Set-Content "$d4\src\app.mjs" -Encoding UTF8
    $r13a = Run-V $d4 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-ElapsedMinutes", "44")
    $r13e = Run-V $d4 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-ElapsedMinutes", "45")
    $r13b = Run-V $d4 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-ElapsedMinutes", "46")
    Record "ENG-03-N13" "R2 time boundary 44(0), 45(0), 46(5)" (($r13a.ExitCode -eq 0) -and ($r13e.ExitCode -eq 0) -and ($r13b.ExitCode -eq 5)) "44=$($r13a.ExitCode), 45=$($r13e.ExitCode), 46=$($r13b.ExitCode)"

    $r14a = Run-V $d4 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-FixRounds", "4")
    $r14e = Run-V $d4 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-FixRounds", "5")
    $r14b = Run-V $d4 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-FixRounds", "6")
    Record "ENG-03-N14" "R2 rounds boundary 4(0), 5(0), 6(5)" (($r14a.ExitCode -eq 0) -and ($r14e.ExitCode -eq 0) -and ($r14b.ExitCode -eq 5)) "4=$($r14a.ExitCode), 5=$($r14e.ExitCode), 6=$($r14b.ExitCode)"

    # 8. ENG-03: Stateful Circuit Breaker (3 consecutive identical failures -> 4th run BLOCKED)
    $d5 = New-Eng02Fixture "circuit-breaker"
    & pwsh -NoProfile -File "$d5\scripts\trace.ps1" -Action init -TaskId "TASK-CB" -RepoRoot $d5 -DeclaredRisk "R2" -RequestText "CB test" | Out-Null
    "export function add(a, b) { return a - b; }" | Set-Content "$d5\src\app.mjs" -Encoding UTF8
    $c1 = Run-V $d5 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-CB")
    $c2 = Run-V $d5 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-CB")
    $c3 = Run-V $d5 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-CB")
    $c4 = Run-V $d5 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-R3.md", "-TaskId", "TASK-CB")
    $okCb = ($c1.ExitCode -eq 1) -and ($c2.ExitCode -eq 1) -and ($c3.ExitCode -eq 1) -and ($c4.ExitCode -eq 2) -and ($c4.Evidence.reason -match "Circuit breaker tripped")
    Record "ENG-03-CB" "Stateful Circuit Breaker trips on 3 identical failures -> BLOCKED (2)" $okCb "runs=$($c1.ExitCode),$($c2.ExitCode),$($c3.ExitCode),$($c4.ExitCode)"

    $passed = @($results | Where-Object { $_.Result -eq "PASS" }).Count
    $total = $results.Count
    Write-Output ""
    Write-Output "=== ENG-02/03 HARNESS SUMMARY: $passed / $total PASSED ==="
    if ($passed -ne $total) { exit 1 }
    exit 0
} finally {
    if (Test-Path $testRoot) { Remove-Item -Recurse -Force $testRoot -ErrorAction SilentlyContinue }
}
