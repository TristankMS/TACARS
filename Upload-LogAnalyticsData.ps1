#Requires -Version 7.0
[CmdletBinding()]
param (
    [string]$CSVFile,
    [switch]$SendTestRecords,
    [string]$ConfigFile = (Join-Path $PSScriptRoot 'Upload-LogAnalyticsData.settings.json'),
    [string]$TenantId,
    [string]$ClientId,
    [string]$ClientSecret,
    [string]$CertificateThumbprint,
    [string]$CertificateStoreLocation,
    [string]$DcrImmutableId,
    [string]$IngestionEndpoint,
    [string]$StreamName,
    [Alias('Proxy')]
    [string]$ProxyServerURL,
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'

function Read-RequiredSetting {
    param ([string]$Name, [string]$Value, [switch]$Secret)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        if ($NonInteractive) { throw "Missing $Name. Supply it as a parameter or in $ConfigFile." }
        if ($Secret) {
            $Value = [System.Net.NetworkCredential]::new('', (Read-Host $Name -AsSecureString)).Password
        } else {
            $Value = Read-Host $Name
        }
        if ([string]::IsNullOrWhiteSpace($Value)) { throw "$Name is required." }
    }
    return $Value
}

function ConvertTo-Base64Url {
    param ([byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-UploadToken {
    $tokenUri = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
    $form = @{
        client_id = $ClientId
        scope = 'https://monitor.azure.com/.default'
        grant_type = 'client_credentials'
    }
    if ($CertificateThumbprint) {
        $cert = Get-Item "Cert:\$CertificateStoreLocation\My\$CertificateThumbprint"
        if (-not $cert.HasPrivateKey -or $cert.NotAfter.ToUniversalTime() -le [datetime]::UtcNow -or
            $cert.NotBefore.ToUniversalTime() -gt [datetime]::UtcNow) {
            throw 'The authentication certificate must be valid and have an accessible RSA private key.'
        }
        $header = @{ alg = 'RS256'; typ = 'JWT'; x5t = (ConvertTo-Base64Url $cert.GetCertHash()) }
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $claims = @{ aud = $tokenUri; iss = $ClientId; sub = $ClientId; jti = [guid]::NewGuid().ToString(); nbf = $now - 60; exp = $now + 600 }
        $unsigned = (ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($header | ConvertTo-Json -Compress)))) + '.' +
            (ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress))))
        $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
        if ($null -eq $rsa) { throw 'The authentication certificate requires an RSA private key.' }
        try {
            $signature = $rsa.SignData([Text.Encoding]::UTF8.GetBytes($unsigned),
                [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $form.client_assertion = $unsigned + '.' + (ConvertTo-Base64Url $signature)
            $form.client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        } finally {
            $rsa.Dispose()
            $cert.Dispose()
        }
    } else {
        $form.client_secret = $ClientSecret
    }
    $token = Invoke-RestMethod -Uri $tokenUri -Method Post -Body $form -ContentType 'application/x-www-form-urlencoded' @RequestOptions
    if (-not $token.access_token -or [int]$token.expires_in -le 0) { throw 'Entra ID returned an invalid token response.' }
    $script:AccessToken = $token.access_token
    $script:TokenExpiresAt = [datetime]::UtcNow.AddSeconds([int]$token.expires_in)
}

