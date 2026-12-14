function Publish-AvmTerraformModule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Selection,
        [Parameter(Mandatory)] [string] $SourceRoot,
        [Parameter(Mandatory)] [string] $ToolsRoot,
        [Parameter(Mandatory)] [string] $ModuleId,
        [Parameter(Mandatory)] [ValidateRange(1, [long]::MaxValue)] [long] $RepositoryId,
        [Parameter(Mandatory)] [string] $DefaultBranch,
        [Parameter(Mandatory)] [securestring] $AppPrivateKey,
        [switch] $SkipModuleVersionCheck
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck
    $path = Get-AvmTerraformPublicationModulePath -Selection $Selection
    $main = (Invoke-AvmReleaseGit -Root $SourceRoot -Arguments @('rev-parse', 'HEAD')).StdOut.Trim()
    Assert-AvmTerraformReleaseContext -Root $SourceRoot -TargetCommit $main
    $remoteMain = (Invoke-AvmReleaseGit -Root $SourceRoot -Arguments @('ls-remote', '--refs', 'origin', 'refs/heads/main') -Remote).StdOut.Trim()
    if ($remoteMain -cne "$main`trefs/heads/main") {
        throw [AvmConfigurationException]::new('Azure/avm main changed; use a fresh checkout and retry.')
    }
    $module = Get-AvmTerraformPublicationIdentity -Root $SourceRoot -Commit $main -ModulePath $path
    if ($module.ModuleId -cne $ModuleId) {
        throw [AvmConfigurationException]::new('The Terraform module identity changed after selecting the repository-sync lock.')
    }
    Assert-AvmTerraformPublicationDestination -Repository $module.Repository -RepositoryId $RepositoryId -DefaultBranch $DefaultBranch
    $work = [IO.Directory]::CreateTempSubdirectory('avm-publish-')
    try {
        $checkout = Join-Path $work.FullName 'source'
        $null = Invoke-AvmReleaseGit -Root $work.FullName -Arguments @('clone', '--quiet', '--shared', '--no-checkout', '--', $SourceRoot, $checkout)
        $null = Invoke-AvmReleaseGit -Root $checkout -Arguments @('remote', 'set-url', 'origin', 'https://github.com/Azure/avm.git')
        $plan = Get-AvmTerraformPublicationPlan -Root $checkout -Main $main -Module $module -RepositoryId $RepositoryId `
            -DefaultBranch $DefaultBranch -WorkRoot $work.FullName
        $destination, $rows, $next = $plan.Destination, $plan.Rows, $plan.Next
        $requested = $rows | Where-Object Ref -CEQ "refs/tags/$Selection" | Select-Object -First 1
        if ($requested -and $requested.Status -ceq 'Historical') {
            return [pscustomobject]@{
                Status = 'AlreadyPublished'; Repository = $module.Repository; RegistryAddress = $module.RegistryAddress
                Version = $requested.Version; Tag = "v$($requested.Version)"; SourceTag = $Selection
            }
        }
        if ($Selection -cne $path -and (-not $next -or $next.Ref -cne "refs/tags/$Selection")) {
            throw [AvmConfigurationException]::new("Requested tag '$Selection' is not the next pending Terraform publication.")
        }
        if (-not $next) {
            if ($plan.Blocked) { throw [AvmConfigurationException]::new("$($plan.Blocked.Ref): $($plan.Blocked.Reason)") }
            return [pscustomobject]@{ Status = 'NoWork' }
        }
        $tag = $next.Ref.Substring('refs/tags/'.Length)
        Assert-AvmTerraformPublishingOnly -Repository $module.Repository -RepositoryId $RepositoryId `
            -DefaultBranch $DefaultBranch -AppPrivateKey $AppPrivateKey
        $tools = (Invoke-AvmReleaseGit -Root $ToolsRoot -Arguments @('rev-parse', 'HEAD')).StdOut.Trim()
        $policy = Get-AvmTerraformPublicationPolicy -ToolsRoot $ToolsRoot -Revision $tools
        $null = Invoke-AvmReleaseGit -Root $checkout -Arguments @('update-ref', $next.Ref, $next.ObjectId)
        $null = Invoke-AvmReleaseGit -Root $checkout -Arguments @('checkout', '--quiet', '--detach', $next.Commit)
        $previous = $rows | Where-Object {
            $_.Status -ceq 'Historical' -and [version]$_.Version -lt [version]$next.Version
        } | Select-Object -Last 1
        $baseline = @{}
        if ($previous) { $baseline.PreviousCommit = $previous.Commit }
        $projection = New-AvmTerraformPublicationProjection @baseline -Root $checkout -ModulePath $path -Tag $tag `
            -TagObject $next.ObjectId -Commit $next.Commit `
            -Policy $policy -Destination (Join-Path $work.FullName 'projection') -SkipModuleVersionCheck:$SkipModuleVersionCheck
        $epoch = (Invoke-AvmReleaseGit -Root $checkout -Arguments @('show', '-s', '--format=%ct', $next.Commit)).StdOut.Trim()
        $pullRequests = @(if ($projection.Annotation -cmatch '(?m)^Pull requests: (?<numbers>(?:#[1-9][0-9]*(?:, )?)+)$') {
                [regex]::Matches($Matches.numbers, '[1-9][0-9]*') | ForEach-Object { [long]$_.Value }
            })
        $result = Publish-AvmTerraformPublication -ModuleId $module.ModuleId -ModulePath $path -Repository $module.Repository `
            -RepositoryId $RepositoryId -DefaultBranch $DefaultBranch -ExpectedParent $destination.Parent `
            -SourceTag $tag -SourceObject $next.ObjectId -SourceCommit $next.Commit -ToolsRevision $tools `
            -SourceTimestamp ([DateTimeOffset]::FromUnixTimeSeconds([long]$epoch)) -ValidatedTree $projection.Tree `
            -Projection $projection -PolicyPaths @($policy.PolicyBlobs.Keys) -PullRequests $pullRequests -AppPrivateKey $AppPrivateKey -Confirm:$false
        $result | Add-Member -NotePropertyMembers @{
            Repository = $module.Repository; RegistryAddress = $module.RegistryAddress; Version = $next.Version; SourceTag = $tag
        } -PassThru
    }
    finally {
        Remove-Item -LiteralPath $work.FullName -Recurse -Force -ProgressAction SilentlyContinue -ErrorAction Continue
    }
}

