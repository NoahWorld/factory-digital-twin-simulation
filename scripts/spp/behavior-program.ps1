# Native Plant program compiler. Only validated numbers, local object references
# and fixed tokens become source. Labels, user messages and variable names never do.
function Format-BtNumber($number) {
 if (!(Test-PlantNumber $number) -or [Math]::Abs([double]$number) -gt 1e12) { throw 'INVALID_REQUEST' }
 ([double]$number).ToString('0.#################',$ci)
}

function Get-BtRef($item,$expected) {
 $fr=$byId[$item.frameId]
 if (!$fr -or !(Test-Descendant $fr $scope.id) -or
   ($request.frameId -cne 'all' -and !(Test-Descendant $fr $request.frameId)) -or
   $item.objectId -cnotmatch '^n[1-9][0-9]{0,8}$') { throw 'INVALID_REQUEST' }
 $dev=$manifest[$fr.id][$item.objectId]
 if (!$dev -or ($expected -and $expected -cne $dev.type)) { throw 'INVALID_REQUEST' }
 $addr="$($fr.ref).node($([int]$item.objectId.Substring(1)))"
 Assert-Identity $addr $dev.name $dev.type
 $addr
}

# Each invocation has an epoch. Closing a race, a timeout or a failed parallel
# invalidates the outstanding wakes of its entire contiguous preorder range.
function Invoke-BtChild([int]$child) {
 if ($child -le 0 -or $child -gt $nodes.Count) {throw 'INVALID_REQUEST'}
 @"
$s[1,$child] += 1
$s[2,$child] := 0
$s[3,$child] := $s[3,pc]
f.$($tag)Q += 1
self.executeIn(0,$child,$s[1,$child],0)
"@
}

function Convert-BtAssignment($n,$v,[int]$slot) {
 $num=Format-BtNumber $n.value
 if ($v.kind -ceq 'count') {throw 'INVALID_REQUEST'}
 $expr=if ($n.kind -ceq 'add') { "$($v.read) + ($num)" } else { $num }
 "amount := $expr"
 "if abs(amount) > 1000000000000 then $fault end"
 if ($v.kind -cin @('pause','stop')) {
  "if amount = 1 then $command := $(if($v.kind -ceq 'pause'){1}else{2}) end"
 } elseif ($v.kind -cne 'local') {
  $attr=$v.kind
  $address=$v.address
  $min=if ($attr -ceq 'Number') {'-1'} else {'0'}
  "if amount < $min or amount > 1000000 then $fault end"
  if ($attr -cin @('Capacity','Number')) { "if amount /= round(amount) then $fault end" }
  if ($attr -cin @('Length','Speed','Capacity')) { "if amount <= 0 then $fault end" }
  if ($attr -ceq 'Number') {
   "if amount = 0"
   " $address.Stopped := true"
   "else"
   " if $address.Number /= amount then $address.Number := round(amount) end"
   # A manually metered source remains closed between permits. A quantity
   # change adjusts the limit, it must not also release an untracked part.
   if (!$sources[$address]) { " $address.Stopped := false" }
   "end"
  } else {
   "$address.$attr := $(if($attr -ceq 'Capacity'){'round(amount)'}else{'amount'})"
   "if abs($address.$attr - amount) > 0.0000001 then $fault end"
  }
  "$s[5,$slot] := true"
 }
 "$s[4,$slot] := amount"
}

