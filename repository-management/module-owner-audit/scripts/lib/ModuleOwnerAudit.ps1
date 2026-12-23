#Requires -Version 7.4

# AVM module owner audit: classifies root module owners in the published module catalog
# and optionally remediates (metadata.json pull requests).
# Dot-source after repository-sync RetryHelpers.ps1 and RepoTree.ps1, and reviewer-routing
# RepositoryFileAccess.ps1 and ModuleOwners.ps1.

#region Constants
$script:VerdictPriority = [ordered]@{
    WouldOrphan    = 1
    OwnerReduction = 2
    Orphaned       = 3
    NeedsTeamJoin  = 4
    OK             = 5
}
$script:BicepRepository = 'Azure/bicep-registry-modules'
$script:AuditBranchPrefix = 'avm-owner-audit/'
$script:PrTitle = 'chore(metadata): remove inactive module owners [AVM owner audit]'
$script:PrLabels = @('Type: AVM :a: :v: :m:', 'Needs: Core Team :genie:')
$script:PrReviewerTeams = @('azure-verified-modules-module-owners', 'azure-verified-modules-engineering-owners')
$script:ToolSource = '[`repository-management/module-owner-audit`](https://github.com/Azure/azure-verified-modules-tools/tree/main/repository-management/module-owner-audit) in Azure/azure-verified-modules-tools'
$script:DefaultBranchCache = @{}
$script:LogFile = $null
#endregion

