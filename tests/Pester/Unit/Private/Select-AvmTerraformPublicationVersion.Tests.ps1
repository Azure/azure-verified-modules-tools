BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force

    function New-PublicationTag {
        param([string] $Version, [string] $Notes = 'Manual release notes', [switch] $Historical,
            [string] $Commit = ('a' * 40), [string[]] $Ancestors = @(), [string] $Tree = $Commit)

        [pscustomobject]@{
            Ref             = "refs/tags/tf/ptn/example-repo/$Version"
            ObjectId        = if ($Historical) { 'f' * 40 } else { 'b' * 40 }
            Commit          = $Commit
            IsOnMain        = $true
            AncestorCommits = $Ancestors
            TreeId          = $Tree
            Notes           = if ($Historical) { '' } else { $Notes }
            ModuleId        = if (-not $Historical) { 'avm-ptn-example-repo' }
            Repository      = if (-not $Historical) { 'Azure/terraform-azurerm-avm-ptn-example-repo' }
        }
    }

    function Get-PublicationSelection {
        param([object[]] $Tags, [hashtable] $Legacy = @{}, [string[]] $Published = @(),
            [long] $DestinationId = 1015344414)

        InModuleScope Avm.Authoring -Parameters @{
            Tags = $Tags; Legacy = $Legacy; Published = $Published; DestinationId = $DestinationId
        } {
            param($Tags, $Legacy, $Published, $DestinationId)
            Select-AvmTerraformPublicationVersion -ModulePath 'tf/ptn/example-repo' -ModuleId 'avm-ptn-example-repo' `
                -Repository 'Azure/terraform-azurerm-avm-ptn-example-repo' -ExpectedRepositoryId 1015344414 `
                -RepositoryId $DestinationId -SourceTags $Tags -LegacyTags $Legacy -PublishedLegacyReleaseTags $Published
        }
    }
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Terraform publication version selection' {
    It 'sorts numeric versions, accepts manual notes and excludes malformed refs from the pending list' {
        $tags = @(
            New-PublicationTag '0.10.0' 'AVM Terraform release tf/ptn/example-repo/0.10.0' -Commit ('c' * 40) -Ancestors ('a' * 40)
            New-PublicationTag '0.099.0'
            New-PublicationTag '0.9.9'
        )
        $selection = @(Get-PublicationSelection -Tags $tags)
        @($selection | Where-Object Status -eq Pending).Version | Should -Be @('0.9.9', '0.10.0')
        @($selection | Where-Object Status -eq Rejected).Version | Should -Be @('0.099.0')
    }

    It 'blocks the module when a canonical source version exceeds the supported range' {
        $tags = @(New-PublicationTag '0.0.2147483648'; New-PublicationTag '0.1.0')
        $selection = @(Get-PublicationSelection -Tags $tags)
        $selection.Status | Should -Be @('Blocked', 'Blocked')
        $selection[0].Reason | Should -Match 'supported range'
    }

    It 'skips already-published historical tags that share a module tree without source metadata' {
        $tags = @(
            New-PublicationTag '0.1.2' -Historical
            New-PublicationTag '0.1.3' -Historical -Commit ('e' * 40) -Tree ('a' * 40) -Ancestors ('a' * 40)
            New-PublicationTag '0.1.4' -Commit ('c' * 40) -Ancestors ('e' * 40)
        )
        $selection = @(Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.2' = 'd' * 40; '0.1.3' = 'f' * 40 } `
                -Published @('v0.1.2', '0.1.3'))
        $selection.Status | Should -Be @('Historical', 'Historical', 'Pending')
    }

    It 'reselects an existing destination tag until its published Release is observed' {
        $tags = @(
            New-PublicationTag '0.1.3' -Historical
            New-PublicationTag '0.1.4' -Commit ('c' * 40) -Ancestors ('a' * 40)
        )
        $legacy = @{ 'v0.1.3' = 'd' * 40; 'v0.1.4' = 'e' * 40 }
        $pending = @(Get-PublicationSelection -Tags $tags -Legacy $legacy -Published @('v0.1.3', '0.1.4'))
        $pending.Status | Should -Be @('Historical', 'Pending')
        $complete = @(Get-PublicationSelection -Tags $tags -Legacy $legacy -Published @('v0.1.3', 'v0.1.4'))
        $complete.Status | Should -Be @('Historical', 'Historical')
    }

    It 'holds the module for an unexplained legacy-only version without advancing the floor' {
        $tags = @(
            New-PublicationTag '0.1.3' -Historical
            New-PublicationTag '0.1.4' -Commit ('c' * 40) -Ancestors ('a' * 40)
            New-PublicationTag '0.1.6' -Commit ('e' * 40) -Ancestors ('c' * 40)
        )
        $selection = @(Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.3' = 'd' * 40; 'v0.1.5' = 'f' * 40 } `
                -Published 'v0.1.3')
        $selection.Version | Should -Be @('0.1.3', '0.1.4', '0.1.5', '0.1.6')
        $selection.Status | Should -Be @('Historical', 'Blocked', 'Blocked', 'Blocked')
        $selection[2].Reason | Should -Match 'no valid monorepo tag'
    }

    It 'selects a valid forward tag with the same module tree without stalling later versions' {
        $tags = @(
            New-PublicationTag '0.1.4'
            New-PublicationTag '0.1.5' -Commit ('c' * 40) -Tree ('a' * 40) -Ancestors ('a' * 40)
            New-PublicationTag '0.1.6' -Commit ('e' * 40) -Ancestors ('c' * 40)
        )
        $selection = @(Get-PublicationSelection -Tags $tags)
        $selection.Status | Should -Be @('Pending', 'Pending', 'Pending')
    }

    It 'selects two distinct annotated versions on the same commit in version order' {
        $first = New-PublicationTag '0.1.4'
        $later = New-PublicationTag '0.1.5'
        $later.ObjectId = 'c' * 40
        $selection = @(Get-PublicationSelection -Tags @($later, $first))
        $selection.Version | Should -Be @('0.1.4', '0.1.5')
        $selection.Status | Should -Be @('Pending', 'Pending')
    }

    It 'blocks a later version without forward ancestry' {
        $first = New-PublicationTag '0.1.4'
        $later = New-PublicationTag '0.1.5' -Commit ('c' * 40)
        $selection = @(Get-PublicationSelection -Tags @($first, $later))
        $selection.Status | Should -Be @('Pending', 'Blocked')
        $selection[1].Reason | Should -Match 'forward commit'
    }

    It 'rejects a remapped source identity and holds later versions' {
        $tag = New-PublicationTag '0.1.3'
        $tag.Repository = 'Azure/terraform-azurerm-avm-ptn-other'
        $selection = @(Get-PublicationSelection -Tags @($tag; New-PublicationTag '0.1.4'))
        $selection.Status | Should -Be @('Rejected', 'Blocked')
    }

    It 'holds a matching legacy version when the monorepo tag is off main' {
        $tag = New-PublicationTag '0.1.3' -Historical
        $tag.IsOnMain = $false
        $selection = @(Get-PublicationSelection -Tags @($tag; New-PublicationTag '0.1.4') `
                -Legacy @{ 'v0.1.3' = 'd' * 40 })
        $selection.Status | Should -Be @('Blocked', 'Blocked')
    }

    It 'fails closed for a recreated destination or conflicting normalized legacy refs' {
        $tags = @(New-PublicationTag '0.1.4')
        { Get-PublicationSelection -Tags $tags -DestinationId 42 } | Should -Throw '*repository ID*'
        {
            Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.3' = 'a' * 40; '0.1.3' = 'd' * 40 }
        } | Should -Throw '*Conflicting legacy tag targets*'
    }
}
