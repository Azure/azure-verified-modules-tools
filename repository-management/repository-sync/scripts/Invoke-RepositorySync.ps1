# Requires Environment Variables for GitHub Actions
# GH_TOKEN
# TEST_BAMI_* (the eight-field BAMI settings bundle)
# ARM_BACKEND_* (the separate state-only identity and storage)
# AVM_AZURE_LOCAL_ENVIRONMENT_LOCK and AVM_AZURE_LOCAL_ENTRA_GROUPS for selected HCI modules

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$repositoryCreationModeEnabled,
    [string]$stateStorageAccountName = "",
    [string]$stateContainerName = "",
    [string]$stateTenantId = "",
    [string]$stateSubscriptionId = "",
    [string]$stateClientId = "",
    [bool]$planOnly = $false,
    [bool]$allowRepositoryBranchApply = $false,
    [Parameter(Mandatory)][string]$repoId,
    [Parameter(Mandatory)][string]$repoUrl,
    [string]$outputDirectory = ".",
    [string]$repoConfigFilePath = "../repository-config/config.json",
    [object]$repoMetaData = $null,
    [AllowEmptyCollection()][object[]]$terraformMonorepoModule = @(),
    [string]$terraformModulePath = "./terraform",
    [string[]]$resourceTypesThatCannotBeDestroyed = @(
        "github_repository"
    ),
    [switch]$skipCleanup,
    [string[]]$extraTeamsToIgnore = @(
        "security",
        "azurecla-write"
    ),
    [switch]$forceFileUpdate,
    [hashtable]$bamiSettings = @{},
    [AllowEmptyString()] [string]$azureLocalEnvironmentLock = $env:AVM_AZURE_LOCAL_ENVIRONMENT_LOCK,
    [AllowEmptyString()] [string]$azureLocalEntraGroups = $env:AVM_AZURE_LOCAL_ENTRA_GROUPS,
    [string]$candidateOutputDirectory = "",
    [string]$authoringModulePath = "",
    [string]$monorepoIdentityPath = "",
    [string]$repositorySyncRepositoryId = $env:GITHUB_REPOSITORY_ID
)

$ErrorActionPreference = 'Stop'

# Dot-source the cmdlet libs. `$PSScriptRoot` makes this resolution
# independent of the caller's working directory.
$libDir = Join-Path $PSScriptRoot "lib"
. (Join-Path $libDir "Logging.ps1")
. (Join-Path $libDir "RetryHelpers.ps1")
. (Join-Path $libDir "RepositoryConfig.ps1")
. (Join-Path $libDir "RepoTree.ps1")
. (Join-Path $libDir "AvmPreCommit.ps1")
. (Join-Path $libDir "RepositoryCandidate.ps1")
. (Join-Path $libDir "ManagedFilesUpgrade.ps1")
. (Join-Path $libDir "BranchProtection.ps1")
. (Join-Path $libDir "UnmanagedRulesets.ps1")
. (Join-Path $libDir "CodeQlDefaultSetup.ps1")
. (Join-Path $libDir "ForkApprovalPolicy.ps1")
. (Join-Path $libDir "TeamsAndUsers.ps1")
. (Join-Path $libDir "TerraformOperations.ps1")
. (Join-Path $libDir "TestTenant.ps1")

if (!$repositoryCreationModeEnabled) {
    $stateBackend = @{
        TenantId           = $stateTenantId
        SubscriptionId     = $stateSubscriptionId
        ClientId           = $stateClientId
        StorageAccountName = $stateStorageAccountName
        ContainerName      = $stateContainerName
    }
    $null = Resolve-RepositorySyncStateConfiguration -Backend $stateBackend
}

$issueLog = @()

$moduleName = $repoId

$moduleMetaData = $null

if (!$repositoryCreationModeEnabled) {
    $moduleMetaData = $repoMetaData
    if ($moduleMetaData) {
        $moduleName = $moduleMetaData.moduleDisplayName
    }
}
elseif ($repoMetaData) {
    $moduleMetaData = $repoMetaData
    if ($moduleMetaData.moduleDisplayName) {
        $moduleName = $moduleMetaData.moduleDisplayName
    }
}

