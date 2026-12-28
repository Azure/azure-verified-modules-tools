#Requires -Version 7.4

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$script:AvmCatalogHostConcurrency = @{
    'api.github.com' = 8
    'raw.githubusercontent.com' = 16
    'mcr.microsoft.com' = 16
    'registry.terraform.io' = 8
}
$script:AvmCatalogClient = $null

function Assert-AvmCatalogUri {
    [CmdletBinding()]
    param([Parameter(Mandatory)][uri] $Uri)

    if ($env:AVM_OFFLINE -eq '1') {
        throw [System.InvalidOperationException]::new('AVM_OFFLINE=1: catalog collection requires an existing offline snapshot.')
    }
    if ($Uri.Scheme -cne 'https' -or $Uri.Host -cnotin @('api.github.com', 'raw.githubusercontent.com', 'mcr.microsoft.com', 'registry.terraform.io') -or
        -not $Uri.IsDefaultPort -or $Uri.UserInfo) {
        throw [System.ArgumentException]::new('Catalog collection accepts only the fixed public HTTPS API hosts.')
    }
}

function Assert-AvmCatalogResponseStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][uri] $Uri,
        [Parameter(Mandatory)][int] $StatusCode,
        [switch] $AllowNotFound,
        [switch] $AllowEmptyRepository
    )

    $emptyRepositoryResponse = $AllowEmptyRepository -and $StatusCode -eq 409 -and $Uri.Host -ceq 'api.github.com' -and
        $Uri.AbsolutePath -match '^/repos/Azure/terraform-(azurerm|azapi|azure)-avm-(res|ptn|utl)-[a-z0-9-]+/commits/'
    if ($StatusCode -ne 200 -and -not ($AllowNotFound -and $StatusCode -eq 404) -and -not $emptyRepositoryResponse) {
        throw [System.Net.Http.HttpRequestException]::new("Catalog collection failed: HTTP $StatusCode from $($Uri.AbsoluteUri). No catalog may be published.")
    }
}

function Test-AvmCatalogTransientStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int] $StatusCode, [System.Collections.IDictionary] $ResponseHeader)

    if ($StatusCode -in @(408, 425, 429, 500, 502, 503, 504)) {
        return $true
    }
    if ($StatusCode -ne 403 -or $null -eq $ResponseHeader) {
        return $false
    }
    return $ResponseHeader.Contains('retry-after') -or
        ($ResponseHeader.Contains('x-ratelimit-remaining') -and $ResponseHeader['x-ratelimit-remaining'] -eq '0')
}

function New-AvmCatalogRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][uri] $Uri,
        [string] $Accept = 'application/json',
        [ValidateSet('GET', 'POST')][string] $Method = 'GET',
        [string] $Body,
        [scriptblock] $ResponseValidator,
        [switch] $AllowNotFound,
        [switch] $AllowEmptyRepository
    )

    return @{
        Uri = $Uri
        Accept = $Accept
        Method = $Method
        Body = $Body
        ResponseValidator = $ResponseValidator
        AllowNotFound = [bool]$AllowNotFound
        AllowEmptyRepository = [bool]$AllowEmptyRepository
    }
}

function Get-AvmCatalogHttpClient {
    [CmdletBinding()]
    param()

    if ($null -eq $script:AvmCatalogClient) {
        $handler = [System.Net.Http.SocketsHttpHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.MaxConnectionsPerServer = 32
        $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::All
        $handler.SslOptions.EnabledSslProtocols = [System.Security.Authentication.SslProtocols]::Tls12 -bor [System.Security.Authentication.SslProtocols]::Tls13
        $client = [System.Net.Http.HttpClient]::new($handler, $true)
        $client.Timeout = [TimeSpan]::FromSeconds(100)
        $script:AvmCatalogClient = $client
    }
    return $script:AvmCatalogClient
}

function New-AvmCatalogRequestMessage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][uri] $Uri,
        [string] $Accept = 'application/json',
        [ValidateSet('GET', 'POST')][string] $Method = 'GET',
        [string] $Body,
        [securestring] $GitHubToken
    )

    $httpMethod = if ($Method -ceq 'POST') { [System.Net.Http.HttpMethod]::Post } else { [System.Net.Http.HttpMethod]::Get }
    $message = [System.Net.Http.HttpRequestMessage]::new($httpMethod, $Uri)
    $null = $message.Headers.TryAddWithoutValidation('Accept', $Accept)
    $null = $message.Headers.TryAddWithoutValidation('User-Agent', 'AVM-Module-Catalog/1')
    if ($Uri.Host -ceq 'api.github.com') {
        $null = $message.Headers.TryAddWithoutValidation('X-GitHub-Api-Version', '2022-11-28')
        if ($null -ne $GitHubToken) {
            $null = $message.Headers.TryAddWithoutValidation('Authorization', 'Bearer ' + [System.Net.NetworkCredential]::new('', $GitHubToken).Password)
        }
    }
    if ($Body) {
        $message.Content = [System.Net.Http.StringContent]::new($Body, [System.Text.Encoding]::UTF8, 'application/json')
    }
    return $message
}

function Get-AvmCatalogResponseHeader {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object] $Response)

    $headers = @{}
    foreach ($header in @($Response.Headers) + @($Response.Content.Headers)) {
        $headers[$header.Key.ToLowerInvariant()] = ($header.Value -join ',')
    }
    return $headers
}

function Get-AvmCatalogRetryDelay {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int] $Attempt, [System.Collections.IDictionary] $ResponseHeader)

    $seconds = [Math]::Min([Math]::Pow(2, $Attempt - 1), 30)
    $advertised = 0
    if ($null -ne $ResponseHeader -and $ResponseHeader.Contains('retry-after') -and
        [int]::TryParse($ResponseHeader['retry-after'], [ref]$advertised) -and $advertised -gt 0) {
        $seconds = [Math]::Max($seconds, [Math]::Min($advertised, 60))
    }
    return [TimeSpan]::FromSeconds($seconds)
}

