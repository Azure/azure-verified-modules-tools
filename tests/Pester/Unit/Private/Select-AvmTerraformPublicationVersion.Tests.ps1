BeforeAll {
    $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force

    function New-PublicationTag {
        param([string] $Version, [string] $Notes = 'Manual release notes', [switch] $Historical)

        [pscustomobject]@{
            Ref        = "refs/tags/tf/ptn/example-repo/$Version"
            ObjectId   = if ($Historical) { 'a' * 40 } else { 'b' * 40 }
            Commit     = 'a' * 40
            IsOnMain   = $true
            Notes      = if ($Historical) { '' } else { $Notes }
            ModuleId   = if (-not $Historical) { 'avm-ptn-example-repo' }
            Repository = if (-not $Historical) { 'Azure/terraform-azurerm-avm-ptn-example-repo' }
        }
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
            New-PublicationTag '0.10.0' 'AVM Terraform release tf/ptn/example-repo/0.10.0'
            New-PublicationTag '0.099.0'
            New-PublicationTag '0.9.9'
        )
        $selection = @(Get-PublicationSelection -Tags $tags)
        @($selection | Where-Object Status -eq Pending).Version | Should -Be @('0.9.9', '0.10.0')
        @($selection | Where-Object Status -eq Rejected).Version | Should -Be @('0.099.0')
    }

    It 'skips a verified lightweight import even when its source predates metadata' {
        $tags = @(New-PublicationTag '0.1.3' -Historical; New-PublicationTag '0.1.4')
        $selection = @(Get-PublicationSelection -Tags $tags -Legacy @{ 'v0.1.3' = 'd' * 40 } `
                -Mappings @{ '0.1.3' = @{ SourceCommit = 'a' * 40; LegacyCommit = 'd' * 40 } })
        $selection.Status | Should -Be @('Historical', 'Pending')
    }

    It 'never replaces a missing mapped tag, and later versions do not overtake it' {
        $tags = @(New-PublicationTag '0.1.3' -Historical; New-PublicationTag '0.1.4')
        $selection = @(Get-PublicationSelection -Tags $tags `
                -Mappings @{ '0.1.3' = @{ SourceCommit = 'a' * 40; LegacyCommit = 'd' * 40 } })
        $selection.Status | Should -Be @('Blocked', 'Blocked')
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
