// Integration acceptance. Only run against an idle session created for this test.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { setTimeout as wait } from "node:timers/promises";
import { header } from "./session.mjs";

const rehearsal = process.argv[3] === "--rehearsal";
const origin = rehearsal ? "http://127.0.0.1:5174" : "http://127.0.0.1:5173";
const endpointBase = rehearsal ? "http://127.0.0.1:18871/v1/" : "http://127.0.0.1:18861/v1/";
async function call(endpoint, payload, expected = 200, from = origin) {
  const res = await fetch(endpointBase+endpoint, {
    method:"POST", body:JSON.stringify(payload), signal:AbortSignal.timeout(20000),
    headers:{"content-type":"application/json","x-smt-client":"plant-demo-v1",origin:from}
  });
  const response = await res.json();
  assert.equal(res.status, expected, response.error);
  return response;
}
const snapshot = ()=>call("snapshot",{runId:"",after:0});
let data = await snapshot();
assert.equal(data.session,process.argv[2],"Specify the dedicated test session ID");
assert.equal(data.state,"ready");
const pid = data.pid;
const command = (action, args={})=>({requestId:randomUUID(),runId:data.runId,revision:data.revision, action,...args});
async function send(action,args={}) {
  const request = command(action,args);
  const ack = await call("command",request);
  const duplicate = await call("command",request);
  assert.deepEqual(duplicate,ack);
  assert.deepEqual(await call("receipt",{requestId:request.requestId}),ack);
  const sample = await snapshot();
  assert.equal(sample.pid,pid);
  assert.equal(sample.runId,ack.runId);
  assert(sample.seq >= ack.seq);
  assert.equal(sample.state,ack.state);
  assert.equal(sample.out+sample.inLine,sample.loaded);
  data = sample;
  console.log("PASS",action,ack.state,"t="+data.simTime,"out="+data.out,"seq="+data.seq);
  return ack;
}
const stale = command("start");
await call("command",stale,403,"http://localhost:8081");
await call("command",{...stale,unexpected:true},400);
await call("command",command("apply",{settings:{placer:12.5,aoi:21,capacity:1,stop:0}}),400);
await call("command",command("resume"),409);
assert.equal(data.canSeek,true);
for (const target of [-1,1.5,28801,"60",null]) await call("command",command("seek",{target}),400);
await call("command",command("seek"),400);
console.log("PASS restricted origin, command shape, integer limits and state guard");
await send("speed",{speed:120});
await call("command",stale,409);
const started = await send("start");
await call("command",{...stale,requestId:started.requestId,action:"pause"},409);
await wait(2400);
await send("pause");
assert(data.simTime>5);
await wait(400);
assert.equal((await snapshot()).simTime,data.simTime);
await send("resume");
await wait(600);
await send("stop");
await call("command",command("resume"),409);
const partial = await send("export");
assert(partial.file.csv.startsWith(header+"1,loader,"));
async function seek(target, state="paused") {
  const {settings,speed}=data;
  const ack=await send("seek",{target});
  assert.equal(ack.simTime,target);
  assert.equal(data.simTime,target);
  assert.equal(data.state,state);
  assert.deepEqual(data.settings,settings);
  assert.equal(data.speed,speed);
  assert.equal(data.hourly.length,Math.floor(target/3600));
  return ack;
}
const stopped=data.runId;
const stoppedRevision=data.revision;
const jump=await seek(190);
assert.notEqual(data.runId,stopped);
assert.equal(data.out,0);
await call("command",{...command("seek",{target:191}),runId:stopped,revision:stoppedRevision,requestId:jump.requestId},409);
await seek(191);
assert.equal(data.runId,jump.runId);
assert.equal(data.out,1);
await seek(14400);
const mid=data;
await seek(191);
assert.notEqual(data.runId,mid.runId);
assert.equal(data.out,1);
assert.equal((await call("snapshot",{runId:mid.runId,after:1})).base,0);
await seek(14400);
assert.deepEqual(data.rows,mid.rows);
const resuming=await send("resume");
await wait(250);
await seek(7200);
assert.notEqual(data.runId,resuming.runId);
await seek(0,"ready");
assert.equal(data.rows.length,0);
await seek(1);
assert.equal(data.loaded,1);
console.log("PASS native seek, first completion boundary, forward, rewind, resume, cursor and empty line");
await send("reset");
assert.equal(data.simTime,0);
assert.equal(data.rows.length,0);
const cases=JSON.parse(readFileSync(new URL("../../../../checks/scenarios.json",import.meta.url),"utf8")).scenarios;
for (const c of cases) {
  const old = data.runId;
  await send("apply",{settings:c.settings});
  assert.notEqual(data.runId,old);
  if (c.settings.stop) {
    for (const second of [1799,1800,2399,2400,1800,2401]) {
      await seek(second);
      assert.equal(data.states.aoi==="stopped",second>=1800 && second<2400);
    }
    await seek(28800,"completed");
  } else await send("finish");
  assert.equal(data.simTime,28800);
  assert.equal(data.out,c.total);
  assert.deepEqual(data.hourly,c.hourlyCumulative);
  const exported=await send("export");
  const expected=readFileSync(new URL("../../../../checks/"+c.eventFile,import.meta.url),"utf8");
  assert.equal(exported.file.csv.replaceAll("\r","") === expected.replaceAll("\r",""),true,"CSV mismatch "+c.id);
  assert.equal(data.rows.length,c.eventRecords);
  console.log("PASS",c.id,"all",data.rows.length,"event records");
}
const finished=data;
await seek(1800);
assert.notEqual(data.runId,finished.runId);
assert.deepEqual(data.results,finished.results);
await send("apply",{settings:cases[0].settings});
await send("reset");
await send("speed",{speed:3});
console.log("PASS all shifts, idempotence, old commands, export and same Plant PID",pid);
