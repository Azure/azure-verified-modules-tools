function Test-AvmTerraformPublicationRegistry {
    param([string] $RegistryAddress, [string[]] $Versions, [int] $TimeoutSec)

    $label = "Registry versions for $RegistryAddress"
    $missing = [Collections.Generic.List[string]]::new([string[]]$Versions)
    try {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        do {
            $remaining = $TimeoutSec - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($remaining -le 0) { throw [TimeoutException]::new("not listed within $TimeoutSec seconds.") }
            $response = $null
            try {
                $response = Invoke-AvmWebRequest -Uri "https://registry.terraform.io/v1/modules/$RegistryAddress/versions" `
                    -Label $label -MaximumRedirection 0 -TimeoutSec ([Math]::Min(10, $remaining)) -RetryMaxAttempts 1 -SkipHttpErrorCheck
            }
            catch { Write-AvmLog "$label failed: $($_.Exception.Message)" -Level Warning }
            if ($response -and $response.StatusCode -eq 200) {
                $modules = (ConvertFrom-Json -InputObject $response.Content -AsHashtable)['modules']
                if ($modules -isnot [array] -or $modules.Count -ne 1 -or $modules[0]['versions'] -isnot [array]) {
                    throw [IO.InvalidDataException]::new("$label returned an unexpected response.")
                }
                $listed = @($modules[0]['versions'] | ForEach-Object { $_['version'] })
                $null = $missing.RemoveAll({ param($version) $listed -ccontains $version })
                if ($missing.Count -eq 0) { return }
            }
            elseif ($response -and $response.StatusCode -ne 404 -and $response.StatusCode -lt 500) {
                throw [InvalidOperationException]::new("$label returned HTTP $($response.StatusCode).")
            }
            $remaining = $TimeoutSec - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($remaining -gt 0) { Start-Sleep -Seconds ([Math]::Min(15, $remaining)) }
        } while ($true)
    }
    catch { return "Registry does not list $RegistryAddress $($missing -join ', ') yet: $($_.Exception.Message)" }
}