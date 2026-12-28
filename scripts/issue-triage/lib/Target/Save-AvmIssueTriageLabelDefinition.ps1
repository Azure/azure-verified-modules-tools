#Requires -Version 7.4

function Save-AvmIssueTriageLabelDefinition {
    <#
    .SYNOPSIS
        Write repo-labels.json with the name and description of the first 100 labels.
    .DESCRIPTION
        Writes an empty array first, so a failed lookup leaves a valid empty label list.
    .PARAMETER Repository
        Repository whose labels are listed, in owner/name form.
    .PARAMETER OutputDirectory
        Directory that receives repo-labels.json.
    .EXAMPLE
        Save-AvmIssueTriageLabelDefinition -Repository Azure/bicep-registry-modules -OutputDirectory /tmp/gh-aw/agent
    .OUTPUTS
        None. Writes repo-labels.json.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [string] $Repository,
        [Parameter(Mandatory)] [string] $OutputDirectory
    )

    $path = Join-Path -Path $OutputDirectory -ChildPath 'repo-labels.json'
    if (-not $PSCmdlet.ShouldProcess($path, 'Write label definitions')) { return }
    Write-AvmIssueTriageJsonFile -Path $path -InputObject @()
    try {
        $labels = Invoke-AvmIssueTriageGitHubCli -ArgumentList @('api', "repos/$Repository/labels?per_page=100")
        if ($labels -isnot [Collections.Generic.List[object]]) {
            throw [IO.InvalidDataException]::new('GitHub returned an invalid label collection.')
        }
        $definitions = [Collections.Generic.List[object]]::new()
        foreach ($label in $labels) {
            $definitions.Add([ordered]@{
                    name        = Get-AvmIssueTriageJsonProperty -InputObject $label -Path 'name'
                    description = Get-AvmIssueTriageJsonProperty -InputObject $label -Path 'description'
                })
        }
        Write-AvmIssueTriageJsonFile -Path $path -InputObject $definitions
    }
    catch {
        Write-Host "Label definitions unavailable: $($_.Exception.Message)"
    }
}
