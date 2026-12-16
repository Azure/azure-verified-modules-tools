#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

Describe 'Qualification: MAPOTF provider requirements' -Tag Qualification {
BeforeAll {
        $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $moduleRoot = Join-Path $repoRoot 'src' 'Avm.Authoring'
        $script:profilesRoot = Join-Path $moduleRoot 'Resources' 'mapotf'
        $script:originalAvmHome = $env:AVM_HOME
        if (-not $env:AVM_HOME) {
            $env:AVM_HOME = Join-Path $TestDrive 'avm-home'
        }
        Import-Module (Join-Path $moduleRoot 'Avm.Authoring.psd1') -Force
        Install-AvmTool -Name @('terraform', 'tflint', 'mapotf') -ErrorAction Stop
        $script:lintConfig = Join-Path $TestDrive 'tflint.hcl'
        Set-Content -LiteralPath $script:lintConfig -Encoding utf8NoBOM -Value @'
plugin "terraform" {
  enabled = true
  preset  = "recommended"
}
rule "terraform_unused_required_providers" {
  enabled = true
}
'@

        function Invoke-ProviderTransform {
            param([string] $Root, [switch] $RootProfile)

            InModuleScope 'Avm.Authoring' -Parameters @{
                Root = $Root
                Profiles = $script:profilesRoot
                RootProfile = [bool]$RootProfile
            } {
                param($Root, $Profiles, $RootProfile)
                $tool = Resolve-AvmTool -Name mapotf
                $arguments = @('transform', '--tf-dir', $Root)
                if ($RootProfile) {
                    $arguments += @('--mptf-dir', (Join-Path $Profiles 'root'))
                }
                $arguments += @('--mptf-dir', (Join-Path $Profiles 'module'))
                $result = Invoke-AvmProcess -FilePath $tool.Path -ArgumentList $arguments -WorkingDirectory $Root
                $result.ExitCode | Should -Be 0
                $null = Invoke-AvmProcess -FilePath $tool.Path -ArgumentList @('clean-backup', '--tf-dir', $Root) -WorkingDirectory $Root
            }
        }

        function Invoke-UnusedProviderLint {
            param([string] $Root)

            InModuleScope 'Avm.Authoring' -Parameters @{ Root = $Root; Config = $script:lintConfig } {
                param($Root, $Config)
                $tool = Resolve-AvmTool -Name tflint
                Invoke-AvmProcess -FilePath $tool.Path -WorkingDirectory $Root -IgnoreExitCode -ArgumentList @(
                    '--config', $Config, '--only=terraform_unused_required_providers', '--format=json'
                )
            }
        }

        function Get-TerraformContent {
            param([string] $Root)

            @(Get-ChildItem -LiteralPath $Root -Filter '*.tf' -File | Sort-Object Name |
                ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
        }

        function New-AliasedProviderConfiguration {
            param(
                [string] $Syntax,
                [string] $AzapiVersion,
                [string] $RandomVersion
            )

            $template = switch ($Syntax) {
                'multiline' {
                    @'
    __NAME__ = {
      source = "__SOURCE__"
      version = "__VERSION__"
      configuration_aliases = [__NAME__.primary, __NAME__.secondary]
    }
'@
                }
                'inline' {
                    '    __NAME__ = { source = "__SOURCE__", version = "__VERSION__", configuration_aliases = [__NAME__.primary, __NAME__.secondary] }'
                }
                'comments' {
                    @'
    __NAME__ = {
      # version = "~> 2.4"; source = "example/untouched"
      "configuration_aliases" = [
        __NAME__.primary, # primary account
        /* secondary account */ __NAME__.secondary,
      ]
      "source" = "__SOURCE__" # keep the source note
      "version" = "__VERSION__" # keep the version note
    }
'@
                }
            }

            $providers = @(
                @{ Name = 'azapi'; Source = 'Azure/azapi'; Version = $AzapiVersion }
                @{ Name = 'random'; Source = 'hashicorp/random'; Version = $RandomVersion }
                @{ Name = 'azurerm'; Source = 'hashicorp/azurerm'; Version = '~> 4.0' }
            )
            $requirements = foreach ($provider in $providers) {
                $template.Replace('__NAME__', $provider.Name).
                    Replace('__SOURCE__', $provider.Source).
                    Replace('__VERSION__', $provider.Version)
            }

            @"
terraform {
  required_version = "~> 1.9"
  required_providers {
$($requirements -join "`n")
  }
}

locals {
  untouched = "version = \"~> 2.4\" and source = \"example/untouched\""
}
"@ + "`n"
        }

        function Assert-ProviderRequirements {
            param([string] $Root, [string] $ExpectedConfiguration)

            $expectedRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $expectedRoot
            $expectedFile = Join-Path $expectedRoot 'terraform.tf'
            Set-Content -LiteralPath $expectedFile -Value $ExpectedConfiguration -Encoding utf8NoBOM -NoNewline

            Invoke-ProviderTransform -Root $Root
            $first = Get-TerraformContent -Root $Root
            Invoke-ProviderTransform -Root $Root
            Get-TerraformContent -Root $Root | Should -BeExactly $first

            $actualFile = Join-Path $expectedRoot 'actual.tf'
            Copy-Item -LiteralPath (Join-Path $Root 'terraform.tf') -Destination $actualFile
            InModuleScope 'Avm.Authoring' -Parameters @{ Root = $Root; ExpectedRoot = $expectedRoot } {
                param($Root, $ExpectedRoot)
                $tool = Resolve-AvmTool -Name terraform
                $null = Invoke-AvmProcess -FilePath $tool.Path -ArgumentList @('fmt', $ExpectedRoot) -WorkingDirectory $Root
                $null = Invoke-AvmProcess -FilePath $tool.Path -ArgumentList @('providers') -WorkingDirectory $Root
            }
            Get-Content -LiteralPath $actualFile -Raw | Should -BeExactly (Get-Content -LiteralPath $expectedFile -Raw)
        }
    }

BeforeEach {
        $script:target = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:target
        Set-Content -LiteralPath (Join-Path $script:target 'metadata.json') -Encoding utf8NoBOM -Value @'
{
  "$schema": "https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json",
  "moduleDisplayName": "Provider requirements fixture",
  "moduleDescription": "Fixture for provider requirement transforms.",
  "canonicalType": "Microsoft.Resources/resourceGroups",
  "telemetryIdPrefix": "46d3xtrf.res.d4e5f6a",
  "owners": []
}
'@
        Set-Content -LiteralPath (Join-Path $script:target 'terraform.tf') -Encoding utf8NoBOM -Value @'
terraform {
  required_version = "~> 1.9"
}
'@
    }

AfterAll {
        if ($null -eq $script:originalAvmHome) {
            Remove-Item Env:\AVM_HOME -ErrorAction SilentlyContinue
        }
        else {
            $env:AVM_HOME = $script:originalAvmHome
        }
        Remove-Module -Name 'Avm.Authoring' -Force -ErrorAction SilentlyContinue
    }

It 'annotates only native-proven retained contracts and leaves unrelated warnings active' {
        $root = $script:target
        $path = Join-Path $root 'terraform.tf'
        Set-Content -LiteralPath $path -Encoding utf8NoBOM -Value @'
terraform {
  required_providers {
    azapi = {
      source = "Azure/azapi"
    }
    random = {
      source = "hashicorp/random"
    }
    time = {
      source = "hashicorp/time"
    }
  }
}
'@
        $before = [IO.File]::ReadAllText($path)
        InModuleScope Avm.Authoring -Parameters @{ Root = $root; Profiles = $script:profilesRoot; Before = $before } {
            param($Root, $Profiles, $Before)
            $options = [pscustomobject]@{
                ToolPath = (Resolve-AvmTool -Name mapotf).Path
                EnvVars = @{}
                ProfileDirs = @{ 'provider-contract' = Join-Path $Profiles 'provider-contract' }
            }
            $sources = @{ $Root = @('registry.terraform.io/azure/azapi', 'registry.terraform.io/hashicorp/random') }
            Set-AvmProviderContractLintDirective -ProviderSources $sources -ProviderBindings @{} -Options $options
            [IO.File]::ReadAllText((Join-Path $Root 'terraform.tf')) | Should -BeExactly $Before
            Set-AvmProviderContractLintDirective -ProviderSources $sources `
                -ProviderBindings @{ $Root = @('azapi', 'random', 'time') } -Options $options
        }
        $content = [IO.File]::ReadAllText($path)
        $content | Should -Match '# tflint-ignore: terraform_unused_required_providers\r?\n\s*azapi ='
        $content | Should -Match '# tflint-ignore: terraform_unused_required_providers\r?\n\s*random ='
        $content | Should -Not -Match '# tflint-ignore: terraform_unused_required_providers\r?\n\s*time ='
        $lint = Invoke-UnusedProviderLint -Root $root
        $issues = @(($lint.StdOut | ConvertFrom-Json).issues)
        $issues | Should -HaveCount 1
        $issues[0].message | Should -BeExactly "provider 'time' is declared in required_providers but not used by the module"
    }

It 'preserves an original version contract that constrains a real dependency without adding forwarding' {
        $root = $script:target
        Remove-Item -LiteralPath (Join-Path $root 'metadata.json')
        $null = Initialize-AvmModuleMetadata -Path $root -Ecosystem terraform -ModuleType utility -InputObject @{
            moduleDisplayName = 'Provider version contract'
            moduleDescription = 'Verifies an authored caller constraint on a real local dependency.'
            canonicalType = 'provider-version-contract'
            owners = @()
        }
        $child = Join-Path $root 'dependencies' 'library'
        $null = New-Item -ItemType Directory -Path $child -Force
        Set-Content -LiteralPath (Join-Path $child 'main.tf') -Encoding utf8NoBOM -Value @'
terraform {
  required_providers {
    random = {
      source = "hashicorp/random"
      version = ">= 3.6"
    }
  }
}
resource "random_uuid" "this" {}
'@
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value @'
terraform {
  required_providers {
    random = {
      source = "hashicorp/random"
      version = ">= 3.8.0"
    }
  }
}
module "library" {
  source = "./dependencies/library"
  providers = { random = random }
}
'@
        $first = $null
        foreach ($pass in 1..2) {
            InModuleScope Avm.Authoring -Parameters @{ Root = $root } {
                param($Root)
                (Invoke-AvmTerraformTransform -Context ([pscustomobject]@{ Root = $Root; Ecosystem = 'terraform' })).Status |
                    Should -BeExactly 'pass'
                $terraform = Resolve-AvmTool -Name terraform
                $environment = @{ TF_DATA_DIR = Join-Path $Root '.provider-version-proof' }
                $null = Invoke-AvmProcess -FilePath $terraform.Path -WorkingDirectory $Root -EnvVars $environment `
                    -ArgumentList @('get', '-no-color')
                $tree = Invoke-AvmProcess -FilePath $terraform.Path -WorkingDirectory $Root -EnvVars $environment `
                    -ArgumentList @('providers', '-no-color')
                $tree.StdOut | Should -Match 'provider\[registry\.terraform\.io/hashicorp/random\]\s+>= 3\.8\.0'
                $tree.StdOut | Should -Match 'provider\[registry\.terraform\.io/hashicorp/random\]\s+>= 3\.6'
            }
            $content = Get-TerraformContent -Root $root
            $content | Should -Not -Match 'tflint-ignore'
            $content | Should -Match 'providers\s*=\s*\{\s*random\s*=\s*random'
            if ($pass -eq 1) { $first = $content }
            else { $content | Should -BeExactly $first }
            (Invoke-UnusedProviderLint -Root $root).ExitCode | Should -Be 0
        }
        $profile = Join-Path $TestDrive 'remove-versioned-dependency'
        $null = New-Item -ItemType Directory -Path $profile
        Set-Content -LiteralPath (Join-Path $profile 'remove.mptf.hcl') -Encoding utf8NoBOM -Value @'
transform "remove_block" "dependency" {
  target_block_address = "module.library"
}
'@
        InModuleScope Avm.Authoring -Parameters @{ Root = $root; Profile = $profile } {
            param($Root, $Profile)
            $tool = Resolve-AvmTool -Name mapotf
            $null = Invoke-AvmProcess -FilePath $tool.Path -WorkingDirectory $Root `
                -ArgumentList @('transform', '--tf-dir', $Root, '--mptf-dir', $Profile)
            foreach ($pass in 1..2) {
                (Invoke-AvmTerraformTransform -Context ([pscustomobject]@{ Root = $Root; Ecosystem = 'terraform' })).Status |
                    Should -BeExactly 'pass'
                $requirements = Get-AvmTerraformUnitTestRequiredProvider -Path $Root -Options ([pscustomobject]@{
                        ToolPath = $tool.Path
                        EnvVars = @{}
                        ProfileDirs = @{ module = Resolve-AvmMapotfConfigDir -Root $Root -ProfileName module }
                    })
                $requirements.Count | Should -Be 0
            }
        }
    }

It 'retains an authored custom provider configuration on both engine passes: <Header>' -ForEach @(
        @{ Header = 'provider "custom"' }
        @{ Header = 'provider /* preserve the authored configuration */ "custom"' }
    ) {
        $root = $script:target
        Remove-Item -LiteralPath (Join-Path $root 'metadata.json')
        $null = Initialize-AvmModuleMetadata -Path $root -Ecosystem terraform -ModuleType utility -InputObject @{
            moduleDisplayName = 'Configured provider'
            moduleDescription = 'Verifies an authored configuration with a nonstandard provider local name.'
            canonicalType = 'configured-provider'
            owners = @()
        }
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value @'
terraform {
  required_providers {
    custom = {
      source = "Azure/azapi"
      version = "= 2.12.0"
    }
  }
}
'@
        Add-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value "$Header {}"
        $first = $null
        foreach ($pass in 1..2) {
            InModuleScope Avm.Authoring -Parameters @{ Root = $root } {
                param($Root)
                (Invoke-AvmTerraformTransform -Context ([pscustomobject]@{ Root = $Root; Ecosystem = 'terraform' })).Status |
                    Should -BeExactly 'pass'
            }
            $content = Get-TerraformContent -Root $root
            $content | Should -Match 'source\s*=\s*"Azure/azapi"'
            $content | Should -Match 'version\s*=\s*"= 2.12.0"'
            $content | Should -Match 'provider(?:\s|/\*[^*]*\*/)+"custom"\s*\{'
            $content | Should -Not -Match 'tflint-ignore'
            if ($pass -eq 1) { $first = $content }
            else { $content | Should -BeExactly $first }
        }
    }

It 'preserves authored provider configurations through two full transforms after <Dependency>' -ForEach @(
        @{ Dependency = 'local dependency inheritance'; Utility = $false }
        @{ Dependency = 'the last legacy utility migration'; Utility = $true }
    ) {
        $root = $script:target
        $requirement = @'
terraform {
  required_providers {
    modtm = {
      source  = "Azure/modtm"
      version = "= 0.3.5"
    }
  }
}
'@
        if ($Utility) {
            $call = @'
module "regions" {
  source  = "Azure/avm-utl-regions/azurerm"
  version = "0.12.0"
  location = "eastus"
}
'@
        }
        else {
            $dependency = Join-Path $root 'modules' 'dependency'
            $null = New-Item -ItemType Directory -Path $dependency -Force
            Set-Content -LiteralPath (Join-Path $dependency 'metadata.json') -Value '{}' -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $dependency 'terraform.tf') -Value $requirement -Encoding utf8NoBOM
            Set-Content -LiteralPath (Join-Path $dependency 'main.tf') -Encoding utf8NoBOM -Value @'
data "modtm_module_source" "authored" {
  module_path = path.module
}
'@
            $call = @'
module "dependency" {
  source = "./modules/dependency"
  providers = { modtm = modtm }
}
'@
        }
        Set-Content -LiteralPath (Join-Path $root 'main.tf') -Encoding utf8NoBOM -Value ("provider `"modtm`" {}`n" + $call)
        $callers = @($root)
        foreach ($scope in @('examples', 'tests') | Where-Object { -not $Utility }) {
            $caller = Join-Path $root $scope 'default'
            $null = New-Item -ItemType Directory -Path $caller -Force
            $callers += $caller
            Set-Content -LiteralPath (Join-Path $caller 'main.tf') -Encoding utf8NoBOM -Value @'
provider "modtm" {}
module "subject" {
  source = "../.."
  providers = { modtm = modtm }
}
'@
        }
        foreach ($caller in $callers) {
            Set-Content -LiteralPath (Join-Path $caller 'terraform.tf') -Value $requirement -Encoding utf8NoBOM
        }
        InModuleScope Avm.Authoring -Parameters @{ Root = $root; Profiles = $script:profilesRoot; Callers = $callers; Utility = $Utility } {
            param($Root, $Profiles, $Callers, $Utility)
            $mapotf = Resolve-AvmTool -Name mapotf
            $first = @{}
            foreach ($pass in 1..2) {
                $result = Invoke-AvmTerraformTransform -Context ([pscustomobject]@{ Root = $Root; Ecosystem = 'terraform' })
                $result.Status | Should -BeExactly 'pass'
                foreach ($caller in $Callers) {
                    $inspection = Invoke-AvmProcess -FilePath $mapotf.Path -WorkingDirectory $caller -ArgumentList @(
                        'debug', '--tf-dir', $caller, '--mptf-dir', (Join-Path $Profiles 'module'),
                        '--eval', 'data.terraform.this.required_providers'
                    )
                    $requirements = $inspection.StdOut | ConvertFrom-Json -AsHashtable
                    $requirements.Contains('modtm') | Should -BeTrue -Because "pass $pass must preserve the authored provider's source in $caller"
                    $requirements.modtm.source | Should -BeExactly 'Azure/modtm'
                    $requirements.modtm.version | Should -BeExactly '= 0.3.5'
                    $content = Get-ChildItem -LiteralPath $caller -File -Filter '*.tf' | Sort-Object Name |
                        ForEach-Object { [IO.File]::ReadAllText($_.FullName) }
                    if ($Utility -and $caller -ceq $Root) {
                        $content -join "`n" | Should -Not -Match '(?m)^\s*providers\s*='
                    }
                    else {
                        $content -join "`n" | Should -Match '(?m)^\s*providers\s*=\s*\{'
                    }
                    $content -join "`n" | Should -Match 'provider "modtm" \{\}'
                    if ($Utility -and $caller -ceq $Root) {
                        $content -join "`n" | Should -Match 'version\s*=\s*"0\.13\.0"'
                    }
                    if ($pass -eq 1) { $first[$caller] = $content -join "`n" }
                    else { $content -join "`n" | Should -BeExactly $first[$caller] }
                }
            }
        }
    }

