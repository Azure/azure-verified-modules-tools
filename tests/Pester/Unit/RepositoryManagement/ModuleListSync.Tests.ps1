BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:originalBotLogin = $env:AVM_APP_BOT_LOGIN
    $script:originalBotUserId = $env:AVM_APP_BOT_USER_ID
    $sharedLib = Join-Path $root 'repository-management' 'repository-sync' 'scripts' 'lib'
    $reviewerRoutingLib = Join-Path $root 'repository-management' 'reviewer-routing' 'scripts' 'lib'
    $lib = Join-Path $root 'repository-management' 'module-list-sync' 'scripts' 'lib'
    . (Join-Path $sharedLib 'RetryHelpers.ps1')
    . (Join-Path $sharedLib 'RepoTree.ps1')
    . (Join-Path $sharedLib 'RepositoryFileSync.ps1')
    . (Join-Path $reviewerRoutingLib 'RepositoryFileAccess.ps1')
    . (Join-Path $reviewerRoutingLib 'ModuleOwners.ps1')
    . (Join-Path $reviewerRoutingLib 'RunSummary.ps1')
    . (Join-Path $lib 'ModuleListSync.ps1')

    function New-ModuleDropdownFixtureContent {
        @'
name: AVM - Module Issue
body:
  - type: dropdown
    id: module-name-dropdown
    attributes:
      label: Module Name
      options:
        - ""
        - "avm/ptn/foo/bar"
        - "avm/ptn/foo/baz"
        - "avm/res/aaa/bbb"
        - "avm/res/ccc/ddd"
        - "avm/utl/types/avm-common-types"
    validations:
      required: true
'@
    }

    function New-TerraformModuleDropdownFixtureContent {
        @'
name: AVM - Module Issue
body:
  - type: dropdown
    id: module-name-dropdown
    attributes:
      label: Module Name
      options:
        - ""
        - "tf/ptn/example-repo"
        - "tf/utl/regions"
    validations:
      required: true
'@
    }
}

AfterAll {
    $env:AVM_APP_BOT_LOGIN = $script:originalBotLogin
    $env:AVM_APP_BOT_USER_ID = $script:originalBotUserId
}

