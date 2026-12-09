# Terraform lifecycle operations for the single repository state.

# Removes per-run artifacts from the Terraform module directory so each repo
# starts from a known-clean state. Skipped when the caller passes
# `-skipCleanup` to the sync script (useful for local debugging).
function Clear-TerraformWorkspace {
    param([string]$terraformModulePath)

    if (Test-Path -LiteralPath (Join-Path $terraformModulePath 'terraform.tfstate')) {
        throw [System.InvalidOperationException]::new('Local Terraform state exists. Preserve and inspect it; workspace cleanup must not delete state.')
    }
    if (Test-Path "$terraformModulePath/.terraform") {
        Remove-Item "$terraformModulePath/.terraform" -Recurse -Force
    }
    if (Test-Path "$terraformModulePath/terraform.tfvars.json") {
        Remove-Item "$terraformModulePath/terraform.tfvars.json" -Force
    }
    if (Test-Path "$terraformModulePath/.terraform.lock.hcl") {
        Remove-Item "$terraformModulePath/.terraform.lock.hcl" -Force
    }
    if (Test-Path "$terraformModulePath/imports.tf") {
        Remove-Item "$terraformModulePath/imports.tf" -Force
    }
}

function Resolve-RepositorySyncStateIdentity {
    param(
        [string]$TenantId,
        [string]$SubscriptionId,
        [string]$ClientId
    )

    $values = @($TenantId, $SubscriptionId, $ClientId)
    $configured = @($values | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($configured.Count -eq 0) {
        return $null
    }
    if ($configured.Count -ne 3) {
        throw [System.ArgumentException]::new(
            'Set all three state identity values (tenant, subscription, client), or leave all three unset.'
        )
    }
    foreach ($value in $values) {
        $id = [guid]::Empty
        if (-not [guid]::TryParse($value, [ref]$id) -or $id -eq [guid]::Empty) {
            throw [System.ArgumentException]::new('State identity values must be non-empty GUIDs.')
        }
    }

    return [pscustomobject]@{
        TenantId = ([guid]$TenantId).ToString()
        SubscriptionId = ([guid]$SubscriptionId).ToString()
        ClientId = ([guid]$ClientId).ToString()
    }
}

function Resolve-RepositorySyncStateConfiguration {
    param(
        [Parameter(Mandatory)]
        [hashtable]$Backend
    )

    $names = @('TenantId', 'SubscriptionId', 'ClientId', 'StorageAccountName', 'ContainerName')
    $configured = @($names | Where-Object { -not [string]::IsNullOrWhiteSpace($Backend[$_]) })
    if ($configured.Count -ne $names.Count) {
        throw [System.ArgumentException]::new(
            'Set all five backend identity and storage values (tenant, subscription, client, storage account, container).'
        )
    }
    $identity = Resolve-RepositorySyncStateIdentity `
        -TenantId $Backend.TenantId -SubscriptionId $Backend.SubscriptionId -ClientId $Backend.ClientId
    if ($Backend.StorageAccountName -cnotmatch '^[a-z0-9]{3,24}$') {
        throw [System.ArgumentException]::new('The state storage account must have 3-24 lowercase letters or digits.')
    }
    if ($Backend.ContainerName -cnotmatch '^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$' -or
        $Backend.ContainerName.Contains('--')) {
        throw [System.ArgumentException]::new('The state container must have 3-63 lowercase letters, digits, or single hyphens, with no leading or trailing hyphen.')
    }
    return [pscustomobject]@{
        TenantId = $identity.TenantId
        SubscriptionId = $identity.SubscriptionId
        ClientId = $identity.ClientId
        StorageAccountName = $Backend.StorageAccountName
        ContainerName = $Backend.ContainerName
    }
}

function Get-RepositorySyncTerraformEnvironment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [AllowNull()] [System.Collections.IDictionary] $Settings
    )

    $environment = @{
        TF_DATA_DIR = Join-Path $Root '.terraform'
        TF_IN_AUTOMATION = 'true'
        TF_INPUT = 'false'
        TF_WORKSPACE = 'default'
        TF_LOG = $null
        TF_LOG_CORE = $null
        TF_LOG_PROVIDER = $null
        TF_LOG_PATH = $null
        ARM_CLIENT_SECRET = $null
        ARM_CLIENT_CERTIFICATE_PATH = $null
        ARM_CLIENT_CERTIFICATE = $null
        ARM_CLIENT_CERTIFICATE_PASSWORD = $null
        ARM_ACCESS_KEY = $null
        ARM_SAS_TOKEN = $null
        ARM_OIDC_TOKEN = $null
        ARM_OIDC_TOKEN_FILE_PATH = $null
        ARM_USE_OIDC = 'true'
        ARM_USE_CLI = 'false'
        ARM_USE_MSI = 'false'
    }
    foreach ($name in @('TF_CLI_ARGS', 'TF_CLI_ARGS_init', 'TF_CLI_ARGS_plan', 'TF_CLI_ARGS_apply', 'TF_CLI_ARGS_show') +
        @([Environment]::GetEnvironmentVariables().Keys | Where-Object { $_ -clike 'TF_CLI_ARGS*' })) {
        $environment[$name] = $null
    }
    if ($null -ne $Settings) {
        $settings = Get-AvmBamiSettings -Values $Settings
        $environment.ARM_TENANT_ID = $settings['TEST_BAMI_TENANT_ID']
        $environment.ARM_SUBSCRIPTION_ID = $settings['TEST_BAMI_ADMIN_SUBSCRIPTION_ID']
        $environment.ARM_CLIENT_ID = $settings['TEST_BAMI_CONTROLLER_CLIENT_ID']
    }
    return $environment
}

function Invoke-RepositorySyncTerraform {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Parameter(Mandatory)] [string] $Root,
        [hashtable] $Environment = @{},
        [switch] $Json,
        [switch] $Capture,
        [switch] $Quiet,
        [switch] $StreamOutput,
        [hashtable] $LockRecovery = @{}
    )

    if ($Capture -and ($Json -or $Quiet -or $StreamOutput)) {
        throw [System.ArgumentException]::new('Capture cannot be combined with JSON parsing, quiet, or streaming output.')
    }
    if ($StreamOutput -and ($Json -or $Quiet -or ($Arguments -cmatch '^-{1,2}json(?:=|$)'))) {
        throw [System.ArgumentException]::new('Streaming requires visible human-readable Terraform output, not Quiet or JSON output.')
    }
    $options = @{}
    if ($StreamOutput) {
        $protectLog = ${function:Protect-RepositorySyncLogText}
        $options.OnOutputLine = {
            param([string] $Line)
            Write-Information (& $protectLog -Text $Line -Environment $Environment) -InformationAction Continue
        }.GetNewClosure()
    }
    if (-not $Json -and -not $Capture -and -not $Quiet) {
        Write-Information "Running Terraform $($Arguments[0])..." -InformationAction Continue
    }
    $mutatesState = $Arguments[0] -cin @('plan', 'apply') -or
        ($Arguments.Count -gt 1 -and $Arguments[0] -ceq 'state' -and $Arguments[1] -ceq 'rm')
    if ($LockRecovery.Count -gt 0 -and $mutatesState) {
        try {
            if (-not (Clear-TerraformStateLock @LockRecovery -workingDirectory $Root -environment $Environment -Confirm:$false)) {
                throw [System.InvalidOperationException]::new('State-lock preflight was declined.')
            }
        }
        catch {
            $detail = Protect-RepositorySyncLogText -Text $_.Exception.Message -Environment $Environment
            throw [System.InvalidOperationException]::new("State-lock preflight failed; Terraform $($Arguments[0]) was not started. $detail")
        }
    }
    try {
        $result = Invoke-RepositorySyncProcess -Command terraform -Arguments $Arguments `
            -WorkingDirectory $Root -EnvVars $Environment -TimeoutSec 1800 @options
    }
    catch [System.TimeoutException] {
        $message = "Terraform $($Arguments[0]) timed out; the child process was stopped. Inspect state ownership before retrying an interrupted apply."
        if (-not $Json -and -not $Capture -and -not $Quiet) {
            $message += "`n" + (Protect-RepositorySyncLogText -Text (@(
                $_.Exception.Data['StdOut'], $_.Exception.Data['StdErr']
            ) -join "`n") -Environment $Environment)
        }
        throw [System.TimeoutException]::new($message)
    }
    if ($result.ExitCode -ne 0) {
        $message = "Terraform $($Arguments[0]) failed (exit code $($result.ExitCode)); no automatic retry was attempted."
        if (-not $Json -and -not $Capture) {
            $message += "`n" + (Protect-RepositorySyncLogText -Text (@($result.StdOut, $result.StdErr) -join "`n") -Environment $Environment)
        }
        $exception = [System.InvalidOperationException]::new($message)
        $exception.Data['ExitCode'] = $result.ExitCode
        throw $exception
    }
    if ($Json) {
        try {
            $document = ConvertFrom-Json -InputObject $result.StdOut -AsHashtable -Depth 100 -ErrorAction Stop
        }
        catch {
            throw [System.IO.InvalidDataException]::new('Terraform returned invalid plan JSON; raw plan data is not logged.')
        }
        if ($document -isnot [System.Collections.IDictionary]) {
            throw [System.IO.InvalidDataException]::new('Terraform must return one plan JSON object.')
        }
        return $document
    }
    if ($Capture) { return $result.StdOut }
    if ($Quiet -or $StreamOutput) { return }
    foreach ($text in @($result.StdOut, $result.StdErr)) {
        if (-not [string]::IsNullOrWhiteSpace($text)) {
            Write-Information (Protect-RepositorySyncLogText -Text $text -Environment $Environment) -InformationAction Continue
        }
    }
}

