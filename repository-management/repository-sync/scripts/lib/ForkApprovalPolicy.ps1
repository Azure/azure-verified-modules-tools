function Get-RepositoryForkApprovalPolicy {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string] $Repository
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $response = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository/actions/permissions/fork-pr-contributor-approval"
    if ($response -isnot [pscustomobject] -or
        -not $response.PSObject.Properties['approval_policy'] -or
        $response.approval_policy -isnot [string] -or
        $response.approval_policy -cnotin @(
            'first_time_contributors_new_to_github', 'first_time_contributors', 'all_external_contributors'
        )) {
        throw [System.IO.InvalidDataException]::new("GitHub returned an invalid fork workflow approval policy for $Repository.")
    }
    return $response.approval_policy
}

function Set-RepositoryForkApprovalPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('\AAzure/terraform-(azure|azurerm|azapi)-avm-(res|ptn|utl)-[a-z0-9]+(?:-[a-z0-9]+)*\z')]
        [string] $Repository,

        [bool] $PlanOnly = $false
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $requiredPolicy = 'first_time_contributors'
    $result = [pscustomobject]@{
        Repository = $Repository
        Status = 'Preview'
        ApprovalPolicy = $requiredPolicy
        PreviousApprovalPolicy = $null
    }
    $action = $PlanOnly ? 'Plan fork workflow approval policy' : 'Require fork workflow approval for first-time contributors'
    if (-not $PSCmdlet.ShouldProcess($Repository, $action)) {
        return $result
    }

    $currentPolicy = Get-RepositoryForkApprovalPolicy -Repository $Repository
    $result.PreviousApprovalPolicy = $currentPolicy
    if ($currentPolicy -ceq $requiredPolicy) {
        Write-Information "$Repository already requires fork workflow approval for first-time contributors." -InformationAction Continue
        $result.Status = 'Unchanged'
        return $result
    }

    $mode = $PlanOnly ? 'PLAN' : 'APPLY'
    Write-Information "[$mode] $Repository fork workflow approval: $currentPolicy -> $requiredPolicy." -InformationAction Continue
    if ($PlanOnly) {
        $result.Status = 'Planned'
        return $result
    }

    $null = Invoke-RepositoryGitHub -MaxRetries 0 -Arguments @(
        'api', '--hostname', 'github.com', '--method', 'PUT',
        '--header', 'Accept: application/vnd.github+json',
        '--header', 'X-GitHub-Api-Version: 2022-11-28',
        "repos/$Repository/actions/permissions/fork-pr-contributor-approval",
        '--raw-field', "approval_policy=$requiredPolicy"
    )
    if ((Get-RepositoryForkApprovalPolicy -Repository $Repository) -cne $requiredPolicy) {
        throw [System.InvalidOperationException]::new("GitHub did not confirm the requested fork workflow approval policy for $Repository.")
    }

    $result.Status = 'Updated'
    return $result
}

function Get-RepositoryActionsSecretNames {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] [string] $Repository)

    $secrets = [Collections.Generic.List[string]]::new()
    $page = 1
    do {
        $response = Invoke-RepositoryGitHubApi `
            -Endpoint "repos/$Repository/actions/secrets?per_page=100&page=$page"
        if ($response -isnot [pscustomobject] -or $response.secrets -isnot [array] -or
            ($response.total_count -isnot [int] -and $response.total_count -isnot [long]) -or
            $response.total_count -lt 0) {
            throw [System.IO.InvalidDataException]::new(
                "GitHub returned invalid Actions secrets for $Repository.")
        }
        foreach ($secret in $response.secrets) {
            if ($secret -isnot [pscustomobject] -or $secret.name -isnot [string]) {
                throw [System.IO.InvalidDataException]::new(
                    "GitHub returned an invalid Actions secret for $Repository.")
            }
            $secrets.Add($secret.name)
        }
        $page++
    } while ($response.total_count -gt ($page - 1) * 100)
    return $secrets.ToArray()
}

function Set-RepositoryPublishingOnlyApiSettings {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('\AAzure/terraform-(azure|azurerm|azapi)-avm-(res|ptn|utl)-[a-z0-9]+(?:-[a-z0-9]+)*\z')]
        [string] $Repository,

        [Parameter(Mandatory)]
        [long] $ExpectedRepositoryId,

        [bool] $PlanOnly = $false
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $result = [pscustomobject]@{
        Repository = $Repository
        Status = 'Preview'
        PreviousHasPullRequests = $null
        RemovedSecrets = @()
    }
    $action = $PlanOnly ? 'Plan publishing-only repository API settings' : 'Apply publishing-only repository API settings'
    if (-not $PSCmdlet.ShouldProcess($Repository, $action)) {
        return $result
    }

    $current = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository"
    if ($current -isnot [pscustomobject] -or
        [long]$current.id -ne $ExpectedRepositoryId -or
        [string]$current.full_name -cne $Repository -or
        $current.has_pull_requests -isnot [bool]) {
        throw [System.IO.InvalidDataException]::new(
            "GitHub returned invalid publishing-only repository settings for $Repository.")
    }

    $secrets = @(Get-RepositoryActionsSecretNames -Repository $Repository)
    $legacyNames = @('ARM_CLIENT_ID', 'ARM_TENANT_ID', 'TEST_SUBSCRIPTION_IDS')
    $removing = @($secrets | Where-Object { $_ -cin $legacyNames })
    $result.PreviousHasPullRequests = $current.has_pull_requests
    $result.RemovedSecrets = $removing
    if (-not $current.has_pull_requests -and $removing.Count -eq 0) {
        $result.Status = 'Unchanged'
        return $result
    }

    $mode = $PlanOnly ? 'PLAN' : 'APPLY'
    if ($current.has_pull_requests) {
        Write-Information "[$mode] $Repository pull requests: true -> false." -InformationAction Continue
    }
    foreach ($name in $removing) {
        Write-Information "[$mode] $Repository Actions secret: delete $name." -InformationAction Continue
    }
    if ($PlanOnly) {
        $result.Status = 'Planned'
        return $result
    }

    if ($current.has_pull_requests) {
        $null = Invoke-RepositoryGitHub -MaxRetries 0 -Arguments @(
            'api', '--hostname', 'github.com', '--method', 'PATCH',
            '--header', 'Accept: application/vnd.github+json',
            '--header', 'X-GitHub-Api-Version: 2022-11-28',
            "repos/$Repository", '--field', 'has_pull_requests=false'
        )
    }
    foreach ($name in $removing) {
        $null = Invoke-RepositoryGitHub -MaxRetries 0 -Arguments @(
            'api', '--hostname', 'github.com', '--method', 'DELETE',
            '--header', 'Accept: application/vnd.github+json',
            '--header', 'X-GitHub-Api-Version: 2022-11-28',
            "repos/$Repository/actions/secrets/$name"
        )
    }

    $verified = Invoke-RepositoryGitHubApi -Endpoint "repos/$Repository"
    if ($verified -isnot [pscustomobject] -or [long]$verified.id -ne $ExpectedRepositoryId -or
        [string]$verified.full_name -cne $Repository -or $verified.has_pull_requests -ne $false) {
        throw [System.InvalidOperationException]::new(
            "GitHub did not confirm disabled pull requests for $Repository.")
    }
    $remaining = @(Get-RepositoryActionsSecretNames -Repository $Repository)
    if (@($remaining | Where-Object { $_ -cin $removing }).Count -gt 0) {
        throw [System.InvalidOperationException]::new(
            "GitHub did not confirm removal of the publishing-only Actions secrets for $Repository.")
    }

    $result.Status = 'Updated'
    return $result
}
