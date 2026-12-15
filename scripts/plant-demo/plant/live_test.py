"""End-to-end test for an idle, dedicated Start-Plant session. Never attach to a user's open model."""
import json
import os
from pathlib import Path
import sys
from urllib.request import Request, urlopen
from playwright.sync_api import sync_playwright, expect

rehearsal = sys.argv[2:] == ["--rehearsal"]
origin = "http://127.0.0.1:5174" if rehearsal else "http://127.0.0.1:5173"
bridge = "http://127.0.0.1:18871/v1/" if rehearsal else "http://127.0.0.1:18861/v1/"
shots = os.environ.get("PLANT_SHOTS")
checks = Path(__file__).resolve().parents[4] / "checks"
cases = json.loads((checks / "scenarios.json").read_text(encoding="utf-8"))["scenarios"]
errors = []


def snapshot():
    request = Request(bridge + "snapshot", data=b'{"runId":"","after":0}',
                      headers={"Content-Type": "application/json", "X-SMT-Client": "plant-demo-v1", "Origin": origin})
    with urlopen(request, timeout=5) as response:
        result = json.load(response)
    if len(sys.argv) != 2 + int(rehearsal) or result["session"] != sys.argv[1]:
        raise RuntimeError("Specify a dedicated session ID")
    return result


def capture(name):
    if shots:
        Path(shots).mkdir(parents=True, exist_ok=True)
        page.screenshot(path=str(Path(shots) / (name + ".png")))


def button(name):
    return page.locator(".smt-live-bar").get_by_role("button", name=name, exact=True)


def menu(name):
    page.locator(".smt-header nav").get_by_text(name).click()


def drop_reply(route):
    # Actually execute once, lose the response, recover by the original receipt.
    commands.append(route.request.post_data_json["requestId"])
    response = route.fetch()
    assert response.ok
    route.abort()


data = snapshot()
if data["state"] != "ready" or data["settings"] != cases[0]["settings"]:
    raise RuntimeError("Use an idle baseline session")
