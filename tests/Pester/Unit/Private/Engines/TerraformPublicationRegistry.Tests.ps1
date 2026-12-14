BeforeAll {
    $root = Join-Path $PSScriptRoot '..' '..' '..' '..' '..'
    Import-Module (Join-Path $root 'src/Avm.Authoring/Avm.Authoring.psd1') -Force

    function Invoke-RegistryFixture([int] $TimeoutSec = 20, [string[]] $Versions = @('0.1.4')) {
        InModuleScope Avm.Authoring -Parameters @{ TimeoutSec = $TimeoutSec; Versions = $Versions } {
            param($TimeoutSec, $Versions)
            Test-AvmTerraformPublicationRegistry -RegistryAddress 'Azure/avm-ptn-example-repo/azurerm' -Versions $Versions -TimeoutSec $TimeoutSec
        }
    }
}

Describe 'Terraform publication Registry listing' {
    BeforeEach {
        $script:responses = [Collections.Generic.Queue[object]]::new()
        InModuleScope Avm.Authoring -Parameters @{ Queue = $script:responses } { param($Queue) $script:responses = $Queue }
        Mock Start-Sleep -ModuleName Avm.Authoring {}
        Mock Invoke-AvmWebRequest -ModuleName Avm.Authoring {
            $Uri | Should -BeExactly 'https://registry.terraform.io/v1/modules/Azure/avm-ptn-example-repo/azurerm/versions'
            $PesterBoundParameters.ContainsKey('Headers') | Should -BeFalse
            $next = if ($script:responses.Count) { $script:responses.Dequeue() } else { 503 }
            if ($next -eq 'network') { throw [Net.Http.HttpRequestException]::new('connection reset') }
            if ($next -is [int]) { return @{ StatusCode = $next } }
            @{ StatusCode = 200; Content = $next }
        }
    }

    It 'returns no warning when the version is listed on the first try' {
        $script:responses.Enqueue('{"modules":[{"versions":[{"version":"0.1.3"},{"version":"0.1.4"}]}]}')
        Invoke-RegistryFixture | Should -BeNullOrEmpty
        Should -Invoke Invoke-AvmWebRequest -ModuleName Avm.Authoring -Exactly 1
    }

    It 'retries 404, 5xx, network errors and unlisted versions' {
        @(404, 503, 'network', '{"modules":[{"versions":[{"version":"0.1.3"}]}]}',
            '{"modules":[{"versions":[{"version":"0.1.4"}]}]}') | ForEach-Object { $script:responses.Enqueue($_) }
        Invoke-RegistryFixture | Should -BeNullOrEmpty
        Should -Invoke Invoke-AvmWebRequest -ModuleName Avm.Authoring -Exactly 5
    }

    It 'checks every version against each response and warns only for those still missing' {
        @('{"modules":[{"versions":[{"version":"0.1.4"}]}]}', '{"modules":[{"versions":[{"version":"0.1.4"},{"version":"0.1.5"}]}]}') |
            ForEach-Object { $script:responses.Enqueue($_) }
        Invoke-RegistryFixture -Versions '0.1.4', '0.1.5' | Should -BeNullOrEmpty
        Should -Invoke Invoke-AvmWebRequest -ModuleName Avm.Authoring -Exactly 2
        Mock Start-Sleep -ModuleName Avm.Authoring { [Threading.Thread]::Sleep(1100) }
        $script:responses.Enqueue('{"modules":[{"versions":[{"version":"0.1.4"}]}]}')
        Invoke-RegistryFixture -TimeoutSec 2 -Versions '0.1.4', '0.1.5', '0.1.6' |
            Should -Match '\ARegistry does not list Azure/avm-ptn-example-repo/azurerm 0\.1\.5, 0\.1\.6 yet: '
    }

    It 'warns when the version is not listed by the deadline' {
        Mock Start-Sleep -ModuleName Avm.Authoring { [Threading.Thread]::Sleep(1100) }
        Invoke-RegistryFixture -TimeoutSec 1 | Should -Match '\ARegistry does not list Azure/avm-ptn-example-repo/azurerm 0\.1\.4 yet: .*not listed within 1 seconds'
    }

    It 'warns on a malformed response' {
        $script:responses.Enqueue('{"modules":[]}')
        Invoke-RegistryFixture | Should -Match 'unexpected response'
        Should -Invoke Invoke-AvmWebRequest -ModuleName Avm.Authoring -Exactly 1
    }
}