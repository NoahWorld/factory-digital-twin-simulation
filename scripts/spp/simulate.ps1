[CmdletBinding()]
param(
 [Parameter(Mandatory)][string] $Source,
 [Parameter(Mandatory)][string] $OutputFile,
 [Parameter(Mandatory)][string] $RequestFile,
 [string] $ProgId = 'Tecnomatix.PlantSimulation.RemoteControl.26.6'
)
. (Join-Path $PSScriptRoot 'plant-runtime.ps1')
. (Join-Path $PSScriptRoot 'recipe.ps1')
. (Join-Path $PSScriptRoot 'schedule.ps1')
. (Join-Path $PSScriptRoot 'controller.ps1')
. (Join-Path $PSScriptRoot 'behavior-flow.ps1')
. (Join-Path $PSScriptRoot 'behavior-program.ps1')

function Read-SimulationRequest {
 try {
  $file = Get-Item -LiteralPath $RequestFile
  if ($file.Length -gt 18MB) { throw 'LIMIT' }
  $q = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
  if ($q.frameId -isnot [string] -or $q.frameId -cnotmatch '^(all|f[1-9][0-9]{0,8})$' -or
      !(Test-PlantNumber $q.seconds) -or $q.seconds -lt 1 -or $q.seconds -gt 86400 -or
      [int]$q.seconds -ne $q.seconds -or $q.changes -isnot [array] -or $q.changes.Count -gt 500 -or
      $q.frames -isnot [array] -or !$q.frames.Count -or $q.frames.Count -gt 256) {
   throw 'INVALID_REQUEST'
  }
  return $q
 } catch {
  [Console]::Error.WriteLine('SPP:INVALID_REQUEST')
  exit 1
 }
}

function Test-Descendant($frame, [string]$ancestorId) {
 while ($frame) {
  if ($frame.id -ceq $ancestorId) { return $true }
  if (!$frame.parentId) { break }
  $frame = $byId[$frame.parentId]
 }
 return $false
}

function Get-ControllerScopes {
 if ($request.frameId -ceq 'all') {
  $templates = 0
  $nested = 0
  foreach ($frame in $frames) {
   if (!$frame.controllerId) { $templates++; continue }
   if (!$frame.eventNode) { continue }
   if ($frame.parentId -and $byId[$frame.parentId].controllerId) { $nested++; continue }
   $frame
  }
  if ($templates) { $warnings.Add("$templates 个框架没有可用的事件控制器，未作为独立仿真运行。") }
  if ($nested) { $warnings.Add("$nested 个内嵌事件控制器随上级场景运行，不重复单独启动。") }
  return
 }
 $selected = $byId[$request.frameId]
 if (!$selected) { throw 'INVALID_REQUEST' }
 if (!$selected.controllerId) { throw 'NO_CONTROLLER' }
 if ($selected.controllerId -ne $selected.id) {
  $warnings.Add('所选子框架没有独立事件控制器，已联动上级场景。仅列出所选子树内的出口。')
 }
 $byId[$selected.controllerId]
}

# Do not execute an object path supplied by the browser, stored manifest or job.
# Rebuild indices from the immutable SPP copy, then compare identities.
function Confirm-Manifest {
 if ($frames.Count -ne $request.frames.Count) { throw 'STALE_MODEL' }
 foreach ($row in $request.frames) {
  $frame = $byId[$row.id]
  if (!$frame -or $manifest.ContainsKey($row.id) -or $frame.path -cne $row.path -or
      $frame.name -cne $row.name -or [string]$row.parentId -cne [string]$frame.parentId -or
      $row.controller -isnot [bool] -or $row.controller -ne [bool]$frame.eventNode -or
      $row.objects.Count -ne $frame.nodes.Count) { throw 'STALE_MODEL' }
  $objects = @{}
  foreach ($obj in $row.objects) {
   if ($objects.ContainsKey($obj.id)) { throw 'STALE_MODEL' }
   $objects[$obj.id] = $obj
  }
  foreach ($node in $frame.nodes) {
   $obj = $objects["n$($node.i)"]
   if (!$obj -or $node.name -cne $obj.name -or $node.t -cne $obj.type) { throw 'STALE_MODEL' }
  }
  $manifest[$frame.id] = $objects
 }
}