with sync_playwright() as playwright:
    browser = playwright.chromium.launch(channel="chrome", headless=True,
                                         args=["--enable-unsafe-swiftshader"])
    page = browser.new_page(viewport={"width": 1440, "height": 900}, reduced_motion="reduce")
    page.set_default_timeout(12000)
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.route(bridge + "snapshot", lambda route: route.abort())
    page.goto(origin + "/?plant=live#/plant-demo")
    page.locator(".smt-host canvas").wait_for()
    page.locator(".smt-status").wait_for(state="hidden")
    source = page.locator(".smt-source summary")
    status = page.locator(".smt-stage .smt-signal strong")
    batch = page.locator(".smt-stage .smt-signal b")
    clock = page.locator(".smt-live-time time").first
    timeline = page.get_by_role("slider", name="Plant 班次进度")
    speed = page.get_by_label("Plant 仿真倍速")
    metrics = page.locator(".smt-metrics strong")
    expect(status).to_have_text("未连接")
    expect(timeline).to_be_disabled()
    expect(button("启动")).to_be_disabled()
    expect(metrics.first).to_have_text("— 块")
    expect(metrics.last).to_have_text("— 块")
    page.unroute(bridge + "snapshot")
    expect(status).to_have_text("待启动")
    expect(source).to_have_text("Plant 实时")
    expect(batch).to_have_text(data["runId"])
    expect(metrics.first).to_contain_text("0")
    # A stale reply must never unlock controls or replace the data on screen.
    def older_packet(route):
        response = route.fetch()
        route.fulfill(response=response, json={**response.json(), "seq": 0})

    page.route(bridge + "snapshot", older_packet)
    expect(status).to_have_text("数据已过期")
    expect(page.locator(".smt-stage .smt-signal")).to_contain_text("过期数据")
    expect(timeline).to_be_disabled()
    expect(button("启动")).to_be_disabled()
    page.unroute(bridge + "snapshot", older_packet)
    expect(status).to_have_text("待启动")
    print("PASS initial disconnection, no local fallback, stale sequence guard", flush=True)
    speed.select_option("120")
    expect(speed).to_have_value("120")
    expect(speed).to_be_enabled()
    commands = []
    receipts = []
    page.on("request", lambda req: receipts.append(req.post_data_json["requestId"])
            if req.method == "POST" and req.url == bridge + "receipt" else None)
    page.route(bridge + "command", drop_reply)
    button("启动").click()
    expect(status).to_have_text("运行中")
    page.unroute(bridge + "command", drop_reply)
    assert len(commands) == 1 and commands == receipts, (commands, receipts)
    expect(metrics.first).not_to_have_text("0 块", timeout=15000)
    button("暂停").click()
    expect(status).to_have_text("已暂停")
    frozen = clock.inner_text()
    page.keyboard.press("Space")
    page.wait_for_timeout(1150)
    expect(clock).to_have_text(frozen)
    paused = snapshot()
    assert paused["state"] == "paused" and paused["out"] > 0
    expect(metrics.first).to_contain_text(str(paused["out"]))
    expect(metrics.nth(1)).to_contain_text(str(paused["inLine"]))
    expect(metrics.last).to_contain_text(str(paused["loaded"]))
    capture("live")
    page.get_by_text("单板跟踪", exact=True).click()
    expect(page.locator(".smt-itinerary > div")).to_have_count(8)
    expect(page.locator(".smt-follow")).to_contain_text("PCB-" + str(paused["loaded"]).zfill(4))
    page.get_by_title("退出单板跟踪").click()
    page.route(bridge + "**", lambda route: route.abort())
    expect(status).to_have_text("数据已过期")
    expect(button("继续")).to_be_disabled()
    expect(button("复位")).to_be_disabled()
    expect(clock).to_have_text(frozen)
    page.unroute(bridge + "**")
    expect(status).to_have_text("已暂停")
    expect(batch).to_have_text(data["runId"])
    button("继续").click()
    expect(status).to_have_text("运行中")
    expect(clock).not_to_have_text(frozen)
    button("停止").click()
    expect(status).to_have_text("已停止")
    expect(button("启动")).to_be_disabled()
    with page.expect_download() as download:
        button("导出 CSV").click()
    contents = download.value.path().read_text(encoding="utf-8").splitlines()
    assert contents[1:] == snapshot()["rows"]
    print("PASS lost reply, pause, PCB trace, reconnection, resume, stop and CSV", len(contents)-1, flush=True)
    button("复位").click()
    expect(status).to_have_text("待启动")
    expect(clock).to_have_text("00:00:00")
    expect(batch).not_to_have_text(data["runId"])
    before = snapshot()
    # Holding the mouse still must already move the native event controller.
    # The left clock and board counts show actual snapshots, never the pending thumb.
    expect(timeline).to_be_enabled()
    rect = timeline.bounding_box()
    x, y = rect["x"], rect["y"] + rect["height"]/2
    page.mouse.move(x+6,y)
    page.mouse.down()
    page.mouse.move(x+rect["width"]/2,y,steps=10)
    expect(page.locator(".smt-live-progress output")).to_be_visible()
    expect(status).to_have_text("已暂停")
    middle = snapshot()
    assert middle["runId"]==before["runId"] and abs(middle["simTime"]-14400)<60
    assert middle["simTime"]==int(timeline.input_value())
    expect(metrics.first).to_contain_text(str(middle["out"]))
    capture("live-seek")
    page.mouse.move(x+rect["width"]*.11,y,steps=10)
    chosen = int(timeline.input_value())
    page.mouse.up()
    expect(batch).not_to_have_text(middle["runId"])
    expect(page.locator(".smt-live-progress output")).to_have_count(0)
    earlier = snapshot()
    assert earlier["simTime"]==chosen and earlier["out"]<middle["out"]
    assert earlier["speed"]==middle["speed"] and earlier["pid"]==middle["pid"]
    timeline.press("ArrowRight")
    expect(page.locator(".smt-live-progress output")).to_have_count(0)
    assert snapshot()["simTime"]==chosen+1
    timeline.press("Home")
    expect(status).to_have_text("待启动")
    expect(clock).to_have_text("00:00:00")
    before = snapshot()
    print("PASS native timeline hold, backwards release, one-second nudge and empty line", flush=True)
    menu("仿真推演")
    page.locator(".smt-presets").get_by_text("检测停机").click()
    expect(page.locator(".smt-apply-note")).to_contain_text("待应用")
    capture("live-parameters")
    expect(batch).to_have_text(before["runId"])
    assert snapshot()["settings"] == cases[0]["settings"]
    page.get_by_text("应用并重跑", exact=True).click()
    expect(status).to_have_text("运行中")
    expect(batch).not_to_have_text(before["runId"])
    assert snapshot()["settings"] == cases[3]["settings"]
    menu("数字孪生")
    # Lose several running samples, then request a full reconstruction.
    expect(metrics.first).not_to_have_text("0 块", timeout=15000)
    running_id = batch.inner_text()
    page.route(bridge + "snapshot", lambda route: route.abort())
    expect(status).to_have_text("数据已过期")
    interrupted = clock.inner_text()
    page.wait_for_timeout(1450)
    expect(clock).to_have_text(interrupted)
    page.unroute(bridge + "snapshot")
    expect(status).to_have_text("运行中")
    expect(clock).not_to_have_text(interrupted)
    expect(batch).to_have_text(running_id)
    # At 120x the 600 s inspection pause lasts about five wall-clock seconds.
    aoi = page.locator(".smt-process button").nth(6)
    buffer = page.locator(".smt-process button").nth(4)
    expect(aoi).to_contain_text("停检", timeout=40000)
    expect(buffer).to_contain_text("5/5")
    button("暂停").click()
    expect(status).to_have_text("已暂停")
    suspended = snapshot()
    assert suspended["aoiPaused"] and suspended["nativeWip"]["buffer"] == 5
    expect(metrics.first).to_contain_text("54")
    expect(metrics.nth(1)).to_contain_text("10")
    expect(metrics.last).to_contain_text("64")
    capture("live-aoi")
    print("PASS running gap recovery and actual AOI pause", suspended["simTime"], flush=True)
    button("跑完本班").click()
    expect(status).to_have_text("已完成", timeout=20000)
    expect(metrics.first).to_contain_text("939")
    expect(clock).to_have_text("08:00:00")
    done = snapshot()
    assert done["pid"] == data["pid"] and done["hourly"] == cases[3]["hourlyCumulative"]
    with page.expect_download() as download:
        button("导出 CSV").click()
    assert download.value.path().read_text(encoding="utf-8") == (checks / cases[3]["eventFile"]).read_text(encoding="utf-8")
    button("查看报告").click()
    expect(page.locator(".smt-hours strong").first).to_have_text("99")
    expect(page.locator(".smt-hours strong").last).to_have_text("939")
    expect(page.locator(".smt-compare")).to_contain_text(done["runId"])
    verdict = page.locator(".smt-verdict")
    if (checks.parent / "work/SMT-Workshop/SMT_Demo.spp").exists():
        assert done["reference"]["out"] == 954 and done["reference"]["first"] == 191
        page.get_by_label("对照班次").select_option(done["reference"]["runId"])
        expect(verdict).to_contain_text("减产 15 块（1.6%）")
    target = page.get_by_label("班次产量目标")
    target.fill("950")
    expect(verdict).to_contain_text("未达标，还差 11 块")
    with page.expect_download() as summary:
        page.get_by_role("button", name="导出报告", exact=True).click()
    html = summary.value.path().read_text(encoding="utf-8")
    result = next(row for row in done["results"] if row["runId"] == done["runId"])
    assert result["first"] == 191
    assert all(value in html for value in ("Plant Simulation · 实时", done["modelSha256"], done["runId"],
                                            result["csvSha256"], "未达标，还差 11 块", "打印 / 存为 PDF"))
    if "reference" in done:
        assert done["reference"]["runId"] in html and "减产 15 块" in html
    capture("live-compare")
    print("PASS same-model baseline, target, WIP and traceable report export", flush=True)
    menu("数字孪生")
    source.click()
    page.get_by_text("切回本地仿真", exact=True).click()
    expect(source).to_have_text("本地仿真")
    expect(metrics.last).to_contain_text("954")
    source.click()
    page.get_by_text("连接 Plant 实时", exact=True).click()
    expect(status).to_have_text("已完成")
    expect(batch).to_have_text(done["runId"])
    expect(metrics.first).to_contain_text("939")
    for width in [1024, 768, 390, 360, 1440]:
        page.set_viewport_size({"width": width, "height": 820})
        for locator in [speed, button("复位"), button("导出 CSV"), batch]:
            rect = locator.bounding_box()
            assert rect["x"] >= 0 and rect["x"]+rect["width"] <= width+1, (width, rect)
        if width == 390:
            capture("live-mobile")
    menu("仿真推演")
    page.locator(".smt-presets").get_by_text("基准产线").click()
    page.get_by_text("应用并重跑", exact=True).click()
    expect(status).to_have_text("运行中")
    menu("数字孪生")
    button("复位").click()
    expect(status).to_have_text("待启动")
    speed.select_option("3")
    expect(speed).to_be_enabled()
    end = snapshot()
    assert end["settings"] == cases[0]["settings"] and end["speed"] == 3 and end["simTime"] == 0
    assert not errors, errors
    print("PASS draft, apply, same Plant PID, full AOI CSV, hourly results, sources, narrow widths and reset")
    browser.close()
