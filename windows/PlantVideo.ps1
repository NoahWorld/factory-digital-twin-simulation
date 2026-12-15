param(
    [ValidateSet('Start','Stop','Status')][string]$Action='Status',
    [ValidatePattern('^[A-F0-9]{12}$')][string]$ExpectedSession,
    [int]$ExpectedPlantPid=0
)
. "$PSScriptRoot\Environment.ps1"
$onDemand = $PSBoundParameters.ContainsKey('ExpectedSession') -or $PSBoundParameters.ContainsKey('ExpectedPlantPid')
if ($onDemand -and ($Action -ne 'Start' -or $ExpectedSession -cnotmatch '^[A-F0-9]{12}$' -or $ExpectedPlantPid -lt 1)) {
    throw 'SMT_SESSION_CHANGED'
}
$python = Join-Path $apps 'Python313\python.exe'
$stamp = Join-Path $runtime 'plant-video.json'
function Read-OwnedProcess($meta,$expected) {
    $entry=Get-Content -LiteralPath $meta -Raw | ConvertFrom-Json
    $process=Get-Process -Id $entry.id -ErrorAction SilentlyContinue
    if ($process -and $process.Path -eq $expected -and [string]$process.StartTime.ToFileTimeUtc() -eq $entry.tick) {
        return $process
    }
}
function Read-VideoState {
    if (Test-Path -LiteralPath $state) {
        $info = Get-Content -LiteralPath $state -Raw | ConvertFrom-Json
        if ($info.publisher -eq $owner.Id -and $info.session -eq $session -and $info.id -cmatch '^[a-f0-9]{16}$') {return $info}
    }
}
function Invoke-PlantVideo {
    $owner=$null
    if (Test-Path -LiteralPath $stamp) {
        $owner=Read-OwnedProcess $stamp $python
        $session=(Get-Content -LiteralPath $stamp -Raw | ConvertFrom-Json).session
        if ($session -cnotmatch '^[A-F0-9]{12}$') {throw 'Invalid publisher metadata.'}
        $folder=Join-Path $PSScriptRoot "plant-live\$session"
        $state=Join-Path $folder 'video.json'
    }
    if ($Action -eq 'Status') {
        if ($owner) {Read-VideoState | Format-List} else {Write-Host 'No active Plant video.'}
        return
    }
    if ($Action -eq 'Stop') {
        if (!$owner) {Write-Host 'No active Plant video.';return}
        $info=Read-VideoState
        if (!$info) {throw 'Could not verify the video publisher.'}
        [IO.File]::WriteAllText((Join-Path $folder "video-$($info.id).stop"),'stop')
        if (!$owner.WaitForExit(12000)) {throw 'Still waiting for the OBS output to stop.'}
        Write-Host 'Window capture stopped. Plant and MediaMTX remain available.'
        return
    }
    if ($owner) {
        $info=Read-VideoState
        if ($info.state -ne 'streaming') { throw 'Check the existing video process before restarting.' }
        if ($onDemand -and ($info.session -cne $ExpectedSession -or $info.pid -ne $ExpectedPlantPid)) {throw 'SMT_SESSION_CHANGED'}
        if (!$onDemand -and $info.onDemand) {
            [IO.File]::WriteAllText((Join-Path $folder "video-$($info.id).keep"),'keep')
        }
        Write-Host "Window capture active for $($info.session)"
        return
    }
    # A tab may only attach to a live, already-owned instance. Never create a
    # Plant session or open another browser from the web request.
    if (!$onDemand) { & "$PSScriptRoot\Plant.ps1" Start }
    $bridge=Read-OwnedProcess "$runtime\plant-bridge.json" "$node\node.exe"
    $socket=@(Get-NetTCPConnection -State Listen -LocalPort 18861)
    if (!$bridge -or $socket.Count -ne 1 -or $socket[0].LocalAddress -ne '127.0.0.1' -or $socket[0].OwningProcess -ne $bridge.Id) {throw 'Wrong bridge.'}
    $headers=@{'Origin'='http://127.0.0.1:5173';'X-SMT-Client'='plant-demo-v1'}
    $sample=Invoke-RestMethod 'http://127.0.0.1:18861/v1/snapshot' -Method Post -TimeoutSec 5 -Headers $headers -ContentType 'application/json' -Body '{"runId":"","after":0}'
    $session=$sample.session
    if ($onDemand -and ($session -cne $ExpectedSession -or $sample.pid -ne $ExpectedPlantPid)) {throw 'SMT_SESSION_CHANGED'}
    if ($session -cnotmatch '^[A-F0-9]{12}$') { throw 'Invalid bridge metadata.' }
    $folder=Join-Path $PSScriptRoot "plant-live\$session"
    $state=Join-Path $folder 'video.json'
    $proc=Get-Process -Id $sample.pid
    if ($proc.Path -ne 'C:\Program Files\Siemens\Tecnomatix Plant Simulation 2606\PlantSimulation2606.exe' -or
        $proc.MainWindowHandle -eq 0 -or $proc.MainWindowTitle -notmatch '^SMT_Demo\.spp\*?\s+- Plant Simulation 2606\b') {
        throw 'No matching Plant demo window.'
    }
    if ((Get-Item -LiteralPath "$apps\OBS-Studio\bin\64bit\obs.dll").VersionInfo.FileVersion -ne '33.0.3') {throw 'Check the installed OBS SDK version.'}
    if (Get-NetTCPConnection -LocalPort 18862 -State Listen -ErrorAction SilentlyContinue) {throw 'Port 18862 already in use.'}
    & "$PSScriptRoot\SMT.ps1" Video
    $media=Read-OwnedProcess "$runtime\mediamtx.json" "$apps\MediaMTX\mediamtx.exe"
    $socket=@(Get-NetTCPConnection -State Listen -LocalPort 8889)
    if (!$media -or $socket.Count -ne 1 -or $socket[0].LocalAddress -ne '127.0.0.1' -or $socket[0].OwningProcess -ne $media.Id) {throw 'Wrong video service.'}
    $params=@('-E','-s','-B','-u','-X','utf8','scripts/plant-demo/plant/video.py',$session,$proc.MainWindowHandle.ToInt64())
    if ($onDemand) { $params+='--on-demand' }
    $owner=Start-Process -FilePath $python -ArgumentList $params -WorkingDirectory (Join-Path $kit 'factory-digital-twin-simulation') -WindowStyle Hidden -PassThru -RedirectStandardOutput "$folder\video.log" -RedirectStandardError "$folder\video.err"
    @{id=$owner.Id; tick=[string]$owner.StartTime.ToFileTimeUtc(); session=$session} | ConvertTo-Json | Set-Content -LiteralPath $stamp -Encoding UTF8
    for ($n=0;$n -lt 125;$n++) {
        if ($owner.HasExited) {
            if ((Read-VideoState).state -eq 'RESTORE_PLANT_WINDOW') {throw 'SMT_VIDEO_MINIMIZED'}
            throw "OBS startup failed. Check $folder\video.err and video.log"
        }
        $info=Read-VideoState
        if ($info.state -eq 'streaming') {
            Write-Host "OBS video only. Plant PID $($sample.pid), session $session on loopback."
            return
        }
        Start-Sleep -Milliseconds 250
    }
    throw 'OBS publisher timed out. Check Plant and the MediaMTX log.'
}

# Serialize CLI starts/stops and concurrent tabs, including a Vite restart.
$lock = [Threading.Mutex]::new($false,'Local\SMT-Plant-Video-18862')
$held = $false
try {
    try { $held=$lock.WaitOne(35000) } catch [Threading.AbandonedMutexException] { $held=$true }
    if (!$held) { throw 'Another window capture operation is in progress.' }
    Invoke-PlantVideo
} finally {
    if ($held) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
