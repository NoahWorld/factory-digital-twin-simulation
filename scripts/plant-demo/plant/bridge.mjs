import { createServer } from "node:http";
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { join } from "node:path";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { exact, newId, prepare, Rejected, Shift, validId, validRequest, validate } from "./session.mjs";
import { automaticReport } from "../../../../factory-digital-twin-platform/apps/web/src/plant/studyReport.ts";

const rehearsal = process.argv[2] === "--rehearsal";
const host = "127.0.0.1", port = rehearsal ? 18871 : 18861;
const origins = new Set(rehearsal ? ["http://127.0.0.1:5174"] : ["http://127.0.0.1:5173","http://localhost:5173"]);
const root = fileURLToPath(new URL("../../../../work/plant-live/",import.meta.url));
const session = newId();
const folder = join(root,session);
const edition = join(root,"..","SMT-Workshop");
const workshop = existsSync(join(edition,"SMT_Demo.spp"));
let reference;
let worker, waiting, fault = "", version, modelSha256, timer, closing = false;
let current, shift = new Shift(), seq = 0, background, active;
let lastViewer=0, nextStopCheck=0;
const receipts = new Map(), results = [];

function mark(status) {
  writeFileSync(join(folder,"service.json"),JSON.stringify({session,nodePid:process.pid,plantPid:current?.pid,status,workshop}));
}
// An independently completed Plant baseline can serve as a reference for
// the first custom batch. Never synthesize a reference from browser estimates.
function verifiedBaseline() {
  if (!workshop) return;
  try {
    const runs=JSON.parse(readFileSync(join(edition,"verified.json"),"utf8"));
    const row=runs.find(r=>r.scenario==="baseline");
    const {settings,loaded,out,inLine,hourly,first,runId,csvSha256,exportedAt}=row;
    const csv=readFileSync(join(edition,"plant-baseline.csv"));
    if (row.source!=="Plant Simulation" || row.version!==version || row.modelSha256!==modelSha256 ||
        row.simTime!==28800 || row.drainCount!==out || loaded!==out+inLine ||
        settings.placer!==30 || settings.aoi!==24 || settings.capacity!==5 || settings.stop!==0 ||
        createHash("sha256").update(csv).digest("hex")!==csvSha256.toLowerCase()) throw Error();
    const events=csv.toString("utf8").trimEnd().split(/\r?\n/).slice(1).map(s=>s.split(","));
    const end=events.filter(r=>r[1]==="unloader" && r[4]).map(r=>Number(r[4]));
    if (events.filter(r=>r[1]==="loader").length!==loaded || end.length!==out ||
        first!==end[0] || hourly.length!==8 || hourly.some((v,i)=>v!==end.filter(t=>t<=3600*(i+1)).length)) throw Error();
    return {settings,loaded,out,inLine,hourly,first,runId,csvSha256,exportedAt};
  } catch { console.warn("Verified Plant comparison baseline unavailable"); }
}
function fail(reason) {
  if (closing || fault) return;
  fault = reason;
  console.error(new Date().toISOString(),fault);
  mark(fault);
  waiting?.reject(new Error(fault));
}
function exchange(request) {
  if (waiting || fault || closing) throw new Rejected("UNAVAILABLE",503);
  return new Promise((resolve,reject) => {
    const timeout = setTimeout(()=>fail("WORKER_TIMEOUT"), request ? 20000 : 90000);
    function finish(fn, value) { clearTimeout(timeout); waiting = null; fn(value); }
    waiting = {resolve: data=>finish(resolve,data),reject: err=>finish(reject,err)};
    if (request) worker.stdin.write(JSON.stringify(request)+"\n");
  });
}
function startWorker() {
  const script = fileURLToPath(new URL("./Worker.ps1",import.meta.url));
  // Let Windows PowerShell 5.1 load its own modules even when the launcher used PowerShell 7.
  const env = Object.fromEntries(Object.entries(process.env).filter(([key])=>key.toUpperCase()!=="PSMODULEPATH"));
  worker = spawn("powershell.exe",["-NoProfile","-NoLogo","-STA","-ExecutionPolicy","RemoteSigned","-File",script,"-Session",session,
    ...(rehearsal ? ["-Rehearsal"] : [])],
    {env,windowsHide:true,stdio:["pipe","pipe","inherit"]});
  const hello = exchange(null);
  worker.on("error",()=>fail("NO_WORKER"));
  worker.stdin.on("error",()=>fail("WORKER_CLOSED"));
  worker.on("exit",()=>fail("WORKER_CLOSED"));
  createInterface({input:worker.stdout,crlfDelay:Infinity}).on("line",line=>{
    try {
      const data = JSON.parse(line);
      if (data.error) fail(data.error);
      else if (waiting) waiting.resolve(data);
      else fail("OUT_OF_ORDER");
    } catch { fail("PROTOCOL"); }
  });
  return hello;
}
function archive() {
  const csv = shift.csv();
  const dir = join(folder,current.runId);
  mkdirSync(dir,{recursive:true});
  const name = "plant-" + current.runId + "-" + current.seq;
  const digest = createHash("sha256").update(csv).digest("hex");
  writeFileSync(join(dir,name+".csv"),csv,{flag:"wx"});
  writeFileSync(join(dir,name+".json"),JSON.stringify({...current,source:"Plant Simulation",version,modelSha256,csvSha256:digest},null,2),{flag:"wx"});
  return {csv,name:name+".csv"};
}
function update(data, operation, action) {
  const restarted = action === "seek" && (operation.restart || data.runId !== operation.runId);
  const nextId = restarted ? operation.restartId : operation.nextId;
  if (data.runId !== (nextId ?? operation.runId) || current && data.pid !== current.pid)
    throw Error("BATCH_CHANGED");
  if (action === "seek" && (data.simTime !== operation.target || data.running ||
      data.speed !== current.speed || Object.keys(current.settings).some(k=>data.settings[k] !== current.settings[k])))
    throw Error("UNCONFIRMED");
  const previous = nextId ? undefined : current;
  if (!previous) shift = new Shift();
  const snap = shift.accept(data,action,previous);
  const changed = action !== "sample" && action !== "export" || previous?.state !== snap.state;
  const revision = (current?.revision ?? 0) + Number(changed);
  current = {...snap, revision, seq:++seq, capturedAt:Date.now()};
  if (snap.state === "completed" && previous?.state !== "completed") {
    const file = archive();
    const summary={runId:snap.runId,settings:snap.settings,loaded:snap.loaded,out:snap.out,inLine:snap.inLine,hourly:snap.hourly,
      first:snap.out ? Number(shift.rows[7].split(",")[4]) : undefined,exportedAt:new Date(current.capturedAt).toISOString(),
      csvSha256:createHash("sha256").update(file.csv).digest("hex")};
    // Keep the validated CSV and receipt available even when a report cannot be written.
    try {
      const html=automaticReport(summary,reference ? [...results,reference] : results,
        {source:"Plant 实时",session,version,modelSha256});
      writeFileSync(join(folder,snap.runId,"SMT-Validation.html"),html,{flag:"wx"});
      summary.reportSaved=true;
    } catch (err) {
      summary.reportSaved=false;
      console.warn("Could not archive comparison for",snap.runId,err.message);
    }
    results.unshift(summary);
    results.splice(20);
    return file;
  }
}
async function sample() {
  const op = {action:"sample",runId:current.runId};
  try { update(await exchange(op),op,"sample"); }
  catch (error) { fail(error.message); }
}
function snapshot(body) {
  if (!exact(body,["runId","after"]) || (body.runId !== "" && !validId(body.runId)) ||
      !Number.isInteger(body.after) || body.after < 0 || body.after > 2000) throw new Rejected("BAD_CURSOR");
  const base = body.runId === current.runId && body.after <= current.out ? body.after : 0;
  lastViewer=Date.now();
  return {...current, version, session, results, reference, modelSha256, base, canSeek:true, motionBufferMs:175, rows:shift.rows.slice(8*base)};
}
async function execute(msg,entry) {
  if (background) await background;
  if (fault || closing) throw new Rejected("UNAVAILABLE",503);
  const op = prepare(msg,current);
  const response = await exchange(op);
  const completedFile = update(response,op,msg.action);
  const ack = {requestId:msg.requestId, action:msg.action, runId:current.runId, state:current.state,
    seq:current.seq,revision:current.revision,simTime:current.simTime, settings:current.settings};
  // The final PCB may leave while a user requests a manual export.
  if (msg.action === "export") ack.file = completedFile ?? archive();
  entry.result = ack;
  return ack;
}
async function command(msg) {
  validate(msg);
  const fingerprint = JSON.stringify([msg.action,msg.runId,msg.revision,msg.settings?.placer,msg.settings?.aoi,msg.settings?.capacity,msg.settings?.stop,msg.speed,msg.target]);
  const existing = receipts.get(msg.requestId);
  if (existing) {
    if (existing.fingerprint !== fingerprint) throw new Rejected("DUPLICATE_ID",409);
    return existing.promise;
  }
  if (active) throw new Rejected("BUSY",409);
  const entry = {fingerprint};
  receipts.set(msg.requestId,entry);
  if (receipts.size > 96) receipts.delete(receipts.keys().next().value);
  active = entry.promise = execute(msg,entry).catch(err=>{
    if (!(err instanceof Rejected)) fail(err.message);
    entry.error = err;
    throw err;
  }).finally(()=>{active=null;});
  return entry.promise;
}

