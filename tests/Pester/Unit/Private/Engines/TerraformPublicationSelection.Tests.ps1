BeforeAll {
    $root = Join-Path $PSScriptRoot '..' '..' '..' '..' '..'
    $script:module = Import-Module (Join-Path $root 'src/Avm.Authoring/Avm.Authoring.psd1') -Force -PassThru
}

Describe 'Terraform publication source tags' {
    It 'ignores non-canonical tags before inspecting tag objects' {
        Mock Get-AvmReleaseRemoteTags -ModuleName Avm.Authoring {
            @{ 'tf/ptn/example-repo/preview' = [pscustomobject]@{ ObjectId = 'a' * 40; Commit = 'b' * 40 } }
        }
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring { throw 'Non-canonical tags must not be inspected.' }
        $tags = & $script:module {
            Get-AvmTerraformPublicationSourceTag -Root $TestDrive -Main ('c' * 40) `
                -Module ([pscustomobject]@{ ModulePath = 'tf/ptn/example-repo' }) -Published @()
        }
        @($tags) | Should -HaveCount 0
        Should -Invoke Invoke-AvmReleaseGit -ModuleName Avm.Authoring -Exactly 0
    }
}

Describe 'Terraform publication work selection' {
    BeforeEach {
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring {
            if ($Arguments[0] -eq 'rev-parse') { return [pscustomobject]@{ StdOut = 'c' * 40 } }
            $now, $old = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds(), [DateTimeOffset]::UtcNow.AddDays(-30).ToUnixTimeSeconds()
            [pscustomobject]@{
                StdOut = @(
                    "refs/tags/tf/ptn/fresh/0.1.5 $now", "refs/tags/tf/ptn/fresh/0.1.4 $old", "refs/tags/tf/ptn/stale/preview $now"
                    "refs/tags/tf/ptn/stale/0.1.0 $old", "refs/tags/tf/ptn/done/0.2.0 $now", "refs/tags/tf/ptn/rejected/0.2.0 $now"
                ) -join "`n"
            }
        }
        Mock Get-AvmTerraformMonorepoIndex -ModuleName Avm.Authoring {
            foreach ($name in 'fresh', 'stale', 'done', 'rejected', 'idle') {
                [pscustomobject]@{ ModuleId = "avm-ptn-$name"; ModulePath = "tf/ptn/$name"; Repository = "Azure/terraform-azurerm-avm-ptn-$name" }
            }
        }
        Mock Get-AvmTerraformPublicationIdentity -ModuleName Avm.Authoring {
            $name = $ModulePath.Split('/')[-1]
            [pscustomobject]@{ ModuleId = "avm-ptn-$name"; ModulePath = $ModulePath; Repository = "Azure/terraform-azurerm-avm-ptn-$name" }
        }
        Mock Invoke-AvmTerraformPublicationApi -ModuleName Avm.Authoring {
            @{ full_name = $Endpoint.Substring(6); id = 7; default_branch = 'main'; archived = $false; disabled = $false; private = $false }
        }
        Mock Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring {
            $row = { param($Version, $Status) [pscustomobject]@{ Ref = "refs/tags/$($Module.ModulePath)/$Version"; Status = $Status } }
            $rows = @(switch ($Module.ModuleId) {
                    'avm-ptn-fresh' { & $row '0.1.3' 'Historical'; & $row '0.1.4' 'Pending'; & $row '0.1.5' 'Pending' }
                    'avm-ptn-stale' { & $row '0.1.0' 'Pending' }
                    'avm-ptn-done' { & $row '0.1.9' 'Pending'; & $row '0.2.0' 'Historical' }
                    'avm-ptn-rejected' { & $row '0.1.0' 'Pending'; & $row '0.2.0' 'Rejected' }
                    default { & $row '0.1.0' 'Historical' }
                })
            [pscustomobject]@{ Rows = $rows; Next = $rows | Where-Object Status -EQ 'Pending' | Select-Object -First 1; Blocked = $null }
        }
    }

    It 'backfills every module and returns only those with pending versions' {
        $work = @(& $script:module { Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -WindowDays 0 })
        $work.ModuleId | Should -Be @('avm-ptn-fresh', 'avm-ptn-stale', 'avm-ptn-done', 'avm-ptn-rejected')
        $work.Selection | Should -Be @('tf/ptn/fresh', 'tf/ptn/stale', 'tf/ptn/done', 'tf/ptn/rejected')
        Should -Invoke Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring -Exactly 5
    }

    It 'admits a module hourly only for a recent pending canonical tag, publishing older versions first' {
        $work = @(& $script:module { Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -WindowDays 7 })
        $work.ModuleId | Should -Be @('avm-ptn-fresh')
        $work.Selection | Should -Be @('tf/ptn/fresh')
        Should -Invoke Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring -Exactly 0 -ParameterFilter { $Module.ModuleId -cin 'avm-ptn-stale', 'avm-ptn-idle' }
    }

    It 'warns and continues past a broken module in scans, but fails a dispatch for it' {
        Mock Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring { throw [InvalidOperationException]::new('fetch failed') } -ParameterFilter {
            $Module.ModuleId -ceq 'avm-ptn-stale'
        }
        Mock Write-AvmLog -ModuleName Avm.Authoring {}
        $work = @(& $script:module { Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -WindowDays 0 })
        $work.ModuleId | Should -Be @('avm-ptn-fresh', 'avm-ptn-done', 'avm-ptn-rejected')
        Should -Invoke Write-AvmLog -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $Message -like '*avm-ptn-stale*fetch failed*' }
        { & $script:module { Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -Selection 'tf/ptn/stale' } } | Should -Throw '*fetch failed*'
    }

    It 'publishes an exact tag only when it is the next pending or already published: <Selection>' -ForEach @(
        @{ Selection = 'tf/ptn/fresh/0.1.4'; Error = $null }
        @{ Selection = 'tf/ptn/fresh/0.1.3'; Error = $null }
        @{ Selection = 'tf/ptn/fresh/0.1.5'; Error = '*missing or is not the next pending*' }
        @{ Selection = 'tf/ptn/fresh/0.1.9'; Error = '*missing or is not the next pending*' }
    ) {
        $select = { & $script:module { param($Selection) Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -Selection $Selection } $Selection }
        if ($Error) { $select | Should -Throw $Error }
        else { (& $select).Selection | Should -BeExactly $Selection }
    }
}

