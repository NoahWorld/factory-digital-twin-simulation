// Standalone queue consumer for uploaded SPP files. No dependency on the live demo.
import { spawn } from 'node:child_process';
import { orderSources } from './orders.mjs';
import { attachMovers } from './mover.mjs';
import { collectDynamics } from './dynamics.mjs';
import { liveFeed } from './live.mjs';
import { createInterface } from 'node:readline';
import { createWriteStream, openAsBlob, renameSync, writeFileSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, writeFile, realpath, rm, stat, lstat } from 'node:fs/promises';
import { basename, dirname, join, resolve } from 'node:path';
import { tmpdir } from 'node:os';
import { pipeline } from 'node:stream/promises';
import { Transform } from 'node:stream';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = dirname(fileURLToPath(import.meta.url));
const MiB = 1024 * 1024;
const limit = { source: 100*MiB, model: 200*MiB, total: 500*MiB, manifest: 16*MiB };
const failures = {
  INVALID_REQUEST: '试算范围或参数不受支持，请刷新并检查设备配置。',
  STALE_MODEL: '工程与节点清单不一致，请重新导入对应版本。',
  NO_CONTROLLER: '该范围没有可用的事件控制器，请选择带事件控制器的场景。',
  PARAMETER_REJECTED: 'Plant 拒绝写入或未能回读参数。请检查属性是否为可写常量，以及数值、类型和单位。',
  RECIPE_INTEGER: '这项设备参数由整数配方控制，请填写模型允许范围内的整数后再计算。',
  RECIPE_SHARED: '同一配方项关联了多个设备参数。请将关联参数一起修改为相同数值，或在 Plant 核对配方。',
  RECIPE_STOPPED: '同步配方后，模型在仿真时间 0 秒停止。请检查工艺配方的取值范围和初始化条件。',
  PARAMETER_OVERRIDDEN: '参数回读与提交值不一致。请检查模型配方、初始化或运行脚本是否改写参数。本次未采纳试算结果。',
  LIVE_UNAVAILABLE: 'Plant 无法启动或维持实时控制，请检查事件控制器和节点版本。',
  SIMULATION_ERROR: 'Plant 试算失败，请检查模型逻辑、相关依赖及事件控制器。',
  INCOMPLETE: 'Plant 未完成指定时长的试算，请检查停止条件和模型内部错误。',
  MODEL_LOAD: 'Plant 无法打开文件，请核对文件版本、完整性及工程依赖。',
  PLANT_UNAVAILABLE: '未能启动 Plant，请检查安装、版本和许可。',
  NO_ISOLATION: '未能创建独立的 Plant 实例，请检查当前许可和进程。',
  NO_FRAMES: '未识别出包含物料流设备的框架，请检查模型内容。',
  LIMIT: '模型结构或数据量超过当前解析上限。',
  TIMEOUT: 'Plant 任务超时，请检查模型能否无交互运行，或缩短试算时长。',
  INSPECT_ERROR: '无法读取 Plant 框架或设备，请检查工程及其依赖。',
  INVALID_SOURCE: '下载的 SPP 文件不完整或格式不正确。',
  GEOMETRY: '三维转换失败，请检查转换环境及 JT 数据。',
  NETWORK: '与平台服务通信失败，请稍后重试。',
};
class TaskError extends Error {
  constructor(code) { super(code); this.code=code; }
}

function endpoint(value) {
  const url = new URL(value);
  if (url.href !== url.origin+'/' ||
      (url.protocol!=='https:' && !(url.protocol==='http:' && ['127.0.0.1','localhost','[::1]'].includes(url.hostname)))) {
    throw new Error('后端和 Origin 必须为 HTTPS 或本机 HTTP 根地址');
  }
  return url.origin;
}
export function settings(env) {
  const token = env.TWIN_PLANT_WORKER_TOKEN?.trim();
  if (!token || token.length<32 || !/^[!-~]+$/.test(token)) throw new Error('缺少有效的 TWIN_PLANT_WORKER_TOKEN');
  return {
    token,
    api: endpoint(env.TWIN_PLANT_API || 'http://127.0.0.1:18080')+'/api/v1/plant-worker',
    origin: endpoint(env.TWIN_PLANT_ORIGIN || 'http://127.0.0.1:5173'),
    python: resolve(env.TWIN_PLANT_PYTHON || join(root,'.venv','Scripts','python.exe')),
    progId: env.TWIN_PLANT_PROGID || 'Tecnomatix.PlantSimulation.RemoteControl.26.6'
  };
}

