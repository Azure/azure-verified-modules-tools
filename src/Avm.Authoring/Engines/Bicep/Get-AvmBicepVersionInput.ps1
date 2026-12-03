function Get-AvmBicepVersionInput {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] $Scope)

    return Get-AvmReleaseVersionInput -Scope $Scope
}
