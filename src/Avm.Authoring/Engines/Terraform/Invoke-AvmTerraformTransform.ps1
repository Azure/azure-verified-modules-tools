function Resolve-AvmMapotfConfigDir {
    <#
    .SYNOPSIS
        Resolve a scoped directory holding vendored mapotf configs.

    .DESCRIPTION
        Returns the absolute path to the '*.mptf.hcl' bundle passed to
        'mapotf transform --mptf-dir'. Resolution order:

          1. $env:AVM_MPTF_CONFIG_DIR/<profile>.
          2. <Root>/config/mapotf/<profile>.
          3. <ModuleRoot>/Resources/mapotf/<profile>.

        Each candidate must be a directory containing at least one
        '*.mptf.hcl' file. Throws AvmConfigurationException when none
        resolve, so the transform engine surfaces as 'skipped' (a deliberate
        placeholder) rather than running mapotf against an empty config set.

    .PARAMETER Root
        The consumer repository root, used to locate an optional
        'config/mapotf/<profile>' override. Pass $Context.Root.

    .PARAMETER Profile
        Config profile to resolve: common, module, root, module-call, variable-order, example,
        utility-module, provider-cleanup, provider-restore, provider-inheritance, provider-contract, location-inspect, unit-test-inspect,
        unit-test, or an optional test override.

    .PARAMETER Optional
        Return $null instead of throwing when the profile does not exist.

    .OUTPUTS
        [string] absolute path to the resolved config directory.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [ValidateSet('common', 'module', 'root', 'module-call', 'variable-order', 'example', 'utility-module', 'provider-cleanup', 'provider-restore', 'provider-inheritance', 'provider-contract', 'test', 'location-inspect', 'unit-test-inspect', 'unit-test')]
        [string] $ProfileName,

        [switch] $Optional
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $candidates = New-Object System.Collections.Generic.List[string]

    if ($env:AVM_MPTF_CONFIG_DIR) {
        $candidates.Add((Join-Path $env:AVM_MPTF_CONFIG_DIR $ProfileName))
    }

    $candidates.Add((Join-Path $Root (Join-Path 'config' (Join-Path 'mapotf' $ProfileName))))

    $moduleRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $candidates.Add((Join-Path $moduleRoot (Join-Path 'Resources' (Join-Path 'mapotf' $ProfileName))))

    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        if (-not (Test-Path -LiteralPath $candidate -PathType Container)) { continue }
        $configs = @(Get-ChildItem -LiteralPath $candidate -Filter '*.mptf.hcl' -File -ErrorAction SilentlyContinue)
        if ($configs.Count -gt 0) {
            return (Resolve-Path -LiteralPath $candidate).ProviderPath
        }
    }

    if ($Optional) {
        return $null
    }

    throw [AvmConfigurationException]::new(
        ("Cannot resolve the mapotf '{0}' config profile (looked in: {1}). " -f $ProfileName, ($candidates -join '; ')) +
        ("The profile normally ships inside the module under Resources/mapotf/{0}; " -f $ProfileName) +
        ("set AVM_MPTF_CONFIG_DIR or add config/mapotf/{0}/*.mptf.hcl to override it." -f $ProfileName))
}

function Get-AvmTerraformFile {
    <#
    .SYNOPSIS
        Enumerate the '*.tf' files mapotf would touch under a module root.

    .DESCRIPTION
        Returns FileInfo records for every '*.tf' and '*.tftest.hcl' file beneath $Root,
        excluding any path segment that begins with '.' (e.g. '.terraform',
        '.git') or equals 'node_modules'. Used by Invoke-AvmTerraformTransform
        to snapshot file hashes before/after the transform so the engine can
        report which files mapotf changed. Always returns an array (empty
        when nothing matches) so callers can rely on '.Count'.

    .PARAMETER Root
        The module root to walk.

    .PARAMETER IncludeBackup
        Include MaPoTF backup files when capturing or restoring a drift check.

    .OUTPUTS
        [object[]] of System.IO.FileInfo.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [switch] $IncludeBackup
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $terraformFiles = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.tf' -ErrorAction SilentlyContinue)
    $testFiles = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.tftest.hcl' -ErrorAction SilentlyContinue)
    $backupFiles = @()
    if ($IncludeBackup) {
        $backupFiles = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.mptfbackup' -ErrorAction SilentlyContinue)
    }
    return @(
        @($terraformFiles + $testFiles + $backupFiles) |
            Where-Object {
                $rel = [System.IO.Path]::GetRelativePath($Root, $_.FullName)
                $parts = $rel -split '[\\/]'
                -not ($parts | Where-Object { $_.StartsWith('.') -or $_ -eq 'node_modules' })
            }
    )
}

function Remove-AvmTerraformInspectionRoot {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Internal bounded cleanup helper; callers already gate transform execution through ShouldProcess.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Path,

        [ValidateRange(1, 600)]
        [int] $TimeoutSec = 60
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return
    }

    $pwshPath = [System.Environment]::ProcessPath
    if ([string]::IsNullOrWhiteSpace($pwshPath)) {
        $pwshPath = (Get-Command -Name 'pwsh' -CommandType Application -ErrorAction Stop).Source
    }

    $cleanupScriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ('avm-inspection-cleanup-' + [guid]::NewGuid().ToString('N') + '.ps1')
    Set-Content -LiteralPath $cleanupScriptPath -Encoding utf8NoBOM -WhatIf:$false -Value @'
