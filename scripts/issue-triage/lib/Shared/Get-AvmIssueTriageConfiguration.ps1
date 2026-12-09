#Requires -Version 7.4

function Get-AvmIssueTriageConfiguration {
    <#
    .SYNOPSIS
        Load the schema-validated issue triage evidence configuration.
    .DESCRIPTION
        Reads issue-triage-evidence.json and validates it against issue-triage-evidence.schema.json.
        The pullRequests, duplicates, and release sections tune each evidence lookup.
        The limits section bounds error lines, excerpts, file names, signal tokens, and rendered lists.
        An invalid file throws instead of falling back to defaults.
    .EXAMPLE
        $configuration = Get-AvmIssueTriageConfiguration
    .OUTPUTS
        Hashtable with the configuration plus StopWordSet and UbiquitousFileTokenSet lookups.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $configPath = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'issue-triage-evidence.json'
    $schemaPath = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'issue-triage-evidence.schema.json'
    $json = [IO.File]::ReadAllText($configPath)
    if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorAction SilentlyContinue)) {
        throw [IO.InvalidDataException]::new("The issue triage evidence configuration is invalid: $configPath")
    }
    $configuration = ConvertFrom-Json -InputObject $json -AsHashtable
    $configuration['StopWordSet'] = [Collections.Generic.HashSet[string]]::new(
        [string[]]$configuration['stopWords'], [StringComparer]::Ordinal)
    $configuration['UbiquitousFileTokenSet'] = [Collections.Generic.HashSet[string]]::new(
        [string[]]$configuration['ubiquitousFileTokens'], [StringComparer]::Ordinal)
    return $configuration
}
