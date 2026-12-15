# Native COM worker. The parent supplies one operation at a time on stdin, never SimTalk.
param([Parameter(Mandatory)][ValidatePattern('^[A-F0-9]{12}$')][string]$Session,[switch]$Rehearsal)
. "$PSScriptRoot\Model.ps1"
[Console]::InputEncoding = New-Object Text.UTF8Encoding($false)
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$WithAGV = (Split-Path -Parent $DemoPath) -eq $WorkshopFolder
$ModelDigest = if ($WithAGV) {
    '7F3719DF9FFD112B069E6BCFEB815E8861238B31A366EBD82361EC140B10EEE0'
} else { 'DD576BB987F229D11094EC0C34F8E451FC7991481B73C3BB5A1EB3DC6776161F' }
$Folder = Join-Path $WorkFolder "plant-live\$Session"
$CopyPath = Join-Path $Folder 'SMT_Demo.spp'
$pulse = @{next=0; value=0; batch=''}

function Confirm-Target {
    if ($Plant.GetCurrentProcessId() -ne $processId -or $Plant.GetValue('ModelFile') -ne $CopyPath) {
        throw 'MODEL_CHANGED'
    }
    if ((Read-ModelField 'BatchKey') -cne $batch) { throw 'BATCH_CHANGED' }
}
function Write-Recipe($values) {
    $lows = @(12,14,1,0)
    $highs = @(45,40,8,30)
    if ($values.Count -ne 4) { throw 'RECIPE' }
    for ($i=0; $i -lt 4; $i++) {
        $v = [int]$values[$i]
        if ($values[$i] -ne $v -or $v -lt $lows[$i] -or $v -gt $highs[$i]) { throw 'RECIPE' }
        Invoke-Statement "$Frame.Recipe[2,$($i+1)] := ""$v"""
        if ((Read-ModelField "Recipe[2,$($i+1)]") -cne [string]$v) { throw 'RECIPE' }
    }
}
function Suspend-Shift {
    if ($Plant.IsSimulationRunning()) { $Plant.StopSimulation() }
    for ($k=0; $k -lt 40 -and $Plant.IsSimulationRunning(); $k++) { Start-Sleep -Milliseconds 30 }
    if ($Plant.IsSimulationRunning()) { throw 'PAUSE' }
}
function Show-ReadyBatch {
    Set-ModelField 'StatusCard.Text' "批次  $batch   |   待启动   ·   请在网页中操作"
}
function Start-Shift([bool]$Fast, [int]$Until = 28800) {
    Set-ModelField '事件控制器.RealTime' (!$Fast)
    if ($Fast -and $Until -lt 28800) { Invoke-Statement "$Frame.LiveSeek($Until)" }
    $Plant.StartSimulation($Frame)
    for ($k=0; $k -lt 250; $k++) {
        if ($Plant.HasSimulationError()) { throw 'SIMULATION' }
        $active = $Plant.IsSimulationRunning()
        if (($active -and !$Fast) -or (!$active -and (Read-ModelField '事件控制器.SimTime') -ge $Until)) { break }
        Start-Sleep -Milliseconds 40
    }
    if ($Fast -and ($Plant.IsSimulationRunning() -or (Read-ModelField '事件控制器.SimTime') -ne $Until)) { throw 'UNCONFIRMED' }
    foreach ($key in @('placer.ProcTime','aoi.ProcTime','buffer.Capacity','StopSeconds')) {
        $actual = Read-ModelField $key
        $want = switch ($key) {
            'placer.ProcTime' { $settings[0] }
            'aoi.ProcTime' { $settings[1] }
            'buffer.Capacity' { $settings[2] }
            'StopSeconds' { 60 * $settings[3] }
        }
        if ($want -ne $actual) { throw 'RECIPE' }
    }
}
function Read-Sample {
    Confirm-Target
    if ($Plant.HasSimulationError()) { throw 'SIMULATION' }
    # All mutable rows and counters are read within the same SimTalk event.
    # In the isolated rehearsal only, change the native title color in the very
    # same COM call as the clock sample. Start and end bracket the actual write.
    $mark = $false
    if ($Rehearsal) {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $measure = [IO.File]::Exists((Join-Path $Folder "measure-$batch.request")) -and $Plant.IsSimulationRunning()
        if ($measure -and $now -ge $pulse.next) {
            $mark = $true
            $pulse.value = 1 - $pulse.value
            $pulse.batch = $batch
            $color = if ($pulse.value) { 0xff00ff } else { 0x00ff00 }
            $pulse.next = $now + 820
        } elseif (!$measure -and $pulse.batch) {
            Set-ModelField 'TitleCard.BackgroundColor' 0x513516
            $pulse.batch = ''
        }
    }
    if ($mark) {
        $before = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        Invoke-Statement "$Frame.LiveCapture`n$Frame.TitleCard.BackgroundColor := $color"
        $after = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    } else { Invoke-Statement "$Frame.LiveCapture" }
    $fields = (Read-ModelField 'BuilderCode').Split('|')
    $pending = Read-ModelField 'RowsText'
    if ($fields.Length -ne (19+4*[int]$Rehearsal.IsPresent) -or $fields[0] -cne $batch) { throw 'BATCH_CHANGED' }
    if ($Rehearsal -and $op.action -eq 'seek' -and ($fields[1..4] -join ',') -ne ($fields[19..22] -join ',')) {
        throw 'DISPLAY'
    }
    if ($mark) {
        $row = "$batch,$($pulse.value),$($fields[1]),$before,$after`n"
        [IO.File]::AppendAllText((Join-Path $Folder 'markers.csv'),$row,[Text.Encoding]::ASCII)
        $meters = "$batch,$($fields[1..4] -join ','),$($fields[19..22] -join ',')`n"
        [IO.File]::AppendAllText((Join-Path $Folder 'meters.csv'),$meters,[Text.Encoding]::ASCII)
    }
    if (($fields[15..18] -join ',') -cne ($settings -join ',')) { throw 'RECIPE' }
    $outCount = [int]$fields[4]
    if ($outCount -lt $sent -or $outCount -gt 2000 -or $outCount -ne [int]$fields[5]) { throw 'COUNTERS' }
    $csv = New-Object Text.StringBuilder
    for ($row=1+8*$sent; $row -le $outCount*8; $row+=256) {
        $end = [math]::Min($row + 255, $outCount * 8)
        Invoke-Statement "$Frame.ReadBlock($row,$end)"
        [void]$csv.Append((Read-ModelField 'RowsText'))
    }
    [void]$csv.Append($pending)
    $counts = @{}
    foreach($i in 0..7) { $counts[$Stations[$i]] = [int]$fields[$i+7] }
    $rate = Read-ModelField '事件控制器.RealTimeScale'
    if ($rate -ne $speed) { throw 'SPEED_CHANGED' }
    return @{
        runId=$batch; pid=$processId; simTime=([int]$fields[1] / 1000.0); loaded=[int]$fields[2]
        inLine=[int]$fields[3]; out=$outCount; nativeWip=$counts; aoiPaused=($fields[6] -eq 'true')
        speed=$rate; running=[bool]$Plant.IsSimulationRunning(); base=$sent; changes=$csv.ToString()
        settings=@{placer=[int]$fields[15];aoi=[int]$fields[16];capacity=[int]$fields[17];stop=[int]$fields[18]}
    }
}
function Add-LiveMethod($Name, $X) {
    Add-ModelObject '.信息流.node(1)' $Name $X 425
    Invoke-Statement "$Frame.BuilderRef._3D.NameLabelEnabled := false"
    Invoke-Statement "$Frame.BuilderRef._3D.VisibleGraphicGroups := []"
    $file = if ($Name -eq 'LiveCapture') { 'Capture.simtalk' } else { 'LiveSeek.simtalk' }
    $program = Get-Content -LiteralPath "$PSScriptRoot\$file" -Raw -Encoding UTF8
    if ($Rehearsal -and $Name -eq 'LiveCapture') {
        $program += "`n" + (Get-Content -LiteralPath "$PSScriptRoot\Meters.simtalk" -Raw -Encoding UTF8)
    }
    Set-ModelField 'BuilderCode' ($program.Replace([string][char]13,''))
    Invoke-Statement "$Frame.BuilderRef.Program := $Frame.BuilderCode"
    Invoke-Statement "$Frame.BuilderCode := to_str($Frame.BuilderRef.hasSyntaxError)"
    if ((Read-ModelField 'BuilderCode') -ne 'false') { throw 'LIVE_METHOD' }
}
function Send-Line($item) { [Console]::WriteLine(($item | ConvertTo-Json -Depth 6 -Compress)) }