function Invoke-AvmCatalogRequestSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.IDictionary[]] $Requests,
        [securestring] $GitHubToken,
        [string] $Activity,
        [int] $MaxAttempt = 4
    )

    $normalized = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($request in $Requests) {
        $uri = [uri]$request['Uri']
        Assert-AvmCatalogUri -Uri $uri
        $normalized.Add(@{
                Uri = $uri
                Accept = if ($request.Contains('Accept') -and $request['Accept']) { [string]$request['Accept'] } else { 'application/json' }
                Method = if ($request.Contains('Method') -and $request['Method']) { [string]$request['Method'] } else { 'GET' }
                Body = if ($request.Contains('Body')) { $request['Body'] } else { $null }
                ResponseValidator = if ($request.Contains('ResponseValidator')) { $request['ResponseValidator'] } else { $null }
                AllowNotFound = [bool]$request['AllowNotFound']
                AllowEmptyRepository = [bool]$request['AllowEmptyRepository']
            })
    }
    if ($normalized.Count -eq 0) {
        return , @()
    }
    $client = Get-AvmCatalogHttpClient
    $results = [object[]]::new($normalized.Count)
    $pending = [System.Collections.Generic.List[int]]::new([int[]](0..($normalized.Count - 1)))
    if ($Activity) {
        Write-AvmCatalogProgress ("{0}: issuing {1} request(s)." -f $Activity, $normalized.Count)
    }
    $completed = 0
    $milestone = [Math]::Max(200, [Math]::Ceiling($normalized.Count / 10))
    $reported = 0
    for ($attempt = 1; $attempt -le $MaxAttempt; $attempt++) {
        $retry = [System.Collections.Generic.List[int]]::new()
        $retryHeader = $null
        $lastError = $null
        foreach ($group in ($pending | Group-Object -Property { $normalized[$_].Uri.Host })) {
            $limit = [int]$script:AvmCatalogHostConcurrency[$group.Name]
            $indexes = @($group.Group)
            for ($offset = 0; $offset -lt $indexes.Count; $offset += $limit) {
                $chunk = @($indexes[$offset..([Math]::Min($offset + $limit, $indexes.Count) - 1)])
                $tasks = @{}
                $messages = @{}
                foreach ($index in $chunk) {
                    $entry = $normalized[$index]
                    $messages[$index] = New-AvmCatalogRequestMessage -Uri $entry.Uri -Accept $entry.Accept -Method $entry.Method -Body $entry.Body -GitHubToken $GitHubToken
                    $tasks[$index] = $client.SendAsync($messages[$index], [System.Net.Http.HttpCompletionOption]::ResponseContentRead)
                }
                try {
                    try {
                        [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($chunk | ForEach-Object { $tasks[$_] }))
                    }
                    catch [System.AggregateException] {
                        $lastError = $_.Exception.GetBaseException()
                    }
                    foreach ($index in $chunk) {
                        $entry = $normalized[$index]
                        $task = $tasks[$index]
                        if ($task.IsFaulted -or $task.IsCanceled) {
                            $failure = if ($null -ne $task.Exception) {
                                $task.Exception.GetBaseException()
                            }
                            else {
                                [System.Net.Http.HttpRequestException]::new("Catalog collection was canceled for $($entry.Uri.AbsoluteUri).")
                            }
                            if ($attempt -lt $MaxAttempt) {
                                $lastError = $failure
                                $retry.Add($index)
                                continue
                            }
                            throw $failure
                        }
                        $response = $task.Result
                        $status = [int]$response.StatusCode
                        $header = Get-AvmCatalogResponseHeader -Response $response
                        if ($attempt -lt $MaxAttempt -and (Test-AvmCatalogTransientStatus -StatusCode $status -ResponseHeader $header)) {
                            $retryHeader = $header
                            $retry.Add($index)
                            continue
                        }
                        Assert-AvmCatalogResponseStatus -Uri $entry.Uri -StatusCode $status `
                            -AllowNotFound:$entry.AllowNotFound -AllowEmptyRepository:$entry.AllowEmptyRepository
                        $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                        $results[$index] = [pscustomobject]@{
                            StatusCode = $status
                            Content = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes)
                            Bytes = $bytes
                        }
                        try {
                            if ($null -ne $entry.ResponseValidator) {
                                & $entry.ResponseValidator $results[$index]
                            }
                        }
                        catch [System.IO.InvalidDataException] {
                            $lastError = $_.Exception
                            if ($attempt -lt $MaxAttempt) {
                                $retry.Add($index)
                                continue
                            }
                            throw
                        }
                        $completed++
                    }
                }
                finally {
                    foreach ($index in $chunk) {
                        if ($tasks[$index].Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion) {
                            $tasks[$index].Result.Dispose()
                        }
                        $messages[$index].Dispose()
                    }
                }
                if ($Activity -and ($completed - $reported) -ge $milestone) {
                    $reported = $completed
                    Write-AvmCatalogProgress $Activity -Current $completed -Total $normalized.Count
                }
            }
        }
        if ($retry.Count -eq 0) {
            if ($Activity) {
                Write-AvmCatalogProgress ("{0}: complete." -f $Activity) -Current $normalized.Count -Total $normalized.Count
            }
            return , $results
        }
        if ($attempt -ge $MaxAttempt -and $null -ne $lastError) {
            throw $lastError
        }
        Write-AvmCatalogProgress ("Retrying {0} catalog request(s) after attempt {1}." -f $retry.Count, $attempt)
        Start-Sleep -Milliseconds (Get-AvmCatalogRetryDelay -Attempt $attempt -ResponseHeader $retryHeader).TotalMilliseconds
        $pending = $retry
    }
    return , $results
}

function Invoke-AvmCatalogRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][uri] $Uri,
        [securestring] $GitHubToken,
        [string] $Accept = 'application/json',
        [switch] $AllowNotFound,
        [switch] $AllowEmptyRepository,
        [int] $MaxAttempt = 4
    )

    $request = New-AvmCatalogRequest -Uri $Uri -Accept $Accept -AllowNotFound:$AllowNotFound -AllowEmptyRepository:$AllowEmptyRepository
    return (Invoke-AvmCatalogRequestSet -Requests @($request) -GitHubToken $GitHubToken -MaxAttempt $MaxAttempt)[0]
}

function ConvertTo-AvmCatalogGraphQlString {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Value)

    return '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"'
}

function Invoke-AvmCatalogGraphQlBatch {
    <#
        Resolves many independent GraphQL field selections (one per caller-supplied entry) using
        aliased queries, so that a large fan-out of single-resource lookups (for example one REST
        call per repository or per user) collapses into a handful of batched GraphQL requests.
        Returns one element per input selection, in the same order, holding the resolved data node
        (or $null when GitHub reported the aliased field as not found).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Selections,
        [securestring] $GitHubToken,
        [string] $Activity,
        [int] $BatchSize = 50
    )

    if ($Selections.Count -eq 0) {
        return , @()
    }
    $chunks = [System.Collections.Generic.List[hashtable]]::new()
    for ($offset = 0; $offset -lt $Selections.Count; $offset += $BatchSize) {
        $count = [Math]::Min($BatchSize, $Selections.Count - $offset)
        $fields = [System.Collections.Generic.List[string]]::new()
        for ($index = 0; $index -lt $count; $index++) {
            $fields.Add("g$($index): $($Selections[$offset + $index])")
        }
        $query = 'query { ' + ($fields -join ' ') + ' }'
        $chunks.Add(@{
                Offset = $offset
                Count = $count
                Request = New-AvmCatalogRequest -Uri 'https://api.github.com/graphql' -Method 'POST' -Body (ConvertTo-AvmCatalogJson -Value @{ query = $query })
            })
    }
    $responses = Invoke-AvmCatalogRequestSet -Activity $Activity -GitHubToken $GitHubToken -Requests @($chunks | ForEach-Object { $_.Request })
    $results = [object[]]::new($Selections.Count)
    for ($chunkIndex = 0; $chunkIndex -lt $chunks.Count; $chunkIndex++) {
        $chunk = $chunks[$chunkIndex]
        $document = Get-AvmCatalogResponseJson -Response $responses[$chunkIndex]
        foreach ($graphQlError in @($document['errors'])) {
            if ($null -eq $graphQlError) {
                continue
            }
            $path = @($graphQlError['path'])
            if ($path.Count -eq 0 -or [string]$graphQlError['type'] -cne 'NOT_FOUND') {
                throw [System.IO.InvalidDataException]::new("GitHub GraphQL request failed: $($graphQlError['message'])")
            }
        }
        $data = $document['data']
        for ($index = 0; $index -lt $chunk.Count; $index++) {
            $results[$chunk.Offset + $index] = if ($data -is [System.Collections.IDictionary]) { $data["g$index"] } else { $null }
        }
    }
    return , $results
}

function Copy-AvmCatalogInputFile {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary] $Configuration,
        [Parameter(Mandatory)][System.Collections.IDictionary] $RepositoryRoots,
        [Parameter(Mandatory)][string] $SnapshotPath
    )

    $publication = [ordered]@{ schemaVersion = 1; manifestHash = $Configuration.hash }
    foreach ($role in $Configuration.destinations.Keys) {
        $publication[$role] = [ordered]@{ repository = $Configuration.repositories[$role]; baseFiles = [ordered]@{} }
    }
    $copies = [System.Collections.Generic.List[object]]::new()
    foreach ($output in $Configuration.outputs | Where-Object { $null -ne $_.destination }) {
        $path = Join-Path $RepositoryRoots[$output.destination] $output.targetPath
        $exists = Test-Path -LiteralPath $path -PathType Leaf
        $publication[$output.destination].baseFiles[$output.targetPath] = if ($exists) { (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() } else { $null }
        if ($output.kind -eq 'csv') {
            $path = Join-Path $RepositoryRoots[$output.destination] $output.sourcePath
            $exists = Test-Path -LiteralPath $path -PathType Leaf
            if (-not $exists) {
                throw [System.IO.FileNotFoundException]::new("Required legacy catalog is missing: $path")
            }
            $publication[$output.destination].baseFiles[$output.sourcePath] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
            $relative = "legacy/$($output.sourceFile)"
            $copies.Add(@{ Source = $path; Target = Join-Path $SnapshotPath $relative })
        }
    }
    if ($PSCmdlet.ShouldProcess($SnapshotPath, 'Copy configured catalog inputs and capture publication bases')) {
        foreach ($copy in $copies) {
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($copy.Target))
            [System.IO.File]::Copy($copy.Source, $copy.Target)
        }
    }
    return $publication
}

function Get-AvmCatalogResponseJson {
    [CmdletBinding()]
    param([object] $Response)

    if ($Response.StatusCode -ne 200) {
        throw [System.IO.InvalidDataException]::new('Expected a successful JSON response.')
    }
    $document = [System.Text.Json.JsonDocument]::Parse($Response.Content)
    $document.Dispose()
    return ConvertFrom-Json -InputObject $Response.Content -AsHashtable -Depth 100 -NoEnumerate
}

function Get-AvmCatalogBicepTreeSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Root,
        [System.Collections.IDictionary] $Configuration = (Read-AvmCatalogConfiguration)
    )

    $git = (Get-Command -Name git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $tree = Invoke-AvmCatalogProcess -FilePath $git -ArgumentList @('ls-tree', '-r', '-z', 'HEAD', '--', 'avm') -WorkingDirectory $Root
    $modules = @{}
    $deprecated = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $tree.StdOut.Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries)) {
        if ($entry -cnotmatch '^(?<mode>[0-9]+) (?<type>[a-z]+) [0-9a-f]+\t(?<path>.+)$') {
            throw [System.IO.InvalidDataException]::new('Git returned an unsupported Bicep tree entry.')
        }
        $mode = $Matches.mode
        $type = $Matches.type
        $path = $Matches.path
        if ($path -cnotmatch '^avm/(res|ptn|utl)/' -or
            $path -match '(^|/)(tests|examples|modules|\.test|\.git|\.github|\.avm|\.terraform|\.vscode)(/|$)' -or
            $path -inotmatch '/(main\.bicep|metadata\.json|DEPRECATED\.md)$|/DEPRECATED\.md/') {
            continue
        }
        if ($path -imatch '/DEPRECATED\.md/' -or
            ($path -imatch '/DEPRECATED\.md$' -and -not $path.EndsWith('/DEPRECATED.md', [StringComparison]::Ordinal))) {
            throw [System.IO.InvalidDataException]::new("Deprecation requires one regular file named DEPRECATED.md with exact casing: $path")
        }
        if ($type -cne 'blob' -or $mode -cnotin @('100644', '100755')) {
            throw [System.IO.InvalidDataException]::new("Unsupported Bicep source entry (link or submodule): $path")
        }
        $modulePath = $path.Substring(0, $path.LastIndexOf('/'))
        if ($path.EndsWith('/DEPRECATED.md', [StringComparison]::Ordinal)) {
            $null = $deprecated.Add($modulePath)
            continue
        }
        if (-not $modules.ContainsKey($modulePath)) {
            $modules[$modulePath] = New-AvmCatalogIdentity -Ecosystem bicep -Repository $Configuration.repositories.bicep -ModulePath $modulePath -Configuration $Configuration
            $modules[$modulePath].Directory = Join-Path $Root $modulePath
            $modules[$modulePath].SourcePending = $true
        }
        if ($path -imatch '/main\.bicep$') {
            if (-not $path.EndsWith('/main.bicep', [StringComparison]::Ordinal)) {
                throw [System.IO.InvalidDataException]::new("Bicep module has no main.bicep: $modulePath")
            }
            $modules[$modulePath].SourcePending = $false
        }
        elseif (-not (Test-Path -LiteralPath (Join-Path $Root $path) -PathType Leaf)) {
            throw [System.IO.FileNotFoundException]::new("Bicep metadata from the Git tree is missing from the checkout: $path")
        }
    }
    foreach ($module in $modules.Values) {
        $module.Deprecated = $deprecated.Contains($module.ModulePath)
    }
    return @($modules.Values)
}

function Copy-AvmCatalogBicepSource {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Sources,
        [Parameter(Mandatory)][string] $Destination
    )

    foreach ($source in $Sources) {
        if (Test-Path -LiteralPath $source.Directory -PathType Container) {
            $links = @(Get-Item -LiteralPath $source.Directory
                Get-ChildItem -LiteralPath $source.Directory -Force) |
                Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReparsePoint }
            if ($links) {
                throw [System.IO.InvalidDataException]::new("Source snapshots must not contain links: $($source.Directory)")
            }
        }
    }
    foreach ($source in $Sources) {
        $directory = Join-Path $Destination $source.ModulePath
        if ($PSCmdlet.ShouldProcess($directory, 'Save Bicep source-presence and metadata evidence into the catalog snapshot')) {
            $null = [System.IO.Directory]::CreateDirectory($directory)
            if (-not $source.SourcePending) {
                [System.IO.File]::WriteAllBytes((Join-Path $directory '.avm-source-present'), [byte[]]@())
            }
            if ($source.Deprecated) {
                [System.IO.File]::WriteAllBytes((Join-Path $directory 'DEPRECATED.md'), [byte[]]@())
            }
            if (Test-Path -LiteralPath $source.Directory -PathType Container) {
                $null = Test-AvmCatalogDeprecationMarker -Path $source.Directory
                foreach ($file in @(Get-ChildItem -LiteralPath $source.Directory -File |
                        Where-Object { $_.Name -ieq 'metadata.json' })) {
                    [System.IO.File]::Copy($file.FullName, (Join-Path $directory $file.Name))
                }
            }
        }
    }
}

function Get-AvmCatalogPublicationDate {
    [CmdletBinding()]
    param([object] $Value, [string] $Identity)

    if ($Value -is [DateTimeOffset]) {
        return $Value.ToUniversalTime()
    }
    if ($Value -is [DateTime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) {
        return [DateTimeOffset]::new($Value).ToUniversalTime()
    }

    $date = [DateTimeOffset]::MinValue
    if ($Value -isnot [string] -or
        $Value -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$' -or
        -not [DateTimeOffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind, [ref]$date)) {
        throw [System.IO.InvalidDataException]::new("Registry does not provide a supported publication timestamp for $Identity.")
    }
    return $date.ToUniversalTime()
}

function Get-AvmCatalogVersions {
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]] $Versions)

    $unique = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($version in $Versions) {
        $parsed = $null
        if ($version -isnot [string] -or $version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+' -or
            -not [System.Management.Automation.SemanticVersion]::TryParse($version, [ref]$parsed)) {
            throw [System.IO.InvalidDataException]::new("Registry returned an unsupported version: $version")
        }
        if (-not $unique.Add($version)) {
            throw [System.IO.InvalidDataException]::new("Registry returned a duplicate version: $version")
        }
    }
    return ,@($unique | Sort-Object { [System.Management.Automation.SemanticVersion]::Parse($_) })
}

function New-AvmCatalogRegistryResult {
    [CmdletBinding()]
    param(
        [string] $Version,
        [AllowNull()][object] $FirstPublished,
        [AllowNull()][object] $Downloads
    )

    return [ordered]@{
        status = if ($Version) { 'available' } else { 'not-published' }
        currentVersion = if ($Version) { $Version } else { $null }
        firstPublishedIn = if ($null -ne $FirstPublished) { $FirstPublished.ToString('yyyy-MM', [Globalization.CultureInfo]::InvariantCulture) } else { $null }
        downloads = $Downloads
    }
}

function Get-AvmCatalogBicepRegistrySet {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Identities)

    $results = @{}
    $tagResponses = Invoke-AvmCatalogRequestSet -Activity 'Bicep registry tag lists' -Requests @(foreach ($identity in $Identities) {
            New-AvmCatalogRequest -Uri "https://mcr.microsoft.com/v2/bicep/$($identity.ModulePath)/tags/list" -AllowNotFound
        })
    $manifestRequests = [System.Collections.Generic.List[hashtable]]::new()
    $manifestOwners = [System.Collections.Generic.List[hashtable]]::new()
    $current = @{}
    for ($index = 0; $index -lt $Identities.Count; $index++) {
        $identity = $Identities[$index]
        $path = $identity.ModulePath
        $response = $tagResponses[$index]
        if ($response.StatusCode -eq 404) {
            $results[$identity.Key] = New-AvmCatalogRegistryResult
            continue
        }
        $body = Get-AvmCatalogResponseJson -Response $response
        if ($body.name -cne "bicep/$path" -or $body.tags -isnot [array]) {
            throw [System.IO.InvalidDataException]::new("Unexpected MCR tag-list contract for $path.")
        }
        $versions = Get-AvmCatalogVersions -Versions $body.tags
        if ($versions.Count -eq 0) {
            $results[$identity.Key] = New-AvmCatalogRegistryResult
            continue
        }
        $current[$identity.Key] = $versions[-1]
        foreach ($version in $versions) {
            $manifestRequests.Add((New-AvmCatalogRequest -Uri "https://mcr.microsoft.com/v2/bicep/$path/manifests/$version" `
                        -Accept 'application/vnd.oci.image.manifest.v1+json'))
            $manifestOwners.Add(@{ Key = $identity.Key; Path = $path; Version = $version })
        }
    }
    $manifestResponses = Invoke-AvmCatalogRequestSet -Activity 'Bicep registry manifests' -Requests @($manifestRequests)
    $first = @{}
    for ($index = 0; $index -lt $manifestOwners.Count; $index++) {
        $owner = $manifestOwners[$index]
        $manifest = Get-AvmCatalogResponseJson -Response $manifestResponses[$index]
        if ($manifest.schemaVersion -ne 2 -or $manifest.mediaType -cne 'application/vnd.oci.image.manifest.v1+json' -or
            -not $manifest.Contains('annotations') -or -not $manifest.annotations.Contains('org.opencontainers.image.created')) {
            throw [System.IO.InvalidDataException]::new("MCR manifest lacks a supported creation timestamp: $($owner.Path)`:$($owner.Version)")
        }
        $date = Get-AvmCatalogPublicationDate -Value $manifest.annotations['org.opencontainers.image.created'] -Identity "$($owner.Path)`:$($owner.Version)"
        if (-not $first.ContainsKey($owner.Key) -or $date -lt $first[$owner.Key]) {
            $first[$owner.Key] = $date
        }
    }
    foreach ($key in $current.Keys) {
        $results[$key] = New-AvmCatalogRegistryResult -Version $current[$key] -FirstPublished $first[$key]
    }
    return $results
}

