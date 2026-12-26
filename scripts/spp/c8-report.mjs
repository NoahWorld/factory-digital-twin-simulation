// Offline verification of the generated fixture only. No worker or API startup.
import { strict as assert } from 'node:assert';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { attachReplay, simulationRequest } from './worker.mjs';
import { liveFeed } from './live.mjs';

assert.equal(process.argv.length,3,'Usage: node c8-report.mjs <C8 run directory>');
const dir=resolve(process.argv[2]);
const read=name=>readFileSync(join(dir,name),'utf8');
const write=(name,text)=>writeFileSync(join(dir,name),text,{encoding:'utf8',flag:'wx'});
const meta=JSON.parse(read('run.json'));
const hash=createHash('sha256').update(readFileSync(join(dir,'C8-1000.spp'))).digest('hex').toUpperCase();
assert.equal(hash,meta.sha256,'The fixture changed after simulation');
const request=simulationRequest(JSON.parse(read('request.json')));
const controllers=request.frames.filter(f=>f.controller);
assert.equal(controllers.length,1);
const [frame]=controllers;
assert.equal(frame.id,request.frameId);
assert.equal(frame.path,'.模型.C8');
assert.equal(request.seconds,90);
assert.equal(request.live,true);
assert.equal(request.acceptsDynamics,true);
const objects=type=>frame.objects.filter(o=>o.type===type);
assert.equal(objects('EventController').length,1);
assert.equal(objects('Source').length,25);
assert.equal(objects('Drain').length,25);
const stations=objects('Station');
const ids=new Set(stations.map(o=>o.id));
assert.equal(stations.length,1000);
assert.equal(ids.size,1000);
const names=new Map(frame.objects.map(o=>[o.name,o.id]));
assert.equal(names.size,frame.objects.length);

const raw=JSON.parse(read('signals.json'));
assert.equal(raw.scopes.length,1);
const [scope]=raw.scopes;
assert.equal(scope.frameId,frame.id);
assert.equal(scope.seconds,90);
assert.equal(scope.signals.step,1);
const observed=scope.signals.sites.length;
const result=attachReplay(raw,request.acceptsReplay,request);
const {channels}=scope.dynamics;
const points=channels.reduce((sum,c)=>sum+c.points.length,0);
assert.ok(points<=100000&&channels.length<=3000);
const data=new Map(channels.map(c=>[c.objectId+'/'+c.kind,c.points]));
assert.equal(channels.length,data.size);
assert.ok(channels.every(c=>c.frameId===frame.id));
const at=(id,kind,t)=>data.get(id+'/'+kind)?.findLast(([time])=>time<=t)?.[1];

// The end event has priority over a transfer at t = 90. A station in
// position k starts after k-1 cycles. A drain first receives after 40.
const detail=['lane,station,object_id,takt_s,count_55s,count_85s,delta,count_90s,expected_90s'];
const outlets=['lane,outlet,actual,expected'];
assert.equal(scope.outputs.length,25);
let output=0,minGrowth=Infinity,maxGrowth=0;
for(let lane=1;lane<=25;lane++) {
  const input=Math.ceil(9000/(100+lane));
  const outlet=scope.outputs.find(o=>o.frameId===frame.id&&o.objectId===names.get('Exit'+lane));
  assert.equal(outlet?.count,input-40,'Drain '+lane);
  output+=outlet.count;
  outlets.push([lane,'Exit'+lane,outlet.count,input-40].join(','));
  for(let k=1;k<=40;k++) {
    const name='W'+((lane-1)*40+k),id=names.get(name);
    assert.ok(ids.has(id),name);
    const first=at(id,'count',55),last=at(id,'count',85),final=at(id,'count',90);
    const growth=last-first;
    assert.ok(growth>0,'No observed throughput at '+name);
    assert.equal(final,input-k+1,'Unexpected count at '+name);
    minGrowth=Math.min(minGrowth,growth);
    maxGrowth=Math.max(maxGrowth,growth);
    detail.push([lane,name,id,(100+lane)/100,first,last,growth,final,input-k+1].join(','));
  }
}
const timeline=['sample_s,working,total_stations,entered_sum'];
let peak=0,firstFull;
for(let t=0;t<=90;t++) {
  let working=0,count=0;
  for(const id of ids) {
    if(at(id,'state',t)==='working')working++;
    count+=at(id,'count',t);
  }
  assert.ok(Number.isSafeInteger(count),'Missing cumulative value');
  if(t>=50)assert.equal(working,1000,'Not all 1,000 stations working at '+t);
  peak=Math.max(peak,working);
  if(working===1000)firstFull??=t;
  timeline.push([t,working,ids.size,count].join(','));
}

