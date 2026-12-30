# Adapter for jobs persisted before BehaviorProgram. The worker has validated
# the legacy wire format. All jobs now use the same SimTalk generator.
function Convert-LegacyFlow($flow) {
 $frame=$flow.frameId
 $src=@{frameId=$frame;objectId=$flow.objectId}
 $dest=@{frameId=$frame;objectId=$flow.outletId}
 $nodes=@(@{kind='root';parent=0;children=@(2)})
 $slots=@()
 if($flow.steps[0].kind -ceq 'waitCount'){
  $slots=@(
   ($dest + @{kind='count';value=0})
   ($src + @{kind='Number';value=0})
  )
  $nodes+=@(
   @{kind='sequence';parent=1;children=@(3,4)}
   @{kind='condition';parent=2;children=@();slot=1;op='>=';until=$true;value=$flow.value}
   @{kind='set';parent=2;children=@();slot=2;value=0}
  )
 }else{
  $nodes+=@{kind='repeat';value=$flow.value;parent=1;children=@(3)}
  $nodes+=@{kind='sequence';parent=2;children=@(4..(3+$flow.steps.Count))}
  foreach($step in $flow.steps){
   $node=@{kind=$step.kind;parent=3;children=@()}
   switch -CaseSensitive ($step.kind){
    'feedOne' { $nodes+=($node + $src) }
    'waitExit' { $nodes+=($node + $dest) }
    'wait' { $nodes+=($node + @{value=$step.value}) }
    default {throw 'INVALID_REQUEST'}
   }
  }
 }
 return @{frameId=$frame;nodes=$nodes;slots=$slots}
}
