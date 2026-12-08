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

    function New-PublicationMapping {
        @{ SourceObjectId = 'f' * 40; SourceCommit = 'a' * 40; LegacyRef = 'v0.1.3'; LegacyCommit = 'd' * 40 }
    }

    function Get-PublicationSelection {
        param([object[]] $Tags, [hashtable] $Legacy = @{}, [hashtable] $Mappings = @{}, [long] $DestinationId = 1015344414)

        InModuleScope Avm.Authoring -Parameters @{
            Tags = $Tags; Legacy = $Legacy; Mappings = $Mappings; DestinationId = $DestinationId
        } {
            param($Tags, $Legacy, $Mappings, $DestinationId)
            Select-AvmTerraformPublicationVersion -ModulePath 'tf/ptn/example-repo' -ModuleId 'avm-ptn-example-repo' `
                -Repository 'Azure/terraform-azurerm-avm-ptn-example-repo' -ExpectedRepositoryId 1015344414 `
                -RepositoryId $DestinationId -SourceTags $Tags -LegacyTags $Legacy -ImportMappings $Mappings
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

    It 'skips an annotated source import mapped to a lightweight legacy tag before source metadata' {
        $tags = @(New-PublicationTag '0.1.3' -Historical
            New-PublicationTag '0.1.4' -Commit ('c' * 40) -Ancestors ('a' * 40))
        $selection = @(Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.3' = 'd' * 40 } `
                -Mappings @{ '0.1.3' = New-PublicationMapping })
        $selection.Status | Should -Be @('Historical', 'Pending')
    }

    It 'holds a missing or changed historical tag: <Case>' -ForEach @(
        @{ Case = 'source missing'; Source = 'missing'; LegacyRef = 'v0.1.3' }
        @{ Case = 'object changed at same commit'; Source = 'changed'; LegacyRef = 'v0.1.3' }
        @{ Case = 'legacy missing'; Source = 'present'; LegacyRef = '' }
        @{ Case = 'original legacy ref replaced by alias'; Source = 'present'; LegacyRef = '0.1.3' }
    ) {
        $historical = New-PublicationTag '0.1.3' -Historical
        if ($Source -eq 'changed') { $historical.ObjectId = 'e' * 40 }
        $tags = @(
            if ($Source -ne 'missing') { $historical }
            New-PublicationTag '0.1.4' -Commit ('c' * 40) -Ancestors ('a' * 40)
        )
        $legacy = @{}
        if ($LegacyRef) { $legacy[$LegacyRef] = 'd' * 40 }
        $selection = @(Get-PublicationSelection -Tags $tags -Legacy $legacy `
                -Mappings @{ '0.1.3' = New-PublicationMapping })
        $selection.Status | Should -Be @('Blocked', 'Blocked')
        $selection[0].Reason | Should -Match 'import mapping'
    }

    It 'holds the module for an unexplained legacy-only version without advancing the floor' {
        $tags = @(
            New-PublicationTag '0.1.3' -Historical
            New-PublicationTag '0.1.4' -Commit ('c' * 40) -Ancestors ('a' * 40)
            New-PublicationTag '0.1.6' -Commit ('e' * 40) -Ancestors ('c' * 40)
        )
        $selection = @(Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.3' = 'd' * 40; 'v0.1.5' = 'f' * 40 } `
                -Mappings @{ '0.1.3' = New-PublicationMapping })
        $selection.Version | Should -Be @('0.1.3', '0.1.4', '0.1.5', '0.1.6')
        $selection.Status | Should -Be @('Historical', 'Blocked', 'Blocked', 'Blocked')
        $selection[2].Reason | Should -Match 'legacy tag has no matching import mapping'
    }

    It 'holds an incomplete import record even when both tag targets exist' {
        $mapping = New-PublicationMapping
        $mapping.Remove('LegacyCommit')
        $tags = @(New-PublicationTag '0.1.3' -Historical; New-PublicationTag '0.1.4')
        $selection = @(Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.3' = 'd' * 40 } `
                -Mappings @{ '0.1.3' = $mapping })
        $selection.Status | Should -Be @('Blocked', 'Blocked')
    }

    It 'blocks a later version without forward ancestry and a changed module tree: <Case>' -ForEach @(
        @{ Case = 'same commit'; PriorAncestor = $false; SameCommit = $true; SameTree = $true }
        @{ Case = 'older commit'; PriorAncestor = $false; SameCommit = $false; SameTree = $false }
        @{ Case = 'unchanged module tree'; PriorAncestor = $true; SameCommit = $false; SameTree = $true }
    ) {
        $first = New-PublicationTag '0.1.4'
        $later = New-PublicationTag '0.1.5' -Commit ('c' * 40)
        if ($PriorAncestor) { $later.AncestorCommits = @($first.Commit) }
        if ($SameCommit) { $later.Commit = $first.Commit }
        if ($SameTree) { $later.TreeId = $first.TreeId }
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

    It 'does not treat an unexplained existing destination tag as published' {
        $selection = Get-PublicationSelection -Tags @(New-PublicationTag '0.1.3') `
            -Legacy @{ 'v0.1.3' = 'a' * 40 }
        $selection.Status | Should -BeExactly 'Blocked'
    }

    It 'fails closed for a recreated destination or conflicting normalized legacy refs' {
        $tags = @(New-PublicationTag '0.1.4')
        { Get-PublicationSelection -Tags $tags -DestinationId 42 } | Should -Throw '*repository ID*'
        {
            Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.3' = 'a' * 40; '0.1.3' = 'd' * 40 }
        } | Should -Throw '*Conflicting legacy tag targets*'
    }
}
