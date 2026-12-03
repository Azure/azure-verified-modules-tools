function New-AvmUpgradeFinding {
    <#
    .SYNOPSIS
        Build one upgrade test finding.

    .DESCRIPTION
        Severity 'fail' fails the test, 'inconclusive' means the test could not
        reach a verdict, 'review' asks a person to look, and 'info' records an
        expected or allowed change.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Factory function; returns a new pscustomobject and mutates no external state.')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $Rule,

        [Parameter(Mandatory)]
        [ValidateSet('fail', 'inconclusive', 'review', 'info')]
        [string] $Severity,

        [Parameter(Mandatory)]
        [string] $Message,

        [string] $Address,

        [string] $ResourceId
    )

    [pscustomobject][ordered]@{
        Rule       = $Rule
        Severity   = $Severity
        Address    = if ($Address) { $Address } else { $null }
        ResourceId = if ($ResourceId) { $ResourceId } else { $null }
        Message    = $Message
    }
}

function Get-AvmUpgradeStatus {
    <#
    .SYNOPSIS
        Reduce findings to 'fail', 'inconclusive' or 'pass'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Finding
    )

    if (@($Finding | Where-Object { $_.Severity -ceq 'fail' }).Count -gt 0) { return 'fail' }
    if (@($Finding | Where-Object { $_.Severity -ceq 'inconclusive' }).Count -gt 0) { return 'inconclusive' }
    return 'pass'
}

function ConvertTo-AvmUpgradeReportMarkdown {
    <#
    .SYNOPSIS
        Render one upgrade test case as Markdown for a pull request.

    .DESCRIPTION
        Each -Redaction entry is a hashtable with a 'pattern' regular
        expression and its 'replacement', applied to the rendered text so
        values such as subscription IDs stay out of published reports.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Case,

        [AllowEmptyCollection()]
        [System.Collections.IDictionary[]] $Redaction = @()
    )

    $escape = { param([string] $Text) ($Text -replace '\|', '\|' -replace '\r?\n', ' ') }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add(('### Upgrade test `{0}`: {1}' -f $Case.Example, $Case.Status.ToUpperInvariant()))
    if ($Case.PSObject.Properties['ReplacedBy'] -and $Case.ReplacedBy) {
        $lines.Add('')
        $lines.Add(('Not counted: `{0}` ran in its place.' -f $Case.ReplacedBy))
    }
    $lines.Add('')
    $lines.Add(('Baseline `{0}` -> `{1}`. {2}' -f $Case.Baseline, $Case.Candidate, $Case.Setup))
    $lines.Add('')
    $lines.Add('| Step | Result |')
    $lines.Add('| --- | --- |')
    foreach ($step in $Case.Steps) {
        $lines.Add(('| {0} | {1} |' -f (& $escape $step.Step), (& $escape $step.Result)))
    }
    $visible = @($Case.Findings | Where-Object { $_.Severity -cne 'info' })
    if ($visible.Count -gt 0) {
        $lines.Add('')
        $lines.Add('| Severity | Rule | Resource | Detail |')
        $lines.Add('| --- | --- | --- | --- |')
        foreach ($finding in $visible) {
            $resource = if ($finding.Address) { '`{0}`' -f $finding.Address } elseif ($finding.ResourceId) { '`{0}`' -f $finding.ResourceId } else { '' }
            $lines.Add(('| {0} | {1} | {2} | {3} |' -f $finding.Severity, $finding.Rule, (& $escape $resource), (& $escape $finding.Message)))
        }
    }
    $allowed = @($Case.Findings | Where-Object { $_.Severity -ceq 'info' })
    if ($allowed.Count -gt 0) {
        $lines.Add('')
        $lines.Add('Expected or allowed by module configuration:')
        foreach ($finding in $allowed) {
            $lines.Add(('- `{0}`: {1}' -f $(if ($finding.Address) { $finding.Address } else { $finding.ResourceId }), $finding.Message))
        }
    }
    if (@($Case.Updates).Count -gt 0) {
        $lines.Add('')
        $lines.Add(('<details><summary>In-place updates in the upgrade plan ({0})</summary>' -f @($Case.Updates).Count))
        $lines.Add('')
        foreach ($update in $Case.Updates) {
            $lines.Add(('- `{0}`: {1}' -f $update.Address, (($update.ChangedPaths | ForEach-Object { '`{0}`' -f $_ }) -join ', ')))
        }
        $lines.Add('')
        $lines.Add('</details>')
    }
    $structural = @($Case.Moves) + @($Case.Imports) + @($Case.Forgotten) + @($Case.Created)
    if ($structural.Count -gt 0) {
        $lines.Add('')
        $lines.Add(('<details><summary>Moves ({0}), imports ({1}), forgotten ({2}), created ({3})</summary>' -f @($Case.Moves).Count, @($Case.Imports).Count, @($Case.Forgotten).Count, @($Case.Created).Count))
        $lines.Add('')
        foreach ($move in $Case.Moves) { $lines.Add(('- moved `{0}` -> `{1}`' -f $move.From, $move.To)) }
        foreach ($import in $Case.Imports) { $lines.Add(('- imported `{0}`' -f $import)) }
        foreach ($forget in $Case.Forgotten) { $lines.Add(('- forgotten `{0}`' -f $forget)) }
        foreach ($create in $Case.Created) { $lines.Add(('- created `{0}`' -f $create)) }
        $lines.Add('')
        $lines.Add('</details>')
    }
    $text = ($lines -join "`n") + "`n"
    foreach ($rule in $Redaction) {
        $text = [regex]::Replace($text, [string]$rule['pattern'], [string]$rule['replacement'])
    }
    return $text
}

function Export-AvmUpgradeReport {
    <#
    .SYNOPSIS
        Write an upgrade test case as upgrade-report.json and upgrade-report.md.

    .DESCRIPTION
        The JSON report keeps every value. -Redaction applies to the Markdown
        report only, which is the one published to pull requests.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [pscustomobject] $Case,

        [Parameter(Mandatory)]
        [string] $Directory,

        [AllowEmptyCollection()]
        [System.Collections.IDictionary[]] $Redaction = @()
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $null = New-Item -ItemType Directory -Path $Directory -Force
    $encoding = [System.Text.UTF8Encoding]::new($false)
    $jsonPath = Join-Path $Directory 'upgrade-report.json'
    $markdownPath = Join-Path $Directory 'upgrade-report.md'
    [System.IO.File]::WriteAllText($jsonPath, (ConvertTo-Json -InputObject $Case -Depth 12) + "`n", $encoding)
    [System.IO.File]::WriteAllText($markdownPath, (ConvertTo-AvmUpgradeReportMarkdown -Case $Case -Redaction $Redaction), $encoding)
    return $markdownPath
}
