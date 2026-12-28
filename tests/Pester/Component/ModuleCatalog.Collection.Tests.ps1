#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $repoRoot = Join-Path $PSScriptRoot '..' '..' '..'
    $catalogScripts = Join-Path $repoRoot 'repository-management' 'module-catalog' 'scripts'
    . (Join-Path $PSScriptRoot '..' 'Helpers' 'ModuleCatalogFixture.ps1')
    . (Join-Path $catalogScripts 'ModuleCatalog.ps1')
    . (Join-Path $catalogScripts 'ModuleCatalog.Collection.ps1')
    . (Join-Path $catalogScripts 'ModuleCatalog.Publication.ps1')
    $originalOffline = $env:AVM_OFFLINE

    if (-not ('AvmCatalogStubHandler' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

public class AvmCatalogStubHandler : HttpMessageHandler
{
    public List<string> Requested = new List<string>();
    public Dictionary<string, int> AttemptsByUri = new Dictionary<string, int>();
    public Dictionary<string, int> TransientByUri = new Dictionary<string, int>();
    public Dictionary<string, int> InvalidByUri = new Dictionary<string, int>();
    public Dictionary<string, int> StatusByUri = new Dictionary<string, int>();
    public HashSet<string> FaultUris = new HashSet<string>();

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        string uri = request.RequestUri.AbsoluteUri;
        lock (Requested)
        {
            Requested.Add(uri);
            AttemptsByUri[uri] = AttemptsByUri.ContainsKey(uri) ? AttemptsByUri[uri] + 1 : 1;
        }
        if (FaultUris.Contains(uri))
        {
            var failed = new TaskCompletionSource<HttpResponseMessage>();
            failed.SetException(new HttpRequestException("stub transport failure"));
            return failed.Task;
        }
        int remaining;
        if (TransientByUri.TryGetValue(uri, out remaining) && remaining > 0)
        {
            TransientByUri[uri] = remaining - 1;
            return Task.FromResult(new HttpResponseMessage((HttpStatusCode)503) { Content = new StringContent("{}") });
        }
        int status;
        if (!StatusByUri.TryGetValue(uri, out status))
        {
            status = 200;
        }
        var response = new HttpResponseMessage((HttpStatusCode)status);
        if (InvalidByUri.TryGetValue(uri, out remaining) && remaining > 0)
        {
            InvalidByUri[uri] = remaining - 1;
            response.Content = new StringContent("{\"temporary\":true}");
        }
        else
        {
            response.Content = new StringContent("{\"uri\":\"" + uri + "\",\"valid\":true}");
        }
        return Task.FromResult(response);
    }
}
'@
    }

    function Use-CatalogStubHandler {
        param([scriptblock] $Body)
        $handler = [AvmCatalogStubHandler]::new()
        $client = [System.Net.Http.HttpClient]::new($handler, $true)
        $client.Timeout = [TimeSpan]::FromSeconds(100)
        Set-Variable -Name AvmCatalogClient -Scope Script -Value $client
        try {
            & $Body $handler
        }
        finally {
            Set-Variable -Name AvmCatalogClient -Scope Script -Value $null
            $client.Dispose()
        }
    }

    function Get-AvmCatalogGraphQlMockRepositoryData {
        param([Parameter(Mandatory)][string] $Body, [Parameter(Mandatory)][scriptblock] $ResolveRepository)

        $query = (ConvertFrom-Json -InputObject $Body -AsHashtable).query
        $data = @{}
        foreach ($match in [regex]::Matches($query, 'g(\d+): repository\(owner: "([^"]+)", name: "([^"]+)"\)')) {
            $alias = "g$($match.Groups[1].Value)"
            $repository = "$($match.Groups[2].Value)/$($match.Groups[3].Value)"
            $data[$alias] = & $ResolveRepository $repository
        }
        return $data
    }
}

AfterAll {
    $env:AVM_OFFLINE = $originalOffline
}

