#Requires -Version 7.4

function Read-AvmIssueTriageJsonFile {
    <#
    .SYNOPSIS
        Read a JSON evidence file, returning $null when it is missing, empty, or invalid.
    .DESCRIPTION
        Evidence files written by earlier sections may be absent after a failure.
        Callers treat $null as unavailable evidence, never as a negative result.
    .PARAMETER Path
        Evidence file to read.
    .EXAMPLE
        Read-AvmIssueTriageJsonFile -Path /tmp/gh-aw/agent/module-scope.json
    .OUTPUTS
        Parsed JSON value from ConvertFrom-AvmIssueTriageJson, or $null.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary], [System.Collections.Generic.List[object]], [object[]], [string], [long], [double], [bool])]
    param([Parameter(Mandatory)] [string] $Path)

    if (-not [IO.File]::Exists($Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try {
        return , (ConvertFrom-AvmIssueTriageJson -Json $text)
    }
    catch {
        Write-Verbose "Ignoring unreadable JSON evidence file ${Path}: $($_.Exception.Message)"
        return $null
    }
}
