Describe 'Terraform standalone publication rehearsal workflow' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $script:publish = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-publish.yml'
        ) -Raw
        $script:repoSync = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'repository-management-sync.yml'
        ) -Raw
        $script:release = Get-Content -LiteralPath (
            Join-Path $root '.github' 'workflows' 'terraform-module-runtime-release.yml'
        ) -Raw
        $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
        $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
        $script:publishDefinition = ConvertFrom-Yaml $script:publish
    }

    It 'scans only publishing-only modules on schedule or manual dispatch' {
        $script:publish | Should -Match '(?m)^  schedule:'
        $script:publish | Should -Match '(?m)^  workflow_dispatch:'
        $script:publish | Should -Match "\.migration\.mode -ceq 'publishing-only'"
        $script:publish | Should -Match 'matching-refs/tags'
        $script:publish | Should -Match 'max-parallel: 5'
        $script:publish | Should -Match '"hasModules=\$hasModules"'
        $script:publish | Should -Match 'Get-AvmTerraformMonorepoModuleIndex'
        $script:publish | Should -Match '-TerraformModule \$terraformMonorepoModule'
        $script:repoSync | Should -Match 'Get-AvmTerraformMonorepoModuleIndex'
        $script:repoSync | Should -Match '-terraformMonorepoModule \$terraformMonorepoModule'
    }

    It 'groups ordered pending versions into one matrix entry per module' {
        $script:publish | Should -Match 'pendingVersions = ConvertTo-Json'
        $script:publish | Should -Match 'later target version exists'
        $script:publish | Should -Match 'matrix: \$\{\{ fromJSON\(needs\.prepare\.outputs\.matrix\) \}\}'
        $script:publish | Should -Match 'fail-fast: false'
        $script:publish | Should -Match 'Get-Refs -Repository \$migration\.Repository\)'
        $script:publish | Should -Match 'refs/tags/\$normalizedVersion'
        $script:publish | Should -Match 'refs/tags/v\$normalizedVersion'
        $script:publish | Should -Match 'newer than the mapped source'
    }

    It 'rechecks target tags immediately before isolated export rehearsal' {
        $script:publish | Should -Match "'ls-remote', '--tags', '--refs'"
        $script:publish | Should -Match 'Export-AvmTerraformModule'
        $script:publish | Should -Match 'repository-sync.*publishing-files'
        $script:publish | Should -Not -Match 'POLICY_SOURCE_(REPOSITORY|REF)'
        $script:publish | Should -Match 'trusted target repository ID changed'
        $script:publish | Should -Match '\.Repository -cne \$env:REPOSITORY'
        $script:publish | Should -Match 'The scanned source tag.*changed'
        $script:publish | Should -Match 'if \(\$LASTEXITCODE -ne 0\)'
        $script:publish | Should -Match 'Get-AvmTerraformPublicationState'
        $script:publish | Should -Match "State -ceq 'conflicting'"
        $script:publish | Should -Match 'Get-AvmCatalogTerraformRegistryVersion'
        $script:publish | Should -Match "(?s)terraform.*init.*backend=false"
    }

    It 'serializes release, publisher and policy work by stable module ID' {
        $script:publish | Should -Match 'group: avm-publish-\$\{\{ matrix\.moduleId \}\}'
        $script:release | Should -Match 'group: avm-publish-\$\{\{ inputs\.moduleId \}\}'
        $script:repoSync | Should -Match 'group: avm-publish-\$\{\{ matrix\.repoId \}\}'
        $combined = $script:publish + $script:repoSync + $script:release
        @([regex]::Matches($combined, 'cancel-in-progress: false')).Count | Should -BeGreaterOrEqual 3
    }

    It 'does not mutate production refs in the rehearsal foundation' {
        $script:publish | Should -Not -Match 'git (?:push|tag)|gh release create|refs/heads/main'
        $script:publish | Should -Not -Match 'terraform test|Invoke-AvmPrCheck|Invoke-AvmPreCommit'
    }

    It 'keeps both inline PowerShell workflow bodies parseable' {
        foreach ($job in @('prepare', 'rehearse')) {
            $body = $script:publishDefinition.jobs[$job].steps[-1].run
            { [scriptblock]::Create([string]$body) } | Should -Not -Throw
        }
    }
}
