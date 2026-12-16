[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [ValidateSet("R0", "R1", "R2", "R3")]
    [string]$DeclaredRisk = "R1",
    [ValidateSet("local", "ci", "cloud")]
    [string]$Mode = "local",
    [string]$BaseRef = "",
    [string]$HeadRef = "HEAD",
    [string]$SpecPath = "",
    [string]$TaskId = "",
    [string]$CriticVerdictPath = "",
    [switch]$AllowPolicyChange,
    [switch]$CheckFreshness,
    [switch]$RequireDatabase,
    [switch]$RunAllChecks,
    [double]$ElapsedMinutes = 0,
    [int]$TokensUsed = -1,
    [int]$FixRounds = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Exit code contract
$EXIT_CODES = @{
    "PASS"            = 0
    "FAIL"            = 1
    "BLOCKED"         = 2
    "PARTIAL"         = 3
    "STALE"           = 4
    "BUDGET_EXCEEDED" = 5
}

$RISK_RANK = @{ "R0" = 0; "R1" = 1; "R2" = 2; "R3" = 3 }
$RANK_RISK = @{ 0 = "R0"; 1 = "R1"; 2 = "R2"; 3 = "R3" }

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
} else {
    $RepoRoot = (Resolve-Path $RepoRoot).Path
}

