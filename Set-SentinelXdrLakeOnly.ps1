<#
.SYNOPSIS
    Switches Defender XDR tables to the Data lake tier (plan=Auxiliary) in a single Sentinel workspace.

.DESCRIPTION
    Reads a policy CSV declaring the desired total retention for each XDR table, compares against
    current state via the Log Analytics REST API, and PATCHes tables not yet on the Auxiliary plan
    (which the Defender portal labels "Data lake tier"). Idempotent, resilient to single-table
    failures, and throttle-aware (Microsoft caps plan changes to once per week per table).

.PARAMETER SubscriptionId
    Azure subscription ID of the target workspace.

.PARAMETER ResourceGroup
    Resource group containing the Log Analytics workspace.

.PARAMETER WorkspaceName
    Name of the Log Analytics workspace.

.PARAMETER PolicyCsv
    Path to the desired-state CSV. Default: ./tier-policy.csv

.PARAMETER LogPath
    Path for the run log file. Default: ./logs/{WorkspaceName}-{timestamp}.log

.PARAMETER ResultsCsv
    Path for the audit-trail CSV. Default: ./logs/{WorkspaceName}-{timestamp}-results.csv

.EXAMPLE
    .\Set-SentinelXdrLakeOnly.ps1 -SubscriptionId "xxx" -ResourceGroup "rg" -WorkspaceName "ws" -WhatIf

.EXAMPLE
    .\Set-SentinelXdrLakeOnly.ps1 -SubscriptionId "xxx" -ResourceGroup "rg" -WorkspaceName "ws" -PolicyCsv "./tier-policy.csv"
#>
#requires -Version 7.0
#requires -Modules Az.Accounts

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$SubscriptionId,

    [Parameter(Mandatory)]
    [string]$ResourceGroup,

    [Parameter(Mandatory)]
    [string]$WorkspaceName,

    [string]$PolicyCsv = './tier-policy.csv',

    [string]$LogPath,

    [string]$ResultsCsv
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
$script:ApiVersion = '2025-07-01'
$script:BaseUri = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.OperationalInsights/workspaces/$WorkspaceName/tables"

# ---------------------------------------------------------------------------
# Timestamp and default paths
# ---------------------------------------------------------------------------
$script:RunTimestamp = Get-Date -Format 'yyyy-MM-ddTHH-mm-ss'
$script:RunTimestampIso = Get-Date -Format 'o'

if (-not $LogPath) {
    $LogPath = "./logs/$WorkspaceName-$script:RunTimestamp.log"
}
if (-not $ResultsCsv) {
    $ResultsCsv = "./logs/$WorkspaceName-$script:RunTimestamp-results.csv"
}

# ---------------------------------------------------------------------------
# Counters
# ---------------------------------------------------------------------------
$script:Counts = @{
    Targeted       = 0
    Changed        = 0
    AlreadyCorrect = 0
    Skipped        = 0
    NotProvisioned = 0
    Throttled      = 0
    Errors         = 0
    WhatIf         = 0
}

# ---------------------------------------------------------------------------
# Helper: Write-Log
# ---------------------------------------------------------------------------
function Write-Log {
    param(
        [string]$Tag,
        [string]$TableName,
        [string]$Message,
        [System.ConsoleColor]$Color = 'Gray'
    )

    $padTag   = $Tag.PadRight(6)
    $padTable = if ($TableName) { $TableName.PadRight(30) } else { ''.PadRight(30) }
    $line     = "[$padTag] $padTable $Message"

    Write-Host $line -ForegroundColor $Color

    $logDir = Split-Path $LogPath -Parent
    if ($logDir -and -not (Test-Path $logDir)) {
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    }
    $timestamped = "$(Get-Date -Format 'o') $line"
    Add-Content -Path $LogPath -Value $timestamped -Encoding utf8
}

