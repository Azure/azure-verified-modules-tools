function Export-AvmTerraformModule {
    <#
    .SYNOPSIS
        Export one tagged Terraform AVM module from Azure/avm.

    .DESCRIPTION
        Resolves the exact tf/.../metadata.json module identity, copies only that
        module tree from an exact Git tree manifest, rejects unsupported links,
        Git LFS, submodules,
        development-only workflow content, and relative Terraform sources outside
        the module root, then adds an idempotent development-location banner to
        README.md. Shared publishing-repository policy files are owned by the
        caller.

    .PARAMETER Root
        Azure/avm checkout root at the selected release tag.

    .PARAMETER ModulePath
        Exact repository-relative metadata-declared module root.

    .PARAMETER Destination
        Empty or nonexistent directory that receives the isolated module tree.

    .PARAMETER Commit
        Full SHA of the selected commit, which must match HEAD. Pinned exports
        read Git objects without checking worktree status. If omitted, tracked
        worktree changes are rejected.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for source or offline callers.

    .PARAMETER AllowPathFallback
        Allow a path-resolved Conftest binary with the lock-pinned version when
        parsing Terraform configuration.

    .OUTPUTS
        A PSCustomObject describing the resolved source, exported file count,
        and expected path, Git mode, and blob SHA manifest of the export.

    .EXAMPLE
        PS> Export-AvmTerraformModule -Root . -ModulePath 'tf/ptn/example-repo' -Destination $temp
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Destination,
        [ValidatePattern('\A[0-9a-f]{40}\z', Options = 'CultureInvariant')]
        [string] $Commit,
        [switch] $AllowPathFallback,
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck

    $repositoryRoot = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath
    $source = Join-Path $repositoryRoot $ModulePath.Replace('/', [IO.Path]::DirectorySeparatorChar)
    $destinationFull = [IO.Path]::GetFullPath($Destination)
    $sourceFull = [IO.Path]::GetFullPath($source) + [IO.Path]::DirectorySeparatorChar
    $destinationPrefix = [IO.Path]::TrimEndingDirectorySeparator($destinationFull) +
    [IO.Path]::DirectorySeparatorChar
    if ($destinationPrefix.StartsWith($sourceFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw [ArgumentException]::new('The Terraform module export destination must be outside its source.')
    }
    if ((Test-Path -LiteralPath $destinationFull -PathType Container) -and
        @(Get-ChildItem -LiteralPath $destinationFull -Force).Count -gt 0) {
        throw [System.IO.IOException]::new('The Terraform module export destination must be empty.')
    }

    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $head = (Invoke-AvmReleaseGit -Root $repositoryRoot -Arguments @('rev-parse', 'HEAD')).StdOut.Trim()
    if ($Commit -and $Commit -cne $head) {
        throw [AvmConfigurationException]::new('The Terraform export checkout must match the selected commit.')
    }
    $manifest = @(Get-AvmTerraformPublicationTree -Root $repositoryRoot -Tree $head -Path $ModulePath)
    foreach ($record in $manifest) {
        if ($record.Mode -ceq '160000') {
            throw [AvmConfigurationException]::new(
                "Terraform module '$ModulePath' contains a Git submodule, which is not supported for publishing.")
        }
        if ($record.Mode -ceq '120000') {
            throw [AvmConfigurationException]::new(
                "Terraform module '$ModulePath' contains a symbolic link, which is not supported for publishing.")
        }
        if ($record.Mode -cnotin @('100644', '100755')) {
            throw [AvmConfigurationException]::new(
                "Terraform module '$ModulePath' contains unsupported Git mode '$($record.Mode)'.")
        }
        if (-not $record.Path.StartsWith("$ModulePath/", [StringComparison]::Ordinal)) {
            throw [AvmConfigurationException]::new(
                "Git export manifest contains a path outside '$ModulePath'.")
        }
    }
    if ($manifest.Count -eq 0) {
        throw [AvmConfigurationException]::new(
            "Git export manifest does not contain module '$ModulePath'.")
    }
    if (-not $Commit) {
        $dirty = Invoke-AvmProcess -FilePath $git -WorkingDirectory $repositoryRoot `
            -ArgumentList @('status', '--porcelain=v1', '-z', '--untracked-files=no', '--', $ModulePath)
        if (-not [string]::IsNullOrEmpty($dirty.StdOut)) {
            throw [AvmConfigurationException]::new(
                "Terraform module '$ModulePath' differs from the selected Git tree.")
        }
    }

    $excludedRoots = @('.github', '.devcontainer', '.vscode', '.copilot', '.terraform')
    $excludedFiles = @('AGENTS.md', 'tfplan', 'tfplan.json')
    $paths = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $expected = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $manifest) {
        $relative = $file.Path.Substring($ModulePath.Length + 1)
        $segments = $relative -split '/'
        if ($segments -contains '.git' -or $segments[0] -in $excludedRoots -or
            $segments -contains '.terraform' -or $segments[-1] -in $excludedFiles -or
            $segments[-1] -like '*.tfstate*') { continue }
        for ($part = $relative; $part; $part = $part -replace '(?:/[^/]+|^[^/]+)\z', '') {
            $normalized = $part.Normalize()
            if ($normalized -cne $part -or
                $part -imatch '[\x00-\x1f\\:*?"<>|\ufffd]|[. ](?:/|\z)|(?:\A|/)(?:con|prn|aux|nul|(?:com|lpt)[1-9\u00b9\u00b2\u00b3])(?:[./]|\z)' -or
                (-not $paths.TryAdd($part, $part) -and $paths[$part] -cne $part)) {
                throw [AvmConfigurationException]::new("Terraform module '$ModulePath' contains nonportable or ambiguous path '$relative'.")
            }
        }
        $expected[$relative] = [pscustomobject]@{
            Path = $relative; Mode = $file.Mode; Object = $file.Object
        }
    }
    if (-not $expected.ContainsKey('metadata.json') -or $expected['metadata.json'].Path -cne 'metadata.json') {
        throw [AvmConfigurationException]::new(
            "Module path '$ModulePath' is not an exact Terraform monorepo mapping from the selected commit.")
    }
    $metadataPath = "$ModulePath/metadata.json"
    $json = (Invoke-AvmReleaseGit -Root $repositoryRoot -Arguments @(
            'cat-file', 'blob', $expected['metadata.json'].Object)).StdOut
    $entry = ConvertTo-AvmTerraformMonorepoModule -Json $json -Metadata (ConvertFrom-AvmMetadataJson -Json $json) `
        -MetadataPath $metadataPath -ModulePath $ModulePath -RepositoryRoot $repositoryRoot
    if (-not $PSCmdlet.ShouldProcess(
            $ModulePath, "Export isolated module to $destinationFull")) {
        return [pscustomobject]@{
            ModuleId = $entry.ModuleId; ModulePath = $ModulePath
            Destination = $destinationFull; Files = $expected.Count; Manifest = $null
        }
    }
    $destinationExists = [IO.Directory]::Exists($destinationFull)
    if ($destinationExists -and
        ([IO.File]::GetAttributes($destinationFull) -band [IO.FileAttributes]::ReparsePoint)) {
        throw [IO.IOException]::new('The Terraform module export destination must be an empty regular directory.')
    }
    $scratchParent = if ($destinationExists) { $destinationFull } else { Split-Path -Parent $destinationFull }
    $scratch = Join-Path $scratchParent ('.avm-export-' + [guid]::NewGuid().ToString('N'))
    $toolRoot = if (-not $Commit) { $source }
    try {
        Write-AvmTerraformExport -Git $git -RepositoryRoot $repositoryRoot -ModulePath $ModulePath `
            -StageRoot $scratch -Expected $expected -ToolRoot $toolRoot -AllowPathFallback:$AllowPathFallback
        if ($destinationExists) {
            $destinationInfo = [IO.DirectoryInfo]::new($destinationFull)
            if ($destinationInfo.Attributes -band [IO.FileAttributes]::ReparsePoint -or
                ($destinationInfo.EnumerateFileSystemInfos() | Where-Object FullName -CNE $scratch)) {
                throw [IO.IOException]::new('The Terraform module export destination must be an empty regular directory.')
            }
            foreach ($item in Get-ChildItem -LiteralPath $scratch -Force) {
                $target = Join-Path $destinationFull $item.Name
                if ($item.PSIsContainer) {
                    [IO.Directory]::Move($item.FullName, $target)
                }
                else {
                    [IO.File]::Move($item.FullName, $target)
                }
            }
        }
        else {
            [IO.Directory]::Move($scratch, $destinationFull)
        }
    }
    finally {
        if ([IO.Directory]::Exists($scratch)) {
            [IO.Directory]::Delete($scratch, $true)
        }
    }

    [pscustomobject]@{
        ModuleId        = $entry.ModuleId
        ModulePath      = $ModulePath
        Repository      = $entry.Repository
        RegistryAddress = $entry.RegistryAddress
        Destination     = $destinationFull
        Files           = $expected.Count
        Manifest        = $expected
    }
}

function Write-AvmTerraformExport {
    param([string] $Git, [string] $RepositoryRoot, [string] $ModulePath, [string] $StageRoot,
        [Collections.IDictionary] $Expected, [string] $ToolRoot, [switch] $AllowPathFallback)

    $null = New-Item -ItemType Directory -Path $StageRoot -Force
    foreach ($exportFile in $expected.Values) {
        $relative = $exportFile.Path
        $target = Join-Path $StageRoot ($relative.Replace('/', [IO.Path]::DirectorySeparatorChar))
        $targetParent = Split-Path -Parent $target
        $null = New-Item -ItemType Directory -Path $targetParent -Force
        $stagedPath = Join-Path $targetParent (
            ".avm-export-" + [guid]::NewGuid().ToString('N'))
        try {
            $null = Invoke-AvmProcess -FilePath $git `
                -WorkingDirectory $repositoryRoot `
                -ArgumentList @('cat-file', 'blob', $exportFile.Object) `
                -StandardOutputPath $stagedPath
            $bytes = [IO.File]::ReadAllBytes($stagedPath)
            $prefixLength = [Math]::Min(200, $bytes.Length)
            $prefix = [Text.Encoding]::UTF8.GetString($bytes, 0, $prefixLength)
            if ($prefix.StartsWith(
                    'version https://git-lfs.github.com/spec/v1',
                    [StringComparison]::Ordinal)) {
                throw [AvmConfigurationException]::new(
                    "Terraform module '$ModulePath' contains unsupported Git LFS file '$relative'.")
            }
            [IO.File]::Move(
                $stagedPath, $target, $true)
            if (-not $IsWindows) {
                $mode = if ($exportFile.Mode -ceq '100755') {
                    [IO.UnixFileMode]::UserRead -bor
                    [IO.UnixFileMode]::UserWrite -bor
                    [IO.UnixFileMode]::UserExecute -bor
                    [IO.UnixFileMode]::GroupRead -bor
                    [IO.UnixFileMode]::GroupExecute -bor
                    [IO.UnixFileMode]::OtherRead -bor
                    [IO.UnixFileMode]::OtherExecute
                }
                else {
                    [IO.UnixFileMode]::UserRead -bor
                    [IO.UnixFileMode]::UserWrite -bor
                    [IO.UnixFileMode]::GroupRead -bor
                    [IO.UnixFileMode]::OtherRead
                }
                [IO.File]::SetUnixFileMode($target, $mode)
            }
        }
        finally {
            Remove-Item -LiteralPath $stagedPath -Force -ErrorAction SilentlyContinue
        }
    }

    $terraformFiles = @($expected.Keys | Where-Object { $_ -clike '*.tf' -or $_ -clike '*.tf.json' })
    $conftestPath = if ($terraformFiles -clike '*.tf') {
        (Resolve-AvmTool -Name conftest -ModuleRoot $ToolRoot -AllowPathFallback:$AllowPathFallback).Path
    }
    else {
        ''
    }
    $directories = $terraformFiles | ForEach-Object {
        Split-Path -Parent (Join-Path $StageRoot $_)
    } | Sort-Object -Unique -CaseSensitive
    foreach ($directory in $directories) {
        $configuration = Read-AvmTerraformConfigurationDocument `
            -Path $directory -StageRoot $StageRoot -ConftestPath $conftestPath
        foreach ($document in @($configuration.Documents)) {
            if (-not $document.Contains('module')) { continue }
            if ($document.module -isnot [Collections.IDictionary]) {
                throw [AvmConfigurationException]::new("Cannot inspect module declarations in '$directory'.")
            }
            foreach ($module in $document.module.Values) {
                foreach ($call in @($module)) {
                    if ($call -isnot [Collections.IDictionary] -or -not $call.Contains('source') -or
                        $call.source -isnot [string]) {
                        throw [AvmConfigurationException]::new("Module declarations in '$directory' require a static source.")
                    }
                    $moduleSource = $call.source.Replace('\', '/')
                    $sourceUrl = $moduleSource -ireplace '^[a-z][a-z0-9+.-]*::', ''
                    if ($sourceUrl -imatch '^(?:/|[a-z]:|~/|file:)') {
                        throw [AvmConfigurationException]::new(
                            "Terraform configuration in '$directory' references unsupported absolute local module source '$moduleSource'.")
                    }
                    if ($sourceUrl -cnotmatch '^\.\.?/') { continue }
                    if ($moduleSource -cne $sourceUrl) {
                        throw [AvmConfigurationException]::new(
                            "Terraform configuration in '$directory' references unsupported getter-prefixed local module source '$moduleSource'.")
                    }
                    $local = [IO.Path]::GetFullPath((Join-Path $directory $sourceUrl))
                    $relative = [IO.Path]::GetRelativePath($StageRoot, $local).Replace('\', '/').TrimEnd('/')
                    if ($relative -cne '.' -and -not @($expected.Keys | Where-Object {
                                $_.StartsWith("$relative/", [StringComparison]::Ordinal)
                            }).Count) {
                        throw [AvmConfigurationException]::new(
                            "Terraform configuration in '$directory' references local source '$moduleSource' outside '$ModulePath' or outside the exported projection.")
                    }
                }
            }
        }
    }

    $readmePath = Join-Path $StageRoot 'README.md'
    if (-not $expected.ContainsKey('README.md') -or $expected['README.md'].Path -cne 'README.md' -or
        -not (Test-Path -LiteralPath $readmePath -PathType Leaf)) {
        throw [AvmConfigurationException]::new(
            "Terraform module '$ModulePath' requires README.md for publishing.")
    }
    $marker = '<!-- avm-monorepo-development-location -->'
    $readme = [IO.File]::ReadAllText(
        $readmePath, [Text.UTF8Encoding]::new($false, $true))
    if (-not $readme.Contains($marker, [StringComparison]::Ordinal)) {
        $banner = @(
            $marker
            '> [!IMPORTANT]'
            "> Develop this module in [Azure/avm/$ModulePath](https://github.com/Azure/avm/tree/main/$ModulePath)."
            '> This repository is the Terraform Registry publishing endpoint.'
            ''
        ) -join "`n"
        $bytes = [Text.Encoding]::UTF8.GetBytes($banner + $readme)
        [IO.File]::WriteAllBytes($readmePath, $bytes)
        $expected['README.md'].Object = Get-AvmGitBlobSha -Bytes $bytes
    }
}
