function Test-AvmTerraformPublicationRegistry {
    param(
        [string] $RegistryAddress,
        [string] $Version,
        [string] $Repository,
        [string] $Commit,
        [string] $Root,
        [string] $Tree,
        [int] $TimeoutSec
    )

    if ($env:AVM_OFFLINE -eq '1' -or
        $RegistryAddress -cnotmatch '\AAzure/avm-[a-z0-9-]+/(?:azure|azapi|azurerm)\z' -or
        $Repository -cnotmatch '\AAzure/terraform-(?:azure|azapi|azurerm)-avm-[a-z0-9-]+\z' -or
        $Commit -cnotmatch '\A[0-9a-f]{40}\z' -or
        $Version -cnotmatch '\A(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z' -or
        $Tree -cnotmatch '\A[0-9a-f]{40}\z' -or $TimeoutSec -le 0) {
        throw [AvmConfigurationException]::new('Registry verification requires an online, pinned Terraform publication.')
    }

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $files = @(Get-AvmTerraformPublicationTree -Root $Root -Tree $Tree)
    if ($files.Count -eq 0) { throw [AvmConfigurationException]::new('Publication tree is empty.') }
    $terraform = (Resolve-AvmTool -Name terraform).Path
    $work = [IO.Directory]::CreateTempSubdirectory('avm-registry-')
    try {
        $config = Join-Path $work.FullName 'terraform.rc'
        [IO.File]::WriteAllText($config, "provider_installation {`n  direct {}`n}`n")
        $environment = @{}
        foreach ($variable in Get-ChildItem Env:) {
            if ($variable.Name -notin 'PATH', 'SystemRoot', 'WINDIR', 'ComSpec', 'PATHEXT', 'TEMP', 'TMP', 'TMPDIR') {
                $environment[$variable.Name] = $null
            }
        }
        $environment.HOME = $environment.USERPROFILE = $work.FullName
        $environment.TF_CLI_CONFIG_FILE = $config
        $environment.GIT_CONFIG_NOSYSTEM = '1'
        $environment.GIT_TERMINAL_PROMPT = '0'
        if ($IsWindows) {
            $environment.GIT_CONFIG_COUNT = '1'
            $environment.GIT_CONFIG_KEY_0 = 'core.longpaths'
            $environment.GIT_CONFIG_VALUE_0 = 'true'
        }
        $source = "registry.terraform.io/$RegistryAddress"
        $caller = @{ module = @{ publication = @{ source = $source; version = $Version } } }
        [IO.File]::WriteAllText((Join-Path $work.FullName 'main.tf.json'), (ConvertTo-Json $caller -Depth 4 -Compress))

        $label = "Registry download for $RegistryAddress $Version"
        do {
            $remaining = $TimeoutSec - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($remaining -le 0) { throw [TimeoutException]::new("$label was not indexed within the publication budget.") }
            $response = Invoke-AvmWebRequest -Uri "https://registry.terraform.io/v1/modules/$RegistryAddress/$Version/download" `
                -Label $label -MaximumRedirection 0 -TimeoutSec ([Math]::Min(10, $remaining)) -RetryMaxAttempts 1 -SkipHttpErrorCheck
            if ($response.StatusCode -eq 204) { break }
            if ($response.StatusCode -ne 404) {
                throw [InvalidOperationException]::new("$label returned HTTP $($response.StatusCode).")
            }
            $remaining = $TimeoutSec - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($remaining -gt 0) { Start-Sleep -Seconds ([Math]::Min(15, $remaining)) }
        } while ($true)
        $location = @($response.Headers['X-Terraform-Get'])
        if ($location.Count -ne 1 -or $location[0] -cnotin
            "git::https://github.com/${Repository}?ref=$Commit", "git::https://github.com/${Repository}.git?ref=$Commit") {
            throw [AvmConfigurationException]::new("$label points at a different source or commit.")
        }

        $remaining = $TimeoutSec - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
        if ($remaining -le 0) { throw [TimeoutException]::new("$label left no time for terraform init.") }
        $result = Invoke-AvmProcess -FilePath $terraform -WorkingDirectory $work.FullName -EnvVars $environment `
            -ArgumentList @('init', '-backend=false', '-upgrade', '-input=false', '-no-color') `
            -TimeoutSec $remaining -IgnoreExitCode
        if ($result.ExitCode -ne 0) {
            throw [InvalidOperationException]::new("Registry dependency installation failed for $RegistryAddress $Version`: $($result.StdErr)")
        }
        $index = ConvertFrom-AvmStrictJson -Json ([IO.File]::ReadAllText((Join-Path $work.FullName '.terraform/modules/modules.json')))
        $entry = @($index['Modules'] | Where-Object { $_['Key'] -ceq 'publication' })
        if ($entry.Count -ne 1 -or $entry[0]['Source'] -cne $source -or $entry[0]['Version'] -cne $Version -or
            $entry[0]['Dir'] -cne '.terraform/modules/publication') {
            throw [AvmConfigurationException]::new("Registry installed an unexpected module identity for $RegistryAddress $Version.")
        }
        $installed = Join-Path $work.FullName $entry[0]['Dir']
        $rootEntry = Get-Item -LiteralPath $installed -Force
        if (-not $rootEntry.PSIsContainer -or ($rootEntry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw [AvmConfigurationException]::new('Registry installation is not a regular directory.')
        }
        $expected = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($file in $files) { $expected.Add($file.Path, $file) }
        $entries = @(Get-ChildItem -LiteralPath $installed -Force | Where-Object Name -CNE '.git' |
                ForEach-Object { $_; if ($_.PSIsContainer -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                        Get-ChildItem -LiteralPath $_.FullName -Recurse -Force
                    } })
        foreach ($file in $entries) {
            $path = [IO.Path]::GetRelativePath($installed, $file.FullName).Replace('\', '/')
            if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw [AvmConfigurationException]::new("Registry installation contains linked path '$path'.")
            }
            if ($file.PSIsContainer) { continue }
            $blob = Get-AvmGitBlobSha -Bytes ([IO.File]::ReadAllBytes($file.FullName))
            if (-not $expected.ContainsKey($path) -or $blob -cne $expected[$path].Object) {
                throw [AvmConfigurationException]::new("Registry installation differs from the publication tree at '$path'.")
            }
            $null = $expected.Remove($path)
        }
        if ($expected.Count) { throw [AvmConfigurationException]::new('Registry installation is missing publication files.') }
        if ($clock.Elapsed.TotalSeconds -gt $TimeoutSec) {
            throw [TimeoutException]::new("Registry verification for $RegistryAddress $Version exceeded the publication budget.")
        }
    }
    finally { Remove-Item -LiteralPath $work.FullName -Recurse -Force -ProgressAction SilentlyContinue -ErrorAction Continue }
}
