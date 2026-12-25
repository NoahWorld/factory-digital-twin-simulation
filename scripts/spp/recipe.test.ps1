# Offline checks for the SimTalk subset used to locate table-backed parameters.
# Run with powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\recipe.test.ps1
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'recipe.ps1')

function Assert-RecipeLinks([string]$caseName, [string]$program, [hashtable]$expected) {
 $actual = Get-RecipeLinks $program
 if ($actual -isnot [hashtable] -or $actual.Count -ne $expected.Count) {
  throw "$caseName - expected $($expected.Count) links, got $(ConvertTo-Json -InputObject $actual -Compress)"
 }
 foreach ($key in $expected.Keys) {
  $table, $col, $row, $integer = $expected[$key]
  $link = $actual[$key]
  if (!$actual.ContainsKey($key) -or $link.table -ine $table -or
      $link.col -ne $col -or $link.row -ne $row -or
      $link.integer -isnot [bool] -or $link.integer -ne $integer) {
   throw "$caseName - unexpected binding for $key $(ConvertTo-Json -InputObject $link -Compress)"
  }
 }
}

# An unrelated validation branch between declaration and use must not hide a link.
$program = @'
-- a comment containing Mill.ProcTime := Settings[9,9]
var speed: integer := str_to_num(Plan[2,1])
var dwell:real := Config[2,2]
if speed < 1
    return
end
Mill.ProcTime := speed
Press.ProcTime := dwell
Oven.ProcTime := str_to_num(Plan[2,3])
'@
Assert-RecipeLinks 'direct and typed intermediate values' $program @{
 'MILL.proctime' = @('Plan', 2, 1, $true)
 'press.PROCTIME' = @('Config', 2, 2, $false)
 'oven.ProcTime' = @('Plan', 2, 3, $false)
}

$program = @'
for var i := 1 to 3
    var n:real := Config[2,i]
    if to_str(n) /= Config[2,i]
        return
    end
next
var cycle_1:time := Timing[3,12]
钻床.ProcTime := CYCLE_1 -- one-to-one
Queue_2.Capacity := Limits[12, 3];
'@
Assert-RecipeLinks 'distinct cells and case insensitive use' $program @{
 '钻床.PROCTIME' = @('Timing', 3, 12, $false)
 'queue_2.capacity' = @('Limits', 12, 3, $false)
}

$rejected = [ordered]@{
 'empty program' = ''
 'large program' = ('Mill.ProcTime := Plan[2,1]' + "`n" + (' ' * 131073))
 'block comment' = "/*`nMill.ProcTime := Plan[2,1]`n*/"
 'zero column' = 'Mill.ProcTime := Plan[0,1]'
 'excessive row' = 'Mill.ProcTime := Plan[2,1234567]'
 'after a delay' = "wait 1`nMill.ProcTime := Plan[2,1]"
 'conditional override' = "Mill.ProcTime := Plan[2,1]`nif enabled`n Mill.ProcTime := 1`nend"
 'malformed branch' = "Mill.ProcTime := Plan[2,1]`nif enabled`n return"
 'redeclared variable' = "var speed:real := Plan[2,1]`nvar speed:real := Config[2,1]`nMill.ProcTime := speed"
 'comment only' = '-- Mill.ProcTime := Plan[2,1]'
 'string literal' = 'var note:string := "Mill.ProcTime := Plan[2,1]"'
 'unknown variable' = 'Mill.ProcTime := speed'
 'computed duration' = 'Mill.ProcTime := str_to_num(Plan[2,1]) * 2'
 'computed variable' = "var speed:real := Plan[2,1] + 1`nMill.ProcTime := speed"
 'dynamic row' = 'Mill.ProcTime := str_to_num(Plan[2,i])'
 'dynamic column' = 'Mill.ProcTime := Plan[col,1]'
 'nested table path' = 'Mill.ProcTime := OtherFrame.Plan[2,1]'
 'conditional assignment' = "if enabled`n Mill.ProcTime := Plan[2,1]`nend"
 'conditional source' = "if enabled`n var speed:real := Plan[2,1]`nend`nMill.ProcTime := speed"
 'two candidate cells' = "Mill.ProcTime := Plan[2,1]`nmill.ProcTime := Plan[2,2]"
 'overwritten device value' = "Mill.ProcTime := Plan[2,1]`nMill.ProcTime := 7"
 'incremented variable' = "var speed:real := Plan[2,1]`nspeed += 1`nMill.ProcTime := speed"
 'incremented device' = "Mill.ProcTime := Plan[2,1]`nMill.ProcTime += 1"
 'written input cell' = "Plan[2,1] := 7`nMill.ProcTime := Plan[2,1]"
 'second statement on same line' = "Mill.ProcTime := Plan[2,1]`nvar id:integer := 1; Mill.ProcTime := 7"
 'overwritten variable' = "var speed:real := Plan[2,1]`nspeed := 7`nMill.ProcTime := speed"
}
foreach ($caseName in $rejected.Keys) {
 Assert-RecipeLinks $caseName $rejected[$caseName] @{}
}


