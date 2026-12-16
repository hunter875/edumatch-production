[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("init", "record-step", "record-critic", "finalize")]
    [string]$Action,
    [Parameter(Mandatory = $true)]
    [string]$TaskId,
    [string]$RepoRoot = "",
    [string]$RequestText = "",
    [ValidateSet("R0", "R1", "R2", "R3")]
    [string]$DeclaredRisk = "R2",
    [string]$StepName = "",
    [string]$StepStatus = "",
    [int]$ExitCode = 0,
    [string]$Detail = "",
    [string]$ReviewerContext = "isolated-subagent",
    [ValidateSet("APPROVE", "REQUEST_CHANGES", "REJECT")]
    [string]$CriticVerdict = "APPROVE",
    [string]$WorkspaceHash = "",
    [string]$SpecHash = "",
    [int]$FindingsCount = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
} else {
    $RepoRoot = (Resolve-Path $RepoRoot).Path
}

$runDir = Join-Path $RepoRoot (Join-Path ".agents\runs" $TaskId)
$manifestPath = Join-Path $runDir "manifest.json"
$nowUtc = (Get-Date).ToUniversalTime().ToString("o")

function Save-Json([string]$Path, $Obj) {
    $Obj | ConvertTo-Json -Depth 10 | Set-Content -Path $Path -Encoding UTF8
}

function Load-Manifest() {
    if (-not (Test-Path $manifestPath)) {
        throw "Manifest not found for task '$TaskId' at $manifestPath. Run -Action init first."
    }
    return Get-Content -Path $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Upsert-Step($Manifest, [hashtable]$StepObj) {
    $steps = @($Manifest.steps | Where-Object { $_.name -ne $StepObj.name })
    $steps += [PSCustomObject]$StepObj
    $Manifest.steps = $steps
    $Manifest.updated_at = $nowUtc
    Save-Json $manifestPath $Manifest
}

switch ($Action) {
    "init" {
        New-Item -ItemType Directory -Path $runDir -Force | Out-Null

        # 01-request.json
        Save-Json (Join-Path $runDir "01-request.json") @{
            task_id       = $TaskId
            declared_risk = $DeclaredRisk
            request       = $RequestText
            created_at    = $nowUtc
        }

        # 02-rule-activation.json (ENG-02A: strictly honest — host load event is NOT_OBSERVED unless provided by host)
        $agentsPath = Join-Path $RepoRoot "AGENTS.md"
        $skillPath = Join-Path $RepoRoot ".agents\skills\eng-loop\SKILL.md"
        $skillValid = $false
        if (Test-Path $skillPath) {
            $skillRaw = Get-Content $skillPath -Raw -Encoding UTF8
            $skillValid = ($skillRaw -match "(?s)^---\r?\n.*?name:\s*eng-loop.*?---")
        }
        Save-Json (Join-Path $runDir "02-rule-activation.json") @{
            rule_file_present     = (Test-Path $agentsPath)
            skill_file_present    = (Test-Path $skillPath)
            skill_frontmatter_ok  = $skillValid
            host_rule_load_event  = "NOT_OBSERVED"
            host_skill_load_event = "NOT_OBSERVED"
            checked_at            = $nowUtc
        }

        # 05-budget.json (ENG-03: stateful budget & circuit breaker anchor)
        Save-Json (Join-Path $runDir "05-budget.json") @{
            task_id                = $TaskId
            started_at             = $nowUtc
            attempts               = 0
            fix_rounds             = 0
            consecutive_same_error = 0
            no_progress_rounds     = 0
            last_error_signature   = ""
            last_checks_failed     = -1
            token_usage            = "unknown"
            updated_at             = $nowUtc
        }

        # manifest.json
        $manifest = @{
            task_id      = $TaskId
            workflow     = "eng-loop"
            risk         = $DeclaredRisk
            created_at   = $nowUtc
            updated_at   = $nowUtc
            final_status = "IN_PROGRESS"
            steps        = @(
                @{ name = "request"; status = "RECORDED"; timestamp = $nowUtc; artifact = "01-request.json" },
                @{ name = "rule_activation"; status = "NOT_OBSERVED"; timestamp = $nowUtc; artifact = "02-rule-activation.json" },
                @{ name = "skill_activation"; status = "NOT_OBSERVED"; timestamp = $nowUtc; artifact = "02-rule-activation.json" },
                @{ name = "budget_init"; status = "RECORDED"; timestamp = $nowUtc; artifact = "05-budget.json" }
            )
        }
        Save-Json $manifestPath $manifest
        Write-Output "TRACE_INITIALIZED=$runDir"
    }

    "record-step" {
        $m = Load-Manifest
        Upsert-Step $m @{
            name      = $StepName
            status    = $StepStatus
            exit_code = $ExitCode
            detail    = $Detail
            timestamp = $nowUtc
        }
        Write-Output "TRACE_STEP_RECORDED=$StepName ($StepStatus)"
    }

    "record-critic" {
        $m = Load-Manifest
        $criticObj = @{
            task_id          = $TaskId
            reviewer_context = $ReviewerContext
            verdict          = $CriticVerdict
            workspace_hash   = $WorkspaceHash
            spec_hash        = $SpecHash
            findings_count   = $FindingsCount
            detail           = $Detail
            timestamp        = $nowUtc
        }
        Save-Json (Join-Path $runDir "10-critic.json") $criticObj
        Upsert-Step $m @{
            name      = "critic"
            status    = $CriticVerdict
            artifact  = "10-critic.json"
            detail    = $Detail
            timestamp = $nowUtc
        }
        Write-Output "TRACE_CRITIC_RECORDED=$CriticVerdict"
    }

    "finalize" {
        $m = Load-Manifest
        $verPath = Join-Path $runDir "09-verification.json"
        $finalStatus = "BLOCKED"
        $reason = "Verification has not been executed."
        if (Test-Path $verPath) {
            $ver = Get-Content $verPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $finalStatus = $ver.status
            $reason = $ver.reason
            $m.risk = $ver.effective_risk
        }
        $m.final_status = $finalStatus
        Upsert-Step $m @{
            name      = "final_verdict"
            status    = $finalStatus
            detail    = $reason
            artifact  = "13-final-verdict.json"
            timestamp = $nowUtc
        }
        Save-Json (Join-Path $runDir "13-final-verdict.json") @{
            task_id      = $TaskId
            final_status = $finalStatus
            risk         = $m.risk
            reason       = $reason
            finalized_at = $nowUtc
        }
        Write-Output "TRACE_FINALIZED=$finalStatus"
    }
}
