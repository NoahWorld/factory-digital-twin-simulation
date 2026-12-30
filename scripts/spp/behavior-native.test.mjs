// Opt in with TWIN_PLANT_TEST_SPP pointing to a trusted, runnable line.
// Only a temporary copy is opened. No platform accounts or job queue required.
import test from 'node:test';
import assert from 'node:assert/strict';
import {copyFile,mkdtemp} from 'node:fs/promises';
import {join} from 'node:path';
import {tmpdir} from 'node:os';
import {inspect,simulate,simulationRequest,cleanupJob} from './worker.mjs';

const sample=process.env.TWIN_PLANT_TEST_SPP;
const cfg={progId:process.env.TWIN_PLANT_PROGID || 'Tecnomatix.PlantSimulation.RemoteControl.26.6'};
const node=(kind,fields={},...children)=>({kind,...fields,children});
const wait=value=>node('wait',{value});
const log=message=>node('log',{message});
const sequence=(...children)=>node('sequence',{},...children);
function compile(root,frameId){
  const steps=[];
  function emit({children,...fields},parent=-1){
    const index=steps.length;
    steps.push({index,parent,...fields});
    for(const child of children)emit(child,index);
  }
  emit(node('root',{},root));
  return {key:'BehaviorProgram',objectId:'tree',frameId,treeId:'native-test',value:1,
    slots:[{kind:'local',value:0,index:0}],steps};
}

test('Plant executes nested decorators and suppresses delayed effects from cancelled branches',
  {skip:!sample||process.platform!=='win32'},async()=>{
    const dir=await mkdtemp(join(tmpdir(),'twin-plant-'));
    try {
      const copy=join(dir,'test.spp'), signal=AbortSignal.timeout(120000);
      await copyFile(sample,copy);
      const frames=await inspect(cfg,dir,copy,signal);
      const frameId=frames.find(f=>f.controller)?.id;
      assert.ok(frameId,'Model requires a controller');
      const tree=sequence(
        node('set',{slot:0,value:0}),
        node('repeat',{value:2},node('subtree',{},node('add',{slot:0,value:1}))),
        node('guard',{slot:0,op:'==',value:2},node('parallel',{},
          sequence(wait(1),log('one')),sequence(node('device',{slot:0}),log('two')))),
        node('race',{},sequence(wait(1),log('winner')),sequence(wait(4),log('stale race'))),
        node('selector',{},node('retry',{value:2},node('failure')),node('success')),
        node('alwaysSuccess',{},node('failure')),
        node('invert',{},node('timeout',{value:1},sequence(wait(2),log('stale deadline')))),
        node('timeout',{value:2},wait(2)),wait(4),
        node('condition',{slot:0,op:'==',value:2}),log('done'),node('stop'),log('after stop'));
      const request=simulationRequest({frames,frameId,seconds:30,changes:[compile(tree,frameId)]});
      const result=await simulate(cfg,dir,copy,signal,request);
      assert.equal(result.scopes[0].seconds,10);
      assert.deepEqual(result.warnings.filter(m=>m.startsWith('行为树日志 · ')).map(m=>m.slice(8)),
        ['one','two','winner','done']);
    }finally{await cleanupJob(tmpdir(),dir);}
  });
