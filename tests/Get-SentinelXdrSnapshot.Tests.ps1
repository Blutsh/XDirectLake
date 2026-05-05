#requires -Modules Pester

BeforeAll {
    $script:ScriptPath = Join-Path $PSScriptRoot '..' 'Get-SentinelXdrSnapshot.ps1'

    function New-MockListResponse {
        param(
            [int]$StatusCode = 200,
            [hashtable[]]$Tables = @()
        )

        if ($StatusCode -ne 200) {
            return [PSCustomObject]@{
                StatusCode = $StatusCode
                Content    = '{"error":{"code":"Error","message":"Something went wrong"}}'
            }
        }

        $value = $Tables | ForEach-Object {
            @{
                name       = $_.Name
                properties = @{
                    plan                 = $_.Plan ?? 'Analytics'
                    retentionInDays      = $_.Retention ?? 90
                    totalRetentionInDays = $_.Total ?? 90
                }
            }
        }

        $body = @{ value = $value } | ConvertTo-Json -Depth 10

        [PSCustomObject]@{
            StatusCode = 200
            Content    = $body
        }
    }
}

Describe 'Get-SentinelXdrSnapshot - Snapshot mode' {

    BeforeEach {
        $script:OutputFile  = Join-Path $TestDrive 'snapshots' 'test-snapshot.csv'
        Mock Set-AzContext { }
    }

    Context 'Full workspace snapshot' {
        It 'Should list all tables and produce a CSV' {
            Mock Invoke-AzRestMethod {
                New-MockListResponse -Tables @(
                    @{ Name = 'DeviceEvents';    Plan = 'Analytics'; Retention = 90; Total = 90 },
                    @{ Name = 'SecurityEvent';   Plan = 'Analytics'; Retention = 90; Total = 730 },
                    @{ Name = 'CloudAppEvents';  Plan = 'Auxiliary';  Retention = 30; Total = 90 },
                    @{ Name = 'Syslog';          Plan = 'Basic';     Retention = 8;  Total = 30 }
                )
            }

            & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -OutputCsv $script:OutputFile *>&1 | Out-Null

            Test-Path $script:OutputFile | Should -BeTrue
            $csv = Import-Csv $script:OutputFile
            $csv.Count | Should -Be 4
            ($csv | Where-Object TableName -eq 'DeviceEvents').Plan | Should -Be 'Analytics'
            ($csv | Where-Object TableName -eq 'CloudAppEvents').Plan | Should -Be 'Auxiliary'
        }
    }

    Context 'XDR metadata enrichment' {
        It 'Should populate Category and AuxEligible for known XDR tables' {
            Mock Invoke-AzRestMethod {
                New-MockListResponse -Tables @(
                    @{ Name = 'DeviceEvents';   Plan = 'Analytics'; Retention = 90; Total = 90 },
                    @{ Name = 'CustomLog_CL';   Plan = 'Analytics'; Retention = 30; Total = 30 }
                )
            }

            & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -OutputCsv $script:OutputFile *>&1 | Out-Null

            $csv = Import-Csv $script:OutputFile
            $xdr = $csv | Where-Object TableName -eq 'DeviceEvents'
            $xdr.Category | Should -Be 'MDE'
            $xdr.AuxEligible | Should -Be 'True'

            $custom = $csv | Where-Object TableName -eq 'CustomLog_CL'
            $custom.Category | Should -BeNullOrEmpty
        }
    }

    Context 'Label parameter' {
        It 'Should include the label in CSV rows' {
            Mock Invoke-AzRestMethod {
                New-MockListResponse -Tables @(
                    @{ Name = 'DeviceEvents'; Plan = 'Analytics'; Retention = 90; Total = 90 }
                )
            }

            & $script:ScriptPath `
                -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                -ResourceGroup 'rg-test' `
                -WorkspaceName 'ws-test' `
                -OutputCsv $script:OutputFile `
                -Label 'pre' *>&1 | Out-Null

            $csv = Import-Csv $script:OutputFile
            $csv[0].Label | Should -Be 'pre'
        }
    }

    Context 'API error handling' {
        It 'Should exit with error on non-200 list response' {
            Mock Invoke-AzRestMethod {
                New-MockListResponse -StatusCode 403
            }

            $result = try {
                & $script:ScriptPath `
                    -SubscriptionId '00000000-0000-0000-0000-000000000000' `
                    -ResourceGroup 'rg-test' `
                    -WorkspaceName 'ws-test' `
                    -OutputCsv $script:OutputFile *>&1
            } catch {
                $_.Exception.Message
            }

            $output = $result -join "`n"
            $output | Should -Match 'HTTP 403'
        }
    }
}

