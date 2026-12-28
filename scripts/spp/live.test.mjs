import {test} from 'node:test';
import assert from 'node:assert/strict';
import {writeFile} from 'node:fs/promises';
import {join} from 'node:path';
import {liveFeed} from './live.mjs';
import {attachReplay,runJob,simulationRequest,client,settings} from './worker.mjs';

const frames=[{id:'f1',controller:true,objects:[
  {id:'n1',type:'Station',position:[2,0,0]},
  {id:'n2',type:'Drain'},
  {id:'n3',type:'Display'}
]}];
const run={kind:'run',frameId:'f1',seconds:3600,changes:[],frames,bytes:9,live:true,acceptsDynamics:true,acceptsReplay:true};
const sites=frames[0].objects.map(({id})=>({frameId:'f1',objectId:id}));
const start=()=>{
  const meta={sites:[{...sites[0],origin:'[0.002,0,0]'},sites[1],{...sites[2],kind:'display'}],step:1};
  return {
    frameId:'f1',seconds:1.1,
    signals:{...meta,rows:['0;1,4,[0.002,0,0];2,3,0;3,1,V0','1;1,4,[0.003,0,0]']},
    samples:{...meta,rows:['0;1|privateA']}
  };
};
const delta=(seconds,row,parts)=>({
  frameId:'f1',seconds,signals:{rows:row?[row]:[]},samples:{rows:parts?[parts]:[]}
});
const push=(feed,data)=>feed.line('SPP-LIVE '+JSON.stringify(data));

test('live feed emits only bounded anonymous snapshots and preserves changes during backpressure',async()=>{
  let end;
  const gate=new Promise(resolve=>{end=resolve;});
  const sent=[];
  const feed=liveFeed(run,attachReplay,frame=>{sent.push(frame);return gate;});
  push(feed,start());
  push(feed,delta(3.75,'3;2,3,2;1,4,[0.005,0,0]','3;1|privateB'));
  assert.equal(sent.length,1);
  end();
  await feed.flush();
  push(feed,delta(7.02,'7;1,4,[0.010,0,0];3,1,V2'));
  await feed.flush();
  assert.deepEqual(sent.map(f=>f.sequence),[1,2,3]);
  assert.equal(sent[1].scope.seconds,3.75);
  assert.ok(!JSON.stringify(sent).includes('private'));
  const scope=sent[2].scope;
  assert.deepEqual(scope.outputs,[{frameId:'f1',objectId:'n2',count:2}]);
  assert.deepEqual(scope.replay.tracks,[{id:1,points:[[0,3,'f1','n1']]},{id:2,points:[[3,7.02,'f1','n1']]}]);
  assert.deepEqual(scope.dynamics.channels.find(c=>c.kind==='position').points,[[0,[2,0,0]],[1,[3,0,0]],[3,[5,0,0]],[7,[10,0,0]]]);
  assert.deepEqual(scope.dynamics.channels.find(c=>c.kind==='display').points,[[0,0],[7,2]]);
  assert.ok(Buffer.byteLength(JSON.stringify(sent[2]))<1024*1024);
});

test('malformed private deltas stop optional snapshots without inventing intervening data',async()=>{
  const sent=[];
  const feed=liveFeed(run,attachReplay,frame=>sent.push(frame));
  feed.line('informational diagnostics');
  push(feed,start());
  await feed.flush();
  feed.line('SPP-LIVE {');
  push(feed,delta(9,'9;2,3,2'));
  await feed.flush();
  assert.equal(sent.length,1);
});

test('fast simulation has no live callback and a failed live post does not block completion',async()=>{
  for(const live of [true,false,'true',1]) {
    const calls=[];
    const api={
      async source(_job,dir){const file=join(dir,'source.spp');await writeFile(file,'test');return file;},
      async send(_job,action){calls.push(action);if(action==='heartbeat')return {revision:0,speed:1,paused:false};if(action==='live')throw new Error('offline');}
    };
    const job={...run,live};
    assert.equal(simulationRequest(job).live,live===true?true:undefined);
    await runJob({},api,job,assert.fail,assert.fail,async(_cfg,_dir,_file,_signal,_request,publish)=>{
      assert.equal(!!publish,live===true);
      await publish?.({sequence:1,scope:{frameId:'f1',seconds:1,outputs:[]}});
      return {scopes:[{frameId:'f1',seconds:3600,outputs:[]}],warnings:[]};
    });
    assert.deepEqual(calls,live===true?['heartbeat','live','complete']:['heartbeat','complete']);
  }
});

