BeforeAll {
    Set-StrictMode -Version 3.0
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $sharedLib = Join-Path $root 'repository-management' 'repository-sync' 'scripts' 'lib'
    $reviewerRoutingLib = Join-Path $root 'repository-management' 'reviewer-routing' 'scripts' 'lib'
    . (Join-Path $sharedLib 'RetryHelpers.ps1')
    . (Join-Path $sharedLib 'RepoTree.ps1')
    . (Join-Path $reviewerRoutingLib 'RepositoryFileAccess.ps1')
    . (Join-Path $reviewerRoutingLib 'ModuleOwners.ps1')
    . (Join-Path $root 'repository-management' 'module-owner-audit' 'scripts' 'lib' 'ModuleOwnerAudit.ps1')

    function New-TestEntry {
        param ($Eco, $Name, $Path, $Repo, $Status = 'Available', $Owners = @(), $Parent = $null, $Family = $null, $Type = 'resource')
        @{
            ecosystem = $Eco; moduleType = $Type; moduleStatus = $Status; moduleName = $Name; modulePath = $Path
            repository = $Repo; repoURL = "https://github.com/$Repo"; parentModule = $Parent; familyModule = $(if ($Family) { $Family } else { $Path })
            moduleDisplayName = $Name; owners = @($Owners | ForEach-Object { @{ handle = $_; type = 'user'; displayName = "Name $_" } })
        }
    }
    $script:Index = @{
        modules = @{
            'a' = @{
                bicep     = @(
                    New-TestEntry bicep 'avm/res/net/thing' 'avm/res/net/thing' 'Azure/bicep-registry-modules' -Owners 'gone'
                    New-TestEntry bicep 'avm/res/net/thing/child' 'avm/res/net/thing/child' 'Azure/bicep-registry-modules' -Owners 'gone' -Parent 'avm/res/net/thing' -Family 'avm/res/net/thing'
                )
                terraform = @(
                    New-TestEntry terraform 'avm-res-net-thing' '.' 'Azure/terraform-azurerm-avm-res-net-thing' -Owners 'active', 'gone'
                    New-TestEntry terraform 'avm-res-net-thing//modules/sub' 'modules/sub' 'Azure/terraform-azurerm-avm-res-net-thing' -Owners 'active', 'gone' -Parent '.' -Family '.'
                )
            }
            'b' = @{
                bicep     = @(New-TestEntry bicep 'avm/res/net/orphan' 'avm/res/net/orphan' 'Azure/bicep-registry-modules' -Status 'Orphaned')
                terraform = @(New-TestEntry terraform 'avm-res-net-orphan' '.' 'Azure/terraform-azurerm-avm-res-net-orphan' -Status 'Orphaned')
            }
            'c' = @{
                bicep = @(
                    New-TestEntry bicep 'avm/res/net/team-join' 'avm/res/net/team-join' 'Azure/bicep-registry-modules' -Owners 'notinteam'
                    New-TestEntry bicep 'avm/res/net/healthy' 'avm/res/net/healthy' 'Azure/bicep-registry-modules' -Owners 'active'
                    New-TestEntry bicep 'avm/res/net/team-join-two' 'avm/res/net/team-join-two' 'Azure/bicep-registry-modules' -Owners 'notinteam'
                    New-TestEntry bicep 'avm/res/net/old' 'avm/res/net/old' 'Azure/bicep-registry-modules' -Status 'Deprecated'
                    New-TestEntry bicep 'avm/ptn/net/proposed' 'avm/ptn/net/proposed' 'Azure/bicep-registry-modules' -Status 'Proposed' -Owners 'gone' -Type 'pattern'
                    New-TestEntry bicep 'avm/res/net/exempted' 'avm/res/net/exempted' 'Azure/bicep-registry-modules' -Owners 'exemptme'
                )
            }
        }
    }
    $script:Flat = Get-AvmRootModule -Index $script:Index
    $script:OwnerStatus = Get-AvmOwnerStatus -Owners @($script:Flat.Roots | ForEach-Object { $_.Owners }) -Organization 'Azure' -Team 't' -Exempt 'ExemptMe' `
        -TeamMemberProvider { param($o, $t) 'Active' } `
        -MembershipProvider { param($o, $h, $type) switch ($h) { 'notinteam' { 'member' } 'gone' { 'notMember' } 'exemptme' { 'notMember' } default { 'noAccount' } } }
}

