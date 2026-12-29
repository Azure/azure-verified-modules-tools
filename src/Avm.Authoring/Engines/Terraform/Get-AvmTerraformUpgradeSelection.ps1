function Get-AvmTerraformUpgradeInspection {
    <#
    .SYNOPSIS
        Evaluate a MaPoTF expression against a Terraform directory.

    .DESCRIPTION
        Runs 'mapotf debug' with a generated configuration that enumerates
        module and variable blocks, and returns the parsed JSON result. An
        empty result is an empty dictionary.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary], [hashtable])]
    param(
        [Parameter(Mandatory)]
        [string] $MapotfPath,

        [Parameter(Mandatory)]
        [string] $Directory,

        [Parameter(Mandatory)]
        [ValidateSet('data.module.all.result', 'data.variable.all.result')]
        [string] $Expression
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $configDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('avm-upgrade-inspect-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $configDirectory -Force
    try {
        [System.IO.File]::WriteAllText((Join-Path $configDirectory 'inspect.mptf.hcl'),
            "data `"module`" `"all`" {}`ndata `"variable`" `"all`" {}`n", [System.Text.UTF8Encoding]::new($false))
        $result = Invoke-AvmProcess -FilePath $MapotfPath -WorkingDirectory $Directory `
            -ArgumentList @('debug', '--tf-dir', $Directory, '--mptf-dir', $configDirectory, '--eval', $Expression) `
            -Label ('mapotf inspect {0}' -f (Split-Path -Leaf $Directory)) -IgnoreExitCode
        if ($result.ExitCode -ne 0) {
            throw [AvmConfigurationException]::new(
                ("Cannot inspect Terraform configuration in '{0}': mapotf exited {1}. {2}" -f $Directory, $result.ExitCode, ([string]$result.StdErr).Trim()))
        }
        $text = ([string]$result.StdOut).Trim()
        if (-not $text -or $text -ceq 'null') { return @{} }
        try {
            $inspection = ConvertFrom-Json -InputObject $text -AsHashtable -ErrorAction Stop
        }
        catch {
            throw [AvmConfigurationException]::new("Cannot inspect Terraform configuration in '$Directory': invalid MaPoTF JSON. $($_.Exception.Message)")
        }
        if ($inspection -isnot [System.Collections.IDictionary]) {
            throw [AvmConfigurationException]::new("Cannot inspect Terraform configuration in '$Directory': unexpected MaPoTF result.")
        }
        return $inspection
    }
    finally {
        Remove-Item -LiteralPath $configDirectory -Recurse -Force -ErrorAction SilentlyContinue -ProgressAction SilentlyContinue
    }
}

function Get-AvmTerraformModuleCall {
    <#
    .SYNOPSIS
        Return an example's calls to the module under test and its submodules.

    .DESCRIPTION
        Keeps module blocks whose source is the module root ('../..') or one of
        its submodules ('../../modules/<name>'), with the inputs each sets as
        expression text. Meta-arguments are not inputs.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary] $Inspection
    )

    $metaArguments = @('mptf', 'source', 'version', 'providers', 'depends_on', 'count', 'for_each')
    $calls = foreach ($name in @($Inspection.Keys | Sort-Object)) {
        $block = $Inspection[$name]
        if ($block -isnot [System.Collections.IDictionary] -or -not $block.Contains('source')) { continue }
        $source = ([string]$block['source']).Trim('"').Replace('\', '/')
        $kind = $null
        $submodule = $null
        if ($source -cin @('../..', '../../', '../../.')) {
            $kind = 'root'
        }
        elseif ($source -match '^\.\./\.\./modules/(?<name>[^/]+)/?$') {
            $kind = 'submodule'
            $submodule = $Matches['name']
        }
        if (-not $kind) { continue }
        $inputs = [ordered]@{}
        foreach ($key in @($block.Keys | Sort-Object)) {
            if ($metaArguments -ccontains $key) { continue }
            # MaPoTF returns maps and lists of plain values, numbers and booleans as values, and other expressions as text.
            $inputs[$key] = if ($block[$key] -is [string]) { $block[$key] } else { ConvertTo-AvmHclValue -Value $block[$key] }
        }
        $file = $null
        if ($block.Contains('mptf') -and $block['mptf'] -is [System.Collections.IDictionary] -and
            $block['mptf'].Contains('range')) {
            $file = [string]$block['mptf']['range']['file_name']
        }
        [pscustomobject][ordered]@{
            Name      = [string]$name
            Source    = $source
            Kind      = $kind
            Submodule = $submodule
            Inputs    = $inputs
            Iterated  = $block.Contains('for_each') -or $block.Contains('count')
            File      = $file
        }
    }
    return @($calls)
}

