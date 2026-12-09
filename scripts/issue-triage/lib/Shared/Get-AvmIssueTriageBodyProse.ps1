#Requires -Version 7.4

function Get-AvmIssueTriageBodyProse {
    <#
    .SYNOPSIS
        Drop issue-form headings, empty-answer markers, and fixed boilerplate lines.
    .PARAMETER Text
        Issue body.
    .PARAMETER Boilerplate
        Phrases that mark a line as form boilerplate, from issueFormBoilerplate.
    .EXAMPLE
        Get-AvmIssueTriageBodyProse -Text $issue['body'] -Boilerplate $configuration['issueFormBoilerplate']
    .OUTPUTS
        String with the remaining lines joined by newlines.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Boilerplate
    )

    $kept = foreach ($line in $Text.Replace("`r", '').Split("`n")) {
        if ($line.StartsWith('### ', [StringComparison]::Ordinal) -or $line -ceq '_No response_') { continue }
        $isBoilerplate = $false
        foreach ($phrase in $Boilerplate) {
            if ($line.Contains($phrase, [StringComparison]::Ordinal)) { $isBoilerplate = $true; break }
        }
        if (-not $isBoilerplate) { $line }
    }
    return (@($kept) -join "`n")
}
