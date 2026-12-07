function Get-AvmBicepErrorResponse {
    <#
    .SYNOPSIS
        Return the structured Azure error response carried by an error record, or $null.

    .DESCRIPTION
        ARM validation failures raised by Invoke-AvmBicepNativeArmOperation carry their
        error objects as the record's TargetObject. Az cmdlet failures carry the response
        JSON in ErrorDetails.Message.
    #>
    [CmdletBinding()]
    [OutputType([object[]], [System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $seen = [System.Collections.Generic.HashSet[System.Management.Automation.ErrorRecord]]::new()
    for ($record = $ErrorRecord; $null -ne $record -and $seen.Add($record); ) {
        if ($record.FullyQualifiedErrorId -like 'AvmBicepTemplateValidationFailed*') {
            return , $record.TargetObject
        }
        $message = Get-AvmPropertyValue -InputObject $record.ErrorDetails -Name 'Message'
        if ($message -is [string]) {
            try {
                return , (ConvertFrom-AvmStrictJson -Json $message -RejectCaseInsensitiveDuplicates -AllowArray)
            }
            catch [System.ArgumentException] { $message = $null }
        }
        $record = Get-AvmPropertyValue -InputObject $record.Exception -Name 'ErrorRecord' -NoEnumerate
    }
    return $null
}