function Get-ValidatedChanges {
 $seen = @{}
 foreach ($c in $request.changes) {
  if ($c.frameId -isnot [string] -or $c.frameId -cnotmatch '^f[1-9][0-9]{0,8}$' -or
      $c.objectId -isnot [string] -or $c.objectId -cnotmatch '^n[1-9][0-9]{0,8}$' -or
      $c.key -isnot [string] -or !(Test-PlantParameter $c.key $c.value)) { throw 'INVALID_REQUEST' }
  $frame = $byId[$c.frameId]
  if (!$frame -or !$frame.controllerId -or
      ($request.frameId -cne 'all' -and !(Test-Descendant $frame $request.frameId))) { throw 'INVALID_REQUEST' }
  $obj = $manifest[$frame.id][$c.objectId]
  if (!$obj -or $c.key -cnotin @(Get-PlantAttributes $obj.type)) { throw 'PARAMETER_REJECTED' }
  $parameter = @($obj.parameters | Where-Object { $_.key -ceq $c.key })
  $id = "$($frame.id)/$($obj.id)/$($c.key)"
  # The old editable flag was a best-effort probe, not an access grant.
  if ($seen[$id] -or $parameter.Count -ne 1 -or !(Test-ManifestNumber $parameter[0].value)) {
   throw 'PARAMETER_REJECTED'
  }
  $seen[$id] = $true
  $index = [int]$obj.id.Substring(1)
  [pscustomobject]@{
   frame=$frame; ref="$($frame.ref).node($index)"; key=$c.key
   obj=$obj; value=[double]$c.value
  }
 }
}

function Assert-Identity([string]$ref, [string]$name, [string]$type) {
 if ((Inspect-Value "$ref.name") -cne $name -or
     (Inspect-Value "$ref.internalClassType") -cne $type) { throw 'STALE_MODEL' }
}

function Set-Change($change) {
 $ref = $change.ref
 $obj = $change.obj
 $key = $change.key
 Assert-Identity $ref $obj.name $obj.type
 $distribution = if ($key -in @('ProcTime','SetupTime','Interval')) { Get-PlantValue "$ref.$key.Type" }
 if ($distribution -and $distribution -notin @('Const','Konst')) { throw 'PARAMETER_REJECTED' }
 $old = Get-PlantValue "$ref.$key"
 if (!(Test-PlantCandidate $obj.type $key $old $distribution) -or
     !(Write-PlantNumber $ref $key $change.value)) { throw 'PARAMETER_REJECTED' }
}

function Assert-ChangesApplied($edits) {
 foreach ($change in $edits) {
  Assert-Identity $change.ref $change.obj.name $change.obj.type
  if (!(Test-PlantNumberWritten $change.ref $change.key $change.value)) { throw 'PARAMETER_OVERRIDDEN' }
 }
}

function Read-DrainOutputs($scope) {
 foreach ($frame in $frames) {
  if (!(Test-Descendant $frame $scope.id) -or
      ($request.frameId -cne 'all' -and !(Test-Descendant $frame $request.frameId))) { continue }
  foreach ($node in $frame.nodes) {
   if ($node.t -ne 'Drain') { continue }
   $ref = "$($frame.ref).node($($node.i))"
   Assert-Identity $ref $node.name $node.t
   $count = Get-PlantValue "$ref.statNumIn"
   if (!(Test-PlantNumber $count) -or $count -lt 0 -or [long]$count -ne $count) { throw 'INCOMPLETE' }
   [ordered]@{frameId=$frame.id; objectId="n$($node.i)"; count=[long]$count}
  }
 }
}

