BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $workflowPath = Join-Path $root '.github' 'workflows' 'repository-management-regions-data-sync.yml'
    $workflowText = Get-Content -Raw -Path $workflowPath
    $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
    $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
    $definition = ConvertFrom-Yaml -Yaml $workflowText
    $collectStep = $definition.jobs.collect.steps | Where-Object name -EQ 'Regenerate locations data'
    $publishStep = $definition.jobs.publish.steps | Where-Object name -EQ 'Validate and publish regions data'
}

Describe 'Regions data sync workflow' {
    It 'uses the weekly schedule and trusted main guard without a feature gate' {
        $workflowText | Should -Match "(?m)^    - cron: '15 4 \* \* 0'$"
        $guard = [regex]::Match($workflowText,
            '(?ms)^  collect:\r?\n    name: [^\r\n]+\r?\n    if: >-\r?\n(?<body>.*?)(?=^    runs-on:)')
        $guard.Success | Should -BeTrue
        ($guard.Groups['body'].Value.Trim() -replace '\s+', ' ') | Should -BeExactly (
            "github.repository == 'Azure/azure-verified-modules-tools' && " +
            '!github.event.repository.fork && ' +
            "github.ref == 'refs/heads/main' && " +
            "github.workflow_ref == 'Azure/azure-verified-modules-tools/.github/workflows/repository-management-regions-data-sync.yml@refs/heads/main'")
        $workflowText | Should -Not -Match 'REGIONS_DATA_SYNC_ENABLED'
        $workflowText | Should -Match '(?m)^concurrency:\r?\n  group: repository-management-regions-data-sync\r?\n  cancel-in-progress: false$'
        ([regex]::Matches($workflowText, '(?m)^    environment: avm$')).Count | Should -Be 2
    }

    It 'targets the Azure avm module and skips cleanly until it lands' {
        $workflowText | Should -Match '(?ms)repository: Azure/avm\s+path: avm'
        $workflowText | Should -Match "Test-Path -LiteralPath 'tf/utl/regions' -PathType Container"
        $workflowText | Should -Match '::notice::tf/utl/regions is not present'
        $workflowText | Should -Match 'available=false'
        $workflowText | Should -Not -Match 'terraform-azurerm-avm-utl-regions'
    }

    It 'keeps collection tokenless and publishes only through the shared script' {
        $collectText = [regex]::Match(
            $workflowText, '(?ms)^  collect:\r?\n(?<body>.*?)(?=^  publish:)').Groups['body'].Value
        $collectText | Should -Not -Match 'create-github-app-token'
        $collectText | Should -Not -Match 'AVM_APP_PRIVATE_KEY'
        $workflowText | Should -Match '(?ms)ARM_BACKEND_CLIENT_ID.*ARM_BACKEND_TENANT_ID.*ARM_BACKEND_SUBSCRIPTION_ID'
        $workflowText | Should -Match '(?ms)repositories: avm\s+permission-contents: write\s+permission-pull-requests: write'
        $publishStep.run | Should -Match 'Publish-AvmDataSync\.ps1'
        $publishStep.run | Should -Match '-ModuleName regions'
        $workflowText | Should -Not -Match '\.sh\b'
    }

    It 'queries the repo-sync subscription and writes sorted locations' {
        function az { param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments) }
        $cachePath = Join-Path $TestDrive 'modules' 'cached-data' 'locations.tf.json'
        $null = New-Item -ItemType Directory -Path (Split-Path $cachePath) -Force
        Set-Content -LiteralPath $cachePath -Value '{"original":true}' -NoNewline
        $env:ARM_BACKEND_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000001'
        Mock az { '{"value":[{"name":"westus"},{"name":"eastus"}]}' }

        Push-Location $TestDrive
        try { & ([scriptblock]::Create($collectStep.run)) }
        finally { Pop-Location }

        Should -Invoke az -Times 1 -Exactly -ParameterFilter {
            $Arguments -contains '/subscriptions/00000000-0000-0000-0000-000000000001/locations?api-version=2023-07-01'
        }
        $cache = Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json
        $cache.locals.locations_cached.value.name | Should -Be @('eastus', 'westus')
    }

    It 'rejects invalid subscription and empty Azure data before replacing the cache' {
        function az { param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments) }
        $cachePath = Join-Path $TestDrive 'modules' 'cached-data' 'locations.tf.json'
        $null = New-Item -ItemType Directory -Path (Split-Path $cachePath) -Force
        Set-Content -LiteralPath $cachePath -Value '{"original":true}' -NoNewline
        Mock az { '{"value":[]}' }

        $env:ARM_BACKEND_SUBSCRIPTION_ID = ''
        Push-Location $TestDrive
        try {
            { & ([scriptblock]::Create($collectStep.run)) } | Should -Throw '*source subscription*'
        }
        finally { Pop-Location }
        Should -Invoke az -Times 0

        $env:ARM_BACKEND_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000001'
        Push-Location $TestDrive
        try {
            { & ([scriptblock]::Create($collectStep.run)) } |
                Should -Throw '*nonempty locations collection*'
        }
        finally { Pop-Location }
        Get-Content -LiteralPath $cachePath -Raw | Should -BeExactly '{"original":true}'
    }
}
