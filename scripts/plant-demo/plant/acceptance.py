"""Isolated on-machine SMT rehearsal. Never attach to the regular 5173/18861 demo."""
from contextlib import contextmanager, ExitStack
import csv
import ctypes as c
from ctypes import wintypes as w
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import socket
from statistics import median
import subprocess as sp
import sys
import time
from urllib.request import Request, urlopen
from urllib.error import HTTPError
from urllib.parse import urlsplit

from playwright.sync_api import sync_playwright, expect

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from acceptance_report import report
WEB = HERE.parents[3] / "factory-digital-twin-platform"
KIT = WEB.parent
WEB_TESTS = WEB / "scripts/plant-demo"
WORK = KIT / "work"
ARCHIVE = WORK / "plant-live"
MODEL = WORK / "SMT-Workshop" / "SMT_Demo.spp"
if not MODEL.is_file():
    MODEL = WORK / "SMT_Demo.spp"
REPORTS = WORK / "acceptance"
APPS = Path(r"D:\Apps\SMT-Dev")
NODE = APPS / "node-v24.24.0-win-x64/node.exe"
MEDIA = APPS / "MediaMTX/mediamtx.exe"
APP = WEB / "apps/web"
LOCAL = "http://127.0.0.1:5174"
BRIDGE = "http://127.0.0.1:18871/v1/"
VIDEO = "http://127.0.0.1:18872/v1/video"
SITE = LOCAL + "/?plant=live&view=split#/plant-demo"
POLICY = {"Origin": LOCAL, "Content-Type": "application/json", "X-SMT-Client": "plant-demo-v1"}
CASES = json.loads((KIT/"checks/scenarios.json").read_text(encoding="utf-8"))["scenarios"]


def ensure(ok, error):
    if not ok:
        raise RuntimeError(error)


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")


def wait_ready(check, proc, seconds, title):
    until = time.monotonic()+seconds
    while time.monotonic() < until:
        ensure(proc.poll() is None, f"{title} exited ({proc.returncode}). See {proc.log_path.name}")
        try:
            result = check()
            if result:
                return result
        except (OSError, ValueError):
            pass
        time.sleep(.22)
    raise RuntimeError(f"{title} timed out. See {proc.log_path.name}")


def check_ports():
    with ExitStack() as stack:
        for port in (5174,18871,18872,8899,8199):
            kind = socket.SOCK_DGRAM if port == 8199 else socket.SOCK_STREAM
            handle = stack.enter_context(socket.socket(socket.AF_INET, kind))
            handle.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            try:
                handle.bind(("127.0.0.1",port))
            except OSError as exc:
                raise RuntimeError(f"Rehearsal port {port} occupied. No service was replaced.") from exc


def request(path=BRIDGE+"snapshot"):
    data = b'{"runId":"","after":0}' if path.startswith(BRIDGE) else None
    with urlopen(Request(path, data=data, headers=POLICY), timeout=3) as r:
        return json.load(r)


def window_for(pid):
    user = c.windll.user32
    handles = []
    @c.WINFUNCTYPE(w.BOOL,w.HWND,w.LPARAM)
    def visit(hwnd,unused):
        owner, title = w.DWORD(), c.create_unicode_buffer(512)
        user.GetWindowThreadProcessId(hwnd,c.byref(owner))
        if owner.value==pid and user.IsWindowVisible(hwnd):
            user.GetWindowTextW(hwnd,title,len(title))
            if re.match(r"^SMT_Demo\.spp\*?\s+- Plant Simulation 2606\b",title.value,re.I):
                handles.append(hwnd)
        return True
    user.EnumWindows(visit,0)
    return handles[0] if len(handles)==1 else None


def launch(args, file, cwd=WEB):
    # Let Windows PowerShell discover its own modules instead of inheriting
    # PowerShell 7's module path through Python and Node.
    env = {k:v for k,v in os.environ.items() if k.upper()!="PSMODULEPATH"}
    with file.open("ab") as log:
        proc=sp.Popen([str(v) for v in args],cwd=cwd,env=env,stdout=log,stderr=sp.STDOUT,
                      stdin=sp.DEVNULL,creationflags=sp.CREATE_NO_WINDOW)
    proc.log_path=file
    return proc


