[CmdletBinding()]
param(
 [Parameter(Mandatory)][string] $Source,
 [Parameter(Mandatory)][string] $OutputFile,
 [switch] $SkipTopology,
 [switch] $SkipLabels,
 [switch] $PreviewCopy,
 [switch] $IncludeOrders,
 [string] $ProgId = 'Tecnomatix.PlantSimulation.RemoteControl.26.6'
)
. (Join-Path $PSScriptRoot 'plant-runtime.ps1')
$script:includeVisualFrames=$true

function Inspect-Parameters([string]$ref, [string]$type, [bool]$canRun) {
 foreach ($key in @(Get-PlantAttributes $type)) {
  $unit = switch($key) { 'Length' {'m'} 'Speed' {'m/s'} 'Number' {''} 'Capacity' {''} default {'s'} }
  $distribution = if ($unit -eq 's') { Get-PlantValue "$ref.$key.Type" }
  $editable = $false
  if ($distribution -and $distribution -notin @('Const','Konst','Void')) {
   # A sample is not the configured duration.
   $value = "分布 $distribution"
   $unit = ''
  } else {
   $current = Get-PlantValue "$ref.$key"
   if (Test-PlantNumber $current) {
    $value = ([double]$current).ToString('R',$ci)
    # A write of the old value cannot establish whether a new value works.
    $editable = $canRun -and (Test-PlantCandidate $type $key $current $distribution)
   } else {
    $value = Inspect-Value "$ref.$key"
    if ($unit -eq 's' -and $value -and $value.Contains(':')) { $unit='' }
   }
  }
  if (!$value -or $value -eq 'VOID' -or $value.Length -gt 128) { continue }
  [ordered]@{key=$key;value=$value;unit=$unit;editable=$editable}
 }
}

function Add-Vector($item, [string]$key, [string]$expression) {
 $xyz = Inspect-Value $expression
 if ($xyz -match '^\[\s*[-+0-9.eE]+,\s*[-+0-9.eE]+,\s*[-+0-9.eE]+\s*\]$') {
  try {
   $vector = [double[]]($xyz | ConvertFrom-Json)
   if ($vector.Count -eq 3 -and !($vector | Where-Object { [double]::IsNaN($_) -or [double]::IsInfinity($_) })) {
    $item[$key] = $vector
   }
  } catch { $script:optionalErrors++ }
 }
}