export function client(cfg) {
  async function call(path, {job, method='POST', body={}, signal, file}={}) {
    const timeout = AbortSignal.timeout(file||method==='GET'?120000:30000);
    const headers = { Origin: cfg.origin, 'X-Plant-Worker': cfg.token };
    if(job) headers['X-Plant-Lease'] = job.lease;
    const options = { method, headers, redirect:'error', signal:signal?AbortSignal.any([signal,timeout]):timeout };
    if (method!=='GET') {
      headers['Content-Type']=file?'application/octet-stream':'application/json';
      options.body=file? await openAsBlob(file) : JSON.stringify(body);
    }
    const result = await fetch(cfg.api+path,options);
    if(!result.ok) {
      await result.body?.cancel();
      const error=new TaskError('NETWORK');
      error.status=result.status;
      throw error;
    }
    return result;
  }
  return {
    async claim(){
      const {job} = await (await call('/claim',{body:{runs:true}})).json();
      if (job!==null && (!/^[\w-]{1,128}$/.test(job?.id||'') || !/^[\w-]{1,128}$/.test(job?.lease||''))) {
        throw new TaskError('NETWORK');
      }
      return job;
    },
    async source(job,dir,signal) {
      const r=await call('/'+job.id+'/source',{job,method:'GET',signal});
      const file=join(dir,'source.spp');
      let size=0,magic=Buffer.alloc(0);
      const check=new Transform({transform(buf,enc,callback){
        size+=buf.length;
        if(size>job.bytes||size>limit.source)return callback(new TaskError('INVALID_SOURCE'));
        if(magic.length<8)magic=Buffer.concat([magic,buf.subarray(0,8-magic.length)]);
        callback(null,buf);
      }});
      await pipeline(r.body,check,createWriteStream(file,{flags:'wx',mode:0o600}),{signal});
      if(size!==job.bytes||magic.toString('hex')!=='d0cf11e0a1b11ae1')throw new TaskError('INVALID_SOURCE');
      return file;
    },
    async send(job,action,body,signal,file) {
      const r=await call('/'+job.id+'/'+action,{job,method:file?'PUT':'POST',body,signal,file});
      if(action==='heartbeat'&&body.applied!==undefined)return r.json();
      await r.body?.cancel();
    }
  };
}

// The model and the geometry library never receive the platform worker credential.
function childEnvironment(dir) {
  const env={TEMP:dir,TMP:dir,PYTHONIOENCODING:'utf-8'};
  for(const name of ['SystemRoot','SystemDrive','ProgramFiles','ProgramFiles(x86)','ProgramW6432','USERPROFILE',
      'APPDATA','LOCALAPPDATA','ProgramData','COMSPEC','USERNAME','COMPUTERNAME','Path','PATHEXT','PUBLIC',
      'SPLM_LICENSE_SERVER','SALT_LICENSE_SERVER','UGS_LICENSE_SERVER','LM_LICENSE_FILE']){
    if(process.env[name])env[name]=process.env[name];
  }
  return env;
}

function subprocess(exe,args,dir,signal,kind,ms,onLine){
  return new Promise((resolveTask,reject)=>{
    signal.throwIfAborted();
    const child=spawn(exe,args,{cwd:dir,env:childEnvironment(dir),stdio:['ignore',onLine?'pipe':'ignore','pipe'],
      windowsHide:true,timeout:ms,signal:onLine ? undefined : signal});
    // A live COM host must run its finally block to close just its own Plant instance.
    function stopLive(){
      try { writeFileSync(join(dir,'stop.live'),'',{flag:'wx'}); }
      catch(error){ if(error.code!=='EEXIST')child.kill(); }
    }
    if(onLine)signal.addEventListener('abort',stopLive,{once:true});
    if(onLine)createInterface({input:child.stdout,crlfDelay:Infinity}).on('line',onLine);
    let info='';
    child.stderr.setEncoding('utf8');
    child.stderr.on('data',chunk=>{info=(info+chunk).slice(-1024)});
    child.once('error',()=>reject(new TaskError(kind)));
    child.once('close',(code,killed)=>{
      signal.removeEventListener('abort',stopLive);
      if(signal.aborted)return reject(signal.reason);
      if(code===0)return resolveTask();
      const key=info.match(/SPP:([A-Z_]+)/)?.[1];
      reject(new TaskError(killed?'TIMEOUT':Object.hasOwn(failures,key)?key:kind));
    });
  });
}