function Get-RepositorySyncBamiStateRotation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $State,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings,
        [Parameter(Mandatory)] [ValidateSet('Repository', 'Bicep')] [string] $Kind
    )

    $values = $State['values']
    $root = if ($values -is [System.Collections.IDictionary]) { $values['root_module'] } else { $null }
    if ($null -eq $root) {
        return [pscustomobject]@{ Rotated = $false; Addresses = @() }
    }
    if ($root -isnot [System.Collections.IDictionary]) {
        throw [System.IO.InvalidDataException]::new('Terraform state contains an invalid root module.')
    }
    $modules = [System.Collections.Generic.List[System.Collections.IDictionary]]::new()
    $visit = {
        param([System.Collections.IDictionary] $Module)
        if ($Module['child_modules'] -isnot [System.Collections.IList]) { return }
        foreach ($child in $Module['child_modules']) {
            if ($child -isnot [System.Collections.IDictionary] -or $child['address'] -isnot [string]) {
                throw [System.IO.InvalidDataException]::new('Terraform state contains an incomplete child module.')
            }
            $modules.Add($child)
            & $visit $child
        }
    }
    & $visit $root

    $selectedModules = @($modules | Where-Object {
        if ($Kind -ceq 'Repository') { $_['address'] -ceq 'module.bami[0]' }
        else { $_['address'] -cmatch '^module\.bicep\["[^"]+"\]$' }
    })
    $contexts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($module in $selectedModules) {
        $resources = $module['resources']
        if ($resources -isnot [System.Collections.IList]) { continue }
        foreach ($resource in $resources) {
            if ($resource -isnot [System.Collections.IDictionary] -or
                $resource['mode'] -notin @('managed', 'data') -or $resource['type'] -cne 'azapi_resource' -or
                $resource['address'] -isnot [string] -or
                $resource['address'] -cnotmatch '\.(?:azapi_resource\.identity|data\.azapi_resource\.existing_identity)(?:\[0\])?$') {
                continue
            }
            $identity = $resource['values']
            $properties = if ($identity -is [System.Collections.IDictionary] -and
                $identity['output'] -is [System.Collections.IDictionary]) {
                $identity['output']['properties']
            }
            else {
                $null
            }
            $tenant = [guid]::Empty
            $subscription = [guid]::Empty
            $match = [regex]::Match(
                [string]$identity['parent_id'],
                '^/subscriptions/([0-9a-fA-F-]{36})/resourceGroups/',
                [Text.RegularExpressions.RegexOptions]::IgnoreCase
            )
            if ($properties -isnot [System.Collections.IDictionary] -or
                -not [guid]::TryParseExact([string]$properties['tenantId'], 'D', [ref]$tenant) -or
                $tenant -eq [guid]::Empty -or -not $match.Success -or
                -not [guid]::TryParseExact($match.Groups[1].Value, 'D', [ref]$subscription) -or
                $subscription -eq [guid]::Empty) {
                throw [System.IO.InvalidDataException]::new('BAMI identity state lacks verifiable tenant and subscription ownership.')
            }
            $null = $contexts.Add("$tenant|$subscription")
        }
    }
    if ($contexts.Count -eq 0) {
        return [pscustomobject]@{ Rotated = $false; Addresses = @() }
    }
    $current = "$($Settings['TEST_BAMI_TENANT_ID'])|$($Settings['TEST_BAMI_ADMIN_SUBSCRIPTION_ID'])"
    $hasCurrent = $contexts.Contains($current)
    if ($hasCurrent -and $contexts.Count -ne 1) {
        throw [System.InvalidOperationException]::new(
            'BAMI state mixes current and previous tenant ownership; refusing an ambiguous automatic state forget.'
        )
    }
    if ($hasCurrent) {
        return [pscustomobject]@{ Rotated = $false; Addresses = @() }
    }
    if ($contexts.Count -ne 1) {
        throw [System.InvalidOperationException]::new(
            'BAMI state contains identities from multiple previous tenants; refusing an ambiguous automatic state forget.'
        )
    }
    return [pscustomobject]@{
        Rotated = $true
        Addresses = @($selectedModules | ForEach-Object { $_['address'] } | Sort-Object -Unique)
    }
}

