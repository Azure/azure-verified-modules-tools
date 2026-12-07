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

function Resolve-AvmTerraformMonorepoConfiguration {
    param([Parameter(Mandatory)] [object] $RepositoryConfig)

    if (-not $RepositoryConfig.PSObject.Properties['terraformMonorepo']) {
        return $null
    }
    $value = $RepositoryConfig.terraformMonorepo
    $required = @(
        'repository', 'repositoryId', 'ownerId', 'defaultBranch',
        'requiredCheck', 'engineeringOwnerTeamId'
    )
    foreach ($name in $required) {
        if (-not $value.PSObject.Properties[$name]) {
            throw [System.ArgumentException]::new(
                "terraformMonorepo is missing '$name'.")
        }
    }
    foreach ($name in @('repositoryId', 'ownerId', 'engineeringOwnerTeamId')) {
        if ($value.$name -isnot [long] -and $value.$name -isnot [int] -or
            [long]$value.$name -le 0) {
            throw [System.ArgumentException]::new(
                "terraformMonorepo.$name must be a positive integer.")
        }
    }
    if ($value.repository -cne 'Azure/avm' -or
        $value.defaultBranch -cne 'main' -or
        $value.requiredCheck -cne 'Terraform monorepo PR check') {
        throw [System.ArgumentException]::new(
            'terraformMonorepo must describe Azure/avm main and the Terraform monorepo aggregate check.')
    }
    return [pscustomobject]@{
        Repository = [string]$value.repository
        RepositoryId = [long]$value.repositoryId
        OwnerId = [long]$value.ownerId
        DefaultBranch = [string]$value.defaultBranch
        RequiredCheck = [string]$value.requiredCheck
        EngineeringOwnerTeamId = [long]$value.engineeringOwnerTeamId
    }
}

