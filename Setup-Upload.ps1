#Requires -Version 7.0
[CmdletBinding()]
param (
    [string]$ConfigFile = (Join-Path $PSScriptRoot 'Upload-LogAnalyticsData.settings.json'),
    [string]$DcrResourceId,
    [string]$WorkspaceResourceId,
    [string]$SubscriptionId,
    [string]$ResourceGroupName,
    [string]$DcrName,
    [string]$TableName,
    [string]$StreamName,
    [string]$DceResourceId,
    [string]$TenantId,
    [string]$ClientId,
    [string]$ClientSecret,
    [switch]$CreateApp,
    [string]$AppDisplayName,
    [switch]$NewClientSecret,
    [object]$SecretExpiresOn,
    [string]$CertificateThumbprint,
    [string]$CertificateStoreLocation,
    [Alias('Proxy')]
    [string]$ProxyServerURL,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Read-RequiredSetting {
    param ([string]$Name, [string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        if ($NonInteractive) { throw "Missing $Name." }
        $Value = Read-Host $Name
        if ([string]::IsNullOrWhiteSpace($Value)) { throw "$Name is required." }
    }
    return $Value
}

function Invoke-AzCli {
    param ([string[]]$Arguments)
    $httpProxy = $env:HTTP_PROXY
    $httpsProxy = $env:HTTPS_PROXY
    try {
        if ($ProxyServerURL) {
            $env:HTTP_PROXY = $ProxyServerURL
            $env:HTTPS_PROXY = $ProxyServerURL
        }
        $output = & az @Arguments --only-show-errors --output json 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        if ($ProxyServerURL) {
            $env:HTTP_PROXY = $httpProxy
            $env:HTTPS_PROXY = $httpsProxy
        }
    }
    $text = $output -join [Environment]::NewLine
    if ($exitCode -ne 0) {
        if ($text -match '(?i)\baz login\b|interaction_required|login_required|refresh token.*expired') {
            $hint = 'Run "az login", then rerun Setup-Upload.ps1.'
            if ($ProxyServerURL) { $hint = 'Set HTTP_PROXY and HTTPS_PROXY for your proxy, run "az login", then rerun Setup-Upload.ps1.' }
            throw "Azure CLI sign-in is required. $hint`n$text"
        }
        throw "Azure CLI failed: $text"
    }
    if (-not [string]::IsNullOrWhiteSpace($text)) { return $text | ConvertFrom-Json }
}

function Protect-SettingsFile {
    param ([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType File -Path $Path | Out-Null }
    $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetOwner($owner)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($owner.Value, 'S-1-5-32-544', 'S-1-5-18')) {
        $identity = [Security.Principal.SecurityIdentifier]::new($sid)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($identity, 'FullControl', 'Allow'))
    }
    # Persist access rules without the file provider also trying to change audit permissions.
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]::new($Path), $acl)
}

if (-not $IsWindows) { throw 'Run setup on Windows to protect the settings file with Windows file permissions.' }
$ConfigFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ConfigFile)
$saved = @{}
if (Test-Path -LiteralPath $ConfigFile -PathType Leaf) {
    $saved = Get-Content -LiteralPath $ConfigFile -Raw | ConvertFrom-Json -AsHashtable
    if ($saved -isnot [Collections.IDictionary]) { throw 'Settings must be a JSON object.' }
}
if (-not $PSBoundParameters.ContainsKey('ProxyServerURL')) { $ProxyServerURL = $saved.ProxyServerURL }
$reuseIdentity = -not $CreateApp -and
    (-not $PSBoundParameters.ContainsKey('ClientId') -or $ClientId -eq $saved.ClientId) -and
    (-not $PSBoundParameters.ContainsKey('TenantId') -or $TenantId -eq $saved.TenantId)