async function readManifest(file,includeOrders=false){
  if((await stat(file)).size>limit.manifest)throw new TaskError('LIMIT');
  const data=JSON.parse((await readFile(file,'utf8')).replace(/^\uFEFF/,''));
  if(!Array.isArray(data.frames)||!data.frames.length||data.frames.length>256)throw new TaskError('NO_FRAMES');
  return includeOrders ? {frames:data.frames,orderSources:data.orderSources} : data.frames;
}
export async function inspect(cfg,dir,source,signal,includeTopology=true,preview=false,includeLabels=true,includeOrders=false){
  const exe=join(process.env.SystemRoot,'System32','WindowsPowerShell','v1.0','powershell.exe');
  const path=join(dir,'frames.json');
  await subprocess(exe,['-NoProfile','-NonInteractive','-ExecutionPolicy','RemoteSigned','-File',join(root,'inspect.ps1'),
    '-Source',source,'-OutputFile',path,'-ProgId',cfg.progId,...(includeTopology?[]:['-SkipTopology']),
    ...(includeLabels?[]:['-SkipLabels']),...(includeOrders&&!preview?['-IncludeOrders']:[]),...(preview?['-PreviewCopy']:[])],dir,signal,'INSPECT_ERROR',255000);
  return readManifest(path,includeOrders&&!preview);
}
async function readGeometry(cfg,dir,source,signal) {
  await subprocess(cfg.python,['-s','-E','-B','-X','utf8',join(root,'geometry','convert.py'),source,
    join(dir,'frames.json'),dir],dir,signal,'GEOMETRY',300000);
  return readManifest(join(dir,'geometry.json'));
}

// Only substitute geometry from a second, private Plant session after proving
// that the frame, instance ordering and classes refer to the same devices.
function sameFrame(a,b) {
  return a && b && a.id===b.id && a.path===b.path && a.parentId===b.parentId &&
    a.controller===b.controller && a.name===b.name && a.objects.length===b.objects.length &&
    a.objects.every((obj,i)=>obj.id===b.objects[i].id && obj.type===b.objects[i].type &&
      obj.name===b.objects[i].name);
}

export async function addPlantPreviews(cfg,dir,source,signal,frames,geometry,
                                       reader=inspect,converter=readGeometry) {
  const candidates=new Set(geometry.filter(g=>!g.hasModel).map(g=>g.id));
  if(!frames.some(f=>candidates.has(f.id) && (f.topology?.nodes.length ?? f.objects.length)))return geometry;
  signal.throwIfAborted();
  const previewDir=join(dir,'generated');
  try {
    await mkdir(previewDir);
    // Never enable model trust or supply an output path from the uploaded SPP.
    const fresh=await reader(cfg,previewDir,source,signal,false,true);
    const copy=join(previewDir,'preview.spp');
    const file=await lstat(copy);
    if(!file.isFile() || file.size<8 || file.size>limit.source)return geometry;
    const attempts=await converter(cfg,previewDir,copy,signal);
    const originals=new Map(frames.map(f=>[f.id,f]));
    const copies=new Map(fresh.map(f=>[f.id,f]));
    const models=new Map(attempts.map(g=>[g.id,g]));
    if(copies.size!==fresh.length || models.size!==attempts.length)return geometry;
    let space=limit.total;
    for(const g of geometry) {
      if(!/^f[1-9][0-9]{0,8}$/.test(g.id))throw new TaskError('GEOMETRY');
      if(g.hasModel)space-=(await lstat(join(dir,g.id+'.glb'))).size;
    }
    const result=[];
    for(const g of geometry) {
      const freshFrame=copies.get(g.id), model=models.get(g.id);
      if(g.hasModel || !model?.hasModel || !sameFrame(originals.get(g.id),freshFrame)){
        result.push(g);
        continue;
      }
      const glb=await lstat(join(previewDir,g.id+'.glb'));
      if(!glb.isFile() || !glb.size || glb.size>Math.min(space,limit.model)){
        result.push(g);
        continue;
      }
      space-=glb.size;
      // Keep the original 2D graph, settings and parameter permissions. Only
      // the preview positions belong to the newly generated coordinate system.
      result.push({...model,previewObjects:freshFrame.objects,
        warning:'Plant 生成的三维预览'+(model.standardCount?' · '+model.standardCount+' 个设备使用 Plant 标准外观':'')+
          (model.warning?' · '+model.warning:'')});
    }
    signal.throwIfAborted();
    return result;
  }catch(error) {
    signal.throwIfAborted();
    console.warn('Plant 三维副本不可用，保留已有模型及二维数据。',Object.hasOwn(failures,error.code)?error.code:'GEOMETRY');
    return geometry;
  }
}