# Keep all COM interactions in memory. Addresses outside this fixture are errors.
$ci = [Globalization.CultureInfo]::InvariantCulture
function Test-ManifestNumber($text) {
 $number = 0.0
 return [double]::TryParse($text, [Globalization.NumberStyles]::Float, $ci, [ref]$number)
}
function Test-PlantNumber($value) { return $value -is [double] -or $value -is [int] }
function Inspect-Value([string]$expr) {
 if ($expr -cne 'Root.node(1).program') { throw "Unexpected method reference $expr" }
 return $plant.program
}
function Assert-Identity([string]$ref, [string]$name, [string]$type) {
 $identities = @{'Root.node(2)'='Plan/DataTable'; 'Root.node(3)'='Mill/Station'; 'Root.node(4)'='Press/Station'}
 if ($identities[$ref] -cne "$name/$type") { throw "Unexpected reference $ref" }
}
function Get-PlantValue([string]$expr) {
 if (!$plant.values.ContainsKey($expr)) { throw "Unexpected read $expr" }
 return $plant.values[$expr]
}

function Assert-RecipeSync {
 param([string]$caseName, [string]$program, $cell, [double[]]$requested, $expected,
       [string]$failure = '', [switch]$ignoreWrite)
 $cellAddress = 'Root.node(2)[2,1]'
 $frame = @{ id='f1'; ref='Root'; nodes=@(
  @{i=1; t='Method'; name='Init'}
  @{i=2; t='DataTable'; name='Plan'}
  @{i=3; t='Station'; name='Mill'}
  @{i=4; t='Station'; name='Press'}
 ) }
 $plant = [pscustomobject]@{
  program=$program; cellAddress=$cellAddress; writes=0; ignoreWrite=$ignoreWrite
  values=@{$cellAddress=$cell; 'Root.node(3).ProcTime'=40; 'Root.node(4).ProcTime'=40}
 }
 $plant | Add-Member -MemberType ScriptMethod -Name SetValue -Value {
  param($address, $number)
  if ($address -cne $this.cellAddress) { throw "Unexpected write $address" }
  $this.writes++
  if (!$this.ignoreWrite) { $this.values[$address]=$number }
 }
 $edits = for ($i=0; $i -lt $requested.Count; $i++) {
  $device = $frame.nodes[$i+2]
  @{frame=$frame; ref="Root.node($($device.i))"; key='ProcTime'; value=$requested[$i]
    obj=@{name=$device.name; type=$device.t}}
 }
 $errorCode = ''
 $result = @()
 try { $result = @(Sync-RecipeInputs $edits) } catch { $errorCode=$_.Exception.Message }
 if ($errorCode -cne $failure) { throw "$caseName - expected '$failure', got '$errorCode'" }
 if ($null -eq $expected) {
  if ($result.Count -or $plant.writes -ne [int]$ignoreWrite.IsPresent) { throw "$caseName - unexpected write or result" }
 } else {
  $written = $plant.values[$cellAddress]
  if ($result.Count -ne 1 -or $result[0].address -cne $cellAddress -or $plant.writes -ne 1 -or
      $written.GetType() -ne $expected.GetType() -or $written -cne $expected) {
   throw "$caseName - expected one verified write of '$expected', got '$written'"
  }
 }
}

$typed = "var speed:integer := str_to_num(Plan[2,1])`nMill.ProcTime := speed"
$direct = 'Mill.ProcTime := Plan[2,1]'
$shared = "$direct`nPress.ProcTime := Plan[2,1]"
Assert-RecipeSync 'preserve text' $typed '40' 15 '15'
Assert-RecipeSync 'preserve numeric cell' $direct 40 15.5 15.5
Assert-RecipeSync 'integer required' $typed '40' 15.5 $null 'RECIPE_INTEGER'
Assert-RecipeSync 'unmatched baseline' $direct 41 15 $null
Assert-RecipeSync 'invalid cell' $typed 'unknown' 15 $null
Assert-RecipeSync 'missing table' 'Mill.ProcTime := Missing[2,1]' 40 15 $null
Assert-RecipeSync 'partial shared edit' $shared 40 15 $null 'RECIPE_SHARED'
Assert-RecipeSync 'conflicting edits' $shared 40 @(15,20) $null 'RECIPE_SHARED'
Assert-RecipeSync 'one shared write' $shared 40 @(15,15) 15.0
Assert-RecipeSync 'readback mismatch' $direct 40 15 $null 'PARAMETER_REJECTED' -ignoreWrite
Write-Output "Passed $($rejected.Count + 2) link checks and 10 mock COM checks."
