function Set-AvmBicepTemplateResourceOverride {
    <#
    .SYNOPSIS
        Set properties on every deployed resource of a type in a compiled ARM template.

    .DESCRIPTION
        Walks the template's resources, including the inline templates of
        nested deployments, and applies each matching override: apiVersion
        replaces the resource's API version and properties are set on the
        resource's properties object. When the properties are an ARM
        expression, the override is merged into its result with union(), so
        the override's values win. Existing resources are left alone. Test
        environments use this to meet subscription policy, for example
        regional isolation on user-assigned identities. Returns the number of
        resources changed.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Changes only the in-memory template the caller passes in.')]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Template,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary[]] $ResourceOverride
    )

    Set-StrictMode -Version 3.0
    $ErrorActionPreference = 'Stop'

    $changed = 0
    $resources = $Template['resources']
    $items = if ($resources -is [System.Collections.IDictionary]) { @($resources.Values) } else { @($resources) }
    foreach ($resource in $items) {
        if ($resource -isnot [System.Collections.IDictionary]) { continue }
        $type = [string]$resource['type']
        $matching = @($ResourceOverride | Where-Object { $_['type'] -ieq $type })
        if ($matching.Count -gt 0 -and $resource['existing'] -ne $true) {
            $patch = [System.Management.Automation.OrderedHashtable]::new()
            foreach ($override in $matching) {
                if ($override.Contains('apiVersion')) { $resource['apiVersion'] = [string]$override['apiVersion'] }
                if ($override.Contains('properties')) {
                    foreach ($name in @($override['properties'].Keys)) { $patch[$name] = $override['properties'][$name] }
                }
            }
            $properties = $resource['properties']
            if ($patch.Count -eq 0) {
                $changed++
            }
            elseif ($null -eq $properties) {
                $resource['properties'] = $patch
                $changed++
            }
            elseif ($properties -is [System.Collections.IDictionary]) {
                foreach ($name in @($patch.Keys)) { $properties[$name] = $patch[$name] }
                $changed++
            }
            elseif ($properties -is [string] -and $properties -cmatch '(?s)^\[(?!\[)(?<expression>.*)\]$') {
                $json = (ConvertTo-Json -InputObject $patch -Depth 20 -Compress).Replace("'", "''")
                $resource['properties'] = "[union($($Matches['expression']), json('$json'))]"
                $changed++
            }
        }
        if ($type -ieq 'Microsoft.Resources/deployments' -and $resource['properties'] -is [System.Collections.IDictionary] -and
            $resource['properties']['template'] -is [System.Collections.IDictionary]) {
            $changed += Set-AvmBicepTemplateResourceOverride -Template $resource['properties']['template'] -ResourceOverride $ResourceOverride
        }
    }
    return $changed
}
