BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $workflowPath = Join-Path $root '.github' 'workflows' 'repository-management-roledefinitions-data-sync.yml'
    $workflowText = Get-Content -Raw -Path $workflowPath
    $module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
    $null = & $module { Import-AvmPowerShellModule -Name powershell-yaml -Global }
    $definition = ConvertFrom-Yaml -Yaml $workflowText
    $collectStep = $definition.jobs.collect.steps | Where-Object name -EQ 'Regenerate role definitions data'
    $publishStep = $definition.jobs.publish.steps | Where-Object name -EQ 'Validate and publish role definitions data'
}

Describe 'Role definitions data sync workflow' {
    It 'uses the offset weekly schedule and trusted main guard without an opt-in gate' {
        $workflowText | Should -Match "(?m)^    - cron: '30 4 \* \* 0'$"
        $workflowText | Should -Not -Match 'REGIONS_DATA_SYNC_ENABLED'
        $guard = [regex]::Match($workflowText,
            '(?ms)^  collect:\r?\n    name: [^\r\n]+\r?\n    if: >-\r?\n(?<body>.*?)(?=^    runs-on:)')
        $guard.Success | Should -BeTrue
        ($guard.Groups['body'].Value.Trim() -replace '\s+', ' ') | Should -BeExactly (
            "github.repository == 'Azure/azure-verified-modules-tools' && " +
            '!github.event.repository.fork && ' +
            "github.ref == 'refs/heads/main' && " +
            "github.workflow_ref == 'Azure/azure-verified-modules-tools/.github/workflows/repository-management-roledefinitions-data-sync.yml@refs/heads/main'")
        $workflowText | Should -Match '(?m)^concurrency:\r?\n  group: repository-management-roledefinitions-data-sync\r?\n  cancel-in-progress: false$'
        ([regex]::Matches($workflowText, '(?m)^    environment: avm$')).Count | Should -Be 2
    }

    It 'targets Azure avm and skips cleanly before the module lands' {
        $workflowText | Should -Match '(?ms)repository: Azure/avm\s+path: avm'
        $workflowText | Should -Match "Test-Path -LiteralPath 'tf/utl/roledefinitions' -PathType Container"
        $workflowText | Should -Match '::notice::tf/utl/roledefinitions is not present'
        $workflowText | Should -Match 'available=false'
        $workflowText | Should -Not -Match 'terraform-azure-avm-utl-roledefinitions'
    }

    It 'keeps collection tokenless and publishes through the shared script' {
        $collectText = [regex]::Match(
            $workflowText, '(?ms)^  collect:\r?\n(?<body>.*?)(?=^  publish:)').Groups['body'].Value
        $collectText | Should -Not -Match 'create-github-app-token'
        $collectText | Should -Not -Match 'AVM_APP_PRIVATE_KEY'
        $workflowText | Should -Match '(?ms)ARM_BACKEND_CLIENT_ID.*ARM_BACKEND_TENANT_ID.*ARM_BACKEND_SUBSCRIPTION_ID'
        $workflowText | Should -Match '(?ms)repositories: avm\s+permission-contents: write\s+permission-pull-requests: write'
        $publishStep.run | Should -Match 'Publish-AvmDataSync\.ps1'
        $publishStep.run | Should -Match '-ModuleName roledefinitions'
        $publishStep.env.AVM_APP_SLUG | Should -BeExactly '${{ steps.app-token.outputs.app-slug }}'
        $workflowText | Should -Not -Match '\.sh\b'
    }

    It 'queries Azure and writes only sorted built-in role name and id pairs' {
        function az { param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments) }
        $cachePath = Join-Path $TestDrive 'modules' 'cached-data' 'role_definitions.tf.json'
        $null = New-Item -ItemType Directory -Path (Split-Path $cachePath) -Force
        Set-Content -LiteralPath $cachePath -Value '{"original":true}' -NoNewline
        $env:ARM_BACKEND_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000001'
        Mock az {
            if ($Arguments -contains 'https://management.azure.com/next-role-page') {
                return '{"value":[{"name":"a","properties":{"type":"BuiltInRole","roleName":"Alpha"}}]}'
            }
            '{"value":[' +
                '{"name":"z","properties":{"type":"BuiltInRole","roleName":"Zulu"}},' +
                '{"name":"c","properties":{"type":"CustomRole","roleName":"Custom"}}],' +
                '"nextLink":"https://management.azure.com/next-role-page"}'
        }
        Push-Location $TestDrive
        try { & ([scriptblock]::Create($collectStep.run)) }
        finally { Pop-Location }

        Should -Invoke az -Times 1 -Exactly -ParameterFilter {
            $Arguments -contains '/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01'
        }
        Should -Invoke az -Times 1 -Exactly -ParameterFilter {
            $Arguments -contains 'https://management.azure.com/next-role-page'
        }
        $cache = Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json
        $cache.locals.role_definitions_cached.value | Should -HaveCount 2
        $cache.locals.role_definitions_cached.value.name | Should -Be @('a', 'z')
        $cache.locals.role_definitions_cached.value.roleName | Should -Be @('Alpha', 'Zulu')
        $cache.locals.role_definitions_cached.value[0].PSObject.Properties.Name | Should -Be @('name', 'roleName')
    }

    It 'rejects an empty Azure response before replacing the cache' {
        function az { param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments) }
        $cachePath = Join-Path $TestDrive 'modules' 'cached-data' 'role_definitions.tf.json'
        $null = New-Item -ItemType Directory -Path (Split-Path $cachePath) -Force
        Set-Content -LiteralPath $cachePath -Value '{"original":true}' -NoNewline
        $env:ARM_BACKEND_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000001'
        Mock az { '{"value":[]}' }

        Push-Location $TestDrive
        try {
            { & ([scriptblock]::Create($collectStep.run)) } |
                Should -Throw '*nonempty role definitions collection*'
        }
        finally { Pop-Location }
        Get-Content -LiteralPath $cachePath -Raw | Should -BeExactly '{"original":true}'
    }
}
