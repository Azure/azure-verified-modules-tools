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
            $now = [DateTimeOffset]::UtcNow
            [pscustomobject]@{
                StdOut = "tf/ptn/fresh/0.1.4 $($now.ToUnixTimeSeconds())`ntf/ptn/stale/0.1.0 $($now.AddDays(-30).ToUnixTimeSeconds())`n"
            }
        }
        Mock Get-AvmTerraformMonorepoIndex -ModuleName Avm.Authoring {
            foreach ($name in 'fresh', 'stale') {
                [pscustomobject]@{ ModuleId = "avm-ptn-$name"; ModulePath = "tf/ptn/$name"; Repository = "Azure/terraform-azurerm-avm-ptn-$name" }
            }
        }
        Mock Invoke-AvmTerraformPublicationApi -ModuleName Avm.Authoring {
            @{ full_name = $Endpoint.Substring(6); id = 7; default_branch = 'main'; archived = $false; disabled = $false; private = $false }
        }
        Mock Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring {
            [pscustomobject]@{ Rows = @(); Next = $(if ($Module.ModuleId -ceq 'avm-ptn-stale') { @{ Ref = 'pending' } }); Blocked = $null }
        }
    }

    It 'backfills every module and returns only those with pending versions' {
        $work = @(& $script:module { Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -WindowDays 0 })
        $work.ModuleId | Should -Be @('avm-ptn-stale')
        $work.Selection | Should -Be @('tf/ptn/stale')
        Should -Invoke Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring -Exactly 2
    }

    It 'limits the hourly scan to modules tagged within the window' {
        $work = @(& $script:module { Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -WindowDays 7 })
        $work | Should -HaveCount 0
        Should -Invoke Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter { $Module.ModuleId -ceq 'avm-ptn-fresh' }
    }

    It 'selects an already-published requested tag so its Registry listing is checked' {
        Mock Get-AvmTerraformPublicationIdentity -ModuleName Avm.Authoring {
            [pscustomobject]@{ ModuleId = 'avm-ptn-fresh'; ModulePath = 'tf/ptn/fresh'; Repository = 'Azure/terraform-azurerm-avm-ptn-fresh' }
        }
        Mock Get-AvmTerraformPublicationPlan -ModuleName Avm.Authoring {
            [pscustomobject]@{ Rows = @([pscustomobject]@{ Ref = 'refs/tags/tf/ptn/fresh/0.1.4'; Status = 'Historical' }); Next = $null; Blocked = $null }
        }
        $work = @(& $script:module { Get-AvmTerraformPublicationWork -SourceRoot $TestDrive -Selection 'tf/ptn/fresh/0.1.4' })
        $work.Selection | Should -Be @('tf/ptn/fresh/0.1.4')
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