$repositoryConfig = Get-Content -Path $repoConfigFilePath -Raw | ConvertFrom-Json
$repoSplit = $repoUrl.Split("/")
$orgName = $repoSplit[3]
$repoName = $repoSplit[4]
$orgAndRepoName = "$orgName/$repoName"
$previouslyMigrated = -not $repositoryCreationModeEnabled -and
    (Get-RepositoryTerraformMonorepoMigrationState `
        -Repository $orgAndRepoName)
$settings = Resolve-RepositorySettings -repositoryConfig $repositoryConfig -repoId $repoId `
    -Repository $orgAndRepoName `
    -TerraformModule $terraformMonorepoModule `
    -PreviouslyMigrated $previouslyMigrated
$migration = $settings.Migration
$selectedTestTenant = if ($repositoryCreationModeEnabled) { 'none' } else { $settings.TestTenant }
if (-not $repositoryCreationModeEnabled -and $selectedTestTenant -cne 'bami') {
    throw [System.InvalidOperationException]::new('The legacy test tenant is retired. Normal repository sync requires testTenant bami.')
}
$testTenant = if ($repositoryCreationModeEnabled) {
    [pscustomobject]@{ TestTenant = 'none'; Settings = $null }
}
else {
    Resolve-RepositoryTestTenantSettings -TestTenant $selectedTestTenant -BamiValues $bamiSettings
}
$identityOnlyPausedBootstrap = -not $repositoryCreationModeEnabled -and
    -not $planOnly -and
    $settings.CreateMonorepoFederation -and
    (Resolve-RepositorySyncPaused -Groups $repositoryConfig.repositoryGroups -RepoId $repoId)
$effectiveEntraGroups = @($settings.EntraGroups)
$hasAzureLocalConsumerInputs = $settings.AzureLocalEnvironment -ceq 'consumer' -and
    (-not [string]::IsNullOrWhiteSpace($azureLocalEnvironmentLock) -or
        -not [string]::IsNullOrWhiteSpace($azureLocalEntraGroups))
$existingIdentity = Resolve-AvmSubscriptionVendingIdentity -ExistingIdentity $settings.ExistingIdentity -Values $bamiSettings
if (-not $PSCmdlet.ShouldProcess($orgAndRepoName, ($planOnly ? 'Plan repository sync' : 'Apply repository sync'))) {
    return [pscustomobject]@{ Status = 'Preview'; Repository = $orgAndRepoName }
}
$resolvedAzureLocalLock = $null
if ($hasAzureLocalConsumerInputs) {
    $adapter = Get-AvmRepositoryAzureLocalAdapter -Repository $orgAndRepoName
    if ($null -eq $adapter) {
        Write-Information (
            "Repository $orgAndRepoName has no validated AVM_AZURE_LOCAL_ENVIRONMENT_ADAPTER; " +
            'retaining its existing test path.'
        ) -InformationAction Continue
    }
    else {
        if ([string]::IsNullOrWhiteSpace($azureLocalEnvironmentLock) -or
            [string]::IsNullOrWhiteSpace($azureLocalEntraGroups)) {
            throw [ArgumentException]::new(
                'AVM_AZURE_LOCAL_ENVIRONMENT_LOCK and AVM_AZURE_LOCAL_ENTRA_GROUPS must be supplied together.'
            )
        }
        $resolvedAzureLocalLock = ConvertFrom-AvmAzureLocalEnvironmentLock -Json $azureLocalEnvironmentLock
        $configuredAzureLocalGroups = @(ConvertFrom-AvmAzureLocalEntraGroups -Json $azureLocalEntraGroups)
        $effectiveEntraGroups = @($effectiveEntraGroups + $configuredAzureLocalGroups | Select-Object -Unique)
    }
}
if ($candidateOutputDirectory -and $migration.Mode -ceq 'legacy') {
    $candidatePhase = if ($identityOnlyPausedBootstrap) { 'skipped' } else { 'initializing' }
    Set-RepositorySyncCandidatePhase -Directory $candidateOutputDirectory `
        -Repository $orgAndRepoName -Phase $candidatePhase -PlanOnly $planOnly
}
elseif ($candidateOutputDirectory) {
    Set-RepositorySyncCandidatePhase -Directory $candidateOutputDirectory `
        -Repository $orgAndRepoName -Phase skipped -PlanOnly $planOnly
}
Write-Information "Repository: $orgAndRepoName; plan only: $planOnly; force file update: $($forceFileUpdate.IsPresent)." -InformationAction Continue
$discovery = Invoke-RepositorySyncLogGroup -Name 'GitHub repository and team discovery' -Action {
    $context = if ($repositoryCreationModeEnabled) { $null } else {
        Resolve-AvmRepositorySyncContext -RepoId $repoId -Repository $orgAndRepoName `
            -RepositorySyncRepositoryId $repositorySyncRepositoryId -PlanOnly $planOnly `
            -AllowRepositoryBranchApply $allowRepositoryBranchApply
    }
    $tree = if ($repositoryCreationModeEnabled) { $null } else {
        Get-RepositoryDefaultBranchTree -orgAndRepoName $orgAndRepoName
    }
    $teams = Resolve-GitHubTeams -orgName $orgName -orgAndRepoName $orgAndRepoName `
        -teams $settings.Teams -issueLog $issueLog
    @{
        Context  = $context
        Tree     = $tree
        Teams    = $teams.GithubTeams
        IssueLog = @($teams.IssueLog)
    }
}
$repositorySyncContext = $discovery.Context
$monorepoModuleId = if ($migration.Mode -ceq 'publishing-only') { $migration.ModuleId }
elseif ($settings.CreateMonorepoFederation) { $repoId }
if ($monorepoModuleId) {
    $target = $repositorySyncContext.Repository
    if ($null -eq $settings.TerraformMonorepo -or $null -eq $target -or
        $target.id -le 0 -or $settings.TerraformMonorepo.OwnerId -ne $target.owner.id -or
        -not (Test-AvmCanonicalTerraformRepository -Repository $target.full_name -ModuleId $monorepoModuleId) -or
        $null -ne $existingIdentity) {
        throw [System.InvalidOperationException]::new('Monorepo federation requires protected Azure/avm configuration and a verified Terraform repository with a dedicated BAMI identity.')
    }
}
$publishIdentity = $false
if ($monorepoIdentityPath) {
    if ($planOnly -or $allowRepositoryBranchApply -or $repositoryCreationModeEnabled) {
        throw [System.InvalidOperationException]::new('Monorepo identity publication requires a normal repository sync apply on Tools main.')
    }
    Assert-AvmBamiRepositorySyncRunContext -PlanOnly:$false
    if ($monorepoModuleId) {
        $testModules = $settings.TerraformMonorepo.TestModules
        $monorepoModulePath = if ($null -ne $testModules -and $testModules.PSObject.Properties[$monorepoModuleId]) {
            $testModules.PSObject.Properties[$monorepoModuleId].Value
        }
        if (-not $monorepoModulePath -or ($migration.Mode -ceq 'publishing-only' -and
                $migration.ModulePath -cne $monorepoModulePath)) {
            throw [System.InvalidOperationException]::new('Publication requires the module path in protected Tools configuration.')
        }
        $publishIdentity = $true
    }
}
if ($migration.Mode -ceq 'publishing-only') {
    if ($null -eq $target -or $target.full_name -cne $migration.Repository -or $target.id -le 0) {
        throw [System.InvalidOperationException]::new('Publishing-only sync requires a verified target GitHub repository ID.')
    }
    $migration.RepositoryId = [long]$target.id
}
$repoTree = $discovery.Tree
$githubTeams = $discovery.Teams
$issueLog = @($discovery.IssueLog)

$terraformModulePath = (Resolve-Path -LiteralPath $terraformModulePath).Path
if (!$skipCleanup) {
    Clear-TerraformWorkspace -terraformModulePath $terraformModulePath
}

$terraformVariables = @{
    repository_creation_mode_enabled = $repositoryCreationModeEnabled.IsPresent
    github_repository_owner          = $orgName
    github_repository_name           = $repoName
    module_id                        = $repoId
    module_name                      = $moduleName
    is_protected_repo                = $true
    github_teams                     = $githubTeams
    pull_request_bypass_teams        = $settings.PullRequestBypassTeams
    topics                           = $settings.Topics
}

if ($null -ne $testTenant.Settings) {
    $terraformVariables["bami_test_settings"] = ConvertTo-AvmRepositoryTerraformSettings -Settings $testTenant.Settings
    $terraformVariables["entra_group_names"] = @($effectiveEntraGroups)
}
if ($null -ne $resolvedAzureLocalLock) {
    $terraformVariables["azure_local_environment_lock"] = $resolvedAzureLocalLock
    $terraformVariables["azure_local_environment_mode"] = 'consumer'
}
if ($null -ne $existingIdentity) {
    $terraformVariables["existing_identity"] = @{
        name                = $existingIdentity['name']
        resource_id         = $existingIdentity['resource_id']
        client_id           = $existingIdentity['client_id']
        principal_id        = $existingIdentity['principal_id']
        federation_name_key = 'terraform-sub-vending'
        manage_entra_groups = $existingIdentity['manage_entra_groups']
    }
    $terraformVariables["subscription_vending_management_group_id"] = $existingIdentity['management_group_id']
    $terraformVariables["subscription_vending_billing_scope"] = $existingIdentity['billing_scope']
}
if ($null -ne $repositorySyncContext) {
    $terraformVariables["repository_sync_repository_id"] = $repositorySyncContext.RepositoryId
}
if ($settings.WorkloadIdentityFederationSubjectClaimOverrides.ContainsKey("jobWorkflowPath")) {
    $terraformVariables["github_job_workflow_path"] = $settings.WorkloadIdentityFederationSubjectClaimOverrides["jobWorkflowPath"]
}
if ($monorepoModuleId) {
    $terraformVariables["github_monorepo_repository_id"] =
        [string]$settings.TerraformMonorepo.RepositoryId
    $terraformVariables["github_monorepo_repository_name"] = $settings.TerraformMonorepo.Repository.Split('/')[1]
    $terraformVariables["github_monorepo_environment_names"] =
        @("tf-$monorepoModuleId")
}
if ($migration.Mode -ceq 'publishing-only') {
    $terraformVariables["terraform_monorepo_migration_state"] = 'publishing-only'
}

$terraformVariables | ConvertTo-Json -Depth 100 |
    Set-Content -LiteralPath (Join-Path $terraformModulePath 'terraform.tfvars.json') -Encoding utf8NoBOM

$environment = Get-RepositorySyncTerraformEnvironment -Root $terraformModulePath -Settings $testTenant.Settings
$issueLog = @(Invoke-RepositorySyncLogGroup -Name 'Terraform repository configuration and test identity' -Action {
    $issues = @(Invoke-TerraformInit `
        -terraformModulePath $terraformModulePath `
        -repositoryCreationModeEnabled $repositoryCreationModeEnabled.IsPresent `
        -repoId $repoId `
        -orgAndRepoName $orgAndRepoName `
        -stateStorageAccountName $stateStorageAccountName `
        -stateContainerName $stateContainerName `
        -stateTenantId $stateTenantId `
        -stateSubscriptionId $stateSubscriptionId `
        -stateClientId $stateClientId `
        -environment $environment `
        -issueLog $issueLog)
    $planParameters = @{
        terraformModulePath = $terraformModulePath
        repoId = $repoId
        orgAndRepoName = $orgAndRepoName
        planOnly = $planOnly
        resourceTypesThatCannotBeDestroyed = $resourceTypesThatCannotBeDestroyed
        environment = $environment
        bamiSettings = $testTenant.Settings
        entraGroupNames = @($effectiveEntraGroups)
        existingIdentity = $existingIdentity
        issueLog = $issues
    }
    if ($null -ne $repositorySyncContext) {
        $planParameters.repository = $repositorySyncContext.Repository
        $planParameters.repositorySyncRepositoryId = $repositorySyncContext.RepositoryId
    }
    if ($monorepoModuleId) {
        $planParameters.monorepoModuleId = $monorepoModuleId
        $planParameters.terraformMonorepo = $settings.TerraformMonorepo
    }
    if ($settings.WorkloadIdentityFederationSubjectClaimOverrides.ContainsKey('jobWorkflowPath')) {
        $planParameters.jobWorkflowPath = $settings.WorkloadIdentityFederationSubjectClaimOverrides['jobWorkflowPath']
    }
    if (-not $repositoryCreationModeEnabled) {
        $planParameters.stateStorageAccountName = $stateStorageAccountName
        $planParameters.stateContainerName = $stateContainerName
        $planParameters.stateSubscriptionId = $stateSubscriptionId
        $planParameters.stateTenantId = $stateTenantId
        $planParameters.stateClientId = $stateClientId
    }
    Invoke-TerraformPlanAndApply @planParameters -Confirm:$false
})
Write-Information ($planOnly ? 'Terraform plan completed; nothing applied.' : 'Terraform apply completed.') -InformationAction Continue