function Convert-GlobToRegex([string]$Pattern) {
    $norm = $Pattern.Replace("\", "/")
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("^")
    $i = 0
    while ($i -lt $norm.Length) {
        if ($i + 2 -lt $norm.Length -and $norm.Substring($i, 3) -eq "**/") {
            [void]$sb.Append("(?:.*/)?")
            $i += 3
        } elseif ($i + 1 -lt $norm.Length -and $norm.Substring($i, 2) -eq "**") {
            [void]$sb.Append(".*")
            $i += 2
        } elseif ($norm[$i] -eq '*') {
            [void]$sb.Append("[^/]*")
            $i++
        } elseif ($norm[$i] -eq '?') {
            [void]$sb.Append("[^/]")
            $i++
        } else {
            [void]$sb.Append([regex]::Escape($norm[$i]))
            $i++
        }
    }
    [void]$sb.Append("$")
    return $sb.ToString()
}

function Test-GlobMatch([string]$Path, [string]$Pattern) {
    $normPath = $Path.Replace("\", "/").TrimStart("./")
    $regex = Convert-GlobToRegex $Pattern
    return [regex]::IsMatch($normPath, $regex, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Get-StringSha256([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        return "sha256:" + ([System.BitConverter]::ToString($hash).Replace("-", "").ToLowerInvariant())
    } finally {
        $sha.Dispose()
    }
}

function Get-FileSha256Hex([string]$FullPath) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::OpenRead($FullPath)
    try {
        $hash = $sha.ComputeHash($stream)
        return ([System.BitConverter]::ToString($hash).Replace("-", "").ToLowerInvariant())
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Invoke-Git([string[]]$GitArgs) {
    $output = & git -C $RepoRoot @GitArgs 2>&1
    $code = $LASTEXITCODE
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = @($output | ForEach-Object { $_.ToString() })
    }
}

function Is-EvidenceExcluded([string]$RelPath) {
    $norm = $RelPath.Replace("\", "/").TrimStart("./")
    return (Test-GlobMatch $norm ".agents/evidence/**") -or (Test-GlobMatch $norm ".agents/metrics/**") -or (Test-GlobMatch $norm ".agents/runs/**")
}

function Add-PathsFromNameStatus([string[]]$Lines, [System.Collections.Generic.HashSet[string]]$TargetSet) {
    foreach ($line in $Lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line -split "`t"
        if ($parts.Count -ge 3 -and ($parts[0].StartsWith("R") -or $parts[0].StartsWith("C"))) {
            # Rename or Copy: include BOTH original and destination paths (AC-02)
            foreach ($p in @($parts[1], $parts[2])) {
                $norm = $p.Replace("\", "/").Trim()
                if (-not [string]::IsNullOrWhiteSpace($norm) -and -not (Is-EvidenceExcluded $norm)) {
                    [void]$TargetSet.Add($norm)
                }
            }
        } elseif ($parts.Count -ge 2) {
            # Added, Modified, Deleted, Type-changed (AC-03)
            $norm = $parts[1].Replace("\", "/").Trim()
            if (-not [string]::IsNullOrWhiteSpace($norm) -and -not (Is-EvidenceExcluded $norm)) {
                [void]$TargetSet.Add($norm)
            }
        }
    }
}

function Get-WorkspaceHash() {
    $tracked = Invoke-Git @("ls-files")
    $untracked = Invoke-Git @("ls-files", "--others", "--exclude-standard")
    $all = New-Object System.Collections.Generic.HashSet[string]
    foreach ($line in ($tracked.Output + $untracked.Output)) {
        if (-not [string]::IsNullOrWhiteSpace($line)) {
            $norm = $line.Replace("\", "/").Trim()
            if (-not (Is-EvidenceExcluded $norm)) {
                [void]$all.Add($norm)
            }
        }
    }
    $sorted = @(@($all) | Sort-Object)
    $sb = New-Object System.Text.StringBuilder
    foreach ($rel in $sorted) {
        $full = Join-Path $RepoRoot $rel
        if (Test-Path -LiteralPath $full -PathType Leaf) {
            $hex = Get-FileSha256Hex $full
            [void]$sb.Append("$rel`:$hex`n")
        } else {
            [void]$sb.Append("$rel`:DELETED`n")
        }
    }
    return Get-StringSha256 $sb.ToString()
}

function Get-SpecHash([string]$RelSpecPath) {
    if ([string]::IsNullOrWhiteSpace($RelSpecPath)) {
        return "none"
    }
    $full = if ([System.IO.Path]::IsPathRooted($RelSpecPath)) { $RelSpecPath } else { Join-Path $RepoRoot $RelSpecPath }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        return "MISSING"
    }
    return "sha256:" + (Get-FileSha256Hex $full)
}

function Test-IsMissingToolError([int]$ExitCode, [string]$OutputText) {
    if ($ExitCode -eq 127 -or $ExitCode -eq 9009) { return $true }
    if ([string]::IsNullOrWhiteSpace($OutputText)) { return $false }
    return [regex]::IsMatch($OutputText, "CommandNotFoundException|is not recognized as|not recognized as the name of a cmdlet|command not found|not found on PATH", [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Parse-TestRunnerOutput([string]$OutputText, [string]$RunnerType) {
    $counts = @{
        parsed   = $false
        runner   = $RunnerType
        executed = 0
        passed   = 0
        failed   = 0
        skipped  = 0
    }
    if ([string]::IsNullOrWhiteSpace($OutputText)) { return $counts }

    # 1. Node.js native test runner (TAP summary)
    if ($RunnerType -eq "node_test" -or ($RunnerType -eq "" -and $OutputText -match "(?m)^# tests \d+")) {
        $mT = [regex]::Match($OutputText, "(?m)^# tests\s+(\d+)")
        if ($mT.Success) {
            $counts.parsed = $true
            $counts.runner = "node_test"
            $counts.executed = [int]$mT.Groups[1].Value
            $mP = [regex]::Match($OutputText, "(?m)^# pass\s+(\d+)")
            $mF = [regex]::Match($OutputText, "(?m)^# fail\s+(\d+)")
            $mS = [regex]::Match($OutputText, "(?m)^# skipped\s+(\d+)")
            if ($mP.Success) { $counts.passed = [int]$mP.Groups[1].Value }
            if ($mF.Success) { $counts.failed = [int]$mF.Groups[1].Value }
            if ($mS.Success) { $counts.skipped = [int]$mS.Groups[1].Value }
            return $counts
        }
    }

    # 2. Maven Surefire summary
    if ($RunnerType -eq "maven_surefire" -or ($RunnerType -eq "" -and $OutputText -match "Tests run:\s*\d+,\s*Failures:\s*\d+")) {
        $matches = [regex]::Matches($OutputText, "Tests run:\s*(\d+),\s*Failures:\s*(\d+),\s*Errors:\s*(\d+),\s*Skipped:\s*(\d+)")
        if ($matches.Count -gt 0) {
            # Final summary line in Surefire output is the last match
            $last = $matches[$matches.Count - 1]
            $run = [int]$last.Groups[1].Value
            $fail = [int]$last.Groups[2].Value
            $err = [int]$last.Groups[3].Value
            $skip = [int]$last.Groups[4].Value
            $counts.parsed = $true
            $counts.runner = "maven_surefire"
            $counts.executed = $run
            $counts.failed = $fail + $err
            $counts.skipped = $skip
            $counts.passed = [Math]::Max(0, $run - $fail - $err - $skip)
            return $counts
        }
    }

    # 3. Python unittest
    if ($RunnerType -eq "unittest" -or ($RunnerType -eq "" -and $OutputText -match "Ran \d+ tests? in ")) {
        $mRan = [regex]::Match($OutputText, "Ran (\d+) tests? in ")
        if ($mRan.Success) {
            $run = [int]$mRan.Groups[1].Value
            $fail = 0; $err = 0; $skip = 0
            $mF = [regex]::Match($OutputText, "failures=(\d+)")
            $mE = [regex]::Match($OutputText, "errors=(\d+)")
            $mS = [regex]::Match($OutputText, "skipped=(\d+)")
            if ($mF.Success) { $fail = [int]$mF.Groups[1].Value }
            if ($mE.Success) { $err = [int]$mE.Groups[1].Value }
            if ($mS.Success) { $skip = [int]$mS.Groups[1].Value }
            $counts.parsed = $true
            $counts.runner = "unittest"
            $counts.executed = $run
            $counts.failed = $fail + $err
            $counts.skipped = $skip
            $counts.passed = [Math]::Max(0, $run - $fail - $err - $skip)
            return $counts
        }
    }

    # 4. Pytest summary (match final summary lines only, including 'no tests ran')
    $tailLines = (($OutputText -split "`r?`n") | Select-Object -Last 6) -join "`n"
    if ($RunnerType -eq "pytest" -or ($RunnerType -eq "" -and $tailLines -match "(\d+\s+(passed|failed|skipped|error)|no tests ran)")) {
        $mP = [regex]::Match($tailLines, "(\d+)\s+passed")
        $mF = [regex]::Match($tailLines, "(\d+)\s+failed")
        $mE = [regex]::Match($tailLines, "(\d+)\s+error")
        $mS = [regex]::Match($tailLines, "(\d+)\s+skipped")
        $mNo = [regex]::Match($tailLines, "no tests ran")
        if ($mP.Success -or $mF.Success -or $mE.Success -or $mS.Success -or $mNo.Success) {
            $p = if ($mP.Success) { [int]$mP.Groups[1].Value } else { 0 }
            $f = if ($mF.Success) { [int]$mF.Groups[1].Value } else { 0 }
            $e = if ($mE.Success) { [int]$mE.Groups[1].Value } else { 0 }
            $s = if ($mS.Success) { [int]$mS.Groups[1].Value } else { 0 }
            $counts.parsed = $true
            $counts.runner = "pytest"
            $counts.passed = $p
            $counts.failed = $f + $e
            $counts.skipped = $s
            $counts.executed = $p + $f + $e + $s
            return $counts
        }
    }

    return $counts
}

function Write-EvidenceAndExit([hashtable]$Evidence) {
    $evidenceDir = Join-Path $RepoRoot ".agents\evidence"
    if (-not (Test-Path $evidenceDir)) {
        New-Item -ItemType Directory -Path $evidenceDir -Force | Out-Null
    }
    $jsonPath = Join-Path $evidenceDir "latest.json"
    $mdPath = Join-Path $evidenceDir "latest.md"

    $Evidence | ConvertTo-Json -Depth 8 | Set-Content -Path $jsonPath -Encoding UTF8

    # ENG-02B: Persist execution trace artifacts when -TaskId is provided
    if (-not [string]::IsNullOrWhiteSpace($TaskId)) {
        $runDir = Join-Path $RepoRoot (Join-Path ".agents\runs" $TaskId)
        if (Test-Path $runDir) {
            @{
                declared_risk           = $Evidence.declared_risk
                effective_risk          = $Evidence.effective_risk
                change_detection_status = $Evidence.change_detection_status
                changed_files           = @($Evidence.changed_files)
                timestamp               = $Evidence.timestamp
            } | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $runDir "03-risk.json") -Encoding UTF8
            $Evidence | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $runDir "09-verification.json") -Encoding UTF8
            $Evidence | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $runDir "11-evidence.json") -Encoding UTF8

            $manifestPath = Join-Path $runDir "manifest.json"
            if (Test-Path $manifestPath) {
                $m = Get-Content -Path $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                $m.risk = $Evidence.effective_risk
                $m.updated_at = $Evidence.timestamp
                $steps = @($m.steps | Where-Object { $_.name -ne "verification" })
                $steps += [PSCustomObject]@{
                    name           = "verification"
                    status         = $Evidence.status
                    exit_code      = $EXIT_CODES[$Evidence.status]
                    tests_executed = $Evidence.tests_executed
                    artifact       = "09-verification.json"
                    detail         = $Evidence.reason
                    timestamp      = $Evidence.timestamp
                }
                $m.steps = $steps
                $m | ConvertTo-Json -Depth 10 | Set-Content -Path $manifestPath -Encoding UTF8
            }
        }
    }

    $lines = @(
        "# Verification Evidence Report",
        "",
        "- **Status:** ``$($Evidence.status)``",
        "- **Mode:** ``$($Evidence.mode)`` (`change_detection=$($Evidence.change_detection_status)`)",
        "- **Declared Risk:** ``$($Evidence.declared_risk)`` -> **Effective Risk:** ``$($Evidence.effective_risk)``",
        "- **Base SHA:** ``$($Evidence.base_sha)``",
        "- **Head SHA:** ``$($Evidence.head_sha)``",
        "- **Workspace Hash:** ``$($Evidence.workspace_hash)``",
        "- **Spec Hash:** ``$($Evidence.spec_hash)``",
        "- **Verification Checks:** Passed=$($Evidence.checks_passed), Failed=$($Evidence.checks_failed), Skipped=$($Evidence.checks_skipped)",
        "- **Actual Tests Executed:** Total=$($Evidence.tests_executed), Passed=$($Evidence.tests_passed), Failed=$($Evidence.tests_failed), Skipped=$($Evidence.tests_skipped)",
        "- **Budget:** Elapsed=$($Evidence.elapsed_minutes)m, Tokens=$($Evidence.token_usage), FixRounds=$($Evidence.fix_rounds)",
        "- **Reason:** $($Evidence.reason)",
        "- **Timestamp:** $($Evidence.timestamp)"
    )
    $lines -join "`n" | Set-Content -Path $mdPath -Encoding UTF8

    Write-Output ("VERIFY_STATUS={0} EFFECTIVE_RISK={1} CHECKS_PASSED={2} CHECKS_FAILED={3} CHECKS_SKIPPED={4} TESTS_EXECUTED={5} TESTS_SKIPPED={6}" -f `
        $Evidence.status, $Evidence.effective_risk, $Evidence.checks_passed, $Evidence.checks_failed, $Evidence.checks_skipped, $Evidence.tests_executed, $Evidence.tests_skipped)
    if (-not [string]::IsNullOrWhiteSpace($Evidence.reason)) {
        Write-Output ("VERIFY_REASON={0}" -f $Evidence.reason)
    }
    exit $EXIT_CODES[$Evidence.status]
}

$tokenDisplay = if ($TokensUsed -lt 0) { "unknown" } else { $TokensUsed }

function New-BaseEvidence([string]$EffRisk, [string]$BaseS, [string]$HeadS, [string]$WsHash, [string]$SpHash, [string]$ChgStatus, [string[]]$ChgFiles) {
    return @{
        base_sha                = $BaseS
        head_sha                = $HeadS
        workspace_hash          = $WsHash
        spec_hash               = $SpHash
        mode                    = $Mode
        change_detection_status = $ChgStatus
        declared_risk           = $DeclaredRisk
        effective_risk          = $EffRisk
        status                  = "FAIL"
        reason                  = ""
        checks_passed           = 0
        checks_failed           = 0
        checks_skipped          = 0
        tests_executed          = 0
        tests_passed            = 0
        tests_failed            = 0
        tests_skipped           = 0
        changed_files           = @($ChgFiles)
        elapsed_minutes         = $ElapsedMinutes
        token_usage             = $tokenDisplay
        fix_rounds              = $FixRounds
        results                 = @()
        timestamp               = (Get-Date).ToUniversalTime().ToString("o")
    }
}

# 1. Validate Git Repository & Determine Changes (AC-01, AC-02, AC-03, AC-10, AC-14)
$insideGit = Invoke-Git @("rev-parse", "--is-inside-work-tree")
if ($insideGit.ExitCode -ne 0 -or ($insideGit.Output -join "").Trim() -ne "true") {
    $ev = New-BaseEvidence $DeclaredRisk "GIT_ERROR" "GIT_ERROR" "none" "none" "FAILED" @()
    $ev.status = "BLOCKED"
    $ev.reason = "Failed to determine Git changes: '$RepoRoot' is not a valid Git work tree."
    Write-EvidenceAndExit $ev
}

$headRes = Invoke-Git @("rev-parse", $HeadRef)
if ($headRes.ExitCode -ne 0 -or $headRes.Output.Count -eq 0) {
    $ev = New-BaseEvidence $DeclaredRisk "GIT_ERROR" "GIT_ERROR" "none" "none" "FAILED" @()
    $ev.status = "BLOCKED"
    $ev.reason = "Failed to resolve Git HeadRef '$HeadRef'."
    Write-EvidenceAndExit $ev
}
$headSha = $headRes.Output[0].Trim()
$baseSha = $headSha

$changedSet = New-Object System.Collections.Generic.HashSet[string]
if ($Mode -eq "ci" -or -not [string]::IsNullOrWhiteSpace($BaseRef)) {
    $effectiveBase = if ([string]::IsNullOrWhiteSpace($BaseRef)) { "HEAD~1" } else { $BaseRef }
    $mbRes = Invoke-Git @("merge-base", $effectiveBase, $HeadRef)
    if ($mbRes.ExitCode -ne 0 -or $mbRes.Output.Count -eq 0) {
        $ev = New-BaseEvidence $DeclaredRisk "GIT_ERROR" $headSha "none" "none" "FAILED" @()
        $ev.status = "BLOCKED"
        $ev.reason = "Failed to determine Git merge-base between '$effectiveBase' and '$HeadRef'."
        Write-EvidenceAndExit $ev
    }
    $baseSha = $mbRes.Output[0].Trim()
    $diffRes = Invoke-Git @("diff", "--name-status", "$baseSha..$HeadRef")
    if ($diffRes.ExitCode -ne 0) {
        $ev = New-BaseEvidence $DeclaredRisk $baseSha $headSha "none" "none" "FAILED" @()
        $ev.status = "BLOCKED"
        $ev.reason = "Failed to compute Git diff '$baseSha..$HeadRef'."
        Write-EvidenceAndExit $ev
    }
    Add-PathsFromNameStatus $diffRes.Output $changedSet
} else {
    # Local mode: unstaged + staged (with rename/delete awareness) + untracked + committed branch changes (AC-01/02/03)
    $u1 = Invoke-Git @("diff", "--name-status")
    $u2 = Invoke-Git @("diff", "--cached", "--name-status")
    $u3 = Invoke-Git @("ls-files", "--others", "--exclude-standard")
    if ($u1.ExitCode -ne 0 -or $u2.ExitCode -ne 0 -or $u3.ExitCode -ne 0) {
        $ev = New-BaseEvidence $DeclaredRisk $baseSha $headSha "none" "none" "FAILED" @()
        $ev.status = "BLOCKED"
        $ev.reason = "Failed to determine local Git working-tree changes."
        Write-EvidenceAndExit $ev
    }
    Add-PathsFromNameStatus $u1.Output $changedSet
    Add-PathsFromNameStatus $u2.Output $changedSet
    foreach ($line in $u3.Output) {
        if (-not [string]::IsNullOrWhiteSpace($line)) {
            $norm = $line.Replace("\", "/").Trim()
            if (-not (Is-EvidenceExcluded $norm)) { [void]$changedSet.Add($norm) }
        }
    }

    # Include committed branch changes ahead of upstream or default base ref (AC-01)
    $curBranchRes = Invoke-Git @("branch", "--show-current")
    $curBranch = if ($curBranchRes.ExitCode -eq 0 -and $curBranchRes.Output.Count -gt 0) { $curBranchRes.Output[0].Trim() } else { "" }
    $candidateBases = if ($curBranch -in @("main", "master")) { @("@{u}", "origin/main", "origin/master") } else { @("@{u}", "origin/main", "main", "origin/master", "master") }
    $foundBase = $false
    foreach ($cand in $candidateBases) {
        $refCheck = Invoke-Git @("rev-parse", "--verify", "--quiet", $cand)
        if ($refCheck.ExitCode -eq 0) {
            $foundBase = $true
            $mbRes = Invoke-Git @("merge-base", $cand, $HeadRef)
            if ($mbRes.ExitCode -ne 0 -or $mbRes.Output.Count -eq 0) {
                $ev = New-BaseEvidence $DeclaredRisk "GIT_ERROR" $headSha "none" "none" "FAILED" @()
                $ev.status = "BLOCKED"
                $ev.reason = "Failed to determine Git merge-base between '$cand' and '$HeadRef'."
                Write-EvidenceAndExit $ev
            }
            $mbSha = $mbRes.Output[0].Trim()
            $baseSha = $mbSha
            if ($mbSha -ne $headSha) {
                $cDiff = Invoke-Git @("diff", "--name-status", "$mbSha..$HeadRef")
                if ($cDiff.ExitCode -ne 0) {
                    $ev = New-BaseEvidence $DeclaredRisk $baseSha $headSha "none" "none" "FAILED" @()
                    $ev.status = "BLOCKED"
                    $ev.reason = "Failed to compute local committed Git diff '$mbSha..$HeadRef'."
                    Write-EvidenceAndExit $ev
                }
                Add-PathsFromNameStatus $cDiff.Output $changedSet
            }
            break
        }
    }
    # Fallback for local commits directly on main/master with no remote/upstream (N10)
    if (-not $foundBase -and $changedSet.Count -eq 0) {
        $prevCommitCheck = Invoke-Git @("rev-parse", "--verify", "--quiet", "HEAD~1")
        if ($prevCommitCheck.ExitCode -eq 0) {
            $prevSha = $prevCommitCheck.Output[0].Trim()
            $baseSha = $prevSha
            $cDiff = Invoke-Git @("diff", "--name-status", "$prevSha..$HeadRef")
            if ($cDiff.ExitCode -ne 0) {
                $ev = New-BaseEvidence $DeclaredRisk $baseSha $headSha "none" "none" "FAILED" @()
                $ev.status = "BLOCKED"
                $ev.reason = "Failed to compute local commit diff '$prevSha..$HeadRef'."
                Write-EvidenceAndExit $ev
            }
            Add-PathsFromNameStatus $cDiff.Output $changedSet
        }
    }
}

$changedFiles = @(@($changedSet) | Sort-Object)
$changeDetectionStatus = if ($changedFiles.Count -eq 0) { "CLEAN_NO_CHANGES" } else { "CHANGES_DETECTED" }
$workspaceHash = Get-WorkspaceHash
$resolvedSpecPath = $SpecPath
$specHash = Get-SpecHash $resolvedSpecPath

# 2. Freshness Check Mode (V07 / N07 / N08)
if ($CheckFreshness) {
    $latestPath = Join-Path $RepoRoot ".agents\evidence\latest.json"
    if (-not (Test-Path $latestPath)) {
        Write-Output "VERIFY_STATUS=STALE"
        Write-Output "VERIFY_REASON=No prior evidence file found."
        exit $EXIT_CODES["STALE"]
    }
    $prev = Get-Content -Path $latestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    # If SpecPath wasn't passed on freshness check, check single auto-bound spec if previous had one
    if ([string]::IsNullOrWhiteSpace($resolvedSpecPath) -and $prev.spec_hash -ne "none") {
        $specDir = Join-Path $RepoRoot "docs\specs"
        if (Test-Path $specDir) {
            $specs = @(Get-ChildItem $specDir -Filter "*.md" -File -ErrorAction SilentlyContinue)
            if ($specs.Count -eq 1) {
                $specHash = Get-SpecHash $specs[0].FullName
            }
        }
    }
    $isStale = ($prev.head_sha -ne $headSha) -or ($prev.workspace_hash -ne $workspaceHash) -or ($prev.spec_hash -ne $specHash)
    if ($isStale) {
        Write-Output "VERIFY_STATUS=STALE"
        Write-Output "VERIFY_REASON=Evidence invalidated (head_sha/workspace_hash/spec_hash changed since last verify)."
        exit $EXIT_CODES["STALE"]
    }
    Write-Output ("VERIFY_STATUS={0}" -f $prev.status)
    Write-Output "VERIFY_REASON=Evidence is fresh and matches current workspace and spec hashes."
    exit $EXIT_CODES[$prev.status]
}

# 3. Validate Explicit Spec File if provided
if ($specHash -eq "MISSING") {
    $ev = New-BaseEvidence $DeclaredRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
    $ev.status = "BLOCKED"
    $ev.reason = "Approved spec file not found: $resolvedSpecPath"
    Write-EvidenceAndExit $ev
}

# 4. Load Engineering Core Configs
$riskPolicyPath = Join-Path $RepoRoot "engineering\risk-policy.json"
$budgetConfigPath = Join-Path $RepoRoot "engineering\budget.config.json"
$verifyConfigPath = Join-Path $RepoRoot "engineering\verify.config.json"

foreach ($cfg in @($riskPolicyPath, $budgetConfigPath, $verifyConfigPath)) {
    if (-not (Test-Path $cfg)) {
        $ev = New-BaseEvidence $DeclaredRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
        $ev.status = "BLOCKED"
        $ev.reason = "Missing required engineering config: $cfg"
        Write-EvidenceAndExit $ev
    }
}

try {
    $riskPolicy = Get-Content -Path $riskPolicyPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $budgetConfig = Get-Content -Path $budgetConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $verifyConfig = Get-Content -Path $verifyConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    $ev = New-BaseEvidence $DeclaredRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
    $ev.status = "BLOCKED"
    $ev.reason = "Invalid JSON in engineering config: $($_.Exception.Message)"
    Write-EvidenceAndExit $ev
}

# 5. Tamper Protection (V09 & V10)
if ($verifyConfig.disabled -eq $true -or -not $verifyConfig.checks -or $verifyConfig.checks.Count -eq 0) {
    $ev = New-BaseEvidence "R3" $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
    $ev.status = "BLOCKED"
    $ev.reason = "Verification is disabled or has no checks configured in engineering/verify.config.json."
    Write-EvidenceAndExit $ev
}

if (-not $AllowPolicyChange) {
    $protectedViolations = @()
    $protectedPatterns = @($riskPolicy.protected_paths)
    if (-not [string]::IsNullOrWhiteSpace($resolvedSpecPath)) {
        $protectedPatterns += $resolvedSpecPath.Replace("\", "/").TrimStart("./")
    }
    foreach ($file in $changedFiles) {
        foreach ($pat in $protectedPatterns) {
            if (Test-GlobMatch $file $pat) {
                $protectedViolations += $file
                break
            }
        }
    }
    if ($protectedViolations.Count -gt 0) {
        $ev = New-BaseEvidence "R3" $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
        $ev.status = "BLOCKED"
        $ev.reason = "Unauthorized modification to protected verification/AC file(s): $($protectedViolations -join ', '). Requires dedicated policy review (-AllowPolicyChange)."
        Write-EvidenceAndExit $ev
    }
}

# 6. Automatic Minimum Risk Classification with default_min_risk fallback (AC-04, AC-05, V08)
$defaultMinRisk = if ($riskPolicy.PSObject.Properties["default_min_risk"] -and $RISK_RANK.ContainsKey($riskPolicy.default_min_risk)) {
    $riskPolicy.default_min_risk
} else {
    "R2"
}
$maxRank = $RISK_RANK[$DeclaredRisk]
foreach ($file in $changedFiles) {
    $matchedAnyRule = $false
    foreach ($rule in $riskPolicy.rules) {
        if (Test-GlobMatch $file $rule.pattern) {
            $matchedAnyRule = $true
            $rRank = $RISK_RANK[$rule.min_risk]
            if ($rRank -gt $maxRank) {
                $maxRank = $rRank
            }
        }
    }
    if (-not $matchedAnyRule) {
        $defRank = $RISK_RANK[$defaultMinRisk]
        if ($defRank -gt $maxRank) {
            $maxRank = $defRank
        }
    }
}
$effectiveRisk = $RANK_RISK[$maxRank]

# 7. Stateful Execution Budget & Circuit Breaker Enforcement (ENG-03, V12, N13, N14)
$budgetStatePath = if (-not [string]::IsNullOrWhiteSpace($TaskId)) { Join-Path $RepoRoot ".agents\runs\$TaskId\05-budget.json" } else { "" }
$budgetState = $null
$effectiveElapsed = $ElapsedMinutes
$effectiveFixRounds = $FixRounds
if (-not [string]::IsNullOrWhiteSpace($budgetStatePath) -and (Test-Path $budgetStatePath)) {
    $budgetState = Get-Content -Path $budgetStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($budgetState.PSObject.Properties["started_at"] -and -not [string]::IsNullOrWhiteSpace($budgetState.started_at)) {
        $realElapsed = [Math]::Round(((Get-Date).ToUniversalTime() - [datetime]::Parse($budgetState.started_at).ToUniversalTime()).TotalMinutes, 2)
        if ($realElapsed -gt $effectiveElapsed) { $effectiveElapsed = $realElapsed }
    }
    if ($budgetState.PSObject.Properties["fix_rounds"] -and [int]$budgetState.fix_rounds -gt $effectiveFixRounds) {
        $effectiveFixRounds = [int]$budgetState.fix_rounds
    }
}

$cbConfig = if ($budgetConfig.PSObject.Properties["circuit_breaker"]) { $budgetConfig.circuit_breaker } else { $null }
if ($budgetState -and $cbConfig) {
    if ([int]$budgetState.consecutive_same_error -ge [int]$cbConfig.same_error_max_repeats) {
        $ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
        $ev.elapsed_minutes = $effectiveElapsed; $ev.fix_rounds = $effectiveFixRounds
        $ev.status = "BLOCKED"
        $ev.reason = "Circuit breaker tripped: identical failure repeated $($budgetState.consecutive_same_error) consecutive times (limit=$($cbConfig.same_error_max_repeats))."
        Write-EvidenceAndExit $ev
    }
    if ([int]$budgetState.no_progress_rounds -ge [int]$cbConfig.no_progress_max_rounds) {
        $ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
        $ev.elapsed_minutes = $effectiveElapsed; $ev.fix_rounds = $effectiveFixRounds
        $ev.status = "BLOCKED"
        $ev.reason = "Circuit breaker tripped: $($budgetState.no_progress_rounds) consecutive fix rounds with no progress (limit=$($cbConfig.no_progress_max_rounds))."
        Write-EvidenceAndExit $ev
    }
}

$budget = $budgetConfig.budgets.$effectiveRisk
$budgetViolations = @()
if ($effectiveElapsed -gt $budget.max_minutes) {
    $budgetViolations += "elapsed_minutes ($effectiveElapsed > $($budget.max_minutes))"
}
if ($TokensUsed -ge 0 -and $TokensUsed -gt $budget.max_tokens) {
    $budgetViolations += "tokens_used ($TokensUsed > $($budget.max_tokens))"
}
if ($effectiveFixRounds -gt $budget.max_fix_rounds) {
    $budgetViolations += "fix_rounds ($effectiveFixRounds > $($budget.max_fix_rounds))"
}
if ($budgetViolations.Count -gt 0) {
    $ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
    $ev.elapsed_minutes = $effectiveElapsed; $ev.fix_rounds = $effectiveFixRounds
    $ev.status = "BUDGET_EXCEEDED"
    $ev.reason = "Execution budget exceeded for $($effectiveRisk): $($budgetViolations -join '; ')"
    Write-EvidenceAndExit $ev
}

# 8. Mandatory Specification Check for R2/R3 (AC-09)
if ($effectiveRisk -in @("R2", "R3") -and $changedFiles.Count -gt 0 -and [string]::IsNullOrWhiteSpace($resolvedSpecPath)) {
    $specDir = Join-Path $RepoRoot "docs\specs"
    $specFiles = @(if (Test-Path $specDir) { Get-ChildItem $specDir -Filter "*.md" -File -ErrorAction SilentlyContinue })
    if ($specFiles.Count -eq 0) {
        $ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash "MISSING" $changeDetectionStatus $changedFiles
        $ev.status = "BLOCKED"
        $ev.reason = "Missing required specification for $($effectiveRisk): provide -SpecPath or create an approved spec in docs/specs/."
        Write-EvidenceAndExit $ev
    } elseif ($specFiles.Count -gt 1) {
        $ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash "AMBIGUOUS" $changeDetectionStatus $changedFiles
        $ev.status = "BLOCKED"
        $ev.reason = "Multiple specs found in docs/specs/ for $($effectiveRisk): pass -SpecPath explicitly."
        Write-EvidenceAndExit $ev
    } else {
        $resolvedSpecPath = "docs/specs/$($specFiles[0].Name)"
        $specHash = Get-SpecHash $resolvedSpecPath
    }
}

# 9. Select Applicable Checks (AC-15)
$selectedChecks = @()
foreach ($chk in $verifyConfig.checks) {
    $chkRank = $RISK_RANK[$chk.min_risk]
    if ($chkRank -gt $RISK_RANK[$effectiveRisk]) {
        continue
    }
    if ($RunAllChecks -or ($chk.PSObject.Properties["always"] -and $chk.always -eq $true)) {
        $selectedChecks += $chk
        continue
    }
    if ($changedFiles.Count -eq 0) {
        continue
    }
    $matched = $false
    foreach ($file in $changedFiles) {
        foreach ($prefix in $chk.path_prefixes) {
            if ($file.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -or (Test-GlobMatch $file $prefix)) {
                $matched = $true
                break
            }
        }
        if ($matched) { break }
    }
    if ($matched) {
        $selectedChecks += $chk
    }
}

# 10. Required Database / Environment Prerequisite Check (V05)
$dbEnvName = if ($verifyConfig.PSObject.Properties["required_database_env"]) { $verifyConfig.required_database_env } else { "" }
$needsDb = $RequireDatabase.IsPresent
foreach ($chk in $selectedChecks) {
    if ($chk.PSObject.Properties["requires_database"] -and $chk.requires_database -eq $true) {
        $needsDb = $true
    }
}
if ($needsDb -and -not [string]::IsNullOrWhiteSpace($dbEnvName)) {
    $dbVal = [System.Environment]::GetEnvironmentVariable($dbEnvName)
    if ([string]::IsNullOrWhiteSpace($dbVal)) {
        $ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
        $ev.status = "BLOCKED"
        $ev.reason = "Missing required database environment variable: $dbEnvName"
        Write-EvidenceAndExit $ev
    }
}

# 11. Zero-Check Guard for Code-Changing Tasks (AC-06: require >= 1 required check)
$requiredSelectedChecks = @($selectedChecks | Where-Object { -not ($_.PSObject.Properties["required"] -and $_.required -eq $false) })
if ($changedFiles.Count -gt 0 -and $effectiveRisk -ne "R0" -and $requiredSelectedChecks.Count -eq 0) {
    $ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
    $ev.status = "FAIL"
    $ev.reason = "Code-changing task ($effectiveRisk) matched 0 required verification checks for files: $($changedFiles -join ', ')"
    Write-EvidenceAndExit $ev
}

# Optional local .tmp-jdk PATH helper for EduMatch Java services when java is not on global PATH (AC-15)
$savedJavaHome = $env:JAVA_HOME
$savedPath = $env:PATH
if (-not (Get-Command java -ErrorAction SilentlyContinue)) {
    $localJdkDir = Get-ChildItem (Join-Path $RepoRoot ".tmp-jdk") -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($localJdkDir -and (Test-Path (Join-Path $localJdkDir.FullName "bin\java.exe"))) {
        $env:JAVA_HOME = $localJdkDir.FullName
        $env:PATH = "$(Join-Path $localJdkDir.FullName 'bin');$env:PATH"
    }
}

# 12. Execute Checks & Parse Actual Test Counts (AC-07, AC-08, AC-11, AC-13)
$ev = New-BaseEvidence $effectiveRisk $baseSha $headSha $workspaceHash $specHash $changeDetectionStatus $changedFiles
$results = @()
$blockedByEnv = $false
$blockedReasons = @()

try {
    foreach ($chk in $selectedChecks) {
        $workDir = if ([string]::IsNullOrWhiteSpace($chk.workdir) -or $chk.workdir -eq ".") { $RepoRoot } else { Join-Path $RepoRoot $chk.workdir }
        $runnerType = if ($chk.PSObject.Properties["runner_type"]) { [string]$chk.runner_type } else { "" }
        $isTestCheck = ($chk.kind -in @("unit", "integration")) -or ($chk.PSObject.Properties["test_glob"] -and -not [string]::IsNullOrWhiteSpace($chk.test_glob))
        $sw = [System.Diagnostics.Stopwatch]::StartNew()

        # Check required test discovery (V06 / N05)
        if ($chk.PSObject.Properties["test_glob"] -and -not [string]::IsNullOrWhiteSpace($chk.test_glob)) {
            $foundTests = @()
            if (Test-Path $workDir) {
                $allWorkFiles = Get-ChildItem -Path $workDir -Recurse -File -ErrorAction SilentlyContinue
                foreach ($wf in $allWorkFiles) {
                    $relWf = $wf.FullName.Substring($workDir.Length).TrimStart("\", "/").Replace("\", "/")
                    if (Test-GlobMatch $relWf $chk.test_glob) {
                        $foundTests += $relWf
                    }
                }
            }
            if ($foundTests.Count -eq 0) {
                $sw.Stop()
                $ev.checks_failed++
                $results += @{
                    id          = $chk.id
                    kind        = $chk.kind
                    status      = "FAIL"
                    exit_code   = 1
                    duration_ms = $sw.ElapsedMilliseconds
                    detail      = "No required test files found matching '$($chk.test_glob)' in '$($chk.workdir)'"
                }
                continue
            }
        }

        # Check required env per check (restored per Critic Finding 1)
        if ($chk.PSObject.Properties["requires_env"] -and -not [string]::IsNullOrWhiteSpace($chk.requires_env)) {
            $envVal = [System.Environment]::GetEnvironmentVariable($chk.requires_env)
            if ([string]::IsNullOrWhiteSpace($envVal)) {
                $sw.Stop()
                $blockedByEnv = $true
                $blockedReasons += "Check '$($chk.id)' missing required env '$($chk.requires_env)'"
                $results += @{
                    id          = $chk.id
                    kind        = $chk.kind
                    status      = "BLOCKED"
                    exit_code   = 2
                    duration_ms = $sw.ElapsedMilliseconds
                    detail      = "Missing required env '$($chk.requires_env)'"
                }
                continue
            }
        }

        if (-not (Test-Path $workDir)) {
            $sw.Stop()
            $blockedByEnv = $true
            $blockedReasons += "Working directory not found for '$($chk.id)': $workDir"
            $results += @{
                id          = $chk.id
                kind        = $chk.kind
                status      = "BLOCKED"
                exit_code   = 2
                duration_ms = $sw.ElapsedMilliseconds
                detail      = "Working directory missing: $workDir"
            }
            continue
        }

        Push-Location $workDir
        try {
            $cmdOutput = & pwsh -NoProfile -Command $chk.command 2>&1
            $exitCode = $LASTEXITCODE
        } finally {
            Pop-Location
        }
        $sw.Stop()

        $fullOut = (@($cmdOutput | ForEach-Object { $_.ToString() })) -join "`n"
        $outTail = (@($cmdOutput | ForEach-Object { $_.ToString() }) | Select-Object -Last 15) -join "`n"

        # Parse actual test counts for test checks (AC-11, AC-13)
        $testCounts = $null
        if ($isTestCheck) {
            $testCounts = Parse-TestRunnerOutput $fullOut $runnerType
            if ($testCounts.parsed) {
                $ev.tests_executed += $testCounts.executed
                $ev.tests_passed += $testCounts.passed
                $ev.tests_failed += $testCounts.failed
                $ev.tests_skipped += $testCounts.skipped
            }
        }

        if ($exitCode -eq 0) {
            # AC-07: Fail closed when mandatory test suite is unparsed, 0 executed, 0 passed, or all skipped
            if ($isTestCheck -and $chk.required -ne $false) {
                $unparsed = (-not $testCounts) -or (-not $testCounts.parsed)
                $zeroActive = (-not $unparsed) -and (($testCounts.executed -le 0) -or ($testCounts.passed -le 0) -or (($testCounts.executed - $testCounts.skipped) -le 0))
                if ($unparsed -or $zeroActive) {
                    $ev.checks_failed++
                    $failDetail = if ($unparsed) {
                        "Mandatory test suite '$($chk.id)' exited 0 but produced no parseable test execution counts."
                    } else {
                        "Mandatory test suite '$($chk.id)' executed 0 passing non-skipped tests (executed=$($testCounts.executed), passed=$($testCounts.passed), skipped=$($testCounts.skipped))."
                    }
                    $results += @{
                        id          = $chk.id
                        kind        = $chk.kind
                        status      = "FAIL"
                        exit_code   = 1
                        duration_ms = $sw.ElapsedMilliseconds
                        test_counts = $testCounts
                        detail      = $failDetail
                    }
                    continue
                }
            }

            $ev.checks_passed++
            $resObj = @{
                id          = $chk.id
                kind        = $chk.kind
                status      = "PASS"
                exit_code   = 0
                duration_ms = $sw.ElapsedMilliseconds
                detail      = ""
            }
            if ($testCounts -and $testCounts.parsed) { $resObj.test_counts = $testCounts }
            $results += $resObj
        } elseif ($chk.required -eq $false) {
            $ev.checks_skipped++
            $results += @{
                id          = $chk.id
                kind        = $chk.kind
                status      = "SKIPPED"
                exit_code   = $exitCode
                duration_ms = $sw.ElapsedMilliseconds
                detail      = $outTail
            }
        } elseif (Test-IsMissingToolError $exitCode $fullOut) {
            # AC-08: Missing mandatory tool -> BLOCKED (2)
            $blockedByEnv = $true
            $blockedReasons += "Missing mandatory tool for check '$($chk.id)'"
            $results += @{
                id          = $chk.id
                kind        = $chk.kind
                status      = "BLOCKED"
                exit_code   = 2
                duration_ms = $sw.ElapsedMilliseconds
                detail      = $outTail
            }
        } else {
            $ev.checks_failed++
            $resObj = @{
                id          = $chk.id
                kind        = $chk.kind
                status      = "FAIL"
                exit_code   = $exitCode
                duration_ms = $sw.ElapsedMilliseconds
                detail      = $outTail
            }
            if ($testCounts -and $testCounts.parsed) { $resObj.test_counts = $testCounts }
            $results += $resObj
        }
    }
} finally {
    $env:JAVA_HOME = $savedJavaHome
    $env:PATH = $savedPath
}

$ev.results = @($results)
$ev.elapsed_minutes = $effectiveElapsed
$ev.fix_rounds = $effectiveFixRounds

# ENG-03: Persist stateful budget & circuit breaker progress when -TaskId is set
if ($budgetState -and -not [string]::IsNullOrWhiteSpace($budgetStatePath)) {
    $budgetState.attempts = [int]$budgetState.attempts + 1
    if ($ev.checks_failed -gt 0) {
        $budgetState.fix_rounds = [int]$budgetState.fix_rounds + 1
        $errSig = (@($results | Where-Object { $_.status -eq "FAIL" } | ForEach-Object { "$($_.id):$($_.exit_code)" }) | Sort-Object) -join "|"
        if ($errSig -eq $budgetState.last_error_signature -and -not [string]::IsNullOrWhiteSpace($errSig)) {
            $budgetState.consecutive_same_error = [int]$budgetState.consecutive_same_error + 1
        } else {
            $budgetState.consecutive_same_error = 1
            $budgetState.last_error_signature = $errSig
        }
        if ([int]$budgetState.last_checks_failed -ge 0 -and $ev.checks_failed -ge [int]$budgetState.last_checks_failed) {
            $budgetState.no_progress_rounds = [int]$budgetState.no_progress_rounds + 1
        } else {
            $budgetState.no_progress_rounds = 0
        }
        $budgetState.last_checks_failed = $ev.checks_failed
    } else {
        $budgetState.consecutive_same_error = 0
        $budgetState.no_progress_rounds = 0
        $budgetState.last_error_signature = ""
        $budgetState.last_checks_failed = 0
    }
    $budgetState.updated_at = (Get-Date).ToUniversalTime().ToString("o")
    $budgetState | ConvertTo-Json -Depth 6 | Set-Content -Path $budgetStatePath -Encoding UTF8
    $ev.fix_rounds = [int]$budgetState.fix_rounds
}

if ($blockedByEnv) {
    $ev.status = "BLOCKED"
    $ev.reason = $blockedReasons -join "; "
} elseif ($ev.checks_failed -gt 0) {
    $ev.status = "FAIL"
    $failedIds = @($results | Where-Object { $_.status -eq "FAIL" } | ForEach-Object { $_.id })
    $ev.reason = "Failed checks: $($failedIds -join ', ')"
} elseif ($ev.checks_skipped -gt 0) {
    $ev.status = "PARTIAL"
    $ev.reason = "All required checks passed, but $($ev.checks_skipped) optional check(s) skipped/failed."
} elseif ($changeDetectionStatus -eq "CLEAN_NO_CHANGES") {
    $ev.status = "PASS"
    $ev.reason = "Clean workspace with no applicable changes detected (CLEAN_NO_CHANGES)."
} else {
    # ENG-02C: Enforce R3 Rollback Plan & Independent Critic Verdict gates (N16, N17)
    if ($effectiveRisk -eq "R3" -and $changedFiles.Count -gt 0 -and -not $AllowPolicyChange) {
        # Gate A: Rollback Plan in Spec (N17)
        $specFullPath = if ([System.IO.Path]::IsPathRooted($resolvedSpecPath)) { $resolvedSpecPath } else { Join-Path $RepoRoot $resolvedSpecPath }
        $hasValidRollback = $false
        if (-not [string]::IsNullOrWhiteSpace($resolvedSpecPath) -and (Test-Path -LiteralPath $specFullPath)) {
            $specContent = Get-Content -Path $specFullPath -Raw -Encoding UTF8
            $mRb = [regex]::Match($specContent, "(?im)Rollback Plan[^:\r\n]*:\s*(.+)")
            if ($mRb.Success) {
                $rbText = $mRb.Groups[1].Value.Trim('*', ' ', "`t")
                if (-not [string]::IsNullOrWhiteSpace($rbText) -and $rbText -notmatch "^(<.*>|TBD|TODO|N/A)$") {
                    $hasValidRollback = $true
                }
            }
        }
        if (-not $hasValidRollback) {
            $ev.status = "BLOCKED"
            $ev.reason = "R3 gate failed (N17): Missing or placeholder Rollback Plan in spec '$resolvedSpecPath'."
            Write-EvidenceAndExit $ev
        }

        # Gate B: Independent Critic APPROVE verdict bound to workspace_hash & spec_hash (N16)
        $resolvedCriticPath = $CriticVerdictPath
        if ([string]::IsNullOrWhiteSpace($resolvedCriticPath) -and -not [string]::IsNullOrWhiteSpace($TaskId)) {
            $candCritic = Join-Path $RepoRoot ".agents\runs\$TaskId\10-critic.json"
            if (Test-Path $candCritic) { $resolvedCriticPath = $candCritic }
        }
        if ([string]::IsNullOrWhiteSpace($resolvedCriticPath) -or -not (Test-Path -LiteralPath $resolvedCriticPath)) {
            $ev.status = "BLOCKED"
            $ev.reason = "R3 gate failed (N16): Missing Independent Critic verdict artifact (-CriticVerdictPath or .agents/runs/<TaskId>/10-critic.json)."
            Write-EvidenceAndExit $ev
        }
        try {
            $criticObj = Get-Content -Path $resolvedCriticPath -Raw -Encoding UTF8 | ConvertFrom-Json
        } catch {
            $ev.status = "BLOCKED"
            $ev.reason = "R3 gate failed (N16): Invalid JSON in Critic verdict '$resolvedCriticPath'."
            Write-EvidenceAndExit $ev
        }
        if ([string]::IsNullOrWhiteSpace($criticObj.reviewer_context) -or $criticObj.reviewer_context -match "^builder$") {
            $ev.status = "BLOCKED"
            $ev.reason = "R3 gate failed (N16): Critic verdict cannot be self-issued by builder."
            Write-EvidenceAndExit $ev
        }
        if ($criticObj.verdict -ne "APPROVE") {
            $ev.status = "BLOCKED"
            $ev.reason = "R3 gate failed (N16): Independent Critic verdict is '$($criticObj.verdict)' (requires APPROVE)."
            Write-EvidenceAndExit $ev
        }
        if ($criticObj.workspace_hash -ne $workspaceHash -or $criticObj.spec_hash -ne $specHash) {
            $ev.status = "STALE"
            $ev.reason = "R3 gate failed (N16): Independent Critic verdict is STALE (workspace_hash or spec_hash changed after review)."
            Write-EvidenceAndExit $ev
        }
    }

    $ev.status = "PASS"
    $ev.reason = "All $($ev.checks_passed) applicable verification check(s) passed (tests_executed=$($ev.tests_executed), tests_skipped=$($ev.tests_skipped))."
}

Write-EvidenceAndExit $ev
