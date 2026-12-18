function Get-AvmBicepModuleIdentityName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string] $ModulePath)

    return Get-AvmTestIdentityName -ModulePath $ModulePath
}

function ConvertTo-AvmBicepModuleGroupPath {
    param([Parameter(Mandatory)] [string] $Path, [switch] $ToSource)

    if ($ToSource) {
        if (-not $Path.StartsWith('bp/', [StringComparison]::Ordinal)) {
            throw [ArgumentException]::new("Invalid Bicep module selector '$Path'; use bp/ for configuration.")
        }
        return 'avm/' + $Path.Substring(3)
    }
    Assert-AvmBicepModulePath -Path $Path
    return 'bp/' + $Path.Substring(4)
}

function Get-AvmBicepModulePath {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] [string] $BicepRoot)

    $paths = Get-AvmMonorepoModuleMetadataPath -RepositoryRoot $BicepRoot -ModuleRoot avm
    foreach ($path in $paths) { Assert-AvmBicepModulePath -Path $path }
    return ,$paths
}

function Get-AvmMonorepoModuleMetadataPath {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [ValidateSet('avm', 'tf', IgnoreCase = $false)] [string] $ModuleRoot
    )

    $root = Get-Item -LiteralPath $RepositoryRoot -ErrorAction Stop
    if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw [System.IO.InvalidDataException]::new('Module discovery requires a real source directory, not a link.')
    }
    $moduleDirectory = Get-Item -LiteralPath (Join-Path $root.FullName $ModuleRoot) -ErrorAction Stop
    if (-not $moduleDirectory.PSIsContainer -or ($moduleDirectory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw [System.IO.InvalidDataException]::new('The module inventory must not be a directory link.')
    }
    $paths = [System.Collections.Generic.List[string]]::new()
    $kinds = if ($ModuleRoot -ceq 'avm') { @('res', 'ptn', 'utl') } else {
        @(Get-ChildItem -LiteralPath $moduleDirectory.FullName -Directory -Force -ErrorAction Stop |
            Where-Object Name -CIn @('res', 'ptn', 'utl') | ForEach-Object Name)
    }
    foreach ($kind in $kinds) {
        $kindPath = Join-Path $moduleDirectory.FullName $kind
        $kindDirectory = Get-Item -LiteralPath $kindPath -ErrorAction Stop
        if (-not $kindDirectory.PSIsContainer -or ($kindDirectory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw [System.IO.InvalidDataException]::new('The module source inventory is incomplete or contains directory links.')
        }
        $directories = @(Get-ChildItem -LiteralPath $kindPath -Directory -Force -ErrorAction Stop)
        if ($ModuleRoot -ceq 'avm' -or $kind -ceq 'res') {
            $directories = @(foreach ($namespace in $directories) {
                if ($namespace.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw [System.IO.InvalidDataException]::new('Module namespaces must not be directory links.')
                }
                Get-ChildItem -LiteralPath $namespace.FullName -Directory -Force -ErrorAction Stop
            })
        }
        foreach ($module in $directories) {
            if ($module.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Module directories must not be links.')
            }
            $metadata = Join-Path $module.FullName 'metadata.json'
            if (-not (Test-Path -LiteralPath $metadata -PathType Leaf)) { continue }
            if ((Get-Item -LiteralPath $metadata -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw [System.IO.InvalidDataException]::new('Module metadata must not be links.')
            }
            $path = [IO.Path]::GetRelativePath($root.FullName, $module.FullName).Replace('\', '/')
            $paths.Add($path)
        }
    }
    if ($paths.Count -eq 0) {
        throw [System.IO.InvalidDataException]::new('Identity discovery returned no source-backed root modules.')
    }
    return ,([string[]]@($paths | Sort-Object -CaseSensitive))
}

function Assert-AvmBicepSourceInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $BicepRoot,
        [Parameter(Mandatory)] [string[]] $MainModulePaths,
        [ValidateSet('Azure/bicep-registry-modules', 'Azure/avm', IgnoreCase = $false)]
        [string] $Repository = 'Azure/bicep-registry-modules'
    )

    $root = (Get-Item -LiteralPath $BicepRoot -ErrorAction Stop).FullName
    $gitRoot = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', '--show-toplevel') -ReadOnly
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if (-not [string]::Equals([IO.Path]::GetFullPath($gitRoot), [IO.Path]::GetFullPath($root), $comparison)) {
        throw [System.InvalidOperationException]::new('Bicep source inventory must be the root of its own Git checkout.')
    }
    $head = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('rev-parse', 'HEAD') -ReadOnly
    $branchMatches = if ($Repository -ceq 'Azure/avm') {
        $branch = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/branches/main"
        $branch.name -ceq 'main' -and $branch.protected -ceq $true -and $branch.commit.sha -ceq $head
    }
    else {
        $branch = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/git/ref/heads/main"
        $branch.ref -ceq 'refs/heads/main' -and $branch.object.type -ceq 'commit' -and $branch.object.sha -ceq $head
    }
    if ($head -cnotmatch '^[0-9a-f]{40}$' -or -not $branchMatches) {
        throw [System.InvalidOperationException]::new('Monorepo source inventory must match the current trusted main commit.')
    }

    $moduleRoot = if ($Repository -ceq 'Azure/avm') { 'tf' } else { 'avm' }
    $pathPattern = if ($moduleRoot -ceq 'tf') { 'tf/(?:res/[^/]+/[^/]+|(?:ptn|utl)/[^/]+)' } else { 'avm/(?:res|ptn|utl)/[^/]+/[^/]+' }
    $tree = Invoke-RepositoryGit -WorkingDirectory $root -Arguments @('ls-tree', '-r', $head, '--', $moduleRoot) -ReadOnly
    $tracked = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($file in ($tree -split '\r?\n')) {
        $match = [regex]::Match($file, "\A100(?:644|755) blob [0-9a-f]{40}\t($pathPattern)/metadata\.json\z")
        if ($match.Success) {
            $path = $match.Groups[1].Value
            $null = Get-AvmTestIdentityName -ModulePath $path
            if (-not $tracked.Add($path)) {
                throw [System.InvalidOperationException]::new('Bicep Git inventory contains duplicate module paths.')
            }
        }
    }
    $discovered = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in (Get-AvmMonorepoModuleMetadataPath -RepositoryRoot $root -ModuleRoot $moduleRoot)) { $null = $discovered.Add($path) }
    if ($tracked.Count -eq 0 -or -not $tracked.SetEquals($discovered) -or
        -not $tracked.SetEquals([string[]]$MainModulePaths)) {
        throw [System.InvalidOperationException]::new('Bicep source inventory does not match the complete trusted Git tree.')
    }
}