def end_child(proc):
    # Use only the handle returned by Popen, never a name or a recycled PID.
    if proc.poll() is None:
        proc.terminate()
    proc.wait(timeout=8)


def checked_run(args, path, timeout=120, env=None):
    with path.open("wb") as log:
        job=sp.run([str(a) for a in args],cwd=WEB,stdout=log,stderr=sp.STDOUT,
                   env=env,timeout=timeout,creationflags=sp.CREATE_NO_WINDOW)
    ensure(job.returncode==0, f"Check failed, see {path.name}")


class Rig:
    def __init__(self, folder):
        self.path=folder
        self.path.mkdir()
        self.publisher=None
        self.session=None
        self.pub_no=0

    def start(self, stack):
        check_ports()
        cfg=(WORK/"mediamtx-local.yml").read_text(encoding="utf-8-sig")
        for key in ["webrtcAddress: 127.0.0.1:8889","webrtcLocalUDPAddress: 127.0.0.1:8189",
                    "webrtcIPsFromInterfaces: false",'ips: ["127.0.0.1"]',"overridePublisher: false"]:
            ensure(key in cfg, "Check loopback MediaMTX configuration")
        cfg=cfg.replace(":5173",":5174").replace(":8889",":8899").replace(":8189",":8199")
        media_cfg=self.path/"mediamtx-rehearsal.yml"
        media_cfg.write_text(cfg,encoding="utf-8")
        self.media=launch([MEDIA,media_cfg],self.path/"media.log",MEDIA.parent)
        stack.callback(end_child,self.media)
        def media_up():
            with socket.create_connection(("127.0.0.1",8899),.35):
                return True
        wait_ready(media_up,self.media,10,"MediaMTX")
        self.web=launch([NODE,APP/"node_modules/vite/bin/vite.js","--mode","smt-rehearsal",
                         "--host","127.0.0.1","--port","5174","--strictPort"],self.path/"vite.log",APP)
        stack.callback(end_child,self.web)
        def app_up():
            with urlopen(LOCAL,timeout=1) as page:
                return page.status==200
        wait_ready(app_up,self.web,18,"Vite")
        self.bridge=launch([NODE,HERE/"bridge.mjs","--rehearsal"],self.path/"bridge.log")
        stack.callback(self.stop_bridge)
        def bridge_up():
            try:
                s=request()
            except HTTPError as err:
                code=json.load(err).get("error")
                if code=="STARTING":
                    return None
                raise RuntimeError(f"Plant startup {code}, see bridge.log") from err
            ensure(re.fullmatch("[A-F0-9]{12}",s["session"]), "Invalid session")
            directory=ARCHIVE/s["session"]
            state=read(directory/"service.json")
            ensure(state["nodePid"]==self.bridge.pid and state["plantPid"]==s["pid"], "Not the spawned process")
            ensure(s["state"]=="ready" and s["settings"]==CASES[0]["settings"], "Not a fresh empty line")
            self.session=s["session"]
            self.folder=directory
            self.pid=s["pid"]
            return s
        self.initial=wait_ready(bridge_up,self.bridge,95,"Plant")
        stack.callback(self.stop_video)
        print("Rehearsal",self.session,"Plant PID",self.pid,flush=True)

    def stop_bridge(self):
        if self.bridge.poll() is not None:
            return
        # Also handle failed startup before the HTTP endpoint became ready.
        logs=self.bridge.log_path.read_text(encoding="utf-8",errors="replace")
        name=re.search(r"SMT bridge ([A-F0-9]{12}) 127.0.0.1 18871",logs)
        sid=self.session or (name and name[1])
        if sid:
            folder=ARCHIVE/sid
            if read(folder/"service.json")["nodePid"]==self.bridge.pid:
                (folder/"stop.request").touch()
                self.bridge.wait(timeout=28)
                return
        # An early startup failure before the worker launch owns no Plant file.
        end_child(self.bridge)

    def snapshot(self):
        ensure(self.bridge.poll() is None,"Bridge exited")
        s=request()
        ensure(s["session"]==self.session and s["pid"]==self.pid,"Unexpected change of session")
        return s

    def start_video(self):
        self.snapshot()
        ensure(self.publisher is None and self.media.poll() is None,"Invalid video startup")
        hwnd=wait_ready(lambda:window_for(self.pid),self.bridge,12,"Visible Plant window")
        self.pub_no+=1
        self.publisher=launch([sys.executable,"-E","-s","-B","-u","-X","utf8",HERE/"video.py",
                               self.session,hwnd,"--rehearsal"],self.path/f"publisher-{self.pub_no}.log")
        def ready():
            health=request(VIDEO)
            if not health:
                return None
            ensure(health["publisher"]==self.publisher.pid and health["session"]==self.session and
                   health["pid"]==self.pid,"Wrong publisher")
            return health if health["frames"]>5 else None
        self.identity=wait_ready(ready,self.publisher,38,"OBS")
        print("OBS ready", self.identity.get("viewport"), flush=True)
        return self.identity

    def stop_video(self):
        if self.publisher is None:
            return
        p=self.publisher
        publisher=self.folder/"video.json"
        try:
            if p.poll() is None and publisher.exists():
                state=read(publisher)
                if state["publisher"]==p.pid and re.fullmatch("[0-9a-f]{16}",state["id"]):
                    (self.folder/("video-"+state["id"]+".stop")).touch()
                    p.wait(timeout=12)
        finally:
            end_child(p)
            self.publisher=None

    def bridge_cases(self):
        self.snapshot()
        checked_run([NODE,HERE/"bridge.test.mjs",self.session,"--rehearsal"],self.path/"four-shifts.log")
        return verify_archive(self.folder)

    def browser_cases(self):
        self.snapshot()
        env={**os.environ,"PLANT_SHOTS":str(self.path)}
        checked_run([sys.executable,"-B","-u",HERE/"live_test.py",self.session,"--rehearsal"],
                    self.path/"controls.log",env=env)
        ensure(self.snapshot()["state"]=="ready","Browser checks did not reset the dedicated instance")
        print("PASS browser controls, draft settings, stale packet, lost reply, AOI, CSV and recovery",flush=True)