function Resolve-AvmRepositoryMigration {
    param(
        [Parameter(Mandatory)] [object] $RepositoryConfig,
        [Parameter(Mandatory)] [string] $RepositoryId,
        [AllowEmptyCollection()] [object[]] $TerraformModule = @(),
        [bool] $PreviouslyMigrated = $false
    )

    $configured = @(
        $RepositoryConfig.repositoryGroups |
            Where-Object {
                ($_.repositories -contains '*' -or $_.repositories -contains $RepositoryId) -and
                $_.PSObject.Properties['migration']
            }
    )
    if ($configured.Count -gt 1) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' matches more than one Terraform migration group.")
    }
    $metadataMatches = @(
        $TerraformModule | Where-Object {
            $_.ModuleId -ceq $RepositoryId
        }
    )
    if ($metadataMatches.Count -gt 1) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' matches more than one Terraform monorepo metadata entry.")
    }
    if ($configured.Count -eq 0) {
        if ($metadataMatches.Count -eq 1) {
            throw [System.ArgumentException]::new(
                "Repository '$RepositoryId' has trusted Terraform metadata but no trusted Terraform migration mapping.")
        }
        if ($PreviouslyMigrated) {
            throw [System.ArgumentException]::new(
                "Repository '$RepositoryId' is marked as migrated, but has no trusted Terraform migration mapping.")
        }
        return @{ Mode = 'legacy' }
    }

    $migration = $configured[0].migration
    $required = @(
        'moduleId', 'modulePath', 'repository', 'repositoryId',
        'environment', 'policyFiles'
    )
    foreach ($name in $required) {
        if (-not $migration.PSObject.Properties[$name]) {
            throw [System.ArgumentException]::new(
                "Repository group '$($configured[0].name)' migration setting is missing '$name'.")
        }
    }
    if ([string]$migration.moduleId -cne $RepositoryId) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration moduleId must equal the repository ID.")
    }
    if ($migration.modulePath -isnot [string] -or $migration.modulePath -cnotmatch
        '^tf/(res/[a-z0-9]+(?:-[a-z0-9]+)*/[a-z0-9]+(?:-[a-z0-9]+)*|(ptn|utl)/[a-z0-9]+(?:-[a-z0-9]+)*)$') {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration modulePath is not a supported tf module path.")
    }
    $kind = $RepositoryId.Split('-')[1]
    if ($kind -cnotin @('res', 'ptn', 'utl') -or
        ($migration.modulePath -split '/')[1] -cne $kind) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration modulePath has a different module kind.")
    }
    if ($migration.repository -isnot [string] -or
        $migration.repository -cnotmatch ('^Azure/terraform-(azure|azapi|azurerm)-' + [regex]::Escape($RepositoryId) + '$')) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration repository does not use the expected Terraform repository identity.")
    }
    $repositoryMatch = [regex]::Match(
        [string]$migration.repository,
        ('^Azure/terraform-(?<provider>azure|azapi|azurerm)-' +
            [regex]::Escape($RepositoryId) + '$'))
    if (-not $repositoryMatch.Success) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration repository does not derive a valid Registry identity.")
    }
    $registryAddress = "Azure/$RepositoryId/$($repositoryMatch.Groups['provider'].Value)"
    if ($migration.repositoryId -isnot [long] -and $migration.repositoryId -isnot [int]) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration repositoryId must be an integer.")
    }
    if ([long]$migration.repositoryId -le 0) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration repositoryId must be positive.")
    }
    $environmentName = [string]$migration.environment
    if ($environmentName -cnotmatch '^[a-z][a-z0-9-]*$') {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration environment must be a lowercase deployment environment name.")
    }
    if ($migration.environment -cne "tf-$RepositoryId") {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration environment must match the protected module identity.")
    }
    $policyFiles = @($migration.policyFiles)
    if ($policyFiles.Count -eq 0) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' migration policyFiles must contain the reviewed shared-file allowlist.")
    }
    $allowed = @{
        'LICENSE'        = 'LICENSE'
        'SECURITY.md'    = 'SECURITY.md'
        'CONTRIBUTING.md' = 'CONTRIBUTING.md'
    }
    $sources = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $targets = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $policyFiles) {
        if ($entry -isnot [pscustomobject] -or -not $entry.PSObject.Properties['source'] -or
            -not $entry.PSObject.Properties['target'] -or
            ($entry.PSObject.Properties['legacyBlob'] -and
                [string]$entry.legacyBlob -cnotmatch '^[0-9a-f]{40}$') -or
            -not $allowed.ContainsKey([string]$entry.target) -or
            [string]$entry.source -cne $allowed[[string]$entry.target] -or
            -not $sources.Add([string]$entry.source) -or -not $targets.Add([string]$entry.target)) {
            throw [System.ArgumentException]::new(
                "Repository '$RepositoryId' migration policyFiles contain an unsupported, inconsistent, or duplicate mapping.")
        }
    }
    $moduleMatches = @(
        $TerraformModule | Where-Object {
            $_.ModuleId -ceq $RepositoryId -or $_.ModulePath -ceq $migration.modulePath
        }
    )
    if ($moduleMatches.Count -gt 1) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' matches more than one Terraform monorepo metadata entry.")
    }
    if ($moduleMatches.Count -eq 0 -and $PreviouslyMigrated) {
        throw [System.ArgumentException]::new(
            "Repository '$RepositoryId' is marked as migrated, but no matching Terraform monorepo metadata entry exists.")
    }
    if ($moduleMatches.Count -eq 1) {
        $module = $moduleMatches[0]
        if ([string]$module.ModuleId -cne $migration.moduleId -or
            [string]$module.ModulePath -cne $migration.modulePath -or
            [string]$module.Repository -cne $migration.repository -or
            [string]$module.RegistryAddress -cne $registryAddress) {
            throw [System.ArgumentException]::new(
                "Repository '$RepositoryId' trusted onboarding identity conflicts with Terraform monorepo metadata.")
        }
    }

    return @{
        Mode = if ($moduleMatches.Count -eq 1) { 'publishing-only' } else { 'legacy' }
        ModuleId = if ($moduleMatches.Count -eq 1) { [string]$moduleMatches[0].ModuleId } else { [string]$migration.moduleId }
        ModulePath = if ($moduleMatches.Count -eq 1) { [string]$moduleMatches[0].ModulePath } else { [string]$migration.modulePath }
        Repository = if ($moduleMatches.Count -eq 1) { [string]$moduleMatches[0].Repository } else { [string]$migration.repository }
        RepositoryId = [long]$migration.repositoryId
        RegistryAddress = $registryAddress
        Environment = [string]$migration.environment
        IdentitySource = if ($moduleMatches.Count -eq 1) { 'metadata' } else { 'onboarding' }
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

function Resolve-RepositorySettings {
    param(
        [object]$repositoryConfig,
        [string]$repoId,
        [AllowEmptyCollection()] [object[]] $TerraformModule = @(),
        [bool] $PreviouslyMigrated = $false
    )

    # A group whose `repositories` contains "*" matches every repository. The
    # `default` group uses this to carry organisation-wide settings, replacing
    # the former root-level blocks and the implicit "all" pseudo-group.
    $repositoryGroups = @(
        $repositoryConfig.repositoryGroups |
            Where-Object { $_.repositories -contains '*' -or $_.repositories -contains $repoId }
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
    foreach ($entry in @(Get-AvmOrderedGroup -Groups $repositoryConfig.repositoryGroups -SelectorProperty 'repositories' -Item $repoId)) {
        $repositoryGroup = $entry.Group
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

    return @{
        RepositoryGroups                                = $repositoryGroups
        RepositoryGroupNames                            = $repositoryGroupNames
        Teams                                           = $teams
        PullRequestBypassTeams                          = $pullRequestBypassTeams
        CodeOwnersDefaultTeams                          = $codeOwnersDefaultTeams
        CodeOwnersFileProtectionTeams                   = $codeOwnersFileProtectionTeams
        Topics                                          = $repositoryTopics
        TerraformMonorepo                               = Resolve-AvmTerraformMonorepoConfiguration -RepositoryConfig $repositoryConfig
        WorkloadIdentityFederationSubjectClaimOverrides = $workloadIdentityFederationSubjectClaimOverrides
        TestTenant                                      = Resolve-AvmGroupTestTenant -Groups $repositoryConfig.repositoryGroups -SelectorProperty 'repositories' -Item $repoId
        EntraGroups                                     = Resolve-AvmRepositoryEntraGroups -Groups $repositoryConfig.repositoryGroups -RepositoryId $repoId
        ExistingIdentity                                = Resolve-AvmGroupExistingIdentity -Groups $repositoryConfig.repositoryGroups -SelectorProperty 'repositories' -Item $repoId
        Migration                                       = Resolve-AvmRepositoryMigration -RepositoryConfig $repositoryConfig -RepositoryId $repoId -TerraformModule $TerraformModule -PreviouslyMigrated $PreviouslyMigrated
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