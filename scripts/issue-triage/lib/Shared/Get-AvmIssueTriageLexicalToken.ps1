#Requires -Version 7.4

function Get-AvmIssueTriageLexicalToken {
    <#
    .SYNOPSIS
        Tokenize text exactly like the triage workflow's jq `tokens` definition.
    .DESCRIPTION
        Lowercases ASCII, splits on anything outside [a-z0-9_], also emits snake_case
        parts, keeps tokens of at least four characters, strips a simple plural s,
        drops stop words, and returns the ordinal sorted unique set.
    .PARAMETER Text
        Text to tokenize.
    .PARAMETER StopWordSet
        Tokens to drop, from the configuration's StopWordSet.
    .EXAMPLE
        Get-AvmIssueTriageLexicalToken -Text 'Role assignments fail' -StopWordSet $configuration['StopWordSet']
    .OUTPUTS
        String array of tokens.
    #>
    [CmdletBinding()]
    [OutputType([string[]], [object[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [Collections.Generic.HashSet[string]] $StopWordSet
    )

    $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    $normalized = [regex]::Replace((ConvertTo-AvmIssueTriageAsciiCase -Text $Text), '[^a-z0-9_]+', ' ')
    foreach ($raw in $normalized.Split(' ')) {
        $parts = [Collections.Generic.List[string]]::new()
        $parts.Add($raw)
        if ($raw.Contains('_')) { $parts.AddRange([string[]]$raw.Split('_')) }
        foreach ($part in $parts) {
            if ($part.Length -lt 4) { continue }
            $token = $part
            if ($token.Length -gt 4 -and $token -cmatch '^[a-z][a-z0-9_]*s$' -and -not $token.EndsWith('ss', [StringComparison]::Ordinal)) {
                $token = $token.Substring(0, $token.Length - 1)
            }
            if (-not $StopWordSet.Contains($token)) { [void]$set.Add($token) }
        }
    }
    return , [string[]]@($set)
}
