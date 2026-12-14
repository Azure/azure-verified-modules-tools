BeforeAll {
    $root = Join-Path $PSScriptRoot '..' '..' '..' '..' '..'
    $script:module = Import-Module (Join-Path $root 'src/Avm.Authoring/Avm.Authoring.psd1') -Force -PassThru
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