function Convert-BtEnter($n,[int]$idx) {
 $kind=$n.kind
 if ($kind -cin @('add','set','guard','condition','device')) {
  $slot=[int]$n.slot
  if ($slot -lt 1 -or $slot -gt $vars.Count) {throw 'INVALID_REQUEST'}
  $v=$vars[$slot-1]
 }
 if ($kind -cin @('condition','guard')) {
  $op=@{'=='='=';'!='='/=';'>'='>';'>='='>=';'<'='<';'<='='<='}[[string]$n.op]
  if (!$op) {throw 'INVALID_REQUEST'}
  $test="$($v.read) $op $(Format-BtNumber $n.value)"
  if ($n.until) {
   if ($v.kind -cne 'count') {throw 'INVALID_REQUEST'}
   # Occupancy transitions are observable even on instantaneous Drains.
   @"
obj := $($v.address)
while not ($test) loop
 waituntil obj.occupied
 $check
 if not ($test)
  waituntil not obj.occupied
  $check
 end
end
"@
  }
  "ok := $test"
  if ($kind -ceq 'guard') { "if ok"; Invoke-BtChild $n.children[0]; "return"; "end" }
 } elseif ($kind -cin @('root','sequence','selector','repeat','retry','invert','alwaysSuccess','subtree','timeout')) {
  if ($kind -ceq 'timeout') { "self.executeIn($(Format-BtNumber $n.value),pc,epoch,1)" }
  Invoke-BtChild $n.children[0]
  "return"
 } elseif ($kind -cin @('parallel','race')) {
  foreach ($child in $n.children) { Invoke-BtChild $child }
  "return"
 } elseif ($kind -cin @('set','add')) {
  Convert-BtAssignment $n $v $slot
 } elseif ($kind -cin @('wait','device')) {
  if ($kind -ceq 'device') { "amount := $($v.read)" } else { "amount := $(Format-BtNumber $n.value)" }
  "if amount < 0 or amount > 86400 then $fault end"
  "if amount > 0 then wait amount end"
  $check
 } elseif ($kind -ceq 'feedOne') {
  $address=$feedRefs[$idx]
  $allowed=if ($meterLimits[$address]) { " and $s[4,$($meterLimits[$address])] /= 0" } else { "" }
  @"
obj := $address
if not (obj.Stopped$allowed)
 ok := false
else
 $s[6,pc] := obj
 obj.Stopped := false
 waituntil obj.occupied
 $check
 $s[3,pc] := obj.cont
 waituntil not obj.occupied
 $check
 obj.Stopped := true
 $s[6,pc] := void
end
"@
 } elseif ($kind -ceq 'waitExit') {
  $address=Get-BtRef $n 'Drain'
  @"
obj := $address
repeat
 waituntil obj.occupied
 $check
 if $s[3,pc] = void or obj.cont = $s[3,pc]
  exitloop
 end
 waituntil not obj.occupied
 $check
until false
waituntil not obj.occupied
$check
$s[3,pc] := void
"@
 } elseif ($kind -ceq 'failure') { 'ok := false' }
 elseif ($kind -ceq 'success') { 'ok := true' }
 elseif ($kind -ceq 'log') {
  "if $log.yDim < 100"
  " $log[1,$log.yDim+1] := pc"
  "end"
 } elseif ($kind -ceq 'pause') { "$command := 1" }
 elseif ($kind -ceq 'stop') { "$command := 2" }
 else {throw 'INVALID_REQUEST'}
}

# Completion continuations: only the parent decides how a child result propagates.
function Convert-BtReturn($n,[int]$idx) {
 $kind=$n.kind
 if ($kind -cin @('selector','sequence')) {
  if ($n.children.Count -eq 1) { "ok := ok"; return }
  $more=if($kind -ceq 'selector'){'not ok'}else{'ok'}
  "if $more and $s[2,pc] < $($n.children.Count)"
  " switch $s[2,pc]"
  for($k=1;$k -lt $n.children.Count;$k++){ " case $k"; Invoke-BtChild $n.children[$k] }
  " else"; "  return"; " end"; "return"; "end"
 } elseif ($kind -cin @('repeat','retry')) {
  $more=if ($kind -ceq 'retry'){'not ok'}else{'ok'}
  "if $more and $s[2,pc] < $([int]$n.value)"
  Invoke-BtChild $n.children[0]
  "return"; "end"
 } elseif ($kind -ceq 'parallel') {
  "if ok and $s[2,pc] < $($n.children.Count) then return end"
 } elseif ($kind -ceq 'invert') { "ok := not ok" }
 elseif ($kind -ceq 'alwaysSuccess') { "ok := true" }
 else { "ok := ok" }
}

