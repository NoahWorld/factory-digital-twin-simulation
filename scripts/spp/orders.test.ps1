# Offline checks with a tiny, allowlisted model reader. No COM or disk writes.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'orders.ps1')
$started = [Diagnostics.Stopwatch]::StartNew()
$script:optionalErrors=0
$script:catalogOrderTables=@('basis.node(7)')
$tables=@{}
$visited=[Collections.Generic.List[string]]::new()
function Inspect-Value([string]$expr) {
 $visited.Add($expr)
 if ($expr -notmatch '^(basis(?:\.node\([0-9]+\))+)(?:\.(XDim|YDim)|\[([0-9]+),([0-9]+)\])?$') { throw 'invalid field address' }
 $table=$tables[$Matches[1]]
 if (!$table) { throw 'unexpected table' }
 if ($Matches[2] -eq 'XDim') {return [string]$table.headers.Count}
 if ($Matches[2] -eq 'YDim') {return [string]$table.rows.Count}
 if (!$Matches[3]) {return $table.path}
 $x=[int]$Matches[3]-1; $y=[int]$Matches[4]
 if (!$y) {return $table.headers[$x]}
 return [string]$table.rows[$y-1][$x]
}
function New-TestFrame([string]$id,[int]$i,$parent=$null) {
 @{ref="basis.node($i)";id=$id;parentId=$parent;nodes=@(@{t='DataTable';i=3})}
}
$frames=@((New-TestFrame f1 1),(New-TestFrame f2 2 f1),(New-TestFrame f3 3),(New-TestFrame f4 4))
$tables['basis.node(1).node(3)']=@{path='.Layouts.Q';headers=@('名称','产线1','Line_B');rows=@(
 @('X',0,14),@('Y','9.0000',2),@('skip',1.5,-1),@("bad$([char]1)cell",11,0),@('Z',1000000001,0)
)}
$tables['basis.node(2).node(3)']=@{path='.Layouts.Line.Feed';headers=@('MU','名称','数量');rows=@(,@('mu','A',10))}
$tables['basis.node(3).node(3)']=@{path='.Layouts.Other';headers=@('MU','数量','名称','属性');rows=@(,@('mu',12,'untouched;@["#"]','sensitive'))}
$tables['basis.node(4).node(3)']=@{path='.Layouts.NotOrders';headers=@('数量','名称');rows=@(,@(8,'other'))}
$tables['basis.node(7)']=@{path='.Catalog.Dispatch';headers=@('订单数量','运输单号','销售单号','产品编码','特殊备注');rows=@(
 foreach($i in 1..101) { ,@($i,"ship$i","sale$i","p$i",'sensitive') }
)}
$sources=@(Get-PlantOrderSources)
if ($script:optionalErrors -or $sources.Count -ne 3) {throw 'schema detection or precedence'}
$schedule,$dispatch,$feed=$sources
if ($schedule.kind -ne 'schedule' -or $schedule.frameId -ne 'f1' -or $schedule.rows.Count -ne 3 -or
    $schedule.rows[0].quantity -ne 14 -or $schedule.rows[0].line -ne 'Line_B' -or $schedule.rows[1].quantity -ne 9) {throw 'matrix'}
if ($dispatch.kind -ne 'dispatch' -or $dispatch.Contains('frameId') -or $dispatch.rows[0].reference -ne 'sale1' -or
    $dispatch.rows[0].line -ne 'p1' -or $dispatch.totalRows -ne 101 -or !$dispatch.truncated -or $dispatch.rows.Count -ne 100) {throw 'dispatch'}
if ($feed.kind -ne 'feed' -or $feed.frameId -ne 'f3' -or $feed.rows[0].reference -cne 'untouched;@["#"]' -or
    $feed.rows[0].quantity -ne 12 -or $feed.truncated) {throw 'feed'}
if ($visited -match 'basis\.node\(7\)\[(?:2|5),[1-9]' -or $visited -match 'basis\.node\((?:2|4)\)\.node\(3\)\[\d+,[1-9]') {
 throw 'unrelated or duplicate data was read'
}
$frames=@(foreach($i in 10..28) {
 New-TestFrame "f$i" $i
 $tables["basis.node($i).node(3)"]=$tables['basis.node(3).node(3)'].Clone()
 $tables["basis.node($i).node(3)"].path=".Source$i"
})
if (@(Get-PlantOrderSources).Count -ne 16) { throw 'too many tables' }
$tables['basis.node(8)']=$tables['basis.node(7)'].Clone()
$tables['basis.node(8)'].path='.Catalog.Second'
$script:catalogOrderTables+=@('basis.node(8)')
$limited=@(Get-PlantOrderSources)
if ($limited.Count -ne 2 -or $limited[1].rows.Count -ne 100) { throw 'order budget' }
Write-Output 'Passed order schema, projection, duplicate-plan and budget checks.'
