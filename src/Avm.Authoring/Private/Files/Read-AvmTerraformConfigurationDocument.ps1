function Read-AvmTerraformConfigurationDocument {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $StageRoot,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $ConftestPath
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    Assert-AvmTerraformPolicyPath -Path $Path -StageRoot $StageRoot
    $directoryFiles = @(
        Get-ChildItem -LiteralPath $Path -File -Force |
            Where-Object { -not $_.Name.StartsWith('.') }
    )
    if (@($directoryFiles | Where-Object {
                $_.Name -cmatch '\.(tfquery|tfmigrate)\.(hcl|json)$'
            }).Count -gt 0) {
        throw [AvmConfigurationException]::new(
            "Configuration '$Path' contains query or state-migration files outside normal Terraform configuration precedence.")
    }
    $files = @($directoryFiles | Where-Object {
            ($_.Name -clike '*.tf' -or $_.Name -clike '*.tf.json') -and
            -not $_.Name.EndsWith('~')
        })
    $documents = [System.Collections.Generic.List[object]]::new()
    $hclFiles = @($files | Where-Object { $_.Name -clike '*.tf' })
    foreach ($file in $files) {
        Assert-AvmTerraformPolicyPath -Path $file.FullName -StageRoot $StageRoot
    }
    if ($hclFiles.Count -gt 0) {
        $parsed = Invoke-AvmProcess -FilePath $ConftestPath `
            -ArgumentList (@('parse', '--parser', 'hcl2', '--combine') + @($hclFiles.FullName)) `
            -WorkingDirectory $Path -IgnoreExitCode
        if ($parsed.ExitCode -ne 0) {
            throw [AvmConfigurationException]::new(
                "Cannot parse Terraform configuration in '$Path'. Correct the HCL before continuing.")
        }
        try {
            $records = ConvertFrom-Json -InputObject $parsed.StdOut -AsHashtable `
                -Depth 100 -NoEnumerate -ErrorAction Stop
        }
        catch [System.ArgumentException] {
            throw [AvmConfigurationException]::new(
                "The HCL parser returned invalid JSON for '$Path'. Reinstall the configured Conftest tool.")
        }
        if ($records -isnot [array] -or $records.Count -ne $hclFiles.Count) {
            throw [AvmConfigurationException]::new(
                "The HCL parser did not return every Terraform file in '$Path'.")
        }
        $remaining = [System.Collections.Generic.HashSet[string]]::new(
            [System.StringComparer]::Ordinal)
        foreach ($file in $hclFiles) { $null = $remaining.Add($file.FullName) }
        foreach ($record in $records) {
            if ($record -isnot [System.Collections.IDictionary] -or
                -not $record.Contains('path') -or -not $record.Contains('contents') -or
                $record.path -isnot [string] -or -not $remaining.Remove($record.path) -or
                $record.contents -isnot [System.Collections.IDictionary]) {
                throw [AvmConfigurationException]::new(
                    "The HCL parser returned an incomplete or ambiguous file set for '$Path'.")
            }
            $documents.Add($record.contents)
        }
    }
    foreach ($file in @($files | Where-Object { $_.Name -clike '*.tf.json' })) {
        try {
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText(
                    $file.FullName)) -AsHashtable -Depth 100 -ErrorAction Stop
        }
        catch [System.ArgumentException] {
            throw [AvmConfigurationException]::new(
                "Cannot parse Terraform JSON configuration '$($file.FullName)'.")
        }
        if ($document -isnot [System.Collections.IDictionary]) {
            throw [AvmConfigurationException]::new(
                "Terraform JSON configuration '$($file.FullName)' must be an object.")
        }
        $documents.Add($document)
    }

    [pscustomobject]@{
        Path      = $Path
        Files     = $files
        Documents = $documents.ToArray()
    }
}
