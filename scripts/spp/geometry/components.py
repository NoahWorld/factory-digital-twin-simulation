"""Complete empty JT placements with parametric geometry or local Plant templates."""

from collections import Counter
import math

import numpy as np

from extrusion import extrude, read_paths
from standard import standard_shapes, template
from structure import Unavailable, check, xyz

PANELS = {'Comment', 'Display', 'Variable', 'Button', 'DropDownList', 'Checkbox'}
PATHS = {'Track', 'TwoLaneTrack', 'Conveyor', 'Line', 'FootPath', 'Pipe', 'AngularConverter',
         'Converter', 'Turnplate', 'Turntable'}


class Shape:
    def __init__(self, vertices, indices, color, label=None):
        self.data = dict(vertices=np.asarray(vertices), indices=np.asarray(indices))
        check(np.isfinite(self.data['vertices']).all() and np.abs(self.data['vertices']).max() <= 1e6)
        self.triangle_count = self.data['indices'].size // 3
        self.surface = {'diffuse': [(color >> shift & 255)/255 for shift in (0, 8, 16)]}
        self.extras = {}
        if label:
            self.data['uv'] = [[0, 0], [1, 0], [1, 1], [0, 1]]
            self.extras['plantLabel'] = label

    def arrays(self):
        return self.data


def placement(position, visual, scaled=True):
    matrix = np.eye(4)
    angle, *axis = visual.get('rotation', [0, 0, 0, 1])
    if angle:
        length = math.hypot(*axis)
        check(length > 0)
        x, y, z = np.array(axis) / length
        k = np.array([[0, -z, y], [z, 0, -x], [-y, x, 0]])
        a = math.radians(angle)
        matrix[:3, :3] += math.sin(a)*k + (1-math.cos(a))*(k @ k)
    if scaled:
        matrix[:3, :3] *= visual.get('scale', [1, 1, 1])
    matrix[:3, 3] = position
    check(np.isfinite(matrix).all() and np.abs(matrix).max() <= 1e6)
    return matrix


def bounds(visual, scale, default):
    if 'min' in visual and 'max' in visual:
        lo, hi = np.array(visual['min'])*scale, np.array(visual['max'])*scale
        if np.all(hi[:2] > lo[:2]):
            return lo, hi
    return np.array([0., -default[1], 0.]), np.array([default[0], 0., .01])


def panel(obj, visual, scale):
    text = str(visual.get('text') or obj.get('label') or obj.get('name', ''))[:2048]
    lo, hi = bounds(visual, scale, (max(.6, min(len(text), 32)*.35), .5))
    x, y, z = lo
    u, v, top = hi
    # COM reports the already scaled local bounding box, before rotation.
    z = max(top, .003)
    label = dict(text=text, foreground=visual.get('Color', 0), background=visual.get('BackgroundColor', 0xffffff),
                 transparent=bool(visual.get('transparent')), aspect=(u-x)/(v-y))
    return Shape([[x, y, z], [u, y, z], [u, v, z], [x, v, z]],
                 [[0, 1, 2], [0, 2, 3]], label['background'], label)


def schematic(kind, visual, scale):
    if kind == 'Interface':
        (x, y, z), (u, v, top) = bounds(visual, scale, (.5, .4))
        return Shape([[x, y, top], [u, (v+y)/2, top], [x, v, top]], [0, 1, 2], 0xc87839)
    # Store is a grid of storage positions, not a solid block.
    nx = min(128, max(1, int(visual.get('XDim', 1))))
    ny = min(128, max(1, int(visual.get('YDim', 1))))
    lo, hi = bounds(visual, scale, (nx, ny))
    step = (hi[:2]-lo[:2]) / [nx, ny]
    xy = np.indices((nx, ny)).reshape(2, -1).T
    corners = np.array([[.02, .02], [.98, .02], [.98, .98], [.02, .98]])
    vertices = (lo[:2] + (xy[:, None] + corners) * step).reshape(-1, 2)
    return Shape(np.c_[vertices, np.full(len(vertices), max(hi[2], .005))],
                 np.arange(nx*ny)[:, None]*4 + [0, 1, 2, 0, 2, 3], 0x958779)