def verify_archive(folder):
    found={}
    for file in folder.glob("*/plant-*.json"):
        data=read(file)
        report_file=file.parent/"SMT-Validation.html"
        if data["state"]!="completed":
            if data["state"]=="stopped":
                ensure(not report_file.exists(),"Interrupted shift must not produce a full report")
            continue
        csv_file=file.with_suffix(".csv")
        ensure(data["runId"]==file.parent.name and data["modelSha256"].lower()==digest(MODEL)
               and data["csvSha256"]==digest(csv_file),"Archive integrity failure")
        case=next(x for x in CASES if x["settings"]==data["settings"])
        lines=csv_file.read_text(encoding="utf-8").splitlines()
        expected=(KIT/"checks"/case["eventFile"]).read_text(encoding="utf-8").splitlines()
        ensure(lines==expected and len(lines)==case["eventRecords"]+1, "Event mismatch "+case["id"])
        ensure(data["out"]==case["total"] and data["hourly"]==case["hourlyCumulative"] and
               data["simTime"]==28800 and data["loaded"]==data["out"]+data["inLine"],"Metrics mismatch")
        html=report_file.read_text(encoding="utf-8")
        ensure(all(value in html for value in [data["runId"],data["csvSha256"],data["modelSha256"],
                                               "Plant Simulation · 实时",format(data["out"],",")]),"Incorrect shift report")
        if case["id"]=="placer-fast":
            ensure("增产 239 块（25.1%）" in html and "在制增加 6 块" in html,"Report comparison mismatch")
        found[case["id"]]=dict(runId=data["runId"],out=data["out"],inLine=data["inLine"],
                               hourly=data["hourly"],rows=len(lines)-1,first=int(lines[8].split(",")[-1]),
                               sha256=data["csvSha256"],csv=csv_file.relative_to(WORK).as_posix())
    ensure(len(found)==4,"Four shifts required")
    print("PASS four shifts",sum(row["rows"] for row in found.values()),"rows, 32 hourly values and archived reports",flush=True)
    return found


