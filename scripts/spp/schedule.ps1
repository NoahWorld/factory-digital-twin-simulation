# Only the generated two-line workshop uses this contract.
function Read-SmtNumber($address) {
 $v=Get-PlantValue $address
 if (!(Test-PlantNumber $v) -or $v -lt 0) { throw 'INCOMPLETE' }
 return $v
}

function Get-SmtProductCount {
 # Previously imported workshops used twenty products.
 $rows=Inspect-Value '.模型.SMT_Orders.排产表.Ydim'
 if ($rows -notin @('3','20')) {throw 'STALE_MODEL'}
 return [int]$rows
}

function Read-SmtReport($scope) {
 $productCount=Get-SmtProductCount
 foreach ($line in 1,2) {
  $l=".模型.SMT_Orders.line$line"
  $frame=$frames | Where-Object { $_.parentId -ceq $scope.id -and $_.path -ceq $l }
  if (!$frame) { throw 'STALE_MODEL' }
  if ($request.frameId -notin @('all',$scope.id,$frame.id)) { continue }
  $products=@(foreach ($p in 1..$productCount) {
   $planned=Read-SmtNumber "$l.上料计划表[2,$p]"
   if (!$planned) {continue}
   [ordered]@{
    product=$p;planned=$planned;fed=(Read-SmtNumber "$l.上料计划表[3,$p]")
    good=(Read-SmtNumber "$l.CP[2,$p]");rejected=(Read-SmtNumber "$l.CP[3,$p]")
    printRejects=(Read-SmtNumber "$l.上料计划表[5,$p]")
    placementRejects=(Read-SmtNumber "$l.上料计划表[7,$p]")
   }
  })
  $count=Read-SmtNumber "$l.工位统计.Ydim"
  if ($count -ne @($frame.nodes | Where-Object t -eq 'Station').Count) {throw 'INCOMPLETE'}
  $stations=@(foreach ($i in 1..$count) {
   $name=Inspect-Value "$l.工位统计[1,$i]"
   $station=$frame.nodes | Where-Object { $_.t -eq 'Station' -and $_.name -ceq $name }
   if (!$station) {throw 'STALE_MODEL'}
   $row=[ordered]@{objectId="n$($station.i)"}
   $col=1
   foreach ($key in 'working','waiting','blocking','pausing','stopped','count'){
    $col++
    $row[$key]=[Math]::Round([double](Read-SmtNumber "$l.工位统计[$col,$i]"),4)
   }
   $row['count']=[int]$row['count']
   $row
  })
  [ordered]@{frameId=$frame.id;products=$products;stations=$stations}
 }
}

# Only installed on the disposable copy of a scheduled workshop.
function Start-SmtClock {
 $root='.模型.SMT_Orders'
 $null=$plant.ExecuteSimTalk("$root.createAttr(""TwinCompleted"",""real"")")
 $finish=if($request.untilComplete){'f.事件控制器.stop'}else{''}
 $suffix=@"

var f:object:=$root
for var rowIdx:=1 to f.排产表.YDim
 if f.完工统计[2,rowIdx]<f.排产表[2,rowIdx] or f.完工统计[3,rowIdx]<f.排产表[3,rowIdx]
  return
 end
next
f.TwinCompleted:=time_to_num(f.事件控制器.SimTime)
$finish
"@
 foreach($i in 1,2){
  $method="str_to_obj(`"$root.line$i.登记完工统计`")"
  $null=$plant.SetValue("$root.CodeText",$suffix.Replace("`r",''))
  $null=$plant.ExecuteSimTalk("$method.Program:=$method.Program+$root.CodeText")
  if($plant.ExecuteSimTalk("-> boolean; return $method.hasSyntaxError")){throw 'STALE_MODEL'}
 }
 $null=$plant.SetValue("$root.CodeText",'')
}