Describe 'Get-AvmModuleListSyncCatalogModulePaths' {
    It 'groups Available modules by category and drops other repositories/statuses' {
        Mock Get-AvmReviewerRoutingCatalogIndex {
            @{
                'avm/res/aaa/bbb' = @{ modulePath = 'avm/res/aaa/bbb'; moduleStatus = 'Available'; parentModule = $null }
                'avm/ptn/foo/bar' = @{ modulePath = 'avm/ptn/foo/bar'; moduleStatus = 'Available'; parentModule = $null }
                'avm/res/zzz/yyy' = @{ modulePath = 'avm/res/zzz/yyy'; moduleStatus = 'Deprecated'; parentModule = $null }
            }
        }
        $result = Get-AvmModuleListSyncCatalogModulePaths -Repository 'Azure/bicep-registry-modules'
        $result.res | Should -Be @('avm/res/aaa/bbb')
        $result.ptn | Should -Be @('avm/ptn/foo/bar')
        $result.utl | Should -HaveCount 0
    }

    It 'includes Orphaned modules alongside Available and drops Proposed/Deprecated' {
        Mock Get-AvmReviewerRoutingCatalogIndex {
            @{
                'avm/res/aaa/bbb' = @{ modulePath = 'avm/res/aaa/bbb'; moduleStatus = 'Available'; parentModule = $null }
                'avm/res/ccc/ddd' = @{ modulePath = 'avm/res/ccc/ddd'; moduleStatus = 'Orphaned'; parentModule = $null }
                'avm/res/eee/fff' = @{ modulePath = 'avm/res/eee/fff'; moduleStatus = 'Proposed'; parentModule = $null }
                'avm/res/ggg/hhh' = @{ modulePath = 'avm/res/ggg/hhh'; moduleStatus = 'Deprecated'; parentModule = $null }
            }
        }
        $result = Get-AvmModuleListSyncCatalogModulePaths -Repository 'Azure/bicep-registry-modules'
        $result.res | Should -Be @('avm/res/aaa/bbb', 'avm/res/ccc/ddd')
    }

    It 'includes only top-level Available/Orphaned modules and drops top-level Proposed/Deprecated and all child modules' {
        Mock Get-AvmReviewerRoutingCatalogIndex {
            @{
                'avm/res/top-available' = @{ modulePath = 'avm/res/top-available'; moduleStatus = 'Available'; parentModule = $null }
                'avm/res/top-orphaned' = @{ modulePath = 'avm/res/top-orphaned'; moduleStatus = 'Orphaned'; parentModule = $null }
                'avm/res/top-proposed' = @{ modulePath = 'avm/res/top-proposed'; moduleStatus = 'Proposed'; parentModule = $null }
                'avm/res/top-deprecated' = @{ modulePath = 'avm/res/top-deprecated'; moduleStatus = 'Deprecated'; parentModule = $null }
                'avm/res/child-available' = @{ modulePath = 'avm/res/child-available'; moduleStatus = 'Available'; parentModule = 'avm/res/top-available' }
                'avm/res/child-orphaned' = @{ modulePath = 'avm/res/child-orphaned'; moduleStatus = 'Orphaned'; parentModule = 'avm/res/top-orphaned' }
            }
        }
        $result = Get-AvmModuleListSyncCatalogModulePaths -Repository 'Azure/bicep-registry-modules'
        $result.res | Should -Be @('avm/res/top-available', 'avm/res/top-orphaned')
    }

    It 'uses the Terraform catalog profile and accepts only tf paths from Azure avm' {
        Mock Get-AvmReviewerRoutingCatalogIndex {
            @{
                'tf/ptn/example-repo' = @{ modulePath = 'tf/ptn/example-repo'; moduleStatus = 'Available'; parentModule = $null }
                'tf/utl/regions' = @{ modulePath = 'tf/utl/regions'; moduleStatus = 'Available'; parentModule = $null }
                'tf/res/child' = @{ modulePath = 'tf/res/child'; moduleStatus = 'Available'; parentModule = 'tf/res/parent' }
                'avm/res/wrong-ecosystem' = @{ modulePath = 'avm/res/wrong-ecosystem'; moduleStatus = 'Available'; parentModule = $null }
            }
        }

        $result = Get-AvmModuleListSyncCatalogModulePaths -Repository 'Azure/avm' -Ecosystem 'terraform'

        $result.ptn | Should -Be @('tf/ptn/example-repo')
        $result.res | Should -HaveCount 0
        $result.utl | Should -Be @('tf/utl/regions')
        Should -Invoke Get-AvmReviewerRoutingCatalogIndex -Times 1 -ParameterFilter {
            $Repository -ceq 'Azure/avm' -and $Ecosystem -ceq 'terraform'
        }
    }

    It 'fails when the Terraform profile has no eligible modules' {
        Mock Get-AvmReviewerRoutingCatalogIndex { @{} }

        { Get-AvmModuleListSyncCatalogModulePaths -Repository 'Azure/avm' -Ecosystem 'terraform' } |
            Should -Throw '*no eligible*'
    }

    It 'preserves the Bicep empty-list behavior' {
        Mock Get-AvmReviewerRoutingCatalogIndex { @{} }

        $result = Get-AvmModuleListSyncCatalogModulePaths -Repository 'Azure/bicep-registry-modules'

        $result.ptn | Should -HaveCount 0
        $result.res | Should -HaveCount 0
        $result.utl | Should -HaveCount 0
    }
}