export async function convert(cfg,dir,source,signal,frames) {
  const geometry=await readGeometry(cfg,dir,source,signal);
  return addPlantPreviews(cfg,dir,source,signal,frames ?? await readManifest(join(dir,'frames.json')),geometry);
}

export function mergeFrames(frames, geometry, acceptsTopology=false, acceptsLabels=false) {
  if(!frames.length || frames.length!==geometry.length)throw new TaskError('GEOMETRY');
  const byId=new Map(geometry.map(f=>[f.id,f]));
  const ids=new Set();
  return frames.map(({id,name,path,objects,parentId,controller,topology})=>{
    const g=byId.get(id);
    if(!/^f[1-9][0-9]{0,8}$/.test(id)||ids.has(id)||typeof g?.hasModel!=='boolean')throw new TaskError('GEOMETRY');
    ids.add(id);
    if(acceptsLabels!==true)objects=objects.map(({label,...obj})=>obj);
    if(g.hasModel && g.previewObjects) {
      objects=objects.map(({position:old,...obj},i)=>{
        const position=g.previewObjects[i].position;
        return position ? {...obj,position} : obj;
      });
    }
    // Keep full precision for coordinate-only objects. The GLB and its ground
    // use JT units. Model parameters and 2D XPos/YPos stay in their native units.
    if(g.hasModel && g.positionScale !== undefined && g.positionScale !== 1) {
      const scale=g.positionScale;
      if(scale!==1000 && scale!==.001)throw new TaskError('GEOMETRY');
      objects=objects.map(obj=>{
        if(!obj.position)return obj;
        const position=obj.position.map(value=>value*scale);
        if(!position.every(Number.isFinite))throw new TaskError('GEOMETRY');
        return {...obj,position};
      });
    }
    return {id,name,path,objects,...(parentId?{parentId}:{}),
      ...(acceptsTopology===true && topology ? {topology} : {}),
      ...(typeof controller==='boolean'?{controller}:{}),hasModel:g.hasModel,...(g.warning?{warning:g.warning.slice(0,1024)}:{})};
  });
}