Describe 'Terraform publication JSON arrays' {
    It 'serializes <Count> matrix and record entries as a flat array' -ForEach @(@{ Count = 0 }, @{ Count = 1 }, @{ Count = 2 }) {
        $items = @(1..2 | Select-Object -First $Count | ForEach-Object {
                [pscustomobject]@{
                    ModuleId = "avm-ptn-m$_"; Selection = "tf/ptn/m$_"; RepositoryId = $_; DefaultBranch = 'main'; Status = 'Published'
                    Repository = "Azure/terraform-azurerm-avm-ptn-m$_"; RegistryAddress = "Azure/avm-ptn-m$_/azurerm"; Version = "0.1.$_"
                    Tag = "v0.1.$_"; SourceTag = "tf/ptn/m$_/0.1.$_"
                }
            })
        $matrix = & $script:module { param($Items) ConvertTo-AvmTerraformPublicationMatrix -Work $Items -TestEnvironmentModules 'avm-ptn-m2' } $items
        $records = & $script:module { param($Items) ConvertTo-AvmTerraformPublicationRecord -Results $Items } $items
        foreach ($json in $matrix, $records) {
            $json | Should -Match '\A\[(?!\[)'
            (ConvertFrom-Json $json -NoEnumerate).Count | Should -Be $Count
        }
        @(ConvertFrom-Json $matrix | ForEach-Object { $_.'concurrency-group' }) | Should -Be @(@('repository-sync-state-avm-ptn-m1', 'repository-sync-monorepo-test-identities') | Select-Object -First $Count)
        @(ConvertFrom-Json $records | ForEach-Object { $_.Version }) | Should -Be @($items | ForEach-Object { $_.Version })
    }
}
Describe 'Terraform publication queue' {
    BeforeAll {
        $script:queueArgs = @{
            SourceRoot = 'source'; ToolsRoot = 'tools'; ModuleId = 'avm-ptn-fresh'; RepositoryId = 7; DefaultBranch = 'main'
            AppPrivateKey = ConvertTo-SecureString 'fixture' -AsPlainText -Force
        }
    }

    BeforeEach {
        Mock Publish-AvmTerraformModule -ModuleName Avm.Authoring {
            $next = $script:queueResults.Dequeue()
            if ($next -ceq 'fail') { throw [InvalidOperationException]::new('delivery failed') }
            [pscustomobject]@{ Status = $next[0]; Version = $next[1] }
        }
    }

    It 'publishes <Name>' -ForEach @(
        @{ Name = 'pending versions in order until no work remains'; Selection = 'tf/ptn/fresh'; Results = @(@('Published', '0.1.4'), @('Published', '0.1.5'), @('NoWork', $null)); Versions = @('0.1.4', '0.1.5'); Calls = 3; PathCalls = 3 }
        @{ Name = 'an already-published requested tag once for the Registry check'; Selection = 'tf/ptn/fresh/0.1.4'; Results = @(, @('AlreadyPublished', '0.1.4')); Versions = @('0.1.4'); Calls = 1; PathCalls = 0 }
        @{ Name = 'only a requested exact tag'; Selection = 'tf/ptn/fresh/0.1.4'; Results = @(@('Published', '0.1.4'), @('Published', '0.1.5')); Versions = @('0.1.4'); Calls = 1; PathCalls = 0 }
    ) {
        $script:queueResults = [Collections.Generic.Queue[object]]::new($Results)
        $results = @(& $script:module { param($Selection, $Arguments) Invoke-AvmTerraformPublicationQueue -Selection $Selection @Arguments } $Selection $script:queueArgs)
        $results.Version | Should -Be $Versions
        Should -Invoke Publish-AvmTerraformModule -ModuleName Avm.Authoring -Exactly $Calls
        Should -Invoke Publish-AvmTerraformModule -ModuleName Avm.Authoring -Exactly $PathCalls -ParameterFilter { $Selection -ceq 'tf/ptn/fresh' }
    }

    It 'stops the module at the first failure after emitting earlier versions' {
        $script:queueResults = [Collections.Generic.Queue[object]]::new(@(@(, @('Published', '0.1.4')) + 'fail' + @(, @('Published', '0.1.6'))))
        $seen = [Collections.Generic.List[string]]::new()
        { & $script:module { param($Arguments) Invoke-AvmTerraformPublicationQueue -Selection 'tf/ptn/fresh' @Arguments } $script:queueArgs | ForEach-Object { $seen.Add($_.Version) } } |
            Should -Throw '*delivery failed*'
        $seen | Should -Be @('0.1.4')
        Should -Invoke Publish-AvmTerraformModule -ModuleName Avm.Authoring -Exactly 2
    }
}