# Use Plant object references, not labels or spatial proximity. A successor can
# point into a different frame even if a local device has the same name.
$lineTypes = $flowTypes | Where-Object { $_ -notin @('EventController','WorkerPool','Workplace','FootPath','AGVPool') }
$script:successorCount = 0
function Inspect-Topology($frame) {
 $nodes = [Collections.Generic.List[object]]::new()
 $edges = [Collections.Generic.List[object]]::new()
 $byPath = @{}
 $members = @{}
 foreach ($node in $frame.nodes) {
  if ($node.t -notin $lineTypes) { continue }
  $ref = "$($frame.ref).node($($node.i))"
  $xy = Inspect-Value "$ref.XPos,`"|`",$ref.YPos"
  if ($xy -notmatch '^(-?\d+)\|(-?\d+)$') { continue }
  $x = 0; $y = 0
  if (![int]::TryParse($Matches[1],[ref]$x) -or ![int]::TryParse($Matches[2],[ref]$y)) { continue }
  $id = "n$($node.i)"
  $nodes.Add([ordered]@{id=$id;x=$x;y=$y})
  $members[$id] = $ref
  $path = Inspect-Value $ref
  if (!$path) { continue }
  if ($byPath.ContainsKey($path)) { $byPath[$path] = $null } else { $byPath[$path] = $id }
 }
 foreach ($n in $nodes) {
  $ref = $members[$n.id]
  $count = 0
  if (![int]::TryParse((Inspect-Value "$ref.NumSucc"),[ref]$count) -or $count -lt 1) { continue }
  if ($count -gt (100000 - $script:successorCount)) { throw 'LIMIT' }
  $script:successorCount += $count
  $seen = @{}
  for ($i = 1; $i -le $count; $i++) {
   $path = Inspect-Value "$ref.succ($i)"
   if (!$path) { continue }
   $to = $byPath[$path]
   if (!$to -or $seen.ContainsKey($to)) { continue }
   # Only generated integer references enter this expression, never a model string.
   if ((Inspect-Value "$ref.succ($i) = $($members[$to])") -ne 'true') { continue }
   $seen[$to] = $true
   $edges.Add([ordered]@{from=$n.id;to=$to})
  }
 }
 return [ordered]@{nodes=$nodes.ToArray(); edges=$edges.ToArray()}
}

# Read saved display choices from Plant. Never interpolate an object or group
# name from the upload into SimTalk. An unreadable list means "keep all".
function Read-GraphicsMask([string]$ref,[bool]$internal) {
 $query="$ref._3D.GraphicGroupNames,`"|`",$ref._3D.VisibleGraphicGroups"
 if ($internal) { $query += ",`"|`",$ref._3D.InternalGraphicGroups" }
 $raw = Inspect-Value $query
 if (!$raw -or $raw.Length -gt 8192) { return }
 $parts=$raw.Split('|')
 if ($parts.Length -ne (2+[int]$internal) -or $parts -notmatch '^\[.*\]$') { return }
 try {
  # Wrap arrays so Windows PowerShell 5.1 does not nest the string arrays.
  $sets=ConvertFrom-Json -InputObject ('{"sets":[' + ($parts -join ',') + ']}')
  $groups=$sets.sets[0]
  $visible=$sets.sets[1]
  if (!$groups.Count -or $groups.Count -gt 256) { return }
  if ($internal) { $inside=$sets.sets[2] }
  $bits=foreach ($group in $groups) {
   if (($group -cin $visible) -and (!$internal -or $group -cin $inside)) { '1' } else { '0' }
  }
  $mask=$bits -join ''
  if ($mask.Contains('0')) { return $mask }
 } catch { $script:optionalErrors++ }
}

# Read labels separately: free text may contain the node-list delimiters.
# A label is for display only. Keep Name and the indexed reference unchanged.
function Get-DeviceLabel([string]$ref) {
 $value = Get-PlantValue "$ref.Label"
 if ($value -isnot [string]) { return }
 $label = ($value -replace '[\s\p{Cc}]+',' ').Trim()
 if (!$label -or $label -eq 'VOID') { return }
 if ($label.Length -gt 256) {
  $length = if ([char]::IsHighSurrogate($label[255])) { 255 } else { 256 }
  $label = $label.Substring(0,$length).TrimEnd()
 }
 return $label
}

# Private rendering metadata. COM uses local bounds and angle (degrees), axis.
# Keep it out of device parameters, the catalog API and the simulation inputs.
function Read-Visual($obj, [string]$ref) {
 $data = @{}
 $type = $obj.type
 $panel = $type -in @('Comment','Display','Variable','Button','DropDownList','Checkbox')
 $shape = $type -in @('Track','TwoLaneTrack','FootPath','Line','Conveyor','Pipe','Turntable','Turnplate','AngularConverter','Converter')
 $query = "$ref._3D.Position,""|"" ,$ref._3D.Rotation,""|"" ,$ref._3D.Scale"
 if ($panel -or $shape -or $type -in @('Store','Interface')) {
  $query += ",""|"" ,$ref._3D.BoundingBoxMin,""|"" ,$ref._3D.BoundingBoxMax"
 }
 $values = (Inspect-Value $query).Split('|')
 $keys = @('position','rotation','scale','min','max')
 for ($i=0;$i -lt [Math]::Min($keys.Count,$values.Count);$i++) {
  if ($values[$i] -notmatch '^\[[-+0-9.eE, ]{1,160}\]$') { continue }
  try {
   $v = [double[]]($values[$i] | ConvertFrom-Json)
   if ($v.Count -ne (3+[int]($i -eq 1))) { continue }
   if ($i -eq 0) { $obj['position']=$v; continue }
   if (($i -eq 1 -and $v[0] -eq 0) -or ($i -eq 2 -and $v[0] -eq 1 -and $v[1] -eq 1 -and $v[2] -eq 1)) { continue }
   $data[$keys[$i]]=$v
  } catch { $script:optionalErrors++ }
 }
 if (!$obj.Contains('position')) { Add-Vector $obj 'position' "$ref._3D.Position" }
 if (!$obj.Contains('position')) { return }
 if ($panel) {
  $text = switch ($type) {
   'Comment' { Inspect-Value "$ref.Text" }
   'Button' { Inspect-Value "$ref.Caption" }
   'Checkbox' { Inspect-Value "$ref.Caption" }
   default { Inspect-Value "strCopy(to_str($ref.Value),1,256)" }
  }
  if ($text -and $text -ne 'VOID') {
   $length=[Math]::Min(2048,$text.Length)
   if ([char]::IsHighSurrogate($text[$length-1])) { $length-- }
   $data['text'] = $text.Substring(0,$length)
  }
  foreach ($key in @('Color','BackgroundColor')) {
   $color=Inspect-Value "$ref.$key"
   if ($color -match '^\d{1,8}$') { $data[$key]=[int]$color }
  }
  if ((Inspect-Value "$ref.Transparent") -eq 'true') { $data['transparent']=$true }
 } elseif ($shape) {
  foreach ($key in @('Width','BaseHeight')) {
   $value=Inspect-Value "$ref._3D.$key"
   if ($value -match '^-?\d+(\.\d+)?$') { $data[$key]=[double]$value }
  }
 } elseif ($type -eq 'Store') {
  foreach ($key in @('XDim','YDim')) {
   $value=Inspect-Value "$ref.$key"
   if ($value -match '^\d{1,5}$') { $data[$key]=[int]$value }
  }
 }
 if ($data.Count) { return $data }
}

function Export-Frame($frame) {
 $visibility=@{}
 $visuals=@{}
 $objects = @(foreach ($node in $frame.nodes) {
  $ref = "$($frame.ref).node($($node.i))"
  $obj = [ordered]@{
   id="n$($node.i)"; name=$node.name; type=$node.t
   parameters=@(if (!$PreviewCopy) { Inspect-Parameters $ref $node.t ([bool]$frame.controllerId) })
  }
  # The SMT order table controls the source count at Init. A numeric override would be discarded.
  if ($frame.path -cmatch '^\.模型\.SMT_Orders\.line[12]$' -and $node.t -eq 'Source' -and $node.name -ceq '上板机') {
   foreach ($p in $obj.parameters) {
    if ($p.key -eq 'Number') { $p.value='由排产表控制'; $p.editable=$false }
   }
  }
  if (!$PreviewCopy -and !$SkipLabels) {
   $label = Get-DeviceLabel $ref
   if ($label) { $obj['label'] = $label }
  }
  $visual = Read-Visual $obj $ref
  if ($visual) { $visuals[$obj.id]=$visual }
  if ($obj.Contains('position') -and $node.t -ne 'Frame') {
   $mask=Read-GraphicsMask $ref $false
   if ($mask) { $visibility[$obj.id]=$mask }
  }
  $obj
 })
 $item = [ordered]@{
  id=$frame.id; name=$frame.name; path=$frame.path
  controller=[bool]$frame.eventNode; objects=$objects
 }
 if (!$SkipTopology) { $item['topology'] = Inspect-Topology $frame }
 if ($frame.parentId) { $item['parentId'] = $frame.parentId }
 $ref = $frame.ref
 $mask=Read-GraphicsMask $ref $true
 if ($mask) { $visibility['root']=$mask }
 if ($visibility.Count) { $item['graphicMasks']=$visibility }
 if ($visuals.Count) { $item['visuals']=$visuals }
 Add-Vector $item 'position' "$ref._3D.Position"
 # These view settings are inputs to the GLB writer only. They are not device parameters.
 $ground = [ordered]@{}
 foreach ($key in @('ShowBasePlate','ShowGrid')) {
  $flag = Inspect-Value "$ref._3D.$key"
  if ($flag -in @('true','false')) { $ground[$key] = $flag -eq 'true' }
 }
 Add-Vector $ground 'min' "$ref._3D.BoundingBoxMin"
 Add-Vector $ground 'max' "$ref._3D.BoundingBoxMax"
 if ($ground.Count) { $item['ground'] = $ground }
 return $item
}

if ($IncludeOrders -and !$PreviewCopy) {
 . (Join-Path $PSScriptRoot 'orders.ps1')
 $script:catalogOrderTables=[Collections.Generic.List[string]]::new()
}
Invoke-PlantTask {
 if ($PreviewCopy) {
  # Only Plant may construct missing 3D representations. Save the new scene in
  # this task's private directory, before any parameter probes. No simulation.
  $target = [IO.Path]::Combine([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($OutputFile)), 'preview.spp')
  if ($target -ieq $Source -or (Test-Path -LiteralPath $target)) { throw 'INVALID_REQUEST' }
  $null = $plant.SaveModel($target)
  if (!(Test-Path -LiteralPath $target -PathType Leaf)) { throw 'INSPECT_ERROR' }
 }
 $manifest=[ordered]@{frames=@(foreach ($frame in $frames) { Export-Frame $frame })}
 if ($PreviewCopy) { $manifest['previewCopy']=$true }
 if ($IncludeOrders -and !$PreviewCopy) { $manifest['orderSources'] = @(Get-PlantOrderSources) }
 # Trust only the installation next to the isolated Plant process.
 $exe=(Get-Process -Id $instance -ErrorAction SilentlyContinue).Path
 if ($exe -and $exe -match '^[A-Za-z]:\\') {
  $library=Join-Path (Split-Path -Parent $exe) 'BasicObjects'
  if (Test-Path -LiteralPath $library -PathType Container) { $manifest['basicObjects']=$library }
 }
 $manifest
} 'INSPECT_ERROR' ([bool]$PreviewCopy)