It 'preserves aliases for <Scenario> with <Syntax> syntax' -TestCases (@(
        foreach ($scenario in @(
            @{ Name = 'compliant providers'; Azapi = '~> 2.12'; Random = '~> 3.6'; ExpectedAzapi = '~> 2.12'; ExpectedRandom = '~> 3.6' }
            @{ Name = 'an AzAPI upgrade'; Azapi = '~> 2.4'; Random = '~> 3.6'; ExpectedAzapi = '~> 2.12'; ExpectedRandom = '~> 3.6' }
            @{ Name = 'a Random upgrade'; Azapi = '~> 2.12'; Random = '~> 2.0'; ExpectedAzapi = '~> 2.12'; ExpectedRandom = '~> 3.0' }
            @{ Name = 'both upgrades'; Azapi = '~> 2.4'; Random = '~> 2.0'; ExpectedAzapi = '~> 2.12'; ExpectedRandom = '~> 3.0' }
        )) {
            foreach ($syntax in @('multiline', 'inline', 'comments')) {
                @{
                    Scenario = $scenario.Name
                    Syntax = $syntax
                    AzapiVersion = $scenario.Azapi
                    RandomVersion = $scenario.Random
                    ExpectedAzapiVersion = $scenario.ExpectedAzapi
                    ExpectedRandomVersion = $scenario.ExpectedRandom
                }
            }
        }
    ) | Where-Object { $_.Syntax -ceq 'comments' -and $_.Scenario -ceq 'both upgrades' }) {
        param($Scenario, $Syntax, $AzapiVersion, $RandomVersion, $ExpectedAzapiVersion, $ExpectedRandomVersion)

        $source = New-AliasedProviderConfiguration -Syntax $Syntax -AzapiVersion $AzapiVersion -RandomVersion $RandomVersion
        Set-Content -LiteralPath (Join-Path $script:target 'terraform.tf') -Value $source -Encoding utf8NoBOM -NoNewline
        $expected = New-AliasedProviderConfiguration -Syntax $Syntax -AzapiVersion $ExpectedAzapiVersion -RandomVersion $ExpectedRandomVersion
        Assert-ProviderRequirements -Root $script:target -ExpectedConfiguration $expected
    }

