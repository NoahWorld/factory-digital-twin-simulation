"""Publisher lifecycle and read-only loopback identity for the Plant WebRTC viewer."""
import ctypes as c
from ctypes import wintypes as w
import json
import os
from pathlib import Path
import re
import secrets
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parent))
from obs_window import dispatch, publish, require

require(sys.argv[3:] in ([], ["--rehearsal"], ["--on-demand"]), "INVALID_MODE")
rehearsal = sys.argv[3:] == ["--rehearsal"]
on_demand = sys.argv[3:] == ["--on-demand"]
IDLE_SECONDS = 15
LOCAL = "http://127.0.0.1:5174" if rehearsal else "http://127.0.0.1:5173"
BRIDGE = "http://127.0.0.1:18871" if rehearsal else "http://127.0.0.1:18861"
PORT = 18872 if rehearsal else 18862
KIT = Path(__file__).resolve().parents[4]
origin = f"127.0.0.1:{PORT}"
session, hwnd = sys.argv[1], int(sys.argv[2])
require(re.fullmatch("[A-F0-9]{12}", session) and hwnd > 0, "INVALID_TARGET")
folder = KIT / "work" / "plant-live" / session
service = folder / "service.json"
status_file = folder / "video.json"
capture_id = secrets.token_hex(8)
stop_file = folder / ("video-"+capture_id+".stop")
keep_file = folder / ("video-"+capture_id+".keep")


def target():
    data = json.loads(service.read_text(encoding="utf-8"))
    require(data["session"] == session and data["status"] == "ready", "NOT_READY")
    return data["plantPid"]


pid = target()
request = Request(BRIDGE+"/v1/snapshot", data=b'{"runId":"","after":0}',
                  headers={"Origin": LOCAL, "Content-Type": "application/json", "X-SMT-Client": "plant-demo-v1"})
with urlopen(request, timeout=4) as response:
    sample = json.load(response)
require(sample["session"] == session and sample["pid"] == pid and
        abs(time.time()*1000-sample["capturedAt"]) < 3500, "STALE_SESSION")
user = c.windll.user32
require(user.SetProcessDpiAwarenessContext(c.c_void_p(-4)), "DPI_CONTEXT")
window = c.c_void_p(hwnd)


def match():
    owner = c.c_uint32()
    user.GetWindowThreadProcessId(window, c.byref(owner))
    if owner.value != pid or not user.IsWindowVisible(window):
        return False
    title = c.create_unicode_buffer(520)
    user.GetWindowTextW(window, title, len(title))
    return bool(re.match(r"^SMT_Demo\.spp\*?\s+- Plant Simulation 2606\b", title.value, re.I))


def find_view():
    """Find only the dedicated 3D child. No keyboard focus or desktop input."""
    found = []
    callback = c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    user.GetParent.restype = w.HWND
    user.GetParent.argtypes = [w.HWND]

    @callback
    def collect(child, unused):
        if not user.IsWindowVisible(child):
            return True
        frame = user.GetParent(child)
        if not frame:
            return True
        owner, name = w.DWORD(), c.create_unicode_buffer(256)
        user.GetWindowThreadProcessId(child, c.byref(owner))
        user.GetWindowTextW(frame, name, len(name))
        if owner.value != pid or name.value != ".模型.SMT":
            return True
        mdi = user.GetParent(frame)
        user.GetClassNameW(mdi, name, len(name))
        bounds = w.RECT()
        user.GetWindowRect(child, c.byref(bounds))
        if name.value=="MDIClient" and user.GetParent(mdi)==hwnd and bounds.right-bounds.left>300 and bounds.bottom-bounds.top>180:
            found.append((mdi,frame,child))
        return True

    user.EnumChildWindows(window, collect, 0)
    return found[0] if len(found)==1 else None


def fit_view(view):
    # A newly loaded 2606 demo has a small floating document frame. Preserve
    # any existing maximized view and never zoom again on a video reconnect.
    if not view or user.IsZoomed(view[1]) or (folder / "view-prepared").exists():
        return
    mdi, frame, child = view
    if not match() or not user.SendMessageTimeoutW(mdi, 0x0225, frame, 0, 2, 1500, None):
        return
    time.sleep(.2)
    if not user.IsZoomed(frame) or find_view()!=view:
        return
    rect = w.RECT()
    user.GetWindowRect(child,c.byref(rect))
    # On a fresh 2606 frame, keep the eight machines and meters prominent.
    # Narrower document windows need a little more room at the sides.
    aspect = (rect.right-rect.left)/max(1,rect.bottom-rect.top)
    workshop = json.loads(service.read_text(encoding="utf-8")).get("workshop")
    notches = (0 if aspect>=1.65 else 2) if workshop else (2 if aspect>=1.65 else 4)
    for fx, fy in [(.20,.12)]*notches:
        if not match() or user.GetParent(child)!=frame:
            return
        x = rect.left+int((rect.right-rect.left)*fx)
        y = rect.top+int((rect.bottom-rect.top)*fy)
        user.SendMessageTimeoutW(child, 0x020A, -120 << 16, ((y&65535)<<16)|(x&65535), 2, 800, None)
    (folder / "view-prepared").touch()


