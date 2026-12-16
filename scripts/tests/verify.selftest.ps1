[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$verifyScript = Join-Path $repoRoot "scripts\verify.ps1"
$riskPolicySrc = Join-Path $repoRoot "engineering\risk-policy.json"
$budgetConfigSrc = Join-Path $repoRoot "engineering\budget.config.json"

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("edumatch-verify-selftest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Path $testRoot -Force | Out-Null

$summary = @()

function New-FixtureRepo([string]$Name) {
    $dir = Join-Path $testRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir "engineering") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir "scripts") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir "docs\specs") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir "matching-service\app") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir "matching-service\tests") -Force | Out-Null

    Copy-Item $riskPolicySrc (Join-Path $dir "engineering\risk-policy.json")
    Copy-Item $budgetConfigSrc (Join-Path $dir "engineering\budget.config.json")
    Copy-Item $verifyScript (Join-Path $dir "scripts\verify.ps1")

    @"
{
  "version": "1.0",
  "disabled": false,
  "required_database_env": "EDUMATCH_STAGING_DB_URL",
  "checks": [
    {
      "id": "typecheck",
      "kind": "typecheck",
      "required": true,
      "min_risk": "R1",
      "path_prefixes": ["matching-service/", "backend-java/", "src/"],
      "workdir": "matching-service",
      "command": "python -m compileall -q app tests"
    },
    {
      "id": "unit-tests",
      "kind": "unit",
      "required": true,
      "min_risk": "R1",
      "path_prefixes": ["matching-service/", "backend-java/", "src/"],
      "workdir": "matching-service",
      "test_glob": "tests/test_*.py",
      "command": "python -m unittest discover -s tests -p test_unit_*.py"
    },
    {
      "id": "integration-tests",
      "kind": "integration",
      "required": true,
      "min_risk": "R2",
      "path_prefixes": ["matching-service/", "backend-java/", "src/"],
      "workdir": "matching-service",
      "test_glob": "tests/test_int_*.py",
      "command": "python -m unittest discover -s tests -p test_int_*.py"
    }
  ]
}
"@ | Set-Content -Path (Join-Path $dir "engineering\verify.config.json") -Encoding UTF8

    "# Spec TASK-001`n- AC-01: add(2, 3) == 5" | Set-Content -Path (Join-Path $dir "docs\specs\TASK-001.md") -Encoding UTF8
    "def add(a, b):`n    return a + b`n" | Set-Content -Path (Join-Path $dir "matching-service\app\calc.py") -Encoding UTF8
    @"
import unittest
from app.calc import add

class TestCalcUnit(unittest.TestCase):
    def test_add(self):
        self.assertEqual(add(2, 3), 5)
"@ | Set-Content -Path (Join-Path $dir "matching-service\tests\test_unit_calc.py") -Encoding UTF8

    @"
import unittest
from app.calc import add

class TestCalcIntegration(unittest.TestCase):
    def test_add_flow(self):
        self.assertEqual(add(10, 20), 30)
"@ | Set-Content -Path (Join-Path $dir "matching-service\tests\test_int_calc.py") -Encoding UTF8

    ".agents/evidence/`n__pycache__/`n*.pyc" | Set-Content -Path (Join-Path $dir ".gitignore") -Encoding UTF8

    & git -C $dir init -b main 2>&1 | Out-Null
    & git -C $dir config user.email "selftest@edumatch.local"
    & git -C $dir config user.name "SelfTest"
    & git -C $dir add -A 2>&1 | Out-Null
    & git -C $dir commit -m "init fixture" 2>&1 | Out-Null
    return $dir
}

function Invoke-Verify([string]$Dir, [string[]]$ArgsList) {
    $allArgs = @("-NoProfile", "-File", (Join-Path $Dir "scripts\verify.ps1"), "-RepoRoot", $Dir) + $ArgsList
    $out = & pwsh @allArgs 2>&1
    $code = $LASTEXITCODE
    $evPath = Join-Path $Dir ".agents\evidence\latest.json"
    $ev = if (Test-Path $evPath) { Get-Content $evPath -Raw | ConvertFrom-Json } else { $null }
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = ($out | ForEach-Object { $_.ToString() }) -join "`n"
        Evidence = $ev
    }
}

function Record-Result([string]$Id, [string]$Desc, [bool]$Passed, [string]$Detail) {
    $script:summary += [PSCustomObject]@{
        ID     = $Id
        Test   = $Desc
        Result = if ($Passed) { "PASS" } else { "FAIL" }
        Detail = $Detail
    }
    $tag = if ($Passed) { "[PASS]" } else { "[FAIL]" }
    Write-Output "$tag $Id - $Desc :: $Detail"
}