function Get-AvmBicepOpenPullRequestModuleNumbers {
    param(
        [Parameter(Mandatory)] [string[]] $MainModulePaths,
        [Parameter(Mandatory)] [string] $RepositoryId,
        [string] $Repository = 'Azure/bicep-registry-modules'
    )

    Get-AvmOpenPullRequestModuleNumbers -Repository $Repository `
        -RepositoryId $RepositoryId -MainModulePaths $MainModulePaths
}

function Get-AvmOpenPullRequestModuleNumbers {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [ValidateSet('Azure/bicep-registry-modules', 'Azure/avm', IgnoreCase = $false)] [string] $Repository,
        [Parameter(Mandatory)] [string[]] $MainModulePaths,
        [Parameter(Mandatory)] [ValidatePattern('^[1-9][0-9]*$')] [string] $RepositoryId
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    $segment = '[a-z0-9]+(?:-[a-z0-9]+)*'
    $pattern = if ($Repository -ceq 'Azure/avm') {
        "\A(tf/(?:res/$segment/$segment|(?:ptn|utl)/$segment))/metadata\.json\z"
    }
    else { "\A(avm/(?:res|ptn|utl)/$segment/$segment)/metadata\.json\z" }
    $mainModules = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in $MainModulePaths) { $null = $mainModules.Add($path) }

    $result = [ordered]@{}
    $seenPullRequests = [System.Collections.Generic.HashSet[int]]::new()
    $page = 1
    do {
        $pullRequests = @(Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/pulls?state=open&per_page=100&page=$page")
        if ($pullRequests.Count -gt 100) {
            throw [System.IO.InvalidDataException]::new('GitHub returned an oversized open pull-request page.')
        }
        foreach ($pullRequest in $pullRequests) {
            if ($pullRequest -isnot [pscustomobject] -or
                ($pullRequest.number -isnot [int] -and $pullRequest.number -isnot [long]) -or
                $pullRequest.number -lt 1 -or -not $seenPullRequests.Add([int]$pullRequest.number) -or
                $pullRequest.state -cne 'open' -or
                $pullRequest.base -isnot [pscustomobject] -or
                $pullRequest.base.repo -isnot [pscustomobject] -or
                $pullRequest.head -isnot [pscustomobject] -or
                $pullRequest.base.repo.full_name -cne $Repository -or
                [string]$pullRequest.base.repo.id -cne $RepositoryId) {
                throw [System.IO.InvalidDataException]::new("GitHub returned an invalid or duplicate pull request for '$Repository'.")
            }

            $headRepository = $pullRequest.head.repo
            if ($null -eq $headRepository -or
                $headRepository -isnot [pscustomobject] -or
                $headRepository.full_name -cne $Repository -or
                [string]$headRepository.id -cne $RepositoryId -or
                $headRepository.fork -ne $false) {
                continue
            }
            if ($pullRequest.head.sha -isnot [string] -or
                $pullRequest.head.sha -cnotmatch '^[0-9a-f]{40}$' -or
                $pullRequest.head.ref -isnot [string] -or
                [string]::IsNullOrWhiteSpace($pullRequest.head.ref) -or
                $pullRequest.base.sha -isnot [string] -or
                $pullRequest.base.sha -cnotmatch '^[0-9a-f]{40}$') {
                throw [System.IO.InvalidDataException]::new("GitHub returned incomplete pull-request metadata for '$Repository'.")
            }

            $detailEndpoint = "repos/$Repository/pulls/$($pullRequest.number)"
            $detailsBefore = Invoke-RepositoryGitHubApi -Endpoint $detailEndpoint
            $files = [System.Collections.Generic.List[object]]::new()
            $seenFiles = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $filePage = 1
            do {
                $batch = @(Invoke-RepositoryGitHubApi -Endpoint "$detailEndpoint/files?per_page=100&page=$filePage")
                if ($batch.Count -gt 100) {
                    throw [System.IO.InvalidDataException]::new('GitHub returned an oversized pull-request file page.')
                }
                foreach ($file in $batch) {
                    if ($file -isnot [pscustomobject] -or
                        $file.filename -isnot [string] -or
                        $file.status -isnot [string] -or
                        -not $seenFiles.Add($file.filename)) {
                        throw [System.IO.InvalidDataException]::new('GitHub returned a malformed or duplicate pull-request file.')
                    }
                    $files.Add($file)
                }
                $filePage++
            } while ($batch.Count -eq 100)

            $detailsAfter = Invoke-RepositoryGitHubApi -Endpoint $detailEndpoint
            foreach ($details in @($detailsBefore, $detailsAfter)) {
                if ($details -isnot [pscustomobject] -or
                    $details.number -ne $pullRequest.number -or $details.state -cne 'open' -or
                    $details.head -isnot [pscustomobject] -or
                    $details.base -isnot [pscustomobject] -or
                    $details.head.repo -isnot [pscustomobject] -or
                    $details.base.repo -isnot [pscustomobject] -or
                    [string]$details.head.repo.id -cne $RepositoryId -or
                    $details.head.repo.fork -ne $false -or
                    [string]$details.base.repo.id -cne $RepositoryId -or
                    $details.head.sha -cne $pullRequest.head.sha -or
                    $details.head.ref -cne $pullRequest.head.ref -or
                    $details.base.sha -cne $pullRequest.base.sha -or
                    ($details.changed_files -isnot [int] -and $details.changed_files -isnot [long]) -or
                    $details.changed_files -lt 0 -or $details.changed_files -ne $files.Count) {
                    throw [System.IO.InvalidDataException]::new('GitHub returned incomplete pull-request file list or changed pull-request metadata.')
                }
            }
            $headTree = $null
            foreach ($file in $files) {
                $match = [regex]::Match($file.filename, $pattern)
                if ($file.status -cne 'added' -or -not $match.Success) { continue }
                $modulePath = $match.Groups[1].Value
                if ($mainModules.Contains($modulePath)) { continue }
                if ($null -eq $headTree) {
                    $response = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/git/trees/$($pullRequest.head.sha)?recursive=1"
                    if ($response.truncated -ne $false -or $response.tree -isnot [System.Collections.IList]) {
                        throw [System.IO.InvalidDataException]::new('GitHub returned an incomplete pull-request head tree.')
                    }
                    $headTree = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                    foreach ($entry in $response.tree) {
                        if ($entry.type -ceq 'blob' -and $entry.mode -cin @('100644', '100755')) {
                            $null = $headTree.Add($entry.path)
                        }
                    }
                }
                if (-not $headTree.Contains($file.filename)) { continue }
                if (-not $result.Contains($modulePath)) { $result[$modulePath] = [System.Collections.Generic.List[string]]::new() }
                $result[$modulePath].Add([string]$pullRequest.number)
            }
        }
        $page++
    } while ($pullRequests.Count -eq 100)

    foreach ($path in @($result.Keys)) {
        $result[$path] = @($result[$path] | Sort-Object { [int]$_ } -Unique)
    }
    return $result
}

function Resolve-AvmBicepModuleSettings {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ModulePaths,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Configuration
    )

    if ($ModulePaths.Count -eq 0 -or
        $Configuration['repositoryGroups'] -isnot [System.Collections.IList] -or $Configuration['repositoryGroups'].Count -eq 0) {
        throw [System.ArgumentException]::new('Bicep configuration requires repositoryGroups and a nonempty module inventory.')
    }
    $groups = @($Configuration['repositoryGroups'])
    foreach ($entry in $groups) {
        $group = ConvertTo-AvmSettingDictionary -Value $entry
        if (-not $group.Contains('modules') -and $group.Contains('repositories')) { continue }
        if ((-not $group.Contains('repositories') -or $group['repositories'].Count -eq 0) -and
            @($group.Keys | Where-Object { $_ -cnotin @('name', 'order', 'repositories', 'modules', 'entraGroups', 'testTenant', 'existingIdentity', 'azureLocalEnvironment') }).Count -gt 0) {
            throw [System.ArgumentException]::new('Bicep module groups contain unsupported settings.')
        }
        if ($group.Contains('existingIdentity')) {
            $null = ConvertTo-AvmExistingIdentitySetting -Value $group['existingIdentity']
        }
        foreach ($selector in @($group['modules'])) {
            if ($selector -cin @('bp/*', 'tf/*')) { continue }
            if ($selector -cmatch '^tf/(?:res/[a-z0-9]+(?:-[a-z0-9]+)*/[a-z0-9]+(?:-[a-z0-9]+)*|(?:ptn|utl)/[a-z0-9]+(?:-[a-z0-9]+)*)$') { continue }
            Assert-AvmBicepModulePath -Path (ConvertTo-AvmBicepModuleGroupPath -Path $selector -ToSource)
        }
    }
    $result = [ordered]@{}
    $identityNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($ModulePaths | Sort-Object -CaseSensitive)) {
        if ($result.Contains($path) -or -not $identityNames.Add((Get-AvmTestIdentityName -ModulePath $path))) {
            throw [System.ArgumentException]::new('Monorepo module paths and generated identity names must be unique.')
        }
        $selectorPath = if ($path.StartsWith('tf/', [StringComparison]::Ordinal)) { $path } else {
            ConvertTo-AvmBicepModuleGroupPath -Path $path
        }
        if ((Resolve-AvmGroupTestTenant -Groups $groups -SelectorProperty 'modules' -Item $selectorPath) -cne 'bami') {
            throw [System.ArgumentException]::new('Every monorepo module identity must select the BAMI test tenant.')
        }
        $azureLocal = Resolve-AvmGroupAzureLocalEnvironment -Groups $groups -SelectorProperty modules -Item $selectorPath
        if ($path -clike 'tf/*' -and $null -ne $azureLocal) {
            throw [ArgumentException]::new("Terraform monorepo identities do not yet support azureLocalEnvironment for '$path'.")
        }
        $result[$path] = Resolve-AvmGroupEntraGroups -Groups $groups -SelectorProperty 'modules' -Item $selectorPath
    }
    return $result
}

function Resolve-AvmBicepModuleExistingIdentities {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ModulePaths,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Configuration
    )

    $groups = @($Configuration['repositoryGroups'])
    $result = [ordered]@{}
    foreach ($path in @($ModulePaths | Sort-Object -CaseSensitive)) {
        $terraform = $path.StartsWith('tf/', [StringComparison]::Ordinal)
        $selectorPath = if ($terraform) { $path } else { ConvertTo-AvmBicepModuleGroupPath -Path $path }
        $identity = Resolve-AvmGroupExistingIdentity -Groups $groups -SelectorProperty modules -Item $selectorPath
        if ($null -ne $identity) {
            if ($terraform) {
                throw [ArgumentException]::new('Terraform monorepo identities must be dedicated to their paths; existingIdentity is not supported.')
            }
            $result[$path] = $identity
        }
    }
    return $result
}

function Resolve-AvmBicepSubscriptionVendingBillingScopes {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Configuration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Values
    )

    $selector = 'avm/ptn/lz/sub-vending'
    $null = Resolve-AvmBicepModuleSettings -ModulePaths @($selector) -Configuration $Configuration
    $identities = Resolve-AvmBicepModuleExistingIdentities -ModulePaths @($selector) -Configuration $Configuration
    $result = [ordered]@{}
    if ($identities.Contains($selector)) {
        $identity = Resolve-AvmSubscriptionVendingIdentity -ExistingIdentity $identities[$selector] -Values $Values
        $result[$selector] = $identity['billing_scope']
    }
    return $result
}

function Resolve-AvmBicepExistingIdentityClientIds {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Configuration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Values
    )

    $paths = @(
        foreach ($entry in $Configuration['repositoryGroups']) {
            $group = ConvertTo-AvmSettingDictionary -Value $entry
            if ($group.Contains('existingIdentity') -and $group.Contains('modules')) {
                foreach ($path in $group['modules']) {
                    if (-not $path.StartsWith('bp/', [StringComparison]::Ordinal)) { continue }
                    $sourcePath = ConvertTo-AvmBicepModuleGroupPath -Path $path -ToSource
                    Assert-AvmBicepModulePath -Path $sourcePath
                    $sourcePath
                }
            }
        }
    )
    $identities = Resolve-AvmBicepModuleExistingIdentities -ModulePaths $paths -Configuration $Configuration
    $result = [ordered]@{}
    foreach ($path in $identities.Keys) {
        $result[$path] = (Resolve-AvmSubscriptionVendingIdentity -ExistingIdentity $identities[$path] -Values $Values)['client_id']
    }
    return $result
}

function ConvertTo-AvmBicepModuleBillingScopeJson {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IDictionary] $BillingScopes
    )

    $selector = 'avm/ptn/lz/sub-vending'
    if ($BillingScopes.Count -gt 1 -or
        ($BillingScopes.Count -eq 1 -and -not $BillingScopes.Contains($selector))) {
        throw [System.ArgumentException]::new('Only the canonical subscription-vending root may receive a Bicep Registry billing scope.')
    }
    $result = [ordered]@{}
    if ($BillingScopes.Contains($selector)) {
        $scope = $BillingScopes[$selector]
        if ($scope -isnot [string] -or
            $scope -cnotmatch '^/providers/Microsoft\.Billing/billingAccounts/[A-Za-z0-9:_-]+/billingProfiles/[A-Za-z0-9_-]+/invoiceSections/[A-Za-z0-9_-]+$') {
            throw [System.ArgumentException]::new('The Bicep Registry billing scope must be an invoice-section resource ID.')
        }
        $result[$selector] = $scope
    }
    return ConvertTo-Json -InputObject $result -Compress -Depth 3
}

function Resolve-AvmBicepSubscriptionCleanupManagementGroups {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Configuration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Values
    )

    $selector = 'avm/ptn/lz/sub-vending'
    $identities = Resolve-AvmBicepModuleExistingIdentities -ModulePaths @($selector) -Configuration $Configuration
    $result = [ordered]@{}
    if ($identities.Contains($selector)) {
        $identity = Resolve-AvmSubscriptionVendingIdentity -ExistingIdentity $identities[$selector] -Values $Values
        $result[$selector] = $identity['management_group_id']
    }
    return $result
}

function ConvertTo-AvmBicepModuleSubscriptionCleanupManagementGroupJson {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IDictionary] $ManagementGroups
    )

    $selector = 'avm/ptn/lz/sub-vending'
    if ($ManagementGroups.Count -gt 1 -or
        ($ManagementGroups.Count -eq 1 -and -not $ManagementGroups.Contains($selector)) -or
        ($ManagementGroups.Contains($selector) -and (
            $ManagementGroups[$selector] -isnot [string] -or
            $ManagementGroups[$selector] -cnotmatch '^[A-Za-z0-9_().-]{1,90}$' -or
            $ManagementGroups[$selector] -in @('.', '..') -or $ManagementGroups[$selector].EndsWith('.')))) {
        throw [System.ArgumentException]::new('Only the canonical subscription-vending root may receive a valid Bicep Registry cleanup management group.')
    }
    return ConvertTo-Json -InputObject $ManagementGroups -Compress -Depth 3
}

function ConvertTo-AvmBicepIdentityMapping {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Identities,
        [Parameter(Mandatory)] [string[]] $ModulePaths,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings,
        [AllowEmptyCollection()] [System.Collections.IDictionary] $ExistingIdentities = @{},
        [switch] $Legacy
    )

    $settings = Get-AvmBamiSettings -Values $Settings
    if ($Identities.Count -ne $ModulePaths.Count -or
        @($Identities.Keys | Where-Object { $_ -cnotin $ModulePaths }).Count -gt 0) {
        throw [System.IO.InvalidDataException]::new('Applied identity output must cover exactly the discovered root modules.')
    }
    $mapping = [ordered]@{}
    $existingClients = @{}
    foreach ($path in $ModulePaths) {
        $identity = $Identities[$path]
        $name = Get-AvmTestIdentityName -ModulePath $path -Legacy:$Legacy
        $expectedId = "/subscriptions/$($settings.TEST_BAMI_ADMIN_SUBSCRIPTION_ID)/resourceGroups/$($settings.TEST_BAMI_IDENTITY_RESOURCE_GROUP_NAME)/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$name"
        if (-not $Legacy -and $ExistingIdentities.Contains($path)) {
            $expectedId = $ExistingIdentities[$path]['resource_id']
            $existingClients[$path] = $ExistingIdentities[$path]['client_id']
        }
        if ($identity -isnot [System.Collections.IDictionary] -or $identity.Count -ne 3 -or
            $identity['tenant_id'] -ine $settings.TEST_BAMI_TENANT_ID -or
            $identity['identity_resource_id'] -ine $expectedId -or
            ($existingClients.ContainsKey($path) -and $identity['client_id'] -ine $existingClients[$path])) {
            throw [System.IO.InvalidDataException]::new('Applied identity output does not belong to its expected module and BAMI resource group.')
        }
        $mapping[$path] = $identity['client_id']
    }
    $null = ConvertTo-AvmMonorepoIdentityMappingJson -ClientIds $mapping -Settings $settings -ExistingClients $existingClients
    return $mapping
}

function ConvertTo-AvmMonorepoIdentityMappingJson {
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ClientIds,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings,
        [System.Collections.IDictionary] $ExistingClients = @{}
    )

    $forbidden = @($Settings.TEST_BAMI_CONTROLLER_CLIENT_ID, $Settings.TEST_BAMI_BICEP_CLIENT_ID)
    if (@($ClientIds.Keys | Where-Object { $_ -clike 'tf/*' }).Count -eq 0) {
        return ConvertTo-AvmBicepModuleClientIdJson -ClientIds $ClientIds `
            -ForbiddenClientIds $forbidden -ExistingIdentityClientIds $ExistingClients
    }
    $ids = [Collections.Generic.HashSet[guid]]::new()
    foreach ($path in $ClientIds.Keys) {
        $id = [guid]::Empty
        if ($path -cnotlike 'tf/*' -or $ClientIds[$path] -isnot [string] -or
            -not [guid]::TryParseExact($ClientIds[$path], 'D', [ref]$id) -or $id -eq [guid]::Empty -or
            $id.ToString() -in $forbidden -or -not $ids.Add($id)) {
            throw [IO.InvalidDataException]::new('Terraform module client IDs must be valid, unique and dedicated.')
        }
        $null = Get-AvmTestIdentityName -ModulePath $path
    }
    $json = ConvertTo-Json -InputObject $ClientIds -Compress
    if ([Text.Encoding]::UTF8.GetByteCount($json) -gt 48KB) {
        throw [IO.InvalidDataException]::new('The module mapping exceeds the 48 KB Actions variable limit.')
    }
    return $json
}

