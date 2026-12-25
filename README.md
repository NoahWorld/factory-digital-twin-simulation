# SMT 产线仿真服务

要在平台中导入用户自己的 SPP 工程，请使用 [SPP 解析节点](scripts/spp/README.md)。下文介绍原有的八工位实时演示。

把 Plant Simulation 中的八工位 SMT 产线接到 [数字孪生平台的 integrated_Plant 分支](https://github.com/NoahWorld/factory-digital-twin-platform/tree/integrated_Plant)。网页可以调节贴片和 AOI 节拍、缓存容量、计划停检时长，查看在制板件、AGV 运动和完工数，并导出班次报告。

## 运行方式

| 组件 | 职责 |
| --- | --- |
| [Node.js 桥接](scripts/plant-demo/plant/bridge.mjs) 和 [会话校验](scripts/plant-demo/plant/session.mjs) | 校验批次、版本和操作，串行执行命令，归档逐板事件和报告 |
| [PowerShell 工作进程](scripts/plant-demo/plant/Worker.ps1) | 通过 COM 打开演示模型的独立副本，核对进程、文件路径和模型摘要 |
| [模型构建](scripts/plant-demo/plant/Model.ps1) 与 [SimTalk 方法](scripts/plant-demo/plant/) | 建立工位和车间，处理板件移交、停检、AGV 派车和时间定位 |
| [Python 窗口采集](scripts/plant-demo/plant/video.py) | 用 libobs 采集已核对的 Plant 窗口，通过 MediaMTX 向同屏页发送无声视频 |

Node.js 直接复用平台的 `line.ts`、`study.ts`、`studyReport.ts` 和建模脚本。请保持两个仓库同级并使用下列目录名。Java 业务服务可以独立启动，仿真链路不依赖业务数据库。

```text
SMT-Dev/
├── factory-digital-twin-platform/     integrated_Plant
├── factory-digital-twin-simulation/   main
├── work/                             本机模型、启动配置和运行输出
├── checks/                           可选的本机验收基准
└── tools/                            离线对比工具
```

## 启动

使用 Windows 交互桌面、中文版 Plant Simulation 2606 及对应许可、Windows PowerShell、Node.js 24 和 pnpm。实时控制需要与 `Worker.ps1` 中 SHA-256 匹配的 `work/SMT-Workshop/SMT_Demo.spp`。缺少车间版时，程序会检查旧版 `work/SMT_Demo.spp`。请通过受控的本机交接包取得模型。

**已有 Windows 交接环境**　双击 `Start-Plant.cmd`，打开 [Plant 实时](http://127.0.0.1:5173/?plant=live#/plant-demo)。选「Plant 画面」或「同屏」会按需启动采集。使用 `Stop-Plant-Video.cmd` 单独停止视频，使用 `Stop-Plant.cmd` 关闭演示。启动器源码保存在 [windows](windows/)，运行位置为交接目录的 `work/`，依赖同目录已有的 `Environment.ps1` 和 `SMT.ps1`。

**手动启动控制和三维页面**　在平台仓库安装依赖并启动开发服务器。

```powershell
pnpm install --frozen-lockfile
pnpm --filter @factory-twin/web dev --host 127.0.0.1 --port 5173 --strictPort
```

在本仓库另开一个终端，确认本机没有运行中的桥接后执行以下命令。等待终端显示 `Ready` 后打开上面的实时页面。按 Ctrl+C 退出。

```powershell
node scripts/plant-demo/plant/bridge.mjs
```

手动启动支持三维同步和控制。自动视频还需要交接包启动器管理进程身份，并配置 Python 3.13、OBS 33.0.3 和 MediaMTX。控制桥接、视频状态、WebRTC 分别使用回环端口 `18861`、`18862`、`8889`，媒体传输使用 UDP `8189`。

## 操作与输出

1. 在网页选择「Plant 实时」，检查批次和连接状态，调整参数后启动。拖动 0–8 小时时间轴可定位到指定秒。向过去定位时按原参数重跑并分配新批次。
2. 选择「跑完本班」，在「方案对比」查看产出、瓶颈和目标达成情况。缺少已验证的同版基准时，报告只展示本班结果。
3. 完整班次自动写入 `work/plant-live/<session>/<runId>/`，包含逐板 CSV、元数据 JSON 和 `SMT-Validation.html`。网页也可下载报告。AGV 仅展示物流动作，不参与产能计算。

## 构建与验证

在配齐本机 `checks/` 和 `tools/compare.mjs` 后，使用下列命令构建候选模型并复跑四种工况。省略 `-Build` 可复核现有模型。新生成的文件需要另行核验摘要和基准，脚本会保留已有正式模型。

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\plant-demo\plant\Run.ps1 -Build
```

交接环境使用 `Accept-SMT.cmd` 做独立复演，需要 Chrome 和 Python Playwright。复演使用专用模型副本与端口 5174、18871、18872、8899、UDP 8199。请勿对正在演示的会话执行控制测试。更多操作见 [平台使用说明](https://github.com/NoahWorld/factory-digital-twin-platform/blob/integrated_Plant/docs/plant-demo.md)。

仓库仅保存源码、脚本和说明。测试数据、运行记录、回放包、仿真报告、截图、录像、模型二进制文件和本机凭据都留在仓库外。
