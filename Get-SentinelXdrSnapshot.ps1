<#
.SYNOPSIS
    Snapshots retention settings for ALL tables in a Sentinel workspace, or compares two snapshots.

.DESCRIPTION
    Snapshot mode: calls the Log Analytics List Tables API to retrieve every table in the workspace
    and records its plan, retention settings, and provisioning state. Enriches XDR tables with
    category and Auxiliary-eligibility metadata from xdr-tables.json. Outputs a formatted console
    table and a CSV file.

    Compare mode: loads two snapshot CSVs and produces a side-by-side diff showing what changed.
    Works for before/after on the same workspace or cross-customer comparison.

.PARAMETER SubscriptionId
    Azure subscription ID of the target workspace (Snapshot mode).

.PARAMETER ResourceGroup
    Resource group containing the workspace (Snapshot mode).

.PARAMETER WorkspaceName
    Log Analytics workspace name (Snapshot mode).

.PARAMETER OutputCsv
    Path for the snapshot CSV. Default: ./snapshots/{WorkspaceName}-{Label}-{timestamp}.csv

.PARAMETER Label
    Tag added to the filename and CSV rows (e.g. "pre", "post"). Default: none.

.PARAMETER Compare
    Switch to enter Compare mode.

.PARAMETER BeforeCsv
    Path to the first (before) snapshot CSV (Compare mode).

.PARAMETER AfterCsv
    Path to the second (after) snapshot CSV (Compare mode).

.PARAMETER DiffCsv
    Path for the comparison diff CSV. Default: ./snapshots/diff-{timestamp}.csv

.EXAMPLE
    .\Get-SentinelXdrSnapshot.ps1 -SubscriptionId "xxx" -ResourceGroup "rg" -WorkspaceName "ws" -Label "pre"

.EXAMPLE
    .\Get-SentinelXdrSnapshot.ps1 -Compare -BeforeCsv "./snapshots/ws-pre.csv" -AfterCsv "./snapshots/ws-post.csv"
#>
#requires -Version 7.0
#requires -Modules Az.Accounts

