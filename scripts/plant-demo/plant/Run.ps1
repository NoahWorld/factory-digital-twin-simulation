# Run the existing demonstration model by default. -Build creates a new candidate,
# and publishes it only after verification and only if no working SPP exists.
[CmdletBinding()]
param([switch]$Build)
. "$PSScriptRoot\Model.ps1"
$kitRoot = Split-Path -Parent $WorkFolder
$node = 'D:\Apps\SMT-Dev\node-v24.24.0-win-x64\node.exe'
if (!(Test-Path -LiteralPath $node)) { $node = (Get-Command node.exe -ErrorAction Stop).Source }
$stamp = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,6)
$runFolder = Join-Path $WorkFolder "plant-runs\$stamp"
[void][IO.Directory]::CreateDirectory($runFolder)
$utf = New-Object Text.UTF8Encoding($false)
$candidate = if ($Build) { Join-Path $runFolder 'SMT_Demo.spp' } else { $DemoPath }
Write-Host "Run folder $runFolder"
if ($Build) {
    . "$SourceFolder\Workshop.ps1"
    $shop=Join-Path $runFolder 'native-graphics'
    New-WorkshopAssets $shop $node
    Invoke-IsolatedPlant {
        New-SmtModel
        Set-SmtWorkshop $shop
        $Plant.SaveModel($candidate)
        if ((Get-Item -LiteralPath $candidate).Length -lt 1024) { throw 'Empty SPP' }
    }
    Write-Host 'Saved the clean model and closed the builder instance.'
}
if (!(Test-Path -LiteralPath $candidate -PathType Leaf)) { throw 'Missing SMT_Demo.spp. Use -Build first.' }
$modelHash = (Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash
function Invoke-Shift([string]$CaseName) {
    $Plant.ResetSimulation($Frame)
    $values = $Preset[$CaseName]
    $batch = "$stamp-$CaseName"
    Set-ModelField 'BatchKey' $batch
    foreach ($i in 1..4) {
        $v = [int]$values[$i-1]
        Invoke-Statement "$Frame.Recipe[2,$i] := ""$v"""
        if ((Read-ModelField "Recipe[2,$i]") -ne "$v") { throw 'Recipe readback failed.' }
    }
    if ((Read-ModelField 'BatchKey') -ne $batch -or (Read-ModelField 'GoodPCB') -ne 0 -or
        (Read-ModelField '事件控制器.SimTime') -ne 0) { throw 'Batch or reset mismatch' }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $Plant.StartSimulation($Frame)
    do {
        Start-Sleep -Milliseconds 100
        if ($timer.Elapsed.TotalSeconds -gt 90) { throw "Timed out on $CaseName" }
        $running = $Plant.IsSimulationRunning()
        $t = Read-ModelField '事件控制器.SimTime'
    } while ($running -or ($t -eq 0 -and $timer.Elapsed.TotalSeconds -lt 3))
    $timer.Stop()
    $summary = [ordered]@{
        source='Plant Simulation'; version=[Diagnostics.FileVersionInfo]::GetVersionInfo($instance.Path).FileVersion; modelSha256=$modelHash
        runId=$batch; scenario=$CaseName; exportedAt=(Get-Date).ToString('o')
        settings=[ordered]@{placer=(Read-ModelField 'placer.ProcTime');aoi=(Read-ModelField 'aoi.ProcTime')
            capacity=(Read-ModelField 'buffer.Capacity');stop=((Read-ModelField 'StopSeconds') / 60)}
        simTime=$t; loaded=(Read-ModelField 'LoadedPCB'); inLine=(Read-ModelField 'InProcess')
        out=(Read-ModelField 'GoodPCB'); drainCount=(Read-ModelField 'FinishedGoods.statNumIn')
        engineWaitMs=$timer.ElapsedMilliseconds; nativeWip=[ordered]@{}
    }
    foreach ($id in $Stations) { $summary.nativeWip[$id] = Read-ModelField "$id.NumMU" }
    $last = [int](Read-ModelField 'Events.yDim')
    $csv = New-Object Text.StringBuilder
    [void]$csv.AppendLine('board_id,station,entered_s,finished_s,released_s')
    for ($first=1; $first -le $last; $first+=256) {
        Set-ModelField 'RowsText' ''
        Invoke-Statement "$Frame.ReadBlock($first,$($first+255))"
        $block = Read-ModelField 'RowsText'
        if (!$block) { throw "Empty block in $CaseName at row $first" }
        [void]$csv.Append($block.Replace(';',[Environment]::NewLine))
    }
    $csvPath = Join-Path $runFolder "plant-$CaseName.csv"
    [IO.File]::WriteAllText($csvPath,$csv.ToString(),$utf)
    $summary.csvSha256 = (Get-FileHash -LiteralPath $csvPath -Algorithm SHA256).Hash
    [IO.File]::WriteAllText((Join-Path $runFolder "plant-$CaseName.json"),($summary|ConvertTo-Json -Depth 5),$utf)
    Write-Host "$CaseName t=$t loaded=$($summary.loaded) WIP=$($summary.inLine) drain=$($summary.drainCount)"
    if ($t -ne 28800 -or $summary.out -ne $summary.drainCount -or $summary.loaded -ne $summary.inLine+$summary.out) {
        throw "Incomplete or unbalanced shift $CaseName"
    }
}
Invoke-IsolatedPlant {
    $Plant.LoadModel($candidate)
    if ([math]::Abs((Read-ModelField '事件控制器.End') - 28800.001) -gt 0.00001) { throw 'Expected eight-hour demo' }
    foreach ($caseName in $Preset.Keys) { Invoke-Shift $caseName }
}
if ((Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash -ne $modelHash) { throw 'Source model changed during run' }
$pass = $true
$log = Join-Path $runFolder 'compare.log'
foreach ($caseName in $Preset.Keys) {
    $ErrorActionPreference = 'Continue'
    $outcome = & $node "$kitRoot\tools\compare.mjs" $caseName "$runFolder\plant-$caseName.csv" 2>&1
    $ErrorActionPreference = 'Stop'
    if ($LASTEXITCODE) { $pass=$false }
    foreach ($line in $outcome) { Write-Host "$line"; [IO.File]::AppendAllText($log,"$line"+[Environment]::NewLine,$utf) }
}
if (!$pass) { throw "Events differ from baseline. See $log" }
& $node "$SourceFolder\verify.mjs" $runFolder
if ($LASTEXITCODE) { throw 'Shift validation failed' }
if ($Build -and !(Test-Path -LiteralPath $DemoPath)) {
    [IO.File]::Copy($candidate,$DemoPath,$false)
    Write-Host "Published $DemoPath"
} elseif ($Build) { Write-Host "Existing model unchanged. Verified candidate at $candidate" }
