[CmdletBinding()]
param([Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference='Stop'
$path=[IO.Path]::GetFullPath($Destination)
if ((Test-Path -LiteralPath $path) -or [IO.Path]::GetExtension($path) -ne '.spp') {throw 'Choose a new .spp path'}
$existing=@(Get-Process PlantSimulation* -ErrorAction SilentlyContinue | ForEach-Object Id)
$own=$false
function Invoke-Statement($body) {
 try { $null=$plant.ExecuteSimTalk($body) } catch {throw "$body / $_"}
}
function Add-Method($name,$x,$body) {
 Invoke-Statement "var m:object:=.信息流.node(1).createObject($f,$x,60); m.name:=`"$name`""
 $null=$plant.SetValue("$f.CodeText",$body.Replace("`r",''))
 Invoke-Statement "str_to_obj(`"$f.$name`").Program:=$f.CodeText"
 if ($plant.ExecuteSimTalk("-> boolean; return str_to_obj(`"$f.$name`").hasSyntaxError")) {throw "Syntax error: $name"}
}
try {
 $plant=[Activator]::CreateInstance([type]::GetTypeFromProgID('Tecnomatix.PlantSimulation.RemoteControl.26.6',$true))
 $instance=$plant.GetCurrentProcessId()
 if ($instance -in $existing -or (Get-Process -Id $instance).ProcessName -ne 'PlantSimulation2606') {throw 'NO_ISOLATION'}
 $own=$true
 $null=$plant.QuitAfterTime(150000)
 $null=$plant.SetVisible($false)
 $null=$plant.SetNoMessageBox($true)
 $null=$plant.SetTrustModels($false)
 $null=$plant.NewModel()
 $null=$plant.SetValue('.模型.模型.Name','SMT_Orders')
 $f='.模型.SMT_Orders'
 Invoke-Statement @"
var f:object:=$f
f.事件控制器.End:=3600
f.事件控制器.RealTime:=false
f.createAttr("CodeText","string")
var t:object:=.信息流.数据表.createObject(f,140,60)
t.name:="排产表"
t.ColumnIndex:=true
t.setDataType(1,"string")
t.setDataType(2,"integer")
t.setDataType(3,"integer")
t[1,0]:="name"
t[2,0]:="line1"
t[3,0]:="line2"
for var i:=1 to 3
 t[1,i]:=to_str("A",i)
 t[2,i]:=0
 t[3,i]:=0
next
t[2,1]:=12
t[2,2]:=8
t[3,2]:=6
t[3,3]:=10
t.Label:="SMT-001"
var r:object:=.信息流.数据表.createObject(f,260,60)
r.name:="完工统计"
r.ColumnIndex:=true
r.setDataType(1,"string")
r.setDataType(2,"integer")
r.setDataType(3,"integer")
r[1,0]:="产品"
r[2,0]:="一线完工"
r[3,0]:="二线完工"
"@
 # Data tables are local to this new model. No spreadsheet or socket dependencies.
 . (Join-Path $PSScriptRoot 'smt-process.ps1')
 New-WorkshopTables
 foreach($line in 1,2) {
  $laneY=335+180*($line-1)
  Invoke-Statement @"
var l:object
for var i:=1 to .物料流.numNodes
 if .物料流.node(i).internalClassType="Frame"
  l:=.物料流.node(i).createObject($f,80,$laneY)
  exitloop
 end
next
l.name:="line$line"
"@
  New-ProductionLine $line
 }
 Add-Method 'Init' 1160 ($initCode -join "`n")
 Add-Method 'EndSim' 1230 ($reportCode -join "`n")
 Add-Method 'Reset' 1300 ($resetCode -join "`n")
 $null=$plant.SetValue("$f.CodeText",'')
 foreach ($lane in 1,2) {
  $actual=$plant.ExecuteSimTalk("-> string; return to_str($f.line$lane.ShiftCalendar.ShiftPlan[11,1])")
  if ($actual -ne '12:00-13:00') {throw "Unexpected shift break: $actual"}
 }
 $null=$plant.SaveModel($path)
} finally {
 if($own){try{$null=$plant.CloseModel()}finally{$null=$plant.Quit()}}
 if($plant){[void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($plant)}
}
