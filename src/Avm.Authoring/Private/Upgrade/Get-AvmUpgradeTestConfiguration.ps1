function Get-AvmTerraformUpgradePolicy {
    <#
    .SYNOPSIS
        Load the packaged Terraform upgrade test policy.

    .DESCRIPTION
        Reads Resources/terraform/upgrade-policy.json, validates it against its
        v1 schema and every regular expression it carries, and caches the
        result for the session. The policy holds the generic pass/fail
        criteria and test methodology that module configuration can narrow.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param()

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    if (-not (Get-Variable -Name AvmTerraformUpgradePolicy -Scope Script -ErrorAction Ignore) -or
        $null -eq $script:AvmTerraformUpgradePolicy) {
        $resourceRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Resources'
        $policyPath = Join-Path -Path $resourceRoot -ChildPath 'terraform' -AdditionalChildPath 'upgrade-policy.json'
        $schemaPath = Join-Path -Path $resourceRoot -ChildPath 'Schemas' -AdditionalChildPath 'v1', 'terraform-upgrade-policy.schema.json'
        $json = [System.IO.File]::ReadAllText($policyPath)
        if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorAction SilentlyContinue)) {
            throw [AvmConfigurationException]::new("The packaged Terraform upgrade test policy is invalid: $policyPath")
        }
        $policy = ConvertFrom-Json -InputObject $json -AsHashtable
        $patterns = @($policy['telemetryAddressPatterns']) + @($policy['reportRedactions'] | ForEach-Object { $_['pattern'] }) + @(
            $policy['selection']['collectionTypePattern'],
            $policy['parentIdRewritePattern'],
            $policy['day2']['identityParentPattern'],
            $policy['arm']['idPattern'],
            $policy['arm']['notFoundPattern'])
        foreach ($pattern in $patterns) {
            try {
                $null = [regex]::new($pattern, [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(1))
            }
            catch {
                throw [AvmConfigurationException]::new("The packaged Terraform upgrade test policy contains an invalid pattern: $policyPath")
            }
        }
        $script:AvmTerraformUpgradePolicy = $policy
    }
    return $script:AvmTerraformUpgradePolicy
}

function Get-AvmUpgradeTestConfiguration {
    <#
    .SYNOPSIS
        Read a module's upgrade test configuration layered over the defaults.

    .DESCRIPTION
        Reads the module's .avm/upgrade-test.json when present, validates it
        against the v1 schema, and returns the effective configuration. Absent
        settings keep the packaged defaults: automatic example selection,
        lock and role assignment injection, and no exceptions to the generic
        criteria. Every exception carries the reason its author recorded.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $Root
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $policy = Get-AvmTerraformUpgradePolicy
    $configuration = [pscustomobject][ordered]@{
        Path                  = $null
        Skip                  = $null
        Baseline              = $null
        Examples              = [string[]]@()
        ExcludeExamples       = [string[]]@()
        InjectLock            = $true
        InjectRoleAssignments = $true
        Day2                  = $true
        Allow                 = @()
        Ignore                = @()
        Require               = @()
    }

    $path = Join-Path -Path $Root -ChildPath $policy['moduleConfigurationPath']
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $configuration
    }

    $schemaPath = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'Resources', 'Schemas', 'v1', 'upgrade-test.schema.json'
    $json = [System.IO.File]::ReadAllText($path)
    $schemaErrors = $null
    if (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorVariable schemaErrors -ErrorAction SilentlyContinue)) {
        $detail = (@($schemaErrors) | Select-Object -First 3 | ForEach-Object { $_.ToString() }) -join ' '
        throw [AvmConfigurationException]::new("Invalid upgrade test configuration '$path'. $detail")
    }
    $document = ConvertFrom-Json -InputObject $json -AsHashtable

    $configuration.Path = $path
    if ($document.Contains('skip')) { $configuration.Skip = [string]$document['skip']['reason'] }
    if ($document.Contains('baseline')) { $configuration.Baseline = [string]$document['baseline'] }
    if ($document.Contains('examples')) { $configuration.Examples = [string[]]@($document['examples']) }
    if ($document.Contains('excludeExamples')) { $configuration.ExcludeExamples = [string[]]@($document['excludeExamples']) }
    if ($document.Contains('inject')) {
        if ($document['inject'].Contains('lock')) { $configuration.InjectLock = [bool]$document['inject']['lock'] }
        if ($document['inject'].Contains('roleAssignments')) { $configuration.InjectRoleAssignments = [bool]$document['inject']['roleAssignments'] }
    }
    if ($document.Contains('day2')) { $configuration.Day2 = [bool]$document['day2'] }
    if ($document.Contains('allow')) {
        $configuration.Allow = @(
            foreach ($rule in $document['allow']) {
                $pattern = $null
                if ($rule.Contains('addressPattern')) {
                    try {
                        $pattern = [regex]::new(('^(?:{0})$' -f $rule['addressPattern']),
                            [System.Text.RegularExpressions.RegexOptions]::None, [timespan]::FromSeconds(1))
                    }
                    catch {
                        throw [AvmConfigurationException]::new(
                            "Invalid upgrade test configuration '$path': addressPattern '$($rule['addressPattern'])' is not a valid regular expression.")
                    }
                }
                [pscustomobject][ordered]@{
                    Address        = if ($rule.Contains('address')) { [string]$rule['address'] } else { $null }
                    AddressPattern = $pattern
                    Actions        = [string[]]@($rule['actions'])
                    Reason         = [string]$rule['reason']
                }
            }
        )
    }
    foreach ($kind in @('ignore', 'require')) {
        if (-not $document.Contains($kind)) { continue }
        $rules = @(
            foreach ($rule in $document[$kind]) {
                [pscustomobject][ordered]@{
                    Type   = [string]$rule['type']
                    Path   = [string]$rule['path']
                    Reason = [string]$rule['reason']
                }
            }
        )
        if ($kind -ceq 'ignore') { $configuration.Ignore = $rules } else { $configuration.Require = $rules }
    }
    return $configuration
}

function Find-AvmUpgradeAllowRule {
    <#
    .SYNOPSIS
        Return the module exception that covers an address and action, if any.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string] $Address,

        [Parameter(Mandatory)]
        [ValidateSet('delete', 'create')]
        [string] $Action,

        [AllowEmptyCollection()]
        [object[]] $Allow = @()
    )

    foreach ($rule in $Allow) {
        if ($rule.Actions -cnotcontains $Action) { continue }
        $matched = if ($null -ne $rule.AddressPattern) {
            $rule.AddressPattern.IsMatch($Address)
        }
        else {
            $rule.Address -ceq $Address
        }
        if ($matched) { return $rule }
    }
}
