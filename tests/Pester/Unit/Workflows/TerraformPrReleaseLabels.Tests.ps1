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
const base = { sha: 'b'.repeat(40) };
const head = { sha: 'a'.repeat(40), repo: { fork } };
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
            $callerJob = $script:caller.jobs['release-labels']
            $fixture = @{
                action = $Action; files = $Files; labels = $Labels; count = $Count; body = $Body; title = $Title
                fork = $Fork.IsPresent; moved = $Moved.IsPresent
                events = $script:caller.on.pull_request.types; workflow = $callerJob.uses
                check = "$($callerJob.name) / $($script:job.name)"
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
                try {
                    $env:RUNNER_TEMP = $temp.FullName
                    $env:AVM_TOOLS_PATH = $script:root
                    & ([scriptblock]::Create($script:job.steps[-1].run))
                }
                finally {
                    $env:RUNNER_TEMP = $runnerTemp
                    $env:AVM_TOOLS_PATH = $toolsPath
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

    It 'includes renamed-out paths and fails closed on an incomplete or moving diff' {
        $files = @(@{ filename = 'notes.md'; previous_filename = 'tf/ptn/example/main.tf' })
        $rename = Invoke-ReleaseLabelCheck -Action synchronize -Files $files
        $rename.ExitCode | Should -Be 1
        $rename.StdErr | Should -Match 'changes tf/'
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
