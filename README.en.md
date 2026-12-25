# CloudSyncStaging

[日本語](README.md) | English

Microsoft Entra Cloud Sync has no staging mode like the one in Microsoft Entra Connect Sync. This tool is a "pseudo staging mode":
before a change to the sync rules (attribute mapping expressions, scope) reaches production, it shows which attributes of which users the change affects, and how.

While you check, the sync job stays paused. When you finish checking, you publish the change and resume the job (or undo the change and resume).

- Status: the CLI, the HTML report, and the Web UI (including the Expression builder) have been tested end to end in a test tenant. There is also a setup script for the app registration, browser sign-in, and an English display.
  It can also check the scope against limits and compare before a migration from Connect Sync ("[Scope and limits checks, pre-migration comparison](#scope-and-limits-checks-pre-migration-comparison)")
- Scope: users and groups (for groups, see "[Groups](#groups)"; contacts are not supported)
- How to set up a test environment and the demo steps: [demo/README.md](demo/README.md) (Japanese)
- Blog article (draft): [docs/blog/article.md](docs/blog/article.md) (Japanese). Screenshots and videos for each step are in [docs/blog](docs/blog/README.md) (Japanese)

![The Web UI. The top bar shows the sync job and staging status, with the Expression editor below](docs/screenshots/en/03-staging.png)

## How it works

| Step | Method |
| --- | --- |
| Scope evaluation (OUs, groups, scoping filters) | Reproduced locally |
| Matching | Source anchor (mS-DS-ConsistencyGuid, or the Base64 of objectGUID if it is not set) against onPremisesImmutableId in Entra |
| Attribute expressions | `[attribute]` references and constants are evaluated locally, and functions with the Graph parseExpression API. Results are cached by expression and input, and calls that are not in the cache are made together, in parallel, before the evaluation. With many users, functions can also be evaluated locally (simulation), with only samples checked by the API ("[How expressions are evaluated](#how-expressions-are-evaluated)") |
| Diff | Compares the results of the current rules, the results of the proposed rules, and the current values in Entra |
| Sync control | Pause (pause), resume (start), restart from scratch (restart), and rule updates (schema PUT). For what each one does, see "[How to resume](#how-to-resume)" |

In Cloud Sync, the user mappings are in two object mappings whose target is User (users and inetOrgPersons), with the same expressions.
If you change only one of them, the service combines them into `Coalesce(<inetOrgPersons expression>, <users expression>)`, and the original value takes precedence.
When this tool changes a mapping, it sets the same expression in both. When it reads a schema whose expressions differ, it shows a warning and evaluates the expression combined with Coalesce.

## Safeguards

- The tool only reads AD
- Graph calls, both reads and writes, are limited by an allowlist (`src/CloudSyncStaging/Private/Graph.ps1`). The only writes are:
  - Pausing (pause) and resuming (start) the sync job
  - Restarting the sync job from scratch (restart), only with an empty resetScope (the same as "Restart provisioning" in the portal: it clears the record of how far the sync has progressed and re-evaluates everyone).
    The tool does not send ForceDeletes (which pushes through pending deletions), ConnectorDataStore (which clears the cache), or similar options
  - Schema updates (PUT). Before sending, the tool always backs up the current schema to the workspace folder. After sending, it reads the schema back to check that the expressions were saved exactly as sent
- Write commands support `-WhatIf` and `-Confirm` (they ask for confirmation by default)
- Tokens are kept only in memory. They are never shown on screen or written to logs or files
- The Web UI listens only on 127.0.0.1 and is not registered as a service (it runs only while `Start-CssWebUI` is running).
  The API accepts only calls that carry a token created at each startup, and it also checks the Host header and Origin (to reject calls from other sites and from DNS rebinding).
  Sync control actions run only after you review what they do in a confirmation dialog on screen.
  However, the tool cannot block connections from other processes or users on the same PC (on a PC that other people also use, select "Quit" as soon as you finish)

## Requirements

- PowerShell 7.5 or later
- An app registration (public client) in your organization, with admin consent granted for the Microsoft Graph delegated permissions
  Synchronization.ReadWrite.All, Application.Read.All, and User.Read.All
  (parseExpression returns 401 with Synchronization.Read.All; for details, see `spike/README.md` (Japanese)).
  For how to create it, see "[Preparation (app registration)](#preparation-app-registration)"
- A machine that can read AD (a domain-joined machine). If the machine that runs the tool cannot reach AD, export an AD snapshot with `tools/Export-CssAdSnapshot.ps1`
  (it also runs on Windows PowerShell 5.1) and use that
- To evaluate groups, the delegated permission GroupMember.Read.All (with admin consent) is also needed (see "[Groups](#groups)")

