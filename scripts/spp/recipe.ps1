# A narrowly defined data dependency, never a SimTalk interpreter. Only
# literal same-frame cells and a single, unmodified numeric local qualify.
function Get-RecipeLinks([string]$program) {
 $links = @{}
 if (!$program -or $program.Length -gt 131072 -or $program.Contains('/*')) { return $links }
 $id = '[\p{L}_][\p{L}\p{Nd}_]*'
 $cell = "^(?<table>$id)\s*\[\s*(?<col>[1-9][0-9]{0,5})\s*,\s*(?<row>[1-9][0-9]{0,5})\s*\]$"
 $local = @{}
 $seen = @{}
 $duplicate = @{}
 $dependencies = @{}
 $depth = 0
 $delayed = $false
 foreach ($line in ($program -split '\r?\n')) {
  # Never interpret assignments inside comments or string literals.
  $s = ($line -split '--|//',2)[0].Trim().TrimEnd(';').Trim()
  if (!$s) { continue }
  # Multiple statements on one line, compound assignment and mutation of
  # table cells require a full parser. Keep the original checked write path.
  if ($s.Length -gt 4096 -or $s -match ';|\]\s*:=|\+\+') { return @{} }
  # '/=' is also SimTalk's inequality operator inside a condition.
  if ($s -match "^$id(?:\s*\.\s*$id)?\s*[+*/-]=") { return @{} }
  if ($s -match '^(end|next|until)\b') {
   $depth--
   if ($depth -lt 0) { return @{} }
   continue
  }
  if ($s -match '^(if|for|while|repeat|switch|loop)\b') { $depth++ }
  if ($s -match '^(wait|waituntil|stopuntil)\b') { $delayed = $true }
  if ($s -notmatch ':=') { continue }

  $isLocal = $false
  $integer = $false
  if ($s -match "^var\s+($id)\s*:\s*(integer|real|time)\s*:=\s*(.+)$") {
   $name=$Matches[1]; $integer=$Matches[2] -eq 'integer'; $rhs=$Matches[3]; $isLocal=$true
  } elseif ($s -match "^($id)\s*\.\s*($id)\s*:=\s*(.+)$") {
   $name=$Matches[1]+'.'+$Matches[2]; $rhs=$Matches[3]
  } elseif ($s -match "^($id)\s*:=") {
   $duplicate[$Matches[1]]=$true
   continue
  } else { continue }
  if ($seen[$name]) { $duplicate[$name]=$true }
  $seen[$name]=$true
  if ($depth -or $delayed) { continue }
  if (!$isLocal -and $local.ContainsKey($rhs)) {
   $links[$name]=$local[$rhs]
   $dependencies[$name]=$rhs
   continue
  }
  if ($rhs -match '^str_to_num\s*\(\s*(.+?)\s*\)$') { $rhs=$Matches[1] }
  if ($rhs -notmatch $cell) { continue }
  $source=@{table=$Matches.table; col=[int]$Matches.col; row=[int]$Matches.row; integer=$integer}
  if ($isLocal) { $local[$name]=$source }
  else { $links[$name]=$source }
 }
 if ($depth) { return @{} }
 foreach ($key in @($links.Keys)) {
  if ($duplicate[$key] -or ($dependencies[$key] -and $duplicate[$dependencies[$key]])) { $links.Remove($key) }
 }
 return $links
}

function Test-RecipeNumber($value,[double]$expected) {
 if ($value -is [string]) {
  if (!(Test-ManifestNumber $value)) { return $false }
  $value=[double]::Parse($value,$ci)
 }
 return (Test-PlantNumber $value) -and [Math]::Abs([double]$value-$expected) -le 0.0000001
}

function Sync-RecipeInputs($edits) {
 # Resolve all links before writing. No uploaded path, identifier, expression
 # or string value is inserted into executable code or a COM address.
 $plan=@{}
 $owners=@{}
 $index=@{}
 foreach ($change in $edits) {
  $frame=$change.frame
  if (!$index.ContainsKey($frame.id)) {
   $links=@{}
   $methods=@($frame.nodes | Where-Object { $_.t -eq 'Method' -and $_.name -eq 'Init' })
   if ($methods.Count -eq 1) {
    $method="$($frame.ref).node($($methods[0].i))"
    $links=Get-RecipeLinks (Inspect-Value "$method.program")
   }
   $index[$frame.id]=$links
   foreach ($item in $links.Values) {
    $owner="$($frame.id)/$($item.table)/$($item.col)/$($item.row)"
    $owners[$owner]++
   }
  }
  $link=$index[$frame.id]["$($change.obj.name).$($change.key)"]
  if (!$link) { continue }
  $table=@($frame.nodes | Where-Object { $_.t -eq 'DataTable' -and $_.name -eq $link.table })
  if ($table.Count -ne 1) { continue }
  $target="$($frame.ref).node($($table[0].i))"
  Assert-Identity $target $table[0].name 'DataTable'
  Assert-Identity $change.ref $change.obj.name $change.obj.type
  $address="$target[$($link.col),$($link.row)]"
  $current=Get-PlantValue "$($change.ref).$($change.key)"
  $cell=Get-PlantValue $address
  if (!(Test-PlantNumber $current) -or !(Test-RecipeNumber $cell $current)) { continue }
  if ($link.integer -and $change.value -ne [Math]::Floor($change.value)) { throw 'RECIPE_INTEGER' }
  $key="$($frame.id)/$($link.table)/$($link.col)/$($link.row)"
  if (!$plan.ContainsKey($key)) {
   $plan[$key]=@{address=$address; value=$change.value; asText=($cell -is [string]); count=0}
  }
  if ($plan[$key].value -ne $change.value) { throw 'RECIPE_SHARED' }
  $plan[$key].count++
 }
 foreach ($key in $plan.Keys) {
  $inputCell=$plan[$key]
  if ($inputCell.count -ne $owners[$key]) { throw 'RECIPE_SHARED' }
  $number=$inputCell.value
  if ($inputCell.asText) { $number=$number.ToString('R',$ci) }
  try { $null=$plant.SetValue($inputCell.address,$number) } catch { throw 'PARAMETER_REJECTED' }
  if (!(Test-RecipeNumber (Get-PlantValue $inputCell.address) $inputCell.value)) { throw 'PARAMETER_REJECTED' }
  $inputCell
 }
}
