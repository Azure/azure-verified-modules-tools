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
    [OutputType([object[]], [System.Collections.IDictionary], [hashtable])]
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
        $body = Get-AvmPropertyValue -InputObject $record.Exception -Name 'Body' -NoEnumerate
        if ($body -is [System.Collections.IDictionary]) { return , $body }
        if ($body -is [string]) {
            try {
                return , (ConvertFrom-AvmStrictJson -Json $body -RejectCaseInsensitiveDuplicates -AllowArray)
            }
            catch [System.ArgumentException] { $body = $null }
        }
        $nativeMessage = Get-AvmPropertyValue -InputObject $record.Exception -Name 'Message' -NoEnumerate
        if ($nativeMessage -is [string]) {
            $native = [regex]::Match(
                $nativeMessage,
                '^(?:\d{2}:\d{2}:\d{2} - )?Error: Code=(?<code>[^;]+); Message=(?<message>[\s\S]+)$'
            )
            if ($native.Success) {
                return @{
                    code    = $native.Groups['code'].Value
                    message = $native.Groups['message'].Value
                }
            }
            if ($nativeMessage -match '\bRequestDisallowedByAzure\b') {
                return @{
                    code    = 'RequestDisallowedByAzure'
                    message = $nativeMessage
                }
            }
        }
        $record = Get-AvmPropertyValue -InputObject $record.Exception -Name 'ErrorRecord' -NoEnumerate
    }
    return $null
}