Describe 'Terraform pull request release labels' {
    BeforeAll {
        $root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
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
const { action, labels, files, count, fork, moved } = fixture;
const calls = [];
const base = { sha: 'b'.repeat(40) };
const head = { sha: 'a'.repeat(40), repo: { fork } };
const path = '.github/workflows/terraform-pr-release-labels.yml';
const context = {
  repo: { owner: 'Azure', repo: 'avm' }, eventName: 'pull_request',
  payload: { action, pull_request: { number: 42, head, base, labels: [{name: 'event-stale-label'}] } }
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
        changed_files: count, labels: labels.map(name => ({ name }))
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
  await new AsyncFunction('github', 'context', script)(github, context);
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
                [switch] $Fork,
                [switch] $Moved,
                [int] $Count = $Files.Count
            )
            $callerJob = $script:caller.jobs['release-labels']
            $fixture = @{
                action = $Action; files = $Files; labels = $Labels; count = $Count
                fork = $Fork.IsPresent; moved = $Moved.IsPresent
                events = $script:caller.on.pull_request.types; workflow = $callerJob.uses
                check = "$($callerJob.name) / $($script:job.name)"
            }
            & $script:module {
                param($Node, $Harness, $Fixture, $Script)
                Invoke-AvmProcess -FilePath $Node -ArgumentList @('-e', $Harness) `
                    -EnvVars @{ AVM_FIXTURE = $Fixture; AVM_SCRIPT = $Script } -IgnoreExitCode
            } $script:node $script:harness (ConvertTo-Json $fixture -Depth 8 -Compress) $script:job.steps[0].with.script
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
}