function Get-AvmTerraformUpgradeExampleKey {
    <#
    .SYNOPSIS
        List the structural features an example exercises.

    .DESCRIPTION
        A feature is an interface input, a child-collection input (a
        map/list/set of objects) of the module root, or a submodule the
        example calls directly. These are the paths upgrades break.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Call,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $CollectionInput,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Policy
    )

    $keys = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Call) {
        if ($item.Kind -ceq 'submodule') {
            $null = $keys.Add('submodule:' + $item.Submodule)
            continue
        }
        foreach ($inputName in $item.Inputs.Keys) {
            if ($Policy['selection']['excludedInputs'] -ccontains $inputName) { continue }
            if ($Policy['selection']['interfaces'] -ccontains $inputName -or $CollectionInput -ccontains $inputName) {
                $null = $keys.Add('input:' + $inputName)
            }
        }
    }
    return [string[]]@($keys)
}

function Select-AvmTerraformUpgradeExample {
    <#
    .SYNOPSIS
        Choose the fewest release examples that exercise every feature.

    .DESCRIPTION
        Greedy set cover over each candidate's feature keys. Ties prefer the
        defaults scenario, then the name in ordinal order, so the choice is
        stable. When no example exercises a feature, the defaults scenario
        (or the first example) runs alone. A configured list replaces the
        automatic choice; excluded names never run.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Candidate,

        [AllowEmptyCollection()]
        [string[]] $Include = @(),

        [AllowEmptyCollection()]
        [string[]] $Exclude = @()
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $available = @(
        foreach ($item in @($Candidate | Sort-Object -Property Name)) {
            if ($Exclude -cnotcontains $item.Name) { $item }
        }
    )
    if ($Include.Count -gt 0) {
        $known = @($available | ForEach-Object Name)
        foreach ($name in $Include) {
            if ($known -cnotcontains $name) {
                throw [AvmConfigurationException]::new(
                    ("Upgrade test configuration names example '{0}', which the release does not have as a runnable example. Available: {1}." -f $name, ($known -join ', ')))
            }
        }
        return [pscustomobject]@{ Selected = [string[]]@($Include); Mode = 'configured'; Uncovered = [string[]]@() }
    }
    if ($available.Count -eq 0) {
        return [pscustomobject]@{ Selected = [string[]]@(); Mode = 'none'; Uncovered = [string[]]@() }
    }

    $universe = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $available) { foreach ($key in $item.Keys) { $null = $universe.Add($key) } }
    if ($universe.Count -eq 0) {
        $fallback = @($available | Where-Object { $_.Scenario -ceq 'defaults' }) + @($available) | Select-Object -First 1
        return [pscustomobject]@{ Selected = [string[]]@($fallback.Name); Mode = 'fallback'; Uncovered = [string[]]@() }
    }

    $covered = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $selected = [System.Collections.Generic.List[string]]::new()
    while ($covered.Count -lt $universe.Count) {
        $best = $null
        $bestGain = 0
        foreach ($item in $available) {
            if ($selected -ccontains $item.Name) { continue }
            $gain = @($item.Keys | Where-Object { -not $covered.Contains($_) }).Count
            $better = $gain -gt $bestGain -or
            ($gain -eq $bestGain -and $gain -gt 0 -and $item.Scenario -ceq 'defaults' -and $best.Scenario -cne 'defaults')
            if ($better) {
                $best = $item
                $bestGain = $gain
            }
        }
        if ($null -eq $best) { break }
        $selected.Add($best.Name)
        foreach ($key in $best.Keys) { $null = $covered.Add($key) }
    }
    return [pscustomobject]@{
        Selected  = $selected.ToArray()
        Mode      = 'automatic'
        Uncovered = [string[]]@($universe | Where-Object { -not $covered.Contains($_) } | Sort-Object)
    }
}