param(
    [Parameter(Mandatory)]
    [string] $Root
)
if (Test-Path -LiteralPath $Root) {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction Stop -ProgressAction SilentlyContinue
}
'@
    try {
        $processInfo = [System.Diagnostics.ProcessStartInfo]::new()
        $processInfo.FileName = $pwshPath
        $processInfo.UseShellExecute = $false
        $processInfo.RedirectStandardOutput = $true
        $processInfo.RedirectStandardError = $true
        foreach ($arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $cleanupScriptPath, '-Root', $Path)) {
            $null = $processInfo.ArgumentList.Add($arg)
        }

        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = $processInfo
        $process.Start() | Out-Null
        if (-not $process.WaitForExit($TimeoutSec * 1000)) {
            try { $process.Kill($true) } catch { Write-AvmLog "provider-inspection cleanup kill failed for '$Path': $($_.Exception.Message)" -Level Verbose | Out-Null }
            Write-AvmLog ("provider-inspection cleanup timed out for '{0}' after {1}s; leaving temp directory for bounded progress." -f $Path, $TimeoutSec) -Level Warning | Out-Null
            return
        }

        if ($process.ExitCode -ne 0) {
            $stdOut = $process.StandardOutput.ReadToEnd()
            $stdErr = $process.StandardError.ReadToEnd()
            $detail = Add-AvmProcessFailureDetail `
                -Message ("provider-inspection cleanup exited with code {0} for '{1}'." -f $process.ExitCode, $Path) `
                -StdOut $stdOut `
                -StdErr $stdErr
            Write-AvmLog $detail -Level Warning | Out-Null
        }
    }
    finally {
        Remove-Item -LiteralPath $cleanupScriptPath -Force -ErrorAction SilentlyContinue -WhatIf:$false
    }
}

function Get-AvmTerraformTransformTarget {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)]
        [string] $Root
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $targets = New-Object System.Collections.Generic.List[object]
    $scopes = @(Get-AvmMetadataScope -Context ([pscustomobject]@{
                Root      = $Root
                Ecosystem = 'terraform'
            }))
    foreach ($scope in $scopes) {
        if ($scope.ChildModule -and
            @(Get-ChildItem -LiteralPath $scope.Path -File -Filter '*.tf').Count -eq 0) {
            continue
        }

        $metadataPath = Join-Path $scope.Path 'metadata.json'
        $metadataFile = @(Get-ChildItem -LiteralPath $scope.Path -File |
                Where-Object { $_.Name -ceq 'metadata.json' })
        if ($metadataFile.Count -eq 0) {
            throw [AvmConfigurationException]::new(
                "Terraform module '$($scope.Path)' requires metadata.json before telemetry transformation.")
        }
        try {
            $metadata = Get-Content -LiteralPath $metadataPath -Raw -ErrorAction Stop |
                ConvertFrom-Json -AsHashtable -ErrorAction Stop
        }
        catch {
            throw [AvmConfigurationException]::new(
                "Cannot read Terraform module metadata '$metadataPath': $($_.Exception.Message)")
        }
        if ($metadata -isnot [System.Collections.IDictionary]) {
            throw [AvmConfigurationException]::new(
                "Terraform module metadata '$metadataPath' must contain a JSON object.")
        }

        $prefix = [string]$metadata['telemetryIdPrefix']
        if ($metadata.Contains('telemetryIdPrefix') -and [string]::IsNullOrWhiteSpace($prefix)) {
            throw [AvmConfigurationException]::new(
                "Terraform module metadata '$metadataPath' has an empty telemetryIdPrefix.")
        }
        if ($prefix -and $prefix -cnotmatch '^46d3xtrf\.(res|ptn|utl)\.[0-9a-f]{7}$') {
            throw [AvmConfigurationException]::new(
                "Terraform module metadata '$metadataPath' telemetryIdPrefix must end in seven lowercase hexadecimal characters.")
        }
        $profiles = if ($prefix) {
            @('root', 'module', 'common')
        }
        else {
            @('module', 'common')
        }
        $targets.Add([pscustomobject]@{
                Path     = $scope.Path
                Scope    = if ($scope.ChildModule) { 'module' } else { 'root' }
                Profiles = $profiles
            })
    }

    $examplesDir = Join-Path $Root 'examples'
    if (Test-Path -LiteralPath $examplesDir -PathType Container) {
        foreach ($example in Get-ChildItem -LiteralPath $examplesDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name) {
            $terraformFiles = @(Get-ChildItem -LiteralPath $example.FullName -File -Filter '*.tf' -ErrorAction SilentlyContinue)
            if ($terraformFiles.Count -eq 0) {
                continue
            }
            $targets.Add([pscustomobject]@{
                    Path     = $example.FullName
                    Scope    = 'example'
                    Profiles = @('example', 'provider-cleanup', 'common')
                })
        }
    }

    foreach ($moduleTarget in @($targets | Where-Object { $_.Profiles -contains 'root' })) {
        $testsDir = Join-Path $moduleTarget.Path 'tests'
        if (Test-Path -LiteralPath $testsDir -PathType Container) {
            $testRoots = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $pending = [System.Collections.Generic.Queue[string]]::new()
            $pending.Enqueue($testsDir)
            while ($pending.Count -gt 0) {
                $scanDir = $pending.Dequeue()
                foreach ($terraformFile in @(Get-ChildItem -LiteralPath $scanDir -File -Filter '*.tf' -ErrorAction SilentlyContinue)) {
                    $null = $testRoots.Add($terraformFile.Directory.FullName)
                }
                foreach ($childDir in @(Get-ChildItem -LiteralPath $scanDir -Directory -ErrorAction SilentlyContinue)) {
                    $relativePath = [System.IO.Path]::GetRelativePath($testsDir, $childDir.FullName)
                    $relativeParts = @($relativePath -split '[\\/]')
                    if (@($relativeParts | Where-Object { $_.StartsWith('.') -or $_ -eq 'node_modules' -or $_ -eq 'fixtures' }).Count -gt 0) {
                        continue
                    }
                    $pending.Enqueue($childDir.FullName)
                }
            }
            foreach ($testRoot in $testRoots) {
                $rel = [System.IO.Path]::GetRelativePath($testsDir, $testRoot)
                if (@($rel -split '[\\/]' | Where-Object { $_.StartsWith('.') -or $_ -eq 'node_modules' }).Count -gt 0) {
                    continue
                }
                $targets.Add([pscustomobject]@{
                        Path     = $testRoot
                        Scope    = 'test'
                        Profiles = @('module-call', 'variable-order', 'provider-cleanup', 'test')
                    })
            }
        }
    }

    return $targets.ToArray()
}

function Test-AvmTerraformProviderInUse {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string] $ModulePath,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $ModuleTargets,

        [Parameter(Mandatory)]
        [string] $TestDirectory,

        [Parameter(Mandatory)]
        [ValidateSet('modtm', 'random', 'time')]
        [string] $Provider,

        [AllowEmptyCollection()]
        [string[]] $IncludeExamplePath = @()
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $modulePrefix = $ModulePath + [System.IO.Path]::DirectorySeparatorChar
    $directories = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($target in $ModuleTargets) {
        if ($target.Profiles -contains 'example' -and $target.Path -cne $ModulePath -and
            $target.Path -cnotin $IncludeExamplePath) {
            continue
        }
        if ($target.Path -cne $ModulePath -and
            -not $target.Path.StartsWith($modulePrefix, [System.StringComparison]::Ordinal)) {
            continue
        }
        $null = $directories.Add($target.Path)
    }
    $null = $directories.Add($TestDirectory)
    foreach ($directory in Get-ChildItem -LiteralPath $TestDirectory -Recurse -Directory) {
        $relativePath = [System.IO.Path]::GetRelativePath($TestDirectory, $directory.FullName)
        if (@($relativePath -split '[\\/]' | Where-Object { $_.StartsWith('.') -or $_ -eq 'node_modules' }).Count -eq 0) {
            $null = $directories.Add($directory.FullName)
        }
    }

    foreach ($directory in $directories) {
        foreach ($file in Get-ChildItem -LiteralPath $directory -File) {
            if ($file.Name.EndsWith('.tf.json', [System.StringComparison]::OrdinalIgnoreCase)) {
                try {
                    Assert-AvmTerraformLocalsOnlyJson -Path $file.FullName `
                        -ReviewMessage "Preserving $Provider mock: JSON configuration needs dependency review"
                }
                catch [AvmConfigurationException] {
                    Write-AvmLog $_.Exception.Message -Level Verbose | Out-Null
                    return $true
                }
                continue
            }
            if (-not $file.Name.EndsWith('.tf', [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            $source = [System.IO.File]::ReadAllText($file.FullName)
            if ($source -match ('(?m)^[ \t]*' + $Provider + '[ \t]*=[ \t]*\{') -or
                $source -match ('(?:hashicorp|azure)/' + $Provider) -or
                $source -match ('(?m)^[ \t]*(?:resource|data|ephemeral)[ \t]+"' + $Provider + '_[^"]+"[ \t]+"[^"]+"')) {
                return $true
            }
            $moduleBlocks = [regex]::Matches($source, '(?m)^[ \t]*module[ \t]+"[^"]+"[ \t]*\{')
            if ([regex]::Matches($source, '(?m)^[ \t]*module\b(?!\.)').Count -ne $moduleBlocks.Count) {
                Write-AvmLog "Preserving $Provider mock: module declarations in '$($file.FullName)' need dependency review." -Level Verbose | Out-Null
                return $true
            }
            foreach ($block in $moduleBlocks) {
                $sourceMatch = [regex]::Match(
                    $source.Substring($block.Index + $block.Length),
                    '\A\s*source[ \t]*=[ \t]*"(?<path>\.\.?/[^"]+)"')
                if (-not $sourceMatch.Success) {
                    Write-AvmLog "Preserving $Provider mock: a module source in '$($file.FullName)' is not a known local dependency." -Level Verbose | Out-Null
                    return $true
                }
                $dependencyPath = [System.IO.Path]::GetFullPath($sourceMatch.Groups['path'].Value, $directory)
                if (-not $directories.Contains([System.IO.Path]::TrimEndingDirectorySeparator($dependencyPath))) {
                    Write-AvmLog "Preserving $Provider mock: module dependency '$dependencyPath' was not scanned." -Level Verbose | Out-Null
                    return $true
                }
            }
        }
    }
    return $false
}