function Get-AvmTerraformPublicationPlan {
    param([string] $Root, [string] $Main, [pscustomobject] $Module, [long] $RepositoryId, [string] $DefaultBranch, [string] $WorkRoot)

    $inventory = [IO.Directory]::CreateDirectory((Join-Path $WorkRoot 'destination'))
    $destination = Get-AvmTerraformPublicationDestinationState -Root $inventory.FullName -Repository $Module.Repository -DefaultBranch $DefaultBranch
    $tags = @(Get-AvmTerraformPublicationSourceTag -Root $Root -Main $Main -Module $Module -Published $destination.Published)
    $rows = @(Select-AvmTerraformPublicationVersion -ModulePath $Module.ModulePath -ModuleId $Module.ModuleId `
            -Repository $Module.Repository -ExpectedRepositoryId $RepositoryId -RepositoryId $RepositoryId `
            -SourceTags $tags -LegacyTags $destination.LegacyTags -PublishedLegacyReleaseTags $destination.Published)
    [pscustomobject]@{
        Destination = $destination
        Rows        = $rows
        Next        = $rows | Where-Object Status -EQ 'Pending' | Select-Object -First 1
        Blocked     = $rows | Where-Object {
            $_.Status -ceq 'Blocked' -or ($_.Status -ceq 'Rejected' -and
                $_.Reason -cnotin 'Invalid version', 'Version is older than verified history')
        } | Select-Object -First 1
    }
}

