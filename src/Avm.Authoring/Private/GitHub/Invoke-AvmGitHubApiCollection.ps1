function Invoke-AvmGitHubApiCollection {
    <#
    .SYNOPSIS
        Read every page of a GitHub REST collection.
    .DESCRIPTION
        Requests 100 records per page until GitHub returns a short page.
    .PARAMETER Endpoint
        Collection endpoint, optionally including query parameters.
    .PARAMETER Accept
        GitHub response media type.
    .OUTPUTS
        Collection records.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)] [string] $Endpoint,
        [string] $Accept = 'application/vnd.github+json'
    )

    $separator = if ($Endpoint.Contains('?')) { '&' } else { '?' }
    $page = 1
    $items = [Collections.Generic.List[object]]::new()
    while ($true) {
        $batch = @(Invoke-AvmGitHubApi `
                -Endpoint "$Endpoint$separator`per_page=100&page=$page" `
                -Accept $Accept)
        foreach ($item in $batch) { $items.Add($item) }
        if ($batch.Count -lt 100) { break }
        $page++
    }
    return $items.ToArray()
}
