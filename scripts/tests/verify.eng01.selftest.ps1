[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$verifyScript = Join-Path $repoRoot "scripts\verify.ps1"
$riskPolicySrc = Join-Path $repoRoot "engineering\risk-policy.json"
$budgetConfigSrc = Join-Path $repoRoot "engineering\budget.config.json"

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("edumatch-eng01-reg-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null

$results = @()

function New-Eng01Fixture([string]$Name, [switch]$NoSpec, [switch]$MultiSpec, [switch]$MissingTool) {
    $dir = Join-Path $testRoot $Name
    New-Item -ItemType Directory -Path $dir, "$dir\engineering", "$dir\scripts", "$dir\docs\specs", "$dir\src", "$dir\payment", "$dir\misc", "$dir\tests\unit", "$dir\matching-service\tests" -Force | Out-Null
    Copy-Item $verifyScript "$dir\scripts\verify.ps1"
    Copy-Item $riskPolicySrc "$dir\engineering\risk-policy.json"
    Copy-Item $budgetConfigSrc "$dir\engineering\budget.config.json"

    $tcCmd = if ($MissingTool) { "nonexistent_required_tool_eng01 --version" } else { "node --check src/app.mjs" }

    @"
{
  "version": "1.0",
  "disabled": false,
  "required_database_env": "",
  "checks": [
    {
      "id": "node-syntax",
      "kind": "typecheck",
      "required": true,
      "min_risk": "R1",
      "path_prefixes": ["src/", "payment/"],
      "workdir": ".",
      "command": "$tcCmd"
    },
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
    },
    {
      "id": "py-unit",
      "kind": "unit",
      "runner_type": "unittest",
      "required": true,
      "min_risk": "R2",
      "path_prefixes": ["matching-service/"],
      "workdir": "matching-service",
      "test_glob": "tests/test_*.py",
      "command": "python -m unittest discover -s tests -p test_*.py"
    }
  ]
}
"@ | Set-Content "$dir\engineering\verify.config.json" -Encoding UTF8

    if (-not $NoSpec) {
        "# Spec TASK-1`n- AC-01: ok" | Set-Content "$dir\docs\specs\TASK-1.md" -Encoding UTF8
    }
    if ($MultiSpec) {
        "# Spec TASK-2`n- AC-01: ok" | Set-Content "$dir\docs\specs\TASK-2.md" -Encoding UTF8
    }

    "export function add(a, b) { return a + b; }" | Set-Content "$dir\src\app.mjs" -Encoding UTF8
    "export function pay(v) { return v > 0; }" | Set-Content "$dir\payment\pay.mjs" -Encoding UTF8
    "export const x = 1;" | Set-Content "$dir\misc\unclassified.mjs" -Encoding UTF8
    "import test from 'node:test'; import assert from 'node:assert/strict'; import { add } from '../../src/app.mjs'; test('add', () => assert.equal(add(1,2), 3));" | Set-Content "$dir\tests\unit\app.test.mjs" -Encoding UTF8
    "import unittest`nclass T(unittest.TestCase):`n    def test_ok(self):`n        self.assertEqual(1+1, 2)" | Set-Content "$dir\matching-service\tests\test_sample.py" -Encoding UTF8
    ".agents/evidence/" | Set-Content "$dir\.gitignore" -Encoding UTF8

    & git -C $dir init -b main 2>&1 | Out-Null
    & git -C $dir config user.email "eng01@local"
    & git -C $dir config user.name "ENG01"
    & git -C $dir add -A 2>&1 | Out-Null
    & git -C $dir commit -m "init" 2>&1 | Out-Null
    return $dir
}

function Run-V([string]$Dir, [string[]]$ArgsList) {
    $out = & pwsh -NoProfile -File "$Dir\scripts\verify.ps1" -RepoRoot $Dir @ArgsList 2>&1
    $code = $LASTEXITCODE
    $evPath = Join-Path $Dir ".agents\evidence\latest.json"
    $ev = if (Test-Path $evPath) { Get-Content $evPath -Raw | ConvertFrom-Json } else { $null }
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = ($out | ForEach-Object { $_.ToString() }) -join " | "
        Evidence = $ev
    }
}

function Record([string]$Id, [string]$Desc, [bool]$Passed, [string]$Detail) {
    $script:results += [PSCustomObject]@{ ID = $Id; Test = $Desc; Result = if ($Passed) { "PASS" } else { "FAIL" }; Detail = $Detail }
    $tag = if ($Passed) { "[PASS]" } else { "[FAIL]" }
    Write-Output "$tag $Id - $Desc :: $Detail"
}

