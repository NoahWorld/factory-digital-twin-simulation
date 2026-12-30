"""Bounded reader for Plant's parametric path objects in SIMPLE++_3D.

These objects can have a perfectly valid JT placement but no JT faces. Inherit
only geometry data, never executable attributes or references to external files.
"""

from collections import defaultdict
import math
import re
import zlib

import numpy as np
import olefile

from ground import grid_number
from structure import MIB, Unavailable, check, xyz


def numbers(tokens, count):
    check(len(tokens) == count)
    values = tuple(grid_number(t) for t in tokens)
    check(all(math.isfinite(v) and abs(v) <= 1e6 for v in values))
    return values


def record(block):
    fields = {}
    path = re.search(rb'\nNodeIndices (\d{1,6}) (\d{1,6})\n', block)
    if path:
        fields['indices'] = (int(path[1]), int(path[2]))
    for key, value in re.findall(rb'\nName "(Name|Width|BaseHeight|AutoGraphicsActive)"\nValue ([^\n]{1,1024})', block):
        if key == b'Name':
            fields['name'] = value.strip(b'" ').decode('utf8')
        else:
            fields[key.decode()] = numbers(value.split(), 1)[0]
    for key, value in re.findall(rb'\n(UUIDNwObj|Origin) ([a-zA-Z0-9-]{1,64})(?=\n)', block):
        fields[key.decode()] = value
    match = re.search(rb'\nName "Position"\nValue 3\n([^\n]+)', block)
    if match:
        fields['position'] = numbers(match[1].split(), 3)
    angle = re.search(rb'\nName "Rotation"\nValue \{ ([^{}\n ]{1,24}) \}', block)
    if angle:
        fields['yaw'] = numbers([angle[1]], 1)[0]
    match = re.search(rb'\nPolycurveData (\d{1,6}) \{', block)
    if match:
        check(0 < int(match[1]) <= 8192)
        lines = re.findall(rb'\nPolycurveSegment ([^\n]{1,128})', block)
        check(len(lines) == int(match[1]))
        fields['segments'] = [numbers(line.split(), 4) for line in lines]
    if b'Name "ExtConfiguration"' in block:
        profiles = []
        for line in block.splitlines():
            if not line.startswith(b' "') or b'{{' not in line:
                continue
            check(len(line) <= 32768 and len(profiles) < 64)
            start, tail = line.split(b'{{', 1)
            poly, attrs = tail.rsplit(b'}', 1)
            attrs = attrs.split()
            check(len(attrs) >= 5)
            pairs = re.findall(rb'\{ ([^{}]{1,64}) \}', b'{' + poly)
            check(2 <= len(pairs) <= 512)
            section = [numbers(pair.split(), 2) for pair in pairs]
            profiles.append((start.strip(b'" '), section, int(attrs[0]), int(attrs[4])))
        fields['profiles'] = profiles
    return fields


def read_objects(source):
    try:
        with olefile.OleFileIO(str(source)) as container:
            key = 'SIMPLE++_3D'
            if not container.exists(key) or not 0 < container.get_size(key) <= 16 * MIB:
                return []
            with container.openstream(key) as stream:
                raw = zlib.decompressobj(31).decompress(stream.read(), 64 * MIB)
        if len(raw) >= 64 * MIB or raw.count(b'\nObject { ') > 200000:
            return []
    except (OSError, ValueError, zlib.error):
        return []
    records, parents = [], {}
    for block in raw.replace(b'\r\n', b'\n').split(b'\nObject { '):
        if not block.startswith(b'"') or b'\nNodeIndices ' not in block:
            continue
        try:
            item = record(block)
            item['marker'] = block.startswith(b'"Marker"')
            item['extrusion'] = block.startswith((b'"ExtrusionMUAnimator"', b'"ExtrusionObject"'))
            records.append(item)
            if 'UUIDNwObj' in item:
                key = item['UUIDNwObj']
                parents[key] = None if key in parents else item
        except (ValueError, OverflowError, IndexError, ArithmeticError, UnicodeError, Unavailable):
            continue
    result = []
    for item in records:
        data = item.copy()
        parent = item.get('Origin')
        for _ in range(24):
            if not parent or not parents.get(parent):
                result.append(data)
                break
            ancestor = parents[parent]
            # A class may supply a name and section, never an instance path.
            data = {**{k: v for k, v in ancestor.items() if k not in ('indices', 'position')}, **data}
            parent = ancestor.get('Origin')
    return result


def read_paths(source):
    return [r for r in read_objects(source) if r['extrusion']]


