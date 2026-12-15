"""OBS Studio 33.0.3, Windows x64. One specific HWND, H.264 video only.

Use the shipped OBS engine directly. No global profiles, OBS WebSocket server,
display capture, fallback window search, microphone or desktop audio.
"""
import ctypes as c
from ctypes import wintypes as w
from contextlib import ExitStack, contextmanager
import json
import os
from pathlib import Path
from queue import Queue
from threading import Event, Thread
import time

ROOT = Path(r"D:\Apps\SMT-Dev\OBS-Studio")
BIN = ROOT / "bin" / "64bit"
WHIP = "http://127.0.0.1:8889/plant/whip"
P, S, U, I, F, B = c.c_void_p, c.c_char_p, c.c_uint32, c.c_int, c.c_float, c.c_bool
DRAW = c.CFUNCTYPE(None, P, U, U)


class VideoInfo(c.Structure):
    _fields_ = [("graphics", S), ("fps", U), ("den", U), ("width", U), ("height", U),
                ("out_width", U), ("out_height", U), ("format", I), ("adapter", U),
                ("gpu_conversion", B), ("space", I), ("range", I), ("scale", I)]


class QueueOptions(c.Structure):
    _fields_ = [("size", U), ("thread", I), ("apartment", I)]


def bind(dll, name, result, *args):
    f = getattr(dll, name)
    f.restype, f.argtypes = result, args
    return f


def require(value, message):
    if not value:
        raise RuntimeError(message)
    return value


def dispatch():
    msg = w.MSG()
    while c.windll.user32.PeekMessageW(c.byref(msg), None, 0, 0, 1):
        c.windll.user32.TranslateMessage(c.byref(msg))
        c.windll.user32.DispatchMessageW(c.byref(msg))


def wait_for(ready, limit, message):
    until = time.monotonic()+limit
    while not ready():
        require(time.monotonic() < until, message)
        dispatch()
        time.sleep(.01)


def library():
    os.chdir(BIN)
    lib = c.CDLL(str(BIN / "obs.dll"))
    windows = c.CDLL(str(BIN / "libobs-winrt.dll"))
    for name, result, args in [
        ("obs_startup", B, [S, S, P]), ("obs_shutdown", None, []),
        ("obs_reset_video", I, [c.POINTER(VideoInfo)]),
        ("obs_open_module", I, [c.POINTER(P), S, S]), ("obs_init_module", B, [P]),
        ("obs_post_load_modules", None, []), ("obs_get_video", P, []),
        ("obs_enter_graphics", None, []), ("obs_leave_graphics", None, []),
        ("obs_add_main_render_callback", None, [DRAW, P]),
        ("obs_remove_main_render_callback", None, [DRAW, P]),
        ("gs_matrix_push", None, []), ("gs_matrix_pop", None, []),
        ("gs_matrix_translate3f", None, [F, F, F]), ("gs_matrix_scale3f", None, [F, F, F]),
        ("obs_data_create_from_json", P, [S]), ("obs_data_release", None, [P]),
        ("obs_video_encoder_create", P, [S, S, P, P]), ("obs_encoder_set_video", None, [P, P]),
        ("obs_encoder_release", None, [P]), ("obs_service_create", P, [S, S, P, P]),
        ("obs_service_release", None, [P]), ("obs_output_create", P, [S, S, P, P]),
        ("obs_output_set_service", None, [P, P]), ("obs_output_set_video_encoder", None, [P, P]),
        ("obs_output_start", B, [P]), ("obs_output_active", B, [P]),
        ("obs_output_get_connect_time_ms", I, [P]), ("obs_output_get_total_bytes", c.c_uint64, [P]),
        ("obs_output_force_stop", None, [P]), ("obs_output_release", None, [P]),
        ("obs_output_get_total_frames", I, [P]), ("obs_output_get_frames_dropped", I, [P])
    ]:
        bind(lib, name, result, *args)
    for name, result, args in [
        ("supported", I, []), ("init_window", P, [I, P, I, I]), ("free", None, [P]),
        ("active", I, [P]), ("render", None, [P]), ("width", U, [P]), ("height", U, [P])
    ]:
        bind(windows, "winrt_capture_" + name, result, *args)
    return lib, windows


@contextmanager
def graphics_capture(obs, win, hwnd, match):
    # OBS owns the main STA. Create the WinRT frame pool on a separate MTA
    # with its own dispatcher, so synchronous capture startup cannot block it.
    done, ready = Event(), Queue()

    def frame_pool():
        try:
            with ExitStack() as resources:
                require(c.windll.combase.RoInitialize(1) >= 0, "WINRT_INIT")
                resources.callback(c.windll.combase.RoUninitialize)
                queue = P()
                opt = QueueOptions(c.sizeof(QueueOptions), 2, 0)
                create_queue = bind(c.windll.CoreMessaging, "CreateDispatcherQueueController", I,
                                    QueueOptions, c.POINTER(P))
                require(create_queue(opt, c.byref(queue)) >= 0, "WINRT_QUEUE")
                require(win.winrt_capture_supported() and match(), "NO_PLANT_WINDOW")
                obs.obs_enter_graphics()
                try:
                    capture = require(win.winrt_capture_init_window(0, hwnd, 1, 1), "WINDOW_CAPTURE")
                finally:
                    obs.obs_leave_graphics()
                resources.callback(win.winrt_capture_free, capture)
                ready.put(capture)
                while not done.wait(.006):
                    dispatch()
        except Exception as exc:
            ready.put(exc)

    worker = Thread(target=frame_pool, daemon=True)
    worker.start()
    try:
        wait_for(lambda: not ready.empty(), 9, "CAPTURE_TIMEOUT")
        ptr = ready.get()
        if isinstance(ptr, Exception):
            raise ptr
        yield ptr
    finally:
        done.set()
        worker.join(3)


