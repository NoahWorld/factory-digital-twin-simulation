# Optional recorder for a single disposable Plant instance. The only SimTalk
# substitutions are generated identifiers and validated integer constants.
function Get-PlantSamplingStep([int]$duration,[int]$sites,[switch]$Dynamics) {
 if ($sites -gt 600) {
  # Fast lines may replace every MU on every sample. Budget whole sweeps
  # of all sites, not fractional sweeps. Multi-MU buffers and additional
  # controllers still share the final hard caps in the worker.
  $budget = if ($Dynamics) { 120000.0 } else { 50000.0 }
  return [int][Math]::Ceiling($duration / [Math]::Floor($budget / $sites))
 }
 if ($Dynamics) {
  return [int][Math]::Max([Math]::Ceiling($duration / 7200.0), [Math]::Ceiling($duration * $sites / 500000.0))
 }
 return [int][Math]::Max([Math]::Ceiling($duration / 30000.0), [Math]::Ceiling($duration * $sites / 2000000.0))
}

function Start-MaterialReplay($scope) {
 $sites = [Collections.Generic.List[object]]::new()
 $types = $stationTypes + @('Buffer','PlaceBuffer','Store','Source','Drain','Track','TwoLaneTrack','Line','Conveyor','Sorter','Turntable','AngularConverter')
 $moving = $request.acceptsDynamics -is [bool] -and $request.acceptsDynamics
 if ($moving) { $types += @('WorkerPool','Workplace','FootPath','AGVPool','TrackSystem') }
 foreach ($frame in $frames) {
  if (!(Test-Descendant $frame $scope.id) -or
      ($request.frameId -cne 'all' -and !(Test-Descendant $frame $request.frameId))) { continue }
  foreach ($node in $frame.nodes) {
   if ($node.t -cnotin $types) { continue }
   if ($sites.Count -ge 2500) { throw 'LIMIT' }
   $sites.Add(@{ref="$($frame.ref).node($($node.i))"; frameId=$frame.id; objectId="n$($node.i)"})
  }
 }
 if (!$sites.Count -or !$sampleBudget.bytes) { throw 'REPLAY_UNAVAILABLE' }
 $duration = [int]$request.seconds
 # Aim for 1 s samples. Bound work on very large or long scenarios.
 $step = Get-PlantSamplingStep $duration $sites.Count
 $f = $scope.ref
 $prefix = 'Twin' + [Guid]::NewGuid().ToString('N').Substring(0,12)
 $tick = $prefix+'Tick'; $src = $prefix+'Src'; $data = $prefix+'Data'; $refs = $prefix+'Refs'
 $size = $prefix+'Size'; $done = $prefix+'Done'
 $motion = $prefix+'Motion'
 $motionSize = $prefix+'MotionSize'
 $null = $plant.ExecuteSimTalk(@"
var f:object := $f
f.createAttr("$tick","method")
f.createAttr("$src","string")
f.createAttr("$size","integer")
f.createAttr("$done","integer")
f.createAttr("$data","table")
f.createAttr("$refs","table")
f.$data.setDataType(1,"string")
f.$refs.setDataType(1,"object")
f.$refs.setDataType(2,"string")
f.$refs.setDataType(3,"string")
f.createAttr("$motion","table")
f.createAttr("$motionSize","integer")
f.$motion.setDataType(1,"string")
"@)
 for ($i=0; $i -lt $sites.Count; $i+=40) {
  Check-Deadline
  $last = [Math]::Min($i+40,$sites.Count)
  $items = ($sites[$i..($last-1)] | ForEach-Object { $_.ref }) -join ','
  $null = $plant.ExecuteSimTalk("var items:object[] := [$items]; for var k := 1 to items.dim loop $f.$refs[1,k+$i] := items[k] next")
 }

 # Additional runtime MUs have no persistent node ID. Keep their private
 # identity in a separate bounded log until it can be joined to occupancy.
 $readPose = ''
 $savePose = ''
 $appendPose = ''
 if ($moving) {
  $readPose = @"
  if f.$motionSize >= 0
   entity := obj.mu(j)
   if entity.internalClassType = "Worker" or entity.internalClassType = "Transporter"
    poseText := to_str(poseText,";",i,"|",entity,"|",entity.internalClassType,"|",entity._3D.Position,"|",entity._3D.Rotation,"|",obj._3D.Position,"|",obj._3D.Rotation,"|",obj._3D.Scale)
    if strLen(poseText) > 30000
     f.$motionSize := -1
    end
   end
  end
"@
  $savePose = @"
 if poseText /= f.$refs[3,i] and f.$motionSize >= 0
  f.$refs[3,i] := poseText
  motions := to_str(motions,poseText)
  if strLen(motions) > 30000
   f.$motionSize := -1
  end
 end
"@
  $appendPose = @"
if motions /= "" and f.$motionSize >= 0
 f.$motionSize += strLen(motions)+10
 if f.$motionSize > 1900000
  f.$motionSize := -1
 else
  f.$motion[1,f.$motion.yDim+1] := to_str(t,motions)
 end
end
"@
 }
 # Each row contains only the sites that changed. A site with no MUs emits
 # an explicit empty list, so the client never extends a stay across a gap.
 $code = @"
param t:integer
var f:object := $f
var line:string := ""
var obj:object
var contentText:string
var entity:object
var poseText:string
var motions:string := ""
for var i := 1 to $($sites.Count)
 obj := f.$refs[1,i]
 if obj = void
  return
 end
 if obj.numMU > 512
  return
 end
 contentText := ""
 poseText := ""
 for var j := 1 to obj.numMU
  contentText := to_str(contentText,"|",obj.mu(j))
$readPose
 next
$savePose
 if contentText /= f.$refs[2,i]
  f.$refs[2,i] := contentText
  line := to_str(line,";",i,contentText)
  if strLen(line) > 32000
   return
  end
 end
next
if line /= ""
 f.$size += strLen(line)+10
 if f.$size > 3000000
  return
 end
 f.$data[1,f.$data.yDim+1] := to_str(t,line)
end
$appendPose
f.$done := t+$step
if t+$step < $duration
 self.executeIn($step,t+$step)
end
"@
 $null = $plant.SetValue("$f.$src",$code)
 $null = $plant.ExecuteSimTalk("$f.&$tick.Program := $f.$src")
 $errorText = $plant.ExecuteSimTalk("-> string; var msg:string; var n:integer; if $f.&$tick.HasSyntaxError(msg,n) then return to_str(n,"" "",msg) end; return """"")
 if ($errorText) { throw 'REPLAY_SYNTAX' }
 # Observe immediately after each whole-second event group.
 $null = $plant.ExecuteSimTalk("$f.&$tick.executeIn(0.001,0)")
 return @{step=$step; sites=$sites; data="$f.$data"; done="$f.$done"; motion="$f.$motion"; motionSize="$f.$motionSize"}
}

function Read-ReplayRows([string]$data) {
 $count = [int](Inspect-Value "$data.yDim")
 if (!$count) { return }
 if ($count -gt 30000) { throw 'LIMIT' }
 $rows = [Collections.Generic.List[string]]::new()
 for ($i=1; $i -le $count; $i+=50) {
  Check-Deadline
  $last = [Math]::Min($i+49,$count)
  $chunk = [string]$plant.ExecuteSimTalk("-> string; var s:string := """"; for var k := $i to $last loop s := to_str(s,$data[1,k],""~"") next; return s")
  $lines = $chunk.Split('~')
  if ($lines.Count -ne $last-$i+2 -or $lines[-1]) { throw 'REPLAY_INCOMPLETE' }
  for ($k=0; $k -lt $lines.Count-1; $k++) { $rows.Add($lines[$k]) }
 }
 return $rows.ToArray()
}

function Read-MaterialReplay($recorder,$elapsed=$request.seconds) {
 if ((Get-PlantValue $recorder.done)+0.001 -lt $elapsed) { throw 'REPLAY_INCOMPLETE' }
 $rows = @(Read-ReplayRows $recorder.data)
 if (!$rows.Count) { return }
 $result = @{ step=$recorder.step; sites=@($recorder.sites | ForEach-Object { @{frameId=$_.frameId;objectId=$_.objectId} }); rows=$rows }
 if ($request.acceptsDynamics) {
  try {
   $size = Get-PlantValue $recorder.motionSize
   if ($size -lt 0) { throw 'LIMIT' }
   if ($size -gt 0) { $result.motion = @(Read-ReplayRows $recorder.motion) }
  } catch { $warnings.Add('移动对象位姿未采集完整，保留工位记录。') }
 }
 # Private, temporary data. The worker resolves non-public MU identities to
 # scope-local numeric IDs before returning any result to the backend.
 return $result
}