foreach ($name in @('TenantId', 'ClientId', 'ClientSecret', 'CertificateThumbprint', 'CertificateStoreLocation')) {
    if (-not $PSBoundParameters.ContainsKey($name) -and $saved.Contains($name) -and
        ($name -eq 'TenantId' -or $reuseIdentity)) {
        Set-Variable -Name $name -Value $saved[$name]
    }
}
if (-not $PSBoundParameters.ContainsKey('DcrResourceId') -and -not $WorkspaceResourceId -and
    -not $ResourceGroupName -and -not $PSBoundParameters.ContainsKey('DcrName')) {
    $DcrResourceId = $saved.DcrResourceId
}
if ($DcrResourceId -and $DcrResourceId -eq $saved.DcrResourceId -and
    -not $PSBoundParameters.ContainsKey('StreamName') -and $saved.StreamName) {
    $StreamName = $saved.StreamName
}
if ($PSBoundParameters.ContainsKey('ClientSecret') -and -not $PSBoundParameters.ContainsKey('CertificateThumbprint')) { $CertificateThumbprint = '' }
if ($PSBoundParameters.ContainsKey('CertificateThumbprint') -and -not $PSBoundParameters.ContainsKey('ClientSecret')) { $ClientSecret = '' }
if ($NewClientSecret) {
    if ($PSBoundParameters.ContainsKey('ClientSecret') -or $PSBoundParameters.ContainsKey('CertificateThumbprint')) {
        throw 'Use NewClientSecret without supplying another credential.'
    }
    $ClientSecret = ''
    $CertificateThumbprint = ''
}
if ($ClientSecret -and $CertificateThumbprint) { throw 'Specify either ClientSecret or CertificateThumbprint, not both.' }
if ($CreateApp -and $ClientId) { throw 'Specify either CreateApp or ClientId, not both.' }
if ($CreateApp -and $ClientSecret) { throw 'A new app needs a generated secret or a certificate.' }

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI is missing. Install it using "winget install Microsoft.AzureCLI" or https://learn.microsoft.com/en-us/cli/azure/install-azure-cli-windows, then open a new PowerShell window, run "az login" and rerun setup.'
}
$loginArgs = @('account', 'get-access-token', '--query', 'expiresOn')
if ($SubscriptionId) {
    $loginArgs += @('--subscription', $SubscriptionId)
} elseif ($DcrResourceId -match '^/subscriptions/([^/]+)/') {
    $loginArgs += @('--subscription', $matches[1])
} elseif ($TenantId) {
    $loginArgs += @('--tenant', $TenantId)
}
$null = Invoke-AzCli $loginArgs

if (-not $DcrResourceId -and -not $WorkspaceResourceId -and -not $NonInteractive) {
    $DcrResourceId = Read-Host 'Existing DCR resource ID (leave blank to create or locate one by name)'
}
if ($DcrResourceId -match '^/subscriptions/([^/]+)/') {
    if ($SubscriptionId -and $SubscriptionId -ne $matches[1]) { throw 'SubscriptionId must match the DCR subscription.' }
    $SubscriptionId = $matches[1]
}
if (-not $DcrResourceId) { $SubscriptionId = Read-RequiredSetting 'SubscriptionId for the DCR' $SubscriptionId }
$accountArgs = @('account', 'show')
if ($SubscriptionId) { $accountArgs += @('--subscription', $SubscriptionId) }
$account = Invoke-AzCli $accountArgs
if ($account.environmentName -ne 'AzureCloud') { throw 'These scripts currently use Azure public cloud endpoints.' }
if ($TenantId -and $TenantId -ne $account.tenantId) { throw "Run az login --tenant $TenantId and select the intended subscription first." }
$TenantId = $account.tenantId
if (-not $SubscriptionId) { $SubscriptionId = $account.id }

