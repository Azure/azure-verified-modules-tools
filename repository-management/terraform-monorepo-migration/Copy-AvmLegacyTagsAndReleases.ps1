#Requires -Version 7.4

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string] $LegacyRepo,

    [Parameter(Mandatory)]
    [string] $ModulePath,

    [Parameter(Mandatory)]
    [System.Collections.IDictionary] $TagMap,

    [switch] $Apply
)

$ErrorActionPreference = 'Stop'
$moduleRepo = 'Azure/avm'
$expectedTagMessagePrefix = 'Historical import from'

function Invoke-MigrationProcess {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $ArgumentList = @(),
        [string] $WorkingDirectory,
        [hashtable] $Environment
    )

    $manifest = Join-Path $PSScriptRoot '..' '..' 'src' 'Avm.Authoring' 'Avm.Authoring.psd1'
    $avmModule = Import-Module -Name $manifest -PassThru -Force
    $parameters = @{
        Executable = @(
            Get-Command -Name $FilePath -CommandType Application -ErrorAction Stop |
                Select-Object -First 1
        )[0].Source
        ArgumentsJson = ConvertTo-Json -InputObject @($ArgumentList) -Compress
        Directory = $null
        Environment = @{}
    }
    $parameters.Directory = $null
    if ($WorkingDirectory) { $parameters.Directory = $WorkingDirectory } else { $parameters.Directory = (Get-Location).ProviderPath }
    if ($Environment) { $parameters.Environment = $Environment }
    return & $avmModule {
        param($Executable, $ArgumentsJson, $Directory, $Environment)
        [string[]] $Arguments = @(
            $ArgumentsJson | ConvertFrom-Json |
                ForEach-Object { [string]$_ }
        )
        Invoke-AvmProcess -FilePath $Executable -ArgumentList $Arguments `
            -WorkingDirectory $Directory -EnvVars $Environment -IgnoreExitCode
    } $parameters.Executable $parameters.ArgumentsJson $parameters.Directory $parameters.Environment
}

function ConvertTo-AvmMigrationReleaseBody {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $LegacyBody,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [string] $Version,
        [AllowNull()] [string] $PreviousVersion
    )

    $normalizedModulePath = $ModulePath.Trim('/').Replace('\', '/')
    $target = $null
    if ($PreviousVersion) {
        $target = "https://github.com/Azure/avm/compare/$normalizedModulePath/$PreviousVersion...$normalizedModulePath/$Version"
    }
    else {
        $target = "https://github.com/Azure/avm/commits/$normalizedModulePath/$Version"
    }
    $lines = [regex]::Split($LegacyBody, '\r\n|\n|\r')
    $changed = $false
    for ($index = 0; $index -lt $lines.Count; $index++) {
        if ($lines[$index] -match '^\*\*Full Changelog\*\*:\s*https://github\.com/\S+\s*$') {
            $lines[$index] = "**Full Changelog**: $target"
            $changed = $true
        }
    }
    if (-not $changed) {
        throw [System.InvalidOperationException]::new('Legacy release body does not contain a Full Changelog line.')
    }
    return $lines -join "`n"
}

