# Native Plant graphics. Geometry is embedded when the verified SPP is saved.
function New-WorkshopAssets([string]$Folder,[string]$NodeExe,[switch]$Flex,[switch]$Bottling) {
    [void][IO.Directory]::CreateDirectory($Folder)
    Add-Type -AssemblyName System.Drawing
    $font=New-Object System.Drawing.FontFamily('Microsoft YaHei UI')
    $labels=[ordered]@{
        brand='SMT   /   01'; hall='表面贴装车间'; left='原料暂存'; right='成品暂存';
        loader='01   上板'; printer='02   锡膏印刷'; spi='03   SPI'; placer='04   高速贴片'; buffer='05  缓存';
        reflow='06    回 流 焊'; aoi='07  AOI'; unloader='08  下板'; clock='仿真时间';
        inlet='累计上板'; work='在线在制'; output='完成下板'; recipe='工艺参数'; events='事件记录';
        esd='ESD'; entry='01'; exit='02'
    }
    if ($Flex) {
        $labels.brand='SMT   /   FLEX'
        $labels.hall='表面贴装与返修复检'
        $labels.buffer='09  返修缓存'
        $labels.reflow='05  回流焊'
        $labels.aoi='06  AOI'
        $labels.unloader='07  下板'
        $labels['repair']='10  返修工位'
        $labels['pass']='08  良品'
        $labels['hold']='待人工处理'
        $labels['reject']='报废隔离'
        $labels['loop']='返修复检区'
    }
    if ($Bottling) {
        $labels=[ordered]@{
            juice='FRESH   /   01'; hall='果汁灌装车间'; EmptyBottles='01   空瓶供料'; Rinse='02   冲洗';
            QueueFIFO='03   积瓶'; Filler='04   灌装'; Capper='05   旋盖'; Labeler='06   贴标';
            Coder='07   喷码'; Dispatch='08   出货'; batch='批次追踪'; mark='FRESH'; code='LOT   0626';
            feed='投 入'; wip='在 制'; done='出 货'
        }
    }
    $letters=[ordered]@{}
    foreach ($n in $labels.Keys) {
        $path=New-Object Drawing.Drawing2D.GraphicsPath
        try {
            $path.AddString($labels[$n],$font,1,100,[Drawing.PointF]::Empty,[Drawing.StringFormat]::GenericTypographic)
            $path.Flatten($null,.42)
            $types=$path.PathTypes
            $points=$path.PathPoints
            $lines=New-Object System.Collections.ArrayList
            for ($i=0;$i -lt $points.Length;$i++) {
                if (($types[$i] -band 7) -eq 0) { $ring=New-Object System.Collections.ArrayList; [void]$lines.Add($ring) }
                [void]$ring.Add(@([math]::Round($points[$i].X,2),-[math]::Round($points[$i].Y,2)))
            }
            $letters[$n]=$lines
        } finally { $path.Dispose() }
    }
    $font.Dispose()
    [IO.File]::WriteAllText((Join-Path $Folder 'letters.json'),($letters|ConvertTo-Json -Depth 7 -Compress),[Text.Encoding]::ASCII)
    & $NodeExe --disable-warning=MODULE_TYPELESS_PACKAGE_JSON "$SourceFolder\workshop.mjs" $Folder
    if ($LASTEXITCODE) {throw 'Could not generate workshop graphics'}
}

function Add-SmtGraphics([string]$Target,[string]$Asset,[string]$Group='Housing') {
    $assetPath=Join-Path $ShopFolder "$Asset.wrl"
    if (!(Test-Path -LiteralPath $assetPath -PathType Leaf)) { throw "Missing geometry $Asset" }
    if ($Group -ne 'deco') {
        Invoke-Statement "$Target._3D.addGraphicGroup(""$Group"",true)"
    }
    Invoke-Statement "$Frame.BuilderCode := to_str($Target._3D.importGraphics([0,0,0],""$assetPath"",false,false,""$Group""))"
    if ((Read-ModelField 'BuilderCode') -ne '1') {throw "Import failed for $Asset"}
    if ($Group -ne 'deco') {
        Invoke-Statement "$Target._3D.VisibleGraphicGroups := [""$Group""]"
    }
}

