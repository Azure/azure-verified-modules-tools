#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'Native Terraform qualification mock boundary' -Tag Component {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..' '..' '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
        . (Join-Path $PSScriptRoot '..' 'Helpers' 'TerraformQualification.ps1')
    }

    AfterAll { Remove-Module Avm.Authoring -Force }

    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $unit = Join-Path $script:root 'tests' 'unit'
        $null = New-Item -ItemType Directory -Path $unit -Force
        Set-Content -LiteralPath (Join-Path $unit 'fixture.tftest.hcl') -Encoding utf8NoBOM -Value @'
mock_provider "azapi" {}
run "root" { command = plan }
'@
        $script:parameters = @{
            Root = $script:root
            TerraformPath = Join-Path $TestDrive 'terraform'
            MapotfPath = Join-Path $TestDrive 'mapotf'
            ProfilesRoot = Join-Path $TestDrive 'profiles'
            ArgumentList = @('test', '-no-color', '-test-directory=tests/unit')
            Environment = @{
                ARM_CLIENT_ID = 'inherited'
                TF_CLI_ARGS_test = '-filter=uninspected.tftest.hcl'
                NO_PROXY = '*'
            }
        }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            [pscustomobject]@{ ExitCode = 0; StdOut = 'mocked test passed'; StdErr = '' }
        }
    }

    It 'executes with isolated credentials, test flags and endpoints' {
        $result = Invoke-MockedTerraformQualification @script:parameters
        $result.StdOut | Should -BeExactly 'mocked test passed'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $ArgumentList[0] -ceq 'test' -and
            $null -eq $EnvVars.ARM_CLIENT_ID -and
            $null -eq $EnvVars.TF_CLI_ARGS_test -and
            $EnvVars.ARM_USE_CLI -ceq 'false' -and
            $EnvVars.ARM_USE_MSI -ceq 'false' -and
            $EnvVars.ARM_USE_OIDC -ceq 'false' -and
            $EnvVars.HTTP_PROXY -ceq 'http://127.0.0.1:1' -and
            $EnvVars.NO_PROXY -ceq '' -and
            $EnvVars.MODTM_ENDPOINT -ceq 'http://127.0.0.1:1/never-production' -and
            $EnvVars.CHECKPOINT_DISABLE -ceq '1'
        }
    }

    It 'returns the checked runtime environment without executing in InspectOnly mode' {
        $environment = Invoke-MockedTerraformQualification @script:parameters -InspectOnly
        $environment.HTTP_PROXY | Should -BeExactly 'http://127.0.0.1:1'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects a real provider configuration before Terraform test execution' {
        Add-Content -LiteralPath (Join-Path $script:root 'tests' 'unit' 'fixture.tftest.hcl') `
            -Encoding utf8NoBOM -Value 'provider "azapi" {}'
        { Invoke-MockedTerraformQualification @script:parameters } |
            Should -Throw '*rejects real provider configurations*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects unsupported test placement before Terraform test execution: <Case>' -ForEach @(
        @{ Case = 'root HCL'; Path = @('extra.tftest.hcl'); Content = 'run "extra" {}'; Expected = '*rejects uninspected root test files*' }
        @{ Case = 'JSON'; Path = @('tests', 'unit', 'extra.tftest.json'); Content = '{}'; Expected = '*cannot establish mock coverage for JSON tests*' }
    ) {
        $path = Join-Path $script:root ($Path -join [IO.Path]::DirectorySeparatorChar)
        Set-Content -LiteralPath $path -Encoding utf8NoBOM -Value $Content
        { Invoke-MockedTerraformQualification @script:parameters } | Should -Throw $Expected
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'requires one tests/unit directory in a test command' {
        $script:parameters.ArgumentList = @('test', '-test-directory=other')
        { Invoke-MockedTerraformQualification @script:parameters } |
            Should -Throw '*requires the inspected tests/unit directory*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }
}
