# Optional read-only hints for planning. The references below are composed only
# of Plant tree indices and integers; cell text is never executable SimTalk.
function Read-OrderValue([string]$expr, [int]$max = 64) {
 if ($orderBudget.reads -le 0 -or $orderBudget.clock.Elapsed.TotalSeconds -gt 10 -or
     $started.Elapsed.TotalSeconds -gt 210) { throw 'ORDER_LIMIT' }
 $orderBudget.reads--
 $v = (Inspect-Value $expr).Trim()
 if ($v -and $v -ne 'VOID' -and $v.Length -le $max -and $v -notmatch '\p{Cc}') { return $v }
}

function Get-OrderSchema([string]$ref, [string]$frameId) {
 $width = Read-OrderValue "$ref.XDim"
 $height = Read-OrderValue "$ref.YDim"
 if ($width -notmatch '^[1-9][0-9]?$' -or [int]$width -gt 64 -or
     $height -notmatch '^[1-9][0-9]{0,8}$') { return }
 $columns = @{}
 $lines = [ordered]@{}
 for ($col=1; $col -le [int]$width; $col++) {
  $label = Read-OrderValue "$ref[$col,0]"
  if (!$label) { continue }
  $key = $label -replace '[\s_-]',''
  if ($columns.ContainsKey($key)) { return }
  $columns[$key] = $col
  if ($key -match '^(?:(?:line|产线|生产线)(?:[0-9]+|[a-z])|(?:[0-9]+|[a-z])线)$') {
   $lines[[string]$col] = $label
  }
 }
 # Only known combinations of column headings qualify. In particular, a
 # generic name/quantity table or a single order-like label isn't sufficient.
 $schema = @{ref=$ref; frameId=$frameId; totalRows=[int]$height}
 $number = $columns['销售单号']
 if (!$number) { $number=$columns['订单号'] }
 if (!$number) { $number=$columns['SalesOrderNo'] }
 $qty = $columns['订单数量']
 if (!$qty) { $qty=$columns['OrderQuantity'] }
 if ($number -and $qty -and ($columns['运输单号'] -or $columns['配货状态'] -or
                              $columns['配送顺序'] -or $columns['ShipmentNo'])) {
  $schema.kind='dispatch'
  $schema.number=$number
  $schema.qty=$qty
  $schema.product=$columns['产品编码']
 } elseif ($lines.Count -gt 0 -and $lines.Count -eq ([int]$width-1) -and
           ($columns['name'] -eq 1 -or $columns['名称'] -eq 1 -or $columns['订单号'] -eq 1 -or
            $columns['编号'] -eq 1 -or $columns['产品编码'] -eq 1 -or $columns['产品名称'] -eq 1)) {
  $schema.kind='schedule'
  $schema.number=1
  $schema.lines=$lines
 } elseif ($columns['MU'] -and (($columns['名称'] -and $columns['数量']) -or
                                ($columns['Name'] -and $columns['Quantity']))) {
  $schema.kind='feed'
  $schema.number=if ($columns['名称']) { $columns['名称'] } else { $columns['Name'] }
  $schema.qty=if ($columns['数量']) { $columns['数量'] } else { $columns['Quantity'] }
 } else { return }
 $schema.path = Read-OrderValue $ref 256
 if ($schema.path) { return $schema }
}

function Read-OrderRows($schema, [int]$cap) {
 $rows = [Collections.Generic.List[object]]::new()
 $ref=$schema.ref
 $truncated=$false
 $keys = if ($schema.lines) { $schema.lines.Keys } else { [string]$schema.qty }
 :collect for ($i=1; $i -le $schema.totalRows; $i++) {
  if ($i -gt 200 -or $rows.Count -ge $cap) { $truncated=$true; break }
  $reference = Read-OrderValue "$ref[$($schema.number),$i]"
  if (!$reference) { continue }
  foreach ($key in $keys) {
   if ($rows.Count -ge $cap) { $truncated=$true; break collect }
   $qty = Read-OrderValue "$ref[$key,$i]"
   if ($qty -notmatch '^[0-9]{1,10}(?:\.0+)?$' -or [double]$qty -lt 1 -or [double]$qty -gt 1000000000) { continue }
   $row = [ordered]@{reference=$reference;quantity=[int][double]$qty}
   if ($schema.lines) { $row.line=$schema.lines[$key] }
   if ($schema.product) {
    $code=Read-OrderValue "$ref[$($schema.product),$i]"
    if ($code) { $row.line=$code }
   }
   $rows.Add($row)
  }
 }
 if (!$rows.Count) { return }
 $source = [ordered]@{kind=$schema.kind;path=$schema.path;totalRows=$schema.totalRows;truncated=$truncated;rows=$rows.ToArray()}
 if ($schema.frameId) { $source.frameId=$schema.frameId }
 return $source
}

function Get-PlantOrderSources {
 $orderBudget = @{reads=8192;clock=[Diagnostics.Stopwatch]::StartNew()}
 $schemas = [Collections.Generic.List[object]]::new()
 $remaining = 200
 $emitted = 0
 $scheduled = @{}
 $parents = @{}
 try {
  foreach ($ref in $script:catalogOrderTables) {
   $schema = Get-OrderSchema $ref ''
   if ($schema) { $schemas.Add($schema) }
  }
  foreach ($frame in $frames) {
   $parents[$frame.id]=$frame.parentId
   foreach ($node in $frame.nodes) {
    if ($node.t -ne 'DataTable') { continue }
    $schema = Get-OrderSchema "$($frame.ref).node($($node.i))" $frame.id
    if ($schema) { $schemas.Add($schema) }
   }
  }
  foreach ($kind in @('schedule','dispatch','feed')) {
   foreach ($schema in $schemas) {
    if ($schema.kind -ne $kind) { continue }
    if ($remaining -le 0 -or $emitted -ge 16) { return }
    # Child feed plans often contain a copy of the parent allocation.
    if ($kind -eq 'feed') {
     $scope = $schema.frameId
     while ($scope -and !$scheduled[$scope]) { $scope = $parents[$scope] }
     if ($scope) { continue }
    }
    $source = Read-OrderRows $schema ([math]::Min(100,$remaining))
    if (!$source) { continue }
    if ($kind -eq 'schedule' -and $schema.frameId) { $scheduled[$schema.frameId]=$true }
    $remaining-=$source.rows.Count
    $emitted++
    $source
   }
  }
 } catch { $script:optionalErrors++ }
}
