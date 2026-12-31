# Plant Simulation 2606. The two lanes share one controller and product catalogue.
$initCode=[Collections.Generic.List[string]]::new()
$reportCode=[Collections.Generic.List[string]]::new()
$resetCode=[Collections.Generic.List[string]]::new()
$metrics=@('Working','Waiting','Blocking','Pausing','Stopped')
$labels=@('工作','等待','阻塞','暂停','停止')
function New-Table($parent,$name,$x,$y,$fields) {
 $code="var t:object:=.信息流.数据表.createObject($parent,$x,$y); t.name:=`"$name`"; t.ColumnIndex:=true; "
 $n=0
 foreach($field in $fields) {
  $n++
  $label,$kind=$field.Split('/')
  if (!$kind) {$kind='integer'}
  $code+="t.setDataType($n,`"$kind`"); t[$n,0]:=`"$label`"; "
 }
 Invoke-Statement $code
}
function New-WorkshopTables {
 Invoke-Statement "$f.事件控制器.StartDate:=str_to_datetime(`"2020-01-06 08:00:00`")"
 New-Table $f '执行模式' 850 60 @('0固定投料1良品目标')
 Invoke-Statement "$f.执行模式[1,1]:=0"
 New-Table $f '不良统计' 350 60 @('产品/string','一线不良','二线不良')
 New-Table $f '产能瓶颈分析' 460 60 @('指标/string','line1/real','line2/real')
 New-Table $f '瓶颈汇总' 590 60 @('产线/string','计划','投料','良品','不良','在制','工作最长工位/string','工作秒/real','良品每小时/real','良率/real','补料','良品缺口')
 New-Table $f '工艺配方' 700 60 @('产品/string','印刷/real','点胶/real','TX2i/real','TX2/real','回流总时长/real','AOI/real','SPI/real','一线印刷良率/real','一线贴片良率/real','二线印刷良率/real','二线贴片良率/real','启用点胶')
 Invoke-Statement @"
var t:object:=$f.工艺配方
for var i:=1 to $f.排产表.YDim
 t[1,i]:=to_str("A",i)
 t[2,i]:=20
 t[3,i]:=20
 t[4,i]:=35
 t[5,i]:=35
 t[6,i]:=25
 t[7,i]:=15
 t[8,i]:=15
 t[9,i]:=0.9
 t[10,i]:=0.99
 t[11,i]:=0.9
 t[12,i]:=0.99
 t[13,i]:=0
next
"@
 $title=@('印刷机','点胶启用时传送工位2','贴片机1','贴片机2','回流炉','AOI','SPI')
 $idx=0
 foreach($metric in $labels){
  foreach($stage in $title){$idx++;Invoke-Statement "$f.产能瓶颈分析[1,$idx]:=`"$stage${metric}时间`""}
  $idx++;Invoke-Statement "$f.产能瓶颈分析[1,$idx]:=`"${metric}时长最大值`""
 }
 foreach($label in @('计划总产量','下线良品总数','不良品总数')){
  $idx++;Invoke-Statement "$f.产能瓶颈分析[1,$idx]:=`"$label`""
 }
 Invoke-Statement @"
var t:object:=$f.产能瓶颈分析
for var i:=1 to $f.排产表.YDim
 t[1,41+3*i]:=to_str("A",i,"实际产量")
 t[1,42+3*i]:=to_str("A",i,"良品数量")
 t[1,43+3*i]:=to_str("A",i,"不良品数量")