[CmdletBinding(DefaultParameterSetName = 'Snapshot')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Snapshot')]
    [string]$SubscriptionId,

    [Parameter(Mandatory, ParameterSetName = 'Snapshot')]
    [string]$ResourceGroup,

    [Parameter(Mandatory, ParameterSetName = 'Snapshot')]
    [string]$WorkspaceName,

    [Parameter(ParameterSetName = 'Snapshot')]
    [string]$OutputCsv,

    [Parameter(ParameterSetName = 'Snapshot')]
    [string]$Label,

    [Parameter(Mandatory, ParameterSetName = 'Compare')]
    [switch]$Compare,

    [Parameter(Mandatory, ParameterSetName = 'Compare')]
    [string]$BeforeCsv,

    [Parameter(Mandatory, ParameterSetName = 'Compare')]
    [string]$AfterCsv,

    [Parameter(ParameterSetName = 'Compare')]
    [string]$DiffCsv
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ApiVersion = '2025-07-01'

# ---------------------------------------------------------------------------
# Helper: Load XDR metadata for enrichment
# ---------------------------------------------------------------------------
function Get-XdrMetadataMap {
    $catalogPath = Join-Path $PSScriptRoot 'xdr-tables.json'
    $map = @{}
    if (Test-Path $catalogPath) {
        $catalog = Get-Content $catalogPath -Raw | ConvertFrom-Json
        foreach ($entry in $catalog) {
            $map[$entry.name] = $entry
        }
    }
    $map
}

# ---------------------------------------------------------------------------
# Snapshot mode
# ---------------------------------------------------------------------------
function Invoke-Snapshot {
    $listUri = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.OperationalInsights/workspaces/$WorkspaceName/tables?api-version=$script:ApiVersion"
    $timestamp = Get-Date -Format 'yyyy-MM-ddTHH-mm-ss'
    $timestampIso = Get-Date -Format 'o'

    if (-not $OutputCsv) {
        $labelPart = if ($Label) { "-$Label" } else { '' }
        $script:OutputCsv = $OutputCsv = "./snapshots/$WorkspaceName$labelPart-$timestamp.csv"
    }

    try {
        Set-AzContext -SubscriptionId $SubscriptionId -ErrorAction Stop | Out-Null
    }
    catch {
        Write-Error "Failed to set subscription context. Ensure Connect-AzAccount has been run. $_"
        exit 1
    }

    $xdrMeta = Get-XdrMetadataMap

    $subPrefix = $SubscriptionId.Substring(0, [Math]::Min(8, $SubscriptionId.Length))
    Write-Host ""
    Write-Host "Snapshot: $WorkspaceName (sub: $subPrefix-...)" -ForegroundColor Cyan
    if ($Label) { Write-Host "Label: $Label" -ForegroundColor Cyan }
    Write-Host "Listing all workspace tables..." -ForegroundColor DarkGray
    Write-Host ""

    # Single API call to list all tables
    try {
        $response = Invoke-AzRestMethod -Path $listUri -Method GET
    }
    catch {
        Write-Error "Failed to list tables: $_"
        exit 1
    }

    if ($response.StatusCode -ne 200) {
        Write-Error "List tables returned HTTP $($response.StatusCode): $($response.Content)"
        exit 1
    }

    $body = $response.Content | ConvertFrom-Json
    $tables = $body.value

    Write-Host "Found $($tables.Count) tables in workspace." -ForegroundColor DarkGray
    Write-Host ""

    $results = [System.Collections.Generic.List[PSCustomObject]]::new()

    foreach ($table in $tables) {
        $tableName = $table.name
        $props     = $table.properties
        $propNames = $props.PSObject.Properties.Name

        $plan           = if ($propNames -contains 'plan')                 { $props.plan }                 else { '-' }
        $retention      = if ($propNames -contains 'retentionInDays')      { [int]$props.retentionInDays } else { 0 }
        $totalRetention = if ($propNames -contains 'totalRetentionInDays') { [int]$props.totalRetentionInDays } else { 0 }

        # Enrich with XDR metadata if available
        $meta = $xdrMeta[$tableName]
        $category    = if ($meta) { $meta.category } else { '' }
        $auxEligible = if ($meta) { $meta.auxiliaryEligible } else { '' }

        $row = [PSCustomObject]@{
            Timestamp          = $timestampIso
            SubscriptionId     = $SubscriptionId
            WorkspaceName      = $WorkspaceName
            Label              = $Label ?? ''
            TableName          = $tableName
            Category           = $category
            AuxEligible        = $auxEligible
            Plan               = $plan
            RetentionDays      = $retention
            TotalRetentionDays = $totalRetention
        }
        $results.Add($row)
    }

    # Console output — flat table sorted by name
    # Header
    $hdr = "{0,-50} {1,-8} {2,-5} {3,-12} {4,-6} {5,-6}" -f 'TableName', 'Category', 'AuxOK', 'Plan', 'Ret', 'Total'
    Write-Host $hdr -ForegroundColor White
    Write-Host ('-' * 95) -ForegroundColor DarkGray

    $sorted = $results | Sort-Object TableName
    foreach ($r in $sorted) {
        $eligibleStr = switch ($r.AuxEligible) {
            'True'  { 'Yes' }
            'False' { 'No' }
            $true   { 'Yes' }
            $false  { 'No' }
            default { '-' }
        }
        $catStr = if ($r.Category) { $r.Category } else { '-' }

        $color = if ($r.AuxEligible -eq $true -or $r.AuxEligible -eq 'True') {
            if ($r.Plan -eq 'Auxiliary') { 'Green' } else { 'Yellow' }
        } else { 'Gray' }

        $line = "{0,-50} {1,-8} {2,-5} {3,-12} {4,-6} {5,-6}" -f $r.TableName, $catStr, $eligibleStr, $r.Plan, $r.RetentionDays, $r.TotalRetentionDays
        Write-Host $line -ForegroundColor $color
    }

    # Summary counts
    $totalCount     = $results.Count
    $auxEligCount   = @($results | Where-Object { $_.AuxEligible -eq $true -or $_.AuxEligible -eq 'True' }).Count
    $onAuxCount     = @($results | Where-Object { $_.Plan -eq 'Auxiliary' }).Count
    $analyticsCount = @($results | Where-Object { $_.Plan -eq 'Analytics' }).Count
    $basicCount     = @($results | Where-Object { $_.Plan -eq 'Basic' }).Count

    Write-Host ""
    Write-Host "Summary:" -ForegroundColor White
    Write-Host "  Total tables:          $totalCount"
    Write-Host "  On Analytics plan:     $analyticsCount"
    Write-Host "  On Auxiliary plan:     $onAuxCount" -ForegroundColor Green
    Write-Host "  On Basic plan:         $basicCount"
    Write-Host "  Auxiliary-eligible:    $auxEligCount (from XDR metadata)"
    Write-Host ""

    # Write CSV
    $csvDir = Split-Path $OutputCsv -Parent
    if ($csvDir -and -not (Test-Path $csvDir)) {
        New-Item -ItemType Directory -Path $csvDir -Force | Out-Null
    }
    $results | Export-Csv -Path $OutputCsv -NoTypeInformation -Encoding utf8 -Force
    Write-Host "Snapshot saved: $OutputCsv" -ForegroundColor DarkGray

    exit 0
}

# ---------------------------------------------------------------------------
# Compare mode
# ---------------------------------------------------------------------------
function Invoke-Compare {
    if (-not (Test-Path $BeforeCsv)) {
        Write-Error "Before CSV not found: '$BeforeCsv'"
        exit 1
    }
    if (-not (Test-Path $AfterCsv)) {
        Write-Error "After CSV not found: '$AfterCsv'"
        exit 1
    }

    $before = @(Import-Csv $BeforeCsv)
    $after  = @(Import-Csv $AfterCsv)

    $timestamp = Get-Date -Format 'yyyy-MM-ddTHH-mm-ss'
    if (-not $DiffCsv) {
        $DiffCsv = "./snapshots/diff-$timestamp.csv"
    }

    # Index by TableName
    $beforeMap = @{}
    foreach ($row in $before) { $beforeMap[$row.TableName] = $row }
    $afterMap = @{}
    foreach ($row in $after)  { $afterMap[$row.TableName]  = $row }

    $allTables = @(($beforeMap.Keys + $afterMap.Keys) | Sort-Object -Unique)

    # Derive labels from CSV data
    $beforeLabel = if ($before.Count -gt 0) {
        $ws = $before[0].WorkspaceName
        $lbl = $before[0].Label
        if ($lbl) { "$ws ($lbl)" } else { $ws }
    } else { 'Before' }

    $afterLabel = if ($after.Count -gt 0) {
        $ws = $after[0].WorkspaceName
        $lbl = $after[0].Label
        if ($lbl) { "$ws ($lbl)" } else { $ws }
    } else { 'After' }

    Write-Host ""
    Write-Host "Comparing: $beforeLabel  -->  $afterLabel" -ForegroundColor Cyan
    Write-Host ""

    $header = "{0,-50} {1,-25} {2,-25} {3}" -f 'Table', 'Before', 'After', 'Delta'
    Write-Host $header -ForegroundColor White
    Write-Host ('-' * 110) -ForegroundColor DarkGray

    $diffResults = [System.Collections.Generic.List[PSCustomObject]]::new()
    $changed = 0
    $unchanged = 0
    $addedTables = 0
    $removedTables = 0

    foreach ($tableName in $allTables) {
        $b = $beforeMap[$tableName]
        $a = $afterMap[$tableName]

        $beforeStr = Format-StateString $b
        $afterStr  = Format-StateString $a

        $delta = '-'
        $color = 'Gray'

        if (-not $b) {
            $delta = 'ADDED'
            $color = 'Cyan'
            $addedTables++
        }
        elseif (-not $a) {
            $delta = 'REMOVED'
            $color = 'DarkYellow'
            $removedTables++
        }
        elseif ($beforeStr -ne $afterStr) {
            $delta = 'CHANGED'
            $color = 'Green'
            $changed++
        }
        else {
            $unchanged++
        }

        $line = "{0,-50} {1,-25} {2,-25} {3}" -f $tableName, $beforeStr, $afterStr, $delta
        Write-Host $line -ForegroundColor $color

        $bSafe = if ($b) { $b } else { [PSCustomObject]@{ Category=''; AuxEligible=''; Plan='-'; RetentionDays='-'; TotalRetentionDays='-' } }
        $aSafe = if ($a) { $a } else { [PSCustomObject]@{ Category=''; AuxEligible=''; Plan='-'; RetentionDays='-'; TotalRetentionDays='-' } }

        $diffResults.Add([PSCustomObject]@{
            TableName            = $tableName
            Category             = if ($bSafe.Category) { $bSafe.Category } else { $aSafe.Category }
            AuxEligible          = if ($bSafe.AuxEligible) { $bSafe.AuxEligible } else { $aSafe.AuxEligible }
            BeforePlan           = $bSafe.Plan
            BeforeRetention      = $bSafe.RetentionDays
            BeforeTotalRetention = $bSafe.TotalRetentionDays
            AfterPlan            = $aSafe.Plan
            AfterRetention       = $aSafe.RetentionDays
            AfterTotalRetention  = $aSafe.TotalRetentionDays
            Delta                = $delta
        })
    }

    Write-Host ""
    Write-Host "Comparison summary:" -ForegroundColor White
    Write-Host "  Total tables:  $($allTables.Count)"
    Write-Host "  Changed:       $changed" -ForegroundColor Green
    Write-Host "  Unchanged:     $unchanged" -ForegroundColor Gray
    Write-Host "  Added:         $addedTables" -ForegroundColor Cyan
    Write-Host "  Removed:       $removedTables" -ForegroundColor DarkYellow
    Write-Host ""

    $csvDir = Split-Path $DiffCsv -Parent
    if ($csvDir -and -not (Test-Path $csvDir)) {
        New-Item -ItemType Directory -Path $csvDir -Force | Out-Null
    }
    $diffResults | Export-Csv -Path $DiffCsv -NoTypeInformation -Encoding utf8 -Force
    Write-Host "Diff saved: $DiffCsv" -ForegroundColor DarkGray
}

function Format-StateString {
    param($Row)
    if (-not $Row) { return '(absent)' }
    "$($Row.Plan) $($Row.RetentionDays)/$($Row.TotalRetentionDays)"
}

# ===========================================================================
# Entry point
# ===========================================================================
if ($PSCmdlet.ParameterSetName -eq 'Compare') {
    Invoke-Compare
}
else {
    Invoke-Snapshot
}