function Resolve-AvmBicepSyncRunContext {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $branchRun = $env:GITHUB_EVENT_NAME -ceq 'workflow_dispatch' -and
        $env:GITHUB_REF -cmatch '^refs/heads/[A-Za-z0-9][A-Za-z0-9._/-]*$'
    $mainRun = $env:GITHUB_REF -ceq 'refs/heads/main'
    $workflow = "Azure/azure-verified-modules-tools/.github/workflows/repository-management-monorepo-identities.yml@$($env:GITHUB_REF)"
    if ($env:GITHUB_ACTIONS -cne 'true' -or $env:GITHUB_REPOSITORY -cne 'Azure/azure-verified-modules-tools' -or
        (-not $mainRun -and -not $branchRun) -or $env:GITHUB_WORKFLOW_REF -cne $workflow) {
        throw [System.InvalidOperationException]::new(
            'Bicep sync requires trusted Tools main or a manual trusted-repository branch run with matching workflow evidence.'
        )
    }
    return [pscustomobject]@{
        WorkflowRef = $workflow
        IsManualBranch = $branchRun -and -not $mainRun
    }
}

function Assert-AvmTerraformMonorepoApplyContext {
    $run = Resolve-AvmBicepSyncRunContext
    if ($run.IsManualBranch -or $env:GITHUB_REF_PROTECTED -cne 'true' -or
        $env:GITHUB_EVENT_NAME -cnotin @('schedule', 'workflow_dispatch')) {
        throw [InvalidOperationException]::new('Terraform monorepo identity apply requires a scheduled or dispatched reconciliation on protected Tools main.')
    }
}