function Get-AvmCatalogBicepRegistry {
    [CmdletBinding()]
    param([object] $Identity)

    return (Get-AvmCatalogBicepRegistrySet -Identities @($Identity))[$Identity.Key]
}

function Get-AvmCatalogTerraformRegistrySet {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Identities)

    $roots = [System.Collections.Generic.List[hashtable]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($identity in $Identities) {
        if ($seen.Add($identity.Repository)) {
            $roots.Add(@{
                    Repository = $identity.Repository
                    Base = "https://registry.terraform.io/v1/modules/Azure/$($identity.RepositoryId)/$($identity.Provider)"
                    Identity = $identity
                })
        }
    }
    $responseValidator = (Get-Command -Name Assert-AvmCatalogTerraformRegistryModuleResponse -CommandType Function).ScriptBlock
    $rootResponses = Invoke-AvmCatalogRequestSet -Activity 'Terraform registry modules' -Requests @(foreach ($root in $roots) {
            $identity = $root.Identity
            New-AvmCatalogRequest -Uri $root.Base -AllowNotFound -ResponseValidator (
                {
                    param([object] $Response)
                    & $responseValidator -Response $Response -Identity $identity
                }.GetNewClosure()
            )
        })
    $results = @{}
    $releaseRequests = [System.Collections.Generic.List[hashtable]]::new()
    $releaseOwners = [System.Collections.Generic.List[hashtable]]::new()
    for ($index = 0; $index -lt $roots.Count; $index++) {
        $root = $roots[$index]
        $identity = $root.Identity
        $response = $rootResponses[$index]
        if ($response.StatusCode -eq 404) {
            $results[$root.Repository] = [pscustomobject]@{ Root = New-AvmCatalogRegistryResult; Children = @{} }
            continue
        }
        $latest = Get-AvmCatalogResponseJson -Response $response
        if ($latest.namespace -cne 'Azure' -or $latest.name -cne $identity.RepositoryId -or $latest.provider -cne $identity.Provider -or
            $latest.versions -isnot [array] -or $latest.versions.Count -eq 0) {
            throw [System.IO.InvalidDataException]::new("Unexpected Terraform Registry module identity: $($identity.Repository)")
        }
        $versions = Get-AvmCatalogVersions -Versions $latest.versions
        if ($versions -cnotcontains $latest.version) {
            throw [System.IO.InvalidDataException]::new('Terraform Registry current version is not in its version list.')
        }
        $downloads = $null
        if ($latest.Contains('downloads') -and $null -ne $latest.downloads) {
            if ($latest.downloads -isnot [long] -and $latest.downloads -isnot [int]) {
                throw [System.IO.InvalidDataException]::new('Terraform Registry downloads must be an integer when supplied.')
            }
            if ($latest.downloads -lt 0) {
                throw [System.IO.InvalidDataException]::new('Terraform Registry downloads cannot be negative.')
            }
            $downloads = $latest.downloads
        }
        $root.Latest = $latest
        $root.Versions = $versions
        $root.Downloads = $downloads
        foreach ($version in $versions) {
            if ($version -ceq $latest.version) {
                continue
            }
            $releaseRequests.Add((New-AvmCatalogRequest -Uri "$($root.Base)/$version"))
            $releaseOwners.Add(@{ Repository = $root.Repository; Version = $version })
        }
    }
    $releaseResponses = Invoke-AvmCatalogRequestSet -Activity 'Terraform registry versions' -Requests @($releaseRequests)
    $releases = @{}
    for ($index = 0; $index -lt $releaseOwners.Count; $index++) {
        $owner = $releaseOwners[$index]
        $releases["$($owner.Repository)/$($owner.Version)"] = Get-AvmCatalogResponseJson -Response $releaseResponses[$index]
    }
    foreach ($root in $roots) {
        if ($results.ContainsKey($root.Repository)) {
            continue
        }
        $latest = $root.Latest
        $first = [DateTimeOffset]::MaxValue
        $children = @{}
        foreach ($version in $root.Versions) {
            $release = if ($version -ceq $latest.version) { $latest } else { $releases["$($root.Repository)/$version"] }
            if ($release.version -cne $version -or $release.submodules -isnot [array]) {
                throw [System.IO.InvalidDataException]::new("Unsupported Terraform release contract: $($root.Base)/$version")
            }
            $date = Get-AvmCatalogPublicationDate -Value $release.published_at -Identity "$($root.Base)/$version"
            if ($date -lt $first) {
                $first = $date
            }
            foreach ($child in $release.submodules) {
                if ($child.path -cnotmatch '^modules/[a-z0-9_-]+$') {
                    continue
                }
                if (-not $children.ContainsKey($child.path)) {
                    $children[$child.path] = @{ First = $date; Version = $version }
                }
                if ($date -lt $children[$child.path].First) {
                    $children[$child.path].First = $date
                }
                $children[$child.path].Version = $version
            }
        }
        $childResults = @{}
        foreach ($path in $children.Keys) {
            $childResults[$path] = New-AvmCatalogRegistryResult -Version $children[$path].Version -FirstPublished $children[$path].First
        }
        $results[$root.Repository] = [pscustomobject]@{
            Root = New-AvmCatalogRegistryResult -Version $latest.version -FirstPublished $first -Downloads $root.Downloads
            Children = $childResults
        }
    }
    return $results
}

