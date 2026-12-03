Describe 'Terraform release reusable workflows' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $script:root = $root
        $script:release = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-release.yml'
        ) -Raw
        $script:runtime = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-module-runtime-release.yml'
        ) -Raw
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:releaseDefinition = ConvertFrom-Yaml $script:release
        $script:runtimeDefinition = ConvertFrom-Yaml $script:runtime
        $approvalStep = @($script:runtimeDefinition.jobs.release.steps |
                Where-Object { $_.name -ceq 'Verify release approval protection' })[0]
        $script:approvalScript = [scriptblock]::Create([string]$approvalStep.run)
    }

    It 'restricts manual release planning and tag creation to Azure/avm main' {
        $script:release | Should -Match "github\.repository == 'Azure/avm'"
        $script:release | Should -Match "context\.repo\.repo !== 'avm'"
        $script:release | Should -Match "context\.eventName !== 'workflow_dispatch'"
        $script:runtime | Should -Match "github\.repository == 'Azure/avm'"
        $script:runtime | Should -Match "github\.ref == 'refs/heads/main'"
    }

    It 'uses approval plus final plan revalidation before tag-only creation' {
        $script:release | Should -Match 'Initialize-AvmTerraformReleaseMatrix'
        $script:release | Should -Match 'publishingModuleJson'
        $script:release | Should -Match 'proposalId'
        $script:runtime | Should -Match "environment:.*format\('tf-\{0\}-release', inputs\.moduleId\)"
        $script:runtime | Should -Match 'Verify release approval protection'
        $script:runtime | Should -Match 'required-reviewer protection rule'
        $script:runtime | Should -Match 'release-protection\.json'
        $script:runtime | Should -Match 'avm-terraform-release-protection\.schema\.json'
        $script:runtime | Should -Match 'sole reviewer'
        $script:runtime | Should -Match 'can_admins_bypass'
        $script:runtime | Should -Match 'actions: read'
        $script:runtime | Should -Match '(?s)Set-AvmTerraformReleaseTags .*?-WhatIf'
        $script:runtime | Should -Match '(?s)Set-AvmTerraformReleaseTags .*?-Confirm:\$false'
        $script:runtime | Should -Match 'ExpectedProposalId'
        $script:runtime | Should -Match 'releases/tags'
        $script:runtime | Should -Match 'concurrency:\r?\n\s+group: avm-publish-\$\{\{ inputs\.moduleId \}\}'
    }

    It 'does not export, publish, or invoke repository sync' {
        $combined = $script:release + $script:runtime
        $combined | Should -Not -Match 'Invoke-RepositorySync|terraform-(?:publish|publish)|gh release|Registry'
        $combined | Should -Not -Match 'Invoke-AvmTest|avm .*?test|terraform test'
        $combined | Should -Not -Match 'version\.json|CHANGELOG\.md'
    }

    It 'creates a module matrix and accounts for every selected request' {
        $script:release | Should -Match 'fail-fast: false'
        $script:release | Should -Match 'matrix: \$\{\{ fromJSON\(needs\.initialize\.outputs\.moduleMatrix\) \}\}'
        $script:release | Should -Match 'moduleMatrix'
        $script:release | Should -Match 'hasModules'
        $script:release | Should -Match '"hasModules=\$hasModules"'
        $script:release | Should -Match 'actions: read'
        $script:release | Should -Match 'modulePath:'
    }

    It 'keeps release and approval inline PowerShell parseable' {
        $initialize = $script:releaseDefinition.jobs.initialize.steps[-1].run
        $releaseSteps = @($script:runtimeDefinition.jobs.release.steps |
                Where-Object { $_.PSObject.Properties['run'] } |
                ForEach-Object { $_.run })
        { [scriptblock]::Create([string]$initialize) } | Should -Not -Throw
        foreach ($body in $releaseSteps) {
            { [scriptblock]::Create([string]$body) } | Should -Not -Throw
        }
    }

    It 'fails a v1+ release unless the configured engineering team is the sole reviewer and admins cannot bypass' {
        $runnerTemp = Join-Path $TestDrive 'runner-temp'
        $resourceRoot = Join-Path $runnerTemp 'avm-authoring' 'Resources'
        New-Item -ItemType Directory -Path (
            Join-Path $resourceRoot 'terraform'
        ) -Force | Out-Null
        New-Item -ItemType Directory -Path (
            Join-Path $resourceRoot 'Schemas' 'v1'
        ) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:root 'src' 'Avm.Authoring' 'Resources' 'terraform' 'release-protection.json') `
            -Destination (Join-Path $resourceRoot 'terraform' 'release-protection.json')
        Copy-Item -LiteralPath (
            Join-Path $script:root 'src' 'Avm.Authoring' 'Resources' 'Schemas' 'v1' 'avm-terraform-release-protection.schema.json'
        ) -Destination (
            Join-Path $resourceRoot 'Schemas' 'v1' 'avm-terraform-release-protection.schema.json'
        )
        $run = {
            function gh {
                param([Parameter(ValueFromRemainingArguments)] [string[]] $Arguments)
                $global:LASTEXITCODE = 0
                @{
                    can_admins_bypass        = $env:TEST_ADMIN_BYPASS -ceq 'true'
                    deployment_branch_policy = @{
                        protected_branches     = $true
                        custom_branch_policies = $false
                    }
                    protection_rules         = @(@{
                            type      = 'required_reviewers'
                            reviewers = @(
                                [ordered]@{ type = 'Team'; reviewer = @{ id = 17891492 } }
                            ) + @(
                                if ($env:TEST_EXTRA_REVIEWER -ceq 'true') {
                                    [ordered]@{ type = 'User'; reviewer = @{ id = 7 } }
                                }
                            )
                        })
                } | ConvertTo-Json -Depth 20 -Compress
            }
            $env:MODULE_ID = 'avm-ptn-example-repo'
            $env:VERSION = '1.0.0'
            $env:RUNNER_TEMP = $runnerTemp
            & $script:approvalScript
        }

        $env:TEST_EXTRA_REVIEWER = 'false'
        $env:TEST_ADMIN_BYPASS = 'false'
        $previousRunnerTemp = $env:RUNNER_TEMP
        try {
            $run | Should -Not -Throw
            $env:TEST_EXTRA_REVIEWER = 'true'
            $run | Should -Throw '*sole reviewer*'
            $env:TEST_EXTRA_REVIEWER = 'false'
            $env:TEST_ADMIN_BYPASS = 'true'
            $run | Should -Throw '*disable administrator bypass*'
        }
        finally {
            foreach ($name in @(
                    'MODULE_ID', 'VERSION', 'RELEASE_REVIEWER_TEAM_ID', 'RUNNER_TEMP',
                    'TEST_EXTRA_REVIEWER', 'TEST_ADMIN_BYPASS'
                )) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
            if ($null -eq $previousRunnerTemp) {
                Remove-Item Env:RUNNER_TEMP -ErrorAction SilentlyContinue
            }
            else {
                $env:RUNNER_TEMP = $previousRunnerTemp
            }
        }
    }
}
