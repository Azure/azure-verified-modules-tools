#Requires -Version 7.4

BeforeAll {
    $script:reportRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:reportModule = Import-Module (Join-Path $script:reportRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
    $script:reportPath = Join-Path $script:reportRoot 'scripts' 'workflow-reporting' 'Invoke-AvmWorkflowReport.ps1'

    function Invoke-TestWorkflowReport {
        param(
            [string] $EventName = 'pull_request', [string] $RequireE2e = 'true', [switch] $Preview,
            [long] $RunNumber = 123, [long] $RunAttempt = 1
        )
        $parameters = @{
            Ecosystem = $script:ecosystem
            ResultsJson = ConvertTo-Json -InputObject $script:results -Depth 20
            Event = $script:event
            EventName = $EventName
            RequireE2e = $RequireE2e
            Repository = $script:repository
            SummaryPath = $script:summaryPath
            ServerUrl = 'https://github.com'
            RunId = [string]$RunNumber
            RunNumber = $RunNumber
            RunAttempt = $RunAttempt
            WhatIf = $Preview
        }
        & $script:reportModule {
            param($Path, $Parameters)
            . $Path
            Invoke-AvmWorkflowReport @Parameters
        } $script:reportPath $parameters
    }

    function Set-TestWorkflowSelection {
        param([bool] $Required = $true, [bool] $Authorized = $true, [bool] $Optional = $false, [bool] $HasOptional = $true)
        $outputs = if ($script:ecosystem -ceq 'terraform') { $script:results['discover-examples'].outputs }
        else { $script:results.initialize.outputs }
        if ($script:ecosystem -ceq 'terraform') {
            $outputs.requiredExamples = if ($Required) { '["default"]' } else { '[]' }
            $outputs.optionalExamples = if ($HasOptional) { '["private"]' } else { '[]' }
            $outputs.runRequired = $Authorized.ToString().ToLowerInvariant()
            $outputs.runOptional = $Optional.ToString().ToLowerInvariant()
        }
        else {
            $outputs.hasRequiredModules = $Required.ToString().ToLowerInvariant()
            $outputs.hasOptionalModules = $HasOptional.ToString().ToLowerInvariant()
            $outputs.requiredRequested = $Authorized.ToString().ToLowerInvariant()
            $outputs.optionalRequested = $Optional.ToString().ToLowerInvariant()
        }
        $labels = @(if ($Optional) { @{ name = 'PR: Run All E2E Tests' } }
            elseif ($Authorized) { @{ name = 'PR: Run Required E2E Tests' } })
        $script:event.pull_request.labels = $labels
        $script:api.Labels = $labels
    }
}

Describe 'Shared AVM workflow reporting' {
    Context '<Ecosystem>' -ForEach @(@{ Ecosystem = 'terraform' }, @{ Ecosystem = 'bicep' }) {
        BeforeEach {
            $script:ecosystem = $Ecosystem
            $script:repository = 'Azure/module'
            $script:summaryPath = Join-Path $TestDrive "$([guid]::NewGuid()).md"
            $script:event = @{ pull_request = @{
                    number = 42; head = @{ sha = 'current'; repo = @{ full_name = 'Azure/module' } }; labels = @()
                } }
            $script:results = @{
                bootstrap = @{ result = 'success' }
                subscriptions = @{ result = 'success' }
                'unit-test' = @{ result = 'success' }
                'pr-check' = @{ result = 'success' }
                'integration-test' = @{ result = 'success' }
                'discover-examples' = @{ result = 'success'; outputs = @{} }
                'select-e2e-tests' = @{ result = 'success'; outputs = @{ deploymentMatrix = '[{"Name":"default"}]' } }
                'e2e-test' = @{ result = 'success' }
                initialize = @{ result = 'success'; outputs = @{
                        hasModules = 'true'; requiredErrors = '[]'
                        moduleMatrix = '{"include":[{"modulePath":"avm/res/test/resource"}]}'
                    } }
                check = @{ result = 'success' }
            }
            $script:marker = if ($Ecosystem -ceq 'terraform') { '<!-- avm-terraform-e2e-label -->' }
            else { '<!-- avm-bicep-required-e2e-label-feedback -->' }
            $script:api = @{
                Calls = [Collections.Generic.List[object]]::new()
                Messages = [Collections.Generic.List[string]]::new()
                Comments = @(); SecondPage = @(); Head = 'current'; Labels = @(); Status = 0; TransportFailure = $false
            }
            Mock -ModuleName Avm.Authoring Write-Host { $script:api.Messages.Add([string]$Object) }
            Mock -ModuleName Avm.Authoring Invoke-AvmProcess { throw 'Unexpected subprocess in workflow reporting unit tests.' }
            Mock -ModuleName Avm.Authoring Invoke-AvmGitHubApi {
                param($Endpoint, $Method = 'GET', $Body)
                $test = $script:api
                $test.Calls.Add(@{ Endpoint = $Endpoint; Method = $Method; Body = $Body })
                if ($test.TransportFailure) { throw [InvalidOperationException]::new('Transport failed.') }
                if ($test.Status -ne 0) {
                    $exception = & $script:reportModule { param($Status) [AvmGitHubException]::new('API denied.', $Status) } $test.Status
                    throw $exception
                }
                if ($Endpoint -like '*/pulls/*') { return @{ head = @{ sha = $test.Head }; labels = $test.Labels } }
                if ($Endpoint -like '*comments?*page=2') { return $test.SecondPage }
                if ($Method -ceq 'GET') { return $test.Comments }
                return @{}
            }
            Set-TestWorkflowSelection
        }

        It 'passes successful checks without creating an unnecessary comment' {
            $report = Invoke-TestWorkflowReport
            $report.Passed | Should -BeTrue
            $report.CommentPublished | Should -BeFalse
            @($script:api.Calls | Where-Object Method -NE GET) | Should -HaveCount 0
        }

        It 'blocks merging without authorization when required E2E tests exist, even if non-E2E checks pass' {
            Set-TestWorkflowSelection -Authorized $false
            $script:results['select-e2e-tests'].result = 'skipped'
            $script:results['e2e-test'].result = 'skipped'
            $report = Invoke-TestWorkflowReport
            $report.Passed | Should -BeFalse
            $report.RequiredLabelMissing | Should -BeTrue
            $report.CommentPublished | Should -BeTrue
            $body = $script:api.Calls[-1].Body.body
            $body | Should -Match '`PR: Run Required E2E Tests`'
            $body | Should -Match '`PR: Run All E2E Tests`'
            $body | Should -Match 'required scenarios only'
            $body | Should -Match 'required and optional scenarios'
            $body | Should -Match 'release-branch handoff'
            $body | Should -Match '\[View PR-check run\]'
            $summary = Get-Content -LiteralPath $script:summaryPath -Raw
            $summary | Should -Match 'Required E2E tests must run and pass before merging'
            $summary | Should -Match 'Merging is blocked'
            $summary | Should -Not -Match 'Applicable merge checks passed'
        }

        It 'does not hide non-E2E failures while deployment tests are deferred' {
            Set-TestWorkflowSelection -Required $false -Authorized $false
            if ($Ecosystem -ceq 'terraform') { $script:results['pr-check'].result = 'failure' }
            else { $script:results.check.result = 'failure' }
            (Invoke-TestWorkflowReport).Passed | Should -BeFalse
        }

        It 'refreshes feedback after label removal with required tests present=<Required> and gate pass=<Passed>' -ForEach @(
            @{ Required = $true; Passed = $false }
            @{ Required = $false; Passed = $true }
        ) {
            Set-TestWorkflowSelection -Required $Required -Authorized $false
            $script:event.pull_request.labels = @(@{ name = 'PR: Run All E2E Tests' })
            $script:api.Comments = @(@{ id = 7; user = @{ login = 'github-actions[bot]' }; body = "$script:marker`nFailed E2E" })
            $script:results['select-e2e-tests'].result = 'skipped'
            $script:results['e2e-test'].result = 'skipped'
            $report = Invoke-TestWorkflowReport
            $report.Passed | Should -Be $Passed
            $report.CommentPublished | Should -BeTrue
            $script:api.Calls[-1].Method | Should -BeExactly 'PATCH'
            if ($Required) {
                $script:api.Calls[-1].Body.body | Should -Match 'Merging is blocked: existing required E2E tests must run and pass'
            }
            else {
                $script:api.Calls[-1].Body.body | Should -Match 'absence does not currently block merging'
            }
        }

        It 'updates only bot-owned marked comments and preserves human comments' -ForEach @(
            @{ Login = 'github-actions[bot]'; Expected = 'PATCH' }
            @{ Login = 'contributor'; Expected = 'POST' }
        ) {
            Set-TestWorkflowSelection -Authorized $false
            $script:api.Comments = @(@{ id = 7; user = @{ login = $Login }; body = "$script:marker`nprevious" })
            $null = Invoke-TestWorkflowReport
            $script:api.Calls[-1].Method | Should -BeExactly $Expected
        }

        It 'resolves a prior comment without claiming tests passed when either label is applied' -ForEach @(
            @{ Optional = $false }, @{ Optional = $true }
        ) {
            Set-TestWorkflowSelection -Optional $Optional
            $script:event.pull_request.labels = @()
            $script:api.Comments = @(@{ id = 7; user = @{ login = 'github-actions[bot]' }; body = "$script:marker`nprevious" })
            $null = Invoke-TestWorkflowReport
            $script:api.Calls[-1].Method | Should -BeExactly 'PATCH'
            $script:api.Calls[-1].Body.body | Should -Match 'does not mean validation has passed'
        }

        It 'reports optional-only and absent examples without blocking an otherwise valid gate' -ForEach @(
            @{ HasOptional = $true }, @{ HasOptional = $false }
        ) {
            Set-TestWorkflowSelection -Required $false -Authorized $false -HasOptional $HasOptional
            if ($Ecosystem -ceq 'bicep') {
                $script:results.initialize.outputs.moduleMatrix = '{"include":[{"modulePath":"avm/utl/test/utility"}]}'
            }
            $report = Invoke-TestWorkflowReport
            $report.Passed | Should -BeTrue
            $body = $script:api.Calls[-1].Body.body
            $body | Should -Match 'absence does not currently block merging'
            $body | Should -Match 'no runnable required E2E scenarios'
            $body | Should -Not -Match 'exempt from the required defaults'
            if ($HasOptional) { $body | Should -Match 'selects no tests here' }
            else { $body | Should -Match 'Labels cannot run examples that do not exist' }
        }

        It 'requires selected optional tests to pass rather than treating selection as validation' {
            Set-TestWorkflowSelection -Required $false -Optional $true
            if ($Ecosystem -ceq 'terraform') { $script:results['e2e-test'].result = 'failure' }
            else { $script:results.check.result = 'failure' }
            $report = Invoke-TestWorkflowReport
            $report.Passed | Should -BeFalse
            $script:api.Calls[-1].Body.body | Should -Match 'selection does not mean validation passed'
        }

        It 'rejects failed, cancelled and skipped checks' -ForEach @(
            @{ Result = 'failure' }, @{ Result = 'cancelled' }, @{ Result = 'skipped' }
        ) {
            $jobs = if ($Ecosystem -ceq 'terraform') { @('bootstrap', 'subscriptions', 'unit-test', 'pr-check', 'integration-test') }
            else { @('check') }
            foreach ($job in $jobs) {
                $script:results[$job].result = $Result
                (Invoke-TestWorkflowReport).Passed | Should -BeFalse -Because "$job was $Result"
                $script:results[$job].result = 'success'
            }
        }

        It 'uses exactly one of the Bicep upstream or fork check routes' {
            if ($Ecosystem -cne 'bicep') { return }
            $script:results['check-fork'] = @{ result = 'skipped' }
            (Invoke-TestWorkflowReport).Passed | Should -BeTrue

            $script:results.check.result = 'skipped'
            $script:results['check-fork'].result = 'success'
            (Invoke-TestWorkflowReport).Passed | Should -BeTrue

            $script:results.check.result = 'success'
            (Invoke-TestWorkflowReport).Passed | Should -BeFalse

            $script:results.check.result = 'skipped'
            $script:results['check-fork'].result = 'skipped'
            (Invoke-TestWorkflowReport).Passed | Should -BeFalse
        }

        It 'enforces selected E2E outcomes and initializer coverage errors' -ForEach @(
            @{ Result = 'failure' }, @{ Result = 'cancelled' }, @{ Result = 'skipped' }
        ) {
            if ($Ecosystem -ceq 'terraform') {
                foreach ($job in @('select-e2e-tests', 'e2e-test')) {
                    $script:results[$job].result = $Result
                    (Invoke-TestWorkflowReport).Passed | Should -BeFalse -Because "$job was $Result"
                    $script:results[$job].result = 'success'
                }
                $script:results['select-e2e-tests'].outputs.deploymentMatrix = '[]'
                $script:results['e2e-test'].result = 'skipped'
                (Invoke-TestWorkflowReport).Passed | Should -BeTrue
            }
            else {
                $script:results.initialize.outputs.requiredErrors = '["defaults is ignored"]'
                (Invoke-TestWorkflowReport).Passed | Should -BeFalse
            }
        }

        It 'never calls GitHub for a fork, even with deployment labels' {
            Set-TestWorkflowSelection -Authorized $false
            $script:event.pull_request.head.repo.full_name = 'contributor/module'
            $script:event.pull_request.labels = @(@{ name = 'PR: Run All E2E Tests' })
            if ($Ecosystem -ceq 'terraform') { $script:results['pr-check'].result = 'skipped' }
            else { $script:results.check.result = 'failure' }
            (Invoke-TestWorkflowReport).Passed | Should -BeFalse
            $script:api.Calls | Should -HaveCount 0
            Get-Content -LiteralPath $script:summaryPath -Raw | Should -Match 'release-branch handoff'
        }

        It 'does not mutate comments when the head or labels changed after the event' -ForEach @(
            @{ Change = 'head' }, @{ Change = 'required' }, @{ Change = 'all' }
        ) {
            Set-TestWorkflowSelection -Authorized $false
            if ($Change -ceq 'head') { $script:api.Head = 'newer' }
            elseif ($Change -ceq 'required') { $script:api.Labels = @(@{ name = 'PR: Run Required E2E Tests' }) }
            else { $script:api.Labels = @(@{ name = 'PR: Run All E2E Tests' }) }
            $null = Invoke-TestWorkflowReport
            $script:api.Calls | Should -HaveCount 1
            $script:api.Messages -join "`n" | Should -Match 'Skipped stale'
        }

        It 'paginates comments before deciding whether to create another' {
            Set-TestWorkflowSelection -Authorized $false
            $script:api.Comments = @(1..100 | ForEach-Object { @{ id = $_; user = @{ login = 'contributor' }; body = 'Discussion' } })
            $script:api.SecondPage = @(@{ id = 101; user = @{ login = 'github-actions[bot]' }; body = "$script:marker`nprevious" })
            $null = Invoke-TestWorkflowReport
            $script:api.Calls[-1].Method | Should -BeExactly 'PATCH'
            $script:api.Calls[-1].Endpoint | Should -Match '/comments/101$'
        }

        It 'does not rewrite an unchanged comment on rerun' {
            Set-TestWorkflowSelection -Authorized $false
            $null = Invoke-TestWorkflowReport
            $body = $script:api.Calls[-1].Body.body
            $script:api.Comments = @(@{ id = 7; user = @{ login = 'github-actions[bot]' }; body = $body })
            $script:api.Calls.Clear()
            (Invoke-TestWorkflowReport).CommentPublished | Should -BeFalse
            @($script:api.Calls | Where-Object Method -NE GET) | Should -HaveCount 0
        }

        It 'keeps denied comments visible without changing the existing gate result' -ForEach @(
            @{ Authorized = $true }, @{ Authorized = $false }
        ) {
            Set-TestWorkflowSelection -Authorized $Authorized
            $script:api.Status = 403
            (Invoke-TestWorkflowReport).Passed | Should -Be $Authorized
            Get-Content -LiteralPath $script:summaryPath -Raw | Should -Match 'HTTP 403'
        }

        It 'does not swallow other API or transport errors' -ForEach @(
            @{ Status = 401; Transport = $false }
            @{ Status = 500; Transport = $false }
            @{ Status = 0; Transport = $true }
        ) {
            $script:api.Status = $Status
            $script:api.TransportFailure = $Transport
            $expected = if ($Transport) { '*Transport failed*' } else { '*API denied*' }
            { Invoke-TestWorkflowReport } | Should -Throw $expected
        }

        It 'keeps previews non-writing and never calls the API' {
            $report = Invoke-TestWorkflowReport -Preview
            $report.Passed | Should -BeTrue
            Test-Path -LiteralPath $script:summaryPath | Should -BeFalse
            $script:api.Calls | Should -HaveCount 0
        }

        It 'does not call the comment API for manual runs or unsupported events' {
            (Invoke-TestWorkflowReport -EventName workflow_dispatch).Passed | Should -BeTrue
            (Invoke-TestWorkflowReport -EventName merge_group).Passed | Should -BeFalse
            $script:api.Calls | Should -HaveCount 0
        }

        It 'fails closed on malformed results rather than reporting no required tests' {
            $script:results.Clear()
            { Invoke-TestWorkflowReport } | Should -Throw '*job result*'
        }

        It 'normalizes ecosystem casing without changing its gate policy' {
            $script:ecosystem = $Ecosystem.ToUpperInvariant()
            (Invoke-TestWorkflowReport).Passed | Should -BeTrue
        }

        It 'rejects malformed E2E enforcement flags instead of disabling enforcement' {
            { Invoke-TestWorkflowReport -RequireE2e TRUE } | Should -Throw '*RequireE2e*'
        }

        It 'escapes annotation commands including embedded newlines' {
            & $script:reportModule {
                param($Path)
                . $Path
                Write-AvmReportAnnotation -Level error -Message "Failure 100%`n::notice::spoof"
            } $script:reportPath
            $script:api.Messages[-1] | Should -BeExactly '::error::Failure 100%25%0A::notice::spoof'
        }

        It 'does not resolve feedback after failed discovery or initialization' {
            if ($Ecosystem -ceq 'terraform') { $script:results['discover-examples'].result = 'failure' }
            else { $script:results.initialize.result = 'failure' }
            (Invoke-TestWorkflowReport).Passed | Should -BeFalse
            $script:api.Calls | Should -HaveCount 0
        }

        It 'preserves template, no-module and manual static-only exemptions' {
            if ($Ecosystem -ceq 'terraform') {
                $script:repository = 'Azure/terraform-azurerm-avm-template'
                Set-TestWorkflowSelection -Authorized $false
            }
            else {
                $script:results.initialize.outputs.hasModules = 'false'
                $script:results.check.result = 'skipped'
            }
            (Invoke-TestWorkflowReport).Passed | Should -BeTrue
            $script:api.Calls | Should -HaveCount 0
            if ($Ecosystem -ceq 'bicep') {
                $script:results.initialize.outputs.hasModules = 'true'
                $script:results.check.result = 'success'
                $script:results.initialize.outputs.requiredErrors = '["ignored"]'
                (Invoke-TestWorkflowReport -EventName workflow_dispatch -RequireE2e false).Passed | Should -BeTrue
            }
        }

    }
}

Describe 'Terraform monorepo caller aggregate' {
    BeforeEach {
        $script:ecosystem = 'terraform'
        $script:repository = 'Azure/avm'
        $script:summaryPath = Join-Path $TestDrive "$([guid]::NewGuid()).md"
        $script:event = @{ pull_request = @{
                number = 42; head = @{ sha = 'current'; repo = @{ full_name = 'Azure/avm' } }; labels = @()
            } }
        $script:comments = [Collections.Generic.List[hashtable]]::new()
        $script:liveLabels = @()
        $script:nextId = 0
        $script:concurrentPublish = $false
        Mock -ModuleName Avm.Authoring Invoke-AvmGitHubApi {
            param($Endpoint, $Method = 'GET', $Body)
            if ($Endpoint -eq 'repos/Azure/avm/pulls/42') {
                return @{ head = @{ sha = 'current' }; labels = $script:liveLabels }
            }
            if ($Method -ceq 'GET') { return $script:comments.ToArray() }
            if ($Method -ceq 'POST') {
                $created = @{ id = ++$script:nextId; user = @{ login = 'github-actions[bot]' }; body = $Body.body }
                if ($script:concurrentPublish) {
                    $script:concurrentPublish = $false
                    $script:results.check.result = 'success'
                    $null = Invoke-TestWorkflowReport -RunNumber 101
                }
                $script:comments.Add($created)
                return $created
            }
            if ($Method -ceq 'DELETE') {
                $id = [long]($Endpoint.Split('/')[-1])
                $null = $script:comments.RemoveAll({ param($comment) $comment.id -eq $id })
                return
            }
            throw "Unexpected comment operation: $Method $Endpoint"
        }
        $script:results = @{
            initialize = @{ result = 'success'; outputs = @{
                    hasModules = 'true'; requiredRequested = 'false'; optionalRequested = 'false'
                } }
            check = @{ result = 'failure' }
            'check-fork' = @{ result = 'skipped' }
        }
    }

    It 'keeps one current comment when the <First> run finishes first' -ForEach @(
        @{ First = 'older'; Order = @(100, 101) }
        @{ First = 'newer'; Order = @(101, 100) }
    ) {
        foreach ($run in $Order) {
            $script:results.check.result = if ($run -eq 101) { 'success' } else { 'failure' }
            $report = Invoke-TestWorkflowReport -RunNumber $run
            $report.Passed | Should -Be ($run -eq 101)
            if ($run -eq 100 -and $First -ceq 'older') {
                $script:comments[0].body | Should -Match 'PR: Run Required E2E Tests'
            }
        }
        $script:comments | Should -HaveCount 1
        $script:comments[0].body | Should -Match 'Applicable module checks passed'
        $script:comments[0].body | Should -Match '/actions/runs/101'
    }

    It 'does not mutate a newer comment when an older write races with it' {
        $script:concurrentPublish = $true
        $report = Invoke-TestWorkflowReport -RunNumber 100
        $report.Passed | Should -BeFalse
        $report.CommentPublished | Should -BeFalse
        $script:comments | Should -HaveCount 1
        $script:comments[0].body | Should -Match 'Applicable module checks passed'
        $script:comments[0].body | Should -Match '/actions/runs/101'
    }

    It 'keeps the latest attempt when an earlier attempt of the same run reports last' {
        $script:results.check.result = 'success'
        (Invoke-TestWorkflowReport -RunNumber 100 -RunAttempt 2).CommentPublished | Should -BeTrue
        $script:results.check.result = 'failure'
        (Invoke-TestWorkflowReport -RunNumber 100 -RunAttempt 1).CommentPublished | Should -BeFalse
        $script:comments | Should -HaveCount 1
        $script:comments[0].body | Should -Match 'Applicable module checks passed'
    }

    It 'replaces older passing feedback when the current initializer fails before reading E2E labels' {
        $script:liveLabels = @(@{ name = 'PR: Run Required E2E Tests' })
        $script:results.initialize.outputs.requiredRequested = 'true'
        $script:results.check.result = 'success'
        (Invoke-TestWorkflowReport -RunNumber 100).CommentPublished | Should -BeTrue
        $script:comments[0].body | Should -Match 'Applicable module checks passed'

        $script:results.initialize = @{ result = 'failure'; outputs = @{} }
        $script:results.check.result = 'skipped'
        $report = Invoke-TestWorkflowReport -RunNumber 101
        $report.Passed | Should -BeFalse
        $report.CommentPublished | Should -BeTrue
        $script:comments | Should -HaveCount 1
        $script:comments[0].body | Should -Match 'Terraform initialization did not succeed'
        $script:comments[0].body | Should -Not -Match 'Applicable module checks passed'
    }

    It 'reports <Case> as passed=<Passed> without requiring shard E2E outputs' -ForEach @(
        @{ Case = 'a deliberate empty selection'; Init = 'success'; Modules = 'false'; Check = 'skipped'; Fork = 'skipped'; Passed = $true }
        @{ Case = 'a successful module matrix'; Init = 'success'; Modules = 'true'; Check = 'success'; Fork = 'skipped'; Passed = $true }
        @{ Case = 'a failed initializer'; Init = 'failure'; Modules = ''; Check = 'skipped'; Fork = 'skipped'; Passed = $false }
        @{ Case = 'a failed module shard'; Init = 'success'; Modules = 'true'; Check = 'failure'; Fork = 'skipped'; Passed = $false }
        @{ Case = 'a cancelled module matrix'; Init = 'success'; Modules = 'true'; Check = 'cancelled'; Fork = 'skipped'; Passed = $false }
        @{ Case = 'two active routes'; Init = 'success'; Modules = 'true'; Check = 'success'; Fork = 'success'; Passed = $false }
        @{ Case = 'an unexpected matrix'; Init = 'success'; Modules = 'false'; Check = 'success'; Fork = 'skipped'; Passed = $false }
    ) {
        $script:ecosystem = 'terraform'
        $script:repository = 'Azure/avm'
        $script:event = @{}
        $script:summaryPath = Join-Path $TestDrive "$([guid]::NewGuid()).md"
        $script:results = @{
            initialize = @{ result = $Init; outputs = @{ hasModules = $Modules } }
            check = @{ result = $Check }
            'check-fork' = @{ result = $Fork }
        }
        $result = Invoke-TestWorkflowReport -EventName workflow_dispatch
        $result.Passed | Should -Be $Passed
        $result.RequiredLabelMissing | Should -BeFalse
    }
}

Describe 'Upgrade test report action' {
    BeforeAll {
        Import-Module powershell-yaml -ErrorAction Stop
        $script:upgradeActionPath = Join-Path $script:reportRoot '.github' 'actions' 'report-upgrade-tests'
        $script:upgradeAction = Get-Content -LiteralPath (Join-Path $script:upgradeActionPath 'action.yml') -Raw | ConvertFrom-Yaml
        $script:upgradeScript = [scriptblock]::Create($script:upgradeAction.runs.steps[-1].run)

        function Add-TestUpgradeArtifact {
            param([string] $Module, [string] $Examples, [hashtable] $Reports = @{})
            $results = New-Item -ItemType Directory -Path (Join-Path $env:REPORT_ARTIFACTS $Module)
            [IO.File]::WriteAllText((Join-Path $results 'examples.json'), $Examples)
            foreach ($example in $Reports.Keys) {
                [IO.File]::WriteAllText((Join-Path $results "$example.md"), $Reports[$example])
            }
        }
    }

    BeforeEach {
        $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $settings = @{
            GITHUB_ACTION_PATH = $script:upgradeActionPath; GITHUB_REPOSITORY = 'Azure/avm'
            GITHUB_EVENT_PATH = Join-Path $fixture 'event.json'; GITHUB_STEP_SUMMARY = Join-Path $fixture 'summary.md'
            GITHUB_SERVER_URL = 'https://github.com'; GITHUB_RUN_ID = '9'; GITHUB_RUN_NUMBER = '100'; GITHUB_RUN_ATTEMPT = '1'
            REPORT_ARTIFACTS = Join-Path $fixture 'artifacts'
            REPORT_MODULES = '{"include":[{"moduleId":"avm-res-a-b","modulePath":"tf/res/a/b"}]}'
        }
        $script:upgradeEnvironment = @{}
        foreach ($name in $settings.Keys) {
            $script:upgradeEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $settings[$name], 'Process')
        }
        $null = New-Item -ItemType Directory -Path $env:REPORT_ARTIFACTS
        $script:upgradeHead = 'a' * 40
        ConvertTo-Json -Depth 4 @{ pull_request = @{ number = 42; head = @{ sha = $script:upgradeHead } } } |
            Set-Content -LiteralPath $env:GITHUB_EVENT_PATH
        $script:upgradeComments = [Collections.Generic.List[hashtable]]::new()
        Mock -ModuleName Avm.Authoring Invoke-AvmGitHubApi {
            param($Endpoint, $Method = 'GET', $Body)
            if ($Endpoint -ceq 'repos/Azure/avm/pulls/42') { return @{ head = @{ sha = $script:upgradeHead } } }
            if ($Method -ceq 'GET') { return $script:upgradeComments.ToArray() }
            if ($Method -ceq 'POST') {
                $created = @{ id = 100 + $script:upgradeComments.Count; user = @{ login = 'github-actions[bot]' }; body = $Body.body }
                $script:upgradeComments.Add($created)
                return $created
            }
            if ($Method -ceq 'DELETE') {
                $deletedId = [long]($Endpoint.Split('/')[-1])
                $null = $script:upgradeComments.RemoveAll({ param($comment) $comment.id -eq $deletedId })
                return
            }
            throw "Unexpected comment operation: $Method $Endpoint"
        }
    }

    AfterEach {
        foreach ($name in $script:upgradeEnvironment.Keys) {
            $value = $script:upgradeEnvironment[$name]
            [Environment]::SetEnvironmentVariable($name, ($null -eq $value ? [NullString]::Value : $value), 'Process')
        }
    }

    It 'runs trusted action source without a checkout or expression interpolation' {
        $script:upgradeAction.runs.steps | Should -HaveCount 2
        $download = $script:upgradeAction.runs.steps[0]
        $download.uses | Should -Match '^actions/download-artifact@[0-9a-f]{40}$'
        # Without merging, the action drops the artifact's folder when only one artifact matches.
        $download.with.'merge-multiple' | Should -BeTrue
        $publish = $script:upgradeAction.runs.steps[1]
        $publish.run | Should -Not -Match '\$\{\{|checkout|GITHUB_WORKSPACE'
        $publish.env.REPORT_MODULES | Should -BeExactly '${{ inputs.modules }}'
        $publish.env.REPORT_ARTIFACTS | Should -BeExactly $download.with.path
        $publish.env.GH_TOKEN | Should -BeExactly '${{ inputs.token }}'
    }

    It 'covers every module in one comment and never shows a missing result as a pass' {
        $env:REPORT_MODULES = '{"include":[{"moduleId":"avm-res-a-b","modulePath":"tf/res/a/b"},{"moduleId":"avm-ptn-new","modulePath":"tf/ptn/new"},{"moduleId":"avm-utl-lost","modulePath":"tf/utl/lost"}]}'
        Add-TestUpgradeArtifact -Module 'avm-res-a-b' -Examples '["default","complete"]' -Reports @{ default = "### Upgrade test ``default``: PASS`n`nNo changes.`n" }
        Add-TestUpgradeArtifact -Module 'avm-ptn-new' -Examples '[]'
        & $script:upgradeScript

        $script:upgradeComments | Should -HaveCount 1
        $body = $script:upgradeComments[0].body
        $expected = @(
            '## Upgrade test results for `aaaaaaa`'
            "### ``tf/res/a/b`` upgrade test ``default``: PASS`n`nNo changes."
            '### `tf/res/a/b` upgrade test `complete`: NO REPORT'
            '### `tf/ptn/new` upgrade test: NOT RUN'
            '### `tf/utl/lost` upgrade test: NOT RUN'
            '[View the run](https://github.com/Azure/avm/actions/runs/9)'
        )
        $position = -1
        foreach ($text in $expected) {
            $next = $body.IndexOf($text, [StringComparison]::Ordinal)
            $next | Should -BeGreaterThan $position -Because $text
            $position = $next
        }
        ([regex]::Matches($body, ': PASS')).Count | Should -Be 1
    }

    It 'keeps report text from notifying people' {
        $env:REPORT_MODULES = '{"include":[{"moduleId":"avm-res-a-b"}]}'
        Add-TestUpgradeArtifact -Module 'avm-res-a-b' -Examples '["default"]' -Reports @{
            default = "### Upgrade test ``default``: PASS`n`nAsk @someone, **@bold**, _@slanted_, >@quoted, &#64;number, &#064;padded, &#x40;hex and &commat;named; mail a.user@example.com.`n"
        }
        & $script:upgradeScript
        $body = $script:upgradeComments[0].body
        $body | Should -Match '(?m)^### Upgrade test `default`: PASS$'
        $body | Should -Not -Match '(?<![A-Za-z0-9])@(?=[A-Za-z0-9])|&#|&commat;'
        ([regex]::Matches($body, "@$([char]0x200B)")).Count | Should -Be 8
        $body | Should -Match 'a\.user@example\.com'
    }

    It 'replaces its own earlier comment and leaves every other comment alone' {
        $order = '{0:D19}.{1:D19}' -f 99, 1
        $script:upgradeComments.Add(@{ id = 1; user = @{ login = 'github-actions[bot]' }; body = "<!-- avm-terraform-upgrade-test: $order -->`n`nold" })
        $script:upgradeComments.Add(@{ id = 2; user = @{ login = 'github-actions[bot]' }; body = "<!-- avm-terraform-monorepo-e2e-label: $order -->`n`ne2e" })
        $script:upgradeComments.Add(@{ id = 3; user = @{ login = 'someone' }; body = "<!-- avm-terraform-upgrade-test: $order -->`n`nquoted" })
        Add-TestUpgradeArtifact -Module 'avm-res-a-b' -Examples '[]'
        & $script:upgradeScript
        $script:upgradeComments.id | Should -Be @(2, 3, 103)
    }

    It 'falls back to the result lines when the reports exceed the comment limit' {
        Add-TestUpgradeArtifact -Module 'avm-res-a-b' -Examples '["default","complete"]' -Reports @{
            default = "### Upgrade test ``default``: FAIL`n`n$('x' * 40000)"; complete = "### Upgrade test ``complete``: PASS`n`n$('x' * 40000)"
        }
        & $script:upgradeScript
        $body = $script:upgradeComments[0].body
        $body.Length | Should -BeLessThan 1000
        $body | Should -Match '- `tf/res/a/b` upgrade test `default`: FAIL\n- `tf/res/a/b` upgrade test `complete`: PASS\n'
    }

    It 'does not post results for a commit that is no longer the pull request head' {
        Add-TestUpgradeArtifact -Module 'avm-res-a-b' -Examples '[]'
        $script:upgradeHead = 'b' * 40
        & $script:upgradeScript
        $script:upgradeComments | Should -HaveCount 0
        Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw | Should -Match 'moved on from `aaaaaaa`'
    }

    It 'fails without a pull request to report on instead of dropping the results' {
        Set-Content -LiteralPath $env:GITHUB_EVENT_PATH -Value '{"inputs":{}}'
        Add-TestUpgradeArtifact -Module 'avm-res-a-b' -Examples '[]'
        { & $script:upgradeScript } | Should -Throw '*need the pull request that requested them*'
        $script:upgradeComments | Should -HaveCount 0
    }

    It 'rejects names that could leave the artifact directory: <Module>, <Examples>' -ForEach @(
        @{ Module = '../avm-res-a-b'; Examples = '[]' }
        @{ Module = 'avm-res-a-b'; Examples = '["../default"]' }
        @{ Module = 'avm-res-a-b'; Examples = '{"name":"default"}' }
    ) {
        $env:REPORT_MODULES = ConvertTo-Json -Compress -Depth 4 @{ include = @(@{ moduleId = $Module }) }
        Add-TestUpgradeArtifact -Module 'avm-res-a-b' -Examples $Examples
        { & $script:upgradeScript } | Should -Throw -ExceptionType ([IO.InvalidDataException])
        $script:upgradeComments | Should -HaveCount 0
    }
}