function Send-UploadBatch {
    param ([string[]]$Records, [int]$BatchNumber)
    $body = [Text.Encoding]::UTF8.GetBytes('[' + ($Records -join ',') + ']')
    Write-Host -ForegroundColor Green "BATCH $BatchNumber - $($Records.Count) records, $($body.Length) bytes"
    for ($attempt = 0; $attempt -le 5; $attempt++) {
        if (-not $script:AccessToken -or $script:TokenExpiresAt -le [datetime]::UtcNow.AddSeconds(60)) { Get-UploadToken }
        $response = Invoke-WebRequest -Uri $UploadUri -Method Post -Body $body -ContentType 'application/json; charset=utf-8' `
            -Headers @{ Authorization = "Bearer $script:AccessToken"; 'x-ms-client-request-id' = [guid]::NewGuid().ToString() } `
            -SkipHttpErrorCheck @RequestOptions
        $status = [int]$response.StatusCode
        if ($status -eq 204) { return }
        if ($attempt -eq 5 -or $status -notin @(401, 408, 429, 500, 502, 503, 504)) {
            throw "Batch $BatchNumber failed: HTTP $status. $($response.Content)"
        }
        if ($status -eq 401) { $script:AccessToken = $null }
        $delay = [Math]::Min(30, [Math]::Pow(2, $attempt))
        $retryAfter = @($response.Headers['Retry-After'])[0]
        [int]$seconds = 0
        $retryDate = [DateTimeOffset]::MinValue
        if ([int]::TryParse($retryAfter, [ref]$seconds) -and $seconds -ge 0) {
            $delay = $seconds
        } elseif ([DateTimeOffset]::TryParse($retryAfter, [ref]$retryDate)) {
            $delay = [Math]::Max(0, [Math]::Ceiling(($retryDate - [DateTimeOffset]::UtcNow).TotalSeconds))
        }
        if ($delay -gt 300) { throw "Batch $BatchNumber received HTTP $status with Retry-After over five minutes. Retry the upload later." }
        Write-Warning "Batch $BatchNumber received HTTP $status; retrying in $delay seconds."
        Start-Sleep -Seconds $delay
    }
}

