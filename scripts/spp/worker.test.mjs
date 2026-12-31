import { test } from 'node:test';
import { execFileSync } from 'node:child_process';
import assert from 'node:assert/strict';
import { access, writeFile, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import { settings, addPlantPreviews, mergeFrames, runJob, simulationRequest, attachReplay, cleanupJob } from './worker.mjs';

test('two-line workshop maps each product cell only to its own line',()=>{
  const frames=[{id:'f1',path:'.模型.SMT_Orders',controller:true,objects:[]},
    ...[1,2].map(n=>({id:'f'+(n+1),name:'line'+n,parentId:'f1',objects:[{id:'n7',type:'Drain',name:'下板机'}]}))];
  const cell={frameId:'f3',objectId:'n7',key:'SmtA20',value:9};
  const run=(...changes)=>simulationRequest({frames,seconds:3600,frameId:'f1',changes});
  assert.equal(simulationRequest({frames,seconds:3600,frameId:'f1',changes:[cell],acceptsSmtReport:true}).acceptsSmtReport,true);
  assert.equal(run(cell).acceptsSmtReport,undefined);
  assert.deepEqual(run(cell).schedule,[{line:2,product:20,quantity:9}]);
  assert.throws(()=>run(cell,cell));
  const target={frameId:'f1',objectId:'n4',key:'SmtTarget',value:1};
  assert.throws(()=>run(cell,target));
  frames[0].objects.push({id:'n4',type:'DataTable',name:'执行模式'});
  assert.equal(run(cell).smtTarget,undefined);
  assert.equal(run(cell,target).smtTarget,true);
  assert.deepEqual(run(cell,target).changes,[]);
  assert.throws(()=>run(target));
  assert.throws(()=>run(cell,target,target));
  assert.equal(run(cell,{...target,value:2}).untilComplete,true);
  assert.throws(()=>run(cell,{...target,value:3}));
  for(const change of [{key:'SmtA21'},{value:0},{value:1.1},{objectId:'n9'}])
    assert.throws(()=>run({...cell,...change}));
});

const job = { id: 'example', lease: 'owner', bytes: 512 };
const info = [
  { id: 'f1', name: '装配', path: '.Layouts.Assembly', objects: [{ id: 'n1', type: 'Station' }] },
  { id: 'f2', name: '检测', path: '.Layouts.Test', objects: [{ id: 'n2', type: 'Buffer' }] },
];
const geometry = [
  { id: 'f2', hasModel: false, warning: '缺少 JT' },
  { id: 'f1', hasModel: true },
];

function harness(expected=job) {
  const events = [];
  const api = {
    async source(current, dir) {
      assert.equal(current, expected);
      this.dir = dir;
      const path = join(dir, 'source.spp');
      await writeFile(path, Buffer.alloc(current.bytes));
      return path;
    },
    async send(current, action, body, signal, file) {
      assert.equal(current, expected);
      if (file) {
        assert.equal(file, join(this.dir, 'f1.glb'));
        assert.equal(await readFile(file, 'utf8'), 'glTF');
      }
      events.push({ action, body });
    }
  };
  return { api, events };
}

test('requires a private key and disallows non-local HTTP and URL paths', () => {
  const env = { TWIN_PLANT_WORKER_TOKEN: 'x'.repeat(32) };
  assert.throws(() => settings({}));
  assert.throws(() => settings({ TWIN_PLANT_WORKER_TOKEN: 'short' }));
  assert.throws(() => settings({ ...env, TWIN_PLANT_API: 'http://server.test' }));
  assert.throws(() => settings({ ...env, TWIN_PLANT_ORIGIN: 'https://web.test/path' }));
  assert.equal(settings(env).api, 'http://127.0.0.1:18080/api/v1/plant-worker');
  assert.equal(settings({ ...env, TWIN_PLANT_API: 'https://server.test/' }).api,
    'https://server.test/api/v1/plant-worker');
});

test('maps frames by id and rejects missing, duplicate and path-like ids', () => {
  const frames = mergeFrames(info, geometry);
  assert.equal(frames[0].hasModel, true);
  assert.equal(frames[1].warning, '缺少 JT');
  assert.throws(() => mergeFrames(info, []), /GEOMETRY/);
  assert.throws(() => mergeFrames([info[0], info[0]], geometry), /GEOMETRY/);
  assert.throws(() => mergeFrames(info, [geometry[0], geometry[0]]), /GEOMETRY/);
  assert.throws(() => mergeFrames([{id: '../f1'}], [{id: '../f1', hasModel: true}]), /GEOMETRY/);
});

test('uploads only real models and preserves metadata for other frames', async () => {
  const { api, events } = harness();
  await runJob({}, api, job, async () => info, async (_, dir) => {
    await writeFile(join(dir, 'f1.glb'), 'glTF');
    return geometry;
  });
  assert.deepEqual(events.map(e => e.body.stage ?? e.action),
    ['converting', 'uploading', 'frames/f1', 'complete']);
  assert.deepEqual(events.at(-1).body.frames, mergeFrames(info, geometry));
  await assert.rejects(access(api.dir), {code:'ENOENT'});
});

test('reports a sanitized failure and cleans temporary files if inspection fails', async () => {
  const { api, events } = harness();
  await assert.rejects(runJob({}, api, job, async () => {
    throw Object.assign(new Error('confidential path'), {code: 'INSPECT_ERROR'});
  }), /confidential path/);
  assert.deepEqual(events.map(e => e.action), ['fail']);
  assert.doesNotMatch(events.at(-1).body.message, /confidential/);
  await assert.rejects(access(api.dir), {code:'ENOENT'});
});

test('a lost lease stops work and cannot fail the new owner', async () => {
  const { api, events } = harness();
  const send = api.send.bind(api);
  api.send = async (...args) => {
    await send(...args);
    throw Object.assign(new Error('lease'), {status: 409});
  };
  await assert.rejects(runJob({}, api, job, async () => info, async () => assert.fail()), /lease/);
  assert.deepEqual(events.map(e => e.action), ['heartbeat']);
  await assert.rejects(access(api.dir), {code:'ENOENT'});
});

test('rejects oversized work before downloading the source', async () => {
  const { api } = harness();
  const events = [];
  api.send = async (_, action) => { events.push(action); };
  await assert.rejects(runJob({}, api, {...job, bytes: 101*1024*1024}), /INVALID_SOURCE/);
  assert.equal(api.dir, undefined);
  assert.deepEqual(events, ['fail']);
});

const station = {
  id: 'n1', name: '设备', type: 'Station',
  parameters: [{key:'ProcTime', value:'5', unit:'s', editable:true},
               {key:'SetupTime', value:'分布 Norm', editable:false}]
};
const group = [
  {...info[0], controller:true, objects:[station]},
  {...info[1], controller:false, parentId:'f1', objects:[station]},
  {id:'f3', name:'模板', path:'.Components.Template', controller:false, objects:[station]}
];
const run = {
  ...job, kind:'run', seconds:3600, frameId:'f2', frames:group,
  changes:[{frameId:'f2', objectId:'n1', key:'ProcTime', value:1}]
};

test('retains hierarchy and configuration when optional geometry is unavailable', async () => {
  const {api, events}=harness();
  await runJob({}, api, job, async()=>group, async()=>{
    throw Object.assign(new Error('confidential path'),{code:'GEOMETRY'});
  });
  const {frames}=events.at(-1).body;
  assert.equal(frames[0].controller,true);
  assert.equal(frames[1].parentId,'f1');
  assert.equal(frames[1].controller,false);
  assert.equal(frames[1].objects[0].parameters[0].editable,true);
  assert.ok(frames.every(f=>!f.hasModel && !f.warning.includes('confidential')));
});

test('accepts an unchanged baseline and edits beneath a shared event controller', () => {
  assert.deepEqual(simulationRequest({...run, frameId:'all', changes:[]}).changes, []);
  assert.deepEqual(simulationRequest({...run, frameId:'f1'}).changes,run.changes);
  assert.deepEqual(simulationRequest(run).changes,run.changes);
  assert.throws(()=>simulationRequest({...run, frameId:'f3'}),/NO_CONTROLLER/);
  assert.throws(()=>simulationRequest({...run, frames:[{...group[0],parentId:'f2'},group[1]]}),/INVALID_REQUEST/);
});

test('behavior program lowers ordered nodes independently, and rejects malformed references',()=>{
  const objects=[{id:'n1',type:'Source',parameters:[{key:'Number',value:'60'}]},{id:'n2',type:'Drain'}];
  const frames=[{...group[0],objects},{...group[1],objects,controller:true,parentId:undefined}];
  const slots=[{kind:'Number',frameId:'f1',objectId:'n1'},{kind:'count',frameId:'f1',objectId:'n2'},{kind:'local'}]
    .map((s,index)=>({index,value:0,...s}));
  const steps=[[-1,'root'],[0,'parallel'],[1,'subtree'],[2,'sequence'],
    [3,'condition',{slot:1,op:'>=',value:8,until:true}],[3,'set',{slot:0,value:0}],
    [1,'race'],[6,'log',{message:'"literal text"'}],[6,'add',{slot:2,value:1}]]
    .map(([parent,kind,options],index)=>({parent,kind,index,...options}));
  const tree={key:'BehaviorProgram',frameId:'f1',objectId:'tree',value:1,treeId:'demo',slots,steps};
  const parse=(...changes)=>simulationRequest({...run,frameId:'all',frames,changes});
  const {program,changes}=parse(tree);
  assert.deepEqual(changes,[]);
  assert.deepEqual(program.nodes[1].children,[3,7]);
  assert.deepEqual(program.nodes[4],{parent:4,children:[],kind:'condition',slot:2,value:8,op:'>=',until:true});
  assert.deepEqual(program.nodes[6].children,[8,9]);
  assert.equal(program.nodes[7].message,'"literal text"');
  for(const [where,i,change] of [
    ['steps',2,{parent:8}],['steps',2,{kind:'root'}],['steps',6,{kind:'unknown'}],['steps',8,{parent:3}],
    ['steps',4,{op:'bad'}],['steps',4,{slot:0}],['steps',5,{slot:1}],['steps',8,{value:Infinity}],
    ['slots',0,{objectId:'n2'}],['slots',1,{frameId:'f2'}],['slots',2,{index:1}],
  ]){
    const edited=structuredClone(tree);
    Object.assign(edited[where][i],change);
    assert.throws(()=>parse(edited),/INVALID_REQUEST/);
  }
  assert.throws(()=>parse(tree,tree),/INVALID_REQUEST/);
});

test('behavior flow uses typed endpoints and an ordered bounded program only',()=>{
  const obj=[{id:'n1',type:'Source'},{id:'n2',type:'Drain'}];
  const flow={key:'BehaviorFlow',frameId:'f1',objectId:'n1',outletId:'n2',value:3,treeId:'example',
    steps:[{index:0,kind:'feedOne'},{index:1,kind:'waitExit'},{index:2,kind:'wait',value:5}]};
  const parse=(...changes)=>simulationRequest({...run,frameId:'all',frames:[{...group[0],objects:obj}],changes});
  const request=parse(flow);
  assert.deepEqual(request.changes,[]);
  assert.deepEqual(request.flow.steps,[{kind:'feedOne'},{kind:'waitExit'},{kind:'wait',value:5}]);
  for(const extra of [{outletId:'n1'},{objectId:'n2'},{value:0},{value:10001},{steps:flow.steps.slice(0,1)},
    {steps:[...flow.steps,{index:3,kind:'unexpected'}]},{steps:[...flow.steps,{index:3,kind:'wait',value:-1}]}])
    assert.throws(()=>parse({...flow,...extra}),/INVALID_REQUEST/);
  assert.throws(()=>parse(flow,flow),/INVALID_REQUEST/);
  const gated={...flow,value:200,steps:[{index:0,kind:'waitCount'},{index:1,kind:'stopFeed',value:0}]};
  assert.throws(()=>parse(gated),/INVALID_REQUEST/);
  obj[0].parameters=[{key:'Number',value:'60'}];
  assert.deepEqual(parse(gated).flow.steps,[{kind:'waitCount'},{kind:'stopFeed',value:0}]);
  for(const extra of [{value:0},{value:1.5},{value:1e6+1},{outletId:'n1'},{steps:[...gated.steps,{index:2,kind:'feedOne'}]},
    {steps:[gated.steps[0],{...gated.steps[1],value:1}]},{steps:[gated.steps[0],{index:1,kind:'waitExit'}]}])
    assert.throws(()=>parse({...gated,...extra}),/INVALID_REQUEST/);
});

function parameterRun(type,key,source,value,flags={}) {
  const parameters=[{key,value:source,...flags}];
  return {...run,frameId:'f1',
    frames:[{...group[0],objects:[{...station,type,parameters}]}],
    changes:[{frameId:'f1',objectId:'n1',key,value}]};
}

test('numeric standard fields from old manifests permit attempts without an editable grant',()=>{
  for(const [type,key,source,value] of [
    ['Station','ProcTime','1.2E+2',1],['Station','SetupTime','0',0],
    ['Source','Interval','0.5',1.5],['Source','Number','-1',100],['Source','Number','100',-1],['Source','Number','60',0],
    ['ParallelStation','Capacity','5',1],['Store','Capacity','10',30],
    ['Track','Length','3',.25],['Conveyor','Speed','0',.5]
  ]) {
    for(const flags of [{},{editable:false},{editable:true}]) {
      const legacy=parameterRun(type,key,source,value,flags);
      assert.deepEqual(simulationRequest(legacy).changes,legacy.changes);
    }
  }
});

test('an editable flag cannot authorize non-numeric sources or invalid replacements',()=>{
  for(const source of ['',' ',null,false,{},'0:12','NaN','0x10','Infinity','1e309','分布 Norm']) {
    assert.throws(()=>simulationRequest(parameterRun('Station','ProcTime',source,1,{editable:true})),/INVALID_REQUEST/);
  }
  for(const [type,key,values] of [
    ['Station','Unknown',[1]],['Station','Number',[-1,1]],['Station','ProcTime',[-1,1e7]],
    ['Source','Number',[-2,-0.5,1.2]],['Buffer','Capacity',[-1,0,1.2]],
    ['Track','Length',[0,-1]],['Line','Speed',[0,-1]]
  ]) {
    for(const value of values) {
      assert.throws(()=>simulationRequest(parameterRun(type,key,'3',value)),/INVALID_REQUEST/);
    }
  }
  const repeated=parameterRun('Station','ProcTime','1',5);
  repeated.frames[0].objects[0].parameters.push({key:'ProcTime',value:'3'});
  assert.throws(()=>simulationRequest(repeated),/INVALID_REQUEST/);
});

test('Plant revalidates a legacy request and rejects distributions, failed writes and recipe overrides',
  {skip:process.platform!=='win32'},()=>{
    // Import only the declarations in these local scripts. Do not open a model or start Plant.
    const check = `
      $ErrorActionPreference='Stop'
      foreach ($file in @('plant-runtime.ps1','inspect.ps1','simulate.ps1','behavior-program.ps1','behavior-flow.ps1','replay.ps1','dynamics.ps1','live.ps1')) {
        $errors=$null
        $ast=[Management.Automation.Language.Parser]::ParseFile((Resolve-Path $file).Path,[ref]$null,[ref]$errors)
        if ($errors) { throw $errors[0] }
        foreach ($node in $ast.EndBlock.Statements) {
          if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
            . ([scriptblock]::Create($node.Extent.Text))
          }
        }
      }
      $ci=[Globalization.CultureInfo]::InvariantCulture
      $old=@{frameId='f1';objectId='n1';outletId='n2';value=4;steps=@(@{kind='feedOne'},@{kind='waitExit'})}
      $program=Convert-LegacyFlow $old
      if ($program.nodes[1].kind -ne 'repeat' -or $program.nodes[2].children[1] -ne 5 -or $program.nodes[4].objectId -ne 'n2') {throw 'legacy sequence'}
      $old.steps=@(@{kind='waitCount'},@{kind='stopFeed';value=0})
      $program=Convert-LegacyFlow $old
      if ($program.slots[0].objectId -ne 'n2' -or $program.nodes[2].value -ne 4 -or $program.nodes[3].kind -ne 'set') {throw 'legacy count'}
      $stationTypes=@('Station','ParallelStation')
      if (!(Test-ManifestNumber '1e-3') -or (Test-ManifestNumber '1e309') -or (Test-ManifestNumber 'x')) { throw 'source' }
      if (!(Test-PlantParameter Number (-1)) -or !(Test-PlantParameter Number 0) -or (Test-PlantParameter Capacity 0)) { throw 'count' }
      if (!(Test-PlantCandidate ParallelStation Capacity 5 $null) -or (Test-PlantCandidate Station Number (-1) $null)) { throw 'type' }
      if ((Test-PlantCandidate Station ProcTime 7 $null) -or (Test-PlantCandidate Station ProcTime 7 'Norm')) { throw 'distribution' }
      $request=@{frameId='all';changes=@(@{frameId='f1';objectId='n1';key='ProcTime';value=5})}
      $byId=@{f1=@{id='f1';controllerId='f1';ref='basis.node(2)'}}
      $manifest=@{f1=@{n1=@{id='n1';name='x';type='Station';parameters=@(@{key='ProcTime';value='10';editable=$false})}}}
      $change=Get-ValidatedChanges
      function Check-Deadline {}
      $plant=[pscustomobject]@{time=10;distribution='Const';writable=$true}
      $plant | Add-Member ScriptMethod GetValue { param($key)
        if ($key -eq 'basis.node(2).node(1).SetupTime.Type') { return 'Norm' }
        if ($key -eq 'basis.node(2).node(1).ProcTime.Type') { return $this.distribution }
        if ($key -eq 'basis.node(2).node(1).ProcTime') { return $this.time }
      }
      $plant | Add-Member ScriptMethod SetValue { param($key,$value)
        if (!$this.writable) { throw 'write failed' }
        if ($key -eq 'basis.node(2).node(1).ProcTime') { $this.time=$value }
      }
      function Inspect-Value($key) {
        if ($key -eq 'basis.node(2).node(1).name') { return 'x' }
        if ($key -eq 'basis.node(2).node(1).internalClassType') { return 'Station' }
        throw 'unexpected field'
      }
      $fields=@(Inspect-Parameters 'basis.node(2).node(1)' Station $true)
      if (!$fields[0].editable -or $fields[1].editable) { throw 'numeric constant not offered' }
      Set-Change $change
      Assert-ChangesApplied @($change)
      if ($plant.time -ne 5) { throw 'wrong value' }
      $plant.time=10
      try { Assert-ChangesApplied @($change); throw 'missed override' }
      catch { if ($_.Exception.Message -ne 'PARAMETER_OVERRIDDEN') { throw } }
      $plant.writable=$false
      try { Set-Change $change; throw 'missed write error' }
      catch { if ($_.Exception.Message -ne 'PARAMETER_REJECTED') { throw } }
      $plant.writable=$true
      $plant.distribution='Norm'
      try { Set-Change $change; throw 'missed distribution' }
      catch { if ($_.Exception.Message -ne 'PARAMETER_REJECTED') { throw } }
      exit 0
    `;
    execFileSync(join(process.env.SystemRoot,'System32','WindowsPowerShell','v1.0','powershell.exe'),
      ['-NoProfile','-NonInteractive','-Command',check],{cwd:import.meta.dirname,windowsHide:true,timeout:15000});
  });

test('rejects off-scope, non-numeric, duplicate and invalid changes', () => {
  for(const patch of [{key:'SetupTime'}, {key:'unknown'}, {frameId:'f1'}, {frameId:'f3'},
                      {objectId:'n999'}, {value:-1}, {value:'1'}, {value:Infinity}]) {
    assert.throws(()=>simulationRequest({...run,changes:[{...run.changes[0],...patch}]}),/INVALID_REQUEST/);
  }
  assert.throws(()=>simulationRequest({...run, changes:[...run.changes,...run.changes]}),/INVALID_REQUEST/);
  assert.throws(()=>simulationRequest({...run, seconds:0}),/INVALID_REQUEST/);
});

test('simulation sends only scoped model data and publishes measured outputs without re-importing', async () => {
  const {api, events}=harness(run);
  const result={
    scopes:[{frameId:'f1',seconds:3600,outputs:[{frameId:'f2',objectId:'n3',count:34}]}],
    warnings:['使用上级控制器']
  };
  await runJob({}, api, run, assert.fail, assert.fail, async (_,dir,source,signal,input)=>{
    assert.equal(dir,api.dir);
    assert.equal(source,join(dir,'source.spp'));
    assert.deepEqual(Object.keys(input).sort(),['changes','frameId','frames','seconds']);
    assert.equal(input.changes[0].value,1);
    assert.equal(signal.aborted,false);
    return result;
  });
  assert.deepEqual(events,[{action:'heartbeat',body:{stage:'simulating'}},{action:'complete',body:{result}}]);
  await assert.rejects(access(api.dir), {code:'ENOENT'});
});

test('only an explicit replay capability enables same-run MU sampling', async()=>{
  for (const flag of [true,false,1,'true',null]) {
    const current={...run,acceptsReplay:flag};
    const {api,events}=harness(current);
    await runJob({},api,current,assert.fail,assert.fail,async(_cfg,_dir,_source,_signal,input)=>{
      assert.equal(input.acceptsReplay,flag===true?true:undefined);
      return {
        scopes:[{frameId:'f1',seconds:3600,outputs:[],samples:{
          step:1,sites:[{frameId:'f2',objectId:'n1'}],rows:['1;1|privateName','10;1']
        }}],warnings:[]
      };
    });
    const {result}=events.at(-1).body;
    assert.ok(!JSON.stringify(result).includes('privateName'));
    assert.equal('samples' in result.scopes[0],false);
    assert.equal(!!result.scopes[0].replay,flag===true);
  }
});

test('simultaneous moves, parallel occupancy, missing intervals and separate controller identities',()=>{
  const sites=[{frameId:'f1',objectId:'n1'},{frameId:'f2',objectId:'n1'}];
  const result=attachReplay({warnings:[],scopes:[
    {frameId:'f1',seconds:12,outputs:[],samples:{step:2,sites,rows:[
      '0;1|A|B;2|C','2;1|B|C;2|A','4;1|C','6;1|B|C','8;2'
    ]}},
    {frameId:'f3',seconds:12,outputs:[],samples:{
      step:3,sites:[{frameId:'f3',objectId:'n2'}],rows:['3;1|A']
    }}
  ]},true);
  assert.deepEqual(result.warnings,[]);
  assert.deepEqual(result.scopes.map(s=>s.replay),[
    {step:2,tracks:[
      {id:1,points:[[0,2,'f1','n1'],[2,8,'f2','n1']]},
      {id:2,points:[[0,4,'f1','n1'],[6,12,'f1','n1']]},
      {id:3,points:[[0,2,'f2','n1'],[2,12,'f1','n1']]}
    ]},
    {step:3,tracks:[{id:1,points:[[3,12,'f3','n2']]}]}
  ]);
});

test('bad sampling data never replaces genuine outlet counts or emits partial tracks',()=>{
  const sites=[{frameId:'f1',objectId:'n1'},{frameId:'f1',objectId:'n2'}];
  for(const rows of [[],['0;1|A;2|A'],['0;1|A','1;2|A'],['0;1|A;1|B'],
    ['0;1|A','4;1'],['2;1|A','1;1'],['1;3|A'],['0;1|']]) {
    const scope={frameId:'f1',seconds:4,outputs:[{frameId:'f1',objectId:'n3',count:9}]};
    const result=attachReplay({warnings:[],scopes:[{...scope,samples:{step:1,sites,rows}}]},true);
    assert.deepEqual(result.scopes,[scope]);
    assert.equal(result.warnings.length,1);
  }
});

test('global replay budget preserves 50000 intervals and keeps subsequent scope statistics',()=>{
  const first={frameId:'f1',seconds:86400,outputs:[],samples:{
    step:3,sites:[{frameId:'f1',objectId:'n1'},{frameId:'f1',objectId:'n2'}],
    rows:Array.from({length:25000},(_,i)=>i%2?3*i+';1|B;2|A':3*i+';1|A;2|B')
  }};
  const second={frameId:'f2',seconds:86400,outputs:[{frameId:'f2',objectId:'n2',count:0}],
    samples:{step:3,sites:[{frameId:'f2',objectId:'n1'}],rows:['0;1|C']}};
  const result=attachReplay({warnings:[],scopes:[first,second]},true);
  assert.equal(first.replay.tracks.flatMap(t=>t.points).length,50000);
  assert.equal(first.replay.tracks[0].points.at(-1)[1],86400);
  assert.equal(second.replay,undefined);
  assert.equal(second.outputs[0].count,0);
  assert.equal(result.warnings.length,1);
  assert.ok(Buffer.byteLength(JSON.stringify({result})) < 16*1024*1024);
});

test('a rejected Plant change is an explicit failure, never a zero-output run', async () => {
  const {api,events}=harness(run);
  await assert.rejects(runJob({},api,run,assert.fail,assert.fail,async()=>{
    throw Object.assign(new Error('rejected'),{code:'PARAMETER_OVERRIDDEN'});
  }),/rejected/);
  assert.deepEqual(events.map(e=>e.action),['heartbeat','fail']);
  assert.match(events.at(-1).body.message,/改写/);
});

test('cleanup retries a transient file lock and refuses unrelated paths', async () => {
  const base=join('tmp','test'), dir=join(base,'twin-plant-0aB12z');
  let count=0;
  await cleanupJob(base,dir,async file=>{
    assert.equal(file,dir);
    if(++count===1)throw Object.assign(new Error(),{code:'EBUSY'});
  });
  assert.equal(count,2);
  await assert.rejects(cleanupJob(base,join(base,'other'),assert.fail),/INVALID_REQUEST/);
  await assert.rejects(cleanupJob(base,join(base,'other','twin-plant-abcdef'),assert.fail),/INVALID_REQUEST/);
});

test('optional device labels require an explicit claim flag and never replace names or IDs', async () => {
  const rows=[{...group[0],objects:[
    {...station, name:'first', label:'01 检查 | 复验; A'},
    {...station, id:'n2', name:'second', label:'01 检查 | 复验; A'},
    {...station, id:'n3', name:'third'}
  ]}];
  const original=structuredClone(rows);
  for (const acceptsLabels of [true, false, undefined, 'true']) {
    const current={...job,acceptsLabels,acceptsTopology:false};
    const {api,events}=harness(current);
    await runJob({},api,current,async(_cfg,_dir,_src,_signal,topology,preview,collect)=>{
      assert.equal(collect,acceptsLabels===true);
      assert.equal(preview,false);
      assert.equal(topology,false);
      return rows;
    },async()=>[{id:'f1',hasModel:false}]);
    const objects=events.at(-1).body.frames[0].objects;
    assert.deepEqual(objects,acceptsLabels===true ? original[0].objects :
      original[0].objects.map(({label,...o})=>o));
    assert.deepEqual(rows,original);
  }
});

test('PowerShell reads a bounded single-line label without interpreting user text',
  {skip:process.platform!=='win32'},()=>{
    // Load only the function body, so this test cannot invoke Plant or open a model.
    const check = `
      $ErrorActionPreference='Stop'
      $file=(Resolve-Path -LiteralPath 'inspect.ps1').Path
      $errors=$null
      $ast=[Management.Automation.Language.Parser]::ParseFile($file,[ref]$null,[ref]$errors)
      if ($errors) { throw $errors[0] }
      $definition=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-DeviceLabel'},$false)
      $read=$definition.Body.GetScriptBlock()
      $ref='basis.node(3)'
      function Get-PlantValue($key) {
        if ($key -cne 'basis.node(3).Label') { throw 'invalid reference' }
        return $script:raw
      }
      foreach ($raw in @($null,'','  ',' Void ',42)) {
        if ($null -ne (& $read)) { throw 'empty label was retained' }
      }
      $raw='  01  A|B;' + [char]13 + [char]10 + [char]0 + ' C  '
      if ((& $read) -cne '01 A|B; C') { throw 'unexpected normalization' }
      $pair=[char]::ConvertFromUtf32(0x1F527)
      $raw='a'*255 + $pair
      if ((& $read) -cne ('a'*255)) { throw 'split UTF-16 pair' }
      $raw='a'*254 + $pair + 'x'
      if ((& $read) -cne ('a'*254 + $pair)) { throw 'lost UTF-16 pair' }
    `;
    execFileSync(join(process.env.SystemRoot,'System32','WindowsPowerShell','v1.0','powershell.exe'),
      ['-NoProfile','-NonInteractive','-Command',check],{cwd:import.meta.dirname,windowsHide:true,timeout:15000});
  });

test('only send directed 2D topology when the claimed job explicitly accepts it', async () => {
  const topology = {
    nodes: [{id:'n1', x:30, y:-10}, {id:'n2', x:30, y:-10}, {id:'n3', x:10, y:40}],
    edges: [{from:'n1',to:'n2'}, {from:'n1',to:'n3'}, {from:'n3',to:'n1'}],
  };
  const empty = { nodes:[], edges:[] };
  const rows = [
    {...info[0], objects:[{id:'n1'}, {id:'n2'}, {id:'n3'}], topology, ground:{ShowGrid:true}},
    {...info[1], topology:empty}
  ];
  for (const acceptsTopology of [true, false, undefined, 'true']) {
    const current = {...job, acceptsTopology};
    const {api,events} = harness(current);
    await runJob({}, api, current, async (_cfg,_dir,_src,_signal,collect) => {
      assert.equal(collect, acceptsTopology === true);
      return rows;
    }, async () => {
      throw Object.assign(new Error(),{code:'GEOMETRY'});
    });
    const {frames} = events.at(-1).body;
    assert.equal(Object.hasOwn(frames[0],'ground'),false);
    if (acceptsTopology === true) {
      assert.deepEqual(frames[0].topology,topology);
      assert.deepEqual(frames[1].topology,empty);
    } else {
      assert.ok(frames.every(frame => !Object.hasOwn(frame,'topology')));
    }
  }
});

test('only successful unit-matched models transform 3D coordinates, without changing inputs or 2D', () => {
  const obj={id:'n1',position:[.001234567, -.00456789, 0],parameters:[{key:'Length',value:'10'}]};
  const topology={nodes:[{id:'n1',x:5,y:7}],edges:[]};
  const objects=[obj,{id:'n2'}];
  const input=info.map(f=>({...f,objects,topology}));
  const original=structuredClone(input);
  for (const scale of [1000,.001]) {
    const models=geometry.map(g=>({...g,positionScale:scale}));
    const [ok,failed]=mergeFrames(input,models,true);
    assert.deepEqual(ok.objects[0].position,obj.position.map(x=>x*scale));
    assert.deepEqual(ok.objects[0].parameters,obj.parameters);
    assert.deepEqual(ok.objects[1],{id:'n2'});
    assert.deepEqual(ok.topology,topology);
    assert.equal('positionScale' in ok,false);
    assert.deepEqual(failed.objects,objects);
    assert.deepEqual(input,original);
  }
  assert.throws(()=>mergeFrames(input,geometry.map(g=>({...g,positionScale:2}))),/GEOMETRY/);
});

test('Plant-generated preview fills gaps only and does not replace topology, source or parameters', async () => {
  const source=info.map(f=>({...f,topology:{nodes:[{id:f.objects[0].id,x:4,y:9}],edges:[]},
    objects:f.objects.map(o=>({...o,name:"node",parameters:[{key:"Capacity",value:"3"}]}))}));
  const original=structuredClone(source);
  const fresh=source.map(f=>({...f,objects:f.objects.map(o=>({...o,parameters:[],position:[1,2,3]}))}));
  const current={...job,acceptsTopology:true};
  const {api,events}=harness(current);
  const files=[];
  const send=api.send;
  api.send=async (...args)=>{
    const path=args[4];
    if(path)files.push(await readFile(path,'utf8'));
    else await send(...args);
  };
  await runJob({},api,current,async()=>source,async(cfg,dir,file,signal,frames)=>{
    await writeFile(join(dir,'f1.glb'),'original');
    return addPlantPreviews(cfg,dir,file,signal,frames,geometry,async(_,folder,input,s,topology,preview)=>{
      assert.equal(input,file);
      assert.equal(topology,false);
      assert.equal(preview,true);
      await writeFile(join(folder,'preview.spp'),'isolated');
      return fresh;
    },async(_,folder)=>{
      await writeFile(join(folder,'f2.glb'),'generated');
      return geometry.map(g=>({id:g.id,hasModel:true,standardCount:1}));
    });
  });
  assert.deepEqual(files,['original','generated']);
  assert.deepEqual(source,original);
  const saved=events.at(-1).body.frames[1];
  assert.deepEqual(saved.topology,original[1].topology);
  assert.deepEqual(saved.objects[0].position,[1,2,3]);
  assert.deepEqual(saved.objects[0].parameters,original[1].objects[0].parameters);
  assert.match(saved.warning,/Plant 标准外观/);
  assert.equal('previewObjects' in saved,false);
});

test('skip native-only regeneration and reject renamed instances from the preview copy',async()=>{
  const signal=new AbortController().signal;
  const complete=geometry.map(g=>({id:g.id,hasModel:true}));
  assert.equal(await addPlantPreviews({},'','',signal,info,complete,assert.fail),complete);
  const {api,events}=harness();
  await runJob({},api,job,async()=>info,async(cfg,dir,file,s,frames)=>{
    await writeFile(join(dir,'f1.glb'),'glTF');
    return addPlantPreviews(cfg,dir,file,s,frames,geometry,async(_,folder)=>{
      await writeFile(join(folder,'preview.spp'),'isolated');
      return info.map(f=>({...f,objects:f.objects.map(o=>({...o,name:'other'}))}));
    },async()=>complete);
  });
  assert.equal(events.at(-1).body.frames[1].hasModel,false);
});

test('live jobs receive the initial clock before starting and acknowledge Plant changes',async()=>{
  const task={...run,live:true};
  const {api}=harness(task);
  const beats=[];
  api.send=async(_,action,body)=>{
    if(action!=='heartbeat')return;
    beats.push(body.applied);
    return {revision:beats.length,speed:beats.length===1?0.5:8,paused:beats.length===1};
  };
  await runJob({},api,task,assert.fail,assert.fail,async(_,dir,file,signal,input,send,ack)=>{
    const read=async()=>JSON.parse(await readFile(join(dir,'clock.live'),'utf8'));
    assert.deepEqual(await read(),{speed:0.5,revision:1,paused:true});
    ack(1);
    for(let i=0;i<40&&beats.length<2;i++)await new Promise(resolve=>setTimeout(resolve,50));
    assert.equal(beats[1],1);
    assert.equal((await read()).speed,8);
    assert.equal((await read()).paused,false);
    return {scopes:[{frameId:'f1',seconds:3600,outputs:[]}],warnings:[]};
  });
});
