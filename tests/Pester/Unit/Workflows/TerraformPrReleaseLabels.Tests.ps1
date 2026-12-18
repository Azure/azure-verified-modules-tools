Describe 'Terraform pull request release labels' {
    BeforeAll {
        $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
        $root = $script:root
        Import-Module -FullyQualifiedName @{ ModuleName = 'powershell-yaml'; RequiredVersion = '0.4.12' }
        $script:module = Import-Module (Join-Path $root 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru -Force
        $script:node = (Get-Command node -CommandType Application).Source
        $workflow = ConvertFrom-Yaml (Get-Content -Raw -LiteralPath (
                Join-Path $root '.github' 'workflows' 'terraform-pr-release-labels.yml'))
        $script:job = $workflow.jobs.validate
        $readme = Get-Content -Raw -LiteralPath (Join-Path $root 'repository-management' 'repository-sync' 'README.md')
        $script:caller = ConvertFrom-Yaml ([regex]::Match($readme, '(?ms)^```yaml\n(name: "\.Module - Release Labels"\n.*?)^```').Groups[1].Value)
        $script:harness = @'
const AsyncFunction = Object.getPrototypeOf(async function() {}).constructor;
const fixture = JSON.parse(process.env.AVM_FIXTURE);
const script = process.env.AVM_SCRIPT;
const { action, labels, files, count, fork, moved, body, title } = fixture;
const calls = [];
const base = { sha: fixture.base };
const head = { sha: fixture.head, repo: { fork } };
const path = '.github/workflows/terraform-pr-release-labels.yml';
const context = {
  repo: { owner: 'Azure', repo: 'avm' }, eventName: 'pull_request',
  payload: { action, pull_request: { number: 42, head, base, labels: [{name: 'event-stale-label'}],
    title: 'fix: stale event title', body: '# Additional Release Notes\n\n# Additional Release Notes' } }
};
const listFiles = () => {};
let reads = 0;
const github = {
  rest: { pulls: {
    listFiles,
    get: async options => {
      calls.push('get');
      if (options.pull_number !== 42) throw new Error('wrong pull request');
      return { data: {
        head, base: moved && ++reads === 2 ? { sha: 'c'.repeat(40) } : base,
        changed_files: count, labels: labels.map(name => ({ name })), body, title
      } };
    }
  } },
  paginate: async (method, options) => {
    calls.push('listFiles');
    if (method !== listFiles || options.pull_number !== 42) throw new Error('wrong files request');
    return files;
  }
};
(async () => {
  if (!fixture.events.includes(action) || !fixture.workflow.endsWith(`/${path}@REVIEWED_TOOLS_SHA`)) {
    throw new Error('the caller did not schedule the release-label check');
  }
  await new AsyncFunction('github', 'context', 'require', script)(github, context, require);
})().then(
  () => console.log(JSON.stringify({ check: fixture.check, calls })),
  error => { console.error(error.message); process.exitCode = 1; }
);
'@

        function New-ReleaseLabelRepository {
            param([object[]] $Files)

            $repository = Join-Path $TestDrive (
                'terraform-label-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $repository -Force | Out-Null
            & git -C $repository init --quiet -b main
            & git -C $repository config user.name 'AVM Workflow Tests'
            & git -C $repository config user.email 'avm-workflow-tests@example.invalid'
            $paths = @(
                foreach ($file in $Files) {
                    $file.filename
                    if ($file.PSObject.Properties.Name -contains 'previous_filename') {
                        $file.previous_filename
                    }
                }
            ) | Where-Object { $_ }
            $component = '[a-z0-9]+(?:-[a-z0-9]+)*'
            $rootPattern = "tf/(?:res/$component/$component|(?:ptn|utl)/$component)"
            $modulePaths = @($paths | ForEach-Object {
                    if ($_ -cmatch "^($rootPattern)(?:/|$)") { $Matches[1] }
                } | Sort-Object -CaseSensitive -Unique)
            foreach ($modulePath in $modulePaths) {
                $moduleRoot = Join-Path $repository $modulePath
                New-Item -ItemType Directory -Path $moduleRoot -Force | Out-Null
                $segments = $modulePath -split '/'
                @{
                    '$schema' = 'https://raw.githubusercontent.com/Azure/azure-verified-modules-tools/main/src/Avm.Authoring/Resources/Schemas/v1/avm-module-metadata.schema.json'
                    moduleId = "avm-$($segments[1])-$($segments[-1])"
                    repository = "Azure/terraform-azurerm-avm-$($segments[1])-$($segments[-1])"
                    moduleDisplayName = 'Example'
                    moduleDescription = 'Example.'
                    canonicalType = if ($segments[1] -ceq 'res') {
                        'Microsoft.Resources/resourceGroups'
                    } else {
                        'example/repository'
                    }
                    telemetryIdPrefix = if ($segments[1] -ceq 'res') {
                        '46d3xtrf.res.a1b2c3d'
                    } else {
                        '46d3xtrf.ptn.a1b2c3d'
                    }
                    owners = @()
                } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (
                    Join-Path $moduleRoot 'metadata.json') -Encoding utf8NoBOM
                Set-Content -LiteralPath (Join-Path $moduleRoot 'main.tf') `
                    -Value 'terraform {}' -Encoding utf8NoBOM
            }
            Set-Content -LiteralPath (Join-Path $repository 'README.md') `
                -Value 'base' -Encoding utf8NoBOM
            & git -C $repository add --all
            & git -C $repository commit --quiet -m 'base'
            $base = (& git -C $repository rev-parse HEAD).Trim()
            foreach ($file in $Files) {
                $previousName = if ($file.PSObject.Properties.Name -contains 'previous_filename') {
                    $file.previous_filename
                }
                if ($previousName) {
                    $previous = Join-Path $repository $previousName
                    if (Test-Path -LiteralPath $previous) {
                        Remove-Item -LiteralPath $previous
                    }
                }
                $destination = Join-Path $repository $file.filename
                New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
                if ($file.filename.EndsWith('/metadata.json', [StringComparison]::Ordinal) -and
                    (Test-Path -LiteralPath $destination -PathType Leaf)) {
                    $metadata = Get-Content -LiteralPath $destination -Raw | ConvertFrom-Json -AsHashtable
                    $metadata.owners += 'metadata-owner'
                    $metadata | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $destination `
                        -Encoding utf8NoBOM
                }
                elseif ($file.filename -cmatch '^tf/') {
                    Set-Content -LiteralPath $destination -Value 'changed' -Encoding utf8NoBOM
                }
                else {
                    Set-Content -LiteralPath $destination -Value 'changed' -Encoding utf8NoBOM
                }
            }
            & git -C $repository add --all
            & git -C $repository commit --quiet -m 'head'
            [pscustomobject]@{
                Root = $repository
                Base = $base
                Head = (& git -C $repository rev-parse HEAD).Trim()
            }
        }

        function Invoke-ReleaseLabelCheck {
            param(
                [string] $Action,
                [object[]] $Files,
                [string[]] $Labels = @(),
                [string] $Body,
                [string] $Title = 'fix: change Terraform module',
                [switch] $Fork,
                [switch] $Moved,
                [int] $Count = $Files.Count
            )
            $fixtureRepository = New-ReleaseLabelRepository -Files $Files
            $callerJob = $script:caller.jobs['release-labels']
            $fixture = @{
                action = $Action; files = $Files; labels = $Labels; count = $Count; body = $Body; title = $Title
                fork = $Fork.IsPresent; moved = $Moved.IsPresent
                events = $script:caller.on.pull_request.types; workflow = $callerJob.uses
                check = "$($callerJob.name) / $($script:job.name)"
                base = $fixtureRepository.Base; head = $fixtureRepository.Head
            }
            $temp = New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))
            $result = & $script:module {
                param($Node, $Harness, $Fixture, $Script, $Temp)
                Invoke-AvmProcess -FilePath $Node -ArgumentList @('-e', $Harness) `
                    -EnvVars @{ AVM_FIXTURE = $Fixture; AVM_SCRIPT = $Script; RUNNER_TEMP = $Temp } -IgnoreExitCode
            } $script:node $script:harness (ConvertTo-Json $fixture -Depth 8 -Compress) $script:job.steps[0].with.script $temp.FullName
            if ($result.ExitCode -eq 0) {
                $runnerTemp = $env:RUNNER_TEMP
                $toolsPath = $env:AVM_TOOLS_PATH
                $workspace = $env:GITHUB_WORKSPACE
                try {
                    $env:RUNNER_TEMP = $temp.FullName
                    $env:AVM_TOOLS_PATH = $script:root
                    $env:GITHUB_WORKSPACE = $fixtureRepository.Root
                    try {
                        & ([scriptblock]::Create($script:job.steps[-1].run))
                    }
                    catch {
                        if ($_.Exception.Message -notmatch
                            'exactly one major, minor, or patch label|cannot have a major, minor, or patch label') {
                            throw
                        }
                        return [pscustomobject]@{
                            ExitCode = 1
                            StdOut = ''
                            StdErr = $_.Exception.Message
                        }
                    }
                }
                finally {
                    $env:RUNNER_TEMP = $runnerTemp
                    $env:AVM_TOOLS_PATH = $toolsPath
                    $env:GITHUB_WORKSPACE = $workspace
                }
            }
            $result
        }

        function Get-ReleaseLabelConcurrencyGroup {
            param([int] $Number, [string] $Head)

            $context = @{ 'github.event.pull_request.number' = $Number; 'github.event.pull_request.head.sha' = $Head }
            [regex]::Replace($script:job.concurrency.group, '\$\{\{\s*(.*?)\s*\}\}', {
                    param($match)
                    if (-not $context.ContainsKey($match.Groups[1].Value)) { throw 'Unexpected concurrency expression.' }
                    $context[$match.Groups[1].Value]
                })
        }
    }

    It 'refreshes the same-head release-label result on a <Kind> PR' -ForEach @(
        @{ Kind = 'same-repository'; Fork = $false }
        @{ Kind = 'fork'; Fork = $true }
    ) {
        $files = @(@{ filename = 'tf/res/network/vnet/main.tf' })
        $added = Invoke-ReleaseLabelCheck -Action labeled -Files $files -Labels @('patch') -Fork:$Fork
        $added.ExitCode | Should -Be 0 -Because $added.StdErr
        $result = $added.StdOut | ConvertFrom-Json
        $result.check | Should -BeExactly 'Release labels / Validate release labels'
        ($result.calls -join ',') | Should -BeExactly 'get,listFiles,get'
        $removed = Invoke-ReleaseLabelCheck -Action unlabeled -Files $files -Fork:$Fork
        $removed.ExitCode | Should -Be 1
        $removed.StdErr | Should -Match 'must have exactly one major, minor, or patch label'
    }

    It 'checks live bump labels for <Case>' -ForEach @(
        @{ Case = 'a module PR with two labels'; Path = 'tf/ptn/example/main.tf'; Labels = @('major', 'patch'); Exit = 1 }
        @{ Case = 'a module PR with one label'; Path = 'tf/ptn/example/main.tf'; Labels = @('minor'); Exit = 0 }
        @{ Case = 'a non-module PR with no labels'; Path = 'README.md'; Labels = @(); Exit = 0 }
        @{ Case = 'a non-module PR with an unrelated label'; Path = 'README.md'; Labels = @('documentation'); Exit = 0 }
        @{ Case = 'a non-module PR with a bump label'; Path = 'README.md'; Labels = @('patch'); Exit = 1 }
    ) {
        $result = Invoke-ReleaseLabelCheck -Action opened -Files @(@{ filename = $Path }) -Labels $Labels
        $result.ExitCode | Should -Be $Exit -Because $result.StdErr
    }

    It 'allows a metadata-only Terraform PR without a release label' {
        $result = Invoke-ReleaseLabelCheck -Action synchronize -Labels @() -Files @(
            @{ filename = 'tf/ptn/example/metadata.json' }
        )
        $result.ExitCode | Should -Be 0 -Because $result.StdErr
    }

    It 'still requires a release label when metadata-only and code changes are mixed' {
        $files = @(
            @{ filename = 'tf/ptn/example/metadata.json' }
            @{ filename = 'tf/ptn/example/main.tf' }
        )
        $missing = Invoke-ReleaseLabelCheck -Action synchronize -Files $files
        $missing.ExitCode | Should -Be 1
        $missing.StdErr | Should -Match 'releasable Terraform changes'
        $labelled = Invoke-ReleaseLabelCheck -Action synchronize -Files $files -Labels @('patch')
        $labelled.ExitCode | Should -Be 0 -Because $labelled.StdErr
    }

    It 'includes renamed-out paths and fails closed on an incomplete or moving diff' {
        $files = @(@{ filename = 'notes.md'; previous_filename = 'tf/ptn/example/main.tf' })
        $rename = Invoke-ReleaseLabelCheck -Action synchronize -Files $files
        $rename.ExitCode | Should -Be 1
        $rename.StdErr | Should -Match 'releasable Terraform changes'
        $incomplete = Invoke-ReleaseLabelCheck -Action reopened -Files $files -Count 2 -Labels @('patch')
        $incomplete.ExitCode | Should -Be 1
        $incomplete.StdErr | Should -Match 'returned 1 of 2 changed files'
        $moved = Invoke-ReleaseLabelCheck -Action labeled -Files $files -Labels @('patch') -Moved
        $moved.ExitCode | Should -Be 1
        $moved.StdErr | Should -Match 'changed while reading its files'
    }

    It 'blocks edited duplicate headings and clears the same-head check after the notes are corrected' {
        $parameters = @{ Action = 'edited'; Files = @(@{ filename = 'tf/ptn/example/main.tf' }); Labels = @('patch'); Fork = $true }
        { Invoke-ReleaseLabelCheck @parameters -Body "# Additional Release Notes`nOld.`n`n# Additional Release Notes`nNew." } |
            Should -Throw '*more than one Additional Release Notes heading*'
        $result = Invoke-ReleaseLabelCheck @parameters -Body "<!--`n# Additional Release Notes`n-->`n`n# Additional Release Notes`nCorrected."
        $result.ExitCode | Should -Be 0 -Because $result.StdErr
    }

    It 'blocks an edited module title the release parser rejects and accepts a corrected title on the same head' {
        $parameters = @{ Action = 'edited'; Files = @(@{ filename = 'tf/ptn/example/main.tf' }); Labels = @('patch'); Fork = $true }
        { Invoke-ReleaseLabelCheck @parameters -Title 'FIX(example): uppercase type' } |
            Should -Throw '*Pull request #42 must have a conventional-commit title*'
        $result = Invoke-ReleaseLabelCheck @parameters -Title 'fix(example)!: change behavior'
        $result.ExitCode | Should -Be 0 -Because $result.StdErr
        $nonModule = Invoke-ReleaseLabelCheck -Action edited -Files @(@{ filename = 'README.md' }) -Title 'Readme update'
        $nonModule.ExitCode | Should -Be 0 -Because $nonModule.StdErr
    }

    It 'allows a same-head edit to supersede a run without cancelling a different head or PR' {
        $script:job.concurrency.'cancel-in-progress' | Should -BeTrue
        $current = Get-ReleaseLabelConcurrencyGroup -Number 42 -Head ('b' * 40)
        Get-ReleaseLabelConcurrencyGroup -Number 42 -Head ('b' * 40) | Should -BeExactly $current
        Get-ReleaseLabelConcurrencyGroup -Number 42 -Head ('a' * 40) | Should -Not -Be $current
        Get-ReleaseLabelConcurrencyGroup -Number 43 -Head ('b' * 40) | Should -Not -Be $current
    }
}
