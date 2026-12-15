param([ValidateSet('Start','Stop','Status')][string]$Action='Status')
. "$PSScriptRoot\Environment.ps1"
$exe = Join-Path $node 'node.exe'
$stamp = Join-Path $runtime 'plant-bridge.json'
$root = Join-Path $PSScriptRoot 'plant-live'
$owned = $null
if (Test-Path -LiteralPath $stamp) {
    $idInfo = Get-Content -LiteralPath $stamp -Raw | ConvertFrom-Json
    $p = Get-Process -Id $idInfo.id -ErrorAction SilentlyContinue
    if ($p -and $p.Path -eq $exe -and [string]$p.StartTime.ToFileTimeUtc() -eq $idInfo.tick) { $owned=$p }
}
function Read-PlantService {
    if (!$owned -or !(Test-Path -LiteralPath $root)) { return }
    foreach ($dir in (Get-ChildItem -LiteralPath $root -Directory | Sort-Object CreationTime -Descending)) {
        if ($dir.Name -cnotmatch '^[A-F0-9]{12}$') { continue }
        $file = Join-Path $dir.FullName 'service.json'
        if (!(Test-Path -LiteralPath $file)) { continue }
        try { $info=Get-Content -LiteralPath $file -Raw | ConvertFrom-Json } catch { continue }
        if ($info.nodePid -eq $owned.Id -and $info.session -eq $dir.Name -and $dir.CreationTime -ge $owned.StartTime.AddSeconds(-1)) { return $info }
    }
}
if ($Action -eq 'Stop') {
    & "$PSScriptRoot\PlantVideo.ps1" Stop
    if (!$owned) { Write-Host 'Plant bridge is not running.'; return }
    $info = Read-PlantService
    if (!$info) { throw 'The bridge session cannot be verified. Nothing was stopped.' }
    [IO.File]::WriteAllText((Join-Path $root "$($info.session)\stop.request"),'stop')
    if (!$owned.WaitForExit(25000)) { throw 'Waiting for Plant to release the demonstration model. Check the Plant window.' }
    Write-Host 'Plant bridge closed. The rest of the platform stays online.'
    return
}
if ($Action -eq 'Status') {
    if (!$owned) { Write-Host 'Not running'; return }
    Read-PlantService | Format-List
    return
}
& "$PSScriptRoot\SMT.ps1" Web
if (!$owned) {
    if (Get-NetTCPConnection -LocalPort 18861 -State Listen -ErrorAction SilentlyContinue) {
        throw 'Port 18861 is already in use. No process was replaced.'
    }
    $owned = Start-Process -FilePath $exe -WorkingDirectory (Join-Path $kit 'factory-digital-twin-simulation') -ArgumentList 'scripts/plant-demo/plant/bridge.mjs' -WindowStyle Hidden -PassThru -RedirectStandardOutput "$runtime\plant-bridge.log" -RedirectStandardError "$runtime\plant-bridge.err"
    @{id=$owned.Id;tick=[string]$owned.StartTime.ToFileTimeUtc()} | ConvertTo-Json | Set-Content -LiteralPath $stamp -Encoding UTF8
}
for($i=0;$i -lt 150;$i++) {
    if ($owned.HasExited) { throw "Bridge exited. See $runtime\plant-bridge.err" }
    $info=Read-PlantService
    if ($info.status -eq 'ready') { Write-Host "Plant session $($info.session), PID $($info.plantPid)";return }
    if ($info.status -and $info.status -ne 'starting') { throw "Plant bridge $($info.status). See $runtime\plant-bridge.err. Use Stop-Plant.cmd before restarting." }
    Start-Sleep -Milliseconds 600
}
throw 'Plant startup timed out. Check the license and the Plant window.'