Describe 'Component: module catalog HTTP boundary' -Tag Component {
    BeforeEach {
        $env:AVM_OFFLINE = $null
    }

    It 'accepts an intentional module 404 only when the caller explicitly permits not-found' {
        { Assert-AvmCatalogResponseStatus -Uri ([uri]'https://mcr.microsoft.com/v2/bicep/avm/res/test/module/tags/list') -StatusCode 404 -AllowNotFound } |
            Should -Not -Throw
        { Assert-AvmCatalogResponseStatus -Uri ([uri]'https://mcr.microsoft.com/v2/bicep/avm/res/test/module/manifests/1.0.0') -StatusCode 404 } |
            Should -Throw '*HTTP 404*'
    }

    It 'fails on authentication, rate-limit and service errors even at a not-found boundary: <Status>' -TestCases @(
        @{ Status = 401 }, @{ Status = 403 }, @{ Status = 409 }, @{ Status = 429 }, @{ Status = 500 }, @{ Status = 503 }
    ) {
        param($Status)
        { Assert-AvmCatalogResponseStatus -Uri ([uri]'https://registry.terraform.io/v1/modules/Azure/test/azurerm') -StatusCode $Status -AllowNotFound } |
            Should -Throw "*HTTP $Status*"
    }

    It 'treats an empty Git repository as absence only for the Terraform commit endpoint' {
        $commits = [uri]'https://api.github.com/repos/Azure/terraform-azurerm-avm-res-test-module/commits/main'
        { Assert-AvmCatalogResponseStatus -Uri $commits -StatusCode 409 -AllowEmptyRepository } | Should -Not -Throw
        { Assert-AvmCatalogResponseStatus -Uri $commits -StatusCode 409 } | Should -Throw '*HTTP 409*'
        { Assert-AvmCatalogResponseStatus -Uri ([uri]'https://api.github.com/repos/Azure/bicep-registry-modules') -StatusCode 409 -AllowEmptyRepository } |
            Should -Throw '*HTTP 409*'
    }

    It 'retries transient failures rather than losing a whole collection run' {
        foreach ($status in @(408, 429, 500, 502, 503, 504)) {
            Test-AvmCatalogTransientStatus -StatusCode $status | Should -BeTrue
        }
        foreach ($status in @(200, 401, 403, 404, 409)) {
            Test-AvmCatalogTransientStatus -StatusCode $status | Should -BeFalse
        }
        Test-AvmCatalogTransientStatus -StatusCode 403 -ResponseHeader @{ 'x-ratelimit-remaining' = '0' } | Should -BeTrue
        Test-AvmCatalogTransientStatus -StatusCode 403 -ResponseHeader @{ 'x-ratelimit-remaining' = '48' } | Should -BeFalse
        (Get-AvmCatalogRetryDelay -Attempt 1).TotalSeconds | Should -BeLessThan (Get-AvmCatalogRetryDelay -Attempt 3).TotalSeconds
        (Get-AvmCatalogRetryDelay -Attempt 1 -ResponseHeader @{ 'retry-after' = '17' }).TotalSeconds | Should -Be 17
        (Get-AvmCatalogRetryDelay -Attempt 1 -ResponseHeader @{ 'retry-after' = '3600' }).TotalSeconds | Should -Be 60
    }

    It 'restricts transport hosts, credentials and redirects' {
        { Assert-AvmCatalogUri -Uri 'http://api.github.com/users/test' } | Should -Throw '*fixed public HTTPS*'
        { Assert-AvmCatalogUri -Uri 'https://example.invalid/metadata.json' } | Should -Throw '*fixed public HTTPS*'
        { Assert-AvmCatalogUri -Uri 'https://test:secret@api.github.com/users/test' } | Should -Throw '*fixed public HTTPS*'
        $token = ConvertTo-SecureString -String 'offline-test-token' -AsPlainText -Force
        { Assert-AvmCatalogUri -Uri 'https://api.github.com:8443/users/test' } | Should -Throw '*fixed public HTTPS*'
        (Get-AvmCatalogHttpClient).Timeout | Should -BeGreaterThan ([TimeSpan]::FromSeconds(30))
        $registry = New-AvmCatalogRequestMessage -Uri 'https://mcr.microsoft.com/v2/bicep/avm/res/test/module/tags/list' -GitHubToken $token
        try {
            $registry.Headers.Contains('Authorization') | Should -BeFalse
            $registry.Method | Should -Be ([System.Net.Http.HttpMethod]::Get)
        }
        finally {
            $registry.Dispose()
        }
        $github = New-AvmCatalogRequestMessage -Uri 'https://api.github.com/users/test' -GitHubToken $token
        try {
            $github.Headers.GetValues('Authorization') | Should -Be 'Bearer offline-test-token'
        }
        finally {
            $github.Dispose()
        }
    }

    It 'honors offline mode without making a request' {
        $env:AVM_OFFLINE = '1'
        { Assert-AvmCatalogUri -Uri 'https://api.github.com/users/test' } | Should -Throw '*AVM_OFFLINE=1*'
        { Invoke-AvmCatalogRequest -Uri 'https://api.github.com/users/test' } | Should -Throw '*AVM_OFFLINE=1*'
    }

    It 'issues and returns <Count> batched request(s) in the caller supplied order' -TestCases @(
        @{ Count = 1 }
        @{ Count = 2 }
        @{ Count = 25 }
    ) {
        param($Count)
        Use-CatalogStubHandler {
            param($handler)
            $uris = @(1..$Count | ForEach-Object { "https://mcr.microsoft.com/v2/bicep/avm/res/test/module$_/tags/list" })
            $requests = @($uris | ForEach-Object { New-AvmCatalogRequest -Uri $_ })
            $results = Invoke-AvmCatalogRequestSet -Requests $requests
            @($results) | Should -HaveCount $Count
            for ($index = 0; $index -lt $Count; $index++) {
                $results[$index].StatusCode | Should -Be 200
                ($results[$index].Content | ConvertFrom-Json).uri | Should -BeExactly $uris[$index]
            }
            @($handler.Requested) | Should -HaveCount $Count
        }
    }

    It 'returns an empty result set without touching the transport' {
        Use-CatalogStubHandler {
            param($handler)
            $results = Invoke-AvmCatalogRequestSet -Requests @()
            @($results) | Should -HaveCount 0
            @($handler.Requested) | Should -HaveCount 0
        }
    }

    It 'batches across hosts and preserves per-request not-found handling' {
        Use-CatalogStubHandler {
            param($handler)
            $missing = 'https://mcr.microsoft.com/v2/bicep/avm/res/test/absent/tags/list'
            $handler.StatusByUri[$missing] = 404
            $requests = @(
                New-AvmCatalogRequest -Uri 'https://api.github.com/users/owner-one'
                New-AvmCatalogRequest -Uri $missing -AllowNotFound
                New-AvmCatalogRequest -Uri 'https://registry.terraform.io/v1/modules/Azure/test/azurerm'
            )
            $results = Invoke-AvmCatalogRequestSet -Requests $requests
            @($results) | Should -HaveCount 3
            $results[0].StatusCode | Should -Be 200
            $results[1].StatusCode | Should -Be 404
            $results[2].StatusCode | Should -Be 200
        }
    }

    It 'retries a transient failure inside the batch and still returns every result' {
        Use-CatalogStubHandler {
            param($handler)
            $flaky = 'https://mcr.microsoft.com/v2/bicep/avm/res/test/flaky/tags/list'
            $handler.TransientByUri[$flaky] = 2
            $requests = @(
                New-AvmCatalogRequest -Uri 'https://mcr.microsoft.com/v2/bicep/avm/res/test/stable/tags/list'
                New-AvmCatalogRequest -Uri $flaky
            )
            $results = Invoke-AvmCatalogRequestSet -Requests $requests
            @($results) | Should -HaveCount 2
            $results[0].StatusCode | Should -Be 200
            $results[1].StatusCode | Should -Be 200
            $handler.AttemptsByUri[$flaky] | Should -Be 3
            $handler.AttemptsByUri['https://mcr.microsoft.com/v2/bicep/avm/res/test/stable/tags/list'] | Should -Be 1
        }
    }

    It 'retries and identifies an unexpected successful response contract' {
        Use-CatalogStubHandler {
            param($handler)
            $flaky = 'https://registry.terraform.io/v1/modules/Azure/test/azurerm'
            $handler.InvalidByUri[$flaky] = 1
            $requests = @(
                New-AvmCatalogRequest -Uri $flaky -ResponseValidator {
                    param($Response)
                    $document = Get-AvmCatalogResponseJson -Response $Response
                    if (-not $document.Contains('valid')) {
                        throw [System.IO.InvalidDataException]::new("Unexpected response contract for $flaky.")
                    }
                }
            )
            $result = Invoke-AvmCatalogRequestSet -Requests $requests
            $result.StatusCode | Should -Be 200
            ($result.Content | ConvertFrom-Json).valid | Should -BeTrue
            $handler.AttemptsByUri[$flaky] | Should -Be 2

            $handler.InvalidByUri[$flaky] = 2
            { Invoke-AvmCatalogRequestSet -Requests $requests -MaxAttempt 2 } |
                Should -Throw "*Unexpected response contract for $flaky.*"
        }
    }

    It 'surfaces a persistent transport fault rather than returning a partial batch' {
        Use-CatalogStubHandler {
            param($handler)
            $broken = 'https://mcr.microsoft.com/v2/bicep/avm/res/test/broken/tags/list'
            $null = $handler.FaultUris.Add($broken)
            $requests = @(
                New-AvmCatalogRequest -Uri 'https://mcr.microsoft.com/v2/bicep/avm/res/test/stable/tags/list'
                New-AvmCatalogRequest -Uri $broken
            )
            { Invoke-AvmCatalogRequestSet -Requests $requests -MaxAttempt 2 } | Should -Throw '*stub transport failure*'
        }
    }

    It 'routes a single request through the batch path and returns its response' {
        Use-CatalogStubHandler {
            param($handler)
            $result = Invoke-AvmCatalogRequest -Uri 'https://api.github.com/users/owner-one'
            $result.StatusCode | Should -Be 200
            ($result.Content | ConvertFrom-Json).uri | Should -BeExactly 'https://api.github.com/users/owner-one'
        }
    }
}

