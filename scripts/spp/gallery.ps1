# Build an independent visual reference in a fresh, isolated Plant session.
# The original calibration and component library files are never modified.
[CmdletBinding()]
param(
 [Parameter(Mandatory)][string]$Destination,
 [string]$Python,
 [string]$ProgId='Tecnomatix.PlantSimulation.RemoteControl.26.6'
)
$ErrorActionPreference='Stop'
if (!$Python) { $Python=Join-Path $PSScriptRoot '.venv\Scripts\python.exe' }
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
[Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
$destination=[IO.Path]::GetFullPath($Destination)
if ((Test-Path -LiteralPath $destination) -or [IO.Path]::GetExtension($destination) -ine '.spp') {throw 'Choose a new .spp path'}
$temp=Join-Path ([IO.Path]::GetTempPath()) ('PlantGallery-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $temp
$existing=@(Get-Process -Name 'PlantSimulation*' -ErrorAction SilentlyContinue | ForEach-Object {$_.Id})
$own=$false
$plant=$null
function Statement([string]$line) {
 try { $null=$plant.ExecuteSimTalk($line) }
 catch { throw "$kind / $line / $($_.Exception.Message)" }
}
function Read-Scalar([string]$line) { return [string]$plant.ExecuteSimTalk("-> string; return to_str($line)") }
function Children([string]$ref) {
 $n=[int](Read-Scalar "$ref.numNodes")
 for ($i=1;$i -le $n;$i++) {
  $r="$ref.node($i)"
  [pscustomobject]@{ref=$r;kind=(Read-Scalar "$r.internalClassType");name=(Read-Scalar "$r.name")}
 }
}
function New-ItemAt([string]$class,[string]$name,[double]$x,[double]$y) {
 $u=[int](20*$x);$v=[int](-20*$y)
 Statement "var item:object := $class.createObject($frame,$u,$v); item.Name := ""$name"""
 if ($kind -in @('Method','Variable','Display') -and $name.StartsWith('Ex_')) {
  return @(Children $frame | Where-Object {$_.name -eq $name})[0].ref
 }
 return "$frame.$name"
}
function Import-Geometry([string]$ref,[string]$name,[string]$group) {
 $path=Join-Path $temp "$name.wrl"
 if (Test-Path -LiteralPath (Join-Path $temp "$name.jt")) { $path=Join-Path $temp "$name.jt" }
 if ($group -ne 'deco') {Statement "$ref._3D.addGraphicGroup(""$group"",true)"}
 $ok=Read-Scalar "$ref._3D.importGraphics([0,0,0],""$path"",false,false,""$group"")"
 if ($ok -ne '1') {throw "Import failed for $name"}
 if ($group -ne 'deco') { Statement "$ref._3D.VisibleGraphicGroups := [""$group""]" }
}
function Bounds([string]$ref) {
 $lo=Read-Scalar "$ref._3D.BoundingBoxMin"
 $hi=Read-Scalar "$ref._3D.BoundingBoxMax"
 $a=[double[]]($lo|ConvertFrom-Json)
 $b=[double[]]($hi|ConvertFrom-Json)
 for ($i=0;$i -lt 3;$i++) {
  $a[$i] *= $units
  $b[$i] *= $units
 }
 return @{x=($a[0]+$b[0])/2;y=($a[1]+$b[1])/2;z=$a[2];w=$b[0]-$a[0];h=$b[1]-$a[1];d=$b[2]-$a[2]}
}
function Set-Exhibit([string]$ref,[double]$x,[double]$y,[double]$width,[double]$height,[double]$maxScale) {
 $size=Bounds $ref
 $factor=[Math]::Min($maxScale,[Math]::Min($width/[Math]::Max(.001,$size.w),$height/[Math]::Max(.001,$size.h)))
 $factor=[Math]::Round([Math]::Min($factor,2.1/[Math]::Max(.001,$size.d)),5)
 if ($factor -ne 1) {Statement "$ref._3D.Scale := [$factor,$factor,$factor]"}
 $px=[Math]::Round($x-$size.x*$factor,5)
 $py=[Math]::Round($y-$size.y*$factor,5)
 $pz=[Math]::Round(.012-$size.z*$factor,5)
 Statement "$ref._3D.Position := [$px,$py,$pz]"
 try { Statement "$ref._3D.NameLabelEnabled := false" } catch { Write-Verbose 'No name label' }
}
function Add-Title([string]$name,[string]$text,[double]$x,[double]$y,[double]$width,[double]$height,[string]$ink) {
 $ref=New-ItemAt $classes.Comment $name $x $y
 $null=$plant.SetValue("$ref.Text",$text)
 $color=[Convert]::ToInt32($ink.Substring(4,2)+$ink.Substring(2,2)+$ink.Substring(0,2),16)
 $null=$plant.SetValue("$ref.Color",$color)
 $null=$plant.SetValue("$ref.Transparent",$true)
 Set-Exhibit $ref $x $y $width $height 2.5
}
try {
 if ($ProgId -notmatch '^Tecnomatix\.PlantSimulation\.RemoteControl\.\d+\.\d+$') {throw 'Invalid COM id'}
 $plant=[Activator]::CreateInstance([type]::GetTypeFromProgID($ProgId,$true))
 $instance=$plant.GetCurrentProcessId()
 $process=Get-Process -Id $instance
 if ($instance -in $existing -or $process.ProcessName -ne 'PlantSimulation2606') {throw 'NO_ISOLATION'}
 $own=$true
 $null=$plant.QuitAfterTime(300000)
 $null=$plant.SetVisible($false)
 $null=$plant.SetNoMessageBox($true)
 $null=$plant.SetTrustModels($false)
 $null=$plant.SetSuppressStartOf3D($false)
 $null=$plant.NewModel()
 $library=Join-Path (Split-Path -Parent $process.Path) 'BasicObjects'
 $classes=@{}
 $frame=$null
 foreach ($folder in @(Children 'basis')) {
  if ($folder.kind -ne 'Folder') {continue}
  foreach ($item in @(Children $folder.ref)) {
   $kind=$item.kind
   if ($kind -eq 'Frame') {
    if (@(Children $item.ref | Where-Object {$_.kind -eq 'EventController'}).Count) { $frame=$item.ref }
    continue
   }
   if ($kind -in @('Folder','FrameUC','Part','Container','Worker','Transporter','Connector')) {continue}
   if ($kind -eq 'DataTable' -and $item.name -in @('材料表','MaterialsTable','MaterialTable')) { $kind='MaterialsTable' }
   if ($kind -match '^[A-Za-z][A-Za-z0-9_]+$') { $classes[$kind]=$item.ref }
  }
 }
 if (!$frame) {throw 'No default frame'}
 $controller=@(Children $frame | Where-Object {$_.kind -eq 'EventController'})[0].ref
 if (!$controller) {throw 'No event controller'}
 $classes['EventController']=$controller
 # New 2606 documents expose bounding boxes in 1/1000 m per metre of
 # SimTalk placement on some installations. Calibrate against the stock dial.
 $units=1
 if ((Bounds $controller).w -lt .01) { $units=1000 }
 $null=$plant.SetValue("$frame.Name",'PlantGallery')
 Statement "$frame._3D.ShowBasePlate := false"
 Statement "$frame._3D.ShowConnections := false"
 & $Python -B -X utf8 (Join-Path $PSScriptRoot 'geometry\gallery.py') $library $temp ($classes.Keys -join ',')
 if ($LASTEXITCODE) {throw 'Could not prepare the template gallery'}
 $plan=[IO.File]::ReadAllText((Join-Path $temp 'plan.json')) | ConvertFrom-Json
 $main=$frame
 $extraCount=0
 foreach ($section in $plan.extras) {
  $frame=Read-Scalar "$main.duplicate"
  if ($frame -notmatch '^\.[\p{L}\d_]+\.[\p{L}\d_]+$') {throw 'Invalid frame'}
  $null=$plant.SetValue("$frame.Name",$section.name)
  $frame=$frame.Substring(0,$frame.LastIndexOf('.')+1)+$section.name
  $event=@(Children $frame | Where-Object {$_.kind -eq 'EventController'})[0].ref
  if ($event) { Statement "$event.deleteObject" }
  Import-Geometry $frame $section.name deco
  foreach ($cell in $section.items) {
   $kind=$cell.title
   $ref=New-ItemAt $classes.Marker $cell.key $cell.x $cell.y
   Import-Geometry $ref $cell.key Gallery
   $null=$plant.SetValue("$ref.Label",$cell.title)
   Set-Exhibit $ref $cell.x $cell.y 4.15 3.65 3.5
   Add-Title ("Title"+$cell.key) $cell.title $cell.x ($cell.y-2.65) 4.68 .68 'EAF7FF'
   $extraCount++
  }
  Add-Title 'SectionTitle' $section.title ($section.width/2) -1.32 ($section.width*.8) 1.32 $section.accent
  Write-Output "Prepared $($section.name) with $($section.items.Count) assets"
 }
 $frame=$main
 Import-Geometry $frame GalleryFloor deco
 $n=0
 foreach ($cell in $plan.items) {
  $n++
  $kind=$cell.kind
  $name='Ex_'+$kind
  if ($kind -eq 'EventController') { $ref=$controller }
  elseif ($cell.native) { $ref=New-ItemAt $classes[$kind] $name $cell.x $cell.y }
  else {
   $ref=New-ItemAt $classes.Marker $name $cell.x $cell.y
   Import-Geometry $ref $kind Gallery
  }
  $title=if ($cell.native) { $kind } else { "$kind · 外观" }
  if ($kind -eq 'Comment') { $null=$plant.SetValue("$ref.Text",'Plant 2606') }
  if ($kind -eq 'Button') { $null=$plant.SetValue("$ref.Label",'Button') }
  if ($kind -eq 'Source') { $null=$plant.SetValue("$ref.Number",1) }
  if ($kind -ne 'Button') {
   try { $null=$plant.SetValue("$ref.Label",$title) }
   catch { Write-Verbose "$kind uses its native caption" }
  }
  Set-Exhibit $ref $cell.x $cell.y 2.8 2.5 1.55
  $color=if ($cell.native) {'EAF7FF'} else {'FFD69C'}
  Add-Title "Caption$n" $kind $cell.x ($cell.y-2.12) 3.53 .55 $color
 }
 $h=0
 foreach ($section in $plan.headings) {
  $h++
  Add-Title "Section$h" $section.text ($section.x+10.55) ($section.y-.48) 19 .94 $section.color
 }
 Add-Title 'GalleryTitle' 'PLANT   2606      /      组件图鉴' 13 -1.4 23 1.46 'EAF7FF'
 $active=@($plan.items | Where-Object {$_.native}).Count
 Add-Title 'NativeCount' "原生实例   $active" 46 -1.4 9 1 '53EBD3'
 Add-Title 'StyleCount' "外观展示   $($n-$active)" 60 -1.4 9 1 'FFBC62'
 $null=$plant.SaveModel($destination)
 Write-Output "Created $n basic and $extraCount additional exhibits, $active native instances."
} catch {
 Write-Output "$kind $ref line $($_.InvocationInfo.ScriptLineNumber)"
 throw
} finally {
 if ($own) {
  try { $null=$plant.CloseModel() } catch {}
  try { $null=$plant.Quit() } catch {}
 }
 if ($plant) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($plant) }
 if ([IO.Path]::GetFileName($temp) -match '^PlantGallery-[0-9a-f]{32}$' -and
     (Split-Path -Parent $temp) -eq [IO.Path]::GetTempPath().TrimEnd('\')) {
  Get-ChildItem -LiteralPath $temp -File | Where-Object {$_.Extension -in @('.wrl','.json','.jt')} | ForEach-Object {
   Remove-Item -LiteralPath $_.FullName
  }
  Remove-Item -LiteralPath $temp
 }
}