function Start-PlantProgram($scope,$program,$eventRef) {
 if (!$program) {return}
 if (!(Test-Descendant $byId[$program.frameId] $scope.id)) {return}
 $nodes=$program.nodes
 if ($nodes -isnot [array] -or $nodes.Count -lt 2 -or $nodes.Count -gt 512 -or
    $program.slots -isnot [array] -or $program.slots.Count -gt 256) {throw 'INVALID_REQUEST'}
 $tag='TwinBt'+[guid]::NewGuid().ToString('N').Substring(0,12)
 $f=$scope.ref
 $s="f.$($tag)S"; $log="f.$($tag)L"; $command="f.$($tag)C"; $result="f.$($tag)R"
 $check="if $s[1,pc] /= epoch or $result /= 0 then return end"
 $fault="$result := -2; $eventRef.stop; return"
 $sources=@{}
 $feedRefs=@{}
 $meterLimits=@{}
 # Reserve each Source once, regardless of the order in which branches
 # reference it. Only the current permit owner can open it.
 for($i=1;$i -le $nodes.Count;$i++){
  if ($nodes[$i-1].kind -ceq 'feedOne') {
   $address=Get-BtRef $nodes[$i-1] 'Source'
   $sources[$address]=$true
   $feedRefs[$i]=$address
  }
 }
 $vars=@(for($i=0;$i -lt $program.slots.Count;$i++){
   $slot=$program.slots[$i]
   $attr=$slot.kind
   $address=$null
   $read="$s[4,$($i+1)]"
   if ($attr -ceq 'count') {
    $address=Get-BtRef $slot 'Drain'
    $read="$address.StatNumIn"
   } elseif ($attr -cnotin @('local','stop','pause')) {
    $address=Get-BtRef $slot $null
    $dev=$manifest[$slot.frameId][$slot.objectId]
    if ($attr -cnotin @(Get-PlantAttributes $dev.type)) {throw 'INVALID_REQUEST'}
    $dist=if ($attr -cin @('ProcTime','SetupTime','Interval')) {Get-PlantValue "$address.$attr.Type"}
    $actual=Get-PlantValue "$address.$attr"
    if (!(Test-PlantCandidate $dev.type $attr $actual $dist)) {throw 'PARAMETER_REJECTED'}
    $slot.value=$actual
    if ($attr -ceq 'Number') { $meterLimits[$address]=$i+1 }
    if ($attr -cne 'Number') { $read="$address.$attr" }
   }
   @{kind=$attr;address=$address;read=$read;value=$slot.value}
 })
 $ends=@(1..$nodes.Count)
 for($i=$nodes.Count;$i -gt 1;$i--){
  $parent=[int]$nodes[$i-1].parent
  if ($parent -lt 1 -or $parent -ge $i) {throw 'INVALID_REQUEST'}
  $ends[$parent-1]=[Math]::Max([int]$ends[$parent-1],[int]$ends[$i-1])
 }
 $init=for($i=1;$i -le $nodes.Count;$i++){
   "$s[7,$i] := $([int]$nodes[$i-1].parent)"
   if ($nodes[$i-1].kind -cin @('timeout','race','parallel')) { "$s[8,$i] := $($ends[$i-1])" }
 }
 $defaults=for($i=1;$i -le $vars.Count;$i++){ "$s[4,$i] := $(Format-BtNumber $vars[$i-1].value)" }
 $enter=for($i=1;$i -le $nodes.Count;$i++){
   "case $i"
   Convert-BtEnter $nodes[$i-1] $i
 }
 $leave=for($i=1;$i -le $nodes.Count;$i++){
   if($nodes[$i-1].children.Count){
    "case $i"
    Convert-BtReturn $nodes[$i-1] $i
   }
 }
 # Hold writable sources across zero-time startup so an initial Number := 0
 # takes effect before Plant generates its first part. Release untouched
 # sources when the initial queue drains, without advancing simulated time.
 $release=foreach($node in $nodes) {
  if ($node.kind -cnotin @('set','add')) {continue}
  $v=$vars[$node.slot-1]
  if ($v.kind -cne 'Number' -or $sources[$v.address] -or (Get-PlantValue "$($v.address).Stopped")) {continue}
  $null=$plant.SetValue("$($v.address).Stopped",$true)
  "if not $s[5,$([int]$node.slot)] then $($v.address).Stopped := false end"
 }
 $code=@"
param pc,epoch,alarm:integer
var f:object := $f
var obj:object
var ok:boolean := true
var amount:real
var parentNo:integer
if alarm = 3
 if f.$($tag)Q > 0
  self.executeIn(0,1,1,3)
 else
  $($release -join "`n")
  f.$($tag)Q := 0
 end
 return
end
if alarm = 0 then f.$($tag)Q -= 1 end
$check
if alarm = 1
 self.executeIn(0,pc,epoch,2)
 return
end
if alarm = 2
 ok := false
else
 f.$($tag)N += 1
 if f.$($tag)N > 50000 then $fault end
 switch pc
$($enter -join "`n")
 end
end
if $command > 0
 $eventRef.stop
 if $command = 2 then return end
end
while true loop
 $s[1,pc] += 1
 if $s[8,pc] > pc
  for var j := pc+1 to $s[8,pc]
   $s[1,j] += 1
   if $s[6,j] /= void
    obj := $s[6,j]
    obj.Stopped := true
    $s[6,j] := void
   end
  next
 end
 parentNo := $s[7,pc]
 if parentNo = 0
  if ok then $result := 1 else $result := -1 end
  return
 end
 $s[3,parentNo] := $s[3,pc]
 pc := parentNo
 $s[2,pc] += 1
 switch pc
$($leave -join "`n")
 end
end
"@
 $null=$plant.ExecuteSimTalk(@"
var f:object := $f
f.createAttr("$($tag)Run","method")
f.createAttr("$($tag)Text","string")
f.createAttr("$($tag)S","table")
f.createAttr("$($tag)L","table")
f.createAttr("$($tag)N","integer")
f.createAttr("$($tag)Q","integer")
f.$($tag)Q := 1
f.createAttr("$($tag)C","integer")
f.createAttr("$($tag)R","integer")
$log.setDataType(1,"integer")
$s.setDataType(1,"integer")
$s.setDataType(2,"integer")
$s.setDataType(3,"object")
$s.setDataType(4,"real")
$s.setDataType(5,"boolean")
$s.setDataType(6,"object")
$s.setDataType(7,"integer")
$s.setDataType(8,"integer")
$s[1,1] := 1
$($init -join "`n")
$($defaults -join "`n")
"@)
 $null=$plant.SetValue("$f.$($tag)Text",$code)
 $method="$f.&$($tag)Run"
 $null=$plant.ExecuteSimTalk("$method.Program := $f.$($tag)Text")
 $errorText=$plant.ExecuteSimTalk("-> string; var msg:string; var n:integer; if $method.HasSyntaxError(msg,n) then return to_str(n,"" "",msg) end; return """"")
 if ($errorText) { [Console]::Error.WriteLine("Compiler: $errorText"); throw 'SIMULATION_ERROR' }
 foreach($address in $sources.Keys){$null=$plant.SetValue("$address.Stopped",$true)}
 $null=$plant.ExecuteSimTalk("$method.executeIn(0,1,1,0)")
 if ($release) { $null=$plant.ExecuteSimTalk("$method.executeIn(0,1,1,3)") }
 return @{state="$f.$($tag)S";result="$f.$($tag)R";command="$f.$($tag)C";log="$f.$($tag)L";vars=$vars;steps="$f.$($tag)N"}
}

function Confirm-PlantProgram($bt,$program,$edits) {
 $outcome=Get-PlantValue $bt.result
 $num=Get-PlantValue $bt.steps
 if($outcome -eq -2 -or $num -lt 1){throw 'SIMULATION_ERROR'}
 $state=$bt.state
 $written=@{}
 for($i=1;$i -le $bt.vars.Count;$i++){
  $v=$bt.vars[$i-1]
  if (!$v.address -or $v.kind -ceq 'count' -or !$plant.ExecuteSimTalk("-> boolean; return $state[5,$i]")){continue}
  $path="$($v.address).$($v.kind)"
  $expected=$plant.ExecuteSimTalk("-> real; return $state[4,$i]")
  if($v.kind -ceq 'Number' -and $expected -eq 0){
   if(!(Get-PlantValue "$($v.address).Stopped")){throw 'PARAMETER_OVERRIDDEN'}
  }elseif(!(Test-PlantNumberWritten $v.address $v.kind $expected)){throw 'PARAMETER_OVERRIDDEN'}
  $written[$path]=$true
 }
 Assert-ChangesApplied @($edits|Where-Object {!$written["$($_.ref).$($_.key)"]})
 $command=Get-PlantValue $bt.command
 $text=if ($command -eq 1) {'按指令暂停'} elseif($command -eq 2) {'按指令结束'} elseif($outcome -eq 0){'到仿真终点时仍在等待'}elseif($outcome -eq 1){'执行成功'}else{'返回失败'}
 $warnings.Add("行为树 $text · 已执行 $num 个节点")
 $log=$bt.log
 $logs=$plant.ExecuteSimTalk("-> integer; return $log.yDim")
 for($i=1;$i -le $logs;$i++){
   $pc=$plant.ExecuteSimTalk("-> integer; return $log[1,$i]")
   $msg=([string]$program.nodes[$pc-1].message) -replace '[\x00-\x1f]',' '
   $warnings.Add("行为树日志 · "+$msg.Substring(0,[Math]::Min(1016,$msg.Length)))
 }
}