function Save-RepositorySyncTerraformStateBackup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [hashtable] $Environment,
        [Parameter(Mandatory)] [object] $Backend,
        [Parameter(Mandatory)] [string] $BlobName
    )

    $state = Invoke-RepositorySyncTerraform -Root $Root -Environment $Environment -Capture `
        -Arguments @('state', 'pull')
    try {
        $document = ConvertFrom-Json -InputObject $state -AsHashtable -Depth 100 -ErrorAction Stop
    }
    catch {
        throw [System.IO.InvalidDataException]::new('Pulled Terraform state is not valid JSON; rotation was not started.')
    }
    if ($document -isnot [System.Collections.IDictionary] -or -not $document.Contains('lineage') -or
        -not $document.Contains('serial') -or $document['resources'] -isnot [System.Collections.IList]) {
        throw [System.IO.InvalidDataException]::new('Pulled Terraform state lacks the required state identity and resources.')
    }
    $timestamp = [DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ', [Globalization.CultureInfo]::InvariantCulture)
    $backupName = "$BlobName.bami-rotation-$timestamp"
    $path = Join-Path $Root (".bami-state-backup-$timestamp-" + [guid]::NewGuid().ToString('N') + '.tfstate')
    try {
        [IO.File]::WriteAllText($path, $state, [Text.UTF8Encoding]::new($false))
        $result = Invoke-RepositorySyncProcess -Command az -Arguments @(
            'storage', 'blob', 'upload', '--account-name', $Backend.StorageAccountName,
            '--container-name', $Backend.ContainerName, '--name', $backupName,
            '--file', $path, '--auth-mode', 'login', '--subscription', $Backend.SubscriptionId,
            '--overwrite', 'false', '--only-show-errors', '--output', 'none'
        ) -WorkingDirectory $Root -EnvVars $Environment -TimeoutSec 300
        if ($result.ExitCode -ne 0) {
            $detail = Protect-RepositorySyncLogText -Text $result.StdErr -Environment $Environment
            throw [System.InvalidOperationException]::new(
                "Terraform state backup upload failed (exit code $($result.ExitCode)); state was not forgotten. $detail"
            )
        }
    }
    finally {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        }
    }
    return $backupName
}

function Invoke-RepositorySyncBamiStateRotation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings,
        [Parameter(Mandatory)] [object] $Backend,
        [Parameter(Mandatory)] [string] $BlobName,
        [Parameter(Mandatory)] [ValidateSet('Repository', 'Bicep')] [string] $Kind,
        [Parameter(Mandatory)] [hashtable] $Environment,
        [hashtable] $LockRecovery = @{},
        [switch] $RefuseRotation
    )

    $state = Invoke-RepositorySyncTerraform -Root $Root -Environment $Environment `
        -Arguments @('show', '-json') -Json
    $rotation = Get-RepositorySyncBamiStateRotation -State $state -Settings $Settings -Kind $Kind
    if (-not $rotation.Rotated) { return $false }
    if ($RefuseRotation) {
        throw [System.InvalidOperationException]::new('Example cutover cannot rotate BAMI state.')
    }
    if ($rotation.Addresses.Count -eq 0) {
        throw [System.InvalidOperationException]::new('BAMI rotation was detected without a state address to forget.')
    }
    $backupName = Save-RepositorySyncTerraformStateBackup `
        -Root $Root -Environment $Environment -Backend $Backend -BlobName $BlobName
    foreach ($address in $rotation.Addresses) {
        Invoke-RepositorySyncTerraform -Root $Root -Environment $Environment -LockRecovery $LockRecovery -Quiet `
            -Arguments @('state', 'rm', $address)
    }
    Write-Information "Forgot BAMI state after tenant rotation; original state backed up as '$backupName'." -InformationAction Continue
    return $true
}