def distribution(numbers):
    ordered=sorted(numbers)
    if not ordered:
        return None
    def q(p):
        from math import ceil
        return round(ordered[ceil(len(ordered)*p)-1],2)
    return {"min":round(ordered[0],2),"median":round(median(ordered),2),"p95":q(.95),"max":q(1)}


def analyze(path, directory, run, raw):
    rows=[]
    samples=[]
    with (directory/"markers.csv").open(encoding="ascii") as f:
        for sid,code,ms,a,b in csv.reader(f):
            if sid==run and int(a)>raw["start"] and int(b)<raw["end"]-650:
                rows.append((int(code),int(ms)/1000,int(a),int(b)))
    frames,scene=raw["frames"],raw["renders"]
    with (directory/"meters.csv").open(encoding="ascii") as f:
        meters=[[int(float(v)) for v in row[1:]] for row in csv.reader(f) if row[0]==run]
    ensure(len(meters)>=len(rows) and all(row[1:4]==row[5:8] and abs(row[0]-row[4])<=1001
           for row in meters),"Plant native displays do not agree with the sampled totals")
    length=(raw["end"]-raw["start"])/1000
    ensure(frames and scene, "Missing decoded frames or actual WebGL submissions")
    # Detect the moving marker in the actual decoded pixels, not the OBS status,
    # packet arrival, or the player's currentTime. Require two consecutive frames.
    front=[]
    last=None
    for k,frame in enumerate(frames[:-1]):
        def label(row):
            if row["purple"]>=30 and row["purple"]>row["green"]*1.4:
                return 1
            if row["green"]>=30 and row["green"]>row["purple"]*1.4:
                return 0
            return None
        code=label(frame)
        if code is not None and code!=last and label(frames[k+1])==code:
            front.append((code,frame["at"]))
            last=code
    for i,(code,t,a,b) in enumerate(rows):
        until=rows[i+1][2] if i+1<len(rows) else min(raw["end"],a+950)
        at=next((v for n,v in front if n==code and a<=v<until),None)
        draw=next((r["submitted"] for r in scene if r["time"]>=t and r["submitted"]>=a),None)
        if at is None or draw is None:
            continue
        samples.append({"simTime":t,"sourceStart":a,"sourceEnd":b,"color":code,"videoAt":round(at,2),
                        "renderAt":round(draw,2),"videoMs":round(at-(a+b)/2,2),
                        "sceneMs":round(draw-(a+b)/2,2),"sceneMinusVideoMs":round(draw-at,2)})
    save(path/"timing-pairs.json",samples)
    summary={"batch":run,"seconds":round(length,2),"pulses":len(rows),"matches":len(samples),"meters":len(meters),
             "vFrames":raw["final"]["total"]-raw["initial"]["total"],
             "drops":raw["final"]["dropped"]-raw["initial"]["dropped"],
             "renderCount":len(scene),"sceneHz":round(len(scene)/length,1),
             "frameIntervalMs":distribution([b["submitted"]-a["submitted"] for a,b in zip(scene,scene[1:])]),
             "comWindowMs":distribution([b-a for _,_,a,b in rows]),
             "peakColors":[max(x[k] for x in frames) for k in ("purple","green")],
             "videoMs":distribution([r["videoMs"] for r in samples]),
             "sceneMs":distribution([r["sceneMs"] for r in samples]),
             "sceneMinusVideoMs":distribution([r["sceneMinusVideoMs"] for r in samples])}
    summary["videoHz"]=round((summary["vFrames"]-summary["drops"])/length,1)
    print("TIMING", json.dumps(summary),flush=True)
    save(path/"timing.json",summary)
    ensure(len(samples)>=8 and len(samples)>=len(rows)*.8, "Insufficient confirmed optical transitions")
    ensure(all(r["time"]<=r["confirmed"]+1e-6 for r in scene),"Renderer ran ahead of confirmed events")
    ensure(all(b["time"]>=a["time"] for a,b in zip(scene,scene[1:])),"Renderer moved backwards")
    ensure(summary["vFrames"]>summary["drops"] and summary["sceneHz"]>0, "No moving frames")
    return summary