function Assert-AvmCatalogTerraformRegistryModuleResponse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object] $Response,
        [Parameter(Mandatory)][object] $Identity
    )

    if ($Response.StatusCode -eq 404) {
        return
    }
    try {
        $latest = Get-AvmCatalogResponseJson -Response $Response
    }
    catch [System.Text.Json.JsonException] {
        throw [System.IO.InvalidDataException]::new(
            "Terraform Registry returned invalid JSON for $($Identity.Repository).",
            $_.Exception
        )
    }
    $required = @('namespace', 'name', 'provider', 'version', 'versions')
    if ($latest -isnot [System.Collections.IDictionary] -or
        @($required | Where-Object { -not $latest.Contains($_) }).Count -gt 0 -or
        $latest['namespace'] -cne 'Azure' -or $latest['name'] -cne $Identity.RepositoryId -or $latest['provider'] -cne $Identity.Provider -or
        $latest['versions'] -isnot [array] -or $latest['versions'].Count -eq 0 -or
        [string]::IsNullOrWhiteSpace([string]$latest['version'])) {
        throw [System.IO.InvalidDataException]::new(
            "Terraform Registry returned an unexpected module contract for $($Identity.Repository): " +
            "expected Azure/$($Identity.RepositoryId)/$($Identity.Provider), a current version, and a non-empty versions array."
        )
    }
}

