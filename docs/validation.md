# Validation

Use PowerShell 7.6 or later. To run the bundled-release tests, install and import
Pester 6.2.0 explicitly:

```powershell
Install-Module Pester -RequiredVersion 6.2.0 -Scope CurrentUser
Import-Module Pester -RequiredVersion 6.2.0
Invoke-Pester ./tests
```

Run the wrapper-owned validation entrypoint:

```powershell
.\scripts\Validate-Repository.ps1
```

It currently validates:

1. deployment-mode normalization and default resolution
2. PowerShell syntax for all scripts under `scripts/`
3. Bicep compilation through `az bicep build --file .\infra\main.bicep`
4. optional upstream Function App package build-only validation
5. optional upstream Automation runbook build-only validation
6. upstream dashboard template publisher contract validation
7. exact hosted dashboard asset-set validation

Run every locked-upstream contract in one command:

```powershell
.\scripts\Validate-Repository.ps1 -ValidateAllUpstreamContracts
```

This default path validates the committed source archive and rebuilds from it without fetching upstream source. `contracts/upstream-package.json` pins its SHA-256 and size to the immutable commit in `contracts/upstream-lock.json`. The supported Function App publish path instead verifies and deploys the prebuilt package pinned in `contracts/released-function-app.json`, so build-host module selection cannot change deployed bytes. A local checkout is only needed for an explicit development override.

The wrapper publish entrypoint also supports a no-change planning pass:

```powershell
.\scripts\Publish-Deployment.ps1 -ResourceGroupName <rg> -PlanOnly
.\scripts\Deploy.ps1 -PlanOnly
```

You can also validate the real upstream Function App package integration when you have a local `defender-reporting` checkout:

```powershell
.\scripts\Validate-Repository.ps1 `
    -ValidateFunctionAppPackage `
    -UpstreamRepositoryPath C:\path\to\defender-reporting
```

You can validate the upstream Automation runbook build contract the same way:

```powershell
.\scripts\Validate-Repository.ps1 `
    -ValidateAutomationRunbook `
    -UpstreamRepositoryPath C:\path\to\defender-reporting
```

You can request both build-only validations in one pass:

```powershell
.\scripts\Validate-Repository.ps1 `
    -ValidateFunctionAppPackage `
    -ValidateAutomationRunbook `
    -UpstreamRepositoryPath C:\path\to\defender-reporting
