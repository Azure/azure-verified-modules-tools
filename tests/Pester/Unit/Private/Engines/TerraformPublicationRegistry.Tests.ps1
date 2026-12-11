BeforeAll {
    $root = Join-Path $PSScriptRoot '..' '..' '..' '..' '..'
    $script:module = Import-Module (Join-Path $root 'src/Avm.Authoring/Avm.Authoring.psd1') -Force -PassThru
    $script:blob = & $script:module { Get-AvmGitBlobSha -Bytes ([Text.Encoding]::UTF8.GetBytes('# fixture')) }
    $script:request = @{
        RegistryAddress = 'Azure/avm-ptn-example-repo/azurerm'; Version = '0.1.4'
        Repository = 'Azure/terraform-azurerm-avm-ptn-example-repo'; Commit = 'a' * 40
        Root = $TestDrive; Tree = 'b' * 40; TimeoutSec = 20
    }

    function Invoke-RegistryFixture {
        & $script:module { param($Request) Test-AvmTerraformPublicationRegistry @Request } $script:request
    }
}

Describe 'Terraform publication Registry install' {
    BeforeEach {
        $script:content = '# fixture'
        $script:registryCommit = 'a' * 40
        $script:indexing = $false
        Mock Resolve-AvmTool -ModuleName Avm.Authoring { @{ Path = 'terraform-fixture' } }
        Mock Get-AvmTerraformPublicationTree -ModuleName Avm.Authoring {
            [pscustomobject]@{ Path = 'main.tf'; Object = $script:blob }
        }
        Mock Invoke-AvmWebRequest -ModuleName Avm.Authoring {
            if ($script:indexing) {
                $script:indexing = $false
                return @{ StatusCode = 404 }
            }
            @{
                StatusCode = 204; Headers = @{
                    'X-Terraform-Get' = "git::https://github.com/Azure/terraform-azurerm-avm-ptn-example-repo?ref=$($script:registryCommit)"
                }
            }
        }
        Mock Invoke-AvmProcess -ModuleName Avm.Authoring {
            $ArgumentList | Should -Be @('init', '-backend=false', '-upgrade', '-input=false', '-no-color')
            $dir = [IO.Directory]::CreateDirectory((Join-Path $WorkingDirectory '.terraform/modules/publication'))
            $null = [IO.Directory]::CreateDirectory((Join-Path $dir.FullName '.git'))
            [IO.File]::WriteAllText((Join-Path $dir.FullName 'main.tf'), $script:content)
            [IO.File]::WriteAllText((Join-Path $dir.Parent.FullName 'modules.json'), @'
{"Modules":[{"Key":"publication","Source":"registry.terraform.io/Azure/avm-ptn-example-repo/azurerm","Version":"0.1.4","Dir":".terraform/modules/publication"}]}
'@)
            @{ ExitCode = 0 }
        }
    }

    It 'accepts an exact installation and ignores the downloader Git metadata' {
        Invoke-RegistryFixture
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1
    }

    It 'waits for indexing before installing the module' {
        $script:indexing = $true
        Mock Start-Sleep -ModuleName Avm.Authoring {}
        Invoke-RegistryFixture
        Should -Invoke Start-Sleep -ModuleName Avm.Authoring -Exactly 1
        Should -Invoke Invoke-AvmWebRequest -ModuleName Avm.Authoring -Exactly 2
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 1
    }

    It 'rejects a Registry version indexed against a different commit before running init' {
        $script:registryCommit = 'c' * 40
        { Invoke-RegistryFixture } | Should -Throw '*different source or commit*'
        Should -Invoke Invoke-AvmProcess -ModuleName Avm.Authoring -Exactly 0
    }

    It 'rejects unexpected file bytes despite the expected version and installed path' {
        $script:content = '# changed'
        { Invoke-RegistryFixture } | Should -Throw '*differs from the publication tree at*main.tf*'
    }
}
