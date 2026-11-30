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
    }

    It 'scans only publishing-only modules on schedule or manual dispatch' {
        $script:publish | Should -Match '(?m)^  schedule:'
        $script:publish | Should -Match '(?m)^  workflow_dispatch:'
        $script:publish | Should -Match "\.migration\.mode -ceq 'publishing-only'"
        $script:publish | Should -Match 'matching-refs/tags'
        $script:publish | Should -Match 'max-parallel: 5'
        $script:publish | Should -Match '"hasModules=\$hasModules"'
    }

    It 'groups ordered pending versions into one matrix entry per module' {
        $script:publish | Should -Match 'pendingVersions = ConvertTo-Json'
        $script:publish | Should -Match 'later target version exists'
        $script:publish | Should -Match 'matrix: \$\{\{ fromJSON\(needs\.prepare\.outputs\.matrix\) \}\}'
        $script:publish | Should -Match 'fail-fast: false'
    }

    It 'rechecks target tags immediately before isolated export rehearsal' {
        $script:publish | Should -Match 'git ls-remote --tags --refs'
        $script:publish | Should -Match 'Export-AvmTerraformModule'
        $script:publish | Should -Match 'POLICY_SOURCE_REF'
        $script:publish | Should -Match 'trusted target repository ID changed'
        $script:publish | Should -Match '\.Repository -cne \$env:REPOSITORY'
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
}
