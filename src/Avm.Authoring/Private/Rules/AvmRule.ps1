function New-AvmRule {
    <#
    .SYNOPSIS
        Construct an AvmRule pscustomobject from a raw definition hashtable.

    .DESCRIPTION
        Used by Read-AvmRuleSet (and by tests) to normalise an authored rule
        definition (typically a hashtable loaded from a .psd1) into the
        canonical AvmRule shape. Defaults are filled in (Severity='error',
        AppliesTo='root') and the result is validated by Test-AvmRule before
        return.

        Authored shape:

            @{
                Id          = 'avm.tf.outputs-tf-not-output-tf'
                Kind        = 'FileMustNotExist'  # one of the primitive kinds
                Description = 'output.tf should be renamed to outputs.tf'
                Severity    = 'error' | 'warning'           # optional, default 'error'
                Parameters  = @{ Path = 'output.tf'; ... }  # kind-specific
                AppliesTo   = 'root' | 'examples' | 'modules' | 'all'   # optional, default 'root'
                                                                        # or an array, e.g. @('root','modules')
            }

        Returned canonical shape (PascalCase, all fields populated):

            [pscustomobject]@{
                Id          = '<authored>'
                Kind        = '<authored>'
                Description = '<authored>'
                Severity    = 'error' | 'warning'
                Parameters  = @{ <kind-specific> }
                AppliesTo   = [string[]] subset of 'root','examples','modules'
                Source      = '<full path to .psd1>' | $null
            }

    .PARAMETER Definition
        Hashtable carrying the authored fields.

    .PARAMETER Source
        Optional full path to the .psd1 file the definition came from. The
        loader stamps this so error messages can cite the offending file.

    .OUTPUTS
        Single pscustomobject. Throws [System.Data.DataException] if the
        definition fails Test-AvmRule.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Factory function; returns a new pscustomobject and mutates no external state.')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [hashtable] $Definition,

        [string] $Source
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    Test-AvmRule -Definition $Definition | Out-Null

    $severity = if ($Definition.ContainsKey('Severity')) { [string]$Definition.Severity } else { 'error' }
    $appliesTo = if ($Definition.ContainsKey('AppliesTo')) {
        Expand-AvmRuleScope -AppliesTo $Definition.AppliesTo
    }
    else {
        [string[]]@('root')
    }
    $parameters = if ($Definition.ContainsKey('Parameters')) { $Definition.Parameters } else { @{} }

    return [pscustomobject][ordered]@{
        Id          = [string]$Definition.Id
        Kind        = [string]$Definition.Kind
        Description = [string]$Definition.Description
        Severity    = $severity
        Parameters  = $parameters
        AppliesTo   = $appliesTo
        Source      = if ($Source) { [string]$Source } else { $null }
    }
}

function Expand-AvmRuleScope {
    <#
    .SYNOPSIS
        Normalise an authored AppliesTo value into a canonical scope array.

    .DESCRIPTION
        Accepts a single scope string or an array of scope strings. 'all' is
        shorthand for every concrete scope. The result is de-duplicated and
        returned in the fixed order root, examples, modules so downstream
        target expansion is deterministic.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        $AppliesTo
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $requested = @($AppliesTo | ForEach-Object { [string]$_ })
    if ($requested -ccontains 'all') {
        return [string[]]@('root', 'examples', 'modules')
    }

    $ordered = New-Object 'System.Collections.Generic.List[string]'
    foreach ($scope in @('root', 'examples', 'modules')) {
        if ($requested -ccontains $scope) { $ordered.Add($scope) }
    }

    return [string[]]$ordered.ToArray()
}

