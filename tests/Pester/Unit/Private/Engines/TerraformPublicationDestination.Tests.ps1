BeforeAll {
    $root = Join-Path $PSScriptRoot '..' '..' '..' '..' '..'
    $script:module = Import-Module (Join-Path $root 'src/Avm.Authoring/Avm.Authoring.psd1') -Force -PassThru
    $script:app = @{ actor_type = 'Integration'; actor_id = 1049636; bypass_mode = 'always' }
}

Describe 'Terraform publication App-only rulesets' {
    BeforeEach {
        $script:rule = @{
            target = 'tag'; enforcement = 'active'; rules = @(@{ type = 'creation' })
            conditions = @{ ref_name = @{ include = @('refs/tags/v[0-9]*.[0-9]*.[0-9]*'); exclude = @() } }
            bypass_actors = @($script:app)
        }
        Mock Invoke-AvmTerraformPublicationApi -ModuleName Avm.Authoring {
            $Token | Should -BeExactly 'fixture-only'
            if ($Endpoint.EndsWith('per_page=100')) {
                return , @(@{ id = 7; name = 'Restrict release tag creation to AVM App'; source = 'Azure/example' })
            }
            $script:rule
        }
    }

    It 'rejects bypass actors other than exactly the AVM App: <Name>' -ForEach @(
        @{ Name = 'accepts the App alone'; Actors = @(@{ actor_type = 'Integration'; actor_id = 1049636; bypass_mode = 'always' }); Fails = $false }
        @{ Name = 'null list'; Actors = $null; Fails = $true }
        @{ Name = 'no bypass'; Actors = @(); Fails = $true }
        @{ Name = 'another App'; Actors = @(@{ actor_type = 'Integration'; actor_id = 1; bypass_mode = 'always' }); Fails = $true }
        @{ Name = 'App and a team'; Actors = @(
                @{ actor_type = 'Integration'; actor_id = 1049636; bypass_mode = 'always' }
                @{ actor_type = 'Team'; actor_id = 501; bypass_mode = 'always' }); Fails = $true
        }
    ) {
        $script:rule.bypass_actors = $Actors
        $assert = {
            & $script:module {
                Assert-AvmTerraformPublicationRuleset -Repository 'Azure/example' -Name 'Restrict release tag creation to AVM App' `
                    -Token 'fixture-only' -AppBypass -Target tag -Includes 'refs/tags/v[0-9]*.[0-9]*.[0-9]*' -Rules 'creation'
            }
        }
        if ($Fails) { $assert | Should -Throw '*unexpected settings*' } else { $assert | Should -Not -Throw }
    }

    It 'fails closed when GitHub hides the bypass actors (App bypass: <AppBypass>)' -ForEach @(
        @{ AppBypass = $true }
        @{ AppBypass = $false }
    ) {
        $script:rule.Remove('bypass_actors')
        {
            & $script:module {
                param($AppBypass)
                Assert-AvmTerraformPublicationRuleset -Repository 'Azure/example' -Name 'Restrict release tag creation to AVM App' `
                    -Token 'fixture-only' -AppBypass:$AppBypass -Target tag -Includes 'refs/tags/v[0-9]*.[0-9]*.[0-9]*' -Rules 'creation'
            } $AppBypass
        } | Should -Throw "Cannot read ruleset bypass actors for 'Restrict release tag creation to AVM App' in 'Azure/example'; check App permission."
    }

    It 'rejects an inactive App-only ruleset' {
        $script:rule.enforcement = 'evaluate'
        {
            & $script:module {
                Assert-AvmTerraformPublicationRuleset -Repository 'Azure/example' -Name 'Restrict release tag creation to AVM App' `
                    -Token 'fixture-only' -AppBypass -Target tag -Includes 'refs/tags/v[0-9]*.[0-9]*.[0-9]*' -Rules 'creation'
            }
        } | Should -Throw '*unexpected settings*'
    }

    It 'requires the App-only branch write and tag creation rulesets before publishing' {
        Mock Get-AvmTerraformPublicationToken -ModuleName Avm.Authoring { 'fixture-only' }
        Mock Invoke-AvmTerraformPublicationApi -ModuleName Avm.Authoring {
            @{ name = 'AVM_TERRAFORM_MONOREPO_MIGRATION'; value = 'publishing-only' }
        }
        Mock Assert-AvmTerraformPublicationRuleset -ModuleName Avm.Authoring {}
        & $script:module { Assert-AvmTerraformPublishingOnly -Repository 'Azure/example' -RepositoryId 1 -DefaultBranch main }
        Should -Invoke Assert-AvmTerraformPublicationRuleset -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $Name -ceq 'Azure Verified Modules' -and $AppBypass -and $Token -ceq 'fixture-only'
        }
        Should -Invoke Assert-AvmTerraformPublicationRuleset -ModuleName Avm.Authoring -Exactly 1 -ParameterFilter {
            $Name -ceq 'Restrict release tag creation to AVM App' -and $AppBypass -and $Token -ceq 'fixture-only'
        }
    }
}

Describe 'Terraform publication source tags' {
    It 'ignores non-canonical tags before inspecting tag objects' {
        Mock Get-AvmReleaseRemoteTags -ModuleName Avm.Authoring {
            @{ 'tf/ptn/example-repo/preview' = [pscustomobject]@{ ObjectId = 'a' * 40; Commit = 'b' * 40 } }
        }
        Mock Invoke-AvmReleaseGit -ModuleName Avm.Authoring { throw 'Non-canonical tags must not be inspected.' }
        $tags = & $script:module {
            Get-AvmTerraformPublicationSourceTag -Root $TestDrive -Main ('c' * 40) `
                -Module ([pscustomobject]@{ ModulePath = 'tf/ptn/example-repo' }) -Published @()
        }
        @($tags) | Should -HaveCount 0
        Should -Invoke Invoke-AvmReleaseGit -ModuleName Avm.Authoring -Exactly 0
    }
}
