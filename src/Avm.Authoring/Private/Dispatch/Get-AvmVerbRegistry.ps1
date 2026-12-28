function Get-AvmVerbRegistry {
    <#
    .SYNOPSIS
        Returns the verb -> cmdlet routing table for the avm CLI.

    .DESCRIPTION
        Single source of truth for which CLI verbs the dispatcher knows about.
        Each entry has:
          - Path:    array of lowercase verb tokens, e.g. @('tool', 'install').
          - Cmdlet:  the approved-verb cmdlet name to invoke.
          - Summary: one-line help string used by 'avm' with no arguments.

        Tokens are matched case-sensitively to keep the CLI surface
        predictable across case-sensitive (Linux) and case-preserving
        (Windows / macOS) filesystems and shells.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param()

    [pscustomobject[]]@(
        [pscustomobject]@{
            Path    = [string[]]@('pre-commit')
            Cmdlet  = 'Invoke-AvmPreCommit'
            Summary = 'Validate metadata, then run the fast pre-commit gauntlet (terraform: sync, check convention, transform, format, docs; bicep: format, transform, docs).'
        }
        [pscustomobject]@{
            Path    = [string[]]@('pr-check')
            Cmdlet  = 'Invoke-AvmPrCheck'
            Summary = 'Run the full PR gauntlet (metadata, sync, format, transform, lint, check policy, check convention, test, docs).'
        }
        [pscustomobject]@{
            Path    = [string[]]@('test', 'unit')
            Cmdlet  = 'Invoke-AvmTestUnit'
            Summary = 'Run Bicep Pester or Terraform unit tests (tests/unit).'
        }
        [pscustomobject]@{
            Path    = [string[]]@('test', 'integration')
            Cmdlet  = 'Invoke-AvmTestIntegration'
            Summary = 'Run Bicep ARM validate/what-if or Terraform integration tests.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('test', 'e2e')
            Cmdlet  = 'Invoke-AvmTestE2e'
            Summary = 'Deploy isolated Bicep examples or run Terraform e2e tests.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('init')
            Cmdlet  = 'Initialize-AvmModule'
            Summary = 'Initialize a local Bicep module, or an existing Terraform module repository (resumable).'
        }
        [pscustomobject]@{
            Path    = [string[]]@('release-branch')
            Cmdlet  = 'Invoke-AvmReleaseBranch'
            Summary = 'Prepare a reviewed external fork PR for credentialed E2E testing.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('version')
            Cmdlet  = 'Get-AvmVersion'
            Summary = 'Print module, runtime and OS version info.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('upgrade')
            Cmdlet  = 'Update-AvmAuthoring'
            Summary = 'Upgrade Avm.Authoring to the latest PowerShell Gallery version.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('doctor')
            Cmdlet  = 'Invoke-AvmDoctor'
            Summary = 'Diagnose the local environment.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('tool', 'list')
            Cmdlet  = 'Get-AvmTool'
            Summary = 'List managed tools and their install status.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('tool', 'which')
            Cmdlet  = 'Get-AvmTool'
            Summary = 'Show the cached path for a managed tool.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('tool', 'install')
            Cmdlet  = 'Install-AvmTool'
            Summary = 'Download and verify a managed tool into the cache.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('context')
            Cmdlet  = 'Get-AvmModuleContext'
            Summary = 'Classify the current directory as a Bicep or Terraform module.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('metadata', 'validate')
            Cmdlet  = 'Test-AvmModuleMetadata'
            Summary = 'Validate root or child module metadata against the shared schema.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('metadata', 'show')
            Cmdlet  = 'Get-AvmModuleMetadata'
            Summary = 'Read and validate an existing module metadata.json file.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('metadata', 'initialize')
            Cmdlet  = 'Initialize-AvmModuleMetadata'
            Summary = 'Create metadata.json without overwriting an existing file.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('format')
            Cmdlet  = 'Invoke-AvmFormat'
            Summary = 'Format the current module via the resolved engine.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('lint')
            Cmdlet  = 'Invoke-AvmLint'
            Summary = 'Lint the current module via the resolved engine.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('test')
            Cmdlet  = 'Invoke-AvmTest'
            Summary = 'Build Bicep sources or validate Terraform examples and warn about module coverage.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('test', 'cleanup')
            Cmdlet  = 'Invoke-AvmTestCleanup'
            Summary = 'Resume unfinished Bicep test cleanup from a saved state file.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('test', 'upgrade')
            Cmdlet  = 'Invoke-AvmTestUpgrade'
            Summary = 'Deploy the latest Terraform release, upgrade it to the working tree and report unexpected changes.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('register-features')
            Cmdlet  = 'Register-AvmFeature'
            Summary = 'Ensure required Azure features are registered in a selected test subscription.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('register-providers')
            Cmdlet  = 'Register-AvmProvider'
            Summary = 'Ensure required Azure resource providers are registered in a selected test subscription.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('docs')
            Cmdlet  = 'Invoke-AvmDocs'
            Summary = 'Generate or refresh README docs via the resolved engine.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('sync')
            Cmdlet  = 'Invoke-AvmSync'
            Summary = 'Sync managed files from the AVM governance source (terraform).'
        }
        [pscustomobject]@{
            Path    = [string[]]@('transform')
            Cmdlet  = 'Invoke-AvmTransform'
            Summary = 'Compile Bicep main.json or apply Terraform mapotf transforms to the current module.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('check', 'policy')
            Cmdlet  = 'Invoke-AvmCheckPolicy'
            Summary = 'Run the pinned AVM policy bundles (APRL, AVMSEC) with conftest.'
        }
        [pscustomobject]@{
            Path    = [string[]]@('check', 'convention')
            Cmdlet  = 'Invoke-AvmCheckConvention'
            Summary = 'Run the built-in AVM convention rules against the current module.'
        }
    )
}
