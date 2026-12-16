function Assert-AvmReleaseTagInternal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string] $Ref,
        [Parameter(Mandatory)] [string] $TargetCommit,
        [string] $Annotation,
        [string] $TaggerName,
        [string] $TaggerEmail
    )

    $target = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('rev-parse', "${Ref}^{}")
    if ($target.StdOut.Trim() -cne $TargetCommit) {
        throw [InvalidOperationException]::new(
            "Release tag '$Ref' does not point to the expected commit.")
    }
    if ([string]::IsNullOrWhiteSpace($Annotation)) { return }
    $type = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('cat-file', '-t', $Ref)
    if ($type.StdOut.Trim() -cne 'tag') {
        throw [InvalidOperationException]::new(
            "Release tag '$Ref' must be annotated.")
    }
    $object = Invoke-AvmReleaseGit -Root $Root `
        -Arguments @('cat-file', 'tag', $Ref)
    $separator = $object.StdOut.IndexOf("`n`n", [StringComparison]::Ordinal)
    if ($separator -lt 0) {
        throw [InvalidOperationException]::new(
            "Release tag '$Ref' has no annotation boundary.")
    }
    $headers = $object.StdOut.Substring(0, $separator)
    $message = $object.StdOut.Substring($separator + 2)
    if ($message -cne $Annotation) {
        throw [InvalidOperationException]::new(
            "Release tag '$Ref' annotation differs from the approved proposal.")
    }
    if ([string]::IsNullOrWhiteSpace($TaggerName) -or
        [string]::IsNullOrWhiteSpace($TaggerEmail) -or
        $headers -cnotmatch (
            "(?m)^tagger " + [regex]::Escape($TaggerName) +
            " <" + [regex]::Escape($TaggerEmail) + "> [0-9]+ [+-][0-9]{4}$"
        )) {
        throw [InvalidOperationException]::new(
            "Release tag '$Ref' tagger identity differs from the approved proposal.")
    }
}

function Get-AvmReleaseTagVerificationRef {
    return "refs/avm-release-verification/$([guid]::NewGuid().ToString('N'))"
}

function Set-AvmReleaseTagProposalsInternal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAlignAssignmentStatement', '',
        Justification = 'The push environment uses Git configuration field names as keys.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseConsistentIndentation', '',
        Justification = 'The multiline process argument list is grouped for readability.')]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory)]
        [string] $Root,

        [Parameter(Mandatory)]
        [string] $TargetCommit,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Proposal,

        [AllowEmptyString()]
        [string] $RequiredRemoteBranch = ''
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    foreach ($item in $Proposal) {
        if (-not $item.Reused -and -not $PSCmdlet.ShouldProcess(
                "$($item.Tag) at $TargetCommit",
                'Create and push module release tag')) {
            continue
        }
        $annotationProperty = $item.PSObject.Properties['Annotation']
        $annotation = if ($null -ne $annotationProperty) {
            [string]$annotationProperty.Value
        }
        else { '' }
        $taggerNameProperty = $item.PSObject.Properties['TaggerName']
        $taggerEmailProperty = $item.PSObject.Properties['TaggerEmail']
        $taggerName = if ($null -ne $taggerNameProperty) {
            [string]$taggerNameProperty.Value
        }
        else { '' }
        $taggerEmail = if ($null -ne $taggerEmailProperty) {
            [string]$taggerEmailProperty.Value
        }
        else { '' }
        if (-not [string]::IsNullOrWhiteSpace($annotation) -and (
                [string]::IsNullOrWhiteSpace($taggerName) -or
                [string]::IsNullOrWhiteSpace($taggerEmail))) {
            throw [InvalidOperationException]::new(
                "Release tag '$($item.Tag)' requires an approved tagger identity.")
        }
        $local = Invoke-AvmReleaseGit -Root $Root -Arguments @(
            'rev-parse', '-q', '--verify', "refs/tags/$($item.Tag)^{}"
        ) -AllowFailure
        if ($local.ExitCode -eq 0 -and $local.StdOut.Trim() -cne $TargetCommit) {
            throw [InvalidOperationException]::new(
                "Local tag $($item.Tag) points to a different commit.")
        }
        $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop |
                Select-Object -First 1).Source
        if ($item.Reused) {
            if ([string]::IsNullOrWhiteSpace($annotation)) {
                continue
            }
            $verificationRef = Get-AvmReleaseTagVerificationRef
            try {
                $null = Invoke-AvmReleaseGit -Root $Root -Arguments @(
                    'fetch', '--no-tags', 'origin',
                    "refs/tags/$($item.Tag):$verificationRef"
                ) -Remote
                Assert-AvmReleaseTagInternal -Root $Root -Ref $verificationRef `
                    -TargetCommit $TargetCommit -Annotation $annotation `
                    -TaggerName $taggerName -TaggerEmail $taggerEmail
            }
            finally {
                $null = Invoke-AvmReleaseGit -Root $Root `
                    -Arguments @('update-ref', '-d', $verificationRef) `
                    -AllowFailure
            }
            continue
        }
        if ($local.ExitCode -ne 0) {
            $arguments = if (-not [string]::IsNullOrWhiteSpace($annotation)) {
                @(
                    '-c', "user.name=$taggerName",
                    '-c', "user.email=$taggerEmail",
                    'tag', '--annotate', '--cleanup=verbatim',
                    '--message', $annotation,
                    $item.Tag, $TargetCommit)
            }
            else {
                @('tag', $item.Tag, $TargetCommit)
            }
            $null = Invoke-AvmProcess -FilePath $git -WorkingDirectory $Root `
                -ArgumentList $arguments
        }
        Assert-AvmReleaseTagInternal -Root $Root `
            -Ref "refs/tags/$($item.Tag)" -TargetCommit $TargetCommit `
            -Annotation $annotation -TaggerName $taggerName `
            -TaggerEmail $taggerEmail
        if ([string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
            throw [InvalidOperationException]::new(
                'The release-tag job requires its scoped GitHub token.')
        }
        $authorization = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes("x-access-token:$env:GITHUB_TOKEN"))
        $pushEnvironment = @{
            GIT_TERMINAL_PROMPT = '0'
            GIT_CONFIG_COUNT = '1'
            GIT_CONFIG_KEY_0 = 'http.https://github.com/.extraheader'
            GIT_CONFIG_VALUE_0 = "AUTHORIZATION: basic $authorization"
        }
        if (-not [string]::IsNullOrWhiteSpace($RequiredRemoteBranch)) {
            $remoteBranch = (Invoke-AvmReleaseGit -Root $Root -Arguments @(
                    'ls-remote', '--refs', 'origin', $RequiredRemoteBranch
                ) -Remote).StdOut.Trim()
            if ($remoteBranch -cne "$TargetCommit`t$RequiredRemoteBranch") {
                throw [AvmConfigurationException]::new(
                    "The required remote branch '$RequiredRemoteBranch' changed after release approval; use a fresh selection and retry.")
            }
        }
        $confirmed = $false
        $pushArguments = @(
            'push', 'origin',
            "refs/tags/$($item.Tag):refs/tags/$($item.Tag)"
        )
        try {
            $push = Invoke-AvmProcess -FilePath $git -WorkingDirectory $Root `
                -ArgumentList $pushArguments -IgnoreExitCode -EnvVars $pushEnvironment
            $confirmed = $push.ExitCode -eq 0
        }
        catch [TimeoutException] {
            Write-AvmLog (
                "Publishing $($item.Tag) timed out; checking the remote result without replaying the push."
            ) -Level Warning
        }
        if (-not $confirmed) {
            $reconciled = Get-AvmReleaseRemoteTags -Root $Root `
                -Pattern "$($item.Tag)*"
            if (-not $reconciled.ContainsKey($item.Tag) -or
                $reconciled[$item.Tag] -cne $TargetCommit) {
                throw [InvalidOperationException]::new(
                    "Publishing $($item.Tag) failed; no mutation was retried.")
            }
            if ([string]::IsNullOrWhiteSpace($annotation)) {
                $item.Created = $true
                continue
            }
            $verificationRef = Get-AvmReleaseTagVerificationRef
            try {
                $null = Invoke-AvmReleaseGit -Root $Root -Arguments @(
                    'fetch', '--no-tags', 'origin',
                    "refs/tags/$($item.Tag):$verificationRef"
                ) -Remote
                Assert-AvmReleaseTagInternal -Root $Root -Ref $verificationRef `
                    -TargetCommit $TargetCommit -Annotation $annotation `
                    -TaggerName $taggerName -TaggerEmail $taggerEmail
            }
            finally {
                $null = Invoke-AvmReleaseGit -Root $Root `
                    -Arguments @('update-ref', '-d', $verificationRef) `
                    -AllowFailure
            }
        }
        $item.Created = $true
    }
    return [pscustomobject[]]$Proposal
}