Describe 'Resolve-AvmModuleDropdownSync' {
    BeforeEach {
        $script:content = New-ModuleDropdownFixtureContent
        $script:desired = @{
            ptn = @('avm/ptn/foo/bar', 'avm/ptn/foo/baz')
            res = @('avm/res/aaa/bbb', 'avm/res/ccc/ddd')
            utl = @('avm/utl/types/avm-common-types')
        }
    }

    It 'reports no change when the dropdown already matches the catalog' {
        $result = Resolve-AvmModuleDropdownSync -Content $script:content -DesiredModulePaths $script:desired
        $result.Changed | Should -BeFalse
        $result.Added | Should -HaveCount 0
        $result.Removed | Should -HaveCount 0
    }

    It 'removes commented module options, preserves other YAML, and is idempotent' {
        $obsolete = @(
            '        # - "avm/ptn/avd-lza/legacy-one"'
            '        # - "avm/ptn/avd-lza/legacy-two"'
            '        # - "avm/ptn/avd-lza/legacy-three"'
            '        # - "avm/ptn/avd-lza/legacy-four"'
        ) -join "`n"
        $expected = $script:content.Replace('body:', "# Keep this form note.`nbody:").
            Replace('    validations:', "    # Keep this dropdown note.`n    validations:")
        $withComments = $expected.Replace(
            '        - "avm/res/aaa/bbb"',
            "$obsolete`n        - `"avm/res/aaa/bbb`"")
        $withComments | Should -Not -BeExactly $expected

        $result = Resolve-AvmModuleDropdownSync -Content $withComments -DesiredModulePaths $script:desired
        $result.Changed | Should -BeTrue
        $result.Added | Should -HaveCount 0
        $result.Removed | Should -HaveCount 0
        $result.Content | Should -BeExactly $expected

        $again = Resolve-AvmModuleDropdownSync -Content $result.Content -DesiredModulePaths $script:desired
        $again.Changed | Should -BeFalse
        $again.Content | Should -BeExactly $result.Content
    }

    It 'detects a module missing from the dropdown' {
        $script:desired.res += 'avm/res/new/module'
        $result = Resolve-AvmModuleDropdownSync -Content $script:content -DesiredModulePaths $script:desired
        $result.Changed | Should -BeTrue
        $result.Added | Should -Contain 'avm/res/new/module'
        $result.Content | Should -Match '"avm/res/new/module"'
    }

    It 'detects a module no longer in the catalog and drops it' {
        $script:desired.res = @('avm/res/aaa/bbb')
        $result = Resolve-AvmModuleDropdownSync -Content $script:content -DesiredModulePaths $script:desired
        $result.Changed | Should -BeTrue
        $result.Removed | Should -Contain 'avm/res/ccc/ddd'
        $result.Content | Should -Not -Match '"avm/res/ccc/ddd"'
    }

    It 'corrects an out-of-order active entry' {
        $search = "        - `"avm/res/aaa/bbb`"`n        - `"avm/res/ccc/ddd`""
        $unsorted = $script:content.Replace(
            $search,
            "        - `"avm/res/ccc/ddd`"`n        - `"avm/res/aaa/bbb`"")
        $unsorted | Should -Not -Be $script:content
        $result = Resolve-AvmModuleDropdownSync -Content $unsorted -DesiredModulePaths $script:desired
        $result.Changed | Should -BeTrue
        ($result.Content -split "`n" | Where-Object { $_ -match '"avm/res/' }) | Should -Be @('        - "avm/res/aaa/bbb"', '        - "avm/res/ccc/ddd"')
    }

    It 'throws when the dropdown block cannot be found' {
        { Resolve-AvmModuleDropdownSync -Content "no dropdown here`n" -DesiredModulePaths $script:desired } | Should -Throw
    }

    It 'reconciles Terraform options and preserves the Bicep form shape' {
        $content = New-TerraformModuleDropdownFixtureContent
        $desired = @{
            ptn = @('tf/ptn/example-repo')
            res = @()
            utl = @('tf/utl/regions', 'tf/utl/types/avm-common-types')
        }

        $result = Resolve-AvmModuleDropdownSync -Content $content -DesiredModulePaths $desired `
            -Ecosystem 'terraform'

        $result.Changed | Should -BeTrue
        $result.Added | Should -Be @('tf/utl/types/avm-common-types')
        $result.Removed | Should -HaveCount 0
        $result.Content | Should -Match '"tf/ptn/example-repo"'
        $result.Content | Should -Match '"tf/utl/regions"'
        $result.Content | Should -Match '"tf/utl/types/avm-common-types"'
        $result.Content.Replace('        - "tf/utl/types/avm-common-types"' + "`n", '') |
            Should -Be $content
    }

    It 'is idempotent for an existing Terraform dropdown' {
        $content = New-TerraformModuleDropdownFixtureContent
        $desired = @{
            ptn = @('tf/ptn/example-repo')
            res = @()
            utl = @('tf/utl/regions')
        }

        $result = Resolve-AvmModuleDropdownSync -Content $content -DesiredModulePaths $desired `
            -Ecosystem 'terraform'

        $result.Changed | Should -BeFalse
        $result.Content | Should -BeExactly $content
    }
}

Describe 'New-AvmModuleListSyncPullRequestBody' {
    It 'lists added and removed module paths' {
        $body = New-AvmModuleListSyncPullRequestBody -Added @('avm/res/new/module') -Removed @('avm/res/old/module')
        $body | Should -Match 'avm/res/new/module'
        $body | Should -Match 'avm/res/old/module'
    }

    It 'omits empty added/removed sections' {
        $body = New-AvmModuleListSyncPullRequestBody -Added @() -Removed @()
        $body | Should -Not -Match '\*\*Added:\*\*'
        $body | Should -Not -Match '\*\*Removed:\*\*'
    }
}

Describe 'Invoke-AvmModuleListSync' {
    BeforeEach {
        $env:AVM_APP_BOT_LOGIN = 'configured-bot[bot]'
        $env:AVM_APP_BOT_USER_ID = '999999'
        Mock Get-AvmModuleListSyncCatalogModulePaths {
            @{
                ptn = @('avm/ptn/foo/bar', 'avm/ptn/foo/baz')
                res = @('avm/res/aaa/bbb', 'avm/res/ccc/ddd')
                utl = @('avm/utl/types/avm-common-types')
            }
        }
        Mock Get-AvmRepositoryFileAtRef { [pscustomobject]@{ Content = (New-ModuleDropdownFixtureContent); Sha = 'deadbeef' } }
        Mock Invoke-RepositoryFileSync { @{ HasChanges = $true; Status = 'Merged'; PullRequestUrl = 'https://github.com/Azure/bicep-registry-modules/pull/1' } }
    }

    It 'does not open a pull request when the dropdown already matches the catalog' {
        $result = Invoke-AvmModuleListSync -Repository 'Azure/bicep-registry-modules'
        $result.HasChanges | Should -BeFalse
        Should -Invoke Invoke-RepositoryFileSync -Times 0
    }

    It 'synchronizes when only obsolete commented module options differ' {
        Mock Get-AvmRepositoryFileAtRef {
            $content = (New-ModuleDropdownFixtureContent).Replace(
                '        - "avm/res/aaa/bbb"',
                "        # - `"avm/ptn/avd-lza/legacy`"`n        - `"avm/res/aaa/bbb`"")
            [pscustomobject]@{ Content = $content; Sha = 'deadbeef' }
        }
        $result = Invoke-AvmModuleListSync -Repository 'Azure/bicep-registry-modules'
        $result.HasChanges | Should -BeTrue
        Should -Invoke Invoke-RepositoryFileSync -Times 1 -ParameterFilter {
            $PlanHasChanges -and
            $GeneratedFiles['.github/ISSUE_TEMPLATE/avm_module_issue.yml'] -ceq (New-ModuleDropdownFixtureContent)
        }
    }

    It 'opens and auto-merges a pull request through the shared sync engine when drift is found' {
        Mock Get-AvmModuleListSyncCatalogModulePaths {
            @{
                ptn = @('avm/ptn/foo/bar', 'avm/ptn/foo/baz')
                res = @('avm/res/aaa/bbb', 'avm/res/ccc/ddd', 'avm/res/new/module')
                utl = @('avm/utl/types/avm-common-types')
            }
        }

        $result = Invoke-AvmModuleListSync -Repository 'Azure/bicep-registry-modules'
        $result.PullRequestUrl | Should -Be 'https://github.com/Azure/bicep-registry-modules/pull/1'
        Should -Invoke Invoke-RepositoryFileSync -Times 1 -ParameterFilter {
            -not $ReviewOnly -and -not $AutoMerge -and $VerifyCandidate -and
            $StableBranch -eq 'avm-bot/sync-module-dropdown' -and
            $Title -ceq 'chore(module-list): sync AVM module dropdown [skip ci]' -and
            $ExpectedActor.login -eq 'configured-bot[bot]' -and $ExpectedActor.id -eq 999999 -and
            $ExpectedActor.type -eq 'Bot' -and $PlanHasChanges -and
            $GeneratedFiles.ContainsKey('.github/ISSUE_TEMPLATE/avm_module_issue.yml')
        }
    }

    It 'synchronizes Terraform dropdown paths for Azure avm with the same verified sync engine' {
        Mock Get-AvmModuleListSyncCatalogModulePaths {
            @{
                ptn = @('tf/ptn/example-repo')
                res = @()
                utl = @('tf/utl/regions', 'tf/utl/types/avm-common-types')
            }
        }
        Mock Get-AvmRepositoryFileAtRef {
            [pscustomobject]@{ Content = (New-TerraformModuleDropdownFixtureContent); Sha = 'deadbeef' }
        }

        $result = Invoke-AvmModuleListSync -Repository 'Azure/avm' -Ecosystem 'terraform'

        $result.PullRequestUrl | Should -Be 'https://github.com/Azure/bicep-registry-modules/pull/1'
        Should -Invoke Get-AvmModuleListSyncCatalogModulePaths -Times 1 -ParameterFilter {
            $Repository -ceq 'Azure/avm' -and $Ecosystem -ceq 'terraform'
        }
        Should -Invoke Invoke-RepositoryFileSync -Times 1 -ParameterFilter {
            $Repository -ceq 'Azure/avm' -and $AutoMerge -and
            $Title -ceq 'chore(module-list): sync AVM module dropdown' -and
            $StableBranch -eq 'avm-bot/sync-module-dropdown' -and
            $GeneratedFiles['.github/ISSUE_TEMPLATE/avm_module_issue.yml'] -Match '"tf/utl/types/avm-common-types"'
        }
    }

    It 'fails before repository publication when the configured bot identity is missing' {
        $env:AVM_APP_BOT_USER_ID = ''
        Mock Get-AvmModuleListSyncCatalogModulePaths {
            @{
                ptn = @('avm/ptn/foo/bar', 'avm/ptn/foo/baz')
                res = @('avm/res/aaa/bbb', 'avm/res/ccc/ddd', 'avm/res/new/module')
                utl = @('avm/utl/types/avm-common-types')
            }
        }
        { Invoke-AvmModuleListSync -Repository 'Azure/bicep-registry-modules' } |
            Should -Throw '*AVM_APP_BOT_USER_ID*'
        Should -Invoke Invoke-RepositoryFileSync -Times 0
    }

    It 'logs which modules are added and removed and writes them to the job summary' {
        $previousSummary = $env:GITHUB_STEP_SUMMARY
        $env:GITHUB_STEP_SUMMARY = Join-Path $TestDrive 'summary.md'
        try {
            Mock Get-AvmModuleListSyncCatalogModulePaths {
                @{
                    ptn = @('avm/ptn/foo/bar', 'avm/ptn/foo/baz')
                    res = @('avm/res/aaa/bbb', 'avm/res/new/module')
                    utl = @('avm/utl/types/avm-common-types')
                }
            }
            $log = Invoke-AvmModuleListSync -Repository 'Azure/bicep-registry-modules' 6>&1 |
                Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | Out-String
            $log | Should -Match ([regex]::Escape('Azure/bicep-registry-modules module dropdown is out of sync: 1 added, 1 removed.'))
            $log | Should -Match ([regex]::Escape('Added: avm/res/new/module'))
            $log | Should -Match ([regex]::Escape('Removed: avm/res/ccc/ddd'))

            $summary = Get-Content -Raw -LiteralPath $env:GITHUB_STEP_SUMMARY
            $summary | Should -Match '(?m)^### Module dropdown sync\r?$'
            $summary | Should -Match ([regex]::Escape('Pull request: https://github.com/Azure/bicep-registry-modules/pull/1 (status: Merged).'))
            $summary | Should -Match ([regex]::Escape('| Added | `avm/res/new/module` |'))
            $summary | Should -Match ([regex]::Escape('| Removed | `avm/res/ccc/ddd` |'))
        }
        finally {
            $env:GITHUB_STEP_SUMMARY = $previousSummary
        }
    }
}