if (-not $ClientId -and -not $CreateApp) {
    if ($NonInteractive) { throw 'Supply ClientId or CreateApp.' }
    if ($ClientSecret) {
        $ClientId = Read-RequiredSetting 'ClientId for the supplied secret' ''
    } else {
        $ClientId = Read-Host 'Existing application (client) ID (leave blank to create a new app)'
    }
    if (-not $ClientId) { $CreateApp = $true }
}
if ($CreateApp) {
    $AppDisplayName = Read-RequiredSetting 'AppDisplayName for the new app' $AppDisplayName
} else {
    $guid = [guid]::Empty
    if (-not [guid]::TryParse($ClientId, [ref]$guid)) { throw 'ClientId must be an application/client GUID.' }
    $app = Invoke-AzCli @('ad', 'app', 'show', '--id', $ClientId)
}
if ($CertificateThumbprint) {
    $CertificateStoreLocation = Read-RequiredSetting 'CertificateStoreLocation (CurrentUser or LocalMachine)' $CertificateStoreLocation
    if ($CertificateStoreLocation -notin @('CurrentUser', 'LocalMachine')) { throw 'CertificateStoreLocation must be CurrentUser or LocalMachine.' }
    $cert = Get-Item "Cert:\$CertificateStoreLocation\My\$CertificateThumbprint"
    try {
        if (-not $cert.HasPrivateKey -or $cert.NotAfter.ToUniversalTime() -le [datetime]::UtcNow -or
            $cert.NotBefore.ToUniversalTime() -gt [datetime]::UtcNow) {
            throw 'The authentication certificate must be valid and have a private key.'
        }
        $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        if ($null -eq $rsa) { throw 'The authentication certificate requires an RSA private key.' }
        $rsa.Dispose()
        $keyIdentifier = [Convert]::ToBase64String($cert.GetCertHash())
        $certificateData = [Convert]::ToBase64String($cert.RawData)
        $certificateExpiry = $cert.NotAfter.ToUniversalTime().ToString('o')
    } finally {
        $cert.Dispose()
    }
} else {
    if (-not $ClientSecret -and -not $NewClientSecret -and -not $CreateApp) {
        if ($NonInteractive) { throw 'Supply ClientSecret, CertificateThumbprint or NewClientSecret.' }
        $ClientSecret = [System.Net.NetworkCredential]::new('', (Read-Host 'Client secret (leave blank to create a new secret)' -AsSecureString)).Password
        if (-not $ClientSecret) { $NewClientSecret = $true }
    }
    if ($NewClientSecret -or $CreateApp) {
        $secretExpiryDate = [datetime]::MinValue
        if ($SecretExpiresOn -is [datetime]) {
            $secretExpiryDate = $SecretExpiresOn
        } else {
            $expiryInput = Read-RequiredSetting 'SecretExpiresOn (yyyy-MM-dd or ISO 8601)' $SecretExpiresOn
            if (-not [datetime]::TryParse($expiryInput, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None, [ref]$secretExpiryDate)) { throw 'SecretExpiresOn must be a valid date.' }
        }
        if ($secretExpiryDate.ToUniversalTime() -le [datetime]::UtcNow) { throw 'SecretExpiresOn must be in the future.' }
    }
}

if (-not $DcrResourceId) {
    $ResourceGroupName = Read-RequiredSetting 'ResourceGroupName for the DCR' $ResourceGroupName
    $DcrName = Read-RequiredSetting 'DcrName' $DcrName
    $existing = @(Invoke-AzCli @('resource', 'list', '--resource-group', $ResourceGroupName, '--subscription', $SubscriptionId,
        '--resource-type', 'Microsoft.Insights/dataCollectionRules', '--name', $DcrName))
    if ($existing.Count -gt 0) {
        $DcrResourceId = $existing[0].id
    } else {
        $WorkspaceResourceId = Read-RequiredSetting 'WorkspaceResourceId' $WorkspaceResourceId
        $TableName = Read-RequiredSetting 'TableName (including _CL)' $TableName
        if (-not $StreamName) { $StreamName = 'Custom-ADCS_Certificate_Export' }
        if ($StreamName -ne 'Custom-ADCS_Certificate_Export') { throw 'New DCRs use the Custom-ADCS_Certificate_Export stream.' }
        if (-not $DceResourceId -and -not $NonInteractive) {
            $DceResourceId = Read-Host 'Existing DCE resource ID (leave blank to use the DCR ingestion endpoint)'
        }
        $workspace = Invoke-AzCli @('resource', 'show', '--ids', $WorkspaceResourceId, '--api-version', '2025-02-01')
        if ($DceResourceId) {
            $dce = Invoke-AzCli @('resource', 'show', '--ids', $DceResourceId, '--api-version', '2024-03-11')
            if ($dce.location -ne $workspace.location) { throw 'The DCE and workspace must be in the same region.' }
        }
        $template = Join-Path $PSScriptRoot 'ADCS-Export.json'
        if (-not (Test-Path -LiteralPath $template -PathType Leaf)) { throw "Deployment template not found: $template" }
        $deploymentArgs = @('deployment', 'group', 'create', '--subscription', $SubscriptionId, '--resource-group', $ResourceGroupName,
            '--template-file', $template, '--parameters', "workspaceResourceId=$WorkspaceResourceId", "tableName=$TableName", "dcrName=$DcrName")
        if ($DceResourceId) { $deploymentArgs += "dceResourceId=$DceResourceId" }
        Write-Host -ForegroundColor Green 'Creating the table and DCR...'
        $deployment = Invoke-AzCli $deploymentArgs
        $DcrResourceId = $deployment.properties.outputs.dcrResourceId.value
        if (-not $DcrResourceId) { throw 'The deployment did not return a DCR resource ID.' }
    }
}
if ($DcrResourceId -notmatch '^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Insights/dataCollectionRules/[^/]+$') {
    throw 'DcrResourceId must be a full DCR resource ID.'
}
$dcr = Invoke-AzCli @('resource', 'show', '--ids', $DcrResourceId, '--api-version', '2024-03-11')
$StreamName = Read-RequiredSetting "StreamName (available: $($dcr.properties.streamDeclarations.PSObject.Properties.Name -join ', '))" $StreamName
$columns = @($dcr.properties.streamDeclarations.$StreamName.columns)
$expectedNames = @('TimeGenerated', 'Host', 'RowID', 'RequestID', 'RequestSubmitted', 'Requester', 'Disposition',
    'DispositionMessage', 'Serial', 'Subject_CN', 'ValidFrom', 'ValidTo', 'EKU', 'CDP', 'AIA', 'AKI', 'SKI',
    'Subject_C', 'Subject_O', 'Subject_OU', 'Subject_DN', 'Subject_Email', 'SAN', 'Template', 'TemplateMajor',
    'TemplateMinor', 'BinaryCert', 'RequestStatusCode', 'RevocationDate', 'EffectiveRevocationDate', 'RequestAttributes', 'SIDExt')
