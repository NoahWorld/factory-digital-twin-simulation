// Reconstruct the state at inclusive event boundaries from Plant's event log.
import { strict as assert } from "node:assert";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { automaticReport } from "../../../../factory-digital-twin-platform/apps/web/src/plant/studyReport.ts";
const run = resolve(process.argv[2]);
const read = name => readFileSync(join(run, name), "utf8");
const ref = JSON.parse(readFileSync(new URL("../../../../checks/scenarios.json", import.meta.url), "utf8"));
const ids = ref.stations.map(station => station.id);
const result = [];
const unique = new Set();
let model;
for (const example of ref.scenarios) {
  const base = "plant-" + example.id;
  const m = JSON.parse(read(base + ".json"));
  const csv = read(base + ".csv");
  assert.equal(m.source, "Plant Simulation");
  assert.equal(m.scenario, example.id);
  assert.equal(m.simTime, ref.shiftSeconds);
  assert.equal(m.csvSha256.toLowerCase(), createHash("sha256").update(csv).digest("hex"));
  model ??= m.modelSha256;
  assert.equal(m.modelSha256, model);
  assert(!unique.has(m.runId));
  unique.add(m.runId);
  assert.deepEqual(m.settings, example.settings);
  const groups = Object.fromEntries(ids.map(id => [id, []]));
  const rows = csv.trimEnd().split(/\r?\n/).slice(1);
  assert.equal(rows.length, example.eventRecords);
  for (const row of rows) {
    const [number, station, start, finish, leave] = row.split(",");
    const entry = { board: +number, start: +start, finish: finish ? +finish : Infinity, leave: leave ? +leave : Infinity };
    assert.equal(entry.board, groups[station].length + 1, "PCB sequence at " + station);
    assert(entry.start <= entry.finish && entry.finish <= entry.leave, row);
    groups[station].push(entry);
  }
  for (const [i, item] of groups.reflow.entries()) {
    if (item.start + 90 <= ref.shiftSeconds) {
      assert.equal(item.finish - item.start, 90);
      assert.equal(item.finish, item.leave);
    }
    if (i) assert(item.start - groups.reflow[i-1].start >= 18);
  }
  const departures = groups.unloader.filter(e => Number.isFinite(e.leave));
  assert.equal(m.drainCount, departures.length);
  assert.equal(m.out, departures.length);
  assert.equal(m.out, example.total);
  const hourly = Array.from({length:8}, (_,h) => departures.filter(e => e.leave <= (h+1)*3600).length);
  assert.deepEqual(hourly, example.hourlyCumulative);
  function snapshot(t) {
    const count = {}, state = {};
    for (const id of ids) {
      const inside = groups[id].filter(e => e.start <= t && t < e.leave);
      count[id] = inside.length;
      const stopped = id === "aoi" && t >= 1800 && t < 1800 + m.settings.stop*60;
      const blocked = inside.length && inside[0].finish <= t && (id !== "buffer" || inside.length === m.settings.capacity);
      state[id] = stopped ? "stopped" : !inside.length ? "idle" : blocked ? "blocked" : "active";
    }
    const loaded = groups.loader.filter(e => e.start <= t).length;
    const out = departures.filter(e => e.leave <= t).length;
    const inLine = Object.values(count).reduce((a,b) => a+b,0);
    assert.equal(loaded, inLine + out);
    return { t, loaded, out, inLine, count, state };
  }
  const samples = example.samples.map(s => snapshot(s.t));
  for (const [i,sample] of samples.entries()) assert.deepEqual(sample, example.samples[i], example.id + " t=" + sample.t);
  const end = snapshot(28800);
  assert.deepEqual(end.count, m.nativeWip);
  assert.equal(end.loaded, m.loaded);
  assert.equal(end.inLine, m.inLine);
  if (example.id === "aoi-stop") {
    assert.equal(groups.aoi[54].start,1779);
    assert.equal(groups.aoi[54].finish,2403);
    assert.equal(groups.aoi[55].start,2403);
  }
  const first = departures[0].leave;
  const evidence = {...m, first, hourly, records:rows.length, samples};
  result.push(evidence);
  console.log("PASS", m.scenario, "first",first,"hourly",hourly.join("/"),"snapshots",samples.length);
}
writeFileSync(join(run,"verified.json"), JSON.stringify(result,null,2)+"\n");
// Transfer all four CSVs together so the UI cannot mix two exports or use estimated values.
const replay = result.map(({samples, hourly, first, records, engineWaitMs, ...summary}) => ({
  ...summary, csv: read("plant-" + summary.scenario + ".csv"),
}));
writeFileSync(join(run,"Plant-Replay.json"), JSON.stringify({format:"smt-plant-v1", runs:replay}));
for (const item of result) {
  const {scenario,version,modelSha256}=item;
  const html=automaticReport(item,result,{source:"Plant 离线",version,modelSha256});
  writeFileSync(join(run,"SMT-Validation-"+scenario+".html"),html);
}
