BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $workflowPath = Join-Path $root '.github' 'workflows' 'repository-management-resource-name-rules-sync.yml'
    $workflowText = Get-Content -Raw -Path $workflowPath
    $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
    $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
    $definition = ConvertFrom-Yaml -Yaml $workflowText
    $publishStep = $definition.jobs.publish.steps | Where-Object name -EQ 'Validate and publish resource name rules'
}

Describe 'Resource name rules sync workflow' {
    It 'uses the weekly schedule and trusted main guard' {
        $workflowText | Should -Match "(?m)^    - cron: '23 6 \* \* 1'$"
        $guard = [regex]::Match($workflowText,
            '(?ms)^  collect:\r?\n    name: [^\r\n]+\r?\n    if: >-\r?\n(?<body>.*?)(?=^    runs-on:)')
        $guard.Success | Should -BeTrue
        ($guard.Groups['body'].Value.Trim() -replace '\s+', ' ') | Should -BeExactly (
            "github.repository == 'Azure/azure-verified-modules-tools' && " +
            '!github.event.repository.fork && ' +
            "github.ref == 'refs/heads/main' && " +
            "github.workflow_ref == 'Azure/azure-verified-modules-tools/.github/workflows/repository-management-resource-name-rules-sync.yml@refs/heads/main'")
        $workflowText | Should -Match '(?m)^concurrency:\r?\n  group: repository-management-resource-name-rules-sync\r?\n  cancel-in-progress: false$'
        ([regex]::Matches($workflowText, '(?m)^    environment: avm$')).Count | Should -Be 2
    }

    It 'targets the Azure avm module and skips cleanly until it lands' {
        $workflowText | Should -Match '(?ms)repository: Azure/avm\s+path: avm'
        $workflowText | Should -Match "Test-Path -LiteralPath 'tf/utl/naming' -PathType Container"
        $workflowText | Should -Match '::notice::tf/utl/naming is not present'
        $workflowText | Should -Match 'available=false'
        $workflowText | Should -Not -Match 'terraform-azure-avm-utl-naming'
    }

    It 'runs naming test and update scripts without its legacy publisher' {
        $workflowText | Should -Match 'Test-ResourceNameRules\.ps1'
        $workflowText | Should -Match 'Update-ResourceNameRules\.ps1'
        $workflowText | Should -Not -Match 'Publish-ResourceNameRules\.ps1'
        $workflowText | Should -Match 'resource-name-rules\.json'
        $workflowText | Should -Not -Match '\.sh\b'
    }

    It 'keeps collection tokenless and publishes with the shared scoped writer' {
        $collectText = [regex]::Match(
            $workflowText, '(?ms)^  collect:\r?\n(?<body>.*?)(?=^  publish:)').Groups['body'].Value
        $collectText | Should -Not -Match 'create-github-app-token'
        $collectText | Should -Not -Match 'AVM_APP_PRIVATE_KEY'
        $workflowText | Should -Match '(?ms)repositories: avm\s+permission-contents: write\s+permission-pull-requests: write'
        $publishStep.run | Should -Match 'Publish-AvmDataSync\.ps1'
        $publishStep.run | Should -Match '-ModuleName naming'
        $publishStep.env.AVM_APP_SLUG | Should -BeExactly '${{ steps.app-token.outputs.app-slug }}'
    }
}
