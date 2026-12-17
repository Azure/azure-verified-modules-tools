# Resolves the per-repository view of `repository-config/config.json`:
# teams, code-owners teams, topics, and workload identity federation claim
# overrides.
#
# Managed-file group selection is deliberately NOT resolved here. Avm.Authoring's
# Sync-AvmManagedFile.ps1 owns that resolution end to end, so there is only one
# implementation of the ordering rules to keep correct.
#
# Returns a hashtable so the orchestrator can pull fields by name rather than
# unpacking positional return values.

. (Join-Path $PSScriptRoot '..' '..' '..' 'shared' 'GroupSettings.ps1')

function Assert-AvmRepositoryConfigGroup {
    param([Parameter(Mandatory)] [object[]] $Groups)

    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Groups) {
        $group = ConvertTo-AvmSettingDictionary -Value $entry
        $name = $group['name']
        if ($name -isnot [string] -or [string]::IsNullOrWhiteSpace($name)) {
            throw [System.ArgumentException]::new('Every repository group must have a nonempty name.')
        }
        if (-not $names.Add($name)) {
            throw [System.ArgumentException]::new("Duplicate repository group name '$name'.")
        }
        if ($group['repositories'] -isnot [System.Collections.IList]) {
            throw [System.ArgumentException]::new("Group '$name' must declare a repositories array. Use an empty array for module-only groups.")
        }
    }
}

function Resolve-AvmTerraformMonorepoConfiguration {
    param([Parameter(Mandatory)] [object] $RepositoryConfig)

    if (-not $RepositoryConfig.PSObject.Properties['terraformMonorepo']) {
        return $null
    }
    $value = $RepositoryConfig.terraformMonorepo
    $required = @(
        'repository', 'repositoryId', 'ownerId', 'defaultBranch',
        'requiredCheck'
    )
    foreach ($name in $required) {
        if (-not $value.PSObject.Properties[$name]) {
            throw [System.ArgumentException]::new(
                "terraformMonorepo is missing '$name'.")
        }
    }
    foreach ($name in @('repositoryId', 'ownerId')) {
        if ($value.$name -isnot [long] -and $value.$name -isnot [int] -or
            [long]$value.$name -le 0) {
            throw [System.ArgumentException]::new(
                "terraformMonorepo.$name must be a positive integer.")
        }
    }
    if ($value.repository -cne 'Azure/avm' -or
        $value.defaultBranch -cne 'main' -or
        $value.requiredCheck -cne 'Report check status') {
        throw [System.ArgumentException]::new(
            'terraformMonorepo must describe Azure/avm main and the Terraform monorepo aggregate check.')
    }
    return [pscustomobject]@{
        Repository = [string]$value.repository
        RepositoryId = [long]$value.repositoryId
        OwnerId = [long]$value.ownerId
        DefaultBranch = [string]$value.defaultBranch
        RequiredCheck = [string]$value.requiredCheck
        TestModules = if ($value.PSObject.Properties['testEnvironmentModules']) { $value.testEnvironmentModules }
    }
}

function Resolve-AvmRepositoryMigration {
    param(
        [Parameter(Mandatory)] [string] $RepositoryId,
        [string] $Repository,
        [AllowEmptyCollection()] [object[]] $TerraformModule = @(),
        [bool] $PreviouslyMigrated = $false
    )

    $metadataMatches = @(
        $TerraformModule | Where-Object {
            $_.ModuleId -ceq $RepositoryId -or ($Repository -and $_.Repository -ceq $Repository)
        }
    )
    if ($metadataMatches.Count -gt 1) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' matches more than one Terraform monorepo metadata entry.")
    }
    if ($metadataMatches.Count -eq 0) {
        if ($PreviouslyMigrated) {
            throw [System.ArgumentException]::new(
                "Repository '$RepositoryId' is marked as migrated, but no matching Terraform monorepo metadata entry exists.")
        }
        return @{ Mode = 'legacy' }
    }

    $module = $metadataMatches[0]
    if ($module.ModuleId -cne $RepositoryId -or -not $Repository -or $module.Repository -cne $Repository) {
        throw [System.ArgumentException]::new(
            "Terraform monorepo metadata for '$RepositoryId' does not match the selected repository '$Repository'.")
    }
    $paths = @('LICENSE', 'SECURITY.md', 'CONTRIBUTING.md', 'CODE_OF_CONDUCT.md', 'SUPPORT.md')
    $policyFiles = foreach ($path in $paths) {
        [pscustomobject]@{ source = $path; target = $path }
    }

    return @{
        Mode = 'publishing-only'
        ModuleId = [string]$module.ModuleId
        ModulePath = [string]$module.ModulePath
        Repository = [string]$module.Repository
        RegistryAddress = [string]$module.RegistryAddress
        Environment = 'avm-validation'
        PolicyFiles = @($policyFiles)
    }
}

function Resolve-AvmRepositoryEntraGroups {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Groups,
        [Parameter(Mandatory)] [string] $RepositoryId
    )

    return Resolve-AvmGroupEntraGroups -Groups $Groups -SelectorProperty 'repositories' -Item $RepositoryId
}

