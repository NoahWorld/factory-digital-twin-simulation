# Standard object properties only. Display/Variable bindings are never supplied
# as code. All object references come from the validated, indexed copy.
function Get-DynamicSites($scope) {
 $statusTypes = $stationTypes + @('Source','Drain','Buffer','PlaceBuffer','Store','Track','TwoLaneTrack','Conveyor','Line','Sorter','Turntable','AngularConverter')
 $available = @{}
 $count = 0
 foreach ($frame in $frames) {
  if (!(Test-Descendant $frame $scope.id) -or
      ($request.frameId -cne 'all' -and !(Test-Descendant $frame $request.frameId))) { continue }
  foreach ($node in $frame.nodes) {
   # A Method reference can invoke the method. Never evaluate these nodes.
   if ($node.t -in @('Method','Connector')) { continue }
   $id = "n$($node.i)"
   $ref = "$($frame.ref).node($($node.i))"
   $mode = 0
   if ($node.t -in @('Display','Variable')) { $mode = 1 }
   elseif ($node.t -in $statusTypes) {
    if (!$available.ContainsKey($node.t)) {
     $available[$node.t] = [bool](Inspect-Value "$ref.StatNumIn,$ref.ResWorking,$ref.ResBlocked,$ref.Failed,$ref.Pause,$ref.ResSetup,$ref.Occupied")
    }
    if ($available[$node.t]) { $mode = 2 }
   } elseif ($node.t -eq 'Chart' -and (Get-PlantValue "$ref.CollectData") -eq $true) {
    # Only the chart's own collected data. Never evaluate an input expression.
    $capacity = Get-PlantValue "$ref.NumValues"
    if ((Test-PlantNumber $capacity) -and $capacity -ge 0 -and $capacity -le 10000) { $mode = 3 }
   }
   $xyz = Inspect-Value "$ref._3D.Position"
   $pose = $xyz -match '^\[\s*[-+0-9.eE]+,\s*[-+0-9.eE]+,\s*[-+0-9.eE]+\s*\]$'
   if (!$mode -and !$pose) { continue }
   if (++$count -gt 1200) { $warnings.Add("$($scope.id) 仅采集前 1200 个可观察对象的动态数据。"); return }
   $site = @{frameId=$frame.id; objectId=$id}
   if ($mode -eq 1) { $site.kind = $node.t.ToLowerInvariant() }
   if ($mode -eq 3) { $site.kind = 'chart' }
   if ($pose) { $site.origin = $xyz }
   @{ref=$ref; site=$site; mode=$mode; pose=$pose}
  }
 }
}

