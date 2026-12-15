"""Compare actual WebGL draws using a local Plant baseline archive, without controlling the running SPP."""
import csv
import json
import math
from pathlib import Path
import sys
import time
from playwright.sync_api import sync_playwright, expect

source = Path(sys.argv[1])
shift = json.loads(source.read_text(encoding="utf-8"))
assert shift["state"] == "completed" and shift["settings"]["stop"] == 0
with source.with_suffix(".csv").open(encoding="utf-8-sig") as f:
    events = list(csv.reader(f))[1:]
assert events[0][1] == "loader"
origin = "http://127.0.0.1:5173"
bridge = "http://127.0.0.1:18861/v1/"
errors = []
counts = []
running = True
start = 0
last = None


def sample(route):
    global last
    if route.request.url != bridge + "snapshot":
        errors.append(route.request.url)
        return route.abort()
    elapsed = time.monotonic() - start
    tick = math.floor(elapsed / 0.23)
    t = 1200 + tick * 0.23 * 3
    if not last or (running and tick != last["seq"]):
        loaded = out = 0
        wip = dict.fromkeys(shift["states"], 0)
        states = dict.fromkeys(shift["states"], "idle")
        rows = []
        for board, name, enter, done, leave in events:
            if float(enter) > t:
                if name == "loader":
                    break
                continue
            loaded += int(name == "loader")
            if not done or float(done) > t:
                done = ""
            if not leave or float(leave) > t:
                leave = ""
                if not wip[name]:
                    states[name] = "blocked" if done and name != "buffer" else "active"
                wip[name] += 1
            elif name == "unloader":
                out += 1
            rows.append(",".join([board, name, enter, done, leave]))
        if wip["buffer"] == shift["settings"]["capacity"]:
            states["buffer"] = "blocked"
        last = dict(shift, session="benchmark", results=[], seq=tick, speed=3, simTime=t, loaded=loaded,
                    capturedAt=int(time.time()*1000),
                    nativeWip=wip, states=states, inLine=loaded-out, out=out, rows=rows, hourly=[])
    after = route.request.post_data_json["after"]
    counts.append(tick)
    if not running and tick!=last["seq"]:
        last.update(state="paused",seq=tick,capturedAt=int(time.time()*1000))
    elif running:
        last.update(state="running")
    data = dict(last, base=after, rows=last["rows"][8*after:])
    route.fulfill(json=data, headers={"Access-Control-Allow-Origin": origin})


with sync_playwright() as pw:
    browser = pw.chromium.launch(channel="chrome", headless=True, args=["--enable-unsafe-swiftshader"])
    page = browser.new_page(viewport={"width": 1440, "height": 900})
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.route(bridge + "**", sample)
    # Count frames submitted to the visible default framebuffer. Off-screen shadow maps are excluded.
    page.add_init_script("""
      window.draws=[]; window.rafs=[];
      const g=WebGL2RenderingContext.prototype, clear=g.clear, bind=g.bindFramebuffer;
      const targets=new WeakMap();
      g.bindFramebuffer=function(target,obj) {
        if (target!==this.READ_FRAMEBUFFER) targets.set(this,obj);
        return bind.apply(this,arguments);
      };
      g.clear=function(mask) {
        if (!targets.get(this) && (mask & this.COLOR_BUFFER_BIT)) window.draws.push(performance.now());
        return clear.apply(this,arguments);
      };
      requestAnimationFrame(function tick(t){rafs.push(t);requestAnimationFrame(tick)});
    """)
    start = time.monotonic()
    page.goto(origin + "/?plant=live#/plant-demo")
    page.locator(".smt-host canvas").wait_for()
    page.locator(".smt-status").wait_for(state="hidden")
    expect(page.locator(".smt-stage .smt-signal strong")).to_have_text("运行中")
    print(page.evaluate("""() => {
      const gl=document.querySelector(".smt-host canvas").getContext("webgl2");
      const ext=gl.getExtension("WEBGL_debug_renderer_info");
      return [ext ? gl.getParameter(ext.UNMASKED_RENDERER_WEBGL) : "unknown",gl.canvas.width,gl.canvas.height];
    }"""), flush=True)

    def measure(label, duration):
        page.wait_for_timeout(1800)
        n = len(counts)
        page.evaluate("window.draws=[]; window.rafs=[]; window.since=performance.now()")
        page.wait_for_timeout(duration)
        draws, raf, sec = page.evaluate("[draws,rafs,(performance.now()-since)/1000]")
        gaps = sorted(b-a for a, b in zip(draws, draws[1:]))
        print(label, "seconds", round(sec, 2), "snapshots", len(counts)-n, "draws", len(draws),
              "scene Hz", round(len(draws)/sec, 1), "RAF Hz", round(len(raf)/sec, 1),
              "p95 gap ms", round(gaps[int(len(gaps)*.95)], 1) if gaps else None, flush=True)
        return len(draws)/sec

    live = measure("live", 6500)
    expect(page.locator(".smt-stage .smt-signal strong")).to_have_text("运行中")
    running = False
    expect(page.locator(".smt-stage .smt-signal strong")).to_have_text("已暂停")
    idle = measure("paused", 2200)
    page.locator(".smt-source summary").click()
    page.get_by_text("切回本地仿真", exact=True).click()
    page.locator(".smt-play button").first.click()
    local = measure("local", 4600)
    assert not errors, errors
    if "--baseline" not in sys.argv:
        assert idle <= 0.5 and live >= min(48, local * .75), (idle, live, local)
    browser.close()
