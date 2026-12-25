# Live telemetry uses the same observer tables as the final result. Only
# newly appended rows cross the private child process pipe.
function Start-LiveFeed($eventRef) {
 # Reserve most of the worker's deadline for loading and actual model work.
 $wall = [Math]::Min(75.0 / $controllers.Count, [Math]::Min(60.0, [Math]::Max(6.0, $request.seconds / 120.0)))
 $scale = [Math]::Max(1.0, [Math]::Ceiling($request.seconds / $wall))
 $null = $plant.SetValue("$eventRef.RealTimeScale",[double]$scale)
 $null = $plant.SetValue("$eventRef.RealTime",$true)
 if (!(Get-PlantValue "$eventRef.RealTime") -or (Get-PlantValue "$eventRef.RealTimeScale") -ne $scale) { throw 'LIVE_UNAVAILABLE' }
 return @{first=$true; data=0; motion=0; signals=0; next=0}
}

function Read-LiveSlice([string]$table,[int]$seen,[int]$count) {
 if ($count -lt $seen -or $count -gt 30000) { throw 'LIMIT' }
 for ($i=$seen+1; $i -le $count; $i+=50) {
  Check-Deadline
  $last = [Math]::Min($i+49,$count)
  $chunk = [string]$plant.ExecuteSimTalk("-> string; var s:string := """"; for var k := $i to $last loop s := to_str(s,$table[1,k],""~"") next; return s")
  $lines = $chunk.Split('~')
  if ($lines.Count -ne $last-$i+2 -or $lines[-1]) { throw 'LIVE_INCOMPLETE' }
  for ($k=0; $k -lt $lines.Count-1; $k++) { $lines[$k] }
 }
}

function Send-LiveDelta($cursor,$scope,$eventRef,$recorder,$observer) {
 # Read all boundaries atomically before fetching the immutable row ranges.
 $n = if ($recorder) { "$($recorder.data).yDim" } else { '0' }
 $m = if ($recorder) { "$($recorder.motion).yDim" } else { '0' }
 $d = if ($observer) { "$($observer.data).yDim" } else { '0' }
 $snapshot = Inspect-Value "time_to_num($eventRef.SimTime),""|"",$n,""|"",$m,""|"",$d"
 $time,$n,$m,$d = $snapshot.Split('|')
 if ($null -eq $d) { throw 'LIVE_INCOMPLETE' }
 $elapsed = [double]$time
 if ($elapsed -le 0 -or $elapsed -ge $request.seconds) { return }
 $delta = @{frameId=$scope.id; seconds=$elapsed}
 if ($recorder) {
  $data = @{rows=@(Read-LiveSlice $recorder.data $cursor.data $n); motion=@(Read-LiveSlice $recorder.motion $cursor.motion $m)}
  if ($cursor.first) {
   $data.step = $recorder.step
   $data.sites = @($recorder.sites | ForEach-Object { @{frameId=$_.frameId;objectId=$_.objectId} })
  }
  $delta.samples = $data
 }
 if ($observer) {
  $data = @{rows=@(Read-LiveSlice $observer.data $cursor.signals $d)}
  if ($cursor.first) {
   $data.step = $observer.step
   $data.sites = @($observer.sites | ForEach-Object { $_.site })
  }
  $delta.signals = $data
 }
 $message = ConvertTo-Json -InputObject $delta -Depth 8 -Compress
 if ([Text.Encoding]::UTF8.GetByteCount($message) -gt 8MB) { throw 'LIMIT' }
 [Console]::Out.WriteLine("SPP-LIVE $message")
 $cursor.first = $false
 $cursor.data = [int]$n
 $cursor.motion = [int]$m
 $cursor.signals = [int]$d
}
