#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
}

Describe 'Test-AvmRuleMetadataFilesMustBeInScopes primitive' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $script:root -Force | Out-Null
    }

    It 'accepts Terraform root and child-module metadata paths' {
        foreach ($path in @('metadata.json', 'modules/child/metadata.json')) {
            $file = Join-Path $script:root $path
            New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
            Set-Content -LiteralPath $file -Value '{}' -Encoding utf8
        }
        $rule = InModuleScope 'Avm.Authoring' {
            New-AvmRule -Definition @{
                Id = 'avm.test.terraform-metadata-scopes'
                Kind = 'MetadataFilesMustBeInScopes'
                Description = 'Terraform metadata must be scoped'
                Parameters = @{}
            }
        }
        $context = [pscustomobject]@{
            Root = $script:root
            Ecosystem = 'terraform'
            Kind = 'terraform-monorepo-module'
        }

        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            R = $rule; T = $script:root; C = $context
        } {
            param($R, $T, $C)
            Test-AvmRuleMetadataFilesMustBeInScopes -Rule $R -TargetRoot $T -Context $C
        }

        $result.Status | Should -Be 'pass'
        $result.Issues | Should -BeNullOrEmpty
    }

    It 'rejects Terraform metadata under non-scope folders: <Path>' -ForEach @(
        @{ Path = 'examples/demo/metadata.json' }
        @{ Path = 'tests/unit/metadata.json' }
        @{ Path = 'files/metadata.json' }
    ) {
        $file = Join-Path $script:root $Path
        New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
        Set-Content -LiteralPath $file -Value '{}' -Encoding utf8
        $rule = InModuleScope 'Avm.Authoring' {
            New-AvmRule -Definition @{
                Id = 'avm.test.terraform-metadata-scopes'
                Kind = 'MetadataFilesMustBeInScopes'
                Description = 'Terraform metadata must be scoped'
                Parameters = @{}
            }
        }
        $context = [pscustomobject]@{
            Root = $script:root
            Ecosystem = 'terraform'
            Kind = 'terraform-monorepo-module'
        }

        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            R = $rule; T = $script:root; C = $context
        } {
            param($R, $T, $C)
            Test-AvmRuleMetadataFilesMustBeInScopes -Rule $R -TargetRoot $T -Context $C
        }

        $result.Status | Should -Be 'fail'
        $result.Issues.File | Should -Be @($Path)
    }

    It 'accepts Bicep root and child-module metadata paths' {
        foreach ($path in @(
                'metadata.json',
                'main.bicep',
                'modules/child/metadata.json',
                'modules/child/main.bicep'
            )) {
            $file = Join-Path $script:root $path
            New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
            Set-Content -LiteralPath $file -Value '{}' -Encoding utf8
        }
        $rule = InModuleScope 'Avm.Authoring' {
            New-AvmRule -Definition @{
                Id = 'avm.test.bicep-metadata-scopes'
                Kind = 'MetadataFilesMustBeInScopes'
                Description = 'Bicep metadata must be scoped'
                Parameters = @{}
            }
        }
        $context = [pscustomobject]@{
            Root = $script:root
            Ecosystem = 'bicep'
            Kind = 'bicep-module'
        }

        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            R = $rule; T = $script:root; C = $context
        } {
            param($R, $T, $C)
            Test-AvmRuleMetadataFilesMustBeInScopes -Rule $R -TargetRoot $T -Context $C
        }

        $result.Status | Should -Be 'pass'
        $result.Issues | Should -BeNullOrEmpty
    }

    It 'accepts metadata-only Bicep module roots in a monorepo' {
        $path = 'avm/res/storage/storage-account/metadata.json'
        $file = Join-Path $script:root $path
        New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
        Set-Content -LiteralPath $file -Value '{}' -Encoding utf8
        $rule = InModuleScope 'Avm.Authoring' {
            New-AvmRule -Definition @{
                Id = 'avm.test.bicep-metadata-scopes'
                Kind = 'MetadataFilesMustBeInScopes'
                Description = 'Bicep metadata must be scoped'
                Parameters = @{}
            }
        }
        $context = [pscustomobject]@{
            Root = $script:root
            Ecosystem = 'bicep'
            Kind = 'bicep-monorepo'
        }

        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            R = $rule; T = $script:root; C = $context
        } {
            param($R, $T, $C)
            Test-AvmRuleMetadataFilesMustBeInScopes -Rule $R -TargetRoot $T -Context $C
        }

        $result.Status | Should -Be 'pass'
    }

    It 'rejects Bicep metadata outside module scopes: <Path>' -ForEach @(
        @{ Path = 'tests/e2e/default/metadata.json'; Kind = 'bicep-module' }
        @{ Path = 'docs/metadata.json'; Kind = 'bicep-monorepo' }
    ) {
        param($Path, $Kind)
        $module = Join-Path $script:root 'main.bicep'
        Set-Content -LiteralPath $module -Value '' -Encoding utf8
        $file = Join-Path $script:root $Path
        New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
        Set-Content -LiteralPath $file -Value '{}' -Encoding utf8
        $rule = InModuleScope 'Avm.Authoring' {
            New-AvmRule -Definition @{
                Id = 'avm.test.bicep-metadata-scopes'
                Kind = 'MetadataFilesMustBeInScopes'
                Description = 'Bicep metadata must be scoped'
                Parameters = @{}
            }
        }
        $context = [pscustomobject]@{
            Root = $script:root
            Ecosystem = 'bicep'
            Kind = $Kind
        }

        $result = InModuleScope 'Avm.Authoring' -Parameters @{
            R = $rule; T = $script:root; C = $context
        } {
            param($R, $T, $C)
            Test-AvmRuleMetadataFilesMustBeInScopes -Rule $R -TargetRoot $T -Context $C
        }

        $result.Status | Should -Be 'fail'
        $result.Issues.File | Should -Be @($Path)
    }

    It 'runs the Bicep metadata location rule through convention preparation' {
        $file = Join-Path $script:root 'tests' 'metadata.json'
        New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
        Set-Content -LiteralPath $file -Value '{}' -Encoding utf8
        $context = [pscustomobject]@{
            Root = $script:root
            Ecosystem = 'bicep'
            Kind = 'bicep-module'
        }

        $result = InModuleScope 'Avm.Authoring' -Parameters @{ C = $context } {
            param($C)
            Invoke-AvmBicepCheckConvention -Context $C -PreparationOnly
        }

        @($result.Issues |
                Where-Object Code -EQ 'avm.bicep.metadata-files-must-be-in-scopes' |
                ForEach-Object File) | Should -Be @('tests/metadata.json')
    }
}
