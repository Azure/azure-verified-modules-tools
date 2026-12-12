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
    if (-not $Token -and $Method -ceq 'GET') { $Token = $env:AVM_PUBLICATION_READ_TOKEN }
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
    param([string] $Repository, [long] $RepositoryId, [string] $DefaultBranch, [securestring] $AppPrivateKey,
        [switch] $ReadMigration)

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
    $permissions = if ($ReadMigration) { @{ actions_variables = 'read'; administration = 'read' } } else { @{ contents = 'write' } }
    $grant = Invoke-AvmTerraformPublicationApi -Endpoint "app/installations/$($installation['id'])/access_tokens" `
        -Token $jwt -Method POST -Body @{
        repository_ids = @($RepositoryId); permissions = $permissions
    }
    if ([string]$grant['token'] -cnotmatch '\A[A-Za-z0-9._~+/-]+=*\z' -or
        $grant['repositories'] -isnot [array] -or $grant['repositories'].Count -ne 1 -or
        $grant['repositories'][0]['id'] -ne $RepositoryId -or $grant['permissions'] -isnot [Collections.IDictionary] -or
        ($permissions.Keys | Where-Object { $grant['permissions'][$_] -cne $permissions[$_] }) -or
        ($grant['permissions'].Keys | Where-Object { $_ -cnotin (@($permissions.Keys) + 'metadata') }) -or
        ($grant['permissions'].Contains('metadata') -and $grant['permissions']['metadata'] -cne 'read')) {
        throw [AvmConfigurationException]::new("GitHub did not grant only the requested publication access for '$Repository'.")
    }
    return [string]$grant['token']
}

function Assert-AvmTerraformPublishingOnly {
    param([string] $Repository, [long] $RepositoryId, [string] $DefaultBranch, [securestring] $AppPrivateKey)

    $token = Get-AvmTerraformPublicationToken -Repository $Repository -RepositoryId $RepositoryId `
        -DefaultBranch $DefaultBranch -AppPrivateKey $AppPrivateKey -ReadMigration
    $marker = Invoke-AvmTerraformPublicationApi -Endpoint "repos/$Repository/actions/variables/AVM_TERRAFORM_MONOREPO_MIGRATION" -Token $token
    if ($marker['name'] -cne 'AVM_TERRAFORM_MONOREPO_MIGRATION' -or $marker['value'] -cne 'publishing-only') {
        throw [AvmConfigurationException]::new("Repository '$Repository' has not completed publishing-only cutover.")
    }
    Assert-AvmTerraformPublicationRuleset -Repository $Repository -Name 'Preserve publishing default history' -Token $token `
        -Target branch -Includes '~DEFAULT_BRANCH' -Rules @('non_fast_forward', 'deletion')
    Assert-AvmTerraformPublicationRuleset -Repository $Repository -Name 'Prevent publisher staging updates' -Token $token `
        -Target branch -Includes 'refs/heads/avm-publisher/staging/*' -Rules 'update'
    Assert-AvmTerraformPublicationRuleset -Repository $Repository -Name 'Must not delete/update version tags' -Token $token `
        -Target tag -Includes '~ALL' -Rules @('update', 'deletion', 'non_fast_forward')
    Assert-AvmTerraformPublicationRuleset -Repository $Repository -Name 'Azure Verified Modules' -Token $token -AppBypass `
        -Target branch -Includes '~ALL' -Rules @('creation', 'update', 'deletion', 'non_fast_forward')
    Assert-AvmTerraformPublicationRuleset -Repository $Repository -Name 'Restrict release tag creation to AVM App' -Token $token -AppBypass `
        -Target tag -Includes 'refs/tags/v[0-9]*.[0-9]*.[0-9]*' -Rules 'creation'
}

function Assert-AvmTerraformPublicationRuleset {
    param([string] $Repository, [string] $Name, [string] $Target, [string] $Includes, [string[]] $Rules,
        [string] $Token, [switch] $AppBypass)

    $rulesets = Invoke-AvmTerraformPublicationApi -Endpoint "repos/$Repository/rulesets?includes_parents=false&per_page=100" -Token $Token
    $match = @($rulesets | Where-Object { $_.name -ceq $Name -and $_.source -ceq $Repository })
    if ($match.Count -ne 1 -or [string]$match[0].id -cnotmatch '\A[1-9][0-9]*\z') {
        throw [AvmConfigurationException]::new("Repository '$Repository' lacks the '$Name' ruleset.")
    }
    $rule = Invoke-AvmTerraformPublicationApi -Endpoint "repos/$Repository/rulesets/$($match[0].id)" -Token $Token
    if ($Token -and -not $rule.Contains('bypass_actors')) {
        throw [AvmConfigurationException]::new("Cannot read ruleset bypass actors for '$Name' in '$Repository'; check App permission.")
    }
    $bypass = $rule['bypass_actors']
    $appOnly = $bypass -is [array] -and $bypass.Count -eq 1 -and $bypass[0]['actor_type'] -ceq 'Integration' -and
    $bypass[0]['actor_id'] -eq 1049636 -and $bypass[0]['bypass_mode'] -ceq 'always'
    if ($rule['target'] -cne $Target -or $rule['enforcement'] -cne 'active' -or
        $rule['conditions']['ref_name']['include'] -cnotcontains $Includes -or $rule['conditions']['ref_name']['exclude'].Count -ne 0 -or
        ($AppBypass ? -not $appOnly : [bool]$bypass) -or ($Rules | Where-Object { $rule['rules'].type -cnotcontains $_ })) {
        throw [AvmConfigurationException]::new("Repository '$Repository' has unexpected settings for '$Name'.")
    }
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
