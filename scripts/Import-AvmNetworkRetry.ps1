# Dot-source to load the module's shared network retry helpers into a repository
# script that runs before, or without, importing Avm.Authoring.
$avmNetworkHelperRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath @('src', 'Avm.Authoring', 'Private', 'Network')
. (Join-Path -Path $avmNetworkHelperRoot -ChildPath '..' -AdditionalChildPath @('Tests', 'Protect-AvmBicepDiagnosticText.ps1'))
foreach ($avmNetworkHelper in @(
        'Get-AvmNetworkRetryPolicy', 'Get-AvmNetworkFailureKind', 'ConvertFrom-AvmRetryAfterHeader',
        'Get-AvmRetryAfterDelay', 'Get-AvmRetryFailureMessage', 'Wait-AvmRetryDelay', 'Invoke-AvmRetry',
        'Invoke-AvmPSRepositoryOperation')) {
    . (Join-Path -Path $avmNetworkHelperRoot -ChildPath "$avmNetworkHelper.ps1")
}