$candidatePlan = $null
if ($publishIdentity -or (-not $repositoryCreationModeEnabled -and $candidateOutputDirectory -and $migration.Mode -ceq 'legacy')) {
    $arguments = if ($planOnly) {
        @('show', '-json', (Join-Path $terraformModulePath "$repoId.tfplan"))
    }
    else {
        @('output', '-json')
    }
    $candidatePlan = Invoke-RepositorySyncTerraform -Arguments $arguments `
        -Root $terraformModulePath -Environment $environment -Json
    if ($planOnly) {
        $pendingIdentityChanges = @($candidatePlan['resource_changes'] | Where-Object {
                $_['mode'] -ceq 'managed' -and
                $_['address'].StartsWith('module.bami[0].', [StringComparison]::Ordinal) -and
                (@($_['change']['actions']) -join ',') -cne 'no-op'
            })
        if ($pendingIdentityChanges.Count -gt 0) {
            Set-RepositorySyncCandidatePhase -Directory $candidateOutputDirectory `
                -Repository $orgAndRepoName -Phase skipped -PlanOnly $planOnly
            Write-Warning "${orgAndRepoName}: PendingCandidateIdentity. Reconcile the test identity before preparing a validation candidate."
            return [pscustomobject]@{ Status = 'PendingCandidateIdentity'; ConsumerSettings = $null }
        }
    }
    else {
        $candidatePlan = @{ planned_values = @{ outputs = $candidatePlan } }
    }
    $outputs = $candidatePlan['planned_values']['outputs']
    if ($outputs -isnot [System.Collections.IDictionary] -or
        $outputs['test_identity'] -isnot [System.Collections.IDictionary] -or
        $outputs['test_settings'] -isnot [System.Collections.IDictionary] -or
        $outputs['test_identity']['value'] -isnot [System.Collections.IDictionary] -or
        $outputs['test_settings']['value'] -isnot [System.Collections.IDictionary]) {
        throw [System.InvalidOperationException]::new('Candidate preparation requires complete dedicated test identity and settings outputs.')
    }
    $verifiedSettings = ConvertTo-AvmBamiConsumerSettings -Identity $outputs['test_identity']['value'] `
        -Settings $testTenant.Settings -Repository $repositorySyncContext.Repository -ExistingIdentity $existingIdentity
    $validatedSettings = ConvertTo-RepositorySyncTestSettings -Settings $verifiedSettings
    $expected = ConvertTo-Json -InputObject $validatedSettings -Depth 6 -Compress
    $actual = ConvertTo-RepositorySyncTestSettings -Settings $outputs['test_settings']['value'] | ConvertTo-Json -Depth 6 -Compress
    if ($actual -cne $expected) {
        throw [System.InvalidOperationException]::new('Candidate test settings do not match the verified repository identity and configured test subscriptions.')
    }
    if ($publishIdentity) {
        $identity = [ordered]@{
            modulePath      = $monorepoModulePath
            tenantId        = $validatedSettings.tenantId
            clientId        = $validatedSettings.clientId
            subscriptionIds = ConvertTo-Json -InputObject $validatedSettings.subscriptions -Compress
        }
        ConvertTo-Json -InputObject $identity -Compress | Set-Content -LiteralPath $monorepoIdentityPath -Encoding utf8NoBOM
    }
}

if (!$repositoryCreationModeEnabled -and -not $identityOnlyPausedBootstrap) {
    $issueLog = @(Invoke-RepositorySyncLogGroup -Name 'GitHub policy and access cleanup' -Action {
            $null = Set-RepositoryForkApprovalPolicy -Repository $orgAndRepoName -PlanOnly $planOnly -Confirm:$false
            $issues = @((Remove-LegacyBranchProtection `
                        -orgAndRepoName $orgAndRepoName -defaultBranch $repoTree.DefaultBranch `
                        -planOnly $planOnly -issueLog $issueLog).IssueLog)
            if ($repoTree -and $repoTree.Success) {
                if ($migration.Mode -cne 'publishing-only') {
                    $issues = @((Remove-UnmanagedRulesets -orgAndRepoName $orgAndRepoName `
                                -planOnly $planOnly -issueLog $issues).IssueLog)
                }
                $issues = @((Disable-CodeQlDefaultSetup -orgAndRepoName $orgAndRepoName `
                            -planOnly $planOnly -issueLog $issues).IssueLog)
            }
            $issues = @(Remove-DirectCollaborators -orgAndRepoName $orgAndRepoName `
                    -moduleMetaData $moduleMetaData -planOnly $planOnly -issueLog $issues)
            Remove-UnmanagedRepositoryTeams -orgName $orgName -orgAndRepoName $orgAndRepoName `
                -githubTeams $githubTeams -extraTeamsToIgnore $extraTeamsToIgnore -planOnly $planOnly -issueLog $issues
        })
}

# Legacy consumers keep the complete authoring pre-commit gauntlet.
# Metadata-migrated consumers receive only reviewed shared policy files.
if (!$repositoryCreationModeEnabled -and -not $identityOnlyPausedBootstrap) {
    if (@($issueLog | Where-Object { $_.severity -ne 'warning' }).Count -gt 0) {
        if ($candidateOutputDirectory) {
            Set-RepositorySyncCandidatePhase -Directory $candidateOutputDirectory `
                -Repository $orgAndRepoName -Phase skipped -PlanOnly $planOnly
        }
        Write-Warning "Skipping file updates for $orgAndRepoName because repository sync reported errors."
    }
    elseif ($migration.Mode -ceq 'publishing-only') {
        if (-not $repoTree.Success) {
            throw [System.InvalidOperationException]::new(
                "Publishing-only policy sync requires a verified target tree for '$orgAndRepoName'.")
        }
        $policyResult = Invoke-RepositorySyncLogGroup -Name 'Shared policy files' -Action {
            Invoke-AvmPolicySyncForRepository -orgAndRepoName $orgAndRepoName `
                -defaultBranch $repoTree.DefaultBranch -migration $migration `
                -planOnly $planOnly
        }
        Write-Information "Shared policy synchronization status for ${orgAndRepoName}: $($policyResult.Status)." -InformationAction Continue
    }
    else {
        $useGalleryAuthoringModule = (
            -not $planOnly -and
            $allowRepositoryBranchApply -and
            (Test-AvmCanonicalTerraformRepository -Repository ([string]$repositorySyncContext.Repository.full_name) -ModuleId $repoId)
        )
        if ($allowRepositoryBranchApply -and -not $planOnly -and -not $useGalleryAuthoringModule) {
            throw [System.InvalidOperationException]::new(
                'The branch-apply opt-in may use Gallery candidate checks only for the resolved module repository.')
        }
        $candidateAuthoringModulePath = if ($useGalleryAuthoringModule) { '' } else { $authoringModulePath }
        $preCommitResult = Invoke-RepositorySyncLogGroup -Name 'Managed files and authoring checks' -Action {
            Invoke-AvmPreCommitForRepository `
                -orgAndRepoName $orgAndRepoName `
                -repoId $repoId `
                -repositoryConfigDir (Split-Path -Parent (Resolve-Path $repoConfigFilePath).Path) `
                -codeOwnersDefaultTeams $settings.CodeOwnersDefaultTeams `
                -codeOwnersFileProtectionTeams $settings.CodeOwnersFileProtectionTeams `
                -defaultBranch $repoTree.DefaultBranch `
                -planOnly $planOnly `
                -forceFileUpdate $forceFileUpdate.IsPresent `
                -candidateOutputDirectory $candidateOutputDirectory `
                -authoringModulePath $candidateAuthoringModulePath `
                -useGalleryAuthoringModule:$useGalleryAuthoringModule `
                -issueLog $issueLog
        }
        $issueLog = @($preCommitResult.IssueLog)
        if ($candidateOutputDirectory -and $preCommitResult.HasChanges) {
            Save-RepositorySyncCandidateTestSettings -Plan $candidatePlan -Directory $candidateOutputDirectory
        }
        Write-Information ($preCommitResult.HasChanges ? 'Managed-file changes prepared.' : 'Managed files are unchanged.') -InformationAction Continue
    }
}

if ($issueLog.Count -eq 0) {
    Write-Information "Repository sync completed for $orgAndRepoName." -InformationAction Continue
}
else {
    ConvertTo-Json -InputObject $issueLog -Depth 100 |
        Set-Content -LiteralPath (Join-Path $outputDirectory 'issue.log.json') -Encoding utf8NoBOM
    foreach ($issue in $issueLog) {
        Write-Warning "$($issue.message)"
    }
    if (@($issueLog | Where-Object { $_.severity -ne 'warning' }).Count -gt 0) {
        throw [System.InvalidOperationException]::new("Repository sync reported errors for $orgAndRepoName; see issue.log.json.")
    }
}
$global:LASTEXITCODE = 0