#region GitHub CLI helpers
function Invoke-AvmOwnerAuditGh {
    <#
    .SYNOPSIS
    Run a gh command through the shared repository-sync retry wrapper. Never throws.
    .DESCRIPTION
    Transient failures (rate limits, TLS, resets and 5xx responses) are retried by Invoke-GitHubCliWithRetry.
    The shared wrapper's per-command narration is suppressed so the audit report stays readable.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param (
        [Parameter(Mandatory)] [string[]] $Arguments,
        [int] $MaxRetries = 4
    )
    $retryOn = @(Get-GitHubTransientRetryPatterns) + @('HTTP 500', 'HTTP 502', 'HTTP 503', 'HTTP 504', 'secondary rate limit')
    $result = Invoke-GitHubCliWithRetry -commands @(@{ Arguments = $Arguments }) -literalArguments -returnOutput `
        -maxRetries $MaxRetries -retryDelayIncremental 5 -retryOn $retryOn 6>$null
    $result = @($result)[0]
    if ($result -and $result.success) {
        $text = if ($result.ContainsKey('output')) { [string]$result.output } else { '' }
        return [pscustomobject]@{ Success = $true; StatusCode = 200; Output = $text.Trim(); Error = '' }
    }
    $err = if ($result -and $result.ContainsKey('error')) { [string]$result.error } else { 'retry attempts exhausted' }
    $status = 0
    if ($err -match 'HTTP (\d{3})') {
        $status = [int]$Matches[1]
    }
    return [pscustomobject]@{ Success = $false; StatusCode = $status; Output = ''; Error = $err }
}
function Invoke-AvmOwnerAuditGhApi {
    <#
    .SYNOPSIS
    Call the GitHub REST API through gh. Returns the parsed JSON (or $null for empty bodies).
    Throws on failure unless the status code is listed in -AllowStatus, in which case $null is returned.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [string] $Endpoint,
        [ValidateSet('GET', 'POST', 'PATCH', 'PUT', 'DELETE')] [string] $Method = 'GET',
        [object] $Body,
        [switch] $Paginate,
        [int[]] $AllowStatus = @(),
        [string[]] $Headers = @()
    )
    $ghArgs = @('api', '--hostname', 'github.com', $Endpoint, '--method', $Method)
    foreach ($h in $Headers) { $ghArgs += @('-H', $h) }
    if ($Paginate) { $ghArgs += @('--paginate', '--jq', '.[]') }
    $bodyFile = $null
    try {
        if ($null -ne $Body) {
            $bodyFile = [System.IO.Path]::GetTempFileName()
            [System.IO.File]::WriteAllText($bodyFile, ($Body | ConvertTo-Json -Depth 20 -Compress), [System.Text.UTF8Encoding]::new($false))
            $ghArgs += @('--input', $bodyFile)
        }
        $r = Invoke-AvmOwnerAuditGh -Arguments $ghArgs
    }
    finally {
        if ($bodyFile) {
            Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false
        }
    }
    if (-not $r.Success) {
        if ($r.StatusCode -in $AllowStatus) { return $null }
        throw "GitHub API $Method $Endpoint failed (HTTP $($r.StatusCode)): $($r.Error) $($r.Output)"
    }
    if ([string]::IsNullOrWhiteSpace($r.Output)) { return $null }
    if ($Paginate) {
        return @($r.Output -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
    }
    return $r.Output | ConvertFrom-Json
}

function Test-AvmOwnerAuditGhResource {
    <#
    .SYNOPSIS
    Returns $true for a 2xx response, $false for 404. Throws on any other failure.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param ([Parameter(Mandatory)] [string] $Endpoint)
    $r = Invoke-AvmOwnerAuditGh -Arguments @('api', '--hostname', 'github.com', $Endpoint, '--silent')
    if ($r.Success) { return $true }
    if ($r.StatusCode -eq 404) { return $false }
    throw "GitHub API GET $Endpoint failed (HTTP $($r.StatusCode)): $($r.Error)"
}

function Write-AvmAuditLog {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string] $Message, [switch] $Warn)
    $line = '{0:u} {1}' -f (Get-Date), $Message
    if ($script:LogFile) { Add-Content -Path $script:LogFile -Value $line -Encoding utf8 -WhatIf:$false -Confirm:$false }
    if ($Warn) { Write-Warning $Message } else { Write-Verbose $Message }
}
#endregion

#region Index and owner classification
function Get-AvmModuleIndex {
    <#
    .SYNOPSIS
    Load the published module catalog (latest on main, integrity-verified) or a local copy for testing.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param ([string] $Path)
    if (-not $Path) {
        return Get-AvmReviewerRoutingCatalog
    }
    # Keys differing only in case exist (e.g. 'Microsoft.App/Jobs' vs 'Microsoft.App/jobs').
    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -Depth 64
}
function ConvertTo-AvmModuleKind {
    param ([string] $ModuleType, [string] $Name)
    if ($ModuleType -in 'resource', 'pattern', 'utility') { return $ModuleType }
    switch -Regex ($Name) {
        '(^|/|-)res(/|-)' { return 'resource' }
        '(^|/|-)ptn(/|-)' { return 'pattern' }
        '(^|/|-)utl(/|-)' { return 'utility' }
    }
    return 'resource'
}

function Get-AvmModuleFamilyKey {
    param ([Parameter(Mandatory)] [object] $Module)
    if ($Module.ecosystem -ne 'terraform') { return "bicep|$($Module.repository)|$($Module.familyModule)" }
    return "terraform|$($Module.repository)|$(([string]$Module.moduleName -split '//')[0])"
}

function Get-AvmRootModule {    <#
    .SYNOPSIS
    Flatten the module index into root module objects (all statuses).
    Throws when an audited root module has no owners array: missing data is never treated as an empty owners list.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [hashtable] $Index)
    $entries = foreach ($typeKey in $Index.modules.Keys) {
        foreach ($eco in $Index.modules[$typeKey].Keys) {
            foreach ($e in $Index.modules[$typeKey][$eco]) { $e }
        }
    }
    $childCount = @{}
    foreach ($e in $entries) {
        if ($e.parentModule) {
            $key = Get-AvmModuleFamilyKey -Module $e
            $childCount[$key] = 1 + [int]$childCount[$key]
        }
    }
    $roots = foreach ($e in $entries | Where-Object { -not $_.parentModule }) {
        if ($e.moduleStatus -in 'Available', 'Orphaned', 'Proposed' -and (-not $e.Contains('owners') -or $null -eq $e.owners)) {
            throw [System.IO.InvalidDataException]::new("Catalog entry '$($e.modulePath)' in '$($e.repository)' has no owners array.")
        }
        $isTf = $e.ecosystem -eq 'terraform'
        $key = Get-AvmModuleFamilyKey -Module $e
        [pscustomobject]@{
            Ecosystem        = $e.ecosystem
            ModuleType       = ConvertTo-AvmModuleKind -ModuleType $e.moduleType -Name $e.moduleName
            ModuleStatus     = $e.moduleStatus
            ModuleName       = if ($isTf) { $e.moduleName } else { $e.modulePath }
            ModulePath       = $e.modulePath
            FamilyModule     = $e.familyModule
            Repository       = $e.repository
            RepoURL          = $e.repoURL
            MetadataPath     = if ($e.modulePath -eq '.') { 'metadata.json' } else { "$($e.modulePath)/metadata.json" }
            DisplayName      = $e.moduleDisplayName
            Owners           = @($e.owners | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Handle = $_.handle; Type = $_.type; DisplayName = $_.displayName } })
            ChildModuleCount = [int]$childCount[$key]
        }
    }
    return [pscustomobject]@{ Roots = @($roots) }
}

function Test-AvmModuleFilter {
    param ([object] $Module, [string[]] $Filter, [string[]] $Ecosystem, [string[]] $ModuleType)
    if ($Ecosystem -and $Module.Ecosystem -notin $Ecosystem) { return $false }
    if ($ModuleType -and $Module.ModuleType -notin $ModuleType) { return $false }
    if (-not $Filter) { return $true }
    foreach ($f in $Filter) {
        if ($Module.ModuleName -like $f -or $Module.ModulePath -like $f -or $Module.Repository -like $f) { return $true }
    }
    return $false
}

function Get-AvmOwnerStatus {
    <#
    .SYNOPSIS
    Classify each unique owner handle. Returns a case-insensitive hashtable handle -> status object.
    Status: Active | ActiveNotInTeam | NotInOrg | AccountNotFound | Exempt | TeamOwner | TeamNotFound
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Owners,
        [Parameter(Mandatory)] [string] $Organization,
        [Parameter(Mandatory)] [string] $Team,
        [string[]] $Exempt = @(),
        [scriptblock] $TeamMemberProvider,
        [scriptblock] $MembershipProvider
    )
    if (-not $TeamMemberProvider) {
        $TeamMemberProvider = { param($org, $team) Invoke-AvmOwnerAuditGhApi -Endpoint "orgs/$org/teams/$team/members?per_page=100" -Paginate | ForEach-Object { $_.login } }
    }
    if (-not $MembershipProvider) {
        # Returns 'member', 'notMember' or 'noAccount' for users; 'team' or 'noTeam' for teams.
        $MembershipProvider = {
            param($org, $handle, $type)
            if ($type -eq 'team') {
                $slug = ($handle.TrimStart('@') -split '/')[-1]
                if (Test-AvmOwnerAuditGhResource -Endpoint "orgs/$org/teams/$slug") { return 'team' } else { return 'noTeam' }
            }
            if (Test-AvmOwnerAuditGhResource -Endpoint "orgs/$org/members/$handle") { return 'member' }
            if (Test-AvmOwnerAuditGhResource -Endpoint "users/$handle") { return 'notMember' }
            return 'noAccount'
        }
    }

    $teamMembers = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in @(& $TeamMemberProvider $Organization $Team)) { if ($m) { [void]$teamMembers.Add($m) } }
    $exemptSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Exempt | Where-Object { $_ }), [System.StringComparer]::OrdinalIgnoreCase)

    $result = [System.Collections.Hashtable]::new([System.StringComparer]::OrdinalIgnoreCase)
    $unique = $Owners | Where-Object { $_.Handle } | Sort-Object -Property Handle -Unique
    foreach ($o in $unique) {
        if ($result.ContainsKey($o.Handle)) { continue }
        $handle = $o.Handle
        $isTeam = $o.Type -eq 'team' -or $handle -match '/'
        $inTeam = $teamMembers.Contains($handle)
        if ($exemptSet.Contains($handle)) {
            $status = 'Exempt'; $inOrg = $null
        }
        elseif ($isTeam) {
            $m = & $MembershipProvider $Organization $handle 'team'
            $status = if ($m -eq 'team') { 'TeamOwner' } else { 'TeamNotFound' }; $inOrg = $m -eq 'team'; $inTeam = $null
        }
        elseif ($inTeam) {
            $status = 'Active'; $inOrg = $true
        }
        else {
            $m = & $MembershipProvider $Organization $handle 'user'
            switch ($m) {
                'member' { $status = 'ActiveNotInTeam'; $inOrg = $true }
                'notMember' { $status = 'NotInOrg'; $inOrg = $false }
                default { $status = 'AccountNotFound'; $inOrg = $false }
            }
        }
        $result[$handle] = [pscustomobject]@{
            Handle      = $handle
            DisplayName = $o.DisplayName
            Status      = $status
            InAzureOrg  = $inOrg
            InAvmTeam   = $inTeam
            IsActive    = $status -in 'Active', 'ActiveNotInTeam', 'Exempt', 'TeamOwner'
        }
    }
    return $result
}
#endregion

#region Audit
function New-AvmAuditRow {
    param (
        [object] $Module,
        [string] $Verdict,
        [string[]] $Flags = @(),
        [object[]] $OwnerDetails = @()
    )
    $inactive = @($OwnerDetails | Where-Object { -not $_.IsActive })
    $active = @($OwnerDetails | Where-Object { $_.IsActive })
    [pscustomobject]@{
        Priority         = $script:VerdictPriority[$Verdict]
        Verdict          = $Verdict
        Flags            = @($Flags | Select-Object -Unique)
        ModuleStatus     = $Module.ModuleStatus
        Ecosystem        = $Module.Ecosystem
        ModuleType       = $Module.ModuleType
        ModuleName       = $Module.ModuleName
        Repository       = $Module.Repository
        RepoURL          = $Module.RepoURL
        MetadataPath     = $Module.MetadataPath
        ChildModuleCount = $Module.ChildModuleCount
        OwnerDetails     = $OwnerDetails
        ActiveOwners     = @($active | ForEach-Object Handle)
        InactiveOwners   = @($inactive | ForEach-Object Handle)
        NotInTeamOwners  = @($OwnerDetails | Where-Object { $_.Status -eq 'ActiveNotInTeam' } | ForEach-Object Handle)
        ExemptOwners     = @($OwnerDetails | Where-Object { $_.Status -eq 'Exempt' } | ForEach-Object Handle)
        Module           = $Module
    }
}

function Get-AvmAuditResult {
    <#
    .SYNOPSIS
    Pure classification of root modules. All external data is passed in.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)] [object[]] $Roots,
        [Parameter(Mandatory)] [hashtable] $OwnerStatus,
        [string[]] $ModuleFilter,
        [string[]] $Ecosystem,
        [string[]] $ModuleType
    )
    $scope = @{ Filter = $ModuleFilter; Ecosystem = $Ecosystem; ModuleType = $ModuleType }
    $rows = [System.Collections.Generic.List[object]]::new()

    foreach ($m in $Roots | Where-Object { $_.ModuleStatus -in 'Available', 'Orphaned', 'Proposed' }) {
        if (-not (Test-AvmModuleFilter -Module $m @scope)) { continue }
        $details = @($m.Owners | ForEach-Object {
                $s = $OwnerStatus[$_.Handle]
                if ($s) { $s } else { [pscustomobject]@{ Handle = $_.Handle; DisplayName = $_.DisplayName; Status = 'Unknown'; InAzureOrg = $null; InAvmTeam = $null; IsActive = $true } }
            })
        $flags = [System.Collections.Generic.List[string]]::new()
        $active = @($details | Where-Object IsActive)
        $inactive = @($details | Where-Object { -not $_.IsActive })
        $notInTeam = @($details | Where-Object Status -EQ 'ActiveNotInTeam')
        if ($notInTeam.Count -gt 0) { $flags.Add('NeedsTeamJoin') }

        if ($details.Count -eq 0) {
            if ($m.ModuleStatus -eq 'Proposed') {
                $verdict = 'OK'; $flags.Add('NoOwners')
            }
            else {
                $verdict = 'Orphaned'
            }
        }
        elseif ($active.Count -eq 0) {
            $verdict = 'WouldOrphan'
        }
        elseif ($inactive.Count -gt 0) {
            $verdict = 'OwnerReduction'
        }
        elseif ($notInTeam.Count -gt 0) {
            $verdict = 'NeedsTeamJoin'
        }
        else {
            $verdict = 'OK'
        }
        $rows.Add((New-AvmAuditRow -Module $m -Verdict $verdict -Flags $flags -OwnerDetails $details))
    }
    return @($rows | Sort-Object -Property @{ Expression = { if ($_.ModuleStatus -eq 'Proposed') { 1 } else { 0 } } }, Priority, Ecosystem, ModuleName)
}
#endregion

#region Reporting
function Format-AvmOwnerList {
    param ([object[]] $Owners)
  (@($Owners) | ForEach-Object { "$($_.Handle) ($($_.Status))" }) -join ', '
}

function Get-AvmOwnerAction {
    param ([object] $Row, [object] $Owner)
    switch ($Owner.Status) {
        'ActiveNotInTeam' { return 'Keep - ask to join AVM module contributors team' }
        'Exempt' { return 'Keep (exempt)' }
        { -not $Owner.IsActive } {
            if ($Row.ModuleStatus -eq 'Proposed') { return 'Remove (proposed module - report only)' }
            return 'Remove'
        }
        default { return 'Keep' }
    }
}

function Export-AvmAuditCsv {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [object[]] $Results, [Parameter(Mandatory)] [string] $OutputPath, [Parameter(Mandatory)] [string] $Stamp)
    $modulesCsv = Join-Path $OutputPath "avm-owner-audit-$Stamp-modules.csv"
    $ownersCsv = Join-Path $OutputPath "avm-owner-audit-$Stamp-owners.csv"
    $Results | ForEach-Object {
        [pscustomobject]@{
            Priority         = $_.Priority
            Verdict          = $_.Verdict
            Flags            = $_.Flags -join '; '
            ModuleStatus     = $_.ModuleStatus
            Ecosystem        = $_.Ecosystem
            ModuleType       = $_.ModuleType
            ModuleName       = $_.ModuleName
            Repository       = $_.Repository
            RepoURL          = $_.RepoURL
            OwnerCount       = @($_.OwnerDetails).Count
            ActiveOwnerCount = @($_.ActiveOwners).Count
            InactiveOwners   = $_.InactiveOwners -join '; '
            NotInTeamOwners  = $_.NotInTeamOwners -join '; '
            ExemptOwners     = $_.ExemptOwners -join '; '
            RemainingOwners  = $_.ActiveOwners -join '; '
            ChildModuleCount = $_.ChildModuleCount
        }
    } | Export-Csv -Path $modulesCsv -NoTypeInformation -Encoding utf8 -WhatIf:$false -Confirm:$false
    $ownerRows = foreach ($r in $Results) {
        foreach ($o in $r.OwnerDetails) {
            [pscustomobject]@{
                Priority         = $r.Priority
                ModuleVerdict    = $r.Verdict
                ModuleStatus     = $r.ModuleStatus
                Ecosystem        = $r.Ecosystem
                ModuleType       = $r.ModuleType
                ModuleName       = $r.ModuleName
                Repository       = $r.Repository
                OwnerHandle      = $o.Handle
                OwnerDisplayName = $o.DisplayName
                OwnerStatus      = $o.Status
                InAzureOrg       = $o.InAzureOrg
                InAvmTeam        = $o.InAvmTeam
                Action           = Get-AvmOwnerAction -Row $r -Owner $o
            }
        }
    }
    @($ownerRows) | Export-Csv -Path $ownersCsv -NoTypeInformation -Encoding utf8 -WhatIf:$false -Confirm:$false
    return [pscustomobject]@{ ModulesCsv = $modulesCsv; OwnersCsv = $ownersCsv }
}

function Get-AvmSegmentLabel {
    param ([string] $Ecosystem, [string] $ModuleType)
    $eco = switch ($Ecosystem) { 'bicep' { 'Bicep' } 'terraform' { 'Terraform' } default { 'Unmatched' } }
    if (-not $ModuleType) { return $eco }
    return "$eco / $((Get-Culture).TextInfo.ToTitleCase($ModuleType))"
}

function Get-AvmSegmentOrder {
    param ([object] $Row)
    $e = switch ($Row.Ecosystem) { 'bicep' { 0 } 'terraform' { 1 } default { 2 } }
    $t = switch ($Row.ModuleType) { 'resource' { 0 } 'pattern' { 1 } 'utility' { 2 } default { 3 } }
    return $e * 10 + $t
}

function Format-AvmReportLine {
    param ([object] $Row, [switch] $ShowVerdict)
    $line = "    $($Row.ModuleName)"
    if ($ShowVerdict) { $line += "  $($Row.Verdict)" }
    if ($Row.Flags -contains 'NoOwners') { $line += ' (no owners)' }
    if ($Row.InactiveOwners) { $line += "  remove: $(Format-AvmOwnerList ($Row.OwnerDetails | Where-Object { -not $_.IsActive }))" }
    if ($Row.ActiveOwners -and $Row.Verdict -eq 'OwnerReduction') { $line += "  keep: $($Row.ActiveOwners -join ', ')" }
    if ($Row.NotInTeamOwners) { $line += "  needs team join: $($Row.NotInTeamOwners -join ', ')" }
    return $line
}

function Write-AvmGroupedRow {
    param ([object[]] $Rows, [switch] $ShowVerdict)
    foreach ($g in $Rows | Group-Object { Get-AvmSegmentLabel -Ecosystem $_.Ecosystem -ModuleType $_.ModuleType } | Sort-Object { Get-AvmSegmentOrder -Row $_.Group[0] }) {
        Write-Host "  -- $($g.Name) ($($g.Count))" -ForegroundColor DarkCyan
        foreach ($r in $g.Group | Sort-Object Priority, ModuleName) { Write-Host (Format-AvmReportLine -Row $r -ShowVerdict:$ShowVerdict) }
    }
}

function Write-AvmAuditReport {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Results, [Parameter(Mandatory)] [hashtable] $OwnerStatus, [string] $Source)
    $colors = @{ WouldOrphan = 'Red'; OwnerReduction = 'Yellow'; Orphaned = 'Magenta'; NeedsTeamJoin = 'Cyan'; OK = 'Gray' }
    $main = @($Results | Where-Object ModuleStatus -NE 'Proposed')
    $proposed = @($Results | Where-Object ModuleStatus -EQ 'Proposed')
    $modules = @($Results)

    Write-Host ''
    Write-Host "AVM module owner audit - $(Get-Date -Format 'yyyy-MM-dd HH:mm')" -ForegroundColor White
    if ($Source) { Write-Host "Index: $Source" -ForegroundColor DarkGray }
    $byStatus = ($modules | Group-Object ModuleStatus | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
    Write-Host "Root modules audited: $($modules.Count) ($byStatus)"
    $ownerSummary = ($OwnerStatus.Values | Group-Object Status | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ' | '
    Write-Host "Unique owners checked: $($OwnerStatus.Count) ($ownerSummary)"

    # Verdict matrix (excluding proposed modules), one column per language / module type present.
    $segments = foreach ($e in 'bicep', 'terraform') {
        foreach ($t in 'resource', 'pattern', 'utility') {
            if ($main | Where-Object { $_.Ecosystem -eq $e -and $_.ModuleType -eq $t }) {
                [pscustomobject]@{ Ecosystem = $e; ModuleType = $t; Header = "$(if ($e -eq 'bicep') { 'Bicep' } else { 'TF' })-$($t.Substring(0, 3).Replace('uti', 'Utl').Replace('res', 'Res').Replace('pat', 'Ptn'))" }
            }
        }
    }
    $segments = @($segments)
    Write-Host ''
    Write-Host (('{0,-24}' -f 'Verdict') + (($segments | ForEach-Object { '{0,10}' -f $_.Header }) -join '') + ('{0,8}' -f 'Total')) -ForegroundColor White
    foreach ($v in $script:VerdictPriority.Keys) {
        $rows = @($main | Where-Object Verdict -EQ $v)
        $cells = ($segments | ForEach-Object { $s = $_; '{0,10}' -f @($rows | Where-Object { $_.Ecosystem -eq $s.Ecosystem -and $_.ModuleType -eq $s.ModuleType }).Count }) -join ''
        Write-Host (('{0,-24}' -f $v) + $cells + ('{0,8}' -f $rows.Count)) -ForegroundColor $(if ($rows.Count -and $v -ne 'OK') { $colors[$v] } else { 'Gray' })
    }

    foreach ($v in $script:VerdictPriority.Keys | Where-Object { $_ -ne 'OK' }) {
        $items = @($main | Where-Object Verdict -EQ $v)
        if (-not $items) { continue }
        Write-Host ''
        Write-Host "== $v ($($items.Count)) ==" -ForegroundColor $colors[$v]
        Write-AvmGroupedRow -Rows $items
    }

    $teamJoin = @($main | ForEach-Object { $row = $_; $_.OwnerDetails | Where-Object Status -EQ 'ActiveNotInTeam' | ForEach-Object { [pscustomobject]@{ Owner = $_; Row = $row } } })
    if ($teamJoin) {
        Write-Host ''
        Write-Host "== Owners to contact: Azure organization members not in the AVM module contributors team ($(@($teamJoin | ForEach-Object { $_.Owner.Handle } | Select-Object -Unique).Count)) ==" -ForegroundColor $colors.NeedsTeamJoin
        Write-Host '   Ask them to join the AVM Module Contributors access package: https://aka.ms/avm/id/access-package/module-contributor' -ForegroundColor DarkGray
        foreach ($g in $teamJoin | Group-Object { $_.Owner.Handle } | Sort-Object Name) {
            $display = $g.Group[0].Owner.DisplayName
            $mods = ($g.Group | Sort-Object { Get-AvmSegmentOrder -Row $_.Row }, { $_.Row.ModuleName } | ForEach-Object { "$($_.Row.ModuleName) [$(Get-AvmSegmentLabel -Ecosystem $_.Row.Ecosystem -ModuleType $_.Row.ModuleType)]" }) -join ', '
            Write-Host "  $($g.Name)$(if ($display) { " ($display)" }) - $($g.Count) module(s): $mods"
        }
    }

    $proposedFlagged = @($proposed | Where-Object { $_.Verdict -ne 'OK' -or $_.Flags -contains 'NoOwners' })
    if ($proposedFlagged) {
        Write-Host ''
        Write-Host "== Proposed modules (report only) ($($proposedFlagged.Count)) ==" -ForegroundColor DarkYellow
        Write-AvmGroupedRow -Rows $proposedFlagged -ShowVerdict
    }
}#endregion

#region Metadata editing
function Set-AvmOwnersInMetadataText {
    <#
    .SYNOPSIS
    Replace only the root "owners" array in metadata.json text, preserving all other formatting.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)] [string] $Text, [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Owners)
    $rx = [regex]'("owners"\s*:\s*)\[(?<inner>[^\]]*)\]'
    $matches_ = $rx.Matches($Text)
    if ($matches_.Count -ne 1) { throw "Expected exactly one 'owners' array in metadata.json, found $($matches_.Count)." }
    $m = $matches_[0]
    $inner = $m.Groups['inner'].Value
    if ($Owners.Count -eq 0) {
        $array = '[]'
    }
    elseif ($inner -match '\r?\n') {
        $nl = if ($Text -match '\r\n') { "`r`n" } else { "`n" }
        $lineStart = $Text.LastIndexOf("`n", [Math]::Max(0, $m.Index - 1)) + 1
        $keyIndent = ([regex]::Match($Text.Substring($lineStart), '^[ \t]*')).Value
        $itemIndent = if ($inner -match '\r?\n([ \t]+)"') { $Matches[1] } else { "$keyIndent  " }
        $closeIndent = if ($inner -match '\r?\n([ \t]*)$') { $Matches[1] } else { $keyIndent }
        $array = '[' + $nl + (($Owners | ForEach-Object { "$itemIndent`"$_`"" }) -join ",$nl") + $nl + $closeIndent + ']'
    }
    else {
        $array = '[' + (($Owners | ForEach-Object { "`"$_`"" }) -join ', ') + ']'
    }
    $newText = $Text.Substring(0, $m.Index) + $m.Groups[1].Value + $array + $Text.Substring($m.Index + $m.Length)
    $parsedOwners = @(($newText | ConvertFrom-Json -AsHashtable).owners)
    if ((@($Owners) -join "`n") -cne (@($parsedOwners) -join "`n")) {
        throw 'Owners array edit verification failed.'
    }
    return $newText
}

function Get-AvmDefaultBranch {
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)] [string] $Repository)
    if (-not $script:DefaultBranchCache.ContainsKey($Repository)) {
        $script:DefaultBranchCache[$Repository] = [string](Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository").default_branch
    }
    return $script:DefaultBranchCache[$Repository]
}