// Send only model data into the Plant subprocess. In particular the job lease,
// platform token and any server-supplied paths stay outside the request file.
import {programRequest} from './behavior-program.mjs';
const attributes=new Set(['ProcTime','SetupTime','Interval','Capacity','Number','Length','Speed']);
function numericSource(text) {
  return typeof text==='string' && /^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[Ee][+-]?[0-9]+)?$/.test(text.trim())
    && Number.isFinite(Number(text));
}
export function simulationRequest(job) {
  const {frameId,seconds,changes,frames}=job;
  const reject=()=>{throw new TaskError('INVALID_REQUEST')};
  if(!Array.isArray(frames)||!frames.length||frames.length>256||
     !Number.isInteger(seconds)||seconds<1||seconds>86400||
     !Array.isArray(changes)||changes.length>500)reject();
  const byId=new Map(frames.map(frame=>[frame.id,frame]));
  if(byId.size!==frames.length||(frameId!=='all'&&!byId.has(frameId)))reject();
  const active=new Set(), eligible=new Set();
  for(const frame of frames) {
    if(!/^f[1-9][0-9]{0,8}$/.test(frame.id)||!Array.isArray(frame.objects))reject();
    const chain=new Set();
    let node=frame;
    while(node) {
      if(chain.has(node.id))reject();
      chain.add(node.id);
      if(node.controller===true)active.add(frame.id);
      if(!node.parentId)break;
      node=byId.get(node.parentId);
      if(!node)reject();
    }
    if(active.has(frame.id)&&(frameId==='all'||chain.has(frameId)))eligible.add(frame.id);
  }
  if(!active.size||(frameId!=='all'&&!active.has(frameId)))throw new TaskError('NO_CONTROLLER');
  const edits=new Set();
  let flow,program;
  for(const entry of changes){
    if(entry.key==='BehaviorProgram'){
      if(flow||program)reject();
      program=programRequest(entry,byId,eligible,frameId,attributes,numericSource,reject);
      continue;
    }
    if(entry.key!=='BehaviorFlow')continue;
    if(program)reject();
    const {frameId:id,objectId,outletId,value,steps}=entry;
    const gate=steps?.[0]?.kind==='waitCount';
    if(flow || !eligible.has(id) || !/^n[1-9][0-9]{0,8}$/.test(objectId) || !/^n[1-9][0-9]{0,8}$/.test(outletId) ||
       !Number.isInteger(value)||value<1||value>(gate?1e6:10000)||!Array.isArray(steps)||steps.length>32)reject();
    const objects=byId.get(id).objects;
    if(objects.find(o=>o.id===objectId)?.type!=='Source'||objects.find(o=>o.id===outletId)?.type!=='Drain')reject();
    if(gate){
      const params=objects.find(o=>o.id===objectId).parameters?.filter(p=>p.key==='Number');
      if(steps.length!==2||steps[0].index!==0||'value' in steps[0]||steps[1]?.index!==1||
         steps[1].kind!=='stopFeed'||steps[1].value!==0||params?.length!==1||!numericSource(params[0].value))reject();
      flow={frameId:id,objectId,outletId,value,steps:[{kind:'waitCount'},{kind:'stopFeed',value:0}]};
      continue;
    }
    let phase=0;
    const legacy=steps.map((step,index)=>{
      if(step.index!==index)reject();
      if(step.kind==='wait' && phase!==1 && Number.isInteger(step.value) && step.value>=0 && step.value<=86400)
        return {kind:'wait',value:step.value};
      if(step.kind==='feedOne' && phase===0)phase=1;
      else if(step.kind==='waitExit' && phase===1)phase=2;
      else reject();
      return {kind:step.kind};
    });
    if(phase!==2)reject();
    flow={frameId:id,objectId,outletId,value,steps:legacy};
  }
  const schedule=[];
  let smtTarget=false,untilComplete=false;
  for(const {frameId:id,objectId,key,value} of changes){
    if(key==='SmtTarget'){
      if(smtTarget||id!==frameId||![1,2].includes(value)||!byId.get(id)?.objects.some(o=>
        o.id===objectId&&o.type==='DataTable'&&o.name==='执行模式'))reject();
      smtTarget=true;
      untilComplete=value===2;
      edits.add([id,objectId,key].join('/'));
      continue;
    }
    if(!/^SmtA(?:[1-9]|1[0-9]|20)$/.test(key))continue;
    const line=byId.get(id), identity=[id,objectId,key].join('/');
    if(!eligible.has(id)||line.parentId!==frameId||byId.get(frameId)?.path!=='.模型.SMT_Orders'||
       !/^line[12]$/.test(line.name)||edits.has(identity)||
       !line.objects.some(o=>o.id===objectId&&o.type==='Drain'&&o.name==='下板机')||
       !Number.isInteger(value)||value<1||value>1e6)reject();
    edits.add(identity);
    schedule.push({line:Number(line.name.at(-1)),product:Number(key.slice(4)),quantity:value});
  }
  if(smtTarget&&!schedule.length)reject();
  if(schedule.length&&(program||flow||changes.some(c=>c.key==='Number')))reject();
  const checked=changes.filter(c=>!edits.has([c.frameId,c.objectId,c.key].join('/'))&&c.key!=='BehaviorFlow'&&c.key!=='BehaviorProgram').map(({frameId:id,objectId,key,value})=>{
    const identity=[id,objectId,key].join('/');
    if(!eligible.has(id)||!/^n[1-9][0-9]{0,8}$/.test(objectId)||
       !attributes.has(key)||edits.has(identity)||!Number.isFinite(value)||value>1e6)reject();
    if(value<0 && !(key==='Number' && value===-1))reject();
    if((['Capacity','Number'].includes(key)&&!Number.isInteger(value))||
       (['Capacity','Length','Speed'].includes(key)&&value===0))reject();
    const obj=byId.get(id).objects.find(o=>o.id===objectId);
    if(!Array.isArray(obj?.parameters) || (key==='Number' && obj.type!=='Source'))reject();
    const parameters=obj.parameters.filter(p=>p.key===key);
    // Older imports can mark numeric constants read-only. Plant rechecks the
    // actual object type, distribution and value on a fresh copy for each run.
    if(parameters.length!==1 || !numericSource(parameters[0].value))reject();
    edits.add(identity);
    return {frameId:id,objectId,key,value};
  });
  return {frameId,seconds,changes:checked,frames,...(schedule.length?{schedule}:{}),...(smtTarget?{smtTarget}:{}),...(flow?{flow}:{}),...(program?{program}:{}),
    ...(untilComplete?{untilComplete}:{}),
    ...(schedule.length && job.acceptsSmtCompletion===true ? {trackCompletion:true} : {}),
    ...(job.acceptsSmtReport===true ? {acceptsSmtReport:true} : {}),
    ...(job.acceptsReplay===true ? {acceptsReplay:true} : {}),
    ...(job.acceptsDynamics===true ? {acceptsDynamics:true} : {}),
    ...(job.live===true ? {live:true} : {})};
}