function Assert-AvmTerraformMonorepoCutoverDrained {
    param([Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{40}$')] [string] $Revision)

    foreach ($workflow in 'repository-management-sync.yml', 'terraform-publish.yml') {
        foreach ($status in 'queued', 'in_progress', 'requested', 'waiting', 'pending') {
            for ($page = 1; ; $page++) {
                $endpoint = "repos/Azure/azure-verified-modules-tools/actions/workflows/$workflow/runs?status=$status&per_page=100&page=$page"
                $result = Invoke-RepositoryGitHubApi -Endpoint $endpoint
                if ($result.workflow_runs -isnot [array]) {
                    throw [InvalidOperationException]::new("GitHub did not return a workflow run list for $workflow ($status).")
                }
                foreach ($run in $result.workflow_runs) {
                    if ($run.head_sha -cne $Revision) {
                        throw [InvalidOperationException]::new(
                            "$workflow has an active run from a different Tools revision (run $($run.id), $status). Drain it before applying Terraform monorepo identities.")
                    }
                }
                if ($result.workflow_runs.Count -lt 100) { break }
                if ($page -eq 10) {
                    throw [InvalidOperationException]::new("Cannot verify all active $workflow runs within the GitHub search limit.")
                }
            }
        }
    }
}

function Get-AvmBicepIdentityPublicationContext {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param()

    $run = Resolve-AvmBicepSyncRunContext
    if (
        $env:GITHUB_REPOSITORY_ID -cnotmatch '^[1-9][0-9]*$' -or
        $env:GITHUB_RUN_ID -cnotmatch '^[1-9][0-9]*$' -or $env:GITHUB_RUN_ATTEMPT -cnotmatch '^[1-9][0-9]*$' -or
        $env:GITHUB_SHA -cnotmatch '^[0-9a-f]{40}$') {
        throw [System.InvalidOperationException]::new('Identity rename publication requires the current trusted monorepo identities run and attempt.')
    }
    return [ordered]@{
        repositoryId = $env:GITHUB_REPOSITORY_ID
        workflowRef = $run.WorkflowRef
        commit = $env:GITHUB_SHA
        runId = $env:GITHUB_RUN_ID
        runAttempt = $env:GITHUB_RUN_ATTEMPT
    }
}

function ConvertFrom-AvmBicepIdentityMigration {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Migration,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ClientIds,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings
    )

    $context = Get-AvmBicepIdentityPublicationContext
    $hasRetirements = $Migration.Contains('retired')
    if (($Migration.Count -ne 4 -and -not ($hasRetirements -and $Migration.Count -eq 5)) -or
        @($Migration.Keys | Where-Object { $_ -cnotin @('schemaVersion', 'context', 'before', 'after', 'retired') }).Count -gt 0 -or
        ($Migration['schemaVersion'] -isnot [int] -and $Migration['schemaVersion'] -isnot [long]) -or
        $Migration['schemaVersion'] -ne 1 -or
        $Migration['context'] -isnot [System.Collections.IDictionary] -or $Migration['context'].Count -ne $context.Count -or
        $Migration['before'] -isnot [System.Collections.IDictionary] -or
        $Migration['after'] -isnot [System.Collections.IDictionary] -or $Migration['before'].Count -ne $Migration['after'].Count -or
        ($hasRetirements -and $Migration['retired'] -isnot [System.Collections.IDictionary])) {
        throw [System.IO.InvalidDataException]::new('Identity evidence must contain complete current-run rename and optional retirement records.')
    }
    foreach ($key in $context.Keys) {
        if ($Migration['context'][$key] -isnot [string] -or $Migration['context'][$key] -cne $context[$key]) {
            throw [System.InvalidOperationException]::new('Identity rename evidence belongs to a different run, attempt, repository or commit.')
        }
    }
    if ($hasRetirements) {
        $retiredClients = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($path in $Migration['retired'].Keys) {
            Assert-AvmBicepModulePath -Path $path
            $clientId = [guid]::Empty
            if ($Migration['retired'][$path] -isnot [string] -or
                -not [guid]::TryParseExact($Migration['retired'][$path], 'D', [ref]$clientId) -or
                $clientId -eq [guid]::Empty -or $clientId.ToString() -in @(
                    $Settings.TEST_BAMI_CONTROLLER_CLIENT_ID, $Settings.TEST_BAMI_BICEP_CLIENT_ID
                ) -or -not $retiredClients.Add($clientId.ToString()) -or $ClientIds.Contains($path)) {
                throw [System.InvalidOperationException]::new('Retirement evidence must identify unique removed module clients absent from the proposed mapping.')
            }
        }
    }
    if ($Migration['before'].Count -eq 0) { return [ordered]@{} }
    $paths = @($Migration['before'].Keys)
    $previous = ConvertTo-AvmBicepIdentityMapping -Identities $Migration['before'] -ModulePaths $paths -Settings $Settings -Legacy
    $current = ConvertTo-AvmBicepIdentityMapping -Identities $Migration['after'] -ModulePaths $paths -Settings $Settings
    foreach ($path in $paths) {
        if (-not $ClientIds.Contains($path) -or $ClientIds[$path] -ine $current[$path] -or
            $previous[$path] -in @($ClientIds.Values)) {
            throw [System.InvalidOperationException]::new('Identity rename evidence must bind each old module client to its new applied client, without stale or reused IDs.')
        }
    }
    return $previous
}

function Get-AvmBicepCurrentTenantClientIds {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [string[]] $ClientIds,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings
    )

    $settings = Get-AvmBamiSettings -Values $Settings
    $ids = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($clientId in $ClientIds) {
        $parsed = [guid]::Empty
        if (-not [guid]::TryParseExact($clientId, 'D', [ref]$parsed) -or $parsed -eq [guid]::Empty) {
            throw [System.ArgumentException]::new('Current-tenant client evidence requires nonempty GUID app IDs.')
        }
        $null = $ids.Add($parsed.ToString())
    }
    if ($ids.Count -eq 0) { return @() }

    $accountResult = Invoke-RepositorySyncProcess -Command az -Arguments @(
        'account', 'show', '--only-show-errors', '--output', 'json',
        '--query', '{tenantId:tenantId,user:user}'
    ) -TimeoutSec 60
    if ($accountResult.ExitCode -ne 0) {
        throw [System.InvalidOperationException]::new(
            "Cannot verify the current BAMI Graph tenant (Azure CLI exit $($accountResult.ExitCode))."
        )
    }
    try {
        $account = ConvertFrom-Json -InputObject $accountResult.StdOut -AsHashtable -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Azure CLI returned invalid account evidence for BAMI Graph lookup.')
    }
    if ($account -isnot [System.Collections.IDictionary] -or
        $account['tenantId'] -ine $settings.TEST_BAMI_TENANT_ID -or
        $account['user'] -isnot [System.Collections.IDictionary] -or
        $account['user']['type'] -cne 'servicePrincipal' -or
        $account['user']['name'] -ine $settings.TEST_BAMI_CONTROLLER_CLIENT_ID) {
        throw [System.InvalidOperationException]::new(
            'BAMI Graph lookup requires Azure CLI authentication as the pinned controller in the current BAMI tenant.'
        )
    }

    $present = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $allIds = @($ids | Sort-Object -CaseSensitive)
    for ($offset = 0; $offset -lt $allIds.Count; $offset += 20) {
        $batch = @($allIds[$offset..([math]::Min($offset + 19, $allIds.Count - 1))])
        $requests = [ordered]@{ requests = @(
                for ($index = 0; $index -lt $batch.Count; $index++) {
                    $filter = [Uri]::EscapeDataString("appId eq '$($batch[$index])'")
                    @{
                        id = "$index"
                        method = 'GET'
                        url = '/servicePrincipals?$filter=' + $filter + '&$select=appId'
                    }
                }
            ) }
        $requestPath = $null
        try {
            $requestPath = (New-TemporaryFile -ErrorAction Stop).FullName
            [IO.File]::WriteAllText(
                $requestPath,
                (ConvertTo-Json -InputObject $requests -Depth 5 -Compress),
                [Text.UTF8Encoding]::new($false)
            )
            $graphResult = Invoke-RepositorySyncProcess -Command az -Arguments @(
                'rest', '--method', 'POST', '--url', 'https://graph.microsoft.com/v1.0/$batch',
                '--headers', 'Content-Type=application/json', '--body', "@$requestPath",
                '--only-show-errors', '--output', 'json'
            ) -TimeoutSec 120
        }
        finally {
            if ($requestPath -and (Test-Path -LiteralPath $requestPath -PathType Leaf)) {
                Remove-Item -LiteralPath $requestPath -Force -ErrorAction Stop
            }
        }
        if ($graphResult.ExitCode -ne 0) {
            throw [System.InvalidOperationException]::new(
                "Microsoft Graph client lookup failed (Azure CLI exit $($graphResult.ExitCode)); mapping was not changed."
            )
        }
        try {
            $response = ConvertFrom-Json -InputObject $graphResult.StdOut -AsHashtable -ErrorAction Stop
        }
        catch {
            throw [System.IO.InvalidDataException]::new('Microsoft Graph returned invalid batched client evidence.')
        }
        if ($response -isnot [System.Collections.IDictionary] -or
            $response['responses'] -isnot [System.Collections.IList] -or
            $response['responses'].Count -ne $batch.Count) {
            throw [System.IO.InvalidDataException]::new('Microsoft Graph returned incomplete batched client evidence.')
        }
        $seenResponses = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($item in $response['responses']) {
            if ($item -isnot [System.Collections.IDictionary] -or $item['id'] -isnot [string] -or
                $item['id'] -cnotmatch '^(0|[1-9][0-9]*)$' -or [int]$item['id'] -ge $batch.Count -or
                -not $seenResponses.Add([int]$item['id']) -or
                $item['status'] -ne 200 -or $item['body'] -isnot [System.Collections.IDictionary] -or
                $item['body']['value'] -isnot [System.Collections.IList] -or $item['body']['value'].Count -gt 1) {
                throw [System.IO.InvalidDataException]::new('Microsoft Graph returned invalid service-principal lookup evidence.')
            }
            if ($item['body']['value'].Count -eq 0) { continue }
            $principal = $item['body']['value'][0]
            $clientId = $batch[[int]$item['id']]
            if ($principal -isnot [System.Collections.IDictionary] -or $principal['appId'] -ine $clientId) {
                throw [System.IO.InvalidDataException]::new(
                    'Microsoft Graph service-principal evidence does not match its requested client ID.'
                )
            }
            $null = $present.Add($clientId)
        }
    }
    return @($present | Sort-Object -CaseSensitive)
}