Describe 'Component: module catalog registry collection' -Tag Component {
    BeforeEach {
        Mock Invoke-AvmCatalogRequestSet { throw [System.InvalidOperationException]::new("Unexpected offline request: $($Requests[0].Uri)") }
    }

    It 'preserves the UTC month after PowerShell decodes a registry timestamp as DateTime' {
        $response = [pscustomobject]@{ StatusCode = 200; Content = '{"published_at":"2024-07-01T00:30:00Z"}' }
        $data = Get-AvmCatalogResponseJson -Response $response
        $date = Get-AvmCatalogPublicationDate -Value $data.published_at -Identity 'test-release'
        $date.ToString('yyyy-MM') | Should -BeExactly '2024-07'
        $date.Offset | Should -Be ([TimeSpan]::Zero)
    }

    It 'requires an explicit time zone rather than treating an ambiguous date as local time' {
        { Get-AvmCatalogPublicationDate -Value '2024-07-01T00:30:00' -Identity 'test-release' } | Should -Throw '*publication timestamp*'
        { Get-AvmCatalogPublicationDate -Value ([datetime]::new(2024, 7, 1)) -Identity 'test-release' } | Should -Throw '*publication timestamp*'
        (Get-AvmCatalogPublicationDate -Value '2024-07-01T00:30:00+01:00' -Identity 'test-release').ToString('yyyy-MM') | Should -BeExactly '2024-06'
    }

    It 'uses published MCR versions and actual minimum publication dates without a MAR approval mirror' {
        $identity = New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/module'
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                $data = if ([string]$request.Uri -like '*/tags/list') {
                    @{ name = 'bicep/avm/res/test/module'; tags = @('1.9.0', '1.10.0') }
                }
                else {
                    $date = if ([string]$request.Uri -like '*/1.9.0') { '2024-03-10T00:00:00Z' } else { '2024-02-10T00:00:00Z' }
                    @{ schemaVersion = 2; mediaType = 'application/vnd.oci.image.manifest.v1+json'; annotations = @{ 'org.opencontainers.image.created' = $date } }
                }
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value $data }
            }
        }
        $record = Get-AvmCatalogBicepRegistry -Identity $identity
        $record.status | Should -BeExactly 'available'
        $record.currentVersion | Should -BeExactly '1.10.0'
        $record.firstPublishedIn | Should -BeExactly '2024-02'
        @($record.Keys) | Should -Be @('status', 'currentVersion', 'firstPublishedIn', 'downloads')
        $record.downloads | Should -BeNullOrEmpty
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 1 -ParameterFilter {
            @($Requests | Where-Object { $_.Accept -eq 'application/vnd.oci.image.manifest.v1+json' }).Count -eq 2
        }
    }

    It 'collects every module in a single batched pass rather than one request at a time' {
        $identities = @(
            (New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/first'),
            (New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/second')
        )
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                $path = ([string]$request.Uri) -replace '^https://mcr\.microsoft\.com/v2/bicep/(.+?)/(tags|manifests)/.*$', '$1'
                $data = if ([string]$request.Uri -like '*/tags/list') {
                    @{ name = "bicep/$path"; tags = @('1.0.0') }
                }
                else {
                    @{ schemaVersion = 2; mediaType = 'application/vnd.oci.image.manifest.v1+json'; annotations = @{ 'org.opencontainers.image.created' = '2024-05-01T00:00:00Z' } }
                }
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value $data }
            }
        }
        $records = Get-AvmCatalogBicepRegistrySet -Identities $identities
        $records.Count | Should -Be 2
        foreach ($identity in $identities) {
            $records[$identity.Key].currentVersion | Should -BeExactly '1.0.0'
            $records[$identity.Key].firstPublishedIn | Should -BeExactly '2024-05'
        }
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 2 -Exactly
    }

    It 'treats a Bicep registry 404 as unpublished without MAR approval evidence' {
        $identity = New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/module'
        Mock Invoke-AvmCatalogRequestSet { foreach ($request in $Requests) { [pscustomobject]@{ StatusCode = 404; Content = '{}' } } }
        $record = Get-AvmCatalogBicepRegistry -Identity $identity
        $record.status | Should -BeExactly 'not-published'
        $record.currentVersion | Should -BeNullOrEmpty
        $record.Contains('marRegistered') | Should -BeFalse
    }

    It 'treats a Bicep registry with no published versions as unpublished' {
        $identity = New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/module'
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                [pscustomobject]@{ StatusCode = 200; Content = '{"name":"bicep/avm/res/test/module","tags":[]}' }
            }
        }
        $record = Get-AvmCatalogBicepRegistry -Identity $identity
        $record.status | Should -BeExactly 'not-published'
        $record.currentVersion | Should -BeNullOrEmpty
        $record.firstPublishedIn | Should -BeNullOrEmpty
        $record.Contains('marRegistered') | Should -BeFalse
    }

    It 'rejects unsupported publication timestamp data rather than guessing first-published month' {
        $identity = New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/module'
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                $body = if ([string]$request.Uri -like '*/tags/list') {
                    '{"name":"bicep/avm/res/test/module","tags":["1.0.0"]}'
                }
                else {
                    '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","annotations":{}}'
                }
                [pscustomobject]@{ StatusCode = 200; Content = $body }
            }
        }
        { Get-AvmCatalogBicepRegistry -Identity $identity } | Should -Throw '*lacks a supported creation timestamp*'
    }

    It 'derives Terraform child availability and dates from releases containing that submodule, without attributing root downloads' {
        $identity = New-AvmCatalogIdentity -Ecosystem terraform -Repository 'Azure/terraform-azure-avm-res-test-module' -ModulePath '.'
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                $version = if ([string]$request.Uri -like '*/1.9.0') { '1.9.0' } else { '1.10.0' }
                $data = @{
                    namespace = 'Azure'; name = 'avm-res-test-module'; provider = 'azure'
                    version = $version; versions = @('1.9.0', '1.10.0'); downloads = 678
                    published_at = if ($version -eq '1.9.0') { '2024-03-01T00:00:00Z' } else { '2024-02-01T00:00:00Z' }
                    submodules = @(if ($version -eq '1.9.0') { @{ path = 'modules/old_child' } } else { @{ path = 'modules/new_child' } })
                }
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value $data }
            }
        }
        $family = Get-AvmCatalogTerraformRegistry -Identity $identity
        $family.Root.currentVersion | Should -BeExactly '1.10.0'
        $family.Root.firstPublishedIn | Should -BeExactly '2024-02'
        $family.Root.downloads | Should -Be 678
        $family.Children['modules/old_child'].firstPublishedIn | Should -BeExactly '2024-03'
        $family.Children['modules/old_child'].currentVersion | Should -BeExactly '1.9.0'
        $family.Children['modules/new_child'].downloads | Should -BeNullOrEmpty
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 2 -Exactly
    }

    It 'validates Terraform Registry responses inside the batched callback closure' {
        $identities = @(
            (New-AvmCatalogIdentity -Ecosystem terraform -Repository 'Azure/terraform-azurerm-avm-res-test-first' -ModulePath '.'),
            (New-AvmCatalogIdentity -Ecosystem terraform -Repository 'Azure/terraform-azapi-avm-res-test-second' -ModulePath '.')
        )
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                if ($Activity -ne 'Terraform registry modules') {
                    continue
                }
                $segments = ([uri]$request.Uri).AbsolutePath.Trim('/').Split('/')
                $response = [pscustomobject]@{
                    StatusCode = 200
                    Content = ConvertTo-AvmCatalogJson -Value @{
                        namespace = 'Azure'
                        name = $segments[3]
                        provider = $segments[4]
                        version = '1.0.0'
                        versions = @('1.0.0')
                        published_at = '2024-01-01T00:00:00Z'
                        submodules = @()
                    }
                }
                & $request.ResponseValidator $response
                $response
            }
        }

        $results = Get-AvmCatalogTerraformRegistrySet -Identities $identities

        foreach ($identity in $identities) {
            $results[$identity.Repository].Root.currentVersion | Should -BeExactly '1.0.0'
        }
    }

    It 'represents a Terraform Registry module 404 explicitly as not-published' {
        $identity = New-AvmCatalogIdentity -Ecosystem terraform -Repository 'Azure/terraform-azapi-avm-utl-test-module' -ModulePath '.'
        Mock Invoke-AvmCatalogRequestSet { foreach ($request in $Requests) { [pscustomobject]@{ StatusCode = 404; Content = '{}' } } }
        (Get-AvmCatalogTerraformRegistry -Identity $identity).Root.status | Should -BeExactly 'not-published'
    }

    It 'verifies one exact Terraform Registry version through the catalog client' {
        $identity = New-AvmCatalogIdentity -Ecosystem terraform `
            -Repository 'Azure/terraform-azurerm-avm-res-test-module' -ModulePath '.'
        Mock Invoke-AvmCatalogRequestSet {
            $Requests | ForEach-Object {
                [pscustomobject]@{
                    StatusCode = 200
                    Content = (@{
                            version = '1.2.3'
                            submodules = @()
                            published_at = '2024-03-01T00:00:00Z'
                        } | ConvertTo-Json -Compress)
                }
            }
        }

        $release = Get-AvmCatalogTerraformRegistryVersion -Identity $identity -Version '1.2.3'

        $release.version | Should -BeExactly '1.2.3'
        Should -Invoke Invoke-AvmCatalogRequestSet -Exactly 1 -ParameterFilter {
            $Activity -eq 'Terraform registry version 1.2.3' -and
            [string]$Requests[0].Uri -like '*/avm-res-test-module/azurerm/1.2.3'
        }
    }

    It 'returns null when an exact Terraform Registry version is not published' {
        $identity = New-AvmCatalogIdentity -Ecosystem terraform `
            -Repository 'Azure/terraform-azurerm-avm-res-test-module' -ModulePath '.'
        Mock Invoke-AvmCatalogRequestSet {
            [pscustomobject]@{ StatusCode = 404; Content = '{}' }
        }

        Get-AvmCatalogTerraformRegistryVersion -Identity $identity -Version '1.2.3' |
            Should -BeNullOrEmpty
    }

    It 'caches every migrated user and team across modules with nullable display data' {
        $owners = @('owner-one', '@Azure/avm-core-modules', '@Azure/second-team')
        $inventory = [pscustomobject]@{
            Items = @(
                [pscustomobject]@{ Identity = New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/module'; Record = @{ metadataSource = 'metadata'; owners = $owners } },
                [pscustomobject]@{ Identity = New-AvmCatalogIdentity -Ecosystem bicep -Repository 'Azure/bicep-registry-modules' -ModulePath 'avm/res/test/other'; Record = @{ metadataSource = 'metadata'; owners = $owners } }
            )
        }
        Mock Get-AvmCatalogBicepRegistrySet { @{} }
        Mock Invoke-AvmCatalogRequestSet {
            $data = @{}
            foreach ($request in $Requests) {
                $query = (ConvertFrom-Json -InputObject $request.Body -AsHashtable).query
                foreach ($match in [regex]::Matches($query, 'g(\d+): user\(login: "([^"]+)"\)')) {
                    $data["g$($match.Groups[1].Value)"] = @{ login = 'owner-one'; name = $null; __typename = 'User' }
                }
                foreach ($match in [regex]::Matches($query, 'g(\d+): organization\(login: "Azure"\) \{ team\(slug: "([^"]+)"\)')) {
                    $description = if ($match.Groups[2].Value -eq 'avm-core-modules') { 'Maintains AVM core modules.' } else { $null }
                    $data["g$($match.Groups[1].Value)"] = @{
                        team = @{ slug = $match.Groups[2].Value; description = $description; organization = @{ login = 'Azure' } }
                    }
                }
            }
            [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{ data = $data } }
        }
        $enrichment = Get-AvmCatalogEnrichment -Inventory $inventory
        $enrichment.GitHub.users.Count | Should -Be 1
        $enrichment.GitHub.teams.Count | Should -Be 2
        $enrichment.GitHub.users['owner-one'].name | Should -BeNullOrEmpty
        $enrichment.GitHub.teams['@Azure/avm-core-modules'].description | Should -BeExactly 'Maintains AVM core modules.'
        $enrichment.GitHub.teams['@Azure/second-team'].description | Should -BeNullOrEmpty
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 1 -Exactly -ParameterFilter {
            if (@($Requests).Count -ne 1 -or $Requests[0].Method -ne 'POST' -or [string]$Requests[0].Uri -ne 'https://api.github.com/graphql' -or -not $Requests[0].Body) {
                return $false
            }
            $query = (ConvertFrom-Json -InputObject $Requests[0].Body -AsHashtable).query
            $query -match 'user\(login: "owner-one"\)' -and
            $query -match 'team\(slug: "avm-core-modules"\) \{ slug description organization' -and
            @([regex]::Matches($query, 'organization\(login: "Azure"\) \{ team\(slug: "[^"]+"\)')).Count -eq 2
        }
    }

    It 'rejects truncated GitHub discovery instead of publishing a partial fleet' {
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                [pscustomobject]@{ StatusCode = 200; Content = '{"incomplete_results":true,"total_count":2,"items":[]}' }
            }
        }
        { Get-AvmCatalogTerraformRepositories -LegacyPath $TestDrive } | Should -Throw '*GitHub search is incomplete*'
    }

    It 'returns a flat ordered array of repository names' {
        $values = @(Get-AvmCatalogOrdinal -Values @('Azure/terraform-azurerm-avm-res-b', 'Azure/terraform-azurerm-avm-res-a'))
        $values | Should -HaveCount 2
        $values[0] | Should -BeExactly 'Azure/terraform-azurerm-avm-res-a'
        $values[1] | Should -BeExactly 'Azure/terraform-azurerm-avm-res-b'
    }
}