def shift_hashes(cases):
    return {k:v["sha256"] for k,v in cases.items()}


def prior_boot(boot, model):
    for folder in sorted(REPORTS.glob("20*"), reverse=True):
        path=folder/"result.json"
        if not path.exists():
            continue
        result=read(path)
        if (result["state"]=="passed" and result["mode"]!="Timing" and
                result["boot"]<boot and result["modelSha256"]==model):
            return folder,result
    return None


def main():
    ensure(len(sys.argv)==3 and sys.argv[1] in ("Full","AfterBoot","Timing"),"Run work/Accept.ps1")
    mode,boot=sys.argv[1:]
    datetime.strptime(boot,"%Y-%m-%dT%H:%M:%SZ")
    ensure(not sys.flags.optimize,"Do not disable the test assertions")
    model=digest(MODEL)
    previous=prior_boot(boot,model)
    if mode=="AfterBoot" and not previous:
        raise SystemExit("No passing full run from an earlier Windows boot for this SPP. No services started.")
    full=mode!="Timing"
    started=datetime.now()
    directory=REPORTS/(started.strftime("%Y%m%d-%H%M%S-")+secrets.token_hex(3))
    directory.mkdir(parents=True)
    print("Results",directory,flush=True)
    result=dict(state="running",mode=mode,boot=boot,modelSha256=model,started=started.isoformat(timespec="seconds"),
                runs=[],bootComparison=None)
    save(directory/"result.json",result)
    try:
        # Reject a contaminated environment before touching either demo process.
        check_ports()
        checked_run([NODE,"--test",WEB_TESTS/"test.mjs",WEB_TESTS/"model.test.mjs",
                     WEB_TESTS/"plant/motion.test.mjs",WEB_TESTS/"plant/video-start.test.mjs",WEB_TESTS/"plant/study.test.mjs"],directory/"tests.log")
        for cycle in (["first","restart"] if full else ["first"]):
            with ExitStack() as stack:
                rig=Rig(directory/cycle)
                rig.start(stack)
                data=dict(name=cycle,session=rig.session,pid=rig.pid,version=rig.initial["version"])
                result["runs"].append(data)
                if full:
                    data["shifts"]=rig.bridge_cases()
                    if cycle=="first":
                        rig.browser_cases()
                    else:
                        ref=result["runs"][0]
                        ensure(ref["session"]!=rig.session,"Old service reused")
                        ensure(shift_hashes(ref["shifts"])==shift_hashes(data["shifts"]),"Clean restart mismatch")
                rig.start_video()
                pw=stack.enter_context(sync_playwright())
                browser=pw.chromium.launch(channel="chrome",headless=True,args=["--enable-unsafe-swiftshader"])
                stack.callback(browser.close)
                data["chrome"]=browser.version
                page=browser.new_page(viewport={"width":1440,"height":900})
                try:
                    data["timing"]=exercise(page,rig,full and cycle=="first")
                    rig.stop_video()
                    if full:
                        final=verify_archive(rig.folder)
                        ensure(shift_hashes(data["shifts"])==shift_hashes(final),"Archive changed during measurement")
                    rig.stop_bridge()
                    expect(page.locator(".smt-stage .smt-signal strong")).to_have_text("数据已过期")
                    expect(page.locator(".smt-live-bar button").first).to_be_disabled()
                    expect(page.locator(".smt-live-bar").get_by_text("复位",exact=True)).to_be_disabled()
                    page.screenshot(path=str(rig.path/"bridge-off.png"))
                except BaseException:
                    if not page.is_closed():
                        page.screenshot(path=str(rig.path/"failure.png"),timeout=4000)
                    raise
            check_ports()
            ensure(read(rig.folder/"service.json")["status"]=="closed","Bridge still open")
            ensure(read(rig.folder/"video.json")["state"]=="closed","Publisher still open")
            ensure(not (rig.folder/"SMT_Demo.spp").exists(),"Working copy still locked")
            data["released"]=True
            save(directory/"result.json",result)
            print("PASS released rehearsal",rig.session,flush=True)
        ensure(model==digest(MODEL),"Formal SPP digest changed")
        if full and previous:
            old, earlier=previous
            matches=shift_hashes(earlier["runs"][0]["shifts"])==shift_hashes(result["runs"][0]["shifts"])
            result["bootComparison"]=dict(previous=old.name,boot=earlier["boot"],matches=matches)
            ensure(matches,"A shift differs from the earlier Windows boot")
        result["state"]="passed"
    except BaseException as exc:
        result["state"]="failed"
        result["error"]=str(exc)[:600]
        raise
    finally:
        result["durationSeconds"]=round((datetime.now()-started).total_seconds(),1)
        save(directory/"result.json",result)
    report(directory,result)
    print("PASS", mode, directory/"report.html",flush=True)


