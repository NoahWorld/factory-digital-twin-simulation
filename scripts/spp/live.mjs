// The child writes private *deltas*. Decode them locally. Only validated,
// anonymized current measurements may be sent to the Java live endpoint.
const limit=1024*1024;
// Java checks the serialized WebSocket envelope again after adding type and
// runId. Leave headroom for its metadata and numeric serialization.
const wireBudget=limit-64*1024;

function addRows(state,delta) {
  if(!delta)return;
  if(!state)state={step:delta.step,sites:delta.sites,rows:[],motion:[]};
  for(const row of delta.rows)state.rows.push(row);
  for(const row of delta.motion??[])state.motion.push(row);
  return state;
}

// The viewer may be far behind Plant at 1x. Send a self-contained timeline
// through the observed time so skipped WebSocket packets do not create gaps.
// Bound oversized previews by omitting whole series, never splicing their endpoints.
function fitFrame(frame) {
  const size=()=>Buffer.byteLength(JSON.stringify(frame));
  const {scope}=frame;
  if(size()>wireBudget)delete scope.replay;
  while(size()>wireBudget&&scope.dynamics?.channels.length>1)
    scope.dynamics.channels.length=Math.floor(scope.dynamics.channels.length/2);
  return size()<=wireBudget;
}

export function liveFeed(request,attachReplay,send) {
  const drains=new Set(request.frames.flatMap(f=>f.objects.filter(o=>o.type==='Drain').map(o=>f.id+'/'+o.id)));
  let current, sequence=0, pending, queued, damaged=false;
  function publish(seconds) {
    const {frameId}=current;
    const scope={frameId,seconds,outputs:[],signals:current.signals,samples:current.samples};
    attachReplay({scopes:[scope],warnings:[]},request.acceptsReplay,request);
    for(const c of scope.dynamics?.channels??[]) {
      if(c.kind==='count'&&drains.has(c.frameId+'/'+c.objectId))
        scope.outputs.push({frameId:c.frameId,objectId:c.objectId,count:c.points.at(-1)[1]});
    }
    const frame={sequence:sequence+1,scope};
    if(!fitFrame(frame))return;
    current.sent=seconds;
    sequence++;
    pending=Promise.resolve(send(frame)).catch(()=>{}).finally(()=>{
      pending=undefined;
      if(queued&&!damaged){
        const last=queued;
        queued=undefined;
        try { publish(last); } catch { damaged=true; }
      }
    });
  }
  return {
    line(text) {
      if(!text.startsWith('SPP-LIVE ')||damaged)return;
      try {
        const delta=JSON.parse(text.slice(9));
        const {frameId,seconds}=delta;
        if(!Number.isFinite(seconds)||seconds<=0||seconds>=request.seconds)return;
        if(current?.frameId!==frameId)current={frameId,bytes:0};
        // Count retained rows only. Empty ticks in long 0.5x sessions are transient.
        if(delta.samples?.sites||delta.signals?.sites||delta.samples?.rows?.length||delta.samples?.motion?.length||delta.signals?.rows?.length)
          current.bytes+=Buffer.byteLength(text);
        if(current.bytes>16*limit)throw new Error('stream size');
        current.signals=addRows(current.signals,delta.signals);
        current.samples=addRows(current.samples,delta.samples);
        // Always consume deltas even when one HTTP request is still pending.
        if(seconds<current.sent)return;
        if(pending) {
          // The last tick before a pause may have no successor for a long time.
          queued=seconds;
          return;
        }
        publish(seconds);
      } catch {
        // Missing a private delta could otherwise fabricate later occupancy.
        damaged=true;
      }
    },
    async flush(){while(pending)await pending;}
  };
}