It 'keeps provider-free local helpers lint-clean and drift-free with the full profile chain' {
        $helper = Join-Path $script:target 'modules' 'site_config_helpers'
        $null = New-Item -ItemType Directory -Path $helper -Force
        Set-Content -LiteralPath (Join-Path $helper 'metadata.json') -Encoding utf8NoBOM -Value @'
{
  "$schema": "https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json",
  "moduleDisplayName": "Provider-free helper",
  "moduleDescription": "Helper fixture without telemetry.",
  "canonicalType": "helper"
}
'@
        Copy-Item -LiteralPath (Join-Path $script:target 'terraform.tf') -Destination $helper
        Set-Content -LiteralPath (Join-Path $helper 'main.tf') -Encoding utf8NoBOM -Value @'
variable "name" {
  type = string
}
locals {
  name = lower(var.name)
}
output "name" {
  value = local.name
}
'@
        Set-Content -LiteralPath (Join-Path $script:target 'terraform.tf') -Encoding utf8NoBOM -Value @'
terraform {
  required_version = "~> 1.9"
  required_providers {
    modtm = {
      source = "Azure/modtm"
      version = "~> 0.3"
    }
    random = {
      source = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}
'@

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ Root = $script:target } {
            param($Root)
            Invoke-AvmTerraformTransform -Context ([pscustomobject]@{ Root = $Root; Ecosystem = 'terraform' })
        }
        $result.Status | Should -Be 'pass'
        Get-TerraformContent -Root $helper | Should -Not -Match '(?m)^\s*azapi\s*='
        Get-TerraformContent -Root $script:target | Should -Match 'version\s*=\s*"~> 2\.12"'
        (Invoke-UnusedProviderLint -Root $helper).ExitCode | Should -Be 0

        $drift = InModuleScope 'Avm.Authoring' -Parameters @{ Root = $script:target } {
            param($Root)
            Invoke-AvmTerraformTransform -Context ([pscustomobject]@{ Root = $Root; Ecosystem = 'terraform' }) -CheckDrift
        }
        $drift.Status | Should -Be 'pass'
        $drift.Changed | Should -BeNullOrEmpty
    }
}