$longNames = @('RowID', 'RequestID', 'TemplateMajor', 'TemplateMinor')
$dateNames = @('TimeGenerated', 'RequestSubmitted', 'ValidFrom', 'ValidTo', 'RevocationDate', 'EffectiveRevocationDate')
if ($columns.Count -ne 32 -or (Compare-Object $expectedNames @($columns.name) -CaseSensitive)) {
    throw "DCR stream $StreamName must declare the 32 TACARS columns."
}
foreach ($column in $columns) {
    $expectedType = if ($column.name -in $longNames) { 'long' } elseif ($column.name -in $dateNames) { 'datetime' } else { 'string' }
    if ($column.type -cne $expectedType) { throw "DCR column $($column.name) must have type $expectedType." }
}
$flows = @($dcr.properties.dataFlows | Where-Object { $StreamName -in $_.streams })
if ($flows.Count -ne 1 -or $flows[0].destinations.Count -ne 1 -or $flows[0].outputStream -notlike 'Custom-*_CL') {
    throw 'The selected stream must route to one custom Log Analytics table.'
}
$destinations = @($dcr.properties.destinations.logAnalytics | Where-Object { $_.name -eq $flows[0].destinations[0] })
if ($destinations.Count -ne 1) { throw 'The stream must have one Log Analytics workspace destination.' }
$actualWorkspaceId = $destinations[0].workspaceResourceId
if ($WorkspaceResourceId -and $WorkspaceResourceId -ne $actualWorkspaceId) { throw 'The DCR targets a different workspace.' }
$actualTableName = $flows[0].outputStream.Substring('Custom-'.Length)
if ($TableName -and $TableName -ne $actualTableName) { throw 'The DCR targets a different table.' }
$table = Invoke-AzCli @('resource', 'show', '--ids', "$actualWorkspaceId/tables/$actualTableName", '--api-version', '2025-02-01')
$tableColumns = @($table.properties.schema.columns) + @($table.properties.schema.standardColumns)
foreach ($column in $columns) {
    $match = @($tableColumns | Where-Object { $_.name -ceq $column.name })
    if ($match.Count -eq 0 -or @($match | Where-Object { $_.type -ine $column.type }).Count -gt 0) {
        throw "Table column $($column.name) does not match the DCR stream."
    }
}

$endpointId = $dcr.properties.dataCollectionEndpointId
if ($DceResourceId) { $endpointId = $DceResourceId }
if ($endpointId) {
    $dce = Invoke-AzCli @('resource', 'show', '--ids', $endpointId, '--api-version', '2024-03-11')
    if ($dce.location -ne $dcr.location) { throw 'The DCE and DCR must be in the same region.' }
    if ($endpointId -ne $dcr.properties.dataCollectionEndpointId) {
        $null = Invoke-AzCli @('resource', 'update', '--ids', $DcrResourceId, '--api-version', '2024-03-11',
            '--set', "properties.dataCollectionEndpointId=$endpointId")
    }
    $IngestionEndpoint = $dce.properties.logsIngestion.endpoint
} else {
    $IngestionEndpoint = $dcr.properties.endpoints.logsIngestion
}
if (-not $IngestionEndpoint -or -not $dcr.properties.immutableId) { throw 'The DCR needs an ingestion endpoint and immutable ID.' }