function Start-Dynamics($scope) {
 $sites = @(Get-DynamicSites $scope)
 if (!$sites.Count) { return }
 $duration = [int]$request.seconds
 $step = Get-PlantSamplingStep $duration $sites.Count -Dynamics
 $chartStep = $step * [int][Math]::Ceiling($duration / (120.0 * $step))
 $f = $scope.ref
 $prefix = 'Twin' + [Guid]::NewGuid().ToString('N').Substring(0,12)
 $tick = $prefix+'Tick'; $src = $prefix+'Src'; $data = $prefix+'Data'; $refs = $prefix+'Refs'
 $size = $prefix+'Size'; $last = $prefix+'Last'
 $null = $plant.ExecuteSimTalk(@"
var f:object := $f
f.createAttr("$tick","method")
f.createAttr("$src","string")
f.createAttr("$size","integer")
f.createAttr("$last","integer")
f.createAttr("$data","table")
f.createAttr("$refs","table")
f.$last := -1
f.$data.setDataType(1,"string")
f.$refs.setDataType(1,"object")
f.$refs.setDataType(2,"integer")
f.$refs.setDataType(3,"boolean")
for var i := 4 to 9
 f.$refs.setDataType(i,"string")
next
"@)
 for ($i=0; $i -lt $sites.Count; $i+=40) {
  Check-Deadline
  $end = [Math]::Min($i+40,$sites.Count)
  $group = $sites[$i..($end-1)]
  $items = ($group | ForEach-Object { $_.ref }) -join ','
  $modes = ($group | ForEach-Object { [int]$_.mode }) -join ','
  $poses = ($group | ForEach-Object { if ($_.pose) { 'true' } else { 'false' } }) -join ','
  $null = $plant.ExecuteSimTalk(@"
var items:object[] := [$items]
var modes:integer[] := [$modes]
var poses:boolean[] := [$poses]
for var k := 1 to items.dim
 $f.$refs[1,k+$i] := items[k]
 $f.$refs[2,k+$i] := modes[k]
 $f.$refs[3,k+$i] := poses[k]
next
"@)
 }
 # One record per change. Escape both separators before moving any string
 # across COM. No returned string is ever interpreted as a model expression.
 $code = @"
param t:integer
var f:object := $f
if f.$size < 0
 return
end
var line:string := ""
var obj:object
var textValue:string
var mode:integer
for var i := 1 to $($sites.Count)
 obj := f.$refs[1,i]
 if obj = void
  continue
 end
 var fields:string[] := ["","","","","",""]
 mode := f.$refs[2,i]
 if mode = 1
  switch getSimTalkTypename(obj.Value)
  case "time"
   fields[1] := to_str("V",time_to_num(obj.Value))
  case "string","date","datetime"
   textValue := strCopy(to_str(obj.Value),1,128)
   fields[1] := to_str("S",strReplace(strReplace(strReplace(textValue,"%","%25"),";","%3B"),"~","%7E"))
  case "integer","real","length","speed","weight","boolean"
   fields[1] := to_str("V",obj.Value)
  end
 elseif mode = 2
  fields[3] := to_str(obj.StatNumIn)
  if obj.Failed
   fields[2] := "failed"
  elseif obj.Pause
   fields[2] := "paused"
  elseif obj.ResSetup
   fields[2] := "setup"
  elseif obj.ResBlocked
   fields[2] := "blocked"
  elseif obj.ResWorking
   fields[2] := "working"
  elseif obj.Occupied
   fields[2] := "occupied"
  else
   fields[2] := "idle"
  end
 end
 if mode = 3 and (t mod $chartStep = 0 or t = $duration)
  var snapshot:table
  snapshot.create
  obj.putValuesIntoTable(snapshot)
  if snapshot.xDim > 0 and snapshot.yDim > 0
   for var s := 1 to min(8,snapshot.xDim)
    switch getSimTalkTypename(snapshot[s,snapshot.yDim])
    case "real","integer","length","speed","weight"
     fields[1] := to_str("V",snapshot[s,snapshot.yDim])
     exitloop
    end
   next
  end
 end
 if f.$refs[3,i]
  fields[4] := to_str(obj._3D.Position)
  fields[5] := to_str(obj._3D.Rotation)
  fields[6] := to_str(obj._3D.VisibleGraphicGroups.dim > 0)
 end
 for var k := 1 to 6
  if fields[k] /= "" and f.$refs[3+k,i] /= fields[k]
   f.$refs[3+k,i] := fields[k]
   line := to_str(line,";",i,",",k,",",fields[k])
  end
 next
 if strLen(line) > 24000
  f.$data[1,f.$data.yDim+1] := to_str(t,line)
  f.$size += strLen(line)+10
  line := ""
 end
next
if line /= ""
 f.$data[1,f.$data.yDim+1] := to_str(t,line)
 f.$size += strLen(line)+10
end
f.$last := t
if f.$size > 3200000
 f.$size := -1
elseif t+$step < $duration
 self.executeIn($step,t+$step)
end
"@
 $null = $plant.SetValue("$f.$src",$code)
 $null = $plant.ExecuteSimTalk("$f.&$tick.Program := $f.$src")
 $errorText = $plant.ExecuteSimTalk("-> string; var msg:string; var n:integer; if $f.&$tick.HasSyntaxError(msg,n) then return to_str(n,"" "",msg) end; return """"")
 if ($errorText) { throw "DYNAMIC_SYNTAX $errorText" }
 $null = $plant.ExecuteSimTalk("$f.&$tick.executeIn(0.001,0)")
 return @{step=$step; sites=$sites; data="$f.$data"; last="$f.$last"; tick="$f.$tick"; size="$f.$size"}
}

function Read-Dynamics($recorder,$elapsed=$request.seconds) {
 $duration = [int][Math]::Floor([double]$elapsed)
 $last = Get-PlantValue $recorder.last
 if ($null -eq $last -or $last -lt 0 -or $last+$recorder.step -lt $duration -or (Get-PlantValue $recorder.size) -lt 0) { throw 'DYNAMIC_INCOMPLETE' }
 # Read final counters after end-of-run events without scheduling another event.
 if ($duration -eq $request.seconds) { $null = $plant.ExecuteSimTalk("$($recorder.tick)($duration)") }
 $rows = @(Read-ReplayRows $recorder.data)
 if (!$rows.Count) { return }
 return @{step=$recorder.step; sites=@($recorder.sites | ForEach-Object { $_.site });rows=$rows}
}
