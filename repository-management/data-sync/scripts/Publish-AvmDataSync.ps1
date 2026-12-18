#Requires -Version 7.4

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('naming', 'regions', 'roledefinitions')]
    [string] $ModuleName,

    [Parameter(Mandatory)]
    [string] $ArtifactPath
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$script:AvmDataSyncRepository = 'Azure/avm'
$script:AvmDataSyncBranch = "avm-bot/data-sync/$ModuleName"
$script:AvmDataSyncTargets = @{
    naming = @{
        ModulePath  = 'tf/utl/naming'
        RelativePath = 'data/resource-name-rules.json'
    }
    regions = @{
        ModulePath  = 'tf/utl/regions'
        RelativePath = 'modules/cached-data/locations.tf.json'
    }
    roledefinitions = @{
        ModulePath  = 'tf/utl/roledefinitions'
        RelativePath = 'modules/cached-data/role_definitions.tf.json'
    }
}

function Invoke-AvmDataSyncProcess {
    param(
        [Parameter(Mandatory)] [string] $Command,
        [string[]] $Arguments = @(),
        [string] $WorkingDirectory,
        [switch] $RetryNetworkFailure
    )

    $executable = @(Get-Command -Name $Command -CommandType Application -ErrorAction Stop)[0].Source
    $module = @(Get-Module -Name Avm.Authoring)[0]
    if ($null -eq $module) {
        throw [System.InvalidOperationException]::new('Avm.Authoring must be imported before publishing data.')
    }
    return & $module {
        param($Executable, $ArgumentList, $Directory, $RetryNetworkFailure)
        Invoke-AvmProcess -FilePath $Executable -ArgumentList $ArgumentList `
            -WorkingDirectory $Directory -RetryNetworkFailure:$RetryNetworkFailure
    } $executable $Arguments $WorkingDirectory $RetryNetworkFailure.IsPresent
}

function Get-AvmDataSyncChangedPaths {
    param([Parameter(Mandatory)] [string] $Root)

    $tracked = (Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $Root `
        -Arguments @('diff', '--no-renames', '--name-only', '-z')).StdOut
    $untracked = (Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $Root `
        -Arguments @('ls-files', '--others', '--exclude-standard', '-z')).StdOut
    return @(
        @($tracked, $untracked) -split "`0" |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            Sort-Object -Unique
    )
}

function Assert-AvmDataSyncChangedPath {
    param(
        [AllowEmptyCollection()] [string[]] $ChangedPaths,
        [Parameter(Mandatory)] [string] $ExpectedPath,
        [Parameter(Mandatory)] [string] $Phase
    )

    if ($ChangedPaths.Count -ne 1 -or $ChangedPaths[0] -cne $ExpectedPath) {
        $actual = if ($ChangedPaths.Count -eq 0) { '<none>' } else { $ChangedPaths -join ', ' }
        throw [System.InvalidOperationException]::new(
            "$Phase changed an unexpected path. Expected '$ExpectedPath'; actual: $actual.")
    }
}

if ([string]$env:AVM_APP_SLUG -cne 'azure-verified-modules') {
    throw [System.InvalidOperationException]::new(
        'The configured GitHub App is not azure-verified-modules.')
}
if ([string]::IsNullOrWhiteSpace([string]$env:GH_TOKEN)) {
    throw [System.InvalidOperationException]::new(
        'An explicit GitHub App token is required for data-sync publication.')
}
if (-not (Test-Path -LiteralPath $ArtifactPath -PathType Leaf)) {
    throw [System.IO.FileNotFoundException]::new(
        'The generated data artifact is missing.', $ArtifactPath)
}

$target = $script:AvmDataSyncTargets[$ModuleName]
$expectedPath = "$($target.ModulePath)/$($target.RelativePath)"
$defaultBranch = (Invoke-AvmDataSyncProcess -Command 'gh' -Arguments @(
    'api', "repos/$script:AvmDataSyncRepository", '--jq', '.default_branch'
) -RetryNetworkFailure).StdOut.Trim()
$null = Invoke-AvmDataSyncProcess -Command 'git' -Arguments @(
    'check-ref-format', '--branch', $defaultBranch
)

$temporaryRoot = Join-Path ([System.IO.Path]::GetTempPath()) (
    'avm-data-sync-' + [guid]::NewGuid().ToString('n'))
$checkoutRoot = Join-Path $temporaryRoot 'avm'
$null = New-Item -ItemType Directory -Path $temporaryRoot