function Get-AvmCatalogTerraformRegistry {
    [CmdletBinding()]
    param([object] $Identity)

    return (Get-AvmCatalogTerraformRegistrySet -Identities @($Identity))[$Identity.Repository]
}

function Get-AvmCatalogTerraformRegistryVersion {
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)][object] $Identity,
        [Parameter(Mandatory)][string] $Version
    )

    if ($Version -cnotmatch '^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)$') {
        throw [System.ArgumentException]::new(
            'Terraform Registry verification requires an exact stable MAJOR.MINOR.PATCH version.')
    }
    $uri = "https://registry.terraform.io/v1/modules/Azure/$($Identity.RepositoryId)/$($Identity.Provider)/$Version"
    $response = (Invoke-AvmCatalogRequestSet `
            -Activity "Terraform registry version $Version" `
            -Requests @((New-AvmCatalogRequest -Uri $uri -AllowNotFound)))[0]
    if ($response.StatusCode -eq 404) {
        return $null
    }
    $release = Get-AvmCatalogResponseJson -Response $response
    if ($release -isnot [System.Collections.IDictionary] -or
        $release.version -cne $Version -or
        $release.submodules -isnot [array]) {
        throw [System.IO.InvalidDataException]::new(
            "Terraform Registry returned an unexpected exact-version contract for $uri.")
    }
    return $release
}

