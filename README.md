# TACARS - *Tenuously Adequate CA Reporting System*
**Short**: Exports a local **Active Directory Certificate Services** (ADCS) **Certification Authority** (CA) 
certificate database (DB) to a log file, converts that log to CSV, then (optionally) uploads that data to a **Log Analytics** (LA) workspace.
Subsequent runs pick up where the last one stopped, only the new request IDs are exported and uploaded.

From there, you can do *!exciting!* things like:
- Enjoy *orders-of-magnitude* **faster queries** about **certificate issuance/failure** and related stats
- Reference historical certificate issuance in **Log Analytics/Microsoft Sentinel** queries/threat hunting
- Understand usage patterns, trends and issues for your Windows-based Public Key Infrastructure (PKI), including Root, Issuing CAs and Standalone CAs. Enterprise-integrated or not.
- Use **Azure Monitor Workbooks** to provide comfortable reporting insights (in progress) (see [Wiki](https://github.com/TristankMS/TACARS/wiki) )

TACARS automates the process of going from the CA database to CSV to Log Analytics. It also supports watermarks (starting from the last record exported) to minimize cost, but that doesn't guarantee accuracy.

Hey, did you notice the [Wiki](https://github.com/TristankMS/TACARS/wiki)?

**2023-08-17** - Looks like **Microsoft Defender for Identity** (MDI) might be a better way of doing _some_ aspects of this, at least for Online CAs. See https://learn.microsoft.com/en-us/defender-for-identity/whats-new#new-sensor-type-for-active-directory-certificate-services-ad-cs . To use MDI with ADCS, you simply install the MDI sensor on your ADCS server(s).

**2023-06-01** - The original [Data Collector API](https://learn.microsoft.com/en-us/azure/azure-monitor/logs/data-collector-api) is being deprecated. The current uploader uses the Logs Ingestion API instead.

**2022-11-08** - Minor Workbook update

**2022-05-14** - LargeLogger and Process-Certutil updates to capture new SID information (KB5014754) when present in certificates

**2022-04-04** - Doc updates to cover the Everything, EverythingCurrent modes.

**2022-01-28** - Possible future alternative - my old friends at PKI Solutions cryptically suggest they're working on
                 something which sounds related https://www.pkisolutions.com/episode-1-we-were-wrong/ ...
                 If TACARS doesn't adequately meet your needs, maybe check them out...
                 
**2021-11-26** - Added **NOUPLOAD** switch to GO.CMD, which stops after exporting to CSV. 
                 Use with the ExtraBackup variable set to get unique CSVs per run.

**2021-11-25** - Initial release to test the concept.
----------------------------------------------------------------------------------------------------

## Prerequisites In Brief
### Local CA - A local folder with some disk space
The Collector etc is designed to run locally on a CA in this release. 
It does support export of the CSV files produced to a second location by simple file copy, though - edit GO.CMD and 
modify the ExtraBackup line, eg `SET ExtraBackup=\\BACKUPS\CAData`.

### PowerShell 7.x
Can be installed system-wide or in its own little subfolder.

### Azure Monitor - an existing Log Analytics workspace
Setup uses [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli)
to configure the table, DCR and uploading identity. Uploading itself uses
PowerShell REST calls, with no Azure modules, CLI or interactive login required.
These scripts use Azure public cloud endpoints.

**Note:** Uploading is optional, and can be skipped by using the NOUPLOAD switch with Go.CMD.
CSV artifacts will be produced if uploading is disabled.

----------------------------------------------------------------------------------------------------

## Logs Ingestion API table schema

[`ADCS-Export.json`](ADCS-Export.json) declares the table and DCR schemas explicitly:
31 existing export fields plus `TimeGenerated`.
Subject column names replace CSV hyphens with underscores
(for example, `Subject-CN` becomes `Subject_CN`). `RowID`, `RequestID`, and
template versions use `long`; dates use `dateTime`; remaining fields use `string`.
The uploader converts the CSV fields to these types before sending them.

The input stream is `Custom-ADCS_Certificate_Export`; it passes all 32 typed
fields directly to the chosen table. The uploader adds `TimeGenerated` as the
upload start time in UTC.
Grant the uploading identity the **Monitoring Metrics Publisher** role on the DCR.

[`ADCS-Export.json`](ADCS-Export.json) is the combined ARM deployment template.
Set `workspaceResourceId` to the existing workspace. It creates the table in that
workspace and the DCR in the deployment resource group, using the workspace's
region. Supply `dceResourceId` to use an existing DCE, or leave it blank for the
DCR's public ingestion endpoint.

# Configure Log Analytics uploads

Run `Setup-Upload.ps1` from PowerShell 7 on Windows. It checks Azure CLI sign-in
before asking for deployment settings. If sign-in is missing or expired, run
`az login` and rerun setup.
Creating the table and DCR requires write access to the workspace and deployment
resource group. Assigning the role requires `Microsoft.Authorization/roleAssignments/write`
on the DCR; creating an app or adding credentials requires the corresponding
Microsoft Entra permissions.

For interactive setup:

```powershell
.\Setup-Upload.ps1
```

Create a table, DCR, app registration and service principal unattended:

```powershell
.\Setup-Upload.ps1 -SubscriptionId '<subscription-id>' -ResourceGroupName 'TACARS' `
    -WorkspaceResourceId '/subscriptions/<subscription-id>/resourceGroups/<workspace-group>/providers/Microsoft.OperationalInsights/workspaces/<workspace>' `
    -DcrName 'dcr-adcs-certificate-export' -TableName 'ADCS_Certificate_Export_CL' `
    -CreateApp -AppDisplayName 'TACARS uploader' -SecretExpiresOn (Get-Date).AddYears(1) -NonInteractive
```

The resource group and workspace must already exist. Add `-DceResourceId` to use
an existing DCE in the same region. Without it, a new DCR uses its own public
ingestion endpoint. Omitted resource names are prompted for, not silently chosen.
New DCRs use the fixed input stream `Custom-ADCS_Certificate_Export`.

Use an existing DCR and app with an existing secret:

```powershell
.\Setup-Upload.ps1 -DcrResourceId '/subscriptions/<subscription-id>/resourceGroups/TACARS/providers/Microsoft.Insights/dataCollectionRules/dcr-adcs-certificate-export' `
    -StreamName 'Custom-ADCS_Certificate_Export' -ClientId '<application-client-id>' -ClientSecret '<existing-client-secret>' -NonInteractive
```

Setup checks the DCR stream and destination table against the TACARS schema,
creates the app's service principal if needed, and grants that principal
**Monitoring Metrics Publisher** on the DCR. Use `-NewClientSecret` instead of
`-ClientSecret` to generate another secret without removing existing credentials.
Supply `-SecretExpiresOn` when generating a secret, or enter its expiry when prompted.
Role assignments can take several minutes to become effective.

Required inputs are collected before creating resources. `-NonInteractive`
fails on missing inputs instead of prompting. Rerunning setup reuses saved settings
and credentials. Successful setup prints the test/upload commands and launcher
instructions for the saved configuration.

## Proxy servers

Use `-Proxy 'http://proxy.example.com:8080'` on either setup or upload
(`-ProxyServerURL` is also accepted). Setup passes it to Azure CLI through
`HTTP_PROXY` and `HTTPS_PROXY`, restores their previous values after each call,
and saves it for the uploader. Saved proxy settings are reused; otherwise Azure
CLI uses its existing proxy environment.

To sign in through a proxy before running setup:

```powershell
$env:HTTP_PROXY = 'http://proxy.example.com:8080'
$env:HTTPS_PROXY = $env:HTTP_PROXY
az login
```

TLS-inspecting proxies may also need a trusted CA bundle configured through
`REQUESTS_CA_BUNDLE`; see [Azure CLI proxy troubleshooting](https://learn.microsoft.com/en-us/cli/azure/use-azure-cli-successfully-troubleshooting#work-behind-a-proxy).

## Settings and credentials

Setup writes `Upload-LogAnalyticsData.settings.json` beside the scripts.
Use `-ConfigFile` to choose another path. The file contains the tenant/client IDs,
DCR resource and immutable IDs, endpoint, stream name, and credential.
Client secrets are **plain text**. Setup restricts file access to the setup
account, Administrators and SYSTEM; the default settings file is Git-ignored.
Keep custom settings files outside the repository.
Grant a different scheduled-task account read access explicitly, for example:

```powershell
icacls .\Upload-LogAnalyticsData.settings.json /grant 'DOMAIN\UploadAccount:(R)'
```

For certificate authentication, supply `-CertificateThumbprint` instead of a
secret. Setup registers the public certificate on the app. The certificate must
be valid, with an RSA private key accessible to the uploading account in
`CurrentUser\My` or `LocalMachine\My`. Choose with `-CertificateStoreLocation`
or enter the store when prompted. The settings file then stores the thumbprint,
not the key.

## Send test records

```powershell
.\Upload-LogAnalyticsData.ps1 -SendTestRecords -NonInteractive
```

This sends three synthetic records to the configured table through the normal
authentication and ingestion path. No CSV or CA collection is needed.
Each run uses a unique `TACARS-TEST-<guid>` Host so these records can be identified
and excluded from reports. Nothing is sent unless you request it explicitly.
Do not combine `-SendTestRecords` with `-CSVFile`.

After allowing a few minutes for ingestion, query your chosen table:

```kusto
ADCS_Certificate_Export_CL
| where Host startswith 'TACARS-TEST-'
| order by TimeGenerated desc
```

## Upload an existing CSV

```powershell
.\Upload-LogAnalyticsData.ps1 -CSVFile .\AllRequests.csv -NonInteractive
.\Upload-LogAnalyticsData.ps1 -CSVFile .\AllRequests.csv -ConfigFile C:\TACARS\upload.settings.json -NonInteractive
```

Parameters override saved settings. Optional `ProxyServerURL` can be supplied as
a parameter or added to the settings file; it applies to token and upload requests.
Uploads use UTF-8 JSON batches within the 1 MB request limit, with bounded retries
for transient HTTP failures. Invalid values and oversized fields stop the upload.

The sample `Workbooks\ReportingWorkbook.json` still uses the legacy API's suffixed
column names and needs updating for this schema.

# Setup
Suggestion: Read through the whole section before starting! (Or just go for it...)
## Decide whether to use PowerShell 7 systemwide or isolated
This'll help you set some variables over the next few steps. If it's already installed systemwide, no problem.
If you want to install it isolated (eg, just for TACARS), that's covered in step 2.
## Copy everything into a local folder
Copy the contents of the repo into a folder - we'll use D:\TACARS as our example. You can either do git magic for that if you're super pro, or hit Code->Download Zip from the Github button thingy at the top right, and extract the Zip to that folder...

## Copy GO_TEMPLATE.CMD to GO.CMD
(First time only, or for every variation you need)
In that folder, make a copy of `GO_TEMPLATE.CMD` - we'll use `GO.CMD` as our name.

## Edit GO.CMD parameters
It's time to edit GO.CMD in your favourite text editor.

Set the upload settings path in GO.CMD, and set your proxy URL if you need one.

Edit these lines, making sure not to add spaces near the equals signs (=) - CMD is compact, and means what it says!

`SET "UPLOADCONFIG=Upload-LogAnalyticsData.settings.json"`

You can also edit the type of requests you want to collect, by editing the line

`SET COLLECTIONTARGET=AllRequests`

Here are the suggested alternatives:

| CollectionTarget | Description |
| ---------------- | ----------- |
|`AllRequests`     | (default) Every request still in the CA database [2], whether issued, denied, failed, revoked. This is the obvious option for detailed investigation at a given point in time, and provides the best visibility of all activity (still) recorded by the CA DB|
|`ActiveCertsBasic`| Certificates which were issued successfully [2], which are still within their validity period|
|`IssuedCertsBasic`| Certificates which were issued successfully at any point [2]|
|`Issued30Day`     | Certs issued in the last 30 days |
|`Denied30Day`     | Requests which didn't make it in the last 30 days|
|`Everything`      | Everything! |
|`EverythingCurrent`| Everything which hasn't expired (expanded ActiveCertsBasic) |

Each *CollectionTarget* listed above is a built-in option implemented in `LargeLogger.cmd` - inspect that file for other possible pre-existing options! Every collection option supported by LargeLogger is assumed to be supported, but hasn't been tested. You can make your own too - see the Wiki for ideas.

The destination table is selected by the DCR configured during setup.
GO.CMD runs unattended; required upload settings must be saved beforehand.

----------------------------------------------------------------------------------------------------

## Install/specify PowerShell 7 EXE

TACARS was originally made for PS 5.1, but the feature and performance benefits of PS7 turned out to be 
very compelling!

It wouldn't be hard to retrofit for PS 5.1 again, accepting a few limitations and ~50% performance, so if
you need that, go for it! Otherwise, an isolated PS7 instance is the recommended option.

If you've got PS7 installed system-wide, you (probably) need to edit the line:

`SET PWSHPATH=PS7\PWSH.EXE`
to

`SET PWSHPATH=PWSH.EXE`

... Assuming the system PATH contains the path to the PWSH EXE.

But if you want to install PS7 in an isolated folder, you can! (And on a production CA, arguably *should*!) 

Here's how:
### Download the standalone PowerShell 7.x Zip
https://docs.microsoft.com/en-us/powershell/scripting/install/installing-powershell-on-windows?view=powershell-7.2#installing-the-zip-package
### Extract the PS7 binaries to a folder under this one
eg: if we're in `D:\TACARS` now, I'd suggest `D:\TACARS\PS7` so that PWSH.EXE is at `D:\TACARS\PS7\PWSH.EXE`
### Edit GO.CMD 
And depending on where you extracted to, change the line

`SET PWSHPATH=PS7\PWSH.EXE` to 

`SET PWSHPATH=MYIDEAWASBETTER\PWSH.EXE`
(and it wasn't, btw!) 

You can use a relative (more flexible) or fully-qualified (more robust) path to PWSH as needed.

----------------------------------------------------------------------------------------------------

## Ready to run! 

- Open an Admin command prompt in `D:\TACARS`
- Run `GO.CMD`
  - (Or run `GO NOUPLOAD` if you just want the CSV output)
- Marvel at the speed with which things run (no, really, PS7 is super impressive)
- Check for and fix any errors!
- Report any problems!

----------------------------------------------------------------------------------------------------

## When Things Go Wrong

Oh yes, it'll happen.

If an upload fails, keep the CSV and rerun `Upload-LogAnalyticsData.ps1` directly
after fixing the problem. Earlier batches may already have been accepted;
retrying the whole file can produce duplicates. The uploader leaves the CSV and
collection watermarks unchanged. Collection watermarks track exports, not uploads.
Retry a failed upload before running GO.CMD again, which replaces that CSV.

----------------------------------------------------------------------------------------------------

# Known Issues

- General fragility/fiddliness 
  - TACARS initial release is *cobbleware*, not *engineering*! It's designed to be Proof Of Concept-y.
  - Maybe later it'll be the *Totally Awesome* CA Reporting System! Maybe...
  - But designed so that if it runs once, it'll run next time as well, and just upload the new IDs since last time

- Assume you'll need a new LA table occasionally
  - Log Analytics currently retains records for up to 2 years
    - and is read-only once records are uploaded
  - This could be a benefit or a hazard for CA reporting
  - Keep in mind that the LA table is not a *live* copy of the CA database
    - You may need to run AllRequests / ActiveCertsBasic to another table in order to see any changes
    - Example: When you issue a request, disposition changes to 20 - if that happens for a request issued in the past, you won't see that in the next upload, you need a complete new DB upload to see that. 

- There's an odd set of dependencies between the logging systems, which results in the last log
  being overwritten when there's nothing new to do. 
  - Assume this is by-design for this version, but considering a more integrated logging system for future versions.

----------------------------------------------------------------------------------------------------

# Footnotes
[1] aka *TristanK's Awful CA Reporting System*, but that didn't seem like it'd *sell*!

[2] Couple of things about "DB" history: `certutil -deleterow` will purge requests from the CA database,
and you can configure the CA not to log issuance of certain templates in the database *at all*. TACARS 
can only report on requests it can find, so if you've purged a buncha requests from the database, it's 
not going to find them [3].

[3] Other methods might, though, like CA Auditing - they might still be visible from the CA Event Logs,
if they're being collected and archived somewhere. See editorial in [4].

[4] General Windows Event Log archival/collection is considered a *solved problem* by this project. 
TACARS is more about the forensic value remaining in the database itself. Not logging something to 
the DB implies two things: 1- it's so short-lived that it's not of value, or 2- it's so low-value it's 
not worth logging [5]. There's a CA-level switch *as well as* a template-level switch required to 
implement *non-logging*, so it has already been considered twice in most cases...

[5] Not all human decisions are good ones.
