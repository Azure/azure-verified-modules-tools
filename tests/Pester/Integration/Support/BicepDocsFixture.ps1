function Get-BrmDocsFixtureContent {
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][string] $Label
    )

    $response = InModuleScope Avm.Authoring -Parameters @{ RequestUri = $Uri; RequestLabel = $Label } {
        param($RequestUri, $RequestLabel)
        Invoke-AvmWebRequest -Uri $RequestUri -Label $RequestLabel `
            -TimeoutSec 60 -RetryMaxAttempts 2 -UserAgent 'AvmAuthoringIntegrationTests'
    }
    if ([int]$response.StatusCode -ne 200) {
        throw "BRM documentation fixture request failed with HTTP $([int]$response.StatusCode): $Uri"
    }
    return [string]$response.Content
}

function Initialize-BrmDocsFixture {
    param([Parameter(Mandatory)][string] $AssetsRoot)

    $brmCommit = '51142e94856f0d385b0b4bd139894857d6744097'
    if ($brmCommit -cnotmatch '^[0-9a-f]{40}$') {
        throw "BRM returned an invalid commit SHA for the documentation fixtures: $brmCommit"
    }

    $null = New-Item -ItemType Directory -Path $AssetsRoot -Force
    $configPath = Join-Path $AssetsRoot 'bicepconfig.json'
    $configUri = "https://raw.githubusercontent.com/Azure/bicep-registry-modules/$brmCommit/bicepconfig.json"
    $configContent = Get-BrmDocsFixtureContent -Uri $configUri -Label 'BRM Bicep configuration fixture'
    $jsonOptions = [System.Text.Json.JsonDocumentOptions]::new()
    $jsonOptions.AllowTrailingCommas = $true
    $jsonOptions.CommentHandling = [System.Text.Json.JsonCommentHandling]::Skip
    $config = [System.Text.Json.JsonDocument]::Parse($configContent, $jsonOptions)
    $templateRelativePath = $config.RootElement.
        GetProperty('documentation').GetProperty('template').GetProperty('file').GetString()
    $config.Dispose()
    if ([string]::IsNullOrWhiteSpace($templateRelativePath) -or
        [System.IO.Path]::IsPathRooted($templateRelativePath) -or
        $templateRelativePath -match '(^|[\\/])\.\.([\\/]|$)') {
        throw 'The BRM Bicep documentation template path must be relative to bicepconfig.json.'
    }

    $templatePath = $templateRelativePath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
    $templatePath = Join-Path $AssetsRoot $templatePath
    $templateUri = "https://raw.githubusercontent.com/Azure/bicep-registry-modules/$brmCommit/$templateRelativePath"
    [System.IO.File]::WriteAllText($configPath, $configContent, [System.Text.UTF8Encoding]::new($false))
    $null = New-Item -ItemType Directory -Path (Split-Path $templatePath -Parent) -Force
    [System.IO.File]::WriteAllText(
        $templatePath,
        (Get-BrmDocsFixtureContent -Uri $templateUri -Label 'BRM Bicep docs template fixture'),
        [System.Text.UTF8Encoding]::new($false))

    return [pscustomobject]@{
        ConfigPath = $configPath
        TemplatePath = $templatePath
        TemplateRelativePath = $templateRelativePath
    }
}

function Copy-BrmDocsDefaults {
    param(
        [Parameter(Mandatory)][string] $Root,
        [Parameter(Mandatory)][pscustomobject] $Fixture
    )

    Copy-Item -LiteralPath $Fixture.ConfigPath -Destination (Join-Path $Root 'bicepconfig.json') -Force
    $templatePath = $Fixture.TemplateRelativePath.Replace(
        '/', [System.IO.Path]::DirectorySeparatorChar)
    $template = Join-Path $Root $templatePath
    $null = New-Item -ItemType Directory -Path (Split-Path $template -Parent) -Force
    Copy-Item -LiteralPath $Fixture.TemplatePath -Destination $template -Force
}