function Invoke-TerraformInit {
    param(
        [string]$terraformModulePath,
        [bool]$repositoryCreationModeEnabled,
        [string]$repoId,
        [string]$orgAndRepoName,
        [string]$stateStorageAccountName,
        [string]$stateContainerName,
        [string]$stateTenantId,
        [string]$stateSubscriptionId,
        [string]$stateClientId,
        [array]$issueLog,
        [hashtable]$environment = @{}
    )

    if ($repositoryCreationModeEnabled) {
        Set-Content -LiteralPath (Join-Path $terraformModulePath 'backend_override.tf') -Encoding utf8NoBOM -Value @"
terraform {
    backend "local" {}
}
"@

        $initArguments = @('init', '-upgrade', '-input=false', '-no-color')
    } else {
        foreach ($name in @('backend_override.tf', 'terraform.tfstate')) {
            if (Test-Path -LiteralPath (Join-Path $terraformModulePath $name)) {
                throw [System.InvalidOperationException]::new("Normal sync cannot use a workspace containing '$name'. Preserve and inspect the local bootstrap before continuing.")
            }
        }
        $state = Resolve-RepositorySyncStateConfiguration -Backend @{
            TenantId = $stateTenantId
            SubscriptionId = $stateSubscriptionId
            ClientId = $stateClientId
            StorageAccountName = $stateStorageAccountName
            ContainerName = $stateContainerName
        }
        $initArguments = @(
            'init', '-upgrade', '-input=false', '-no-color', '-reconfigure',
            "-backend-config=storage_account_name=$($state.StorageAccountName)",
            "-backend-config=container_name=$($state.ContainerName)",
            "-backend-config=key=$repoId.tfstate",
            "-backend-config=tenant_id=$($state.TenantId)",
            "-backend-config=subscription_id=$($state.SubscriptionId)",
            "-backend-config=client_id=$($state.ClientId)",
            "-backend-config=use_azuread_auth=true",
            "-backend-config=use_oidc=true",
            "-backend-config=use_cli=false",
            "-backend-config=use_msi=false",
            "-backend-config=lookup_blob_endpoint=false"
        )
    }
    Invoke-RepositorySyncTerraform -Arguments $initArguments -Root $terraformModulePath -Environment $environment
    return $issueLog
}