function Invoke-Controller($scope) {
 # The COM run commands require an absolute Frame name, not an expression.
 # Use only the name read back from the current model. All other accesses use
 # generated numeric indices. No request string becomes SimTalk.
 $path = Inspect-Value $scope.ref
 if ($path -cne $scope.path -or $path -notmatch '^\.[\p{L}\p{N}_]+(\.[\p{L}\p{N}_]+)*$') { throw 'STALE_MODEL' }
 $null = $plant.ResetSimulation($path)
 $eventRef = "$($scope.ref).node($($scope.eventNode.i))"
 Assert-Identity $eventRef $scope.eventNode.name 'EventController'
 $null = $plant.SetValue("$eventRef.RealTime",$false)
 $null = $plant.SetValue("$eventRef.End",[double]$request.seconds)
 if ((Get-PlantValue "$eventRef.End") -ne $request.seconds) { throw 'INCOMPLETE' }
 $edits = @($changes | Where-Object { Test-Descendant $_.frame $scope.id })
 if ($request.schedule) { Set-SmtSchedule $scope }
 $inputs = @(Sync-RecipeInputs $edits)
 foreach ($change in $edits) { Set-Change $change }
 # A later edit can change a previously written property.
 Assert-ChangesApplied $edits

 $program=$request.program
 if ($request.flow) {
  if ($program) {throw 'INVALID_REQUEST'}
  $program=Convert-LegacyFlow $request.flow
 }
 $bt = Start-PlantProgram $scope $program $eventRef
 $empty = Test-EmptyController $scope
 if ($empty -or $scope.path -ceq '.模型.SMT_Orders') { Add-EndEvent $scope }
 $recorder = $null
 if (!$empty -and $request.acceptsReplay -is [bool] -and $request.acceptsReplay) {
  try { $recorder = Start-MaterialReplay $scope }
  catch { $warnings.Add("$($scope.id) 无法安装物料采样器，仅计算出口计数。") }
 }

 $observer = $null
 if (!$empty -and $enableDynamics) {
  try { $observer = Start-Dynamics $scope }
  catch { $warnings.Add("$($scope.id) 无法启动设备动态采样，保留其他试算数据。") }
 }
 $cursor = $null
 if ($enableLive) {
  $cursor = @{first=$true; data=0; motion=0; signals=0; next=0}
  $dir = [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($RequestFile))
  $cancelFile = Join-Path $dir 'stop.live'
  $clockFile = Join-Path $dir 'clock.live'
  $clock = $null
  $progressAt = $started.Elapsed.TotalSeconds
  $lastTime = -1
 } else { $null = $plant.StartSimulation($path,$true) }
 do {
  if ($enableLive -and [IO.File]::Exists($cancelFile)) {
   $null = $plant.StopSimulation()
   throw 'CANCELLED'
  }
  if ($started.Elapsed.TotalSeconds -gt $deadlineSeconds) {
   try { $null=$plant.StopSimulation() } catch {}
   throw 'TIMEOUT'
  }
  if ($plant.HasSimulationError()) { throw 'SIMULATION_ERROR' }
  if (!$enableLive) { Start-Sleep -Milliseconds 50; $running=$plant.IsSimulationRunning(); continue }
  if ($clock -and !$clock.paused -and !$plant.IsSimulationRunning()) {
   if (!$bt -or (Get-PlantValue $bt.command) -ne 1 -or !$request.managedClock) { break }
   $null=$plant.SetValue($bt.command,0)
   [Console]::Out.WriteLine("SPP-PAUSE $($clock.revision)")
   $clock.paused=$true
   $cursor.next=0
  }
  $command = Read-Clock $clockFile
  if (!$clock -or $clock.revision -lt $command.revision) {
   Set-LiveClock $eventRef $path $clock $command
   $clock = $command
   $cursor.next = 0
  }
  $running = $true
  if ($started.Elapsed.TotalMilliseconds -ge $cursor.next) {
   $cursor.next = $started.Elapsed.TotalMilliseconds + $(if ($clock.paused) {30000} else {220})
   $now = Get-PlantValue "$eventRef.SimTime"
   if ($clock.paused -or $now -gt $lastTime) { $progressAt = $started.Elapsed.TotalSeconds }
   if ($started.Elapsed.TotalSeconds - $progressAt -gt 220) { throw 'TIMEOUT' }
   $lastTime = $now
   Send-LiveDelta $cursor $scope $eventRef $recorder $observer
  }
  Start-Sleep -Milliseconds 50
 } while ($running)
 $time = Get-PlantValue "$eventRef.SimTime"
 $interrupted = $bt -and (Get-PlantValue $bt.command) -gt 0
 if (!$interrupted -and $inputs.Count -and (Test-PlantNumber $time) -and $time -eq 0) { throw 'RECIPE_STOPPED' }
 $completed=0
 if ($request.schedule -and ($request.trackCompletion -or $request.untilComplete)) {
  $completed=Read-SmtNumber '.模型.SMT_Orders.TwinCompleted'
  if ($completed -gt $time+0.0001) {throw 'INCOMPLETE'}
 }
 $early=$request.untilComplete -and $completed -gt 0 -and [math]::Abs($completed-$time) -lt 0.0001
 if ($early) {
  # EventController.stop does not call EndSim. Collect station counters at this same instant.
  $null=$plant.ExecuteSimTalk('.模型.SMT_Orders.EndSim')
  $completed=$time
 }
 if (!(Test-PlantNumber $time) -or ($time -ne $request.seconds -and !$interrupted -and !$early)) { throw 'INCOMPLETE' }
 if ($bt) { Confirm-PlantProgram $bt $program $edits }
 else { Assert-ChangesApplied $edits }
 foreach ($entry in $inputs) {
  if (!(Test-RecipeNumber (Get-PlantValue $entry.address) $entry.value)) { throw 'PARAMETER_OVERRIDDEN' }
 }
 if ($inputs.Count) {
  $warnings.Add("$($scope.id) 已在仿真副本中同步 $($inputs.Count) 项初始化配方，并核对配方和设备参数。")
 }
 if ($request.schedule) { Confirm-SmtSchedule }
 $outputs = @(Read-DrainOutputs $scope)
 if ($empty) { $warnings.Add("$($scope.id) 仅包含事件控制器，没有设备或出口，不计入产量。") }
 elseif (!$outputs.Count) { $warnings.Add("$($scope.id) 所选范围没有 Drain 出口，无法给出独立产量。") }
 $result = [ordered]@{frameId=$scope.id;seconds=$time;outputs=$outputs}
 if ($request.acceptsSmtReport -eq $true -and !$interrupted -and $scope.path -ceq '.模型.SMT_Orders' -and
     ($scope.nodes | Where-Object { $_.t -eq 'DataTable' -and $_.name -ceq '产能瓶颈分析' })) {
  $result.smtLines = @(Read-SmtReport $scope)
  if ($completed -gt 0) {
   if ($result.smtLines.products | Where-Object { $_.good -ne $_.planned }) {throw 'INCOMPLETE'}
   $result.completedAt=[math]::Min([double]$completed,[double]$time)
  }
 }
 # A deliberate stop does not have a complete playback timeline.
 if ($interrupted -and $time -lt $request.seconds) {return $result}
 if ($recorder) {
  try {
   $samples = Read-MaterialReplay $recorder $time
   if ($samples) {
    # Reserve the rest of the 16 MiB response for outlets and warnings.
    $bytes = [Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject $samples -Depth 5 -Compress))
    if ($bytes -gt $sampleBudget.bytes) { throw 'LIMIT' }
    $sampleBudget.bytes -= $bytes
    $result.samples = $samples
   }
   else { $warnings.Add("$($scope.id) 未采集到物料过站，无法回放。") }
  } catch { $warnings.Add("$($scope.id) 物料采样未完成或超过限制，保留出口计数。") }
 }
 if ($observer) {
  try {
   $values = Read-Dynamics $observer $time
   if ($values) {
    $bytes = [Text.Encoding]::UTF8.GetByteCount((ConvertTo-Json -InputObject $values -Depth 6 -Compress))
    if ($bytes -gt $sampleBudget.bytes) { throw 'LIMIT' }
    $sampleBudget.bytes -= $bytes
    $result.signals = $values
   }
  } catch { $warnings.Add("$($scope.id) 设备动态未采集完整或超过限制，保留其他试算数据。") }
 }
 $result
}

