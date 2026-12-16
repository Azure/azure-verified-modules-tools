function Get-AvmTerraformUtilityInspection {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [object] $Options,
        [ValidateSet('root', 'module', 'example', 'test')] [string] $Scope = 'module',
        [switch] $PreserveSelections
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $expression = '{ calls = data.module.utility.result, variables = data.variable.utility.result, migration = { ' +
    'review = local.utility_review_calls, calls = { for name, call in local.utility_selected_calls : name => {} } } }'
    try {
        $result = Invoke-AvmProcess -FilePath $Options.ToolPath -ArgumentList @(
            'debug', '--tf-dir', $Path, '--mptf-dir', $Options.ProfileDirs['utility-module'],
            '--mptf-var', ('target_scope="{0}"' -f $Scope),
            '--mptf-var', ('preserve_selections={0}' -f $PreserveSelections.ToString().ToLowerInvariant()),
            '--eval', $expression
        ) -WorkingDirectory $Path -EnvVars $Options.EnvVars -TimeoutSec 180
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
        Write-AvmLog "transform: utility-module inspection timed out for '$Path'; skipping utility migration for this path." -Level Warning | Out-Null
        return @{
            calls     = @{}
            variables = @{}
            migration = @{ review = @{}; calls = @{} }
        }
    }
    try {
        $inspection = ConvertFrom-Json -InputObject $result.StdOut -AsHashtable -ErrorAction Stop
    }
    catch {
        throw [AvmConfigurationException]::new("Cannot inspect utility module calls in '$Path': invalid native JSON. $($_.Exception.Message)")
    }
    foreach ($key in @('calls', 'variables')) {
        if ($inspection -isnot [System.Collections.IDictionary] -or
            $inspection[$key] -isnot [System.Collections.IDictionary]) {
            throw [AvmConfigurationException]::new("Cannot inspect utility module calls in '$Path': update the utility-module profile to expose '$key'.")
        }
    }
    foreach ($name in $inspection.calls.get_Keys()) {
        $call = $inspection.calls[$name]
        if ($call -isnot [System.Collections.IDictionary] -or $call['source'] -isnot [string] -or
            $call['mptf'] -isnot [System.Collections.IDictionary] -or
            $call.mptf['block_address'] -cne "module.$name") {
            throw [AvmConfigurationException]::new("Cannot inspect utility module call '$name' in '$Path': missing native source metadata.")
        }
    }
    if ($inspection['migration'] -isnot [System.Collections.IDictionary] -or
        $inspection.migration['review'] -isnot [System.Collections.IDictionary] -or
        $inspection.migration['calls'] -isnot [System.Collections.IDictionary]) {
        throw [AvmConfigurationException]::new("Cannot inspect utility module calls in '$Path': update the utility-module profile to expose native migration decisions.")
    }
    return $inspection
}

