BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:workflow = Get-Content -LiteralPath (Join-Path $root '.github' 'workflows' 'repository-management-sync.yml') -Raw
    $script:configChecks = Get-Content -LiteralPath (Join-Path $root '.github' 'workflows' 'repository-management-config-test.yml') -Raw
    $script:retiredWorkflow = Join-Path $root '.github' 'workflows' 'repository-management-sync-repository.yml'
    $script:worker = [regex]::Match($script:workflow,
        '(?ms)^  sync-repository:\r?\n(?<body>.*?)(?=^  [a-z][a-z-]*:\r?\n|\z)').Groups['body'].Value
    $script:prepare = [regex]::Match($script:worker,
        '(?ms)\A.*?(?=^      - name: Configure validation tool cache\r?$)').Value
    $script:validate = [regex]::Match($script:worker,
        '(?ms)^      - name: Configure validation tool cache\r?\n.*?(?=^      - name: Inspect candidate\r?$)').Value
    $script:publish = [regex]::Match($script:worker,
        '(?ms)^      - name: Inspect candidate\r?\n.*\z').Value
}

Describe 'Repository sync candidate workflow' {
    It 'keeps configuration checks wired to the sync workflow and candidate entry points' {
        foreach ($pattern in @(
                '.github/workflows/repository-management-*.yml',
                'repository-management/**'
            )) {
            $script:configChecks | Should -Match ('(?m)^      - ''' + [regex]::Escape($pattern) + '''\r?$') -Because $pattern
        }
    }

    It 'runs one direct worker job for every repository without a nested reusable workflow' {
        $script:workflow | Should -Match '(?m)^  generate-matrix:\s*$'
        $script:worker | Should -Match 'fail-fast:\s*false'
        $script:worker | Should -Match 'include:\s*\$\{\{ fromJson\(needs\.generate-matrix\.outputs\.matrix\) \}\}'
        $script:worker | Should -Match '(?m)^    runs-on: ubuntu-latest\r?$'
        $script:worker | Should -Match '(?m)^    steps:\r?$'
        $script:worker | Should -Not -Match '(?m)^    uses:|secrets:\s*inherit'
        $script:workflow | Should -Not -Match '(?m)^  workflow_call:|inputs\.(repo_id|repo_name|repo_url|repo_metadata_json)\b'
        Test-Path -LiteralPath $script:retiredWorkflow | Should -BeFalse
        foreach ($binding in @(
                'REPO_ID: ${{ matrix.repoId }}',
                'SYNC_REPO_NAME: ${{ matrix.repoName }}',
                'REPO_URL: ${{ matrix.repoUrl }}',
                'REPO_META_DATA_JSON: ${{ toJson(matrix.repoMetaData) }}'
            )) {
            $script:worker | Should -Match ([regex]::Escape($binding))
        }
        $jobs = [regex]::Match($script:workflow, '(?ms)^jobs:\r?\n(?<body>.*)\z').Groups['body'].Value
        @([regex]::Matches($jobs, '(?m)^  ([a-z][a-z-]*):\r?$') |
            ForEach-Object { $_.Groups[1].Value }) | Should -Be @('generate-matrix', 'sync-repository', 'publish-monorepo-variables')
        $script:worker | Should -Match ([regex]::Escape('name: ''Manage repository and update files: ${{ matrix.repoName }}'''))
        $script:worker | Should -Match '(?m)^    environment: avm\r?$'
        $script:worker | Should -Match '(?m)^      cancel-in-progress: false\r?$'
        $script:worker | Should -Match '(?ms)^    defaults:\r?\n      run:\r?\n        working-directory: \./repository-management/repository-sync\r?$'
        $script:worker | Should -Match ([regex]::Escape("PROJECT_URL: 'https://github.com/orgs/Azure/projects/1011'"))
        $ids = @([regex]::Matches($script:worker, '(?m)^        id: (.+)\r?$') |
                ForEach-Object { $_.Groups[1].Value.Trim() })
        @($ids | Sort-Object -Unique).Count | Should -Be $ids.Count
    }

    It 'publishes Azure/avm test variables once per protected-main apply from verified module identities' {
        $script:worker | Should -Not -Match 'AVM_MONOREPO_VARIABLE_TOKEN|monorepo-variable-token'
        $script:worker | Should -Match ([regex]::Escape('SYNC_RECORD_MONOREPO_IDENTITY: ${{ github.ref == ''refs/heads/main'' && !inputs.plan_only && !inputs.allow_repository_branch_apply && matrix.monorepoTestIdentity }}'))
        $publisher = [regex]::Match($script:workflow, '(?ms)^  publish-monorepo-variables:\r?\n.*\z').Value
        $publisher | Should -Match '(?m)^    needs: \[generate-matrix, sync-repository\]\r?$'
        $publisher | Should -Match ([regex]::Escape('if: always() && needs.generate-matrix.result == ''success'' && github.ref == ''refs/heads/main'' && github.ref_protected && !inputs.plan_only && !inputs.allow_repository_branch_apply'))
        $publisher | Should -Match 'pattern: monorepo-identity-\*'
        $publisher | Should -Match '(?m)^          Import-Module Avm\.Authoring -ErrorAction Stop\r?$'
        $publisher | Should -Match 'Test-RepositoryMonorepoPublicationSuperseded -RunId \$env:GITHUB_RUN_ID'
        $script:workflow | Should -Match '(?m)^run-name: .*inputs\.plan_only && ''plan'' \|\| ''apply''.*inputs\.repositories \|\| ''All'''
        $publisher | Should -Match 'Publish-RepositoryMonorepoTestConfiguration -ModulePaths \$config\.terraformMonorepo\.testEnvironmentModules'
        $publisher | Should -Match 'Resolve-RepositorySyncPaused -Groups \$config\.repositoryGroups -RepoId \$repoId'
        $publisher | Should -Match '-PausedModulePaths \$pausedModulePaths'
        $publisher | Should -Not -Match 'outputs\.matrix\b'
        $publisher | Should -Match ([regex]::Escape("needs.generate-matrix.outputs.monorepoModules != '[]'"))
        $publisher | Should -Match ([regex]::Escape('MONOREPO_MODULES: ${{ needs.generate-matrix.outputs.monorepoModules }}'))
        $script:workflow | Should -Match ([regex]::Escape('monorepoModules: ${{ steps.matrix.outputs.monorepoModules }}'))
    }

    It 'keeps the phases ordered with separate Tools and monorepo checkouts' {
        foreach ($phase in @($script:prepare, $script:validate, $script:publish)) {
            $phase | Should -Not -BeNullOrEmpty
        }
        ([regex]::Matches($script:worker, 'uses: actions/checkout@')).Count | Should -Be 2
        $script:worker | Should -Match '(?m)^          repository: Azure/avm\r?$'
        $script:worker | Should -Match '(?m)^          path: \.avm-monorepo\r?$'
        $script:worker | Should -Not -Match 'steps\.cutover'
        $script:worker | Should -Not -Match '\.migration\.mode'
        $script:worker | Should -Not -Match 'uses: actions/download-artifact@'
        $script:prepare | Should -Match '(?m)^      - name: Run Terraform, reconcile repository settings and prepare file updates\r?$'
        $script:prepare | Should -Match '(?m)^          persist-credentials: false\r?$'
        foreach ($phase in @($script:validate, $script:publish)) {
            $phase | Should -Match ([regex]::Escape(
                    'CANDIDATE_DIRECTORY: ${{ runner.temp }}/avm-sync-candidates/${{ matrix.repoName }}'))
            $phase | Should -Match ([regex]::Escape(
                    'RECEIPT_DIRECTORY: ${{ runner.temp }}/avm-sync-validation/${{ matrix.repoName }}'))
        }
    }

    It 'scopes resolved controller ARM variables to the authoring integration job' {
        $script:worker | Should -Match 'Resolve-BamiSyncConfig.ps1'
        $script:worker | Should -Not -Match 'Resolve-BamiSyncConfig.ps1 -ExportArmEnvironment'
        $authoring = Get-Content -LiteralPath (Join-Path $root '.github' 'workflows' 'ci-authoring.yml') -Raw
        $authoring | Should -Match 'Resolve-BamiSyncConfig.ps1 -ExportArmEnvironment'
    }

    It 'reads BAMI variables through separate repo-scoped tokens before sync work' {
        $script:worker | Should -Match 'id: bami-avm-variables-token'
        $script:worker | Should -Match 'id: bami-bicep-variables-token'
        $permissions = @([regex]::Matches(
                $script:worker,
                '(?m)^          INPUT_PERMISSION-ACTIONS-VARIABLES: (read|write)$'
            ) | ForEach-Object { $_.Groups[1].Value })
        $permissions | Should -Be @('read', 'read')
        $script:worker | Should -Match '(?m)^          repositories: avm$'
        $script:worker | Should -Match '(?m)^          repositories: bicep-registry-modules$'
        $script:worker.IndexOf('Resolve BAMI sync configuration') |
            Should -BeLessThan $script:worker.IndexOf('Run Terraform, reconcile repository settings')
    }

    It 'uses one selected runtime and keeps forced file updates dispatch-only for <Scenario>' -TestCases @(
        @{ Scenario = 'schedule'; Event = 'schedule'; Runtime = 'gallery'; Compatible = $true; ForceInput = 'true'; ExpectedForce = $false }
        @{ Scenario = 'repository dispatch'; Event = 'repository_dispatch'; Runtime = 'gallery'; Compatible = $true; ForceInput = 'true'; ExpectedForce = $false }
        @{ Scenario = 'manual checkout with force'; Event = 'workflow_dispatch'; Runtime = 'checkout'; Compatible = $true; ForceInput = 'true'; ExpectedForce = $true }
        @{ Scenario = 'manual checkout without force'; Event = 'workflow_dispatch'; Runtime = 'checkout'; Compatible = $true; ForceInput = 'false'; ExpectedForce = $false }
        @{ Scenario = 'old Gallery package'; Event = 'schedule'; Runtime = 'gallery'; Compatible = $false }
    ) {
        param($Event, $Runtime, $Compatible, $ForceInput, $ExpectedForce)

        $script:prepare | Should -Match '(?m)^          SYNC_FORCE_FILE_UPDATE: \$\{\{ inputs\.force_file_update \}\}\r?$'
        $body = [regex]::Match($script:prepare,
            '(?ms)^      - name: Run Terraform, reconcile repository settings and prepare file updates\r?\n        run: \|\r?\n(?<body>.*?)^        shell: pwsh').Groups['body'].Value
        $run = [scriptblock]::Create($body)
        $fixture = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
        foreach ($kind in 'gallery', 'checkout') {
            $relative = if ($kind -eq 'gallery') { 'gallery' } else { 'src' }
            $path = Join-Path $fixture $relative 'Avm.Authoring'
            $null = New-Item -ItemType Directory -Path $path -Force
            @'
function Invoke-AvmPreCommit { param($RepoId) }
'@ | Set-Content -LiteralPath (Join-Path $path 'Avm.Authoring.psm1')
            if ($Compatible -or $kind -eq 'checkout') {
                @"
function Get-AvmTerraformMonorepoModuleIndex {
    param(`$RepositoryRoot, [switch] `$SkipModuleVersionCheck)
    [pscustomobject]@{ ModuleId = '$kind'; Root = `$RepositoryRoot }
}
"@ | Add-Content -LiteralPath (Join-Path $path 'Avm.Authoring.psm1')
            }
            New-ModuleManifest -Path (Join-Path $path 'Avm.Authoring.psd1') -RootModule 'Avm.Authoring.psm1' -FunctionsToExport '*'
        }
        $scripts = New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts')
        @'
param($terraformMonorepoModule, $authoringModulePath, [switch] $forceFileUpdate)
[pscustomobject]@{ Index = $terraformMonorepoModule; AuthoringPath = $authoringModulePath; ForceFileUpdate = $forceFileUpdate.IsPresent }
'@ | Set-Content -LiteralPath (Join-Path $scripts.FullName 'Invoke-RepositorySync.ps1')
        $workspace = @{
            GITHUB_WORKSPACE = $fixture
            RUNNER_TEMP = $fixture
            SYNC_EVENT = $Event
            SYNC_FORCE_FILE_UPDATE = [string] $ForceInput
            SYNC_REPO_NAME = 'fixture'
            USE_WORKFLOW_AUTHORING_SOURCE = ($Runtime -eq 'checkout').ToString().ToLowerInvariant()
            PSModulePath = (Join-Path $fixture 'gallery') + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
        }
        $previous = @{}
        $previousModule = Get-Module Avm.Authoring | Select-Object -First 1
        Push-Location $fixture
        try {
            Remove-Module Avm.Authoring -ErrorAction SilentlyContinue
            foreach ($name in $workspace.Keys) {
                $previous[$name] = [Environment]::GetEnvironmentVariable($name)
                [Environment]::SetEnvironmentVariable($name, $workspace[$name])
            }
            if ($Compatible) {
                $result = @(& $run)[-1]
                $result.Index.ModuleId | Should -BeExactly $Runtime
                $result.Index.Root | Should -BeExactly (Join-Path $fixture '.avm-monorepo')
                $result.ForceFileUpdate | Should -Be $ExpectedForce
                if ($Runtime -eq 'checkout') {
                    $result.AuthoringPath | Should -BeExactly (Join-Path $fixture 'src' 'Avm.Authoring' 'Avm.Authoring.psd1')
                }
                else { $result.AuthoringPath | Should -BeNullOrEmpty }
            }
            else {
                { & $run } | Should -Throw '*does not support repository sync metadata*'
            }
        }
        finally {
            Remove-Module Avm.Authoring -ErrorAction SilentlyContinue
            foreach ($name in $previous.Keys) {
                $value = $previous[$name]
                [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value))
            }
            if ($previousModule) { Import-Module $previousModule.Path -Global -ErrorAction Stop }
            Pop-Location
        }
    }

    It 'stops validation after preparation failures without passing preparation credentials to checks' {
        $script:validate | Should -Not -Match 'always\(\)'
        $script:validate | Should -Not -Match 'continue-on-error:'
        $script:worker | Should -Match '(?m)^      id-token:\s*write\r?$'
        $script:validate | Should -Match 'Invoke-RepositoryCandidate\.ps1 -Mode Validate'
        $script:validate | Should -Not -Match 'GH_TOKEN:|ARM_CLIENT_ID:|ARM_BACKEND_|azure/login@|create-github-app-token@'
        $script:validate | Should -Match 'name:\s*validated-\$\{\{ matrix\.repoName \}\}'
        $checks = [regex]::Match($script:validate,
            '(?ms)^      - name: Validate repository candidate\r?\n(?<body>.*?)(?=^      - name:|\z)').Groups['body'].Value
        $checks | Should -Not -Match '(?m)^        if:'
        $checks | Should -Match '(?m)^        id: validate-candidate\r?$'
    }

    It 'authenticates candidate tool downloads with the read-only job token' {
        $step = [regex]::Match($script:validate,
            '(?ms)^      - name: Validate repository candidate\r?\n(?<body>.*?)(?=^      - name:|\z)')
        $step.Success | Should -BeTrue
        $step.Groups['body'].Value | Should -Match '(?m)^          GITHUB_TOKEN: \$\{\{ github\.token \}\}\r?$'
        $script:worker | Should -Match '(?m)^      contents:\s*read\r?$'
        $script:worker | Should -Not -Match 'contents:\s*write'
    }

    It 'requires only the candidate profile without adding an integration or E2E gate' {
        $script:validate | Should -Match 'Invoke-RepositoryCandidate\.ps1 -Mode Validate'
        $script:validate | Should -Not -Match 'avm test (integration|e2e)|Invoke-AvmTest(Integration|E2E)'
        $script:workflow | Should -Not -Match '(?m)^  (integration-test|e2e-test):'
    }

    It 'publishes only after this repository validation passes and never for plan-only' {
        $step = [regex]::Match($script:publish,
            '(?ms)^      - name: Publish validated candidate\r?\n(?<body>.*?)(?=^      - name:|\z)')
        $step.Success | Should -BeTrue
        $step.Groups['body'].Value | Should -Match ([regex]::Escape(
                "if: `${{ !inputs.plan_only && steps.validate-candidate.outcome == 'success' }}"))
        $script:publish | Should -Match 'Invoke-RepositoryCandidate\.ps1 -Mode Publish'
        $script:publish | Should -Not -Match 'ARM_CLIENT_ID:|azure/login@'
        $script:prepare | Should -Match 'name:\s*candidate-\$\{\{ matrix\.repoName \}\}'
    }

    Context 'Candidate change output' {
        BeforeAll {
            $step = [regex]::Match($script:publish,
                '(?ms)^      - name: Inspect candidate\r?\n(?<body>.*?)(?=^      - name:|\z)')
            $step.Success | Should -BeTrue
            $step.Groups['body'].Value | Should -Match '(?m)^        id: candidate\r?$'
            $run = [regex]::Match($step.Groups['body'].Value,
                '(?ms)^        run: \|\r?\n(?<body>(?: {10}[^\r\n]*\r?\n|\r?\n)*)')
            $run.Success | Should -BeTrue
            $script:inspectCandidate = [scriptblock]::Create(($run.Groups['body'].Value -replace '(?m)^ {10}', ''))
        }

        BeforeEach {
            $script:previousCandidateEnvironment = @{}
            foreach ($name in @('CANDIDATE_DIRECTORY', 'GITHUB_OUTPUT')) {
                $script:previousCandidateEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            }
            $env:CANDIDATE_DIRECTORY = Join-Path $TestDrive 'candidate'
            $env:GITHUB_OUTPUT = 'candidate-output'
            $script:candidateOutput = [System.Collections.Generic.List[string]]::new()
            Mock Get-Content {
                ConvertTo-Json -InputObject @{ hasChanges = $script:candidateHasChanges } -Compress
            }
            Mock Out-File {
                param($InputObject)
                $script:candidateOutput.Add([string]$InputObject)
            } -RemoveParameterType Encoding
        }

        AfterEach {
            foreach ($name in $script:previousCandidateEnvironment.Keys) {
                $value = $script:previousCandidateEnvironment[$name]
                [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
            }
        }

        It 'writes the exact lowercase output for hasChanges=<HasChanges>' -ForEach @(
            @{ HasChanges = $true; Expected = 'true' }
            @{ HasChanges = $false; Expected = 'false' }
        ) {
            $script:candidateHasChanges = $HasChanges
            & $script:inspectCandidate
            $script:candidateOutput | Should -HaveCount 1
            $script:candidateOutput[0] | Should -BeExactly "has-changes=$Expected"
            Should -Invoke Get-Content -Exactly 1 -ParameterFilter {
                $LiteralPath -eq (Join-Path $env:CANDIDATE_DIRECTORY 'candidate.json') -and $Raw
            }
            Should -Invoke Out-File -Exactly 1 -ParameterFilter {
                $FilePath -eq $env:GITHUB_OUTPUT -and $Append -and $Encoding -eq 'utf8'
            }
        }

        It 'requests a publication token only for changed candidates and passes it to publication' {
            $token = [regex]::Match($script:publish,
                '(?ms)^      - name: Create publication GitHub App token\r?\n(?<body>.*?)(?=^      - name:|\z)')
            $token.Success | Should -BeTrue
            $token.Groups['body'].Value | Should -Match ([regex]::Escape(
                    "if: `${{ !inputs.plan_only && steps.validate-candidate.outcome == 'success' && steps.candidate.outputs.has-changes == 'true' }}"))
            $token.Groups['body'].Value | Should -Match '(?m)^        id: publication-token\r?$'
            $script:publish | Should -Match '(?m)^          GH_TOKEN: \$\{\{ steps\.publication-token\.outputs\.token \}\}\r?$'
        }
    }

    It 'propagates validation errors and uploads receipts only after successful checks' {
        $checks = [regex]::Match($script:validate,
            '(?ms)^      - name: Validate repository candidate\r?\n(?<body>.*?)(?=^      - name:|\z)').Groups['body'].Value
        $checks | Should -Match '(?m)^        shell: pwsh\r?$'
        $checks | Should -Match 'Invoke-RepositoryCandidate\.ps1 -Mode Validate'
        $checks | Should -Not -Match '(?i)\btry\s*\{|\bcatch\s*\{|\bexit\s+0\b|SilentlyContinue'
        $upload = [regex]::Match($script:validate,
            '(?ms)^      - name: Upload validation receipt\r?\n(?<body>.*?)(?=^      - name:|\z)').Groups['body'].Value
        $upload | Should -Match '(?m)^        if: success\(\)\r?$'
        $upload | Should -Match '(?m)^          if-no-files-found: error\r?$'
        $upload | Should -Match 'name: validated-\$\{\{ matrix\.repoName \}\}'
        $script:worker.IndexOf('Validate repository candidate') |
            Should -BeLessThan $script:worker.IndexOf('Upload validation receipt')
        $script:worker.IndexOf('Upload validation receipt') |
            Should -BeLessThan $script:worker.IndexOf('Publish validated candidate')
    }
}
