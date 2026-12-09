function Wait-AvmTerraformRepositoryAccess {
    <#
    .SYNOPSIS
        Wait for JIT administrator elevation on an existing public repository.
    .DESCRIPTION
        Elevation is complete once the public repository is accessible and the
        caller has administrator permission. Returns the repository then.
        Otherwise writes the instructions and, in an interactive session, re-checks GitHub each
        time the operator confirms. Returns $null when the session is not
        interactive or the operator stops, so a later run can resume.
    .PARAMETER Repository
        Repository as owner/name.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)]
        [string] $Repository
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $test = {
        param($repository)
        $null -ne $repository -and [string]$repository['visibility'] -eq 'public' -and
        $repository['permissions'] -is [System.Collections.IDictionary] -and $repository['permissions']['admin'] -eq $true
    }
    $current = Invoke-AvmGitHubApi -Endpoint "repos/$Repository" -AllowNotFound
    if (& $test $current) {
        return $current
    }

    $portal = "https://repos.opensource.microsoft.com/orgs/Azure/repos/$(($Repository -split '/')[-1])"
    $lines = @(
        "Elevate your access to $Repository with just-in-time (JIT) access:"
        "  Open $portal and use the repository's shared JIT v2 rule to elevate to Administrator."
        '  Administrator access is needed to grant team access and publish the initial commit.'
    )
    foreach ($line in $lines) {
        Write-AvmLog $line -Level Info
    }
    if (-not (Test-AvmInteractiveHost)) {
        return $null
    }

    while ($true) {
        $answer = ([string](Read-Host -Prompt "Type 'yes' when this is done, or 'no' to stop")).Trim()
        if ($answer -imatch '^(n|no|q|quit|stop)$') {
            return $null
        }
        if ($answer -inotmatch '^(y|yes)$') {
            continue
        }
        $current = Invoke-AvmGitHubApi -Endpoint "repos/$Repository" -AllowNotFound
        if (& $test $current) {
            return $current
        }
        Write-AvmLog "$Repository must remain public and accessible with administrator access. Elevate with JIT, then type 'yes'." -Level Warning
    }
}