function Get-AvmRemoteFile {
    <#
    .SYNOPSIS
    Read a file on the repository's default branch (or -Ref) with the shared integrity-verified reader.
    Returns @{ Text; Sha; Owners } or $null when it does not exist. Owners is $null if the JSON cannot be parsed
    or has no owners array: missing data is never treated as an empty owners list.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param ([Parameter(Mandatory)] [string] $Repository, [Parameter(Mandatory)] [string] $Path, [string] $Ref)
    if (-not $Ref) {
        $Ref = Get-AvmDefaultBranch -Repository $Repository
    }
    $file = Get-AvmRepositoryFileAtRef -Repository $Repository -Path $Path -Ref $Ref -AllowMissing
    if (-not $file) {
        return $null
    }
    $owners = $null
    try {
        $json = $file.Content | ConvertFrom-Json -AsHashtable -Depth 64
        if ($json.ContainsKey('owners') -and $json.owners -is [System.Collections.IList]) { $owners = @($json.owners | Where-Object { $_ }) }
    }
    catch {
        Write-Verbose "Could not parse $Repository/$Path : $_"
    }
    return [pscustomobject]@{ Text = $file.Content; Sha = $file.Sha; Owners = $owners }
}

function Test-AvmMetadataText {
    <#
    .SYNOPSIS
    Validate metadata.json text with Avm.Authoring. Returns $null when valid, otherwise the error messages.
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string] $Text, [Parameter(Mandatory)] [string] $Ecosystem, [Parameter(Mandatory)] [string] $ModuleType)
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) "avm-owner-audit-validate-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false -Confirm:$false | Out-Null
    try {
        [System.IO.File]::WriteAllText((Join-Path $dir 'metadata.json'), $Text, [System.Text.UTF8Encoding]::new($false))
        # The -Apply preflight enforces the minimum module version once; skip the per-call gallery lookup.
        $r = Test-AvmModuleMetadata -Path $dir -Ecosystem $Ecosystem -ModuleType $ModuleType -SkipModuleVersionCheck -WarningAction SilentlyContinue
        if ($r.Status -eq 'pass') { return $null }
        return (@($r.Issues) | ForEach-Object { "$($_.Code): $($_.Message)" }) -join ' | '
    }
    finally {
        Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false
    }
}
#endregion