Describe 'Component: Terraform catalog snapshot sources' -Tag Component {
    BeforeAll {
        Import-Module (Join-Path $repoRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -Force
    }

    It 'collects the <Scenario> main snapshot without a Tools mapping' -ForEach @(
        @{ Scenario = 'empty'; Migrated = $false }
        @{ Scenario = 'edge-site'; Migrated = $true }
    ) {
        $root = Join-Path $TestDrive $Scenario
        $destination = Join-Path $TestDrive "$Scenario-snapshot"
        $null = New-Item -ItemType Directory -Path $root
        $edge = 'Azure/terraform-azurerm-avm-res-edge-site'
        if ($Migrated) {
            $moduleRoot = Join-Path $root 'tf' 'res' 'edge' 'site'
            $null = New-Item -ItemType Directory -Path (Join-Path $moduleRoot 'modules' 'child') -Force
            Set-Content -LiteralPath (Join-Path $moduleRoot 'main.tf') -Value 'terraform {}'
            Set-Content -LiteralPath (Join-Path $moduleRoot 'modules' 'child' 'main.tf') -Value 'terraform {}'
            @{
                '$schema'         = 'https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json'
                moduleDisplayName = 'Edge site'
                moduleDescription = 'An edge site.'
                canonicalType     = 'Microsoft.Edge/site'
                owners            = @()
                telemetryIdPrefix = '46d3xtrf.res.a1b2c3d'
                moduleId          = 'avm-res-edge-site'
                repository        = $edge
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $moduleRoot 'metadata.json')
        }
        Mock Get-AvmCatalogTerraformRepositories {
            'Azure/terraform-azurerm-avm-res-edge-site'
            'Azure/terraform-azurerm-avm-ptn-example-repo'
        }
        Mock Save-AvmCatalogTerraformSourceSet {
            foreach ($entry in $Target) {
                [ordered]@{ repository = $entry.Repository; commit = 'a' * 40; status = 'collected' }
            }
        }
        Mock Get-AvmCatalogTerraformRepositoryRevisions {
            foreach ($repository in $Repository) {
                [ordered]@{
                    repository = $repository
                    commit = 'c' * 40
                    status = 'collected'
                    archived = $false
                }
            }
        }
        Mock Invoke-AvmCatalogProcess { [pscustomobject]@{ StdOut = 'b' * 40 } }

        $revisions = @(Save-AvmCatalogTerraformSnapshotSources -MonorepoRoot $root `
                -Destination $destination -LegacyPath $TestDrive -Configuration @{} `
                -GitHubToken (ConvertTo-SecureString 'fixture' -AsPlainText) -Git 'git')

        $expectedCount = if ($Migrated) { 3 } else { 2 }
        $revisions | Should -HaveCount $expectedCount
        $revisions.repository | Should -Contain 'Azure/terraform-azurerm-avm-ptn-example-repo'
        if ($Migrated) {
            Should -Invoke Get-AvmCatalogTerraformRepositoryRevisions -Times 1 -Exactly -ParameterFilter {
                @($Repository).Count -eq 1 -and $Repository[0] -ceq $edge
            }
            $revisions.repository | Should -Contain $edge
            @($revisions | Where-Object repository -CEQ $edge).archived | Should -BeFalse
            @($revisions | Where-Object repository -CEQ 'Azure/avm').commit | Should -BeExactly ('b' * 40)
            $projected = Join-Path $destination 'terraform-azurerm-avm-res-edge-site'
            Get-Content -LiteralPath (Join-Path $projected 'metadata.json') -Raw |
                Should -BeExactly (Get-Content -LiteralPath (Join-Path $moduleRoot 'metadata.json') -Raw)
            Join-Path $projected '.avm-source-present' | Should -Exist
            Get-Content -LiteralPath (Join-Path $projected '.avm-monorepo-path') -Raw |
                Should -BeExactly "tf/res/edge/site`n"
            Join-Path $projected 'modules' 'child' '.avm-source-present' | Should -Exist
            Get-Content -LiteralPath (Join-Path $projected 'modules' 'child' '.avm-monorepo-path') -Raw |
                Should -BeExactly "tf/res/edge/site/modules/child`n"
        }
        else {
            Should -Invoke Get-AvmCatalogTerraformRepositoryRevisions -Times 0 -Exactly
            $revisions.repository | Should -Contain $edge
            $revisions.repository | Should -Not -Contain 'Azure/avm'
            $destination | Should -Not -Exist
            Should -Invoke Invoke-AvmCatalogProcess -Exactly 0
        }
    }
}

Describe 'Component: migrated repository archive-state revisions' -Tag Component {
    BeforeEach {
        $script:repos = @('Azure/terraform-azurerm-avm-res-first', 'Azure/terraform-azurerm-avm-res-second')
        $script:commit = 'a' * 40
    }

    It 'collects active, archived and empty repository archive states without source downloads' {
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                if ([string]$request.Uri -ne 'https://api.github.com/graphql') {
                    throw [System.InvalidOperationException]::new("Unexpected request: $([string]$request.Uri)")
                }
                [pscustomobject]@{
                    StatusCode = 200
                    Content = ConvertTo-AvmCatalogJson -Value @{
                        data = Get-AvmCatalogGraphQlMockRepositoryData -Body $request.Body -ResolveRepository {
                            param($repository)
                            switch ($repository) {
                                'Azure/terraform-azurerm-avm-res-first' {
                                    @{
                                        nameWithOwner = $repository; isPrivate = $false; isArchived = $false
                                        defaultBranchRef = @{ target = @{ oid = $script:commit } }
                                    }
                                    break
                                }
                                'Azure/terraform-azurerm-avm-res-second' {
                                    @{
                                        nameWithOwner = $repository; isPrivate = $false; isArchived = $true
                                        defaultBranchRef = $null
                                    }
                                    break
                                }
                                default { $null }
                            }
                        }
                    }
                }
            }
        }

        $result = Get-AvmCatalogTerraformRepositoryRevisions -Repository $script:repos -GitHubToken (ConvertTo-SecureString 'fixture' -AsPlainText)
        $result | Should -HaveCount 2
        $result[0].repository | Should -BeExactly $script:repos[0]
        $result[0].status | Should -BeExactly 'collected'
        $result[0].commit | Should -BeExactly $script:commit
        $result[0].archived | Should -BeFalse
        $result[0].provenance | Should -BeExactly 'archive-only'
        $result[1].repository | Should -BeExactly $script:repos[1]
        $result[1].status | Should -BeExactly 'empty'
        $result[1].commit | Should -BeNullOrEmpty
        $result[1].archived | Should -BeTrue
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 1 -Exactly -ParameterFilter {
            @($Requests).Count -eq 1 -and [string]$Requests[0].Uri -eq 'https://api.github.com/graphql'
        }
    }

    It 'fails fast when migrated metadata points to an unavailable standalone publishing repository' {
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{ data = @{ g0 = $null } } }
            }
        }
        { Get-AvmCatalogTerraformRepositoryRevisions -Repository @('Azure/terraform-azurerm-avm-res-missing') `
                -GitHubToken (ConvertTo-SecureString 'fixture' -AsPlainText) } |
            Should -Throw '*declares migrated Terraform repository*'
    }

    It 'rejects private, renamed, invalid archive and invalid commit metadata: <Case>' -TestCases @(
        @{
            Case = 'private repository'
            Entry = @{ nameWithOwner = 'Azure/terraform-azurerm-avm-res-first'; isPrivate = $true; isArchived = $false; defaultBranchRef = @{ target = @{ oid = 'a' * 40 } } }
            Message = '*public, unrenamed repository*'
        }
        @{
            Case = 'renamed repository'
            Entry = @{ nameWithOwner = 'Azure/terraform-azurerm-avm-res-renamed'; isPrivate = $false; isArchived = $false; defaultBranchRef = @{ target = @{ oid = 'a' * 40 } } }
            Message = '*public, unrenamed repository*'
        }
        @{
            Case = 'invalid archive flag'
            Entry = @{ nameWithOwner = 'Azure/terraform-azurerm-avm-res-first'; isPrivate = $false; isArchived = 'false'; defaultBranchRef = @{ target = @{ oid = 'a' * 40 } } }
            Message = '*valid archived flag*'
        }
        @{
            Case = 'invalid commit'
            Entry = @{ nameWithOwner = 'Azure/terraform-azurerm-avm-res-first'; isPrivate = $false; isArchived = $false; defaultBranchRef = @{ target = @{ oid = 'not-a-sha' } } }
            Message = '*immutable source commit*'
        }
    ) {
        param($Entry, $Message)
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{ data = @{ g0 = [pscustomobject]$Entry } } }
            }
        }
        { Get-AvmCatalogTerraformRepositoryRevisions -Repository @('Azure/terraform-azurerm-avm-res-first') `
                -GitHubToken (ConvertTo-SecureString 'fixture' -AsPlainText) } |
            Should -Throw $Message
    }

    It 'returns no revisions and does not call GitHub when the input repository list is empty' {
        Mock Invoke-AvmCatalogRequestSet { throw 'should-not-call' }
        $result = Get-AvmCatalogTerraformRepositoryRevisions -Repository @() -GitHubToken (ConvertTo-SecureString 'fixture' -AsPlainText)
        @($result).Count | Should -Be 0
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 0 -Exactly
    }
}

