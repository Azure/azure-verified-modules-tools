function New-AvmBicepNativeDeployment {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $State,
        [Parameter(Mandatory)] [string] $StatePath,
        [Parameter(Mandatory)] [hashtable] $DeploymentInput,
        [ValidateRange(1, 3)] [int] $Attempt = 1,
        [ValidateSet('Initial', 'InPlace', 'Fresh')] [string] $Mode = 'Initial',
        [string] $NamingId,
        [string] $ResourceLocation,
        [AllowEmptyCollection()] [string[]] $SensitiveValues = @(),
        [switch] $ClassifyRetry,
        [switch] $ShowProgress,
        [ValidateScript({ $_.Kind -eq [System.DateTimeKind]::Utc })]
        [datetime] $RecoveryDeadlineUtc
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $name = $DeploymentInput['DeploymentName']
    if (-not $name) { $name = 'avm-e2e-{0}-t{1}' -f $State['runId'], $Attempt }
    $id = Get-AvmBicepScopedDeploymentId -Scope $DeploymentInput.Scope -SubscriptionId $State['subscriptionId'] `
        -DeploymentName $name -ResourceGroupName $DeploymentInput['ResourceGroupName'] `
        -ManagementGroupId $DeploymentInput['ManagementGroupId']
    if (-not $PSCmdlet.ShouldProcess($id, 'Record and submit Bicep test deployment')) {
        return [pscustomobject]@{ Status = 'skipped'; DeploymentName = $name; DeploymentId = $id; Outputs = @{} }
    }
    if ($State.Contains('azureLocalConsumer')) {
        Assert-AvmAzureLocalCleanupBoundary -State $State
        Assert-AvmAzureLocalConsumer -Context $State['azureLocalConsumer'] -ProtectedResourceIds $State['protectedResourceIds']
    }
    $inputOptions = $DeploymentInput.Clone()
    $inputOptions.DeploymentName = $name
    $observationOptions = @{}
    if ($PSBoundParameters.ContainsKey('RecoveryDeadlineUtc')) { $observationOptions.RecoveryDeadlineUtc = $RecoveryDeadlineUtc }
    if ($DeploymentInput.Scope -in @('mg', 'sub') -or $ShowProgress) {
        $submissionProfile = Get-AzContext -ErrorAction Stop
        $tenant = Get-AvmPropertyValue -InputObject $submissionProfile -Name 'Tenant'
        $tenantId = Get-AvmPropertyValue -InputObject $tenant -Name 'Id' -NoEnumerate
        if ($tenantId -isnot [string] -or [string]::IsNullOrWhiteSpace($tenantId)) {
            throw [AvmConfigurationException]::new('Submission requires an authenticated Azure tenant context.')
        }
        $inputOptions.DefaultProfile = $submissionProfile
        $observationOptions.DefaultProfile = $submissionProfile
    }
    $entries = @($State['deployments'] | Where-Object { $_['id'] -ieq $id })
    if ($Mode -eq 'InPlace') {
        if ($entries.Count -ne 1 -or $entries[0]['status'] -cne 'Failed') {
            throw [AvmConfigurationException]::new('An in-place retry requires the exact previously failed deployment.')
        }
    }
    elseif ($entries.Count -ne 0) {
        throw [AvmConfigurationException]::new('A fresh deployment identity was already recorded.')
    }
    $regionalWhatIfFailure = $null
    if ($ShowProgress) {
        $whatIfFailure = Write-AvmBicepWhatIf -DeploymentInput $inputOptions -SensitiveValues $SensitiveValues
        if ($whatIfFailure -is [System.Management.Automation.ErrorRecord] -and $ClassifyRetry) {
            $whatIfResponse = Get-AvmBicepErrorResponse -ErrorRecord $whatIfFailure
            if ((Get-AvmBicepDeploymentErrorKind -ErrorRecord $whatIfFailure) -eq 'Other' -and
                $null -ne $whatIfResponse -and
                $DeploymentInput.MetadataLocation -is [string] -and
                -not [string]::IsNullOrWhiteSpace($DeploymentInput.MetadataLocation) -and
                (Test-AvmBicepRetryErrorNode -Node $whatIfResponse -RetryKind Regional `
                    -SubscriptionId $State['subscriptionId'] -ResourceLocation $DeploymentInput.MetadataLocation)) {
                $regionalWhatIfFailure = $whatIfFailure
            }
        }
    }
    if ($Mode -eq 'InPlace') {
        $entry = $entries[0]
        $entry['status'] = 'Attempted'
        $entry['preflightRejected'] = $false
    }
    else {
        $entry = @{ id = $id; status = 'Attempted'; preflightRejected = $false }
        $State['deployments'] = @($State['deployments']) + @($entry)
    }
    if ($State.Contains('attempts')) {
        $State['case']['resourceGroupName'] = [string]$DeploymentInput['ResourceGroupName']
        $State['attempts'] = @($State['attempts']) + @([ordered]@{
                number = $Attempt; mode = $Mode; namingId = $NamingId; deploymentId = $id
                resourceGroupName = [string]$DeploymentInput['ResourceGroupName']; resourceLocation = $ResourceLocation
            })
    }
    Save-AvmBicepCleanupState -State $State -Path $StatePath -Confirm:$false
    $failure = $null
    $recoveryFailure = $null
    $kind = 'Other'
    $outputs = $null
    $submissionReturned = $false
    $failureQueryAllowed = $false
    $recoveredFailure = $false
    $notSubmitted = $false
    $rejectedRetryKind = 'None'
    $rejectedRegion = $null
    $submissionState = [hashtable]::Synchronized(@{ Invoked = $false })
    $observed = @{}
    $progressOptions = @{ DeploymentId = $id; Observed = $observed; SensitiveValues = $SensitiveValues }
    if ($inputOptions.ContainsKey('DefaultProfile')) { $progressOptions.DefaultProfile = $inputOptions.DefaultProfile }
    if ($null -ne $regionalWhatIfFailure) {
        $entry['status'] = if ($Mode -eq 'InPlace') { 'Failed' } else { 'NotSubmitted' }
        $notSubmitted = $true
        $rejectedRetryKind = 'Regional'
        $rejectedRegion = $DeploymentInput.MetadataLocation
        Save-AvmBicepCleanupState -State $State -Path $StatePath -Confirm:$false
        return [pscustomobject]@{
            Status = 'fail'; DeploymentName = $name; DeploymentId = $id; Outputs = @{}; Attempt = $Attempt
            RetryMode = 'Fresh'; ErrorKind = 'Other'; Outcome = 'NotSubmitted'
            RejectedRegion = $rejectedRegion
            ErrorRecord = $regionalWhatIfFailure; RecoveryErrorRecord = $null
        }
    }
    try {
        if ($ShowProgress) {
            $command = switch ($DeploymentInput.Scope) {
                'group' { 'New-AzResourceGroupDeployment' }
                'sub' { 'New-AzSubscriptionDeployment' }
                'mg' { 'New-AzManagementGroupDeployment' }
                'tenant' { 'New-AzTenantDeployment' }
            }
            Write-AvmLog -Level Info -Message (
                "Starting $command for deployment '$name' at '$($DeploymentInput.Scope)' scope with template " +
                "'$($DeploymentInput.TemplatePath)' and location '$($DeploymentInput.MetadataLocation)'. Template parameter values are not logged.")
            $azureModulePaths = @(Get-AvmBicepAzModuleManifest)
            $job = Start-AvmBicepNativeDeploymentJob -ModulePath $ExecutionContext.SessionState.Module.Path `
                -DeploymentInput $inputOptions -AzureModulePaths $azureModulePaths -SubmissionState $submissionState -Confirm:$false
            if ($job -isnot [System.Management.Automation.Job]) {
                throw [AvmProcessException]::new('Azure deployment did not return an asynchronous job.')
            }
            try {
                Write-AvmLog -Level Info -Message "Polling resource states with Invoke-AzRestMethod GET for deployment '$id'."
                while ($job.State -in @('NotStarted', 'Running')) {
                    Write-AvmBicepDeploymentProgress @progressOptions
                    $null = Wait-Job -Job $job -Timeout 10
                }
                Write-AvmBicepDeploymentProgress @progressOptions
                if ($job.State -in @('Stopping', 'Stopped')) {
                    throw [System.OperationCanceledException]::new('Azure deployment job was stopped.')
                }
                $response = Receive-Job -Job $job -ErrorAction Stop
                if ($job.State -ne 'Completed') {
                    $reason = $job.JobStateInfo.Reason
                    if ($null -ne $reason) { throw $reason }
                    throw [AvmProcessException]::new("Azure deployment job ended in state '$($job.State)'.")
                }
            }
            finally {
                if ($job.State -in @('Running', 'NotStarted')) { Stop-Job -Job $job -ErrorAction Continue }
                Remove-Job -Job $job -Force -ErrorAction Continue
            }
        }
        else {
            $response = Invoke-AvmBicepNativeArmOperation @inputOptions -Operation Create -Confirm:$false
        }
        $submissionReturned = $true
        if ($null -eq $response -or $response -is [System.Collections.IList] -or
            (Get-AvmPropertyValue -InputObject $response -Name 'Id' -NoEnumerate) -isnot [string] -or
            (Get-AvmPropertyValue -InputObject $response -Name 'Id' -NoEnumerate) -ine $id -or
            $null -ne (Get-AvmPropertyValue -InputObject $response -Name 'Error' -NoEnumerate)) {
            throw [AvmProcessException]::new('The native deployment response did not identify the recorded deployment.')
        }
        $provisioningState = Get-AvmPropertyValue -InputObject $response -Name 'ProvisioningState' -NoEnumerate
        $entry['status'] = if ($provisioningState -is [string] -and $provisioningState -cin @('Succeeded', 'Failed')) {
            $provisioningState
        }
        else { 'Unknown' }
        $outputs = Get-AvmPropertyValue -InputObject $response -Name 'Outputs' -NoEnumerate
        if ($null -ne $outputs -and $outputs -isnot [System.Collections.IDictionary]) {
            throw [AvmProcessException]::new('The native deployment returned invalid outputs.')
        }
    }
    catch {
        $failure = $_
        $kind = Get-AvmBicepDeploymentErrorKind -ErrorRecord $_
        $notSubmitted = $ShowProgress -and -not $submissionState['Invoked']
        $failedPattern = "^(?:\d{2}:\d{2}:\d{2} - )?The deployment '$([regex]::Escape($name))' failed with error\(s\)\. " +
        '(?:Showing \d+ out of \d+ error\(s\)\. Status Message: (?:(?!\(Code:)[^\r\n])* )?\(Code: DeploymentFailed\)(?:\s|$)'
        if ($notSubmitted) {
            $entry['status'] = if ($Mode -eq 'InPlace') { 'Failed' } else { 'NotSubmitted' }
            Write-AvmLog -Level Warning -Message "Deployment attempt '$name' was not submitted; the Azure deployment command was not invoked."
        }
        elseif (Test-AvmBicepDeploymentPreflightRejection -ErrorRecord $_ -DeploymentName $name) {
            $entry['status'] = 'Rejected'
            $entry['preflightRejected'] = $true
        }
        elseif (-not $submissionReturned -and $kind -eq 'Other' -and $_.Exception.Message -cmatch $failedPattern) {
            $entry['status'] = 'Failed'
        }
        else { $entry['status'] = 'Unknown' }
        if ($entry['status'] -eq 'Unknown' -and -not $submissionReturned -and $kind -eq 'Other') {
            try {
                $rejectionOptions = @{
                    DeploymentId = $id; Failure = $_; SubscriptionId = $State['subscriptionId']
                    ResourceLocation = $DeploymentInput.MetadataLocation
                }
                if ($inputOptions.ContainsKey('DefaultProfile')) {
                    $rejectionOptions.DefaultProfile = $inputOptions.DefaultProfile
                }
                $rejection = Get-AvmBicepRejectedSubmissionResult @rejectionOptions
                if ($rejection.ConfirmedAbsent) {
                    $notSubmitted = $true
                    $entry['status'] = 'NotSubmitted'
                    $rejectedRetryKind = $rejection.RetryKind
                    $rejectedRegion = $DeploymentInput.MetadataLocation
                    Write-AvmLog -Level Warning -Message (
                        "Deployment attempt '$name' was not submitted; Azure rejected it and the deployment is confirmed absent."
                    )
                }
            }
            catch {
                $recoveryFailure = $_
                $detail = Protect-AvmBicepDiagnosticText -Text $_.Exception.Message -SensitiveValues $SensitiveValues
                Write-AvmLog -Level Warning -Message (
                    "Submission absence for '$name' could not be confirmed: $detail Outcome remains unknown."
                )
            }
        }
        $failureQueryAllowed = -not $notSubmitted -and -not $submissionReturned -and $kind -eq 'Other' -and -not $entry['preflightRejected']
        if ($kind -eq 'Cancellation') {
            Save-AvmBicepCleanupState -State $State -Path $StatePath -Confirm:$false
            throw
        }
        $canObserve = Test-AvmBicepRetryErrorRecord -ErrorRecord $_ -Kind MetadataTimeout
        if (-not $notSubmitted -and -not $submissionReturned -and $kind -eq 'Transport') {
            $canObserve = Test-AvmBicepRetryErrorRecord -ErrorRecord $_ -Kind SubmissionTransport
        }
        if (-not $notSubmitted -and -not $submissionReturned -and $DeploymentInput.Scope -in @('sub', 'mg') -and
            $kind -eq 'Forbidden') { $canObserve = $true }
        if (-not $notSubmitted -and -not $submissionReturned -and $DeploymentInput.Scope -eq 'sub' -and $kind -eq 'Other') {
            $canObserve = Test-AvmBicepNestedDeploymentReadFailure -ErrorRecord $_ -DeploymentId $id -DefaultProfile $submissionProfile
            if (-not $canObserve) {
                $canObserve = Test-AvmBicepObservedNestedReadFailure -ErrorRecord $_ -DeploymentId $id `
                    -DefaultProfile $submissionProfile -Observed $observed
            }
        }
        if ($canObserve -and $entry['status'] -eq 'Unknown') {
            Save-AvmBicepCleanupState -State $State -Path $StatePath -Confirm:$false
            if ($kind -ne 'Forbidden' -or -not $observed.Contains('__operationsForbidden')) {
                Write-AvmLog -Level Warning -Message "Request for deployment '$name' returned $kind; watching it without resubmitting."
            }
            try {
                $recovered = Wait-AvmBicepNativeDeployment -DeploymentId $id @observationOptions
                $entry['status'] = $recovered.State
                $failureQueryAllowed = $false
                if ($kind -eq 'Forbidden' -and $recovered.State -ne 'Succeeded') {
                    throw [AvmProcessException]::new("The original deployment '$id' failed after HTTP 403.")
                }
                $outputs = $recovered.Outputs
                $recoveredFailure = $recovered.State -eq 'Failed'
            }
            catch {
                $recoveryFailure = $_
                if ((Get-AvmBicepDeploymentErrorKind -ErrorRecord $_) -eq 'Cancellation') {
                    Save-AvmBicepCleanupState -State $State -Path $StatePath -Confirm:$false
                    throw
                }
                $detail = Protect-AvmBicepDiagnosticText -Text $_.Exception.Message -SensitiveValues $SensitiveValues
                Write-AvmLog -Level Warning -Message "Status recovery for '$name' did not confirm success: $detail Outcome '$($entry['status'])'."
            }
        }
    }
    if ($ShowProgress -and -not $notSubmitted) {
        Write-AvmBicepDeploymentSummary @progressOptions -Scope $DeploymentInput.Scope -Location $DeploymentInput.MetadataLocation
    }
    if ($entry['status'] -ne 'Succeeded') {
        $readDiagnostics = -not $notSubmitted -and $entry['status'] -eq 'Failed'
        if ($kind -eq 'Other' -and $entry['status'] -eq 'Unknown' -and
            -not $submissionReturned -and $null -eq $recoveryFailure) {
            $readDiagnostics = $true
        }
        $diagnosticOptions = @{
            DeploymentId = $id; Failure = $failure; SensitiveValues = $SensitiveValues
        }
        if ($readDiagnostics) { $diagnosticOptions.ReadDeployment = $true }
        if ($DeploymentInput.Scope -in @('mg', 'sub')) { $diagnosticOptions.DefaultProfile = $submissionProfile }
        $diagnosticOutcome = Write-AvmBicepDeploymentDiagnostic @diagnosticOptions
        if ($kind -eq 'Other' -and $entry['status'] -eq 'Unknown' -and $diagnosticOutcome -ceq 'Failed') {
            $entry['status'] = 'Failed'
        }
    }
    $retryMode = ''
    if ($ClassifyRetry -and $notSubmitted -and $rejectedRetryKind -eq 'Regional') {
        $retryMode = 'Fresh'
    }
    if ($ClassifyRetry -and -not $notSubmitted -and $kind -ne 'Forbidden' -and $null -eq $recoveryFailure -and
        ($entry['status'] -eq 'Failed' -or $failureQueryAllowed)) {
        $classificationFailure = $failure
        if ($recoveredFailure) { $classificationFailure = $null }
        elseif ($null -ne $failure -and $failure.CategoryInfo.Category -eq 'OperationStopped') {
            $classificationFailure = [System.Management.Automation.ErrorRecord]::new(
                $failure.Exception, 'AvmBicepConfirmedDeploymentFailure',
                [System.Management.Automation.ErrorCategory]::InvalidResult, $null)
        }
        try {
            $retryKind = Get-AvmBicepDeploymentRetryKind -DeploymentId $id -SubscriptionId $State['subscriptionId'] `
                -ResourceLocation $ResourceLocation -Failure $classificationFailure
            $retryMode = switch ($retryKind) { 'Regional' { 'Fresh' } 'Transient' { 'InPlace' } default { '' } }
            if ($retryMode) { $entry['status'] = 'Failed' }
        }
        catch {
            if ((Get-AvmBicepDeploymentErrorKind -ErrorRecord $_) -eq 'Cancellation') {
                Save-AvmBicepCleanupState -State $State -Path $StatePath -Confirm:$false
                throw
            }
            $recoveryFailure = $_
            $detail = Protect-AvmBicepDiagnosticText -Text $_.Exception.Message -SensitiveValues $SensitiveValues
            Write-AvmLog -Level Warning -Message "Failure evidence for '$name' could not be confirmed: $detail No retry is permitted."
        }
    }
    Save-AvmBicepCleanupState -State $State -Path $StatePath -Confirm:$false
    if ($null -eq $outputs) { $outputs = @{} }
    return [pscustomobject]@{
        Status              = if ($entry['status'] -eq 'Succeeded') { 'pass' } else { 'fail' }
        DeploymentName      = $name
        DeploymentId        = $id
        Outputs             = $outputs
        Attempt             = $Attempt
        RetryMode           = $retryMode
        ErrorKind           = $kind
        Outcome             = $entry['status']
        RejectedRegion      = $rejectedRegion
        ErrorRecord         = $failure
        RecoveryErrorRecord = $recoveryFailure
    }
}
