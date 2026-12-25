[CmdletBinding()]
param([switch]$Check)
$ErrorActionPreference = 'Stop'
$mutex = $null
$acquired = $false
$originalToken = $env:TWIN_PLANT_WORKER_TOKEN
try {
  $nodePath = if ($env:TWIN_PLANT_NODE) { $env:TWIN_PLANT_NODE } else { (Get-Command node.exe).Source }
  $python = if ($env:TWIN_PLANT_PYTHON) { $env:TWIN_PLANT_PYTHON } else { Join-Path $PSScriptRoot '.venv\Scripts\python.exe' }
  $progId = if ($env:TWIN_PLANT_PROGID) { $env:TWIN_PLANT_PROGID } else { 'Tecnomatix.PlantSimulation.RemoteControl.26.6' }
  if (-not $originalToken) {
    if ($env:TWIN_PLANT_API -and $env:TWIN_PLANT_API.TrimEnd('/') -ne 'http://127.0.0.1:18080') {
      throw '连接其他后端时须显式配置 TWIN_PLANT_WORKER_TOKEN。'
    }
    $key = Join-Path $env:LOCALAPPDATA 'FactoryTwin\spp-worker.key'
    if (-not (Test-Path -LiteralPath $key -PathType Leaf)) { throw '请配置与 Java 后端一致的 TWIN_PLANT_WORKER_TOKEN。' }
    $env:TWIN_PLANT_WORKER_TOKEN = [IO.File]::ReadAllText($key).Trim()
  }
  if ($env:TWIN_PLANT_WORKER_TOKEN -cnotmatch '^[!-~]{32,}$') { throw '解析密钥格式错误。' }
  $major = & $nodePath -p 'parseInt(process.versions.node)'
  if ($LASTEXITCODE -ne 0 -or [int]$major -lt 24) { throw '请安装 Node.js 24 或更高版本，或设置 TWIN_PLANT_NODE。' }
  if (Test-Path -LiteralPath $python -PathType Leaf) {
    & $python -I -B -c 'import ferrojt, numpy, olefile'
    if ($LASTEXITCODE -ne 0) { Write-Warning '三维预览依赖不完整，仍可读取设备和试算。' }
  } else {
    Write-Warning '缺少可选的 Python 三维转换环境，仍可读取设备和试算。'
  }
  if (-not [type]::GetTypeFromProgID($progId)) { throw "找不到 Plant COM 组件，请检查安装和版本 $progId" }
  if ($Check) { Write-Host 'Plant 节点基础环境检查通过。未连接后端，未启动 Plant。'; exit 0 }
  $mutex = [Threading.Mutex]::new($false, 'Local\FactoryTwinSppConsumer')
  try { $acquired = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
  if (-not $acquired) { throw '当前会话已有 SPP 解析节点运行，请保留一个窗口。' }
  Write-Host '等待平台上传或试算任务。请保留本窗口，按 Ctrl+C 可在当前任务结束后退出。'
  & $nodePath (Join-Path $PSScriptRoot 'worker.mjs')
  exit $LASTEXITCODE
} catch {
  Write-Host $_.Exception.Message -ForegroundColor Red
  exit 1
} finally {
  $env:TWIN_PLANT_WORKER_TOKEN = $originalToken
  if ($acquired) { $mutex.ReleaseMutex() }
  if ($mutex) { $mutex.Dispose() }
}