try {
    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $temporaryRoot `
        -Arguments @(
            'clone', '--quiet', '--depth', '1', '--single-branch',
            '--branch', $defaultBranch,
            "https://github.com/$script:AvmDataSyncRepository.git", $checkoutRoot
        ) -RetryNetworkFailure

    $moduleRoot = Join-Path $checkoutRoot $target.ModulePath.Replace(
        '/', [System.IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $moduleRoot -PathType Container)) {
        Write-Information "Target module '$($target.ModulePath)' is not present on $defaultBranch; no publication is needed." `
            -InformationAction Continue
        return [pscustomobject]@{ Status = 'ModuleAbsent'; PullRequestUrl = $null }
    }

    $pullRequestsJson = (Invoke-AvmDataSyncProcess -Command 'gh' -Arguments @(
        'pr', 'list', '--repo', $script:AvmDataSyncRepository,
        '--state', 'open',
        '--head', $script:AvmDataSyncBranch, '--json', 'number,url'
    ) -RetryNetworkFailure).StdOut
    $pullRequests = @(ConvertFrom-Json -InputObject $pullRequestsJson -ErrorAction Stop)
    if ($pullRequests.Count -gt 0) {
        Write-Information "An open data-sync pull request from '$script:AvmDataSyncBranch' exists; leaving it unchanged." `
            -InformationAction Continue
        return [pscustomobject]@{
            Status = 'ExistingPullRequest'
            PullRequestUrl = $pullRequests[0].url
        }
    }

    $targetPath = Join-Path $checkoutRoot $expectedPath.Replace(
        '/', [System.IO.Path]::DirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
        throw [System.IO.FileNotFoundException]::new(
            "The expected module data file '$expectedPath' is missing.", $targetPath)
    }
    Copy-Item -LiteralPath $ArtifactPath -Destination $targetPath -Force

    $changedPaths = @(Get-AvmDataSyncChangedPaths -Root $checkoutRoot)
    if ($changedPaths.Count -eq 0) {
        Write-Information "$expectedPath is current; no publication is needed." `
            -InformationAction Continue
        return [pscustomobject]@{ Status = 'NoChange'; PullRequestUrl = $null }
    }
    Assert-AvmDataSyncChangedPath -ChangedPaths $changedPaths `
        -ExpectedPath $expectedPath -Phase 'Artifact application'

    Push-Location $checkoutRoot
    try {
        $preCommit = avm pre-commit -Path $target.ModulePath
    }
    finally {
        Pop-Location
    }
    if ($null -eq $preCommit -or [string]$preCommit.Status -cne 'pass') {
        $status = if ($null -eq $preCommit) { '<missing>' } else { [string]$preCommit.Status }
        throw [System.InvalidOperationException]::new(
            "avm pre-commit failed for '$($target.ModulePath)' with status '$status'.")
    }

    $changedPaths = @(Get-AvmDataSyncChangedPaths -Root $checkoutRoot)
    if ($changedPaths.Count -eq 0) {
        Write-Information 'Pre-commit returned the generated data to its current state.' `
            -InformationAction Continue
        return [pscustomobject]@{ Status = 'NoChange'; PullRequestUrl = $null }
    }
    Assert-AvmDataSyncChangedPath -ChangedPaths $changedPaths `
        -ExpectedPath $expectedPath -Phase 'Pre-commit'

    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments @('check-ref-format', '--branch', $script:AvmDataSyncBranch)
    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments @('config', 'user.name', 'GitHub Actions')
    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments @('config', 'user.email', 'actions@github.com')
    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments @('checkout', '-b', $script:AvmDataSyncBranch)
    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments @('add', '--', $expectedPath)
    $stagedPaths = @(
        (Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
            -Arguments @('diff', '--cached', '--no-renames', '--name-only', '-z')).StdOut `
            -split "`0" |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            Sort-Object -Unique
    )
    Assert-AvmDataSyncChangedPath -ChangedPaths $stagedPaths `
        -ExpectedPath $expectedPath -Phase 'Staging'

    $title = "feat($($target.ModulePath)): update data from Azure"
    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments @('commit', '-m', $title)
    $remoteRef = "refs/heads/$script:AvmDataSyncBranch"
    $remoteLine = (Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments @('ls-remote', 'origin', $remoteRef) -RetryNetworkFailure).StdOut.Trim()
    $pushArguments = @(
        '-c', 'credential.helper=',
        '-c', 'credential.https://github.com.helper=!gh auth git-credential',
        'push', '--quiet'
    )
    if ($remoteLine) {
        $remoteParts = $remoteLine -split "`t", 2
        if ($remoteParts.Count -ne 2 -or $remoteParts[0] -cnotmatch '^[0-9a-f]{40}$' -or
            $remoteParts[1] -cne $remoteRef) {
            throw [System.IO.InvalidDataException]::new(
                "Git returned an invalid '$remoteRef' branch state.")
        }
        $pushArguments += "--force-with-lease=$remoteRef`:$($remoteParts[0])"
    }
    $pushArguments += @('origin', "HEAD:$remoteRef")
    $null = Invoke-AvmDataSyncProcess -Command 'git' -WorkingDirectory $checkoutRoot `
        -Arguments $pushArguments

    $pullRequestUrl = (Invoke-AvmDataSyncProcess -Command 'gh' -Arguments @(
        'pr', 'create',
        '--repo', $script:AvmDataSyncRepository,
        '--base', $defaultBranch,
        '--head', $script:AvmDataSyncBranch,
        '--title', $title,
        '--body', 'Updated from Azure by the Tools data-sync workflow.',
        '--label', 'patch',
        '--label', 'PR: Run Required E2E Tests'
    )).StdOut.Trim()
    if ($pullRequestUrl -cnotmatch "^https://github\.com/Azure/avm/pull/[0-9]+$") {
        throw [System.IO.InvalidDataException]::new(
            'GitHub did not return the expected Azure/avm pull request URL.')
    }

    [pscustomobject]@{ Status = 'Created'; PullRequestUrl = $pullRequestUrl }
}
finally {
    if (Test-Path -LiteralPath $temporaryRoot) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force -ErrorAction Stop
    }
}