function Test-AvmTerraformScopedProviderInUse {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [object] $Scope,
        [Parameter(Mandatory)] [object[]] $ModuleTargets,
        [AllowEmptyCollection()] [string[]] $TargetPaths = @(),
        [Parameter(Mandatory)] [hashtable] $Cache,
        [Parameter(Mandatory)] [ValidateSet('modtm', 'random', 'time')] [string] $Provider,
        [switch] $IncludeSelectedExamples,
        [hashtable] $ProviderSources = @{}
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $testDirectory = Split-Path -Parent $Scope.File.FullName
    $ownerPrefix = $Scope.Owner.Path + [System.IO.Path]::DirectorySeparatorChar
    $ownerScannedPaths = @($ModuleTargets | Where-Object {
            ($_.Profiles -notcontains 'example' -or ($IncludeSelectedExamples -and $_.Path -cin $TargetPaths)) -and
            $_.Path.StartsWith($ownerPrefix, [System.StringComparison]::Ordinal)
        } | ForEach-Object { $_.Path })
    if ($ProviderSources.Count -gt 0 -and
        (Test-AvmTerraformProviderInUse -ModulePath $testDirectory -ModuleTargets @() `
            -TestDirectory $testDirectory -Provider $Provider)) {
        return $true
    }
    foreach ($path in @($Scope.Owner.Path) + $TargetPaths) {
        if ($ProviderSources.ContainsKey($path)) {
            if (@($ProviderSources[$path] | Where-Object { $_ -match "/$Provider$" }).Count -gt 0) { return $true }
            continue
        }
        if ($path -cin $ownerScannedPaths -and -not $ProviderSources.ContainsKey($Scope.Owner.Path)) {
            continue
        }
        $key = "$Provider|$path|$testDirectory"
        if ($IncludeSelectedExamples) {
            $key += '|' + (ConvertTo-Json -InputObject @($TargetPaths | Sort-Object -Unique) -Compress)
        }
        if (-not $Cache.ContainsKey($key)) {
            $examples = if ($IncludeSelectedExamples) { $TargetPaths } else { @() }
            $Cache[$key] = Test-AvmTerraformProviderInUse `
                -ModulePath $path -ModuleTargets $ModuleTargets -TestDirectory $testDirectory -Provider $Provider `
                -IncludeExamplePath $examples
        }
        if ($Cache[$key]) {
            return $true
        }
    }
    return $false
}

function Test-AvmTerraformScopedRandomProviderInUse {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [object] $Scope,
        [Parameter(Mandatory)] [object[]] $ModuleTargets,
        [AllowEmptyCollection()] [string[]] $TargetPaths = @(),
        [Parameter(Mandatory)] [hashtable] $Cache,
        [hashtable] $ProviderSources = @{}
    )

    Test-AvmTerraformScopedProviderInUse -Scope $Scope -ModuleTargets $ModuleTargets `
        -TargetPaths $TargetPaths -Cache $Cache -Provider random -ProviderSources $ProviderSources
}

function Remove-AvmLegacyTelemetryTestMock {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [object[]] $ModuleTargets,

        [object[]] $UnitTestPlans = @(),

        [string[]] $UtilityTelemetryPaths = @()
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $utilityPaths = $UtilityTelemetryPaths

    $changes = [System.Collections.Generic.List[object]]::new()
    $emptyMock = '(?m)^[ \t]*mock_provider[ \t]+"modtm"[ \t]*\{[ \t\r\n]*\}[ \t]*(?:\r?\n)?'
    $customMock = '(?m)^[ \t]*mock_provider[ \t]+"modtm"[ \t]*\{'
    $azapiMock = '(?m)^[ \t]*mock_provider[ \t]+"azapi"[ \t]*\{'
    $emptyAzapiMock = '(?m)^[ \t]*mock_provider[ \t]+"azapi"[ \t]*\{[ \t\r\n]*\}[ \t]*(?:\r?\n)?'
    $legacyReference = '(?<![A-Za-z0-9_])modtm_telemetry\.telemetry(?![A-Za-z0-9_])'
    $legacyIdentifierReference = '(?<![A-Za-z0-9_-])random_uuid(?:\s|/\*[\s\S]*?\*/|//[^\r\n]*|#[^\r\n]*)*\.' +
    '(?:\s|/\*[\s\S]*?\*/|//[^\r\n]*|#[^\r\n]*)*telemetry(?![A-Za-z0-9_-])'
    $emptyRandomMock = '(?m)^[ \t]*mock_provider[ \t]+"random"[ \t]*\{[ \t\r\n]*\}[ \t]*(?:\r?\n)?'
    $randomMock = '(?m)^[ \t]*mock_provider[ \t]+"random"[ \t]*\{'
    $randomUse = @{}
    $modtmUse = @{}

    foreach ($scope in Get-AvmTerraformTestFileScope -Root $Root -ModuleTargets $ModuleTargets) {
        $file = $scope.File
        $owner = $scope.Owner
        $unitPlan = $UnitTestPlans | Where-Object { $_.Path -ceq $file.FullName } | Select-Object -First 1
        $validatedMocks = $null -ne $unitPlan -and
        $null -ne $unitPlan.PSObject.Properties['MockMigrationValidated'] -and
        $unitPlan.MockMigrationValidated -eq $true
        $retiredProviderReferences = if ($validatedMocks) { $unitPlan.RetiredProviderReferences } else { @{ modtm = 0; random = 0 } }
        $instrumentedTargets = @($ModuleTargets |
                Where-Object { $null -ne $unitPlan -and $_.Path -cin $unitPlan.TargetPaths -and $_.Profiles -contains 'root' })
        $ownTelemetry = $owner.Profiles -contains 'root' -or $instrumentedTargets.Count -gt 0
        $utilityTelemetry = $null -ne $unitPlan -and @($unitPlan.TargetPaths | Where-Object { $_ -cin $utilityPaths }).Count -gt 0
        if (-not $ownTelemetry -and -not $utilityTelemetry) {
            continue
        }

        $original = [System.IO.File]::ReadAllText($file.FullName)
        $identifierReferences = [regex]::Matches($original, $legacyIdentifierReference,
            [System.Text.RegularExpressions.RegexOptions]::CultureInvariant, [TimeSpan]::FromSeconds(1)).Count
        $validatedIdentifierReferences = if ($validatedMocks -and
            $null -ne $unitPlan.PSObject.Properties['TelemetryCountMigration']) {
            $unitPlan.TelemetryCountMigration.ReferenceCount
        }
        else { 0 }
        if ($ownTelemetry -and $identifierReferences -ne $validatedIdentifierReferences) {
            throw [AvmConfigurationException]::new(
                "Test file '$($file.FullName)' still references retired random_uuid.telemetry; only complete zero-or-one count assertions, optionally prefixed by a ModTM or AzAPI telemetry-count assertion joined with &&, on instrumented unit-test targets can be migrated automatically. Review other references manually.")
        }
        $isUnitTest = $scope.IsUnitTest
        $retiredMock = [regex]::Match($original, $emptyMock)
        $withoutModtmMocks = [regex]::Replace($original, $emptyMock, '')
        if ([regex]::IsMatch($withoutModtmMocks, $customMock) -and
            -not ($validatedMocks -and $null -ne $unitPlan.PSObject.Properties['RetainModtmMock'] -and $unitPlan.RetainModtmMock)) {
            throw [AvmConfigurationException]::new(
                "Test file '$($file.FullName)' contains a non-empty modtm mock; remove or rewrite it manually before telemetry migration.")
        }
        $retainModtm = if ($null -ne $unitPlan -and $null -ne $unitPlan.PSObject.Properties['RetainModtmMock']) {
            $unitPlan.RetainModtmMock
        }
        else {
            $targetPaths = @()
            if ($null -ne $unitPlan) { $targetPaths = @($unitPlan.TargetPaths) }
            Test-AvmTerraformScopedProviderInUse -Scope $scope -ModuleTargets $ModuleTargets `
                -TargetPaths $targetPaths -Cache $modtmUse -Provider modtm
        }
        $updated = if ($retainModtm) { $original } else { $withoutModtmMocks }
        $retainedModtmReferences = if ($validatedMocks -and
            $null -ne $unitPlan.PSObject.Properties['RetainedProviderReferences']) {
            $unitPlan.RetainedProviderReferences.modtm
        }
        else { 0 }
        $emptyAzapi = [regex]::Match($updated, $emptyAzapiMock)
        $hasAzapiMock = [regex]::IsMatch($updated, $azapiMock)
        $needsAzapiMock = ($retiredMock.Success -and -not $hasAzapiMock) -or
        ($validatedMocks -and $unitPlan.AddDefaultAzapiMock)
        if ($isUnitTest -and ($retiredMock.Success -or $emptyAzapi.Success -or $validatedMocks)) {
            $modtmReferences = Get-AvmTerraformRetiredTestProviderReferenceCount -Text $updated -Provider modtm
            if ($updated -match '(?m)^[ \t]*provider[ \t]+"azapi"[ \t]*\{' -or
                ($null -eq $unitPlan -and $updated -match '(?m)^[ \t]*module[ \t]*\{') -or
                $modtmReferences -ne ($retiredProviderReferences.modtm + $retainedModtmReferences) -or
                (-not $validatedMocks -and $hasAzapiMock -and $updated -match '\balias[ \t]*=')) {
                throw [AvmConfigurationException]::new(
                    "Cannot automatically migrate telemetry mocks in '$($file.FullName)': an authored provider, alias, provider mapping, or delegated test module needs review.")
            }
        }
        if ($isUnitTest -and ($needsAzapiMock -or $emptyAzapi.Success)) {
            $lineEnding = if ($original.Contains("`r`n")) { "`r`n" } else { "`n" }
            $replacementMock = @'
mock_provider "azapi" {
  mock_data "azapi_client_config" {
    defaults = {
      subscription_resource_id = "/subscriptions/00000000-0000-0000-0000-000000000000"
    }
  }
}
'@
            $replacementMock = ($replacementMock.Replace("`r`n", "`n").TrimEnd() + "`n").Replace("`n", $lineEnding)
            if ($emptyAzapi.Success) {
                $updated = $updated.Remove($emptyAzapi.Index, $emptyAzapi.Length).Insert($emptyAzapi.Index, $replacementMock)
            }
            else {
                $index = if ($retiredMock.Success) { $retiredMock.Index } else { 0 }
                $updated = $updated.Insert($index, $replacementMock)
            }
        }
        if ($ownTelemetry) {
            $updated = [regex]::Replace($updated, $legacyReference, 'azapi_resource.telemetry')
        }
        if ($isUnitTest -and [regex]::IsMatch($updated, $randomMock)) {
            $targetPaths = @()
            if ($null -ne $unitPlan) {
                $targetPaths = @($unitPlan.TargetPaths)
            }
            $randomInUse = if ($validatedMocks -and $null -ne $unitPlan.PSObject.Properties['RetainRandomMock']) {
                $unitPlan.RetainRandomMock
            }
            else {
                Test-AvmTerraformScopedRandomProviderInUse -Scope $scope `
                    -ModuleTargets $ModuleTargets -TargetPaths $targetPaths -Cache $randomUse
            }
            if (-not $randomInUse) {
                $withoutEmptyMocks = [regex]::Replace($updated, $emptyRandomMock, '')
                $randomReferences = Get-AvmTerraformRetiredTestProviderReferenceCount -Text $withoutEmptyMocks -Provider random
                if ([regex]::IsMatch($withoutEmptyMocks, $randomMock) -or
                    $randomReferences -ne $retiredProviderReferences.random -or
                    ($null -eq $unitPlan -and $withoutEmptyMocks -match '(?m)^[ \t]*module[ \t]*\{')) {
                    throw [AvmConfigurationException]::new(
                        "Test file '$($file.FullName)' still uses a random mock or resource after the telemetry-only random provider was removed; review it manually.")
                }
                $updated = $withoutEmptyMocks
            }
        }
        if ($updated -cne $original) {
            $changes.Add([pscustomobject]@{ Path = $file.FullName; Content = $updated })
        }
    }

    $encoding = [System.Text.UTF8Encoding]::new($false)
    foreach ($change in $changes) {
        if ($PSCmdlet.ShouldProcess($change.Path, 'migrate retired telemetry test mocks and references')) {
            [System.IO.File]::WriteAllText($change.Path, $change.Content, $encoding)
        }
    }
}

function Get-AvmTerraformLocationInspection {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][object] $Options
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $result = Invoke-AvmProcess -FilePath $Options.ToolPath -ArgumentList @(
        'debug', '--tf-dir', $Path,
        '--mptf-dir', $Options.ProfileDirs['location-inspect'],
        '--eval', 'data.variable.location.result'
    ) -WorkingDirectory $Path -EnvVars $Options.EnvVars
    try {
        $inspection = ConvertFrom-Json -InputObject $result.StdOut -AsHashtable -ErrorAction Stop
    }
    catch {
        throw [AvmConfigurationException]::new(
            "Cannot inspect the location input in '$Path': invalid MaPoTF JSON. $($_.Exception.Message)")
    }
    if ($inspection -isnot [System.Collections.IDictionary] -or
        $inspection.Count -gt 1 -or ($inspection.Count -eq 1 -and -not $inspection.Contains('location'))) {
        throw [AvmConfigurationException]::new("Cannot inspect the location input in '$Path': invalid variable inspection.")
    }
    if ($inspection.Count -eq 0) {
        return $null
    }
    $declaration = $inspection['location']
    if ($declaration -isnot [System.Collections.IDictionary] -or
        $declaration['mptf'] -isnot [System.Collections.IDictionary] -or
        $declaration.mptf['block_address'] -cne 'variable.location' -or
        $declaration.mptf['range'] -isnot [System.Collections.IDictionary]) {
        throw [AvmConfigurationException]::new("Cannot inspect the location input in '$Path': missing native source metadata.")
    }
    return $declaration
}

function Remove-AvmTelemetryLocationLintDirective {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object[]] $Targets,
        [Parameter(Mandatory)][object] $Options
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $directive = '# tflint-ignore: terraform_unused_declarations'
    foreach ($target in $Targets) {
        $path = Join-Path $target.Path 'variables.tf'
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $content = [IO.File]::ReadAllText($path)
        if ($content -cnotmatch ('(?m)^' + [regex]::Escape($directive) + '\r?\nvariable "location" \{')) { continue }
        $declaration = Get-AvmTerraformLocationInspection -Path $target.Path -Options $Options
        if ($null -eq $declaration -or
            $declaration['type'] -cne 'string' -or
            -not $declaration.Contains('default') -or $null -ne $declaration['default'] -or
            $declaration['description'] -cne "The Azure region for this module's resources or telemetry deployment." -or
            $declaration.mptf.range['file_name'] -cne 'variables.tf') {
            continue
        }
        $guarded = @($declaration['validation'] | Where-Object {
                $_ -is [Collections.IDictionary] -and
                ($_['condition'] -creplace '\s', '') -ceq '!var.enable_telemetry||var.location!=null'
            }).Count -gt 0
        if (-not $guarded) { continue }
        $lines = @($content -split '\r?\n')
        $startLine = $declaration.mptf.range['start_line']
        if (($startLine -isnot [int] -and $startLine -isnot [long]) -or
            $startLine -lt 1 -or $startLine -gt $lines.Count -or
            $lines[$startLine - 1] -cne 'variable "location" {') {
            throw [AvmConfigurationException]::new("Cannot remove the retired location lint directive in '$path': invalid native source range.")
        }
        if ($startLine -lt 2 -or $lines[$startLine - 2] -cne $directive) { continue }
        $offsets = [regex]::Matches($content, '(?m)^')
        $start = $offsets[$startLine - 2].Index
        $length = $offsets[$startLine - 1].Index - $start
        if ($PSCmdlet.ShouldProcess($path, 'remove the retired unused-location exemption from the generated telemetry-only input')) {
            [IO.File]::WriteAllText($path, $content.Remove($start, $length), [Text.UTF8Encoding]::new($false))
        }
    }
}

function Set-AvmRequiredLocationLintDirective {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object[]] $Targets,
        [Parameter(Mandatory)][object] $Options
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $directive = '# tflint-ignore: terraform_unused_declarations'
    foreach ($target in $Targets) {
        $declaration = Get-AvmTerraformLocationInspection -Path $target.Path -Options $Options
        if ($null -eq $declaration -or $declaration.Count -ne 4 -or
            $declaration['type'] -cne 'string' -or $declaration['nullable'] -isnot [bool] -or
            $declaration.nullable -or
            $declaration['description'] -cne "The Azure region for this module's resources or telemetry deployment." -or
            $declaration.mptf.range['file_name'] -cne 'variables.tf') {
            continue
        }

        $path = Join-Path $target.Path 'variables.tf'
        $content = [System.IO.File]::ReadAllText($path)
        $lines = @($content -split '\r?\n')
        $startLine = $declaration.mptf.range['start_line']
        if (($startLine -isnot [int] -and $startLine -isnot [long]) -or
            $startLine -lt 1 -or $startLine -gt $lines.Count -or
            $lines[$startLine - 1] -cne 'variable "location" {') {
            throw [AvmConfigurationException]::new("Cannot annotate the generated location input in '$path': invalid native source range.")
        }
        if ($startLine -gt 1 -and $lines[$startLine - 2] -ceq $directive) {
            continue
        }
        $offset = [regex]::Matches($content, '(?m)^')[$startLine - 1].Index
        $lineEnding = if ($content.Contains("`r`n")) { "`r`n" } else { "`n" }
        if ($PSCmdlet.ShouldProcess($path, 'exempt the newly generated mandatory location input from the unused-declaration rule')) {
            [System.IO.File]::WriteAllText(
                $path, $content.Insert($offset, $directive + $lineEnding), [System.Text.UTF8Encoding]::new($false))
        }
    }
}

function Get-AvmTerraformProviderContractBinding {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][object[]] $Targets,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Snapshots,
        [Parameter(Mandatory)][object] $Options,
        [hashtable] $Requirements
    )

    Set-StrictMode -Version 3.0
    $bindings = @{}
    foreach ($target in $Targets) {
        $bindings[$target.Path] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    }
    foreach ($target in $Targets) {
        $result = Invoke-AvmProcess -FilePath $Options.ToolPath -WorkingDirectory $target.Path -EnvVars $Options.EnvVars -ArgumentList @(
            'debug', '--tf-dir', $target.Path, '--mptf-dir', $Options.ProfileDirs['provider-contract'],
            '--eval', '{ calls = local.provider_contract_call_bindings, requirements = local.provider_contract_requirements }'
        )
        try {
            $inspection = ConvertFrom-Json -InputObject $result.StdOut -AsHashtable -ErrorAction Stop
        }
        catch {
            throw [AvmConfigurationException]::new("Cannot inspect incoming provider contracts in '$($target.Path)': invalid native JSON.")
        }
        if ($inspection -isnot [System.Collections.IDictionary] -or
            $inspection['calls'] -isnot [System.Collections.IDictionary] -or
            $inspection['requirements'] -isnot [System.Collections.IDictionary]) {
            throw [AvmConfigurationException]::new("Cannot inspect incoming provider contracts in '$($target.Path)': invalid native calls.")
        }
        if ($null -ne $Requirements) { $Requirements[$target.Path] = $inspection.requirements }
        foreach ($call in $inspection.calls.get_Values()) {
            if ($call -isnot [System.Collections.IDictionary] -or $call['source'] -isnot [string] -or
                $call['providers'] -isnot [System.Collections.IList] -or
                @($call.providers | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
                throw [AvmConfigurationException]::new("Cannot inspect incoming provider contracts in '$($target.Path)': invalid native bindings.")
            }
            if (-not ($call.source.StartsWith('./', [StringComparison]::Ordinal) -or
                    $call.source.StartsWith('../', [StringComparison]::Ordinal))) { continue }
            $path = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($call.source, $target.Path))
            if (-not $bindings.ContainsKey($path)) { continue }
            foreach ($provider in $call.providers) { $null = $bindings[$path].Add(($provider -split '\.', 2)[0]) }
        }
    }
    foreach ($snapshot in $Snapshots) {
        $inspection = Get-AvmTerraformUnitTestInspection -Scope $snapshot.Scope -ModuleTargets $Targets -Options $Options
        foreach ($path in @($snapshot.Scope.Owner.Path) + @($inspection.test.run_modules.get_Values() | ForEach-Object { $_.dir })) {
            if (-not $bindings.ContainsKey($path)) { continue }
            foreach ($provider in $inspection.test.mock_providers.Keys) {
                $null = $bindings[$path].Add(($provider -split '\.', 2)[0])
            }
        }
    }
    return $bindings
}

function Get-AvmProviderContractLintInspection {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][hashtable] $EnvVars,
        [string] $Root = $Path,
        [switch] $AllowPathFallback
    )

    Set-StrictMode -Version 3.0
    $tool = Resolve-AvmTool -Name tflint -AllowPathFallback:$AllowPathFallback
    $inspectionRoot = Join-Path ([IO.Path]::GetTempPath()) ('avm-provider-lint-' + [guid]::NewGuid().ToString('N'))
    $configPath = Join-Path $inspectionRoot '.tflint.hcl'
    try {
        $null = [IO.Directory]::CreateDirectory($inspectionRoot)
        $workingDirectory = $Path
        $sanitized = @{}
        foreach ($file in Get-ChildItem -LiteralPath $Path -File | Where-Object {
                $_.Name.EndsWith('.tf', [StringComparison]::Ordinal) -or
                $_.Name.EndsWith('.tf.json', [StringComparison]::Ordinal)
            }) {
            $content = [IO.File]::ReadAllText($file.FullName)
            $copy = [regex]::Replace(
                $content, '(?m)^[\t ]*# tflint-ignore: terraform_unused_required_providers[\t ]*(?=\r?$)',
                { param($match) ' ' * $match.Length })
            if ($copy -cne $content) { $sanitized[$file.Name] = $copy }
        }
        if ($sanitized.Count -gt 0) {
            $relative = [IO.Path]::GetRelativePath($Root, $Path)
            if ([IO.Path]::IsPathRooted($relative) -or @($relative -split '[\\/]' | Where-Object { $_ -eq '..' }).Count -gt 0) {
                throw [AvmConfigurationException]::new("Cannot stage unused provider inspection outside '$Root': '$Path'.")
            }
            $sourceRoot = Join-Path $inspectionRoot 'source'
            $WhatIfPreference = $false
            Copy-AvmTerraformModuleTree -SourceRoot $Root -DestinationRoot $sourceRoot
            $workingDirectory = Join-Path $sourceRoot $relative
            foreach ($name in $sanitized.Keys) {
                [IO.File]::WriteAllText((Join-Path $workingDirectory $name), $sanitized[$name], [Text.UTF8Encoding]::new($false))
            }
        }
        [IO.File]::WriteAllText($configPath, @'
plugin "terraform" {
  enabled = true
  preset  = "recommended"
}
'@, [Text.UTF8Encoding]::new($false))
        $result = Invoke-AvmProcess -FilePath $tool.Path -WorkingDirectory $workingDirectory -EnvVars $EnvVars -ArgumentList @(
            '--config', $configPath, '--only=terraform_unused_required_providers', '--format=json', '--force'
        )
        try {
            $inspection = ConvertFrom-Json -InputObject $result.StdOut -AsHashtable -ErrorAction Stop
        }
        catch {
            throw [AvmConfigurationException]::new("Cannot inspect unused provider declarations in '$Path': invalid TFLint JSON.")
        }
        if ($inspection -isnot [System.Collections.IDictionary] -or
            $inspection['issues'] -isnot [System.Collections.IList] -or
            $inspection['errors'] -isnot [System.Collections.IList] -or $inspection.errors.Count -gt 0) {
            throw [AvmConfigurationException]::new("Cannot inspect unused provider declarations in '$Path': invalid TFLint inspection.")
        }
        foreach ($issue in $inspection.issues) {
            if ($issue -isnot [System.Collections.IDictionary] -or $issue['rule'] -isnot [System.Collections.IDictionary] -or
                $issue.rule['name'] -isnot [string] -or $issue['message'] -isnot [string]) {
                throw [AvmConfigurationException]::new("Cannot inspect unused provider declarations in '$Path': invalid native issue.")
            }
            if ($issue['range'] -is [System.Collections.IDictionary] -and
                $issue.range['filename'] -is [string] -and [IO.Path]::IsPathRooted($issue.range.filename) -and
                [IO.Path]::GetDirectoryName($issue.range.filename) -ceq [IO.Path]::TrimEndingDirectorySeparator($workingDirectory)) {
                $issue.range.filename = Join-Path $Path ([IO.Path]::GetFileName($issue.range.filename))
            }
        }
        return $inspection
    }
    finally {
        if (Test-Path -LiteralPath $inspectionRoot -PathType Container) {
            Remove-AvmTerraformInspectionRoot -Path $inspectionRoot -TimeoutSec 60
        }
    }
}

function Set-AvmProviderContractLintDirective {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][hashtable] $ProviderSources,
        [Parameter(Mandatory)][hashtable] $ProviderBindings,
        [Parameter(Mandatory)][object] $Options,
        [hashtable] $OriginalRequirements = @{},
        [switch] $AllowPathFallback
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $directive = '# tflint-ignore: terraform_unused_required_providers'
    foreach ($root in $ProviderSources.Keys | Sort-Object) {
        $bindings = @(if ($ProviderBindings.ContainsKey($root)) { $ProviderBindings[$root] })
        $original = if ($OriginalRequirements.ContainsKey($root)) { $OriginalRequirements[$root] } else { @{} }
        $native = Invoke-AvmProcess -FilePath $Options.ToolPath -WorkingDirectory $root -EnvVars $Options.EnvVars -ArgumentList @(
            'debug', '--tf-dir', $root, '--mptf-dir', $Options.ProfileDirs['provider-contract'],
            '--mptf-var', ('provider_contract_sources={0}' -f (ConvertTo-Json -InputObject @($ProviderSources[$root]) -Compress)),
            '--mptf-var', ('provider_contract_bindings={0}' -f (ConvertTo-Json -InputObject $bindings -Compress)),
            '--mptf-var', ('provider_contract_original_requirements={0}' -f (
                    ConvertTo-Json -InputObject $original -Depth 20 -Compress)),
            '--eval', 'local.provider_contract_names'
        )
        try {
            $providers = ConvertFrom-Json -InputObject $native.StdOut -NoEnumerate -ErrorAction Stop
        }
        catch {
            throw [AvmConfigurationException]::new("Cannot inspect retained provider contracts in '$root': invalid native JSON.")
        }
        if ($providers -isnot [System.Collections.IList] -or
            @($providers | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
            throw [AvmConfigurationException]::new("Cannot inspect retained provider contracts in '$root': invalid native provider names.")
        }
        if ($providers.Count -eq 0) { continue }
        $sourceRoot = if ($Options.PSObject.Properties['Root']) { $Options.Root } else { $root }
        $inspection = Get-AvmProviderContractLintInspection -Path $root -Root $sourceRoot `
            -EnvVars $Options.EnvVars -AllowPathFallback:$AllowPathFallback
        $selected = [System.Collections.Generic.List[object]]::new()
        foreach ($issue in $inspection.issues) {
            if ($issue -isnot [System.Collections.IDictionary] -or
                $issue['rule'] -isnot [System.Collections.IDictionary] -or
                $issue.rule['name'] -isnot [string] -or $issue['message'] -isnot [string]) {
                throw [AvmConfigurationException]::new("Cannot annotate retained provider contracts in '$root': invalid native issue.")
            }
            if ($issue.rule.name -cne 'terraform_unused_required_providers') { continue }
            foreach ($provider in $providers) {
                if ($issue.message -ceq "provider '$provider' is declared in required_providers but not used by the module") {
                    if ($issue['range'] -isnot [System.Collections.IDictionary] -or
                        $issue.range['filename'] -isnot [string] -or
                        $issue.range['start'] -isnot [System.Collections.IDictionary]) {
                        throw [AvmConfigurationException]::new("Cannot annotate retained provider contracts in '$root': missing native source range.")
                    }
                    $selected.Add([pscustomobject]@{ Provider = $provider; Range = $issue['range'] })
                }
            }
        }
        foreach ($issue in $selected | Sort-Object @{ Expression = { $_.Range.filename } },
            @{ Expression = { $_.Range.start.line }; Descending = $true }) {
            $range = $issue.Range
            if ($range -isnot [System.Collections.IDictionary] -or
                $range['filename'] -isnot [string] -or $range['start'] -isnot [System.Collections.IDictionary]) {
                throw [AvmConfigurationException]::new("Cannot annotate retained provider contracts in '$root': missing native source range.")
            }
            $path = [System.IO.Path]::GetFullPath($range.filename, $root)
            if ([System.IO.Path]::GetDirectoryName($path) -cne [System.IO.Path]::TrimEndingDirectorySeparator($root) -or
                [System.IO.Path]::GetExtension($path) -cne '.tf') {
                throw [AvmConfigurationException]::new("Cannot annotate retained provider contracts in '$root': unexpected native source path '$path'.")
            }
            $content = [System.IO.File]::ReadAllText($path)
            $lines = @($content -split '\r?\n')
            $line = $range.start['line']
            $column = $range.start['column']
            if (($line -isnot [int] -and $line -isnot [long]) -or $line -lt 1 -or $line -gt $lines.Count -or
                ($column -isnot [int] -and $column -isnot [long]) -or $column -lt 1 -or
                $column + $issue.Provider.Length - 1 -gt $lines[$line - 1].Length -or
                $lines[$line - 1].Substring($column - 1, $issue.Provider.Length) -cne $issue.Provider -or
                -not [string]::IsNullOrWhiteSpace($lines[$line - 1].Substring(0, $column - 1))) {
                throw [AvmConfigurationException]::new("Cannot annotate retained provider contracts in '$path': invalid native source range.")
            }
            if ($line -gt 1 -and $lines[$line - 2].Trim() -ceq $directive) { continue }
            $offset = [regex]::Matches($content, '(?m)^')[$line - 1].Index
            $indent = $lines[$line - 1].Substring(0, $column - 1)
            $lineEnding = if ($content.Contains("`r`n")) { "`r`n" } else { "`n" }
            if ($PSCmdlet.ShouldProcess($path, 'annotate the proven retained provider contract for TFLint')) {
                [System.IO.File]::WriteAllText(
                    $path, $content.Insert($offset, $indent + $directive + $lineEnding), [System.Text.UTF8Encoding]::new($false))
            }
        }
    }
}

