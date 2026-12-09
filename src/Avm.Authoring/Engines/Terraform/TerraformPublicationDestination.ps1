function Invoke-AvmTerraformPublicationApi {
    param([string] $Endpoint, [string] $Token, [string] $Method = 'GET', [hashtable] $Body)

    if ($env:AVM_OFFLINE -eq '1') {
        throw [AvmConfigurationException]::new('Terraform publication is unavailable with AVM_OFFLINE=1.')
    }
    $request = @{
        Uri = "https://api.github.com/$Endpoint"; Method = $Method
        Label = "Terraform publication: $Method $Endpoint"; MaximumRedirection = 0; SkipHttpErrorCheck = $true
        Headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
    }
    if ($Token) { $request.Headers.Authorization = "Bearer $Token" }
    if ($null -ne $Body) { $request.Body = ConvertTo-Json -InputObject $Body -Compress -Depth 5 }
    $response = Invoke-AvmWebRequest @request
    if ([int]$response.StatusCode -notin 200, 201) {
        throw [AvmGitHubException]::new("$($request.Label) failed with HTTP $($response.StatusCode).", $response.StatusCode)
    }
    return , (ConvertFrom-Json -InputObject $response.Content -AsHashtable -NoEnumerate)
}

function Assert-AvmTerraformPublicationDestination {
    param([string] $Repository, [long] $RepositoryId, [string] $DefaultBranch, [string] $Token)

    $destination = Invoke-AvmTerraformPublicationApi -Endpoint "repositories/$RepositoryId" -Token $Token
    if ($destination['id'] -ne $RepositoryId -or $destination['full_name'] -cne $Repository -or
        $destination['default_branch'] -cne $DefaultBranch) {
        throw [AvmConfigurationException]::new("Publishing repository identity changed for '$Repository' ($RepositoryId).")
    }
}

function Get-AvmTerraformPublicationToken {
    param([string] $Repository, [long] $RepositoryId, [string] $DefaultBranch, [securestring] $AppPrivateKey)

    Assert-AvmTerraformPublicationDestination -Repository $Repository -RepositoryId $RepositoryId -DefaultBranch $DefaultBranch

    $app = 1049636
    $encode = { param([byte[]] $Bytes) [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $claims = '{"iat":' + ($now - 60) + ',"exp":' + ($now + 300) + ',"iss":"' + $app + '"}'
    $unsigned = (& $encode ([Text.Encoding]::UTF8.GetBytes('{"alg":"RS256","typ":"JWT"}'))) + '.' +
    (& $encode ([Text.Encoding]::UTF8.GetBytes($claims)))
    $key = [Security.Cryptography.RSA]::Create()
    try {
        $key.ImportFromPem((ConvertFrom-SecureString -SecureString $AppPrivateKey -AsPlainText))
        $signature = $key.SignData([Text.Encoding]::UTF8.GetBytes($unsigned),
            [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    }
    finally { $key.Dispose() }

    $jwt = "$unsigned.$(& $encode $signature)"
    $installation = Invoke-AvmTerraformPublicationApi -Endpoint "repos/$Repository/installation" -Token $jwt
    if ($installation['app_id'] -ne $app -or [string]$installation['id'] -cnotmatch '\A[1-9][0-9]*\z') {
        throw [AvmConfigurationException]::new("The AVM App installation could not be verified for '$Repository'.")
    }
    $grant = Invoke-AvmTerraformPublicationApi -Endpoint "app/installations/$($installation['id'])/access_tokens" `
        -Token $jwt -Method POST -Body @{
        repository_ids = @($RepositoryId); permissions = @{ contents = 'write' }
    }
    if ([string]$grant['token'] -cnotmatch '\A[A-Za-z0-9._~+/-]+=*\z' -or
        $grant['repositories'] -isnot [array] -or $grant['repositories'].Count -ne 1 -or
        $grant['repositories'][0]['id'] -ne $RepositoryId -or $grant['permissions'] -isnot [Collections.IDictionary] -or
        $grant['permissions']['contents'] -cne 'write' -or
        ($grant['permissions'].Keys | Where-Object { $_ -cnotin 'contents', 'metadata' }) -or
        ($grant['permissions'].Contains('metadata') -and $grant['permissions']['metadata'] -cne 'read')) {
        throw [AvmConfigurationException]::new("GitHub did not grant only the requested publication access for '$Repository'.")
    }
    return [string]$grant['token']
}

function Get-AvmTerraformPublicationRelease {
    param([string] $Endpoint, [string] $Token, [string] $Tag)

    $match = $null
    for ($page = 1; ; $page++) {
        $releases = Invoke-AvmTerraformPublicationApi -Endpoint "${Endpoint}?per_page=100&page=$page" -Token $Token
        if ($releases -isnot [array]) {
            throw [AvmConfigurationException]::new('GitHub returned an invalid publication release list.')
        }
        foreach ($release in $releases) {
            if ($release['tag_name'] -cne $Tag) { continue }
            if ($null -ne $match) {
                throw [AvmConfigurationException]::new("Multiple GitHub Releases claim '$Tag'.")
            }
            $match = $release
        }
        if ($releases.Count -lt 100) { return $match }
    }
}
