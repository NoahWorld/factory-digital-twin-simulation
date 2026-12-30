# Run in a separate Windows PowerShell 5.1 process. Files are isolated copies.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::InvariantCulture
$Source = (Resolve-Path -LiteralPath $Source).ProviderPath
if ([IO.Path]::GetExtension($Source) -ine '.spp' -or [IO.Path]::GetFullPath($OutputFile) -ieq $Source) {throw 'INVALID_REQUEST'}
$ci = [Globalization.CultureInfo]::InvariantCulture
$started = [Diagnostics.Stopwatch]::StartNew()
$existing = @(Get-Process -Name 'PlantSimulation*' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
$plant = $null
$own = $false
$frames = [Collections.Generic.List[object]]::new()
$script:inspected = 0
$script:count = 0
$script:folderCount = 0
$script:frameCount = 0
$script:optionalErrors = 0
$script:catalogOrderTables = $null
$stationTypes = @('Station','SingleProc','ParallelStation','ParallelProc','AssemblyStation','DismantleStation','Assembly','Dismantle','PickAndPlace')
$flowTypes = $stationTypes + @('Source','Drain','Buffer','PlaceBuffer','Store','Track','TwoLaneTrack','Line','Conveyor','AngularConverter','Turntable','Sorter','Transporter','WorkerPool','Workplace','FlowControl','Frame','FootPath','Robot','TrackSystem','AGVPool','EventController')
$deadlineSeconds = 220
$script:includeVisualFrames = $false
function Check-Deadline {
 if ($started.Elapsed.TotalSeconds -gt $deadlineSeconds) {throw 'TIMEOUT'}
}
function Inspect-Value([string]$expr) {
 Check-Deadline
 try {return [string]$plant.ExecuteSimTalk("-> string; return to_str($expr)")}
 catch {$script:optionalErrors++;return ''}
}
function Read-Nodes([string]$ref) {
 # Only server-generated integer indices appear in SimTalk source. All labels are data.
 Check-Deadline
 $n=[int]$plant.ExecuteSimTalk("-> integer; return $ref.numNodes")
 $script:inspected += $n
 if($n -lt 0 -or $n -gt 50000 -or $script:inspected -gt 150000){throw 'LIMIT'}
 for($first=1;$first -le $n;$first+=200){
  $last=[Math]::Min($first+199,$n)
  $code=@"
-> string
var p:object := $ref
var line:string := ""
for var i := $first to $last
 var item:object := p.node(i)
 line := to_str(line,i,"|",item.internalClassType,"|",item.name,";")
next
return line
"@
  $rows=[string]$plant.ExecuteSimTalk($code)
  $expected=$first
  foreach($row in $rows.Split(';')){
   if(!$row){continue}
   $idx,$kind,$label=$row -split '\|',3
   if($idx -ne [string]$expected -or $kind -notmatch '^[\p{L}\d_]+$' -or !$label){throw 'INVALID_NODE'}
   [pscustomobject]@{i=$expected;t=$kind;name=$label}
   $expected++
  }
  if($expected -ne $last+1){throw 'INVALID_NODE'}
 }
}
# The class library is grouped in folders. A Frame instance inside another Frame
# has its own device instances, even when both point to the same class.
function Add-PlantFrame([string]$ref, [string]$name, $parent) {
 $script:frameCount++
 if ($script:frameCount -gt 2048) { throw 'LIMIT' }
 $nodes = @(Read-Nodes $ref)
 if (!$nodes.Count -or !($nodes | Where-Object {
   $_.t -in $flowTypes -or ($script:includeVisualFrames -and $_.t -ne 'Connector')
  } | Select-Object -First 1)) { return }
 $path = Inspect-Value $ref
 if (!$path) { throw 'INVALID_NODE' }
 $events = @($nodes | Where-Object { $_.t -eq 'EventController' })
 if ($events.Count -gt 1) { throw 'INVALID_NODE' }
 $id = "f$($frames.Count + 1)"
 $parentId = $null
 $controllerId = $null
 if ($parent) {
  $parentId = $parent.id
  $controllerId = $parent.controllerId
 }
 if ($events.Count) { $controllerId = $id }
 $objects = @($nodes | Where-Object { $_.t -ne 'Connector' })
 $script:count += $objects.Count
 if ($frames.Count -ge 256 -or $script:count -gt 100000) { throw 'LIMIT' }
 $frames.Add([pscustomobject]@{
  id=$id; name=$name; path=$path; ref=$ref; parentId=$parentId
  nodes=$objects; eventNode=$events[0]; controllerId=$controllerId
 })
}
function Inspect-Folder([string]$ref,[int]$depth){
 $script:folderCount++
 if($script:folderCount -gt 1000 -or $depth -gt 16){throw 'LIMIT'}
 foreach($node in @(Read-Nodes $ref)){
  $next="$ref.node($($node.i))"
  if($node.t -eq 'Folder'){
   if($depth -eq 0 -and $node.name -in @('MaterialFlow','Fluids','Resources','InformationFlow','UserInterface','MUs','Tools')){continue}
   Inspect-Folder $next ($depth+1)
  }elseif($node.t -eq 'DataTable' -and $null -ne $script:catalogOrderTables -and $script:catalogOrderTables.Count -lt 128){
   $script:catalogOrderTables.Add($next)
  }elseif($node.t -eq 'Frame'){
   Add-PlantFrame $next $node.name $null
  }
 }
}
function Read-PlantTree {
 Inspect-Folder 'basis' 0
 # Keep the ordering of the original top-level catalog. Children follow in
 # breadth-first order and their path is always discovered in Plant.
 for ($cursor = 0; $cursor -lt $frames.Count; $cursor++) {
  $f = $frames[$cursor]
  foreach ($node in $f.nodes) {
   if ($node.t -eq 'Frame') {
    Add-PlantFrame "$($f.ref).node($($node.i))" $node.name $f
   }
  }
 }
 # Older manifests omitted layout-only frames (e.g. fluid networks, dashboards).
 # Retain their original enumeration for simulations of those immutable versions.
 $keep = @{}
 for ($index = $frames.Count - 1; $index -ge 0; $index--) {
  $frame = $frames[$index]
  $visible = $keep[$frame.id] -or ($frame.nodes | Where-Object {
    $_.t -ne 'Frame' -and $_.t -in $flowTypes
   } | Select-Object -First 1)
  if (!$visible -and $script:includeVisualFrames) {
   # A non-material subframe can also be a purely 2D method library.
   foreach ($node in $frame.nodes) {
    if ($node.t -eq 'Frame') { continue }
    if ((Inspect-Value "$($frame.ref).node($($node.i))._3D.Position") -match '^\[[-+0-9.eE, ]+\]$') {
     $visible=$true
     break
    }
   }
  }
  if (!$visible) {
   $frames.RemoveAt($index)
  } elseif ($frame.parentId) { $keep[$frame.parentId] = $true }
 }
 if (!$frames.Count) { throw 'NO_FRAMES' }
 $newIds = @{}
 for ($index = 0; $index -lt $frames.Count; $index++) {
  $frame = $frames[$index]
  $newIds[$frame.id] = "f$($index + 1)"
  $frame.id = $newIds[$frame.id]
  if ($frame.parentId) { $frame.parentId = $newIds[$frame.parentId] }
  if ($frame.controllerId) { $frame.controllerId = $newIds[$frame.controllerId] }
 }
}

function Get-PlantAttributes([string]$type) {
 if ($type -in $stationTypes) { 'ProcTime'; 'SetupTime' }
 if ($type -eq 'Source') { 'Interval'; 'Number' }
 if ($type -in @('Buffer','PlaceBuffer','Store','ParallelStation','ParallelProc')) { 'Capacity' }
 if ($type -in @('Conveyor','Line','Track','TwoLaneTrack')) { 'Length'; 'Speed' }
}

function Get-PlantValue([string]$expr) {
 Check-Deadline
 try { return $plant.GetValue($expr) }
 catch { $script:optionalErrors++; return $null }
}

function Test-PlantNumber($value) {
 if ($value -is [double]) { return ![double]::IsNaN($value) -and ![double]::IsInfinity($value) }
 return $value -is [int] -or $value -is [long] -or $value -is [decimal]
}

function Test-ManifestNumber($text) {
 if ($text -isnot [string] -or $text.Trim() -notmatch '^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[Ee][+-]?[0-9]+)?$') { return $false }
 $number = 0.0
 return [double]::TryParse($text.Trim(), [Globalization.NumberStyles]::Float, $ci, [ref]$number) -and (Test-PlantNumber $number)
}

function Test-PlantParameter([string]$key, $value) {
 if (!(Test-PlantNumber $value)) { return $false }
 if ($key -ceq 'Number' -and $value -in @(-1,0)) { return $true }
 if ($value -lt 0 -or $value -gt 1000000) { return $false }
 switch ($key) {
  { $_ -in @('ProcTime','SetupTime','Interval') } { return $true }
  { $_ -in @('Capacity','Number') } { return $value -ge 1 -and $value -eq [Math]::Floor($value) }
  { $_ -in @('Length','Speed') } { return $value -gt 0 }
  default { return $false }
 }
}

# Eligibility describes a numeric source attribute. Whether the requested
# replacement sticks is checked on the disposable copy before and after the run.
function Test-PlantCandidate([string]$type, [string]$key, $value, $distribution) {
 if ($key -cnotin @(Get-PlantAttributes $type) -or !(Test-PlantNumber $value)) { return $false }
 if ($key -in @('ProcTime','SetupTime','Interval') -and $distribution -notin @('Const','Konst')) { return $false }
 return $true
}

function Write-PlantNumber([string]$ref, [string]$key, [double]$value) {
 Check-Deadline
 $number = if ($key -in @('Number','Capacity')) { [int]$value } else { $value }
 try { $null = $plant.SetValue("$ref.$key", $number) }
 catch { return $false }
 return Test-PlantNumberWritten $ref $key $value
}

function Test-PlantNumberWritten([string]$ref, [string]$key, [double]$value) {
 if ($key -in @('ProcTime','SetupTime','Interval') -and
     (Get-PlantValue "$ref.$key.Type") -notin @('Const','Konst')) { return $false }
 $read = Get-PlantValue "$ref.$key"
 return (Test-PlantNumber $read) -and [Math]::Abs([double]$read - $value) -le 0.0000001
}

function Open-PlantCopy {
 Check-Deadline
 try {
  # SetVisible and SetNoMessageBox do not prevent restoration of saved
  # property dialogs. Never retry a failed load with a different mode.
  if (Get-Member -InputObject $plant -MemberType Method -Name LoadModelWithoutState) {
   $null = $plant.LoadModelWithoutState($Source)
  } else {
   $null = $plant.LoadModel($Source)
  }
  if ($plant.GetValue('ModelFile') -ine $Source) { throw 'MODEL_LOAD' }
 } catch { throw 'MODEL_LOAD' }
}

function Invoke-PlantTask([scriptblock]$task, [string]$failure, [bool]$load3D = $false) {
 try {
  if ($ProgId -notmatch '^Tecnomatix\.PlantSimulation\.RemoteControl\.\d+\.\d+$') { throw 'PROGID' }
  $plant = [Activator]::CreateInstance([type]::GetTypeFromProgID($ProgId,$true))
  $instance = $plant.GetCurrentProcessId()
  if ($instance -in $existing -or (Get-Process -Id $instance).ProcessName -notmatch '^PlantSimulation\d+$') { throw 'NO_ISOLATION' }
  $own = $true
  $null = $plant.QuitAfterTime([int](($deadlineSeconds+25)*1000))
  $null = $plant.SetVisible($false)
  $null = $plant.SetNoMessageBox($true)
  $null = $plant.SetTrustModels($false)
  $null = $plant.SetSuppressStartOf3D(!$load3D)
  Open-PlantCopy
  Read-PlantTree
  $result = & $task
  $json = ConvertTo-Json -InputObject $result -Depth 12 -Compress
  if ($script:includeVisualFrames -and $result.frames -and [Text.Encoding]::UTF8.GetByteCount($json) -gt 16MB) {
   # Do not lose an entire project because of optional presentation metadata.
   foreach ($item in $result.frames) {
    if ($item.visuals) { $item.Remove('visuals'); $item['visualsOmitted']=$true }
   }
   $json = ConvertTo-Json -InputObject $result -Depth 12 -Compress
  }
  if ($result.orderSources -and [Text.Encoding]::UTF8.GetByteCount($json) -gt 16MB) {
   $result.Remove('orderSources')
   $json = ConvertTo-Json -InputObject $result -Depth 12 -Compress
  }
  if ([Text.Encoding]::UTF8.GetByteCount($json) -gt 16MB) { throw 'LIMIT' }
  [IO.File]::WriteAllText($OutputFile,$json,[Text.UTF8Encoding]::new($false))
 } catch {
  $reason = $_.Exception.Message
  if ($reason -notin @('TIMEOUT','LIMIT','INVALID_NODE','PROGID','NO_ISOLATION','MODEL_LOAD','NO_FRAMES',
                       'LIVE_UNAVAILABLE','INVALID_REQUEST','STALE_MODEL','NO_CONTROLLER','PARAMETER_REJECTED',
                       'PARAMETER_OVERRIDDEN','RECIPE_INTEGER','RECIPE_SHARED','RECIPE_STOPPED','SIMULATION_ERROR','INCOMPLETE')) {
   if (!$plant) { $reason='PLANT_UNAVAILABLE' } else { $reason=$failure }
  }
  [Console]::Error.WriteLine("SPP:$reason at $($_.InvocationInfo.ScriptLineNumber)")
  exit 1
 } finally {
  if ($own) {
   try { $null=$plant.CloseModel() } catch {}
   try { $null=$plant.Quit() } catch {}
  }
  if ($plant) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($plant) }
 }
}
