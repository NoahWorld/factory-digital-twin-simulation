[CmdletBinding()]
param(
 [Parameter(Mandatory)][string] $OutputRoot
)
# Native C8 fixture, Windows PowerShell 5.1 + Plant Simulation 2606 (Chinese library).
# No imported code, network, database or existing project is involved.
$ErrorActionPreference='Stop'
[Threading.Thread]::CurrentThread.CurrentCulture=[Globalization.CultureInfo]::InvariantCulture
$node = if ($env:TWIN_PLANT_NODE) { $env:TWIN_PLANT_NODE } else { (Get-Command node.exe -CommandType Application).Source }
$run = Join-Path ($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot)) ('C8-'+(Get-Date -Format yyyyMMdd-HHmmss-fff))
$null = New-Item -ItemType Directory -Path $run
$candidate = Join-Path $run 'C8-1000.spp'
$requestPath = Join-Path $run 'request.json'
$resultPath = Join-Path $run 'signals.json'
$encoding = [Text.UTF8Encoding]::new($false)
$progId = 'Tecnomatix.PlantSimulation.RemoteControl.26.6'
Write-Host $run
function Write-Manifest($client,$Source,$OutputFile) {
 . (Join-Path $PSScriptRoot 'plant-runtime.ps1')
 $plant=$client
 Read-PlantTree
 $controllers = @($frames | Where-Object { $_.eventNode })
 if ($controllers.Count -ne 1 -or $controllers[0].path -cne '.模型.C8') { throw 'Expected exactly one controlled frame' }
 $q = [ordered]@{
  frameId=$controllers[0].id; seconds=90; changes=@(); acceptsDynamics=$true; acceptsReplay=$false; live=$true
  frames=@(foreach ($f in $frames) {
    [ordered]@{id=$f.id;path=$f.path;name=$f.name;parentId=$f.parentId;controller=[bool]$f.eventNode
     objects=@(foreach ($n in $f.nodes) { [ordered]@{id="n$($n.i)";name=$n.name;type=$n.t} })
    }
  })
 }
 [IO.File]::WriteAllText($OutputFile,(ConvertTo-Json -InputObject $q -Depth 8 -Compress),$encoding)
}
$old = @(Get-Process -Name 'PlantSimulation*' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
$t0 = Get-Date
$owned=$false
$plant=$null
try {
 $plant=[Activator]::CreateInstance([type]::GetTypeFromProgID($progId,$true))
 $instance=[int]$plant.GetCurrentProcessId()
 $pp=Get-Process -Id $instance
 if ($instance -in $old -or $pp.ProcessName -ne 'PlantSimulation2606' -or $pp.StartTime -lt $t0.AddSeconds(-1)) {throw 'NO_ISOLATION'}
 $owned=$true
 $version=$pp.FileVersion
 $null=$plant.QuitAfterTime(245000)
 $null=$plant.SetVisible($false)
 $null=$plant.SetNoMessageBox($true)
 $null=$plant.SetTrustModels($false)
 $null=$plant.SetSuppressStartOf3D($false)
 $null=$plant.NewModel()
 $null=$plant.SetValue('.模型.模型.Name','C8')
 $f='.模型.C8'
 $null=$plant.SetValue("$f.事件控制器.End",90.0)
 $null=$plant.SetValue("$f.事件控制器.RealTime",$false)
 # Independent material streams. One source and sink per lane, 40 genuine
 # Station instances, regular but different takt per lane, no synthetic state.
 for($lane=1;$lane -le 25;$lane++) {
  $y=32+($lane*16)
  $offset=($lane-1)*40
  $takt=(100+$lane)/100.0
  $null=$plant.ExecuteSimTalk(@"
var f:object := .模型.C8
var previous:object := .物料流.源.createObject(f,12,$y)
previous.Name := "Entry$lane"
previous.Interval := $takt
var obj:object
for var i := 1 to 40
 obj := .物料流.工位.createObject(f,12+i*16,$y)
 obj.Name := to_str("W",$offset+i)
 obj.ProcTime := $takt
 .物料流.连接器.connect(previous,obj)
 previous := obj
next
obj := .物料流.物料终结.createObject(f,668,$y)
obj.Name := "Exit$lane"
.物料流.连接器.connect(previous,obj)
"@)
  if ($lane % 5 -eq 0) { Write-Host "$($lane*40) stations created" }
 }
 $null=$plant.SaveModel($candidate)
 Write-Manifest $plant $candidate $requestPath
} finally {
 if ($owned) {
  try { $null=$plant.CloseModel() } catch {}
  try { $null=$plant.Quit() } catch {}
 }
 if ($plant) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($plant) }
}
$hash=(Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash
$elapsed=[Diagnostics.Stopwatch]::StartNew()
$log=[IO.StreamWriter]::new((Join-Path $run 'live.log'),$false,$encoding)
try {
 [Console]::OutputEncoding=$encoding
 & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File (Join-Path $PSScriptRoot 'simulate.ps1') -Source $candidate -OutputFile $resultPath -RequestFile $requestPath | ForEach-Object { $log.WriteLine($_) }
 if ($LASTEXITCODE -ne 0) { throw "Simulation failed for $run" }
} finally { $log.Dispose() }
$elapsed.Stop()
if ((Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash -cne $hash) { throw 'Source changed' }
$metadata=[ordered]@{start=$t0.ToString('o');version=$version;wallMs=$elapsed.ElapsedMilliseconds;sha256=$hash}
[IO.File]::WriteAllText((Join-Path $run 'run.json'),(ConvertTo-Json $metadata),$encoding)
Write-Host "Completed in $($elapsed.ElapsedMilliseconds) ms"
& $node (Join-Path $PSScriptRoot 'c8-report.mjs') $run
if ($LASTEXITCODE -ne 0) { throw "Verification failed for $run" }
