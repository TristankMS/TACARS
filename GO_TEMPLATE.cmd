@Echo Off
SETLOCAL 

:: Customize this file and save as GO.CMD (or save multiple versions as you like...)

:: Run Setup-Upload.ps1 to create the upload settings file.
SET "UPLOADCONFIG=Upload-LogAnalyticsData.settings.json"

:: ProxyURL format: http://nameOrIp:port or blank for no proxy
SET "PROXYURL="
:: eg SET "PROXYURL=http://10.1.1.1:3128"

:: Set the collection target type - defaults to AllRequests. 
:: Other options: ActiveCertsBasic, IssuedCertsBasic
SET COLLECTIONTARGET=AllRequests

:: Path to the PowerShell 7 (or later) executable. If in system PATH, just PWSH.EXE should suffice
SET "PWSHPATH=PS7\PWSH.EXE"

:: Want a backup of the intermediate CSV files? We can do that...
:: The folder will be created for you if it doesn't exist, so get it right!
SET "ExtraBackup="
:: e.g. SET "ExtraBackup=C:\ExtraLogs"

:: Create backup folder if needed
if NOT defined EXTRABACKUP goto PrepareAndRun
IF NOT EXIST "%EXTRABACKUP%" (
    echo Creating %EXTRABACKUP%
    MD "%EXTRABACKUP%"
)
:: Expand any required script parameters...
:PrepareAndRun 
if defined PROXYURL (SET PROXYBIT= -ProxyServerURL "%PROXYURL%") ELSE (SET "PROXYBIT=")
if defined EXTRABACKUP (SET EXTRABIT= -ExportBackupPath "%EXTRABACKUP%") ELSE (SET "EXTRABIT=")
if NOT defined COLLECTIONTARGET SET COLLECTIONTARGET=AllRequests
if /I "%1"=="NOUPLOAD" SET NOUPLOADBIT= -NoUpload

:: Run PowerShell 7 with the parameters above.
"%PWSHPATH%" -File ".\ExportCertificateData.ps1" -CollectionTarget "%COLLECTIONTARGET%" -UploadConfigFile "%UPLOADCONFIG%" %PROXYBIT% %EXTRABIT% %NOUPLOADBIT% -NonInteractive

:: And we're done!
ENDLOCAL