function Assert-AvmBicepModuleMappingExtension {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ExistingJson,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ClientIds,
        [string[]] $ForbiddenClientIds = @(),
        [System.Collections.IDictionary] $IdentityMigration,
        [System.Collections.IDictionary] $Settings,
        [System.Collections.IDictionary] $ExistingIdentityClientIds = @{}
    )

    $existing = ConvertFrom-AvmTestTenantJson -Json $ExistingJson
    if ($existing -isnot [System.Collections.IDictionary]) {
        throw [System.IO.InvalidDataException]::new('The existing module client-ID mapping must be a JSON object.')
    }
    if ($existing.Count -gt 0) {
        $null = ConvertTo-AvmBicepModuleClientIdJson -ClientIds $existing -ForbiddenClientIds $ForbiddenClientIds `
            -ExistingIdentityClientIds $ExistingIdentityClientIds
    }
    $previous = if ($null -ne $IdentityMigration) {
        ConvertFrom-AvmBicepIdentityMigration -Migration $IdentityMigration -ClientIds $ClientIds -Settings $Settings
    }
    else { @{} }
    $retired = if ($null -ne $IdentityMigration -and $IdentityMigration.Contains('retired')) {
        $IdentityMigration['retired']
    }
    else { @{} }
    foreach ($path in $retired.Keys) {
        if (-not $existing.Contains($path) -or $existing[$path] -ine $retired[$path]) {
            throw [System.InvalidOperationException]::new("Retirement evidence does not match the previously published client ID for '$path'.")
        }
    }
    $rotationRetargets = [ordered]@{}
    foreach ($path in $existing.Keys) {
        if (-not $ClientIds.Contains($path)) {
            if (-not $retired.Contains($path) -or $retired[$path] -ine $existing[$path]) {
                throw [System.InvalidOperationException]::new("The existing client ID for '$path' cannot be removed or retargeted by routine synchronization.")
            }
            continue
        }
        if ($ClientIds[$path] -ieq $existing[$path]) { continue }
        if (($previous.Contains($path) -and $previous[$path] -ieq $existing[$path]) -or
            ($ExistingIdentityClientIds.Contains($path) -and $ClientIds[$path] -ieq $ExistingIdentityClientIds[$path])) {
            continue
        }
        $rotationRetargets[$path] = [pscustomobject]@{
            Existing = $existing[$path]
            Proposed = $ClientIds[$path]
        }
    }
    if ($rotationRetargets.Count -gt 0) {
        if ($null -eq $Settings) {
            throw [System.InvalidOperationException]::new(
                'The existing client ID cannot be removed or retargeted without current-tenant ownership evidence.'
            )
        }
        $evidenceIds = @(
            foreach ($retarget in $rotationRetargets.Values) {
                $retarget.Existing
                $retarget.Proposed
            }
        )
        $presentIds = @(Get-AvmBicepCurrentTenantClientIds -ClientIds $evidenceIds -Settings $Settings)
        foreach ($path in $rotationRetargets.Keys) {
            $retarget = $rotationRetargets[$path]
            if ($presentIds -contains $retarget.Existing -or $presentIds -notcontains $retarget.Proposed) {
                throw [System.InvalidOperationException]::new(
                    "The existing client ID for '$path' cannot be removed or retargeted by routine synchronization."
                )
            }
        }
    }
}
