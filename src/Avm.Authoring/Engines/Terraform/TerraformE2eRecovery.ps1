function Write-AvmTerraformE2eRecoveryState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAlignAssignmentStatement', '',
        Justification = 'Recovery fields intentionally match the persisted JSON contract.')]
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $ModuleRoot,
        [Parameter(Mandatory)][string] $Example
    )

    $repositoryRoot = (Invoke-AvmProcess -FilePath git -WorkingDirectory $ModuleRoot `
            -ArgumentList @('rev-parse', '--show-toplevel')).StdOut.Trim()
    $state = [ordered]@{
        schemaVersion = 1
        repository = [string]$env:GITHUB_REPOSITORY
        commit = (Invoke-AvmProcess -FilePath git -WorkingDirectory $ModuleRoot `
                -ArgumentList @('rev-parse', 'HEAD')).StdOut.Trim()
        modulePath = [System.IO.Path]::GetRelativePath(
            $repositoryRoot, $ModuleRoot).Replace('\', '/')
        example = $Example
    }
    if ($PSCmdlet.ShouldProcess($Path, 'Persist Terraform E2E recovery state')) {
        $parent = Split-Path -Parent $Path
        $null = New-Item -ItemType Directory -Path $parent -Force
        [System.IO.File]::WriteAllText(
            $Path,
            (ConvertTo-Json -InputObject $state -Depth 10) + "`n",
            [System.Text.UTF8Encoding]::new($false))
    }
}

function Read-AvmTerraformE2eRecoveryState {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param([Parameter(Mandatory)][string] $Path)

    $json = Read-AvmMetadataJson -Path $Path
    $state = ConvertFrom-AvmStrictJson -Json $json -Description 'Terraform E2E recovery state'
    $required = @('schemaVersion', 'repository', 'commit', 'modulePath', 'example')
    foreach ($name in $required) {
        if (-not $state.Contains($name)) {
            throw [AvmConfigurationException]::new(
                "Terraform E2E recovery state is missing '$name'.")
        }
    }
    if (($state.schemaVersion -isnot [long] -and $state.schemaVersion -isnot [int]) -or
        $state.schemaVersion -ne 1 -or
        $state.commit -isnot [string] -or $state.commit -cnotmatch '^[0-9a-f]{40}$' -or
        $state.repository -isnot [string] -or
        $state.modulePath -isnot [string] -or $state.modulePath.Split('/') -contains '..' -or
        $state.example -isnot [string] -or $state.example -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        throw [AvmConfigurationException]::new(
            'Terraform E2E recovery state is invalid.')
    }
    return $state
}

function Invoke-AvmTerraformE2eRecoveryInternal {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)][string] $RepositoryRoot,
        [Parameter(Mandatory)][string] $StatePath,
        [switch] $AllowPathFallback
    )

    $state = Read-AvmTerraformE2eRecoveryState -Path $StatePath
    $root = (Resolve-Path -LiteralPath $RepositoryRoot -ErrorAction Stop).ProviderPath
    $head = (Invoke-AvmProcess -FilePath git -WorkingDirectory $root `
            -ArgumentList @('rev-parse', 'HEAD')).StdOut.Trim()
    if ($head -cne $state.commit) {
        throw [AvmConfigurationException]::new(
            "Terraform E2E recovery requires the exact state commit $($state.commit); checkout is $head.")
    }
    if (-not [string]::IsNullOrWhiteSpace($state.repository) -and
        -not [string]::IsNullOrWhiteSpace($env:GITHUB_REPOSITORY) -and
        $state.repository -cne $env:GITHUB_REPOSITORY) {
        throw [AvmConfigurationException]::new(
            "Terraform E2E recovery repository '$($state.repository)' does not match '$env:GITHUB_REPOSITORY'.")
    }
    $moduleRoot = [System.IO.Path]::GetFullPath((Join-Path $root $state.modulePath))
    $prefix = $root.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    if (-not $moduleRoot.StartsWith($prefix, [StringComparison]::Ordinal)) {
        throw [AvmConfigurationException]::new(
            'Terraform E2E recovery module path leaves the checkout.')
    }
    $exampleRoot = Join-Path -Path $moduleRoot -ChildPath 'examples' `
        -AdditionalChildPath $state.example
    if (-not (Test-Path -LiteralPath $exampleRoot -PathType Container)) {
        throw [AvmConfigurationException]::new(
            "Terraform E2E recovery example '$($state.example)' does not exist at the recorded commit.")
    }
    if (-not $PSCmdlet.ShouldProcess(
            "$($state.modulePath)/examples/$($state.example)",
            'Resume Terraform E2E destruction from persisted state')) {
        return [pscustomobject]@{ Status = 'planned'; StatePath = $StatePath }
    }
    $context = Get-AvmModuleContextInternal -Path $moduleRoot -Ecosystem terraform
    if ($context.Ecosystem -cne 'terraform') {
        throw [AvmConfigurationException]::new(
            'Terraform E2E recovery state does not identify a Terraform module root.')
    }
    $envVars = ConvertFrom-AvmDotEnv -Path (Join-Path $exampleRoot '.env')
    $envVars = Get-AvmTerraformAuthenticationEnvironment -Environment $envVars
    $tool = Resolve-AvmTool -Name terraform -ModuleRoot $moduleRoot `
        -AllowPathFallback:$AllowPathFallback
    $init = Invoke-AvmProcess -FilePath $tool.Path `
        -ArgumentList @('init', '-upgrade', '-input=false', '-no-color') `
        -WorkingDirectory $exampleRoot -EnvVars $envVars `
        -StreamOutput -IgnoreExitCode -RetryNetworkFailure
    if ($init.ExitCode -ne 0) {
        throw [AvmProcessException]::new(
            'Terraform E2E recovery initialization failed.')
    }
    $destroy = Invoke-AvmProcess -FilePath $tool.Path `
        -ArgumentList @('destroy', '-auto-approve', '-input=false', '-no-color') `
        -WorkingDirectory $exampleRoot -EnvVars $envVars `
        -StreamOutput -IgnoreExitCode
    if ($destroy.ExitCode -ne 0) {
        throw [AvmProcessException]::new(
            'Terraform E2E recovery destruction failed; retain the recovery state.')
    }
    Remove-Item -LiteralPath $StatePath -Force
    return [pscustomobject]@{ Status = 'pass'; StatePath = $StatePath }
}
