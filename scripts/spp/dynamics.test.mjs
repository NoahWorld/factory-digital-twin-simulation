import test from 'node:test';
import assert from 'node:assert/strict';
import { simulationRequest, attachReplay } from './worker.mjs';

const request={frameId:'f1',seconds:20,changes:[],frames:[
  {id:'f1',controller:true,objects:[{id:'n1',position:[1,2,3]},{id:'n2'},{id:'n3'}]},
  {id:'f2',parentId:'f1',objects:[{id:'n1',position:[1,2,3]}]}
]};
function makeScope() {
  return {frameId:'f1',seconds:20,outputs:[{frameId:'f1',objectId:'n4',count:2}],
    signals:{step:2,sites:[
      {frameId:'f1',objectId:'n1',kind:'display',origin:'[0.001,0.002,0.003]'},
      {frameId:'f1',objectId:'n2',kind:'variable'},
      {frameId:'f1',objectId:'n3',kind:'chart'},
      {frameId:'f2',objectId:'n1',origin:'[1000,2000,3000]'}
    ],rows:[
      '0;1,1,V0;1,4,[0.001,0.002,0.003];1,5,[90,0,0,1];1,6,true;2,1,S100%25%3B%7E;3,1,V10;4,4,[1000,2000,3000];4,2,blocked;4,3,3',
      '2;1,1,V2;1,4,[0.002,0.002,0.003];2,1,Vfalse;4,4,[2000,2000,3000];4,2,working',
      '20;1,6,false;3,1,V12'
    ]}};
}

test('dynamic capability negotiates independently of MU recording and discards raw channels',()=>{
  for(const acceptsDynamics of [true,1,null,false,'true']) {
    const input=simulationRequest({...request,acceptsDynamics});
    assert.equal(input.acceptsDynamics,acceptsDynamics===true?true:undefined);
    assert.equal(input.acceptsReplay,undefined);
    const scope=makeScope();
    const result=attachReplay({scopes:[scope],warnings:[]},false,input);
    assert.deepEqual(result.warnings,[]);
    assert.equal('signals' in scope,false);
    assert.equal(!!scope.dynamics,acceptsDynamics===true);
  }
});

test('dynamic properties preserve initial poses, changed values, scales per frame and terminal samples',()=>{
  const scope=makeScope();
  attachReplay({scopes:[scope],warnings:[]},false,{...request,acceptsDynamics:true});
  const find=(kind,frameId='f1')=>scope.dynamics.channels.find(c=>c.frameId===frameId&&c.kind===kind).points;
  assert.deepEqual(find('position'),[[0,[1,2,3]],[2,[2,2,3]]]);
  assert.deepEqual(find('position','f2'),[[0,[1,2,3]],[2,[2,2,3]]]);
  assert.deepEqual(find('visible'),[[0,true],[20,false]]);
  assert.deepEqual(find('display'),[[0,0],[2,2]]);
  assert.deepEqual(find('variable'),[[0,'100%;~'],[2,false]]);
  assert.deepEqual(find('chart'),[[0,10],[20,12]]);
  assert.deepEqual(find('state','f2'),[[0,'blocked'],[2,'working']]);
  assert.deepEqual(find('count','f2'),[[0,3]]);
  const [x,y,z,w]=find('rotation')[0][1];
  assert.equal(x+y,0);
  assert.ok(Math.abs(z-Math.SQRT1_2)<1e-12&&Math.abs(w-z)<1e-12);
});

test('broken signals do not drop measured outputs or valid independent material tracks',()=>{
  const scope=makeScope();
  scope.signals.rows.push('2;1,1,V1');
  scope.samples={sites:[{frameId:'f1',objectId:'n1'}],step:1,rows:['0;1|private','10;1']};
  const result=attachReplay({scopes:[scope],warnings:[]},true,{...request,acceptsDynamics:true});
  assert.equal(result.warnings.length,1);
  assert.equal(scope.dynamics,undefined);
  assert.equal(scope.outputs[0].count,2);
  assert.deepEqual(scope.replay.tracks,[{id:1,points:[[0,10,'f1','n1']]}]);
  assert.equal(JSON.stringify(result).includes('private'),false);
});

test('each dynamic series stays bounded without losing either end of the shift',()=>{
  const scope=makeScope();
  scope.seconds=60000;
  scope.signals.step=1;
  scope.signals.rows=Array.from({length:60001},(_,t)=>t+';1,1,V'+t+';2,1,V'+t);
  const result=attachReplay({scopes:[scope],warnings:[]},false,{...request,acceptsDynamics:true});
  assert.equal(result.warnings.length,1);
  assert.ok(scope.dynamics.channels.reduce((n,c)=>n+c.points.length,0)<=100000);
  for(const channel of scope.dynamics.channels) {
    assert.deepEqual(channel.points[0],[0,0]);
    assert.deepEqual(channel.points.at(-1),[60000,60000]);
  }
});

test('1,200 sites keep all working states and counters ahead of redundant 3D poses',()=>{
  const sites=Array.from({length:1200},(_,i)=>({frameId:'f1',objectId:'n'+(i+1)}));
  const initial=sites.map((_,i)=>{
    const n=i+1;
    return `;${n},2,idle;${n},3,0;${n},4,[0,0,0];${n},5,[90,0,0,1];${n},6,true`;
  }).join('');
  const rows=['0'+initial];
  for(let t=1;t<=100;t++)rows.push(t+sites.map((_,i)=>`;${i+1},3,${t}`).join(''));
  rows.push('100;1200,2,working;1200,4,[3,2,1]');
  const scope={frameId:'f1',seconds:100,outputs:[],signals:{sites,step:1,rows}};
  const result=attachReplay({scopes:[scope],warnings:[]},false,{...request,acceptsDynamics:true});
  const channels=scope.dynamics.channels;
  assert.equal(result.warnings.length,1);
  assert.equal(channels.length,3000);
  assert.ok(channels.reduce((n,c)=>n+c.points.length,0)<=100000);
  for(const kind of ['state','count']) {
    const ids=new Set(channels.filter(c=>c.kind===kind).map(c=>c.objectId));
    assert.equal(ids.size,1200);
  }
  const last=kind=>channels.find(c=>c.objectId==='n1200'&&c.kind===kind).points.at(-1);
  assert.deepEqual(last('state'),[100,'working']);
  assert.deepEqual(last('count'),[100,100]);
  assert.deepEqual(last('position'),[100,[3,2,1]]);
});