Describe 'Invoke-AvmModuleListSync diagnostics' {
    BeforeEach {
        Mock Get-AvmModuleListSyncCatalogModulePaths {
            @{
                ptn = @('avm/ptn/foo/bar', 'avm/ptn/foo/baz')
                res = @('avm/res/aaa/bbb', 'avm/res/ccc/ddd')
                utl = @('avm/utl/types/avm-common-types')
            }
        }
        Mock Get-AvmRepositoryFileAtRef { [pscustomobject]@{ Content = (New-ModuleDropdownFixtureContent); Sha = 'deadbeef' } }
    }

    It 'emits a progress marker before fetching or comparing anything' {
        $verboseOutput = Invoke-AvmModuleListSync -Repository 'Azure/bicep-registry-modules' -Verbose 4>&1 | Out-String
        $verboseOutput | Should -Match ([regex]::Escape('[1/1] Syncing module dropdown for [Azure/bicep-registry-modules]'))
    }

    It 'writes full exception detail and rethrows when pre-sync setup fails' {
        Mock Get-AvmModuleListSyncCatalogModulePaths { throw [System.InvalidOperationException]::new('catalog fetch boom') }
        $hostOutput = & {
            try { Invoke-AvmModuleListSync -Repository 'Azure/bicep-registry-modules' *>&1 }
            catch { "THREW: $($_.Exception.Message)" }
        } | Out-String
        $hostOutput | Should -Match 'catalog fetch boom'
        $hostOutput | Should -Match 'InvalidOperationException'
        $hostOutput | Should -Match 'THREW: catalog fetch boom'
    }
}

