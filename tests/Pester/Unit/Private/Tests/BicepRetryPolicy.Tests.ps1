#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    $moduleRoot = Join-Path $PSScriptRoot '..' '..' '..' '..' '..' 'src' 'Avm.Authoring'
    & (Join-Path $PSScriptRoot '..' '..' '..' 'Import-AvmTestModule.ps1') `
        -SourceManifest (Join-Path $moduleRoot 'Avm.Authoring.psd1')
}
AfterAll { Remove-Module Avm.Authoring -Force -ErrorAction SilentlyContinue }

Describe 'Bicep retry policy validation and generic matching' {
    It 'loads a bounded packaged policy with both explicit retry modes' {
        InModuleScope Avm.Authoring {
            $policy = Get-AvmBicepRetryPolicy
            $policy['limits']['deploymentAttempts'] | Should -Be 3
            $policy['limits']['regionAttempts'] | Should -Be 3
            $policy['reads']['attempts'] | Should -Be 3
            $policy['authorizationPropagation']['attempts'] | Should -Be 61
            $policy['authorizationPropagation']['timeoutSeconds'] | Should -Be 300
            $policy['authorizationPropagation']['pollIntervalSeconds'] | Should -Be 5
            $policy['authorizationPropagation']['statusCode'] | Should -Be 403
            $policy['authorizationPropagation']['errorCode'] | Should -BeExactly 'AuthorizationFailed'
            $policy['observation']['timeoutSeconds'] | Should -Be 3600
            $policy['observation']['coordinatorTimeoutSeconds'] | Should -Be 14400
            $policy['modes']['InPlace']['location'] | Should -BeExactly 'Preserve'
            $policy['modes']['Fresh']['location'] | Should -BeExactly 'NextEligible'
            @($policy['rules'] | ForEach-Object { $_['mode'] } | Sort-Object -Unique) | Should -Be @('Fresh', 'InPlace')
            $validated = Get-AvmBicepRetryPolicy -InputObject $policy
            ($validated | ConvertTo-Json -Depth 40 -Compress) | Should -BeExactly ($policy | ConvertTo-Json -Depth 40 -Compress)
        }
    }

    It 'rejects invalid configuration before execution: <Invalid>' -ForEach @(
        @{ Invalid = 'unknown field' }, @{ Invalid = 'unknown mode' }, @{ Invalid = 'moving in-place mode' }
        @{ Invalid = 'missing mode' }, @{ Invalid = 'zero attempts' }, @{ Invalid = 'too many attempts' }
        @{ Invalid = 'too many regions' }, @{ Invalid = 'negative delay' }, @{ Invalid = 'too many reads' }
        @{ Invalid = 'unbounded observation' }, @{ Invalid = 'duplicate rule' }, @{ Invalid = 'invalid regex' }
        @{ Invalid = 'unbounded coordinator' }, @{ Invalid = 'missing coordinator' }, @{ Invalid = 'zero coordinator' }
        @{ Invalid = 'absent capture' }, @{ Invalid = 'missing target types' }, @{ Invalid = 'ambiguous empty code' }
        @{ Invalid = 'contradictory targets' }, @{ Invalid = 'contradictory parent' }
        @{ Invalid = 'missing JSON evidence' }, @{ Invalid = 'invalid numeric bounds' }, @{ Invalid = 'case-duplicate field' }
        @{ Invalid = 'missing propagation' }, @{ Invalid = 'unbounded propagation attempts' }
        @{ Invalid = 'unbounded propagation window' }, @{ Invalid = 'zero propagation interval' }
        @{ Invalid = 'invalid propagation status' }, @{ Invalid = 'invalid propagation code' }
        @{ Invalid = 'missing authorization category' }, @{ Invalid = 'invalid nested category' }
        @{ Invalid = 'invalid nested pattern' }, @{ Invalid = 'unanchored nested pattern' }
        @{ Invalid = 'nested pattern without name' }, @{ Invalid = 'missing in-place delays' }
        @{ Invalid = 'empty in-place delays' }, @{ Invalid = 'unbounded in-place delay' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Invalid = $Invalid } {
            param($Invalid)
            $policy = Get-AvmBicepRetryPolicy
            switch ($Invalid) {
                'unknown field' { $policy['execute'] = 'arbitrary command' }
                'unknown mode' { $policy['rules'][0]['mode'] = 'CleanAndReplay' }
                'moving in-place mode' { $policy['modes']['InPlace']['location'] = 'NextEligible' }
                'missing mode' { $policy['modes'].Remove('Fresh') }
                'zero attempts' { $policy['limits']['deploymentAttempts'] = 0 }
                'too many attempts' { $policy['limits']['deploymentAttempts'] = 4 }
                'too many regions' { $policy['limits']['regionAttempts'] = 4 }
                'negative delay' { $policy['limits']['delaySeconds'] = -1 }
                'too many reads' { $policy['reads']['attempts'] = 4 }
                'unbounded observation' { $policy['observation']['timeoutSeconds'] = 3601 }
                'unbounded coordinator' { $policy['observation']['coordinatorTimeoutSeconds'] = 14401 }
                'missing coordinator' { $policy['observation'].Remove('coordinatorTimeoutSeconds') }
                'zero coordinator' { $policy['observation']['coordinatorTimeoutSeconds'] = 0 }
                'duplicate rule' { $policy['rules'] += $policy['rules'][0] }
                'invalid regex' { $policy['rules'][0]['messagePatterns'] = @('[') }
                'absent capture' { $policy['rules'][0]['regionCapture'] = 'absent' }
                'missing target types' { $policy['rules'][0].Remove('targetTypes') }
                'ambiguous empty code' { $policy['rules'][0]['code'] = '' }
                'contradictory targets' { $policy['rules'][0]['forbidTarget'] = $true }
                'contradictory parent' { $policy['rules'][0]['parentWithoutTarget'] = $true }
                'missing JSON evidence' { $policy['rules'][0]['jsonMessagePattern'] = '\S' }
                'invalid numeric bounds' { $policy['rules'][1]['numberCaptures']['cpu']['maximum'] = 0 }
                'missing propagation' { $policy.Remove('authorizationPropagation') }
                'unbounded propagation attempts' { $policy['authorizationPropagation']['attempts'] = 62 }
                'unbounded propagation window' { $policy['authorizationPropagation']['timeoutSeconds'] = 301 }
                'zero propagation interval' { $policy['authorizationPropagation']['pollIntervalSeconds'] = 0 }
                'invalid propagation status' { $policy['authorizationPropagation']['statusCode'] = 401 }
                'invalid propagation code' { $policy['authorizationPropagation']['errorCode'] = '' }
                'missing authorization category' { $policy['authorizationPropagation']['nonRetryableCategories'] = @('SecurityError') }
                'invalid nested category' { $policy['nestedRead']['nonRetryableCategories'] = @('AuthenticationError', 'PermissionDenied', 'InvalidResult') }
                'invalid nested pattern' { $policy['nestedRead']['messagePattern'] = '[' }
                'unanchored nested pattern' { $policy['nestedRead']['messagePattern'] = '(?<name>.+)' }
                'nested pattern without name' { $policy['nestedRead']['messagePattern'] = '\A.+\z' }
                'missing in-place delays' { $policy['modes']['InPlace'].Remove('delaySeconds') }
                'empty in-place delays' { $policy['modes']['InPlace']['delaySeconds'] = @() }
                'unbounded in-place delay' { $policy['modes']['InPlace']['delaySeconds'] = @(60, 301) }
                'case-duplicate field' {
                    $copy = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
                    foreach ($key in $policy.psbase.Keys) { $copy.Add($key, $policy[$key]) }
                    $copy.Add('SchemaVersion', 1)
                    $policy = $copy
                }
            }
            { Get-AvmBicepRetryPolicy -InputObject $policy } |
                Should -Throw -ExceptionType ([AvmConfigurationException])
        }
    }

    It 'uses configured code, message and mode rather than service branches' {
        InModuleScope Avm.Authoring {
            $policy = Get-AvmBicepRetryPolicy
            $policy['rules'] = @(@{
                    id = 'fixture-consistency'; mode = 'InPlace'; code = 'FixtureNotReady'
                    messagePatterns = @('\AThe fixture is not ready\.\z')
                })
            $policy = Get-AvmBicepRetryPolicy -InputObject $policy
            $node = @{ code = 'FixtureNotReady'; message = 'The fixture is not ready.' }
            Test-AvmBicepRetryErrorNode -Node $node -Policy $policy -RetryKind Transient | Should -BeTrue
            Test-AvmBicepRetryErrorNode -Node $node -Policy $policy -RetryKind Regional | Should -BeFalse
            $policy['rules'][0]['mode'] = 'Fresh'
            Test-AvmBicepRetryErrorNode -Node $node -Policy $policy -RetryKind Regional | Should -BeTrue
            Test-AvmBicepRetryErrorNode -Node $node -Policy $policy -RetryKind Transient | Should -BeFalse
            $node.message = 'The fixture is not ready. Authorization denied.'
            Test-AvmBicepRetryErrorNode -Node $node -Policy $policy | Should -BeFalse
            $node = @{ code = 'AllocationFailed'; message = 'Insufficient capacity in the region.' }
            Test-AvmBicepRetryErrorNode -Node $node -Policy $policy | Should -BeFalse
        }
    }

    It 'classifies only complete APIM transition evidence as transient' {
        InModuleScope Avm.Authoring {
            $subscriptionId = '11111111-1111-1111-1111-111111111111'
            $target = "/subscriptions/$subscriptionId/resourceGroups/retry-fixture/providers/Microsoft.ApiManagement/service/apim-fixture"
            $newEvidence = {
                @{
                    code    = 'DeploymentFailed'
                    target  = "/subscriptions/$subscriptionId/providers/Microsoft.Resources/deployments/root"
                    details = @(@{
                            code    = 'ServiceLocked'
                            message = 'The API Service apim-fixture is transitioning at this time. Please try the request again later.'
                        })
                }
            }
            foreach ($targetKind in @('absent', 'APIM')) {
                $node = & $newEvidence
                if ($targetKind -eq 'APIM') { $node.details[0].target = $target }
                Test-AvmBicepRetryErrorNode -Node $node -RetryKind Transient -SubscriptionId $subscriptionId | Should -BeTrue
                Test-AvmBicepRetryErrorNode -Node $node -RetryKind Regional -SubscriptionId $subscriptionId | Should -BeFalse
            }
            foreach ($change in @('wrong code', 'generic lock', 'trailing error', 'unrelated target', 'wrong subscription', 'mixed failure', 'inner failure')) {
                $node = & $newEvidence
                switch ($change) {
                    'wrong code' { $node.details[0].code = 'Conflict' }
                    'generic lock' { $node.details[0].message = 'Please try the request again later.' }
                    'trailing error' { $node.details[0].message += ' Invalid configuration.' }
                    'unrelated target' { $node.details[0].target = $target.Replace('Microsoft.ApiManagement/service', 'Microsoft.Storage/storageAccounts') }
                    'wrong subscription' { $node.details[0].target = $target.Replace($subscriptionId, '22222222-2222-2222-2222-222222222222') }
                    'mixed failure' { $node.details += @{ code = 'BadRequest'; message = 'Invalid configuration.' } }
                    'inner failure' { $node.details[0].innererror = @{ code = 'BadRequest'; message = 'Invalid configuration.' } }
                }
                Test-AvmBicepRetryErrorNode -Node $node -RetryKind Transient -SubscriptionId $subscriptionId | Should -BeFalse
            }
        }
    }

    It 'never makes authentication or cancellation retryable through configuration: <Code>' -ForEach @(
        @{ Code = 'AuthorizationFailed' }, @{ Code = 'AuthenticationFailed' }
        @{ Code = 'OperationCancelled' }, @{ Code = 'PermissionDenied' }
    ) {
        InModuleScope Avm.Authoring -Parameters @{ Code = $Code } {
            param($Code)
            $policy = Get-AvmBicepRetryPolicy
            $policy['rules'] = @(@{ id = 'unsafe'; mode = 'Fresh'; code = $Code; messagePatterns = @('\S') })
            $policy = Get-AvmBicepRetryPolicy -InputObject $policy
            Test-AvmBicepRetryErrorNode -Node @{ code = $Code; message = 'Capacity unavailable.' } -Policy $policy |
                Should -BeFalse
        }
    }

    It 'rejects unknown SDK evidence and independent inner failures' {
        InModuleScope Avm.Authoring {
            $node = [InvalidOperationException]::new('Insufficient capacity in the region.')
            $node | Add-Member -NotePropertyName Code -NotePropertyValue 'AllocationFailed'
            Test-AvmBicepRetryErrorNode -Node $node | Should -BeTrue
            $node | Add-Member -NotePropertyName unexpected -NotePropertyValue 'evidence'
            Test-AvmBicepRetryErrorNode -Node $node | Should -BeFalse
            $node = [InvalidOperationException]::new('Insufficient capacity in the region.', [UnauthorizedAccessException]::new())
            $node | Add-Member -NotePropertyName Code -NotePropertyValue 'AllocationFailed'
            Test-AvmBicepRetryErrorNode -Node $node | Should -BeFalse
        }
    }

    It 'lets authorization wording on a wrapper veto otherwise eligible child evidence' {
            InModuleScope Avm.Authoring {
                $node = @{
                    code = 'InvalidTemplateDeployment'
                    message = "The template deployment failed with error: 'Authorization failed for template resource.'"
                    details = @(@{ code = 'AllocationFailed'; message = 'Insufficient capacity in the region.' })
                }
                foreach ($kind in @('Regional', 'Transient')) {
                    Test-AvmBicepRetryErrorNode -Node $node -RetryKind $kind | Should -BeFalse
            }
        }
    }

    It 'classifies only captured Application Gateway zonal capacity evidence for regional retry' {
        InModuleScope Avm.Authoring {
            $subscriptionId = '11111111-1111-1111-1111-111111111111'
            $gatewayTarget = "/subscriptions/$subscriptionId/resourceGroups/retry-fixture/providers/Microsoft.Network/applicationGateways/gateway"
            $deploymentTarget = "/subscriptions/$subscriptionId/resourceGroups/retry-fixture/providers/Microsoft.Resources/deployments/dependencies"
            $message = 'We have a temporary capacity issue with Application Gateways in this region/zone. Please retry after a few days or please try the operation in another region or zone. For a list of Azure regions, refer to: https://azure.microsoft.com/en-us/global-infrastructure/regions/.'
            $newEvidence = {
                $leaf = @{
                    code = 'ApplicationGatewayAllocationFailureDueToCapacityInZone'
                    message = $message
                    details = @()
                }
                @{
                    status = 'Failed'
                    error = @{
                        code = 'DeploymentFailed'
                        target = $deploymentTarget
                        details = @(@{
                            code = 'ResourceDeploymentFailure'
                            target = $gatewayTarget
                            details = @($leaf)
                        })
                    }
                }
            }
            $policy = Get-AvmBicepRetryPolicy
            $evidence = & $newEvidence

            Test-AvmBicepRetryErrorNode -Node $evidence -Policy $policy -RetryKind Regional `
                -SubscriptionId $subscriptionId -ResourceLocation 'swedencentral' | Should -BeTrue
            Test-AvmBicepRetryErrorNode -Node $evidence -Policy $policy -RetryKind Transient `
                -SubscriptionId $subscriptionId -ResourceLocation 'swedencentral' | Should -BeFalse

            $cases = @(
                @{ Name = 'malformed message'; Location = 'swedencentral' }
                @{ Name = 'mismatched region message'; Location = 'swedencentral' }
                @{ Name = 'global location'; Location = 'global' }
                @{ Name = 'unrelated target'; Location = 'swedencentral' }
                @{ Name = 'cross-subscription target'; Location = 'swedencentral' }
                @{ Name = 'mixed evidence'; Location = 'swedencentral' }
                @{ Name = 'malformed evidence'; Location = 'swedencentral' }
            )
            foreach ($case in $cases) {
                $evidence = & $newEvidence
                $leaf = $evidence.error.details[0].details[0]
                switch ($case.Name) {
                    'malformed message' { $leaf.message += ' Additional provider text.' }
                    'mismatched region message' { $leaf.message = $leaf.message.Replace('this region/zone', 'another region/zone') }
                    'unrelated target' { $evidence.error.details[0].target = $gatewayTarget.Replace('applicationGateways/gateway', 'virtualNetworks/network') }
                    'cross-subscription target' { $evidence.error.details[0].target = $gatewayTarget.Replace($subscriptionId, '22222222-2222-2222-2222-222222222222') }
                    'mixed evidence' { $evidence.error.details[0].details += @{ code = 'AuthorizationFailed'; message = 'Authorization failed.' } }
                    'malformed evidence' { $leaf.unexpected = 'evidence' }
                }

                Test-AvmBicepRetryErrorNode -Node $evidence -Policy $policy -RetryKind Regional `
                    -SubscriptionId $subscriptionId -ResourceLocation $case.Location | Should -BeFalse
            }
        }
    }
}
