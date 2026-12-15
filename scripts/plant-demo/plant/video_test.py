"""Local WHEP acceptance. May request a window stream, never a Plant command."""
import json
import os
from pathlib import Path
import sys
from playwright.sync_api import sync_playwright, expect

from time import monotonic

switch = "--switch" in sys.argv
url = "http://127.0.0.1:5173/?plant=live" + ("" if switch else "&view=split") + "#/plant-demo"
activate = "http://127.0.0.1:5173/__smt/video/start"
bridge = "http://127.0.0.1:18861/v1/"
identity = "http://127.0.0.1:18862/v1/video"
shots = os.environ.get("PLANT_SHOTS")
errors = []
starts = []


def capture(name):
    if shots:
        Path(shots).mkdir(parents=True, exist_ok=True)
        page.screenshot(path=str(Path(shots) / (name + ".png")))


def forbidden(route):
    errors.append("Unexpected command")
    route.abort()


def change(name):
    page.locator(".smt-views").get_by_text(name, exact=True).click()


with sync_playwright() as pw:
    browser = pw.chromium.launch(channel="chrome", headless=True, args=["--enable-unsafe-swiftshader"])
    page = browser.new_page(viewport={"width": 1440, "height": 900})
    page.add_init_script("""
      window.draws=0;
      const g=WebGL2RenderingContext.prototype, clear=g.clear, bind=g.bindFramebuffer;
      const targets=new WeakMap();
      g.bindFramebuffer=function(target,obj) {
        if (target!==this.READ_FRAMEBUFFER) targets.set(this,obj);
        return bind.apply(this,arguments);
      };
      g.clear=function(mask) {
        if (!targets.get(this) && (mask & this.COLOR_BUFFER_BIT)) window.draws++;
        return clear.apply(this,arguments);
      };
    """)
    page.set_default_timeout(15000)
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.on("console", lambda m: print("Browser:", m.text[:120], flush=True) if m.type == "error" and "Failed to load" not in m.text else None)
    page.on("response", lambda r: print(r.status, r.url.split("/plant/whep")[0], "WHEP", flush=True)
            if "/plant/whep" in r.url and r.request.method == "POST" else None)
    page.route(bridge+"command", forbidden)
    page.on("response", lambda r: starts.append(r.status) if r.url==activate else None)
    page.goto(url)
    batch = page.locator(".smt-stage .smt-signal b")
    state = page.locator(".smt-stage .smt-signal strong")
    clock = page.locator(".smt-live-time time").first
    status = page.locator(".smt-feed")
    video = page.locator(".smt-feed video")
    batch.wait_for()
    run = batch.inner_text()
    start = state.inner_text()
    when = clock.inner_text()
    print("Observed", run, start, when, flush=True)
    if switch:
        expect(status).to_have_count(0)
        assert not starts
        mark=monotonic()
        change("Plant 画面")
        expect(status).to_have_attribute("data-video", "live", timeout=60000)
        print("First frame after tab switch",round(monotonic()-mark,2),"seconds, startup responses",starts,flush=True)
        assert starts in ([],[204]),starts
        change("同屏")
    expect(status).to_have_attribute("data-video", "live", timeout=60000)
    page.wait_for_timeout(2100)
    quality = video.evaluate("""v=>({width:v.videoWidth,height:v.videoHeight,
      frames:v.getVideoPlaybackQuality().totalVideoFrames, dropped:v.getVideoPlaybackQuality().droppedVideoFrames,
      audio:v.srcObject.getAudioTracks().length})""")
    print("WHEP", json.dumps(quality), status.inner_text(), flush=True)
    assert quality["width"] == 1600 and quality["height"] == 900 and quality["audio"] == 0 and quality["frames"] >= 25
    capture("plant-split")
    page.get_by_title("环绕视角").click()
    page.wait_for_timeout(1300)
    mark = """v=>{const q=v.getVideoPlaybackQuality();return [performance.now(),window.draws,q.totalVideoFrames,q.droppedVideoFrames]}"""
    start_ms, draws, frames, dropped = video.evaluate(mark)
    page.wait_for_timeout(5000)
    end_ms, after, played, lost = video.evaluate(mark)
    elapsed=(end_ms-start_ms)/1000
    print("Split orbit",round((after-draws)/elapsed,1),"scene Hz",round((played-frames)/elapsed,1),
          "video Hz, drops",lost-dropped,"/",played-frames,flush=True)
    assert after>draws and played-frames>60
    page.get_by_title("全线视角").click()
    change("Plant 画面")
    expect(page.locator(".smt-host canvas")).to_be_hidden()
    expect(video).to_be_visible()
    capture("plant-window")
    change("同屏")
    expect(page.locator(".smt-host canvas")).to_be_visible()
    expect(video).to_be_visible()
    expect(batch).to_have_text(run)
    change("3D")
    expect(video).to_have_count(0)
    capture("plant-motion")
    change("同屏")
    expect(status).to_have_attribute("data-video", "live")
    if "--wait-for-stop" in sys.argv:
        print("Waiting for real shutdown", flush=True)
        expect(status).to_have_attribute("data-video", "offline", timeout=110000)
        expect(batch).to_have_text(run)
        expect(state).not_to_have_text("数据已过期")
        print("PASS real shutdown; waiting for restart", flush=True)
        expect(status).to_have_attribute("data-video", "live", timeout=130000)
        print("PASS publisher restarted and same session reconnected", flush=True)
        page.wait_for_timeout(2200)
        capture("plant-split")
    page.route(bridge+"snapshot", lambda route: route.abort())
    expect(state).to_have_text("数据已过期")
    expect(page.locator(".smt-live-bar button").first).to_be_disabled()
    a = video.evaluate("v=>v.currentTime")
    page.wait_for_timeout(1100)
    assert video.evaluate("v=>v.currentTime") > a
    page.unroute(bridge+"snapshot")
    expect(state).not_to_have_text("数据已过期")
    page.route(identity, lambda route: route.abort())
    expect(status).to_have_attribute("data-video", "offline")
    expect(batch).to_have_text(run)
    expect(state).not_to_have_text("数据已过期")
    page.unroute(identity)
    expect(status).to_have_attribute("data-video", "live")

    def other_window(route):
        real = route.fetch()
        route.fulfill(response=real, json={**real.json(), "pid": -1})

    page.route(identity, other_window)
    expect(status).to_have_attribute("data-video", "mismatch")
    expect(video).not_to_be_visible()
    page.unroute(identity, other_window)
    expect(status).to_have_attribute("data-video", "live")
    for width in [1280, 1024, 768, 390, 360]:
        page.set_viewport_size({"width":width, "height":880})
        for loc in [page.locator(".smt-feed-fit"), page.locator(".smt-views"), page.locator(".smt-live-bar"), page.locator(".smt-host canvas")]:
            rect = loc.bounding_box()
            assert rect and rect["x"] >= -1 and rect["x"]+rect["width"] <= width+1 and rect["height"] >= 25, (width, rect)
        if width == 390:
            capture("plant-split-mobile")
    page.set_viewport_size({"width":1440,"height":900})
    page.locator(".smt-header nav").get_by_text("方案对比").click()
    page.locator(".smt-header nav").get_by_text("数字孪生").click()
    expect(status).to_have_attribute("data-video", "live")
    expect(batch).to_have_text(run)
    if start == "已暂停":
        expect(clock).to_have_text(when)
    assert len(starts)<=1 and all(code==204 for code in starts),starts
    assert not errors, errors
    print("PASS views, same batch, source mismatch, data loss, video loss and narrow layouts")
    browser.close()