@contextmanager
def publish(hwnd, match, config_dir, *, rehearsal=False):
    """One dedicated process owns the graphics queue and output."""
    with ExitStack() as stack:
        stack.enter_context(os.add_dll_directory(str(BIN)))
        obs, win = library()
        require(obs.obs_startup(b"en-US", str(config_dir).encode(), None), "OBS_START")
        stack.callback(obs.obs_shutdown)
        # NV12, BT.709, limited range, bicubic. The source retains its aspect ratio.
        info = VideoInfo(b"libobs-d3d11", 30, 1, 1600, 900, 1600, 900, 2, 0, True, 2, 1, 2)
        result = obs.obs_reset_video(c.byref(info))
        require(result == 0, f"OBS_VIDEO_{result}")
        for name in ["obs-x264", "obs-webrtc"]:
            module = P()
            folder = ROOT / "core" / name
            status = obs.obs_open_module(c.byref(module), (folder / (name+".dll")).as_posix().encode(),
                                         (folder / "data").as_posix().encode())
            require(status == 0 and obs.obs_init_module(module), f"OBS_MODULE_{name}_{status}")
        obs.obs_post_load_modules()
        capture = stack.enter_context(graphics_capture(obs, win, hwnd, match))
        drawn = 0

        @DRAW
        def draw(_, cx, cy):
            nonlocal drawn
            if not match() or not win.winrt_capture_active(capture):
                return
            width = win.winrt_capture_width(capture)
            height = win.winrt_capture_height(capture)
            if not width or not height:
                return
            scale = min(cx/width, cy/height)
            obs.gs_matrix_push()
            try:
                obs.gs_matrix_translate3f((cx-width*scale)/2, (cy-height*scale)/2, 0)
                obs.gs_matrix_scale3f(scale, scale, 1)
                win.winrt_capture_render(capture)
                drawn += 1
            finally:
                obs.gs_matrix_pop()

        obs.obs_add_main_render_callback(draw, None)
        stack.callback(obs.obs_remove_main_render_callback, draw, None)
        wait_for(lambda: drawn >= 2, 7, "NO_CAPTURE_FRAMES")

        def create(factory, release, name, options):
            settings = require(obs.obs_data_create_from_json(json.dumps(options).encode()), "OBS_DATA")
            try:
                ptr = require(factory(name, b"SMT window", settings, None), name.decode())
            finally:
                obs.obs_data_release(settings)
            stack.callback(release, ptr)
            return ptr

        encoder = create(obs.obs_video_encoder_create, obs.obs_encoder_release, b"obs_x264",
                         dict(bitrate=4200, rate_control="CBR", keyint_sec=1, preset="veryfast",
                              profile="baseline", tune="zerolatency", x264opts="bframes=0"))
        obs.obs_encoder_set_video(encoder, obs.obs_get_video())
        server = "http://127.0.0.1:8899/plant/whip" if rehearsal else WHIP
        service = create(obs.obs_service_create, obs.obs_service_release, b"whip_custom", dict(server=server))
        output = create(obs.obs_output_create, obs.obs_output_release, b"whip_output_video", {})
        obs.obs_output_set_service(output, service)
        obs.obs_output_set_video_encoder(output, encoder)

        def stop():
            obs.obs_output_force_stop(output)
            wait_for(lambda: not obs.obs_output_active(output), 4, "OBS_STOP")

        def connected():
            return (obs.obs_output_active(output) and obs.obs_output_get_connect_time_ms(output)>0
                    and obs.obs_output_get_total_frames(output)>=4 and obs.obs_output_get_total_bytes(output)>0)

        # The encoder can already be producing frames before ICE has connected.
        # Retry just this local output once. Never retry a simulation command.
        for attempt in range(2):
            require(match() and obs.obs_output_start(output), "WHIP_START")
            try:
                wait_for(connected, 8, "WHIP_NO_CONNECTION")
            except RuntimeError:
                stop()
                if attempt:
                    raise
                print("Retrying local WHIP negotiation", flush=True)
                time.sleep(.4)
            else:
                stack.callback(stop)
                break

        def status():
            require(win.winrt_capture_active(capture) and obs.obs_output_active(output), "OUTPUT_STOPPED")
            return dict(frames=obs.obs_output_get_total_frames(output),sentBytes=obs.obs_output_get_total_bytes(output),
                        dropped=obs.obs_output_get_frames_dropped(output),
                        width=win.winrt_capture_width(capture), height=win.winrt_capture_height(capture))
        yield status
