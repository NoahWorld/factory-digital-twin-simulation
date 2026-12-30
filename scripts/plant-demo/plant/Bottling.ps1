[CmdletBinding()]
param([Parameter(Mandatory)][string]$Source)
. "$PSScriptRoot\Model.ps1"
. "$PSScriptRoot\Workshop.ps1"
$Frame = '.模型.Bottling'
$folder = Join-Path $WorkFolder ("Bottling-Workshop\" + [guid]::NewGuid().ToString('N'))
$ShopFolder = Join-Path $folder 'native-graphics'
$file = Join-Path $folder 'Bottling-V2.spp'
Write-Host "Building $file"
New-WorkshopAssets $ShopFolder (Get-Command node.exe -ErrorAction Stop).Source -Bottling
$cells = Get-Content "$ShopFolder\bottling.json" -Raw -Encoding UTF8 | ConvertFrom-Json
Copy-Item -LiteralPath $Source -Destination "$folder\source.spp"
$before = @(Get-Process PlantSimulation* -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
$Plant = New-Object -ComObject $ProgID
$owned = $false
try {
    $proc = Get-Process -Id $Plant.GetCurrentProcessId()
    if ($proc.Id -in $before -or $proc.Path -notmatch '^[CD]:\\Program Files\\Siemens\\Tecnomatix Plant Simulation 2606\\PlantSimulation2606\.exe$') { throw 'Unknown Plant instance' }
    $owned = $true
    $Plant.SetNoMessageBox($true)
    $Plant.QuitAfterTime(120000)
    $Plant.LoadModel("$folder\source.spp")
    $Plant.ResetSimulation($Frame)
    if ((Read-ModelField EmptyBottles.Number) -ne 60) { throw 'Unexpected source' }
    if (!(Test-Path "$ShopFolder\JuiceHall.wrl")) { throw 'Missing graphics' }
    try { $null=$Plant.GetValue("$Frame.BuilderCode") } catch { Invoke-Statement "$Frame.createAttr(""BuilderCode"",""string"")" }
    Invoke-Statement "$Frame._3D.ShowBasePlate := false"
    Invoke-Statement "$Frame._3D.ShowConnections := false"
    Add-SmtGraphics $Frame 'JuiceHall' 'deco'
    foreach ($c in $cells) {
        $ref="$Frame.$($c.id)"
        Add-SmtGraphics $ref $c.id 'JuiceEquipment'
        Invoke-Statement "$ref._3D.Scale := [1,1,1]"
        Invoke-Statement "$ref._3D.Position := [$($c.x),-$($c.z),0]"
        Invoke-Statement "$ref._3D.NameLabelEnabled := false"
        if ($c.id -in 'Rinse','Filler','Capper') {
            Invoke-Statement "$ref._3D.StatesPosition := [0.94,0.38,2.68]"
            Invoke-Statement "$ref._3D.StatesScale := [0.65,0.65,0.65]"
        }
    }
    Add-SmtGraphics '.MU.零件' 'Bottle' 'JuiceBottle'
    foreach ($id in '事件控制器','Events','Init','Reset','Arrive','Ship','ReadyFIFO','Complete','ReadBlock') { Hide-TechnicalObject $id }
    foreach ($id in @('Heading','FlowCard','Caption0','Caption1','Caption2') + @(0..7|ForEach-Object{"Tag$_"})) {
        Invoke-Statement "$Frame.$id._3D.VisibleGraphicGroups := []"
    }
    foreach ($i in 0..2) {
        $x=4.76+3.91*$i
        Invoke-Statement "$Frame.Meter$i._3D.Position := [$x,-10.64,0.066]"
        Invoke-Statement "$Frame.Meter$i._3D.Scale := [0.76,0.76,0.76]"
    }
    Set-ModelField BuilderCode ''
    $Plant.SaveModel($file)
    Write-Host "Saved $file"
} finally {
    if ($owned) { $Plant.Quit() }
}