function Get-AvmCatalogEnrichment {
    [CmdletBinding()]
    param([object] $Inventory, [securestring] $GitHubToken)

    $github = [ordered]@{ users = @{}; teams = @{} }
    $handles = [System.Collections.Generic.List[string]]::new()
    $teams = [System.Collections.Generic.List[string]]::new()
    $known = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($item in $Inventory.Items) {
        if ($item.Record.metadataSource -ne 'metadata') {
            continue
        }
        foreach ($owner in $item.Record.owners) {
            if (-not $known.Add($owner)) {
                continue
            }
            if (-not $owner.StartsWith('@')) {
                $handles.Add($owner)
                continue
            }
            if ($owner -cnotmatch '^@Azure/(?<slug>[a-z0-9]+(-[a-z0-9]+)*)$') {
                throw [System.IO.InvalidDataException]::new("Only Azure owner teams are supported: $owner")
            }
            $teams.Add($owner)
        }
    }
    $userSelections = @(foreach ($handle in $handles) {
            "user(login: $(ConvertTo-AvmCatalogGraphQlString $handle)) { login name __typename }"
        })
    $teamSelections = @(foreach ($team in $teams) {
            "organization(login: `"Azure`") { team(slug: $(ConvertTo-AvmCatalogGraphQlString $team.Substring('@Azure/'.Length))) { slug description organization { login } } }"
        })
    $resolved = Invoke-AvmCatalogGraphQlBatch -Activity 'GitHub owner and team profiles' -GitHubToken $GitHubToken -Selections @($userSelections + $teamSelections)
    for ($index = 0; $index -lt $handles.Count; $index++) {
        $body = $resolved[$index]
        if ($null -eq $body) {
            $github.users[$handles[$index]] = $null
            Write-AvmCatalogProgress ("GitHub owner {0} no longer exists; the modules that name them cannot be published." -f $handles[$index])
            continue
        }
        $github.users[$handles[$index]] = [ordered]@{ login = $body.login; name = $body.name; type = $body.__typename }
    }
    for ($index = 0; $index -lt $teams.Count; $index++) {
        $organization = $resolved[$handles.Count + $index]
        $team = if ($null -ne $organization) { $organization['team'] } else { $null }
        if ($null -eq $team) {
            $github.teams[$teams[$index]] = $null
            Write-AvmCatalogProgress ("GitHub owner team {0} no longer exists; the modules that name it cannot be published." -f $teams[$index])
            continue
        }
        $github.teams[$teams[$index]] = [ordered]@{
            slug = $team.slug
            organization = $team.organization.login
            description = $team.description
        }
    }
    foreach ($item in $Inventory.Items) {
        if ($item.Record.metadataSource -eq 'metadata') {
            $null = Resolve-AvmCatalogOwnerProfiles -Owners $item.Record.owners -Cache $github
        }
    }
    $bicep = Get-AvmCatalogBicepRegistrySet `
        -Identities @($Inventory.Items | Where-Object { $_.Identity.Ecosystem -eq 'bicep' } | ForEach-Object { $_.Identity })
    $terraform = Get-AvmCatalogTerraformRegistrySet `
        -Identities @($Inventory.Items | Where-Object { $_.Identity.Ecosystem -ne 'bicep' } | ForEach-Object { $_.Identity })
    $registry = [ordered]@{}
    foreach ($item in $Inventory.Items) {
        if ($item.Identity.Ecosystem -eq 'bicep') {
            $registry[$item.Identity.Key] = $bicep[$item.Identity.Key]
            continue
        }
        $family = $terraform[$item.Identity.Repository]
        $path = $item.Identity.ModulePath
        $registry[$item.Identity.Key] = if ($path -eq '.') {
            $family.Root
        }
        elseif ($family.Children.ContainsKey($path)) {
            $family.Children[$path]
        }
        else {
            New-AvmCatalogRegistryResult
        }
    }
    return [pscustomobject]@{ GitHub = $github; Registry = $registry }
}

function Save-AvmCatalogTerraformSnapshotSources {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $MonorepoRoot,
        [Parameter(Mandatory)][string] $Destination,
        [Parameter(Mandatory)][string] $LegacyPath,
        [Parameter(Mandatory)][System.Collections.IDictionary] $Configuration,
        [Parameter(Mandatory)][securestring] $GitHubToken,
        [Parameter(Mandatory)][string] $Git
    )

    $modules = @(Get-AvmTerraformMonorepoModuleIndex -RepositoryRoot $MonorepoRoot -SkipModuleVersionCheck)
    $migratedRepositories = @($modules | ForEach-Object { $_.Repository })
    $migratedRevisions = @()
    if ($migratedRepositories.Count -gt 0) {
        $migratedRevisions = @(Get-AvmCatalogTerraformRepositoryRevisions -Repository $migratedRepositories -GitHubToken $GitHubToken)
    }
    $repositories = @(
        Get-AvmCatalogTerraformRepositories -GitHubToken $GitHubToken -LegacyPath $LegacyPath -Configuration $Configuration |
            Where-Object { $_ -cnotin $migratedRepositories }
    )
    Write-AvmCatalogProgress ("Discovered {0} Terraform module repositories." -f $repositories.Count)
    $sources = Save-AvmCatalogTerraformSourceSet -GitHubToken $GitHubToken -Confirm:$false -Target @(foreach ($repository in $repositories) {
            @{ Repository = $repository; Destination = (Join-Path $Destination $repository.Substring('Azure/'.Length)) }
        })
    foreach ($source in $sources) { $source }
    foreach ($revision in $migratedRevisions) { $revision }
    if ($modules.Count -gt 0) {
        Copy-AvmCatalogTerraformMonorepoSource -RepositoryRoot $MonorepoRoot `
            -Destination $Destination -Module $modules -Confirm:$false
        $revision = Invoke-AvmCatalogProcess -FilePath $Git -ArgumentList @('rev-parse', 'HEAD') `
            -WorkingDirectory $MonorepoRoot
        [ordered]@{
            repository = 'Azure/avm'
            commit     = $revision.StdOut.Trim()
            status     = 'collected'
            provenance = 'monorepo-source'
        }
    }
}

function Get-AvmCatalogTerraformRepositories {
    [CmdletBinding()]
    param(
        [securestring] $GitHubToken,
        [string] $LegacyPath,
        [System.Collections.IDictionary] $Configuration = (Read-AvmCatalogConfiguration)
    )

    $repositories = @{}
    foreach ($provider in @('azurerm', 'azapi', 'azure')) {
        foreach ($kind in @('res', 'ptn', 'utl')) {
            $prefix = "terraform-$provider-avm-$kind-"
            $query = [uri]::EscapeDataString("org:Azure is:public fork:false in:name $prefix")
            $page = 1
            $received = 0
            do {
                $result = Get-AvmCatalogResponseJson -Response (Invoke-AvmCatalogRequest `
                        -Uri "https://api.github.com/search/repositories?q=$query&per_page=100&page=$page" -GitHubToken $GitHubToken)
                if ($result.incomplete_results -ne $false -or $result.total_count -gt 1000 -or $result.items -isnot [array]) {
                    throw [System.IO.InvalidDataException]::new("GitHub search is incomplete for $prefix; refusing a partial fleet snapshot.")
                }
                foreach ($repository in $result.items) {
                    if ($repository.full_name -cmatch "^Azure/$prefix[a-z0-9-]+$" -and -not $repository.private -and -not $repository.fork) {
                        $repositories[$repository.full_name] = $true
                    }
                }
                $received += $result.items.Count
                if ($result.items.Count -eq 0 -and $received -lt $result.total_count) {
                    throw [System.IO.InvalidDataException]::new("GitHub search pagination ended early for $prefix.")
                }
                $page++
            } while ($received -lt $result.total_count)
        }
    }
    foreach ($output in $Configuration.outputs | Where-Object { $_.kind -ceq 'csv' -and $_.ecosystem -ceq 'terraform' }) {
        $table = Read-AvmCatalogCsv -Path (Join-Path $LegacyPath $output.sourceFile)
        foreach ($row in $table.Rows) {
            $match = [regex]::Match([string]$row.RepoURL, '^https://github\.com/(?<repository>Azure/terraform-(azurerm|azapi|azure)-avm-(res|ptn|utl)-[a-z0-9-]+)(/|$)')
            if ($match.Success) {
                $repositories[$match.Groups['repository'].Value] = $true
            }
        }
    }
    return Get-AvmCatalogOrdinal -Values @($repositories.Keys)
}