function Remove-AvmTelemetryTagLintDirective {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][object[]] $Targets)

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $directive = '# tflint-ignore: avm_azapi_resource_tags_required'
    $encoding = [System.Text.UTF8Encoding]::new($false)
    foreach ($target in $Targets | Where-Object { $_.Profiles -contains 'root' }) {
        $path = Join-Path $target.Path 'main.telemetry.tf'
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }

        $original = [System.IO.File]::ReadAllText($path)
        $resources = [regex]::Matches(
            $original,
            '(?ms)^resource[ \t]+"azapi_resource"[ \t]+"telemetry"[ \t]*\{(?<body>.*?)^\}')
        if ($resources.Count -ne 1) { continue }

        $body = $resources[0].Groups['body']
        if (
            $body.Value -cnotmatch '(?m)^  type\s*=\s*"Microsoft.Resources/deployments@2025-04-01"\s*$' -or
            $body.Value -cmatch '(?m)^  tags\s*='
        ) {
            continue
        }

        $offset = $resources[0].Index
        $directiveMatch = [regex]::Match(
            $original.Substring(0, $offset),
            '(?m)^' + [regex]::Escape($directive) + '(?<lineEnding>\r?\n)\z')
        if (-not $directiveMatch.Success) { continue }

        $content = $original.Remove($directiveMatch.Index, $directiveMatch.Length)
        if ($PSCmdlet.ShouldProcess($path, 'remove the legacy generated telemetry TFLint directive')) {
            [System.IO.File]::WriteAllText($path, $content, $encoding)
        }
    }
}

