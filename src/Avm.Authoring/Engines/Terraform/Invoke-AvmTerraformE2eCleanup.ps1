function Invoke-AvmTerraformE2eCleanup {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string] $ToolPath,
        [Parameter(Mandatory)] [string] $WorkingDirectory,
        [hashtable] $Environment = @{},
        [Parameter(Mandatory)] [System.Collections.IDictionary] $ResourceTags,
        [string] $Label,
        [switch] $SkipWhenStateAbsent
    )

    $statePath = Join-Path -Path $WorkingDirectory -ChildPath 'terraform.tfstate'
    $metadataPath = Join-Path -Path $WorkingDirectory -ChildPath '.terraform/terraform.tfstate'
    $statePresent = (Test-Path -LiteralPath $statePath -PathType Leaf) -or (Test-Path -LiteralPath $metadataPath -PathType Leaf)
    if ($SkipWhenStateAbsent -and -not $statePresent) {
        return [pscustomobject]@{ TagResult = $null; DestroyResult = $null; StatePresent = $false }
    }

    $resourceGroups = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($statePresent) {
        $show = Invoke-AvmProcess -FilePath $ToolPath `
            -ArgumentList @('show', '-json') -WorkingDirectory $WorkingDirectory -EnvVars $Environment `
            -IgnoreExitCode -Label "$Label Terraform state read"
        if ($show.ExitCode -ne 0) {
            $detail = if ($show.StdErr) { $show.StdErr.Trim() } else { $show.StdOut.Trim() }
            throw [AvmProcessException]::new("Terraform state could not be read before cleanup: $detail")
        }
        $state = ConvertFrom-Json -InputObject $show.StdOut -AsHashtable -Depth 100 -ErrorAction Stop
        $pending = [System.Collections.Generic.Queue[System.Collections.IDictionary]]::new()
        $root = if ($state['values'] -is [System.Collections.IDictionary]) {
            $state['values']['root_module']
        }
        else { $null }
        if ($root -is [System.Collections.IDictionary]) { $pending.Enqueue($root) }
        while ($pending.Count -gt 0) {
            $module = $pending.Dequeue()
            foreach ($child in @($module['child_modules'])) {
                if ($child -is [System.Collections.IDictionary]) { $pending.Enqueue($child) }
            }
            foreach ($resource in @($module['resources'])) {
                if ($resource -isnot [System.Collections.IDictionary] -or $resource['mode'] -cne 'managed') { continue }
                $values = $resource['values']
                $isGroup = $resource['type'] -ceq 'azurerm_resource_group'
                if (-not $isGroup -and $resource['type'] -ceq 'azapi_resource' -and
                    $values -is [System.Collections.IDictionary]) {
                    $isGroup = [string]$values['type'] -imatch '^Microsoft\.Resources/resourceGroups@'
                }
                $id = Get-AvmPropertyValue -InputObject $values -Name 'id' -NoEnumerate
                if ($isGroup -and $id -is [string] -and $id -imatch '^/subscriptions/[^/]+/resourceGroups/[^/]+$') {
                    $null = $resourceGroups.Add($id)
                }
            }
        }
    }

    $tagErrors = [System.Collections.Generic.List[string]]::new()
    if ($resourceGroups.Count -gt 0) {
        try {
            $cli = Resolve-AvmAzureCli
            $cliEnvironment = $Environment.Clone()
            foreach ($name in $cli.EnvVars.Keys) { $cliEnvironment[$name] = $cli.EnvVars[$name] }
            $tagArguments = @()
            foreach ($name in $ResourceTags.Keys | Sort-Object) {
                $tagArguments += "$name=$($ResourceTags[$name])"
            }
            foreach ($resourceId in $resourceGroups) {
                $arguments = @($cli.ArgumentPrefix) + @(
                    'tag', 'update', '--resource-id', $resourceId, '--operation', 'Merge', '--tags'
                ) + @($tagArguments) + @('--only-show-errors')
                try {
                    $null = Invoke-AvmProcess -FilePath $cli.Path -ArgumentList $arguments `
                        -WorkingDirectory $WorkingDirectory -EnvVars $cliEnvironment -Label "$Label tag $resourceId"
                }
                catch {
                    $tagErrors.Add("$resourceId`: $($_.Exception.Message)")
                }
            }
        }
        catch {
            $tagErrors.Add("Azure CLI unavailable: $($_.Exception.Message)")
        }
    }

    $destroy = Invoke-AvmProcess -FilePath $ToolPath `
        -ArgumentList @('destroy', '-auto-approve', '-input=false', '-no-color') `
        -WorkingDirectory $WorkingDirectory -EnvVars $Environment -IgnoreExitCode `
        -StreamOutput -Label "$Label`: terraform destroy"
    return [pscustomobject]@{
        TagResult = @($resourceGroups); TagErrors = $tagErrors.ToArray()
        DestroyResult = $destroy; StatePresent = $statePresent
    }
}
