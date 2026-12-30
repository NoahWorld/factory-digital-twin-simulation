"""Read an embedded JT 10 scene, then correlate its anonymous groups with COM frames."""

from collections import Counter, defaultdict
import lzma
import math
import struct

import olefile
from textures import Images

MIB = 1024 * 1024
GROUP = bytes.fromhex("1b10dd10c82ad1119b6b0080c7bb5997")


# The scene contains Plant-specific wrappers around ordinary JT Group records.
# Match their complete payload layout rather than a list of per-version GUIDs.
def is_group(data, start, end):
    # Element kind 1 = structural node. Object ID follows the kind byte.
    if end - start < 39 or data[start+20] != 1:
        return False
    body = start + 25
    if data[body] != 1:  # Base Node version
        return False
    attrs = struct.unpack_from("<I", data, body+5)[0]
    group = body + 9 + 4 * attrs
    if group + 5 > end or data[group] != 1:  # Group version
        return False
    children = struct.unpack_from("<I", data, group+1)[0]
    return group + 5 + 4 * children == end


class Unavailable(Exception):
    """Only these controlled messages may be displayed to users."""


def check(condition, reason="内嵌 JT 的结构不完整，无法生成三维预览。"):
    if not condition:
        raise Unavailable(reason)


def prepare_jt(source, target):
    """Normalize ONLY embedded group wrappers in a private working copy."""
    check(0 < source.stat().st_size <= 100 * MIB, "SPP 大小超出转换范围。")
    with olefile.OleFileIO(str(source)) as package:
        check(package.exists("JT_Data"), "SPP 未包含 JT_Data，无法提取原始三维网格。")
        size = package.get_size("JT_Data")
        check(109 < size <= min(source.stat().st_size, 200 * MIB), "内嵌三维数据为空或超出转换上限。")
        with package.openstream("JT_Data") as stream:
            data = bytearray(stream.read(size))
    check(len(data) == size)
    check(data.startswith(b"Version 10.") and data[80] == 0, "当前只支持小端 JT 10.x 格式。")
    toc = struct.unpack_from("<Q", data, 85)[0]
    check(109 <= toc <= size - 4)
    count = struct.unpack_from("<I", data, toc)[0]
    check(0 < count <= 200000 and toc + 4 + 32 * count <= size)
    entry = None
    for i in range(toc + 4, toc + 4 + count * 32, 32):
        offset, length = struct.unpack_from("<QI", data, i + 16)
        check(offset >= 109 and length >= 24 and offset + length <= size)
        if data[i:i+16] == data[93:109]:
            check(entry is None)
            entry, start, span = i, offset, length
    check(entry is not None and span > 33)
    check(data[start:start+16] == data[93:109])
    kind, length, flag, compressed, algorithm = struct.unpack_from("<IIIIB", data, start+16)
    check(kind == 1 and length == span and compressed == span - 32)
    check((flag, algorithm) == (3, 3), "当前不支持该 JT 场景的压缩格式。")
    reader = lzma.LZMADecompressor(memlimit=96 * MIB)
    # A single 8K RGB panorama occupies 96 MiB before any nodes or materials.
    # Keep a hard cap independent of the compressed size of unrelated meshes.
    graph_limit = 160 * MIB
    graph = bytearray()
    compressed_data = memoryview(data)[start+33:start+span]
    while not reader.eof and len(graph) < graph_limit:
        graph.extend(reader.decompress(compressed_data, max_length=min(4*MIB, graph_limit-len(graph))))
        compressed_data = b""
        if reader.needs_input:
            break
    check(reader.eof, "三维场景图不完整或解压后体积过大。")
    images = Images()
    i = 0
    for _ in range(500000):
        check(i + 20 <= len(graph))
        length = struct.unpack_from("<I", graph, i)[0]
        guid = bytes(graph[i+4:i+20])
        if guid == b"\xff" * 16:
            break
        check(21 <= length and i + 4 + length <= len(graph))
        images.collect(guid, memoryview(graph)[i+20:i+4+length])
        if guid != GROUP and is_group(graph, i, i + 4 + length):
            graph[i+4:i+20] = GROUP
        i += 4 + length
    else:
        raise Unavailable("三维场景图包含过多节点。")
    replacement = lzma.compress(graph, preset=1)
    span = len(replacement) + 33
    struct.pack_into("<QI", data, entry+16, size, span)
    with target.open("xb") as out:
        out.write(data)
        out.write(data[start:start+20])
        out.write(struct.pack("<IIIB", span, 3, len(replacement)+1, 3))
        out.write(replacement)
    return images.bindings()