```

## Continuous validation

`.github\workflows\validate.yml` runs the complete locked-upstream suite on pull requests, pushes to `main`, weekly schedules, and manual dispatch. Configure branch protection so **Validate wrapper contracts / validate** is required before merging.

`.github\workflows\update-upstream.yml` tests the latest upstream release before changing the lock or opening a pull request. A new release is never promoted solely because it exists.

## Live Azure smoke validation

Run each viewer scenario separately. Before sending a viewer bearer, supply both
approved target values to `Test-LiveDeployment.ps1` or `Deploy.ps1 -RunSmokeTest`.
This includes external authentication and a hosted self-contained report.

- `-ExpectedHostedOrigin` takes the approved lowercase HTTPS Container App origin.
  An optional final slash is accepted. Omit credentials, port, path, query and fragment.
- `-ExpectedContainerAppResourceId` takes the full ARM ID of that same app.
  Use the subscription, resource group and app recorded in the private approval.

Obtain both values independently of the current deployment outputs and probe.
Neither the resource name nor the report fingerprint authorizes a bearer destination.
For example, the following synthetic values illustrate the input format.

```powershell
$approvedTarget = @{
    ExpectedHostedOrigin = 'https://ca.fixture.westus.azurecontainerapps.io'
    ExpectedContainerAppResourceId = '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg/providers/Microsoft.App/containerApps/ca'
}
```

Deploy validates the selected profile and target inputs before provisioning.
The smoke script uses the verified tenant and subscription to read the selected
app in the requested resource group. It compares the full ARM ID and ingress
with the approvals before blob checks, again before the root GET, and before
each subsequent GET. A mismatch stops the next request. The reads and requests
are separate operations. Blob HEAD requests establish presence only. The HTTP
probe disables cookies and redirects and never signs in.

| Case | Inputs to `Test-LiveDeployment.ps1` | Expected root response |
| --- | --- | --- |
| Anonymous | No bearer, `-RequireAnonymousDenial` | 401 or 403. The managed workflow can also record a verified login redirect separately. |
| Allowed viewer | Caller bearer, `-ViewerScenario AllowedViewer`, `-ExpectedHostedReportSha256` | 200 plus exact hosted report verification |
| Denied viewer | Caller bearer, `-ViewerScenario DeniedViewer` | 403 only |
| Wrong audience | Caller bearer, `-ViewerScenario WrongAudience` | 401 only |

`-AccessToken` remains a caller trust boundary. The scenario identifies a separately
approved test input. The wrapper cannot establish token claims, group membership,
or why the service refused a request. Never send a credential for another service.
Status checks read no bodies. Only an allowed viewer can record `ReportVerified`.
With a bearer, hosted and dual modes default to the allowed case. Both entrypoints
accept `-ViewerScenario` and require `-ExpectedHostedReportSha256` for the allowed
case. For wrapper-managed hosted auth, the deployment preflight rejects a bearer
combined with `-RunSmokeTest -RequireManagedHostedAuth` before provisioning or
publication. Run the managed anonymous smoke without a bearer and verify the
viewer separately. Existing externally managed auth choices remain in effect.

Preflight uses the raw compute, web and package inputs for a new provision.
With `-SkipProvision`, current resolved outputs take precedence. Deploy checks
the selected inputs again before provisioning and refreshes the effective mode
and managed auth choice before publication and before smoke. A conflicting
selection or failed azd read stops the next stage. A previous non-hosted output
cannot turn managed anonymous enforcement on a new hosted route into a
reachability check.

### Optional protection sweep

For hosted and dual reports, add `-SweepHostedProtection` to either entrypoint.
Use an anonymous check or a separate `-ViewerScenario DeniedViewer` check with
its approved bearer and target. The default status check samples only the root.
The sweep checks the root and all six fixed required assets. It stops at the
first failure, including a public asset behind a protected root.

- Anonymous requests require 401 or 403 on each route, even without
  `-RequireAnonymousDenial`. The existing `-AllowManagedLoginRedirect` option
  also accepts a redirect to the same origin's exact `/.auth/login/aad` path.
  Deploy enables that exception for managed anonymous enforcement only.
- A denied viewer requires 403 on every route. A redirect or 401 fails.
  Wrong-audience checks remain root-only. Allowed viewers already verify all
  seven responses against the approved report. Neither supports the switch.

`HostedObservation.RouteChecks` records the fixed route, status and reason
for each successful check. `ProtectionSweepPassed` requires all seven. Root
flags retain their root meaning. Failure observations identify the failing
asset and status when available. No sweep verifies report contents or proves
coverage of optional assets, other routes or future requests.

### Expected hosted report

For offline synthetic validation, obtain the expected fingerprint from the
approved generator output, independently of the HTTP response. Use the exact
compute lane and ingress root. The directory must contain the hosted HTML,
its assets and its private `.html.validation.json` sidecar from the locked generator.

```powershell
$expected = .\scripts\Get-HostedReportFingerprint.ps1 -Directory $approvedOutput `
    -ComputeKind functionapp -Origin https://ca.fixture.westus.azurecontainerapps.io
```

Supply `$expected.ReportSha256` through `-ExpectedHostedReportSha256`. Keep the
expected value tied to the approved run. The fingerprint identifies output
bytes. Two executions with identical bytes produce the same value. Establish
freshness separately by linking the approved native execution to the published
generation and storage version. The sidecar stays local. Its normalized
payload SHA-256, dashboard SHA-256, parity flag and counts must agree with the
decoded rows and lookups and the summary. The fingerprint binds the upstream
commit, compute lane, origin, root HTML bytes, and paths and exact bytes of all
six required assets. The two optional PDF assets are outside this check.