Describe 'Component: migrated archive-state offline bundle validation' -Tag Component {
    It 'accepts migrated archive-state revisions in bundle generation for archived=<Archived>' -TestCases @(
        @{ Archived = $false }
        @{ Archived = $true }
    ) {
        param($Archived)
        $repository = 'Azure/terraform-azurerm-avm-res-edge-site'
        $key = 'terraform|azure/terraform-azurerm-avm-res-edge-site|.'
        $configuration = Read-AvmCatalogConfiguration
        $fixture = New-CatalogFixture -AdoptAll
        $row = [ordered]@{}
        foreach ($entry in $fixture.Original['TerraformResourceModules.csv'].GetEnumerator()) {
            $row[$entry.Key] = $entry.Value
        }
        $row['ProviderNamespace'] = 'Microsoft.Edge'
        $row['ResourceType'] = 'sites'
        $row['ModuleDisplayName'] = 'Edge site'
        $row['ModuleName'] = 'avm-res-edge-site'
        $row['ParentModule'] = 'n/a'
        $row['ModuleStatus'] = 'Available'
        $row['RepoURL'] = 'https://github.com/Azure/terraform-azurerm-avm-res-edge-site'
        $row['PublicRegistryReference'] = 'https://registry.terraform.io/modules/Azure/avm-res-edge-site/azurerm'
        $row['PrimaryModuleOwnerGHHandle'] = 'owner-one'
        $row['PrimaryModuleOwnerDisplayName'] = 'Profile One'
        $row['SecondaryModuleOwnerGHHandle'] = 'owner-two'
        $row['SecondaryModuleOwnerDisplayName'] = 'Profile Two'
        $row['Description'] = 'Edge site module'
        $row['Comments'] = ''
        $row['FirstPublishedIn'] = '2024-02'
        $record = [ordered]@{
            ecosystem = 'terraform'
            moduleType = 'resource'
            moduleStatus = $null
            moduleName = 'avm-res-edge-site'
            modulePath = '.'
            repository = $repository
            repoURL = 'https://github.com/Azure/terraform-azurerm-avm-res-edge-site'
            parentModule = $null
            familyModule = '.'
            provider = 'azurerm'
            canonicalType = 'Microsoft.Edge/sites'
            providerNamespace = 'Microsoft.Edge'
            resourceType = 'sites'
            metadataSource = 'metadata'
            moduleDisplayName = 'Edge site'
            moduleDescription = 'Edge site module'
            alternativeNames = @()
            comments = ''
            owners = @('owner-one', 'owner-two')
            telemetryIdPrefix = '46d3xtrf.res.a1b2c3d'
            alternativeTelemetryIdPrefixes = @()
            publicRegistryReference = 'https://registry.terraform.io/modules/Azure/avm-res-edge-site/azurerm'
            registry = $null
        }
        $tables = [ordered]@{}
        foreach ($output in $configuration.outputs | Where-Object { $_.kind -ceq 'csv' }) {
            $file = [string]$output.sourceFile
            $sourceRows = if ($file -ceq 'TerraformResourceModules.csv') { @($row) } else { @($fixture.Original[$file]) }
            $rows = [System.Collections.Generic.List[object]]::new()
            foreach ($sourceRow in $sourceRows) {
                $rows.Add($sourceRow)
            }
            $tables[$file] = [pscustomobject]@{
                Headers = [string[]]$fixture.Headers[$file]
                Rows = $rows
                OriginalRowCount = $sourceRows.Count
                SourceRows = Get-AvmCatalogCsvRowSnapshot -Rows $sourceRows
            }
        }
        $inventory = [pscustomobject]@{
            Configuration = $configuration
            Items = @(
                [pscustomobject]@{
                    Identity = [pscustomobject]@{
                        Key = $key; Ecosystem = 'terraform'; Repository = $repository; ModulePath = '.'
                        SourcePending = $false; ParentModule = $null; Deprecated = $false; ModuleType = 'resource'
                    }
                    Row = $row
                    File = 'TerraformResourceModules.csv'
                    Record = $record
                }
            )
            Tables = $tables
            RowRemovalReasons = [ordered]@{}
            RowRenames = @()
            Report = [ordered]@{
                schemaVersion = 1
                missingMetadata = @()
                unresolvedLegacy = @()
                parity = [ordered]@{ bicepOnly = @(); terraformOnly = @() }
            }
        }
        $registry = [ordered]@{
            $key = [ordered]@{ status = 'available'; currentVersion = '1.2.3'; firstPublishedIn = '2024-02'; downloads = 123 }
        }
        $github = [ordered]@{
            users = @{
                'owner-one' = @{ login = 'owner-one'; name = 'Profile One'; type = 'User' }
                'owner-two' = @{ login = 'owner-two'; name = 'Profile Two'; type = 'User' }
                'owner-three' = @{ login = 'owner-three'; name = $null; type = 'User' }
            }
            teams = @{
                '@Azure/avm-core-modules' = @{ slug = 'avm-core-modules'; organization = 'Azure'; description = 'Maintains AVM core modules.' }
                '@Azure/second-team' = @{ slug = 'second-team'; organization = 'Azure'; description = $null }
            }
        }
        $revisions = @(
            foreach ($terraformRepository in @($inventory.Items | Where-Object { $_.Identity.Ecosystem -eq 'terraform' } |
                    ForEach-Object { $_.Identity.Repository } | Sort-Object -Unique)) {
                [ordered]@{
                    repository = $terraformRepository
                    commit = 'a' * 40
                    status = 'collected'
                    archived = if ($terraformRepository -ceq $repository) { $Archived } else { $false }
                    provenance = if ($terraformRepository -ceq $repository) { 'archive-only' } else { 'source-snapshot' }
                }
            }
            [ordered]@{ repository = 'Azure/avm'; commit = 'b' * 40; status = 'collected'; provenance = 'monorepo-source' }
        )
        (Get-AvmCatalogArchivedRepositories -RepositoryRevisions $revisions)[$repository] | Should -Be $Archived
        { New-AvmCatalogBundle -Inventory $inventory -Registry $registry -GitHub $github -RepositoryRevisions $revisions } |
            Should -Not -Throw
    }
}

