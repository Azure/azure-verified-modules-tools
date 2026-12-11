function Publish-AvmTerraformModule {
    <#
    .SYNOPSIS
        Deliver one released Terraform module to its publishing repository.

    .DESCRIPTION
        Selects the next valid annotated tag on Azure/avm main and stages
        the projected snapshot, immutable legacy tag, and GitHub Release.
        Run under the repository-sync module lock. The workflow verifies the
        Registry install and promotes the legacy default branch separately.

    .PARAMETER Selection
        A canonical Terraform module path or the exact full source tag.

    .PARAMETER SourceRoot
        A full Azure/avm checkout at the current main commit.

    .PARAMETER ToolsRoot
        The reviewed Tools checkout containing the central publishing files.

    .PARAMETER RepositoryId
        The verified GitHub database ID of the publishing repository.

    .PARAMETER ModuleId
        The canonical module name used to acquire the repository-sync lock.

    .PARAMETER DefaultBranch
        The verified default branch of the publishing repository.

    .PARAMETER AppPrivateKey
        The existing AVM GitHub App private key, supplied only by Tools.

    .PARAMETER RulesetsVerified
        Confirm that an operator verified the source and destination rulesets,
        including the bypass lists hidden from the read-only workflow token.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery version check for a reviewed source build.

    .OUTPUTS
        PSCustomObject with the publication status and, on delivery, the
        destination tag object, snapshot commit, tree and expected parent.

    .EXAMPLE
        PS> Publish-AvmTerraformModule -Selection 'tf/ptn/example-repo/0.1.4' -SourceRoot $source -ToolsRoot $tools -ModuleId avm-ptn-example-repo -RepositoryId 1015344414 -DefaultBranch main -AppPrivateKey $key -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Selection,
        [Parameter(Mandatory)] [string] $SourceRoot,
        [Parameter(Mandatory)] [string] $ToolsRoot,
        [Parameter(Mandatory)] [string] $ModuleId,
        [Parameter(Mandatory)] [ValidateRange(1, [long]::MaxValue)] [long] $RepositoryId,
        [Parameter(Mandatory)] [string] $DefaultBranch,
        [Parameter(Mandatory)] [securestring] $AppPrivateKey,
        [switch] $RulesetsVerified,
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
    $sourceRules = Invoke-AvmTerraformPublicationApi -Endpoint 'repos/Azure/avm/rules/branches/main'
    if ($sourceRules.type -cnotcontains 'non_fast_forward' -or $sourceRules.type -cnotcontains 'pull_request') {
        throw [AvmConfigurationException]::new('Azure/avm main lacks required publication protections.')
    }
    Assert-AvmTerraformPublicationRuleset -Repository 'Azure/avm' -Name 'Terraform release tag immutability' `
        -Target tag -Includes 'refs/tags/tf/**/*' -Rules @('update', 'deletion', 'non_fast_forward')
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
        $inventory = [IO.Directory]::CreateDirectory((Join-Path $work.FullName 'destination'))
        $destination = Get-AvmTerraformPublicationDestinationState -Root $inventory.FullName -Repository $module.Repository -DefaultBranch $DefaultBranch
        $tags = @(Get-AvmTerraformPublicationSourceTag -Root $checkout -Main $main -Module $module -Published $destination.Published)
        $rows = @(Select-AvmTerraformPublicationVersion -ModulePath $path -ModuleId $module.ModuleId `
                -Repository $module.Repository -ExpectedRepositoryId $RepositoryId -RepositoryId $RepositoryId `
                -SourceTags $tags -LegacyTags $destination.LegacyTags -PublishedLegacyReleaseTags $destination.Published)
        $next = $rows | Where-Object Status -EQ 'Pending' | Select-Object -First 1
        $requested = $rows | Where-Object Ref -CEQ "refs/tags/$Selection" | Select-Object -First 1
        if ($destination.Pending.Count -and (-not $next -or $destination.Pending[0] -cne "v$($next.Version)")) {
            throw [AvmConfigurationException]::new('The staged publication does not match the next source version.')
        }
        if ($requested -and $requested.Status -ceq 'Historical') { return [pscustomobject]@{ Status = 'AlreadyPublished' } }
        if ($Selection -cne $path -and (-not $next -or $next.Ref -cne "refs/tags/$Selection")) {
            throw [AvmConfigurationException]::new("Requested tag '$Selection' is not the next pending Terraform publication.")
        }
        if (-not $next) {
            $blocked = $rows | Where-Object {
                $_.Status -ceq 'Blocked' -or ($_.Status -ceq 'Rejected' -and
                    $_.Reason -cnotin 'Invalid version', 'Version is older than verified history')
            } | Select-Object -First 1
            if ($blocked) { throw [AvmConfigurationException]::new("$($blocked.Ref): $($blocked.Reason)") }
            return [pscustomobject]@{ Status = 'NoWork' }
        }
        $tag = $next.Ref.Substring('refs/tags/'.Length)
        if (-not $PSCmdlet.ShouldProcess($module.Repository, "Deliver $tag")) {
            return [pscustomobject]@{ Status = 'Preview'; SourceTag = $tag }
        }
        if (-not $RulesetsVerified) {
            throw [AvmConfigurationException]::new('Verify the publication ruleset bypass lists before authorizing delivery.')
        }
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
            Repository = $module.Repository; RepositoryId = $RepositoryId; DefaultBranch = $DefaultBranch
            RegistryAddress = $module.RegistryAddress; Version = $next.Version; SourceTag = $tag
        } -PassThru
    }
    finally {
        Remove-Item -LiteralPath $work.FullName -Recurse -Force -WhatIf:$false -Confirm:$false `
            -ProgressAction SilentlyContinue -ErrorAction Continue
    }
}