$request = Read-SimulationRequest
# A frame containing only non-flow objects could not occur in a legacy
# manifest. Recreate the corresponding enumeration, then verify every object.
foreach ($candidate in $request.frames) {
 if (!($candidate.objects | Where-Object { $_.type -in $flowTypes } | Select-Object -First 1)) {
  $script:includeVisualFrames=$true
  break
 }
}
$enableDynamics = $request.acceptsDynamics -is [bool] -and $request.acceptsDynamics
if ($enableDynamics -or ($request.acceptsReplay -is [bool] -and $request.acceptsReplay)) {
 . (Join-Path $PSScriptRoot 'replay.ps1')
}
if ($enableDynamics) { . (Join-Path $PSScriptRoot 'dynamics.ps1') }
$enableLive = $request.live -is [bool] -and $request.live
if ($enableLive) { $deadlineSeconds = 259200; . (Join-Path $PSScriptRoot 'live.ps1') }
Invoke-PlantTask {
 $byId = @{}
 $manifest = @{}
 $warnings = [Collections.Generic.List[string]]::new()
 $sampleBudget = @{bytes=8MB}
 foreach ($f in $frames) { $byId[$f.id] = $f }
 Confirm-Manifest
 $controllers = @(Get-ControllerScopes)
 if (!$controllers.Count) { throw 'NO_CONTROLLER' }
 $changes = @(Get-ValidatedChanges)
 $repaired = @{}
 $scopes = @(for ($i=0; $i -lt $controllers.Count; $i++) {
  # Prevent class changes or model globals from leaking across independent runs.
  if ($i -gt 0) {
   $null = $plant.CloseModel()
   Open-PlantCopy
  }
  # Each controller gets a fresh load, including the original embedded libraries.
  foreach ($lib in @(Repair-PlantTools)) {
   if (!$repaired[$lib]) {
    $repaired[$lib] = $true
    $warnings.Add("检测到旧版 $lib 方法语法错误，已在仿真副本中加载本机 Plant 工具库并复检通过。")
   }
  }
  Invoke-Controller $controllers[$i]
 })
 [ordered]@{scopes=$scopes;warnings=$warnings.ToArray()}
} 'SIMULATION_ERROR' $enableDynamics