Describe 'Component: module catalog immutable source snapshots' -Tag Component {
    BeforeEach {
        $script:sourceRepository = 'Azure/terraform-azurerm-avm-res-test-module'
        $script:sourceCommit = 'a' * 40
        $script:sourceArchived = $false
        $script:sourceBytes = @{
            'main.tf' = [System.Text.Encoding]::UTF8.GetBytes("terraform {}`n")
            'metadata.json' = [byte[]]@(239, 187, 191, 123, 125)
        }
        $script:sourceEntries = @()
        foreach ($path in $script:sourceBytes.Keys) {
            $bytes = $script:sourceBytes[$path]
            $prefix = [System.Text.Encoding]::UTF8.GetBytes("blob $($bytes.Length)`0")
            $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA1]::HashData([byte[]]($prefix + $bytes))).ToLowerInvariant()
            $script:sourceEntries += @{ path = $path; type = 'blob'; mode = '100644'; size = $bytes.Length; sha = $hash }
        }
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                $url = [string]$request.Uri
                if ($url -like 'https://raw.githubusercontent.com/*') {
                    $fileName = $url.Substring($url.LastIndexOf('/') + 1)
                    [pscustomobject]@{
                        StatusCode = 200; Bytes = $script:sourceBytes[$fileName]
                        Content = [System.Text.Encoding]::UTF8.GetString($script:sourceBytes[$fileName])
                    }
                    continue
                }
                if ($url -eq 'https://api.github.com/graphql') {
                    [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{
                            data = Get-AvmCatalogGraphQlMockRepositoryData -Body $request.Body -ResolveRepository {
                                param($repository)
                                if ($repository -ne $script:sourceRepository) { return $null }
                                @{
                                    nameWithOwner = $repository; isPrivate = $false; isArchived = $script:sourceArchived
                                    defaultBranchRef = @{ target = @{ oid = $script:sourceCommit; tree = @{ oid = 'b' * 40 } } }
                                }
                            }
                        }
                    }
                    continue
                }
                $body = if ($url -like '*/git/trees/*') {
                    @{ truncated = $false; tree = $script:sourceEntries }
                }
                else {
                    throw [System.InvalidOperationException]::new("Unexpected offline source request: $url")
                }
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value $body }
            }
        }
    }

    It 'downloads only commit-pinned metadata, verifies its Git hash and records source presence without downloading source' {
        $root = Join-Path $TestDrive 'source-copy'
        $result = Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false
        $result.commit | Should -BeExactly $script:sourceCommit
        $result.archived | Should -BeFalse
        [System.IO.File]::ReadAllBytes((Join-Path $root 'metadata.json')) | Should -Be $script:sourceBytes['metadata.json']
        (Join-Path $root '.avm-source-present') | Should -Exist
        (Join-Path $root 'main.tf') | Should -Not -Exist
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 1 -ParameterFilter {
            @($Requests | Where-Object { [string]$_.Uri -like "https://raw.githubusercontent.com/*/$script:sourceCommit/metadata.json" }).Count -eq 1
        }
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 0 -Exactly -ParameterFilter {
            @($Requests | Where-Object { [string]$_.Uri -match '\.tf(\.json)?$' }).Count -gt 0
        }
    }

    It 'discovers source-only roots and children from trees without fetching empty, nonempty or oversized source blobs: <Size>' -TestCases @(
        @{ Size = 0 }
        @{ Size = 100 }
        @{ Size = 6MB }
    ) {
        param($Size)
        $script:sourceEntries = @(
            @{ path = 'locals.tf'; type = 'blob'; mode = '100644'; size = $Size; sha = 'c' * 40 }
            @{ path = 'modules/child/main.tf.json'; type = 'blob'; mode = '100644'; size = $Size; sha = 'd' * 40 }
        )
        $terraform = Join-Path $TestDrive 'terraform'
        $bicep = Join-Path $TestDrive 'bicep'
        $null = [System.IO.Directory]::CreateDirectory($bicep)
        $root = Join-Path $terraform $script:sourceRepository.Substring('Azure/'.Length)
        $null = Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false
        $sources = Get-AvmCatalogSources -BicepRoot $bicep -TerraformRoot $terraform
        $sources | Should -HaveCount 2
        @($sources | Where-Object SourcePending) | Should -HaveCount 0
        $sources.ModulePath | Should -Contain '.'
        $sources.ModulePath | Should -Contain 'modules/child'
        @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object Name -ne '.avm-source-present') | Should -HaveCount 0
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 0 -Exactly -ParameterFilter {
            @($Requests | Where-Object { [string]$_.Uri -like 'https://raw.githubusercontent.com/*' }).Count -gt 0
        }
    }

    It 'retains metadata-only modules as source-pending without creating a source marker' {
        $script:sourceEntries = @($script:sourceEntries | Where-Object path -eq 'metadata.json')
        $root = Join-Path $TestDrive 'metadata-only'
        $null = Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false
        (Join-Path $root 'metadata.json') | Should -Exist
        (Join-Path $root '.avm-source-present') | Should -Not -Exist
    }

    It 'records an archived repository without skipping its source' {
        $script:sourceArchived = $true
        $root = Join-Path $TestDrive 'archived-source-copy'
        $result = Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false
        $result.archived | Should -BeTrue
        $result.status | Should -Be 'collected'
        (Join-Path $root '.avm-source-present') | Should -Exist
    }

    It 'rejects unknown archive state instead of defaulting it to active: <Value>' -TestCases @(
        @{ Value = $null }
        @{ Value = 'false' }
        @{ Value = 0 }
    ) {
        param($Value)
        $script:sourceArchived = $Value
        $root = Join-Path $TestDrive 'invalid-archive-state'
        { Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false } |
            Should -Throw '*valid archived flag*'
        Test-Path $root | Should -BeFalse
    }

    It 'does not infer archive state for an unavailable repository' {
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) { [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{ data = @{ g0 = $null } } } }
        }
        $result = Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $TestDrive -Confirm:$false
        $result.status | Should -Be 'not-found'
        $result.archived | Should -BeNullOrEmpty
    }

    It 'rejects linked source files rather than following or executing them' {
        foreach ($entry in $script:sourceEntries) {
            $entry.mode = '120000'
        }
        $root = Join-Path $TestDrive 'rejected-link'
        { Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false } | Should -Throw '*Unsupported source entry*'
        Test-Path -LiteralPath $root | Should -BeFalse
    }

    It 'rejects a mismatched blob hash' {
        foreach ($entry in $script:sourceEntries) {
            $entry.sha = 'c' * 40
        }
        $root = Join-Path $TestDrive 'rejected-hash'
        { Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false } | Should -Throw '*Git blob verification failed*'
        Test-Path -LiteralPath $root | Should -BeFalse
    }

    It 'reports a confirmed empty repository without inventing a default commit' {
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{
                        data = @{ g0 = @{ nameWithOwner = $script:sourceRepository; isPrivate = $false; isArchived = $true; defaultBranchRef = $null } }
                    }
                }
            }
        }
        $root = Join-Path $TestDrive 'empty-source'
        $result = Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $root -Confirm:$false
        $result.status | Should -BeExactly 'empty'
        $result.archived | Should -BeTrue
        Test-Path -LiteralPath $root | Should -BeFalse
    }

    It 'rejects an unresolved commit or tree for a repository that is not confirmed empty' {
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{
                        data = @{ g0 = @{ nameWithOwner = $script:sourceRepository; isPrivate = $false; isArchived = $false; defaultBranchRef = @{ target = @{ oid = 'not-a-sha' } } } }
                    }
                }
            }
        }
        { Save-AvmCatalogTerraformSource -Repository $script:sourceRepository -Destination $TestDrive -Confirm:$false } |
            Should -Throw '*Cannot resolve an immutable source commit*'
    }

    It 'collects every repository through shared batched phases' {
        $second = 'Azure/terraform-azurerm-avm-res-test-other'
        $target = @(
            @{ Repository = $script:sourceRepository; Destination = (Join-Path $TestDrive 'batch' 'first') },
            @{ Repository = $second; Destination = (Join-Path $TestDrive 'batch' 'second') }
        )
        Mock Invoke-AvmCatalogRequestSet {
            foreach ($request in $Requests) {
                $url = [string]$request.Uri
                if ($url -like 'https://raw.githubusercontent.com/*') {
                    $fileName = $url.Substring($url.LastIndexOf('/') + 1)
                    [pscustomobject]@{
                        StatusCode = 200; Bytes = $script:sourceBytes[$fileName]
                        Content = [System.Text.Encoding]::UTF8.GetString($script:sourceBytes[$fileName])
                    }
                    continue
                }
                if ($url -eq 'https://api.github.com/graphql') {
                    [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{
                            data = Get-AvmCatalogGraphQlMockRepositoryData -Body $request.Body -ResolveRepository {
                                param($repository)
                                @{
                                    nameWithOwner = $repository; isPrivate = $false; isArchived = $false
                                    defaultBranchRef = @{ target = @{ oid = $script:sourceCommit; tree = @{ oid = 'b' * 40 } } }
                                }
                            }
                        }
                    }
                    continue
                }
                [pscustomobject]@{ StatusCode = 200; Content = ConvertTo-AvmCatalogJson -Value @{ truncated = $false; tree = $script:sourceEntries } }
            }
        }
        $results = Save-AvmCatalogTerraformSourceSet -Target $target -Confirm:$false
        @($results).Count | Should -Be 2
        $results[0].repository | Should -BeExactly $script:sourceRepository
        $results[1].repository | Should -BeExactly $second
        foreach ($entry in $target) {
            (Join-Path $entry.Destination '.avm-source-present') | Should -Exist
        }
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 3 -Exactly
        Should -Invoke Invoke-AvmCatalogRequestSet -Times 1 -Exactly -ParameterFilter {
            @($Requests).Count -eq 1 -and $Requests[0].Method -eq 'POST' -and [string]$Requests[0].Uri -eq 'https://api.github.com/graphql'
        }
    }
}