#region Apply helpers
$script:LabelCache = @{}

function Get-AvmExistingLabel {
    <#
    .SYNOPSIS
    Return only the label names that exist in the repository (labels are never created).
    #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string] $Repository, [string[]] $Name)
    if (-not $script:LabelCache.ContainsKey($Repository)) {
        $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($l in @(Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/labels?per_page=100" -Paginate)) { [void]$set.Add($l.name) }
        $script:LabelCache[$Repository] = $set
    }
    $existing = @($Name | Where-Object { $script:LabelCache[$Repository].Contains($_) })
    foreach ($missing in $Name | Where-Object { $_ -notin $existing }) { Write-AvmAuditLog "Label '$missing' does not exist in $Repository; skipped." -Warn }
    return $existing
}

function Get-AvmOpenAuditPullRequest {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string] $Repository)
    $pulls = @(Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/pulls?state=open&per_page=100" -Paginate)
    return @($pulls | Where-Object {
            $_.head.ref -like "$($script:AuditBranchPrefix)*" -and $null -ne $_.head.repo -and $_.head.repo.full_name -eq $Repository
        }) | Select-Object -First 1
}

function New-AvmAuditBranch {
    [CmdletBinding()]
    param ([Parameter(Mandatory)] [string] $Repository)
    $base = Get-AvmDefaultBranch -Repository $Repository
    $sha = (Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/git/ref/heads/$base").object.sha
    $name = "$($script:AuditBranchPrefix)$(Get-Date -Format 'yyyyMMdd')"
    if (Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/git/ref/heads/$name" -AllowStatus 404) { $name += "-$(Get-Date -Format 'HHmmss')" }
    Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/git/refs" -Method POST -Body @{ ref = "refs/heads/$name"; sha = $sha } | Out-Null
    Write-AvmAuditLog "Created branch ${Repository}:$name from $base ($sha)."
    return [pscustomobject]@{ Name = $name; Base = $base }
}

function Set-AvmRemoteFile {
    <#
    .SYNOPSIS
    Write a file on the audit branch. With -ExpectedSha, skip the write unless the file on the branch still has the
    blob SHA of the live read the new text was built from. Returns $true when written, $false when skipped.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param ([string] $Repository, [string] $Path, [string] $Branch, [string] $Text, [string] $Message, [string] $ExpectedSha)
    $existing = Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/contents/$Path`?ref=$([uri]::EscapeDataString($Branch))" -AllowStatus 404
    if ($ExpectedSha -and (-not $existing -or $existing.sha -cne $ExpectedSha)) { return $false }
    $body = @{ message = $Message; branch = $Branch; content = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes($Text)) }
    if ($existing) { $body.sha = $existing.sha }
    Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/contents/$Path" -Method PUT -Body $body | Out-Null
    return $true
}

function New-AvmPullRequestBody {
    [CmdletBinding()]
    [OutputType([string])]
    param ([Parameter(Mandatory)] [object[]] $Changes, [string] $Organization = 'Azure')
    $mention = { param($handles) (@($handles) | ForEach-Object { "@$_" }) -join ', ' }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('## Description').AppendLine()
    [void]$sb.AppendLine("Automated [AVM](https://aka.ms/avm) module owner audit ($script:ToolSource).").AppendLine()
    [void]$sb.AppendLine("The owners below are not members of the ``$Organization`` GitHub organization, or their GitHub account no longer exists. AVM uses membership of the organization as the audit signal that an owner is still an active Microsoft FTE. The signal is not proof of FTE status. These owners are removed from the module's root ``metadata.json``.").AppendLine()
    $orphans = @($Changes | Where-Object Orphan)
    $reductions = @($Changes | Where-Object { -not $_.Orphan })
    if ($orphans) {
        [void]$sb.AppendLine('### Modules becoming orphaned (no owners remain)').AppendLine()
        [void]$sb.AppendLine('| Module | Removed owner(s) |').AppendLine('| --- | --- |')
        foreach ($c in $orphans) { [void]$sb.AppendLine("| ``$($c.Row.ModuleName)`` | $(& $mention $c.Removed) |") }
        [void]$sb.AppendLine()
    }
    if ($reductions) {
        [void]$sb.AppendLine('### Owner reductions (at least one owner remains)').AppendLine()
        [void]$sb.AppendLine('| Module | Removed owner(s) | Remaining owner(s) |').AppendLine('| --- | --- | --- |')
        foreach ($c in $reductions) {
            $keep = (@($c.Remaining) | ForEach-Object { '`' + $_ + '`' }) -join ', '
            [void]$sb.AppendLine("| ``$($c.Row.ModuleName)`` | $(& $mention $c.Removed) | $keep |")
        }
        [void]$sb.AppendLine()
    }
    [void]$sb.AppendLine('> [!NOTE]')
    [void]$sb.AppendLine("> If you were removed but are still a Microsoft FTE, link your GitHub account to join the ``$Organization`` GitHub organization and request the [AVM Module Contributors access package](https://aka.ms/avm/id/access-package/module-contributor) (see the [contribution prerequisites](https://azure.github.io/Azure-Verified-Modules/contributing/terraform/prerequisites/)), then ask the AVM core team to re-add you as an owner.").AppendLine()
    [void]$sb.AppendLine('This is a metadata-only ownership change following the [module metadata process](https://azure.github.io/Azure-Verified-Modules/contributing/module-metadata/). No version change or module release is required; the module index updates automatically at the next scheduled catalog sync.').AppendLine()
    [void]$sb.AppendLine('## Type of Change').AppendLine()
    [void]$sb.AppendLine('- [x] Metadata-only ownership change (root `metadata.json` `owners` array only)')
    return $sb.ToString()
}

function New-AvmAuditPullRequest {
    [CmdletBinding()]
    param ([string] $Repository, [object] $Branch, [object[]] $Changes, [string] $Organization = 'Azure')
    $pr = Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/pulls" -Method POST -Body @{
        title = $script:PrTitle; head = $Branch.Name; base = $Branch.Base; body = (New-AvmPullRequestBody -Changes $Changes -Organization $Organization)
    }
    Write-AvmAuditLog "Opened PR $($pr.html_url)"
    $labels = @(Get-AvmExistingLabel -Repository $Repository -Name $script:PrLabels)
    if ($labels) {
        try { Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/issues/$($pr.number)/labels" -Method POST -Body @{ labels = $labels } | Out-Null }
        catch { Write-AvmAuditLog "Failed to add labels to $($pr.html_url): $_" -Warn }
    }
    foreach ($team in $script:PrReviewerTeams) {
        try { Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$Repository/pulls/$($pr.number)/requested_reviewers" -Method POST -Body @{ team_reviewers = @($team) } | Out-Null }
        catch { Write-AvmAuditLog "Failed to request review from @$Organization/$team on $($pr.html_url): $_" -Warn }
    }
    return $pr
}
#endregion

#region Apply orchestration
function Invoke-AvmAuditApply {
    <#
    .SYNOPSIS
    Apply the remediation for audit results. Each module change is gated by ShouldProcess (-WhatIf)
    and, unless -Force, a ShouldContinue confirmation.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param (
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Results,
        [Parameter(Mandatory)] [System.Management.Automation.PSCmdlet] $Cmdlet,
        [string] $Organization = 'Azure',
        [string] $TargetRepoOverride,
        [int] $MaxChanges = [int]::MaxValue,
        [switch] $Force
    )
    $approve = {
        param($target, $action)
        $Cmdlet.ShouldProcess($target, $action) -and ($Force -or $Cmdlet.ShouldContinue("$action ($target)", 'AVM module owner audit'))
    }
    $changes = 0
    $summary = [System.Collections.Generic.List[object]]::new()
    $note = { param($action, $target, $result, $url) $summary.Add([pscustomobject]@{ Action = $action; Target = $target; Result = $result; Url = $url }) }
    $main = @($Results | Where-Object { $_.ModuleStatus -ne 'Proposed' })

    # Remove inactive owners: one PR per repository (Bicep batch PR, one PR per Terraform module repo).
    $edits = @($main | Where-Object { $_.Verdict -in 'WouldOrphan', 'OwnerReduction' -and $_.ModuleStatus -eq 'Available' })
    foreach ($g in $edits | Group-Object Repository | Sort-Object { ($_.Group | Measure-Object Priority -Minimum).Minimum }, Name) {
        if ($changes -ge $MaxChanges) { break }
        $sourceRepo = $g.Name
        $targetRepo = if ($TargetRepoOverride) { $TargetRepoOverride } else { $sourceRepo }
        $openPr = Get-AvmOpenAuditPullRequest -Repository $targetRepo
        if ($openPr) {
            Write-AvmAuditLog "Skipping $sourceRepo : audit PR already open ($($openPr.html_url))." -Warn
            & $note 'MetadataPR' $sourceRepo 'Skipped - audit PR pending' $openPr.html_url
            continue
        }
        $pending = [System.Collections.Generic.List[object]]::new()
        foreach ($row in $g.Group | Sort-Object Priority, ModuleName) {
            if ($changes -ge $MaxChanges) { break }
            $action = "Remove inactive owner(s) [$($row.InactiveOwners -join ', ')] from root metadata.json in $targetRepo"
            if (-not (& $approve "$($row.Ecosystem) module $($row.ModuleName)" $action)) { continue }
            try {
                $live = Get-AvmRemoteFile -Repository $sourceRepo -Path $row.MetadataPath
                if (-not $live -or $null -eq $live.Owners) {
                    Write-AvmAuditLog "No readable owners array in root metadata.json for $($row.ModuleName) at $sourceRepo/$($row.MetadataPath); skipped." -Warn
                    & $note 'MetadataEdit' $row.ModuleName 'Skipped - live owners unreadable' ''
                    continue
                }
                $removeSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$row.InactiveOwners, [System.StringComparer]::OrdinalIgnoreCase)
                $removed = @($live.Owners | Where-Object { $removeSet.Contains($_) })
                if (-not $removed) { Write-AvmAuditLog "$($row.ModuleName): inactive owners already removed in live metadata.json; skipped."; & $note 'MetadataEdit' $row.ModuleName 'Skipped - already up to date' ''; continue }
                $remaining = @($live.Owners | Where-Object { -not $removeSet.Contains($_) })
                $newText = Set-AvmOwnersInMetadataText -Text $live.Text -Owners $remaining
                $validation = Test-AvmMetadataText -Text $newText -Ecosystem $row.Ecosystem -ModuleType $row.ModuleType
                if ($validation) { Write-AvmAuditLog "$($row.ModuleName): Avm.Authoring validation failed, skipped. $validation" -Warn; & $note 'MetadataEdit' $row.ModuleName 'Failed - validation' ''; continue }
                $targetPath = if ($TargetRepoOverride -and $row.Ecosystem -eq 'terraform') { "terraform/$(($sourceRepo -split '/')[-1])/metadata.json" } else { $row.MetadataPath }
                $pending.Add([pscustomobject]@{ Row = $row; NewText = $newText; TargetPath = $targetPath; Removed = $removed; Remaining = $remaining; Orphan = ($remaining.Count -eq 0); ExpectedSha = $(if ($TargetRepoOverride) { $null } else { $live.Sha }) })
                $changes++
            }
            catch {
                Write-AvmAuditLog "$($row.ModuleName): $_" -Warn
                & $note 'MetadataEdit' $row.ModuleName "Failed - $_" ''
            }
        }
        if ($pending.Count -eq 0) { continue }

        try {
            $branch = New-AvmAuditBranch -Repository $targetRepo
            $written = [System.Collections.Generic.List[object]]::new()
            foreach ($c in $pending) {
                $message = "chore(metadata): remove inactive owners from $($c.Row.ModuleName) [AVM owner audit]"
                if (Set-AvmRemoteFile -Repository $targetRepo -Path $c.TargetPath -Branch $branch.Name -Text $c.NewText -Message $message -ExpectedSha $c.ExpectedSha) {
                    $written.Add($c)
                }
                else {
                    Write-AvmAuditLog "$($c.Row.ModuleName): metadata.json changed after it was read; skipped." -Warn
                    & $note 'MetadataEdit' $c.Row.ModuleName 'Skipped - metadata.json changed since it was read' ''
                }
            }
            if ($written.Count -eq 0) {
                try { Invoke-AvmOwnerAuditGhApi -Endpoint "repos/$targetRepo/git/refs/heads/$($branch.Name)" -Method DELETE | Out-Null }
                catch { Write-AvmAuditLog "Failed to delete unused branch $($branch.Name) in $targetRepo : $_" -Warn }
                continue
            }
            $pr = New-AvmAuditPullRequest -Repository $targetRepo -Branch $branch -Changes $written -Organization $Organization
            & $note 'MetadataPR' $sourceRepo "Opened ($($written.Count) module(s))" $pr.html_url
        }
        catch {
            Write-AvmAuditLog "Failed to open PR for $sourceRepo : $_" -Warn
            & $note 'MetadataPR' $sourceRepo "Failed - $_" ''
        }
    }
    return $summary.ToArray()
}

function Write-AvmDryRunPlan {
    param ([object[]] $Results)
    foreach ($r in $Results | Where-Object { $_.ModuleStatus -ne 'Proposed' }) {
        switch ($r.Verdict) {
            { $_ -in 'WouldOrphan', 'OwnerReduction' } { Write-AvmAuditLog "WOULD remove [$($r.InactiveOwners -join ', ')] from $($r.Repository)/$($r.MetadataPath)." }
        }
    }
}
#endregion

#region Entry point
function Invoke-AvmModuleOwnerAudit {
    <#
    .SYNOPSIS
    Audit AVM root module owners against Azure GitHub organization membership and optionally remediate.
    .DESCRIPTION
    See repository-management/module-owner-audit/README.md. Dry run (report only) unless -Apply is set.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject[]])]
    param (
        [string] $IndexPath,
        [string] $Organization = 'Azure',
        [string] $ContributorTeam = 'azure-verified-modules-module-contributors',
        [string[]] $ExemptHandles = @(),
        [string] $ExemptHandlesPath,
        [string[]] $ModuleFilter,
        [ValidateSet('bicep', 'terraform')]
        [string[]] $Ecosystem = @('bicep', 'terraform'),
        [ValidateSet('resource', 'pattern', 'utility')]
        [string[]] $ModuleType = @('resource', 'pattern', 'utility'),
        [string] $OutputPath = (Join-Path ([System.IO.Path]::GetTempPath()) 'avm-owner-audit'),
        [switch] $Apply,
        [switch] $Force,
        [ValidateRange(1, [int]::MaxValue)]
        [int] $MaxChanges = [int]::MaxValue,
        [string] $TargetRepoOverride,
        [version] $MinimumAvmAuthoringVersion = '0.20.0',
        [switch] $PassThru
    )
    begin {
        Set-StrictMode -Version 3.0
        $ErrorActionPreference = 'Stop'
    }
    process {
        New-Item -ItemType Directory -Path $OutputPath -Force -WhatIf:$false -Confirm:$false | Out-Null
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $script:LogFile = Join-Path $OutputPath "avm-owner-audit-$stamp.log"
        Write-AvmAuditLog "Run started. Mode: $(if ($Apply) { 'Apply' } else { 'DryRun' }). Filter: $($ModuleFilter -join ', '). Ecosystem: $($Ecosystem -join ', '). ModuleType: $($ModuleType -join ', ')"

        # Preflight
        $avm = Get-Module -Name Avm.Authoring | Select-Object -First 1
        if (-not $avm) {
            throw [System.InvalidOperationException]::new('Import Avm.Authoring before running the module owner audit.')
        }
        $login = (Invoke-AvmOwnerAuditGhApi -Endpoint 'user').login
        if (-not (Test-AvmOwnerAuditGhResource -Endpoint "orgs/$Organization/members/$login")) {
            throw [System.InvalidOperationException]::new("The authenticated GitHub user '$login' must be a member of the '$Organization' organization to read private memberships.")
        }
        if ($Apply) {
            # 0.0.0 is the unreleased version stamped in this repository's source manifest.
            if ($avm.Version -lt $MinimumAvmAuthoringVersion -and $avm.Version -ne [version]'0.0.0') {
                throw [System.InvalidOperationException]::new("Avm.Authoring >= $MinimumAvmAuthoringVersion is required for -Apply (loaded: $($avm.Version)). Run Update-AvmAuthoring or import the module from this repository's src folder.")
            }
            $headers = Invoke-AvmOwnerAuditGh -Arguments @('api', '--hostname', 'github.com', 'user', '--include')
            if ($headers.Output -match '(?im)^X-Oauth-Scopes:\s*(.*)$') {
                $scopes = $Matches[1].Split(',').Trim()
                $missing = @('repo', 'read:org' | Where-Object { $_ -notin $scopes -and -not ($_ -eq 'read:org' -and 'admin:org' -in $scopes) })
                if ($missing) {
                    throw [System.InvalidOperationException]::new("gh token is missing scope(s): $($missing -join ', '). Run: gh auth refresh -s $($missing -join ',')")
                }
            }
        }

        $exempt = @($ExemptHandles)
        if ($ExemptHandlesPath) {
            $exempt += @(Get-Content -LiteralPath $ExemptHandlesPath | ForEach-Object { ($_ -replace '#.*$', '').Trim() } | Where-Object { $_ })
        }

        Write-Host 'Reading the published module catalog...' -ForegroundColor DarkGray
        $index = Get-AvmModuleIndex -Path $IndexPath
        $flat = Get-AvmRootModule -Index $index
        $inScope = @($flat.Roots | Where-Object { $_.ModuleStatus -in 'Available', 'Orphaned', 'Proposed' -and (Test-AvmModuleFilter -Module $_ -Filter $ModuleFilter -Ecosystem $Ecosystem -ModuleType $ModuleType) })
        $owners = @($inScope | ForEach-Object { $_.Owners })
        Write-Host "Checking $(@($owners | ForEach-Object Handle | Sort-Object -Unique).Count) unique owners across $($inScope.Count) root modules..." -ForegroundColor DarkGray
        $ownerStatus = Get-AvmOwnerStatus -Owners $owners -Organization $Organization -Team $ContributorTeam -Exempt $exempt

        $results = @(Get-AvmAuditResult -Roots $flat.Roots -OwnerStatus $ownerStatus `
                -ModuleFilter $ModuleFilter -Ecosystem $Ecosystem -ModuleType $ModuleType)

        Write-AvmAuditReport -Results $results -OwnerStatus $ownerStatus -Source $(if ($IndexPath) { $IndexPath } else { "$($script:AvmReviewerRoutingCatalogRepository)/$($script:AvmReviewerRoutingCatalogPath)@$($script:AvmReviewerRoutingCatalogRef)" })
        $csv = Export-AvmAuditCsv -Results $results -OutputPath $OutputPath -Stamp $stamp

        if ($Apply) {
            Write-Host ''
            Write-Host '== Applying changes ==' -ForegroundColor White
            $applyParams = @{
                Results            = $results
                Cmdlet             = $PSCmdlet
                Organization       = $Organization
                TargetRepoOverride = $TargetRepoOverride
                MaxChanges         = $MaxChanges
                Force              = ($Force -or $ConfirmPreference -eq 'None')
            }
            $summary = @(Invoke-AvmAuditApply @applyParams)
            if ($summary) {
                $summary | Format-Table -AutoSize -Wrap | Out-String -Width 250 | Write-Host
            }
            else {
                Write-Host '  No changes made.'
            }
        }
        else {
            Write-AvmDryRunPlan -Results $results
            Write-Host ''
            Write-Host 'Dry run: no changes made. Re-run with -Apply (optionally -WhatIf, -Ecosystem, -ModuleType, -ModuleFilter, -MaxChanges) to remediate.' -ForegroundColor DarkGray
        }
        Write-Host ''
        Write-Host "Modules CSV: $($csv.ModulesCsv)"
        Write-Host "Owners CSV:  $($csv.OwnersCsv)"
        Write-Host "Run log:     $($script:LogFile)"
        Write-AvmAuditLog 'Run finished.'
        if ($PassThru) {
            return $results
        }
    }
}
#endregion
