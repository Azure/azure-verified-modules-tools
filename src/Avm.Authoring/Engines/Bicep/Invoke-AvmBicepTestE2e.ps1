function Invoke-AvmBicepTestE2e {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Context,

        [switch] $AllowPathFallback,
        [AllowEmptyCollection()]
        [string[]] $Example = @(),
        [switch] $List,
        [switch] $Recurse,
        [string] $SubscriptionId,
        [string] $TenantId,
        [string] $ManagementGroupId,
        [string] $SubscriptionCleanupManagementGroupId,
        [string] $Location,
        [string] $ResourceLocation,
        [string] $ResourceGroupPrefix,
        [string] $TokenFile,
        [System.Collections.IDictionary] $Tokens = @{},
        [string] $ParameterFile,
        [System.Collections.IDictionary] $Parameters = @{},
        [AllowEmptyCollection()] [string[]] $ProtectedResourceIds = @(),
        [switch] $UseCiInputs,
        [string] $TestSubscriptionIds,
        [ValidateRange(0, [int]::MaxValue)]
        [int] $SubscriptionSelectionSeed = 0,
        [ValidateRange(0, [int]::MaxValue)]
        [int] $SubscriptionJobIndex = 0,
        [ValidateSet('All', 'Deploy', 'Complete')]
        [string] $Phase = 'All',
        [string] $CleanupStatePath,
        [switch] $KeepResources,
        [switch] $RequireResourceIsolation,
        [ValidateRange(1, 3)]
        [int] $DeploymentRetryLimit = 3,
        [ValidateRange(1, 3)]
        [int] $ValidationRetryLimit = 3
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if ($Context.Ecosystem -ne 'bicep') {
        throw [System.ArgumentException]::new('Bicep end-to-end tests require a Bicep module context.')
    }
    $discovered = @(Get-AvmBicepTestCase -Context $Context -Recurse:($Recurse -or $Phase -eq 'Complete'))
    if ($List) {
        $names = @($discovered | Where-Object { -not $_.Ignored } | ForEach-Object { $_.RelativeDirectory })
        return ConvertTo-Json -InputObject $names -Compress
    }
    $state = $null
    if ($Phase -eq 'Complete') {
        if ([string]::IsNullOrWhiteSpace($CleanupStatePath)) {
            throw [AvmConfigurationException]::new('Bicep completion requires -CleanupStatePath.')
        }
        $state = Read-AvmBicepCleanupState -Path $CleanupStatePath
        if (-not $state.Contains('case')) {
            throw [AvmConfigurationException]::new('This cleanup state has no case to complete. Use avm test cleanup instead.')
        }
        $cases = @($discovered | Where-Object { $_.RelativePath -ceq $state['case']['path'] -and -not $_.Ignored })
        if ($cases.Count -ne 1) {
            throw [AvmConfigurationException]::new('The saved case is missing or ignored in this checkout. Use avm test cleanup without running source.')
        }
        if ($Example.Count -gt 0 -or $UseCiInputs -or $Tokens.psbase.Count -gt 0 -or $Parameters.psbase.Count -gt 0 -or
            $ProtectedResourceIds.Count -gt 0 -or
            $TokenFile -or $ParameterFile -or $TestSubscriptionIds -or $ResourceLocation -or $ResourceGroupPrefix -or $ManagementGroupId -or
            $SubscriptionCleanupManagementGroupId) {
            throw [AvmConfigurationException]::new('Complete selects its case and deployment inputs from state; do not supply deployment-only options.')
        }
        if ($Location -and ($Location -replace '\s', '').ToLowerInvariant() -cne $state['case']['metadataLocation']) {
            throw [AvmConfigurationException]::new('The completion location must match the saved deployment location.')
        }
        $Location = $state['case']['metadataLocation']
    }
    else {
        $cases = @(Select-AvmBicepTestCase -Cases $discovered -Example $Example)
    }
    $result = [ordered]@{
        Engine = 'bicep'; Tool = 'Az.Resources'; ToolPath = $null; ToolSource = 'PowerShell module'
        BicepTool = $null; Phase = $Phase; Status = 'skipped'; FilesProcessed = 0
        IgnoredFiles = @($discovered | Where-Object Ignored).Count
        RunsTotal = 0; RunsPassed = 0; RunsFailed = 0; RunsSkipped = $cases.Count
        AssertionResults = @(); PostResults = @(); CleanupPending = @(); CleanupStatePaths = @()
        CleanupDeferred = $false; WhatIfChanges = @(); Issues = @()
    }
    if ($cases.Count -eq 0) {
        Write-AvmLog -Level Warning -Message 'No runnable Bicep tests/e2e examples found.'
        return [pscustomobject]$result
    }
    $protectedResourceIds = ConvertFrom-AvmBicepProtectedResourceId `
        -ProtectedResourceIds $ProtectedResourceIds
    if ($CleanupStatePath -and $cases.Count -ne 1) {
        throw [AvmConfigurationException]::new('An explicit -CleanupStatePath requires exactly one selected Bicep case.')
    }
    if ($ParameterFile -and $Parameters.psbase.Count -gt 0) {
        throw [AvmConfigurationException]::new('Use either -ParameterFile or -Parameters, not both.')
    }
    $ci = Get-AvmBicepWorkflowEnvironment -Enabled:$UseCiInputs
    if ([string]::IsNullOrWhiteSpace($SubscriptionId)) {
        $SubscriptionId = $ci.SubscriptionId
        if ([string]::IsNullOrEmpty($TestSubscriptionIds)) { $TestSubscriptionIds = $ci.PoolJson }
    }
    if ([string]::IsNullOrWhiteSpace($TenantId)) { $TenantId = $ci.TenantId }
    $inferSubscription = [string]::IsNullOrWhiteSpace($SubscriptionId) -and [string]::IsNullOrWhiteSpace($TestSubscriptionIds)
    $inferTenant = [string]::IsNullOrWhiteSpace($TenantId)
    if ($inferSubscription -or $inferTenant) {
        $contextCommand = Get-Command -Name Get-AzContext -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($null -eq $contextCommand) {
            throw [AvmConfigurationException]::new(
                'Cannot infer missing Bicep e2e target IDs because Get-AzContext is unavailable. Authenticate with Azure PowerShell or supply -SubscriptionId and -TenantId explicitly.')
        }
        $activeContext = & $contextCommand -ErrorAction Stop
        $activeAccount = [string](Get-AvmPropertyValue -InputObject (
                Get-AvmPropertyValue -InputObject $activeContext -Name 'Account') -Name 'Id')
        $activeEnvironment = [string](Get-AvmPropertyValue -InputObject (
                Get-AvmPropertyValue -InputObject $activeContext -Name 'Environment') -Name 'Name')
        if ([string]::IsNullOrWhiteSpace($activeAccount) -or
            [string]::IsNullOrWhiteSpace($activeEnvironment)) {
            throw [AvmConfigurationException]::new(
                'Cannot infer missing Bicep e2e target IDs from Azure PowerShell because there is no authenticated active context. Supply the IDs explicitly or run Connect-AzAccount.')
        }
        if ($inferSubscription) {
            $activeSubscription = [string](Get-AvmPropertyValue -InputObject (
                    Get-AvmPropertyValue -InputObject $activeContext -Name 'Subscription') -Name 'Id')
            $subscription = [guid]::Empty
            if (-not [guid]::TryParseExact($activeSubscription, 'D', [ref]$subscription) -or
                $subscription -eq [guid]::Empty) {
                throw [AvmConfigurationException]::new(
                    'Cannot infer -SubscriptionId from the active Azure PowerShell context. Supply a valid subscription GUID or select an Azure subscription.')
            }
            $SubscriptionId = $subscription.ToString('D')
        }
        if ($inferTenant) {
            $activeTenant = [string](Get-AvmPropertyValue -InputObject (
                    Get-AvmPropertyValue -InputObject $activeContext -Name 'Tenant') -Name 'Id')
            $inferredTenant = [guid]::Empty
            if (-not [guid]::TryParseExact($activeTenant, 'D', [ref]$inferredTenant) -or
                $inferredTenant -eq [guid]::Empty) {
                throw [AvmConfigurationException]::new(
                    'Cannot infer -TenantId from the active Azure PowerShell context. Supply a valid tenant GUID or select an Azure subscription.')
            }
            $TenantId = $inferredTenant.ToString('D')
        }
    }
    if ($UseCiInputs -and -not $PSBoundParameters.ContainsKey('ManagementGroupId')) {
        $ManagementGroupId = $ci.ManagementGroupId
    }
    $tenant = [guid]::Empty
    if (-not [guid]::TryParseExact($TenantId, 'D', [ref]$tenant) -or $tenant -eq [guid]::Empty) {
        throw [AvmConfigurationException]::new(
            'Bicep e2e requires a valid, nonempty GUID -TenantId from parameters, CI inputs, or the active Azure PowerShell context.')
    }
    $repoRoot = Get-AvmBicepTestRepositoryRoot -Context $Context
    $registryLayout = $Context.Kind -eq 'bicep-monorepo' -or $repoRoot -cne $Context.Root
    $azureLocalConsumer = $null
    if ($null -ne $state -and $state.Contains('azureLocalConsumer')) {
        $azureLocalConsumer = $state['azureLocalConsumer']
    }
    $selections = @(
        for ($index = 0; $index -lt $cases.Count; $index++) {
            $selectionOptions = @{
                PoolJson = $TestSubscriptionIds; FallbackSubscriptionId = $SubscriptionId
                RandomSeed = $SubscriptionSelectionSeed; CaseIndex = $SubscriptionJobIndex + $index
            }
            if ($registryLayout) {
                $modulePath = [System.IO.Path]::GetRelativePath(
                    $repoRoot, $cases[$index].ModuleRoot).Replace('\', '/')
                $requiredTag = Get-AvmBicepTestSubscriptionTag -RepositoryRoot $repoRoot `
                    -ModulePath $modulePath
                $hasConsumerContext = $null -ne $azureLocalConsumer -or
                ($UseCiInputs -and -not [string]::IsNullOrWhiteSpace($env:AVM_AZURE_LOCAL_CONSUMER_CONTEXT))
                if ($requiredTag -cne 'General' -and ($requiredTag -cne 'Azure Local' -or -not $hasConsumerContext)) {
                    throw [AvmConfigurationException]::new(
                        "Native Bicep e2e rejects reserved tag '$requiredTag': a supported, verified whole-lifecycle lease context is required. No registry fallback is invoked.")
                }
                if ($requiredTag -ceq 'Azure Local') {
                    if ($cases.Count -ne 1) {
                        throw [AvmConfigurationException]::new('A verified Azure Local consumer must select exactly one test case.')
                    }
                    if ($null -eq $azureLocalConsumer) {
                        $azureLocalConsumer = ConvertTo-AvmAzureLocalConsumerContext -Context (
                            ConvertFrom-AvmStrictJson -Json ([IO.File]::ReadAllText($env:AVM_AZURE_LOCAL_CONSUMER_CONTEXT)))
                    }
                    $testPath = [IO.Path]::GetRelativePath($cases[$index].ModuleRoot, $cases[$index].Path).Replace('\', '/')
                    if ($azureLocalConsumer.modulePath -cne $modulePath -or $azureLocalConsumer.testPath -cne $testPath -or
                        $azureLocalConsumer.subscriptionId -ine $SubscriptionId -or $azureLocalConsumer.tenantId -ine $TenantId) {
                        throw [AvmConfigurationException]::new('The Azure Local consumer does not match the selected case, subscription and tenant.')
                    }
                    if ($Phase -ne 'Complete') {
                        $pool = if ($TestSubscriptionIds) { $TestSubscriptionIds } else { $ci.PoolJson }
                        $reservedSubscriptions = @(ConvertFrom-AvmBicepTestSubscriptionPool -PoolJson $pool |
                                Where-Object { $_.Tag -ceq 'Azure Local' -and $_.SubscriptionId -ieq $SubscriptionId })
                        if ($reservedSubscriptions.Count -ne 1) {
                            throw [AvmConfigurationException]::new('The Azure Local consumer requires its exact subscription in the tagged test pool.')
                        }
                    }
                    $selectionOptions.RepositoryRoot = $repoRoot
                    $selectionOptions.ModulePath = $modulePath
                    $selectionOptions.PoolJson = ConvertTo-Json -InputObject @(@{
                            id = $SubscriptionId; name = 'Azure Local consumer'; tag = 'Azure Local'
                        }) -Compress
                }
                elseif ($null -ne $azureLocalConsumer) {
                    throw [AvmConfigurationException]::new('A recorded Azure Local consumer cannot resume as an unreserved case.')
                }
            }
            Select-AvmBicepWorkflowSubscription @selectionOptions
        }
    )
    $selection = $selections[0]
    if ($null -ne $state -and ($state['subscriptionId'] -ine $selection.SubscriptionId -or $state['tenantId'] -ine $TenantId)) {
        throw [AvmConfigurationException]::new('Completion state does not match the resolved subscription and tenant.')
    }
    if ($Phase -ne 'Complete' -and -not $PSBoundParameters.ContainsKey('Location')) {
        $Location = (Get-AvmBicepResourceLocation).Location
    }
    $Location = ($Location -replace '\s', '').ToLowerInvariant()
    if ($Location -cnotmatch '^[a-z0-9]+$') {
        throw [AvmConfigurationException]::new('Bicep e2e requires a valid Azure -Location for deployment metadata.')
    }
    if ($ResourceGroupPrefix -and ($ResourceGroupPrefix -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,56}$' -or
            $ResourceGroupPrefix.EndsWith('.'))) {
        throw [AvmConfigurationException]::new('Bicep e2e requires a safe -ResourceGroupPrefix of at most 57 characters.')
    }
    if ($ManagementGroupId -and ($ManagementGroupId -cnotmatch '^[A-Za-z0-9_().-]{1,90}$' -or
            $ManagementGroupId.EndsWith('.') -or $ManagementGroupId -in @('.', '..'))) {
        throw [AvmConfigurationException]::new('Bicep e2e -ManagementGroupId must be a safe group name, not an ARM resource ID.')
    }
    if ($SubscriptionCleanupManagementGroupId -and (
            $SubscriptionCleanupManagementGroupId -cnotmatch '^[A-Za-z0-9_().-]{1,90}$' -or
            $SubscriptionCleanupManagementGroupId.EndsWith('.') -or $SubscriptionCleanupManagementGroupId -in @('.', '..'))) {
        throw [AvmConfigurationException]::new('Bicep e2e -SubscriptionCleanupManagementGroupId must be a safe group name.')
    }
    $requirementsByModule = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($Phase -ne 'Complete') {
        foreach ($case in $cases) {
            if ($requirementsByModule.ContainsKey($case.ModuleRoot)) { continue }
            $caseContext = [pscustomobject]@{ Root = $case.ModuleRoot; Ecosystem = 'bicep' }
            $requirementsByModule.Add($case.ModuleRoot, [pscustomobject]@{
                    Features  = @(Get-AvmContextRequiredRegistration -Context $caseContext -Kind Feature)
                    Providers = @(Get-AvmContextRequiredRegistration -Context $caseContext -Kind Provider)
                })
        }
    }
    if (-not $PSCmdlet.ShouldProcess(
            "$($cases.Count) Bicep case(s) in the explicitly selected test targets", "Run Bicep e2e phase $Phase")) {
        return [pscustomobject]$result
    }
    if ($null -ne $azureLocalConsumer) {
        $protected = if ($null -ne $state) { $state['protectedResourceIds'] } else { $protectedResourceIds }
        Assert-AvmAzureLocalConsumer -Context $azureLocalConsumer -ProtectedResourceIds $protected
    }
    Assert-AvmBicepAzureDependency
    $az = Get-Command -Name az -CommandType Application -ErrorAction Stop | Select-Object -First 1
    if ($Phase -eq 'Complete') {
        $item = [pscustomobject]@{
            Case = $cases[0]; Scope = $state['case']['scope']
            AssertionFiles = [string[]]@(Get-AvmBicepE2eAssertionFile -CasePath $cases[0].Path)
        }
        $runs = @(Complete-AvmBicepTestCase -Item $item -StatePath $CleanupStatePath `
                -SubscriptionId $selection.SubscriptionId -TenantId $tenant -RepositoryRoot $repoRoot `
                -AzPath $az.Source -KeepResources:$KeepResources -Confirm:$false)
    }
    else {
        $retryPolicy = Get-AvmBicepRetryPolicy
        $DeploymentRetryLimit = [Math]::Min($DeploymentRetryLimit, $retryPolicy['limits']['deploymentAttempts'])
        $ValidationRetryLimit = [Math]::Min($ValidationRetryLimit, $retryPolicy['limits']['regionAttempts'])
        $bicep = Resolve-AvmTool -Name bicep -ModuleRoot $Context.Root -AllowPathFallback:$AllowPathFallback
        $result.BicepTool = "bicep/$($bicep.Version)"
        $runDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('avm-bicep-e2e-{0}' -f [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $runDirectory -ErrorAction Stop
        if (-not $IsWindows) {
            [System.IO.File]::SetUnixFileMode($runDirectory,
                [System.IO.UnixFileMode]::UserRead -bor [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
        }
        $prepared = [System.Collections.Generic.List[object]]::new()
        $runs = [System.Collections.Generic.List[object]]::new()
        try {
            for ($index = 0; $index -lt $cases.Count; $index++) {
                $case = $cases[$index]
                $subscription = $selections[$index]
                $requirements = $requirementsByModule[$case.ModuleRoot]
                if ($RequireResourceIsolation -and ($requirements.Features.Count -gt 0 -or $requirements.Providers.Count -gt 0)) {
                    throw [AvmConfigurationException]::new('Isolation cannot mutate shared feature/provider registration settings. Retain fallback until registration ownership is established.')
                }
                $runId = [guid]::NewGuid().ToString('N')
                $tokenMap = Get-AvmBicepTestTokenMap -Root $Context.Root -SubscriptionId $subscription.SubscriptionId `
                    -TenantId $TenantId -ManagementGroupId $ManagementGroupId -RunId $runId `
                    -TokenFile $TokenFile -Tokens $Tokens -DefaultTokens $ci.Tokens
                $tokenLocation = if ($tokenMap.ContainsKey('resourceLocation')) { $tokenMap['resourceLocation'] } else { '' }
                $null = $tokenMap.Remove('resourceLocation')
                $modulePath = if ($env:GITHUB_WORKSPACE) {
                    [IO.Path]::GetRelativePath($env:GITHUB_WORKSPACE, $case.ModuleRoot).Replace('\', '/')
                }
                else { [IO.Path]::GetRelativePath($Context.Root, $case.ModuleRoot).Replace('\', '/') }
                $originTags = Get-AvmTestResourceGroupTag `
                    -ModulePath $modulePath -TestName $case.RelativeDirectory
                $templatePath = Join-Path $runDirectory ("$index.json")
                $template = New-AvmBicepTestTemplate -SourcePath $case.Path -DestinationPath $templatePath `
                    -BicepPath $bicep.Path -Tokens $tokenMap -DeferTokens -OwnedGroupRunId $runId `
                    -SourceRoot $case.ModuleRoot -OriginTags $originTags -Confirm:$false
                $boundary = ''
                if ($RequireResourceIsolation) {
                    $boundary = Assert-AvmBicepResourceIsolationTemplate -Template $template.Template
                    if (Test-Path -LiteralPath (Join-Path (Split-Path $case.Path -Parent) 'post.ps1')) {
                        throw [AvmConfigurationException]::new('Isolation cannot establish ownership of an arbitrary post hook.')
                    }
                }
                if ($template.Scope -eq 'group' -and [string]::IsNullOrWhiteSpace($ResourceGroupPrefix)) {
                    throw [AvmConfigurationException]::new('Resource-group Bicep e2e cases require -ResourceGroupPrefix.')
                }
                if ($template.Scope -eq 'mg' -and [string]::IsNullOrWhiteSpace($ManagementGroupId)) {
                    throw [AvmConfigurationException]::new('Management-group Bicep e2e cases require -ManagementGroupId.')
                }
                $attemptInputs = [System.Collections.Generic.List[object]]::new()
                for ($namingIndex = 0; $namingIndex -lt $DeploymentRetryLimit; $namingIndex++) {
                    $namingId = if ($namingIndex -eq 0) { $runId } else { [guid]::NewGuid().ToString('N') }
                    $attemptTokens = if ($namingIndex -eq 0) { $tokenMap } else {
                        Get-AvmBicepTestTokenMap -Root $Context.Root -SubscriptionId $subscription.SubscriptionId `
                            -TenantId $TenantId -ManagementGroupId $ManagementGroupId -RunId $namingId `
                            -TokenFile $TokenFile -Tokens $Tokens -DefaultTokens $ci.Tokens
                    }
                    $null = $attemptTokens.Remove('resourceLocation')
                    $parameterPath = New-AvmBicepTestParameterFile -Root $Context.Root `
                        -DestinationPath (Join-Path $runDirectory ("$index-$namingIndex-parameters.json")) -Tokens $attemptTokens `
                        -ParameterFile $ParameterFile -DeferTokens -Confirm:$false
                    $nativeParameters = Get-AvmBicepNativeParameter -ParameterPath $parameterPath -Parameters $Parameters
                    $references = @{}
                    foreach ($key in @($nativeParameters.psbase.Keys)) {
                        if ($nativeParameters[$key] -is [hashtable] -and $nativeParameters[$key].ContainsKey('reference')) {
                            $references[$key] = $nativeParameters[$key]
                            $nativeParameters.Remove($key)
                        }
                    }
                    $attemptInputs.Add([pscustomobject]@{
                            NamingId = $namingId; Tokens = $attemptTokens; TemplateContent = $template.CompiledContent
                            Parameters = $nativeParameters; ReferenceParameters = $references
                        })
                }
                $resourceType = ''
                $metadataPath = Join-Path $case.ModuleRoot 'metadata.json'
                if (Test-Path -LiteralPath $metadataPath -PathType Leaf) {
                    $metadata = ConvertFrom-AvmMetadataJson -Json (Read-AvmMetadataJson -Path $metadataPath)
                    if (Test-AvmMetadataResourceType -CanonicalType ([string]$metadata['canonicalType'])) {
                        $resourceType = $metadata['canonicalType']
                    }
                    elseif ($metadata['canonicalType'] -cne 'helper' -and
                        (Get-AvmMetadataModuleType -Context $Context -Path $case.ModuleRoot -Metadata $metadata) -eq 'resource') {
                        throw [AvmConfigurationException]::new("Resource module metadata has an invalid canonicalType: $metadataPath")
                    }
                }
                $prepared.Add([pscustomobject]@{
                        Case = $case; Scope = $template.Scope; SubscriptionId = $subscription.SubscriptionId
                        RunId = $runId; TemplatePath = $templatePath; Template = $template.Template
                        TemplateContent   = [System.IO.File]::ReadAllText($templatePath)
                        Parameters = $attemptInputs[0].Parameters; ReferenceParameters = $attemptInputs[0].ReferenceParameters
                        AttemptInputs     = $attemptInputs.ToArray(); RetryPolicy = $retryPolicy
                        RequiredFeatures = $requirements.Features; RequiredProviders = $requirements.Providers
                        IsolationBoundary = $boundary
                        Tokens = $tokenMap; TokenResourceLocation = $tokenLocation; ResourceType = $resourceType
                        SourceHash        = Get-AvmBicepTestSourceHash -Case $case
                        AssertionFiles    = [string[]]@(Get-AvmBicepE2eAssertionFile -CasePath $case.Path)
                        OriginTags        = $originTags
                    })
            }
            $registeredFeatures = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $registeredProviders = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($item in $prepared) {
                $item.RequiredFeatures = @($item.RequiredFeatures | Where-Object {
                        -not $registeredFeatures.Contains("$($item.SubscriptionId):$($_.FullName)")
                    })
                $item.RequiredProviders = @($item.RequiredProviders | Where-Object {
                        -not $registeredProviders.Contains("$($item.SubscriptionId):$($_.FullName)")
                    })
                $run = Invoke-AvmBicepNativeTestCase -Item $item -TenantId $tenant -Location $Location `
                    -RepositoryRoot $repoRoot -AzPath $az.Source -CiInput $ci -ManagementGroupId $ManagementGroupId `
                    -SubscriptionCleanupManagementGroupId $SubscriptionCleanupManagementGroupId `
                    -ResourceGroupPrefix $ResourceGroupPrefix -ResourceLocation $ResourceLocation -StatePath $CleanupStatePath `
                    -ProtectedResourceIds $protectedResourceIds `
                    -AzureLocalConsumer $azureLocalConsumer `
                    -Phase $Phase -DeploymentRetryLimit $DeploymentRetryLimit -ValidationRetryLimit $ValidationRetryLimit `
                    -KeepResources:$KeepResources -Confirm:$false
                $runs.Add($run)
                if (-not @($run.Issues | Where-Object {
                            $_.Code -in @('avm.bicep.e2e-feature-registration-failed', 'avm.bicep.e2e-provider-registration-failed')
                        })) {
                    foreach ($requirement in $item.RequiredFeatures) {
                        $null = $registeredFeatures.Add("$($item.SubscriptionId):$($requirement.FullName)")
                    }
                    foreach ($requirement in $item.RequiredProviders) {
                        $null = $registeredProviders.Add("$($item.SubscriptionId):$($requirement.FullName)")
                    }
                }
            }
        }
        finally {
            foreach ($file in @(Get-ChildItem -LiteralPath $runDirectory -File -Force)) {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
            }
            Remove-Item -LiteralPath $runDirectory -Force -ErrorAction Stop
        }
    }
    $result.FilesProcessed = $runs.Count
    $result.RunsTotal = $runs.Count
    $result.RunsPassed = @($runs | Where-Object Status -EQ 'pass').Count
    $result.RunsFailed = @($runs | Where-Object { $_.Status -notin @('pass', 'skipped') }).Count
    $result.RunsSkipped = $cases.Count - $runs.Count + @($runs | Where-Object Status -EQ 'skipped').Count
    $result.AssertionResults = @($runs | ForEach-Object { $_.AssertionResults })
    $result.PostResults = @($runs | ForEach-Object { $_.PostResults })
    $result.CleanupPending = @($runs | ForEach-Object { $_.CleanupPending } | Select-Object -Unique)
    $result.CleanupStatePaths = @($runs | ForEach-Object { $_.StatePath })
    $result.CleanupDeferred = @($runs | Where-Object CleanupDeferred).Count -gt 0
    $result.Issues = @($runs | ForEach-Object { $_.Issues })
    $result.Status = if ($result.RunsFailed -gt 0 -or $result.RunsSkipped -gt 0) { 'fail' } else { 'pass' }
    return [pscustomobject]$result
}
