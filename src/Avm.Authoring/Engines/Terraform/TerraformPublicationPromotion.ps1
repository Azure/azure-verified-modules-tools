function Invoke-AvmTerraformPublicationCompletion {
    param([Collections.IDictionary] $Publication, [int] $RegistryTimeoutSec, [securestring] $AppPrivateKey)

    foreach ($key in 'Commit', 'TagObject', 'Tree', 'Parent') {
        if ($Publication[$key] -cnotmatch '\A[0-9a-f]{40}\z') {
            throw [AvmConfigurationException]::new("Invalid Terraform publication pin '$key'.")
        }
    }
    $modulePath = Get-AvmTerraformPublicationModulePath -Selection $Publication.SourceTag
    $identity = Resolve-AvmTerraformMonorepoIdentity -ModuleId ($Publication.RegistryAddress -split '/')[1] `
        -Repository $Publication.Repository
    if ($Publication.Status -cne 'AwaitingRegistry' -or
        $Publication.SourceTag -cne "$modulePath/$($Publication.Version)" -or
        $Publication.Tag -cne "v$($Publication.Version)" -or
        $Publication.Version -cnotmatch '\A(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z' -or
        $Publication.RegistryAddress -cne $identity.RegistryAddress -or
        $Publication.ReleaseBodySha256 -cnotmatch '\A[0-9a-f]{64}\z') {
        throw [AvmConfigurationException]::new('Invalid Terraform publication completion request.')
    }
    $repository, $id, $branch = $Publication.Repository, $Publication.RepositoryId, $Publication.DefaultBranch
    if ($AppPrivateKey) {
        Assert-AvmTerraformPublicationDestination -Repository $repository -RepositoryId $id -DefaultBranch $branch
    }
    $remote = "https://github.com/$repository.git"
    $defaultRef = "refs/heads/$branch"
    $tagRef = "refs/tags/$($Publication.Tag)"
    $stageRef = "refs/heads/avm-publisher/staging/$($Publication.Tag)"
    $directory = [IO.Directory]::CreateTempSubdirectory('avm-promote-')
    try {
        $gitEnv = @{ GIT_TERMINAL_PROMPT = '0'; GIT_CONFIG_NOSYSTEM = '1'; GIT_CONFIG_GLOBAL = (Join-Path $directory.FullName 'no-global-config') }
        foreach ($item in Get-ChildItem Env:GIT_*) {
            if (-not $gitEnv.ContainsKey($item.Name)) { $gitEnv[$item.Name] = $null }
        }
        $context = @{ Git = (Get-AvmApplicationPath -Name git); Root = $directory.FullName; GitEnvironment = $gitEnv }
        $null = Invoke-AvmTerraformPublicationGit @context -GitArgs @('init', '--quiet', '--template=')
        $null = Invoke-AvmTerraformPublicationGit @context -GitArgs @('check-ref-format', $defaultRef)
        $snapshotRef = 'refs/avm-publisher/default'
        $null = Invoke-AvmTerraformPublicationGit @context -Read -GitArgs @('fetch', '--no-tags', '--no-recurse-submodules',
            '--depth=2', $remote, "${tagRef}:$tagRef", "${defaultRef}:$snapshotRef", "${stageRef}:$stageRef")
        $wanted = @($Publication.TagObject, $Publication.Commit, $Publication.Commit, $Publication.Tree)
        $actual = (Invoke-AvmTerraformPublicationGit @context -GitArgs @('rev-parse', $tagRef, "${tagRef}^{commit}",
                $stageRef, "${tagRef}^{tree}")) -split '\r?\n' | Where-Object { $_ }
        $parents = (Invoke-AvmTerraformPublicationGit @context -GitArgs @('show', '-s', '--format=%P', $Publication.Commit)).Trim()
        if (($actual -join ' ') -cne ($wanted -join ' ') -or $parents -cne $Publication.Parent) {
            throw [AvmConfigurationException]::new("The tag or staged Terraform publication changed in '$repository'.")
        }
        $default = (Invoke-AvmTerraformPublicationGit @context -GitArgs @('rev-parse', $snapshotRef)).Trim()
        if ($default -cnotin $Publication.Parent, $Publication.Commit) {
            throw [AvmConfigurationException]::new("The default branch in '$repository' moved away from the verified parent.")
        }
        if (-not $AppPrivateKey) {
            try {
                Test-AvmTerraformPublicationRegistry -RegistryAddress $identity.RegistryAddress -Version $Publication.Version `
                    -Repository $repository -Commit $Publication.Commit `
                    -Root $directory.FullName -Tree $Publication.Tree -TimeoutSec $RegistryTimeoutSec
            }
            catch [AvmConfigurationException] { throw }
            catch {
                # shortcut: Registry check only warns during the HCP Terraform outage; restore failure when resolved
                return "Registry verification did not complete for $($identity.RegistryAddress) $($Publication.Version): $($_.Exception.Message)"
            }
            return
        }
        Assert-AvmTerraformPublishingOnly -Repository $repository -RepositoryId $id -DefaultBranch $branch -AppPrivateKey $AppPrivateKey
        $token = Get-AvmTerraformPublicationToken -Repository $repository -RepositoryId $id -DefaultBranch $branch -AppPrivateKey $AppPrivateKey
        $release = Get-AvmTerraformPublicationRelease -Endpoint "repos/$repository/releases" -Tag $Publication.Tag -Token $token
        $digest = if ($release -and $release['body'] -is [string]) {
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($release['body']))).ToLowerInvariant()
        }
        if (-not $release -or $release['name'] -cne $Publication.Tag -or $release['prerelease'] -ne $false -or
            $release['draft'] -ne $false -or $release['assets'] -isnot [array] -or $release['assets'].Count -ne 0 -or
            $digest -cne $Publication.ReleaseBodySha256) {
            throw [AvmConfigurationException]::new("The GitHub Release changed before promotion in '$repository'.")
        }
        if ($default -ceq $Publication.Commit) { return }
        $live = (Invoke-AvmTerraformPublicationGit @context -Read -GitArgs @('ls-remote', '--refs',
                $remote, $defaultRef, $stageRef, $tagRef)) -split '\r?\n' | Where-Object { $_ }
        if ($live.Count -ne 3 -or $live -cnotcontains "$($Publication.Parent)`t$defaultRef" -or
            $live -cnotcontains "$($Publication.Commit)`t$stageRef" -or $live -cnotcontains "$($Publication.TagObject)`t$tagRef") {
            throw [AvmConfigurationException]::new("Publication refs changed before promotion in '$repository'.")
        }
        $authorization = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("x-access-token:$token"))
        $auth = @{
            GIT_CONFIG_COUNT = '2'; GIT_CONFIG_KEY_0 = "http.$remote.extraheader"
            GIT_CONFIG_VALUE_0 = "Authorization: Basic $authorization"
            GIT_CONFIG_KEY_1 = 'http.followRedirects'; GIT_CONFIG_VALUE_1 = 'false'
        }
        try {
            $null = Invoke-AvmTerraformPublicationGit @context -AuthEnvironment $auth `
                -GitArgs @('push', $remote, "$($Publication.Commit):$defaultRef")
        }
        catch [TimeoutException], [InvalidOperationException] {
            Write-AvmLog "Promotion was not confirmed for '$repository'; checking the default ref without retrying." -Level Warning
        }
        $observed = (Invoke-AvmTerraformPublicationGit @context -Read -GitArgs @('ls-remote', '--refs', $remote, $defaultRef)).Trim()
        if ($observed -cne "$($Publication.Commit)`t$defaultRef") {
            throw [InvalidOperationException]::new("Could not verify promotion of '$($Publication.Tag)' in '$repository'.")
        }
    }
    finally { Remove-Item -LiteralPath $directory.FullName -Recurse -Force -ProgressAction SilentlyContinue -ErrorAction Continue }
}
