#Requires -Version 7.4

function Add-AvmIssueTriageError {
    <#
    .SYNOPSIS
        Record a failure in an evidence error log, preceded by any captured command error text.
    .PARAMETER ErrorLog
        Error log of the current evidence section.
    .PARAMETER Message
        Description of the failed step.
    .PARAMETER ErrorRecord
        Optional error whose exception message is recorded before Message.
    .EXAMPLE
        Add-AvmIssueTriageError -ErrorLog $errors -ErrorRecord $_ -Message 'timeline: gh api fetch failed for issue #7593'
    .OUTPUTS
        None. Appends to ErrorLog.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [Collections.Generic.List[string]] $ErrorLog,
        [Parameter(Mandatory)] [string] $Message,
        [AllowNull()] [Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ($null -ne $ErrorRecord -and -not [string]::IsNullOrWhiteSpace($ErrorRecord.Exception.Message)) {
        $ErrorLog.Add($ErrorRecord.Exception.Message.Trim())
    }
    $ErrorLog.Add($Message)
}
