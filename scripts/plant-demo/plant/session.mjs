// All input is checked here, before reaching the private, serial COM worker.
import { randomBytes } from "node:crypto";

export const newId = () => randomBytes(6).toString("hex").toUpperCase();
export const stations = ["loader","printer","spi","placer","buffer","reflow","aoi","unloader"];
const limits = {placer:[12,45],aoi:[14,40],capacity:[1,8],stop:[0,30]};
const allowed = {
  ready: ["start","speed","apply","reset","finish","seek"],
  running: ["pause","speed","stop","apply","reset","finish","seek","export"],
  paused: ["resume","speed","stop","apply","reset","finish","seek","export"],
  stopped: ["reset","apply","seek","export"],
  completed: ["reset","apply","seek","export"],
};
export class Rejected extends Error {
  constructor(code, status = 400) { super(code); this.status = status; }
}
export function exact(obj, names) {
  return obj && typeof obj === "object" && !Array.isArray(obj) &&
    Object.keys(obj).length === names.length && names.every(n => Object.hasOwn(obj,n));
}
export const validId = id => typeof id === "string" && /^[A-F0-9]{12}$/.test(id);
export const validRequest = id => typeof id === "string" && /^[a-zA-Z0-9_-]{12,64}$/.test(id);
export function recipe(value) {
  const fields = Object.keys(limits);
  if (!exact(value, fields)) throw new Rejected("BAD_RECIPE");
  return fields.map(k => {
    const n = value[k];
    if (!Number.isInteger(n) || n < limits[k][0] || n > limits[k][1]) throw new Rejected("BAD_RECIPE");
    return n;
  });
}
export function validate(msg) {
  const fields = ["requestId","runId","revision","action"];
  if (msg?.action === "apply") fields.push("settings");
  if (msg?.action === "speed") fields.push("speed");
  if (msg?.action === "seek") fields.push("target");
  if (!exact(msg, fields) || !validRequest(msg.requestId) || !validId(msg.runId) ||
      !Number.isSafeInteger(msg.revision) || msg.revision < 0 ||
      !Object.values(allowed).some(values => values.includes(msg.action))) throw new Rejected("BAD_COMMAND");
  if (msg.action === "speed" && ![1,3,10,30,120,600].includes(msg.speed)) throw new Rejected("BAD_SPEED");
  if (msg.action === "seek" && (!Number.isInteger(msg.target) || msg.target < 0 || msg.target > 28800))
    throw new Rejected("BAD_TARGET");
  if (msg.action === "apply") recipe(msg.settings);
}
export function prepare(msg, current) {
  validate(msg);
  if (msg.runId !== current.runId || msg.revision !== current.revision) throw new Rejected("STALE",409);
  if (!allowed[current.state].includes(msg.action)) throw new Rejected("NOT_ALLOWED",409);
  const result = {action:msg.action,runId:msg.runId};
  if (msg.action === "apply" || msg.action === "reset") result.nextId = newId();
  if (msg.action === "apply") result.recipe = recipe(msg.settings);
  if (msg.action === "speed") result.speed = msg.speed;
  if (msg.action === "seek") {
    result.target = msg.target;
    // A running clock may also pass the target between the snapshot and StopSimulation.
    result.restartId = newId();
    result.restart = current.state === "stopped" || msg.target < current.simTime ||
      (msg.target === 0 && current.state !== "ready");
  }
  if (msg.action === "export") result.action = "sample";
  return result;
}
export const header = "board_id,station,entered_s,finished_s,released_s\r\n";
export class Shift {
  // Completed boards never change. Every sample replaces the entire WIP tail.
  rows = [];
  hourly = [];
  accept(data, action, previous) {
    const {base, changes, running, ...snap} = data;
    const {loaded, out, inLine, simTime, nativeWip} = snap;
    if (previous && (simTime < previous.simTime || loaded < previous.loaded || out < previous.out))
      throw Error("REWIND");
    if (base !== (previous?.out ?? 0) || simTime < 0 || simTime > 28800 ||
        !Number.isFinite(simTime) || loaded !== out + inLine || inLine < 0 || inLine > 19 ||
        stations.reduce((n,id)=>n + nativeWip[id],0) !== inLine) throw Error("COUNTERS");
    const lines = changes.split(";").filter(Boolean);
    const complete = 8 * (out - base);
    if (complete > lines.length || lines.length > (loaded - base)*8) throw Error("EVENTS");
    const counts = Object.fromEntries(stations.map(id=>[id,0]));
    const states = Object.fromEntries(stations.map(id=>[id,"idle"]));
    const seen = new Set();
    const endTimes = [];
    let last = base*8-1;
    for (const [i,line] of lines.entries()) {
      const [board,id,entry,finish,leave] = line.split(",");
      const pos = stations.indexOf(id);
      const index = (+board-1)*8 + pos;
      if (pos < 0 || !/^[1-9]\d*,[a-z]+,\d+,\d*,\d*$/.test(line) ||
          index <= last || +board > loaded || +entry > simTime ||
          (finish && (+finish < +entry || +finish > simTime)) ||
          (leave && (!finish || +leave < +finish || +leave > simTime)) ||
          (i < complete && (!leave || index !== base*8+i))) throw Error("EVENTS");
      last = index;
      if (id === "unloader" && leave) endTimes.push(+leave);
      if (!leave) {
        if (seen.has(board)) throw Error("EVENTS");
        seen.add(board);
        if (counts[id]++ === 0) states[id] = finish && (id !== "buffer" || nativeWip.buffer === snap.settings.capacity) ? "blocked" : "active";
      }
    }
    if (endTimes.length !== out - base || stations.some(id=>counts[id] !== nativeWip[id])) throw Error("EVENTS");
    if (snap.aoiPaused) states.aoi = "stopped";
    this.rows.length = 8 * base;
    this.rows.push(...lines);
    for (let h=this.hourly.length+1; h<=Math.floor(simTime/3600); h++) {
      this.hourly.push(base + endTimes.filter(t=>t<=h*3600).length);
    }
    let state;
    if (simTime === 28800) state = "completed";
    else if (running) state = "running";
    else if (action === "stop" || previous?.state === "stopped") state = "stopped";
    else if (!loaded && !simTime) state = "ready";
    else state = "paused";
    if (["start","resume","apply"].includes(action) && !["running","completed"].includes(state) ||
        action === "finish" && state !== "completed" || action === "reset" && state !== "ready" ||
        ["stop","pause"].includes(action) && state === "running") throw Error("UNCONFIRMED");
    return {...snap,state,states,hourly:[...this.hourly]};
  }
  csv() { return header + (this.rows.length ? this.rows.join("\r\n") + "\r\n" : ""); }
}