function Get-AvmTerraformPublicationWork {
    param([string] $SourceRoot, [string] $Selection, [int] $WindowDays)

    $main = (Invoke-AvmReleaseGit -Root $SourceRoot -Arguments @('rev-parse', 'HEAD')).StdOut.Trim()
    $modules = if ($Selection) {
        Get-AvmTerraformPublicationIdentity -Root $SourceRoot -Commit $main -ModulePath (Get-AvmTerraformPublicationModulePath -Selection $Selection)
    }
    else { Get-AvmTerraformMonorepoIndex -RepositoryRoot $SourceRoot }
    $recent = @()
    if ($WindowDays -gt 0) {
        $since = [DateTimeOffset]::UtcNow.AddDays(-$WindowDays).ToUnixTimeSeconds()
        $tags = (Invoke-AvmReleaseGit -Root $SourceRoot -Arguments @('for-each-ref', '--format=%(refname) %(creatordate:unix)', 'refs/tags/tf/')).StdOut
        $recent = @($tags -split '\r?\n' | Where-Object {
                $_ -cmatch '\A(?<ref>refs/tags/tf/\S+/(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}) (?<date>[0-9]+)\z' -and [long]$Matches.date -ge $since
            } | ForEach-Object { ($_ -split ' ')[0] })
        $modules = @($modules | Where-Object { $path = "refs/tags/$($_.ModulePath)/"; $recent | Where-Object { $_.StartsWith($path, [StringComparison]::Ordinal) } })
    }
    foreach ($module in $modules) {
        try {
            $repository = Invoke-AvmTerraformPublicationApi -Endpoint "repos/$($module.Repository)"
            if ($repository['full_name'] -cne $module.Repository -or [string]$repository['id'] -cnotmatch '\A[1-9][0-9]*\z' -or
                $repository['archived'] -ne $false -or $repository['disabled'] -ne $false -or $repository['private'] -ne $false) {
                throw [InvalidOperationException]::new("The Terraform publishing repository '$($module.Repository)' could not be verified.")
            }
            $work = [IO.Directory]::CreateTempSubdirectory('avm-publish-plan-')
            try {
                $plan = Get-AvmTerraformPublicationPlan -Root $SourceRoot -Main $main -Module $module -RepositoryId $repository['id'] `
                    -DefaultBranch $repository['default_branch'] -WorkRoot $work.FullName
            }
            finally { Remove-Item -LiteralPath $work.FullName -Recurse -Force -ProgressAction SilentlyContinue -ErrorAction Continue }
        }
        catch {
            if ($Selection) { throw }
            Write-AvmLog "Skipping $($module.ModuleId): $($_.Exception.Message)" -Level Warning
            continue
        }
        $item = [pscustomobject]@{
            ModuleId = $module.ModuleId; Selection = $module.ModulePath
            RepositoryId = $repository['id']; DefaultBranch = $repository['default_branch']
        }
        if ($Selection -and $Selection -cne $module.ModulePath) {
            $requested = $plan.Rows | Where-Object Ref -CEQ "refs/tags/$Selection"
            if (-not $requested -or ($requested.Status -cne 'Historical' -and -not ($plan.Next -and $plan.Next.Ref -ceq $requested.Ref))) {
                throw [AvmConfigurationException]::new("Requested tag '$Selection' is missing or is not the next pending Terraform publication.")
            }
            $item.Selection = $Selection
            $item
        }
        elseif ($plan.Next -and ($WindowDays -le 0 -or ($plan.Rows | Where-Object { $_.Status -cne 'Historical' -and $recent -ccontains $_.Ref }))) {
            $item
        }
        elseif ($plan.Blocked) { Write-AvmLog "$($module.ModuleId) is blocked at $($plan.Blocked.Ref): $($plan.Blocked.Reason)" -Level Warning }
    }
}

function ConvertTo-AvmTerraformPublicationMatrix {
    param([object[]] $Work, [string[]] $TestEnvironmentModules)

    ConvertTo-Json -Compress -InputObject @(foreach ($item in $Work) {
            $group = if ($TestEnvironmentModules -ccontains $item.ModuleId) {
                'repository-sync-monorepo-test-identities'
            }
            else { "repository-sync-state-$($item.ModuleId)" }
            [ordered]@{
                'module-id' = $item.ModuleId; selection = $item.Selection; 'repository-id' = $item.RepositoryId
                'default-branch' = $item.DefaultBranch; 'concurrency-group' = $group
            }
        })
}

function ConvertTo-AvmTerraformPublicationRecord {
    param([object[]] $Results)

    ConvertTo-Json -Compress -InputObject @(foreach ($result in $Results) {
            [ordered]@{
                Status = $result.Status; Repository = $result.Repository; RegistryAddress = $result.RegistryAddress
                Version = $result.Version; Tag = $result.Tag; SourceTag = $result.SourceTag
            }
        })
}

function Invoke-AvmTerraformPublicationQueue {
    param([string] $Selection, [string] $SourceRoot, [string] $ToolsRoot, [string] $ModuleId, [long] $RepositoryId,
        [string] $DefaultBranch, [securestring] $AppPrivateKey)

    $modulePath = Get-AvmTerraformPublicationModulePath -Selection $Selection
    $versions = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    while ($true) {
        $result = Publish-AvmTerraformModule -Selection $Selection -SourceRoot $SourceRoot -ToolsRoot $ToolsRoot -ModuleId $ModuleId `
            -RepositoryId $RepositoryId -DefaultBranch $DefaultBranch -AppPrivateKey $AppPrivateKey -SkipModuleVersionCheck
        if ($result.Status -ceq 'NoWork') { return }
        if (-not $versions.Add($result.Version)) {
            throw [InvalidOperationException]::new("Terraform publication of '$modulePath' did not advance past $($result.Version).")
        }
        $result
        if ($Selection -cne $modulePath) { return }
    }
}