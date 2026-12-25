// Plant positions are relative to the host device. Its transform is captured
// in the same observation as the moving object, in the current frame's axes.
function vector(a,n) {
  if(!Array.isArray(a)||a.length!==n||!a.every(v=>Number.isFinite(v)&&Math.abs(v)<=1e8)) throw new Error('Invalid pose');
  return a;
}

export function plantQuaternion(rotation) {
  const [degrees,x,y,z]=vector(rotation,4);
  if(degrees===0)return [0,0,0,1];
  const n=Math.hypot(x,y,z);
  if(!n)throw new Error('Invalid axis');
  const angle=degrees*Math.PI/360,s=Math.sin(angle)/n;
  return [x*s,y*s,z*s,Math.cos(angle)];
}

function compose([a,b,c,d],[x,y,z,w]) {
  return [d*x+a*w+b*z-c*y,d*y-a*z+b*w+c*x,d*z+a*y-b*x+c*w,d*w-a*x-b*y-c*z];
}

export function inFrame(position,rotation,hostPosition,hostRotation,scale) {
  const origin=vector(hostPosition,3),s=vector(scale,3);
  const q=plantQuaternion(hostRotation), [i,j,k,w]=q;
  const local=vector(position,3).map((v,n)=>v*s[n]);
  const rotated=compose(compose(q,[...local,0]),[-i,-j,-k,w]);
  const xyz=vector(origin.map((v,n)=>v+rotated[n]),3);
  return [...xyz,...compose(q,plantQuaternion(rotation))].map(n=>Math.round(n*1e7)/1e7);
}

// External MU identities never leave the worker. Only attach observations
// when the same sample places the same MU at the recorded site.
export function attachMovers(tracks,samples,seconds,step,budget={remaining:20000},getScale=()=>1) {
  if(!Array.isArray(samples?.motion)||!samples.motion.length)return;
  const snapshots=new Map();
  let previous=-1,remaining=budget.remaining;
  try {
    for(const row of samples.motion) {
      const [stamp,...items]=row.split(';'),t=Number(stamp);
      if(!stamp||!Number.isInteger(t)||t<=previous||t>=seconds||t%step)return;
      previous=t;
      for(const item of items) {
        const [slot,id,type,...values]=item.split('|');
        const site=samples.sites[Number(slot)-1],track=tracks.get(id);
        const kind=type==='Worker'?'worker':type==='Transporter'?'transporter':undefined;
        if(!kind||!site||!track||values.length!==5||remaining--<=0)return;
        const rowData=snapshots.get(track)??{kind,poses:[],index:0};
        let {index,poses}=rowData;
        while(index<track.points.length&&track.points[index][1]<=t)index++;
        const point=track.points[index];
        if(!point||point[0]>t||point[2]!==site.frameId||point[3]!==site.objectId||
            rowData.kind!==kind||poses.at(-1)?.[0]>=t)return;
        rowData.index=index;
        const pose=inFrame(...values.map(v=>JSON.parse(v)));
        const factor=getScale(site.frameId);
        if(!Number.isFinite(factor)||factor<=0)return;
        for(let n=0;n<3;n++)pose[n]*=factor;
        vector(pose,7);
        poses.push([t,...pose]);
        snapshots.set(track,rowData);
      }
    }
  } catch { return; } // damaged optional poses cannot invalidate station counts
  for(const [track,{kind,poses}] of snapshots)track.mover={kind,poses};
  budget.remaining=remaining;
}