// Expand only the changed sites. All departures in a sample precede the
// arrivals, so a direct move remains one track even if sites are reordered.
function compactSamples(samples,seconds,budget,poseBudget,getScale) {
  const {step,sites,rows}=samples;
  if(!Number.isInteger(step)||step<1||step>86400||!Array.isArray(sites)||!Array.isArray(rows)||
     sites.some(s=>!/^f[1-9][0-9]{0,8}$/.test(s.frameId)||!/^n[1-9][0-9]{0,8}$/.test(s.objectId)))throw new Error();
  const tracks=new Map(), active=new Set(), occupancy=new Map();
  let last=-1, count=0;
  for(const row of rows) {
    const [stamp,...items]=row.split(';'), t=Number(stamp);
    if(!stamp||!Number.isInteger(t)||t<=last||t%step||t>=seconds)throw new Error();
    last=t;
    const changes=new Map(), leaving=new Set();
    for(const item of items) {
      const [key,...parts]=item.split('|'), slot=Number(key)-1;
      if(!Number.isInteger(slot)||!sites[slot]||changes.has(slot))throw new Error();
      changes.set(slot,parts);
      for(const part of occupancy.get(slot)??[]) {
        active.delete(part);
        leaving.add(part);
      }
    }
    for(const [slot,parts] of changes) {
      const {frameId,objectId}=sites[slot];
      occupancy.set(slot,parts);
      for(const part of parts) {
        if(!part||active.has(part))throw new Error();
        active.add(part);
        if(!tracks.has(part))tracks.set(part,{id:tracks.size+1,points:[]});
        const {points}=tracks.get(part);
        if(leaving.delete(part)) {
          const previous=points.at(-1);
          if(previous[2]===frameId&&previous[3]===objectId)continue;
          previous[1]=t;
        }
        if(++count>budget)throw new Error();
        points.push([t,seconds,frameId,objectId]);
      }
    }
    for(const part of leaving)tracks.get(part).points.at(-1)[1]=t;
  }
  if(!count)throw new Error();
  if(poseBudget)attachMovers(tracks,samples,seconds,step,poseBudget,getScale);
  return {replay:{step,tracks:[...tracks.values()]},count};
}

export function attachReplay(result,enabled,request={}) {
  let budget=50000;
  const poseBudget=request.acceptsDynamics===true?{remaining:20000}:null;
  const getScale=collectDynamics(result,request);
  for(const scope of result.scopes) {
    const {samples}=scope;
    delete scope.samples; // Never transmit raw Plant MU identities.
    delete scope.replay;
    if(enabled!==true||!samples)continue;
    try {
      const {replay,count}=compactSamples(samples,scope.seconds,budget,poseBudget,getScale);
      scope.replay=replay;
      budget-=count;
    } catch {
      result.warnings.push(scope.frameId+' 物料采样无效或超过回放上限，保留出口计数。');
    }
  }
  if(poseBudget&&Buffer.byteLength(JSON.stringify({result}))>limit.manifest) {
    for(const scope of result.scopes)delete scope.dynamics;
    result.warnings.push('设备动态数据超过响应大小限制，保留其他试算数据。');
  }
  if(enabled===true&&Buffer.byteLength(JSON.stringify({result}))>limit.manifest) {
    for(const scope of result.scopes)delete scope.replay;
    result.warnings.push('物料回放数据超过响应大小限制，保留出口计数。');
  }
  if(result.warnings.length>1024) {
    const omitted=result.warnings.length-1023;
    result.warnings.splice(1023,omitted,'另有 '+omitted+' 条仿真提示未列出。');
  }
  return result;
}

