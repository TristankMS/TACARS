[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [ValidateSet('AllRequests','ActiveCertsBasic','IssuedCertsBasic',"Everything","EverythingCurrent")]
    [string]$CollectionTarget,
    [Parameter()]
    [string]$UploadConfigFile = (Join-Path $PSScriptRoot 'Upload-LogAnalyticsData.settings.json'),
    [Parameter()]
    [string]$ProxyServerURL,  # eg http://10.1.1.254:3128
    [Parameter(Mandatory=$false)]
    [string]
    $ExportBackupPath,
    [Switch]
    $NoUpload,
    [Switch]
    $NonInteractive
)

$ErrorActionPreference = 'Stop'
$ScriptName = "ExportCertificateData.ps1"
# IF the upload has completed, run a new log dump

Write-host -ForegroundColor Green "$ScriptName - Export certs since last run..."
# Get certs since last run
& .\LargeLogger.cmd "$CollectionTarget.log" $CollectionTarget
if ($LASTEXITCODE -ne 0) { throw "LargeLogger failed with exit code $LASTEXITCODE." }

Write-host -ForegroundColor Green "$ScriptName - Convert exported certs to CSV with Process-Certutil-D"
# convert to CSV
if(!$ExportBackupPath){
    .\process-certutil-d.ps1 -InputFile ".\$CollectionTarget.log" -ExportFile ".\$CollectionTarget.csv" -CAName "$($env:Computername)"
} else{
    .\process-certutil-d.ps1 -InputFile ".\$CollectionTarget.log" -ExportFile ".\$CollectionTarget.csv" -CAName "$($env:Computername)" -ExportBackupPath $ExportBackupPath
}

if($NoUpload -eq $false){
    if(Test-Path ".\$CollectionTarget.csv" -PathType Leaf){
        Write-host -ForegroundColor Green "$ScriptName - Upload exported records to Log Analytics with Upload-LogAnalyticsData.ps1"
        $uploadParameters = @{ CSVFile = ".\$CollectionTarget.csv"; ConfigFile = $UploadConfigFile; NonInteractive = $NonInteractive }
        if($ProxyServerURL){ $uploadParameters.ProxyServerURL = $ProxyServerURL }
        .\Upload-LogAnalyticsData.ps1 @uploadParameters
        Write-host -ForegroundColor Green "$ScriptName - Script complete for $CollectionTarget"
    } else{
        Write-host -ForegroundColor Green "$ScriptName - No new CSV records to upload"
    }
} else{
    Write-host -ForegroundColor Green "$ScriptName - Skipping log upload due to -NoUpload being set"
}

#Done

