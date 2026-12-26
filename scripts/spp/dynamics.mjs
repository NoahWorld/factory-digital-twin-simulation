import { plantQuaternion } from './mover.mjs';

// Match the _3D readings against the same imported nodes that were scaled
// during JT conversion. No inference from a particular scene or device name.
const kinds=['','', 'state','count','position','rotation','visible'];
const states=new Set(['failed','paused','setup','blocked','working','occupied','idle']);

function xyz(text) {
  const p=JSON.parse(text);
  if(!Array.isArray(p)||p.length!==3||!p.every(Number.isFinite))throw new Error('position');
  return p;
}
function frameScale(sites,frames) {
  const votes=new Map();
  for(const site of sites) {
    if(!site.origin)continue;
    const original=frames.get(site.frameId)?.get(site.objectId);
    if(!Array.isArray(original)||original.length!==3||!original.every(Number.isFinite))continue;
    const raw=xyz(site.origin);
    if(Math.max(...raw.map(Math.abs))<1e-10)continue;
    const factor=[1,1000,.001].find(k=>raw.every((n,i)=>Math.abs(k*n-original[i])<=1e-6*Math.max(Math.abs(original[i]),.001)));
    if(!factor)continue;
    if(!votes.has(site.frameId))votes.set(site.frameId,new Map());
    const counts=votes.get(site.frameId);
    counts.set(factor,(counts.get(factor)??0)+1);
  }
  return new Map([...votes].map(([id,counts])=>[id,[...counts].sort((a,b)=>b[1]-a[1])[0][0]]));
}

function decode(kind,raw,factor) {
  switch(kind) {
    case 'position': {
      const p=xyz(raw).map(v=>v*factor);
      if(p.every(v=>Number.isFinite(v)&&Math.abs(v)<=1e8))return p;
      break;
    }
    case 'rotation': return plantQuaternion(JSON.parse(raw));
    case 'visible': if(raw==='true'||raw==='false')return raw==='true';break;
    case 'state': if(states.has(raw))return raw;break;
    case 'count': if(/^\d+$/.test(raw)&&Number.isSafeInteger(Number(raw)))return Number(raw);break;
    case 'display': case 'variable': case 'chart':
      if(raw.startsWith('S')&&kind!=='chart') {
        const text=raw.slice(1).replaceAll('%7E','~').replaceAll('%3B',';').replaceAll('%25','%')
          .replace(/[\u0000-\u001f\u007f-\u009f]/g,' ').slice(0,128).toWellFormed();
        return text.trim()?text:undefined;
      }
      if(!raw.startsWith('V'))break;
      if(kind!=='chart'&&(raw==='Vtrue'||raw==='Vfalse'))return raw==='Vtrue';
      if(raw.length>1&&Number.isFinite(Number(raw.slice(1))))return Number(raw.slice(1));
  }
}

function parseSignals(signals,seconds,getScale) {
  const {step,sites,rows}=signals;
  if(!Number.isInteger(step)||step<1||step>86400||!Array.isArray(rows))throw new Error('step');
  const all=new Map();
  let last=-1;
  for(const row of rows) {
    const [stamp,...changes]=row.split(';'), t=Number(stamp);
    if(!stamp||!Number.isInteger(t)||t<0||t<last||t>seconds)throw new Error('time');
    last=t;
    for(const delta of changes) {
      const match=/^(\d+),([1-6]),([\s\S]+)$/.exec(delta);
      if(!match)throw new Error('format');
      const [,slot,field,raw]=match,site=sites[Number(slot)-1];
      const {frameId,objectId}=site,kind=kinds[field]||site.kind;
      const key=frameId+'/'+objectId+'/'+kind;
      let value;
      try { value=decode(kind,raw,getScale(frameId)); } catch { continue; }
      if(value===undefined)continue;
      if(!all.has(key))all.set(key,{frameId,objectId,kind,points:[]});
      const {points}=all.get(key);
      if(points.at(-1)?.[0]===t)points.pop();
      points.push([t,value]);
    }
  }
  return {step,channels:[...all.values()]};
}

// Do not silently truncate the end of a shift. Retain both endpoints and thin
// dense channels evenly if necessary. Keep all original outlet statistics.
export function collectDynamics(result,request) {
  const factors=new Map(),getScale=id=>factors.get(id)??1;
  const frames=new Map((request.frames??[]).map(f=>[f.id,new Map(f.objects.map(o=>[o.id,o.position]))]));
  let channelsLeft=3000,pointsLeft=100000;
  for(const scope of result.scopes) {
    const {signals}=scope;
    delete scope.signals;
    delete scope.dynamics;
    if(request.acceptsDynamics!==true||!signals)continue;
    try {
      for(const [id,factor] of frameScale(signals.sites,frames))factors.set(id,factor);
      const data=parseSignals(signals,scope.seconds,getScale);
      const all=data.channels.length;
      if(!all)continue;
      const capacity=Math.min(channelsLeft,Math.floor(pointsLeft/2));
      if(all>capacity) {
        // A station can contribute five series. Avoid filling the whole budget
        // with initial 3D poses before later devices get their state and count.
        const priority=c=>['position','rotation','visible'].includes(c.kind)
          ? (c.points.length>1?1:2) : 0;
        data.channels.sort((a,b)=>priority(a)-priority(b));
        data.channels.length=capacity;
      }
      let total=data.channels.reduce((n,c)=>n+c.points.length,0);
      if(total>pointsLeft||all!==data.channels.length)
        result.warnings.push(scope.frameId+' 动态数据量较大，已按上限精简采样。');
      if(total>pointsLeft) {
        const ratio=(pointsLeft-2*data.channels.length)/total;
        total=0;
        for(const channel of data.channels) {
          const a=channel.points, n=Math.max(2,Math.floor(a.length*ratio));
          if(a.length>n)channel.points=Array.from({length:n},(_,i)=>a[Math.round(i*(a.length-1)/(n-1))]);
          total+=channel.points.length;
        }
      }
      if(total)scope.dynamics=data;
      channelsLeft-=data.channels.length;
      pointsLeft-=total;
    } catch {
      result.warnings.push(scope.frameId+' 动态数据格式异常，保留其他试算数据。');
    }
  }
  return getScale;
}