function Resolve-RepositorySyncPaused {
    param(
        [AllowEmptyCollection()] [object[]] $Groups,
        [string] $RepoId
    )

    $paused = $false
    foreach ($entry in @(Get-AvmOrderedGroup -Groups $Groups -SelectorProperty 'repositories' -Item $RepoId)) {
        if ($entry.Group.Contains('syncPaused')) {
            if ($entry.Group['syncPaused'] -isnot [bool]) {
                throw [System.ArgumentException]::new("Repository group '$($entry.Group['name'])' syncPaused must be a boolean.")
            }
            $paused = $entry.Group['syncPaused']
        }
    }
    return $paused
}

function Resolve-RepositorySettings {
    param(
        [object]$repositoryConfig,
        [string]$repoId,
        [string]$Repository,
        [AllowEmptyCollection()] [object[]] $TerraformModule = @(),
        [bool] $PreviouslyMigrated = $false
    )

    # A group whose `repositories` contains "*" matches every repository. The
    # `default` group uses this to carry organisation-wide settings, replacing
    # the former root-level blocks and the implicit "all" pseudo-group.
    $repositoryGroups = @(
        $repositoryConfig.repositoryGroups |
            Where-Object {
                $selectors = (ConvertTo-AvmSettingDictionary -Value $_)['repositories']
                $selectors -contains '*' -or $selectors -contains $repoId
            }
    )

    $repositoryGroupNames = @($repositoryGroups | ForEach-Object { $_.name })

    # Teams are declared inline on the group they apply to. De-duplicate by
    # name so a team named by more than one matching group is only requested
    # once.
    $teams = @()
    $seenTeamNames = @{}
    foreach ($repositoryGroup in $repositoryGroups) {
        if ($repositoryGroup.PSObject.Properties.Name -contains 'teams' -and $repositoryGroup.teams) {
            foreach ($team in @($repositoryGroup.teams)) {
                if ($seenTeamNames.ContainsKey($team.name)) { continue }
                $seenTeamNames[$team.name] = $true
                $teams += $team
            }
        }
    }

    $configuredTeamSlugs = @($teams | ForEach-Object { $_.name })
    $pullRequestBypassTeams = @()
    foreach ($repositoryGroup in $repositoryGroups) {
        if ($repositoryGroup.PSObject.Properties.Name -notcontains 'pullRequestBypassTeams') {
            continue
        }
        if ($repositoryGroup.pullRequestBypassTeams -isnot [array]) {
            throw [System.ArgumentException]::new("Repository group '$($repositoryGroup.name)' pullRequestBypassTeams must be an array of configured team slugs.")
        }
        foreach ($teamSlug in $repositoryGroup.pullRequestBypassTeams) {
            if ($teamSlug -isnot [string] -or [string]::IsNullOrWhiteSpace($teamSlug) -or
                $configuredTeamSlugs -cnotcontains $teamSlug) {
                throw [System.ArgumentException]::new("Repository group '$($repositoryGroup.name)' lists pullRequestBypassTeams entry '$teamSlug' that is not a configured team slug for '$repoId'.")
            }
            $pullRequestBypassTeams += $teamSlug
        }
    }

    $pullRequestBypassTeams = @($pullRequestBypassTeams | Select-Object -Unique)

    $codeOwnersDefaultTeams = @()
    foreach ($repositoryGroup in $repositoryGroups) {
        if ($repositoryGroup.PSObject.Properties.Name -contains 'codeOwnersTeams' -and
            $repositoryGroup.codeOwnersTeams) {
            $codeOwnersDefaultTeams += $repositoryGroup.codeOwnersTeams
        }
    }
    $codeOwnersDefaultTeams = @($codeOwnersDefaultTeams | Select-Object -Unique)

    # The teams that protect the CODEOWNERS file itself. The `default` group
    # sets these for every repository; a group may add more.
    $codeOwnersFileProtectionTeams = @()
    foreach ($repositoryGroup in $repositoryGroups) {
        if ($repositoryGroup.PSObject.Properties.Name -contains 'codeOwnersFileProtectionTeams' -and $repositoryGroup.codeOwnersFileProtectionTeams) {
            $codeOwnersFileProtectionTeams += $repositoryGroup.codeOwnersFileProtectionTeams
        }
    }
    $codeOwnersFileProtectionTeams = @($codeOwnersFileProtectionTeams | Select-Object -Unique)

    # Collect repository topics from every matching group. The result is the
    # authoritative topic list for the repository, so any topic set on the repo
    # that is not in this list will be removed by Terraform.
    $repositoryTopics = @()
    foreach ($repositoryGroup in $repositoryGroups) {
        if ($repositoryGroup.PSObject.Properties.Name -contains 'topics' -and $repositoryGroup.topics) {
            $repositoryTopics += $repositoryGroup.topics
        }
    }
    $repositoryTopics = @($repositoryTopics | Select-Object -Unique)

    $supportedFederationSettings = @{
        jobWorkflowPath = "github_job_workflow_path"
    }
    $workloadIdentityFederationSubjectClaimOverrides = @{}
    $createMonorepoFederation = $false
    foreach ($entry in @(Get-AvmOrderedGroup -Groups $repositoryConfig.repositoryGroups -SelectorProperty 'repositories' -Item $repoId)) {
        $repositoryGroup = $entry.Group
        if ($repositoryGroup.Contains('createMonorepoFederation')) {
            if ($repositoryGroup['createMonorepoFederation'] -isnot [bool]) {
                throw [System.ArgumentException]::new("Repository group '$($repositoryGroup['name'])' createMonorepoFederation must be a boolean.")
            }
            $createMonorepoFederation = $repositoryGroup['createMonorepoFederation']
        }
        if (-not $repositoryGroup['workloadIdentityFederationSubjectClaimOverrides']) {
            continue
        }
        $overrides = ConvertTo-AvmSettingDictionary -Value $repositoryGroup['workloadIdentityFederationSubjectClaimOverrides']
        foreach ($setting in $overrides.Keys) {
            if (-not $supportedFederationSettings.ContainsKey($setting)) {
                throw "Repository group '$($repositoryGroup.name)' sets unsupported workloadIdentityFederationSubjectClaimOverrides key '$setting'. Supported keys: $($supportedFederationSettings.Keys -join ', ')."
            }
            $workloadIdentityFederationSubjectClaimOverrides[$setting] = $overrides[$setting]
        }
    }
    if ($workloadIdentityFederationSubjectClaimOverrides.ContainsKey('jobWorkflowPath')) {
        $jobWorkflowPath = $workloadIdentityFederationSubjectClaimOverrides['jobWorkflowPath']
        $jobWorkflowPathPattern = '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+/\.github/workflows/[A-Za-z0-9][A-Za-z0-9_.-]*\.ya?ml$'
        if ($jobWorkflowPath -notmatch $jobWorkflowPathPattern) {
            throw "workloadIdentityFederationSubjectClaimOverrides.jobWorkflowPath must use the form 'owner/repository/.github/workflows/workflow.yml' without a Git ref, but was '$jobWorkflowPath'."
        }
    }

    if ($createMonorepoFederation -and -not (Resolve-RepositorySyncPaused -Groups $repositoryConfig.repositoryGroups -RepoId $repoId)) {
        throw [System.ArgumentException]::new("Repository '$repoId' must be paused before enabling createMonorepoFederation.")
    }
    return @{
        RepositoryGroups                                = $repositoryGroups
        RepositoryGroupNames                            = $repositoryGroupNames
        Teams                                           = $teams
        PullRequestBypassTeams                          = $pullRequestBypassTeams
        CodeOwnersDefaultTeams                          = $codeOwnersDefaultTeams
        CodeOwnersFileProtectionTeams                   = $codeOwnersFileProtectionTeams
        Topics                                          = $repositoryTopics
        TerraformMonorepo                               = Resolve-AvmTerraformMonorepoConfiguration -RepositoryConfig $repositoryConfig
        CreateMonorepoFederation                        = $createMonorepoFederation
        WorkloadIdentityFederationSubjectClaimOverrides = $workloadIdentityFederationSubjectClaimOverrides
        TestTenant                                      = Resolve-AvmGroupTestTenant -Groups $repositoryConfig.repositoryGroups -SelectorProperty 'repositories' -Item $repoId
        EntraGroups                                     = Resolve-AvmRepositoryEntraGroups -Groups $repositoryConfig.repositoryGroups -RepositoryId $repoId
        ExistingIdentity                                = Resolve-AvmGroupExistingIdentity -Groups $repositoryConfig.repositoryGroups -SelectorProperty 'repositories' -Item $repoId
        Migration                                       = Resolve-AvmRepositoryMigration -RepositoryId $repoId -Repository $Repository -TerraformModule $TerraformModule -PreviouslyMigrated $PreviouslyMigrated
        AzureLocalEnvironment                           = Resolve-AvmGroupAzureLocalEnvironment -Groups $repositoryConfig.repositoryGroups -SelectorProperty 'repositories' -Item $repoId
    }
}

function Get-AvmRepositoryAzureLocalAdapter {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param([Parameter(Mandatory)] [string] $Repository)

    try {
        $variable = Invoke-RepositoryGitHubApi `
            -Endpoint "repos/$Repository/actions/variables/AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER"
    }
    catch [System.InvalidOperationException] {
        if ($_.Exception.Message -match 'HTTP 404|Not Found') { return $null }
        throw
    }
    if ($variable -isnot [System.Collections.IDictionary] -or
        $variable['name'] -cne 'AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER' -or
        $variable['value'] -isnot [string]) {
        throw [System.IO.InvalidDataException]::new(
            "Repository '$Repository' returned an invalid Azure Local adapter variable."
        )
    }
    return ConvertFrom-AvmAzureLocalEnvironmentAdapter -Json $variable['value']
}
