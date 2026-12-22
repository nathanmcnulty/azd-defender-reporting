BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../scripts/AutomationJobLifecycle.psm1') -Force
    function New-LifecycleArguments {
        $sim = $script:sim
        $arguments = @{
            TenantId='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';SubscriptionId='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'
            ResourceGroupName='rg-synthetic';AutomationAccountName='aa-synthetic';RunbookName='Invoke-DashboardPipeline';StorageAccountName='syntheticstore'
            JobId='11111111-2222-4333-8444-555555555555';FixtureSha256=('a'*64);RunbookSha256=('b'*64)
            ReceiptPath=$script:receipt;TimeoutSeconds=4;StopTimeoutSeconds=3;PollSeconds=1;MaxReadErrors=2
            Clock={ $sim.Time }.GetNewClosure()
            Sleep={param($seconds) $sim.Time += $seconds}.GetNewClosure()
            Guard={param($budget) $sim.Guards++; if($sim.Guards -ge $sim.GuardFailureAt){throw 'Disabled target'}; return (-not $sim.GuardReturnsFalse)}.GetNewClosure()
            Preflight={param($budget) $sim.Preflights++; if($sim.PreflightFails -or $sim.Preflights -ge $sim.PreflightFailureAt){throw 'Unexpected remote control/input/schedule'}; return $true}.GetNewClosure()
        }
        $receiptPath=$script:receipt
        $arguments.Request={
            param($method,$uri,$body,$budget)
            if($budget -le 0 -or $budget -gt 20){throw 'Invalid request time budget'}
            $sim.Calls.Add(@{method=$method;uri=$uri;budget=$budget})
            $sim.Time += 0.1
            if($method -eq 'PUT') {
                $saved=Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
                if(-not $saved.submissionPossible -or -not $saved.submissionAttempted){throw 'Missing durable intent before submission'}
                $sim.Created=$true; $sim.Payload=$body
                if ($sim.BlockReceiptOnSubmit) {
                    # Replacing a locked file can succeed on Unix. A directory at
                    # the receipt path rejects the next atomic move on either OS.
                    [IO.File]::Move($receiptPath, "$receiptPath.before-failure")
                    [IO.Directory]::CreateDirectory($receiptPath) | Out-Null
                }
                if($sim.SubmitThrows){throw 'Possibly accepted: sensitive-provider-detail'}
                return @{StatusCode=201;Body=$null}
            }
            if($method -eq 'POST') {
                if($uri -notmatch '/jobs/11111111-2222-4333-8444-555555555555/stop\?'){throw 'Wrong stop target'}
                $sim.Stopping=$true
                if($sim.StopThrows){throw 'Uncertain stop'}
                return @{StatusCode=200;Body=$null}
            }
            if($method -ne 'GET'){throw 'Unexpected mutation'}
            if(-not $sim.Created){return @{StatusCode=$sim.InitialStatus;Body=$null}}
            $sim.Reads++
            if($sim.ContainsKey('ExtraReadSeconds')){$sim.Time += $sim.ExtraReadSeconds}
            if($sim.Reads -le $sim.ReadFailures){return @{StatusCode=503;Body=$null}}
            if($sim.ContainsKey('ReadFailureAfter') -and $sim.Reads -gt $sim.ReadFailureAfter) {
                if ($sim.ContainsKey('ReadTransportFailure')) { throw 'Synthetic transport failure' }
                return @{StatusCode=404;Body=$null}
            }
            if($sim.MissingAfterSubmit){return @{StatusCode=404;Body=$null}}
            $status=if($sim.Stopping){if($sim.StopNeverTerminal){'Stopping'}else{'Stopped'}}else{$sim.Status}
            $id=($uri -split '\?')[0] -replace '^https://management.azure.com',''
            if($sim.WrongId){$id=$id.Replace('/rg-synthetic/','/foreign/')}
            $runbook=if($sim.WrongRunbook){'foreign-runbook'}else{'Invoke-DashboardPipeline'}
            $parameters=@{}+$sim.Payload.properties.parameters
            if($sim.UnsafeParameters){$parameters.UseExistingExportsOnly='false'}
            $providerJobId=if ($sim.ContainsKey('ProviderJobId')) { $sim.ProviderJobId } else { '77777777-2222-4333-8444-555555555555' }
            return @{StatusCode=200;Body=@{id=$id;name='11111111-2222-4333-8444-555555555555';properties=@{jobId=$providerJobId;status=$status;runbook=@{name=$runbook};parameters=$parameters}}}
        }.GetNewClosure()
        return $arguments
    }
}
Describe 'Exact-job single-submit lifecycle' {
    BeforeEach {
        $script:receipt=Join-Path $TestDrive ([guid]::NewGuid().ToString('N')+'.json')
        $script:sim=@{Time=0.0;Calls=[Collections.Generic.List[object]]::new();Created=$false;Stopping=$false;Payload=$null;Reads=0;ReadFailures=0;Status='Completed';InitialStatus=404;SubmitThrows=$false;StopThrows=$false;StopNeverTerminal=$false;MissingAfterSubmit=$false;WrongId=$false;WrongRunbook=$false;UnsafeParameters=$false;Guards=0;GuardFailureAt=[int]::MaxValue;GuardReturnsFalse=$false;Preflights=0;PreflightFails=$false;PreflightFailureAt=[int]::MaxValue;GuardBudgets=[Collections.Generic.List[int]]::new();PreflightBudgets=[Collections.Generic.List[int]]::new();BlockReceiptOnSubmit=$false}
        $script:arguments=New-LifecycleArguments
    }
    It 'preserves historical legacy receipt binding bytes with preflight <Seconds>' -ForEach @(
        @{Seconds=0;Hash='47f4efa474770953f48a1a12dbee317af3a0155251d2fc30682db8a98a883676'},
        @{Seconds=120;Hash='d71922162c6a5a6cbd80987f38b8bd319f135587193c947dc46c305248fda03a'}
    ) {
        $script:arguments.PreflightTimeoutSeconds=$Seconds
        $null=Invoke-ValidationJobLifecycle @script:arguments
        $first=Get-Content -LiteralPath $script:receipt -Raw|ConvertFrom-Json -AsHashtable -DateKind String
        $first.bindingSha256|Should -BeExactly $Hash
        $first.binding.policy.Contains('parameterEncoding')|Should -BeFalse
        $deadline=$first.executionDeadlineUtc
        $null=Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly
        $after=Get-Content -LiteralPath $script:receipt -Raw|ConvertFrom-Json -AsHashtable -DateKind String
        $after.bindingSha256|Should -BeExactly $Hash
        ([DateTimeOffset]::Parse($after.executionDeadlineUtc).UtcTicks)|Should -Be ([DateTimeOffset]::Parse($deadline).UtcTicks)
        @($script:sim.Calls|Where-Object method -EQ 'PUT').Count|Should -Be 1
    }
    It 'binds JsonValues in payload and policy and rejects an encoding change before callbacks' {
        $script:arguments.ParameterEncoding='JsonValues'
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $first.outcome|Should -BeExactly 'execution-completed'
        $first=Get-Content -LiteralPath $script:receipt -Raw|ConvertFrom-Json -AsHashtable -DateKind String
        $first.binding.policy.parameterEncoding|Should -BeExactly 'JsonValues'
        $first.binding.payload.properties.parameters.StorageAccountName|Should -BeExactly '"syntheticstore"'
        $count=$script:sim.Calls.Count
        $guards=$script:sim.Guards
        $script:arguments.ParameterEncoding='LegacyRaw'
        {Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly}|Should -Throw '*approved operation*'
        $script:sim.Calls.Count|Should -Be $count
        $script:sim.Guards|Should -Be $guards
    }
    It 'persists intent before one PUT, fixes safe parameters and confirms execution completion' {
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-completed'
        $result.quiescenceConfirmed | Should -BeTrue
        $result.cleanupAllowed | Should -BeFalse
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 1
        $script:sim.Payload.properties.parameters.Count | Should -Be 6
        $script:sim.Payload.properties.parameters.UseExistingExportsOnly | Should -BeExactly 'true'
        $script:sim.Payload.properties.parameters.IncludeAdvancedHunting | Should -BeExactly 'false'
        $script:sim.Payload.properties.parameters.UseDirectMergeDeviceLookup | Should -BeExactly 'false'
        $script:sim.Guards | Should -Be 2
        $script:sim.Preflights | Should -Be 2
    }
    It 'reconciles an accepted PUT whose response was lost without resubmitting' {
        $script:sim.SubmitThrows=$true
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-completed'
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 1
        Get-Content -LiteralPath $script:receipt -Raw | Should -Not -Match 'sensitive-provider-detail'
    }
    It 'never resubmits after uncertain submission and repeated 404 readback' {
        $script:sim.SubmitThrows=$true; $script:sim.MissingAfterSubmit=$true
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.requiresReconciliation | Should -BeTrue
        $result.stopAttempted | Should -BeFalse
        $result.cleanupAllowed | Should -BeFalse
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 1
        @($script:sim.Calls | Where-Object method -eq 'POST').Count | Should -Be 0
    }
    It 'rejects a missing, malformed, or empty provider job ID before recording success or stopping' -ForEach @(
        @{ ProviderId=$null }, @{ ProviderId='not-a-guid' }, @{ ProviderId='00000000-0000-0000-0000-000000000000' }
    ) {
        $script:sim.ProviderJobId=$ProviderId
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -BeExactly 'binding-violation'
        $result.quiescenceConfirmed | Should -BeFalse
        $result.stopAttempted | Should -BeFalse
    }
    It 'never stops a previously bound job after a fresh failed read on <Route>' -ForEach @(
        @{ Route='timeout'; Transport=$false }, @{ Route='timeout'; Transport=$true },
        @{ Route='reconcile'; Transport=$false }, @{ Route='reconcile'; Transport=$true }
    ) {
        $first = $null
        if ($Route -eq 'reconcile') { $first = Invoke-ValidationJobLifecycle @script:arguments }
        $script:sim.Status='Running'
        $script:sim.ReadFailureAfter=1
        if ($Transport) { $script:sim.ReadTransportFailure=$true }
        $result=Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly:($null -ne $first)
        $result.providerJobId | Should -BeExactly '77777777-2222-4333-8444-555555555555'
        $result.stopAttempted | Should -BeFalse
        $result.quiescenceConfirmed | Should -BeFalse
        @($script:sim.Calls | Where-Object method -eq 'POST').Count | Should -Be 0
    }
    It 'preserves the distinct provider job ID and refuses changed identity on reconciliation' {
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $first.providerJobId | Should -BeExactly '77777777-2222-4333-8444-555555555555'
        (Get-Content $script:receipt -Raw | ConvertFrom-Json).providerJobId | Should -BeExactly $first.providerJobId
        $script:sim.ProviderJobId='88888888-2222-4333-8444-555555555555'
        $script:sim.Calls.Clear()
        $second=Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly
        $second.quiescenceConfirmed | Should -BeFalse
        $second.providerJobId | Should -BeExactly $first.providerJobId
        @($script:sim.Calls | Where-Object method -ne 'GET').Count | Should -Be 0
    }
    It 'stops at an absolute deadline despite continuous Running responses and confirms terminal state' {
        $script:sim.Status='Running'
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-timeout'
        $result.stopAttempted | Should -BeTrue
        $result.quiescenceConfirmed | Should -BeTrue
        $result.terminalStatus | Should -Be 'Stopped'
        $script:sim.Time | Should -BeLessThan 8
    }
    It 'does not call a stop acknowledgement terminal quiescence' {
        $script:sim.Status='Running'; $script:sim.StopNeverTerminal=$true
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.requiresReconciliation | Should -BeTrue
        $result.quiescenceConfirmed | Should -BeFalse
        $result.cleanupAllowed | Should -BeFalse
    }
    It 'does not count a late terminal response as completion within the deadline' {
        $script:sim.ExtraReadSeconds=5.0
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-timeout'
        $result.quiescenceConfirmed | Should -BeTrue
    }
    It 'confirms terminal readback even when the stop response was lost' {
        $script:sim.Status='Running'; $script:sim.StopThrows=$true
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.quiescenceConfirmed | Should -BeTrue
        $result.terminalStatus | Should -Be 'Stopped'
    }
    It 'does not expand access or issue stop when the target guard fails before cancellation' {
        $script:sim.Status='Running'; $script:sim.GuardFailureAt=3
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.requiresReconciliation | Should -BeTrue
        @($script:sim.Calls | Where-Object method -eq 'POST').Count | Should -Be 0
    }
    It 'rejects false-returning guards before any request' {
        $script:sim.GuardReturnsFalse=$true
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.submissionAttempted | Should -BeFalse
        $script:sim.Calls.Count | Should -Be 0
    }
    It 'fails preflight without submission' {
        $script:sim.PreflightFails=$true
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.submissionAttempted | Should -BeFalse
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 0
    }
    It 'allows a longer preflight callback while guard and request budgets remain capped' {
        $script:arguments.TimeoutSeconds=600
        $script:arguments.PreflightTimeoutSeconds=120
        $sim=$script:sim
        $script:arguments.Guard={param($budget) $sim.GuardBudgets.Add($budget);return $true}.GetNewClosure()
        $script:arguments.Preflight={param($budget) $sim.PreflightBudgets.Add($budget);return $true}.GetNewClosure()
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-completed'
        $sim.PreflightBudgets.Count | Should -Be 2
        @($sim.PreflightBudgets | Where-Object {$_ -lt 1 -or $_ -gt 120}).Count | Should -Be 0
        @($sim.PreflightBudgets | Where-Object {$_ -gt 30}).Count | Should -Be 2
        $sim.PreflightBudgets[0] | Should -Be 120
        $sim.PreflightBudgets[1] | Should -Be 120
        @($sim.GuardBudgets | Where-Object {$_ -gt 30}).Count | Should -Be 0
        @($sim.Calls | Where-Object {$_.budget -gt 20}).Count | Should -Be 0
        $saved=Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json -AsHashtable
        $saved.binding.policy.preflightTimeoutSeconds | Should -Be 120
    }
    It 'caps each preflight callback by the remaining persisted execution time' {
        $script:arguments.TimeoutSeconds=10
        $script:arguments.PreflightTimeoutSeconds=120
        $sim=$script:sim
        $script:arguments.Guard={param($budget) $sim.GuardBudgets.Add($budget);if($sim.GuardBudgets.Count -eq 1){$sim.Time+=2};return $true}.GetNewClosure()
        $script:arguments.Preflight={param($budget) $sim.PreflightBudgets.Add($budget);$sim.Time+=1;return $true}.GetNewClosure()
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-completed'
        ($sim.PreflightBudgets -join ',') | Should -BeExactly '8,7'
        @($sim.Calls | Where-Object {$_.budget -gt 20}).Count | Should -Be 0
        @($sim.GuardBudgets | Where-Object {$_ -gt 20}).Count | Should -Be 0
    }
    It 'never reaches a job request when preflight returns after the execution deadline' {
        $script:arguments.TimeoutSeconds=4
        $script:arguments.PreflightTimeoutSeconds=120
        $sim=$script:sim
        $script:arguments.Guard={param($budget) $true}.GetNewClosure()
        $script:arguments.Preflight={param($budget) $sim.PreflightBudgets.Add($budget);$sim.Time+=5;return $true}.GetNewClosure()
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-timeout'
        $result.submissionAttempted | Should -BeFalse
        @($sim.Calls | Where-Object {$_.method -in @('GET','PUT','POST')}).Count | Should -Be 0
        $sim.PreflightBudgets[0] | Should -Be 4
    }
    It 'preserves legacy zero preflight policy bindings for reconciliation' {
        $script:arguments.PreflightTimeoutSeconds=0
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $saved=Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json -AsHashtable
        $saved.binding.policy.Contains('preflightTimeoutSeconds') | Should -BeFalse
        $legacyHash=$saved.bindingSha256
        $putCount=@($script:sim.Calls | Where-Object method -eq 'PUT').Count
        $script:sim.Reads=0
        $result=Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be $putCount
        $after=Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json -AsHashtable
        $after.bindingSha256 | Should -BeExactly $legacyHash
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 1
    }
    It 'rechecks identity immediately before PUT' {
        $script:sim.GuardFailureAt=2
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.submissionAttempted | Should -BeFalse
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 0
    }
    It 'rechecks remote preconditions immediately before PUT' {
        $script:sim.PreflightFailureAt=2
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.submissionAttempted | Should -BeFalse
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 0
    }
    It 'does not stop when it cannot persist the provider identity after submission' {
        $script:sim.BlockReceiptOnSubmit=$true; $script:sim.Status='Running'
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.evidenceWriteFailed | Should -BeTrue
        $result.stopAttempted | Should -BeFalse
        $result.quiescenceConfirmed | Should -BeFalse
        $result.cleanupAllowed | Should -BeFalse
    }
    It 'never overwrites an existing job or treats a failed absence check as 404' -ForEach @(200,403,500) {
        $script:sim.InitialStatus=$_
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.submissionAttempted | Should -BeFalse
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 0
    }
    It 'refuses a receipt collision before any provider request' {
        Set-Content -LiteralPath $script:receipt -Value 'existing work'
        { Invoke-ValidationJobLifecycle @script:arguments } | Should -Throw
        Get-Content -LiteralPath $script:receipt -Raw | Should -Match 'existing work'
        $script:sim.Calls.Count | Should -Be 0
    }
    It 'reports failed execution as failure with quiescence, not success' {
        $script:sim.Status='Failed'
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'execution-failed'
        $result.quiescenceConfirmed | Should -BeTrue
    }
    It 'stops a suspended job instead of calling it terminal' {
        $script:sim.Status='Suspended'
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.stopAttempted | Should -BeTrue
        $result.terminalStatus | Should -Be 'Stopped'
    }
    It 'fails closed on contradictory job bindings without stopping an unverified job' -ForEach @('WrongId','WrongRunbook','UnsafeParameters') {
        $script:sim[$_]= $true
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'binding-violation'
        $result.requiresReconciliation | Should -BeTrue
        @($script:sim.Calls | Where-Object method -eq 'POST').Count | Should -Be 0
    }
    It 'exhausts a bounded read-error budget without stopping an unverified provider job' {
        $script:sim.ReadFailures=[int]::MaxValue
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'read-budget-exhausted'
        $result.quiescenceConfirmed | Should -BeFalse
        $result.requiresReconciliation | Should -BeTrue
        @($script:sim.Calls | Where-Object method -eq 'POST').Count | Should -Be 0
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 1
    }
    It 'records a newly observed provider GUID before stopping after an execution read budget expires' {
        $script:sim.ReadFailures=2
        $script:sim.Status='Running'
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.stopAttempted | Should -BeTrue
        $result.quiescenceConfirmed | Should -BeTrue
        $receipt=Get-Content $script:receipt -Raw | ConvertFrom-Json
        $receipt.providerJobId | Should -BeExactly '77777777-2222-4333-8444-555555555555'
        [array]::IndexOf($receipt.events.code, 'stop-provider-identity-bound') | Should -BeLessThan ([array]::IndexOf($receipt.events.code, 'stop-possible'))
    }
    It 'reconciles the same persisted operation without another PUT and rechecks terminal state' {
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $script:sim.Reads=0; $script:sim.Status='Running'
        $result=Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 1
        $result.stopAttempted | Should -BeTrue
        $result.terminalStatus | Should -Be 'Stopped'
    }
    It 'rejects changed bindings before reconciliation requests' {
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $count=$script:sim.Calls.Count
        $script:arguments.FixtureSha256='c'*64
        { Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly } | Should -Throw '*match*'
        $script:sim.Calls.Count | Should -Be $count
    }
    It 'rejects a changed timeout policy during reconciliation' {
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $count=$script:sim.Calls.Count
        $script:arguments.TimeoutSeconds=60
        { Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly } | Should -Throw '*match*'
        $script:sim.Calls.Count | Should -Be $count
    }
    It 'honors the final fractional second when the resumed job is <Status>' -ForEach @(
        @{ Status = 'Completed' }
        @{ Status = 'Running' }
    ) {
        $null = Invoke-ValidationJobLifecycle @script:arguments
        $saved = Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        $wholeSecond = [DateTimeOffset]::FromUnixTimeSeconds([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 1)
        $fractionalDeadline = $wholeSecond.AddMilliseconds(900)
        $saved.createdAtUtc = $fractionalDeadline.AddSeconds(-$script:arguments.TimeoutSeconds).ToString('o')
        $saved.executionDeadlineUtc = $fractionalDeadline.ToString('o')
        $saved.events[0].atUtc = $saved.createdAtUtc
        $saved | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $script:receipt

        $sim = $script:sim
        $sim.Calls.Clear()
        $sim.Reads = 0
        $sim.Status = $Status
        $observation = @{ GuardCalls = 0; Deadline = $null; StopTime = $null }
        $script:arguments.Guard = {
            param($budget)
            if (++$observation.GuardCalls -eq 1) {
                $now = [DateTimeOffset]::UtcNow
                $observation.Deadline = $sim.Time + ($fractionalDeadline - $now).TotalSeconds
                # Cross the truncated deadline while the persisted deadline is still ahead.
                $sim.Time += [Math]::Max(0.0, ($wholeSecond - $now).TotalSeconds + 0.4)
            }
            return $true
        }.GetNewClosure()
        $request = $script:arguments.Request
        $script:arguments.Request = {
            param($method, $uri, $body, $budget)
            if ($method -eq 'POST') { $observation.StopTime = $sim.Time }
            & $request $method $uri $body $budget
        }.GetNewClosure()

        $result = Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly
        $result.quiescenceConfirmed | Should -BeTrue
        if ($Status -eq 'Completed') {
            $result.outcome | Should -BeExactly 'execution-completed'
            $result.stopAttempted | Should -BeFalse
            $result.terminalStatus | Should -BeExactly 'Completed'
            ($sim.Calls.method -join ',') | Should -BeExactly 'GET'
        }
        else {
            $result.stopAttempted | Should -BeTrue
            $observation.StopTime | Should -BeGreaterOrEqual $observation.Deadline
            $result.terminalStatus | Should -BeExactly 'Stopped'
        }
        $after = Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        $after.createdAtUtc | Should -BeExactly $saved.createdAtUtc
        $after.executionDeadlineUtc | Should -BeExactly $saved.executionDeadlineUtc
        $after.events[0].atUtc | Should -BeExactly $saved.events[0].atUtc
    }

    It 'rejects a changed preflight timeout policy during reconciliation before requests' {
        $script:arguments.PreflightTimeoutSeconds=120
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $count=$script:sim.Calls.Count
        $script:arguments.PreflightTimeoutSeconds=121
        { Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly } | Should -Throw '*match*'
        $script:sim.Calls.Count | Should -Be $count
    }
    It 'does not restart an expired original execution window when resuming' {
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $saved=Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json
        $oldStart=[DateTimeOffset]::UtcNow.AddMinutes(-2)
        $saved.createdAtUtc=$oldStart.ToString('o')
        $saved.executionDeadlineUtc=$oldStart.AddSeconds(4).ToString('o')
        $saved | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $script:receipt
        $script:sim.Status='Running'; $before=$script:sim.Time
        $result=Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly
        $result.outcome | Should -Be 'execution-timeout'
        $result.stopAttempted | Should -BeTrue
        $result.quiescenceConfirmed | Should -BeTrue
        ($script:sim.Time-$before) | Should -BeLessThan 1
        @($script:sim.Calls | Where-Object method -eq 'PUT').Count | Should -Be 1
    }
    It 'still stops a Running job when a saved receipt already has 2000 events' {
        $first=Invoke-ValidationJobLifecycle @script:arguments
        $saved=Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json
        $saved.events=@(1..2000 | ForEach-Object { @{atUtc='2026-10-21T00:00:00Z';code='job-Running'} })
        $saved | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $script:receipt
        $script:sim.Status='Running'
        $result=Invoke-ValidationJobLifecycle @script:arguments -ReconcileOnly
        $result.stopAttempted | Should -BeTrue
        $result.quiescenceConfirmed | Should -BeTrue
        $result.cleanupAllowed | Should -BeFalse
        $result.eventsOmitted | Should -BeGreaterThan 0
        $after=Get-Content -LiteralPath $script:receipt -Raw | ConvertFrom-Json
        $after.events.Count | Should -BeLessOrEqual 2000
    }
    It 'never logs unknown provider status text' {
        $script:sim.Status='unknown-sensitive-value'
        $result=Invoke-ValidationJobLifecycle @script:arguments
        $result.outcome | Should -Be 'unknown-status'
        Get-Content -LiteralPath $script:receipt -Raw | Should -Not -Match 'unknown-sensitive-value'
    }
}
