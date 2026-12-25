# Only a controller with no other nodes (including child Frames) is empty.
function Test-EmptyController($scope) {
 return ($null -ne $scope.eventNode -and $scope.nodes.Count -eq 1 -and $scope.nodes[0].t -eq 'EventController')
}

# With no scheduled work Plant can run out of events before End. Schedule one
# no-op on the disposable Frame. Never set SimTime or relax the end check.
function Add-EndEvent($scope) {
 $id = 'TwinEnd'+[guid]::NewGuid().ToString('N').Substring(0,12)
 $sec = [int]$request.seconds
 $null = $plant.ExecuteSimTalk(@"
var f:object := $($scope.ref)
f.createAttr("$id","method")
f.&$id.Program := "return"
f.&$id.executeIn($sec)
"@)
}

# Inspect method syntax without invoking the methods. Other releases can omit
# an optional tool or method. Only a positive syntax error triggers a reload.
function Get-ToolSyntaxError([string]$expr) {
 try {
  $bad = $plant.ExecuteSimTalk("-> boolean; var msg:string; var line:integer; return $expr.HasSyntaxError(msg,line)")
  if ($bad -is [bool]) { return $bad }
 } catch { return $null }
}

function Repair-PlantTools {
 $tools = @(
  @{name='GAWizard'; file='GAWizard.lib'; methods=@(
   'str_to_obj(".Tools.GAWizard.GAWizard.resetGA")'
  )},
  @{name='ExperimentManager'; file='Experiment.lib'; methods=@(
   'str_to_obj(".Tools.ExperimentManager.ExperimentManager.resetWizard")',
   'str_to_obj(".Tools.ExperimentManager.ExperimentManager.Dialog.Dialog").getAttribute("callback")'
  )}
 )
 foreach ($tool in $tools) {
  $name = $tool.name
  try {
   $isLibrary = $plant.ExecuteSimTalk(@"
-> boolean
var lib:object := str_to_obj(".Tools.$name")
if lib = void then return false end
var nm,v:string
return lib.getLibraryInfo(nm,v)
"@)
  } catch { continue }
  if ($isLibrary -isnot [bool] -or !$isLibrary) { continue }
  $present = @()
  $broken = $false
  foreach ($method in $tool.methods) {
   $bad = Get-ToolSyntaxError $method
   if ($null -ne $bad) { $present += $method }
   if ($bad) { $broken = $true }
  }
  if (!$broken) { continue }

  # Never use a filename supplied by the upload or by model metadata.
  try {
   $install = Split-Path -Parent (Get-Process -Id $instance).Path
   $path = Join-Path $install "Libraries\Tools\$($tool.file)"
   if ($path -match '[\r\n"]' -or !(Test-Path -LiteralPath $path -PathType Leaf)) { throw 'MODEL_LOAD' }
   $loaded = $plant.ExecuteSimTalk("-> string; var obj:object := basis.loadObjectAs(""$path"","""",true,true); return to_str(obj)")
   if ($loaded -ine ".Tools.$name") { throw 'MODEL_LOAD' }
   foreach ($method in $present) {
    if ((Get-ToolSyntaxError $method) -ne $false) { throw 'MODEL_LOAD' }
   }
  } catch { throw 'MODEL_LOAD' }
  $name
 }
}
