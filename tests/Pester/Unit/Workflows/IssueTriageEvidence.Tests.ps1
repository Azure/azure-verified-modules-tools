#Requires -Version 7.4

BeforeAll {
    $script:issueTriageRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..' '..')).Path
    $script:issueTriageModule = Import-Module (Join-Path $script:issueTriageRoot 'src' 'Avm.Authoring' 'Avm.Authoring.psd1') -PassThru
    . $script:issueTriageModule {
        param($Path)
        . $Path
    } (Join-Path $script:issueTriageRoot 'scripts' 'issue-triage' 'Invoke-AvmIssueTriageEvidence.ps1')

    function Set-TestTriageRoute {
        param([hashtable[]] $Routes)
        & $script:issueTriageModule {
            param($Routes)
            $script:issueTriageRoutes = $Routes
            $script:issueTriageCalls = [Collections.Generic.List[string]]::new()
        } $Routes
    }

    function Get-TestTriageCall {
        & $script:issueTriageModule { , $script:issueTriageCalls.ToArray() }
    }

    function New-TestTriageFile {
        param([string] $Root, [string] $Path, [string] $Content = '')
        $full = Join-Path $Root $Path
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $full)
        [IO.File]::WriteAllText($full, $Content, [Text.UTF8Encoding]::new($false))
    }

    function Read-TestTriageJson {
        param([string] $Path)
        Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
    }
}

