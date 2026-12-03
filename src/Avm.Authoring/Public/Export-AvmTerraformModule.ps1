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

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for source or offline callers.

    .PARAMETER AllowPathFallback
        Allow a path-resolved Conftest binary with the lock-pinned version when
        parsing Terraform configuration.

    .OUTPUTS
        A PSCustomObject describing the resolved source and exported file count.

    .EXAMPLE
        PS> Export-AvmTerraformModule -Root . -ModulePath 'tf/ptn/example-repo' -Destination $temp
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Destination,
        [switch] $AllowPathFallback,
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck

    $repositoryRoot = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath
    $source = Join-Path $repositoryRoot $ModulePath.Replace('/', [IO.Path]::DirectorySeparatorChar)
    $entry = Get-AvmTerraformMonorepoModule -Path $source
    if ($null -eq $entry -or $entry.ModulePath -cne $ModulePath) {
        throw [AvmConfigurationException]::new(
            "Module path '$ModulePath' is not an exact Terraform monorepo mapping.")
    }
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
    $tree = Invoke-AvmProcess -FilePath $git -WorkingDirectory $repositoryRoot `
        -ArgumentList @('ls-tree', '-r', '-z', '--full-tree', 'HEAD', '--', $ModulePath)
    $manifest = [Collections.Generic.List[object]]::new()
    foreach ($record in @(
            $tree.StdOut.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)
        )) {
        $match = [regex]::Match(
            $record,
            '^(?<mode>\d{6}) (?<type>[a-z]+) (?<object>[0-9a-f]{40,64})\t(?<path>.+)$')
        if (-not $match.Success) {
            throw [AvmConfigurationException]::new(
                "Git returned an invalid export manifest record for '$ModulePath'.")
        }
        if ($match.Groups['mode'].Value -ceq '160000') {
            throw [AvmConfigurationException]::new(
                "Terraform module '$ModulePath' contains a Git submodule, which is not supported for publishing.")
        }
        if ($match.Groups['mode'].Value -ceq '120000') {
            throw [AvmConfigurationException]::new(
                "Terraform module '$ModulePath' contains a symbolic link, which is not supported for publishing.")
        }
        if ($match.Groups['type'].Value -cne 'blob' -or
            $match.Groups['mode'].Value -cnotin @('100644', '100755')) {
            throw [AvmConfigurationException]::new(
                "Terraform module '$ModulePath' contains unsupported Git mode '$($match.Groups['mode'].Value)'.")
        }
        $path = $match.Groups['path'].Value
        $prefix = "$ModulePath/"
        if (-not $path.StartsWith($prefix, [StringComparison]::Ordinal)) {
            throw [AvmConfigurationException]::new(
                "Git export manifest contains a path outside '$ModulePath'.")
        }
        $null = $manifest.Add([pscustomobject]@{
                Path   = $path
                Object = $match.Groups['object'].Value
                Mode   = $match.Groups['mode'].Value
            })
    }
    if ($manifest.Count -eq 0) {
        throw [AvmConfigurationException]::new(
            "Git export manifest does not contain module '$ModulePath'.")
    }
    $dirty = Invoke-AvmProcess -FilePath $git -WorkingDirectory $repositoryRoot `
        -ArgumentList @('status', '--porcelain=v1', '-z', '--untracked-files=no', '--', $ModulePath)
    if (-not [string]::IsNullOrEmpty($dirty.StdOut)) {
        throw [AvmConfigurationException]::new(
            "Terraform module '$ModulePath' differs from the selected Git tree.")
    }

    $excludedRoots = @('.github', '.devcontainer', '.vscode', '.copilot', '.terraform')
    $excludedFiles = @('AGENTS.md', 'tfplan', 'tfplan.json')
    $exportFiles = @(
        $manifest | ForEach-Object {
            $entryPath = $_.Path.Substring($ModulePath.Length + 1)
            $filePath = Join-Path $source (
                $entryPath.Replace('/', [IO.Path]::DirectorySeparatorChar))
            if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
                throw [AvmConfigurationException]::new(
                    "Git export manifest file '$entryPath' is missing from the checkout.")
            }
            $file = Get-Item -LiteralPath $filePath -Force
            if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw [AvmConfigurationException]::new(
                    "Terraform module '$ModulePath' contains unsupported linked file '$entryPath'.")
            }
            [pscustomobject]@{
                File         = $file
                RelativePath = $entryPath
                Mode         = $_.Mode
                Object       = $_.Object
            }
        } | Where-Object {
            $relative = $_.RelativePath
            $segments = $relative -split '/'
            $segments -notcontains '.git' -and $segments[0] -notin $excludedRoots -and
            $_.File.Name -notin $excludedFiles -and
            $_.File.Name -notlike '*.tfstate*'
        }
    )
    if (-not $PSCmdlet.ShouldProcess(
            $ModulePath, "Export isolated module to $destinationFull")) {
        return [pscustomobject]@{
            ModuleId = $entry.ModuleId; ModulePath = $ModulePath
            Destination = $destinationFull; Files = $exportFiles.Count
        }
    }
    $terraformFiles = @($exportFiles | ForEach-Object File |
            Where-Object {
                ($_.Name -clike '*.tf' -or $_.Name -clike '*.tf.json') -and
                @([IO.Path]::GetRelativePath($source, $_.FullName) -split '[\\/]') -notcontains '.terraform'
            })
    if ($terraformFiles.Count -gt 0) {
        $hasHcl = @($terraformFiles | Where-Object { $_.Name -clike '*.tf' }).Count -gt 0
        $conftestPath = if ($hasHcl) {
            (Resolve-AvmTool -Name conftest -ModuleRoot $source `
                -AllowPathFallback:$AllowPathFallback).Path
        }
        else {
            ''
        }
        $terraformDirectories = @($terraformFiles | ForEach-Object DirectoryName |
                Sort-Object -Unique)
        foreach ($terraformDirectory in $terraformDirectories) {
            $configuration = Read-AvmTerraformConfigurationDocument `
                -Path $terraformDirectory -StageRoot $repositoryRoot -ConftestPath $conftestPath
            foreach ($document in @($configuration.Documents)) {
                if (-not $document.Contains('module')) { continue }
                if ($document.module -isnot [System.Collections.IDictionary]) {
                    throw [AvmConfigurationException]::new(
                        "Cannot inspect module declarations in '$terraformDirectory'.")
                }
                foreach ($module in $document.module.Values) {
                    foreach ($call in @($module)) {
                        if ($call -isnot [System.Collections.IDictionary] -or
                            -not $call.Contains('source') -or $call.source -isnot [string]) {
                            throw [AvmConfigurationException]::new(
                                "Module declarations in '$terraformDirectory' require a static source.")
                        }
                        $moduleSource = ([string]$call.source).Replace('\', '/')
                        if (-not $moduleSource.StartsWith('./', [StringComparison]::Ordinal) -and
                            -not $moduleSource.StartsWith('../', [StringComparison]::Ordinal)) {
                            continue
                        }
                        $local = [IO.Path]::GetFullPath((Join-Path $terraformDirectory `
                                    $moduleSource.Replace('/', [IO.Path]::DirectorySeparatorChar)))
                        $localPrefix = [IO.Path]::TrimEndingDirectorySeparator($local) +
                        [IO.Path]::DirectorySeparatorChar
                        $insideSource = $localPrefix.StartsWith(
                            $sourceFull, [StringComparison]::OrdinalIgnoreCase)
                        $projectedPath = if ($insideSource) {
                            [IO.Path]::GetRelativePath($source, $local).Replace('\', '/').TrimEnd('/')
                        }
                        else {
                            $null
                        }
                        $existsInProjection = if ($projectedPath -ceq '.') {
                            $exportFiles.Count -gt 0
                        }
                        elseif ($projectedPath) {
                            @(
                                $exportFiles | Where-Object {
                                    $_.RelativePath.StartsWith(
                                        "$projectedPath/", [StringComparison]::OrdinalIgnoreCase)
                                }
                            ).Count -gt 0
                        }
                        else {
                            $false
                        }
                        if (-not $insideSource -or
                            -not (Test-Path -LiteralPath $local -PathType Container) -or
                            -not $existsInProjection) {
                            throw [AvmConfigurationException]::new(
                                "Terraform configuration in '$terraformDirectory' references local source '$moduleSource' outside '$ModulePath' or outside the exported projection.")
                        }
                    }
                }
            }
        }
    }

    $null = New-Item -ItemType Directory -Path $destinationFull -Force
    $copied = 0
    foreach ($exportFile in $exportFiles) {
        $file = $exportFile.File
        $relative = $exportFile.RelativePath
        $target = Join-Path $destinationFull ($relative.Replace('/', [IO.Path]::DirectorySeparatorChar))
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force
        $checkoutArguments = @(
            'checkout-index', '--temp', '--ignore-skip-worktree-bits',
            '--', "$ModulePath/$relative"
        )
        $staged = Invoke-AvmProcess -FilePath $git -WorkingDirectory $repositoryRoot `
            -ArgumentList $checkoutArguments
        $stagedPath = ([string]$staged.StdOut).Split("`t", 2)[0].Trim()
        if (-not [IO.Path]::IsPathRooted($stagedPath)) {
            $stagedPath = Join-Path $repositoryRoot $stagedPath
        }
        if ([string]::IsNullOrWhiteSpace($stagedPath) -or
            -not (Test-Path -LiteralPath $stagedPath -PathType Leaf)) {
            throw [AvmConfigurationException]::new(
                "Git could not materialize tracked blob '$relative' for export.")
        }
        try {
            $bytes = [IO.File]::ReadAllBytes($stagedPath)
            $prefixLength = [Math]::Min(200, $bytes.Length)
            $prefix = [Text.Encoding]::UTF8.GetString($bytes, 0, $prefixLength)
            if ($prefix.StartsWith(
                    'version https://git-lfs.github.com/spec/v1',
                    [StringComparison]::Ordinal)) {
                throw [AvmConfigurationException]::new(
                    "Terraform module '$ModulePath' contains unsupported Git LFS file '$relative'.")
            }
            Copy-Item -LiteralPath $stagedPath -Destination $target -Force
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
        $copied++
    }

    $readmePath = Join-Path $destinationFull 'README.md'
    if (-not (Test-Path -LiteralPath $readmePath -PathType Leaf)) {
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
        [IO.File]::WriteAllText(
            $readmePath, $banner + $readme, [Text.UTF8Encoding]::new($false))
    }

    [pscustomobject]@{
        ModuleId        = $entry.ModuleId
        ModulePath      = $ModulePath
        Repository      = $entry.Repository
        RegistryAddress = $entry.RegistryAddress
        Destination     = $destinationFull
        Files           = $copied
    }
}