# ---------------------------------------------------------------------------
# Helper: Add-ResultRow
# ---------------------------------------------------------------------------
function Add-ResultRow {
    param(
        [string]$TableName,
        [string]$PreviousPlan,
        [int]$PreviousRetention,
        [int]$PreviousTotalRetention,
        [string]$TargetPlan,
        [int]$TargetTotalRetention,
        [string]$Action,
        [int]$StatusCode,
        [string]$Notes
    )

    $row = [PSCustomObject]@{
        Timestamp              = $script:RunTimestampIso
        SubscriptionId         = $SubscriptionId
        WorkspaceName          = $WorkspaceName
        TableName              = $TableName
        PreviousPlan           = $PreviousPlan
        PreviousRetention      = $PreviousRetention
        PreviousTotalRetention = $PreviousTotalRetention
        TargetPlan             = $TargetPlan
        TargetTotalRetention   = $TargetTotalRetention
        Action                 = $Action
        StatusCode             = $StatusCode
        Notes                  = $Notes
    }

    $csvDir = Split-Path $ResultsCsv -Parent
    if ($csvDir -and -not (Test-Path $csvDir)) {
        New-Item -ItemType Directory -Path $csvDir -Force | Out-Null
    }

    $row | Export-Csv -Path $ResultsCsv -Append -NoTypeInformation -Encoding utf8 -Force
}

# ---------------------------------------------------------------------------
# Helper: Get-TableState
# ---------------------------------------------------------------------------
function Get-TableState {
    param([string]$TableName)

    $uri = "$($script:BaseUri)/${TableName}?api-version=$($script:ApiVersion)"
    $response = Invoke-AzRestMethod -Path $uri -Method GET

    $result = [PSCustomObject]@{
        StatusCode           = $response.StatusCode
        Plan                 = $null
        RetentionInDays      = 0
        TotalRetentionInDays = 0
        RawContent           = $response.Content
    }

    if ($response.StatusCode -eq 200) {
        $body = $response.Content | ConvertFrom-Json
        $propNames = $body.properties.PSObject.Properties.Name
        $result.Plan                 = if ($propNames -contains 'plan')                 { $body.properties.plan }                 else { $null }
        $result.RetentionInDays      = if ($propNames -contains 'retentionInDays')      { [int]$body.properties.retentionInDays }      else { 0 }
        $result.TotalRetentionInDays = if ($propNames -contains 'totalRetentionInDays') { [int]$body.properties.totalRetentionInDays } else { 0 }
    }

    $result
}

# ---------------------------------------------------------------------------
# Helper: Set-TableLakeTier
# ---------------------------------------------------------------------------
# PATCHes the table to plan=Auxiliary (Data lake tier in the Defender portal)
# with the desired total retention. retentionInDays is read-only when plan is
# Auxiliary, so it must NOT be included in the body.
function Set-TableLakeTier {
    param(
        [string]$TableName,
        [int]$TotalRetentionInDays
    )

    $uri = "$($script:BaseUri)/${TableName}?api-version=$($script:ApiVersion)"
    $body = @{
        properties = @{
            plan                 = 'Auxiliary'
            totalRetentionInDays = $TotalRetentionInDays
        }
    } | ConvertTo-Json -Depth 5

    $response = Invoke-AzRestMethod -Path $uri -Method PATCH -Payload $body
    $response
}

# ---------------------------------------------------------------------------
# Helper: Test-Throttled
# ---------------------------------------------------------------------------
function Test-Throttled {
    param($Response)

    if ($Response.StatusCode -eq 429) { return $true }

    if ($Response.Content) {
        try {
            $err = $Response.Content | ConvertFrom-Json
            $code = $err.error.code ?? ''
            $msg  = $err.error.message ?? ''
            if ($code -match 'BillingPlanChangeThrottle|PlanChangeThrottle|TooManyRequests' -or
                $msg -match 'plan.*change.*throttl|change.*plan.*within|retention.*change.*throttl') {
                return $true
            }
        }
        catch { }
    }
    return $false
}

# ===========================================================================
# Main
# ===========================================================================

# --- Set subscription context ---
try {
    Set-AzContext -SubscriptionId $SubscriptionId -ErrorAction Stop | Out-Null
}
catch {
    Write-Error "Failed to set subscription context to '$SubscriptionId'. Ensure Connect-AzAccount has been run. $_"
    exit 1
}

# --- Load eligible tables allowlist ---
$eligiblePath = Join-Path $PSScriptRoot 'eligible-tables.json'
if (-not (Test-Path $eligiblePath)) {
    Write-Error "Eligible tables allowlist not found at '$eligiblePath'."
    exit 1
}
$eligibleTables = Get-Content $eligiblePath -Raw | ConvertFrom-Json

# --- Load policy CSV ---
if (-not (Test-Path $PolicyCsv)) {
    Write-Error "Policy CSV not found at '$PolicyCsv'."
    exit 1
}
$policy = @(Import-Csv $PolicyCsv)