function Test-AvmRule {
    <#
    .SYNOPSIS
        Validate a hashtable that purports to be an AvmRule definition.

    .DESCRIPTION
        Throws [System.Data.DataException] with a precise message on schema
        violation; returns $true on success so it can be used in an
        assertion-style pipe (`Test-AvmRule -Definition $d | Out-Null`).

        Schema:
          - Id          : required, lowercase kebab/dot identifier
                          (^[a-z][a-z0-9.-]*$), unique within the loaded set.
                          - Kind        : required, one of the primitive kinds:
                          FileMustNotExist, FileMustExist, DirectoryMustExist,
                          TerraformScopesMustBeDirectChildren, MetadataFilesMustBeInScopes.
          - Description : required, non-empty string.
          - Severity    : optional, 'error' | 'warning' (default 'error').
          - AppliesTo   : optional, 'root' | 'examples' | 'modules' | 'all',
                          or an array of those (default 'root'). 'all' cannot
                          be combined with other scopes.
          - Parameters  : required hashtable; per-kind required keys:
              FileMustNotExist     : Path (string) or Paths (non-empty string array).
                                     Optional for Path: FixRenameTo (string).
              FileMustExist        : Path (string). Optional: FixContentTemplate (string).
              DirectoryMustExist   : Path (string). Optional: MinimumChildDirectories
                                     (positive integer), FixCreateFile (leaf file name).
              TerraformScopesMustBeDirectChildren : ScopeDirectories (non-empty
                                     array containing modules and/or examples).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [hashtable] $Definition
    )

    begin {
        Set-StrictMode -Version 3.0
        $ErrorActionPreference = 'Stop'

        $idRegex = '^[a-z][a-z0-9.-]*$'
        $validKinds = @(
            'FileMustNotExist'
            'FileMustExist'
            'DirectoryMustExist'
            'TerraformScopesMustBeDirectChildren'
            'MetadataFilesMustBeInScopes'
        )
        $validSeverities = @('error', 'warning')
        $validAppliesTo = @('root', 'examples', 'modules', 'all')
        $knownKeys = @('Id', 'Kind', 'Description', 'Severity', 'Parameters', 'AppliesTo')
    }

    process {
        foreach ($k in $Definition.Keys) {
            if ($knownKeys -cnotcontains $k) {
                throw [System.Data.DataException]::new(
                    "avm-rule: unknown key '$k'. Allowed: $($knownKeys -join ', ').")
            }
        }

        if (-not $Definition.ContainsKey('Id') -or [string]::IsNullOrWhiteSpace([string]$Definition.Id)) {
            throw [System.Data.DataException]::new("avm-rule: missing required key 'Id'.")
        }
        $id = [string]$Definition.Id
        if ($id -cnotmatch $idRegex) {
            throw [System.Data.DataException]::new(
                "avm-rule: Id '$id' must match $idRegex (lowercase, kebab/dot).")
        }

        if (-not $Definition.ContainsKey('Kind') -or [string]::IsNullOrWhiteSpace([string]$Definition.Kind)) {
            throw [System.Data.DataException]::new("avm-rule '$id': missing required key 'Kind'.")
        }
        $kind = [string]$Definition.Kind
        if ($validKinds -cnotcontains $kind) {
            throw [System.Data.DataException]::new(
                "avm-rule '$id': Kind '$kind' is not one of: $($validKinds -join ', ').")
        }

        if (-not $Definition.ContainsKey('Description') -or [string]::IsNullOrWhiteSpace([string]$Definition.Description)) {
            throw [System.Data.DataException]::new("avm-rule '$id': missing required key 'Description'.")
        }

        if ($Definition.ContainsKey('Severity')) {
            $sev = [string]$Definition.Severity
            if ($validSeverities -cnotcontains $sev) {
                throw [System.Data.DataException]::new(
                    "avm-rule '$id': Severity '$sev' is not one of: $($validSeverities -join ', ').")
            }
        }

        if ($Definition.ContainsKey('AppliesTo')) {
            $scopes = @($Definition.AppliesTo)
            if ($scopes.Count -eq 0) {
                throw [System.Data.DataException]::new(
                    "avm-rule '$id': AppliesTo must name at least one of: $($validAppliesTo -join ', ').")
            }
            foreach ($scope in $scopes) {
                $at = [string]$scope
                if ($validAppliesTo -cnotcontains $at) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': AppliesTo '$at' is not one of: $($validAppliesTo -join ', ').")
                }
            }
            if ($scopes.Count -gt 1 -and (@($scopes | ForEach-Object { [string]$_ }) -ccontains 'all')) {
                throw [System.Data.DataException]::new(
                    "avm-rule '$id': AppliesTo 'all' cannot be combined with other scopes.")
            }
        }

        if (-not $Definition.ContainsKey('Parameters')) {
            throw [System.Data.DataException]::new("avm-rule '$id': missing required key 'Parameters'.")
        }
        $params = $Definition.Parameters
        if ($params -isnot [System.Collections.IDictionary]) {
            throw [System.Data.DataException]::new(
                "avm-rule '$id': 'Parameters' must be a hashtable.")
        }

        switch ($kind) {
            'FileMustNotExist' {
                $hasPath = $params.ContainsKey('Path')
                $hasPaths = $params.ContainsKey('Paths')
                if ($hasPath -and $hasPaths) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': FileMustNotExist cannot combine Parameters.Path and Parameters.Paths.")
                }
                if (-not $hasPath -and -not $hasPaths) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': FileMustNotExist requires Parameters.Path or Parameters.Paths.")
                }
                if ($hasPath -and [string]::IsNullOrWhiteSpace([string]$params.Path)) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': FileMustNotExist Parameters.Path must not be empty.")
                }
                if ($hasPaths) {
                    $paths = @($params.Paths)
                    if ($paths.Count -eq 0 -or @($paths | Where-Object {
                                [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0) {
                        throw [System.Data.DataException]::new(
                            "avm-rule '$id': FileMustNotExist Parameters.Paths must contain only non-empty paths.")
                    }
                }
                if ($params.ContainsKey('FixRenameTo') -and [string]::IsNullOrWhiteSpace([string]$params.FixRenameTo)) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': FileMustNotExist FixRenameTo must not be empty when provided.")
                }
                if ($params.ContainsKey('FixRenameTo') -and $hasPaths) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': FileMustNotExist FixRenameTo cannot be combined with Parameters.Paths.")
                }
            }
            'FileMustExist' {
                if (-not $params.ContainsKey('Path') -or [string]::IsNullOrWhiteSpace([string]$params.Path)) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': FileMustExist requires Parameters.Path.")
                }
                if ($params.ContainsKey('FixContentTemplate') -and
                    [string]::IsNullOrWhiteSpace([string]$params.FixContentTemplate)) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': FileMustExist FixContentTemplate must not be empty when provided.")
                }
            }
            'DirectoryMustExist' {
                if (-not $params.ContainsKey('Path') -or [string]::IsNullOrWhiteSpace([string]$params.Path)) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': DirectoryMustExist requires Parameters.Path.")
                }
                if ($params.ContainsKey('MinimumChildDirectories')) {
                    if ($params.MinimumChildDirectories -isnot [int] -or
                        [int]$params.MinimumChildDirectories -lt 1) {
                        throw [System.Data.DataException]::new(
                            "avm-rule '$id': DirectoryMustExist MinimumChildDirectories must be a positive integer.")
                    }
                }
                if ($params.ContainsKey('FixCreateFile')) {
                    $fixCreateFile = [string]$params.FixCreateFile
                    if ([string]::IsNullOrWhiteSpace($fixCreateFile) -or
                        [System.IO.Path]::IsPathRooted($fixCreateFile) -or
                        $fixCreateFile -match '[/\\]' -or
                        $fixCreateFile -in @('.', '..')) {
                        throw [System.Data.DataException]::new(
                            "avm-rule '$id': DirectoryMustExist FixCreateFile must be a leaf file name.")
                    }
                }
                if ($params.ContainsKey('MinimumChildDirectories') -and $params.ContainsKey('FixCreateFile')) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': DirectoryMustExist cannot combine MinimumChildDirectories with FixCreateFile.")
                }
            }
            'TerraformScopesMustBeDirectChildren' {
                if (-not $params.ContainsKey('ScopeDirectories')) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': TerraformScopesMustBeDirectChildren requires Parameters.ScopeDirectories.")
                }
                $scopeDirectories = @($params.ScopeDirectories | ForEach-Object { [string]$_ })
                if ($scopeDirectories.Count -eq 0 -or
                    @($scopeDirectories | Where-Object { $_ -notin @('modules', 'examples') }).Count -gt 0) {
                    throw [System.Data.DataException]::new(
                        "avm-rule '$id': TerraformScopesMustBeDirectChildren ScopeDirectories must contain only modules and/or examples.")
                }
            }
            'MetadataFilesMustBeInScopes' { }
        }

        return $true
    }
}

function Test-AvmRuleFixable {
    <#
    .SYNOPSIS
        Return whether a convention rule declares a deterministic fix.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        $Rule
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    switch ($Rule.Kind) {
        'FileMustNotExist' {
            return $Rule.Parameters.ContainsKey('FixRenameTo')
        }
        'FileMustExist' {
            return $Rule.Parameters.ContainsKey('FixContentTemplate')
        }
        'DirectoryMustExist' {
            return $Rule.Parameters.ContainsKey('FixCreateFile')
        }
        'TerraformScopesMustBeDirectChildren' {
            return $false
        }
        'MetadataFilesMustBeInScopes' {
            return $false
        }
        default {
            return $false
        }
    }
}