function Get-AvmTerraformUpgradeSelection {
    <#
    .SYNOPSIS
        Inspect a release tree and choose the examples to upgrade-test.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $ReleaseRoot,

        [Parameter(Mandatory)]
        [string] $MapotfPath,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Policy,

        [Parameter(Mandatory)]
        [pscustomobject] $Configuration
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $variables = Get-AvmTerraformUpgradeInspection -MapotfPath $MapotfPath -Directory $ReleaseRoot -Expression 'data.variable.all.result'
    $collectionInputs = [string[]]@(
        foreach ($name in $variables.Keys) {
            $declaration = $variables[$name]
            if ($declaration -is [System.Collections.IDictionary] -and $declaration.Contains('type') -and
                [string]$declaration['type'] -match $Policy['selection']['collectionTypePattern']) {
                [string]$name
            }
        }
    )

    $examples = foreach ($example in @(Get-AvmTerraformE2eExample -Root $ReleaseRoot | Where-Object { -not $_.Ignored })) {
        $inspection = Get-AvmTerraformUpgradeInspection -MapotfPath $MapotfPath -Directory $example.Path -Expression 'data.module.all.result'
        $calls = @(Get-AvmTerraformModuleCall -Inspection $inspection)
        [pscustomobject][ordered]@{
            Name     = $example.Name
            Path     = $example.Path
            Scenario = if (Test-AvmE2eScenarioName -Name $example.Name -Scenario 'defaults') { 'defaults' } else { 'other' }
            Calls    = $calls
            Keys     = [string[]]@(Get-AvmTerraformUpgradeExampleKey -Call $calls -CollectionInput $collectionInputs -Policy $Policy)
        }
    }
    $examples = @($examples)
    $selection = Select-AvmTerraformUpgradeExample -Candidate $examples -Include $Configuration.Examples -Exclude $Configuration.ExcludeExamples
    return [pscustomobject][ordered]@{
        Examples       = $examples
        Variables      = $variables
        Selected       = $selection.Selected
        Mode           = $selection.Mode
        Uncovered      = $selection.Uncovered
        CollectionKeys = $collectionInputs
    }
}

function Resolve-AvmTerraformUpgradeBaseline {
    <#
    .SYNOPSIS
        Resolve the release tag an upgrade test starts from.

    .DESCRIPTION
        A requested version must exist, locally or on origin. Otherwise the
        highest semantic-version release that does not point at the
        checked-out commit is used, so a release commit never upgrades from
        itself. The clone may not have every release, so origin's are listed
        too, and only the chosen tag is fetched, at depth 1 in a shallow
        clone. Without origin, the clone's own releases are used with a
        warning. -TagPrefix names one module's releases in a monorepo,
        '<module path>/'. Returns $null when the module has never been
        released.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string] $GitPath,

        [string] $Requested,

        [string] $TagPrefix
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $repository = @{ Root = $Root; GitPath = $GitPath }
    if ($Requested) {
        $name = if ($TagPrefix) { $TagPrefix + $Requested.TrimStart('v') } else { $Requested }
    }
    else {
        $tags = @(Get-AvmTerraformUpgradeReleaseTag @repository -TagPrefix $TagPrefix)
        try { $tags += @(Get-AvmTerraformUpgradeReleaseTag @repository -TagPrefix $TagPrefix -Remote) }
        catch [AvmConfigurationException] {
            if ($tags.Count -eq 0) { throw }
            Write-AvmLog ("upgrade: using this clone's release tags, which may be out of date. {0}" -f $_.Exception.Message) -Level Warning
        }
        $head = ([string](Invoke-AvmTerraformUpgradeGit @repository -Argument @('rev-parse', 'HEAD')).StdOut).Trim()
        $latest = $tags | Where-Object { $_.Commit -cne $head } | Sort-Object -Property Version -Descending | Select-Object -First 1
        if ($null -eq $latest) { return $null }
        $name = $latest.Name
    }

    $verify = @('rev-parse', '--verify', '--quiet', "refs/tags/$name^{commit}")
    if ((Invoke-AvmTerraformUpgradeGit @repository -Argument $verify).ExitCode -ne 0) {
        $shallow = ([string](Invoke-AvmTerraformUpgradeGit @repository -Argument @('rev-parse', '--is-shallow-repository')).StdOut).Trim() -ceq 'true'
        $fetch = [string[]]@(@('fetch', '--quiet', '--no-tags') + @(if ($shallow) { '--depth=1' }) + @('origin', "refs/tags/${name}:refs/tags/$name"))
        $null = Invoke-AvmTerraformUpgradeGit @repository -Network -Argument $fetch
        if ((Invoke-AvmTerraformUpgradeGit @repository -Argument $verify).ExitCode -ne 0) {
            throw [AvmConfigurationException]::new("Baseline release tag '$name' does not exist locally or on origin.")
        }
    }
    return $name
}
function Invoke-AvmTerraformUpgradeGit {
    <#
    .SYNOPSIS
        Run a git command in a module repository, returning the process result.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $GitPath,
        [Parameter(Mandatory)] [string[]] $Argument,
        [switch] $Network
    )

    return Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $Root -ArgumentList $Argument -IgnoreExitCode `
        -Label ('git {0}' -f $Argument[0]) -RetryNetworkFailure:$Network
}

function Get-AvmTerraformUpgradeReleaseTag {
    <#
    .SYNOPSIS
        List semantic-version release tags with the commits they point at.

    .DESCRIPTION
        Reads the clone's tags, or origin's with -Remote. -TagPrefix selects
        one module's releases in a monorepo.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $GitPath,
        [string] $TagPrefix,
        [switch] $Remote
    )

    $argument = if ($Remote) { @('ls-remote', '--tags', 'origin', "refs/tags/$TagPrefix*") }
    else { @('for-each-ref', '--format=%(objectname) %(refname)%0a%(*objectname) %(refname)^{}', "refs/tags/$TagPrefix".TrimEnd('/')) }
    $output = Invoke-AvmTerraformUpgradeGit -Root $Root -GitPath $GitPath -Argument $argument -Network:$Remote
    if ($output.ExitCode -ne 0) {
        throw [AvmConfigurationException]::new("Cannot list release tags in '$Root': $(([string]$output.StdErr).Trim())")
    }
    $pattern = '^(?<commit>[0-9a-f]+)\s+refs/tags/(?<name>{0}v?(?<version>(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)))(?<peeled>\^\{{\}})?$' -f [regex]::Escape($TagPrefix)
    $tags = [ordered]@{}
    foreach ($line in ([string]$output.StdOut -split "`r?`n")) {
        if ($line -cnotmatch $pattern) { continue }
        # An annotated tag is listed twice; the peeled line names the commit it points at.
        if ($tags.Contains($Matches['name']) -and -not $Matches['peeled']) { continue }
        $tags[$Matches['name']] = [pscustomobject]@{ Name = $Matches['name']; Version = [version]$Matches['version']; Commit = $Matches['commit'] }
    }
    return $tags.Values
}
function Export-AvmTerraformUpgradeTree {
    <#
    .SYNOPSIS
        Write the files of a git revision into an empty directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string] $GitPath,

        [Parameter(Mandatory)]
        [string] $Revision,

        [Parameter(Mandatory)]
        [string] $Destination
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $null = New-Item -ItemType Directory -Path $Destination -Force
    $archive = Join-Path ([System.IO.Path]::GetTempPath()) ('avm-upgrade-' + [guid]::NewGuid().ToString('N') + '.tar')
    try {
        $null = Invoke-AvmProcess -FilePath $GitPath -WorkingDirectory $Root `
            -ArgumentList @('archive', '--format=tar', "--output=$archive", $Revision) -Label "git archive $Revision"
        [System.Formats.Tar.TarFile]::ExtractToDirectory($archive, $Destination, $true)
    }
    finally {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
    }
}

