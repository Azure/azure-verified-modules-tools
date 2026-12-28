function Register-AvmProvider {
    <#
    .SYNOPSIS
        Ensure resource providers declared for a Bicep module are registered in one Azure test subscription.

    .DESCRIPTION
        Reads the optional .required-resource-providers.json object at the Bicep
        registry root and selects the exact avm/... module entry. Path defaults
        to the current module; set ModulePath when Path is the registry root.
        Every manifest entry is validated before Azure access. The command
        requires an explicit subscription GUID and an Azure CLI session selected
        to that subscription. Already Registered providers are left alone.
        Missing providers are registered and polled until Registered.
        Registration persists; this command never unregisters providers.

    .PARAMETER Path
        Bicep module root, or the Bicep registry root when ModulePath is set.

    .PARAMETER ModulePath
        Exact lowercase repository-relative avm/res, avm/ptn, or avm/utl path.
        When supplied, Path is treated as the registry root and the root
        .required-resource-providers.json map is selected by this exact key.

    .PARAMETER SubscriptionId
        GUID of the selected test subscription. Must also match any effective
        ARM_SUBSCRIPTION_ID and the Azure CLI's selected subscription.

    .PARAMETER MaximumPolls
        Maximum status checks per provider. Defaults to 60.

    .PARAMETER PollIntervalSeconds
        Seconds between status checks. Defaults to 10.

    .PARAMETER SkipModuleVersionCheck
        Skip the PowerShell Gallery check that otherwise stops the command when
        a newer Avm.Authoring version is available. Writes a warning once.

    .OUTPUTS
        pscustomobject with Status, SubscriptionId, ProvidersTotal,
        RegisteredProviders, AlreadyRegisteredProviders, and Reason.

    .EXAMPLE
        avm register-providers --path ./avm/res/azure-stack-hci/logical-network --subscription-id 00000000-0000-4000-8000-000000000001

    .EXAMPLE
        Register-AvmProvider -Path $repo -ModulePath 'avm/res/azure-stack-hci/logical-network' -SubscriptionId $testSubscriptionId -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string] $Path = $PWD.Path,

        [ValidateNotNullOrEmpty()]
        [string] $ModulePath,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [ValidateRange(1, 120)]
        [int] $MaximumPolls = 60,

        [ValidateRange(1, 60)]
        [int] $PollIntervalSeconds = 10,

        [switch] $SkipModuleVersionCheck
    )

    begin {
        Set-StrictMode -Version 3.0
        $ErrorActionPreference = 'Stop'
    }
    process {
        Test-AvmModuleVersion -SkipModuleVersionCheck:$SkipModuleVersionCheck

        $root = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($root.PSProvider.Name -cne 'FileSystem' -or -not $root.PSIsContainer) {
            throw [AvmConfigurationException]::new('Register-AvmProvider Path must be an existing filesystem directory.')
        }
        $registrationRoot = $root.FullName
        $providers = @()
        if ($PSBoundParameters.ContainsKey('ModulePath')) {
            $providers = @(Read-AvmRequiredRegistration -Root $registrationRoot -ModulePath $ModulePath -Kind Provider)
        }
        else {
            $context = Get-AvmModuleContextInternal -Path $registrationRoot
            $providers = @(Get-AvmContextRequiredRegistration -Context $context -Kind Provider)
        }

        $subscription = [guid]::Empty
        if (-not [guid]::TryParseExact($SubscriptionId, 'D', [ref]$subscription) -or
            $subscription -eq [guid]::Empty) {
            throw [AvmConfigurationException]::new(
                'Supply an explicit, nonempty subscription GUID with -SubscriptionId.')
        }
        $subscriptionId = $subscription.ToString('D')
        $result = [pscustomobject]@{
            Status                     = 'skipped'
            SubscriptionId             = $subscriptionId
            ProvidersTotal             = $providers.Count
            RegisteredProviders        = @()
            AlreadyRegisteredProviders = @()
            Reason                     = 'No required Azure resource providers declared.'
        }
        if ($providers.Count -eq 0) {
            return $result
        }

        if (-not [string]::IsNullOrWhiteSpace($env:ARM_SUBSCRIPTION_ID)) {
            $effective = [guid]::Empty
            if (-not [guid]::TryParseExact($env:ARM_SUBSCRIPTION_ID, 'D', [ref]$effective) -or
                $effective -ne $subscription) {
                throw [AvmConfigurationException]::new(
                    'The effective ARM_SUBSCRIPTION_ID does not match the selected test subscription; refusing to register Azure providers.')
            }
        }

        if (-not $PSCmdlet.ShouldProcess(
                "Azure subscription $subscriptionId",
                "Ensure $($providers.Count) required resource provider(s) are registered")) {
            $result.Reason = 'Registration was not approved (WhatIf or Confirm).'
            return $result
        }

        $cli = Resolve-AvmAzureCli
        $assertIdentity = {
            $account = Invoke-AvmAzureCli -Cli $cli -Root $registrationRoot `
                -ArgumentList @('account', 'show', '--query', 'id', '--output', 'tsv', '--only-show-errors') `
                -Operation 'check the selected Azure subscription'
            $selected = ([string]$account.StdOut).Trim()
            if (-not [string]::Equals($selected, $subscriptionId, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw [AvmException]::new(
                    "Azure CLI is not selected to subscription $subscriptionId. Log in to that test subscription with the same identity used for the tests before registering providers.",
                    'AVM1070')
            }
        }

        $outcome = Invoke-AvmSubscriptionRegistration -Cli $cli -Root $registrationRoot -SubscriptionId $subscriptionId `
            -Kind Provider -Requirement $providers -MaximumPolls $MaximumPolls `
            -PollIntervalSeconds $PollIntervalSeconds -AssertIdentity $assertIdentity -Confirm:$false
        $result.Status = 'pass'
        $result.RegisteredProviders = $outcome.Registered
        $result.AlreadyRegisteredProviders = $outcome.AlreadyRegistered
        $result.Reason = ''
        return $result
    }
}