Describe 'Shared reporting action trust boundary' {
    BeforeAll {
        Import-Module powershell-yaml -ErrorAction Stop
        $script:reportActionPath = Join-Path $script:reportRoot '.github' 'actions' 'report-check-status'
        $script:reportAction = Get-Content -LiteralPath (Join-Path $script:reportActionPath 'action.yml') -Raw | ConvertFrom-Yaml
    }

    It 'loads the implementation from trusted action source without a checkout or expression interpolation' {
        $step = $script:reportAction.runs.steps[0]
        @($script:reportAction.runs.steps) | Should -HaveCount 1
        $step.shell | Should -BeExactly pwsh
        $step.run | Should -Match '\$env:GITHUB_ACTION_PATH'
        $step.run | Should -Match 'Avm\.Authoring\.psd1'
        $step.run | Should -Match 'Invoke-AvmWorkflowReport\.ps1'
        $step.run | Should -Not -Match '\$\{\{|checkout|GITHUB_WORKSPACE'
        $step.env.REPORT_RESULTS | Should -BeExactly '${{ inputs.results }}'
        $step.env.GH_TOKEN | Should -BeExactly '${{ inputs.token }}'
    }

    It 'returns the actual gate exit status from its source action runner' -ForEach @(
        @{ Status = 'success'; ExpectedExitCode = 0 }
        @{ Status = 'failure'; ExpectedExitCode = 1 }
    ) {
        $runner = Join-Path $TestDrive "$([guid]::NewGuid()).ps1"
        $summary = Join-Path $TestDrive "$([guid]::NewGuid()).md"
        [IO.File]::WriteAllText($runner, $script:reportAction.runs.steps[0].run, [Text.UTF8Encoding]::new($false))
        $needs = @{}
        foreach ($job in @('bootstrap', 'subscriptions', 'unit-test', 'pr-check', 'integration-test',
                'discover-examples', 'select-e2e-tests', 'e2e-test')) {
            $needs[$job] = @{ result = 'success' }
        }
        $needs['pr-check'].result = $Status
        $environment = @{
            REPORT_ECOSYSTEM = 'terraform'; REPORT_RESULTS = (ConvertTo-Json $needs -Depth 10); REPORT_REQUIRE_E2E = 'true'
            GITHUB_ACTION_PATH = $script:reportActionPath; GITHUB_EVENT_NAME = 'workflow_dispatch'
            GITHUB_REPOSITORY = 'Azure/terraform-azurerm-avm-template'; GITHUB_STEP_SUMMARY = $summary
            GITHUB_SERVER_URL = 'https://github.com'; GITHUB_RUN_ID = '123'; GH_TOKEN = $null; GITHUB_TOKEN = $null
        }
        $process = & $script:reportModule {
            param($Executable, $Runner, $Environment)
            Invoke-AvmProcess -FilePath $Executable -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $Runner) `
                -EnvVars $Environment -IgnoreExitCode -Label 'Shared reporting action fixture'
        } (Get-Command pwsh -ErrorAction Stop).Source $runner $environment
        $process.ExitCode | Should -Be $ExpectedExitCode -Because $process.StdErr
        Get-Content -LiteralPath $summary -Raw | Should -Match 'terraform check status'
    }
}