if ($policy.Count -eq 0) {
    Write-Error "Policy CSV is empty."
    exit 1
}

# --- Ensure logs directory ---
$logsDir = Split-Path $LogPath -Parent
if ($logsDir -and -not (Test-Path $logsDir)) {
    New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
}

# --- Banner ---
$subPrefix = $SubscriptionId.Substring(0, [Math]::Min(8, $SubscriptionId.Length))
Write-Host ""
Write-Host "Workspace: $WorkspaceName (sub: $subPrefix-...)" -ForegroundColor Cyan
Write-Host "Target: Data lake tier (plan=Auxiliary)" -ForegroundColor Cyan
Write-Host ""

Write-Log -Tag 'INFO' -TableName '' -Message "Run started at $script:RunTimestampIso" -Color DarkGray
Write-Log -Tag 'INFO' -TableName '' -Message "Policy CSV: $PolicyCsv ($($policy.Count) tables)" -Color DarkGray

# --- Safety warning ---
if (-not $WhatIfPreference -and $policy.Count -gt 5) {
    Write-Host "WARNING: Running against $($policy.Count) tables without -WhatIf." -ForegroundColor Yellow
    Write-Host ""
}

# --- Process each table ---
$targetPlan = 'Auxiliary'

foreach ($row in $policy) {
    $tableName   = $row.TableName
    $targetTotal = [int]$row.TotalRetentionDays
    $script:Counts.Targeted++

    # Eligibility check
    if ($tableName -notin $eligibleTables) {
        Write-Log -Tag 'SKIP' -TableName $tableName -Message 'not in eligible allowlist' -Color Yellow
        Add-ResultRow -TableName $tableName -PreviousPlan '' -PreviousRetention 0 -PreviousTotalRetention 0 `
            -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
            -Action 'SKIPPED' -StatusCode 0 -Notes 'Table not in eligible allowlist'
        $script:Counts.Skipped++
        continue
    }

    # GET current state
    $current = $null
    try {
        $current = Get-TableState -TableName $tableName
    }
    catch {
        Write-Log -Tag 'ERR' -TableName $tableName -Message "GET failed: $_" -Color Red
        Add-ResultRow -TableName $tableName -PreviousPlan '' -PreviousRetention 0 -PreviousTotalRetention 0 `
            -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
            -Action 'ERROR' -StatusCode 0 -Notes "GET failed: $_"
        $script:Counts.Errors++
        continue
    }

    # 404 — table not provisioned
    if ($current.StatusCode -eq 404) {
        Write-Log -Tag '404' -TableName $tableName -Message 'table not yet provisioned in workspace' -Color DarkYellow
        Add-ResultRow -TableName $tableName -PreviousPlan '' -PreviousRetention 0 -PreviousTotalRetention 0 `
            -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
            -Action 'NOT_PROVISIONED' -StatusCode 404 -Notes 'Table does not exist in workspace'
        $script:Counts.NotProvisioned++
        continue
    }

    # Non-200 GET
    if ($current.StatusCode -ne 200) {
        Write-Log -Tag 'ERR' -TableName $tableName -Message "GET returned HTTP $($current.StatusCode)" -Color Red
        Add-ResultRow -TableName $tableName -PreviousPlan '' -PreviousRetention 0 -PreviousTotalRetention 0 `
            -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
            -Action 'ERROR' -StatusCode $current.StatusCode -Notes "GET returned HTTP $($current.StatusCode): $($current.RawContent)"
        $script:Counts.Errors++
        continue
    }

    # Compare current vs target. Idempotency = already on Auxiliary plan with the right total retention.
    # retentionInDays is read-only when plan=Auxiliary, so we only compare plan + totalRetentionInDays.
    $currentPlan      = $current.Plan
    $currentRetention = $current.RetentionInDays
    $currentTotal     = $current.TotalRetentionInDays

    $previousState = "$currentPlan $currentRetention/$currentTotal"
    $targetState   = "$targetPlan -/$targetTotal (data lake tier)"

    if ($currentPlan -eq $targetPlan -and $currentTotal -eq $targetTotal) {
        Write-Log -Tag 'OK' -TableName $tableName -Message "$previousState (data lake tier, no change)" -Color Green
        Add-ResultRow -TableName $tableName -PreviousPlan $currentPlan -PreviousRetention $currentRetention -PreviousTotalRetention $currentTotal `
            -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
            -Action 'OK' -StatusCode 200 -Notes 'Already at target state'
        $script:Counts.AlreadyCorrect++
        continue
    }

    # WhatIf or PATCH
    $changeDesc = "$previousState -> $targetState"

    if ($WhatIfPreference) {
        Write-Log -Tag 'CHG' -TableName $tableName -Message "would change: $changeDesc" -Color Cyan
        Add-ResultRow -TableName $tableName -PreviousPlan $currentPlan -PreviousRetention $currentRetention -PreviousTotalRetention $currentTotal `
            -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
            -Action 'WHATIF' -StatusCode 0 -Notes "Would change: $changeDesc"
        $script:Counts.WhatIf++
        continue
    }

    if ($PSCmdlet.ShouldProcess("$tableName ($changeDesc)", 'Switch table to data lake tier')) {
        try {
            $patchResult = Set-TableLakeTier -TableName $tableName -TotalRetentionInDays $targetTotal

            if (Test-Throttled -Response $patchResult) {
                Write-Log -Tag '429' -TableName $tableName -Message 'throttled (plan or retention change too recent; max once per 7 days)' -Color DarkYellow
                Add-ResultRow -TableName $tableName -PreviousPlan $currentPlan -PreviousRetention $currentRetention -PreviousTotalRetention $currentTotal `
                    -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
                    -Action 'THROTTLED' -StatusCode $patchResult.StatusCode -Notes 'Plan/retention change throttled'
                $script:Counts.Throttled++
                continue
            }

            if ($patchResult.StatusCode -in 200, 202) {
                Write-Log -Tag 'CHG' -TableName $tableName -Message $changeDesc -Color Cyan
                Add-ResultRow -TableName $tableName -PreviousPlan $currentPlan -PreviousRetention $currentRetention -PreviousTotalRetention $currentTotal `
                    -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
                    -Action 'CHANGED' -StatusCode $patchResult.StatusCode -Notes "Changed: $changeDesc"
                $script:Counts.Changed++
            }
            else {
                Write-Log -Tag 'ERR' -TableName $tableName -Message "PATCH returned HTTP $($patchResult.StatusCode): $($patchResult.Content)" -Color Red
                Add-ResultRow -TableName $tableName -PreviousPlan $currentPlan -PreviousRetention $currentRetention -PreviousTotalRetention $currentTotal `
                    -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
                    -Action 'ERROR' -StatusCode $patchResult.StatusCode -Notes "PATCH returned HTTP $($patchResult.StatusCode): $($patchResult.Content)"
                $script:Counts.Errors++
            }
        }
        catch {
            Write-Log -Tag 'ERR' -TableName $tableName -Message "PATCH failed: $_" -Color Red
            Add-ResultRow -TableName $tableName -PreviousPlan $currentPlan -PreviousRetention $currentRetention -PreviousTotalRetention $currentTotal `
                -TargetPlan $targetPlan -TargetTotalRetention $targetTotal `
                -Action 'ERROR' -StatusCode 0 -Notes "PATCH exception: $_"
            $script:Counts.Errors++
        }
    }
}

# --- Summary ---
Write-Host ""
Write-Host "Summary:" -ForegroundColor White
Write-Host "  Tables targeted:     $($script:Counts.Targeted)"
Write-Host "  Changed:             $($script:Counts.Changed)"   -ForegroundColor Cyan
Write-Host "  Already correct:     $($script:Counts.AlreadyCorrect)" -ForegroundColor Green
Write-Host "  Skipped:             $($script:Counts.Skipped)"   -ForegroundColor Yellow
Write-Host "  Not provisioned:     $($script:Counts.NotProvisioned)" -ForegroundColor DarkYellow
Write-Host "  Throttled:           $($script:Counts.Throttled)" -ForegroundColor DarkYellow
Write-Host "  Errors:              $($script:Counts.Errors)"    -ForegroundColor $(if ($script:Counts.Errors -gt 0) { 'Red' } else { 'Gray' })
if ($WhatIfPreference) {
    Write-Host "  WhatIf (would change): $($script:Counts.WhatIf)" -ForegroundColor Cyan
}
Write-Host ""

Write-Log -Tag 'INFO' -TableName '' -Message "Run completed. Results CSV: $ResultsCsv" -Color DarkGray

if ($script:Counts.Errors -gt 0) {
    exit 1
}
exit 0