def check_paused(page, rig, run):
    snap=rig.snapshot()
    ensure(snap["runId"]==run and snap["state"]=="paused","Pause not confirmed")
    counts=page.locator(".smt-metrics strong")
    for index,name in [(0,"out"),(1,"inLine"),(3,"loaded")]:
        expect(counts.nth(index)).to_have_text(f'{snap[name]:,} 块')
    t=int(snap["simTime"])
    expect(page.locator(".smt-live-time time").first).to_have_text(f"{t//3600:02}:{(t//60)%60:02}:{t%60:02}")
    return snap


def exercise(page, rig, full):
    errors=[]
    page.set_default_timeout(16000)
    page.on("pageerror",lambda e:errors.append(str(e)))
    def gate(route):
        url=urlsplit(route.request.url)
        if (url.scheme in ("http","https") and
                (url.hostname!="127.0.0.1" or url.port not in (5174,18871,18872,8899) or url.path.startswith("/api/"))):
            errors.append("Unexpected request outside the isolated rehearsal")
            return route.abort()
        if route.request.url==BRIDGE+"command":
            payload=route.request.post_data_json
            if payload["runId"]!=rig.snapshot()["runId"]:
                errors.append("Stale rehearsal page")
                return route.abort()
        return route.continue_()

    page.route("**/*",gate)
    page.goto(SITE,wait_until="domcontentloaded")
    batch=page.locator(".smt-stage .smt-signal b")
    state=page.locator(".smt-stage .smt-signal strong")
    status=page.locator(".smt-feed")
    expect(state).to_have_text("待启动")
    expect(batch).to_have_text(rig.snapshot()["runId"])
    expect(status).to_have_attribute("data-video","live",timeout=25000)
    video=page.locator(".smt-feed video")
    ensure(video.evaluate("v=>v.srcObject.getAudioTracks().length")==0, "Unexpected audio track")
    def button(name):
        return page.locator(".smt-live-bar").get_by_role("button",name=name,exact=True)
    def capture(name):
        page.screenshot(path=str(rig.path/(name+".png")))
    def view(name):
        page.locator(".smt-views").get_by_text(name,exact=True).click()

    run=batch.inner_text()
    speed=page.get_by_label("Plant 仿真倍速")
    speed.select_option("30")
    expect(speed).to_be_enabled()
    ensure(rig.snapshot()["speed"]==30,"Speed not applied")
    page.evaluate((HERE/"measure-video.js").read_text(encoding="utf-8"))
    button("启动").click()
    expect(state).to_have_text("运行中")
    page.wait_for_timeout(1800)
    page.evaluate("window.startMeasurement()")
    page.wait_for_timeout(500)
    probe=rig.folder/("measure-"+run+".request")
    probe.touch(exist_ok=False)
    page.wait_for_timeout(14200)
    raw=page.evaluate("window.finishMeasurement()")
    probe.rename(probe.with_suffix(".measured"))
    save(rig.path/"timing-raw.json",raw)
    expect(batch).to_have_text(run)
    expect(state).to_have_text("运行中")
    capture("marker")
    button("暂停").click()
    expect(state).to_have_text("已暂停")
    paused=check_paused(page,rig,run)
    ensure(paused["out"]>0 and paused["inLine"]>0,"No flow during observation")
    page.wait_for_timeout(1200)
    capture("paused")
    summary=analyze(rig.path,rig.folder,run,raw)
    summary["paused"]={k:paused[k] for k in ("simTime","loaded","out","inLine","nativeWip")}
    if full:
        view("Plant 画面")
        status.get_by_text("仅看车间",exact=True).click()
        ensure(video.evaluate("v=>v.clientWidth>v.parentElement.clientWidth"),"Workshop was not enlarged")
        capture("workshop")
        status.get_by_text("显示完整窗口",exact=True).click()
        ensure(video.evaluate("v=>v.clientWidth==v.parentElement.clientWidth"),"Full window not restored")
        for name in ("3D","同屏"):
            view(name)
            expect(batch).to_have_text(run)
        expect(status).to_have_attribute("data-video","live")
        ensure(check_paused(page,rig,run)["simTime"]==paused["simTime"],"Pause drift")
        # Physically stop the publisher, keep the COM path and displayed clock.
        rig.stop_video()
        expect(status).to_have_attribute("data-video","offline")
        expect(state).to_have_text("已暂停")
        expect(button("继续")).to_be_enabled()
        capture("video-off")
        rig.start_video()
        expect(status).to_have_attribute("data-video","live")
        expect(batch).to_have_text(run)
        ensure(rig.snapshot()["simTime"]==paused["simTime"],"Video reconnect changed model")
        # Simulate only a browser-side data link outage, while video and Plant run.
        button("继续").click()
        expect(state).to_have_text("运行中")
        page.route(BRIDGE+"snapshot",lambda r:r.abort())
        expect(state).to_have_text("数据已过期")
        expect(button("复位")).to_be_disabled()
        clock=page.locator(".smt-live-time time").first
        frozen=clock.inner_text()
        before=video.evaluate("v=>v.currentTime")
        page.wait_for_timeout(1300)
        expect(clock).to_have_text(frozen)
        ensure(video.evaluate("v=>v.currentTime")>before,"Video also stalled")
        capture("data-off")
        page.unroute(BRIDGE+"snapshot")
        expect(state).to_have_text("运行中")
        expect(batch).to_have_text(run)
        expect(clock).not_to_have_text(frozen)
        page.wait_for_timeout(950)
        capture("running")
        print("PASS video restart, data outage, same running batch and progress",flush=True)
    button("跑完本班").click()
    expect(state).to_have_text("已完成",timeout=20000)
    expect(batch).to_have_text(run)
    done=rig.snapshot()
    ensure(done["out"]==CASES[0]["total"] and done["hourly"]==CASES[0]["hourlyCumulative"],"Measured baseline changed")
    with page.expect_download() as download:
        button("导出 CSV").click()
    ensure(download.value.path().read_text(encoding="utf-8")==
           (KIT/"checks"/CASES[0]["eventFile"]).read_text(encoding="utf-8"),"Measured shift differs from reference")
    page.wait_for_timeout(1000)
    capture("completed")
    ensure(not errors,errors)
    return summary


if __name__=="__main__":
    main()
