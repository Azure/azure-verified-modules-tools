#Requires -Version 7.4

function Get-AvmIssueTriageErrorLine {
    <#
    .SYNOPSIS
        Format recorded errors like `split("\n") | map(select(length > 0) | .[0:N]) | .[0:M]`.
    .DESCRIPTION
        N is limits.errorLineLength and M is limits.errorLineCount from the configuration.
    .PARAMETER ErrorLog
        Recorded error messages, possibly multi-line.
    .PARAMETER Configuration
        Issue triage configuration from Get-AvmIssueTriageConfiguration.
    .EXAMPLE
        Get-AvmIssueTriageErrorLine -ErrorLog $errors -Configuration $configuration
    .OUTPUTS
        String array of non-empty, length-bounded lines.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [AllowEmptyCollection()] [Collections.Generic.List[string]] $ErrorLog,
        [Parameter(Mandatory)] [hashtable] $Configuration
    )

    $limits = $Configuration['limits']
    $lineLength = [int]$limits['errorLineLength']
    $lines = foreach ($entry in $ErrorLog) {
        foreach ($line in $entry.Split("`n")) {
            if ($line.Length -gt 0) { Select-AvmIssueTriageCodePointPrefix -Text $line -Count $lineLength }
        }
    }
    return , [string[]]@(@($lines) | Select-Object -First ([int]$limits['errorLineCount']))
}