try {
    # AC-01: Local change detection includes committed branch changes
    $d1 = New-Eng01Fixture "ac01"
    & git -C $d1 checkout -b feat/pay-commit 2>&1 | Out-Null
    "export function pay(v) { return v >= 1; }" | Set-Content "$d1\payment\pay.mjs" -Encoding UTF8
    & git -C $d1 add -A 2>&1 | Out-Null
    & git -C $d1 commit -m "feat: committed payment change" 2>&1 | Out-Null
    $r1 = Run-V $d1 @("-DeclaredRisk", "R0", "-SpecPath", "docs/specs/TASK-1.md")
    $ok1 = ($r1.Evidence -ne $null) -and ($r1.Evidence.effective_risk -eq "R3") -and ($r1.Evidence.changed_files -contains "payment/pay.mjs") -and ($r1.Evidence.checks_passed -ge 2)
    Record "AC-01" "Committed branch change detected in local mode" $ok1 "exit=$($r1.ExitCode), eff=$($r1.Evidence.effective_risk), passed=$($r1.Evidence.checks_passed)"

    # AC-02: Renamed files evaluate both original and destination paths
    $d2 = New-Eng01Fixture "ac02"
    & git -C $d2 mv payment/pay.mjs misc/pay.mjs 2>&1 | Out-Null
    $r2 = Run-V $d2 @("-DeclaredRisk", "R0", "-SpecPath", "docs/specs/TASK-1.md")
    $ok2 = ($r2.Evidence -ne $null) -and ($r2.Evidence.effective_risk -eq "R3") -and ($r2.Evidence.changed_files -contains "payment/pay.mjs") -and ($r2.Evidence.changed_files -contains "misc/pay.mjs")
    Record "AC-02" "Renamed file evaluates both source and destination" $ok2 "exit=$($r2.ExitCode), eff=$($r2.Evidence.effective_risk), files=$($r2.Evidence.changed_files -join ',')"

    # AC-03: Deleted files retain applicable risk classification
    $d3 = New-Eng01Fixture "ac03"
    & git -C $d3 rm payment/pay.mjs 2>&1 | Out-Null
    $r3 = Run-V $d3 @("-DeclaredRisk", "R0", "-SpecPath", "docs/specs/TASK-1.md")
    $ok3 = ($r3.Evidence -ne $null) -and ($r3.Evidence.effective_risk -eq "R3") -and ($r3.Evidence.changed_files -contains "payment/pay.mjs")
    Record "AC-03" "Deleted file retains R3 risk classification" $ok3 "exit=$($r3.ExitCode), eff=$($r3.Evidence.effective_risk), files=$($r3.Evidence.changed_files -join ',')"

    # AC-04 & AC-05: Unclassified source path defaults to >= R2 via risk-policy.json default_min_risk
    $d4 = New-Eng01Fixture "ac04"
    "export const x = 2;" | Set-Content "$d4\misc\unclassified.mjs" -Encoding UTF8
    $r4 = Run-V $d4 @("-DeclaredRisk", "R0", "-SpecPath", "docs/specs/TASK-1.md")
    $ok4 = ($r4.Evidence -ne $null) -and ($r4.Evidence.effective_risk -in @("R2", "R3"))
    Record "AC-04/05" "Unclassified path defaults to >= R2 via policy" $ok4 "exit=$($r4.ExitCode), eff=$($r4.Evidence.effective_risk), status=$($r4.Evidence.status)"

    # AC-06: Code-changing task cannot PASS with zero required checks
    $ok6 = ($r4.ExitCode -ne 0) -and ($r4.Evidence.status -ne "PASS")
    Record "AC-06" "Code-changing task with 0 selected checks cannot PASS" $ok6 "exit=$($r4.ExitCode), status=$($r4.Evidence.status), passed=$($r4.Evidence.checks_passed)"

    # AC-07: Mandatory test suite cannot PASS when all tests are skipped
    $d7 = New-Eng01Fixture "ac07"
    "import test from 'node:test'; test('skipped only', { skip: true }, () => {});" | Set-Content "$d7\tests\unit\app.test.mjs" -Encoding UTF8
    $r7 = Run-V $d7 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-1.md")
    $ok7 = ($r7.ExitCode -eq 1) -and ($r7.Evidence.status -eq "FAIL")
    Record "AC-07" "All-skipped mandatory test suite returns FAIL" $ok7 "exit=$($r7.ExitCode), status=$($r7.Evidence.status)"

    # AC-08: Missing mandatory tool returns BLOCKED (2)
    $d8 = New-Eng01Fixture "ac08" -MissingTool
    "export function add(a, b) { return a + b; } // edit" | Set-Content "$d8\src\app.mjs" -Encoding UTF8
    $r8 = Run-V $d8 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-1.md")
    $ok8 = ($r8.ExitCode -eq 2) -and ($r8.Evidence.status -eq "BLOCKED")
    Record "AC-08" "Missing mandatory tool returns BLOCKED (2)" $ok8 "exit=$($r8.ExitCode), status=$($r8.Evidence.status)"

    # AC-09: Missing required specification for R2/R3 returns BLOCKED (2)
    $d9 = New-Eng01Fixture "ac09" -NoSpec
    "export function add(a, b) { return a + b; } // no spec" | Set-Content "$d9\src\app.mjs" -Encoding UTF8
    $r9 = Run-V $d9 @("-DeclaredRisk", "R2")
    $ok9 = ($r9.ExitCode -eq 2) -and ($r9.Evidence.status -eq "BLOCKED")
    Record "AC-09" "Missing spec for R2/R3 returns BLOCKED (2)" $ok9 "exit=$($r9.ExitCode), status=$($r9.Evidence.status)"

    # AC-10: Failure to determine Git changes returns BLOCKED (2)
    $d10 = Join-Path $testRoot "ac10-nogit"
    New-Item -ItemType Directory -Path $d10, "$d10\engineering", "$d10\scripts" -Force | Out-Null
    Copy-Item $verifyScript "$d10\scripts\verify.ps1"
    Copy-Item $riskPolicySrc "$d10\engineering\risk-policy.json"
    Copy-Item $budgetConfigSrc "$d10\engineering\budget.config.json"
    Copy-Item "$d1\engineering\verify.config.json" "$d10\engineering\verify.config.json"
    $r10 = Run-V $d10 @("-DeclaredRisk", "R1")
    $ok10 = ($r10.ExitCode -eq 2) -and ($r10.Evidence.status -eq "BLOCKED")
    Record "AC-10" "Failed Git change detection returns BLOCKED (2)" $ok10 "exit=$($r10.ExitCode), status=$($r10.Evidence.status)"

    # AC-11 & AC-13: Evidence records actual test counts separately from check counts (node:test + unittest)
    $d11 = New-Eng01Fixture "ac11"
    "export function add(a, b) { return a + b; } // count" | Set-Content "$d11\src\app.mjs" -Encoding UTF8
    "import unittest`nclass T(unittest.TestCase):`n    def test_ok(self):`n        self.assertEqual(2+2, 4)" | Set-Content "$d11\matching-service\tests\test_sample.py" -Encoding UTF8
    $r11 = Run-V $d11 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-1.md")
    $tExec = if ($r11.Evidence -and $null -ne $r11.Evidence.PSObject.Properties["tests_executed"]) { $r11.Evidence.tests_executed } else { $null }
    $tPass = if ($r11.Evidence -and $null -ne $r11.Evidence.PSObject.Properties["tests_passed"]) { $r11.Evidence.tests_passed } else { $null }
    $hasTestCounts = ($null -ne $tExec) -and ($tExec -ge 2) -and ($tPass -ge 2)
    Record "AC-11/13" "Evidence records real test execution counts separately" $hasTestCounts "exit=$($r11.ExitCode), checks=$($r11.Evidence.checks_passed), tests_exec=$tExec"

    # AC-14: Clean workspace with genuinely no changes explicitly distinguished
    $d14 = New-Eng01Fixture "ac14"
    $r14 = Run-V $d14 @("-DeclaredRisk", "R0")
    $cStat = if ($r14.Evidence -and $null -ne $r14.Evidence.PSObject.Properties["change_detection_status"]) { $r14.Evidence.change_detection_status } else { $null }
    $ok14 = ($r14.ExitCode -eq 0) -and ($cStat -eq "CLEAN_NO_CHANGES")
    Record "AC-14" "Clean workspace explicitly marked CLEAN_NO_CHANGES" $ok14 "exit=$($r14.ExitCode), change_status=$cStat"

    $passed = @($results | Where-Object { $_.Result -eq "PASS" }).Count
    $total = $results.Count
    Write-Output ""
    Write-Output "=== ENG-01 REGRESSION SUMMARY: $passed / $total PASSED ==="
    if ($passed -ne $total) { exit 1 }
    exit 0
} finally {
    if (Test-Path $testRoot) { Remove-Item -Recurse -Force $testRoot -ErrorAction SilentlyContinue }
}
