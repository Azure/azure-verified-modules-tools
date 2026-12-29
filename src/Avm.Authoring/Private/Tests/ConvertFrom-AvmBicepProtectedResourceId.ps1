function ConvertFrom-AvmBicepProtectedResourceId {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyCollection()]
        [string[]] $ProtectedResourceIds = @()
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $values = @($ProtectedResourceIds)
    if ($values.Count -eq 1 -and $values[0].TrimStart().StartsWith('[')) {
        try {
            $decoded = ConvertFrom-Json -InputObject $values[0] -NoEnumerate -ErrorAction Stop
        }
        catch {
            throw [AvmConfigurationException]::new(
                'ProtectedResourceIds must contain valid JSON when passed as one array string.',
                $_.Exception
            )
        }
        if ($decoded -isnot [System.Collections.IList]) {
            throw [AvmConfigurationException]::new('ProtectedResourceIds JSON must be an array.')
        }
        $values = @($decoded)
    }
    foreach ($value in $values) {
        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) {
            throw [AvmConfigurationException]::new(
                'ProtectedResourceIds must contain nonempty ARM resource ID strings.'
            )
        }
        $null = ConvertTo-AvmBicepCleanupResource -ResourceIds @($value)
    }
    return [string[]]$values
}