function Get-AvmCatalogTerraformRepositoryRevisions {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Repository, [securestring] $GitHubToken)

    $repositories = @($Repository)
    if ($repositories.Count -eq 0) {
        return @()
    }

    $repositoryInfos = Invoke-AvmCatalogGraphQlBatch -Activity 'Terraform repository metadata and commits' `
        -GitHubToken $GitHubToken -Selections (Get-AvmCatalogTerraformRepositoryGraphQlSelections -Repository $repositories)

    $revisions = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $repositories.Count; $index++) {
        $state = Resolve-AvmCatalogTerraformRepositoryState -Repository $repositories[$index] `
            -RepositoryInfo $repositoryInfos[$index] -RequireRepository -MonorepoRepositoryRequired
        $revisions.Add([ordered]@{
                repository = $state.Repository
                commit = $state.Commit
                status = $state.Status
                archived = $state.Archived
                provenance = 'archive-only'
            })
    }
    return ,$revisions.ToArray()
}

function Get-AvmCatalogTerraformSourcePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Repository, [Parameter(Mandatory)][object] $Tree)

    if ($Tree.truncated -ne $false -or $Tree.tree -isnot [array]) {
        throw [System.IO.InvalidDataException]::new("GitHub returned a truncated tree for $Repository.")
    }
    $files = @{}
    $sourceDirectories = @{}
    foreach ($entry in $Tree.tree) {
        if ($entry.path -cmatch '^(modules/[^/]+/)?[^/]+\.tf(\.json)?$') {
            $directory = if ($entry.path.Contains('/')) { $entry.path.Substring(0, $entry.path.LastIndexOf('/')) } else { '.' }
            if ($directory -cnotmatch '^(\.|modules/[a-z0-9_-]+)$') {
                throw [System.IO.InvalidDataException]::new("Unsupported Terraform module directory in $Repository`: $directory")
            }
            if (-not $sourceDirectories.ContainsKey($directory)) {
                $sourceDirectories[$directory] = $entry
            }
        }
        if ($entry.path -imatch '^(modules/[^/]+/)?metadata\.json$') {
            $files[$entry.path] = $entry
        }
    }
    foreach ($entry in $sourceDirectories.Values) {
        $files[$entry.path] = $entry
    }
    return $files
}

function Save-AvmCatalogTerraformSourceSet {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Target, [securestring] $GitHubToken)

    $repositories = @($Target | ForEach-Object { [string]$_.Repository })
    $revisions = [ordered]@{}
    $trees = [System.Collections.Generic.List[hashtable]]::new()
    $repositoryInfos = Invoke-AvmCatalogGraphQlBatch -Activity 'Terraform repository metadata and commits' `
        -GitHubToken $GitHubToken -Selections (Get-AvmCatalogTerraformRepositoryGraphQlSelections -Repository $repositories -IncludeTree)
    for ($index = 0; $index -lt $repositories.Count; $index++) {
        $state = Resolve-AvmCatalogTerraformRepositoryState -Repository $repositories[$index] `
            -RepositoryInfo $repositoryInfos[$index] -RequireTree
        if ($state.Status -ceq 'not-found') {
            $revisions[$state.Repository] = [ordered]@{
                repository = $state.Repository; commit = $null; status = 'not-found'; archived = $null; provenance = 'source-snapshot'
            }
            continue
        }
        if ($state.Status -ceq 'empty') {
            $revisions[$state.Repository] = [ordered]@{
                repository = $state.Repository; commit = $null; status = 'empty'; archived = $state.Archived; provenance = 'source-snapshot'
            }
            continue
        }
        $trees.Add(@{
                Repository = $state.Repository
                Destination = [string]$Target[$index].Destination
                Archived = $state.Archived
                Commit = $state.Commit
                TreeSha = $state.TreeSha
            })
    }
    $treeResponses = Invoke-AvmCatalogRequestSet -Activity 'Terraform repository trees' -GitHubToken $GitHubToken -Requests @(foreach ($entry in $trees) {
            New-AvmCatalogRequest -Uri "https://api.github.com/repos/$($entry.Repository)/git/trees/$($entry.TreeSha)?recursive=1"
        })
    $blobRequests = [System.Collections.Generic.List[hashtable]]::new()
    $blobOwners = [System.Collections.Generic.List[hashtable]]::new()
    $sourceMarkers = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $trees.Count; $index++) {
        $entry = $trees[$index]
        $files = Get-AvmCatalogTerraformSourcePath -Repository $entry.Repository -Tree (Get-AvmCatalogResponseJson -Response $treeResponses[$index])
        foreach ($path in (Get-AvmCatalogOrdinal -Values @($files.Keys))) {
            $file = $files[$path]
            $isSource = $path -cmatch '\.tf(\.json)?$'
            if ($file.type -cne 'blob' -or $file.mode -cnotin @('100644', '100755') -or (-not $isSource -and $file.size -gt 5MB)) {
                throw [System.IO.InvalidDataException]::new("Unsupported source entry (link, submodule or oversized blob): $($entry.Repository)/$path")
            }
            if ($isSource) {
                $sourceMarkers.Add((Join-Path ([System.IO.Path]::GetDirectoryName((Join-Path $entry.Destination $path))) '.avm-source-present'))
                continue
            }
            $blobRequests.Add((New-AvmCatalogRequest -Uri "https://raw.githubusercontent.com/$($entry.Repository)/$($entry.Commit)/$path" -Accept 'text/plain'))
            $blobOwners.Add(@{ Entry = $entry; Path = $path; Sha = $file.sha })
        }
        $revisions[$entry.Repository] = [ordered]@{
            repository = $entry.Repository; commit = $entry.Commit; status = 'collected'; archived = $entry.Archived; provenance = 'source-snapshot'
        }
    }
    $blobResponses = Invoke-AvmCatalogRequestSet -Activity 'Terraform metadata blobs' -GitHubToken $GitHubToken -Requests @($blobRequests)
    for ($index = 0; $index -lt $blobOwners.Count; $index++) {
        $owner = $blobOwners[$index]
        $content = $blobResponses[$index]
        $prefix = [System.Text.Encoding]::UTF8.GetBytes("blob $($content.Bytes.Length)`0")
        $blob = [byte[]]::new($prefix.Length + $content.Bytes.Length)
        $prefix.CopyTo($blob, 0)
        $content.Bytes.CopyTo($blob, $prefix.Length)
        $sha = [Convert]::ToHexString([System.Security.Cryptography.SHA1]::HashData($blob)).ToLowerInvariant()
        if ($sha -cne $owner.Sha) {
            throw [System.Security.SecurityException]::new("Git blob verification failed for $($owner.Entry.Repository)/$($owner.Path).")
        }
        $owner.Bytes = $content.Bytes
    }
    foreach ($owner in $blobOwners) {
        if ($PSCmdlet.ShouldProcess("$($owner.Entry.Repository)/$($owner.Path)", 'Save read-only catalog source snapshot')) {
            $target = Join-Path $owner.Entry.Destination $owner.Path
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
            [System.IO.File]::WriteAllBytes($target, $owner.Bytes)
        }
    }
    foreach ($marker in $sourceMarkers) {
        if ($PSCmdlet.ShouldProcess($marker, 'Save source-presence evidence from the immutable Git tree')) {
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($marker))
            [System.IO.File]::WriteAllBytes($marker, [byte[]]@())
        }
    }
    return , @($repositories | ForEach-Object { $revisions[$_] })
}

