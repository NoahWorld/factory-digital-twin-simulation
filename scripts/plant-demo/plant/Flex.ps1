. "$PSScriptRoot\Model.ps1"
$Frame = '.模型.SMTFlex'
$folder = Join-Path $WorkFolder ("SMT-Flex\" + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($folder)
$file = Join-Path $folder 'SMT-Flex.spp'
. "$PSScriptRoot\Workshop.ps1"
$ShopFolder = Join-Path $folder 'native-graphics'
$node = (Get-Command node.exe -ErrorAction Stop).Source
New-WorkshopAssets $ShopFolder $node -Flex
$plan = Get-Content "$ShopFolder\flex.json" -Raw -Encoding UTF8 | ConvertFrom-Json
Write-Host "Building $file"
$before = @(Get-Process PlantSimulation* -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
$Plant = New-Object -ComObject $ProgID
$owned = $false
try {
    $proc = Get-Process -Id $Plant.GetCurrentProcessId()
    if ($proc.Id -in $before -or $proc.Path -notmatch '^[CD]:\\Program Files\\Siemens\\Tecnomatix Plant Simulation 2606\\PlantSimulation2606\.exe$') { throw 'Unknown Plant instance' }
    $owned = $true
    $Plant.SetNoMessageBox($true)
    $Plant.QuitAfterTime(120000)
    $Plant.NewModel()
    $Plant.SetValue('.模型.模型.Name','SMTFlex')
    Set-ModelField '事件控制器.End' 3600
    Set-ModelField '事件控制器.RealTime' $true
    Invoke-Statement "$Frame.createAttr(""BuilderRef"", ""object"")"
    Invoke-Statement "$Frame.createAttr(""BuilderCode"", ""string"")"
    $counts = @('LoadedPCB','InProcess','GoodPCB','RepairVisits','HeldPCB','ScrapPCB')
    Invoke-Statement "$Frame.createAttr(""ReservedSlots"", ""integer"")"
    foreach ($key in $counts) { Invoke-Statement "$Frame.createAttr(""$key"", ""integer"")" }
    foreach ($key in 'BoardNo','RepairCount','VisitNo') { Invoke-Statement ".MU.零件.createAttr(""$key"", ""integer"")" }
    function Add-Step($name,$label,$seconds,$kind='工位') {
        $cell = $plan.cells | Where-Object id -eq $name
        Add-ModelObject ".物料流.$kind" $name ([int](20*$cell.x)) ([int](-20*$cell.y))
        Set-ModelField "$name.Label" $label
        if ($seconds) { Set-ModelField "$name.ProcTime" ([double]$seconds) }
        $ref = "$Frame.$name"
        Add-SmtGraphics $ref $cell.asset
        Invoke-Statement "$ref._3D.Position := [$($cell.x),$($cell.y),0]"
        Invoke-Statement "$ref._3D.NameLabelEnabled := false"
        if ($cell.beacon) {
            Invoke-Statement "$ref._3D.StatesPosition := [$($cell.beacon -join ',')]"
            Invoke-Statement "$ref._3D.StatesScale := [0.6,0.6,0.6]"
        }
    }
    Add-Step Boards 供板 0 源
    Set-ModelField Boards.Number 60
    Add-Step PrintPCB 印刷 10
    Add-Step SPI 锡膏检测 8
    Add-Step Placer 贴片 16
    Add-Step Oven 回流焊 18
    Add-Step AOI 光学检测 8
    Add-Step Unloader 下板 6
    Add-Step Shipping 良品 0 物料终结
    Add-Step RepairQueue 返修缓存 1 缓冲区
    Set-ModelField RepairQueue.Capacity 2
    Add-Step Repair 返修 100
    Add-Step HoldPCB 待人工处理 0 物料终结
    Add-Step Reject 报废 0 物料终结
    Invoke-Statement "$Frame._3D.ShowBasePlate := false"
    Invoke-Statement "$Frame._3D.ShowConnections := false"
    Invoke-Statement "$Frame._3D.BackgroundColor := makeRGBValue(26,44,61)"
    Add-SmtGraphics $Frame 'FlexHall' 'deco'
    Add-SmtGraphics '.MU.零件' 'PCB'
    Invoke-Statement '.MU.零件.Length := 0.448'
    Invoke-Statement '.MU.零件.Width := 0.348'
    Invoke-Statement '.MU.零件.Height := 0.04'
    $labels = @('上板输送','印刷接驳','检测接驳','贴片出板','炉后冷却','良品输送','成品输送','返修分流','返修入站','复检回送','人工分流','报废分流')
    $i = 0
    foreach ($link in $plan.links) {
        $id = $link.id
        $ref = "$Frame.$id"
        Add-ModelObject '.物料流.传送器' $id ([int](20*$link.x)) ([int](-20*$link.y))
        Set-ModelField "$id.Label" $labels[$i++]
        Set-ModelField "$id.Length" ([double]$link.length)
        Set-ModelField "$id.Width" ([double]0.48)
        Set-ModelField "$id.Speed" ([double]0.25)
        Add-SmtGraphics $ref $id
        Invoke-Statement "$ref._3D.Position := [$($link.x),$($link.y),0]"
        Invoke-Statement "$ref._3D.Rotation := [$($link.angle),0,0,1]"
        Invoke-Statement "$ref._3D.NameLabelEnabled := false"
        Invoke-Statement ".物料流.连接器.connect($Frame.$($link.from), $ref)"
        Invoke-Statement ".物料流.连接器.connect($ref, $Frame.$($link.to))"
    }
    Add-Card TitleCard ' SMT FLEX   /   返修复检线     ·     60 板基准批次 ' 60 245 0x513516 0xffffff
    Add-ModelObject '.信息流.数据表' 'Visits' 30 255
    Set-ModelField Visits.ColumnIndex $true
    $headers = @('板号','访问序号','进入工位','仿真秒','已返修')
    foreach ($i in 1..5) { Invoke-Statement "$Frame.Visits[$i,0] := ""$($headers[$i-1])""" }
    foreach ($i in 0..5) {
        $x = 22 + 83*$i
        Add-ModelObject '.用户接口.显示' "Meter$i" $x 274
        Set-ModelField "Meter$i.Path" $counts[$i]
        Add-Card "Caption$i" @('投入','在制','良品','返修次数','待人工','报废')[$i] $x 295 0x71491a 0xffffff
    }
    $methods = [ordered]@{
        Reset = "ReservedSlots := 0`nVisits.delete`n" + (($counts | ForEach-Object { "$_ := 0" }) -join "`n")
        Init = 'wait 事件控制器.End'
        RecordVisit = @"
if ? = FeedBelt
    LoadedPCB += 1
    @.BoardNo := LoadedPCB
    InProcess += 1
elseif ? = RepairQueue
    ReservedSlots -= 1
elseif ? = Repair
    @.RepairCount += 1
    RepairVisits += 1
elseif ? = Shipping
    GoodPCB += 1
    InProcess -= 1
elseif ? = HoldPCB
    HeldPCB += 1
    InProcess -= 1
elseif ? = Reject
    ScrapPCB += 1
    InProcess -= 1
end
@.VisitNo += 1
var rowNo: integer := Visits.yDim + 1
Visits[1,rowNo] := to_str(@.BoardNo)
Visits[2,rowNo] := to_str(@.VisitNo)
Visits[3,rowNo] := ?.Name
Visits[4,rowNo] := to_str(事件控制器.SimTime)
Visits[5,rowNo] := to_str(@.RepairCount)
"@
        InspectPCB = @"
-- Deterministic defects for repeatable comparisons.
var needed: integer := 0
if @.BoardNo mod 20 = 0
    needed := 3
elseif @.BoardNo mod 12 = 0
    needed := 2
elseif @.BoardNo mod 4 = 0
    needed := 1
end
if @.RepairCount >= needed
    @.move(PassBelt)
elseif @.RepairCount >= 2
    @.move(RejectBelt)
elseif RepairQueue.numMU + ReservedSlots >= RepairQueue.Capacity
    @.move(HoldBelt)
else
    ReservedSlots += 1
    @.move(ReworkBelt)
end
"@
    }
    $i = 0
    foreach ($key in $methods.Keys) {
        Add-ModelObject '.信息流.node(1)' $key (30+115*$i) 335
        $i++
        Set-ModelField BuilderCode ($methods[$key].Replace([string][char]13,''))
        Invoke-Statement "$Frame.BuilderRef.Program := $Frame.BuilderCode"
        Invoke-Statement "$Frame.BuilderCode := to_str($Frame.BuilderRef.hasSyntaxError)"
        if ((Read-ModelField BuilderCode) -ne 'false') { throw "Syntax error in $key" }
    }
    foreach ($key in 'PrintPCB','SPI','Placer','Oven','AOI','Unloader','Shipping','RepairQueue','Repair','HoldPCB','Reject' + @($plan.links.id)) {
        Invoke-Statement "$Frame.$key.EntranceCtrl := str_to_obj(""$Frame.RecordVisit"")"
    }
    Invoke-Statement "$Frame.AOI.ExitCtrl := str_to_obj(""$Frame.InspectPCB"")"
    Set-ModelField AOI.ExitCtrlOnce $true
    Set-ModelField BuilderCode ''
    Invoke-Statement "$Frame.BuilderRef := void"
    Invoke-Statement "$Frame.TitleCard._3D.VisibleGraphicGroups := []"
    foreach ($id in @('事件控制器','Visits') + @($methods.Keys)) { Hide-TechnicalObject $id }
    foreach ($i in 0..5) {
        $x = 11.4 + 1.82*$i
        Invoke-Statement "$Frame.Meter$i._3D.Position := [$x,-11.02,0.035]"
        Invoke-Statement "$Frame.Caption$i._3D.Position := [$x,-11.37,0.035]"
        foreach ($id in "Meter$i","Caption$i") {
            Invoke-Statement "$Frame.$id._3D.Scale := [0.71,0.71,0.71]"
        }
    }
    $Plant.SaveModel($file)
    $Plant.CloseModel()
    $Plant.LoadModel($file)
    Set-ModelField '事件控制器.RealTime' $false
    foreach ($link in $plan.links) {
        $id = $link.id
        $pt = Read-ModelField "$id._3D.getMUAnimationPosition(1)"
        if ([math]::Abs($pt[0]-$link.length) -gt 0.001 -or [math]::Abs($pt[2]-1) -gt 0.001) { throw "Invalid path for $id $pt" }
    }
    foreach ($case in @(@(2,100),@(6,48),@(2,100))) {
        $Plant.ResetSimulation($Frame)
        Set-ModelField RepairQueue.Capacity $case[0]
        Set-ModelField Repair.ProcTime ([double]$case[1])
        $Plant.StartSimulation($Frame)
        $timer = [Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 200
            if ($timer.Elapsed.TotalSeconds -gt 15) { throw 'Timeout' }
        } while ($Plant.IsSimulationRunning())
        if ($Plant.HasSimulationError() -or (Read-ModelField 事件控制器.SimTime) -ne 3600) { throw "Incomplete shift" }
        $result = @($counts | ForEach-Object { Read-ModelField $_ })
        if ((Read-ModelField ReservedSlots) -ne 0) { throw 'Unreleased queue reservation' }
        $expected = if ($case[0] -eq 2) { '60 0 56 18 2 2' } else { '60 0 57 22 0 3' }
        if ("$result" -ne $expected) { throw "Unexpected shift result: $result" }
        Write-Host "$case : $result" (Read-ModelField Visits.yDim)
        if ($result[0] -ne 60 -or $result[1] -ne 0 -or $result[2]+$result[4]+$result[5] -ne 60 -or $result[3] -lt 1) { throw 'Invalid flow' }
    }
    Write-Host $file
} finally {
    if ($owned) { $Plant.Quit() }
}