Describe 'Get-AvmRootModule' {
    It 'returns only root modules with child counts and metadata paths' {
        $tf = $script:Flat.Roots | Where-Object ModuleName -EQ 'avm-res-net-thing'
        $bicep = $script:Flat.Roots | Where-Object ModuleName -EQ 'avm/res/net/thing'
        $script:Flat.Roots.ModuleName | Should -Not -Contain 'avm/res/net/thing/child'
        $tf.MetadataPath | Should -Be 'metadata.json'
        $tf.ChildModuleCount | Should -Be 1
        $bicep.MetadataPath | Should -Be 'avm/res/net/thing/metadata.json'
        $bicep.ChildModuleCount | Should -Be 1
    }

    It 'locates migrated Terraform metadata by module path and counts children per family' {
        $entry = { param($Name, $Path, $Parent) @{ ecosystem = 'terraform'; moduleType = 'Pattern'; moduleName = $Name; modulePath = $Path
                repository = 'Azure/avm'; parentModule = $Parent; familyModule = '.'; owners = @()
                moduleStatus = 'Available'; repoURL = ''; moduleDisplayName = $Name } }
        $index = @{ modules = @{ k = @{ terraform = @(
                        (& $entry 'avm-ptn-one' 'tf/ptn/one' $null)
                        (& $entry 'avm-ptn-one//modules/a' 'modules/a' '.')
                        (& $entry 'avm-ptn-one//modules/b' 'modules/b' '.')
                        (& $entry 'avm-ptn-two' 'tf/ptn/two' $null)
                    ) } } }
        $roots = (Get-AvmRootModule -Index $index).Roots
        $one = $roots | Where-Object ModuleName -EQ 'avm-ptn-one'
        $two = $roots | Where-Object ModuleName -EQ 'avm-ptn-two'
        $one.MetadataPath | Should -BeExactly 'tf/ptn/one/metadata.json'
        $one.ChildModuleCount | Should -Be 2
        $two.ChildModuleCount | Should -Be 0
    }

    It 'throws when an audited module has no owners array instead of treating it as orphaned' {
        $entry = New-TestEntry bicep 'avm/res/net/broken' 'avm/res/net/broken' 'Azure/bicep-registry-modules'
        $entry.Remove('owners')
        { Get-AvmRootModule -Index @{ modules = @{ k = @{ bicep = @($entry) } } } } | Should -Throw '*no owners array*'
    }
}

Describe 'Get-AvmOwnerStatus' {
    It 'classifies <Handle> as <Status>' -ForEach @(
        @{ Handle = 'active'; Status = 'Active'; IsActive = $true }
        @{ Handle = 'ACTIVE'; Status = 'Active'; IsActive = $true }
        @{ Handle = 'notinteam'; Status = 'ActiveNotInTeam'; IsActive = $true }
        @{ Handle = 'gone'; Status = 'NotInOrg'; IsActive = $false }
        @{ Handle = 'exemptme'; Status = 'Exempt'; IsActive = $true }
    ) {
        $script:OwnerStatus[$Handle].Status | Should -Be $Status
        $script:OwnerStatus[$Handle].IsActive | Should -Be $IsActive
    }
    It 'flags deleted accounts as AccountNotFound' {
        $s = Get-AvmOwnerStatus -Owners @([pscustomobject]@{ Handle = 'deleted'; Type = 'user'; DisplayName = $null }) -Organization 'Azure' -Team 't' -TeamMemberProvider { @() } -MembershipProvider { 'noAccount' }
        $s['deleted'].Status | Should -Be 'AccountNotFound'
    }
}

