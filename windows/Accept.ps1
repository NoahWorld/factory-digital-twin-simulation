param([ValidateSet('Full','Timing','AfterBoot')][string]$Mode='Full')
. "$PSScriptRoot\Environment.ps1"
$ErrorActionPreference='Stop'
$boot=(Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$obs=(Get-Item -LiteralPath "$apps\OBS-Studio\bin\64bit\obs.dll").VersionInfo.FileVersion
if ($obs -ne '33.0.3') {throw 'Unexpected libobs version. Check library compatibility before testing.'}
$env:PYTHONUTF8='1'
$env:PYTHONDONTWRITEBYTECODE='1'
$run=Join-Path (Join-Path $kit 'factory-digital-twin-simulation') 'scripts\plant-demo\plant\acceptance.py'
& "$apps\Python313\python.exe" -B -u -X utf8 $run $Mode $boot
if ($LASTEXITCODE) {exit $LASTEXITCODE}