export async function simulate(cfg,dir,source,signal,request,sendLive,acknowledge) {
  const feed=request.live===true&&sendLive ? liveFeed(request,attachReplay,sendLive) : null;
  const requestFile=join(dir,'request.json'),output=join(dir,'result.json');
  const json=JSON.stringify(acknowledge&&request.live ? {...request,managedClock:true} : request);
  if(Buffer.byteLength(json)>limit.manifest+1024*1024)throw new TaskError('LIMIT');
  await writeFile(requestFile,json,{encoding:'utf8',flag:'wx',mode:0o600});
  const exe=join(process.env.SystemRoot,'System32','WindowsPowerShell','v1.0','powershell.exe');
  await subprocess(exe,['-NoProfile','-NonInteractive','-ExecutionPolicy','RemoteSigned','-File',join(root,'simulate.ps1'),
    '-Source',source,'-RequestFile',requestFile,'-OutputFile',output,'-ProgId',cfg.progId],
    dir,signal,'SIMULATION_ERROR',request.live ? 259235000 : 255000,feed ? line=>{
      if(/^SPP-CLOCK [0-9]+$/.test(line))acknowledge?.(Number(line.slice(10)));
      else if(/^SPP-PAUSE [0-9]+$/.test(line))acknowledge?.(Number(line.slice(10)),true);
      else feed.line(line);
    } : undefined);
  await feed?.flush();
  if((await stat(output)).size>limit.manifest)throw new TaskError('LIMIT');
  const result=JSON.parse((await readFile(output,'utf8')).replace(/^\uFEFF/,''));
  if(!Array.isArray(result.scopes)||!result.scopes.length||!Array.isArray(result.warnings)){
    throw new TaskError('SIMULATION_ERROR');
  }
  return result;
}

// Plant and Windows file indexing can briefly hold the job directory after COM
// has exited. Retry the whole operation even if a nested file vanished mid-walk.
export async function cleanupJob(base,dir,remove=rm) {
  if(dirname(dir)!==base||!/^twin-plant-[A-Za-z0-9]{6}$/.test(basename(dir))) {
    throw new TaskError('INVALID_REQUEST');
  }
  for(const wait of [0,300,1200,3000,5000]) {
    if(wait)await delay(wait);
    try {
      await remove(dir,{recursive:true,force:true,maxRetries:2,retryDelay:250});
      return;
    }catch(error){
      if(wait===5000)console.error('清理任务目录失败，请检查本机临时文件。',error.code);
    }
  }
}