Describe 'Get-SentinelXdrSnapshot - Compare mode' {

    BeforeEach {
        $script:DiffFile = Join-Path $TestDrive 'snapshots' 'test-diff.csv'
    }

    Context 'Before/after comparison' {
        It 'Should detect changed, unchanged, added, and removed tables' {
            $beforePath = Join-Path $TestDrive 'before.csv'
            $afterPath  = Join-Path $TestDrive 'after.csv'

            @(
                [PSCustomObject]@{ Timestamp='t1'; SubscriptionId='sub1'; WorkspaceName='ws1'; Label='pre'; TableName='DeviceEvents'; Category='MDE'; AuxEligible='True'; Plan='Analytics'; RetentionDays=90; TotalRetentionDays=90 }
                [PSCustomObject]@{ Timestamp='t1'; SubscriptionId='sub1'; WorkspaceName='ws1'; Label='pre'; TableName='SecurityEvent'; Category=''; AuxEligible=''; Plan='Analytics'; RetentionDays=90; TotalRetentionDays=730 }
                [PSCustomObject]@{ Timestamp='t1'; SubscriptionId='sub1'; WorkspaceName='ws1'; Label='pre'; TableName='OldTable'; Category=''; AuxEligible=''; Plan='Analytics'; RetentionDays=30; TotalRetentionDays=30 }
            ) | Export-Csv -Path $beforePath -NoTypeInformation -Encoding utf8

            @(
                [PSCustomObject]@{ Timestamp='t2'; SubscriptionId='sub1'; WorkspaceName='ws1'; Label='post'; TableName='DeviceEvents'; Category='MDE'; AuxEligible='True'; Plan='Auxiliary'; RetentionDays=30; TotalRetentionDays=90 }
                [PSCustomObject]@{ Timestamp='t2'; SubscriptionId='sub1'; WorkspaceName='ws1'; Label='post'; TableName='SecurityEvent'; Category=''; AuxEligible=''; Plan='Analytics'; RetentionDays=90; TotalRetentionDays=730 }
                [PSCustomObject]@{ Timestamp='t2'; SubscriptionId='sub1'; WorkspaceName='ws1'; Label='post'; TableName='NewTable'; Category=''; AuxEligible=''; Plan='Basic'; RetentionDays=8; TotalRetentionDays=30 }
            ) | Export-Csv -Path $afterPath -NoTypeInformation -Encoding utf8

            $result = & $script:ScriptPath `
                -Compare `
                -BeforeCsv $beforePath `
                -AfterCsv $afterPath `
                -DiffCsv $script:DiffFile *>&1

            $output = $result -join "`n"
            $output | Should -Match 'CHANGED'
            $output | Should -Match 'ADDED'
            $output | Should -Match 'REMOVED'

            Test-Path $script:DiffFile | Should -BeTrue
            $diff = Import-Csv $script:DiffFile

            ($diff | Where-Object TableName -eq 'DeviceEvents').Delta | Should -Be 'CHANGED'
            ($diff | Where-Object TableName -eq 'SecurityEvent').Delta | Should -Be '-'
            ($diff | Where-Object TableName -eq 'OldTable').Delta | Should -Be 'REMOVED'
            ($diff | Where-Object TableName -eq 'NewTable').Delta | Should -Be 'ADDED'
        }
    }

    Context 'Cross-customer comparison' {
        It 'Should show workspace names in the comparison header' {
            $csv1 = Join-Path $TestDrive 'cust1.csv'
            $csv2 = Join-Path $TestDrive 'cust2.csv'

            @(
                [PSCustomObject]@{ Timestamp='t1'; SubscriptionId='sub1'; WorkspaceName='ws-alpha'; Label=''; TableName='DeviceEvents'; Category='MDE'; AuxEligible='True'; Plan='Analytics'; RetentionDays=90; TotalRetentionDays=90 }
            ) | Export-Csv -Path $csv1 -NoTypeInformation -Encoding utf8

            @(
                [PSCustomObject]@{ Timestamp='t2'; SubscriptionId='sub2'; WorkspaceName='ws-beta'; Label=''; TableName='DeviceEvents'; Category='MDE'; AuxEligible='True'; Plan='Auxiliary'; RetentionDays=30; TotalRetentionDays=90 }
            ) | Export-Csv -Path $csv2 -NoTypeInformation -Encoding utf8

            $result = & $script:ScriptPath `
                -Compare `
                -BeforeCsv $csv1 `
                -AfterCsv $csv2 `
                -DiffCsv $script:DiffFile *>&1

            $output = $result -join "`n"
            $output | Should -Match 'ws-alpha'
            $output | Should -Match 'ws-beta'
        }
    }
}