// Re-decode each child-process delta with the stock live formatter. This
// measures local frames, not HTTP/WebSocket delivery or browser rendering.
const packets=[];
const live=['sequence,plant_time_s,working,encoded_bytes'];
let fullFrames=0,maxBytes=0;
const feed=liveFeed(request,attachReplay,packet=>{
  const {sequence,scope}=packet;
  assert.equal(scope.frameId,frame.id);
  const states=scope.dynamics.channels.filter(c=>c.kind==='state'&&ids.has(c.objectId));
  assert.equal(new Set(states.map(c=>c.objectId)).size,1000);
  const working=states.filter(c=>c.points.at(-1)[1]==='working').length;
  if(working===1000)fullFrames++;
  const line=JSON.stringify(packet),bytes=Buffer.byteLength(line);
  assert.ok(bytes<=960*1024);
  maxBytes=Math.max(maxBytes,bytes);
  live.push([sequence,scope.seconds,working,bytes].join(','));
  packets.push(line);
});
const lines=read('live.log').split(/\r?\n/).filter(Boolean);
for(const line of lines) {
  assert.ok(line.startsWith('SPP-LIVE '));
  feed.line(line);
  await feed.flush();
}
assert.equal(packets.length,lines.length,'Missing or invalid live delta');
assert.ok(fullFrames>=1,'No fully active local live frame');
const summary={...meta,frame:frame.path,seconds:scope.seconds,stations:ids.size,observed,
  peak,firstFull,minGrowth,maxGrowth,output,liveFrames:packets.length,fullFrames,
  maxBytes,channels:channels.length,points,warnings:result.warnings};
for(const [name,rows] of Object.entries({'stations.csv':detail,'outlets.csv':outlets,
  'timeline.csv':timeline,'live.csv':live,'live-frames.ndjson':packets}))write(name,rows.join('\n')+'\n');
write('result.json',JSON.stringify(result)+'\n');
write('summary.json',JSON.stringify(summary,null,2)+'\n');
write('验证报告.md',`# C8 千工位单场景仿真验证

**本次通过。** Plant Simulation ${meta.version} 在同一事件控制器下驱动 ${ids.size} 个独立 Station。在仿真第 50 到 90 秒，每秒记录一次，41 个采样点均有 ${peak} 个工位处于工作状态。在第 55 到 85 秒之间，每个工位实际新增进入量为 ${minGrowth} 至 ${maxGrowth} 件。

## 测试环境和范围

- 开始于 ${meta.start}。从启动隔离试算子进程到收回结果用时 ${(meta.wallMs/1000).toFixed(3)} 秒，包含 Plant 加载和实时倍率等待，不含建模和离线分析。
- 运行 C8-1000.spp 的 ${frame.path}。共 25 条独立物料流，每条包含 1 个源、40 台串联工位和 1 个出口。模型中的源、出口、连接线、事件控制器及未运行的类库模板都不计入 1000 个工位。
- 每条线的供料间隔和单台加工时间相同，第 1 条线为 1.01 秒，每条递增 0.01 秒，最后为 1.25 秒。所有工位初始为空，每条线从第 0 秒开始供料。
- 本项验证单场景的并发行为，只在仿真时间轴上判定。未测 1000 个并发用户、CPU 并行线程、外部传感器、Java 服务、WebSocket 网络链路或浏览器帧率。

## 实测及交叉核对

| 验证项 | 结果 |
| --- | --- |
| 首次观测全部工位在工作 | 第 ${firstFull} 秒 |
| 计数持续增加的工位 | 1000 / 1000 |
| 第 90 秒出口合计 | ${output} 件，25 个出口逐一匹配 |
| 第 90 秒工位累计进入量 | 1000 / 1000 符合理论值 |
| 动态采集对象 | ${observed} 个，含辅助对象 |
| 本地增量帧离线解码 | ${packets.length} 帧，${fullFrames} 帧内 1000 台同时工作，最大 ${maxBytes} 字节 |
| Worker 最终返回 | ${channels.length} 条通道，${points} 个点 |

上表通过仿真节点的通用采样脚本和解码逻辑生成。记录变化值，未变化的状态沿用最近一次观测。每秒采样事件比对应整数秒晚 1 毫秒，结束时再次读取最终计数。采样之间的短暂状态变化可能未捕获。节点提示为「${result.warnings.join('、')||'无'}」。本次预算允许保留所有工位的状态和计数，部分静态三维属性被精简。

结束事件先于同时刻的传送事件。对节拍为 T 秒的生产线，前 90 秒投料数为向上取整的 90/T。对应第 k 个工位的累计进入量为投料数减 k 加 1，出口数为投料数减 40。上述理论数只用于核对，实测数取自 Plant 的 ResWorking、StatNumIn 和出口统计。

## 复核文件

- C8-1000.spp 可直接在 Plant 打开，进入“模型 → C8”，复位后启动，终点 90 秒。
- stations.csv 按工位列出物料计数，outlets.csv 列出各出口实测和理论结果，timeline.csv 列出每秒工作工位数。
- request.json、signals.json、live.log 保存请求和采样原始数据。result.json、live-frames.ndjson 和 live.csv 保存仿真节点本地解码结果。summary.json 保存汇总。
- 从仿真仓库根目录执行以下命令可独立重测。每次生成新目录，实时帧数量和实际耗时会随机器负载变化。

~~~powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\\scripts\\spp\\c8-benchmark.ps1 -OutputRoot ..\\C8验证
~~~

模型 SHA-256 为 ${hash}。仿真前后校验一致。
`);
console.log(JSON.stringify(summary,null,2));