def xyz(values, scale=1):
    """Round to millimetres in JT space, after converting any COM unit."""
    if values is None or len(values) != 3:
        return None
    point = tuple(float(x) * scale for x in values)
    if not all(math.isfinite(x) for x in point):
        return None
    # JT placement matrices are float32. A COM double exactly at a half-mm
    # boundary must round on the same side as its stored JT counterpart.
    try:
        return tuple(round(x, 3) for x in struct.unpack("<3f", struct.pack("<3f", *point)))
    except OverflowError:
        # Keep finite outliers in the frame size denominator.
        return tuple(round(x, 3) for x in point)


class FrameIndex:
    """Direct object placements occur one level below Plant's display groups."""

    def __init__(self, nodes):
        self.candidates = {}
        self.by_point = defaultdict(list)
        budget = 2_000_000
        for root in nodes:
            if not len(root):
                continue
            points = Counter()
            for group in root:
                if group is None:
                    continue
                budget -= 1 + len(group)
                check(budget >= 0, "三维场景引用层次过于复杂。")
                for child in group:
                    if child is not None:
                        p = xyz(child.translation)
                        if p is not None:
                            points[p] += 1
            if points:
                self.candidates[root.id] = (root, points, points.total())
                for p, count in points.items():
                    self.by_point[p].append((root.id, count))

    def match(self, frame):
        return self.match_with_scale(frame)[:4]

    def match_with_scale(self, frame):
        """Return the JT root, bindings, coverage and the frame's COM-to-JT factor."""
        placed = [(obj["id"], obj["position"]) for obj in frame["objects"]
                  if xyz(obj.get("position")) is not None]
        total = len(placed)
        check(total, "没有可核对的三维坐标，无法识别框架。")
        ranked = []
        # Some COM versions expose positions in a different unit to the stored
        # JT. Compare whole-frame hypotheses before rounding. Never fit a scale
        # to an individual object or prefer the first factor in an ambiguous tie.
        for scale in (1, 1000, .001):
            by_position = defaultdict(list)
            for key, raw in placed:
                point = xyz(raw, scale)
                if point is not None:
                    by_position[point].append(key)
            if sum(map(len, by_position.values())) != total:
                continue  # A scaled coordinate overflowed. Keep the original denominator.
            origin = xyz(frame.get("position"), scale)
            for score, key in self._rank(frame, by_position, total, origin, scale):
                ranked.append((score, key, scale, by_position))

        check(ranked, "框架坐标与内嵌三维场景匹配不足，未生成预览。")
        ranked.sort(key=lambda item: item[0], reverse=True)
        check(len(ranked) == 1 or ranked[0][0] != ranked[1][0],
              "存在多个同等匹配的三维场景或坐标单位，无法唯一确定模型。")
        score, key, scale, by_position = ranked[0]
        root, positions, _ = self.candidates[key]
        # Never bind a click to an arbitrary one of several collocated devices.
        bindings = {p: ids[0] for p, ids in by_position.items()
                    if len(ids) == 1 and positions[p] == 1}
        return root, bindings, score[0], total, scale

    def _rank(self, frame, by_position, total, origin, scale):
        shared, distinct = Counter(), Counter()
        for p, ids in by_position.items():
            for key, count in self.by_point.get(p, ()):
                shared[key] += min(count, len(ids))
                distinct[key] += 1
        for key, hits in shared.items():
            root, positions, count = self.candidates[key]
            same_origin = origin is not None and xyz(root.translation) == origin
            # Require broad agreement on both sides; coincident objects count
            # only once toward the minimum number of independent landmarks.
            if hits < 0.75 * max(total, count):
                continue
            # Never infer different units from a singleton or pair of points.
            if distinct[key] < 3 and not (scale == 1 and same_origin and hits == total == count):
                continue
            # A singleton must supply two separate, exact landmarks: the
            # frame's parent-space position and the object's frame-local one.
            if distinct[key] == 1 and not (total == len(frame["objects"]) == 1
                                           and origin != (0, 0, 0)
                                           and origin not in by_position
                                           and (0, 0, 0) not in by_position):
                continue
            yield (hits, same_origin, -abs(total-count)), key
