function Read-AvmTerraformDocsAuthoredText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Name
    )

    $encoding = [System.Text.UTF8Encoding]::new($false, $true)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -or $item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw [AvmConfigurationException]::new(
            "Terraform documentation requires a regular '$Name' file: $Path")
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xef -and
        $bytes[1] -eq 0xbb -and $bytes[2] -eq 0xbf) {
        throw [AvmConfigurationException]::new(
            "Terraform documentation '$Name' must use UTF-8 without BOM: $Path")
    }
    try { $text = $encoding.GetString($bytes) }
    catch [System.Text.DecoderFallbackException] {
        throw [AvmConfigurationException]::new(
            "Terraform documentation '$Name' must contain valid UTF-8: $Path")
    }
    if ($text.Contains("`r")) {
        throw [AvmConfigurationException]::new(
            "Terraform documentation '$Name' must use LF line endings: $Path")
    }
    return $text
}

function Initialize-AvmTerraformDocsMonorepoTarget {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Target,
        [Parameter(Mandatory)] [ValidateSet('root', 'example', 'module')] [string] $TargetKind,
        [string] $BaseConfig,
        [string] $OutputFile
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $resourceRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' `
        -AdditionalChildPath '..', 'Resources', 'terraform', 'docs'
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $standardHeader = [System.IO.File]::ReadAllText(
        (Join-Path $resourceRoot 'header.md'), $utf8)
    $standardFooter = [System.IO.File]::ReadAllText(
        (Join-Path $resourceRoot 'footer.md'), $utf8)

    $legacyHeader = Read-AvmTerraformDocsAuthoredText `
        -Path (Join-Path $Target '_header.md') -Name '_header.md'
    $notes = Read-AvmTerraformDocsAuthoredText `
        -Path (Join-Path $Target 'README.notes.md') -Name 'README.notes.md'
    if ($TargetKind -ceq 'root') {
        $metadataPath = Join-Path $Target 'metadata.json'
        $metadataJson = Read-AvmMetadataJson -Path $metadataPath
        $metadata = ConvertFrom-AvmMetadataJson -Json $metadataJson
        foreach ($field in @('moduleDisplayName', 'moduleDescription')) {
            if ($metadata[$field] -isnot [string] -or
                [string]::IsNullOrWhiteSpace($metadata[$field])) {
                throw [AvmConfigurationException]::new(
                    "Terraform monorepo documentation requires metadata field '$field'.")
            }
        }
        $header = $standardHeader.Replace('{{moduleDisplayName}}', $metadata.moduleDisplayName).
        Replace('{{moduleDescription}}', $metadata.moduleDescription)
        $headerIdentity = $header.TrimEnd()
        $module = Get-AvmTerraformMonorepoModule -Path $Target
        if ($module) {
            $query = [uri]::EscapeDataString('"' + $module.ModulePath + '/"')
            $header = $headerIdentity + "`n`n[Release notes](https://github.com/Azure/avm/releases?q=$query)"
        }
        if ($legacyHeader.StartsWith($headerIdentity, [StringComparison]::Ordinal)) {
            $legacyHeader = $legacyHeader.Substring($headerIdentity.Length).TrimStart()
        }
        elseif ($legacyHeader) {
            $header += "`n`n" + $legacyHeader.Trim()
            $legacyHeader = ''
        }
        if ($notes) {
            $header += "`n`n" + $notes.Trim()
        }
        if ($legacyHeader) {
            $header += "`n`n" + $legacyHeader.Trim()
        }
    }
    else {
        $header = $legacyHeader.Trim()
        if ($notes) {
            $header = (@($header, $notes.Trim()) |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n`n"
        }
        if ([string]::IsNullOrWhiteSpace($header)) {
            throw [AvmConfigurationException]::new(
                "Terraform monorepo documentation target '$Target' requires _header.md or README.notes.md.")
        }
    }

    $footer = $standardFooter.Trim()
    $legacyFooter = Read-AvmTerraformDocsAuthoredText `
        -Path (Join-Path $Target '_footer.md') -Name '_footer.md'
    if ($legacyFooter) {
        $trimmedLegacy = $legacyFooter.Trim()
        if ($trimmedLegacy.Contains($footer, [StringComparison]::Ordinal)) {
            $footer = $trimmedLegacy
        }
        elseif ($trimmedLegacy -cne $footer) {
            $footer = $trimmedLegacy + "`n`n" + $footer
        }
    }

    $stageName = '.avm-docs-' + [guid]::NewGuid().ToString('N')
    $targetWorkspace = Join-Path $Target $stageName
    $null = New-Item -ItemType Directory -Path $targetWorkspace -Force
    try {
        $headerPath = Join-Path $targetWorkspace 'header.md'
        $footerPath = Join-Path $targetWorkspace 'footer.md'
        [IO.File]::WriteAllText($headerPath, $header.Trim() + "`n", $utf8)
        [IO.File]::WriteAllText($footerPath, $footer.Trim() + "`n", $utf8)

        $existingConfig = if ($BaseConfig) {
            $BaseConfig
        }
        else {
            Get-AvmTerraformDocsConfig -Directory $Target
        }
        $template = if ($existingConfig) {
            Get-Content -LiteralPath $existingConfig -Raw
        }
        else {
            $templateName = if ($TargetKind -ceq 'example') {
                'example.terraform-docs.yml'
            }
            else {
                'root.terraform-docs.yml'
            }
            Get-Content -LiteralPath (Join-Path $resourceRoot $templateName) -Raw
        }
        $headerLiteral = ConvertTo-Json -InputObject "$stageName/header.md" -Compress
        $footerLiteral = ConvertTo-Json -InputObject "$stageName/footer.md" -Compress
        foreach ($setting in @(
                @{ Name = 'header-from'; Value = $headerLiteral },
                @{ Name = 'footer-from'; Value = $footerLiteral }
            )) {
            $pattern = '(?m)^' + [regex]::Escape($setting.Name) + ':.*$'
            if ([regex]::IsMatch($template, $pattern)) {
                $template = [regex]::Replace(
                    $template, $pattern, "$($setting.Name): $($setting.Value)")
            }
            else {
                $template += "`n$($setting.Name): $($setting.Value)`n"
            }
        }
        if ($TargetKind -ceq 'example' -and
            $template.Contains('__AVM_EXAMPLE_SOURCE__', [StringComparison]::Ordinal)) {
            $sourceFiles = @(
                Get-ChildItem -LiteralPath $Target -File -Force |
                    Where-Object { $_.Name -clike '*.tf' -or $_.Name -clike '*.tf.json' } |
                    Sort-Object -Property Name
            )
            $sourceFile = @(
                $sourceFiles | Where-Object { $_.Name -ceq 'main.tf' }
                $sourceFiles | Where-Object { $_.Name -ceq 'main.tf.json' }
                $sourceFiles
            ) | Select-Object -ExpandProperty Name -First 1
            if (-not $sourceFile) {
                throw [AvmConfigurationException]::new(
                    "Terraform example '$Target' requires a Terraform source file for documentation.")
            }
            $language = if ($sourceFile.EndsWith('.json')) { 'json' } else { 'hcl' }
            $template = $template.Replace('__AVM_EXAMPLE_SOURCE__', $sourceFile).
            Replace('__AVM_EXAMPLE_LANGUAGE__', $language)
        }
        $configPath = Join-Path $targetWorkspace '.terraform-docs.yml'
        [IO.File]::WriteAllText($configPath, $template, $utf8)
        $effectiveOutputFile = if ($OutputFile) {
            $OutputFile
        }
        else {
            Get-AvmTerraformDocsOutputFile -Config $configPath -Default 'README.md' `
                -ModuleRoot $Target
        }

        [pscustomobject]@{
            Config         = $configPath
            StageDirectory = $targetWorkspace
            Header         = $header.Trim() + "`n"
            Footer         = $footer.Trim() + "`n"
            OutputFile     = $effectiveOutputFile
        }
    }
    catch {
        Remove-Item -LiteralPath $targetWorkspace -Recurse -Force `
            -ErrorAction SilentlyContinue -ProgressAction SilentlyContinue
        throw
    }
}