def path_shapes(obj, data, visual, scale, library, cache):
    kind = obj['type']
    if data is None:
        source = template(library, kind, cache)
        if not source:
            return []
        key = ('path', source)
        if key not in cache:
            cache[key] = read_paths(source)
        if len(cache[key]) != 1:
            return []
        data = cache[key][0]
        # A template supplies the profile, never a guessed route. Only allow
        # a straight fallback when the local box confirms the configured span.
        length = next((float(p['value']) for p in obj.get('parameters', []) if p['key'] == 'Length'), None)
        if length is not None:
            lo, hi = bounds(visual, scale, (0, 0))
            check(abs(lo[0]) < .001 and abs(hi[0]-length) < .001)
            data = {**data, 'segments': [(0, 0, length, 0)]}
        elif kind not in ('Turnplate', 'Turntable', 'AngularConverter', 'Converter'):
            return []
    if not data.get('AutoGraphicsActive', 1):
        return []
    width = visual['Width']*scale if 'Width' in visual else data['Width']
    base = visual['BaseHeight']*scale if 'BaseHeight' in visual else data['BaseHeight']
    return [Shape(v, i, c) for v, i, c in extrude(data, width, base)]


class Components:
    def __init__(self, frame, scale, paths, library, cache):
        self.frame, self.scale, self.paths = frame, scale, paths
        self.library, self.cache = library, cache
        self.result = {}
        self.report = {}

    def complete(self, emit, basis, linked, placements):
        masks = self.frame.get('graphicMasks', {})
        for obj in self.frame['objects']:
            key, kind = obj['id'], obj.get('type', '')
            if key in linked:
                self.result.setdefault(key, 'native')
                continue
            if key in masks and '1' not in masks[key]:
                self.result[key] = 'hidden'
                continue
            self.result[key] = 'unresolved'
            visual = self.frame.get('visuals', {}).get(key, {})
            try:
                if xyz(obj.get('position'), self.scale) is None:
                    continue
                pos = np.array(obj['position']) * self.scale
                world = basis @ placement(pos, visual, kind not in PANELS | {'Store', 'Interface'})
                shapes = []
                standard = []
                status = 'generated'
                if kind in PANELS:
                    shapes = [panel(obj, visual, self.scale)]
                    if not visual.get('text') and not obj.get('label'):
                        status = 'approximate'
                elif kind in PATHS:
                    data = self.paths.lookup(obj.get('name'), pos) if self.paths else None
                    if data and not data.get('extrusion'):
                        data = None
                    shapes = path_shapes(obj, data, visual, self.scale, self.library, self.cache)
                    if not data or any(s[3] for s in data['segments']):
                        status = 'approximate'
                elif kind in ('Store', 'Interface'):
                    shapes = [schematic(kind, visual, self.scale)]
                    status = 'approximate'
                elif kind != 'Frame' and key in placements and key not in masks:
                    # No geometry at this confirmed placement. Never fill in a
                    # hidden group, a collocated device or an anonymous JT part.
                    standard = standard_shapes(self.library, kind, self.cache)
            except (KeyError, ValueError, TypeError, OverflowError, IndexError, Unavailable):
                continue
            # Writer limit failures must discard the entire supplementary pass.
            for local, mesh, surface in standard:
                emit((kind, mesh.id), mesh, surface, placements[key] @ local, key)
                self.result[key] = 'standard'
            for i, shape in enumerate(shapes):
                emit(('generated', key, i), shape, shape.surface, world, key)
                self.result[key] = status

        by_type = {}
        for obj in self.frame['objects']:
            by_type.setdefault(obj.get('type', ''), Counter())[self.result[obj['id']]] += 1
        self.report = dict(counts=dict(Counter(self.result.values())), types=by_type,
                           unresolved=[k for k, status in self.result.items() if status == 'unresolved'][:128])
        return self.report