function respond(res,code,data) {
  res.writeHead(code,{"Content-Type":"application/json; charset=utf-8","Cache-Control":"no-store","X-Content-Type-Options":"nosniff"});
  res.end(JSON.stringify(data));
}
async function receive(req,res) {
  if (req.headers.host !== host+":"+port || !origins.has(req.headers.origin) || req.socket.remoteAddress !== host)
    throw new Rejected("DENIED",403);
  res.setHeader("Access-Control-Allow-Origin",req.headers.origin);
  res.setHeader("Vary","Origin");
  if (!["/v1/snapshot","/v1/command","/v1/receipt"].includes(req.url)) throw new Rejected("NOT_FOUND",404);
  if (req.method === "OPTIONS") {
    res.writeHead(204,{"Access-Control-Allow-Methods":"POST","Access-Control-Allow-Headers":"content-type,x-smt-client","Access-Control-Max-Age":"600"});
    return res.end();
  }
  if (req.method !== "POST" || req.headers["x-smt-client"] !== "plant-demo-v1" ||
      req.headers["content-type"] !== "application/json") throw new Rejected("DENIED",403);
  const n = Number(req.headers["content-length"]);
  if (!Number.isInteger(n) || n < 2 || n > 2048) throw new Rejected("BAD_SIZE",413);
  const chunks = [];
  for await (const part of req) chunks.push(part);
  let body;
  try { body = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch { throw new Rejected("BAD_JSON"); }
  if (closing || fault || !current) throw new Rejected(fault || (closing ? "CLOSING":"STARTING"),503);
  if (req.url === "/v1/snapshot") {
    if (background) await background;
    if (fault || closing) throw new Rejected(fault || "CLOSING",503);
    respond(res,200,snapshot(body));
  } else if (req.url === "/v1/receipt") {
    if (!exact(body,["requestId"]) || !validRequest(body.requestId)) throw new Rejected("BAD_REQUEST");
    const entry = receipts.get(body.requestId);
    if (!entry) throw new Rejected("UNKNOWN_REQUEST",404);
    if (entry.error) throw entry.error;
    respond(res, entry.result ? 200 : 202, entry.result ?? {pending:true});
  } else {
    respond(res,200,await command(body));
  }
}
const server = createServer({requestTimeout:5000,headersTimeout:4000},(req,res)=>{
  receive(req,res).catch(err=>respond(res,err.status ?? 503,{error:err instanceof Rejected ? err.message : "PLANT_ERROR"}));
});
server.on("error",err=>{console.error(err.code);process.exitCode=1;});
async function shutdown() {
  if (closing) return;
  closing=true;
  clearInterval(timer);
  server.close();
  try { await (active || background); } catch {}
  if (worker?.stdin.writable) worker.stdin.end('{"action":"shutdown"}\n');
  mark("closed");
}
server.listen(port,host,async()=>{
  mkdirSync(folder,{recursive:true});
  mark("starting");
  console.log("SMT bridge",session,host,port);
  process.once("SIGINT", shutdown);
  process.once("SIGTERM",shutdown);
  timer = setInterval(()=>{
    const now=Date.now();
    if (now>=nextStopCheck) {
      nextStopCheck=now+200;
      if (existsSync(join(folder,"stop.request"))) { void shutdown();return; }
    }
    if (!current || active || background || fault || closing) return;
    // Keep COM serialized and sample faster only while a live viewer is attached.
    const period=current.state==="running" ? (now-lastViewer<1800 ? 60 : 240) : 800;
    if (now-current.capturedAt >= period) {
      background = sample().finally(()=>{background=null;});
    }
  },20);
  try {
    const initial = await startWorker();
    version = initial.version;
    modelSha256 = initial.modelSha256;
    reference = verifiedBaseline();
    update(initial,{runId:session},"sample");
    mark("ready");
    console.log("Ready, Plant PID",initial.pid,"version",version);
  } catch (err) { fail(err.message); }
});