test('the first live observation can precede a full sampling interval',async()=>{
  const sent=[];
  const feed=liveFeed({...run,seconds:1},attachReplay,frame=>sent.push(frame));
  const initial=start();
  initial.seconds=.25;
  initial.signals.rows.length=1;
  push(feed,initial);
  await feed.flush();
  assert.deepEqual(sent[0].scope.dynamics.channels[0].points,[[0,[2,0,0]]]);
  assert.deepEqual(sent[0].scope.replay.tracks[0].points,[[0,.25,'f1','n1']]);
});

test('large live snapshots leave room for the extra Java WebSocket envelope',async()=>{
  const frames=[];
  const feed=liveFeed(run,({scopes:[scope]})=>{
    delete scope.signals;
    delete scope.samples;
    const channels=Array.from({length:2400},(_,i)=>({
      frameId:'f1',objectId:'n'+(i+1),kind:'display',points:[[0,'物'.repeat(116)]]
    }));
    scope.dynamics={step:1,channels};
  },frame=>frames.push(frame));
  push(feed,start());
  await feed.flush();
  assert.ok(frames[0].scope.dynamics.channels.length>0);
  assert.ok(frames[0].scope.dynamics.channels.length<2400);
  const payload=JSON.stringify({type:'snapshot',runId:'run-'+'a'.repeat(36),...frames[0]});
  assert.ok(Buffer.byteLength(payload)<1024*1024);
});

test('whenever many controllers degrade, warnings stay inside the Java result contract',()=>{
  const scope={frameId:'f1',seconds:1,outputs:[{frameId:'f1',objectId:'n2',count:0}]};
  const result=attachReplay({scopes:[scope],warnings:Array(1100).fill('跳过')},true);
  assert.equal(result.warnings.length,1024);
  assert.match(result.warnings.at(-1),/77/);
  assert.equal(result.scopes[0].outputs[0].count,0);
});

test('live publication uses the configured origin, worker secret and active lease',async t=>{
  const cfg=settings({TWIN_PLANT_WORKER_TOKEN:'x'.repeat(32)});
  const fake=t.mock.method(globalThis,'fetch',async(url,options)=>{
    assert.equal(url,'http://127.0.0.1:18080/api/v1/plant-worker/run-test/live');
    assert.equal(options.method,'POST');
    assert.equal(options.redirect,'error');
    assert.equal(options.headers.Origin,'http://127.0.0.1:5173');
    assert.equal(options.headers['X-Plant-Worker'],cfg.token);
    assert.equal(options.headers['X-Plant-Lease'],'current');
    assert.deepEqual(Object.keys(JSON.parse(options.body)),['sequence','scope']);
    return Response.json({accepted:true});
  });
  await client(cfg).send({id:'run-test',lease:'current'},'live',{sequence:1,scope:{frameId:'f1',seconds:.5,outputs:[]}});
  assert.equal(fake.mock.callCount(),1);
});

test('an expired live lease aborts the worker and prevents a stale complete or fail',async()=>{
  const calls=[];
  const api={
    async source(_job,dir){return join(dir,'source.spp');},
    async send(_job,action){calls.push(action);if(action==='heartbeat')return {revision:0,speed:1,paused:false};if(action==='live')throw Object.assign(new Error('lease'),{status:409});}
  };
  await assert.rejects(runJob({},api,run,assert.fail,assert.fail,async(_cfg,_dir,_file,signal,_request,publish)=>{
    await publish({sequence:1,scope:{frameId:'f1',seconds:1,outputs:[]}});
    assert.equal(signal.aborted,true);
    return {scopes:[],warnings:[]};
  }),{name:'AbortError'});
  assert.deepEqual(calls,['heartbeat','live']);
});