next
"@
 $initCode.Add(@'
var t:object:=产能瓶颈分析
瓶颈汇总.delete
for var rowNo:=1 to 43+3*排产表.YDim
 t[2,rowNo]:=0
 t[3,rowNo]:=0
next
var qty:integer
var total:integer
for var i:=1 to 排产表.YDim
 完工统计[1,i]:=排产表[1,i]
 不良统计[1,i]:=排产表[1,i]
next
'@)
 $reportCode.Add(@'
var t:object:=产能瓶颈分析
var summary:object:=瓶颈汇总
var stats:object
var best:real
var good,bad:integer
var elapsed:time:=事件控制器.SimTime
var dispensing:boolean
'@)
}
function Add-Control($l,$name,$x,$y,$body) {
 Invoke-Statement "var m:object:=.信息流.node(1).createObject($l,$x,$y); m.name:=`"$name`""
 $null=$plant.SetValue("$f.CodeText",$body.Replace("`r",''))
 Invoke-Statement "str_to_obj(`"$l.$name`").Program:=$f.CodeText"
 if ($plant.ExecuteSimTalk("-> boolean; return str_to_obj(`"$l.$name`").hasSyntaxError")) {throw "Syntax error: $name / $body"}
}
function Set-Control($l,$device,$key,$method) {
 Invoke-Statement "$l.$device.${key}:=str_to_obj(`"$l.$method`")"
}
function New-ProductionLine([int]$line) {
 $l="$f.line$line"; $col=$line+1
 # Non-production objects and reject buffers face away from the central aisle.
 $side=if ($line -eq 1){-1}else{1}
 $y=$side*90
 New-Table $l '上料计划表' 80 $y @('产品/string','计划','已投料','印刷已检','印刷不良','贴片已检','贴片不良')
 New-Table $l 'CP' 175 $y @('产品/string','成品','不良品','在制','补料','良品缺口')
 New-Table $l '工位统计' 770 $y @('工位/string','工作秒/real','等待秒/real','阻塞秒/real','暂停秒/real','停止秒/real','通过数')
 Invoke-Statement @"
var l:object:=$l
var src:object:=.物料流.源.createObject(l,75,0)
src.name:="上板机"
src.Interval.Type:="Lognorm"
src.Interval.Mu:=2
src.Interval.Sigma:=3
src.Number:=$(@(20,16)[$line-1])
"@
 $stages=[ordered]@{LASER=7;传送工位=1;PRINTER=20;SPI=15;传送工位2=3;TX2i=35}
 if($line -eq 1){$stages['TX2']=35}
 $stages['人工检']=60
 $stages['传送人工检']=1
 foreach($i in 1..10){$stages[('REFLOWER1_'+$i.ToString('00'))]=2.5}
 $stages['AOI']=15
 $prev='上板机'; $x=75
 foreach($entry in $stages.GetEnumerator()){
  $name=$entry.Key
  $x+=65
  Invoke-Statement "var o:object:=.物料流.工位.createObject($l,$x,0); o.name:=`"$name`"; o.ProcTime:=$($entry.Value); .物料流.连接器.connect($l.$prev,o)"
  $prev=$name
 }
 $x+=65
 Invoke-Statement @"