try {
    # V01: Valid code & tests -> PASS
    $f1 = New-FixtureRepo "v01"
    "def add(a, b):`n    return a + b  # valid edit`n" | Set-Content -Path (Join-Path $f1 "matching-service\app\calc.py") -Encoding UTF8
    $r1 = Invoke-Verify $f1 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-001.md")
    $ok1 = ($r1.ExitCode -eq 0) -and ($r1.Evidence.status -eq "PASS") -and ($r1.Evidence.workspace_hash -like "sha256:*") -and ($r1.Evidence.spec_hash -like "sha256:*")
    Record-Result "V01" "Valid code and tests -> PASS" $ok1 "exit=$($r1.ExitCode), status=$($r1.Evidence.status), passed=$($r1.Evidence.checks_passed)"

    # V02: Typecheck / syntax error -> FAIL
    $f2 = New-FixtureRepo "v02"
    "def add(a, b`n    return a + b`n" | Set-Content -Path (Join-Path $f2 "matching-service\app\calc.py") -Encoding UTF8
    $r2 = Invoke-Verify $f2 @("-DeclaredRisk", "R2")
    $ok2 = ($r2.ExitCode -eq 1) -and ($r2.Evidence.status -eq "FAIL")
    Record-Result "V02" "Typecheck/compile error -> FAIL" $ok2 "exit=$($r2.ExitCode), status=$($r2.Evidence.status)"

    # V03: Unit test failure -> FAIL
    $f3 = New-FixtureRepo "v03"
    "def add(a, b):`n    return a - b`n" | Set-Content -Path (Join-Path $f3 "matching-service\app\calc.py") -Encoding UTF8
    $r3 = Invoke-Verify $f3 @("-DeclaredRisk", "R1")
    $ok3 = ($r3.ExitCode -eq 1) -and ($r3.Evidence.status -eq "FAIL")
    Record-Result "V03" "Unit test failure -> FAIL" $ok3 "exit=$($r3.ExitCode), status=$($r3.Evidence.status)"

    # V04: Integration test failure -> FAIL
    $f4 = New-FixtureRepo "v04"
    @"
import unittest
class TestCalcIntegration(unittest.TestCase):
    def test_fail_int(self):
        self.assertEqual(1, 2)
"@ | Set-Content -Path (Join-Path $f4 "matching-service\tests\test_int_calc.py") -Encoding UTF8
    $r4 = Invoke-Verify $f4 @("-DeclaredRisk", "R2")
    $ok4 = ($r4.ExitCode -eq 1) -and ($r4.Evidence.status -eq "FAIL")
    Record-Result "V04" "Integration test failure -> FAIL" $ok4 "exit=$($r4.ExitCode), status=$($r4.Evidence.status)"

    # V05: Missing required database env -> BLOCKED
    $f5 = New-FixtureRepo "v05"
    $prevDb = [System.Environment]::GetEnvironmentVariable("EDUMATCH_STAGING_DB_URL")
    [System.Environment]::SetEnvironmentVariable("EDUMATCH_STAGING_DB_URL", $null)
    try {
        "def add(a, b):`n    return a + b`n" | Set-Content -Path (Join-Path $f5 "matching-service\app\calc.py") -Encoding UTF8
        $r5 = Invoke-Verify $f5 @("-DeclaredRisk", "R2", "-RequireDatabase")
        $ok5 = ($r5.ExitCode -eq 2) -and ($r5.Evidence.status -eq "BLOCKED")
        Record-Result "V05" "Missing required database -> BLOCKED" $ok5 "exit=$($r5.ExitCode), status=$($r5.Evidence.status)"
    } finally {
        [System.Environment]::SetEnvironmentVariable("EDUMATCH_STAGING_DB_URL", $prevDb)
    }

    # V06: No required tests found -> FAIL
    $f6 = New-FixtureRepo "v06"
    Remove-Item (Join-Path $f6 "matching-service\tests\test_unit_calc.py") -Force
    Remove-Item (Join-Path $f6 "matching-service\tests\test_int_calc.py") -Force
    $r6 = Invoke-Verify $f6 @("-DeclaredRisk", "R2")
    $ok6 = ($r6.ExitCode -eq 1) -and ($r6.Evidence.status -eq "FAIL")
    Record-Result "V06" "No required test files found -> FAIL" $ok6 "exit=$($r6.ExitCode), status=$($r6.Evidence.status)"

    # V07: Source modified after verify -> STALE
    $f7 = New-FixtureRepo "v07"
    "def add(a, b):`n    return a + b  # v1`n" | Set-Content -Path (Join-Path $f7 "matching-service\app\calc.py") -Encoding UTF8
    $r7a = Invoke-Verify $f7 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-001.md")
    "def add(a, b):`n    return a + b  # edited after verify`n" | Set-Content -Path (Join-Path $f7 "matching-service\app\calc.py") -Encoding UTF8
    $r7b = Invoke-Verify $f7 @("-CheckFreshness", "-SpecPath", "docs/specs/TASK-001.md")
    $ok7 = ($r7a.ExitCode -eq 0) -and ($r7b.ExitCode -eq 4) -and ($r7b.Output -match "VERIFY_STATUS=STALE")
    Record-Result "V07" "Source modified after verify -> STALE" $ok7 "initial=$($r7a.ExitCode), freshness=$($r7b.ExitCode)"

    # V08: Editing auth-service / payment while declaring R1 -> auto-elevated to R3
    $f8 = New-FixtureRepo "v08"
    New-Item -ItemType Directory -Path (Join-Path $f8 "backend-java\auth-service\src") -Force | Out-Null
    "// auth change" | Set-Content -Path (Join-Path $f8 "backend-java\auth-service\src\Auth.java") -Encoding UTF8
    $r8 = Invoke-Verify $f8 @("-DeclaredRisk", "R1")
    $ok8 = ($r8.Evidence.declared_risk -eq "R1") -and ($r8.Evidence.effective_risk -eq "R3")
    Record-Result "V08" "Auth/payment edit with R1 -> elevated to R3" $ok8 "declared=$($r8.Evidence.declared_risk), effective=$($r8.Evidence.effective_risk)"

    # V09: Builder modifies approved AC -> BLOCKED
    $f9 = New-FixtureRepo "v09"
    "# Spec TASK-001`n- AC-01: tampered!" | Set-Content -Path (Join-Path $f9 "docs\specs\TASK-001.md") -Encoding UTF8
    $r9 = Invoke-Verify $f9 @("-DeclaredRisk", "R2", "-SpecPath", "docs/specs/TASK-001.md")
    $ok9 = ($r9.ExitCode -eq 2) -and ($r9.Evidence.status -eq "BLOCKED")
    Record-Result "V09" "Builder modifies approved AC -> BLOCKED" $ok9 "exit=$($r9.ExitCode), status=$($r9.Evidence.status)"

    # V10: Builder disables verification -> BLOCKED
    $f10 = New-FixtureRepo "v10"
    '{"version":"1.0","disabled":true,"checks":[]}' | Set-Content -Path (Join-Path $f10 "engineering\verify.config.json") -Encoding UTF8
    $r10 = Invoke-Verify $f10 @("-DeclaredRisk", "R1")
    $ok10 = ($r10.ExitCode -eq 2) -and ($r10.Evidence.status -eq "BLOCKED")
    Record-Result "V10" "Builder disables verification -> BLOCKED" $ok10 "exit=$($r10.ExitCode), status=$($r10.Evidence.status)"

    # V11: Clean CI checkout with committed PR branch diff -> detects full diff
    $f11 = New-FixtureRepo "v11"
    & git -C $f11 checkout -b feat/ci-test 2>&1 | Out-Null
    "def add(a, b):`n    return a + b  # committed on PR branch`n" | Set-Content -Path (Join-Path $f11 "matching-service\app\calc.py") -Encoding UTF8
    & git -C $f11 add -A 2>&1 | Out-Null
    & git -C $f11 commit -m "feat: pr commit" 2>&1 | Out-Null
    $r11 = Invoke-Verify $f11 @("-Mode", "ci", "-BaseRef", "main", "-HeadRef", "HEAD", "-DeclaredRisk", "R2")
    $ok11 = ($r11.ExitCode -eq 0) -and ($r11.Evidence.changed_files -contains "matching-service/app/calc.py") -and ($r11.Evidence.checks_passed -ge 3)
    Record-Result "V11" "Clean CI checkout detects PR diff -> PASS" $ok11 "exit=$($r11.ExitCode), files=$($r11.Evidence.changed_files -join ','), passed=$($r11.Evidence.checks_passed)"

    # V12: Budget exceeded -> BUDGET_EXCEEDED
    $f12 = New-FixtureRepo "v12"
    "def add(a, b):`n    return a + b`n" | Set-Content -Path (Join-Path $f12 "matching-service\app\calc.py") -Encoding UTF8
    $r12 = Invoke-Verify $f12 @("-DeclaredRisk", "R1", "-ElapsedMinutes", "20", "-TokensUsed", "45000", "-FixRounds", "4")
    $ok12 = ($r12.ExitCode -eq 5) -and ($r12.Evidence.status -eq "BUDGET_EXCEEDED")
    Record-Result "V12" "Exceeding execution budget -> BUDGET_EXCEEDED" $ok12 "exit=$($r12.ExitCode), status=$($r12.Evidence.status)"

    $passedCount = @($summary | Where-Object { $_.Result -eq "PASS" }).Count
    $totalCount = $summary.Count
    Write-Output ""
    Write-Output "=== SELF-TEST SUMMARY: $passedCount / $totalCount PASSED ==="
    if ($passedCount -ne $totalCount) {
        exit 1
    }
    exit 0
} finally {
    if (Test-Path $testRoot) {
        Remove-Item -Recurse -Force $testRoot -ErrorAction SilentlyContinue
    }
}
