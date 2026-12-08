function Get-AvmBicepRejectedSubmissionResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $DeploymentId,
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $Failure,
        [string] $SubscriptionId,
        [string] $ResourceLocation,
        [object] $DefaultProfile
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $response = Get-AvmBicepErrorResponse -ErrorRecord $Failure
    if ($null -eq $response) {
        return [pscustomobject]@{ ConfirmedAbsent = $false; RetryKind = 'None' }
    }
    $submissionError = Get-AvmPropertyValue -InputObject $response -Name 'error' -NoEnumerate
    if ($null -eq $submissionError) { $submissionError = $response }
    $submissionCode = Get-AvmPropertyValue -InputObject $submissionError -Name 'code' -NoEnumerate
    if ($submissionCode -isnot [string] -or
        $submissionCode -cnotin @('InvalidTemplateDeployment', 'RequestDisallowedByAzure')) {
        return [pscustomobject]@{ ConfirmedAbsent = $false; RetryKind = 'None' }
    }
    $profileOptions = @{}
    if ($PSBoundParameters.ContainsKey('DefaultProfile')) { $profileOptions.DefaultProfile = $DefaultProfile }
    $read = Invoke-AvmBicepRead -Activity 'Confirm rejected deployment absence' -RetryAuthorizationPropagation -Read {
        Invoke-AzRestMethod -Method GET -Path ($DeploymentId + '?api-version=2021-04-01') @profileOptions -ErrorAction Stop
    }
    $document = ConvertFrom-AvmBicepRestResponse -Response $read `
        -Activity 'Confirm rejected deployment absence' -AllowedStatus @(200, 404)
    if ([int]$read.StatusCode -ne 404) {
        return [pscustomobject]@{ ConfirmedAbsent = $false; RetryKind = 'None' }
    }
    $errorNode = Get-AvmPropertyValue -InputObject $document -Name 'error' -NoEnumerate
    if ($document.psbase.Count -ne 1 -or $errorNode -isnot [System.Collections.IDictionary] -or
        $errorNode['code'] -isnot [string] -or $errorNode['code'] -cne 'DeploymentNotFound' -or
        @($errorNode.psbase.Keys | Where-Object { $_ -cnotin @('code', 'message', 'target') }).Count -gt 0 -or
        ($errorNode.Contains('message') -and $errorNode['message'] -isnot [string]) -or
        ($errorNode.Contains('target') -and $errorNode['target'] -isnot [string])) {
        throw [AvmProcessException]::new("Deployment absence could not be confirmed for '$DeploymentId'.")
    }
    $retryKind = if (Test-AvmBicepRetryErrorNode -Node $response -RetryKind Regional `
            -SubscriptionId $SubscriptionId -ResourceLocation $ResourceLocation) {
        'Regional'
    }
    else { 'None' }
    return [pscustomobject]@{ ConfirmedAbsent = $true; RetryKind = $retryKind }
}
