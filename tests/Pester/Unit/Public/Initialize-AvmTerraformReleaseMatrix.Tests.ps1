BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force

    function Set-TestTerraformReleaseMetadata {
        param([Parameter(Mandatory)][string] $ModuleRoot)

        @'
{
  "$schema": "https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json",
  "moduleDisplayName": "Example repository",
  "moduleDescription": "Example repository.",
  "canonicalType": "example/repository",
  "owners": [],
  "telemetryIdPrefix": "46d3xtrf.ptn.a1b2c3d",
  "moduleId": "avm-ptn-example-repo",
  "repository": "Azure/terraform-azurerm-avm-ptn-example-repo",
  "registryAddress": "Azure/avm-ptn-example-repo/azurerm"
}
'@ | Set-Content -LiteralPath (Join-Path $ModuleRoot 'metadata.json') -Encoding utf8NoBOM
    }

    function New-TerraformReleaseFixture {
        param([string] $NewChangelog)

        $root = Join-Path $TestDrive ('terraform-release-' + [guid]::NewGuid().ToString('N'))
        $module = Join-Path $root 'tf' 'ptn' 'example-repo'
        $null = New-Item -ItemType Directory -Path $module -Force
        & git -C $root init --quiet -b main
        & git -C $root config user.name 'AVM Release Tests'
        & git -C $root config user.email 'avm-release-tests@example.invalid'
        & git -C $root remote add origin 'https://github.com/Azure/avm.git'
        Set-TestTerraformReleaseMetadata -ModuleRoot $module
        Set-Content -LiteralPath (Join-Path $module 'main.tf') -Value 'terraform {}' -Encoding utf8NoBOM
        @'
# Changelog

## [v0.1.0]

Initial release.
'@ | Set-Content -LiteralPath (Join-Path $module 'CHANGELOG.md') -Encoding utf8NoBOM
        & git -C $root add --all
        & git -C $root commit --quiet -m 'Initial module'
        $base = (& git -C $root rev-parse HEAD).Trim()
        if (-not [string]::IsNullOrEmpty($NewChangelog)) {
            Set-Content -LiteralPath (Join-Path $module 'CHANGELOG.md') `
                -Value $NewChangelog -Encoding utf8NoBOM
            & git -C $root add --all
            & git -C $root commit --quiet -m 'Request release'
        }
        $target = (& git -C $root rev-parse HEAD).Trim()
        [pscustomobject]@{ Root = $root; Module = $module; Base = $base; Target = $target }
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Terraform monorepo release planning' {
    It 'selects a new stable top-level changelog request' {
        $fixture = New-TerraformReleaseFixture -NewChangelog @'
# Changelog

## [v0.1.1]

Fix the example migration path.

## [v0.1.0]

Initial release.
'@
        $plan = InModuleScope Avm.Authoring -Parameters @{ F = $fixture } {
            param($F)
            Mock Get-AvmTerraformReleaseRemoteTag { $null }
            Initialize-AvmTerraformReleaseMatrix -Root $F.Root -BaseCommit $F.Base `
                -TargetCommit $F.Target -SkipModuleVersionCheck
        }

        $plan | Should -HaveCount 1
        $plan[0].ModuleId | Should -Be 'avm-ptn-example-repo'
        $plan[0].ModulePath | Should -Be 'tf/ptn/example-repo'
        $plan[0].Version | Should -Be 'v0.1.1'
        $plan[0].Tag | Should -Be 'tf/ptn/example-repo/v0.1.1'
    }

    It 'rejects edits to previously published changelog entries' {
        $fixture = New-TerraformReleaseFixture -NewChangelog @'
# Changelog

## [v0.1.1]

Fix the example migration path.

## [v0.1.0]

Changed historical notes.
'@

        InModuleScope Avm.Authoring -Parameters @{ F = $fixture } {
            param($F)
            Mock Get-AvmTerraformReleaseRemoteTag { $null }
            { Initialize-AvmTerraformReleaseMatrix -Root $F.Root -BaseCommit $F.Base `
                    -TargetCommit $F.Target -SkipModuleVersionCheck } |
                Should -Throw '*previously published*'
        }
    }

    It 'uses trusted onboarding for metadata added after a historical commit <Historical>' -ForEach @(
        @{ Historical = $false }
        @{ Historical = $true }
    ) {
        param($Historical)
        $fixture = New-TerraformReleaseFixture -NewChangelog $null
        $baseMetadata = Join-Path $fixture.Module 'metadata.json'
        Remove-Item -LiteralPath $baseMetadata
        & git -C $fixture.Root add -A
        & git -C $fixture.Root commit --quiet --amend -m 'Initial unrelated repository'
        $fixture.Base = (& git -C $fixture.Root rev-parse HEAD).Trim()
        & git -C $fixture.Root checkout --quiet -b onboarding
        Set-TestTerraformReleaseMetadata -ModuleRoot $fixture.Module
        Set-Content -LiteralPath (Join-Path $fixture.Module 'CHANGELOG.md') -Value @'
# Changelog

## [v0.1.1]

Imported historical release.

## [v0.1.0]

Initial release.
'@ -Encoding utf8NoBOM
        & git -C $fixture.Root add -A
        & git -C $fixture.Root commit --quiet -m 'Import example module'
        $fixture.Target = (& git -C $fixture.Root rev-parse HEAD).Trim()

        $plan = InModuleScope Avm.Authoring -Parameters @{ F = $fixture; H = $Historical } {
            param($F, $H)
            Mock Get-AvmTerraformReleaseRemoteTag {
                if ($H) { return $F.Target }
            }
            $onboarding = [pscustomobject]@{
                ModuleId = 'avm-ptn-example-repo'
                ModulePath = 'tf/ptn/example-repo'
                Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'
                RegistryAddress = 'Azure/avm-ptn-example-repo/azurerm'
            }
            @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root -BaseCommit $F.Base `
                    -TargetCommit $F.Target -OnboardingModule @($onboarding) -SkipModuleVersionCheck)
        }

        $plan | Should -HaveCount $(if ($Historical) { 0 } else { 1 })
    }

    It 'treats metadata without a trusted onboarding record as a new baseline' {
        $fixture = New-TerraformReleaseFixture -NewChangelog $null
        $metadataPath = Join-Path $fixture.Module 'metadata.json'
        Remove-Item -LiteralPath $metadataPath
        & git -C $fixture.Root add -A
        & git -C $fixture.Root commit --quiet --amend -m 'Initial module without metadata'
        $fixture.Base = (& git -C $fixture.Root rev-parse HEAD).Trim()
        & git -C $fixture.Root checkout --quiet -b onboarding-without-record
        Set-TestTerraformReleaseMetadata -ModuleRoot $fixture.Module
        Set-Content -LiteralPath (Join-Path $fixture.Module 'CHANGELOG.md') -Value @'
# Changelog

## [v0.1.1]

Imported release.

## [v0.1.0]

Initial release.
'@ -Encoding utf8NoBOM
        & git -C $fixture.Root add -A
        & git -C $fixture.Root commit --quiet -m 'Import module'
        $fixture.Target = (& git -C $fixture.Root rev-parse HEAD).Trim()

        $plan = InModuleScope Avm.Authoring -Parameters @{ F = $fixture } {
            param($F)
            @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root -BaseCommit $F.Base `
                    -TargetCommit $F.Target -SkipModuleVersionCheck)
        }

        $plan | Should -HaveCount 0
    }

    It 'ignores historical or unchanged changelog versions' {
        $fixture = New-TerraformReleaseFixture

        $plan = InModuleScope Avm.Authoring -Parameters @{ F = $fixture } {
            param($F)
            Mock Get-AvmTerraformReleaseRemoteTag { $null }
            @(Initialize-AvmTerraformReleaseMatrix -Root $F.Root -BaseCommit $F.Base `
                    -TargetCommit $F.Target -SkipModuleVersionCheck)
        }

        $plan | Should -HaveCount 0
    }

    It 'rejects a changed plan without creating a tag' {
        $fixture = New-TerraformReleaseFixture -NewChangelog @'
# Changelog

## [v0.1.1]

Fix the example migration path.

## [v0.1.0]

Initial release.
'@

        InModuleScope Avm.Authoring -Parameters @{ F = $fixture } {
            param($F)
            Mock Get-AvmTerraformReleaseRemoteTag { $null }
            { Set-AvmTerraformReleaseTags -Root $F.Root -ModulePath 'tf/ptn/example-repo' `
                    -ExpectedTag 'tf/ptn/example-repo/v9.9.9' -BaseCommit $F.Base `
                    -TargetCommit $F.Target -SkipModuleVersionCheck -WhatIf } |
                Should -Throw '*release changed*'
            @(& git -C $F.Root tag --list) | Should -HaveCount 0
        }
    }
}