def viewport(view, width, height):
    if not view or not user.IsZoomed(view[1]) or not user.IsWindowVisible(view[2]):
        return None
    rect, origin = w.RECT(), w.POINT()
    if not user.GetWindowRect(view[2],c.byref(rect)) or not user.ClientToScreen(window,c.byref(origin)):
        return None
    x, y = rect.left-origin.x, rect.top-origin.y
    cx, cy = rect.right-rect.left, rect.bottom-rect.top
    if x<0 or y<0 or cx<300 or cy<180 or x+cx>width or y+cy>height:
        return None
    # The encoder letterboxes the client area into its 1600 by 900 texture.
    scale = min(1600/width,900/height)
    return [round((1600-width*scale)/2+x*scale), round((900-height*scale)/2+y*scale),
            round(cx*scale), round(cy*scale)]


def record(state):
    data = dict(session=session, pid=pid, publisher=os.getpid(), id=capture_id, state=state, onDemand=on_demand)
    tmp = status_file.with_suffix(".tmp")
    tmp.write_text(json.dumps(data), encoding="ascii")
    tmp.replace(status_file)
    print(state, session, pid, flush=True)
    return data


class Status(BaseHTTPRequestHandler):
    timeout = 1

    def log_message(self, *args):
        pass

    def do_GET(self):
        if (self.path != "/v1/video" or self.headers.get("Host") != origin or
                self.headers.get("Origin") != LOCAL or self.client_address[0] != "127.0.0.1"):
            return self.send_error(403)
        body = json.dumps(self.server.sample).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Access-Control-Allow-Origin", LOCAL)
        self.send_header("Content-Length", str(len(body)))
        try:
            self.end_headers()
            self.wfile.write(body)
        except (ConnectionError, TimeoutError):
            # A short probe can expire while the encoder is starting up.
            return
        # A visible viewer already checks this identity every second. Multiple
        # tabs share one publisher and closing one tab cannot stop the others.
        self.server.last_viewer = time.monotonic()


def run():
    require(match(), "WINDOW_CHANGED")
    require(not user.IsIconic(window), "RESTORE_PLANT_WINDOW")
    with HTTPServer(("127.0.0.1", PORT), Status) as http:
        record("starting")
        view = find_view()
        fit_view(view)
        http.sample = {}
        with publish(hwnd, match, folder, rehearsal=rehearsal) as stats:
            base = record("streaming")
            http.last_viewer = time.monotonic()
            threading.Thread(target=http.serve_forever, daemon=True).start()
            try:
                next_check = 0
                prev_bytes = 0
                last_progress = time.monotonic()
                while True:
                    dispatch()
                    if time.monotonic() >= next_check:
                        if stop_file.exists() or not match() or target() != pid:
                            break
                        if base["onDemand"]:
                            if keep_file.exists():
                                base["onDemand"] = False
                            elif time.monotonic() - http.last_viewer >= IDLE_SECONDS:
                                print("No remaining viewers, releasing window capture", flush=True)
                                break
                        latest = stats()
                        if prev_bytes != latest["sentBytes"]:
                            last_progress = time.monotonic()
                            prev_bytes = latest["sentBytes"]
                        require(time.monotonic()-last_progress < 5, "WHIP_STALLED")
                        http.sample = dict(base, **latest, minimized=bool(user.IsIconic(window)),
                                           viewport=viewport(view, latest["width"], latest["height"]),
                                           capturedAt=int(time.time()*1000))
                        next_check = time.monotonic()+.2
                    time.sleep(.008)
            finally:
                http.shutdown()
        record("closed")


try:
    run()
except Exception as exc:
    if not isinstance(exc, OSError) or exc.winerror != 10048:
        record(str(exc) if isinstance(exc, RuntimeError) else "VIDEO_ERROR")
    raise