function Hide-TechnicalObject([string]$Name) {
    $ref="str_to_obj(""$Frame.$Name"")._3D"
    if ($Name -notmatch '^(Caption|Label)') { Invoke-Statement "$ref.NameLabelEnabled := false" }
    Invoke-Statement "$ref.VisibleGraphicGroups := []"
}
function Set-ShopPose([string]$Ref,[double]$X,[double]$Y,[double]$Z,[double]$Size=1) {
    # Keep mechanical alignments and MU placement under the same unit transform.
    $s=$Size*$fit
    $px=8+($X-8)*$fit
    $py=-4.48+($Y+3.15)*$fit
    $pz=$Z*$fit
    Invoke-Statement "$Ref.Scale := [$s,$s,$s]"
    Invoke-Statement "$Ref.Position := [$px,$py,$pz]"
}
function Set-ShopText([string]$Id,[double]$X,[double]$Y,[double]$Z,[double]$Size,[double]$Slope,[string]$RGB) {
    Set-ShopPose "$Frame.$Id._3D" $X $Y $Z $Size
    Invoke-Statement "$Frame.$Id._3D.Rotation := [$Slope,1,0,0]"
    Invoke-Statement "$Frame.$Id.Color := makeRGBValue($RGB)"
    Set-ModelField "$Id.Transparent" $true
}
function Set-ConsoleText([string]$Id,[double]$X,[double]$T,[double]$Scale,[string]$RGB) {
    $sin=[math]::Sqrt(.5)
    Set-ShopText $Id ($X+8) (-8.207+($T-.108)*$sin) (.605+($T+.108)*$sin) $Scale 45 $RGB
}
function Set-SmtWorkshop([string]$ShopFolder) {
    $fit=.883
    $layout=Get-Content -LiteralPath "$ShopFolder\layout.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    if (($layout.id -join ',') -cne ($Stations -join ',')) { throw 'Unexpected station order' }
    Invoke-Statement "$Frame._3D.ShowBasePlate := false"
    Invoke-Statement "$Frame._3D.ShowConnections := false"
    Invoke-Statement "$Frame._3D.BackgroundColor := makeRGBValue(27,48,65)"
    Add-SmtGraphics $Frame 'Workshop' 'deco'
    Set-ShopPose "$Frame._3D.getGraphic(""deco"",[1])" 8 -3.15 0
    foreach ($name in @('Infeed','FinishedGoods','事件控制器','Reset','Init','PauseAOI','EnterPCB','BufferReady','ReserveOven','FinishPCB','CountPCB','ReadBlock','PositionAGV','DriveAGV','Caption0','Caption1','Caption2')) {
        Hide-TechnicalObject $name
    }
    $route=Get-Content -LiteralPath "$ShopFolder\agv.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    Add-SmtGraphics "$Frame.AGV" 'AGV'
    Invoke-Statement "$Frame.AGV._3D.NameLabelEnabled := false"
    Set-ShopPose "$Frame.AGV._3D" (8+$route[0].x) (-3.15-2.82) .036
    for ($k=0; $k -lt $route.Count; $k++) {
        $row=$k+1
        $at=[int][math]::Round($route[$k].seconds*1000)
        $mm=[int][math]::Round(1000*(8+$fit*$route[$k].x))
        Invoke-Statement "$Frame.AGV[1,$row] := ""$at"""
        Invoke-Statement "$Frame.AGV[2,$row] := ""$mm"""
    }
    foreach ($name in @('Recipe','Events')) {
        $x=if ($name -eq 'Recipe') {4.41} else {6.02}
        Add-SmtGraphics "$Frame.$name" $name
        Invoke-Statement "$Frame.$name._3D.NameLabelEnabled := false"
        Set-ShopPose "$Frame.$name._3D" $x -8.107 .892 .826
        Invoke-Statement "$Frame.$name._3D.Rotation := [-45,1,0,0]"
    }
    foreach ($name in @('Infeed','FinishedGoods')) {
        Invoke-Statement "$Frame.$name._3D.ShowContent := false"
    }
    $ix=0
    foreach ($m in $layout) {
        $ix++
        $target="$Frame.$($m.id)"
        $pos=[double]$m.x+8
        Set-ShopPose "$target._3D" $pos -3.15 .019
        Add-SmtGraphics $target $m.id
        Invoke-Statement "$target._3D.StatesPosition := [$($m.beacon -join ',')]"
        Invoke-Statement "$target._3D.StatesScale := [0.66,0.66,0.66]"
        Hide-TechnicalObject "Label$ix"
    }
    Add-SmtGraphics '.MU.零件' 'PCB'
    Invoke-Statement ".MU.零件._3D.getGraphic(""Housing"",[1]).Scale := [$fit,$fit,$fit]"
    Set-ModelField 'TitleCard.Text' '  SMT  01  '
    Set-ConsoleText 'TitleCard' -8.27 .482 .63 '245,252,255'
    Set-ModelField 'TitleCard.Transparent' $false
    Set-ModelField 'TitleCard.BackgroundColor' 0x513516
    Set-ModelField 'StatusCard.Text' 'SMT  01    |    标准班次  8 h    ·    等待启动'
    Set-ConsoleText 'StatusCard' -8.21 -.066 .435 '209,235,251'
    Set-ConsoleText 'FlowCard' -6.459 .442 .493 '93,247,203'
    Set-ConsoleText 'Elapsed' -.818 .044 .633 '122,225,255'
    foreach ($i in 0..2) {
        $x=2.206+$i*2.18
        Set-ConsoleText "Meter$i" ($x+.522) .065 .773 '255,255,255'
        Set-ModelField "Meter$i.Sampler" $false
    }
    Set-ModelField 'Elapsed.SmpPeriod' ([double]1)
    Set-ModelField 'BuilderCode' ''
}