Describe 'Get-AvmAuditResult' {
    BeforeAll {
        $script:Results = Get-AvmAuditResult -Roots $script:Flat.Roots -OwnerStatus $script:OwnerStatus
        $script:ByName = @{}
        foreach ($r in $script:Results) { $script:ByName["$($r.Ecosystem)|$($r.ModuleName)"] = $r }
    }
    It '<Key> is <Verdict>' -ForEach @(
        @{ Key = 'bicep|avm/res/net/thing'; Verdict = 'WouldOrphan' }
        @{ Key = 'terraform|avm-res-net-thing'; Verdict = 'OwnerReduction' }
        @{ Key = 'terraform|avm-res-net-orphan'; Verdict = 'Orphaned' }
        @{ Key = 'bicep|avm/res/net/orphan'; Verdict = 'Orphaned' }
        @{ Key = 'bicep|avm/res/net/healthy'; Verdict = 'OK' }
        @{ Key = 'bicep|avm/res/net/team-join'; Verdict = 'NeedsTeamJoin' }
        @{ Key = 'bicep|avm/res/net/team-join-two'; Verdict = 'NeedsTeamJoin' }
        @{ Key = 'bicep|avm/res/net/exempted'; Verdict = 'OK' }
        @{ Key = 'bicep|avm/ptn/net/proposed'; Verdict = 'WouldOrphan' }
    ) {
        $script:ByName[$Key].Verdict | Should -Be $Verdict
    }
    It 'records removed and remaining owners' {
        $script:ByName['terraform|avm-res-net-thing'].InactiveOwners | Should -Be @('gone')
        $script:ByName['terraform|avm-res-net-thing'].ActiveOwners | Should -Be @('active')
    }
    It 'excludes deprecated modules' {
        $script:ByName.Keys | Should -Not -Contain 'bicep|avm/res/net/old'
    }
    It 'sorts by priority with proposed modules last' {
        $script:Results[0].Verdict | Should -Be 'WouldOrphan'
        $script:Results[0].ModuleStatus | Should -Not -Be 'Proposed'
        $script:Results[-1].ModuleStatus | Should -Be 'Proposed'
    }
    It 'honours -ModuleFilter' {
        $r = Get-AvmAuditResult -Roots $script:Flat.Roots -OwnerStatus $script:OwnerStatus -ModuleFilter 'avm-res-*'
        $r.ModuleName | Should -Be @('avm-res-net-thing', 'avm-res-net-orphan')
    }
    It 'honours -Ecosystem and -ModuleType' {
        $tf = Get-AvmAuditResult -Roots $script:Flat.Roots -OwnerStatus $script:OwnerStatus -Ecosystem 'terraform'
        @($tf.Ecosystem | Select-Object -Unique) | Should -Be @('terraform')
        $ptn = Get-AvmAuditResult -Roots $script:Flat.Roots -OwnerStatus $script:OwnerStatus -ModuleType 'pattern'
        $ptn.ModuleName | Should -Be @('avm/ptn/net/proposed')
    }
}

Describe 'Write-AvmAuditReport' {
    BeforeAll { $script:Report = (Write-AvmAuditReport -Results $script:Results -OwnerStatus $script:OwnerStatus 6>&1 | Out-String) }
    It 'shows a verdict matrix by language and module type' {
        $script:Report | Should -Match 'Verdict\s+Bicep-Res\s+TF-Res\s+Total'
    }
    It 'groups modules by language and module type' {
        $script:Report | Should -Match '-- Bicep / Resource \(1\)\s+avm/res/net/thing'
        $script:Report | Should -Match '-- Terraform / Resource \(1\)\s+avm-res-net-thing'
        $script:Report | Should -Match '-- Bicep / Pattern \(1\)\s+avm/ptn/net/proposed'
    }
    It 'lists the usernames that need to join the team' {
        $script:Report | Should -Match '== NeedsTeamJoin \(2\) ==\s+-- Bicep / Resource \(2\)\s+avm/res/net/team-join\s+needs team join: notinteam'
        $script:Report | Should -Match 'notinteam \(Name notinteam\) - 2 module\(s\)'
    }
    It 'reports modules that already have no owners' {
        $script:Report | Should -Match '== Orphaned \(2\) ==\s+-- Bicep / Resource \(1\)\s+avm/res/net/orphan\s+-- Terraform / Resource \(1\)\s+avm-res-net-orphan'
    }
}

Describe 'Set-AvmOwnersInMetadataText' {
    It 'edits an inline array and preserves the rest of the file' {
        $text = "{`n  `"`$schema`": `"x`",`n  `"owners`": [`"a`", `"b`"],`n  `"z`": [`"keep`"]`n}`n"
        Set-AvmOwnersInMetadataText -Text $text -Owners 'b' | Should -Be "{`n  `"`$schema`": `"x`",`n  `"owners`": [`"b`"],`n  `"z`": [`"keep`"]`n}`n"
    }
    It 'edits a multi-line CRLF array keeping indentation' {
        $text = "{`r`n  `"owners`": [`r`n    `"a`",`r`n    `"b`"`r`n  ],`r`n  `"t`": 1`r`n}"
        Set-AvmOwnersInMetadataText -Text $text -Owners 'a' | Should -Be "{`r`n  `"owners`": [`r`n    `"a`"`r`n  ],`r`n  `"t`": 1`r`n}"
    }
    It 'writes an empty array when orphaning' {
        Set-AvmOwnersInMetadataText -Text "{`n  `"owners`": [`n    `"a`"`n  ]`n}" -Owners @() | Should -Be "{`n  `"owners`": []`n}"
    }
    It 'throws when there is no owners array' {
        { Set-AvmOwnersInMetadataText -Text '{ "x": 1 }' -Owners @() } | Should -Throw
    }
}