function Set-SmtSchedule($scope) {
 $root='.模型.SMT_Orders'
 if ($scope.path -cne $root -or $scope.id -cne $request.frameId -or
     $request.schedule -isnot [array] -or $request.schedule.Count -gt 40 -or
     $request.program -or $request.flow -or ($request.changes | Where-Object key -eq 'Number')) { throw 'INVALID_REQUEST' }
 $mode=$scope.nodes | Where-Object { $_.t -eq 'DataTable' -and $_.name -ceq '执行模式' }
 if ($mode) {
  $value=[int]($request.smtTarget -eq $true)
  $null=$plant.SetValue("$root.执行模式[1,1]",$value)
  if ((Get-PlantValue "$root.执行模式[1,1]") -ne $value) {throw 'PARAMETER_OVERRIDDEN'}
 } elseif ($request.smtTarget) {throw 'STALE_MODEL'}
 $table="$root.排产表"
 $productCount=Get-SmtProductCount
 if ((Inspect-Value "$table.Xdim") -ne '3') { throw 'STALE_MODEL' }
 $cells=@{}
 foreach ($item in $request.schedule) {
  foreach ($v in @($item.product,$item.line,$item.quantity)) {
   if (!(Test-PlantNumber $v) -or $v -lt 1 -or $v -gt 1000000 -or [int]$v -ne $v) { throw 'INVALID_REQUEST' }
  }
  $p=[int]$item.product; $line=[int]$item.line
  if ($line -gt 2 -or $p -gt $productCount -or $cells.ContainsKey("$line/$p")) { throw 'INVALID_REQUEST' }
  $cells["$line/$p"]=[int]$item.quantity
 }
 foreach ($p in 1..$productCount) {
  if ((Inspect-Value "$table[1,$p]") -cne "A$p") { throw 'STALE_MODEL' }
 }
 foreach ($line in 1,2) {
  $col=$line+1
  if ((Inspect-Value "$table[$col,0]") -cne "line$line") { throw 'STALE_MODEL' }
  foreach ($p in 1..$productCount) {
   $null=$plant.SetValue("$table[$col,$p]",[int]$cells["$line/$p"])
  }
 }
 Confirm-SmtSchedule -BeforeStart
 if ($request.trackCompletion -or $request.untilComplete) { Start-SmtClock }
}

function Confirm-SmtSchedule([switch]$BeforeStart) {
 $productCount=Get-SmtProductCount
 $root='.模型.SMT_Orders'
 foreach ($line in 1,2) {
  $sum=0; $finished=0
  foreach ($p in 1..$productCount) {
   $item=$request.schedule | Where-Object { $_.line -eq $line -and $_.product -eq $p }
   $qty=[int]$item.quantity
   if ((Get-PlantValue "$root.排产表[$($line+1),$p]") -ne $qty) { throw 'PARAMETER_OVERRIDDEN' }
   $sum+=$qty
   if (!$BeforeStart) {
    $done=Get-PlantValue "$root.完工统计[$($line+1),$p]"
    if (!(Test-PlantNumber $done) -or $done -lt 0 -or $done -gt $qty) { throw 'INCOMPLETE' }
    if ($request.smtTarget) {
     $l="$root.line$line"
     $bad=Read-SmtNumber "$l.CP[3,$p]"
     $inputQty=Read-SmtNumber "$l.上料计划表[3,$p]"
     if ((Read-SmtNumber "$l.CP[5,$p]") -ne $bad -or $inputQty -gt ($qty+$bad) -or $inputQty -lt ($done+$bad)) {throw 'INCOMPLETE'}
    }
    $finished+=$done
   }
  }
  if ($BeforeStart) { continue }
  if ((Get-PlantValue "$root.line$line.下板机.statNumIn") -ne $finished) { throw 'INCOMPLETE' }
  $source="$root.line$line.上板机"
  $fed=Get-PlantValue "$source.statNumIn"
  if ((Get-PlantValue "$source.Number") -ne $sum -or !(Test-PlantNumber $fed) -or $fed -gt $sum) {
   throw 'PARAMETER_OVERRIDDEN'
  }
 }
}
