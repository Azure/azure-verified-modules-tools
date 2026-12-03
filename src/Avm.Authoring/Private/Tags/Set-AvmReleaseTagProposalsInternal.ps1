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
        [object[]] $Proposal
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    foreach ($item in $Proposal) {
        if ($item.Reused -or -not $PSCmdlet.ShouldProcess(
                "$($item.Tag) at $TargetCommit", 'Create and push module release tag')) {
            continue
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
        if ($local.ExitCode -ne 0) {
            $annotationProperty = $item.PSObject.Properties['Annotation']
            $arguments = if ($null -ne $annotationProperty -and
                -not [string]::IsNullOrWhiteSpace([string]$annotationProperty.Value)) {
                @('tag', '--annotate', '--message', [string]$annotationProperty.Value,
                    $item.Tag, $TargetCommit)
            }
            else {
                @('tag', $item.Tag, $TargetCommit)
            }
            $null = Invoke-AvmProcess -FilePath $git -WorkingDirectory $Root `
                -ArgumentList $arguments
        }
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
        $confirmed = $false
        try {
            $push = Invoke-AvmProcess -FilePath $git -WorkingDirectory $Root `
                -ArgumentList @(
                    'push', 'origin',
                    "refs/tags/$($item.Tag):refs/tags/$($item.Tag)"
                ) -IgnoreExitCode -EnvVars $pushEnvironment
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
        }
        $item.Created = $true
    }
    return [pscustomobject[]]$Proposal
}
