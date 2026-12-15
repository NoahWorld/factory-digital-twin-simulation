# Plant Simulation 2606, Chinese class library. Functions only operate on a fresh COM server.
$ErrorActionPreference = 'Stop'
$Frame = '.模型.SMT'
$ClockPath = "$Frame.事件控制器"
$SourceFolder = $PSScriptRoot
$WorkFolder = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..\work'))
$WorkshopFolder = Join-Path $WorkFolder 'SMT-Workshop'
$DemoPath = Join-Path $WorkshopFolder 'SMT_Demo.spp'
if (!(Test-Path -LiteralPath $DemoPath)) { $DemoPath = Join-Path $WorkFolder 'SMT_Demo.spp' }
$Stations = @('loader','printer','spi','placer','buffer','reflow','aoi','unloader')
$Preset = [ordered]@{'baseline'=@(30,24,5,0);'placer-fast'=@(15,24,5,0);'joint-fast'=@(15,20,5,0);'aoi-stop'=@(30,24,5,10)}
$ProgID = 'Tecnomatix.PlantSimulation.RemoteControl.26.6'
function Invoke-IsolatedPlant([scriptblock]$Task,[string]$GuardPath = '') {
    $before = @(Get-Process -Name 'PlantSimulation*' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
    $start = Get-Date
    $owned = $false
    $Plant = $null
    try {
        $Plant = [Activator]::CreateInstance([type]::GetTypeFromProgID($ProgID,$true))
        $processId = [int]$Plant.GetCurrentProcessId()
        $instance = Get-Process -Id $processId
        if ($processId -in $before -or $instance.StartTime -lt $start.AddSeconds(-1) -or
            $instance.Path -ne 'C:\Program Files\Siemens\Tecnomatix Plant Simulation 2606\PlantSimulation2606.exe') {
            throw 'Could not confirm ownership of the Plant instance.'
        }
        $owned = $true
        $Plant.SetNoMessageBox($true)
        if (!$GuardPath) { $Plant.QuitAfterTime(180000) }
        & $Task
    } finally {
        # A visible instance may have been switched to another file manually.
        if ($owned -and $GuardPath) {
            try {
                $current = $Plant.GetValue('ModelFile')
                if ($current -and $current -ne $GuardPath) { $owned = $false }
            } catch { $owned = $false }
        }
        if ($owned) {
            try { if ($Plant.IsSimulationRunning()) { $Plant.StopSimulation() } } catch {}
            try { $Plant.CloseModel() } catch {}
            try { $Plant.Quit() } catch {}
        }
        if ($Plant) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($Plant) }
    }
}
function Invoke-Statement([string]$Line) {
    try { [void]$Plant.ExecuteSimTalk($Line) }
    catch { throw "SimTalk [$Line] $($_.Exception.GetBaseException().Message)" }
}
function Set-ModelField([string]$Key, $Value) {
    try { $Plant.SetValue("$Frame.$Key",$Value) }
    catch { throw "Write $Key failed. $($_.Exception.GetBaseException().Message)" }
}
function Read-ModelField([string]$Key) { $Plant.GetValue("$Frame.$Key") }
function Add-ModelObject([string]$Class,[string]$Name,[int]$X,[int]$Y) {
    # Native layout grid, 20 pixels to one metre.
    Invoke-Statement "$Frame.BuilderRef := $Class.createObject($Frame, $X, $Y)"
    Invoke-Statement "$Frame.BuilderRef.Name := ""$Name"""
}
function Add-Card($Name,$Text,$X,$Y,$Bg,$Ink) {
    Add-ModelObject '.用户接口.注释' $Name $X $Y
    Set-ModelField "$Name.Text" $Text
    Set-ModelField "$Name.BackgroundColor" $Bg
    Set-ModelField "$Name.Color" $Ink
}
function New-SmtModel {
    $Plant.NewModel()
    $Plant.SetValue('.模型.模型.Name','SMT')
    foreach ($field in @('LoadedPCB','GoodPCB','InProcess','AOICycle','OvenGate','NextAOI','StopSeconds','AGVDeparture')) {
        Invoke-Statement "$Frame.createAttr(""$field"", ""integer"")"
    }
    foreach ($field in @('BatchKey','RowsText','BuilderCode')) { Invoke-Statement "$Frame.createAttr(""$field"", ""string"")" }
    Invoke-Statement "$Frame.createAttr(""BuilderRef"", ""object"")"
    Invoke-Statement '.MU.零件.createAttr("BoardNo", "integer")'
    Set-ModelField 'BatchKey' 'SMT-01'
    # The native end event preempts transfers at the same time. Init stops at 28800
    # after their dispatch. This slightly later end is only a fallback.
    Set-ModelField '事件控制器.End' 28800.001
    Set-ModelField '事件控制器.RealTime' $false
    Invoke-Statement "$ClockPath._3D.Position := [1.2,-6.95,0]"
    Invoke-Statement "$ClockPath._3D.Scale := [0.8,0.8,0.8]"
    $ids = @('Infeed') + $Stations + @('FinishedGoods')
    $labels = @('供板','01  上板','02  锡膏印刷','03  SPI 检测','04  高速贴片','05  FIFO 缓存','06  回流焊','07  AOI 检测','08  下板','成品')
    $classes = @('源','工位','工位','工位','工位','缓冲区','并行工位','工位','工位','物料终结')
    $seconds = @(0,8,15,12,30,4,90,24,8,0)
    foreach ($i in 0..9) {
        $id = $ids[$i]
        $x = 12 + $i * 32
        Add-ModelObject ".物料流.$($classes[$i])" $id $x 63
        Invoke-Statement "$Frame.$id._3D.Scale := [0.67,0.67,0.67]"
        Set-ModelField "$id.Label" $labels[$i]
        if ($i -in 1..8) {
            Set-ModelField "$id.ProcTime" ([double]$seconds[$i])
            Invoke-Statement "$Frame.$id.createAttr(""StationNo"", ""integer"")"
            Set-ModelField "$id.StationNo" $i
        }
        if ($i -gt 0) { Invoke-Statement ".物料流.连接器.connect($Frame.$($ids[$i-1]), $Frame.$id)" }
    }
    Set-ModelField 'buffer.Capacity' 5
    Set-ModelField 'reflow.XDim' 1
    Set-ModelField 'reflow.YDim' 5
    Set-ModelField 'reflow.StartProcessingWhenFull' $false
    $shortLabels = @(' 01 上板 ',' 02 印刷 ',' 03 SPI ',' 04 贴片 ',' 05 缓存 ',' 06 回流 ',' 07 AOI ',' 08 下板 ')
    foreach ($i in 1..8) {
        $ink = if ($i -in 4,7) { 0x5264da } elseif ($i -in 5,6) { 0x777311 } else { 0x71491a }
        Add-Card "Label$i" $shortLabels[$i-1] (29+32*($i-1)) 91 $ink 0xffffff
        Invoke-Statement "$Frame.Label$i._3D.Scale := [0.72,0.72,0.72]"
    }
    Add-ModelObject '.信息流.数据表' 'Recipe' 18 186
    Add-ModelObject '.信息流.数据表' 'Events' 78 186
    Add-ModelObject '.信息流.数据表' 'AGV' 180 246
    Set-ModelField 'Recipe.Label' '参数'
    Set-ModelField 'Events.Label' '事件'
    Set-ModelField 'Recipe.ColumnIndex' $true
    Set-ModelField 'Events.ColumnIndex' $true
    Invoke-Statement "$Frame.Recipe[1,0] := ""工艺参数"""
    Invoke-Statement "$Frame.Recipe[2,0] := ""设定值"""
    $headers = @('board_id','station','entered_s','finished_s','released_s')
    foreach ($n in 1..5) { Invoke-Statement "$Frame.Events[$n,0] := ""$($headers[$n-1])""" }
    $names = @('贴片 s [12~45]','AOI s [14~40]','缓存 PCB [1~8]','停检 min [0~30]')
    foreach ($n in 1..4) {
        Invoke-Statement "$Frame.Recipe[1,$n] := ""$($names[$n-1])"""
        Invoke-Statement "$Frame.Recipe[2,$n] := ""$($Preset['baseline'][$n-1])"""
    }
    Add-Card 'TitleCard' '  SMT    /    01      表面贴装线     ·     8 h  ' 55 120 0x513516 0xffffff
    Add-Card 'StatusCard' '双击 Recipe 修改参数，复位后启动  |  8 h   ·   28 800 s' 55 146 0x71491a 0xffffff
    Add-Card 'FlowCard' 'AOI   ·   待机' 242 120 0x777311 0xffffff
    Invoke-Statement "$Frame.StatusCard._3D.Scale := [0.76,0.76,0.76]"
    $counter = @('LoadedPCB','InProcess','GoodPCB')
    foreach ($k in 0..2) {
        $id = 'Meter' + $k
        Add-ModelObject '.用户接口.显示' $id (142 + 64*$k) 186
        $caption = @('  累计上板  ','  在线在制  ','  完成下板  ')[$k]
        Add-Card "Caption$k" $caption (132+64*$k) 203 0x513516 0xffffff
        Invoke-Statement "$Frame.Caption$k._3D.Scale := [0.78,0.78,0.78]"
        Set-ModelField "$id.Path" $counter[$k]
    }
    Add-ModelObject '.用户接口.显示' 'Elapsed' 7 160
    Set-ModelField 'Elapsed.Path' '事件控制器.SimTime'
    $methodNames = @('Reset','Init','PauseAOI','EnterPCB','BufferReady','ReserveOven','FinishPCB','CountPCB','ReadBlock','PositionAGV','DriveAGV')
    $i = 0
    foreach ($method in $methodNames) {
        Add-ModelObject '.信息流.node(1)' $method (24+108*($i%3)) (313+35*[math]::Floor($i/3))
        $i++
    }
    foreach ($method in $methodNames) {
        $body = Get-Content -LiteralPath (Join-Path $SourceFolder "$method.simtalk") -Encoding UTF8 -Raw
        Set-ModelField 'BuilderCode' ($body.Replace([string][char]13,''))
        Invoke-Statement "$Frame.BuilderRef := str_to_obj(""$Frame.$method"")"
        Invoke-Statement "$Frame.BuilderRef.Program := $Frame.BuilderCode"
        Invoke-Statement "$Frame.BuilderCode := to_str($Frame.BuilderRef.hasSyntaxError)"
        if ((Read-ModelField 'BuilderCode') -ne 'false') { throw "Syntax error in $method" }
    }
    foreach ($id in $Stations) {
        $exitName = if ($id -eq 'buffer') {'ReserveOven'} else {'FinishPCB'}
        Invoke-Statement "$Frame.$id.EntranceCtrl := str_to_obj(""$Frame.EnterPCB"")"
        Invoke-Statement "$Frame.$id.ExitCtrl := str_to_obj(""$Frame.$exitName"")"
        Set-ModelField "$id.ExitCtrlOnce" $true
    }
    Invoke-Statement "$Frame.FinishedGoods.EntranceCtrl := str_to_obj(""$Frame.CountPCB"")"
    Set-ModelField 'BuilderCode' ''
    Invoke-Statement "$Frame.BuilderRef := void"
}