class SceneIndex:
    def __init__(self, source):
        self.by_name = defaultdict(list)
        for item in read_objects(source):
            if 'name' in item and 'position' in item and 'Origin' in item:
                self.by_name[item['name']].append(item)

    def lookup(self, name, position):
        # Names can repeat across subframes. Never use a nearest-neighbour guess.
        rows = self.by_name.get(name, ())
        if len(rows) > 512:
            return None
        near = [r for r in rows if max(abs(a-b) for a, b in zip(r['position'], position)) <= .00015]
        if len(near) == 1:
            return near[0]
        return None

    def bindings(self, root, frame, scale, known):
        """Resolve coincident objects only when the file proves their JT paths.

        NodeIndices refer to the saved scene, not to COM's node enumeration.
        Check the whole group against unique anchors before using any duplicates.
        """
        groups = list(root)
        rows = defaultdict(list)
        for obj in frame['objects']:
            point = xyz(obj.get('position'), scale)
            if point is None:
                continue
            placement = self.lookup(obj.get('name'), np.array(obj['position']) * scale)
            if placement and 'indices' in placement:
                group, child = placement['indices']
                rows[group].append((child, point, obj['id']))
        result = {}
        for group, entries in rows.items():
            if group >= len(groups) or groups[group] is None:
                continue
            children = list(groups[group])
            anchors, verified, used = set(), {}, set()
            for index, point, key in entries:
                if index >= len(children) or children[index] is None or index in used:
                    break
                child = children[index]
                used.add(index)
                if xyz(child.translation) != point or child.id in verified:
                    break
                if point in known:
                    if known[point] != key:
                        break
                    anchors.add(point)
                verified[child.id] = key
            else:
                if len(anchors) >= 3:
                    result.update(verified)
        return result


def centerline(segments):
    """Plant's signed yaw/sweep are clockwise in the XY plane, Z points up."""
    theta = x = y = z = 0.
    rows = []
    for yaw, sweep, distance, rise in segments:
        theta += yaw
        if not distance and not rise:
            continue
        if not rows or yaw:
            rows.append((x, y, z, theta))
        if distance < 0:
            check(0 < abs(sweep) <= math.tau * 4)
            radius = math.copysign(-distance, sweep)
            cx, cy = x - radius * math.sin(theta), y - radius * math.cos(theta)
            count = math.ceil(abs(sweep) / math.radians(2))
            for index in range(1, count + 1):
                t = index / count
                a = theta + sweep * t
                x, y = cx + radius * math.sin(a), cy + radius * math.cos(a)
                rows.append((x, y, z + rise * t, a))
            theta += sweep
        else:
            check(not sweep)
            x += distance * math.cos(theta)
            y -= distance * math.sin(theta)
            rows.append((x, y, z + rise, theta))
        z += rise
        check(len(rows) <= 32768 and max(abs(x), abs(y), abs(z)) <= 1e6)
    check(len(rows) > 1)
    return np.array(rows)


def ribbon(points, section, width, base):
    """Sweep a Plant cross-section. The transverse coordinate is width-relative."""
    x, y, z, angle = points.T[:, :, None]
    lateral, vertical = np.array(section).T
    lateral = lateral * width
    vertices = np.stack([x + np.sin(angle) * lateral, y + np.cos(angle) * lateral,
                         z + base + vertical], axis=-1).reshape(-1, 3)
    n = len(section)
    first = (np.arange(len(points)-1)[:, None] * n + np.arange(n-1)).reshape(-1, 1)
    faces = first + np.array([0, n, n+1, 0, n+1, 1])
    return vertices, faces.reshape(-1, 3)


def extrude(data, width, base):
    check(.000001 < width <= 10000 and abs(base) <= 10000)
    line = centerline(data['segments'])
    sections = data['profiles']
    check(sum(len(s[1]) for s in sections) * len(line) <= 400000)
    for name, section, color, mode in sections:
        if mode == 20 or name.startswith(b'Legs_'):
            # Leg profiles lie in the floor plane and repeat along the path.
            if base <= .12:
                continue
            lengths = np.r_[0., np.cumsum(np.linalg.norm(np.diff(line[:, :3], axis=0), axis=1))]
            count = min(256, math.ceil(lengths[-1] / 2) + 1)
            if lengths[-1] <= .05:
                continue
            at = np.linspace(.025, lengths[-1] - .025, count)
            x, y, z, angle = (np.interp(at, lengths, col)[:, None] for col in line.T)
            u, v = np.array(section).T
            xx = x + np.sin(angle)*u*width + np.cos(angle)*v
            yy = y + np.cos(angle)*u*width - np.sin(angle)*v
            zz = z + np.zeros_like(xx)
            verts = np.stack([np.stack([xx, yy, zz], axis=-1),
                              np.stack([xx, yy, zz+base], axis=-1)], axis=1)
            n = len(section)
            first = (np.arange(count)[:, None] * n * 2 + np.arange(n-1)).reshape(-1, 1)
            faces = first + np.array([0, n, n+1, 0, n+1, 1])
            yield verts.reshape(-1, 3), faces.reshape(-1, 3), color
        else:
            if mode == 3:  # Pipe profiles use the diameter for both axes.
                section = [(u, v * width) for u, v in section]
            yield *ribbon(line, section, width, base), color