function Assert-RepositorySyncExampleCutoverPlan {
    param(
        [System.Collections.IDictionary] $Plan,
        [hashtable] $Imports,
        [bool] $PlanOnly,
        [string[]] $Revisions,
        [string] $ApprovedHash
    )

    $expected = @{}
    foreach ($key in $Imports.Keys) {
        $expected["module.bami[0].azapi_resource.federated_credentials[`"$key`"]"] = $Imports[$key]
    }
    $found = 0
    $imported = 0
    $deltas = @(
        foreach ($resource in $Plan['resource_changes']) {
            if ($resource['mode'] -cne 'managed') { continue }
            $address = $resource['address']
            $change = $resource['change']
            $import = $change['importing']
            $noOp = @($change['actions']).Count -eq 1 -and $change['actions'][0] -ceq 'no-op'
            if ($resource['previous_address'] -or $resource['deposed']) {
                throw [System.InvalidOperationException]::new("Example cutover cannot move or reconcile deposed state at '$address'.")
            }
            if ($expected.ContainsKey($address)) {
                $id = $expected[$address]
                $resourceId = $id.Split('?')[0]
                if (-not $noOp -or $change['after'] -isnot [System.Collections.IDictionary] -or
                    $change['after']['id'] -ine $resourceId -or
                    ($null -ne $import -and $import['id'] -cne $id) -or
                    ($null -eq $import -and ($change['before'] -isnot [System.Collections.IDictionary] -or
                        $change['before']['id'] -ine $resourceId))) {
                    throw [System.InvalidOperationException]::new("Example cutover requires the unchanged expected FIC at '$address'.")
                }
                $found++
            }
            elseif ($null -ne $import -or (-not $noOp -and -not $address.StartsWith('module.github.', [StringComparison]::Ordinal))) {
                throw [System.InvalidOperationException]::new("Example cutover plan contains an unexpected import or non-GitHub write at '$address'.")
            }
            if ($null -ne $import) { $imported++ }
            if (-not $noOp -or $null -ne $import) { $resource }
        }
    )
    if ($expected.Count -ne 2 -or $found -ne 2 -or ($imported -ne 2 -and (-not $PlanOnly -or $imported -ne 0))) {
        throw [System.InvalidOperationException]::new('Example cutover apply requires two no-op imports; verification allows two already-bound FICs only in plan mode.')
    }
    $evidence = [ordered]@{ revisions = $Revisions; changes = @($deltas | Sort-Object { $_['address'] }) }
    $json = ConvertTo-Json -InputObject $evidence -Depth 100 -Compress
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($json))).ToLowerInvariant()
    if (-not $PlanOnly -and $hash -cne $ApprovedHash) {
        throw [System.InvalidOperationException]::new('Example cutover saved plan does not match the approved preview.')
    }
    Write-Information "Example cutover plan fingerprint: $hash" -InformationAction Continue
}

function Invoke-TerraformPlanAndApply {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$terraformModulePath,
        [string]$repoId,
        [string]$orgAndRepoName,
        [bool]$planOnly,
        [string[]]$resourceTypesThatCannotBeDestroyed,
        [string]$stateStorageAccountName,
        [string]$stateContainerName,
        [string]$stateSubscriptionId,
        [string]$stateTenantId,
        [string]$stateClientId,
        [array]$issueLog,
        [hashtable]$environment = @{},
        [AllowNull()] [System.Collections.IDictionary] $bamiSettings,
        [AllowNull()] [object] $repository,
        [string] $repositorySyncRepositoryId,
        [string[]] $entraGroupNames = @(),
        [AllowNull()] [System.Collections.IDictionary] $existingIdentity,
        [string] $jobWorkflowPath,
        [hashtable] $exampleCutoverFederationImports,
        [string[]] $exampleCutoverRevisions,
        [string] $exampleCutoverApprovedHash
    )

    if (-not $PSCmdlet.ShouldProcess($orgAndRepoName, 'Plan repository configuration and test identity')) {
        return $issueLog
    }
    $lockRecovery = @{}
    if (@($stateStorageAccountName, $stateContainerName, $stateSubscriptionId, $stateTenantId, $stateClientId) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) {
        $lockRecovery = @{
            storageAccountName = $stateStorageAccountName
            containerName = $stateContainerName
            subscriptionId = $stateSubscriptionId
            tenantId = $stateTenantId
            clientId = $stateClientId
            blobName = "$repoId.tfstate"
            repository = $orgAndRepoName
        }
    }
    $planPath = Join-Path $terraformModulePath "$repoId.tfplan"
    $exampleCutover = $null -ne $exampleCutoverFederationImports
    if ($exampleCutover -and ($lockRecovery.Count -eq 0 -or $null -eq $bamiSettings -or
            $exampleCutoverRevisions.Count -ne 2 -or @($exampleCutoverRevisions -cnotmatch '^[0-9a-f]{40}$').Count -gt 0 -or
            (-not $planOnly -and $exampleCutoverApprovedHash -cnotmatch '^[0-9a-f]{64}$'))) {
        throw [System.InvalidOperationException]::new('Example cutover requires the verified backend, both checked-out commit SHAs and an approved fingerprint for apply.')
    }
    if ($null -ne $bamiSettings -and $lockRecovery.Count -gt 0) {
        $null = Invoke-RepositorySyncBamiStateRotation `
            -Root $terraformModulePath -Settings $bamiSettings `
            -Backend ([pscustomobject]$lockRecovery) -BlobName "$repoId.tfstate" -Kind Repository `
            -Environment $environment -LockRecovery $lockRecovery -RefuseRotation:$exampleCutover
    }
    if ($exampleCutover) { $lockRecovery = @{} }
    Invoke-RepositorySyncTerraform -Root $terraformModulePath -Environment $environment -LockRecovery $lockRecovery -Arguments @(
        'plan', '-input=false', '-no-color', '-lock-timeout=5m', "-out=$planPath"
    )
    $plan = Invoke-RepositorySyncTerraform -Root $terraformModulePath -Environment $environment `
        -Arguments @('show', '-json', $planPath) -Json
    Assert-AvmRepositorySyncPlan -Plan $plan -Settings $bamiSettings -Repository $repository `
        -RepositorySyncRepositoryId $repositorySyncRepositoryId -EntraGroupNames $entraGroupNames `
        -ExistingIdentity $existingIdentity `
        -JobWorkflowPath $jobWorkflowPath `
        -ResourceTypesThatCannotBeDestroyed $resourceTypesThatCannotBeDestroyed
    if ($exampleCutover) {
        Assert-RepositorySyncExampleCutoverPlan -Plan $plan -Imports $exampleCutoverFederationImports `
            -PlanOnly $planOnly -Revisions $exampleCutoverRevisions -ApprovedHash $exampleCutoverApprovedHash
    }
    if (-not $planOnly -and $PSCmdlet.ShouldProcess($orgAndRepoName, 'Apply the verified saved repository plan')) {
        Invoke-RepositorySyncTerraform -Root $terraformModulePath -Environment $environment -LockRecovery $lockRecovery -Arguments @(
            'apply', '-input=false', '-no-color', '-lock-timeout=5m', $planPath
        )
    }
    return $issueLog
}
