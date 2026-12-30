"""Convert one isolated SPP upload. No execution of Plant or imported scripts."""

import argparse
from collections import Counter
import gc
import json
from pathlib import Path
import re
import sys
import tempfile

import ferrojt

from structure import FrameIndex, MIB, Unavailable, check, prepare_jt
from mesh import write_glb
from ground import read_grid
from standard import standard_shapes
from components import Components, PANELS, PATHS
from extrusion import SceneIndex

MAX_FRAME = 200 * MIB
MAX_TOTAL = 500 * MIB


def read_frames(path, options=None):
    check(path.stat().st_size <= 16 * MIB)
    manifest = json.loads(path.read_text("utf-8-sig"))
    frames = manifest["frames"]
    if options is not None and manifest.get("previewCopy") is True:
        options["preview"] = True
    if options is not None and manifest.get("basicObjects"):
        directory = Path(manifest["basicObjects"])
        if directory.is_absolute() and directory.name == "BasicObjects" and len(directory.drive) == 2:
            options["library"] = directory
    check(isinstance(frames, list) and 0 < len(frames) <= 256)
    ids, count = set(), 0
    for frame in frames:
        key = frame["id"]
        check(re.fullmatch(r"f[1-9][0-9]{0,8}", key) and key not in ids)
        ids.add(key)
        objects = frame["objects"]
        count += len(objects)
        check(isinstance(objects, list) and count <= 100000)
        seen = set()
        for obj in objects:
            check(re.fullmatch(r"n[1-9][0-9]{0,8}", obj["id"]) and obj["id"] not in seen)
            seen.add(obj["id"])
    return frames


def warn(error, default):
    # Do not forward parser internals, file paths or content from uploaded models.
    if isinstance(error, Unavailable):
        return str(error)
    print("geometry:", type(error).__name__, file=sys.stderr)
    return default


def frame_ground(style, frame, scale):
    # Grid spacing comes from the embedded scene. Only the bounds come from COM.
    ground = {**style, **frame.get("ground", {})}
    if scale != 1:
        for key in ("min", "max"):
            if key in ground:
                ground[key] = [v * scale for v in ground[key]]
    return ground


def export_frames(scene_path, frames, output, rows, style, library=None, group_containers=False, paths=None,
                  preview=False, textures=None):
    cache = {}
    model = ferrojt.JtFile(str(scene_path))
    model.open()
    check(model.lsg is not None, "无法读取 SPP 中的三维场景。")
    index = FrameIndex(model.lsg.nodes())
    meshes = {mesh.id: mesh for mesh in model.lsg.meshes()}
    # Separate COM frames must never silently share a single matched root.
    matches = {}
    roots = Counter()
    for frame, row in zip(frames, rows):
        try:
            match = index.match_with_scale(frame)
            matches[frame["id"]] = match
            roots[match[0].id] += 1
        except Exception as error:
            row["warning"] = warn(error, "无法确定该框架的三维数据。")

    remaining = MAX_TOTAL
    for frame, row in zip(frames, rows):
        if "warning" in row:
            continue
        try:
            root, bindings, hits, total, scale = matches[frame["id"]]
            check(roots[root.id] == 1, "该三维场景匹配多个框架，未生成预览。")
            target = output / (frame["id"] + ".glb")
            ground = frame_ground(style, frame, scale)
            kinds = {o["id"]: o.get("type") for o in frame["objects"]}
            components = Components(frame, scale, paths, library, cache)

            def standard(key):
                kind = kinds[key]
                if kind in PANELS or kind in PATHS or kind == "Frame" or key in frame.get("graphicMasks", {}):
                    return kind, []
                shapes = standard_shapes(library, kind, cache)
                if shapes:
                    components.result[key] = 'standard'
                return kind, shapes

            args = (root, bindings, meshes, target, min(remaining, MAX_FRAME), ground)
            masks = frame.get("graphicMasks") if group_containers else None
            try:
                size, linked = write_glb(*args, standard=standard if library and preview else None,
                                         masks=masks, components=components, textures=textures)
            except Exception:
                if target.exists():
                    raise
                # Retain the native preview if optional layers exceed import limits.
                components.report = {}
                size, linked = write_glb(*args, masks=masks)
                row["warning"] = "附加组件转换未完成，已保留原始网格。"
            if components.report:
                row["coverage"] = components.report
                counts = components.report["counts"]
                if counts.get("standard"):
                    row["standardCount"] = counts["standard"]
                if counts.get("unresolved"):
                    row["warning"] = f"已定位 {linked} 个对象，{counts['unresolved']} 个未单独定位，详见组件报告。"
                if frame.get("visualsOmitted"):
                    row["warning"] = "设备清单过大，已省略部分文字和尺寸信息。"
            row["hasModel"] = True
            if scale != 1:
                row["positionScale"] = scale
            remaining -= size
            if row.get("warning"):
                continue
            if total == 1:
                row["warning"] = "仅包含单一对象，依据框架和对象的两处坐标定位。"
            elif hits < total or not linked:
                row["warning"] = f"框架坐标匹配 {hits}/{total}，可定位 {linked} 个对象。"
        except Exception as error:
            row["warning"] = warn(error, "该框架的原始三维网格无法转换。")
        finally:
            # Drop per-frame buffers retained by recursive closures before the next frame.
            gc.collect()


def convert(source, manifest, output):
    options = {}
    frames = read_frames(manifest, options)
    output.mkdir(parents=True, exist_ok=True)
    rows = [{"id": f["id"], "hasModel": False} for f in frames]
    try:
        with tempfile.TemporaryDirectory(prefix="spp-jt-") as work:
            scene_path = Path(work) / "model.jt"
            options["textures"] = prepare_jt(source, scene_path)
            style = read_grid(source, options)
            options["paths"] = SceneIndex(source)
            export_frames(scene_path, frames, output, rows, style, **options)
    except Exception as error:
        message = warn(error, "无法读取内嵌三维数据，请检查模型版本或文件完整性。")
        for row in rows:
            if not row["hasModel"]:
                row.setdefault("warning", message)
    with (output / "geometry.json").open("x", encoding="utf-8") as result:
        json.dump({"frames": rows}, result, ensure_ascii=False, allow_nan=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("source", "manifest", "output"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    convert(args.source, args.manifest, args.output)