function Copy-AvmTerraformUpgradeTree {
    <#
    .SYNOPSIS
        Copy a module tree, leaving out git metadata, Terraform working data and
        the named paths.

    .DESCRIPTION
        The whole tree is listed before anything is copied, so a destination
        inside the source never copies itself.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Source,

        [Parameter(Mandatory)]
        [string] $Destination,

        [AllowEmptyCollection()]
        [string[]] $ExcludePath = @()
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $items = @(Get-AvmTerraformUpgradeTreeItem -Directory $Source -ExcludePath $ExcludePath)
    $null = New-Item -ItemType Directory -Path $Destination -Force
    foreach ($item in $items) {
        $target = Join-Path $Destination ([System.IO.Path]::GetRelativePath($Source, $item.FullName))
        if ($item.PSIsContainer) { $null = New-Item -ItemType Directory -Path $target -Force }
        else { Copy-Item -LiteralPath $item.FullName -Destination $target -Force }
    }
}

function Get-AvmTerraformUpgradeTreeItem {
    <#
    .SYNOPSIS
        List a directory tree, parents first, without the named paths, git
        metadata or Terraform working data.
    #>
    [CmdletBinding()]
    [OutputType([System.IO.FileSystemInfo])]
    param(
        [Parameter(Mandatory)]
        [string] $Directory,

        [AllowEmptyCollection()]
        [string[]] $ExcludePath = @()
    )

    foreach ($item in Get-ChildItem -LiteralPath $Directory -Force) {
        if ($ExcludePath -contains $item.FullName -or (Test-AvmTerraformUpgradeCopySkip -Item $item)) { continue }
        $item
        if ($item.PSIsContainer) { Get-AvmTerraformUpgradeTreeItem -Directory $item.FullName -ExcludePath $ExcludePath }
    }
}

function Test-AvmTerraformUpgradeCopySkip {
    <#
    .SYNOPSIS
        Test whether a file or directory is git metadata or Terraform working data.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [System.IO.FileSystemInfo] $Item
    )

    return $Item.Name -cin @('.git', '.terraform', '.terraform.lock.hcl') -or $Item.Name -like '*.tfstate' -or
    $Item.Name -like '*.tfstate.*' -or $Item.Name -like '*.tfplan'
}
