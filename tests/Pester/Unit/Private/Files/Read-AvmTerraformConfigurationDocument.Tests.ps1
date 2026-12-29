BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..' '..')).Path
    Import-Module (Join-Path $script:repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
}

AfterAll {
    Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue
}

Describe 'Read-AvmTerraformConfigurationDocument' {
    It 'shares the HCL2 parser and reads Terraform JSON documents directly' {
        $root = Join-Path $TestDrive ('terraform-config-' + [guid]::NewGuid().ToString('N'))
        $module = Join-Path $root 'module'
        New-Item -ItemType Directory -Path $module -Force | Out-Null
        $jsonPath = Join-Path $module 'module.tf.json'
        @'
{
  "module": {
    "json_child": {
      "source": "./modules/child"
    }
  }
}
'@ | Set-Content -LiteralPath $jsonPath -Encoding utf8NoBOM
        $hclPath = Join-Path $module 'main.tf'
        @'
module "child" {
  source = "./modules/child" # trailing comment
}
'@ | Set-Content -LiteralPath $hclPath -Encoding utf8NoBOM

        $parsed = InModuleScope 'Avm.Authoring' -Parameters @{
            P = $module; S = $root; H = $hclPath
        } {
            param($P, $S, $H)
            Mock Invoke-AvmProcess {
                $record = @([ordered]@{
                        path = $H
                        contents = @{
                            module = @{
                                child = @(@{ source = './modules/child' })
                            }
                        }
                    })
                [pscustomobject]@{
                    ExitCode = 0
                    StdOut = ConvertTo-Json -InputObject $record -Depth 10 -Compress
                    StdErr = ''
                }
            }
            $value = Read-AvmTerraformConfigurationDocument `
                -Path $P -StageRoot $S -ConftestPath 'conftest'
            Should -Invoke Invoke-AvmProcess -Exactly 1 -ParameterFilter {
                $ArgumentList -contains 'parse' -and
                $ArgumentList -contains 'hcl2' -and
                $ArgumentList -contains $H
            }
            $value
        }

        $parsed.Documents | Should -HaveCount 2
        $parsed.Documents[0].module.child[0].source | Should -Be './modules/child'
        $parsed.Documents[1].module.json_child.source | Should -Be './modules/child'
    }
}
