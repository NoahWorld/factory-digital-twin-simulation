# Offline Windows PowerShell checks. No COM, file writes or platform calls.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'replay.ps1')
. (Join-Path $PSScriptRoot 'dynamics.ps1')

foreach ($duration in @(1,90,600,3600,28800,86400)) {
 foreach ($n in @(601,999,1000,1050,1151,1200,2500)) {
  $step=Get-PlantSamplingStep $duration $n
  if ($step -lt 1 -or [Math]::Ceiling($duration/$step)*$n -gt 50000) { throw 'Material budget exceeded' }
  if ($n -gt 1200) { continue }
  $step=Get-PlantSamplingStep $duration $n -Dynamics
  if ($step -lt 1 -or [Math]::Ceiling($duration/$step)*$n -gt 120000) { throw 'Dynamics budget exceeded' }
 }
}
if ((Get-PlantSamplingStep 90 1050) -ne 2 -or (Get-PlantSamplingStep 90 1051 -Dynamics) -ne 1) { throw 'C8 sampling mismatch' }
if ((Get-PlantSamplingStep 600 600) -ne 1 -or (Get-PlantSamplingStep 600 600 -Dynamics) -ne 1) { throw 'Existing small scope changed' }

$stationTypes=@('Station')
$request=@{frameId='all'}
$frame=@{id='f1';ref='basis.node(9)';nodes=@(1..1200|ForEach-Object { @{i=$_;t='Station'} })}
$frames=@($frame)
$warnings=[Collections.Generic.List[string]]::new()
function Test-Descendant { return $true }
function Inspect-Value([string]$expr) {
 if ($expr.EndsWith('._3D.Position')) { return '[0,0,0]' }
 if ($expr.Contains('.StatNumIn')) { return '0,false,false,false,false,false,false' }
 throw 'Unexpected property access'
}
$sites=@(Get-DynamicSites $frame)
if ($sites.Count -ne 1200 -or $warnings.Count -or $sites[1199].site.objectId -ne 'n1200' -or $sites[1199].mode -ne 2) {
 throw 'Expected 1200 full state/count observations'
}
$frame.nodes+=@{i=1201;t='Station'}
if (@(Get-DynamicSites $frame).Count -ne 1200 -or $warnings.Count -ne 1) { throw 'No site limit or warning' }
Write-Output 'Passed C8 scope, fallback and budget checks.'