function Get-AvmCatalogTerraformRepositoryGraphQlSelections {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Repository, [switch] $IncludeTree)

    $commitSelection = if ($IncludeTree) { 'oid ... on Commit { tree { oid } }' } else { 'oid' }
    return @($Repository | ForEach-Object {
            $separator = $_.IndexOf('/')
            $owner = $_.Substring(0, $separator)
            $name = $_.Substring($separator + 1)
            "repository(owner: $(ConvertTo-AvmCatalogGraphQlString $owner), name: $(ConvertTo-AvmCatalogGraphQlString $name)) " +
            "{ nameWithOwner isPrivate isArchived defaultBranchRef { target { $commitSelection } } }"
        })
}

function Resolve-AvmCatalogTerraformRepositoryState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Repository,
        [object] $RepositoryInfo,
        [switch] $RequireRepository,
        [switch] $RequireTree,
        [switch] $MonorepoRepositoryRequired
    )

    if ($null -eq $RepositoryInfo) {
        if ($RequireRepository) {
            if ($MonorepoRepositoryRequired) {
                throw [System.IO.InvalidDataException]::new(
                    "Monorepo metadata declares migrated Terraform repository '$Repository', but GitHub cannot resolve it. " +
                    'Collect a new snapshot after restoring or correcting the publishing repository identity.')
            }
            throw [System.IO.InvalidDataException]::new("Expected a public, unrenamed repository: $Repository")
        }
        return [pscustomobject]@{ Repository = $Repository; Commit = $null; TreeSha = $null; Status = 'not-found'; Archived = $null }
    }
    if ([string]$RepositoryInfo['nameWithOwner'] -cne $Repository -or $RepositoryInfo['isPrivate']) {
        throw [System.IO.InvalidDataException]::new("Expected a public, unrenamed repository: $Repository")
    }
    if ($RepositoryInfo['isArchived'] -isnot [bool]) {
        throw [System.IO.InvalidDataException]::new("GitHub did not return a valid archived flag for $Repository. Collect a new snapshot.")
    }
    $archived = $RepositoryInfo['isArchived']
    $defaultBranchRef = $RepositoryInfo['defaultBranchRef']
    $headTarget = if ($null -ne $defaultBranchRef) { $defaultBranchRef['target'] } else { $null }
    if ($null -eq $headTarget) {
        return [pscustomobject]@{ Repository = $Repository; Commit = $null; TreeSha = $null; Status = 'empty'; Archived = $archived }
    }
    $commitSha = [string]$headTarget['oid']
    $treeInfo = if ($RequireTree) { $headTarget['tree'] } else { $null }
    $treeSha = if ($null -ne $treeInfo) { [string]$treeInfo['oid'] } else { $null }
    if ($commitSha -cnotmatch '^[0-9a-f]{40}$' -or ($RequireTree -and $treeSha -cnotmatch '^[0-9a-f]{40}$')) {
        throw [System.IO.InvalidDataException]::new("Cannot resolve an immutable source commit for $Repository.")
    }
    return [pscustomobject]@{ Repository = $Repository; Commit = $commitSha; TreeSha = $treeSha; Status = 'collected'; Archived = $archived }
}

function Copy-AvmCatalogTerraformMonorepoSource {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $RepositoryRoot,
        [Parameter(Mandatory)][string] $Destination,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Module
    )

    foreach ($entry in $Module) {
        $source = Join-Path $RepositoryRoot (
            $entry.ModulePath.Replace('/', [IO.Path]::DirectorySeparatorChar)
        )
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            throw [System.IO.FileNotFoundException]::new(
                "Terraform monorepo module source is missing: $($entry.ModulePath)")
        }
        $target = Join-Path $Destination (
            $entry.Repository.Substring('Azure/'.Length)
        )
        $directories = @(Get-Item -LiteralPath $source) + @(
            Get-ChildItem -LiteralPath (Join-Path $source 'modules') `
                -Directory -ErrorAction SilentlyContinue
        )
        foreach ($directory in $directories) {
            $scope = [IO.Path]::GetRelativePath(
                $source, $directory.FullName).Replace('\', '/')
            if ($scope -ceq '.') { $scope = '.' }
            $scopeTarget = if ($scope -ceq '.') {
                $target
            }
            else {
                Join-Path $target $scope
            }
            $hasSource = @(
                Get-ChildItem -LiteralPath $directory.FullName -File `
                    -Filter '*.tf' -ErrorAction SilentlyContinue
            ).Count -gt 0 -or @(
                Get-ChildItem -LiteralPath $directory.FullName -File `
                    -Filter '*.tf.json' -ErrorAction SilentlyContinue
            ).Count -gt 0
            $metadata = Join-Path $directory.FullName 'metadata.json'
            if (-not $hasSource -and -not (Test-Path -LiteralPath $metadata -PathType Leaf)) {
                continue
            }
            if ($PSCmdlet.ShouldProcess(
                    $scopeTarget,
                    'Save Terraform monorepo source evidence into the catalog snapshot')) {
                $null = New-Item -ItemType Directory -Path $scopeTarget -Force
                $sourceModulePath = if ($scope -ceq '.') {
                    $entry.ModulePath
                }
                else {
                    "$($entry.ModulePath)/$scope"
                }
                if ($hasSource) {
                    [IO.File]::WriteAllBytes(
                        (Join-Path $scopeTarget '.avm-source-present'), [byte[]]@())
                }
                [IO.File]::WriteAllText(
                    (Join-Path $scopeTarget '.avm-monorepo-path'),
                    $sourceModulePath + "`n",
                    [System.Text.UTF8Encoding]::new($false))
                if (Test-Path -LiteralPath $metadata -PathType Leaf) {
                    [IO.File]::Copy($metadata, (Join-Path $scopeTarget 'metadata.json'))
                }
            }
        }
    }
}

function Save-AvmCatalogTerraformSource {
    [CmdletBinding(SupportsShouldProcess)]
    param([string] $Repository, [string] $Destination, [securestring] $GitHubToken)

    return (Save-AvmCatalogTerraformSourceSet -GitHubToken $GitHubToken `
            -Target @(@{ Repository = $Repository; Destination = $Destination }))[0]
}

function Invoke-AvmCatalogProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $FilePath,
        [string[]] $ArgumentList,
        [string] $WorkingDirectory,
        [hashtable] $EnvVars,
        [switch] $IgnoreExitCode
    )

    $module = Get-Module -Name Avm.Authoring
    if ($null -eq $module) {
        throw [System.InvalidOperationException]::new('Import the trusted local Avm.Authoring manifest before invoking catalog processes.')
    }
    $parameters = @{
        FilePath = $FilePath; ArgumentList = $ArgumentList; WorkingDirectory = $WorkingDirectory
        EnvVars = $EnvVars; IgnoreExitCode = $IgnoreExitCode; TimeoutSec = 300
    }
    return & $module { param($Arguments) Invoke-AvmProcess @Arguments } $parameters
}
