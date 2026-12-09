#Requires -Version 7.4

foreach ($file in @('IssueTriageCore', 'IssueTriageTarget', 'IssueTriageModuleScope', 'IssueTriagePullRequest',
        'IssueTriageDuplicate', 'IssueTriageRender', 'IssueTriageRelease')) {
    . (Join-Path -Path $PSScriptRoot -ChildPath 'lib' -AdditionalChildPath "$file.ps1")
}

function Invoke-AvmIssueTriageEvidence {
    <#
    .SYNOPSIS
        Gather the deterministic evidence files that the AVM issue triage agent reads.
    .DESCRIPTION
        Writes the label, issue, module scope, PR candidate, duplicate candidate, rendered
        comment block, and release status files to the output directory. Each section writes
        a conservative failure contract before it fetches anything and records failures as
        incomplete evidence, so a failed lookup never reads as a negative result. One failing
        section is reported as a warning and does not stop later sections.
    .PARAMETER Repository
        Repository that owns the issue, in owner/name form.
    .PARAMETER IssueNumber
        Issue to triage, exactly as the workflow received it.
    .PARAMETER Ecosystem
        Module ecosystem. Bicep resolves one module inside a monorepo and checks module tags.
    .PARAMETER WorkspacePath
        Checkout of the repository's default branch.
    .PARAMETER OutputDirectory
        Directory that receives the evidence files.
    .PARAMETER DefaultBranch
        Repository default branch, used to verify that merged fixes reached it.
    .EXAMPLE
        Invoke-AvmIssueTriageEvidence -Repository Azure/bicep-registry-modules -IssueNumber 7593 -Ecosystem bicep `
            -WorkspacePath $env:GITHUB_WORKSPACE -OutputDirectory /tmp/gh-aw/agent -DefaultBranch main
    .OUTPUTS
        None. Evidence is written to files in OutputDirectory.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Repository,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $IssueNumber,
        [Parameter(Mandatory)] [ValidateSet('bicep')] [string] $Ecosystem,
        [Parameter(Mandatory)] [string] $WorkspacePath,
        [Parameter(Mandatory)] [string] $OutputDirectory,
        [AllowEmptyString()] [string] $DefaultBranch = ''
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'
    if (-not $PSCmdlet.ShouldProcess($OutputDirectory, 'Write issue triage evidence files')) { return }
    $null = [IO.Directory]::CreateDirectory($OutputDirectory)
    $configuration = Get-AvmIssueTriageConfiguration
    $cache = @{}
    $validRepository = $Repository -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
    $validIssue = $IssueNumber -cmatch '^[1-9][0-9]*$'
    if (-not $validRepository -or -not $validIssue) {
        $exception = [ArgumentException]::new("Invalid repository '$Repository' or issue number '$IssueNumber'.")
        $cache['IssueError'] = [Management.Automation.ErrorRecord]::new($exception, 'InvalidTriageTarget', 'InvalidArgument', $IssueNumber)
    }

    $sections = [ordered]@{
        'label definitions'    = {
            if ($validRepository) { Save-AvmIssueTriageLabelDefinition -Repository $Repository -OutputDirectory $OutputDirectory }
            else { Write-AvmIssueTriageJsonFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'repo-labels.json') -InputObject @() }
        }
        'issue number'         = { Save-AvmIssueTriageTargetNumber -IssueNumber $IssueNumber -OutputDirectory $OutputDirectory }
        'issue type'           = { Save-AvmIssueTriageTargetType -Repository $Repository -IssueNumber $IssueNumber -OutputDirectory $OutputDirectory -Cache $cache }
        'issue state'          = { Save-AvmIssueTriageTargetState -Repository $Repository -IssueNumber $IssueNumber -OutputDirectory $OutputDirectory -Cache $cache }
        'issue state history'  = {
            if ($validRepository -and $validIssue) { Save-AvmIssueTriageTargetStateHistory -Repository $Repository -IssueNumber $IssueNumber -OutputDirectory $OutputDirectory }
            else { Write-AvmIssueTriageTextFile -Path (Join-Path -Path $OutputDirectory -ChildPath 'issue-state-history.json') -Content "{`"loaded`":false,`"events`":[]}`n" }
        }
        'module scope'         = { Save-AvmIssueTriageModuleScope -Repository $Repository -IssueNumber $IssueNumber -WorkspacePath $WorkspacePath -OutputDirectory $OutputDirectory -Configuration $configuration -Cache $cache }
        'PR candidates'        = { Save-AvmIssueTriagePullRequestEvidence -Repository $Repository -IssueNumber $IssueNumber -OutputDirectory $OutputDirectory -Configuration $configuration -Cache $cache }
        'duplicate candidates' = { Save-AvmIssueTriageDuplicateEvidence -Repository $Repository -IssueNumber $IssueNumber -OutputDirectory $OutputDirectory -Configuration $configuration -Cache $cache }
        'evidence blocks'      = { Save-AvmIssueTriageEvidenceBlock -OutputDirectory $OutputDirectory -Configuration $configuration }
        'release status'       = { Save-AvmIssueTriageReleaseStatus -Repository $Repository -DefaultBranch $DefaultBranch -OutputDirectory $OutputDirectory -Configuration $configuration }
    }

    foreach ($name in $sections.Keys) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        try { & $sections[$name] }
        catch {
            $message = "Issue triage $name evidence failed unexpectedly; its conservative fallback contract was kept: $($_.Exception.Message)"
            Write-Host "::warning::$($message.Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A'))"
        }
        Write-Host ('Issue triage {0} evidence took {1:N1}s.' -f $name, $timer.Elapsed.TotalSeconds)
    }
}