The allowed probe reads at most seven fixed routes within a shared 30-second
HTTP deadline. Limits are 1 MiB of HTML, 2 MiB of summary JSON, 4 MiB per runtime
or vendor asset, 8 MiB of compressed payload and 32 MiB after decompression.
JSON depth is capped at 32. Unknown layouts, duplicate JSON properties, empty
reports, oversized responses and mixed generations fail verification.

Keep the full smoke result private. Use only `HostedObservation` for a reduced
summary or `$_.Exception.Data['HostedObservation']` for HTTP failures. It omits
identities, origin, redirects, credentials and bodies. The observations do not
complete the native workload, audience policy or lifecycle evidence for #25 or #27.

`.github\workflows\live-smoke.yml` provides scheduled and manual OIDC-backed coverage. It is opt-in: set repository variable `AZURE_SMOKE_ENABLED=true`, configure `AZURE_LOCATION` and `AZURE_SMOKE_RESOURCE_GROUP`, and provide federated-identity secrets `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, and `AZURE_SUBSCRIPTION_ID`. Use a dedicated disposable environment and least-privilege identity.

Local validation proves:

- `azure.yaml` hook inputs are normalized
- the wrapper scripts parse
- the Bicep matrix compiles
- the upstream Function App package contract still builds
- the upstream Automation runbook contract still builds
- template metadata and hosted assets remain compatible

Optional live publish validation can now exercise the full Flex Consumption publish path, the Automation publish path, and the hosted Container App surface once a real Azure environment exists and the signed-in operator has blob data access to the wrapper storage account.

Live validation is intentionally separate because it mutates Azure resources and requires credentials; ordinary pull-request validation remains deterministic and Azure-free.

## Manual-only Automation validation (issue #26)

For a separately approved, isolated `automation` / `none` / `selfcontained`
validation cell, pass `-ManualOnly` to `Deploy.ps1`, `Publish-Deployment.ps1`, or
`Publish-AutomationRunbook.ps1`. `auto` is accepted when it resolves to
`selfcontained`. This explicit switch is not persisted in the azd environment.
Omitting it preserves the production daily-schedule behavior. For publication
through `Deploy.ps1`, also pass `-SkipProvision` and use a separately provisioned
isolated account. This keeps infrastructure changes outside manual-only admission.

The maintained publisher still builds, verifies and publishes the locked
runbook, its runtime, templates and variables. It creates no schedule, schedule
association or job, and does not disable or delete existing scheduling. Before
publication, it requires complete, empty inventories of schedules, job-schedule
links and [webhooks](https://learn.microsoft.com/en-us/rest/api/automation/webhook/list-by-automation-account?view=rest-automation-2024-10-23).
It checks again immediately before publishing the runbook. Existing triggers,
duplicate properties, and failed, malformed or partial inventories stop publication. Use a new
dedicated account and coordinate exclusive access during the operation. A
concurrent change can still be detected after templates or the draft were staged.

`-BuildOnly` and fully specified `Publish-Deployment.ps1 -PlanOnly` remain offline.
Their output describes the requested mode; it does not establish Azure scheduling
state. `Deploy.ps1 -PlanOnly` still performs its existing guarded infrastructure
preview. Do not rerun normal publication without `-ManualOnly` during this cell:
normal publication intentionally enables the daily schedule.

After separate approval, manually start the published runbook through the
[Azure Automation ARM Jobs API](https://learn.microsoft.com/en-us/rest/api/automation/job/create?view=rest-automation-2024-10-23),
using the same explicit subscription/tenant and fresh Enabled-state guard before
each mutation. This supports Entra authentication without a Function host key,
Automation webhook, storage key or new credential. Bind the exact account,
runbook and job ID; reconcile an uncertain job submission rather than replaying it.
Keep any bounded job count, timeout/stop policy and cleanup in the approval packet.

A synthetic existing-export smoke must explicitly pass `UseExistingExportsOnly=true`,
`IncludeAdvancedHunting=false`, `UseDirectMergeDeviceLookup=false`,
`DashboardDeliveryMode=SelfContained` and `Export=BlobStorage`, with only approved
synthetic inputs in the isolated account. It exercises the native runtime,
managed-identity storage access and report output, not real Defender API access,
live data export, daily scheduling or the other deployment-matrix cells.
No deployment, job, role grant, data upload or cleanup is authorized by this
documentation or by passing offline tests.

## Automation runtime storage permissions

### Offline synthetic export input gate

Before requesting a live synthetic Automation cell, validate a tiny procedural
dataset produced by the locked upstream release. The upstream
`Generate-SyntheticLargeExports.ps1 -IncludeRawRows` creates canonical current and
history data; `New-SyntheticLegacyVulnSnapshotSet.ps1` materializes dated raw-export
blobs and `New-SyntheticUploadManifest.ps1 -Mode RawReplay` selects the uploads.
Use new output directories and preserve the locked archive. The locked legacy
snapshot helper has a scalar `.Count` failure when exactly one date is selected;
use two explicit dates and independently calculate the eligible rows on each date.
Do not rename an uncompressed sample or a canonical current file to imitate a raw
export. Copy the generated synthetic machine snapshot into the raw-export directory.
Omit enrichment inputs when qualifying the cell with Advanced Hunting disabled.

Run the wrapper's offline gate with independently established counts:

```powershell
./scripts/Test-SyntheticExportFixture.ps1 `
    -DatasetPath <fixture-directory> `
    -UploadManifestPath <raw-replay-upload-manifest.json> `
    -ExpectedDeviceCount <device-count> `
    -ExpectedVulnerabilityRows <total-input-rows-across-dated-files>