Describe 'New-AvmPullRequestBody' {
    It 'lists orphanings and reductions without issue links' {
        $row = $script:Results | Where-Object { $_.ModuleName -eq 'avm/res/net/thing' } | Select-Object -First 1
        $tfRow = $script:Results | Where-Object { $_.ModuleName -eq 'avm-res-net-thing' } | Select-Object -First 1
        $body = New-AvmPullRequestBody -Changes @(
            [pscustomobject]@{ Row = $row; Removed = @('gone'); Remaining = @(); Orphan = $true }
            [pscustomobject]@{ Row = $tfRow; Removed = @('gone'); Remaining = @('active'); Orphan = $false }
        )
        $body | Should -Match '\| `avm/res/net/thing` \| @gone \|\r?\n'
        $body | Should -Match '\| `avm-res-net-thing` \| @gone \| `active` \|'
        $body | Should -Match 'not proof of FTE status'
        $body | Should -Not -Match 'issue'
    }
}

Describe 'Export-AvmAuditCsv' {
    It 'writes module and owner CSV files' {
        $out = Export-AvmAuditCsv -Results $script:Results -OutputPath $TestDrive -Stamp 'test'
        $modules = Import-Csv $out.ModulesCsv
        $owners = Import-Csv $out.OwnersCsv
    ($modules | Where-Object ModuleName -EQ 'avm/res/net/thing').Verdict | Should -Be 'WouldOrphan'
    ($owners | Where-Object { $_.ModuleName -eq 'avm-res-net-thing' -and $_.OwnerHandle -eq 'gone' }).Action | Should -Be 'Remove'
    ($owners | Where-Object { $_.ModuleName -eq 'avm/res/net/team-join' }).Action | Should -Match 'join AVM'
        $modules[0].PSObject.Properties.Name | Should -Not -Contain 'OpenOrphanIssues'
    }
}