export async function runJob(cfg,api,job,reader=inspect,converter=convert,runner=simulate) {
  const base=await realpath(tmpdir());
  const dir=await mkdtemp(join(base,'twin-plant-'));
  const controller=new AbortController();
  const {signal}=controller;
  let stage=job.kind==='run'?'simulating':'reading', pending=null;
  const live=job.kind==='run'&&job.live===true;
  let applied=-1,revision=-1,written=0,renewed=Date.now(),pauseAt;
  function publishClock(clock) {
    if(!clock||!Number.isSafeInteger(clock.revision)||clock.revision<0||
       ![0.5,1,2,4,8,16,60,240].includes(clock.speed)||typeof clock.paused!=='boolean')
      throw new TaskError('LIVE_UNAVAILABLE');
    if(clock.revision<revision||clock.revision===revision&&Date.now()-written<10000)return;
    const temp=join(dir,'clock.tmp');
    writeFileSync(temp,JSON.stringify({revision:clock.revision,speed:clock.speed,paused:clock.paused}),{mode:0o600});
    renameSync(temp,join(dir,'clock.live'));
    written=Date.now();
    revision=clock.revision;
  }
  async function heartbeat(next) {
    if(pending)await pending;
    if(next)stage=next;
    pending=api.send(job,'heartbeat',live?{stage,applied,...(pauseAt!==undefined?{pauseAt}:{})}:{stage},signal);
    try {
      const reply=await pending;
      if(live&&!signal.aborted)publishClock(reply);
      if(pauseAt!==undefined&&revision>pauseAt)pauseAt=undefined;
      renewed=Date.now();
    } finally { pending=null; }
  }
  const timer=setInterval(()=>{
    if(!pending)heartbeat().catch(e=>{ if(e.status===409||e.status===403||live&&Date.now()-renewed>90000)controller.abort(); });
  },live ? 300 : 20000);
  try {
    if(!Number.isSafeInteger(job.bytes)||job.bytes<8||job.bytes>limit.source)throw new TaskError('INVALID_SOURCE');
    if(job.kind!=null&&job.kind!=='import'&&job.kind!=='run')throw new TaskError('INVALID_REQUEST');
    const request=job.kind==='run'?simulationRequest(job):null;
    const source=await api.source(job,dir,signal);
    if(request){
      await heartbeat('simulating');
      const sendLive=request.live===true ? async frame=>{
        try {
          await api.send(job,'live',frame,AbortSignal.any([signal,AbortSignal.timeout(1500)]));
        } catch(error) {
          if(error.status===409||error.status===403)controller.abort();
        }
      } : undefined;
      const result=await runner(cfg,dir,source,signal,request,sendLive,(n,pause)=>{
        if(pause)pauseAt=n;else if(n<=revision)applied=Math.max(applied,n);
      });
      signal.throwIfAborted();
      attachReplay(result,request.acceptsReplay,request);
      await api.send(job,'complete',{result},signal);
      console.log('试算完成 · 运行范围 '+result.scopes.length);
      return;
    }
    // Older servers validate a closed schema. Negotiate optional fields independently.
    const acceptsTopology=job.acceptsTopology===true;
    const acceptsLabels=job.acceptsLabels===true;
    const acceptsOrders=job.acceptsOrders===true;
    const data=await reader(cfg,dir,source,signal,acceptsTopology,false,acceptsLabels,acceptsOrders);
    const info=Array.isArray(data) ? data : data.frames;
    await heartbeat('converting');
    // Geometry is optional. A failed JT conversion must not prevent configuration or simulation.
    let geometry;
    try {
      geometry=await converter(cfg,dir,source,signal,info);
    } catch(error) {
      if(signal.aborted||!['GEOMETRY','TIMEOUT'].includes(error.code))throw error;
      geometry=info.map(f=>({id:f.id,hasModel:false,warning:'三维预览不可用，设备配置和试算仍可使用。'}));
    }
    const frames=mergeFrames(info,geometry,acceptsTopology,acceptsLabels);
    const body={frames};
    if(acceptsOrders)body.orderSources=orderSources(data.orderSources,frames);
    if(Buffer.byteLength(JSON.stringify(body))>limit.manifest){
      delete body.orderSources; // Optional hints must never displace model data.
      if(Buffer.byteLength(JSON.stringify(body))>limit.manifest)throw new TaskError('LIMIT');
    }
    await heartbeat('uploading');
    let total=0;
    const generated=new Set(geometry.filter(g=>g.previewObjects).map(g=>g.id));
    for(const frame of frames){
      if(!frame.hasModel)continue;
      const file=join(dir,generated.has(frame.id)?'generated':'',frame.id+'.glb');
      const s=await lstat(file);
      if(!s.isFile()||s.size<=0||s.size>limit.model||(total+=s.size)>limit.total)throw new TaskError('LIMIT');
      await api.send(job,'frames/'+frame.id,{},signal,file);
    }
    await api.send(job,'complete',body,signal);
    console.log('完成 · 框架 '+frames.length+' · 三维模型 '+frames.filter(f=>f.hasModel).length);
  }catch(error){
    const code=Object.hasOwn(failures,error.code)?error.code:'NETWORK';
    if(!signal.aborted&&error.status!==409&&error.status!==403){
      await api.send(job,'fail',{message:failures[code]}).catch(()=>{});
    }
    throw error;
  }finally{
    clearInterval(timer);
    controller.abort();
    await cleanupJob(base,dir);
  }
}

async function main(){
  const cfg=settings(process.env), api=client(cfg);
  const once=process.argv.includes('--once');
  let stopping=false,offline=false;
  for(const s of ['SIGTERM','SIGINT']) process.once(s,()=>{stopping=true;});
  console.log('SPP 解析与试算 · '+cfg.api+' · 串行处理');
  while(!stopping){
    try{
      const job=await api.claim();
      if(offline){ console.log('连接已恢复');offline=false; }
      if(job)await runJob(cfg,api,job);
      else if(!once)await delay(2500);
    }catch(e){
      if(e.name==='AbortError' && !once){
        console.log('任务已停止或租约已失效');
        continue;
      }
      if(!offline||once)console.error(failures[e.code]||failures.NETWORK,e.status?'HTTP '+e.status:'');
      offline=true;
      if(once){process.exitCode=1;break}
      await delay(6000);
    }
    if(once)break;
  }
}
if(process.argv[1]&&import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
  main().catch(e=>{console.error(e.message);process.exitCode=1});
}