Describe 'Invoke-AvmModuleListSync entry point diagnostics' {
    BeforeAll {
        $script:entryPointPath = Join-Path $root 'repository-management' 'module-list-sync' 'scripts' 'Invoke-AvmModuleListSync.ps1'
        $script:entryPointText = Get-Content -Raw -Path $script:entryPointPath
    }

    It 'exists' {
        Test-Path $script:entryPointPath | Should -BeTrue
    }

    It 'wraps the sync invocation in a try/catch that prints a FATAL banner and rethrows' {
        $script:entryPointText | Should -Match '(?ms)try\s*\{\s*Invoke-AvmModuleListSync\b.*?\}\s*catch\s*\{.*?Write-Host\s+"FATAL:.*?Write-Host\s+\$_\.ScriptStackTrace.*?throw\s*\r?\n\}'
    }

    It 'accepts and forwards the validated ecosystem parameter' {
        $script:entryPointText | Should -Match "(?ms)\[ValidateSet\('bicep', 'terraform'\)\].*?\[string\] \`$Ecosystem = 'bicep'"
        $script:entryPointText | Should -Match '(?m)^        -Ecosystem \$Ecosystem -WhatIf:\$WhatIfPreference$'
    }
}

Describe 'Module dropdown sync workflow safety' {
    BeforeAll {
        $script:workflowPath = Join-Path $root '.github' 'workflows' 'repository-management-module-list-sync.yml'
        $script:workflowText = Get-Content -Raw -Path $script:workflowPath
        $script:triggerBlock = [System.Text.RegularExpressions.Regex]::Match(
            $script:workflowText, '(?ms)^on:\r?\n(.*?)(?=^\S)').Groups[1].Value
        $script:runBlocks = [System.Text.RegularExpressions.Regex]::Matches(
            $script:workflowText, '(?ms)^        run:\s*\|\r?\n(?<body>.*?)(?=^      - |\z)')
    }

    It 'exists' {
        Test-Path $script:workflowPath | Should -BeTrue
    }

    It 'is triggered only by its four-daily schedule, manual dispatch and guarded reusable call' {
        $triggerNames = @([System.Text.RegularExpressions.Regex]::Matches(
                $script:triggerBlock, '(?m)^  ([A-Za-z_]+):') |
            ForEach-Object { $_.Groups[1].Value })
        $triggerNames.Count | Should -Be 3
        $triggerNames | Should -Contain 'workflow_dispatch'
        $triggerNames | Should -Contain 'schedule'
        $triggerNames | Should -Contain 'workflow_call'
        $script:triggerBlock | Should -Match '(?m)^\s{2}workflow_dispatch:'
        $script:triggerBlock | Should -Match '(?m)^\s{2}schedule:'
        $script:triggerBlock | Should -Match '(?m)^\s{2}workflow_call:'
        $script:triggerBlock | Should -Not -Match '(?m)^\s{2}issues:'
        $script:triggerBlock | Should -Not -Match '(?m)^\s{2}pull_request:'
        $script:triggerBlock | Should -Not -Match '(?m)^\s{2}pull_request_target:'
        $script:triggerBlock | Should -Not -Match '(?m)^\s{2}workflow_run:'
    }

    It 'runs the offset cron without schedule-dependent expressions' {
        $crons = @([regex]::Matches($script:triggerBlock, "(?m)^    - cron: '([^']+)'$") |
            ForEach-Object { $_.Groups[1].Value })
        $crons | Should -HaveCount 1
        $crons[0] | Should -BeExactly '13 */6 * * *'
        $script:workflowText | Should -Not -Match 'github\.event\.schedule'
    }

    It 'maps the what-if input directly' {
        [regex]::Matches($script:triggerBlock, '(?ms)^      what_if:\r?\n.*?^        default:\s*true\s*$').Count |
            Should -Be 2
        $script:workflowText | Should -Match '(?m)^\s{10}WHAT_IF:\s*\$\{\{\s*inputs\.what_if\s*\}\}\s*$'
        $script:workflowText | Should -Match "\`$whatIf\s*=\s*\`$env:WHAT_IF\s*-eq\s*'true'"
    }

    It 'runs only from trusted main-branch workflows with target-only app tokens' {
        $guard = [regex]::Match($script:workflowText,
            '(?ms)^  sync:\r?\n    name: [^\r\n]+\r?\n    if: >-\r?\n(?<body>.*?)(?=^    runs-on:)')
        $guard.Success | Should -BeTrue
        ($guard.Groups['body'].Value.Trim() -replace '\s+', ' ') | Should -BeExactly (
            "github.repository == 'Azure/azure-verified-modules-tools' && " +
            "github.ref == 'refs/heads/main' && " +
            "(github.workflow_ref == 'Azure/azure-verified-modules-tools/.github/workflows/repository-management-module-list-sync.yml@refs/heads/main' || " +
            "github.workflow_ref == 'Azure/azure-verified-modules-tools/.github/workflows/module-metadata-sync.yml@refs/heads/main')")
        $script:workflowText | Should -Match '(?m)^permissions:\r?\n  contents: read$'
        $script:workflowText | Should -Match '(?m)^    environment: avm$'
        $script:workflowText | Should -Match '(?ms)id: bicep-app-token.*?repositories: bicep-registry-modules\s+permission-contents: write\s+permission-pull-requests: write'
        $script:workflowText | Should -Match '(?ms)id: avm-app-token.*?repositories: avm\s+permission-contents: write\s+permission-pull-requests: write'
        $script:workflowText | Should -Not -Match 'repositories: bicep-registry-modules,avm'
        $script:workflowText | Should -Not -Match 'secrets: inherit'
    }

    It 'uses each target-only token for its matching sync invocation' {
        $script:workflowText | Should -Match (
            "(?ms)-Repository 'Azure/bicep-registry-modules'\s+``\r?\n\s+-WhatIf:\`$whatIf")
        $script:workflowText | Should -Match (
            "(?ms)-Repository 'Azure/avm'\s+``\r?\n\s+-Ecosystem 'terraform'\s+``\r?\n\s+-WhatIf:\`$whatIf")
        $script:workflowText | Should -Match (
            '(?ms)name: Sync Bicep module dropdown list.*?GH_TOKEN: \$\{\{ steps\.bicep-app-token\.outputs\.token \}\}')
        $script:workflowText | Should -Match (
            '(?ms)name: Sync Azure avm module dropdown list.*?GH_TOKEN: \$\{\{ steps\.avm-app-token\.outputs\.token \}\}')
        ([regex]::Matches(
                $script:workflowText,
                '(?m)^\s*\./repository-management/module-list-sync/scripts/Invoke-AvmModuleListSync\.ps1\s+`$')).Count |
            Should -Be 2
    }

    It 'never interpolates ${{ }} expressions directly into a run: body' {
        $script:runBlocks.Count | Should -BeGreaterThan 0
        foreach ($match in $script:runBlocks) {
            $match.Groups['body'].Value | Should -Not -Match '\$\{\{'
        }
    }

    It 'imports Avm.Authoring in the work run block before invoking the repository-management script' {
        $workRunBlocks = @($script:runBlocks | Where-Object {
                $_.Groups['body'].Value -match '(?m)^\s*\./repository-management/.+\.ps1\b'
            })
        $workRunBlocks.Count | Should -BeGreaterThan 0
        foreach ($match in $workRunBlocks) {
            $runBody = $match.Groups['body'].Value
            $importIndex = $runBody.IndexOf('Import-Module Avm.Authoring -Force -ErrorAction Stop')
            $scriptIndex = [System.Text.RegularExpressions.Regex]::Match(
                $runBody, '(?m)^\s*\./repository-management/.+\.ps1\b').Index
            $importIndex | Should -BeGreaterThan -1
            $importIndex | Should -BeLessThan $scriptIndex
        }
    }

    It 'uses GH_TOKEN directly and clears native exit status after the work script' {
        $workRunBlocks = @($script:runBlocks | Where-Object {
                $_.Groups['body'].Value -match '(?m)^\s*\./repository-management/.+\.ps1\b'
            })
        $workRunBlocks.Count | Should -BeGreaterThan 0
        foreach ($match in $workRunBlocks) {
            $runBody = $match.Groups['body'].Value
            $runBody | Should -Not -Match '(?m)^\s*gh auth login\b'
            $scriptIndex = [System.Text.RegularExpressions.Regex]::Match(
                $runBody, '(?m)^\s*\./repository-management/.+\.ps1\b').Index
            $resetIndex = $runBody.LastIndexOf('$global:LASTEXITCODE = 0')
            $resetIndex | Should -BeGreaterThan $scriptIndex
            $runBody | Should -Match '(?s)\$global:LASTEXITCODE\s*=\s*0\s*\z'
        }
    }
}