function Get-MigrationGhJson {
    param([Parameter(Mandatory)] [string[]] $ArgumentList)
    $result = Invoke-MigrationProcess -FilePath 'gh' -ArgumentList $ArgumentList `
        -Environment @{ GH_HOST = 'github.com'; GH_PROMPT_DISABLED = '1'; GITHUB_TOKEN = $null }
    if ($result.ExitCode -ne 0) {
        throw [System.InvalidOperationException]::new(
            "gh $($ArgumentList -join ' ') failed (exit $($result.ExitCode)): $($result.StdErr)")
    }
    return $result.StdOut
}

function Get-MigrationLegacyTagCommit {
    param([Parameter(Mandatory)] [string] $LegacyRepo, [Parameter(Mandatory)] [string] $Tag)
    $url = "https://github.com/$LegacyRepo.git"
    $result = Invoke-MigrationProcess -FilePath 'git' -ArgumentList @('ls-remote', '--tags', $url)
    if ($result.ExitCode -ne 0) {
        throw [System.InvalidOperationException]::new("Failed to inspect legacy repository tags: $($result.StdErr)")
    }
    $ref = "refs/tags/$Tag"
    $peeled = @($result.StdOut -split "`r?`n" | Where-Object { $_ -match "\s$([regex]::Escape($ref))\^\{\}$" })
    if ($peeled.Count -eq 1) {
        return ($peeled[0] -split '\s+', 2)[0].ToLowerInvariant()
    }
    $tagRef = @($result.StdOut -split "`r?`n" | Where-Object { $_ -match "\s$([regex]::Escape($ref))$" })
    if ($tagRef.Count -eq 1) {
        return ($tagRef[0] -split '\s+', 2)[0].ToLowerInvariant()
    }
    return $null
}

function Get-MigrationLatestRelease {
    $json = Get-MigrationGhJson -ArgumentList @(
        'release', 'list', '--repo', $moduleRepo, '--limit', '1000',
        '--json', 'tagName,isLatest'
    )
    $releases = @($json | ConvertFrom-Json)
    $latest = @($releases | Where-Object { $_.isLatest })
    if ($latest.Count -eq 1) {
        return $latest[0].tagName
    }
    return $null
}

function Get-MigrationReleaseBody {
    param([Parameter(Mandatory)] [string] $Repo, [Parameter(Mandatory)] [string] $Tag)
    $json = Get-MigrationGhJson -ArgumentList @(
        'release', 'view', $Tag, '--repo', $Repo, '--json', 'body'
    )
    $release = $json | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $release.body) { return '' }
    return [string]$release.body
}

function Test-MigrationReleaseExists {
    param([Parameter(Mandatory)] [string] $Repo, [Parameter(Mandatory)] [string] $Tag)
    $result = Invoke-MigrationProcess -FilePath 'gh' -ArgumentList @(
        'release', 'view', $Tag, '--repo', $Repo, '--json', 'body'
    ) -Environment @{ GH_HOST = 'github.com'; GH_PROMPT_DISABLED = '1'; GITHUB_TOKEN = $null }
    return $result.ExitCode -eq 0
}

function Get-MigrationMonorepoTagState {
    param([Parameter(Mandatory)] [string] $Tag, [Parameter(Mandatory)] [string] $Commit,
        [Parameter(Mandatory)] [string] $Message)
    $escapedTag = [uri]::EscapeDataString($Tag)
    $result = Invoke-MigrationProcess -FilePath 'gh' -ArgumentList @(
        'api', "repos/$moduleRepo/git/ref/tags/$escapedTag"
    ) -Environment @{ GH_HOST = 'github.com'; GH_PROMPT_DISABLED = '1'; GITHUB_TOKEN = $null }
    if ($result.ExitCode -ne 0) { return 'new' }
    $json = $result.StdOut
    if ([string]::IsNullOrWhiteSpace($json)) { return 'new' }
    $ref = $json | ConvertFrom-Json -AsHashtable -Depth 10 -ErrorAction Stop
    $tagObject = $null
    if ($ref -is [System.Collections.IDictionary]) { $tagObject = $ref['object'] } else { $tagObject = $ref.object }
    if ($null -eq $tagObject) { return 'new' }
    $tagObjectType = $null
    $tagObjectSha = $null
    if ($tagObject -is [System.Collections.IDictionary]) {
        $tagObjectType = $tagObject['type']
        $tagObjectSha = $tagObject['sha']
    }
    else {
        $tagObjectType = $tagObject.type
        $tagObjectSha = $tagObject.sha
    }
    if ($tagObjectType -ne 'tag') {
        return 'exists-differs'
    }
    $tagJson = Get-MigrationGhJson -ArgumentList @(
        'api', "repos/$moduleRepo/git/tags/$tagObjectSha"
    )
    $lsResult = Invoke-MigrationProcess -FilePath 'git' -ArgumentList @(
        'ls-remote', '--tags', "https://github.com/$moduleRepo.git",
        "refs/tags/$Tag", "refs/tags/$Tag^{}"
    )
    if ($lsResult.ExitCode -ne 0) { return 'exists-differs' }
    $peeledRef = "refs/tags/$Tag^{}"
    $peeledLine = @($lsResult.StdOut -split "`r?`n" | Where-Object {
        $_ -match ("\s" + [regex]::Escape($peeledRef) + '$')
    })
    if ($peeledLine.Count -ne 1) { return 'exists-differs' }
    $target = ($peeledLine[0] -split '\s+', 2)[0].ToLowerInvariant()
    if ($target -ceq $Commit -and $tagJson -match [regex]::Escape($Message)) { return 'exists-ok' }
    return 'exists-differs'
}

function Test-MigrationCommitAncestor {
    param([Parameter(Mandatory)] [string] $Commit)
    try {
        $json = Get-MigrationGhJson -ArgumentList @(
            'api', "repos/$moduleRepo/compare/$Commit...main"
        )
        $comparison = $json | ConvertFrom-Json -ErrorAction Stop
        return $null -ne $comparison.behind_by -and [int]$comparison.behind_by -eq 0
    }
    catch {
        return $false
    }
}

function Normalize-MigrationBody {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Body)
    return $Body.Replace("`r`n", "`n").Replace("`r", "`n")
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

try {
    $mapEntries = @($TagMap.GetEnumerator())
    $previousVersion = $null
    $rows = @()
    $preflightErrors = @()
    $tempRoot = $env:RUNNER_TEMP
    if (-not $tempRoot -and (Test-Path -LiteralPath 'Q:\tmp' -PathType Container)) {
        $tempRoot = 'Q:\tmp'
    }
    if (-not $tempRoot) { $tempRoot = [System.IO.Path]::GetTempPath() }
    $tempDirectory = Join-Path $tempRoot ("avm-tag-release-{0}" -f [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $tempDirectory -Force
    $currentLatest = Get-MigrationLatestRelease

    foreach ($entry in $mapEntries) {
        $legacyTag = [string]$entry.Key
        $targetCommit = [string]$entry.Value
        $version = $legacyTag -replace '^v', ''
        $monorepoTag = "$($ModulePath.Trim('/'))/$version"
        $legacyCommit = Get-MigrationLegacyTagCommit -LegacyRepo $LegacyRepo -Tag $legacyTag
        $tagMessage = "$expectedTagMessagePrefix $LegacyRepo refs/tags/$legacyTag (legacy commit $legacyCommit)."

        if ($legacyCommit -eq $null) {
            $preflightErrors += "Legacy tag '$legacyTag' does not exist."
        }
        elseif ([string]::IsNullOrWhiteSpace($legacyCommit)) {
            $preflightErrors += "Legacy tag '$legacyTag' could not be resolved."
        }
        if ($version -notmatch '^\d+\.\d+\.\d+$') {
            $preflightErrors += "Legacy tag '$legacyTag' does not produce a semantic version '$version'."
        }
        if (-not (Test-MigrationCommitAncestor -Commit $targetCommit)) {
            $preflightErrors += "Imported commit '$targetCommit' is not an ancestor of Azure/avm main."
        }

        $tagState = Get-MigrationMonorepoTagState -Tag $monorepoTag -Commit $targetCommit -Message $tagMessage
        if ($tagState -ceq 'exists-differs') {
            $preflightErrors += "Monorepo tag '$monorepoTag' exists but does not have the expected target or message."
        }

        $releaseState = 'none'
        $legacyBody = ''
        $expectedBody = $null
        $legacyLines = 0
        $expectedLines = 0
        if (Test-MigrationReleaseExists -Repo $LegacyRepo -Tag $legacyTag) {
            $legacyBody = Get-MigrationReleaseBody -Repo $LegacyRepo -Tag $legacyTag
            $legacyLines = ([regex]::Split($legacyBody.Replace("`r`n", "`n").Replace("`r", "`n"), "`n")).Count
            $expectedBody = ConvertTo-AvmMigrationReleaseBody `
                -LegacyBody $legacyBody -ModulePath $ModulePath -Version $version -PreviousVersion $previousVersion
            $expectedLines = ([regex]::Split($expectedBody, "`n")).Count
            $notePath = Join-Path $tempDirectory ("{0}.md" -f $monorepoTag.Replace('/', '-'))
            [System.IO.File]::WriteAllText($notePath, $expectedBody, [System.Text.UTF8Encoding]::new($false))

            $releaseExists = Test-MigrationReleaseExists -Repo $moduleRepo -Tag $monorepoTag
            if ($releaseExists) {
                $actualBody = Get-MigrationReleaseBody -Repo $moduleRepo -Tag $monorepoTag
                if ((Normalize-MigrationBody -Body $actualBody) -ceq
                        (Normalize-MigrationBody -Body $expectedBody)) {
                    $releaseState = 'exists-ok'
                }
                else {
                    $releaseState = 'exists-differs'
                }
            }
            else {
                $releaseState = 'new'
            }
            if ($releaseState -ceq 'exists-differs') {
                $preflightErrors += "Monorepo release '$monorepoTag' exists with differing notes."
            }
        }
        else {
            Write-Warning "Legacy tag '$legacyTag' has no legacy Release; it will get a tag only."
        }

        $rows += [pscustomobject]@{
            'legacy tag' = $legacyTag
            'legacy commit' = $legacyCommit
            'monorepo tag' = $monorepoTag
            'target commit' = $targetCommit
            'tag state' = $tagState
            'release state' = $releaseState
            'legacy lines' = $legacyLines
            'expected lines' = $expectedLines
            _legacyBody = $legacyBody
            _expectedBody = $expectedBody
            _notePath = $null
        }
        if ($expectedBody -ne $null) {
            $rows[-1]._notePath = Join-Path $tempDirectory ("{0}.md" -f $monorepoTag.Replace('/', '-'))
        }
        $previousVersion = $version
    }

    $rows |
        Format-Table -Property 'legacy tag', 'legacy commit', 'monorepo tag', 'target commit',
            'tag state', 'release state', 'legacy lines', 'expected lines' -Wrap |
        Out-String -Width 240 |
        Write-Host
    Write-Host "Current Latest release: $currentLatest"

    foreach ($row in $rows) {
        if ($row.'release state' -ceq 'exists-differs' -and $row._expectedBody -ne $null) {
            $actualBody = Get-MigrationReleaseBody -Repo $moduleRepo -Tag $row.'monorepo tag'
            $actualLines = @([regex]::Split((Normalize-MigrationBody -Body $actualBody), "`n"))
            $expectedLinesForDiff = @([regex]::Split((Normalize-MigrationBody -Body $row._expectedBody), "`n"))
            Write-Host "Changes for $($row.'monorepo tag'):"
            for ($index = 0; $index -lt [math]::Max($actualLines.Count, $expectedLinesForDiff.Count); $index++) {
                $actualLine = ''
                $expectedLine = ''
                if ($index -lt $actualLines.Count) { $actualLine = $actualLines[$index] }
                if ($index -lt $expectedLinesForDiff.Count) { $expectedLine = $expectedLinesForDiff[$index] }
                if ($actualLine -cne $expectedLine -and
                    ($actualLine -match '^\*\*Full Changelog\*\*:' -or $expectedLine -match '^\*\*Full Changelog\*\*:')) {
                    Write-Host "- $actualLine"
                    Write-Host "+ $expectedLine"
                }
            }
        }
    }

    if ($preflightErrors.Count -gt 0) {
        throw [System.InvalidOperationException]::new(
            "Preflight failed:`n- " + ($preflightErrors -join "`n- "))
    }

    if (-not $Apply) {
        Write-Host 'Dry run complete. No writes were made.'
        return
    }

    $cloneDirectory = Join-Path $tempDirectory 'avm'
    $clone = Invoke-MigrationProcess -FilePath 'git' -ArgumentList @(
        'clone', '--filter=blob:none', '--no-checkout',
        "https://github.com/$moduleRepo.git", $cloneDirectory
    )
    if ($clone.ExitCode -ne 0) {
        throw [System.InvalidOperationException]::new("Blobless clone failed: $($clone.StdErr)")
    }

    $newTagRows = @($rows | Where-Object { $_.'tag state' -ceq 'new' })
    foreach ($row in $newTagRows) {
        $fetch = Invoke-MigrationProcess -FilePath 'git' -ArgumentList @(
            'fetch', '--filter=blob:none', 'origin', $row.'target commit'
        ) -WorkingDirectory $cloneDirectory
        if ($fetch.ExitCode -ne 0) {
            throw [System.InvalidOperationException]::new("Failed to fetch commit $($row.'target commit'): $($fetch.StdErr)")
        }
        $tagMessage = "$expectedTagMessagePrefix $LegacyRepo refs/tags/$($row.'legacy tag') (legacy commit $($row.'legacy commit'))."
        $tag = Invoke-MigrationProcess -FilePath 'git' -ArgumentList @(
            'tag', '-a', $row.'monorepo tag', $row.'target commit', '-m', $tagMessage
        ) -WorkingDirectory $cloneDirectory
        if ($tag.ExitCode -ne 0) {
            throw [System.InvalidOperationException]::new("Failed to create tag '$($row.'monorepo tag')': $($tag.StdErr)")
        }
    }
    if ($newTagRows.Count -gt 0) {
        $pushArguments = @('push', 'origin') + @($newTagRows | ForEach-Object { $_.'monorepo tag' })
        $push = Invoke-MigrationProcess -FilePath 'git' -ArgumentList $pushArguments -WorkingDirectory $cloneDirectory
        if ($push.ExitCode -ne 0) {
            throw [System.InvalidOperationException]::new("Failed to push migration tags: $($push.StdErr)")
        }
    }

    foreach ($row in $rows) {
        if ($row.'release state' -ceq 'new') {
            $release = Invoke-MigrationProcess -FilePath 'gh' -ArgumentList @(
                'release', 'create', $row.'monorepo tag',
                '--repo', $moduleRepo,
                '--verify-tag',
                '--title', $row.'monorepo tag',
                '--notes-file', $row._notePath,
                '--latest=false'
            ) -Environment @{ GH_HOST = 'github.com'; GH_PROMPT_DISABLED = '1'; GITHUB_TOKEN = $null }
            if ($release.ExitCode -ne 0) {
                throw [System.InvalidOperationException]::new("Failed to create release '$($row.'monorepo tag')': $($release.StdErr)")
            }
        }
    }

    foreach ($row in $rows) {
        $monorepoTag = $row.'monorepo tag'
        $targetCommit = $row.'target commit'
        $verifiedCommit = Get-MigrationLegacyTagCommit -LegacyRepo $moduleRepo -Tag $monorepoTag
        if ($verifiedCommit -cne $targetCommit) {
            throw [System.InvalidOperationException]::new(
                "Verified tag '$monorepoTag' resolved to '$verifiedCommit', expected '$targetCommit'.")
        }
        if ($row.'release state' -ceq 'new') {
            $actualBody = Get-MigrationReleaseBody -Repo $moduleRepo -Tag $row.'monorepo tag'
            if ((Normalize-MigrationBody -Body $actualBody) -cne
                    (Normalize-MigrationBody -Body $row._expectedBody)) {
                throw [System.InvalidOperationException]::new(
                    "Verified release '$($row.'monorepo tag')' notes do not match the expected body.")
            }
        }
    }

    $latestAfter = Get-MigrationLatestRelease
    if ($latestAfter -cne $currentLatest) {
        if ([string]::IsNullOrWhiteSpace($currentLatest)) {
            throw [System.InvalidOperationException]::new("Latest release moved from no previous Latest to '$latestAfter'.")
        }
        $restore = Invoke-MigrationProcess -FilePath 'gh' -ArgumentList @(
            'release', 'edit', $currentLatest, '--repo', $moduleRepo, '--latest'
        ) -Environment @{ GH_HOST = 'github.com'; GH_PROMPT_DISABLED = '1'; GITHUB_TOKEN = $null }
        if ($restore.ExitCode -ne 0) {
            throw [System.InvalidOperationException]::new("Failed to restore Latest release '$currentLatest': $($restore.StdErr)")
        }
        if ((Get-MigrationLatestRelease) -cne $currentLatest) {
            throw [System.InvalidOperationException]::new("Latest release could not be restored to '$currentLatest'.")
        }
        Write-Warning "Latest changed to '$latestAfter'; restored '$currentLatest'."
    }
    Write-Host 'Apply and verification complete.'
}
catch {
    Write-Error $_.Exception.Message
    exit 1
}
finally {
    if ($tempDirectory -and (Test-Path -LiteralPath $tempDirectory)) {
        Remove-Item -LiteralPath $tempDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
