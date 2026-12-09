function Get-AvmWorkflowModuleIdentityMap {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $ModuleClientIds,
        [switch] $Terraform
    )

    if ([string]::IsNullOrWhiteSpace($ModuleClientIds)) {
        throw [ArgumentException]::new('ModuleClientIds must contain the published module client-ID mapping; no shared identity fallback is supported.')
    }
    try {
        $mapping = ConvertFrom-AvmStrictJson -Json $ModuleClientIds -RejectCaseInsensitiveDuplicates
    }
    catch [System.Exception] {
        throw [ArgumentException]::new('ModuleClientIds is invalid; require unique canonical root paths and nonempty client GUIDs.', $_.Exception)
    }
    if ($mapping -isnot [Collections.IDictionary]) {
        throw [ArgumentException]::new('ModuleClientIds must be a JSON object.')
    }
    $segment = '[a-z0-9]+(?:-[a-z0-9]+)*'
    $pattern = if ($Terraform) { "^tf/(?:res/$segment/$segment|(?:ptn|utl)/$segment)$" }
    else { '^avm/(?:res|ptn|utl)/[a-z0-9-]+/[a-z0-9-]+$' }
    foreach ($key in $mapping.Keys) {
        $id = [guid]::Empty
        if ($key -cnotmatch $pattern -or $mapping[$key] -isnot [string] -or
            -not [guid]::TryParseExact($mapping[$key], 'D', [ref]$id) -or $id -eq [guid]::Empty) {
            throw [ArgumentException]::new('ModuleClientIds is invalid; require unique canonical root paths and nonempty client GUIDs.')
        }
    }
    return $mapping
}

function Get-AvmWorkflowModuleIdentityFromMap {
    param(
        [Parameter(Mandatory)] [Collections.IDictionary] $Mapping,
        [Parameter(Mandatory)] [string] $ModulePath,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $TenantId,
        [switch] $AllowChildPath
    )

    $roots = @(foreach ($key in $Mapping.Keys) {
            if ($ModulePath -ceq $key -or ($AllowChildPath -and $ModulePath.StartsWith("$key/", [StringComparison]::Ordinal))) {
                $key
            }
        })
    if ($roots.Count -ne 1) {
        throw [ArgumentException]::new("ModuleClientIds must contain exactly one canonical root for '$ModulePath'.")
    }
    $tenant = [guid]::Empty
    if (-not [guid]::TryParseExact($TenantId, 'D', [ref]$tenant) -or $tenant -eq [guid]::Empty) {
        throw [ArgumentException]::new('TenantId must be the nonempty GUID published with the module identity mapping.')
    }
    $client = ([guid]$Mapping[$roots[0]]).ToString('D')
    return [pscustomobject]@{
        ModuleRoot  = $roots[0]
        ClientId    = $client
        TenantId    = $tenant.ToString('D')
        IdentityKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes("$($roots[0])|$client|$($tenant.ToString('D'))"))).ToLowerInvariant()
    }
}
