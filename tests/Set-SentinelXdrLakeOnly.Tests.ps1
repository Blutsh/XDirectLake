#requires -Modules Pester

BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot '..' 'Set-SentinelXdrLakeOnly.ps1'

    function New-PolicyCsv {
        param(
            [string]$Path,
            [string[]]$Tables = @('DeviceEvents'),
            [int]$Total = 90
        )
        $header = 'TableName,TotalRetentionDays'
        $rows = $Tables | ForEach-Object { "$_,$Total" }
        @($header) + $rows | Set-Content -Path $Path -Encoding utf8
    }

    function New-MockGetResponse {
        param(
            [int]$StatusCode = 200,
            [string]$Plan = 'Analytics',
            [int]$Retention = 30,
            [int]$Total = 90,
            [string]$RawContent = $null
        )
        $content = if ($RawContent) {
            $RawContent
        }
        elseif ($StatusCode -eq 200) {
            @{
                properties = @{
                    plan                 = $Plan
                    retentionInDays      = $Retention
                    totalRetentionInDays = $Total
                }
            } | ConvertTo-Json -Depth 5
        }
        elseif ($StatusCode -eq 404) {
            '{"error":{"code":"ResourceNotFound","message":"Table not found"}}'
        }
        else {
            '{"error":{"code":"UnknownError","message":"Something went wrong"}}'
        }

        [PSCustomObject]@{
            StatusCode = $StatusCode
            Content    = $content
        }
    }

    function New-MockPatchResponse {
        param(
            [int]$StatusCode = 200,
            [string]$RawContent = $null
        )
        $content = if ($RawContent) {
            $RawContent
        }
        elseif ($StatusCode -eq 200) {
            '{"properties":{"plan":"Auxiliary","retentionInDays":30,"totalRetentionInDays":90}}'
        }
        elseif ($StatusCode -eq 429) {
            '{"error":{"code":"BillingPlanChangeThrottle","message":"Cannot change retention within 7 days"}}'
        }
        elseif ($StatusCode -eq 403) {
            '{"error":{"code":"AuthorizationFailed","message":"Insufficient permissions"}}'
        }
        else {
            '{"error":{"code":"UnknownError","message":"Something went wrong"}}'
        }

        [PSCustomObject]@{
            StatusCode = $StatusCode
            Content    = $content
        }
    }
}

Describe 'Set-SentinelXdrLakeOnly' {

    BeforeEach {
        $script:PolicyPath  = Join-Path $TestDrive 'test-policy.csv'
        $script:LogDir      = Join-Path $TestDrive 'logs'
        $script:LogFile     = Join-Path $script:LogDir 'test.log'
        $script:ResultsFile = Join-Path $script:LogDir 'test-results.csv'

        Mock Set-AzContext { } -ModuleName Az.Accounts -ErrorAction SilentlyContinue
        Mock Set-AzContext { }
    }

    Context 'Successful switch to data lake tier (200)' {
        It 'Should PATCH plan=Auxiliary with totalRetentionInDays and no retentionInDays' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents') -Total 90

            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                if ($Method -eq 'GET') {
                    New-MockGetResponse -StatusCode 200 -Plan 'Analytics' -Retention 30 -Total 90
                }
                else {
                    New-MockPatchResponse -StatusCode 200
                }
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[CHG\s*\]'
            Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly

            Should -Invoke Invoke-AzRestMethod -Times 1 -ParameterFilter {
                $Method -eq 'PATCH' -and
                $Payload -match '"plan"\s*:\s*"Auxiliary"' -and
                $Payload -match '"totalRetentionInDays"\s*:\s*90' -and
                $Payload -notmatch '"retentionInDays"'
            }
        }
    }

    Context 'Already correct (idempotent)' {
        It 'Should skip PATCH when table is already on Auxiliary plan with matching total retention' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents') -Total 90

            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                New-MockGetResponse -StatusCode 200 -Plan 'Auxiliary' -Retention 30 -Total 90
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[OK\s*\]'
            Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly
        }
    }

    Context 'Table not provisioned (404)' {
        It 'Should report 404 and not attempt PATCH' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents')

            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                New-MockGetResponse -StatusCode 404
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[404\s*\]'
            Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly
        }
    }

    Context 'Throttled (429)' {
        It 'Should report throttle and continue without retrying' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents')

            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                if ($Method -eq 'GET') {
                    New-MockGetResponse -StatusCode 200 -Plan 'Analytics' -Retention 30 -Total 90
                }
                else {
                    New-MockPatchResponse -StatusCode 429
                }
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[429\s*\]'
            Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly
        }
    }

    Context 'Unauthorized (403)' {
        It 'Should report error on 403' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents')

            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                if ($Method -eq 'GET') {
                    New-MockGetResponse -StatusCode 200 -Plan 'Analytics' -Retention 30 -Total 90
                }
                else {
                    New-MockPatchResponse -StatusCode 403
                }
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[ERR\s*\]'
        }
    }

    Context 'Ineligible table (SKIP)' {
        It 'Should skip tables not in the allowlist without calling API' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceTvmSoftwareInventory')

            Mock Invoke-AzRestMethod { throw 'Should not be called' }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[SKIP\s*\]'
            Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly
        }
    }

    Context 'WhatIf mode' {
        It 'Should make zero PATCH calls and show would-change output' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents')

            $script:PatchCalled = $false
            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                if ($Method -ne 'GET') {
                    $script:PatchCalled = $true
                    throw 'PATCH should not be called in WhatIf mode'
                }
                New-MockGetResponse -StatusCode 200 -Plan 'Analytics' -Retention 30 -Total 90
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -WhatIf *>&1

            $output = $result -join "`n"
            $output | Should -Match 'would change'
            $script:PatchCalled | Should -BeFalse
        }
    }

    Context 'Malformed response body' {
        It 'Should handle malformed GET response gracefully' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents')

            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = 'this is not json at all {'
                }
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[ERR\s*\]'
        }
    }

    Context 'Throttle detected via error body (not HTTP 429)' {
        It 'Should detect throttle from response body error code' {
            New-PolicyCsv -Path $script:PolicyPath -Tables @('DeviceEvents')

            Mock Invoke-AzRestMethod {
                param($Path, $Method, $Payload)
                if ($Method -eq 'GET') {
                    New-MockGetResponse -StatusCode 200 -Plan 'Analytics' -Retention 30 -Total 90
                }
                else {
                    [PSCustomObject]@{
                        StatusCode = 400
                        Content    = '{"error":{"code":"BillingPlanChangeThrottle","message":"Cannot change the retention within 7 days of the last change."}}'
                    }
                }
            }

            $result = & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -PolicyCsv $script:PolicyPath `
                -LogPath $script:LogFile `
                -ResultsCsv $script:ResultsFile `
                -Confirm:$false *>&1

            $output = $result -join "`n"
            $output | Should -Match '\[429\s*\]'
        }
    }
}
