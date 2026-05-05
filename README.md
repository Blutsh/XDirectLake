# Set-SentinelXdrLakeOnly

Configures Microsoft Defender XDR tables in a Sentinel workspace for **cost-optimized retention** via the data lake tier, reducing Analytics tier costs.

This scripts helps you setup the [direct to lake]( https://www.reddit.com/r/AzureSentinel/comments/1pbfwx7/apparently_we_can_now_ingest_xdr_logs_directly/) supported XDR tables without getting charged for analytics tier.

## How it works

1. Reads a policy CSV declaring the desired total retention for each table.
2. For each table: GETs the current state, skips if already on the Auxiliary plan with the right retention, otherwise PATCHes `plan: "Auxiliary"` + `totalRetentionInDays`.
3. Produces color-coded console output, a log file, and an audit-trail CSV.

Defender XDR retains data 30 days natively (free, included in license, and always available in Advanced Hunting). This tool switches each table to **plan `Auxiliary`** — what the Defender portal labels "Data lake tier". On the Auxiliary plan `retentionInDays` is read-only (the platform manages it), and only `totalRetentionInDays` is configurable; that's what determines how long data is kept in the lake.

## Prerequisites

- **PowerShell 7.0+**
- **Az.Accounts** module (`Install-Module Az.Accounts`)
- Authenticated session: run `Connect-AzAccount` before invoking this tool
- **Role on workspace:** `Log Analytics Contributor` or `Microsoft Sentinel Contributor` (both delegable via Lighthouse)
- **Data lake onboarded** in the Sentinel workspace (one-time portal setup)
- **Tables provisioned:** each XDR table must exist in the Log Analytics workspace. If a table returns 404, the initial "extend retention" click must be done in the Defender portal first.

## Quick start

**Always preview first with `-WhatIf`:**

```powershell
# Preview changes (no API mutations)
.\Set-SentinelXdrLakeOnly.ps1 `
    -SubscriptionId "00000000-0000-0000-0000-000000000000" `
    -ResourceGroup "rg-sentinel-prod" `
    -WorkspaceName "la-contoso-prod" `
    -PolicyCsv "./tier-policy.csv" `
    -WhatIf
```

**Apply changes:**

```powershell
.\Set-SentinelXdrLakeOnly.ps1 `
    -SubscriptionId "00000000-0000-0000-0000-000000000000" `
    -ResourceGroup "rg-sentinel-prod" `
    -WorkspaceName "la-contoso-prod" `
    -PolicyCsv "./tier-policy.csv"
```

## Parameters

| Parameter | Required | Default | Description |
|-----------|----------|---------|-------------|
| `-SubscriptionId` | Yes | | Azure subscription ID of the target workspace |
| `-ResourceGroup` | Yes | | Resource group containing the workspace |
| `-WorkspaceName` | Yes | | Log Analytics workspace name |
| `-PolicyCsv` | No | `./tier-policy.csv` | Path to desired-state CSV |
| `-LogPath` | No | `./logs/{workspace}-{timestamp}.log` | Log file path |
| `-ResultsCsv` | No | `./logs/{workspace}-{timestamp}-results.csv` | Audit trail CSV path |
| `-WhatIf` | No | | Preview mode -- no API mutations |
| `-Confirm` | No | | Prompt before each change |

## Policy CSV format

```csv
TableName,TotalRetentionDays
DeviceEvents,90
DeviceProcessEvents,90
```

- `TotalRetentionDays`: total retention including data lake storage (4-4383 days, up to 12 years).

There's no analytics-retention column because the Auxiliary plan doesn't expose one — `retentionInDays` is read-only, and Defender's free 30-day Advanced Hunting window is unaffected by what you set here.

Copy `tier-policy.csv.example` to `tier-policy.csv` and edit as needed. The example includes all 16 eligible tables.

## Status tags

| Tag | Meaning | Action required |
|-----|---------|-----------------|
| `[OK]` | Table already matches target state | None |
| `[CHG]` | Table was changed to target state | None |
| `[SKIP]` | Table not in eligible allowlist | Remove from policy CSV, or verify table name |
| `[404]` | Table not provisioned in workspace | Go to Defender portal > Settings > extend retention for this table |
| `[429]` | Plan or retention change throttled (7-day cooldown) | Wait and re-run after 7 days from last change |
| `[ERR]` | API error (auth, network, unexpected) | Check error details in log; fix and re-run |

## The 7-day plan-change throttle

Microsoft enforces a **maximum of 1 plan-or-retention change per table per 7-day window**. The first run of this tool on a workspace flips every table from `Analytics` to `Auxiliary` — that's a plan change. If you also recently changed retention via the portal or another tool, the API returns `BillingPlanChangeThrottle` and the change is rejected. This tool detects it as `[429]` and moves on without retrying.

**If you see `[429]`:** wait 7 days from the last change on that table, then re-run the tool. The tool is idempotent, so re-running is always safe.

## Recovery from misconfiguration

**Wrong total retention:** Re-run with corrected values in the policy CSV. The tool detects the mismatch and PATCHes the new value. The 7-day throttle may apply.

**Table stuck in throttle window:** Wait 7 days. There is no override. This is a platform-level constraint.

## Results CSV

Every run produces an audit-trail CSV:

```csv
Timestamp,SubscriptionId,WorkspaceName,TableName,PreviousPlan,PreviousRetention,PreviousTotalRetention,TargetPlan,TargetTotalRetention,Action,StatusCode,Notes
```

`Action` values: `OK`, `CHANGED`, `SKIPPED`, `NOT_PROVISIONED`, `THROTTLED`, `ERROR`, `WHATIF`.

## Exit codes

- `0` -- success (includes `THROTTLED` and `NOT_PROVISIONED`, which are expected platform states)
- `1` -- one or more `ERROR` actions occurred

## Eligible XDR tables

The hardcoded allowlist (`eligible-tables.json`) contains 16 tables confirmed eligible for data lake tier retention as of the May 2026 GA:

**MDE:** DeviceEvents, DeviceProcessEvents, DeviceFileEvents, DeviceImageLoadEvents, DeviceLogonEvents, DeviceNetworkEvents, DeviceNetworkInfo, DeviceRegistryEvents, DeviceFileCertificateInfo, DeviceInfo

**MDO:** EmailEvents, EmailAttachmentInfo, EmailUrlInfo, EmailPostDeliveryEvents, UrlClickEvents

**MDA:** CloudAppEvents

Tables **not** eligible (API will reject): `DeviceTvm*` (snapshot tables), `IdentityInfo`, `BehaviorInfo`, `AlertInfo`, `AlertEvidence`.

---

# Get-SentinelXdrSnapshot

Companion tool that snapshots the retention settings of **every table** in a Sentinel workspace. Use it to capture before/after state around plan changes, or compare configurations across customers.

## Snapshot mode

Takes a full snapshot of all tables in the workspace via the List Tables API (single call). XDR tables are enriched with category and Auxiliary-eligibility metadata from `xdr-tables.json`.

```powershell
# Snapshot before changes
.\Get-SentinelXdrSnapshot.ps1 `
    -SubscriptionId "00000000-0000-0000-0000-000000000000" `
    -ResourceGroup "rg-sentinel-prod" `
    -WorkspaceName "la-contoso-prod" `
    -Label "pre"

# ... run Set-SentinelXdrLakeOnly.ps1 ...

# Snapshot after changes
.\Get-SentinelXdrSnapshot.ps1 `
    -SubscriptionId "00000000-0000-0000-0000-000000000000" `
    -ResourceGroup "rg-sentinel-prod" `
    -WorkspaceName "la-contoso-prod" `
    -Label "post"
```

Output CSV is saved to `./snapshots/{WorkspaceName}-{Label}-{timestamp}.csv`.

### Snapshot CSV columns

```csv
Timestamp,SubscriptionId,WorkspaceName,Label,TableName,Category,AuxEligible,Plan,RetentionDays,TotalRetentionDays
```

- `Category` and `AuxEligible` are populated for known XDR tables (from `xdr-tables.json`), blank for others.

## Compare mode

Loads two snapshot CSVs and shows a side-by-side diff. Works for before/after on the same workspace or cross-customer comparison.

```powershell
.\Get-SentinelXdrSnapshot.ps1 `
    -Compare `
    -BeforeCsv "./snapshots/la-contoso-prod-pre-2026-05-04T10-00-00.csv" `
    -AfterCsv  "./snapshots/la-contoso-prod-post-2026-05-04T11-00-00.csv"
```

Console output:

```
Comparing: la-contoso-prod (pre)  -->  la-contoso-prod (post)

Table                                              Before                    After                     Delta
--------------------------------------------------------------------------------------------------------------
CloudAppEvents                                     Analytics 90/90           Analytics 30/90            CHANGED
DeviceEvents                                       Analytics 30/90           Analytics 30/90            -
SecurityEvent                                      Analytics 90/730          Analytics 90/730           -
```

A diff CSV is saved to `./snapshots/diff-{timestamp}.csv` (or use `-DiffCsv` to set a custom path).

### Cross-customer comparison

```powershell
.\Get-SentinelXdrSnapshot.ps1 `
    -Compare `
    -BeforeCsv "./snapshots/la-alpha-prod.csv" `
    -AfterCsv  "./snapshots/la-beta-prod.csv"
```

### Snapshot parameters

| Parameter | Required | Default | Description |
|-----------|----------|---------|-------------|
| `-SubscriptionId` | Yes | | Azure subscription ID |
| `-ResourceGroup` | Yes | | Resource group |
| `-WorkspaceName` | Yes | | Workspace name |
| `-OutputCsv` | No | `./snapshots/{ws}-{label}-{timestamp}.csv` | Snapshot CSV path |
| `-Label` | No | | Tag for filename and CSV rows (e.g. "pre", "post") |

### Compare parameters

| Parameter | Required | Default | Description |
|-----------|----------|---------|-------------|
| `-Compare` | Yes | | Switch to enter compare mode |
| `-BeforeCsv` | Yes | | Path to first snapshot CSV |
| `-AfterCsv` | Yes | | Path to second snapshot CSV |
| `-DiffCsv` | No | `./snapshots/diff-{timestamp}.csv` | Diff output CSV path |

---

## Multi-customer wrapper example

```powershell
# Invoke-AllCustomers.ps1 -- loops over a customer list and applies lake-only policy
$customers = Import-Csv "./customers.csv"  # Columns: SubscriptionId, ResourceGroup, WorkspaceName
foreach ($c in $customers) {
    Write-Host "`n=== $($c.WorkspaceName) ===" -ForegroundColor Cyan
    & "./Set-SentinelXdrLakeOnly.ps1" `
        -SubscriptionId $c.SubscriptionId `
        -ResourceGroup  $c.ResourceGroup `
        -WorkspaceName  $c.WorkspaceName `
        -PolicyCsv      "./tier-policy.csv"
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Errors in $($c.WorkspaceName) -- check logs"
    }
}
```

`customers.csv` example:

```csv
SubscriptionId,ResourceGroup,WorkspaceName
11111111-1111-1111-1111-111111111111,rg-sentinel-alpha,la-alpha-prod
22222222-2222-2222-2222-222222222222,rg-sentinel-beta,la-beta-prod
```

### Multi-customer snapshot + apply + snapshot wrapper

```powershell
$customers = Import-Csv "./customers.csv"
foreach ($c in $customers) {
    Write-Host "`n=== $($c.WorkspaceName) ===" -ForegroundColor Cyan
    & "./Get-SentinelXdrSnapshot.ps1" -SubscriptionId $c.SubscriptionId -ResourceGroup $c.ResourceGroup -WorkspaceName $c.WorkspaceName -Label "pre"
    & "./Set-SentinelXdrLakeOnly.ps1" -SubscriptionId $c.SubscriptionId -ResourceGroup $c.ResourceGroup -WorkspaceName $c.WorkspaceName -PolicyCsv "./tier-policy.csv"
    & "./Get-SentinelXdrSnapshot.ps1" -SubscriptionId $c.SubscriptionId -ResourceGroup $c.ResourceGroup -WorkspaceName $c.WorkspaceName -Label "post"
}
```

## Dependencies

Only `Az.Accounts` (provides `Set-AzContext` and `Invoke-AzRestMethod`). No other Az modules required.
