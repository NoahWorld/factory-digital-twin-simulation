# Offline controller checks. All Plant calls are captured in memory.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'controller.ps1')

$eventNode = @{i=1; t='EventController'; name='Clock'}
$station = @{i=2; t='Station'; name='Mill'}
$scope = @{ref='basis.node(8).node(1)'; path='.ClientPath'; nodes=@($eventNode); eventNode=$eventNode}
if (!(Test-EmptyController $scope)) { throw 'Expected a lone controller' }
foreach ($other in @(
 @{nodes=@(); eventNode=$eventNode}
 @{nodes=@($eventNode); eventNode=$null}
 @{nodes=@($station); eventNode=$eventNode}
 @{nodes=@($eventNode,$station); eventNode=$eventNode}
 @{nodes=@($eventNode,@{t='Frame'}); eventNode=$eventNode}
)) {
 if (Test-EmptyController $other) { throw "Unexpected empty scope $(ConvertTo-Json $other -Compress)" }
}

$request = @{seconds=3600; frames=@(@{path='.ClientPath'; ref='ClientRef'})}
$plant = [pscustomobject]@{calls=@(); reply=$true}
$plant | Add-Member -MemberType ScriptMethod -Name ExecuteSimTalk -Value {
 param([string]$code)
 $this.calls += $code
 return $this.reply
}
$null = Add-EndEvent $scope
$program = $plant.calls -join "`n"
if (!$program.Contains($scope.ref) -or $program -notmatch '\.executeIn\(3600\)' -or
    $program -match 'ClientPath|ClientRef|\bSimTime\s*[:+*/-]?=') {
 throw "Unexpected end event code $program"
}

$plant.calls = @()
$plant.reply = $false
$output = @(Repair-PlantTools)
if ($output.Count -or !$plant.calls.Count -or ($plant.calls -match 'loadObjectAs')) {
 throw 'Missing tool libraries should only be probed'
}
# The only permitted reload is for a tool with confirmed invalid syntax.
# No Plant installation is required for these checks.
& {
 $instance = $PID
 function Test-Path([string]$LiteralPath,[string]$PathType) {
  return $LiteralPath.EndsWith('\Libraries\Tools\Experiment.lib') -and $PathType -eq 'Leaf'
 }
 $plant = [pscustomobject]@{broken=$false; canRepair=$true; loads=0}
 $plant | Add-Member -MemberType ScriptMethod -Name ExecuteSimTalk -Value {
  param([string]$code)
  if ($code.Contains('getLibraryInfo')) { return $true }
  if ($code.Contains('HasSyntaxError')) { return $this.broken -and $code.Contains('callback') }
  if ($code.Contains('loadObjectAs') -and $code.Contains('Experiment.lib')) {
   $this.loads++
   if ($this.canRepair) { $this.broken = $false }
   return '.Tools.ExperimentManager'
  }
  throw 'Unexpected command'
 }
 if (@(Repair-PlantTools).Count -or $plant.loads) { throw 'A valid library was reloaded' }
 $plant.broken = $true
 $updated = @(Repair-PlantTools)
 if ($updated.Count -ne 1 -or $updated[0] -ne 'ExperimentManager' -or $plant.loads -ne 1) {
  throw 'Expected only the incompatible library to be reloaded'
 }
 $plant.broken = $true
 $plant.canRepair = $false
 try { $null = Repair-PlantTools; throw 'Accepted an invalid replacement' }
 catch { if ($_.Exception.Message -ne 'MODEL_LOAD') { throw } }
}
Write-Output 'Passed controller, end event and tool library checks.'
