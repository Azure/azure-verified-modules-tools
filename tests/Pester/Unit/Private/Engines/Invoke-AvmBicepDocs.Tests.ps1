#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $script:moduleRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring')
    Import-Module (Join-Path $script:moduleRoot 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-AvmBicepDocs' {
    It 'throws ArgumentException when the context is not a bicep ecosystem' {
        $err = InModuleScope 'Avm.Authoring' {
            try {
                Invoke-AvmBicepDocs -Context ([pscustomobject]@{ Ecosystem = 'terraform'; Root = $TestDrive })
                $null
            }
            catch { $_.Exception }
        }
        $err.GetType().Name | Should -Be 'ArgumentException'
        $err.Message        | Should -Match "Invoke-AvmBicepDocs requires a bicep context"
        $err.Message        | Should -Match "Ecosystem='terraform'"
    }

    It 'rejects alternative Bicep output paths before resolving a tool' {
        $err = InModuleScope 'Avm.Authoring' {
            try {
                Invoke-AvmBicepDocs -Context ([pscustomobject]@{ Ecosystem = 'bicep'; Root = $TestDrive }) `
                    -OutputFile 'elsewhere.md'
                $null
            }
            catch { $_.Exception }
        }
        $err.GetType().Name | Should -Be 'ArgumentException'
        $err.Message | Should -Match 'must be README.md'
    }
}

Describe 'Bicep docs module identity' {
    It 'preserves the registry reference with <SeparatorCount> trailing <Separator> separators' -ForEach @(
        @{ Separator = [System.IO.Path]::DirectorySeparatorChar; SeparatorCount = 0 }
        @{ Separator = [System.IO.Path]::DirectorySeparatorChar; SeparatorCount = 1 }
        @{ Separator = [System.IO.Path]::DirectorySeparatorChar; SeparatorCount = 2 }
        @{ Separator = [System.IO.Path]::AltDirectorySeparatorChar; SeparatorCount = 2 }
    ) {
        $root = Join-Path $TestDrive 'registry'
        $path = Join-Path $root 'avm' 'res' 'management' 'management-group'
        $null = New-Item -ItemType Directory -Path $path -Force
        Set-Content -LiteralPath (Join-Path $path 'main.bicep') -Value '' -NoNewline
        Set-Content -LiteralPath (Join-Path $path 'main.json') -Value '{}' -NoNewline
        $path += ([string]$Separator) * $SeparatorCount

        $values = InModuleScope 'Avm.Authoring' -Parameters @{ Path = $path; Root = $root } {
            param($Path, $Root)
            Get-AvmBicepDocsCustomValue -ModulePath $Path -RepositoryRoot $Root -ToolPath 'unused'
        }

        $values.moduleReference | Should -BeExactly 'avm/res/management/management-group'
        $values.moduleSymbol | Should -BeExactly 'managementGroup'
    }

    It 'preserves child module references and standalone module symbols with trailing separators' -ForEach @(
        @{ RelativePath = 'avm/res/storage/storage-account/blob-service'; Reference = 'avm/res/storage/storage-account/blob-service'; Symbol = 'storageAccount' }
        @{ RelativePath = 'standalone-module'; Reference = ''; Symbol = 'standaloneModule' }
    ) {
        $root = Join-Path $TestDrive 'other-modules'
        $path = Join-Path $root $RelativePath
        $null = New-Item -ItemType Directory -Path $path -Force
        Set-Content -LiteralPath (Join-Path $path 'main.bicep') -Value '' -NoNewline
        Set-Content -LiteralPath (Join-Path $path 'main.json') -Value '{}' -NoNewline
        $path += ([string][System.IO.Path]::DirectorySeparatorChar) * 2

        $values = InModuleScope 'Avm.Authoring' -Parameters @{ Path = $path; Root = $root } {
            param($Path, $Root)
            Get-AvmBicepDocsCustomValue -ModulePath $Path -RepositoryRoot $Root -ToolPath 'unused'
        }

        $values.moduleReference | Should -BeExactly $Reference
        $values.moduleSymbol | Should -BeExactly $Symbol
    }
}