$created = $false
try {
    [void][IO.Directory]::CreateDirectory($Folder)
    [IO.File]::Copy($DemoPath,$CopyPath,$false)
    $created = $true
    if ((Get-FileHash -LiteralPath $CopyPath -Algorithm SHA256).Hash -ne $ModelDigest) { throw 'MODEL_HASH' }
    Invoke-IsolatedPlant -GuardPath $CopyPath -Task {
        $Plant.LoadModel($CopyPath)
        $batch = $Session
        $settings = @(30,24,5,0)
        $sent = 0
        $speed = 3
        Set-ModelField 'BatchKey' $batch
        Confirm-Target
        # Native displays default to 60 simulated seconds. Watch integer changes
        # and sample the clock to the second, without touching the saved SPP.
        foreach ($meter in @('Meter0','Meter1','Meter2')) {
            Set-ModelField "$meter.Sampler" $false
            if (Read-ModelField "$meter.Sampler") {throw 'DISPLAY'}
        }
        Set-ModelField 'Elapsed.SmpPeriod' ([double]1)
        if ((Read-ModelField 'Elapsed.SmpPeriod') -ne 1) {throw 'DISPLAY'}
        Add-LiveMethod 'LiveCapture' 24
        Add-LiveMethod 'LiveSeek' 132
        $Plant.ResetSimulation($Frame)
        Write-Recipe $settings
        Show-ReadyBatch
        Set-ModelField '事件控制器.RealTimeScale' ([double]$speed)
        $Plant.SetVisible($true)
        $sample = Read-Sample
        $sample.modelSha256 = $ModelDigest
        $sample.version = [Diagnostics.FileVersionInfo]::GetVersionInfo($instance.Path).FileVersion
        Send-Line $sample
        while ($null -ne ($line = [Console]::ReadLine())) {
            $op = $line | ConvertFrom-Json
            if ($op.action -eq 'shutdown') { break }
            Confirm-Target
            if ($op.runId -cne $batch) { throw 'BATCH_CHANGED' }
            $restart = $op.action -in 'apply','reset'
            $nextId = $op.nextId
            if ($op.action -eq 'seek') {
                if ($op.target -isnot [int] -or $op.target -lt 0 -or $op.target -gt 28800) { throw 'BAD_TARGET' }
                Suspend-Shift
                $at = Read-ModelField '事件控制器.SimTime'
                $restart = $op.restart -or $at -gt $op.target
                $nextId = $op.restartId
            }
            if ($restart) {
                if ($nextId -cnotmatch '^[A-F0-9]{12}$') { throw 'BATCH' }
                if ($op.action -ne 'seek') { Suspend-Shift }
                $Plant.ResetSimulation($Frame)
                $sent = 0
                $batch = $nextId
                if ($op.action -eq 'apply') { $settings = @($op.recipe) }
                Write-Recipe $settings
                Set-ModelField 'BatchKey' $batch
                Set-ModelField '事件控制器.RealTimeScale' ([double]$speed)
                if ((Read-ModelField '事件控制器.SimTime') -ne 0 -or (Read-ModelField 'Events.yDim') -ne 0) { throw 'RESET' }
            }
            switch ($op.action) {
                'sample' {}
                'speed' {
                    if ($op.speed -notin 1,3,10,30,120,600) { throw 'SPEED' }
                    $speed = [int]$op.speed
                    Set-ModelField '事件控制器.RealTimeScale' ([double]$speed)
                }
                'reset' { Show-ReadyBatch }
                'seek' {
                    if ($op.target -eq 0) { Show-ReadyBatch }
                    elseif ($restart -or $at -lt $op.target) { Start-Shift $true $op.target }
                }
                {$_ -in 'start','resume','apply'} { Start-Shift $false }
                {$_ -in 'pause','stop'} { Suspend-Shift }
                'finish' { Suspend-Shift; Start-Shift $true }
                default { throw 'OPERATION' }
            }
            # A stop can land between the periodic motion ticks. Resolve the
            # vehicle at exactly the same time as the paused board snapshot.
            if ($WithAGV -and $op.action -in 'pause','stop','seek') {
                Invoke-Statement "$Frame.PositionAGV"
            }
            $sample = Read-Sample
            $sent = $sample.out
            Send-Line $sample
        }
    }
} catch {
    $code = $_.Exception.Message
    if ($code -cnotmatch '^[A-Z_]{3,32}$') { $code = 'PLANT_ERROR' }
    [Console]::Error.WriteLine("Plant worker $code at $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.GetBaseException().Message)")
    Send-Line @{error=$code}
    exit 1
} finally {
    # Keep the original in work. Remove only the unmodified private copy we created.
    if ($created -and (Test-Path -LiteralPath $CopyPath) -and (Get-FileHash -LiteralPath $CopyPath).Hash -eq $ModelDigest) {
        Remove-Item -LiteralPath $CopyPath -ErrorAction SilentlyContinue
    }
}