function ConvertTo-UploadRecord {
    param ([pscustomobject]$Row, [int]$RowNumber)
    $record = [ordered]@{ TimeGenerated = $UploadTime }
    foreach ($column in $ColumnTypes.GetEnumerator()) {
        $sourceName = $column.Key -replace '^Subject_', 'Subject-'
        $property = $Row.PSObject.Properties[$sourceName]
        if ($null -eq $property) { $property = $Row.PSObject.Properties[$column.Key] }
        if ($null -eq $property) { throw "CSV is missing column $sourceName." }
        $value = [string]$property.Value
        switch ($column.Value) {
            'long' {
                [long]$number = 0
                if ([string]::IsNullOrWhiteSpace($value)) {
                    $record[$column.Key] = $null
                } elseif ([long]::TryParse($value, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
                    $record[$column.Key] = $number
                } else {
                    throw "CSV row $RowNumber has an invalid $($column.Key)."
                }
            }
            'datetime' {
                $date = [DateTimeOffset]::MinValue
                if ([string]::IsNullOrWhiteSpace($value)) {
                    $record[$column.Key] = $null
                } elseif ($value -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?(?:Z|[+-]\d{2}:\d{2})$' -and
                    [DateTimeOffset]::TryParse($value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$date)) {
                    $record[$column.Key] = $date.UtcDateTime.ToString('o')
                } else {
                    throw "CSV row $RowNumber has an invalid $($column.Key); expected an ISO 8601 date with a time zone."
                }
            }
            'string' {
                if ([Text.Encoding]::UTF8.GetByteCount($value) -gt 65536) {
                    throw "CSV row $RowNumber column $($column.Key) exceeds the 64 KB ingestion field limit."
                }
                $record[$column.Key] = $value
            }
        }
    }
    if (-not $record.RequestID -or [string]::IsNullOrWhiteSpace($record.Host)) {
        throw "CSV row $RowNumber requires Host and a positive RequestID."
    }
    return ConvertTo-Json -InputObject $record -Depth 4 -Compress
}

$settings = @{}
if (Test-Path -LiteralPath $ConfigFile -PathType Leaf) {
    $settings = Get-Content -LiteralPath $ConfigFile -Raw | ConvertFrom-Json -AsHashtable
    if ($settings -isnot [Collections.IDictionary]) { throw 'Settings must be a JSON object.' }
} elseif ($PSBoundParameters.ContainsKey('ConfigFile')) {
    throw "Settings file not found: $ConfigFile"
}
$reuseCredential = (-not $PSBoundParameters.ContainsKey('ClientId') -or $ClientId -eq $settings.ClientId) -and
    (-not $PSBoundParameters.ContainsKey('TenantId') -or $TenantId -eq $settings.TenantId)
foreach ($name in @('TenantId', 'ClientId', 'ClientSecret', 'CertificateThumbprint', 'CertificateStoreLocation', 'DcrImmutableId', 'IngestionEndpoint', 'StreamName', 'ProxyServerURL')) {
    if (-not $PSBoundParameters.ContainsKey($name) -and $settings.Contains($name) -and
        ($name -notin @('ClientSecret', 'CertificateThumbprint') -or $reuseCredential)) {
        Set-Variable -Name $name -Value $settings[$name]
    }
}
# An explicit credential selects its authentication method over saved settings.
if ($PSBoundParameters.ContainsKey('ClientSecret') -and -not $PSBoundParameters.ContainsKey('CertificateThumbprint')) { $CertificateThumbprint = '' }
if ($PSBoundParameters.ContainsKey('CertificateThumbprint') -and -not $PSBoundParameters.ContainsKey('ClientSecret')) { $ClientSecret = '' }
if ($ClientSecret -and $CertificateThumbprint) { throw 'Specify either ClientSecret or CertificateThumbprint, not both.' }
if ($SendTestRecords -and $CSVFile) { throw 'Use SendTestRecords or CSVFile, not both.' }
if (-not $SendTestRecords) {
    $CSVFile = Read-RequiredSetting 'CSVFile' $CSVFile
    if (-not (Test-Path -LiteralPath $CSVFile -PathType Leaf)) { throw "CSV file not found: $CSVFile" }
}
$TenantId = Read-RequiredSetting 'TenantId' $TenantId
$ClientId = Read-RequiredSetting 'ClientId' $ClientId
foreach ($id in @($TenantId, $ClientId)) {
    $guid = [guid]::Empty
    if (-not [guid]::TryParse($id, [ref]$guid)) { throw 'TenantId and ClientId must be GUIDs.' }
}
if ($CertificateThumbprint) {
    $CertificateStoreLocation = Read-RequiredSetting 'CertificateStoreLocation (CurrentUser or LocalMachine)' $CertificateStoreLocation
    if ($CertificateStoreLocation -notin @('CurrentUser', 'LocalMachine')) { throw 'CertificateStoreLocation must be CurrentUser or LocalMachine.' }
} else {
    $ClientSecret = Read-RequiredSetting 'ClientSecret' $ClientSecret -Secret
}
$DcrImmutableId = Read-RequiredSetting 'DcrImmutableId' $DcrImmutableId
$IngestionEndpoint = Read-RequiredSetting 'IngestionEndpoint' $IngestionEndpoint
$IngestionEndpoint = $IngestionEndpoint.Trim()
$StreamName = Read-RequiredSetting 'StreamName' $StreamName
$endpoint = $null
if (-not [uri]::TryCreate($IngestionEndpoint, [UriKind]::Absolute, [ref]$endpoint) -or
    $endpoint.Scheme -ne 'https' -or $endpoint.UserInfo -or $endpoint.Query -or $endpoint.Fragment -or $endpoint.AbsolutePath -ne '/') {
    throw 'IngestionEndpoint must be an HTTPS endpoint without a path, credentials, query or fragment.'
}
$UploadUri = $IngestionEndpoint.TrimEnd('/') + '/dataCollectionRules/' + [uri]::EscapeDataString($DcrImmutableId) +
    '/streams/' + [uri]::EscapeDataString($StreamName) + '?api-version=2023-01-01'
$RequestOptions = @{ ErrorAction = 'Stop'; TimeoutSec = 120 }
if ($ProxyServerURL) { $RequestOptions.Proxy = $ProxyServerURL }
$script:AccessToken = $null
$script:TokenExpiresAt = [datetime]::MinValue
$UploadTime = [datetime]::UtcNow.ToString('o')
$ColumnTypes = [ordered]@{
    Host = 'string'; RowID = 'long'; RequestID = 'long'; RequestSubmitted = 'datetime'
    Requester = 'string'; Disposition = 'string'; DispositionMessage = 'string'; Serial = 'string'
    Subject_CN = 'string'; ValidFrom = 'datetime'; ValidTo = 'datetime'
    EKU = 'string'; CDP = 'string'; AIA = 'string'; AKI = 'string'; SKI = 'string'
    Subject_C = 'string'; Subject_O = 'string'; Subject_OU = 'string'; Subject_DN = 'string'; Subject_Email = 'string'
    SAN = 'string'; Template = 'string'; TemplateMajor = 'long'; TemplateMinor = 'long'
    BinaryCert = 'string'; RequestStatusCode = 'string'; RevocationDate = 'datetime'
    EffectiveRevocationDate = 'datetime'; RequestAttributes = 'string'; SIDExt = 'string'
}

$batch = [Collections.Generic.List[string]]::new()
$batchBytes = 2
$batchNumber = 1
$rowNumber = 0
& {
    if ($SendTestRecords) {
        $testHost = 'TACARS-TEST-' + [guid]::NewGuid().ToString('N')
        Write-Host -ForegroundColor Yellow "Sending three synthetic records with Host $testHost"
        foreach ($number in 1..3) {
            $record = [ordered]@{}
            foreach ($name in $ColumnTypes.Keys) { $record[$name] = '' }
            $record.Host = $testHost
            $record.RowID = [string]$number
            $record.RequestID = [string]$number
            $record.RequestSubmitted = $UploadTime
            $record.Requester = 'TACARS-TEST\testuser'
            $record.Disposition = '0x14 (20) -- Issued'
            $record.DispositionMessage = 'Issued'
            $record.Serial = '0000000' + $number
            $record.Subject_CN = "tacars-test-$number.invalid"
            $record.Subject_DN = "CN=tacars-test-$number.invalid"
            $record.ValidFrom = $UploadTime
            $record.ValidTo = [datetime]::UtcNow.AddYears(1).ToString('o')
            $record.EKU = 'Client Authentication (1.3.6.1.5.5.7.3.2)'
            $record.SAN = 'Empty'
            $record.CDP = 'Empty'
            $record.AIA = 'Empty'
            $record.Template = 'TACARS-TEST'
            $record.TemplateMajor = '1'
            $record.TemplateMinor = '0'
            $record.RequestStatusCode = '0x0 (WIN32: 0)'
            [pscustomobject]$record
        }
    } else {
        Import-Csv -LiteralPath $CSVFile
    }
} | ForEach-Object {
    $rowNumber++
    $json = ConvertTo-UploadRecord $_ $rowNumber
    $bytes = [Text.Encoding]::UTF8.GetByteCount($json)
    if ($bytes + 2 -gt 1000000) { throw "CSV row $rowNumber exceeds the 1 MB ingestion request limit." }
    if ($batch.Count -gt 0 -and $batchBytes + 1 + $bytes -gt 1000000) {
        Send-UploadBatch -Records $batch.ToArray() -BatchNumber $batchNumber
        $batch.Clear()
        $batchBytes = 2
        $batchNumber++
    }
    if ($batch.Count -gt 0) { $batchBytes++ }
    $batch.Add($json)
    $batchBytes += $bytes
}
if ($batch.Count -gt 0) { Send-UploadBatch -Records $batch.ToArray() -BatchNumber $batchNumber }
Write-Host -ForegroundColor Green "Completed: $rowNumber records uploaded."
