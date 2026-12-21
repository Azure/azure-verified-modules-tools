function Invoke-AvmPSRepositoryOperation {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Action,
        [switch] $Legacy,
        [switch] $All,
        [string[]] $Repository
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $repositories = @(if ($Legacy) {
            Get-PSRepository -ErrorAction Stop
        }
        else {
            Get-PSResourceRepository -ErrorAction Stop | Sort-Object Priority, Name
        })
    if ($repositories.Count -eq 0) {
        throw [InvalidOperationException]::new('No PowerShell repositories are configured. Register a repository before installing or checking for modules.')
    }

    if ($PSBoundParameters.ContainsKey('Repository')) {
        $repositories = @($repositories | Where-Object { $_.Name -in $Repository })
        if ($repositories.Count -eq 0) {
            throw [InvalidOperationException]::new('None of the selected PowerShell repositories are still configured. Refresh the module version check and try again.')
        }
    }

    $succeeded = $false
    $repositoryFailureMessages = [Collections.Generic.List[string]]::new()
    foreach ($configuredRepository in $repositories) {
        try {
            if (-not $All) {
                return & $Action ([string]$configuredRepository.Name) $configuredRepository
            }
            $result = @(& $Action ([string]$configuredRepository.Name) $configuredRepository)
            $succeeded = $true
            $result
        }
        catch [System.OperationCanceledException] {
            throw
        }
        catch {
            $lastFailure = $_
            $repositoryFailureDetail = if ($null -ne $_.ErrorDetails -and -not [string]::IsNullOrWhiteSpace($_.ErrorDetails.Message)) {
                $_.ErrorDetails.Message
            }
            else {
                $_.Exception.Message
            }
            $repositoryFailureMessage = Protect-AvmBicepDiagnosticText -Text (
                "PowerShell repository '$($configuredRepository.Name)' failed: $repositoryFailureDetail")
            $repositoryFailureMessages.Add($repositoryFailureMessage)
            Write-Verbose $repositoryFailureMessage
        }
    }
    if (-not $succeeded) {
        $lastFailure.ErrorDetails = [System.Management.Automation.ErrorDetails]::new(
            "No configured PowerShell repository could complete the operation.`n" +
            ($repositoryFailureMessages -join "`n") +
            "`nCheck the failing repositories' availability and authentication settings. Install-Module uses separate PowerShellGet repository settings.")
        throw $lastFailure
    }
}