function Get-AvmTerraformUtilityMigrationPlan {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)] [object[]] $Targets,
        [Parameter(Mandatory)] [object] $Options,
        [switch] $PreserveSelections
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $scopes = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($target in $Targets) {
        $inspection = Get-AvmTerraformUtilityInspection -Path $target.Path -Options $Options -Scope $target.Scope `
            -PreserveSelections:$PreserveSelections
        if ($inspection.migration.review.get_Count() -gt 0) {
            $names = @($inspection.migration.review.get_Keys() | Sort-Object) -join "', '"
            throw [AvmConfigurationException]::new(
                "Utility module '$names' in '$($target.Path)' requires review: use a literal exact version pin before automatic migration; ranges, missing versions and expressions are not rewritten.")
        }
        $calls = @{}
        foreach ($name in $inspection.migration.calls.get_Keys()) {
            $migrationCall = $inspection.migration.calls[$name]
            if ($migrationCall -isnot [System.Collections.IDictionary]) {
                throw [AvmConfigurationException]::new(
                    "Cannot inspect utility module call '$name' in '$($target.Path)': missing native migration metadata.")
            }
            $calls[$name] = [pscustomobject]@{}
        }
        $scopes[$target.Path] = [pscustomobject]@{
            Target       = $target
            Before       = $inspection
            Calls        = $calls
            Dependencies = @{}
            Affected     = $calls.get_Count() -gt 0
        }
    }
    foreach ($scope in $scopes.Values) {
        foreach ($name in $scope.Before.calls.get_Keys()) {
            $source = $scope.Before.calls[$name].source
            if ($source.StartsWith('./', [System.StringComparison]::Ordinal) -or
                $source.StartsWith('../', [System.StringComparison]::Ordinal)) {
                $path = [System.IO.Path]::TrimEndingDirectorySeparator(
                    [System.IO.Path]::GetFullPath($source, $scope.Target.Path))
                if ($scopes.ContainsKey($path)) { $scope.Dependencies[$name] = $path }
            }
        }
    }
    do {
        $changed = $false
        foreach ($scope in $scopes.Values) {
            foreach ($path in $scope.Dependencies.get_Values()) {
                if ($scopes[$path].Affected -and -not $scope.Affected) {
                    $scope.Affected = $true
                    $changed = $true
                }
            }
        }
    } while ($changed)

    $ordered = [System.Collections.Generic.List[object]]::new()
    $visiting = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $visited = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $visit = {
        param([string] $Path)
        if ($visited.Contains($Path)) { return }
        if (-not $visiting.Add($Path)) {
            throw [AvmConfigurationException]::new("Cannot migrate utility modules in '$Path': cyclic local module calls require review.")
        }
        foreach ($dependency in @($scopes[$Path].Dependencies.get_Values() | Sort-Object)) { & $visit $dependency }
        $null = $visiting.Remove($Path)
        $null = $visited.Add($Path)
        $ordered.Add($scopes[$Path])
    }
    foreach ($target in $Targets) {
        if ($scopes[$target.Path].Affected) { & $visit $target.Path }
    }
    do {
        $previousCount = $visited.Count
        foreach ($target in $Targets) {
            if (-not $visited.Contains($target.Path) -and
                @($scopes[$target.Path].Dependencies.get_Values() | Where-Object { $visited.Contains($_) }).Count -gt 0) {
                & $visit $target.Path
            }
        }
    } while ($visited.Count -gt $previousCount)
    foreach ($scope in $ordered) {
        foreach ($file in Get-ChildItem -LiteralPath $scope.Target.Path -File -Filter '*.tf.json') {
            Assert-AvmTerraformLocalsOnlyJson -Path $file.FullName `
                -ReviewMessage 'Utility module migration requires review of JSON configuration'
        }
    }
    return $ordered.ToArray()
}

function Invoke-AvmTerraformUtilityNativeMigration {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('root', 'module', 'example', 'test')] [string] $Scope,
        [Parameter(Mandatory)] [object] $Options,
        [bool] $ApplyUtilityMigration = $true
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $variables = [ordered]@{
        apply_utility_migration = [bool]$ApplyUtilityMigration
    }
    $arguments = @(
        'transform', '--tf-dir', $Path, '--mptf-dir', $Options.ProfileDirs['utility-module'],
        '--mptf-var', ('target_scope="{0}"' -f $Scope)
    )
    foreach ($entry in $variables.GetEnumerator()) {
        $json = (ConvertTo-Json -InputObject $entry.Value -Depth 10 -Compress).Replace('${', '$${').Replace('%{', '%%{')
        $arguments += @('--mptf-var', "$($entry.Key)=$json")
    }
    if ($PSCmdlet.ShouldProcess($Path, 'apply native utility source, version, and input migration')) {
        $null = Invoke-AvmProcess -FilePath $Options.ToolPath -ArgumentList $arguments `
            -WorkingDirectory $Path -EnvVars $Options.EnvVars
    }
}
function Invoke-AvmTerraformUtilityMigration {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Plans,
        [Parameter(Mandatory)] [object] $Options
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    foreach ($scope in $Plans | Where-Object Affected) {
        if (-not $PSCmdlet.ShouldProcess($scope.Target.Path, 'migrate utility module sources, versions, and locations')) {
            continue
        }
        Invoke-AvmTerraformUtilityNativeMigration -Path $scope.Target.Path -Scope $scope.Target.Scope -Options $Options `
            -ApplyUtilityMigration:($scope.Calls.get_Count() -gt 0)
    }
}