```

This accepts only genuine bounded GZip UTF-8 NDJSON machine/datetime-group export
inputs. It verifies the upstream manifest's paths, byte sizes and hashes, exact
input membership, object records, synthetic machine identities and vulnerability
references, and expected counts. It emits a sorted row-content digest. Retain that
digest with the reviewed fixture, then pass
`-ExpectedVulnerabilityContentSha256 <digest>` to detect changed content even when
someone regenerates the transport manifest. The vulnerability digest is a row
multiset and does not bind filenames or machine content. For the whole approved
input set, retain `fixtureSha256` and require `-ExpectedFixtureSha256 <digest>`;
this binds every selected filename, compressed byte size and SHA256, including
machine content and date/group distribution. The GZip decoder uses .NET framing
behavior and does not enforce a canonical single-member/no-trailing-bytes format;
retain the reviewed per-artifact hashes and whole-fixture identity for approval.
The only extra local file allowed is
the upstream `synthetic-legacy-manifest.json`; it is not uploaded by RawReplay.

Input-row counts include repeated observations across dates. They are not an
expected final dashboard count; use the locked upstream semantic/source projection
checks to determine report expectations. This gate performs no Azure operations
and does not qualify job lifecycle, freshness, output correctness or cleanup.
Before live execution, separately qualify exact-target submission/reconciliation,
absolute timeout with confirmed stopping, remote control-blob and schedule/input
preflight, semantic output checks and owned-fixture cleanup. No upload, job,
permission, publication, deployment or deletion is authorized by passing this gate.

The [synthetic job lifecycle core](automation-job-lifecycle.md) separately
qualifies single-ID submission/reconciliation and timeout/stop behavior using
bounded offline adapters. It has no live Azure transport or cleanup implementation.

New Automation deployments assign the runbook's managed identity **Storage Blob
Data Contributor** on the wrapper storage account, without the redundant Blob
Data Owner assignment. The locked runbook uses bearer-authenticated Blob
operations to list/read inputs and templates, write exports/status/cache/report
blobs, and delete or migrate its old artifacts. Those operations are covered by
[Blob Data Contributor](https://learn.microsoft.com/en-us/azure/role-based-access-control/built-in-roles/storage#storage-blob-data-contributor).
The [operation-to-permission mapping](https://learn.microsoft.com/en-us/rest/api/storageservices/authorize-with-azure-active-directory#permissions-for-calling-data-operations)
also covers the optional blob tier set during upload. The runbook does not set
filesystem ownership or ACLs, which are among the additional
capabilities supplied by Blob Data Owner. This does not alter Defender API
application permissions, dependency selection or native qualification gates.

Automation gets the same storage role with or without a hosted dashboard. The
Container App separately gets Blob Data Reader only when `WEB_KIND=containerapp`.
Function and deployer role assignments, default daily scheduling, and manual-only
publication behavior are unchanged. `tests/AutomationRbac.Tests.ps1` compiles the actual Bicep
module graph and checks the enabled role IDs, account scope, identity binding
and unchanged Function/deployer role sets. Bicep must be installed before tests;
the tests perform no login or deployment.

**Existing deployments require a separate migration decision.**
[Incremental ARM deployment](https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/deployment-modes)
does not remove a previously created Blob Data Owner assignment when the template
stops requesting it. Do not claim a redeployment revoked that role.
Any removal must be separately approved for the exact owned assignment, scope
and principal, after verifying Contributor access and unrelated/inherited grants.
This source change performs no live role removal or other permission mutation.
Prefer a new isolated account for the first approved native validation cell.

## Explicit operator publication target (issue #23)

All maintained publication entrypoints accept `-SubscriptionId` and `-TenantId`.
When omitted, they resolve `AZURE_SUBSCRIPTION_ID` and `AZURE_TENANT_ID` from the
process or selected azd environment. CLI defaults never establish approval and
are never changed. `Deploy.ps1` additionally requires the selected azd environment
to match both selectors before provisioning. When a resource group is supplied,
the selected azd environment must also name that group before provisioning or
preview. Publication-only execution can use `-SkipProvision`. The read-only
smoke entrypoint receives the same selectors.

The local operator guard adapts the subscription/tenant/Enabled checks reviewed
in azd-reference commit `59522c4` (PR #131). A scoped CLI account check and a newly
acquired, metadata-verified ARM token precede a fresh subscription GET. Only an
exact subscription ID, tenant ID and `Enabled` state pass. Every mutation gets
another fresh check, including cache hits, template files and OneDeploy retries.
Discovered compute/storage IDs must match the requested subscription, resource
group, type and name. Public-cloud storage endpoints must match the bound account.
Graph tokens are selected by tenant (CLI disallows combining tenant and subscription
selectors); ARM/storage tokens are selected by subscription and verify both fields.
Caches include resource, subscription and tenant. This operator-only adaptation does
not import the unrelated hosted runtime or require a network fetch from Reference.

The frozen upstream template publisher uses ambient authentication. The maintained
wrapper therefore reuses its offline template-state/manifest helpers but owns the
bound HTTP uploads. The upstream archive, release package, compatibility hashes and
manifest shape are unchanged; no upstream publishing/authentication helper is called.
Metadata is written only after all uploads succeed. Publication errors fail closed
without fallback login or automatic replay of template uploads.

`-BuildOnly` remains authentication-free. Fully specified non-hosted
`Publish-Deployment.ps1 -PlanOnly` is offline; plans requiring discovery or hosted
auth inspection require target validation. Hosted planning never uploads templates.
`Validate-Repository.ps1 -ValidateAllUpstreamContracts` remains offline (Bicep and
local Az.Accounts build input are required). Automatic deployer identity discovery
is confined to preprovision and uses the verified target; ordinary validation does
not consult ambient identities.

`tests/PublisherTarget.Tests.ps1` invokes actual maintained entrypoints using strict
native/HTTP tripwires. It covers malformed/missing selectors, cached Enabled versus
fresh Disabled, wrong/malformed/failed ARM reads, wrong token metadata, exact resource
bindings, state changes after the first write, cross-target cache isolation,
non-default valid targets, Function/Automation orchestration, hosted auth and offline
paths. Tests do not authenticate or perform live writes. Passing source tests or CI
is not publisher/Azure qualification; issue #20 and REPORT-002 retain the approved
native deployment, workload, delivery and cleanup gates.

### Managed hosted authentication

Before publishing, confirm the viewer policy with the owner. Set
`HOSTED_AUTH_SECURITY_GROUP` to the approved security group object ID or a
unique name. For approved tenant-wide access only, leave the group unset and
set `HOSTED_AUTH_ALLOW_TENANT_WIDE=true`. Missing and conflicting selections
stop publication. The publisher never disables an assignment requirement.
Keep target and viewer identifiers private.

The manual and scheduled live-smoke runs use the same selection. Set the
private `HOSTED_AUTH_SECURITY_GROUP` Actions secret to the approved group
(prefer its object ID), or set the `HOSTED_AUTH_ALLOW_TENANT_WIDE` Actions
variable to `true` with explicit approval and leave the group unset. Both
steps receive the selection through their environment. The first checks it
before Azure login. Neither selection is written into the workflow or azd
defaults. The viewer group is resolved against Entra only during publication.

`Deploy.ps1` checks the raw hosted selection before provisioning, even when
smoke or publication is skipped. It rechecks the effective selection before
publication. Direct azd preprovision and predeploy hooks validate before
persisting defaults. Existing-surface smoke alone, external auth and
non-hosted deployments do not require a managed audience.

The managed publisher checks the target and selection before template or
Graph writes. Reusing an app requires the exact callback, single-tenant sign-in
and agreement with any existing hosted client ID. Existing restricted
inventories must be readable before modifying the registration. A newly
created enterprise app gets its first inventory check once its ID exists,
before consent or assignment changes. Before each dependent Graph or auth
configuration write, the publisher checks ingress and compares all current
auth configuration properties with the initial snapshot, including the
distinction between a missing and a disabled configuration. Key order and
unrelated resource metadata do not affect the comparison. A changed policy
stops the next write even if the client and enabled flag are unchanged.
The read and write are separate operations. A concurrent change after the
final read can still race the write.

The [Container Apps 2024-03-01 schema](https://learn.microsoft.com/en-us/azure/templates/microsoft.app/2024-03-01/containerapps/authconfigs#globalvalidation)
uses `unauthenticatedClientAction`. It does not define `requireAuthentication`.
Managed publication enables the platform and Entra provider, sets
`RedirectToLoginPage`, names the Entra provider and excludes no paths.
Microsoft describes a [login redirect as authentication enforcement](https://learn.microsoft.com/en-us/azure/container-apps/authentication#authorization-behavior).

After the PUT the publisher reads the same app and `authConfigs/current`.
It verifies that policy, the exact tenant issuer and sole client audience,
the dedicated registration and callback, and the enterprise app assignment
requirement. Additional Entra validation restrictions stop verification.
Restricted mode requires exactly one default-role grant to the selected group
across all pages. Unexpected grants or callbacks are never removed.

Incomplete or inconsistent reads stop publication. Changes may already have
been applied. Inspect the approved target privately before any retry. Planning
and skipped setup provide no managed verification. Offline checks cannot
establish live persistence, anonymous route protection, viewer membership or
workload provenance. Each requires separate authorization and evidence.

For the hosted Easy Auth cells, use `Test-LiveDeployment.ps1 -RequireAnonymousDenial`
with the exact target selectors and no bearer. This requires HTTP 401 or 403,
records the exact Container App and storage resource IDs, and reads no response
body for this anonymous check. A redirect is an observation, not explicit denial. The OIDC workflow opts into
managed hosted authentication enforcement through `Deploy.ps1 -RequireManagedHostedAuth`.
For a hosted deployment with wrapper-managed auth, the anonymous request must
return 401 or 403, or redirect to the exact same-origin Entra login path
(`/.auth/login/aad`). The smoke check never follows the redirect. It records a
verified login redirect separately from HTTP denial. Non-hosted deployments,
skipped auth management, and generic callers retain their existing smoke checks.
The allowed viewer, denied signed-in viewer, exact workload output, rerun and
cleanup still need their own evidence.