- For the Web UI, Pode 2.x (`Install-PSResource Pode -Scope CurrentUser`).
  **Pode is open-source software (MIT license), not an official Microsoft product** (https://github.com/Badgerati/Pode). Tested with 2.14.2

## Preparation (app registration)

CloudSyncStaging signs you in as yourself through an app (public client) registered in your organization (delegated permissions).
You can create the app registration with the setup script or in the portal. The setup script creates it with the following settings. Use the same settings when you create it in the portal (you can skip public client flows if you don't use device code).

| Setting | Value | Purpose |
| --- | --- | --- |
| Supported account types | Single tenant | Only accounts in your organization can sign in |
| Redirect URI | `http://localhost` on the "Public client/native (mobile & desktop)" platform | Where the browser returns after sign-in. The tool listens on a free port on this PC (a localhost redirect URI matches any port) |
| Allow public client flows | Yes | Required for device code sign-in (`-UseDeviceCode`) |
| API permissions | Microsoft Graph delegated permissions Synchronization.ReadWrite.All, Application.Read.All, User.Read.All | Reading and writing the sync job and schema and evaluating expressions, finding the Cloud Sync configuration, reading users in Entra |
| Admin consent | Tenant-wide | All three permissions require admin consent ([Microsoft Graph permissions reference](https://learn.microsoft.com/graph/permissions-reference)) |
| (To evaluate groups) API permissions | Microsoft Graph delegated permission GroupMember.Read.All, with admin consent | Reads Entra groups and their members. The script adds it with `-IncludeGroups` |

No secrets or certificates are created (a public client does not need them).
The permissions are delegated, so you can do only what the signed-in user's roles allow. To evaluate expressions (parseExpression), and also to pause the sync job or change the rules,
you need one of these roles: Hybrid Identity Administrator, Application Administrator, or Cloud Application Administrator ([parseExpression](https://learn.microsoft.com/graph/api/synchronization-synchronizationschema-parseexpression)). People who only review the diff need one of these roles too.

### Create it with the script (`tools/Register-CssApp.ps1`)

```powershell
./tools/Register-CssApp.ps1 -TenantId <tenant ID>                     # Creates the app registration "CloudSyncStaging" and grants admin consent after you confirm
./tools/Register-CssApp.ps1 -TenantId <tenant ID> -ClientId <app ID>  # Checks the settings and consent of an app registration created in the portal, and fixes only what is missing
./tools/Register-CssApp.ps1 -TenantId <tenant ID> -WhatIf             # Shows only what it would create and consent to (it still signs in and reads)
./tools/Register-CssApp.ps1 -TenantId <tenant ID> -ClientId <app ID> -IncludeGroups   # Also adds GroupMember.Read.All to evaluate groups
```

- The script signs in with the default browser (with "Microsoft Graph Command Line Tools", the Microsoft Graph PowerShell app,
  requesting the delegated permissions Application.ReadWrite.All and DelegatedPermissionGrant.ReadWrite.All).
  The person who signs in needs one of these roles: Cloud Application Administrator, Application Administrator, or Privileged Role Administrator
- If an app registration with the same name exists, the script uses it and adds only the missing settings (redirect URI, public client flows, permissions)
- The script writes to Graph only to create and update the app registration and the enterprise application (service principal), and to grant admin consent.
  Before writing, it shows what it will do and asks for confirmation (`-Force` skips the confirmation). This script is a setup tool that runs outside the tool's Graph allowlist,
  and the tool itself (`src/CloudSyncStaging`) never calls it
- By default, the script grants admin consent through Graph (`oauth2PermissionGrants`). With `-ConsentInBrowser`, it opens the Microsoft consent page in the browser to grant it instead.
  With `-SkipConsent`, it does not grant consent and shows the steps and URL for asking another administrator
- Where a browser cannot be opened, use `-UseDeviceCode` to sign in with a device code
- The script runs on PowerShell 7 alone and needs no other modules. It does not display the token, and it clears the token from memory when it finishes

### Create it in the portal

1. In the [Microsoft Entra admin center](https://entra.microsoft.com), go to "Entra ID" > "App registrations" > "New registration". Enter a name (for example, CloudSyncStaging),
   select "Accounts in this organizational directory only (Single tenant)" as the account type, enter `http://localhost` as the redirect URI on the "Public client/native (mobile & desktop)" platform,
   and select "Register"
2. If you also use device code sign-in, go to "Authentication" > "Settings", turn on "Allow public client flows", and save
3. Go to "API permissions" > "Add a permission" > "Microsoft Graph" > "Delegated permissions",
   add Synchronization.ReadWrite.All, Application.Read.All, and User.Read.All, and select "Grant admin consent for <tenant name>"
4. On "Overview", note the "Application (client) ID" and the "Directory (tenant) ID"

After you create it in the portal, run `./tools/Register-CssApp.ps1 -TenantId <tenant ID> -ClientId <app ID>` to check the settings and consent.

### Sign-in

`Connect-CssGraph` (and `Start-CssWebUI` with `-TenantId` and `-ClientId`) opens the Microsoft sign-in page in the default browser.
After you sign in, the browser returns to `http://localhost:<port>`, and the tool receives the response on this PC and exchanges it for a token
(authorization code with PKCE; the same flow a desktop app uses when it signs in with the system browser through MSAL).
If the browser does not open, open the URL that is shown. If you cannot use a browser, or to sign in on another device,
add `-UseDeviceCode` to sign in with a device code. Tokens are kept only in memory.
In a PowerShell session that is already signed in, `Start-CssWebUI` uses the current sign-in (it does not sign in again, even with `-IncludeGroups`).
To add the permission to read groups, start the Web UI in a new PowerShell session.

## Usage (Web UI)

```powershell
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Start-CssWebUI -TenantId <tenant ID> -ClientId <app ID>                # Signs in and opens the Web UI in the default browser
Start-CssWebUI -AdSnapshotPath .\ad-snapshot.json                      # After Connect-CssGraph. When AD can't be reached
Start-CssWebUI -ThrottleLimit 16                                       # Number of parallel parseExpression calls in Single-user test and Full run (default 8)
Start-CssWebUI -TenantId <tenant ID> -ClientId <app ID> -IncludeGroups   # Also evaluates groups (also requests GroupMember.Read.All)
```

| Screen | What you can do |
| --- | --- |
| "Objects" at the upper right (shared by all tabs) | Switches the objects to evaluate between users and groups (see "[Groups](#groups)") |
| Top bar (shared by all tabs) | Sync job status (Active or Paused, Last run, Quarantine), time since the job was paused ("Paused for"; red after 1 hour), and staging status. "Start staging", "Publish and resume", "Undo and resume", "Pause", "Resume" |
| Expression editor | Mapping list and expression editing. When you stop typing, it shows the result before the change, the result of the expression you are editing, and the current value in Entra side by side for a sample user. Saving puts the expression in both users and inetOrgPersons in the proposed schema (`schema-proposed.json`). The Expression builder lets you build an expression by choosing functions. You can also import and export the proposed schema as JSON |
| Single-user test | For one user: scope, matching, before and after values of each attribute, and the current value in Entra |
| Full run | Evaluates everyone who could be in scope, shows progress, and opens the HTML report in the page (it also creates JSON and CSV). Select "Include unchanged attributes and users" to also put unchanged attribute rows and users with no change in the report. Select "Pre-migration comparison" to run the same evaluation as `Invoke-CssDiff -Migration`. "Evaluation", "Samples per expression", and "OU to evaluate" choose how expressions are evaluated and which users ("[How expressions are evaluated](#how-expressions-are-evaluated)"). "Check" above it checks the scope and limits |

- Publishing and undoing run after you review the change (expressions before and after, OUs, scoping filters) in a confirmation dialog and choose how to resume ("Resume (start)", "Restart from scratch (restart)", "Don't resume (stay paused)").
  The bottom of the dialog shows whether the operation writes to Graph
- "Import JSON" makes a schema JSON file (the response from a GET on the job, or an edited copy) the proposed schema. Before the import, a confirmation dialog shows the changes since staging started and any warnings (such as expressions that differ between users and inetOrgPersons).
  The previous `schema-proposed.json` is backed up to `backups/`. A schema with a different source directory (AD domain) is not imported. "Export JSON" saves the current proposed schema
- If the job's schema changes during staging (for example, when it is edited in the portal), select the "Reload status" button (circular arrows) in the top bar. The changes and warnings appear below the Expression editor (the job's schema is cached for 20 seconds).
  Select "Import the job's schema" to make it the proposed schema and keep editing it in the Expression editor (a mapping where only one of users and inetOrgPersons changed shows "2 expressions"; save it again to put the same expression in both).
  If the job's schema has not changed since the import, publishing writes it as is
- Even when you are not staging, you can try expressions and run Single-user test and Full run (they evaluate with the job's current schema and compare the results with the current values in Entra. You specify the attributes to evaluate or choose all mappings)
- After publishing or undoing, Single-user test and Full run compare the schema from when staging started with the job's current schema
- "Quit" stops the server. If the sync job is still paused at that point, a warning appears in the console
- The button at the top right switches the color mode (match the OS setting → light → dark). The choice is saved in the browser and also applies to the Full run report
- The "English" and "日本語" buttons at the top right switch the display language (see "[Display language](#display-language)")

### How to resume

You choose this when you publish, undo, or resume. In the CLI, use `-Restart` on `Publish-CssStaging`, `Undo-CssStaging`, and `Resume-CssSyncJob`, and `-NoResume` on `Publish-CssStaging` and `Undo-CssStaging`.

| Option | What happens |
| --- | --- |
| Resume (start; default) | Continues syncing from where it stopped. The next run starts in about a minute, and AD changes made while the job was paused flow to Entra. In a test tenant, after attribute expressions were changed, that run processed everyone in scope with the new expressions |
| Restart from scratch (restart) | Clears the record of how far the sync has progressed and starts a run right away. That run re-evaluates everyone in scope, including users that have not changed in AD. It also clears the records of users waiting for a retry after a failed run, and temporarily releases the job from quarantine if it is quarantined. This is the same as "Restart provisioning" in the portal. With many users, that run takes longer. You don't need it just to publish attribute expressions (confirmed in a test tenant). It is recommended when you change the scope (see below) |
| Don't resume (publish and undo only) | Only updates the rules (or restores them) and keeps the sync job paused. Values in Entra don't change until you resume |

restart sends an empty `resetScope` to the Graph [restart](https://learn.microsoft.com/graph/api/synchronization-synchronizationjob-restart) API.
When it is empty, the result is the same as "Restart provisioning" in the portal, and is close to clearing `Watermark` (how far processing has gone), `Escrows` (failures waiting for a retry), and `QuarantineState` (quarantine) ([synchronizationJobRestartCriteria](https://learn.microsoft.com/graph/api/resources/synchronization-synchronizationjobrestartcriteria)).
For about a minute right after a restart, the status of the last run is Failed (the screen shows "Just restarted"; it is not a failure).
When you change the scope (OUs, groups, or scoping filters), the Cloud Sync configuration guide recommends restarting provisioning to start syncing the changes right away ([Provision Active Directory to Microsoft Entra ID - Configuration](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/how-to-configure)). How a scope change behaves when published with start only has not been tested yet.

### Visual design

The Web UI and the HTML report follow [Primer](https://primer.style/), GitHub's design system.

- Colors, sizes, corner radii, and shadows use Primer design tokens (CSS variables). There are two sets, light and dark
- Buttons, labels, tabs (UnderlineNav), banners (Flash), dialogs, and toasts are written in the tool's own CSS to match the shapes of the Primer components (Primer's CSS and React components are not included)
- Icons are [Octicons](https://primer.style/octicons/)
- Category colors use Primer's semantic colors (Create is success, Leaves scope is danger, Attribute update is attention, Cannot determine is done, and Value in Entra changes is accent)

The tokens and icons are extracted from the npm packages @primer/primitives and @primer/octicons with `tools/Build-PrimerAssets.ps1`, keeping only what this tool uses,
into `src/CloudSyncStaging/Web/primer.css` and `octicons.js`
(the full packages are large and cannot be embedded in a single-file report). Both are **GitHub OSS (MIT license)**,
and the top of each of the two files contains the package version and the full license text. No network access is used at run time.
When you change the tokens or icons in use, edit the list at the top of the script and rebuild them (see the script's help for the steps).

### Expression builder

Select "Expression builder" in the Expression editor to open it. Choose a function, choose a kind for each argument (Attribute, String, Number, Expression, Current expression, Comparison, Omit), and enter values.
The resulting expression appears as you go. Select "Replace the expression" or "Insert at the cursor" to put it into the expression you are editing, and the tool evaluates it again with the sample user (it is not saved yet).

- Attribute suggestions are the AD user and inetOrgPerson attributes in the schema (with their type and whether they are multivalued)
- With "Current expression" as an argument, you can wrap the current expression (for example, turn the current `Trim([department])` into `Join(" ", Trim([department]), "(staged)")`)
- For IIF conditions, "Comparison" builds `[attribute]="value"` or `[attribute]<>"value"`
- The functions are those in the Microsoft Learn list of Cloud Sync expressions, plus Coalesce and IgnoreFlowIfNullOrEmpty, which the default schema uses.
  The builder does not offer forms that parseExpression in Cloud Sync does not accept (the comparison argument of InStr, passing a comparison to CBool).
  In Cloud Sync, FormatDateTime takes four arguments (value, date and time style, input format, output format)

![The Expression builder with Join selected, the current expression as the first value, and a string as the second](docs/screenshots/en/04-builder.png)

For an input that makes the evaluation reach the Error function, parseExpression does not fail. It returns, as the value, a GUID that differs on each call.
If an expression contains Error and the result is a GUID that is not in the input, this tool shows it as "cannot evaluate (the Error function was selected)".

For an expression where the second or third argument of IIF is empty (such as `IIF(IsPresent([pwdLastSet]), FormatDateTime(…), )` in the default LastPasswordChangeTimestamp),
parseExpression returns `ExpressionInvalid: A required parameter is missing` (it accepts empty arguments of other functions).
This tool sends empty IIF arguments as a marker string and treats a result that equals the marker as "no value" (for the attribute with that expression, a note says that the marker was used for the evaluation).

Expressions that refer to attributes that exist only in the job's schema (such as attributes from an AD schema extension) can also be evaluated. parseExpression uses the attribute values passed as input as is,
and the result is the same even for names that are not in the template schema (confirmed on 2026-12-18 in Zava with an attribute name that is not in the schema).

## Usage (CLI)

```powershell
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Connect-CssGraph -TenantId <tenant ID> -ClientId <app ID>
Get-CssSyncJobStatus

# 1. Start staging: back up the current schema to ./staging and pause the sync job
Start-CssStaging

# 2. Change the rules: set the same expression in both users and inetOrgPersons (you can also edit in the portal)
Set-CssUserMapping -TargetAttribute Department -Expression 'Join(" ", Trim([department]), "(staged)")'
Import-CssProposedSchema -Path .\schema-edited.json   # Use a schema JSON file created elsewhere as the proposed schema
Import-CssProposedSchema -FromJob                     # Import the job's schema edited in the portal and keep editing it
Compare-CssSchema

# 3. Check the diff
Test-CssUser -Identity cs-user01            # One user. -AllMappings for all mappings
Invoke-CssDiff                              # Everyone who could be in scope. HTML, JSON, and CSV go to staging/reports
Invoke-CssDiff -AdSnapshotPath .\ad-snapshot.json   # When AD can't be reached
Invoke-CssDiff -AllMappings -ThrottleLimit 16       # Number of parallel parseExpression calls (default 8; 1 means one at a time)
Invoke-CssDiff -IncludeUnchanged                    # Also include unchanged attribute rows and users with no change (by default they are only counted)
Invoke-CssDiff -SearchBase 'OU=Pilot,DC=contoso,DC=com'   # Narrow the users to evaluate by OU (also the users in an AD snapshot)
Invoke-CssDiff -EvaluationMode Sample               # Check samples of each expression with the API and simulate the rest ("How expressions are evaluated")

# 4. Publish (PUT and resume) or 5. undo (PUT the backed-up schema and resume)
Publish-CssStaging      # -Restart to restart from scratch, -NoResume to stay paused (see "How to resume")
Undo-CssStaging
```

`Test-CssUser` and `Invoke-CssDiff` make the parseExpression calls that are not in the cache together, in parallel, before the evaluation (the same expression and input are sent only once).
In the test tenant, all mappings for one user (61 API calls) took 112 seconds one at a time, 25 seconds with 4 in parallel, and 10.5 seconds with 8 (no 429 responses were returned).
When a 429 is returned, the tool waits as Retry-After says and calls again.

### How expressions are evaluated

parseExpression is the most reliable way to evaluate function expressions. But it is called once for each combination of expression and input, so many users and mappings take time
(about 8.7 calls per second with 8 in parallel in the test tenant). `Invoke-CssDiff` and the Web UI full run offer three ways to evaluate.

| Evaluation mode | What it does | When to use it |
| --- | --- | --- |
| `Api` (default) | Evaluates every combination with parseExpression. If 2,000 or more calls are not in the saved results, a warning shows the estimated time and suggests narrowing by OU with `-SearchBase` or another mode | When the users to evaluate are narrowed by OU or otherwise. The final check before publishing |
| `Sample` | Evaluates everyone locally (simulation), then evaluates samples of each expression (20 by default) with parseExpression too, and compares them. If all samples of an expression match, the rest use the simulated values. If any differs, the whole expression is evaluated again with parseExpression | With many users, to save time while checking samples (differences in inputs that weren't sampled aren't found) |
| `Simulate` | Shows everyone's simulated values and checks a few per expression (5 by default) with parseExpression. Any that differ are replaced with that value, with a warning, but the other values of the same expression stay simulated | For a quick estimate of the impact. With `-SampleSize 0`, nothing is checked. Without a sign-in, parseExpression isn't called at all |

```powershell
Invoke-CssDiff -SearchBase 'OU=Pilot,DC=contoso,DC=com'   # Api, with the users to evaluate narrowed by OU
Invoke-CssDiff -AllMappings -EvaluationMode Sample         # Check 20 per expression with parseExpression and simulate the rest
Invoke-CssDiff -EvaluationMode Simulate -SampleSize 0      # Don't check (without a sign-in, parseExpression isn't called)
```

- Samples are chosen first from inputs that take different paths through the expression (which branch of IIF, which argument of Coalesce or Switch) and that have different value shapes (no value, number of values, length, leading or trailing blanks, non-ASCII characters or symbols, digits only, equal to or containing a string in the expression).
  Combinations in the saved parseExpression results (`cache/parse-cache.json`) are used as samples without a call
- Expressions that can't be simulated (functions that haven't been verified, expressions that parseExpression fails to parse, and so on) are evaluated with parseExpression in every mode.
  In `Simulate` without signing in, they are shown as not evaluated (errors)
- The result (`Evaluation`) and the "How the expressions were evaluated" section of the report show, for each expression, the number of combinations, saved results, simulated values, parseExpression calls, samples, and samples that differed, with examples of the differences
- The single-user test (`Test-CssUser` and the Web UI single test) always evaluates with parseExpression

With 50,000 synthetic users and both the Department expression and the DisplayName expression (`Join(" ", [givenName], [sn])`, a different value for each user) changed, `Api` calls parseExpression 84,087 times (80 of them for Department; about 2.7 hours with 8 in parallel).
`Sample` calls it 80 times (4 expressions, Department and DisplayName before and after, × 20), and the local processing (parseExpression replaced with an instant mock, 1 in parallel, no comparison with Entra) took about 9 minutes. The simulator takes 0.8 to 2 ms per evaluation.

#### Simulator

The simulator (`Private/Simulate.ps1`) reproduces the Cloud Sync expression functions locally. Its behavior follows the results of 975 test expressions sent to parseExpression in the test tenant
(`tests/conformance/recorded.json`). The test expressions include the examples and specifications in three Microsoft Learn references
([Cloud Sync expressions](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-expressions),
[app provisioning expressions](https://learn.microsoft.com/entra/identity/app-provisioning/functions-for-customizing-application-data), and
[Connect Sync functions](https://learn.microsoft.com/entra/identity/hybrid/connect/reference-connect-sync-functions-reference)),
and expressions converted from Connect Sync synchronization rules. All 932 recorded cases that it can simulate match. Every expression in the default schema can be simulated.
With the real schema (all mappings, 62 expressions) and users in the test tenant, `Sample` compared all 84 combinations with parseExpression, and none differed.

- Examples of the behavior it follows: attribute names are case-sensitive, and `=` is not. Comparisons work only in the first argument of IIF. IIF and Coalesce return only the first of multiple values.
  IIF evaluates only the branch it takes, but Coalesce, Switch (the default, keys, and values), and Join evaluate all their arguments, and if any of them fails, the whole expression fails, even when that argument isn't used.
  Join skips missing values and empty strings. FormatDateTime reads and writes with the invariant culture, and converts times with an offset to UTC (the service's clock is UTC, so `zzz` in a format is `+00:00`)
- Date functions: CDate and DateAdd return a string in `M/d/yyyy h:mm:ss tt` (UTC). DateDiff divides the difference by the unit and rounds it (to even, so 2.5 weeks is 2).
  Intervals are case-sensitive, and `q` (quarter) isn't accepted
- Functions that exist only in Connect Sync (Right, UCase, CRef, Contains, and others) get the same "function was not recognized" error as parseExpression, with the same position and name
- Not simulated: functions whose value depends on the time, chance, or the tenant (Now, RandomString, SelectUniqueValue, DefaultDomain, and others), dates without a year (the current year is filled in),
  DateDiff differences in `m` and `yyyy` whose result depends on how long a month or a year is taken to be, and expressions that parseExpression fails to parse (a wrong number of arguments, for example). These are evaluated with parseExpression
- The test expressions are in `tests/conformance/Cases.ps1`. To record them again, run `pwsh -File tests/conformance/Record-Conformance.ps1 -TenantId <ID> -ClientId <app ID>`
  (it only calls parseExpression and writes nothing to Graph)
- objectSid is passed to expressions as the binary SID (Base64), as in the actual sync (StringFromSID returns no value for an `S-1-5-…` string)

#### Learn examples that don't work in Cloud Sync

These examples in the Learn [Cloud Sync expressions reference](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-expressions) don't give the documented result with parseExpression
(recorded in Zava on 2026-12-20). Each form given in the right column gave the documented result with parseExpression in Zava. For the two rows marked None, no form that gives the documented result has been found.

| Learn example | parseExpression result | Form that gives the documented result |
| --- | --- | --- |
| `BitAnd(&HF, &HF7)` | `Unexpected input`. `&H` hexadecimal numbers can't be written | `BitAnd("15", "247")` (7) |
| `CBool([attrib1] = [attrib2])` | `The function has too many parameters`. Comparisons work only in the first argument of IIF | `IIF([attrib1] = [attrib2], "True", "False")` |
| `DNComponent(CRef([dn]),1)` | CRef is not a recognized function | `DNComponent([dn], 1)` |
| `IIF([employeeType]="Intern","t-" & [alias],[alias])` | `Unexpected input`. `&` doesn't join strings | `IIF([employeeType]="Intern", Join("", "t-", [alias]), [alias])` (`Append("t-", [alias])` also works) |
| `InStr("repEated","e",3,vbBinaryCompare)` | `Unexpected input`. `vbBinaryCompare` can't be written as a bare name. As a string, there's no error, but there's no value either | `InStr("repEated", "e", 3)` (7, case-sensitive) |
| `Mid(Item([proxyAddresses],Contains([proxyAddresses], "SMTP:")),6)` | Contains is not a recognized function | None (Cloud Sync has no Contains) |
| `FormatDateTime([extensionAttribute1], "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")` | Error. The second argument is read as the date and time style (dateTimeStyles) | `FormatDateTime([extensionAttribute1], , "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")` (four arguments) |
| `Split([extensionAttribute5], ",")` | The second value keeps a leading space (`" PermissionSetTwo"`) | `Trim(Split([extensionAttribute5], ","))` |
| `SelectUniqueValue(…)` | Returns every candidate as multiple values (it doesn't check whether the value is unique in the directory) | None (Learn also says it works only in Workday and SuccessFactors to Active Directory provisioning) |

The replacementAttributeName argument of Replace (the sixth argument) doesn't work as the Cloud Sync expression reference describes (it matches the app provisioning expression reference). The Cloud Sync description says that if source has a value, regexPattern is applied to source
and the regexGroupName part is replaced with the value of replacementAttributeName. The recorded behavior is:

- If source has a value that isn't blank, source is returned unchanged
- If source has no value (or only blanks), regexPattern is applied to the value of the attribute named in replacementAttributeName, and the regexGroupName part is returned
- The argument's value is used as the attribute name. The example on the app provisioning page, `Replace([telephoneNumber], , "…", "phoneNumber", , [mobile], )`,
  looks for an attribute named after the value of mobile (a phone number), so it doesn't work as expected. Written as the string `"mobile"`, it extracted the number from the value of mobile

### Diff categories

| Category | Meaning |
| --- | --- |
| Create | In scope only after the change |
| Leaves scope (treated as delete) | In scope only before the change |
| Attribute update | In scope both before and after, and the value of an evaluated attribute changes |
| No change | In scope both before and after, and the values do not change (only counted by default; `-IncludeUnchanged` lists them) |
| Stays out of scope | Out of scope both before and after (only counted) |

For each attribute, the tool also shows whether the proposed value differs from the current value in Entra (`EntraWillChange`).

### HTML report

`Invoke-CssDiff` also writes a single-file HTML report with the diff data embedded (it uses no external files or network access.
The Primer tokens and icons are embedded too. It displays in dark mode if the OS setting is dark, and always prints in light mode).
It shows the counts by category (select one to filter), the rule changes (expressions before and after, and line-by-line diffs of OUs and scoping filters), the counts by attribute,
and the user list (search; filters by category, attribute, and whether the value changes in Entra; expand a row to see the before and after values of each attribute and the current value in Entra).
The user list shows 200 users at a time; select "Show more" to see the rest.
To rebuild it from JSON, use `Export-CssDiffReport -Path .\staging\reports\diff-*.json`.

![The Full run result: counts by category and rule changes](docs/screenshots/en/08-run.png)

### Workspace folder (default `./staging`)

| File | Contents |
| --- | --- |
| `state.json` | Staging state (job, start and pause times, path of the backed-up schema). Contains no secrets |
| `schema-*-baseline.json` | The current schema backed up when staging started (undo restores it) |
| `schema-proposed.json` | The proposed schema (edit it with `Set-CssUserMapping` or the Expression editor; replace it with `Import-CssProposedSchema`, "Import JSON", or "Import Connect rules") |
| `schema-*-live-import.json` | The schema imported from the job (when you publish, the tool uses it to check that the job's schema has not changed since the import) |
| `backups/` | Schemas backed up right before each PUT, and `schema-proposed.json` from before an import replaced it |
| `cache/parse-cache.json` | Cache of parseExpression results |
| `reports/` | Diff HTML, JSON, and CSV |
| `connect-import/` | The converted schemas, the per-rule results, and the sync job schemas they started from (`schema-connect-<timestamp>-base.json`) that `ConvertFrom-CssConnectSyncRule` writes |

The workspace folder contains the tenant's schema and user attribute values. Take care when you share it.

### AD snapshot

```powershell
# On a domain-joined machine (Windows PowerShell 5.1 is fine. Put AdReader.ps1 and I18n.ps1 from src/CloudSyncStaging/Private in the same folder)
.\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json, .\schema-proposed.json
```

- With `-IncludeGroups`, the snapshot also contains groups, with the attributes that the group expressions and scope refer to (needed to evaluate groups)
- The snapshot contains the users in the scope OUs of the `-SchemaPath` schemas, with the attributes that the expressions and scope refer to. If any of the schemas doesn't filter by OU, the whole domain is read. `-SearchBase` specifies where to read (for example, `-SearchBase 'DC=example,DC=com'`; quote the DN because it contains commas)
- Export the snapshot again when the proposed rules refer to a new attribute or widen the scope (add an OU, or stop filtering by OU). If you overwrite the same path, the Web UI reads it again from the next evaluation without a restart
- Attributes missing from the snapshot are evaluated as having no value, with a warning. If the scope has an OU that the snapshot didn't read, users there aren't evaluated, and the tool shows a warning
- `Invoke-CssDiff -SearchBase` also narrows the users in the snapshot to those in the OU

## Scope and limits checks, pre-migration comparison

Some of Cloud Sync's limits and known limitations don't show in the sync job's status even when you go past them (Learn: [known limitations](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/how-to-prerequisites#known-limitations) and the [FAQ](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-cloud-sync-faq)).
And when you move from Connect Sync, you want to know before the cutover whether the Cloud Sync rules would change the values that are in Entra now.
The tool checks both by only reading AD and Graph (it writes nothing to the sync job or the schema).

### Scope and limits checks (`Test-CssSyncScope`)

```powershell
Test-CssSyncScope                                       # The sync job's current schema. AD is read over LDAP
Test-CssSyncScope -SchemaPath .\staging\schema-proposed.json -AdSnapshotPath .\ad-snapshot.json
Test-CssSyncScope -Server dc01.contoso.local -CountDomain   # Also counts the users, groups, and contacts in the domain
```

| Check | What it looks at | Limits and limitations in Learn |
| --- | --- | --- |
| Number of scope OUs and groups | The number, and OUs under another scope OU | The scope configuration is limited to 4 MB (about 50 OUs or groups in a standard environment). There's no way to check the size itself |
| Whether the scope OUs and groups exist in AD | Whether the DNs exist in AD, and whether the OUs and groups have any of the users that were read | If an OU or group is renamed, the sync job doesn't recognize the change, doesn't go into quarantine, and stays healthy. Renaming or moving an OU doesn't delete the synced users. Deleting a scope group doesn't delete its members |
| Group members | The number of direct members, nested groups, and the users who are members only through those groups | Delta sync with group scoping supports up to 50,000 members. Members of nested groups are not in scope |
| Number of objects | The number of users in scope. With `-CountDomain`, the number of users, groups, and contacts in the domain | Up to 150,000 objects per domain |
| inetOrgPerson objects in scope | inetOrgPerson objects in scope | inetOrgPerson objects are not covered by password hash sync |

- With an AD snapshot, only what the users that were read can show is checked. Whether an OU or group exists in AD is judged by whether any of the users that were read are in it (the DNs aren't looked up in AD). Group members are counted only as the direct members among the users that were read, and nesting isn't checked
- The result and report of `Invoke-CssDiff`, and the Web UI's full run, also contain the checks for the proposed schema (the items that the users read can show). Errors and warnings are written to the console too
- When AD is read over LDAP and a scope OU isn't in AD, the tool shows a warning, skips that OU, and continues
- In the Web UI, "Check" in "Scope and limits checks" on the Full run tab checks the proposed schema (or the sync job's current schema when you aren't staging)

### Pre-migration comparison (`Invoke-CssDiff -Migration`)

Without starting staging, the tool evaluates all mappings with the rules of the Cloud Sync configuration and compares the results with the current values in Entra (the values Connect Sync wrote).
It reads all Entra users and also checks the following.

- Users synced to Entra (`onPremisesSyncEnabled`) that these rules don't sync (out of scope, or not in the AD that was read)
- Whether each user in the scope of these rules matches an Entra user by source anchor, has only the same UPN, or isn't in Entra
- Attributes that no mapping in these rules writes but that have values in Entra (after the move to Cloud Sync, those values are no longer updated; only attributes that are Graph user properties are checked)

```powershell
Connect-CssGraph -TenantId <tenant ID> -ClientId <app ID>   # If there's more than one configuration, choose one with -ServicePrincipalId
Invoke-CssDiff -Migration
Invoke-CssDiff -Migration -AfterSchemaPath .\schema-edited.json  # Evaluate with a schema file
```

- During staging, the saved schema and the proposed schema are used. Otherwise, the sync job's current schema is saved to the workspace folder and used
- The report takes the "pre-migration comparison" form and shows the attributes that differ from the current values in Entra, the users that won't be synced, and the attributes no mapping writes
- It's meant for a configuration that the migration tool created and that isn't enabled yet. It hasn't been tried on the job of a disabled configuration yet
- In the Web UI, select "Pre-migration comparison" in the full run, then select "Start full run"

## Create migration rules from Connect Sync rules (`ConvertFrom-CssConnectSyncRule`)

The tool rewrites the sync rules that you added in Connect Sync (rules created in the Synchronization Rules Editor) as Cloud Sync attribute mapping expressions and scoping filters.
The input is the PowerShell script (.ps1) exported with the Export button of the Synchronization Rules Editor.
The tool only reads this script as PowerShell syntax and never runs it.
Anything that can't be written in Cloud Sync is not converted, and a warning shows the rule name, the file line, and the reason.

```powershell
# On the Connect Sync server, select the rules in the Synchronization Rules Editor, select Export, and save the .ps1 files in .\rules
Connect-CssGraph -TenantId <tenant ID> -ClientId <app ID>
ConvertFrom-CssConnectSyncRule -Path .\rules        # Reads every .ps1 directly in .\rules. Starts from the proposed schema during staging, otherwise from the sync job's current schema
ConvertFrom-CssConnectSyncRule -Path .\rules -SchemaPath .\schema.json -ObjectType User -WhatIf   # Converts only the user rules from a saved schema and shows only the warnings and counts (writes nothing; calls parseExpression if you're signed in)
```

- `-Path` takes .ps1 files, folders, or wildcards such as `.\rules\*.ps1`
- It writes the converted schema (`schema-connect-<timestamp>.json`) and the result for each rule (`schema-connect-<timestamp>.report.json`) to `connect-import` in the workspace folder. When it starts from the sync job's schema, it also saves that schema as `schema-connect-<timestamp>-base.json`.
  With `-OutputPath`, the schema goes to that path and the other files go next to it. It never writes to Graph (it calls parseExpression to parse the expressions)
- If you aren't signed in, specify `-SchemaPath` or be in staging (otherwise it stops without writing anything).
  If any converted expression needs parseExpression, it doesn't create the schema and writes only the result for each rule (when every expression is only an `[attribute]`, a variable such as `%DomainFQDN%`, or a string constant, or when only the scope changes, it writes the schema too)
- When it writes the schema, it also shows the next step. During staging, import the schema as the proposed schema with `Import-CssProposedSchema -Path <written schema>`, and check the differences with `Invoke-CssDiff`.
  Without staging, check the differences with `Invoke-CssDiff -BeforeSchemaPath <base schema> -AfterSchemaPath <written schema>`. Add `-Migration` for the pre-migration comparison, which evaluates all mappings, compares them with the current values in Entra (the values Connect Sync wrote), and also checks for users that won't be synced and attributes that no mapping writes
- In the Web UI, during staging, select "Import Connect rules" in the Expression editor and choose the .ps1 files. A confirmation dialog shows the conversion results (what can't be converted and what can behave differently) and the changes since staging started. "Import" makes it the proposed schema (the previous proposed schema is backed up to `backups/` in the workspace folder).
  Importing from the Web UI doesn't create the `connect-import` files

The tool converts the enabled, non-standard rules (rules with an empty ImmutableTag) that come in from AD (Inbound) or go out to Entra (Outbound), for users (user, inetOrgPerson) and groups.

The tool decides which connector a rule is for from the connector IDs given with `-AdConnectorId` and `-EntraConnectorId` (the `-Connector` value of a rule), a name in the script that identifies the Entra connector, or the rule name (such as `In from AD` or `Out to AAD`), in this order.
A rule that none of these decide is treated as a rule that comes in from AD if it is inbound, or one that goes out to Entra if it is outbound, and gets a note (status Approximate). The Web UI can't take connector IDs.
The Export of the Synchronization Rules Editor writes connectors by ID only (`-Connector '<GUID>'`), without their names. On the Connect Sync server, `Get-ADSyncConnector | Select-Object Name, Identifier` shows the connector IDs.

When you edit a standard rule in the Synchronization Rules Editor, the rule is cloned (with an empty ImmutableTag and, by default, `- Cloned -` in its name) and the original rule is disabled.
The clone also contains the attribute flows and join conditions that you didn't edit. The tool doesn't convert a flow (or join condition) whose direction, object types, rule scope, and flow (or join condition) are the same as in a standard rule, and keeps the current Cloud Sync expression (it's counted as skipped, without a warning).
It keeps the precedence, though. Rules with lower precedence that flow to the same attribute are used only when that flow returns no value, so the flow is layered in order of precedence as the current Cloud Sync expression (shown as a note).
If it's an outbound flow that passes the same metaverse attribute as is (Direct, or `IIF(IsNullOrEmpty([x]),IgnoreThisFlow,[x])`), the result of the inbound rules and the current expression go in its place, and the expressions of outbound rules with lower precedence are used only when the current expression returns no value.
Enabled standard rules in the file that receive from AD or send to Entra are also placed at their precedence in the same way (the precedence of rules that receive from Entra, such as `In from AAD - User Join`, isn't kept).
If the disabled original rule is in the same file, attribute flows that are in the original rule but not in the clone (removed in the clone) are shown as warnings. In Connect, such an attribute no longer flows unless another rule flows it, but the tool doesn't remove the Cloud Sync mapping and keeps its current expression.
The standard rules it compares with are the standard rules of Entra Connect Sync 2.6.92.0 (the user and group rules that come in from AD and the user and group rules that go out to Entra) and the standard rules in the files it reads (rules with an ImmutableTag).
For other versions of Connect Sync, read a file exported with all rules selected (it includes the standard rules and the disabled original rules) to compare with the standard rules of that version.
For the built-in standard rules, `src/CloudSyncStaging/Private/ConnectStandard.ps1` holds only the keys (SHA-256) used for the comparison, not the rule contents (`tools/Build-ConnectStandardKeys.ps1` builds it from exported standard rules).

| In the rule | In Cloud Sync |
| --- | --- |
| Attribute flows (Direct, Constant, Expression) | Become the mapping expression of the target Entra attribute. When more than one rule changes the same attribute, they are layered with `Coalesce`, rules that go out to Entra first and then rules that come in from AD, each in order of precedence, and fall back to the current expression at the end (in Connect, when a rule returns no value, the next rule is used). The scope conditions of a rule become the `IIF` condition |
| Functions in Connect expressions | Become Cloud Sync functions that work the same way (`UCase` becomes `ToUpper`, `&` becomes `Join("", …)`, `Switch` becomes nested `IIF`, and so on) |
| Metaverse attributes that outbound rules read | Those with no Cloud Sync equivalent are replaced with the expression of the inbound rule that sets them, only when a single rule without scope conditions sets them with an expression that has no NULL, IgnoreThisFlow, or AuthoritativeNull (so it always returns a value). Other metaverse attributes are read as the AD attributes with the same names (values changed by Connect inbound rules are not used; shown as a note) |
| Rules that set cloudFiltered to True (conditions not to sync) | The conditions are negated and added to each group of the current scoping filter |
| Rules that set cloudFiltered to False (conditions that select what to sync) | In order of precedence, each rule's conditions minus the conditions of higher-precedence rules are added (objects that match no rule are still synced). In Connect these rules take priority over the standard exclusions (such as critical system objects), but the converted scope keeps the current Cloud Sync exclusions (shown as a note) |
| Standard conditions in the scope of outbound rules | Conditions on the following metaverse attributes in the standard outbound rules (`Out to AAD` rules) and their clones are decided by the values that the standard inbound rules set (shown as a note). `cloudMastered` and `cloudFiltered` aren't `True`, `accountEnabled` is present for users, and `sourceAnchor` is present for groups always hold, so they are removed from the condition. `sourceObjectType` is `User` and `sourceAnchor` is present for users become "not a linked mailbox" (`msExchRecipientTypeDetails` isn't 2): the standard inbound rules set no source anchor for linked mailboxes, and Connect doesn't send them to Entra, while the default Cloud Sync scope doesn't exclude them. Groups get no `sourceObjectType`, so a condition that `sourceObjectType` equals a value never holds. A condition that `sourceObjectType` is another type (such as `Contact`) never holds either (the rule doesn't apply) |
| user and inetOrgPerson | The same expression goes into both mappings. Attribute flows of rules only for inetOrgPerson are not converted, because they would also go into user |

The main things that can't be converted are the following (the warning and the result for each rule give the reason).

- Functions and syntax that Cloud Sync expressions don't have: functions such as `Right`, `LTrim`, `RTrim`, `PadLeft`, `PadRight`, `InStrRev`, `BitOr`, `CNum`, `CGuid`, `Contains`, `IsEmpty`, `IsDate`, `IsNumeric`, and `IsGuid`, `CRLF`, arithmetic operators, `Select`, `Where`, and `With` and the variables used in them, the compare argument of `InStr`, the limit of `Split`,
  find or replace strings of `Replace` that contain `\` (such as `\n`), and `q` in `DateAdd`
- Functions that take different arguments in Cloud Sync: `FormatDateTime` (in Cloud Sync it takes four arguments and needs the input format). Rewrite these by hand
- Conditions that Cloud Sync scoping filters can't express (the scope of rules that set cloudFiltered): `ISMEMBEROF` (group membership; in Cloud Sync, use scoping groups), `ISIN`, conditions on multi-valued attributes, `GREATERTHAN` and `LESSTHAN` with non-integer values,
  cloudFiltered set by an expression, and conversions that would make the scoping filter have more than 50 groups (a limit of this tool)
- Conditions that can't become the `IIF` condition in the scope of attribute flow rules: `ENDSWITH` and `NOTENDSWITH` (Cloud Sync expressions have no function that compares the end), `ISMEMBEROF`, `ISIN`, and conditions on multi-valued attributes (`ISNULL` and `ISNOTNULL` can be written)
- Flows to reference attributes (such as manager); flows to multi-valued attributes with more than one rule, with scope conditions, or with an expression that can return no value; cloudFiltered in outbound rules;
  and metaverse attributes that don't exist in Cloud Sync, are set conditionally, by several rules, or by an expression that can return no value, and are read by outbound rules
- Whole rules that aren't converted: rules for writeback and coexistence (rules that go out to AD or come in from Entra), rules for object types other than users and groups (such as contacts), and rules whose direction (Inbound or Outbound in Direction) can't be read
- Join conditions, rules that set the source anchor, value merge types (such as ValueMergeType Merge), and flows to Entra attributes that Cloud Sync doesn't have

Disabled rules, standard rules (rules with an ImmutableTag), JoinNoFlow rules (rules that don't flow attributes, such as outbound rules for coexistence), and rules for object types not selected with `-ObjectType` are counted as skipped rules without a warning (standard rules correspond to the default Cloud Sync mappings and scope).
Attribute flows to cloudNoFlow (a marker for coexistence) and flows whose expression returns no value (NULL) are also counted as skipped without a warning.

Conversions whose behavior can differ get a note (status Approximate). For example:

- `=` in Cloud Sync expressions doesn't distinguish uppercase from lowercase, while scoping filters do (Learn doesn't say whether Connect scope comparisons do)
- Date-time functions pass strings in Cloud Sync
- `IgnoreThisFlow` is converted as no value (Connect keeps the existing value)
- Expressions that pass a value other than a number or `BitAnd` to `CBool` (Cloud Sync `CBool` returns True for strings that aren't numbers, such as `"abc"`, and False for an empty string or no value)
- Expressions that layer several rules (Cloud Sync Coalesce evaluates all of its arguments, so if any of the layered expressions fails, the whole expression fails, even when a rule with higher precedence returns a value)

The tool's simulator first checks that a converted expression doesn't use functions that parseExpression doesn't recognize, and only expressions that parseExpression then parses go into the schema (if either check fails, the expression is treated as not convertible).
The conversion reproduces the behavior of the Connect rules as closely as it can, but doesn't guarantee the same results. Before you put the converted rules into production, compare them with the current values in Entra with the pre-migration comparison or a staging full run.
It was tested with rules exported from Entra Connect Sync 2.6.92.0 in a test environment (2026-12-20): the 49 standard rules, 49 copies of them made the same way as when you edit them in the Synchronization Rules Editor, those copies with only two attribute flows changed, and 5 rules with common changes.
In the copies, none of the 561 attribute flows that are the same as in the standard rules was converted, and only the two changed flows were. parseExpression in the test tenant accepted every converted expression, and with various inputs the results matched the simulator.

## Groups

You can check changes to the group mappings (AD group to Entra Group) the same way as for users. In the CLI, add `-ObjectType Group`. In the Web UI, select "Groups" under "Objects" at the upper right.

```powershell
Connect-CssGraph -TenantId <tenant ID> -ClientId <app ID> -IncludeGroups   # Also requests the permission to read groups and members (GroupMember.Read.All)
Get-CssUserMapping -ObjectType Group
Set-CssUserMapping -ObjectType Group -TargetAttribute Description -Expression 'Left(Trim([description]), 448)'
Test-CssGroup -Identity Sales -AllMappings       # One group. Found by sAMAccountName, DN, or cn
Invoke-CssDiff -ObjectType Group                 # All groups that could be in scope
Invoke-CssDiff -ObjectType Group -Migration      # Pre-migration comparison for groups
Get-CssAdGroup -Identity Sales                   # Reads AD groups (read-only)
```

| Step | How it works for groups |
| --- | --- |
| Scope | The scoping filter of the group object mapping, and the OU and group scope of the configuration. Learn doesn't say whether the groups selected for group scoping are synced themselves, so the tool shows them as "can't determine" |
| Matching | By SID (objectSid in AD and onPremisesSecurityIdentifier in Entra). The matching attribute in the schema is OnPremisesObjectIdentifier (objectGUID), but Graph groups have no property for it, so Entra groups are looked up by SID |
| Members (Member) | Compares the member DNs in AD, keeping only the members that are synced. Users are scoped by the user rules and groups by the group rules. Members out of scope and members that weren't read are counted in a note (DNs outside the scope OUs count as out of scope). Entra members are mapped back to AD DNs: users by source anchor (onPremisesImmutableId), groups by SID. Members that exist only in Entra (such as cloud users) are shown as they are; contacts and devices are only counted |
| Values in Entra | Compared with the Graph group properties (displayName, description, mail, mailNickname, proxyAddresses, securityEnabled, onPremisesSecurityIdentifier, onPremisesSamAccountName, and others). ExtensionAttribute1-15 are compared with onPremisesExtensionAttributes, but whether Cloud Sync writes them for groups hasn't been verified (shown in a note). When the expression for mailNickname (Alias) has no value, Entra sets it to the display name with spaces replaced by _, so that value isn't counted as a change in Entra |
| Checks | Number of groups in scope, groups with more than 50,000 direct members (the limit with OU scoping in the [FAQ](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-cloud-sync-faq)), and the groups selected for group scoping |
| Pre-migration comparison | Groups synced to Entra that these rules don't sync (out of scope, not in the AD that was read), and attributes with values in Entra that no mapping writes |

- To compare members, evaluating groups also reads the users in scope (an AD snapshot must contain both users and groups: `Export-CssAdSnapshot -IncludeGroups`)
- Reading Entra groups and members needs the delegated permission GroupMember.Read.All with admin consent (Group.Read.All or Directory.Read.All also works).
  If the token doesn't have it, the CLI stops and shows how to sign in again (with `-SkipEntra`, it continues without comparing with Entra). The Web UI doesn't compare with Entra and shows a warning
- Members are read with `GET /groups/{id}/members`. `$select` requires an advanced query (`ConsistencyLevel: eventual` and `$count`), whose index might not include recent changes yet ([List group members](https://learn.microsoft.com/graph/api/group-list-members))
- Large `member` values in AD aren't returned at once, so the rest is read with ranged retrieval (`member;range=`)
- `Set-CssUserMapping -ObjectType Group` changes only the group object mapping (it doesn't put the same expression in two mappings as it does for users)
- Tested in a test tenant by actually syncing two groups, one nested in the other (2026-12-20). The attributes and members in Entra matched the evaluation. Group scoping and large numbers of groups or members haven't been tested

## Display language

The Web UI, messages, confirmations, command help, and reports are available in Japanese and English.
To get English, set `$env:CSS_LANGUAGE = 'en'` before you import the module, or run `Set-CssLanguage en` after importing it. In the Web UI, select "English". A report keeps the language it was created in.

| Target | How the language is chosen |
| --- | --- |
| CLI (messages, confirmations, errors) | The `CSS_LANGUAGE` environment variable (`ja` or `en`). If it is not set, the OS display language (Japanese if it is Japanese, English otherwise). After the module is imported, `Set-CssLanguage en` changes it, and `Get-CssLanguage` returns the current language |
| Web UI | Opens in the language at startup. The "English" and "日本語" buttons at the top right switch it. The choice is saved in the browser, and API responses (confirmation dialog contents, errors) use the same language |
| HTML report | The language when it was created (for Full run, the language of the Web UI). It does not change when you open it later |
| Command help | `Get-Help` shows Japanese and English side by side |

```powershell
$env:CSS_LANGUAGE = 'en'          # Before importing the module
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Set-CssLanguage ja                # Change it after importing
```

The Web UI saves the chosen language in the browser for each port (`http://127.0.0.1:<port>`). `Start-CssWebUI` uses a free port each time it starts,
so the next time it starts, it opens in the startup language (to always open in the same language, set `CSS_LANGUAGE` or fix the port with `-Port`).

## Tests

```powershell
pwsh -File tests/Run-Tests.ps1                 # Offline (synthetic data; does not connect to Graph or AD. If Pode is installed, it also tests the Web UI listener. The simulator is compared with the parseExpression records)
pwsh -File tests/Invoke-E2E.ps1 -TenantId <ID> -ClientId <app ID> -AdSnapshotPath <snapshot> -WorkspacePath <workspace folder> [-AllowWrites]
```

`Invoke-E2E.ps1` is for a test tenant. With `-AllowWrites`, it actually publishes and undoes, and checks that the values in Entra change as the diff predicted.