if ($CreateApp) {
    $app = Invoke-AzCli @('ad', 'app', 'create', '--display-name', $AppDisplayName)
    $ClientId = $app.appId
    Write-Host -ForegroundColor Green "Created application $ClientId"
}
$principals = @(Invoke-AzCli @('ad', 'sp', 'list', '--filter', "appId eq '$ClientId'", '--all'))
if ($principals.Count -eq 0) {
    $principal = Invoke-AzCli @('ad', 'sp', 'create', '--id', $ClientId)
} else {
    $principal = $principals[0]
}
if (-not $principal.id) { throw 'No service principal object ID was returned.' }
$publisherRoleId = '3913510d-42f4-4e42-8a64-420c390055eb'
$assignments = @(Invoke-AzCli @('role', 'assignment', 'list', '--scope', $DcrResourceId, '--fill-principal-name', 'false'))
$assigned = @($assignments | Where-Object {
    $_.principalId -eq $principal.id -and $_.roleDefinitionId -like "*/$publisherRoleId"
})
if ($assigned.Count -eq 0) {
    $null = Invoke-AzCli @('role', 'assignment', 'create', '--assignee-object-id', $principal.id,
        '--assignee-principal-type', 'ServicePrincipal', '--role', $publisherRoleId, '--scope', $DcrResourceId)
    Write-Host 'Assigned Monitoring Metrics Publisher. Azure role propagation can take several minutes.'
}

$expiry = if ($reuseIdentity -and $ClientSecret -eq $saved.ClientSecret) { $saved.ClientSecretExpiresOn } else { $null }
if ($CertificateThumbprint) {
    $registered = @($app.keyCredentials | Where-Object { $_.customKeyIdentifier -eq $keyIdentifier })
    if ($registered.Count -eq 0) {
        $null = Invoke-AzCli @('ad', 'app', 'credential', 'reset', '--id', $ClientId, '--append',
            '--cert', $certificateData, '--end-date', $certificateExpiry)
    }
} else {
    if ($NewClientSecret -or $CreateApp) {
        $credential = Invoke-AzCli @('ad', 'app', 'credential', 'reset', '--id', $ClientId, '--append',
            '--display-name', 'TACARS upload', '--end-date', $secretExpiryDate.ToUniversalTime().ToString('o'))
        $ClientSecret = $credential.password
        $expiry = $secretExpiryDate.ToUniversalTime().ToString('o')
        if (-not $ClientSecret) { throw 'No client secret was returned.' }
    }
}
$settings = [ordered]@{
    TenantId = $TenantId
    ClientId = $ClientId
    DcrResourceId = $DcrResourceId
    DcrImmutableId = $dcr.properties.immutableId
    IngestionEndpoint = $IngestionEndpoint
    StreamName = $StreamName
}
if ($CertificateThumbprint) {
    $settings.CertificateThumbprint = $CertificateThumbprint
    $settings.CertificateStoreLocation = $CertificateStoreLocation
} else {
    $settings.ClientSecret = $ClientSecret
    if ($expiry) { $settings.ClientSecretExpiresOn = $expiry }
}
if ($ProxyServerURL) { $settings.ProxyServerURL = $ProxyServerURL }
$folder = Split-Path -Parent $ConfigFile
if (-not (Test-Path -LiteralPath $folder -PathType Container)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
Protect-SettingsFile $ConfigFile
$settings | ConvertTo-Json | Set-Content -LiteralPath $ConfigFile -Encoding utf8
Write-Host -ForegroundColor Green "Upload settings saved to $ConfigFile"
if ($expiry) { Write-Host "Client secret expires $expiry" }
Write-Host 'Grant the upload account read access to this file if it differs from the setup account.'
$uploadScript = (Join-Path $PSScriptRoot 'Upload-LogAnalyticsData.ps1').Replace("'", "''")
$configArgument = $ConfigFile.Replace("'", "''")
Write-Host ''
Write-Host 'Test ingestion (sends three clearly marked synthetic records):'
Write-Host "  & '$uploadScript' -ConfigFile '$configArgument' -SendTestRecords -NonInteractive"
Write-Host "Allow a few minutes, then query the workspace: $actualTableName | where Host startswith 'TACARS-TEST-'"
Write-Host 'Upload an existing CSV:'
Write-Host "  & '$uploadScript' -ConfigFile '$configArgument' -CSVFile '.\AllRequests.csv' -NonInteractive"
Write-Host 'For collection on the CA, copy GO_TEMPLATE.cmd to GO.cmd and configure PWSHPATH and UPLOADCONFIG.'
Write-Host "Set UPLOADCONFIG to $ConfigFile, then run GO.cmd from an elevated command prompt in the TACARS folder."
