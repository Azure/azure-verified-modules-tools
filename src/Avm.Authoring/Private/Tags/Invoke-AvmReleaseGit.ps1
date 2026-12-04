function Invoke-AvmReleaseGit {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $Root,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [switch] $Remote,
        [switch] $AllowFailure
    )

    $maximum = if ($Remote) { 3 } else { 1 }
    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop |
            Select-Object -First 1).Source
    for ($attempt = 1; $attempt -le $maximum; $attempt++) {
        try {
            $result = Invoke-AvmProcess -FilePath $git -ArgumentList $Arguments `
                -WorkingDirectory $Root -EnvVars @{ GIT_TERMINAL_PROMPT = '0' } `
                -TimeoutSec 120 -IgnoreExitCode
        }
        catch [TimeoutException] {
            if ($attempt -eq $maximum) { throw }
            Write-AvmLog "Git $($Arguments[0]) timed out on attempt $attempt of $maximum; retrying the read." `
                -Level Warning
            Start-Sleep -Seconds (2 * $attempt)
            continue
        }
        if ($result.ExitCode -eq 0) { return $result }
        if ($attempt -lt $maximum) { Start-Sleep -Seconds (2 * $attempt) }
    }
    if ($AllowFailure) { return $result }
    throw [InvalidOperationException]::new(
        "Git $($Arguments[0]) failed after $maximum attempt(s): $($result.StdErr)")
}