Describe 'Invoke-AvmAuditApply (mocked GitHub)' {
    BeforeAll {
        function Invoke-TestApply {
            [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
            param ($Results, [int] $MaxChanges = [int]::MaxValue, [string] $TargetRepoOverride)
            Invoke-AvmAuditApply -Results $Results -Cmdlet $PSCmdlet -Force -MaxChanges $MaxChanges -TargetRepoOverride $TargetRepoOverride
        }
    }
    BeforeEach {
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:GhCalls = [System.Collections.Generic.List[string]]::new()
        $script:OpenAuditPrRepo = $null
        $script:DefaultBranchCache = @{}
        $script:LiveFiles = @{
            'Azure/bicep-registry-modules/avm/res/net/thing/metadata.json' = @('gone')
            'Azure/terraform-azurerm-avm-res-net-thing/metadata.json'      = @('active', 'gone')
        }
        $script:RawFiles = @{}
        $script:BranchSha = @{}
        Mock Test-AvmMetadataText { $null }
        Mock Get-AvmRepositoryFileAtRef {
            $key = "$Repository/$Path"
            if ($script:RawFiles.ContainsKey($key)) {
                return [pscustomobject]@{ Content = $script:RawFiles[$key]; Sha = 'filesha' }
            }
            if ($script:LiveFiles.ContainsKey($key)) {
                $list = (@($script:LiveFiles[$key]) | ForEach-Object { '"' + $_ + '"' }) -join ', '
                return [pscustomobject]@{ Content = '{' + "`n" + '  "$schema": "x",' + "`n" + '  "owners": [' + $list + ']' + "`n" + '}' + "`n"; Sha = 'filesha' }
            }
            return $null
        }
        Mock Invoke-AvmOwnerAuditGh {
            $script:GhCalls.Add($Arguments -join ' ')
            [pscustomobject]@{ Success = $true; StatusCode = 200; Output = ''; Error = '' }
        }
        Mock Invoke-AvmOwnerAuditGhApi {
            $m = if ($Method) { $Method } else { 'GET' }
            $script:Calls.Add([pscustomobject]@{ Method = $m; Endpoint = $Endpoint; Body = $Body })
            switch -Regex ("$m $Endpoint") {
                '^GET repos/([^/]+/[^/]+)/pulls\?' {
                    if ($Matches[1] -eq $script:OpenAuditPrRepo) { return @([pscustomobject]@{ html_url = 'https://x/pr/1'; head = @{ ref = 'avm-owner-audit/20200101'; repo = @{ full_name = $Matches[1] } } }) }
                    return @()
                }
                '^GET repos/[^/]+/[^/]+/labels' { return @($script:PrLabels | ForEach-Object { [pscustomobject]@{ name = $_ } }) }
                '^GET repos/([^/]+/[^/]+)/contents/([^?]+)\?ref=' { return [pscustomobject]@{ sha = $(if ($script:BranchSha.ContainsKey($Matches[2])) { $script:BranchSha[$Matches[2]] } else { 'filesha' }) } }
                '^GET repos/[^/]+/[^/]+/git/ref/heads/main$' { return [pscustomobject]@{ object = @{ sha = 'basesha' } } }
                '^GET repos/[^/]+/[^/]+/git/ref/heads/' { return $null }
                '^GET repos/[^/]+/[^/]+$' { return [pscustomobject]@{ default_branch = 'main' } }
                '^POST repos/([^/]+/[^/]+)/pulls$' { return [pscustomobject]@{ number = 5; html_url = "https://github.com/$($Matches[1])/pull/5" } }
                default { return [pscustomobject]@{} }
            }
        }
    }

    It 'removes owners and opens one PR per repository without touching issues or projects' {
        $summary = Invoke-TestApply -Results $script:Results

        $puts = @($script:Calls | Where-Object Method -EQ 'PUT')
        $puts.Endpoint | Should -Be @('repos/Azure/bicep-registry-modules/contents/avm/res/net/thing/metadata.json', 'repos/Azure/terraform-azurerm-avm-res-net-thing/contents/metadata.json')
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($puts[0].Body.content)) | Should -Match '"owners": \[\]'
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($puts[1].Body.content)) | Should -Match '"owners": \["active"\]'
        $puts[0].Body.branch | Should -BeLike 'avm-owner-audit/*'

        $prs = @($script:Calls | Where-Object { $_.Method -eq 'POST' -and $_.Endpoint -match '/pulls$' })
        $prs.Count | Should -Be 2
        $prs[0].Body.title | Should -Be $script:PrTitle
        $prs[0].Body.body | Should -Match 'Modules becoming orphaned'

        $reviewers = @($script:Calls | Where-Object { $_.Endpoint -match 'requested_reviewers' })
        $reviewers.Body.team_reviewers | Should -Contain 'azure-verified-modules-engineering-owners'

        @($script:Calls | Where-Object { $_.Method -ne 'GET' -and $_.Endpoint -match '/issues(/|$)' -and $_.Endpoint -notmatch '/issues/\d+/labels$' }) | Should -BeNullOrEmpty
        $script:GhCalls | Should -BeNullOrEmpty
        @($summary.Action | Select-Object -Unique) | Should -Be @('MetadataPR')
    }

    It 'keeps owners added to the live metadata since the catalog snapshot' {
        $script:LiveFiles['Azure/bicep-registry-modules/avm/res/net/thing/metadata.json'] = @('gone', 'newowner')
        Invoke-TestApply -Results $script:Results | Out-Null

        $put = @($script:Calls | Where-Object { $_.Method -eq 'PUT' -and $_.Endpoint -match 'bicep-registry-modules' })
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($put[0].Body.content)) | Should -Match '"owners": \["newowner"\]'
        $prs = @($script:Calls | Where-Object { $_.Method -eq 'POST' -and $_.Endpoint -match '/pulls$' })
        $prs[0].Body.body | Should -Not -Match 'Modules becoming orphaned'
    }

    It 'skips a module whose live metadata has no owners array instead of treating it as empty' {
        $script:RawFiles['Azure/bicep-registry-modules/avm/res/net/thing/metadata.json'] = "{`n  `"`$schema`": `"x`"`n}`n"
        $summary = Invoke-TestApply -Results $script:Results

        @($script:Calls | Where-Object Method -EQ 'PUT').Endpoint | Should -Be @('repos/Azure/terraform-azurerm-avm-res-net-thing/contents/metadata.json')
        ($summary | Where-Object { $_.Action -eq 'MetadataEdit' }).Result | Should -Be 'Skipped - live owners unreadable'
    }

    It 'skips a write when the file changed between the live read and branch creation' {
        $script:BranchSha['avm/res/net/thing/metadata.json'] = 'newersha'
        $summary = Invoke-TestApply -Results $script:Results

        @($script:Calls | Where-Object Method -EQ 'PUT').Endpoint | Should -Be @('repos/Azure/terraform-azurerm-avm-res-net-thing/contents/metadata.json')
        @($script:Calls | Where-Object { $_.Method -eq 'POST' -and $_.Endpoint -match '/pulls$' }).Count | Should -Be 1
        @($script:Calls | Where-Object { $_.Method -eq 'DELETE' -and $_.Endpoint -like 'repos/Azure/bicep-registry-modules/git/refs/heads/avm-owner-audit/*' }).Count | Should -Be 1
        ($summary | Where-Object { $_.Action -eq 'MetadataEdit' }).Result | Should -Be 'Skipped - metadata.json changed since it was read'
    }

    It 'honours -MaxChanges' {
        Invoke-TestApply -Results $script:Results -MaxChanges 1 | Out-Null

        @($script:Calls | Where-Object Method -EQ 'PUT').Count | Should -Be 1
    }

    It 'skips repositories with an open audit PR' {
        $script:OpenAuditPrRepo = 'Azure/bicep-registry-modules'
        $summary = Invoke-TestApply -Results $script:Results
        @($script:Calls | Where-Object Method -EQ 'PUT').Endpoint | Should -Not -Contain 'repos/Azure/bicep-registry-modules/contents/avm/res/net/thing/metadata.json'
    ($summary | Where-Object { $_.Target -eq 'Azure/bicep-registry-modules' }).Result | Should -BeLike 'Skipped*'
    }

    It 'makes no changes with -WhatIf' {
        Invoke-TestApply -Results $script:Results -WhatIf | Out-Null
        @($script:Calls | Where-Object Method -NE 'GET').Count | Should -Be 0
    }

    It 'writes to the sandbox with -TargetRepoOverride' {
        Invoke-TestApply -Results $script:Results -TargetRepoOverride 'me/sandbox' | Out-Null

        @($script:Calls | Where-Object Method -EQ 'PUT').Endpoint | Should -Be @('repos/me/sandbox/contents/avm/res/net/thing/metadata.json', 'repos/me/sandbox/contents/terraform/terraform-azurerm-avm-res-net-thing/metadata.json')
        $script:GhCalls | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-AvmOwnerAuditGh' {
    It 'returns trimmed output on success' {
        Mock Invoke-GitHubCliWithRetry { @(@{ success = $true; output = "  {`"a`":1}  " }) }
        $r = Invoke-AvmOwnerAuditGh -Arguments @('api', 'user')
        $r.Success | Should -BeTrue
        $r.Output | Should -Be '{"a":1}'
    }
    It 'maps the HTTP status code from the error output' {
        Mock Invoke-GitHubCliWithRetry { @(@{ success = $false; exitCode = 1; error = 'gh: Not Found (HTTP 404)' }) }
        $r = Invoke-AvmOwnerAuditGh -Arguments @('api', 'orgs/Azure/members/nobody')
        $r.Success | Should -BeFalse
        $r.StatusCode | Should -Be 404
    }
    It 'treats exhausted retries without error text as a failure' {
        Mock Invoke-GitHubCliWithRetry { @(@{ success = $false }) }
        (Invoke-AvmOwnerAuditGh -Arguments @('api', 'user')).StatusCode | Should -Be 0
    }
    It 'retries transient 5xx responses through the shared wrapper' {
        Mock Invoke-GitHubCliWithRetry { @(@{ success = $true; output = '' }) }
        Invoke-AvmOwnerAuditGh -Arguments @('api', 'user') | Out-Null
        Should -Invoke Invoke-GitHubCliWithRetry -Times 1 -ParameterFilter { $retryOn -contains 'HTTP 502' -and $literalArguments }
    }
}

Describe 'Test-AvmOwnerAuditGhResource' {
    It 'returns $false for 404 and throws for other failures' {
        Mock Invoke-AvmOwnerAuditGh { [pscustomobject]@{ Success = $false; StatusCode = 404; Output = ''; Error = 'HTTP 404' } }
        Test-AvmOwnerAuditGhResource -Endpoint 'orgs/Azure/members/x' | Should -BeFalse
        Mock Invoke-AvmOwnerAuditGh { [pscustomobject]@{ Success = $false; StatusCode = 403; Output = ''; Error = 'HTTP 403' } }
        { Test-AvmOwnerAuditGhResource -Endpoint 'orgs/Azure/members/x' } | Should -Throw
    }
}