function Get-AvmRemainingModtmIssue {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [object[]] $Targets
    )

    Set-StrictMode -Version 3.0
    $issues = [System.Collections.Generic.List[object]]::new()
    foreach ($target in $Targets | Where-Object { $_.Profiles -contains 'root' -or $_.Scope -in @('test', 'example') }) {
        foreach ($file in Get-ChildItem -LiteralPath $target.Path -Filter '*.tf' -File) {
            $lineNumber = 0
            foreach ($line in [System.IO.File]::ReadAllLines($file.FullName)) {
                $lineNumber++
                if ($line -cmatch '^\s*(resource|data)\s+"modtm_[^"]+"\s+"[^"]+"') {
                    $issues.Add([pscustomobject][ordered]@{
                            File     = [System.IO.Path]::GetRelativePath($Root, $file.FullName)
                            Line     = $lineNumber
                            Column   = 1
                            Severity = 'error'
                            Code     = 'avm.tf.modtm-remains'
                            Message  = 'An author-owned modtm block remains after telemetry migration; migrate it before removing the modtm provider.'
                        })
                }
            }
        }
    }
    return $issues.ToArray()
}

function Invoke-AvmMapotfTransformTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Target,

        [Parameter(Mandatory)]
        [object] $Options
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $timeoutSec = 600
    try {
        if ($Options.TransformTimeoutSec -is [int] -and $Options.TransformTimeoutSec -gt 0) {
            $timeoutSec = $Options.TransformTimeoutSec
        }
    }
    catch [System.Management.Automation.PropertyNotFoundException] {
        $timeoutSec = 600
    }

    $transformArguments = New-Object System.Collections.Generic.List[string]
    $transformArguments.Add('transform')
    foreach ($profileName in $Target.Profiles) {
        $profileDir = $Options.ProfileDirs[$profileName]
        if (-not $profileDir) {
            continue
        }
        $transformArguments.Add('--mptf-dir')
        $transformArguments.Add($profileDir)
    }
    $transformArguments.Add('--tf-dir')
    $transformArguments.Add($Target.Path)
    if ($Target.Profiles -contains 'root' -or $Target.Profiles -contains 'provider-cleanup') {
        $providerFacts = Get-AvmTerraformUtilityProviderConfigurationFact -Path $Target.Path
        $retainedConfigurations = @(@($providerFacts.Configurations) + @($providerFacts.Aliases) | Sort-Object -Unique)
        $transformArguments.Add('--mptf-var')
        $transformArguments.Add('retained_provider_configurations=' + (ConvertTo-Json -InputObject $retainedConfigurations -Compress))
    }
    if ($Target.Profiles -contains 'provider-contract') {
        $variables = @{
            provider_contract_cleanup               = $true
            provider_contract_sources               = @($Options.ProviderContractSources[$Target.Path])
            provider_contract_bindings              = @($Options.ProviderContractBindings[$Target.Path])
            provider_contract_unused                = @($Options.ProviderContractUnused[$Target.Path])
            provider_contract_original_requirements = $Options.ProviderContractOriginalRequirements[$Target.Path]
        }
        foreach ($name in $variables.Keys) {
            $transformArguments.Add('--mptf-var')
            $transformArguments.Add($name + '=' + (ConvertTo-Json -InputObject $variables[$name] -Depth 20 -Compress))
        }
    }
    if ($Target.Scope -eq 'test' -and $Target.Profiles -contains 'module-call') {
        $transformArguments.Add('--mptf-var')
        $transformArguments.Add('test_wrapper=true')
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $transform = Invoke-AvmProcess `
            -FilePath $Options.ToolPath `
            -ArgumentList $transformArguments.ToArray() `
            -WorkingDirectory $Target.Path `
            -EnvVars $Options.EnvVars `
            -IgnoreExitCode `
            -RetryNetworkFailure `
            -TimeoutSec $timeoutSec `
            -Label ('mapotf transform {0} target' -f $Target.Scope)
    }
    catch {
        $timeout = if ($_.Exception -is [System.TimeoutException]) {
            $_.Exception
        }
        elseif ($_.Exception.InnerException -is [System.TimeoutException]) {
            $_.Exception.InnerException
        }
        else {
            $null
        }
        if ($null -eq $timeout) { throw }
        throw [AvmConfigurationException]::new(
            "Cannot complete mapotf transform for '$($Target.Path)': timed out after $timeoutSec seconds.")
    }
    if ($transform.ExitCode -ne 0) {
        $message = Add-AvmProcessFailureDetail `
            -Message ('mapotf transform exited with code {0} for {1} target {2}.' -f $transform.ExitCode, $Target.Scope, $Target.Path) `
            -StdOut $transform.StdOut `
            -StdErr $transform.StdErr
        throw [AvmProcessException]::new($message)
    }
    $stopwatch.Stop()

    Write-AvmLog (
        'transform: {0} target completed in {1}: {2}' -f
        $Target.Scope, (Format-AvmDuration -Duration $stopwatch.Elapsed), $Target.Path
    ) -Level Verbose | Out-Null
}

function Invoke-AvmTerraformTransform {
    <#
    .SYNOPSIS
        Apply the AVM mapotf HCL transforms to a Terraform module.

    .DESCRIPTION
        Engine implementation called by Invoke-AvmTransform when the module
        context is Ecosystem='terraform'. Resolves the 'mapotf' binary via
        Resolve-AvmTool and the vendored config bundle via
        Resolve-AvmMapotfConfigDir, then runs, against $Context.Root:

            mapotf transform --mptf-dir <profile> [...] --tf-dir <target>
            mapotf clean-backup --tf-dir <root>

        Metadata-backed roots and child modules with a telemetryIdPrefix run
        root, module, common. Children without a prefix run module, common.
        Module calls then run module-call, variable-order, common from deepest to root after
        every child has its inputs, forwarding location and enable_telemetry
        where supported. That pass sorts variables after missing location
        inputs are generated, keeping the first transform idempotent.
        Native test-file inspection snapshots local run targets and input
        declarations before transformation. Direct provider-mocked unit runs
        receive a test-only location only when their local target gained a
        required input and neither global nor run variables already set it.
        Unknown run targets are rejected rather than rewritten.
        After those snapshots, the utility-module profile upgrades older exact
        Regions and Interfaces pins and migrates legacy naming calls in
        modern mode. Set AVM_TF_UTILITY_MIGRATION=preserve to keep exact utility
        sources, versions, inputs and migration-related provider bindings.
        The default is migrate; other nonempty values are configuration errors.
        Exact-pin validation and all other transforms remain enabled.
        A fresh dependency inspection reconciles obsolete
        ModTM bindings and requirements in affected local callers before test
        migration, without rewriting downloaded sources or trusting stale
        initialization data.
        Examples run example, provider-cleanup, common after the module calls
        have settled. Standalone test-module directories run module-call,
        variable-order, provider-cleanup and an optional consumer test profile,
        deepest first.
        Their module calls receive only missing required locations; authored
        locations, optional defaults and telemetry opt-outs remain unchanged.
        Empty modtm test mocks are retired only when selected targets no
        longer require their provider. Unchanged dependencies retain the
        mock, its proven source requirement and same-provider module bindings,
        including known local callers and example wrappers, without restoring
        unrelated unused requirements. Proven same-provider aliases and local
        literal source client defaults retain their authored values.
        A separate final provider-inheritance pass removes wholly same-name
        default module-call provider maps across every discovered scope.
        Alias/remap maps remain intact, including their default entries.
        Telemetry references and empty random mocks in direct unit tests
        with no remaining random provider usage are migrated. Custom mocks
        that cannot be removed safely fail with an actionable error. The
        final call removes '*.tf.mptfbackup' files.

        Several of the vendored configs (e.g. order_resource_attrs) read
        provider schemas, so mapotf shells out to 'terraform init' +
        'terraform providers schema'. mapotf locates 'terraform' by name on
        PATH, but GitHub-hosted runners no longer ship terraform on PATH (it
        was removed from the images). The engine therefore resolves the pinned
        terraform via Resolve-AvmTool and prepends its directory to PATH for
        the mapotf subprocess; environment variables propagate to mapotf's own
        terraform grandchild, so the schema reads succeed against the managed
        binary. A terraform that cannot be resolved (AvmToolException)
        propagates so the chain reports 'skipped', matching missing-mapotf.

        File-hash snapshots taken before and after the transform populate the
        'Changed' field (relative paths of every '*.tf' or '*.tftest.hcl'
        file added, removed or modified).

        Drift mode (-CheckDrift, used by pr-check): mapotf has no dry-run, so
        the transform still runs and any 'Changed' file becomes a Status='fail'
        Issue. The transformed content is then rolled back, so drift mode leaves
        the working copy byte-identical. The contract is "a module that already
        ran pre-commit has nothing for mapotf to change"; a non-empty change set
        in CI therefore means the author did not run pre-commit, and pr-check
        flags it.

        Root and local-module targets finish before module calls and examples
        inspect their inputs. Each group runs through the bounded Invoke-AvmParallel
        scheduler. Mapotf uses each target's working-directory providers rather
        than TF_PLUGIN_CACHE_DIR, allowing independent targets and separate AVM
        processes to run without racing Terraform's shared provider cache.
        Provider-schema and supported module-source caches use AVM cache
        directories, honoring AVM_HOME.

        mapotf exit codes: 0 = success. A transform failure caused by a
        transient network error, such as a provider download timeout, is retried
        with the shared network retry policy; other failures and retry exhaustion surface as
        AvmProcessException. A missing mapotf binary (AvmToolException) or a
        missing config bundle (AvmConfigurationException) propagates so the
        composition chain reports the step as 'skipped' on an unconfigured
        workstation.

    .PARAMETER Context
        Module context produced by Get-AvmModuleContext. Must have
        Ecosystem='terraform'.

    .PARAMETER AllowPathFallback
        Pass through to Resolve-AvmTool.

    .PARAMETER CheckDrift
        When set, treat any file mapotf changed as a failure (Status='fail'
        with one Issue per changed file) instead of a silent fix. Used by the
        pr-check chain.

    .PARAMETER ThrottleLimit
        Maximum number of independent root, module, or example targets to
        transform at once. Defaults to one for direct engine calls.

    .OUTPUTS
        pscustomobject with Engine, Tool, ToolPath, ToolSource, Status,
        FilesProcessed, Changed, Issues.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseLiteralInitializerForHashtable', '',
        Justification = 'Inspection-cache keys require ordinal, case-sensitive module identities.')]
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        $Context,

        [switch] $AllowPathFallback,

        [switch] $CheckDrift,

        [ValidateRange(1, 32)]
        [int] $ThrottleLimit = 1
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if ($Context.Ecosystem -ne 'terraform') {
        throw [System.ArgumentException]::new(
            "Invoke-AvmTerraformTransform requires a terraform context (got Ecosystem='$($Context.Ecosystem)').")
    }

    $utilityMigrationMode = $env:AVM_TF_UTILITY_MIGRATION
    if ($utilityMigrationMode -and $utilityMigrationMode -cnotin @('migrate', 'preserve')) {
        throw [AvmConfigurationException]::new(
            "AVM_TF_UTILITY_MIGRATION must be 'migrate' or 'preserve', or unset.")
    }
    if ($utilityMigrationMode -ceq 'preserve') {
        Write-AvmLog 'transform: preserving exact utility module selections' -Level Info | Out-Null
    }

    $tool = Resolve-AvmTool -Name 'mapotf' -ModuleRoot $Context.Root -AllowPathFallback:$AllowPathFallback
    $profileDirs = @{
        common                 = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'common'
        module                 = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'module'
        root                   = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'root'
        'module-call'          = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'module-call'
        'variable-order'       = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'variable-order'
        example                = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'example'
        'provider-cleanup'     = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'provider-cleanup'
        'provider-inheritance' = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'provider-inheritance'
        'provider-contract'    = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'provider-contract'
        'utility-module'       = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'utility-module'
        'provider-restore'     = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'provider-restore'
        'location-inspect'     = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'location-inspect'
        'unit-test-inspect'    = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'unit-test-inspect'
        'unit-test'            = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'unit-test'
        test                   = Resolve-AvmMapotfConfigDir -Root $Context.Root -ProfileName 'test' -Optional
    }
    Write-AvmLog 'transform: collecting scoped targets' -Level Info | Out-Null
    $targets = @(Get-AvmTerraformTransformTarget -Root $Context.Root)
    Write-AvmLog ("transform: discovered {0} target(s)" -f $targets.Count) -Level Verbose | Out-Null

    Write-AvmLog 'transform: collecting terraform file inventory' -Level Info | Out-Null
    $beforeFiles = Get-AvmTerraformFile -Root $Context.Root
    Write-AvmLog ("transform: discovered {0} terraform file(s)" -f $beforeFiles.Count) -Level Verbose | Out-Null

    if (-not $PSCmdlet.ShouldProcess($Context.Root, ("mapotf transform across {0} scoped target(s)" -f $targets.Count))) {
        return [pscustomobject][ordered]@{
            Engine         = 'terraform'
            Tool           = ('{0}/{1}' -f $tool.Name, $tool.Version)
            ToolPath       = $tool.Path
            ToolSource     = $tool.Source
            Status         = 'skipped'
            FilesProcessed = $beforeFiles.Count
            Changed        = @()
            Issues         = @()
        }
    }

    $moduleRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $bundledModuleCall = [System.IO.Path]::GetFullPath((Join-Path -Path $moduleRoot -ChildPath 'Resources' -AdditionalChildPath @('mapotf', 'module-call')))
    $pathComparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $usesBundledModuleCall = [string]::Equals(
        [System.IO.Path]::GetFullPath($profileDirs['module-call']), $bundledModuleCall, $pathComparison)
    $usesModuleCall = @($targets | Where-Object { $_.Scope -in @('root', 'module') -or $_.Profiles -contains 'module-call' }).Count -gt 0
    if ($usesBundledModuleCall -and $usesModuleCall) {
        $mapotfVersion = $tool.Version -as [System.Management.Automation.SemanticVersion]
        if ($null -eq $mapotfVersion -or $mapotfVersion -lt [System.Management.Automation.SemanticVersion]'1.0.0') {
            throw [AvmToolException]::new(
                "The bundled module-call profile requires MaPoTF 1.0.0 or later for native check reflection; selected version is '$($tool.Version)'. Update the tool or its repository version override.",
                'AVM1012')
        }
    }

    $before = @{}
    foreach ($f in $beforeFiles) {
        $before[$f.FullName] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }

    # Drift mode must not mutate the caller's working copy. mapotf has no
    # dry-run, so snapshot Terraform and test files up front and roll back in the finally -
    # drift is still computed from the post-transform tree, but the tree is left
    # byte-identical even if mapotf throws part-way through.
    $snapshot = $null
    $legacyIssues = @()
    if ($CheckDrift) {
        Write-AvmLog ("transform: check-drift mode; snapshotting {0} file(s)" -f $beforeFiles.Count) -Level Verbose | Out-Null
        $snapshot = Get-AvmFileSnapshot -Path @(
            Get-AvmTerraformFile -Root $Context.Root -IncludeBackup | ForEach-Object { $_.FullName }
        )
    }

    $inspectionRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('avm-provider-inspection-' + [guid]::NewGuid().ToString('N'))
    try {
        # mapotf reads provider schemas (order_resource_attrs et al.) by shelling
        # out to terraform, which it finds by name on PATH. GitHub-hosted runners
        # no longer ship terraform on PATH, so resolve the pinned terraform the
        # same way as mapotf (managed cache, not a stray PATH binary) and prepend
        # its directory to PATH for the mapotf subprocess. The override propagates
        # to mapotf's terraform grandchild. A missing terraform throws
        # AvmToolException, which the chain surfaces as 'skipped' just like a
        # missing mapotf binary.
        $terraform = Resolve-AvmTool -Name 'terraform' -ModuleRoot $Context.Root -AllowPathFallback:$AllowPathFallback
        Write-AvmLog ("transform: resolved terraform dependency at {0}" -f $terraform.Path) -Level Verbose | Out-Null
        $mapotfEnv = New-AvmToolPathEnvironment `
            -ToolPath $terraform.Path `
            -ToolName 'terraform'
        foreach ($name in @('TF_DATA_DIR', 'TF_CLI_ARGS', 'TF_CLI_ARGS_init', 'TF_CLI_ARGS_get', 'TF_CLI_ARGS_providers')) {
            $mapotfEnv[$name] = $null
        }
        $mapotfEnv.TF_PLUGIN_CACHE_DIR = $null
        $mapotfEnv.MAPOTF_PROVIDER_SCHEMA_CACHE_DIR = Join-Path (Get-AvmFolder -Kind Cache) 'mapotf-provider-schema'
        $mapotfEnv.MAPOTF_MODULE_SOURCE_CACHE_DIR = Join-Path (Get-AvmFolder -Kind Cache) 'mapotf-module-source'
        $null = New-Item `
            -ItemType Directory `
            -Path $mapotfEnv.MAPOTF_PROVIDER_SCHEMA_CACHE_DIR `
            -Force `
            -ErrorAction Stop

        $transformOptions = [pscustomobject]@{
            Root                   = $Context.Root
            ToolPath               = $tool.Path
            TerraformPath          = $terraform.Path
            ProfileDirs            = $profileDirs
            EnvVars                = $mapotfEnv
            InspectionRoot         = $inspectionRoot
            UtilityTelemetryPaths  = @()
            UtilityProviderSources = @{}
            InspectionModuleCache  = [hashtable]::new([StringComparer]::Ordinal)
            TransformTimeoutSec    = 600
        }
        $moduleTargets = @($targets | Where-Object { $_.Scope -in @('root', 'module') })
        $testTargets = @($targets | Where-Object { $_.Scope -eq 'test' })
        $exampleTargets = @($targets | Where-Object { $_.Scope -eq 'example' })
        $unitTestTargets = @($moduleTargets + $testTargets + $exampleTargets)
        Write-AvmLog 'transform: planning utility migration' -Level Info | Out-Null
        $utilityPlans = @(Get-AvmTerraformUtilityMigrationPlan -Targets $unitTestTargets -Options $transformOptions `
                -PreserveSelections:($utilityMigrationMode -ceq 'preserve'))
        Write-AvmLog 'transform: utility migration plan completed' -Level Info | Out-Null
        $transformOptions.UtilityTelemetryPaths = @($utilityPlans | Where-Object Telemetry | ForEach-Object { $_.Target.Path })
        $originalProviderRequirements = @{}
        foreach ($target in $unitTestTargets) { $originalProviderRequirements[$target.Path] = @{} }
        foreach ($scope in $utilityPlans) {
            $contracts = @{}
            foreach ($name in $scope.Before.requirements.Keys) {
                $contracts[$name] = @{
                    source  = [string]$scope.Before.requirements[$name]['source']
                    version = [string]$scope.Before.requirements[$name]['version']
                }
            }
            $originalProviderRequirements[$scope.Target.Path] = $contracts
        }
        $transformOptions | Add-Member -NotePropertyName ProviderContractOriginalRequirements -NotePropertyValue $originalProviderRequirements
        $newLocationTargets = @(
            foreach ($target in $moduleTargets | Where-Object { $_.Profiles -notcontains 'root' }) {
                if ($null -eq (Get-AvmTerraformLocationInspection -Path $target.Path -Options $transformOptions)) {
                    $target
                }
            }
        )
        Write-AvmLog 'transform: collecting unit-test migration snapshots' -Level Info | Out-Null
        $unitSnapshots = @(Get-AvmTerraformUnitTestSnapshot -Root $Context.Root `
                -ModuleTargets $unitTestTargets -Options $transformOptions)
        Write-AvmLog 'transform: unit-test migration snapshots completed' -Level Info | Out-Null
        Invoke-AvmTerraformUtilityMigration -Plans $utilityPlans -Options $transformOptions

        Write-AvmLog 'transform: mapotf root/module batch starting' -Level Info | Out-Null
        Invoke-AvmParallel `
            -InputObject $moduleTargets `
            -FunctionName 'Invoke-AvmMapotfTransformTarget' `
            -Argument $transformOptions `
            -ThrottleLimit $ThrottleLimit
        Write-AvmLog 'transform: mapotf root/module batch completed' -Level Info | Out-Null
        $moduleCallTargets = @($moduleTargets | ForEach-Object {
                $relativePath = [System.IO.Path]::GetRelativePath($Context.Root, $_.Path)
                [pscustomobject]@{
                    Path     = $_.Path
                    Scope    = $_.Scope
                    Depth    = @($relativePath -split '[\\/]').Count
                    Profiles = @('module-call', 'variable-order', 'common')
                }
            })
        if ($moduleCallTargets.Count -gt 0) {
            Write-AvmLog 'transform: module-call depth batches starting' -Level Info | Out-Null
            foreach ($depthGroup in @($moduleCallTargets | Group-Object Depth | Sort-Object { [int]$_.Name } -Descending)) {
                Invoke-AvmParallel `
                    -InputObject @($depthGroup.Group) `
                    -FunctionName 'Invoke-AvmMapotfTransformTarget' `
                    -Argument $transformOptions `
                    -ThrottleLimit $ThrottleLimit
            }
            Write-AvmLog 'transform: module-call depth batches completed' -Level Info | Out-Null
        }
        if ($exampleTargets.Count -gt 0) {
            Write-AvmLog 'transform: example transform batch starting' -Level Info | Out-Null
            Invoke-AvmParallel `
                -InputObject $exampleTargets `
                -FunctionName 'Invoke-AvmMapotfTransformTarget' `
                -Argument $transformOptions `
                -ThrottleLimit $ThrottleLimit
            Write-AvmLog 'transform: example transform batch completed' -Level Info | Out-Null
        }
        if ($testTargets.Count -gt 0) {
            Write-AvmLog 'transform: test depth batches starting' -Level Info | Out-Null
            $testDepthGroups = @($testTargets | Group-Object {
                    @([System.IO.Path]::GetRelativePath($Context.Root, $_.Path) -split '[\\/]').Count
                } | Sort-Object { [int]$_.Name } -Descending)
            foreach ($depthGroup in $testDepthGroups) {
                Invoke-AvmParallel `
                    -InputObject @($depthGroup.Group) `
                    -FunctionName 'Invoke-AvmMapotfTransformTarget' `
                    -Argument $transformOptions `
                    -ThrottleLimit $ThrottleLimit
            }
            Write-AvmLog 'transform: test depth batches completed' -Level Info | Out-Null
        }
        $retainedProviderSources = @{}
        Invoke-AvmTerraformUtilityProviderCleanup -Plans $utilityPlans -ModuleTargets $unitTestTargets -Options $transformOptions `
            -RetainedProviderSources $retainedProviderSources
        Write-AvmLog 'transform: unit-test migration starting' -Level Info | Out-Null
        Invoke-AvmTerraformUnitTestMigration -Root $Context.Root -ModuleTargets $unitTestTargets `
            -Snapshots $unitSnapshots -Options $transformOptions -RetainedProviderSources $retainedProviderSources
        Write-AvmLog 'transform: unit-test migration completed' -Level Info | Out-Null
        $inheritanceTargets = @($targets | ForEach-Object {
                [pscustomobject]@{
                    Path     = $_.Path
                    Scope    = $_.Scope
                    Profiles = @('provider-inheritance')
                }
            })
        Write-AvmLog 'transform: provider-inheritance batch starting' -Level Info | Out-Null
        Invoke-AvmParallel -InputObject $inheritanceTargets -FunctionName 'Invoke-AvmMapotfTransformTarget' `
            -Argument $transformOptions -ThrottleLimit $ThrottleLimit
        Write-AvmLog 'transform: provider-inheritance batch completed' -Level Info | Out-Null
        $contractRequirements = @{}
        $providerBindings = Get-AvmTerraformProviderContractBinding -Targets $unitTestTargets `
            -Snapshots $unitSnapshots -Options $transformOptions -Requirements $contractRequirements
        foreach ($target in $unitTestTargets) {
            if (-not $retainedProviderSources.ContainsKey($target.Path)) { $retainedProviderSources[$target.Path] = @() }
            if (-not $providerBindings.ContainsKey($target.Path)) { $providerBindings[$target.Path] = @() }
        }
        $contractUnused = @{}
        foreach ($target in $unitTestTargets) {
            $unused = [System.Collections.Generic.List[string]]::new()
            if ($contractRequirements.ContainsKey($target.Path) -and $contractRequirements[$target.Path].Count -gt 0) {
                $inspection = Get-AvmProviderContractLintInspection -Path $target.Path -Root $Context.Root `
                    -EnvVars $mapotfEnv -AllowPathFallback:$AllowPathFallback
                foreach ($issue in $inspection.issues) {
                    if ($issue.rule.name -cne 'terraform_unused_required_providers') { continue }
                    foreach ($name in $contractRequirements[$target.Path].Keys) {
                        if ($issue.message -ceq "provider '$name' is declared in required_providers but not used by the module") {
                            $unused.Add($name)
                        }
                    }
                }
            }
            $contractUnused[$target.Path] = $unused.ToArray()
        }
        $transformOptions | Add-Member -NotePropertyMembers @{
            ProviderContractSources  = $retainedProviderSources
            ProviderContractBindings = $providerBindings
            ProviderContractUnused   = $contractUnused
        }
        $contractTargets = @($targets | ForEach-Object {
                [pscustomobject]@{ Path = $_.Path; Scope = $_.Scope; Profiles = @('provider-contract') }
            })
        Write-AvmLog 'transform: provider-contract batch starting' -Level Info | Out-Null
        Invoke-AvmParallel -InputObject $contractTargets -FunctionName 'Invoke-AvmMapotfTransformTarget' `
            -Argument $transformOptions -ThrottleLimit $ThrottleLimit
        Write-AvmLog 'transform: provider-contract batch completed' -Level Info | Out-Null
        if (@($retainedProviderSources.Values | ForEach-Object { $_ }).Count -gt 0) {
            Set-AvmProviderContractLintDirective -ProviderSources $retainedProviderSources -ProviderBindings $providerBindings `
                -Options $transformOptions -OriginalRequirements $originalProviderRequirements -AllowPathFallback:$AllowPathFallback
        }
        Remove-AvmTelemetryTagLintDirective -Targets $moduleTargets
        Remove-AvmTelemetryLocationLintDirective -Targets $moduleTargets -Options $transformOptions
        if ($newLocationTargets.Count -gt 0) {
            Set-AvmRequiredLocationLintDirective -Targets $newLocationTargets -Options $transformOptions
        }
        Write-AvmLog 'transform: mapotf scoped transforms completed' -Level Verbose | Out-Null

        foreach ($target in $targets) {
            try {
                $clean = Invoke-AvmProcess `
                    -FilePath $tool.Path `
                    -ArgumentList @('clean-backup', '--tf-dir', $target.Path) `
                    -WorkingDirectory $target.Path `
                    -EnvVars $mapotfEnv `
                    -TimeoutSec $transformOptions.TransformTimeoutSec `
                    -IgnoreExitCode
            }
            catch {
                $timeout = if ($_.Exception -is [System.TimeoutException]) {
                    $_.Exception
                }
                elseif ($_.Exception.InnerException -is [System.TimeoutException]) {
                    $_.Exception.InnerException
                }
                else {
                    $null
                }
                if ($null -eq $timeout) { throw }
                throw [AvmConfigurationException]::new(
                    "Cannot complete mapotf clean-backup for '$($target.Path)': timed out after $($transformOptions.TransformTimeoutSec) seconds.")
            }
            if ($clean.ExitCode -ne 0) {
                $message = Add-AvmProcessFailureDetail `
                    -Message ('mapotf clean-backup exited with code {0} for {1} target {2}.' -f $clean.ExitCode, $target.Scope, $target.Path) `
                    -StdOut $clean.StdOut `
                    -StdErr $clean.StdErr
                throw [AvmProcessException]::new(
                    $message)
            }
        }
        Write-AvmLog 'transform: mapotf clean-backup completed' -Level Verbose | Out-Null

        $afterFiles = Get-AvmTerraformFile -Root $Context.Root
        $seen = New-Object 'System.Collections.Generic.HashSet[string]'
        $changed = New-Object System.Collections.Generic.List[string]
        foreach ($f in $afterFiles) {
            $null = $seen.Add($f.FullName)
            $rel = [System.IO.Path]::GetRelativePath($Context.Root, $f.FullName)
            $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
            if (-not $before.ContainsKey($f.FullName)) {
                $changed.Add($rel)
            }
            elseif ($before[$f.FullName] -ne $hash) {
                $changed.Add($rel)
            }
        }
        foreach ($key in $before.Keys) {
            if (-not $seen.Contains($key)) {
                $changed.Add([System.IO.Path]::GetRelativePath($Context.Root, $key))
            }
        }
        $legacyIssues = @(Get-AvmRemainingModtmIssue -Root $Context.Root -Targets @($moduleTargets + $exampleTargets + $testTargets))
    }
    finally {
        try {
            if ($null -ne $snapshot) {
                Write-AvmLog 'transform: restoring terraform snapshot after drift check' -Level Verbose | Out-Null
                $current = @(Get-AvmTerraformFile -Root $Context.Root -IncludeBackup | ForEach-Object { $_.FullName })
                Restore-AvmFileSnapshot -Snapshot $snapshot -CurrentPath $current
            }
        }
        finally {
            if (Test-Path -LiteralPath $inspectionRoot) {
                Remove-AvmTerraformInspectionRoot -Path $inspectionRoot -TimeoutSec 60
            }
        }
    }

    $status = 'pass'
    $issues = New-Object System.Collections.Generic.List[object]
    foreach ($legacyIssue in $legacyIssues) {
        $status = 'fail'
        $issues.Add($legacyIssue)
    }
    if ($CheckDrift -and $changed.Count -gt 0) {
        $status = 'fail'
        foreach ($rel in $changed) {
            $issues.Add([pscustomobject][ordered]@{
                    File     = $rel
                    Line     = 0
                    Column   = 0
                    Severity = 'error'
                    Code     = 'avm.tf.mapotf-drift'
                    Message  = ("mapotf transform modified '{0}'; run 'avm pre-commit -Ecosystem terraform' and commit the result." -f $rel)
                })
        }
        Write-AvmLog ("transform: completed; processed={0}; changed={1}; status={2}" -f $beforeFiles.Count, $changed.Count, $status) -Level Verbose | Out-Null
    }

    return [pscustomobject][ordered]@{
        Engine         = 'terraform'
        Tool           = ('{0}/{1}' -f $tool.Name, $tool.Version)
        ToolPath       = $tool.Path
        ToolSource     = $tool.Source
        Status         = $status
        FilesProcessed = $beforeFiles.Count
        Changed        = $changed.ToArray()
        Issues         = $issues.ToArray()
    }
}