Describe 'Component: module catalog publication inputs' -Tag Component {
    It 'reads canonical CSVs and captures publication bases for <Destination> outputs' -TestCases @(
        @{ Destination = 'canonical' }
        @{ Destination = 'preview' }
    ) {
        param($Destination)
        $configuration = Read-AvmCatalogConfiguration
        if ($Destination -eq 'preview') {
            $raw = Read-AvmCatalogJson -Path (Join-Path $catalogScripts '..' 'config.json')
            foreach ($csv in $raw.outputs | Where-Object kind -eq 'csv') { $csv.file = "test-$($csv.sourceFile)" }
            $configurationPath = Join-Path $TestDrive 'preview-manifest.json'
            [System.IO.File]::WriteAllText($configurationPath, (ConvertTo-AvmCatalogJson -Value $raw))
            $configuration = Read-AvmCatalogConfiguration -Path $configurationPath
        }
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $roots = @{ docs = Join-Path $root 'docs'; tools = Join-Path $root 'tools' }
        $snapshot = Join-Path $root 'snapshot'
        $originals = @{}
        foreach ($output in $configuration.outputs | Where-Object { $_.kind -eq 'csv' }) {
            $sourcePath = $output.sourcePath
            $file = Join-Path $roots[$output.destination] $sourcePath
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($file))
            $text = "ModuleName,ModuleDisplayName,RepoURL,ModuleStatus,Description`n"
            [System.IO.File]::WriteAllText($file, $text, [System.Text.UTF8Encoding]::new($false))
            $originals[$sourcePath] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        $csvs = @($configuration.outputs | Where-Object kind -eq 'csv')
        $mirrorPath = "$($configuration.destinations.docs.path)/BicepMARModules.json"
        $mirror = Join-Path $roots.docs $mirrorPath
        [System.IO.File]::WriteAllText($mirror, 'Retired mirror; not valid JSON.')
        $previewPath = "$($configuration.destinations.docs.path)/test-$($csvs[0].sourceFile)"
        $oldPreview = Join-Path $roots.docs $previewPath
        [System.IO.File]::WriteAllText($oldPreview, 'Not a CSV input.')
        $previewHash = (Get-FileHash -LiteralPath $oldPreview -Algorithm SHA256).Hash.ToLowerInvariant()
        $plan = Copy-AvmCatalogInputFile -Configuration $configuration -RepositoryRoots $roots -SnapshotPath $snapshot
        $plan.docs.baseFiles.Contains($mirrorPath) | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $snapshot 'legacy' 'BicepMARModules.json') | Should -BeFalse
        [System.IO.File]::ReadAllText($mirror) | Should -BeExactly 'Retired mirror; not valid JSON.'
        foreach ($csv in $csvs) {
            $copied = Join-Path $snapshot 'legacy' $csv.sourceFile
            (Get-FileHash -LiteralPath $copied -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $originals[$csv.sourcePath]
            $plan.docs.baseFiles[$csv.sourcePath] | Should -BeExactly $originals[$csv.sourcePath]
            Test-Path -LiteralPath (Join-Path $snapshot 'legacy' "test-$($csv.sourceFile)") | Should -BeFalse
            (Get-FileHash -LiteralPath (Join-Path $roots.docs $csv.sourcePath) -Algorithm SHA256).Hash.ToLowerInvariant() |
                Should -BeExactly $originals[$csv.sourcePath]
        }
        if ($Destination -eq 'preview') {
            $plan.docs.baseFiles[$csvs[0].targetPath] | Should -BeExactly $previewHash
            $plan.docs.baseFiles[$csvs[1].targetPath] | Should -BeNullOrEmpty
            $plan.docs.baseFiles.Count | Should -Be 13
        }
        else {
            $plan.docs.baseFiles.Contains($previewPath) | Should -BeFalse
            $plan.docs.baseFiles.Count | Should -Be 7
        }
        { Assert-AvmCatalogPublicationBase -Root $roots.docs -BaseFiles $plan.docs.baseFiles } | Should -Not -Throw
        [System.IO.File]::AppendAllText((Join-Path $roots.docs $csvs[0].sourcePath), 'new canonical input')
        { Assert-AvmCatalogPublicationBase -Root $roots.docs -BaseFiles $plan.docs.baseFiles } | Should -Throw '*base changed*'
        [System.IO.File]::ReadAllText($oldPreview) | Should -BeExactly 'Not a CSV input.'
    }
}