Describe 'Issue triage evidence' {
    BeforeEach {
        Mock -ModuleName Avm.Authoring Write-Host {}
        Mock -ModuleName Avm.Authoring Start-Sleep {}
        Mock -ModuleName Avm.Authoring Invoke-AvmProcess { throw 'Unexpected subprocess in issue triage unit tests.' }
        Mock -ModuleName Avm.Authoring Invoke-AvmIssueTriageGitHubCli {
            $joined = $ArgumentList -join ' '
            $state = & (Get-Module Avm.Authoring) { @{ Routes = $script:issueTriageRoutes; Calls = $script:issueTriageCalls } }
            $state.Calls.Add($joined)
            foreach ($route in $state.Routes) {
                if ($joined -match $route.Pattern) {
                    return , (& (Get-Module Avm.Authoring) { param($Json) ConvertFrom-AvmIssueTriageJson -Json $Json } (ConvertTo-Json -InputObject $route.Response -Depth 30 -Compress))
                }
            }
            throw "gh: Not Found (HTTP 404) for $joined"
        }
        Set-TestTriageRoute -Routes @()
        $script:output = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:workspace = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:output, $script:workspace
    }

    Describe 'Issue triage jq-compatible primitives' {
        It 'serializes JSON with jq indentation, escaping, and key order' {
            InModuleScope Avm.Authoring {
                $value = [ordered]@{ a = @(); b = [ordered]@{}; c = "x$([char]0x1b)y$([char]0x7f)é"; d = @(1, [ordered]@{ e = $null }) }
                ConvertTo-AvmIssueTriageJson -InputObject $value | Should -BeExactly (@(
                        '{', '  "a": [],', '  "b": {},', '  "c": "x\u001by\u007fé",', '  "d": [', '    1,', '    {', '      "e": null',
                        '    }', '  ]', '}') -join "`n")
                ConvertTo-AvmIssueTriageJson -InputObject ([ordered]@{ b = 1; a = $true }) -Compress -SortKeys | Should -BeExactly '{"a":true,"b":1}'
            }
        }

        It 'tokenizes text like the workflow tokenizer' {
            InModuleScope Avm.Authoring {
                $configuration = Get-AvmIssueTriageConfiguration
                $tokens = Get-AvmIssueTriageLexicalToken -Text 'Role_Assignments fail for Storage-Accounts; class glass with module' -StopWordSet $configuration['StopWordSet']
                $tokens | Should -Be @('account', 'assignment', 'class', 'fail', 'glass', 'role', 'role_assignment', 'storage')
            }
        }

        It 'sorts versions like sort -V' {
            InModuleScope Avm.Authoring {
                $sorted = Get-AvmIssueTriageSortedVersion -InputObject @('0.10.0', '1.10', '0.9.1', '1.2', '0.4.0')
                $sorted | Should -Be @('0.4.0', '0.9.1', '0.10.0', '1.2', '1.10')
            }
        }

        It 'reads the first answer under an issue form heading' {
            InModuleScope Avm.Authoring {
                $body = "### Module Name`n`n  avm/res/a/b  `n### Version`n`n_No response_`n"
                Get-AvmIssueTriageFormField -Body $body -Heading '### Module Name' | Should -BeExactly 'avm/res/a/b'
                Get-AvmIssueTriageFormField -Body $body -Heading '### Version' | Should -BeExactly ''
                Get-AvmIssueTriageFormField -Body "### Empty`n### Next`nvalue" -Heading '### Empty' | Should -BeExactly ''
            }
        }

        It 'derives short title-pair and remedy queries for duplicate search' {
            InModuleScope Avm.Authoring {
                $configuration = Get-AvmIssueTriageConfiguration
                $queries = Get-AvmIssueTriageDuplicateQuery -Title 'Diagnostic settings missing for private endpoints' -StopWordSet $configuration['StopWordSet'] -Configuration $configuration
                $queries | Should -Be @(
                    'diagnostic allow', 'diagnostic custom', 'diagnostic endpoint', 'diagnostic missing', 'diagnostic private',
                    'diagnostic support', 'endpoint missing', 'endpoint private', 'missing private')
            }
        }
    }

    Describe 'Issue triage module scope' {
        It 'resolves the module, child, and local evidence and renders the public scope line' {
            $files = @{
                'avm/res/storage/account/main.bicep'                            = "x 'br/public:avm/utl/types/avm-common-types:0.10.0'`ny 'br/public:avm/utl/types/avm-common-types:0.5.1'"
                'avm/res/storage/account/blob/main.bicep'                       = "z 'br/public:avm/utl/types/avm-common-types:0.5.1'"
                'avm/res/storage/account/tests/e2e/defaults/main.test.bicep'    = ''
                'avm/res/storage/account/tests/e2e/waf-aligned/main.test.bicep' = ''
                'avm/res/storage/account/metadata.json'                         = '{"owners":["alice",3,"bob"]}'
                'avm/res/storage/account/version.json'                          = '{"version":"0.4"}'
                'avm/ptn/app/web/main.bicep'                                    = "targetScope = 'resourceGroup'`nmodule s 'br/public:avm/res/storage/account:0.4.1' = {}"
                'avm/ptn/app/web/tests/e2e/defaults/main.test.bicep'            = "module s 'br/public:avm/res/storage/account:0.4.0' = {}"
            }
            foreach ($path in $files.Keys) { New-TestTriageFile -Root $script:workspace -Path $path -Content $files[$path] }
            Set-TestTriageRoute -Routes @(
                @{ Pattern = 'repos/Azure/repo/issues/42$'; Response = @{
                        title = 'Blob fails in avm/res/storage/account/blob'
                        body  = "### Module Name`n`navm/res/storage/account/blob`n`n### (Optional) Module Version`n`n0.4.0 <script>`n`n### Description`n`nSee avm.ptn.app.web too."
                    } 
                }
                @{ Pattern = 'matching-refs/tags/avm/res/storage/account/$'; Response = @(, @(
                            @{ ref = 'refs/tags/avm/res/storage/account/0.4.0' }, @{ ref = 'refs/tags/avm/res/storage/account/0.10.0' },
                            @{ ref = 'refs/tags/avm/res/storage/account/0.9.1' }, @{ ref = 'refs/tags/avm/res/storage/account/blob/0.1.0' })) 
                }
                @{ Pattern = 'matching-refs/tags/avm/res/storage/account/blob/$'; Response = @(, @(
                            @{ ref = 'refs/tags/avm/res/storage/account/blob/0.2.0' }, @{ ref = 'refs/tags/avm/res/storage/account/blob/0.1.0' })) 
                }
            )

            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output; Workspace = $script:workspace } {
                param($Output, $Workspace)
                Save-AvmIssueTriageModuleScope -Repository Azure/repo -IssueNumber 42 -WorkspacePath $Workspace -OutputDirectory $Output -Configuration (Get-AvmIssueTriageConfiguration) -Cache @{}
            }

            (Get-Content -LiteralPath (Join-Path $script:output 'triage-module-scope.md') -Raw) | Should -BeExactly (
                '- **Module scope:** `avm/res/storage/account` (child `avm/res/storage/account/blob`), from the Module Name field. ' +
                '`version.json`: 0.4; latest published: 0.10.0; reported: 0.4.0 script; 1 child module(s), 2 E2E scenario(s), ' +
                "1 pinned reference(s) from other modules. Also mentioned: ``avm/ptn/app/web``.`n")
            $scope = Read-TestTriageJson (Join-Path $script:output 'module-scope.json')
            $scope.child_latest_published_version | Should -BeExactly '0.2.0'
            $scope.owners | Should -Be @('alice', 'bob')
            $scope.avm_common_types_versions | Should -Be @('0.5.1', '0.10.0')
            $scope.source_files | Should -Be @('avm/res/storage/account/blob/main.bicep', 'avm/res/storage/account/main.bicep')
            $scope.consumers.pins[0].file | Should -BeExactly 'avm/ptn/app/web/main.bicep'
            $scope.consumers.pins[0].line | Should -Be 2
            $scope.consumers.pins[0].version | Should -BeExactly '0.4.1'
        }

        It 'falls back to repository-wide evidence when the issue names no existing module' {
            Set-TestTriageRoute -Routes @(@{ Pattern = 'repos/Azure/repo/issues/42$'; Response = @{ title = 'Bug in avm/res/missing/thing'; body = $null } })
            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output; Workspace = $script:workspace } {
                param($Output, $Workspace)
                Save-AvmIssueTriageModuleScope -Repository Azure/repo -IssueNumber 42 -WorkspacePath $Workspace -OutputDirectory $Output -Configuration (Get-AvmIssueTriageConfiguration) -Cache @{}
            }
            $scope = Read-TestTriageJson (Join-Path $script:output 'module-scope.json')
            $scope.resolved | Should -BeFalse
            $scope.mentioned_modules[0].resolved | Should -BeNullOrEmpty
            (Get-Content -LiteralPath (Join-Path $script:output 'triage-module-scope.md') -Raw) | Should -BeExactly (
                "- **Module scope:** not resolved (no existing avm/res, avm/ptn, or avm/utl module path in the issue). " +
                "Duplicate, PR, and release evidence fell back to repository-wide searches.`n")
        }
    }

    Describe 'Issue triage PR candidate evidence' {
        It 'merges every PR source, partitions required inspection, and renders the screening status' {
            New-TestTriageFile -Root $script:output -Path 'module-scope.json' -Content '{"resolved":true,"module_path":"avm/res/storage/account"}'
            $pr = { param($Number, $Title, $Body = '', $Commits = @()) @{
                    number = $Number; title = $Title; url = "https://github.com/Azure/repo/pull/$Number"; state = 'OPEN'; isDraft = $false
                    merged = $false; body = $Body; updatedAt = '2026-02-01T00:00:00Z'
                    commits = @{ pageInfo = @{ hasNextPage = $false; endCursor = 'c' }; nodes = @($Commits | ForEach-Object { @{ commit = @{ oid = 'abc'; message = $_ } } }) }
                } }
            $search = @(, @{ total_count = 1; items = @(@{ number = 60; title = 'Refs #42 cleanup'; html_url = 'u60'; state = 'closed'; pull_request = @{ merged_at = 'x' }; body = '' }) })
            Set-TestTriageRoute -Routes @(
                @{ Pattern = 'repos/Azure/repo/issues/42$'; Response = @{ title = 'Storage account blob retention fails'; body = "### Description`nRetention ignored"; created_at = '2026-01-10T00:00:00Z' } }
                @{ Pattern = 'issues/42/timeline'; Response = @(, @(
                            @{ event = 'cross-referenced'; source = @{ issue = @{ number = 50; title = 'fix: retention'; html_url = 'u50'; state = 'open'; draft = $false
                                        repository_url = 'https://api.github.com/repos/Azure/repo'; pull_request = @{ merged_at = $null }; body = 'Fixes #42' 
                                    } 
                                } 
                            }
                            @{ event = 'cross-referenced'; source = @{ issue = @{ number = 51; repository_url = 'https://api.github.com/repos/Other/repo'; pull_request = @{} } } })) 
                }
                @{ Pattern = 'states: \[OPEN, CLOSED, MERGED\]'; Response = @{ data = @{ repository = @{ pullRequests = @{
                                    pageInfo = @{ hasNextPage = $false; endCursor = $null }
                                    nodes    = @((& $pr 60 'Refs #42 cleanup'), (& $pr 61 'Other' 'see #420' @('fix: closes #42')), (& $pr 62 'More' '' @('mention #42 here')))
                                } 
                            } 
                        } 
                    } 
                }
                @{ Pattern = 'states: \[OPEN\]'; Response = @(, @{ data = @{ repository = @{ pullRequests = @{ pageInfo = @{ hasNextPage = $false }; nodes = @(
                                            @{ number = 70; title = 'Storage blob retention policy'; url = 'u70'; state = 'OPEN'; isDraft = $false; merged = $false; body = ''
                                                files = @{ pageInfo = @{ hasNextPage = $false }; nodes = @(@{ path = 'avm/res/storage/account/main.bicep' }) } 
                                            }
                                            @{ number = 71; title = 'Unrelated'; url = 'u71'; state = 'OPEN'; isDraft = $false; merged = $false; body = ''
                                                files = @{ pageInfo = @{ hasNextPage = $false }; nodes = @(@{ path = 'avm/res/other/thing/main.bicep' }) } 
                                            }) 
                                    } 
                                } 
                            } 
                        }) 
                }
                @{ Pattern = 'defaultBranchRef'; Response = @{ data = @{ repository = @{ defaultBranchRef = @{ name = 'main'; target = @{ history = @{ nodes = @(
                                                @{ associatedPullRequests = @{ nodes = @(@{ number = 80; title = 'chore: bump version'; url = 'u80'; state = 'MERGED'; isDraft = $false
                                                                merged = $true; mergedAt = '2026-01-05T00:00:00Z'; baseRefName = 'main'; body = ''
                                                                files = @{ pageInfo = @{ hasNextPage = $false }; nodes = @(@{ path = 'avm/res/storage/account/main.bicep' }) } 
                                                            }) 
                                                    } 
                                                }) 
                                        } 
                                    } 
                                } 
                            } 
                        } 
                    } 
                }
                @{ Pattern = 'search/issues'; Response = $search }
            )

            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output } {
                param($Output)
                Save-AvmIssueTriagePullRequestEvidence -Repository Azure/repo -IssueNumber 42 -OutputDirectory $Output -Configuration (Get-AvmIssueTriageConfiguration) -Cache @{}
                Save-AvmIssueTriageEvidenceBlock -OutputDirectory $Output -Configuration (Get-AvmIssueTriageConfiguration)
            }

            $status = Read-TestTriageJson (Join-Path $script:output 'pr-candidate-status.json')
            $status.complete | Should -BeTrue
            $status.exact_required_inspection_numbers | Should -Be @(60)
            $status.timeline_required_inspection_numbers | Should -Be @(50)
            $status.commit_required_inspection_numbers | Should -Be @(61, 62)
            $index = Read-TestTriageJson (Join-Path $script:output 'pr-candidate-screening-index.json')
            $index.open_inventory_screening.number | Should -Be @(70, 80)
            ($index.required_inspection | Where-Object number -EQ 60).sources | Should -Be @('issue_number_search_comment', 'issue_number_search_title')
            (Get-Content -LiteralPath (Join-Path $script:output 'triage-screening-status.md') -Raw) | Should -BeExactly (
                '- **PR-evidence and screening status:** `candidate_count`: 6, `open_inventory_count`: 1 (of 2 open PRs, scoped to `avm/res/storage/account`), ' +
                '`merged_inventory_count`: 1, `required_inspection_count`: 4. Required inspection: `#50`, `#60`, `#61`, `#62`. ' +
                "Lexically plausible (full inspection mandatory): ``#70``. Direct status/index parses succeeded and all count/inspection invariants passed.`n")
            (Get-Content -LiteralPath (Join-Path $script:output 'pr-evidence-validation.json') -Raw) | Should -BeExactly "{`"valid`":true}`n"
        }
    }

    Describe 'Issue triage fail-safe contracts' {
        It 'keeps every conservative contract when every GitHub lookup fails' {
            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output; Workspace = $script:workspace } {
                param($Output, $Workspace)
                Invoke-AvmIssueTriageEvidence -Ecosystem bicep -Repository Azure/repo -IssueNumber 42 -WorkspacePath $Workspace -OutputDirectory $Output -DefaultBranch main
            }
            $read = { param($Name) Get-Content -LiteralPath (Join-Path $script:output $Name) -Raw }
            & $read 'repo-labels.json' | Should -BeExactly "[]`n"
            & $read 'issue-type.txt' | Should -BeExactly "UNKNOWN`n"
            & $read 'issue-state.json' | Should -BeExactly "{`"loaded`":false,`"state`":`"unknown`",`"state_reason`":null,`"closed_at`":null,`"closed_by`":null}`n"
            & $read 'issue-state-history.json' | Should -BeExactly "{`"loaded`":false,`"events`":[]}`n"
            (Read-TestTriageJson (Join-Path $script:output 'module-scope.json')).reason | Should -BeExactly 'issue metadata unavailable'
            $status = Read-TestTriageJson (Join-Path $script:output 'pr-candidate-status.json')
            $status.complete | Should -BeFalse
            $status.errors | Should -Contain 'issue metadata: gh api fetch failed for issue #42'
            (Read-TestTriageJson (Join-Path $script:output 'issue-candidate-index.json')).complete | Should -BeFalse
            & $read 'triage-audit-block.md' | Should -BeLike '- Prefetched duplicate searches: the deterministic duplicate index did not load*'
            & $read 'triage-screening-status.md' | Should -BeLike '- **PR-evidence and screening status:** the deterministic PR evidence contracts did not pass*'
            & $read 'pr-evidence-validation.json' | Should -BeExactly "{`"valid`":false}`n"
            $release = Read-TestTriageJson (Join-Path $script:output 'release-status.json')
            $release.loaded | Should -BeFalse
            $release.reason | Should -BeExactly 'incomplete_pr_evidence'
        }

        It 'rejects an invalid issue number without calling GitHub for issue data' {
            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output; Workspace = $script:workspace } {
                param($Output, $Workspace)
                Invoke-AvmIssueTriageEvidence -Ecosystem bicep -Repository Azure/repo -IssueNumber '1; rm -rf /' -WorkspacePath $Workspace -OutputDirectory $Output
            }
            @(Get-TestTriageCall | Where-Object { $_ -notmatch '/labels\?' }) | Should -BeNullOrEmpty
            (Read-TestTriageJson (Join-Path $script:output 'pr-candidate-status.json')).errors | Should -Be @('invalid repository or issue number')
            (Read-TestTriageJson (Join-Path $script:output 'issue-candidate-index.json')).issue_number | Should -BeExactly '1; rm -rf /'
            (Read-TestTriageJson (Join-Path $script:output 'module-scope.json')).reason | Should -BeExactly 'invalid issue number'
        }

        It 'renders the duplicate fallback when the index recorded errors' {
            New-TestTriageFile -Root $script:output -Path 'issue-candidate-index.json' -Content (
                '{"version":1,"loaded":true,"complete":true,"success":true,"errors":["x"],"query_count":0,"queries":[],' +
                '"candidate_count":0,"open_candidate_count":0,"must_compare":[],"candidates":[]}')
            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output } { param($Output) Save-AvmIssueTriageEvidenceBlock -OutputDirectory $Output -Configuration (Get-AvmIssueTriageConfiguration) }
            (Get-Content -LiteralPath (Join-Path $script:output 'triage-audit-block.md') -Raw) |
                Should -BeLike '- Prefetched duplicate searches: the deterministic duplicate index did not load*'
        }
    }

    Describe 'Issue triage duplicate audit block' {
        It 'lists the newest 15 results of a busy query and the compared candidates' {
            InModuleScope Avm.Authoring {
                $numbers = [Collections.Generic.List[object]]::new()
                1..17 | ForEach-Object { $numbers.Add([long]$_) }
                $index = [ordered]@{
                    queries      = [Collections.Generic.List[object]]@([ordered]@{ query = '"avm/res/a/b"'; numbers = $numbers }, [ordered]@{ query = 'x y'; numbers = [Collections.Generic.List[object]]::new() })
                    must_compare = [Collections.Generic.List[object]]@([long]9, [long]3)
                }
                Format-AvmIssueTriageAuditBlock -Index $index -Configuration (Get-AvmIssueTriageConfiguration) | Should -BeExactly (@(
                        '- Prefetched duplicate searches (from `issue-candidate-index.json`):'
                        '  - `"avm/res/a/b"` → `#17`, `#16`, `#15`, `#14`, `#13`, `#12`, `#11`, `#10`, `#9`, `#8`, `#7`, `#6`, `#5`, `#4`, `#3`, and 2 older (all listed in `issue-candidate-index.json`)'
                        '  - `x y` → no results'
                        '- Candidates requiring explicit comparison: #9, #3'
                        '') -join "`n")
            }
        }
    }

    Describe 'Issue triage release status' {
        BeforeEach {
            New-TestTriageFile -Root $script:output -Path 'module-scope.json' -Content '{"resolved":true,"module_path":"avm/res/x/y"}'
            New-TestTriageFile -Root $script:output -Path 'pr-candidate-screening-index.json' -Content '{"required_inspection":[{"number":5}],"open_inventory_screening":[{"number":6}]}'
            New-TestTriageFile -Root $script:output -Path 'pr-evidence-validation.json' -Content '{"valid":true}'
            $merge = 'a' * 40
            $default = 'b' * 40
            $tag = 'c' * 40
            Set-TestTriageRoute -Routes @(
                @{ Pattern = 'matching-refs/tags/avm/res/x/y/$'; Response = @(, @(@{ ref = 'refs/tags/avm/res/x/y/0.1.0' }, @{ ref = 'refs/tags/avm/res/x/y/0.2.0' }, @{ ref = 'refs/tags/avm/res/x/y/z/9.0.0' })) }
                @{ Pattern = 'commits/refs%2Fheads%2Fmain$'; Response = @{ sha = $default } }
                @{ Pattern = 'commits/refs%2Ftags%2Favm%2Fres%2Fx%2Fy%2F0\.2\.0$'; Response = @{ sha = $tag } }
                @{ Pattern = 'pulls/5$'; Response = @{ number = 5; merged = $true; draft = $false; merge_commit_sha = $merge; base = @{ ref = 'main'; repo = @{ full_name = 'Azure/repo' } } } }
                @{ Pattern = 'pulls/6$'; Response = @{ number = 6; merged = $false; draft = $false } }
                @{ Pattern = "compare/$merge\.\.\.$default"; Response = @{ status = 'ahead'; ahead_by = 3; behind_by = 0; base_commit = @{ sha = $merge }; merge_base_commit = @{ sha = $merge } } }
                @{ Pattern = "compare/$merge\.\.\.$tag"; Response = @{ status = 'ahead'; ahead_by = 1; behind_by = 0; base_commit = @{ sha = $merge }; merge_base_commit = @{ sha = $merge } } }
            )
        }

        It 'reports a PR as released only when a module tag contains its merge commit' {
            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output } {
                param($Output)
                Save-AvmIssueTriageReleaseStatus -Repository Azure/repo -DefaultBranch main -OutputDirectory $Output -Configuration (Get-AvmIssueTriageConfiguration)
            }
            $release = Read-TestTriageJson (Join-Path $script:output 'release-status.json')
            $release.loaded | Should -BeTrue
            $release.latest_tag | Should -BeExactly 'avm/res/x/y/0.2.0'
            $release.prs[0].status | Should -BeExactly 'released'
            $release.prs[0].release_tag | Should -BeExactly 'avm/res/x/y/0.2.0'
            $release.prs[1].reason | Should -BeExactly 'pr_not_merged'
        }

        It 'reports unknown rather than unreleased when the request budget runs out' {
            InModuleScope Avm.Authoring -Parameters @{ Output = $script:output } {
                param($Output)
                $configuration = Get-AvmIssueTriageConfiguration
                $configuration['release']['requestLimit'] = 2
                Save-AvmIssueTriageReleaseStatus -Repository Azure/repo -DefaultBranch main -OutputDirectory $Output -Configuration $configuration
            }
            $release = Read-TestTriageJson (Join-Path $script:output 'release-status.json')
            $release.prs.status | Should -Be @('unknown', 'unknown')
            $release.prs.reason | Should -Be @('request_budget_exhausted', 'request_budget_exhausted')
        }
    }

    Describe 'Issue triage evidence action' {
        BeforeAll {
            Import-Module powershell-yaml -ErrorAction Stop
            $script:issueTriageAction = Get-Content -LiteralPath (Join-Path $script:issueTriageRoot '.github' 'actions' 'issue-triage-evidence' 'action.yml') -Raw | ConvertFrom-Yaml
        }

        It 'loads trusted action source and passes untrusted inputs only through the environment' {
            @($script:issueTriageAction.runs.steps) | Should -HaveCount 1
            $step = $script:issueTriageAction.runs.steps[0]
            $step.shell | Should -BeExactly 'pwsh'
            $step.run | Should -Match '\$env:GITHUB_ACTION_PATH'
            $step.run | Should -Match 'Invoke-AvmIssueTriageEvidence\.ps1'
            $step.run | Should -Not -Match '\$\{\{|Invoke-Expression'
            $step.env.TRIAGE_ISSUE_NUMBER | Should -BeExactly '${{ inputs.issue-number }}'
            $step.env.GH_TOKEN | Should -BeExactly '${{ inputs.github-token }}'
            $script:issueTriageAction.inputs.'output-directory'.default | Should -BeExactly '/tmp/gh-aw/agent'
        }
    }
}