var l:object:=$l
l.LASER.ProcTime.Type:="Lognorm"
l.LASER.ProcTime.Mu:=7
l.LASER.ProcTime.Sigma:=8
l.传送工位.ProcTime.Type:="Lognorm"
l.传送工位.ProcTime.Mu:=1
l.传送工位.ProcTime.Sigma:=2
var o:object:=.物料流.物料终结.createObject(l,$x,0)
o.name:="下板机"
o.ProcTime:=5
.物料流.连接器.connect(l.AOI,o)
var b:object:=.物料流.缓冲区.createObject(l,465,$y)
b.name:="不良缓存"
b.Capacity:=8
o:=.物料流.物料终结.createObject(l,535,$y)
o.name:="不良品出口"
.物料流.连接器.connect(b,o)
.物料流.连接器.connect(l.SPI,b)
.物料流.连接器.connect(l.传送人工检,b)
b:=.物料流.缓冲区.createObject(l,365,$y)
b.name:="补料缓存"
b.Capacity:=-1
b.ProcTime:=2
.物料流.连接器.connect(b,l.LASER)
"@
 if($line -eq 2){Invoke-Statement "$l.传送人工检.ProcTime.Type:=`"Uniform`"; $l.传送人工检.ProcTime.LowerBound:=2; $l.传送人工检.ProcTime.UpperBound:=3"}
 $ry=$side*155
 $inspectionX=if($line -eq 1){660}else{595}
 Invoke-Statement @"
var l:object:=$l
var cal:object:=.资源.班次日历.createObject(l,60,$ry)
cal.name:="ShiftCalendar"
var shifts:table:=cal.ShiftPlan
shifts.cutRow(2)
shifts[2,1]:=28800
shifts[3,1]:=61200
shifts[11,1]:="12:00-13:00"
shifts[12,1].cutRow(1)
shifts[12,1][2,1]:=46800
cal.ShiftPlan:=shifts
var brokerObj:object:=.资源.协调器.createObject(l,155,$ry)
brokerObj.name:="Broker"
var pool:object:=.资源.工人池.createObject(l,630,$ry)
pool.name:="WorkerPool"
pool.BrokerPath:="Broker"
pool.ShiftCalendarObject:=cal
var wp:object:=.资源.工作区.createObject(l,$inspectionX,$y)
wp.name:="Workplace"
wp.Station:=l.传送人工检
.物料流.连接器.connect(pool,wp)
l.传送人工检.imp.BrokerPath:="Broker"
l.传送人工检.imp.active:=true
"@
 $initCode.Add(@"
total:=0
line$line.CP.delete
line$line.上料计划表.delete
line$line.工位统计.delete
for var p${line}:=1 to 排产表.YDim
 qty:=排产表[$col,p$line]
 total+=qty
 line$line.上料计划表[1,p$line]:=排产表[1,p$line]
 line$line.上料计划表[2,p$line]:=qty
 line$line.CP[1,p$line]:=排产表[1,p$line]
 完工统计[$col,p$line]:=0
 不良统计[$col,p$line]:=0
next
line$line.上板机.Number:=total
t[$col,41]:=total
"@)
 Add-Control $l '分配产品' 270 $y @"
var board:integer:=?.statNumIn
var t:object:=$l.上料计划表
for var i:=1 to t.YDim
 board-=t[2,i]
 if board<=0
  @.name:=t[1,i]
  t[3,i]+=1
  exitloop
 end
next
"@
 Set-Control $l 上板机 EntranceCtrl 分配产品
 foreach($bad in 0,1){
  $outlet=@('下板机','不良品出口')[$bad]; $target=@('完工统计','不良统计')[$bad]
  $method="登记$target"
  $refill=''
  if ($bad) {
   $refill=@"
if $f.执行模式[1,1]=1
 var replacement:object:=@.class.create($l.补料缓存)
 replacement.name:=@.name
 $l.上料计划表[3,p]+=1
 $l.CP[5,p]+=1
end
"@
  }
  Add-Control $l $method (1190+100*$bad) $y @"
var p:integer:=str_to_num(omit(@.name,1,1))
$f.$target[$col,p]+=1
$l.CP[$($bad+2),p]+=1
$refill
"@
  Set-Control $l $outlet EntranceCtrl $method
 }
 # Random sampling without replacement within each product's 100-board lot.
 foreach($gate in 0,1){
  $name=@('SPI','传送人工检')[$gate]
  $pass=@('传送工位2','REFLOWER1_01')[$gate]
  $k=4+2*$gate; $reject=$k+1; $rate=9+($line-1)*2+$gate
  Add-Control $l "分流$gate" (910+80*$gate) $y @"
var p:integer:=str_to_num(omit(@.name,1,1))
var t:object:=$l.上料计划表
var yieldRate:real:=$f.工艺配方[$rate,p]
var quota:integer:=round(100*(1-yieldRate))
var lots:integer:=floor(t[$k,p]/100)
var leftBad:integer:=(lots+1)*quota-t[$reject,p]
var remaining:integer:=(lots+1)*100-t[$k,p]
t[$k,p]+=1
if leftBad>0 and z_uniform(1,0,remaining)<leftBad
 t[$reject,p]+=1
 @.move($l.不良缓存)
else
 @.move($l.$pass)
end
"@
  Set-Control $l $name ExitCtrl "分流$gate"
  Invoke-Statement "$l.$name.ExitCtrlOnce:=true"
 }
 Add-RecipeControl $line $stages $y
 Add-LineReport $line $stages
}
function Add-RecipeControl($line,$stages,$y) {
 $l="$f.line$line"
 $cols=@{传送工位2=3;PRINTER=2;TX2i=4;TX2=5;AOI=7;SPI=8}
 Add-Control $l '产品节拍' 1090 $y @"
var p:integer:=str_to_num(omit(@.name,1,1))
if ?.BaseSeconds=?.DefaultSeconds
 if ?.RecipeCol=3 and $f.工艺配方[13,p]=0
  ?.ProcTime:=?.BaseSeconds
 else
  ?.ProcTime:=$f.工艺配方[?.RecipeCol,p]/?.Segments
 end
end
"@
 foreach($name in $stages.Keys){
  $col=$cols[$name]; $parts=1
  if($name -like 'REFLOWER1_*'){$col=6;$parts=10}
  if(!$col){continue}
  Invoke-Statement @"
var o:object:=$l.$name
o.createAttr("BaseSeconds","real")
o.createAttr("DefaultSeconds","real")
o.createAttr("RecipeCol","integer")
o.createAttr("Segments","integer")
o.BaseSeconds:=o.ProcTime
o.DefaultSeconds:=o.ProcTime
o.RecipeCol:=$col
o.Segments:=$parts
"@
  Set-Control $l $name EntranceCtrl 产品节拍
  $initCode.Add("line$line.$name.BaseSeconds:=line$line.$name.ProcTime")
  $reportCode.Add("line$line.$name.ProcTime:=line$line.$name.BaseSeconds")
  $resetCode.Add("line$line.$name.ProcTime:=line$line.$name.BaseSeconds")
 }
}
function Add-LineReport($line,$stages) {
 $c=$line+1
 $reportCode.Add(@"
stats:=line$line.工位统计
summary[1,$line]:="line$line"
summary[2,$line]:=t[$c,41]
summary[11,$line]:=line$line.补料缓存.statNumIn
summary[3,$line]:=line$line.上板机.statNumIn+summary[11,$line]
good:=line$line.下板机.statNumIn
bad:=line$line.不良品出口.statNumIn
summary[4,$line]:=good
summary[12,$line]:=summary[2,$line]-good
summary[5,$line]:=bad
summary[6,$line]:=summary[3,$line]-good-bad
summary[7,$line]:="无投料"
summary[8,$line]:=0
summary[9,$line]:=0
summary[10,$line]:=0
if elapsed>0
 summary[9,$line]:=good*3600/elapsed
end
if good+bad>0
 summary[10,$line]:=good/(good+bad)
end
t[$c,42]:=good
t[$c,43]:=bad
dispensing:=false
for var j${line}:=1 to 排产表.YDim
 if 工艺配方[13,j$line]=1 and line$line.上料计划表[3,j$line]>0
  dispensing:=true
 end
 good:=完工统计[$c,j$line]
 bad:=不良统计[$c,j$line]
 t[$c,41+3*j$line]:=good+bad
 t[$c,42+3*j$line]:=good
 t[$c,43+3*j$line]:=bad
 line$line.CP[6,j$line]:=排产表[$c,j$line]-good
 line$line.CP[4,j$line]:=line$line.上料计划表[3,j$line]-good-bad
next
"@)
 $row=0
 $ids=@{}
 foreach($name in $stages.Keys){
  $row++;$ids[$name]=$row
  $reportCode.Add("stats[1,$row]:=`"$name`"")
  foreach($k in 0..4){
   $reportCode.Add("stats[$($k+2),$row]:=line$line.$name.stat$($metrics[$k])Time")
  }
  $reportCode.Add("stats[7,$row]:=line$line.$name.statNumOut")
  $reportCode.Add("if stats[2,$row]>summary[8,$line]`n summary[8,$line]:=stats[2,$row]`n summary[7,$line]:=stats[1,$row]`nend")
 }
 # A pipeline's resource time is the mean over its ten concurrent zones.
 $idx=0
 foreach($k in 2..6){
  $reportCode.Add('best:=0')
  foreach($name in 'PRINTER','点胶','TX2i','TX2','回流','AOI','SPI'){
   $idx++
   $v='0'
   if ($ids[$name]){$v="stats[$k,$($ids[$name])]"}
   if ($name -eq '回流'){
    $terms=foreach($z in 1..10){"stats[$k,$($ids['REFLOWER1_01']+$z-1)]"}
    $v='('+($terms -join '+')+')/10'
   }
   if ($name -eq '点胶'){
    $v="0`nif dispensing`n t[$c,$idx]:=stats[$k,$($ids['传送工位2'])]`nend"
   }
   $reportCode.Add("t[$c,$idx]:=$v`nif t[$c,$idx]>best`n best:=t[$c,$idx]`nend")
  }
  $idx++;$reportCode.Add("t[$c,$idx]:=best")
 }
}
