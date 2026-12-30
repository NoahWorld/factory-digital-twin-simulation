// Canonical data only. SimTalk is generated inside the COM process from typed fields.
const groups = new Set(['sequence','selector','parallel','race']);
const decorators = new Set(['root','subtree','invert','alwaysSuccess','timeout','guard','repeat','retry']);
const leaves = new Set(['condition','set','add','wait','device','log','success','failure','feedOne','waitExit','pause','stop']);
const numeric = n=>Number.isFinite(n)&&Math.abs(n)<=1e12;

export function programRequest(program, frames, eligible, selected, attributes, numericSource, reject){
  const {frameId,slots,steps}=program;
  if(!eligible.has(frameId)||program.objectId!=='tree'||program.value!==1||
      !Array.isArray(slots)||slots.length>256||!Array.isArray(steps)||steps.length<2||steps.length>512) reject();
  function controller(id){
    let scope;
    for(let frame=frames.get(id);frame;frame=frames.get(frame.parentId)){
      if(frame.controller){scope=frame.id;if(selected!=='all')break;}
    }
    return scope;
  }
  const scope=controller(frameId);
  function target(item,type){
    const {frameId,objectId}=item;
    if(!eligible.has(frameId)||controller(frameId)!==scope||!/^n[1-9][0-9]{0,8}$/.test(objectId))reject();
    const obj=frames.get(frameId).objects.find(o=>o.id===objectId);
    if(!obj||(type&&type!==obj.type))reject();
    if(attributes.has(item.kind)){
      const params=obj.parameters?.filter(p=>p.key===item.kind);
      if(params?.length!==1||!numericSource(params[0].value))reject();
    }
    return {frameId,objectId};
  }
  const variables=slots.map((s,i)=>{
    if(!s||s.index!==i||!numeric(s.value))reject();
    const {kind,value}=s;
    if(['local','pause','stop'].includes(kind))return {kind,value};
    if(kind!=='count'&&!attributes.has(kind))reject();
    return {kind,value,...target(s,kind==='count'?'Drain':kind==='Number'?'Source':null)};
  });
  const stack=[], nodes=[];
  for(const step of steps){
    const i=nodes.length;
    if(!step||step.index!==i||!Number.isInteger(step.parent))reject();
    const {kind,parent,value,slot}=step;
    while(stack.length&&stack.at(-1)!==parent)stack.pop();
    if((i===0?parent!==-1:!stack.length)||stack.length>=128||(i===0)!==(kind==='root')||
        !(groups.has(kind)||decorators.has(kind)||leaves.has(kind)))reject();
    const node={kind,parent:parent+1,children:[]};
    if(i)nodes[parent].children.push(i+1);
    nodes.push(node);
    stack.push(i);
    if(['set','add','device','condition','guard'].includes(kind)){
      if(!Number.isInteger(slot)||!variables[slot])reject();
      node.slot=slot+1;
      if(kind!=='device'){
        if(!numeric(value))reject();
        node.value=value;
        if(kind==='condition'||kind==='guard'){
          if(!['==','!=','<','<=','>','>='].includes(step.op)||step.until!==undefined&&typeof step.until!=='boolean'||
              step.until&&variables[slot].kind!=='count')reject();
          node.op=step.op;node.until=!!step.until;
        }else if(variables[slot].kind==='count')reject();
      }
    }else if(kind==='wait'||kind==='timeout'){
      if(!numeric(value)||value<0||value>86400||kind==='timeout'&&value<1e-6)reject();
      node.value=value;
    }else if(kind==='repeat'||kind==='retry'){
      if(!Number.isInteger(value)||value<1||value>10000)reject();
      node.value=value;
    }else if(kind==='feedOne'||kind==='waitExit')Object.assign(node,target(step,kind==='feedOne'?'Source':'Drain'));
    else if(kind==='log'){
      if(typeof step.message!=='string'||step.message.length>1024)reject();
      node.message=step.message;
    }
  }
  for(const n of nodes){
    const count=n.children.length;
    if(groups.has(n.kind)?count===0:count!==Number(decorators.has(n.kind)))reject();
  }
  return {frameId,slots:variables,nodes};
}
